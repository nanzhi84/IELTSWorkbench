import Combine
import CoreGraphics
import IELTSViews
import XCTest

final class ScrollReadingFocusCoordinatorTests: XCTestCase {
    @MainActor
    private final class CoordinatorTestHarness {
        let coordinator = ScrollReadingFocusCoordinator()
        private(set) var coarseBroadcastCount = 0
        private(set) var scrollNotificationCount = 0
        private(set) var channels: [Int: ScrollReadingFocusCoordinator.RowRevealState] = [:]
        private(set) var rowNotifications: [Int: Int] = [:]
        private var cancellables: Set<AnyCancellable> = []

        init(rowCount: Int, scrollSubscriberCount: Int = 1) {
            coordinator.objectWillChange
                .sink { [weak self] _ in
                    self?.coarseBroadcastCount += 1
                }
                .store(in: &cancellables)

            for _ in 0..<scrollSubscriberCount {
                coordinator.scrollState.objectWillChange
                    .sink { [weak self] _ in
                        self?.scrollNotificationCount += 1
                    }
                    .store(in: &cancellables)
            }

            for idx in 0..<rowCount {
                let channel = coordinator.rowRevealState(for: AnyHashable(idx))
                channels[idx] = channel
                rowNotifications[idx] = 0
                channel.objectWillChange
                    .sink { [weak self] _ in
                        self?.rowNotifications[idx, default: 0] += 1
                    }
                    .store(in: &cancellables)
            }
        }
    }

    @MainActor
    func testHoverTransitionsNotifyOnlyAffectedRowsAndNeverBroadcastCoarseObjectWillChange() {
        let rowCount = 60
        let scrollSubscriberCount = 20
        let baselineCoarseWakeupsPerEvent = rowCount + scrollSubscriberCount
        let harness = CoordinatorTestHarness(rowCount: rowCount, scrollSubscriberCount: scrollSubscriberCount)
        let coordinator = harness.coordinator

        // First hover: nil -> row 0 (1 row affected)
        coordinator.hoveredRowId = AnyHashable(0)
        XCTAssertEqual(harness.coarseBroadcastCount, 0)
        XCTAssertEqual(harness.scrollNotificationCount, 0)
        XCTAssertEqual(harness.rowNotifications.values.reduce(0, +), 1)
        XCTAssertEqual(harness.rowNotifications[0], 1)
        XCTAssertTrue(harness.channels[0]?.isRevealed ?? false)
        XCTAssertTrue(coordinator.shouldRevealControls(for: AnyHashable(0)))

        // Redundant hover on same row: 0 wakeups
        coordinator.hoveredRowId = AnyHashable(0)
        XCTAssertEqual(harness.rowNotifications.values.reduce(0, +), 1)

        // Sweep hover across 10 rows: at most 2 rows wake up per transition (vs 80 under coarse broadcast)
        var maxWakeupsPerTransition = 0
        for nextIdx in 1...10 {
            let beforeTotal = harness.rowNotifications.values.reduce(0, +)
            coordinator.hoveredRowId = AnyHashable(nextIdx)
            let delta = harness.rowNotifications.values.reduce(0, +) - beforeTotal
            maxWakeupsPerTransition = max(maxWakeupsPerTransition, delta)
            XCTAssertEqual(delta, 2)
            XCTAssertFalse(harness.channels[nextIdx - 1]?.isRevealed ?? true)
            XCTAssertTrue(harness.channels[nextIdx]?.isRevealed ?? false)
        }

        XCTAssertLessThanOrEqual(maxWakeupsPerTransition, 2)
        XCTAssertLessThan(maxWakeupsPerTransition, baselineCoarseWakeupsPerEvent)
        XCTAssertEqual(harness.scrollNotificationCount, 0)
        XCTAssertEqual(harness.coarseBroadcastCount, 0)

        // Clear hover: row 10 -> nil (1 row affected)
        let beforeClear = harness.rowNotifications.values.reduce(0, +)
        coordinator.hoveredRowId = nil
        XCTAssertEqual(harness.rowNotifications.values.reduce(0, +) - beforeClear, 1)
        XCTAssertFalse(harness.channels[10]?.isRevealed ?? true)
        XCTAssertEqual(harness.scrollNotificationCount, 0)
        XCTAssertEqual(harness.coarseBroadcastCount, 0)

        // Unaffected rows (11..<60) were never notified
        for idx in 11..<rowCount {
            XCTAssertEqual(harness.rowNotifications[idx], 0)
        }
    }

