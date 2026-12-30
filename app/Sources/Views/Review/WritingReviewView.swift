import AppKit
import IELTSData
import os
import SwiftUI

struct WritingReviewView: View {
    private struct SubmissionCacheSignature: Hashable {
        let id: Int64
        let status: WritingStatus
        let essayText, reviewJSON: String
        let criterionScores: [Double?]

        init(_ s: WritingSubmission) {
            (id, status, essayText, reviewJSON) = (s.id, s.status, s.essayText, s.reviewJSON)
            criterionScores = [s.trScore, s.ccScore, s.lrScore, s.graScore]
        }
    }

    struct ResolvedPayload {
        let review: WritingReviewPayload?
        let blocks: [SourceTextBlock]
        let contentRevision: UInt64
    }

    private enum ClipPane: Hashable { case left, right, prompt }

    private static let initPayloadCache = BoundedValueCache<SubmissionCacheSignature, ResolvedPayload>(countLimit: 4)
    private static let contentRevisionLock = OSAllocatedUnfairLock<UInt64>(initialState: 0)

    private static func nextContentRevision() -> UInt64 {
        contentRevisionLock.withLock { counter in
            counter &+= 1
            return counter
        }
    }

    let submission: WritingSubmission?
    let databaseManager: DatabaseManager
    var refreshToken = 0
    var isActive = true
    let rightTabStore: SubjectiveReviewRightTabStore
    var observabilityRecorder: ObservabilityRecorder? = nil
    var onDataChanged: (() -> Void)? = nil
    var onClipSaved: (() -> Void)? = nil
    var onClipRemoved: (() -> Void)? = nil
    var onShowNotice: ((String, DSStatusPill.Kind) -> Void)? = nil

    @StateObject private var promptPopoverBox = UnobservedBox(WritingPromptPopoverStore())
    @StateObject private var expansionBox = UnobservedBox(ReviewSentenceExpansionStore())
    @StateObject private var fallbackSurfaceController = SourceTextSurfaceController()
    @StateObject private var fallbackClearGuard = UnobservedBox(false)
    @StateObject private var clipHost = ReviewMultiPaneClipCoordinator<ClipPane>(paneBoxes: [
        (.left, SelectionClipHostBox()), (.right, SelectionClipHostBox()), (.prompt, SelectionClipHostBox()),
    ])

    @StateObject private var auxLoadGate = ReviewTaskGate()
    @State private var zoomedImageItem: ReviewZoomedImageItem?
    @State private var derivedDataEpoch: UInt64 = 1
    @State private var clipState = ReviewClipState()

    private var promptPopoverStore: WritingPromptPopoverStore { promptPopoverBox.value }
    private var expansionStore: ReviewSentenceExpansionStore { expansionBox.value }
    private var isPromptPresented: Bool { promptPopoverStore.isPromptPresented }

    static func resolvePayload(for submission: WritingSubmission) -> ResolvedPayload {
        initPayloadCache.getOrInsert(SubmissionCacheSignature(submission)) {
            let blocks = submission.essayText
                .components(separatedBy: .newlines)
                .map { $0.trimmingCharacters(in: .whitespaces) }
                .filter { !$0.isEmpty }
                .enumerated()
                .map { SourceTextBlock(id: "p\($0 + 1)", label: "P\($0 + 1)", text: $1, timestampSec: nil) }
            return ResolvedPayload(
                review: submission.decodedReview,
                blocks: blocks,
                contentRevision: nextContentRevision()
            )
        }
    }

    static func clearPayloadCache() {
        initPayloadCache.removeAll()
    }

    private func setPromptPresented(_ presented: Bool, trigger: String? = nil) {
        guard isPromptPresented != presented else { return }
        promptPopoverStore.setPromptPresented(presented)
        if let trigger, let subId = submission?.id {
            observabilityRecorder?.recordUIEvent(
                type: .reviewAction, entityType: "writing_submission", entityId: "\(subId)",
                meta: [
                    "skill": "writing",
                    "action": "toggle_prompt",
                    "presented": presented ? "1" : "0",
                    "trigger": trigger,
                ],
                surface: "review.writing",
                controlId: "writing_prompt_toggle"
            )
        }
        LocalDictionaryPopoverPresenter.shared.dismiss()
        clipHost.selectionCoordinator.clearSelection()
        if presented {
            clipHost.dismissOthers(except: .prompt)
            clipHost.lookupStore(for: .left).clear()
            clipHost.lookupStore(for: .right).clear()
            clearFallbackSelectionProgrammatically()
        } else {
            clipHost.clipController(for: .prompt).dismiss()
            clipHost.lookupStore(for: .prompt).clear()
        }
    }

