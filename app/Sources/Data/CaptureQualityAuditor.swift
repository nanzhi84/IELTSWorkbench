import Foundation

public struct CaptureQualityAnomaly: Codable, Equatable, Hashable, Sendable {
    public let code: String
    public let severity: String
    public let message: String
    public let details: [String: String]?

    public init(code: String, severity: String, message: String, details: [String: String]? = nil) {
        self.code = code
        self.severity = severity
        self.message = message
        self.details = details
    }
}

public struct CaptureQualityMetrics: Codable, Equatable, Hashable, Sendable {
    public var kind: String
    public var isFullTest: Bool = false
    public var expectedQuestions: Int? = nil
    public var questionCount: Int = 0
    public var partCount: Int = 0
    public var distinctParts: [Int] = []
    public var missingQuestionNumbers: [Int] = []
    public var duplicateQuestionNumbers: [Int] = []
    public var missingCorrectAnswerCount: Int = 0
    public var missingQuestionTextCount: Int = 0
    public var missingTranscriptExcerptCount: Int = 0
    public var missingOfficialExplanationCount: Int = 0
    public var materialCount: Int = 0
    public var contentBlockCount: Int = 0
    public var questionGroupCount: Int = 0
    public var expectedAudioParts: Int = 0
    public var audioUrlCount: Int = 0
    public var audioLocalCachedCount: Int = 0
    public var failedMediaDownloads: Int = 0
    public var expectedImageCount: Int = 0
    public var imageLocalCachedCount: Int = 0
    public var wordCount: Int? = nil
    public var hasPromptText: Bool? = nil
    public var hasEssayText: Bool? = nil
    public var richnessTier: Int
    public var richnessScore: Int
    public var richnessBefore: Int?
    public var richnessAfter: Int

    private enum CodingKeys: String, CodingKey {
        case kind
        case isFullTest = "is_full_test"
        case expectedQuestions = "expected_questions"
        case questionCount = "question_count"
        case partCount = "part_count"
        case distinctParts = "distinct_parts"
        case missingQuestionNumbers = "missing_question_numbers"
        case duplicateQuestionNumbers = "duplicate_question_numbers"
        case missingCorrectAnswerCount = "missing_correct_answer_count"
        case missingQuestionTextCount = "missing_question_text_count"
        case missingTranscriptExcerptCount = "missing_transcript_excerpt_count"
        case missingOfficialExplanationCount = "missing_official_explanation_count"
        case materialCount = "material_count"
        case contentBlockCount = "content_block_count"
        case questionGroupCount = "question_group_count"
        case expectedAudioParts = "expected_audio_parts"
        case audioUrlCount = "audio_url_count"
        case audioLocalCachedCount = "audio_local_cached_count"
        case failedMediaDownloads = "failed_media_downloads"
        case expectedImageCount = "expected_image_count"
        case imageLocalCachedCount = "image_local_cached_count"
        case wordCount = "word_count"
        case hasPromptText = "has_prompt_text"
        case hasEssayText = "has_essay_text"
        case richnessTier = "richness_tier"
        case richnessScore = "richness_score"
        case richnessBefore = "richness_before"
        case richnessAfter = "richness_after"
    }
}

public struct CaptureQualityAuditResult: Codable, Equatable, Hashable, Sendable {
    public let metrics: CaptureQualityMetrics
    public let anomalies: [CaptureQualityAnomaly]
    public let richnessScore: Int
    public let richnessTier: Int
    public let qualityJSON: String
    public let anomaliesJSON: String
    public let hasRegression: Bool

    private enum CodingKeys: String, CodingKey {
        case metrics, anomalies
        case richnessScore = "richness_score"
        case richnessTier = "richness_tier"
        case qualityJSON = "quality_json"
        case anomaliesJSON = "anomalies_json"
        case hasRegression = "has_regression"
    }
}

/// Evaluates structural completeness, field coverage, media integrity, and overwrite richness
/// regressions on parsed captures. Usable from both `IELTSData` and `IELTSWeb`.
public enum CaptureQualityAuditor {
    private struct AuditCollector {
        var anomalies: [CaptureQualityAnomaly] = []

        mutating func add(_ code: String, _ severity: String, _ message: String, _ details: [String: String]? = nil) {
            anomalies.append(CaptureQualityAnomaly(code: code, severity: severity, message: message, details: details))
        }

