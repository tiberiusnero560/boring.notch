//
//  PerformanceMonitor.swift
//  boringNotch
//
//  Runtime profiling logs for CPU, memory, wakeups and view update rates.
//

import Darwin
import Foundation
import os

/// Lightweight runtime profiling.
///
/// - Periodic snapshots: memory footprint, CPU %, idle wakeups/s, thread count, and how often
///   key views and events fired during the interval.
/// - Timed events: artwork decode, lyrics fetch, AppleScript, notch open/close, etc.
/// - Every timed event is also an `os_signpost` interval, so it shows up in Instruments.
///
/// Enabled by default in Debug builds. In Release, enable with:
///   `defaults write theboringteam.boringnotch enablePerfLogging -bool YES`
/// Snapshot interval (seconds, default 10):
///   `defaults write theboringteam.boringnotch perfLogInterval -float 5`
///
/// Filter in Xcode's console or Console.app with `category:Perf` (or search "[Perf]").
enum PerfLog {
    static let isEnabled: Bool = {
        #if DEBUG
        return true
        #else
        return UserDefaults.standard.bool(forKey: "enablePerfLogging")
        #endif
    }()

    static let logger = Logger(subsystem: "theboringteam.boringnotch", category: "Perf")
    static let signposter = OSSignposter(subsystem: "theboringteam.boringnotch", category: "Perf")

    private static let counters = OSAllocatedUnfairLock(initialState: [String: Int]())

    /// Counts an occurrence (view body evaluation, update, frame). Reported as a per-interval
    /// count in the next snapshot. Cheap enough to call from view bodies.
    @inline(__always)
    static func count(_ name: String) {
        guard isEnabled else { return }
        counters.withLock { $0[name, default: 0] += 1 }
    }

    private struct Burst { var start: TimeInterval = 0; var last: TimeInterval = 0; var frames = 0 }
    private static let bursts = OSAllocatedUnfairLock(initialState: [String: Burst]())

    /// Records a rendered frame. Consecutive frames (gaps under 100 ms) form a burst; when a new
    /// burst starts, the previous one is logged with its frame count and duration.
    static func frame(_ name: String) {
        guard isEnabled else { return }
        let now = ProcessInfo.processInfo.systemUptime
        let finished: Burst? = bursts.withLock { state in
            var burst = state[name] ?? Burst()
            var done: Burst?
            if burst.frames > 0 && now - burst.last > 0.1 {
                done = burst
                burst = Burst()
            }
            if burst.frames == 0 { burst.start = now }
            burst.last = now
            burst.frames += 1
            state[name] = burst
            return done
        }
        if let finished {
            let ms = (finished.last - finished.start) * 1000
            event(String(format: "Render burst %@: %d frames over %.0f ms", name, finished.frames, ms))
        }
    }

    /// Returns and resets all counters.
    static func drainCounters() -> [String: Int] {
        counters.withLock { state in
            let snapshot = state
            state.removeAll(keepingCapacity: true)
            return snapshot
        }
    }

    /// Logs a one-off event.
    static func event(_ message: String) {
        guard isEnabled else { return }
        logger.notice("[Perf] \(message, privacy: .public)")
    }

    /// Current physical footprint in MB, for before/after measurements around a step.
    static func footprintMB() -> Double {
        guard isEnabled else { return 0 }
        var info = task_vm_info_data_t()
        var count = mach_msg_type_number_t(MemoryLayout<task_vm_info_data_t>.size / MemoryLayout<integer_t>.size)
        let result = withUnsafeMutablePointer(to: &info) {
            $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
                task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), $0, &count)
            }
        }
        return result == KERN_SUCCESS ? Double(info.phys_footprint) / 1_048_576 : 0
    }

    /// Starts a timed interval; call `end` on the returned token.
    static func begin(_ name: StaticString) -> PerfInterval {
        PerfInterval(name: name)
    }

    /// Times a synchronous block.
    @discardableResult
    static func measure<T>(_ name: StaticString, detail: @autoclosure () -> String = "", _ body: () throws -> T) rethrows -> T {
        guard isEnabled else { return try body() }
        let interval = PerfInterval(name: name)
        defer { interval.end(detail()) }
        return try body()
    }
}

