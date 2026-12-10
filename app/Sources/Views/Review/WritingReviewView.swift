import AppKit
import IELTSData
import SwiftUI

public struct WritingReviewView: View {
    private struct SubmissionCacheSignature: Hashable {
        let id: Int64
        let status: WritingStatus
        let essayText: String
        let feedbackMd: String
        let reviewJSON: String

        init(_ sub: WritingSubmission) {
            id = sub.id
            status = sub.status
            essayText = sub.essayText
            feedbackMd = sub.feedbackMd
            reviewJSON = sub.reviewJSON
        }
    }

    private struct PaneVersion: Hashable {
        let submissionId: Int64
        let derivedDataEpoch: UInt64
        let extraTag: Int
        let sourceTest: String
        let sourceUrl: String
        let clippedMatcherId: ObjectIdentifier
        let isActive: Bool
    }

    private enum ClipPane: Hashable { case left, right, prompt }

    private static let initPayloadCache = ReviewBoundedCache<
        SubmissionCacheSignature, (review: WritingReviewPayload?, blocks: [SourceTextBlock])
    >(countLimit: 4)

    let submission: WritingSubmission?
    let databaseManager: DatabaseManager
    var refreshToken = 0
    var isActive = true
    var rightTabStore: SubjectiveReviewRightTabStore? = nil
    var onDataChanged: (() -> Void)? = nil
    var onClipSaved: (() -> Void)? = nil
    var onShowNotice: ((String, Bool) -> Void)? = nil

    @StateObject private var promptPopoverBox = ReviewUnobservedBox(WritingPromptPopoverStore())
    @StateObject private var localRightTabBox = ReviewUnobservedBox(SubjectiveReviewRightTabStore())
    @StateObject private var expansionBox = ReviewUnobservedBox(ReviewSentenceExpansionStore())
    @StateObject private var fallbackSurfaceController = SourceTextSurfaceController()
    @StateObject private var fallbackClearGuard = ReviewUnobservedBox(false)
    @StateObject private var clipHost = ReviewMultiPaneClipCoordinator<ClipPane>(paneBoxes: [
        (.left, SelectionClipHostBox()), (.right, SelectionClipHostBox()), (.prompt, SelectionClipHostBox()),
    ])

    @StateObject private var auxLoadGate = ReviewTaskGate()
    @State private var pendingAuxReloadResetSelection: Bool?
    @State private var zoomedImageItem: ReviewZoomedImageItem?
    @State private var derivedDataEpoch: UInt64 = 1
    @State private var clipState = ReviewClipState()

    private var activeRightTabStore: SubjectiveReviewRightTabStore { rightTabStore ?? localRightTabBox.value }
    private var promptPopoverStore: WritingPromptPopoverStore { promptPopoverBox.value }
    private var expansionStore: ReviewSentenceExpansionStore { expansionBox.value }
    private var isPromptPresented: Bool { promptPopoverStore.isPromptPresented }

    private static func resolvePayload(
        for submission: WritingSubmission
    ) -> (review: WritingReviewPayload?, blocks: [SourceTextBlock]) {
        initPayloadCache.getOrInsert(SubmissionCacheSignature(submission)) {
            let blocks = submission.essayText
                .components(separatedBy: .newlines)
                .map { $0.trimmingCharacters(in: .whitespaces) }
                .filter { !$0.isEmpty }
                .enumerated()
                .map { SourceTextBlock(id: "p\($0 + 1)", label: "P\($0 + 1)", text: $1, timestampSec: nil) }
            return (submission.effectiveReview, blocks)
        }
    }

    private func setPromptPresented(_ presented: Bool) {
        guard isPromptPresented != presented else { return }
        promptPopoverStore.setPromptPresented(presented)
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
        for sub: WritingSubmission, extraTag: Int, sourceTest: String, matcherId: ObjectIdentifier
    ) -> AnyHashable {
        AnyHashable(PaneVersion(
            submissionId: sub.id, derivedDataEpoch: derivedDataEpoch, extraTag: extraTag,
            sourceTest: sourceTest, sourceUrl: sub.sourceUrl, clippedMatcherId: matcherId, isActive: isActive
        ))
    }

