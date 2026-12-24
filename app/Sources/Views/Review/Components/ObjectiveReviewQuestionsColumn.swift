import AppKit
import IELTSData
import SwiftUI

@MainActor
final class ObjectiveReviewActionBox {
    var onSelectQuestion: (QuestionItem) -> Void = { _ in }
    var onSelectQuestionNumber: (Int) -> Void = { _ in }
    var onToggleGuessed: (QuestionItem, String) -> Void = { _, _ in }
    var onUpdateErrorType: (QuestionItem, String?) -> Void = { _, _ in }
    var onPlayAudio: ((QuestionItem) -> Void)?
    var onTapParaphrase: ((QuestionItem, String) -> Void)?
    var onQuickClipParaphrase: (QuestionItem, ParaphrasePair) -> Void = { _, _ in }
    var onPreviewImage: (NSImage, String) -> Void = { _, _ in }

    func update(
        onSelectQuestion: @escaping (QuestionItem) -> Void,
        onSelectQuestionNumber: @escaping (Int) -> Void,
        onToggleGuessed: @escaping (QuestionItem, String) -> Void,
        onUpdateErrorType: @escaping (QuestionItem, String?) -> Void,
        onPlayAudio: ((QuestionItem) -> Void)?,
        onTapParaphrase: ((QuestionItem, String) -> Void)?,
        onQuickClipParaphrase: @escaping (QuestionItem, ParaphrasePair) -> Void,
        onPreviewImage: @escaping (NSImage, String) -> Void
    ) {
        self.onSelectQuestion = onSelectQuestion
        self.onSelectQuestionNumber = onSelectQuestionNumber
        self.onToggleGuessed = onToggleGuessed
        self.onUpdateErrorType = onUpdateErrorType
        self.onPlayAudio = onPlayAudio
        self.onTapParaphrase = onTapParaphrase
        self.onQuickClipParaphrase = onQuickClipParaphrase
        self.onPreviewImage = onPreviewImage
    }

    func clear() {
        onSelectQuestion = { _ in }
        onSelectQuestionNumber = { _ in }
        onToggleGuessed = { _, _ in }
        onUpdateErrorType = { _, _ in }
        onPlayAudio = nil
        onTapParaphrase = nil
        onQuickClipParaphrase = { _, _ in }
        onPreviewImage = { _, _ in }
    }
}

struct ObjectiveReviewColumnContext: Equatable {
    let skill: Skill
    let isAudioReady: Bool
    let focusCoordinator: ScrollReadingFocusCoordinator
    let scrollSpaceName: String
    let viewportHeight: CGFloat
    let clipContext: ReviewQuestionClipContext
    let actions: ObjectiveReviewActionBox
    let hasPlayAudio: Bool
    let hasTapParaphrase: Bool

    @MainActor var onSelectQuestion: (QuestionItem) -> Void { { actions.onSelectQuestion($0) } }
    @MainActor var onSelectQuestionNumber: (Int) -> Void { { actions.onSelectQuestionNumber($0) } }
    @MainActor var onToggleGuessed: (QuestionItem) -> Void { { actions.onToggleGuessed($0, "header_button") } }
    @MainActor func toggleGuessed(_ item: QuestionItem, trigger: String) { actions.onToggleGuessed(item, trigger) }
    @MainActor var onUpdateErrorType: (QuestionItem, String?) -> Void { { actions.onUpdateErrorType($0, $1) } }
    @MainActor var onPlayAudio: ((QuestionItem) -> Void)? { hasPlayAudio ? { actions.onPlayAudio?($0) } : nil }
    @MainActor var onTapParaphrase: ((QuestionItem, String) -> Void)? { hasTapParaphrase ? { actions.onTapParaphrase?($0, $1) } : nil }
    @MainActor var onQuickClipParaphrase: (QuestionItem, ParaphrasePair) -> Void { { actions.onQuickClipParaphrase($0, $1) } }
    @MainActor var onPreviewImage: (NSImage, String) -> Void { { actions.onPreviewImage($0, $1) } }

    func isCardContentEqual(to other: Self) -> Bool {
        skill == other.skill && isAudioReady == other.isAudioReady
            && clipContext.isStructurallyEqual(to: other.clipContext)
            && actions === other.actions
            && hasPlayAudio == other.hasPlayAudio
            && hasTapParaphrase == other.hasTapParaphrase
    }

    static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.isCardContentEqual(to: rhs) && lhs.focusCoordinator === rhs.focusCoordinator
            && lhs.scrollSpaceName == rhs.scrollSpaceName && lhs.viewportHeight == rhs.viewportHeight
    }
}

