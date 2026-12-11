import Foundation

public enum ReviewDrillSkill: String, Codable, CaseIterable, Identifiable, Hashable, Sendable {
    case listening, reading, writing, speaking

    public var id: String { rawValue }
    public var skill: Skill {
        switch self { case .listening: return .listening; case .reading: return .reading; case .writing: return .writing; case .speaking: return .speaking }
    }
    public init(_ skill: Skill) {
        switch skill { case .listening: self = .listening; case .reading: self = .reading; case .writing: self = .writing; case .speaking: self = .speaking }
    }
    public var expectedDrillKind: ReviewDrillKind { self == .speaking ? .spokenRetell : .cloze }
    public var expectedStimulusKind: ClozeStimulusKind? {
        switch self { case .listening: return .audioClip; case .reading: return .passageBlock; case .writing: return .transferPrompt; case .speaking: return nil }
    }
    public var displayName: String { skill.displayName }
}

public enum ReviewDrillKind: String, Codable, CaseIterable, Identifiable, Hashable, Sendable {
    case cloze = "cloze"
    case spokenRetell = "spoken_retell"
    public var id: String { rawValue }
    public var displayName: String { self == .cloze ? "填空验收" : "口语复述" }
}

public enum ReviewDrillStatus: String, Codable, CaseIterable, Identifiable, Hashable, Sendable {
    case pending, submitted, passed, retry
    public var id: String { rawValue }
    public var displayName: String {
        switch self { case .pending: return "待完成"; case .submitted: return "待 AGY 批改"; case .passed: return "已通过"; case .retry: return "需重练" }
    }
}

public enum ReviewDrillTarget: Codable, Hashable, Sendable {
    case practiceLog(Int64)
    case writingSubmission(Int64)
    case speakingSession(Int64)

    public var recordId: Int64 {
        switch self { case .practiceLog(let id), .writingSubmission(let id), .speakingSession(let id): return id }
    }
    public var targetType: String {
        switch self { case .practiceLog: return "practice_log"; case .writingSubmission: return "writing_submission"; case .speakingSession: return "speaking_session" }
    }
    public var columnName: String {
        switch self { case .practiceLog: return "log_id"; case .writingSubmission: return "writing_submission_id"; case .speakingSession: return "speaking_session_id" }
    }
    public static func forSkill(_ skill: ReviewDrillSkill, recordId: Int64) -> ReviewDrillTarget {
        switch skill { case .listening, .reading: return .practiceLog(recordId); case .writing: return .writingSubmission(recordId); case .speaking: return .speakingSession(recordId) }
    }

    private enum CodingKeys: String, CodingKey {
        case targetType = "target_type", recordId = "record_id", logId = "log_id"
        case writingSubmissionId = "writing_submission_id", speakingSessionId = "speaking_session_id"
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        if let id = c.decInt(.logId).map(Int64.init) { self = .practiceLog(id); return }
        if let id = c.decInt(.writingSubmissionId).map(Int64.init) { self = .writingSubmission(id); return }
        if let id = c.decInt(.speakingSessionId).map(Int64.init) { self = .speakingSession(id); return }
        let kind = c.decStr(.targetType).trimmed.lowercased()
        guard let rid = c.decInt(.recordId).map(Int64.init) else {
            throw DecodingError.dataCorruptedError(forKey: .recordId, in: c, debugDescription: "ReviewDrillTarget requires record_id.")
        }
        switch kind {
        case "practice_log", "log": self = .practiceLog(rid)
        case "writing_submission", "writing": self = .writingSubmission(rid)
        case "speaking_session", "speaking": self = .speakingSession(rid)
        default: throw DecodingError.dataCorruptedError(forKey: .targetType, in: c, debugDescription: "Invalid target_type '\(kind)'.")
        }
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(targetType, forKey: .targetType)
        try c.encode(recordId, forKey: .recordId)
    }
}

public enum ClozeStimulusKind: String, Codable, CaseIterable, Hashable, Sendable {
    case audioClip = "audio_clip"
    case passageBlock = "passage_block"
    case transferPrompt = "transfer_prompt"
}

public struct ClozeBlank: Codable, Identifiable, Hashable, Sendable {
    public var id: Int { index }
    public let index: Int
    public let answer: String
    public let acceptedAnswers: [String]
    public let cue: String

    public init(index: Int, answer: String, acceptedAnswers: [String]? = nil, cue: String = "") {
        let trimmed = answer.trimmed
        self.index = index
        self.answer = trimmed
        self.acceptedAnswers = acceptedAnswers.map { $0.map(\.trimmed) } ?? (trimmed.isEmpty ? [] : [trimmed])
        self.cue = cue.trimmed
    }

    public var effectiveAcceptedAnswers: [String] {
        var out: [String] = [], seen = Set<String>()
        for raw in [answer] + acceptedAnswers {
            let t = raw.trimmed
            if !t.isEmpty, seen.insert(t.lowercased()).inserted { out.append(t) }
        }
        return out
    }

    public func canonicalized() -> ClozeBlank {
        ClozeBlank(index: index, answer: answer.trimmed, acceptedAnswers: acceptedAnswers.isEmpty ? [] : effectiveAcceptedAnswers, cue: cue.trimmed)
    }

    private enum CodingKeys: String, CodingKey {
        case index, answer, cue, acceptedAnswers = "accepted_answers"
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let ans = c.decStr(.answer).trimmed
        self.index = c.decInt(.index) ?? 0
        self.answer = ans
        self.acceptedAnswers = c.contains(.acceptedAnswers) ? c.decLossy(String.self, .acceptedAnswers).map(\.trimmed) : (ans.isEmpty ? [] : [ans])
        self.cue = c.decStr(.cue).trimmed
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(index, forKey: .index); try c.encode(answer, forKey: .answer)
        try c.encode(acceptedAnswers, forKey: .acceptedAnswers); try c.encode(cue, forKey: .cue)
    }
}

public struct ClozeStimulus: Codable, Hashable, Sendable {
    public static let defaultAudioLeadInSec: Double = 3.5
    public static let defaultAudioTailOutSec: Double = 2.0

    public let kind: ClozeStimulusKind
    public let part: Int?
    public let audioStartSec: Double?
    public let audioEndSec: Double?
    public let blockIds: [String]
    public let instruction: String
    public let sourceMistakeRef: String
    internal let invalidKindRaw: String?

    public init(
        kind: ClozeStimulusKind, part: Int? = nil, audioStartSec: Double? = nil, audioEndSec: Double? = nil,
        blockIds: [String] = [], instruction: String = "", sourceMistakeRef: String = ""
    ) {
        self.init(kind: kind, part: part, audioStartSec: audioStartSec, audioEndSec: audioEndSec,
                  blockIds: blockIds, instruction: instruction, sourceMistakeRef: sourceMistakeRef, invalidKindRaw: nil)
    }

    internal init(
        kind: ClozeStimulusKind, part: Int?, audioStartSec: Double?, audioEndSec: Double?,
        blockIds: [String], instruction: String, sourceMistakeRef: String, invalidKindRaw: String?
    ) {
        self.kind = kind; self.part = part
        self.audioStartSec = audioStartSec.flatMap { $0.isFinite ? $0 : nil }
        self.audioEndSec = audioEndSec.flatMap { $0.isFinite ? $0 : nil }
        self.blockIds = blockIds.map(\.trimmed)
        self.instruction = instruction.trimmed
        self.sourceMistakeRef = sourceMistakeRef.trimmed
        self.invalidKindRaw = invalidKindRaw
    }

    public func bufferedAudioWindow(
        totalDurationSec: Double? = nil, leadInSec: Double = Self.defaultAudioLeadInSec, tailOutSec: Double = Self.defaultAudioTailOutSec
    ) -> (startSec: Double, endSec: Double?)? {
        guard kind == .audioClip, let rawStart = audioStartSec, rawStart.isFinite, rawStart >= 0 else { return nil }
        let clampedTotal = totalDurationSec.flatMap { ($0.isFinite && $0 > 0) ? $0 : nil }
        var start = max(0.0, rawStart - max(0.0, leadInSec))
        if let clampedTotal { start = min(start, clampedTotal) }
        let end: Double? = (audioEndSec.flatMap { ($0.isFinite && $0 > rawStart) ? $0 : nil }).map {
            let ext = $0 + max(0.0, tailOutSec)
            return clampedTotal.map { min(ext, $0) } ?? ext
        }
        return (start, end)
    }

    public func canonicalized() -> ClozeStimulus {
        ClozeStimulus(
            kind: kind, part: part, audioStartSec: audioStartSec, audioEndSec: audioEndSec,
            blockIds: blockIds.map(\.trimmed).filter { !$0.isEmpty }, instruction: instruction.trimmed,
            sourceMistakeRef: sourceMistakeRef.trimmed, invalidKindRaw: invalidKindRaw
        )
    }

