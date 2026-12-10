import Foundation

// MARK: - Speaking Review Structured Payloads (Schema v7.0 / Payload v1)

public enum SpeakingErrorCategory: String, Codable, CaseIterable, Identifiable, Hashable, Sendable {
    case grammar, lexical, pronunciation, fluency

    public var id: String { rawValue }
    public var displayName: String {
        switch self {
        case .grammar: return "语法"
        case .lexical: return "用词"
        case .pronunciation: return "发音"
        case .fluency: return "流利度"
        }
    }

    public init(from decoder: Decoder) throws {
        let raw = (try? decoder.singleValueContainer().decode(String.self)) ?? ""
        switch DataDomainUtil.trimWS(raw).lowercased() {
        case "grammar", "gra": self = .grammar
        case "lexical", "lr", "vocab", "vocabulary", "collocation": self = .lexical
        case "pronunciation", "p", "phonetics", "phonetic", "stress", "intonation", "linking": self = .pronunciation
        case "fluency", "fc", "coherence", "filler", "hesitation": self = .fluency
        default: self = .lexical
        }
    }
}

public struct SpeakingInlineAnnotation: Codable, Identifiable, Hashable, Sendable {
    public let id: String
    public let originalSlice: String
    public let replacement: String
    public let category: SpeakingErrorCategory
    public let note: String
    public let ipaOrTip: String

    public static func derivedId(category: SpeakingErrorCategory, originalSlice: String, replacement: String) -> String {
        "\(category.rawValue)|\(originalSlice)|\(replacement)"
    }

    private enum CodingKeys: String, CodingKey {
        case id, replacement, category, note
        case originalSlice = "original_slice"
        case ipaOrTip = "ipa_or_tip"
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let orig = DataDomainUtil.decStr(c, .originalSlice)
        let rep = DataDomainUtil.decStr(c, .replacement)
        let cat = (try? c.decodeIfPresent(SpeakingErrorCategory.self, forKey: .category)) ?? .lexical
        let rawId = DataDomainUtil.trimWS(DataDomainUtil.decOptStr(c, .id) ?? "")
        id = rawId.isEmpty ? Self.derivedId(category: cat, originalSlice: orig, replacement: rep) : rawId
        originalSlice = orig
        replacement = rep
        category = cat
        note = DataDomainUtil.decStr(c, .note)
        ipaOrTip = DataDomainUtil.decStr(c, .ipaOrTip)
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
        if !ipaOrTip.isEmpty { try c.encode(ipaOrTip, forKey: .ipaOrTip) }
    }
}

public struct SpeakingUpgradeItem: Codable, Identifiable, Hashable, Sendable {
    public var id: String { "\(original)|\(upgraded)" }
    public let original: String
    public let upgraded: String
    public let context: String
    public let meaningHint: String

    private enum CodingKeys: String, CodingKey {
        case original, upgraded, context
        case meaningHint = "meaning_hint"
    }
}

extension SpeakingUpgradeItem {
    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        original = DataDomainUtil.decStr(c, .original)
        upgraded = DataDomainUtil.decStr(c, .upgraded)
        context = DataDomainUtil.decStr(c, .context)
        meaningHint = DataDomainUtil.decStr(c, .meaningHint)
    }
}

public struct SpeakingClippablePhrase: Codable, Identifiable, Hashable, Sendable {
    public var id: String { "\(phrase)|\(context)" }
    public let phrase: String
    public let context: String
    public let meaningHint: String

    private enum CodingKeys: String, CodingKey {
        case phrase, context
        case meaningHint = "meaning_hint"
    }
}

extension SpeakingClippablePhrase {
    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        phrase = DataDomainUtil.decStr(c, .phrase)
        context = DataDomainUtil.decStr(c, .context)
        meaningHint = DataDomainUtil.decStr(c, .meaningHint)
    }
}

public struct SpeakingTurnAnalysisPayload: Codable, Hashable, Sendable {
    public var schemaVersion: Int = 1
    public var estimatedBand: Double? = nil
    public var summary: String = ""
    public var inlineAnnotations: [SpeakingInlineAnnotation] = []
    public var pronunciationNotes: [String] = []
    public var fluencyNotes: [String] = []
    public var upgrades: [SpeakingUpgradeItem] = []
    public var modelAnswerHighlights: [String] = []
    public var clippablePhrases: [SpeakingClippablePhrase] = []

