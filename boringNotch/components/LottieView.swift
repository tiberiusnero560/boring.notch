//
//  LottieView.swift
//  boringNotch
//
//  Created by Alexander on 2025-11-14.
//

import SwiftUI
import Lottie
import CryptoKit

/// Loads Lottie animations, caching remote JSON on disk so the default visualizer
/// is only downloaded once instead of on every launch.
enum LottieAnimationLoader {
    private static let memoryCache = NSCache<NSURL, LottieAnimation>()

    private static var cacheDirectory: URL? {
        guard let caches = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first else { return nil }
        let directory = caches.appendingPathComponent("LottieAnimations", isDirectory: true)
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        return directory
    }

    private static func diskURL(for url: URL) -> URL? {
        let digest = SHA256.hash(data: Data(url.absoluteString.utf8))
        let name = digest.map { String(format: "%02x", $0) }.joined()
        return cacheDirectory?.appendingPathComponent(name).appendingPathExtension("json")
    }

    static func load(_ url: URL) async -> LottieAnimation? {
        if let cached = memoryCache.object(forKey: url as NSURL) {
            PerfLog.event("Lottie: loaded \(url.lastPathComponent) from memory cache")
            return cached
        }

        let interval = PerfLog.begin("Lottie load")
        var source = "file"
        defer { interval.end("\(url.lastPathComponent) from \(source)") }
        let data: Data?
        if url.isFileURL {
            data = try? Data(contentsOf: url)
        } else if let diskURL = diskURL(for: url), let cachedData = try? Data(contentsOf: diskURL) {
            source = "disk cache"
            data = cachedData
        } else {
            source = "network"
            let downloaded = try? await URLSession.shared.data(from: url).0
            if let downloaded, let diskURL = diskURL(for: url) {
                try? downloaded.write(to: diskURL, options: .atomic)
            }
            data = downloaded
        }

        guard let data, let animation = try? LottieAnimation.from(data: data) else { return nil }
        memoryCache.setObject(animation, forKey: url as NSURL)
        return animation
    }
}

/// Hosts a `LottieAnimationView` and pauses playback whenever it can't be seen
/// (window occluded, displays asleep) or isn't wanted (not playing, Low Power Mode).
final class LottieContainerView: NSView {
    let animationView: LottieAnimationView
    var loadedURL: URL?
    var wantsPlayback = false { didSet { updatePlayback() } }

    private var occlusionToken: NSObjectProtocol?
    private var workspaceTokens: [NSObjectProtocol] = []
    private var displaysAsleep = false

    init() {
        // The Core Animation engine renders in the render server instead of on the main thread
        animationView = LottieAnimationView(
            animation: nil,
            configuration: LottieConfiguration(renderingEngine: .coreAnimation)
        )
        super.init(frame: .zero)
        animationView.translatesAutoresizingMaskIntoConstraints = false
        addSubview(animationView)
        NSLayoutConstraint.activate([
            animationView.leadingAnchor.constraint(equalTo: leadingAnchor),
            animationView.trailingAnchor.constraint(equalTo: trailingAnchor),
            animationView.topAnchor.constraint(equalTo: topAnchor),
            animationView.bottomAnchor.constraint(equalTo: bottomAnchor)
        ])

        let center = NSWorkspace.shared.notificationCenter
        workspaceTokens.append(center.addObserver(forName: NSWorkspace.screensDidSleepNotification, object: nil, queue: .main) { [weak self] _ in
            self?.displaysAsleep = true
            self?.updatePlayback()
        })
        workspaceTokens.append(center.addObserver(forName: NSWorkspace.screensDidWakeNotification, object: nil, queue: .main) { [weak self] _ in
            self?.displaysAsleep = false
            self?.updatePlayback()
        })
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    deinit {
        workspaceTokens.forEach { NSWorkspace.shared.notificationCenter.removeObserver($0) }
        if let occlusionToken {
            NotificationCenter.default.removeObserver(occlusionToken)
        }
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if let occlusionToken {
            NotificationCenter.default.removeObserver(occlusionToken)
            self.occlusionToken = nil
        }
        if let window {
            occlusionToken = NotificationCenter.default.addObserver(
                forName: NSWindow.didChangeOcclusionStateNotification,
                object: window,
                queue: .main
            ) { [weak self] _ in
                self?.updatePlayback()
            }
        }
        updatePlayback()
    }

    func updatePlayback() {
        let visible = window?.occlusionState.contains(.visible) ?? false
        let shouldPlay = wantsPlayback && visible && !displaysAsleep
            && !ProcessInfo.processInfo.isLowPowerModeEnabled
            && animationView.animation != nil
        if shouldPlay {
            if !animationView.isAnimationPlaying {
                animationView.play()
                PerfLog.event("Lottie: playing (engine: \(animationView.currentRenderingEngine.map { "\($0)" } ?? "pending"))")
            }
        } else if animationView.isAnimationPlaying {
            animationView.pause()
            PerfLog.event("Lottie: paused")
        }
    }
}

struct LottieView: NSViewRepresentable {
    let url: URL
    let speed: Double
    let loopMode: LottieLoopMode
    var isPlaying: Bool = true

    func makeNSView(context: Context) -> LottieContainerView {
        LottieContainerView()
    }

    func updateNSView(_ nsView: LottieContainerView, context: Context) {
        let animationView = nsView.animationView
        animationView.loopMode = loopMode
        animationView.animationSpeed = CGFloat(speed)

        if nsView.loadedURL != url {
            nsView.loadedURL = url
            Task { @MainActor in
                guard let animation = await LottieAnimationLoader.load(url),
                      nsView.loadedURL == url else { return }
                animationView.animation = animation
                nsView.updatePlayback()
            }
        }

        nsView.wantsPlayback = isPlaying
    }
}
