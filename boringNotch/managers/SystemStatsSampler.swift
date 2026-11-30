//
//  SystemStatsSampler.swift
//  boringNotch
//
//  CPU, memory, network, power and temperature sampling for the hardware monitor.
//

import Darwin
import Defaults
import Foundation
import IOKit
import Observation

/// Fixed-capacity history of samples. Preallocated once and never grows.
struct SampleHistory: Equatable {
    static let capacity = 60
    private(set) var values: [Float] = Array(repeating: 0, count: capacity)
    private(set) var count = 0
    private var head = 0

    mutating func append(_ value: Float) {
        values[head] = value
        head = (head + 1) % Self.capacity
        count = min(count + 1, Self.capacity)
    }

    /// Samples oldest → newest.
    var ordered: [Float] {
        guard count > 0 else { return [] }
        let start = (head - count + Self.capacity) % Self.capacity
        return (0..<count).map { values[(start + $0) % Self.capacity] }
    }

    var maximum: Float { ordered.max() ?? 0 }
}

/// One sample of every metric. Small value type: one is published per tick.
struct SystemStatsSnapshot: Equatable {
    var cpuUsage: Float = 0              // 0...1
    var memoryUsed: UInt64 = 0           // bytes
    var memoryTotal: UInt64 = ProcessInfo.processInfo.physicalMemory
    var memoryPressure: Int = 1          // 1 normal, 2 warning, 4 critical
    var networkIn: Double = 0            // bytes/s
    var networkOut: Double = 0           // bytes/s
    var socTemperature: Double?          // °C
    var batteryTemperature: Double?      // °C
    var powerWatts: Double?              // whole-system power draw

    var memoryFraction: Float { memoryTotal > 0 ? Float(Double(memoryUsed) / Double(memoryTotal)) : 0 }
}

/// Samples system statistics only while something on screen needs them.
///
/// Performance design:
/// - Nothing runs unless a client is attached (the open Hardware widget, or the opt-in closed-notch
///   stats). With no clients there is no timer, no helper traffic and no allocation.
/// - In-process reads are cheap kernel calls (~50 µs total per sample).
/// - Temperature comes from the unsandboxed XPC helper, at most every 5 s, reading a rotating subset
///   of sensors (~2–3 ms in the helper) instead of all 76 (~79 ms).
/// - History lives in fixed-size buffers (~1.5 KB total).
@MainActor
@Observable
final class SystemStatsSampler {
    static let shared = SystemStatsSampler()

    enum Client: Hashable {
        case widget
        case closedNotch
    }

    private(set) var snapshot = SystemStatsSnapshot()
    private(set) var cpuHistory = SampleHistory()
    private(set) var memoryHistory = SampleHistory()
    private(set) var networkInHistory = SampleHistory()
    private(set) var networkOutHistory = SampleHistory()
    private(set) var temperatureHistory = SampleHistory()
    private(set) var powerHistory = SampleHistory()

    @ObservationIgnored private var clients: Set<Client> = []
    @ObservationIgnored private var timer: Timer?
    @ObservationIgnored private var currentInterval: TimeInterval = 0

    // Previous counters, for per-interval deltas
    @ObservationIgnored private var previousCPUTicks: (busy: UInt64, total: UInt64)?
    @ObservationIgnored private var previousNetwork: (inBytes: UInt64, outBytes: UInt64, time: TimeInterval)?
    @ObservationIgnored private var lastTemperatureRead: TimeInterval = 0
    @ObservationIgnored private var temperatureRequestInFlight = false
    @ObservationIgnored private var batteryService: io_service_t = 0
    @ObservationIgnored private var interfaceBuffer: [UInt8] = []
    @ObservationIgnored private var sampleCount = 0

    private static let temperatureInterval: TimeInterval = 5

    private init() {}

    // MARK: - Lifecycle

    func acquire(_ client: Client) {
        let wasIdle = clients.isEmpty
        clients.insert(client)
        if wasIdle {
            PerfLog.event("Stats sampler: started (\(client))")
            sample()
        }
        reschedule()
    }

    func release(_ client: Client) {
        guard clients.remove(client) != nil else { return }
        if clients.isEmpty {
            timer?.invalidate()
            timer = nil
            currentInterval = 0
            // Deltas across a long gap would be misleading; start fresh next time
            previousCPUTicks = nil
            previousNetwork = nil
            PerfLog.event("Stats sampler: stopped")
        } else {
            reschedule()
        }
    }

    /// Re-reads the interval settings (e.g. after they change in Settings).
    func settingsChanged() {
        guard !clients.isEmpty else { return }
        reschedule()
    }

