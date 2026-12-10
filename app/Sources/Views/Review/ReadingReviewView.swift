import AppKit
import IELTSData
import SwiftUI

private final class ReadingPartTrackingBox {
    var logId: Int64?
    var lastPart: Int?

    func seed(logId: Int64?, part: Int?) {
        self.logId = logId
        lastPart = part
    }

    func reset() { seed(logId: nil, part: nil) }
}

struct ReadingReviewView: View {
    let log: PracticeLog?
    let databaseManager: DatabaseManager
    @Binding var onlyWrong: Bool
    @Binding var selectedErrorType: String?
    let refreshToken: Int
    var isActive = true
    var partFocusRequest: ReviewPartFocusRequest? = nil
    var observabilityRecorder: ObservabilityRecorder? = nil
    let onDataMutated: () -> Void
    var onClipSaved: (() -> Void)? = nil
    var onShowNotice: ((String, Bool) -> Void)? = nil
    var onShowTypedNotice: ((String, DSStatusPill.Kind) -> Void)? = nil

    private struct PassageScope: Sendable {
        let material: PracticeMaterial
        let surfaceBlocks: [SourceTextBlock]
    }

    private struct ReadingAttemptRenderModel: ObjectiveAttemptModel {
        var logId: Int64?
        var questionIndex = ObjectiveReviewQuestionIndex.empty
        var passages: [PassageScope] = []
        var recoveryBundle = RecoveredQuestionGroupBundle()
        var resolvedBlockByQId: [Int64: ContentBlock] = [:]
        var groupImagePathsByIndex: [Int: [String]] = [:]
        var initialClippedTexts: [String] = []

        static let empty = ReadingAttemptRenderModel()
        func passage(for part: Int) -> PassageScope? { passages.first { $0.material.part == part } }
    }

    @State private var renderModel = ReadingAttemptRenderModel.empty
    @State private var renderDataEpoch: UInt64 = 0
    @State private var state = ObjectiveReviewCoreState()
    @State private var partTracker = ReadingPartTrackingBox()
    @StateObject private var hosts = ObjectiveReviewPaneControllers()

    private var activeDerivedListState: ObjectiveReviewDerivedListState {
        state.activeDerivedListState(for: renderModel, onlyWrong: onlyWrong, selectedErrorType: selectedErrorType)
    }
    private var filteredQuestions: [QuestionItem] { activeDerivedListState.filteredQuestions }
    private var hasPassageMaterial: Bool { !renderModel.passages.isEmpty }
    private var selectedQuestion: QuestionItem? {
        state.selectedQuestionId.flatMap { renderModel.questionsById[$0] } ?? filteredQuestions.first
    }
    private var activePassage: PassageScope? {
        selectedQuestion.flatMap { renderModel.passage(for: $0.part) } ?? renderModel.passages.first
    }

    var body: some View {
        ObjectiveReviewAttemptShell(
            log: log, skill: .reading, databaseManager: databaseManager, hasDualPane: hasPassageMaterial,
            isActive: isActive, model: $renderModel, state: $state,
            activeSelectedQuestionId: selectedQuestion?.id, dataEpoch: renderDataEpoch, onBumpDataEpoch: { renderDataEpoch &+= 1 },
            onlyWrong: $onlyWrong, selectedErrorType: $selectedErrorType,
            hosts: hosts, refreshToken: refreshToken, partFocusRequest: partFocusRequest,
            onLoad: { reset, _ in loadData(resetSelection: reset) },
            onClearEmpty: {
                renderModel = .empty
                state.clearEmpty()
            },
            onLogChanged: { partTracker.reset() },
            onKeyDown: handleKeyDown,
            onApplyCaptureScrollToCards: applyCaptureScrollToCards,
            onEnsureValidSelection: ensureValidSelection,
            onPartFocusChanged: { _ = applyPartFocusRequestIfReady($0) },
            onSelectQuestion: { selectQuestion($0, forceScrollSource: true, trigger: "card") },
            onSelectQuestionNumber: {
                if let candidate = renderModel.questionsByQNum[$0] { selectQuestion(candidate, forceScrollSource: true, trigger: "number") }
            },
            onTapParaphrase: hasPassageMaterial ? { focusParaphrase($1, for: $0) } : nil,
            paraphraseContextCandidatesProvider: paraphraseContextCandidates,
            onDataMutated: onDataMutated, onClipSaved: onClipSaved,
            onShowNotice: onShowNotice, onShowTypedNotice: onShowTypedNotice,
            leftPane: passagePane
        )
        .onDisappear {
            state.resetForDisappear(hosts: hosts)
            partTracker.reset()
            renderModel = .empty
        }
    }

