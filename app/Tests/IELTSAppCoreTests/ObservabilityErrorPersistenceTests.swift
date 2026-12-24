import Foundation
import SQLite3
import XCTest
import IELTSData
import IELTSViews
import IELTSWeb

final class ObservabilityErrorPersistenceTests: XCTestCase {
    private var tempDir: URL!

    override func setUpWithError() throws {
        try super.setUpWithError()
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("ielts-obs-error-persistence-\(UUID().uuidString)", isDirectory: true)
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

    private func makeDBAndRecorder(name: String) throws -> (DatabaseManager, ObservabilityRecorder, URL) {
        let dbURL = tempDir.appendingPathComponent("\(name).db")
        let db = try DatabaseManager(path: dbURL.path)
        let recorder = ObservabilityRecorder(
            database: db,
            sessionId: "sess-\(name)",
            flushBatchSize: 100,
            flushIntervalSeconds: 60.0
        )
        return (db, recorder, dbURL)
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

    func testKoolearnWebViewRecordFailureRunPersistsRawSnapshotSaveError() async throws {
        let (db, recorder, dbURL) = try makeDBAndRecorder(name: "web_raw_snap_fail")
        try executeRawSQL(
            at: dbURL.path,
            sql: """
            CREATE TRIGGER fail_raw_captures_insert
            BEFORE INSERT ON raw_captures
            BEGIN
                SELECT RAISE(ABORT, 'simulated raw_captures disk full token=secret123');
            END;
            """
        )

        let runId = "run-raw-fail-001"
        let sourceURL = "https://ielts.koolearn.com/practice/123?token=supersecret"
        KoolearnWebController.persistFailureRawSnapshotAndRecordRun(
            db: db,
            recorder: recorder,
            rawData: Data(#"{"broken":true}"#.utf8),
            runId: runId,
            sourceUrl: sourceURL,
            pageKind: "listening",
            rawTitle: "Test Page",
            rawSkillHint: "listening",
            baseDetail: "Initial parse failure",
            makeDraft: { rawId, detailOverride in
                ObsCaptureRunDraft(
                    runId: runId,
                    sourceUrl: sourceURL,
                    pageKind: "listening",
                    captureFingerprint: "fp-raw-fail",
                    outcome: .parseError,
                    errorCode: "invalid_json",
                    errorDetail: detailOverride,
                    rawCaptureId: rawId
                )
            }
        )

        _ = await recorder.flushNow()

        let uiErrors = try db.fetchObservabilityEvents(sessionID: recorder.sessionId, eventType: ObsUIEventType.uiError.rawValue)
        XCTAssertTrue(
            uiErrors.contains { $0.entity_type == "capture_web" && $0.entity_id == "raw_snapshot_save_failed" },
            "Expected persisted raw_snapshot_save_failed ui_error in obs_ui_events"
        )
        XCTAssertFalse(
            uiErrors.contains { ($0.meta_json ?? "").contains("supersecret") || ($0.meta_json ?? "").contains("secret123") },
            "Sanitizer must redact secrets before persistence"
        )

        let audit = try db.fetchCaptureAuditReport(limit: 20, sessionID: recorder.sessionId)
        let run = try XCTUnwrap(audit.issues.first { $0.run_id == runId })
        XCTAssertNil(run.raw_capture_id)
        XCTAssertTrue((run.error_detail ?? "").contains("Initial parse failure"))
        XCTAssertTrue((run.error_detail ?? "").contains("[raw_snapshot_save_failed:"))

        let summary = try db.fetchObservabilitySummary(sessionID: recorder.sessionId)
        XCTAssertGreaterThanOrEqual(summary.ui_events.by_event_type[ObsUIEventType.uiError.rawValue, default: 0], 1)
        XCTAssertTrue(recorder.recentErrorEvents().contains { $0.code == "raw_snapshot_save_failed" })
    }

    func testCaptureSheetLookupActiveMatchAndPersistAndAuditErrors() async throws {
        let (db, recorder, dbURL) = try makeDBAndRecorder(name: "capture_sheet_errors")

        // 1. Trigger saveRaw failure + forwarded priorRichnessLookupError in persistAndAuditDraft.
        try executeRawSQL(
            at: dbURL.path,
            sql: """
            CREATE TRIGGER fail_raw_captures_sheet
            BEFORE INSERT ON raw_captures
            BEGIN
                SELECT RAISE(ABORT, 'simulated raw capture write error');
            END;
            """
        )

        let writingDraft = CaptureDraft.writing(CapturedWritingDraft(
            taskType: .task2,
            testName: "剑18 Test 1 Task 2",
            promptText: "Discuss both views.",
            essayText: "This is a sample IELTS essay body for error telemetry verification.",
            wordCount: 11,
            captureFingerprint: "fp-writing-err-1",
            sourceUrl: "https://ielts.koolearn.com/writing/1"
        ))
        let runCtx = CaptureRunContext(
            runId: "run-sheet-err-001",
            sourceUrl: "https://ielts.koolearn.com/writing/1",
            pageKind: "writing",
            captureFingerprint: "fp-writing-err-1",
            rawPayloadData: Data(#"{"essay":"sample"}"#.utf8)
        )

        let saveResult = await CaptureSheetView.persistAndAuditDraft(
            writingDraft,
            databaseManager: db,
            mediaFailedCount: 1,
            priorRichnessLookupError: "SQLite busy during prior richness check",
            runContext: runCtx,
            observabilityRecorder: recorder
        )
        if case .failure(let err) = saveResult {
            XCTFail("Expected writing draft save to succeed while diagnostic raw snapshot fails: \(err)")
        }

        // 2. Trigger lookupActivePersistedMatch failure by dropping writing_submissions.
        try executeRawSQL(at: dbURL.path, sql: "DROP TABLE writing_submissions;")
        let match = CaptureSheetView.lookupActivePersistedMatch(
            for: writingDraft,
            fingerprint: "fp-writing-err-1",
            db: db,
            kind: "Writing",
            observabilityRecorder: recorder
        )
        XCTAssertNil(match)

        _ = await recorder.flushNow()

        let uiErrors = try db.fetchObservabilityEvents(sessionID: recorder.sessionId, eventType: ObsUIEventType.uiError.rawValue)
        let errorIds = Set(uiErrors.compactMap(\.entity_id))
        XCTAssertTrue(errorIds.contains("raw_snapshot_save_failed"))
        XCTAssertTrue(errorIds.contains("db_richness_lookup_failed"))
        XCTAssertTrue(errorIds.contains("canonical_lookup_failed"))

        let audit = try db.fetchCaptureAuditReport(limit: 20, sessionID: recorder.sessionId)
        let run = try XCTUnwrap(audit.issues.first { $0.run_id == "run-sheet-err-001" })
        let anomalies = run.anomalies_json ?? ""
        XCTAssertTrue(anomalies.contains("raw_snapshot_save_failed"), "Expected raw_snapshot_save_failed anomaly in \(anomalies)")
        XCTAssertTrue(anomalies.contains("db_richness_lookup_failed"), "Expected db_richness_lookup_failed anomaly in \(anomalies)")
    }

    @MainActor
    func testSpeakingAutoSaveFailureAndPostSaveDegradedReads() async throws {
        let (db, recorder, dbURL) = try makeDBAndRecorder(name: "speaking_autosave_err")
        let speakingDraft = CapturedSpeakingDraft(
            topicTitle: "Hometown",
            partScope: "part1",
            questions: [
                CapturedSpeakingQuestionDraft(
                    part: 1,
                    turnOrder: 1,
                    examinerQuestion: "Where is your hometown?",
                    userAudioUrl: "https://media.koolearn.com/u1.mp3"
                )
            ],
            captureFingerprint: "fp-speaking-err-1",
            sourceUrl: "https://ielts.koolearn.com/speaking/1"
        )

        // 1. Trigger speaking auto-save failure via abort trigger on speaking_sessions.
        try executeRawSQL(
            at: dbURL.path,
            sql: """
            CREATE TRIGGER fail_speaking_insert
            BEFORE INSERT ON speaking_sessions
            BEGIN
                SELECT RAISE(ABORT, 'simulated speaking write failure');
            END;
            """
        )

        let coordinator = PracticeAutoCaptureCoordinator()
        let failExpectation = expectation(description: "onSpeakingAutoSaveFailed called")
        coordinator.configure(
            webController: nil,
            databaseManager: db,
            observabilityRecorder: recorder,
            isActive: true,
            isPresentingSheet: false,
            onPresentDraft: { _, _, _ in },
            onSpeakingAutoSaved: { _, _, _, _, _ in XCTFail("Should not succeed when insert trigger aborts") },
            onSpeakingAutoSaveFailed: { msg in
                XCTAssertTrue(msg.contains("自动保存口语录音失败"))
                failExpectation.fulfill()
            },
            onPendingCountChanged: { _ in }
        )
        coordinator.handleAutoCaptureDetected(
            draft: .speaking(speakingDraft),
            fingerprint: speakingDraft.captureFingerprint,
            runContext: CaptureRunContext(
                runId: "run-speaking-fail-1",
                sourceUrl: speakingDraft.sourceUrl,
                pageKind: "speaking",
                captureFingerprint: speakingDraft.captureFingerprint
            )
        )
        await fulfillment(of: [failExpectation], timeout: 5.0)

        // 2. Trigger post-save degraded reads on speaking_sessions & speaking_turns.
        try executeRawSQL(at: dbURL.path, sql: "DROP TABLE speaking_turns; DROP TABLE speaking_sessions;")
        let fallbackCounts = PracticeAutoCaptureCoordinator.resolvePostSaveSpeakingCounts(
            db: db,
            sessionId: 42,
            fallback: speakingDraft,
            observabilityRecorder: recorder
        )
        XCTAssertEqual(fallbackCounts.title, "Hometown")
        XCTAssertEqual(fallbackCounts.recorded, 1)
        XCTAssertEqual(fallbackCounts.total, 1)

        _ = await recorder.flushNow()

        let uiErrors = try db.fetchObservabilityEvents(sessionID: recorder.sessionId, eventType: ObsUIEventType.uiError.rawValue)
        let codes = Set(uiErrors.compactMap(\.entity_id))
        XCTAssertTrue(codes.contains("speaking_auto_save_failed"))
        XCTAssertTrue(codes.contains("post_save_session_read_failed"))
        XCTAssertTrue(codes.contains("post_save_turns_read_failed"))
    }

    func testReviewVerificationAudioHashAndTakeLookupAndSpeakingReviewFailures() async throws {
        let (db, recorder, dbURL) = try makeDBAndRecorder(name: "review_audio_errors")

        // 1. Missing .m4a file triggers audio_hash_read_failed in obs_audio_events + obs_ui_events.
        let missingURL = tempDir.appendingPathComponent("missing-take.m4a")
        let data = ReviewVerificationSessionModel.readAudioDataForHash(
            at: missingURL,
            drillId: 101,
            turnId: 202,
            speakingSessionId: 303,
            runId: "run-hash-1",
            recorder: recorder
        )
        XCTAssertNil(data)

        // 2. Drop speaking_audio_takes to force SQLite failures in both ReviewVerificationSessionModel and SpeakingReviewView.
        try executeRawSQL(at: dbURL.path, sql: "DROP TABLE speaking_audio_takes;")

        let takeId = ReviewVerificationSessionModel.lookupLatestAudioTakeId(
            db: db,
            turnId: 202,
            drillId: 101,
            recorder: recorder
        )
        XCTAssertNil(takeId)

        let drillTakes = ReviewVerificationSessionModel.loadActiveDrillSpeakingAudioTakes(
            db: db,
            sessionId: 303,
            recorder: recorder
        )
        XCTAssertTrue(drillTakes.isEmpty)

        let takes = SpeakingReviewAudioTakeLoader.loadActiveSpeakingAudioTakes(
            db: db,
            sessionId: 303,
            observabilityRecorder: recorder
        )
        XCTAssertTrue(takes.isEmpty)

        _ = await recorder.flushNow()

        let audioEvents = try db.fetchObservabilityAudioEvents(sessionID: recorder.sessionId, action: ObsAudioEventAction.loadError.rawValue)
        XCTAssertTrue(
            audioEvents.contains { $0.end_reason == "audio_hash_read_failed" && $0.review_drill_id == 101 },
            "Expected load_error audio event for audio_hash_read_failed"
        )

        let uiErrors = try db.fetchObservabilityEvents(sessionID: recorder.sessionId, eventType: ObsUIEventType.uiError.rawValue)
        let codes = Set(uiErrors.compactMap(\.entity_id))
        XCTAssertTrue(codes.contains("audio_hash_read_failed"))
        XCTAssertTrue(codes.contains("audio_take_id_lookup_failed"))
        XCTAssertTrue(codes.contains("speaking_audio_takes_load_failed"))
    }

    func testAttachmentStoreCorruptedIndexAndLockErrorPersistUIErrors() async throws {
        let (db, recorder, _) = try makeDBAndRecorder(name: "attachment_store_errors")
        let store = db.attachmentStore
        let fm = FileManager.default
        try fm.createDirectory(at: store.attachmentsDirectoryURL, withIntermediateDirectories: true)

        // 1. Corrupt media_url_index.json and trigger lookup.
        let indexURL = store.attachmentsDirectoryURL.appendingPathComponent("media_url_index.json", isDirectory: false)
        try Data("{not-valid-json".utf8).write(to: indexURL)
        let cached = store.cachedRelativePath(forRemoteURL: "https://media.koolearn.com/audio/part1.mp3")
        XCTAssertNil(cached)

        // 2. Replace .media_url_index.lock with a directory to force open() lock failure (EISDIR).
        let lockURL = store.attachmentsDirectoryURL.appendingPathComponent(".media_url_index.lock", isDirectory: false)
        try? fm.removeItem(at: lockURL)
        try fm.createDirectory(at: lockURL, withIntermediateDirectories: true)
        try Data("{}".utf8).write(to: indexURL)
        let lastAccessed = store.cachedMediaLastAccessedAt(forRemoteURL: "https://media.koolearn.com/audio/part1.mp3")
        XCTAssertNil(lastAccessed)

        _ = await recorder.flushNow()

        let uiErrors = try db.fetchObservabilityEvents(sessionID: recorder.sessionId, eventType: ObsUIEventType.uiError.rawValue)
        let attachmentErrors = uiErrors.filter { $0.entity_type == "attachment_store" }
        let codes = Set(attachmentErrors.compactMap(\.entity_id))
        XCTAssertTrue(codes.contains("media_index_corrupted"), "Expected media_index_corrupted ui_error, got \(codes)")
        XCTAssertTrue(codes.contains("media_index_lock_failed"), "Expected media_index_lock_failed ui_error, got \(codes)")

        let summary = try db.fetchObservabilitySummary(sessionID: recorder.sessionId)
        XCTAssertGreaterThanOrEqual(summary.ui_events.by_event_type[ObsUIEventType.uiError.rawValue, default: 0], 2)
        XCTAssertTrue(recorder.recentErrorEvents().contains { $0.source == "attachment_store" && $0.code == "media_index_corrupted" })
    }
}
