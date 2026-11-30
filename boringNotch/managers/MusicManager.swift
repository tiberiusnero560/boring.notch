//
//  MusicManager.swift
//  boringNotch
//
//  Created by Harsh Vardhan  Goswami  on 03/08/24.
//
import AppKit
import Combine
import Defaults
import Observation
import os
import SwiftUI

private let musicLog = Logger(subsystem: "com.theboringteam.boringnotch", category: "Music")

let defaultImage: NSImage = .init(
    systemSymbolName: "heart.fill",
    accessibilityDescription: "Album Art"
)!

/// Uses Observation (`@Observable`) rather than `ObservableObject` so that each view only
/// re-renders when a property it actually reads changes. For example, playback-position updates
/// (`elapsedTime`/`timestampDate`) no longer invalidate the closed-notch live activity.
@MainActor
@Observable
final class MusicManager {
    // MARK: - Properties
    static let shared = MusicManager()
    @ObservationIgnored private var cancellables = Set<AnyCancellable>()
    @ObservationIgnored private var controllerCancellables = Set<AnyCancellable>()
    @ObservationIgnored private var debounceIdleTask: Task<Void, Never>?

    // Helper to check if macOS has removed support for NowPlayingController
    // Written once during startup; read from nonisolated contexts (e.g. Defaults key defaults)
    @ObservationIgnored nonisolated(unsafe) public private(set) var isNowPlayingDeprecated: Bool = false
    @ObservationIgnored private let mediaChecker = MediaChecker()

    // Active controller
    @ObservationIgnored private var activeController: (any MediaControllerProtocol)?

    // Observed properties for UI
    var songTitle: String = "I'm Handsome"
    var artistName: String = "Me"
    var albumArt: NSImage = defaultImage
    /// Small pre-blurred copy of the album art used for the open-notch glow effect.
    var albumArtGlow: NSImage? = nil
    var isPlaying = false
    var album: String = "Self Love"
    var isPlayerIdle: Bool = true
    var avgColor: NSColor = .white
    var bundleIdentifier: String? = nil
    var songDuration: TimeInterval = 0
    var elapsedTime: TimeInterval = 0
    var timestampDate: Date = .init()
    var playbackRate: Double = 1
    var isShuffled: Bool = false
    var repeatMode: RepeatMode = .off
    var volume: Double = 0.5
    var volumeControlSupported: Bool = true
    var usingAppIconForArtwork: Bool = false
    var currentLyrics: String = ""
    var isFetchingLyrics: Bool = false
    var syncedLyrics: [(time: Double, text: String)] = []
    var canFavoriteTrack: Bool = false
    var isFavoriteTrack: Bool = false

    @ObservationIgnored private var coordinator: BoringViewCoordinator { BoringViewCoordinator.shared }

    /// Fingerprint of the last artwork bytes, used for change detection. Storing a hash instead
    /// of the bytes themselves avoids keeping a ~1 MB copy of the raw artwork alive.
    @ObservationIgnored private var artworkFingerprint: Int? = nil
    /// Pending app-icon fallback for tracks that arrive without artwork. Delayed because
    /// MediaRemote often sends the metadata first and the artwork a few hundred ms later.
    @ObservationIgnored private var appIconFallbackTask: Task<Void, Never>?
    /// Pending "paused" state; cancelled if playback resumes within `pauseDebounce`.
    @ObservationIgnored private var pauseDebounceTask: Task<Void, Never>?
    private static let pauseDebounce: Duration = .milliseconds(250)
    private static let appIconFallbackDelay: Duration = .milliseconds(500)

    // Store last values at the time artwork was changed
    @ObservationIgnored private var lastArtworkTitle: String = "I'm Handsome"
    @ObservationIgnored private var lastArtworkArtist: String = "Me"
    @ObservationIgnored private var lastArtworkAlbum: String = "Self Love"
    @ObservationIgnored private var lastArtworkBundleIdentifier: String? = nil

