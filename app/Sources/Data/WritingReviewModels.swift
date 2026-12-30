import Foundation

public enum WritingErrorCategory: String, Codable, CaseIterable, Identifiable, Hashable, Sendable {
    case spelling = "spelling", grammar = "grammar", lexical = "lexical", cohesion = "cohesion", taskData = "task_data"
    public var id: String { rawValue }
    public var displayName: String {
        switch self { case .spelling: return "拼写"; case .grammar: return "语法"; case .lexical: return "用词"; case .cohesion: return "衔接"; case .taskData: return "数据/任务" }
    }
}

public struct WritingInlineFix: Codable, Identifiable, Hashable, Sendable {
    public let id: String, originalSlice: String, replacement: String, category: WritingErrorCategory, note: String

    public init(id: String? = nil, originalSlice: String, replacement: String, category: WritingErrorCategory = .lexical, note: String = "") {
        self.id = DataDomainUtil.nonEmpty(id) ?? DataDomainUtil.derivedFixId(category.rawValue, originalSlice, replacement)
        self.originalSlice = originalSlice; self.replacement = replacement; self.category = category; self.note = note
    }

    private enum CodingKeys: String, CodingKey { case id, replacement, category, note, originalSlice = "original_slice" }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.init(id: c.decOptStr(.id), originalSlice: c.decStr(.originalSlice), replacement: c.decStr(.replacement),
                  category: (try? c.opt(.category)) ?? .lexical, note: c.decStr(.note))
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        if !id.isEmpty && id != DataDomainUtil.derivedFixId(category.rawValue, originalSlice, replacement) { try c.encode(id, forKey: .id) }
        try c.encode(originalSlice, forKey: .originalSlice); try c.encode(replacement, forKey: .replacement); try c.encode(category, forKey: .category)
        if !note.isEmpty { try c.encode(note, forKey: .note) }
    }
}

public struct WritingSentenceReview: Codable, Identifiable, Hashable, Sendable {
    public var id: Int { index }
    public let index: Int
    public internal(set) var paragraphIndex: Int = 1
    public let original: String
    public internal(set) var inlineFixes: [WritingInlineFix] = [], band7Rewrite: String = "", rationale: String = ""
    public internal(set) var clippablePhrases: [SpeakingClippablePhrase] = []

    public var hasRewrite: Bool { !DataDomainUtil.isBlank(band7Rewrite) }
    public var detailedInlineFixes: [WritingInlineFix] { inlineFixes.filter { !DataDomainUtil.isBlank($0.note) } }
    public var hasExpandableContent: Bool { hasRewrite || !DataDomainUtil.isBlank(rationale) || !detailedInlineFixes.isEmpty }

    private enum CodingKeys: String, CodingKey {
        case index, original, rationale, paragraphIndex = "paragraph_index", inlineFixes = "inline_fixes"
        case band7Rewrite = "band7_rewrite", clippablePhrases = "clippable_phrases"
    }
}

extension WritingSentenceReview {
    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        index = c.decInt(.index) ?? 0; paragraphIndex = max(1, c.decInt(.paragraphIndex) ?? 1); original = c.decStr(.original)
        inlineFixes = c.decLossy(WritingInlineFix.self, .inlineFixes)
        band7Rewrite = c.decStr(.band7Rewrite); rationale = c.decStr(.rationale)
        clippablePhrases = c.decLossy(SpeakingClippablePhrase.self, .clippablePhrases)
    }
}

public struct WritingModelHighlight: Codable, Identifiable, Hashable, Sendable {
    public var id: String { "\(phrase)|\(meaningHint)" }
    public let phrase: String
    public let meaningHint: String

    public init(phrase: String, meaningHint: String = "") {
        self.phrase = DataDomainUtil.trimWS(phrase)
        self.meaningHint = DataDomainUtil.trimWS(meaningHint)
    }

    private enum CodingKeys: String, CodingKey {
        case phrase, meaningHint = "meaning_hint"
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.init(phrase: c.decStr(.phrase), meaningHint: c.decStr(.meaningHint))
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(phrase, forKey: .phrase)
        try c.encode(meaningHint, forKey: .meaningHint)
    }
}

