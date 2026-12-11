import Foundation

public enum WritingErrorCategory: String, Codable, CaseIterable, Identifiable, Hashable, Sendable {
    case spelling = "spelling", grammar = "grammar", lexical = "lexical", cohesion = "cohesion", taskData = "task_data"
    public var id: String { rawValue }
    public var displayName: String {
        switch self { case .spelling: return "拼写"; case .grammar: return "语法"; case .lexical: return "用词"; case .cohesion: return "衔接"; case .taskData: return "数据/任务" }
    }
    public init(from decoder: Decoder) throws {
        switch ((try? decoder.singleValueContainer().decode(String.self)) ?? "").trimmed.lowercased() {
        case "spelling": self = .spelling; case "grammar": self = .grammar
        case "lexical", "vocab", "vocabulary": self = .lexical; case "cohesion", "coherence": self = .cohesion
        case "task_data", "taskdata", "task", "data": self = .taskData; default: self = .lexical
        }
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

public typealias WritingClippablePhrase = SpeakingClippablePhrase
public typealias WritingNextRule = ReviewNextRule
public typealias WritingCriterionFeedback = ReviewCriterionFeedback

public struct WritingSentenceReview: Codable, Identifiable, Hashable, Sendable {
    public var id: Int { index }
    public let index: Int
    public internal(set) var paragraphIndex: Int = 1
    public let original: String
    public internal(set) var inlineFixes: [WritingInlineFix] = [], band7Rewrite: String = "", rationale: String = ""
    public internal(set) var clippablePhrases: [WritingClippablePhrase] = []

    public var hasRewrite: Bool { !DataDomainUtil.isBlank(band7Rewrite) }
    public var detailedInlineFixes: [WritingInlineFix] { inlineFixes.filter { !DataDomainUtil.isBlank($0.note) } }
    public var hasExpandableContent: Bool { hasRewrite || !DataDomainUtil.isBlank(rationale) || !detailedInlineFixes.isEmpty }

    private enum CodingKeys: String, CodingKey {
        case index, original, rationale, paragraphIndex = "paragraph_index", inlineFixes = "inline_fixes"
        case band7Rewrite = "band7_rewrite", clippablePhrases = "clippable_phrases"
    }
    private enum LegacyCodingKeys: String, CodingKey { case spans }
}

extension WritingSentenceReview {
    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        index = c.decInt(.index) ?? 0; paragraphIndex = max(1, c.decInt(.paragraphIndex) ?? 1); original = c.decStr(.original)
        inlineFixes = c.decLossyFallback(WritingInlineFix.self, .inlineFixes, decoder, fallback: LegacyCodingKeys.spans)
        band7Rewrite = c.decStr(.band7Rewrite); rationale = c.decStr(.rationale)
        clippablePhrases = c.decLossy(WritingClippablePhrase.self, .clippablePhrases)
    }
}

public struct WritingModelParagraph: Codable, Identifiable, Hashable, Sendable {
    public var id: String { "\(roleKind)|\(roleLabel)|\(text.prefix(24))" }
    public let roleLabel: String, roleKind: String, text: String
    public internal(set) var highlights: [String] = []
    private enum CodingKeys: String, CodingKey { case text, highlights, roleLabel = "role_label", roleKind = "role_kind" }
    private struct HighlightElement: Decodable {
        let phrase: String
        init(from decoder: Decoder) throws {
            if let s = try? decoder.singleValueContainer().decode(String.self) { phrase = s }
            else { enum Keys: String, CodingKey { case phrase }; phrase = (try decoder.container(keyedBy: Keys.self)).decStr(.phrase) }
        }
    }
}

extension WritingModelParagraph {
    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        roleLabel = c.decStr(.roleLabel); roleKind = c.decStr(.roleKind, "body1"); text = c.decStr(.text)
        highlights = c.decLossy(HighlightElement.self, .highlights).map(\.phrase).filter { !DataDomainUtil.isBlank($0) }
    }
    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self); try c.encode(text, forKey: .text); try c.encode(highlights, forKey: .highlights)
    }
}

public struct WritingModelEssay: Codable, Hashable, Sendable {
    public internal(set) var title: String = "", wordCount: Int = 0, paragraphCount: Int = 0, paragraphs: [WritingModelParagraph] = []
    public var isEmpty: Bool { paragraphs.isEmpty }
    static let empty = WritingModelEssay()

