import Foundation

public enum WritingErrorCategory: String, Codable, CaseIterable, Identifiable, Hashable, Sendable {
    case spelling = "spelling"
    case grammar = "grammar"
    case lexical = "lexical"
    case cohesion = "cohesion"
    case taskData = "task_data"

    public var id: String { rawValue }
    public var displayName: String {
        switch self {
        case .spelling: return "拼写"
        case .grammar: return "语法"
        case .lexical: return "用词"
        case .cohesion: return "衔接"
        case .taskData: return "数据/任务"
        }
    }

    public init(from decoder: Decoder) throws {
        switch DataDomainUtil.trimWS((try? decoder.singleValueContainer().decode(String.self)) ?? "").lowercased() {
        case "spelling": self = .spelling
        case "grammar": self = .grammar
        case "lexical", "vocab", "vocabulary": self = .lexical
        case "cohesion", "coherence": self = .cohesion
        case "task_data", "taskdata", "task", "data": self = .taskData
        default: self = .lexical
        }
    }
}

public struct WritingInlineFix: Codable, Identifiable, Hashable, Sendable {
    public let id: String
    public let originalSlice: String
    public let replacement: String
    public let category: WritingErrorCategory
    public let note: String

    public init(
        id: String? = nil, originalSlice: String, replacement: String, category: WritingErrorCategory = .lexical, note: String = ""
    ) {
        let trimmedId = DataDomainUtil.trimWS(id ?? "")
        self.id = trimmedId.isEmpty
            ? Self.derivedId(category: category, originalSlice: originalSlice, replacement: replacement) : trimmedId
        self.originalSlice = originalSlice
        self.replacement = replacement
        self.category = category
        self.note = note
    }

    public static func derivedId(category: WritingErrorCategory, originalSlice: String, replacement: String) -> String {
        "\(category.rawValue)|\(originalSlice)|\(replacement)"
    }

    private enum CodingKeys: String, CodingKey {
        case id, replacement, category, note
        case originalSlice = "original_slice"
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.init(
            id: DataDomainUtil.decOptStr(c, .id), originalSlice: DataDomainUtil.decStr(c, .originalSlice),
            replacement: DataDomainUtil.decStr(c, .replacement),
            category: (try? c.decodeIfPresent(WritingErrorCategory.self, forKey: .category)) ?? .lexical,
            note: DataDomainUtil.decStr(c, .note)
        )
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        if !id.isEmpty && id != Self.derivedId(category: category, originalSlice: originalSlice, replacement: replacement) {
            try c.encode(id, forKey: .id)
        }
        try c.encode(originalSlice, forKey: .originalSlice)
        try c.encode(replacement, forKey: .replacement)
        try c.encode(category, forKey: .category)
        if !note.isEmpty { try c.encode(note, forKey: .note) }
    }
}

public struct WritingClippablePhrase: Codable, Identifiable, Hashable, Sendable {
    public var id: String { "\(phrase)|\(context)" }
    public let phrase: String
    public let context: String
    public internal(set) var meaningHint: String = ""

    private enum CodingKeys: String, CodingKey {
        case phrase, context
        case meaningHint = "meaning_hint"
    }
}

extension WritingClippablePhrase {
    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        phrase = DataDomainUtil.decStr(c, .phrase)
        context = DataDomainUtil.decStr(c, .context)
        meaningHint = DataDomainUtil.decStr(c, .meaningHint)
    }
}

public struct WritingCriterionFeedback: Codable, Identifiable, Hashable, Sendable {
    public var id: String { code }
    public let code: String
    public internal(set) var score: Double? = nil
    public internal(set) var summary: String = ""
    public internal(set) var codeTokens: [String] = []

    public var displayName: String {
        ["TA": "任务完成", "TR": "任务回应", "CC": "连贯衔接", "LR": "词汇资源", "GRA": "语法准确"][code.uppercased()] ?? code
    }

    private enum CodingKeys: String, CodingKey {
        case code, score, summary
        case codeTokens = "code_tokens"
    }
    private enum LegacyCodingKeys: String, CodingKey { case tokens }
}

extension WritingCriterionFeedback {
    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        code = DataDomainUtil.trimWS(DataDomainUtil.decStr(c, .code)).uppercased()
        score = c.decodeLenientDoubleIfPresent(forKey: .score).flatMap { $0.isFinite ? $0 : nil }
        summary = DataDomainUtil.decStr(c, .summary)
        codeTokens = DataDomainUtil.decLossyFallback(String.self, c, .codeTokens, decoder, fallback: LegacyCodingKeys.tokens)
    }
}

public struct WritingSentenceReview: Codable, Identifiable, Hashable, Sendable {
    public var id: Int { index }
    public let index: Int
    public internal(set) var paragraphIndex: Int = 1
    public let original: String
    public internal(set) var inlineFixes: [WritingInlineFix] = []
    public internal(set) var band7Rewrite: String = ""
    public internal(set) var rationale: String = ""
    public internal(set) var clippablePhrases: [WritingClippablePhrase] = []

    public var hasRewrite: Bool { !DataDomainUtil.trimWS(band7Rewrite).isEmpty }
    public var detailedInlineFixes: [WritingInlineFix] { inlineFixes.filter { !DataDomainUtil.trimWS($0.note).isEmpty } }
    public var hasExpandableContent: Bool { hasRewrite || !DataDomainUtil.trimWS(rationale).isEmpty || !detailedInlineFixes.isEmpty }

    private enum CodingKeys: String, CodingKey {
        case index, original, rationale
        case paragraphIndex = "paragraph_index"
        case inlineFixes = "inline_fixes"
        case band7Rewrite = "band7_rewrite"
        case clippablePhrases = "clippable_phrases"
    }
    private enum LegacyCodingKeys: String, CodingKey { case spans }
}

extension WritingSentenceReview {
    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        index = c.decodeLenientIntIfPresent(forKey: .index) ?? 0
        paragraphIndex = max(1, c.decodeLenientIntIfPresent(forKey: .paragraphIndex) ?? 1)
        original = DataDomainUtil.decStr(c, .original)
        inlineFixes = DataDomainUtil.decLossyFallback(WritingInlineFix.self, c, .inlineFixes, decoder, fallback: LegacyCodingKeys.spans)
        band7Rewrite = DataDomainUtil.decStr(c, .band7Rewrite)
        rationale = DataDomainUtil.decStr(c, .rationale)
        clippablePhrases = c.decodeLossyArrayIfPresent(WritingClippablePhrase.self, forKey: .clippablePhrases)
    }
}

public struct WritingModelParagraph: Codable, Identifiable, Hashable, Sendable {
    public var id: String { "\(roleKind)|\(roleLabel)|\(text.prefix(24))" }
    public let roleLabel: String
    public let roleKind: String
    public let text: String
    public internal(set) var highlights: [String] = []

    private enum CodingKeys: String, CodingKey {
        case text, highlights
        case roleLabel = "role_label"
        case roleKind = "role_kind"
    }
    private struct HighlightElement: Decodable {
        let phrase: String
        init(from decoder: Decoder) throws {
            if let s = try? decoder.singleValueContainer().decode(String.self) { phrase = s }
            else {
                enum Keys: String, CodingKey { case phrase }
                phrase = DataDomainUtil.decStr(try decoder.container(keyedBy: Keys.self), .phrase)
            }
        }
    }
}

