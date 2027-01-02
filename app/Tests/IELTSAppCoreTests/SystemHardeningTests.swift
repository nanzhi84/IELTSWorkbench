import CoreFoundation
import CryptoKit
import Foundation
import os
import XCTest
import IELTSData
import IELTSWeb

final class SystemHardeningTests: XCTestCase {
    private var tempDir: URL!

    override func setUpWithError() throws {
        try super.setUpWithError()
        tempDir = try makeTempDirectory(prefix: "ielts-system-hardening-tests")
    }

    func testPreV13AutoBackupAttachmentsManifestAndVerifyBackupSnapshot() throws {
        let dbURL = tempDir.appending(component: "upgrade_test.db", directoryHint: .notDirectory)
        do {
            let db = try DatabaseManager(path: dbURL.path)
            _ = try db.attachmentStore.saveAttachment(
                data: Data("sample-audio-bytes-for-manifest".utf8),
                kind: .audio,
                preferredExtension: "mp3"
            )
            let explicitBackup = try db.createBackupSnapshot(prefix: "manual-snap", keepCount: 5)
            XCTAssertTrue(FileManager.default.fileExists(atPath: explicitBackup.backup_path))
            let expectedManifestPath = DatabaseManager.attachmentsManifestPath(forBackup: explicitBackup.backup_path)
            XCTAssertEqual(explicitBackup.manifest_path, expectedManifestPath)
            XCTAssertTrue(FileManager.default.fileExists(atPath: expectedManifestPath))
            XCTAssertEqual(explicitBackup.attachment_count, 1)

            let verification = try DatabaseManager.verifyBackupSnapshot(at: explicitBackup.backup_path)
            XCTAssertTrue(verification.ok, "Backup verification failed: \(verification.errors)")
            XCTAssertTrue(verification.quick_check_ok)
            XCTAssertEqual(verification.foreign_key_violations, 0)
            XCTAssertEqual(verification.table_count, 18)
            XCTAssertTrue(verification.missing_tables.isEmpty)
            XCTAssertTrue(verification.manifest_present)
            XCTAssertTrue(verification.manifest_valid)
        }

        // Simulate a v12 database (user_version = 1200) and reopen to trigger pre-v1500 auto-backup.
        IELTSTestSupport.executeRawSQL(at: dbURL.path, sql: "PRAGMA user_version = 1200;")
        let migrated = try DatabaseManager(path: dbURL.path)

        let health = try migrated.fetchDatabaseHealth()
        XCTAssertEqual(health.user_version, 1500)

        let backupsDir = tempDir.appending(component: "backups", directoryHint: .isDirectory)
        let backupFiles = try FileManager.default.contentsOfDirectory(at: backupsDir, includingPropertiesForKeys: nil)
        let preV15Backups = backupFiles.filter {
            $0.lastPathComponent.hasPrefix("pre-v1500-") && $0.pathExtension == "db"
        }
        XCTAssertEqual(preV15Backups.count, 1, "Expected 1 automatic pre-v1500 backup before migration")

        let preV15BackupPath = preV15Backups[0].path
        let preV15ManifestPath = DatabaseManager.attachmentsManifestPath(forBackup: preV15BackupPath)
        XCTAssertTrue(FileManager.default.fileExists(atPath: preV15ManifestPath))

        let preV15Verification = try DatabaseManager.verifyBackupSnapshot(at: preV15BackupPath)
        XCTAssertTrue(preV15Verification.ok, "Pre-v1500 auto-backup failed verification: \(preV15Verification.errors)")
        XCTAssertEqual(preV15Verification.user_version, 1200)
        XCTAssertTrue(preV15Verification.manifest_present)
        XCTAssertTrue(preV15Verification.manifest_valid)
    }

    func testV12ToV15MigrationBackfillsCanonicalIdentityAndArchivesDuplicateActiveRows() throws {
        let dbURL = tempDir.appending(component: "v12_duplicate_archive.db", directoryHint: .notDirectory)
        do {
            let db = try DatabaseManager(path: dbURL.path)
            db.close()
        }

        // Simulate a v12 database before v13 active canonical unique indexes existed,
        // and seed duplicate active rows plus already-archived and empty-testKey edge cases.
        IELTSTestSupport.executeRawSQL(
            at: dbURL.path,
            sql: """
            DROP INDEX IF EXISTS idx_logs_active_canonical;
            DROP INDEX IF EXISTS idx_writing_active_canonical;
            DROP INDEX IF EXISTS idx_speaking_active_canonical;
            PRAGMA user_version = 1200;

            -- practice_logs:
            --   101 vs 102 share reading|cambridge:18:test:1|passage1; 101 wins on hasReview despite lower totalQ/matCount/date/id.
            --   103 is already archived and should still receive canonical key backfill.
            --   104 and 105 resolve to empty canonical_test_key and must both stay active.
            INSERT INTO practice_logs (id, practiced_date, skill, test_name, raw_score, band_score, source_url, attempt_status)
            VALUES
              (101, '2026-12-01', 'reading', '剑18 Test 1 Passage 1', 10, 6.5, 'https://ielts.koolearn.com/ielts/read/99101.html', 'active'),
              (102, '2026-12-05', 'reading', 'Cambridge 18 Test 1 Passage 1', 12, 7.0, '', 'active'),
              (103, '2026-12-06', 'reading', '剑18 Test 1 Passage 1', 9, 6.0, '', 'archived'),
              (104, '2026-12-02', 'reading', 'Untitled Reading Note', 8, 5.5, '', 'active'),
              (105, '2026-12-03', 'reading', 'Untitled Reading Note', 9, 6.0, '', 'active');

            INSERT INTO question_items (id, log_id, q_num, part, correct_answer, is_correct, agy_diagnosis)
            VALUES
              (1001, 101, 1, 1, 'A', 1, 'Reviewed diagnosis'),
              (1002, 102, 1, 1, 'A', 1, ''),
              (1003, 102, 2, 1, 'B', 1, '');

            INSERT INTO practice_materials (log_id, part, title)
            VALUES (102, 1, 'Passage 1');

            -- writing_submissions:
            --   201, 202, 203 share task2|cambridge:18:test:1|task2; 203 wins on hasReview.
            --   204 vs 205 share task1|cambridge:18:test:2|task1 (both unreviewed); 204 wins on essayLen despite older date/lower id.
            INSERT INTO writing_submissions (
                id, practiced_date, task_type, test_name, prompt_text, essay_text, word_count, duration_sec,
                status, band_overall, review_json, attempt_status
            ) VALUES
              (201, '2026-12-01', 'task2', '剑18 Test 1 Task 2', 'Prompt', 'Short.', 1, 300, 'submitted', NULL, '{}', 'active'),
              (202, '2026-12-02', 'task2', 'Cambridge 18 Test 1 Task 2', 'Prompt', 'A much longer unreviewed essay body for tie-breaking.', 8, 600, 'submitted', NULL, '{}', 'active'),
              (203, '2026-12-03', 'task2', '剑18 Test 1 Task 2', 'Prompt', 'Brief.', 1, 300, 'graded', 7.0, '{}', 'active'),
              (204, '2026-12-01', 'task1', '剑18 Test 2 Task 1', 'Prompt', 'Longer unreviewed task 1 essay body.', 6, 400, 'submitted', NULL, '{}', 'active'),
              (205, '2026-12-09', 'task1', 'Cambridge 18 Test 2 Task 1', 'Prompt', 'Short.', 1, 200, 'submitted', NULL, '{}', 'active');

            -- speaking_sessions:
            --   301 vs 302 share cambridge:18:test:1|part2_3 (both unreviewed); 301 wins on turnCount despite older date/lower id.
            --   303 and 304 have generic title resolving to empty canonical_test_key and must both stay active.
            INSERT INTO speaking_sessions (
                id, practiced_date, topic_title, part_scope, status, review_json, attempt_status
            ) VALUES
              (301, '2026-12-01', '剑18 Test 1', 'part2_3', 'recorded', '{}', 'active'),
              (302, '2026-12-05', 'Cambridge 18 Test 1', 'part2_3', 'recorded', '{}', 'active'),
              (303, '2026-12-02', '口语练习', '', 'recorded', '{}', 'active'),
              (304, '2026-12-03', '口语练习', '', 'recorded', '{}', 'active');

            INSERT INTO speaking_turns (id, session_id, part, turn_order, examiner_question, user_transcript)
            VALUES
              (3001, 301, 2, 1, 'Describe a city.', 'I visited Kyoto.'),
              (3002, 301, 3, 2, 'Why do cities grow?', 'Better jobs.'),
              (3003, 302, 2, 1, 'Describe a city.', 'I visited Osaka.');
            """
        )

        let migrated = try DatabaseManager(path: dbURL.path)
        defer { migrated.close() }

        let health = try migrated.fetchDatabaseHealth()
        XCTAssertEqual(health.user_version, 1500)

        struct CanonicalRowState: Equatable {
            let id: Int64
            let testKey: String
            let unitKey: String
            let entityId: String
            let status: String
        }

        func fetchStates(table: String) -> [Int64: CanonicalRowState] {
            let rows = IELTSTestSupport.querySQL(
                at: dbURL.path,
                sql: "SELECT id, canonical_test_key, canonical_unit_key, source_entity_id, attempt_status FROM \(table) ORDER BY id ASC;"
            ) { r in
                CanonicalRowState(
                    id: r.int64(0),
                    testKey: r.string(1),
                    unitKey: r.string(2),
                    entityId: r.string(3),
                    status: r.string(4)
                )
            }
            return Dictionary(uniqueKeysWithValues: rows.map { ($0.id, $0) })
        }

        let logStates = fetchStates(table: "practice_logs")
        XCTAssertEqual(
            logStates[101],
            CanonicalRowState(id: 101, testKey: "cambridge:18:test:1", unitKey: "passage1", entityId: "99101", status: "active")
        )
        XCTAssertEqual(
            logStates[102],
            CanonicalRowState(id: 102, testKey: "cambridge:18:test:1", unitKey: "passage1", entityId: "", status: "archived")
        )
        XCTAssertEqual(
            logStates[103],
            CanonicalRowState(id: 103, testKey: "cambridge:18:test:1", unitKey: "passage1", entityId: "", status: "archived")
        )
        XCTAssertEqual(
            logStates[104],
            CanonicalRowState(id: 104, testKey: "", unitKey: "", entityId: "", status: "active")
        )
        XCTAssertEqual(
            logStates[105],
            CanonicalRowState(id: 105, testKey: "", unitKey: "", entityId: "", status: "active")
        )

        let writingStates = fetchStates(table: "writing_submissions")
        XCTAssertEqual(
            writingStates[201],
            CanonicalRowState(id: 201, testKey: "cambridge:18:test:1", unitKey: "task2", entityId: "", status: "archived")
        )
        XCTAssertEqual(
            writingStates[202],
            CanonicalRowState(id: 202, testKey: "cambridge:18:test:1", unitKey: "task2", entityId: "", status: "archived")
        )
        XCTAssertEqual(
            writingStates[203],
            CanonicalRowState(id: 203, testKey: "cambridge:18:test:1", unitKey: "task2", entityId: "", status: "active")
        )
        XCTAssertEqual(
            writingStates[204],
            CanonicalRowState(id: 204, testKey: "cambridge:18:test:2", unitKey: "task1", entityId: "", status: "active")
        )
        XCTAssertEqual(
            writingStates[205],
            CanonicalRowState(id: 205, testKey: "cambridge:18:test:2", unitKey: "task1", entityId: "", status: "archived")
        )

        let speakingStates = fetchStates(table: "speaking_sessions")
        XCTAssertEqual(
            speakingStates[301],
            CanonicalRowState(id: 301, testKey: "cambridge:18:test:1", unitKey: "part2_3", entityId: "", status: "active")
        )
        XCTAssertEqual(
            speakingStates[302],
            CanonicalRowState(id: 302, testKey: "cambridge:18:test:1", unitKey: "part2_3", entityId: "", status: "archived")
        )
        XCTAssertEqual(
            speakingStates[303],
            CanonicalRowState(id: 303, testKey: "", unitKey: "", entityId: "", status: "active")
        )
        XCTAssertEqual(
            speakingStates[304],
            CanonicalRowState(id: 304, testKey: "", unitKey: "", entityId: "", status: "active")
        )

        let recreatedIndexes = Set(
            IELTSTestSupport.querySQL(
                at: dbURL.path,
                sql: """
                SELECT name FROM sqlite_master
                WHERE type = 'index' AND name IN (
                    'idx_logs_active_canonical',
                    'idx_writing_active_canonical',
                    'idx_speaking_active_canonical'
                );
                """
            ) { $0.string(0) }
        )
        XCTAssertEqual(
            recreatedIndexes,
            ["idx_logs_active_canonical", "idx_writing_active_canonical", "idx_speaking_active_canonical"]
        )
    }

    func testAgyLintValidVsInvalidJSONAndScoreBounds() throws {
        let dbURL = tempDir.appending(component: "agy_lint_test.db", directoryHint: .notDirectory)
        let db = try DatabaseManager(path: dbURL.path)

        let cleanReport = try db.runAgyLint()
        XCTAssertTrue(cleanReport.ok, "Empty fresh DB must pass agy-lint: \(cleanReport.issues)")
        XCTAssertEqual(cleanReport.error_count, 0)

        // Inject invalid JSON and out-of-bounds band score into writing_submissions.
        IELTSTestSupport.executeRawSQL(
            at: dbURL.path,
            sql: """
            INSERT INTO writing_submissions (
                practiced_date, task_type, test_name, prompt_text, essay_text, word_count,
                duration_sec, status, band_overall, review_json
            ) VALUES (
                '2026-12-01', 'task2', '剑18 Test 1 Task 2', 'Prompt', 'Essay body.', 2,
                600, 'graded', 12.5, '{invalid-json'
            );
            """
        )

        let badReport = try db.runAgyLint()
        XCTAssertFalse(badReport.ok)
        XCTAssertGreaterThanOrEqual(badReport.error_count, 2)
        let writingIssues = badReport.issues.filter { $0.table == "writing_submissions" }
        XCTAssertTrue(writingIssues.contains { $0.field == "review_json" }, "Expected review_json lint issue")
        XCTAssertTrue(writingIssues.contains { $0.field == "band_overall" }, "Expected band_overall bounds issue")
    }

    func testAgyLintSchemaVersionMismatch() throws {
        let dbURL = tempDir.appending(component: "agy_lint_schema_mismatch.db", directoryHint: .notDirectory)
        let currentUserVersion: Int64
        do {
            let db = try DatabaseManager(path: dbURL.path)
            currentUserVersion = try db.fetchDatabaseHealth().user_version
        }

        let outdatedVersion = currentUserVersion - 100
        IELTSTestSupport.executeRawSQL(at: dbURL.path, sql: "PRAGMA user_version = \(outdatedVersion);")
        let outdatedDB = try DatabaseManager(path: dbURL.path, readOnly: true)
        let outdatedReport = try outdatedDB.runAgyLint()
        XCTAssertFalse(outdatedReport.ok)
        XCTAssertEqual(outdatedReport.database_path, dbURL.path)
        XCTAssertEqual(outdatedReport.error_count, 1)
        XCTAssertEqual(outdatedReport.warning_count, 0)
        XCTAssertEqual(outdatedReport.rows_scanned.values.reduce(0, +), 0)
        XCTAssertTrue(outdatedReport.rows_scanned.values.allSatisfy { $0 == 0 })
        XCTAssertEqual(outdatedReport.issues.count, 1)
        let outdatedIssue = try XCTUnwrap(outdatedReport.issues.first)
        XCTAssertEqual(outdatedIssue.severity, "error")
        XCTAssertEqual(outdatedIssue.table, "schema")
        XCTAssertEqual(outdatedIssue.row_id, 0)
        XCTAssertEqual(outdatedIssue.field, "user_version")
        XCTAssertEqual(outdatedIssue.code, "schema_version_outdated")
        XCTAssertEqual(
            outdatedIssue.message,
            "Database schema is outdated (user_version=\(outdatedVersion) < \(currentUserVersion)); run migration first (e.g. `python3 scripts/init_db.py --db <path>` or open in IELTSWorkbench)."
        )
        outdatedDB.close()

        let futureVersion = currentUserVersion + 100
        IELTSTestSupport.executeRawSQL(at: dbURL.path, sql: "PRAGMA user_version = \(futureVersion);")
        let futureDB = try DatabaseManager(path: dbURL.path, readOnly: true)
        let futureReport = try futureDB.runAgyLint()
        XCTAssertFalse(futureReport.ok)
        XCTAssertEqual(futureReport.database_path, dbURL.path)
        XCTAssertEqual(futureReport.error_count, 1)
        XCTAssertEqual(futureReport.warning_count, 0)
        XCTAssertEqual(futureReport.rows_scanned.values.reduce(0, +), 0)
        XCTAssertTrue(futureReport.rows_scanned.values.allSatisfy { $0 == 0 })
        XCTAssertEqual(futureReport.issues.count, 1)
        let futureIssue = try XCTUnwrap(futureReport.issues.first)
        XCTAssertEqual(futureIssue.severity, "error")
        XCTAssertEqual(futureIssue.table, "schema")
        XCTAssertEqual(futureIssue.row_id, 0)
        XCTAssertEqual(futureIssue.field, "user_version")
        XCTAssertEqual(futureIssue.code, "schema_version_unsupported")
        XCTAssertEqual(
            futureIssue.message,
            "Database schema is newer than supported (user_version=\(futureVersion) > \(currentUserVersion)); update IELTSWorkbench before running agy-lint."
        )
        futureDB.close()
    }

    func testAgyLintSinglePassJSONValidationAcrossAllPayloadTables() throws {
        let dbURL = tempDir.appending(component: "agy_lint_single_pass_json.db", directoryHint: .notDirectory)
        let db = try DatabaseManager(path: dbURL.path)

        // Seed valid baseline rows across all 5 JSON-object payload tables plus default "[]" arrays.
        IELTSTestSupport.executeRawSQL(
            at: dbURL.path,
            sql: """
            INSERT INTO practice_logs (id, practiced_date, skill, test_name, raw_score, band_score)
            VALUES (1, '2026-12-01', 'reading', '剑18 Test 1', 32, 7.5);

            INSERT INTO practice_materials (log_id, part, title, content_blocks_json)
            VALUES (1, 1, 'Passage 1', '[{"id":"p1","label":"A","text":"Urban transit evidence."}]');

            INSERT INTO question_items (id, log_id, q_num, part, correct_answer, is_correct, is_guessed, options_json, evidence_anchor_json)
            VALUES
              (1, 1, 1, 1, 'A', 1, 0, '[]', '{"version":1,"block_id":"p1","evidence_quote":"Urban transit evidence.","audio_start_sec":1.0,"audio_end_sec":5.0}'),
              (2, 1, 2, 1, 'B', 1, 0, '', '{}');

            INSERT INTO writing_submissions (
                id, practiced_date, task_type, test_name, prompt_text, image_paths_json, essay_text,
                word_count, duration_sec, status, band_overall, tr_score, cc_score, lr_score, gra_score, review_json
            ) VALUES (
                1, '2026-12-01', 'task2', '剑18 Test 1 Task 2', 'Prompt text', '[]', 'Technology reshapes daily life.',
                5, 600, 'graded', 7.0, 7, 7, 7, 7,
                '{"schema_version":1,"executive_diagnosis":"Solid structure.","criteria":[{"code":"TR","score":7,"summary":"Good"}],"sentences":[{"index":1,"paragraph_index":1,"original":"Technology reshapes daily life.","band7_rewrite":"Technology profoundly reshapes daily life."}]}'
            );

            INSERT INTO speaking_sessions (
                id, practiced_date, topic_title, status, band_overall, fc_score, lr_score, gra_score, p_score, review_json
            ) VALUES (
                1, '2026-12-01', 'City Transport', 'graded', 7.0, 7, 7, 7, 7,
                '{"schema_version":1,"executive_diagnosis":"Clear delivery.","criteria":[{"code":"FC","score":7,"summary":"Fluent"}]}'
            );

            INSERT INTO speaking_turns (
                id, session_id, part, turn_order, examiner_question, user_transcript, analysis_json, model_answer_text
            ) VALUES (
                1, 1, 1, 1, 'Do you like travelling?', 'I think it is very good.',
                '{"schema_version":1,"estimated_band":7.0,"summary":"Natural phrasing.","inline_annotations":[{"original_slice":"very good","category":"lexical","suggestion":"compelling","note":"Upgrade"}],"model_answer_highlights":["broaden my horizons"],"clippable_phrases":[{"phrase":"broaden my horizons","context":"Travel helps broaden my horizons.","meaning_hint":"开阔眼界"}]}',
                'Travel helps broaden my horizons.'
            );

            INSERT INTO review_drills (
                id, skill, writing_submission_id, payload_json, review_status
            ) VALUES (
                1, 'writing', 1,
                '{"schema_version":1,"template":"Urban planning should {{1}} public transit.","blanks":[{"index":1,"answer":"prioritize","accepted_answers":["prioritize"],"cue":"动词"}],"stimulus":{"kind":"transfer_prompt","instruction":"Fill in the blank"}}',
                'pending'
            );

            INSERT INTO review_drills (
                id, skill, speaking_session_id, speaking_turn_id, payload_json, review_status
            ) VALUES (
                2, 'speaking', 1, 1,
                '{"schema_version":1,"semantic_points_zh":["强调公共交通的环保优势","对比私家车造成的拥堵"]}',
                'pending'
            );
            """
        )

        let cleanReport = try db.runAgyLint()
        XCTAssertTrue(cleanReport.ok, "Valid payloads across all tables must pass: \(cleanReport.issues)")
        XCTAssertEqual(cleanReport.error_count, 0)
        XCTAssertEqual(cleanReport.warning_count, 0)

        // Inject malformed payloads (syntax error, wrong root type, empty/schema failure) across all five tables.
        IELTSTestSupport.executeRawSQL(
            at: dbURL.path,
            sql: """
            INSERT INTO question_items (id, log_id, q_num, part, correct_answer, is_correct, is_guessed, options_json, evidence_anchor_json)
            VALUES
              (10, 1, 10, 1, 'A', 1, 0, '{not-array}', '{bad-json'),
              (11, 1, 11, 1, 'A', 1, 0, '[]', '["wrong-root"]'),
              (12, 1, 12, 1, 'A', 1, 0, '[]', '{"unknown_only":1}');

            INSERT INTO writing_submissions (
                id, practiced_date, task_type, test_name, prompt_text, image_paths_json, essay_text,
                word_count, duration_sec, status, band_overall, tr_score, cc_score, lr_score, gra_score, review_json
            ) VALUES
              (10, '2026-12-02', 'task2', 'T', 'P', '[123]', 'Essay.', 1, 60, 'graded', 7.0, 7, 7, 7, 7, '{bad-json'),
              (11, '2026-12-03', 'task2', 'T', 'P', '[]', 'Essay.', 1, 60, 'graded', 7.0, 7, 7, 7, 7, '[1,2]'),
              (12, '2026-12-04', 'task2', 'T', 'P', '[]', 'Essay.', 1, 60, 'graded', 7.0, 7, 7, 7, 7, '{"schema_version":0}');

            INSERT INTO speaking_sessions (
                id, practiced_date, topic_title, status, band_overall, fc_score, lr_score, gra_score, p_score, review_json
            ) VALUES
              (10, '2026-12-02', 'Topic', 'graded', 7.0, 7, 7, 7, 7, '{bad-json'),
              (11, '2026-12-03', 'Topic', 'graded', 7.0, 7, 7, 7, 7, '123'),
              (12, '2026-12-04', 'Topic', 'graded', 7.0, 7, 7, 7, 7, '{"schema_version":0}');

            INSERT INTO speaking_turns (
                id, session_id, part, turn_order, examiner_question, user_transcript, analysis_json, model_answer_text
            ) VALUES
              (10, 1, 1, 2, 'Q', 'T', '{bad-json', 'M'),
              (11, 1, 1, 3, 'Q', 'T', '["wrong-root"]', 'M'),
              (12, 1, 1, 4, 'Q', 'T', '{"schema_version":0}', 'M');

            INSERT INTO review_drills (id, skill, writing_submission_id, payload_json, review_status)
            VALUES
              (10, 'writing', 1, '', 'pending'),
              (11, 'writing', 1, '{bad-json', 'pending'),
              (12, 'writing', 1, '["wrong-root"]', 'pending'),
              (13, 'writing', 1, '{"schema_version":0}', 'pending');

            INSERT INTO review_drills (id, skill, speaking_session_id, speaking_turn_id, payload_json, review_status)
            VALUES
              (14, 'speaking', 1, NULL, '{"schema_version":1,"semantic_points_zh":["有效中文要点"]}', 'pending');

            PRAGMA ignore_check_constraints = ON;
            INSERT INTO review_drills (id, skill, writing_submission_id, payload_json, review_status)
            VALUES
              (15, 'invalid_skill', 1, '{bad-json', 'pending'),
              (16, 'writing', 1, '[1,2]', 'invalid_status');
            PRAGMA ignore_check_constraints = OFF;
            """
        )

        let badReport = try db.runAgyLint()
        XCTAssertFalse(badReport.ok)

        func issueCodes(table: String, rowId: Int64, field: String) -> [String] {
            badReport.issues
                .filter { $0.table == table && $0.row_id == rowId && $0.field == field }
                .map(\.code)
        }

        // question_items: options_json + evidence_anchor_json
        XCTAssertEqual(issueCodes(table: "question_items", rowId: 10, field: "options_json"), ["invalid_json"])
        XCTAssertEqual(issueCodes(table: "question_items", rowId: 10, field: "evidence_anchor_json"), ["invalid_json"])
        XCTAssertEqual(issueCodes(table: "question_items", rowId: 11, field: "evidence_anchor_json"), ["expected_json_object"])
        XCTAssertEqual(issueCodes(table: "question_items", rowId: 12, field: "evidence_anchor_json"), ["empty_anchor_payload"])

        // writing_submissions: image_paths_json + review_json
        XCTAssertEqual(issueCodes(table: "writing_submissions", rowId: 10, field: "image_paths_json"), ["invalid_element_type"])
        XCTAssertEqual(issueCodes(table: "writing_submissions", rowId: 10, field: "review_json"), ["invalid_json"])
        XCTAssertEqual(issueCodes(table: "writing_submissions", rowId: 11, field: "review_json"), ["expected_json_object"])
        XCTAssertEqual(issueCodes(table: "writing_submissions", rowId: 12, field: "review_json"), ["invalid_schema"])

        // speaking_sessions: review_json
        XCTAssertEqual(issueCodes(table: "speaking_sessions", rowId: 10, field: "review_json"), ["invalid_json"])
        XCTAssertEqual(issueCodes(table: "speaking_sessions", rowId: 11, field: "review_json"), ["expected_json_object"])
        XCTAssertEqual(issueCodes(table: "speaking_sessions", rowId: 12, field: "review_json"), ["invalid_schema"])

        // speaking_turns: analysis_json
        XCTAssertEqual(issueCodes(table: "speaking_turns", rowId: 10, field: "analysis_json"), ["invalid_json"])
        XCTAssertEqual(issueCodes(table: "speaking_turns", rowId: 11, field: "analysis_json"), ["expected_json_object"])
        XCTAssertEqual(issueCodes(table: "speaking_turns", rowId: 12, field: "analysis_json"), ["invalid_schema"])

        // review_drills: empty, syntax, wrong root, schema alignment, missing speaking_turn_id, and invalid enum still checks JSON
        XCTAssertEqual(issueCodes(table: "review_drills", rowId: 10, field: "payload_json"), ["empty_payload"])
        XCTAssertEqual(issueCodes(table: "review_drills", rowId: 11, field: "payload_json"), ["invalid_json"])
        XCTAssertEqual(issueCodes(table: "review_drills", rowId: 12, field: "payload_json"), ["expected_json_object"])
        XCTAssertTrue(issueCodes(table: "review_drills", rowId: 13, field: "payload_json").contains("alignment_error"))
        let missingTurnMessages = badReport.issues
            .filter { $0.table == "review_drills" && $0.row_id == 14 && $0.field == "payload_json" }
            .map(\.message)
        XCTAssertTrue(missingTurnMessages.contains { $0.contains("speaking_turn_id is required for spoken_retell drills") })
        XCTAssertEqual(issueCodes(table: "review_drills", rowId: 15, field: "payload_json"), ["invalid_json"])
        XCTAssertEqual(issueCodes(table: "review_drills", rowId: 16, field: "payload_json"), ["expected_json_object"])
    }

