import AppKit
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

/// Flat click-to-expand sentence row shared by `WritingDraftPaperView` and `SpeakingUserAttemptPaneView`.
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
                    hasUserScrolled: hasUserScrolled, coordinator: readingFocusCoordinator, content: expansion
                )
                .padding(DS.Space.s6)
                .background(RoundedRectangle(cornerRadius: DS.Radius.r12, style: .continuous).fill(DS.Color.surface))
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
            attributedText: prepared.diffResult.attributed, contentKey: prepared.contentKey,
            clippableTargets: [], clippedTexts: clip.clippedTexts,
            contextMode: .preferredSentences(prepared.contextCandidates),
            wholeUnitMenuTitle: "原句", sentenceMenuTitle: "所在原句", menuExtras: prepared.menuExtras,
            overlayAnchorRef: clip.overlayAnchorRef, selectionCoordinator: clip.selectionCoordinator,
            onTap: prepared.isExpandable ? onToggle : nil,
            onClipSelection: { clip.onClipSelection(sanitize($0)) },
            onQuickClip: { clip.onQuickClip(sanitize($0)) },
            onClearSelection: clip.onClearSelection, onLookUp: clip.onLookUp
        )
        .frame(maxWidth: .infinity, alignment: .leading)
        .background {
            Group {
                if prepared.isExpandable && isRowHovered {
                    SentenceHoverFill(coordinator: readingFocusCoordinator)
                } else {
                    Color.clear
                }
            }
            .padding(.horizontal, -DS.Space.s3).padding(.vertical, -DS.Space.s1)
            .contentShape(RoundedRectangle(cornerRadius: DS.Radius.r8, style: .continuous))
            .onTapGesture {
                if prepared.isExpandable { onToggle() } else { clip.clearSelectionAndOverlay() }
            }
        }
        .contentShape(DSOutsetRoundedRectShape(cornerRadius: DS.Radius.r8, horizontalOutset: DS.Space.s3, verticalOutset: DS.Space.s1))
        .onHover { hovering in
            guard prepared.isExpandable else { return }
            if isRowHovered != hovering { isRowHovered = hovering }
            if hovering { readingFocusCoordinator.hoveredRowId = prepared.rowId }
            else if readingFocusCoordinator.hoveredRowId == prepared.rowId { readingFocusCoordinator.hoveredRowId = nil }
        }
    }
}

private struct SentenceHoverFill: View {
    @ObservedObject var coordinator: ScrollReadingFocusCoordinator
    var body: some View {
        RoundedRectangle(cornerRadius: DS.Radius.r8, style: .continuous)
            .fill(coordinator.isScrolling ? Color.clear : DS.Color.fillHover)
    }
}

private struct ObservedSentenceExpansion<Content: View>: View {
    let rowId: AnyHashable
    let isRowHovered: Bool
    let scrollCoordinateSpace: String
    let viewportHeight: CGFloat
    let hasUserScrolled: Bool
    @ObservedObject var coordinator: ScrollReadingFocusCoordinator
    let content: (_ isActionRevealed: Bool) -> Content
    @State private var isBlockHovered = false

    var body: some View {
        let suppressed = coordinator.isScrolling
        let baseRevealed = !suppressed && (
            isRowHovered || (hasUserScrolled && coordinator.shouldRevealControls(for: rowId, isSelected: false))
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
    }
}

extension ClippableTextContext {
    @MainActor
    func clearSelectionAndOverlay() {
        selectionCoordinator.clearSelection()
        onClearSelection()
    }
}

enum ReviewClickAnchorResolver {
    @MainActor
    static func resolveClickAnchorRect(in overlayAnchorRef: ReviewOverlayAnchorRef) -> CGRect {
        let hitSize = DS.Space.iconHitSize
        guard let anchorView = overlayAnchorRef.anchorView, let window = anchorView.window,
              anchorView.bounds.width.isFinite, anchorView.bounds.height.isFinite,
              anchorView.bounds.width > 0, anchorView.bounds.height > 0
        else { return CGRect(x: 240, y: 180, width: hitSize, height: hitSize) }
        let localPoint = anchorView.convert(window.convertPoint(fromScreen: NSEvent.mouseLocation), from: nil)
        let topDownY = anchorView.isFlipped ? localPoint.y : (anchorView.bounds.height - localPoint.y)
        if anchorView.bounds.insetBy(dx: -160, dy: -160).contains(localPoint) {
            let half = hitSize * 0.5
            return CGRect(
                x: min(max(localPoint.x - half, 0), max(0, anchorView.bounds.width - hitSize)),
                y: min(max(topDownY - half, 0), max(0, anchorView.bounds.height - hitSize)),
                width: hitSize, height: hitSize
            )
        }
        return CGRect(
            x: max(120, min(anchorView.bounds.width - hitSize - DS.Space.splitInset, anchorView.bounds.width * 0.72)),
            y: max(80, anchorView.bounds.height * 0.35), width: hitSize, height: hitSize
        )
    }
}
