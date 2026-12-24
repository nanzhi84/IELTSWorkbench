import Foundation
import IELTSViews
import XCTest

final class ActiveUptimeClockTests: XCTestCase {
    func testInitialStateAndFinishWithoutStartReturnsZero() {
        var clock = ActiveUptimeClock()
        XCTAssertEqual(clock.accumulatedSec, 0, accuracy: 0.0001)
        XCTAssertNil(clock.resumeUptime)
        XCTAssertEqual(clock.finishDurationMs(now: 100.0), 0)
        XCTAssertEqual(clock.accumulatedSec, 0, accuracy: 0.0001)
        XCTAssertNil(clock.resumeUptime)
    }

    func testResetStartsOrPausesAndClearsPriorAccumulation() {
        var clock = ActiveUptimeClock()
        clock.reset(isCounting: true, now: 10.0)
        XCTAssertEqual(clock.accumulatedSec, 0, accuracy: 0.0001)
        XCTAssertEqual(clock.resumeUptime, 10.0)

        clock.flush(now: 12.5)
        XCTAssertEqual(clock.accumulatedSec, 2.5, accuracy: 0.0001)
        XCTAssertNil(clock.resumeUptime)

        clock.reset(isCounting: false, now: 20.0)
        XCTAssertEqual(clock.accumulatedSec, 0, accuracy: 0.0001)
        XCTAssertNil(clock.resumeUptime)
        XCTAssertEqual(clock.finishDurationMs(now: 30.0), 0)
    }

    func testSyncAccumulatesAcrossMultipleForegroundIntervalsAndIgnoresIdempotentCalls() {
        var clock = ActiveUptimeClock()

        clock.sync(isCounting: true, now: 100.0)
        // Idempotent sync while already counting must keep original resumeUptime.
        clock.sync(isCounting: true, now: 103.0)
        XCTAssertEqual(clock.resumeUptime, 100.0)

        // Pause after 4.25s.
        clock.sync(isCounting: false, now: 104.25)
        XCTAssertEqual(clock.accumulatedSec, 4.25, accuracy: 0.0001)
        XCTAssertNil(clock.resumeUptime)

        // Idempotent pause while already paused must be a no-op.
        clock.sync(isCounting: false, now: 120.0)
        XCTAssertEqual(clock.accumulatedSec, 4.25, accuracy: 0.0001)

        // Resume at 150.0, finish at 151.0006 -> 5.2506s -> rounds to 5251 ms.
        clock.sync(isCounting: true, now: 150.0)
        let durationMs = clock.finishDurationMs(now: 151.0006)
        XCTAssertEqual(durationMs, 5251)
        XCTAssertEqual(clock.accumulatedSec, 0, accuracy: 0.0001)
        XCTAssertNil(clock.resumeUptime)
        // Second finish returns 0.
        XCTAssertEqual(clock.finishDurationMs(now: 160.0), 0)
    }

    func testFlushClampsNegativeElapsedTimeToZero() {
        var clock = ActiveUptimeClock()
        clock.reset(isCounting: true, now: 50.0)
        clock.flush(now: 45.0)
        XCTAssertEqual(clock.accumulatedSec, 0, accuracy: 0.0001)
        XCTAssertNil(clock.resumeUptime)
    }

    @MainActor
    func testForegroundDwellObserverCallbackOrderingAndDetach() {
        let bridge = ObservabilityLifecycleBridge.shared
        let previousVisible = bridge.isWindowVisible
        bridge.notifyWindowVisibilityChanged(isVisible: true)
        defer { bridge.notifyWindowVisibilityChanged(isVisible: previousVisible) }

        let observer = ForegroundDwellObserver(tracksTabActivity: true)
        var events: [String] = []

        observer.attach(
            isTabActive: true,
            onForegroundChanged: {
                events.append("fg:\(observer.isForegroundActive)")
            },
            onBackgrounded: {
                events.append("bg:\(observer.isForegroundActive)")
            },
            onTerminate: {
                events.append("term")
            }
        )
        events.removeAll()

        bridge.notifyWillResignActive()
        XCTAssertEqual(events, ["fg:false", "bg:false"])

        events.removeAll()
        bridge.notifyDidBecomeActive()
        XCTAssertEqual(events, ["fg:true"])

        events.removeAll()
        bridge.notifyWindowVisibilityChanged(isVisible: false)
        XCTAssertEqual(events, ["fg:false", "bg:false"])

        events.removeAll()
        bridge.notifyWindowVisibilityChanged(isVisible: true)
        XCTAssertEqual(events, ["fg:true"])

        events.removeAll()
        observer.setTabActive(false)
        XCTAssertEqual(events, ["fg:false"])

        events.removeAll()
        observer.setTabActive(true, notify: false)
        XCTAssertEqual(events, [])
        XCTAssertTrue(observer.isForegroundActive)

        events.removeAll()
        bridge.notifyWillTerminate()
        XCTAssertEqual(events, ["term"])

        events.removeAll()
        observer.detach()
        bridge.notifyWillResignActive()
        bridge.notifyWillTerminate()
        XCTAssertEqual(events, [])
    }
}