    func testAgyLintLazyPracticeMaterialsAnchorValidation() throws {
        let dbURL = tempDir.appending(component: "agy_lint_lazy_materials.db", directoryHint: .notDirectory)
        let db = try DatabaseManager(path: dbURL.path)

        IELTSTestSupport.executeRawSQL(
            at: dbURL.path,
            sql: """
            INSERT INTO practice_logs (id, practiced_date, skill, test_name, raw_score, band_score)
            VALUES
              (1, '2026-12-01', 'reading', '剑18 Test 1', 35, 8.0),
              (2, '2026-12-02', 'reading', '剑18 Test 2', 33, 7.5);

            INSERT INTO practice_materials (log_id, part, title, content_blocks_json)
            VALUES
              (1, 1, 'Referenced Material', '[{"id":"p1","label":"A","text":"Block A text"},{"id":"p2","label":"B","text":"Block B text"}]'),
              (1, 2, 'Empty Blocks Material', '[]'),
              (2, 1, 'Unreferenced Material', '[{"id":"unused","label":"U","text":"Never queried"}]');

            INSERT INTO question_items (id, log_id, q_num, part, correct_answer, is_correct, evidence_anchor_json)
            VALUES
              (1, 1, 1, 1, 'A', 1, '{"block_id":"p1","evidence_quote":"Block A text"}'),
              (2, 1, 2, 1, 'B', 1, '{"block_id":"B","evidence_quote":"Block B text"}'),
              (3, 1, 3, 1, 'C', 0, '{"block_id":"missing_block","evidence_quote":"Missing"}'),
              (4, 1, 4, 2, 'D', 1, '{"block_id":"any_block","evidence_quote":"Empty blocks skipped"}'),
              (5, 1, 5, 3, 'E', 1, '{"block_id":"no_material_row","evidence_quote":"No material row"}'),
              (6, 1, 6, 3, 'F', 1, '{"block_id":"no_material_row_cached","evidence_quote":"Hits nil cache"}');
            """
        )

        let report = try db.runAgyLint()
        XCTAssertTrue(report.ok, "Anchor block mismatch is a warning, not an error: \(report.issues)")
        XCTAssertEqual(report.error_count, 0)
        XCTAssertEqual(report.warning_count, 1)
        let warning = try XCTUnwrap(report.issues.first)
        XCTAssertEqual(warning.severity, "warning")
        XCTAssertEqual(warning.table, "question_items")
        XCTAssertEqual(warning.row_id, 3)
        XCTAssertEqual(warning.code, "anchor_block_not_found")
    }

    func testAgyLintQueryPlansAvoidTempBTreeAndUseMaterialIndex() throws {
        let dbURL = tempDir.appending(component: "agy_lint_query_plans.db", directoryHint: .notDirectory)
        _ = try DatabaseManager(path: dbURL.path)

        var seedSQL = "BEGIN;\n"
        seedSQL += "INSERT INTO practice_logs (id, practiced_date, skill, test_name) VALUES (1, '2026-12-01', 'reading', '剑18 Test 1');\n"
        seedSQL += "INSERT INTO practice_materials (log_id, part, title, content_blocks_json) VALUES (1, 1, 'P1', '[{\"id\":\"p1\",\"text\":\"Body\"}]');\n"
        for i in 1...40 {
            let day = String(format: "%02d", (i % 28) + 1)
            seedSQL += """
            INSERT INTO writing_submissions (practiced_date, task_type, test_name, prompt_text, essay_text, word_count, duration_sec, status)
            VALUES ('2026-12-\(day)', 'task2', 'T\(i)', 'Prompt \(i)', 'Essay \(i).', 250, 1200, 'submitted');
            INSERT INTO speaking_sessions (practiced_date, topic_title, status)
            VALUES ('2026-12-\(day)', 'Topic \(i)', 'recorded');
            """
        }
        seedSQL += "COMMIT;\nANALYZE;\n"
        IELTSTestSupport.executeRawSQL(at: dbURL.path, sql: seedSQL)

        let writingPlan = IELTSTestSupport.querySQL(
            at: dbURL.path,
            sql: """
            EXPLAIN QUERY PLAN
            SELECT id, practiced_date, task_type, image_paths_json, essay_text, word_count,
                   duration_sec, status, band_overall, tr_score, cc_score, lr_score, gra_score,
                   review_json, attempt_status
            FROM writing_submissions NOT INDEXED ORDER BY id ASC;
            """
        ) { $0.string(3) }
        XCTAssertFalse(writingPlan.isEmpty)
        XCTAssertFalse(
            writingPlan.contains { $0.uppercased().contains("TEMP B-TREE") },
            "writing_submissions scan must avoid TEMP B-TREE sort: \(writingPlan)"
        )

        let speakingPlan = IELTSTestSupport.querySQL(
            at: dbURL.path,
            sql: """
            EXPLAIN QUERY PLAN
            SELECT id, practiced_date, topic_title, status, band_overall, fc_score, lr_score, gra_score, p_score,
                   review_json, attempt_status
            FROM speaking_sessions NOT INDEXED ORDER BY id ASC;
            """
        ) { $0.string(3) }
        XCTAssertFalse(speakingPlan.isEmpty)
        XCTAssertFalse(
            speakingPlan.contains { $0.uppercased().contains("TEMP B-TREE") },
            "speaking_sessions scan must avoid TEMP B-TREE sort: \(speakingPlan)"
        )

        let materialPlan = IELTSTestSupport.querySQL(
            at: dbURL.path,
            sql: "EXPLAIN QUERY PLAN SELECT content_blocks_json FROM practice_materials WHERE log_id = 1 AND part = 1;"
        ) { $0.string(3) }
        XCTAssertTrue(
            materialPlan.contains { $0.uppercased().contains("USING INDEX") },
            "practice_materials lookup must use UNIQUE(log_id, part) index: \(materialPlan)"
        )
    }

    func testAgyLintSyntheticPopulationRuntimeMeasurement() throws {
        let dbURL = tempDir.appending(component: "agy_lint_runtime_bench.db", directoryHint: .notDirectory)
        let db = try DatabaseManager(path: dbURL.path)

        var seedSQL = "BEGIN;\n"
        for i in 1...10 {
            seedSQL += "INSERT INTO practice_logs (id, practiced_date, skill, test_name, raw_score, band_score) VALUES (\(i), '2026-12-01', 'reading', 'Bench Log \(i)', 34, 7.5);\n"
            for part in 1...3 {
                seedSQL += "INSERT INTO practice_materials (log_id, part, title, content_blocks_json) VALUES (\(i), \(part), 'Part \(part)', '[{\"id\":\"b1\",\"label\":\"A\",\"text\":\"Paragraph text for log \(i) part \(part).\"}]');\n"
            }
            for q in 1...20 {
                let anchor = q == 1 ? "{\"version\":1,\"block_id\":\"b1\",\"evidence_quote\":\"Paragraph text\"}" : "{}"
                seedSQL += "INSERT INTO question_items (log_id, q_num, part, correct_answer, is_correct, is_guessed, options_json, evidence_anchor_json) VALUES (\(i), \(q), 1, 'A', 1, 0, '[]', '\(anchor)');\n"
            }
        }
        let longPrompt = String(repeating: "Prompt context text. ", count: 40)
        for i in 1...25 {
            seedSQL += """
            INSERT INTO writing_submissions (
                id, practiced_date, task_type, test_name, prompt_text, image_paths_json, essay_text,
                word_count, duration_sec, status, band_overall, tr_score, cc_score, lr_score, gra_score, review_json
            ) VALUES (
                \(i), '2026-12-01', 'task2', 'Bench Writing \(i)', '\(longPrompt)', '[]', 'Technology reshapes daily life.',
                5, 600, 'graded', 7.0, 7, 7, 7, 7,
                '{"schema_version":1,"executive_diagnosis":"Solid structure.","criteria":[{"code":"TR","score":7,"summary":"Good"}],"sentences":[{"index":1,"paragraph_index":1,"original":"Technology reshapes daily life.","band7_rewrite":"Technology profoundly reshapes daily life."}]}'
            );
            INSERT INTO speaking_sessions (
                id, practiced_date, topic_title, status, band_overall, fc_score, lr_score, gra_score, p_score, review_json
            ) VALUES (
                \(i), '2026-12-01', 'Bench Speaking \(i)', 'graded', 7.0, 7, 7, 7, 7,
                '{"schema_version":1,"executive_diagnosis":"Clear delivery.","criteria":[{"code":"FC","score":7,"summary":"Fluent"}]}'
            );
            INSERT INTO speaking_turns (
                id, session_id, part, turn_order, examiner_question, user_transcript, analysis_json, model_answer_text
            ) VALUES (
                \(i), \(i), 1, 1, 'Question \(i)', 'I think it is very good.',
                '{"schema_version":1,"estimated_band":7.0,"summary":"Natural phrasing.","inline_annotations":[{"original_slice":"very good","category":"lexical","suggestion":"compelling","note":"Upgrade"}],"model_answer_highlights":["broaden my horizons"],"clippable_phrases":[{"phrase":"broaden my horizons","context":"Travel helps broaden my horizons.","meaning_hint":"开阔眼界"}]}',
                'Travel helps broaden my horizons.'
            );
            INSERT INTO review_drills (
                skill, writing_submission_id, payload_json, review_status
            ) VALUES (
                'writing', \(i),
                '{"schema_version":1,"template":"Urban planning should {{1}} public transit.","blanks":[{"index":1,"answer":"prioritize","accepted_answers":["prioritize"],"cue":"动词"}],"stimulus":{"kind":"transfer_prompt","instruction":"Fill in the blank"}}',
                'pending'
            );
            """
        }
        seedSQL += "COMMIT;\nANALYZE;\n"
        IELTSTestSupport.executeRawSQL(at: dbURL.path, sql: seedSQL)

        let start = CFAbsoluteTimeGetCurrent()
        let report = try db.runAgyLint()
        let elapsedMs = (CFAbsoluteTimeGetCurrent() - start) * 1000.0

        XCTAssertTrue(report.ok, "Synthetic populated DB must pass agy-lint: \(report.issues)")
        XCTAssertEqual(report.error_count, 0)
        XCTAssertEqual(report.warning_count, 0)
        XCTAssertEqual(report.rows_scanned["practice_logs"], 10)
        XCTAssertEqual(report.rows_scanned["question_items"], 200)
        XCTAssertEqual(report.rows_scanned["writing_submissions"], 25)
        XCTAssertEqual(report.rows_scanned["speaking_sessions"], 25)
        XCTAssertEqual(report.rows_scanned["speaking_turns"], 25)
        XCTAssertEqual(report.rows_scanned["review_drills"], 25)
        XCTAssertLessThan(elapsedMs, 5000.0, "runAgyLint took unexpectedly long: \(elapsedMs)ms")
    }

    func testObservabilityRecorderSingleEntryRingBufferAndCap() throws {
        let dbURL = tempDir.appending(component: "obs_ring_test.db", directoryHint: .notDirectory)
        let db = try DatabaseManager(path: dbURL.path)

        let recorder = ObservabilityRecorder(
            database: db,
            sessionId: "sess-ring-test",
            flushBatchSize: 100,
            flushIntervalSeconds: 60.0
        )

        recorder.recordUIEvent(
            type: .uiError,
            entityType: "practice",
            entityId: "err_net",
            meta: ["source": "practice", "code": "NET_503", "message": "Koolearn endpoint timed out"]
        )

        let single = recorder.recentErrorEvents(limit: 20)
        XCTAssertEqual(single.count, 1, ".uiError must push exactly 1 entry into recentErrors ring buffer")
        XCTAssertEqual(single[0].source, "practice")
        XCTAssertEqual(single[0].code, "NET_503")
        XCTAssertEqual(single[0].message, "Koolearn endpoint timed out")

        for i in 1...35 {
            recorder.recordRecentError(source: "unit", code: "E\(i)", message: "Error #\(i)")
        }
        let capped = recorder.recentErrorEvents(limit: 50)
        XCTAssertEqual(capped.count, 30, "Ring buffer must cap at 30 entries")
        XCTAssertEqual(capped.first?.code, "E35", "Recent errors must be returned newest-first")
        XCTAssertEqual(capped.last?.code, "E6")
    }

    func testKoolearnWebControllerIPCOriginAndNavigationDecisions() {
        let koolearnMainHTTPS = WebScriptMessageOrigin(
            isMainFrame: true, scheme: "https", host: "ielts.koolearn.com",
            url: URL(string: "https://ielts.koolearn.com/practice/")
        )
        let koolearnSubframe = WebScriptMessageOrigin(
            isMainFrame: false, scheme: "https", host: "ielts.koolearn.com",
            url: URL(string: "https://ielts.koolearn.com/practice/")
        )
        let koolearnHTTP = WebScriptMessageOrigin(
            isMainFrame: true, scheme: "http", host: "ielts.koolearn.com",
            url: URL(string: "http://ielts.koolearn.com/practice/")
        )
        let foreignOrigin = WebScriptMessageOrigin(
            isMainFrame: true, scheme: "https", host: "evil.example.com",
            url: URL(string: "https://evil.example.com/")
        )
        let loginAuthOrigin = WebScriptMessageOrigin(
            isMainFrame: true, scheme: "https", host: "login.koolearn.com",
            url: URL(string: "https://login.koolearn.com/sso/login")
        )

        XCTAssertTrue(KoolearnWebController.isAllowedScriptMessage(name: "ieltsWorkbenchAutoCapture", origin: koolearnMainHTTPS))
        XCTAssertTrue(KoolearnWebController.isAllowedScriptMessage(name: "ieltsWorkbenchSelection", origin: koolearnMainHTTPS))
        XCTAssertFalse(KoolearnWebController.isAllowedScriptMessage(name: "ieltsWorkbenchAutoCapture", origin: koolearnSubframe))
        XCTAssertFalse(KoolearnWebController.isAllowedScriptMessage(name: "ieltsWorkbenchAutoCapture", origin: koolearnHTTP))
        XCTAssertFalse(KoolearnWebController.isAllowedScriptMessage(name: "ieltsWorkbenchAutoCapture", origin: foreignOrigin))

        // Auth hosts may emit loginState, never capture/clip payloads.
        XCTAssertTrue(KoolearnWebController.isAllowedScriptMessage(name: "ieltsWorkbenchLoginState", origin: loginAuthOrigin))
        XCTAssertFalse(KoolearnWebController.isAllowedScriptMessage(name: "ieltsWorkbenchAutoCapture", origin: loginAuthOrigin))
        XCTAssertFalse(KoolearnWebController.isAllowedScriptMessage(name: "unknownChannel", origin: koolearnMainHTTPS))

        XCTAssertEqual(
            KoolearnWebController.navigationDecision(
                for: URL(string: "https://liuxue.koolearn.com/ielts/practice/listen/"),
                isMainFrame: true,
                isUserInitiatedLink: false
            ),
            .allow
        )
        XCTAssertEqual(
            KoolearnWebController.navigationDecision(
                for: URL(string: "https://external.example.com/help"),
                isMainFrame: true,
                isUserInitiatedLink: true
            ),
            .openExternally
        )
        XCTAssertEqual(
            KoolearnWebController.navigationDecision(
                for: URL(string: "https://untrusted.example.com/redirect"),
                isMainFrame: true,
                isUserInitiatedLink: false
            ),
            .cancel
        )
        XCTAssertEqual(
            KoolearnWebController.navigationDecision(
                for: URL(string: "file:///etc/passwd"),
                isMainFrame: true,
                isUserInitiatedLink: true
            ),
            .cancel
        )
        let dataURL = URL(string: "data:text/html,MARKER_MAINFRAME_DATA")
        let blobURL = URL(string: "blob:https://liuxue.koolearn.com/00000000-0000-0000-0000-000000000000")
        XCTAssertEqual(
            KoolearnWebController.navigationDecision(
                for: dataURL,
                isMainFrame: true,
                isUserInitiatedLink: false
            ),
            .cancel
        )
        XCTAssertEqual(
            KoolearnWebController.navigationDecision(
                for: dataURL,
                isMainFrame: true,
                isUserInitiatedLink: true
            ),
            .cancel
        )
        XCTAssertEqual(
            KoolearnWebController.navigationDecision(
                for: dataURL,
                isMainFrame: false,
                isUserInitiatedLink: false
            ),
            .allow
        )
        XCTAssertEqual(
            KoolearnWebController.navigationDecision(
                for: dataURL,
                isMainFrame: false,
                isUserInitiatedLink: true
            ),
            .allow
        )
        XCTAssertEqual(
            KoolearnWebController.navigationDecision(
                for: blobURL,
                isMainFrame: true,
                isUserInitiatedLink: false
            ),
            .cancel
        )
        XCTAssertEqual(
            KoolearnWebController.navigationDecision(
                for: blobURL,
                isMainFrame: true,
                isUserInitiatedLink: true
            ),
            .cancel
        )
        XCTAssertEqual(
            KoolearnWebController.navigationDecision(
                for: blobURL,
                isMainFrame: false,
                isUserInitiatedLink: false
            ),
            .allow
        )
        XCTAssertEqual(
            KoolearnWebController.navigationDecision(
                for: blobURL,
                isMainFrame: false,
                isUserInitiatedLink: true
            ),
            .allow
        )

        XCTAssertTrue(KoolearnWebController.isBlockedAICorrectionURL(URL(string: "https://liuxue.koolearn.com/ielts/write/score/buy")))
        XCTAssertTrue(KoolearnWebController.isBlockedAICorrectionURL(URL(string: "https://liuxue.koolearn.com/ielts/write/score/buy/")))
        XCTAssertTrue(KoolearnWebController.isBlockedAICorrectionURL(URL(string: "https://liuxue.koolearn.com/ielts/write/score/success?orderId=1")))
        XCTAssertTrue(KoolearnWebController.isBlockedAICorrectionURL(URL(string: "https://ielts.koolearn.com/ielts/write/score/buy?scene=ielts")))
        XCTAssertTrue(KoolearnWebController.isBlockedAICorrectionURL(URL(string: "https://liuxue.koolearn.com/ielts/mock/success/writePay")))
        XCTAssertFalse(KoolearnWebController.isBlockedAICorrectionURL(URL(string: "https://liuxue.koolearn.com/ielts/write/4194.html?tab=my")))
        XCTAssertFalse(KoolearnWebController.isBlockedAICorrectionURL(URL(string: "https://liuxue.koolearn.com/ielts/write/result/?id=4194")))
        XCTAssertFalse(KoolearnWebController.isBlockedAICorrectionURL(URL(string: "https://liuxue.koolearn.com/ielts/write/answer/?id=4194")))
        XCTAssertFalse(KoolearnWebController.isBlockedAICorrectionURL(URL(string: "https://liuxue.koolearn.com/ielts/write/report/990202")))
        XCTAssertFalse(KoolearnWebController.isBlockedAICorrectionURL(URL(string: "https://liuxue.koolearn.com/ielts/newmock/result/?testResultId=123")))
        XCTAssertFalse(KoolearnWebController.isBlockedAICorrectionURL(URL(string: "https://example.com/ielts/write/score/buy")))
    }

    func testAdBlockRulesContentHashIdentifierAndADR0002Compliance() throws {
        let json = try XCTUnwrap(AdBlockRules.rulesJSON, "AdBlockRules.rulesJSON must be non-nil")
        XCTAssertTrue(AdBlockRules.identifier.hasPrefix("com.ieltsworkbench.koolearn.adblock."))
        XCTAssertEqual(AdBlockRules.identifier, AdBlockRules.contentIdentifier(forRulesJSON: json))
        XCTAssertNotEqual(
            AdBlockRules.contentIdentifier(forRulesJSON: json),
            AdBlockRules.contentIdentifier(forRulesJSON: "[]")
        )

        let parsed = try JSONSerialization.jsonObject(with: Data(json.utf8)) as? [[String: Any]]
        let rules = try XCTUnwrap(parsed)
        XCTAssertFalse(rules.isEmpty)

        // ADR-0002: zero Koolearn wordbook/dictionary network-blocking rules.
        let blockedFilters = rules.compactMap { rule -> String? in
            let action = (rule["action"] as? [String: Any])?["type"] as? String
            guard action == "block" else { return nil }
            return (rule["trigger"] as? [String: Any])?["url-filter"] as? String
        }
        for filter in blockedFilters {
            let lower = filter.lowercased()
            XCTAssertFalse(lower.contains("wordbook"), "Unexpected Koolearn wordbook network block: \(filter)")
            XCTAssertFalse(lower.contains("dict"), "Unexpected Koolearn dictionary network block: \(filter)")
        }
    }

    func testAttachmentStoreStreamingAtomicCommitAndADR0005SafeTTLPrune() throws {
        let dbURL = tempDir.appending(component: "attachments_test.db", directoryHint: .notDirectory)
        let store = AttachmentStore(databasePath: dbURL.path)
        let now = Date()

        // 1. Streaming atomic commit
        let payload = Data("streamed-listening-audio-payload-12345".utf8)
        let tmpURL = try store.prepareStreamingTempFileURL(prefix: "stream")
        try payload.write(to: tmpURL)
        let digest = SHA256.hash(data: payload)
        let remoteKeepFresh = "https://chuguo-cos.koocdn.com/ielts/fresh_prefetch.mp3"

        let freshRel = try store.commitStreamedCachedMedia(
            tempFileURL: tmpURL,
            sha256Digest: digest,
            byteCount: Int64(payload.count),
            kind: .audio,
            preferredExtension: "mp3",
            remoteURL: remoteKeepFresh,
            now: now
        )
        XCTAssertFalse(FileManager.default.fileExists(atPath: tmpURL.path), "Temp file must be atomically moved on commit")
        let resolvedFresh = try XCTUnwrap(store.existingFileURL(forRelativePath: freshRel))
        XCTAssertEqual(try Data(contentsOf: resolvedFresh), payload)
        XCTAssertEqual(store.cachedRelativePath(forRemoteURL: remoteKeepFresh, now: now), freshRel)
        XCTAssertNotNil(store.cachedMediaLastAccessedAt(forRemoteURL: remoteKeepFresh))

        // 2. Two older cached files: one referenced by remote URL (ADR-0005), one completely unreferenced.
        let oldTime = now.addingTimeInterval(-(AttachmentStore.defaultStalePrefetchTTL + 3600))
        let remoteReferenced = "https://chuguo-cos.koocdn.com/ielts/remote_referenced.mp3"
        let remoteOrphan = "https://chuguo-cos.koocdn.com/ielts/stale_orphan.mp3"

        let tmpRef = try store.prepareStreamingTempFileURL(prefix: "ref")
        let refBytes = Data("remote-referenced-audio-payload".utf8)
        try refBytes.write(to: tmpRef)
        let refRel = try store.commitStreamedCachedMedia(
            tempFileURL: tmpRef,
            sha256Digest: SHA256.hash(data: refBytes),
            byteCount: Int64(refBytes.count),
            kind: .audio,
            preferredExtension: "mp3",
            remoteURL: remoteReferenced,
            now: oldTime
        )

        let tmpOrphan = try store.prepareStreamingTempFileURL(prefix: "orphan")
        let orphanBytes = Data("stale-unreferenced-prefetch-payload".utf8)
        try orphanBytes.write(to: tmpOrphan)
        let orphanRel = try store.commitStreamedCachedMedia(
            tempFileURL: tmpOrphan,
            sha256Digest: SHA256.hash(data: orphanBytes),
            byteCount: Int64(orphanBytes.count),
            kind: .audio,
            preferredExtension: "mp3",
            remoteURL: remoteOrphan,
            now: oldTime
        )

        // Backdate on-disk mtimes for the two older files so minimumAgeSeconds allows eviction of true orphans.
        for rel in [refRel, orphanRel] {
            if let fileURL = store.resolveAbsoluteURL(forRelativePath: rel) {
                try FileManager.default.setAttributes([.modificationDate: oldTime], ofItemAtPath: fileURL.path)
            }
        }

        let prunedCount = store.pruneOrphanAttachments(
            referencedPaths: [],
            referencedRemoteURLs: [remoteReferenced],
            minimumAgeSeconds: 60,
            stalePrefetchTTL: AttachmentStore.defaultStalePrefetchTTL,
            now: now
        )

        XCTAssertEqual(prunedCount, 1, "Only the stale completely-unreferenced orphan should be pruned")
        XCTAssertNotNil(store.existingFileURL(forRelativePath: freshRel), "Fresh prefetch within TTL must be preserved")
        XCTAssertNotNil(store.existingFileURL(forRelativePath: refRel), "File referenced by remote URL must be preserved (ADR-0005)")
        XCTAssertNil(store.existingFileURL(forRelativePath: orphanRel), "Stale unreferenced orphan must be pruned")
    }