/// A timed interval that logs its duration and emits a matching signpost.
struct PerfInterval {
    private let name: StaticString
    private let start: ContinuousClock.Instant
    private let state: OSSignpostIntervalState?

    fileprivate init(name: StaticString) {
        self.name = name
        self.start = .now
        self.state = PerfLog.isEnabled ? PerfLog.signposter.beginInterval(name) : nil
    }

    func end(_ detail: String = "") {
        guard PerfLog.isEnabled else { return }
        if let state {
            PerfLog.signposter.endInterval(name, state)
        }
        let elapsed = ContinuousClock.now - start
        let ms = Double(elapsed.components.attoseconds) / 1e15 + Double(elapsed.components.seconds) * 1000
        let suffix = detail.isEmpty ? "" : " | \(detail)"
        PerfLog.logger.notice("[Perf] \(String(describing: name), privacy: .public) took \(String(format: "%.1f", ms), privacy: .public) ms\(suffix, privacy: .public)")
    }
}

/// Periodically samples process resource usage and logs a one-line summary.
@MainActor
final class PerformanceMonitor {
    static let shared = PerformanceMonitor()

    /// PID of the mediaremote-adapter child process, so its memory can be reported too.
    nonisolated(unsafe) static var adapterPID: pid_t = 0

    private var timer: Timer?
    private var lastSample: Sample?
    private var peakFootprint: UInt64 = 0
    private var notchState = "closed"
    private var settleTask: Task<Void, Never>?
    /// Samples every second while the notch is open, to pinpoint when open-state memory grows.
    private var openSamplingTask: Task<Void, Never>?

    private struct Sample {
        let date: Date
        let cpuTime: TimeInterval
        let wakeups: UInt64
        let footprint: UInt64
    }

    private init() {}

