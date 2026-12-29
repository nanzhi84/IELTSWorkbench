import Foundation
import IELTSData
import IELTSViews
import XCTest

final class SessionTelemetryDeferralTests: XCTestCase {
    func testActiveUptimeClockElapsedDurationMsSnapshotsWithoutResettingAccumulatedTime() {
        var clock = ActiveUptimeClock()
        clock.reset(isCounting: true, now: 10.0)
        XCTAssertEqual(clock.elapsedDurationMs(now: 13.25), 3250)

        clock.sync(isCounting: false, now: 14.5)
        XCTAssertEqual(clock.elapsedDurationMs(now: 25.0), 4500)
        XCTAssertEqual(clock.accumulatedSec, 4.5, accuracy: 0.0001)
        XCTAssertNil(clock.resumeUptime)

        clock.sync(isCounting: true, now: 30.0)
        XCTAssertEqual(clock.elapsedDurationMs(now: 32.0), 6500)
        XCTAssertEqual(clock.finishDurationMs(now: 32.5), 7000)
        XCTAssertEqual(clock.elapsedDurationMs(now: 40.0), 0)
    }

    @MainActor
    func testSprintTrackerDefersCompletionUntilFinalWriteSettlesAndPausesDwell() async throws {
        let bridge = ObservabilityLifecycleBridge.shared
        let previousVisible = bridge.isWindowVisible
        defer { bridge.notifyWindowVisibilityChanged(isVisible: previousVisible) }

        let tempDir = try makeTempDirectory(prefix: "ielts-sprint-defer-happy")
        let sessionId = "sess-sprint-defer-happy"
        let (db, _, recorder) = try IELTSTestSupport.makeTestDBAndRecorder(
            in: tempDir,
            name: "sprint_defer_happy",
            sessionId: sessionId
        )

        var now: TimeInterval = 100.0
        let tracker = SprintSessionTracker(nowProvider: { now })
        tracker.attach(recorder: recorder, isTabActive: true)
        defer { tracker.detach(reason: "test_cleanup") }
        bridge.notifyWindowVisibilityChanged(isVisible: true)
        bridge.notifyDidBecomeActive()

        tracker.start(
            recorder: recorder,
            scope: "all",
            initialCount: 1,
            includeEarlyCooldown: false,
            isTabActive: true
        )
        let sprintId = try XCTUnwrap(tracker.currentSprintId)

        // Learner finishes the only card at t=104.0 while DB write is still in flight.
        now = 104.0
        tracker.beginPendingCompletion()
        XCTAssertTrue(tracker.isPendingCompletionArmed)
        XCTAssertEqual(tracker.currentSprintId, sprintId)

        // Foreground transitions while waiting in summary must not inflate active dwell duration.
        now = 106.0
        bridge.notifyWillResignActive()
        now = 108.0
        bridge.notifyDidBecomeActive()
        now = 110.0

        // Before write settles, no end event should have been emitted.
        _ = await recorder.flushNow()
        let beforeSettle = try db.fetchObservabilityEvents(
            sessionID: sessionId,
            eventType: ObsUIEventType.sprintSession.rawValue
        ).sorted { $0.id < $1.id }
        XCTAssertEqual(beforeSettle.count, 1)
        XCTAssertEqual(IELTSTestSupport.decodeMetaDict(beforeSettle[0].meta_json)["phase"] as? String, "start")
        let impressionsBeforeSettle = try db.fetchObservabilityEvents(
            sessionID: sessionId,
            eventType: ObsUIEventType.screenImpression.rawValue
        )
        XCTAssertTrue(impressionsBeforeSettle.isEmpty, "SprintSessionTracker.start must not emit a dwell-less screen_impression")

        // Detached DB write settles and reports judgment before pending completion finalizes.
        tracker.recordJudgment(passed: true, settledCount: 1, promotedCount: 1)
        XCTAssertTrue(tracker.completePendingIfArmed())
        XCTAssertFalse(tracker.isPendingCompletionArmed)
        XCTAssertNil(tracker.currentSprintId)
        XCTAssertFalse(tracker.completePendingIfArmed())

        _ = await recorder.flushNow()
        let events = try db.fetchObservabilityEvents(
            sessionID: sessionId,
            eventType: ObsUIEventType.sprintSession.rawValue
        ).sorted { $0.id < $1.id }
        XCTAssertEqual(events.count, 2)
        XCTAssertEqual(events[1].entity_id, sprintId)
        XCTAssertEqual(events[1].duration_ms, 4000)

        let endMeta = IELTSTestSupport.decodeMetaDict(events[1].meta_json)
        XCTAssertEqual(endMeta["phase"] as? String, "end")
        XCTAssertEqual(endMeta["reason"] as? String, "completed")
        XCTAssertEqual(endMeta["total_judgments"] as? String, "1")
        XCTAssertEqual(endMeta["passed_judgments"] as? String, "1")
        XCTAssertEqual(endMeta["settled"] as? String, "1")
        XCTAssertEqual(endMeta["promoted"] as? String, "1")
        XCTAssertEqual(endMeta["pass_rate"] as? String, "1.000")

        let impressions = try db.fetchObservabilityEvents(
            sessionID: sessionId,
            eventType: ObsUIEventType.screenImpression.rawValue
        ).sorted { $0.id < $1.id }
        XCTAssertEqual(impressions.count, 1)
        XCTAssertEqual(impressions[0].entity_id, "clips_sprint")
        XCTAssertEqual(impressions[0].duration_ms, 4000)
        let impressionMeta = IELTSTestSupport.decodeMetaDict(impressions[0].meta_json)
        XCTAssertEqual(impressionMeta["reason"] as? String, "completed")
        XCTAssertEqual(impressionMeta["scope"] as? String, "all")
        XCTAssertEqual(impressionMeta["initial_count"] as? String, "1")

        let summary = try db.fetchObservabilitySummary(sessionID: sessionId)
        let sprintStat = try XCTUnwrap(summary.ux_telemetry?.screen_impressions.first { $0.screen == "clips_sprint" })
        XCTAssertEqual(sprintStat.impressions, 1)
        XCTAssertEqual(sprintStat.total_dwell_ms, 4000)
        XCTAssertEqual(sprintStat.avg_dwell_ms, 4000.0, accuracy: 0.0001)
    }

