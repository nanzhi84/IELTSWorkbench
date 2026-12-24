import Foundation
import SQLite3
import XCTest
import IELTSData

final class PracticeLogPersistedStatsTests: XCTestCase {
    private var tempDir: URL!

    override func setUpWithError() throws {
        try super.setUpWithError()
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("ielts-practice-log-stats-tests-\(UUID().uuidString)", isDirectory: true)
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

    private func queryIntPair(at dbPath: String, sql: String) throws -> (Int, Int)? {
        var handle: OpaquePointer?
        let openRC = sqlite3_open_v2(dbPath, &handle, SQLITE_OPEN_READONLY, nil)
        guard openRC == SQLITE_OK, let db = handle else {
            if let handle { sqlite3_close_v2(handle) }
            XCTFail("Failed to open SQLite db read-only at \(dbPath)")
            return nil
        }
        defer { sqlite3_close_v2(db) }
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK, let s = stmt else {
            XCTFail("SQLite prepare failed: \(String(cString: sqlite3_errmsg(db)))")
            return nil
        }
        defer { sqlite3_finalize(s) }
        guard sqlite3_step(s) == SQLITE_ROW else { return nil }
        return (Int(sqlite3_column_int64(s, 0)), Int(sqlite3_column_int64(s, 1)))
    }

    private func explainQueryPlan(at dbPath: String, sql: String) throws -> [String] {
        var handle: OpaquePointer?
        let openRC = sqlite3_open_v2(dbPath, &handle, SQLITE_OPEN_READONLY, nil)
        guard openRC == SQLITE_OK, let db = handle else {
            if let handle { sqlite3_close_v2(handle) }
            XCTFail("Failed to open SQLite db read-only at \(dbPath)")
            return []
        }
        defer { sqlite3_close_v2(db) }
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, "EXPLAIN QUERY PLAN \(sql)", -1, &stmt, nil) == SQLITE_OK, let s = stmt else {
            XCTFail("EXPLAIN QUERY PLAN failed: \(String(cString: sqlite3_errmsg(db)))")
            return []
        }
        defer { sqlite3_finalize(s) }
        var details: [String] = []
        while sqlite3_step(s) == SQLITE_ROW {
            if let cStr = sqlite3_column_text(s, 3) {
                details.append(String(cString: cStr))
            }
        }
        return details
    }

