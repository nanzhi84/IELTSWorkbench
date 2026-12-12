import AVFoundation
import IELTSData
import NaturalLanguage

enum SpeakingDisplayFormatting {
    private static let criterionTitles: [String: String] = [
        "FC": "流利度与连贯性", "LR": "词汇资源", "GRA": "语法多样性与准确性",
        "P": "发音", "PRON": "发音", "PRONUNCIATION": "发音",
    ]

    static func partScopeLabel(_ raw: String, coveredParts: Set<Int> = []) -> String {
        if let label = CanonicalTestIdentity.speakingPartLabel(for: raw, coveredParts: coveredParts) {
            return label
        }
        return raw.dsTrimmed
    }

    static func criterionDisplayTitle(for criterion: ReviewCriterionFeedback) -> String {
        guard let trimmed = criterion.code.dsNonEmpty else { return "评分项" }
        return criterionTitles[trimmed.uppercased()] ?? trimmed
    }

    static func categoryDisplayName(for category: SpeakingErrorCategory) -> String {
        switch category {
        case .grammar: "语法"
        case .lexical: "用词"
        case .pronunciation: "发音"
        case .fluency: "流利度"
        }
    }
}

struct SpeakingAudioAsset: Equatable, Sendable {
    let url: URL
    let duration: Double?
}

struct SpeakingTurnNavItem: Identifiable, Hashable, Sendable {
    let id: Int64
    let part: Int
    let displayLabel: String
    let questionPreview: String
    let tooltipText: String
    let isUnrecorded: Bool
    let isRecordedButUngraded: Bool
}

struct SpeakingTurnNavGroup: Identifiable, Equatable, Sendable {
    var id: Int { part }
    let part: Int
    let items: [SpeakingTurnNavItem]
}

private struct SpeakingSentenceDiffContentKey: Hashable, Sendable {
    let turnId: Int64
    let unitIndex: Int
    let text: String
    let annotations: [SpeakingInlineAnnotation]
}

struct SpeakingSentenceUnit: Identifiable, Equatable, Sendable {
    var id: Int { index }
    let index: Int
    let text: String
    let detailedAnnotations: [SpeakingInlineAnnotation]
    let display: PreparedSentenceDisplay
    var isExpandable: Bool { display.isExpandable }

    static func == (lhs: SpeakingSentenceUnit, rhs: SpeakingSentenceUnit) -> Bool {
        lhs.index == rhs.index && lhs.text == rhs.text
            && lhs.detailedAnnotations == rhs.detailedAnnotations && lhs.display == rhs.display
    }
}

struct PreparedSpeakingSessionTurns: Sendable {
    let turns: [PreparedSpeakingTurn]
    let navItems: [SpeakingTurnNavItem]
    let navGroups: [SpeakingTurnNavGroup]
    let recordedTurnCount: Int
    let totalTurnCount: Int

    static let empty = PreparedSpeakingSessionTurns(
        turns: [], navItems: [], navGroups: [], recordedTurnCount: 0, totalTurnCount: 0
    )
}

struct PreparedSpeakingTurn: Identifiable, Equatable, Sendable {
    var id: Int64 { turn.id }
    let turn: SpeakingTurn
    let trimmedQuestion: String
    let trimmedTranscript: String
    let trimmedModelAnswer: String
    let modelAnswerWordCount: Int
    let analysis: SpeakingTurnAnalysisPayload?
    let sentenceUnits: [SpeakingSentenceUnit]
    let firstExpandableSentenceIndex: Int?
    let effectiveSummaryText: String
    let mergedPointBullets: [String]
    let upgradePhrases: [SpeakingUpgradePhrase]
    let modelAnswerClippableTargets: [ReviewClippableTarget]
    let cueCardLines: [String]
    let audioAssets: [SpeakingAudioTrackKind: SpeakingAudioAsset]
    let isUnrecorded: Bool
    let isRecordedButUngraded: Bool