    @MainActor
    func testSprintTrackerRollbackRetainsSprintIdAndRecordsRetryCompletionOnce() async throws {
        let bridge = ObservabilityLifecycleBridge.shared
        let previousVisible = bridge.isWindowVisible
        defer { bridge.notifyWindowVisibilityChanged(isVisible: previousVisible) }

        let tempDir = try makeTempDirectory(prefix: "ielts-sprint-defer-rollback")
        let sessionId = "sess-sprint-defer-rollback"
        let (db, _, recorder) = try IELTSTestSupport.makeTestDBAndRecorder(
            in: tempDir,
            name: "sprint_defer_rollback",
            sessionId: sessionId
        )

        var now: TimeInterval = 200.0
        let tracker = SprintSessionTracker(nowProvider: { now })
        tracker.attach(recorder: recorder, isTabActive: true)
        defer { tracker.detach(reason: "test_cleanup") }
        bridge.notifyWindowVisibilityChanged(isVisible: true)
        bridge.notifyDidBecomeActive()

        tracker.start(
            recorder: recorder,
            scope: "reading",
            initialCount: 2,
            includeEarlyCooldown: false,
            isTabActive: true
        )
        let originalSprintId = try XCTUnwrap(tracker.currentSprintId)

        // Card 1 write succeeds.
        now = 202.0
        tracker.recordJudgment(passed: true, settledCount: 1, promotedCount: 0)

        // Card 2 advances to summary at t=205.0 (5.0s active) while Card 2 write is in flight.
        now = 205.0
        tracker.beginPendingCompletion()
        XCTAssertTrue(tracker.isPendingCompletionArmed)

        // Card 2 write fails at t=208.0 -> rollback to .active disarms pending completion and resumes clock.
        now = 208.0
        tracker.syncCounts(settledCount: 1, promotedCount: 0)
        tracker.cancelPendingCompletion()
        XCTAssertFalse(tracker.isPendingCompletionArmed)
        XCTAssertEqual(tracker.currentSprintId, originalSprintId)

        // Learner retries Card 2 for 3.0s and finishes at t=211.0.
        now = 211.0
        tracker.beginPendingCompletion()

        // Retry write succeeds at t=213.0 -> cumulative active duration is 5.0s + 3.0s = 8000ms.
        now = 213.0
        tracker.recordJudgment(passed: true, settledCount: 2, promotedCount: 1)
        XCTAssertTrue(tracker.completePendingIfArmed())

        _ = await recorder.flushNow()
        let events = try db.fetchObservabilityEvents(
            sessionID: sessionId,
            eventType: ObsUIEventType.sprintSession.rawValue
        ).sorted { $0.id < $1.id }
        XCTAssertEqual(events.count, 2)
        XCTAssertEqual(events[0].entity_id, originalSprintId)
        XCTAssertEqual(events[1].entity_id, originalSprintId)
        XCTAssertEqual(events[1].duration_ms, 8000)

        let endMeta = IELTSTestSupport.decodeMetaDict(events[1].meta_json)
        XCTAssertEqual(endMeta["phase"] as? String, "end")
        XCTAssertEqual(endMeta["reason"] as? String, "completed")
        XCTAssertEqual(endMeta["total_judgments"] as? String, "2")
        XCTAssertEqual(endMeta["passed_judgments"] as? String, "2")
        XCTAssertEqual(endMeta["settled"] as? String, "2")
        XCTAssertEqual(endMeta["promoted"] as? String, "1")
        XCTAssertEqual(endMeta["pass_rate"] as? String, "1.000")
    }