        mutating func addCount(_ n: Int, _ code: String, _ sev: String, _ msg: @autoclosure () -> String) {
            if n > 0 { add(code, sev, msg(), ["count": "\(n)"]) }
        }

        mutating func addParts(_ parts: [Int], _ code: String, _ sev: String, _ msg: @autoclosure () -> String) {
            if !parts.isEmpty { add(code, sev, msg(), ["parts": joinInts(parts)]) }
        }

        mutating func addMediaFailures(_ count: Int, context: String) {
            if count > 0 {
                add("media_download_failed", "error", "\(count) media download(s) failed during \(context).", ["failed_count": "\(count)"])
            }
        }

        mutating func finish(metrics: CaptureQualityMetrics, checkRegression: Bool = true) -> CaptureQualityAuditResult {
            var hasRegression = false
            if checkRegression, let before = metrics.richnessBefore, metrics.richnessAfter < before {
                add(
                    "regression", "error", "Capture richness regressed from \(before) to \(metrics.richnessAfter).",
                    ["richness_before": "\(before)", "richness_after": "\(metrics.richnessAfter)"]
                )
                hasRegression = true
            }
            return CaptureQualityAuditResult(
                metrics: metrics, anomalies: anomalies, richnessScore: metrics.richnessScore, richnessTier: metrics.richnessTier,
                qualityJSON: ObsCompactJSON.encode(metrics) ?? "{}",
                anomaliesJSON: anomalies.isEmpty ? "[]" : (ObsCompactJSON.encode(anomalies) ?? "[]"),
                hasRegression: hasRegression
            )
        }
    }

    public static func audit(
        draft: CaptureDraft, richnessBefore: Int? = nil, failedMediaDownloads: Int = 0,
        attachmentStore: AttachmentStore? = nil, checkLocalMediaCache: Bool = true
    ) -> CaptureQualityAuditResult {
        switch draft {
        case .objectiveTest(let o):
            return auditObjective(o, richnessBefore: richnessBefore, failedMediaDownloads: failedMediaDownloads,
                                  attachmentStore: attachmentStore, checkLocalMediaCache: checkLocalMediaCache)
        case .writing(let w):
            return auditWriting(w, richnessBefore: richnessBefore, failedMediaDownloads: failedMediaDownloads,
                                attachmentStore: attachmentStore, checkLocalMediaCache: checkLocalMediaCache)
        case .speaking(let s):
            return auditSpeaking(s, richnessBefore: richnessBefore, failedMediaDownloads: failedMediaDownloads,
                                 attachmentStore: attachmentStore, checkLocalMediaCache: checkLocalMediaCache)
        case .snapshot(let snap):
            return auditSnapshot(snap, richnessBefore: richnessBefore)
        }
    }