    private func paneVersion(
        for sub: WritingSubmission, contentRevision: UInt64, tag: Int, sourceTest: String, matcherId: ObjectIdentifier
    ) -> AnyHashable {
        AnyHashable(SubjectivePaneVersion(
            recordId: sub.id, epoch: derivedDataEpoch, sourceTest: sourceTest, sourceUrl: sub.sourceUrl,
            clippedMatcherId: matcherId, isActive: isActive, contentRevision: contentRevision, tag: tag
        ))
    }

    var body: some View {
        let currentSignature = submission.map(SubmissionCacheSignature.init)
        let resolved = submission.map(Self.resolvePayload(for:))
        let contentRevision = resolved?.contentRevision ?? 0
        let sourceTest = submission.map(ReviewRecordHierarchy.writingClipSourceTest(for:)) ?? ""
        let hasPromptOrChart = submission.map { !$0.promptText.dsTrimmed.isEmpty || !$0.imagePaths.isEmpty } ?? false
        let matcherId = ObjectIdentifier(ClippedTextMatcher.shared(for: clipState.texts))

        SubjectiveReviewSplitShell(
            record: submission, ratioStorageKey: "ielts.review.splitRatio.writing",
            emptyMessage: "暂无写作复盘记录，完成刷题交卷后将自动同步",
            isActive: isActive, isKeyDownActive: isActive && zoomedImageItem == nil,
            leftVersion: {
                paneVersion(
                    for: $0, contentRevision: contentRevision, tag: hasPromptOrChart ? 1 : 0,
                    sourceTest: sourceTest, matcherId: matcherId
                )
            },
            rightVersion: {
                paneVersion(
                    for: $0, contentRevision: contentRevision, tag: $0.taskType == .task1 ? 1 : 2,
                    sourceTest: sourceTest, matcherId: matcherId
                )
            },
            rightTabStore: rightTabStore, onBeforeTabSwitch: dismissAllOverlaysAndSelections, onKeyDown: handleSentenceKeyDown
        ) { sub in
            leftPane(
                for: sub, resolved: resolved ?? Self.resolvePayload(for: sub),
                hasPromptOrChart: hasPromptOrChart, sourceTest: sourceTest
            )
        } right: { sub in
            rightPane(for: sub, resolved: resolved ?? Self.resolvePayload(for: sub), sourceTest: sourceTest)
        } overlay: { sub in
            WritingPromptPopoverLeaf(store: promptPopoverStore) { paths, isResolving in
                promptPopoverOverlay(for: sub, sourceTest: sourceTest, resolvedChartPaths: paths, isResolvingCharts: isResolving)
            }
        }
        .onAppear {
            wireRightTabObservability()
            requestAuxiliaryReload(resetSelection: false)
        }
        .onDisappear {
            rightTabStore.onTabSwitched = nil
            auxLoadGate.cancel()
            dismissAllOverlaysAndSelections()
            fallbackSurfaceController.clearActions()
            promptPopoverStore.resetCharts(isResolving: false)
            promptPopoverStore.resetTelemetryDedupe()
            clipState.reset(clearTexts: true)
            derivedDataEpoch &+= 1
            expansionStore.resetAll()
        }
        .onChange(of: isActive) { _, active in
            auxLoadGate.handleActiveChange(
                isActive: active, onDeactivate: dismissAllOverlaysAndSelections, onFlushPending: reloadAuxiliaryState
            )
        }
        .onChange(of: refreshToken) { _, _ in requestAuxiliaryReload(resetSelection: false) }
        .onChange(of: submission?.id) { _, _ in
            wireRightTabObservability()
            setPromptPresented(false)
            LocalDictionaryPopoverPresenter.shared.dismiss()
            clipHost.clearAllLookups()
            clipState.reset()
            rightTabStore.reset()
            requestAuxiliaryReload(resetSelection: true)
        }
        .onChange(of: submission.map { "\($0.testName)|\($0.isMock)" }) { _, _ in requestAuxiliaryReload(resetSelection: false) }
        .onChange(of: submission?.imagePaths) { _, _ in
            if !isActive { promptPopoverStore.resetCharts(isResolving: !(submission?.imagePaths.isEmpty ?? true)) }
            requestAuxiliaryReload(resetSelection: false)
        }
        .onChange(of: currentSignature) { oldSig, newSig in
            derivedDataEpoch &+= 1
            guard let sub = submission, oldSig?.id == newSig?.id else {
                expansionStore.resetAll()
                return
            }
            let review = Self.resolvePayload(for: sub).review
            expansionStore.reconcile(
                in: AnyHashable(sub.id),
                validExpandableIndices: review?.sentences.filter(\.hasExpandableContent).map(\.index) ?? [],
                defaultIndex: review?.firstExpandableSentenceIndex
            )
        }
        .sheet(item: $zoomedImageItem) { ReviewImagePreviewSheet(image: $0.image, title: $0.title) }
        .obsScreen("review.writing")
        .obsEntityContext(submission.map { ["submission_id": "\($0.id)", "skill": "writing"] } ?? ["skill": "writing"])
    }