    @MainActor
    func testSprintTrackerEarlyExitAndTerminateFlushOnceAndIgnoreLateCallbacks() async throws {
        let bridge = ObservabilityLifecycleBridge.shared
        let previousVisible = bridge.isWindowVisible
        defer { bridge.notifyWindowVisibilityChanged(isVisible: previousVisible) }

        let tempDir = try makeTempDirectory(prefix: "ielts-sprint-defer-exit")
        let sessionId = "sess-sprint-defer-exit"
        let (db, _, recorder) = try IELTSTestSupport.makeTestDBAndRecorder(
            in: tempDir,
            name: "sprint_defer_exit",
            sessionId: sessionId
        )

        var now: TimeInterval = 300.0
        let tracker = SprintSessionTracker(nowProvider: { now })
        tracker.attach(recorder: recorder, isTabActive: true)
        defer { tracker.detach(reason: "test_cleanup") }
        bridge.notifyWindowVisibilityChanged(isVisible: true)
        bridge.notifyDidBecomeActive()

        // 1) User exits while final write is still in flight.
        tracker.start(
            recorder: recorder,
            scope: "all",
            initialCount: 2,
            includeEarlyCooldown: false,
            isTabActive: true
        )
        let firstSprintId = try XCTUnwrap(tracker.currentSprintId)
        tracker.recordJudgment(passed: true, settledCount: 1, promotedCount: 0)
        now = 302.5
        tracker.beginPendingCompletion()

        now = 306.0
        tracker.end(reason: "user_exit")
        XCTAssertNil(tracker.currentSprintId)
        XCTAssertFalse(tracker.isPendingCompletionArmed)

        // Late write callback must not emit a second end event.
        tracker.recordJudgment(passed: true, settledCount: 2, promotedCount: 0)
        XCTAssertFalse(tracker.completePendingIfArmed())

        // 2) App terminates while a new sprint's final write is in flight.
        now = 310.0
        tracker.start(
            recorder: recorder,
            scope: "all",
            initialCount: 1,
            includeEarlyCooldown: false,
            isTabActive: true
        )
        let secondSprintId = try XCTUnwrap(tracker.currentSprintId)
        now = 311.5
        tracker.beginPendingCompletion()

        now = 315.0
        bridge.notifyWillTerminate()
        XCTAssertNil(tracker.currentSprintId)
        XCTAssertFalse(tracker.isPendingCompletionArmed)
        XCTAssertFalse(tracker.completePendingIfArmed())
        tracker.detach(reason: "view_disappear")

        _ = await recorder.flushNow()
        let endEvents = try db.fetchObservabilityEvents(
            sessionID: sessionId,
            eventType: ObsUIEventType.sprintSession.rawValue
        )
        .sorted { $0.id < $1.id }
        .filter { IELTSTestSupport.decodeMetaDict($0.meta_json)["phase"] as? String == "end" }

        XCTAssertEqual(endEvents.count, 2)
        XCTAssertEqual(endEvents[0].entity_id, firstSprintId)
        XCTAssertEqual(endEvents[0].duration_ms, 2500)
        let firstMeta = IELTSTestSupport.decodeMetaDict(endEvents[0].meta_json)
        XCTAssertEqual(firstMeta["reason"] as? String, "user_exit")
        XCTAssertEqual(firstMeta["total_judgments"] as? String, "1")
        XCTAssertEqual(firstMeta["settled"] as? String, "1")

        XCTAssertEqual(endEvents[1].entity_id, secondSprintId)
        XCTAssertEqual(endEvents[1].duration_ms, 1500)
        let secondMeta = IELTSTestSupport.decodeMetaDict(endEvents[1].meta_json)
        XCTAssertEqual(secondMeta["reason"] as? String, "app_terminate")
        XCTAssertEqual(secondMeta["total_judgments"] as? String, "0")
    }