    /// Incremented for every artwork decode so stale background decodes are discarded.
    @ObservationIgnored private var artworkGeneration: Int = 0

    // Lyrics are fetched lazily: only when the notch is open (or opens) for the current track.
    @ObservationIgnored private var pendingLyricsRequest: (bundleIdentifier: String?, title: String, artist: String)?
    @ObservationIgnored private var lyricsTask: Task<Void, Never>?
    /// Whether any notch UI is currently expanded; set by `BoringViewModel`.
    @ObservationIgnored private var isNotchExpanded: Bool = false

    // Throttle for forced refreshes triggered by opening the notch
    @ObservationIgnored private var lastForcedUpdate: Date = .distantPast
    private static let forcedUpdateMinimumInterval: TimeInterval = 2

    private static let lrcTimestampRegex = try? NSRegularExpression(pattern: #"\[(\d{1,2}):(\d{2})(?:\.(\d{1,2}))?\]"#)

    // MARK: - Initialization
    init() {
        // Listen for changes to the default controller preference
        NotificationCenter.default.publisher(for: Notification.Name.mediaControllerChanged)
            .sink { [weak self] _ in
                self?.setActiveControllerBasedOnPreference()
            }
            .store(in: &cancellables)

        // Initialize deprecation check asynchronously
        Task { @MainActor in
            do {
                self.isNowPlayingDeprecated = try await self.mediaChecker.checkDeprecationStatus()
                musicLog.debug("Deprecation check completed: \(self.isNowPlayingDeprecated)")
            } catch {
                musicLog.error("Failed to check deprecation status: \(error.localizedDescription). Defaulting to false.")
                self.isNowPlayingDeprecated = false
            }
            
            // Initialize the active controller after deprecation check
            self.setActiveControllerBasedOnPreference()
        }
    }

    public func destroy() {
        debounceIdleTask?.cancel()
        lyricsTask?.cancel()
        cancellables.removeAll()
        controllerCancellables.removeAll()

        // Release active controller
        activeController = nil
    }

    // MARK: - Setup Methods
    private func createController(for type: MediaControllerType) -> (any MediaControllerProtocol)? {
        // Cleanup previous controller
        if activeController != nil {
            controllerCancellables.removeAll()
            activeController = nil
        }

        let newController: (any MediaControllerProtocol)?

        switch type {
        case .nowPlaying:
            // Only create NowPlayingController if not deprecated on this macOS version
            if !self.isNowPlayingDeprecated {
                newController = NowPlayingController()
            } else {
                return nil
            }
        case .appleMusic:
            newController = AppleMusicController()
        case .spotify:
            newController = SpotifyController()
        case .youtubeMusic:
            newController = YouTubeMusicController()
        }

        // Set up state observation for the new controller
        if let controller = newController {
            controller.playbackStatePublisher
                .receive(on: DispatchQueue.main)
                .sink { [weak self] state in
                    guard let self = self,
                          self.activeController === controller else { return }
                    self.updateFromPlaybackState(state)
                }
                .store(in: &controllerCancellables)
        }

        return newController
    }

    private func setActiveControllerBasedOnPreference() {
        let preferredType = Defaults[.mediaController]
        musicLog.debug("Preferred media controller: \(String(describing: preferredType))")

        // If NowPlaying is deprecated but that's the preference, use Apple Music instead
        let controllerType = (self.isNowPlayingDeprecated && preferredType == .nowPlaying)
            ? .appleMusic
            : preferredType

        if let controller = createController(for: controllerType) {
            setActiveController(controller)
        } else if controllerType != .appleMusic, let fallbackController = createController(for: .appleMusic) {
            // Fallback to Apple Music if preferred controller couldn't be created
            setActiveController(fallbackController)
        }
    }

    private func setActiveController(_ controller: any MediaControllerProtocol) {
        // Set new active controller
        activeController = controller
        
        self.canFavoriteTrack = controller.supportsFavorite

        // Get current state from active controller
        forceUpdate()
    }

    // MARK: - Update Methods

    @MainActor
    private func applyPlaybackChange(isPlaying: Bool) {
        guard isPlaying != self.isPlaying else { return }
        musicLog.debug("Playback state changed: \(isPlaying ? "Playing" : "Paused")")
        PerfLog.count(isPlaying ? "Music.play" : "Music.pause")
        withAnimation(.smooth) {
            self.isPlaying = isPlaying
            self.updateIdleState(state: isPlaying)
        }
    }

    @MainActor
    private func updateFromPlaybackState(_ state: PlaybackState) {
        PerfLog.count("Music.playbackUpdate")
        // Check for playback state changes (playing/paused).
        // Players often flip Paused/Playing several times within a few hundred ms around a
        // track change. Each flip animates the open player (overlay, scale, glow), which caused
        // ~100 MB transient render memory spikes. "Playing" applies immediately; "Paused" only
        // once it has held for `pauseDebounce`.
        if state.isPlaying {
            pauseDebounceTask?.cancel()
            pauseDebounceTask = nil
            if !self.isPlaying {
                applyPlaybackChange(isPlaying: true)
                if !state.title.isEmpty && !state.artist.isEmpty {
                    self.updateSneakPeek()
                }
            }
        } else if self.isPlaying && pauseDebounceTask == nil {
            pauseDebounceTask = Task { @MainActor [weak self] in
                try? await Task.sleep(for: Self.pauseDebounce)
                guard let self, !Task.isCancelled else { return }
                self.pauseDebounceTask = nil
                self.applyPlaybackChange(isPlaying: false)
            }
        }

        // Check for changes in track metadata using last artwork change values
        let titleChanged = state.title != self.lastArtworkTitle
        let artistChanged = state.artist != self.lastArtworkArtist
        let albumChanged = state.album != self.lastArtworkAlbum
        let bundleChanged = state.bundleIdentifier != self.lastArtworkBundleIdentifier

        // Check for artwork changes
        let incomingFingerprint = state.artwork.map(Self.fingerprint(of:))
        let artworkChanged = incomingFingerprint != nil && incomingFingerprint != self.artworkFingerprint
        if incomingFingerprint != nil {
            // Artwork arrived (new or unchanged); no fallback needed
            appIconFallbackTask?.cancel()
            appIconFallbackTask = nil
        }
        let hasContentChange = titleChanged || artistChanged || albumChanged || artworkChanged || bundleChanged

        // Handle artwork and visual transitions for changed content
        if hasContentChange {
            PerfLog.event("Track change: \"\(state.title)\" by \(state.artist) [\(state.bundleIdentifier)] artwork=\(state.artwork.map { "\($0.count / 1024) KB" } ?? "none")")
            if artworkChanged, let artwork = state.artwork {
                self.artworkFingerprint = incomingFingerprint
                self.updateArtwork(artwork)
            } else if state.artwork == nil {
                // Use the app icon if the track still has no artwork shortly after changing.
                // Showing it immediately caused an icon flash (and a re-decode) on most track changes.
                scheduleAppIconFallback(bundleIdentifier: state.bundleIdentifier)
            }

            // Artwork change detection no longer depends on these, so always record the latest track
            let metadataChanged = titleChanged || artistChanged || albumChanged || bundleChanged
            self.lastArtworkTitle = state.title
            self.lastArtworkArtist = state.artist
            self.lastArtworkAlbum = state.album
            self.lastArtworkBundleIdentifier = state.bundleIdentifier

            if metadataChanged {
                // Only update sneak peek if there's actual content and something changed.
                // `self.isPlaying` covers the brief "paused" flicker players report during a
                // track change, which the pause debounce deliberately doesn't apply.
                let effectivelyPlaying = state.isPlaying || self.isPlaying
                if !state.title.isEmpty && !state.artist.isEmpty && effectivelyPlaying {
                    self.updateSneakPeek()
                }

                // Queue lyrics for the new track; they're only fetched while the notch is open
                self.scheduleLyrics(bundleIdentifier: state.bundleIdentifier, title: state.title, artist: state.artist)
            }
        }

        let timeChanged = state.currentTime != self.elapsedTime
        let durationChanged = state.duration != self.songDuration
        let playbackRateChanged = state.playbackRate != self.playbackRate
        let shuffleChanged = state.isShuffled != self.isShuffled
        let repeatModeChanged = state.repeatMode != self.repeatMode
        let volumeChanged = state.volume != self.volume
        
        if state.title != self.songTitle {
            self.songTitle = state.title
        }

        if state.artist != self.artistName {
            self.artistName = state.artist
        }

        if state.album != self.album {
            self.album = state.album
        }

        if timeChanged {
            self.elapsedTime = state.currentTime
        }

        if durationChanged {
            self.songDuration = state.duration
        }

        if playbackRateChanged {
            self.playbackRate = state.playbackRate
        }
        
        if shuffleChanged {
            self.isShuffled = state.isShuffled
        }

        if state.bundleIdentifier != self.bundleIdentifier {
            self.bundleIdentifier = state.bundleIdentifier
            // Update volume control support from active controller
            self.volumeControlSupported = activeController?.supportsVolumeControl ?? false
        }

        if repeatModeChanged {
            self.repeatMode = state.repeatMode
        }
        if state.isFavorite != self.isFavoriteTrack {
            self.isFavoriteTrack = state.isFavorite
        }
        
        if volumeChanged {
            self.volume = state.volume
        }
        
        // Only assign when changed: every assignment notifies observers
        if state.lastUpdated != self.timestampDate {
            self.timestampDate = state.lastUpdated
        }
    }

    func toggleFavoriteTrack() {
        guard canFavoriteTrack else { return }
        // Toggle based on current state
        setFavorite(!isFavoriteTrack)
    }

    @MainActor
    private func toggleAppleMusicFavorite() async {
        let runningApps = NSRunningApplication.runningApplications(withBundleIdentifier: "com.apple.Music")
        guard !runningApps.isEmpty else { return }

        let script = """
        tell application \"Music\"
            if it is running then
                try
                    set loved of current track to (not loved of current track)
                    return loved of current track
                on error
                    return false
                end try
            else
                return false
            end if
        end tell
        """

        if let result = try? await AppleScriptHelper.execute(script) {
            let loved = result.booleanValue
            self.isFavoriteTrack = loved
            self.forceUpdate()
        }
    }

    func setFavorite(_ favorite: Bool) {
        guard canFavoriteTrack else { return }
        guard let controller = activeController else { return }

        Task { @MainActor in
            await controller.setFavorite(favorite)
            try? await Task.sleep(for: .milliseconds(150))
            await controller.updatePlaybackInfo()
        }
    }

    /// Placeholder dislike function
    func dislikeCurrentTrack() {
        setFavorite(false)
    }

    // MARK: - Notch lifecycle

    /// Called when a notch expands. Refreshes playback info (throttled) and fetches
    /// lyrics for the current track if they were deferred while closed.
    @MainActor
    func notchDidOpen() {
        isNotchExpanded = true
        let now = Date()
        if now.timeIntervalSince(lastForcedUpdate) >= Self.forcedUpdateMinimumInterval {
            lastForcedUpdate = now
            PerfLog.count("Music.forceUpdate")
            forceUpdate()
        } else {
            PerfLog.count("Music.forceUpdateThrottled")
        }
        fetchPendingLyricsIfNeeded()
    }

    @MainActor
    func notchDidClose() {
        isNotchExpanded = false
    }

    // MARK: - Lyrics

    @MainActor
    private func scheduleLyrics(bundleIdentifier: String?, title: String, artist: String) {
        lyricsTask?.cancel()
        currentLyrics = ""
        syncedLyrics = []

        guard Defaults[.enableLyrics] || Defaults[.showClosedLyrics], !title.isEmpty else {
            pendingLyricsRequest = nil
            isFetchingLyrics = false
            return
        }

        pendingLyricsRequest = (bundleIdentifier, title, artist)
        // Show the loading state until the fetch actually runs
        isFetchingLyrics = true
        if isNotchExpanded || Defaults[.showClosedLyrics] {
            fetchPendingLyricsIfNeeded()
        } else {
            PerfLog.event("Lyrics: deferred until notch opens")
        }
    }

    @MainActor
    private func fetchPendingLyricsIfNeeded() {
        guard let request = pendingLyricsRequest else { return }
        pendingLyricsRequest = nil
        PerfLog.event("Lyrics: fetching for \"\(request.title)\" (notch open)")
        lyricsTask?.cancel()
        lyricsTask = fetchLyricsIfAvailable(bundleIdentifier: request.bundleIdentifier, title: request.title, artist: request.artist)
    }

    @MainActor
    private func fetchLyricsIfAvailable(bundleIdentifier: String?, title: String, artist: String) -> Task<Void, Never>? {
        guard Defaults[.enableLyrics] || Defaults[.showClosedLyrics], !title.isEmpty else {
            self.isFetchingLyrics = false
            self.currentLyrics = ""
            return nil
        }

        // Prefer native Apple Music lyrics when available
        if let bundleIdentifier = bundleIdentifier, bundleIdentifier.contains("com.apple.Music") {
            return Task { @MainActor in
                let runningApps = NSRunningApplication.runningApplications(withBundleIdentifier: "com.apple.Music")
                guard !runningApps.isEmpty else {
                    await self.fetchLyricsFromWeb(title: title, artist: artist)
                    return
                }

                self.isFetchingLyrics = true
                self.currentLyrics = ""
                do {
                    let script = """
                    tell application \"Music\"
                        if it is running then
                            if player state is playing or player state is paused then
                                try
                                    set l to lyrics of current track
                                    if l is missing value then
                                        return \"\"
                                    else
                                        return l
                                    end if
                                on error
                                    return \"\"
                                end try
                            else
                                return \"\"
                            end if
                        else
                            return \"\"
                        end if
                    end tell
                    """
                    if let result = try await AppleScriptHelper.execute(script), let lyricsString = result.stringValue, !lyricsString.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                        guard !Task.isCancelled else { return }
                        self.currentLyrics = lyricsString.trimmingCharacters(in: .whitespacesAndNewlines)
                        self.isFetchingLyrics = false
                        self.syncedLyrics = []
                        return
                    }
                } catch {
                    // fall through to web lookup
                }
                guard !Task.isCancelled else { return }
                await self.fetchLyricsFromWeb(title: title, artist: artist)
            }
        } else {
            return Task { @MainActor in
                self.isFetchingLyrics = true
                self.currentLyrics = ""
                await self.fetchLyricsFromWeb(title: title, artist: artist)
            }
        }
    }

