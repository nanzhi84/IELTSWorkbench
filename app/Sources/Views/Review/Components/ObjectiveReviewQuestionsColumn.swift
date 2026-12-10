import AppKit
import IELTSData
import SwiftUI

struct ObjectiveReviewGroupRenderModel: Identifiable {
    var id: Int { group.groupIndex }
    let orderIndex: Int
    let partNumber: Int
    let group: QuestionGroup
    let allGroupQuestions: [QuestionItem]
    let allGroupQuestionIds: Set<Int64>
    let visibleQuestions: [QuestionItem]
    let groupImagePaths: [String]
}

struct ObjectiveReviewDerivedListState {
    var onlyWrong = true
    var selectedErrorType: String? = nil
    var filteredQuestions: [QuestionItem] = []
    var groupModels: [ObjectiveReviewGroupRenderModel] = []

    static let empty = ObjectiveReviewDerivedListState()

    static func compute<M: ObjectiveAttemptModel>(
        for model: M, onlyWrong: Bool, selectedErrorType: String?
    ) -> ObjectiveReviewDerivedListState {
        let idx = model.questionIndex
        let filtered = idx.questions.filter { item in
            (!onlyWrong || !item.isCorrect)
                && (selectedErrorType.flatMap { $0.isEmpty ? nil : (item.effectiveErrorType == $0) } ?? true)
        }
        let filteredIds = Set(filtered.map(\.id))
        var groupPairs: [(QuestionGroup, [QuestionItem], [String])] = model.recoveryBundle.groups.map {
            ($0, idx.groupAllQuestionsByIndex[$0.groupIndex] ?? [], model.groupImagePathsByIndex[$0.groupIndex] ?? [])
        }
        if !idx.ungroupedAllQuestions.isEmpty {
            let fallback = QuestionGroup(
                groupIndex: (model.recoveryBundle.groups.map(\.groupIndex).max() ?? 0) + 1,
                qStart: idx.ungroupedAllQuestions.first?.qNum ?? 1, qEnd: idx.ungroupedAllQuestions.last?.qNum ?? 1,
                questionType: idx.ungroupedAllQuestions.first?.questionType ?? ""
            )
            groupPairs.append((fallback, idx.ungroupedAllQuestions, []))
        }
        var models: [ObjectiveReviewGroupRenderModel] = []
        models.reserveCapacity(groupPairs.count)
        for (group, all, images) in groupPairs {
            let visible = all.filter { filteredIds.contains($0.id) }
            guard !visible.isEmpty else { continue }
            models.append(.init(
                orderIndex: models.count, partNumber: all.first?.part ?? 1, group: group,
                allGroupQuestions: all, allGroupQuestionIds: Set(all.map(\.id)),
                visibleQuestions: visible, groupImagePaths: images
            ))
        }
        return .init(onlyWrong: onlyWrong, selectedErrorType: selectedErrorType, filteredQuestions: filtered, groupModels: models)
    }
}

struct ObjectiveReviewQuestionIndex: Sendable {
    var questions: [QuestionItem] = []
    var questionsById: [Int64: QuestionItem] = [:]
    var questionsByQNum: [Int: QuestionItem] = [:]
    var groupAllQuestionsByIndex: [Int: [QuestionItem]] = [:]
    var ungroupedAllQuestions: [QuestionItem] = []
    var anchorsByQId: [Int64: EvidenceAnchor] = [:]
    var multipleParts = false

    static let empty = ObjectiveReviewQuestionIndex()
    init() {}

    init(questions: [QuestionItem], recoveryBundle: RecoveredQuestionGroupBundle) {
        self.questions = questions
        var covered = Set<Int64>(minimumCapacity: questions.count)
        for item in questions {
            if let anchor = item.decodedEvidenceAnchor { anchorsByQId[item.id] = anchor }
            questionsById[item.id] = item
            questionsByQNum[item.qNum] = item
            if let gIdx = recoveryBundle.groupIndexByQNum[item.qNum] {
                groupAllQuestionsByIndex[gIdx, default: []].append(item)
                covered.insert(item.id)
            }
        }
        for key in groupAllQuestionsByIndex.keys { groupAllQuestionsByIndex[key]?.sort { $0.qNum < $1.qNum } }
        ungroupedAllQuestions = questions.filter { !covered.contains($0.id) }
        multipleParts = Set(questions.map(\.part)).count > 1
    }

    mutating func replaceQuestion(at idx: Int, with updated: QuestionItem, recoveryBundle: RecoveredQuestionGroupBundle) {
        questions[idx] = updated
        questionsById[updated.id] = updated
        questionsByQNum[updated.qNum] = updated
        if let gIdx = recoveryBundle.groupIndexByQNum[updated.qNum],
           let bIdx = groupAllQuestionsByIndex[gIdx]?.firstIndex(where: { $0.id == updated.id }) {
            groupAllQuestionsByIndex[gIdx]?[bIdx] = updated
        } else if let uIdx = ungroupedAllQuestions.firstIndex(where: { $0.id == updated.id }) {
            ungroupedAllQuestions[uIdx] = updated
        }
    }
}