    static func make(title: String = "", wordCount: Int = 0, paragraphCount: Int? = nil, paragraphs: [WritingModelParagraph] = []) -> Self {
        let wc = wordCount > 0 ? wordCount : paragraphs.reduce(0) { $0 + $1.text.split(whereSeparator: \.isWhitespace).count }
        let resolved = paragraphCount ?? paragraphs.count
        return WritingModelEssay(title: title, wordCount: wc, paragraphCount: resolved > 0 ? resolved : paragraphs.count, paragraphs: paragraphs)
    }

    private enum CodingKeys: String, CodingKey { case title, paragraphs, wordCount = "word_count", paragraphCount = "paragraph_count" }
}

extension WritingModelEssay {
    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let paras = c.decLossy(WritingModelParagraph.self, .paragraphs), rawP = c.decInt(.paragraphCount) ?? 0
        self = Self.make(title: c.decStr(.title), wordCount: c.decInt(.wordCount) ?? 0, paragraphCount: rawP > 0 ? rawP : paras.count, paragraphs: paras)
    }
    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self); try c.encode(paragraphs, forKey: .paragraphs)
    }
}

public struct WritingParagraphSentenceGroup: Identifiable, Hashable, Sendable {
    public var id: Int { paragraphIndex }
    public let paragraphIndex: Int, sentences: [WritingSentenceReview]
}

