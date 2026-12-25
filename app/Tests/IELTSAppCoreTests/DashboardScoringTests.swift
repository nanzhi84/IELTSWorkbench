import Foundation
import SQLite3
import XCTest
import IELTSData

final class DashboardScoringTests: XCTestCase {
    private var tempDir: URL!

    override func setUpWithError() throws {
        try super.setUpWithError()
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("ielts-dashboard-scoring-tests-\(UUID().uuidString)", isDirectory: true)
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

    private func record(
        _ id: Int64,
        _ date: String,
        _ skill: Skill,
        _ band: Double,
        key: String = "",
        name: String = ""
    ) -> OfficialBandRecord {
        OfficialBandRecord(
            logId: id,
            practicedDate: date,
            skill: skill,
            bandScore: band,
            testName: name.isEmpty ? key : name,
            isAssembled: false,
            canonicalTestKey: key
        )
    }

    private func fullTest(
        baseId: Int64,
        key: String,
        bands: (Double, Double, Double, Double),
        dates: (String, String, String, String)
    ) -> [OfficialBandRecord] {
        [
            record(baseId, dates.0, .listening, bands.0, key: key),
            record(baseId + 1, dates.1, .reading, bands.1, key: key),
            record(baseId + 2, dates.2, .writing, bands.2, key: key),
            record(baseId + 3, dates.3, .speaking, bands.3, key: key),
        ]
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

    func testCrossSkillTestKeyAllowlistAndStructuredOrdering() {
        // Accepted genuine cross-skill test keys (trimmed + lowercased)
        XCTAssertEqual(CanonicalTestIdentity.normalizedCrossSkillTestKey("  Cambridge:16:Test:1 "), "cambridge:16:test:1")
        XCTAssertEqual(CanonicalTestIdentity.normalizedCrossSkillTestKey("cambridge:18:mock:2"), "cambridge:18:mock:2")
        XCTAssertEqual(CanonicalTestIdentity.normalizedCrossSkillTestKey("custom:真经:test:1"), "custom:真经:test:1")
        XCTAssertEqual(CanonicalTestIdentity.normalizedCrossSkillTestKey("mock:全真模考:3"), "mock:全真模考:3")
        XCTAssertTrue(CanonicalTestIdentity.isCrossSkillTestKey("cambridge:16:test:1"))

        // Rejected non-cross-skill / malformed keys
        let rejected = [
            "", "   ", "entity:42", "koolearn:listening:entity:42", "koolearn:speaking:entity:1353",
            "seasonal:speaking:hometown", "cambridge:16", "cambridge:0:test:1", "cambridge:16:part:1",
            "custom::test:1", "mock::1", "random:key",
        ]
        for key in rejected {
            XCTAssertNil(CanonicalTestIdentity.normalizedCrossSkillTestKey(key), "Key '\(key)' must be rejected")
            XCTAssertFalse(CanonicalTestIdentity.isCrossSkillTestKey(key), "Key '\(key)' must not qualify")
        }

        // Numeric & structured tie-breaking order
        XCTAssertTrue(CanonicalTestIdentity.areCrossSkillTestKeysOrdered("cambridge:9:test:1", "cambridge:16:test:1"))
        XCTAssertTrue(CanonicalTestIdentity.areCrossSkillTestKeysOrdered("cambridge:16:test:2", "cambridge:16:test:10"))
        XCTAssertTrue(CanonicalTestIdentity.areCrossSkillTestKeysOrdered("cambridge:16:test:4", "cambridge:16:mock:1"))
        XCTAssertTrue(CanonicalTestIdentity.areCrossSkillTestKeysOrdered("cambridge:16:test:1", "custom:真经:test:1"))
        XCTAssertTrue(CanonicalTestIdentity.areCrossSkillTestKeysOrdered("custom:真经:test:1", "mock:全真模考:1"))
        XCTAssertFalse(CanonicalTestIdentity.areCrossSkillTestKeysOrdered("cambridge:16:test:1", "cambridge:16:test:1"))
    }

    func testRoundToHalfBandBoundaryMatrix() throws {
        let cases: [(Double, Double)] = [
            (0.0, 0.0), (0.125, 0.0), (0.25, 0.5), (0.375, 0.5), (0.625, 0.5), (0.75, 1.0),
            (6.125, 6.0), (6.1666666667, 6.0), (6.25, 6.5), (6.3333333333, 6.5),
            (6.625, 6.5), (6.6666666667, 6.5), (6.75, 7.0), (6.8333333333, 7.0),
            (8.75, 9.0), (9.0, 9.0), (-1.0, 0.0), (12.0, 9.0), (.nan, 0.0), (.infinity, 0.0),
        ]
        for (input, expected) in cases {
            XCTAssertEqual(BandCalculator.roundToHalfBand(input), expected, accuracy: 1e-9, "Failed for \(input)")
        }

        XCTAssertEqual(try BandCalculator.overallBand(scores: [6.0, 6.0, 6.0, 6.5]), 6.0)
        XCTAssertEqual(try BandCalculator.overallBand(scores: [6.0, 6.5, 6.5, 6.0]), 6.5)
        XCTAssertEqual(try BandCalculator.overallBand(scores: [6.5, 6.5, 6.5, 7.0]), 6.5)
        XCTAssertEqual(try BandCalculator.overallBand(scores: [6.5, 7.0, 7.0, 6.5]), 7.0)
        XCTAssertEqual(try BandCalculator.overallBand(scores: [6.0, 6.0, 6.5]), 6.0)
        XCTAssertEqual(try BandCalculator.overallBand(scores: [6.0, 6.5, 6.5]), 6.5)
        XCTAssertEqual(try BandCalculator.overallBand(scores: [6.5, 7.0, 7.0]), 7.0)
    }

    func testFloorToHalfBandAndSkillBandBoundaryMatrix() throws {
        let cases: [(Double, Double)] = [
            (0.0, 0.0), (0.125, 0.0), (0.25, 0.0), (0.375, 0.0), (0.499, 0.0), (0.5, 0.5),
            (0.625, 0.5), (0.75, 0.5), (0.875, 0.5), (0.999, 0.5), (1.0, 1.0),
            (5.3333333333, 5.0), (5.8333333333, 5.5),
            (6.0, 6.0), (6.25, 6.0), (6.3333333333, 6.0), (6.5, 6.5), (6.6666666667, 6.5),
            (6.75, 6.5), (6.8333333333, 6.5), (7.0, 7.0),
            (8.75, 8.5), (9.0, 9.0), (-1.0, 0.0), (12.0, 9.0), (.nan, 0.0), (.infinity, 0.0),
        ]
        for (input, expected) in cases {
            XCTAssertEqual(BandCalculator.floorToHalfBand(input), expected, accuracy: 1e-9, "Failed for \(input)")
        }

        // Integer 4-criterion averages: .25 -> .0 and .75 -> .5 (unlike overallBand which rounds up)
        XCTAssertEqual(try BandCalculator.skillBand(scores: [6, 6, 6, 6]), 6.0)
        XCTAssertEqual(try BandCalculator.skillBand(scores: [6, 6, 6, 7]), 6.0)
        XCTAssertEqual(try BandCalculator.overallBand(scores: [6, 6, 6, 7]), 6.5)
        XCTAssertEqual(try BandCalculator.skillBand(scores: [6, 6, 7, 7]), 6.5)
        XCTAssertEqual(try BandCalculator.skillBand(scores: [6, 7, 7, 7]), 6.5)
        XCTAssertEqual(try BandCalculator.overallBand(scores: [6, 7, 7, 7]), 7.0)
        XCTAssertEqual(try BandCalculator.skillBand(scores: [7, 7, 7, 7]), 7.0)

        XCTAssertThrowsError(try BandCalculator.skillBand(scores: [])) { error in
            XCTAssertEqual(error as? BandCalculationError, .emptyScores)
        }
        XCTAssertThrowsError(try BandCalculator.skillBand(scores: [6, 6, 6, 10])) { error in
            XCTAssertEqual(error as? BandCalculationError, .invalidBandScore(10.0))
        }
        XCTAssertThrowsError(try BandCalculator.skillBand(scores: [6.5, 6, 6, 6])) { error in
            XCTAssertEqual(error as? BandCalculationError, .nonIntegerCriterionScore(6.5))
        }

        // Writing Task 1 + Task 2 combined from raw 4-criterion sums avoids double truncation:
        // T1=6/6/6/7 (sum 25, raw 6.25, truncated 6.0) + T2=6/7/7/7 (sum 27, raw 6.75, truncated 6.5)
        // -> (25 + 2*27) / 12 = 79/12 = 6.5833 -> 6.5 (not (6.0 + 13.0)/3 = 6.333 -> 6.0)
        XCTAssertEqual(BandCalculator.writingCombinedBand(task1CriteriaSum: 25, task2CriteriaSum: 27), 6.5)
        XCTAssertEqual(BandCalculator.writingCombinedBand(task1CriteriaSum: 24, task2CriteriaSum: 27), 6.5)
        XCTAssertEqual(BandCalculator.writingCombinedBand(task1CriteriaSum: 24, task2CriteriaSum: 26), 6.0)
        XCTAssertEqual(BandCalculator.writingCombinedBand(task1CriteriaSum: 20, task2CriteriaSum: 19), 4.5)
        XCTAssertEqual(BandCalculator.writingCombinedBand(task1CriteriaSum: 36, task2CriteriaSum: 36), 9.0)
    }

    func testSameTestPairingMismatchedIncompleteAndDivergenceCases() throws {
        // 1. Mismatched tests across 4 skills -> overall is nil, all 4 skills populated
        let mismatched = [
            record(1, "2026-12-01", .listening, 6.5, key: "cambridge:16:test:1"),
            record(2, "2026-12-02", .reading, 7.0, key: "cambridge:16:test:2"),
            record(3, "2026-12-03", .writing, 6.0, key: "cambridge:16:test:3"),
            record(4, "2026-12-04", .speaking, 6.5, key: "cambridge:16:test:4"),
        ]
        let mismatchedRes = try BandCalculator.dashboardOverall(records: mismatched)
        XCTAssertNil(mismatchedRes.overall)
        XCTAssertEqual(mismatchedRes.skills, DashboardSkillAverages(listening: 6.5, reading: 7.0, writing: 6.0, speaking: 6.5))

        // 2. Incomplete 2nd test (only Reading on Test 2) updates Reading with 0.5 rounding (6.75 -> 7.0), leaves Overall untouched
        let realShape = fullTest(
            baseId: 1, key: "cambridge:16:test:1",
            bands: (4.5, 6.5, 5.0, 5.0),
            dates: ("2026-12-05", "2026-12-05", "2026-12-07", "2026-12-08")
        ) + [record(5, "2026-12-09", .reading, 7.0, key: "cambridge:16:test:2")]
        let realShapeRes = try BandCalculator.dashboardOverall(records: realShape)
        XCTAssertEqual(realShapeRes.overall, 5.5)
        XCTAssertEqual(realShapeRes.skills, DashboardSkillAverages(listening: 4.5, reading: 7.0, writing: 5.0, speaking: 5.0))

        // 3. Mathematical divergence: average of per-test rounded overalls (6.5) != overall of per-skill averages (6.0)
        let divergent = fullTest(baseId: 10, key: "cambridge:16:test:1", bands: (6.5, 6.5, 6.0, 6.0), dates: ("2026-12-01", "2026-12-01", "2026-12-01", "2026-12-01"))
            + fullTest(baseId: 20, key: "cambridge:16:test:2", bands: (6.0, 6.0, 6.5, 6.5), dates: ("2026-12-02", "2026-12-02", "2026-12-02", "2026-12-02"))
            + fullTest(baseId: 30, key: "cambridge:16:test:3", bands: (6.0, 6.0, 6.0, 6.0), dates: ("2026-12-03", "2026-12-03", "2026-12-03", "2026-12-03"))
        let divergentRes = try BandCalculator.dashboardOverall(records: divergent)
        XCTAssertEqual(divergentRes.skills, DashboardSkillAverages(listening: 6.0, reading: 6.0, writing: 6.0, speaking: 6.0))
        XCTAssertEqual(divergentRes.overall, 6.5)
    }

    func testLatestThreeCompleteSetsCompletionDateOrderingTieBreakingAndValidation() throws {
        // Test 1 starts earliest (12-01) but finishes Speaking on 12-10 -> completionDate=12-10 (newest).
        // Tests 2, 3, 4 complete on 12-02, 12-03, 12-04 -> Test 2 drops out of latest-3 window.
        let records = fullTest(baseId: 1, key: "cambridge:16:test:1", bands: (8.5, 8.5, 8.5, 8.5), dates: ("2026-12-01", "2026-12-01", "2026-12-01", "2026-12-10"))
            + fullTest(baseId: 10, key: "cambridge:16:test:2", bands: (5.0, 5.0, 5.0, 5.0), dates: ("2026-12-02", "2026-12-02", "2026-12-02", "2026-12-02"))
            + fullTest(baseId: 20, key: "cambridge:16:test:3", bands: (6.0, 6.0, 6.0, 6.0), dates: ("2026-12-03", "2026-12-03", "2026-12-03", "2026-12-03"))
            + fullTest(baseId: 30, key: "cambridge:16:test:4", bands: (6.5, 6.5, 6.5, 6.5), dates: ("2026-12-04", "2026-12-04", "2026-12-04", "2026-12-04"))
        let sets = try BandCalculator.completeFourSkillSets(from: records)
        XCTAssertEqual(sets.map(\.canonicalTestKey), ["cambridge:16:test:2", "cambridge:16:test:3", "cambridge:16:test:4", "cambridge:16:test:1"])
        XCTAssertEqual(sets.last?.completionDate, "2026-12-10")
        let res = try BandCalculator.dashboardOverall(records: records)
        // Latest 3 sets: [6.0, 6.5, 8.5] -> avg 7.0 -> 7.0
        XCTAssertEqual(res.overall, 7.0)

        // Legacy unkeyed overload returns overall == nil with 0.5-rounded skill scores
        let legacy = try BandCalculator.dashboardOverall(
            listening: [6.0, 6.5], reading: [6.5, 7.0], writing: [6.0, 6.0, 6.5], speaking: [6.5, 7.0, 7.0]
        )
        XCTAssertNil(legacy.overall)
        XCTAssertEqual(legacy.skills, DashboardSkillAverages(listening: 6.5, reading: 7.0, writing: 6.0, speaking: 7.0))

        // Invalid band score throws BandCalculationError.invalidBandScore
        XCTAssertThrowsError(try BandCalculator.dashboardOverall(records: [record(1, "2026-12-01", .listening, 9.5, key: "cambridge:16:test:1")])) { error in
            XCTAssertEqual(error as? BandCalculationError, .invalidBandScore(9.5))
        }
    }

    func testDatabaseSnapshotIntegrationAndCacheInvalidationOnFourthSkillCompletion() throws {
        let dbURL = tempDir.appendingPathComponent("dashboard_scoring_e2e.db")
        let db = try DatabaseManager(path: dbURL.path)

        // Seed 3 skills on 剑16 Test 1 + Reading on 剑16 Test 2 (incomplete 4-skill set -> overall must be nil)
        try executeRawSQL(
            at: dbURL.path,
            sql: """
            INSERT INTO practice_logs (practiced_date, skill, test_name, band_score)
            VALUES
                ('2026-12-05', 'listening', '剑16 Test 1', 4.5),
                ('2026-12-05', 'reading', '剑16 Test 1', 6.5),
                ('2026-12-09', 'reading', '剑16 Test 2', 7.0);
            INSERT INTO writing_submissions (
                practiced_date, task_type, test_name, prompt_text, essay_text, word_count,
                status, band_overall, tr_score, cc_score, lr_score, gra_score
            ) VALUES
                ('2026-12-06', 'task1', '剑16 Test 1 Task 1', 'P', 'E', 160, 'graded', 5.0, 5.0, 5.0, 5.0, 5.0),
                ('2026-12-07', 'task2', '剑16 Test 1 Task 2', 'P', 'E', 260, 'graded', 5.0, 5.0, 5.0, 5.0, 5.0);
            """
        )

        let snapBefore = try db.fetchDashboardSnapshot()
        XCTAssertNil(snapBefore.overallResult.overall)
        XCTAssertEqual(snapBefore.overallResult.skills.listening, 4.5)
        XCTAssertEqual(snapBefore.overallResult.skills.reading, 7.0)
        XCTAssertEqual(snapBefore.overallResult.skills.writing, 5.0)
        XCTAssertNil(snapBefore.overallResult.skills.speaking)

        // Complete the 4th skill (Speaking) for 剑16 Test 1 via external write -> cache refreshes and overall computes 5.5
        try executeRawSQL(
            at: dbURL.path,
            sql: """
            INSERT INTO speaking_sessions (
                practiced_date, topic_title, part_scope, status, band_overall,
                fc_score, lr_score, gra_score, p_score
            ) VALUES ('2026-12-08', '剑16 Test 1', 'full', 'graded', 5.0, 5.0, 5.0, 5.0, 5.0);
            """
        )

        let snapAfter = try db.fetchDashboardSnapshot()
        XCTAssertEqual(snapAfter.overallResult.overall, 5.5)
        XCTAssertEqual(snapAfter.overallResult.skills, DashboardSkillAverages(listening: 4.5, reading: 7.0, writing: 5.0, speaking: 5.0))
        let officialRecords = try db.fetchObjectiveSet()
        XCTAssertTrue(officialRecords.allSatisfy { !$0.canonicalTestKey.isEmpty })
    }
}
