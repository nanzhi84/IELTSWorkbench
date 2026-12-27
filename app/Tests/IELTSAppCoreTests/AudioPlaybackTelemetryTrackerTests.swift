import Foundation
import IELTSData
import XCTest
import IELTSViews

final class AudioPlaybackTelemetryTrackerTests: XCTestCase {
    private var tempDir: URL!

    override func setUpWithError() throws {
        try super.setUpWithError()
        tempDir = try makeTempDirectory(prefix: "ielts-audio-telemetry-tests")
    }

    private struct PersistedAudioSpanRow {
        let sessionId: String
        let logId: Int64
        let partIndex: Int
        let startSec: Double
        let endSec: Double
        let playbackRate: Double
        let trigger: String
        let skill: String
        let entityType: String
        let entityId: Int64
        let speakingTurnId: Int64?
        let reviewDrillId: Int64?
        let barSurface: String
        let trackKind: String
        let audioTakeId: Int64?
        let audioLocalPath: String
        let playSessionId: String
        let trackDurationSec: Double?
        let wallListenedMs: Int?
        let endReason: String
        let coverageRatio: Double?
        let coordSpace: String
    }

    private func fetchAudioSpanRows(at dbURL: URL, sessionId: String) throws -> [PersistedAudioSpanRow] {
        let sql = """
        SELECT session_id, log_id, part_index, start_sec, end_sec, playback_rate, trigger,
               skill, entity_type, entity_id, speaking_turn_id, review_drill_id,
               bar_surface, track_kind, audio_take_id, audio_local_path, play_session_id,
               track_duration_sec, wall_listened_ms, end_reason, coverage_ratio, coord_space
        FROM obs_audio_play_spans
        WHERE session_id = ?
        ORDER BY id ASC;
        """
        return IELTSTestSupport.querySQL(at: dbURL.path, sql: sql, parameters: [sessionId]) { row in
            PersistedAudioSpanRow(
                sessionId: row.string(0),
                logId: row.int64(1),
                partIndex: row.int(2),
                startSec: row.double(3),
                endSec: row.double(4),
                playbackRate: row.double(5),
                trigger: row.string(6),
                skill: row.string(7),
                entityType: row.string(8),
                entityId: row.int64(9),
                speakingTurnId: row.optionalInt64(10),
                reviewDrillId: row.optionalInt64(11),
                barSurface: row.string(12),
                trackKind: row.string(13),
                audioTakeId: row.optionalInt64(14),
                audioLocalPath: row.string(15),
                playSessionId: row.string(16),
                trackDurationSec: row.optionalDouble(17),
                wallListenedMs: row.optionalInt(18),
                endReason: row.string(19),
                coverageRatio: row.optionalDouble(20),
                coordSpace: row.string(21)
            )
        }
    }

    func testClassifyPlayActionAndNormalizedAudioPath() {
        XCTAssertEqual(AudioPlaybackTelemetryTracker.classifyPlayAction(fromSec: 0.0, durationSec: 40.0), .play)
        XCTAssertEqual(AudioPlaybackTelemetryTracker.classifyPlayAction(fromSec: 0.08, durationSec: 40.0), .play)
        XCTAssertEqual(AudioPlaybackTelemetryTracker.classifyPlayAction(fromSec: 0.11, durationSec: 40.0), .resume)
        XCTAssertEqual(AudioPlaybackTelemetryTracker.classifyPlayAction(fromSec: 39.4, durationSec: 40.0), .resume)
        XCTAssertEqual(AudioPlaybackTelemetryTracker.classifyPlayAction(fromSec: 39.6, durationSec: 40.0), .replayFromEnd)
        XCTAssertEqual(AudioPlaybackTelemetryTracker.classifyPlayAction(fromSec: 40.0, durationSec: 40.0), .replayFromEnd)
        XCTAssertEqual(AudioPlaybackTelemetryTracker.classifyPlayAction(fromSec: .nan, durationSec: 40.0), .play)
        XCTAssertEqual(AudioPlaybackTelemetryTracker.classifyPlayAction(fromSec: -3.0, durationSec: 40.0), .play)
        XCTAssertEqual(AudioPlaybackTelemetryTracker.classifyPlayAction(fromSec: 0.0, durationSec: nil), .play)
        XCTAssertEqual(AudioPlaybackTelemetryTracker.classifyPlayAction(fromSec: 5.0, durationSec: nil), .resume)

        let attachmentURL = URL(filePath: "/Users/example/data/attachments/audio/abc123def4567890.m4a", directoryHint: .notDirectory)
        XCTAssertEqual(
            AudioTrackContext.normalizedAudioPath(from: attachmentURL),
            "attachments/audio/abc123def4567890.m4a"
        )
        XCTAssertEqual(
            AudioTrackContext.normalizedAudioPath(from: attachmentURL, explicitRelativePath: "attachments/audio/explicit.m4a"),
            "attachments/audio/explicit.m4a"
        )
        let tempURL = URL(filePath: "/var/folders/xx/T/ielts-spoken-run1.m4a", directoryHint: .notDirectory)
        XCTAssertEqual(
            AudioTrackContext.normalizedAudioPath(from: tempURL),
            "ielts-spoken-run1.m4a"
        )
        XCTAssertEqual(AudioTrackContext.normalizedAudioPath(from: nil), "")
    }

