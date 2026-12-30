import Foundation
import os
import XCTest
import IELTSAppCore
import IELTSData
import IELTSViews

final class WorkbenchControllerRuntimeTests: XCTestCase {
    private var tempDir: URL!

    override func setUpWithError() throws {
        try super.setUpWithError()
        tempDir = try makeTempDirectory(prefix: "ielts-workbench-ctrl-tests")
    }

    private func makeCleanEnvironment(dbPath: String, extra: [String: String] = [:]) -> [String: String] {
        var env: [String: String] = ["IELTS_DB_PATH": dbPath]
        for (k, v) in extra { env[k] = v }
        return env
    }

    private func queryRows(at dbPath: String, sql: String) throws -> [[String?]] {
        IELTSTestSupport.querySQL(at: dbPath, sql: sql) { row in
            (0..<row.columnCount).map { row.optionalString($0) }
        }
    }

    @MainActor
    func testDatabaseInitRejectsFutureSchemaWithoutMutationAndRecoversOnRetry() async throws {
        let dbURL = tempDir.appending(component: "future_schema.db", directoryHint: .notDirectory)
        IELTSTestSupport.executeRawSQL(at: dbURL.path(percentEncoded: false), sql: "CREATE TABLE sentinel (id INTEGER PRIMARY KEY); PRAGMA user_version = 9999;", createIfMissing: true)
        let beforeBytes = try Data(contentsOf: dbURL)

        XCTAssertThrowsError(try DatabaseManager(path: dbURL.path(percentEncoded: false))) { error in
            guard case DatabaseError.unsupportedFutureSchema(let found, let supported) = error else {
                return XCTFail("Expected unsupportedFutureSchema, got \(error)")
            }
            XCTAssertEqual(found, 9999)
            XCTAssertEqual(supported, 1500)
        }
        XCTAssertEqual(try Data(contentsOf: dbURL), beforeBytes, "Future-schema DB bytes must never be mutated")

        let controller = WorkbenchController(environment: makeCleanEnvironment(dbPath: dbURL.path(percentEncoded: false)))
        defer { controller.shutdownForTermination() }

        let failedLoaded = await IELTSTestSupport.waitUntil { !controller.isDatabaseLoading && controller.dbInitError != nil }
        XCTAssertTrue(failedLoaded, "Controller should surface dbInitError for future schema")
        XCTAssertNil(controller.databaseManager)
        XCTAssertTrue(controller.dbInitError?.contains("9999") == true)

        try FileManager.default.removeItem(at: dbURL)
        controller.retryDatabaseInitialization()

        let recovered = await IELTSTestSupport.waitUntil { !controller.isDatabaseLoading && controller.databaseManager != nil }
        XCTAssertTrue(recovered, "Controller should recover after retry on valid DB path")
        XCTAssertNil(controller.dbInitError)
        XCTAssertNotNil(controller.observabilityRecorder)
        XCTAssertNotNil(controller.databaseManager?.onSlowQuery, "DatabaseManager slow-query hook must be wired")
        XCTAssertNotNil(controller.databaseManager?.onBusyRetry, "DatabaseManager busy-retry hook must be wired")
        XCTAssertNotNil(controller.databaseManager?.onDatabaseError, "DatabaseManager database-error hook must be wired")
    }

    @MainActor
    func testDatabaseInitRejectsUnsupportedLegacySchemaWithoutMutation() async throws {
        let dbURL = tempDir.appending(component: "legacy_schema.db", directoryHint: .notDirectory)
        IELTSTestSupport.executeRawSQL(at: dbURL.path(percentEncoded: false), sql: "CREATE TABLE legacy_t (id INTEGER PRIMARY KEY); PRAGMA user_version = 1000;", createIfMissing: true)
        let beforeBytes = try Data(contentsOf: dbURL)

        XCTAssertThrowsError(try DatabaseManager(path: dbURL.path(percentEncoded: false))) { error in
            guard case DatabaseError.unsupportedLegacySchema(let found, let minimum) = error else {
                return XCTFail("Expected unsupportedLegacySchema, got \(error)")
            }
            XCTAssertEqual(found, 1000)
            XCTAssertEqual(minimum, 1200)
        }
        XCTAssertEqual(try Data(contentsOf: dbURL), beforeBytes, "Unsupported legacy DB bytes must never be mutated")

        let controller = WorkbenchController(environment: makeCleanEnvironment(dbPath: dbURL.path(percentEncoded: false)))
        defer { controller.shutdownForTermination() }

        let settled = await IELTSTestSupport.waitUntil { !controller.isDatabaseLoading && controller.dbInitError != nil }
        XCTAssertTrue(settled)
        XCTAssertNil(controller.databaseManager)
        XCTAssertTrue(controller.dbInitError?.contains("1000") == true)
    }