    private var desiredInterval: TimeInterval {
        var interval = TimeInterval.infinity
        if clients.contains(.widget) { interval = min(interval, max(0.5, Defaults[.hardwareSampleInterval])) }
        if clients.contains(.closedNotch) { interval = min(interval, max(1, Defaults[.hardwareClosedInterval])) }
        return interval
    }

    private func reschedule() {
        let interval = desiredInterval
        guard interval.isFinite, interval != currentInterval else { return }
        timer?.invalidate()
        currentInterval = interval
        let timer = Timer(timeInterval: interval, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.sample() }
        }
        // Let the system coalesce our wakeups with others
        timer.tolerance = interval * 0.2
        RunLoop.main.add(timer, forMode: .common)
        self.timer = timer
    }

    // MARK: - Sampling

    private func sample() {
        PerfLog.count("Stats.sample")
        var next = snapshot
        let now = ProcessInfo.processInfo.systemUptime

        if let cpu = readCPUUsage() {
            next.cpuUsage = cpu
            cpuHistory.append(cpu)
        }

        if let memory = readMemory() {
            next.memoryUsed = memory.used
            next.memoryPressure = memory.pressure
            memoryHistory.append(next.memoryFraction)
        }

        if let totals = readNetworkTotals() {
            if let previous = previousNetwork, now > previous.time {
                let elapsed = now - previous.time
                // Counters can reset (interface down/up); ignore negative deltas
                next.networkIn = totals.inBytes >= previous.inBytes ? Double(totals.inBytes - previous.inBytes) / elapsed : 0
                next.networkOut = totals.outBytes >= previous.outBytes ? Double(totals.outBytes - previous.outBytes) / elapsed : 0
                networkInHistory.append(Float(next.networkIn))
                networkOutHistory.append(Float(next.networkOut))
            }
            previousNetwork = (totals.inBytes, totals.outBytes, now)
        }

        if Defaults[.hardwareShowPower] || closedMetricsInclude(.power) {
            next.powerWatts = readSystemPowerWatts()
            if let watts = next.powerWatts { powerHistory.append(Float(watts)) }
        }

        if snapshot != next {
            snapshot = next
        }

        sampleCount += 1
        if PerfLog.isEnabled && sampleCount % 10 == 1 {
            PerfLog.event(String(format: "Stats: cpu %.0f%% | mem %.1f/%.0f GB (pressure %d) | net ↓%.0f KB/s ↑%.0f KB/s | soc %@ | battery %@ | power %@",
                next.cpuUsage * 100,
                Double(next.memoryUsed) / 1_073_741_824, Double(next.memoryTotal) / 1_073_741_824, next.memoryPressure,
                next.networkIn / 1000, next.networkOut / 1000,
                next.socTemperature.map { String(format: "%.1f°C", $0) } ?? "n/a",
                next.batteryTemperature.map { String(format: "%.1f°C", $0) } ?? "n/a",
                next.powerWatts.map { String(format: "%.1f W", $0) } ?? "n/a"))
        }

        if (Defaults[.hardwareShowTemperature] || closedMetricsInclude(.temperature)),
           !temperatureRequestInFlight,
           now - lastTemperatureRead >= Self.temperatureInterval {
            requestTemperatures(at: now)
        }
    }

    private func closedMetricsInclude(_ metric: HardwareMetric) -> Bool {
        clients.contains(.closedNotch)
            && (Defaults[.hardwareClosedLeftMetric] == metric || Defaults[.hardwareClosedRightMetric] == metric)
    }

    private func requestTemperatures(at now: TimeInterval) {
        temperatureRequestInFlight = true
        lastTemperatureRead = now
        Task { @MainActor [weak self] in
            let readings = await XPCHelperClient.shared.readTemperatures()
            guard let self else { return }
            self.temperatureRequestInFlight = false
            PerfLog.count("Stats.temperature")
            guard let readings else { return }
            var next = self.snapshot
            next.socTemperature = readings.soc
            next.batteryTemperature = readings.battery ?? next.batteryTemperature
            if let soc = readings.soc { self.temperatureHistory.append(Float(soc)) }
            if next != self.snapshot { self.snapshot = next }
        }
    }

    /// Aggregate CPU usage since the previous sample (single host-wide call, no per-core arrays).
    private func readCPUUsage() -> Float? {
        var info = host_cpu_load_info_data_t()
        var count = mach_msg_type_number_t(MemoryLayout<host_cpu_load_info_data_t>.size / MemoryLayout<integer_t>.size)
        let result = withUnsafeMutablePointer(to: &info) {
            $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
                host_statistics(mach_host_self(), HOST_CPU_LOAD_INFO, $0, &count)
            }
        }
        guard result == KERN_SUCCESS else { return nil }
        let user = UInt64(info.cpu_ticks.0), system = UInt64(info.cpu_ticks.1)
        let idle = UInt64(info.cpu_ticks.2), nice = UInt64(info.cpu_ticks.3)
        let busy = user + system + nice
        let total = busy + idle
        defer { previousCPUTicks = (busy, total) }
        guard let previous = previousCPUTicks, total > previous.total else { return nil }
        return Float(Double(busy - previous.busy) / Double(total - previous.total))
    }

    /// Memory "used" as Activity Monitor defines it: app memory + wired + compressed.
    private func readMemory() -> (used: UInt64, pressure: Int)? {
        var stats = vm_statistics64_data_t()
        var count = mach_msg_type_number_t(MemoryLayout<vm_statistics64_data_t>.size / MemoryLayout<integer_t>.size)
        let result = withUnsafeMutablePointer(to: &stats) {
            $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
                host_statistics64(mach_host_self(), HOST_VM_INFO64, $0, &count)
            }
        }
        guard result == KERN_SUCCESS else { return nil }
        let pageSize = UInt64(vm_kernel_page_size)
        let appPages = UInt64(stats.internal_page_count) &- UInt64(stats.purgeable_count)
        let used = (appPages + UInt64(stats.wire_count) + UInt64(stats.compressor_page_count)) * pageSize

        var pressure: Int32 = 1
        var size = MemoryLayout<Int32>.size
        sysctlbyname("kern.memorystatus_vm_pressure_level", &pressure, &size, nil, 0)
        return (used, Int(pressure))
    }

    /// Total bytes in/out across non-loopback interfaces, using 64-bit counters (NET_RT_IFLIST2).
    private func readNetworkTotals() -> (inBytes: UInt64, outBytes: UInt64)? {
        var mib: [Int32] = [CTL_NET, PF_ROUTE, 0, 0, NET_RT_IFLIST2, 0]
        var length = 0
        guard sysctl(&mib, 6, nil, &length, nil, 0) == 0, length > 0 else { return nil }
        // Reuse one buffer; only grow when the interface list does
        if interfaceBuffer.count < length { interfaceBuffer = [UInt8](repeating: 0, count: length + 512) }
        let ok = interfaceBuffer.withUnsafeMutableBytes { raw in
            sysctl(&mib, 6, raw.baseAddress, &length, nil, 0) == 0
        }
        guard ok else { return nil }

        var inBytes: UInt64 = 0
        var outBytes: UInt64 = 0
        interfaceBuffer.withUnsafeBytes { raw in
            guard let base = raw.baseAddress else { return }
            var offset = 0
            while offset + MemoryLayout<if_msghdr>.size <= length {
                let header = base.advanced(by: offset).assumingMemoryBound(to: if_msghdr.self).pointee
                if header.ifm_msglen == 0 { break }
                if Int32(header.ifm_type) == RTM_IFINFO2 {
                    let msg = base.advanced(by: offset).assumingMemoryBound(to: if_msghdr2.self).pointee
                    let isLoopback = (msg.ifm_flags & IFF_LOOPBACK) != 0
                    let isUp = (msg.ifm_flags & IFF_UP) != 0
                    if isUp && !isLoopback {
                        inBytes &+= msg.ifm_data.ifi_ibytes
                        outBytes &+= msg.ifm_data.ifi_obytes
                    }
                }
                offset += Int(header.ifm_msglen)
            }
        }
        return (inBytes, outBytes)
    }

    /// Whole-system power draw in watts from the battery controller's telemetry.
    private func readSystemPowerWatts() -> Double? {
        if batteryService == 0 {
            batteryService = IOServiceGetMatchingService(kIOMainPortDefault, IOServiceMatching("AppleSmartBattery"))
            guard batteryService != 0 else { return nil }
        }
        // `SystemLoad` (mW) covers the whole machine, on battery or adapter power
        if let telemetry = IORegistryEntryCreateCFProperty(batteryService, "PowerTelemetryData" as CFString, kCFAllocatorDefault, 0)?
            .takeRetainedValue() as? [String: Any],
           let load = telemetry["SystemLoad"] as? NSNumber, load.doubleValue > 0 {
            return load.doubleValue / 1000
        }
        // Fallback: battery voltage × current while discharging
        guard let voltage = IORegistryEntryCreateCFProperty(batteryService, "Voltage" as CFString, kCFAllocatorDefault, 0)?
                .takeRetainedValue() as? NSNumber,
              let amperage = IORegistryEntryCreateCFProperty(batteryService, "InstantAmperage" as CFString, kCFAllocatorDefault, 0)?
                .takeRetainedValue() as? NSNumber
        else { return nil }
        let milliamps = Double(Int64(bitPattern: amperage.uint64Value))
        guard milliamps < 0 else { return nil }
        return voltage.doubleValue / 1000 * (-milliamps / 1000)
    }
}
