//
//  PrivacyIndicatorMonitor.swift
//  boringNotch
//
//  Detects when any app is using the camera or microphone.
//

import CoreAudio
import CoreMediaIO
import Defaults
import Foundation
import Observation

/// Event-driven camera/microphone activity. Registers property listeners on every video device
/// (CoreMediaIO) and audio input device (CoreAudio) for "is running somewhere"; the system calls
/// back on change. No polling, no timers — zero cost while nothing changes.
@MainActor
@Observable
final class PrivacyIndicatorMonitor {
    static let shared = PrivacyIndicatorMonitor()

    private(set) var cameraInUse = false
    private(set) var microphoneInUse = false

    @ObservationIgnored private var isRunning = false
    @ObservationIgnored private var cameraDevices: [CMIOObjectID] = []
    @ObservationIgnored private var audioDevices: [AudioObjectID] = []
    private let listenerQueue = DispatchQueue(label: "BoringNotch.PrivacyIndicators", qos: .utility)
    @ObservationIgnored private lazy var cameraListener: CMIOObjectPropertyListenerBlock = { [weak self] _, _ in
        Task { @MainActor in self?.refreshCamera() }
    }
    @ObservationIgnored private lazy var audioListener: AudioObjectPropertyListenerBlock = { [weak self] _, _ in
        Task { @MainActor in self?.refreshMicrophone() }
    }
    @ObservationIgnored private lazy var audioDeviceListListener: AudioObjectPropertyListenerBlock = { [weak self] _, _ in
        Task { @MainActor in self?.rebuildAudioDevices() }
    }

    private init() {}

    /// Starts or stops listening to match the setting.
    func update(enabled: Bool) {
        if enabled { start() } else { stop() }
    }

    private func start() {
        guard !isRunning else { return }
        isRunning = true
        rebuildCameraDevices()
        rebuildAudioDevices()
        var listAddress = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDevices,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain)
        AudioObjectAddPropertyListenerBlock(AudioObjectID(kAudioObjectSystemObject), &listAddress, listenerQueue, audioDeviceListListener)
        PerfLog.event("Privacy indicators: listening to \(cameraDevices.count) camera(s), \(audioDevices.count) audio input(s)")
    }

    private func stop() {
        guard isRunning else { return }
        isRunning = false
        removeCameraListeners()
        removeAudioListeners()
        var listAddress = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDevices,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain)
        AudioObjectRemovePropertyListenerBlock(AudioObjectID(kAudioObjectSystemObject), &listAddress, listenerQueue, audioDeviceListListener)
        cameraInUse = false
        microphoneInUse = false
    }

    // MARK: - Camera (CoreMediaIO)

    private static var cameraRunningAddress = CMIOObjectPropertyAddress(
        mSelector: CMIOObjectPropertySelector(kCMIODevicePropertyDeviceIsRunningSomewhere),
        mScope: CMIOObjectPropertyScope(kCMIOObjectPropertyScopeWildcard),
        mElement: CMIOObjectPropertyElement(kCMIOObjectPropertyElementWildcard))

    private func rebuildCameraDevices() {
        removeCameraListeners()
        var address = CMIOObjectPropertyAddress(
            mSelector: CMIOObjectPropertySelector(kCMIOHardwarePropertyDevices),
            mScope: CMIOObjectPropertyScope(kCMIOObjectPropertyScopeGlobal),
            mElement: CMIOObjectPropertyElement(kCMIOObjectPropertyElementMain))
        var size: UInt32 = 0
        guard CMIOObjectGetPropertyDataSize(CMIOObjectID(kCMIOObjectSystemObject), &address, 0, nil, &size) == 0, size > 0 else { return }
        var devices = [CMIOObjectID](repeating: 0, count: Int(size) / MemoryLayout<CMIOObjectID>.size)
        var used: UInt32 = 0
        guard CMIOObjectGetPropertyData(CMIOObjectID(kCMIOObjectSystemObject), &address, 0, nil, size, &used, &devices) == 0 else { return }
        cameraDevices = devices
        for device in devices {
            CMIOObjectAddPropertyListenerBlock(device, &Self.cameraRunningAddress, listenerQueue, cameraListener)
        }
        refreshCamera()
    }

    private func removeCameraListeners() {
        for device in cameraDevices {
            CMIOObjectRemovePropertyListenerBlock(device, &Self.cameraRunningAddress, listenerQueue, cameraListener)
        }
        cameraDevices = []
    }

    private func refreshCamera() {
        let inUse = cameraDevices.contains { device in
            var running: UInt32 = 0
            var used: UInt32 = 0
            let size = UInt32(MemoryLayout<UInt32>.size)
            return CMIOObjectGetPropertyData(device, &Self.cameraRunningAddress, 0, nil, size, &used, &running) == 0 && running != 0
        }
        if inUse != cameraInUse {
            cameraInUse = inUse
            PerfLog.event("Privacy indicators: camera \(inUse ? "in use" : "off")")
        }
    }

    // MARK: - Microphone (CoreAudio)

    private static var audioRunningAddress = AudioObjectPropertyAddress(
        mSelector: kAudioDevicePropertyDeviceIsRunningSomewhere,
        mScope: kAudioObjectPropertyScopeGlobal,
        mElement: kAudioObjectPropertyElementMain)

    private func rebuildAudioDevices() {
        removeAudioListeners()
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDevices,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain)
        var size: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(AudioObjectID(kAudioObjectSystemObject), &address, 0, nil, &size) == noErr, size > 0 else { return }
        var devices = [AudioObjectID](repeating: 0, count: Int(size) / MemoryLayout<AudioObjectID>.size)
        guard AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &address, 0, nil, &size, &devices) == noErr else { return }
        // Only devices with input streams (microphones)
        audioDevices = devices.filter(Self.hasInputStreams)
        for device in audioDevices {
            AudioObjectAddPropertyListenerBlock(device, &Self.audioRunningAddress, listenerQueue, audioListener)
        }
        refreshMicrophone()
    }

    private func removeAudioListeners() {
        for device in audioDevices {
            AudioObjectRemovePropertyListenerBlock(device, &Self.audioRunningAddress, listenerQueue, audioListener)
        }
        audioDevices = []
    }

    private static func hasInputStreams(_ device: AudioObjectID) -> Bool {
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyStreams,
            mScope: kAudioDevicePropertyScopeInput,
            mElement: kAudioObjectPropertyElementMain)
        var size: UInt32 = 0
        return AudioObjectGetPropertyDataSize(device, &address, 0, nil, &size) == noErr && size > 0
    }

    private func refreshMicrophone() {
        let inUse = audioDevices.contains { device in
            var running: UInt32 = 0
            var size = UInt32(MemoryLayout<UInt32>.size)
            return AudioObjectGetPropertyData(device, &Self.audioRunningAddress, 0, nil, &size, &running) == noErr && running != 0
        }
        if inUse != microphoneInUse {
            microphoneInUse = inUse
            PerfLog.event("Privacy indicators: microphone \(inUse ? "in use" : "off")")
        }
    }
}