protocol ObjectiveAttemptModel: Sendable {
    var logId: Int64? { get }
    var questionIndex: ObjectiveReviewQuestionIndex { get set }
    var recoveryBundle: RecoveredQuestionGroupBundle { get }
    var groupImagePathsByIndex: [Int: [String]] { get }
    var initialClippedTexts: [String] { get }
}

extension ObjectiveAttemptModel {
    var questions: [QuestionItem] { questionIndex.questions }
    var questionsById: [Int64: QuestionItem] { questionIndex.questionsById }
    var questionsByQNum: [Int: QuestionItem] { questionIndex.questionsByQNum }
    var anchorsByQId: [Int64: EvidenceAnchor] { questionIndex.anchorsByQId }
    var multipleParts: Bool { questionIndex.multipleParts }

    mutating func replaceQuestion(at idx: Int, with updated: QuestionItem) {
        questionIndex.replaceQuestion(at: idx, with: updated, recoveryBundle: recoveryBundle)
    }
}

private struct ObjectiveLeftPaneVersion: Hashable {
    let logId: Int64
    let testName: String
    let sourceUrl: String
    let sourceDataEpoch: UInt64
    let hasLocalAudio: Bool
    let activePart: Int
    let selectedQId: Int64?
    let focusedQuote: String?
    let scrollToken: UUID?
    let clipsVersion: UInt64
}

private struct ObjectiveRightPaneVersion: Hashable {
    let logId: Int64
    let notes: String
    let dataEpoch: UInt64
    let clipsVersion: UInt64
    let onlyWrong: Bool
    let errorType: String?
    let selectedQId: Int64?
    let activeSelectedQId: Int64?
    let isAudioReady: Bool
    let scrollToQToken: UUID
    let scrollToTopToken: UUID
}

@MainActor
struct ObjectiveReviewCoreState {
    var sourceDataEpoch: UInt64 = 0
    var clips = ReviewClipState()
    var failedLogId: Int64?
    var derivedListState = ObjectiveReviewDerivedListState.empty
    var selectedQuestionId: Int64?
    var scrollRequest: SourceTextScrollRequest?
    var focusedQuoteOverride: String?
    var scrollToQuestionToken = UUID()
    var scrollToCardsTopToken = UUID()
    var pendingCaptureScrollToCards = false
    var pendingReload: (resetSelection: Bool, extraFlag: Bool)?
    var zoomedImage: ReviewZoomedImageItem?
    var lastAppliedPartFocusNonce: UInt64 = 0

    func activeDerivedListState<M: ObjectiveAttemptModel>(
        for model: M, onlyWrong: Bool, selectedErrorType: String?
    ) -> ObjectiveReviewDerivedListState {
        (derivedListState.onlyWrong == onlyWrong && derivedListState.selectedErrorType == selectedErrorType)
            ? derivedListState : .compute(for: model, onlyWrong: onlyWrong, selectedErrorType: selectedErrorType)
    }

    mutating func enqueuePendingReload(resetSelection: Bool, extraFlag: Bool = false) {
        pendingReload = (
            (pendingReload?.resetSelection ?? false) || resetSelection,
            (pendingReload?.extraFlag ?? false) || extraFlag
        )
    }

    mutating func handleLoadResult<M: ObjectiveAttemptModel>(
        _ result: Result<M, Error>, targetLogId: Int64, isActive: Bool, resetSelection: Bool, extraFlag: Bool = false,
        model: inout M, onlyWrong: Bool, selectedErrorType: String?, epoch: inout UInt64,
        errorPrefix: String, onShowNotice: ((String, Bool) -> Void)?,
        ensureValid: () -> Void, onCommitted: (M) -> Void, applyCaptureScroll: () -> Void
    ) {
        guard isActive else {
            enqueuePendingReload(resetSelection: resetSelection, extraFlag: extraFlag)
            return
        }
        switch result {
        case .success(let built):
            failedLogId = nil
            model = built
            sourceDataEpoch &+= 1
            clips.replace(with: built.initialClippedTexts, bumpVersion: true)
            epoch &+= 1
            derivedListState = .compute(for: built, onlyWrong: onlyWrong, selectedErrorType: selectedErrorType)
            if resetSelection {
                focusedQuoteOverride = nil
                selectedQuestionId = derivedListState.filteredQuestions.first?.id
            } else {
                ensureValid()
            }
            onCommitted(built)
            if pendingCaptureScrollToCards {
                pendingCaptureScrollToCards = false
                applyCaptureScroll()
            }
        case .failure(let error):
            if model.logId != targetLogId { failedLogId = targetLogId }
            onShowNotice?("\(errorPrefix)：\(error.localizedDescription)", true)
        }
    }

