import Darwin
import Foundation
import os

public struct RuntimePerfSnapshot: Codable, Equatable, Hashable, Sendable {
    public let timestamp: String
    public let checkpoint: String
    public let thermal_state_label: String
    public let phys_footprint_bytes: UInt64
    public let compressed_bytes: UInt64
    public let resident_size_bytes: UInt64
    public let peak_footprint_bytes: UInt64
    public let logical_writes_bytes: UInt64
    public let diskio_bytes_written: UInt64
    public let pkg_idle_wakeups: UInt64
    public let interrupt_wakeups: UInt64
    public let thread_count: Int
    public let thermal_state: Int
    public let user_time_ms: Double
    public let system_time_ms: Double
    public let active_cpu_pct: Double?
    public let idle_wakeups_per_s: Double?

    public func toPerfSampleDrafts(sessionId: String = "") -> [ObsPerfSampleDraft] {
        let baseMeta = ObsCompactJSON.encodeDictionary(["checkpoint": checkpoint])
        let thermalMeta = ObsCompactJSON.encodeDictionary(["checkpoint": checkpoint, "label": thermal_state_label])
        let diskMeta = ObsCompactJSON.encodeDictionary([
            "checkpoint": checkpoint,
            "logical_writes_bytes": "\(logical_writes_bytes)",
            "diskio_bytes_written": "\(diskio_bytes_written)",
        ])
        var rows: [(ObsPerfSampleKind, String, Double, String, String?)] = [
            (.memory, ObsPerfMetricName.physFootprintBytes, Double(phys_footprint_bytes), "bytes", baseMeta),
            (.memory, ObsPerfMetricName.compressedBytes, Double(compressed_bytes), "bytes", baseMeta),
            (.memory, ObsPerfMetricName.peakFootprintBytes, Double(peak_footprint_bytes), "bytes", baseMeta),
            (.cpu, ObsPerfMetricName.threadCount, Double(thread_count), "count", baseMeta),
            (.energy, ObsPerfMetricName.thermalState, Double(thermal_state), "level", thermalMeta),
            (
                .disk, ObsPerfMetricName.diskWritesBytes,
                Double(max(logical_writes_bytes, diskio_bytes_written)), "bytes", diskMeta
            ),
        ]
        if let active_cpu_pct { rows.append((.cpu, ObsPerfMetricName.activeCpuPct, active_cpu_pct, "pct", baseMeta)) }
        if let idle_wakeups_per_s {
            rows.append((.energy, ObsPerfMetricName.idleWakeupsPerS, idle_wakeups_per_s, "wakeups_per_s", baseMeta))
        }
        return rows.map {
            ObsPerfSampleDraft(
                sessionId: sessionId, ts: timestamp, sampleKind: $0.0,
                metricName: $0.1, value: $0.2, unit: $0.3, metaJSON: $0.4
            )
        }
    }
}

/// Lightweight `OSSignposter` wrapper for Instruments & runtime interval timing.
public final class ObsSignposter: @unchecked Sendable {
    public static let subsystem = "com.ieltsworkbench.app"
    public let category: String
    private let signposter: OSSignposter

    public init(category: String = "Performance") {
        self.category = category
        self.signposter = OSSignposter(subsystem: Self.subsystem, category: category)
    }

    public func emitEvent(_ name: StaticString) {
        signposter.emitEvent(name, id: signposter.makeSignpostID())
    }

    public func measure<T>(_ name: StaticString, _ body: () throws -> T) rethrows -> (result: T, elapsedMs: Double) {
        let state = signposter.beginInterval(name, id: signposter.makeSignpostID())
        let startNs = RuntimePerfSampler.monotonicUptimeNanoseconds()
        defer { signposter.endInterval(name, state) }
        let result = try body()
        let endNs = RuntimePerfSampler.monotonicUptimeNanoseconds()
        return (result, Double(endNs >= startNs ? (endNs - startNs) : 0) / 1_000_000.0)
    }
}

/// Native macOS runtime telemetry sampler built on Darwin Mach/BSD APIs (zero background polling).
public final class RuntimePerfSampler: @unchecked Sendable {
    public static let shared = RuntimePerfSampler()

    private static let timebase: mach_timebase_info_data_t = {
        var info = mach_timebase_info_data_t()
        mach_timebase_info(&info)
        return info.denom == 0 ? mach_timebase_info_data_t(numer: 1, denom: 1) : info
    }()

    private let stateLock = UnfairLock()
    private var previousSample: (wallNs: UInt64, cpuTimeNs: UInt64, totalWakeups: UInt64)?

    private init() {}

    public static func monotonicUptimeNanoseconds() -> UInt64 { ticksToNanoseconds(mach_continuous_time()) }

    public static func elapsedSinceProcessStartMs() -> Double? {
        var mib: [Int32] = [CTL_KERN, KERN_PROC, KERN_PROC_PID, getpid()]
        var info = kinfo_proc()
        var size = MemoryLayout<kinfo_proc>.stride
        guard mib.withUnsafeMutableBufferPointer({ sysctl($0.baseAddress, UInt32($0.count), &info, &size, nil, 0) }) == 0 else {
            return nil
        }
        var nowTV = timeval()
        gettimeofday(&nowTV, nil)
        let s = info.kp_proc.p_starttime
        let diffMs = (Double(nowTV.tv_sec - s.tv_sec) + Double(nowTV.tv_usec - s.tv_usec) / 1_000_000.0) * 1000.0
        return diffMs.isFinite && diffMs >= 0 ? diffMs : nil
    }