    func audioAsset(for kind: SpeakingAudioTrackKind) -> SpeakingAudioAsset? { audioAssets[kind] }

    private struct TurnDedupKey: Hashable {
        let part: Int
        let mergeKey: String
    }

    private static func turnRichnessRank(_ turn: SpeakingTurn) -> (Int, Int, Int, Int64) {
        let analysisTrim = turn.analysisJSON.dsTrimmed
        let hasAnalysis = (!analysisTrim.isEmpty && analysisTrim != "{}") ? 1 : 0
        let hasTranscript = turn.userTranscript.dsTrimmed.isEmpty ? 0 : 1
        let hasLocalAudio = turn.userAudioLocalPath.dsTrimmed.isEmpty ? 0 : 1
        let hasAnyAudio = turn.hasUserAudio ? 1 : 0
        let primary = hasAnalysis * 1000 + hasTranscript * 200 + hasLocalAudio * 50 + hasAnyAudio * 20
        let textLen = turn.examinerQuestion.dsTrimmed.count + turn.modelAnswerText.dsTrimmed.count
        return (primary, textLen, turn.userTranscript.count + analysisTrim.count, turn.id)
    }

    private static func deduplicateTurns(_ rawTurns: [SpeakingTurn]) -> [SpeakingTurn] {
        guard rawTurns.count > 1 else { return rawTurns }
        var winnerByKey: [TurnDedupKey: SpeakingTurn] = [:]
        var keyOrder: [TurnDedupKey] = []
        winnerByKey.reserveCapacity(rawTurns.count)
        keyOrder.reserveCapacity(rawTurns.count)
        for turn in rawTurns {
            let key = TurnDedupKey(part: turn.part, mergeKey: turn.normalizedMergeKey)
            if let existing = winnerByKey[key] {
                if turnRichnessRank(turn) > turnRichnessRank(existing) {
                    winnerByKey[key] = turn
                }
            } else {
                winnerByKey[key] = turn
                keyOrder.append(key)
            }
        }
        return keyOrder.compactMap { winnerByKey[$0] }
    }

    static func buildSessionTurns(
        from rawTurns: [SpeakingTurn], attachmentStore: AttachmentStore
    ) async -> PreparedSpeakingSessionTurns {
        guard !rawTurns.isEmpty else { return .empty }
        let sortedTurns = deduplicateTurns(rawTurns).sorted { ($0.part, $0.turnOrder, $0.id) < ($1.part, $1.turnOrder, $1.id) }
        let orderedTurns = await withTaskGroup(of: (Int, PreparedSpeakingTurn).self) { group in
            for (idx, turn) in sortedTurns.enumerated() {
                group.addTask { (idx, await PreparedSpeakingTurn.build(from: turn, attachmentStore: attachmentStore)) }
            }
            var collected: [(Int, PreparedSpeakingTurn)] = []
            for await entry in group { collected.append(entry) }
            return collected.sorted { $0.0 < $1.0 }.map(\.1)
        }

        var qNum = 0
        var p2Count = 0
        var partOrder: [Int] = []
        var itemsByPart: [Int: [SpeakingTurnNavItem]] = [:]
        let navItems: [SpeakingTurnNavItem] = orderedTurns.map { prepared in
            let label: String
            if prepared.turn.part == 2 {
                p2Count += 1
                label = p2Count == 1 ? "P2" : "P2-\(p2Count)"
            } else {
                qNum += 1
                label = "Q\(qNum)"
            }
            let rawPreview = prepared.turn.part == 2 ? (prepared.cueCardLines.first ?? prepared.trimmedQuestion) : prepared.trimmedQuestion
            let preview = rawPreview.collapsedReviewWhitespace.dsTrimmed.truncatedReviewText(maxChars: 60)
            let suffix = prepared.isUnrecorded ? " · 未录制" : (prepared.isRecordedButUngraded ? " · 待复盘" : "")
            let item = SpeakingTurnNavItem(
                id: prepared.id, part: prepared.turn.part, displayLabel: label,
                questionPreview: preview,
                tooltipText: "Part \(prepared.turn.part) · \(label)\(preview.isEmpty ? "" : "  \(preview)")\(suffix)",
                isUnrecorded: prepared.isUnrecorded, isRecordedButUngraded: prepared.isRecordedButUngraded
            )
            if itemsByPart[item.part] == nil { partOrder.append(item.part) }
            itemsByPart[item.part, default: []].append(item)
            return item
        }
        return PreparedSpeakingSessionTurns(
            turns: orderedTurns, navItems: navItems,
            navGroups: partOrder.map { SpeakingTurnNavGroup(part: $0, items: itemsByPart[$0] ?? []) },
            recordedTurnCount: orderedTurns.filter { !$0.isUnrecorded }.count, totalTurnCount: orderedTurns.count
        )
    }

