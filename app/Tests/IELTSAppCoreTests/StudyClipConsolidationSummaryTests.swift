import Foundation
import SQLite3
import XCTest
import IELTSData

final class StudyClipConsolidationSummaryTests: XCTestCase {
    private var tempDir: URL!

    override func setUpWithError() throws {
        try super.setUpWithError()
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("ielts-clip-consolidation-summary-tests-\(UUID().uuidString)", isDirectory: true)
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

    private func makeLocalDate(year: Int, month: Int, day: Int, hour: Int = 12, calendar: Calendar = .current) -> Date {
        let comps = DateComponents(calendar: calendar, timeZone: calendar.timeZone, year: year, month: month, day: day, hour: hour)
        return calendar.date(from: comps) ?? Date()
    }

    private func assertSummaryParity(
        db: DatabaseManager,
        filter: ClipNavigationFilter,
        now: Date,
        calendar: Calendar,
        label: String,
        file: StaticString = #filePath,
        line: UInt = #line
    ) throws {
        let clips = try db.fetchClipsForConsolidation(filter: filter)
        let queue = StudyClipConsolidationEngine.buildSprintQueue(
            clips: clips, maxCount: max(1, clips.count), now: now, includeEarlyCooldown: false, calendar: calendar
        )
        let fromClips = StudyClipConsolidationEngine.computeConsolidationSummary(from: clips, now: now, calendar: calendar)
        let projections = clips.map {
            StudyClipLoopProjection(
                isMastered: $0.isMastered, recallStreak: $0.recallStreak,
                lastRecalledAt: $0.lastRecalledAt, masteredAt: $0.masteredAt, updatedAt: $0.updatedAt
            )
        }
        let fromProjections = StudyClipConsolidationEngine.computeConsolidationSummary(from: projections, now: now, calendar: calendar)
        let fromDB = try db.fetchConsolidationSummary(filter: filter, now: now, calendar: calendar)

        let expectedReadyDue = queue.readyUnmasteredCount + queue.eligibleSpotCheckCount
        let expected = StudyClipConsolidationSummary(
            totalCount: clips.count,
            readyDueCount: expectedReadyDue,
            coolingDownCount: queue.coolingDownCount,
            earliestNextReadyDays: queue.earliestNextReadyDays
        )

        XCTAssertEqual(fromClips, expected, "\(label): computeConsolidationSummary([StudyClip]) mismatch", file: file, line: line)
        XCTAssertEqual(fromProjections, expected, "\(label): computeConsolidationSummary([StudyClipLoopProjection]) mismatch", file: file, line: line)
        XCTAssertEqual(fromDB, expected, "\(label): fetchConsolidationSummary mismatch", file: file, line: line)
        XCTAssertEqual(
            fromDB.hasConsolidatable,
            expectedReadyDue > 0 || queue.coolingDownCount > 0,
            "\(label): hasConsolidatable mismatch",
            file: file,
            line: line
        )
    }

    func testConsolidationSummaryParityAcrossStatesAndFilters() throws {
        let dbURL = tempDir.appendingPathComponent("parity.db")
        let db = try DatabaseManager(path: dbURL.path)

        let cal = Calendar.current
        let now = makeLocalDate(year: 2026, month: 4, day: 20, hour: 12, calendar: cal)

        let rows: [(String, String, Int, String?, Int, String?, String)] = [
            // (skill, source_test, is_mastered, mastered_at, recall_streak, last_recalled_at, updated_at)
            // Unmastered streak 0 -> ready
            ("reading", "剑18 Test 1 Passage 1", 0, nil, 0, nil, "2026-04-20 08:00:00"),
            // Unmastered streak 1: 0d ago -> cooling (rem 2), 1d ago -> cooling (rem 1), 2d ago -> ready
            ("reading", "剑18 Test 1 Passage 1", 0, nil, 1, "2026-04-20 09:00:00", "2026-04-20 09:00:00"),
            ("reading", "剑18 Test 1 Passage 1", 0, nil, 1, "2026-04-19 10:00:00", "2026-04-19 10:00:00"),
            ("reading", "剑18 Test 1 Passage 1", 0, nil, 1, "2026-04-18 10:00:00", "2026-04-18 10:00:00"),
            // Unmastered streak 1 with NULL last_recalled_at falling back to updated_at
            ("reading", "", 0, nil, 1, nil, "2026-04-19 11:00:00"),
            ("reading", "", 0, nil, 1, nil, "2026-04-17 11:00:00"),
            // Unmastered streak 1 with empty last_recalled_at (unparseable -> ready)
            ("reading", "", 0, nil, 1, "", "2026-04-20 11:00:00"),
            // Unmastered streak 2: 0d -> cooling (rem 7), 4d -> cooling (rem 3), 7d -> ready, NULL -> updated_at 2d (rem 5)
            ("listening", "剑18 Test 2 Part 1", 0, nil, 2, "2026-04-20 08:00:00", "2026-04-20 08:00:00"),
            ("listening", "剑18 Test 2 Part 1", 0, nil, 2, "2026-04-16 08:00:00", "2026-04-16 08:00:00"),
            ("listening", "剑18 Test 2 Part 1", 0, nil, 2, "2026-04-13 08:00:00", "2026-04-13 08:00:00"),
            ("listening", "", 0, nil, 2, nil, "2026-04-18 08:00:00"),
            // Mastered: 5d (not due), 20d (boundary not due), 21d (boundary due)
            ("writing", "剑18 Test 1 Task 2", 1, "2026-04-15 09:00:00", 3, "2026-04-15 09:00:00", "2026-04-15 09:00:00"),
            ("writing", "剑18 Test 1 Task 2", 1, "2026-03-31 09:00:00", 3, "2026-03-31 09:00:00", "2026-03-31 09:00:00"),
            ("writing", "剑18 Test 1 Task 2", 1, "2026-03-30 09:00:00", 3, "2026-03-30 09:00:00", "2026-03-30 09:00:00"),
            // Mastered fallback chain: mastered_at when last_recalled_at is NULL, updated_at when both are NULL
            ("speaking", "Part 2 Topic", 1, "2026-03-20 09:00:00", 3, nil, "2026-04-19 09:00:00"),
            ("speaking", "Part 2 Topic", 1, nil, 3, nil, "2026-03-25 09:00:00"),
            // Mastered with ISO-8601 UTC and fractional timestamps
            ("speaking", "Part 2 Topic", 1, "2026-03-01T12:00:00.123Z", 3, "2026-03-01T12:00:00.123Z", "2026-04-19 09:00:00"),
            ("speaking", "Part 2 Topic", 1, "2026-04-18T12:00:00Z", 3, "2026-04-18T12:00:00Z", "2026-04-18 12:00:00"),
            // Scope with only non-due mastered clips (hasConsolidatable == false, totalCount == 1)
            ("writing", "Mastered Only Scope", 1, "2026-04-19 09:00:00", 3, "2026-04-19 09:00:00", "2026-04-19 09:00:00"),
            // Scope with only cooling-down clips (readyDue == 0, coolingDown == 1, hasConsolidatable == true)
            ("speaking", "Cooling Only Scope", 0, nil, 2, "2026-04-17 09:00:00", "2026-04-17 09:00:00"),
        ]

        var sqlParts: [String] = ["BEGIN IMMEDIATE;"]
        for (idx, row) in rows.enumerated() {
            let masteredAtSQL = row.3.map { "'\($0)'" } ?? "NULL"
            let lastRecalledSQL = row.5.map { "'\($0)'" } ?? "NULL"
            sqlParts.append("""
            INSERT INTO study_clips (
                selected_text, context_sentence, highlight_start, highlight_end, note, meaning,
                priority, skill, source_test, source_url, is_mastered, mastered_at,
                recall_streak, last_recalled_at, created_at, updated_at
            ) VALUES (
                'term_\(idx)', 'Context sentence for term_\(idx) in IELTS.', 21, 27, '', '',
                1, '\(row.0)', '\(row.1)', '', \(row.2), \(masteredAtSQL),
                \(row.4), \(lastRecalledSQL), '2026-03-01 08:00:00', '\(row.6)'
            );
            """)
        }
        sqlParts.append("COMMIT;")
        try executeRawSQL(at: dbURL.path, sql: sqlParts.joined(separator: "\n"))

        let filters: [(String, ClipNavigationFilter)] = [
            ("all", .all),
            ("skill.reading", .skill(.reading)),
            ("skill.listening", .skill(.listening)),
            ("skill.writing", .skill(.writing)),
            ("skill.speaking", .skill(.speaking)),
            ("source.reading", .source(skill: .reading, sourceTest: "剑18 Test 1 Passage 1")),
            ("source.reading.trimmed", .source(skill: .reading, sourceTest: "  剑18 Test 1 Passage 1  ")),
            ("source.reading.empty", .source(skill: .reading, sourceTest: "")),
            ("source.listening", .source(skill: .listening, sourceTest: "剑18 Test 2 Part 1")),
            ("source.writing", .source(skill: .writing, sourceTest: "剑18 Test 1 Task 2")),
            ("source.writing.masteredOnly", .source(skill: .writing, sourceTest: "Mastered Only Scope")),
            ("source.speaking.coolingOnly", .source(skill: .speaking, sourceTest: "Cooling Only Scope")),
            ("source.emptyScope", .source(skill: .writing, sourceTest: "Nonexistent Source")),
            ("unclassified.reading", .unclassified(skill: .reading)),
            ("unclassified.listening", .unclassified(skill: .listening)),
            ("unclassified.writing", .unclassified(skill: .writing)),
        ]

        for (label, filter) in filters {
            try assertSummaryParity(db: db, filter: filter, now: now, calendar: cal, label: label)
        }

        // Verify explicit edge-case expectations
        let masteredOnly = try db.fetchConsolidationSummary(
            filter: .source(skill: .writing, sourceTest: "Mastered Only Scope"), now: now, calendar: cal
        )
        XCTAssertEqual(masteredOnly, StudyClipConsolidationSummary(totalCount: 1, readyDueCount: 0, coolingDownCount: 0, earliestNextReadyDays: nil))
        XCTAssertFalse(masteredOnly.hasConsolidatable)

        let coolingOnly = try db.fetchConsolidationSummary(
            filter: .source(skill: .speaking, sourceTest: "Cooling Only Scope"), now: now, calendar: cal
        )
        XCTAssertEqual(coolingOnly, StudyClipConsolidationSummary(totalCount: 1, readyDueCount: 0, coolingDownCount: 1, earliestNextReadyDays: 4))
        XCTAssertTrue(coolingOnly.hasConsolidatable)

        let emptyScope = try db.fetchConsolidationSummary(
            filter: .source(skill: .writing, sourceTest: "Nonexistent Source"), now: now, calendar: cal
        )
        XCTAssertEqual(emptyScope, .empty)
        XCTAssertFalse(emptyScope.hasConsolidatable)
    }

    func testConsolidationSummaryNonGregorianCalendarAndDayBoundary() throws {
        let dbURL = tempDir.appendingPathComponent("calendar_fallback.db")
        let db = try DatabaseManager(path: dbURL.path)

        try executeRawSQL(at: dbURL.path, sql: """
        BEGIN IMMEDIATE;
        INSERT INTO study_clips (
            selected_text, context_sentence, highlight_start, highlight_end, skill, source_test,
            is_mastered, mastered_at, recall_streak, last_recalled_at, created_at, updated_at
        ) VALUES
            ('streak1_cooling', 'Sentence A', 0, 8, 'reading', 'Test 1', 0, NULL, 1, '2026-04-19 10:00:00', '2026-04-01 08:00:00', '2026-04-19 10:00:00'),
            ('streak2_cooling', 'Sentence B', 0, 8, 'reading', 'Test 1', 0, NULL, 2, '2026-04-14 10:00:00', '2026-04-01 08:00:00', '2026-04-14 10:00:00'),
            ('mastered_20d', 'Sentence C', 0, 8, 'reading', 'Test 1', 1, '2026-03-31 10:00:00', 3, '2026-03-31 10:00:00', '2026-03-01 08:00:00', '2026-03-31 10:00:00'),
            ('iso_mastered', 'Sentence D', 0, 8, 'reading', 'Test 1', 1, '2026-03-20T12:00:00Z', 3, '2026-03-20T12:00:00Z', '2026-03-01 08:00:00', '2026-03-20 12:00:00');
        COMMIT;
        """)

        let localCal = Calendar.current
        let day1 = makeLocalDate(year: 2026, month: 4, day: 20, hour: 12, calendar: localCal)
        let day2 = makeLocalDate(year: 2026, month: 4, day: 21, hour: 12, calendar: localCal)

        // Day boundary check without any DB writes: on day1, streak1_cooling (rem=1), streak2_cooling (rem=1), mastered_20d (20d < 21d)
        let summaryDay1 = try db.fetchConsolidationSummary(filter: .all, now: day1, calendar: localCal)
        XCTAssertEqual(summaryDay1.totalCount, 4)
        XCTAssertEqual(summaryDay1.readyDueCount, 1) // iso_mastered only
        XCTAssertEqual(summaryDay1.coolingDownCount, 2)
        XCTAssertEqual(summaryDay1.earliestNextReadyDays, 1)

        // On day2, all 3 remaining clips cross their thresholds and become ready
        let summaryDay2 = try db.fetchConsolidationSummary(filter: .all, now: day2, calendar: localCal)
        XCTAssertEqual(summaryDay2.totalCount, 4)
        XCTAssertEqual(summaryDay2.readyDueCount, 4)
        XCTAssertEqual(summaryDay2.coolingDownCount, 0)
        XCTAssertNil(summaryDay2.earliestNextReadyDays)

        // Non-Gregorian calendars and non-local timezones must fall back to StudyClipLoopProjection + DayClock
        var japaneseCal = Calendar(identifier: .japanese)
        japaneseCal.timeZone = TimeZone(secondsFromGMT: 9 * 3600) ?? .current
        try assertSummaryParity(db: db, filter: .all, now: day1, calendar: japaneseCal, label: "japanese-cal")

        var buddhistCal = Calendar(identifier: .buddhist)
        buddhistCal.timeZone = TimeZone(secondsFromGMT: 0) ?? .current
        try assertSummaryParity(db: db, filter: .all, now: day1, calendar: buddhistCal, label: "buddhist-cal")

        var utcGregorian = Calendar(identifier: .gregorian)
        utcGregorian.timeZone = TimeZone(secondsFromGMT: -7 * 3600) ?? .current
        try assertSummaryParity(db: db, filter: .all, now: day1, calendar: utcGregorian, label: "non-local-tz-gregorian")
    }

    func testConsolidationSummary5000ClipBenchmarkComparison() throws {
        let dbURL = tempDir.appendingPathComponent("benchmark_5000.db")
        let db = try DatabaseManager(path: dbURL.path)

        let totalSeeded = 5_000
        let skills = ["reading", "listening", "writing", "speaking"]
        let sources = ["剑18 Test 1 Passage 1", "剑18 Test 2 Part 1", "剑19 Test 1 Task 2", ""]
        let now = makeLocalDate(year: 2026, month: 4, day: 20, hour: 12, calendar: .current)

        var sqlLines: [String] = ["BEGIN IMMEDIATE;"]
        sqlLines.reserveCapacity(totalSeeded + 2)
        for i in 0..<totalSeeded {
            let skill = skills[i % skills.count]
            let source = sources[i % sources.count]
            let bucket = i % 5
            let isMastered: Int
            let masteredAtSQL: String
            let streak: Int
            let lastRecalledSQL: String
            let updatedAt: String
            switch bucket {
            case 0: // unmastered ready (streak 0)
                (isMastered, masteredAtSQL, streak, lastRecalledSQL, updatedAt) = (0, "NULL", 0, "NULL", "2026-04-20 09:00:00")
            case 1: // unmastered streak 1 cooling (1d ago, rem 1)
                (isMastered, masteredAtSQL, streak, lastRecalledSQL, updatedAt) = (0, "NULL", 1, "'2026-04-19 09:00:00'", "2026-04-19 09:00:00")
            case 2: // unmastered streak 2 cooling (3d ago, rem 4)
                (isMastered, masteredAtSQL, streak, lastRecalledSQL, updatedAt) = (0, "NULL", 2, "'2026-04-17 09:00:00'", "2026-04-17 09:00:00")
            case 3: // mastered recent (5d ago, not spot-check due)
                (isMastered, masteredAtSQL, streak, lastRecalledSQL, updatedAt) = (1, "'2026-04-15 09:00:00'", 3, "'2026-04-15 09:00:00'", "2026-04-15 09:00:00")
            default: // mastered spot-check due (25d ago)
                (isMastered, masteredAtSQL, streak, lastRecalledSQL, updatedAt) = (1, "'2026-03-26 09:00:00'", 3, "'2026-03-26 09:00:00'", "2026-03-26 09:00:00")
            }
            sqlLines.append("""
            INSERT INTO study_clips (
                selected_text, context_sentence, highlight_start, highlight_end, note, meaning,
                priority, skill, source_test, source_url, is_mastered, mastered_at,
                recall_streak, last_recalled_at, created_at, updated_at
            ) VALUES (
                'clip_word_\(i)', 'This is a benchmark context sentence containing clip_word_\(i) for IELTS consolidation.', 48, 60,
                'Sample note \(i)', 'Sample meaning \(i)', \(i % 4), '\(skill)', '\(source)', 'https://example.com/\(i)',
                \(isMastered), \(masteredAtSQL), \(streak), \(lastRecalledSQL), '2026-03-01 08:00:00', '\(updatedAt)'
            );
            """)
        }
        sqlLines.append("COMMIT;")
        try executeRawSQL(at: dbURL.path, sql: sqlLines.joined(separator: "\n"))

        struct PathMetrics {
            let elapsedMs: Double
            let sqlQueries: Int64
            let hydratedRows: Int
        }

        func measurePath<T>(_ body: () throws -> (result: T, hydratedRows: Int)) throws -> (result: T, metrics: PathMetrics) {
            let queriesBefore = ObsQueryRuntimeTracker.shared.snapshot().total_queries
            let startNs = RuntimePerfSampler.monotonicUptimeNanoseconds()
            let (result, hydrated) = try body()
            let endNs = RuntimePerfSampler.monotonicUptimeNanoseconds()
            let queriesAfter = ObsQueryRuntimeTracker.shared.snapshot().total_queries
            let elapsedMs = Double(endNs >= startNs ? (endNs - startNs) : 0) / 1_000_000.0
            return (result, PathMetrics(elapsedMs: elapsedMs, sqlQueries: queriesAfter - queriesBefore, hydratedRows: hydrated))
        }

        // 1. Reload path (uncached full scope)
        let reloadBefore = try measurePath { () -> (StudyClipConsolidationSummary, Int) in
            let clips = try db.fetchClipsForConsolidation(filter: .all)
            let queue = StudyClipConsolidationEngine.buildSprintQueue(
                clips: clips, maxCount: max(1, clips.count), now: now, includeEarlyCooldown: false
            )
            let summary = StudyClipConsolidationSummary(
                totalCount: clips.count,
                readyDueCount: queue.readyUnmasteredCount + queue.eligibleSpotCheckCount,
                coolingDownCount: queue.coolingDownCount,
                earliestNextReadyDays: queue.earliestNextReadyDays
            )
            return (summary, clips.count)
        }
        let reloadAfter = try measurePath { () -> (StudyClipConsolidationSummary, Int) in
            let summary = try db.fetchConsolidationSummary(filter: .all, now: now)
            return (summary, 0)
        }
        XCTAssertEqual(reloadAfter.result, reloadBefore.result)
        XCTAssertEqual(reloadBefore.metrics.hydratedRows, totalSeeded)
        XCTAssertEqual(reloadAfter.metrics.hydratedRows, 0)
        XCTAssertGreaterThanOrEqual(reloadAfter.metrics.sqlQueries, 1)

        // 2. Empty-scope library count path (after cache invalidation via a no-op write or fresh DB)
        let freshDB = try DatabaseManager(path: dbURL.path)
        let emptyCountBefore = try measurePath { () -> (Int, Int) in
            let clips = try freshDB.fetchClipsForConsolidation(filter: .all)
            return (clips.count, clips.count)
        }
        let freshDB2 = try DatabaseManager(path: dbURL.path)
        let emptyCountAfter = try measurePath { () -> (Int, Int) in
            let count = try freshDB2.countClipsForConsolidation(filter: .all)
            return (count, 0)
        }
        XCTAssertEqual(emptyCountAfter.result, emptyCountBefore.result)
        XCTAssertEqual(emptyCountAfter.result, totalSeeded)
        XCTAssertEqual(emptyCountBefore.metrics.hydratedRows, totalSeeded)
        XCTAssertEqual(emptyCountAfter.metrics.hydratedRows, 0)

        // 3. Mastery toggle path (write invalidates .studyClips cache before summary refresh)
        let masteryBefore = try measurePath { () -> (StudyClipConsolidationSummary, Int) in
            _ = try db.toggleStudyClipMastered(id: 1, isMastered: true)
            let clips = try db.fetchClipsForConsolidation(filter: .all)
            let queue = StudyClipConsolidationEngine.buildSprintQueue(
                clips: clips, maxCount: max(1, clips.count), now: now, includeEarlyCooldown: false
            )
            let summary = StudyClipConsolidationSummary(
                totalCount: clips.count,
                readyDueCount: queue.readyUnmasteredCount + queue.eligibleSpotCheckCount,
                coolingDownCount: queue.coolingDownCount,
                earliestNextReadyDays: queue.earliestNextReadyDays
            )
            return (summary, clips.count)
        }
        let masteryAfter = try measurePath { () -> (StudyClipConsolidationSummary, Int) in
            _ = try db.toggleStudyClipMastered(id: 1, isMastered: true)
            let summary = try db.fetchConsolidationSummary(filter: .all, now: now)
            return (summary, 0)
        }
        XCTAssertEqual(masteryAfter.result, masteryBefore.result)
        XCTAssertEqual(masteryBefore.metrics.hydratedRows, totalSeeded)
        XCTAssertEqual(masteryAfter.metrics.hydratedRows, 0)
        XCTAssertLessThanOrEqual(masteryAfter.metrics.sqlQueries, masteryBefore.metrics.sqlQueries)

        // 4. Delete path (write invalidates .studyClips cache before summary refresh)
        let deleteBefore = try measurePath { () -> (StudyClipConsolidationSummary, Int) in
            _ = try db.deleteStudyClip(id: 2)
            let clips = try db.fetchClipsForConsolidation(filter: .all)
            let queue = StudyClipConsolidationEngine.buildSprintQueue(
                clips: clips, maxCount: max(1, clips.count), now: now, includeEarlyCooldown: false
            )
            let summary = StudyClipConsolidationSummary(
                totalCount: clips.count,
                readyDueCount: queue.readyUnmasteredCount + queue.eligibleSpotCheckCount,
                coolingDownCount: queue.coolingDownCount,
                earliestNextReadyDays: queue.earliestNextReadyDays
            )
            return (summary, clips.count)
        }
        let deleteAfter = try measurePath { () -> (StudyClipConsolidationSummary, Int) in
            _ = try db.deleteStudyClip(id: 3)
            let summary = try db.fetchConsolidationSummary(filter: .all, now: now)
            return (summary, 0)
        }
        XCTAssertEqual(deleteBefore.result.totalCount, totalSeeded - 1)
        XCTAssertEqual(deleteAfter.result.totalCount, totalSeeded - 2)
        XCTAssertEqual(deleteBefore.metrics.hydratedRows, totalSeeded - 1)
        XCTAssertEqual(deleteAfter.metrics.hydratedRows, 0)
        XCTAssertLessThanOrEqual(deleteAfter.metrics.sqlQueries, deleteBefore.metrics.sqlQueries)

        print(
            """
            [ConsolidationSummary 5000-clip Benchmark]
              reload:       before=\(String(format: "%.2f", reloadBefore.metrics.elapsedMs))ms (\(reloadBefore.metrics.sqlQueries) sql, \(reloadBefore.metrics.hydratedRows) rows) -> after=\(String(format: "%.2f", reloadAfter.metrics.elapsedMs))ms (\(reloadAfter.metrics.sqlQueries) sql, \(reloadAfter.metrics.hydratedRows) rows)
              empty-count:  before=\(String(format: "%.2f", emptyCountBefore.metrics.elapsedMs))ms (\(emptyCountBefore.metrics.sqlQueries) sql, \(emptyCountBefore.metrics.hydratedRows) rows) -> after=\(String(format: "%.2f", emptyCountAfter.metrics.elapsedMs))ms (\(emptyCountAfter.metrics.sqlQueries) sql, \(emptyCountAfter.metrics.hydratedRows) rows)
              mastery:      before=\(String(format: "%.2f", masteryBefore.metrics.elapsedMs))ms (\(masteryBefore.metrics.sqlQueries) sql, \(masteryBefore.metrics.hydratedRows) rows) -> after=\(String(format: "%.2f", masteryAfter.metrics.elapsedMs))ms (\(masteryAfter.metrics.sqlQueries) sql, \(masteryAfter.metrics.hydratedRows) rows)
              delete:       before=\(String(format: "%.2f", deleteBefore.metrics.elapsedMs))ms (\(deleteBefore.metrics.sqlQueries) sql, \(deleteBefore.metrics.hydratedRows) rows) -> after=\(String(format: "%.2f", deleteAfter.metrics.elapsedMs))ms (\(deleteAfter.metrics.sqlQueries) sql, \(deleteAfter.metrics.hydratedRows) rows)
            """
        )
    }

    private func explainQueryPlan(at dbPath: String, sql: String, params: [String]) -> [String] {
        var handle: OpaquePointer?
        let openRC = sqlite3_open_v2(dbPath, &handle, SQLITE_OPEN_READONLY, nil)
        guard openRC == SQLITE_OK, let db = handle else {
            let msg = handle.map { String(cString: sqlite3_errmsg($0)) } ?? "open failed"
            if let handle { sqlite3_close_v2(handle) }
            XCTFail("Failed to open SQLite db at \(dbPath): \(msg)")
            return []
        }
        defer { sqlite3_close_v2(db) }

        var stmt: OpaquePointer?
        let prepRC = sqlite3_prepare_v2(db, "EXPLAIN QUERY PLAN \(sql)", -1, &stmt, nil)
        guard prepRC == SQLITE_OK, let prepared = stmt else {
            XCTFail("Failed to prepare EXPLAIN QUERY PLAN: \(String(cString: sqlite3_errmsg(db)))")
            return []
        }
        defer { sqlite3_finalize(prepared) }

        let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)
        for (idx, value) in params.enumerated() {
            let bindRC = value.withCString { cstr in
                sqlite3_bind_text(prepared, Int32(idx + 1), cstr, -1, transient)
            }
            XCTAssertEqual(bindRC, SQLITE_OK, "Failed to bind EXPLAIN parameter \(idx + 1)")
        }

        var details: [String] = []
        while sqlite3_step(prepared) == SQLITE_ROW {
            if let ptr = sqlite3_column_text(prepared, 3) {
                details.append(String(cString: ptr))
            }
        }
        return details
    }

