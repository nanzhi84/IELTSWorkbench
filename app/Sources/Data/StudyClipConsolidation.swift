import Foundation
import os

public enum StudyClipSourceOrganizer {
    public static let unclassifiedDisplayName = "未归类来源"
    private static let suiteAndSectionRegex = DataDomainUtil.rx(#"(?i)^(.*?)(?:^|\s+)(?:模考\s*·\s*)?(Part|Passage|Section|Task)\s*(\d+)\s*$"#)
    private static let suiteMockSuffixRegex = DataDomainUtil.rx(#"^(.*?)(?:^|\s+)(?:模考|全套)\s*$"#)

    public static func formatDisplayName(for rawSourceTest: String) -> String {
        guard let trimmed = DataDomainUtil.nonEmpty(rawSourceTest) else { return unclassifiedDisplayName }
        let parsed = CanonicalTestIdentity.parseTestHeader(from: trimmed, skill: nil, allowWritingTaskStrip: true)
        if let testTitle = parsed.canonicalTestTitle {
            if let task = parsed.inlineTaskType {
                let isMock = trimmed.contains("模考 ·") || trimmed.contains("模考·")
                let label = isMock ? "\(CanonicalTestIdentity.mockDisplayLabel) · \(task.displayName)" : task.displayName
                return "\(testTitle) \(label)"
            }
            if let part = parsed.sectionPart {
                let lower = trimmed.lowercased()
                let word = lower.contains("passage") ? "Passage" : "Part"
                if let sub = parsed.subtitle, !sub.isEmpty {
                    return "\(testTitle) \(word) \(part) · \(sub)"
                }
                return "\(testTitle) \(word) \(part)"
            }
            if parsed.isMock {
                return "\(testTitle) \(CanonicalTestIdentity.mockDisplayLabel)"
            }
            return testTitle
        }
        return trimmed
    }

    public static func buildSkillSourceGroups(from rawBuckets: [ClipSourceBucket]) -> [ClipSkillSourceGroup] {
        let bySkill = Dictionary(grouping: rawBuckets.filter { $0.count > 0 }, by: \.skill)
        return Skill.allCases.compactMap { skill in
            guard let raw = bySkill[skill], !raw.isEmpty else { return nil }
            let sorted = sortSourceBuckets(raw)
            return ClipSkillSourceGroup(skill: skill, totalCount: sorted.reduce(0) { $0 + $1.count }, sources: sorted)
        }
    }

    private static func sortSourceBuckets(_ rawBuckets: [ClipSourceBucket]) -> [ClipSourceBucket] {
        var classified: [ClipSourceBucket] = []
        var unclassified: [ClipSourceBucket] = []
        for b in rawBuckets {
            if b.isUnclassified || DataDomainUtil.isBlank(b.sourceTest) { unclassified.append(b) } else { classified.append(b) }
        }
        var suiteBuckets: [String: [(bucket: ClipSourceBucket, rank: Int?, num: Int?)]] = [:]
        var suiteLatest: [String: String] = [:]
        for b in classified {
            let meta = parseSuiteAndSection(from: b.displayName)
            suiteBuckets[meta.suiteKey, default: []].append((b, meta.rank, meta.num))
            if b.latestCreatedAt > (suiteLatest[meta.suiteKey] ?? "") { suiteLatest[meta.suiteKey] = b.latestCreatedAt }
        }
        let sortedKeys = suiteBuckets.keys.sorted { l, r in
            let (ll, rl) = (suiteLatest[l] ?? "", suiteLatest[r] ?? "")
            return ll != rl ? ll > rl : fastNaturalLessThan(l, r)
        }
        var ordered: [ClipSourceBucket] = []
        for key in sortedKeys {
            guard let items = suiteBuckets[key] else { continue }
            let sorted = items.sorted { l, r in
                switch (l.rank, l.num, r.rank, r.num) {
                case let (lr?, ln?, rr?, rn?):
                    if lr != rr { return lr < rr }
                    if ln != rn { return ln < rn }
                case (_?, _?, nil, _): return true
                case (nil, _, _?, _?): return false
                default:
                    if l.bucket.latestCreatedAt != r.bucket.latestCreatedAt { return l.bucket.latestCreatedAt > r.bucket.latestCreatedAt }
                }
                return fastNaturalLessThan(l.bucket.displayName, r.bucket.displayName)
            }
            ordered.append(contentsOf: sorted.map(\.bucket))
        }
        return ordered + unclassified
    }

    private static func fastNaturalLessThan(_ lhs: String, _ rhs: String) -> Bool {
        var (lCopy, rCopy) = (lhs, rhs)
        @inline(__always) func readNum(_ buf: UnsafeBufferPointer<UInt8>, _ idx: inout Int) -> (UInt64, Int)? {
            var val: UInt64 = 0
            let start = idx
            while idx < buf.count && DataDomainUtil.isASCIIDigit(buf[idx]) {
                if idx - start > 18 { return nil }
                val = val * 10 + UInt64(buf[idx] - 0x30)
                idx += 1
            }
            return (val, idx - start)
        }
        let res: Int8? = lCopy.withUTF8 { lBuf in
            rCopy.withUTF8 { rBuf in
                let (ln, rn) = (lBuf.count, rBuf.count)
                var (i, j) = (0, 0)
                while i < ln && j < rn {
                    let (a, b) = (lBuf[i], rBuf[j])
                    let (aDig, bDig) = (DataDomainUtil.isASCIIDigit(a), DataDomainUtil.isASCIIDigit(b))
                    if a == b && !aDig {
                        i += 1
                        j += 1
                        continue
                    }
                    if aDig && bDig {
                        guard let (aVal, aLen) = readNum(lBuf, &i), let (bVal, bLen) = readNum(rBuf, &j) else { return nil }
                        if aVal != bVal { return aVal < bVal ? -1 : 1 }
                        if aLen != bLen { return nil }
                        continue
                    }
                    guard a < 0x80 && b < 0x80 else { return nil }
                    let (la, lb) = (DataDomainUtil.lowerASCII(a), DataDomainUtil.lowerASCII(b))
                    guard (DataDomainUtil.isASCIIAlnum(la) || la == 0x20) && (DataDomainUtil.isASCIIAlnum(lb) || lb == 0x20) else {
                        return nil
                    }
                    if la != lb { return la < lb ? -1 : 1 }
                    if a != b { return nil }
                    i += 1
                    j += 1
                }
                return i == ln && j == rn ? 0 : (i == ln ? -1 : 1)
            }
        }
        return res.map { $0 < 0 } ?? (lhs.localizedStandardCompare(rhs) == .orderedAscending)
    }

    private static let sectionKindSpecs: [(word: StaticString, key: String, rank: Int, bare: String)] = [
        ("part", "part", 1, "__bare_part__"), ("passage", "passage", 2, "__bare_passage__"),
        ("section", "section", 3, "__bare_section__"), ("task", "task", 4, "__bare_task__"),
    ]

    private static func parseSuiteAndSection(from displayName: String) -> (suiteKey: String, rank: Int?, num: Int?) {
        let trimmed = displayName.trimmed
        if let m = DataDomainUtil.firstMatch(suiteMockSuffixRegex, in: trimmed),
           let prefix = DataDomainUtil.capture(m, 1, in: trimmed, trimmed: true), !prefix.isEmpty
        {
            return (prefix.lowercased(), 0, 0)
        }
        if let fast = fastParseSuiteAndSection(trimmed) { return fast }
        let mayEndDigit = trimmed.unicodeScalars.last.map {
            let v = $0.value
            return (0x30...0x39).contains(v)
                || (v >= 0x0660 && !(0x4E00...0x9FFF).contains(v) && !(0x3000...0x303F).contains(v) && !(0xFF00...0xFF0F).contains(v))
        } ?? false
        if mayEndDigit, let m = DataDomainUtil.firstMatch(suiteAndSectionRegex, in: trimmed),
           let prefix = DataDomainUtil.capture(m, 1, in: trimmed, trimmed: true),
           let kindRaw = DataDomainUtil.capture(m, 2, in: trimmed),
           let num = DataDomainUtil.capture(m, 3, in: trimmed).flatMap(Int.init)
        {
            let kind = kindRaw.lowercased()
            let spec = sectionKindSpecs.first { $0.key == kind }
            return (prefix.isEmpty ? (spec?.bare ?? "__bare_\(kind)__") : prefix.lowercased(), spec?.rank ?? 9, num)
        }
        let parsed = CanonicalTestIdentity.parseTestHeader(from: trimmed, skill: nil, allowWritingTaskStrip: true)
        if let testTitle = parsed.canonicalTestTitle {
            return (testTitle.lowercased(), parsed.sectionPart != nil ? 1 : 0, parsed.sectionPart ?? 0)
        }
        return ("topic::\(trimmed.lowercased())", nil, nil)
    }

    private static func fastParseSuiteAndSection(_ trimmed: String) -> (suiteKey: String, rank: Int?, num: Int?)? {
        guard !trimmed.isEmpty else { return nil }
        var copy = trimmed
        let parsed: (prefixEnd: Int, rank: Int, bare: String, num: Int)? = copy.withUTF8 { buf in
            let n = buf.count
            guard n >= 5 else { return nil }
            var i = n - 1
            guard DataDomainUtil.isASCIIDigit(buf[i]) else { return nil }
            while i >= 0 && DataDomainUtil.isASCIIDigit(buf[i]) { i -= 1 }
            let numStart = i + 1
            guard n - numStart <= 9, let num = DataDomainUtil.parseASCIIInt(buf, start: numStart, length: n - numStart) else { return nil }
            while i >= 0 && (buf[i] == 0x20 || buf[i] == 0x09) { i -= 1 }
            guard i >= 3 else { return nil }
            let wordEnd = i + 1
            guard let m = sectionKindSpecs.first(where: {
                let len = $0.word.utf8CodeUnitCount
                return wordEnd >= len && DataDomainUtil.matchASCIIWord(buf, at: wordEnd - len, lower: $0.word)
            }) else { return nil }
            let wordStart = wordEnd - m.word.utf8CodeUnitCount
            if wordStart == 0 { return (0, m.rank, m.bare, num) }
            guard DataDomainUtil.isASCIIWhitespace(buf[wordStart - 1]) else { return nil }
            var pEnd = wordStart - 1
            while pEnd > 0 && (buf[pEnd - 1] == 0x20 || buf[pEnd - 1] == 0x09) { pEnd -= 1 }
            return (pEnd, m.rank, m.bare, num)
        }
        guard let p = parsed else { return nil }
        if p.prefixEnd == 0 { return (p.bare, p.rank, p.num) }
        let prefix = trimmed[..<trimmed.utf8.index(trimmed.startIndex, offsetBy: p.prefixEnd)].trimmed
        return (prefix.isEmpty ? p.bare : prefix.lowercased(), p.rank, p.num)
    }
}

public enum ConsolidationMode: String, Codable, CaseIterable, Identifiable, Hashable, Sendable {
    case audioDictation = "audio_dictation"
    case contextCloze = "context_cloze"
    case cueToExpression = "cue_to_expression"
    case sentenceRecall = "sentence_recall"

    public var id: String { rawValue }
    public var requiresTyping: Bool { self != .sentenceRecall }
    public var displayName: String {
        switch self {
        case .audioDictation: return "听音听写"
        case .contextCloze: return "语境完形"
        case .cueToExpression: return "以意召词"
        case .sentenceRecall: return "句意回想"
        }
    }
}

public struct ClozePrompt: Codable, Hashable, Sendable {
    public let before: String
    public let blankLength: Int
    public let after: String
    public let cleanedSentence: String

    private enum CodingKeys: String, CodingKey {
        case before, after
        case blankLength = "blank_length"
        case cleanedSentence = "cleaned_sentence"
    }
}

public enum DiffSegmentKind: String, Codable, Hashable, Sendable { case matched, wrong, missing, extra }

public struct AnswerDiffSegment: Codable, Hashable, Sendable {
    public let text: String
    public let kind: DiffSegmentKind
}

public struct TypedAnswerEvaluation: Codable, Hashable, Sendable {
    public let isCorrect: Bool
    public let normalizedInput: String
    public let normalizedExpected: String
    public let diffSegments: [AnswerDiffSegment]

    private enum CodingKeys: String, CodingKey {
        case isCorrect = "is_correct"
        case normalizedInput = "normalized_input"
        case normalizedExpected = "normalized_expected"
        case diffSegments = "diff_segments"
    }
}

public struct SprintQueueItem: Codable, Identifiable, Hashable, Sendable {
    public var id: Int64 { clip.id }
    public let clip: StudyClip
    public let isLongTermSpotCheck: Bool
    public let isEarlyCooldownPractice: Bool

    public init(clip: StudyClip, isLongTermSpotCheck: Bool = false, isEarlyCooldownPractice: Bool = false) {
        self.clip = clip
        self.isLongTermSpotCheck = isLongTermSpotCheck
        self.isEarlyCooldownPractice = isEarlyCooldownPractice
    }

    private enum CodingKeys: String, CodingKey {
        case clip
        case isLongTermSpotCheck = "is_long_term_spot_check"
        case isEarlyCooldownPractice = "is_early_cooldown_practice"
    }
}

public struct ConsolidationSprintQueue: Codable, Hashable, Sendable {
    public let items: [SprintQueueItem]
    public let coolingDownCount: Int
    public let earliestNextReadyDays: Int?
    public let eligibleSpotCheckCount: Int
    public let readyUnmasteredCount: Int

    public init(
        items: [SprintQueueItem], coolingDownCount: Int, earliestNextReadyDays: Int?,
        eligibleSpotCheckCount: Int = 0, readyUnmasteredCount: Int = 0
    ) {
        self.items = items
        self.coolingDownCount = coolingDownCount
        self.earliestNextReadyDays = earliestNextReadyDays
        self.eligibleSpotCheckCount = eligibleSpotCheckCount
        self.readyUnmasteredCount = readyUnmasteredCount
    }

    public func count(for priority: StudyClipPriority) -> Int { items.reduce(into: 0) { if $1.clip.priority == priority { $0 += 1 } } }

    private enum CodingKeys: String, CodingKey {
        case items
        case coolingDownCount = "cooling_down_count"
        case earliestNextReadyDays = "earliest_next_ready_days"
        case eligibleSpotCheckCount = "eligible_spot_check_count"
        case readyUnmasteredCount = "ready_unmastered_count"
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(items, forKey: .items)
        try c.encode(coolingDownCount, forKey: .coolingDownCount)
        try c.encOrNil(earliestNextReadyDays, forKey: .earliestNextReadyDays)
        try c.encode(eligibleSpotCheckCount, forKey: .eligibleSpotCheckCount)
        try c.encode(readyUnmasteredCount, forKey: .readyUnmasteredCount)
    }
}

public struct RecallTransitionResult: Codable, Hashable, Sendable {
    public let recallStreak: Int
    public let lastRecalledAt: String?
    public internal(set) var isMastered: Bool = false
    public internal(set) var masteredAt: String? = nil
    public internal(set) var shouldRequeueInSprint: Bool = false
    public internal(set) var newlyPromotedToMastered: Bool = false
    public internal(set) var demotedFromMastered: Bool = false
    public internal(set) var keptCooldownUnchanged: Bool = false

    private enum CodingKeys: String, CodingKey {
        case recallStreak = "recall_streak"
        case lastRecalledAt = "last_recalled_at"
        case isMastered = "is_mastered"
        case masteredAt = "mastered_at"
        case shouldRequeueInSprint = "should_requeue_in_sprint"
        case newlyPromotedToMastered = "newly_promoted_to_mastered"
        case demotedFromMastered = "demoted_from_mastered"
        case keptCooldownUnchanged = "kept_cooldown_unchanged"
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(recallStreak, forKey: .recallStreak)
        try c.encOrNil(lastRecalledAt, forKey: .lastRecalledAt)
        try c.encode(isMastered, forKey: .isMastered)
        try c.encOrNil(masteredAt, forKey: .masteredAt)
        try c.encode(shouldRequeueInSprint, forKey: .shouldRequeueInSprint)
        try c.encode(newlyPromotedToMastered, forKey: .newlyPromotedToMastered)
        try c.encode(demotedFromMastered, forKey: .demotedFromMastered)
        try c.encode(keptCooldownUnchanged, forKey: .keptCooldownUnchanged)
    }
}

public struct StudyClipConsolidationSummary: Codable, Hashable, Sendable {
    public let totalCount: Int
    public let readyDueCount: Int
    public let coolingDownCount: Int
    public let earliestNextReadyDays: Int?

    public var hasConsolidatable: Bool { readyDueCount > 0 || coolingDownCount > 0 }

    public static let empty = StudyClipConsolidationSummary(
        totalCount: 0, readyDueCount: 0, coolingDownCount: 0, earliestNextReadyDays: nil
    )

    public init(
        totalCount: Int, readyDueCount: Int, coolingDownCount: Int, earliestNextReadyDays: Int?
    ) {
        self.totalCount = totalCount
        self.readyDueCount = readyDueCount
        self.coolingDownCount = coolingDownCount
        self.earliestNextReadyDays = earliestNextReadyDays
    }

    private enum CodingKeys: String, CodingKey {
        case totalCount = "total_count"
        case readyDueCount = "ready_due_count"
        case coolingDownCount = "cooling_down_count"
        case earliestNextReadyDays = "earliest_next_ready_days"
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(totalCount, forKey: .totalCount)
        try c.encode(readyDueCount, forKey: .readyDueCount)
        try c.encode(coolingDownCount, forKey: .coolingDownCount)
        try c.encOrNil(earliestNextReadyDays, forKey: .earliestNextReadyDays)
    }
}

public struct StudyClipLoopProjection: Sendable {
    public let isMastered: Bool
    public let recallStreak: Int
    public let lastRecalledAt: String?
    public let masteredAt: String?
    public let updatedAt: String

    public init(
        isMastered: Bool, recallStreak: Int, lastRecalledAt: String?, masteredAt: String?, updatedAt: String
    ) {
        self.isMastered = isMastered
        self.recallStreak = recallStreak
        self.lastRecalledAt = lastRecalledAt
        self.masteredAt = masteredAt
        self.updatedAt = updatedAt
    }
}

public struct PreparedClipConsolidationMetadata: Hashable, Sendable {
    public let display: ResolvedClipDisplay
    public let isFullSentence: Bool
    public let hasDistinctContextSentence: Bool
    public let surroundingWordCount: Int
    public let hasUsableClozeContext: Bool
    public let cloze: ClozePrompt
}

public enum StudyClipConsolidationEngine {
    public static let masteryTargetStreak = 3
    public static let longTermSpotCheckDays = 21
    public static let defaultSprintMaxCount = 12
    public static let maxTypedPhraseWordCount = 6
    public static let fullSentenceCharThreshold = 50

    private static let leadingContextPrefixRegex = DataDomainUtil.rx(#"^(?:\s*(?:[·•\-–—]+|\d{1,2}\.?|[A-H])\s+)"#)
    private static let punctuationAndSymbolTrimSet = CharacterSet.punctuationCharacters.union(.symbols)
    private static let typedAnswerEdgeTrimSet = CharacterSet(charactersIn: ".,;:!?\"'()[]")
    private static let maxDiffChars = 160
    private struct ISOFormatters {
        let withFractional: ISO8601DateFormatter
        let basic: ISO8601DateFormatter
    }
    private static let isoFormatters: OSAllocatedUnfairLock<ISOFormatters> = {
        let withFractional = ISO8601DateFormatter()
        withFractional.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        let basic = ISO8601DateFormatter()
        basic.formatOptions = [.withInternetDateTime]
        return OSAllocatedUnfairLock(uncheckedState: ISOFormatters(withFractional: withFractional, basic: basic))
    }()

    private static func analyzeShape(for clip: StudyClip) -> (
        display: ResolvedClipDisplay, wc: Int, distinct: Bool, full: Bool,
        cleaned: (sentence: String, highlightStart: Int, highlightEnd: Int),
        surrounding: Int, hasUsableCloze: Bool
    ) {
        let display = clip.resolvedDisplaySelection
        let wc = selectedWordCount(from: display)
        let distinct = hasDistinctContextSentence(clip, display: display)
        let full = isFullSentenceClip(clip, display: display, selectedWordCount: wc, hasDistinctContext: distinct)
        let cleaned = cleanedDisplayContext(for: clip, display: display)
        let surrounding = surroundingContextWordCount(cleaned: cleaned)
        return (display, wc, distinct, full, cleaned, surrounding, surrounding >= 3 && !isOptionBankContext(clip.contextSentence))
    }

    public static func prepareMetadata(for clip: StudyClip) -> PreparedClipConsolidationMetadata {
        let s = analyzeShape(for: clip)
        return PreparedClipConsolidationMetadata(
            display: s.display, isFullSentence: s.full, hasDistinctContextSentence: s.distinct,
            surroundingWordCount: s.surrounding, hasUsableClozeContext: s.hasUsableCloze,
            cloze: buildClozePrompt(cleaned: s.cleaned, display: s.display)
        )
    }

    public static func hasDistinctContextSentence(_ clip: StudyClip, display: ResolvedClipDisplay) -> Bool {
        let (sel, ctx) = (display.selectedText.trimmed, clip.contextSentence.trimmed)
        guard !ctx.isEmpty, !sel.isEmpty, sel.caseInsensitiveCompare(ctx) != .orderedSame else { return false }
        let (ns, nc) = (normalizeTypedAnswer(sel), normalizeTypedAnswer(ctx))
        return !(ns.isEmpty && nc.isEmpty) && ns != nc
    }

    public static func isFullSentenceClip(_ clip: StudyClip, display: ResolvedClipDisplay) -> Bool {
        isFullSentenceClip(
            clip, display: display, selectedWordCount: selectedWordCount(from: display),
            hasDistinctContext: hasDistinctContextSentence(clip, display: display)
        )
    }

    private static func isFullSentenceClip(
        _ clip: StudyClip, display: ResolvedClipDisplay, selectedWordCount: Int, hasDistinctContext: Bool
    ) -> Bool {
        let (sel, ctx) = (display.selectedText.trimmed, clip.contextSentence.trimmed)
        if !hasDistinctContext {
            let text = sel.isEmpty ? ctx : sel
            let wc = sel.isEmpty ? text.split(whereSeparator: \.isWhitespace).count : selectedWordCount
            return wc > maxTypedPhraseWordCount || text.count >= fullSentenceCharThreshold
        }
        return sel.count >= fullSentenceCharThreshold && Double(sel.count) / Double(max(ctx.count, 1)) >= 0.80
    }

    private static func selectedWordCount(from display: ResolvedClipDisplay) -> Int {
        let s = display.selectedText.trimmed
        return s.isEmpty ? 0 : s.split(whereSeparator: \.isWhitespace).count
    }

    public static func cleanedDisplayContext(for clip: StudyClip) -> (sentence: String, highlightStart: Int, highlightEnd: Int) {
        cleanedDisplayContext(for: clip, display: clip.resolvedDisplaySelection)
    }

    private static func cleanedDisplayContext(
        for clip: StudyClip, display: ResolvedClipDisplay
    ) -> (sentence: String, highlightStart: Int, highlightEnd: Int) {
        let raw = clip.contextSentence
        if display.highlightStart > 0,
           let m = DataDomainUtil.firstMatch(leadingContextPrefixRegex, in: raw), let r = Range(m.range, in: raw)
        {
            let drop = raw.distance(from: raw.startIndex, to: r.upperBound)
            if drop > 0 && drop <= display.highlightStart {
                return (
                    String(raw[raw.index(raw.startIndex, offsetBy: drop)...]),
                    max(0, display.highlightStart - drop), max(0, display.highlightEnd - drop)
                )
            }
        }
        return (raw, display.highlightStart, display.highlightEnd)
    }

    private static func surroundingContextWordCount(cleaned: (sentence: String, highlightStart: Int, highlightEnd: Int)) -> Int {
        let chars = Array(cleaned.sentence)
        guard !chars.isEmpty else { return 0 }
        let s = min(max(0, cleaned.highlightStart), chars.count)
        let e = min(max(s, cleaned.highlightEnd), chars.count)
        return "\(String(chars[0..<s])) \(String(chars[e..<chars.count]))".split(whereSeparator: \.isWhitespace).reduce(into: 0) { c, sub in
            let t = String(sub).trimmingCharacters(in: punctuationAndSymbolTrimSet)
            if !t.isEmpty && t.unicodeScalars.contains(where: CharacterSet.letters.contains) { c += 1 }
        }
    }

    private static func isOptionBankContext(_ rawSentence: String) -> Bool {
        let tokens = rawSentence.split(whereSeparator: \.isWhitespace)
        guard tokens.count >= 6 else { return false }
        @inline(__always) func ord(_ tok: Substring) -> Int? {
            guard tok.count == 1 || tok.count == 2, let f = tok.unicodeScalars.first, (65...90).contains(f.value) else { return nil }
            if tok.count == 2 {
                let sec = tok[tok.index(after: tok.startIndex)]
                guard sec == "." || sec == ")" else { return nil }
            }
            return Int(f.value - 65)
        }
        var (best, cur, lastIdx) = (0, 0, -1)
        var lastOrd: Int? = nil
        for i in 0..<(tokens.count - 1) {
            guard let o = ord(tokens[i]), ord(tokens[i + 1]) == nil else { continue }
            let next = tokens[i + 1].lowercased()
            if next == "and" || next == "or" || next == "&" { continue }
            cur = (lastOrd.map { o == $0 + 1 } == true && (1...6).contains(i - lastIdx - 1)) ? cur + 1 : 1
            lastOrd = o
            lastIdx = i
            if cur > best { best = cur }
        }
        return best >= 3
    }

    public static func resolveMode(for clip: StudyClip) -> ConsolidationMode {
        let s = analyzeShape(for: clip)
        let selCharCount = s.display.selectedText.trimmed.count
        if s.full || s.wc > maxTypedPhraseWordCount || selCharCount >= fullSentenceCharThreshold { return .sentenceRecall }
        let hasCue = !DataDomainUtil.isBlank(clip.meaning) || !DataDomainUtil.isBlank(clip.note)
        let order: [ConsolidationMode]
        switch clip.skill {
        case .listening: order = [.audioDictation, .contextCloze, .cueToExpression]
        case .reading: order = [.contextCloze, .audioDictation, .cueToExpression]
        case .writing, .speaking: order = [.cueToExpression, .contextCloze, .audioDictation]
        }
        return order.first {
            $0 == .audioDictation || ($0 == .contextCloze && s.hasUsableCloze) || ($0 == .cueToExpression && hasCue)
        } ?? .sentenceRecall
    }

    private static func buildClozePrompt(
        cleaned: (sentence: String, highlightStart: Int, highlightEnd: Int), display: ResolvedClipDisplay
    ) -> ClozePrompt {
        let chars = Array(cleaned.sentence)
        guard !chars.isEmpty, cleaned.highlightStart >= 0, cleaned.highlightEnd > cleaned.highlightStart,
              cleaned.highlightEnd <= chars.count
        else {
            return ClozePrompt(before: "", blankLength: max(display.selectedText.count, 3), after: "", cleanedSentence: cleaned.sentence)
        }
        let target = display.selectedText.trimmed
        return ClozePrompt(
            before: maskClozeSurroundings(in: String(chars[0..<cleaned.highlightStart]), target: target),
            blankLength: cleaned.highlightEnd - cleaned.highlightStart,
            after: maskClozeSurroundings(in: String(chars[cleaned.highlightEnd..<chars.count]), target: target),
            cleanedSentence: cleaned.sentence
        )
    }

    private static let spoilerLatinTokenRegex = DataDomainUtil.rx(#"[A-Za-z]+(?:-[A-Za-z]+)*"#)
    private static let spoilerAlphaWordRegex = DataDomainUtil.rx(#"[A-Za-z]+"#)
    private static let spoilerIPATokenRegex = DataDomainUtil.rx(#"/[^/\s\n]{1,48}/"#)
    private static let spoilerIPAExclusiveScalars = PhoneticFormatter.exclusiveIPAScalars.union(["ˈ", "ˌ", "ə"])
    private static let spoilerStopwords = DataDomainUtil.wordSet("""
        a an the of in on at to for from by with into onto out up down off over under about as is am are was were be been being
        do does did have has had can could may might will would shall should must and or but nor not so that this these those
        it its he she they them their his her my your our we you i me us any some more most less than such other one all no
        sb sth etc eg ie vs
        """)
    private static let spoilerOutPrefixExclusions = DataDomainUtil.wordSet("come go do put set get run lay let cut fit wit law")
    private static let spoilerSpellingPrefixMap: [(uk: String, us: String)] = """
        artefact:artifact sceptic:skeptic manoeuvr:maneuver catalogue:catalog dialogue:dialog monologue:monolog analogue:analog
        programme:program judgement:judgment acknowledgement:acknowledgment ageing:aging enquir:inquir defenc:defens offenc:offens
        pretenc:pretens licenc:licens practis:practic analys:analyz paralys:paralyz catalys:catalyz fulfil:fulfill skilful:skillful
        wilful:willful enrol:enroll instalment:installment plough:plow mould:mold grey:gray tyre:tire kerb:curb cheque:check
        """
        .split(whereSeparator: \.isWhitespace).map {
            let p = $0.split(separator: ":")
            return (String(p[0]), String(p[1]))
        }

    private static let spoilerIrregularBaseMap: [String: String] = {
        let raw = """
            come came|become became|overcome overcame|go went gone|make made|take took taken|give gave given|get got gotten|see saw seen|\
            know knew known|think thought|find found|tell told|say said|keep kept|leave left|feel felt|bring brought|begin began begun|\
            hold held|write wrote written|stand stood|hear heard|mean meant|meet met|run ran|pay paid|sit sat|speak spoke spoken speech|\
            lie lay lain lying lied lies|lead led|grow grew grown|lose lost loss|fall fell fallen|send sent|build built|\
            understand understood|draw drew drawn|break broke broken|spend spent|rise rose risen|drive drove driven|buy bought|\
            wear wore worn|choose chose chosen choice|seek sought|teach taught|catch caught|fight fought|throw threw thrown|win won|\
            eat ate eaten|drink drank drunk|sing sang sung|swim swam swum|fly flew flown|forget forgot forgotten|forgive forgave forgiven|\
            freeze froze frozen|hide hid hidden|ride rode ridden|ring rang rung|shake shook shaken|shine shone|shoot shot|show shown|\
            shrink shrank shrunk|sink sank sunk|sleep slept|slide slid|steal stole stolen|stick stuck|strike struck|swear swore sworn|\
            sweep swept|tear tore torn|wake woke woken|weave wove woven|dig dug|hang hung|bind bound|breed bred|feed fed|flee fled|\
            lend lent|bend bent|creep crept|deal dealt|dream dreamt|kneel knelt|leap leapt|lean leant|spill spilt|spoil spoilt|\
            burn burnt|learn learnt|arise arose arisen|bear bore borne|beat beaten|bite bit bitten|bleed bled|blow blew blown|\
            cling clung|forbid forbade forbidden|grind ground|lay laid|light lit|prove proven proof|sew sewn|sow sown|spin spun|\
            spring sprang sprung|sting stung|stink stank stunk|stride strode|strive strove striven|swing swung|tread trod trodden|\
            undergo underwent undergone|undertake undertook undertaken|withdraw withdrew withdrawn|withstand withstood|wring wrung|\
            owe owing owed owes|die dying died dies death dead|tie tying tied ties|age aging aged ages|use using used uses|thief thieves|\
            leaf leaves|knife knives|life lives|wife wives|wolf wolves|half halves|shelf shelves|self selves|calf calves|loaf loaves|\
            scarf scarves|child children|foot feet|tooth teeth|goose geese|mouse mice|man men|woman women|crisis crises|analysis analyses|\
            basis bases|thesis theses|hypothesis hypotheses|diagnosis diagnoses|phenomenon phenomena|criterion criteria|stimulus stimuli|\
            nucleus nuclei|radius radii|focus foci|index indices|appendix appendices|matrix matrices|oasis oases|axis axes|\
            gene gene genes genetic genetics genetically genome genomes genomic genomics|high height|deep depth|wide width|long length|\
            strong strength|broad breadth|true truth|believe belief|relieve relief|grieve grief|breathe breath|behave behavior behavioral|\
            explain explanation explanatory|maintain maintenance|sustain sustenance|retain retention|pronounce pronunciation|\
            describe description descriptive|prescribe prescription|subscribe subscription|inscribe inscription|solve solution|\
            resolve resolution|evolve evolution evolutionary|destroy destruction destructive|consume consumption|assume assumption|\
            presume presumption|resume resumption|absorb absorption|admit admission|permit permission|submit submission|commit commission|\
            omit omission|transmit transmission|emit emission|decide decision decisive|divide division|provide provision|collide collision|\
            explode explosion explosive|conclude conclusion conclusive|exclude exclusion exclusive|include inclusion inclusive|\
            intrude intrusion intrusive|erode erosion|persuade persuasion persuasive|invade invasion invasive|evade evasion evasive|\
            expand expansion expansive|extend extension extensive|comprehend comprehension comprehensive|defend defense defensive|\
            offend offense offensive|respond response responsive|succeed success successful|exceed excess excessive|recede recession|\
            concede concession|compete competition competitive|repeat repetition repetitive|recognize recognition|acquire acquisition|\
            vary variety various|occupy occupation occupational occupant occupants|satisfy satisfaction satisfactory|modify modification|\
            qualify qualification|identify identification|classify classification|justify justification|verify verification|\
            simplify simplification|amplify amplification|notify notification|specify specification|apply application applicable|\
            imply implication|comply compliance compliant|rely reliance reliant|multiply multiplication|able ability|stable stability|\
            capable capability|possible possibility|responsible responsibility|flexible flexibility|visible visibility|\
            accessible accessibility|available availability|reliable reliability|vulnerable vulnerability|sustainable sustainability|\
            receive reception receptive|deceive deception deceptive|perceive perception perceptive|conceive conception conceptual|\
            habit habitat habitats inhabitant inhabitants inhabited inhabiting inhabit inhabits uninhabited habitable uninhabitable
            """
        var map = [String: String](minimumCapacity: 340)
        for family in raw.split(separator: "|") {
            let parts = family.split(whereSeparator: \.isWhitespace)
            guard let first = parts.first else { continue }
            let base = String(first)
            for form in parts.dropFirst() { map[String(form)] = base }
        }
        return map
    }()

    private struct DerivRule {
        let suffix: String
        var restores: [String] = ["", "e"]
        var minBase: Int = 4
        var undouble: Bool = false
        var restoreY: Bool = false
    }
    private static let spoilerDerivationalSuffixes: [DerivRule] = [
        .init(suffix: "ation", restores: ["", "e", "ate", "y"]), .init(suffix: "ition", restores: ["", "e", "ite"]),
        .init(suffix: "sion", restores: ["d", "de", "s", "se", "t"]), .init(suffix: "ion"), .init(suffix: "ity", restoreY: true),
        .init(suffix: "ty"), .init(suffix: "ment", restoreY: true), .init(suffix: "ness", restores: [""], restoreY: true),
        .init(suffix: "ship", restores: [""]), .init(suffix: "ism", restores: [""]), .init(suffix: "ist", restores: ["", "y", "e"]),
        .init(suffix: "ize"), .init(suffix: "ful", restores: [""], restoreY: true), .init(suffix: "less", restores: [""], restoreY: true),
        .init(suffix: "able", undouble: true, restoreY: true), .init(suffix: "ible", undouble: true),
        .init(suffix: "ous", restoreY: true), .init(suffix: "ive"), .init(suffix: "ary"), .init(suffix: "ory"),
        .init(suffix: "ant", undouble: true), .init(suffix: "ent", undouble: true),
        .init(suffix: "ance", undouble: true, restoreY: true), .init(suffix: "ence", undouble: true, restoreY: true),
        .init(suffix: "ancy"), .init(suffix: "ency"), .init(suffix: "ian", restores: ["", "y", "e"]),
        .init(suffix: "ly", restores: [""], restoreY: true), .init(suffix: "ate", restores: [""]), .init(suffix: "ice", restores: [""]),
        .init(suffix: "tic", restores: [""]), .init(suffix: "sis", restores: [""]), .init(suffix: "ic", restores: ["", "e", "y"]),
        .init(suffix: "or", minBase: 5), .init(suffix: "y", restores: [""]),
    ]

    private static func maskClozeSurroundings(in text: String, target: String) -> String {
        guard !text.isEmpty, !target.isEmpty else { return text }
        return extractASCIIWords(from: target).count <= 1
            ? maskSpoilerInternal(in: text, target: target, maskIPA: false) : maskExactPhrase(in: text, target: target)
    }

    public static func maskSpoiler(in text: String, target: String) -> String {
        maskSpoilerInternal(in: text, target: target, maskIPA: true)
    }

    private static func maskSpoilerInternal(in text: String, target: String, maskIPA: Bool) -> String {
        guard !text.isEmpty, let trimmedTarget = DataDomainUtil.nonEmpty(target) else { return text }
        var result = maskExactPhrase(in: text, target: trimmedTarget)
        if maskIPA && result.utf8.contains(0x2F) {
            result = transformMatches(in: result, regex: spoilerIPATokenRegex) { sub in
                sub.unicodeScalars.contains(where: spoilerIPAExclusiveScalars.contains) ? "___" : nil
            }
        }
        let alphaWords = extractASCIIWords(from: trimmedTarget)
        guard !alphaWords.isEmpty else { return result }
        var content = alphaWords.filter { $0.count >= 3 && !spoilerStopwords.contains($0) }
        if content.isEmpty { content = alphaWords.filter { $0.count >= 2 } }
        let targetStems = content.reduce(into: Set<String>()) { $0.formUnion(extractMorphologicalStems(of: $1)) }
        guard !targetStems.isEmpty else { return result }
        let isMulti = alphaWords.count > 1
        func hitsTarget(_ lower: String, skipStopword: Bool) -> Bool {
            lower.count >= 3 && !(skipStopword && spoilerStopwords.contains(lower))
                && !extractMorphologicalStems(of: lower).isDisjoint(with: targetStems)
        }
        return transformMatches(in: result, regex: spoilerLatinTokenRegex) { sub in
            let token = String(sub)
            let lower = token.lowercased()
            if lower.utf8.contains(0x2D) {
                if hitsTarget(lower.replacingOccurrences(of: "-", with: ""), skipStopword: false) { return "___" }
                var changed = false
                let rebuilt = token.split(separator: "-", omittingEmptySubsequences: false).map { partSub -> String in
                    let p = String(partSub)
                    if hitsTarget(p.lowercased(), skipStopword: true) {
                        changed = true
                        return "___"
                    }
                    return p
                }
                return changed ? rebuilt.joined(separator: "-") : nil
            }
            return hitsTarget(lower, skipStopword: isMulti) ? "___" : nil
        }
    }

    private static func maskExactPhrase(in text: String, target: String) -> String {
        let words = target.split(whereSeparator: \.isWhitespace).map { NSRegularExpression.escapedPattern(for: String($0)) }
        guard !words.isEmpty else { return text }
        let pat = "(?i)(?<![A-Za-z0-9])\(words.joined(separator: #"\s+"#))(?![A-Za-z0-9])"
        return DataDomainUtil.replaceMatches(DataDomainUtil.cachedRegex(pat), in: text, with: "___")
    }

    private static func transformMatches(in text: String, regex: NSRegularExpression?, transform: (Substring) -> String?) -> String {
        let matches = DataDomainUtil.matches(regex, in: text)
        guard !matches.isEmpty else { return text }
        var out = ""
        out.reserveCapacity(text.count)
        var cursor = text.startIndex
        var changed = false
        for m in matches {
            guard let r = Range(m.range, in: text), let rep = transform(text[r]) else { continue }
            out.append(contentsOf: text[cursor..<r.lowerBound])
            out.append(rep)
            cursor = r.upperBound
            changed = true
        }
        guard changed else { return text }
        out.append(contentsOf: text[cursor...])
        return out
    }

    private static func extractASCIIWords(from text: String) -> [String] {
        DataDomainUtil.matches(spoilerAlphaWordRegex, in: text).compactMap { Range($0.range, in: text).map { text[$0].lowercased() } }
    }

    private static func canonicalizeEnglishSpelling(_ rawWord: String) -> String {
        var w = rawWord.lowercased()
        for pair in spoilerSpellingPrefixMap where w.hasPrefix(pair.uk) {
            w = pair.us + String(w.dropFirst(pair.uk.count))
            break
        }
        if w.count >= 5 {
            if w.contains("ae") { w = w.replacingOccurrences(of: "ae", with: "e") }
            if w.contains("oe") { w = w.replacingOccurrences(of: "oe", with: "e") }
        }
        for (tails, dropCount, rep) in [
            (["ourable", "ouring", "ourful", "ourless", "ourous", "oured", "ours", "our"], 3, "or"),
            (["isations", "isation", "isable", "ising", "ised", "ises", "iser", "isers", "ise"], 2, "iz"),
        ] {
            for tail in tails where w.hasSuffix(tail) && w.count > tail.count + 1 {
                w = String(w.dropLast(tail.count)) + rep + String(tail.dropFirst(dropCount))
                break
            }
        }
        return w
    }

    private static func undoubleFinalConsonant(_ stem: String) -> String? {
        guard stem.count >= 4 else { return nil }
        let last = stem.index(before: stem.endIndex)
        let ch = stem[last]
        return (ch == stem[stem.index(before: last)] && "bcdfgklmnprstv".contains(ch)) ? String(stem[..<last]) : nil
    }

    private static func addSpoilerPrefixStrips(of word: String, into out: inout Set<String>) {
        let rules: [(String, (String) -> Bool)] = [
            ("un", { _ in true }), ("in", { _ in true }), ("non", { _ in true }),
            ("im", { $0.first.map { $0 == "p" || $0 == "b" || $0 == "m" } ?? false }),
            ("il", { $0.first == "l" }), ("ir", { $0.first == "r" }),
            ("out", { !spoilerOutPrefixExclusions.contains($0) }),
        ]
        for (p, ok) in rules where word.hasPrefix(p) {
            let rem = String(word.dropFirst(p.count))
            guard rem.count >= 4, ok(rem) else { continue }
            out.insert(rem)
            if let irr = spoilerIrregularBaseMap[rem] { out.insert(irr) }
        }
    }

    private static func extractMorphologicalStems(of rawWord: String) -> Set<String> {
        let canonical = canonicalizeEnglishSpelling(rawWord)
        guard !canonical.isEmpty, canonical.unicodeScalars.allSatisfy({ (97...122).contains($0.value) }) else { return [] }
        var stems: Set<String> = [canonical]
        if let irr = spoilerIrregularBaseMap[canonical] { stems.insert(irr) }
        for item in Array(stems) { addSpoilerPrefixStrips(of: item, into: &stems) }
        let yRules: [(String, Int)] = [("ies", 5), ("ied", 5), ("ier", 5), ("iest", 6), ("ily", 5), ("iness", 7), ("iful", 6)]
        let sibilants = ["s", "x", "z", "ch", "sh", "o"]

        for _ in 0..<3 {
            var found = Set<String>()
            for cur in stems {
                if let irr = spoilerIrregularBaseMap[cur] { found.insert(irr) }
                let n = cur.count
                for (suf, minL) in yRules where cur.hasSuffix(suf) && n >= minL { found.insert(String(cur.dropLast(suf.count)) + "y") }
                if cur.hasSuffix("ves") && n >= 5 {
                    let b = String(cur.dropLast(3))
                    found.formUnion([b + "f", b + "fe"])
                }
                if cur.hasSuffix("es") && n >= 5 {
                    let b = String(cur.dropLast(2))
                    if sibilants.contains(where: b.hasSuffix) { found.insert(b) }
                }
                if cur.hasSuffix("s") && n >= 4 && !["ss", "us", "is", "ous"].contains(where: cur.hasSuffix) {
                    found.insert(String(cur.dropLast()))
                }
                for suf in ["ed", "ing", "er", "est"] where cur.hasSuffix(suf) && n - suf.count >= 3 {
                    let b = String(cur.dropLast(suf.count))
                    if b.count >= 4 { found.insert(b) }
                    found.insert(b + "e")
                    if let u = undoubleFinalConsonant(b), u.count >= 3 { found.insert(u) }
                    if b.hasSuffix("i") && b.count >= 4 { found.insert(String(b.dropLast()) + "y") }
                }
                for (suf, minL, restores, minBaseForBare) in [
                    ("ual", 7, [""], 4), ("ical", 7, ["", "y", "ic"], 0),
                    ("ial", 6, ["", "y", "e"], 4), ("al", 6, ["", "e"], 4),
                ] where cur.hasSuffix(suf) && n >= minL {
                    let b = String(cur.dropLast(suf.count))
                    for r in restores where !r.isEmpty || b.count >= minBaseForBare { found.insert(b + r) }
                    break
                }
                for rule in spoilerDerivationalSuffixes where cur.hasSuffix(rule.suffix) && n - rule.suffix.count >= rule.minBase {
                    let b = String(cur.dropLast(rule.suffix.count))
                    for r in rule.restores where b.count + r.count >= 4 { found.insert(b + r) }
                    if rule.undouble, let u = undoubleFinalConsonant(b), u.count >= 4 { found.insert(u) }
                    if rule.restoreY && b.hasSuffix("i") && b.count >= 4 { found.insert(String(b.dropLast()) + "y") }
                }
            }
            for item in Array(found) { addSpoilerPrefixStrips(of: item, into: &found) }
            let added = found.subtracting(stems)
            if added.isEmpty { break }
            stems.formUnion(added)
        }
        return stems
    }

    public static func progressiveHint(for target: String, level: Int) -> String {
        guard level > 0, let t = DataDomainUtil.nonEmpty(target) else { return "" }
        return t.split(whereSeparator: \.isWhitespace).map { word in
            let chars = Array(word)
            let rev = (level >= 2 && chars.count >= 4) ? 2 : 1
            return chars.enumerated().map { ($0 < rev || $1 == "-" || $1 == "'" || $1 == "’") ? String($1) : "_" }.joined(separator: " ")
        }.joined(separator: "   ")
    }

    private static func normalizeTypedAnswer(_ raw: String) -> String {
        DataDomainUtil.normalizeSmartQuotes(raw, includeDouble: true, includeDashes: true)
            .trimmingCharacters(in: .whitespacesAndNewlines).trimmingCharacters(in: typedAnswerEdgeTrimSet)
            .trimmingCharacters(in: .whitespacesAndNewlines).split(whereSeparator: \.isWhitespace).joined(separator: " ").lowercased()
    }

    public static func evaluateTypedAnswer(input: String, expected: String) -> TypedAnswerEvaluation {
        let (ni, ne) = (normalizeTypedAnswer(input), normalizeTypedAnswer(expected))
        let segs = (ni == ne)
            ? (ne.isEmpty ? [] : [AnswerDiffSegment(text: ne, kind: .matched)])
            : buildCharacterDiff(input: ni, expected: ne)
        return TypedAnswerEvaluation(isCorrect: ni == ne, normalizedInput: ni, normalizedExpected: ne, diffSegments: segs)
    }

    private static func buildCharacterDiff(input: String, expected: String) -> [AnswerDiffSegment] {
        let (a, b) = (Array(input), Array(expected))
        let (m, n) = (a.count, b.count)
        if m == 0 { return n == 0 ? [] : [.init(text: expected, kind: .missing)] }
        if n == 0 { return [.init(text: input, kind: .extra)] }
        let minL = min(m, n)
        var pre = 0
        while pre < minL && a[pre] == b[pre] { pre += 1 }
        var suf = 0
        while suf < (minL - pre) && a[m - 1 - suf] == b[n - 1 - suf] { suf += 1 }
        let (mm, nn) = (m - pre - suf, n - pre - suf)

        var segs: [AnswerDiffSegment] = []
        func push(_ text: String, _ kind: DiffSegmentKind) {
            guard !text.isEmpty else { return }
            if let last = segs.last, last.kind == kind { segs[segs.count - 1] = .init(text: last.text + text, kind: kind) }
            else { segs.append(.init(text: text, kind: kind)) }
        }
        if pre > 0 { push(String(a[0..<pre]), .matched) }
        if mm == 0 && nn > 0 { push(String(b[pre..<(n - suf)]), .missing) }
        else if nn == 0 && mm > 0 { push(String(a[pre..<(m - suf)]), .extra) }
        else if mm > maxDiffChars || nn > maxDiffChars {
            push(String(a[pre..<(m - suf)]), .wrong)
            push(String(b[pre..<(n - suf)]), .missing)
        } else if mm > 0 && nn > 0 {
            let stride = nn + 1
            var dp = [Int32](repeating: 0, count: (mm + 1) * stride)
            for i in 0...mm { dp[i * stride] = Int32(i) }
            for j in 0...nn { dp[j] = Int32(j) }
            for i in 1...mm {
                let (row, prev, chA) = (i * stride, (i - 1) * stride, a[pre + i - 1])
                for j in 1...nn {
                    dp[row + j] = (chA == b[pre + j - 1])
                        ? dp[prev + j - 1] : min(dp[prev + j - 1], min(dp[prev + j], dp[row + j - 1])) + 1
                }
            }
            var ops: [(Character, DiffSegmentKind)] = []
            ops.reserveCapacity(mm + nn)
            var (i, j) = (mm, nn)
            while i > 0 || j > 0 {
                let cur = dp[i * stride + j]
                let diag = i > 0 && j > 0 ? dp[(i - 1) * stride + j - 1] : -1
                if i > 0 && j > 0 && a[pre + i - 1] == b[pre + j - 1] && cur == diag {
                    ops.append((b[pre + j - 1], .matched))
                    i -= 1
                    j -= 1
                } else if i > 0 && j > 0 && cur == diag + 1 {
                    ops.append((a[pre + i - 1], .wrong))
                    i -= 1
                    j -= 1
                } else if i > 0 && cur == dp[(i - 1) * stride + j] + 1 {
                    ops.append((a[pre + i - 1], .extra))
                    i -= 1
                } else {
                    ops.append((b[pre + j - 1], .missing))
                    j -= 1
                }
            }
            for (ch, k) in ops.reversed() { push(String(ch), k) }
        }
        if suf > 0 { push(String(a[(m - suf)..<m]), .matched) }
        return segs
    }

    private enum FastTimestampParseResult {
        case local(y: Int, mo: Int, d: Int, h: Int, mi: Int, s: Int, ns: Int)
        case needsISO8601(String)
        case invalid
    }

    private static func parseLocalTimestampParts(_ buf: UnsafeBufferPointer<UInt8>) -> FastTimestampParseResult {
        let (s, e) = DataDomainUtil.trimASCIIBounds(buf)
        let len = e - s
        guard len >= 10 else { return .invalid }
        if len > 19 {
            for idx in (s + 19)..<e where buf[idx] == 90 || buf[idx] == 122 || buf[idx] == 43 || buf[idx] == 45 {
                return .needsISO8601(String(decoding: UnsafeBufferPointer(rebasing: buf[s..<e]), as: UTF8.self))
            }
        }
        guard buf[s + 4] == 45, buf[s + 7] == 45,
              let y = DataDomainUtil.parseASCIIInt(buf, start: s, length: 4),
              let mo = DataDomainUtil.parseASCIIInt(buf, start: s + 5, length: 2),
              let d = DataDomainUtil.parseASCIIInt(buf, start: s + 8, length: 2),
              (1...12).contains(mo), (1...31).contains(d)
        else { return .invalid }
        if len == 10 { return .local(y: y, mo: mo, d: d, h: 0, mi: 0, s: 0, ns: 0) }
        guard len >= 19, (buf[s + 10] == 32 || buf[s + 10] == 84 || buf[s + 10] == 116),
              buf[s + 13] == 58, buf[s + 16] == 58,
              let h = DataDomainUtil.parseASCIIInt(buf, start: s + 11, length: 2),
              let mi = DataDomainUtil.parseASCIIInt(buf, start: s + 14, length: 2),
              let sc = DataDomainUtil.parseASCIIInt(buf, start: s + 17, length: 2),
              (0...23).contains(h), (0...59).contains(mi), (0...59).contains(sc)
        else { return .invalid }
        var ns = 0
        if len > 19 {
            guard buf[s + 19] == 46, len > 20 else { return .invalid }
            var scale = 100_000_000
            for fi in (s + 20)..<e {
                let b = buf[fi]
                guard DataDomainUtil.isASCIIDigit(b) else { return .invalid }
                if scale > 0 {
                    ns += Int(b - 48) * scale
                    scale /= 10
                }
            }
        }
        return .local(y: y, mo: mo, d: d, h: h, mi: mi, s: sc, ns: ns)
    }

    private static func parseLocalTimestampParts(_ raw: String?) -> FastTimestampParseResult {
        guard let raw else { return .invalid }
        var copy = raw
        return copy.withUTF8(parseLocalTimestampParts(_:))
    }

    internal static func parseLocalGregorianCivilDay(utf8 ptr: UnsafePointer<UInt8>?, count: Int) -> Int? {
        guard let ptr, count >= 10 else { return nil }
        switch parseLocalTimestampParts(UnsafeBufferPointer(start: ptr, count: count)) {
        case .invalid: return nil
        case .needsISO8601(let t): return parseISO8601Date(t).flatMap(currentLocalGregorianCivilDay(for:))
        case .local(let y, let mo, let d, _, _, _, _):
            return DateFormatting.isValidGregorianDate(year: y, month: mo, day: d)
                ? DateFormatting.civilDaysFromEpoch(year: y, month: mo, day: d) : nil
        }
    }

    internal static func currentLocalGregorianCivilDay(for now: Date) -> Int? {
        DateFormatting.localYMD(for: now).map { DateFormatting.civilDaysFromEpoch(year: $0.year, month: $0.month, day: $0.day) }
    }

    private static func parseISO8601Date(_ trimmed: String) -> Date? {
        isoFormatters.withLockUnchecked { $0.withFractional.date(from: trimmed) ?? $0.basic.date(from: trimmed) }
    }

    private static func gregorianCivilDay(for date: Date, calendar: Calendar) -> Int? {
        guard calendar.identifier == .gregorian else { return nil }
        if calendar.timeZone == TimeZone.current, let ymd = DateFormatting.localYMD(for: date) {
            return DateFormatting.civilDaysFromEpoch(year: ymd.year, month: ymd.month, day: ymd.day)
        }
        let c = calendar.dateComponents([.year, .month, .day], from: date)
        guard let y = c.year, let m = c.month, let d = c.day else { return nil }
        return DateFormatting.civilDaysFromEpoch(year: y, month: m, day: d)
    }

    public static func parseLocalTimestamp(_ raw: String?, calendar: Calendar = .current) -> Date? {
        switch parseLocalTimestampParts(raw) {
        case .invalid: return nil
        case .needsISO8601(let t): return parseISO8601Date(t)
        case .local(let y, let mo, let d, let h, let mi, let sc, let ns):
            if calendar.identifier == .gregorian, !DateFormatting.isValidGregorianDate(year: y, month: mo, day: d) { return nil }
            var comps = DateComponents(
                calendar: calendar, timeZone: calendar.timeZone, year: y, month: mo, day: d, hour: h, minute: mi, second: sc
            )
            if ns > 0 { comps.nanosecond = ns }
            return (calendar.identifier == .gregorian || comps.isValidDate(in: calendar)) ? calendar.date(from: comps) : nil
        }
    }

    private static func parseGregorianCivilDay(_ raw: String?, calendar: Calendar) -> Int? {
        switch parseLocalTimestampParts(raw) {
        case .invalid: return nil
        case .needsISO8601(let t): return parseISO8601Date(t).flatMap { gregorianCivilDay(for: $0, calendar: calendar) }
        case .local(let y, let mo, let d, _, _, _, _):
            return DateFormatting.isValidGregorianDate(year: y, month: mo, day: d)
                ? DateFormatting.civilDaysFromEpoch(year: y, month: mo, day: d) : nil
        }
    }

    private static func formatLocalTimestamp(_ date: Date, calendar: Calendar = .current) -> String {
        let c = calendar.dateComponents([.year, .month, .day, .hour, .minute, .second], from: date)
        let (h, mi, s) = (c.hour ?? 0, c.minute ?? 0, c.second ?? 0)
        let ymd = DateFormatting.formatYMD(year: c.year ?? 1970, month: c.month ?? 1, day: c.day ?? 1)
        guard (0...99).contains(h), (0...99).contains(mi), (0...99).contains(s) else {
            return "\(ymd) \(String(format: "%02d:%02d:%02d", h, mi, s))"
        }
        @inline(__always) func dg(_ v: Int) -> UInt8 { UInt8(48 + v % 10) }
        return ymd + String(decoding: [32, dg(h / 10), dg(h), 58, dg(mi / 10), dg(mi), 58, dg(s / 10), dg(s)], as: UTF8.self)
    }

    private struct DayClock {
        let nowDay: Int?
        let startNow: Date?
        let calendar: Calendar

        init(now: Date, calendar: Calendar) {
            self.calendar = calendar
            let day = StudyClipConsolidationEngine.gregorianCivilDay(for: now, calendar: calendar)
            self.nowDay = day
            self.startNow = day == nil ? calendar.startOfDay(for: now) : nil
        }

        func elapsedDays(from raw: String?) -> Int? {
            guard let raw else { return nil }
            if let nowDay {
                return StudyClipConsolidationEngine.parseGregorianCivilDay(raw, calendar: calendar).map { max(0, nowDay - $0) }
            }
            guard let startNow, let parsed = StudyClipConsolidationEngine.parseLocalTimestamp(raw, calendar: calendar) else { return nil }
            return max(0, calendar.dateComponents([.day], from: calendar.startOfDay(for: parsed), to: startNow).day ?? 0)
        }

        func remainingCooldownDays(recallStreak: Int, lastRecalledAt: String?, updatedAt: String) -> Int {
            let required = recallStreak <= 0 ? 0 : (recallStreak == 1 ? 2 : 7)
            guard required > 0, let elapsed = elapsedDays(from: lastRecalledAt ?? updatedAt) else { return 0 }
            return max(0, required - elapsed)
        }

        func remainingCooldownDays(for clip: StudyClip) -> Int {
            remainingCooldownDays(recallStreak: clip.recallStreak, lastRecalledAt: clip.lastRecalledAt, updatedAt: clip.updatedAt)
        }

        func daysSinceVerification(lastRecalledAt: String?, masteredAt: String?, updatedAt: String) -> Int? {
            if let elapsed = elapsedDays(from: lastRecalledAt) { return elapsed }
            if let elapsed = elapsedDays(from: masteredAt) { return elapsed }
            return elapsedDays(from: updatedAt)
        }

        func daysSinceVerification(for clip: StudyClip) -> Int? {
            daysSinceVerification(lastRecalledAt: clip.lastRecalledAt, masteredAt: clip.masteredAt, updatedAt: clip.updatedAt)
        }
    }

    public static func computeLoopSummary(
        from clips: [StudyClipLoopProjection], now: Date = Date(), calendar: Calendar = .current
    ) -> DashboardClipLoopSummary {
        guard !clips.isEmpty else { return .empty }
        let clock = DayClock(now: now, calendar: calendar)
        var readyDue = 0
        var unmastered = 0
        var mastered = 0

        for clip in clips {
            if clip.isMastered {
                mastered += 1
                if let el = clock.daysSinceVerification(
                    lastRecalledAt: clip.lastRecalledAt, masteredAt: clip.masteredAt, updatedAt: clip.updatedAt
                ), el >= longTermSpotCheckDays {
                    readyDue += 1
                }
            } else {
                unmastered += 1
                if clip.recallStreak <= 0
                    || clock.remainingCooldownDays(
                        recallStreak: clip.recallStreak, lastRecalledAt: clip.lastRecalledAt, updatedAt: clip.updatedAt
                    ) == 0
                {
                    readyDue += 1
                }
            }
        }
        return DashboardClipLoopSummary(
            readyDueCount: readyDue,
            unmasteredCount: unmastered,
            masteredCount: mastered,
            totalCount: clips.count
        )
    }

    @inline(__always)
    private static func accumulateConsolidationSummary(
        isMastered: Bool, recallStreak: Int, lastRecalledAt: String?, masteredAt: String?, updatedAt: String,
        clock: DayClock, readyDue: inout Int, coolingDown: inout Int, earliest: inout Int?
    ) {
        if isMastered {
            if let el = clock.daysSinceVerification(
                lastRecalledAt: lastRecalledAt, masteredAt: masteredAt, updatedAt: updatedAt
            ), el >= longTermSpotCheckDays {
                readyDue += 1
            }
        } else if recallStreak <= 0 {
            readyDue += 1
        } else {
            let rem = clock.remainingCooldownDays(
                recallStreak: recallStreak, lastRecalledAt: lastRecalledAt, updatedAt: updatedAt
            )
            if rem == 0 {
                readyDue += 1
            } else {
                coolingDown += 1
                earliest = earliest.map { min($0, rem) } ?? rem
            }
        }
    }

    public static func computeConsolidationSummary(
        from clips: [StudyClip], now: Date = Date(), calendar: Calendar = .current
    ) -> StudyClipConsolidationSummary {
        guard !clips.isEmpty else { return .empty }
        let clock = DayClock(now: now, calendar: calendar)
        var readyDue = 0
        var coolingDown = 0
        var earliest: Int?
        for clip in clips {
            accumulateConsolidationSummary(
                isMastered: clip.isMastered, recallStreak: clip.recallStreak,
                lastRecalledAt: clip.lastRecalledAt, masteredAt: clip.masteredAt, updatedAt: clip.updatedAt,
                clock: clock, readyDue: &readyDue, coolingDown: &coolingDown, earliest: &earliest
            )
        }
        return StudyClipConsolidationSummary(
            totalCount: clips.count, readyDueCount: readyDue,
            coolingDownCount: coolingDown, earliestNextReadyDays: earliest
        )
    }

    public static func computeConsolidationSummary(
        from clips: [StudyClipLoopProjection], now: Date = Date(), calendar: Calendar = .current
    ) -> StudyClipConsolidationSummary {
        guard !clips.isEmpty else { return .empty }
        let clock = DayClock(now: now, calendar: calendar)
        var readyDue = 0
        var coolingDown = 0
        var earliest: Int?
        for clip in clips {
            accumulateConsolidationSummary(
                isMastered: clip.isMastered, recallStreak: clip.recallStreak,
                lastRecalledAt: clip.lastRecalledAt, masteredAt: clip.masteredAt, updatedAt: clip.updatedAt,
                clock: clock, readyDue: &readyDue, coolingDown: &coolingDown, earliest: &earliest
            )
        }
        return StudyClipConsolidationSummary(
            totalCount: clips.count, readyDueCount: readyDue,
            coolingDownCount: coolingDown, earliestNextReadyDays: earliest
        )
    }

    public static func daysSinceLastVerification(for clip: StudyClip, now: Date = Date(), calendar: Calendar = .current) -> Int? {
        DayClock(now: now, calendar: calendar).daysSinceVerification(for: clip)
    }

    public static func buildSprintQueue(
        clips: [StudyClip], maxCount: Int = defaultSprintMaxCount, now: Date = Date(),
        includeEarlyCooldown: Bool = false, calendar: Calendar = .current
    ) -> ConsolidationSprintQueue {
        guard maxCount > 0 else { return ConsolidationSprintQueue(items: [], coolingDownCount: 0, earliestNextReadyDays: nil) }
        let clock = DayClock(now: now, calendar: calendar)
        var spotChecks: [StudyClip] = []
        var ready: [(clip: StudyClip, tier: Int)] = []
        var cooling: [(clip: StudyClip, rem: Int)] = []
        var earliest: Int?

        for clip in clips {
            if clip.isMastered {
                if let el = clock.daysSinceVerification(for: clip), el >= longTermSpotCheckDays { spotChecks.append(clip) }
            } else if clip.recallStreak <= 0 {
                ready.append((clip, 0))
            } else {
                let rem = clock.remainingCooldownDays(for: clip)
                if rem == 0 {
                    ready.append((clip, clip.recallStreak >= 2 ? 2 : 1))
                } else {
                    cooling.append((clip, rem))
                    earliest = earliest.map { min($0, rem) } ?? rem
                }
            }
        }
        func olderAnchor(_ l: StudyClip, _ r: StudyClip, includeMastered: Bool = false) -> Bool {
            let la = includeMastered ? (l.lastRecalledAt ?? l.masteredAt ?? l.updatedAt) : (l.lastRecalledAt ?? l.updatedAt)
            let ra = includeMastered ? (r.lastRecalledAt ?? r.masteredAt ?? r.updatedAt) : (r.lastRecalledAt ?? r.updatedAt)
            return la != ra ? la < ra : l.id < r.id
        }
        func byPrio(_ l: StudyClip, _ r: StudyClip, tie: () -> Bool) -> Bool {
            l.priority.consolidationRank != r.priority.consolidationRank
                ? l.priority.consolidationRank > r.priority.consolidationRank : tie()
        }
        spotChecks.sort { l, r in byPrio(l, r) { olderAnchor(l, r, includeMastered: true) } }
        ready.sort { l, r in
            byPrio(l.clip, r.clip) {
                if l.tier != r.tier { return l.tier > r.tier }
                if l.tier > 0 { return olderAnchor(l.clip, r.clip) }
                return l.clip.createdAt != r.clip.createdAt ? l.clip.createdAt > r.clip.createdAt : l.clip.id > r.clip.id
            }
        }
        if includeEarlyCooldown {
            cooling.sort { l, r in
                byPrio(l.clip, r.clip) {
                    if l.rem != r.rem { return l.rem < r.rem }
                    if l.clip.recallStreak != r.clip.recallStreak { return l.clip.recallStreak > r.clip.recallStreak }
                    return olderAnchor(l.clip, r.clip)
                }
            }
        }

        let projected = min(maxCount, ready.count + (includeEarlyCooldown ? cooling.count : 0) + min(2, spotChecks.count))
        var items: [SprintQueueItem] = spotChecks.prefix(min(maxCount, projected < 6 ? 1 : 2)).map {
            .init(clip: $0, isLongTermSpotCheck: true)
        }
        items.append(contentsOf: ready.prefix(maxCount - items.count).map { .init(clip: $0.clip) })
        if includeEarlyCooldown {
            items.append(contentsOf: cooling.prefix(maxCount - items.count).map { .init(clip: $0.clip, isEarlyCooldownPractice: true) })
        }
        return ConsolidationSprintQueue(
            items: items, coolingDownCount: cooling.count, earliestNextReadyDays: earliest,
            eligibleSpotCheckCount: spotChecks.count, readyUnmasteredCount: ready.count
        )
    }

    public static func computeRecallTransition(
        clip: StudyClip, passed: Bool, hadMissedEarlierInSprint: Bool = false,
        isEarlyCooldownPractice: Bool = false, now: Date = Date(), calendar: Calendar = .current
    ) -> RecallTransitionResult {
        let nowStamp = formatLocalTimestamp(now, calendar: calendar)
        if clip.isMastered {
            return passed
                ? .init(
                    recallStreak: masteryTargetStreak, lastRecalledAt: nowStamp,
                    isMastered: true, masteredAt: clip.masteredAt ?? nowStamp
                )
                : .init(recallStreak: 0, lastRecalledAt: nowStamp, shouldRequeueInSprint: true, demotedFromMastered: true)
        }
        if !passed { return .init(recallStreak: 0, lastRecalledAt: nowStamp, shouldRequeueInSprint: true) }
        if hadMissedEarlierInSprint { return .init(recallStreak: 1, lastRecalledAt: nowStamp) }
        if isEarlyCooldownPractice || DayClock(now: now, calendar: calendar).remainingCooldownDays(for: clip) > 0 {
            return .init(recallStreak: clip.recallStreak, lastRecalledAt: clip.lastRecalledAt, keptCooldownUnchanged: true)
        }
        let next = min(masteryTargetStreak, max(0, clip.recallStreak) + 1)
        return next >= masteryTargetStreak
            ? .init(
                recallStreak: masteryTargetStreak, lastRecalledAt: nowStamp,
                isMastered: true, masteredAt: nowStamp, newlyPromotedToMastered: true
            )
            : .init(recallStreak: next, lastRecalledAt: nowStamp)
    }
}