    public var isEmpty: Bool {
        estimatedBand == nil && DataDomainUtil.trimWS(summary).isEmpty
            && inlineAnnotations.isEmpty && pronunciationNotes.isEmpty && fluencyNotes.isEmpty
            && upgrades.isEmpty && modelAnswerHighlights.isEmpty && clippablePhrases.isEmpty
    }

    private enum CodingKeys: String, CodingKey {
        case summary, upgrades
        case schemaVersion = "schema_version"
        case estimatedBand = "estimated_band"
        case inlineAnnotations = "inline_annotations"
        case pronunciationNotes = "pronunciation_notes"
        case fluencyNotes = "fluency_notes"
        case modelAnswerHighlights = "model_answer_highlights"
        case clippablePhrases = "clippable_phrases"
    }
    private enum LegacyCodingKeys: String, CodingKey { case inlineFixes = "inline_fixes" }

    public static func decode(from json: String) -> SpeakingTurnAnalysisPayload? {
        DataDomainUtil.decodeNonEmptyPayload(Self.self, from: json) { $0.schemaVersion > 0 && !$0.isEmpty }
    }

    public func encodeToJSON() -> String { DataDomainUtil.encodeSortedJSON(self) }

    public func validateAlignment(against userTranscript: String, modelAnswerText: String = "") -> [String] {
        var errors: [String] = []
        let hasTranscript = !DataDomainUtil.trimWS(userTranscript).isEmpty
        var claimed: [Range<String.Index>] = []
        for (i, ann) in inlineAnnotations.enumerated() {
            let s = ann.originalSlice
            if DataDomainUtil.trimWS(s).isEmpty {
                errors.append("inline_annotations[\(i)]: original_slice is empty")
            } else if !hasTranscript {
                errors.append("inline_annotations[\(i)]: user_transcript is empty so \"\(s)\" cannot be aligned")
            } else if let m = DataDomainUtil.findFirstNonOverlappingRange(of: s, in: userTranscript, excluding: claimed) {
                claimed.append(m)
            } else if userTranscript.range(of: s) != nil {
                errors.append("inline_annotations[\(i)]: original_slice \"\(s)\" overlaps another annotation")
            } else {
                errors.append("inline_annotations[\(i)]: original_slice \"\(s)\" is not a verbatim substring of user_transcript")
            }
        }
        let hasModel = !DataDomainUtil.trimWS(modelAnswerText).isEmpty
        for (i, h) in modelAnswerHighlights.enumerated() {
            if DataDomainUtil.trimWS(h).isEmpty {
                errors.append("model_answer_highlights[\(i)]: highlight is empty")
            } else if !hasModel {
                errors.append("model_answer_highlights[\(i)]: model_answer_text is empty so \"\(h)\" cannot be aligned")
            } else if modelAnswerText.range(of: h) == nil {
                errors.append("model_answer_highlights[\(i)]: \"\(h)\" is not a verbatim substring of model_answer_text")
            }
        }
        for (i, u) in upgrades.enumerated() {
            if DataDomainUtil.trimWS(u.upgraded).isEmpty {
                errors.append("upgrades[\(i)]: upgraded expression is empty")
            } else if !DataDomainUtil.trimWS(u.context).isEmpty && u.context.range(of: u.upgraded) == nil {
                errors.append("upgrades[\(i)]: upgraded \"\(u.upgraded)\" is not a verbatim substring of context")
            }
        }
        for (i, clip) in clippablePhrases.enumerated() {
            if DataDomainUtil.trimWS(clip.phrase).isEmpty {
                errors.append("clippable_phrases[\(i)]: phrase is empty")
            } else if DataDomainUtil.trimWS(clip.context).isEmpty {
                errors.append("clippable_phrases[\(i)]: context is empty for \"\(clip.phrase)\"")
            } else if clip.context.range(of: clip.phrase) == nil {
                errors.append("clippable_phrases[\(i)]: phrase \"\(clip.phrase)\" is not a verbatim substring of context")
            }
        }
        return errors
    }