    func start() {
        guard PerfLog.isEnabled, timer == nil else { return }
        let configured = UserDefaults.standard.double(forKey: "perfLogInterval")
        let interval = configured > 0 ? configured : 10
        PerfLog.event("Performance logging enabled (snapshot every \(Int(interval))s). Filter console with \"[Perf]\".")

        lastSample = Self.takeSample()
        let timer = Timer(timeInterval: interval, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.logSnapshot(reason: "periodic")
            }
        }
        // Generous tolerance so the monitor itself barely affects wakeup measurements
        timer.tolerance = interval * 0.2
        RunLoop.main.add(timer, forMode: .common)
        self.timer = timer
    }

    /// Records notch open/close and logs an immediate snapshot, plus a "settled" snapshot
    /// a few seconds after closing to check that memory and CPU return to idle levels.
    func notchStateChanged(_ state: String) {
        guard PerfLog.isEnabled, state != notchState else { return }
        notchState = state
        logSnapshot(reason: "notch \(state)")

        settleTask?.cancel()
        openSamplingTask?.cancel()
        if state == "open" {
            openSamplingTask = Task { [weak self] in
                var seconds = 0
                while !Task.isCancelled {
                    try? await Task.sleep(for: .seconds(1))
                    guard !Task.isCancelled else { return }
                    seconds += 1
                    self?.logSnapshot(reason: "open +\(seconds)s")
                }
            }
        }
        if state == "closed" {
            settleTask = Task { [weak self] in
                try? await Task.sleep(for: .seconds(5))
                guard !Task.isCancelled else { return }
                self?.logSnapshot(reason: "5s after close")
            }
        }
    }

    func logSnapshot(reason: String) {
        guard PerfLog.isEnabled, let current = Self.takeSample() else { return }
        peakFootprint = max(peakFootprint, current.footprint)

        var cpuText = "n/a"
        var wakeText = "n/a"
        var deltaText = ""
        if let last = lastSample {
            let wall = current.date.timeIntervalSince(last.date)
            if wall > 0.05 {
                let cpuPercent = (current.cpuTime - last.cpuTime) / wall * 100
                let wakeRate = Double(current.wakeups &- last.wakeups) / wall
                cpuText = String(format: "%.2f%%", cpuPercent)
                wakeText = String(format: "%.1f/s", wakeRate)
            }
            let delta = Int64(current.footprint) - Int64(last.footprint)
            deltaText = String(format: " (%@%.2f)", delta >= 0 ? "+" : "", Double(delta) / 1_048_576)
        }
        lastSample = current

        var line = "Snapshot [\(reason)] notch=\(notchState)"
        line += " | mem \(Self.mb(current.footprint))\(deltaText) peak \(Self.mb(peakFootprint))"
        line += " | cpu \(cpuText) | wakeups \(wakeText) | threads \(Self.threadCount())"
        if Self.adapterPID > 0, let adapterFootprint = Self.footprint(ofPID: Self.adapterPID) {
            line += " | adapter mem \(Self.mb(adapterFootprint))"
        }

        let counters = PerfLog.drainCounters()
        if !counters.isEmpty {
            let summary = counters
                .sorted { $0.value > $1.value }
                .map { "\($0.key)=\($0.value)" }
                .joined(separator: " ")
            line += " | counts: \(summary)"
        } else {
            line += " | counts: none"
        }
        PerfLog.event(line)
    }

    // MARK: - Sampling

    private static func takeSample() -> Sample? {
        guard let footprint = currentFootprint() else { return nil }
        return Sample(date: Date(), cpuTime: cpuTime(), wakeups: wakeups(), footprint: footprint)
    }

    /// Physical footprint, the same number Activity Monitor shows as "Memory".
    private static func currentFootprint() -> UInt64? {
        var info = task_vm_info_data_t()
        var count = mach_msg_type_number_t(MemoryLayout<task_vm_info_data_t>.size / MemoryLayout<integer_t>.size)
        let result = withUnsafeMutablePointer(to: &info) {
            $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
                task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), $0, &count)
            }
        }
        return result == KERN_SUCCESS ? info.phys_footprint : nil
    }

    /// Total user + system CPU time consumed by this process.
    private static func cpuTime() -> TimeInterval {
        var usage = rusage()
        guard getrusage(RUSAGE_SELF, &usage) == 0 else { return 0 }
        func seconds(_ t: timeval) -> TimeInterval { TimeInterval(t.tv_sec) + TimeInterval(t.tv_usec) / 1_000_000 }
        return seconds(usage.ru_utime) + seconds(usage.ru_stime)
    }

    /// Wakeups from idle (the "Idle Wake Ups" column in Activity Monitor) plus interrupt wakeups.
    private static func wakeups() -> UInt64 {
        var info = task_power_info_data_t()
        var count = mach_msg_type_number_t(MemoryLayout<task_power_info_data_t>.size / MemoryLayout<integer_t>.size)
        let result = withUnsafeMutablePointer(to: &info) {
            $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
                task_info(mach_task_self_, task_flavor_t(TASK_POWER_INFO), $0, &count)
            }
        }
        guard result == KERN_SUCCESS else { return 0 }
        return info.task_platform_idle_wakeups &+ info.task_interrupt_wakeups
    }

    private static func threadCount() -> Int {
        var threads: thread_act_array_t?
        var count: mach_msg_type_number_t = 0
        guard task_threads(mach_task_self_, &threads, &count) == KERN_SUCCESS, let threads else { return 0 }
        vm_deallocate(
            mach_task_self_,
            vm_address_t(UInt(bitPattern: threads)),
            vm_size_t(Int(count) * MemoryLayout<thread_t>.stride)
        )
        return Int(count)
    }

    private static func footprint(ofPID pid: pid_t) -> UInt64? {
        var info = rusage_info_v2()
        let result = withUnsafeMutablePointer(to: &info) {
            $0.withMemoryRebound(to: rusage_info_t?.self, capacity: 1) {
                proc_pid_rusage(pid, RUSAGE_INFO_V2, $0)
            }
        }
        return result == 0 ? info.ri_phys_footprint : nil
    }

    static func mb(_ bytes: UInt64) -> String {
        String(format: "%.1f MB", Double(bytes) / 1_048_576)
    }
}