    @discardableResult
    private func applyPartFocusRequestIfReady(_ request: ReviewPartFocusRequest?) -> Bool {
        guard let matched = state.consumePartFocusMatch(request, model: renderModel, filteredQuestions: filteredQuestions) else {
            return false
        }
        selectQuestion(matched, forceScrollSource: true, trigger: "deep_link")
        state.scrollToQuestionToken = UUID()
        return true
    }

    private func passagePane(for log: PracticeLog, clipSave: ReviewClipSaveContext) -> some View {
        let passage = activePassage
        let highlightState: SourceTextHighlightState = if let selected = selectedQuestion, passage != nil {
            ObjectiveReviewNavigation.buildSourceHighlightState(
                activeBlockId: renderModel.resolvedBlockByQId[selected.id]?.id, anchor: renderModel.anchorsByQId[selected.id],
                focusedQuoteOverride: state.focusedQuoteOverride, clippedTexts: state.clips.texts
            )
        } else {
            SourceTextHighlightState(clippedTexts: state.clips.texts)
        }

        return ObjectiveReviewSourceClipHost(
            skill: .reading, log: log, title: passage?.material.title.nonEmptyReview ?? log.testName.nonEmptyReview,
            topContentInset: DS.Space.splitInset, blocks: passage?.surfaceBlocks ?? [],
            highlightState: highlightState, scrollRequest: state.scrollRequest, hosts: hosts, clipSave: clipSave,
            onTapBlock: { tappedBlockId in
                let part = passage?.material.part ?? selectedQuestion?.part ?? 1
                observabilityRecorder?.recordUIEvent(
                    type: .transcriptBlockClick, entityType: "transcript_block", entityId: tappedBlockId,
                    meta: [
                        "skill": "reading", "log_id": "\(log.id)", "part": "\(part)",
                        "block_id": tappedBlockId, "action": "passage_block",
                    ]
                )
                state.handleTapBlock(
                    matchingQuestion: filteredQuestions.first { renderModel.resolvedBlockByQId[$0.id]?.id == tappedBlockId },
                    hosts: hosts
                )
            }
        )
        .background(DS.Color.canvas)
    }

    private nonisolated static func resolveBlock(
        for item: QuestionItem, anchor: EvidenceAnchor?, cleanStem: String, in material: PracticeMaterial
    ) -> ContentBlock? {
        let blocks = material.contentBlocks
        guard !blocks.isEmpty else { return nil }
        if let anchor {
            if let targetId = anchor.blockId.nonEmptyReview,
               let hit = blocks.first(where: { $0.id.caseInsensitiveCompare(targetId) == .orderedSame }) { return hit }
            if let targetLabel = anchor.blockLabel.nonEmptyReview, let hit = matchBlock(byParagraphLabel: targetLabel, in: blocks) {
                return hit
            }
            let quote = anchor.evidenceQuote.trimmedReviewText
            if quote.count >= 6, let hit = blocks.first(where: { $0.text.localizedCaseInsensitiveContains(quote) }) { return hit }
        }
        if let label = LegacyReviewRecovery.extractFallbackParagraphLabel(from: cleanStem),
           let hit = matchBlock(byParagraphLabel: label, in: blocks) { return hit }
        return LegacyReviewRecovery.parseOfficialExplanation(item.effectiveOfficialExplanation)
            .fallbackParagraphLabel.flatMap { matchBlock(byParagraphLabel: $0, in: blocks) }
    }

