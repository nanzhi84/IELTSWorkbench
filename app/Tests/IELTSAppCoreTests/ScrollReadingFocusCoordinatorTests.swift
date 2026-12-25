import Combine
import CoreGraphics
import IELTSViews
import XCTest

final class ScrollReadingFocusCoordinatorTests: XCTestCase {
    @MainActor
    func testHoverTransitionsNotifyOnlyAffectedRowsAndNeverBroadcastCoarseObjectWillChange() {
        let coordinator = ScrollReadingFocusCoordinator()
        let rowCount = 60
        let scrollSubscriberCount = 20
        let baselineCoarseWakeupsPerEvent = rowCount + scrollSubscriberCount

        var cancellables: Set<AnyCancellable> = []
        var coarseBroadcastCount = 0
        var scrollNotificationCount = 0
        var rowChannels: [Int: ScrollReadingFocusCoordinator.RowRevealState] = [:]
        var rowNotificationCounts = Array(repeating: 0, count: rowCount)

        coordinator.objectWillChange
            .sink { _ in coarseBroadcastCount += 1 }
            .store(in: &cancellables)

        for _ in 0..<scrollSubscriberCount {
            coordinator.scrollState.objectWillChange
                .sink { _ in scrollNotificationCount += 1 }
                .store(in: &cancellables)
        }

        for idx in 0..<rowCount {
            let channel = coordinator.rowRevealState(for: AnyHashable(idx))
            rowChannels[idx] = channel
            channel.objectWillChange
                .sink { _ in rowNotificationCounts[idx] += 1 }
                .store(in: &cancellables)
        }

        // First hover: nil -> row 0 (1 row affected)
        coordinator.hoveredRowId = AnyHashable(0)
        XCTAssertEqual(coarseBroadcastCount, 0)
        XCTAssertEqual(scrollNotificationCount, 0)
        XCTAssertEqual(rowNotificationCounts.reduce(0, +), 1)
        XCTAssertEqual(rowNotificationCounts[0], 1)
        XCTAssertTrue(rowChannels[0]?.isRevealed ?? false)
        XCTAssertTrue(coordinator.shouldRevealControls(for: AnyHashable(0)))

        // Redundant hover on same row: 0 wakeups
        coordinator.hoveredRowId = AnyHashable(0)
        XCTAssertEqual(rowNotificationCounts.reduce(0, +), 1)

        // Sweep hover across 10 rows: at most 2 rows wake up per transition (vs 80 under coarse broadcast)
        var maxWakeupsPerTransition = 0
        for nextIdx in 1...10 {
            let beforeTotal = rowNotificationCounts.reduce(0, +)
            coordinator.hoveredRowId = AnyHashable(nextIdx)
            let delta = rowNotificationCounts.reduce(0, +) - beforeTotal
            maxWakeupsPerTransition = max(maxWakeupsPerTransition, delta)
            XCTAssertEqual(delta, 2)
            XCTAssertFalse(rowChannels[nextIdx - 1]?.isRevealed ?? true)
            XCTAssertTrue(rowChannels[nextIdx]?.isRevealed ?? false)
        }

        XCTAssertLessThanOrEqual(maxWakeupsPerTransition, 2)
        XCTAssertLessThan(maxWakeupsPerTransition, baselineCoarseWakeupsPerEvent)
        XCTAssertEqual(scrollNotificationCount, 0)
        XCTAssertEqual(coarseBroadcastCount, 0)

        // Clear hover: row 10 -> nil (1 row affected)
        let beforeClear = rowNotificationCounts.reduce(0, +)
        coordinator.hoveredRowId = nil
        XCTAssertEqual(rowNotificationCounts.reduce(0, +) - beforeClear, 1)
        XCTAssertFalse(rowChannels[10]?.isRevealed ?? true)
        XCTAssertEqual(scrollNotificationCount, 0)
        XCTAssertEqual(coarseBroadcastCount, 0)

        // Unaffected rows (11..<60) were never notified
        for idx in 11..<rowCount {
            XCTAssertEqual(rowNotificationCounts[idx], 0)
        }
    }