    @MainActor
    func testWarmResumeIgnoresLocalMutationsAndDetectsExternalSQLiteWrites() async throws {
        let dbURL = tempDir.appending(component: "warm_resume.db", directoryHint: .notDirectory)
        let controller = WorkbenchController(
            environment: makeCleanEnvironment(dbPath: dbURL.path(percentEncoded: false), extra: ["IELTS_INITIAL_TAB": "clips"])
        )
        defer { controller.shutdownForTermination() }

        let ready = await IELTSTestSupport.waitUntil { !controller.isDatabaseLoading && controller.databaseManager != nil }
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
                at: dbURL.path(percentEncoded: false),
                sql: "SELECT meta_json FROM obs_perf_samples WHERE metric_name = 'warm_resume_ms' ORDER BY id ASC;"
            )
            if !warmRows.isEmpty { break }
            try? await Task.sleep(for: .milliseconds(25), clock: .suspending)
        }
        XCTAssertEqual(warmRows.count, 1, "Expected 1 warm_resume_ms sample for local-mutation check")
        XCTAssertEqual(controller.clipsStore.refreshVersion, baselineClipsVersion, "Local me: mutation must NOT trigger false clips reload")
        XCTAssertTrue(warmRows[0][0]?.contains("\"db_changed\":\"0\"") == true, "Expected db_changed=0, got \(warmRows[0][0] ?? "nil")")

        // External write via a separate SQLite connection bumps PRAGMA data_version (ext: changes).
        IELTSTestSupport.executeRawSQL(
            at: dbURL.path(percentEncoded: false),
            sql: "INSERT OR REPLACE INTO settings (key, value) VALUES ('external_sync_test', '1');",
            createIfMissing: true
        )

        let extResumeStart = ProcessInfo.processInfo.systemUptime
        controller.refreshFromDatabase(force: false, warmResume: (extResumeStart, 5.0))

        let clipsBumped = await IELTSTestSupport.waitUntil { controller.clipsStore.refreshVersion > baselineClipsVersion }
        XCTAssertTrue(clipsBumped, "External SQLite write must trigger refresh and bump clipsStore.refreshVersion")

        for _ in 0..<40 {
            _ = await recorder.flushNow()
            warmRows = try queryRows(
                at: dbURL.path(percentEncoded: false),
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
        let dbURL = tempDir.appending(component: "tab_switch.db", directoryHint: .notDirectory)
        let controller = WorkbenchController(environment: makeCleanEnvironment(dbPath: dbURL.path(percentEncoded: false)))
        defer { controller.shutdownForTermination() }

        let ready = await IELTSTestSupport.waitUntil { !controller.isDatabaseLoading && controller.databaseManager != nil }
        XCTAssertTrue(ready)
        let recorder = try XCTUnwrap(controller.observabilityRecorder)
        _ = await recorder.flushNow()

        let initialImpressions = try queryRows(
            at: dbURL.path(percentEncoded: false),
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
                at: dbURL.path(percentEncoded: false),
                sql: "SELECT entity_id, duration_ms, meta_json FROM obs_ui_events WHERE event_type = 'tab_switch' ORDER BY id ASC;"
            )
            if tabSwitchRows.count >= 3 { break }
            try? await Task.sleep(for: .milliseconds(25), clock: .suspending)
        }

        XCTAssertEqual(tabSwitchRows.count, 3)

        let impressionRows = try queryRows(
            at: dbURL.path(percentEncoded: false),
            sql: "SELECT entity_id, duration_ms FROM obs_ui_events WHERE event_type = 'screen_impression' ORDER BY id ASC;"
        )
        XCTAssertEqual(impressionRows.map { $0[0] ?? "" }, ["dashboard", "review", "clips"], "Each visited tab must emit exactly 1 screen_impression on leave")
        for row in impressionRows {
            XCTAssertNotNil(row[1], "Completed tab screen_impression must carry dwell duration_ms")
        }

        let funnelRows = try queryRows(
            at: dbURL.path(percentEncoded: false),
            sql: "SELECT meta_json FROM obs_ui_events WHERE event_type = 'funnel_transition' ORDER BY id ASC;"
        )
        XCTAssertEqual(funnelRows.count, 2, "Only core study transitions (dashboard->review, review->clips) should emit funnel_transition; settings must not pollute study funnel")

        let navLatencyRows = try queryRows(
            at: dbURL.path(percentEncoded: false),
            sql: "SELECT value FROM obs_perf_samples WHERE metric_name = 'nav_switch_ms';"
        )
        XCTAssertEqual(navLatencyRows.count, 3)
    }

    @MainActor
    func testHandleMemoryPressurePurgesCachesAndSweepsStaleTempFiles() async throws {
        let dbURL = tempDir.appending(component: "mem_pressure.db", directoryHint: .notDirectory)
        let controller = WorkbenchController(environment: makeCleanEnvironment(dbPath: dbURL.path(percentEncoded: false)))
        defer { controller.shutdownForTermination() }

        let ready = await IELTSTestSupport.waitUntil { !controller.isDatabaseLoading && controller.databaseManager != nil }
        XCTAssertTrue(ready)
        let db = try XCTUnwrap(controller.databaseManager)
        let recorder = try XCTUnwrap(controller.observabilityRecorder)

        let staleTmp = try db.attachmentStore.prepareStreamingTempFileURL(prefix: "stale")
        let freshTmp = try db.attachmentStore.prepareStreamingTempFileURL(prefix: "fresh")
        try Data("stale".utf8).write(to: staleTmp)
        try Data("fresh".utf8).write(to: freshTmp)
        let oldDate = Date().addingTimeInterval(-7200)
        try FileManager.default.setAttributes([.modificationDate: oldDate], ofItemAtPath: staleTmp.path(percentEncoded: false))

        let purgeBox = OSAllocatedUnfairLock(initialState: 0)
        ViewsMemoryCacheRegistry.shared.registerPurgeHandler {
            purgeBox.withLock { $0 += 1 }
        }

        controller.handleMemoryPressure()

        let swept = await IELTSTestSupport.waitUntil { !FileManager.default.fileExists(atPath: staleTmp.path(percentEncoded: false)) }
        XCTAssertTrue(swept, "handleMemoryPressure must asynchronously sweep stale .tmp attachment files")
        XCTAssertTrue(FileManager.default.fileExists(atPath: freshTmp.path(percentEncoded: false)), "Fresh .tmp file must not be deleted")
        XCTAssertGreaterThanOrEqual(purgeBox.withLock { $0 }, 1, "ViewsMemoryCacheRegistry purge handlers must be invoked")

        _ = await recorder.flushNow()
        let purgeEvents = try queryRows(
            at: dbURL.path(percentEncoded: false),
            sql: "SELECT event_type FROM obs_ui_events WHERE event_type = 'memory_purge';"
        )
        XCTAssertGreaterThanOrEqual(purgeEvents.count, 1)

        let purgeSamples = try queryRows(
            at: dbURL.path(percentEncoded: false),
            sql: "SELECT metric_name FROM obs_perf_samples WHERE metric_name = 'purge_reclaimed_bytes';"
        )
        XCTAssertGreaterThanOrEqual(purgeSamples.count, 1)
    }

    @MainActor
    func testShutdownForTerminationIsIdempotent() async throws {
        let dbURL = tempDir.appending(component: "shutdown_idempotent.db", directoryHint: .notDirectory)
        let controller = WorkbenchController(environment: makeCleanEnvironment(dbPath: dbURL.path(percentEncoded: false)))

        let ready = await IELTSTestSupport.waitUntil { !controller.isDatabaseLoading && controller.databaseManager != nil }
        XCTAssertTrue(ready)

        // Wait for async recordSessionStart to land before termination closes the session.
        let sessionStarted = await IELTSTestSupport.waitUntil {
            let rows = (try? self.queryRows(at: dbURL.path(percentEncoded: false), sql: "SELECT session_id FROM obs_sessions;")) ?? []
            return !rows.isEmpty
        }
        XCTAssertTrue(sessionStarted)

        controller.shutdownForTermination()
        controller.shutdownForTermination()
        controller.shutdownForTermination()

        let sessions = try queryRows(at: dbURL.path(percentEncoded: false), sql: "SELECT session_id, ended_at FROM obs_sessions;")
        XCTAssertEqual(sessions.count, 1)
        XCTAssertNotNil(sessions[0][1], "shutdownForTermination must stamp obs_sessions.ended_at")
        XCTAssertFalse((sessions[0][1] ?? "").isEmpty)

        let termSwitches = try queryRows(
            at: dbURL.path(percentEncoded: false),
            sql: "SELECT id FROM obs_ui_events WHERE event_type = 'tab_switch' AND meta_json LIKE '%app_terminate%';"
        )
        XCTAssertEqual(termSwitches.count, 1, "Repeated shutdownForTermination calls must not duplicate app_terminate tab_switch")

        let termImpressions = try queryRows(
            at: dbURL.path(percentEncoded: false),
            sql: "SELECT id FROM obs_ui_events WHERE event_type = 'screen_impression' AND meta_json LIKE '%app_terminate%';"
        )
        XCTAssertEqual(termImpressions.count, 1, "Repeated shutdownForTermination calls must not duplicate app_terminate screen_impression")
    }

    @MainActor
    func testRecentDiagnosticErrorsSingleEntryCleanlinessWithoutPrefixHack() async throws {
        let dbURL = tempDir.appending(component: "diag_errors.db", directoryHint: .notDirectory)
        let controller = WorkbenchController(environment: makeCleanEnvironment(dbPath: dbURL.path(percentEncoded: false)))
        defer { controller.shutdownForTermination() }

        let ready = await IELTSTestSupport.waitUntil { !controller.isDatabaseLoading && controller.databaseManager != nil }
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
        let dbURL = tempDir.appending(component: "early_clicks_and_shortcuts.db", directoryHint: .notDirectory)
        let controller = WorkbenchController(environment: makeCleanEnvironment(dbPath: dbURL.path(percentEncoded: false)))
        defer { controller.shutdownForTermination() }

        // Emit a click before async DB open completes — must be buffered and replayed once DB is ready!
        controller.recordClick(controlId: "early.banner.btn", surface: "startup_shell", meta: ["phase": "pre_db"])

        let ready = await IELTSTestSupport.waitUntil { !controller.isDatabaseLoading && controller.databaseManager != nil }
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
        let dbURL = tempDir.appending(component: "resign_wal_fail.db", directoryHint: .notDirectory)
        let controller = WorkbenchController(environment: makeCleanEnvironment(dbPath: dbURL.path(percentEncoded: false)))
        defer { controller.shutdownForTermination() }

        let ready = await IELTSTestSupport.waitUntil { !controller.isDatabaseLoading && controller.databaseManager != nil }
        XCTAssertTrue(ready)
        let db = try XCTUnwrap(controller.databaseManager)
        let recorder = try XCTUnwrap(controller.observabilityRecorder)

        // Close database handles so checkpointWALPassive() fails deterministically, and grow -wal past the 2 MiB threshold.
        db.close()
        let walURL = URL(filePath: dbURL.path(percentEncoded: false) + "-wal", directoryHint: .notDirectory)
        try Data(repeating: 0, count: 2_200_000).write(to: walURL)

        controller.handleAppWillResignActive()

        let recorded = await IELTSTestSupport.waitUntil {
            recorder.recentErrorEvents(limit: 20).contains {
                $0.source == "database" && $0.code == "wal_checkpoint_failed"
            }
        }
        XCTAssertTrue(recorded, "Failed resign-active WAL checkpoint must record wal_checkpoint_failed on ObservabilityRecorder")
    }

    @MainActor
    func testTabDwellStaysPausedWhenAppActivatesWhileWindowIsHidden() async throws {
        let bridge = ObservabilityLifecycleBridge.shared
        let previousVisible = bridge.isWindowVisible
        bridge.notifyWindowVisibilityChanged(isVisible: true)
        defer { bridge.notifyWindowVisibilityChanged(isVisible: previousVisible) }

        let dbURL = tempDir.appending(component: "dwell_hidden_activation.db", directoryHint: .notDirectory)
        var now: TimeInterval = 100.0
        let controller = WorkbenchController(
            environment: makeCleanEnvironment(dbPath: dbURL.path(percentEncoded: false)),
            uptimeProvider: { now }
        )
        defer { controller.shutdownForTermination() }

        let ready = await IELTSTestSupport.waitUntil { !controller.isDatabaseLoading && controller.databaseManager != nil }
        XCTAssertTrue(ready)
        let recorder = try XCTUnwrap(controller.observabilityRecorder)

        // Establish deterministic active + visible foreground state regardless of test host NSApp state.
        controller.handleAppDidBecomeActive()
        controller.handleWindowVisibilityChanged(isVisible: true)

        // Active & visible for 3.0s, then window miniaturizes/hides at t=103.0.
        now = 103.0
        controller.handleWindowVisibilityChanged(isVisible: false)

        // App activates while window remains hidden at t=113.0 — dwell must stay paused.
        now = 113.0
        controller.handleAppDidBecomeActive()

        // Window stays hidden until t=120.0, then becomes visible again.
        now = 120.0
        controller.handleWindowVisibilityChanged(isVisible: true)

        // Active & visible for 1.5s, then switch tab at t=121.5 -> expected 4500ms.
        now = 121.5
        controller.selectTab(.review, trigger: "sidebar_switch")

        var tabSwitchRows: [[String?]] = []
        var impressionRows: [[String?]] = []
        for _ in 0..<50 {
            _ = await recorder.flushNow()
            tabSwitchRows = try queryRows(
                at: dbURL.path(percentEncoded: false),
                sql: "SELECT entity_id, duration_ms FROM obs_ui_events WHERE event_type = 'tab_switch' ORDER BY id ASC;"
            )
            impressionRows = try queryRows(
                at: dbURL.path(percentEncoded: false),
                sql: "SELECT entity_id, duration_ms FROM obs_ui_events WHERE event_type = 'screen_impression' ORDER BY id ASC;"
            )
            if tabSwitchRows.count >= 1 && impressionRows.count >= 1 { break }
            try? await Task.sleep(for: .milliseconds(25), clock: .suspending)
        }

        XCTAssertEqual(tabSwitchRows.count, 1)
        XCTAssertEqual(tabSwitchRows[0][0], "review")
        XCTAssertEqual(tabSwitchRows[0][1], "4500")
        XCTAssertEqual(impressionRows.count, 1)
        XCTAssertEqual(impressionRows[0][0], "dashboard")
        XCTAssertEqual(impressionRows[0][1], "4500")
    }

    @MainActor
    func testHiddenMenuShortcutTabSwitchDoesNotRestartDwellCounting() async throws {
        let bridge = ObservabilityLifecycleBridge.shared
        let previousVisible = bridge.isWindowVisible
        bridge.notifyWindowVisibilityChanged(isVisible: false)
        defer { bridge.notifyWindowVisibilityChanged(isVisible: previousVisible) }

        let dbURL = tempDir.appending(component: "dwell_hidden_menu_shortcut.db", directoryHint: .notDirectory)
        var now: TimeInterval = 200.0
        let controller = WorkbenchController(
            environment: makeCleanEnvironment(dbPath: dbURL.path(percentEncoded: false)),
            uptimeProvider: { now }
        )
        defer { controller.shutdownForTermination() }

        let ready = await IELTSTestSupport.waitUntil { !controller.isDatabaseLoading && controller.databaseManager != nil }
        XCTAssertTrue(ready)
        let recorder = try XCTUnwrap(controller.observabilityRecorder)

        // App becomes active while window is still hidden -> clock must remain paused.
        now = 205.0
        controller.handleAppDidBecomeActive()

        // Menu shortcut switches tabs while hidden -> 0ms flushed and new tab stays paused.
        now = 215.0
        controller.selectTab(.review, trigger: "menu_shortcut")

        now = 235.0
        controller.selectTab(.clips, trigger: "menu_shortcut")

        // Window becomes visible at t=240.0, then active for 2.25s before switching to settings.
        now = 240.0
        controller.handleWindowVisibilityChanged(isVisible: true)

        now = 242.25
        controller.selectTab(.settings, trigger: "menu_shortcut")

        var tabSwitchRows: [[String?]] = []
        var impressionRows: [[String?]] = []
        for _ in 0..<50 {
            _ = await recorder.flushNow()
            tabSwitchRows = try queryRows(
                at: dbURL.path(percentEncoded: false),
                sql: "SELECT entity_id, duration_ms FROM obs_ui_events WHERE event_type = 'tab_switch' ORDER BY id ASC;"
            )
            impressionRows = try queryRows(
                at: dbURL.path(percentEncoded: false),
                sql: "SELECT entity_id, duration_ms FROM obs_ui_events WHERE event_type = 'screen_impression' ORDER BY id ASC;"
            )
            if tabSwitchRows.count >= 3 && impressionRows.count >= 3 { break }
            try? await Task.sleep(for: .milliseconds(25), clock: .suspending)
        }

        XCTAssertEqual(tabSwitchRows.count, 3)
        XCTAssertEqual(
            Dictionary(tabSwitchRows.map { ($0[0] ?? "", $0[1] ?? "") }, uniquingKeysWith: { "\($0),\($1)" }),
            ["review": "0", "clips": "0", "settings": "2250"]
        )
        XCTAssertEqual(impressionRows.count, 3)
        XCTAssertEqual(
            Dictionary(impressionRows.map { ($0[0] ?? "", $0[1] ?? "") }, uniquingKeysWith: { "\($0),\($1)" }),
            ["dashboard": "0", "review": "0", "clips": "2250"]
        )
    }

    @MainActor
    func testTabDwellResignActiveUnhideOrderingAndTerminationFlush() async throws {
        let bridge = ObservabilityLifecycleBridge.shared
        let previousVisible = bridge.isWindowVisible
        bridge.notifyWindowVisibilityChanged(isVisible: true)
        defer { bridge.notifyWindowVisibilityChanged(isVisible: previousVisible) }

        let dbURL = tempDir.appending(component: "dwell_resign_unhide_terminate.db", directoryHint: .notDirectory)
        var now: TimeInterval = 300.0
        let controller = WorkbenchController(
            environment: makeCleanEnvironment(dbPath: dbURL.path(percentEncoded: false)),
            uptimeProvider: { now }
        )
        defer { controller.shutdownForTermination() }

        let ready = await IELTSTestSupport.waitUntil { !controller.isDatabaseLoading && controller.databaseManager != nil }
        XCTAssertTrue(ready)

        // Establish deterministic active + visible foreground state at t=300.0.
        controller.handleAppDidBecomeActive()
        controller.handleWindowVisibilityChanged(isVisible: true)

        // Active & visible for 2.0s, then window hides at t=302.0.
        now = 302.0
        controller.handleWindowVisibilityChanged(isVisible: false)

        // App resigns active while hidden at t=305.0.
        now = 305.0
        controller.handleAppWillResignActive()

        // Window unhides while app is still inactive at t=315.0 — must remain paused.
        now = 315.0
        controller.handleWindowVisibilityChanged(isVisible: true)

        // App becomes active again at t=325.0 — resumes counting with both flags true.
        now = 325.0
        controller.handleAppDidBecomeActive()

        // Active & visible for 1.25s, then terminate at t=326.25 -> expected 3250ms.
        now = 326.25
        controller.shutdownForTermination()

        let termSwitches = try queryRows(
            at: dbURL.path(percentEncoded: false),
            sql: "SELECT entity_id, duration_ms FROM obs_ui_events WHERE event_type = 'tab_switch' AND meta_json LIKE '%app_terminate%';"
        )
        XCTAssertEqual(termSwitches.count, 1)
        XCTAssertEqual(termSwitches[0][0], "dashboard")
        XCTAssertEqual(termSwitches[0][1], "3250")

        let termImpressions = try queryRows(
            at: dbURL.path(percentEncoded: false),
            sql: "SELECT entity_id, duration_ms FROM obs_ui_events WHERE event_type = 'screen_impression' AND meta_json LIKE '%app_terminate%';"
        )
        XCTAssertEqual(termImpressions.count, 1)
        XCTAssertEqual(termImpressions[0][0], "dashboard")
        XCTAssertEqual(termImpressions[0][1], "3250")
    }

    @MainActor
    func testSyncObservedAppActivityRecoversFromInactiveInitWithoutSideEffects() async throws {
        let bridge = ObservabilityLifecycleBridge.shared
        let previousVisible = bridge.isWindowVisible
        bridge.notifyWindowVisibilityChanged(isVisible: true)
        defer { bridge.notifyWindowVisibilityChanged(isVisible: previousVisible) }

        let dbURL = tempDir.appending(component: "dwell_sync_observed_activity.db", directoryHint: .notDirectory)
        var now: TimeInterval = 400.0
        let controller = WorkbenchController(
            environment: makeCleanEnvironment(dbPath: dbURL.path(percentEncoded: false)),
            uptimeProvider: { now },
            initialAppActive: false
        )
        defer { controller.shutdownForTermination() }

        let ready = await IELTSTestSupport.waitUntil { !controller.isDatabaseLoading && controller.databaseManager != nil }
        XCTAssertTrue(ready)
        let recorder = try XCTUnwrap(controller.observabilityRecorder)

        var didBecomeActiveCount = 0
        var didResignActiveCount = 0
        let token = bridge.register(
            onResignActive: { didResignActiveCount += 1 },
            onBecomeActive: { didBecomeActiveCount += 1 }
        )
        defer { bridge.unregister(token) }

        // Window visibility report while cached isAppActive == false must keep clock paused.
        now = 404.0
        controller.handleWindowVisibilityChanged(isVisible: true)

        // Sync live app activity (as MainWindowView.observeVisibility does before report()) -> resumes counting at t=407.0.
        now = 407.0
        controller.syncObservedAppActivity(true)

        // Active & visible for 3.5s -> switch to review records 3500ms.
        now = 410.5
        controller.selectTab(.review, trigger: "sidebar_switch")

        // Active & visible for 1.5s, then observed activity drops to false without resign notification.
        now = 412.0
        controller.syncObservedAppActivity(false)

        // Idle for 8.0s while inactive -> switch to clips records only the 1500ms active window.
        now = 420.0
        controller.selectTab(.clips, trigger: "sidebar_switch")

        var tabSwitchRows: [[String?]] = []
        var impressionRows: [[String?]] = []
        for _ in 0..<50 {
            _ = await recorder.flushNow()
            tabSwitchRows = try queryRows(
                at: dbURL.path(percentEncoded: false),
                sql: "SELECT entity_id, duration_ms FROM obs_ui_events WHERE event_type = 'tab_switch' ORDER BY id ASC;"
            )
            impressionRows = try queryRows(
                at: dbURL.path(percentEncoded: false),
                sql: "SELECT entity_id, duration_ms FROM obs_ui_events WHERE event_type = 'screen_impression' ORDER BY id ASC;"
            )
            if tabSwitchRows.count >= 2 && impressionRows.count >= 2 { break }
            try? await Task.sleep(for: .milliseconds(25), clock: .suspending)
        }

        XCTAssertEqual(tabSwitchRows.count, 2)
        XCTAssertEqual(
            Dictionary(tabSwitchRows.map { ($0[0] ?? "", $0[1] ?? "") }, uniquingKeysWith: { "\($0),\($1)" }),
            ["review": "3500", "clips": "1500"]
        )
        XCTAssertEqual(impressionRows.count, 2)
        XCTAssertEqual(
            Dictionary(impressionRows.map { ($0[0] ?? "", $0[1] ?? "") }, uniquingKeysWith: { "\($0),\($1)" }),
            ["dashboard": "3500", "review": "1500"]
        )
        XCTAssertEqual(didBecomeActiveCount, 0, "syncObservedAppActivity(true) must not duplicate didBecomeActive bridge notifications")
        XCTAssertEqual(didResignActiveCount, 0, "syncObservedAppActivity(false) must not duplicate willResignActive bridge notifications")

        let becomeActiveFocusRows = try queryRows(
            at: dbURL.path(percentEncoded: false),
            sql: "SELECT id FROM obs_ui_events WHERE event_type = 'window_focus' AND meta_json LIKE '%become_active%';"
        )
        XCTAssertEqual(becomeActiveFocusRows.count, 0, "syncObservedAppActivity must not emit become_active window_focus telemetry")

        let warmResumeRows = try queryRows(
            at: dbURL.path(percentEncoded: false),
            sql: "SELECT id FROM obs_perf_samples WHERE metric_name = 'warm_resume_ms';"
        )
        XCTAssertEqual(warmResumeRows.count, 0, "syncObservedAppActivity must not trigger warm_resume_ms perf samples")
    }
}