    @MainActor
    func testPlaySessionIdContinuityAndResetAcrossTransitions() throws {
        let sessionId = "sess-audio-continuity"
        let (db, _, recorder) = try IELTSTestSupport.makeTestDBAndRecorder(in: tempDir, name: "audio_continuity", sessionId: sessionId)
        let tracker = AudioPlaybackTelemetryTracker(recorder: recorder)

        let trackA = AudioTrackContext(
            skill: "speaking",
            entityType: "speaking_session",
            entityId: 42,
            legacyLogId: 42,
            partIndex: 2,
            speakingTurnId: 7,
            barSurface: "speaking_user_bar",
            trackKind: "user_answer",
            audioTakeId: 99,
            audioLocalPath: "attachments/audio/user_take99.m4a",
            trackDurationSec: 60.0
        )
        let trackB = AudioTrackContext(
            skill: "speaking",
            entityType: "speaking_session",
            entityId: 42,
            legacyLogId: 42,
            partIndex: 2,
            speakingTurnId: 7,
            barSurface: "speaking_model_bar",
            trackKind: "model_answer",
            audioTakeId: 100,
            audioLocalPath: "attachments/audio/model_take100.m4a",
            trackDurationSec: 30.0
        )

        tracker.setContext(trackA)
        XCTAssertNil(tracker.activePlaySessionId)

        tracker.recordPlayStarted(fromSec: 0.0, playbackRate: 1.0, trigger: "play_button")
        let playSession1 = try XCTUnwrap(tracker.activePlaySessionId)
        XCTAssertFalse(playSession1.isEmpty)

        tracker.recordPause(at: 10.0, wasPlaying: true, trigger: "play_button", endReason: "pause")
        XCTAssertEqual(tracker.activePlaySessionId, playSession1)

        tracker.recordPlayStarted(fromSec: 10.0, playbackRate: 1.0, trigger: "play_button")
        XCTAssertEqual(tracker.activePlaySessionId, playSession1)

        tracker.recordSkip(fromSec: 10.0, toSec: 15.0, requestedDelta: 5.0, wasPlaying: true, trigger: "skip")
        tracker.reopenSpanAfterTransition(at: 15.0, playbackRate: 1.0, trigger: "skip_forward")
        tracker.recordRateChange(fromRate: 1.0, toRate: 1.25, at: 20.0, wasPlaying: true, trigger: "speed_menu")
        XCTAssertEqual(tracker.activePlaySessionId, playSession1)

        tracker.setContext(
            trackB,
            currentPositionSec: 25.0,
            wasPlaying: true,
            endReason: "track_switch",
            emitTrackSwitch: true,
            trigger: "play_button"
        )
        XCTAssertNil(tracker.activePlaySessionId)
        XCTAssertEqual(tracker.maxReachedSec, 0.0)

        tracker.recordPlayStarted(fromSec: 0.0, playbackRate: 1.0, trigger: "play_button")
        let playSession2 = try XCTUnwrap(tracker.activePlaySessionId)
        XCTAssertNotEqual(playSession2, playSession1)

        tracker.recordComplete(at: 30.0, trigger: "playback_end")
        XCTAssertNil(tracker.activePlaySessionId)
        XCTAssertFalse(tracker.hasActiveSpan)

        tracker.recordPlayStarted(fromSec: 30.0, toSec: 0.0, playbackRate: 1.0, trigger: "play_button")
        let playSession3 = try XCTUnwrap(tracker.activePlaySessionId)
        XCTAssertNotEqual(playSession3, playSession2)
        tracker.recordStop(at: 5.0, wasPlaying: true, trigger: "stop", endReason: "stop")
        XCTAssertNil(tracker.activePlaySessionId)

        _ = recorder.flushSynchronouslyForTermination(includeSQLiteCacheHitRates: false)

        let eventsAsc = try db.fetchObservabilityAudioEvents(sessionID: sessionId, limit: 100).reversed()
        let actions = eventsAsc.map(\.action)
        XCTAssertEqual(
            actions,
            [
                "play", "pause", "resume", "skip_forward", "rate_change",
                "track_switch", "play", "complete", "replay_from_end", "stop",
            ]
        )

        let trackAEvents = eventsAsc.prefix(6)
        XCTAssertTrue(trackAEvents.allSatisfy { $0.play_session_id == playSession1 })
        let switchEvent = try XCTUnwrap(eventsAsc.first { $0.action == "track_switch" })
        XCTAssertEqual(switchEvent.bar_surface, "speaking_user_bar")
        XCTAssertEqual(switchEvent.track_kind, "user_answer")
        XCTAssertTrue(switchEvent.meta_json?.contains("\"to_track_kind\":\"model_answer\"") == true)

        let replayEvent = try XCTUnwrap(eventsAsc.first { $0.action == "replay_from_end" })
        XCTAssertEqual(replayEvent.play_session_id, playSession3)
        XCTAssertEqual(replayEvent.from_sec ?? -1, 30.0, accuracy: 0.001)
        XCTAssertEqual(replayEvent.to_sec ?? -1, 0.0, accuracy: 0.001)
    }

