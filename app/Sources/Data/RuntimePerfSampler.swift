import CoreFoundation
import Darwin
import Foundation
import os

@_silgen_name("proc_listchildpids")
private func darwinProcListChildPids(_ ppid: pid_t, _ buffer: UnsafeMutableRawPointer?, _ buffersize: Int32) -> Int32

public struct RuntimePerfSnapshot: Codable, Equatable, Hashable, Sendable {
    public let timestamp, checkpoint, thermal_state_label: String
    public let phys_footprint_bytes, compressed_bytes, resident_size_bytes, peak_footprint_bytes: UInt64
    public let logical_writes_bytes, diskio_bytes_written: UInt64
    public let disk_writes_delta_bytes, webkit_phys_footprint_bytes: UInt64?
    public let pkg_idle_wakeups, interrupt_wakeups: UInt64
    public let thread_count, thermal_state: Int
    public let user_time_ms, system_time_ms: Double
    public let active_cpu_pct, idle_wakeups_per_s: Double?
    private let emitCompressedBytes, emitThermalState: Bool

    private enum CodingKeys: String, CodingKey {
        case timestamp, checkpoint, thermal_state_label, phys_footprint_bytes, compressed_bytes
        case resident_size_bytes, peak_footprint_bytes, logical_writes_bytes, diskio_bytes_written
        case disk_writes_delta_bytes, webkit_phys_footprint_bytes, pkg_idle_wakeups, interrupt_wakeups
        case thread_count, thermal_state, user_time_ms, system_time_ms, active_cpu_pct, idle_wakeups_per_s
    }

    public init(
        timestamp: String, checkpoint: String, thermal_state_label: String,
        phys_footprint_bytes: UInt64, compressed_bytes: UInt64, resident_size_bytes: UInt64,
        peak_footprint_bytes: UInt64, logical_writes_bytes: UInt64, diskio_bytes_written: UInt64,
        pkg_idle_wakeups: UInt64, interrupt_wakeups: UInt64, thread_count: Int, thermal_state: Int,
        user_time_ms: Double, system_time_ms: Double, active_cpu_pct: Double?, idle_wakeups_per_s: Double?,
        disk_writes_delta_bytes: UInt64? = nil, webkit_phys_footprint_bytes: UInt64? = nil,
        emitCompressedBytes: Bool? = nil, emitThermalState: Bool? = nil
    ) {
        (self.timestamp, self.checkpoint, self.thermal_state_label) = (timestamp, checkpoint, thermal_state_label)
        (self.phys_footprint_bytes, self.compressed_bytes, self.resident_size_bytes, self.peak_footprint_bytes) =
            (phys_footprint_bytes, compressed_bytes, resident_size_bytes, peak_footprint_bytes)
        (self.logical_writes_bytes, self.diskio_bytes_written, self.disk_writes_delta_bytes, self.webkit_phys_footprint_bytes) =
            (logical_writes_bytes, diskio_bytes_written, disk_writes_delta_bytes, webkit_phys_footprint_bytes)
        (self.pkg_idle_wakeups, self.interrupt_wakeups, self.thread_count, self.thermal_state) =
            (pkg_idle_wakeups, interrupt_wakeups, thread_count, thermal_state)
        (self.user_time_ms, self.system_time_ms, self.active_cpu_pct, self.idle_wakeups_per_s) =
            (user_time_ms, system_time_ms, active_cpu_pct, idle_wakeups_per_s)
        self.emitCompressedBytes = emitCompressedBytes ?? (compressed_bytes > 0)
        self.emitThermalState = emitThermalState ?? (thermal_state > 0)
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let compressed = try c.decode(UInt64.self, forKey: .compressed_bytes)
        let thermal = try c.decode(Int.self, forKey: .thermal_state)
        self.init(
            timestamp: try c.decode(String.self, forKey: .timestamp), checkpoint: try c.decode(String.self, forKey: .checkpoint),
            thermal_state_label: try c.decode(String.self, forKey: .thermal_state_label),
            phys_footprint_bytes: try c.decode(UInt64.self, forKey: .phys_footprint_bytes), compressed_bytes: compressed,
            resident_size_bytes: try c.decode(UInt64.self, forKey: .resident_size_bytes),
            peak_footprint_bytes: try c.decode(UInt64.self, forKey: .peak_footprint_bytes),
            logical_writes_bytes: try c.decode(UInt64.self, forKey: .logical_writes_bytes),
            diskio_bytes_written: try c.decode(UInt64.self, forKey: .diskio_bytes_written),
            pkg_idle_wakeups: try c.decode(UInt64.self, forKey: .pkg_idle_wakeups),
            interrupt_wakeups: try c.decode(UInt64.self, forKey: .interrupt_wakeups),
            thread_count: try c.decode(Int.self, forKey: .thread_count), thermal_state: thermal,
            user_time_ms: try c.decode(Double.self, forKey: .user_time_ms),
            system_time_ms: try c.decode(Double.self, forKey: .system_time_ms),
            active_cpu_pct: try c.decodeIfPresent(Double.self, forKey: .active_cpu_pct),
            idle_wakeups_per_s: try c.decodeIfPresent(Double.self, forKey: .idle_wakeups_per_s),
            disk_writes_delta_bytes: try c.decodeIfPresent(UInt64.self, forKey: .disk_writes_delta_bytes),
            webkit_phys_footprint_bytes: try c.decodeIfPresent(UInt64.self, forKey: .webkit_phys_footprint_bytes),
            emitCompressedBytes: compressed > 0, emitThermalState: thermal > 0
        )
    }