    func testFetchClippedTextsSourcesOrderDedupCacheAndIndexPlan() throws {
        let dbURL = tempDir.appendingPathComponent("clipped_texts.db")
        let db = try DatabaseManager(path: dbURL.path)

        try executeRawSQL(at: dbURL.path, sql: """
        BEGIN IMMEDIATE;
        INSERT INTO study_clips (
            selected_text, context_sentence, highlight_start, highlight_end, skill, source_test,
            is_mastered, created_at, updated_at
        ) VALUES
            ('older_primary', 'Sentence 1', 0, 5, 'reading', '剑18 Test 1', 0, '2025-04-10 08:00:00', '2025-04-10 08:00:00'),
            ('dup_phrase', 'Sentence 2', 0, 5, 'reading', '剑18 Test 1', 0, '2025-04-12 08:00:00', '2025-04-12 08:00:00'),
            ('tie_first_id', 'Sentence 3', 0, 5, 'reading', '剑18 Test 1', 1, '2025-04-15 08:00:00', '2025-04-15 08:00:00'),
            ('tie_second_id', 'Sentence 4', 0, 5, 'reading', '剑18 Test 1', 0, '2025-04-15 08:00:00', '2025-04-15 08:00:00'),
            ('', 'Empty selected text row', 0, 0, 'reading', '剑18 Test 1', 0, '2025-04-16 08:00:00', '2025-04-16 08:00:00'),
            ('canonical_newest', 'Sentence 5', 0, 5, 'reading', '剑18 Test 1 Passage 1', 0, '2025-04-18 08:00:00', '2025-04-18 08:00:00'),
            ('dup_phrase', 'Sentence 6', 0, 5, 'reading', '剑18 Test 1 Passage 1', 0, '2025-04-17 08:00:00', '2025-04-17 08:00:00'),
            ('unclassified_clip', 'Sentence 7', 0, 5, 'reading', '', 0, '2025-04-19 08:00:00', '2025-04-19 08:00:00'),
            ('other_skill_clip', 'Sentence 8', 0, 5, 'listening', '剑18 Test 1', 0, '2025-04-20 08:00:00', '2025-04-20 08:00:00'),
            ('other_source_clip', 'Sentence 9', 0, 5, 'reading', '剑19 Test 2', 0, '2025-04-20 09:00:00', '2025-04-20 09:00:00');
        COMMIT;
        """)

        // Empty sourceTests array returns [] immediately without querying DB
        let queriesBeforeEmpty = ObsQueryRuntimeTracker.shared.snapshot().total_queries
        XCTAssertEqual(try db.fetchClippedTexts(skill: .reading, sourceTests: []), [])
        XCTAssertEqual(ObsQueryRuntimeTracker.shared.snapshot().total_queries, queriesBeforeEmpty)

        // Single source title: deterministic created_at DESC, id DESC order, skips empty selected_text, isolates skill/source
        let single = try db.fetchClippedTexts(skill: .reading, sourceTests: ["剑18 Test 1"])
        XCTAssertEqual(single, ["tie_second_id", "tie_first_id", "dup_phrase", "older_primary"])

        // Trimmed & duplicate source titles normalize to the same cache key and hit read cache
        let queriesBeforeCacheHit = ObsQueryRuntimeTracker.shared.snapshot().total_queries
        let singleTrimmed = try db.fetchClippedTexts(skill: .reading, sourceTests: ["  剑18 Test 1  ", "剑18 Test 1"])
        XCTAssertEqual(singleTrimmed, single)
        XCTAssertEqual(ObsQueryRuntimeTracker.shared.snapshot().total_queries, queriesBeforeCacheHit)

        // Dual source titles: merges both sources in recency order and deduplicates repeated selected_text
        let dual = try db.fetchClippedTexts(skill: .reading, sourceTests: ["剑18 Test 1", "  剑18 Test 1 Passage 1  "])
        XCTAssertEqual(dual, ["canonical_newest", "dup_phrase", "tie_second_id", "tie_first_id", "older_primary"])

        // Empty primary source title matches source_test = '' exactly
        let unclassified = try db.fetchClippedTexts(skill: .reading, sourceTests: ["   "])
        XCTAssertEqual(unclassified, ["unclassified_clip"])

        // Cache invalidation on .studyClips write via upsertStudyClip
        _ = try db.upsertStudyClip(
            selectedText: "newly_clipped",
            contextSentence: "A freshly clipped context sentence for newly_clipped.",
            skill: .reading,
            sourceTest: "剑18 Test 1"
        )
        let afterUpsert = try db.fetchClippedTexts(skill: .reading, sourceTests: ["剑18 Test 1"])
        XCTAssertEqual(afterUpsert.first, "newly_clipped")
        XCTAssertEqual(afterUpsert, ["newly_clipped", "tie_second_id", "tie_first_id", "dup_phrase", "older_primary"])

        // EXPLAIN QUERY PLAN uses idx_clips_skill_source_date without full-table scan or TEMP B-TREE for 1-source queries
        let singlePlan = explainQueryPlan(
            at: dbURL.path,
            sql: "SELECT selected_text FROM study_clips WHERE skill = ? AND source_test IN (?) ORDER BY created_at DESC, id DESC;",
            params: ["reading", "剑18 Test 1"]
        )
        XCTAssertTrue(singlePlan.contains { $0.contains("idx_clips_skill_source_date") }, "Expected idx_clips_skill_source_date in plan: \(singlePlan)")
        XCTAssertFalse(singlePlan.contains { $0.contains("SCAN study_clips") }, "Unexpected full-table scan in plan: \(singlePlan)")
        XCTAssertFalse(singlePlan.contains { $0.uppercased().contains("TEMP B-TREE") }, "Unexpected TEMP B-TREE in plan: \(singlePlan)")

        let dualPlan = explainQueryPlan(
            at: dbURL.path,
            sql: "SELECT selected_text FROM study_clips WHERE skill = ? AND source_test IN (?, ?) ORDER BY created_at DESC, id DESC;",
            params: ["reading", "剑18 Test 1", "剑18 Test 1 Passage 1"]
        )
        XCTAssertTrue(dualPlan.contains { $0.contains("idx_clips_skill_source") }, "Expected idx_clips_skill_source* in plan: \(dualPlan)")
        XCTAssertFalse(dualPlan.contains { $0.contains("SCAN study_clips") }, "Unexpected full-table scan in plan: \(dualPlan)")
    }