    public static func auditObjective(
        _ draft: CapturedObjectiveTestDraft, richnessBefore: Int? = nil, failedMediaDownloads: Int = 0,
        attachmentStore: AttachmentStore? = nil, checkLocalMediaCache: Bool = true
    ) -> CaptureQualityAuditResult {
        var col = AuditCollector()
        let items = draft.items
        let materials = draft.materials
        let distinctParts = Set(items.map(\.part)).filter { $0 > 0 }.sorted()

        var seenCounts: [Int: Int] = [:]
        seenCounts.reserveCapacity(items.count)
        for item in items { seenCounts[item.qNum, default: 0] += 1 }
        let duplicateQNums = seenCounts.filter { $0.value > 1 }.map(\.key).sorted()
        let uniqueQNums = Set(seenCounts.keys).filter { $0 > 0 }
        let minQ = uniqueQNums.min()
        let maxQ = uniqueQNums.max()

        let isFullTest = draft.totalQuestions >= BandCalculator.fullTestMinimumQuestions
            || distinctParts.count >= (draft.skill == .listening ? 4 : 3)
            || (minQ == 1 && (maxQ ?? 0) >= BandCalculator.fullTestMinimumQuestions)
        let expectedRange: ClosedRange<Int>? = isFullTest ? 1...40 : minQ.flatMap { lo in maxQ.flatMap { $0 >= lo ? lo...$0 : nil } }
        let expectedQuestions = expectedRange?.count
        let missingQNums = expectedRange.map { $0.filter { !uniqueQNums.contains($0) } } ?? []

        if items.isEmpty { col.add("empty_items", "error", "Objective capture produced zero question items.") }
        if !duplicateQNums.isEmpty {
            col.add("duplicate_question_numbers", "error", "Duplicate question numbers detected.", ["q_nums": joinInts(duplicateQNums)])
        }
        if !missingQNums.isEmpty {
            let nearFull = isFullTest && duplicateQNums.isEmpty
                && items.count >= BandCalculator.fullTestMinimumQuestions && uniqueQNums == Set(1...items.count)
            col.add(
                isFullTest ? "incomplete_question_count" : "question_number_gap", nearFull ? "warning" : "error",
                isFullTest
                    ? "Full \(draft.skill.rawValue) test missing \(missingQNums.count) of 40 expected questions."
                    : "Question numbering has \(missingQNums.count) gap(s) within captured range.",
                ["missing_count": "\(missingQNums.count)", "missing_q_nums": joinInts(Array(missingQNums.prefix(12)))]
            )
        }
        if !items.isEmpty {
            let correctCount = items.filter(\.isCorrect).count
            let maxPossible = max(draft.totalQuestions, items.count)
            if draft.rawScore < 0 || draft.rawScore > maxPossible || draft.rawScore != correctCount {
                col.add(
                    "score_mismatch", "error",
                    "raw_score (\(draft.rawScore)) does not match item correctness count (\(correctCount)).",
                    ["raw_score": "\(draft.rawScore)", "correct_items": "\(correctCount)", "total_questions": "\(maxPossible)"]
                )
            }
        }

        var sharedStemCoveredQNums = Set<Int>()
        for m in materials {
            for g in m.questionGroups where (!isBlank(g.sharedStem) || !isBlank(g.instruction)) && g.qStart > 0 && g.qEnd >= g.qStart {
                sharedStemCoveredQNums.formUnion(g.qStart...g.qEnd)
            }
        }

        var missingCorrect = 0
        var missingQText = 0
        var missingUncoveredQText = 0
        var missingExcerpt = 0
        var missingExplanation = 0
        for item in items {
            if isBlank(item.correctAnswer) { missingCorrect += 1 }
            if isBlank(item.questionText) {
                missingQText += 1
                if !sharedStemCoveredQNums.contains(item.qNum) { missingUncoveredQText += 1 }
            }
            if isBlank(item.transcriptExcerpt) { missingExcerpt += 1 }
            if isBlank(item.officialExplanation) { missingExplanation += 1 }
        }
        col.addCount(missingCorrect, "missing_correct_answer", "error", "\(missingCorrect) question item(s) missing correct_answer.")
        if !items.isEmpty && missingUncoveredQText == items.count {
            col.addCount(
                missingUncoveredQText, "missing_question_text", "warning",
                "All \(items.count) question items lack question_text and shared group stems."
            )
        }

        let blockCount = materials.reduce(0) { $0 + $1.contentBlocks.count }
        let groupCount = materials.reduce(0) { $0 + $1.questionGroups.count }
        let materialsByPart = Dictionary(grouping: materials, by: \.part)
        let itemsByPart = Dictionary(grouping: items, by: \.part)

        if !distinctParts.isEmpty {
            let missingParts = distinctParts.filter { part in
                let hasBlocks = (materialsByPart[part] ?? []).contains { !$0.contentBlocks.isEmpty }
                return !hasBlocks && (draft.skill == .reading || !(itemsByPart[part] ?? []).contains { !isBlank($0.transcriptExcerpt) })
            }
            if draft.skill == .reading {
                col.addParts(missingParts, "missing_reading_passage", "error", "Reading part(s) missing passage content blocks.")
            } else if draft.skill == .listening {
                col.addParts(
                    missingParts, "missing_listening_transcript", "warning",
                    "Listening part(s) missing transcript content blocks and item excerpts."
                )
            }
        }

        var audioUrlCount = 0
        var audioLocalCachedCount = 0
        var audioRichnessCount = 0
        var expectedAudioParts = 0
        if draft.skill == .listening {
            let listeningParts = Set(distinctParts).union(materials.map(\.part).filter { $0 > 0 }).sorted()
            expectedAudioParts = listeningParts.count
            var missingAudio: [Int] = []
            var uncachedAudio: [Int] = []
            for part in listeningParts {
                let mats = materialsByPart[part] ?? []
                let hasUrl = mats.contains { !isBlank($0.audioUrl) }
                let cachedLocal = mats.contains { isLocalCachedPath($0.audioLocalPath, attachmentStore: attachmentStore) }
                let anyLocal = mats.contains { !isBlank($0.audioLocalPath) }
                if hasUrl { audioUrlCount += 1 }
                if cachedLocal { audioLocalCachedCount += 1 }
                if hasUrl || anyLocal { audioRichnessCount += 1 }
                if !hasUrl && !anyLocal { missingAudio.append(part) }
                else if checkLocalMediaCache && !cachedLocal { uncachedAudio.append(part) }
            }
            col.addParts(missingAudio, "missing_listening_audio", "error", "Listening part(s) missing audio URL and local file.")
            if checkLocalMediaCache {
                col.addParts(
                    uncachedAudio, "uncached_listening_audio", "warning",
                    "Listening part(s) have remote audio URL without cached local audio file."
                )
            }
        } else {
            for m in materials {
                let hasUrl = !isBlank(m.audioUrl)
                if hasUrl { audioUrlCount += 1 }
                if isLocalCachedPath(m.audioLocalPath, attachmentStore: attachmentStore) { audioLocalCachedCount += 1 }
                if hasUrl || !isBlank(m.audioLocalPath) { audioRichnessCount += 1 }
            }
        }

        var expectedImageCount = 0
        var imageLocalCachedCount = 0
        var imageRichnessCount = 0
        var missingDiagramGroups = 0
        var uncachedImageGroups = 0
        for m in materials {
            for g in m.questionGroups {
                let urls = (g.imageUrls ?? []).map(DataDomainUtil.trimWS).filter { !$0.isEmpty }
                let locals = (g.imageLocalPaths ?? []).map(DataDomainUtil.trimWS).filter { !$0.isEmpty }
                let cached = locals.filter { isLocalCachedPath($0, attachmentStore: attachmentStore) }
                let total = max(urls.count, locals.count)
                imageRichnessCount += total
                expectedImageCount += total
                imageLocalCachedCount += cached.count
                if isVisualDiagramQuestionType(g.questionType) && total == 0 {
                    missingDiagramGroups += 1
                    expectedImageCount += 1
                } else if total > 0 && cached.count < total {
                    uncachedImageGroups += 1
                }
            }
        }
        col.addCount(
            missingDiagramGroups, "missing_diagram_image", "error",
            "\(missingDiagramGroups) map/diagram question group(s) missing chart images."
        )
        if checkLocalMediaCache {
            col.addCount(
                uncachedImageGroups, "uncached_group_image", "warning",
                "\(uncachedImageGroups) question group(s) have uncached remote images."
            )
        }
        col.addMediaFailures(failedMediaDownloads, context: "capture")

        let hasMaterials = blockCount > 0 || groupCount > 0
        let hasMedia = audioRichnessCount > 0 || imageRichnessCount > 0
        let richnessTier = (hasMaterials && hasMedia) ? 3 : ((hasMaterials || hasMedia) ? 2 : (items.isEmpty ? 0 : 1))
        let richnessScore = items.count + blockCount * 4 + groupCount * 8 + audioRichnessCount * 20 + imageRichnessCount * 20
        return col.finish(metrics: CaptureQualityMetrics(
            kind: draft.skill.rawValue, isFullTest: isFullTest, expectedQuestions: expectedQuestions,
            questionCount: items.count, partCount: distinctParts.count, distinctParts: distinctParts,
            missingQuestionNumbers: missingQNums, duplicateQuestionNumbers: duplicateQNums,
            missingCorrectAnswerCount: missingCorrect, missingQuestionTextCount: missingQText,
            missingTranscriptExcerptCount: missingExcerpt, missingOfficialExplanationCount: missingExplanation,
            materialCount: materials.count, contentBlockCount: blockCount, questionGroupCount: groupCount,
            expectedAudioParts: expectedAudioParts, audioUrlCount: audioUrlCount, audioLocalCachedCount: audioLocalCachedCount,
            failedMediaDownloads: failedMediaDownloads, expectedImageCount: expectedImageCount,
            imageLocalCachedCount: imageLocalCachedCount,
            richnessTier: richnessTier, richnessScore: richnessScore, richnessBefore: richnessBefore, richnessAfter: richnessScore
        ))
    }