struct ObjectiveReviewGroupRenderModel: Identifiable, Equatable {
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
        var models: [ObjectiveReviewGroupRenderModel] = []
        models.reserveCapacity(model.recoveryBundle.groups.count + (idx.ungroupedAllQuestions.isEmpty ? 0 : 1))
        func append(_ group: QuestionGroup, _ all: [QuestionItem], _ images: [String] = []) {
            let visible = all.filter { filteredIds.contains($0.id) }
            guard !visible.isEmpty else { return }
            models.append(.init(
                orderIndex: models.count, partNumber: all.first?.part ?? 1, group: group,
                allGroupQuestions: all, allGroupQuestionIds: Set(all.map(\.id)),
                visibleQuestions: visible, groupImagePaths: ObjectiveReviewNavigation.collectUniqueTexts([images])
            ))
        }
        for g in model.recoveryBundle.groups {
            append(g, idx.groupAllQuestionsByIndex[g.groupIndex] ?? [], model.groupImagePathsByIndex[g.groupIndex] ?? [])
        }
        if let first = idx.ungroupedAllQuestions.first {
            let fallback = QuestionGroup(
                groupIndex: (model.recoveryBundle.groups.map(\.groupIndex).max() ?? 0) + 1,
                qStart: first.qNum, qEnd: idx.ungroupedAllQuestions.last?.qNum ?? first.qNum, questionType: first.questionType
            )
            append(fallback, idx.ungroupedAllQuestions)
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
    let dataEpoch: UInt64
    let onlyWrong: Bool
    let errorType: String?
    let hasLocalAudio: Bool
    let activePart: Int
    let selectedQId: Int64?
    let focusedQuote: String?
    let scrollToken: UUID?
    let clipsVersion: UInt64
}

private struct ObjectiveRightPaneVersion: Hashable {
    let logId: Int64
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
        errorPrefix: String, onShowNotice: ((String, DSStatusPill.Kind) -> Void)?,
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
                resetSelectionState(to: derivedListState.filteredQuestions.first?.id)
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
            onShowNotice?("\(errorPrefix)：\(error.localizedDescription)", .error)
        }
    }

    private mutating func resetSelectionState(to questionId: Int64?, quoteOverride: String? = nil) {
        selectedQuestionId = questionId
        focusedQuoteOverride = quoteOverride
    }

    mutating func clearEmpty() {
        derivedListState = .empty
        selectedQuestionId = nil
    }

    mutating func ensureValidSelection(in filteredQuestions: [QuestionItem]) {
        if let current = selectedQuestionId, filteredQuestions.contains(where: { $0.id == current }) { return }
        resetSelectionState(to: filteredQuestions.first?.id)
    }

    mutating func handleTapBlock(matchingQuestion match: QuestionItem?, hosts: ObjectiveReviewPaneControllers) {
        hosts.dismissQuestionOverlays()
        guard let match else { return }
        resetSelectionState(to: match.id)
        scrollToQuestionToken = UUID()
    }

    mutating func resetForDisappear(hosts: ObjectiveReviewPaneControllers) {
        hosts.loadGate.cancel()
        hosts.dismissAllTransientOverlays()
        hosts.focusCoordinator.reset()
        hosts.actionBox.clear()
        hosts.surfaceController.clearActions()
        hosts.lastReportedFilterEdgeKey = nil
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
        resetSelectionState(to: item.id, quoteOverride: quoteOverride)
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
    let actionBox = ObjectiveReviewActionBox()
    var lastReportedFilterEdgeKey: String?
    let clips = ReviewMultiPaneClipCoordinator<Pane>(paneBoxes: [
        (.source, SelectionClipHostBox()), (.question, SelectionClipHostBox()),
    ])

    var sourceClipController: SelectionClipHostController { clips.clipController(for: .source) }
    var questionClipController: SelectionClipHostController { clips.clipController(for: .question) }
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
        let clips: [String]
        do {
            let primaryClips = try db.fetchStudyClips(mastered: .all, filter: .source(skill: skill, sourceTest: log.testName))
                .clips.map(\.selectedText)
            let canonicalTitle = ReviewRecordHierarchy.objectiveDisplayTitle(for: log)
            if !canonicalTitle.isEmpty && canonicalTitle != log.testName {
                let canonicalClips = try db.fetchStudyClips(mastered: .all, filter: .source(skill: skill, sourceTest: canonicalTitle))
                    .clips.map(\.selectedText)
                clips = collectUniqueTexts([primaryClips, canonicalClips])
            } else {
                clips = primaryClips
            }
        } catch {
            let detail = ObsSanitizer.sanitizeText(error.localizedDescription, maxLength: 256)
            ObsLog.ui.warning(
                "Objective review failed to fetch study clips (skill=\(skill.rawValue, privacy: .public), log_id=\(log.id)): \(detail, privacy: .public)"
            )
            clips = []
        }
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

    private static func resolvedResult(
        selected: String, context: String, start: Int, end: Int
    ) -> ReviewSentenceExtractor.Result {
        let r = StudyClip.resolveHighlightRange(selectedText: selected, contextSentence: context, start: start, end: end)
        return .init(contextSentence: context, highlightStart: r.start, highlightEnd: r.end)
    }

    static func buildParaphraseQuickClipDraft(
        pair: ParaphrasePair, sourceCandidateTexts: [String], evidenceQuote: String?,
        diagnosis: String, skill: Skill, sourceTest: String, sourceURL: String
    ) -> SelectionClipDraft? {
        guard let right = pair.source.dsNonEmpty else { return nil }
        let left = pair.question.dsTrimmed
        let resolved = (sourceCandidateTexts + [evidenceQuote ?? ""])
            .lazy.compactMap { extractSentenceContaining(right, in: $0) }.first
            ?? diagnosis.dsNonEmpty.flatMap { extractSentenceContaining(right, in: $0) }
                .flatMap { $0.contextSentence.count <= 240 ? $0 : nil }
            ?? resolvedResult(selected: right, context: left.isEmpty ? right : "\(left) → \(right)", start: 0, end: right.count)
        return SelectionClipDraft(
            selectedText: right, contextSentence: resolved.contextSentence,
            highlightStart: resolved.highlightStart, highlightEnd: resolved.highlightEnd,
            note: "", meaning: left.isEmpty ? "" : "题干：\(left)",
            skill: skill, sourceTest: sourceTest, sourceURL: sourceURL,
            anchorX: 0, anchorY: 0, anchorWidth: 0, anchorHeight: 0, overlapsHighlight: false, pageHighlightCount: 0
        )
    }

    private static func extractSentenceContaining(_ needle: String, in rawText: String) -> ReviewSentenceExtractor.Result? {
        guard let trimmed = needle.dsNonEmpty, !rawText.isEmpty else { return nil }
        let normHaystack = ReviewSentenceExtractor.normalizeForMatching(rawText)
        guard let matchRange = normHaystack.range(
            of: ReviewSentenceExtractor.normalizeForMatching(trimmed), options: [.caseInsensitive, .diacriticInsensitive]
        ) else { return nil }
        let nsRange = NSRange(matchRange, in: normHaystack)
        guard nsRange.location != NSNotFound, nsRange.length > 0, NSMaxRange(nsRange) <= (rawText as NSString).length else { return nil }
        let ext = ReviewSentenceExtractor.extract(selectedRange: nsRange, in: rawText)
        guard !ext.contextSentence.isEmpty else { return nil }
        return resolvedResult(selected: trimmed, context: ext.contextSentence, start: ext.highlightStart, end: ext.highlightEnd)
    }

    static func buildSourceHighlightState(
        activeBlockId: String?, anchor: EvidenceAnchor?, focusedQuoteOverride: String?, clippedTexts: [String]
    ) -> SourceTextHighlightState {
        SourceTextHighlightState(
            activeBlockId: activeBlockId,
            evidenceQuote: focusedQuoteOverride?.dsNonEmpty ?? anchor?.evidenceQuote.dsNonEmpty,
            secondaryQuotes: anchor?.secondaryQuotes ?? [],
            paraphraseSources: (anchor?.paraphrasePairs ?? []).compactMap(\.source.dsNonEmpty),
            clippedTexts: clippedTexts
        )
    }

    @MainActor
    static func nextQuestionForKeyEvent(
        _ event: NSEvent, in filteredQuestions: [QuestionItem], selectedId: Int64?
    ) -> QuestionItem? {
        let prefs = WorkbenchPreferencesStore.shared
        let delta = prefs.matches(.nextItem, event: event) ? 1 : (prefs.matches(.previousItem, event: event) ? -1 : 0)
        guard delta != 0 else { return nil }
        return nextSelectedQuestion(in: filteredQuestions, currentSelectedId: selectedId, delta: delta)
    }

    static func captureTargetQuestion(in filteredQuestions: [QuestionItem]) -> QuestionItem? {
        filteredQuestions.first(where: { !$0.isCorrect }) ?? filteredQuestions.first
    }

    static func questionClickMeta(skill: Skill, item: QuestionItem, trigger: String) -> [String: String] {
        [
            "skill": skill.rawValue, "log_id": "\(item.logId)", "q_num": "\(item.qNum)",
            "part": "\(item.part)", "is_correct": item.isCorrect ? "1" : "0", "trigger": trigger,
        ]
    }

    static func partSwitchMeta(skill: Skill, logId: Int64, fromPart: Int, toPart: Int, trigger: String) -> [String: String] {
        [
            "skill": skill.rawValue, "log_id": "\(logId)",
            "from_part": "\(fromPart)", "to_part": "\(toPart)", "trigger": trigger,
        ]
    }
}

