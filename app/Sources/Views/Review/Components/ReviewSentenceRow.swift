import AppKit
import IELTSData
import SwiftUI

struct PreparedSentenceDisplay: Equatable, @unchecked Sendable {
    let rowId: AnyHashable
    let isExpandable: Bool
    let diffResult: ReviewInlineDiffBuilder.NSInlineDiffResult
    let contentKey: AnyHashable
    let contextCandidates: [String]
    var menuExtras: ReviewSelectableContextMenuExtras? = nil

    static func == (lhs: PreparedSentenceDisplay, rhs: PreparedSentenceDisplay) -> Bool {
        lhs.rowId == rhs.rowId && lhs.isExpandable == rhs.isExpandable
            && lhs.contentKey == rhs.contentKey && lhs.contextCandidates == rhs.contextCandidates && lhs.menuExtras == rhs.menuExtras
    }
}

struct ReviewSentenceRow<Expansion: View>: View, Equatable {
    let prepared: PreparedSentenceDisplay
    let isExpanded: Bool
    let isLast: Bool
    let dataEpoch: Int
    let clip: ClippableTextContext
    let scrollCoordinateSpace: String
    var viewportHeight: CGFloat = 0
    var hasUserScrolled = false
    let readingFocusCoordinator: ScrollReadingFocusCoordinator
    let onToggle: () -> Void
    @ViewBuilder let expansion: (_ isActionRevealed: Bool) -> Expansion

    @Environment(\.observabilityRecorder) private var envRecorder
    @Environment(\.obsScreen) private var obsScreen
    @Environment(\.obsEntityContext) private var obsEntityContext
    @State private var isRowHovered = false

    static func == (lhs: ReviewSentenceRow, rhs: ReviewSentenceRow) -> Bool {
        lhs.isExpanded == rhs.isExpanded && lhs.isLast == rhs.isLast && lhs.dataEpoch == rhs.dataEpoch
            && lhs.prepared.rowId == rhs.prepared.rowId
            && lhs.prepared.isExpandable == rhs.prepared.isExpandable && lhs.prepared.contentKey == rhs.prepared.contentKey
            && lhs.clip.isStructurallyEqual(to: rhs.clip) && lhs.hasUserScrolled == rhs.hasUserScrolled
            && (!lhs.hasUserScrolled || lhs.viewportHeight == rhs.viewportHeight)
            && lhs.scrollCoordinateSpace == rhs.scrollCoordinateSpace && lhs.readingFocusCoordinator === rhs.readingFocusCoordinator
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            sentenceBody
            SentenceRevealDrawer(isExpanded: isExpanded && prepared.isExpandable) {
                ObservedSentenceExpansion(
                    rowId: prepared.rowId, isRowHovered: isRowHovered,
                    scrollCoordinateSpace: scrollCoordinateSpace, viewportHeight: viewportHeight,
                    hasUserScrolled: hasUserScrolled, coordinator: readingFocusCoordinator,
                    scrollState: readingFocusCoordinator.scrollState,
                    rowRevealState: readingFocusCoordinator.rowRevealState(for: prepared.rowId),
                    content: expansion
                )
                .padding(DS.Space.s6)
                .background { RoundedRectangle(cornerRadius: DS.Radius.r12, style: .continuous).fill(DS.Color.surface) }
                .padding(.top, DS.Space.s2)
                .padding(.bottom, isLast ? 0 : DS.Space.s3)
            }
        }
    }

    private var sentenceBody: some View {
        let sanitize: (ReviewClipSelectionPayload) -> ReviewClipSelectionPayload = {
            ReviewInlineDiffBuilder.sanitizeClipPayload($0, diffResult: prepared.diffResult)
        }
        return ReviewSelectableTextView(
            contentSource: .attributed(prepared.diffResult.attributed), contentKey: prepared.contentKey,
            clippedTexts: clip.clippedTexts, contextMode: .preferredSentences(prepared.contextCandidates),
            wholeUnitMenuTitle: "原句", sentenceMenuTitle: "所在原句", menuExtras: prepared.menuExtras,
            overlayAnchorRef: clip.overlayAnchorRef, selectionCoordinator: clip.selectionCoordinator,
            onTap: prepared.isExpandable ? handleToggle : nil,
            onClipSelection: { clip.onClipSelection(sanitize($0)) },
            onQuickClip: { clip.onQuickClip(sanitize($0)) },
            onClearSelection: clip.onClearSelection, onLookUp: clip.onLookUp
        )
        .frame(maxWidth: .infinity, alignment: .leading)
        .background {
            Group {
                if prepared.isExpandable && isRowHovered {
                    SentenceHoverFill(scrollState: readingFocusCoordinator.scrollState)
                } else {
                    Color.clear
                }
            }
            .padding(.horizontal, -DS.Space.s3).padding(.vertical, -DS.Space.s1)
            .contentShape(RoundedRectangle(cornerRadius: DS.Radius.r8, style: .continuous))
            .onTapGesture {
                if prepared.isExpandable { handleToggle() } else { handleClearSelection() }
            }
        }
        .contentShape(DSOutsetRoundedRectShape(cornerRadius: DS.Radius.r8, horizontalOutset: DS.Space.s3, verticalOutset: DS.Space.s1))
        .onHover { hovering in
            guard prepared.isExpandable else { return }
            if isRowHovered != hovering { isRowHovered = hovering }
            if hovering { readingFocusCoordinator.hoveredRowId = prepared.rowId }
            else if readingFocusCoordinator.hoveredRowId == prepared.rowId { readingFocusCoordinator.hoveredRowId = nil }
        }
        .accessibilityValue(prepared.isExpandable ? (isExpanded ? "已展开" : "已收起") : "")
        .accessibilityHint(prepared.isExpandable ? (isExpanded ? "收起句子解析" : "展开句子解析") : "")
    }

    private func handleToggle() {
        let recorder = envRecorder ?? ObservabilityLifecycleBridge.shared.recorder
        let nextExpanded = !isExpanded
        var meta = obsEntityContext
        meta["action"] = nextExpanded ? "expand_sentence" : "collapse_sentence"
        meta["expanded"] = nextExpanded ? "1" : "0"
        meta["row_id"] = "\(prepared.rowId)"
        let (entityType, entityId) = ObsContextHelper.resolveEntity(from: meta)
        recorder?.recordClick(
            controlId: nextExpanded ? "review_sentence_expand" : "review_sentence_collapse",
            surface: obsScreen,
            eventType: .uiClick,
            entityType: entityType ?? "review_sentence",
            entityId: entityId ?? "\(prepared.rowId)",
            meta: meta
        )
        onToggle()
    }

    private func handleClearSelection() {
        let recorder = envRecorder ?? ObservabilityLifecycleBridge.shared.recorder
        var meta = obsEntityContext
        meta["row_id"] = "\(prepared.rowId)"
        let (entityType, entityId) = ObsContextHelper.resolveEntity(from: meta)
        recorder?.recordClick(
            controlId: "review_sentence_clear_selection",
            surface: obsScreen,
            eventType: .uiClick,
            entityType: entityType ?? "review_sentence",
            entityId: entityId ?? "\(prepared.rowId)",
            meta: meta
        )
        clip.clearSelectionAndOverlay()
    }
}

