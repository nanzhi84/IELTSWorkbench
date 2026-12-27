import Foundation
import SQLite3
import XCTest
import IELTSData
import IELTSViews

final class SelectionClipHostControllerTests: XCTestCase {
    private var tempDir: URL!

    override func setUpWithError() throws {
        try super.setUpWithError()
        tempDir = try makeTempDirectory(prefix: "ielts-selection-clip-host-tests")
    }

    private struct UIEventRow {
        let eventType: String
        let entityType: String
        let entityId: String
        let meta: [String: String]
    }

    @MainActor
    private struct FailureTestHarness {
        let dbURL: URL
        let db: DatabaseManager
        let recorder: ObservabilityRecorder
        let box: SelectionClipHostBox
        var controller: SelectionClipHostController { box.controller }
    }

    private enum StudyClipTriggerEvent: String {
        case beforeInsert = "BEFORE INSERT"
        case beforeDelete = "BEFORE DELETE"
    }

    @MainActor
    private func makeHarness(dbName: String) throws -> FailureTestHarness {
        let dbURL = tempDir.appendingPathComponent(dbName)
        let db = try DatabaseManager(path: dbURL.path)
        let recorder = ObservabilityRecorder(database: db)
        let box = SelectionClipHostBox()
        box.controller.observabilityRecorder = recorder
        return FailureTestHarness(dbURL: dbURL, db: db, recorder: recorder, box: box)
    }

    private func installStudyClipAbortTrigger(
        at dbURL: URL, name: String, event: StudyClipTriggerEvent, message: String,
        file: StaticString = #filePath, line: UInt = #line
    ) {
        let escaped = message.replacingOccurrences(of: "'", with: "''")
        let sql = """
        CREATE TRIGGER \(name)
        \(event.rawValue) ON study_clips
        BEGIN
            SELECT RAISE(ABORT, '\(escaped)');
        END;
        """
        IELTSTestSupport.executeRawSQL(at: dbURL.path, sql: sql, file: file, line: line)
    }

    @MainActor
    private func seedSavedDraft(
        _ draft: SelectionClipDraft, using harness: FailureTestHarness,
        file: StaticString = #filePath, line: UInt = #line
    ) async {
        var saved = false
        XCTAssertTrue(
            harness.controller.save(draft, databaseManager: harness.db, trigger: "seed_save", onSaved: { saved = true }),
            file: file, line: line
        )
        let seedDone = await IELTSTestSupport.waitUntil { saved }
        XCTAssertTrue(seedDone, file: file, line: line)
    }

