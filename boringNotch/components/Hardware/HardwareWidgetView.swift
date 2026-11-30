//
//  HardwareWidgetView.swift
//  boringNotch
//
//  Hardware monitor widget: CPU, memory, network, temperature and power.
//

import Defaults
import SwiftUI

/// Open-notch hardware monitor. The sampler runs only while this view is on screen.
struct HardwareWidgetView: View {
    /// Available width (the open notch's fixed content width). Tiles get exact sizes from it so a
    /// sample update is one cheap layout pass instead of flexible-frame negotiation per label.
    let width: CGFloat

    private let sampler = SystemStatsSampler.shared
    private static let spacing: CGFloat = 8

    @Default(.hardwareShowCPU) private var showCPU
    @Default(.hardwareShowMemory) private var showMemory
    @Default(.hardwareShowNetwork) private var showNetwork
    @Default(.hardwareShowTemperature) private var showTemperature
    @Default(.hardwareShowPower) private var showPower
    @Default(.hardwareSampleInterval) private var sampleInterval
    @Default(.temperatureUnit) private var temperatureUnit

    var body: some View {
        let _ = PerfLog.count("HardwareWidget.body")
        let stats = sampler.snapshot
        let visibleCount = [showCPU, showMemory, showNetwork, showTemperature, showPower].filter { $0 }.count
        let tileWidth = visibleCount > 0
            ? floor((width - Self.spacing * CGFloat(visibleCount - 1)) / CGFloat(visibleCount))
            : width
        HStack(spacing: Self.spacing) {
            if showCPU {
                StatTile(
                    title: "CPU", icon: "cpu", tint: .blue,
                    value: HardwareFormat.percent(stats.cpuUsage),
                    detail: "\(ProcessInfo.processInfo.activeProcessorCount) cores",
                    history: sampler.cpuHistory, scaleMax: 1, width: tileWidth
                )
            }
            if showMemory {
                StatTile(
                    title: "Memory", icon: "memorychip", tint: memoryTint(stats.memoryPressure),
                    value: HardwareFormat.percent(stats.memoryFraction),
                    detail: "\(HardwareFormat.gigabytes(stats.memoryUsed)) / \(HardwareFormat.gigabytes(stats.memoryTotal))",
                    history: sampler.memoryHistory, scaleMax: 1, width: tileWidth
                )
            }
            if showNetwork {
                StatTile(
                    title: "Network", icon: "arrow.up.arrow.down", tint: .green,
                    value: "↓ " + HardwareFormat.rate(stats.networkIn),
                    detail: "↑ " + HardwareFormat.rate(stats.networkOut),
                    history: sampler.networkInHistory, scaleMax: nil, width: tileWidth
                )
            }
            if showTemperature {
                StatTile(
                    title: "Temp", icon: "thermometer.medium", tint: .orange,
                    value: stats.socTemperature.map { HardwareFormat.temperature($0, unit: temperatureUnit) } ?? "—",
                    detail: stats.batteryTemperature.map { "Battery " + HardwareFormat.temperature($0, unit: temperatureUnit) } ?? "SoC",
                    history: sampler.temperatureHistory, scaleMax: nil, width: tileWidth
                )
            }
            if showPower {
                StatTile(
                    title: "Power", icon: "bolt.fill", tint: .yellow,
                    value: stats.powerWatts.map { String(format: "%.1f W", $0) } ?? "—",
                    detail: "Battery \(Int(BatteryStatusViewModel.shared.levelBattery))%",
                    history: sampler.powerHistory, scaleMax: nil, width: tileWidth
                )
            }
            if !(showCPU || showMemory || showNetwork || showTemperature || showPower) {
                Text("Choose metrics in Settings → Widgets")
                    .font(.caption)
                    .foregroundStyle(.gray)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        // Fill the full content height from the top, like the Home and Shelf widgets
        .frame(width: width, alignment: .topLeading)
        .frame(maxHeight: .infinity, alignment: .topLeading)
        .onAppear { sampler.acquire(.widget) }
        .onDisappear { sampler.release(.widget) }
        .onChange(of: sampleInterval) { sampler.settingsChanged() }
    }

    private func memoryTint(_ pressure: Int) -> Color {
        switch pressure {
        case 4: return .red
        case 2: return .yellow
        default: return .purple
        }
    }
}

/// One metric: title, current value, a detail line and a sparkline.
/// Plain value inputs, so SwiftUI skips it when nothing it shows has changed.
private struct StatTile: View {
    let title: String
    let icon: String
    let tint: Color
    let value: String
    let detail: String
    let history: SampleHistory
    /// Fixed top of the graph scale (e.g. 1 for percentages); nil scales to the history's maximum.
    let scaleMax: Float?
    let width: CGFloat

    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            Label(title, systemImage: icon)
                .font(.caption2)
                .foregroundStyle(.gray)
                .lineLimit(1)
            Text(value)
                .font(.system(.title3, design: .rounded).weight(.semibold))
                .monospacedDigit()
                .foregroundStyle(.white)
                .lineLimit(1)
            Text(detail)
                .font(.caption2)
                .monospacedDigit()
                .foregroundStyle(.gray)
                .lineLimit(1)
            Spacer(minLength: 2)
            Sparkline(values: history.ordered, scaleMax: scaleMax ?? max(history.maximum, 0.0001))
                .stroke(tint, style: StrokeStyle(lineWidth: 1.5, lineCap: .round, lineJoin: .round))
                .frame(height: 26)
        }
        .padding(8)
        .frame(width: width, alignment: .topLeading)
        .frame(maxHeight: .infinity, alignment: .topLeading)
        .background(RoundedRectangle(cornerRadius: 12).fill(Color.white.opacity(0.06)))
    }
}

/// Line graph of up to `SampleHistory.capacity` points, right-aligned so it fills as samples arrive.
private struct Sparkline: Shape {
    let values: [Float]
    let scaleMax: Float

    func path(in rect: CGRect) -> Path {
        var path = Path()
        guard values.count > 1 else { return path }
        let step = rect.width / CGFloat(SampleHistory.capacity - 1)
        let startX = rect.maxX - step * CGFloat(values.count - 1)
        for (index, value) in values.enumerated() {
            let normalized = CGFloat(min(max(value / scaleMax, 0), 1))
            let point = CGPoint(x: startX + step * CGFloat(index), y: rect.maxY - normalized * rect.height)
            if index == 0 { path.move(to: point) } else { path.addLine(to: point) }
        }
        return path
    }
}

/// Number formatting without Formatter objects (cheap to call every sample).
enum HardwareFormat {
    static func percent(_ fraction: Float) -> String {
        "\(Int((fraction * 100).rounded()))%"
    }

    static func gigabytes(_ bytes: UInt64) -> String {
        String(format: "%.1f GB", Double(bytes) / 1_073_741_824)
    }

    static func rate(_ bytesPerSecond: Double) -> String {
        switch bytesPerSecond {
        case ..<1_000: return String(format: "%.0f B/s", bytesPerSecond)
        case ..<1_000_000: return String(format: "%.0f KB/s", bytesPerSecond / 1_000)
        case ..<1_000_000_000: return String(format: "%.1f MB/s", bytesPerSecond / 1_000_000)
        default: return String(format: "%.1f GB/s", bytesPerSecond / 1_000_000_000)
        }
    }

    static func temperature(_ celsius: Double, unit: TemperatureUnit) -> String {
        switch unit {
        case .celsius: return String(format: "%.0f°", celsius)
        case .fahrenheit: return String(format: "%.0f°", celsius * 9 / 5 + 32)
        }
    }
}
