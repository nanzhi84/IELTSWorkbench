import Foundation

internal struct CompactPartCounts: Sendable {
    var p1Correct: Int32 = 0
    var p1Total: Int32 = 0
    var p2Correct: Int32 = 0
    var p2Total: Int32 = 0
    var p3Correct: Int32 = 0
    var p3Total: Int32 = 0
    var p4Correct: Int32 = 0
    var p4Total: Int32 = 0
    var otherTotal: Int32 = 0
    var mask: UInt8 = 0

    @inline(__always) var isEmpty: Bool { mask == 0 && otherTotal == 0 }
    @inline(__always) var totalQuestionsSum: Int { Int(p1Total) + Int(p2Total) + Int(p3Total) + Int(p4Total) + Int(otherTotal) }

    @inline(__always)
    private static func addSlot(_ c: inout Int32, _ t: inout Int32, _ mask: inout UInt8, _ bit: UInt8, _ correct: Int, _ total: Int) {
        c &+= Int32(correct)
        t &+= Int32(total)
        mask |= bit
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
    public let createdAt: String
    public let skill: Skill
    public let bandScore: Double
    public let testName: String
    public let isAssembled: Bool
}

extension BandCalculator {
    public static func roundToHalfBand(_ value: Double) -> Double {
        guard value.isFinite else { return 0.0 }
        return floor(min(max(value, 0.0), 9.0) * 2.0 + 0.5 + 1e-9) / 2.0
    }
}

public enum ObjectiveSetAssembler {
    private struct GroupKey: Hashable {
        let skill: Skill
        let parentKey: String
    }
    private struct PartCandidate {
        let performance: PartPerformance
        let log: PracticeLog
        let displayParent: String
    }
    private struct SubjectiveCandidate {
        let log: PracticeLog
        let band: Double
        let displayTitle: String
    }
    private struct WritingTaskSlotGroup {
        var task1: SubjectiveCandidate?
        var task2: SubjectiveCandidate?

        @inline(__always)
        private static func updateSlot(_ slot: inout SubjectiveCandidate?, with candidate: SubjectiveCandidate) {
            if slot.map({ ObjectiveSetAssembler.isLaterAttempt(candidate.log, than: $0.log) }) ?? true { slot = candidate }
        }

        @inline(__always)
        mutating func update(taskType: WritingTaskType, with candidate: SubjectiveCandidate) {
            switch taskType {
            case .task1: Self.updateSlot(&task1, with: candidate)
            case .task2: Self.updateSlot(&task2, with: candidate)
            }
        }

        @inline(__always)
        func complete() -> (band: Double, latest: SubjectiveCandidate)? {
            guard let t1 = task1, let t2 = task2 else { return nil }
            let latest = ObjectiveSetAssembler.isLaterAttempt(t2.log, than: t1.log) ? t2 : t1
            return (BandCalculator.roundToHalfBand((t1.band + 2.0 * t2.band) / 3.0), latest)
        }
    }
    private struct SpeakingPartSlotGroup {
        var p1: SubjectiveCandidate?
        var p2: SubjectiveCandidate?
        var p3: SubjectiveCandidate?

        @inline(__always)
        private static func updateSlot(_ slot: inout SubjectiveCandidate?, with candidate: SubjectiveCandidate) {
            if slot.map({ ObjectiveSetAssembler.isLaterAttempt(candidate.log, than: $0.log) }) ?? true { slot = candidate }
        }

        @inline(__always)
        mutating func update(slots: Set<Int>, with candidate: SubjectiveCandidate) {
            if slots.contains(1) { Self.updateSlot(&p1, with: candidate) }
            if slots.contains(2) { Self.updateSlot(&p2, with: candidate) }
            if slots.contains(3) { Self.updateSlot(&p3, with: candidate) }
        }