    private func wireRightTabObservability() {
        let recorder = observabilityRecorder
        let subId = submission?.id
        rightTabStore.onTabSwitched = { from, to, trigger in
            guard trigger != "reset", let subId else { return }
            recorder?.recordUIEvent(
                type: .reviewAction, entityType: "writing_submission", entityId: "\(subId)",
                meta: ["skill": "writing", "action": "right_tab_switch", "from": from.rawValue, "to": to.rawValue, "trigger": trigger]
            )
        }
    }

    private func clipSaveContext(for sub: WritingSubmission) -> ReviewClipSaveContext {
        .standard(
            databaseManager: databaseManager, clipState: $clipState,
            deleteScope: .writingSubmission(sub),
            observabilityRecorder: observabilityRecorder,
            onClipSaved: onClipSaved, onClipRemoved: onClipRemoved,
            onDataChanged: onDataChanged, onShowNotice: onShowNotice
        )
    }

    private func paneClipHost<Content: View>(
        pane: ClipPane, submission: WritingSubmission, sourceTest: String, sourceURL: String,
        onLookUp: ((SelectionClipDraft) -> Bool)? = nil, onClearSelection: (() -> Void)? = nil,
        @ViewBuilder content: @escaping (ClippableTextContext) -> Content
    ) -> some View {
        ReviewClipPaneHost(
            coordinator: clipHost, pane: pane,
            clipTargetContext: ReviewClipTargetContext(skill: .writing, sourceTest: sourceTest, sourceURL: sourceURL),
            clippedTexts: clipState.texts, save: clipSaveContext(for: submission),
            beforePresent: clearFallbackSelectionProgrammatically,
            onLookUp: onLookUp, onClearSelection: onClearSelection,
            onContextClearSelection: { dismissAllClipOverlays(clearFallbackSurface: true) },
            content: content
        )
    }

    private func leftPane(
        for sub: WritingSubmission,
        resolved: ResolvedPayload,
        hasPromptOrChart: Bool,
        sourceTest: String
    ) -> some View {
        let review = resolved.review
        let saveCtx = clipSaveContext(for: sub)
        return paneClipHost(
            pane: .left, submission: sub, sourceTest: sourceTest, sourceURL: sub.sourceUrl,
            onLookUp: { draft in
                guard review == nil || (review?.sentences.isEmpty ?? true) else { return false }
                fallbackSurfaceController.lookUpCurrentSelection(fallbackText: draft.selectedText)
                return true
            },
            onClearSelection: clearFallbackSelectionProgrammatically
        ) { clipContext in
            WritingDraftPaperView(
                submission: sub, dataEpoch: derivedDataEpoch, contentRevision: resolved.contentRevision,
                review: review, fallbackEssayBlocks: resolved.blocks,
                hasPromptOrChart: hasPromptOrChart, promptPopoverStore: promptPopoverStore, expansionStore: expansionStore,
                clipContext: clipContext, fallbackSurfaceController: fallbackSurfaceController,
                onTogglePrompt: { setPromptPresented(!isPromptPresented, trigger: "header_button") },
                onDismissOverlaysForToggle: dismissAllOverlaysAndSelections,
                onClipFromFallbackSelection: { selection in
                    if let selection {
                        clipHost.selectionCoordinator.clearSelection()
                        clipHost.present(
                            in: .left,
                            draft: selection.toSelectionClipDraft(skill: .writing, sourceTest: sourceTest, sourceURL: sub.sourceUrl)
                        )
                    } else if !fallbackClearGuard.value {
                        dismissAllClipOverlays(clearFallbackSurface: false)
                        clipHost.selectionCoordinator.clearSelection()
                    }
                },
                onQuickClipFromFallbackSelection: {
                    clipHost.quickSaveSelection(
                        in: .left, payload: $0, skill: .writing, sourceTest: sourceTest, sourceURL: sub.sourceUrl,
                        save: saveCtx, clearSelection: clearFallbackSelectionProgrammatically
                    )
                },
                onScrollDismissOverlay: { clipHost.clipController(for: .left).dismiss() }
            )
            .equatable()
        }
        .background(DS.Color.canvas)
    }

