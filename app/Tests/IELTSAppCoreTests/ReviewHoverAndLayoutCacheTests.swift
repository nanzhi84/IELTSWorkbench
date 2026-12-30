import AppKit
import Combine
import CoreGraphics
import Foundation
import IELTSViews
import SwiftUI
import XCTest

private struct LayoutProbeDriver: Layout {
    let onMeasure: (LayoutSubviews) -> CGSize
    let onPlace: (CGRect, ProposedViewSize, LayoutSubviews) -> Void

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        onMeasure(subviews)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        onPlace(bounds, proposal, subviews)
    }
}

private struct FixedSizeBox: View {
    let width: CGFloat
    let height: CGFloat

    var body: some View {
        Color.clear.frame(width: width, height: height)
    }
}

private final class LazyTextBuildCounter {
    var count = 0
}

private struct LazyClippableTextHostView: View {
    let contentKey: AnyHashable
    let text: String
    let clip: ClippableTextContext
    let counter: LazyTextBuildCounter
    let onTap: () -> Void

    var body: some View {
        ClippableText(
            contentKey: contentKey,
            lazyAttributed: {
                counter.count += 1
                return NSAttributedString(string: text)
            },
            menuTitle: "原文表达",
            clip: clip,
            onTap: onTap
        )
        .frame(width: 240, height: 32, alignment: .leading)
    }
}