    private nonisolated static func matchBlock(byParagraphLabel rawLabel: String, in blocks: [ContentBlock]) -> ContentBlock? {
        guard let cleaned = rawLabel
            .replacingOccurrences(of: "Paragraph", with: "", options: .caseInsensitive)
            .replacingOccurrences(of: "Section", with: "", options: .caseInsensitive)
            .replacingOccurrences(of: "段", with: "")
            .nonEmptyReview
        else { return nil }
        if let exact = blocks.first(where: {
            $0.id.caseInsensitiveCompare(cleaned) == .orderedSame || $0.label.caseInsensitiveCompare(cleaned) == .orderedSame
        }) { return exact }
        if let num = Int(cleaned) {
            return blocks.first(where: { $0.id.caseInsensitiveCompare("p\(num)") == .orderedSame })
                ?? ((1...blocks.count).contains(num) ? blocks[num - 1] : nil)
        }
        return nil
    }

    private func recordQuestionClick(_ item: QuestionItem, trigger: String) {
        observabilityRecorder?.recordUIEvent(
            type: .questionClick, entityType: "question", entityId: "\(item.id)",
            meta: [
                "skill": "reading", "log_id": "\(item.logId)", "q_num": "\(item.qNum)",
                "part": "\(item.part)", "is_correct": item.isCorrect ? "1" : "0", "trigger": trigger,
            ]
        )
    }

    private func recordPartSwitchIfNeeded(to nextPart: Int, trigger: String) {
        guard let logId = log?.id else { return }
        guard partTracker.logId == logId else {
            partTracker.seed(logId: logId, part: nextPart)
            return
        }
        let prev = partTracker.lastPart
        partTracker.lastPart = nextPart
        if let prev, prev != nextPart {
            observabilityRecorder?.recordUIEvent(
                type: .partSwitch, entityType: "part", entityId: "reading:\(logId):p\(nextPart)",
                meta: ["skill": "reading", "log_id": "\(logId)", "from_part": "\(prev)", "to_part": "\(nextPart)", "trigger": trigger]
            )
        }
    }

    private func selectQuestion(_ item: QuestionItem, forceScrollSource: Bool, trigger: String?) {
        state.selectBase(item, hosts: hosts, dismissSourceOnlyIfDraftActive: !forceScrollSource)
        if let trigger {
            recordQuestionClick(item, trigger: trigger)
            recordPartSwitchIfNeeded(to: item.part, trigger: trigger)
        }
        guard forceScrollSource, let block = renderModel.resolvedBlockByQId[item.id] else { return }
        let quote = renderModel.anchorsByQId[item.id]?.evidenceQuote.nonEmptyReview
        state.scrollRequest = SourceTextScrollRequest(blockId: block.id, quote: quote)
    }

    private func focusParaphrase(_ sourcePhrase: String, for item: QuestionItem) {
        let trimmed = sourcePhrase.nonEmptyReview
        state.selectBase(item, hosts: hosts, dismissSourceOnlyIfDraftActive: false, quoteOverride: trimmed)
        recordQuestionClick(item, trigger: "paraphrase")
        recordPartSwitchIfNeeded(to: item.part, trigger: "paraphrase")
        guard let material = (renderModel.passage(for: item.part) ?? activePassage)?.material else { return }
        let targetBlock = trimmed.flatMap { q in material.contentBlocks.first { $0.text.localizedCaseInsensitiveContains(q) } }
            ?? renderModel.resolvedBlockByQId[item.id]
        if let targetBlock { state.scrollRequest = SourceTextScrollRequest(blockId: targetBlock.id, quote: trimmed) }
    }

    private func paraphraseContextCandidates(for item: QuestionItem) -> [String] {
        ObjectiveReviewNavigation.collectUniqueTexts([
            renderModel.resolvedBlockByQId[item.id].map { [$0.text] } ?? [],
            renderModel.passage(for: item.part)?.material.contentBlocks.map(\.text) ?? [],
            renderModel.passages.flatMap { $0.material.contentBlocks.map(\.text) },
        ])
    }

    private func handleKeyDown(_ event: NSEvent) -> Bool {
        guard !hosts.hasActiveBlockingInput,
              event.modifierFlags.intersection([.command, .option, .control, .shift]).isEmpty,
              event.keyCode == 125 || event.keyCode == 126,
              let next = ObjectiveReviewNavigation.nextSelectedQuestion(
                  in: filteredQuestions, currentSelectedId: state.selectedQuestionId, delta: event.keyCode == 125 ? 1 : -1
              )
        else { return false }
        selectQuestion(next, forceScrollSource: true, trigger: "keyboard")
        state.scrollToQuestionToken = UUID()
        return true
    }

