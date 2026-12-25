import Foundation
import SQLite3
import XCTest
import IELTSData
import IELTSViews

final class SelectionClipHostControllerTests: XCTestCase {
    private var tempDir: URL!

    override func setUpWithError() throws {
        try super.setUpWithError()
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("ielts-selection-clip-host-tests-\(UUID().uuidString)", isDirectory: true)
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
            XCTFail("SQLite exec failed: \(desc)")
        }
    }

    private struct UIEventRow {
        let eventType: String
        let entityType: String
        let entityId: String
        let meta: [String: String]
    }

    private func fetchUIEvents(at dbPath: String) throws -> [UIEventRow] {
        var handle: OpaquePointer?
        let openRC = sqlite3_open_v2(dbPath, &handle, SQLITE_OPEN_READONLY, nil)
        guard openRC == SQLITE_OK, let db = handle else {
            if let handle { sqlite3_close_v2(handle) }
            XCTFail("Failed to open readonly SQLite db at \(dbPath)")
            return []
        }
        defer { sqlite3_close_v2(db) }

        let sql = "SELECT event_type, entity_type, entity_id, meta_json FROM obs_ui_events ORDER BY id ASC;"
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK, let prepared = stmt else {
            XCTFail("Failed to prepare query: \(String(cString: sqlite3_errmsg(db)))")
            return []
        }
        defer { sqlite3_finalize(prepared) }

        var rows: [UIEventRow] = []
        while sqlite3_step(prepared) == SQLITE_ROW {
            let eventType = sqlite3_column_text(prepared, 0).map { String(cString: $0) } ?? ""
            let entityType = sqlite3_column_text(prepared, 1).map { String(cString: $0) } ?? ""
            let entityId = sqlite3_column_text(prepared, 2).map { String(cString: $0) } ?? ""
            let metaJSON = sqlite3_column_text(prepared, 3).map { String(cString: $0) } ?? ""
            var meta: [String: String] = [:]
            if let data = metaJSON.data(using: .utf8),
               let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
                for (k, v) in obj {
                    meta[k] = "\(v)"
                }
            }
            rows.append(UIEventRow(eventType: eventType, entityType: entityType, entityId: entityId, meta: meta))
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

    private func makeDraft(
        selectedText: String = "mitigate",
        contextSentence: String = "Policies can mitigate urban heat island effects.",
        skill: Skill = .reading
    ) -> SelectionClipDraft {
        SelectionClipDraft(
            selectedText: selectedText,
            contextSentence: contextSentence,
            highlightStart: 13,
            highlightEnd: 21,
            note: "test note",
            meaning: "缓解",
            skill: skill,
            sourceTest: "剑18 Test 1 Passage 1",
            sourceURL: ""
        )
    }

    @MainActor
    func testSaveFailureRollsBackStateRecordsTelemetryAndInvokesOnError() async throws {
        let dbURL = tempDir.appendingPathComponent("save_failure_on_error.db")
        let db = try DatabaseManager(path: dbURL.path)
        let recorder = ObservabilityRecorder(database: db)
        let box = SelectionClipHostBox()
        let controller = box.controller
        controller.observabilityRecorder = recorder

        try executeRawSQL(
            at: dbURL.path,
            sql: """
            CREATE TRIGGER fail_study_clip_insert
            BEFORE INSERT ON study_clips
            BEGIN
                SELECT RAISE(ABORT, 'simulated clip save failure');
            END;
            """
        )

        let draft = makeDraft(skill: .reading)
        var rolledBackText: String?
        var errorMessage: String?

        let accepted = controller.save(
            draft,
            databaseManager: db,
            trigger: "unit_save_trigger",
            onError: { errorMessage = $0 },
            onSaveRollback: { rolledBackText = $0 }
        )
        XCTAssertTrue(accepted)
        XCTAssertEqual(controller.statusMessage, "已收入")
        XCTAssertFalse(controller.isStatusError)

        let settled = await waitUntil { errorMessage != nil && rolledBackText != nil }
        XCTAssertTrue(settled, "Expected save failure rollback and onError callbacks to run")
        XCTAssertEqual(rolledBackText, "mitigate")
        XCTAssertTrue(errorMessage?.contains("simulated clip save failure") == true)
        XCTAssertNil(controller.statusMessage, "onError path must clear optimistic status")
        XCTAssertFalse(controller.isStatusError)
        XCTAssertNil(controller.lastSavedSelectedText)

        // Verify sessionSavedKeys was rolled back.
        controller.present(draft)
        XCTAssertFalse(controller.isActiveDraftClipped)

        _ = await recorder.flushNow()
        let events = try fetchUIEvents(at: dbURL.path)

        let optimistic = try XCTUnwrap(
            events.first(where: { $0.eventType == "optimistic_update" && $0.entityId == "clip_save_failed" })
        )
        XCTAssertEqual(optimistic.entityType, "study_clip")
        XCTAssertEqual(optimistic.meta["action"], "clip_save")
        XCTAssertEqual(optimistic.meta["outcome"], "rolled_back")
        XCTAssertEqual(optimistic.meta["error_category"], "database")
        XCTAssertEqual(optimistic.meta["skill"], "reading")
        XCTAssertEqual(optimistic.meta["trigger"], "unit_save_trigger")
        XCTAssertTrue(optimistic.meta["error"]?.contains("simulated clip save failure") == true)

        let uiError = try XCTUnwrap(
            events.first(where: { $0.eventType == "ui_error" && $0.entityId == "clip_save_failed" })
        )
        XCTAssertEqual(uiError.entityType, "selection_clip")
        XCTAssertEqual(uiError.meta["source_module"], "selection_clip")
        XCTAssertEqual(uiError.meta["source"], "selection_clip")
        XCTAssertEqual(uiError.meta["code"], "clip_save_failed")
        XCTAssertEqual(uiError.meta["skill"], "reading")
        XCTAssertEqual(uiError.meta["trigger"], "unit_save_trigger")
        XCTAssertTrue(uiError.meta["message"]?.contains("simulated clip save failure") == true)
    }

    @MainActor
    func testSaveFailureWithoutOnErrorShowsLocalizedBannerWithoutDuplicateTelemetry() async throws {
        let dbURL = tempDir.appendingPathComponent("save_failure_banner.db")
        let db = try DatabaseManager(path: dbURL.path)
        let recorder = ObservabilityRecorder(database: db)
        let box = SelectionClipHostBox()
        let controller = box.controller
        controller.observabilityRecorder = recorder

        try executeRawSQL(
            at: dbURL.path,
            sql: """
            CREATE TRIGGER fail_study_clip_insert_banner
            BEFORE INSERT ON study_clips
            BEGIN
                SELECT RAISE(ABORT, 'simulated save banner error');
            END;
            """
        )

        let draft = makeDraft(skill: .listening)
        var rolledBack = false

        let accepted = controller.save(
            draft,
            databaseManager: db,
            trigger: "banner_save_trigger",
            onError: nil,
            onSaveRollback: { _ in rolledBack = true }
        )
        XCTAssertTrue(accepted)

        let settled = await waitUntil { rolledBack && controller.isStatusError }
        XCTAssertTrue(settled, "Expected localized error banner on save failure when onError is nil")
        XCTAssertTrue(controller.isStatusError)
        XCTAssertTrue(controller.statusMessage?.hasPrefix("保存词句失败：") == true)
        XCTAssertTrue(controller.statusMessage?.contains("simulated save banner error") == true)

        controller.present(draft)
        XCTAssertFalse(controller.isActiveDraftClipped)

        _ = await recorder.flushNow()
        let events = try fetchUIEvents(at: dbURL.path)
        let uiErrors = events.filter { $0.eventType == "ui_error" }
        XCTAssertEqual(uiErrors.count, 1, "showErrorInternal(..., recordTelemetry: false) must not duplicate ui_error")
        XCTAssertEqual(uiErrors.first?.entityId, "clip_save_failed")
    }

    @MainActor
    func testRemoveFailureRollsBackStateRecordsTelemetryAndInvokesOnError() async throws {
        let dbURL = tempDir.appendingPathComponent("remove_failure_on_error.db")
        let db = try DatabaseManager(path: dbURL.path)
        let recorder = ObservabilityRecorder(database: db)
        let box = SelectionClipHostBox()
        let controller = box.controller
        controller.observabilityRecorder = recorder

        let draft = makeDraft(skill: .writing)
        var saved = false
        XCTAssertTrue(controller.save(draft, databaseManager: db, trigger: "seed_save", onSaved: { saved = true }))
        let seedDone = await waitUntil { saved }
        XCTAssertTrue(seedDone)

        controller.present(draft)
        XCTAssertTrue(controller.isActiveDraftClipped, "Clip should be tracked in sessionSavedKeys before removal")

        try executeRawSQL(
            at: dbURL.path,
            sql: """
            CREATE TRIGGER fail_study_clip_delete
            BEFORE DELETE ON study_clips
            BEGIN
                SELECT RAISE(ABORT, 'simulated clip remove failure');
            END;
            """
        )

        var rolledBackText: String?
        var errorMessage: String?

        let accepted = controller.remove(
            draft,
            databaseManager: db,
            trigger: "unit_remove_trigger",
            onError: { errorMessage = $0 },
            onRemoveRollback: { rolledBackText = $0 }
        )
        XCTAssertTrue(accepted)
        XCTAssertEqual(controller.statusMessage, "已取消收录")
        XCTAssertFalse(controller.isStatusError)

        let settled = await waitUntil { errorMessage != nil && rolledBackText != nil }
        XCTAssertTrue(settled, "Expected remove failure rollback and onError callbacks to run")
        XCTAssertEqual(rolledBackText, "mitigate")
        XCTAssertTrue(errorMessage?.contains("simulated clip remove failure") == true)
        XCTAssertNil(controller.statusMessage, "onError path must clear optimistic status")
        XCTAssertFalse(controller.isStatusError)

        // Verify sessionSavedKeys was restored because wasSaved was true.
        controller.present(draft)
        XCTAssertTrue(controller.isActiveDraftClipped)

        _ = await recorder.flushNow()
        let events = try fetchUIEvents(at: dbURL.path)

        let optimistic = try XCTUnwrap(
            events.first(where: { $0.eventType == "optimistic_update" && $0.entityId == "clip_remove_failed" })
        )
        XCTAssertEqual(optimistic.entityType, "study_clip")
        XCTAssertEqual(optimistic.meta["action"], "clip_remove")
        XCTAssertEqual(optimistic.meta["outcome"], "rolled_back")
        XCTAssertEqual(optimistic.meta["error_category"], "database")
        XCTAssertEqual(optimistic.meta["skill"], "writing")
        XCTAssertEqual(optimistic.meta["trigger"], "unit_remove_trigger")
        XCTAssertTrue(optimistic.meta["error"]?.contains("simulated clip remove failure") == true)

        let uiError = try XCTUnwrap(
            events.first(where: { $0.eventType == "ui_error" && $0.entityId == "clip_remove_failed" })
        )
        XCTAssertEqual(uiError.entityType, "selection_clip")
        XCTAssertEqual(uiError.meta["source_module"], "selection_clip")
        XCTAssertEqual(uiError.meta["source"], "selection_clip")
        XCTAssertEqual(uiError.meta["code"], "clip_remove_failed")
        XCTAssertEqual(uiError.meta["skill"], "writing")
        XCTAssertEqual(uiError.meta["trigger"], "unit_remove_trigger")
        XCTAssertTrue(uiError.meta["message"]?.contains("simulated clip remove failure") == true)
    }

    @MainActor
    func testRemoveFailureWithoutOnErrorShowsLocalizedBannerWithoutDuplicateTelemetry() async throws {
        let dbURL = tempDir.appendingPathComponent("remove_failure_banner.db")
        let db = try DatabaseManager(path: dbURL.path)
        let recorder = ObservabilityRecorder(database: db)
        let box = SelectionClipHostBox()
        let controller = box.controller
        controller.observabilityRecorder = recorder

        let draft = makeDraft(skill: .speaking)
        var saved = false
        XCTAssertTrue(controller.save(draft, databaseManager: db, trigger: "seed_save", onSaved: { saved = true }))
        let seedDone = await waitUntil { saved }
        XCTAssertTrue(seedDone)

        try executeRawSQL(
            at: dbURL.path,
            sql: """
            CREATE TRIGGER fail_study_clip_delete_banner
            BEFORE DELETE ON study_clips
            BEGIN
                SELECT RAISE(ABORT, 'simulated remove banner error');
            END;
            """
        )

        var rolledBack = false
        let accepted = controller.remove(
            draft,
            databaseManager: db,
            trigger: "banner_remove_trigger",
            onError: nil,
            onRemoveRollback: { _ in rolledBack = true }
        )
        XCTAssertTrue(accepted)

        let settled = await waitUntil { rolledBack && controller.isStatusError }
        XCTAssertTrue(settled, "Expected localized error banner on remove failure when onError is nil")
        XCTAssertTrue(controller.isStatusError)
        XCTAssertTrue(controller.statusMessage?.hasPrefix("取消收录失败：") == true)
        XCTAssertTrue(controller.statusMessage?.contains("simulated remove banner error") == true)

        controller.present(draft)
        XCTAssertTrue(controller.isActiveDraftClipped)

        _ = await recorder.flushNow()
        let events = try fetchUIEvents(at: dbURL.path)
        let uiErrors = events.filter { $0.eventType == "ui_error" }
        XCTAssertEqual(uiErrors.count, 1, "showErrorInternal(..., recordTelemetry: false) must not duplicate ui_error")
        XCTAssertEqual(uiErrors.first?.entityId, "clip_remove_failed")
    }

    @MainActor
    func testMutationFailureStillRunsCallbacksAndTelemetryAfterControllerDeallocates() async throws {
        let dbURL = tempDir.appendingPathComponent("dealloc_failure.db")
        let db = try DatabaseManager(path: dbURL.path)
        let recorder = ObservabilityRecorder(database: db)

        try executeRawSQL(
            at: dbURL.path,
            sql: """
            CREATE TRIGGER fail_study_clip_insert_dealloc
            BEFORE INSERT ON study_clips
            BEGIN
                SELECT RAISE(ABORT, 'simulated dealloc save failure');
            END;
            """
        )

        var rolledBackText: String?
        var errorMessage: String?
        weak var weakController: SelectionClipHostController?

        do {
            let box = SelectionClipHostBox()
            let controller = box.controller
            weakController = controller
            controller.observabilityRecorder = recorder

            let accepted = controller.save(
                makeDraft(skill: .reading),
                databaseManager: db,
                trigger: "dealloc_trigger",
                onError: { errorMessage = $0 },
                onSaveRollback: { rolledBackText = $0 }
            )
            XCTAssertTrue(accepted)
        }

        XCTAssertNil(weakController, "Controller should deallocate while queued mutation is in flight")

        let settled = await waitUntil { errorMessage != nil && rolledBackText != nil }
        XCTAssertTrue(settled, "Rollback and onError must still execute when controller deallocated")
        XCTAssertEqual(rolledBackText, "mitigate")
        XCTAssertTrue(errorMessage?.contains("simulated dealloc save failure") == true)

        _ = await recorder.flushNow()
        let events = try fetchUIEvents(at: dbURL.path)
        XCTAssertTrue(events.contains(where: { $0.eventType == "optimistic_update" && $0.entityId == "clip_save_failed" }))
        XCTAssertTrue(events.contains(where: { $0.eventType == "ui_error" && $0.entityId == "clip_save_failed" }))
    }
}
