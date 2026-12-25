import Foundation
import os

internal struct CompactPartCounts: Sendable {
    var p1Correct: Int32 = 0, p1Total: Int32 = 0
    var p2Correct: Int32 = 0, p2Total: Int32 = 0
    var p3Correct: Int32 = 0, p3Total: Int32 = 0
    var p4Correct: Int32 = 0, p4Total: Int32 = 0
    var otherTotal: Int32 = 0
    var mask: UInt8 = 0

    @inline(__always) var isEmpty: Bool { mask == 0 && otherTotal == 0 }
    @inline(__always) var totalQuestionsSum: Int { Int(p1Total) + Int(p2Total) + Int(p3Total) + Int(p4Total) + Int(otherTotal) }

    var coveredParts: Set<Int> {
        var s = Set<Int>()
        if (mask & 1) != 0 && p1Total > 0 { s.insert(1) }
        if (mask & 2) != 0 && p2Total > 0 { s.insert(2) }
        if (mask & 4) != 0 && p3Total > 0 { s.insert(3) }
        if (mask & 8) != 0 && p4Total > 0 { s.insert(4) }
        return s
    }

    @inline(__always)
    private static func addSlot(_ c: inout Int32, _ t: inout Int32, _ mask: inout UInt8, _ bit: UInt8, _ correct: Int, _ total: Int) {
        c &+= Int32(correct); t &+= Int32(total); mask |= bit
    }

    @inline(__always)
    mutating func add(part: Int, correct: Int, total: Int) {
        switch part {
        case 1: Self.addSlot(&p1Correct, &p1Total, &mask, 1, correct, total)
        case 2: Self.addSlot(&p2Correct, &p2Total, &mask, 2, correct, total)
        case 3: Self.addSlot(&p3Correct, &p3Total, &mask, 4, correct, total)
        case 4: Self.addSlot(&p4Correct, &p4Total, &mask, 8, correct, total)
        default: otherTotal &+= Int32(total)
        }
    }

    @inline(__always)
    func performance(forPart part: Int) -> PartPerformance? {
        switch part {
        case 1 where (mask & 1) != 0: return PartPerformance(part: 1, correctCount: Int(p1Correct), totalCount: Int(p1Total))
        case 2 where (mask & 2) != 0: return PartPerformance(part: 2, correctCount: Int(p2Correct), totalCount: Int(p2Total))
        case 3 where (mask & 4) != 0: return PartPerformance(part: 3, correctCount: Int(p3Correct), totalCount: Int(p3Total))
        case 4 where (mask & 8) != 0: return PartPerformance(part: 4, correctCount: Int(p4Correct), totalCount: Int(p4Total))
        default: return nil
        }
    }
}

internal struct CompactItemPartsTable: Sendable {
    var dense: [CompactPartCounts]
    var sparse: [Int64: CompactPartCounts] = [:]
    static let empty = CompactItemPartsTable()

    init(maxLogId: Int64 = 0) {
        self.dense = (maxLogId > 0 && maxLogId <= 65_536) ? Array(repeating: CompactPartCounts(), count: Int(maxLogId) + 1) : []
    }

    @inline(__always)
    mutating func set(_ counts: CompactPartCounts, forLogId logId: Int64) {
        if logId >= 0 && logId < Int64(dense.count) { dense[Int(logId)] = counts } else { sparse[logId] = counts }
    }

    @inline(__always)
    func counts(forLogId logId: Int64) -> CompactPartCounts? {
        if logId >= 0 && logId < Int64(dense.count) {
            let c = dense[Int(logId)]
            return c.isEmpty ? nil : c
        }
        return sparse[logId]
    }
}

public struct ParsedObjectiveTestName: Equatable, Hashable, Sendable {
    public let parentKey: String?
    public let parentDisplayName: String?
    public let sectionPart: Int?
}

internal struct PartPerformance: Equatable, Hashable, Sendable {
    let part: Int
    let correctCount: Int
    let totalCount: Int
}

public struct OfficialBandRecord: Equatable, Hashable, Sendable {
    public let logId: Int64
    public let practicedDate: String
    public let skill: Skill
    public let bandScore: Double
    public let testName: String
    public let isAssembled: Bool
    public let canonicalTestKey: String

