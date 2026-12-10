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

    public init(
        kind: String, isFullTest: Bool = false, expectedQuestions: Int? = nil,
        questionCount: Int = 0, partCount: Int = 0, distinctParts: [Int] = [],
        missingQuestionNumbers: [Int] = [], duplicateQuestionNumbers: [Int] = [],
        missingCorrectAnswerCount: Int = 0, missingQuestionTextCount: Int = 0,
        missingOfficialExplanationCount: Int = 0, materialCount: Int = 0,
        contentBlockCount: Int = 0, questionGroupCount: Int = 0, expectedAudioParts: Int = 0,
        audioUrlCount: Int = 0, audioLocalCachedCount: Int = 0, failedMediaDownloads: Int = 0,
        expectedImageCount: Int = 0, imageLocalCachedCount: Int = 0,
        wordCount: Int? = nil, hasPromptText: Bool? = nil, hasEssayText: Bool? = nil,
        richnessTier: Int, richnessScore: Int, richnessBefore: Int? = nil, richnessAfter: Int
    ) {
        self.kind = kind
        self.isFullTest = isFullTest
        self.expectedQuestions = expectedQuestions
        self.questionCount = questionCount
        self.partCount = partCount
        self.distinctParts = distinctParts
        self.missingQuestionNumbers = missingQuestionNumbers
        self.duplicateQuestionNumbers = duplicateQuestionNumbers
        self.missingCorrectAnswerCount = missingCorrectAnswerCount
        self.missingQuestionTextCount = missingQuestionTextCount
        self.missingOfficialExplanationCount = missingOfficialExplanationCount
        self.materialCount = materialCount
        self.contentBlockCount = contentBlockCount
        self.questionGroupCount = questionGroupCount
        self.expectedAudioParts = expectedAudioParts
        self.audioUrlCount = audioUrlCount
        self.audioLocalCachedCount = audioLocalCachedCount
        self.failedMediaDownloads = failedMediaDownloads
        self.expectedImageCount = expectedImageCount
        self.imageLocalCachedCount = imageLocalCachedCount
        self.wordCount = wordCount
        self.hasPromptText = hasPromptText
        self.hasEssayText = hasEssayText
        self.richnessTier = richnessTier
        self.richnessScore = richnessScore
        self.richnessBefore = richnessBefore
        self.richnessAfter = richnessAfter
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let score = try c.def(.richnessScore, 0)
        self.init(
            kind: try c.def(.kind, ""),
            isFullTest: try c.def(.isFullTest, false),
            expectedQuestions: try c.opt(.expectedQuestions),
            questionCount: try c.def(.questionCount, 0),
            partCount: try c.def(.partCount, 0),
            distinctParts: try c.def(.distinctParts, []),
            missingQuestionNumbers: try c.def(.missingQuestionNumbers, []),
            duplicateQuestionNumbers: try c.def(.duplicateQuestionNumbers, []),
            missingCorrectAnswerCount: try c.def(.missingCorrectAnswerCount, 0),
            missingQuestionTextCount: try c.def(.missingQuestionTextCount, 0),
            missingOfficialExplanationCount: try c.def(.missingOfficialExplanationCount, 0),
            materialCount: try c.def(.materialCount, 0),
            contentBlockCount: try c.def(.contentBlockCount, 0),
            questionGroupCount: try c.def(.questionGroupCount, 0),
            expectedAudioParts: try c.def(.expectedAudioParts, 0),
            audioUrlCount: try c.def(.audioUrlCount, 0),
            audioLocalCachedCount: try c.def(.audioLocalCachedCount, 0),
            failedMediaDownloads: try c.def(.failedMediaDownloads, 0),
            expectedImageCount: try c.def(.expectedImageCount, 0),
            imageLocalCachedCount: try c.def(.imageLocalCachedCount, 0),
            wordCount: try c.opt(.wordCount),
            hasPromptText: try c.opt(.hasPromptText),
            hasEssayText: try c.opt(.hasEssayText),
            richnessTier: try c.def(.richnessTier, 0),
            richnessScore: score,
            richnessBefore: try c.opt(.richnessBefore),
            richnessAfter: try c.def(.richnessAfter, score)
        )
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(kind, forKey: .kind)
        if isFullTest { try c.encode(true, forKey: .isFullTest) }
        try c.encodeIfPresent(expectedQuestions, forKey: .expectedQuestions)
        if questionCount > 0 { try c.encode(questionCount, forKey: .questionCount) }
        if partCount > 0 { try c.encode(partCount, forKey: .partCount) }
        if !distinctParts.isEmpty { try c.encode(distinctParts, forKey: .distinctParts) }
        if !missingQuestionNumbers.isEmpty { try c.encode(missingQuestionNumbers, forKey: .missingQuestionNumbers) }
        if !duplicateQuestionNumbers.isEmpty { try c.encode(duplicateQuestionNumbers, forKey: .duplicateQuestionNumbers) }
        if missingCorrectAnswerCount > 0 { try c.encode(missingCorrectAnswerCount, forKey: .missingCorrectAnswerCount) }
        if missingQuestionTextCount > 0 { try c.encode(missingQuestionTextCount, forKey: .missingQuestionTextCount) }
        if missingOfficialExplanationCount > 0 { try c.encode(missingOfficialExplanationCount, forKey: .missingOfficialExplanationCount) }
        if materialCount > 0 { try c.encode(materialCount, forKey: .materialCount) }
        if contentBlockCount > 0 { try c.encode(contentBlockCount, forKey: .contentBlockCount) }
        if questionGroupCount > 0 { try c.encode(questionGroupCount, forKey: .questionGroupCount) }
        if expectedAudioParts > 0 { try c.encode(expectedAudioParts, forKey: .expectedAudioParts) }
        if audioUrlCount > 0 { try c.encode(audioUrlCount, forKey: .audioUrlCount) }
        if audioLocalCachedCount > 0 { try c.encode(audioLocalCachedCount, forKey: .audioLocalCachedCount) }
        if failedMediaDownloads > 0 { try c.encode(failedMediaDownloads, forKey: .failedMediaDownloads) }
        if expectedImageCount > 0 { try c.encode(expectedImageCount, forKey: .expectedImageCount) }
        if imageLocalCachedCount > 0 { try c.encode(imageLocalCachedCount, forKey: .imageLocalCachedCount) }
        try c.encodeIfPresent(wordCount, forKey: .wordCount)
        try c.encodeIfPresent(hasPromptText, forKey: .hasPromptText)
        try c.encodeIfPresent(hasEssayText, forKey: .hasEssayText)
        try c.encode(richnessTier, forKey: .richnessTier)
        try c.encode(richnessScore, forKey: .richnessScore)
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

public enum CaptureQualityAuditor {
    private struct AuditCollector {
        let richnessBefore: Int?
        let failedMediaDownloads: Int
        let attachmentStore: AttachmentStore?
        let checkLocalMediaCache: Bool
        var anomalies: [CaptureQualityAnomaly] = []
        var emptyMediaPaths: [String] = []
        var seenEmptyMediaPaths = Set<String>()

        func isCached(_ path: String) -> Bool { DataDomainUtil.isLocalCachedPath(path, in: attachmentStore) }

        mutating func inspectLocalFile(_ path: String) {
            guard checkLocalMediaCache, let store = attachmentStore,
                  let trimmed = DataDomainUtil.nonEmpty(path), !DataDomainUtil.isRemoteURL(trimmed),
                  store.fileSizeBytes(forRelativePath: trimmed) == 0,
                  seenEmptyMediaPaths.insert(trimmed).inserted
            else { return }
            emptyMediaPaths.append(trimmed)
        }

        mutating func addEmptyMediaAnomaliesIfNeeded() {
            guard !emptyMediaPaths.isEmpty else { return }
            add(
                "empty_media_file", "error",
                "\(emptyMediaPaths.count) cached media file(s) exist on disk with 0 bytes.",
                ["count": "\(emptyMediaPaths.count)", "paths": emptyMediaPaths.prefix(6).joined(separator: ",")]
            )
        }

        mutating func add(_ code: String, _ severity: String, _ message: String, _ details: [String: String]? = nil) {
            anomalies.append(CaptureQualityAnomaly(code: code, severity: severity, message: message, details: details))
        }

        mutating func addCount(_ n: Int, _ code: String, _ sev: String, _ msg: @autoclosure () -> String) {
            if n > 0 { add(code, sev, msg(), ["count": "\(n)"]) }
        }

        mutating func addParts(_ parts: [Int], _ code: String, _ sev: String, _ msg: @autoclosure () -> String) {
            if !parts.isEmpty { add(code, sev, msg(), ["parts": joinInts(parts)]) }
        }

        mutating func addMediaFailures(context: String) {
            if failedMediaDownloads > 0 {
                add(
                    "media_download_failed", "error",
                    "\(failedMediaDownloads) media download(s) failed during \(context).",
                    ["failed_count": "\(failedMediaDownloads)"]
                )
            }
        }

        mutating func finish(metrics: CaptureQualityMetrics, checkRegression: Bool = true) -> CaptureQualityAuditResult {
            addEmptyMediaAnomaliesIfNeeded()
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
        var col = AuditCollector(
            richnessBefore: richnessBefore, failedMediaDownloads: failedMediaDownloads,
            attachmentStore: attachmentStore, checkLocalMediaCache: checkLocalMediaCache
        )
        switch draft {
        case .objectiveTest(let o): return auditObjective(o, col: &col)
        case .writing(let w): return auditWriting(w, col: &col)
        case .speaking(let s): return auditSpeaking(s, col: &col)
        case .snapshot(let snap): return auditSnapshot(snap, richnessBefore: richnessBefore)
        }
    }

    private static func auditObjective(_ draft: CapturedObjectiveTestDraft, col: inout AuditCollector) -> CaptureQualityAuditResult {
        let items = draft.items, materials = draft.materials
        let distinctParts = Set(items.map(\.part)).filter { $0 > 0 }.sorted()

        var seenCounts = [Int: Int](minimumCapacity: items.count)
        for item in items { seenCounts[item.qNum, default: 0] += 1 }
        let duplicateQNums = seenCounts.filter { $0.value > 1 }.map(\.key).sorted()
        let uniqueQNums = Set(seenCounts.keys).filter { $0 > 0 }
        let (minQ, maxQ) = (uniqueQNums.min(), uniqueQNums.max())

        let isFullTest = draft.totalQuestions >= BandCalculator.fullTestMinimumQuestions
            || distinctParts.count >= (draft.skill == .listening ? 4 : 3)
            || (minQ == 1 && (maxQ ?? 0) >= BandCalculator.fullTestMinimumQuestions)
        let expectedRange: ClosedRange<Int>? = isFullTest ? 1...40 : minQ.flatMap { lo in maxQ.flatMap { $0 >= lo ? lo...$0 : nil } }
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

        var (missingCorrect, missingQText, missingUncoveredQText, missingExplanation, emptyUserAnswers) = (0, 0, 0, 0, 0)
        for item in items {
            if isBlank(item.correctAnswer) { missingCorrect += 1 }
            if isBlank(item.userAnswer) { emptyUserAnswers += 1 }
            if isBlank(item.questionText) {
                missingQText += 1
                if !sharedStemCoveredQNums.contains(item.qNum) { missingUncoveredQText += 1 }
            }
            if isBlank(item.officialExplanation) { missingExplanation += 1 }
        }
        col.addCount(missingCorrect, "missing_correct_answer", "error", "\(missingCorrect) question item(s) missing correct_answer.")
        if !items.isEmpty && emptyUserAnswers == items.count {
            col.addCount(
                emptyUserAnswers, "all_empty_user_answers", "warning",
                "All \(items.count) objective question item(s) have empty user_answer."
            )
        }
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
                return !hasBlocks && (draft.skill == .reading || !(itemsByPart[part] ?? []).contains { !isBlank($0.officialExplanation) })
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

        var (audioUrlCount, audioLocalCachedCount, expectedAudioParts) = (0, 0, 0)
        if draft.skill == .listening {
            let listeningParts = Set(distinctParts).union(materials.map(\.part).filter { $0 > 0 }).sorted()
            expectedAudioParts = listeningParts.count
            var (missingAudio, uncachedAudio, missingTimestampParts) = ([Int](), [Int](), [Int]())
            for part in listeningParts {
                let mats = materialsByPart[part] ?? []
                for m in mats { col.inspectLocalFile(m.audioLocalPath) }
                let hasUrl = mats.contains { !isBlank($0.audioUrl) }
                let cachedLocal = mats.contains { col.isCached($0.audioLocalPath) }
                let anyLocal = mats.contains { !isBlank($0.audioLocalPath) }
                if hasUrl { audioUrlCount += 1 }
                if cachedLocal { audioLocalCachedCount += 1 }
                if !hasUrl && !anyLocal { missingAudio.append(part) }
                else if col.checkLocalMediaCache && !cachedLocal { uncachedAudio.append(part) }

                let partBlocks = mats.flatMap(\.contentBlocks)
                if partBlocks.count >= 3 {
                    let hasAnyTimestamp = partBlocks.contains { $0.startSec != nil || $0.endSec != nil }
                    if !hasAnyTimestamp { missingTimestampParts.append(part) }
                }
            }
            col.addParts(missingAudio, "missing_listening_audio", "error", "Listening part(s) missing audio URL and local file.")
            if col.checkLocalMediaCache {
                col.addParts(
                    uncachedAudio, "uncached_listening_audio", "warning",
                    "Listening part(s) have remote audio URL without cached local audio file."
                )
            }
            col.addParts(
                missingTimestampParts, "missing_listening_timestamps", "warning",
                "Listening part(s) have transcript content blocks without audio timestamps."
            )
        } else {
            for m in materials {
                col.inspectLocalFile(m.audioLocalPath)
                let hasUrl = !isBlank(m.audioUrl)
                if hasUrl { audioUrlCount += 1 }
                if col.isCached(m.audioLocalPath) { audioLocalCachedCount += 1 }
            }
        }

        var (expectedImageCount, imageLocalCachedCount, missingDiagramGroups, uncachedImageGroups) = (0, 0, 0, 0)
        for m in materials {
            for g in m.questionGroups {
                let urls = (g.imageUrls ?? []).compactMap(DataDomainUtil.nonEmpty)
                let locals = (g.imageLocalPaths ?? []).compactMap(DataDomainUtil.nonEmpty)
                for local in locals { col.inspectLocalFile(local) }
                let cachedCount = locals.filter(col.isCached).count
                let total = max(urls.count, locals.count)
                expectedImageCount += total
                imageLocalCachedCount += cachedCount
                if DataDomainUtil.isVisualDiagramType(g.questionType) && total == 0 {
                    missingDiagramGroups += 1
                    expectedImageCount += 1
                } else if total > 0 && cachedCount < total {
                    uncachedImageGroups += 1
                }
            }
        }
        col.addCount(
            missingDiagramGroups, "missing_diagram_image", "error",
            "\(missingDiagramGroups) map/diagram question group(s) missing chart images."
        )
        if col.checkLocalMediaCache {
            col.addCount(
                uncachedImageGroups, "uncached_group_image", "warning",
                "\(uncachedImageGroups) question group(s) have uncached remote images."
            )
        }
        col.addMediaFailures(context: "capture")

        let richness = CaptureRichnessScore.evaluate(.objectiveTest(draft), attachmentStore: col.attachmentStore)
        return col.finish(metrics: CaptureQualityMetrics(
            kind: draft.skill.rawValue, isFullTest: isFullTest, expectedQuestions: expectedRange?.count,
            questionCount: items.count, partCount: distinctParts.count, distinctParts: distinctParts,
            missingQuestionNumbers: missingQNums, duplicateQuestionNumbers: duplicateQNums,
            missingCorrectAnswerCount: missingCorrect, missingQuestionTextCount: missingQText,
            missingOfficialExplanationCount: missingExplanation,
            materialCount: materials.count, contentBlockCount: blockCount, questionGroupCount: groupCount,
            expectedAudioParts: expectedAudioParts, audioUrlCount: audioUrlCount, audioLocalCachedCount: audioLocalCachedCount,
            failedMediaDownloads: col.failedMediaDownloads, expectedImageCount: expectedImageCount,
            imageLocalCachedCount: imageLocalCachedCount,
            richnessTier: richness.tier, richnessScore: richness.detailScore,
            richnessBefore: col.richnessBefore, richnessAfter: richness.detailScore
        ))
    }

    private static func auditWriting(_ draft: CapturedWritingDraft, col: inout AuditCollector) -> CaptureQualityAuditResult {
        let hasPrompt = !isBlank(draft.promptText), hasEssay = !isBlank(draft.essayText), wordCount = max(0, draft.wordCount)

        if !hasPrompt { col.add("missing_writing_prompt", "error", "Writing capture missing prompt_text.") }
        if !hasEssay {
            col.add("missing_writing_essay", "error", "Writing capture missing essay_text.")
        } else if wordCount == 0 {
            col.add("zero_word_count", "warning", "Writing capture has non-empty essay_text but word_count == 0.")
        }

        let remoteUrls = LenientJSON.dedupTrimmedStrings([draft.imageUrl] + draft.extraImageUrls)
        let localPaths = LenientJSON.dedupTrimmedStrings([draft.imagePath] + draft.extraImagePaths)
        for local in localPaths { col.inspectLocalFile(local) }
        let cachedCount = localPaths.filter(col.isCached).count
        let imageCount = max(remoteUrls.count, localPaths.count)
        let expectedImageCount = draft.taskType == .task1 ? max(1, imageCount) : imageCount

        if draft.taskType == .task1 && imageCount == 0 {
            col.add("missing_task1_chart_image", "error", "Academic Writing Task 1 capture missing chart/diagram image.")
        } else if col.checkLocalMediaCache && imageCount > 0 && cachedCount < imageCount {
            col.add(
                "uncached_writing_image", "warning", "Writing chart image(s) not cached locally.",
                ["expected": "\(imageCount)", "cached": "\(cachedCount)"]
            )
        }
        col.addMediaFailures(context: "writing capture")

        let richness = CaptureRichnessScore.evaluate(.writing(draft), attachmentStore: col.attachmentStore)
        let richnessScore = richness.detailScore
        let before = col.richnessBefore ?? 0
        let checkReg = !hasPrompt || !hasEssay || wordCount == 0 || (draft.taskType == .task1 && imageCount == 0)
            || (before >= 60 && richnessScore < Int(Double(before) * 0.75))
        return col.finish(metrics: CaptureQualityMetrics(
            kind: "writing_\(draft.taskType.rawValue)", failedMediaDownloads: col.failedMediaDownloads,
            expectedImageCount: expectedImageCount, imageLocalCachedCount: cachedCount,
            wordCount: wordCount, hasPromptText: hasPrompt, hasEssayText: hasEssay,
            richnessTier: richness.tier, richnessScore: richnessScore,
            richnessBefore: col.richnessBefore, richnessAfter: richnessScore
        ), checkRegression: checkReg)
    }

    private static func auditSpeaking(_ draft: CapturedSpeakingDraft, col: inout AuditCollector) -> CaptureQualityAuditResult {
        let questions = draft.questions
        let distinctParts = Set(questions.map(\.part)).filter { (1...3).contains($0) }.sorted()

        var (missingQText, recordedUserAudio, uncachedUserAudio, questionAudio) = (0, 0, 0, 0)
        var (uncachedQAudio, audioUrlCount, audioLocalCachedCount) = (0, 0, 0)
        func tallyAudio(_ url: String, _ local: String, present: inout Int, uncached: inout Int) {
            col.inspectLocalFile(local)
            let hasUrl = !isBlank(url)
            if hasUrl { audioUrlCount += 1 }
            if hasUrl || !isBlank(local) {
                present += 1
                if col.isCached(local) { audioLocalCachedCount += 1 }
                else if col.checkLocalMediaCache { uncached += 1 }
            }
        }
        for q in questions {
            if isBlank(q.examinerQuestion) { missingQText += 1 }
            tallyAudio(q.questionAudioUrl, q.questionAudioLocalPath, present: &questionAudio, uncached: &uncachedQAudio)
            tallyAudio(q.userAudioUrl, q.userAudioLocalPath, present: &recordedUserAudio, uncached: &uncachedUserAudio)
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
        if col.checkLocalMediaCache {
            col.addCount(
                uncachedUserAudio, "uncached_speaking_user_audio", "warning",
                "\(uncachedUserAudio) recorded speaking answer(s) lack cached local audio files."
            )
            col.addCount(
                uncachedQAudio, "uncached_speaking_question_audio", "warning",
                "\(uncachedQAudio) speaking question prompt(s) lack cached local audio files."
            )
        }
        col.addMediaFailures(context: "speaking capture")

        let promptCount = questions.count - missingQText
        let richness = CaptureRichnessScore.evaluate(.speaking(draft), attachmentStore: col.attachmentStore)
        let richnessScore = richness.detailScore
        let before = col.richnessBefore ?? 0
        let checkReg = questions.isEmpty || recordedUserAudio == 0
            || (before > 0 && richnessScore < Int(Double(before) * 0.85))
        let scope = draft.partScope.trimmed
        return col.finish(metrics: CaptureQualityMetrics(
            kind: scope.isEmpty ? "speaking" : "speaking_\(scope)",
            isFullTest: distinctParts.count == 3, questionCount: questions.count,
            partCount: distinctParts.count, distinctParts: distinctParts,
            missingQuestionTextCount: missingQText, expectedAudioParts: recordedUserAudio + questionAudio,
            audioUrlCount: audioUrlCount, audioLocalCachedCount: audioLocalCachedCount,
            failedMediaDownloads: col.failedMediaDownloads, hasPromptText: promptCount > 0,
            richnessTier: richness.tier, richnessScore: richnessScore,
            richnessBefore: col.richnessBefore, richnessAfter: richnessScore
        ), checkRegression: checkReg)
    }

    public static func auditSnapshot(
        _ draft: RawSnapshotDraft, richnessBefore: Int? = nil, persistedStatus: RawCaptureStatus? = nil
    ) -> CaptureQualityAuditResult {
        var col = AuditCollector(
            richnessBefore: richnessBefore, failedMediaDownloads: 0, attachmentStore: nil, checkLocalMediaCache: false
        )
        let message: String
        var details: [String: String] = ["skill_hint": draft.skillHint]
        if let persistedStatus {
            message = "Capture fell back to raw snapshot (status=\(persistedStatus.rawValue))."
            details["status"] = persistedStatus.rawValue
        } else {
            message = "Capture fell back to raw snapshot (skill=\(draft.skillHint))."
            details["draft_status"] = draft.status.rawValue
        }
        col.add("snapshot_fallback", "warning", message, details)
        let richness = CaptureRichnessScore.evaluate(.snapshot(draft), attachmentStore: nil)
        return col.finish(metrics: CaptureQualityMetrics(
            kind: "snapshot", richnessTier: richness.tier, richnessScore: richness.detailScore,
            richnessBefore: richnessBefore, richnessAfter: richness.detailScore
        ))
    }

    @inline(__always) private static func isBlank(_ value: String) -> Bool { DataDomainUtil.isBlank(value) }
    private static func joinInts(_ values: [Int]) -> String { values.map(String.init).joined(separator: ",") }
}