    mutating func clearEmpty() {
        derivedListState = .empty
        selectedQuestionId = nil
    }

    mutating func ensureValidSelection(in filteredQuestions: [QuestionItem]) {
        if let current = selectedQuestionId, filteredQuestions.contains(where: { $0.id == current }) { return }
        focusedQuoteOverride = nil
        selectedQuestionId = filteredQuestions.first?.id
    }

    mutating func handleTapBlock(matchingQuestion match: QuestionItem?, hosts: ObjectiveReviewPaneControllers) {
        hosts.dismissQuestionOverlays()
        guard let match else { return }
        selectedQuestionId = match.id
        focusedQuoteOverride = nil
        scrollToQuestionToken = UUID()
    }

    mutating func resetForDisappear(hosts: ObjectiveReviewPaneControllers) {
        hosts.loadGate.cancel()
        hosts.dismissAllTransientOverlays()
        hosts.focusCoordinator.reset()
        clips.reset()
        derivedListState = .empty
        hosts.mutationCoordinator.resetGenerations()
    }

    mutating func selectBase(
        _ item: QuestionItem, hosts: ObjectiveReviewPaneControllers,
        dismissSourceOnlyIfDraftActive: Bool, quoteOverride: String? = nil
    ) {
        hosts.dismissQuestionOverlays()
        hosts.dismissSourceOverlays(onlyIfDraftActive: dismissSourceOnlyIfDraftActive)
        selectedQuestionId = item.id
        focusedQuoteOverride = quoteOverride
    }

    mutating func focusCaptureCard(_ target: QuestionItem, hosts: ObjectiveReviewPaneControllers) {
        let key = AnyHashable(target.id)
        hosts.focusCoordinator.hoveredRowId = key
        hosts.focusCoordinator.activeRowId = key
        scrollToCardsTopToken = UUID()
    }

    mutating func consumePartFocusMatch<M: ObjectiveAttemptModel>(
        _ request: ReviewPartFocusRequest?, model: M, filteredQuestions: [QuestionItem]
    ) -> QuestionItem? {
        guard let request, request.nonce != lastAppliedPartFocusNonce, model.logId == request.logId else { return nil }
        lastAppliedPartFocusNonce = request.nonce
        let matched = filteredQuestions.first(where: { $0.part == request.part })
            ?? model.questions.first(where: { $0.part == request.part })
        if matched != nil { focusedQuoteOverride = nil }
        return matched
    }
}

@MainActor
final class ObjectiveReviewPaneControllers: ObservableObject {
    enum Pane: Hashable { case source, question }

    let surfaceController = SourceTextSurfaceController()
    let focusCoordinator = ScrollReadingFocusCoordinator()
    let loadGate = ReviewTaskGate()
    let mutationCoordinator = ObjectiveReviewMutationCoordinator()
    let clips = ReviewMultiPaneClipCoordinator<Pane>(paneBoxes: [
        (.source, SelectionClipHostBox()), (.question, SelectionClipHostBox()),
    ])

    var sourceClipController: SelectionClipHostController { clips.clipController(for: .source) }
    var questionClipController: SelectionClipHostController { clips.clipController(for: .question) }
    var questionSelectionCoordinator: ReviewTextSelectionCoordinator { clips.selectionCoordinator }
    var hasActiveBlockingInput: Bool { clips.hasActiveDraft || clips.selectionCoordinator.hasActiveSelection }

    func dismissQuestionOverlays() {
        questionClipController.dismiss()
        clips.selectionCoordinator.clearSelection()
    }

    func dismissSourceOverlays(onlyIfDraftActive: Bool) {
        if !onlyIfDraftActive || sourceClipController.activeDraft != nil {
            sourceClipController.dismiss()
            surfaceController.clearSelection()
        }
    }

    func dismissAllTransientOverlays() {
        clips.dismissAll()
        surfaceController.clearSelection()
    }
}

enum ObjectiveReviewNavigation {
    static func fetchBundleAndClips(
        db: DatabaseManager, log: PracticeLog, skill: Skill
    ) throws -> (bundle: ObjectiveLogReviewBundle, clips: [String]) {
        let bundle = try db.fetchObjectiveLogReviewBundle(logId: log.id)
        let clips = (try? db.fetchStudyClips(mastered: .all, skill: skill, sourceTest: log.testName)
            .clips.map(\.selectedText)) ?? []
        return (bundle, clips)
    }

    static func collectUniqueTexts(_ lists: [[String]]) -> [String] {
        var result: [String] = []
        var seen = Set<String>()
        for list in lists {
            for text in list where !text.isEmpty && seen.insert(text).inserted { result.append(text) }
        }
        return result
    }

    static func nextSelectedQuestion(in filteredQuestions: [QuestionItem], currentSelectedId: Int64?, delta: Int) -> QuestionItem? {
        guard !filteredQuestions.isEmpty else { return nil }
        let idx = currentSelectedId.flatMap { id in filteredQuestions.firstIndex(where: { $0.id == id }) }
        return filteredQuestions[idx.map { min(max($0 + delta, 0), filteredQuestions.count - 1) } ?? 0]
    }

