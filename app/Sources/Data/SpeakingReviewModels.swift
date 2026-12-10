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

    private static func derivedId(category: SpeakingErrorCategory, originalSlice: String, replacement: String) -> String {
        "\(category.rawValue)|\(originalSlice)|\(replacement)"
    }

    private enum CodingKeys: String, CodingKey {
        case id, replacement, category, note
        case originalSlice = "original_slice"
        case ipaOrTip = "ipa_or_tip"
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let orig = c.decStr(.originalSlice)
        let rep = c.decStr(.replacement)
        let cat = (try? c.decodeIfPresent(SpeakingErrorCategory.self, forKey: .category)) ?? .lexical
        id = DataDomainUtil.nonEmpty(c.decOptStr(.id)) ?? Self.derivedId(category: cat, originalSlice: orig, replacement: rep)
        originalSlice = orig
        replacement = rep
        category = cat
        note = c.decStr(.note)
        ipaOrTip = c.decStr(.ipaOrTip)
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
        original = c.decStr(.original)
        upgraded = c.decStr(.upgraded)
        context = c.decStr(.context)
        meaningHint = c.decStr(.meaningHint)
    }
}

public struct SpeakingClippablePhrase: Codable, Identifiable, Hashable, Sendable {
    public var id: String { "\(phrase)|\(context)" }
    public let phrase: String
    public let context: String
    public internal(set) var meaningHint: String = ""

    private enum CodingKeys: String, CodingKey {
        case phrase, context
        case meaningHint = "meaning_hint"
    }
}

extension SpeakingClippablePhrase {
    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        phrase = c.decStr(.phrase)
        context = c.decStr(.context)
        meaningHint = c.decStr(.meaningHint)
    }
}

public struct ReviewNextRule: Codable, Identifiable, Hashable, Sendable {
    public var id: String { "\(title)|\(detail)" }
    public let title: String
    public let detail: String

    private enum CodingKeys: String, CodingKey { case title, detail }
    private enum LegacyCodingKeys: String, CodingKey { case rule }
}

extension ReviewNextRule {
    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        title = c.decStr(.title)
        let d = c.decStr(.detail)
        detail = !d.isEmpty ? d : ((try? decoder.container(keyedBy: LegacyCodingKeys.self))?.decStr(.rule) ?? "")
    }
}