    public static func == (lhs: RuntimePerfSnapshot, rhs: RuntimePerfSnapshot) -> Bool {
        lhs.timestamp == rhs.timestamp && lhs.checkpoint == rhs.checkpoint && lhs.thermal_state_label == rhs.thermal_state_label
            && lhs.phys_footprint_bytes == rhs.phys_footprint_bytes && lhs.compressed_bytes == rhs.compressed_bytes
            && lhs.resident_size_bytes == rhs.resident_size_bytes && lhs.peak_footprint_bytes == rhs.peak_footprint_bytes
            && lhs.logical_writes_bytes == rhs.logical_writes_bytes && lhs.diskio_bytes_written == rhs.diskio_bytes_written
            && lhs.disk_writes_delta_bytes == rhs.disk_writes_delta_bytes && lhs.webkit_phys_footprint_bytes == rhs.webkit_phys_footprint_bytes
            && lhs.pkg_idle_wakeups == rhs.pkg_idle_wakeups && lhs.interrupt_wakeups == rhs.interrupt_wakeups
            && lhs.thread_count == rhs.thread_count && lhs.thermal_state == rhs.thermal_state
            && lhs.user_time_ms == rhs.user_time_ms && lhs.system_time_ms == rhs.system_time_ms
            && lhs.active_cpu_pct == rhs.active_cpu_pct && lhs.idle_wakeups_per_s == rhs.idle_wakeups_per_s
    }

    public func hash(into hasher: inout Hasher) {
        hasher.combine(timestamp); hasher.combine(checkpoint); hasher.combine(phys_footprint_bytes)
        hasher.combine(compressed_bytes); hasher.combine(peak_footprint_bytes); hasher.combine(disk_writes_delta_bytes)
        hasher.combine(webkit_phys_footprint_bytes); hasher.combine(thread_count); hasher.combine(thermal_state)
    }

    public func toPerfSampleDrafts(sessionId: String = "") -> [ObsPerfSampleDraft] {
        let diskMeta: String? = (logical_writes_bytes > 0 && diskio_bytes_written > 0 && logical_writes_bytes != diskio_bytes_written)
            ? ObsCompactJSON.encodeDictionary(["logical_writes_bytes": "\(logical_writes_bytes)", "diskio_bytes_written": "\(diskio_bytes_written)"]) : nil
        func draft(_ kind: ObsPerfSampleKind, _ metric: String, _ value: Double, _ unit: String, _ meta: String? = nil) -> ObsPerfSampleDraft {
            ObsPerfSampleDraft(sessionId: sessionId, ts: timestamp, sampleKind: kind, metricName: metric, value: value, unit: unit, metaJSON: meta)
        }
        var out = [
            draft(.memory, ObsPerfMetricName.physFootprintBytes, Double(phys_footprint_bytes), "bytes"),
            draft(.memory, ObsPerfMetricName.peakFootprintBytes, Double(peak_footprint_bytes), "bytes"),
            draft(.cpu, ObsPerfMetricName.threadCount, Double(thread_count), "count"),
            draft(.disk, ObsPerfMetricName.diskWritesBytes, Double(max(logical_writes_bytes, diskio_bytes_written)), "bytes", diskMeta),
        ]
        if compressed_bytes > 0 || emitCompressedBytes { out.append(draft(.memory, ObsPerfMetricName.compressedBytes, Double(compressed_bytes), "bytes")) }
        if let child = webkit_phys_footprint_bytes, child > 0 { out.append(draft(.memory, ObsPerfMetricName.webkitPhysFootprintBytes, Double(child), "bytes")) }
        if thermal_state > 0 || emitThermalState {
            out.append(draft(.energy, ObsPerfMetricName.thermalState, Double(thermal_state), "level", ObsCompactJSON.encodeDictionary(["label": thermal_state_label])))
        }
        if let delta = disk_writes_delta_bytes { out.append(draft(.disk, ObsPerfMetricName.diskWritesDeltaBytes, Double(delta), "bytes")) }
        if let active_cpu_pct { out.append(draft(.cpu, ObsPerfMetricName.activeCpuPct, active_cpu_pct, "pct")) }
        if let idle_wakeups_per_s { out.append(draft(.energy, ObsPerfMetricName.idleWakeupsPerS, idle_wakeups_per_s, "wakeups_per_s")) }
        return out
    }
}