    static func build(from turn: SpeakingTurn, attachmentStore: AttachmentStore) async -> PreparedSpeakingTurn {
        let trimmedQuestion = turn.examinerQuestion.dsTrimmed
        let trimmedTranscript = turn.userTranscript.dsTrimmed
        let trimmedModelAnswer = turn.modelAnswerText.dsTrimmed

        let analysis = turn.decodedAnalysis
        let (sentenceUnits, unlocated) = buildSentenceUnits(
            turnId: turn.id, transcript: trimmedTranscript, annotations: analysis?.inlineAnnotations ?? []
        )

        let upgrades: [SpeakingUpgradePhrase] = (analysis?.upgrades ?? []).enumerated().compactMap { idx, item in
            let upg = item.upgraded.dsTrimmed
            guard !upg.isEmpty else { return nil }
            let orig = item.original.dsTrimmed
            let meaningHint = item.meaningHint.trimmingCharacters(in: .whitespacesAndNewlines)
            let context = item.context.dsTrimmed
            return SpeakingUpgradePhrase(
                id: "struct-upg-\(idx)-\(upg.lowercased().prefix(18))", original: orig, upgraded: upg,
                originalContextSentence: SpeakingUpgradePhrase.resolveOriginalContextSentence(original: orig, in: trimmedTranscript),
                upgradedContextSentence: context.isEmpty ? upg : context,
                noteHint: !meaningHint.isEmpty ? meaningHint : (orig.isEmpty ? "" : "原表达：\(orig)")
            )
        }

        let effectiveSummaryText = analysis?.summary.dsTrimmed ?? ""

        async let qAsset = resolveAudioAsset(turn.questionAudioLocalPath, stored: turn.questionAudioDurationSec, store: attachmentStore)
        async let uAsset = resolveAudioAsset(turn.userAudioLocalPath, stored: turn.userAudioDurationSec, store: attachmentStore)
        async let mAsset = resolveAudioAsset(
            turn.modelAnswerAudioLocalPath, stored: turn.modelAnswerAudioDurationSec, store: attachmentStore
        )
        let resolvedAssets: [(SpeakingAudioTrackKind, SpeakingAudioAsset?)] = [
            (.question, await qAsset), (.userAnswer, await uAsset), (.modelAnswer, await mAsset),
        ]
        let audioAssets = Dictionary(uniqueKeysWithValues: resolvedAssets.compactMap { k, v in v.map { (k, $0) } })

        let hasUserRecording = audioAssets[.userAnswer] != nil || turn.hasUserAudio
        let hasUserSignals = analysis.map {
            $0.estimatedBand != nil || !$0.summary.dsTrimmed.isEmpty || !$0.inlineAnnotations.isEmpty
                || !$0.pronunciationNotes.isEmpty || !$0.fluencyNotes.isEmpty
        } ?? false
        let isUnrecorded = !(hasUserRecording || !trimmedTranscript.isEmpty || hasUserSignals)
        let cueCardLines = turn.part == 2 ? turn.examinerQuestion.speakingCueCardLines : []

        return PreparedSpeakingTurn(
            turn: turn, trimmedQuestion: trimmedQuestion, trimmedTranscript: trimmedTranscript,
            trimmedModelAnswer: trimmedModelAnswer, modelAnswerWordCount: countWords(in: trimmedModelAnswer),
            analysis: analysis, sentenceUnits: sentenceUnits,
            firstExpandableSentenceIndex: sentenceUnits.first(where: \.isExpandable)?.index,
            effectiveSummaryText: effectiveSummaryText,
            mergedPointBullets: buildMergedPointBullets(
                fluencyNotes: analysis?.fluencyNotes ?? [], pronunciationNotes: analysis?.pronunciationNotes ?? [],
                unlocatedAnnotations: unlocated, sentenceUnits: sentenceUnits
            ),
            upgradePhrases: upgrades,
            modelAnswerClippableTargets: buildModelAnswerClippableTargets(modelAnswerText: trimmedModelAnswer, analysis: analysis),
            cueCardLines: cueCardLines, audioAssets: audioAssets, isUnrecorded: isUnrecorded,
            isRecordedButUngraded: hasUserRecording && trimmedTranscript.isEmpty && !hasUserSignals
        )
    }