    func testAttachmentStorePayloadReuseStreamedCommitAndErrorCleanup() throws {
        let fm = FileManager.default
        let dbURL = tempDir.appending(component: "attachments_commit_helpers.db", directoryHint: .notDirectory)
        let store = AttachmentStore(databasePath: dbURL.path)

        // 1. Payload save + fast-path reuse keeps the same inode, records remote URL, and bumps mutation epoch.
        let imagePayload = Data("synthetic-chart-image-bytes-for-reuse-test".utf8)
        let epochBeforeFirstSave = AttachmentStore.currentMutationEpoch
        let firstRel = try store.saveAttachment(data: imagePayload, kind: .image, preferredExtension: " .PNG ")
        XCTAssertTrue(firstRel.hasPrefix("attachments/images/"))
        XCTAssertTrue(firstRel.hasSuffix(".png"))
        XCTAssertNotEqual(AttachmentStore.currentMutationEpoch, epochBeforeFirstSave)

        let storedImageURL = try XCTUnwrap(store.existingFileURL(forRelativePath: firstRel))
        let initialInode = (try fm.attributesOfItem(atPath: storedImageURL.path)[.systemFileNumber] as? NSNumber)?.uint64Value
        XCTAssertNotNil(initialInode)

        let reuseRemoteURL = "https://chuguo-cos.koocdn.com/ielts/reused_chart.png"
        let epochBeforeReuse = AttachmentStore.currentMutationEpoch
        let reusedRel = try store.saveAndRecordCachedMedia(
            data: imagePayload,
            kind: .image,
            preferredExtension: "png",
            remoteURL: reuseRemoteURL
        )
        XCTAssertEqual(reusedRel, firstRel)
        XCTAssertNotEqual(AttachmentStore.currentMutationEpoch, epochBeforeReuse)
        let reusedInode = (try fm.attributesOfItem(atPath: storedImageURL.path)[.systemFileNumber] as? NSNumber)?.uint64Value
        XCTAssertEqual(reusedInode, initialInode, "Fast-path payload reuse must keep the existing file in place")
        XCTAssertEqual(store.cachedRelativePath(forRemoteURL: reuseRemoteURL), firstRel)

        let imagesDir = store.attachmentsDirectoryURL.appending(component: "images", directoryHint: .isDirectory)
        let leftoverImageTemps = try fm.contentsOfDirectory(at: imagesDir, includingPropertiesForKeys: nil)
            .filter { $0.lastPathComponent.hasSuffix(".tmp") }
        XCTAssertTrue(leftoverImageTemps.isEmpty, "Payload reuse must not leave temporary files behind")

        // 2. Streamed atomic commit with explicit timestamp and matching-size reuse on subsequent commit.
        let audioPayload = Data("streamed-audio-bytes-for-atomic-commit".utf8)
        let audioDigest = SHA256.hash(data: audioPayload)
        let t1 = Date(timeIntervalSince1970: 1_710_000_000)
        let t2 = Date(timeIntervalSince1970: 1_710_010_000)
        let remote1 = "https://chuguo-cos.koocdn.com/ielts/stream_commit_1.mp3"
        let remote2 = "https://chuguo-cos.koocdn.com/ielts/stream_commit_2.mp3"

        let streamTmp1 = try store.prepareStreamingTempFileURL(prefix: "commit1")
        try audioPayload.write(to: streamTmp1)
        let streamedRel1 = try store.commitStreamedCachedMedia(
            tempFileURL: streamTmp1,
            sha256Digest: audioDigest,
            byteCount: Int64(audioPayload.count),
            kind: .audio,
            preferredExtension: "MP3",
            remoteURL: remote1,
            now: t1
        )
        XCTAssertFalse(fm.fileExists(atPath: streamTmp1.path))
        let storedAudioURL = try XCTUnwrap(store.existingFileURL(forRelativePath: streamedRel1))
        let audioInode1 = (try fm.attributesOfItem(atPath: storedAudioURL.path)[.systemFileNumber] as? NSNumber)?.uint64Value
        XCTAssertEqual(store.cachedMediaLastAccessedAt(forRemoteURL: remote1), t1)

        let streamTmp2 = try store.prepareStreamingTempFileURL(prefix: "commit2")
        try audioPayload.write(to: streamTmp2)
        let streamedRel2 = try store.commitStreamedCachedMedia(
            tempFileURL: streamTmp2,
            sha256Digest: audioDigest,
            byteCount: Int64(audioPayload.count),
            kind: .audio,
            preferredExtension: "mp3",
            remoteURL: remote2,
            now: t2
        )
        XCTAssertEqual(streamedRel2, streamedRel1)
        XCTAssertFalse(fm.fileExists(atPath: streamTmp2.path), "Duplicate streamed temp file must be removed on reuse")
        let audioInode2 = (try fm.attributesOfItem(atPath: storedAudioURL.path)[.systemFileNumber] as? NSNumber)?.uint64Value
        XCTAssertEqual(audioInode2, audioInode1, "Matching-size streamed commit must reuse existing target file")
        XCTAssertEqual(store.cachedRelativePath(forRemoteURL: remote2, now: t2), streamedRel1)
        XCTAssertEqual(store.cachedMediaLastAccessedAt(forRemoteURL: remote2), t2)

        // 3. Directory creation failure cleans up streamed temp file and wraps in writeFailed.
        let dirFailBase = tempDir.appending(component: "dir_fail_case", directoryHint: .isDirectory)
        let dirFailStore = AttachmentStore(databasePath: dirFailBase.appending(component: "test.db", directoryHint: .notDirectory).path)
        try fm.createDirectory(at: dirFailStore.attachmentsDirectoryURL, withIntermediateDirectories: true)
        let blockedAudioDir = dirFailStore.attachmentsDirectoryURL.appending(component: "audio", directoryHint: .notDirectory)
        try Data("blocker".utf8).write(to: blockedAudioDir)

        let dirFailTmp = try dirFailStore.prepareStreamingTempFileURL(prefix: "dirfail")
        try audioPayload.write(to: dirFailTmp)
        XCTAssertTrue(fm.fileExists(atPath: dirFailTmp.path))
        do {
            _ = try dirFailStore.commitStreamedCachedMedia(
                tempFileURL: dirFailTmp,
                sha256Digest: audioDigest,
                byteCount: Int64(audioPayload.count),
                kind: .audio,
                preferredExtension: "mp3",
                now: t1
            )
            XCTFail("Expected writeFailed when target directory creation is blocked")
        } catch AttachmentStoreError.writeFailed {
            // expected
        } catch {
            XCTFail("Expected AttachmentStoreError.writeFailed, got \(error)")
        }
        XCTAssertFalse(fm.fileExists(atPath: dirFailTmp.path), "Streamed temp file must be removed when directory creation fails")

        do {
            _ = try dirFailStore.saveAttachment(data: audioPayload, kind: .audio, preferredExtension: "mp3")
            XCTFail("Expected writeFailed when persistPayload directory creation is blocked")
        } catch AttachmentStoreError.writeFailed {
            // expected
        } catch {
            XCTFail("Expected AttachmentStoreError.writeFailed, got \(error)")
        }

        // 4. Locked commit failure cleans up temp files and preserves AttachmentStoreError.lockFailed.
        let lockFailBase = tempDir.appending(component: "lock_fail_case", directoryHint: .isDirectory)
        let lockFailStore = AttachmentStore(databasePath: lockFailBase.appending(component: "test.db", directoryHint: .notDirectory).path)
        try fm.createDirectory(at: lockFailStore.attachmentsDirectoryURL, withIntermediateDirectories: true)
        let lockBlockerDir = lockFailStore.attachmentsDirectoryURL.appending(component: ".media_url_index.lock", directoryHint: .isDirectory)
        try fm.createDirectory(at: lockBlockerDir, withIntermediateDirectories: true)

        let lockFailStreamTmp = try lockFailStore.prepareStreamingTempFileURL(prefix: "lockfail")
        try audioPayload.write(to: lockFailStreamTmp)
        do {
            _ = try lockFailStore.commitStreamedCachedMedia(
                tempFileURL: lockFailStreamTmp,
                sha256Digest: audioDigest,
                byteCount: Int64(audioPayload.count),
                kind: .audio,
                preferredExtension: "mp3",
                now: t1
            )
            XCTFail("Expected lockFailed when media index lock path is a directory")
        } catch AttachmentStoreError.lockFailed {
            // expected
        } catch {
            XCTFail("Expected AttachmentStoreError.lockFailed, got \(error)")
        }
        XCTAssertFalse(fm.fileExists(atPath: lockFailStreamTmp.path), "Streamed temp file must be cleaned up on commit failure")

        do {
            _ = try lockFailStore.saveAttachment(data: audioPayload, kind: .audio, preferredExtension: "mp3")
            XCTFail("Expected lockFailed when persistPayload cannot acquire media index lock")
        } catch AttachmentStoreError.lockFailed {
            // expected
        } catch {
            XCTFail("Expected AttachmentStoreError.lockFailed, got \(error)")
        }
        let lockFailAudioDir = lockFailStore.attachmentsDirectoryURL.appending(component: "audio", directoryHint: .isDirectory)
        let leftoverLockFailTemps = try fm.contentsOfDirectory(at: lockFailAudioDir, includingPropertiesForKeys: nil)
            .filter { $0.lastPathComponent.hasSuffix(".tmp") }
        XCTAssertTrue(leftoverLockFailTemps.isEmpty, "Staged payload temp file must be cleaned up on commit failure")
    }

    func testKoolearnMediaDownloaderPriorityPromotionAndAuthRefreshBeforeCooldown() async {
        let promo = await KoolearnMediaDownloader.verifySingleFlightPriorityPromotion()
        XCTAssertTrue(promo.promotedBeforeBlockerFinished, "userSave joining proactivePrefetch must promote immediately")
        XCTAssertEqual(promo.userSaveResult, "attachments/audio/promoted_ok.mp3")
        XCTAssertEqual(promo.totalAttempts, 1, "Single-flight deduplication must execute only 1 download attempt")

        let auth = await KoolearnMediaDownloader.verifyAuthRefreshBeforeCooldown()
        XCTAssertTrue(auth.succeededAfterRefresh, "401/403 must refresh WebKit cookies once and succeed")
        XCTAssertEqual(auth.refreshCalls, 1)
        XCTAssertFalse(auth.gateInCooldownAfterSuccess, "Recovered auth refresh must not trip proactive cooldown")
    }

    func testKoolearnMediaDownloaderParallelSpeakingDurationProbingAndEquivalence() async throws {
        let benchStore = AttachmentStore(databasePath: tempDir.appending(component: "speaking_probe_bench.db", directoryHint: .notDirectory).path)
        let bench = await KoolearnMediaDownloader.verifyParallelSpeakingDurationProbing(attachmentStore: benchStore)
        XCTAssertEqual(bench.uniqueProbeCalls, 12, "Duration probing must deduplicate by local relative path and skip pre-populated durations")
        XCTAssertEqual(bench.maxPerPathProbeCalls, 1, "Each unique local audio path must be probed at most once")
        XCTAssertGreaterThanOrEqual(bench.peakConcurrency, 2, "Speaking duration probing must run concurrently and fail if reverted to sequential execution")
        XCTAssertLessThanOrEqual(bench.peakConcurrency, bench.concurrencyCap, "Speaking duration probing must stay bounded by its concurrency cap")
        XCTAssertLessThan(
            bench.elapsedMs,
            bench.sequentialFloorMs * 0.75,
            "Parallel duration probing elapsed (\(bench.elapsedMs) ms) must beat sequential floor (\(bench.sequentialFloorMs) ms)"
        )
        XCTAssertTrue(bench.allDurationsMatched, "Probed durations must be applied back to every matching prompt and user slot")
        XCTAssertTrue(bench.preservedExistingDurations, "Pre-existing speaking audio durations must remain unchanged")

        let realStore = AttachmentStore(databasePath: tempDir.appending(component: "speaking_probe_real.db", directoryHint: .notDirectory).path)
        let rel05 = try realStore.saveAttachment(data: IELTSTestSupport.makeSilentWAVData(durationSeconds: 0.5), kind: .audio, preferredExtension: "wav")
        let rel10 = try realStore.saveAttachment(data: IELTSTestSupport.makeSilentWAVData(durationSeconds: 1.0), kind: .audio, preferredExtension: "wav")
        let remote15URL = "https://chuguo-cos.koocdn.com/ielts/speaking_real_15.wav"
        let rel15 = try realStore.saveAndRecordCachedMedia(
            data: IELTSTestSupport.makeSilentWAVData(durationSeconds: 1.5),
            kind: .audio,
            preferredExtension: "wav",
            remoteURL: remote15URL
        )

        let draft = CapturedSpeakingDraft(
            topicTitle: "Speaking Real WAV Probe",
            partScope: "Part 1-3",
            questions: [
                CapturedSpeakingQuestionDraft(part: 1, turnOrder: 1, questionAudioLocalPath: rel05, userAudioLocalPath: rel10),
                CapturedSpeakingQuestionDraft(part: 2, turnOrder: 2, questionAudioLocalPath: rel05, userAudioUrl: remote15URL),
                CapturedSpeakingQuestionDraft(
                    part: 3, turnOrder: 3,
                    questionAudioLocalPath: rel10, questionAudioDurationSec: 9.99,
                    userAudioLocalPath: rel15
                ),
            ],
            sourceUrl: "https://liuxue.koolearn.com/ielts/speaking/result/?id=9910"
        )

        let outcome = await KoolearnMediaDownloader.cacheMediaIfNeeded(for: .speaking(draft), attachmentStore: realStore)
        XCTAssertEqual(outcome.cacheHitCount, 1)
        XCTAssertEqual(outcome.downloadedCount, 0)
        XCTAssertEqual(outcome.failedCount, 0)
        guard case .speaking(let updated) = outcome.draft else {
            XCTFail("Expected speaking draft from cacheMediaIfNeeded")
            return
        }
        XCTAssertEqual(updated.questions.count, 3)
        XCTAssertEqual(updated.questions[0].questionAudioLocalPath, rel05)
        XCTAssertEqual(try XCTUnwrap(updated.questions[0].questionAudioDurationSec), 0.5, accuracy: 0.05)
        XCTAssertEqual(updated.questions[0].userAudioLocalPath, rel10)
        XCTAssertEqual(try XCTUnwrap(updated.questions[0].userAudioDurationSec), 1.0, accuracy: 0.05)

        XCTAssertEqual(updated.questions[1].questionAudioLocalPath, rel05)
        XCTAssertEqual(try XCTUnwrap(updated.questions[1].questionAudioDurationSec), 0.5, accuracy: 0.05)
        XCTAssertEqual(updated.questions[1].userAudioLocalPath, rel15)
        XCTAssertEqual(try XCTUnwrap(updated.questions[1].userAudioDurationSec), 1.5, accuracy: 0.05)

        XCTAssertEqual(updated.questions[2].questionAudioLocalPath, rel10)
        XCTAssertEqual(try XCTUnwrap(updated.questions[2].questionAudioDurationSec), 9.99, accuracy: 0.001)
        XCTAssertEqual(updated.questions[2].userAudioLocalPath, rel15)
        XCTAssertEqual(try XCTUnwrap(updated.questions[2].userAudioDurationSec), 1.5, accuracy: 0.05)
    }

    func testKoolearnMediaDownloaderPrefetchPoolSingleLookupAndStopConditions() async {
        let res = await KoolearnMediaDownloader.verifyPrefetchPoolSingleCacheLookupAndStopConditions()
        XCTAssertEqual(res.maxCacheLookupPerUniqueURL, 1, "prefetchMedia must perform at most one cachedRelativePath lookup per unique URL")
        XCTAssertEqual(res.dispatchedUncachedCount, 6, "prefetchMedia must dispatch only unique uncached URLs")
        XCTAssertEqual(res.poolPeakConcurrency, 2, "prefetchMedia must use the bounded worker pool with maxConcurrency = 2")
        XCTAssertTrue(res.stoppedOnProactivePaused, "prefetchMedia must immediately stop and cancel remaining jobs on proactivePaused cooldown")
        XCTAssertTrue(res.stoppedOnBudgetExhausted, "prefetchMedia must immediately stop and cancel remaining jobs on proactiveBudgetExhausted")
        XCTAssertTrue(res.stoppedOnHTTP401, "prefetchMedia must immediately stop and cancel remaining jobs on HTTP 401")
        XCTAssertTrue(res.stoppedOnHTTP429, "prefetchMedia must immediately stop and cancel remaining jobs on HTTP 429")
        XCTAssertTrue(res.stoppedOnCancellation, "prefetchMedia must immediately stop and cancel remaining jobs on CancellationError")
        XCTAssertTrue(res.continuedOnNonFatalError, "prefetchMedia must continue remaining jobs after non-fatal errors")
    }

    func testObsSanitizerPreservesDomainKeysAndRedactsSecretsOnly() {
        let meta: [String: String] = [
            "drill_session_id": "ds-101",
            "speaking_session_id": "ss-202",
            "play_session_id": "ps-303",
            "session_id": "sess-404",
            "user_answer": "renewable energy",
            "user_input": "mitigate carbon emissions",
            "user_transcript": "I lived in Shanghai for five years.",
            "shortcut_key": "cmd+1",
            "field_key": "q_14_blank",
            "passage_key": "read:4220",
            "password": "hunter2",
            "auth_token": "tok_secret_123",
            "session_token": "st_secret_456",
            "session_cookie": "sc_secret_789",
            "api_key": "ak_secret_000",
            "xdf_sid": "sid_secret_111",
            "credit_card": "4111-1111-1111-1111",
            "sms_code": "839201",
        ]
        let sanitized = ObsSanitizer.sanitizeMetaDictionary(meta) ?? [:]
        for preserved in [
            "drill_session_id", "speaking_session_id", "play_session_id", "session_id",
            "user_answer", "user_input", "user_transcript", "shortcut_key", "field_key", "passage_key",
        ] {
            XCTAssertEqual(sanitized[preserved], meta[preserved], "Expected \(preserved) to be preserved without redaction")
        }
        for redacted in [
            "password", "auth_token", "session_token", "session_cookie",
            "api_key", "xdf_sid", "credit_card", "sms_code",
        ] {
            XCTAssertEqual(sanitized[redacted], "REDACTED", "Expected \(redacted) to be redacted")
        }
        let longEssay = String(repeating: "session=keep user=alice ", count: 50)
        XCTAssertGreaterThan(longEssay.count, 512)
        XCTAssertEqual(ObsSanitizer.capLearningContent(longEssay), longEssay, "Learning content >512 chars must not be truncated or redacted")
    }

    func testObsSanitizerDefaultRedactsUnmatchedKeysAndRelativeURLQueries() {
        let meta: [String: String] = [
            "endpoint": "https://example.invalid/api?token=DUMMY_MARKER_TOKEN&id=4220",
            "relative_endpoint": "/api/submit?xdf_sid=DUMMY_MARKER_SID&id=4220&tab=passage2#access_token=DUMMY_FRAG&section=1",
            "note": "Bearer DUMMY_MARKER_BEARER",
            "label": "user@example.invalid",
            "field_key": "contact 13812345678 q_14_blank",
            "passage_key": "read:4220",
            "question_code": "W_8801",
            "biz_status": "ERR_NET",
        ]
        let sanitized = ObsSanitizer.sanitizeMetaDictionary(meta) ?? [:]

        let endpoint = sanitized["endpoint"] ?? ""
        XCTAssertFalse(endpoint.contains("DUMMY_MARKER_TOKEN"), "Absolute URL query secret in endpoint must be redacted")
        XCTAssertTrue(endpoint.contains("token=REDACTED"))
        XCTAssertTrue(endpoint.contains("id=4220"), "Non-secret query parameter must be preserved")

        let relEndpoint = sanitized["relative_endpoint"] ?? ""
        XCTAssertFalse(relEndpoint.contains("DUMMY_MARKER_SID"), "Relative URL query secret must be redacted")
        XCTAssertFalse(relEndpoint.contains("DUMMY_FRAG"), "Relative URL fragment secret must be redacted")
        XCTAssertTrue(relEndpoint.contains("xdf_sid=REDACTED"))
        XCTAssertTrue(relEndpoint.contains("id=4220"), "Non-secret relative query param id must be preserved")
        XCTAssertTrue(relEndpoint.contains("tab=passage2"), "Non-secret relative query param tab must be preserved")
        XCTAssertTrue(relEndpoint.contains("section=1"), "Non-secret fragment param must be preserved")

        XCTAssertEqual(sanitized["note"], "Bearer REDACTED")
        XCTAssertEqual(sanitized["label"], "[REDACTED_EMAIL]")
        XCTAssertEqual(sanitized["field_key"], "contact [REDACTED_PHONE] q_14_blank")

        // Benign unmatched domain keys must remain intact.
        XCTAssertEqual(sanitized["passage_key"], "read:4220")
        XCTAssertEqual(sanitized["question_code"], "W_8801")
        XCTAssertEqual(sanitized["biz_status"], "ERR_NET")
    }

