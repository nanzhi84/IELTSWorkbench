import AppKit
import IELTSData
import SwiftUI

private final class ReadingPartTrackingBox {
    var logId: Int64?
    var lastPart: Int?
    func seed(logId: Int64?, part: Int?) { (self.logId, lastPart) = (logId, part) }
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
    var onClipRemoved: (() -> Void)? = nil
    var onShowNotice: ((String, DSStatusPill.Kind) -> Void)? = nil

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
        guard let selected = selectedQuestion else { return renderModel.passages.first }
        if selected.part > 0 { return renderModel.passage(for: selected.part) }
        return renderModel.passages.first
    }

    var body: some View {
        ObjectiveReviewAttemptShell(
            log: log, skill: .reading, databaseManager: databaseManager, hasDualPane: hasPassageMaterial,
            isActive: isActive, model: $renderModel, state: $state,
            activeSelectedQuestionId: selectedQuestion?.id, dataEpoch: renderDataEpoch, onBumpDataEpoch: { renderDataEpoch &+= 1 },
            onlyWrong: $onlyWrong, selectedErrorType: $selectedErrorType,
            hosts: hosts, refreshToken: refreshToken, partFocusRequest: partFocusRequest,
            observabilityRecorder: observabilityRecorder,
            onLoad: { reset, _ in loadData(resetSelection: reset) },
            onClearEmpty: clearEmptyState,
            onLogChanged: { partTracker.reset() },
            onKeyDown: handleKeyDown,
            onApplyCaptureScrollToCards: applyCaptureScrollToCards,
            onPartFocusChanged: { _ = applyPartFocusRequestIfReady($0) },
            onSelectQuestion: { selectQuestion($0, forceScrollSource: true, trigger: "card") },
            onSelectQuestionNumber: {
                if let candidate = renderModel.questionsByQNum[$0] { selectQuestion(candidate, forceScrollSource: true, trigger: "number") }
            },
            onTapParaphrase: hasPassageMaterial ? { focusParaphrase($1, for: $0) } : nil,
            paraphraseContextCandidatesProvider: paraphraseContextCandidates,
            onDataMutated: onDataMutated, onClipSaved: onClipSaved, onClipRemoved: onClipRemoved, onShowNotice: onShowNotice,
            leftPane: passagePane
        )
        .obsScreen("review.reading")
        .obsEntityContext(log.map { ["log_id": "\($0.id)", "skill": "reading"] } ?? ["skill": "reading"])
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

    @ViewBuilder
    private func passagePane(for log: PracticeLog, clipSave: ReviewClipSaveContext) -> some View {
        if let passage = activePassage {
            let highlightState = selectedQuestion.map {
                ObjectiveReviewNavigation.buildSourceHighlightState(
                    activeBlockId: renderModel.resolvedBlockByQId[$0.id]?.id, anchor: renderModel.anchorsByQId[$0.id],
                    focusedQuoteOverride: state.focusedQuoteOverride, clippedTexts: state.clips.texts
                )
            } ?? SourceTextHighlightState(clippedTexts: state.clips.texts)

            ObjectiveReviewSourceClipHost(
                skill: .reading, log: log, title: passage.material.title.dsNonEmpty ?? log.testName.dsNonEmpty,
                topContentInset: DS.Space.splitInset, blocks: passage.surfaceBlocks,
                highlightState: highlightState, scrollRequest: state.scrollRequest, hosts: hosts, clipSave: clipSave,
                onTapBlock: { tappedBlockId in
                    let part = passage.material.part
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
        } else {
            let partLabel = selectedQuestion.flatMap { $0.part > 0 ? "Passage \($0.part)" : nil } ?? "当前篇章"
            DSEmptyState(
                "\(partLabel) 暂缺原文素材",
                detail: "本次记录未包含该篇章的原文内容，可重新抓取结果页补全素材。",
                icon: .infoCircle3,
                layout: .compact
            )
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .background(DS.Color.canvas)
        }
    }

    private nonisolated static func resolveBlock(
        for item: QuestionItem, anchor: EvidenceAnchor?, cleanStem: String, in material: PracticeMaterial
    ) -> ContentBlock? {
        let blocks = material.contentBlocks
        guard !blocks.isEmpty else { return nil }
        if let anchor {
            if let targetId = anchor.blockId.dsNonEmpty,
               let hit = blocks.first(where: { $0.id.caseInsensitiveCompare(targetId) == .orderedSame }) { return hit }
            if let targetLabel = anchor.blockLabel.dsNonEmpty, let hit = matchBlock(byParagraphLabel: targetLabel, in: blocks) {
                return hit
            }
            let quote = anchor.evidenceQuote.dsTrimmed
            if quote.count >= 6, let hit = blocks.first(where: { $0.text.localizedCaseInsensitiveContains(quote) }) { return hit }
        }
        if let label = ObjectiveMaterialNormalizer.extractFallbackParagraphLabel(from: cleanStem),
           let hit = matchBlock(byParagraphLabel: label, in: blocks) { return hit }
        return ObjectiveMaterialNormalizer.parseOfficialExplanation(item.effectiveOfficialExplanation)
            .fallbackParagraphLabel.flatMap { matchBlock(byParagraphLabel: $0, in: blocks) }
    }

    private nonisolated static func matchBlock(byParagraphLabel rawLabel: String, in blocks: [ContentBlock]) -> ContentBlock? {
        guard let cleaned = ["Paragraph", "Section", "段"].reduce(rawLabel, {
            $0.replacingOccurrences(of: $1, with: "", options: .caseInsensitive)
        }).dsNonEmpty else { return nil }
        if let exact = blocks.first(where: {
            $0.id.caseInsensitiveCompare(cleaned) == .orderedSame || $0.label.caseInsensitiveCompare(cleaned) == .orderedSame
        }) { return exact }
        if let num = Int(cleaned) {
            return blocks.first(where: { $0.id.caseInsensitiveCompare("p\(num)") == .orderedSame })
                ?? ((1...blocks.count).contains(num) ? blocks[num - 1] : nil)
        }
        return nil
    }

    private func recordQuestionClick(_ item: QuestionItem, trigger: String, extraMeta: [String: String]? = nil) {
        var meta = ObjectiveReviewNavigation.questionClickMeta(skill: .reading, item: item, trigger: trigger)
        if let extraMeta {
            for (k, v) in extraMeta { meta[k] = v }
        }
        observabilityRecorder?.recordUIEvent(
            type: .questionClick, entityType: "question", entityId: "\(item.id)",
            meta: meta, surface: "review.reading", controlId: "question_click"
        )
    }

    private func recordPartSwitchIfNeeded(to nextPart: Int, trigger: String) {
        guard let logId = log?.id else { return }
        guard partTracker.logId == logId else { return partTracker.seed(logId: logId, part: nextPart) }
        let prev = partTracker.lastPart
        partTracker.lastPart = nextPart
        if let prev, prev != nextPart {
            observabilityRecorder?.recordUIEvent(
                type: .partSwitch, entityType: "part", entityId: "reading:\(logId):p\(nextPart)",
                meta: ObjectiveReviewNavigation.partSwitchMeta(
                    skill: .reading, logId: logId, fromPart: prev, toPart: nextPart, trigger: trigger
                )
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
        let quote = renderModel.anchorsByQId[item.id]?.evidenceQuote.dsNonEmpty
        state.scrollRequest = SourceTextScrollRequest(blockId: block.id, quote: quote)
    }

    private func focusParaphrase(_ sourcePhrase: String, for item: QuestionItem) {
        let trimmed = sourcePhrase.dsNonEmpty
        state.selectBase(item, hosts: hosts, dismissSourceOnlyIfDraftActive: false, quoteOverride: trimmed)
        recordQuestionClick(
            item, trigger: "paraphrase",
            extraMeta: ["phrase": trimmed ?? sourcePhrase]
        )
        recordPartSwitchIfNeeded(to: item.part, trigger: "paraphrase")
        guard let material = (item.part > 0 ? renderModel.passage(for: item.part) : activePassage)?.material else { return }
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
              let next = ObjectiveReviewNavigation.nextQuestionForKeyEvent(
                  event, in: filteredQuestions, selectedId: state.selectedQuestionId
              ) else { return false }
        WindowKeyDownMonitor.recordHandledShortcut(
            actionId: "review_question_nav",
            surface: "review.reading",
            event: event,
            meta: ["log_id": "\(log?.id ?? 0)", "q_num": "\(next.qNum)"]
        )
        selectQuestion(next, forceScrollSource: true, trigger: "keyboard")
        state.scrollToQuestionToken = UUID()
        return true
    }

    private func clearEmptyState() {
        renderModel = .empty
        state.clearEmpty()
    }

    private func loadData(resetSelection: Bool) {
        guard let log else {
            hosts.loadGate.cancel()
            clearEmptyState()
            return
        }
        let db = databaseManager
        let targetLog = log
        let recorder = observabilityRecorder

        hosts.loadGate.run(work: {
            let (bundle, clips) = try ObjectiveReviewNavigation.fetchBundleAndClips(db: db, log: targetLog, skill: .reading)
            let fetchedMaterials = bundle.materials.map(ObjectiveMaterialNormalizer.normalizeReadingMaterial)
            let groupsUnchanged = zip(bundle.materials, fetchedMaterials).allSatisfy { $0.questionGroups == $1.questionGroups }
            let t0 = RuntimePerfSampler.monotonicUptimeNanoseconds()
            let built = Self.buildRenderModel(
                logId: targetLog.id, questions: bundle.items, materials: fetchedMaterials,
                preRecoveredBundle: groupsUnchanged ? bundle.recoveredGroups : nil,
                clippedTexts: clips, attachmentStore: db.attachmentStore
            )
            ReviewPerfLog.recordRenderIfSlow(
                recorder: recorder, component: "reading_build_render_model", startNs: t0,
                meta: ["log_id": "\(targetLog.id)", "questions": "\(bundle.items.count)"]
            )
            return built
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
        let passages = materials.filter(\.hasContentBlocks).sortedByKeyIfNeeded(\.part).map { m in
            PassageScope(
                material: m,
                surfaceBlocks: m.contentBlocks.map { SourceTextBlock(id: $0.id, label: $0.label.dsNonEmpty, text: $0.text) }
            )
        }
        let recoveryBundle = preRecoveredBundle ?? ObjectiveMaterialNormalizer.recoverGroups(for: questions, existingMaterials: materials)
        let questionIndex = ObjectiveReviewQuestionIndex(questions: questions, recoveryBundle: recoveryBundle)
        let resolvedBlockByQId: [Int64: ContentBlock] = passages.isEmpty ? [:] : Dictionary(
            uniqueKeysWithValues: questions.compactMap { item in
                let matchedPassage = passages.first { $0.material.part == item.part } ?? (item.part <= 0 ? passages.first : nil)
                guard let mat = matchedPassage?.material,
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
        guard let target = ObjectiveReviewNavigation.captureTargetQuestion(in: filteredQuestions) else { return }
        selectQuestion(target, forceScrollSource: true, trigger: nil)
        state.focusCaptureCard(target, hosts: hosts)
    }

    private func ensureValidSelection() { state.ensureValidSelection(in: filteredQuestions) }
}
