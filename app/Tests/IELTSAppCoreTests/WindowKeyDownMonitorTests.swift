import AppKit
import XCTest
import IELTSViews

final class WindowKeyDownMonitorTests: XCTestCase {
    @MainActor
    func testCoordinatorInstallUninstallAndCountBalance() {
        let baseline = WindowKeyDownMonitor.stats().activeMonitorCount
        let coordinator = WindowKeyDownMonitor.Coordinator()
        defer { coordinator.uninstall() }

        XCTAssertNil(coordinator.activeEventMask)

        // Inactive sync is a no-op.
        coordinator.syncMonitorState()
        XCTAssertEqual(WindowKeyDownMonitor.stats().activeMonitorCount, baseline)
        XCTAssertNil(coordinator.activeEventMask)

        // Activating without onKeyUp subscribes to .keyDown only.
        coordinator.isActive = true
        coordinator.syncMonitorState()
        XCTAssertEqual(WindowKeyDownMonitor.stats().activeMonitorCount, baseline + 1)
        XCTAssertEqual(coordinator.activeEventMask, .keyDown)

        // Repeated sync with unchanged mask does not reinstall or leak monitor count.
        coordinator.syncMonitorState()
        XCTAssertEqual(WindowKeyDownMonitor.stats().activeMonitorCount, baseline + 1)
        XCTAssertEqual(coordinator.activeEventMask, .keyDown)

        // Deactivating uninstalls and restores baseline count.
        coordinator.isActive = false
        coordinator.syncMonitorState()
        XCTAssertEqual(WindowKeyDownMonitor.stats().activeMonitorCount, baseline)
        XCTAssertNil(coordinator.activeEventMask)

        // Repeated uninstall is a no-op.
        coordinator.uninstall()
        XCTAssertEqual(WindowKeyDownMonitor.stats().activeMonitorCount, baseline)
        XCTAssertNil(coordinator.activeEventMask)
    }

    @MainActor
    func testCoordinatorDeinitBalancesActiveMonitorCount() {
        let baseline = WindowKeyDownMonitor.stats().activeMonitorCount
        var coordinator: WindowKeyDownMonitor.Coordinator? = WindowKeyDownMonitor.Coordinator()
        coordinator?.isActive = true
        coordinator?.syncMonitorState()

        XCTAssertEqual(WindowKeyDownMonitor.stats().activeMonitorCount, baseline + 1)
        XCTAssertEqual(coordinator?.activeEventMask, .keyDown)

        coordinator = nil
        XCTAssertEqual(WindowKeyDownMonitor.stats().activeMonitorCount, baseline)
    }

    @MainActor
    func testCoordinatorSwitchesEventMaskWhenOnKeyUpChangesWhileActive() {
        let baseline = WindowKeyDownMonitor.stats().activeMonitorCount
        let coordinator = WindowKeyDownMonitor.Coordinator()
        defer { coordinator.uninstall() }

        coordinator.isActive = true
        coordinator.syncMonitorState()
        XCTAssertEqual(WindowKeyDownMonitor.stats().activeMonitorCount, baseline + 1)
        XCTAssertEqual(coordinator.activeEventMask, .keyDown)

        // Adding onKeyUp while active reinstalls monitor with [.keyDown, .keyUp] without leaking count.
        coordinator.onKeyUp = { _ in false }
        coordinator.syncMonitorState()
        XCTAssertEqual(WindowKeyDownMonitor.stats().activeMonitorCount, baseline + 1)
        XCTAssertEqual(coordinator.activeEventMask, [.keyDown, .keyUp])

        // Re-syncing with onKeyUp still non-nil keeps [.keyDown, .keyUp] and count balanced.
        coordinator.onKeyUp = { _ in true }
        coordinator.syncMonitorState()
        XCTAssertEqual(WindowKeyDownMonitor.stats().activeMonitorCount, baseline + 1)
        XCTAssertEqual(coordinator.activeEventMask, [.keyDown, .keyUp])

        // Removing onKeyUp while active reinstalls monitor with .keyDown only.
        coordinator.onKeyUp = nil
        coordinator.syncMonitorState()
        XCTAssertEqual(WindowKeyDownMonitor.stats().activeMonitorCount, baseline + 1)
        XCTAssertEqual(coordinator.activeEventMask, .keyDown)

        coordinator.uninstall()
        XCTAssertEqual(WindowKeyDownMonitor.stats().activeMonitorCount, baseline)
        XCTAssertNil(coordinator.activeEventMask)
    }

    @MainActor
    func testDismantleNSViewClearsCallbacksAndUninstallsMonitor() {
        let baseline = WindowKeyDownMonitor.stats().activeMonitorCount
        let hostView = NSView()
        let coordinator = WindowKeyDownMonitor.Coordinator()
        defer { coordinator.uninstall() }

        coordinator.hostView = hostView
        coordinator.isActive = true
        coordinator.handler = { _ in false }
        coordinator.onKeyUp = { _ in false }
        coordinator.syncMonitorState()

        XCTAssertEqual(WindowKeyDownMonitor.stats().activeMonitorCount, baseline + 1)
        XCTAssertEqual(coordinator.activeEventMask, [.keyDown, .keyUp])

        WindowKeyDownMonitor.dismantleNSView(hostView, coordinator: coordinator)

        XCTAssertFalse(coordinator.isActive)
        XCTAssertNil(coordinator.handler)
        XCTAssertNil(coordinator.onKeyUp)
        XCTAssertNil(coordinator.hostView)
        XCTAssertNil(coordinator.activeEventMask)
        XCTAssertEqual(WindowKeyDownMonitor.stats().activeMonitorCount, baseline)
    }
}
