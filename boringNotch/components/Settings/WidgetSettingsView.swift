//
//  WidgetSettingsView.swift
//  boringNotch
//
//  Settings for the notch widgets and the hardware monitor.
//

import Defaults
import KeyboardShortcuts
import SwiftUI

struct WidgetSettings: View {
    @ObservedObject private var coordinator = BoringViewCoordinator.shared
    @Default(.showHardwareWidget) private var showHardwareWidget
    @Default(.showWeatherWidget) private var showWeatherWidget
    @Default(.notchTheme) private var notchTheme
    @Default(.weatherCity) private var weatherCity
    @Default(.weatherLocationName) private var weatherLocationName
    @Default(.weatherCityPromptShown) private var weatherCityPromptShown
    @State private var cityDraft = ""
    @State private var showCityPrompt = false
    @State private var cityLookupFailed = false
    @State private var isLookingUpCity = false
    @Default(.hardwareSampleInterval) private var sampleInterval
    @Default(.temperatureUnit) private var temperatureUnit
    @Default(.hardwareClosedStats) private var closedStats
    @Default(.hardwareClosedInterval) private var closedInterval
    @Default(.hardwareClosedLeftMetric) private var closedLeftMetric
    @Default(.hardwareClosedRightMetric) private var closedRightMetric

    private func lookUpCity() {
        let query = cityDraft
        guard !query.trimmingCharacters(in: .whitespaces).isEmpty else { return }
        isLookingUpCity = true
        cityLookupFailed = false
        Task {
            let name = await WeatherService.shared.setCity(query)
            isLookingUpCity = false
            cityLookupFailed = name == nil
        }
    }