public typealias SpeakingNextRule = ReviewNextRule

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
        estimatedBand == nil && DataDomainUtil.isBlank(summary)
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

    public func validateAlignment(against userTranscript: String, modelAnswerText: String = "") -> [String] {
        var errors: [String] = []
        let hasTranscript = !DataDomainUtil.isBlank(userTranscript)
        var claimed: [Range<String.Index>] = []
        for (i, ann) in inlineAnnotations.enumerated() {
            let s = ann.originalSlice
            if !DataDomainUtil.isBlank(s) && !hasTranscript {
                errors.append("inline_annotations[\(i)]: user_transcript is empty so \"\(s)\" cannot be aligned")
            } else {
                DataDomainUtil.validateNonOverlappingSlice(
                    s, in: userTranscript, claimed: &claimed,
                    emptyMessage: "inline_annotations[\(i)]: original_slice is empty",
                    overlapMessage: "inline_annotations[\(i)]: original_slice \"\(s)\" overlaps another annotation",
                    missingMessage: "inline_annotations[\(i)]: original_slice \"\(s)\" is not a verbatim substring of user_transcript",
                    into: &errors
                )
            }
        }
        let hasModel = !DataDomainUtil.isBlank(modelAnswerText)
        for (i, h) in modelAnswerHighlights.enumerated() {
            if DataDomainUtil.isBlank(h) {
                errors.append("model_answer_highlights[\(i)]: highlight is empty")
            } else if !hasModel {
                errors.append("model_answer_highlights[\(i)]: model_answer_text is empty so \"\(h)\" cannot be aligned")
            } else if modelAnswerText.range(of: h) == nil {
                errors.append("model_answer_highlights[\(i)]: \"\(h)\" is not a verbatim substring of model_answer_text")
            }
        }
        for (i, u) in upgrades.enumerated() {
            if DataDomainUtil.isBlank(u.upgraded) {
                errors.append("upgrades[\(i)]: upgraded expression is empty")
            } else if !DataDomainUtil.isBlank(u.context) && u.context.range(of: u.upgraded) == nil {
                errors.append("upgrades[\(i)]: upgraded \"\(u.upgraded)\" is not a verbatim substring of context")
            }
        }
        for (i, clip) in clippablePhrases.enumerated() {
            if DataDomainUtil.isBlank(clip.phrase) {
                errors.append("clippable_phrases[\(i)]: phrase is empty")
            } else if DataDomainUtil.isBlank(clip.context) {
                errors.append("clippable_phrases[\(i)]: context is empty for \"\(clip.phrase)\"")
            } else if clip.context.range(of: clip.phrase) == nil {
                errors.append("clippable_phrases[\(i)]: phrase \"\(clip.phrase)\" is not a verbatim substring of context")
            }
        }
        return errors
    }

    public static func fallback(from turn: SpeakingTurn) -> SpeakingTurnAnalysisPayload? {
        guard let raw = DataDomainUtil.nonEmpty(turn.turnFeedback) else { return nil }
        let quoteSet = CharacterSet(charactersIn: "\"'`“”‘’* ")
        var upgrades: [SpeakingUpgradeItem] = []
        var summaryLines: [String] = []
        for rawLine in raw.components(separatedBy: .newlines) {
            var cleaned = rawLine.trimmingCharacters(in: .whitespaces)
            guard !cleaned.isEmpty else { continue }
            for prefix in ["- ", "* ", "• "] where cleaned.hasPrefix(prefix) {
                cleaned = String(cleaned.dropFirst(prefix.count)).trimmingCharacters(in: .whitespaces)
                break
            }
            if let r = cleaned.range(of: "→") ?? cleaned.range(of: "->") {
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
        schemaVersion = c.decInt(.schemaVersion) ?? 1
        estimatedBand = DataDomainUtil.clampedBand(c.decDbl(.estimatedBand))
        summary = c.decStr(.summary)
        inlineAnnotations = c.decLossyFallback(
            SpeakingInlineAnnotation.self, .inlineAnnotations, decoder, fallback: LegacyCodingKeys.inlineFixes
        )
        pronunciationNotes = c.decTrimmedStrings(.pronunciationNotes)
        fluencyNotes = c.decTrimmedStrings(.fluencyNotes)
        upgrades = c.decLossy(SpeakingUpgradeItem.self, .upgrades)
        modelAnswerHighlights = c.decTrimmedStrings(.modelAnswerHighlights)
        clippablePhrases = c.decLossy(SpeakingClippablePhrase.self, .clippablePhrases)
    }
}

// MARK: - Shared Review Criterion Feedback & Session-Level Speaking Payload

public struct ReviewCriterionFeedback: Codable, Identifiable, Hashable, Sendable {
    public var id: String { code }
    public let code: String
    public internal(set) var score: Double? = nil
    public internal(set) var summary: String = ""
    public internal(set) var codeTokens: [String] = []

    public var displayName: String {
        [
            "TA": "任务完成", "TR": "任务回应", "CC": "连贯衔接",
            "FC": "流利连贯", "LR": "词汇资源", "GRA": "语法准确", "P": "发音语调",
        ][code.uppercased()] ?? code
    }

    private enum CodingKeys: String, CodingKey {
        case code, score, summary
        case codeTokens = "code_tokens"
    }
    private enum LegacyCodingKeys: String, CodingKey { case tokens }
}

extension ReviewCriterionFeedback {
    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        code = DataDomainUtil.trimWS(c.decStr(.code)).uppercased()
        score = DataDomainUtil.clampedBand(c.decDbl(.score))
        summary = c.decStr(.summary)
        codeTokens = c.decLossyFallback(String.self, .codeTokens, decoder, fallback: LegacyCodingKeys.tokens)
    }
}

