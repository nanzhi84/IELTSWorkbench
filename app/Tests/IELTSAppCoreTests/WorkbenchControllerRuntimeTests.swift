import CryptoKit
import Foundation
import SQLite3
import XCTest
import IELTSAppCore
import IELTSData
import IELTSViews
import IELTSWeb

final class WorkbenchControllerRuntimeTests: XCTestCase {
    private var tempDir: URL!

    override func setUpWithError() throws {
        try super.setUpWithError()
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("ielts-workbench-ctrl-tests-\(UUID().uuidString)", isDirectory: true)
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

    private func makeCleanEnvironment(dbPath: String, extra: [String: String] = [:]) -> [String: String] {
        var env: [String: String] = ["IELTS_DB_PATH": dbPath]
        for (k, v) in extra { env[k] = v }
        return env
    }

    private func executeRawSQL(at dbPath: String, sql: String) throws {
        var handle: OpaquePointer?
        let openRC = sqlite3_open_v2(dbPath, &handle, SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE, nil)
        guard openRC == SQLITE_OK, let db = handle else {
            let msg = handle.map { String(cString: sqlite3_errmsg($0)) } ?? "open failed"
            if let handle { sqlite3_close_v2(handle) }
            XCTFail("Failed to open raw SQLite db at \(dbPath): \(msg)")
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

    private func queryRows(at dbPath: String, sql: String) throws -> [[String?]] {
        var handle: OpaquePointer?
        let openRC = sqlite3_open_v2(dbPath, &handle, SQLITE_OPEN_READONLY, nil)
        guard openRC == SQLITE_OK, let db = handle else {
            if let handle { sqlite3_close_v2(handle) }
            XCTFail("Failed to open readonly SQLite db at \(dbPath)")
            return []
        }
        defer { sqlite3_close_v2(db) }
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK, let prepared = stmt else {
            let msg = String(cString: sqlite3_errmsg(db))
            XCTFail("Failed to prepare query \(sql): \(msg)")
            return []
        }
        defer { sqlite3_finalize(prepared) }
        let colCount = sqlite3_column_count(prepared)
        var rows: [[String?]] = []
        while sqlite3_step(prepared) == SQLITE_ROW {
            var row: [String?] = []
            row.reserveCapacity(Int(colCount))
            for col in 0..<colCount {
                if sqlite3_column_type(prepared, col) == SQLITE_NULL {
                    row.append(nil)
                } else if let cStr = sqlite3_column_text(prepared, col) {
                    row.append(String(cString: cStr))
                } else {
                    row.append(nil)
                }
            }
            rows.append(row)
        }
        return rows
    }

    @MainActor
    private func waitUntil(
        timeout: TimeInterval = 5.0,
        pollInterval: Duration = .milliseconds(15),
        _ predicate: @MainActor () -> Bool
    ) async -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if predicate() { return true }
            try? await Task.sleep(for: pollInterval, clock: .suspending)
        }
        return predicate()
    }

    @MainActor
    func testDatabaseInitRejectsFutureSchemaWithoutMutationAndRecoversOnRetry() async throws {
        let dbURL = tempDir.appendingPathComponent("future_schema.db")
        try executeRawSQL(at: dbURL.path, sql: "CREATE TABLE sentinel (id INTEGER PRIMARY KEY); PRAGMA user_version = 9999;")
        let beforeBytes = try Data(contentsOf: dbURL)

        XCTAssertThrowsError(try DatabaseManager(path: dbURL.path)) { error in
            guard case DatabaseError.unsupportedFutureSchema(let found, let supported) = error else {
                return XCTFail("Expected unsupportedFutureSchema, got \(error)")
            }
            XCTAssertEqual(found, 9999)
            XCTAssertEqual(supported, 1400)
        }
        XCTAssertEqual(try Data(contentsOf: dbURL), beforeBytes, "Future-schema DB bytes must never be mutated")

        let controller = WorkbenchController(environment: makeCleanEnvironment(dbPath: dbURL.path))
        defer { controller.shutdownForTermination() }

        let failedLoaded = await waitUntil { !controller.isDatabaseLoading && controller.dbInitError != nil }
        XCTAssertTrue(failedLoaded, "Controller should surface dbInitError for future schema")
        XCTAssertNil(controller.databaseManager)
        XCTAssertTrue(controller.dbInitError?.contains("9999") == true)

        try FileManager.default.removeItem(at: dbURL)
        controller.retryDatabaseInitialization()

        let recovered = await waitUntil { !controller.isDatabaseLoading && controller.databaseManager != nil }
        XCTAssertTrue(recovered, "Controller should recover after retry on valid DB path")
        XCTAssertNil(controller.dbInitError)
        XCTAssertNotNil(controller.observabilityRecorder)
        XCTAssertNotNil(controller.databaseManager?.onSlowQuery, "DatabaseManager slow-query hook must be wired")
        XCTAssertNotNil(controller.databaseManager?.onBusyRetry, "DatabaseManager busy-retry hook must be wired")
        XCTAssertNotNil(controller.databaseManager?.onDatabaseError, "DatabaseManager database-error hook must be wired")
    }

    @MainActor
    func testDatabaseInitRejectsUnsupportedLegacySchemaWithoutMutation() async throws {
        let dbURL = tempDir.appendingPathComponent("legacy_schema.db")
        try executeRawSQL(at: dbURL.path, sql: "CREATE TABLE legacy_t (id INTEGER PRIMARY KEY); PRAGMA user_version = 1000;")
        let beforeBytes = try Data(contentsOf: dbURL)

        XCTAssertThrowsError(try DatabaseManager(path: dbURL.path)) { error in
            guard case DatabaseError.unsupportedLegacySchema(let found, let minimum) = error else {
                return XCTFail("Expected unsupportedLegacySchema, got \(error)")
            }
            XCTAssertEqual(found, 1000)
            XCTAssertEqual(minimum, 1200)
        }
        XCTAssertEqual(try Data(contentsOf: dbURL), beforeBytes, "Unsupported legacy DB bytes must never be mutated")

        let controller = WorkbenchController(environment: makeCleanEnvironment(dbPath: dbURL.path))
        defer { controller.shutdownForTermination() }

        let settled = await waitUntil { !controller.isDatabaseLoading && controller.dbInitError != nil }
        XCTAssertTrue(settled)
        XCTAssertNil(controller.databaseManager)
        XCTAssertTrue(controller.dbInitError?.contains("1000") == true)
    }

    @MainActor
    func testWarmResumeIgnoresLocalMutationsAndDetectsExternalSQLiteWrites() async throws {
        let dbURL = tempDir.appendingPathComponent("warm_resume.db")
        let controller = WorkbenchController(
            environment: makeCleanEnvironment(dbPath: dbURL.path, extra: ["IELTS_INITIAL_TAB": "clips"])
        )
        defer { controller.shutdownForTermination() }

        let ready = await waitUntil { !controller.isDatabaseLoading && controller.databaseManager != nil }
        XCTAssertTrue(ready)
        let db = try XCTUnwrap(controller.databaseManager)
        let recorder = try XCTUnwrap(controller.observabilityRecorder)
        _ = await recorder.flushNow()

        let baselineClipsVersion = controller.clipsStore.refreshVersion

        // Local mutation bumps me: only (NOT ext:).
        _ = try db.upsertStudyClip(
            selectedText: "mitigate",
            contextSentence: "Policies can mitigate urban heat island effects.",
            highlightStart: 13,
            highlightEnd: 21,
            note: "local write",
            meaning: "缓解",
            skill: .reading,
            sourceTest: "剑18 Test 1 Passage 1",
            sourceURL: ""
        )

        let localResumeStart = ProcessInfo.processInfo.systemUptime
        controller.refreshFromDatabase(force: false, warmResume: (localResumeStart, 4.0))

        var warmRows: [[String?]] = []
        for _ in 0..<40 {
            _ = await recorder.flushNow()
            warmRows = try queryRows(
                at: dbURL.path,
                sql: "SELECT meta_json FROM obs_perf_samples WHERE metric_name = 'warm_resume_ms' ORDER BY id ASC;"
            )
            if !warmRows.isEmpty { break }
            try? await Task.sleep(for: .milliseconds(25), clock: .suspending)
        }
        XCTAssertEqual(warmRows.count, 1, "Expected 1 warm_resume_ms sample for local-mutation check")
        XCTAssertEqual(controller.clipsStore.refreshVersion, baselineClipsVersion, "Local me: mutation must NOT trigger false clips reload")
        XCTAssertTrue(warmRows[0][0]?.contains("\"db_changed\":\"0\"") == true, "Expected db_changed=0, got \(warmRows[0][0] ?? "nil")")

        // External write via a separate SQLite connection bumps PRAGMA data_version (ext: changes).
        try executeRawSQL(
            at: dbURL.path,
            sql: "INSERT OR REPLACE INTO settings (key, value) VALUES ('external_sync_test', '1');"
        )

        let extResumeStart = ProcessInfo.processInfo.systemUptime
        controller.refreshFromDatabase(force: false, warmResume: (extResumeStart, 5.0))

        let clipsBumped = await waitUntil { controller.clipsStore.refreshVersion > baselineClipsVersion }
        XCTAssertTrue(clipsBumped, "External SQLite write must trigger refresh and bump clipsStore.refreshVersion")

        for _ in 0..<40 {
            _ = await recorder.flushNow()
            warmRows = try queryRows(
                at: dbURL.path,
                sql: "SELECT meta_json FROM obs_perf_samples WHERE metric_name = 'warm_resume_ms' ORDER BY id ASC;"
            )
            if warmRows.count >= 2 { break }
            try? await Task.sleep(for: .milliseconds(25), clock: .suspending)
        }
        XCTAssertGreaterThanOrEqual(warmRows.count, 2)
        XCTAssertTrue(warmRows.last?[0]?.contains("\"db_changed\":\"1\"") == true, "Expected db_changed=1, got \(warmRows.last?[0] ?? "nil")")
    }

    @MainActor
    func testTabSwitchTelemetryConsolidatesScreenImpressionsWithoutDuplicates() async throws {
        let dbURL = tempDir.appendingPathComponent("tab_switch.db")
        let controller = WorkbenchController(environment: makeCleanEnvironment(dbPath: dbURL.path))
        defer { controller.shutdownForTermination() }

        let ready = await waitUntil { !controller.isDatabaseLoading && controller.databaseManager != nil }
        XCTAssertTrue(ready)
        let recorder = try XCTUnwrap(controller.observabilityRecorder)
        _ = await recorder.flushNow()

        let initialImpressions = try queryRows(
            at: dbURL.path,
            sql: "SELECT entity_id FROM obs_ui_events WHERE event_type = 'screen_impression';"
        )
        XCTAssertTrue(initialImpressions.isEmpty, "Launch must not emit dwell-less duplicate screen_impression")

        controller.selectedTab = .review
        try? await Task.sleep(for: .milliseconds(30), clock: .suspending)
        controller.selectedTab = .clips
        try? await Task.sleep(for: .milliseconds(30), clock: .suspending)
        controller.selectedTab = .settings

        var tabSwitchRows: [[String?]] = []
        for _ in 0..<50 {
            _ = await recorder.flushNow()
            tabSwitchRows = try queryRows(
                at: dbURL.path,
                sql: "SELECT entity_id, duration_ms, meta_json FROM obs_ui_events WHERE event_type = 'tab_switch' ORDER BY id ASC;"
            )
            if tabSwitchRows.count >= 3 { break }
            try? await Task.sleep(for: .milliseconds(25), clock: .suspending)
        }

        XCTAssertEqual(tabSwitchRows.count, 3)

        let impressionRows = try queryRows(
            at: dbURL.path,
            sql: "SELECT entity_id, duration_ms FROM obs_ui_events WHERE event_type = 'screen_impression' ORDER BY id ASC;"
        )
        XCTAssertEqual(impressionRows.map { $0[0] ?? "" }, ["dashboard", "review", "clips"], "Each visited tab must emit exactly 1 screen_impression on leave")
        for row in impressionRows {
            XCTAssertNotNil(row[1], "Completed tab screen_impression must carry dwell duration_ms")
        }

        let funnelRows = try queryRows(
            at: dbURL.path,
            sql: "SELECT meta_json FROM obs_ui_events WHERE event_type = 'funnel_transition' ORDER BY id ASC;"
        )
        XCTAssertEqual(funnelRows.count, 2, "Only core study transitions (dashboard->review, review->clips) should emit funnel_transition; settings must not pollute study funnel")

        let navLatencyRows = try queryRows(
            at: dbURL.path,
            sql: "SELECT value FROM obs_perf_samples WHERE metric_name = 'nav_switch_ms';"
        )
        XCTAssertEqual(navLatencyRows.count, 3)
    }

    @MainActor
    func testHandleMemoryPressurePurgesCachesAndSweepsStaleTempFiles() async throws {
        let dbURL = tempDir.appendingPathComponent("mem_pressure.db")
        let controller = WorkbenchController(environment: makeCleanEnvironment(dbPath: dbURL.path))
        defer { controller.shutdownForTermination() }

        let ready = await waitUntil { !controller.isDatabaseLoading && controller.databaseManager != nil }
        XCTAssertTrue(ready)
        let db = try XCTUnwrap(controller.databaseManager)
        let recorder = try XCTUnwrap(controller.observabilityRecorder)

        let staleTmp = try db.attachmentStore.prepareStreamingTempFileURL(prefix: "stale")
        let freshTmp = try db.attachmentStore.prepareStreamingTempFileURL(prefix: "fresh")
        try Data("stale".utf8).write(to: staleTmp)
        try Data("fresh".utf8).write(to: freshTmp)
        let oldDate = Date().addingTimeInterval(-7200)
        try FileManager.default.setAttributes([.modificationDate: oldDate], ofItemAtPath: staleTmp.path)

        let purgeBox = LockedCounter()
        ViewsMemoryCacheRegistry.shared.registerPurgeHandler {
            purgeBox.increment()
        }

        controller.handleMemoryPressure()

        let swept = await waitUntil { !FileManager.default.fileExists(atPath: staleTmp.path) }
        XCTAssertTrue(swept, "handleMemoryPressure must asynchronously sweep stale .tmp attachment files")
        XCTAssertTrue(FileManager.default.fileExists(atPath: freshTmp.path), "Fresh .tmp file must not be deleted")
        XCTAssertGreaterThanOrEqual(purgeBox.value, 1, "ViewsMemoryCacheRegistry purge handlers must be invoked")

        _ = await recorder.flushNow()
        let purgeEvents = try queryRows(
            at: dbURL.path,
            sql: "SELECT event_type FROM obs_ui_events WHERE event_type = 'memory_purge';"
        )
        XCTAssertGreaterThanOrEqual(purgeEvents.count, 1)

        let purgeSamples = try queryRows(
            at: dbURL.path,
            sql: "SELECT metric_name FROM obs_perf_samples WHERE metric_name = 'purge_reclaimed_bytes';"
        )
        XCTAssertGreaterThanOrEqual(purgeSamples.count, 1)
    }

    @MainActor
    func testShutdownForTerminationIsIdempotent() async throws {
        let dbURL = tempDir.appendingPathComponent("shutdown_idempotent.db")
        let controller = WorkbenchController(environment: makeCleanEnvironment(dbPath: dbURL.path))

        let ready = await waitUntil { !controller.isDatabaseLoading && controller.databaseManager != nil }
        XCTAssertTrue(ready)

        // Wait for async recordSessionStart to land before termination closes the session.
        let sessionStarted = await waitUntil {
            let rows = (try? self.queryRows(at: dbURL.path, sql: "SELECT session_id FROM obs_sessions;")) ?? []
            return !rows.isEmpty
        }
        XCTAssertTrue(sessionStarted)

        controller.shutdownForTermination()
        controller.shutdownForTermination()
        controller.shutdownForTermination()

        let sessions = try queryRows(at: dbURL.path, sql: "SELECT session_id, ended_at FROM obs_sessions;")
        XCTAssertEqual(sessions.count, 1)
        XCTAssertNotNil(sessions[0][1], "shutdownForTermination must stamp obs_sessions.ended_at")
        XCTAssertFalse((sessions[0][1] ?? "").isEmpty)

        let termSwitches = try queryRows(
            at: dbURL.path,
            sql: "SELECT id FROM obs_ui_events WHERE event_type = 'tab_switch' AND meta_json LIKE '%app_terminate%';"
        )
        XCTAssertEqual(termSwitches.count, 1, "Repeated shutdownForTermination calls must not duplicate app_terminate tab_switch")

        let termImpressions = try queryRows(
            at: dbURL.path,
            sql: "SELECT id FROM obs_ui_events WHERE event_type = 'screen_impression' AND meta_json LIKE '%app_terminate%';"
        )
        XCTAssertEqual(termImpressions.count, 1, "Repeated shutdownForTermination calls must not duplicate app_terminate screen_impression")
    }

    @MainActor
    func testRecentDiagnosticErrorsSingleEntryCleanlinessWithoutPrefixHack() async throws {
        let dbURL = tempDir.appendingPathComponent("diag_errors.db")
        let controller = WorkbenchController(environment: makeCleanEnvironment(dbPath: dbURL.path))
        defer { controller.shutdownForTermination() }

        let ready = await waitUntil { !controller.isDatabaseLoading && controller.databaseManager != nil }
        XCTAssertTrue(ready)

        controller.showNotice("SQLite read timeout", kind: .error, sourceModule: "clips")
        controller.showNotice("{\"unexpected\":\"token\"}", kind: .error, sourceModule: "parser")

        let errors = controller.recentDiagnosticErrors(limit: 20)
        XCTAssertEqual(errors.count, 2, "Each .uiError notice must produce exactly 1 clean error entry")
        XCTAssertEqual(errors[0].source, "parser")
        XCTAssertEqual(errors[0].message, "{\"unexpected\":\"token\"}")
        XCTAssertEqual(errors[1].source, "clips")
        XCTAssertEqual(errors[1].message, "SQLite read timeout")
    }

    @MainActor
    func testSelectTabMenuShortcutAndPreDBEarlyClickBuffer() async throws {
        let dbURL = tempDir.appendingPathComponent("early_clicks_and_shortcuts.db")
        let controller = WorkbenchController(environment: makeCleanEnvironment(dbPath: dbURL.path))
        defer { controller.shutdownForTermination() }

        // Emit a click before async DB open completes — must be buffered and replayed once DB is ready!
        controller.recordClick(controlId: "early.banner.btn", surface: "startup_shell", meta: ["phase": "pre_db"])

        let ready = await waitUntil { !controller.isDatabaseLoading && controller.databaseManager != nil }
        XCTAssertTrue(ready)

        controller.selectTab(.review, trigger: "menu_shortcut")
        try? await Task.sleep(for: .milliseconds(100), clock: .suspending)
        if let recorder = controller.observabilityRecorder {
            _ = await recorder.flushNow()
        }

        let db = try XCTUnwrap(controller.databaseManager)
        let allEvents = try db.fetchObservabilityEvents(limit: 100)
        XCTAssertTrue(
            allEvents.contains { $0.event_type == "ui_click" && $0.control_id == "early.banner.btn" && $0.surface == "startup_shell" },
            "Pre-DB early click must replay into obs_ui_events once DB opens"
        )
        XCTAssertTrue(
            allEvents.contains { $0.event_type == "menu_action" && $0.control_id == "menu.nav.review" && $0.surface == "app_menu" },
            "selectTab(..., trigger: 'menu_shortcut') must record menu_action"
        )
        XCTAssertTrue(
            allEvents.contains { $0.event_type == "tab_switch" && $0.entity_id == "review" && $0.surface == "app_menu" },
            "selectTab(..., trigger: 'menu_shortcut') must attribute tab_switch surface to app_menu"
        )
    }

    @MainActor
    func testResignActiveWALCheckpointFailureLogsAndRecordsRecentError() async throws {
        let dbURL = tempDir.appendingPathComponent("resign_wal_fail.db")
        let controller = WorkbenchController(environment: makeCleanEnvironment(dbPath: dbURL.path))
        defer { controller.shutdownForTermination() }

        let ready = await waitUntil { !controller.isDatabaseLoading && controller.databaseManager != nil }
        XCTAssertTrue(ready)
        let db = try XCTUnwrap(controller.databaseManager)
        let recorder = try XCTUnwrap(controller.observabilityRecorder)

        // Close database handles so checkpointWALPassive() fails deterministically, and grow -wal past the 2 MiB threshold.
        db.close()
        let walURL = URL(fileURLWithPath: dbURL.path + "-wal")
        try Data(repeating: 0, count: 2_200_000).write(to: walURL)

        controller.handleAppWillResignActive()

        let recorded = await waitUntil {
            recorder.recentErrorEvents(limit: 20).contains {
                $0.source == "database" && $0.code == "wal_checkpoint_failed"
            }
        }
        XCTAssertTrue(recorded, "Failed resign-active WAL checkpoint must record wal_checkpoint_failed on ObservabilityRecorder")
    }
}

private final class LockedCounter: @unchecked Sendable {
    private let lock = NSLock()
    private var count = 0
    func increment() { lock.withLock { count += 1 } }
    var value: Int { lock.withLock { count } }
}