    private func rightPane(for sub: WritingSubmission, resolved: ResolvedPayload, sourceTest: String) -> some View {
        paneClipHost(pane: .right, submission: sub, sourceTest: sourceTest, sourceURL: sub.sourceUrl) { clipContext in
            WritingBenchmarkPaperView(
                submission: sub, dataEpoch: derivedDataEpoch, contentRevision: resolved.contentRevision,
                review: resolved.review, rightTabStore: rightTabStore,
                clipContext: clipContext, onScrollDismissOverlay: { clipHost.clipController(for: .right).dismiss() }
            )
            .equatable()
        }
        .background(DS.Color.canvas)
    }

    private func promptPopoverOverlay(
        for sub: WritingSubmission, sourceTest: String, resolvedChartPaths: [String], isResolvingCharts: Bool
    ) -> some View {
        GeometryReader { proxy in
            let leftPaneW = proxy.size.width * DS.Layout.reviewSplitRatio
            let leadingInset = DS.Space.splitInset + max(
                0, ((leftPaneW - (DS.Layout.proseMaxWidth + DS.Space.splitInset * 2)) / 2).rounded()
            )
            paneClipHost(pane: .prompt, submission: sub, sourceTest: sourceTest, sourceURL: sub.sourceUrl) { clipContext in
                ZStack(alignment: .topLeading) {
                    Color.clear.contentShape(Rectangle()).obsTap(
                        controlId: "writing_prompt_backdrop_dismiss",
                        surface: "review.writing",
                        meta: ["submission_id": "\(sub.id)"]
                    ) { setPromptPresented(false, trigger: "backdrop_tap") }
                    WritingPromptPopoverView(
                        submission: sub, clipContext: clipContext,
                        resolvedChartPaths: resolvedChartPaths, isResolvingCharts: isResolvingCharts,
                        viewportSize: proxy.size, onDismiss: { setPromptPresented(false, trigger: "close_button") },
                        onZoomImage: { zoomedImageItem = ReviewZoomedImageItem(image: $0, title: $1) },
                        onScrollDismissOverlay: { clipHost.clipController(for: .prompt).dismiss() }
                    )
                    .padding(.top, DS.Space.splitInset + DS.Space.primaryButtonHeight + DS.Space.s2)
                    .padding(.leading, leadingInset)
                }
            }
        }
    }

    private func handleSentenceKeyDown(_ event: NSEvent) -> Bool {
        let prefs = WorkbenchPreferencesStore.shared
        let subMeta = submission.map { ["submission_id": "\($0.id)"] }
        if prefs.matchesCancel(event, isTextInputFocused: WindowKeyDownMonitor.isTextInputFocused(in: event.window)) {
            if clipHost.selectionCoordinator.hasActiveSelection || clipHost.hasActiveDraft {
                WindowKeyDownMonitor.recordHandledShortcut(
                    actionId: "clear_selection", surface: "review.writing", event: event, meta: subMeta
                )
                clipHost.selectionCoordinator.clearSelection()
                dismissAllClipOverlays(clearFallbackSurface: true)
                return true
            }
            if isPromptPresented {
                WindowKeyDownMonitor.recordHandledShortcut(
                    actionId: "writing_prompt_close", surface: "review.writing", event: event, meta: subMeta
                )
                setPromptPresented(false, trigger: "escape")
                return true
            }
        }
        guard !clipHost.selectionCoordinator.hasActiveSelection, !clipHost.hasPinnedDraft,
              let sub = submission, let review = Self.resolvePayload(for: sub).review else { return false }
        return expansionStore.handleNavigationEvent(
            event, scope: AnyHashable(sub.id),
            expandableIndices: review.sentences.filter(\.hasExpandableContent).map(\.index),
            defaultIndex: review.firstExpandableSentenceIndex, beforeStep: dismissAllOverlaysAndSelections,
            surface: "review.writing", entityMeta: ["submission_id": "\(sub.id)"]
        )
    }