public final class ObsSignposter: @unchecked Sendable {
    private let signposter: OSSignposter

    public init(category: String = "Performance") {
        self.signposter = OSSignposter(subsystem: ObsLog.subsystem, category: category)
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

public enum ObsLaunchClock {
    private final class State: @unchecked Sendable {
        var mainEntryUptimeNs: UInt64 = 0
        var processAgeAtMainMs: Double?
    }

    private static let lock = UnfairLock()
    private static let state = State()

    @discardableResult
    public static func markMainEntryIfNeeded() -> UInt64 {
        lock.withLock {
            if state.mainEntryUptimeNs == 0 {
                state.mainEntryUptimeNs = RuntimePerfSampler.monotonicUptimeNanoseconds()
                state.processAgeAtMainMs = RuntimePerfSampler.elapsedSinceProcessStartMs()
            }
            return state.mainEntryUptimeNs
        }
    }

    public static var mainEntryUptimeNs: UInt64 { markMainEntryIfNeeded() }

    public static var processAgeAtMainMs: Double? {
        _ = markMainEntryIfNeeded()
        return lock.withLock { state.processAgeAtMainMs }
    }

    public static func monotonicElapsedMs(
        since startUptimeNs: UInt64,
        nowNs: UInt64 = RuntimePerfSampler.monotonicUptimeNanoseconds()
    ) -> Double {
        guard nowNs >= startUptimeNs else { return 0 }
        return Double(nowNs - startUptimeNs) / 1_000_000.0
    }

    public static func elapsedSinceMainEntryMs(
        nowNs: UInt64 = RuntimePerfSampler.monotonicUptimeNanoseconds()
    ) -> Double {
        monotonicElapsedMs(since: markMainEntryIfNeeded(), nowNs: nowNs)
    }

    public static func computeMonotonicTTIMs(
        firstFrameMs: Double,
        initialQueryMs: Double,
        currentElapsedMs: Double? = nil
    ) -> Double {
        let nowMs = currentElapsedMs ?? elapsedSinceMainEntryMs()
        return max(0, max(nowMs, max(firstFrameMs, initialQueryMs)))
    }
}

public final class RuntimePerfSampler: @unchecked Sendable {
    public static let shared = RuntimePerfSampler()

    private static let timebase: mach_timebase_info_data_t = {
        var info = mach_timebase_info_data_t()
        mach_timebase_info(&info)
        return info.denom == 0 ? mach_timebase_info_data_t(numer: 1, denom: 1) : info
    }()

    private struct PreviousSample {
        let wallNs: UInt64
        let cpuTimeNs: UInt64
        let totalWakeups: UInt64
        let diskWritesBytes: UInt64
        let compressedBytes: UInt64
        let thermalState: Int
    }

    private struct PreviousDBStorage {
        let dbBytes: Int64
        let walBytes: Int64
    }

    private let stateLock = UnfairLock()
    private var previousSample: PreviousSample?
    private var previousDBStorageByPath: [String: PreviousDBStorage] = [:]

    private init() {}

    public static func monotonicUptimeNanoseconds() -> UInt64 { ticksToNanoseconds(mach_continuous_time()) }

    public static func activeUptimeNanoseconds() -> UInt64 { ticksToNanoseconds(mach_absolute_time()) }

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
        let compressed = vmOk ? UInt64(vmInfo.compressed) : 0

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
        let logicalWrites = rusageOk ? rusage.ri_logical_writes : 0
        let diskioWrites = rusageOk ? rusage.ri_diskio_byteswritten : 0
        let currentDiskWrites = max(logicalWrites, diskioWrites)
        let finalPhys = (vmPhys > 0 || !rusageOk) ? vmPhys : rusage.ri_phys_footprint

        let childFootprint = Self.sampleChildProcessFootprintBytes()
        let (thermalLevel, thermalLabel) = Self.currentThermalState()
        let totalCpuNs = userTimeNs &+ systemTimeNs
        let totalWakeups = pkgIdleWakeups &+ interruptWakeups

        let deltaState: (cpuPct: Double?, wakeupsPerSec: Double?, diskDelta: UInt64?, emitCompressed: Bool, emitThermal: Bool) =
            stateLock.withLock {
                defer {
                    previousSample = PreviousSample(
                        wallNs: nowWallNs, cpuTimeNs: totalCpuNs, totalWakeups: totalWakeups,
                        diskWritesBytes: currentDiskWrites, compressedBytes: compressed, thermalState: thermalLevel
                    )
                }
                guard let prev = previousSample else {
                    return (nil, nil, nil, compressed > 0, thermalLevel > 0)
                }
                let emitComp = compressed > 0 || compressed != prev.compressedBytes
                let emitTherm = thermalLevel > 0 || thermalLevel != prev.thermalState
                let diskDelta: UInt64? = currentDiskWrites >= prev.diskWritesBytes
                    ? (currentDiskWrites - prev.diskWritesBytes) : nil
                guard nowWallNs > prev.wallNs else {
                    return (nil, nil, diskDelta, emitComp, emitTherm)
                }
                let elapsedNs = nowWallNs - prev.wallNs
                guard elapsedNs >= 1_000_000 else {
                    return (nil, nil, diskDelta, emitComp, emitTherm)
                }
                let deltaCpu = totalCpuNs >= prev.cpuTimeNs ? (totalCpuNs - prev.cpuTimeNs) : 0
                let deltaWakeups = totalWakeups >= prev.totalWakeups ? (totalWakeups - prev.totalWakeups) : 0
                return (
                    (Double(deltaCpu) / Double(elapsedNs)) * 100.0,
                    Double(deltaWakeups) / (Double(elapsedNs) / 1_000_000_000.0),
                    diskDelta,
                    emitComp,
                    emitTherm
                )
            }

        return RuntimePerfSnapshot(
            timestamp: ts, checkpoint: checkpoint, thermal_state_label: thermalLabel,
            phys_footprint_bytes: finalPhys, compressed_bytes: compressed,
            resident_size_bytes: vmOk ? UInt64(vmInfo.resident_size) : 0,
            peak_footprint_bytes: rusageOk ? max(rusage.ri_lifetime_max_phys_footprint, finalPhys) : vmPhys,
            logical_writes_bytes: logicalWrites,
            diskio_bytes_written: diskioWrites,
            pkg_idle_wakeups: pkgIdleWakeups, interrupt_wakeups: interruptWakeups,
            thread_count: Self.currentThreadCount(), thermal_state: thermalLevel,
            user_time_ms: Double(userTimeNs) / 1_000_000.0, system_time_ms: Double(systemTimeNs) / 1_000_000.0,
            active_cpu_pct: deltaState.cpuPct, idle_wakeups_per_s: deltaState.wakeupsPerSec,
            disk_writes_delta_bytes: deltaState.diskDelta,
            webkit_phys_footprint_bytes: childFootprint > 0 ? childFootprint : nil,
            emitCompressedBytes: deltaState.emitCompressed,
            emitThermalState: deltaState.emitThermal
        )
    }

    internal static func sampleChildProcessFootprintBytes(parentPid: pid_t = getpid()) -> UInt64 {
        let estimated = darwinProcListChildPids(parentPid, nil, 0)
        guard estimated > 0 else { return 0 }
        let capacity = min(max(Int(estimated), 16), 256)
        var pids = [pid_t](repeating: 0, count: capacity)
        let bufferBytes = Int32(capacity * MemoryLayout<pid_t>.stride)
        let count = pids.withUnsafeMutableBufferPointer { buf -> Int32 in
            guard let base = buf.baseAddress else { return 0 }
            return darwinProcListChildPids(parentPid, base, bufferBytes)
        }
        guard count > 0 else { return 0 }
        let limit = min(Int(count), capacity)
        var totalFootprint: UInt64 = 0
        for idx in 0..<limit {
            let childPid = pids[idx]
            guard childPid > 0, childPid != parentPid else { continue }
            var childRusage = rusage_info_v4()
            let rc = withUnsafeMutablePointer(to: &childRusage) {
                $0.withMemoryRebound(to: rusage_info_t?.self, capacity: 1) {
                    proc_pid_rusage(childPid, RUSAGE_INFO_V4, $0)
                }
            }
            if rc == 0 {
                let (sum, overflow) = totalFootprint.addingReportingOverflow(childRusage.ri_phys_footprint)
                totalFootprint = overflow ? UInt64.max : sum
            }
        }
        return totalFootprint
    }

    internal static func ticksToNanoseconds(_ ticks: UInt64) -> UInt64 {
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

    public func sampleDatabaseStorage(
        databasePath: String,
        sessionId: String = ""
    ) -> (snapshot: ObsDiskGrowthSnapshot, drafts: [ObsPerfSampleDraft]) {
        func statBytes(_ path: String) -> Int64 {
            var st = Darwin.stat()
            return stat(path, &st) == 0 ? Int64(st.st_size) : 0
        }
        let dbBytes = statBytes(databasePath)
        let walBytes = statBytes(databasePath + "-wal")
        let (dbDelta, walDelta): (Int64?, Int64?) = stateLock.withLock {
            defer { previousDBStorageByPath[databasePath] = PreviousDBStorage(dbBytes: dbBytes, walBytes: walBytes) }
            guard let prev = previousDBStorageByPath[databasePath] else { return (nil, nil) }
            return (dbBytes - prev.dbBytes, walBytes - prev.walBytes)
        }
        let ts = ObsTimestamp.nowISO8601()
        var drafts: [ObsPerfSampleDraft] = [
            ObsPerfSampleDraft(sessionId: sessionId, ts: ts, sampleKind: .disk, metricName: "db_file_bytes", value: Double(dbBytes), unit: "bytes"),
            ObsPerfSampleDraft(sessionId: sessionId, ts: ts, sampleKind: .disk, metricName: "db_wal_bytes", value: Double(walBytes), unit: "bytes"),
        ]
        if let dbDelta, dbDelta != 0 {
            drafts.append(ObsPerfSampleDraft(
                sessionId: sessionId, ts: ts, sampleKind: .database,
                metricName: ObsPerfMetricName.dbFileGrowthBytes, value: Double(dbDelta), unit: "bytes"
            ))
        }
        if let walDelta, walDelta != 0 {
            drafts.append(ObsPerfSampleDraft(
                sessionId: sessionId, ts: ts, sampleKind: .database,
                metricName: ObsPerfMetricName.dbWalGrowthBytes, value: Double(walDelta), unit: "bytes"
            ))
        }
        let snap = ObsDiskGrowthSnapshot(
            db_file_bytes: dbBytes,
            wal_file_bytes: walBytes,
            db_growth_bytes: dbDelta,
            wal_growth_bytes: walDelta
        )
        return (snap, drafts)
    }
}

public struct ObsDiskGrowthSnapshot: Codable, Equatable, Hashable, Sendable {
    public let db_file_bytes, wal_file_bytes: Int64
    public let db_growth_bytes, wal_growth_bytes: Int64?
}

public struct MainThreadFluidityStats: Codable, Equatable, Hashable, Sendable {
    public let hang_count, hitch_count: Int
    public let max_turn_ms: Double
    public let last_hang_ms, last_hitch_ms, hitch_threshold_ms: Double?
    public let hang_threshold_ms: Double
}

public final class ObsActiveSpan: @unchecked Sendable {
    public let context: ObsTraceContext, name: String, kind: ObsSpanKind, startedAt: String, startUptimeNs: UInt64
    private let lock = UnfairLock(), signpostHandle: ObsSignpostHandle?, metricName: String?, persistPerfSample: Bool, minPersistMs: Double
    private var attributes: [String: String], ended = false, completed: ObsCompletedSpan?
    private weak var recorder: ObservabilityRecorder?

    public init(
        context: ObsTraceContext, name: String, kind: ObsSpanKind, metricName: String? = nil,
        attributes: [String: String]? = nil, signpostHandle: ObsSignpostHandle? = nil,
        persistPerfSample: Bool = true, minPersistMs: Double = 0, recorder: ObservabilityRecorder? = nil
    ) {
        (self.context, self.name, self.kind, self.startedAt, self.startUptimeNs) =
            (context, name, kind, ObsTimestamp.nowISO8601(), RuntimePerfSampler.monotonicUptimeNanoseconds())
        (self.attributes, self.signpostHandle, self.metricName, self.persistPerfSample, self.minPersistMs, self.recorder) =
            (attributes ?? [:], signpostHandle, metricName, persistPerfSample, max(0, minPersistMs), recorder)
    }

    public func setAttribute(_ key: String, _ value: String) {
        lock.withLock { if !ended { attributes[key] = value } }
    }

    public func child(
        name: String, kind: ObsSpanKind, metricName: String? = nil, attributes: [String: String]? = nil,
        persistPerfSample: Bool = true, minPersistMs: Double = 0
    ) -> ObsActiveSpan {
        ObsActiveSpan(context: context.child(), name: name, kind: kind, metricName: metricName, attributes: attributes,
                      persistPerfSample: persistPerfSample, minPersistMs: minPersistMs, recorder: recorder)
    }

    @discardableResult
    public func end(status: ObsSpanStatus = .ok, attributes extra: [String: String]? = nil) -> ObsCompletedSpan {
        let nowNs = RuntimePerfSampler.monotonicUptimeNanoseconds()
        let result: (span: ObsCompletedSpan, firstEnd: Bool) = lock.withLock {
            if let existing = completed { return (existing, false) }
            ended = true
            if let extra { for (k, v) in extra { attributes[k] = v } }
            let elapsedMs = Double(nowNs >= startUptimeNs ? (nowNs - startUptimeNs) : 0) / 1_000_000.0
            let sanitized = ObsSanitizer.sanitizeMetaDictionary(attributes)
            let span = ObsCompletedSpan(
                trace_id: context.traceId, span_id: context.spanId, parent_span_id: context.parentSpanId,
                name: name, kind: kind.rawValue, status: status.rawValue, started_at: startedAt,
                duration_ms: elapsedMs, attributes: (sanitized?.isEmpty == false) ? sanitized : nil
            )
            completed = span
            return (span, true)
        }
        if result.firstEnd {
            _ = signpostHandle?.end()
            recorder?.recordSpan(result.span, metricName: metricName, persistPerfSample: persistPerfSample, minPersistMs: minPersistMs)
        }
        return result.span
    }
}

public final class MainThreadHangObserver: @unchecked Sendable {
    public let thresholdMs: Double
    public let hitchThresholdMs: Double?

    private static let willStartLiveScrollNotification = Notification.Name("NSScrollViewWillStartLiveScrollNotification")
    private static let didEndLiveScrollNotification = Notification.Name("NSScrollViewDidEndLiveScrollNotification")
    private static let eventTrackingRunLoopMode = "NSEventTrackingRunLoopMode"

    private final class ObserverHolder: @unchecked Sendable {
        var startObserver: CFRunLoopObserver?, endObserver: CFRunLoopObserver?
        var scrollStartObserver: NSObjectProtocol?, scrollEndObserver: NSObjectProtocol?
        var turnStartActiveNs: UInt64 = 0, isRunning = false
        var activeLiveScrollCount = 0, turnSawLiveScroll = false
        var hangCount = 0, hitchCount = 0, maxTurnMs = 0.0
        var lastHangMs: Double?, lastHitchMs: Double?, lastHitchEmitNs: UInt64 = 0
    }

    private final class DetachBox: @unchecked Sendable {
        let startObserver: CFRunLoopObserver?, endObserver: CFRunLoopObserver?
        let scrollStartObserver: NSObjectProtocol?, scrollEndObserver: NSObjectProtocol?
        init(
            _ start: CFRunLoopObserver?, _ end: CFRunLoopObserver?,
            _ scrollStart: NSObjectProtocol?, _ scrollEnd: NSObjectProtocol?
        ) {
            (startObserver, endObserver, scrollStartObserver, scrollEndObserver) = (start, end, scrollStart, scrollEnd)
        }
        func detachOnMain() {
            let mainRL = CFRunLoopGetMain()
            for obs in [startObserver, endObserver].compactMap({ $0 }) {
                CFRunLoopRemoveObserver(mainRL, obs, .commonModes)
                CFRunLoopObserverInvalidate(obs)
            }
            let center = NotificationCenter.default
            for token in [scrollStartObserver, scrollEndObserver].compactMap({ $0 }) {
                center.removeObserver(token)
            }
        }
    }

    private let lock = UnfairLock(), holder = ObserverHolder(), hitchCooldownNs: UInt64
    private let onHang: @Sendable (Double) -> Void
    private let onHitch: (@Sendable (Double) -> Void)?
    private let onScrollHitch: (@Sendable (Double) -> Void)?

    public init(
        thresholdMs: Double = 250.0, hitchThresholdMs: Double?, hitchCooldownSeconds: TimeInterval = 1.0,
        onHang: @escaping @Sendable (Double) -> Void,
        onHitch: (@Sendable (Double) -> Void)? = nil,
        onScrollHitch: (@Sendable (Double) -> Void)? = nil
    ) {
        let resolvedHang = max(16.0, thresholdMs)
        self.thresholdMs = resolvedHang
        self.hitchThresholdMs = hitchThresholdMs.flatMap { $0.isFinite ? max(16.0, $0) : nil }.flatMap { $0 < resolvedHang ? $0 : nil }
        self.hitchCooldownNs = UInt64(max(0, hitchCooldownSeconds) * 1_000_000_000.0)
        (self.onHang, self.onHitch, self.onScrollHitch) = (onHang, onHitch, onScrollHitch)
    }

    private static func makeFluidityHandler(
        metric: String, thresholdMs: Double, logHang: Bool, recorder: ObservabilityRecorder, metaProvider: (@Sendable () -> [String: String])?
    ) -> @Sendable (Double) -> Void {
        let thresholdStr = String(format: "%.0f", max(16.0, thresholdMs))
        return { [weak recorder] elapsedMs in
            guard let recorder else { return }
            var meta = metaProvider?() ?? [:]
            meta["source"] = "runloop_observer"; meta["threshold_ms"] = thresholdStr
            recorder.recordPerfSample(kind: .fluidity, metricName: metric, value: (elapsedMs * 1000.0).rounded() / 1000.0, unit: "ms", meta: meta)
            if logHang { ObsLog.performance.warning("Main thread hang detected: \(String(format: "%.1f", elapsedMs), privacy: .public)ms") }
        }
    }

    private static func makeScrollHitchHandler(
        recorder: ObservabilityRecorder, metaProvider: (@Sendable () -> [String: String])?
    ) -> @Sendable (Double) -> Void {
        return { [weak recorder] elapsedMs in
            guard let recorder else { return }
            let meta = metaProvider?() ?? [:]
            let rawView = meta["view"] ?? meta["screen"] ?? meta["tab"] ?? "scroll_view"
            let sanitizedView = ObsSanitizer.sanitizeText(rawView, maxLength: 64)
            recorder.recordScrollHitch(view: sanitizedView.isEmpty ? "scroll_view" : sanitizedView, durationMs: elapsedMs)
        }
    }

    public convenience init(
        hitchThresholdMs: Double = 32.0, hangThresholdMs: Double = 250.0, hitchCooldownSeconds: TimeInterval = 1.0,
        recorder: ObservabilityRecorder, metaProvider: (@Sendable () -> [String: String])? = nil
    ) {
        self.init(
            thresholdMs: hangThresholdMs, hitchThresholdMs: hitchThresholdMs, hitchCooldownSeconds: hitchCooldownSeconds,
            onHang: Self.makeFluidityHandler(metric: ObsPerfMetricName.hangMs, thresholdMs: hangThresholdMs, logHang: true, recorder: recorder, metaProvider: metaProvider),
            onHitch: Self.makeFluidityHandler(metric: ObsPerfMetricName.hitchMs, thresholdMs: hitchThresholdMs, logHang: false, recorder: recorder, metaProvider: metaProvider),
            onScrollHitch: Self.makeScrollHitchHandler(recorder: recorder, metaProvider: metaProvider)
        )
    }

    public func fluidityStats() -> MainThreadFluidityStats {
        func r(_ v: Double) -> Double { (v * 1000.0).rounded() / 1000.0 }
        return lock.withLock {
            MainThreadFluidityStats(
                hang_count: holder.hangCount, hitch_count: holder.hitchCount, max_turn_ms: r(holder.maxTurnMs),
                last_hang_ms: holder.lastHangMs.map(r), last_hitch_ms: holder.lastHitchMs.map(r),
                hitch_threshold_ms: hitchThresholdMs, hang_threshold_ms: thresholdMs
            )
        }
    }

    private func takeDetachBoxLocked() -> DetachBox? {
        holder.isRunning = false; holder.turnStartActiveNs = 0
        holder.activeLiveScrollCount = 0; holder.turnSawLiveScroll = false
        let s = holder.startObserver, e = holder.endObserver
        let ss = holder.scrollStartObserver, se = holder.scrollEndObserver
        holder.startObserver = nil; holder.endObserver = nil
        holder.scrollStartObserver = nil; holder.scrollEndObserver = nil
        return (s != nil || e != nil || ss != nil || se != nil) ? DetachBox(s, e, ss, se) : nil
    }

    deinit { lock.withLock { takeDetachBoxLocked() }?.detachOnMain() }

    public func start() {
        let shouldAttach = lock.withLock { () -> Bool in
            guard !holder.isRunning else { return false }
            holder.isRunning = true
            return true
        }
        guard shouldAttach else { return }
        if Thread.isMainThread { attachOnMainRunLoop() }
        else { DispatchQueue.main.async { [weak self] in self?.attachOnMainRunLoop() } }
    }

    public func stop() {
        guard let box = lock.withLock({ takeDetachBoxLocked() }) else { return }
        if Thread.isMainThread { box.detachOnMain() }
        else { DispatchQueue.main.async { box.detachOnMain() } }
    }

    private func handleLiveScrollChange(started: Bool) {
        lock.withLock {
            guard holder.isRunning else { return }
            if started {
                holder.activeLiveScrollCount += 1
                holder.turnSawLiveScroll = true
            } else {
                holder.activeLiveScrollCount = max(0, holder.activeLiveScrollCount - 1)
            }
        }
    }

    private func attachOnMainRunLoop() {
        let stillRunning = lock.withLock { holder.isRunning && holder.startObserver == nil && holder.endObserver == nil }
        guard stillRunning else { return }

        let startActivities: CFRunLoopActivity = [.entry, .afterWaiting, .beforeTimers]
        let endActivities: CFRunLoopActivity = [.beforeWaiting, .exit]

        let startObs = CFRunLoopObserverCreateWithHandler(kCFAllocatorDefault, startActivities.rawValue, true, 0) {
            [weak self] _, activity in
            self?.handleRunLoopActivity(activity, isEndPhase: false)
        }
        let endObs = CFRunLoopObserverCreateWithHandler(kCFAllocatorDefault, endActivities.rawValue, true, CFIndex.max) {
            [weak self] _, activity in
            self?.handleRunLoopActivity(activity, isEndPhase: true)
        }

        let center = NotificationCenter.default
        let scrollStartObs = center.addObserver(forName: Self.willStartLiveScrollNotification, object: nil, queue: nil) { [weak self] _ in
            self?.handleLiveScrollChange(started: true)
        }
        let scrollEndObs = center.addObserver(forName: Self.didEndLiveScrollNotification, object: nil, queue: nil) { [weak self] _ in
            self?.handleLiveScrollChange(started: false)
        }

        let mainRL = CFRunLoopGetMain()
        let attached = lock.withLock { () -> Bool in
            guard holder.isRunning, let startObs, let endObs else { return false }
            holder.startObserver = startObs
            holder.endObserver = endObs
            holder.scrollStartObserver = scrollStartObs
            holder.scrollEndObserver = scrollEndObs
            holder.turnStartActiveNs = 0
            holder.activeLiveScrollCount = 0
            holder.turnSawLiveScroll = false
            return true
        }
        if attached, let startObs, let endObs {
            CFRunLoopAddObserver(mainRL, startObs, .commonModes)
            CFRunLoopAddObserver(mainRL, endObs, .commonModes)
        } else {
            if let startObs { CFRunLoopObserverInvalidate(startObs) }
            if let endObs { CFRunLoopObserverInvalidate(endObs) }
            center.removeObserver(scrollStartObs)
            center.removeObserver(scrollEndObs)
        }
    }

    private func handleRunLoopActivity(_ activity: CFRunLoopActivity, isEndPhase: Bool) {
        let nowNs = RuntimePerfSampler.activeUptimeNanoseconds()
        let isTrackingMode = (CFRunLoopCopyCurrentMode(CFRunLoopGetMain())?.rawValue as String?) == Self.eventTrackingRunLoopMode
        var detectedHangMs: Double?
        var detectedHitchMs: Double?
        var detectedScrollHitch = false
        lock.withLock {
            guard holder.isRunning else {
                holder.turnStartActiveNs = 0
                holder.turnSawLiveScroll = false
                return
            }
            let isScrollingNow = holder.activeLiveScrollCount > 0 || isTrackingMode
            if isScrollingNow { holder.turnSawLiveScroll = true }
            func evaluateTurnLocked() {
                guard holder.turnStartActiveNs > 0, nowNs > holder.turnStartActiveNs else { return }
                let elapsedMs = Double(nowNs - holder.turnStartActiveNs) / 1_000_000.0
                guard elapsedMs.isFinite else { return }
                if elapsedMs > holder.maxTurnMs { holder.maxTurnMs = elapsedMs }
                if elapsedMs >= thresholdMs {
                    holder.hangCount += 1
                    holder.lastHangMs = elapsedMs
                    detectedHangMs = elapsedMs
                } else if let hitchMin = hitchThresholdMs, elapsedMs >= hitchMin {
                    holder.hitchCount += 1
                    holder.lastHitchMs = elapsedMs
                    if hitchCooldownNs == 0 || holder.lastHitchEmitNs == 0 || (nowNs &- holder.lastHitchEmitNs) >= hitchCooldownNs {
                        holder.lastHitchEmitNs = nowNs
                        detectedHitchMs = elapsedMs
                        detectedScrollHitch = holder.turnSawLiveScroll || isScrollingNow
                    }
                }
            }
            if isEndPhase {
                evaluateTurnLocked()
                holder.turnStartActiveNs = 0
                holder.turnSawLiveScroll = holder.activeLiveScrollCount > 0
            } else if activity.contains(.beforeTimers) {
                evaluateTurnLocked()
                holder.turnStartActiveNs = nowNs
                holder.turnSawLiveScroll = isScrollingNow
            } else if holder.turnStartActiveNs == 0 {
                holder.turnStartActiveNs = nowNs
                holder.turnSawLiveScroll = isScrollingNow
            }
        }
        if let hangMs = detectedHangMs {
            onHang(hangMs)
        } else if let hitchMs = detectedHitchMs {
            if detectedScrollHitch, let onScrollHitch {
                onScrollHitch(hitchMs)
            } else {
                onHitch?(hitchMs)
            }
        }
    }
}
