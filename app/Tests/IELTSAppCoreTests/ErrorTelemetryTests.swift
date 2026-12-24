import Foundation
import SQLite3
import XCTest
import IELTSData

final class ErrorTelemetryTests: XCTestCase {
    private var tempDir: URL!

    override func setUpWithError() throws {
        try super.setUpWithError()
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("ielts-error-telemetry-tests-\(UUID().uuidString)", isDirectory: true)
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

    private func decodeMeta(_ metaJSON: String?) throws -> [String: String] {
        let data = try XCTUnwrap(metaJSON?.data(using: .utf8))
        return try JSONDecoder().decode([String: String].self, from: data)
    }

    func testRecordErrorExtractsErrorMetadataSanitizesFieldsAndMapsLogCategories() async throws {
        let dbURL = tempDir.appendingPathComponent("error_meta.db")
        let db = try DatabaseManager(path: dbURL.path)
        let recorder = ObservabilityRecorder(
            database: db,
            sessionId: "sess-error-meta",
            flushBatchSize: 50,
            flushIntervalSeconds: 60.0
        )

        // Verify ObsErrorCategory -> logCategory mapping.
        XCTAssertEqual(ObsErrorCategory.database.logCategory, "database")
        XCTAssertEqual(ObsErrorCategory.network.logCategory, "web")
        XCTAssertEqual(ObsErrorCategory.auth.logCategory, "web")
        XCTAssertEqual(ObsErrorCategory.capture.logCategory, "capture")
        XCTAssertEqual(ObsErrorCategory.audio.logCategory, "audio")
        XCTAssertEqual(ObsErrorCategory.media.logCategory, "media")
        XCTAssertEqual(ObsErrorCategory.storage.logCategory, "storage")
        XCTAssertEqual(ObsErrorCategory.validation.logCategory, "validation")
        XCTAssertEqual(ObsErrorCategory.optimisticRollback.logCategory, "optimistic_rollback")
        XCTAssertEqual(ObsErrorCategory.unknown.logCategory, "app")

        // 1. NSError with domain + numeric code + secrets/PII in message, operation, and extra.
        let nsErr = NSError(
            domain: NSURLErrorDomain,
            code: NSURLErrorTimedOut,
            userInfo: [NSLocalizedDescriptionKey: "Request failed for user@example.com with token=super_secret_123"]
        )
        recorder.recordError(
            category: .network,
            source: "koolearn_web",
            operation: "fetch_page?token=op_secret_999",
            code: "timeout",
            error: nsErr,
            extra: [
                "api_key": "raw_api_key_value",
                "url": "https://ielts.koolearn.com/api/test?token=url_secret&page=2",
                "detail": "Bearer bearer_secret_xyz",
            ]
        )

        // 2. DatabaseError with sqliteExtendedCode.
        let dbErr = DatabaseError.executionFailed(
            sql: "INSERT INTO study_clips VALUES (?)",
            message: "database is locked",
            extendedCode: SQLITE_BUSY
        )
        recorder.recordError(
            category: .database,
            source: "database_manager",
            operation: "insert_study_clip",
            code: "sqlite_busy",
            error: dbErr
        )

        let flushed = await recorder.flushNow()
        XCTAssertTrue(flushed)

        let events = try db.fetchObservabilityEvents(
            sessionID: "sess-error-meta",
            eventType: ObsUIEventType.uiError.rawValue,
            limit: 20
        )
        XCTAssertEqual(events.count, 2)

        let netEvent = try XCTUnwrap(events.first { $0.entity_type == "koolearn_web" })
        let netMeta = try decodeMeta(netEvent.meta_json)
        XCTAssertEqual(netMeta["category"], ObsErrorCategory.network.rawValue)
        XCTAssertEqual(netMeta["source"], "koolearn_web")
        XCTAssertEqual(netMeta["code"], "timeout")
        XCTAssertEqual(netMeta["error_domain"], NSURLErrorDomain)
        XCTAssertEqual(netMeta["error_code"], "\(NSURLErrorTimedOut)")
        XCTAssertFalse((netMeta["message"] ?? "").contains("super_secret_123"))
        XCTAssertFalse((netMeta["message"] ?? "").contains("user@example.com"))
        XCTAssertFalse((netMeta["operation"] ?? "").contains("op_secret_999"))
        XCTAssertEqual(netMeta["api_key"], "[REDACTED]")
        XCTAssertFalse((netMeta["url"] ?? "").contains("url_secret"))
        XCTAssertFalse((netMeta["detail"] ?? "").contains("bearer_secret_xyz"))

        let dbEvent = try XCTUnwrap(events.first { $0.entity_type == "database_manager" })
        let dbMeta = try decodeMeta(dbEvent.meta_json)
        XCTAssertEqual(dbMeta["category"], ObsErrorCategory.database.rawValue)
        XCTAssertEqual(dbMeta["sqlite_extended_code"], "\(SQLITE_BUSY)")
        XCTAssertNotNil(dbMeta["error_domain"])
        XCTAssertNotNil(dbMeta["error_code"])
    }

    func testUXTelemetryCountsErrorsAndRecoveriesSeparatelyWithoutDoubleCounting() async throws {
        let dbURL = tempDir.appendingPathComponent("ux_counts.db")
        let db = try DatabaseManager(path: dbURL.path)
        let recorder = ObservabilityRecorder(
            database: db,
            sessionId: "sess-ux-counts",
            flushBatchSize: 50,
            flushIntervalSeconds: 60.0
        )

        recorder.recordError(
            category: .media,
            source: "audio_player",
            operation: "load_audio",
            code: "file_missing",
            message: "Audio file missing"
        )
        recorder.recordRecovery(
            category: .media,
            source: "audio_player",
            action: .fallback,
            operation: "load_audio",
            code: "file_missing",
            message: "Switched to fallback"
        )
        // A standalone recovery without a corresponding error must NOT increment error_by_category.
        recorder.recordRecovery(
            category: .database,
            source: "clips_browse",
            action: .retry,
            operation: "load_clips",
            code: "load_failed",
            message: "User clicked retry"
        )

        let flushed = await recorder.flushNow()
        XCTAssertTrue(flushed)

        let summary = try db.fetchObservabilitySummary(sessionID: "sess-ux-counts")
        let ux = summary.ux_telemetry
        XCTAssertEqual(ux.error_by_category["media"], 1, "1 .uiError + 1 .errorRecovery must count as 1 error, not 2")
        XCTAssertNil(ux.error_by_category["database"], "Standalone .errorRecovery must not increment error_by_category")
        XCTAssertEqual(ux.recovery_by_action["fallback"], 1)
        XCTAssertEqual(ux.recovery_by_action["retry"], 1)
    }

    func testRawUIErrorWithoutCategoryOrWithInvalidCategoryAggregatesUnderUnknown() async throws {
        let dbURL = tempDir.appendingPathComponent("raw_unknown.db")
        let db = try DatabaseManager(path: dbURL.path)
        let recorder = ObservabilityRecorder(
            database: db,
            sessionId: "sess-raw-unknown",
            flushBatchSize: 50,
            flushIntervalSeconds: 60.0
        )

        // Raw .uiError with no category key.
        recorder.recordUIEvent(
            type: .uiError,
            entityType: "legacy_surface",
            entityId: "legacy_err",
            meta: ["source": "legacy_surface", "message": "Legacy failure without category"]
        )
        // Raw .uiError with non-canonical category value.
        recorder.recordUIEvent(
            type: .uiError,
            entityType: "custom_widget",
            entityId: "bad_cat",
            meta: ["category": "not_a_real_category", "message": "Invalid category value"]
        )

        let flushed = await recorder.flushNow()
        XCTAssertTrue(flushed)

        let summary = try db.fetchObservabilitySummary(sessionID: "sess-raw-unknown")
        let byCategory = summary.ux_telemetry.error_by_category
        XCTAssertEqual(byCategory["unknown"], 2)
        XCTAssertNil(byCategory["legacy_surface"], "Must never fall back to entity_type")
        XCTAssertNil(byCategory["custom_widget"], "Must never fall back to entity_type")
        XCTAssertNil(byCategory["not_a_real_category"], "Must normalize unknown categories to 'unknown'")
    }

    func testDatabaseManagerOnErrorHookDeduplicationAndFlushRecursionGuard() async throws {
        let dbURL = tempDir.appendingPathComponent("db_hook.db")
        let db = try DatabaseManager(path: dbURL.path)
        let recorder = ObservabilityRecorder(
            database: db,
            sessionId: "sess-db-hook",
            flushBatchSize: 50,
            flushIntervalSeconds: 60.0
        )
        db.attachObservabilityRecorder(recorder)

        // Trigger a real database failure on a read-only handle that shares the onError hook,
        // and verify identical errors are deduplicated while distinct errors are recorded.
        let roDB = try DatabaseManager(path: dbURL.path, readOnly: true)
        roDB.attachObservabilityRecorder(recorder)

        // Repeated identical read-only write errors within the dedup window -> 1 persisted row.
        for _ in 0..<3 {
            XCTAssertThrowsError(try roDB.updateStudyClipNote(id: 1, note: "fail"))
        }

        // Trigger a distinct error on the writable DB via direct recordError + verify dedup.
        recorder.recordError(
            category: .database,
            source: "database_manager",
            operation: "custom_query",
            code: "query_err",
            message: "Distinct DB failure"
        )
        recorder.recordError(
            category: .database,
            source: "database_manager",
            operation: "custom_query",
            code: "query_err",
            message: "Distinct DB failure"
        )

        let flushed = await recorder.flushNow()
        XCTAssertTrue(flushed)

        let events = try db.fetchObservabilityEvents(
            sessionID: "sess-db-hook",
            eventType: ObsUIEventType.uiError.rawValue,
            limit: 50
        )
        let dbHookEvents = events.filter { $0.entity_type == "database_manager" }
        XCTAssertEqual(dbHookEvents.count, 2, "Expected 1 deduplicated read-only DB error + 1 deduplicated custom DB error")

        // Verify flush recursion guard: a recorder backed by a read-only DB fails to flush,
        // must log + recordRecentError without recursing or crashing.
        let roRecorder = ObservabilityRecorder(
            database: roDB,
            sessionId: "sess-ro-flush",
            flushBatchSize: 50,
            flushIntervalSeconds: 60.0
        )
        roDB.attachObservabilityRecorder(roRecorder)
        roRecorder.recordError(
            category: .network,
            source: "koolearn_web",
            operation: "load_page",
            code: "net_err",
            message: "Trigger flush against read-only DB"
        )
        let roFlushed = await roRecorder.flushNow()
        XCTAssertFalse(roFlushed, "Flush to read-only DB should fail cleanly")
        let recentErrors = roRecorder.recentErrorEvents(limit: 20)
        XCTAssertTrue(
            recentErrors.contains { $0.source == "observability_recorder" && $0.code == "flush_failed" },
            "Flush failure should be recorded in recentErrors without recursive uiError enqueue"
        )
    }

    func testSLOReportErrorRateIncludesDataAndWebErrorsAndExcludesRecoveries() async throws {
        let dbURL = tempDir.appendingPathComponent("slo_error_rate.db")
        let db = try DatabaseManager(path: dbURL.path)
        let recorder = ObservabilityRecorder(
            database: db,
            sessionId: "sess-slo-rate",
            flushBatchSize: 50,
            flushIntervalSeconds: 60.0
        )

        // 2 normal events + 1 Data error + 1 Web error + 2 recoveries = 6 total UI events, 2 .uiError events.
        recorder.recordUIEvent(type: .tabSwitch, entityType: "tab", entityId: "dashboard")
        recorder.recordUIEvent(type: .tabSwitch, entityType: "tab", entityId: "practice")
        recorder.recordError(
            category: .database,
            source: "database_manager",
            operation: "fetch_dashboard",
            code: "sqlite_busy",
            message: "SQLITE_BUSY"
        )
        recorder.recordError(
            category: .network,
            source: "koolearn_media_downloader",
            operation: "download_media",
            code: "http_502",
            message: "Bad Gateway"
        )
        recorder.recordRecovery(
            category: .database,
            source: "database_manager",
            action: .retry,
            operation: "fetch_dashboard",
            code: "sqlite_busy"
        )
        recorder.recordRecovery(
            category: .network,
            source: "koolearn_media_downloader",
            action: .fallback,
            operation: "download_media",
            code: "http_502"
        )

        let flushed = await recorder.flushNow()
        XCTAssertTrue(flushed)

        let slo = try db.fetchSLOReport(sinceTS: nil, untilTS: nil, sessionID: "sess-slo-rate")
        // 2 .uiError / 6 total events = 0.3333
        XCTAssertEqual(slo.error_rate, 0.3333, accuracy: 0.001)
    }
}
