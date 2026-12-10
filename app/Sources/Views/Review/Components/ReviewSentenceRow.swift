import AppKit
import SwiftUI

public struct PreparedSentenceDisplay: Equatable, @unchecked Sendable {
    public let rowId: AnyHashable
    public let index: Int
    public let isExpandable: Bool
    public let diffResult: ReviewInlineDiffBuilder.NSInlineDiffResult
    public let contentKey: AnyHashable
    public let contextCandidates: [String]
    public var menuExtras: ReviewSelectableContextMenuExtras? = nil

    public static func == (lhs: PreparedSentenceDisplay, rhs: PreparedSentenceDisplay) -> Bool {
        lhs.rowId == rhs.rowId && lhs.index == rhs.index && lhs.isExpandable == rhs.isExpandable
            && lhs.contentKey == rhs.contentKey && lhs.contextCandidates == rhs.contextCandidates && lhs.menuExtras == rhs.menuExtras
    }
}

/// Flat click-to-expand sentence row shared by `WritingDraftPaperView` and `SpeakingUserAttemptPaneView`.
public struct ReviewSentenceRow<Expansion: View>: View, Equatable {
    let prepared: PreparedSentenceDisplay
    let isExpanded: Bool
    let isLast: Bool
    let dataEpoch: Int
    let clip: ClippableTextContext?
    var scrollCoordinateSpace: String? = nil
    var viewportHeight: CGFloat = 0
    var hasUserScrolled = false
    var readingFocusCoordinator: ScrollReadingFocusCoordinator? = nil
    let onToggle: () -> Void
    @ViewBuilder let expansion: (_ isActionRevealed: Bool) -> Expansion

    @State private var isRowHovered = false

    public static func == (lhs: ReviewSentenceRow, rhs: ReviewSentenceRow) -> Bool {
        lhs.isExpanded == rhs.isExpanded && lhs.isLast == rhs.isLast && lhs.dataEpoch == rhs.dataEpoch
            && lhs.prepared.rowId == rhs.prepared.rowId && lhs.prepared.index == rhs.prepared.index
            && lhs.prepared.isExpandable == rhs.prepared.isExpandable && lhs.prepared.contentKey == rhs.prepared.contentKey
            && ReviewClipEquality.equal(lhs.clip, rhs.clip) && lhs.hasUserScrolled == rhs.hasUserScrolled
            && (!lhs.hasUserScrolled || lhs.viewportHeight == rhs.viewportHeight)
            && lhs.scrollCoordinateSpace == rhs.scrollCoordinateSpace && lhs.readingFocusCoordinator === rhs.readingFocusCoordinator
    }

    public var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            sentenceBody
            SentenceRevealDrawer(isExpanded: isExpanded && prepared.isExpandable) {
                Group {
                    if let coordinator = readingFocusCoordinator {
                        ObservedSentenceExpansion(
                            rowId: prepared.rowId, isRowHovered: isRowHovered,
                            scrollCoordinateSpace: scrollCoordinateSpace, viewportHeight: viewportHeight,
                            hasUserScrolled: hasUserScrolled, coordinator: coordinator, content: expansion
                        )
                    } else {
                        expansion(isRowHovered).frame(maxWidth: .infinity, alignment: .leading)
                    }
                }
                .padding(DS.Space.s6)
                .background(RoundedRectangle(cornerRadius: DS.Radius.r12, style: .continuous).fill(DS.Color.surface))
                .padding(.top, DS.Space.s2)
                .padding(.bottom, isLast ? 0 : DS.Space.s3)
            }
        }
    }

    private var sentenceBody: some View {
        Group {
            if let clip {
                let sanitize: (ReviewClipSelectionPayload) -> ReviewClipSelectionPayload = {
                    ReviewInlineDiffBuilder.sanitizeClipPayload($0, diffResult: prepared.diffResult)
                }
                ReviewSelectableTextView(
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
            } else {
                ClippableText(
                    attributed: prepared.diffResult.attributed, contentKey: prepared.contentKey,
                    menuTitle: "原句", fillsWidth: true, clip: nil, onTap: prepared.isExpandable ? onToggle : nil
                )
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .background {
            Group {
                if prepared.isExpandable && isRowHovered {
                    if let readingFocusCoordinator {
                        SentenceHoverFill(coordinator: readingFocusCoordinator)
                    } else {
                        RoundedRectangle(cornerRadius: DS.Radius.r8, style: .continuous).fill(DS.Color.fillHover)
                    }
                } else {
                    Color.clear
                }
            }
            .padding(.horizontal, -DS.Space.s3).padding(.vertical, -DS.Space.s1)
            .contentShape(RoundedRectangle(cornerRadius: DS.Radius.r8, style: .continuous))
            .onTapGesture {
                if prepared.isExpandable { onToggle() } else {
                    clip?.selectionCoordinator.clearSelection()
                    clip?.onClearSelection()
                }
            }
        }
        .contentShape(DSOutsetRoundedRectShape(cornerRadius: DS.Radius.r8, horizontalOutset: DS.Space.s3, verticalOutset: DS.Space.s1))
        .onHover { hovering in
            guard prepared.isExpandable else { return }
            if isRowHovered != hovering { isRowHovered = hovering }
            if let coordinator = readingFocusCoordinator {
                if hovering { coordinator.hoveredRowId = prepared.rowId }
                else if coordinator.hoveredRowId == prepared.rowId { coordinator.hoveredRowId = nil }
            }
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
    let scrollCoordinateSpace: String?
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
            if hasUserScrolled, let space = scrollCoordinateSpace {
                ReviewScrollFocusRowReporter(
                    rowId: rowId, coordinateSpaceName: space, viewportHeight: viewportHeight, coordinator: coordinator
                )
            }
        }
    }
}

public enum ReviewClickAnchorResolver {
    @MainActor
    public static func resolveClickAnchorRect(
        in overlayAnchorRef: ReviewOverlayAnchorRef, fallbackInset: CGFloat = DS.Space.splitInset
    ) -> CGRect {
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
            x: max(120, min(anchorView.bounds.width - hitSize - fallbackInset, anchorView.bounds.width * 0.72)),
            y: max(80, anchorView.bounds.height * 0.35), width: hitSize, height: hitSize
        )
    }
}