    func testV14ToV15MigrationBackfillsTotalQuestionsAndCoveredPartsMask() throws {
        let dbURL = tempDir.appendingPathComponent("v14_to_v15_backfill.db")
        do {
            _ = try DatabaseManager(path: dbURL.path)
        }

        // Recreate practice_logs with v14 columns (without total_questions / covered_parts_mask) and seed rows.
        try executeRawSQL(
            at: dbURL.path,
            sql: """
            PRAGMA foreign_keys = OFF;
            CREATE TABLE practice_logs_v14 (
                id INTEGER PRIMARY KEY AUTOINCREMENT,
                practiced_date TEXT NOT NULL,
                skill TEXT NOT NULL CHECK (skill IN ('listening','reading')),
                test_name TEXT NOT NULL,
                raw_score INTEGER,
                band_score REAL,
                capture_fingerprint TEXT NOT NULL DEFAULT '',
                source_url TEXT NOT NULL DEFAULT '',
                canonical_test_key TEXT NOT NULL DEFAULT '',
                canonical_unit_key TEXT NOT NULL DEFAULT '',
                source_entity_id TEXT NOT NULL DEFAULT '',
                attempt_status TEXT NOT NULL DEFAULT 'active' CHECK (attempt_status IN ('active','archived'))
            );
            DROP TABLE practice_logs;
            ALTER TABLE practice_logs_v14 RENAME TO practice_logs;
            UPDATE settings SET value = '14.0' WHERE key = 'schema_version';
            PRAGMA user_version = 1400;
            PRAGMA foreign_keys = ON;

            INSERT INTO practice_logs (id, practiced_date, skill, test_name, raw_score, attempt_status)
            VALUES
                (1, '2026-12-01', 'reading', '剑18 Test 1 Multi', 18, 'active'),
                (2, '2026-12-02', 'listening', 'Zero Items Log', 0, 'active'),
                (3, '2026-12-03', 'listening', 'Out Of Range Parts', 2, 'active'),
                (4, '2026-12-04', 'listening', 'Archived Part 4', 8, 'archived');

            INSERT INTO question_items (log_id, q_num, part, correct_answer, is_correct)
            VALUES
                (1, 1, 1, 'A', 1), (1, 2, 1, 'B', 1), (1, 27, 3, 'C', 1),
                (3, 1, 0, 'A', 1), (3, 2, 2, 'B', 1), (3, 3, 5, 'C', 1),
                (4, 31, 4, 'A', 1), (4, 32, 4, 'B', 1);
            """
        )

        let migrated = try DatabaseManager(path: dbURL.path)
        let health = try migrated.fetchDatabaseHealth()
        XCTAssertEqual(health.user_version, 1500)
        XCTAssertEqual(health.schema_version, "15.0")

        let backupsDir = tempDir.appendingPathComponent("backups", isDirectory: true)
        let backupFiles = try FileManager.default.contentsOfDirectory(at: backupsDir, includingPropertiesForKeys: nil)
        let preV15Backups = backupFiles.filter {
            $0.lastPathComponent.hasPrefix("pre-v1500-") && $0.pathExtension == "db"
        }
        XCTAssertEqual(preV15Backups.count, 1)

        let allLogs = try migrated.fetchPracticeLogs(includeArchived: true)
        let byId = Dictionary(uniqueKeysWithValues: allLogs.map { ($0.id, $0) })

        XCTAssertEqual(byId[1]?.totalQuestions, 3)
        XCTAssertEqual(byId[1]?.coveredParts, [1, 3])
        XCTAssertEqual(byId[2]?.totalQuestions, 0)
        XCTAssertEqual(byId[2]?.coveredParts, [])
        XCTAssertEqual(byId[3]?.totalQuestions, 3)
        XCTAssertEqual(byId[3]?.coveredParts, [2])
        XCTAssertEqual(byId[4]?.totalQuestions, 2)
        XCTAssertEqual(byId[4]?.coveredParts, [4])

        // Reopening must be idempotent and create no additional pre-v1500 backups.
        let reopened = try DatabaseManager(path: dbURL.path)
        let reopenedById = Dictionary(uniqueKeysWithValues: try reopened.fetchPracticeLogs(includeArchived: true).map { ($0.id, $0) })
        XCTAssertEqual(reopenedById[1]?.totalQuestions, 3)
        XCTAssertEqual(reopenedById[1]?.coveredParts, [1, 3])
        XCTAssertEqual(reopenedById[2]?.totalQuestions, 0)
        XCTAssertEqual(reopenedById[2]?.coveredParts, [])
        let backupsAfterReopen = try FileManager.default.contentsOfDirectory(at: backupsDir, includingPropertiesForKeys: nil)
            .filter { $0.lastPathComponent.hasPrefix("pre-v1500-") && $0.pathExtension == "db" }
        XCTAssertEqual(backupsAfterReopen.count, 1)
    }