    public static func auditWriting(
        _ draft: CapturedWritingDraft, richnessBefore: Int? = nil, failedMediaDownloads: Int = 0,
        attachmentStore: AttachmentStore? = nil, checkLocalMediaCache: Bool = true
    ) -> CaptureQualityAuditResult {
        var col = AuditCollector()
        let hasPrompt = !isBlank(draft.promptText)
        let hasEssay = !isBlank(draft.essayText)
        let wordCount = max(0, draft.wordCount)

        if !hasPrompt { col.add("missing_writing_prompt", "error", "Writing capture missing prompt_text.") }
        if !hasEssay {
            col.add("missing_writing_essay", "error", "Writing capture missing essay_text.")
        } else if wordCount == 0 {
            col.add("zero_word_count", "warning", "Writing capture has non-empty essay_text but word_count == 0.")
        }

        let remoteUrls = deduplicatedNonEmpty([draft.imageUrl] + draft.extraImageUrls)
        let localPaths = deduplicatedNonEmpty([draft.imagePath] + draft.extraImagePaths)
        let cachedLocals = localPaths.filter { isLocalCachedPath($0, attachmentStore: attachmentStore) }
        let imageCount = max(remoteUrls.count, localPaths.count)
        let expectedImageCount = draft.taskType == .task1 ? max(1, imageCount) : imageCount

        if draft.taskType == .task1 && imageCount == 0 {
            col.add("missing_task1_chart_image", "error", "Academic Writing Task 1 capture missing chart/diagram image.")
        } else if checkLocalMediaCache && imageCount > 0 && cachedLocals.count < imageCount {
            col.add(
                "uncached_writing_image", "warning", "Writing chart image(s) not cached locally.",
                ["expected": "\(imageCount)", "cached": "\(cachedLocals.count)"]
            )
        }
        col.addMediaFailures(failedMediaDownloads, context: "writing capture")

        let richnessTier = (hasPrompt && hasEssay && imageCount > 0) ? 3 : ((hasPrompt && hasEssay) ? 2 : ((hasPrompt || hasEssay) ? 1 : 0))
        let richnessScore = wordCount + imageCount * 50 + (hasPrompt ? 20 : 0)
        let checkReg = !hasPrompt || !hasEssay || (draft.taskType == .task1 && imageCount == 0)
            || ((richnessBefore ?? 0) >= 100 && richnessScore < ((richnessBefore ?? 0) / 2))
        return col.finish(metrics: CaptureQualityMetrics(
            kind: "writing_\(draft.taskType.rawValue)", failedMediaDownloads: failedMediaDownloads,
            expectedImageCount: expectedImageCount, imageLocalCachedCount: cachedLocals.count,
            wordCount: wordCount, hasPromptText: hasPrompt, hasEssayText: hasEssay,
            richnessTier: richnessTier, richnessScore: richnessScore, richnessBefore: richnessBefore, richnessAfter: richnessScore
        ), checkRegression: checkReg)
    }