    @MainActor
    func testScrollStartAndSettleNotifyScrollChannelAndUpdateReadingFocusRow() async throws {
        let coordinator = ScrollReadingFocusCoordinator()
        var cancellables: Set<AnyCancellable> = []
        var coarseBroadcastCount = 0
        var scrollNotificationCount = 0
        var rowNotifications: [Int: Int] = [:]
        var channels: [Int: ScrollReadingFocusCoordinator.RowRevealState] = [:]

        coordinator.objectWillChange
            .sink { _ in coarseBroadcastCount += 1 }
            .store(in: &cancellables)
        coordinator.scrollState.objectWillChange
            .sink { _ in scrollNotificationCount += 1 }
            .store(in: &cancellables)

        for idx in 0..<5 {
            let ch = coordinator.rowRevealState(for: AnyHashable(idx))
            channels[idx] = ch
            rowNotifications[idx] = 0
            ch.objectWillChange
                .sink { _ in rowNotifications[idx, default: 0] += 1 }
                .store(in: &cancellables)
        }

        // Report frames so targetY = 450 / 3 = 150 intersects row 1.
        coordinator.reportRowFrame(id: AnyHashable(0), frame: CGRect(x: 0, y: 0, width: 400, height: 100), viewportHeight: 450)
        coordinator.reportRowFrame(id: AnyHashable(1), frame: CGRect(x: 0, y: 120, width: 400, height: 100), viewportHeight: 450)
        coordinator.reportRowFrame(id: AnyHashable(2), frame: CGRect(x: 0, y: 260, width: 400, height: 100), viewportHeight: 450)

        coordinator.hoveredRowId = AnyHashable(0)
        XCTAssertTrue(channels[0]?.isRevealed ?? false)
        XCTAssertEqual(rowNotifications[0], 1)

        // Start scrolling: scrollState fires once, hovered row 0 hides.
        coordinator.reportScrollActivity()
        XCTAssertTrue(coordinator.isScrolling)
        XCTAssertTrue(coordinator.scrollState.isScrolling)
        XCTAssertEqual(scrollNotificationCount, 1)
        XCTAssertFalse(channels[0]?.isRevealed ?? true)
        XCTAssertEqual(rowNotifications[0], 2)
        XCTAssertEqual(rowNotifications[1], 0)

        // Repeated scroll ticks while already scrolling emit zero additional notifications.
        coordinator.reportScrollActivity()
        XCTAssertEqual(scrollNotificationCount, 1)
        XCTAssertEqual(rowNotifications.values.reduce(0, +), 2)

        // Clear hover before settle so reading-focus row 1 becomes revealed on settle.
        coordinator.hoveredRowId = nil
        XCTAssertEqual(rowNotifications.values.reduce(0, +), 2)

        // Wait past the 0.15s scroll-settle debounce.
        try await Task.sleep(for: .milliseconds(250), clock: .suspending)

        XCTAssertFalse(coordinator.isScrolling)
        XCTAssertFalse(coordinator.scrollState.isScrolling)
        XCTAssertEqual(scrollNotificationCount, 2)
        XCTAssertTrue(channels[1]?.isRevealed ?? false)
        XCTAssertTrue(coordinator.shouldRevealControls(for: AnyHashable(1)))
        XCTAssertEqual(rowNotifications[1], 1)
        XCTAssertEqual(rowNotifications[2], 0)
        XCTAssertEqual(rowNotifications[3], 0)
        XCTAssertEqual(rowNotifications[4], 0)
        XCTAssertEqual(coarseBroadcastCount, 0)
    }

