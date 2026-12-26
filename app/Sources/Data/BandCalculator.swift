import Foundation

public enum BandCalculationError: Error, LocalizedError, Equatable, Sendable {
    case invalidRawScore(Int)
    case unsupportedSkill(String)
    case emptyScores
    case invalidBandScore(Double)
    case nonIntegerCriterionScore(Double)

    public var errorDescription: String? {
        switch self {
        case .invalidRawScore(let score): return "Raw score \(score) is out of valid range 0...40."
        case .unsupportedSkill(let skill): return "Raw-to-band conversion is only supported for listening and reading, got '\(skill)'."
        case .emptyScores: return "At least one band score is required to calculate an overall score."
        case .invalidBandScore(let score): return "Band score \(score) is out of valid range 0.0...9.0."
        case .nonIntegerCriterionScore(let score): return "Criterion score \(score) must be an integer in 0...9."
        }
    }
}

public struct TrendYAxisScale: Codable, Equatable, Hashable, Sendable {
    public let ticks: [Double]
    public let lower: Double
    public let upper: Double
    public var domain: ClosedRange<Double> { lower...upper }
}

public struct CompleteFourSkillTestScore: Codable, Equatable, Hashable, Sendable {
    public let canonicalTestKey: String
    public let completionDate: String
    public let listening: Double
    public let reading: Double
    public let writing: Double
    public let speaking: Double
    public let overallBand: Double

    public init(
        canonicalTestKey: String,
        completionDate: String,
        listening: Double,
        reading: Double,
        writing: Double,
        speaking: Double,
        overallBand: Double
    ) {
        self.canonicalTestKey = canonicalTestKey
        self.completionDate = completionDate
        self.listening = listening
        self.reading = reading
        self.writing = writing
        self.speaking = speaking
        self.overallBand = overallBand
    }
}

public enum BandCalculator {
    public static let fullTestMinimumQuestions = 38
    public static let recentWindowLimit = 3

    private static let listeningTable: [Double] = [
        0.0, 1.0, 1.5, 2.0, 2.5, 2.5, 3.0, 3.0, 3.5, 3.5,
        4.0, 4.0, 4.0, 4.5, 4.5, 4.5, 5.0, 5.0, 5.5, 5.5,
        5.5, 5.5, 5.5, 6.0, 6.0, 6.0, 6.5, 6.5, 6.5, 6.5,
        7.0, 7.0, 7.5, 7.5, 7.5, 8.0, 8.0, 8.5, 8.5, 9.0, 9.0,
    ]
    private static let academicReadingTable: [Double] = [
        0.0, 1.0, 1.5, 2.0, 2.5, 2.5, 3.0, 3.0, 3.5, 3.5,
        4.0, 4.0, 4.0, 4.5, 4.5, 5.0, 5.0, 5.0, 5.0, 5.5,
        5.5, 5.5, 5.5, 6.0, 6.0, 6.0, 6.0, 6.5, 6.5, 6.5,
        7.0, 7.0, 7.0, 7.5, 7.5, 8.0, 8.0, 8.5, 8.5, 9.0, 9.0,
    ]

    public static func bandScore(skill: Skill, rawScore: Int) throws -> Double {
        guard (0...40).contains(rawScore) else { throw BandCalculationError.invalidRawScore(rawScore) }
        switch skill {
        case .listening: return listeningTable[rawScore]
        case .reading: return academicReadingTable[rawScore]
        case .writing, .speaking: throw BandCalculationError.unsupportedSkill(skill.rawValue)
        }
    }

    public static func bandScore(skillName: String, rawScore: Int) throws -> Double {
        guard let skill = Skill(rawValue: DataDomainUtil.trimWS(skillName).lowercased()),
              skill == .listening || skill == .reading
        else { throw BandCalculationError.unsupportedSkill(skillName) }
        return try bandScore(skill: skill, rawScore: rawScore)
    }

    public static func fullTestBandScore(skill: Skill, rawScore: Int, totalQuestions: Int) throws -> Double? {
        guard skill == .listening || skill == .reading else { throw BandCalculationError.unsupportedSkill(skill.rawValue) }
        guard totalQuestions >= fullTestMinimumQuestions else { return nil }
        guard rawScore >= 0 else { throw BandCalculationError.invalidRawScore(rawScore) }
        let scaled = (Double(min(rawScore, totalQuestions)) / Double(totalQuestions)) * 40.0
        let lookupRaw = scaled.isFinite ? min(40, max(0, Int(scaled.rounded()))) : 0
        return try bandScore(skill: skill, rawScore: lookupRaw)
    }

    public static func trendYAxisScale(for scores: [Double]) -> TrendYAxisScale {
        let valid = scores.filter(\.isFinite).map { min(max($0, 0.0), 9.0) }
        guard let minVal = valid.min(), let maxVal = valid.max() else {
            return TrendYAxisScale(ticks: [5.5, 6.0, 6.5, 7.0, 7.5], lower: 5.35, upper: 7.65)
        }
        let lowerTick = max(0.0, min(5.5, floor(minVal * 2.0 + 1e-9) / 2.0))
        let upperTick = min(9.0, max(7.5, ceil(maxVal * 2.0 - 1e-9) / 2.0))
        let ticks = (Int((lowerTick * 2.0).rounded())...Int((upperTick * 2.0).rounded())).map { Double($0) / 2.0 }
        return TrendYAxisScale(ticks: ticks, lower: max(0.0, lowerTick - 0.15), upper: min(9.0, upperTick + 0.15))
    }