final class ReviewHoverAndLayoutCacheTests: XCTestCase {
    @MainActor
    private func hostInOffscreenWindow<V: View>(
        _ rootView: V,
        size: CGSize
    ) -> (NSWindow, NSHostingView<V>) {
        _ = NSApplication.shared.setActivationPolicy(.prohibited)
        let window = NSWindow(
            contentRect: NSRect(x: -2400, y: -2400, width: size.width, height: size.height),
            styleMask: [.titled, .closable],
            backing: .buffered,
            defer: false
        )
        let hosting = NSHostingView(rootView: rootView)
        hosting.frame = NSRect(origin: .zero, size: size)
        window.contentView = hosting
        window.layoutIfNeeded()
        RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.05))
        window.layoutIfNeeded()
        return (window, hosting)
    }

    @MainActor
    func testComparisonRowHoverStoreIsolatesRowNotificationsAndClearsOnDeactivation() {
        let store = ComparisonRowHoverStore()
        var notifications: [Int: Int] = [:]
        var cancellables: Set<AnyCancellable> = []

        for rowId in 0..<5 {
            notifications[rowId] = 0
            store.state(for: rowId).objectWillChange
                .sink {
                    notifications[rowId, default: 0] += 1
                }
                .store(in: &cancellables)
        }

        // Hover row 1: only row 1 notifies.
        store.setHovered(true, for: 1)
        XCTAssertTrue(store.state(for: 1).isHovered)
        XCTAssertFalse(store.state(for: 0).isHovered)
        XCTAssertEqual(notifications[1], 1)
        XCTAssertEqual(notifications[0], 0)
        XCTAssertEqual(notifications[2], 0)

        // Redundant hover on row 1: 0 additional notifications.
        store.setHovered(true, for: 1)
        XCTAssertEqual(notifications[1], 1)

        // Move hover directly to row 3: row 1 clears and row 3 activates; siblings stay silent.
        store.setHovered(true, for: 3)
        XCTAssertFalse(store.state(for: 1).isHovered)
        XCTAssertTrue(store.state(for: 3).isHovered)
        XCTAssertEqual(notifications[1], 2)
        XCTAssertEqual(notifications[3], 1)
        XCTAssertEqual(notifications[0], 0)
        XCTAssertEqual(notifications[2], 0)
        XCTAssertEqual(notifications[4], 0)

        // Surface deactivation clears active hover state immediately.
        store.clearAll()
        XCTAssertFalse(store.state(for: 3).isHovered)
        XCTAssertEqual(notifications[3], 2)

        // Clearing again when nothing is hovered emits zero notifications.
        store.clearAll()
        XCTAssertEqual(notifications.values.reduce(0, +), 4)

        // Pruning drops retired row states.
        store.setHovered(true, for: 4)
        XCTAssertTrue(store.state(for: 4).isHovered)
        store.prune(keeping: [0, 1])
        XCTAssertEqual(store.trackedRowCount, 2)
        XCTAssertFalse(store.state(for: 4).isHovered)
    }

    @MainActor
    func testParaphraseTableLayoutReusesCacheOnNonStructuralUpdateAndInvalidatesOnStructuralOrWidthChange() {
        let baseLayout = ParaphraseTableLayout(
            showsHeader: true,
            headerLeft: "题干",
            headerRight: "原文同义替换",
            leftTexts: ["climate change", "renewable energy"],
            rightTexts: ["global warming", "clean power"],
            columnGap: 16,
            accessoryGap: 8,
            minLeft: 48,
            accessoryWidth: 28,
            stackedBreakpoint: 320
        )

        var didRunAssertions = false
        var countAfterInitialAndRepeat = -1
        var countAfterNonStructuralUpdate = -1
        var countAfterRightTextChange = -1
        var countAfterHeaderVisibilityChange = -1
        var countAfterStackedResize = -1
        var wasSideBySide = false
        var wasStacked = false
        var sideBySideHeight: CGFloat = 0
        var stackedHeight: CGFloat = 0

        // 3 header subviews + 2 rows * 6 subviews (tap + left + arrow + right + accessory + tracker) = 15 subviews.
        let driver = LayoutProbeDriver(
            onMeasure: { subviews in
                var cache = baseLayout.makeCache(subviews: subviews)
                return baseLayout.sizeThatFits(proposal: ProposedViewSize(width: 420, height: nil), subviews: subviews, cache: &cache)
            },
            onPlace: { bounds, _, subviews in
                guard !didRunAssertions else { return }
                didRunAssertions = true

                var cache = baseLayout.makeCache(subviews: subviews)
                let sideProposal = ProposedViewSize(width: 420, height: nil)
                let size1 = baseLayout.sizeThatFits(proposal: sideProposal, subviews: subviews, cache: &cache)
                let size2 = baseLayout.sizeThatFits(proposal: sideProposal, subviews: subviews, cache: &cache)
                XCTAssertEqual(size1, size2)
                baseLayout.placeSubviews(
                    in: CGRect(x: bounds.minX, y: bounds.minY, width: 420, height: size1.height),
                    proposal: sideProposal,
                    subviews: subviews,
                    cache: &cache
                )
                countAfterInitialAndRepeat = cache.measureCount
                wasSideBySide = !cache.isStacked
                sideBySideHeight = size1.height

                // Non-structural updateCache (same signature) must preserve cache.
                baseLayout.updateCache(&cache, subviews: subviews)
                let sizeAfterNoOp = baseLayout.sizeThatFits(proposal: sideProposal, subviews: subviews, cache: &cache)
                XCTAssertEqual(sizeAfterNoOp, size1)
                baseLayout.placeSubviews(
                    in: CGRect(x: bounds.minX, y: bounds.minY, width: 420, height: sizeAfterNoOp.height),
                    proposal: sideProposal,
                    subviews: subviews,
                    cache: &cache
                )
                countAfterNonStructuralUpdate = cache.measureCount

                // Structural change: rightTexts changes -> cache invalidates and re-measures once.
                let updatedTextLayout = ParaphraseTableLayout(
                    showsHeader: true,
                    headerLeft: "题干",
                    headerRight: "原文同义替换",
                    leftTexts: ["climate change", "renewable energy"],
                    rightTexts: ["global warming", "sustainable electricity"],
                    columnGap: 16,
                    accessoryGap: 8,
                    minLeft: 48,
                    accessoryWidth: 28,
                    stackedBreakpoint: 320
                )
                updatedTextLayout.updateCache(&cache, subviews: subviews)
                _ = updatedTextLayout.sizeThatFits(proposal: sideProposal, subviews: subviews, cache: &cache)
                countAfterRightTextChange = cache.measureCount

                // Structural change: showsHeader changes -> cache invalidates and re-measures once.
                let noHeaderLayout = ParaphraseTableLayout(
                    showsHeader: false,
                    headerLeft: "题干",
                    headerRight: "原文同义替换",
                    leftTexts: ["climate change", "renewable energy"],
                    rightTexts: ["global warming", "sustainable electricity"],
                    columnGap: 16,
                    accessoryGap: 8,
                    minLeft: 16,
                    accessoryWidth: 28,
                    stackedBreakpoint: 320
                )
                noHeaderLayout.updateCache(&cache, subviews: subviews)
                _ = noHeaderLayout.sizeThatFits(proposal: sideProposal, subviews: subviews, cache: &cache)
                countAfterHeaderVisibilityChange = cache.measureCount

                // Width change below stackedBreakpoint (< 320pt) -> re-measures in stacked mode.
                let stackedProposal = ProposedViewSize(width: 280, height: nil)
                let stackedSize = baseLayout.sizeThatFits(proposal: stackedProposal, subviews: subviews, cache: &cache)
                countAfterStackedResize = cache.measureCount
                wasStacked = cache.isStacked
                stackedHeight = stackedSize.height
            }
        ) {
            ForEach(0..<15, id: \.self) { _ in
                FixedSizeBox(width: 80, height: 22)
            }
        }

        let (window, _) = hostInOffscreenWindow(driver, size: CGSize(width: 440, height: 320))
        withExtendedLifetime(window) {
            XCTAssertTrue(didRunAssertions)
            XCTAssertEqual(countAfterInitialAndRepeat, 1)
            XCTAssertEqual(countAfterNonStructuralUpdate, 1)
            XCTAssertEqual(countAfterRightTextChange, 2)
            XCTAssertEqual(countAfterHeaderVisibilityChange, 3)
            XCTAssertEqual(countAfterStackedResize, 4)
            XCTAssertTrue(wasSideBySide)
            XCTAssertTrue(wasStacked)
            XCTAssertGreaterThan(stackedHeight, sideBySideHeight)
        }
    }

    @MainActor
    func testReviewFixRowLayoutReusesCacheOnNonStructuralUpdateAndInvalidatesOnStructuralOrWidthChange() {
        let initialSig = ReviewFixRowLayout.ContentSignature(
            category: "词汇",
            original: "very big",
            replacement: "substantial",
            isHighlightOnly: false,
            tip: "",
            note: "Use more formal academic vocabulary.",
            showsClip: true
        )
        let baseLayout = ReviewFixRowLayout(railWidth: 56, contentSignature: initialSig)

        var didRunAssertions = false
        var countAfterInitial = -1
        var countAfterNonStructuralUpdate = -1
        var countAfterRailWidthChange = -1
        var countAfterContentChange = -1
        var countAfterStackedResize = -1
        var wasSideBySide = false
        var wasStacked = false
        var sideBySideHeight: CGFloat = 0
        var stackedHeight: CGFloat = 0

        let driver = LayoutProbeDriver(
            onMeasure: { subviews in
                var cache = baseLayout.makeCache(subviews: subviews)
                return baseLayout.sizeThatFits(proposal: ProposedViewSize(width: 420, height: nil), subviews: subviews, cache: &cache)
            },
            onPlace: { bounds, _, subviews in
                guard !didRunAssertions else { return }
                didRunAssertions = true

                var cache = baseLayout.makeCache(subviews: subviews)
                let sideProposal = ProposedViewSize(width: 420, height: nil)
                let size1 = baseLayout.sizeThatFits(proposal: sideProposal, subviews: subviews, cache: &cache)
                baseLayout.placeSubviews(
                    in: CGRect(x: bounds.minX, y: bounds.minY, width: 420, height: size1.height),
                    proposal: sideProposal,
                    subviews: subviews,
                    cache: &cache
                )
                countAfterInitial = cache.measureCount
                wasSideBySide = !cache.isStacked
                sideBySideHeight = size1.height

                // Non-structural updateCache (e.g. hover toggle) preserves cache.
                baseLayout.updateCache(&cache, subviews: subviews)
                let size2 = baseLayout.sizeThatFits(proposal: sideProposal, subviews: subviews, cache: &cache)
                XCTAssertEqual(size2, size1)
                countAfterNonStructuralUpdate = cache.measureCount

                // Changing railWidth invalidates cache.
                let widerRailLayout = ReviewFixRowLayout(railWidth: 64, contentSignature: initialSig)
                widerRailLayout.updateCache(&cache, subviews: subviews)
                _ = widerRailLayout.sizeThatFits(proposal: sideProposal, subviews: subviews, cache: &cache)
                countAfterRailWidthChange = cache.measureCount

                // Changing row content signature invalidates cache.
                let updatedSig = ReviewFixRowLayout.ContentSignature(
                    category: "词汇",
                    original: "very big",
                    replacement: "considerable",
                    isHighlightOnly: false,
                    tip: "",
                    note: "Use more formal academic vocabulary.",
                    showsClip: true
                )
                let updatedContentLayout = ReviewFixRowLayout(railWidth: 64, contentSignature: updatedSig)
                updatedContentLayout.updateCache(&cache, subviews: subviews)
                _ = updatedContentLayout.sizeThatFits(proposal: sideProposal, subviews: subviews, cache: &cache)
                countAfterContentChange = cache.measureCount

                // Narrowing below 320pt invalidates cache and switches to stacked mode.
                let stackedProposal = ProposedViewSize(width: 280, height: nil)
                let stackedSize = updatedContentLayout.sizeThatFits(proposal: stackedProposal, subviews: subviews, cache: &cache)
                countAfterStackedResize = cache.measureCount
                wasStacked = cache.isStacked
                stackedHeight = stackedSize.height
            }
        ) {
            FixedSizeBox(width: 44, height: 20)
            FixedSizeBox(width: 220, height: 36)
        }

        let (window, _) = hostInOffscreenWindow(driver, size: CGSize(width: 440, height: 180))
        withExtendedLifetime(window) {
            XCTAssertTrue(didRunAssertions)
            XCTAssertEqual(countAfterInitial, 1)
            XCTAssertEqual(countAfterNonStructuralUpdate, 1)
            XCTAssertEqual(countAfterRailWidthChange, 2)
            XCTAssertEqual(countAfterContentChange, 3)
            XCTAssertEqual(countAfterStackedResize, 4)
            XCTAssertTrue(wasSideBySide)
            XCTAssertTrue(wasStacked)
            XCTAssertGreaterThan(stackedHeight, sideBySideHeight)
        }
    }

    @MainActor
    func testLazyAttributedClippableTextWithOnTapSkipsBuilderWhenContentKeyIsUnchanged() {
        let anchorRef = ReviewOverlayAnchorRef()
        let selectionCoordinator = ReviewTextSelectionCoordinator()
        let clip = ClippableTextContext(
            clippedTexts: [],
            overlayAnchorRef: anchorRef,
            selectionCoordinator: selectionCoordinator,
            onClipSelection: { _ in },
            onQuickClip: { _ in },
            onClearSelection: {},
            onLookUp: { _, _ in }
        )
        let counter = LazyTextBuildCounter()

        let initialView = LazyClippableTextHostView(
            contentKey: AnyHashable("1|0|global warming"),
            text: "global warming",
            clip: clip,
            counter: counter,
            onTap: {}
        )
        let (window, hosting) = hostInOffscreenWindow(initialView, size: CGSize(width: 260, height: 48))
        withExtendedLifetime(window) {
            let countAfterMount = counter.count
            XCTAssertEqual(countAfterMount, 1)

            // Re-rendering with the exact same contentKey must not re-invoke lazyAttributed.
            hosting.rootView = LazyClippableTextHostView(
                contentKey: AnyHashable("1|0|global warming"),
                text: "global warming",
                clip: clip,
                counter: counter,
                onTap: {}
            )
            window.layoutIfNeeded()
            RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.05))
            XCTAssertEqual(counter.count, countAfterMount)

            // Changing contentKey (e.g. hover accent active) must invoke lazyAttributed once.
            hosting.rootView = LazyClippableTextHostView(
                contentKey: AnyHashable("1|1|global warming"),
                text: "global warming",
                clip: clip,
                counter: counter,
                onTap: {}
            )
            window.layoutIfNeeded()
            RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.05))
            XCTAssertEqual(counter.count, countAfterMount + 1)
        }
    }
}