    public static func fallback(from turn: SpeakingTurn) -> SpeakingTurnAnalysisPayload? {
        let raw = DataDomainUtil.trimWS(turn.turnFeedback)
        guard !raw.isEmpty else { return nil }
        let quoteSet = CharacterSet(charactersIn: "\"'`“”‘’* ")
        var upgrades: [SpeakingUpgradeItem] = []
        var summaryLines: [String] = []
        let lines = raw.components(separatedBy: .newlines).map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
        for line in lines {
            var cleaned = line
            for prefix in ["- ", "* ", "• "] where cleaned.hasPrefix(prefix) {
                cleaned = String(cleaned.dropFirst(prefix.count)).trimmingCharacters(in: .whitespaces)
                break
            }
            if let marker = cleaned.contains("→") ? "→" : (cleaned.contains("->") ? "->" : nil),
               let r = cleaned.range(of: marker)
            {
                var lhs = String(cleaned[..<r.lowerBound])
                if let colon = lhs.range(of: "：", options: .backwards) ?? lhs.range(of: ":", options: .backwards) {
                    lhs = String(lhs[colon.upperBound...])
                }
                let orig = lhs.trimmingCharacters(in: quoteSet)
                let upg = String(cleaned[r.upperBound...]).trimmingCharacters(in: quoteSet)
                if !upg.isEmpty { upgrades.append(SpeakingUpgradeItem(original: orig, upgraded: upg, context: upg, meaningHint: "")) }
            }
            summaryLines.append(cleaned)
        }
        let payload = SpeakingTurnAnalysisPayload(summary: summaryLines.joined(separator: "\n"), upgrades: upgrades)
        return payload.isEmpty ? nil : payload
    }
}

extension SpeakingTurnAnalysisPayload {
    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        func trimmed(_ k: CodingKeys) -> [String] {
            c.decodeLossyArrayIfPresent(String.self, forKey: k).map(DataDomainUtil.trimWS).filter { !$0.isEmpty }
        }
        schemaVersion = c.decodeLenientIntIfPresent(forKey: .schemaVersion) ?? 1
        estimatedBand = DataDomainUtil.clampedBand(c.decodeLenientDoubleIfPresent(forKey: .estimatedBand))
        summary = DataDomainUtil.decStr(c, .summary)
        inlineAnnotations = DataDomainUtil.decLossyFallback(
            SpeakingInlineAnnotation.self, c, .inlineAnnotations, decoder, fallback: LegacyCodingKeys.inlineFixes
        )
        pronunciationNotes = trimmed(.pronunciationNotes)
        fluencyNotes = trimmed(.fluencyNotes)
        upgrades = c.decodeLossyArrayIfPresent(SpeakingUpgradeItem.self, forKey: .upgrades)
        modelAnswerHighlights = trimmed(.modelAnswerHighlights)
        clippablePhrases = c.decodeLossyArrayIfPresent(SpeakingClippablePhrase.self, forKey: .clippablePhrases)
    }
}

// MARK: - Session-Level Structured Speaking Review Payload

public struct SpeakingCriterionFeedback: Codable, Identifiable, Hashable, Sendable {
    public var id: String { code }
    public let code: String
    public let score: Double?
    public let summary: String
    public let codeTokens: [String]

    public var displayName: String {
        ["FC": "流利连贯", "LR": "词汇资源", "GRA": "语法准确", "P": "发音语调"][code.uppercased()] ?? code
    }

    private enum CodingKeys: String, CodingKey {
        case code, score, summary
        case codeTokens = "code_tokens"
    }
    private enum LegacyCodingKeys: String, CodingKey { case tokens }
}

extension SpeakingCriterionFeedback {
    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        code = DataDomainUtil.trimWS(DataDomainUtil.decStr(c, .code)).uppercased()
        score = DataDomainUtil.clampedBand(c.decodeLenientDoubleIfPresent(forKey: .score))
        summary = DataDomainUtil.decStr(c, .summary)
        codeTokens = DataDomainUtil.decLossyFallback(String.self, c, .codeTokens, decoder, fallback: LegacyCodingKeys.tokens)
    }
}

public struct SpeakingNextRule: Codable, Identifiable, Hashable, Sendable {
    public var id: String { "\(title)|\(detail)" }
    public let title: String
    public let detail: String

    private enum CodingKeys: String, CodingKey { case title, detail }
    private enum LegacyCodingKeys: String, CodingKey { case rule }
}

extension SpeakingNextRule {
    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        title = DataDomainUtil.decStr(c, .title)
        let d = DataDomainUtil.decStr(c, .detail)
        detail = !d.isEmpty ? d : ((try? decoder.container(keyedBy: LegacyCodingKeys.self)).map { DataDomainUtil.decStr($0, .rule) } ?? "")
    }
}

public struct SpeakingSessionReviewPayload: Codable, Hashable, Sendable {
    public var schemaVersion: Int = 1
    public var executiveDiagnosis: String = ""
    public var criteria: [SpeakingCriterionFeedback] = []
    public var nextRules: [SpeakingNextRule] = []