    func testObsSanitizerMetaJSONAndRecorderDraftOverloadsRedactSecrets() async throws {
        // 1. Direct sanitizeMetaJSON verification (nested objects, arrays, sensitive keys, empty objects, idempotency).
        XCTAssertNil(ObsSanitizer.sanitizeMetaJSON(nil))
        XCTAssertNil(ObsSanitizer.sanitizeMetaJSON(""))
        XCTAssertNil(ObsSanitizer.sanitizeMetaJSON("{}"))
        XCTAssertNil(ObsSanitizer.sanitizeMetaJSON("  {   }  "))

        let rawNestedJSON = """
        {
            "endpoint": "/api/submit?token=DUMMY_MARKER_TOKEN&id=4220",
            "note": "Bearer DUMMY_MARKER_BEARER",
            "label": "user@example.invalid",
            "auth_token": "DUMMY_SECRET_KEY_VALUE",
            "nested": {
                "field_key": "phone 13812345678",
                "items": ["https://example.invalid/x?secret=DUMMY_ARR_SECRET&keep=1", "ok"]
            },
            "passage_key": "read:4220",
            "count": 3
        }
        """
        let cleanJSON = try XCTUnwrap(ObsSanitizer.sanitizeMetaJSON(rawNestedJSON))
        for secret in ["DUMMY_MARKER_TOKEN", "DUMMY_MARKER_BEARER", "user@example.invalid", "DUMMY_SECRET_KEY_VALUE", "13812345678", "DUMMY_ARR_SECRET"] {
            XCTAssertFalse(cleanJSON.contains(secret), "Secret \(secret) must not appear in sanitized metaJSON: \(cleanJSON)")
        }
        XCTAssertTrue(cleanJSON.contains("id=4220"))
        XCTAssertTrue(cleanJSON.contains("keep=1"))
        XCTAssertTrue(cleanJSON.contains("read:4220"))
        XCTAssertEqual(ObsSanitizer.sanitizeMetaJSON(cleanJSON), cleanJSON, "sanitizeMetaJSON must be idempotent")

        // 2. End-to-end verification across ObservabilityRecorder draft overloads persisted to SQLite.
        let dbURL = tempDir.appending(component: "obs_raw_meta_json_sanitize.db", directoryHint: .notDirectory)
        let db = try DatabaseManager(path: dbURL.path)
        let sessionId = "sess-raw-meta-json"
        let recorder = ObservabilityRecorder(
            database: db, sessionId: sessionId, flushBatchSize: 100, flushIntervalSeconds: 60.0
        )

        let rawDraftMeta = #"{"endpoint":"https://example.invalid/api?token=DUMMY_MARKER_TOKEN&id=4220","note":"Bearer DUMMY_MARKER_BEARER","label":"user@example.invalid","field_key":"13812345678","passage_key":"read:4220"}"#
        let longEssay = "Academic essay discussing privacy and emails like student@example.com. "
            + String(repeating: "Furthermore, clean energy policy matters. ", count: 16)
        XCTAssertGreaterThan(longEssay.count, 512)

        recorder.recordUIEvent(ObsUIEventDraft(
            sessionId: sessionId,
            rawEventType: ObsUIEventType.webSubmit.rawValue,
            entityType: "koolearn_reading",
            entityId: "4220",
            metaJSON: rawDraftMeta
        ))
        recorder.recordInputEvent(ObsInputEventDraft(
            sessionId: sessionId,
            source: "koolearn_web",
            surface: "koolearn.writing",
            fieldName: "web_draft_snapshot",
            action: "draft_snapshot",
            entityType: "koolearn_writing",
            entityId: "8801",
            contentText: longEssay,
            metaJSON: rawDraftMeta
        ))
        recorder.recordAudioEvent(ObsAudioEventDraft(
            sessionId: sessionId,
            playSessionId: "ps-raw-1",
            action: .play,
            metaJSON: rawDraftMeta
        ))
        recorder.recordCaptureRun(ObsCaptureRunDraft(
            sessionId: sessionId,
            sourceUrl: "https://liuxue.koolearn.com/ielts/read/answer/?id=4220&token=DUMMY_CAPTURE_TOKEN",
            pageKind: "reading_result",
            outcome: .saved,
            metaJSON: rawDraftMeta
        ))
        recorder.recordPerfSample(ObsPerfSampleDraft(
            sessionId: sessionId,
            sampleKind: .trace,
            metricName: ObsPerfMetricName.spanDurationMs,
            value: 14.5,
            unit: "ms",
            metaJSON: rawDraftMeta
        ))

        _ = await recorder.flushNow()

        func assertRedactedMetaJSON(_ metaJSON: String?, label: String) {
            let meta = metaJSON ?? ""
            XCTAssertFalse(meta.isEmpty, "\(label) meta_json must be non-empty")
            for secret in ["DUMMY_MARKER_TOKEN", "DUMMY_MARKER_BEARER", "user@example.invalid", "13812345678"] {
                XCTAssertFalse(meta.contains(secret), "\(label) leaked \(secret): \(meta)")
            }
            XCTAssertTrue(meta.contains("token=REDACTED"), "\(label) expected redacted URL token: \(meta)")
            XCTAssertTrue(meta.contains("id=4220"), "\(label) expected preserved non-secret query param: \(meta)")
            XCTAssertTrue(meta.contains("Bearer REDACTED"), "\(label) expected redacted Bearer token: \(meta)")
            XCTAssertTrue(meta.contains("[REDACTED_EMAIL]"), "\(label) expected redacted email: \(meta)")
            XCTAssertTrue(meta.contains("[REDACTED_PHONE]"), "\(label) expected redacted phone: \(meta)")
            XCTAssertTrue(meta.contains("read:4220"), "\(label) expected preserved benign domain key: \(meta)")
        }

        let uiRows = try db.fetchObservabilityEvents(sessionID: sessionId)
        XCTAssertEqual(uiRows.count, 1)
        assertRedactedMetaJSON(uiRows[0].meta_json, label: "obs_ui_events")

        let inputRows = try db.fetchObservabilityInputEvents(sessionID: sessionId)
        XCTAssertEqual(inputRows.count, 1)
        assertRedactedMetaJSON(inputRows[0].meta_json, label: "obs_input_events")
        XCTAssertEqual(inputRows[0].content_text, longEssay, "Learning contentText >512 chars must remain untouched")

        let audioRows = try db.fetchObservabilityAudioEvents(sessionID: sessionId)
        XCTAssertEqual(audioRows.count, 1)
        assertRedactedMetaJSON(audioRows[0].meta_json, label: "obs_audio_events")

        let captureRows = try db.fetchObservabilityRuns(sessionID: sessionId)
        XCTAssertEqual(captureRows.count, 1)
        XCTAssertFalse(captureRows[0].source_url.contains("DUMMY_CAPTURE_TOKEN"))
        assertRedactedMetaJSON(captureRows[0].meta_json, label: "obs_capture_runs")

        // Query obs_perf_samples meta_json directly via SQLite3.
        let perfMetas = IELTSTestSupport.querySQL(
            at: dbURL.path,
            sql: "SELECT meta_json FROM obs_perf_samples WHERE session_id = ?;",
            parameters: [sessionId]
        ) { $0.optionalString(0) }.compactMap { $0 }
        XCTAssertEqual(perfMetas.count, 1)
        assertRedactedMetaJSON(perfMetas.first, label: "obs_perf_samples")
    }

    func testObsSanitizerPreservesMetricKitCallStackTreeUpTo8KBWhileRedactingSecretsAndFastPathParity() async throws {
        // 1. MetricKit ~6KB call_stack_tree must NOT be truncated to 512 chars, while embedded secrets are still redacted.
        let frameBlock = String(repeating: "frame#IELTSWorkbench+0x1a2b ", count: 200) // ~5600 chars
        let stackWithSecret = "\(frameBlock)url=https://example.invalid/crash?token=DUMMY_STACK_TOK&id=7 contact=dev@example.invalid"
        XCTAssertGreaterThan(stackWithSecret.count, 5000)
        XCTAssertLessThan(stackWithSecret.count, 8192)

        let sanitizedDict = ObsSanitizer.sanitizeMetaDictionary([
            "source": "metrickit",
            "diagnostic_kind": "crash",
            "call_stack_tree": stackWithSecret,
        ]) ?? [:]
        let cleanStackFromDict = try XCTUnwrap(sanitizedDict["call_stack_tree"])
        XCTAssertGreaterThan(cleanStackFromDict.count, 5000, "call_stack_tree must not be truncated to 512 chars in sanitizeMetaDictionary")
        XCTAssertFalse(cleanStackFromDict.contains("DUMMY_STACK_TOK"))
        XCTAssertFalse(cleanStackFromDict.contains("dev@example.invalid"))
        XCTAssertTrue(cleanStackFromDict.contains("token=REDACTED"))
        XCTAssertTrue(cleanStackFromDict.contains("[REDACTED_EMAIL]"))

        let encodedMetaJSON = try XCTUnwrap(ObsCompactJSON.encodeDictionary([
            "source": "metrickit",
            "diagnostic_kind": "hang",
            "call_stack_tree": stackWithSecret,
        ]))
        let sanitizedMetaJSON = try XCTUnwrap(ObsSanitizer.sanitizeMetaJSON(encodedMetaJSON))
        let parsedSanitized = try XCTUnwrap(
            try JSONSerialization.jsonObject(with: Data(sanitizedMetaJSON.utf8)) as? [String: Any]
        )
        let cleanStackFromJSON = try XCTUnwrap(parsedSanitized["call_stack_tree"] as? String)
        XCTAssertGreaterThan(cleanStackFromJSON.count, 5000, "call_stack_tree must not be truncated to 512 chars in sanitizeMetaJSON")
        XCTAssertFalse(cleanStackFromJSON.contains("DUMMY_STACK_TOK"))
        XCTAssertFalse(cleanStackFromJSON.contains("dev@example.invalid"))
        XCTAssertTrue(cleanStackFromJSON.contains("token=REDACTED"))
        XCTAssertTrue(cleanStackFromJSON.contains("[REDACTED_EMAIL]"))

        // 2. Oversized call_stack_tree (>8192 chars) is bounded at 8192 chars.
        let oversizedStack = String(repeating: "x", count: 9500)
        let boundedDict = ObsSanitizer.sanitizeMetaDictionary(["call_stack_tree": oversizedStack]) ?? [:]
        XCTAssertEqual(boundedDict["call_stack_tree"]?.count, 8192)

        // 3. Clean compact JSON fast-path preserves exact JSON, while Unicode-escaped secrets still trigger slow-path redaction.
        let cleanCompact = #"{"from":"dashboard","passage_key":"read:4220","to":"review","trace_id":"tr_fast_1"}"#
        XCTAssertEqual(ObsSanitizer.sanitizeMetaJSON(cleanCompact), cleanCompact)
        let escapedEmailJSON = #"{"label":"user\u0040example.invalid","ok":"yes"}"#
        let redactedEscaped = try XCTUnwrap(ObsSanitizer.sanitizeMetaJSON(escapedEmailJSON))
        XCTAssertFalse(redactedEscaped.contains("example.invalid"))
        XCTAssertTrue(redactedEscaped.contains("[REDACTED_EMAIL]"))

        // 4. End-to-end: MetricKit recordPerfSamples + direct insertObservabilityBatch(alreadyNormalized: false) preserve call_stack_tree & redact secrets.
        let dbURL = tempDir.appending(component: "obs_call_stack_and_batch.db", directoryHint: .notDirectory)
        let db = try DatabaseManager(path: dbURL.path)
        let recorder = ObservabilityRecorder(
            database: db, sessionId: "sess-metrickit-stack", flushBatchSize: 100, flushIntervalSeconds: 60.0
        )
        recorder.recordPerfSamples([
            ObsPerfSampleDraft(
                sessionId: "sess-metrickit-stack",
                sampleKind: .stability,
                metricName: "metrickit_crash_diagnostic",
                value: 1,
                unit: "count",
                metaJSON: encodedMetaJSON
            ),
        ])
        _ = await recorder.flushNow()

        let directWritten = try db.insertObservabilityBatch(ObsBatch(
            perfSamples: [
                ObsPerfSampleDraft(
                    sessionId: "sess-metrickit-direct",
                    ts: "2026-12-24T00:00:00.000Z",
                    sampleKind: .fluidity,
                    metricName: ObsPerfMetricName.hangMs,
                    value: 420.0,
                    unit: "ms",
                    metaJSON: encodedMetaJSON
                ),
            ]
        ))
        XCTAssertEqual(directWritten, 1)

        let rows: [(String, String)] = IELTSTestSupport.querySQL(
            at: dbURL.path,
            sql: "SELECT session_id, meta_json FROM obs_perf_samples ORDER BY session_id ASC;"
        ) { row -> (String, String)? in
            guard let sid = row.optionalString(0), let meta = row.optionalString(1) else { return nil }
            return (sid, meta)
        }.compactMap { $0 }
        XCTAssertEqual(rows.count, 2)
        for (sid, meta) in rows {
            XCTAssertGreaterThan(meta.count, 5000, "Persisted call_stack_tree for \(sid) must not be truncated to 512 chars")
            XCTAssertFalse(meta.contains("DUMMY_STACK_TOK"), "Persisted \(sid) leaked stack token")
            XCTAssertFalse(meta.contains("dev@example.invalid"), "Persisted \(sid) leaked stack email")
            XCTAssertTrue(meta.contains("token=REDACTED"), "Persisted \(sid) missing REDACTED token")
            XCTAssertTrue(meta.contains("[REDACTED_EMAIL]"), "Persisted \(sid) missing REDACTED_EMAIL")
        }
    }