    private func loadData(resetSelection: Bool) {
        guard let log else {
            hosts.loadGate.cancel()
            renderModel = .empty
            state.clearEmpty()
            return
        }
        let db = databaseManager
        let targetLog = log

        hosts.loadGate.run(work: {
            let (bundle, clips) = try ObjectiveReviewNavigation.fetchBundleAndClips(db: db, log: targetLog, skill: .reading)
            let fetchedMaterials = bundle.materials.map(LegacyReviewRecovery.normalizeReadingMaterial)
            let groupsUnchanged = zip(bundle.materials, fetchedMaterials).allSatisfy { $0.questionGroups == $1.questionGroups }
            return Self.buildRenderModel(
                logId: targetLog.id, questions: bundle.items, materials: fetchedMaterials,
                preRecoveredBundle: groupsUnchanged ? bundle.recoveredGroups : nil,
                clippedTexts: clips, attachmentStore: db.attachmentStore
            )
        }) { result in
            guard self.log?.id == targetLog.id else { return }
            state.handleLoadResult(
                result, targetLogId: targetLog.id, isActive: isActive, resetSelection: resetSelection,
                model: &renderModel, onlyWrong: onlyWrong, selectedErrorType: selectedErrorType, epoch: &renderDataEpoch,
                errorPrefix: "加载阅读复盘失败", onShowNotice: onShowNotice, ensureValid: ensureValidSelection,
                onCommitted: { built in
                    _ = applyPartFocusRequestIfReady(partFocusRequest)
                    if partTracker.logId != built.logId { partTracker.seed(logId: built.logId, part: selectedQuestion?.part) }
                },
                applyCaptureScroll: applyCaptureScrollToCards
            )
        }
    }

    private nonisolated static func buildRenderModel(
        logId: Int64, questions: [QuestionItem], materials: [PracticeMaterial],
        preRecoveredBundle: RecoveredQuestionGroupBundle? = nil, clippedTexts: [String], attachmentStore: AttachmentStore
    ) -> ReadingAttemptRenderModel {
        let passages = materials.filter(\.hasContentBlocks).sorted { $0.part < $1.part }.map { m in
            PassageScope(
                material: m,
                surfaceBlocks: m.contentBlocks.map { SourceTextBlock(id: $0.id, label: $0.label.nonEmptyReview, text: $0.text) }
            )
        }
        let recoveryBundle = preRecoveredBundle ?? LegacyReviewRecovery.recoverGroups(for: questions, existingMaterials: materials)
        let questionIndex = ObjectiveReviewQuestionIndex(questions: questions, recoveryBundle: recoveryBundle)
        let resolvedBlockByQId: [Int64: ContentBlock] = passages.isEmpty ? [:] : Dictionary(
            uniqueKeysWithValues: questions.compactMap { item in
                guard let mat = (passages.first { $0.material.part == item.part } ?? passages.first)?.material,
                      let block = resolveBlock(
                          for: item, anchor: questionIndex.anchorsByQId[item.id],
                          cleanStem: recoveryBundle.cleanStemByQNum[item.qNum] ?? "", in: mat
                      ) else { return nil }
                return (item.id, block)
            }
        )

        return ReadingAttemptRenderModel(
            logId: logId, questionIndex: questionIndex, passages: passages, recoveryBundle: recoveryBundle,
            resolvedBlockByQId: resolvedBlockByQId,
            groupImagePathsByIndex: ReviewQuestionMutationHelper.resolveGroupImagePaths(
                for: recoveryBundle.groups, attachmentStore: attachmentStore
            ),
            initialClippedTexts: clippedTexts
        )
    }

    private func applyCaptureScrollToCards() {
        guard let target = filteredQuestions.first(where: { !$0.isCorrect }) ?? filteredQuestions.first else { return }
        selectQuestion(target, forceScrollSource: true, trigger: nil)
        state.focusCaptureCard(target, hosts: hosts)
    }

    private func ensureValidSelection() { state.ensureValidSelection(in: filteredQuestions) }
}
