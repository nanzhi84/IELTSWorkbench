import Foundation
import XCTest
import IELTSData

final class CLIFailureObservabilityTests: XCTestCase {
    private var tempDir: URL!

    override func setUpWithError() throws {
        try super.setUpWithError()
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("ielts-cli-failure-obs-tests-\(UUID().uuidString)", isDirectory: true)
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

    private func decodeMetaDict(_ raw: String?) -> [String: Any] {
        guard let raw, let data = raw.data(using: .utf8),
              let obj = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
        else { return [:] }
        return obj
    }

    func testObsLogCLILoggerIsAccessible() {
        ObsLog.cli.info("CLIFailureObservabilityTests verifying ObsLog.cli logger")
    }

    func testWritableCommandFailurePersistsUIErrorAndAggregatesInObsSummary() throws {
        let dbURL = tempDir.appendingPathComponent("writable_cli_failure.db")
        let db = try DatabaseManager(path: dbURL.path)

        let persisted = ObsCLIFailureTelemetry.recordFailure(
            db: db,
            subcommand: "review-drills-grade",
            category: .validation,
            errorType: "invalid_argument",
            errorMessage: "Drill ID 99999 not found",
            entityType: "cli",
            entityId: "review-drills-grade",
            durationMs: 42
        )
        XCTAssertTrue(persisted, "Expected writable DatabaseManager to persist CLI ui_error event")

        let events = try db.fetchObservabilityEvents(eventType: ObsUIEventType.uiError.rawValue, source: "cli", limit: 20)
        XCTAssertEqual(events.count, 1)
        let row = try XCTUnwrap(events.first)
        XCTAssertEqual(row.event_type, ObsUIEventType.uiError.rawValue)
        XCTAssertEqual(row.source, "cli")
        XCTAssertEqual(row.surface, "cli")
        XCTAssertEqual(row.control_id, "review-drills-grade")
        XCTAssertEqual(row.entity_type, "cli")
        XCTAssertEqual(row.entity_id, "review-drills-grade")
        XCTAssertEqual(row.duration_ms, 42)
        XCTAssertTrue(row.session_id.hasPrefix("cli-"))

        let meta = decodeMetaDict(row.meta_json)
        XCTAssertEqual(meta["category"] as? String, ObsErrorCategory.validation.rawValue)
        XCTAssertEqual(meta["source"] as? String, "cli")
        XCTAssertEqual(meta["subcommand"] as? String, "review-drills-grade")
        XCTAssertEqual(meta["error_type"] as? String, "invalid_argument")
        XCTAssertEqual(meta["error_summary"] as? String, "Drill ID 99999 not found")

        let summary = try db.fetchObservabilitySummary()
        XCTAssertEqual(summary.ui_events.by_event_type[ObsUIEventType.uiError.rawValue], 1)
        XCTAssertEqual(summary.ux_telemetry?.error_by_category[ObsErrorCategory.validation.rawValue], 1)
    }

    func testStrictDrillFailurePersistsTargetAndAlignmentMetadata() throws {
        let dbURL = tempDir.appendingPathComponent("strict_drill_failure.db")
        let db = try DatabaseManager(path: dbURL.path)

        let persisted = ObsCLIFailureTelemetry.recordFailure(
            db: db,
            subcommand: "review-drills-sync",
            category: .validation,
            errorType: "strict_alignment_failed",
            errorMessage: "Strict alignment validation failed (2 errors)",
            entityType: "writing_submissions",
            entityId: "17",
            durationMs: 18,
            targetType: "writing_submission",
            recordId: 17,
            alignmentErrorCount: 2
        )
        XCTAssertTrue(persisted)

        let events = try db.fetchObservabilityEvents(eventType: ObsUIEventType.uiError.rawValue, source: "cli", limit: 10)
        XCTAssertEqual(events.count, 1)
        let meta = decodeMetaDict(events[0].meta_json)
        XCTAssertEqual(meta["target_type"] as? String, "writing_submission")
        XCTAssertEqual((meta["record_id"] as? NSNumber)?.int64Value, 17)
        XCTAssertEqual((meta["alignment_error_count"] as? NSNumber)?.intValue, 2)
        XCTAssertEqual(events[0].entity_type, "writing_submissions")
        XCTAssertEqual(events[0].entity_id, "17")
    }

    func testReadOnlyDatabasePerformsZeroWritesOnCLIFailure() throws {
        let dbURL = tempDir.appendingPathComponent("readonly_cli_failure.db")
        do {
            let writer = try DatabaseManager(path: dbURL.path)
            _ = try writer.fetchSettings()
        }

        let bytesBefore = try Data(contentsOf: dbURL)
        let readOnlyDB = try DatabaseManager(path: dbURL.path, readOnly: true)
        XCTAssertTrue(readOnlyDB.isReadOnly)

        let persisted = ObsCLIFailureTelemetry.recordFailure(
            db: readOnlyDB,
            subcommand: "obs-summary",
            category: .validation,
            errorType: "invalid_argument",
            errorMessage: "Unknown argument for obs-summary: '--bad-flag'",
            durationMs: 5
        )
        XCTAssertFalse(persisted, "Read-only DatabaseManager must never attempt obs_ui_events writes")

        let events = try readOnlyDB.fetchObservabilityEvents(eventType: ObsUIEventType.uiError.rawValue, limit: 20)
        XCTAssertTrue(events.isEmpty, "obs_ui_events must remain empty for read-only failures")

        let bytesAfter = try Data(contentsOf: dbURL)
        XCTAssertEqual(bytesBefore, bytesAfter, "Read-only CLI failure must leave SQLite file unmodified")
    }

    func testNilDatabaseLogsOnlyWithoutThrowing() {
        let persisted = ObsCLIFailureTelemetry.recordFailure(
            db: nil,
            subcommand: "unknown-cmd",
            category: .validation,
            errorType: "unknown_subcommand",
            errorMessage: "Unknown subcommand: unknown-cmd",
            durationMs: 1
        )
        XCTAssertFalse(persisted)
    }

    func testCLIFailureSanitizesSensitiveSecretsBeforePersistence() throws {
        let dbURL = tempDir.appendingPathComponent("sanitized_cli_failure.db")
        let db = try DatabaseManager(path: dbURL.path)

        let rawMessage = "Request failed for user@example.com phone 13812345678 Authorization: Bearer secretToken123456 url https://ielts.koolearn.com/api?token=topsecret&api_key=mykey999"
        let persisted = ObsCLIFailureTelemetry.recordFailure(
            db: db,
            subcommand: "save-capture",
            category: .database,
            errorType: "DatabaseError",
            errorMessage: rawMessage,
            durationMs: 11
        )
        XCTAssertTrue(persisted)

        let events = try db.fetchObservabilityEvents(eventType: ObsUIEventType.uiError.rawValue, source: "cli", limit: 10)
        XCTAssertEqual(events.count, 1)
        let meta = decodeMetaDict(events[0].meta_json)
        let summary = try XCTUnwrap(meta["error_summary"] as? String)

        XCTAssertFalse(summary.contains("user@example.com"), "Email must be redacted")
        XCTAssertFalse(summary.contains("13812345678"), "Phone number must be redacted")
        XCTAssertFalse(summary.contains("secretToken123456"), "Bearer token must be redacted")
        XCTAssertFalse(summary.contains("topsecret"), "Query token must be redacted")
        XCTAssertFalse(summary.contains("mykey999"), "Query api_key must be redacted")
        XCTAssertTrue(summary.contains("[REDACTED_EMAIL]"))
        XCTAssertTrue(summary.contains("[REDACTED_PHONE]"))
        XCTAssertTrue(summary.contains("REDACTED"))
    }
}