    func testConsolidationSummaryReadCacheHitsInvalidationDayRolloverAndCustomCalendarBypass() throws {
        let dbURL = tempDir.appendingPathComponent("summary_cache.db")
        let db = try DatabaseManager(path: dbURL.path)

        var localCal = Calendar(identifier: .gregorian)
        localCal.timeZone = .current
        let todayStart = localCal.startOfDay(for: Date())
        let yesterday = localCal.date(byAdding: .day, value: -1, to: todayStart) ?? todayStart
        let tomorrowStart = localCal.date(byAdding: .day, value: 1, to: todayStart) ?? todayStart
        let day1Morning = localCal.date(byAdding: .hour, value: 9, to: todayStart) ?? todayStart
        let day1Evening = localCal.date(byAdding: .hour, value: 21, to: todayStart) ?? todayStart
        let day2Morning = localCal.date(byAdding: .hour, value: 9, to: tomorrowStart) ?? tomorrowStart

        let fmt = DateFormatter()
        fmt.calendar = localCal
        fmt.timeZone = localCal.timeZone
        fmt.locale = Locale(identifier: "en_US_POSIX")
        fmt.dateFormat = "yyyy-MM-dd"
        let yesterdayStr = fmt.string(from: yesterday)

        try executeRawSQL(at: dbURL.path, sql: """
        BEGIN IMMEDIATE;
        INSERT INTO study_clips (
            id, selected_text, context_sentence, highlight_start, highlight_end, skill, source_test,
            is_mastered, mastered_at, recall_streak, last_recalled_at, created_at, updated_at
        ) VALUES
            (1, 'due_clip', 'Context for due_clip.', 0, 8, 'reading', '剑18 Test 1', 0, NULL, 0, NULL, '\(yesterdayStr) 08:00:00', '\(yesterdayStr) 08:00:00'),
            (2, 'cooling_clip', 'Context for cooling_clip.', 0, 12, 'reading', '剑18 Test 1', 0, NULL, 1, '\(yesterdayStr) 10:00:00', '\(yesterdayStr) 08:00:00', '\(yesterdayStr) 10:00:00'),
            (3, 'listening_clip', 'Context for listening_clip.', 0, 14, 'listening', '剑18 Test 2', 0, NULL, 0, NULL, '\(yesterdayStr) 08:00:00', '\(yesterdayStr) 08:00:00');
        COMMIT;
        """)

        let readingFilter: ClipNavigationFilter = .skill(.reading)

        // 1. Cold read populates cache; repeat on same civil day hits ReadCache with zero SQL queries
        let q0 = ObsQueryRuntimeTracker.shared.snapshot().total_queries
        let first = try db.fetchConsolidationSummary(filter: readingFilter, now: day1Morning, calendar: localCal)
        let q1 = ObsQueryRuntimeTracker.shared.snapshot().total_queries
        XCTAssertEqual(first, StudyClipConsolidationSummary(totalCount: 2, readyDueCount: 1, coolingDownCount: 1, earliestNextReadyDays: 1))
        XCTAssertGreaterThan(q1, q0)

        let second = try db.fetchConsolidationSummary(filter: readingFilter, now: day1Evening, calendar: localCal)
        let q2 = ObsQueryRuntimeTracker.shared.snapshot().total_queries
        XCTAssertEqual(second, first)
        XCTAssertEqual(q2, q1, "Expected ReadCache hit on same civil day and filter")

        // 2. Civil-day rollover keys by nowDay, causing a cache miss and returning updated counts without DB writes
        let rolledOver = try db.fetchConsolidationSummary(filter: readingFilter, now: day2Morning, calendar: localCal)
        let q3 = ObsQueryRuntimeTracker.shared.snapshot().total_queries
        XCTAssertEqual(rolledOver, StudyClipConsolidationSummary(totalCount: 2, readyDueCount: 2, coolingDownCount: 0, earliestNextReadyDays: nil))
        XCTAssertGreaterThan(q3, q2, "Expected cache miss on civil-day rollover")

        // Repeat on day 2 hits cache
        let rolledOverCached = try db.fetchConsolidationSummary(filter: readingFilter, now: day2Morning, calendar: localCal)
        XCTAssertEqual(rolledOverCached, rolledOver)
        XCTAssertEqual(ObsQueryRuntimeTracker.shared.snapshot().total_queries, q3)

        // 3. Mastery write invalidates .studyClips ReadCache
        _ = try db.toggleStudyClipMastered(id: 1, isMastered: true)
        let qAfterMasteryWrite = ObsQueryRuntimeTracker.shared.snapshot().total_queries
        let afterMastery = try db.fetchConsolidationSummary(filter: readingFilter, now: day2Morning, calendar: localCal)
        let qAfterMasteryRead = ObsQueryRuntimeTracker.shared.snapshot().total_queries
        XCTAssertGreaterThan(qAfterMasteryRead, qAfterMasteryWrite, "Expected cache invalidation after toggleStudyClipMastered")
        XCTAssertEqual(afterMastery.totalCount, 2)
        XCTAssertEqual(afterMastery.readyDueCount, 1)
        XCTAssertEqual(afterMastery.coolingDownCount, 0)

        // 4. Recall write invalidates .studyClips ReadCache
        _ = try db.recordStudyClipRecall(id: 2, passed: true, now: day2Morning, calendar: localCal)
        let qAfterRecallWrite = ObsQueryRuntimeTracker.shared.snapshot().total_queries
        let afterRecall = try db.fetchConsolidationSummary(filter: readingFilter, now: day2Morning, calendar: localCal)
        let qAfterRecallRead = ObsQueryRuntimeTracker.shared.snapshot().total_queries
        XCTAssertGreaterThan(qAfterRecallRead, qAfterRecallWrite, "Expected cache invalidation after recordStudyClipRecall")
        XCTAssertEqual(afterRecall.totalCount, 2)
        XCTAssertEqual(afterRecall.readyDueCount, 0)
        XCTAssertEqual(afterRecall.coolingDownCount, 1)
        XCTAssertEqual(afterRecall.earliestNextReadyDays, 7)

        // 5. Custom calendar / non-local timezone always bypasses ReadCache
        var japaneseCal = Calendar(identifier: .japanese)
        japaneseCal.timeZone = TimeZone(secondsFromGMT: 9 * 3600) ?? .current
        let qCustom0 = ObsQueryRuntimeTracker.shared.snapshot().total_queries
        let custom1 = try db.fetchConsolidationSummary(filter: readingFilter, now: day2Morning, calendar: japaneseCal)
        let qCustom1 = ObsQueryRuntimeTracker.shared.snapshot().total_queries
        let custom2 = try db.fetchConsolidationSummary(filter: readingFilter, now: day2Morning, calendar: japaneseCal)
        let qCustom2 = ObsQueryRuntimeTracker.shared.snapshot().total_queries
        XCTAssertEqual(custom1, custom2)
        XCTAssertGreaterThan(qCustom1, qCustom0, "Expected non-Gregorian calendar to execute SQL")
        XCTAssertGreaterThan(qCustom2, qCustom1, "Expected repeated non-Gregorian calendar call to bypass ReadCache")

        let altOffset = localCal.timeZone.secondsFromGMT() == 0 ? 3600 : 0
        var nonLocalGregorian = Calendar(identifier: .gregorian)
        nonLocalGregorian.timeZone = TimeZone(secondsFromGMT: altOffset) ?? .current
        let qTz0 = ObsQueryRuntimeTracker.shared.snapshot().total_queries
        _ = try db.fetchConsolidationSummary(filter: readingFilter, now: day2Morning, calendar: nonLocalGregorian)
        let qTz1 = ObsQueryRuntimeTracker.shared.snapshot().total_queries
        _ = try db.fetchConsolidationSummary(filter: readingFilter, now: day2Morning, calendar: nonLocalGregorian)
        let qTz2 = ObsQueryRuntimeTracker.shared.snapshot().total_queries
        XCTAssertGreaterThan(qTz1, qTz0, "Expected non-local timezone Gregorian calendar to execute SQL")
        XCTAssertGreaterThan(qTz2, qTz1, "Expected repeated non-local timezone Gregorian calendar call to bypass ReadCache")
    }
}
