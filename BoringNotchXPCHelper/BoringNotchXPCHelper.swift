//
//  BoringNotchXPCHelper.swift
//  BoringNotchXPCHelper
//
//  Created by Alexander on 2025-11-16.
//

import Foundation
import ApplicationServices
import IOKit
import CoreGraphics
import IOBluetooth

class BoringNotchXPCHelper: NSObject, BoringNotchXPCHelperProtocol {
    
    @objc func isAccessibilityAuthorized(with reply: @escaping (Bool) -> Void) {
        reply(AXIsProcessTrusted())
    }

    @objc func requestAccessibilityAuthorization() {
        let options = [kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String: true] as CFDictionary
        AXIsProcessTrustedWithOptions(options)
    }

    @objc func ensureAccessibilityAuthorization(_ promptIfNeeded: Bool, with reply: @escaping (Bool) -> Void) {
        if AXIsProcessTrusted() {
            reply(true)
            return
        }

        if promptIfNeeded {
            requestAccessibilityAuthorization()
        }

        DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) {
            reply(AXIsProcessTrusted())
        }
    }
    
    private class KeyboardBrightnessClient {
        private static let keyboardID: UInt64 = 1
        private var clientInstance: NSObject?
        private let getSelector = NSSelectorFromString("brightnessForKeyboard:")
        private let setSelector = NSSelectorFromString("setBrightness:forKeyboard:")

        init() {
            var loaded = false
            let bundlePaths = [
                "/System/Library/PrivateFrameworks/CoreBrightness.framework",
                "/System/Library/PrivateFrameworks/CoreBrightness.framework/CoreBrightness"
            ]
            for path in bundlePaths where !loaded {
                if let bundle = Bundle(path: path) {
                    loaded = bundle.load()
                }
            }
            if loaded, let cls = NSClassFromString("KeyboardBrightnessClient") as? NSObject.Type {
                clientInstance = cls.init()
            }
        }

        var isAvailable: Bool { clientInstance != nil }

        func currentBrightness() -> Float? {
            guard let clientInstance,
                  let fn: BrightnessGetter = methodIMP(on: clientInstance, selector: getSelector, as: BrightnessGetter.self)
            else { return nil }
            return fn(clientInstance, getSelector, Self.keyboardID)
        }

        func setBrightness(_ value: Float) -> Bool {
            guard let clientInstance,
                  let fn: BrightnessSetter = methodIMP(on: clientInstance, selector: setSelector, as: BrightnessSetter.self)
            else { return false }
            return fn(clientInstance, setSelector, value, Self.keyboardID).boolValue
        }

        private typealias BrightnessGetter = @convention(c) (NSObject, Selector, UInt64) -> Float
        private typealias BrightnessSetter = @convention(c) (NSObject, Selector, Float, UInt64) -> ObjCBool

        private func methodIMP<T>(on object: NSObject, selector: Selector, as type: T.Type) -> T? {
            guard let cls = object_getClass(object),
                  let method = class_getInstanceMethod(cls, selector)
            else { return nil }
            let imp = method_getImplementation(method)
            return unsafeBitCast(imp, to: type)
        }
    }

    private static let keyboardClient = KeyboardBrightnessClient()

    @objc func isKeyboardBrightnessAvailable(with reply: @escaping (Bool) -> Void) {
        reply(Self.keyboardClient.isAvailable)
    }

    @objc func currentKeyboardBrightness(with reply: @escaping (NSNumber?) -> Void) {
        reply(Self.keyboardClient.currentBrightness().map { NSNumber(value: $0) })
    }

    @objc func setKeyboardBrightness(_ value: Float, with reply: @escaping (Bool) -> Void) {
        reply(Self.keyboardClient.setBrightness(value))
    }
    // MARK: - Screen Brightness (moved from client app into helper)

    @objc func isScreenBrightnessAvailable(with reply: @escaping (Bool) -> Void) {
        var b: Float = 0
        reply(displayServicesGetBrightness(displayID: CGMainDisplayID(), out: &b) || ioServiceFor(displayID: CGMainDisplayID()) != nil)
    }

    @objc func currentScreenBrightness(with reply: @escaping (NSNumber?) -> Void) {
        var b: Float = 0
        if displayServicesGetBrightness(displayID: CGMainDisplayID(), out: &b) {
            reply(NSNumber(value: b))
            return
        }
        if let io = ioServiceFor(displayID: CGMainDisplayID()) {
            var level: Float = 0
            if IODisplayGetFloatParameter(io, 0, kIODisplayBrightnessKey as CFString, &level) == kIOReturnSuccess {
                IOObjectRelease(io)
                reply(NSNumber(value: level))
                return
            }
            IOObjectRelease(io)
        }
        reply(nil)
    }

    @objc func setScreenBrightness(_ value: Float, with reply: @escaping (Bool) -> Void) {
        let clamped = max(0, min(1, value))
        if displayServicesSetBrightness(displayID: CGMainDisplayID(), value: clamped) {
            reply(true)
            return
        }
        if let io = ioServiceFor(displayID: CGMainDisplayID()) {
            let ok = IODisplaySetFloatParameter(io, 0, kIODisplayBrightnessKey as CFString, clamped) == kIOReturnSuccess
            IOObjectRelease(io)
            reply(ok)
            return
        }
        reply(false)
    }

    // MARK: - Private helpers for DisplayServices / IOKit access
    private func displayServicesGetBrightness(displayID: CGDirectDisplayID, out: inout Float) -> Bool {
        guard let sym = dlsym(DisplayServicesHandle.handle, "DisplayServicesGetBrightness") else { return false }
        typealias Fn = @convention(c) (CGDirectDisplayID, UnsafeMutablePointer<Float>) -> Int32
        let fn = unsafeBitCast(sym, to: Fn.self)
        var tmp: Float = 0
        let r = fn(displayID, &tmp)
        if r == 0 { out = tmp; return true }
        return false
    }

    private func displayServicesSetBrightness(displayID: CGDirectDisplayID, value: Float) -> Bool {
        guard let sym = dlsym(DisplayServicesHandle.handle, "DisplayServicesSetBrightness") else { return false }
        typealias Fn = @convention(c) (CGDirectDisplayID, Float) -> Int32
        let fn = unsafeBitCast(sym, to: Fn.self)
        return fn(displayID, value) == 0
    }

    private func ioServiceFor(displayID: CGDirectDisplayID) -> io_service_t? {
        var iterator: io_iterator_t = 0
        guard IOServiceGetMatchingServices(kIOMainPortDefault, IOServiceMatching("IODisplayConnect"), &iterator) == kIOReturnSuccess else { return nil }
        defer { IOObjectRelease(iterator) }

        while case let service = IOIteratorNext(iterator), service != 0 {
            let info = IODisplayCreateInfoDictionary(service, 0).takeRetainedValue() as NSDictionary
            if let vendorID = info[kDisplayVendorID] as? UInt32,
               let productID = info[kDisplayProductID] as? UInt32,
               vendorID == CGDisplayVendorNumber(displayID),
               productID == CGDisplayModelNumber(displayID) {
                return service
            }
            IOObjectRelease(service)
        }
        return nil
    }

    // MARK: - Helper handle for private framework
    private enum DisplayServicesHandle {
        static let handle: UnsafeMutableRawPointer? = {
            let paths = [
                "/System/Library/PrivateFrameworks/DisplayServices.framework/DisplayServices",
                "/System/Library/PrivateFrameworks/DisplayServices.framework/Versions/Current/DisplayServices"
            ]
            for p in paths {
                if let h = dlopen(p, RTLD_LAZY) { return h }
            }
            return nil
        }()
    }
}