    static func buildParaphraseQuickClipDraft(
        pair: ParaphrasePair, sourceCandidateTexts: [String], evidenceQuote: String?,
        diagnosis: String, skill: Skill, sourceTest: String, sourceURL: String
    ) -> SelectionClipDraft? {
        guard let right = pair.source.nonEmptyReview else { return nil }
        let left = pair.question.trimmedReviewText
        let resolved: ReviewSentenceExtractor.Result = firstMatch(for: right, in: sourceCandidateTexts + [evidenceQuote ?? ""])
            ?? diagnosis.nonEmptyReview.flatMap { extractSentenceContaining(right, in: $0) }.flatMap {
                $0.contextSentence.count <= 240 ? $0 : nil
            } ?? {
                let fallback = left.isEmpty ? right : "\(left) → \(right)"
                let r = StudyClip.resolveHighlightRange(selectedText: right, contextSentence: fallback, start: 0, end: right.count)
                return .init(contextSentence: fallback, highlightStart: r.start, highlightEnd: r.end)
            }()
        return SelectionClipDraft(
            selectedText: right, contextSentence: resolved.contextSentence,
            highlightStart: resolved.highlightStart, highlightEnd: resolved.highlightEnd,
            note: "", meaning: left.isEmpty ? "" : "题干：\(left)",
            skill: skill, sourceTest: sourceTest, sourceURL: sourceURL,
            anchorX: 0, anchorY: 0, anchorWidth: 0, anchorHeight: 0, overlapsHighlight: false, pageHighlightCount: 0
        )
    }

    private static func firstMatch(for needle: String, in candidates: [String]) -> ReviewSentenceExtractor.Result? {
        for c in candidates { if let hit = extractSentenceContaining(needle, in: c) { return hit } }
        return nil
    }

    private static func extractSentenceContaining(_ needle: String, in rawText: String) -> ReviewSentenceExtractor.Result? {
        guard let trimmed = needle.nonEmptyReview, !rawText.isEmpty else { return nil }
        let normHaystack = ReviewSentenceExtractor.normalizeForMatching(rawText)
        guard let matchRange = normHaystack.range(
            of: ReviewSentenceExtractor.normalizeForMatching(trimmed), options: [.caseInsensitive, .diacriticInsensitive]
        ) else { return nil }
        let nsRange = NSRange(matchRange, in: normHaystack)
        guard nsRange.location != NSNotFound, nsRange.length > 0, NSMaxRange(nsRange) <= (rawText as NSString).length else { return nil }
        let ext = ReviewSentenceExtractor.extract(selectedRange: nsRange, in: rawText)
        guard !ext.contextSentence.isEmpty else { return nil }
        let r = StudyClip.resolveHighlightRange(
            selectedText: trimmed, contextSentence: ext.contextSentence, start: ext.highlightStart, end: ext.highlightEnd
        )
        return .init(contextSentence: ext.contextSentence, highlightStart: r.start, highlightEnd: r.end)
    }

    static func buildSourceHighlightState(
        activeBlockId: String?, anchor: EvidenceAnchor?, focusedQuoteOverride: String?, clippedTexts: [String]
    ) -> SourceTextHighlightState {
        SourceTextHighlightState(
            activeBlockId: activeBlockId,
            evidenceQuote: focusedQuoteOverride?.nonEmptyReview ?? anchor?.evidenceQuote.nonEmptyReview,
            secondaryQuotes: anchor?.secondaryQuotes ?? [],
            paraphraseSources: (anchor?.paraphrasePairs ?? []).compactMap(\.source.nonEmptyReview),
            playbackBlockId: nil, clippedTexts: clippedTexts
        )
    }
}

@MainActor
final class ObjectiveReviewMutationCoordinator {
    enum MutationKind: Sendable { case toggleGuessed, updateErrorType(String?) }

    private var pendingMutationTask: Task<Void, Never>?
    private var itemMutationGeneration: [Int64: UInt64] = [:]

    func resetGenerations() { itemMutationGeneration.removeAll(keepingCapacity: false) }