    public init(
        logId: Int64,
        practicedDate: String,
        skill: Skill,
        bandScore: Double,
        testName: String,
        isAssembled: Bool,
        canonicalTestKey: String = ""
    ) {
        self.logId = logId
        self.practicedDate = practicedDate
        self.skill = skill
        self.bandScore = bandScore
        self.testName = testName
        self.isAssembled = isAssembled
        self.canonicalTestKey = canonicalTestKey
    }
}

internal struct WritingOfficialInput: Sendable {
    let id: Int64
    let practicedDate: String
    let testName: String
    let taskType: WritingTaskType
    let bandOverall: Double
    var criteriaSum: Double? = nil
    var canonicalTestKey: String = ""
    var canonicalUnitKey: String = ""
    var sourceUrl: String = ""
    var captureFingerprint: String = ""
}

internal struct SpeakingOfficialInput: Sendable {
    let id: Int64
    let practicedDate: String
    let topicTitle: String
    let partScope: String
    let bandOverall: Double
    var coveredParts: Set<Int> = []
    var canonicalTestKey: String = ""
    var canonicalUnitKey: String = ""
    var sourceUrl: String = ""
    var captureFingerprint: String = ""
}

public enum ObjectiveSetAssembler {
    private struct GroupKey: Hashable { let skill: Skill; let parentKey: String }
    private struct ParseCacheKey: Hashable, Sendable { let raw: String; let skill: Skill }
    private struct PartCandidate { let performance: PartPerformance; let log: PracticeLog; let displayParent: String }
    private struct SubjectiveCandidate {
        let id: Int64; let practicedDate: String; let band: Double; let displayTitle: String
        var criteriaSum: Double? = nil
    }

    @inline(__always)
    private static func isLaterSubjective(_ lhs: SubjectiveCandidate, than rhs: SubjectiveCandidate) -> Bool {
        lhs.practicedDate != rhs.practicedDate ? lhs.practicedDate > rhs.practicedDate : lhs.id > rhs.id
    }

    @inline(__always)
    private static func isLaterRecord(_ lhs: OfficialBandRecord, than rhs: OfficialBandRecord) -> Bool {
        lhs.practicedDate != rhs.practicedDate ? lhs.practicedDate > rhs.practicedDate : lhs.logId > rhs.logId
    }

    @inline(__always)
    private static func pickLatest(_ slot: inout SubjectiveCandidate?, _ candidate: SubjectiveCandidate) {
        if slot.map({ isLaterSubjective(candidate, than: $0) }) ?? true { slot = candidate }
    }

    private struct WritingTaskSlotGroup {
        var task1: SubjectiveCandidate?, task2: SubjectiveCandidate?
        @inline(__always) mutating func update(taskType: WritingTaskType, with candidate: SubjectiveCandidate) {
            if taskType == .task1 { ObjectiveSetAssembler.pickLatest(&task1, candidate) }
            else { ObjectiveSetAssembler.pickLatest(&task2, candidate) }
        }
        @inline(__always) func complete() -> (band: Double, latest: SubjectiveCandidate)? {
            guard let t1 = task1, let t2 = task2 else { return nil }
            let latest = ObjectiveSetAssembler.isLaterSubjective(t2, than: t1) ? t2 : t1
            let combined: Double
            if let s1 = t1.criteriaSum, let s2 = t2.criteriaSum {
                combined = BandCalculator.writingCombinedBand(task1CriteriaSum: s1, task2CriteriaSum: s2)
            } else {
                combined = BandCalculator.floorToHalfBand((t1.band + 2.0 * t2.band) / 3.0)
            }
            return (combined, latest)
        }
    }

    private struct SpeakingPartSlotGroup {
        var p1: SubjectiveCandidate?, p2: SubjectiveCandidate?, p3: SubjectiveCandidate?
        @inline(__always) mutating func update(slots: Set<Int>, with candidate: SubjectiveCandidate) {
            if slots.contains(1) { ObjectiveSetAssembler.pickLatest(&p1, candidate) }
            if slots.contains(2) { ObjectiveSetAssembler.pickLatest(&p2, candidate) }
            if slots.contains(3) { ObjectiveSetAssembler.pickLatest(&p3, candidate) }
        }
        @inline(__always) func complete() -> (band: Double, latest: SubjectiveCandidate, earliestDate: String)? {
            guard let s1 = p1, let s2 = p2, let s3 = p3 else { return nil }
            var latest = s1
            if ObjectiveSetAssembler.isLaterSubjective(s2, than: latest) { latest = s2 }
            if ObjectiveSetAssembler.isLaterSubjective(s3, than: latest) { latest = s3 }
            let earliestDate = min(s1.practicedDate, min(s2.practicedDate, s3.practicedDate))
            return (BandCalculator.floorToHalfBand((s1.band + s2.band + s3.band) / 3.0), latest, earliestDate)
        }
    }