    public static func auditSpeaking(
        _ draft: CapturedSpeakingDraft, richnessBefore: Int? = nil, failedMediaDownloads: Int = 0,
        attachmentStore: AttachmentStore? = nil, checkLocalMediaCache: Bool = true
    ) -> CaptureQualityAuditResult {
        var col = AuditCollector()
        let questions = draft.questions
        let distinctParts = Set(questions.map(\.part)).filter { (1...3).contains($0) }.sorted()

        var missingQText = 0
        var recordedUserAudio = 0
        var uncachedUserAudio = 0
        var questionAudio = 0
        var uncachedQAudio = 0
        var audioUrlCount = 0
        var audioLocalCachedCount = 0

        func tallyAudio(url: String, local: String, presentCount: inout Int, uncachedCount: inout Int) {
            let hasUrl = !isBlank(url)
            if hasUrl { audioUrlCount += 1 }
            if hasUrl || !isBlank(local) {
                presentCount += 1
                if isLocalCachedPath(local, attachmentStore: attachmentStore) { audioLocalCachedCount += 1 }
                else if checkLocalMediaCache { uncachedCount += 1 }
            }
        }
        for q in questions {
            if isBlank(q.examinerQuestion) { missingQText += 1 }
            tallyAudio(
                url: q.questionAudioUrl, local: q.questionAudioLocalPath,
                presentCount: &questionAudio, uncachedCount: &uncachedQAudio
            )
            tallyAudio(
                url: q.userAudioUrl, local: q.userAudioLocalPath,
                presentCount: &recordedUserAudio, uncachedCount: &uncachedUserAudio
            )
        }

        if questions.isEmpty {
            col.add("empty_speaking_questions", "error", "Speaking capture produced zero questions.")
        } else if recordedUserAudio == 0 {
            col.add("missing_speaking_user_audio", "error", "Speaking capture contains zero recorded user answers.")
        }
        if !questions.isEmpty && missingQText == questions.count {
            col.addCount(
                missingQText, "missing_speaking_question_text", "warning",
                "All \(questions.count) speaking question(s) lack examiner_question text."
            )
        }
        if checkLocalMediaCache {
            col.addCount(
                uncachedUserAudio, "uncached_speaking_user_audio", "warning",
                "\(uncachedUserAudio) recorded speaking answer(s) lack cached local audio files."
            )
            col.addCount(
                uncachedQAudio, "uncached_speaking_question_audio", "warning",
                "\(uncachedQAudio) speaking question prompt(s) lack cached local audio files."
            )
        }
        col.addMediaFailures(failedMediaDownloads, context: "speaking capture")

        let promptCount = questions.count - missingQText
        let richnessTier = (recordedUserAudio > 0 && questionAudio > 0 && promptCount > 0) ? 3
            : ((recordedUserAudio > 0 && promptCount > 0) ? 2 : (questions.isEmpty ? 0 : 1))
        let richnessScore = questions.count * 10 + recordedUserAudio * 40 + questionAudio * 20 + promptCount * 5
        let scope = DataDomainUtil.trimWS(draft.partScope)
        return col.finish(metrics: CaptureQualityMetrics(
            kind: scope.isEmpty ? "speaking" : "speaking_\(scope)",
            isFullTest: distinctParts.count == 3, questionCount: questions.count,
            partCount: distinctParts.count, distinctParts: distinctParts,
            missingQuestionTextCount: missingQText, expectedAudioParts: recordedUserAudio + questionAudio,
            audioUrlCount: audioUrlCount, audioLocalCachedCount: audioLocalCachedCount,
            failedMediaDownloads: failedMediaDownloads, hasPromptText: promptCount > 0,
            richnessTier: richnessTier, richnessScore: richnessScore, richnessBefore: richnessBefore, richnessAfter: richnessScore
        ), checkRegression: questions.isEmpty || recordedUserAudio == 0)
    }

