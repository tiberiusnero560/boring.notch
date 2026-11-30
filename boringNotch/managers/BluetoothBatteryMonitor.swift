//
//  BluetoothBatteryMonitor.swift
//  boringNotch
//
//  Battery levels of connected Bluetooth devices (AirPods, Magic accessories…).
//

import Defaults
import Observation
import SwiftUI

struct BluetoothBatteryDevice: Identifiable, Equatable {
    var id: String { name }
    let name: String
    let kind: String
    let percent: Int?
    let left: Int?
    let right: Int?
    let caseLevel: Int?

    /// Single number to show: the device level, or the lower earbud for headphones.
    var displayPercent: Int? {
        if let percent { return percent }
        let buds = [left, right].compactMap { $0 }
        return buds.min()
    }

    var symbol: String {
        switch kind {
        case "headphones": return name.lowercased().contains("airpods") ? "airpods" : "headphones"
        case "keyboard": return "keyboard"
        case "mouse": return "magicmouse"
        case "trackpad": return "rectangle.and.hand.point.up.left"
        default: return "dot.radiowaves.left.and.right"
        }
    }
}

/// Reads device batteries through the XPC helper when the open notch asks for them,
/// at most once a minute. Nothing runs while the notch is closed.
@MainActor
@Observable
final class BluetoothBatteryMonitor {
    static let shared = BluetoothBatteryMonitor()

    private(set) var devices: [BluetoothBatteryDevice] = []
    @ObservationIgnored private var lastRead: Date = .distantPast
    @ObservationIgnored private var reading = false
    private static let minimumInterval: TimeInterval = 60

    private init() {}

    func refreshIfStale() {
        guard Defaults[.showBluetoothBattery], !reading,
              Date().timeIntervalSince(lastRead) >= Self.minimumInterval else { return }
        reading = true
        lastRead = Date()
        Task { [weak self] in
            let raw = await XPCHelperClient.shared.readBluetoothBatteries()
            guard let self else { return }
            self.reading = false
            let parsed = raw.compactMap { entry -> BluetoothBatteryDevice? in
                guard let name = entry["name"] as? String else { return nil }
                return BluetoothBatteryDevice(
                    name: name,
                    kind: entry["kind"] as? String ?? "other",
                    percent: (entry["percent"] as? NSNumber)?.intValue,
                    left: (entry["left"] as? NSNumber)?.intValue,
                    right: (entry["right"] as? NSNumber)?.intValue,
                    caseLevel: (entry["case"] as? NSNumber)?.intValue)
            }
            PerfLog.event("Bluetooth batteries: \(parsed.map { "\($0.name) \($0.displayPercent.map(String.init) ?? "?")%" }.joined(separator: ", "))")
            if parsed != self.devices { self.devices = parsed }
        }
    }
}

/// Compact header row: icon + percentage per device (up to 3).
struct BluetoothBatteryRow: View {
    private let monitor = BluetoothBatteryMonitor.shared

    var body: some View {
        HStack(spacing: 8) {
            ForEach(monitor.devices.prefix(3)) { device in
                if let percent = device.displayPercent {
                    HStack(spacing: 3) {
                        Image(systemName: device.symbol)
                            .font(.system(size: 11))
                        Text("\(percent)%")
                            .font(.system(size: 11, weight: .medium, design: .rounded))
                            .monospacedDigit()
                    }
                    .foregroundStyle(percent <= 20 ? .red : .white)
                    .help(helpText(device))
                }
            }
        }
        .onAppear { monitor.refreshIfStale() }
    }

    private func helpText(_ device: BluetoothBatteryDevice) -> String {
        var parts = [device.name]
        if let left = device.left { parts.append("L \(left)%") }
        if let right = device.right { parts.append("R \(right)%") }
        if let caseLevel = device.caseLevel { parts.append("Case \(caseLevel)%") }
        return parts.joined(separator: " · ")
    }
}