    private struct PartSlotGroup {
        var p1: PartCandidate?, p2: PartCandidate?, p3: PartCandidate?, p4: PartCandidate?
        @inline(__always)
        private static func updateSlot(_ slot: inout PartCandidate?, with candidate: PartCandidate) {
            if slot.map({ ObjectiveSetAssembler.isLaterAttempt(candidate.log, than: $0.log) }) ?? true { slot = candidate }
        }
        @inline(__always) mutating func update(part: Int, with candidate: PartCandidate) {
            switch part {
            case 1: Self.updateSlot(&p1, with: candidate)
            case 2: Self.updateSlot(&p2, with: candidate)
            case 3: Self.updateSlot(&p3, with: candidate)
            case 4: Self.updateSlot(&p4, with: candidate)
            default: break
            }
        }
        @inline(__always) func complete(for skill: Skill) -> (raw: Int, total: Int, latest: PartCandidate, earliestDate: String)? {
            guard let c1 = p1, let c2 = p2, let c3 = p3 else { return nil }
            var raw = c1.performance.correctCount + c2.performance.correctCount + c3.performance.correctCount
            var total = c1.performance.totalCount + c2.performance.totalCount + c3.performance.totalCount
            var latest = c1
            var earliestDate = c1.log.practicedDate
            if ObjectiveSetAssembler.isLaterAttempt(c2.log, than: latest.log) { latest = c2 }
            if c2.log.practicedDate < earliestDate { earliestDate = c2.log.practicedDate }
            if ObjectiveSetAssembler.isLaterAttempt(c3.log, than: latest.log) { latest = c3 }
            if c3.log.practicedDate < earliestDate { earliestDate = c3.log.practicedDate }
            if skill == .listening {
                guard let c4 = p4 else { return nil }
                raw += c4.performance.correctCount
                total += c4.performance.totalCount
                if ObjectiveSetAssembler.isLaterAttempt(c4.log, than: latest.log) { latest = c4 }
                if c4.log.practicedDate < earliestDate { earliestDate = c4.log.practicedDate }
            }
            return (raw, total, latest, earliestDate)
        }
    }

    private static let parseCache = OSAllocatedUnfairLock<[ParseCacheKey: ParsedObjectiveTestName]>(initialState: [:])
    private static let maxParseCacheEntries = 512

    public static func clearParseCache() {
        parseCache.withLock { $0.removeAll(keepingCapacity: true) }
    }

    public static func purgeMemoryCaches() {
        parseCache.withLock { $0.removeAll(keepingCapacity: false) }
    }

    private static func defaultSectionTotal(skill: Skill, part: Int) -> Int {
        skill == .reading ? (part == 3 ? 14 : 13) : (skill == .listening ? 10 : 0)
    }

    private static func validPartRange(for skill: Skill) -> ClosedRange<Int> {
        skill == .listening ? 1...4 : 1...3
    }

    public static func parseTestName(_ raw: String, skill: Skill) -> ParsedObjectiveTestName {
        guard skill == .listening || skill == .reading else {
            return ParsedObjectiveTestName(parentKey: nil, parentDisplayName: nil, sectionPart: nil)
        }
        let cacheKey = ParseCacheKey(raw: raw, skill: skill)
        if let cached = parseCache.withLock({ $0[cacheKey] }) { return cached }
        let resolved = CanonicalTestIdentity.resolveObjective(testName: raw, skill: skill)
        let parsed = ParsedObjectiveTestName(
            parentKey: (resolved.canonicalTestTitle != nil && !resolved.canonicalTestKey.isEmpty) ? resolved.canonicalTestKey : nil,
            parentDisplayName: resolved.canonicalTestTitle,
            sectionPart: resolved.sectionPart
        )
        parseCache.withLock { cache in
            if cache.count >= maxParseCacheEntries { cache.removeAll(keepingCapacity: true) }
            cache[cacheKey] = parsed
        }
        return parsed
    }

