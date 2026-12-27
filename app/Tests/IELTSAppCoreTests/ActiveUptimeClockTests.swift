import Foundation
import IELTSData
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

    @MainActor
    func testBrowseDwellPausesOnResignActiveAndHiddenWindowResumesAndFlushesOnceOnTerminate() async throws {
        let bridge = ObservabilityLifecycleBridge.shared
        let previousVisible = bridge.isWindowVisible
        bridge.notifyWindowVisibilityChanged(isVisible: true)
        defer { bridge.notifyWindowVisibilityChanged(isVisible: previousVisible) }

        let tempDir = try makeTempDirectory(prefix: "ielts-clips-browse-dwell")
        let sessionId = "sess-clips-browse-dwell-lifecycle"
        let (db, _, recorder) = try IELTSTestSupport.makeTestDBAndRecorder(
            in: tempDir,
            name: "clips_browse_dwell",
            sessionId: sessionId
        )

        var now: TimeInterval = 100.0
        var isBrowsing = false
        var clock = ActiveUptimeClock()
        let observer = ForegroundDwellObserver()

        func leaveBrowse(reason: String) {
            guard isBrowsing else { return }
            isBrowsing = false
            let dwellMs = clock.finishDurationMs(now: now)
            recorder.recordScreenImpression(
                screen: "clips_browse",
                tab: "clips",
                segment: "browse",
                dwellMs: dwellMs,
                extra: ["reason": reason]
            )
        }

        observer.attach(
            onForegroundChanged: {
                clock.sync(isCounting: isBrowsing && observer.isForegroundActive, now: now)
            },
            onTerminate: {
                leaveBrowse(reason: "app_terminate")
            }
        )
        defer { observer.detach() }

        // Ensure deterministic active foreground state regardless of prior NSApp state in test host.
        bridge.notifyDidBecomeActive()
        XCTAssertTrue(observer.isForegroundActive)

        // Enter browse at t=100.0.
        isBrowsing = true
        clock.reset(isCounting: isBrowsing && observer.isForegroundActive, now: now)
        recorder.recordScreenImpression(
            screen: "clips_browse",
            tab: "clips",
            segment: "browse",
            extra: ["scope": "all"]
        )

        // Active for 3.0s, then resign active at t=103.0.
        now = 103.0
        bridge.notifyWillResignActive()
        XCTAssertNil(clock.resumeUptime)
        XCTAssertEqual(clock.accumulatedSec, 3.0, accuracy: 0.0001)

        // 20.0s spent backgrounded must not accumulate.
        now = 123.0
        bridge.notifyDidBecomeActive()
        XCTAssertEqual(clock.resumeUptime, 123.0)
        XCTAssertEqual(clock.accumulatedSec, 3.0, accuracy: 0.0001)

        // Active for 1.5s, then window hidden at t=124.5.
        now = 124.5
        bridge.notifyWindowVisibilityChanged(isVisible: false)
        XCTAssertNil(clock.resumeUptime)
        XCTAssertEqual(clock.accumulatedSec, 4.5, accuracy: 0.0001)

        // 15.5s spent hidden must not accumulate.
        now = 140.0
        bridge.notifyWindowVisibilityChanged(isVisible: true)
        XCTAssertEqual(clock.resumeUptime, 140.0)
        XCTAssertEqual(clock.accumulatedSec, 4.5, accuracy: 0.0001)

        // Active for 0.75s, then app terminates at t=140.75 -> total 5250ms.
        now = 140.75
        bridge.notifyWillTerminate()
        XCTAssertFalse(isBrowsing)

        // Subsequent disappear/detach after termination must not emit a duplicate closing event.
        now = 145.0
        leaveBrowse(reason: "disappear")
        observer.detach()

        _ = await recorder.flushNow()

        let rows = try db.fetchObservabilityEvents(sessionID: sessionId)
            .filter { $0.event_type == "screen_impression" && $0.entity_id == "clips_browse" }
            .sorted { $0.id < $1.id }
        XCTAssertEqual(rows.count, 2)
        XCTAssertNil(rows[0].duration_ms)
        XCTAssertEqual(IELTSTestSupport.decodeMetaDict(rows[0].meta_json)["scope"] as? String, "all")
        XCTAssertEqual(rows[1].duration_ms, 5250)
        XCTAssertEqual(IELTSTestSupport.decodeMetaDict(rows[1].meta_json)["reason"] as? String, "app_terminate")
    }

    @MainActor
    func testBrowseDwellStartsPausedWhileHiddenAndSkipsTerminateWhenInactive() async throws {
        let bridge = ObservabilityLifecycleBridge.shared
        let previousVisible = bridge.isWindowVisible
        bridge.notifyWindowVisibilityChanged(isVisible: false)
        defer { bridge.notifyWindowVisibilityChanged(isVisible: previousVisible) }

        let tempDir = try makeTempDirectory(prefix: "ielts-clips-browse-hidden")
        let sessionId = "sess-clips-browse-hidden-and-sprint"
        let (db, _, recorder) = try IELTSTestSupport.makeTestDBAndRecorder(
            in: tempDir,
            name: "clips_browse_hidden",
            sessionId: sessionId
        )

        var now: TimeInterval = 200.0
        var isBrowsing = false
        var clock = ActiveUptimeClock()
        let observer = ForegroundDwellObserver()

        func leaveBrowse(reason: String) {
            guard isBrowsing else { return }
            isBrowsing = false
            let dwellMs = clock.finishDurationMs(now: now)
            recorder.recordScreenImpression(
                screen: "clips_browse",
                tab: "clips",
                segment: "browse",
                dwellMs: dwellMs,
                extra: ["reason": reason]
            )
        }

        observer.attach(
            onForegroundChanged: {
                clock.sync(isCounting: isBrowsing && observer.isForegroundActive, now: now)
            },
            onTerminate: {
                leaveBrowse(reason: "app_terminate")
            }
        )
        defer { observer.detach() }

        bridge.notifyDidBecomeActive()
        XCTAssertFalse(observer.isForegroundActive)

        // Appear while hidden: clock must remain paused until foreground returns.
        isBrowsing = true
        clock.reset(isCounting: isBrowsing && observer.isForegroundActive, now: now)
        XCTAssertNil(clock.resumeUptime)

        now = 210.0
        bridge.notifyWindowVisibilityChanged(isVisible: true)
        XCTAssertEqual(clock.resumeUptime, 210.0)

        // Transition to sprint at t=212.0 -> 2000ms dwell, browse becomes inactive.
        now = 212.0
        leaveBrowse(reason: "enter_sprint")
        XCTAssertFalse(isBrowsing)

        // App terminates during sprint -> must not emit a spurious clips_browse event.
        now = 220.0
        bridge.notifyWillTerminate()

        _ = await recorder.flushNow()

        let rows = try db.fetchObservabilityEvents(sessionID: sessionId)
            .filter { $0.event_type == "screen_impression" && $0.entity_id == "clips_browse" }
            .sorted { $0.id < $1.id }
        XCTAssertEqual(rows.count, 1)
        XCTAssertEqual(rows[0].duration_ms, 2000)
        XCTAssertEqual(IELTSTestSupport.decodeMetaDict(rows[0].meta_json)["reason"] as? String, "enter_sprint")
    }
}