    private static func buildSentenceUnits(
        turnId: Int64, transcript: String, annotations: [SpeakingInlineAnnotation]
    ) -> ([SpeakingSentenceUnit], [SpeakingInlineAnnotation]) {
        guard !transcript.isEmpty, !annotations.isEmpty else { return ([], annotations.filter(hasAnnotationDetail)) }
        var matched: [(range: Range<String.Index>, annotation: SpeakingInlineAnnotation)] = []
        var claimed: [Range<String.Index>] = []
        var unlocated: [SpeakingInlineAnnotation] = []
        for ann in annotations {
            if let needle = ann.originalSlice.dsNonEmpty,
               let found = ReviewInlineDiffBuilder.findNonOverlapping(needle: needle, in: transcript, existing: claimed) {
                claimed.append(found)
                matched.append((found, ann))
            } else if hasAnnotationDetail(ann) {
                unlocated.append(ann)
            }
        }
        let rawSpans = matched.isEmpty ? [] : tokenizeSentenceSpans(in: transcript)
        guard !rawSpans.isEmpty else { return ([], unlocated) }

        func spanIdx(for target: String.Index) -> Int {
            rawSpans.firstIndex(where: { target < $0.upperBound }) ?? max(0, rawSpans.count - 1)
        }
        let located = matched.map { item -> (start: Int, end: Int, range: Range<String.Index>, annotation: SpeakingInlineAnnotation) in
            let start = spanIdx(for: item.range.lowerBound)
            let last = item.range.upperBound > item.range.lowerBound
                ? transcript.index(before: item.range.upperBound) : item.range.lowerBound
            return (start, max(start, spanIdx(for: last)), item.range, item.annotation)
        }

        var groupEnd = Array(0..<rawSpans.count)
        for item in located where item.end > item.start {
            for idx in item.start...item.end { groupEnd[idx] = max(groupEnd[idx], item.end) }
        }
        var units: [SpeakingSentenceUnit] = []
        var cursor = 0
        while cursor < rawSpans.count {
            var end = groupEnd[cursor]
            var probe = cursor + 1
            while probe <= end && probe < rawSpans.count {
                end = max(end, groupEnd[probe])
                probe += 1
            }
            let start = cursor
            cursor = end + 1
            guard let unitText = String(transcript[rawSpans[start].lowerBound..<rawSpans[end].upperBound]).dsNonEmpty else { continue }
            let unitIndex = units.count
            let unitAnns = located.filter { $0.start >= start && $0.start <= end }
                .sorted { $0.range.lowerBound < $1.range.lowerBound }.map(\.annotation)
            let diff = ReviewInlineDiffBuilder.nsInlineDiff(original: unitText, annotations: unitAnns)
            let detailed = unitAnns.filter(hasAnnotationDetail)
            let hasDiff = diff.hasAppliedFixes && diff.correctedSentence != unitText
            let menuItems: [ReviewExtraMenuItem]? = diff.hasAppliedFixes ? (
                [ReviewExtraMenuItem(title: "原句", text: unitText, contextSentence: unitText)]
                + (hasDiff
                    ? [ReviewExtraMenuItem(title: "修正句", text: diff.correctedSentence, contextSentence: diff.correctedSentence)]
                    : [])
            ) : nil
            let contentKey = SpeakingSentenceDiffContentKey(turnId: turnId, unitIndex: unitIndex, text: unitText, annotations: unitAnns)
            let display = PreparedSentenceDisplay(
                rowId: AnyHashable("speaking-unit-\(turnId)-\(unitIndex)"), isExpandable: !detailed.isEmpty,
                diffResult: diff, contentKey: AnyHashable(contentKey),
                contextCandidates: hasDiff ? [diff.correctedSentence, unitText] : [unitText],
                menuExtras: menuItems.map { ReviewSelectableContextMenuExtras(clipItems: $0, copyItems: $0) }
            )
            units.append(SpeakingSentenceUnit(index: unitIndex, text: unitText, detailedAnnotations: detailed, display: display))
        }
        return (units, unlocated)
    }

