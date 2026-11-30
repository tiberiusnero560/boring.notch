//
//  WeatherService.swift
//  boringNotch
//
//  Current weather from Open-Meteo (free, no API key).
//

import Defaults
import Foundation
import Observation

struct WeatherSnapshot: Codable, Equatable {
    var temperature: Double          // °C
    var apparentTemperature: Double  // °C
    var humidity: Double             // %
    var windSpeed: Double            // km/h
    var weatherCode: Int             // WMO code
    var isDay: Bool
    var high: Double?                // °C
    var low: Double?                 // °C
    var precipitationChance: Double? // %
    var fetchedAt: Date
}

/// Fetches weather at most every 30 minutes, and only when the widget asks (on appear).
/// Nothing runs in the background: no timers, no requests while the widget isn't shown.
/// The last result is cached (~200 bytes) so the widget shows instantly after relaunch.
@MainActor
@Observable
final class WeatherService {
    static let shared = WeatherService()

    enum Status: Equatable {
        case idle
        case loading
        case noLocation
        case failed(String)
    }

    private(set) var snapshot: WeatherSnapshot?
    private(set) var status: Status = .idle

    @ObservationIgnored private var fetchTask: Task<Void, Never>?
    @ObservationIgnored private let session: URLSession = {
        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = 15
        config.requestCachePolicy = .reloadIgnoringLocalCacheData
        config.urlCache = nil
        return URLSession(configuration: config)
    }()

    static let refreshInterval: TimeInterval = 30 * 60

    private init() {
        if let data = Defaults[.weatherCache], let cached = try? JSONDecoder().decode(WeatherSnapshot.self, from: data) {
            snapshot = cached
        }
    }

    var hasLocation: Bool { Defaults[.weatherLatitude] != nil && Defaults[.weatherLongitude] != nil }

    /// Called when the widget appears. Fetches only if there's no data or it's older than 30 min.
    func refreshIfStale() {
        guard hasLocation else {
            status = .noLocation
            return
        }
        if let snapshot, Date().timeIntervalSince(snapshot.fetchedAt) < Self.refreshInterval {
            return
        }
        fetch()
    }

    func fetch() {
        guard let latitude = Defaults[.weatherLatitude], let longitude = Defaults[.weatherLongitude] else {
            status = .noLocation
            return
        }
        guard fetchTask == nil else { return }
        status = .loading
        fetchTask = Task { [weak self] in
            defer { self?.fetchTask = nil }
            let interval = PerfLog.begin("Weather fetch")
            do {
                let result = try await Self.requestForecast(latitude: latitude, longitude: longitude, session: self?.session ?? .shared)
                interval.end("ok")
                guard let self else { return }
                self.snapshot = result
                self.status = .idle
                Defaults[.weatherCache] = try? JSONEncoder().encode(result)
            } catch {
                interval.end("failed: \(error.localizedDescription)")
                self?.status = .failed("Couldn't load weather")
            }
        }
    }

    /// Resolves a typed city name to coordinates and stores them. Returns the display name.
    func setCity(_ query: String) async -> String? {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        var components = URLComponents(string: "https://geocoding-api.open-meteo.com/v1/search")!
        components.queryItems = [
            URLQueryItem(name: "name", value: trimmed),
            URLQueryItem(name: "count", value: "1"),
            URLQueryItem(name: "format", value: "json")
        ]
        guard let url = components.url,
              let (data, _) = try? await session.data(from: url),
              let response = try? JSONDecoder().decode(GeocodingResponse.self, from: data),
              let place = response.results?.first
        else { return nil }

        let name = [place.name, place.admin1, place.country].compactMap { $0 }.joined(separator: ", ")
        Defaults[.weatherCity] = trimmed
        Defaults[.weatherLocationName] = name
        Defaults[.weatherLatitude] = place.latitude
        Defaults[.weatherLongitude] = place.longitude
        // New location: drop the cached forecast and fetch fresh
        snapshot = nil
        Defaults[.weatherCache] = nil
        fetch()
        return name
    }

