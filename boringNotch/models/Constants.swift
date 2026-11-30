//
//  Constants.swift
//  boringNotch
//
//  Created by Richard Kunkli on 2024. 10. 17..
//

import SwiftUI
import Defaults

private let availableDirectories = FileManager
    .default
    .urls(for: .documentDirectory, in: .userDomainMask)
let documentsDirectory = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first!
let bundleIdentifier = Bundle.main.bundleIdentifier!
let appVersion = "\(Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "") (\(Bundle.main.infoDictionary?["CFBundleVersion"] as? String ?? ""))"

let temporaryDirectory = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first!
let spacing: CGFloat = 16

struct CustomVisualizer: Codable, Hashable, Equatable, Defaults.Serializable {
    let UUID: UUID
    var name: String
    var url: URL
    var speed: CGFloat = 1.0
}

enum CalendarSelectionState: Codable, Defaults.Serializable {
    case all
    case selected(Set<String>)
}

enum HideNotchOption: String, Defaults.Serializable {
    case always
    case nowPlayingOnly
    case never
}

// Define notification names at file scope
extension Notification.Name {
    static let mediaControllerChanged = Notification.Name("mediaControllerChanged")
}

// Media controller types for selection in settings
enum MediaControllerType: String, CaseIterable, Identifiable, Defaults.Serializable {
    case nowPlaying = "Now Playing"
    case appleMusic = "Apple Music"
    case spotify = "Spotify"
    case youtubeMusic = "YouTube Music"
    
    var id: String { self.rawValue }
}

// Sneak peek styles for selection in settings
/// Open-notch background presets.
enum NotchTheme: String, CaseIterable, Identifiable, Defaults.Serializable {
    case obsidian = "Obsidian"
    case graphite = "Graphite"
    case slate = "Slate"
    case nord = "Nord"
    case evergreen = "Evergreen"
    case espresso = "Espresso"
    case plum = "Plum"
    var id: String { rawValue }

    var color: Color {
        switch self {
        case .obsidian: return .black
        case .graphite: return Color(red: 0.11, green: 0.11, blue: 0.12)
        case .slate: return Color(red: 0.12, green: 0.14, blue: 0.18)
        case .nord: return Color(red: 0.18, green: 0.20, blue: 0.25)
        case .evergreen: return Color(red: 0.08, green: 0.15, blue: 0.12)
        case .espresso: return Color(red: 0.17, green: 0.12, blue: 0.10)
        case .plum: return Color(red: 0.17, green: 0.10, blue: 0.18)
        }
    }
}

enum TemperatureUnit: String, CaseIterable, Identifiable, Defaults.Serializable {
    case celsius = "°C"
    case fahrenheit = "°F"
    var id: String { rawValue }
}

/// Metrics the hardware monitor can show (also used for the closed-notch slots).
enum HardwareMetric: String, CaseIterable, Identifiable, Defaults.Serializable {
    case cpu = "CPU"
    case memory = "Memory"
    case network = "Network"
    case temperature = "Temperature"
    case power = "Power"
    var id: String { rawValue }
}

enum SneakPeekStyle: String, CaseIterable, Identifiable, Defaults.Serializable {
    case standard = "Default"
    case inline = "Inline"
    
    var id: String { self.rawValue }
}

// Action to perform when Option (⌥) is held while pressing media keys
enum OptionKeyAction: String, CaseIterable, Identifiable, Defaults.Serializable {
    case openSettings = "Open System Settings"
    case showHUD = "Show HUD"
    case none = "No Action"

    var id: String { self.rawValue }
}

extension Defaults.Keys {
    // MARK: General
    static let menubarIcon = Key<Bool>("menubarIcon", default: true)
    static let showOnAllDisplays = Key<Bool>("showOnAllDisplays", default: false)
    static let automaticallySwitchDisplay = Key<Bool>("automaticallySwitchDisplay", default: true)
    static let releaseName = Key<String>("releaseName", default: "Flying Rabbit 🐇🪽")
    