    private static func tokenizeSentenceSpans(in text: String) -> [Range<String.Index>] {
        func trim(_ range: Range<String.Index>) -> Range<String.Index>? {
            var lo = range.lowerBound
            var hi = range.upperBound
            while lo < hi && text[lo].isWhitespace { lo = text.index(after: lo) }
            while hi > lo && text[text.index(before: hi)].isWhitespace { hi = text.index(before: hi) }
            return lo < hi ? lo..<hi : nil
        }
        let tokenizer = NLTokenizer(unit: .sentence)
        tokenizer.string = text
        let spans = tokenizer.tokens(for: text.startIndex..<text.endIndex).compactMap(trim)
        return spans.isEmpty ? trim(text.startIndex..<text.endIndex).map { [$0] } ?? [] : spans
    }

    private static func hasAnnotationDetail(_ ann: SpeakingInlineAnnotation) -> Bool {
        !ann.replacement.dsTrimmed.isEmpty || !ann.note.dsTrimmed.isEmpty || !ann.ipaOrTip.dsTrimmed.isEmpty
    }

    private static func buildMergedPointBullets(
        fluencyNotes: [String], pronunciationNotes: [String],
        unlocatedAnnotations: [SpeakingInlineAnnotation], sentenceUnits: [SpeakingSentenceUnit]
    ) -> [String] {
        let expandedNotes = Set(sentenceUnits.flatMap(\.detailedAnnotations).compactMap(\.note.dsNonEmpty))
        var result: [String] = []
        var seen = Set<String>()
        func add(_ raw: String, checkKey: String? = nil) {
            guard let trimmed = raw.dsNonEmpty, !expandedNotes.contains(trimmed),
                  checkKey.map({ !expandedNotes.contains($0) }) ?? true, seen.insert(trimmed).inserted else { return }
            result.append(trimmed)
        }
        (fluencyNotes + pronunciationNotes).forEach { add($0) }
        for ann in unlocatedAnnotations {
            let cat = SpeakingDisplayFormatting.categoryDisplayName(for: ann.category)
            if let note = ann.note.dsNonEmpty {
                add("\(cat) · \(note)", checkKey: note)
            } else {
                let orig = ann.originalSlice.dsTrimmed
                let repl = ann.replacement.dsTrimmed
                let primary = (!orig.isEmpty && !repl.isEmpty) ? "\(orig) → \(repl)" : (!repl.isEmpty ? repl : orig)
                let parts = [primary, ann.ipaOrTip.dsTrimmed].filter { !$0.isEmpty }
                if !parts.isEmpty { add("\(cat) · \(parts.joined(separator: " "))") }
            }
        }
        return result
    }

