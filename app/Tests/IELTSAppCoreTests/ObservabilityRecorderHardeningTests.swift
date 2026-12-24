import Foundation
import SQLite3
import XCTest
import IELTSData

final class ObservabilityRecorderHardeningTests: XCTestCase {
    private var tempDir: URL!

    override func setUpWithError() throws {
        try super.setUpWithError()
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("ielts-obs-hardening-tests-\(UUID().uuidString)", isDirectory: true)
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

    private func executeRawSQL(at dbPath: String, sql: String) throws {
        var handle: OpaquePointer?
        let openRC = sqlite3_open_v2(dbPath, &handle, SQLITE_OPEN_READWRITE, nil)
        guard openRC == SQLITE_OK, let db = handle else {
            let msg = handle.map { String(cString: sqlite3_errmsg($0)) } ?? "open failed"
            if let handle { sqlite3_close_v2(handle) }
            XCTFail("Failed to open SQLite db at \(dbPath): \(msg)")
            return
        }
        defer { sqlite3_close_v2(db) }
        var errMsg: UnsafeMutablePointer<CChar>?
        let execRC = sqlite3_exec(db, sql, nil, nil, &errMsg)
        if execRC != SQLITE_OK {
            let desc = errMsg.map { String(cString: $0) } ?? "rc=\(execRC)"
            sqlite3_free(errMsg)
            XCTFail("SQLite exec failed (\(sql)): \(desc)")
        }
    }

    private func queryInt64(at dbPath: String, sql: String) throws -> Int64 {
        var handle: OpaquePointer?
        let openRC = sqlite3_open_v2(dbPath, &handle, SQLITE_OPEN_READONLY, nil)
        guard openRC == SQLITE_OK, let db = handle else {
            if let handle { sqlite3_close_v2(handle) }
            XCTFail("Failed to open SQLite db read-only at \(dbPath)")
            return 0
        }
        defer { sqlite3_close_v2(db) }
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK, let stmt else {
            XCTFail("Failed to prepare SQL: \(sql)")
            return 0
        }
        defer { sqlite3_finalize(stmt) }
        guard sqlite3_step(stmt) == SQLITE_ROW else { return 0 }
        return sqlite3_column_int64(stmt, 0)
    }

    private func queryDoubleSum(at dbPath: String, sql: String) throws -> Double {
        var handle: OpaquePointer?
        let openRC = sqlite3_open_v2(dbPath, &handle, SQLITE_OPEN_READONLY, nil)
        guard openRC == SQLITE_OK, let db = handle else {
            if let handle { sqlite3_close_v2(handle) }
            XCTFail("Failed to open SQLite db read-only at \(dbPath)")
            return 0
        }
        defer { sqlite3_close_v2(db) }
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK, let stmt else {
            XCTFail("Failed to prepare SQL: \(sql)")
            return 0
        }
        defer { sqlite3_finalize(stmt) }
        guard sqlite3_step(stmt) == SQLITE_ROW else { return 0 }
        return sqlite3_column_double(stmt, 0)
    }

    private final class AtomicCounter: @unchecked Sendable {
        private let lock = NSLock()
        private var value: Int = 0

        func next() -> Int {
            lock.lock()
            defer { lock.unlock() }
            value += 1
            return value
        }

        func current() -> Int {
            lock.lock()
            defer { lock.unlock() }
            return value
        }
    }

    func testCommitConfirmedSelfHealthWatermarksAndStabilitySurvivalUnderOverflow() async throws {
        let dbURL = tempDir.appendingPathComponent("obs_watermark_overflow.db")
        let db = try DatabaseManager(path: dbURL.path)
        let callCounter = AtomicCounter()

        let recorder = ObservabilityRecorder(
            database: db,
            sessionId: "sess-watermark",
            flushBatchSize: 100,
            flushIntervalSeconds: 60.0,
            maxBufferedItems: 10,
            maxConsecutiveFlushFailures: 5,
            baseBackoffSeconds: 0.05,
            maxBackoffSeconds: 0.1,
            batchWriter: { batch in
                let call = callCounter.next()
                if call == 1 {
                    throw DatabaseError.executionFailed(
                        sql: "INSERT",
                        message: "transient disk I/O error",
                        extendedCode: SQLITE_IOERR
                    )
                }
                return try db.insertObservabilityBatchDetailed(batch)
            }
        )

        // Enqueue 15 UI events into a 10-item buffer -> 5 overflow drops, 5 backpressure events.
        for i in 0..<15 {
            recorder.recordUIEvent(type: .questionClick, entityType: "q", entityId: "q-\(i)")
        }

        // First flush fails: watermarks MUST NOT advance and stability samples MUST remain protected.
        let firstWritten = await recorder.flushNow()
        XCTAssertEqual(firstWritten, 0)
        let statsAfterFailure = await recorder.stats()
        XCTAssertEqual(statsAfterFailure.failed_flush_count, 1)
        XCTAssertGreaterThanOrEqual(statsAfterFailure.dropped_overflow_count, 5)

        // Flood with 25 regular fluidity samples to trigger heavy overflow eviction.
        // Stability self-health samples must survive while regular samples are trimmed first.
        for i in 0..<25 {
            recorder.recordPerfSample(
                kind: .fluidity,
                metricName: ObsPerfMetricName.viewRenderMs,
                value: Double(20 + i),
                unit: "ms"
            )
        }

        // Second flush succeeds -> commits self-health deltas.
        // If staging the new obs_failed_flush sample into a full 10-item buffer evicted 1 extra regular item,
        // a follow-up flush commits that residual delta and converges exact totals.
        let secondWritten = await recorder.flushNow()
        XCTAssertGreaterThan(secondWritten, 0)
        recorder.recordUIEvent(type: .windowFocus, entityType: "window", entityId: "main-converge")
        _ = await recorder.flushNow()

        let statsAfterRecovery = await recorder.stats()
        XCTAssertEqual(statsAfterRecovery.buffered_count, 0)

        let persistedOverflow = try queryDoubleSum(
            at: dbURL.path,
            sql: "SELECT COALESCE(SUM(value), 0) FROM obs_perf_samples WHERE session_id = 'sess-watermark' AND sample_kind = 'stability' AND metric_name = 'obs_dropped_overflow';"
        )
        let persistedFailed = try queryDoubleSum(
            at: dbURL.path,
            sql: "SELECT COALESCE(SUM(value), 0) FROM obs_perf_samples WHERE session_id = 'sess-watermark' AND sample_kind = 'stability' AND metric_name = 'obs_failed_flush';"
        )
        let persistedBackpressure = try queryDoubleSum(
            at: dbURL.path,
            sql: "SELECT COALESCE(SUM(value), 0) FROM obs_perf_samples WHERE session_id = 'sess-watermark' AND sample_kind = 'stability' AND metric_name = 'obs_backpressure_count';"
        )
        XCTAssertEqual(Int(persistedOverflow.rounded()), statsAfterRecovery.dropped_overflow_count)
        XCTAssertEqual(Int(persistedFailed.rounded()), 1)
        XCTAssertEqual(Int(persistedBackpressure.rounded()), statsAfterRecovery.backpressure_events_count)

        // A subsequent flush with a single normal event must NOT double-report already-committed self-health deltas.
        recorder.recordUIEvent(type: .windowFocus, entityType: "window", entityId: "main-steady")
        _ = await recorder.flushNow()
        let persistedOverflowAfterSteady = try queryDoubleSum(
            at: dbURL.path,
            sql: "SELECT COALESCE(SUM(value), 0) FROM obs_perf_samples WHERE session_id = 'sess-watermark' AND sample_kind = 'stability' AND metric_name = 'obs_dropped_overflow';"
        )
        let persistedFailedAfterSteady = try queryDoubleSum(
            at: dbURL.path,
            sql: "SELECT COALESCE(SUM(value), 0) FROM obs_perf_samples WHERE session_id = 'sess-watermark' AND sample_kind = 'stability' AND metric_name = 'obs_failed_flush';"
        )
        XCTAssertEqual(Int(persistedOverflowAfterSteady.rounded()), statsAfterRecovery.dropped_overflow_count)
        XCTAssertEqual(Int(persistedFailedAfterSteady.rounded()), 1)

        // Verify obs-slo recorder_self_health reports .critical instead of .healthy.
        let slo = try db.fetchSLOReport(sinceTS: nil, untilTS: nil, sessionID: "sess-watermark")
        let selfHealthCheck = try XCTUnwrap(slo.checks.first { $0.id == "recorder_self_health" })
        XCTAssertEqual(selfHealthCheck.status, .critical)
        XCTAssertGreaterThan(slo.dropped_overflow_total, 0)
        XCTAssertEqual(slo.failed_flush_total, 1)
    }

    func testConstraintViolationQuarantinesBadRowAndCommitsAllValidSiblingsAcrossSixTables() async throws {
        let dbURL = tempDir.appendingPathComponent("obs_quarantine.db")
        let db = try DatabaseManager(path: dbURL.path)

        // Install a UNIQUE index on obs_ui_events.entity_id and a trigger raising ABORT on a sentinel perf metric
        // to exercise both UNIQUE and NOT NULL / constraint failures on real SQLite tables.
        try executeRawSQL(
            at: dbURL.path,
            sql: """
            CREATE UNIQUE INDEX idx_test_unique_ui_entity ON obs_ui_events(entity_id) WHERE entity_id IS NOT NULL;
            CREATE TRIGGER trg_test_reject_bad_perf BEFORE INSERT ON obs_perf_samples
            WHEN NEW.metric_name = 'bad_constraint_sentinel'
            BEGIN
                SELECT RAISE(ABORT, 'NOT NULL constraint failed: obs_perf_samples.metric_name (token=secret_row_99)');
            END;
            """
        )

        let recorder = ObservabilityRecorder(
            database: db,
            sessionId: "sess-quarantine",
            flushBatchSize: 100,
            flushIntervalSeconds: 60.0
        )

        // Seed valid rows across all 6 tables PLUS 1 UNIQUE violation in obs_ui_events and 1 constraint violation in obs_perf_samples.
        recorder.recordUIEvent(type: .uiClick, entityType: "btn", entityId: "unique-ok-1", surface: "dashboard", controlId: "c1")
        recorder.recordUIEvent(type: .uiClick, entityType: "btn", entityId: "unique-ok-1", surface: "dashboard", controlId: "c1-dup")
        recorder.recordUIEvent(type: .uiClick, entityType: "btn", entityId: "unique-ok-2", surface: "dashboard", controlId: "c2")
        recorder.recordInputEvent(surface: "clips", fieldName: "note", contentText: "valid note content")
        _ = recorder.recordAudioSpan(ObsAudioPlaySpanDraft(
            logId: 1, partIndex: 1, startSec: 0.0, endSec: 5.0, trigger: "play_button"
        ))
        recorder.recordAudioEvent(action: .play, playSessionId: "ps-1", skill: "listening")
        recorder.recordCaptureRun(ObsCaptureRunDraft(
            runId: "run-q-1", sourceUrl: "https://ielts.koolearn.com/r/1", pageKind: "reading", outcome: .saved
        ))
        recorder.recordPerfSample(kind: .fluidity, metricName: ObsPerfMetricName.navSwitchMs, value: 12.0, unit: "ms")
        recorder.recordPerfSample(kind: .fluidity, metricName: "bad_constraint_sentinel", value: 1.0, unit: "ms")
        recorder.recordPerfSample(kind: .fluidity, metricName: ObsPerfMetricName.viewRenderMs, value: 8.5, unit: "ms")

        let written = await recorder.flushNow()
        XCTAssertEqual(written, 8, "All 8 valid sibling rows across all 6 tables must commit")

        let stats = await recorder.stats()
        XCTAssertEqual(stats.dead_letter_dropped_count, 2, "Both constraint-violating rows must be quarantined")
        XCTAssertEqual(stats.failed_flush_count, 0, "Quarantined batch must not be treated as a transient flush failure")
        XCTAssertEqual(stats.buffered_count, 0, "Quarantined rows must not be requeued")

        XCTAssertEqual(try queryInt64(at: dbURL.path, sql: "SELECT COUNT(*) FROM obs_ui_events WHERE session_id = 'sess-quarantine';"), 2)
        XCTAssertEqual(try queryInt64(at: dbURL.path, sql: "SELECT COUNT(*) FROM obs_input_events WHERE session_id = 'sess-quarantine';"), 1)
        XCTAssertEqual(try queryInt64(at: dbURL.path, sql: "SELECT COUNT(*) FROM obs_audio_play_spans WHERE session_id = 'sess-quarantine';"), 1)
        XCTAssertEqual(try queryInt64(at: dbURL.path, sql: "SELECT COUNT(*) FROM obs_audio_events WHERE session_id = 'sess-quarantine';"), 1)
        XCTAssertEqual(try queryInt64(at: dbURL.path, sql: "SELECT COUNT(*) FROM obs_capture_runs WHERE session_id = 'sess-quarantine';"), 1)
        XCTAssertEqual(try queryInt64(at: dbURL.path, sql: "SELECT COUNT(*) FROM obs_perf_samples WHERE session_id = 'sess-quarantine';"), 2)

        let errors = recorder.recentErrorEvents(limit: 10)
        let quarantineErr = try XCTUnwrap(errors.first { $0.code == "row_quarantined" })
        XCTAssertFalse(quarantineErr.message.contains("secret_row_99"), "Quarantine diagnostics must be sanitized")

        // Verify direct detailed insert sanitizes trigger error messages containing secrets.
        let directQuarantine = try db.insertObservabilityBatchDetailed(ObsBatch(
            perfSamples: [
                ObsPerfSampleDraft(
                    sessionId: "sess-quarantine", ts: ObsTimestamp.nowISO8601(),
                    sampleKind: .fluidity, metricName: "bad_constraint_sentinel", value: 1.0, unit: "ms"
                ),
            ]
        ))
        XCTAssertEqual(directQuarantine.writtenCount, 0)
        XCTAssertEqual(directQuarantine.quarantinedCount, 1)
        XCTAssertTrue(directQuarantine.usedFallback)
        XCTAssertFalse(directQuarantine.quarantinedRows[0].reason.contains("secret_row_99"))

        // Verify healthy batches still use the fast single-transaction path (usedFallback == false).
        let healthyResult = try db.insertObservabilityBatchDetailed(ObsBatch(
            uiEvents: [ObsUIEventDraft(sessionId: "sess-quarantine", ts: ObsTimestamp.nowISO8601(), rawEventType: "ui_click", entityId: "unique-ok-3")]
        ))
        XCTAssertEqual(healthyResult.writtenCount, 1)
        XCTAssertEqual(healthyResult.quarantinedCount, 0)
        XCTAssertFalse(healthyResult.usedFallback)
    }

    func testTransientFlushFailuresStopAtRetryLimitAndAllowSubsequentBatchesToFlush() async throws {
        let dbURL = tempDir.appendingPathComponent("obs_retry_limit.db")
        let db = try DatabaseManager(path: dbURL.path)
        let callCounter = AtomicCounter()

        let recorder = ObservabilityRecorder(
            database: db,
            sessionId: "sess-retry-cap",
            flushBatchSize: 100,
            flushIntervalSeconds: 60.0,
            maxBufferedItems: 100,
            maxConsecutiveFlushFailures: 3,
            baseBackoffSeconds: 0.05,
            maxBackoffSeconds: 0.1,
            batchWriter: { batch in
                let call = callCounter.next()
                if call <= 3 {
                    throw DatabaseError.executionFailed(
                        sql: "INSERT",
                        message: "simulated transient SQLITE_BUSY",
                        extendedCode: SQLITE_BUSY
                    )
                }
                return try db.insertObservabilityBatchDetailed(batch)
            }
        )

        for i in 0..<3 {
            recorder.recordUIEvent(type: .tabSwitch, entityType: "tab", entityId: "stalled-\(i)")
        }

        // Attempts 1 & 2 requeue the batch; attempt 3 hits maxConsecutiveFlushFailures and dead-letters it.
        XCTAssertEqual(await recorder.flushNow(), 0)
        XCTAssertEqual(await recorder.stats().buffered_count, 3)
        XCTAssertEqual(await recorder.flushNow(), 0)
        XCTAssertEqual(await recorder.stats().buffered_count, 4) // 3 UI events + 1 obs_failed_flush stability sample
        XCTAssertEqual(await recorder.flushNow(), 0)

        let statsAfterDeadLetter = await recorder.stats()
        XCTAssertEqual(statsAfterDeadLetter.failed_flush_count, 3)
        XCTAssertEqual(statsAfterDeadLetter.dead_letter_dropped_count, 3)
        XCTAssertEqual(statsAfterDeadLetter.buffered_count, 0, "Stalled batch must be dropped after retry limit")

        // New batch must flush cleanly now that SQLite has recovered and backoff was reset.
        recorder.recordUIEvent(type: .tabSwitch, entityType: "tab", entityId: "recovered-1")
        recorder.recordUIEvent(type: .tabSwitch, entityType: "tab", entityId: "recovered-2")
        let recoveredWritten = await recorder.flushNow()
        XCTAssertGreaterThanOrEqual(recoveredWritten, 4) // 2 UI events + obs_failed_flush + obs_dead_letter_dropped

        XCTAssertEqual(
            try queryInt64(at: dbURL.path, sql: "SELECT COUNT(*) FROM obs_ui_events WHERE session_id = 'sess-retry-cap';"),
            2
        )
        let persistedFailed = try queryDoubleSum(
            at: dbURL.path,
            sql: "SELECT COALESCE(SUM(value), 0) FROM obs_perf_samples WHERE session_id = 'sess-retry-cap' AND sample_kind = 'stability' AND metric_name = 'obs_failed_flush';"
        )
        let persistedDeadLetter = try queryDoubleSum(
            at: dbURL.path,
            sql: "SELECT COALESCE(SUM(value), 0) FROM obs_perf_samples WHERE session_id = 'sess-retry-cap' AND sample_kind = 'stability' AND metric_name = 'obs_dead_letter_dropped';"
        )
        XCTAssertEqual(Int(persistedFailed.rounded()), 3)
        XCTAssertEqual(Int(persistedDeadLetter.rounded()), 3)

        let slo = try db.fetchSLOReport(sinceTS: nil, untilTS: nil, sessionID: "sess-retry-cap")
        let selfHealthCheck = try XCTUnwrap(slo.checks.first { $0.id == "recorder_self_health" })
        XCTAssertEqual(selfHealthCheck.status, .critical)
        XCTAssertEqual(slo.failed_flush_total, 3)
    }

    func testTerminationFlushEmitsSelfHealthCoordinatesWithInFlightAndTracksWriteErrors() async throws {
        // Part A: Coordinate with an active in-flight performFlush() without duplicating or losing rows,
        // and emit pending self-health counters synchronously without actor hops.
        let dbURL = tempDir.appendingPathComponent("obs_term_coord.db")
        let db = try DatabaseManager(path: dbURL.path)
        let enteredInFlight = DispatchSemaphore(value: 0)
        let releaseInFlight = DispatchSemaphore(value: 0)
        let callCounter = AtomicCounter()

        let recorder = ObservabilityRecorder(
            database: db,
            sessionId: "sess-term-coord",
            flushBatchSize: 100,
            flushIntervalSeconds: 60.0,
            maxBufferedItems: 8,
            maxConsecutiveFlushFailures: 5,
            baseBackoffSeconds: 0.05,
            maxBackoffSeconds: 0.1,
            terminationInFlightWaitSeconds: 1.0,
            batchWriter: { batch in
                let call = callCounter.next()
                if call == 1 {
                    enteredInFlight.signal()
                    _ = releaseInFlight.wait(timeout: .now() + 2.0)
                }
                return try db.insertObservabilityBatchDetailed(batch)
            }
        )

        recorder.recordUIEvent(type: .uiClick, entityType: "btn", entityId: "inflight-1")
        recorder.recordUIEvent(type: .uiClick, entityType: "btn", entityId: "inflight-2")

        let asyncFlushTask = Task { await recorder.flushNow() }
        XCTAssertEqual(enteredInFlight.wait(timeout: .now() + 2.0), .success)

        // While the async flush is in-flight, enqueue 10 more events into an 8-item buffer -> 2 overflow drops.
        // Staging 2 stability self-health samples into the full 8-item buffer preserves both stability samples
        // and trims 2 regular UI events, leaving 6 staged UI events + 2 stability samples = 8 items.
        for i in 0..<10 {
            recorder.recordUIEvent(type: .uiClick, entityType: "btn", entityId: "staged-\(i)")
        }

        // Release the in-flight write shortly after termination begins waiting.
        DispatchQueue.global(qos: .userInitiated).asyncAfter(deadline: .now() + .milliseconds(40)) {
            releaseInFlight.signal()
        }

        let termWritten = recorder.flushSynchronouslyForTermination(includeSQLiteCacheHitRates: false)
        let asyncWritten = await asyncFlushTask.value
        XCTAssertEqual(asyncWritten, 2)
        XCTAssertEqual(termWritten, 8)

        // Verify exact row count (2 in-flight + 6 surviving staged = 8, zero duplicates, zero lost rows).
        let uiCount = try queryInt64(
            at: dbURL.path,
            sql: "SELECT COUNT(*) FROM obs_ui_events WHERE session_id = 'sess-term-coord';"
        )
        XCTAssertEqual(uiCount, 8)
        let distinctUICount = try queryInt64(
            at: dbURL.path,
            sql: "SELECT COUNT(DISTINCT entity_id) FROM obs_ui_events WHERE session_id = 'sess-term-coord';"
        )
        XCTAssertEqual(distinctUICount, 8)

        // Verify pending self-health counters were emitted synchronously during termination.
        let persistedOverflow = try queryDoubleSum(
            at: dbURL.path,
            sql: "SELECT COALESCE(SUM(value), 0) FROM obs_perf_samples WHERE session_id = 'sess-term-coord' AND sample_kind = 'stability' AND metric_name = 'obs_dropped_overflow';"
        )
        XCTAssertGreaterThanOrEqual(Int(persistedOverflow.rounded()), 2)

        // Part B: Termination write error must increment failed_flush_count, sanitize logs, and not requeue in memory.
        let errDBURL = tempDir.appendingPathComponent("obs_term_err.db")
        let errDB = try DatabaseManager(path: errDBURL.path)
        let failingRecorder = ObservabilityRecorder(
            database: errDB,
            sessionId: "sess-term-err",
            flushBatchSize: 100,
            flushIntervalSeconds: 60.0,
            batchWriter: { _ in
                throw DatabaseError.executionFailed(
                    sql: "INSERT",
                    message: "database is readonly (token=secret_exit_token_42)",
                    extendedCode: SQLITE_READONLY
                )
            }
        )
        failingRecorder.recordUIEvent(type: .uiClick, entityType: "btn", entityId: "exit-fail-1")
        let failedTermWritten = failingRecorder.flushSynchronouslyForTermination(includeSQLiteCacheHitRates: false)
        XCTAssertEqual(failedTermWritten, 0)

        let errStats = await failingRecorder.stats()
        XCTAssertEqual(errStats.failed_flush_count, 1)
        XCTAssertEqual(errStats.buffered_count, 0)
        let termErr = try XCTUnwrap(failingRecorder.recentErrorEvents(limit: 5).first { $0.code == "termination_flush_failed" })
        XCTAssertFalse(termErr.message.contains("secret_exit_token_42"))
    }
}