    public var isEmpty: Bool { DataDomainUtil.trimWS(executiveDiagnosis).isEmpty && criteria.isEmpty && nextRules.isEmpty }

    private enum CodingKeys: String, CodingKey {
        case criteria
        case schemaVersion = "schema_version"
        case executiveDiagnosis = "executive_diagnosis"
        case nextRules = "next_rules"
    }

    public static func decode(from json: String) -> SpeakingSessionReviewPayload? {
        DataDomainUtil.decodeNonEmptyPayload(Self.self, from: json) { $0.schemaVersion > 0 && !$0.isEmpty }
    }
    public func encodeToJSON() -> String { DataDomainUtil.encodeSortedJSON(self) }
}

extension SpeakingSessionReviewPayload {
    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        schemaVersion = c.decodeLenientIntIfPresent(forKey: .schemaVersion) ?? 1
        executiveDiagnosis = DataDomainUtil.decStr(c, .executiveDiagnosis)
        criteria = c.decodeLossyArrayIfPresent(SpeakingCriterionFeedback.self, forKey: .criteria)
        nextRules = c.decodeLossyArrayIfPresent(SpeakingNextRule.self, forKey: .nextRules)
    }
}

// MARK: - Atomic Speaking Review Write-Back Models (AGY / CoreCLI)

public struct SpeakingTurnReviewUpdate: Codable, Hashable, Sendable {
    public var turnId: Int64? = nil
    public var part: Int? = nil
    public var turnOrder: Int? = nil
    public var sourceQuestionKey: String? = nil
    public var examinerQuestion: String? = nil
    public var questionAudioUrl: String? = nil
    public var questionAudioLocalPath: String? = nil
    public var questionAudioDurationSec: Double? = nil
    public var userAudioUrl: String? = nil
    public var userAudioLocalPath: String? = nil
    public var userAudioDurationSec: Double? = nil
    public var userTranscript: String? = nil
    public var turnFeedback: String? = nil
    public var analysisPayload: SpeakingTurnAnalysisPayload? = nil
    public var analysisJSON: String? = nil
    public var modelAnswerText: String? = nil
    public var modelAnswerAudioLocalPath: String? = nil
    public var modelAnswerAudioDurationSec: Double? = nil

    private enum CodingKeys: String, CodingKey {
        case part
        case turnId = "turn_id"
        case turnOrder = "turn_order"
        case sourceQuestionKey = "source_question_key"
        case examinerQuestion = "examiner_question"
        case questionAudioUrl = "question_audio_url"
        case questionAudioLocalPath = "question_audio_local_path"
        case questionAudioDurationSec = "question_audio_duration_sec"
        case userAudioUrl = "user_audio_url"
        case userAudioLocalPath = "user_audio_local_path"
        case userAudioDurationSec = "user_audio_duration_sec"
        case userTranscript = "user_transcript"
        case turnFeedback = "turn_feedback"
        case analysisPayload = "analysis"
        case analysisJSON = "analysis_json"
        case modelAnswerText = "model_answer_text"
        case modelAnswerAudioLocalPath = "model_answer_audio_local_path"
        case modelAnswerAudioDurationSec = "model_answer_audio_duration_sec"
    }
    private enum AliasCodingKeys: String, CodingKey { case id }

    public func resolvedAnalysisJSON() throws -> String? {
        try DataDomainUtil.resolveValidatedJSONObject(
            payload: analysisPayload, isEmpty: \.isEmpty, rawJSON: analysisJSON, fieldName: "analysis_json"
        )
    }
}