public struct WritingReusablePattern: Codable, Identifiable, Hashable, Sendable {
    public var id: String { "\(pattern)|\(example)" }
    public let pattern: String
    public let example: String
    public let usage: String

    public init(pattern: String, example: String = "", usage: String = "") {
        self.pattern = DataDomainUtil.trimWS(pattern)
        self.example = DataDomainUtil.trimWS(example)
        self.usage = DataDomainUtil.trimWS(usage)
    }

    private enum CodingKeys: String, CodingKey {
        case pattern, example, usage
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.init(pattern: c.decStr(.pattern), example: c.decStr(.example), usage: c.decStr(.usage))
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(pattern, forKey: .pattern)
        if !example.isEmpty { try c.encode(example, forKey: .example) }
        if !usage.isEmpty { try c.encode(usage, forKey: .usage) }
    }
}

public struct WritingModelParagraph: Codable, Identifiable, Hashable, Sendable {
    public var id: String { "\(roleKind)|\(roleLabel)|\(text.prefix(24))" }
    public let roleLabel: String, roleKind: String, text: String
    public internal(set) var highlights: [WritingModelHighlight] = []
    private enum CodingKeys: String, CodingKey { case text, highlights, roleLabel = "role_label", roleKind = "role_kind" }
}

extension WritingModelParagraph {
    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        roleLabel = c.decStr(.roleLabel); roleKind = c.decStr(.roleKind, "body1"); text = c.decStr(.text)
        highlights = c.decLossy(WritingModelHighlight.self, .highlights).filter { !$0.phrase.isEmpty }
    }
    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self); try c.encode(text, forKey: .text); try c.encode(highlights, forKey: .highlights)
    }
}

public struct WritingModelEssay: Codable, Hashable, Sendable {
    public internal(set) var title: String = "", wordCount: Int = 0, paragraphCount: Int = 0, paragraphs: [WritingModelParagraph] = []
    public internal(set) var reusablePatterns: [WritingReusablePattern] = []
    public var isEmpty: Bool { paragraphs.isEmpty && reusablePatterns.isEmpty }
    static let empty = WritingModelEssay()

    static func make(
        title: String = "", wordCount: Int = 0, paragraphCount: Int? = nil,
        paragraphs: [WritingModelParagraph] = [], reusablePatterns: [WritingReusablePattern] = []
    ) -> Self {
        let wc = wordCount > 0 ? wordCount : paragraphs.reduce(0) { $0 + $1.text.split(whereSeparator: \.isWhitespace).count }
        let resolved = paragraphCount ?? paragraphs.count
        return WritingModelEssay(
            title: title, wordCount: wc, paragraphCount: resolved > 0 ? resolved : paragraphs.count,
            paragraphs: paragraphs, reusablePatterns: reusablePatterns
        )
    }

    private enum CodingKeys: String, CodingKey {
        case title, paragraphs, wordCount = "word_count", paragraphCount = "paragraph_count"
        case reusablePatterns = "reusable_patterns"
    }
}

extension WritingModelEssay {
    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let paras = c.decLossy(WritingModelParagraph.self, .paragraphs), rawP = c.decInt(.paragraphCount) ?? 0
        let patterns = c.decLossy(WritingReusablePattern.self, .reusablePatterns)
        self = Self.make(
            title: c.decStr(.title), wordCount: c.decInt(.wordCount) ?? 0,
            paragraphCount: rawP > 0 ? rawP : paras.count, paragraphs: paras, reusablePatterns: patterns
        )
    }
    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(paragraphs, forKey: .paragraphs)
        if !reusablePatterns.isEmpty { try c.encode(reusablePatterns, forKey: .reusablePatterns) }
    }
}

public struct WritingParagraphSentenceGroup: Identifiable, Hashable, Sendable {
    public var id: Int { paragraphIndex }
    public let paragraphIndex: Int, sentences: [WritingSentenceReview]
}

