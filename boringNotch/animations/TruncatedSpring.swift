//
//  TruncatedSpring.swift
//  boringNotch
//
//  A spring animation that ends once it is visually settled.
//

import SwiftUI

/// Evaluates a regular `Spring`, but finishes as soon as the remaining movement is below
/// `tolerance` (a fraction of the animated distance) instead of waiting for full settling.
///
/// SwiftUI keeps rendering a spring until it is mathematically at rest. For the notch's
/// critically damped close spring that meant ~1.35 s of full 120 Hz frames, although the motion
/// was visually complete after ~0.45 s. Every one of those frames re-runs layout and rendering
/// for the whole notch. Ending at the visual settle point keeps the exact same curve and feel
/// while dropping the invisible sub-pixel tail.
struct TruncatedSpring: CustomAnimation {
    let spring: Spring
    /// Time after which the remaining displacement always stays within `tolerance`.
    let cutoff: TimeInterval

    init(_ spring: Spring, tolerance: Double = 0.003) {
        self.spring = spring
        self.cutoff = Self.visualSettleTime(of: spring, tolerance: tolerance)
    }

    func animate<V: VectorArithmetic>(value: V, time: TimeInterval, context: inout AnimationContext<V>) -> V? {
        guard time < cutoff else { return nil }
        return spring.value(target: value, time: time)
    }

    func velocity<V: VectorArithmetic>(value: V, time: TimeInterval, context: AnimationContext<V>) -> V? {
        spring.velocity(target: value, time: time)
    }

    /// Finds the last moment the spring is further than `tolerance` from its target
    /// (sampled at 240 Hz up to the spring's own settling duration).
    private static func visualSettleTime(of spring: Spring, tolerance: Double) -> TimeInterval {
        let step = 1.0 / 240.0
        let limit = max(spring.settlingDuration, step)
        var lastOutside: TimeInterval = 0
        var t: TimeInterval = 0
        while t <= limit {
            if abs(1 - spring.value(target: 1.0, time: t)) > tolerance {
                lastOutside = t
            }
            t += step
        }
        return lastOutside + step
    }
}

extension Animation {
    /// Same curve as `.spring(response:dampingFraction:)`, minus the invisible settling tail.
    static func truncatedSpring(response: Double, dampingFraction: Double) -> Animation {
        Animation(TruncatedSpring(Spring(response: response, dampingRatio: dampingFraction)))
    }

    /// Same curve as `.spring(duration:bounce:)`, minus the invisible settling tail.
    static func truncatedSpring(duration: Double, bounce: Double = 0) -> Animation {
        Animation(TruncatedSpring(Spring(duration: duration, bounce: bounce)))
    }
}