public struct WritingReviewPayload: Codable, Hashable, Sendable {
    public internal(set) var schemaVersion: Int = 1, structuralTag: String = "", executiveDiagnosis: String = ""
    public internal(set) var criteria: [WritingCriterionFeedback] = [], sentences: [WritingSentenceReview] = []
    public internal(set) var modelEssay: WritingModelEssay = .empty, nextRules: [WritingNextRule] = []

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
    private enum LegacyCodingKeys: String, CodingKey { case nextEssayRules = "next_essay_rules" }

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
                if DataDomainUtil.isBlank(h) { errors.append("Model paragraph \(lbl): highlight string is empty") }
                else if p.text.range(of: h) == nil { errors.append("Model paragraph \(lbl): highlight \"\(h)\" is not a verbatim substring of paragraph text") }
            }
        }
        return errors
    }

    public static func fallback(from submission: WritingSubmission) -> WritingReviewPayload? {
        guard let rawMd = DataDomainUtil.nonEmpty(submission.feedbackMd) else { return nil }
        let sections = splitMarkdownSections(rawMd), essaySentences = splitEssayIntoSentences(submission.essayText)
        var exec = "", criteria: [WritingCriterionFeedback] = []
        var notes: [(quoted: String, rewrite: String, rationale: String, rawRationale: String)] = []
        var modelEssay = WritingModelEssay.empty, nextRules: [WritingNextRule] = []
        let headingRules: [(String, [String])] = [
            ("criteria", ["四项评分", "评分", "扣分点", "维度"]), ("sentences", ["逐句", "纠错", "升档改写", "句级"]),
            ("model", ["示范重构", "示范范文", "范文", "model essay"]), ("rules", ["硬规矩", "下次", "提分", "行动"]),
            ("exec", ["总体诊断", "总评", "综合评价", "overview", "summary"]),
        ]
        if sections.isEmpty {
            exec = DataDomainUtil.stripMarkdown(rawMd)
        } else {
            for sec in sections {
                guard let body = DataDomainUtil.nonEmpty(sec.body) else { continue }
                let low = sec.heading.lowercased()
                let kind = headingRules.first { $0.1.contains(where: low.contains) }?.0 ?? "other"
                switch kind {
                case "criteria": criteria.append(contentsOf: parseCriteriaSection(body, submission: submission))
                case "sentences": notes.append(contentsOf: parseSentenceSection(body))
                case "model": let m = parseModelEssaySection(heading: sec.heading, body: body); if !m.isEmpty { modelEssay = m }
                case "rules": nextRules.append(contentsOf: parseNextRulesSection(body))
                default:
                    if kind == "exec" || exec.isEmpty {
                        let cleaned = DataDomainUtil.stripMarkdown(body)
                        if !cleaned.isEmpty { exec = exec.isEmpty ? cleaned : "\(exec)\n\(cleaned)" }
                    }
                }
            }
        }
        let sentences = alignLegacyBullets(notes, to: essaySentences)
        let paraCount = essaySentences.map(\.paragraphIndex).max() ?? 0
        let tag = (paraCount == 1 && (submission.wordCount >= 100 || rawMd.contains("未分段") || rawMd.contains("一段流"))) ? "整篇未分段" : ""
        let payload = WritingReviewPayload(
            schemaVersion: 1, structuralTag: tag, executiveDiagnosis: exec,
            criteria: criteria, sentences: sentences, modelEssay: modelEssay, nextRules: nextRules
        )
        return payload.isEmpty ? nil : payload
    }

    private static let sentenceAbbreviations = DataDomainUtil.wordSet("mr. mrs. ms. dr. prof. sr. jr. fig. no. st. e.g. i.e. etc. vs. u.s. u.k.")
    private static let criteriaLineRegex = DataDomainUtil.rx(#"^\s*[-*]\s+\*{0,2}(TA|TR|CC|LR|GRA)(?:\s*[（(]\s*([0-9]+(?:\.[0-9]+)?)\s*[）)])?\*{0,2}\s*[：:]\s*(.+)$"#)
    private static let codeTokenRegex = DataDomainUtil.rx(#"`([^`]+)`(?:\s*(?:→|->)\s*`([^`]+)`)?"#)
    private static let sentenceBulletRegex = DataDomainUtil.rx(#"^\s*[-*]\s+(?:\*{0,2}[^：:"“”]+[：:]\*{0,2}\s*)?["“]([^"”]+)["”]\s*(?:→|->)\s*["“]([^"”]+)["”](?:\s*[（(](.+)[）)])?\s*$"#)
    private static let inlineFixArrowRegex = DataDomainUtil.rx(#"`([^`]+)`\s*(?:→|->)\s*`([^`]+)`"#)
    private static let parenPairRegex = DataDomainUtil.rx(#"（[^）]*）|\([^)]*\)"#)
    private static let modelParenLabelRegex = DataDomainUtil.rx(#"^\s*\*{0,2}(?:Paragraph\s*\d+|P\d+|第\s*\d+\s*段)\s*[（(]([^）)]+)[）)]\*{0,2}\s*[：:]\s*(.+)$"#)
    private static let modelSimpleLabelRegex = DataDomainUtil.rx(#"^\s*\*{0,2}(Paragraph\s*\d+|P\d+|第\s*\d+\s*段|[^：:\n]{1,20})\*{0,2}\s*[：:]\s*(.+)$"#)
    private static let nextRuleLineRegex = DataDomainUtil.rx(#"^\s*(?:[-*]|\d+\.)\s+\*{0,2}([^：:*]+)\*{0,2}\s*[：:]\s*(.+)$"#)

    private static func cap(_ m: NSTextCheckingResult, _ idx: Int, in text: String) -> String? { DataDomainUtil.capture(m, idx, in: text, trimmed: true) }

    private static func splitMarkdownSections(_ md: String) -> [(heading: String, body: String)] {
        var sections: [(String, String)] = [], heading: String? = nil, buf: [String] = []
        for line in md.components(separatedBy: .newlines) {
            let t = line.trimmingCharacters(in: .whitespaces)
            if t.hasPrefix("## ") {
                let joined = buf.joined(separator: "\n")
                if let h = heading { sections.append((h, joined)) } else if !DataDomainUtil.isBlank(joined) { sections.append(("总体诊断", joined)) }
                heading = t.dropFirst(3).trimmed; buf = []
            } else { buf.append(line) }
        }
        if let h = heading { sections.append((h, buf.joined(separator: "\n"))) }
        return sections
    }

    private static func splitEssayIntoSentences(_ essay: String) -> [(paragraphIndex: Int, original: String)] {
        DataDomainUtil.nonEmptyLines(essay).enumerated().flatMap { off, para in splitParagraphSentences(para).map { (off + 1, $0) } }
    }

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

    private static func parseCriteriaSection(_ body: String, submission: WritingSubmission) -> [WritingCriterionFeedback] {
        let fb: [String: Double?] = ["TA": submission.trScore, "TR": submission.trScore, "CC": submission.ccScore, "LR": submission.lrScore, "GRA": submission.graScore]
        return DataDomainUtil.nonEmptyLines(body).compactMap { line in
            guard let m = DataDomainUtil.firstMatch(criteriaLineRegex, in: line) else { return nil }
            let code = (cap(m, 1, in: line) ?? "").uppercased()
            let score = (cap(m, 2, in: line).flatMap(Double.init) ?? (fb[code] ?? nil)).flatMap { $0.isFinite ? $0 : nil }
            let rawSum = cap(m, 3, in: line) ?? ""
            var seen = Set<String>()
            let tokens: [String] = DataDomainUtil.matches(codeTokenRegex, in: rawSum).compactMap { cm in
                guard let a = cap(cm, 1, in: rawSum), !a.isEmpty else { return nil }
                let tok = cap(cm, 2, in: rawSum).flatMap { $0.isEmpty ? nil : "\(a) → \($0)" } ?? a
                return seen.insert(tok).inserted ? tok : nil
            }
            return WritingCriterionFeedback(code: code, score: score, summary: DataDomainUtil.stripMarkdown(rawSum), codeTokens: tokens)
        }
    }

    private static func parseSentenceSection(_ body: String) -> [(quoted: String, rewrite: String, rationale: String, rawRationale: String)] {
        DataDomainUtil.nonEmptyLines(body).compactMap { line in
            guard let m = DataDomainUtil.firstMatch(sentenceBulletRegex, in: line),
                  let q = cap(m, 1, in: line), !q.isEmpty, let r = cap(m, 2, in: line), !r.isEmpty
            else { return nil }
            let rawRat = cap(m, 3, in: line) ?? ""
            return (q, r, DataDomainUtil.stripMarkdown(rawRat), rawRat)
        }
    }

    private static func alignLegacyBullets(
        _ bullets: [(quoted: String, rewrite: String, rationale: String, rawRationale: String)],
        to essaySentences: [(paragraphIndex: Int, original: String)]
    ) -> [WritingSentenceReview] {
        guard !essaySentences.isEmpty else { return [] }
        var matched: [Int: (quoted: String, rewrite: String, rationale: String, rawRationale: String)] = [:], used = Set<Int>()
        for b in bullets {
            let nq = DataDomainUtil.normalizeSmartQuotes(b.quoted)
            func firstMatch(_ pred: (String, String) -> Bool) -> Int? {
                essaySentences.indices.first { !used.contains($0) && (pred(essaySentences[$0].original, b.quoted) || pred(DataDomainUtil.normalizeSmartQuotes(essaySentences[$0].original), nq)) }
            }
            if let idx = firstMatch(==) ?? firstMatch({ $0.contains($1) }) { matched[idx] = b; used.insert(idx) }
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
        var claimed: [Range<String.Index>] = [], fixes: [WritingInlineFix] = []
        let catRules: [(WritingErrorCategory, [String])] = [
            (.spelling, ["拼写", "拼错"]), (.grammar, ["时态", "冠词", "词性", "语法", "谓语"]),
            (.taskData, ["年份", "年代", "数据", "图外"]), (.cohesion, ["衔接", "指代", "过渡"]),
        ]
        for m in DataDomainUtil.matches(inlineFixArrowRegex, in: raw) {
            guard let w = cap(m, 1, in: raw), !w.isEmpty, let r = cap(m, 2, in: raw), !r.isEmpty,
                  let range = DataDomainUtil.findFirstNonOverlappingRange(of: w, in: sentenceOriginal, excluding: claimed)
            else { continue }
            claimed.append(range)
            let s = max(0, m.range.location - 14)
            let win = ns.substring(with: ns.rangeOfComposedCharacterSequences(for: NSRange(location: s, length: max(0, min(ns.length - s, m.range.length + 28)))))
            fixes.append(WritingInlineFix(originalSlice: w, replacement: r, category: catRules.first { $0.1.contains(where: win.contains) }?.0 ?? .lexical))
        }
        return fixes
    }

    private static func parseModelEssaySection(heading: String, body: String) -> WritingModelEssay {
        let title = DataDomainUtil.nonEmpty(DataDomainUtil.replaceMatches(parenPairRegex, in: heading, with: "")) ?? "Band 7.0 示范重构"
        let defaults = [("intro", "引言"), ("overview", "Overview"), ("body1", "主体一"), ("body2", "主体二")]
        let roles: [([String], String, String)] = [
            (["引言", "intro"], "intro", "引言"), (["概览", "overview", "综述"], "overview", "Overview"),
            (["图一"], "body1", "图一主体"), (["主体一", "body 1", "body1"], "body1", "主体一"),
            (["图二"], "body2", "图二主体"), (["主体二", "body 2", "body2"], "body2", "主体二"), (["结论", "conclusion"], "conclusion", "结论"),
        ]
        let paragraphs: [WritingModelParagraph] = DataDomainUtil.nonEmptyLines(body).enumerated().compactMap { idx, line in
            let m = DataDomainUtil.firstMatch(modelParenLabelRegex, in: line)
                ?? ((line.hasPrefix("**") || line.hasPrefix("Paragraph") || line.hasPrefix("P")) ? DataDomainUtil.firstMatch(modelSimpleLabelRegex, in: line) : nil)
            let rawLbl = m.flatMap { cap($0, 1, in: line) } ?? "", txt = DataDomainUtil.stripMarkdown(m.flatMap { cap($0, 2, in: line) } ?? line)
            guard !txt.isEmpty else { return nil }
            let low = rawLbl.lowercased()
            let role = roles.first { $0.0.contains(where: low.contains) }.map { ($0.1, $0.2) } ?? (idx < defaults.count ? defaults[idx] : ("conclusion", "结论"))
            return WritingModelParagraph(roleLabel: role.1, roleKind: role.0, text: txt)
        }
        return WritingModelEssay.make(title: title, paragraphs: paragraphs)
    }

    private static func parseNextRulesSection(_ body: String) -> [WritingNextRule] {
        DataDomainUtil.nonEmptyLines(body).compactMap { line in
            if let m = DataDomainUtil.firstMatch(nextRuleLineRegex, in: line) {
                let t = DataDomainUtil.stripMarkdown(cap(m, 1, in: line) ?? ""), d = DataDomainUtil.stripMarkdown(cap(m, 2, in: line) ?? "")
                return (!t.isEmpty || !d.isEmpty) ? WritingNextRule(title: t, detail: d) : nil
            }
            guard line.hasPrefix("- ") || line.hasPrefix("* ") else { return nil }
            let txt = DataDomainUtil.stripMarkdown(String(line.dropFirst(2)))
            return txt.isEmpty ? nil : WritingNextRule(title: "行动建议", detail: txt)
        }
    }
}

extension WritingReviewPayload {
    private struct EncodedCriterion: Encodable { let code: String, summary: String }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        schemaVersion = c.decInt(.schemaVersion) ?? 1; structuralTag = c.decStr(.structuralTag)
        executiveDiagnosis = c.decStr(.executiveDiagnosis); criteria = c.decLossy(WritingCriterionFeedback.self, .criteria)
        sentences = c.decLossy(WritingSentenceReview.self, .sentences); modelEssay = (try? c.opt(.modelEssay)) ?? .empty
        nextRules = c.decLossyFallback(WritingNextRule.self, .nextRules, decoder, fallback: LegacyCodingKeys.nextEssayRules)
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(schemaVersion, forKey: .schemaVersion); try c.encode(executiveDiagnosis, forKey: .executiveDiagnosis)
        try c.encode(criteria.map { EncodedCriterion(code: $0.code, summary: $0.summary) }, forKey: .criteria)
        try c.encode(sentences, forKey: .sentences); try c.encode(modelEssay, forKey: .modelEssay); try c.encode(nextRules, forKey: .nextRules)
    }
}

public enum WritingInlineDiffSegmentKind: String, Codable, Hashable, Sendable { case unchanged, removed, added }

public struct WritingInlineDiffSegment: Codable, Hashable, Sendable {
    public let kind: WritingInlineDiffSegmentKind
    public let text: String
}

public enum WritingInlineDiffEngine {
    private struct FixCacheKey: Hashable {
        let original: String
        let fixes: [WritingInlineFix]

        func hash(into hasher: inout Hasher) {
            DataDomainUtil.fastHashASCII(original, into: &hasher)
            hasher.combine(fixes.count)
            if let f = fixes.first {
                DataDomainUtil.fastHashASCII(f.originalSlice, into: &hasher)
                DataDomainUtil.fastHashASCII(f.replacement, into: &hasher)
            }
            if fixes.count > 1, let l = fixes.last {
                DataDomainUtil.fastHashASCII(l.originalSlice, into: &hasher)
                DataDomainUtil.fastHashASCII(l.replacement, into: &hasher)
            }
        }
    }
    private struct SentencePairKey: Hashable {
        let original: String
        let revised: String

        func hash(into hasher: inout Hasher) {
            DataDomainUtil.fastHashASCII(original, into: &hasher)
            DataDomainUtil.fastHashASCII(revised, into: &hasher)
        }
    }
    private struct ASCIITokenSpan {
        let start: Int
        let len: Int
        let hash: UInt64
    }

    private static let fixSegmentsCache = DataDomainUtil.BoundedCache<FixCacheKey, [WritingInlineDiffSegment]>(capacity: 512)
    private static let fixAttributedCache = DataDomainUtil.BoundedCache<FixCacheKey, AttributedString>(capacity: 512)
    private static let pairSegmentsCache = DataDomainUtil.BoundedCache<SentencePairKey, [WritingInlineDiffSegment]>(capacity: 512)
    private static let pairAttributedCache = DataDomainUtil.BoundedCache<SentencePairKey, AttributedString>(capacity: 512)
    private static let maxWordDiffTokens = 160
    private static func intentAttrs(_ intent: InlinePresentationIntent) -> AttributeContainer {
        var c = AttributeContainer()
        c.inlinePresentationIntent = intent
        return c
    }
    private static let removedAttrs = intentAttrs(.strikethrough)
    private static let addedAttrs = intentAttrs(.stronglyEmphasized)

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

    @inline(__always)
    private static func applySpans(
        to result: inout AttributedString, spans: [(lo: Int, hi: Int, isRemoved: Bool)], useUTF8: Bool = false
    ) {
        var off = 0
        var idx = result.startIndex
        for sp in spans {
            let s: AttributedString.Index
            let e: AttributedString.Index
            if useUTF8, #available(macOS 26, *) {
                s = result.utf8.index(idx, offsetBy: sp.lo - off)
                e = result.utf8.index(s, offsetBy: sp.hi - sp.lo)
            } else {
                s = result.unicodeScalars.index(idx, offsetBy: sp.lo - off)
                e = result.unicodeScalars.index(s, offsetBy: sp.hi - sp.lo)
            }
            idx = e
            off = sp.hi
            result[s..<e].setAttributes(sp.isRemoved ? removedAttrs : addedAttrs)
        }
    }

    private static func renderAttributedASCII(bytes: [UInt8], spans: [(lo: Int, hi: Int, isRemoved: Bool)]) -> AttributedString {
        guard !bytes.isEmpty else { return AttributedString() }
        var result = AttributedString(String(decoding: bytes, as: UTF8.self))
        if !spans.isEmpty { applySpans(to: &result, spans: spans) }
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
            applySpans(to: &result, spans: spans)
        } else if #available(macOS 26, *) {
            applySpans(to: &result, spans: spans, useUTF8: true)
        } else {
            for (r, isRem) in ranges {
                if let s = AttributedString.Index(r.lowerBound, within: result),
                   let e = AttributedString.Index(r.upperBound, within: result)
                { result[s..<e].setAttributes(isRem ? removedAttrs : addedAttrs) }
            }
        }
        return result
    }

    private static func computeFixAttributedASCII(original: String, fixes: [WritingInlineFix]) -> AttributedString? {
        guard DataDomainUtil.isPureASCII(original) else { return nil }
        var matches: [(start: Int, end: Int, replacement: String)] = []
        var claimed: [(Int, Int)] = []
        matches.reserveCapacity(fixes.count)
        claimed.reserveCapacity(fixes.count)
        var extraBytes = 0
        for fix in fixes {
            guard let needle = DataDomainUtil.nonEmpty(fix.originalSlice) else { continue }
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
            if let needle = DataDomainUtil.nonEmpty(fix.originalSlice),
               let r = findNonOverlapping(needle: needle, in: original, existing: claimed)
            {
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
            if let rep = DataDomainUtil.nonEmpty(m.fix.replacement) {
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
        var (hCopy, nCopy) = (haystack, needle)
        return hCopy.withUTF8 { hBuf in
            nCopy.withUTF8 { nBuf in
                let (hLen, nLen) = (hBuf.count, nBuf.count)
                guard nLen > 0, nLen <= hLen, let hBase = hBuf.baseAddress, let nBase = nBuf.baseAddress else { return nil }
                let firstExact = nBase[0]
                let limit = hLen - nLen
                var i = 0
                while i <= limit {
                    guard let hit = memchr(hBase.advanced(by: i), Int32(firstExact), limit - i + 1) else { break }
                    let pos = hBase.distance(to: hit.assumingMemoryBound(to: UInt8.self))
                    if nLen == 1 || memcmp(hBase.advanced(by: pos + 1), nBase.advanced(by: 1), nLen - 1) == 0 {
                        let end = pos + nLen
                        let bndOK = !needsB || ((pos == 0 || !DataDomainUtil.isASCIIAlnum(hBase[pos - 1]))
                            && (end == hLen || !DataDomainUtil.isASCIIAlnum(hBase[end])))
                        if bndOK && !existing.contains(where: { pos < $0.1 && $0.0 < end }) { return (pos, end) }
                    }
                    i = pos + 1
                }
                let firstLo = DataDomainUtil.lowerASCII(firstExact)
                let firstHi = (firstLo >= 97 && firstLo <= 122) ? (firstLo &- 32) : firstLo
                var bestRank = 4
                var bestMatch: (Int, Int)?
                i = 0
                while i <= limit {
                    let hb = hBase[i]
                    if hb == firstLo || hb == firstHi {
                        var exact = (hb == firstExact)
                        var ciOK = true
                        for j in 1..<nLen {
                            let hc = hBase[i + j]
                            let nc = nBase[j]
                            if hc != nc {
                                exact = false
                                if DataDomainUtil.lowerASCII(hc) != DataDomainUtil.lowerASCII(nc) { ciOK = false; break }
                            }
                        }
                        if ciOK {
                            let end = i + nLen
                            let bndOK = !needsB || ((i == 0 || !DataDomainUtil.isASCIIAlnum(hBase[i - 1]))
                                && (end == hLen || !DataDomainUtil.isASCIIAlnum(hBase[end])))
                            let rank = needsB ? (bndOK ? (exact ? 0 : 1) : (exact ? 2 : 3)) : (exact ? 0 : 1)
                            if rank < bestRank && !existing.contains(where: { i < $0.1 && $0.0 < end }) {
                                if rank == 0 { return (i, end) }
                                bestRank = rank
                                bestMatch = (i, end)
                            }
                        }
                    }
                    i += 1
                }
                return bestMatch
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
        let (midAEnd, midBEnd) = (origCount - suffix, revCount - suffix)
        let (m, n) = (midAEnd - prefix, midBEnd - prefix)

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
                let (idsA, idsB, dp) = (base, base.advanced(by: m), base.advanced(by: m + n))
                dp.initialize(repeating: 0, count: dpCount)
                intern(prefix, m, n, idsA, idsB)
                for i in Swift.stride(from: m - 1, through: 0, by: -1) {
                    let (row, next, idA) = (i * stride, (i + 1) * stride, idsA[i])
                    for j in Swift.stride(from: n - 1, through: 0, by: -1) {
                        dp[row + j] = (idA == idsB[j]) ? (dp[next + j + 1] + 1) : max(dp[next + j], dp[row + j + 1])
                    }
                }
                var (i, j) = (0, 0)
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
        var (oCopy, rCopy) = (original, revised)
        return oCopy.withUTF8 { oBuf in
            rCopy.withUTF8 { rBuf in
                let (oToks, rToks) = (tokenizeASCII(oBuf), tokenizeASCII(rBuf))
                guard let oBase = oBuf.baseAddress, let rBase = rBuf.baseAddress, !oToks.isEmpty, !rToks.isEmpty else {
                    if !rToks.isEmpty { return renderAttributedASCII(bytes: Array(rBuf), spans: [(0, rBuf.count, false)]) }
                    if !oToks.isEmpty { return renderAttributedASCII(bytes: Array(oBuf), spans: [(0, oBuf.count, true)]) }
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
        let (oToks, rToks) = (original.split(whereSeparator: \.isWhitespace), revised.split(whereSeparator: \.isWhitespace))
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
                var map = [Substring: Int32](minimumCapacity: m + n)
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