    @MainActor
    func testMergedIntervalUniqueCoverageRatioAndMaxReachedSec() {
        let tracker = AudioPlaybackTelemetryTracker()
        var capturedSpans: [ObsAudioPlaySpanDraft] = []
        tracker.onPlaySpanCompleted = { capturedSpans.append($0) }

        let ctx = AudioTrackContext(
            skill: "listening",
            entityType: "practice_log",
            entityId: 11,
            partIndex: 1,
            barSurface: "listening_main_bar",
            trackKind: "listening_part",
            audioLocalPath: "attachments/audio/listening_p1.mp3",
            trackDurationSec: 100.0
        )
        tracker.setContext(ctx)

        // Segment 1: [0, 20] -> 20s unique -> 0.20
        tracker.recordPlayStarted(fromSec: 0.0, playbackRate: 1.0, trigger: "play_button")
        tracker.recordPause(at: 20.0, wasPlaying: true)
        XCTAssertEqual(tracker.maxReachedSec, 20.0, accuracy: 0.001)

        // Segment 2 (overlapping replay): [10, 30] -> merged [0, 30] -> 30s unique (NOT 40s!) -> 0.30
        tracker.recordPlayStarted(fromSec: 10.0, playbackRate: 1.0, trigger: "play_button")
        tracker.recordPause(at: 30.0, wasPlaying: true)
        XCTAssertEqual(tracker.maxReachedSec, 30.0, accuracy: 0.001)

        // Segment 3 (disjoint): [60, 80] -> merged [0, 30] U [60, 80] -> 50s unique -> 0.50
        tracker.recordPlayStarted(fromSec: 60.0, playbackRate: 1.0, trigger: "play_button")
        tracker.notePlaybackProgress(85.5)
        XCTAssertEqual(tracker.maxReachedSec, 85.5, accuracy: 0.001)
        tracker.recordPause(at: 80.0, wasPlaying: true)

        // Segment 4 (bridging gap within 0.05s tolerance): [29.98, 60.02] -> merged [0, 80] -> 80s unique -> 0.80
        tracker.recordPlayStarted(fromSec: 29.98, playbackRate: 1.0, trigger: "play_button")
        tracker.recordComplete(at: 60.02)

        XCTAssertEqual(capturedSpans.count, 4)
        XCTAssertEqual(capturedSpans[0].coverageRatio ?? -1, 0.20, accuracy: 0.0005)
        XCTAssertEqual(capturedSpans[1].coverageRatio ?? -1, 0.30, accuracy: 0.0005)
        XCTAssertEqual(capturedSpans[2].coverageRatio ?? -1, 0.50, accuracy: 0.0005)
        XCTAssertEqual(capturedSpans[3].coverageRatio ?? -1, 0.80, accuracy: 0.0005)
        XCTAssertEqual(capturedSpans[3].endReason, "complete")
        XCTAssertEqual(tracker.maxReachedSec, 0.0, "Complete resets session maxReachedSec")
    }

    @MainActor
    func testPausedAndPlayingDiscreteAudioEventsAndScrubLifecycle() throws {
        let sessionId = "sess-audio-paused-events"
        let (db, _, recorder) = try IELTSTestSupport.makeTestDBAndRecorder(in: tempDir, name: "audio_paused", sessionId: sessionId)
        let tracker = AudioPlaybackTelemetryTracker(recorder: recorder)

        let ctx = AudioTrackContext(
            skill: "listening",
            entityType: "practice_log",
            entityId: 25,
            partIndex: 2,
            barSurface: "listening_main_bar",
            trackKind: "listening_part",
            audioLocalPath: "attachments/audio/listening_p2.mp3",
            trackDurationSec: 120.0
        )
        tracker.setContext(ctx)

        // Paused bar actions must ALL emit discrete obs_audio_events
        tracker.recordSkip(fromSec: 0.0, toSec: 0.0, requestedDelta: -5.0, wasPlaying: false, trigger: "skip")
        tracker.recordRateChange(fromRate: 1.0, toRate: 1.25, at: 0.0, wasPlaying: false, trigger: "speed_menu")

        // Scrub start/cancel idempotency while paused
        tracker.recordScrubStart(at: 0.0, wasPlaying: false)
        XCTAssertTrue(tracker.isScrubActive)
        tracker.recordScrubStart(at: 4.0, wasPlaying: false) // duplicate while active must be ignored
        tracker.recordScrubCancel(at: 12.0, wasPlaying: false)
        XCTAssertFalse(tracker.isScrubActive)
        tracker.recordScrubCancel(at: 12.0, wasPlaying: false) // duplicate cancel must be ignored

        // Scrub start -> commit while paused
        tracker.recordScrubStart(at: 0.0, wasPlaying: false)
        tracker.recordScrubCommit(fromSec: 0.0, toSec: 18.5, wasPlaying: false)

        // Marker click, retry, load error while paused
        tracker.recordSeek(
            fromSec: 18.5,
            toSec: 32.0,
            wasPlaying: false,
            trigger: "marker_tick",
            action: .markerClick,
            meta: ["q_num": "14", "part": "2"]
        )
        tracker.recordRetry(at: 0.0, previousError: "decode failed")
        tracker.recordLoadError(code: "audio_unplayable", message: "corrupt stream", at: 0.0, wasPlaying: false)

        _ = recorder.flushSynchronouslyForTermination(includeSQLiteCacheHitRates: false)

        let events = Array(try db.fetchObservabilityAudioEvents(sessionID: sessionId, limit: 100).reversed())
        XCTAssertEqual(
            events.map(\.action),
            [
                "skip_backward",
                "rate_change",
                "scrub_start",
                "scrub_cancel",
                "scrub_start",
                "scrub_commit",
                "marker_click",
                "retry",
                "load_error",
            ]
        )

        XCTAssertEqual(events[0].was_playing, false)
        XCTAssertTrue(events[0].meta_json?.contains("\"requested_delta_sec\":\"-5.00\"") == true)

        XCTAssertEqual(events[1].from_rate ?? -1, 1.0, accuracy: 0.001)
        XCTAssertEqual(events[1].to_rate ?? -1, 1.25, accuracy: 0.001)
        XCTAssertEqual(events[1].was_playing, false)

        XCTAssertEqual(events[3].from_sec ?? -1, 0.0, accuracy: 0.001)
        XCTAssertEqual(events[3].to_sec ?? -1, 12.0, accuracy: 0.001)
        XCTAssertEqual(events[3].end_reason, "scrub_cancel")

        XCTAssertEqual(events[5].from_sec ?? -1, 0.0, accuracy: 0.001)
        XCTAssertEqual(events[5].to_sec ?? -1, 18.5, accuracy: 0.001)
        XCTAssertEqual(events[5].delta_sec ?? -1, 18.5, accuracy: 0.001)

        XCTAssertEqual(events[6].to_sec ?? -1, 32.0, accuracy: 0.001)
        XCTAssertTrue(events[6].meta_json?.contains("\"q_num\":\"14\"") == true)

        XCTAssertEqual(events[7].end_reason, "retry")
        XCTAssertEqual(events[8].end_reason, "audio_unplayable")
    }