extension WritingModelParagraph {
    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        roleLabel = DataDomainUtil.decStr(c, .roleLabel)
        roleKind = DataDomainUtil.decStr(c, .roleKind, default: "body1")
        text = DataDomainUtil.decStr(c, .text)
        highlights = c.decodeLossyArrayIfPresent(HighlightElement.self, forKey: .highlights)
            .map(\.phrase).filter { !DataDomainUtil.trimWS($0).isEmpty }
    }
}

public struct WritingModelEssay: Codable, Hashable, Sendable {
    public internal(set) var title: String = ""
    public internal(set) var wordCount: Int = 0
    public internal(set) var paragraphCount: Int = 0
    public internal(set) var paragraphs: [WritingModelParagraph] = []

    public var isEmpty: Bool { paragraphs.isEmpty }
    static let empty = WritingModelEssay()

    static func make(
        title: String = "", wordCount: Int = 0, paragraphCount: Int? = nil, paragraphs: [WritingModelParagraph] = []
    ) -> Self {
        let wc = wordCount > 0 ? wordCount : paragraphs.reduce(0) { $0 + $1.text.split(whereSeparator: \.isWhitespace).count }
        let resolved = paragraphCount ?? paragraphs.count
        return WritingModelEssay(
            title: title, wordCount: wc, paragraphCount: resolved > 0 ? resolved : paragraphs.count, paragraphs: paragraphs
        )
    }

    private enum CodingKeys: String, CodingKey {
        case title, paragraphs
        case wordCount = "word_count"
        case paragraphCount = "paragraph_count"
    }
}

extension WritingModelEssay {
    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let paras = c.decodeLossyArrayIfPresent(WritingModelParagraph.self, forKey: .paragraphs)
        let rawP = c.decodeLenientIntIfPresent(forKey: .paragraphCount) ?? 0
        self = Self.make(
            title: DataDomainUtil.decStr(c, .title), wordCount: c.decodeLenientIntIfPresent(forKey: .wordCount) ?? 0,
            paragraphCount: rawP > 0 ? rawP : paras.count, paragraphs: paras
        )
    }
}

public struct WritingNextRule: Codable, Identifiable, Hashable, Sendable {
    public var id: String { "\(title)|\(detail)" }
    public let title: String
    public let detail: String

    private enum CodingKeys: String, CodingKey { case title, detail }
    private enum LegacyCodingKeys: String, CodingKey { case rule }
}

extension WritingNextRule {
    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        title = DataDomainUtil.decStr(c, .title)
        let d = DataDomainUtil.decStr(c, .detail)
        detail = !d.isEmpty ? d
            : ((try? decoder.container(keyedBy: LegacyCodingKeys.self)).map { DataDomainUtil.decStr($0, .rule) } ?? "")
    }
}

public struct WritingParagraphSentenceGroup: Identifiable, Hashable, Sendable {
    public var id: Int { paragraphIndex }
    public let paragraphIndex: Int
    public let sentences: [WritingSentenceReview]
}

public struct WritingReviewPayload: Codable, Hashable, Sendable {
    public internal(set) var schemaVersion: Int = 1
    public internal(set) var structuralTag: String = ""
    public internal(set) var executiveDiagnosis: String = ""
    public internal(set) var criteria: [WritingCriterionFeedback] = []
    public internal(set) var sentences: [WritingSentenceReview] = []
    public internal(set) var modelEssay: WritingModelEssay = .empty
    public internal(set) var nextRules: [WritingNextRule] = []

    public var isEmpty: Bool {
        DataDomainUtil.trimWS(executiveDiagnosis).isEmpty && criteria.isEmpty
            && sentences.isEmpty && modelEssay.isEmpty && nextRules.isEmpty
    }
    public var firstExpandableSentenceIndex: Int? { sentences.first(where: \.hasExpandableContent)?.index }

    public var sentencesGroupedByParagraph: [WritingParagraphSentenceGroup] {
        var order: [Int] = []
        var grouped: [Int: [WritingSentenceReview]] = [:]
        for s in sentences {
            let p = max(1, s.paragraphIndex)
            if grouped[p] == nil { order.append(p) }
            grouped[p, default: []].append(s)
        }
        return order.map { WritingParagraphSentenceGroup(paragraphIndex: $0, sentences: grouped[$0] ?? []) }
    }

    private enum CodingKeys: String, CodingKey {
        case criteria, sentences
        case schemaVersion = "schema_version"
        case structuralTag = "structural_tag"
        case executiveDiagnosis = "executive_diagnosis"
        case modelEssay = "model_essay"
        case nextRules = "next_rules"
    }
    private enum LegacyCodingKeys: String, CodingKey { case nextEssayRules = "next_essay_rules" }

    public static func decode(from json: String) -> WritingReviewPayload? {
        DataDomainUtil.decodeNonEmptyPayload(Self.self, from: json) { $0.schemaVersion > 0 && !$0.isEmpty }
    }
    public func encodeToJSON() -> String { DataDomainUtil.encodeSortedJSON(self) }

    public func validateAlignment(against essayText: String) -> [String] {
        var errors: [String] = []
        var seen = Set<Int>()
        var cursor = essayText.startIndex
        for s in sentences {
            let pfx = "Sentence #\(s.index): "
            if !seen.insert(s.index).inserted { errors.append("\(pfx)duplicate sentence index") }
            let orig = s.original
            if DataDomainUtil.trimWS(orig).isEmpty { errors.append("\(pfx)original text is empty") }
            else if !essayText.isEmpty {
                if let r = essayText.range(of: orig, range: cursor..<essayText.endIndex) { cursor = r.upperBound }
                else {
                    errors.append(essayText.range(of: orig) != nil
                        ? "\(pfx)original appears out of order or overlaps an earlier sentence"
                        : "\(pfx)original is not a verbatim substring of essay_text: \"\(orig.prefix(64))\"")
                }
            }
            var claimed: [Range<String.Index>] = []
            for fix in s.inlineFixes {
                let slice = fix.originalSlice
                if DataDomainUtil.trimWS(slice).isEmpty { errors.append("\(pfx)inline_fix has empty original_slice") }
                else if let m = DataDomainUtil.findFirstNonOverlappingRange(of: slice, in: orig, excluding: claimed) { claimed.append(m) }
                else {
                    errors.append(orig.range(of: slice) != nil
                        ? "\(pfx)inline_fix original_slice \"\(slice)\" overlaps another inline_fix"
                        : "\(pfx)inline_fix original_slice \"\(slice)\" is not a verbatim substring of sentence original")
                }
            }
            for clip in s.clippablePhrases {
                let phrase = clip.phrase
                guard !DataDomainUtil.trimWS(phrase).isEmpty else {
                    errors.append("\(pfx)clippable_phrase has empty phrase")
                    continue
                }
                if !s.band7Rewrite.isEmpty && s.band7Rewrite.range(of: phrase) == nil {
                    errors.append("\(pfx)clippable_phrase \"\(phrase)\" is not a verbatim substring of band7_rewrite")
                }
                if DataDomainUtil.trimWS(clip.context).isEmpty {
                    errors.append("\(pfx)clippable_phrase \"\(phrase)\" has empty context")
                } else if clip.context.range(of: phrase) == nil {
                    errors.append("\(pfx)clippable_phrase \"\(phrase)\" is not a verbatim substring of its context")
                }
            }
        }
        for (idx, p) in modelEssay.paragraphs.enumerated() {
            let lbl = p.roleLabel.isEmpty ? "#\(idx + 1)" : p.roleLabel
            for h in p.highlights {
                if DataDomainUtil.trimWS(h).isEmpty { errors.append("Model paragraph \(lbl): highlight string is empty") }
                else if p.text.range(of: h) == nil {
                    errors.append("Model paragraph \(lbl): highlight \"\(h)\" is not a verbatim substring of paragraph text")
                }
            }
        }
        return errors
    }