    private enum CodingKeys: String, CodingKey {
        case kind, part, instruction
        case audioStartSec = "audio_start_sec", audioEndSec = "audio_end_sec"
        case blockIds = "block_ids", sourceMistakeRef = "source_mistake_ref"
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let rawKind = c.decStr(.kind).trimmed
        let parsed = ClozeStimulusKind(rawValue: rawKind)
        self.init(
            kind: parsed ?? .transferPrompt, part: c.decInt(.part), audioStartSec: c.decDbl(.audioStartSec),
            audioEndSec: c.decDbl(.audioEndSec), blockIds: c.decLossy(String.self, .blockIds),
            instruction: c.decStr(.instruction), sourceMistakeRef: c.decStr(.sourceMistakeRef),
            invalidKindRaw: parsed == nil ? rawKind : nil
        )
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(invalidKindRaw ?? kind.rawValue, forKey: .kind)
        if let part { try c.encode(part, forKey: .part) }
        if let audioStartSec { try c.encode(audioStartSec, forKey: .audioStartSec) }
        if let audioEndSec { try c.encode(audioEndSec, forKey: .audioEndSec) }
        if !blockIds.isEmpty || kind == .passageBlock { try c.encode(blockIds, forKey: .blockIds) }
        try c.encode(instruction, forKey: .instruction); try c.encode(sourceMistakeRef, forKey: .sourceMistakeRef)
    }
}

public enum ClozeTemplateSegment: Hashable, Sendable {
    case text(String)
    case blank(Int)
}

public struct ClozeDrillPayload: Codable, Hashable, Sendable {
    public let schemaVersion: Int
    public let template: String
    public let blanks: [ClozeBlank]
    public let stimulus: ClozeStimulus

    public init(schemaVersion: Int = 1, template: String, blanks: [ClozeBlank], stimulus: ClozeStimulus) {
        self.schemaVersion = schemaVersion; self.template = template.trimmed; self.blanks = blanks; self.stimulus = stimulus
    }

    private enum CodingKeys: String, CodingKey {
        case template, blanks, stimulus, schemaVersion = "schema_version"
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.schemaVersion = c.decInt(.schemaVersion) ?? 0
        self.template = c.decStr(.template).trimmed
        self.blanks = c.decLossy(ClozeBlank.self, .blanks)
        self.stimulus = (try? c.decode(ClozeStimulus.self, forKey: .stimulus)) ?? ClozeStimulus(
            kind: .transferPrompt, part: nil, audioStartSec: nil, audioEndSec: nil,
            blockIds: [], instruction: "", sourceMistakeRef: "", invalidKindRaw: "<missing>"
        )
    }

    public static func decode(from json: String) -> ClozeDrillPayload? {
        let trimmed = json.trimmed
        guard trimmed.first == "{", trimmed.last == "}", trimmed != "{}", let data = trimmed.data(using: .utf8) else { return nil }
        return try? LenientJSON.decoder.decode(Self.self, from: data)
    }

    public func canonicalized() -> ClozeDrillPayload {
        ClozeDrillPayload(schemaVersion: schemaVersion, template: template.trimmed, blanks: blanks.map { $0.canonicalized() }, stimulus: stimulus.canonicalized())
    }

    public func encodeCanonicalJSON() -> String { LenientJSON.encodeJSON(canonicalized(), fallback: "{}") }

    public func templateSegments() -> [ClozeTemplateSegment] {
        guard !template.isEmpty else { return [] }
        let matches = DataDomainUtil.matches(ReviewDrillAlignmentValidation.placeholderRegex, in: template)
        guard !matches.isEmpty else { return [.text(template)] }
        var segments: [ClozeTemplateSegment] = [], cursor = template.startIndex
        for m in matches {
            guard let wholeRange = Range(m.range, in: template) else { continue }
            if cursor < wholeRange.lowerBound { segments.append(.text(String(template[cursor..<wholeRange.lowerBound]))) }
            let rawToken = String(template[wholeRange]), inner = String(rawToken.dropFirst(2).dropLast(2))
            if let idx = Int(inner), inner == String(idx) { segments.append(.blank(idx)) } else { segments.append(.text(rawToken)) }
            cursor = wholeRange.upperBound
        }
        if cursor < template.endIndex { segments.append(.text(String(template[cursor...]))) }
        return segments
    }

    public func filledTemplateText() -> String {
        blanks.reduce(template) { $0.replacingOccurrences(of: "{{\($1.index)}}", with: $1.answer) }
    }

    public func validateAlignment(skill: ReviewDrillSkill, context: ReviewDrillAlignmentContext = .empty) -> [String] {
        var errors: [String] = []
        if schemaVersion != 1 { errors.append("schema_version must be 1 (got \(schemaVersion))") }
        if skill == .speaking { errors.append("cloze payload is not valid for speaking skill") }
        if DataDomainUtil.isBlank(template) { errors.append("template must not be empty") }
        if !(1...4).contains(blanks.count) { errors.append("blanks count must be in 1...4 (got \(blanks.count))") }

        for (offset, blank) in blanks.enumerated() {
            let expectedIdx = offset + 1
            if blank.index != expectedIdx { errors.append("blanks[\(offset)].index must be \(expectedIdx) (got \(blank.index))") }
            let trimmedAns = blank.answer.trimmed
            if trimmedAns.isEmpty {
                errors.append("blanks[\(offset)].answer must not be empty")
            } else {
                let wc = ReviewDrillAlignmentValidation.blankWordCount(trimmedAns)
                if !(1...5).contains(wc) { errors.append("blanks[\(offset)].answer word count must be in 1...5 (got \(wc) for \"\(trimmedAns)\")") }
            }
            if blank.acceptedAnswers.isEmpty { errors.append("blanks[\(offset)].accepted_answers must not be empty") }
            else if blank.acceptedAnswers.contains(where: DataDomainUtil.isBlank) { errors.append("blanks[\(offset)].accepted_answers contains an empty entry") }
            if let reason = ReviewDrillAlignmentValidation.cueSpoilerReason(cue: blank.cue, answer: trimmedAns) {
                errors.append("blanks[\(offset)].cue violates no-hint rule: \(reason)")
            }
        }

        if !DataDomainUtil.isBlank(template) {
            let matches = DataDomainUtil.matches(ReviewDrillAlignmentValidation.placeholderRegex, in: template)
            var counts: [Int: Int] = [:], stripped = template
            for m in matches.reversed() {
                guard let r = Range(m.range, in: template) else { continue }
                let token = String(template[r]), inner = String(token.dropFirst(2).dropLast(2))
                if !blanks.isEmpty, let idx = Int(inner), inner == String(idx), (1...blanks.count).contains(idx) {
                    counts[idx, default: 0] += 1
                } else {
                    errors.append("template contains undeclared or malformed placeholder \(token)")
                }
                if let sr = Range(m.range, in: stripped) { stripped.replaceSubrange(sr, with: " ") }
            }
            if stripped.contains("{{") || stripped.contains("}}") { errors.append("template contains unclosed or stray placeholder braces") }
            if !blanks.isEmpty {
                for expectedIdx in 1...blanks.count {
                    let seen = counts[expectedIdx, default: 0]
                    if seen == 0 { errors.append("template is missing required placeholder {{\(expectedIdx)}}") }
                    else if seen > 1 { errors.append("template contains duplicate placeholder {{\(expectedIdx)}} (\(seen) occurrences)") }
                }
            }
        }

        if let invalidKind = stimulus.invalidKindRaw {
            errors.append("stimulus.kind '\(invalidKind)' is invalid")
        } else if let expectedKind = skill.expectedStimulusKind, stimulus.kind != expectedKind {
            errors.append("stimulus.kind must be '\(expectedKind.rawValue)' for \(skill.rawValue) (got '\(stimulus.kind.rawValue)')")
        }

        switch skill {
        case .listening:
            if let part = stimulus.part {
                if !(1...4).contains(part) { errors.append("listening stimulus.part must be in 1...4 (got \(part))") }
            } else { errors.append("listening stimulus.part is required") }
            if let start = stimulus.audioStartSec {
                if !start.isFinite || start < 0 { errors.append("listening stimulus.audio_start_sec must be >= 0") }
                if let end = stimulus.audioEndSec, !end.isFinite || end <= start {
                    errors.append("listening stimulus.audio_end_sec (\(end)) must be greater than audio_start_sec (\(start))")
                }
            } else { errors.append("listening stimulus.audio_start_sec is required") }

        case .reading:
            let validPart: Int?
            if let part = stimulus.part {
                if !(1...3).contains(part) { errors.append("reading stimulus.part must be in 1...3 (got \(part))"); validPart = nil }
                else { validPart = part }
            } else { errors.append("reading stimulus.part is required"); validPart = nil }

            let cleanedBlockIds = stimulus.blockIds.map(\.trimmed)
            if cleanedBlockIds.isEmpty {
                errors.append("reading stimulus.block_ids must not be empty")
            } else {
                if cleanedBlockIds.count > 2 { errors.append("reading stimulus.block_ids supports at most 2 blocks (got \(cleanedBlockIds.count))") }
                if cleanedBlockIds.contains(where: \.isEmpty) { errors.append("reading stimulus.block_ids contains an empty block_id") }
                if Set(cleanedBlockIds).count != cleanedBlockIds.count { errors.append("reading stimulus.block_ids contains duplicate block_id values") }
            }

            if let part = validPart, !cleanedBlockIds.isEmpty, let blocksByPart = context.contentBlocksByPart {
                let blockMap = Dictionary(uniqueKeysWithValues: (blocksByPart[part] ?? []).map { ($0.id, $0) })
                var matchedTexts: [String] = [], allFound = true
                for bid in cleanedBlockIds where !bid.isEmpty {
                    if let block = blockMap[bid] { matchedTexts.append(block.text) }
                    else { allFound = false; errors.append("reading stimulus.block_ids '\(bid)' does not exist in practice_materials part \(part)") }
                }
                if allFound && !matchedTexts.isEmpty {
                    let combined = matchedTexts.joined(separator: " ")
                    for (offset, blank) in blanks.enumerated() {
                        let ans = blank.answer.trimmed
                        if !ans.isEmpty && !ReviewDrillAlignmentValidation.containsCaseInsensitiveVerbatimTerm(ans, in: combined) {
                            errors.append("reading blanks[\(offset)].answer \"\(ans)\" is not an exact case-insensitive substring of passage block_ids \(cleanedBlockIds)")
                        }
                    }
                }
            }

        case .writing:
            if let essay = context.essayText, !DataDomainUtil.isBlank(essay), !DataDomainUtil.isBlank(template) {
                let stripped = DataDomainUtil.replaceMatches(ReviewDrillAlignmentValidation.placeholderRegex, in: template, with: " ")
                let maxSim = max(
                    ReviewDrillAlignmentValidation.maxSentenceWordJaccard(candidate: stripped, essayText: essay),
                    ReviewDrillAlignmentValidation.maxSentenceWordJaccard(candidate: filledTemplateText(), essayText: essay)
                )
                if maxSim >= 0.70 {
                    errors.append("writing transfer_prompt template is too similar to original essay (word Jaccard \(String(format: "%.2f", maxSim)) >= 0.70)")
                }
            }

        case .speaking:
            break
        }

        if let qid = context.questionItemId, let validIds = context.validQuestionItemIds, !validIds.contains(qid) {
            errors.append("question_item_id \(qid) does not belong to target practice_log")
        }
        return errors
    }
}