    func mutate(
        kind: MutationKind, item: QuestionItem, questions: [QuestionItem], targetLogId: Int64?,
        databaseManager: DatabaseManager, currentLogId: @escaping () -> Int64?,
        applyOptimistic: (Int, QuestionItem) -> Void, rollback: @escaping (Int64, QuestionItem) -> Void,
        onDataMutated: @escaping () -> Void, onShowNotice: ((String, Bool) -> Void)?
    ) {
        let itemId = item.id
        let existingIdx = questions.firstIndex(where: { $0.id == itemId })
        let previousItem = existingIdx.map { questions[$0] } ?? item
        let nextGen = (itemMutationGeneration[itemId] ?? 0) &+ 1
        itemMutationGeneration[itemId] = nextGen
        let nextGuessed = !previousItem.isGuessed
        let optimisticItem: QuestionItem
        let errorPrefix: String
        switch kind {
        case .toggleGuessed:
            optimisticItem = ReviewQuestionMutationHelper.applyingGuessedToggle(nextGuessed, to: previousItem)
            errorPrefix = "更新蒙对标记失败"
        case .updateErrorType(let errorType):
            optimisticItem = ReviewQuestionMutationHelper.applyingErrorType(errorType, to: previousItem)
            errorPrefix = "更新错因归类失败"
        }
        if let idx = existingIdx { applyOptimistic(idx, optimisticItem) }

        let prevTask = pendingMutationTask
        pendingMutationTask = Task { [weak self] in
            await prevTask?.value
            let err: String? = await Task.detached(priority: .userInitiated) {
                do {
                    switch kind {
                    case .toggleGuessed: try databaseManager.toggleQuestionGuessed(itemId: itemId, isGuessed: nextGuessed)
                    case .updateErrorType(let code): try databaseManager.updateQuestionErrorType(questionId: itemId, errorType: code)
                    }
                    return nil
                } catch { return error.localizedDescription }
            }.value
            if let err {
                if let self, currentLogId() == targetLogId, self.itemMutationGeneration[itemId] == nextGen {
                    rollback(itemId, previousItem)
                }
                onShowNotice?("\(errorPrefix)：\(err)", true)
            } else {
                onDataMutated()
            }
        }
    }
}

struct ObjectiveReviewAttemptShell<Model: ObjectiveAttemptModel, LeftPane: View>: View {
    let log: PracticeLog?
    let skill: Skill
    let databaseManager: DatabaseManager
    let hasDualPane: Bool
    let isActive: Bool
    @Binding var model: Model
    @Binding var state: ObjectiveReviewCoreState
    let activeSelectedQuestionId: Int64?
    var hasLocalAudio = false
    var activePartForTranscript = 0
    var isAudioReady = false
    let dataEpoch: UInt64
    let onBumpDataEpoch: () -> Void
    @Binding var onlyWrong: Bool
    @Binding var selectedErrorType: String?
    let hosts: ObjectiveReviewPaneControllers
    let refreshToken: Int
    let partFocusRequest: ReviewPartFocusRequest?
    var audioTimestampProvider: ((QuestionItem) -> Double?)? = nil
    let onLoad: (_ resetSelection: Bool, _ extraFlag: Bool) -> Void
    let onClearEmpty: () -> Void
    var onBeforeAppear: (() -> Void)? = nil
    var onDeactivate: (() -> Void)? = nil
    var onLogChanged: (() -> Void)? = nil
    let onKeyDown: (NSEvent) -> Bool
    let onApplyCaptureScrollToCards: () -> Void
    let onEnsureValidSelection: () -> Void
    let onPartFocusChanged: (ReviewPartFocusRequest?) -> Void
    let onSelectQuestion: (QuestionItem) -> Void
    let onSelectQuestionNumber: (Int) -> Void
    var onPlayAudio: ((QuestionItem) -> Void)? = nil
    let onTapParaphrase: ((QuestionItem, String) -> Void)?
    let paraphraseContextCandidatesProvider: ((QuestionItem) -> [String])?
    let onDataMutated: () -> Void
    let onClipSaved: (() -> Void)?
    let onShowNotice: ((String, Bool) -> Void)?
    let onShowTypedNotice: ((String, DSStatusPill.Kind) -> Void)?
    let leftPane: (PracticeLog, ReviewClipSaveContext) -> LeftPane

    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private var derivedListState: ObjectiveReviewDerivedListState {
        state.activeDerivedListState(for: model, onlyWrong: onlyWrong, selectedErrorType: selectedErrorType)
    }
    private var scrollSpaceName: String {
        skill == .listening ? "listeningReviewQuestionsViewport" : "readingReviewQuestionsViewport"
    }
    private var paraphraseSourceHeader: String { skill == .listening ? "原音同义替换" : "原文同义替换" }

    private func requestLoad(resetSelection: Bool, extraFlag: Bool) {
        if !isActive {
            if log == nil {
                onClearEmpty()
                state.pendingReload = nil
            } else { state.enqueuePendingReload(resetSelection: resetSelection, extraFlag: extraFlag) }
            return
        }
        state.pendingReload = nil
        onLoad(resetSelection, extraFlag)
    }

    private func makeClipSave(useTypedNotice: Bool) -> ReviewClipSaveContext {
        .standard(
            databaseManager: databaseManager, clipState: $state.clips, onClipSaved: onClipSaved, onDataChanged: onDataMutated,
            onShowNotice: useTypedNotice ? { msg, _ in emitNotice(msg, kind: .error) } : onShowNotice
        )
    }

    private func emitNotice(_ message: String, kind: DSStatusPill.Kind) {
        if let onShowTypedNotice { onShowTypedNotice(message, kind) } else { onShowNotice?(message, kind == .error) }
    }