    // MARK: - Section-Aware Legacy Markdown Fallback Parser

    public static func fallback(from submission: WritingSubmission) -> WritingReviewPayload? {
        let rawMd = DataDomainUtil.trimWS(submission.feedbackMd)
        guard !rawMd.isEmpty else { return nil }
        let sections = splitMarkdownSections(rawMd)
        let essaySentences = splitEssayIntoSentences(submission.essayText)
        var exec = ""
        var criteria: [WritingCriterionFeedback] = []
        var notes: [(quoted: String, rewrite: String, rationale: String, rawRationale: String)] = []
        var modelEssay = WritingModelEssay.empty
        var nextRules: [WritingNextRule] = []
        let headingRules: [(String, [String])] = [
            ("criteria", ["四项评分", "评分", "扣分点", "维度"]), ("sentences", ["逐句", "纠错", "升档改写", "句级"]),
            ("model", ["示范重构", "示范范文", "范文", "model essay"]), ("rules", ["硬规矩", "下次", "提分", "行动"]),
            ("exec", ["总体诊断", "总评", "综合评价", "overview", "summary"]),
        ]

        if sections.isEmpty {
            exec = stripMD(rawMd)
        } else {
            for sec in sections {
                let body = DataDomainUtil.trimWS(sec.body)
                guard !body.isEmpty else { continue }
                let low = sec.heading.lowercased()
                let kind = headingRules.first { $0.1.contains(where: low.contains) }?.0 ?? "other"
                switch kind {
                case "criteria": criteria.append(contentsOf: parseCriteriaSection(body, submission: submission))
                case "sentences": notes.append(contentsOf: parseSentenceSection(body))
                case "model":
                    let m = parseModelEssaySection(heading: sec.heading, body: body)
                    if !m.isEmpty { modelEssay = m }
                case "rules": nextRules.append(contentsOf: parseNextRulesSection(body))
                default:
                    if kind == "exec" || exec.isEmpty {
                        let cleaned = stripMD(body)
                        if !cleaned.isEmpty { exec = exec.isEmpty ? cleaned : "\(exec)\n\(cleaned)" }
                    }
                }
            }
        }
        let sentences = alignLegacyBullets(notes, to: essaySentences)
        let paraCount = essaySentences.map(\.paragraphIndex).max() ?? 0
        let tag = (paraCount == 1 && (submission.wordCount >= 100 || rawMd.contains("未分段") || rawMd.contains("一段流")))
            ? "整篇未分段" : ""
        let payload = WritingReviewPayload(
            schemaVersion: 1, structuralTag: tag, executiveDiagnosis: exec,
            criteria: criteria, sentences: sentences, modelEssay: modelEssay, nextRules: nextRules
        )
        return payload.isEmpty ? nil : payload
    }