    func testObsSanitizerStructuredJSONArrayKeysAndQuoteSafeKVRedaction() async throws {
        // 1. 5 and 10 realistic MediaCacheFailureDetail items through sanitizeMetaDictionary and sanitizeMetaJSON.
        let allFailures: [KoolearnMediaDownloader.MediaCacheFailureDetail] = (1...12).map { idx in
            KoolearnMediaDownloader.MediaCacheFailureDetail(
                kind: idx % 2 == 0 ? "image" : "audio",
                host: "chuguo-cos.koocdn.com",
                path: "/ielts/cambridge19/test4/part\(idx)/asset_\(idx).mp3",
                errorCode: idx % 3 == 0 ? "http_503" : "timeout",
                httpStatus: idx % 3 == 0 ? 503 : 504,
                retries: 2,
                detail: "fetch failed for https://chuguo-cos.koocdn.com/p\(idx).mp3?token=MEDIA_TOK_\(idx)&id=\(idx) api_key=MEDIA_KEY_\(idx) contact=ops\(idx)@example.invalid"
            )
        }

        for count in [5, 10] {
            let encodedFailures = try XCTUnwrap(ObsCompactJSON.encode(Array(allFailures.prefix(count))))
            XCTAssertGreaterThan(encodedFailures.count, 512, "Test payload with \(count) media failures must exceed 512 chars")

            let sanitizedDict = ObsSanitizer.sanitizeMetaDictionary([
                "media_failed_count": "\(count)",
                "media_failures": encodedFailures,
            ]) ?? [:]
            let cleanFromDict = try XCTUnwrap(sanitizedDict["media_failures"])
            XCTAssertFalse(cleanFromDict.hasSuffix("…"), "media_failures (\(count) items) must not be ellipsis-truncated in sanitizeMetaDictionary")
            let parsedFromDict = try XCTUnwrap(
                try JSONSerialization.jsonObject(with: Data(cleanFromDict.utf8)) as? [[String: Any]]
            )
            XCTAssertEqual(parsedFromDict.count, count)
            XCTAssertFalse(cleanFromDict.contains("MEDIA_TOK_"))
            XCTAssertFalse(cleanFromDict.contains("MEDIA_KEY_"))
            XCTAssertFalse(cleanFromDict.contains("example.invalid"))
            XCTAssertTrue(cleanFromDict.contains("token=REDACTED"))
            XCTAssertTrue(cleanFromDict.contains("api_key=REDACTED"))
            XCTAssertTrue(cleanFromDict.contains("[REDACTED_EMAIL]"))

            let wrappedMetaJSON = try XCTUnwrap(ObsCompactJSON.encodeDictionary([
                "media_failed_count": "\(count)",
                "media_failures": encodedFailures,
            ]))
            let sanitizedMetaJSON = try XCTUnwrap(ObsSanitizer.sanitizeMetaJSON(wrappedMetaJSON))
            let outerDict = try XCTUnwrap(
                try JSONSerialization.jsonObject(with: Data(sanitizedMetaJSON.utf8)) as? [String: Any]
            )
            let cleanFromJSON = try XCTUnwrap(outerDict["media_failures"] as? String)
            XCTAssertFalse(cleanFromJSON.hasSuffix("…"), "media_failures (\(count) items) must not be ellipsis-truncated in sanitizeMetaJSON")
            let parsedFromJSON = try XCTUnwrap(
                try JSONSerialization.jsonObject(with: Data(cleanFromJSON.utf8)) as? [[String: Any]]
            )
            XCTAssertEqual(parsedFromJSON.count, count)
            XCTAssertFalse(cleanFromJSON.contains("MEDIA_TOK_"))
            XCTAssertFalse(cleanFromJSON.contains("MEDIA_KEY_"))
            XCTAssertFalse(cleanFromJSON.contains("example.invalid"))
        }

        // 2. 5 and 8 realistic CaptureBridgeRecentError items through sanitizeMetaJSON and ObservabilityRecorder.recordCaptureRun.
        let bridgeErrors: [CaptureBridgeRecentError] = (1...8).map { idx in
            CaptureBridgeRecentError(
                stage: "auto_capture_stage_\(idx)",
                name: "BridgeExtractError_\(idx)",
                msg: "DOM extract failed on https://liuxue.koolearn.com/api?id=\(idx)&token=BRIDGE_TOK_\(idx) Bearer BRIDGE_BEARER_\(idx) owner=bridge\(idx)@example.invalid"
            )
        }
        let fiveBridgeMeta = try XCTUnwrap(
            CaptureRunContext(
                sourceUrl: "https://liuxue.koolearn.com/ielts/read/result/?id=9001",
                pageKind: "reading_result",
                recentBridgeErrors: Array(bridgeErrors.prefix(5))
            ).makeMetaJSON()
        )
        let sanitizedFiveBridgeJSON = try XCTUnwrap(ObsSanitizer.sanitizeMetaJSON(fiveBridgeMeta))
        let parsedFiveOuter = try XCTUnwrap(
            try JSONSerialization.jsonObject(with: Data(sanitizedFiveBridgeJSON.utf8)) as? [String: Any]
        )
        let fiveBridgeArrStr = try XCTUnwrap(parsedFiveOuter["recent_bridge_errors"] as? String)
        XCTAssertFalse(fiveBridgeArrStr.hasSuffix("…"))
        let fiveBridgeArr = try XCTUnwrap(
            try JSONSerialization.jsonObject(with: Data(fiveBridgeArrStr.utf8)) as? [[String: Any]]
        )
        XCTAssertEqual(fiveBridgeArr.count, 5)
        XCTAssertFalse(fiveBridgeArrStr.contains("BRIDGE_TOK_"))
        XCTAssertFalse(fiveBridgeArrStr.contains("BRIDGE_BEARER_"))
        XCTAssertFalse(fiveBridgeArrStr.contains("example.invalid"))
        XCTAssertTrue(fiveBridgeArrStr.contains("token=REDACTED"))
        XCTAssertTrue(fiveBridgeArrStr.contains("Bearer REDACTED"))
        XCTAssertTrue(fiveBridgeArrStr.contains("[REDACTED_EMAIL]"))

        let dbURL = tempDir.appending(component: "obs_structured_json_arrays.db", directoryHint: .notDirectory)
        let db = try DatabaseManager(path: dbURL.path)
        let recorder = ObservabilityRecorder(
            database: db, sessionId: "sess-structured-json", flushBatchSize: 100, flushIntervalSeconds: 60.0
        )
        let eightBridgeMeta = try XCTUnwrap(
            CaptureRunContext(
                sourceUrl: "https://liuxue.koolearn.com/ielts/read/result/?id=9002",
                pageKind: "reading_result",
                recentBridgeErrors: bridgeErrors
            ).makeMetaJSON()
        )
        recorder.recordCaptureRun(ObsCaptureRunDraft(
            sessionId: "sess-structured-json",
            sourceUrl: "https://liuxue.koolearn.com/ielts/read/result/?id=9002",
            pageKind: "reading_result",
            outcome: .parseError,
            metaJSON: eightBridgeMeta
        ))
        _ = await recorder.flushNow()

        let captureRows = try db.fetchObservabilityRuns(sessionID: "sess-structured-json")
        XCTAssertEqual(captureRows.count, 1)
        let persistedMeta = try XCTUnwrap(captureRows[0].meta_json)
        let persistedOuter = try XCTUnwrap(
            try JSONSerialization.jsonObject(with: Data(persistedMeta.utf8)) as? [String: Any]
        )
        let persistedBridgeStr = try XCTUnwrap(persistedOuter["recent_bridge_errors"] as? String)
        XCTAssertFalse(persistedBridgeStr.hasSuffix("…"))
        let persistedBridgeArr = try XCTUnwrap(
            try JSONSerialization.jsonObject(with: Data(persistedBridgeStr.utf8)) as? [[String: Any]]
        )
        XCTAssertEqual(persistedBridgeArr.count, 8)
        XCTAssertFalse(persistedBridgeStr.contains("BRIDGE_TOK_"))
        XCTAssertFalse(persistedBridgeStr.contains("BRIDGE_BEARER_"))
        XCTAssertFalse(persistedBridgeStr.contains("example.invalid"))

        // 3. Item-count cap (>10) and total serialized byte-budget trimming (>4096 bytes) drop trailing complete elements.
        let twelveCompactFailures = try XCTUnwrap(ObsCompactJSON.encode((1...12).map { idx in
            KoolearnMediaDownloader.MediaCacheFailureDetail(
                kind: "audio", host: "cdn.koocdn.com", path: "/p\(idx).mp3", errorCode: "timeout", retries: 1
            )
        }))
        let cappedCountStr = try XCTUnwrap(ObsSanitizer.sanitizeMetaDictionary(["media_failures": twelveCompactFailures])?["media_failures"])
        let cappedCountArr = try XCTUnwrap(
            try JSONSerialization.jsonObject(with: Data(cappedCountStr.utf8)) as? [[String: Any]]
        )
        XCTAssertEqual(cappedCountArr.count, 10, "Structured array must be capped at 10 complete items")

        let oversizedFailures = try XCTUnwrap(ObsCompactJSON.encode((1...10).map { idx in
            KoolearnMediaDownloader.MediaCacheFailureDetail(
                kind: "audio",
                host: "chuguo-cos.koocdn.com",
                path: "/ielts/oversized/part\(idx).mp3",
                errorCode: "http_503",
                httpStatus: 503,
                retries: 2,
                detail: "entry-\(idx) " + String(repeating: "d", count: 480)
            )
        }))
        XCTAssertGreaterThan(oversizedFailures.utf8.count, 4096)
        let trimmedBudgetStr = try XCTUnwrap(ObsSanitizer.sanitizeMetaDictionary(["media_failures": oversizedFailures])?["media_failures"])
        XCTAssertLessThanOrEqual(trimmedBudgetStr.utf8.count, 4096)
        XCTAssertFalse(trimmedBudgetStr.hasSuffix("…"))
        let trimmedBudgetArr = try XCTUnwrap(
            try JSONSerialization.jsonObject(with: Data(trimmedBudgetStr.utf8)) as? [[String: Any]]
        )
        XCTAssertGreaterThan(trimmedBudgetArr.count, 0)
        XCTAssertLessThan(trimmedBudgetArr.count, 10)
        XCTAssertEqual(trimmedBudgetArr.first?["path"] as? String, "/ielts/oversized/part1.mp3")

        // 4. Non-JSON text in a recognized key falls back to sanitizeText with 512-char limit; ordinary keys stay capped at 512.
        let nonJSONPayload = "not-json token=FALLBACK_TOK " + String(repeating: "z", count: 600)
        let nonJSONSanitized = try XCTUnwrap(ObsSanitizer.sanitizeMetaDictionary([
            "media_failures": nonJSONPayload,
            "ordinary_note": String(repeating: "n", count: 600),
        ]))
        let fallbackVal = try XCTUnwrap(nonJSONSanitized["media_failures"])
        XCTAssertEqual(fallbackVal.count, 512)
        XCTAssertTrue(fallbackVal.hasSuffix("…"))
        XCTAssertFalse(fallbackVal.contains("FALLBACK_TOK"))
        XCTAssertTrue(fallbackVal.contains("token=REDACTED"))
        let ordinaryVal = try XCTUnwrap(nonJSONSanitized["ordinary_note"])
        XCTAssertEqual(ordinaryVal.count, 512)
        XCTAssertTrue(ordinaryVal.hasSuffix("…"))

        // 5. kvSecretRegex preserves closing double and single quotes when redacting key=value at end of quoted string.
        let jsonEndingWithSecret = #"{"msg":"failed token=SECRET_TAIL_VAL"}"#
        let sanitizedJSONText = ObsSanitizer.sanitizeText(jsonEndingWithSecret, maxLength: 512)
        XCTAssertEqual(sanitizedJSONText, #"{"msg":"failed token=REDACTED"}"#)
        let reparsedJSONText = try XCTUnwrap(
            try JSONSerialization.jsonObject(with: Data(sanitizedJSONText.utf8)) as? [String: Any]
        )
        XCTAssertEqual(reparsedJSONText["msg"] as? String, "failed token=REDACTED")

        let singleQuotedSecret = "msg='failed api_key=SECRET_SINGLE_VAL'"
        XCTAssertEqual(ObsSanitizer.sanitizeText(singleQuotedSecret, maxLength: 512), "msg='failed api_key=REDACTED'")
    }

    func testObservabilityRecorderPerfFirstEvictionAndEagerInputFlush() async throws {
        let dbURL = tempDir.appending(component: "obs_eviction_eager.db", directoryHint: .notDirectory)
        let db = try DatabaseManager(path: dbURL.path)
        let recorder = ObservabilityRecorder(
            database: db, sessionId: "sess-evict", flushBatchSize: 100, flushIntervalSeconds: 60.0, maxBufferedItems: 10
        )
        for i in 0..<8 {
            recorder.recordPerfSample(kind: .memory, metricName: "m_\(i)", value: Double(i), unit: "bytes")
        }
        recorder.recordClick(controlId: "btn.save", surface: "review_panel")
        recorder.recordInputEvent(surface: "clips_editor", fieldName: "note", contentText: "important note")
        recorder.recordAudioEvent(action: .play, playSessionId: "ps-1", skill: "speaking", barSurface: "turn_bar", entityType: "speaking_session", entityId: 7)
        // Push 3 more perf samples -> cap 10 exceeded; perfSamples must be evicted FIRST!
        for i in 8..<11 {
            recorder.recordPerfSample(kind: .memory, metricName: "m_\(i)", value: Double(i), unit: "bytes")
        }
        _ = await recorder.flushNow()
        let uiEvents = try db.fetchObservabilityEvents(sessionID: "sess-evict")
        let inputEvents = try db.fetchObservabilityInputEvents(sessionID: "sess-evict")
        let audioEvents = try db.fetchObservabilityAudioEvents(sessionID: "sess-evict")
        XCTAssertEqual(uiEvents.count, 1, "UI click must survive perf-first eviction")
        XCTAssertEqual(uiEvents[0].control_id, "btn.save")
        XCTAssertEqual(uiEvents[0].surface, "review_panel")
        XCTAssertEqual(inputEvents.count, 1, "Input event must survive perf-first eviction")
        XCTAssertEqual(inputEvents[0].content_text, "important note")
        XCTAssertEqual(inputEvents[0].content_hash, ObsSanitizer.sha256Hex("important note"))
        XCTAssertEqual(audioEvents.count, 1, "Audio event must survive perf-first eviction")
        XCTAssertEqual(audioEvents[0].action, "play")

        // Verify eager flush when staged input bytes exceed 64 KB even below flushBatchSize
        let bigRecorder = ObservabilityRecorder(
            database: db, sessionId: "sess-eager", flushBatchSize: 100, flushIntervalSeconds: 60.0, maxBufferedItems: 4096
        )
        let bigChunk = String(repeating: "A", count: 24_000)
        for idx in 0..<3 {
            bigRecorder.recordInputEvent(surface: "writing", fieldName: "essay", contentText: "\(idx)-\(bigChunk)")
        }
        // Wait up to 2s for eager background flush to land without calling flushNow()
        let deadline = Date().addingTimeInterval(2.0)
        var landed = 0
        while Date() < deadline {
            landed = (try? db.fetchObservabilityInputEvents(sessionID: "sess-eager").count) ?? 0
            if landed >= 3 { break }
            try? await Task.sleep(for: .milliseconds(30), clock: .suspending)
        }
        XCTAssertGreaterThanOrEqual(landed, 3, "Expected >=64KB staged input events to trigger eager flush")
    }

    func testObservabilityRecorderSelfHealthMetricsSurviveFullBufferOverflow() async throws {
        let dbURL = tempDir.appending(component: "obs_self_health_full_buf.db", directoryHint: .notDirectory)
        let db = try DatabaseManager(path: dbURL.path)
        for round in 0..<5 {
            let sessionId = "sess-self-health-full-\(round)"
            let recorder = ObservabilityRecorder(
                database: db, sessionId: sessionId, flushBatchSize: 50, flushIntervalSeconds: 60.0, maxBufferedItems: 50
            )
            // Stage 49 clicks below flushBatchSize=50 so no async flush drains early, then push an
            // atomic 16-sample batch (49 + 16 = 65 > maxBufferedItems=50) to guarantee deterministic
            // full-buffer overflow (15 drops, 50/50 staged) before drain synthesizes self-health samples.
            for i in 0..<49 {
                recorder.recordClick(controlId: "btn.\(i)", surface: "stress")
            }
            let overflowBatch = (0..<16).map { idx in
                ObsPerfSampleDraft(
                    sessionId: sessionId,
                    ts: ObsTimestamp.nowISO8601(),
                    sampleKind: .memory,
                    metricName: "overflow_probe",
                    value: Double(idx + 1),
                    unit: "bytes"
                )
            }
            recorder.recordPerfSamples(overflowBatch)
            _ = await recorder.flushNow()

            let stats = await recorder.stats()
            let events = try db.fetchObservabilityEvents(sessionID: sessionId)
            XCTAssertEqual(stats.dropped_overflow_count, 15, "Round \(round): expected 15 deterministic overflow drops")
            XCTAssertEqual(stats.backpressure_events_count, 1, "Round \(round): expected 1 backpressure event")
            XCTAssertLessThanOrEqual(stats.peak_buffered_count, 50, "Round \(round): peak_buffered_count must remain <= maxBufferedItems")

            let perfRows = IELTSTestSupport.querySQL(
                at: dbURL.path,
                sql: "SELECT sample_kind, metric_name, COUNT(*), SUM(value) FROM obs_perf_samples WHERE session_id = ? GROUP BY sample_kind, metric_name;",
                parameters: [sessionId]
            ) { ($0.string(0), $0.string(1), $0.int(2), $0.double(3)) }
            var stabilityMetrics: [String: Double] = [:]
            var overflowProbeCount = 0
            for (kind, name, rowCount, val) in perfRows {
                if kind == ObsPerfSampleKind.stability.rawValue {
                    stabilityMetrics[name] = val
                } else if kind == ObsPerfSampleKind.memory.rawValue && name == "overflow_probe" {
                    overflowProbeCount += rowCount
                }
            }
            XCTAssertEqual(events.count, 49, "Round \(round): all 49 UI clicks must survive perf-first eviction")
            XCTAssertEqual(
                events.count + overflowProbeCount + stats.dropped_overflow_count,
                65,
                "Round \(round): self-health synthesis must not self-evict or inflate dropped_overflow_count"
            )
            XCTAssertEqual(
                stabilityMetrics[ObsPerfMetricName.obsDroppedOverflow],
                Double(stats.dropped_overflow_count),
                "Round \(round): obs_dropped_overflow must be persisted and match dropped_overflow_count"
            )
            XCTAssertEqual(
                stabilityMetrics[ObsPerfMetricName.obsBackpressureCount],
                Double(stats.backpressure_events_count),
                "Round \(round): obs_backpressure_count must be persisted and match backpressure_events_count"
            )
        }
    }

    func testNoTTLPruneGuardsAndSpeakingAudioTakesAppendOnlyOrphanProtection() throws {
        let dbURL = tempDir.appending(component: "speaking_takes_no_ttl.db", directoryHint: .notDirectory)
        let db = try DatabaseManager(path: dbURL.path)

        // Seed old obs rows + speaking session/turn/drill
        _ = try db.insertObservabilityBatch(ObsBatch(
            uiEvents: [ObsUIEventDraft(sessionId: "s-old", ts: "2020-01-01T00:00:00.000Z", rawEventType: "ui_click", surface: "test", controlId: "c1")],
            inputEvents: [ObsInputEventDraft(sessionId: "s-old", ts: "2020-01-01T00:00:01.000Z", surface: "clips", fieldName: "note", contentText: "hello")],
            audioEvents: [ObsAudioEventDraft(sessionId: "s-old", ts: "2020-01-01T00:00:02.000Z", action: .play)]
        ))

        // Bare pruneObservabilityTables() and <=0 guards must NEVER delete rows
        let bare = try db.pruneObservabilityTables()
        XCTAssertEqual(bare.total_deleted, 0)
        let zeroGuarded = try db.pruneObservabilityTables(
            uiRetentionDays: 0, perfRetentionDays: 0, audioRetentionDays: 0, captureRetentionDays: 0,
            inputRetentionDays: 0, audioEventsRetentionDays: 0,
            maxUIEventsRows: 0, maxPerfSamplesRows: 0, maxAudioSpansRows: 0, maxCaptureRunsRows: 0,
            maxInputEventsRows: 0, maxAudioEventsRows: 0, sessionRetentionDays: 0
        )
        XCTAssertEqual(zeroGuarded.total_deleted, 0)
        XCTAssertEqual(try db.fetchObservabilityEvents(sessionID: "s-old").count, 1)
        XCTAssertEqual(try db.fetchObservabilityInputEvents(sessionID: "s-old").count, 1)
        XCTAssertEqual(try db.fetchObservabilityAudioEvents(sessionID: "s-old").count, 1)

        // Capture a speaking session with turn user audio -> seeds koolearn_capture take
        let capAudio = try db.attachmentStore.saveAttachment(data: Data("capture-audio-v1".utf8), kind: .audio, preferredExtension: "mp3")
        let sid = try db.saveSpeakingCapture(CapturedSpeakingDraft(
            topicTitle: "Hometown",
            partScope: "Part 1",
            practicedDate: "2026-12-13",
            questions: [
                CapturedSpeakingQuestionDraft(
                    part: 1, turnOrder: 1, sourceQuestionKey: "q1", examinerQuestion: "Where are you from?",
                    userAudioLocalPath: capAudio, userAudioDurationSec: 12.0, userTranscript: "From Suzhou."
                ),
            ],
            captureFingerprint: "koolearn:speaking:takes-test-1",
            sourceUrl: "https://liuxue.koolearn.com/ielts/speak/result/?id=9901"
        ))
        let turns = try db.fetchSpeakingTurns(sessionId: sid)
        XCTAssertEqual(turns.count, 1)
        let tid = turns[0].id
        let capTakes = try db.fetchSpeakingAudioTakes(speakingTurnID: tid, sourceKind: "koolearn_capture")
        XCTAssertEqual(capTakes.count, 1)
        XCTAssertEqual(capTakes[0].audio_local_path, capAudio)
        XCTAssertTrue(capTakes[0].is_active)

        // Sync spoken_retell drill and submit Take 1 then Take 2
        let synced = try db.syncReviewDrills(target: .speakingSession(sid), drills: [
            ReviewDrillDraft(
                skill: .speaking, speakingTurnId: tid, sortOrder: 1,
                payloadJSON: #"{"schema_version":1,"semantic_points_zh":["提到家乡位置"]}"#,
                explanation: "Use concrete details."
            ),
        ], strict: true)
        let drillId = synced.drills[0].id
        let take1Path = try db.attachmentStore.saveAttachment(data: Data("drill-take-1-bytes".utf8), kind: .audio, preferredExtension: "m4a")
        let take2Path = try db.attachmentStore.saveAttachment(data: Data("drill-take-2-bytes".utf8), kind: .audio, preferredExtension: "m4a")

        _ = try db.submitSpokenReviewDrillRecording(
            drillID: drillId, audioLocalPath: take1Path, audioDurationSec: 8.5,
            obsSessionId: "sess-speak", runId: "rec-1", sampleRate: 48_000, channelCount: 1
        )
        _ = try db.submitSpokenReviewDrillRecording(
            drillID: drillId, audioLocalPath: take2Path, audioDurationSec: 11.2,
            obsSessionId: "sess-speak", runId: "rec-2", sampleRate: 48_000, channelCount: 1
        )
        _ = try db.gradeReviewDrills(grades: [
            ReviewDrillGradeInput(drillId: drillId, passed: true, userTranscript: "Take two fluent answer.", agyFeedback: "Natural phrasing.")
        ])

        let drillTakes = try db.fetchSpeakingAudioTakes(reviewDrillID: drillId)
        XCTAssertEqual(drillTakes.count, 2, "Both Take 1 and Take 2 must be preserved append-only")
        XCTAssertEqual(drillTakes[0].take_index, 1)
        XCTAssertFalse(drillTakes[0].is_active)
        XCTAssertEqual(drillTakes[0].superseded_by_take_id, drillTakes[1].id)
        XCTAssertEqual(drillTakes[0].audio_local_path, take1Path)
        XCTAssertEqual(drillTakes[1].take_index, 2)
        XCTAssertTrue(drillTakes[1].is_active)
        XCTAssertNil(drillTakes[1].superseded_by_take_id)
        XCTAssertEqual(drillTakes[1].transcript, "Take two fluent answer.")
        XCTAssertEqual(drillTakes[1].agy_feedback, "Natural phrasing.")
        XCTAssertEqual(drillTakes[1].review_status, "passed")
        XCTAssertEqual(try db.fetchLatestSpeakingAudioTakeId(reviewDrillId: drillId), drillTakes[1].id)

        // Backdate both Take 1 and Take 2 files and run orphan attachment prune -> BOTH must survive!
        let oldDate = Date().addingTimeInterval(-3600)
        for rel in [take1Path, take2Path, capAudio] {
            if let url = db.attachmentStore.resolveAbsoluteURL(forRelativePath: rel) {
                try FileManager.default.setAttributes([.modificationDate: oldDate], ofItemAtPath: url.path)
            }
        }
        let prunedOrphans = try db.pruneOrphanAttachments(minimumAgeSeconds: 60)
        XCTAssertEqual(prunedOrphans, 0, "Historical speaking_audio_takes must be protected from orphan pruning")
        XCTAssertNotNil(db.attachmentStore.existingFileURL(forRelativePath: take1Path))
        XCTAssertNotNil(db.attachmentStore.existingFileURL(forRelativePath: take2Path))
    }

    func testMediaDownloaderHostAllowlistAndOriginOnlyReferer() {
        let allowedURLs = [
            "https://chuguo-cos.koocdn.com/ielts/p1.mp3",
            "https://daxue-oss.koocdn.com/upload/ti/chart.png",
            "https://uploadimg.koolearn.com/chart.png",
            "https://cdn.xdf.cn/ielts/p1.mp3",
        ]
        for raw in allowedURLs {
            let url = URL(string: raw)!
            XCTAssertTrue(KoolearnMediaDownloader.isAllowedMediaURL(url), "Expected allowed media URL: \(raw)")
        }

        let blockedURLs = [
            "https://untrusted-bucket.oss-cn-hangzhou.aliyuncs.com/marker.png",
            "https://untrusted-bucket-99999.cos.ap-shanghai.myqcloud.com/a.m4a",
            "https://ielts-12500.cos.ap-beijing.myqcloud.com/a.m4a",
            "https://untrusted.qcloud.com/a.mp3",
            "https://untrusted.qcloudcdn.com/a.mp3",
            "http://chuguo-cos.koocdn.com/ielts/p1.mp3",
            "https://evil-koocdn.com/ielts/p1.mp3",
            "https://example.com/p1.mp3",
        ]
        for raw in blockedURLs {
            let url = URL(string: raw)!
            XCTAssertFalse(KoolearnMediaDownloader.isAllowedMediaURL(url), "Expected blocked media URL: \(raw)")
        }

        XCTAssertEqual(
            KoolearnMediaDownloader.resolveReferer(from: "https://liuxue.koolearn.com/ielts/paper/analysis/listen/?testResultId=55001"),
            "https://liuxue.koolearn.com/"
        )
        XCTAssertEqual(
            KoolearnMediaDownloader.resolveReferer(from: "https://IELTS.KOOLEARN.COM:443/ielts/read/result/?id=9999#section"),
            "https://ielts.koolearn.com/"
        )
        XCTAssertEqual(
            KoolearnMediaDownloader.resolveReferer(from: "https://liuxue.koolearn.com:8443/ielts/listen/?id=1"),
            "https://liuxue.koolearn.com:8443/"
        )
        XCTAssertEqual(
            KoolearnMediaDownloader.resolveReferer(from: "https://user:pass@liuxue.koolearn.com/ielts/listen/?token=secret"),
            "https://liuxue.koolearn.com/"
        )
        XCTAssertEqual(
            KoolearnMediaDownloader.resolveReferer(from: "http://liuxue.koolearn.com/ielts/listen/?id=1"),
            "https://liuxue.koolearn.com/"
        )
        XCTAssertEqual(
            KoolearnMediaDownloader.resolveReferer(from: "https://untrusted.example.com/ielts/listen/?id=1"),
            "https://liuxue.koolearn.com/"
        )
        XCTAssertEqual(
            KoolearnMediaDownloader.resolveReferer(from: ""),
            "https://liuxue.koolearn.com/"
        )
    }

    func testAttachmentStoreStrictRootConfinementAndSymlinkEscapeProtection() throws {
        defer { AttachmentStore.purgeAllMemoryCaches() }
        let dbURL = tempDir.appending(component: "confinement_test.db", directoryHint: .notDirectory)
        let store = AttachmentStore(databasePath: dbURL.path)
        let fm = FileManager.default

        let pngData = try XCTUnwrap(
            Data(base64Encoded: "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mP8/x8AAwMCAO+a8L8AAAAASUVORK5CYII=")
        )
        let validRel = try store.saveAttachment(data: pngData, kind: .image, preferredExtension: "png")
        let validAbsURL = try XCTUnwrap(store.existingFileURL(forRelativePath: validRel))
        XCTAssertNotNil(store.resolveAbsoluteURL(forRelativePath: validRel))
        XCTAssertNotNil(store.resolveAbsoluteURL(forRelativePath: "data/\(validRel)"))
        XCTAssertNotNil(store.existingFileURL(forRelativePath: "data/\(validRel)"))
        XCTAssertNotNil(store.existingFileURL(forRelativePath: validAbsURL.path))
        XCTAssertEqual(store.fileSizeBytes(forRelativePath: validRel), Int64(pngData.count))
        #if canImport(AppKit)
        XCTAssertNotNil(store.loadImage(forRelativePath: validRel))
        XCTAssertNotNil(store.cachedImage(forRelativePath: validRel))
        #endif

        // Outside files & sibling-prefix directory
        let outsideFile = tempDir.appending(component: "outside_secret.png", directoryHint: .notDirectory)
        try pngData.write(to: outsideFile)
        let siblingDir = tempDir.appending(component: "attachments_evil", directoryHint: .isDirectory)
        try fm.createDirectory(at: siblingDir, withIntermediateDirectories: true)
        let siblingFile = siblingDir.appending(component: "leak.png", directoryHint: .notDirectory)
        try pngData.write(to: siblingFile)

        // Escaping symlinks inside attachmentsDirectoryURL
        let imagesDir = store.attachmentsDirectoryURL.appending(component: "images", directoryHint: .isDirectory)
        let symlinkToEtcHosts = imagesDir.appending(component: "escape_etc_hosts.png", directoryHint: .notDirectory)
        try fm.createSymbolicLink(atPath: symlinkToEtcHosts.path, withDestinationPath: "/etc/hosts")
        let symlinkToParent = imagesDir.appending(component: "escape_parent.png", directoryHint: .notDirectory)
        try fm.createSymbolicLink(atPath: symlinkToParent.path, withDestinationPath: outsideFile.path)

        #if canImport(AppKit)
        // Prime the static path cache with an unconfined file to verify cachedImage(forRelativePath:) still refuses it.
        _ = AttachmentStore.loadImage(atPath: outsideFile.path)
        #endif

        let blockedPaths: [String] = [
            "/etc/hosts",
            outsideFile.path,
            siblingFile.path,
            store.attachmentsDirectoryURL.path,
            "attachments",
            "data/attachments",
            "~",
            "~/secret.png",
            "../outside_secret.png",
            "attachments/../../etc/hosts",
            "data/attachments/../../etc/hosts",
            "attachments/images/escape_etc_hosts.png",
            "attachments/images/escape_parent.png",
            symlinkToEtcHosts.path,
            symlinkToParent.path,
        ]

        for blocked in blockedPaths {
            XCTAssertNil(store.resolveAbsoluteURL(forRelativePath: blocked), "resolveAbsoluteURL must reject: \(blocked)")
            XCTAssertNil(store.existingFileURL(forRelativePath: blocked), "existingFileURL must reject: \(blocked)")
            XCTAssertNil(store.fileSizeBytes(forRelativePath: blocked), "fileSizeBytes must reject: \(blocked)")
            #if canImport(AppKit)
            XCTAssertNil(store.loadImage(forRelativePath: blocked), "loadImage must reject: \(blocked)")
            XCTAssertNil(store.cachedImage(forRelativePath: blocked), "cachedImage must reject: \(blocked)")
            #endif
        }
    }

    func testAttachmentStoreCachedRootPrefixPreservesConfinementBeforeDirectoryCreation() throws {
        defer { AttachmentStore.purgeAllMemoryCaches() }
        let fm = FileManager.default
        let realParent = tempDir.appending(component: "real_parent", directoryHint: .isDirectory)
        try fm.createDirectory(at: realParent, withIntermediateDirectories: true)
        let symlinkParent = tempDir.appending(component: "symlink_parent", directoryHint: .isDirectory)
        try fm.createSymbolicLink(at: symlinkParent, withDestinationURL: realParent)

        // Initialize store BEFORE attachmentsDirectoryURL exists on disk, via a symlinked ancestor.
        let deferredDBURL = symlinkParent
            .appending(component: "deferred_workspace", directoryHint: .isDirectory)
            .appending(component: "test.db", directoryHint: .notDirectory)
        let store = AttachmentStore(databasePath: deferredDBURL.path)
        XCTAssertFalse(fm.fileExists(atPath: store.attachmentsDirectoryURL.path))
        XCTAssertNil(store.existingFileURL(forRelativePath: "attachments/images/missing.png"))

        let pngData = try XCTUnwrap(
            Data(base64Encoded: "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mP8/x8AAwMCAO+a8L8AAAAASUVORK5CYII=")
        )
        let validRel = try store.saveAttachment(data: pngData, kind: .image, preferredExtension: "png")
        let validAbsURL = try XCTUnwrap(store.existingFileURL(forRelativePath: validRel))
        XCTAssertNotNil(store.resolveAbsoluteURL(forRelativePath: validRel))
        XCTAssertNotNil(store.existingFileURL(forRelativePath: "data/\(validRel)"))
        XCTAssertNotNil(store.existingFileURL(forRelativePath: validAbsURL.path))
        XCTAssertEqual(store.fileSizeBytes(forRelativePath: validRel), Int64(pngData.count))

        // Verify symlink escape and traversal paths remain strictly blocked with cached root prefix.
        let outsideFile = realParent.appending(component: "outside_deferred.png", directoryHint: .notDirectory)
        try pngData.write(to: outsideFile)
        let imagesDir = store.attachmentsDirectoryURL.appending(component: "images", directoryHint: .isDirectory)
        let escapingLink = imagesDir.appending(component: "escape_deferred.png", directoryHint: .notDirectory)
        try fm.createSymbolicLink(atPath: escapingLink.path, withDestinationPath: outsideFile.path)

        for blocked in [
            outsideFile.path,
            "../outside_deferred.png",
            "attachments/images/escape_deferred.png",
            escapingLink.path,
            store.attachmentsDirectoryURL.path,
        ] {
            XCTAssertNil(store.resolveAbsoluteURL(forRelativePath: blocked), "resolveAbsoluteURL must reject: \(blocked)")
            XCTAssertNil(store.existingFileURL(forRelativePath: blocked), "existingFileURL must reject: \(blocked)")
            XCTAssertNil(store.fileSizeBytes(forRelativePath: blocked), "fileSizeBytes must reject: \(blocked)")
        }
    }

    func testWebCaptureStripsInjectedImageLocalPathsAndMediaDownloaderRejectsUnconfinedPaths() async throws {
        let dbURL = tempDir.appending(component: "web_confinement_test.db", directoryHint: .notDirectory)
        let store = AttachmentStore(databasePath: dbURL.path)

        let payloadJSON = """
        {
          "source_url": "https://liuxue.koolearn.com/ielts/read/result/?id=9901",
          "page_title": "Reading Confinement Test",
          "skill_hint": "reading",
          "dom": {
            "title": "Reading Confinement Test",
            "headings": ["Reading Confinement Test"],
            "breadcrumbs": [],
            "score_summary": "",
            "text_excerpt": "",
            "question_rows": [],
            "transcripts": [],
            "observed_audio_urls": []
          },
          "pinned_cache": [],
          "network_cache": [
            {
              "url": "https://liuxue.koolearn.com/chuguoapi/ielts/direct/result",
              "method": "GET",
              "status": 200,
              "timestamp": "2026-12-24T00:00:00Z",
              "body": {
                "paperName": "剑18 Test 1 Passage 1",
                "questions": [
                  {
                    "q_num": 1,
                    "part": 1,
                    "question_type": "mcq",
                    "question_text": "Which option is correct?",
                    "user_answer": "A",
                    "correct_answer": "A"
                  }
                ]
              }
            },
            {
              "url": "https://liuxue.koolearn.com/chuguoapi/ielts/study/getQuestionData?id=9901",
              "method": "GET",
              "status": 200,
              "timestamp": "2026-12-24T00:00:01Z",
              "body": {
                "code": 0,
                "data": [
                  {
                    "part": 1,
                    "title": "Passage 1",
                    "content_blocks": [
                      {"id": "p1", "label": "A", "text": "Sample reading passage paragraph."}
                    ],
                    "question_groups": [
                      {
                        "group_index": 1,
                        "q_start": 1,
                        "q_end": 1,
                        "question_type": "mcq",
                        "image_urls": ["https://example.com/x.png"],
                        "image_local_paths": ["/etc/hosts"]
                      }
                    ]
                  }
                ]
              }
            }
          ]
        }
        """

        let payloadData = Data(payloadJSON.utf8)
        let parsedDraft = try KoolearnCaptureParser.parse(payloadData: payloadData)

        guard case .objectiveTest(let parsedObjective) = parsedDraft else {
            XCTFail("Expected parsed objectiveTest draft, got: \(parsedDraft)")
            return
        }
        let parsedGroups = parsedObjective.materials.flatMap(\.questionGroups)
        XCTAssertFalse(parsedGroups.isEmpty, "Expected explicit question group to be parsed")
        for group in parsedGroups {
            XCTAssertNil(group.imageLocalPaths, "Untrusted web capture must strip image_local_paths")
        }

        let cachedOutcome = await KoolearnMediaDownloader.cacheMediaIfNeeded(for: parsedDraft, attachmentStore: store)
        if case .objectiveTest(let cachedObjective) = cachedOutcome.draft {
            for group in cachedObjective.materials.flatMap(\.questionGroups) {
                XCTAssertNil(group.imageLocalPaths, "cacheMediaIfNeeded must not persist /etc/hosts from parsed draft")
            }
        } else {
            XCTFail("Expected objectiveTest draft from cacheMediaIfNeeded")
        }

        // Also verify KoolearnMediaDownloader directly drops unconfined imageLocalPaths even if constructed in-memory.
        let tamperedDraft = CaptureDraft.objectiveTest(CapturedObjectiveTestDraft(
            skill: .reading,
            testName: "Tampered Test",
            rawScore: 1,
            bandScore: nil,
            partBreakdown: ["1": 1],
            items: [
                CapturedQuestionDraft(
                    qNum: 1, part: 1, questionType: "mcq", questionText: "Q1",
                    userAnswer: "A", correctAnswer: "A", isCorrect: true, groupIndex: 1
                ),
            ],
            sourceUrl: "https://liuxue.koolearn.com/ielts/read/result/?id=9902",
            materials: [
                PracticeMaterialDraft(
                    part: 1,
                    title: "Passage 1",
                    questionGroups: [
                        QuestionGroup(
                            groupIndex: 1, qStart: 1, qEnd: 1, questionType: "mcq",
                            imageUrls: ["https://example.com/x.png"],
                            imageLocalPaths: ["/etc/hosts"]
                        ),
                    ]
                ),
            ]
        ))
        let tamperedOutcome = await KoolearnMediaDownloader.cacheMediaIfNeeded(for: tamperedDraft, attachmentStore: store)
        if case .objectiveTest(let sanitizedObjective) = tamperedOutcome.draft {
            for group in sanitizedObjective.materials.flatMap(\.questionGroups) {
                XCTAssertNil(group.imageLocalPaths, "cacheMediaIfNeeded must drop unconfined /etc/hosts local path")
            }
        } else {
            XCTFail("Expected objectiveTest draft from tampered cacheMediaIfNeeded")
        }
    }

    func testAttachmentStoreConcurrentCachedRelativePathReadsAreRaceFree() throws {
        let dbURL = tempDir.appending(component: "concurrent_reads_test.db", directoryHint: .notDirectory)
        let store = AttachmentStore(databasePath: dbURL.path)
        let now = Date()

        var expected: [(url: String, relPath: String)] = []
        for idx in 0..<32 {
            let remoteURL = "https://chuguo-cos.koocdn.com/ielts/concurrent_read_\(idx).mp3"
            let relPath = try store.saveAndRecordCachedMedia(
                data: Data("concurrent-media-payload-\(idx)".utf8),
                kind: .audio,
                preferredExtension: "mp3",
                remoteURL: remoteURL
            )
            try store.recordCachedMedia(remoteURL: remoteURL, relativePath: relPath, now: now)
            expected.append((url: remoteURL, relPath: relPath))
        }

        // Exercise both cold-cache (after purge) and warm-cache concurrent readers under the reader-writer lock.
        let mismatchesLock = OSAllocatedUnfairLock(initialState: [String]())
        for round in 0..<2 {
            if round == 0 {
                AttachmentStore.purgeAllMemoryCaches()
            }
            DispatchQueue.concurrentPerform(iterations: 8) { worker in
                for step in 0..<64 {
                    let item = expected[(worker * 7 + step) % expected.count]
                    let actual = store.cachedRelativePath(forRemoteURL: item.url, now: now, touchThreshold: 3600)
                    if actual != item.relPath {
                        mismatchesLock.withLock {
                            $0.append("round=\(round) worker=\(worker) expected=\(item.relPath) got=\(String(describing: actual))")
                        }
                    }
                }
            }
        }
        let mismatches = mismatchesLock.withLock { $0 }
        XCTAssertTrue(mismatches.isEmpty, "Concurrent cachedRelativePath reads had mismatches: \(mismatches.prefix(5))")

        // Verify concurrent readers encountering a corrupt media_url_index.json fail closed without dictionary races.
        let indexURL = store.attachmentsDirectoryURL.appending(component: "media_url_index.json", directoryHint: .notDirectory)
        try Data("{corrupt-json".utf8).write(to: indexURL, options: [.atomic])
        AttachmentStore.purgeAllMemoryCaches()

        let corruptHits = OSAllocatedUnfairLock(initialState: 0)
        DispatchQueue.concurrentPerform(iterations: 8) { worker in
            let item = expected[worker % expected.count]
            if store.cachedRelativePath(forRemoteURL: item.url, now: now, touchThreshold: 3600) != nil {
                corruptHits.withLock { $0 += 1 }
            }
        }
        XCTAssertEqual(corruptHits.withLock { $0 }, 0, "Corrupt media_url_index.json must return nil across all concurrent readers")

        let filesInAttachDir = try FileManager.default.contentsOfDirectory(
            at: store.attachmentsDirectoryURL,
            includingPropertiesForKeys: nil
        )
        let backups = filesInAttachDir.filter { $0.lastPathComponent.hasPrefix("media_url_index.json.corrupt.") }
        XCTAssertEqual(
            backups.count,
            1,
            "Concurrent readers encountering the same corrupt media_url_index.json must create exactly one .corrupt backup without filename race"
        )
    }

    func testAttachmentStoreBatchedOrphanPrunePreservesProtectionAgeCorruptFailClosedAndCancellation() throws {
        let dbURL = tempDir.appending(component: "batched_prune_test.db", directoryHint: .notDirectory)
        let store = AttachmentStore(databasePath: dbURL.path)
        let now = Date()
        let oldTime = now.addingTimeInterval(-(AttachmentStore.defaultStalePrefetchTTL + 3600))
        let recentTime = now.addingTimeInterval(-10)

        let explicitRel = try store.saveAttachment(
            data: Data("explicit-referenced-audio".utf8),
            kind: .audio,
            preferredExtension: "mp3"
        )
        let remoteRefURL = "https://chuguo-cos.koocdn.com/ielts/adr0005_protected.mp3"
        let remoteRefRel = try store.saveAttachment(
            data: Data("adr0005-remote-protected-audio".utf8),
            kind: .audio,
            preferredExtension: "mp3"
        )
        try store.recordCachedMedia(remoteURL: remoteRefURL, relativePath: remoteRefRel, now: oldTime)

        let freshPrefetchURL = "https://chuguo-cos.koocdn.com/ielts/fresh_within_ttl.mp3"
        let freshPrefetchRel = try store.saveAttachment(
            data: Data("fresh-prefetch-within-ttl".utf8),
            kind: .audio,
            preferredExtension: "mp3"
        )
        try store.recordCachedMedia(remoteURL: freshPrefetchURL, relativePath: freshPrefetchRel, now: now)

        let recentOrphanRel = try store.saveAttachment(
            data: Data("recent-orphan-under-min-age".utf8),
            kind: .audio,
            preferredExtension: "mp3"
        )

        // Create 75 old orphan files so deletion spans multiple 64-file batches (64 + 11).
        var oldOrphans: [String] = []
        for idx in 0..<75 {
            let rel = try store.saveAttachment(
                data: Data("batched-old-orphan-\(idx)".utf8),
                kind: idx.isMultiple(of: 2) ? .audio : .image,
                preferredExtension: idx.isMultiple(of: 2) ? "mp3" : "png"
            )
            oldOrphans.append(rel)
        }

        let fm = FileManager.default
        for rel in [explicitRel, remoteRefRel] + oldOrphans {
            if let url = store.resolveAbsoluteURL(forRelativePath: rel) {
                try fm.setAttributes([.modificationDate: oldTime], ofItemAtPath: url.path)
            }
        }
        if let recentURL = store.resolveAbsoluteURL(forRelativePath: recentOrphanRel) {
            try fm.setAttributes([.modificationDate: recentTime], ofItemAtPath: recentURL.path)
        }

        let pruned = store.pruneOrphanAttachments(
            referencedPaths: [explicitRel],
            referencedRemoteURLs: [remoteRefURL],
            minimumAgeSeconds: 60,
            stalePrefetchTTL: AttachmentStore.defaultStalePrefetchTTL,
            now: now
        )
        XCTAssertEqual(pruned, 75, "All 75 old unreferenced orphans across multiple batches must be deleted")
        XCTAssertNotNil(store.existingFileURL(forRelativePath: explicitRel), "Explicitly referenced file must survive")
        XCTAssertNotNil(store.existingFileURL(forRelativePath: remoteRefRel), "ADR-0005 remote-referenced file must survive")
        XCTAssertNotNil(store.existingFileURL(forRelativePath: freshPrefetchRel), "Fresh prefetch within TTL must survive")
        XCTAssertNotNil(store.existingFileURL(forRelativePath: recentOrphanRel), "Recent file younger than minimumAgeSeconds must survive")
        for orphan in oldOrphans {
            XCTAssertNil(store.existingFileURL(forRelativePath: orphan), "Old orphan \(orphan) must be pruned")
        }

        // Fail-closed behavior on corrupt media_url_index.json.
        var corruptOrphans: [String] = []
        for idx in 0..<5 {
            let rel = try store.saveAttachment(
                data: Data("corrupt-fail-closed-orphan-\(idx)".utf8),
                kind: .audio,
                preferredExtension: "mp3"
            )
            if let url = store.resolveAbsoluteURL(forRelativePath: rel) {
                try fm.setAttributes([.modificationDate: oldTime], ofItemAtPath: url.path)
            }
            corruptOrphans.append(rel)
        }
        let indexURL = store.attachmentsDirectoryURL.appending(component: "media_url_index.json", directoryHint: .notDirectory)
        try Data("{not-valid-json".utf8).write(to: indexURL, options: [.atomic])
        AttachmentStore.purgeAllMemoryCaches()

        let prunedWhenCorrupt = store.pruneOrphanAttachments(
            referencedPaths: [],
            minimumAgeSeconds: 60,
            now: now
        )
        XCTAssertEqual(prunedWhenCorrupt, 0, "Corrupt media_url_index.json must fail closed and delete zero files")
        for rel in corruptOrphans {
            XCTAssertNotNil(store.existingFileURL(forRelativePath: rel), "Orphan must survive when media index is corrupted")
        }

        // Mid-chunk cancellation via shouldContinue() (isolated directory so corrupt media_url_index.json above does not shadow it).
        let cancelDir = tempDir.appending(component: "batched_cancel", directoryHint: .isDirectory)
        try fm.createDirectory(at: cancelDir, withIntermediateDirectories: true)
        let cancelDB = cancelDir.appending(component: "batched_cancel_test.db", directoryHint: .notDirectory)
        let cancelStore = AttachmentStore(databasePath: cancelDB.path)
        var cancelOrphans: [String] = []
        for idx in 0..<20 {
            let rel = try cancelStore.saveAttachment(
                data: Data("cancel-mid-chunk-orphan-\(idx)".utf8),
                kind: .audio,
                preferredExtension: "mp3"
            )
            if let url = cancelStore.resolveAbsoluteURL(forRelativePath: rel) {
                try fm.setAttributes([.modificationDate: oldTime], ofItemAtPath: url.path)
            }
            cancelOrphans.append(rel)
        }

        var checkCalls = 0
        // Calls 1..4 cover entry guard, 2 kind scans, and chunk start; calls 5..7 allow 3 unlinks; call 8 cancels mid-chunk.
        let prunedBeforeCancel = cancelStore.pruneOrphanAttachments(
            referencedPaths: [],
            minimumAgeSeconds: 60,
            now: now,
            shouldContinue: {
                checkCalls += 1
                return checkCalls <= 7
            }
        )
        XCTAssertGreaterThan(prunedBeforeCancel, 0, "Expected at least one orphan pruned before cancellation")
        XCTAssertLessThan(prunedBeforeCancel, cancelOrphans.count, "shouldContinue() must cancel pruning mid-chunk")
        let survivingCount = cancelOrphans.filter { cancelStore.existingFileURL(forRelativePath: $0) != nil }.count
        XCTAssertEqual(survivingCount, cancelOrphans.count - prunedBeforeCancel)
    }

    func testAttachmentStoreBatchedPruneAndConcurrentReadBenchmark() throws {
        let indexedCount = 500
        let orphanCount = 200
        let chunkSize = 64

        let dbURL = tempDir.appending(component: "bench_attachments.db", directoryHint: .notDirectory)
        let store = AttachmentStore(databasePath: dbURL.path)
        let now = Date()
        let nowEpoch = max(1, Int64(now.timeIntervalSince1970))
        let oldTime = now.addingTimeInterval(-3600)
        let fm = FileManager.default

        var indexedEntries: [(url: String, relPath: String)] = []
        indexedEntries.reserveCapacity(indexedCount)
        var indexPayload: [String: [String: Any]] = [:]
        indexPayload.reserveCapacity(indexedCount)

        for idx in 0..<indexedCount {
            let rel = try store.saveAttachment(
                data: Data("bench-indexed-\(idx)".utf8),
                kind: .audio,
                preferredExtension: "mp3"
            )
            let remoteURL = "https://chuguo-cos.koocdn.com/ielts/bench_indexed_\(idx).mp3"
            let key = try XCTUnwrap(AttachmentStore.canonicalRemoteURLKey(remoteURL))
            indexPayload[key] = ["path": rel, "last_accessed_at": nowEpoch]
            indexedEntries.append((url: remoteURL, relPath: rel))
        }
        let indexURL = store.attachmentsDirectoryURL.appending(component: "media_url_index.json", directoryHint: .notDirectory)
        let indexData = try JSONSerialization.data(withJSONObject: indexPayload, options: [.sortedKeys])
        try indexData.write(to: indexURL, options: [.atomic])
        AttachmentStore.purgeAllMemoryCaches()

        var orphanPaths: [String] = []
        orphanPaths.reserveCapacity(orphanCount)
        for idx in 0..<orphanCount {
            let rel = try store.saveAttachment(
                data: Data("bench-orphan-\(idx)".utf8),
                kind: .audio,
                preferredExtension: "mp3"
            )
            if let url = store.resolveAbsoluteURL(forRelativePath: rel) {
                try fm.setAttributes([.modificationDate: oldTime], ofItemAtPath: url.path)
            }
            orphanPaths.append(rel)
        }

        // Before baseline: per-orphan full index verification (1 initial scan + O per-orphan scans = O(O * M)).
        let baselineStart = ProcessInfo.processInfo.systemUptime
        var baselineScanCount = 0
        for _ in 0..<(1 + orphanCount) {
            let protected = store.protectedRelativePaths()
            XCTAssertEqual(protected.count, indexedCount)
            baselineScanCount += 1
        }
        let baselineSeconds = ProcessInfo.processInfo.systemUptime - baselineStart

        // After batched prune: 1 initial scan + ceil(O / 64) chunk scans = O(O + M).
        let batchedStart = ProcessInfo.processInfo.systemUptime
        let pruned = store.pruneOrphanAttachments(
            referencedPaths: [],
            minimumAgeSeconds: 60,
            now: now
        )
        let batchedSeconds = ProcessInfo.processInfo.systemUptime - batchedStart
        let batchedScanCount = 1 + ((orphanCount + chunkSize - 1) / chunkSize)

        XCTAssertEqual(pruned, orphanCount, "All \(orphanCount) orphans must be deleted")
        XCTAssertEqual(store.protectedRelativePaths().count, indexedCount, "All \(indexedCount) indexed entries must remain intact")
        XCTAssertLessThan(batchedScanCount, baselineScanCount, "Batched scan count (\(batchedScanCount)) must be far lower than per-orphan baseline (\(baselineScanCount))")
        XCTAssertLessThan(batchedSeconds, baselineSeconds, "Batched prune (\(batchedSeconds)s) must outperform O(O * M) per-orphan index scanning (\(baselineSeconds)s)")

        // Measure concurrent cachedRelativePath reads across 8 threads under the reader-writer lock.
        let readHits = OSAllocatedUnfairLock(initialState: 0)
        let readStart = ProcessInfo.processInfo.systemUptime
        DispatchQueue.concurrentPerform(iterations: 8) { worker in
            var localHits = 0
            for idx in stride(from: worker, to: indexedEntries.count, by: 8) {
                let item = indexedEntries[idx]
                if store.cachedRelativePath(forRemoteURL: item.url, now: now, touchThreshold: 3600) == item.relPath {
                    localHits += 1
                }
            }
            readHits.withLock { [localHits] in $0 += localHits }
        }
        let concurrentReadSeconds = ProcessInfo.processInfo.systemUptime - readStart
        XCTAssertEqual(readHits.withLock { $0 }, indexedCount, "All \(indexedCount) concurrent cachedRelativePath lookups must hit")

        print(
            String(
                format: "[AttachmentStoreBench] M=%d O=%d baselineScans=%d (%.1fms) batchedScans=%d (%.1fms) concurrentReads=%d (%.1fms)",
                indexedCount, orphanCount,
                baselineScanCount, baselineSeconds * 1000.0,
                batchedScanCount, batchedSeconds * 1000.0,
                indexedCount, concurrentReadSeconds * 1000.0
            )
        )
    }

    func testPooledReadConnectionRollbackFailureDiscardsAndClosesConnection() throws {
        let dbURL = tempDir.appending(component: "pool_rollback_test.db", directoryHint: .notDirectory)
        let db = try DatabaseManager(path: dbURL.path)
        let recorder = ObservabilityRecorder(
            database: db,
            sessionId: "sess-pool-rollback",
            flushBatchSize: 100,
            flushIntervalSeconds: 60.0
        )
        db.attachObservabilityRecorder(recorder)
        XCTAssertNotNil(db.onDatabaseError, "attachObservabilityRecorder must wire onDatabaseError")

        let result = try db.verifyPooledReadRollbackDisposal()
        XCTAssertTrue(result.connectionClosed, "Connection must be closed after rollback failure")
        XCTAssertEqual(result.idleCountAfter, result.idleCountBefore, "Failed-rollback connection must not be appended to idleReadConnections")

        let errors = recorder.recentErrorEvents(limit: 10)
        XCTAssertTrue(
            errors.contains { $0.source == "database" && $0.code == "read_pool_rollback_failed" },
            "Rollback failure must record a read_pool_rollback_failed recent error"
        )
    }

    func testEnsureSchemaUnlockedThrowsOnFailedUserVersionProbe() throws {
        let dbURL = tempDir.appending(component: "schema_probe_fail.db", directoryHint: .notDirectory)
        let db = try DatabaseManager(path: dbURL.path)

        XCTAssertThrowsError(try db.verifySchemaProbeErrorPropagation()) { error in
            XCTAssertTrue(error is DatabaseError, "Expected DatabaseError when PRAGMA user_version fails, got \(error)")
        }

        let backupsDir = tempDir.appending(component: "backups", directoryHint: .isDirectory)
        XCTAssertFalse(
            FileManager.default.fileExists(atPath: backupsDir.path),
            "Failed PRAGMA user_version must throw instead of defaulting to 0 and continuing migration"
        )
    }

    func testPruneOldBackupsOmitsFailedRemovalsAndReportsError() throws {
        let backupsDir = tempDir.appending(component: "prune_fail_backups", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: backupsDir, withIntermediateDirectories: true)

        let names = [
            "snap-20260101-000001.db",
            "snap-20260102-000001.db",
            "snap-20260103-000001.db",
        ]
        for name in names {
            let fileURL = backupsDir.appending(component: name, directoryHint: .notDirectory)
            try Data("dummy".utf8).write(to: fileURL)
        }

        try FileManager.default.setAttributes([.posixPermissions: 0o555], ofItemAtPath: backupsDir.path)
        defer {
            try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: backupsDir.path)
        }

        var reportedErrors: [(code: String, message: String)] = []
        let pruned = DatabaseManager.pruneOldBackups(in: backupsDir, prefix: "snap", keepCount: 1) { code, message in
            reportedErrors.append((code, message))
        }

        XCTAssertTrue(pruned.isEmpty, "Failed FileManager.removeItem paths must not be included in pruned")
        XCTAssertTrue(
            reportedErrors.contains { $0.code == "backup_prune_remove_failed" },
            "Failed backup snapshot removal must report backup_prune_remove_failed"
        )
        for name in names {
            XCTAssertTrue(FileManager.default.fileExists(atPath: backupsDir.appending(component: name, directoryHint: .notDirectory).path))
        }
    }

