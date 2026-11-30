//
//  ClosedClockActivity.swift
//  boringNotch
//
//  Idle view for the closed notch: clock on the left, battery on the right.
//

import Defaults
import SwiftUI

/// Shown in the closed notch when nothing is playing (opt-in). The clock re-renders once a
/// minute (`.everyMinute`), or once a second only when seconds are enabled.
struct ClosedClockActivity: View {
    let closedNotchWidth: CGFloat
    let height: CGFloat

    @ObservedObject private var battery = BatteryStatusViewModel.shared
    @Default(.clockUses24Hour) private var uses24Hour
    @Default(.clockShowsSeconds) private var showsSeconds
    @Default(.clockShowsBattery) private var showsBattery

    static let sideWidth: CGFloat = 52

    private static func startOfCurrentMinute() -> Date {
        Calendar.current.dateInterval(of: .minute, for: .now)?.start ?? .now
    }

    var body: some View {
        HStack(spacing: 0) {
            // Aligned to the start of the minute, so minute ticks land exactly when the time changes
            TimelineView(.periodic(from: Self.startOfCurrentMinute(), by: showsSeconds ? 1 : 60)) { context in
                let _ = PerfLog.count("ClosedClock.tick")
                Text(ClockFormat.string(from: context.date, uses24Hour: uses24Hour, showsSeconds: showsSeconds))
                    .font(.system(size: 12, weight: .semibold, design: .rounded))
                    .monospacedDigit()
                    .foregroundStyle(.white)
                    .lineLimit(1)
            }
            .frame(width: Self.sideWidth, alignment: .leading)

            Rectangle()
                .fill(.black)
                .frame(width: closedNotchWidth - cornerRadiusInsets.closed.top)

            Group {
                if showsBattery {
                    HStack(spacing: 3) {
                        Image(systemName: batteryIcon)
                            .font(.system(size: 10, weight: .semibold))
                            .foregroundStyle(battery.isCharging ? .green : .gray)
                        Text("\(Int(battery.levelBattery))%")
                            .font(.system(size: 11, weight: .semibold, design: .rounded))
                            .monospacedDigit()
                            .foregroundStyle(.white)
                    }
                } else {
                    Color.clear
                }
            }
            .frame(width: Self.sideWidth, alignment: .trailing)
        }
        .frame(height: height, alignment: .center)
    }

    private var batteryIcon: String {
        if battery.isCharging { return "battery.100.bolt" }
        switch battery.levelBattery {
        case ..<13: return "battery.0"
        case ..<38: return "battery.25"
        case ..<63: return "battery.50"
        case ..<88: return "battery.75"
        default: return "battery.100"
        }
    }
}

/// Cached formatters for the clock (creating a DateFormatter per tick is expensive).
enum ClockFormat {
    private static var cache: [String: DateFormatter] = [:]

    static func string(from date: Date, uses24Hour: Bool, showsSeconds: Bool) -> String {
        let pattern = (uses24Hour ? "HH:mm" : "h:mm") + (showsSeconds ? ":ss" : "")
        if let formatter = cache[pattern] {
            return formatter.string(from: date)
        }
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = pattern
        cache[pattern] = formatter
        return formatter.string(from: date)
    }
}