    private static func countWords(in text: String) -> Int {
        guard !text.isEmpty else { return 0 }
        let tokenizer = NLTokenizer(unit: .word)
        tokenizer.string = text
        return tokenizer.tokens(for: text.startIndex..<text.endIndex).count
    }

    private static func resolveAudioAsset(
        _ rawPath: String, stored: Double?, store: AttachmentStore
    ) async -> SpeakingAudioAsset? {
        guard let url = rawPath.dsNonEmpty.flatMap(store.existingFileURL(forRelativePath:)) else { return nil }
        if let valid = stored?.positiveFiniteDuration { return SpeakingAudioAsset(url: url, duration: valid) }
        do {
            let secs = CMTimeGetSeconds(try await AVURLAsset(url: url).load(.duration))
            return SpeakingAudioAsset(url: url, duration: secs.positiveFiniteDuration)
        } catch {
            let detail = ObsSanitizer.sanitizeText(error.localizedDescription, maxLength: 256)
            ObsLog.ui.warning(
                "Speaking audio duration load failed (\(url.lastPathComponent, privacy: .public)): \(detail, privacy: .public)"
            )
            return SpeakingAudioAsset(url: url, duration: nil)
        }
    }

    private static func buildModelAnswerClippableTargets(
        modelAnswerText: String, analysis: SpeakingTurnAnalysisPayload?
    ) -> [ReviewClippableTarget] {
        guard !modelAnswerText.isEmpty, let analysis else { return [] }
        var hintsByLower: [String: (context: String, hint: String)] = [:]
        for item in analysis.clippablePhrases {
            if let key = item.phrase.dsNonEmpty?.lowercased(), hintsByLower[key] == nil {
                hintsByLower[key] = (item.context.dsTrimmed, item.meaningHint.dsTrimmed)
            }
        }
        let highlightItems = analysis.modelAnswerHighlights.map { raw -> (String, String, String) in
            let meta = hintsByLower[raw.dsTrimmed.lowercased()]
            return (raw, meta?.context ?? "", meta?.hint ?? "")
        }
        let phraseItems: [(String, String, String)] = analysis.clippablePhrases.compactMap { item in
            guard let phrase = item.phrase.dsNonEmpty,
                  modelAnswerText.range(of: phrase, options: [.caseInsensitive, .diacriticInsensitive]) != nil else { return nil }
            let hint = item.meaningHint.dsNonEmpty ?? hintsByLower[phrase.lowercased()]?.hint ?? ""
            return (phrase, item.context.dsTrimmed, hint)
        }
        return ReviewTextSpanSearch.buildClippableTargets(in: modelAnswerText, items: highlightItems + phraseItems)
    }
}

struct SpeakingUpgradePhrase: Identifiable, Hashable, Sendable {
    let id: String
    let original: String
    let upgraded: String
    let originalContextSentence: String
    let upgradedContextSentence: String
    var noteHint = ""

    static func resolveOriginalContextSentence(original: String, in transcript: String) -> String {
        guard !original.isEmpty, !transcript.isEmpty, let range = findTranscriptRange(of: original, in: transcript) else {
            return original
        }
        return ReviewTextSpanSearch.enclosingSentence(for: range, in: transcript, fallback: original)
    }

    static func findTranscriptRange(of needle: String, in haystack: String) -> Range<String.Index>? {
        ReviewTextSpanSearch.findWordBoundedRange(of: needle, in: haystack, options: [.caseInsensitive], allowUnderscore: true)
            ?? haystack.range(of: needle, options: [.caseInsensitive])
    }
}