    private func clearFallbackSelectionProgrammatically() {
        fallbackClearGuard.value = true
        defer { fallbackClearGuard.value = false }
        fallbackSurfaceController.clearSelection()
    }

    private func dismissAllClipOverlays(clearFallbackSurface: Bool = false) {
        clipHost.dismissAllClips()
        if clearFallbackSurface { clearFallbackSelectionProgrammatically() }
    }

    private func dismissAllOverlaysAndSelections() {
        setPromptPresented(false)
        clipHost.dismissAll()
        clearFallbackSelectionProgrammatically()
    }

    private func resetAuxSelection() {
        dismissAllOverlaysAndSelections()
        expansionStore.resetAll()
        promptPopoverStore.resetCharts(isResolving: !(submission?.imagePaths.isEmpty ?? true))
    }

    private func requestAuxiliaryReload(resetSelection: Bool) {
        if !isActive && resetSelection { resetAuxSelection() }
        auxLoadGate.deferOrRun(
            isActive: isActive, hasRecord: submission != nil, flag: resetSelection,
            onClearEmpty: {
                expansionStore.resetAll()
                promptPopoverStore.resetCharts()
                clipState.reset(clearTexts: true)
            },
            onRun: reloadAuxiliaryState
        )
    }

    private func reloadAuxiliaryState(resetSelection: Bool) {
        if resetSelection { resetAuxSelection() }
        guard let sub = submission else {
            auxLoadGate.cancel()
            clipState.reset(clearTexts: true)
            promptPopoverStore.resetCharts()
            return
        }
        let rawPaths = sub.imagePaths
        if rawPaths.isEmpty { promptPopoverStore.resetCharts() }
        else if resetSelection || promptPopoverStore.resolvedChartPaths.isEmpty { promptPopoverStore.resetCharts(isResolving: true) }
        let db = databaseManager
        let recorder = observabilityRecorder
        auxLoadGate.run(work: {
            let t0 = RuntimePerfSampler.monotonicUptimeNanoseconds()
            let clips: [String]
            do {
                clips = try db.fetchWritingClippedTexts(for: sub)
            } catch {
                let detail = ObsSanitizer.sanitizeText(error.localizedDescription, maxLength: 256)
                ObsLog.ui.warning("Writing review failed to fetch study clips (sub_id=\(sub.id)): \(detail, privacy: .public)")
                clips = []
            }
            let charts = ObjectiveReviewNavigation.collectUniqueTexts([
                rawPaths.compactMap { Self.resolveLocalChartPath($0, databaseManager: db) },
            ])
            ReviewPerfLog.recordRenderIfSlow(
                recorder: recorder, component: "writing_review_aux_load", startNs: t0,
                meta: ["submission_id": "\(sub.id)"]
            )
            return (clips, charts)
        }) { result in
            guard submission?.id == sub.id, case .success(let loaded) = result,
                  !auxLoadGate.deferIfInactive(isActive, flag: resetSelection) else { return }
            clipState.replace(with: loaded.0)
            promptPopoverStore.setChartState(resolvedPaths: loaded.1, isResolving: false)
            if sub.status == .submitted && Self.resolvePayload(for: sub).review == nil {
                promptPopoverStore.reportUngradedIfNeeded(submissionId: sub.id, wordCount: sub.wordCount, recorder: observabilityRecorder)
            }
            if !rawPaths.isEmpty && loaded.1.count < rawPaths.count {
                promptPopoverStore.reportMissingChartIfNeeded(
                    submissionId: sub.id, missingCount: rawPaths.count - loaded.1.count, recorder: observabilityRecorder
                )
            }
        }
    }

    private nonisolated static func resolveLocalChartPath(_ rawPath: String, databaseManager: DatabaseManager) -> String? {
        guard let trimmed = rawPath.dsNonEmpty else { return nil }
        let lower = trimmed.lowercased()
        guard !lower.hasPrefix("http://"), !lower.hasPrefix("https://") else { return nil }
        return databaseManager.attachmentStore.existingFileURL(forRelativePath: trimmed)?.standardizedFileURL.path(percentEncoded: false)
    }
}

