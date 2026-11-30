//
//  HardwareClosedActivity.swift
//  boringNotch
//
//  Two compact hardware stats on either side of the closed notch (opt-in).
//

import Defaults
import SwiftUI

/// Closed-notch counterpart of the hardware monitor. Samples slowly (Settings → Widgets → Closed
/// notch interval, default 5 s) and only while it's on screen.
struct HardwareClosedActivity: View {
    let closedNotchWidth: CGFloat
    let height: CGFloat

    private let sampler = SystemStatsSampler.shared
    @Default(.hardwareClosedLeftMetric) private var leftMetric
    @Default(.hardwareClosedRightMetric) private var rightMetric
    @Default(.temperatureUnit) private var temperatureUnit

    static let sideWidth: CGFloat = 46

    var body: some View {
        let _ = PerfLog.count("HardwareClosed.body")
        HStack(spacing: 0) {
            metricLabel(leftMetric)
                .frame(width: Self.sideWidth, alignment: .leading)
            Rectangle()
                .fill(.black)
                .frame(width: closedNotchWidth - cornerRadiusInsets.closed.top)
            metricLabel(rightMetric)
                .frame(width: Self.sideWidth, alignment: .trailing)
        }
        .frame(height: height, alignment: .center)
        .onAppear { sampler.acquire(.closedNotch) }
        .onDisappear { sampler.release(.closedNotch) }
    }

    private func metricLabel(_ metric: HardwareMetric) -> some View {
        HStack(spacing: 3) {
            Image(systemName: icon(for: metric))
                .font(.system(size: 9, weight: .semibold))
                .foregroundStyle(.gray)
            Text(value(for: metric))
                .font(.system(size: 11, weight: .semibold, design: .rounded))
                .monospacedDigit()
                .foregroundStyle(.white)
                .lineLimit(1)
                .minimumScaleFactor(0.7)
        }
    }

    private func icon(for metric: HardwareMetric) -> String {
        switch metric {
        case .cpu: return "cpu"
        case .memory: return "memorychip"
        case .network: return "arrow.down"
        case .temperature: return "thermometer.medium"
        case .power: return "bolt.fill"
        }
    }

    private func value(for metric: HardwareMetric) -> String {
        let stats = sampler.snapshot
        switch metric {
        case .cpu: return HardwareFormat.percent(stats.cpuUsage)
        case .memory: return HardwareFormat.percent(stats.memoryFraction)
        case .network: return HardwareFormat.compactRate(stats.networkIn)
        case .temperature: return stats.socTemperature.map { HardwareFormat.temperature($0, unit: temperatureUnit) } ?? "—"
        case .power: return stats.powerWatts.map { String(format: "%.0fW", $0) } ?? "—"
        }
    }
}

extension HardwareFormat {
    /// Very short rate for the closed notch, e.g. "820K", "1.2M".
    static func compactRate(_ bytesPerSecond: Double) -> String {
        switch bytesPerSecond {
        case ..<1_000: return String(format: "%.0fB", bytesPerSecond)
        case ..<1_000_000: return String(format: "%.0fK", bytesPerSecond / 1_000)
        default: return String(format: "%.1fM", bytesPerSecond / 1_000_000)
        }
    }
}