    @MainActor
    func testEnrichedV14PlaySpansThresholdLifecycleFlushAndSQLiteRoundTrip() throws {
        let sessionId = "sess-audio-v14-roundtrip"
        let (db, dbURL, recorder) = try IELTSTestSupport.makeTestDBAndRecorder(in: tempDir, name: "audio_v14_roundtrip", sessionId: sessionId)

        // Verify fallback resolution through ObservabilityLifecycleBridge.shared.recorder as well
        let previousBridgeRecorder = ObservabilityLifecycleBridge.shared.recorder
        ObservabilityLifecycleBridge.shared.recorder = recorder
        defer { ObservabilityLifecycleBridge.shared.recorder = previousBridgeRecorder }

        let tracker = AudioPlaybackTelemetryTracker()
        let drillContext = AudioTrackContext(
            skill: "speaking",
            entityType: "review_drill",
            entityId: 501,
            legacyLogId: 88,
            partIndex: 2,
            speakingTurnId: 12,
            reviewDrillId: 501,
            barSurface: "spoken_drill_previous",
            trackKind: "drill_previous",
            audioTakeId: 77,
            audioLocalPath: "attachments/audio/take77.m4a",
            trackDurationSec: 40.0
        )
        tracker.setContext(drillContext)

        // Micro-play below minimumPersistedDurationSec (0.05s): discrete events persist, span is dropped
        tracker.recordPlayStarted(fromSec: 0.0, playbackRate: 1.0, trigger: "play_button")
        tracker.recordPause(at: 0.02, wasPlaying: true, trigger: "play_button", endReason: "pause")

        // Real playback + resign_active (keeps playing) + app_terminate (ends session)
        tracker.recordPlayStarted(fromSec: 2.0, playbackRate: 1.25, trigger: "play_button")
        let expectedPlaySessionId = try XCTUnwrap(tracker.activePlaySessionId)

        tracker.flushForLifecycle(at: 12.0, isStillPlaying: true, playbackRate: 1.25, endReason: "resign_active")
        XCTAssertTrue(tracker.hasActiveSpan, "Active playback must reopen a span after resign_active")
        XCTAssertEqual(tracker.activePlaySessionId, expectedPlaySessionId)

        tracker.flushForLifecycle(at: 20.0, isStillPlaying: false, playbackRate: 1.25, endReason: "app_terminate")
        XCTAssertFalse(tracker.hasActiveSpan)
        XCTAssertNil(tracker.activePlaySessionId)

        _ = recorder.flushSynchronouslyForTermination(includeSQLiteCacheHitRates: false)

        let spans = try fetchAudioSpanRows(at: dbURL, sessionId: sessionId)
        XCTAssertEqual(spans.count, 2, "Micro-play (<0.05s) must be filtered while both lifecycle spans persist")

        let first = spans[0]
        XCTAssertEqual(first.logId, 88)
        XCTAssertEqual(first.partIndex, 2)
        XCTAssertEqual(first.startSec, 2.0, accuracy: 0.001)
        XCTAssertEqual(first.endSec, 12.0, accuracy: 0.001)
        XCTAssertEqual(first.playbackRate, 1.25, accuracy: 0.001)
        XCTAssertEqual(first.trigger, "play_button")
        XCTAssertEqual(first.skill, "speaking")
        XCTAssertEqual(first.entityType, "review_drill")
        XCTAssertEqual(first.entityId, 501)
        XCTAssertEqual(first.speakingTurnId, 12)
        XCTAssertEqual(first.reviewDrillId, 501)
        XCTAssertEqual(first.barSurface, "spoken_drill_previous")
        XCTAssertEqual(first.trackKind, "drill_previous")
        XCTAssertEqual(first.audioTakeId, 77)
        XCTAssertEqual(first.audioLocalPath, "attachments/audio/take77.m4a")
        XCTAssertEqual(first.playSessionId, expectedPlaySessionId)
        XCTAssertEqual(first.trackDurationSec ?? -1, 40.0, accuracy: 0.001)
        XCTAssertNotNil(first.wallListenedMs)
        XCTAssertEqual(first.endReason, "resign_active")
        XCTAssertEqual(first.coverageRatio ?? -1, 0.25, accuracy: 0.0005)

        let second = spans[1]
        XCTAssertEqual(second.startSec, 12.0, accuracy: 0.001)
        XCTAssertEqual(second.endSec, 20.0, accuracy: 0.001)
        XCTAssertEqual(second.trigger, "resign_active_continue")
        XCTAssertEqual(second.endReason, "app_terminate")
        XCTAssertEqual(second.playSessionId, expectedPlaySessionId)
        XCTAssertEqual(second.coverageRatio ?? -1, 0.45, accuracy: 0.0005)

        let persistedEvents = Array(
            try db.fetchObservabilityAudioEvents(sessionID: sessionId, reviewDrillID: 501, limit: 50).reversed()
        )
        XCTAssertEqual(persistedEvents.map(\.action), ["play", "pause", "resume"])
        XCTAssertTrue(persistedEvents.allSatisfy {
            $0.skill == "speaking"
                && $0.entity_type == "review_drill"
                && $0.entity_id == 501
                && $0.speaking_turn_id == 12
                && $0.review_drill_id == 501
                && $0.bar_surface == "spoken_drill_previous"
                && $0.track_kind == "drill_previous"
                && $0.audio_take_id == 77
                && $0.audio_local_path == "attachments/audio/take77.m4a"
        })

        let summary = try db.fetchObservabilitySummary(sessionID: sessionId)
        XCTAssertEqual(summary.audio_events_count, 3)
    }