    @MainActor
    func testScrollStartAndSettleNotifyScrollChannelAndUpdateReadingFocusRow() async throws {
        let harness = CoordinatorTestHarness(rowCount: 5)
        let coordinator = harness.coordinator

        // Report frames so targetY = 450 / 3 = 150 intersects row 1.
        coordinator.reportRowFrame(id: AnyHashable(0), frame: CGRect(x: 0, y: 0, width: 400, height: 100), viewportHeight: 450)
        coordinator.reportRowFrame(id: AnyHashable(1), frame: CGRect(x: 0, y: 120, width: 400, height: 100), viewportHeight: 450)
        coordinator.reportRowFrame(id: AnyHashable(2), frame: CGRect(x: 0, y: 260, width: 400, height: 100), viewportHeight: 450)

        coordinator.hoveredRowId = AnyHashable(0)
        XCTAssertTrue(harness.channels[0]?.isRevealed ?? false)
        XCTAssertEqual(harness.rowNotifications[0], 1)

        // Start scrolling: scrollState fires once, hovered row 0 hides.
        coordinator.reportScrollActivity()
        XCTAssertTrue(coordinator.isScrolling)
        XCTAssertTrue(coordinator.scrollState.isScrolling)
        XCTAssertEqual(harness.scrollNotificationCount, 1)
        XCTAssertFalse(harness.channels[0]?.isRevealed ?? true)
        XCTAssertEqual(harness.rowNotifications[0], 2)
        XCTAssertEqual(harness.rowNotifications[1], 0)

        // Repeated scroll ticks while already scrolling emit zero additional notifications.
        coordinator.reportScrollActivity()
        XCTAssertEqual(harness.scrollNotificationCount, 1)
        XCTAssertEqual(harness.rowNotifications.values.reduce(0, +), 2)

        // Clear hover before settle so reading-focus row 1 becomes revealed on settle.
        coordinator.hoveredRowId = nil
        XCTAssertEqual(harness.rowNotifications.values.reduce(0, +), 2)

        // Wait past the 0.15s scroll-settle debounce.
        try await Task.sleep(for: .milliseconds(250), clock: .suspending)

        XCTAssertFalse(coordinator.isScrolling)
        XCTAssertFalse(coordinator.scrollState.isScrolling)
        XCTAssertEqual(harness.scrollNotificationCount, 2)
        XCTAssertTrue(harness.channels[1]?.isRevealed ?? false)
        XCTAssertTrue(coordinator.shouldRevealControls(for: AnyHashable(1)))
        XCTAssertEqual(harness.rowNotifications[1], 1)
        XCTAssertEqual(harness.rowNotifications[2], 0)
        XCTAssertEqual(harness.rowNotifications[3], 0)
        XCTAssertEqual(harness.rowNotifications[4], 0)
        XCTAssertEqual(harness.coarseBroadcastCount, 0)
    }

    @MainActor
    func testActiveRowOverridesScrollAndHoverWithoutExtraNotifications() {
        let harness = CoordinatorTestHarness(rowCount: 4)
        let coordinator = harness.coordinator

        // Activating row 2 reveals only row 2.
        coordinator.activeRowId = AnyHashable(2)
        XCTAssertTrue(harness.channels[2]?.isRevealed ?? false)
        XCTAssertEqual(harness.rowNotifications[2], 1)
        XCTAssertEqual(harness.rowNotifications.values.reduce(0, +), 1)

        // Starting scroll does not hide active row 2 or wake it up.
        coordinator.reportScrollActivity()
        XCTAssertEqual(harness.scrollNotificationCount, 1)
        XCTAssertTrue(harness.channels[2]?.isRevealed ?? false)
        XCTAssertTrue(coordinator.shouldRevealControls(for: AnyHashable(2)))
        XCTAssertEqual(harness.rowNotifications[2], 1)

        // Hovering another row while scrolling does not reveal it or wake any rows.
        coordinator.hoveredRowId = AnyHashable(1)
        XCTAssertFalse(harness.channels[1]?.isRevealed ?? true)
        XCTAssertEqual(harness.rowNotifications[1], 0)
        XCTAssertEqual(harness.rowNotifications[2], 1)

        // Deactivating row 2 hides only row 2.
        coordinator.activeRowId = nil
        XCTAssertFalse(harness.channels[2]?.isRevealed ?? true)
        XCTAssertEqual(harness.rowNotifications[2], 2)
        XCTAssertEqual(harness.rowNotifications[0], 0)
        XCTAssertEqual(harness.rowNotifications[1], 0)
        XCTAssertEqual(harness.rowNotifications[3], 0)
        XCTAssertEqual(harness.coarseBroadcastCount, 0)

        harness.coordinator.reset()
    }