    // MARK: Behavior
    static let minimumHoverDuration = Key<TimeInterval>("minimumHoverDuration", default: 0.3)
    static let enableHaptics = Key<Bool>("enableHaptics", default: true)
    static let openNotchOnHover = Key<Bool>("openNotchOnHover", default: true)
    static let extendHoverArea = Key<Bool>("extendHoverArea", default: false)
    static let notchHeightMode = Key<WindowHeightMode>(
        "notchHeightMode",
        default: WindowHeightMode.matchRealNotchSize
    )
    static let nonNotchHeightMode = Key<WindowHeightMode>(
        "nonNotchHeightMode",
        default: WindowHeightMode.matchMenuBar
    )
    static let nonNotchHeight = Key<CGFloat>("nonNotchHeight", default: 32)
    static let notchHeight = Key<CGFloat>("notchHeight", default: 32)
    //static let openLastTabByDefault = Key<Bool>("openLastTabByDefault", default: false)
    static let showOnLockScreen = Key<Bool>("showOnLockScreen", default: false)
    static let hideFromScreenRecording = Key<Bool>("hideFromScreenRecording", default: false)
    
    // MARK: Appearance
    static let showEmojis = Key<Bool>("showEmojis", default: false)
    //static let alwaysShowTabs = Key<Bool>("alwaysShowTabs", default: true)
    static let showMirror = Key<Bool>("showMirror", default: false)
    static let mirrorShape = Key<MirrorShapeEnum>("mirrorShape", default: MirrorShapeEnum.rectangle)
    static let settingsIconInNotch = Key<Bool>("settingsIconInNotch", default: true)
    static let lightingEffect = Key<Bool>("lightingEffect", default: true)
    static let enableShadow = Key<Bool>("enableShadow", default: true)
    static let cornerRadiusScaling = Key<Bool>("cornerRadiusScaling", default: true)

    static let showNotHumanFace = Key<Bool>("showNotHumanFace", default: false)
    static let tileShowLabels = Key<Bool>("tileShowLabels", default: false)
    static let showCalendar = Key<Bool>("showCalendar", default: false)
    static let hideCompletedReminders = Key<Bool>("hideCompletedReminders", default: true)
    static let sliderColor = Key<SliderColorEnum>(
        "sliderUseAlbumArtColor",
        default: SliderColorEnum.white
    )
    static let playerColorTinting = Key<Bool>("playerColorTinting", default: true)
    static let useMusicVisualizer = Key<Bool>("useMusicVisualizer", default: true)
    static let customVisualizers = Key<[CustomVisualizer]>("customVisualizers", default: [])
    static let selectedVisualizer = Key<CustomVisualizer?>("selectedVisualizer", default: nil)
    
    // MARK: Gestures
    static let enableGestures = Key<Bool>("enableGestures", default: true)
    static let closeGestureEnabled = Key<Bool>("closeGestureEnabled", default: true)
    static let gestureSensitivity = Key<CGFloat>("gestureSensitivity", default: 200.0)
    
    // MARK: Media playback
    static let coloredSpectrogram = Key<Bool>("coloredSpectrogram", default: true)
    static let enableSneakPeek = Key<Bool>("enableSneakPeek", default: false)
    static let sneakPeekStyles = Key<SneakPeekStyle>("sneakPeekStyles", default: .standard)
    static let waitInterval = Key<Double>("waitInterval", default: 3)
    static let showShuffleAndRepeat = Key<Bool>("showShuffleAndRepeat", default: false)
    static let enableLyrics = Key<Bool>("enableLyrics", default: false)
    static let musicControlSlots = Key<[MusicControlButton]>(
        "musicControlSlots",
        default: MusicControlButton.defaultLayout
    )
    static let musicControlSlotLimit = Key<Int>(
        "musicControlSlotLimit",
        default: MusicControlButton.defaultLayout.count
    )
    
    // MARK: Battery
    static let showPowerStatusNotifications = Key<Bool>("showPowerStatusNotifications", default: true)
    static let showBatteryIndicator = Key<Bool>("showBatteryIndicator", default: true)
    static let showBatteryPercentage = Key<Bool>("showBatteryPercentage", default: true)
    static let showPowerStatusIcons = Key<Bool>("showPowerStatusIcons", default: true)
    