    var body: some View {
        Form {
            Section {
                Toggle("Home (music & calendar)", isOn: .constant(true))
                    .disabled(true)
                Defaults.Toggle(key: .boringShelf) {
                    Text("Shelf")
                }
                Defaults.Toggle(key: .showWeatherWidget) {
                    Text("Weather")
                }
                .onChange(of: showWeatherWidget) { _, enabled in
                    // Ask for a city once, the first time Weather is enabled without one
                    if enabled && weatherCity.isEmpty && !weatherCityPromptShown {
                        weatherCityPromptShown = true
                        cityDraft = ""
                        showCityPrompt = true
                    }
                }
                Defaults.Toggle(key: .showHardwareWidget) {
                    Text("Hardware monitor")
                }
            } header: {
                Text("Widgets")
            } footer: {
                Text("Swipe left or right with two fingers over the open notch to switch between widgets.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            Section {
                Defaults.Toggle(key: .showClosedClock) {
                    Text("Show clock when nothing is playing")
                }
                Defaults.Toggle(key: .clockUses24Hour) { Text("24-hour time") }
                Defaults.Toggle(key: .clockShowsSeconds) { Text("Show seconds") }
                Defaults.Toggle(key: .clockShowsBattery) { Text("Show battery") }
                Defaults.Toggle(key: .showPageDots) { Text("Show page dots when tabs are hidden") }
            } header: {
                Text("Idle view")
            } footer: {
                Text("The clock updates once a minute. Showing seconds updates it every second, which uses slightly more energy.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            Section {
                Picker("Open notch theme", selection: $notchTheme) {
                    ForEach(NotchTheme.allCases) { theme in
                        HStack {
                            Circle().fill(theme.color).frame(width: 10, height: 10)
                                .overlay(Circle().stroke(Color.white.opacity(0.3), lineWidth: 0.5))
                            Text(theme.rawValue)
                        }
                        .tag(theme)
                    }
                }
                Defaults.Toggle(key: .notchTranslucent) {
                    Text("Translucent background (blur)")
                }
            } header: {
                Text("Appearance")
            } footer: {
                Text("The closed notch always stays black to blend with the hardware notch. Translucency re-renders the blur whenever content behind the notch changes, so it uses more GPU and energy; it suits displays without a notch best.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            Section {
                Defaults.Toggle(key: .enableQuickLookup) {
                    Text("Quick lookup")
                }
            } header: {
                Text("Quick lookup")
            } footer: {
                Text("Press \(KeyboardShortcuts.getShortcut(for: .quickLookup)?.description ?? "the Quick Lookup shortcut") to look up a word or phrase. Definitions come from the macOS dictionary, offline; Wikipedia is only queried when you ask. Change the shortcut in Settings → Shortcuts.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            Section {
                Defaults.Toggle(key: .showBluetoothBattery) {
                    Text("Show Bluetooth device batteries")
                }
            } header: {
                Text("Bluetooth")
            } footer: {
                Text("Shows AirPods, keyboard, mouse and trackpad battery levels in the open notch. Read when the notch opens, at most once a minute. macOS asks for Bluetooth permission the first time.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            Section {
                Defaults.Toggle(key: .showPrivacyIndicators) {
                    Text("Show camera & microphone indicators")
                }
            } header: {
                Text("Privacy indicators")
            } footer: {
                Text("A green dot (camera) or orange dot (microphone) appears beside the closed notch while any app is using them. Uses system notifications, with no polling.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            Section {
                HStack {
                    TextField("City", text: $cityDraft, prompt: Text("e.g. London"))
                        .onSubmit { lookUpCity() }
                    Button(isLookingUpCity ? "Looking up…" : "Set") { lookUpCity() }
                        .disabled(isLookingUpCity || cityDraft.trimmingCharacters(in: .whitespaces).isEmpty)
                }
                if cityLookupFailed {
                    Text("Couldn't find that city. Try adding the country, e.g. \"Paris, France\".")
                        .font(.caption)
                        .foregroundStyle(.red)
                } else if !weatherLocationName.isEmpty {
                    Text("Showing weather for \(weatherLocationName)")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                Picker("Temperature unit", selection: $temperatureUnit) {
                    ForEach(TemperatureUnit.allCases) { unit in
                        Text(unit.rawValue).tag(unit)
                    }
                }
            } header: {
                Text("Weather")
            } footer: {
                Text("Weather comes from Open-Meteo and refreshes at most every 30 minutes, only while the widget is shown.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            .disabled(!showWeatherWidget)

            Section {
                Defaults.Toggle(key: .hardwareShowCPU) { Text("CPU usage") }
                Defaults.Toggle(key: .hardwareShowMemory) { Text("Memory") }
                Defaults.Toggle(key: .hardwareShowNetwork) { Text("Network") }
                Defaults.Toggle(key: .hardwareShowTemperature) { Text("Temperature") }
                Defaults.Toggle(key: .hardwareShowPower) { Text("Power draw") }
                Picker("Update every", selection: $sampleInterval) {
                    Text("1 second").tag(1.0)
                    Text("2 seconds").tag(2.0)
                    Text("5 seconds").tag(5.0)
                }
            } header: {
                Text("Hardware monitor")
            } footer: {
                Text("Stats are only measured while the hardware monitor is on screen. Temperature updates every 5 seconds.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            .disabled(!showHardwareWidget)

            Section {
                Toggle("Show stats in the closed notch", isOn: $closedStats)
                    .onChange(of: closedStats) { _, enabled in
                        // Closed-notch stats follow the last open widget, which needs "Remember last tab"
                        if enabled && !coordinator.openLastTabByDefault {
                            coordinator.openLastTabByDefault = true
                        }
                    }
                Toggle("Remember last tab", isOn: $coordinator.openLastTabByDefault)
                Picker("Left side", selection: $closedLeftMetric) {
                    ForEach(HardwareMetric.allCases) { metric in
                        Text(metric.rawValue).tag(metric)
                    }
                }
                .disabled(!closedStats)
                Picker("Right side", selection: $closedRightMetric) {
                    ForEach(HardwareMetric.allCases) { metric in
                        Text(metric.rawValue).tag(metric)
                    }
                }
                .disabled(!closedStats)
                Picker("Update every", selection: $closedInterval) {
                    Text("2 seconds").tag(2.0)
                    Text("5 seconds").tag(5.0)
                    Text("10 seconds").tag(10.0)
                }
                .disabled(!closedStats)
            } header: {
                Text("Closed notch")
            } footer: {
                Text("When the hardware monitor was the last widget you had open, the closed notch keeps showing two stats instead of the music activity. This measures in the background, so a slower update rate uses less energy.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            .disabled(!showHardwareWidget)
        }
        .onAppear { cityDraft = weatherCity }
        .alert("Weather location", isPresented: $showCityPrompt) {
            TextField("City", text: $cityDraft)
            Button("Set") { lookUpCity() }
            Button("Not now", role: .cancel) {}
        } message: {
            Text("Enter your city for the weather widget. You can change it later here in Settings → Widgets.")
        }
        .onChange(of: sampleInterval) { SystemStatsSampler.shared.settingsChanged() }
        .onChange(of: closedInterval) { SystemStatsSampler.shared.settingsChanged() }
        .accentColor(.effectiveAccent)
        .navigationTitle("Widgets")
    }
}

/// Lyrics options shown in Settings → Media (closed-notch line, sync offsets, cache).
struct LyricsSettingsRows: View {
    @Default(.lyricsOffsetMs) private var offset
    @Default(.lyricsBluetoothOffsetMs) private var bluetoothOffset
    @Default(.lyricsCacheLimitMB) private var cacheLimit
    @State private var usage = ""

    var body: some View {
        Defaults.Toggle(key: .showClosedLyrics) {
            Text("Show current lyric line below the closed notch")
        }
        Stepper(value: $offset, in: -3000...3000, step: 50) {
            HStack {
                Text("Lyrics sync offset")
                Spacer()
                Text("\(offset) ms").foregroundStyle(.secondary).monospacedDigit()
            }
        }
        Stepper(value: $bluetoothOffset, in: -3000...3000, step: 50) {
            HStack {
                Text("Bluetooth audio offset")
                Spacer()
                Text("\(bluetoothOffset) ms").foregroundStyle(.secondary).monospacedDigit()
            }
        }
        Picker("Lyrics cache", selection: $cacheLimit) {
            Text("Off").tag(0)
            Text("10 MB").tag(10)
            Text("25 MB").tag(25)
            Text("100 MB").tag(100)
        }
        .onChange(of: cacheLimit) { LyricsCache.enforceLimit() }
        HStack {
            Text(usage.isEmpty ? " " : usage)
                .font(.caption)
                .foregroundStyle(.secondary)
            Spacer()
            Button("Clear lyrics cache") {
                LyricsCache.clear()
                usage = "0 songs, 0 KB"
            }
        }
        .task {
            let (files, bytes) = await LyricsCache.usage()
            usage = "\(files) songs, \(bytes / 1024) KB"
        }
    }
}