        @inline(__always)
        func complete() -> (band: Double, latest: SubjectiveCandidate)? {
            guard let s1 = p1, let s2 = p2, let s3 = p3 else { return nil }
            var latest = s1
            if ObjectiveSetAssembler.isLaterAttempt(s2.log, than: latest.log) { latest = s2 }
            if ObjectiveSetAssembler.isLaterAttempt(s3.log, than: latest.log) { latest = s3 }
            return (BandCalculator.roundToHalfBand((s1.band + s2.band + s3.band) / 3.0), latest)
        }
    }
    private struct ParseCacheKey: Hashable {
        let raw: String
        let skill: Skill
    }

    private struct PartSlotGroup {
        var p1: PartCandidate?
        var p2: PartCandidate?
        var p3: PartCandidate?
        var p4: PartCandidate?

        @inline(__always)
        private static func updateSlot(_ slot: inout PartCandidate?, with candidate: PartCandidate) {
            if slot.map({ ObjectiveSetAssembler.isLaterAttempt(candidate.log, than: $0.log) }) ?? true { slot = candidate }
        }

        @inline(__always)
        mutating func update(part: Int, with candidate: PartCandidate) {
            switch part {
            case 1: Self.updateSlot(&p1, with: candidate)
            case 2: Self.updateSlot(&p2, with: candidate)
            case 3: Self.updateSlot(&p3, with: candidate)
            case 4: Self.updateSlot(&p4, with: candidate)
            default: break
            }
        }

        @inline(__always)
        func complete(for skill: Skill) -> (raw: Int, total: Int, latest: PartCandidate)? {
            guard let c1 = p1, let c2 = p2, let c3 = p3 else { return nil }
            var raw = c1.performance.correctCount + c2.performance.correctCount + c3.performance.correctCount
            var total = c1.performance.totalCount + c2.performance.totalCount + c3.performance.totalCount
            var latest = c1
            if ObjectiveSetAssembler.isLaterAttempt(c2.log, than: latest.log) { latest = c2 }
            if ObjectiveSetAssembler.isLaterAttempt(c3.log, than: latest.log) { latest = c3 }
            if skill == .listening {
                guard let c4 = p4 else { return nil }
                raw += c4.performance.correctCount
                total += c4.performance.totalCount
                if ObjectiveSetAssembler.isLaterAttempt(c4.log, than: latest.log) { latest = c4 }
            }
            return (raw, total, latest)
        }
    }