public struct SpokenRetellPayload: Codable, Hashable, Sendable {
    public let schemaVersion: Int
    public let semanticPointsZh: [String]

    public init(schemaVersion: Int = 1, semanticPointsZh: [String]) {
        self.schemaVersion = schemaVersion; self.semanticPointsZh = semanticPointsZh.map(\.trimmed)
    }

    private enum CodingKeys: String, CodingKey {
        case schemaVersion = "schema_version", semanticPointsZh = "semantic_points_zh"
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.schemaVersion = c.decInt(.schemaVersion) ?? 0
        self.semanticPointsZh = c.decLossy(String.self, .semanticPointsZh).map(\.trimmed)
    }

    public static func decode(from json: String) -> SpokenRetellPayload? {
        let trimmed = json.trimmed
        guard trimmed.first == "{", trimmed.last == "}", trimmed != "{}", let data = trimmed.data(using: .utf8) else { return nil }
        return try? LenientJSON.decoder.decode(Self.self, from: data)
    }

    public func canonicalized() -> SpokenRetellPayload {
        SpokenRetellPayload(schemaVersion: schemaVersion, semanticPointsZh: semanticPointsZh.map(\.trimmed))
    }

    public func encodeCanonicalJSON() -> String { LenientJSON.encodeJSON(canonicalized(), fallback: "{}") }

    public func validateAlignment(context: ReviewDrillAlignmentContext = .empty) -> [String] {
        var errors: [String] = []
        if schemaVersion != 1 { errors.append("schema_version must be 1 (got \(schemaVersion))") }
        if !(1...6).contains(semanticPointsZh.count) { errors.append("semantic_points_zh count must be in 1...6 (got \(semanticPointsZh.count))") }
        for (idx, rawPoint) in semanticPointsZh.enumerated() {
            let trimmed = rawPoint.trimmed
            if trimmed.isEmpty { errors.append("semantic_points_zh[\(idx)] must not be empty"); continue }
            if !ReviewDrillAlignmentValidation.containsCJKCharacter(trimmed) {
                errors.append("semantic_points_zh[\(idx)] must contain at least one Chinese character")
            }
            if let reason = ReviewDrillAlignmentValidation.spokenSemanticCueEnglishLeakReason(trimmed) {
                errors.append("semantic_points_zh[\(idx)] violates pure-Chinese rule: \(reason)")
            }
        }
        if let turnId = context.speakingTurnId {
            if let validTurnIds = context.validSpeakingTurnIds, !validTurnIds.contains(turnId) {
                errors.append("speaking_turn_id \(turnId) does not belong to target speaking_session")
            }
        } else { errors.append("speaking_turn_id is required for spoken_retell drills") }
        return errors
    }
}

public struct ReviewDrillSpeakingContext: Codable, Hashable, Sendable {
    public let speakingTurnPart: Int?
    public let examinerQuestion: String
    public let modelAnswerText: String
    public let originalUserTranscript: String
    public let userAudioAbsPath: String?
    public let userAudioExists: Bool

    public init(
        speakingTurnPart: Int? = nil, examinerQuestion: String = "", modelAnswerText: String = "",
        originalUserTranscript: String = "", userAudioAbsPath: String? = nil, userAudioExists: Bool = false
    ) {
        self.speakingTurnPart = speakingTurnPart; self.examinerQuestion = examinerQuestion
        self.modelAnswerText = modelAnswerText; self.originalUserTranscript = originalUserTranscript
        self.userAudioAbsPath = userAudioAbsPath; self.userAudioExists = userAudioExists
    }

    private enum CodingKeys: String, CodingKey {
        case speakingTurnPart = "speaking_turn_part", examinerQuestion = "examiner_question"
        case modelAnswerText = "model_answer_text", originalUserTranscript = "original_user_transcript"
        case userAudioAbsPath = "user_audio_abs_path", userAudioExists = "user_audio_exists"
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.init(
            speakingTurnPart: c.decInt(.speakingTurnPart), examinerQuestion: c.decStr(.examinerQuestion),
            modelAnswerText: c.decStr(.modelAnswerText), originalUserTranscript: c.decStr(.originalUserTranscript),
            userAudioAbsPath: c.decOptStr(.userAudioAbsPath), userAudioExists: c.decBool(.userAudioExists) ?? false
        )
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encOrNil(speakingTurnPart, forKey: .speakingTurnPart); try c.encode(examinerQuestion, forKey: .examinerQuestion)
        try c.encode(modelAnswerText, forKey: .modelAnswerText); try c.encode(originalUserTranscript, forKey: .originalUserTranscript)
        try c.encOrNil(userAudioAbsPath, forKey: .userAudioAbsPath); try c.encode(userAudioExists, forKey: .userAudioExists)
    }
}

public struct ReviewDrillAlignmentContext: Sendable {
    public var contentBlocksByPart: [Int: [ContentBlock]]?
    public var essayText: String?
    public var validQuestionItemIds: Set<Int64>?
    public var questionItemId: Int64?
    public var validSpeakingTurnIds: Set<Int64>?
    public var speakingTurnId: Int64?

    public static let empty = ReviewDrillAlignmentContext()

    public init(
        contentBlocksByPart: [Int: [ContentBlock]]? = nil, essayText: String? = nil,
        validQuestionItemIds: Set<Int64>? = nil, questionItemId: Int64? = nil,
        validSpeakingTurnIds: Set<Int64>? = nil, speakingTurnId: Int64? = nil
    ) {
        self.contentBlocksByPart = contentBlocksByPart; self.essayText = essayText
        self.validQuestionItemIds = validQuestionItemIds; self.questionItemId = questionItemId
        self.validSpeakingTurnIds = validSpeakingTurnIds; self.speakingTurnId = speakingTurnId
    }
}

public struct ReviewDrillRecord: Codable, Identifiable, Hashable, Sendable {
    public let id: Int64
    public let skill: ReviewDrillSkill
    public let drillKind: ReviewDrillKind
    public let logId: Int64?
    public let questionItemId: Int64?
    public let writingSubmissionId: Int64?
    public let speakingSessionId: Int64?
    public let speakingTurnId: Int64?
    public let sortOrder: Int
    public let payloadJSON: String
    public let explanation: String
    public let reviewStatus: ReviewDrillStatus
    public let userAudioLocalPath: String
    public let userAudioDurationSec: Double?
    public let userTranscript: String
    public let agyFeedback: String
    public let isPassed: Bool
    public let passedAt: String?
    public let attemptCount: Int
    public let lastAttemptAt: String?
    public let createdAt: String
    public let updatedAt: String
    public private(set) var speakingTurnContext: ReviewDrillSpeakingContext?

