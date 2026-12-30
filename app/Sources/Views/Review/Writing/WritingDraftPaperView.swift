import IELTSData
import SwiftUI

struct WritingDraftPaperView: View, Equatable {
    let submission: WritingSubmission
    let dataEpoch: UInt64
    let contentRevision: UInt64
    let review: WritingReviewPayload?
    let fallbackEssayBlocks: [SourceTextBlock]
    let hasPromptOrChart: Bool
    let promptPopoverStore: WritingPromptPopoverStore
    @ObservedObject var expansionStore: ReviewSentenceExpansionStore
    let clipContext: ClippableTextContext
    let fallbackSurfaceController: SourceTextSurfaceController
    let onTogglePrompt: () -> Void
    let onDismissOverlaysForToggle: () -> Void
    let onClipFromFallbackSelection: (SourceTextSelection?) -> Void
    let onQuickClipFromFallbackSelection: (SourceTextSelection) -> Void
    let onScrollDismissOverlay: () -> Void

    static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.submission.id == rhs.submission.id && lhs.submission.testName == rhs.submission.testName
            && lhs.submission.sourceUrl == rhs.submission.sourceUrl && lhs.submission.taskType == rhs.submission.taskType
            && lhs.dataEpoch == rhs.dataEpoch && lhs.contentRevision == rhs.contentRevision
            && (lhs.review == nil) == (rhs.review == nil)
            && lhs.fallbackEssayBlocks == rhs.fallbackEssayBlocks && lhs.hasPromptOrChart == rhs.hasPromptOrChart
            && lhs.promptPopoverStore === rhs.promptPopoverStore && lhs.expansionStore === rhs.expansionStore
            && lhs.clipContext.isStructurallyEqual(to: rhs.clipContext)
            && lhs.fallbackSurfaceController === rhs.fallbackSurfaceController
    }

    @Environment(\.isIntentRevealActive) private var isSurfaceActive
    @StateObject private var readingFocusCoordinatorBox = UnobservedBox(ScrollReadingFocusCoordinator())
    @State private var scrollViewportHeight: CGFloat = 0
    @State private var hasUserScrolled = false

    private var readingFocusCoordinator: ScrollReadingFocusCoordinator { readingFocusCoordinatorBox.value }

    private static let scrollViewportSpace = "writingDraftScrollViewport"

    var body: some View {
        Group {
            if !(review?.sentences.isEmpty ?? true) {
                structuredSentenceStream
            } else if !fallbackEssayBlocks.isEmpty {
                fallbackEssaySurface.frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
            } else {
                VStack(alignment: .leading, spacing: 0) {
                    if hasPromptOrChart { draftHeaderRow(showCollapseAllSlot: false).reviewProseHeaderFrame() }
                    DSEmptyState("暂无正文")
                }
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .background(DS.Color.canvas)
        .reviewPaneHover(isSurfaceActive: isSurfaceActive, hoverState: readingFocusCoordinator.paneHoverState)
        .onChange(of: submission.id) { _, _ in resetScrollFocus() }
        .onDisappear { resetScrollFocus() }
    }

    private func resetScrollFocus() {
        hasUserScrolled = false
        readingFocusCoordinator.reset()
    }

    private var structuredSentenceStream: some View {
        let prepared = WritingDraftSentenceCache.prepared(
            for: submission.id, contentRevision: contentRevision, review: review
        )
        let clipSourceKey = WritingSentenceClipSourceKey(
            submissionId: submission.id,
            sourceTest: ReviewRecordHierarchy.writingClipSourceTest(for: submission),
            sourceUrl: submission.sourceUrl
        )
        let scope = AnyHashable(submission.id)
        let defaultIndex = review?.firstExpandableSentenceIndex
        let expandedIndices = expansionStore.expandedIndices(in: scope, defaultIndex: defaultIndex)

        return ReviewSentenceScrollPane(
            coordinateSpaceName: Self.scrollViewportSpace, coordinator: readingFocusCoordinator,
            expansionStore: expansionStore, scope: scope, clipContext: clipContext,
            scrollViewportHeight: $scrollViewportHeight, hasUserScrolled: $hasUserScrolled,
            onScrollDismissOverlay: onScrollDismissOverlay, scrollTargetId: { $0 }
        ) {
            VStack(alignment: .leading, spacing: 0) {
                draftHeaderRow(
                    showCollapseAllSlot: true, expandedCount: expandedIndices.count,
                    scope: scope, defaultIndex: defaultIndex
                )
                .padding(.bottom, DS.Space.s6)

                VStack(alignment: .leading, spacing: DS.Space.s6) {
                    ForEach(prepared.paragraphGroups) { group in
                        let lastIdx = group.sentences.last?.index
                        VStack(alignment: .leading, spacing: DS.Space.s3) {
                            ForEach(group.sentences) { sentence in
                                if let row = prepared.rowByIndex[sentence.index] {
                                    WritingSentenceRow(
                                        dataEpoch: dataEpoch, preparedRow: row, clipSourceKey: clipSourceKey,
                                        isExpanded: expandedIndices.contains(sentence.index) && row.isExpandable,
                                        isLast: sentence.index == lastIdx, clipContext: clipContext,
                                        scrollCoordinateSpace: Self.scrollViewportSpace,
                                        viewportHeight: hasUserScrolled ? scrollViewportHeight : 0,
                                        hasUserScrolled: hasUserScrolled, readingFocusCoordinator: readingFocusCoordinator,
                                        onToggle: {
                                            guard row.isExpandable else { return }
                                            onDismissOverlaysForToggle()
                                            expansionStore.toggle(sentence.index, in: scope, defaultIndex: defaultIndex)
                                        }
                                    )
                                    .equatable()
                                    .id(sentence.index)
                                }
                            }
                        }
                    }
                }
            }
        }
    }

    private func draftHeaderRow(
        showCollapseAllSlot: Bool, expandedCount: Int = 0,
        scope: AnyHashable = AnyHashable(Int64(0)), defaultIndex: Int? = nil
    ) -> some View {
        HStack(alignment: .center, spacing: DS.Space.s2) {
            Text("我的作答").font(DS.Font.title).foregroundStyle(DS.Color.ink).fixedSize()
            if hasPromptOrChart {
                WritingPromptTriggerButton(
                    store: promptPopoverStore, scrollState: readingFocusCoordinator.scrollState,
                    paneHoverState: readingFocusCoordinator.paneHoverState, onTogglePrompt: onTogglePrompt
                )
            }
            Spacer(minLength: DS.Space.s2)
            if showCollapseAllSlot {
                WritingCollapseAllButton(
                    paneHoverState: readingFocusCoordinator.paneHoverState,
                    readingFocusCoordinator: readingFocusCoordinator,
                    expandedCount: expandedCount
                ) {
                    onDismissOverlaysForToggle()
                    expansionStore.collapseAll(in: scope, defaultIndex: defaultIndex)
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .frame(height: DS.Space.primaryButtonHeight)
    }

    private var fallbackEssaySurface: some View {
        fallbackSurfaceController.updateActions(
            onSelectionChanged: onClipFromFallbackSelection,
            onQuickClipShortcut: onQuickClipFromFallbackSelection
        )
        return VStack(alignment: .leading, spacing: 0) {
            draftHeaderRow(showCollapseAllSlot: false)
                .padding(.top, DS.Space.splitInset)
                .padding(.horizontal, DS.Space.splitInset)
            SourceTextSurface(
                title: nil, blocks: fallbackEssayBlocks,
                highlightState: SourceTextHighlightState(clippedTexts: clipContext.clippedTexts),
                scrollRequest: nil, controller: fallbackSurfaceController, topContentInset: DS.Space.s6
            )
            .equatable()
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }

    private struct WritingPromptTriggerButton: View {
        @ObservedObject var store: WritingPromptPopoverStore
        @ObservedObject var scrollState: ScrollReadingFocusCoordinator.ScrollActivityState
        @ObservedObject var paneHoverState: ScrollReadingFocusCoordinator.PaneHoverState
        let onTogglePrompt: () -> Void

        var body: some View {
            let isScrolling = scrollState.isScrolling
            let isPaneHovered = paneHoverState.isHovered
            DSTextButton(
                "原题",
                icon: .textalignLeft, muted: true, isActive: store.isPromptPresented,
                tooltip: "查看原题", action: onTogglePrompt
            )
            .fixedSize()
            .intentReveal(isVisible: store.isPromptPresented || (isPaneHovered && !isScrolling))
        }
    }

    private struct WritingCollapseAllButton: View {
        @ObservedObject var paneHoverState: ScrollReadingFocusCoordinator.PaneHoverState
        let readingFocusCoordinator: ScrollReadingFocusCoordinator
        let expandedCount: Int
        let onCollapseAll: () -> Void

        var body: some View {
            let isCollapseAllVisible = expandedCount > 0 && (paneHoverState.isHovered || expandedCount > 1)
            DSTextButton("收起全部", muted: true, flushRail: .trailing, tooltip: "收起全部", action: onCollapseAll)
                .fixedSize()
                .intentReveal(isVisible: isCollapseAllVisible, suppressedBy: readingFocusCoordinator, fadeOutDelay: 0.0)
        }
    }
}

internal enum WritingDraftSentenceCache {
    struct PreparedSentenceRow {
        let sentence: WritingSentenceReview
        let display: PreparedSentenceDisplay
        let clippableTargets: [ReviewClippableTarget]
        let detailedInlineFixes: [WritingInlineFix]
        let trimmedRationale: String
        var isExpandable: Bool { display.isExpandable }
    }

    struct PreparedData {
        let paragraphGroups: [WritingParagraphSentenceGroup]
        let rowByIndex: [Int: PreparedSentenceRow]
        static let empty = PreparedData(paragraphGroups: [], rowByIndex: [:])
    }

    private struct CacheKey: Hashable {
        let submissionId: Int64
        let contentRevision: UInt64
    }

    private static let cache = BoundedValueCache<CacheKey, PreparedData>(countLimit: 4)

    static func prepared(for submissionId: Int64, contentRevision: UInt64, review: WritingReviewPayload?) -> PreparedData {
        guard let review, !review.sentences.isEmpty else { return .empty }
        return cache.getOrInsert(CacheKey(submissionId: submissionId, contentRevision: contentRevision)) {
            let rows = Dictionary(uniqueKeysWithValues: review.sentences.map { sentence -> (Int, PreparedSentenceRow) in
                let diff = ReviewInlineDiffBuilder.nsInlineDiff(original: sentence.original, fixes: sentence.inlineFixes)
                let targets = sentence.clippablePhrases.compactMap { item -> ReviewClippableTarget? in
                    item.phrase.dsNonEmpty.map {
                        .init(
                            phrase: $0, context: item.context.dsNonEmpty ?? sentence.band7Rewrite,
                            meaningHint: item.meaningHint.dsTrimmed
                        )
                    }
                }
                let corrected = diff.correctedSentence
                let hasCorrected = corrected != sentence.original
                var entries: [(title: String, text: String, hint: String)] = [
                    ("原句", sentence.original, sentence.hasRewrite ? sentence.band7Rewrite : sentence.rationale),
                ]
                if hasCorrected { entries.append(("修正句", corrected, sentence.rationale)) }
                if sentence.hasRewrite { entries.append(("升档句", sentence.band7Rewrite, sentence.rationale)) }

                var clipItems = entries.map {
                    ReviewExtraMenuItem(title: $0.title, text: $0.text, contextSentence: $0.text, noteHint: $0.hint)
                }
                if let primary = targets.first {
                    clipItems.append(.init(
                        title: "高分表达", text: primary.phrase, contextSentence: primary.context, noteHint: primary.meaningHint
                    ))
                }
                let detailedInlineFixes = sentence.detailedInlineFixes
                let trimmedRationale = sentence.rationale.dsTrimmed
                let isExpandable = sentence.hasRewrite || !trimmedRationale.isEmpty || !detailedInlineFixes.isEmpty
                let key = WritingSentenceDiffContentKey(index: sentence.index, original: sentence.original, fixes: sentence.inlineFixes)
                let candidates = hasCorrected ? [corrected, sentence.original] : [sentence.original]
                let display = PreparedSentenceDisplay(
                    rowId: AnyHashable(sentence.index), isExpandable: isExpandable, diffResult: diff,
                    contentKey: AnyHashable(key), contextCandidates: candidates,
                    menuExtras: ReviewSelectableContextMenuExtras(
                        clipItems: clipItems,
                        copyItems: entries.map { ReviewExtraMenuItem(title: $0.title, text: $0.text, contextSentence: $0.text) },
                        fallbackLookupTerm: targets.first?.phrase
                    )
                )
                return (sentence.index, PreparedSentenceRow(
                    sentence: sentence, display: display, clippableTargets: targets,
                    detailedInlineFixes: detailedInlineFixes, trimmedRationale: trimmedRationale
                ))
            })
            return PreparedData(paragraphGroups: review.sentencesGroupedByParagraph, rowByIndex: rows)
        }
    }
}

private struct WritingSentenceClipSourceKey: Equatable {
    let submissionId: Int64
    let sourceTest: String
    let sourceUrl: String
}

private struct WritingSentenceDiffContentKey: Hashable {
    let index: Int
    let original: String
    let fixes: [WritingInlineFix]
}

private struct WritingSentenceRow: View, Equatable {
    let dataEpoch: UInt64
    let preparedRow: WritingDraftSentenceCache.PreparedSentenceRow
    let clipSourceKey: WritingSentenceClipSourceKey
    let isExpanded: Bool
    let isLast: Bool
    let clipContext: ClippableTextContext
    let scrollCoordinateSpace: String
    let viewportHeight: CGFloat
    let hasUserScrolled: Bool
    let readingFocusCoordinator: ScrollReadingFocusCoordinator
    let onToggle: () -> Void

    private var clippedMatcher: ClippedTextMatcher { clipContext.clippedMatcher }

    static func == (lhs: WritingSentenceRow, rhs: WritingSentenceRow) -> Bool {
        lhs.isExpanded == rhs.isExpanded && lhs.isLast == rhs.isLast && lhs.dataEpoch == rhs.dataEpoch
            && lhs.preparedRow.sentence.index == rhs.preparedRow.sentence.index
            && lhs.clipSourceKey == rhs.clipSourceKey && lhs.clippedMatcher === rhs.clippedMatcher
            && lhs.hasUserScrolled == rhs.hasUserScrolled
            && (!lhs.hasUserScrolled || lhs.viewportHeight == rhs.viewportHeight)
            && lhs.scrollCoordinateSpace == rhs.scrollCoordinateSpace
            && lhs.readingFocusCoordinator === rhs.readingFocusCoordinator
            && lhs.clipContext.overlayAnchorRef === rhs.clipContext.overlayAnchorRef
            && lhs.clipContext.selectionCoordinator === rhs.clipContext.selectionCoordinator
    }

    private var sentence: WritingSentenceReview { preparedRow.sentence }

    var body: some View {
        ReviewSentenceRow(
            prepared: preparedRow.display, isExpanded: isExpanded, isLast: isLast,
            dataEpoch: Int(truncatingIfNeeded: dataEpoch), clip: clipContext,
            scrollCoordinateSpace: scrollCoordinateSpace, viewportHeight: viewportHeight,
            hasUserScrolled: hasUserScrolled, readingFocusCoordinator: readingFocusCoordinator, onToggle: onToggle
        ) { isActionRevealed in
            VStack(alignment: .leading, spacing: DS.Space.s6) {
                if sentence.hasRewrite || !preparedRow.trimmedRationale.isEmpty {
                    VStack(alignment: .leading, spacing: DS.Space.s3) {
                        if sentence.hasRewrite {
                            let primaryClipText = preparedRow.clippableTargets.first?.phrase ?? sentence.band7Rewrite
                            let isUpgradeClipped = clipContext.isPhraseClipped(primaryClipText)
                            HStack(alignment: .top, spacing: DS.Space.s2) {
                                ClippableText(
                                    sentence.band7Rewrite, style: .reading, clippableTargets: preparedRow.clippableTargets,
                                    menuTitle: "升档句", sentenceMenuTitle: "升档句", clip: clipContext
                                )
                                DSIconButton(
                                    isUpgradeClipped ? .frame5Filled : .frame5,
                                    label: isUpgradeClipped ? "取消收录" : "收入词句",
                                    tooltip: isUpgradeClipped ? "取消收录" : "收入词句",
                                    layout: .flushSlot,
                                    isActive: isUpgradeClipped
                                ) {
                                    toggleUpgradeClip()
                                }
                                .intentReveal(isVisible: isActionRevealed || isUpgradeClipped)
                            }
                        }
                        if !preparedRow.trimmedRationale.isEmpty {
                            ClippableText(preparedRow.trimmedRationale, tone: .secondary, clip: clipContext)
                        }
                    }
                }
                if !preparedRow.detailedInlineFixes.isEmpty {
                    WritingSentenceInlineFixesContent(fixes: preparedRow.detailedInlineFixes, clipContext: clipContext)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    private func toggleUpgradeClip() {
        let primary = preparedRow.clippableTargets.first
        let rawSel = primary?.phrase ?? sentence.band7Rewrite
        let rawCtx = primary?.context ?? sentence.band7Rewrite
        let rawHint = primary?.meaningHint ?? sentence.rationale
        guard let cleanSel = rawSel.dsNonEmpty, let cleanCtx = rawCtx.dsNonEmpty else { return }
        let range = StudyClip.resolveHighlightRange(selectedText: cleanSel, contextSentence: cleanCtx, start: 0, end: cleanSel.count)
        clipContext.onToggleDirectClip(.init(
            selectedText: cleanSel, contextSentence: cleanCtx, highlightStart: range.start,
            highlightEnd: range.end, noteHint: rawHint.dsTrimmed, anchorRect: .zero
        ))
    }
}

private struct WritingSentenceInlineFixesContent: View {
    let fixes: [WritingInlineFix]
    let clipContext: ClippableTextContext

    var body: some View {
        ReviewSentenceFixList(
            items: fixes.enumerated().map { offset, fix in
                ReviewSentenceFixItem(
                    id: "\(offset)|\(fix.id)", category: fix.category.displayName,
                    original: fix.originalSlice.dsTrimmed, replacement: fix.replacement.dsTrimmed,
                    note: fix.note.trimmingCharacters(in: .whitespacesAndNewlines)
                )
            },
            clipContext: clipContext
        )
    }
}