    func testDatabaseManagerCloseRejectsSubsequentReadsAndWritesIdempotently() throws {
        let dbURL = tempDir.appending(component: "closed_guard_test.db", directoryHint: .notDirectory)
        let db = try DatabaseManager(path: dbURL.path)
        _ = try db.fetchSettings()

        db.close()
        db.close() // idempotent

        XCTAssertThrowsError(try db.fetchSettings()) { error in
            guard case DatabaseError.openFailed(_, let message, _) = error else {
                return XCTFail("Expected DatabaseError.openFailed after close(), got \(error)")
            }
            XCTAssertTrue(message.contains("closed"), "Expected closed-handle message, got: \(message)")
        }
        XCTAssertThrowsError(try db.updateSetting(key: "closed_guard_probe", value: "1")) { error in
            guard case DatabaseError.openFailed(_, let message, _) = error else {
                return XCTFail("Expected DatabaseError.openFailed on write after close(), got \(error)")
            }
            XCTAssertTrue(message.contains("closed"), "Expected closed-handle message, got: \(message)")
        }
    }

    func testObsCompactJSONConcurrentEncodingProducesIdenticalSortedCompactJSON() {
        struct SamplePayload: Encodable {
            let z: String
            let a: String
            let m: String
        }

        let expected = #"{"a":"https://ielts.koolearn.com/a/b","m":"mid","z":"last"}"#
        let mismatchesLock = OSAllocatedUnfairLock(initialState: [String]())

        DispatchQueue.concurrentPerform(iterations: 8) { _ in
            for _ in 0..<200 {
                let dictJSON = ObsCompactJSON.encodeDictionary([
                    "z": "last",
                    "a": "https://ielts.koolearn.com/a/b",
                    "m": "mid",
                ])
                let structJSON = ObsCompactJSON.encode(
                    SamplePayload(z: "last", a: "https://ielts.koolearn.com/a/b", m: "mid")
                )
                if dictJSON != expected || structJSON != expected {
                    mismatchesLock.withLock {
                        $0.append("dict=\(dictJSON ?? "nil") struct=\(structJSON ?? "nil")")
                    }
                }
            }
        }

        let mismatches = mismatchesLock.withLock { $0 }
        XCTAssertTrue(mismatches.isEmpty, "Concurrent ObsCompactJSON encoding mismatches: \(mismatches.prefix(3))")
        XCTAssertNil(ObsCompactJSON.encodeDictionary(nil))
        XCTAssertNil(ObsCompactJSON.encodeDictionary([:]))
    }

    func testObsQueryRuntimeTrackerShardedConcurrencyAndReset() {
        let tracker = ObsQueryRuntimeTracker(maxSlowQueries: 16)
        let threadCount = 8

        DispatchQueue.concurrentPerform(iterations: threadCount) { threadIdx in
            for _ in 0..<100 {
                tracker.recordQuery(durationMs: 2.0, sql: "SELECT 1", slowThresholdMs: 100.0)
            }
            for slowIdx in 0..<2 {
                tracker.recordQuery(
                    durationMs: 120.0 + Double(threadIdx),
                    sql: "SELECT * FROM study_clips WHERE idx=\(slowIdx)",
                    slowThresholdMs: 100.0
                )
            }
            for _ in 0..<5 {
                tracker.recordTransaction(durationMs: 5.0, label: "fast_tx", slowThresholdMs: 100.0)
            }
            tracker.recordTransaction(
                durationMs: 150.0 + Double(threadIdx),
                label: "slow_tx_\(threadIdx)",
                slowThresholdMs: 100.0
            )
            for i in 0..<10 {
                tracker.recordPreparedStatement(hit: true)
                if i < 2 {
                    tracker.recordPreparedStatement(hit: false, eviction: i == 0)
                }
            }
            for _ in 0..<6 {
                tracker.recordReadCache(hit: true)
            }
            tracker.recordReadCache(hit: false)
            for _ in 0..<4 {
                tracker.recordMediaCache(hit: true)
            }
        }

        let snap = tracker.snapshot()
        XCTAssertEqual(snap.total_queries, Int64(threadCount * 102))
        XCTAssertEqual(snap.slow_query_count, Int64(threadCount * 2))
        XCTAssertEqual(snap.max_query_ms, 127.0)
        XCTAssertEqual(snap.total_transactions, Int64(threadCount * 6))
        XCTAssertEqual(snap.slow_transaction_count, Int64(threadCount))
        XCTAssertEqual(snap.max_transaction_ms, 157.0)
        XCTAssertEqual(snap.recent_slow_queries.count, 16)

        let expectedTotalQueryMs = Double(threadCount) * (100.0 * 2.0) + (0..<threadCount).reduce(0.0) { acc, idx in
            acc + 2.0 * (120.0 + Double(idx))
        }
        let expectedAvgMs = ((expectedTotalQueryMs / Double(threadCount * 102)) * 1000.0).rounded() / 1000.0
        XCTAssertEqual(snap.avg_query_ms, expectedAvgMs)

        let cachesByName = Dictionary(uniqueKeysWithValues: snap.caches.map { ($0.cache_name, $0) })
        XCTAssertEqual(snap.caches.map(\.cache_name), ["media_cache", "prepared_statement", "read_cache"])
        XCTAssertEqual(cachesByName["prepared_statement"]?.hits, Int64(threadCount * 10))
        XCTAssertEqual(cachesByName["prepared_statement"]?.misses, Int64(threadCount * 2))
        XCTAssertEqual(cachesByName["prepared_statement"]?.evictions, Int64(threadCount))
        XCTAssertEqual(cachesByName["read_cache"]?.hits, Int64(threadCount * 6))
        XCTAssertEqual(cachesByName["read_cache"]?.misses, Int64(threadCount))
        XCTAssertEqual(cachesByName["media_cache"]?.hits, Int64(threadCount * 4))

        tracker.reset()
        let afterReset = tracker.snapshot()
        XCTAssertEqual(afterReset.total_queries, 0)
        XCTAssertEqual(afterReset.slow_query_count, 0)
        XCTAssertEqual(afterReset.max_query_ms, 0)
        XCTAssertEqual(afterReset.avg_query_ms, 0)
        XCTAssertEqual(afterReset.total_transactions, 0)
        XCTAssertEqual(afterReset.slow_transaction_count, 0)
        XCTAssertEqual(afterReset.max_transaction_ms, 0)
        XCTAssertTrue(afterReset.caches.isEmpty)
        XCTAssertTrue(afterReset.recent_slow_queries.isEmpty)
    }