extension SpeakingTurnReviewUpdate {
    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        turnId = c.decodeLenientIntIfPresent(forKey: .turnId).map(Int64.init)
            ?? (try? decoder.container(keyedBy: AliasCodingKeys.self))?.decodeLenientIntIfPresent(forKey: .id).map(Int64.init)
        part = c.decodeLenientIntIfPresent(forKey: .part)
        turnOrder = c.decodeLenientIntIfPresent(forKey: .turnOrder)
        sourceQuestionKey = try c.decodeIfPresent(String.self, forKey: .sourceQuestionKey)
        examinerQuestion = try c.decodeIfPresent(String.self, forKey: .examinerQuestion)
        questionAudioUrl = try c.decodeIfPresent(String.self, forKey: .questionAudioUrl)
        questionAudioLocalPath = try c.decodeIfPresent(String.self, forKey: .questionAudioLocalPath)
        questionAudioDurationSec = c.decodeLenientDoubleIfPresent(forKey: .questionAudioDurationSec)
        userAudioUrl = try c.decodeIfPresent(String.self, forKey: .userAudioUrl)
        userAudioLocalPath = try c.decodeIfPresent(String.self, forKey: .userAudioLocalPath)
        userAudioDurationSec = c.decodeLenientDoubleIfPresent(forKey: .userAudioDurationSec)
        userTranscript = try c.decodeIfPresent(String.self, forKey: .userTranscript)
        turnFeedback = try c.decodeIfPresent(String.self, forKey: .turnFeedback)
        analysisPayload = try c.decodeIfPresent(SpeakingTurnAnalysisPayload.self, forKey: .analysisPayload)
        analysisJSON = try c.decodeIfPresent(String.self, forKey: .analysisJSON)
        modelAnswerText = try c.decodeIfPresent(String.self, forKey: .modelAnswerText)
        modelAnswerAudioLocalPath = try c.decodeIfPresent(String.self, forKey: .modelAnswerAudioLocalPath)
        modelAnswerAudioDurationSec = c.decodeLenientDoubleIfPresent(forKey: .modelAnswerAudioDurationSec)
    }
}

public struct SpeakingSessionReviewUpdate: Codable, Hashable, Sendable {
    public var topicTitle: String? = nil
    public var partScope: String? = nil
    public var practicedDate: String? = nil
    public var durationMin: Int? = nil
    public var status: SpeakingStatus? = nil
    public var bandOverall: Double? = nil
    public var fcScore: Double? = nil
    public var lrScore: Double? = nil
    public var graScore: Double? = nil
    public var pScore: Double? = nil
    public var summaryMd: String? = nil
    public var reviewPayload: SpeakingSessionReviewPayload? = nil
    public var reviewJSON: String? = nil
    public var turns: [SpeakingTurnReviewUpdate] = []
    public var syncPracticeLog: Bool = true

    private enum CodingKeys: String, CodingKey {
        case status, turns
        case topicTitle = "topic_title"
        case partScope = "part_scope"
        case practicedDate = "practiced_date"
        case durationMin = "duration_min"
        case bandOverall = "band_overall"
        case fcScore = "fc_score"
        case lrScore = "lr_score"
        case graScore = "gra_score"
        case pScore = "p_score"
        case summaryMd = "summary_md"
        case reviewPayload = "review"
        case reviewJSON = "review_json"
        case syncPracticeLog = "sync_practice_log"
    }

    public func resolvedReviewJSON() throws -> String? {
        try DataDomainUtil.resolveValidatedJSONObject(
            payload: reviewPayload, isEmpty: \.isEmpty, rawJSON: reviewJSON, fieldName: "review_json"
        )
    }
}

extension SpeakingSessionReviewUpdate {
    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        topicTitle = DataDomainUtil.decOptStr(c, .topicTitle)
        partScope = DataDomainUtil.decOptStr(c, .partScope)
        practicedDate = DataDomainUtil.decOptStr(c, .practicedDate)
        durationMin = c.decodeLenientIntIfPresent(forKey: .durationMin)
        status = try? c.decodeIfPresent(SpeakingStatus.self, forKey: .status)
        bandOverall = c.decodeLenientDoubleIfPresent(forKey: .bandOverall)
        fcScore = c.decodeLenientDoubleIfPresent(forKey: .fcScore)
        lrScore = c.decodeLenientDoubleIfPresent(forKey: .lrScore)
        graScore = c.decodeLenientDoubleIfPresent(forKey: .graScore)
        pScore = c.decodeLenientDoubleIfPresent(forKey: .pScore)
        summaryMd = DataDomainUtil.decOptStr(c, .summaryMd)
        reviewPayload = try? c.decodeIfPresent(SpeakingSessionReviewPayload.self, forKey: .reviewPayload)
        reviewJSON = DataDomainUtil.decOptStr(c, .reviewJSON)
        turns = try c.decodeIfPresent([SpeakingTurnReviewUpdate].self, forKey: .turns) ?? []
        syncPracticeLog = c.decodeLenientBoolIfPresent(forKey: .syncPracticeLog) ?? true
    }
}

public struct SpeakingReviewUpdateResult: Hashable, Sendable {
    public let session: SpeakingSession
    public let turns: [SpeakingTurn]
    public let linkedLogId: Int64?
    public let turnsUpdated: Int
}