    @MainActor
    func testDirectRecordSeekWhilePausedAndPlaying() throws {
        let sessionId = "sess-audio-direct-seek"
        let (db, dbURL, recorder) = try IELTSTestSupport.makeTestDBAndRecorder(in: tempDir, name: "audio_direct_seek", sessionId: sessionId)
        let tracker = AudioPlaybackTelemetryTracker(recorder: recorder)

        let ctx = AudioTrackContext(
            skill: "listening",
            entityType: "practice_log",
            entityId: 33,
            partIndex: 1,
            barSurface: "listening_main_bar",
            trackKind: "listening_part",
            audioLocalPath: "attachments/audio/listening_p1.mp3",
            trackDurationSec: 120.0
        )
        tracker.setContext(ctx)

        // Direct recordSeek while paused: creates session, emits seek with empty end_reason, no span flushed
        tracker.recordSeek(
            fromSec: 10.0,
            toSec: 25.5,
            wasPlaying: false,
            trigger: "timeline_click",
            meta: ["source": "transcript"]
        )
        let expectedSessionId = try XCTUnwrap(tracker.activePlaySessionId)
        XCTAssertFalse(expectedSessionId.isEmpty)
        XCTAssertFalse(tracker.hasActiveSpan)

        // Direct recordSeek while playing: flushes active span with endReason "seek" and emits seek event
        tracker.recordPlayStarted(fromSec: 25.5, playbackRate: 1.0, trigger: "play_button")
        XCTAssertTrue(tracker.hasActiveSpan)
        tracker.recordSeek(
            fromSec: 40.0,
            toSec: 12.25,
            wasPlaying: true,
            trigger: "keyboard_seek"
        )
        XCTAssertFalse(tracker.hasActiveSpan)
        XCTAssertEqual(tracker.activePlaySessionId, expectedSessionId)

        _ = recorder.flushSynchronouslyForTermination(includeSQLiteCacheHitRates: false)

        let events = Array(try db.fetchObservabilityAudioEvents(sessionID: sessionId, limit: 100).reversed())
        XCTAssertEqual(events.map(\.action), ["seek", "resume", "seek"])

        let pausedSeek = events[0]
        XCTAssertEqual(pausedSeek.play_session_id, expectedSessionId)
        XCTAssertEqual(pausedSeek.from_sec ?? -1, 10.0, accuracy: 0.001)
        XCTAssertEqual(pausedSeek.to_sec ?? -1, 25.5, accuracy: 0.001)
        XCTAssertEqual(pausedSeek.delta_sec ?? -1, 15.5, accuracy: 0.001)
        XCTAssertEqual(pausedSeek.was_playing, false)
        XCTAssertEqual(pausedSeek.trigger, "timeline_click")
        XCTAssertEqual(pausedSeek.end_reason, "")
        XCTAssertTrue(pausedSeek.meta_json?.contains("\"source\":\"transcript\"") == true)

        let playingSeek = events[2]
        XCTAssertEqual(playingSeek.play_session_id, expectedSessionId)
        XCTAssertEqual(playingSeek.from_sec ?? -1, 40.0, accuracy: 0.001)
        XCTAssertEqual(playingSeek.to_sec ?? -1, 12.25, accuracy: 0.001)
        XCTAssertEqual(playingSeek.delta_sec ?? -1, -27.75, accuracy: 0.001)
        XCTAssertEqual(playingSeek.was_playing, true)
        XCTAssertEqual(playingSeek.trigger, "keyboard_seek")
        XCTAssertEqual(playingSeek.end_reason, "seek")

        let spans = try fetchAudioSpanRows(at: dbURL, sessionId: sessionId)
        XCTAssertEqual(spans.count, 1)
        XCTAssertEqual(spans[0].startSec, 25.5, accuracy: 0.001)
        XCTAssertEqual(spans[0].endSec, 40.0, accuracy: 0.001)
        XCTAssertEqual(spans[0].endReason, "seek")
        XCTAssertEqual(spans[0].playSessionId, expectedSessionId)
    }

    @MainActor
    func testRecordStopNoOpAndPauseStopFlushOrderEdgeCases() throws {
        let sessionId = "sess-audio-stop-noop"
        let (db, _, recorder) = try IELTSTestSupport.makeTestDBAndRecorder(in: tempDir, name: "audio_stop_noop", sessionId: sessionId)
        let tracker = AudioPlaybackTelemetryTracker(recorder: recorder)

        let ctx = AudioTrackContext(
            skill: "listening",
            entityType: "practice_log",
            entityId: 44,
            partIndex: 1,
            barSurface: "listening_main_bar",
            trackKind: "listening_part",
            audioLocalPath: "attachments/audio/listening_p1.mp3",
            trackDurationSec: 90.0
        )
        tracker.setContext(ctx)

        // No-op recordStop: wasPlaying == false && activePlaySessionId == nil -> no event emitted, state still reset
        tracker.notePlaybackProgress(15.0)
        XCTAssertNil(tracker.activePlaySessionId)
        XCTAssertEqual(tracker.maxReachedSec, 15.0, accuracy: 0.001)
        tracker.recordStop(at: 15.0, wasPlaying: false, trigger: "stop", endReason: "stop")
        XCTAssertNil(tracker.activePlaySessionId)
        XCTAssertEqual(tracker.maxReachedSec, 0.0, accuracy: 0.001)

        // recordStop with wasPlaying == true && activePlaySessionId == nil -> emits stop with "" session ID (no new session)
        tracker.notePlaybackProgress(18.5)
        tracker.recordStop(at: 18.5, wasPlaying: true, trigger: "lifecycle", endReason: "cleanup")
        XCTAssertNil(tracker.activePlaySessionId)
        XCTAssertEqual(tracker.maxReachedSec, 0.0, accuracy: 0.001)

        // recordPause flushes active span before formatting max_reached_sec metadata
        tracker.recordPlayStarted(fromSec: 0.0, playbackRate: 1.0, trigger: "play_button")
        tracker.recordPause(at: 12.5, wasPlaying: true, trigger: "play_button", endReason: "pause")
        XCTAssertEqual(tracker.maxReachedSec, 12.5, accuracy: 0.001)

        _ = recorder.flushSynchronouslyForTermination(includeSQLiteCacheHitRates: false)

        let events = Array(try db.fetchObservabilityAudioEvents(sessionID: sessionId, limit: 100).reversed())
        XCTAssertEqual(events.map(\.action), ["stop", "play", "pause"])

        let stopEvent = events[0]
        XCTAssertEqual(stopEvent.play_session_id, "")
        XCTAssertEqual(stopEvent.from_sec ?? -1, 18.5, accuracy: 0.001)
        XCTAssertEqual(stopEvent.to_sec ?? -1, 18.5, accuracy: 0.001)
        XCTAssertEqual(stopEvent.delta_sec ?? -1, 0.0, accuracy: 0.001)
        XCTAssertEqual(stopEvent.was_playing, true)
        XCTAssertEqual(stopEvent.trigger, "lifecycle")
        XCTAssertEqual(stopEvent.end_reason, "cleanup")
        XCTAssertTrue(stopEvent.meta_json?.contains("\"max_reached_sec\":\"18.50\"") == true)

        let pauseEvent = events[2]
        XCTAssertFalse(pauseEvent.play_session_id.isEmpty)
        XCTAssertEqual(pauseEvent.from_sec ?? -1, 12.5, accuracy: 0.001)
        XCTAssertEqual(pauseEvent.to_sec ?? -1, 12.5, accuracy: 0.001)
        XCTAssertEqual(pauseEvent.delta_sec ?? -1, 0.0, accuracy: 0.001)
        XCTAssertTrue(pauseEvent.meta_json?.contains("\"max_reached_sec\":\"12.50\"") == true)
    }

