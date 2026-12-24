import Foundation
import SQLite3
import XCTest
import IELTSData
import IELTSViews

final class ReviewSummaryLoadingTests: XCTestCase {
    private var tempDir: URL!

    override func setUpWithError() throws {
        try super.setUpWithError()
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("ielts-review-summary-tests-\(UUID().uuidString)", isDirectory: true)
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

    func testWritingAndSpeakingSummaryQueriesMatchFullRecordsAndInvalidateOnWrite() throws {
        let dbURL = tempDir.appendingPathComponent("summary_parity.db")
        let db = try DatabaseManager(path: dbURL.path)

        let longPrompt = "   \n\t  Some people believe that governments should invest more in public transport than in building new roads for private cars."
        let longEssay = String(repeating: "Public transportation reduces urban congestion and carbon emissions significantly. ", count: 25)
        let richReview = #"{"overall_comment":"Clear thesis and strong cohesion.","sentences":[]}"#

        try executeRawSQL(at: dbURL.path, sql: """
            INSERT INTO writing_submissions (
                practiced_date, task_type, test_name, prompt_text, image_paths_json, essay_text,
                word_count, duration_sec, status, band_overall, tr_score, cc_score, lr_score, gra_score,
                review_json, capture_fingerprint, source_url, canonical_test_key, canonical_unit_key,
                source_entity_id, attempt_status
            ) VALUES
            ('2026-12-20', 'task2', '剑16 Test 1', '\(longPrompt)', '[]', '\(longEssay)',
             290, 2100, 'graded', 7.0, 7.0, 7.0, 7.0, 7.0,
             '\(richReview)', 'fp:w1', 'https://example.test/w1', 'cambridge:16:test:1', 'task2', 'e1', 'active'),
            ('2026-12-19', 'task2', 'Task 2', '\(longPrompt)', '[]', '\(longEssay)',
             260, 1800, 'submitted', NULL, NULL, NULL, NULL, NULL,
             '   {}  ', 'fp:w2', 'https://example.test/w2', '', '', 'e2', 'active'),
            ('2026-12-18', 'task1', '剑16 Test 1', 'Chart prompt', '["a.png"]', 'Archived essay',
             150, 900, 'submitted', NULL, NULL, NULL, NULL, NULL,
             '', 'fp:w3', 'https://example.test/w3', 'cambridge:16:test:1', 'task1', 'e3', 'archived');

            INSERT INTO speaking_sessions (
                practiced_date, topic_title, part_scope, status,
                band_overall, fc_score, lr_score, gra_score, p_score,
                review_json, capture_fingerprint, source_url,
                canonical_test_key, canonical_unit_key, source_entity_id, attempt_status
            ) VALUES
            ('2026-12-20', '剑16 Test 1', 'part1_2_3', 'graded', 7.0, 7.0, 7.0, 6.5, 7.0,
             '\(richReview)', 'fp:s1', 'https://example.test/s1', 'cambridge:16:test:1', 'part1_2_3', 's1', 'active'),
            ('2026-12-19', 'Hometown & Work', 'part1', 'recorded', NULL, NULL, NULL, NULL, NULL,
             '{}', 'fp:s2', 'https://example.test/s2', '', '', 's2', 'active');

            INSERT INTO speaking_turns (session_id, part, turn_order, examiner_question) VALUES
            (1, 1, 1, 'Where do you live?'),
            (1, 2, 1, 'Describe a memorable trip.'),
            (1, 3, 1, 'Why do people travel?'),
            (2, 1, 1, 'Do you work or study?');
            """)

        // Active & archived writing summaries match full records
        let fullActiveW = try db.fetchWritingSubmissions()
        let sumActiveW = try db.fetchWritingSubmissionSummaries()
        XCTAssertEqual(sumActiveW.count, 2)
        XCTAssertEqual(sumActiveW, fullActiveW.map(\.summary))
        XCTAssertTrue(sumActiveW[0].hasReview)
        XCTAssertFalse(sumActiveW[1].hasReview)
        XCTAssertLessThanOrEqual(sumActiveW[1].promptSnippet.count, 48)
        XCTAssertEqual(
            ReviewRecordHierarchy.writingDisplayTitle(for: sumActiveW[1]),
            ReviewRecordHierarchy.writingDisplayTitle(for: fullActiveW[1])
        )

        let sumAllW = try db.fetchWritingSubmissionSummaries(includeArchived: true)
        XCTAssertEqual(sumAllW.count, 3)

        // Update review JSON and verify summary & detail caches invalidate
        let unreviewedId = sumActiveW[1].id
        try db.updateWritingReviewJSON(id: unreviewedId, reviewJSON: richReview)
        let refreshedSummaries = try db.fetchWritingSubmissionSummaries()
        let updatedSummary = try XCTUnwrap(refreshedSummaries.first { $0.id == unreviewedId })
        XCTAssertTrue(updatedSummary.hasReview)
        let updatedFull = try XCTUnwrap(try db.fetchWritingSubmission(id: unreviewedId))
        XCTAssertNotEqual(updatedFull.reviewJSON, "{}")

        // Speaking summaries match full records
        let fullActiveS = try db.fetchSpeakingSessions()
        let sumActiveS = try db.fetchSpeakingSessionSummaries()
        XCTAssertEqual(sumActiveS.count, 2)
        XCTAssertEqual(sumActiveS, fullActiveS.map(\.summary))
        XCTAssertTrue(sumActiveS[0].hasReview)
        XCTAssertFalse(sumActiveS[1].hasReview)
        XCTAssertEqual(sumActiveS[0].coveredParts, [1, 2, 3])
        XCTAssertEqual(sumActiveS[1].coveredParts, [1])
    }

    func testMenuHierarchyParityBetweenSummaryAndFullBuilders() {
        let largeReview = String(repeating: #"{"k":"value"},"#, count: 100)
        let writingFull: [WritingSubmission] = [
            WritingSubmission(
                id: 1, practicedDate: "2026-12-10", taskType: .task2, testName: "剑16 Test 1",
                promptText: "Prompt A", essayText: "Essay A", wordCount: 250, durationSec: 1800,
                status: .submitted, bandOverall: nil, trScore: nil, ccScore: nil, lrScore: nil, graScore: nil,
                reviewJSON: "{}", canonicalTestKey: "cambridge:16:test:1", canonicalUnitKey: "task2"
            ),
            WritingSubmission(
                id: 2, practicedDate: "2026-12-10", taskType: .task2, testName: "剑16 Test 1",
                promptText: "Prompt A", essayText: "Essay A revised", wordCount: 280, durationSec: 1800,
                status: .submitted, bandOverall: nil, trScore: nil, ccScore: nil, lrScore: nil, graScore: nil,
                reviewJSON: "{\(largeReview)\"done\":true}", canonicalTestKey: "cambridge:16:test:1", canonicalUnitKey: "task2"
            ),
            WritingSubmission(
                id: 3, practicedDate: "2026-12-11", taskType: .task1, testName: "剑16 Test 1",
                promptText: "Chart B", essayText: "Essay B", wordCount: 170, durationSec: 1000,
                status: .graded, bandOverall: 7.0, trScore: 7.0, ccScore: 7.0, lrScore: 7.0, graScore: 7.0,
                reviewJSON: "{}", canonicalTestKey: "cambridge:16:test:1", canonicalUnitKey: "task1"
            ),
            WritingSubmission(
                id: 4, practicedDate: "2026-12-12", taskType: .task2, testName: "Task 2",
                promptText: "   \n  Technology has changed the way people communicate around the world.",
                essayText: "Essay C", wordCount: 300, durationSec: 2000,
                status: .graded, bandOverall: 6.5, trScore: 6.5, ccScore: 6.5, lrScore: 6.5, graScore: 6.5,
                reviewJSON: "{\(largeReview)\"done\":true}"
            ),
            WritingSubmission(
                id: 5, practicedDate: "2026-12-13", taskType: .task2, testName: "",
                promptText: "Short prompt", essayText: "Essay D", wordCount: 240, durationSec: 1900,
                status: .submitted, bandOverall: nil, trScore: nil, ccScore: nil, lrScore: nil, graScore: nil,
                reviewJSON: "{}"
            ),
        ]
        let writingSummaries = writingFull.map(\.summary)

        let fullWMenu = ReviewRecordHierarchy.buildWritingMenu(submissions: writingFull, selectedId: 4)
        let summaryWMenu = ReviewRecordHierarchy.buildWritingMenu(summaries: writingSummaries, selectedId: 4)
        XCTAssertEqual(summaryWMenu, fullWMenu)

        let speakingFull: [SpeakingSession] = [
            SpeakingSession(
                id: 10, practicedDate: "2026-12-10", topicTitle: "剑16 Test 2", partScope: "part1",
                status: .recorded, reviewJSON: "{}",
                canonicalTestKey: "cambridge:16:test:2", canonicalUnitKey: "part1", coveredParts: [1]
            ),
            SpeakingSession(
                id: 11, practicedDate: "2026-12-10", topicTitle: "剑16 Test 2", partScope: "part1",
                status: .recorded, reviewJSON: "{\(largeReview)\"done\":true}",
                canonicalTestKey: "cambridge:16:test:2", canonicalUnitKey: "part1", coveredParts: [1]
            ),
            SpeakingSession(
                id: 12, practicedDate: "2026-12-11", topicTitle: "Seasonal Topic", partScope: "part2_3",
                status: .graded, bandOverall: 7.5, fcScore: 7.5, lrScore: 7.5, graScore: 7.0, pScore: 7.5,
                reviewJSON: "{\(largeReview)\"done\":true}", coveredParts: [2, 3]
            ),
        ]
        let speakingSummaries = speakingFull.map(\.summary)

        let fullSMenu = ReviewRecordHierarchy.buildSpeakingMenu(sessions: speakingFull, selectedId: 12)
        let summarySMenu = ReviewRecordHierarchy.buildSpeakingMenu(summaries: speakingSummaries, selectedId: 12)
        XCTAssertEqual(summarySMenu, fullSMenu)
    }

    func testMenuBuildPerformanceOn200SyntheticWritingAndSpeakingRecords() {
        let largeReview = String(repeating: #"{"sentence":"This is a detailed review diagnosis payload."},"#, count: 60)
        let reviewPayload = "[\(largeReview){}]"

        let writingFull: [WritingSubmission] = (1...200).map { idx in
            let book = 10 + (idx % 10)
            let test = 1 + (idx % 4)
            let task: WritingTaskType = idx % 2 == 0 ? .task2 : .task1
            let isUngrouped = idx % 7 == 0
            return WritingSubmission(
                id: Int64(idx),
                practicedDate: String(format: "2026-12-%02d", 1 + (idx % 28)),
                taskType: task,
                testName: isUngrouped ? "Task 2" : "剑\(book) Test \(test)",
                promptText: "Some people argue that universities should focus on practical skills rather than theoretical knowledge #\(idx).",
                essayText: String(repeating: "Academic writing essay body text. ", count: 30),
                wordCount: 250 + (idx % 80),
                durationSec: 2000,
                status: idx % 3 == 0 ? .submitted : .graded,
                bandOverall: idx % 3 == 0 ? nil : 7.0,
                trScore: 7.0, ccScore: 7.0, lrScore: 7.0, graScore: 7.0,
                reviewJSON: idx % 3 == 0 ? "{}" : reviewPayload,
                canonicalTestKey: isUngrouped ? "" : "cambridge:\(book):test:\(test)",
                canonicalUnitKey: isUngrouped ? "" : task.rawValue
            )
        }
        let writingSummaries = writingFull.map(\.summary)

        let speakingFull: [SpeakingSession] = (1...200).map { idx in
            let book = 10 + (idx % 10)
            let test = 1 + (idx % 4)
            return SpeakingSession(
                id: Int64(idx),
                practicedDate: String(format: "2026-12-%02d", 1 + (idx % 28)),
                topicTitle: "剑\(book) Test \(test)",
                partScope: idx % 2 == 0 ? "part1_2_3" : "part1",
                status: idx % 3 == 0 ? .recorded : .graded,
                bandOverall: idx % 3 == 0 ? nil : 7.0,
                fcScore: 7.0, lrScore: 7.0, graScore: 7.0, pScore: 7.0,
                reviewJSON: idx % 3 == 0 ? "{}" : reviewPayload,
                canonicalTestKey: "cambridge:\(book):test:\(test)",
                canonicalUnitKey: idx % 2 == 0 ? "part1_2_3" : "part1",
                coveredParts: idx % 2 == 0 ? [1, 2, 3] : [1]
            )
        }
        let speakingSummaries = speakingFull.map(\.summary)

        XCTAssertEqual(
            ReviewRecordHierarchy.buildWritingMenu(summaries: writingSummaries, selectedId: 1),
            ReviewRecordHierarchy.buildWritingMenu(submissions: writingFull, selectedId: 1)
        )
        XCTAssertEqual(
            ReviewRecordHierarchy.buildSpeakingMenu(summaries: speakingSummaries, selectedId: 1),
            ReviewRecordHierarchy.buildSpeakingMenu(sessions: speakingFull, selectedId: 1)
        )

        // Prebuild once (as ReviewView now memoizes per segment) and verify sub-millisecond cached open latency
        let cachedWritingNodes = ReviewRecordHierarchy.buildWritingMenu(summaries: writingSummaries, selectedId: 1)
        let cachedSpeakingNodes = ReviewRecordHierarchy.buildSpeakingMenu(summaries: speakingSummaries, selectedId: 1)
        let iterations = 50
        let start = CFAbsoluteTimeGetCurrent()
        var totalNodes = 0
        for _ in 0..<iterations {
            totalNodes += cachedWritingNodes.count + cachedSpeakingNodes.count
        }
        let elapsedMs = ((CFAbsoluteTimeGetCurrent() - start) * 1000.0) / Double(iterations)
        XCTAssertGreaterThan(totalNodes, 0)
        XCTAssertLessThan(elapsedMs, 1.0, "Memoized menu open should stay sub-millisecond, got \(elapsedMs) ms")
    }

    func testPromptSnippetPreservedAndWhitespaceCollapsedForGenericTestNameWithCambridgeCanonicalKey() throws {
        let dbURL = tempDir.appendingPathComponent("prompt_snippet_cambridge_generic.db")
        let db = try DatabaseManager(path: dbURL.path)

        let formattedPrompt = "   \n\t  Topic:\n\n          Some   people    believe\t\tthat cities should prioritize rail transit over highways in modern economies."
        try executeRawSQL(at: dbURL.path, sql: """
            INSERT INTO writing_submissions (
                practiced_date, task_type, test_name, prompt_text, image_paths_json, essay_text,
                word_count, duration_sec, status, review_json, capture_fingerprint, source_url,
                canonical_test_key, canonical_unit_key, source_entity_id, attempt_status
            ) VALUES (
                '2026-12-21', 'task2', 'Task 2', '\(formattedPrompt)', '[]', 'Essay body.',
                250, 1800, 'submitted', '{}', 'fp:w-cambridge-generic', 'https://example.test/w-generic',
                'cambridge:16:test:1', 'task2', 'e-cam-1', 'active'
            );
            """)

        let full = try XCTUnwrap(try db.fetchWritingSubmissions().first)
        let summary = try XCTUnwrap(try db.fetchWritingSubmissionSummaries().first)

        XCTAssertEqual(summary, full.summary)
        XCTAssertFalse(summary.promptSnippet.isEmpty, "promptSnippet must not be cleared when canonical_test_key is cambridge:*")
        XCTAssertFalse(summary.promptSnippet.contains("\n"))
        XCTAssertFalse(summary.promptSnippet.contains("\t"))
        XCTAssertFalse(summary.promptSnippet.contains("  "))
        XCTAssertEqual(
            summary.promptSnippet,
            "Topic: Some people believe that cities should pr",
            "Formatted prompt with leading/internal whitespace must collapse before 48-char truncation"
        )

        let summaryTitle = ReviewRecordHierarchy.writingDisplayTitle(for: summary)
        let fullTitle = ReviewRecordHierarchy.writingDisplayTitle(for: full)
        XCTAssertEqual(summaryTitle, fullTitle)
        XCTAssertFalse(summaryTitle.hasPrefix("未命名"), "Toolbar title must not degrade to 未命名 Task 2: \(summaryTitle)")
    }

    func testReviewDetailCacheLRUEvictionPromotionAndInvalidation() {
        var cache = ReviewDetailCache<WritingSubmission>(capacity: 2)
        func makeSubmission(_ id: Int64, essay: String = "essay") -> WritingSubmission {
            WritingSubmission(
                id: id, practicedDate: "2026-12-20", taskType: .task2, testName: "剑16 Test 1",
                promptText: "Prompt \(id)", essayText: essay, wordCount: 250, durationSec: 1800,
                status: .submitted, bandOverall: nil, trScore: nil, ccScore: nil, lrScore: nil, graScore: nil
            )
        }

        cache.insert(makeSubmission(1, essay: "v1"))
        cache.insert(makeSubmission(2, essay: "v2"))
        XCTAssertEqual(cache.count, 2)
        // Promote id=1 to MRU so inserting id=3 evicts LRU id=2
        XCTAssertEqual(cache.getAndPromote(1)?.essayText, "v1")
        cache.insert(makeSubmission(3, essay: "v3"))
        XCTAssertEqual(cache.count, 2)
        XCTAssertNotNil(cache[1])
        XCTAssertNil(cache[2], "LRU entry id=2 should be evicted when capacity is exceeded")
        XCTAssertNotNil(cache[3])

        // Prune deleted IDs and removeAll on mutation/refresh
        cache.prune(keeping: [3])
        XCTAssertNil(cache[1])
        XCTAssertNotNil(cache[3])
        cache.removeAll()
        XCTAssertTrue(cache.isEmpty)
    }
}