    // MARK: Downloads
    static let enableDownloadListener = Key<Bool>("enableDownloadListener", default: true)
    static let enableSafariDownloads = Key<Bool>("enableSafariDownloads", default: true)
    static let selectedDownloadIndicatorStyle = Key<DownloadIndicatorStyle>("selectedDownloadIndicatorStyle", default: DownloadIndicatorStyle.progress)
    static let selectedDownloadIconStyle = Key<DownloadIconStyle>("selectedDownloadIconStyle", default: DownloadIconStyle.onlyAppIcon)
    
    // MARK: HUD
    static let hudReplacement = Key<Bool>("hudReplacement", default: false)
    static let inlineHUD = Key<Bool>("inlineHUD", default: false)
    static let enableGradient = Key<Bool>("enableGradient", default: false)
    static let systemEventIndicatorShadow = Key<Bool>("systemEventIndicatorShadow", default: false)
    static let systemEventIndicatorUseAccent = Key<Bool>("systemEventIndicatorUseAccent", default: false)
    static let showOpenNotchHUD = Key<Bool>("showOpenNotchHUD", default: true)
    static let showOpenNotchHUDPercentage = Key<Bool>("showOpenNotchHUDPercentage", default: true)
    static let showClosedNotchHUDPercentage = Key<Bool>("showClosedNotchHUDPercentage", default: false)
    // Option key modifier behaviour for media keys
    static let optionKeyAction = Key<OptionKeyAction>("optionKeyAction", default: OptionKeyAction.openSettings)
    
    // MARK: Widgets
    /// Last open widget, restored at launch when "Remember last tab" is on
    static let lastNotchView = Key<NotchViews>("lastNotchView", default: .home)

    // MARK: Theme
    /// Background of the open notch (the closed notch always stays black to match the hardware)
    static let notchTheme = Key<NotchTheme>("notchTheme", default: .obsidian)
    /// Blurred, translucent open-notch background. Costs GPU: the blur is re-rendered whenever
    /// content behind the notch changes. Mainly for displays without a notch.
    static let notchTranslucent = Key<Bool>("notchTranslucent", default: false)

    // MARK: Quick lookup
    static let enableQuickLookup = Key<Bool>("enableQuickLookup", default: false)

    // MARK: Bluetooth
    /// Battery levels of connected Bluetooth devices in the open notch header
    static let showBluetoothBattery = Key<Bool>("showBluetoothBattery", default: false)

    // MARK: Calendar
    /// Month grid instead of the week wheel + event list
    static let calendarShowsMonth = Key<Bool>("calendarShowsMonth", default: false)

    // MARK: Lyrics
    /// Show the current synced lyric line below the closed notch while music plays
    static let showClosedLyrics = Key<Bool>("showClosedLyrics", default: false)
    /// Lyric timing offset in milliseconds (positive = lyrics earlier)
    static let lyricsOffsetMs = Key<Int>("lyricsOffsetMs", default: 0)
    /// Separate offset used automatically when audio plays through Bluetooth (adds latency)
    static let lyricsBluetoothOffsetMs = Key<Int>("lyricsBluetoothOffsetMs", default: 200)
    /// Disk cache limit for fetched lyrics; 0 = off
    static let lyricsCacheLimitMB = Key<Int>("lyricsCacheLimitMB", default: 25)

    // MARK: Idle view (closed notch clock)
    static let showClosedClock = Key<Bool>("showClosedClock", default: false)
    static let clockUses24Hour = Key<Bool>("clockUses24Hour", default: false)
    static let clockShowsSeconds = Key<Bool>("clockShowsSeconds", default: false)
    static let clockShowsBattery = Key<Bool>("clockShowsBattery", default: true)
    /// Page dots in the open notch header when the tab bar is hidden
    static let showPageDots = Key<Bool>("showPageDots", default: true)

    // MARK: Privacy indicators
    /// Green (camera) / orange (microphone) dots on the closed notch while any app uses them
    static let showPrivacyIndicators = Key<Bool>("showPrivacyIndicators", default: false)