    public init(
        id: Int64, skill: ReviewDrillSkill, drillKind: ReviewDrillKind,
        logId: Int64? = nil, questionItemId: Int64? = nil, writingSubmissionId: Int64? = nil,
        speakingSessionId: Int64? = nil, speakingTurnId: Int64? = nil,
        sortOrder: Int = 0, payloadJSON: String = "{}", explanation: String = "",
        reviewStatus: ReviewDrillStatus? = nil, userAudioLocalPath: String = "",
        userAudioDurationSec: Double? = nil, userTranscript: String = "", agyFeedback: String = "",
        isPassed: Bool = false, passedAt: String? = nil, attemptCount: Int = 0,
        lastAttemptAt: String? = nil, createdAt: String = "", updatedAt: String = "",
        speakingTurnContext: ReviewDrillSpeakingContext? = nil
    ) {
        self.id = id; self.skill = skill; self.drillKind = drillKind
        self.logId = logId; self.questionItemId = questionItemId
        self.writingSubmissionId = writingSubmissionId; self.speakingSessionId = speakingSessionId
        self.speakingTurnId = speakingTurnId; self.sortOrder = sortOrder
        self.payloadJSON = payloadJSON; self.explanation = explanation
        self.reviewStatus = reviewStatus ?? (isPassed ? .passed : (attemptCount > 0 ? .retry : .pending))
        self.userAudioLocalPath = userAudioLocalPath
        self.userAudioDurationSec = userAudioDurationSec.flatMap { ($0.isFinite && $0 >= 0) ? $0 : nil }
        self.userTranscript = userTranscript; self.agyFeedback = agyFeedback
        self.isPassed = isPassed; self.passedAt = passedAt
        self.attemptCount = attemptCount; self.lastAttemptAt = lastAttemptAt
        self.createdAt = createdAt; self.updatedAt = updatedAt
        self.speakingTurnContext = speakingTurnContext
    }

    public func withSpeakingContext(_ context: ReviewDrillSpeakingContext?) -> ReviewDrillRecord {
        var copy = self; copy.speakingTurnContext = context; return copy
    }

    public var target: ReviewDrillTarget? {
        if let logId { return .practiceLog(logId) }
        if let writingSubmissionId { return .writingSubmission(writingSubmissionId) }
        if let speakingSessionId { return .speakingSession(speakingSessionId) }
        return nil
    }
    public var isSubmitted: Bool { reviewStatus == .submitted }
    public var hasSubmittedAudio: Bool { !userAudioLocalPath.trimmed.isEmpty }
    public var decodedClozePayload: ClozeDrillPayload? { drillKind == .cloze ? ClozeDrillPayload.decode(from: payloadJSON) : nil }
    public var decodedSpokenPayload: SpokenRetellPayload? { drillKind == .spokenRetell ? SpokenRetellPayload.decode(from: payloadJSON) : nil }

    public func canonicalPayloadSignature() -> String {
        ReviewDrillAlignmentValidation.canonicalPayloadSignature(kind: drillKind, rawJSON: payloadJSON)
    }

    public func validateAlignment(context: ReviewDrillAlignmentContext = .empty) -> [String] {
        var ctx = context
        if ctx.questionItemId == nil { ctx.questionItemId = questionItemId }
        if ctx.speakingTurnId == nil { ctx.speakingTurnId = speakingTurnId }
        var errors: [String] = []
        if drillKind != skill.expectedDrillKind {
            errors.append("drill_kind '\(drillKind.rawValue)' is incompatible with skill '\(skill.rawValue)'")
        }
        switch drillKind {
        case .cloze:
            guard let payload = decodedClozePayload else { errors.append("payload_json is not a valid ClozeDrillPayload JSON object"); return errors }
            errors.append(contentsOf: payload.validateAlignment(skill: skill, context: ctx))
        case .spokenRetell:
            guard let payload = decodedSpokenPayload else {
                errors.append("payload_json is not a valid SpokenRetellPayload JSON object")
                if ctx.speakingTurnId == nil { errors.append("speaking_turn_id is required for spoken_retell drills") }
                return errors
            }
            errors.append(contentsOf: payload.validateAlignment(context: ctx))
        }
        return errors
    }

    private enum CodingKeys: String, CodingKey {
        case id, skill, explanation
        case drillKind = "drill_kind", logId = "log_id", questionItemId = "question_item_id"
        case writingSubmissionId = "writing_submission_id", speakingSessionId = "speaking_session_id"
        case speakingTurnId = "speaking_turn_id", sortOrder = "sort_order", payloadJSON = "payload_json"
        case reviewStatus = "review_status", userAudioLocalPath = "user_audio_local_path"
        case userAudioDurationSec = "user_audio_duration_sec", userTranscript = "user_transcript"
        case agyFeedback = "agy_feedback", isPassed = "is_passed", passedAt = "passed_at"
        case attemptCount = "attempt_count", lastAttemptAt = "last_attempt_at"
        case createdAt = "created_at", updatedAt = "updated_at", speakingTurnContext = "speaking_turn_context"
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.init(
            id: Int64(c.decInt(.id) ?? 0), skill: try c.req(.skill), drillKind: try c.req(.drillKind),
            logId: c.decInt(.logId).map(Int64.init), questionItemId: c.decInt(.questionItemId).map(Int64.init),
            writingSubmissionId: c.decInt(.writingSubmissionId).map(Int64.init),
            speakingSessionId: c.decInt(.speakingSessionId).map(Int64.init),
            speakingTurnId: c.decInt(.speakingTurnId).map(Int64.init), sortOrder: c.decInt(.sortOrder) ?? 0,
            payloadJSON: c.decStr(.payloadJSON, "{}"), explanation: c.decStr(.explanation),
            reviewStatus: c.decOptStr(.reviewStatus).flatMap(ReviewDrillStatus.init(rawValue:)),
            userAudioLocalPath: c.decStr(.userAudioLocalPath), userAudioDurationSec: c.decDbl(.userAudioDurationSec),
            userTranscript: c.decStr(.userTranscript), agyFeedback: c.decStr(.agyFeedback),
            isPassed: c.decBool(.isPassed) ?? false, passedAt: c.decOptStr(.passedAt),
            attemptCount: c.decInt(.attemptCount) ?? 0, lastAttemptAt: c.decOptStr(.lastAttemptAt),
            createdAt: c.decStr(.createdAt), updatedAt: c.decStr(.updatedAt),
            speakingTurnContext: try? c.decodeIfPresent(ReviewDrillSpeakingContext.self, forKey: .speakingTurnContext)
        )
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(id, forKey: .id); try c.encode(skill, forKey: .skill); try c.encode(drillKind, forKey: .drillKind)
        try c.encOrNil(logId, forKey: .logId); try c.encOrNil(questionItemId, forKey: .questionItemId)
        try c.encOrNil(writingSubmissionId, forKey: .writingSubmissionId); try c.encOrNil(speakingSessionId, forKey: .speakingSessionId)
        try c.encOrNil(speakingTurnId, forKey: .speakingTurnId); try c.encode(sortOrder, forKey: .sortOrder)
        try c.encode(payloadJSON, forKey: .payloadJSON); try c.encode(explanation, forKey: .explanation)
        try c.encode(reviewStatus, forKey: .reviewStatus); try c.encode(userAudioLocalPath, forKey: .userAudioLocalPath)
        try c.encOrNil(userAudioDurationSec, forKey: .userAudioDurationSec); try c.encode(userTranscript, forKey: .userTranscript)
        try c.encode(agyFeedback, forKey: .agyFeedback); try c.encode(isPassed, forKey: .isPassed)
        try c.encOrNil(passedAt, forKey: .passedAt); try c.encode(attemptCount, forKey: .attemptCount)
        try c.encOrNil(lastAttemptAt, forKey: .lastAttemptAt); try c.encode(createdAt, forKey: .createdAt)
        try c.encode(updatedAt, forKey: .updatedAt); try c.encodeIfPresent(speakingTurnContext, forKey: .speakingTurnContext)
    }
}

public struct ReviewDrillDraft: Codable, Hashable, Sendable {
    public var skill: ReviewDrillSkill?
    public var drillKind: ReviewDrillKind?
    public var questionItemId: Int64?
    public var speakingTurnId: Int64?
    public var sortOrder: Int?
    public var clozePayload: ClozeDrillPayload?
    public var spokenPayload: SpokenRetellPayload?
    public var payloadJSON: String?
    public var explanation: String

    private init(
        skill: ReviewDrillSkill?, drillKind: ReviewDrillKind?, questionItemId: Int64?, speakingTurnId: Int64?,
        sortOrder: Int?, clozePayload: ClozeDrillPayload?, spokenPayload: SpokenRetellPayload?, payloadJSON: String?, explanation: String
    ) {
        self.skill = skill; self.drillKind = drillKind; self.questionItemId = questionItemId
        self.speakingTurnId = speakingTurnId; self.sortOrder = sortOrder
        self.clozePayload = clozePayload; self.spokenPayload = spokenPayload
        self.payloadJSON = payloadJSON; self.explanation = explanation.trimmed
    }