    func testCaptureInsertAndMergePersistTotalQuestionsAndCoveredPartsMask() throws {
        let dbURL = tempDir.appendingPathComponent("capture_persisted_stats.db")
        let db = try DatabaseManager(path: dbURL.path)

        let part1Items = (1...10).map { q in
            CapturedQuestionDraft(
                qNum: q, part: 1, questionType: "gap_fill",
                userAnswer: "ans\(q)", correctAnswer: "ans\(q)", isCorrect: q <= 8
            )
        }
        let initialDraft = CapturedObjectiveTestDraft(
            skill: .listening, testName: "剑18 Test 2 Part 1", practicedDate: "2026-12-05",
            rawScore: 8, bandScore: nil, totalQuestions: 10, partBreakdown: ["p1": 8],
            items: part1Items, captureFingerprint: "koolearn:listening:result:99101"
        )
        let logId = try db.saveCaptureDraft(.objectiveTest(initialDraft))

        let initialLog = try XCTUnwrap(try db.fetchPracticeLogs(skill: .listening).first(where: { $0.id == logId }))
        XCTAssertEqual(initialLog.totalQuestions, 10)
        XCTAssertEqual(initialLog.coveredParts, [1])
        let initialCols = try queryIntPair(
            at: dbURL.path,
            sql: "SELECT total_questions, covered_parts_mask FROM practice_logs WHERE id = \(logId);"
        )
        XCTAssertEqual(initialCols?.0, 10)
        XCTAssertEqual(initialCols?.1, 1)

        // Merge Parts 2 and 4 into the same log via matching captureFingerprint.
        let part2And4Items = (11...20).map { q in
            CapturedQuestionDraft(
                qNum: q, part: 2, questionType: "mcq",
                userAnswer: "A", correctAnswer: "A", isCorrect: true
            )
        } + (31...40).map { q in
            CapturedQuestionDraft(
                qNum: q, part: 4, questionType: "gap_fill",
                userAnswer: "word\(q)", correctAnswer: "word\(q)", isCorrect: q <= 38
            )
        }
        let mergeDraft = CapturedObjectiveTestDraft(
            skill: .listening, testName: "剑18 Test 2", practicedDate: "2026-12-05",
            rawScore: 18, bandScore: nil, totalQuestions: 20, partBreakdown: ["p2": 10, "p4": 8],
            items: part2And4Items, captureFingerprint: "koolearn:listening:result:99101"
        )
        let mergedId = try db.saveCaptureDraft(.objectiveTest(mergeDraft))
        XCTAssertEqual(mergedId, logId)

        let mergedLog = try XCTUnwrap(try db.fetchPracticeLogs(skill: .listening).first(where: { $0.id == logId }))
        XCTAssertEqual(mergedLog.totalQuestions, 30)
        XCTAssertEqual(mergedLog.coveredParts, [1, 2, 4])
        let mergedCols = try queryIntPair(
            at: dbURL.path,
            sql: "SELECT total_questions, covered_parts_mask FROM practice_logs WHERE id = \(logId);"
        )
        XCTAssertEqual(mergedCols?.0, 30)
        XCTAssertEqual(mergedCols?.1, 11)

        // Zero-item capture defaults to total_questions = 0 and covered_parts_mask = 0.
        let emptyDraft = CapturedObjectiveTestDraft(
            skill: .reading, testName: "剑18 Test 3 Passage 1", practicedDate: "2026-12-06",
            rawScore: 0, bandScore: nil, totalQuestions: 13, partBreakdown: [:],
            items: [], captureFingerprint: "koolearn:reading:result:99102"
        )
        let emptyId = try db.saveCaptureDraft(.objectiveTest(emptyDraft))
        let emptyLog = try XCTUnwrap(try db.fetchPracticeLogs(skill: .reading).first(where: { $0.id == emptyId }))
        XCTAssertEqual(emptyLog.totalQuestions, 0)
        XCTAssertEqual(emptyLog.coveredParts, [])
    }

    func testPracticeLogFullSelectQueryPlanHasNoCorrelatedSubqueries() throws {
        let dbURL = tempDir.appendingPathComponent("practice_log_plan.db")
        _ = try DatabaseManager(path: dbURL.path)

        let plan = try explainQueryPlan(
            at: dbURL.path,
            sql: """
            SELECT pl.id, pl.practiced_date, pl.skill, pl.test_name,
                   pl.raw_score, pl.band_score,
                   pl.total_questions,
                   pl.capture_fingerprint, pl.source_url,
                   pl.canonical_test_key, pl.canonical_unit_key, pl.source_entity_id, pl.attempt_status,
                   pl.covered_parts_mask
            FROM practice_logs pl
            WHERE pl.attempt_status = 'active' AND pl.skill = 'reading'
            ORDER BY pl.practiced_date DESC, pl.id DESC;
            """
        )
        let joined = plan.joined(separator: " | ")
        XCTAssertFalse(joined.uppercased().contains("CORRELATED SCALAR SUBQUERY"), "Unexpected correlated subquery in plan: \(joined)")
        XCTAssertFalse(joined.lowercased().contains("question_items"), "Unexpected question_items scan in plan: \(joined)")
    }
}
