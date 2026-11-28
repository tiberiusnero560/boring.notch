//
//  MusicVisualizer.swift
//  boringNotch
//
//  Created by Harsh Vardhan  Goswami  on 02/08/24.
//
import AppKit
import Cocoa
import SwiftUI

/// Four-bar "now playing" spectrum.
///
/// The bars are driven by long, precomputed `CAKeyframeAnimation`s that loop forever inside the
/// render server, so the app process does no work (no timers, no wakeups) while music plays.
/// Animations are paused whenever the bars can't be seen: window occluded, displays asleep,
/// screen locked, or Low Power Mode enabled.
class AudioSpectrum: NSView {
    private var barLayers: [CAShapeLayer] = []
    private var isPlaying: Bool = false
    private var observers: [(NotificationCenter, NSObjectProtocol)] = []
    private var displaysAsleep = false
    private var screenLocked = false
    private var occlusionToken: NSObjectProtocol?

    private static let barCount = 4
    private static let keyframeCount = 24
    private static let stepDuration: CFTimeInterval = 0.3
    private static let idleScale: CGFloat = 0.35

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        setupBars()
        setupObservers()
    }
    
    required init?(coder: NSCoder) {
        super.init(coder: coder)
        wantsLayer = true
        setupBars()
        setupObservers()
    }

    deinit {
        observers.forEach { center, token in center.removeObserver(token) }
        if let occlusionToken {
            NotificationCenter.default.removeObserver(occlusionToken)
        }
    }

    private func setupBars() {
        let barWidth: CGFloat = 2
        let spacing: CGFloat = barWidth
        let totalWidth = CGFloat(Self.barCount) * (barWidth + spacing)
        let totalHeight: CGFloat = 14
        frame.size = CGSize(width: totalWidth, height: totalHeight)

        for i in 0 ..< Self.barCount {
            let xPosition = CGFloat(i) * (barWidth + spacing)
            let barLayer = CAShapeLayer()
            barLayer.frame = CGRect(x: xPosition, y: 0, width: barWidth, height: totalHeight)
            barLayer.anchorPoint = CGPoint(x: 0.5, y: 0.5)
            barLayer.position = CGPoint(x: xPosition + barWidth / 2, y: totalHeight / 2)
            barLayer.fillColor = NSColor.white.cgColor
            barLayer.backgroundColor = NSColor.white.cgColor
            barLayer.allowsGroupOpacity = false
            barLayer.masksToBounds = true
            barLayer.transform = CATransform3DMakeScale(1, Self.idleScale, 1)
            let path = NSBezierPath(roundedRect: CGRect(x: 0, y: 0, width: barWidth, height: totalHeight),
                                    xRadius: barWidth / 2,
                                    yRadius: barWidth / 2)
            barLayer.path = path.cgPath
            barLayers.append(barLayer)
            layer?.addSublayer(barLayer)
        }
    }

    private func setupObservers() {
        let workspaceCenter = NSWorkspace.shared.notificationCenter
        let distributedCenter = DistributedNotificationCenter.default()
        let defaultCenter = NotificationCenter.default

        func observe(_ center: NotificationCenter, _ name: Notification.Name, _ handler: @escaping (AudioSpectrum) -> Void) {
            let token = center.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                guard let self else { return }
                handler(self)
                self.updateAnimationState()
            }
            observers.append((center, token))
        }

        observe(workspaceCenter, NSWorkspace.screensDidSleepNotification) { $0.displaysAsleep = true }
        observe(workspaceCenter, NSWorkspace.screensDidWakeNotification) { $0.displaysAsleep = false }
        observe(distributedCenter, Notification.Name("com.apple.screenIsLocked")) { $0.screenLocked = true }
        observe(distributedCenter, Notification.Name("com.apple.screenIsUnlocked")) { $0.screenLocked = false }
        observe(defaultCenter, Notification.Name.NSProcessInfoPowerStateDidChange) { _ in }
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if let token = occlusionToken {
            NotificationCenter.default.removeObserver(token)
            occlusionToken = nil
        }
        if let window {
            occlusionToken = NotificationCenter.default.addObserver(
                forName: NSWindow.didChangeOcclusionStateNotification,
                object: window,
                queue: .main
            ) { [weak self] _ in
                self?.updateAnimationState()
            }
        }
        updateAnimationState()
    }


    private var shouldAnimate: Bool {
        guard isPlaying, let window else { return false }
        return window.occlusionState.contains(.visible)
            && !displaysAsleep
            && !screenLocked
            && !ProcessInfo.processInfo.isLowPowerModeEnabled
    }

    private var loggedState = ""

    private func updateAnimationState() {
        let state: String
        if shouldAnimate {
            startAnimating()
            state = "animating"
        } else if isPlaying {
            pauseAnimating()
            state = "paused (hidden/asleep/locked/low power)"
        } else {
            stopAnimating()
            state = "stopped"
        }
        if state != loggedState {
            loggedState = state
            PerfLog.event("Visualizer: \(state)")
        }
    }

    /// Installs the looping keyframe animations once; afterwards play/pause only toggles layer speed.
    private func startAnimating() {
        guard let layer else { return }
        if barLayers.first?.animation(forKey: "scaleY") == nil {
            for (index, barLayer) in barLayers.enumerated() {
                barLayer.add(Self.makeLoopAnimation(seed: index), forKey: "scaleY")
            }
        }
        // Resume from where it was paused
        if layer.speed == 0 {
            let pausedTime = layer.timeOffset
            layer.speed = 1
            layer.timeOffset = 0
            layer.beginTime = 0
            let sincePause = layer.convertTime(CACurrentMediaTime(), from: nil) - pausedTime
            layer.beginTime = sincePause
        }
    }

    private func pauseAnimating() {
        guard let layer, layer.speed != 0 else { return }
        let pausedTime = layer.convertTime(CACurrentMediaTime(), from: nil)
        layer.speed = 0
        layer.timeOffset = pausedTime
    }

    private func stopAnimating() {
        guard let layer else { return }
        layer.speed = 1
        layer.timeOffset = 0
        layer.beginTime = 0
        for barLayer in barLayers {
            barLayer.removeAllAnimations()
            barLayer.transform = CATransform3DMakeScale(1, Self.idleScale, 1)
        }
    }

    /// Builds one long random-looking loop. Each bar gets its own sequence so they move independently.
    private static func makeLoopAnimation(seed: Int) -> CAKeyframeAnimation {
        var generator = SeededGenerator(seed: UInt64(seed + 1) &* 0x9E37_79B9_7F4A_7C15)
        var values: [CGFloat] = (0 ..< keyframeCount).map { _ in CGFloat.random(in: idleScale ... 1.0, using: &generator) }
        // Close the loop smoothly
        values.append(values[0])

        let animation = CAKeyframeAnimation(keyPath: "transform.scale.y")
        animation.values = values
        animation.duration = stepDuration * Double(keyframeCount)
        animation.calculationMode = .cubic
        animation.repeatCount = .infinity
        animation.timeOffset = Double(seed) * stepDuration * 0.5
        animation.preferredFrameRateRange = CAFrameRateRange(minimum: 12, maximum: 24, preferred: 24)
        return animation
    }

    func setPlaying(_ playing: Bool) {
        guard playing != isPlaying else { return }
        isPlaying = playing
        updateAnimationState()
    }
}

/// Small deterministic PRNG (SplitMix64) so bar patterns are stable across rebuilds.
private struct SeededGenerator: RandomNumberGenerator {
    private var state: UInt64
    init(seed: UInt64) { state = seed }
    mutating func next() -> UInt64 {
        state &+= 0x9E37_79B9_7F4A_7C15
        var z = state
        z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
        z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
        return z ^ (z >> 31)
    }
}

struct AudioSpectrumView: NSViewRepresentable {
    let isPlaying: Bool
    
    func makeNSView(context: Context) -> AudioSpectrum {
        let spectrum = AudioSpectrum()
        spectrum.setPlaying(isPlaying)
        return spectrum
    }
    
    func updateNSView(_ nsView: AudioSpectrum, context: Context) {
        nsView.setPlaying(isPlaying)
    }
}

#Preview {
    AudioSpectrumView(isPlaying: true)
        .frame(width: 16, height: 20)
        .padding()
}