    private static let sentenceAbbreviations = DataDomainUtil.wordSet("mr. mrs. ms. dr. prof. e.g. i.e. etc. vs. u.s. u.k.")
    private static let criteriaLineRegex = DataDomainUtil.rx(
        #"^\s*[-*]\s+\*{0,2}(TA|TR|CC|LR|GRA)(?:\s*[（(]\s*([0-9]+(?:\.[0-9]+)?)\s*[）)])?\*{0,2}\s*[：:]\s*(.+)$"#
    )
    private static let codeTokenRegex = DataDomainUtil.rx(#"`([^`]+)`(?:\s*(?:→|->)\s*`([^`]+)`)?"#)
    private static let sentenceBulletRegex = DataDomainUtil.rx(
        #"^\s*[-*]\s+(?:\*{0,2}[^：:"“”]+[：:]\*{0,2}\s*)?["“]([^"”]+)["”]\s*(?:→|->)\s*["“]([^"”]+)["”](?:\s*[（(](.+)[）)])?\s*$"#
    )
    private static let inlineFixArrowRegex = DataDomainUtil.rx(#"`([^`]+)`\s*(?:→|->)\s*`([^`]+)`"#)
    private static let parenPairRegex = DataDomainUtil.rx(#"（[^）]*）|\([^)]*\)"#)
    private static let modelParenLabelRegex = DataDomainUtil.rx(
        #"^\s*\*{0,2}(?:Paragraph\s*\d+|P\d+|第\s*\d+\s*段)\s*[（(]([^）)]+)[）)]\*{0,2}\s*[：:]\s*(.+)$"#
    )
    private static let modelSimpleLabelRegex = DataDomainUtil.rx(
        #"^\s*\*{0,2}(Paragraph\s*\d+|P\d+|第\s*\d+\s*段|[^：:\n]{1,20})\*{0,2}\s*[：:]\s*(.+)$"#
    )
    private static let nextRuleLineRegex = DataDomainUtil.rx(#"^\s*(?:[-*]|\d+\.)\s+\*{0,2}([^：:*]+)\*{0,2}\s*[：:]\s*(.+)$"#)

    private static func cap(_ m: NSTextCheckingResult, _ idx: Int, in ns: NSString) -> String? {
        guard idx < m.numberOfRanges, m.range(at: idx).location != NSNotFound else { return nil }
        return DataDomainUtil.trimWS(ns.substring(with: m.range(at: idx)))
    }
    private static func stripMD(_ s: String) -> String {
        DataDomainUtil.trimWS(s.replacingOccurrences(of: "**", with: "").replacingOccurrences(of: "`", with: ""))
    }
    private static func normQuotes(_ s: String) -> String {
        s.replacingOccurrences(of: "’", with: "'").replacingOccurrences(of: "‘", with: "'")
            .replacingOccurrences(of: "“", with: "\"").replacingOccurrences(of: "”", with: "\"")
    }

    private static func splitMarkdownSections(_ md: String) -> [(heading: String, body: String)] {
        var sections: [(String, String)] = []
        var heading: String?
        var buf: [String] = []
        for line in md.components(separatedBy: .newlines) {
            let t = line.trimmingCharacters(in: .whitespaces)
            if t.hasPrefix("## ") {
                let joined = buf.joined(separator: "\n")
                if let h = heading { sections.append((h, joined)) }
                else if !DataDomainUtil.trimWS(joined).isEmpty { sections.append(("总体诊断", joined)) }
                heading = DataDomainUtil.trimWS(String(t.dropFirst(3)))
                buf = []
            } else { buf.append(line) }
        }
        if let h = heading { sections.append((h, buf.joined(separator: "\n"))) }
        return sections
    }

    private static func splitEssayIntoSentences(_ essay: String) -> [(paragraphIndex: Int, original: String)] {
        let t = DataDomainUtil.trimWS(essay)
        guard !t.isEmpty else { return [] }
        return t.components(separatedBy: .newlines).map(DataDomainUtil.trimWS).filter { !$0.isEmpty }
            .enumerated().flatMap { off, para in splitParagraphSentences(para).map { (off + 1, $0) } }
    }

    private static func splitParagraphSentences(_ para: String) -> [String] {
        let t = DataDomainUtil.trimWS(para)
        guard !t.isEmpty else { return [] }
        var out: [String] = []
        var start = t.startIndex
        var cur = t.startIndex
        while cur < t.endIndex {
            let ch = t[cur]
            if ch == "." || ch == "!" || ch == "?" {
                var endAfter = t.index(after: cur)
                while endAfter < t.endIndex && (t[endAfter] == "\"" || t[endAfter] == "”" || t[endAfter] == ")") {
                    endAfter = t.index(after: endAfter)
                }
                let isDec = ch == "." && cur > t.startIndex && t[t.index(before: cur)].isNumber
                    && endAfter < t.endIndex && t[endAfter].isNumber
                let prevTok = t[start..<endAfter].split(whereSeparator: \.isWhitespace).last.map { $0.lowercased() } ?? ""
                if !isDec && !(ch == "." && sentenceAbbreviations.contains(prevTok))
                    && (endAfter == t.endIndex || t[endAfter].isWhitespace)
                {
                    let cand = DataDomainUtil.trimWS(String(t[start..<endAfter]))
                    if !cand.isEmpty { out.append(cand) }
                    var next = endAfter
                    while next < t.endIndex && t[next].isWhitespace { next = t.index(after: next) }
                    start = next
                    cur = next
                    continue
                }
            }
            cur = t.index(after: cur)
        }
        if start < t.endIndex {
            let tail = DataDomainUtil.trimWS(String(t[start...]))
            if !tail.isEmpty { out.append(tail) }
        }
        return out
    }

    private static func parseCriteriaSection(_ body: String, submission: WritingSubmission) -> [WritingCriterionFeedback] {
        let fb: [String: Double?] = [
            "TA": submission.trScore, "TR": submission.trScore,
            "CC": submission.ccScore, "LR": submission.lrScore, "GRA": submission.graScore,
        ]
        return body.components(separatedBy: .newlines).compactMap { rawLine in
            let line = rawLine.trimmingCharacters(in: .whitespaces)
            guard !line.isEmpty, let m = DataDomainUtil.firstMatch(criteriaLineRegex, in: line) else { return nil }
            let ns = line as NSString
            let code = (cap(m, 1, in: ns) ?? "").uppercased()
            let score = (cap(m, 2, in: ns).flatMap(Double.init) ?? (fb[code] ?? nil)).flatMap { $0.isFinite ? $0 : nil }
            let rawSum = cap(m, 3, in: ns) ?? ""
            let sumNS = rawSum as NSString
            var seen = Set<String>()
            let tokens: [String] = DataDomainUtil.matches(codeTokenRegex, in: rawSum).compactMap { cm in
                guard let a = cap(cm, 1, in: sumNS), !a.isEmpty else { return nil }
                let tok = cap(cm, 2, in: sumNS).flatMap { $0.isEmpty ? nil : "\(a) → \($0)" } ?? a
                return seen.insert(tok).inserted ? tok : nil
            }
            return WritingCriterionFeedback(code: code, score: score, summary: stripMD(rawSum), codeTokens: tokens)
        }
    }

    private static func parseSentenceSection(
        _ body: String
    ) -> [(quoted: String, rewrite: String, rationale: String, rawRationale: String)] {
        body.components(separatedBy: .newlines).compactMap { rawLine in
            let line = rawLine.trimmingCharacters(in: .whitespaces)
            guard !line.isEmpty, let m = DataDomainUtil.firstMatch(sentenceBulletRegex, in: line) else { return nil }
            let ns = line as NSString
            guard let q = cap(m, 1, in: ns), !q.isEmpty, let r = cap(m, 2, in: ns), !r.isEmpty else { return nil }
            let rawRat = cap(m, 3, in: ns) ?? ""
            return (q, r, stripMD(rawRat), rawRat)
        }
    }

    private static func alignLegacyBullets(
        _ bullets: [(quoted: String, rewrite: String, rationale: String, rawRationale: String)],
        to essaySentences: [(paragraphIndex: Int, original: String)]
    ) -> [WritingSentenceReview] {
        guard !essaySentences.isEmpty else { return [] }
        var matched: [Int: (quoted: String, rewrite: String, rationale: String, rawRationale: String)] = [:]
        var used = Set<Int>()
        for b in bullets {
            let nq = normQuotes(b.quoted)
            let exact = essaySentences.indices.first {
                !used.contains($0) && (essaySentences[$0].original == b.quoted || normQuotes(essaySentences[$0].original) == nq)
            }
            let partial = essaySentences.indices.first {
                !used.contains($0) && (
                    essaySentences[$0].original.contains(b.quoted) || normQuotes(essaySentences[$0].original).contains(nq)
                )
            }
            if let idx = exact ?? partial {
                matched[idx] = b
                used.insert(idx)
            }
        }
        return essaySentences.enumerated().map { off, u in
            let b = matched[off]
            return WritingSentenceReview(
                index: off + 1, paragraphIndex: max(1, u.paragraphIndex), original: u.original,
                inlineFixes: b.map { extractVerifiedInlineFixes(fromRawRationale: $0.rawRationale, sentenceOriginal: u.original) } ?? [],
                band7Rewrite: b?.rewrite ?? "", rationale: b?.rationale ?? ""
            )
        }
    }

    private static func extractVerifiedInlineFixes(fromRawRationale raw: String, sentenceOriginal: String) -> [WritingInlineFix] {
        let ns = raw as NSString
        var claimed: [Range<String.Index>] = []
        var fixes: [WritingInlineFix] = []
        let catRules: [(WritingErrorCategory, [String])] = [
            (.spelling, ["拼写", "拼错"]), (.grammar, ["时态", "冠词", "词性", "语法", "谓语"]),
            (.taskData, ["年份", "年代", "数据", "图外"]), (.cohesion, ["衔接", "指代", "过渡"]),
        ]
        for m in DataDomainUtil.matches(inlineFixArrowRegex, in: raw) {
            guard let w = cap(m, 1, in: ns), !w.isEmpty, let r = cap(m, 2, in: ns), !r.isEmpty,
                  let range = DataDomainUtil.findFirstNonOverlappingRange(of: w, in: sentenceOriginal, excluding: claimed)
            else { continue }
            claimed.append(range)
            let s = max(0, m.range.location - 14)
            let win = ns.substring(with: ns.rangeOfComposedCharacterSequences(
                for: NSRange(location: s, length: max(0, min(ns.length - s, m.range.length + 28)))
            ))
            let cat = catRules.first { $0.1.contains(where: win.contains) }?.0 ?? .lexical
            fixes.append(WritingInlineFix(originalSlice: w, replacement: r, category: cat))
        }
        return fixes
    }

    private static func parseModelEssaySection(heading: String, body: String) -> WritingModelEssay {
        let stripped = DataDomainUtil.trimWS(DataDomainUtil.replaceMatches(parenPairRegex, in: heading, with: ""))
        let title = stripped.isEmpty ? "Band 7.0 示范重构" : stripped
        let defaults = [("intro", "引言"), ("overview", "Overview"), ("body1", "主体一"), ("body2", "主体二")]
        let roles: [([String], String, String)] = [
            (["引言", "intro"], "intro", "引言"), (["概览", "overview", "综述"], "overview", "Overview"),
            (["图一"], "body1", "图一主体"), (["主体一", "body 1", "body1"], "body1", "主体一"),
            (["图二"], "body2", "图二主体"), (["主体二", "body 2", "body2"], "body2", "主体二"),
            (["结论", "conclusion"], "conclusion", "结论"),
        ]
        let lines = body.components(separatedBy: .newlines).map(DataDomainUtil.trimWS).filter { !$0.isEmpty }
        let paragraphs: [WritingModelParagraph] = lines.enumerated().compactMap { idx, line in
            let ns = line as NSString
            let m = DataDomainUtil.firstMatch(modelParenLabelRegex, in: line)
                ?? ((line.hasPrefix("**") || line.hasPrefix("Paragraph") || line.hasPrefix("P"))
                    ? DataDomainUtil.firstMatch(modelSimpleLabelRegex, in: line) : nil)
            let rawLbl = m.flatMap { cap($0, 1, in: ns) } ?? ""
            let txt = stripMD(m.flatMap { cap($0, 2, in: ns) } ?? line)
            guard !txt.isEmpty else { return nil }
            let low = rawLbl.lowercased()
            let role = roles.first { $0.0.contains(where: low.contains) }.map { ($0.1, $0.2) }
                ?? (idx < defaults.count ? defaults[idx] : ("conclusion", "结论"))
            return WritingModelParagraph(roleLabel: role.1, roleKind: role.0, text: txt)
        }
        return WritingModelEssay.make(title: title, paragraphs: paragraphs)
    }

    private static func parseNextRulesSection(_ body: String) -> [WritingNextRule] {
        body.components(separatedBy: .newlines).compactMap { rawLine in
            let line = rawLine.trimmingCharacters(in: .whitespaces)
            guard !line.isEmpty else { return nil }
            if let m = DataDomainUtil.firstMatch(nextRuleLineRegex, in: line) {
                let ns = line as NSString
                let t = stripMD(cap(m, 1, in: ns) ?? "")
                let d = stripMD(cap(m, 2, in: ns) ?? "")
                return (!t.isEmpty || !d.isEmpty) ? WritingNextRule(title: t, detail: d) : nil
            }
            guard line.hasPrefix("- ") || line.hasPrefix("* ") else { return nil }
            let txt = stripMD(String(line.dropFirst(2)))
            return txt.isEmpty ? nil : WritingNextRule(title: "行动建议", detail: txt)
        }
    }
}

extension WritingReviewPayload {
    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        schemaVersion = c.decodeLenientIntIfPresent(forKey: .schemaVersion) ?? 1
        structuralTag = DataDomainUtil.decStr(c, .structuralTag)
        executiveDiagnosis = DataDomainUtil.decStr(c, .executiveDiagnosis)
        criteria = c.decodeLossyArrayIfPresent(WritingCriterionFeedback.self, forKey: .criteria)
        sentences = c.decodeLossyArrayIfPresent(WritingSentenceReview.self, forKey: .sentences)
        modelEssay = (try? c.decodeIfPresent(WritingModelEssay.self, forKey: .modelEssay)) ?? .empty
        nextRules = DataDomainUtil.decLossyFallback(WritingNextRule.self, c, .nextRules, decoder, fallback: LegacyCodingKeys.nextEssayRules)
    }
}

// MARK: - Cached Pure Inline Diff Engine (O(1) Thread-Safe Bounded LRU)

public enum WritingInlineDiffSegmentKind: String, Codable, Hashable, Sendable { case unchanged, removed, added }

public struct WritingInlineDiffSegment: Codable, Hashable, Sendable {
    public let kind: WritingInlineDiffSegmentKind
    public let text: String
}

public enum WritingInlineDiffEngine {
    private struct FixCacheKey: Hashable {
        let original: String
        let fixes: [WritingInlineFix]
    }
    private struct SentencePairKey: Hashable {
        let original: String
        let revised: String
    }
    private struct ASCIITokenSpan {
        let start: Int
        let len: Int
        let hash: UInt64
    }

    private final class BoundedLRU<Key: Hashable, Value> {
        private let lock = UnfairLock()
        private let capacity: Int
        private var storage: [Key: Value] = [:]
        private var order: [Key] = []

        init(capacity: Int) {
            self.capacity = max(16, capacity)
            storage.reserveCapacity(self.capacity)
            order.reserveCapacity(self.capacity)
        }
        @inline(__always) func get(_ key: Key) -> Value? { lock.withLock { storage.isEmpty ? nil : storage[key] } }
        @inline(__always) func getOrInsert(_ key: Key, compute: () -> Value) -> Value {
            if let hit = get(key) { return hit }
            let val = compute()
            lock.withLock {
                if storage[key] == nil {
                    if storage.count >= capacity, !order.isEmpty {
                        let evict = max(1, capacity / 8)
                        for old in order.prefix(evict) { storage.removeValue(forKey: old) }
                        order.removeFirst(min(evict, order.count))
                    }
                    order.append(key)
                }
                storage[key] = val
            }
            return val
        }
        func removeAll() {
            lock.withLock {
                storage.removeAll(keepingCapacity: true)
                order.removeAll(keepingCapacity: true)
            }
        }
    }

    private static let fixSegmentsCache = BoundedLRU<FixCacheKey, [WritingInlineDiffSegment]>(capacity: 512)
    private static let fixAttributedCache = BoundedLRU<FixCacheKey, AttributedString>(capacity: 512)
    private static let pairSegmentsCache = BoundedLRU<SentencePairKey, [WritingInlineDiffSegment]>(capacity: 512)
    private static let pairAttributedCache = BoundedLRU<SentencePairKey, AttributedString>(capacity: 512)
    private static let maxWordDiffTokens = 160
    private static let removedAttrs: AttributeContainer = {
        var c = AttributeContainer()
        c.inlinePresentationIntent = .strikethrough
        return c
    }()
    private static let addedAttrs: AttributeContainer = {
        var c = AttributeContainer()
        c.inlinePresentationIntent = .stronglyEmphasized
        return c
    }()

    public static func clearCache() {
        fixSegmentsCache.removeAll()
        fixAttributedCache.removeAll()
        pairSegmentsCache.removeAll()
        pairAttributedCache.removeAll()
    }

    public static func diffSegments(original: String, fixes: [WritingInlineFix]) -> [WritingInlineDiffSegment] {
        guard !original.isEmpty else { return [] }
        guard !fixes.isEmpty else { return [.init(kind: .unchanged, text: original)] }
        return fixSegmentsCache.getOrInsert(FixCacheKey(original: original, fixes: fixes)) {
            computeFixSegments(original: original, fixes: fixes)
        }
    }

    public static func attributedSentence(original: String, fixes: [WritingInlineFix]) -> AttributedString {
        guard !original.isEmpty else { return AttributedString() }
        let key = FixCacheKey(original: original, fixes: fixes)
        return fixAttributedCache.getOrInsert(key) {
            if fixes.isEmpty { return AttributedString(original) }
            if let cached = fixSegmentsCache.get(key) { return renderAttributed(from: cached) }
            return computeFixAttributedASCII(original: original, fixes: fixes)
                ?? renderAttributed(from: computeFixSegments(original: original, fixes: fixes))
        }
    }

    public static func diffSentence(original: String, revised: String) -> [WritingInlineDiffSegment] {
        if original == revised { return original.isEmpty ? [] : [.init(kind: .unchanged, text: original)] }
        return pairSegmentsCache.getOrInsert(SentencePairKey(original: original, revised: revised)) {
            computeWordLCSDiff(original: original, revised: revised)
        }
    }

    public static func attributedSentence(original: String, revised: String) -> AttributedString {
        let key = SentencePairKey(original: original, revised: revised)
        return pairAttributedCache.getOrInsert(key) {
            if original == revised { return original.isEmpty ? AttributedString() : AttributedString(original) }
            if let cached = pairSegmentsCache.get(key) { return renderAttributed(from: cached) }
            return computeWordLCSAttributedASCII(original: original, revised: revised)
                ?? renderAttributed(from: computeWordLCSDiff(original: original, revised: revised))
        }
    }

    // MARK: - Attributed Rendering

    @inline(__always)
    private static func applyASCIISpans(to result: inout AttributedString, spans: [(lo: Int, hi: Int, isRemoved: Bool)]) {
        var off = 0
        var idx = result.startIndex
        for sp in spans {
            let s = result.unicodeScalars.index(idx, offsetBy: sp.lo - off)
            let e = result.unicodeScalars.index(s, offsetBy: sp.hi - sp.lo)
            idx = e
            off = sp.hi
            result[s..<e].setAttributes(sp.isRemoved ? removedAttrs : addedAttrs)
        }
    }

    private static func renderAttributedASCII(bytes: [UInt8], spans: [(lo: Int, hi: Int, isRemoved: Bool)]) -> AttributedString {
        guard !bytes.isEmpty else { return AttributedString() }
        var result = AttributedString(String(decoding: bytes, as: UTF8.self))
        if !spans.isEmpty { applyASCIISpans(to: &result, spans: spans) }
        return result
    }

    private static func renderAttributed(from segments: [WritingInlineDiffSegment]) -> AttributedString {
        var combined = ""
        combined.reserveCapacity(segments.reduce(0) { $0 + $1.text.utf8.count })
        var spans: [(lo: Int, hi: Int, isRemoved: Bool)] = []
        var ranges: [(Range<String.Index>, Bool)] = []
        var byteOff = 0
        var allASCII = true
        for s in segments where !s.text.isEmpty {
            let len = s.text.utf8.count
            if allASCII && !DataDomainUtil.isPureASCII(s.text) { allASCII = false }
            let start = combined.endIndex
            combined.append(s.text)
            if s.kind != .unchanged {
                spans.append((byteOff, byteOff + len, s.kind == .removed))
                ranges.append((start..<combined.endIndex, s.kind == .removed))
            }
            byteOff += len
        }
        guard !combined.isEmpty else { return AttributedString() }
        var result = AttributedString(combined)
        guard !spans.isEmpty else { return result }
        if allASCII {
            applyASCIISpans(to: &result, spans: spans)
        } else if #available(macOS 26, *) {
            var off = 0
            var idx = result.startIndex
            for sp in spans {
                let s = result.utf8.index(idx, offsetBy: sp.lo - off)
                let e = result.utf8.index(s, offsetBy: sp.hi - sp.lo)
                idx = e
                off = sp.hi
                result[s..<e].setAttributes(sp.isRemoved ? removedAttrs : addedAttrs)
            }
        } else {
            for (r, isRem) in ranges {
                if let s = AttributedString.Index(r.lowerBound, within: result),
                   let e = AttributedString.Index(r.upperBound, within: result)
                { result[s..<e].setAttributes(isRem ? removedAttrs : addedAttrs) }
            }
        }
        return result
    }

    // MARK: - Inline Fixes Diff

    private static func computeFixAttributedASCII(original: String, fixes: [WritingInlineFix]) -> AttributedString? {
        guard DataDomainUtil.isPureASCII(original) else { return nil }
        var matches: [(start: Int, end: Int, replacement: String)] = []
        var claimed: [(Int, Int)] = []
        matches.reserveCapacity(fixes.count)
        claimed.reserveCapacity(fixes.count)
        var extraBytes = 0
        for fix in fixes {
            let needle = DataDomainUtil.trimWS(fix.originalSlice)
            guard !needle.isEmpty else { continue }
            guard DataDomainUtil.isPureASCII(needle) else { return nil }
            let rep = DataDomainUtil.trimWS(fix.replacement)
            if !rep.isEmpty && !DataDomainUtil.isPureASCII(rep) { return nil }
            if let (s, e) = findNonOverlappingASCII(needle: needle, in: original, existing: claimed) {
                matches.append((s, e, rep))
                claimed.append((s, e))
                if !rep.isEmpty { extraBytes += 1 + rep.utf8.count }
            }
        }
        guard !matches.isEmpty else { return AttributedString(original) }
        if matches.count > 1 { matches.sort { $0.start < $1.start } }
        var copy = original
        return copy.withUTF8 { buf in
            var out: [UInt8] = []
            out.reserveCapacity(buf.count + extraBytes)
            var spans: [(lo: Int, hi: Int, isRemoved: Bool)] = []
            spans.reserveCapacity(matches.count * 2)
            var cur = 0
            for m in matches {
                if cur < m.start { out.append(contentsOf: buf[cur..<m.start]) }
                let remS = out.count
                out.append(contentsOf: buf[m.start..<m.end])
                spans.append((remS, out.count, true))
                if !m.replacement.isEmpty {
                    out.append(0x20)
                    let addS = out.count
                    out.append(contentsOf: m.replacement.utf8)
                    spans.append((addS, out.count, false))
                }
                cur = m.end
            }
            if cur < buf.count { out.append(contentsOf: buf[cur..<buf.count]) }
            return renderAttributedASCII(bytes: out, spans: spans)
        }
    }

    private static func computeFixSegments(original: String, fixes: [WritingInlineFix]) -> [WritingInlineDiffSegment] {
        var matches: [(range: Range<String.Index>, fix: WritingInlineFix)] = []
        var claimed: [Range<String.Index>] = []
        matches.reserveCapacity(fixes.count)
        claimed.reserveCapacity(fixes.count)
        for fix in fixes {
            let needle = DataDomainUtil.trimWS(fix.originalSlice)
            if !needle.isEmpty, let r = findNonOverlapping(needle: needle, in: original, existing: claimed) {
                matches.append((r, fix))
                claimed.append(r)
            }
        }
        guard !matches.isEmpty else { return [.init(kind: .unchanged, text: original)] }
        if matches.count > 1 { matches.sort { $0.range.lowerBound < $1.range.lowerBound } }
        var segs: [WritingInlineDiffSegment] = []
        segs.reserveCapacity(matches.count * 4 + 1)
        var cur = original.startIndex
        for m in matches {
            if cur < m.range.lowerBound { segs.append(.init(kind: .unchanged, text: String(original[cur..<m.range.lowerBound]))) }
            segs.append(.init(kind: .removed, text: String(original[m.range])))
            let rep = DataDomainUtil.trimWS(m.fix.replacement)
            if !rep.isEmpty {
                segs.append(.init(kind: .unchanged, text: " "))
                segs.append(.init(kind: .added, text: rep))
            }
            cur = m.range.upperBound
        }
        if cur < original.endIndex { segs.append(.init(kind: .unchanged, text: String(original[cur...]))) }
        return segs
    }

    private static func findNonOverlappingASCII(needle: String, in haystack: String, existing: [(Int, Int)]) -> (Int, Int)? {
        let needsB = needle.utf8.allSatisfy(DataDomainUtil.isASCIIAlnum)
        var hCopy = haystack
        var nCopy = needle
        return hCopy.withUTF8 { hBuf in
            nCopy.withUTF8 { nBuf in
                let hLen = hBuf.count
                let nLen = nBuf.count
                guard nLen > 0, nLen <= hLen else { return nil }
                let passes: [(Bool, Bool)] = needsB
                    ? [(false, true), (true, true), (false, false), (true, false)] : [(false, false), (true, false)]
                for (ci, bnd) in passes {
                    let first = ci ? DataDomainUtil.lowerASCII(nBuf[0]) : nBuf[0]
                    var i = 0
                    while i <= hLen - nLen {
                        if (ci ? DataDomainUtil.lowerASCII(hBuf[i]) : hBuf[i]) == first {
                            var ok = true
                            for j in 1..<nLen where (ci ? DataDomainUtil.lowerASCII(hBuf[i + j]) : hBuf[i + j])
                                != (ci ? DataDomainUtil.lowerASCII(nBuf[j]) : nBuf[j])
                            {
                                ok = false
                                break
                            }
                            if ok {
                                let end = i + nLen
                                let bndOK = !bnd || ((i == 0 || !DataDomainUtil.isASCIIAlnum(hBuf[i - 1]))
                                    && (end == hLen || !DataDomainUtil.isASCIIAlnum(hBuf[end])))
                                if bndOK && !existing.contains(where: { i < $0.1 && $0.0 < end }) { return (i, end) }
                                i = end
                                continue
                            }
                        }
                        i += 1
                    }
                }
                return nil
            }
        }
    }

    private static func findNonOverlapping(needle: String, in haystack: String, existing: [Range<String.Index>]) -> Range<String.Index>? {
        @inline(__always) func isAlnum(_ c: Character) -> Bool { c.isASCII && (c.isLetter || c.isNumber) }
        let passes: [(String.CompareOptions, Bool)] = needle.allSatisfy(isAlnum)
            ? [([], true), ([.caseInsensitive], true), ([], false), ([.caseInsensitive], false)]
            : [([], false), ([.caseInsensitive], false)]
        for (opts, bnd) in passes {
            var s = haystack.startIndex
            while s < haystack.endIndex, let r = haystack.range(of: needle, options: opts, range: s..<haystack.endIndex) {
                let bndOK = !bnd || ((r.lowerBound == haystack.startIndex || !isAlnum(haystack[haystack.index(before: r.lowerBound)]))
                    && (r.upperBound == haystack.endIndex || !isAlnum(haystack[r.upperBound])))
                if bndOK && !existing.contains(where: { $0.overlaps(r) }) { return r }
                s = r.upperBound
            }
        }
        return nil
    }

    // MARK: - Word-Level LCS Diff (Unified Core + Zero-Alloc ASCII Fast Path)

    @inline(__always)
    private static func runTokenLCS(
        origCount: Int, revCount: Int, equals: (Int, Int) -> Bool,
        intern: (Int, Int, Int, UnsafeMutablePointer<Int32>, UnsafeMutablePointer<Int32>) -> Void,
        emit: (WritingInlineDiffSegmentKind, Int) -> Void
    ) {
        let minC = min(origCount, revCount)
        var prefix = 0
        while prefix < minC && equals(prefix, prefix) { prefix += 1 }
        var suffix = 0
        while suffix < (minC - prefix) && equals(origCount - 1 - suffix, revCount - 1 - suffix) { suffix += 1 }
        let midAEnd = origCount - suffix
        let midBEnd = revCount - suffix
        let m = midAEnd - prefix
        let n = midBEnd - prefix

        for k in 0..<prefix { emit(.unchanged, k) }
        if m == 0 {
            for k in prefix..<midBEnd { emit(.added, k) }
        } else if n == 0 {
            for k in prefix..<midAEnd { emit(.removed, k) }
        } else if m > maxWordDiffTokens || n > maxWordDiffTokens {
            for k in prefix..<midAEnd { emit(.removed, k) }
            for k in prefix..<midBEnd { emit(.added, k) }
        } else {
            let dpCount = (m + 1) * (n + 1)
            let stride = n + 1
            withUnsafeTemporaryAllocation(of: Int32.self, capacity: m + n + dpCount) { scratch in
                guard let base = scratch.baseAddress else { return }
                let idsA = base
                let idsB = base.advanced(by: m)
                let dp = base.advanced(by: m + n)
                dp.initialize(repeating: 0, count: dpCount)
                intern(prefix, m, n, idsA, idsB)
                for i in Swift.stride(from: m - 1, through: 0, by: -1) {
                    let row = i * stride
                    let next = (i + 1) * stride
                    let idA = idsA[i]
                    for j in Swift.stride(from: n - 1, through: 0, by: -1) {
                        dp[row + j] = (idA == idsB[j]) ? (dp[next + j + 1] + 1) : max(dp[next + j], dp[row + j + 1])
                    }
                }
                var i = 0
                var j = 0
                while i < m || j < n {
                    if i < m && j < n && idsA[i] == idsB[j] {
                        emit(.unchanged, prefix + i)
                        i += 1
                        j += 1
                    } else if i < m && (j == n || dp[(i + 1) * stride + j] >= dp[i * stride + j + 1]) {
                        emit(.removed, prefix + i)
                        i += 1
                    } else {
                        emit(.added, prefix + j)
                        j += 1
                    }
                }
            }
        }
        for k in (origCount - suffix)..<origCount { emit(.unchanged, k) }
    }

    private static func tokenizeASCII(_ buf: UnsafeBufferPointer<UInt8>) -> [ASCIITokenSpan] {
        guard let base = buf.baseAddress else { return [] }
        let n = buf.count
        var tokens: [ASCIITokenSpan] = []
        tokens.reserveCapacity(max(8, n / 6))
        var i = 0
        while i < n {
            while i < n && DataDomainUtil.isASCIIWhitespace(base[i]) { i += 1 }
            guard i < n else { break }
            let start = i
            var h: UInt64 = 14_695_981_039_346_656_037
            while i < n && !DataDomainUtil.isASCIIWhitespace(base[i]) {
                h ^= UInt64(base[i])
                h &*= 1_099_511_628_211
                i += 1
            }
            let len = i - start
            tokens.append(ASCIITokenSpan(start: start, len: len, hash: h ^ UInt64(len)))
        }
        return tokens
    }

    private static func computeWordLCSAttributedASCII(original: String, revised: String) -> AttributedString? {
        guard DataDomainUtil.isPureASCII(original) && DataDomainUtil.isPureASCII(revised) else { return nil }
        var oCopy = original
        var rCopy = revised
        return oCopy.withUTF8 { oBuf in
            rCopy.withUTF8 { rBuf in
                let oToks = tokenizeASCII(oBuf)
                let rToks = tokenizeASCII(rBuf)
                guard let oBase = oBuf.baseAddress, let rBase = rBuf.baseAddress, !oToks.isEmpty, !rToks.isEmpty else {
                    if oToks.isEmpty && !rToks.isEmpty {
                        return renderAttributedASCII(bytes: Array(rBuf), spans: [(0, rBuf.count, false)])
                    }
                    if !oToks.isEmpty && rToks.isEmpty {
                        return renderAttributedASCII(bytes: Array(oBuf), spans: [(0, oBuf.count, true)])
                    }
                    return AttributedString()
                }
                @inline(__always) func tokEq(
                    _ bA: UnsafePointer<UInt8>, _ a: ASCIITokenSpan, _ bB: UnsafePointer<UInt8>, _ b: ASCIITokenSpan
                ) -> Bool {
                    a.len == b.len && a.hash == b.hash && memcmp(bA.advanced(by: a.start), bB.advanced(by: b.start), a.len) == 0
                }
                var out: [UInt8] = []
                out.reserveCapacity(oBuf.count + rBuf.count)
                var spans: [(lo: Int, hi: Int, isRemoved: Bool)] = []
                spans.reserveCapacity(24)
                var activeKind: WritingInlineDiffSegmentKind?
                var spanStart = 0
                @inline(__always) func flush() {
                    if let k = activeKind, k != .unchanged, out.count > spanStart {
                        spans.append((spanStart, out.count, k == .removed))
                    }
                }
                runTokenLCS(
                    origCount: oToks.count, revCount: rToks.count, equals: { tokEq(oBase, oToks[$0], rBase, rToks[$1]) },
                    intern: { prefix, m, n, idsA, idsB in
                        var uOrig: [Bool] = []
                        var uSpans: [ASCIITokenSpan] = []
                        uOrig.reserveCapacity(m + n)
                        uSpans.reserveCapacity(m + n)
                        var sz = 16
                        while sz < (m + n) * 2 { sz <<= 1 }
                        let mask = sz - 1
                        withUnsafeTemporaryAllocation(of: Int32.self, capacity: sz) { htBuf in
                            guard let ht = htBuf.baseAddress else { return }
                            ht.initialize(repeating: 0, count: sz)
                            @inline(__always) func internOne(_ tok: ASCIITokenSpan, isOrig: Bool) -> Int32 {
                                let tBase = isOrig ? oBase : rBase
                                var slot = Int(tok.hash & UInt64(mask))
                                while true {
                                    let id = ht[slot]
                                    if id == 0 {
                                        let newId = Int32(uSpans.count + 1)
                                        uSpans.append(tok)
                                        uOrig.append(isOrig)
                                        ht[slot] = newId
                                        return newId
                                    }
                                    let uIdx = Int(id - 1)
                                    if tokEq(uOrig[uIdx] ? oBase : rBase, uSpans[uIdx], tBase, tok) { return id }
                                    slot = (slot + 1) & mask
                                }
                            }
                            for idx in 0..<m { idsA[idx] = internOne(oToks[prefix + idx], isOrig: true) }
                            for idx in 0..<n { idsB[idx] = internOne(rToks[prefix + idx], isOrig: false) }
                        }
                    },
                    emit: { kind, idx in
                        let isOrig = kind != .added
                        let t = isOrig ? oToks[idx] : rToks[idx]
                        guard t.len > 0 else { return }
                        if activeKind == kind {
                            out.append(0x20)
                        } else {
                            flush()
                            if activeKind != nil { out.append(0x20) }
                            activeKind = kind
                            spanStart = out.count
                        }
                        out.append(contentsOf: UnsafeBufferPointer(start: (isOrig ? oBase : rBase).advanced(by: t.start), count: t.len))
                    }
                )
                flush()
                return renderAttributedASCII(bytes: out, spans: spans)
            }
        }
    }

    private static func computeWordLCSDiff(original: String, revised: String) -> [WritingInlineDiffSegment] {
        let oToks = original.split(whereSeparator: \.isWhitespace)
        let rToks = revised.split(whereSeparator: \.isWhitespace)
        if oToks.isEmpty { return rToks.isEmpty ? [] : [.init(kind: .added, text: revised)] }
        if rToks.isEmpty { return [.init(kind: .removed, text: original)] }

        var merged: [WritingInlineDiffSegment] = []
        merged.reserveCapacity(24)
        var activeKind: WritingInlineDiffSegmentKind?
        var activeText = ""
        @inline(__always) func flush() {
            guard let k = activeKind, !activeText.isEmpty else { return }
            if !merged.isEmpty { merged.append(.init(kind: .unchanged, text: " ")) }
            merged.append(.init(kind: k, text: activeText))
            activeText.removeAll(keepingCapacity: true)
        }
        runTokenLCS(
            origCount: oToks.count, revCount: rToks.count, equals: { oToks[$0] == rToks[$1] },
            intern: { prefix, m, n, idsA, idsB in
                var map: [Substring: Int32] = [:]
                map.reserveCapacity(m + n)
                var next: Int32 = 1
                @inline(__always) func idOf(_ s: Substring) -> Int32 {
                    if let e = map[s] { return e }
                    let v = next
                    map[s] = v
                    next += 1
                    return v
                }
                for i in 0..<m { idsA[i] = idOf(oToks[prefix + i]) }
                for j in 0..<n { idsB[j] = idOf(rToks[prefix + j]) }
            },
            emit: { kind, idx in
                let tok = kind == .added ? rToks[idx] : oToks[idx]
                guard !tok.isEmpty else { return }
                if activeKind == kind {
                    activeText.append(" ")
                } else {
                    flush()
                    activeKind = kind
                }
                activeText.append(contentsOf: tok)
            }
        )
        flush()
        return merged
    }
}