// MARK: - Temperatures

extension BoringNotchXPCHelper {
    @objc func readTemperatures(with reply: @escaping (NSDictionary?) -> Void) {
        reply(TemperatureReader.shared.read())
    }
}

/// Reads SoC and battery temperatures from the HID temperature sensors (Apple Silicon).
///
/// Reading a sensor costs ~1 ms, and there are ~40 die sensors, so each call reads only a small
/// rotating subset and reports the maximum of the most recent value of every die sensor. The
/// battery sensor changes slowly and is read every third call. Typical cost: ~2–3 ms per call.
private final class TemperatureReader {
    static let shared = TemperatureReader()

    private typealias ClientCreate = @convention(c) (CFAllocator?) -> Unmanaged<AnyObject>?
    private typealias SetMatching = @convention(c) (AnyObject, CFDictionary) -> Void
    private typealias CopyServices = @convention(c) (AnyObject) -> Unmanaged<CFArray>?
    private typealias CopyProperty = @convention(c) (AnyObject, CFString) -> Unmanaged<AnyObject>?
    private typealias CopyEvent = @convention(c) (AnyObject, Int64, Int32, Int64) -> Unmanaged<AnyObject>?
    private typealias GetFloat = @convention(c) (AnyObject, Int32) -> Double

    private static let temperatureEventType: Int64 = 15            // kIOHIDEventTypeTemperature
    private static let temperatureField = Int32(15 << 16)          // IOHIDEventFieldBase(type)
    private static let dieSensorsPerRead = 3