    // MARK: - Networking

    private static func requestForecast(latitude: Double, longitude: Double, session: URLSession) async throws -> WeatherSnapshot {
        var components = URLComponents(string: "https://api.open-meteo.com/v1/forecast")!
        components.queryItems = [
            URLQueryItem(name: "latitude", value: String(format: "%.3f", latitude)),
            URLQueryItem(name: "longitude", value: String(format: "%.3f", longitude)),
            URLQueryItem(name: "current", value: "temperature_2m,apparent_temperature,relative_humidity_2m,wind_speed_10m,weather_code,is_day"),
            URLQueryItem(name: "daily", value: "temperature_2m_max,temperature_2m_min,precipitation_probability_max"),
            URLQueryItem(name: "forecast_days", value: "1"),
            URLQueryItem(name: "timezone", value: "auto")
        ]
        guard let url = components.url else { throw URLError(.badURL) }
        let (data, response) = try await session.data(from: url)
        guard (response as? HTTPURLResponse)?.statusCode == 200 else { throw URLError(.badServerResponse) }
        let forecast = try JSONDecoder().decode(ForecastResponse.self, from: data)
        let current = forecast.current
        return WeatherSnapshot(
            temperature: current.temperature_2m,
            apparentTemperature: current.apparent_temperature,
            humidity: current.relative_humidity_2m,
            windSpeed: current.wind_speed_10m,
            weatherCode: current.weather_code,
            isDay: current.is_day == 1,
            high: forecast.daily?.temperature_2m_max.first ?? nil,
            low: forecast.daily?.temperature_2m_min.first ?? nil,
            precipitationChance: forecast.daily?.precipitation_probability_max?.first ?? nil,
            fetchedAt: Date()
        )
    }

    private struct ForecastResponse: Decodable {
        struct Current: Decodable {
            let temperature_2m: Double
            let apparent_temperature: Double
            let relative_humidity_2m: Double
            let wind_speed_10m: Double
            let weather_code: Int
            let is_day: Int
        }
        struct Daily: Decodable {
            let temperature_2m_max: [Double?]
            let temperature_2m_min: [Double?]
            let precipitation_probability_max: [Double?]?
        }
        let current: Current
        let daily: Daily?
    }

    private struct GeocodingResponse: Decodable {
        struct Place: Decodable {
            let name: String
            let latitude: Double
            let longitude: Double
            let country: String?
            let admin1: String?
        }
        let results: [Place]?
    }
}

/// WMO weather interpretation codes → description and SF Symbol (no image downloads).
enum WeatherCondition {
    static func describe(_ code: Int) -> String {
        switch code {
        case 0: return "Clear"
        case 1: return "Mostly clear"
        case 2: return "Partly cloudy"
        case 3: return "Overcast"
        case 45, 48: return "Fog"
        case 51, 53, 55: return "Drizzle"
        case 56, 57: return "Freezing drizzle"
        case 61, 63, 65: return "Rain"
        case 66, 67: return "Freezing rain"
        case 71, 73, 75, 77: return "Snow"
        case 80, 81, 82: return "Showers"
        case 85, 86: return "Snow showers"
        case 95: return "Thunderstorm"
        case 96, 99: return "Thunderstorm, hail"
        default: return "—"
        }
    }

    static func symbol(_ code: Int, isDay: Bool) -> String {
        switch code {
        case 0, 1: return isDay ? "sun.max.fill" : "moon.stars.fill"
        case 2: return isDay ? "cloud.sun.fill" : "cloud.moon.fill"
        case 3: return "cloud.fill"
        case 45, 48: return "cloud.fog.fill"
        case 51, 53, 55, 56, 57: return "cloud.drizzle.fill"
        case 61, 63, 65, 66, 67: return "cloud.rain.fill"
        case 71, 73, 75, 77, 85, 86: return "cloud.snow.fill"
        case 80, 81, 82: return "cloud.heavyrain.fill"
        case 95, 96, 99: return "cloud.bolt.rain.fill"
        default: return "cloud.fill"
        }
    }
}