public struct WritingReviewPayload: Codable, Hashable, Sendable {
    public internal(set) var schemaVersion: Int = 1, structuralTag: String = "", executiveDiagnosis: String = ""
    public internal(set) var criteria: [ReviewCriterionFeedback] = [], sentences: [WritingSentenceReview] = []
    public internal(set) var modelEssay: WritingModelEssay = .empty, nextRules: [ReviewNextRule] = []

    public var isEmpty: Bool { DataDomainUtil.isBlank(executiveDiagnosis) && criteria.isEmpty && sentences.isEmpty && modelEssay.isEmpty && nextRules.isEmpty }
    public var firstExpandableSentenceIndex: Int? { sentences.first(where: \.hasExpandableContent)?.index }

    public var sentencesGroupedByParagraph: [WritingParagraphSentenceGroup] {
        var order: [Int] = [], grouped: [Int: [WritingSentenceReview]] = [:]
        for s in sentences {
            let p = max(1, s.paragraphIndex)
            if grouped[p] == nil { order.append(p) }
            grouped[p, default: []].append(s)
        }
        return order.map { WritingParagraphSentenceGroup(paragraphIndex: $0, sentences: grouped[$0] ?? []) }
    }

    private enum CodingKeys: String, CodingKey {
        case criteria, sentences, schemaVersion = "schema_version", structuralTag = "structural_tag"
        case executiveDiagnosis = "executive_diagnosis", modelEssay = "model_essay", nextRules = "next_rules"
    }

    public static func decode(from json: String) -> WritingReviewPayload? {
        DataDomainUtil.decodeNonEmptyPayload(Self.self, from: json) { $0.schemaVersion > 0 && !$0.isEmpty }
    }

    public func validateAlignment(against essayText: String) -> [String] {
        var errors: [String] = [], seen = Set<Int>(), cursor = essayText.startIndex
        for s in sentences {
            let pfx = "Sentence #\(s.index): ", orig = s.original
            if !seen.insert(s.index).inserted { errors.append("\(pfx)duplicate sentence index") }
            if DataDomainUtil.isBlank(orig) {
                errors.append("\(pfx)original text is empty")
            } else if !essayText.isEmpty {
                if let r = essayText.range(of: orig, range: cursor..<essayText.endIndex) { cursor = r.upperBound }
                else {
                    errors.append(essayText.range(of: orig) != nil
                        ? "\(pfx)original appears out of order or overlaps an earlier sentence"
                        : "\(pfx)original is not a verbatim substring of essay_text: \"\(orig.prefix(64))\"")
                }
            }
            var claimed: [Range<String.Index>] = []
            for fix in s.inlineFixes {
                DataDomainUtil.validateNonOverlappingSlice(
                    fix.originalSlice, in: orig, claimed: &claimed,
                    emptyMessage: "\(pfx)inline_fix has empty original_slice",
                    overlapMessage: "\(pfx)inline_fix original_slice \"\(fix.originalSlice)\" overlaps another inline_fix",
                    missingMessage: "\(pfx)inline_fix original_slice \"\(fix.originalSlice)\" is not a verbatim substring of sentence original",
                    into: &errors
                )
            }
            for clip in s.clippablePhrases {
                let phrase = clip.phrase
                guard !DataDomainUtil.isBlank(phrase) else { errors.append("\(pfx)clippable_phrase has empty phrase"); continue }
                if !s.band7Rewrite.isEmpty && s.band7Rewrite.range(of: phrase) == nil {
                    errors.append("\(pfx)clippable_phrase \"\(phrase)\" is not a verbatim substring of band7_rewrite")
                }
                if DataDomainUtil.isBlank(clip.context) { errors.append("\(pfx)clippable_phrase \"\(phrase)\" has empty context") }
                else if clip.context.range(of: phrase) == nil { errors.append("\(pfx)clippable_phrase \"\(phrase)\" is not a verbatim substring of its context") }
            }
        }
        for (idx, p) in modelEssay.paragraphs.enumerated() {
            let lbl = p.roleLabel.isEmpty ? "#\(idx + 1)" : p.roleLabel
            for h in p.highlights {
                if DataDomainUtil.isBlank(h.phrase) {
                    errors.append("Model paragraph \(lbl): highlight phrase is empty")
                } else {
                    if p.text.range(of: h.phrase) == nil {
                        errors.append("Model paragraph \(lbl): highlight \"\(h.phrase)\" is not a verbatim substring of paragraph text")
                    }
                    if DataDomainUtil.isBlank(h.meaningHint) {
                        errors.append("Model paragraph \(lbl): highlight \"\(h.phrase)\" has empty meaning_hint")
                    }
                }
            }
        }
        let paragraphTexts = modelEssay.paragraphs.map(\.text)
        for (idx, item) in modelEssay.reusablePatterns.enumerated() {
            let lbl = "Reusable pattern #\(idx + 1): "
            if DataDomainUtil.isBlank(item.pattern) {
                errors.append("\(lbl)pattern is empty")
            }
            if !DataDomainUtil.isBlank(item.example), !paragraphTexts.isEmpty,
               !paragraphTexts.contains(where: { $0.range(of: item.example) != nil })
            {
                errors.append("\(lbl)example is not a verbatim substring of any model_essay paragraph: \"\(item.example.prefix(64))\"")
            }
        }
        return errors
    }

