import Foundation
import SQLite3
import XCTest
import IELTSData

final class TracePropagationAndSchemaV15Tests: XCTestCase {
    private var tempDir: URL!

    override func setUpWithError() throws {
        try super.setUpWithError()
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("ielts-trace-v15-tests-\(UUID().uuidString)", isDirectory: true)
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
            let detail = errMsg.map { String(cString: $0) } ?? "rc=\(execRC)"
            sqlite3_free(errMsg)
            XCTFail("SQLite exec failed: \(detail)")
        }
    }

    func testTaskLocalInheritanceAcrossStructuredTasksAndDetachedRebinding() async throws {
        XCTAssertNil(ObsTraceScope.current)
        let root = ObsTraceContext.root()

        let results = await ObsTraceScope.withTrace(root) { () async -> (String?, String?, String?, String?) in
            let syncTrace = ObsTraceScope.current?.traceId
            let childTaskTrace = await Task {
                ObsTraceScope.current?.traceId
            }.value
            let detachedUnboundTrace = await Task.detached {
                ObsTraceScope.current?.traceId
            }.value
            let inherited = ObsTraceScope.current
            let detachedReboundTrace = await Task.detached {
                ObsTraceScope.withTrace(inherited) {
                    ObsTraceScope.current?.traceId
                }
            }.value
            return (syncTrace, childTaskTrace, detachedUnboundTrace, detachedReboundTrace)
        }

        XCTAssertEqual(results.0, root.traceId)
        XCTAssertEqual(results.1, root.traceId)
        XCTAssertNil(results.2, "Task.detached must not implicitly inherit @TaskLocal")
        XCTAssertEqual(results.3, root.traceId, "Explicit ObsTraceScope.withTrace must restore trace across Task.detached")
        XCTAssertNil(ObsTraceScope.current, "Trace scope must clear after leaving withTrace")
    }

    func testImplicitTracePropagationAcrossAllFiveTablesAndPerformAsync() async throws {
        let dbURL = tempDir.appendingPathComponent("trace_five_tables.db")
        let db = try DatabaseManager(path: dbURL.path)
        let recorder = ObservabilityRecorder(
            database: db, sessionId: "sess-trace-5", flushBatchSize: 100, flushIntervalSeconds: 60.0, maxBufferedItems: 1000
        )
        db.attachObservabilityRecorder(recorder)

        let root = ObsTraceContext.root()
        let explicitOther = ObsTraceContext.root()

        let asyncDbTrace = try await ObsTraceScope.withTrace(root) { () async throws -> String? in
            // 1. UI event (implicit @TaskLocal)
            recorder.recordClick(
                controlId: "btn.clip_save",
                surface: "clips.detail",
                entityType: "study_clip",
                entityId: "42",
                ts: "2026-12-20T12:00:00.100Z"
            )
            // 2. Perf sample (implicit @TaskLocal)
            recorder.recordPerfSample(
                kind: .db,
                metricName: ObsPerfMetricName.dbQueryMs,
                value: 25.0,
                unit: "ms",
                ts: "2026-12-20T12:00:00.200Z"
            )
            // 3. Capture run (implicit @TaskLocal)
            recorder.recordCaptureRun(ObsCaptureRunDraft(
                runId: "run-trace-5",
                sessionId: "sess-trace-5",
                ts: "2026-12-20T12:00:00.300Z",
                sourceUrl: "https://example.test/ielts/reading/1",
                pageKind: "reading",
                outcome: ObsCaptureOutcome.saved.rawValue
            ))
            // 4. Input event (implicit @TaskLocal)
            recorder.recordInputEvent(
                surface: "clips.detail",
                fieldName: "clip_note",
                action: "save",
                contentText: "test note",
                entityType: "study_clip",
                entityId: "42",
                ts: "2026-12-20T12:00:00.400Z"
            )
            // 5. Audio event (implicit @TaskLocal)
            recorder.recordAudioEvent(
                action: .play,
                playSessionId: "ps-trace-5",
                skill: "speaking",
                barSurface: "turn_bar",
                entityType: "speaking_session",
                entityId: 9,
                ts: "2026-12-20T12:00:00.500Z"
            )
            // 6. Explicit trace parameter must override ObsTraceScope.current
            recorder.recordClick(
                controlId: "btn.explicit_override",
                surface: "settings",
                trace: explicitOther,
                ts: "2026-12-20T12:00:00.600Z"
            )
            // 7. DatabaseManager.performAsync must preserve ObsTraceScope.current
            return try await db.performAsync { _ in
                ObsTraceScope.current?.traceId
            }
        }

        XCTAssertEqual(asyncDbTrace, root.traceId)
        _ = await recorder.flushNow()

        let timeline = try db.fetchTraceTimeline(traceId: root.traceId)
        XCTAssertEqual(timeline.trace_id, root.traceId)
        XCTAssertEqual(timeline.entry_count, 5)
        XCTAssertEqual(
            timeline.entries.map(\.source),
            ["ui_event", "perf_sample", "capture_run", "input_event", "audio_event"],
            "Expected all 5 observability tables merged in UTC timestamp order"
        )
        XCTAssertEqual(timeline.started_at, "2026-12-20T12:00:00.100Z")
        XCTAssertEqual(timeline.ended_at, "2026-12-20T12:00:00.500Z")

        let runs = try db.fetchObservabilityRuns(sessionID: "sess-trace-5")
        XCTAssertEqual(runs.count, 1)
        XCTAssertEqual(runs[0].trace_id, root.traceId)
        XCTAssertTrue(runs[0].meta_json?.contains(root.traceId) == true, "Backward-compatible meta_json trace_id must be preserved")

        let inputs = try db.fetchObservabilityInputEvents(sessionID: "sess-trace-5")
        XCTAssertEqual(inputs.count, 1)
        XCTAssertEqual(inputs[0].trace_id, root.traceId)

        let audios = try db.fetchObservabilityAudioEvents(sessionID: "sess-trace-5")
        XCTAssertEqual(audios.count, 1)
        XCTAssertEqual(audios[0].trace_id, root.traceId)

        let explicitTimeline = try db.fetchTraceTimeline(traceId: explicitOther.traceId)
        XCTAssertEqual(explicitTimeline.entry_count, 1)
        XCTAssertEqual(explicitTimeline.entries.first?.source, "ui_event")
    }

    func testSchemaV14ToV15MigrationBackfillsTraceIdsIdempotently() throws {
        let dbURL = tempDir.appendingPathComponent("v14_to_v15.db")
        _ = try DatabaseManager(path: dbURL.path)

        // Downgrade to Schema v14 shape (drop v15 partial indexes and trace_id columns on the 4 new tables).
        let downgradeSQL = """
            DROP INDEX IF EXISTS idx_obs_perf_samples_trace_id;
            DROP INDEX IF EXISTS idx_obs_capture_runs_trace_id;
            DROP INDEX IF EXISTS idx_obs_input_events_trace_id;
            DROP INDEX IF EXISTS idx_obs_audio_events_trace_id;
            ALTER TABLE obs_perf_samples DROP COLUMN trace_id;
            ALTER TABLE obs_capture_runs DROP COLUMN trace_id;
            ALTER TABLE obs_input_events DROP COLUMN trace_id;
            ALTER TABLE obs_audio_events DROP COLUMN trace_id;
            UPDATE settings SET value = '14.0' WHERE key = 'schema_version';
            PRAGMA user_version = 1400;
            INSERT INTO obs_ui_events (session_id, ts, event_type, meta_json, trace_id)
            VALUES ('s14', '2026-12-20T09:00:00.100Z', 'ui_click', '{"trace_id":"tr-legacy-14"}', 'tr-legacy-14');
            INSERT INTO obs_perf_samples (session_id, ts, sample_kind, metric_name, value, unit, meta_json)
            VALUES ('s14', '2026-12-20T09:00:00.200Z', 'db', 'db_query_ms', 19.5, 'ms', '{"trace_id":"tr-legacy-14"}');
            INSERT INTO obs_capture_runs (run_id, session_id, ts, source_url, page_kind, outcome, meta_json)
            VALUES ('run-legacy-14', 's14', '2026-12-20T09:00:00.300Z', 'https://example.test/r', 'reading', 'saved', '{"trace_id":"tr-legacy-14"}');
            INSERT INTO obs_input_events (session_id, ts, surface, field_name, action, content_text, meta_json)
            VALUES ('s14', '2026-12-20T09:00:00.400Z', 'clips.detail', 'clip_note', 'save', 'legacy', '{"trace_id":"tr-legacy-14"}');
            INSERT INTO obs_audio_events (session_id, ts, action, meta_json)
            VALUES ('s14', '2026-12-20T09:00:00.500Z', 'play', '{"trace_id":"tr-legacy-14"}');
            """
        try executeRawSQL(at: dbURL.path, sql: downgradeSQL)

        // First reopen triggers v14 -> v15 migration + pre-v1500 backup + backfill.
        let migrated = try DatabaseManager(path: dbURL.path)
        let health = try migrated.fetchDatabaseHealth()
        XCTAssertEqual(health.user_version, 1500)
        XCTAssertEqual(health.schema_version, "15.0")

        let backupsDir = tempDir.appendingPathComponent("backups", isDirectory: true)
        let preV15Backups = try FileManager.default
            .contentsOfDirectory(at: backupsDir, includingPropertiesForKeys: nil)
            .filter { $0.lastPathComponent.hasPrefix("pre-v1500-") && $0.pathExtension == "db" }
        XCTAssertEqual(preV15Backups.count, 1)

        let timeline = try migrated.fetchTraceTimeline(traceId: "tr-legacy-14")
        XCTAssertEqual(timeline.entry_count, 5)
        XCTAssertEqual(
            timeline.entries.map(\.source),
            ["ui_event", "perf_sample", "capture_run", "input_event", "audio_event"]
        )

        // Reopening a second time must be idempotent and create no extra pre-v1500 backups.
        _ = try DatabaseManager(path: dbURL.path)
        let backupsAfter = try FileManager.default
            .contentsOfDirectory(at: backupsDir, includingPropertiesForKeys: nil)
            .filter { $0.lastPathComponent.hasPrefix("pre-v1500-") && $0.pathExtension == "db" }
        XCTAssertEqual(backupsAfter.count, 1)
    }
}