    @MainActor
    func testActivePlaybackScrubCancelReopensSpanAndCompletePreservesNonZeroDelta() throws {
        let sessionId = "sess-audio-scrub-cancel-reopen"
        let (db, dbURL, recorder) = try IELTSTestSupport.makeTestDBAndRecorder(in: tempDir, name: "audio_scrub_cancel_reopen", sessionId: sessionId)
        let tracker = AudioPlaybackTelemetryTracker(recorder: recorder)

        let ctx = AudioTrackContext(
            skill: "listening",
            entityType: "practice_log",
            entityId: 55,
            partIndex: 1,
            barSurface: "listening_main_bar",
            trackKind: "listening_part",
            audioLocalPath: "attachments/audio/listening_p1.mp3",
            trackDurationSec: 100.0
        )
        tracker.setContext(ctx)

        tracker.recordPlayStarted(fromSec: 0.0, playbackRate: 1.25, trigger: "play_button")
        let playSessionId = try XCTUnwrap(tracker.activePlaySessionId)
        XCTAssertTrue(tracker.hasActiveSpan)

        // Scrub start flushes [0, 20] and clears activeSpan
        tracker.recordScrubStart(at: 20.0, wasPlaying: true)
        XCTAssertTrue(tracker.isScrubActive)
        XCTAssertFalse(tracker.hasActiveSpan)

        // Scrub cancel while playing with reopenSpanIfPlaying: true reopens activeSpan at 25.0
        tracker.recordScrubCancel(
            at: 25.0,
            wasPlaying: true,
            reopenSpanIfPlaying: true,
            playbackRate: 1.25
        )
        XCTAssertFalse(tracker.isScrubActive)
        XCTAssertTrue(tracker.hasActiveSpan)
        XCTAssertEqual(tracker.activePlaySessionId, playSessionId)

        // Duplicate scrub cancel must be ignored (no second event, reopened span start stays at 25.0)
        tracker.recordScrubCancel(
            at: 30.0,
            wasPlaying: true,
            reopenSpanIfPlaying: true,
            playbackRate: 1.25
        )
        XCTAssertTrue(tracker.hasActiveSpan)

        // Subsequent pause persists the reopened span [25, 50] with trigger "scrub_cancel"
        tracker.recordPause(at: 50.0, wasPlaying: true, trigger: "play_button", endReason: "pause")
        XCTAssertFalse(tracker.hasActiveSpan)
        XCTAssertEqual(tracker.activePlaySessionId, playSessionId)

        // Resume and complete without pre-flushing: recordComplete reads activeSpan?.startSec (50.0)
        tracker.recordPlayStarted(fromSec: 50.0, playbackRate: 1.25, trigger: "play_button")
        XCTAssertTrue(tracker.hasActiveSpan)
        tracker.recordComplete(at: 100.0, trigger: "playback_end")
        XCTAssertFalse(tracker.hasActiveSpan)
        XCTAssertNil(tracker.activePlaySessionId)

        _ = recorder.flushSynchronouslyForTermination(includeSQLiteCacheHitRates: false)

        let events = Array(try db.fetchObservabilityAudioEvents(sessionID: sessionId, limit: 100).reversed())
        XCTAssertEqual(
            events.map(\.action),
            ["play", "scrub_start", "scrub_cancel", "pause", "resume", "complete"]
        )

        let scrubCancelEvent = events[2]
        XCTAssertEqual(scrubCancelEvent.play_session_id, playSessionId)
        XCTAssertEqual(scrubCancelEvent.from_sec ?? -1, 20.0, accuracy: 0.001)
        XCTAssertEqual(scrubCancelEvent.to_sec ?? -1, 25.0, accuracy: 0.001)
        XCTAssertEqual(scrubCancelEvent.delta_sec ?? -1, 5.0, accuracy: 0.001)
        XCTAssertEqual(scrubCancelEvent.was_playing, true)
        XCTAssertEqual(scrubCancelEvent.end_reason, "scrub_cancel")

        let completeEvent = events[5]
        XCTAssertEqual(completeEvent.play_session_id, playSessionId)
        XCTAssertEqual(completeEvent.from_sec ?? -1, 50.0, accuracy: 0.001)
        XCTAssertEqual(completeEvent.to_sec ?? -1, 100.0, accuracy: 0.001)
        XCTAssertEqual(completeEvent.delta_sec ?? -1, 50.0, accuracy: 0.001)
        XCTAssertEqual(completeEvent.end_reason, "complete")
        XCTAssertTrue(completeEvent.meta_json?.contains("\"coverage_ratio\":\"0.9500\"") == true)

        let spans = try fetchAudioSpanRows(at: dbURL, sessionId: sessionId)
        XCTAssertEqual(spans.count, 3)

        XCTAssertEqual(spans[0].startSec, 0.0, accuracy: 0.001)
        XCTAssertEqual(spans[0].endSec, 20.0, accuracy: 0.001)
        XCTAssertEqual(spans[0].endReason, "scrub")
        XCTAssertEqual(spans[0].coverageRatio ?? -1, 0.20, accuracy: 0.0005)

        XCTAssertEqual(spans[1].startSec, 25.0, accuracy: 0.001)
        XCTAssertEqual(spans[1].endSec, 50.0, accuracy: 0.001)
        XCTAssertEqual(spans[1].playbackRate, 1.25, accuracy: 0.001)
        XCTAssertEqual(spans[1].trigger, "scrub_cancel")
        XCTAssertEqual(spans[1].endReason, "pause")
        XCTAssertEqual(spans[1].playSessionId, playSessionId)
        XCTAssertEqual(spans[1].coverageRatio ?? -1, 0.45, accuracy: 0.0005)

        XCTAssertEqual(spans[2].startSec, 50.0, accuracy: 0.001)
        XCTAssertEqual(spans[2].endSec, 100.0, accuracy: 0.001)
        XCTAssertEqual(spans[2].endReason, "complete")
        XCTAssertEqual(spans[2].playSessionId, playSessionId)
        XCTAssertEqual(spans[2].coverageRatio ?? -1, 0.95, accuracy: 0.0005)
    }