    private let queue = DispatchQueue(label: "BoringNotchXPCHelper.TemperatureReader")
    private var isSetUp = false
    private var copyEvent: CopyEvent?
    private var getFloat: GetFloat?
    private var client: AnyObject?
    private var dieSensors: [AnyObject] = []
    private var latestDie: [Double?] = []
    private var batterySensor: AnyObject?
    private var latestBattery: Double?
    private var nextDieIndex = 0
    private var readCount = 0

    func read() -> NSDictionary? {
        queue.sync {
            setUpIfNeeded()
            guard let copyEvent, let getFloat, !dieSensors.isEmpty || batterySensor != nil else { return nil }

            func value(of sensor: AnyObject) -> Double? {
                guard let event = copyEvent(sensor, Self.temperatureEventType, 0, 0)?.takeRetainedValue() else { return nil }
                let celsius = getFloat(event, Self.temperatureField)
                return (0...150).contains(celsius) ? celsius : nil
            }

            for _ in 0..<min(Self.dieSensorsPerRead, dieSensors.count) {
                latestDie[nextDieIndex] = value(of: dieSensors[nextDieIndex])
                nextDieIndex = (nextDieIndex + 1) % dieSensors.count
            }
            if let batterySensor, readCount % 3 == 0 {
                latestBattery = value(of: batterySensor) ?? latestBattery
            }
            readCount += 1

            let result = NSMutableDictionary()
            if let soc = latestDie.compactMap({ $0 }).max() { result["soc"] = NSNumber(value: soc) }
            if let latestBattery { result["battery"] = NSNumber(value: latestBattery) }
            return result
        }
    }