    private func fetchUIEvents(
        at dbPath: String, file: StaticString = #filePath, line: UInt = #line
    ) throws -> [UIEventRow] {
        var handle: OpaquePointer?
        let openRC = sqlite3_open_v2(dbPath, &handle, SQLITE_OPEN_READONLY, nil)
        guard openRC == SQLITE_OK, let db = handle else {
            if let handle { sqlite3_close_v2(handle) }
            XCTFail("Failed to open readonly SQLite db at \(dbPath)", file: file, line: line)
            return []
        }
        defer { sqlite3_close_v2(db) }

        let sql = "SELECT event_type, entity_type, entity_id, meta_json FROM obs_ui_events ORDER BY id ASC;"
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK, let prepared = stmt else {
            XCTFail("Failed to prepare query: \(String(cString: sqlite3_errmsg(db)))", file: file, line: line)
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
    private func assertRollbackFailureTelemetry(
        in harness: FailureTestHarness, entityId: String, action: String,
        skill: String, trigger: String, errorSubstring: String,
        file: StaticString = #filePath, line: UInt = #line
    ) async throws {
        _ = await harness.recorder.flushNow()
        let events = try fetchUIEvents(at: harness.dbURL.path, file: file, line: line)

        let optimistic = try XCTUnwrap(
            events.first(where: { $0.eventType == "optimistic_update" && $0.entityId == entityId }),
            file: file, line: line
        )
        XCTAssertEqual(optimistic.entityType, "study_clip", file: file, line: line)
        XCTAssertEqual(optimistic.meta["action"], action, file: file, line: line)
        XCTAssertEqual(optimistic.meta["outcome"], "rolled_back", file: file, line: line)
        XCTAssertEqual(optimistic.meta["error_category"], "database", file: file, line: line)
        XCTAssertEqual(optimistic.meta["skill"], skill, file: file, line: line)
        XCTAssertEqual(optimistic.meta["trigger"], trigger, file: file, line: line)
        XCTAssertTrue(optimistic.meta["error"]?.contains(errorSubstring) == true, file: file, line: line)

        let uiError = try XCTUnwrap(
            events.first(where: { $0.eventType == "ui_error" && $0.entityId == entityId }),
            file: file, line: line
        )
        XCTAssertEqual(uiError.entityType, "selection_clip", file: file, line: line)
        XCTAssertEqual(uiError.meta["source_module"], "selection_clip", file: file, line: line)
        XCTAssertEqual(uiError.meta["source"], "selection_clip", file: file, line: line)
        XCTAssertEqual(uiError.meta["code"], entityId, file: file, line: line)
        XCTAssertEqual(uiError.meta["skill"], skill, file: file, line: line)
        XCTAssertEqual(uiError.meta["trigger"], trigger, file: file, line: line)
        XCTAssertTrue(uiError.meta["message"]?.contains(errorSubstring) == true, file: file, line: line)
    }

    @MainActor
    private func assertSingleUIErrorTelemetry(
        in harness: FailureTestHarness, entityId: String,
        file: StaticString = #filePath, line: UInt = #line
    ) async throws {
        _ = await harness.recorder.flushNow()
        let events = try fetchUIEvents(at: harness.dbURL.path, file: file, line: line)
        let uiErrors = events.filter { $0.eventType == "ui_error" }
        XCTAssertEqual(
            uiErrors.count, 1,
            "showErrorInternal(..., recordTelemetry: false) must not duplicate ui_error",
            file: file, line: line
        )
        XCTAssertEqual(uiErrors.first?.entityId, entityId, file: file, line: line)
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
        let harness = try makeHarness(dbName: "save_failure_on_error.db")
        installStudyClipAbortTrigger(
            at: harness.dbURL, name: "fail_study_clip_insert",
            event: .beforeInsert, message: "simulated clip save failure"
        )

        let draft = makeDraft(skill: .reading)
        var rolledBackText: String?
        var errorMessage: String?

        let accepted = harness.controller.save(
            draft,
            databaseManager: harness.db,
            trigger: "unit_save_trigger",
            onError: { errorMessage = $0 },
            onSaveRollback: { rolledBackText = $0 }
        )
        XCTAssertTrue(accepted)
        XCTAssertEqual(harness.controller.statusMessage, "已收入")
        XCTAssertFalse(harness.controller.isStatusError)

        let settled = await IELTSTestSupport.waitUntil { errorMessage != nil && rolledBackText != nil }
        XCTAssertTrue(settled, "Expected save failure rollback and onError callbacks to run")
        XCTAssertEqual(rolledBackText, "mitigate")
        XCTAssertTrue(errorMessage?.contains("simulated clip save failure") == true)
        XCTAssertNil(harness.controller.statusMessage, "onError path must clear optimistic status")
        XCTAssertFalse(harness.controller.isStatusError)
        XCTAssertNil(harness.controller.lastSavedSelectedText)

        // Verify sessionSavedKeys was rolled back.
        harness.controller.present(draft)
        XCTAssertFalse(harness.controller.isActiveDraftClipped)

        try await assertRollbackFailureTelemetry(
            in: harness, entityId: "clip_save_failed", action: "clip_save",
            skill: "reading", trigger: "unit_save_trigger", errorSubstring: "simulated clip save failure"
        )
    }

    @MainActor
    func testSaveFailureWithoutOnErrorShowsLocalizedBannerWithoutDuplicateTelemetry() async throws {
        let harness = try makeHarness(dbName: "save_failure_banner.db")
        installStudyClipAbortTrigger(
            at: harness.dbURL, name: "fail_study_clip_insert_banner",
            event: .beforeInsert, message: "simulated save banner error"
        )

        let draft = makeDraft(skill: .listening)
        var rolledBack = false

        let accepted = harness.controller.save(
            draft,
            databaseManager: harness.db,
            trigger: "banner_save_trigger",
            onError: nil,
            onSaveRollback: { _ in rolledBack = true }
        )
        XCTAssertTrue(accepted)

        let settled = await IELTSTestSupport.waitUntil { rolledBack && harness.controller.isStatusError }
        XCTAssertTrue(settled, "Expected localized error banner on save failure when onError is nil")
        XCTAssertTrue(harness.controller.isStatusError)
        XCTAssertTrue(harness.controller.statusMessage?.hasPrefix("保存词句失败：") == true)
        XCTAssertTrue(harness.controller.statusMessage?.contains("simulated save banner error") == true)

        harness.controller.present(draft)
        XCTAssertFalse(harness.controller.isActiveDraftClipped)

        try await assertSingleUIErrorTelemetry(in: harness, entityId: "clip_save_failed")
    }

    @MainActor
    func testRemoveFailureRollsBackStateRecordsTelemetryAndInvokesOnError() async throws {
        let harness = try makeHarness(dbName: "remove_failure_on_error.db")
        let draft = makeDraft(skill: .writing)
        await seedSavedDraft(draft, using: harness)

        harness.controller.present(draft)
        XCTAssertTrue(harness.controller.isActiveDraftClipped, "Clip should be tracked in sessionSavedKeys before removal")

        installStudyClipAbortTrigger(
            at: harness.dbURL, name: "fail_study_clip_delete",
            event: .beforeDelete, message: "simulated clip remove failure"
        )

        var rolledBackText: String?
        var errorMessage: String?

        let accepted = harness.controller.remove(
            draft,
            databaseManager: harness.db,
            trigger: "unit_remove_trigger",
            onError: { errorMessage = $0 },
            onRemoveRollback: { rolledBackText = $0 }
        )
        XCTAssertTrue(accepted)
        XCTAssertEqual(harness.controller.statusMessage, "已取消收录")
        XCTAssertFalse(harness.controller.isStatusError)

        let settled = await IELTSTestSupport.waitUntil { errorMessage != nil && rolledBackText != nil }
        XCTAssertTrue(settled, "Expected remove failure rollback and onError callbacks to run")
        XCTAssertEqual(rolledBackText, "mitigate")
        XCTAssertTrue(errorMessage?.contains("simulated clip remove failure") == true)
        XCTAssertNil(harness.controller.statusMessage, "onError path must clear optimistic status")
        XCTAssertFalse(harness.controller.isStatusError)

        // Verify sessionSavedKeys was restored because wasSaved was true.
        harness.controller.present(draft)
        XCTAssertTrue(harness.controller.isActiveDraftClipped)

        try await assertRollbackFailureTelemetry(
            in: harness, entityId: "clip_remove_failed", action: "clip_remove",
            skill: "writing", trigger: "unit_remove_trigger", errorSubstring: "simulated clip remove failure"
        )
    }

    @MainActor
    func testRemoveFailureWithoutOnErrorShowsLocalizedBannerWithoutDuplicateTelemetry() async throws {
        let harness = try makeHarness(dbName: "remove_failure_banner.db")
        let draft = makeDraft(skill: .speaking)
        await seedSavedDraft(draft, using: harness)

        installStudyClipAbortTrigger(
            at: harness.dbURL, name: "fail_study_clip_delete_banner",
            event: .beforeDelete, message: "simulated remove banner error"
        )

        var rolledBack = false
        let accepted = harness.controller.remove(
            draft,
            databaseManager: harness.db,
            trigger: "banner_remove_trigger",
            onError: nil,
            onRemoveRollback: { _ in rolledBack = true }
        )
        XCTAssertTrue(accepted)

        let settled = await IELTSTestSupport.waitUntil { rolledBack && harness.controller.isStatusError }
        XCTAssertTrue(settled, "Expected localized error banner on remove failure when onError is nil")
        XCTAssertTrue(harness.controller.isStatusError)
        XCTAssertTrue(harness.controller.statusMessage?.hasPrefix("取消收录失败：") == true)
        XCTAssertTrue(harness.controller.statusMessage?.contains("simulated remove banner error") == true)

        harness.controller.present(draft)
        XCTAssertTrue(harness.controller.isActiveDraftClipped)

        try await assertSingleUIErrorTelemetry(in: harness, entityId: "clip_remove_failed")
    }

    @MainActor
    func testMutationFailureStillRunsCallbacksAndTelemetryAfterControllerDeallocates() async throws {
        let dbURL = tempDir.appendingPathComponent("dealloc_failure.db")
        let db = try DatabaseManager(path: dbURL.path)
        let recorder = ObservabilityRecorder(database: db)

        IELTSTestSupport.executeRawSQL(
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

        let settled = await IELTSTestSupport.waitUntil { errorMessage != nil && rolledBackText != nil }
        XCTAssertTrue(settled, "Rollback and onError must still execute when controller deallocated")
        XCTAssertEqual(rolledBackText, "mitigate")
        XCTAssertTrue(errorMessage?.contains("simulated dealloc save failure") == true)

        _ = await recorder.flushNow()
        let events = try fetchUIEvents(at: dbURL.path)
        XCTAssertTrue(events.contains(where: { $0.eventType == "optimistic_update" && $0.entityId == "clip_save_failed" }))
        XCTAssertTrue(events.contains(where: { $0.eventType == "ui_error" && $0.entityId == "clip_save_failed" }))
    }
}