    private static let sentenceAbbreviations = DataDomainUtil.wordSet("mr. mrs. ms. dr. prof. sr. jr. fig. no. st. e.g. i.e. etc. vs. u.s. u.k.")

    internal static func splitParagraphSentences(_ para: String) -> [String] {
        guard let t = DataDomainUtil.nonEmpty(para) else { return [] }
        var out: [String] = [], (start, cur) = (t.startIndex, t.startIndex)
        while cur < t.endIndex {
            let ch = t[cur]
            if ch == "." || ch == "!" || ch == "?" {
                var endAfter = t.index(after: cur)
                while endAfter < t.endIndex && (t[endAfter] == "\"" || t[endAfter] == "”" || t[endAfter] == ")") { endAfter = t.index(after: endAfter) }
                let isDec = ch == "." && cur > t.startIndex && t[t.index(before: cur)].isNumber && endAfter < t.endIndex && t[endAfter].isNumber
                let prevTok = t[start..<endAfter].split(whereSeparator: \.isWhitespace).last.map { $0.lowercased() } ?? ""
                if !isDec && !(ch == "." && sentenceAbbreviations.contains(prevTok)) && (endAfter == t.endIndex || t[endAfter].isWhitespace) {
                    if let cand = DataDomainUtil.nonEmpty(String(t[start..<endAfter])) { out.append(cand) }
                    var next = endAfter
                    while next < t.endIndex && t[next].isWhitespace { next = t.index(after: next) }
                    start = next; cur = next; continue
                }
            }
            cur = t.index(after: cur)
        }
        if start < t.endIndex, let tail = DataDomainUtil.nonEmpty(String(t[start...])) { out.append(tail) }
        return out
    }
}

extension WritingReviewPayload {
    private struct EncodedCriterion: Encodable { let code: String, summary: String }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        schemaVersion = c.decInt(.schemaVersion) ?? 1; structuralTag = c.decStr(.structuralTag)
        executiveDiagnosis = c.decStr(.executiveDiagnosis); criteria = c.decLossy(ReviewCriterionFeedback.self, .criteria)
        sentences = c.decLossy(WritingSentenceReview.self, .sentences); modelEssay = (try? c.opt(.modelEssay)) ?? .empty
        nextRules = c.decLossy(ReviewNextRule.self, .nextRules)
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(schemaVersion, forKey: .schemaVersion); try c.encode(executiveDiagnosis, forKey: .executiveDiagnosis)
        try c.encode(criteria.map { EncodedCriterion(code: $0.code, summary: $0.summary) }, forKey: .criteria)
        try c.encode(sentences, forKey: .sentences); try c.encode(modelEssay, forKey: .modelEssay); try c.encode(nextRules, forKey: .nextRules)
    }
}