    internal static func resolveOfficialRecords(
        logs: [PracticeLog], compactItemParts: CompactItemPartsTable,
        writingSubmissions: [WritingOfficialInput] = [], speakingSessions: [SpeakingOfficialInput] = []
    ) throws -> [OfficialBandRecord] {
        // Keyed canonical records guarantee at most 1 OfficialBandRecord per (skill, canonicalTestKey).
        var canonicalRecordsByKey: [GroupKey: OfficialBandRecord] = [:]
        var unkeyedRecords: [OfficialBandRecord] = []
        var fullObjectiveDateByKey: [GroupKey: String] = [:]
        var groupedParts: [GroupKey: PartSlotGroup] = [:]

        var mockWritingGroups: [String: WritingTaskSlotGroup] = [:]
        var practiceWritingGroups: [String: WritingTaskSlotGroup] = [:]
        var speakingPartialGroups: [String: SpeakingPartSlotGroup] = [:]
        var fullSpeakingDateByKey: [String: String] = [:]

        @inline(__always)
        func upsertCanonical(_ rec: OfficialBandRecord, key: GroupKey) {
            if let existing = canonicalRecordsByKey[key] {
                if isLaterRecord(rec, than: existing) { canonicalRecordsByKey[key] = rec }
            } else {
                canonicalRecordsByKey[key] = rec
            }
        }

        // 1. Listening & Reading
        for log in logs where (log.skill == .listening || log.skill == .reading) && log.attemptStatus == .active {
            let compact = compactItemParts.counts(forLogId: log.id)
            let covered = compact?.coveredParts ?? Set(log.coveredParts)
            let parsedName = parseTestName(log.testName, skill: log.skill)
            let canonKey: String = {
                if !log.canonicalTestKey.isEmpty { return log.canonicalTestKey }
                if let pk = parsedName.parentKey { return pk }
                let r = CanonicalTestIdentity.resolveObjective(
                    testName: log.testName, skill: log.skill, totalQuestions: log.totalQuestions,
                    coveredParts: covered, bandScore: log.bandScore,
                    sourceEntityId: log.sourceEntityId, sourceUrl: log.sourceUrl,
                    captureFingerprint: log.captureFingerprint
                )
                return r.canonicalTestKey
            }()

            if !log.isSingleSectionDrill {
                guard let band = log.officialBandScore else { continue }
                let displayTitle = parsedName.parentDisplayName ?? log.testName
                let rec = OfficialBandRecord(
                    logId: log.id, practicedDate: log.practicedDate, skill: log.skill,
                    bandScore: band, testName: displayTitle, isAssembled: false,
                    canonicalTestKey: canonKey
                )
                if !canonKey.isEmpty {
                    let gk = GroupKey(skill: log.skill, parentKey: canonKey)
                    upsertCanonical(rec, key: gk)
                    if fullObjectiveDateByKey[gk].map({ log.practicedDate > $0 }) ?? true {
                        fullObjectiveDateByKey[gk] = log.practicedDate
                    }
                } else {
                    unkeyedRecords.append(rec)
                }
                continue
            }

            guard let parentKey = parsedName.parentKey, let parentDisplayName = parsedName.parentDisplayName else { continue }
            let groupKey = GroupKey(skill: log.skill, parentKey: parentKey)
            let maxPart = log.skill == .listening ? 4 : 3
            @inline(__always) func recordPart(_ perf: PartPerformance) {
                groupedParts[groupKey, default: PartSlotGroup()].update(
                    part: perf.part, with: PartCandidate(performance: perf, log: log, displayParent: parentDisplayName)
                )
            }
            var matchedCompact = false
            if let compact, compact.mask != 0 {
                for part in 1...maxPart {
                    if let perf = compact.performance(forPart: part), perf.totalCount > 0 {
                        matchedCompact = true; recordPart(perf)
                    }
                }
            }
            if !matchedCompact, let perf = resolveFallbackPartPerformance(for: log, parsedName: parsedName) {
                recordPart(perf)
            }
        }

        // Assemble objective single-part sets with anti-Frankenstein & deduplication against full mocks
        for (groupKey, slots) in groupedParts {
            guard let completed = slots.complete(for: groupKey.skill),
                  completed.total >= BandCalculator.fullTestMinimumQuestions else { continue }
            if let fullDate = fullObjectiveDateByKey[groupKey] {
                // Only supersede an existing full mock if ALL component parts are strictly newer than the full mock!
                guard completed.earliestDate > fullDate else { continue }
            }
            guard let band = try BandCalculator.fullTestBandScore(
                skill: groupKey.skill, rawScore: completed.raw, totalQuestions: completed.total
            ) else { continue }
            let assembled = OfficialBandRecord(
                logId: completed.latest.log.id, practicedDate: completed.latest.log.practicedDate,
                skill: groupKey.skill, bandScore: band, testName: completed.latest.displayParent,
                isAssembled: true, canonicalTestKey: groupKey.parentKey
            )
            // Replaces any older full mock record for the same (skill, canonicalTestKey) so count is strictly 1
            canonicalRecordsByKey[groupKey] = assembled
        }

        // 2. Writing (pair mock:task1+mock:task2 separately from task1+task2, then deduplicate to 1 per canonicalTestKey)
        for sub in writingSubmissions {
            guard let band = DataDomainUtil.clampedBand(sub.bandOverall) else { continue }
            let isMockHint = sub.canonicalUnitKey.hasPrefix("mock:")
                || CanonicalTestIdentity.isMockWriting(sourceUrl: sub.sourceUrl, captureFingerprint: sub.captureFingerprint)
            let resolved = CanonicalTestIdentity.resolveWriting(
                testName: sub.testName, taskType: sub.taskType, isMockHint: isMockHint,
                sourceUrl: sub.sourceUrl, captureFingerprint: sub.captureFingerprint
            )
            let canonTestKey = !sub.canonicalTestKey.isEmpty ? sub.canonicalTestKey : resolved.canonicalTestKey
            if let canonicalTitle = resolved.canonicalTestTitle, !canonTestKey.isEmpty {
                let candidate = SubjectiveCandidate(
                    id: sub.id, practicedDate: sub.practicedDate, band: band,
                    displayTitle: canonicalTitle, criteriaSum: sub.criteriaSum
                )
                let effectiveTask = resolved.inlineTaskType ?? sub.taskType
                if resolved.isMock {
                    mockWritingGroups[canonTestKey, default: WritingTaskSlotGroup()].update(taskType: effectiveTask, with: candidate)
                } else {
                    practiceWritingGroups[canonTestKey, default: WritingTaskSlotGroup()].update(taskType: effectiveTask, with: candidate)
                }
            } else {
                let rec = OfficialBandRecord(
                    logId: sub.id, practicedDate: sub.practicedDate, skill: .writing,
                    bandScore: band, testName: sub.testName, isAssembled: false,
                    canonicalTestKey: canonTestKey
                )
                if !canonTestKey.isEmpty {
                    upsertCanonical(rec, key: GroupKey(skill: .writing, parentKey: canonTestKey))
                } else {
                    unkeyedRecords.append(rec)
                }
            }
        }

        let allWritingKeys = Set(mockWritingGroups.keys).union(practiceWritingGroups.keys)
        for key in allWritingKeys {
            let mockComplete = mockWritingGroups[key]?.complete()
            let practiceComplete = practiceWritingGroups[key]?.complete()
            let chosen: (band: Double, latest: SubjectiveCandidate)?
            switch (mockComplete, practiceComplete) {
            case let (m?, p?):
                if m.latest.practicedDate != p.latest.practicedDate {
                    chosen = m.latest.practicedDate > p.latest.practicedDate ? m : p
                } else {
                    // Prefer mock set on tie
                    chosen = m
                }
            case let (m?, nil): chosen = m
            case let (nil, p?): chosen = p
            case (nil, nil): chosen = nil
            }
            if let c = chosen {
                canonicalRecordsByKey[GroupKey(skill: .writing, parentKey: key)] = OfficialBandRecord(
                    logId: c.latest.id, practicedDate: c.latest.practicedDate,
                    skill: .writing, bandScore: c.band, testName: c.latest.displayTitle,
                    isAssembled: true, canonicalTestKey: key
                )
            }
        }

        // 3. Speaking (structural part coverage, seasonal partial gating, anti-Frankenstein, deduplication)
        for sess in speakingSessions {
            guard let band = DataDomainUtil.clampedBand(sess.bandOverall) else { continue }
            let resolved = CanonicalTestIdentity.resolveSpeaking(
                topicTitle: sess.topicTitle, partScope: sess.partScope, coveredParts: sess.coveredParts,
                sourceUrl: sess.sourceUrl, captureFingerprint: sess.captureFingerprint
            )
            let canonTestKey = !sess.canonicalTestKey.isEmpty ? sess.canonicalTestKey : resolved.canonicalTestKey
            let slots = resolved.coveredParts
            let isPartial = !slots.isEmpty && slots.count < 3
            if isPartial {
                // Only named multi-part tests assemble across Part 1 + Part 2 + Part 3; partial seasonal drills are gated out of full official band
                if let canonicalTitle = resolved.canonicalTestTitle, !canonTestKey.isEmpty {
                    speakingPartialGroups[canonTestKey, default: SpeakingPartSlotGroup()].update(
                        slots: slots,
                        with: SubjectiveCandidate(id: sess.id, practicedDate: sess.practicedDate, band: band, displayTitle: canonicalTitle)
                    )
                }
                continue
            }
            // Full 3-part mock (or manual un-scoped full-band row with 0 turns and empty partScope)
            let displayTitle = resolved.canonicalTestTitle ?? sess.topicTitle
            let rec = OfficialBandRecord(
                logId: sess.id, practicedDate: sess.practicedDate, skill: .speaking,
                bandScore: band, testName: displayTitle, isAssembled: false,
                canonicalTestKey: canonTestKey
            )
            if !canonTestKey.isEmpty {
                upsertCanonical(rec, key: GroupKey(skill: .speaking, parentKey: canonTestKey))
                if fullSpeakingDateByKey[canonTestKey].map({ sess.practicedDate > $0 }) ?? true {
                    fullSpeakingDateByKey[canonTestKey] = sess.practicedDate
                }
            } else {
                unkeyedRecords.append(rec)
            }
        }

        for (key, slots) in speakingPartialGroups {
            guard let completed = slots.complete() else { continue }
            if let fullDate = fullSpeakingDateByKey[key] {
                guard completed.earliestDate > fullDate else { continue }
            }
            canonicalRecordsByKey[GroupKey(skill: .speaking, parentKey: key)] = OfficialBandRecord(
                logId: completed.latest.id, practicedDate: completed.latest.practicedDate,
                skill: .speaking, bandScore: completed.band, testName: completed.latest.displayTitle,
                isAssembled: true, canonicalTestKey: key
            )
        }

        var combined: [OfficialBandRecord] = []
        combined.reserveCapacity(canonicalRecordsByKey.count + unkeyedRecords.count)
        combined.append(contentsOf: canonicalRecordsByKey.values)
        combined.append(contentsOf: unkeyedRecords)

        @inline(__always) func skillRank(_ s: Skill) -> Int {
            switch s { case .listening: return 0; case .reading: return 1; case .writing: return 2; case .speaking: return 3 }
        }
        @inline(__always) func isBefore(_ lhs: OfficialBandRecord, _ rhs: OfficialBandRecord) -> Bool {
            if lhs.practicedDate != rhs.practicedDate { return lhs.practicedDate < rhs.practicedDate }
            if lhs.skill != rhs.skill { return skillRank(lhs.skill) < skillRank(rhs.skill) }
            return lhs.logId < rhs.logId
        }
        if combined.count > 1, (1..<combined.count).contains(where: { isBefore(combined[$0], combined[$0 - 1]) }) {
            combined.sort(by: isBefore)
        }
        return combined
    }

    private static func resolveFallbackPartPerformance(for log: PracticeLog, parsedName: ParsedObjectiveTestName) -> PartPerformance? {
        let validRange = validPartRange(for: log.skill)
        guard let tp = parsedName.sectionPart, validRange.contains(tp), let raw = log.rawScore else { return nil }
        let total = log.totalQuestions > 0 ? log.totalQuestions : defaultSectionTotal(skill: log.skill, part: tp)
        return PartPerformance(part: tp, correctCount: min(max(raw, 0), total), totalCount: total)
    }

    @inline(__always)
    private static func isLaterAttempt(_ lhs: PracticeLog, than rhs: PracticeLog) -> Bool {
        lhs.practicedDate != rhs.practicedDate ? lhs.practicedDate > rhs.practicedDate : lhs.id > rhs.id
    }
}