    @MainActor
    func testResetClearsAllChannelsAndNotifiesOnlyPreviouslyRevealedRows() {
        let harness = CoordinatorTestHarness(rowCount: 5)
        let coordinator = harness.coordinator

        coordinator.activeRowId = AnyHashable(1)
        coordinator.hoveredRowId = AnyHashable(2)
        coordinator.reportScrollActivity()

        // While scrolling: row 1 is revealed (active), row 2 was hidden on scroll start.
        let beforeResetScroll = harness.scrollNotificationCount
        let beforeResetRow1 = harness.rowNotifications[1] ?? 0
        let beforeResetRow2 = harness.rowNotifications[2] ?? 0
        let beforeResetRow3 = harness.rowNotifications[3] ?? 0

        coordinator.reset()

        XCTAssertFalse(coordinator.isScrolling)
        XCTAssertNil(coordinator.hoveredRowId)
        XCTAssertNil(coordinator.activeRowId)
        XCTAssertEqual(harness.scrollNotificationCount - beforeResetScroll, 1)
        XCTAssertEqual((harness.rowNotifications[1] ?? 0) - beforeResetRow1, 1)
        XCTAssertEqual((harness.rowNotifications[2] ?? 0) - beforeResetRow2, 0)
        XCTAssertEqual((harness.rowNotifications[3] ?? 0) - beforeResetRow3, 0)
        XCTAssertFalse(harness.channels[1]?.isRevealed ?? true)

        // Second reset on clean state is a no-op.
        coordinator.reset()
        XCTAssertEqual(harness.scrollNotificationCount - beforeResetScroll, 1)
        XCTAssertEqual((harness.rowNotifications[1] ?? 0) - beforeResetRow1, 1)
        XCTAssertEqual(harness.coarseBroadcastCount, 0)
    }

    @MainActor
    func testRetiredRowRevealChannelsAreCleanedUpOnRemoveAndReset() {
        let coordinator = ScrollReadingFocusCoordinator()

        do {
            var temporaryChannels: [ScrollReadingFocusCoordinator.RowRevealState] = []
            for idx in 0..<20 {
                temporaryChannels.append(coordinator.rowRevealState(for: AnyHashable(idx)))
            }
            XCTAssertEqual(coordinator.activeRowRevealChannelCount, 20)
            _ = temporaryChannels.count
        }

        // All 20 temporary subscribers are released; removeRowFrame prunes retired entries.
        coordinator.removeRowFrame(id: AnyHashable(0))
        XCTAssertEqual(coordinator.activeRowRevealChannelCount, 0)

        // Keep 2 channels alive while retiring 10 others; reset() keeps only the 2 live channels.
        let liveA = coordinator.rowRevealState(for: AnyHashable("live-a"))
        let liveB = coordinator.rowRevealState(for: AnyHashable("live-b"))
        do {
            var transient: [ScrollReadingFocusCoordinator.RowRevealState] = []
            for idx in 0..<10 {
                transient.append(coordinator.rowRevealState(for: AnyHashable("transient-\(idx)")))
            }
            XCTAssertEqual(coordinator.activeRowRevealChannelCount, 12)
            _ = transient.count
        }

        coordinator.reset()
        XCTAssertEqual(coordinator.activeRowRevealChannelCount, 2)

        // Live channels remain subscribed and responsive after reset().
        coordinator.hoveredRowId = AnyHashable("live-a")
        XCTAssertTrue(liveA.isRevealed)
        XCTAssertFalse(liveB.isRevealed)
    }

    @MainActor
    func testPaneHoverStateNotifiesOnlyPaneHoverObserversWithoutCoarseOrRowWakeups() {
        let harness = CoordinatorTestHarness(rowCount: 16, scrollSubscriberCount: 4)
        let coordinator = harness.coordinator
        var paneHoverNotifications = 0
        var cancellables: Set<AnyCancellable> = []

        coordinator.paneHoverState.objectWillChange
            .sink { _ in paneHoverNotifications += 1 }
            .store(in: &cancellables)

        XCTAssertFalse(coordinator.isPaneHovered)
        XCTAssertFalse(coordinator.paneHoverState.isHovered)

        // Hovering pane notifies only paneHoverState observers.
        coordinator.paneHoverState.setHovered(true)
        XCTAssertTrue(coordinator.isPaneHovered)
        XCTAssertTrue(coordinator.paneHoverState.isHovered)
        XCTAssertEqual(paneHoverNotifications, 1)
        XCTAssertEqual(harness.coarseBroadcastCount, 0)
        XCTAssertEqual(harness.scrollNotificationCount, 0)
        XCTAssertEqual(harness.rowNotifications.values.reduce(0, +), 0)

        // Redundant hover write emits zero notifications.
        coordinator.paneHoverState.setHovered(true)
        XCTAssertEqual(paneHoverNotifications, 1)

        // Resetting scroll/row focus does not disturb pane hover state or emit spurious notifications.
        coordinator.reset()
        XCTAssertTrue(coordinator.isPaneHovered)
        XCTAssertEqual(paneHoverNotifications, 1)

        // Leaving pane notifies only paneHoverState observers.
        coordinator.paneHoverState.setHovered(false)
        XCTAssertFalse(coordinator.isPaneHovered)
        XCTAssertEqual(paneHoverNotifications, 2)
        XCTAssertEqual(harness.coarseBroadcastCount, 0)
        XCTAssertEqual(harness.scrollNotificationCount, 0)
        XCTAssertEqual(harness.rowNotifications.values.reduce(0, +), 0)

        // Redundant clear emits zero notifications.
        coordinator.paneHoverState.setHovered(false)
        XCTAssertEqual(paneHoverNotifications, 2)
    }
}