    // MARK: Weather widget
    static let showWeatherWidget = Key<Bool>("showWeatherWidget", default: false)
    static let weatherCity = Key<String>("weatherCity", default: "")
    static let weatherLocationName = Key<String>("weatherLocationName", default: "")
    static let weatherLatitude = Key<Double?>("weatherLatitude", default: nil)
    static let weatherLongitude = Key<Double?>("weatherLongitude", default: nil)
    /// The city prompt is shown at most once, ever
    static let weatherCityPromptShown = Key<Bool>("weatherCityPromptShown", default: false)
    static let weatherCache = Key<Data?>("weatherCache", default: nil)

    // MARK: Hardware monitor widget
    static let showHardwareWidget = Key<Bool>("showHardwareWidget", default: false)
    static let hardwareShowCPU = Key<Bool>("hardwareShowCPU", default: true)
    static let hardwareShowMemory = Key<Bool>("hardwareShowMemory", default: true)
    static let hardwareShowNetwork = Key<Bool>("hardwareShowNetwork", default: true)
    static let hardwareShowTemperature = Key<Bool>("hardwareShowTemperature", default: true)
    static let hardwareShowPower = Key<Bool>("hardwareShowPower", default: true)
    /// Seconds between samples while the Hardware widget is visible
    static let hardwareSampleInterval = Key<Double>("hardwareSampleInterval", default: 2)
    static let temperatureUnit = Key<TemperatureUnit>("temperatureUnit", default: .celsius)
    /// Opt-in: keep showing compact stats in the closed notch when Hardware was the last widget
    static let hardwareClosedStats = Key<Bool>("hardwareClosedStats", default: false)
    /// Seconds between samples for the closed-notch stats (kept slow to save energy)
    static let hardwareClosedInterval = Key<Double>("hardwareClosedInterval", default: 5)
    static let hardwareClosedLeftMetric = Key<HardwareMetric>("hardwareClosedLeftMetric", default: .cpu)
    static let hardwareClosedRightMetric = Key<HardwareMetric>("hardwareClosedRightMetric", default: .temperature)

    // MARK: Shelf
    static let boringShelf = Key<Bool>("boringShelf", default: true)
    static let openShelfByDefault = Key<Bool>("openShelfByDefault", default: true)
    static let shelfTapToOpen = Key<Bool>("shelfTapToOpen", default: true)
    static let quickShareProvider = Key<String>("quickShareProvider", default: QuickShareProvider.defaultProvider.id)
    static let copyOnDrag = Key<Bool>("copyOnDrag", default: false)
    static let autoRemoveShelfItems = Key<Bool>("autoRemoveShelfItems", default: false)
    static let expandedDragDetection = Key<Bool>("expandedDragDetection", default: true)
    
    // MARK: Calendar
    static let calendarSelectionState = Key<CalendarSelectionState>("calendarSelectionState", default: .all)
    static let hideAllDayEvents = Key<Bool>("hideAllDayEvents", default: false)
    static let showFullEventTitles = Key<Bool>("showFullEventTitles", default: false)
    static let autoScrollToNextEvent = Key<Bool>("autoScrollToNextEvent", default: true)
    
    // MARK: Fullscreen Media Detection
    static let hideNotchOption = Key<HideNotchOption>("hideNotchOption", default: .nowPlayingOnly)
    
    // MARK: Media Controller
    static let mediaController = Key<MediaControllerType>("mediaController", default: defaultMediaController)
    
    // MARK: Advanced Settings
    static let useCustomAccentColor = Key<Bool>("useCustomAccentColor", default: false)
    static let customAccentColorData = Key<Data?>("customAccentColorData", default: nil)
    // Show or hide the title bar
    static let hideTitleBar = Key<Bool>("hideTitleBar", default: true)
    
    // Helper to determine the default media controller based on NowPlaying deprecation status
    static var defaultMediaController: MediaControllerType {
        if MusicManager.shared.isNowPlayingDeprecated {
            return .appleMusic
        } else {
            return .nowPlaying
        }
    }

    static let didClearLegacyURLCacheV1 = Key<Bool>("didClearLegacyURLCache_v1", default: false)
}