    /// Rounds to the nearest 0.5 band, rounding `.25` and `.75` up (IELTS overall band rule).
    public static func roundToHalfBand(_ value: Double) -> Double {
        guard value.isFinite else { return 0.0 }
        return floor(min(max(value, 0.0), 9.0) * 2.0 + 0.5 + 1e-9) / 2.0
    }

    /// Truncates down to the nearest 0.5 band (IELTS Writing/Speaking single-skill rule: `.25 -> .0`, `.75 -> .5`).
    public static func floorToHalfBand(_ value: Double) -> Double {
        guard value.isFinite else { return 0.0 }
        return floor(min(max(value, 0.0), 9.0) * 2.0 + 1e-9) / 2.0
    }

    public static func overallBand(scores: [Double]) throws -> Double {
        guard !scores.isEmpty else { throw BandCalculationError.emptyScores }
        try validateBands(scores)
        let avg = scores.reduce(0.0, +) / Double(scores.count)
        return roundToHalfBand(avg)
    }

    /// Returns true when `value` is a finite integer criterion score in `0...9`.
    @inline(__always)
    public static func isValidCriterionScore(_ value: Double) -> Bool {
        value.isFinite && (0.0...9.0).contains(value) && value.rounded(.towardZero) == value
    }

    /// Validates a single Writing/Speaking criterion score is a finite integer in `0...9`.
    @discardableResult
    public static func validateCriterionScore(_ value: Double) throws -> Double {
        guard value.isFinite, (0.0...9.0).contains(value) else {
            throw BandCalculationError.invalidBandScore(value)
        }
        guard value.rounded(.towardZero) == value else {
            throw BandCalculationError.nonIntegerCriterionScore(value)
        }
        return value == 0.0 ? 0.0 : value
    }

    /// Computes a Writing/Speaking single-skill band from integer criterion scores (`0...9`) by averaging and truncating down to 0.5 steps.
    public static func skillBand(scores: [Double]) throws -> Double {
        guard !scores.isEmpty else { throw BandCalculationError.emptyScores }
        for score in scores { try validateCriterionScore(score) }
        let avg = scores.reduce(0.0, +) / Double(scores.count)
        return floorToHalfBand(avg)
    }

    /// Combines Writing Task 1 and Task 2 from raw 4-criterion sums via `(sum1 + 2 * sum2) / 12`, truncating down once to 0.5 steps.
    public static func writingCombinedBand(task1CriteriaSum: Double, task2CriteriaSum: Double) -> Double {
        floorToHalfBand((task1CriteriaSum + 2.0 * task2CriteriaSum) / 12.0)
    }

    private struct IndexedOfficialRecord {
        let record: OfficialBandRecord
        let index: Int
    }

    private struct FourSkillTestSlots {
        var listening: IndexedOfficialRecord?
        var reading: IndexedOfficialRecord?
        var writing: IndexedOfficialRecord?
        var speaking: IndexedOfficialRecord?

        @inline(__always)
        private static func update(_ slot: inout IndexedOfficialRecord?, with candidate: IndexedOfficialRecord) {
            if let existing = slot {
                if BandCalculator.isLaterRecord(candidate, than: existing) { slot = candidate }
            } else {
                slot = candidate
            }
        }

        mutating func insert(_ candidate: IndexedOfficialRecord) {
            switch candidate.record.skill {
            case .listening: Self.update(&listening, with: candidate)
            case .reading: Self.update(&reading, with: candidate)
            case .writing: Self.update(&writing, with: candidate)
            case .speaking: Self.update(&speaking, with: candidate)
            }
        }
    }

    @inline(__always)
    private static func isLaterRecord(_ lhs: IndexedOfficialRecord, than rhs: IndexedOfficialRecord) -> Bool {
        if lhs.record.practicedDate != rhs.record.practicedDate {
            return lhs.record.practicedDate > rhs.record.practicedDate
        }
        if lhs.record.logId != rhs.record.logId {
            return lhs.record.logId > rhs.record.logId
        }
        return lhs.index > rhs.index
    }

    @inline(__always)
    private static func isEarlierRecord(_ lhs: IndexedOfficialRecord, than rhs: IndexedOfficialRecord) -> Bool {
        if lhs.record.practicedDate != rhs.record.practicedDate {
            return lhs.record.practicedDate < rhs.record.practicedDate
        }
        if lhs.record.logId != rhs.record.logId {
            return lhs.record.logId < rhs.record.logId
        }
        return lhs.index < rhs.index
    }

    public static func completeFourSkillSets(from records: [OfficialBandRecord]) throws -> [CompleteFourSkillTestScore] {
        try validateBands(records.map(\.bandScore))
        return try computeCompleteFourSkillSetsValidated(from: records)
    }