    public init(
        skill: ReviewDrillSkill? = nil, drillKind: ReviewDrillKind? = nil, questionItemId: Int64? = nil,
        speakingTurnId: Int64? = nil, sortOrder: Int? = nil, clozePayload: ClozeDrillPayload, explanation: String = ""
    ) {
        self.init(skill: skill, drillKind: drillKind ?? .cloze, questionItemId: questionItemId, speakingTurnId: speakingTurnId,
                  sortOrder: sortOrder, clozePayload: clozePayload, spokenPayload: nil, payloadJSON: nil, explanation: explanation)
    }

    public init(
        skill: ReviewDrillSkill? = nil, drillKind: ReviewDrillKind? = nil, questionItemId: Int64? = nil,
        speakingTurnId: Int64? = nil, sortOrder: Int? = nil, spokenPayload: SpokenRetellPayload, explanation: String = ""
    ) {
        self.init(skill: skill, drillKind: drillKind ?? .spokenRetell, questionItemId: questionItemId, speakingTurnId: speakingTurnId,
                  sortOrder: sortOrder, clozePayload: nil, spokenPayload: spokenPayload, payloadJSON: nil, explanation: explanation)
    }

    public init(
        skill: ReviewDrillSkill? = nil, drillKind: ReviewDrillKind? = nil, questionItemId: Int64? = nil,
        speakingTurnId: Int64? = nil, sortOrder: Int? = nil, payloadJSON: String, explanation: String = ""
    ) {
        self.init(skill: skill, drillKind: drillKind, questionItemId: questionItemId, speakingTurnId: speakingTurnId,
                  sortOrder: sortOrder, clozePayload: nil, spokenPayload: nil, payloadJSON: payloadJSON, explanation: explanation)
    }

    private enum CodingKeys: String, CodingKey {
        case skill, explanation, payload
        case drillKind = "drill_kind", questionItemId = "question_item_id"
        case speakingTurnId = "speaking_turn_id", sortOrder = "sort_order", payloadJSON = "payload_json"
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let skill = c.decOptStr(.skill).flatMap { ReviewDrillSkill(rawValue: $0.trimmed.lowercased()) }
        let kind = c.decOptStr(.drillKind).flatMap { ReviewDrillKind(rawValue: $0.trimmed.lowercased()) }
        var pJSON = c.decOptStr(.payloadJSON)
        var cloze: ClozeDrillPayload? = nil, spoken: SpokenRetellPayload? = nil
        if c.contains(.payload) {
            if let rawStr = try? c.decode(String.self, forKey: .payload) {
                pJSON = rawStr
            } else {
                switch kind ?? skill?.expectedDrillKind {
                case .spokenRetell: spoken = try? c.decode(SpokenRetellPayload.self, forKey: .payload)
                case .cloze: cloze = try? c.decode(ClozeDrillPayload.self, forKey: .payload)
                case nil:
                    if let rawObj = try? c.decode(ReviewDrillRawJSONValue.self, forKey: .payload),
                       let encoded = (try? LenientJSON.sortedEncoder.encode(rawObj)).flatMap({ String(data: $0, encoding: .utf8) })
                    {
                        pJSON = encoded
                        if let dict = rawObj.dictionaryValue {
                            if dict["semantic_points_zh"] != nil { spoken = SpokenRetellPayload.decode(from: encoded) }
                            else if dict["template"] != nil || dict["blanks"] != nil { cloze = ClozeDrillPayload.decode(from: encoded) }
                        }
                    }
                }
            }
        }
        self.init(
            skill: skill, drillKind: kind, questionItemId: c.decInt(.questionItemId).map(Int64.init),
            speakingTurnId: c.decInt(.speakingTurnId).map(Int64.init), sortOrder: c.decInt(.sortOrder),
            clozePayload: cloze, spokenPayload: spoken, payloadJSON: pJSON, explanation: c.decStr(.explanation)
        )
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encOrNil(skill, forKey: .skill); try c.encOrNil(drillKind, forKey: .drillKind)
        try c.encOrNil(questionItemId, forKey: .questionItemId); try c.encOrNil(speakingTurnId, forKey: .speakingTurnId)
        try c.encOrNil(sortOrder, forKey: .sortOrder)
        if let clozePayload { try c.encode(clozePayload, forKey: .payload) }
        else if let spokenPayload { try c.encode(spokenPayload, forKey: .payload) }
        else if let payloadJSON { try c.encode(payloadJSON, forKey: .payloadJSON) }
        try c.encode(explanation, forKey: .explanation)
    }

    public func resolvedPayloadJSON(expectedKind: ReviewDrillKind) throws -> String {
        switch expectedKind {
        case .cloze:
            if let clozePayload { return clozePayload.encodeCanonicalJSON() }
            if let raw = payloadJSON {
                let valid = try ReviewDrillAlignmentValidation.requireValidJSONObject(raw, fieldName: "payload_json")
                return ClozeDrillPayload.decode(from: valid)?.encodeCanonicalJSON() ?? ReviewDrillAlignmentValidation.canonicalJSONObjectString(valid)
            }
            throw DatabaseError.invalidData("Cloze review drill requires payload or payload_json.")
        case .spokenRetell:
            if let spokenPayload { return spokenPayload.encodeCanonicalJSON() }
            if let raw = payloadJSON {
                let valid = try ReviewDrillAlignmentValidation.requireValidJSONObject(raw, fieldName: "payload_json")
                return SpokenRetellPayload.decode(from: valid)?.encodeCanonicalJSON() ?? ReviewDrillAlignmentValidation.canonicalJSONObjectString(valid)
            }
            throw DatabaseError.invalidData("Spoken retell review drill requires payload or payload_json.")
        }
    }

    public func validateAlignment(expectedSkill: ReviewDrillSkill, context: ReviewDrillAlignmentContext = .empty) -> [String] {
        var errors: [String] = []
        if let s = skill, s != expectedSkill { errors.append("skill '\(s.rawValue)' does not match target skill '\(expectedSkill.rawValue)'") }
        let expectedKind = expectedSkill.expectedDrillKind
        if let k = drillKind, k != expectedKind { errors.append("drill_kind '\(k.rawValue)' does not match expected '\(expectedKind.rawValue)' for \(expectedSkill.rawValue)") }
        if expectedSkill == .writing && (questionItemId != nil || speakingTurnId != nil) {
            errors.append("writing drills must not set question_item_id or speaking_turn_id")
        }
        if (expectedSkill == .listening || expectedSkill == .reading) && speakingTurnId != nil {
            errors.append("\(expectedSkill.rawValue) drills must not set speaking_turn_id")
        }
        if expectedSkill == .speaking && questionItemId != nil { errors.append("speaking drills must not set question_item_id") }

        var ctx = context
        if ctx.questionItemId == nil { ctx.questionItemId = questionItemId }
        if ctx.speakingTurnId == nil { ctx.speakingTurnId = speakingTurnId }

        switch expectedKind {
        case .cloze:
            guard let payload = clozePayload ?? payloadJSON.flatMap(ClozeDrillPayload.decode(from:)) else {
                errors.append("payload_json is missing or not a valid ClozeDrillPayload JSON object"); return errors
            }
            errors.append(contentsOf: payload.validateAlignment(skill: expectedSkill, context: ctx))
        case .spokenRetell:
            guard let payload = spokenPayload ?? payloadJSON.flatMap(SpokenRetellPayload.decode(from:)) else {
                errors.append("payload_json is missing or not a valid SpokenRetellPayload JSON object")
                if ctx.speakingTurnId == nil { errors.append("speaking_turn_id is required for spoken_retell drills") }
                return errors
            }
            errors.append(contentsOf: payload.validateAlignment(context: ctx))
        }
        return errors
    }
}

public struct ReviewDrillProgressSummary: Codable, Hashable, Sendable {
    public let targetType: String
    public let recordId: Int64
    public let skill: ReviewDrillSkill?
    public let totalCount: Int
    public let passedCount: Int
    public let submittedCount: Int
    public let attemptedCount: Int
    public let lastAttemptAt: String?
    public let latestPassedAt: String?

    public var pendingCount: Int { max(0, totalCount - passedCount) }
    public var hasDrills: Bool { totalCount > 0 }
    public var isRecordPassed: Bool { totalCount > 0 && passedCount == totalCount }
    public var isAwaitingAgyReview: Bool { totalCount > 0 && !isRecordPassed && (passedCount + submittedCount >= totalCount) }
    public var passRate: Double { totalCount > 0 ? ((Double(passedCount) / Double(totalCount)) * 10_000.0).rounded() / 10_000.0 : 0.0 }