    public func sample(checkpoint: String = "manual") -> RuntimePerfSnapshot {
        let nowWallNs = Self.monotonicUptimeNanoseconds()
        let ts = ObsTimestamp.nowISO8601()

        var vmInfo = task_vm_info_data_t()
        var vmCount = mach_msg_type_number_t(MemoryLayout<task_vm_info_data_t>.stride / MemoryLayout<integer_t>.stride)
        let vmOk = withUnsafeMutablePointer(to: &vmInfo) {
            $0.withMemoryRebound(to: integer_t.self, capacity: Int(vmCount)) {
                task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), $0, &vmCount)
            }
        } == KERN_SUCCESS
        let vmPhys = vmOk ? UInt64(vmInfo.phys_footprint) : 0

        var rusage = rusage_info_v4()
        let rusageOk = withUnsafeMutablePointer(to: &rusage) {
            $0.withMemoryRebound(to: rusage_info_t?.self, capacity: 1) {
                proc_pid_rusage(getpid(), RUSAGE_INFO_V4, $0)
            }
        } == 0
        let userTimeNs = rusageOk ? Self.ticksToNanoseconds(rusage.ri_user_time) : 0
        let systemTimeNs = rusageOk ? Self.ticksToNanoseconds(rusage.ri_system_time) : 0
        let pkgIdleWakeups = rusageOk ? rusage.ri_pkg_idle_wkups : 0
        let interruptWakeups = rusageOk ? rusage.ri_interrupt_wkups : 0
        let finalPhys = (vmPhys > 0 || !rusageOk) ? vmPhys : rusage.ri_phys_footprint

        let (thermalLevel, thermalLabel) = Self.currentThermalState()
        let totalCpuNs = userTimeNs &+ systemTimeNs
        let totalWakeups = pkgIdleWakeups &+ interruptWakeups
        let (activeCpuPct, wakeupsPerSec): (Double?, Double?) = stateLock.withLock {
            defer { previousSample = (nowWallNs, totalCpuNs, totalWakeups) }
            guard let prev = previousSample, nowWallNs > prev.wallNs else { return (nil, nil) }
            let elapsedNs = nowWallNs - prev.wallNs
            guard elapsedNs >= 1_000_000 else { return (nil, nil) }
            let deltaCpu = totalCpuNs >= prev.cpuTimeNs ? (totalCpuNs - prev.cpuTimeNs) : 0
            let deltaWakeups = totalWakeups >= prev.totalWakeups ? (totalWakeups - prev.totalWakeups) : 0
            return (
                (Double(deltaCpu) / Double(elapsedNs)) * 100.0,
                Double(deltaWakeups) / (Double(elapsedNs) / 1_000_000_000.0)
            )
        }

        return RuntimePerfSnapshot(
            timestamp: ts, checkpoint: checkpoint, thermal_state_label: thermalLabel,
            phys_footprint_bytes: finalPhys, compressed_bytes: vmOk ? UInt64(vmInfo.compressed) : 0,
            resident_size_bytes: vmOk ? UInt64(vmInfo.resident_size) : 0,
            peak_footprint_bytes: rusageOk ? max(rusage.ri_lifetime_max_phys_footprint, finalPhys) : vmPhys,
            logical_writes_bytes: rusageOk ? rusage.ri_logical_writes : 0,
            diskio_bytes_written: rusageOk ? rusage.ri_diskio_byteswritten : 0,
            pkg_idle_wakeups: pkgIdleWakeups, interrupt_wakeups: interruptWakeups,
            thread_count: Self.currentThreadCount(), thermal_state: thermalLevel,
            user_time_ms: Double(userTimeNs) / 1_000_000.0, system_time_ms: Double(systemTimeNs) / 1_000_000.0,
            active_cpu_pct: activeCpuPct, idle_wakeups_per_s: wakeupsPerSec
        )
    }

    private static func ticksToNanoseconds(_ ticks: UInt64) -> UInt64 {
        let tb = timebase
        guard tb.numer != tb.denom else { return ticks }
        let (high, low) = ticks.multipliedFullWidth(by: UInt64(tb.numer))
        if high == 0 { return low / UInt64(tb.denom) }
        let approx = (Double(ticks) * Double(tb.numer)) / Double(tb.denom)
        return approx.isFinite && approx >= 0 ? UInt64(approx) : ticks
    }

    private static func currentThreadCount() -> Int {
        var threadList: thread_act_array_t?
        var count: mach_msg_type_number_t = 0
        guard task_threads(mach_task_self_, &threadList, &count) == KERN_SUCCESS, let list = threadList else { return 0 }
        let total = Int(count)
        for i in 0..<total { mach_port_deallocate(mach_task_self_, list[i]) }
        vm_deallocate(
            mach_task_self_,
            vm_address_t(bitPattern: list),
            vm_size_t(total) * vm_size_t(MemoryLayout<thread_act_t>.stride)
        )
        return total
    }

    private static func currentThermalState() -> (Int, String) {
        switch ProcessInfo.processInfo.thermalState {
        case .nominal: return (0, "nominal")
        case .fair: return (1, "fair")
        case .serious: return (2, "serious")
        case .critical: return (3, "critical")
        @unknown default: return (-1, "unknown")
        }
    }
}