    private func rebuildAndEnsureSelection() {
        onBumpDataEpoch()
        state.derivedListState = .compute(for: model, onlyWrong: onlyWrong, selectedErrorType: selectedErrorType)
        onEnsureValidSelection()
    }

    private func mutateQuestion(_ item: QuestionItem, kind: ObjectiveReviewMutationCoordinator.MutationKind) {
        let apply: (Int, QuestionItem) -> Void = { idx, updated in
            model.replaceQuestion(at: idx, with: updated)
            rebuildAndEnsureSelection()
        }
        hosts.mutationCoordinator.mutate(
            kind: kind, item: item, questions: model.questions, targetLogId: log?.id,
            databaseManager: databaseManager, currentLogId: { log?.id }, applyOptimistic: apply,
            rollback: { itemId, prev in
                if let idx = model.questions.firstIndex(where: { $0.id == itemId }) { apply(idx, prev) }
            },
            onDataMutated: onDataMutated, onShowNotice: onShowNotice
        )
    }

    var body: some View {
        Group {
            if let log {
                if model.logId != log.id {
                    if state.failedLogId == log.id {
                        DSEmptyState(
                            skill == .listening ? "加载听力复盘失败" : "加载阅读复盘失败", actionTitle: "重试"
                        ) { requestLoad(resetSelection: true, extraFlag: true) }
                    } else {
                        DSLoadingState().frame(maxWidth: .infinity, maxHeight: .infinity)
                    }
                } else if hasDualPane {
                    let leftVersion = ObjectiveLeftPaneVersion(
                        logId: log.id, testName: log.testName, sourceUrl: log.sourceUrl,
                        sourceDataEpoch: state.sourceDataEpoch, hasLocalAudio: hasLocalAudio,
                        activePart: activePartForTranscript, selectedQId: activeSelectedQuestionId,
                        focusedQuote: state.focusedQuoteOverride, scrollToken: state.scrollRequest?.token,
                        clipsVersion: state.clips.version
                    )
                    let rightVersion = ObjectiveRightPaneVersion(
                        logId: log.id, notes: log.notes, dataEpoch: dataEpoch, clipsVersion: state.clips.version,
                        onlyWrong: onlyWrong, errorType: selectedErrorType, selectedQId: state.selectedQuestionId,
                        activeSelectedQId: activeSelectedQuestionId, isAudioReady: isAudioReady,
                        scrollToQToken: state.scrollToQuestionToken, scrollToTopToken: state.scrollToCardsTopToken
                    )
                    ReviewSplitContainer(
                        minLeftWidth: 340, minRightWidth: 360, defaultRatio: DS.Layout.reviewSplitRatio,
                        ratioStorageKey: "ielts.review.splitRatio.\(skill == .listening ? "listening" : "reading")",
                        isActive: isActive, leftVersion: leftVersion, rightVersion: rightVersion
                    ) {
                        leftPane(log, makeClipSave(useTypedNotice: false))
                    } right: {
                        questionsColumn(for: log, maxContentWidth: nil)
                    }
                } else {
                    questionsColumn(for: log, maxContentWidth: DS.Layout.singleColumnMaxWidth)
                }
            } else {
                DSEmptyState("暂无记录")
            }
        }
        .background(DS.Color.canvas)
        .environment(\.isIntentRevealActive, isActive)
        .background(
            WindowKeyDownMonitor(isActive: isActive && log != nil, ignoreWhenTextInputFocused: true, handler: onKeyDown)
                .frame(width: 0, height: 0)
        )
        .sheet(item: $state.zoomedImage) { ReviewImagePreviewSheet(image: $0.image, title: $0.title) }
        .onReceive(NotificationCenter.default.publisher(for: Notification.Name("IELTSCaptureReviewScrollToCards"))) { notif in
            guard isActive else { return }
            if (notif.object as? Bool) ?? true {
                if !derivedListState.filteredQuestions.isEmpty { onApplyCaptureScrollToCards() }
                else { state.pendingCaptureScrollToCards = true }
            } else {
                state.pendingCaptureScrollToCards = false
                hosts.focusCoordinator.hoveredRowId = nil
                hosts.focusCoordinator.activeRowId = nil
            }
        }
        .onAppear {
            onBeforeAppear?()
            requestLoad(resetSelection: true, extraFlag: true)
        }
        .onChange(of: isActive) { _, active in
            if active {
                if let pending = state.pendingReload {
                    state.pendingReload = nil
                    onLoad(pending.resetSelection, pending.extraFlag)
                }
            } else {
                state.pendingCaptureScrollToCards = false
                if hosts.loadGate.isRunning {
                    hosts.loadGate.cancel()
                    let full = model.logId != log?.id
                    state.enqueuePendingReload(resetSelection: full, extraFlag: full)
                }
                onDeactivate?()
                hosts.dismissAllTransientOverlays()
            }
        }
        .onChange(of: log?.id) { _, _ in
            state.pendingCaptureScrollToCards = false
            state.failedLogId = nil
            state.clips.reset()
            hosts.dismissAllTransientOverlays()
            hosts.focusCoordinator.reset()
            onLogChanged?()
            requestLoad(resetSelection: true, extraFlag: true)
        }
        .onChange(of: refreshToken) { _, _ in requestLoad(resetSelection: false, extraFlag: false) }
        .onChange(of: onlyWrong) { _, _ in handleFilterChanged() }
        .onChange(of: selectedErrorType) { _, _ in handleFilterChanged() }
        .onChange(of: partFocusRequest) { _, next in onPartFocusChanged(next) }
    }