    public init(
        targetType: String, recordId: Int64, skill: ReviewDrillSkill? = nil, totalCount: Int, passedCount: Int,
        submittedCount: Int = 0, attemptedCount: Int = 0, lastAttemptAt: String? = nil, latestPassedAt: String? = nil
    ) {
        self.targetType = targetType; self.recordId = recordId; self.skill = skill
        let safeTotal = max(0, totalCount), safePassed = max(0, min(passedCount, safeTotal))
        self.totalCount = safeTotal; self.passedCount = safePassed
        self.submittedCount = max(0, min(submittedCount, max(0, safeTotal - safePassed)))
        self.attemptedCount = max(0, attemptedCount)
        self.lastAttemptAt = lastAttemptAt; self.latestPassedAt = latestPassedAt
    }

    public static func empty(target: ReviewDrillTarget, skill: ReviewDrillSkill? = nil) -> ReviewDrillProgressSummary {
        ReviewDrillProgressSummary(targetType: target.targetType, recordId: target.recordId, skill: skill, totalCount: 0, passedCount: 0)
    }

    private enum CodingKeys: String, CodingKey {
        case skill, targetType = "target_type", recordId = "record_id"
        case totalCount = "total_count", passedCount = "passed_count", submittedCount = "submitted_count"
        case pendingCount = "pending_count", attemptedCount = "attempted_count"
        case isRecordPassed = "is_record_passed", isAwaitingAgyReview = "is_awaiting_agy_review"
        case passRate = "pass_rate", lastAttemptAt = "last_attempt_at", latestPassedAt = "latest_passed_at"
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.init(
            targetType: c.decStr(.targetType), recordId: Int64(c.decInt(.recordId) ?? 0),
            skill: c.decOptStr(.skill).flatMap(ReviewDrillSkill.init(rawValue:)),
            totalCount: c.decInt(.totalCount) ?? 0, passedCount: c.decInt(.passedCount) ?? 0,
            submittedCount: c.decInt(.submittedCount) ?? 0, attemptedCount: c.decInt(.attemptedCount) ?? 0,
            lastAttemptAt: c.decOptStr(.lastAttemptAt), latestPassedAt: c.decOptStr(.latestPassedAt)
        )
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(targetType, forKey: .targetType); try c.encode(recordId, forKey: .recordId)
        try c.encOrNil(skill, forKey: .skill); try c.encode(totalCount, forKey: .totalCount)
        try c.encode(passedCount, forKey: .passedCount); try c.encode(submittedCount, forKey: .submittedCount)
        try c.encode(pendingCount, forKey: .pendingCount); try c.encode(attemptedCount, forKey: .attemptedCount)
        try c.encode(isRecordPassed, forKey: .isRecordPassed); try c.encode(isAwaitingAgyReview, forKey: .isAwaitingAgyReview)
        try c.encode(passRate, forKey: .passRate); try c.encOrNil(lastAttemptAt, forKey: .lastAttemptAt)
        try c.encOrNil(latestPassedAt, forKey: .latestPassedAt)
    }
}

public struct ReviewDrillGradeInput: Codable, Hashable, Sendable {
    public let drillId: Int64
    public let passed: Bool
    public let userTranscript: String
    public let agyFeedback: String

    public init(drillId: Int64, passed: Bool, userTranscript: String, agyFeedback: String) {
        self.drillId = drillId; self.passed = passed; self.userTranscript = userTranscript.trimmed; self.agyFeedback = agyFeedback.trimmed
    }

    private enum CodingKeys: String, CodingKey {
        case passed, drillId = "drill_id", userTranscript = "user_transcript", agyFeedback = "agy_feedback"
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        guard let id = c.decInt(.drillId).map(Int64.init) else {
            throw DecodingError.dataCorruptedError(forKey: .drillId, in: c, debugDescription: "ReviewDrillGradeInput requires integer drill_id.")
        }
        guard let passedVal = c.decBool(.passed) else {
            throw DecodingError.dataCorruptedError(forKey: .passed, in: c, debugDescription: "ReviewDrillGradeInput requires boolean passed.")
        }
        self.init(drillId: id, passed: passedVal, userTranscript: c.decStr(.userTranscript), agyFeedback: c.decStr(.agyFeedback))
    }
}

public struct ReviewDrillGradeResult: Codable, Hashable, Sendable {
    public let gradedCount: Int
    public let passedCount: Int
    public let retryCount: Int
    public let drills: [ReviewDrillRecord]
    public let sessionProgress: [ReviewDrillProgressSummary]

    public init(drills: [ReviewDrillRecord], sessionProgress: [ReviewDrillProgressSummary]) {
        self.gradedCount = drills.count
        var p = 0, r = 0
        for d in drills { if d.reviewStatus == .passed { p += 1 } else if d.reviewStatus == .retry { r += 1 } }
        self.passedCount = p; self.retryCount = r; self.drills = drills; self.sessionProgress = sessionProgress
    }

    private enum CodingKeys: String, CodingKey {
        case drills, gradedCount = "graded_count", passedCount = "passed_count"
        case retryCount = "retry_count", sessionProgress = "session_progress"
    }
}

public struct ReviewDrillSyncResult: Codable, Hashable, Sendable {
    public let targetType: String
    public let recordId: Int64
    public let skill: ReviewDrillSkill
    public let totalCount: Int
    public let insertedCount: Int
    public let updatedCount: Int
    public let deletedCount: Int
    public let preservedPassedCount: Int
    public let resetProgress: Bool
    public let alignmentErrors: [String]
    public let progress: ReviewDrillProgressSummary
    public let drills: [ReviewDrillRecord]

    public init(
        targetType: String, recordId: Int64, skill: ReviewDrillSkill, totalCount: Int, insertedCount: Int,
        updatedCount: Int, deletedCount: Int, preservedPassedCount: Int, resetProgress: Bool,
        alignmentErrors: [String], progress: ReviewDrillProgressSummary, drills: [ReviewDrillRecord]
    ) {
        self.targetType = targetType; self.recordId = recordId; self.skill = skill; self.totalCount = totalCount
        self.insertedCount = insertedCount; self.updatedCount = updatedCount; self.deletedCount = deletedCount
        self.preservedPassedCount = preservedPassedCount; self.resetProgress = resetProgress
        self.alignmentErrors = alignmentErrors; self.progress = progress; self.drills = drills
    }

    private enum CodingKeys: String, CodingKey {
        case skill, progress, drills, targetType = "target_type", recordId = "record_id"
        case totalCount = "total_count", insertedCount = "inserted_count", updatedCount = "updated_count"
        case deletedCount = "deleted_count", preservedPassedCount = "preserved_passed_count"
        case resetProgress = "reset_progress", alignmentErrors = "alignment_errors"
    }
}

public struct ReviewDrillInspectItem: Codable, Identifiable, Hashable, Sendable {
    public var id: String { "\(targetType):\(recordId)" }
    public let skill: ReviewDrillSkill
    public let targetType: String
    public let recordId: Int64
    public let title: String
    public let practicedDate: String
    public let isGraded: Bool
    public let wrongOrGuessedCount: Int?
    public let totalCount: Int
    public let passedCount: Int
    public let submittedCount: Int
    public let pendingCount: Int
    public let isRecordPassed: Bool
    public let isAwaitingAgyReview: Bool
    public let isMissingDrills: Bool
    public let alignmentErrors: [String]
    public let drills: [ReviewDrillRecord]

    public init(
        skill: ReviewDrillSkill, targetType: String, recordId: Int64, title: String, practicedDate: String,
        isGraded: Bool, wrongOrGuessedCount: Int? = nil, totalCount: Int, passedCount: Int,
        submittedCount: Int = 0, isMissingDrills: Bool, alignmentErrors: [String] = [], drills: [ReviewDrillRecord] = []
    ) {
        self.skill = skill; self.targetType = targetType; self.recordId = recordId; self.title = title
        self.practicedDate = practicedDate; self.isGraded = isGraded; self.wrongOrGuessedCount = wrongOrGuessedCount
        let safeTotal = max(0, totalCount), safePassed = max(0, min(passedCount, safeTotal))
        let safeSubmitted = max(0, min(submittedCount, max(0, safeTotal - safePassed)))
        self.totalCount = safeTotal; self.passedCount = safePassed; self.submittedCount = safeSubmitted
        self.pendingCount = max(0, safeTotal - safePassed)
        self.isRecordPassed = safeTotal > 0 && safePassed == safeTotal
        self.isAwaitingAgyReview = safeTotal > 0 && !self.isRecordPassed && (safePassed + safeSubmitted >= safeTotal)
        self.isMissingDrills = isMissingDrills; self.alignmentErrors = alignmentErrors; self.drills = drills
    }