    private func setUpIfNeeded() {
        guard !isSetUp else { return }
        isSetUp = true
        guard let handle = dlopen("/System/Library/Frameworks/IOKit.framework/IOKit", RTLD_NOW),
              let createPtr = dlsym(handle, "IOHIDEventSystemClientCreate"),
              let matchingPtr = dlsym(handle, "IOHIDEventSystemClientSetMatching"),
              let servicesPtr = dlsym(handle, "IOHIDEventSystemClientCopyServices"),
              let propertyPtr = dlsym(handle, "IOHIDServiceClientCopyProperty"),
              let eventPtr = dlsym(handle, "IOHIDServiceClientCopyEvent"),
              let floatPtr = dlsym(handle, "IOHIDEventGetFloatValue")
        else { return }

        let create = unsafeBitCast(createPtr, to: ClientCreate.self)
        let setMatching = unsafeBitCast(matchingPtr, to: SetMatching.self)
        let copyServices = unsafeBitCast(servicesPtr, to: CopyServices.self)
        let copyProperty = unsafeBitCast(propertyPtr, to: CopyProperty.self)
        copyEvent = unsafeBitCast(eventPtr, to: CopyEvent.self)
        getFloat = unsafeBitCast(floatPtr, to: GetFloat.self)

        guard let client = create(kCFAllocatorDefault)?.takeRetainedValue() else { return }
        self.client = client
        // Apple vendor usage page / temperature sensor usage
        setMatching(client, ["PrimaryUsagePage": 0xff00, "PrimaryUsage": 5] as CFDictionary)
        guard let services = copyServices(client)?.takeRetainedValue() as? [AnyObject] else { return }

        for service in services {
            let name = (copyProperty(service, "Product" as CFString)?.takeRetainedValue() as? String) ?? ""
            if name.hasPrefix("PMU tdie") {
                dieSensors.append(service)
            } else if batterySensor == nil && name.hasPrefix("gas gauge battery") {
                batterySensor = service
            }
        }
        latestDie = Array(repeating: nil, count: dieSensors.count)
    }
}

// MARK: - Bluetooth batteries

extension BoringNotchXPCHelper {
    /// Batteries of connected Bluetooth devices. Called only when the notch opens (and cached by
    /// the app), never on a timer.
    @objc func readBluetoothBatteries(with reply: @escaping (NSArray?) -> Void) {
        var devices: [NSDictionary] = []
        var seenNames = Set<String>()

        // 1) Apple accessories and BLE HID devices publish BatteryPercent in the IO registry
        var iterator: io_iterator_t = 0
        if IOServiceGetMatchingServices(kIOMainPortDefault, IOServiceMatching("AppleDeviceManagementHIDEventService"), &iterator) == kIOReturnSuccess {
            while case let service = IOIteratorNext(iterator), service != 0 {
                defer { IOObjectRelease(service) }
                guard let percent = IORegistryEntryCreateCFProperty(service, "BatteryPercent" as CFString, kCFAllocatorDefault, 0)?
                        .takeRetainedValue() as? NSNumber,
                      let name = IORegistryEntryCreateCFProperty(service, "Product" as CFString, kCFAllocatorDefault, 0)?
                        .takeRetainedValue() as? String,
                      !seenNames.contains(name)
                else { continue }
                seenNames.insert(name)
                devices.append(["name": name, "kind": Self.kind(forName: name), "percent": percent])
            }
            IOObjectRelease(iterator)
        }

        // 2) Headphones (AirPods etc.) expose left/right/case levels on IOBluetoothDevice
        for case let device as IOBluetoothDevice in (IOBluetoothDevice.pairedDevices() ?? []) where device.isConnected() {
            let name = device.name ?? "Bluetooth device"
            guard !seenNames.contains(name) else { continue }
            let entry = NSMutableDictionary()
            entry["name"] = name
            entry["kind"] = Self.kind(forName: name)
            for (key, selector) in [("percent", "batteryPercentSingle"), ("left", "batteryPercentLeft"),
                                    ("right", "batteryPercentRight"), ("case", "batteryPercentCase")] {
                guard device.responds(to: NSSelectorFromString(selector)),
                      let value = device.value(forKey: selector) as? NSNumber,
                      value.intValue > 0 else { continue }
                entry[key] = value
            }
            if entry.count > 2 {
                seenNames.insert(name)
                devices.append(entry)
            }
        }
        reply(devices as NSArray)
    }

    private static func kind(forName name: String) -> String {
        let lower = name.lowercased()
        if lower.contains("airpods") || lower.contains("headphone") || lower.contains("beats") || lower.contains("buds") { return "headphones" }
        if lower.contains("keyboard") { return "keyboard" }
        if lower.contains("trackpad") { return "trackpad" }
        if lower.contains("mouse") { return "mouse" }
        return "other"
    }
}