    private func handleFilterChanged() {
        hosts.dismissQuestionOverlays()
        rebuildAndEnsureSelection()
    }

    private func questionsColumn(for log: PracticeLog, maxContentWidth: CGFloat?) -> some View {
        ReviewClipPaneHost(
            coordinator: hosts.clips, pane: .question,
            clipTargetContext: ReviewClipTargetContext(skill: skill, sourceTest: log.testName, sourceURL: log.sourceUrl),
            clippedTexts: state.clips.texts, save: makeClipSave(useTypedNotice: true),
            contextSave: makeClipSave(useTypedNotice: false),
            beforePresent: { hosts.dismissSourceOverlays(onlyIfDraftActive: false) },
            onContextClearSelection: {
                hosts.questionClipController.dismiss()
                hosts.dismissSourceOverlays(onlyIfDraftActive: true)
            }
        ) { clipContext in
            GeometryReader { viewportProxy in
                let viewportH = viewportProxy.size.height.isFinite ? viewportProxy.size.height : 0
                let viewportW = viewportProxy.size.width.isFinite ? viewportProxy.size.width : 0
                let contentW = maxContentWidth.map { min($0, max(0, viewportW - DS.Space.pageInset * 2)) }
                    ?? max(0, viewportW - DS.Space.splitInset * 2)

                ScrollViewReader { proxy in
                    ScrollView(.vertical) {
                        VStack(spacing: 0) {
                            ReviewScrollActivitySentinel(coordinateSpaceName: scrollSpaceName, coordinator: hosts.focusCoordinator) {
                                hosts.questionClipController.dismiss()
                            }
                            let inner = questionsContent(for: log, viewportH: viewportH, contentW: contentW, clipContext: clipContext)
                            inner
                                .frame(minWidth: 0, maxWidth: maxContentWidth ?? .infinity, alignment: .leading)
                                .padding(maxContentWidth != nil ? DS.Space.pageInset : DS.Space.splitInset)
                                .frame(maxWidth: .infinity, alignment: maxContentWidth != nil ? .center : .leading)
                        }
                        .frame(maxWidth: .infinity, minHeight: max(0, viewportH), alignment: .top)
                        .background(
                            Color.clear.contentShape(Rectangle()).onTapGesture {
                                if hosts.hasActiveBlockingInput { hosts.dismissQuestionOverlays() }
                                hosts.dismissSourceOverlays(onlyIfDraftActive: true)
                            }
                        )
                    }
                    .coordinateSpace(name: scrollSpaceName)
                    .onChange(of: state.scrollToQuestionToken) { _, _ in
                        guard let targetId = state.selectedQuestionId else { return }
                        if reduceMotion { proxy.scrollTo("question-\(targetId)", anchor: .center) }
                        else { withAnimation(.easeOut(duration: 0.18)) { proxy.scrollTo("question-\(targetId)", anchor: .center) } }
                    }
                    .onChange(of: state.scrollToCardsTopToken) { _, _ in
                        if let id = state.selectedQuestionId { proxy.scrollTo("question-\(id)", anchor: UnitPoint(x: 0.5, y: 0.12)) }
                    }
                }
            }
        }
        .background(DS.Color.canvas)
    }