    private static let genericFallbackNames: Set<String> = [
        "ielts reading practice", "ielts listening practice",
        "ielts reading", "ielts listening", "阅读套题", "听力套题",
    ]
    private static let englishSectionSuffixRegex = DataDomainUtil.rx(
        #"(?:[\s\-_/·|:—–]*[\(（]\s*(?:passage|part|section|sec\.?|[ps])\s*([1-4])\s*[\)）]"#
            + #"|(?:^|[\s\-_/·|:—–]+|(?<=\d))(?:passage|part|section|sec\.?)\s*([1-4])"#
            + #"|(?:[\s\-_/·|:—–]+|(?<=\d))[ps]\s*([1-4]))$"#,
        [.caseInsensitive]
    )
    private static let chineseSectionSuffixRegex = DataDomainUtil.rx(
        #"(?:[\s\-_/·|:—–]*[\(（]\s*第\s*([1-4一二三四])\s*(?:篇|部分|节)\s*[\)）]|(?:^|[\s\-_/·|:—–]+|(?<=\d))第\s*([1-4一二三四])\s*(?:篇|部分|节))$"#
    )
    private static let trailingSkillWordRegex = DataDomainUtil.rx(
        #"(?:[\s\-_/·|:—–]+(?:reading|listening|阅读|听力)|(?<=[\d\)）])(?:阅读|听力))$"#,
        [.caseInsensitive]
    )
    private static let prefixedTestRegex = DataDomainUtil.rx(#"^(.+?)[\s\-_/·|—–]+(?:test|t)\s*(\d+)$"#, [.caseInsensitive])
    private static let compactCambridgeTestRegex = DataDomainUtil.rx(
        #"^((?:剑桥(?:雅思)?|剑雅|剑|cambridge(?:\s+ielts)?|c)\s*\d+)(?:test|t)\s*(\d+)$"#,
        [.caseInsensitive]
    )
    private static let numberedSetRegex = DataDomainUtil.rx(
        #"^(?:.+[\s\-_/·|—–]+)?(?:set|paper|exam|mock)\s*\d+$|^(?:.+[\s\-_/·|—–]*)?(?:模考|套题?)\s*\d+$|^(?:.+[\s\-_/·|—–]*)?第\s*\d+\s*套$"#,
        [.caseInsensitive]
    )
    private static let compactPrefixNumberRegex = DataDomainUtil.rx(#"^(剑桥(?:雅思)?|剑雅|剑|c)\s*0*(\d+)\b"#, [.caseInsensitive])
    private static let trailingNumberedSetKeyRegex = DataDomainUtil.rx(#"(set|paper|exam|mock|模考|套题?)\s*0*(\d+)$"#, [.caseInsensitive])
    private static let chineseOrdinalSetKeyRegex = DataDomainUtil.rx(#"第\s*0*(\d+)\s*套$"#)
    private static let separatorRunRegex = DataDomainUtil.rx(#"[-_/·|—–]+"#)
    private static let separatorTrimSet = CharacterSet(charactersIn: " \t\n\r-_/·|:：—–")

    private static let parseCacheLock = UnfairLock()
    private static var parseCache: [ParseCacheKey: ParsedObjectiveTestName] = [:]
    private static let maxParseCacheEntries = 512

    public static func clearParseCache() {
        parseCacheLock.withLock { parseCache.removeAll(keepingCapacity: true) }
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
        if let cached = parseCacheLock.withLock({ parseCache[cacheKey] }) { return cached }
        let parsed = computeParsedTestName(raw, skill: skill)
        parseCacheLock.withLock {
            if parseCache.count >= maxParseCacheEntries { parseCache.removeAll(keepingCapacity: true) }
            parseCache[cacheKey] = parsed
        }
        return parsed
    }

    private static func computeParsedTestName(_ raw: String, skill: Skill) -> ParsedObjectiveTestName {
        if let fast = fastParseCambridgeTestName(raw, skill: skill) { return fast }

        let validRange = validPartRange(for: skill)
        var working = DataDomainUtil.collapseWhitespace(raw)
        guard !working.isEmpty else {
            return ParsedObjectiveTestName(parentKey: nil, parentDisplayName: nil, sectionPart: nil)
        }

        var parsedPart: Int?
        working = stripTrailingSkillWord(trimSeparators(working))
        if let v = working.unicodeScalars.last?.value, ((v >= 49 && v <= 52) || v == 41 || v == 0xFF09),
           let (stripped, part) = stripTrailingSectionSuffix(working, regex: englishSectionSuffixRegex, validRange: validRange)
        {
            working = stripped
            parsedPart = part
        } else if working.contains("第"),
                  let (stripped, part) = stripTrailingSectionSuffix(working, regex: chineseSectionSuffixRegex, validRange: validRange)
        {
            working = stripped
            parsedPart = part
        }
        working = stripTrailingSkillWord(trimSeparators(working))

        let candidate = DataDomainUtil.collapseWhitespace(trimSeparators(working))
        guard !candidate.isEmpty, !genericFallbackNames.contains(candidate.lowercased()) else {
            return ParsedObjectiveTestName(parentKey: nil, parentDisplayName: nil, sectionPart: parsedPart)
        }

        if let (prefix, rawTestNum) = extractPrefixedTest(from: candidate) {
            let cleanPrefix = DataDomainUtil.collapseWhitespace(trimSeparators(prefix))
            guard cleanPrefix.unicodeScalars.contains(where: {
                CharacterSet.alphanumerics.contains($0) || (0x4E00...0x9FFF).contains($0.value)
            }) else {
                return ParsedObjectiveTestName(parentKey: nil, parentDisplayName: nil, sectionPart: parsedPart)
            }
            let num = Int(rawTestNum).map(String.init) ?? rawTestNum
            return ParsedObjectiveTestName(
                parentKey: "\(normalizeKeySegment(cleanPrefix)) test \(num)",
                parentDisplayName: "\(cleanPrefix) Test \(num)", sectionPart: parsedPart
            )
        }

        if let v = candidate.unicodeScalars.last?.value, ((v >= 48 && v <= 57) || v == 0x5957),
           DataDomainUtil.firstMatch(numberedSetRegex, in: candidate) != nil
        {
            return ParsedObjectiveTestName(
                parentKey: normalizeKeySegment(candidate), parentDisplayName: candidate, sectionPart: parsedPart
            )
        }
        return ParsedObjectiveTestName(parentKey: nil, parentDisplayName: nil, sectionPart: parsedPart)
    }

    private static func fastParseCambridgeTestName(_ raw: String, skill: Skill) -> ParsedObjectiveTestName? {
        let validRange = validPartRange(for: skill)
        var rawCopy = raw
        return rawCopy.withUTF8 { bytes -> ParsedObjectiveTestName? in
            let n = bytes.count
            guard n >= 5 else { return nil }
            var i = 0
            var end = n
            while i < end && bytes[i] == 0x20 { i += 1 }
            while end > i && bytes[end - 1] == 0x20 { end -= 1 }
            guard i < end else { return nil }

            @inline(__always) func skipSpaces() { while i < end && bytes[i] == 0x20 { i += 1 } }
            @inline(__always) func readUpTo3Digits() -> (value: Int, start: Int)? {
                let start = i
                var value = 0
                while i < end && DataDomainUtil.isASCIIDigit(bytes[i]) {
                    value = value * 10 + Int(bytes[i] - 0x30)
                    i += 1
                    if i - start > 3 { return nil }
                }
                return i > start ? (value, start) : nil
            }

            let prefixTag: String
            var rejectLeadingZero = false
            let prefixStart = i
            if end - i >= 3 && bytes[i] == 0xE5 && bytes[i + 1] == 0x89 && bytes[i + 2] == 0x91 {
                i += 3
                let hasYa = end - i >= 3 && bytes[i] == 0xE9 && bytes[i + 1] == 0x9B && bytes[i + 2] == 0x85
                if hasYa { i += 3 }
                prefixTag = hasYa ? "剑雅" : "剑"
            } else if (bytes[i] | 0x20) == 0x63 {
                if end - i >= 9 && DataDomainUtil.matchASCIIWord(bytes, at: i, lower: "cambridge") {
                    i += 9
                    guard i + 1 < end && bytes[i] == 0x20 && bytes[i + 1] != 0x20 else { return nil }
                    i += 1
                    prefixTag = "cambridge "
                    rejectLeadingZero = true
                } else {
                    i += 1
                    prefixTag = "c"
                }
            } else { return nil }

            guard let book = readUpTo3Digits(), !(rejectLeadingZero && bytes[book.start] == 0x30) else { return nil }
            let prefixEnd = i
            guard i < end && bytes[i] == 0x20 else { return nil }
            skipSpaces()
            guard end - i >= 4 && DataDomainUtil.matchASCIIWord(bytes, at: i, lower: "test") else { return nil }
            i += 4
            skipSpaces()
            guard let test = readUpTo3Digits() else { return nil }

            var sectionPart: Int? = nil
            if i < end {
                guard bytes[i] == 0x20 else { return nil }
                skipSpaces()
                if end - i >= 4 && DataDomainUtil.matchASCIIWord(bytes, at: i, lower: "part") { i += 4 }
                else if end - i >= 7 && DataDomainUtil.matchASCIIWord(bytes, at: i, lower: "passage") { i += 7 }
                else { return nil }
                skipSpaces()
                guard i + 1 == end, bytes[i] >= 0x31 && bytes[i] <= 0x34 else { return nil }
                let part = Int(bytes[i] - 0x30)
                guard validRange.contains(part) else { return nil }
                sectionPart = part
            }

            let cleanPrefix = String(decoding: UnsafeBufferPointer(rebasing: bytes[prefixStart..<prefixEnd]), as: UTF8.self)
            return ParsedObjectiveTestName(
                parentKey: "\(prefixTag)\(book.value) test \(test.value)",
                parentDisplayName: "\(cleanPrefix) Test \(test.value)", sectionPart: sectionPart
            )
        }
    }

    internal static func resolveOfficialRecords(
        logs: [PracticeLog], compactItemParts: CompactItemPartsTable,
        speakingPartScopes: [Int64: String] = [:], writingTaskTypes: [Int64: WritingTaskType] = [:]
    ) throws -> [OfficialBandRecord] {
        var directRecords: [OfficialBandRecord] = []
        directRecords.reserveCapacity(logs.count)
        var fullObjectiveLogs: [(skill: Skill, testName: String, practicedDate: String)] = []
        var groupedParts = [GroupKey: PartSlotGroup](minimumCapacity: min(logs.count, 64))
        var groupedWriting: [String: WritingTaskSlotGroup] = [:]
        var fullWritingMaxDateByKey: [String: String] = [:]
        var groupedSpeaking: [String: SpeakingPartSlotGroup] = [:]
        var fullSpeakingMaxDateByKey: [String: String] = [:]
        var localParseCache = [ParseCacheKey: ParsedObjectiveTestName](minimumCapacity: min(logs.count, 128))
        var newlyParsed: [(ParseCacheKey, ParsedObjectiveTestName)] = []

        @inline(__always)
        func resolveName(_ raw: String, skill: Skill) -> ParsedObjectiveTestName {
            let key = ParseCacheKey(raw: raw, skill: skill)
            if let local = localParseCache[key] { return local }
            let resolved: ParsedObjectiveTestName
            if let fast = fastParseCambridgeTestName(raw, skill: skill) {
                resolved = fast
            } else if let globalHit = parseCacheLock.withLock({ parseCache[key] }) {
                resolved = globalHit
            } else {
                resolved = computeParsedTestName(raw, skill: skill)
                newlyParsed.append((key, resolved))
            }
            localParseCache[key] = resolved
            return resolved
        }

        for log in logs {
            if log.skill == .writing {
                guard let band = log.officialBandScore else { continue }
                let parsed = ReviewRecordHierarchy.parseTestIdentity(from: log.testName, allowWritingTaskStrip: true)
                let resolvedTask = parsed.inlineTaskType ?? log.writingSubmissionId.flatMap { writingTaskTypes[$0] }
                if let canonicalTest = parsed.canonicalTestTitle {
                    let key = canonicalTest.lowercased()
                    if let taskType = resolvedTask {
                        groupedWriting[key, default: WritingTaskSlotGroup()].update(
                            taskType: taskType,
                            with: SubjectiveCandidate(log: log, band: band, displayTitle: canonicalTest)
                        )
                        continue
                    }
                    if fullWritingMaxDateByKey[key].map({ log.practicedDate > $0 }) ?? true {
                        fullWritingMaxDateByKey[key] = log.practicedDate
                    }
                }
                directRecords.append(OfficialBandRecord(
                    logId: log.id, practicedDate: log.practicedDate, createdAt: log.createdAt,
                    skill: .writing, bandScore: band, testName: log.testName, isAssembled: false
                ))
                continue
            }

            if log.skill == .speaking {
                guard let band = log.officialBandScore else { continue }
                let scope = log.speakingSessionId.flatMap { speakingPartScopes[$0] } ?? ""
                let parsed = ReviewRecordHierarchy.parseSpeakingIdentity(topicTitle: log.testName, partScope: scope)
                if let canonicalTest = parsed.canonicalTestTitle {
                    let key = canonicalTest.lowercased()
                    if parsed.isPartialTest {
                        groupedSpeaking[key, default: SpeakingPartSlotGroup()].update(
                            slots: parsed.partSlots,
                            with: SubjectiveCandidate(log: log, band: band, displayTitle: canonicalTest)
                        )
                        continue
                    }
                    if fullSpeakingMaxDateByKey[key].map({ log.practicedDate > $0 }) ?? true {
                        fullSpeakingMaxDateByKey[key] = log.practicedDate
                    }
                }
                directRecords.append(OfficialBandRecord(
                    logId: log.id, practicedDate: log.practicedDate, createdAt: log.createdAt,
                    skill: .speaking, bandScore: band, testName: log.testName, isAssembled: false
                ))
                continue
            }

            if !log.isSingleSectionDrill {
                guard let band = log.officialBandScore else { continue }
                directRecords.append(OfficialBandRecord(
                    logId: log.id, practicedDate: log.practicedDate, createdAt: log.createdAt,
                    skill: log.skill, bandScore: band, testName: log.testName, isAssembled: false
                ))
                fullObjectiveLogs.append((log.skill, log.testName, log.practicedDate))
                continue
            }

            let parsedName = resolveName(log.testName, skill: log.skill)
            guard let parentKey = parsedName.parentKey, let parentDisplayName = parsedName.parentDisplayName else { continue }
            let groupKey = GroupKey(skill: log.skill, parentKey: parentKey)
            let maxPart = log.skill == .listening ? 4 : 3
            @inline(__always) func recordPart(_ perf: PartPerformance) {
                groupedParts[groupKey, default: PartSlotGroup()].update(
                    part: perf.part, with: PartCandidate(performance: perf, log: log, displayParent: parentDisplayName)
                )
            }
            var matchedCompact = false
            if let compact = compactItemParts.counts(forLogId: log.id), compact.mask != 0 {
                for part in 1...maxPart {
                    if let perf = compact.performance(forPart: part), perf.totalCount > 0 {
                        matchedCompact = true
                        recordPart(perf)
                    }
                }
            }
            if !matchedCompact {
                for perf in resolvePartPerformances(for: log, parsedName: parsedName) { recordPart(perf) }
            }
        }

        var fullTestMaxDateByGroup: [GroupKey: String] = [:]
        var fullTestMapBuilt = false
        var combined = directRecords
        let extraCapacity = groupedParts.count + groupedWriting.count + groupedSpeaking.count
        if extraCapacity > 0 {
            combined.reserveCapacity(directRecords.count + extraCapacity)
        }
        if !groupedParts.isEmpty {
            for (groupKey, slots) in groupedParts {
                guard let completed = slots.complete(for: groupKey.skill),
                      completed.total >= BandCalculator.fullTestMinimumQuestions
                else { continue }
                if !fullTestMapBuilt && !fullObjectiveLogs.isEmpty {
                    fullTestMapBuilt = true
                    fullTestMaxDateByGroup.reserveCapacity(fullObjectiveLogs.count)
                    for item in fullObjectiveLogs {
                        if let pk = resolveName(item.testName, skill: item.skill).parentKey {
                            let fk = GroupKey(skill: item.skill, parentKey: pk)
                            if fullTestMaxDateByGroup[fk].map({ item.practicedDate > $0 }) ?? true {
                                fullTestMaxDateByGroup[fk] = item.practicedDate
                            }
                        }
                    }
                }
                if let existing = fullTestMaxDateByGroup[groupKey], existing >= completed.latest.log.practicedDate { continue }
                guard let band = try BandCalculator.fullTestBandScore(
                    skill: groupKey.skill, rawScore: completed.raw, totalQuestions: completed.total
                ) else { continue }
                combined.append(OfficialBandRecord(
                    logId: completed.latest.log.id, practicedDate: completed.latest.log.practicedDate,
                    createdAt: completed.latest.log.createdAt, skill: groupKey.skill, bandScore: band,
                    testName: completed.latest.displayParent, isAssembled: true
                ))
            }
        }

        if !groupedWriting.isEmpty {
            for (key, slots) in groupedWriting {
                guard let completed = slots.complete() else { continue }
                if let existing = fullWritingMaxDateByKey[key], existing >= completed.latest.log.practicedDate { continue }
                combined.append(OfficialBandRecord(
                    logId: completed.latest.log.id, practicedDate: completed.latest.log.practicedDate,
                    createdAt: completed.latest.log.createdAt, skill: .writing, bandScore: completed.band,
                    testName: completed.latest.displayTitle, isAssembled: true
                ))
            }
        }

        if !groupedSpeaking.isEmpty {
            for (key, slots) in groupedSpeaking {
                guard let completed = slots.complete() else { continue }
                if let existing = fullSpeakingMaxDateByKey[key], existing >= completed.latest.log.practicedDate { continue }
                combined.append(OfficialBandRecord(
                    logId: completed.latest.log.id, practicedDate: completed.latest.log.practicedDate,
                    createdAt: completed.latest.log.createdAt, skill: .speaking, bandScore: completed.band,
                    testName: completed.latest.displayTitle, isAssembled: true
                ))
            }
        }

        if !newlyParsed.isEmpty {
            parseCacheLock.withLock {
                if parseCache.count + newlyParsed.count >= maxParseCacheEntries { parseCache.removeAll(keepingCapacity: true) }
                for (k, v) in newlyParsed { parseCache[k] = v }
            }
        }

        @inline(__always) func isBefore(_ lhs: OfficialBandRecord, _ rhs: OfficialBandRecord) -> Bool {
            lhs.practicedDate != rhs.practicedDate ? lhs.practicedDate < rhs.practicedDate
                : (lhs.createdAt != rhs.createdAt ? lhs.createdAt < rhs.createdAt : lhs.logId < rhs.logId)
        }
        if combined.count > 1, (1..<combined.count).contains(where: { isBefore(combined[$0], combined[$0 - 1]) }) {
            combined.sort(by: isBefore)
        }
        return combined
    }

    private static func resolvePartPerformances(for log: PracticeLog, parsedName: ParsedObjectiveTestName) -> [PartPerformance] {
        let validRange = validPartRange(for: log.skill)
        let breakdown = log.partBreakdown
        func singlePart(_ part: Int, score: Int) -> [PartPerformance] {
            let total = log.totalQuestions > 0 ? log.totalQuestions : defaultSectionTotal(skill: log.skill, part: part)
            return [PartPerformance(part: part, correctCount: min(max(score, 0), total), totalCount: total)]
        }
        func multiParts(_ parts: [Int]) -> [PartPerformance] {
            if parts.count == 1, let only = parts.first { return singlePart(only, score: breakdown["p\(only)"] ?? log.rawScore ?? 0) }
            return parts.map { part in
                let total = defaultSectionTotal(skill: log.skill, part: part)
                return PartPerformance(part: part, correctCount: min(max(breakdown["p\(part)"] ?? 0, 0), total), totalCount: total)
            }
        }
        let present = validRange.filter { breakdown["p\($0)"] != nil }
        if !present.isEmpty {
            guard present.count == validRange.count else { return multiParts(present) }
            if let tp = parsedName.sectionPart, validRange.contains(tp) {
                return singlePart(tp, score: breakdown["p\(tp)"] ?? log.rawScore ?? 0)
            }
            let nonZero = present.filter { (breakdown["p\($0)"] ?? 0) > 0 }
            return (!nonZero.isEmpty && nonZero.count < validRange.count) ? multiParts(nonZero) : []
        }
        if let tp = parsedName.sectionPart, validRange.contains(tp), let raw = log.rawScore { return singlePart(tp, score: raw) }
        return []
    }

    @inline(__always)
    private static func isLaterAttempt(_ lhs: PracticeLog, than rhs: PracticeLog) -> Bool {
        lhs.practicedDate != rhs.practicedDate ? lhs.practicedDate > rhs.practicedDate
            : (lhs.createdAt != rhs.createdAt ? lhs.createdAt > rhs.createdAt : lhs.id > rhs.id)
    }

    private static func stripTrailingSectionSuffix(
        _ text: String, regex: NSRegularExpression?, validRange: ClosedRange<Int>
    ) -> (String, Int)? {
        guard let match = DataDomainUtil.firstMatch(regex, in: text), let fullRange = Range(match.range, in: text) else { return nil }
        let cnMap = ["一": 1, "二": 2, "三": 3, "四": 4]
        for idx in 1..<match.numberOfRanges {
            if let tok = DataDomainUtil.capture(match, idx, in: text, trimmed: true),
               let part = cnMap[tok] ?? Int(tok), validRange.contains(part)
            { return (String(text[..<fullRange.lowerBound]), part) }
        }
        return nil
    }

    private static func extractPrefixedTest(from text: String) -> (String, String)? {
        guard let lastByte = text.utf8.last, DataDomainUtil.isASCIIDigit(lastByte),
              text.utf8.contains(where: { $0 == 116 || $0 == 84 })
        else { return nil }
        for regex in [prefixedTestRegex, compactCambridgeTestRegex] {
            if let m = DataDomainUtil.firstMatch(regex, in: text),
               let p1 = DataDomainUtil.capture(m, 1, in: text), let p2 = DataDomainUtil.capture(m, 2, in: text)
            { return (p1, p2) }
        }
        return nil
    }

    private static func stripTrailingSkillWord(_ text: String) -> String {
        guard let v = text.unicodeScalars.last?.value, v == 103 || v == 71 || v == 0x8BFB || v == 0x529B,
              let match = DataDomainUtil.firstMatch(trailingSkillWordRegex, in: text),
              let swiftRange = Range(match.range, in: text)
        else { return text }
        let withoutSkill = trimSeparators(String(text[..<swiftRange.lowerBound]))
        return withoutSkill.isEmpty ? text : withoutSkill
    }

    private static func normalizeKeySegment(_ text: String) -> String {
        let lower = text.lowercased()
        let needsSep = lower.unicodeScalars.contains {
            let v = $0.value
            return v == 45 || v == 95 || v == 47 || v == 124 || v == 0x00B7 || v == 0x2014 || v == 0x2013
        }
        var collapsed = DataDomainUtil.collapseWhitespace(
            needsSep ? DataDomainUtil.replaceMatches(separatorRunRegex, in: lower, with: " ") : lower
        )
        if let first = collapsed.unicodeScalars.first?.value, first == 99 || first == 0x5251 {
            collapsed = DataDomainUtil.replaceMatches(compactPrefixNumberRegex, in: collapsed, with: "$1$2")
        }
        if let lastByte = collapsed.utf8.last, DataDomainUtil.isASCIIDigit(lastByte) {
            collapsed = DataDomainUtil.replaceMatches(trailingNumberedSetKeyRegex, in: collapsed, with: "$1 $2")
        }
        if collapsed.unicodeScalars.last?.value == 0x5957 {
            collapsed = DataDomainUtil.replaceMatches(chineseOrdinalSetKeyRegex, in: collapsed, with: "第$1套")
        }
        return DataDomainUtil.collapseWhitespace(collapsed)
    }

    private static func trimSeparators(_ text: String) -> String {
        guard let first = text.unicodeScalars.first, let last = text.unicodeScalars.last,
              separatorTrimSet.contains(first) || separatorTrimSet.contains(last)
        else { return text }
        return text.trimmingCharacters(in: separatorTrimSet)
    }
}