    private enum CodingKeys: String, CodingKey {
        case skill, title, drills, targetType = "target_type", recordId = "record_id"
        case practicedDate = "practiced_date", isGraded = "is_graded", wrongOrGuessedCount = "wrong_or_guessed_count"
        case totalCount = "total_count", passedCount = "passed_count", submittedCount = "submitted_count"
        case pendingCount = "pending_count", isRecordPassed = "is_record_passed"
        case isAwaitingAgyReview = "is_awaiting_agy_review", isMissingDrills = "is_missing_drills"
        case alignmentErrors = "alignment_errors"
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.init(
            skill: try c.req(.skill), targetType: c.decStr(.targetType), recordId: Int64(c.decInt(.recordId) ?? 0),
            title: c.decStr(.title), practicedDate: c.decStr(.practicedDate), isGraded: c.decBool(.isGraded) ?? false,
            wrongOrGuessedCount: c.decInt(.wrongOrGuessedCount), totalCount: c.decInt(.totalCount) ?? 0,
            passedCount: c.decInt(.passedCount) ?? 0, submittedCount: c.decInt(.submittedCount) ?? 0,
            isMissingDrills: c.decBool(.isMissingDrills) ?? false,
            alignmentErrors: c.decLossy(String.self, .alignmentErrors), drills: c.decLossy(ReviewDrillRecord.self, .drills)
        )
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(skill, forKey: .skill); try c.encode(targetType, forKey: .targetType)
        try c.encode(recordId, forKey: .recordId); try c.encode(title, forKey: .title)
        try c.encode(practicedDate, forKey: .practicedDate); try c.encode(isGraded, forKey: .isGraded)
        try c.encOrNil(wrongOrGuessedCount, forKey: .wrongOrGuessedCount); try c.encode(totalCount, forKey: .totalCount)
        try c.encode(passedCount, forKey: .passedCount); try c.encode(submittedCount, forKey: .submittedCount)
        try c.encode(pendingCount, forKey: .pendingCount); try c.encode(isRecordPassed, forKey: .isRecordPassed)
        try c.encode(isAwaitingAgyReview, forKey: .isAwaitingAgyReview); try c.encode(isMissingDrills, forKey: .isMissingDrills)
        try c.encode(alignmentErrors, forKey: .alignmentErrors); try c.encode(drills, forKey: .drills)
    }
}

public struct ReviewDrillInspectReport: Codable, Hashable, Sendable {
    public let skillFilter: ReviewDrillSkill?
    public let targetType: String?
    public let recordId: Int64?
    public let pendingOnly: Bool
    public let submittedOnly: Bool
    public let scannedRecordCount: Int
    public let totalRecordsWithDrills: Int
    public let passedRecordCount: Int
    public let pendingRecordCount: Int
    public let missingDrillsRecordCount: Int
    public let totalDrillCount: Int
    public let totalPassedDrillCount: Int
    public let totalSubmittedDrillCount: Int
    public let alignmentErrorCount: Int
    public let alignmentErrors: [String]
    public let missingDrillsRecords: [ReviewDrillInspectItem]
    public let items: [ReviewDrillInspectItem]

    public var isRecordPassed: Bool {
        guard targetType != nil else { return false }
        return items.first?.isRecordPassed ?? (totalDrillCount > 0 && totalPassedDrillCount == totalDrillCount)
    }
    public var isAwaitingAgyReview: Bool {
        guard targetType != nil else { return false }
        return items.first?.isAwaitingAgyReview ?? (totalDrillCount > 0 && !isRecordPassed && (totalPassedDrillCount + totalSubmittedDrillCount >= totalDrillCount))
    }

    public init(
        skillFilter: ReviewDrillSkill? = nil, targetType: String? = nil, recordId: Int64? = nil,
        pendingOnly: Bool = false, submittedOnly: Bool = false, scannedRecordCount: Int,
        totalRecordsWithDrills: Int, passedRecordCount: Int, pendingRecordCount: Int,
        missingDrillsRecordCount: Int, totalDrillCount: Int, totalPassedDrillCount: Int,
        totalSubmittedDrillCount: Int = 0, alignmentErrors: [String],
        missingDrillsRecords: [ReviewDrillInspectItem], items: [ReviewDrillInspectItem]
    ) {
        self.skillFilter = skillFilter; self.targetType = targetType; self.recordId = recordId
        self.pendingOnly = pendingOnly; self.submittedOnly = submittedOnly
        self.scannedRecordCount = scannedRecordCount; self.totalRecordsWithDrills = totalRecordsWithDrills
        self.passedRecordCount = passedRecordCount; self.pendingRecordCount = pendingRecordCount
        self.missingDrillsRecordCount = missingDrillsRecordCount; self.totalDrillCount = totalDrillCount
        self.totalPassedDrillCount = totalPassedDrillCount; self.totalSubmittedDrillCount = max(0, totalSubmittedDrillCount)
        self.alignmentErrorCount = alignmentErrors.count; self.alignmentErrors = alignmentErrors
        self.missingDrillsRecords = missingDrillsRecords; self.items = items
    }

    private enum CodingKeys: String, CodingKey {
        case items, skillFilter = "skill_filter", targetType = "target_type", recordId = "record_id"
        case pendingOnly = "pending_only", submittedOnly = "submitted_only", scannedRecordCount = "scanned_record_count"
        case totalRecordsWithDrills = "total_records_with_drills", passedRecordCount = "passed_record_count"
        case pendingRecordCount = "pending_record_count", missingDrillsRecordCount = "missing_drills_record_count"
        case totalDrillCount = "total_drill_count", totalPassedDrillCount = "total_passed_drill_count"
        case totalSubmittedDrillCount = "total_submitted_drill_count", isRecordPassed = "is_record_passed"
        case isAwaitingAgyReview = "is_awaiting_agy_review", alignmentErrorCount = "alignment_error_count"
        case alignmentErrors = "alignment_errors", missingDrillsRecords = "missing_drills_records"
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.init(
            skillFilter: c.decOptStr(.skillFilter).flatMap(ReviewDrillSkill.init(rawValue:)),
            targetType: c.decOptStr(.targetType), recordId: c.decInt(.recordId).map(Int64.init),
            pendingOnly: c.decBool(.pendingOnly) ?? false, submittedOnly: c.decBool(.submittedOnly) ?? false,
            scannedRecordCount: c.decInt(.scannedRecordCount) ?? 0, totalRecordsWithDrills: c.decInt(.totalRecordsWithDrills) ?? 0,
            passedRecordCount: c.decInt(.passedRecordCount) ?? 0, pendingRecordCount: c.decInt(.pendingRecordCount) ?? 0,
            missingDrillsRecordCount: c.decInt(.missingDrillsRecordCount) ?? 0, totalDrillCount: c.decInt(.totalDrillCount) ?? 0,
            totalPassedDrillCount: c.decInt(.totalPassedDrillCount) ?? 0, totalSubmittedDrillCount: c.decInt(.totalSubmittedDrillCount) ?? 0,
            alignmentErrors: c.decLossy(String.self, .alignmentErrors),
            missingDrillsRecords: c.decLossy(ReviewDrillInspectItem.self, .missingDrillsRecords),
            items: c.decLossy(ReviewDrillInspectItem.self, .items)
        )
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encOrNil(skillFilter, forKey: .skillFilter); try c.encOrNil(targetType, forKey: .targetType)
        try c.encOrNil(recordId, forKey: .recordId); try c.encode(pendingOnly, forKey: .pendingOnly)
        try c.encode(submittedOnly, forKey: .submittedOnly); try c.encode(scannedRecordCount, forKey: .scannedRecordCount)
        try c.encode(totalRecordsWithDrills, forKey: .totalRecordsWithDrills); try c.encode(passedRecordCount, forKey: .passedRecordCount)
        try c.encode(pendingRecordCount, forKey: .pendingRecordCount); try c.encode(missingDrillsRecordCount, forKey: .missingDrillsRecordCount)
        try c.encode(totalDrillCount, forKey: .totalDrillCount); try c.encode(totalPassedDrillCount, forKey: .totalPassedDrillCount)
        try c.encode(totalSubmittedDrillCount, forKey: .totalSubmittedDrillCount); try c.encode(isRecordPassed, forKey: .isRecordPassed)
        try c.encode(isAwaitingAgyReview, forKey: .isAwaitingAgyReview); try c.encode(alignmentErrorCount, forKey: .alignmentErrorCount)
        try c.encode(alignmentErrors, forKey: .alignmentErrors); try c.encode(missingDrillsRecords, forKey: .missingDrillsRecords)
        try c.encode(items, forKey: .items)
    }
}

internal enum ReviewDrillRawJSONValue: Codable {
    case object([String: ReviewDrillRawJSONValue]), array([ReviewDrillRawJSONValue])
    case string(String), int(Int64), double(Double), bool(Bool), null

    var dictionaryValue: [String: ReviewDrillRawJSONValue]? { if case .object(let d) = self { return d }; return nil }