    @MainActor
    func testScrubCancelDoesNotReopenSpanWhenOptOutOrPausedBeforeCancel() throws {
        let sessionId = "sess-audio-scrub-cancel-no-reopen"
        let (db, dbURL, recorder) = try IELTSTestSupport.makeTestDBAndRecorder(in: tempDir, name: "audio_scrub_cancel_no_reopen", sessionId: sessionId)
        let tracker = AudioPlaybackTelemetryTracker(recorder: recorder)

        let ctx = AudioTrackContext(
            skill: "speaking",
            entityType: "review_drill",
            entityId: 66,
            partIndex: 2,
            barSurface: "spoken_drill_previous",
            trackKind: "drill_previous",
            audioLocalPath: "attachments/audio/drill66.m4a",
            trackDurationSec: 80.0
        )
        tracker.setContext(ctx)

        // Pause / haltPlayback cancels scrub with wasPlaying: true and reopenSpanIfPlaying: false
        tracker.recordPlayStarted(fromSec: 0.0, playbackRate: 1.0, trigger: "play_button")
        tracker.recordScrubStart(at: 15.0, wasPlaying: true)
        XCTAssertFalse(tracker.hasActiveSpan)
        tracker.recordScrubCancel(at: 15.0, wasPlaying: true, reopenSpanIfPlaying: false)
        XCTAssertFalse(tracker.hasActiveSpan)
        XCTAssertFalse(tracker.isScrubActive)
        tracker.recordPause(at: 15.0, wasPlaying: true, trigger: "play_button", endReason: "pause")
        XCTAssertFalse(tracker.hasActiveSpan)

        // Scrub started while playing, but playback paused before cancel (wasPlaying: false)
        tracker.recordPlayStarted(fromSec: 15.0, playbackRate: 1.0, trigger: "play_button")
        tracker.recordScrubStart(at: 30.0, wasPlaying: true)
        tracker.recordScrubCancel(at: 30.0, wasPlaying: false, reopenSpanIfPlaying: true, playbackRate: 1.0)
        XCTAssertFalse(tracker.hasActiveSpan, "Span must not reopen when playback is already paused at cancel time")
        XCTAssertFalse(tracker.isScrubActive)

        _ = recorder.flushSynchronouslyForTermination(includeSQLiteCacheHitRates: false)

        let events = Array(try db.fetchObservabilityAudioEvents(sessionID: sessionId, limit: 100).reversed())
        XCTAssertEqual(
            events.map(\.action),
            ["play", "scrub_start", "scrub_cancel", "pause", "resume", "scrub_start", "scrub_cancel"]
        )
        XCTAssertEqual(events[2].was_playing, true)
        XCTAssertEqual(events[6].was_playing, true)

        let spans = try fetchAudioSpanRows(at: dbURL, sessionId: sessionId)
        XCTAssertEqual(spans.count, 2, "Only the two pre-scrub spans should persist with no dangling spans")
        XCTAssertEqual(spans[0].startSec, 0.0, accuracy: 0.001)
        XCTAssertEqual(spans[0].endSec, 15.0, accuracy: 0.001)
        XCTAssertEqual(spans[0].endReason, "scrub")
        XCTAssertEqual(spans[1].startSec, 15.0, accuracy: 0.001)
        XCTAssertEqual(spans[1].endSec, 30.0, accuracy: 0.001)
        XCTAssertEqual(spans[1].endReason, "scrub")
    }