    private static func computeCompleteFourSkillSetsValidated(
        from records: [OfficialBandRecord]
    ) throws -> [CompleteFourSkillTestScore] {
        var buckets: [String: FourSkillTestSlots] = [:]
        for (idx, record) in records.enumerated() {
            guard let key = CanonicalTestIdentity.normalizedCrossSkillTestKey(record.canonicalTestKey) else {
                continue
            }
            buckets[key, default: FourSkillTestSlots()].insert(IndexedOfficialRecord(record: record, index: idx))
        }

        var completed: [CompleteFourSkillTestScore] = []
        completed.reserveCapacity(buckets.count)
        for (key, slots) in buckets {
            guard let l = slots.listening, let r = slots.reading, let w = slots.writing, let s = slots.speaking else {
                continue
            }
            let completionDate = max(
                max(l.record.practicedDate, r.record.practicedDate),
                max(w.record.practicedDate, s.record.practicedDate)
            )
            let testOverall = try overallBand(scores: [
                l.record.bandScore, r.record.bandScore, w.record.bandScore, s.record.bandScore,
            ])
            completed.append(CompleteFourSkillTestScore(
                canonicalTestKey: key,
                completionDate: completionDate,
                listening: l.record.bandScore,
                reading: r.record.bandScore,
                writing: w.record.bandScore,
                speaking: s.record.bandScore,
                overallBand: testOverall
            ))
        }
        completed.sort { lhs, rhs in
            if lhs.completionDate != rhs.completionDate {
                return lhs.completionDate < rhs.completionDate
            }
            return CanonicalTestIdentity.areCrossSkillTestKeysOrdered(lhs.canonicalTestKey, rhs.canonicalTestKey)
        }
        return completed
    }

    @inline(__always)
    private static func skillIndex(_ skill: Skill) -> Int {
        switch skill {
        case .listening: return 0
        case .reading: return 1
        case .writing: return 2
        case .speaking: return 3
        }
    }

    public static func dashboardOverall(
        records: [OfficialBandRecord],
        limit: Int = recentWindowLimit
    ) throws -> DashboardOverallResult {
        try validateBands(records.map(\.bandScore))
        let window = max(0, limit)
        var keyedLatestBySkill: [[String: IndexedOfficialRecord]] = [[:], [:], [:], [:]]
        var standaloneBySkill: [[IndexedOfficialRecord]] = [[], [], [], []]

        for (idx, record) in records.enumerated() {
            let sIdx = skillIndex(record.skill)
            let item = IndexedOfficialRecord(record: record, index: idx)
            if let key = CanonicalTestIdentity.normalizedCrossSkillTestKey(record.canonicalTestKey) {
                if let existing = keyedLatestBySkill[sIdx][key] {
                    if isLaterRecord(item, than: existing) { keyedLatestBySkill[sIdx][key] = item }
                } else {
                    keyedLatestBySkill[sIdx][key] = item
                }
            } else {
                standaloneBySkill[sIdx].append(item)
            }
        }

        func skillAverage(_ sIdx: Int) throws -> Double? {
            var combined = standaloneBySkill[sIdx]
            combined.reserveCapacity(combined.count + keyedLatestBySkill[sIdx].count)
            combined.append(contentsOf: keyedLatestBySkill[sIdx].values)
            guard window > 0, !combined.isEmpty else { return nil }
            combined.sort(by: isEarlierRecord)
            return try recentAverage(combined.map(\.record.bandScore), limit: window)
        }

        let l = try skillAverage(0)
        let r = try skillAverage(1)
        let w = try skillAverage(2)
        let s = try skillAverage(3)

        let completeSets = try computeCompleteFourSkillSetsValidated(from: records)
        let recentSets = window > 0 ? completeSets.suffix(window) : []
        let overall: Double? = recentSets.isEmpty ? nil : try overallBand(scores: recentSets.map(\.overallBand))

        return DashboardOverallResult(
            overall: overall,
            overallSetCount: recentSets.count,
            skills: DashboardSkillAverages(listening: l, reading: r, writing: w, speaking: s)
        )
    }

    public static func dashboardOverall(
        listening: [Double], reading: [Double], writing: [Double], speaking: [Double]
    ) throws -> DashboardOverallResult {
        let l = try recentAverage(listening)
        let r = try recentAverage(reading)
        let w = try recentAverage(writing)
        let s = try recentAverage(speaking)
        return DashboardOverallResult(
            overall: nil, skills: DashboardSkillAverages(listening: l, reading: r, writing: w, speaking: s)
        )
    }

    private static func validateBands(_ scores: [Double]) throws {
        if let bad = scores.first(where: { !($0.isFinite && (0.0...9.0).contains($0)) }) {
            throw BandCalculationError.invalidBandScore(bad)
        }
    }

    private static func recentAverage(_ scores: [Double], limit: Int = recentWindowLimit) throws -> Double? {
        guard limit > 0, !scores.isEmpty else { return nil }
        try validateBands(scores)
        let recent = scores.suffix(limit)
        return roundToHalfBand(recent.reduce(0.0, +) / Double(recent.count))
    }
}