    init(from decoder: Decoder) throws {
        if let container = try? decoder.container(keyedBy: LenientJSON.DynamicKey.self) {
            var dict: [String: ReviewDrillRawJSONValue] = [:]
            for key in container.allKeys { dict[key.stringValue] = (try? container.decode(ReviewDrillRawJSONValue.self, forKey: key)) ?? .null }
            self = .object(dict)
        } else if var unkeyed = try? decoder.unkeyedContainer() {
            var arr: [ReviewDrillRawJSONValue] = []
            while !unkeyed.isAtEnd { arr.append((try? unkeyed.decode(ReviewDrillRawJSONValue.self)) ?? .null) }
            self = .array(arr)
        } else {
            let s = try decoder.singleValueContainer()
            if s.decodeNil() { self = .null }
            else if let b = try? s.decode(Bool.self) { self = .bool(b) }
            else if let i = try? s.decode(Int64.self) { self = .int(i) }
            else if let d = try? s.decode(Double.self) { self = .double(d) }
            else if let v = try? s.decode(String.self) { self = .string(v) }
            else { self = .null }
        }
    }

    func encode(to encoder: Encoder) throws {
        switch self {
        case .object(let dict):
            var c = encoder.container(keyedBy: LenientJSON.DynamicKey.self)
            for (k, v) in dict { try c.encode(v, forKey: .init(k)) }
        case .array(let arr):
            var c = encoder.unkeyedContainer()
            for v in arr { try c.encode(v) }
        case .string(let v): var c = encoder.singleValueContainer(); try c.encode(v)
        case .int(let v): var c = encoder.singleValueContainer(); try c.encode(v)
        case .double(let v): var c = encoder.singleValueContainer(); try c.encode(v)
        case .bool(let v): var c = encoder.singleValueContainer(); try c.encode(v)
        case .null: var c = encoder.singleValueContainer(); try c.encodeNil()
        }
    }
}

internal enum ReviewDrillAlignmentValidation {
    static let placeholderRegex = DataDomainUtil.rx(#"\{\{[^}]*\}\}"#)
    private static let cueUnderscorePatternRegex = DataDomainUtil.rx(
        #"(?:_{2,}|[A-Za-z]\s*(?:_|\*){2,}|(?<![A-Za-z])[A-Za-z](?:\s+_)+|(?<![A-Za-z])[A-Za-z]\s*\.{3,})"#
    )
    private static let cueInitialLetterHintRegex = DataDomainUtil.rx(
        #"(?i)(?:首字母|开头字母|拼写提示|提示字母|前\s*\d+\s*个?字母|第\s*[一二两12]\s*个?字母|以\s*['"“‘]?[A-Za-z]['"”’]?\s*开头|(?:^|[\s(（\[【·,，;；:：])[A-Za-z]\s*开头|\b(?:starts?|begins?)\s+with\s+['"]?[A-Za-z]|\b(?:first|initial)\s+letter\b|\bspelling\s+hint\b)"#
    )
    private static let cueLengthHintRegex = DataDomainUtil.rx(
        #"(?i)(?:(?:\d+|[一二两三四五六七八九十])\s*个?字母|词长|字母数|共\s*\d+\s*个?字母|\b\d+\s*-?\s*(?:letters?|chars?|characters?)\b|\b(?:word\s*length|letter\s*count)\b)"#
    )
    private static let spokenMultiWordEnglishHintRegex = DataDomainUtil.rx(#"[A-Za-z]{2,}\s+[A-Za-z]{2,}"#)
    private static let spokenLongEnglishWordHintRegex = DataDomainUtil.rx(#"[A-Za-z]{4,}"#)
    private static let jaccardWordRegex = DataDomainUtil.rx(#"[A-Za-z0-9]+(?:'[A-Za-z0-9]+)?"#)

    static func containsCJKCharacter(_ text: String) -> Bool {
        text.unicodeScalars.contains { (0x4E00...0x9FFF).contains($0.value) }
    }

    static func spokenSemanticCueEnglishLeakReason(_ text: String) -> String? {
        if DataDomainUtil.firstMatch(spokenMultiWordEnglishHintRegex, in: text) != nil { return "contains multi-word English phrase" }
        if DataDomainUtil.firstMatch(spokenLongEnglishWordHintRegex, in: text) != nil { return "contains English word of 4+ letters" }
        return nil
    }

    static func blankWordCount(_ answer: String) -> Int {
        answer.trimmed.split(whereSeparator: \.isWhitespace).count
    }

    static func cueSpoilerReason(cue: String, answer: String) -> String? {
        let trimmedCue = cue.trimmed
        guard !trimmedCue.isEmpty else { return nil }
        if DataDomainUtil.firstMatch(cueUnderscorePatternRegex, in: trimmedCue) != nil { return "contains underscore/blank or letter-pattern spoiler" }
        if DataDomainUtil.firstMatch(cueInitialLetterHintRegex, in: trimmedCue) != nil { return "contains initial-letter or spelling hint" }
        if DataDomainUtil.firstMatch(cueLengthHintRegex, in: trimmedCue) != nil { return "contains word-length or letter-count hint" }
        let cleanAnswer = DataDomainUtil.collapseWhitespace(DataDomainUtil.normalizeSmartQuotes(answer.trimmed, includeDouble: true, includeDashes: true))
        let asciiLetters = cleanAnswer.utf8.reduce(into: 0) { if DataDomainUtil.isASCIILetter($1) { $0 += 1 } }
        return (asciiLetters >= 3 && containsCaseInsensitiveVerbatimTerm(cleanAnswer, in: trimmedCue))
            ? "leaks target answer \"\(cleanAnswer)\"" : nil
    }

    static func containsCaseInsensitiveVerbatimTerm(_ term: String, in text: String) -> Bool {
        let normTerm = DataDomainUtil.collapseWhitespace(DataDomainUtil.normalizeSmartQuotes(term, includeDouble: true, includeDashes: true)).lowercased()
        let normText = DataDomainUtil.collapseWhitespace(DataDomainUtil.normalizeSmartQuotes(text, includeDouble: true, includeDashes: true)).lowercased()
        guard !normTerm.isEmpty, !normText.isEmpty else { return false }
        let startsAlnum = normTerm.unicodeScalars.first.map { CharacterSet.alphanumerics.contains($0) } ?? false
        let endsAlnum = normTerm.unicodeScalars.last.map { CharacterSet.alphanumerics.contains($0) } ?? false
        let pattern = (startsAlnum ? "(?<![A-Za-z0-9])" : "") + NSRegularExpression.escapedPattern(for: normTerm) + (endsAlnum ? "(?![A-Za-z0-9])" : "")
        return DataDomainUtil.firstMatch(DataDomainUtil.cachedRegex(pattern), in: normText) != nil
    }

    static func maxSentenceWordJaccard(candidate: String, essayText: String) -> Double {
        let candWords = extractWordSet(from: candidate)
        guard !candWords.isEmpty else { return 0.0 }
        var maxSim = 0.0
        for sentence in splitSentences(from: essayText) {
            let sentWords = extractWordSet(from: sentence)
            guard sentWords.count >= 3 else { continue }
            let inter = candWords.intersection(sentWords).count
            guard inter > 0 else { continue }
            let sim = Double(inter) / Double(candWords.union(sentWords).count)
            if sim > maxSim { maxSim = sim }
        }
        return maxSim
    }

    private static func extractWordSet(from text: String) -> Set<String> {
        let norm = DataDomainUtil.normalizeSmartQuotes(text, includeDouble: true, includeDashes: true).lowercased()
        return Set(DataDomainUtil.matches(jaccardWordRegex, in: norm).compactMap { Range($0.range, in: norm).map { String(norm[$0]) } })
    }

    static func splitSentences(from text: String) -> [String] {
        DataDomainUtil.nonEmptyLines(text).flatMap(WritingReviewPayload.splitParagraphSentences)
    }

    static func requireValidJSONObject(_ raw: String, fieldName: String) throws -> String {
        let trimmed = raw.trimmed
        guard !trimmed.isEmpty, let data = trimmed.data(using: .utf8),
              (try? JSONSerialization.jsonObject(with: data, options: [])) is [String: Any]
        else { throw DatabaseError.invalidData("\(fieldName) must be a valid JSON object.") }
        return trimmed
    }

    static func canonicalJSONObjectString(_ raw: String) -> String {
        let trimmed = raw.trimmed
        guard !trimmed.isEmpty, let data = trimmed.data(using: .utf8),
              let parsed = try? JSONSerialization.jsonObject(with: data, options: []),
              JSONSerialization.isValidJSONObject(parsed),
              let canonicalData = try? JSONSerialization.data(withJSONObject: parsed, options: [.sortedKeys, .withoutEscapingSlashes]),
              let str = String(data: canonicalData, encoding: .utf8)
        else { return trimmed }
        return str
    }

    static func canonicalPayloadSignature(kind: ReviewDrillKind, rawJSON: String) -> String {
        switch kind {
        case .cloze: if let d = ClozeDrillPayload.decode(from: rawJSON) { return d.encodeCanonicalJSON() }
        case .spokenRetell: if let d = SpokenRetellPayload.decode(from: rawJSON) { return d.encodeCanonicalJSON() }
        }
        return canonicalJSONObjectString(rawJSON)
    }
}