private struct SentenceHoverFill: View {
    @ObservedObject var scrollState: ScrollReadingFocusCoordinator.ScrollActivityState
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        let isVisible = !scrollState.isScrolling
        RoundedRectangle(cornerRadius: DS.Radius.r8, style: .continuous)
            .fill(isVisible ? DS.Color.fillHover : Color.clear)
            .animation(DS.Motion.hoverAnimation(reduceMotion: reduceMotion), value: isVisible)
    }
}

private struct ObservedSentenceExpansion<Content: View>: View {
    let rowId: AnyHashable
    let isRowHovered: Bool
    let scrollCoordinateSpace: String
    let viewportHeight: CGFloat
    let hasUserScrolled: Bool
    let coordinator: ScrollReadingFocusCoordinator
    @ObservedObject var scrollState: ScrollReadingFocusCoordinator.ScrollActivityState
    @ObservedObject var rowRevealState: ScrollReadingFocusCoordinator.RowRevealState
    let content: (_ isActionRevealed: Bool) -> Content
    @State private var isBlockHovered = false

    var body: some View {
        let suppressed = scrollState.isScrolling
        let baseRevealed = !suppressed && (
            isRowHovered || (hasUserScrolled && rowRevealState.isRevealed)
        )
        IntentRevealContainer(isSelectedOrActive: false, isSuppressed: suppressed, proximityOutset: 48) { isProximityRevealed in
            content(!suppressed && (baseRevealed || isBlockHovered || isProximityRevealed))
                .frame(maxWidth: .infinity, alignment: .leading)
                .onHover { hovering in
                    if isBlockHovered != hovering { isBlockHovered = hovering }
                    if hovering { coordinator.hoveredRowId = rowId }
                    else if coordinator.hoveredRowId == rowId && !isRowHovered { coordinator.hoveredRowId = nil }
                }
        }
        .background {
            if hasUserScrolled {
                ReviewScrollFocusRowReporter(
                    rowId: rowId, coordinateSpaceName: scrollCoordinateSpace, viewportHeight: viewportHeight, coordinator: coordinator
                )
            }
        }
        .onDisappear {
            coordinator.pruneRetiredRowRevealChannels()
        }
    }
}

extension ClippableTextContext {
    @MainActor
    func clearSelectionAndOverlay() {
        selectionCoordinator.clearSelection()
        onClearSelection()
    }
}