@MainActor
final class ObjectiveReviewMutationCoordinator {
    enum MutationKind: Sendable { case toggleGuessed, updateErrorType(String?) }

    private enum FieldKind: Hashable { case guessed, errorType }
    private struct FieldKey: Hashable {
        let itemId: Int64
        let field: FieldKind
    }

    private var pendingMutationTask: Task<Void, Never>?
    private var fieldGenerations: [FieldKey: UInt64] = [:]

    func resetGenerations() { fieldGenerations.removeAll(keepingCapacity: false) }

    func mutate(
        kind: MutationKind, skill: Skill, item: QuestionItem, questions: [QuestionItem], targetLogId: Int64?,
        databaseManager: DatabaseManager, observabilityRecorder: ObservabilityRecorder? = nil,
        trigger: String = "header_button",
        currentLogId: @escaping () -> Int64?,
        apply: @escaping (Int64, (QuestionItem) -> QuestionItem) -> Void,
        onDataMutated: @escaping () -> Void, onShowNotice: ((String, DSStatusPill.Kind) -> Void)?
    ) {
        let itemId = item.id
        let previousItem = questions.first { $0.id == itemId } ?? item
        let previousGuessed = previousItem.isGuessed
        let previousErrorType = previousItem.effectiveErrorType
        let field: FieldKind = switch kind {
        case .toggleGuessed: .guessed
        case .updateErrorType: .errorType
        }
        let fieldKey = FieldKey(itemId: itemId, field: field)
        let nextGen = (fieldGenerations[fieldKey] ?? 0) &+ 1
        fieldGenerations[fieldKey] = nextGen
        let errorTypeKey = FieldKey(itemId: itemId, field: .errorType)
        let errorTypeGenAtStart = fieldGenerations[errorTypeKey] ?? 0
        let startNs = RuntimePerfSampler.monotonicUptimeNanoseconds()
        let actionName: String = switch kind {
        case .toggleGuessed: "toggle_guessed"
        case .updateErrorType: "update_error_type"
        }
        let nextGuessed = !previousItem.isGuessed
        let (optimisticItem, errorPrefix): (QuestionItem, String) = switch kind {
        case .toggleGuessed: (ReviewQuestionMutationHelper.applyingGuessedToggle(nextGuessed, to: previousItem), "更新蒙对标记失败")
        case .updateErrorType(let code): (ReviewQuestionMutationHelper.applyingErrorType(code, to: previousItem), "更新错因归类失败")
        }
        apply(itemId) { _ in optimisticItem }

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
            let elapsedMs = Double(RuntimePerfSampler.monotonicUptimeNanoseconds() &- startNs) / 1_000_000.0
            let extraMeta: [String: String] = [
                "skill": skill.rawValue, "log_id": "\(targetLogId ?? item.logId)",
                "q_num": "\(item.qNum)", "trigger": trigger,
            ]
            if let err {
                let didRollback = self.map { currentLogId() == targetLogId && $0.fieldGenerations[fieldKey] == nextGen } ?? false
                if let self, didRollback {
                    let revertAgyForGuessed = (self.fieldGenerations[errorTypeKey] ?? 0) == errorTypeGenAtStart
                    apply(itemId) { current in
                        switch kind {
                        case .toggleGuessed:
                            ReviewQuestionMutationHelper.revertingGuessed(
                                from: previousItem, into: current, revertAgyErrorType: revertAgyForGuessed
                            )
                        case .updateErrorType:
                            ReviewQuestionMutationHelper.revertingErrorType(from: previousItem, into: current)
                        }
                    }
                }
                observabilityRecorder?.recordOptimisticUpdate(
                    action: actionName, entityType: "question", entityId: "\(itemId)",
                    outcome: didRollback ? .rolledBack : .superseded,
                    durationMs: elapsedMs, errorCategory: .database, errorMessage: err, extra: extraMeta
                )
                onShowNotice?("\(errorPrefix)：\(err)", .error)
            } else {
                let outcome: ObsOptimisticOutcome = (self?.fieldGenerations[fieldKey] == nextGen) ? .committed : .superseded
                observabilityRecorder?.recordOptimisticUpdate(
                    action: actionName, entityType: "question", entityId: "\(itemId)",
                    outcome: outcome, durationMs: elapsedMs, extra: extraMeta
                )
                let surface = "review.\(skill.rawValue)"
                switch kind {
                case .toggleGuessed:
                    observabilityRecorder?.recordUIEvent(
                        type: .reviewAction, entityType: "question", entityId: "\(itemId)",
                        meta: [
                            "skill": skill.rawValue, "log_id": "\(targetLogId ?? item.logId)",
                            "q_num": "\(item.qNum)", "action": "toggle_guessed",
                            "is_guessed": nextGuessed ? "1" : "0",
                            "previous_is_guessed": previousGuessed ? "1" : "0",
                            "trigger": trigger,
                        ],
                        surface: surface, controlId: "question_toggle_guessed"
                    )
                    observabilityRecorder?.recordInputEvent(
                        surface: surface, fieldName: "is_guessed", action: "toggle",
                        contentText: nextGuessed ? "1" : "0",
                        previousText: previousGuessed ? "1" : "0",
                        entityType: "question", entityId: "\(itemId)",
                        trigger: trigger, outcome: outcome.rawValue, meta: extraMeta
                    )
                case .updateErrorType(let code):
                    let nextErrorType = code?.dsTrimmed ?? ""
                    observabilityRecorder?.recordUIEvent(
                        type: .reviewAction, entityType: "question", entityId: "\(itemId)",
                        meta: [
                            "skill": skill.rawValue, "log_id": "\(targetLogId ?? item.logId)",
                            "q_num": "\(item.qNum)", "action": "update_error_type",
                            "error_type": nextErrorType,
                            "previous_error_type": previousErrorType,
                            "trigger": trigger,
                        ],
                        surface: surface, controlId: "question_update_error_type"
                    )
                    observabilityRecorder?.recordInputEvent(
                        surface: surface, fieldName: "error_type", action: "change",
                        contentText: nextErrorType,
                        previousText: previousErrorType,
                        entityType: "question", entityId: "\(itemId)",
                        trigger: trigger, outcome: outcome.rawValue, meta: extraMeta
                    )
                }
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
    var observabilityRecorder: ObservabilityRecorder? = nil
    var audioTimestampProvider: ((QuestionItem) -> Double?)? = nil
    let onLoad: (_ resetSelection: Bool, _ extraFlag: Bool) -> Void
    let onClearEmpty: () -> Void
    var onBeforeAppear: (() -> Void)? = nil
    var onDeactivate: (() -> Void)? = nil
    var onLogChanged: (() -> Void)? = nil
    let onKeyDown: (NSEvent) -> Bool
    let onApplyCaptureScrollToCards: () -> Void
    let onPartFocusChanged: (ReviewPartFocusRequest?) -> Void
    let onSelectQuestion: (QuestionItem) -> Void
    let onSelectQuestionNumber: (Int) -> Void
    var onPlayAudio: ((QuestionItem) -> Void)? = nil
    let onTapParaphrase: ((QuestionItem, String) -> Void)?
    let paraphraseContextCandidatesProvider: ((QuestionItem) -> [String])?
    let onDataMutated: () -> Void
    let onClipSaved: (() -> Void)?
    var onClipRemoved: (() -> Void)? = nil
    let onShowNotice: ((String, DSStatusPill.Kind) -> Void)?
    let leftPane: (PracticeLog, ReviewClipSaveContext) -> LeftPane

    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private var derivedListState: ObjectiveReviewDerivedListState {
        state.activeDerivedListState(for: model, onlyWrong: onlyWrong, selectedErrorType: selectedErrorType)
    }
    private var scrollSpaceName: String {
        skill == .listening ? "listeningReviewQuestionsViewport" : "readingReviewQuestionsViewport"
    }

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

    private var clipSave: ReviewClipSaveContext {
        .standard(
            databaseManager: databaseManager, clipState: $state.clips,
            deleteScope: .source(skill: skill, sourceTest: log?.testName ?? ""),
            observabilityRecorder: observabilityRecorder,
            onClipSaved: onClipSaved, onClipRemoved: onClipRemoved,
            onDataChanged: onDataMutated, onShowNotice: onShowNotice
        )
    }

    private func reportFilterEdgeStateIfNeeded() {
        let current = state.derivedListState
        guard current.filteredQuestions.isEmpty, !model.questions.isEmpty else {
            hosts.lastReportedFilterEdgeKey = nil
            return
        }
        let logId = log?.id ?? 0
        let activeErrorCode = selectedErrorType?.dsTrimmed ?? ""
        let hasErrorFilter = !activeErrorCode.isEmpty
        guard onlyWrong || hasErrorFilter else {
            hosts.lastReportedFilterEdgeKey = nil
            return
        }
        let edgeKey = "\(logId):\(onlyWrong ? 1 : 0):\(activeErrorCode)"
        guard hosts.lastReportedFilterEdgeKey != edgeKey else { return }
        hosts.lastReportedFilterEdgeKey = edgeKey
        if hasErrorFilter {
            observabilityRecorder?.recordEdgeState(
                kind: .emptyFilter, screen: "review.\(skill.rawValue)", detail: "error_type_empty",
                extra: ["skill": skill.rawValue, "error_type": activeErrorCode, "log_id": "\(logId)"]
            )
        } else {
            observabilityRecorder?.recordEdgeState(
                kind: .zeroPendingReview, screen: "review.\(skill.rawValue)", detail: "all_correct_zero_mistakes",
                extra: ["skill": skill.rawValue, "log_id": "\(logId)"]
            )
        }
    }

    private func rebuildAndEnsureSelection() {
        onBumpDataEpoch()
        state.derivedListState = .compute(for: model, onlyWrong: onlyWrong, selectedErrorType: selectedErrorType)
        state.ensureValidSelection(in: state.derivedListState.filteredQuestions)
        reportFilterEdgeStateIfNeeded()
    }

    private func mutateQuestion(
        _ item: QuestionItem,
        kind: ObjectiveReviewMutationCoordinator.MutationKind,
        trigger: String
    ) {
        hosts.mutationCoordinator.mutate(
            kind: kind, skill: skill, item: item, questions: model.questions, targetLogId: log?.id,
            databaseManager: databaseManager, observabilityRecorder: observabilityRecorder,
            trigger: trigger, currentLogId: { log?.id },
            apply: { itemId, transform in
                guard let idx = model.questions.firstIndex(where: { $0.id == itemId }) else { return }
                model.replaceQuestion(at: idx, with: transform(model.questions[idx]))
                rebuildAndEnsureSelection()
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
                        ) {
                            observabilityRecorder?.recordRecovery(
                                category: .database, source: "review_attempt", action: .retry,
                                operation: "retry_review_attempt_load", code: "attempt_load_failed",
                                message: "retry_\(skill.rawValue)",
                                extra: ["skill": skill.rawValue, "log_id": "\(log.id)"]
                            )
                            requestLoad(resetSelection: true, extraFlag: true)
                        }
                    } else {
                        DSLoadingState().frame(maxWidth: .infinity, maxHeight: .infinity)
                    }
                } else if hasDualPane {
                    let leftVersion = ObjectiveLeftPaneVersion(
                        logId: log.id, testName: log.testName, sourceUrl: log.sourceUrl,
                        sourceDataEpoch: state.sourceDataEpoch, dataEpoch: dataEpoch,
                        onlyWrong: onlyWrong, errorType: selectedErrorType, hasLocalAudio: hasLocalAudio,
                        activePart: activePartForTranscript, selectedQId: activeSelectedQuestionId,
                        focusedQuote: state.focusedQuoteOverride, scrollToken: state.scrollRequest?.token,
                        clipsVersion: state.clips.version
                    )
                    let rightVersion = ObjectiveRightPaneVersion(
                        logId: log.id, dataEpoch: dataEpoch, clipsVersion: state.clips.version,
                        onlyWrong: onlyWrong, errorType: selectedErrorType, selectedQId: state.selectedQuestionId,
                        activeSelectedQId: activeSelectedQuestionId, isAudioReady: isAudioReady,
                        scrollToQToken: state.scrollToQuestionToken, scrollToTopToken: state.scrollToCardsTopToken
                    )
                    ReviewSplitContainer(
                        minLeftWidth: 340, minRightWidth: 360, defaultRatio: DS.Layout.reviewSplitRatio,
                        ratioStorageKey: "ielts.review.splitRatio.\(skill == .listening ? "listening" : "reading")",
                        isActive: isActive, leftVersion: leftVersion, rightVersion: rightVersion
                    ) {
                        leftPane(log, clipSave)
                    } right: {
                        questionsColumn(for: log, maxContentWidth: nil)
                    }
                } else {
                    questionsColumn(for: log, maxContentWidth: DS.Layout.singleColumnMaxWidth)
                }
            } else {
                DSEmptyState(skill == .listening ? "暂无听力复盘记录，完成刷题交卷后将自动同步" : "暂无阅读复盘记录，完成刷题交卷后将自动同步")
            }
        }
        .background(DS.Color.canvas)
        .environment(\.isIntentRevealActive, isActive)
        .background(
            WindowKeyDownMonitor(isActive: isActive && log != nil, ignoreWhenTextInputFocused: true) { event in
                MainActor.assumeIsolated {
                    if WorkbenchPreferencesStore.shared.matchesCancel(event, isTextInputFocused: false),
                       hosts.hasActiveBlockingInput || hosts.sourceClipController.activeDraft != nil {
                        WindowKeyDownMonitor.recordHandledShortcut(
                            actionId: "clear_selection",
                            surface: "review.\(skill.rawValue)",
                            event: event,
                            meta: log.map { ["log_id": "\($0.id)"] }
                        )
                        hosts.dismissAllTransientOverlays()
                        return true
                    }
                    return onKeyDown(event)
                }
            }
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
        .onChange(of: dataEpoch) { _, _ in reportFilterEdgeStateIfNeeded() }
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
            clippedTexts: state.clips.texts, save: clipSave,
            beforePresent: { hosts.dismissSourceOverlays(onlyIfDraftActive: false) },
            onContextClearSelection: {
                hosts.questionClipController.dismiss()
                hosts.dismissSourceOverlays(onlyIfDraftActive: true)
            }
        ) { clipContext in
            GeometryReader { viewportProxy in
                let viewportH = viewportProxy.size.height.isFinite ? viewportProxy.size.height : 0

                ScrollViewReader { proxy in
                    ScrollView(.vertical) {
                        VStack(spacing: 0) {
                            ReviewScrollActivitySentinel(coordinateSpaceName: scrollSpaceName, coordinator: hosts.focusCoordinator) {
                                hosts.questionClipController.dismiss()
                            }
                            questionsContent(for: log, viewportH: viewportH, clipContext: clipContext)
                                .frame(minWidth: 0, maxWidth: maxContentWidth ?? .infinity, alignment: .leading)
                                .padding(maxContentWidth != nil ? DS.Space.pageInset : DS.Space.splitInset)
                                .frame(maxWidth: .infinity, alignment: maxContentWidth != nil ? .center : .leading)
                        }
                        .frame(maxWidth: .infinity, minHeight: max(0, viewportH), alignment: .top)
                        .background(
                            Color.clear.contentShape(Rectangle()).obsTap(
                                controlId: "review_questions_clear_selection",
                                surface: "review.\(skill.rawValue)",
                                meta: ["log_id": "\(log.id)"]
                            ) {
                                if hosts.hasActiveBlockingInput { hosts.dismissQuestionOverlays() }
                                hosts.dismissSourceOverlays(onlyIfDraftActive: true)
                            }
                        )
                    }
                    .coordinateSpace(name: scrollSpaceName)
                    .onChange(of: state.scrollToQuestionToken) { _, _ in
                        guard let targetId = state.selectedQuestionId else { return }
                        dsWithMotion(reduceMotion: reduceMotion, duration: 0.18) {
                            proxy.scrollTo("question-\(targetId)", anchor: .center)
                        }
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
        for log: PracticeLog, viewportH: CGFloat, clipContext: ReviewQuestionClipContext
    ) -> some View {
        let quantizedViewportH = viewportH.isFinite ? (viewportH / 4.0).rounded() * 4.0 : 0
        hosts.actionBox.update(
            onSelectQuestion: onSelectQuestion, onSelectQuestionNumber: onSelectQuestionNumber,
            onToggleGuessed: { item, trigger in mutateQuestion(item, kind: .toggleGuessed, trigger: trigger) },
            onUpdateErrorType: { item, newCode in
                let activeFilter = selectedErrorType?.dsTrimmed ?? ""
                let nextCode = ReviewQuestionMutationHelper.applyingErrorType(newCode, to: item).effectiveErrorType
                mutateQuestion(item, kind: .updateErrorType(newCode), trigger: "error_type_menu")
                if !activeFilter.isEmpty && nextCode != activeFilter { onShowNotice?("已移出当前筛选", .info) }
            },
            onPlayAudio: onPlayAudio, onTapParaphrase: onTapParaphrase,
            onQuickClipParaphrase: { item, pair in
                if let draft = ObjectiveReviewNavigation.buildParaphraseQuickClipDraft(
                    pair: pair, sourceCandidateTexts: paraphraseContextCandidatesProvider?(item) ?? [],
                    evidenceQuote: model.anchorsByQId[item.id]?.evidenceQuote, diagnosis: item.agyDiagnosis,
                    skill: skill, sourceTest: log.testName, sourceURL: log.sourceUrl
                ) {
                    hosts.dismissSourceOverlays(onlyIfDraftActive: false)
                    hosts.clips.toggleDraft(draft, in: .question, save: clipSave, trigger: "paraphrase")
                }
            },
            onPreviewImage: { state.zoomedImage = ReviewZoomedImageItem(image: $0, title: $1) }
        )
        let columnContext = ObjectiveReviewColumnContext(
            skill: skill, isAudioReady: isAudioReady, focusCoordinator: hosts.focusCoordinator,
            scrollSpaceName: scrollSpaceName, viewportHeight: quantizedViewportH, clipContext: clipContext,
            actions: hosts.actionBox, hasPlayAudio: onPlayAudio != nil, hasTapParaphrase: onTapParaphrase != nil
        )
        return VStack(alignment: .leading, spacing: DS.Space.s6) {
            if derivedListState.filteredQuestions.isEmpty {
                emptyFilterState
            } else {
                LazyVStack(alignment: .leading, spacing: DS.Space.s12) {
                    ForEach(derivedListState.groupModels) { groupModel in
                        let scopedSelectedId = activeSelectedQuestionId.flatMap { groupModel.allGroupQuestionIds.contains($0) ? $0 : nil }
                        QuestionGroupSection(
                            groupModel: groupModel, showPartPrefix: model.multipleParts,
                            recoveryBundle: model.recoveryBundle, predecodedAnchorsByQId: model.anchorsByQId,
                            selectedQuestionId: scopedSelectedId, dataEpoch: dataEpoch,
                            audioTimestampProvider: audioTimestampProvider, context: columnContext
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
        let activeErrorCode = selectedErrorType?.dsTrimmed ?? ""
        let hasErrorFilter = !activeErrorCode.isEmpty
        if (onlyWrong || hasErrorFilter) && !model.questions.isEmpty {
            if hasErrorFilter {
                let label = ErrorTypeMenuBuilder.shortLabel(skill: skill, code: activeErrorCode)
                DSEmptyState("「\(label)」下暂无匹配题目", actionTitle: "清除错因筛选") {
                    observabilityRecorder?.recordRecovery(
                        category: .validation, source: "review_filter", action: .resetFilter,
                        operation: "clear_error_filter", code: "empty_filter",
                        message: "clear_error_filter",
                        extra: ["skill": skill.rawValue, "error_type": activeErrorCode]
                    )
                    selectedErrorType = nil
                }
            } else {
                DSEmptyState("本套全对，暂无错题", actionTitle: "查看全部题目") {
                    observabilityRecorder?.recordRecovery(
                        category: .validation, source: "review_filter", action: .resetFilter,
                        operation: "show_all_questions", code: "empty_filter",
                        message: "show_all_questions",
                        extra: ["skill": skill.rawValue]
                    )
                    onlyWrong = false
                }
            }
        } else {
            DSEmptyState("暂无题目记录")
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
        hosts.surfaceController.updateActions(
            onTapTimestamp: onTapTimestamp,
            onSelectionChanged: { [weak hosts] selection in
                guard let hosts else { return }
                if let selection {
                    hosts.dismissQuestionOverlays()
                    hosts.sourceClipController.present(
                        selection.toSelectionClipDraft(skill: skill, sourceTest: log.testName, sourceURL: log.sourceUrl)
                    )
                } else { hosts.sourceClipController.dismiss() }
            },
            onQuickClipShortcut: { [weak hosts] in
                guard let hosts else { return }
                hosts.dismissQuestionOverlays()
                hosts.clips.quickSaveSelection(
                    in: .source, payload: $0, skill: skill, sourceTest: log.testName, sourceURL: log.sourceUrl,
                    save: clipSave, clearSelection: { [weak hosts] in hosts?.surfaceController.clearSelection() }
                )
            },
            onTapBlock: onTapBlock
        )
        return ReviewClipPaneHost(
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
                controller: hosts.surfaceController, topContentInset: topContentInset
            )
            .equatable()
        }
    }
}