public typealias SpeakingCriterionFeedback = ReviewCriterionFeedback

public struct SpeakingSessionReviewPayload: Codable, Hashable, Sendable {
    public var schemaVersion: Int = 1
    public var executiveDiagnosis: String = ""
    public var criteria: [SpeakingCriterionFeedback] = []
    public var nextRules: [SpeakingNextRule] = []

    public var isEmpty: Bool { DataDomainUtil.isBlank(executiveDiagnosis) && criteria.isEmpty && nextRules.isEmpty }

    private enum CodingKeys: String, CodingKey {
        case criteria
        case schemaVersion = "schema_version"
        case executiveDiagnosis = "executive_diagnosis"
        case nextRules = "next_rules"
    }

    public static func decode(from json: String) -> SpeakingSessionReviewPayload? {
        DataDomainUtil.decodeNonEmptyPayload(Self.self, from: json) { $0.schemaVersion > 0 && !$0.isEmpty }
    }
}

extension SpeakingSessionReviewPayload {
    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        schemaVersion = c.decInt(.schemaVersion) ?? 1
        executiveDiagnosis = c.decStr(.executiveDiagnosis)
        criteria = c.decLossy(SpeakingCriterionFeedback.self, .criteria)
        nextRules = c.decLossy(SpeakingNextRule.self, .nextRules)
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
        turnId = c.decInt(.turnId).map(Int64.init)
            ?? (try? decoder.container(keyedBy: AliasCodingKeys.self))?.decInt(.id).map(Int64.init)
        part = c.decInt(.part)
        turnOrder = c.decInt(.turnOrder)
        sourceQuestionKey = try c.decodeIfPresent(String.self, forKey: .sourceQuestionKey)
        examinerQuestion = try c.decodeIfPresent(String.self, forKey: .examinerQuestion)
        questionAudioUrl = try c.decodeIfPresent(String.self, forKey: .questionAudioUrl)
        questionAudioLocalPath = try c.decodeIfPresent(String.self, forKey: .questionAudioLocalPath)
        questionAudioDurationSec = c.decDbl(.questionAudioDurationSec)
        userAudioUrl = try c.decodeIfPresent(String.self, forKey: .userAudioUrl)
        userAudioLocalPath = try c.decodeIfPresent(String.self, forKey: .userAudioLocalPath)
        userAudioDurationSec = c.decDbl(.userAudioDurationSec)
        userTranscript = try c.decodeIfPresent(String.self, forKey: .userTranscript)
        turnFeedback = try c.decodeIfPresent(String.self, forKey: .turnFeedback)
        analysisPayload = try c.decodeIfPresent(SpeakingTurnAnalysisPayload.self, forKey: .analysisPayload)
        analysisJSON = try c.decodeIfPresent(String.self, forKey: .analysisJSON)
        modelAnswerText = try c.decodeIfPresent(String.self, forKey: .modelAnswerText)
        modelAnswerAudioLocalPath = try c.decodeIfPresent(String.self, forKey: .modelAnswerAudioLocalPath)
        modelAnswerAudioDurationSec = c.decDbl(.modelAnswerAudioDurationSec)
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
        topicTitle = c.decOptStr(.topicTitle)
        partScope = c.decOptStr(.partScope)
        practicedDate = c.decOptStr(.practicedDate)
        durationMin = c.decInt(.durationMin)
        status = try? c.decodeIfPresent(SpeakingStatus.self, forKey: .status)
        bandOverall = c.decDbl(.bandOverall)
        fcScore = c.decDbl(.fcScore)
        lrScore = c.decDbl(.lrScore)
        graScore = c.decDbl(.graScore)
        pScore = c.decDbl(.pScore)
        summaryMd = c.decOptStr(.summaryMd)
        reviewPayload = try? c.decodeIfPresent(SpeakingSessionReviewPayload.self, forKey: .reviewPayload)
        reviewJSON = c.decOptStr(.reviewJSON)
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