    @MainActor
    func testReviewVerificationTrackerDefersCompletionSnapshotsDurationAndHandlesRollback() async throws {
        let bridge = ObservabilityLifecycleBridge.shared
        let previousVisible = bridge.isWindowVisible
        defer { bridge.notifyWindowVisibilityChanged(isVisible: previousVisible) }

        let tempDir = try makeTempDirectory(prefix: "ielts-drill-defer-rollback")
        let sessionId = "sess-drill-defer-rollback"
        let (db, _, recorder) = try IELTSTestSupport.makeTestDBAndRecorder(
            in: tempDir,
            name: "drill_defer_rollback",
            sessionId: sessionId
        )

        var now: TimeInterval = 400.0
        let tracker = ReviewVerificationSessionTracker(nowProvider: { now })
        tracker.attach(
            recorder: recorder,
            isTabActive: true,
            onBackgrounded: {},
            onTerminate: {}
        )
        defer { tracker.detach(exitReason: "test_cleanup") }
        bridge.notifyWindowVisibilityChanged(isVisible: true)
        bridge.notifyDidBecomeActive()

        tracker.start(
            recorder: recorder,
            skill: .listening,
            target: .practiceLog(42),
            totalCount: 2,
            isRetest: false,
            isTabActive: true
        )
        let originalSessionId = try XCTUnwrap(tracker.currentSessionId)

        // Advance past final drill at t=406.0 -> snapshot paused duration into finalDurationMs.
        tracker.updateProgress(passedCount: 2, attempts: 2)
        now = 406.0
        let snapshotMs = tracker.beginPendingCompletion(outcome: .passed)
        XCTAssertEqual(snapshotMs, 6000)
        XCTAssertTrue(tracker.isPendingCompletionArmed)

        // Foreground changes while pending must not accumulate time.
        now = 408.0
        bridge.notifyWillResignActive()
        now = 409.0
        bridge.notifyDidBecomeActive()

        // Final drill write fails at t=410.0 -> rollback to .active and resume dwell timer.
        now = 410.0
        tracker.updateProgress(passedCount: 1, attempts: 2)
        tracker.cancelPendingCompletion()
        XCTAssertFalse(tracker.isPendingCompletionArmed)
        XCTAssertEqual(tracker.currentSessionId, originalSessionId)

        // Retry takes 4.0s active time -> total 10000ms.
        now = 414.0
        tracker.updateProgress(passedCount: 2, attempts: 3)
        let retrySnapshotMs = tracker.beginPendingCompletion(outcome: .passed)
        XCTAssertEqual(retrySnapshotMs, 10000)

        // Write settles at t=416.0 without adding wait time.
        now = 416.0
        let completed = try XCTUnwrap(tracker.completePendingIfArmed())
        XCTAssertEqual(completed.outcome, .passed)
        XCTAssertEqual(completed.durationMs, 10000)
        XCTAssertNil(tracker.currentSessionId)
        XCTAssertNil(tracker.completePendingIfArmed())

        _ = await recorder.flushNow()
        let events = try db.fetchObservabilityEvents(
            sessionID: sessionId,
            eventType: ObsUIEventType.drillSession.rawValue
        ).sorted { $0.id < $1.id }
        XCTAssertEqual(events.count, 2)

        let startMeta = IELTSTestSupport.decodeMetaDict(events[0].meta_json)
        let endMeta = IELTSTestSupport.decodeMetaDict(events[1].meta_json)
        XCTAssertEqual(startMeta["outcome"] as? String, "started")
        XCTAssertEqual(startMeta["drill_session_id"] as? String, originalSessionId)
        XCTAssertEqual(endMeta["outcome"] as? String, "passed")
        XCTAssertEqual(endMeta["drill_session_id"] as? String, originalSessionId)
        XCTAssertEqual(endMeta["passed_count"] as? String, "2")
        XCTAssertEqual(endMeta["attempts"] as? String, "3")
        XCTAssertEqual(endMeta["all_passed"] as? String, "1")
        XCTAssertEqual(endMeta["exit_reason"] as? String, "completed")
        XCTAssertEqual(events[1].duration_ms, 10000)
    }

