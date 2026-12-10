import Foundation

public enum BandCalculationError: Error, LocalizedError, Equatable, Sendable {
    case invalidRawScore(Int)
    case unsupportedSkill(String)
    case emptyScores
    case invalidBandScore(Double)

    public var errorDescription: String? {
        switch self {
        case .invalidRawScore(let score): return "Raw score \(score) is out of valid range 0...40."
        case .unsupportedSkill(let skill): return "Raw-to-band conversion is only supported for listening and reading, got '\(skill)'."
        case .emptyScores: return "At least one band score is required to calculate an overall score."
        case .invalidBandScore(let score): return "Band score \(score) is out of valid range 0.0...9.0."
        }
    }
}

public struct TrendYAxisScale: Codable, Equatable, Hashable, Sendable {
    public let ticks: [Double]
    public let lower: Double
    public let upper: Double

    public var domain: ClosedRange<Double> { lower...upper }
}

public enum BandCalculator {
    public static let fullTestMinimumQuestions = 38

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
        let normalized = DataDomainUtil.trimWS(skillName).lowercased()
        guard let skill = Skill(rawValue: normalized), skill == .listening || skill == .reading else {
            throw BandCalculationError.unsupportedSkill(skillName)
        }
        return try bandScore(skill: skill, rawScore: rawScore)
    }

    public static func fullTestBandScore(skill: Skill, rawScore: Int, totalQuestions: Int) throws -> Double? {
        guard skill == .listening || skill == .reading else { throw BandCalculationError.unsupportedSkill(skill.rawValue) }
        guard totalQuestions >= fullTestMinimumQuestions else { return nil }
        guard rawScore >= 0 else { throw BandCalculationError.invalidRawScore(rawScore) }
        let lookupRaw: Int
        if totalQuestions == 40 {
            lookupRaw = min(40, rawScore)
        } else {
            let scaled = (Double(min(rawScore, totalQuestions)) / Double(totalQuestions)) * 40.0
            lookupRaw = scaled.isFinite ? min(40, max(0, Int(scaled.rounded()))) : 0
        }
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

    public static func overallBand(scores: [Double]) throws -> Double {
        guard !scores.isEmpty else { throw BandCalculationError.emptyScores }
        try validateBands(scores)
        let avg = scores.reduce(0.0, +) / Double(scores.count)
        return avg.isFinite ? floor(min(max(avg, 0.0), 9.0) * 2.0 + 0.5 + 1e-9) / 2.0 : 0.0
    }

    public static func dashboardOverall(
        listening: [Double], reading: [Double], writing: [Double], speaking: [Double]
    ) throws -> DashboardOverallResult {
        let l = try recentAverage(listening)
        let r = try recentAverage(reading)
        let w = try recentAverage(writing)
        let s = try recentAverage(speaking)
        let overall: Double? = if let l, let r, let w, let s { try overallBand(scores: [l, r, w, s]) } else { nil }
        return DashboardOverallResult(overall: overall, skills: DashboardSkillAverages(listening: l, reading: r, writing: w, speaking: s))
    }

    private static func validateBands(_ scores: [Double]) throws {
        for score in scores where !(score.isFinite && (0.0...9.0).contains(score)) {
            throw BandCalculationError.invalidBandScore(score)
        }
    }

    private static func recentAverage(_ scores: [Double], limit: Int = 3) throws -> Double? {
        guard !scores.isEmpty else { return nil }
        try validateBands(scores)
        let recent = scores.suffix(limit)
        return recent.reduce(0.0, +) / Double(recent.count)
    }
}