    @MainActor
    func testActiveRowOverridesScrollAndHoverWithoutExtraNotifications() {
        let coordinator = ScrollReadingFocusCoordinator()
        var cancellables: Set<AnyCancellable> = []
        var coarseBroadcastCount = 0
        var scrollNotificationCount = 0
        var rowNotifications: [Int: Int] = [:]
        var channels: [Int: ScrollReadingFocusCoordinator.RowRevealState] = [:]

        coordinator.objectWillChange
            .sink { _ in coarseBroadcastCount += 1 }
            .store(in: &cancellables)
        coordinator.scrollState.objectWillChange
            .sink { _ in scrollNotificationCount += 1 }
            .store(in: &cancellables)

        for idx in 0..<4 {
            let ch = coordinator.rowRevealState(for: AnyHashable(idx))
            channels[idx] = ch
            rowNotifications[idx] = 0
            ch.objectWillChange
                .sink { _ in rowNotifications[idx, default: 0] += 1 }
                .store(in: &cancellables)
        }

        // Activating row 2 reveals only row 2.
        coordinator.activeRowId = AnyHashable(2)
        XCTAssertTrue(channels[2]?.isRevealed ?? false)
        XCTAssertEqual(rowNotifications[2], 1)
        XCTAssertEqual(rowNotifications.values.reduce(0, +), 1)

        // Starting scroll does not hide active row 2 or wake it up.
        coordinator.reportScrollActivity()
        XCTAssertEqual(scrollNotificationCount, 1)
        XCTAssertTrue(channels[2]?.isRevealed ?? false)
        XCTAssertTrue(coordinator.shouldRevealControls(for: AnyHashable(2)))
        XCTAssertEqual(rowNotifications[2], 1)

        // Hovering another row while scrolling does not reveal it or wake any rows.
        coordinator.hoveredRowId = AnyHashable(1)
        XCTAssertFalse(channels[1]?.isRevealed ?? true)
        XCTAssertEqual(rowNotifications[1], 0)
        XCTAssertEqual(rowNotifications[2], 1)

        // Deactivating row 2 hides only row 2.
        coordinator.activeRowId = nil
        XCTAssertFalse(channels[2]?.isRevealed ?? true)
        XCTAssertEqual(rowNotifications[2], 2)
        XCTAssertEqual(rowNotifications[0], 0)
        XCTAssertEqual(rowNotifications[1], 0)
        XCTAssertEqual(rowNotifications[3], 0)
        XCTAssertEqual(coarseBroadcastCount, 0)

        coordinator.reset()
    }

    @MainActor
    func testResetClearsAllChannelsAndNotifiesOnlyPreviouslyRevealedRows() {
        let coordinator = ScrollReadingFocusCoordinator()
        var cancellables: Set<AnyCancellable> = []
        var coarseBroadcastCount = 0
        var scrollNotificationCount = 0
        var rowNotifications: [Int: Int] = [:]
        var channels: [Int: ScrollReadingFocusCoordinator.RowRevealState] = [:]

        coordinator.objectWillChange
            .sink { _ in coarseBroadcastCount += 1 }
            .store(in: &cancellables)
        coordinator.scrollState.objectWillChange
            .sink { _ in scrollNotificationCount += 1 }
            .store(in: &cancellables)

        for idx in 0..<5 {
            let ch = coordinator.rowRevealState(for: AnyHashable(idx))
            channels[idx] = ch
            rowNotifications[idx] = 0
            ch.objectWillChange
                .sink { _ in rowNotifications[idx, default: 0] += 1 }
                .store(in: &cancellables)
        }

        coordinator.activeRowId = AnyHashable(1)
        coordinator.hoveredRowId = AnyHashable(2)
        coordinator.reportScrollActivity()

        // While scrolling: row 1 is revealed (active), row 2 was hidden on scroll start.
        let beforeResetScroll = scrollNotificationCount
        let beforeResetRow1 = rowNotifications[1] ?? 0
        let beforeResetRow2 = rowNotifications[2] ?? 0
        let beforeResetRow3 = rowNotifications[3] ?? 0

        coordinator.reset()

        XCTAssertFalse(coordinator.isScrolling)
        XCTAssertNil(coordinator.hoveredRowId)
        XCTAssertNil(coordinator.activeRowId)
        XCTAssertEqual(scrollNotificationCount - beforeResetScroll, 1)
        XCTAssertEqual((rowNotifications[1] ?? 0) - beforeResetRow1, 1)
        XCTAssertEqual((rowNotifications[2] ?? 0) - beforeResetRow2, 0)
        XCTAssertEqual((rowNotifications[3] ?? 0) - beforeResetRow3, 0)
        XCTAssertFalse(channels[1]?.isRevealed ?? true)

        // Second reset on clean state is a no-op.
        coordinator.reset()
        XCTAssertEqual(scrollNotificationCount - beforeResetScroll, 1)
        XCTAssertEqual((rowNotifications[1] ?? 0) - beforeResetRow1, 1)
        XCTAssertEqual(coarseBroadcastCount, 0)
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
}