    @MainActor
    func testReviewVerificationTrackerEarlyExitAndTerminateFlushOnceWithoutDuplicateEnd() async throws {
        let bridge = ObservabilityLifecycleBridge.shared
        let previousVisible = bridge.isWindowVisible
        defer { bridge.notifyWindowVisibilityChanged(isVisible: previousVisible) }

        let tempDir = try makeTempDirectory(prefix: "ielts-drill-defer-exit")
        let sessionId = "sess-drill-defer-exit"
        let (db, _, recorder) = try IELTSTestSupport.makeTestDBAndRecorder(
            in: tempDir,
            name: "drill_defer_exit",
            sessionId: sessionId
        )

        var now: TimeInterval = 500.0
        let tracker = ReviewVerificationSessionTracker(nowProvider: { now })
        tracker.attach(
            recorder: recorder,
            isTabActive: true,
            onBackgrounded: {},
            onTerminate: {}
        )
        defer { tracker.detach(exitReason: "test_cleanup") }
        bridge.notifyWindowVisibilityChanged(isVisible: true)
        bridge.notifyDidBecomeActive()

        // 1) User exits while pending completion is armed.
        tracker.start(
            recorder: recorder,
            skill: .reading,
            target: .practiceLog(7),
            totalCount: 1,
            isRetest: false,
            isTabActive: true
        )
        let firstSessionId = try XCTUnwrap(tracker.currentSessionId)
        tracker.updateProgress(passedCount: 1, attempts: 1)
        now = 503.0
        XCTAssertEqual(tracker.beginPendingCompletion(outcome: .passed), 3000)

        now = 507.0
        let exitDuration = tracker.end(outcome: .abandoned, exitReason: "user_exit")
        XCTAssertEqual(exitDuration, 3000)
        XCTAssertNil(tracker.completePendingIfArmed())

        // 2) App terminates while pending completion is armed.
        now = 510.0
        tracker.start(
            recorder: recorder,
            skill: .reading,
            target: .practiceLog(8),
            totalCount: 1,
            isRetest: false,
            isTabActive: true
        )
        let secondSessionId = try XCTUnwrap(tracker.currentSessionId)
        now = 512.25
        XCTAssertEqual(tracker.beginPendingCompletion(outcome: .passed), 2250)

        now = 518.0
        bridge.notifyWillTerminate()
        XCTAssertNil(tracker.currentSessionId)
        XCTAssertNil(tracker.completePendingIfArmed())
        tracker.detach(exitReason: "view_disappear")

        _ = await recorder.flushNow()
        let endEvents = try db.fetchObservabilityEvents(
            sessionID: sessionId,
            eventType: ObsUIEventType.drillSession.rawValue
        )
        .sorted { $0.id < $1.id }
        .filter { IELTSTestSupport.decodeMetaDict($0.meta_json)["outcome"] as? String != "started" }

        XCTAssertEqual(endEvents.count, 2)
        let firstMeta = IELTSTestSupport.decodeMetaDict(endEvents[0].meta_json)
        XCTAssertEqual(firstMeta["drill_session_id"] as? String, firstSessionId)
        XCTAssertEqual(firstMeta["outcome"] as? String, "abandoned")
        XCTAssertEqual(firstMeta["exit_reason"] as? String, "user_exit")
        XCTAssertEqual(endEvents[0].duration_ms, 3000)

        let secondMeta = IELTSTestSupport.decodeMetaDict(endEvents[1].meta_json)
        XCTAssertEqual(secondMeta["drill_session_id"] as? String, secondSessionId)
        XCTAssertEqual(secondMeta["outcome"] as? String, "abandoned")
        XCTAssertEqual(secondMeta["exit_reason"] as? String, "app_terminate")
        XCTAssertEqual(endEvents[1].duration_ms, 2250)
    }
}
