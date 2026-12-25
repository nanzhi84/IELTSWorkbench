import Darwin
import Foundation
import SQLite3
import XCTest
import IELTSAppCore
import IELTSData

final class MetricKitAndRuntimeProbeTests: XCTestCase {
    private var tempDir: URL!

    override func setUpWithError() throws {
        try super.setUpWithError()
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("ielts-metrickit-probe-tests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        tempDir = dir
    }

    override func tearDownWithError() throws {
        if let tempDir {
            try? FileManager.default.removeItem(at: tempDir)
        }
        tempDir = nil
        try super.tearDownWithError()
    }

    private func fetchPerfSamples(
        at dbPath: String,
        sessionId: String
    ) throws -> [(kind: String, metric: String, value: Double, unit: String, metaJSON: String?)] {
        var handle: OpaquePointer?
        let openRC = sqlite3_open_v2(dbPath, &handle, SQLITE_OPEN_READONLY, nil)
        guard openRC == SQLITE_OK, let db = handle else {
            if let handle { sqlite3_close_v2(handle) }
            XCTFail("Failed to open SQLite db at \(dbPath)")
            return []
        }
        defer { sqlite3_close_v2(db) }

        let sql = """
        SELECT sample_kind, metric_name, value, unit, meta_json
        FROM obs_perf_samples
        WHERE session_id = ?
        ORDER BY id ASC;
        """
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK, let stmt else {
            XCTFail("Failed to prepare SQLite query")
            return []
        }
        defer { sqlite3_finalize(stmt) }
        sqlite3_bind_text(stmt, 1, sessionId, -1, unsafeBitCast(-1, to: sqlite3_destructor_type.self))

        var rows: [(String, String, Double, String, String?)] = []
        while sqlite3_step(stmt) == SQLITE_ROW {
            let kind = sqlite3_column_text(stmt, 0).map { String(cString: $0) } ?? ""
            let metric = sqlite3_column_text(stmt, 1).map { String(cString: $0) } ?? ""
            let value = sqlite3_column_double(stmt, 2)
            let unit = sqlite3_column_text(stmt, 3).map { String(cString: $0) } ?? ""
            let meta = sqlite3_column_text(stmt, 4).map { String(cString: $0) }
            rows.append((kind, metric, value, unit, meta))
        }
        return rows
    }

    func testStartupCrashErrorsBufferedAndReplayedOnAttachWithBound() throws {
        let dbURL = tempDir.appendingPathComponent("mk_errors.db")
        let db = try DatabaseManager(path: dbURL.path)
        let recorder = ObservabilityRecorder(
            database: db,
            sessionId: "sess-mk-errors",
            flushBatchSize: 100,
            flushIntervalSeconds: 60.0
        )

        let subscriber = WorkbenchMetricKitSubscriber()
        let totalErrors = WorkbenchMetricKitSubscriber.maxPendingErrors + 5
        let pendingErrors = (1...totalErrors).map { idx in
            WorkbenchMetricKitSubscriber.PendingError(
                source: "metrickit_crash",
                code: "SIG\(idx)",
                message: "Startup crash #\(idx)",
                ts: "2026-12-24T00:00:\(String(format: "%02d", idx % 60)).000Z"
            )
        }

        // Enqueue while recorder is nil -> must buffer up to maxPendingErrors without dropping all.
        subscriber.enqueueOrDeliver([], errors: pendingErrors)
        XCTAssertTrue(recorder.recentErrorEvents(limit: 50).isEmpty)

        // Attach recorder -> must replay buffered errors even when pendingDrafts is empty.
        subscriber.attachRecorder(recorder)

        let recorded = recorder.recentErrorEvents(limit: 50)
        // ObservabilityRecorder caps recentErrors at 30 and returns newest-first.
        XCTAssertEqual(recorded.count, 30)
        XCTAssertEqual(recorded.first?.code, "SIG\(totalErrors)")
        XCTAssertEqual(recorded.first?.source, "metrickit_crash")
        XCTAssertEqual(recorded.first?.message, "Startup crash #\(totalErrors)")
    }

    func testPendingDraftEvictionEmitsDropCountSampleOnAttach() async throws {
        let dbURL = tempDir.appendingPathComponent("mk_draft_eviction.db")
        let db = try DatabaseManager(path: dbURL.path)
        let sessionId = "sess-mk-evict"
        let recorder = ObservabilityRecorder(
            database: db,
            sessionId: sessionId,
            flushBatchSize: 200,
            flushIntervalSeconds: 60.0
        )

        let subscriber = WorkbenchMetricKitSubscriber()
        let overflowCount = 7
        let totalDrafts = WorkbenchMetricKitSubscriber.maxPendingDrafts + overflowCount
        let drafts = (1...totalDrafts).map { idx in
            ObsPerfSampleDraft(
                ts: "2026-12-24T01:00:00.000Z",
                sampleKind: .memory,
                metricName: ObsPerfMetricName.metrickitPeakFootprintBytes,
                value: Double(idx * 1024),
                unit: "bytes"
            )
        }

        subscriber.enqueueOrDeliver(drafts)
        subscriber.attachRecorder(recorder)
        _ = await recorder.flushNow()

        let rows = try fetchPerfSamples(at: dbURL.path, sessionId: sessionId)
        let peakRows = rows.filter { $0.metric == ObsPerfMetricName.metrickitPeakFootprintBytes }
        let dropRows = rows.filter { $0.metric == ObsPerfMetricName.metrickitPendingDraftsDropped }

        XCTAssertEqual(peakRows.count, WorkbenchMetricKitSubscriber.maxPendingDrafts)
        XCTAssertEqual(peakRows.first?.value, Double((overflowCount + 1) * 1024))
        XCTAssertEqual(dropRows.count, 1)
        XCTAssertEqual(dropRows.first?.kind, ObsPerfSampleKind.stability.rawValue)
        XCTAssertEqual(dropRows.first?.value, Double(overflowCount))
        XCTAssertEqual(dropRows.first?.unit, "count")
    }

    func testLaunchAndResponsivenessHistogramExtraction() throws {
        let subscriber = WorkbenchMetricKitSubscriber()
        let beginDate = Date(timeIntervalSince1970: 1_700_000_000)
        let endDate = Date(timeIntervalSince1970: 1_700_086_400)

        let drafts = subscriber.buildLaunchAndResponsivenessDrafts(
            beginDate: beginDate,
            endDate: endDate,
            timeToFirstDraw: [
                .init(startMs: 100, endMs: 200, count: 3),
                .init(startMs: 200, endMs: 300, count: 1),
            ],
            resumeTime: [
                .init(startMs: 20, endMs: 40, count: 4),
            ],
            extendedLaunch: [
                .init(startMs: 400, endMs: 500, count: 2),
                .init(startMs: 500, endMs: 600, count: 2),
            ],
            hangTime: [
                .init(startMs: 250, endMs: 350, count: 2),
                .init(startMs: 500, endMs: 700, count: 1),
            ]
        )

        XCTAssertEqual(drafts.count, 4)
        let byMetric = Dictionary(uniqueKeysWithValues: drafts.map { ($0.metricName, $0) })

        let firstDraw = try XCTUnwrap(byMetric[ObsPerfMetricName.metrickitLaunchFirstDrawMs])
        XCTAssertEqual(firstDraw.sampleKind, ObsPerfSampleKind.launch.rawValue)
        XCTAssertEqual(firstDraw.value, 150.0, accuracy: 0.001)
        XCTAssertEqual(firstDraw.unit, "ms")
        let firstDrawMeta = try XCTUnwrap(firstDraw.metaJSON)
        XCTAssertTrue(firstDrawMeta.contains("\"sample_count\":\"4\""))
        XCTAssertTrue(firstDrawMeta.contains("\"p95_ms\":\"250.000\""))

        let resume = try XCTUnwrap(byMetric[ObsPerfMetricName.metrickitLaunchResumeMs])
        XCTAssertEqual(resume.sampleKind, ObsPerfSampleKind.launch.rawValue)
        XCTAssertEqual(resume.value, 30.0, accuracy: 0.001)

        let extended = try XCTUnwrap(byMetric[ObsPerfMetricName.metrickitExtendedLaunchMs])
        XCTAssertEqual(extended.sampleKind, ObsPerfSampleKind.launch.rawValue)
        XCTAssertEqual(extended.value, 450.0, accuracy: 0.001)

        let hang = try XCTUnwrap(byMetric[ObsPerfMetricName.metrickitHangTimeMs])
        XCTAssertEqual(hang.sampleKind, ObsPerfSampleKind.fluidity.rawValue)
        XCTAssertEqual(hang.value, 300.0, accuracy: 0.001)
        let hangMeta = try XCTUnwrap(hang.metaJSON)
        XCTAssertTrue(hangMeta.contains("\"max_ms\":\"700.000\""))
    }

    func testFailedSyscallPreservesPreviousBaselineAndSkipsFailedDrafts() throws {
        let sampler = RuntimePerfSampler()
        let okChild = RuntimePerfSampler.ChildProcessFootprintProbeResult(
            footprintBytes: nil, status: .ok, scannedCount: 0, failedCount: 0
        )

        // Sample 1: valid baseline at t=1.0s
        let s1 = sampler.sample(
            checkpoint: "baseline",
            timestamp: "2026-12-24T00:00:01.000Z",
            readings: .init(
                nowWallNs: 1_000_000_000,
                vmOk: true, vmPhys: 100_000_000, compressed: 10_000_000, residentSize: 120_000_000,
                rusageOk: true, userTimeNs: 500_000_000, systemTimeNs: 100_000_000,
                pkgIdleWakeups: 100, interruptWakeups: 20,
                logicalWrites: 5_000_000, diskioWrites: 4_000_000,
                rusagePhysFootprint: 100_000_000, lifetimeMaxPhysFootprint: 110_000_000,
                threadCount: 12, thermalLevel: 0, thermalLabel: "nominal", childProbe: okChild
            )
        )
        XCTAssertNil(s1.vm_probe_failed)
        XCTAssertNil(s1.rusage_probe_failed)
        XCTAssertNil(s1.thread_probe_failed)
        XCTAssertNil(s1.active_cpu_pct)

        // Sample 2: rusage + thread + vm all fail at t=2.0s -> must flag failures, omit failed drafts, and preserve s1 baseline.
        let s2 = sampler.sample(
            checkpoint: "failed_probe",
            timestamp: "2026-12-24T00:00:02.000Z",
            readings: .init(
                nowWallNs: 2_000_000_000,
                vmOk: false, vmPhys: 0, compressed: 0, residentSize: 0,
                rusageOk: false, userTimeNs: 0, systemTimeNs: 0,
                pkgIdleWakeups: 0, interruptWakeups: 0,
                logicalWrites: 0, diskioWrites: 0,
                rusagePhysFootprint: 0, lifetimeMaxPhysFootprint: 0,
                threadCount: nil, thermalLevel: 0, thermalLabel: "nominal", childProbe: okChild
            )
        )
        XCTAssertEqual(s2.vm_probe_failed, true)
        XCTAssertEqual(s2.rusage_probe_failed, true)
        XCTAssertEqual(s2.thread_probe_failed, true)
        XCTAssertNil(s2.active_cpu_pct)
        XCTAssertNil(s2.idle_wakeups_per_s)
        XCTAssertNil(s2.disk_writes_delta_bytes)

        let s2Metrics = Set(s2.toPerfSampleDrafts(sessionId: "sess-probe").map(\.metricName))
        XCTAssertFalse(s2Metrics.contains(ObsPerfMetricName.physFootprintBytes))
        XCTAssertFalse(s2Metrics.contains(ObsPerfMetricName.peakFootprintBytes))
        XCTAssertFalse(s2Metrics.contains(ObsPerfMetricName.compressedBytes))
        XCTAssertFalse(s2Metrics.contains(ObsPerfMetricName.threadCount))
        XCTAssertFalse(s2Metrics.contains(ObsPerfMetricName.diskWritesBytes))
        XCTAssertFalse(s2Metrics.contains(ObsPerfMetricName.activeCpuPct))
        XCTAssertFalse(s2Metrics.contains(ObsPerfMetricName.idleWakeupsPerS))

        // Sample 3: recovery at t=3.0s (2.0s after s1) -> deltas must be computed against s1, NOT against s2's zeros!
        let s3 = sampler.sample(
            checkpoint: "recovered",
            timestamp: "2026-12-24T00:00:03.000Z",
            readings: .init(
                nowWallNs: 3_000_000_000,
                vmOk: true, vmPhys: 105_000_000, compressed: 10_000_000, residentSize: 125_000_000,
                rusageOk: true, userTimeNs: 700_000_000, systemTimeNs: 100_000_000,
                pkgIdleWakeups: 140, interruptWakeups: 20,
                logicalWrites: 6_000_000, diskioWrites: 5_000_000,
                rusagePhysFootprint: 105_000_000, lifetimeMaxPhysFootprint: 115_000_000,
                threadCount: 14, thermalLevel: 0, thermalLabel: "nominal", childProbe: okChild
            )
        )
        // deltaCpu = 200ms over 2000ms = 10.0% (if baseline had been zeroed, it would be 800ms / 1000ms = 80.0%)
        XCTAssertEqual(try XCTUnwrap(s3.active_cpu_pct), 10.0, accuracy: 0.01)
        // deltaWakeups = 40 over 2.0s = 20.0 /s
        XCTAssertEqual(try XCTUnwrap(s3.idle_wakeups_per_s), 20.0, accuracy: 0.01)
        // diskDelta = 6_000_000 - 5_000_000 = 1_000_000
        XCTAssertEqual(s3.disk_writes_delta_bytes, 1_000_000)
    }

    func testRuntimePerfSnapshotBackwardCompatibleCodableDecoding() throws {
        let legacyJSON = """
        {
            "timestamp": "2026-12-24T00:00:00.000Z",
            "checkpoint": "manual",
            "thermal_state_label": "nominal",
            "phys_footprint_bytes": 67108864,
            "compressed_bytes": 1048576,
            "resident_size_bytes": 80000000,
            "peak_footprint_bytes": 70000000,
            "logical_writes_bytes": 2048,
            "diskio_bytes_written": 1024,
            "pkg_idle_wakeups": 10,
            "interrupt_wakeups": 2,
            "thread_count": 8,
            "thermal_state": 0,
            "user_time_ms": 12.5,
            "system_time_ms": 3.5
        }
        """
        let decoded = try JSONDecoder().decode(RuntimePerfSnapshot.self, from: Data(legacyJSON.utf8))
        XCTAssertEqual(decoded.phys_footprint_bytes, 67_108_864)
        XCTAssertNil(decoded.vm_probe_failed)
        XCTAssertNil(decoded.rusage_probe_failed)
        XCTAssertNil(decoded.thread_probe_failed)
        XCTAssertNil(decoded.child_probe_status)
        XCTAssertNil(decoded.child_probe_failed_count)
    }

    func testChildProcessProbeGrowsPast256PidsAndHandlesESRCHAndErrors() {
        // 1. Dynamic growth beyond 256 PIDs (e.g. 300 children, estimate initially under-reports 200).
        let allPids: [pid_t] = (1001...1300).map { pid_t($0) }
        var callIndex = 0
        let grown = RuntimePerfSampler.sampleChildProcessFootprint(
            parentPid: 999,
            initialMinCapacity: 16,
            maxCapacity: 1024,
            listChildPids: { _, buf, cap in
                callIndex += 1
                if buf == nil { return 200 }
                let toCopy = min(allPids.count, cap)
                for i in 0..<toCopy { buf?[i] = allPids[i] }
                return Int32(toCopy)
            },
            readChildRusage: { _ in .success(1024) }
        )
        XCTAssertEqual(grown.status, .ok)
        XCTAssertEqual(grown.scannedCount, 300)
        XCTAssertEqual(grown.failedCount, 0)
        XCTAssertEqual(grown.footprintBytes, 300 * 1024)
        XCTAssertGreaterThanOrEqual(callIndex, 3)

        // 2. ESRCH is benign while other errors mark partial / failed.
        let benignESRCH = RuntimePerfSampler.sampleChildProcessFootprint(
            parentPid: 999,
            listChildPids: { _, buf, cap in
                if buf == nil { return 2 }
                let sample: [pid_t] = [101, 102]
                let n = min(sample.count, cap)
                for i in 0..<n { buf?[i] = sample[i] }
                return Int32(n)
            },
            readChildRusage: { pid in
                pid == 101 ? .success(4096) : .failure(RuntimePerfSampler.ChildRusageErrnoError(ESRCH))
            }
        )
        XCTAssertEqual(benignESRCH.status, .ok)
        XCTAssertEqual(benignESRCH.failedCount, 0)
        XCTAssertEqual(benignESRCH.footprintBytes, 4096)

        // 3. Partial failure when one child succeeds and one fails with EPERM.
        let partial = RuntimePerfSampler.sampleChildProcessFootprint(
            parentPid: 999,
            listChildPids: { _, buf, cap in
                if buf == nil { return 2 }
                let sample: [pid_t] = [201, 202]
                let n = min(sample.count, cap)
                for i in 0..<n { buf?[i] = sample[i] }
                return Int32(n)
            },
            readChildRusage: { pid in
                pid == 201 ? .success(8192) : .failure(RuntimePerfSampler.ChildRusageErrnoError(EPERM))
            }
        )
        XCTAssertEqual(partial.status, .partial)
        XCTAssertEqual(partial.failedCount, 1)
        XCTAssertEqual(partial.footprintBytes, 8192)

        // 4. Full failure when all children fail with EPERM.
        let failed = RuntimePerfSampler.sampleChildProcessFootprint(
            parentPid: 999,
            listChildPids: { _, buf, cap in
                if buf == nil { return 2 }
                let sample: [pid_t] = [301, 302]
                let n = min(sample.count, cap)
                for i in 0..<n { buf?[i] = sample[i] }
                return Int32(n)
            },
            readChildRusage: { _ in .failure(RuntimePerfSampler.ChildRusageErrnoError(EPERM)) }
        )
        XCTAssertEqual(failed.status, .failed)
        XCTAssertEqual(failed.failedCount, 2)
        XCTAssertNil(failed.footprintBytes)

        // 5. Full failure when proc_listchildpids fails (< 0).
        let listFailed = RuntimePerfSampler.sampleChildProcessFootprint(
            parentPid: 999,
            listChildPids: { _, _, _ in -1 },
            readChildRusage: { _ in .success(1024) }
        )
        XCTAssertEqual(listFailed.status, .failed)
        XCTAssertNil(listFailed.footprintBytes)
    }

    func testDiagnosticsSheetFormatsChildProbeStatesDistinctly() {
        func makeSnap(
            webkitBytes: UInt64?,
            status: RuntimeChildProbeStatus?,
            failedCount: Int?
        ) -> RuntimePerfSnapshot {
            RuntimePerfSnapshot(
                timestamp: "2026-12-24T00:00:00.000Z", checkpoint: "manual", thermal_state_label: "nominal",
                phys_footprint_bytes: 1024, compressed_bytes: 0, resident_size_bytes: 1024,
                peak_footprint_bytes: 1024, logical_writes_bytes: 0, diskio_bytes_written: 0,
                pkg_idle_wakeups: 0, interrupt_wakeups: 0, thread_count: 4, thermal_state: 0,
                user_time_ms: 1, system_time_ms: 1, active_cpu_pct: nil, idle_wakeups_per_s: nil,
                webkit_phys_footprint_bytes: webkitBytes,
                child_probe_status: status, child_probe_failed_count: failedCount
            )
        }

        XCTAssertEqual(
            DiagnosticsRuntimeFormatter.formatWebKitChildFootprint(makeSnap(webkitBytes: nil, status: nil, failedCount: nil)),
            "0 B（未加载 Web）"
        )
        XCTAssertEqual(
            DiagnosticsRuntimeFormatter.formatWebKitChildFootprint(makeSnap(webkitBytes: 2_097_152, status: nil, failedCount: nil)),
            "2.00 MB"
        )
        XCTAssertEqual(
            DiagnosticsRuntimeFormatter.formatWebKitChildFootprint(makeSnap(webkitBytes: 2_097_152, status: .partial, failedCount: 2)),
            "2.00 MB（部分采样，2 项失败）"
        )
        XCTAssertEqual(
            DiagnosticsRuntimeFormatter.formatWebKitChildFootprint(makeSnap(webkitBytes: nil, status: .failed, failedCount: 3)),
            "采样失败（3 项探测错误）"
        )
        XCTAssertEqual(
            DiagnosticsRuntimeFormatter.formatWebKitChildFootprint(makeSnap(webkitBytes: nil, status: .failed, failedCount: nil)),
            "采样失败（子进程探测错误）"
        )
    }
}
