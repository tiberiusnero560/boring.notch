//
//  WidgetSwipeMonitor.swift
//  boringNotch
//
//  Two-finger horizontal swipe over the open notch to switch widgets.
//

import AppKit
import Defaults
import SwiftUI

/// Discrete paging: one widget per swipe, no finger-tracking animation.
///
/// Only exists while the notch is open (attached to the open content), so there is no event
/// monitor at all while closed. Each scroll event costs a few comparisons; a page change is a
/// single short animated transition.
struct WidgetSwipeMonitor: NSViewRepresentable {
    func makeNSView(context: Context) -> NSView {
        let view = NSView()
        context.coordinator.install(on: view)
        return view
    }

    func updateNSView(_ nsView: NSView, context: Context) {}

    static func dismantleNSView(_ nsView: NSView, coordinator: Coordinator) {
        coordinator.remove()
    }

    func makeCoordinator() -> Coordinator { Coordinator() }

    @MainActor
    final class Coordinator: NSObject {
        private var monitor: Any?
        private var accumulated: CGFloat = 0
        /// Set once a page change happened, until the fingers lift.
        private var handledThisGesture = false
        /// Set when the gesture started over something that scrolls horizontally itself.
        private var ignoringThisGesture = false

        /// Finger travel (points) needed to switch widgets.
        private static let threshold: CGFloat = 50
        /// Horizontal movement must dominate vertical by this factor.
        private static let axisDominance: CGFloat = 1.5

        func install(on view: NSView) {
            remove()
            monitor = NSEvent.addLocalMonitorForEvents(matching: [.scrollWheel]) { [weak self, weak view] event in
                guard let self, let window = view?.window, event.window === window else { return event }
                self.handle(event)
                return event
            }
        }

        func remove() {
            if let monitor {
                NSEvent.removeMonitor(monitor)
                self.monitor = nil
            }
            reset()
        }

        private func reset() {
            accumulated = 0
            handledThisGesture = false
            ignoringThisGesture = false
        }

        private func handle(_ event: NSEvent) {
            // Trackpad / Magic Mouse only; classic mouse wheels have no gesture phases
            guard event.hasPreciseScrollingDeltas else { return }
            // Ignore inertial scrolling after the fingers lift
            guard event.momentumPhase.isEmpty else { return }

            if event.phase.contains(.began) || event.phase.contains(.mayBegin) {
                reset()
                ignoringThisGesture = startsOverHorizontalScrollView(event)
            }
            if event.phase.contains(.ended) || event.phase.contains(.cancelled) {
                reset()
                return
            }
            guard !ignoringThisGesture, !handledThisGesture else { return }

            let dx = event.scrollingDeltaX
            let dy = event.scrollingDeltaY
            guard abs(dx) >= Self.axisDominance * abs(dy) else { return }

            // Physical finger direction, independent of the natural-scrolling setting
            let fingerDX = event.isDirectionInvertedFromDevice ? dx : -dx
            accumulated += fingerDX
            guard abs(accumulated) >= Self.threshold else { return }

            // Fingers moving left → next widget (like paging forward)
            let step = accumulated < 0 ? 1 : -1
            handledThisGesture = true
            PerfLog.count("Widget.swipe")
            if BoringViewCoordinator.shared.selectAdjacentWidget(step), Defaults[.enableHaptics] {
                NSHapticFeedbackManager.defaultPerformer.perform(.alignment, performanceTime: .now)
            }
        }

        /// True if the gesture starts over a scroll view that can scroll horizontally
        /// (the calendar date wheel, the shelf), so that view keeps the gesture.
        private func startsOverHorizontalScrollView(_ event: NSEvent) -> Bool {
            guard let contentView = event.window?.contentView,
                  let hit = contentView.hitTest(event.locationInWindow) else { return false }
            var current: NSView? = hit
            while let view = current {
                if let scrollView = view as? NSScrollView,
                   let document = scrollView.documentView,
                   document.frame.width > scrollView.contentView.bounds.width + 1 {
                    return true
                }
                current = view.superview
            }
            return false
        }
    }
}