    public static func auditSnapshot(_ draft: RawSnapshotDraft, richnessBefore: Int? = nil) -> CaptureQualityAuditResult {
        var col = AuditCollector()
        col.add(
            "snapshot_fallback", "warning",
            "Capture fell back to raw snapshot (status=\(draft.status.rawValue)).", ["skill_hint": draft.skillHint]
        )
        return col.finish(metrics: CaptureQualityMetrics(
            kind: "snapshot", richnessTier: 0, richnessScore: 0, richnessBefore: richnessBefore, richnessAfter: 0
        ))
    }

    // MARK: - Helpers

    @inline(__always) private static func isBlank(_ value: String) -> Bool { DataDomainUtil.trimWS(value).isEmpty }
    private static func joinInts(_ values: [Int]) -> String { values.map(String.init).joined(separator: ",") }

    private static func isLocalCachedPath(_ value: String, attachmentStore: AttachmentStore?) -> Bool {
        let trimmed = DataDomainUtil.trimWS(value)
        let lower = trimmed.lowercased()
        guard !trimmed.isEmpty, !lower.hasPrefix("http://"), !lower.hasPrefix("https://") else { return false }
        return attachmentStore.map { $0.existingFileURL(forRelativePath: trimmed) != nil } ?? true
    }

    private static func isVisualDiagramQuestionType(_ rawType: String) -> Bool {
        switch DataDomainUtil.trimWS(rawType).lowercased() {
        case "map", "map_labeling", "diagram", "diagram_labeling": return true
        default: return false
        }
    }

    private static func deduplicatedNonEmpty(_ values: [String]) -> [String] {
        var seen = Set<String>()
        return values.map(DataDomainUtil.trimWS).filter { !$0.isEmpty && seen.insert($0).inserted }
    }
}