    @MainActor
    func testListeningSliceOffsetTranslatesPersistedSpanWhilePreservingRelativeEventsAndCoverage() throws {
        let sessionId = "sess-audio-slice-offset"
        let (db, dbURL, recorder) = try IELTSTestSupport.makeTestDBAndRecorder(in: tempDir, name: "audio_slice_offset", sessionId: sessionId)
        let tracker = AudioPlaybackTelemetryTracker(recorder: recorder)

        let sliceContext = AudioTrackContext(
            skill: "listening",
            entityType: "review_drill",
            entityId: 901,
            legacyLogId: 42,
            partIndex: 2,
            reviewDrillId: 901,
            barSurface: "listening_cloze_bar",
            trackKind: "listening_slice",
            audioLocalPath: "attachments/audio/c18_t1_p2.mp3",
            trackDurationSec: 30.0,
            spanTimeOffsetSec: 120.0
        )
        tracker.setContext(sliceContext)

        tracker.recordPlayStarted(fromSec: 2.0, playbackRate: 1.0, trigger: "play_button")
        tracker.recordPause(at: 17.0, wasPlaying: true, trigger: "play_button", endReason: "pause")

        tracker.updateSpanTimeOffset(125.0)
        tracker.recordPlayStarted(fromSec: 0.0, playbackRate: 1.25, trigger: "replay")
        tracker.recordComplete(at: 15.0, trigger: "playback_end")

        _ = recorder.flushSynchronouslyForTermination(includeSQLiteCacheHitRates: false)

        let spans = try fetchAudioSpanRows(at: dbURL, sessionId: sessionId)
        XCTAssertEqual(spans.count, 2)

        XCTAssertEqual(spans[0].logId, 42)
        XCTAssertEqual(spans[0].partIndex, 2)
        XCTAssertEqual(spans[0].startSec, 122.0, accuracy: 0.001)
        XCTAssertEqual(spans[0].endSec, 137.0, accuracy: 0.001)
        XCTAssertEqual(spans[0].trackKind, "listening_slice")
        XCTAssertEqual(spans[0].coordSpace, ObsAudioPlaySpanDraft.coordSpaceAbsolute)
        XCTAssertEqual(spans[0].coverageRatio ?? -1, 0.5, accuracy: 0.0005)

        XCTAssertEqual(spans[1].startSec, 125.0, accuracy: 0.001)
        XCTAssertEqual(spans[1].endSec, 140.0, accuracy: 0.001)
        XCTAssertEqual(spans[1].coordSpace, ObsAudioPlaySpanDraft.coordSpaceAbsolute)
        let secondCoverage = try XCTUnwrap(spans[1].coverageRatio)
        XCTAssertGreaterThanOrEqual(secondCoverage, 0.0)
        XCTAssertLessThanOrEqual(secondCoverage, 1.0)
        XCTAssertEqual(secondCoverage, 17.0 / 30.0, accuracy: 0.0005)

        // Discrete obs_audio_events must stay in slice-relative coordinates.
        let events = Array(try db.fetchObservabilityAudioEvents(sessionID: sessionId, reviewDrillID: 901, limit: 20).reversed())
        XCTAssertEqual(events.map(\.action), ["resume", "pause", "play", "complete"])
        XCTAssertEqual(events[0].from_sec ?? -1, 2.0, accuracy: 0.001)
        XCTAssertEqual(events[1].from_sec ?? -1, 17.0, accuracy: 0.001)
        XCTAssertEqual(events[2].from_sec ?? -1, 0.0, accuracy: 0.001)
        XCTAssertEqual(events[3].from_sec ?? -1, 0.0, accuracy: 0.001)
        XCTAssertEqual(events[3].to_sec ?? -1, 15.0, accuracy: 0.001)
    }

    @MainActor
    func testSetContextWithDifferentSliceOffsetFlushesActiveSpanUsingPreviousOffset() throws {
        var captured: [ObsAudioPlaySpanDraft] = []
        let tracker = AudioPlaybackTelemetryTracker()
        tracker.onPlaySpanCompleted = { captured.append($0) }

        let sliceA = AudioTrackContext(
            skill: "listening",
            entityType: "review_drill",
            entityId: 901,
            legacyLogId: 42,
            partIndex: 2,
            reviewDrillId: 901,
            barSurface: "listening_cloze_bar",
            trackKind: "listening_slice",
            audioLocalPath: "attachments/audio/c18_t1_p2.mp3",
            trackDurationSec: 20.0,
            spanTimeOffsetSec: 100.0
        )
        let sliceB = AudioTrackContext(
            skill: "listening",
            entityType: "review_drill",
            entityId: 901,
            legacyLogId: 42,
            partIndex: 2,
            reviewDrillId: 901,
            barSurface: "listening_cloze_bar",
            trackKind: "listening_slice",
            audioLocalPath: "attachments/audio/c18_t1_p2.mp3",
            trackDurationSec: 25.0,
            spanTimeOffsetSec: 200.0
        )

        tracker.setContext(sliceA)
        tracker.recordPlayStarted(fromSec: 1.0, playbackRate: 1.0, trigger: "autoplay")

        // Mid-span reconfigure to slice B on the same track identity must flush slice A with offset 100.0!
        tracker.setContext(
            sliceB,
            currentPositionSec: 9.0,
            wasPlaying: true,
            endReason: "reconfigure",
            emitTrackSwitch: false,
            trigger: "reconfigure"
        )
        XCTAssertEqual(captured.count, 1)
        XCTAssertEqual(captured[0].startSec, 101.0, accuracy: 0.001)
        XCTAssertEqual(captured[0].endSec, 109.0, accuracy: 0.001)
        XCTAssertEqual(captured[0].endReason, "reconfigure")
        XCTAssertEqual(captured[0].coordSpace, ObsAudioPlaySpanDraft.coordSpaceAbsolute)

        tracker.recordPlayStarted(fromSec: 0.0, playbackRate: 1.0, trigger: "reconfigure")
        tracker.recordPause(at: 6.0, wasPlaying: true, trigger: "play_button", endReason: "pause")

        XCTAssertEqual(captured.count, 2)
        XCTAssertEqual(captured[1].startSec, 200.0, accuracy: 0.001)
        XCTAssertEqual(captured[1].endSec, 206.0, accuracy: 0.001)
        XCTAssertEqual(captured[1].endReason, "pause")
        XCTAssertEqual(captured[1].coordSpace, ObsAudioPlaySpanDraft.coordSpaceAbsolute)
    }
}