    func testObservabilityBatchNormalizationOnRecorderAndDirectInsert() async throws {
        let dbURL = tempDir.appending(component: "obs_norm_paths.db", directoryHint: .notDirectory)
        let db = try DatabaseManager(path: dbURL.path)
        let recorder = ObservabilityRecorder(
            database: db, sessionId: "sess-rec-norm", flushBatchSize: 100, flushIntervalSeconds: 60.0
        )

        recorder.recordUIEvent(
            type: .tabSwitch,
            entityType: "tab",
            entityId: "review",
            meta: [
                "from": "dashboard",
                "to": "review",
                "prev_duration_ms": "1234",
                "dwell_ms": "1234",
                "last_tab": "dashboard",
                "trace_id": "tr_rec_1",
            ]
        )
        recorder.recordCaptureRun(ObsCaptureRunDraft(
            runId: "run-rec-1",
            sourceUrl: "https://ielts.koolearn.com/test?token=secret123&id=42",
            pageKind: "reading",
            outcome: .parseError,
            errorCode: "parse_failed",
            errorDetail: "Contact alice@example.com for help",
            metaJSON: " { } "
        ))
        recorder.recordPerfSample(ObsPerfSampleDraft(
            sampleKind: .fluidity,
            metricName: "custom_metric",
            value: 12.5,
            unit: "ms",
            metaJSON: "{}"
        ))
        _ = await recorder.flushNow()

        let recEvents = try db.fetchObservabilityEvents(sessionID: "sess-rec-norm")
        XCTAssertEqual(recEvents.count, 1)
        XCTAssertEqual(recEvents[0].trace_id, "tr_rec_1")
        XCTAssertEqual(recEvents[0].meta_json, #"{"from":"dashboard","to":"review","trace_id":"tr_rec_1"}"#)

        let recRuns = try db.fetchObservabilityRuns(sessionID: "sess-rec-norm")
        XCTAssertEqual(recRuns.count, 1)
        XCTAssertTrue(recRuns[0].source_url.contains("token=REDACTED"))
        XCTAssertFalse(recRuns[0].source_url.contains("secret123"))
        XCTAssertTrue(recRuns[0].error_detail?.contains("[REDACTED_EMAIL]") == true)
        XCTAssertNil(recRuns[0].meta_json)

        // Direct insertObservabilityBatch without alreadyNormalized must still normalize and sanitize
        let directWritten = try db.insertObservabilityBatch(ObsBatch(
            uiEvents: [
                ObsUIEventDraft(
                    sessionId: "sess-direct-norm",
                    ts: "2026-12-24T00:00:00.000Z",
                    rawEventType: ObsUIEventType.tabSwitch.rawValue,
                    metaJSON: #"{"prev_duration_ms":"500","from":"clips","trace_id":"tr_direct_1"}"#
                ),
            ],
            inputEvents: [
                ObsInputEventDraft(
                    sessionId: "sess-direct-norm",
                    ts: "2026-12-24T00:00:01.000Z",
                    surface: "clips",
                    fieldName: "note",
                    contentText: "direct input body",
                    metaJSON: " { } "
                ),
            ],
            captureRuns: [
                ObsCaptureRunDraft(
                    runId: "run-direct-1",
                    sessionId: "sess-direct-norm",
                    ts: "2026-12-24T00:00:02.000Z",
                    sourceUrl: "https://ielts.koolearn.com/test?api_key=xyz999",
                    pageKind: "listening",
                    outcome: .mediaFailed,
                    errorDetail: "Bearer secretTokenValue123",
                    metaJSON: "   "
                ),
            ]
        ))
        XCTAssertEqual(directWritten, 3)

        let directEvents = try db.fetchObservabilityEvents(sessionID: "sess-direct-norm")
        XCTAssertEqual(directEvents.count, 1)
        XCTAssertEqual(directEvents[0].trace_id, "tr_direct_1")
        XCTAssertEqual(directEvents[0].meta_json, #"{"from":"clips","trace_id":"tr_direct_1"}"#)

        let directInputs = try db.fetchObservabilityInputEvents(sessionID: "sess-direct-norm")
        XCTAssertEqual(directInputs.count, 1)
        XCTAssertEqual(directInputs[0].content_hash, ObsSanitizer.sha256Hex("direct input body"))
        XCTAssertNil(directInputs[0].meta_json)

        let directRuns = try db.fetchObservabilityRuns(sessionID: "sess-direct-norm")
        XCTAssertEqual(directRuns.count, 1)
        XCTAssertTrue(directRuns[0].source_url.contains("api_key=REDACTED"))
        XCTAssertFalse(directRuns[0].source_url.contains("xyz999"))
        XCTAssertTrue(directRuns[0].error_detail?.contains("Bearer REDACTED") == true)
        XCTAssertNil(directRuns[0].meta_json)
    }

    func testMainThreadHangObserverDispatchesFluidityHandlerOffMainThread() throws {
        final class MainThreadProbe: Sendable {
            private struct State: Sendable {
                var calledOnMainValues: [Bool] = []
                var signaled = false
            }

            private let state = OSAllocatedUnfairLock(initialState: State())
            let sem = DispatchSemaphore(value: 0)

            func record(isMain: Bool) {
                let shouldSignal = state.withLock { state -> Bool in
                    state.calledOnMainValues.append(isMain)
                    let shouldSignal = !state.signaled
                    state.signaled = true
                    return shouldSignal
                }
                if shouldSignal { sem.signal() }
            }

            func values() -> [Bool] {
                state.withLock { $0.calledOnMainValues }
            }
        }

        XCTAssertTrue(Thread.isMainThread)
        let dbURL = tempDir.appending(component: "hang_observer_off_main.db", directoryHint: .notDirectory)
        let db = try DatabaseManager(path: dbURL.path)
        let recorder = ObservabilityRecorder(
            database: db, sessionId: "sess-hang-off-main", flushBatchSize: 50, flushIntervalSeconds: 60.0
        )
        let probe = MainThreadProbe()
        let observer = MainThreadHangObserver(
            hitchThresholdMs: 20.0, hangThresholdMs: 40.0, hitchCooldownSeconds: 0.0, recorder: recorder
        ) {
            probe.record(isMain: Thread.isMainThread)
            return ["tab": "review"]
        }

        observer.start()
        let mainRL = CFRunLoopGetMain()
        CFRunLoopPerformBlock(mainRL, CFRunLoopMode.defaultMode.rawValue) {
            usleep(65_000)
        }
        CFRunLoopWakeUp(mainRL)
        _ = CFRunLoopRunInMode(.defaultMode, 0.20, false)
        let waitResult = probe.sem.wait(timeout: .now() + 2.0)
        observer.stop()

        XCTAssertEqual(waitResult, .success, "Expected MainThreadHangObserver fluidity handler to run on background queue")
        let vals = probe.values()
        XCTAssertFalse(vals.isEmpty)
        XCTAssertTrue(vals.allSatisfy { !$0 }, "metaProvider must run off the main thread, got: \(vals)")
        XCTAssertGreaterThanOrEqual(observer.fluidityStats().hang_count, 1)
    }

    func testPrefetchMediaRecordsBatchedAllowlistRejectionTelemetryAndSanitizesSecrets() async throws {
        defer { KoolearnMediaDownloader.configureObservabilityRecorder(nil) }
        let dbURL = tempDir.appending(component: "prefetch_allowlist_obs.db", directoryHint: .notDirectory)
        let db = try DatabaseManager(path: dbURL.path)
        let sessionId = "sess-prefetch-allowlist"
        let recorder = ObservabilityRecorder(
            database: db, sessionId: sessionId, flushBatchSize: 100, flushIntervalSeconds: 60.0
        )

        await KoolearnMediaDownloader.prefetchMedia(
            urls: [
                ("https://bucket.cos.ap-beijing.myqcloud.com/ielts/part1.mp3?token=SECRET_PREFETCH_TOK_1", .audio),
                ("https://cdn.example.invalid/charts/task1.png?api_key=SECRET_PREFETCH_KEY_2", .image),
                ("https://chuguo-cos.koocdn.com/yd/imfile/teacher/demo.mp3", .audio),
            ],
            sourceUrl: "https://liuxue.koolearn.com/ielts/listen/result/?id=801",
            attachmentStore: db.attachmentStore,
            observabilityRecorder: recorder
        )
        _ = await recorder.flushNow()

        let events = try db.fetchObservabilityEvents(
            sessionID: sessionId, eventType: ObsUIEventType.errorRecovery.rawValue
        )
        XCTAssertEqual(events.count, 1, "Expected one batched error_recovery event for prefetch allowlist rejections")
        XCTAssertEqual(events[0].entity_type, "KoolearnMediaDownloader")
        XCTAssertEqual(events[0].entity_id, "host_not_allowed")
        let meta = try XCTUnwrap(events[0].meta_json)
        XCTAssertTrue(meta.contains(#""mode":"proactive_prefetch""#), "Unexpected prefetch meta: \(meta)")
        XCTAssertTrue(meta.contains(#""recovery":"fallback""#), "Unexpected prefetch meta: \(meta)")
        XCTAssertTrue(meta.contains(#""rejected_host_count":"2""#), "Unexpected prefetch meta: \(meta)")
        XCTAssertTrue(meta.contains("bucket.cos.ap-beijing.myqcloud.com"), "Expected sanitized cloud host in meta: \(meta)")
        XCTAssertTrue(meta.contains("cdn.example.invalid"), "Expected sanitized external host in meta: \(meta)")
        XCTAssertFalse(meta.contains("SECRET_PREFETCH_TOK_1"), "Secret query param must not leak into prefetch telemetry")
        XCTAssertFalse(meta.contains("SECRET_PREFETCH_KEY_2"), "Secret query param must not leak into prefetch telemetry")

        // Verify headless nil-recorder invocation succeeds cleanly.
        KoolearnMediaDownloader.configureObservabilityRecorder(nil)
        await KoolearnMediaDownloader.prefetchMedia(
            urls: [("https://untrusted.example.invalid/headless.png", .image)],
            sourceUrl: "https://liuxue.koolearn.com/ielts/write/result/?id=802",
            attachmentStore: db.attachmentStore,
            observabilityRecorder: nil
        )
    }

    func testCacheMediaIfNeededEmitsErrorRecoveryAndDiagnosticForAllowlistOnlyRejections() async throws {
        defer { KoolearnMediaDownloader.configureObservabilityRecorder(nil) }
        let dbURL = tempDir.appending(component: "cache_allowlist_only_obs.db", directoryHint: .notDirectory)
        let db = try DatabaseManager(path: dbURL.path)
        let sessionId = "sess-cache-allowlist-only"
        let recorder = ObservabilityRecorder(
            database: db, sessionId: sessionId, flushBatchSize: 100, flushIntervalSeconds: 60.0
        )

        let writingDraft = CaptureDraft.writing(CapturedWritingDraft(
            taskType: .task1,
            testName: "Allowlist Rejection Chart Test",
            promptText: "Summarize the chart.",
            essayText: "The chart illustrates energy production.",
            wordCount: 6,
            imageUrl: "https://media-bucket.oss-cn-beijing.aliyuncs.com/charts/q1.png?token=SECRET_WRITING_TOK",
            sourceUrl: "https://liuxue.koolearn.com/ielts/write/result/?id=803"
        ))
        let outcome = await KoolearnMediaDownloader.cacheMediaIfNeeded(
            for: writingDraft,
            attachmentStore: db.attachmentStore,
            observabilityRecorder: recorder
        )
        _ = await recorder.flushNow()

        XCTAssertEqual(outcome.failedCount, 0)
        XCTAssertEqual(outcome.rejectedHostCount, 1)
        let diag = try XCTUnwrap(outcome.diagnosticMessage, "Allowlist-only rejection must surface a diagnostic fallback warning")
        XCTAssertTrue(diag.contains("白名单"), "Expected allowlist fallback warning, got: \(diag)")

        let events = try db.fetchObservabilityEvents(
            sessionID: sessionId, eventType: ObsUIEventType.errorRecovery.rawValue
        )
        XCTAssertEqual(events.count, 1, "Expected error_recovery UI event for allowlist-only capture rejection")
        XCTAssertEqual(events[0].entity_type, "KoolearnMediaDownloader")
        XCTAssertEqual(events[0].entity_id, "host_not_allowed")
        let meta = try XCTUnwrap(events[0].meta_json)
        XCTAssertTrue(meta.contains(#""rejected_host_count":"1""#), "Expected rejected_host_count=1 in meta: \(meta)")
        XCTAssertTrue(meta.contains(#""recovery":"fallback""#), "Expected fallback recovery in meta: \(meta)")
        XCTAssertTrue(meta.contains("media-bucket.oss-cn-beijing.aliyuncs.com"), "Expected sanitized host in meta: \(meta)")
        XCTAssertFalse(meta.contains("SECRET_WRITING_TOK"), "Secret query token must not leak into capture telemetry")
    }

    func testMediaDownloaderRetryAndFlightPromotionTelemetry() async throws {
        defer { KoolearnMediaDownloader.configureObservabilityRecorder(nil) }
        let dbURL = tempDir.appending(component: "retry_promotion_obs.db", directoryHint: .notDirectory)
        let db = try DatabaseManager(path: dbURL.path)
        let sessionId = "sess-retry-promotion"
        let recorder = ObservabilityRecorder(
            database: db, sessionId: sessionId, flushBatchSize: 100, flushIntervalSeconds: 60.0
        )
        KoolearnMediaDownloader.configureObservabilityRecorder(recorder)

        let auth = await KoolearnMediaDownloader.verifyAuthRefreshBeforeCooldown()
        XCTAssertTrue(auth.succeededAfterRefresh)
        XCTAssertEqual(auth.refreshCalls, 1)

        let transient = await KoolearnMediaDownloader.verifyTransientRetryTelemetry()
        XCTAssertTrue(transient.succeededAfterRetry, "Expected transient 503 retry to succeed")
        XCTAssertEqual(transient.attempts, 2)

        let promo = await KoolearnMediaDownloader.verifySingleFlightPriorityPromotion()
        XCTAssertTrue(promo.promotedBeforeBlockerFinished)

        _ = await recorder.flushNow()

        let retryEvents = try db.fetchObservabilityEvents(
            sessionID: sessionId, eventType: ObsUIEventType.errorRecovery.rawValue
        )
        XCTAssertGreaterThanOrEqual(retryEvents.count, 2, "Expected error_recovery retry events for cookie refresh and transient retry")
        let retryMetas = retryEvents.compactMap(\.meta_json)
        XCTAssertTrue(
            retryMetas.contains {
                $0.contains(#""recovery":"retry""#)
                    && $0.contains(#""outcome":"succeeded""#)
                    && $0.contains(#""auth_refresh_count":"1""#)
            },
            "Expected cookie refresh retry telemetry in: \(retryMetas)"
        )
        XCTAssertTrue(
            retryMetas.contains {
                $0.contains(#""recovery":"retry""#)
                    && $0.contains(#""outcome":"succeeded""#)
                    && $0.contains(#""transient_retry_count":"1""#)
            },
            "Expected transient retry telemetry in: \(retryMetas)"
        )

        let gateEvents = try db.fetchObservabilityEvents(
            sessionID: sessionId, eventType: ObsUIEventType.mediaGate.rawValue
        )
        XCTAssertTrue(
            gateEvents.contains { $0.entity_type == "media_single_flight" && $0.entity_id == "flight_promoted" },
            "Expected flight_promoted UI event in: \(gateEvents)"
        )

        // Verify .capture perf sample recorded for transient retry backoff latency.
        let backoffValues = IELTSTestSupport.querySQL(
            at: dbURL.path,
            sql: "SELECT metric_name, value FROM obs_perf_samples WHERE session_id = ? AND sample_kind = 'capture' AND metric_name = 'media_retry_backoff_ms';",
            parameters: [sessionId]
        ) { $0.double(1) }
        XCTAssertEqual(backoffValues.count, 1, "Expected 1 media_retry_backoff_ms perf sample for transient retry")
        XCTAssertGreaterThan(backoffValues[0], 0.0)
    }

    func testSpeakingAudioDurationProbeFailureRecordsTelemetry() async throws {
        defer { KoolearnMediaDownloader.configureObservabilityRecorder(nil) }
        let dbURL = tempDir.appending(component: "audio_probe_fail_obs.db", directoryHint: .notDirectory)
        let db = try DatabaseManager(path: dbURL.path)
        let sessionId = "sess-audio-probe-fail"
        let recorder = ObservabilityRecorder(
            database: db, sessionId: sessionId, flushBatchSize: 100, flushIntervalSeconds: 60.0
        )

        let unreadableRelPath = try db.attachmentStore.saveAttachment(
            data: Data("corrupt-not-a-valid-m4a-audio-container".utf8),
            kind: .audio,
            preferredExtension: "m4a"
        )
        let speakingDraft = CaptureDraft.speaking(CapturedSpeakingDraft(
            topicTitle: "Unreadable Audio Duration Probe",
            partScope: "part1",
            questions: [
                CapturedSpeakingQuestionDraft(
                    part: 1,
                    turnOrder: 1,
                    examinerQuestion: "Tell me about your hometown.",
                    userAudioLocalPath: unreadableRelPath,
                    userAudioDurationSec: nil,
                    userTranscript: "I come from a coastal city."
                ),
            ],
            sourceUrl: "https://liuxue.koolearn.com/ielts/speak/result/?id=804"
        ))

        let outcome = await KoolearnMediaDownloader.cacheMediaIfNeeded(
            for: speakingDraft,
            attachmentStore: db.attachmentStore,
            observabilityRecorder: recorder
        )
        _ = await recorder.flushNow()

        if case .speaking(let updated) = outcome.draft {
            XCTAssertNil(updated.questions.first?.userAudioDurationSec, "Unreadable audio duration must remain nil")
        } else {
            XCTFail("Expected speaking draft from cacheMediaIfNeeded")
        }

        let events = try db.fetchObservabilityEvents(
            sessionID: sessionId, eventType: ObsUIEventType.errorRecovery.rawValue
        )
        XCTAssertTrue(
            events.contains { $0.entity_type == "KoolearnMediaDownloader" && $0.entity_id == "audio_duration_probe_failed" },
            "Expected audio_duration_probe_failed error_recovery event, got: \(events)"
        )
    }

    func testBackupManifestSHA256ValidationRejectsMalformedAndUnreadableEntries() throws {
        let dbDir = tempDir.appending(component: "backup_manifest_hardening", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: dbDir, withIntermediateDirectories: true)
        let dbURL = dbDir.appending(component: "test.db", directoryHint: .notDirectory)
        let db = try DatabaseManager(path: dbURL.path)
        defer { db.close() }

        let pngData = try XCTUnwrap(
            Data(base64Encoded: "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mP8/x8AAwMCAO+a8L8AAAAASUVORK5CYII=")
        )
        let relPath = try db.attachmentStore.saveAttachment(data: pngData, kind: .image, preferredExtension: "png")

        // 1. Healthy backup snapshot passes verification and writes valid 64-char lowercase hex digests.
        let snap = try db.createBackupSnapshot(prefix: "hardening-ok", keepCount: 5)
        let okResult = try db.verifyBackupSnapshot(at: snap.backup_path)
        XCTAssertTrue(okResult.ok, "Healthy backup must verify ok: \(okResult.errors)")
        XCTAssertTrue(okResult.manifest_present)
        XCTAssertTrue(okResult.manifest_valid)
        let manifestData = try Data(contentsOf: URL(filePath: snap.manifest_path, directoryHint: .notDirectory))
        let decoded = try JSONDecoder().decode(AttachmentBackupManifest.self, from: manifestData)
        XCTAssertEqual(decoded.file_count, 1)
        XCTAssertNil(decoded.skipped_file_count)
        XCTAssertTrue(DatabaseManager.isValidSHA256Hex(try XCTUnwrap(decoded.entries.first?.sha256)))

        // 2. Malformed SHA-256 digests (empty, short, uppercase, non-hex) must fail verification.
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        for badDigest in [
            "",
            "abc123",
            String(repeating: "A", count: 64),
            String(repeating: "g", count: 64),
        ] {
            XCTAssertFalse(DatabaseManager.isValidSHA256Hex(badDigest))
            let tampered = AttachmentBackupManifest(
                created_at: decoded.created_at,
                database_path: decoded.database_path,
                backup_path: decoded.backup_path,
                attachments_root: decoded.attachments_root,
                file_count: 1,
                total_bytes: decoded.total_bytes,
                entries: [
                    AttachmentManifestEntry(
                        relative_path: relPath,
                        size_bytes: Int64(pngData.count),
                        mtime_iso: decoded.entries[0].mtime_iso,
                        sha256: badDigest
                    )
                ]
            )
            try encoder.encode(tampered).write(to: URL(filePath: snap.manifest_path, directoryHint: .notDirectory), options: [.atomic])
            let badResult = try db.verifyBackupSnapshot(at: snap.backup_path)
            XCTAssertFalse(badResult.ok, "Malformed digest '\(badDigest)' must fail verification")
            XCTAssertFalse(badResult.manifest_valid)
            XCTAssertTrue(
                badResult.errors.contains { $0.contains("invalid SHA-256 digest") },
                "Expected invalid SHA-256 digest error, got: \(badResult.errors)"
            )
        }

        // 3. Unreadable attachment during backup snapshot is skipped & reported instead of writing empty digest.
        let unreadableRel = try db.attachmentStore.saveAttachment(
            data: Data("unreadable-payload".utf8), kind: .audio, preferredExtension: "mp3"
        )
        let unreadableURL = try XCTUnwrap(db.attachmentStore.existingFileURL(forRelativePath: unreadableRel))
        // Skip chmod verification if running as root (UID 0 ignores 000 permissions).
        if geteuid() != 0 {
            XCTAssertEqual(chmod(unreadableURL.path, 0), 0)
            defer { _ = chmod(unreadableURL.path, 0o644) }

            let errorBox = OSAllocatedUnfairLock(initialState: [(String, String)]())
            db.onDatabaseError = { code, msg in
                errorBox.withLock { $0.append((code, msg)) }
            }
            defer { db.onDatabaseError = nil }

            let partialSnap = try db.createBackupSnapshot(prefix: "hardening-unreadable", keepCount: 5)
            let partialManifest = try JSONDecoder().decode(
                AttachmentBackupManifest.self,
                from: Data(contentsOf: URL(filePath: partialSnap.manifest_path, directoryHint: .notDirectory))
            )
            XCTAssertEqual(partialManifest.file_count, 1)
            XCTAssertEqual(partialManifest.skipped_file_count, 1)
            XCTAssertFalse(partialManifest.entries.contains { $0.sha256.isEmpty })
            XCTAssertTrue(
                errorBox.withLock { $0.contains { $0.0 == "attachment_manifest_hash_failed" } },
                "Expected attachment_manifest_hash_failed callback"
            )

            let partialVerify = try db.verifyBackupSnapshot(at: partialSnap.backup_path)
            XCTAssertFalse(partialVerify.ok)
            XCTAssertFalse(partialVerify.manifest_valid)
            XCTAssertTrue(
                partialVerify.errors.contains { $0.contains("skipped unreadable attachment") },
                "Expected skipped unreadable attachment error, got: \(partialVerify.errors)"
            )
        }
    }

    private func healthTableRowCount(_ report: DatabaseHealthReport, _ tableName: String) -> Int64 {
        report.tables.first(where: { $0.name == tableName })?.row_count ?? -1
    }

    func testDeepHealthCacheInvalidatesOnSequentialLocalAndObservabilityWritesWAL() throws {
        let dbURL = tempDir.appending(component: "deep_health_wal_writes.db", directoryHint: .notDirectory)
        let db = try DatabaseManager(path: dbURL.path)
        defer { db.close() }

        // Warm cache and exercise multiple pooled read connections.
        let warmGroup = DispatchGroup()
        let warmErrors = OSAllocatedUnfairLock(initialState: [String]())
        for _ in 0..<4 {
            warmGroup.enter()
            DispatchQueue.global(qos: .userInitiated).async {
                defer { warmGroup.leave() }
                do {
                    _ = try db.fetchDiagnosticsBundle(forceRefreshDeepHealth: false)
                } catch {
                    warmErrors.withLock { $0.append(error.localizedDescription) }
                }
            }
        }
        warmGroup.wait()
        XCTAssertTrue(warmErrors.withLock { $0.isEmpty }, "Warmup reads failed: \(warmErrors.withLock { $0 })")

        let initialBundle = try db.fetchDiagnosticsBundle(forceRefreshDeepHealth: false)
        XCTAssertEqual(healthTableRowCount(initialBundle.health, "study_clips"), 0)
        XCTAssertEqual(healthTableRowCount(initialBundle.health, "obs_sessions"), 0)
        XCTAssertEqual(initialBundle.health.foreign_key_violations, 0)

        // Write 1: local mutation invalidates deep health cache immediately.
        _ = try db.upsertStudyClip(
            selectedText: "ubiquitous",
            contextSentence: "Smartphones are ubiquitous in modern classrooms."
        )
        let afterLocalWrite = try db.fetchDiagnosticsBundle(forceRefreshDeepHealth: false)
        XCTAssertEqual(healthTableRowCount(afterLocalWrite.health, "study_clips"), 1)
        XCTAssertEqual(afterLocalWrite.health.foreign_key_violations, 0)

        // Write 2: observability write invalidates deep health cache without bumping mutationEpoch,
        // and introducing a foreign key violation is reflected immediately in both bundle and SLO report.
        let epochBeforeObs = db.currentMutationEpoch
        try db.recordSessionStart(sessionId: "deep-health-obs-1")
        XCTAssertEqual(
            db.currentMutationEpoch, epochBeforeObs,
            "Observability write must not increment mutationEpoch or thrash UI readCache"
        )
        let afterObsWrite = try db.fetchDiagnosticsBundle(forceRefreshDeepHealth: false)
        XCTAssertEqual(healthTableRowCount(afterObsWrite.health, "obs_sessions"), 1)
        let sloAfterObs = try db.fetchSLOReport()
        XCTAssertGreaterThan(sloAfterObs.obs_row_ratio, 0)

        IELTSTestSupport.executeRawSQL(
            at: dbURL.path,
            sql: """
            PRAGMA foreign_keys = OFF;
            INSERT INTO speaking_turns (session_id, part, turn_order, examiner_question)
            VALUES (999999, 1, 1, 'Orphan turn for FK violation check');
            """
        )
        try db.recordSessionStart(sessionId: "deep-health-obs-2")

        let afterSecondWriteSLO = try db.fetchSLOReport()
        let walCheck = try XCTUnwrap(afterSecondWriteSLO.checks.first { $0.id == "sqlite_wal_health" })
        XCTAssertEqual(walCheck.status, .critical)
        XCTAssertGreaterThan(afterSecondWriteSLO.obs_row_ratio, 0)

        let afterSecondWriteBundle = try db.fetchDiagnosticsBundle(forceRefreshDeepHealth: false)
        XCTAssertEqual(afterSecondWriteBundle.health.foreign_key_violations, 1)
        XCTAssertEqual(healthTableRowCount(afterSecondWriteBundle.health, "speaking_turns"), 1)
        XCTAssertEqual(healthTableRowCount(afterSecondWriteBundle.health, "obs_sessions"), 2)
    }

    func testDeepHealthCacheReusesEntryAcrossPooledReadConnectionsWhenIdleWAL() throws {
        let dbURL = tempDir.appending(component: "deep_health_wal_idle.db", directoryHint: .notDirectory)
        let db = try DatabaseManager(path: dbURL.path)
        defer { db.close() }

        // Warm pool so multiple read connections exist in idleReadConnections.
        let poolGroup = DispatchGroup()
        for _ in 0..<4 {
            poolGroup.enter()
            DispatchQueue.global(qos: .userInitiated).async {
                defer { poolGroup.leave() }
                _ = try? db.fetchDiagnosticsBundle(forceRefreshDeepHealth: false)
            }
        }
        poolGroup.wait()

        // Measure a forced live deep health scan (cache miss path).
        let beforeMiss = ObsQueryRuntimeTracker.shared.snapshot().total_queries
        let forced = try db.fetchDiagnosticsBundle(forceRefreshDeepHealth: true)
        let missQueries = ObsQueryRuntimeTracker.shared.snapshot().total_queries - beforeMiss
        XCTAssertTrue(forced.health.quick_check_ok)
        XCTAssertGreaterThanOrEqual(missQueries, 20)

        // Execute 4 concurrent cached reads across pooled connections with no intervening writes.
        let beforeHits = ObsQueryRuntimeTracker.shared.snapshot().total_queries
        let hitGroup = DispatchGroup()
        let hitErrors = OSAllocatedUnfairLock(initialState: [String]())
        for _ in 0..<4 {
            hitGroup.enter()
            DispatchQueue.global(qos: .userInitiated).async {
                defer { hitGroup.leave() }
                do {
                    let bundle = try db.fetchDiagnosticsBundle(forceRefreshDeepHealth: false)
                    if !bundle.health.quick_check_ok || bundle.health.foreign_key_violations != 0 {
                        hitErrors.withLock { $0.append("Unexpected health state on idle read") }
                    }
                } catch {
                    hitErrors.withLock { $0.append(error.localizedDescription) }
                }
            }
        }
        hitGroup.wait()
        let fourHitsQueries = ObsQueryRuntimeTracker.shared.snapshot().total_queries - beforeHits
        XCTAssertTrue(hitErrors.withLock { $0.isEmpty }, "Idle pooled reads failed: \(hitErrors.withLock { $0 })")
        // Each deep health scan runs >= 20 SQLite queries; 4 cache hits must avoid at least 60 queries vs 4 misses.
        XCTAssertLessThanOrEqual(fourHitsQueries, (missQueries * 4) - 60)
    }

    func testDeepHealthCacheInvalidatesOnMutationsInMemoryDatabase() throws {
        let db = try DatabaseManager(path: ":memory:")
        defer { db.close() }

        let initial = try db.fetchDiagnosticsBundle(forceRefreshDeepHealth: false)
        XCTAssertTrue(initial.health.quick_check_ok)
        XCTAssertEqual(initial.health.foreign_key_violations, 0)
        XCTAssertEqual(healthTableRowCount(initial.health, "study_clips"), 0)
        XCTAssertEqual(healthTableRowCount(initial.health, "obs_sessions"), 0)

        // Verify idle read reuses cached deep health on :memory:.
        let beforeMiss = ObsQueryRuntimeTracker.shared.snapshot().total_queries
        _ = try db.fetchDiagnosticsBundle(forceRefreshDeepHealth: true)
        let missQueries = ObsQueryRuntimeTracker.shared.snapshot().total_queries - beforeMiss

        let beforeHit = ObsQueryRuntimeTracker.shared.snapshot().total_queries
        _ = try db.fetchDiagnosticsBundle(forceRefreshDeepHealth: false)
        let hitQueries = ObsQueryRuntimeTracker.shared.snapshot().total_queries - beforeHit
        XCTAssertLessThanOrEqual(hitQueries, missQueries - 15)

        // Local mutation on :memory: invalidates cached deep health.
        _ = try db.upsertStudyClip(
            selectedText: "ephemeral",
            contextSentence: "In-memory databases are ephemeral by design."
        )
        let afterAppWrite = try db.fetchDiagnosticsBundle(forceRefreshDeepHealth: false)
        XCTAssertEqual(healthTableRowCount(afterAppWrite.health, "study_clips"), 1)

        // Observability write on :memory: invalidates cached deep health without bumping mutationEpoch.
        let epochBeforeObs = db.currentMutationEpoch
        try db.recordSessionStart(sessionId: "inmem-obs-session-1")
        XCTAssertEqual(db.currentMutationEpoch, epochBeforeObs)

        let afterObsWrite = try db.fetchDiagnosticsBundle(forceRefreshDeepHealth: false)
        XCTAssertEqual(healthTableRowCount(afterObsWrite.health, "obs_sessions"), 1)
        let slo = try db.fetchSLOReport()
        XCTAssertGreaterThan(slo.obs_row_ratio, 0)
    }

    func testDeepHealthCacheInvalidatesOnExternalWriterWAL() throws {
        let dbURL = tempDir.appending(component: "deep_health_external_writer.db", directoryHint: .notDirectory)
        let db = try DatabaseManager(path: dbURL.path)
        defer { db.close() }

        let initial = try db.fetchDiagnosticsBundle(forceRefreshDeepHealth: false)
        XCTAssertEqual(initial.health.foreign_key_violations, 0)
        XCTAssertEqual(healthTableRowCount(initial.health, "speaking_turns"), 0)

        // External SQLite connection introduces an orphan speaking_turns row.
        IELTSTestSupport.executeRawSQL(
            at: dbURL.path,
            sql: """
            PRAGMA foreign_keys = OFF;
            INSERT INTO speaking_turns (session_id, part, turn_order, examiner_question)
            VALUES (888888, 1, 1, 'External writer orphan turn');
            """
        )

        let afterExternalBundle = try db.fetchDiagnosticsBundle(forceRefreshDeepHealth: false)
        XCTAssertEqual(afterExternalBundle.health.foreign_key_violations, 1)
        XCTAssertEqual(healthTableRowCount(afterExternalBundle.health, "speaking_turns"), 1)

        let afterExternalSLO = try db.fetchSLOReport()
        let walCheck = try XCTUnwrap(afterExternalSLO.checks.first { $0.id == "sqlite_wal_health" })
        XCTAssertEqual(walCheck.status, .critical)
    }

    func testDeepHealthCacheDoesNotStorePreWriteSnapshotDuringConcurrentWritesWAL() throws {
        let dbURL = tempDir.appending(component: "deep_health_concurrent_writes.db", directoryHint: .notDirectory)
        let db = try DatabaseManager(path: dbURL.path)
        defer { db.close() }

        for i in 1...12 {
            db.invalidateReadCache()
            let group = DispatchGroup()
            let raceErrors = OSAllocatedUnfairLock(initialState: [String]())

            group.enter()
            DispatchQueue.global(qos: .userInitiated).async {
                defer { group.leave() }
                do {
                    _ = try db.fetchDiagnosticsBundle(forceRefreshDeepHealth: true)
                    _ = try db.fetchSLOReport()
                } catch {
                    raceErrors.withLock { $0.append("read: \(error.localizedDescription)") }
                }
            }

            group.enter()
            DispatchQueue.global(qos: .userInitiated).async {
                defer { group.leave() }
                do {
                    _ = try db.upsertStudyClip(
                        selectedText: "concurrent-word-\(i)",
                        contextSentence: "Concurrent write iteration \(i) sentence."
                    )
                    try db.recordSessionStart(sessionId: "concurrent-obs-session-\(i)")
                } catch {
                    raceErrors.withLock { $0.append("write: \(error.localizedDescription)") }
                }
            }

            group.wait()
            XCTAssertTrue(raceErrors.withLock { $0.isEmpty }, "Iteration \(i) errors: \(raceErrors.withLock { $0 })")

            let postBundle = try db.fetchDiagnosticsBundle(forceRefreshDeepHealth: false)
            XCTAssertEqual(
                healthTableRowCount(postBundle.health, "study_clips"), Int64(i),
                "Cached deep health returned stale study_clips count after concurrent write \(i)"
            )
            XCTAssertEqual(
                healthTableRowCount(postBundle.health, "obs_sessions"), Int64(i),
                "Cached deep health returned stale obs_sessions count after concurrent write \(i)"
            )
            let postSLO = try db.fetchSLOReport()
            XCTAssertGreaterThan(postSLO.obs_row_ratio, 0)
        }
    }

    func testCanonicalSourceURLNormalizationAndEdgeCases() {
        let normHost: (String) -> String = { $0 == "ielts.koolearn.com" ? "liuxue.koolearn.com" : $0 }

        // Default ports, scheme/host/path lowercasing, duplicate slashes, trailing slash, fragment, query filtering & sorting.
        let httpsURL = CaptureCanonicalIdentity.canonicalSourceURL(
            "  HTTPS://IELTS.Koolearn.COM:443//IELTS///Listen/Result///?z=2&a=%20b%20&a=a&utm_source=ad&spm=1&_t=2&fbclid=9#frag  ",
            normalizeHost: normHost
        )
        XCTAssertEqual(httpsURL, "https://liuxue.koolearn.com/ielts/listen/result?a=a&a=b&z=2")

        let httpURL = CaptureCanonicalIdentity.canonicalSourceURL(
            "HTTP://Example.COM:80//Path/To/Page/?from=nav&id=42#top"
        )
        XCTAssertEqual(httpURL, "http://example.com/path/to/page?id=42")

        // Non-default port is preserved and root path keeps single slash.
        XCTAssertEqual(
            CaptureCanonicalIdentity.canonicalSourceURL("https://example.com:8443///?utm_medium=email"),
            "https://example.com:8443/"
        )

        // Empty, whitespace, fragment-only, and unparseable URL fallbacks.
        XCTAssertEqual(CaptureCanonicalIdentity.canonicalSourceURL(""), "")
        XCTAssertEqual(CaptureCanonicalIdentity.canonicalSourceURL("   \n\t  "), "")
        XCTAssertEqual(CaptureCanonicalIdentity.canonicalSourceURL("#frag"), "")
        XCTAssertEqual(CaptureCanonicalIdentity.canonicalSourceURL("  HTTP://[::1  "), "http://[::1")
    }

    func testCanonicalRemoteURLKeyNormalizationAndEdgeCases() {
        // Default ports, duplicate slashes, preserved path case and trailing slash, query filtering & sorting.
        XCTAssertEqual(
            AttachmentStore.canonicalRemoteURLKey(
                "  HTTPS://CDN.Example.COM:443//Media///Path/Item/?z=2&a=%20b%20&a=a&x-amz-signature=abc&x-oss-expires=123&utm_campaign=x&token=tok#frag  "
            ),
            "https://cdn.example.com/Media/Path/Item/?a=a&a=b&z=2"
        )
        XCTAssertEqual(
            AttachmentStore.canonicalRemoteURLKey("HTTP://CDN.Example.COM:80//API/Item?sig=deadbeef&id=9"),
            "http://cdn.example.com/API/Item?id=9"
        )
        XCTAssertEqual(
            AttachmentStore.canonicalRemoteURLKey("https://cdn.example.com:8443/API/Item?id=9"),
            "https://cdn.example.com:8443/API/Item?id=9"
        )

        // Static media extensions drop all query parameters without leaving a trailing '?'.
        XCTAssertEqual(
            AttachmentStore.canonicalRemoteURLKey("https://chuguo-cos.koocdn.com//Audio/C19_T3_P1.MP3?id=keep&sign=drop#frag"),
            "https://chuguo-cos.koocdn.com/Audio/C19_T3_P1.MP3"
        )
        XCTAssertEqual(
            AttachmentStore.canonicalRemoteURLKey("https://chuguo-cos.koocdn.com/img/chart_1.png?"),
            "https://chuguo-cos.koocdn.com/img/chart_1.png"
        )

        // ieltsrecord_<10+ digits> token drops all query parameters without leaving a trailing '?'.
        XCTAssertEqual(
            AttachmentStore.canonicalRemoteURLKey("https://cdn.example.com/files/ieltsRecord_1234567890?keep=1&expires=999"),
            "https://cdn.example.com/files/ieltsRecord_1234567890"
        )

        // Empty, whitespace, fragment-only, and unparseable URL fallbacks.
        XCTAssertNil(AttachmentStore.canonicalRemoteURLKey(""))
        XCTAssertNil(AttachmentStore.canonicalRemoteURLKey("   \n\t  "))
        XCTAssertEqual(AttachmentStore.canonicalRemoteURLKey("#frag"), "#frag")
        XCTAssertEqual(AttachmentStore.canonicalRemoteURLKey("  HTTP://[::1  "), "HTTP://[::1")
    }

    func testMainThreadHangObserverDeterministicClassificationCooldownAndEdgeCases() {
        let nsPerMs: UInt64 = 1_000_000
        let clock = OSAllocatedUnfairLock<UInt64>(initialState: 1_000 * nsPerMs)
        let emittedHangs = OSAllocatedUnfairLock<[Double]>(initialState: [])
        let emittedHitches = OSAllocatedUnfairLock<[Double]>(initialState: [])

        let observer = MainThreadHangObserver(
            thresholdMs: 140.0,
            hitchThresholdMs: 25.0,
            hitchCooldownSeconds: 0.5,
            clockNs: { clock.withLock { $0 } },
            onHang: { ms in emittedHangs.withLock { $0.append(ms) } },
            onHitch: { ms in emittedHitches.withLock { $0.append(ms) } }
        )
        observer.start()
        defer { observer.stop() }

        // 1. Sub-threshold turn (10ms): updates max_turn_ms, emits neither hitch nor hang.
        clock.withLock { $0 = 1_000 * nsPerMs }
        observer.handleRunLoopActivityForTesting(.entry, isEndPhase: false)
        clock.withLock { $0 = 1_010 * nsPerMs }
        observer.handleRunLoopActivityForTesting(.beforeWaiting, isEndPhase: true)

        var stats = observer.fluidityStats()
        XCTAssertEqual(stats.hitch_count, 0)
        XCTAssertEqual(stats.hang_count, 0)
        XCTAssertEqual(stats.max_turn_ms, 10.0, accuracy: 0.001)
        XCTAssertNil(stats.last_hitch_ms)
        XCTAssertNil(stats.last_hang_ms)

        // 2. First hitch via .entry -> .beforeWaiting (45ms): increments hitch_count and emits callback.
        clock.withLock { $0 = 2_000 * nsPerMs }
        observer.handleRunLoopActivityForTesting(.entry, isEndPhase: false)
        clock.withLock { $0 = 2_045 * nsPerMs }
        observer.handleRunLoopActivityForTesting(.beforeWaiting, isEndPhase: true)

        stats = observer.fluidityStats()
        XCTAssertEqual(stats.hitch_count, 1)
        XCTAssertEqual(stats.hang_count, 0)
        XCTAssertEqual(stats.last_hitch_ms ?? -1, 45.0, accuracy: 0.001)
        XCTAssertEqual(stats.max_turn_ms, 45.0, accuracy: 0.001)
        XCTAssertEqual(emittedHitches.withLock { $0 }, [45.0])

        // 3. Second hitch within 500ms cooldown via .entry -> .beforeTimers (60ms):
        // increments hitch_count and updates max_turn_ms, but throttles onHitch callback.
        clock.withLock { $0 = 2_200 * nsPerMs }
        observer.handleRunLoopActivityForTesting(.entry, isEndPhase: false)
        clock.withLock { $0 = 2_260 * nsPerMs }
        observer.handleRunLoopActivityForTesting(.beforeTimers, isEndPhase: false)
        // End the turn started by .beforeTimers with a 10ms sub-threshold turn.
        clock.withLock { $0 = 2_270 * nsPerMs }
        observer.handleRunLoopActivityForTesting(.beforeWaiting, isEndPhase: true)

        stats = observer.fluidityStats()
        XCTAssertEqual(stats.hitch_count, 2)
        XCTAssertEqual(stats.hang_count, 0)
        XCTAssertEqual(stats.last_hitch_ms ?? -1, 60.0, accuracy: 0.001)
        XCTAssertEqual(stats.max_turn_ms, 60.0, accuracy: 0.001)
        XCTAssertEqual(emittedHitches.withLock { $0 }, [45.0])

        // 4. Third hitch after cooldown expires (705ms after last emit, 50ms turn): emits callback again.
        clock.withLock { $0 = 2_700 * nsPerMs }
        observer.handleRunLoopActivityForTesting(.entry, isEndPhase: false)
        clock.withLock { $0 = 2_750 * nsPerMs }
        observer.handleRunLoopActivityForTesting(.beforeWaiting, isEndPhase: true)

        stats = observer.fluidityStats()
        XCTAssertEqual(stats.hitch_count, 3)
        XCTAssertEqual(stats.hang_count, 0)
        XCTAssertEqual(stats.last_hitch_ms ?? -1, 50.0, accuracy: 0.001)
        XCTAssertEqual(stats.max_turn_ms, 60.0, accuracy: 0.001)
        XCTAssertEqual(emittedHitches.withLock { $0 }, [45.0, 50.0])

        // 5. Hang via .entry -> .beforeTimers (180ms >= 140ms): mutually exclusive with hitch_count.
        clock.withLock { $0 = 3_000 * nsPerMs }
        observer.handleRunLoopActivityForTesting(.entry, isEndPhase: false)
        clock.withLock { $0 = 3_180 * nsPerMs }
        observer.handleRunLoopActivityForTesting(.beforeTimers, isEndPhase: false)
        clock.withLock { $0 = 3_185 * nsPerMs }
        observer.handleRunLoopActivityForTesting(.beforeWaiting, isEndPhase: true)

        stats = observer.fluidityStats()
        XCTAssertEqual(stats.hitch_count, 3)
        XCTAssertEqual(stats.hang_count, 1)
        XCTAssertEqual(stats.last_hang_ms ?? -1, 180.0, accuracy: 0.001)
        XCTAssertEqual(stats.max_turn_ms, 180.0, accuracy: 0.001)
        XCTAssertEqual(emittedHangs.withLock { $0 }, [180.0])

        // 6. Non-monotonic timestamps (equal and backwards) are ignored cleanly.
        clock.withLock { $0 = 4_000 * nsPerMs }
        observer.handleRunLoopActivityForTesting(.entry, isEndPhase: false)
        observer.handleRunLoopActivityForTesting(.beforeWaiting, isEndPhase: true)

        clock.withLock { $0 = 4_000 * nsPerMs }
        observer.handleRunLoopActivityForTesting(.entry, isEndPhase: false)
        clock.withLock { $0 = 3_500 * nsPerMs }
        observer.handleRunLoopActivityForTesting(.beforeWaiting, isEndPhase: true)

        stats = observer.fluidityStats()
        XCTAssertEqual(stats.hitch_count, 3)
        XCTAssertEqual(stats.hang_count, 1)
        XCTAssertEqual(stats.max_turn_ms, 180.0, accuracy: 0.001)

        // 7. stop() resets turnStartActiveNs and ignores activity while stopped and across restart.
        clock.withLock { $0 = 5_000 * nsPerMs }
        observer.handleRunLoopActivityForTesting(.entry, isEndPhase: false)
        observer.stop()

        clock.withLock { $0 = 6_000 * nsPerMs }
        observer.handleRunLoopActivityForTesting(.beforeWaiting, isEndPhase: true)

        observer.start()
        clock.withLock { $0 = 6_500 * nsPerMs }
        observer.handleRunLoopActivityForTesting(.beforeWaiting, isEndPhase: true)

        stats = observer.fluidityStats()
        XCTAssertEqual(stats.hitch_count, 3)
        XCTAssertEqual(stats.hang_count, 1)
        XCTAssertEqual(stats.max_turn_ms, 180.0, accuracy: 0.001)
        XCTAssertEqual(emittedHangs.withLock { $0 }, [180.0])
        XCTAssertEqual(emittedHitches.withLock { $0 }, [45.0, 50.0])
    }

    func testMainThreadHangObserverObservabilityRecorderPersistenceDeterministic() throws {
        let dbURL = tempDir.appending(component: "hang_observer_deterministic.db", directoryHint: .notDirectory)
        let db = try DatabaseManager(path: dbURL.path)
        defer { db.close() }

        let recorder = ObservabilityRecorder(
            database: db,
            sessionId: "sess-hang-deterministic",
            flushBatchSize: 50,
            flushIntervalSeconds: 60.0
        )

        let nsPerMs: UInt64 = 1_000_000
        let clock = OSAllocatedUnfairLock<UInt64>(initialState: 1_000 * nsPerMs)
        let observer = MainThreadHangObserver(
            hitchThresholdMs: 20.0,
            hangThresholdMs: 500.0,
            hitchCooldownSeconds: 0.0,
            clockNs: { clock.withLock { $0 } },
            recorder: recorder
        ) {
            ["tab": "clips"]
        }
        observer.start()
        defer { observer.stop() }

        // Deterministic 40ms hitch.
        clock.withLock { $0 = 1_000 * nsPerMs }
        observer.handleRunLoopActivityForTesting(.entry, isEndPhase: false)
        clock.withLock { $0 = 1_040 * nsPerMs }
        observer.handleRunLoopActivityForTesting(.beforeWaiting, isEndPhase: true)

        // Deterministic 550ms hang.
        clock.withLock { $0 = 2_000 * nsPerMs }
        observer.handleRunLoopActivityForTesting(.entry, isEndPhase: false)
        clock.withLock { $0 = 2_550 * nsPerMs }
        observer.handleRunLoopActivityForTesting(.beforeWaiting, isEndPhase: true)

        observer.stop()
        MainThreadHangObserver.drainFluidityQueueForTesting()

        let stats = observer.fluidityStats()
        XCTAssertEqual(stats.hitch_count, 1)
        XCTAssertEqual(stats.hang_count, 1)
        XCTAssertEqual(stats.last_hitch_ms ?? -1, 40.0, accuracy: 0.001)
        XCTAssertEqual(stats.last_hang_ms ?? -1, 550.0, accuracy: 0.001)
        XCTAssertEqual(stats.max_turn_ms, 550.0, accuracy: 0.001)

        let flushed = recorder.flushSynchronouslyForTermination(includeSQLiteCacheHitRates: false)
        XCTAssertEqual(flushed, 2)

        struct PersistedFluiditySample {
            let sampleKind: String
            let metricName: String
            let value: Double
            let unit: String
            let metaJSON: String
        }

        let rows = IELTSTestSupport.querySQL(
            at: dbURL.path,
            sql: """
            SELECT sample_kind, metric_name, value, unit, COALESCE(meta_json, '{}')
            FROM obs_perf_samples
            WHERE session_id = ? AND metric_name IN ('hitch_ms', 'hang_ms')
            ORDER BY id ASC;
            """,
            parameters: ["sess-hang-deterministic"]
        ) { reader in
            PersistedFluiditySample(
                sampleKind: reader.string(0),
                metricName: reader.string(1),
                value: reader.double(2),
                unit: reader.string(3),
                metaJSON: reader.string(4)
            )
        }

        XCTAssertEqual(rows.count, 2)
        let byMetric = Dictionary(uniqueKeysWithValues: rows.map { ($0.metricName, $0) })

        let hitchRow = try XCTUnwrap(byMetric[ObsPerfMetricName.hitchMs])
        XCTAssertEqual(hitchRow.sampleKind, ObsPerfSampleKind.fluidity.rawValue)
        XCTAssertEqual(hitchRow.value, 40.0, accuracy: 0.001)
        XCTAssertEqual(hitchRow.unit, "ms")
        let hitchMeta = try XCTUnwrap(
            JSONSerialization.jsonObject(with: Data(hitchRow.metaJSON.utf8)) as? [String: Any]
        )
        XCTAssertEqual(hitchMeta["source"] as? String, "runloop_observer")
        XCTAssertEqual(hitchMeta["threshold_ms"] as? String, "20")
        XCTAssertEqual(hitchMeta["tab"] as? String, "clips")

        let hangRow = try XCTUnwrap(byMetric[ObsPerfMetricName.hangMs])
        XCTAssertEqual(hangRow.sampleKind, ObsPerfSampleKind.fluidity.rawValue)
        XCTAssertEqual(hangRow.value, 550.0, accuracy: 0.001)
        XCTAssertEqual(hangRow.unit, "ms")
        let hangMeta = try XCTUnwrap(
            JSONSerialization.jsonObject(with: Data(hangRow.metaJSON.utf8)) as? [String: Any]
        )
        XCTAssertEqual(hangMeta["source"] as? String, "runloop_observer")
        XCTAssertEqual(hangMeta["threshold_ms"] as? String, "500")
        XCTAssertEqual(hangMeta["tab"] as? String, "clips")
    }
}