    private func questionsContent(
        for log: PracticeLog, viewportH: CGFloat, contentW: CGFloat, clipContext: ReviewQuestionClipContext
    ) -> some View {
        VStack(alignment: .leading, spacing: DS.Space.s6) {
            if let trimmedNotes = log.notes.nonEmptyReview {
                ClippableText(trimmedNotes, tone: .secondary, menuTitle: "笔记", clip: clipContext)
            }
            if derivedListState.filteredQuestions.isEmpty {
                emptyFilterState
            } else {
                LazyVStack(alignment: .leading, spacing: DS.Space.s12) {
                    ForEach(derivedListState.groupModels) { groupModel in
                        let scopedSelectedId = activeSelectedQuestionId.flatMap { groupModel.allGroupQuestionIds.contains($0) ? $0 : nil }
                        QuestionGroupSection(
                            displayOrderIndex: groupModel.orderIndex, partNumber: groupModel.partNumber,
                            skill: skill, showPartPrefix: model.multipleParts,
                            group: groupModel.group, allGroupQuestions: groupModel.allGroupQuestions,
                            visibleQuestions: groupModel.visibleQuestions, recoveryBundle: model.recoveryBundle,
                            groupImagePaths: groupModel.groupImagePaths, predecodedAnchorsByQId: model.anchorsByQId,
                            selectedQuestionId: scopedSelectedId, isAudioReady: isAudioReady, focusCoordinator: hosts.focusCoordinator,
                            scrollSpaceName: scrollSpaceName, viewportHeight: viewportH,
                            contentWidth: contentW, paraphraseSourceHeader: paraphraseSourceHeader,
                            dataEpoch: dataEpoch, clipContext: clipContext,
                            audioTimestampProvider: audioTimestampProvider,
                            onSelectQuestion: onSelectQuestion, onSelectQuestionNumber: onSelectQuestionNumber,
                            onToggleGuessed: { mutateQuestion($0, kind: .toggleGuessed) },
                            onUpdateErrorType: { item, newCode in
                                let activeFilter = selectedErrorType?.trimmedReviewText ?? ""
                                let nextCode = ReviewQuestionMutationHelper.applyingErrorType(newCode, to: item).effectiveErrorType
                                mutateQuestion(item, kind: .updateErrorType(newCode))
                                if !activeFilter.isEmpty && nextCode != activeFilter { emitNotice("已移出当前筛选", kind: .info) }
                            },
                            onPlayAudio: onPlayAudio, onTapParaphrase: onTapParaphrase,
                            onQuickClipParaphrase: { item, pair in
                                if let draft = ObjectiveReviewNavigation.buildParaphraseQuickClipDraft(
                                    pair: pair, sourceCandidateTexts: paraphraseContextCandidatesProvider?(item) ?? [],
                                    evidenceQuote: model.anchorsByQId[item.id]?.evidenceQuote, diagnosis: item.agyDiagnosis,
                                    skill: skill, sourceTest: log.testName, sourceURL: log.sourceUrl
                                ) {
                                    hosts.dismissSourceOverlays(onlyIfDraftActive: false)
                                    hosts.clips.saveDraft(draft, in: .question, save: makeClipSave(useTypedNotice: true))
                                }
                            },
                            onPreviewImage: { state.zoomedImage = ReviewZoomedImageItem(image: $0, title: $1) }
                        )
                        .equatable()
                    }
                }
                .reviewLeadingFill()
            }
        }
    }

    @ViewBuilder
    private var emptyFilterState: some View {
        let hasErrorFilter = selectedErrorType?.isEmpty == false
        if (onlyWrong || hasErrorFilter) && !model.questions.isEmpty {
            DSEmptyState(onlyWrong ? "无错题" : "无匹配题", actionTitle: "显示全部") {
                onlyWrong = false
                selectedErrorType = nil
            }
        } else {
            DSEmptyState("暂无题目")
        }
    }
}

struct ObjectiveReviewSourceClipHost: View {
    let skill: Skill
    let log: PracticeLog
    let title: String?
    let topContentInset: CGFloat
    let blocks: [SourceTextBlock]
    let highlightState: SourceTextHighlightState
    let scrollRequest: SourceTextScrollRequest?
    let hosts: ObjectiveReviewPaneControllers
    let clipSave: ReviewClipSaveContext
    var onTapTimestamp: ((Double) -> Void)? = nil
    let onTapBlock: (String) -> Void

    var body: some View {
        ReviewClipPaneHost(
            coordinator: hosts.clips, pane: .source,
            clipTargetContext: ReviewClipTargetContext(skill: skill, sourceTest: log.testName, sourceURL: log.sourceUrl),
            save: clipSave,
            onLookUp: { draft in
                hosts.surfaceController.lookUpCurrentSelection(fallbackText: draft.selectedText)
                return true
            },
            onClearSelection: { hosts.surfaceController.clearSelection() }
        ) {
            SourceTextSurface(
                title: title, blocks: blocks, highlightState: highlightState, scrollRequest: scrollRequest,
                controller: hosts.surfaceController, topContentInset: topContentInset, onTapTimestamp: onTapTimestamp,
                onSelectionChanged: { selection in
                    if let selection {
                        hosts.dismissQuestionOverlays()
                        hosts.sourceClipController.present(
                            selection.toSelectionClipDraft(skill: skill, sourceTest: log.testName, sourceURL: log.sourceUrl)
                        )
                    } else { hosts.sourceClipController.dismiss() }
                },
                onQuickClipShortcut: {
                    hosts.dismissQuestionOverlays()
                    hosts.clips.quickSaveSelection(
                        in: .source, payload: $0, skill: skill, sourceTest: log.testName, sourceURL: log.sourceUrl,
                        save: clipSave, clearSelection: { hosts.surfaceController.clearSelection() }
                    )
                },
                onTapBlock: onTapBlock
            )
        }
    }
}