    public var body: some View {
        let currentSignature = submission.map(SubmissionCacheSignature.init)
        let resolved = submission.map(Self.resolvePayload(for:))
        let sourceTest = submission.map(ReviewRecordHierarchy.writingClipSourceTest(for:)) ?? ""
        let hasPromptOrChart = submission.map { !$0.promptText.trimmedReviewText.isEmpty || !$0.allImagePaths.isEmpty } ?? false
        let matcherId = ObjectIdentifier(ClippedTextMatcher.shared(for: clipState.texts))

        SubjectiveReviewSplitShell(
            record: submission, ratioStorageKey: "ielts.review.splitRatio.writing",
            isActive: isActive, isKeyDownActive: isActive && zoomedImageItem == nil,
            leftVersion: { paneVersion(for: $0, extraTag: hasPromptOrChart ? 1 : 0, sourceTest: sourceTest, matcherId: matcherId) },
            rightVersion: { paneVersion(for: $0, extraTag: $0.taskType == .task1 ? 1 : 2, sourceTest: sourceTest, matcherId: matcherId) },
            rightTabStore: activeRightTabStore, onBeforeTabSwitch: dismissAllOverlaysAndSelections, onKeyDown: handleSentenceKeyDown
        ) { sub in
            leftPane(
                for: sub, resolved: resolved ?? Self.resolvePayload(for: sub),
                hasPromptOrChart: hasPromptOrChart, sourceTest: sourceTest
            )
        } right: { sub in
            rightPane(for: sub, review: (resolved ?? Self.resolvePayload(for: sub)).review, sourceTest: sourceTest)
        } overlay: { sub in
            WritingPromptPopoverLeaf(store: promptPopoverStore) { paths, isResolving in
                promptPopoverOverlay(for: sub, sourceTest: sourceTest, resolvedChartPaths: paths, isResolvingCharts: isResolving)
            }
        }
        .onAppear { requestAuxiliaryReload(resetSelection: false) }
        .onDisappear {
            auxLoadGate.cancel()
            dismissAllOverlaysAndSelections()
            promptPopoverStore.resetCharts(isResolving: false)
            clipState.reset(clearTexts: true)
            derivedDataEpoch &+= 1
            expansionStore.resetAll()
        }
        .onChange(of: isActive) { _, active in
            if active {
                if let reset = pendingAuxReloadResetSelection {
                    pendingAuxReloadResetSelection = nil
                    reloadAuxiliaryState(resetSelection: reset)
                }
            } else {
                if auxLoadGate.isRunning {
                    auxLoadGate.cancel()
                    pendingAuxReloadResetSelection = pendingAuxReloadResetSelection ?? false
                }
                dismissAllOverlaysAndSelections()
            }
        }
        .onChange(of: refreshToken) { _, _ in requestAuxiliaryReload(resetSelection: false) }
        .onChange(of: submission?.id) { _, _ in
            setPromptPresented(false)
            LocalDictionaryPopoverPresenter.shared.dismiss()
            clipHost.clearAllLookups()
            clipState.reset()
            activeRightTabStore.reset()
            requestAuxiliaryReload(resetSelection: true)
        }
        .onChange(of: submission?.testName) { _, _ in requestAuxiliaryReload(resetSelection: false) }
        .onChange(of: submission?.allImagePaths) { _, _ in
            if !isActive { promptPopoverStore.resetCharts(isResolving: !(submission?.allImagePaths.isEmpty ?? true)) }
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
    }

    private var clipSaveContext: ReviewClipSaveContext {
        .standard(
            databaseManager: databaseManager, clipState: $clipState,
            onClipSaved: onClipSaved, onDataChanged: onDataChanged, onShowNotice: onShowNotice
        )
    }

    private func paneClipHost<Content: View>(
        pane: ClipPane, sourceTest: String, sourceURL: String,
        onLookUp: ((SelectionClipDraft) -> Bool)? = nil, onClearSelection: (() -> Void)? = nil,
        @ViewBuilder content: @escaping (ClippableTextContext) -> Content
    ) -> some View {
        ReviewClipPaneHost(
            coordinator: clipHost, pane: pane,
            clipTargetContext: ReviewClipTargetContext(skill: .writing, sourceTest: sourceTest, sourceURL: sourceURL),
            clippedTexts: clipState.texts, save: clipSaveContext,
            beforePresent: clearFallbackSelectionProgrammatically,
            onLookUp: onLookUp, onClearSelection: onClearSelection,
            onContextClearSelection: { dismissAllClipOverlays(clearFallbackSurface: true) },
            content: content
        )
    }

    private func leftPane(
        for sub: WritingSubmission,
        resolved: (review: WritingReviewPayload?, blocks: [SourceTextBlock]),
        hasPromptOrChart: Bool,
        sourceTest: String
    ) -> some View {
        let review = resolved.review
        return paneClipHost(
            pane: .left, sourceTest: sourceTest, sourceURL: sub.sourceUrl,
            onLookUp: { draft in
                guard review == nil || (review?.sentences.isEmpty ?? true) else { return false }
                fallbackSurfaceController.lookUpCurrentSelection(fallbackText: draft.selectedText)
                return true
            },
            onClearSelection: clearFallbackSelectionProgrammatically
        ) { clipContext in
            WritingDraftPaperView(
                submission: sub, dataEpoch: derivedDataEpoch, review: review, fallbackEssayBlocks: resolved.blocks,
                hasPromptOrChart: hasPromptOrChart, promptPopoverStore: promptPopoverStore, expansionStore: expansionStore,
                clipContext: clipContext, fallbackSurfaceController: fallbackSurfaceController,
                onTogglePrompt: { setPromptPresented(!isPromptPresented) },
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
                        save: clipSaveContext, clearSelection: clearFallbackSelectionProgrammatically
                    )
                },
                onScrollDismissOverlay: { clipHost.clipController(for: .left).dismiss() }
            )
        }
        .background(DS.Color.canvas)
    }

    private func rightPane(for sub: WritingSubmission, review: WritingReviewPayload?, sourceTest: String) -> some View {
        paneClipHost(pane: .right, sourceTest: sourceTest, sourceURL: sub.sourceUrl) { clipContext in
            WritingBenchmarkPaperView(
                submission: sub, dataEpoch: derivedDataEpoch, review: review, rightTabStore: activeRightTabStore,
                clipContext: clipContext, onScrollDismissOverlay: { clipHost.clipController(for: .right).dismiss() }
            )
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
            paneClipHost(pane: .prompt, sourceTest: sourceTest, sourceURL: sub.sourceUrl) { clipContext in
                ZStack(alignment: .topLeading) {
                    Color.clear.contentShape(Rectangle()).onTapGesture { setPromptPresented(false) }
                    WritingPromptPopoverView(
                        submission: sub, clipContext: clipContext,
                        resolvedChartPaths: resolvedChartPaths, isResolvingCharts: isResolvingCharts,
                        viewportSize: proxy.size, onDismiss: { setPromptPresented(false) },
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
        guard event.modifierFlags.intersection([.command, .option, .control, .shift]).isEmpty else { return false }
        if event.keyCode == 53 {
            if clipHost.selectionCoordinator.hasActiveSelection || clipHost.hasActiveDraft {
                clipHost.selectionCoordinator.clearSelection()
                dismissAllClipOverlays(clearFallbackSurface: true)
                return true
            }
            if isPromptPresented {
                setPromptPresented(false)
                return true
            }
        }
        guard !clipHost.selectionCoordinator.hasActiveSelection, !clipHost.hasPinnedDraft,
              let sub = submission, let review = Self.resolvePayload(for: sub).review else { return false }
        let expandable = review.sentences.filter(\.hasExpandableContent).map(\.index)
        guard !expandable.isEmpty else { return false }
        let scope = AnyHashable(sub.id)
        let defaultIndex = review.firstExpandableSentenceIndex
        if event.keyCode == 125 || event.keyCode == 126 {
            dismissAllOverlaysAndSelections()
            expansionStore.step(delta: event.keyCode == 125 ? 1 : -1, expandableIndices: expandable, in: scope, defaultIndex: defaultIndex)
            return true
        }
        return event.keyCode == 53 ? expansionStore.collapseAll(in: scope, defaultIndex: defaultIndex) : false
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
        promptPopoverStore.resetCharts(isResolving: !(submission?.allImagePaths.isEmpty ?? true))
    }

    private func requestAuxiliaryReload(resetSelection: Bool) {
        guard isActive else {
            if resetSelection { resetAuxSelection() }
            if submission == nil {
                expansionStore.resetAll()
                promptPopoverStore.resetCharts()
                clipState.reset(clearTexts: true)
                pendingAuxReloadResetSelection = nil
            } else {
                pendingAuxReloadResetSelection = (pendingAuxReloadResetSelection ?? false) || resetSelection
            }
            return
        }
        pendingAuxReloadResetSelection = nil
        reloadAuxiliaryState(resetSelection: resetSelection)
    }

    private func reloadAuxiliaryState(resetSelection: Bool) {
        if resetSelection { resetAuxSelection() }
        guard let sub = submission else {
            auxLoadGate.cancel()
            clipState.reset(clearTexts: true)
            promptPopoverStore.resetCharts()
            return
        }
        let rawPaths = sub.allImagePaths
        if rawPaths.isEmpty { promptPopoverStore.resetCharts() }
        else if resetSelection || promptPopoverStore.resolvedChartPaths.isEmpty { promptPopoverStore.resetCharts(isResolving: true) }
        let db = databaseManager
        auxLoadGate.run(work: {
            let clips = (try? db.fetchWritingClippedTexts(for: sub)) ?? []
            var seen = Set<String>()
            let charts = rawPaths.compactMap { Self.resolveLocalChartPath($0, databaseManager: db) }.filter { seen.insert($0).inserted }
            return (clips, charts)
        }) { result in
            guard submission?.id == sub.id, case .success(let loaded) = result else { return }
            guard isActive else {
                pendingAuxReloadResetSelection = (pendingAuxReloadResetSelection ?? false) || resetSelection
                return
            }
            clipState.replace(with: loaded.0)
            promptPopoverStore.setChartState(resolvedPaths: loaded.1, isResolving: false)
        }
    }

    private nonisolated static func resolveLocalChartPath(_ rawPath: String, databaseManager: DatabaseManager) -> String? {
        guard let trimmed = rawPath.nonEmptyReview,
              !trimmed.lowercased().hasPrefix("http://"), !trimmed.lowercased().hasPrefix("https://") else { return nil }
        if let url = databaseManager.attachmentStore.existingFileURL(forRelativePath: trimmed) { return url.standardizedFileURL.path }
        let expanded = (trimmed as NSString).expandingTildeInPath
        let dbDir = URL(fileURLWithPath: databaseManager.databasePath).deletingLastPathComponent()
        let candidates = expanded.hasPrefix("/") ? [expanded] : [
            expanded, dbDir.deletingLastPathComponent().appendingPathComponent(expanded).path, dbDir.appendingPathComponent(expanded).path,
        ]
        return candidates.first { FileManager.default.fileExists(atPath: $0) }.map { URL(fileURLWithPath: $0).standardizedFileURL.path }
    }
}

@MainActor
final class WritingPromptPopoverStore: ObservableObject {
    @Published private(set) var isPromptPresented = false
    @Published private(set) var resolvedChartPaths: [String] = []
    @Published private(set) var isResolvingCharts = false

    func setPromptPresented(_ presented: Bool) { if isPromptPresented != presented { isPromptPresented = presented } }
    func resetCharts(isResolving: Bool = false) { setChartState(resolvedPaths: [], isResolving: isResolving) }

    func setChartState(resolvedPaths: [String], isResolving: Bool) {
        if resolvedChartPaths != resolvedPaths { resolvedChartPaths = resolvedPaths }
        if isResolvingCharts != isResolving { isResolvingCharts = isResolving }
    }
}

private struct WritingPromptPopoverLeaf<Content: View>: View {
    @ObservedObject var store: WritingPromptPopoverStore
    let content: (_ resolvedChartPaths: [String], _ isResolvingCharts: Bool) -> Content

    var body: some View {
        if store.isPromptPresented { content(store.resolvedChartPaths, store.isResolvingCharts).transition(.opacity) }
    }
}