    private func normalizedQuery(_ string: String) -> String {
        string
            .folding(options: .diacriticInsensitive, locale: .current)
            .replacingOccurrences(of: "\u{FFFD}", with: "")
    }

    @MainActor
    private func fetchLyricsFromWeb(title: String, artist: String) async {
        if let cached = await LyricsCache.load(title: title, artist: artist) {
            guard !Task.isCancelled else { return }
            PerfLog.event("Lyrics: loaded from disk cache")
            applyLyrics(plain: cached.plain, synced: cached.synced)
            return
        }
        let interval = PerfLog.begin("Lyrics web fetch")
        defer { interval.end("lines=\(syncedLyrics.count) chars=\(currentLyrics.count)") }
        let cleanTitle = normalizedQuery(title)
        let cleanArtist = normalizedQuery(artist)
        guard let encodedTitle = cleanTitle.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed),
              let encodedArtist = cleanArtist.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) else {
            self.currentLyrics = ""
            self.isFetchingLyrics = false
            return
        }

        // LRCLIB simple search (no auth): https://lrclib.net/api/search?track_name=...&artist_name=...
        let urlString = "https://lrclib.net/api/search?track_name=\(encodedTitle)&artist_name=\(encodedArtist)"
        guard let url = URL(string: urlString) else {
            self.currentLyrics = ""
            self.isFetchingLyrics = false
            return
        }
        do {
            let (data, response) = try await URLSession.shared.data(from: url)
            // A newer track superseded this request
            guard !Task.isCancelled else { return }
            guard let http = response as? HTTPURLResponse, http.statusCode == 200 else {
                self.currentLyrics = ""
                self.isFetchingLyrics = false
                return
            }
            if let jsonArray = try JSONSerialization.jsonObject(with: data) as? [[String: Any]],
               let first = jsonArray.first {
                // Prefer plain lyrics (syncedLyrics may also be present)
                let plain = (first["plainLyrics"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
                let synced = (first["syncedLyrics"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
                applyLyrics(plain: plain, synced: synced)
                LyricsCache.store(title: title, artist: artist, plain: plain, synced: synced)
            } else {
                self.currentLyrics = ""
                self.isFetchingLyrics = false
                self.syncedLyrics = []
            }
        } catch {
            self.currentLyrics = ""
            self.isFetchingLyrics = false
            self.syncedLyrics = []
        }
    }

    private func applyLyrics(plain: String, synced: String) {
        self.currentLyrics = plain.isEmpty ? synced : plain
        self.isFetchingLyrics = false
        self.syncedLyrics = synced.isEmpty ? [] : self.parseLRC(synced)
    }

    /// Seconds to shift lyric timing: user offset, or the Bluetooth offset when audio goes to a
    /// Bluetooth device (checked when the lyric schedule is rebuilt, not per frame).
    var lyricsOffset: Double {
        let ms = AudioOutputInfo.isBluetoothOutput() ? Defaults[.lyricsBluetoothOffsetMs] : Defaults[.lyricsOffsetMs]
        return Double(ms) / 1000
    }

    // MARK: - Synced lyrics helpers
    private func parseLRC(_ lrc: String) -> [(time: Double, text: String)] {
        var result: [(Double, String)] = []
        // Match [mm:ss.xx] or [m:ss]; the regex is compiled once and reused
        guard let regex = Self.lrcTimestampRegex else { return [] }
        lrc.split(separator: "\n").forEach { lineSub in
            let line = String(lineSub)
            let nsLine = line as NSString
            if let match = regex.firstMatch(in: line, range: NSRange(location: 0, length: nsLine.length)) {
                let minStr = nsLine.substring(with: match.range(at: 1))
                let secStr = nsLine.substring(with: match.range(at: 2))
                let csRange = match.range(at: 3)
                let centiStr = csRange.location != NSNotFound ? nsLine.substring(with: csRange) : "0"
                let minutes = Double(minStr) ?? 0
                let seconds = Double(secStr) ?? 0
                let centis = Double(centiStr) ?? 0
                let time = minutes * 60 + seconds + centis / 100.0
                let textStart = match.range.location + match.range.length
                let text = nsLine.substring(from: textStart).trimmingCharacters(in: .whitespaces)
                if !text.isEmpty {
                    result.append((time, text))
                }
            }
        }
        return result.sorted { $0.0 < $1.0 }
    }

    func lyricLine(at elapsed: Double) -> String {
        guard !syncedLyrics.isEmpty else { return currentLyrics }
        // Binary search for last line with time <= elapsed
        var low = 0
        var high = syncedLyrics.count - 1
        var idx = 0
        while low <= high {
            let mid = (low + high) / 2
            if syncedLyrics[mid].time <= elapsed {
                idx = mid
                low = mid + 1
            } else {
                high = mid - 1
            }
        }
        return syncedLyrics[idx].text
    }

    private static func fingerprint(of data: Data) -> Int {
        var hasher = Hasher()
        hasher.combine(data.count)
        hasher.combine(data.prefix(4096))
        hasher.combine(data.suffix(4096))
        return hasher.finalize()
    }

    private func scheduleAppIconFallback(bundleIdentifier: String) {
        appIconFallbackTask?.cancel()
        appIconFallbackTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: Self.appIconFallbackDelay)
            guard let self, !Task.isCancelled else { return }
            self.appIconFallbackTask = nil
            self.artworkFingerprint = nil
            if let appIconImage = AppIconAsNSImage(for: bundleIdentifier) {
                PerfLog.event("Artwork: none received, using app icon for \(bundleIdentifier)")
                self.usingAppIconForArtwork = true
                self.updateAlbumArt(newAlbumArt: appIconImage)
            }
        }
    }

    private func updateArtwork(_ artworkData: Data) {
        artworkGeneration += 1
        let generation = artworkGeneration
        let wantsColor = Defaults[.coloredSpectrogram]
        let wantsGlow = Defaults[.lightingEffect]

        DispatchQueue.global(qos: .utility).async { [weak self] in
            let interval = PerfLog.begin("Artwork processing")
            let memBefore = PerfLog.footprintMB()
            // Decode straight to display size; full-resolution covers can be tens of MB
            let decoded = NSImage.downsampled(from: artworkData)
            let memAfterDecode = PerfLog.footprintMB()
            guard let artworkImage = decoded else {
                interval.end("decode failed, \(artworkData.count / 1024) KB input")
                return
            }
            let color = wantsColor ? artworkImage.computeAverageColor() : nil
            let glow = wantsGlow ? artworkImage.blurredGlow() : nil
            let pixels = "\(Int(artworkImage.size.width))x\(Int(artworkImage.size.height))"
            // Decoded size ≈ width × height × 4 bytes
            interval.end("\(artworkData.count / 1024) KB in -> \(pixels) px, color=\(color != nil), glow=\(glow != nil)" + String(format: " | mem %.1f -> decode %.1f -> done %.1f MB", memBefore, memAfterDecode, PerfLog.footprintMB()))

            DispatchQueue.main.async { [weak self] in
                guard let self = self, generation == self.artworkGeneration else { return }
                self.usingAppIconForArtwork = false
                self.applyAlbumArt(artworkImage, glow: glow, averageColor: color)
            }
        }
    }

    private func updateIdleState(state: Bool) {
        if state {
            isPlayerIdle = false
            debounceIdleTask?.cancel()
        } else {
            debounceIdleTask?.cancel()
            debounceIdleTask = Task { [weak self] in
                guard let self = self else { return }
                try? await Task.sleep(for: .seconds(Defaults[.waitInterval]))
                withAnimation {
                    self.isPlayerIdle = !self.isPlaying
                }
            }
        }
    }

    func updateAlbumArt(newAlbumArt: NSImage) {
        artworkGeneration += 1
        let generation = artworkGeneration
        let wantsGlow = Defaults[.lightingEffect]
        withAnimation(.smooth) {
            self.albumArt = newAlbumArt
            self.albumArtGlow = nil
        }
        if Defaults[.coloredSpectrogram] {
            calculateAverageColor()
        }
        if wantsGlow {
            DispatchQueue.global(qos: .utility).async { [weak self] in
                let glow = newAlbumArt.blurredGlow()
                DispatchQueue.main.async {
                    guard let self = self, generation == self.artworkGeneration else { return }
                    self.albumArtGlow = glow
                }
            }
        }
    }

    private func applyAlbumArt(_ image: NSImage, glow: NSImage?, averageColor: NSColor?) {
        withAnimation(.smooth) {
            self.albumArt = image
            self.albumArtGlow = glow
            if let averageColor {
                self.avgColor = averageColor
            }
        }
    }

    // MARK: - Playback Position Estimation
    public func estimatedPlaybackPosition(at date: Date = Date()) -> TimeInterval {
        guard isPlaying else { return min(elapsedTime, songDuration) }

        let timeDifference = date.timeIntervalSince(timestampDate)
        let estimated = elapsedTime + (timeDifference * playbackRate)
        return min(max(0, estimated), songDuration)
    }

    func calculateAverageColor() {
        // averageColor already completes on the main queue
        albumArt.averageColor { [weak self] color in
            withAnimation(.smooth) {
                self?.avgColor = color ?? .white
            }
        }
    }

    private func updateSneakPeek() {
        if isPlaying && Defaults[.enableSneakPeek] {
            if Defaults[.sneakPeekStyles] == .standard {
                coordinator.toggleSneakPeek(status: true, type: .music)
            } else {
                coordinator.toggleExpandingView(status: true, type: .music)
            }
        }
    }

    // MARK: - Public Methods for controlling playback
    func playPause() {
        Task {
            await activeController?.togglePlay()
        }
    }

    func play() {
        Task {
            await activeController?.play()
        }
    }

    func pause() {
        Task {
            await activeController?.pause()
        }
    }

    func toggleShuffle() {
        Task {
            await activeController?.toggleShuffle()
        }
    }

    func toggleRepeat() {
        Task {
            await activeController?.toggleRepeat()
        }
    }
    
    func togglePlay() {
        Task {
            await activeController?.togglePlay()
        }
    }

    func nextTrack() {
        Task {
            await activeController?.nextTrack()
        }
    }

    func previousTrack() {
        Task {
            await activeController?.previousTrack()
        }
    }

    func seek(to position: TimeInterval) {
        Task {
            await activeController?.seek(to: position)
        }
    }
    func skip(seconds: TimeInterval) {
        let newPos = min(max(0, elapsedTime + seconds), songDuration)
        seek(to: newPos)
    }
    
    func setVolume(to level: Double) {
        if let controller = activeController {
            Task {
                await controller.setVolume(level)
            }
        }
    }
    func openMusicApp() {
        guard let bundleID = bundleIdentifier else {
            musicLog.error("openMusicApp: bundle identifier is nil")
            return
        }

        let workspace = NSWorkspace.shared
        if let appURL = workspace.urlForApplication(withBundleIdentifier: bundleID) {
            let configuration = NSWorkspace.OpenConfiguration()
            workspace.openApplication(at: appURL, configuration: configuration) { (app, error) in
                if let error = error {
                    musicLog.error("Failed to launch \(bundleID): \(error.localizedDescription)")
                }
            }
        } else {
            musicLog.error("Failed to find app with bundle ID: \(bundleID)")
        }
    }

    func forceUpdate() {
        // Request immediate update from the active controller
        Task { [weak self] in
            if self?.activeController?.isActive() == true {
                if let youtubeController = self?.activeController as? YouTubeMusicController {
                    await youtubeController.pollPlaybackState()
                } else {
                    await self?.activeController?.updatePlaybackInfo()
                }
            }
        }
    }
    
    
    func syncVolumeFromActiveApp() async {
        // Check if bundle identifier is valid and if the app is actually running
        guard let bundleID = bundleIdentifier, !bundleID.isEmpty,
              NSWorkspace.shared.runningApplications.contains(where: { $0.bundleIdentifier == bundleID }) else { return }
        
        var script: String?
        if bundleID == "com.apple.Music" {
            script = """
            tell application "Music"
                if it is running then
                    get sound volume
                else
                    return 50
                end if
            end tell
            """
        } else if bundleID == "com.spotify.client" {
            script = """
            tell application "Spotify"
                if it is running then
                    get sound volume
                else
                    return 50
                end if
            end tell
            """
        } else {
            // For unsupported apps, don't sync volume
            return
        }
        
        if let volumeScript = script,
           let result = try? await AppleScriptHelper.execute(volumeScript) {
            let volumeValue = result.int32Value
            let currentVolume = Double(volumeValue) / 100.0
            
            await MainActor.run {
                if abs(currentVolume - self.volume) > 0.01 {
                    self.volume = currentVolume
                }
            }
        }
    }
}