@MainActor
final class WritingPromptPopoverStore: ObservableObject {
    @Published private(set) var isPromptPresented = false
    @Published private(set) var resolvedChartPaths: [String] = []
    @Published private(set) var isResolvingCharts = false
    private var lastReportedUngradedId: Int64?
    private var lastReportedMissingChartId: Int64?

    func setPromptPresented(_ presented: Bool) { if isPromptPresented != presented { isPromptPresented = presented } }
    func resetCharts(isResolving: Bool = false) { setChartState(resolvedPaths: [], isResolving: isResolving) }

    func setChartState(resolvedPaths: [String], isResolving: Bool) {
        if resolvedChartPaths != resolvedPaths { resolvedChartPaths = resolvedPaths }
        if isResolvingCharts != isResolving { isResolvingCharts = isResolving }
    }

    func reportUngradedIfNeeded(submissionId: Int64, wordCount: Int, recorder: ObservabilityRecorder?) {
        guard lastReportedUngradedId != submissionId else { return }
        lastReportedUngradedId = submissionId
        recorder?.recordEdgeState(
            kind: .ungradedWaiting, screen: "review.writing", detail: "writing_submitted_ungraded",
            extra: ["submission_id": "\(submissionId)", "word_count": "\(wordCount)"]
        )
    }

    func resetTelemetryDedupe() {
        lastReportedUngradedId = nil
        lastReportedMissingChartId = nil
    }

    func reportMissingChartIfNeeded(submissionId: Int64, missingCount: Int, recorder: ObservabilityRecorder?) {
        guard missingCount > 0, lastReportedMissingChartId != submissionId else { return }
        lastReportedMissingChartId = submissionId
        recorder?.recordEdgeState(
            kind: .mediaMissing, screen: "review.writing", detail: "writing_chart_image_missing",
            extra: ["submission_id": "\(submissionId)", "missing_count": "\(missingCount)"]
        )
    }
}

private struct WritingPromptPopoverLeaf<Content: View>: View {
    @ObservedObject var store: WritingPromptPopoverStore
    let content: (_ resolvedChartPaths: [String], _ isResolvingCharts: Bool) -> Content

    var body: some View {
        if store.isPromptPresented { content(store.resolvedChartPaths, store.isResolvingCharts).transition(.opacity) }
    }
}

public struct WritingReviewPayloadSnapshot: Sendable {
    public let review: WritingReviewPayload?
    public let contentRevision: UInt64
    public let blockCount: Int
}

public enum WritingReviewPayloadCache {
    @MainActor
    public static func resolveSnapshot(for submission: WritingSubmission) -> WritingReviewPayloadSnapshot {
        let resolved = WritingReviewView.resolvePayload(for: submission)
        return WritingReviewPayloadSnapshot(
            review: resolved.review,
            contentRevision: resolved.contentRevision,
            blockCount: resolved.blocks.count
        )
    }

    @MainActor
    public static func clearPayloadCache() {
        WritingReviewView.clearPayloadCache()
    }

    @MainActor
    public static func preparedDraftSentenceCount(
        for submissionId: Int64, contentRevision: UInt64, review: WritingReviewPayload?
    ) -> Int {
        WritingDraftSentenceCache.prepared(
            for: submissionId, contentRevision: contentRevision, review: review
        ).rowByIndex.count
    }

    @MainActor
    public static func preparedBenchmarkParagraphCount(
        for submissionId: Int64, contentRevision: UInt64, review: WritingReviewPayload
    ) -> Int {
        WritingBenchmarkPaperView.preparedTargets(
            for: submissionId, contentRevision: contentRevision, review: review
        ).count
    }

    @MainActor
    public static func preparedDraftSentenceOriginals(
        for submissionId: Int64, contentRevision: UInt64, review: WritingReviewPayload?
    ) -> [String] {
        let prepared = WritingDraftSentenceCache.prepared(
            for: submissionId, contentRevision: contentRevision, review: review
        )
        return prepared.paragraphGroups.flatMap(\.sentences).compactMap {
            prepared.rowByIndex[$0.index]?.sentence.original
        }
    }

    @MainActor
    public static func preparedBenchmarkHighlightPhrases(
        for submissionId: Int64, contentRevision: UInt64, review: WritingReviewPayload
    ) -> [[String]] {
        WritingBenchmarkPaperView.preparedTargets(
            for: submissionId, contentRevision: contentRevision, review: review
        ).map { $0.map(\.phrase) }
    }
}
