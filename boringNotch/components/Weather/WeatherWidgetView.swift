//
//  WeatherWidgetView.swift
//  boringNotch
//
//  Weather widget page.
//

import Defaults
import SwiftUI

/// Current conditions for the configured city. Fetches on appear when the data is older than
/// 30 minutes; otherwise it's a static view with no timers.
struct WeatherWidgetView: View {
    let width: CGFloat

    private let service = WeatherService.shared
    @Default(.temperatureUnit) private var unit
    @Default(.weatherLocationName) private var locationName

    private static let updatedFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.timeStyle = .short
        formatter.dateStyle = .none
        return formatter
    }()

    var body: some View {
        let _ = PerfLog.count("WeatherWidget.body")
        Group {
            if let weather = service.snapshot {
                content(weather)
            } else {
                placeholder
            }
        }
        // Fill the full content height from the top, like the Home and Shelf widgets
        .frame(width: width, alignment: .topLeading)
        .frame(maxHeight: .infinity, alignment: .topLeading)
        .onAppear { service.refreshIfStale() }
    }

    private func content(_ weather: WeatherSnapshot) -> some View {
        HStack(alignment: .top, spacing: 16) {
            // Current conditions
            HStack(alignment: .center, spacing: 12) {
                Image(systemName: WeatherCondition.symbol(weather.weatherCode, isDay: weather.isDay))
                    .symbolRenderingMode(.multicolor)
                    .font(.system(size: 42))
                    .frame(width: 56, height: 56)
                VStack(alignment: .leading, spacing: 2) {
                    Text(HardwareFormat.temperature(weather.temperature, unit: unit))
                        .font(.system(size: 34, weight: .semibold, design: .rounded))
                        .monospacedDigit()
                        .foregroundStyle(.white)
                    Text(WeatherCondition.describe(weather.weatherCode))
                        .font(.subheadline)
                        .foregroundStyle(.white.opacity(0.85))
                        .lineLimit(1)
                    Text(locationName.isEmpty ? "—" : locationName)
                        .font(.caption)
                        .foregroundStyle(.gray)
                        .lineLimit(1)
                }
            }
            .frame(width: width * 0.45, alignment: .leading)

            // Details
            Grid(alignment: .leading, horizontalSpacing: 14, verticalSpacing: 8) {
                GridRow {
                    detail("Feels like", HardwareFormat.temperature(weather.apparentTemperature, unit: unit), icon: "thermometer.medium")
                    detail("Humidity", "\(Int(weather.humidity.rounded()))%", icon: "humidity.fill")
                }
                GridRow {
                    detail("Wind", windText(weather.windSpeed), icon: "wind")
                    detail("High / Low", highLowText(weather), icon: "arrow.up.arrow.down")
                }
                GridRow {
                    detail("Rain", weather.precipitationChance.map { "\(Int($0))%" } ?? "—", icon: "umbrella.fill")
                    detail("Updated", Self.updatedFormatter.string(from: weather.fetchedAt), icon: "clock")
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    private func detail(_ title: String, _ value: String, icon: String) -> some View {
        HStack(spacing: 6) {
            Image(systemName: icon)
                .font(.caption)
                .foregroundStyle(.gray)
                .frame(width: 14)
            VStack(alignment: .leading, spacing: 0) {
                Text(title)
                    .font(.caption2)
                    .foregroundStyle(.gray)
                Text(value)
                    .font(.callout.weight(.medium))
                    .monospacedDigit()
                    .foregroundStyle(.white)
                    .lineLimit(1)
            }
        }
    }

    @ViewBuilder
    private var placeholder: some View {
        VStack(spacing: 6) {
            Image(systemName: "cloud.sun")
                .font(.system(size: 28))
                .foregroundStyle(.gray)
            switch service.status {
            case .noLocation:
                Text("Set your city in Settings → Widgets")
            case .failed(let message):
                Text(message)
            default:
                Text("Loading weather…")
            }
        }
        .font(.caption)
        .foregroundStyle(.gray)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private func windText(_ kmh: Double) -> String {
        unit == .fahrenheit ? String(format: "%.0f mph", kmh / 1.609) : String(format: "%.0f km/h", kmh)
    }

    private func highLowText(_ weather: WeatherSnapshot) -> String {
        guard let high = weather.high, let low = weather.low else { return "—" }
        return "\(HardwareFormat.temperature(high, unit: unit)) / \(HardwareFormat.temperature(low, unit: unit))"
    }
}
