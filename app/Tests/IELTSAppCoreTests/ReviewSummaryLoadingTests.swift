import Foundation
import XCTest
import IELTSData
import IELTSViews

final class ReviewSummaryLoadingTests: XCTestCase {
    private var tempDir: URL!

    override func setUpWithError() throws {
        try super.setUpWithError()
        tempDir = try makeTempDirectory(prefix: "ielts-review-summary-tests")
    }

    func testWritingAndSpeakingSummaryQueriesMatchFullRecordsAndInvalidateOnWrite() throws {
        let dbURL = tempDir.appending(component: "summary_parity.db", directoryHint: .notDirectory)
        let db = try DatabaseManager(path: dbURL.path(percentEncoded: false))

        let longPrompt = "   \n\t  Some people believe that governments should invest more in public transport than in building new roads for private cars."
        let longEssay = String(repeating: "Public transportation reduces urban congestion and carbon emissions significantly. ", count: 25)
        let richReview = #"{"overall_comment":"Clear thesis and strong cohesion.","sentences":[]}"#

        IELTSTestSupport.executeRawSQL(at: dbURL.path(percentEncoded: false), sql: """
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
            ('2026-12-20', '剑16 Test 1', 'part1_2_3', 'graded', 7.0, 7, 7, 7, 7,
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

    func testNextPendingReviewRecordSkipsAllCorrectAndFinishedSets() throws {
        let dbURL = tempDir.appending(component: "next_pending_review.db", directoryHint: .notDirectory)
        let db = try DatabaseManager(path: dbURL.path(percentEncoded: false))
        IELTSTestSupport.executeRawSQL(at: dbURL.path(percentEncoded: false), sql: """
            INSERT INTO practice_logs (id, practiced_date, skill, test_name, raw_score) VALUES
            (1, '2026-12-05', 'listening', '剑16 Test 1 Part 1', 1),
            (2, '2026-12-19', 'listening', '剑16 Test 3 Part 1', 1),
            (3, '2026-12-20', 'listening', '剑17 Test 2 Part 1', 2);
            INSERT INTO question_items (log_id, q_num, part, correct_answer, user_answer, is_correct) VALUES
            (1, 1, 1, 'map', 'nap', 0), (1, 2, 1, 'boat', 'boat', 1),
            (2, 1, 1, 'map', 'nap', 0), (2, 2, 1, 'boat', 'boat', 1),
            (3, 1, 1, 'map', 'map', 1), (3, 2, 1, 'boat', 'boat', 1);
            INSERT INTO review_drills (skill, log_id, review_status) VALUES ('listening', 1, 'passed');
            """)

        // The newest set is all correct and the oldest is finished, so the one in between is next.
        XCTAssertEqual(try db.fetchPracticeLogs(skill: .listening).first?.id, 3)
        XCTAssertEqual(try db.fetchNextPendingReviewRecordId(skill: .listening), 2)
        XCTAssertNil(try db.fetchNextPendingReviewRecordId(skill: .reading))

        IELTSTestSupport.executeRawSQL(at: dbURL.path(percentEncoded: false), sql: """
            INSERT INTO review_drills (skill, log_id, review_status) VALUES ('listening', 2, 'passed');
            """)
        XCTAssertNil(try db.fetchNextPendingReviewRecordId(skill: .listening))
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
                status: .graded, bandOverall: 6.5, trScore: 7, ccScore: 6, lrScore: 7, graScore: 6,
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
                status: .graded, bandOverall: 7.5, fcScore: 8, lrScore: 8, graScore: 7, pScore: 7,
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
        let clock = ContinuousClock()
        let start = clock.now
        var totalNodes = 0
        for _ in 0..<iterations {
            totalNodes += cachedWritingNodes.count + cachedSpeakingNodes.count
        }
        let elapsed = start.duration(to: clock.now)
        let elapsedMs = ((Double(elapsed.components.seconds) + Double(elapsed.components.attoseconds) * 1e-18) * 1000.0) / Double(iterations)
        XCTAssertGreaterThan(totalNodes, 0)
        XCTAssertLessThan(elapsedMs, 1.0, "Memoized menu open should stay sub-millisecond, got \(elapsedMs) ms")
    }

    func testPromptSnippetPreservedAndWhitespaceCollapsedForGenericTestNameWithCambridgeCanonicalKey() throws {
        let dbURL = tempDir.appending(component: "prompt_snippet_cambridge_generic.db", directoryHint: .notDirectory)
        let db = try DatabaseManager(path: dbURL.path(percentEncoded: false))

        let formattedPrompt = "   \n\t  Topic:\n\n          Some   people    believe\t\tthat cities should prioritize rail transit over highways in modern economies."
        IELTSTestSupport.executeRawSQL(at: dbURL.path(percentEncoded: false), sql: """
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

        XCTAssertEqual(cache.hits, 0)
        XCTAssertEqual(cache.misses, 0)
        XCTAssertEqual(cache.evictions, 0)
        XCTAssertEqual(cache.hitRate, 0)

        // Miss increments misses; read-only subscript does not mutate counters
        XCTAssertNil(cache.getAndPromote(99))
        XCTAssertEqual(cache.misses, 1)
        XCTAssertEqual(cache.hits, 0)

        cache.insert(makeSubmission(1, essay: "v1"))
        cache.insert(makeSubmission(2, essay: "v2"))
        XCTAssertEqual(cache.count, 2)
        XCTAssertEqual(cache.evictions, 0)
        // Promote id=1 to MRU so inserting id=3 evicts LRU id=2
        XCTAssertEqual(cache.getAndPromote(1)?.essayText, "v1")
        XCTAssertEqual(cache.hits, 1)
        XCTAssertEqual(cache.misses, 1)
        XCTAssertEqual(cache.hitRate, 0.5, accuracy: 0.0001)
        cache.insert(makeSubmission(3, essay: "v3"))
        XCTAssertEqual(cache.count, 2)
        XCTAssertEqual(cache.evictions, 1)
        XCTAssertNotNil(cache[1])
        XCTAssertNil(cache[2], "LRU entry id=2 should be evicted when capacity is exceeded")
        XCTAssertNotNil(cache[3])
        XCTAssertEqual(cache.hits, 1, "Read-only subscript must not mutate hit counter")
        XCTAssertEqual(cache.misses, 1, "Read-only subscript must not mutate miss counter")

        // Prune deleted IDs and removeAll on mutation/refresh preserves cumulative counters
        cache.prune(keeping: [3])
        XCTAssertNil(cache[1])
        XCTAssertNotNil(cache[3])
        cache.removeAll()
        XCTAssertTrue(cache.isEmpty)
        XCTAssertEqual(cache.hits, 1)
        XCTAssertEqual(cache.misses, 1)
        XCTAssertEqual(cache.evictions, 1)

        cache.resetCounters()
        XCTAssertEqual(cache.hits, 0)
        XCTAssertEqual(cache.misses, 0)
        XCTAssertEqual(cache.evictions, 0)
    }

    @MainActor
    func testTelemetryCoordinatorColdAndCachedNavigationAndSLOCacheHitRates() async throws {
        let dbURL = tempDir.appending(component: "telemetry_cold_cached.db", directoryHint: .notDirectory)
        let db = try DatabaseManager(path: dbURL.path(percentEncoded: false))
        let sessionId = "review-telemetry-cold-cached"
        let recorder = ObservabilityRecorder(database: db, sessionId: sessionId)

        var nowNs: UInt64 = 1_000_000_000
        let coordinator = ReviewTelemetryCoordinator(clockNs: { nowNs })
        var writingCache = ReviewDetailCache<WritingSubmission>(capacity: 2)

        func makeSubmission(_ id: Int64) -> WritingSubmission {
            WritingSubmission(
                id: id, practicedDate: "2026-12-20", taskType: .task2, testName: "剑16 Test 1",
                promptText: "Prompt \(id)", essayText: "Essay \(id)", wordCount: 250, durationSec: 1800,
                status: .submitted, bandOverall: nil, trScore: nil, ccScore: nil, lrScore: nil, graScore: nil
            )
        }

        // Cold switch into Writing: nav_switch_ms stays open across summary + detail load
        coordinator.beginSegmentNavigation(from: .listening, to: .writing)
        XCTAssertNotNil(coordinator.pendingNavigation)

        nowNs += 15_000_000 // +15ms summary fetch
        coordinator.completeSegmentNavigationIfReady(
            for: .writing, selectedRecordId: 1, detailReady: false, recorder: recorder
        )
        XCTAssertEqual(coordinator.pendingNavigation?.awaitingRecordId, 1)

        XCTAssertNil(writingCache.getAndPromote(1))
        nowNs += 35_000_000 // +35ms detail fetch
        writingCache.insert(makeSubmission(1))
        coordinator.recordDetailLoadSuccess(
            segment: .writing,
            recordId: 1,
            durationMs: 35.0,
            cacheOutcome: .miss,
            cacheHits: writingCache.hits,
            cacheMisses: writingCache.misses,
            cacheEvictions: writingCache.evictions,
            recorder: recorder
        )
        XCTAssertNil(coordinator.pendingNavigation)

        _ = await recorder.flushNow()
        let coldPerf = try db.fetchPerfReport(sessionID: sessionId)
        let coldNav = try XCTUnwrap(
            coldPerf.by_category[ObsPerfSampleKind.fluidity.rawValue]?.first { $0.metric_name == ObsPerfMetricName.navSwitchMs }
        )
        XCTAssertEqual(coldNav.count, 1)
        XCTAssertEqual(coldNav.latest, 50.0, accuracy: 0.01)

        let coldDetail = try XCTUnwrap(
            coldPerf.by_category[ObsPerfSampleKind.database.rawValue]?.first {
                $0.metric_name == ReviewTelemetryCoordinator.detailLoadMetricName
            }
        )
        XCTAssertEqual(coldDetail.count, 1)
        XCTAssertEqual(coldDetail.latest, 35.0, accuracy: 0.01)

        let coldSLO = try db.fetchSLOReport(sinceTS: nil, sessionID: sessionId)
        XCTAssertEqual(coldSLO.cache_hit_rates["review_detail_writing_hit_rate"] ?? -1, 0.0, accuracy: 0.0001)

        // Cached switch to Writing record 1: completes immediately and updates cache hit rate
        coordinator.beginRecordNavigation(segment: .writing, fromRecordId: 2, toRecordId: 1)
        nowNs += 1_000_000 // +1ms
        XCTAssertNotNil(writingCache.getAndPromote(1))
        coordinator.recordDetailCacheHit(
            segment: .writing,
            recordId: 1,
            cacheHits: writingCache.hits,
            cacheMisses: writingCache.misses,
            cacheEvictions: writingCache.evictions,
            recorder: recorder
        )
        XCTAssertNil(coordinator.pendingNavigation)
        XCTAssertEqual(writingCache.hits, 1)
        XCTAssertEqual(writingCache.misses, 1)

        // Objective segment and empty subjective segment complete immediately
        coordinator.beginSegmentNavigation(from: .writing, to: .reading)
        nowNs += 2_000_000
        coordinator.completeSegmentNavigationIfReady(
            for: .reading, selectedRecordId: 10, detailReady: false, recorder: recorder
        )
        XCTAssertNil(coordinator.pendingNavigation)

        coordinator.beginSegmentNavigation(from: .reading, to: .speaking)
        nowNs += 3_000_000
        coordinator.completeSegmentNavigationIfReady(
            for: .speaking, selectedRecordId: nil, detailReady: false, recorder: recorder
        )
        XCTAssertNil(coordinator.pendingNavigation)

        _ = await recorder.flushNow()
        let updatedPerf = try db.fetchPerfReport(sessionID: sessionId)
        let navAgg = try XCTUnwrap(
            updatedPerf.by_category[ObsPerfSampleKind.fluidity.rawValue]?.first { $0.metric_name == ObsPerfMetricName.navSwitchMs }
        )
        XCTAssertEqual(navAgg.count, 4)

        let updatedSLO = try db.fetchSLOReport(sinceTS: nil, sessionID: sessionId)
        XCTAssertEqual(updatedSLO.cache_hit_rates["review_detail_writing_hit_rate"] ?? -1, 0.5, accuracy: 0.0001)
    }

    @MainActor
    func testTelemetryCoordinatorSupersededAndCancelledNavigation() async throws {
        let dbURL = tempDir.appending(component: "telemetry_superseded.db", directoryHint: .notDirectory)
        let db = try DatabaseManager(path: dbURL.path(percentEncoded: false))
        let sessionId = "review-telemetry-superseded"
        let recorder = ObservabilityRecorder(database: db, sessionId: sessionId)

        var nowNs: UInt64 = 5_000_000_000
        let coordinator = ReviewTelemetryCoordinator(clockNs: { nowNs })

        // Start nav to Writing record 1, then supersede with record 2 before record 1 finishes
        coordinator.beginRecordNavigation(segment: .writing, fromRecordId: 10, toRecordId: 1)
        nowNs += 10_000_000
        coordinator.beginRecordNavigation(segment: .writing, fromRecordId: 1, toRecordId: 2)
        nowNs += 20_000_000

        // Stale completion for record 1 must not finish record 2's navigation timer
        coordinator.completeRecordNavigation(segment: .writing, recordId: 1, recorder: recorder)
        XCTAssertEqual(coordinator.pendingNavigation?.awaitingRecordId, 2)

        // Completing record 2 emits only record 2's 20ms navigation sample
        coordinator.recordDetailLoadSuccess(
            segment: .writing,
            recordId: 2,
            durationMs: 20.0,
            cacheOutcome: .miss,
            cacheHits: 0,
            cacheMisses: 1,
            cacheEvictions: 0,
            recorder: recorder
        )
        XCTAssertNil(coordinator.pendingNavigation)

        // View disappear cancels pending navigation without emitting nav_switch_ms
        coordinator.beginSegmentNavigation(from: .writing, to: .speaking)
        nowNs += 50_000_000
        coordinator.cancelPendingNavigation()
        XCTAssertNil(coordinator.pendingNavigation)

        _ = await recorder.flushNow()
        let perf = try db.fetchPerfReport(sessionID: sessionId)
        let navAgg = try XCTUnwrap(
            perf.by_category[ObsPerfSampleKind.fluidity.rawValue]?.first { $0.metric_name == ObsPerfMetricName.navSwitchMs }
        )
        XCTAssertEqual(navAgg.count, 1)
        XCTAssertEqual(navAgg.latest, 20.0, accuracy: 0.01)
    }

    @MainActor
    func testTelemetryCoordinatorFailuresMissingRecordsAndRetries() async throws {
        let dbURL = tempDir.appending(component: "telemetry_errors_retries.db", directoryHint: .notDirectory)
        let db = try DatabaseManager(path: dbURL.path(percentEncoded: false))
        let sessionId = "review-telemetry-errors-retries"
        let recorder = ObservabilityRecorder(database: db, sessionId: sessionId)

        var nowNs: UInt64 = 9_000_000_000
        let coordinator = ReviewTelemetryCoordinator(clockNs: { nowNs })

        // 1. Segment load failure cancels pending nav and emits ui_error
        coordinator.beginSegmentNavigation(from: .listening, to: .speaking)
        nowNs += 8_000_000
        coordinator.recordSegmentLoadFailure(
            segment: .speaking, errorMessage: "SQLite busy", recorder: recorder
        )
        XCTAssertNil(coordinator.pendingNavigation)

        // 2. Detail database failure cancels pending nav and emits ui_error
        coordinator.beginRecordNavigation(segment: .writing, fromRecordId: 1, toRecordId: 2)
        nowNs += 12_000_000
        coordinator.recordDetailLoadFailure(
            segment: .writing,
            recordId: 2,
            durationMs: 12.0,
            cacheOutcome: .miss,
            errorMessage: "disk I/O error",
            cacheHits: 0,
            cacheMisses: 1,
            cacheEvictions: 0,
            recorder: recorder
        )
        XCTAssertNil(coordinator.pendingNavigation)

        // 3. Missing detail (nil) cancels pending nav and emits ui_error
        coordinator.beginRecordNavigation(segment: .speaking, fromRecordId: 3, toRecordId: 4)
        nowNs += 5_000_000
        coordinator.recordDetailMissing(
            segment: .speaking,
            recordId: 4,
            durationMs: 5.0,
            cacheOutcome: .miss,
            cacheHits: 0,
            cacheMisses: 1,
            cacheEvictions: 0,
            recorder: recorder
        )
        XCTAssertNil(coordinator.pendingNavigation)

        // 4. Segment and detail retries emit error_recovery with recovery: .retry
        coordinator.recordSegmentLoadRetry(segment: .speaking, recorder: recorder)
        coordinator.recordDetailLoadRetry(segment: .writing, recordId: 2, recorder: recorder)
        coordinator.recordDetailLoadRetry(segment: .speaking, recordId: 4, recorder: recorder)

        _ = await recorder.flushNow()

        let perf = try db.fetchPerfReport(sessionID: sessionId)
        let navSamples = perf.by_category[ObsPerfSampleKind.fluidity.rawValue]?.filter {
            $0.metric_name == ObsPerfMetricName.navSwitchMs
        } ?? []
        XCTAssertTrue(navSamples.isEmpty, "Failed and missing loads must not emit nav_switch_ms")

        let uiErrors = try db.fetchObservabilityEvents(
            sessionID: sessionId, eventType: ObsUIEventType.uiError.rawValue
        )
        XCTAssertEqual(uiErrors.count, 3)
        let errorCodes = Set(uiErrors.compactMap(\.entity_id))
        XCTAssertEqual(errorCodes, ["segment_load_failed", "detail_load_failed", "detail_record_missing"])
        for event in uiErrors {
            XCTAssertTrue(event.meta_json?.contains("\"category\":\"database\"") == true)
        }

        let recoveries = try db.fetchObservabilityEvents(
            sessionID: sessionId, eventType: ObsUIEventType.errorRecovery.rawValue
        )
        XCTAssertEqual(recoveries.count, 3)
        for event in recoveries {
            XCTAssertTrue(event.meta_json?.contains("\"recovery\":\"retry\"") == true)
        }

        let slo = try db.fetchSLOReport(sinceTS: nil, sessionID: sessionId)
        XCTAssertGreaterThan(slo.error_rate, 0)
    }

    @MainActor
    func testTelemetryCoordinatorDeferredTokenCompletionAndStaleTokenSuppression() async throws {
        let dbURL = tempDir.appending(component: "telemetry_deferred_token.db", directoryHint: .notDirectory)
        let db = try DatabaseManager(path: dbURL.path(percentEncoded: false))
        let sessionId = "review-telemetry-deferred-token"
        let recorder = ObservabilityRecorder(database: db, sessionId: sessionId)

        var nowNs: UInt64 = 2_000_000_000
        let coordinator = ReviewTelemetryCoordinator(clockNs: { nowNs })

        XCTAssertNil(coordinator.pendingNavigationToken)

        // 1. Synchronous objective record switch defers completion until token fires on next runloop tick
        coordinator.beginRecordNavigation(segment: .listening, fromRecordId: 10, toRecordId: 11)
        let firstToken = try XCTUnwrap(coordinator.pendingNavigationToken)
        nowNs += 4_000_000

        // Superseded before deferred callback fires -> old token becomes stale
        coordinator.beginRecordNavigation(segment: .listening, fromRecordId: 11, toRecordId: 12)
        let secondToken = try XCTUnwrap(coordinator.pendingNavigationToken)
        XCTAssertNotEqual(firstToken, secondToken)

        nowNs += 6_000_000
        coordinator.completePendingNavigation(token: firstToken, recorder: recorder)
        XCTAssertEqual(coordinator.pendingNavigationToken, secondToken, "Stale token must not complete newer navigation")

        coordinator.completePendingNavigation(token: secondToken, recorder: recorder)
        XCTAssertNil(coordinator.pendingNavigation)
        XCTAssertNil(coordinator.pendingNavigationToken)

        // 2. Cached subjective hit with completeNavigation: false keeps pending nav open for deferred render commit
        coordinator.beginRecordNavigation(segment: .writing, fromRecordId: 1, toRecordId: 2)
        let cachedToken = try XCTUnwrap(coordinator.pendingNavigationToken)
        coordinator.recordDetailCacheHit(
            segment: .writing,
            recordId: 2,
            cacheHits: 1,
            cacheMisses: 0,
            cacheEvictions: 0,
            recorder: recorder,
            completeNavigation: false
        )
        XCTAssertEqual(coordinator.pendingNavigationToken, cachedToken)
        nowNs += 7_000_000
        coordinator.completePendingNavigation(token: cachedToken, recorder: recorder)
        XCTAssertNil(coordinator.pendingNavigation)

        // 3. Cancellation invalidates deferred token
        coordinator.beginSegmentNavigation(from: .writing, to: .reading)
        let cancelledToken = try XCTUnwrap(coordinator.pendingNavigationToken)
        coordinator.cancelPendingNavigation()
        nowNs += 9_000_000
        coordinator.completePendingNavigation(token: cancelledToken, recorder: recorder)

        _ = await recorder.flushNow()
        let perf = try db.fetchPerfReport(sessionID: sessionId)
        let navAgg = try XCTUnwrap(
            perf.by_category[ObsPerfSampleKind.fluidity.rawValue]?.first { $0.metric_name == ObsPerfMetricName.navSwitchMs }
        )
        XCTAssertEqual(navAgg.count, 2, "Only the active deferred objective and cached subjective switches should emit nav_switch_ms")
        XCTAssertEqual(navAgg.latest, 7.0, accuracy: 0.01)
    }

    func testInspectReviewDrillsLazyProjectionParityAndEdgeCases() throws {
        let dbURL = tempDir.appending(component: "inspect_drills_lazy.db", directoryHint: .notDirectory)
        let db = try DatabaseManager(path: dbURL.path(percentEncoded: false))

        let essay = "Public transportation funding is rising very fast in modern cities today. Many citizens rely on buses."
        let richReview = #"{"overall_comment":"Detailed feedback."}"#
        let richAnalysis = #"{"fluency":"Good pacing."}"#

        IELTSTestSupport.executeRawSQL(at: dbURL.path(percentEncoded: false), sql: """
            INSERT INTO writing_submissions (
                id, practiced_date, task_type, test_name, prompt_text, image_paths_json, essay_text,
                word_count, duration_sec, status, review_json, attempt_status
            ) VALUES
            (1, '2026-12-20', 'task2', 'Writing Whitespace Empty', 'Prompt 1', '[]', '\(essay)',
             18, 1200, 'submitted', ' \n\t {} \r ', 'active'),
            (2, '2026-12-19', 'task2', 'Writing Review Only', 'Prompt 2', '[]', '\(essay)',
             18, 1200, 'submitted', '\(richReview)', 'active'),
            (3, '2026-12-18', 'task2', 'Writing With Drill', 'Prompt 3', '[]', '\(essay)',
             18, 1200, 'graded', '\(richReview)', 'active'),
            (4, '2026-12-17', 'task1', 'Writing Archived', 'Prompt 4', '[]', 'Archived essay text.',
             3, 600, 'graded', '\(richReview)', 'archived');

            INSERT INTO speaking_sessions (
                id, practiced_date, topic_title, part_scope, status, review_json, attempt_status
            ) VALUES
            (10, '2026-12-20', 'Speaking Whitespace Empty', 'part1', 'recorded', ' \n\t {} \r ', 'active'),
            (11, '2026-12-19', 'Speaking Analyzed Turn Only', 'part1', 'recorded', '{}', 'active'),
            (12, '2026-12-18', 'Speaking With Drills', 'part1_2', 'graded', '\(richReview)', 'active'),
            (13, '2026-12-17', 'Speaking Archived', 'part1', 'graded', '\(richReview)', 'archived');

            INSERT INTO speaking_turns (
                id, session_id, part, turn_order, examiner_question, user_transcript, analysis_json, model_answer_text
            ) VALUES
            (100, 10, 1, 1, 'Where are you from?', 'I come from Nanjing.', '   {}   ', ''),
            (101, 11, 1, 1, 'Do you like reading?', 'Yes I enjoy novels.', '\(richAnalysis)', 'I am an avid reader.'),
            (102, 12, 1, 1, 'Do you prefer studying alone?', 'I very like study alone.', '\(richAnalysis)', 'I generally prefer studying on my own.'),
            (103, 12, 2, 1, 'Describe a quiet place.', 'I go to the library.', '\(richAnalysis)', 'A peaceful spot I regularly visit is the library.'),
            (104, 13, 1, 1, 'Archived question?', 'Archived answer.', '\(richAnalysis)', 'Archived model.');
            """)

        // 1. Empty-drill database: must succeed with no SQLite empty IN () error
        let emptyAll = try db.inspectReviewDrills(submittedOnly: false)
        XCTAssertEqual(emptyAll.scannedRecordCount, 6)
        XCTAssertEqual(emptyAll.totalRecordsWithDrills, 0)
        let emptyByKey = Dictionary(uniqueKeysWithValues: emptyAll.items.map { ($0.id, $0) })
        XCTAssertEqual(emptyByKey["writing_submission:1"]?.isGraded, false)
        XCTAssertEqual(emptyByKey["writing_submission:1"]?.isMissingDrills, false)
        XCTAssertEqual(emptyByKey["writing_submission:2"]?.isGraded, true)
        XCTAssertEqual(emptyByKey["writing_submission:2"]?.isMissingDrills, true)
        XCTAssertEqual(emptyByKey["speaking_session:10"]?.isGraded, false)
        XCTAssertEqual(emptyByKey["speaking_session:10"]?.isMissingDrills, false)
        XCTAssertEqual(emptyByKey["speaking_session:11"]?.isGraded, true)
        XCTAssertEqual(emptyByKey["speaking_session:11"]?.isMissingDrills, true)

        let emptySubmitted = try db.inspectReviewDrills(submittedOnly: true)
        XCTAssertEqual(emptySubmitted.scannedRecordCount, 6)
        XCTAssertTrue(emptySubmitted.items.isEmpty)

        // 2. Add writing drill (aligned to lazy-loaded essay_text) and speaking drills (pending + submitted)
        let writingPayload = #"{"schema_version":1,"template":"Over the past decade, solar adoption across rural provinces has {{1}}.","blanks":[{"index":1,"answer":"expanded rapidly","accepted_answers":["expanded rapidly","grown markedly"],"cue":"表迅速增长的动词短语"}],"stimulus":{"kind":"transfer_prompt","instruction":"在新能源迁移语境中用学术表达替换口语化增长描述","source_mistake_ref":"原作文误用 is rising very fast，需改为学术动词搭配"}}"#
        let spokenPayload1 = #"{"schema_version":1,"semantic_points_zh":["说明偏好独自专注学习"]}"#
        let spokenPayload2 = #"{"schema_version":1,"semantic_points_zh":["描述大学图书馆顶楼安静氛围"]}"#

        IELTSTestSupport.executeRawSQL(at: dbURL.path(percentEncoded: false), sql: """
            INSERT INTO review_drills (
                id, skill, writing_submission_id, sort_order, payload_json, explanation, review_status
            ) VALUES
            (201, 'writing', 3, 0, '\(writingPayload)', 'Replace colloquial phrasing.', 'pending');

            INSERT INTO review_drills (
                id, skill, speaking_session_id, speaking_turn_id, sort_order, payload_json, explanation,
                review_status, user_audio_local_path, user_audio_duration_sec
            ) VALUES
            (301, 'speaking', 12, 102, 0, '\(spokenPayload1)', 'Part 1 retell.', 'pending', '', NULL),
            (302, 'speaking', 12, 103, 1, '\(spokenPayload2)', 'Part 2 retell.', 'pending', '', NULL);
            """)

        // submittedOnly: true when speaking drills exist but NONE are submitted (must skip empty turnMeta IN)
        let noSubmittedYet = try db.inspectReviewDrills(skill: .speaking, submittedOnly: true)
        XCTAssertEqual(noSubmittedYet.scannedRecordCount, 3)
        XCTAssertEqual(noSubmittedYet.totalRecordsWithDrills, 1)
        XCTAssertEqual(noSubmittedYet.totalSubmittedDrillCount, 0)
        XCTAssertTrue(noSubmittedYet.items.isEmpty)

        // Mark drill 301 as submitted and verify submittedOnly: false vs submittedOnly: true
        IELTSTestSupport.executeRawSQL(at: dbURL.path(percentEncoded: false), sql: """
            UPDATE review_drills
            SET review_status = 'submitted',
                user_audio_local_path = 'attachments/audio/submitted_301.m4a',
                user_audio_duration_sec = 9.5
            WHERE id = 301;
            """)

        let fullReport = try db.inspectReviewDrills(submittedOnly: false)
        XCTAssertEqual(fullReport.scannedRecordCount, 6)
        XCTAssertEqual(fullReport.totalRecordsWithDrills, 2)
        XCTAssertEqual(fullReport.totalDrillCount, 3)
        XCTAssertEqual(fullReport.totalSubmittedDrillCount, 1)
        XCTAssertEqual(fullReport.alignmentErrorCount, 0, "Lazy-loaded essay_text and turn IDs should validate cleanly: \(fullReport.alignmentErrors)")
        let fullByKey = Dictionary(uniqueKeysWithValues: fullReport.items.map { ($0.id, $0) })
        XCTAssertEqual(fullByKey["writing_submission:3"]?.drills.count, 0)
        XCTAssertEqual(fullByKey["speaking_session:12"]?.drills.count, 0)
        XCTAssertEqual(fullByKey["speaking_session:12"]?.totalCount, 2)
        XCTAssertEqual(fullByKey["speaking_session:12"]?.submittedCount, 1)

        let submittedReport = try db.inspectReviewDrills(skill: .speaking, submittedOnly: true)
        XCTAssertEqual(submittedReport.scannedRecordCount, 3)
        XCTAssertEqual(submittedReport.totalSubmittedDrillCount, 1)
        XCTAssertEqual(submittedReport.items.count, 1)
        let speakingItem = try XCTUnwrap(submittedReport.items.first)
        XCTAssertEqual(speakingItem.recordId, 12)
        XCTAssertEqual(speakingItem.drills.count, 1)
        let enriched = try XCTUnwrap(speakingItem.drills.first)
        XCTAssertEqual(enriched.id, 301)
        let ctx = try XCTUnwrap(enriched.speakingTurnContext)
        XCTAssertEqual(ctx.speakingTurnPart, 1)
        XCTAssertEqual(ctx.examinerQuestion, "Do you prefer studying alone?")
        XCTAssertEqual(ctx.modelAnswerText, "I generally prefer studying on my own.")
        XCTAssertEqual(ctx.originalUserTranscript, "I very like study alone.")
    }
}
