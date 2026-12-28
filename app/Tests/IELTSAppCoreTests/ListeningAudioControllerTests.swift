import Foundation
import IELTSData
import IELTSViews
import XCTest

final class ListeningAudioControllerTests: XCTestCase {
    private var tempDir: URL!

    override func setUpWithError() throws {
        try super.setUpWithError()
        tempDir = try makeTempDirectory(prefix: "ielts-listening-controller-tests")
    }

    private func makeListeningAudioFile(named fileName: String, durationSeconds: Double = 0.25) throws -> URL {
        let url = tempDir
            .appending(path: "attachments/audio", directoryHint: .isDirectory)
            .appending(component: fileName, directoryHint: .notDirectory)
        try IELTSTestSupport.writeSilentWAV(to: url, sampleRate: 8000, durationSeconds: durationSeconds)
        return url
    }

    @MainActor
    private func makeController(missingFileError: String? = nil) -> (controller: ListeningAudioController, rateKey: String) {
        let rateKey = "ielts.tests.listeningControllerRate.\(UUID().uuidString)"
        let controller = ListeningAudioController(
            rateDefaultsKey: rateKey,
            missingFileError: missingFileError
        )
        return (controller, rateKey)
    }

    @MainActor
    func testConfigureSelectPartAndPlayFromEmitIdenticalListeningTrackContextMetadata() throws {
        let sessionId = "sess-listening-context-parity"
        let (db, _, recorder) = try IELTSTestSupport.makeTestDBAndRecorder(in: tempDir, name: "context_parity", sessionId: sessionId)
        let (controller, rateKey) = makeController()
        defer {
            controller.cleanup()
            UserDefaults.standard.removeObject(forKey: rateKey)
        }
        controller.attachObservabilityRecorder(recorder)

        let part1URL = try makeListeningAudioFile(named: "listening_p1.wav")
        let part2URL = try makeListeningAudioFile(named: "listening_p2.wav")
        let part3URL = try makeListeningAudioFile(named: "listening_p3.wav")
        let parts = [
            AudioPartSegment(part: 1, title: "Part 1", localAudioURL: part1URL),
            AudioPartSegment(part: 2, title: "Part 2", localAudioURL: part2URL),
            AudioPartSegment(part: 3, title: "Part 3", localAudioURL: part3URL),
        ]

        controller.configure(parts: parts, initialPart: 1, logId: 42)
        XCTAssertEqual(
            controller.telemetryTracker.context,
            AudioTrackContext(
                skill: "listening",
                entityType: "practice_log",
                entityId: 42,
                legacyLogId: 42,
                partIndex: 1,
                barSurface: "listening_main_bar",
                trackKind: "listening_part",
                audioLocalPath: "attachments/audio/listening_p1.wav",
                trackDurationSec: nil
            )
        )

        controller.selectPart(2, autoPlay: false, trigger: "tab")
        XCTAssertEqual(
            controller.telemetryTracker.context,
            AudioTrackContext(
                skill: "listening",
                entityType: "practice_log",
                entityId: 42,
                legacyLogId: 42,
                partIndex: 2,
                barSurface: "listening_main_bar",
                trackKind: "listening_part",
                audioLocalPath: "attachments/audio/listening_p2.wav",
                trackDurationSec: nil
            )
        )

        controller.playFrom(part: 3, seconds: 10.0, leadIn: 3.0, trigger: "marker_tick", markerQNum: 21)
        XCTAssertEqual(
            controller.telemetryTracker.context,
            AudioTrackContext(
                skill: "listening",
                entityType: "practice_log",
                entityId: 42,
                legacyLogId: 42,
                partIndex: 3,
                barSurface: "listening_main_bar",
                trackKind: "listening_part",
                audioLocalPath: "attachments/audio/listening_p3.wav",
                trackDurationSec: nil
            )
        )

        _ = recorder.flushSynchronouslyForTermination(includeSQLiteCacheHitRates: false)
        let switchEvents = Array(try db.fetchObservabilityAudioEvents(sessionID: sessionId, limit: 100).reversed())
            .filter { $0.action == ObsAudioEventAction.trackSwitch.rawValue }

        XCTAssertEqual(switchEvents.count, 2)
        XCTAssertEqual(switchEvents[0].end_reason, "part_switch")
        XCTAssertEqual(switchEvents[0].trigger, "tab")
        XCTAssertEqual(switchEvents[0].skill, "listening")
        XCTAssertEqual(switchEvents[0].entity_type, "practice_log")
        XCTAssertEqual(switchEvents[0].entity_id, 42)
        XCTAssertEqual(switchEvents[0].bar_surface, "listening_main_bar")
        XCTAssertEqual(switchEvents[0].track_kind, "listening_part")
        XCTAssertTrue(switchEvents[0].meta_json?.contains("\"from_part\":\"1\"") == true)
        XCTAssertTrue(switchEvents[0].meta_json?.contains("\"to_part\":\"2\"") == true)

        XCTAssertEqual(switchEvents[1].end_reason, "part_switch")
        XCTAssertEqual(switchEvents[1].trigger, "marker_tick")
        XCTAssertEqual(switchEvents[1].skill, "listening")
        XCTAssertEqual(switchEvents[1].entity_type, "practice_log")
        XCTAssertEqual(switchEvents[1].entity_id, 42)
        XCTAssertEqual(switchEvents[1].bar_surface, "listening_main_bar")
        XCTAssertEqual(switchEvents[1].track_kind, "listening_part")
        XCTAssertTrue(switchEvents[1].meta_json?.contains("\"from_part\":\"2\"") == true)
        XCTAssertTrue(switchEvents[1].meta_json?.contains("\"to_part\":\"3\"") == true)
    }

    @MainActor
    func testConfigurePreservesSwitchedLogEndReasonAndEmitTrackSwitch() throws {
        let sessionId = "sess-listening-configure-switch"
        let (db, _, recorder) = try IELTSTestSupport.makeTestDBAndRecorder(in: tempDir, name: "configure_switch", sessionId: sessionId)
        let (controller, rateKey) = makeController()
        defer {
            controller.cleanup()
            UserDefaults.standard.removeObject(forKey: rateKey)
        }
        controller.attachObservabilityRecorder(recorder)

        let part1URL = try makeListeningAudioFile(named: "cfg_p1.wav")
        let part2URL = try makeListeningAudioFile(named: "cfg_p2.wav")
        let parts = [
            AudioPartSegment(part: 1, title: "Part 1", localAudioURL: part1URL),
            AudioPartSegment(part: 2, title: "Part 2", localAudioURL: part2URL),
        ]

        // Initial configure: switchedLog == false -> no track_switch emitted.
        controller.configure(parts: parts, initialPart: 1, logId: 100)
        controller.telemetryTracker.recordPlayStarted(fromSec: 0.0, playbackRate: 1.0, trigger: "play_button")
        XCTAssertTrue(controller.telemetryTracker.hasActiveSpan)

        // Same logId reconfigure to a different part: switchedLog == false, endReason == "reconfigure".
        controller.configure(parts: parts, initialPart: 2, logId: 100)
        XCTAssertFalse(controller.telemetryTracker.hasActiveSpan)

        // Different logId configure: switchedLog == true, endReason == "track_switch", emitTrackSwitch == true.
        controller.configure(parts: parts, initialPart: 1, logId: 200)
        XCTAssertEqual(controller.telemetryTracker.context?.entityId, 200)
        XCTAssertEqual(controller.telemetryTracker.context?.legacyLogId, 200)

        // Nil logId clears context with endReason == "cleanup".
        controller.configure(parts: parts, initialPart: 1, logId: nil)
        XCTAssertNil(controller.telemetryTracker.context)

        _ = recorder.flushSynchronouslyForTermination(includeSQLiteCacheHitRates: false)
        let switchEvents = Array(try db.fetchObservabilityAudioEvents(sessionID: sessionId, limit: 100).reversed())
            .filter { $0.action == ObsAudioEventAction.trackSwitch.rawValue }

        XCTAssertEqual(switchEvents.count, 1)
        XCTAssertEqual(switchEvents[0].entity_id, 100)
        XCTAssertEqual(switchEvents[0].end_reason, "track_switch")
        XCTAssertEqual(switchEvents[0].trigger, "configure")
    }

    @MainActor
    func testSelectPartAndPlayFromDoNotOverwriteCustomTrackContext() throws {
        let sessionId = "sess-listening-custom-context"
        let (db, _, recorder) = try IELTSTestSupport.makeTestDBAndRecorder(in: tempDir, name: "custom_context", sessionId: sessionId)
        let (controller, rateKey) = makeController()
        defer {
            controller.cleanup()
            UserDefaults.standard.removeObject(forKey: rateKey)
        }
        controller.attachObservabilityRecorder(recorder)

        let part1URL = try makeListeningAudioFile(named: "custom_p1.wav")
        let part2URL = try makeListeningAudioFile(named: "custom_p2.wav")
        let part3URL = try makeListeningAudioFile(named: "custom_p3.wav")
        let parts = [
            AudioPartSegment(part: 1, title: "Part 1", localAudioURL: part1URL),
            AudioPartSegment(part: 2, title: "Part 2", localAudioURL: part2URL),
            AudioPartSegment(part: 3, title: "Part 3", localAudioURL: part3URL),
        ]

        controller.configure(parts: parts, initialPart: 1, logId: 42)

        let customContext = AudioTrackContext(
            skill: "speaking",
            entityType: "speaking_session",
            entityId: 99,
            legacyLogId: 99,
            partIndex: 1,
            speakingTurnId: 7,
            barSurface: "speaking_user_bar",
            trackKind: "user_answer",
            audioTakeId: 12,
            audioLocalPath: "attachments/audio/speaking_turn7.wav",
            trackDurationSec: 45.0
        )
        controller.setTrackContext(customContext, endReason: "track_switch", emitTrackSwitch: false, trigger: "play_button")

        controller.selectPart(2, autoPlay: false, trigger: "tab")
        XCTAssertEqual(controller.telemetryTracker.context?.skill, "speaking")
        XCTAssertEqual(controller.telemetryTracker.context?.entityType, "speaking_session")
        XCTAssertEqual(controller.telemetryTracker.context?.entityId, 99)
        XCTAssertEqual(controller.telemetryTracker.context?.speakingTurnId, 7)
        XCTAssertEqual(controller.telemetryTracker.context?.barSurface, "speaking_user_bar")
        XCTAssertEqual(controller.telemetryTracker.context?.trackKind, "user_answer")
        XCTAssertEqual(controller.telemetryTracker.context?.audioTakeId, 12)
        XCTAssertEqual(controller.telemetryTracker.context?.audioLocalPath, "attachments/audio/speaking_turn7.wav")
        XCTAssertEqual(controller.telemetryTracker.context?.partIndex, 2)

        controller.playFrom(part: 3, seconds: 5.0, leadIn: 0.0, trigger: "replay")
        XCTAssertEqual(controller.telemetryTracker.context?.skill, "speaking")
        XCTAssertEqual(controller.telemetryTracker.context?.entityType, "speaking_session")
        XCTAssertEqual(controller.telemetryTracker.context?.entityId, 99)
        XCTAssertEqual(controller.telemetryTracker.context?.speakingTurnId, 7)
        XCTAssertEqual(controller.telemetryTracker.context?.barSurface, "speaking_user_bar")
        XCTAssertEqual(controller.telemetryTracker.context?.trackKind, "user_answer")
        XCTAssertEqual(controller.telemetryTracker.context?.audioTakeId, 12)
        XCTAssertEqual(controller.telemetryTracker.context?.audioLocalPath, "attachments/audio/speaking_turn7.wav")
        XCTAssertEqual(controller.telemetryTracker.context?.partIndex, 3)

        _ = recorder.flushSynchronouslyForTermination(includeSQLiteCacheHitRates: false)
        let switchEvents = try db.fetchObservabilityAudioEvents(sessionID: sessionId, limit: 100)
            .filter { $0.action == ObsAudioEventAction.trackSwitch.rawValue }
        XCTAssertTrue(switchEvents.isEmpty, "Custom track context should not emit listening part_switch track_switch events")
    }

    @MainActor
    func testSelectPartAndPlayFromSkipContextCreationWhenActiveLogIdIsNil() throws {
        let (controller, rateKey) = makeController()
        defer {
            controller.cleanup()
            UserDefaults.standard.removeObject(forKey: rateKey)
        }

        let part1URL = try makeListeningAudioFile(named: "nolog_p1.wav")
        let part2URL = try makeListeningAudioFile(named: "nolog_p2.wav")
        let part3URL = try makeListeningAudioFile(named: "nolog_p3.wav")
        let parts = [
            AudioPartSegment(part: 1, title: "Part 1", localAudioURL: part1URL),
            AudioPartSegment(part: 2, title: "Part 2", localAudioURL: part2URL),
            AudioPartSegment(part: 3, title: "Part 3", localAudioURL: part3URL),
        ]

        controller.configure(parts: parts, initialPart: 1, logId: nil)
        XCTAssertNil(controller.telemetryTracker.context)

        controller.selectPart(2, autoPlay: false, trigger: "tab")
        XCTAssertNil(controller.telemetryTracker.context)
        XCTAssertEqual(controller.activePart, 2)

        controller.playFrom(part: 3, seconds: 5.0, leadIn: 0.0, trigger: "replay")
        XCTAssertNil(controller.telemetryTracker.context)
        XCTAssertEqual(controller.activePart, 3)
    }

    @MainActor
    func testSamePartReloadInSelectPartAndPlayFromDoesNotEmitTrackSwitch() async throws {
        let sessionId = "sess-listening-same-part-reload"
        let (db, _, recorder) = try IELTSTestSupport.makeTestDBAndRecorder(in: tempDir, name: "same_part_reload", sessionId: sessionId)
        let (controller, rateKey) = makeController(missingFileError: "missing")
        defer {
            controller.cleanup()
            UserDefaults.standard.removeObject(forKey: rateKey)
        }
        controller.attachObservabilityRecorder(recorder)

        let missingPart1URL = tempDir.appending(path: "attachments/audio/missing_p1.wav", directoryHint: .notDirectory)
        let parts = [
            AudioPartSegment(part: 1, title: "Part 1", localAudioURL: missingPart1URL),
        ]

        controller.configure(parts: parts, initialPart: 1, logId: 77)
        let configuredFailed = await IELTSTestSupport.waitUntil { controller.loadErrorMessage != nil && !controller.isLoading }
        XCTAssertTrue(configuredFailed, "Missing file validation should complete asynchronously")
        XCTAssertNotNil(controller.loadErrorMessage)

        controller.selectPart(1, autoPlay: false, trigger: "tab")
        let selectFailed = await IELTSTestSupport.waitUntil { controller.loadErrorMessage != nil && !controller.isLoading }
        XCTAssertTrue(selectFailed)

        controller.playFrom(part: 1, seconds: 2.0, leadIn: 0.0, trigger: "replay")
        let playFromFailed = await IELTSTestSupport.waitUntil { controller.loadErrorMessage != nil && !controller.isLoading }
        XCTAssertTrue(playFromFailed)

        XCTAssertEqual(controller.telemetryTracker.context?.entityId, 77)
        XCTAssertEqual(controller.telemetryTracker.context?.partIndex, 1)

        _ = recorder.flushSynchronouslyForTermination(includeSQLiteCacheHitRates: false)
        let switchEvents = try db.fetchObservabilityAudioEvents(sessionID: sessionId, limit: 100)
            .filter { $0.action == ObsAudioEventAction.trackSwitch.rawValue }
        XCTAssertTrue(switchEvents.isEmpty, "Reloading the same part must preserve emitTrackSwitch == false")
    }

    @MainActor
    func testRapidPartSwitchesCancelStaleLoadsAndSettleOnLatestPart() async throws {
        let (controller, rateKey) = makeController()
        defer {
            controller.cleanup()
            UserDefaults.standard.removeObject(forKey: rateKey)
        }

        let part1URL = try makeListeningAudioFile(named: "rapid_switch_p1.wav", durationSeconds: 0.3)
        let part2URL = try makeListeningAudioFile(named: "rapid_switch_p2.wav", durationSeconds: 0.4)
        let part3URL = try makeListeningAudioFile(named: "rapid_switch_p3.wav", durationSeconds: 0.5)
        let parts = [
            AudioPartSegment(part: 1, title: "Part 1", localAudioURL: part1URL),
            AudioPartSegment(part: 2, title: "Part 2", localAudioURL: part2URL),
            AudioPartSegment(part: 3, title: "Part 3", localAudioURL: part3URL),
        ]

        controller.configure(parts: parts, initialPart: 1, logId: 50)
        controller.selectPart(2, autoPlay: false, trigger: "tab")
        controller.selectPart(3, autoPlay: false, trigger: "tab")

        XCTAssertEqual(controller.activePart, 3)
        XCTAssertEqual(controller.loadedURL, part3URL)
        XCTAssertTrue(controller.isLoading)

        let ready = await IELTSTestSupport.waitUntil { controller.isReady && !controller.isLoading }
        XCTAssertTrue(ready, "Latest part should become ready after rapid switches")
        XCTAssertEqual(controller.activePart, 3)
        XCTAssertEqual(controller.loadedURL, part3URL)
        XCTAssertNil(controller.loadErrorMessage)
        XCTAssertGreaterThan(controller.duration, 0)
    }

    @MainActor
    func testPendingPlayAndPlayFromReplayAfterAsyncSetup() async throws {
        let (controller, rateKey) = makeController()
        defer {
            controller.cleanup()
            UserDefaults.standard.removeObject(forKey: rateKey)
        }

        let part1URL = try makeListeningAudioFile(named: "pending_p1.wav", durationSeconds: 1.0)
        let part2URL = try makeListeningAudioFile(named: "pending_p2.wav", durationSeconds: 1.0)
        let parts = [
            AudioPartSegment(part: 1, title: "Part 1", localAudioURL: part1URL),
            AudioPartSegment(part: 2, title: "Part 2", localAudioURL: part2URL),
        ]

        controller.configure(parts: parts, initialPart: 1, logId: 60)
        controller.selectPart(2, autoPlay: true, trigger: "tab")

        let playingPart2 = await IELTSTestSupport.waitUntil { controller.isReady && controller.isPlaying }
        XCTAssertTrue(playingPart2, "Queued autoPlay during async preparation should start playback once ready")
        XCTAssertEqual(controller.activePart, 2)
        XCTAssertEqual(controller.loadedURL, part2URL)

        controller.playFrom(part: 1, seconds: 0.2, leadIn: 0.0, trigger: "replay")
        let playingPart1 = await IELTSTestSupport.waitUntil { controller.isReady && controller.isPlaying && controller.loadedURL == part1URL }
        XCTAssertTrue(playingPart1, "Queued playFrom seek+autoPlay during async preparation should replay once ready")
        XCTAssertEqual(controller.activePart, 1)
    }

    @MainActor
    func testDrillClipAudioControllerAsyncConfigureSliceAndRapidSwitch() async throws {
        let wav1 = try makeListeningAudioFile(named: "drill_slice_1.wav", durationSeconds: 1.0)
        let wav2 = try makeListeningAudioFile(named: "drill_slice_2.wav", durationSeconds: 1.0)

        let drillAudio = DrillClipAudioController()
        defer { drillAudio.cleanup() }

        let stim1 = ClozeStimulus(kind: .audioClip, part: 1, audioStartSec: 0.0, audioEndSec: 0.6)
        let stim2 = ClozeStimulus(kind: .audioClip, part: 2, audioStartSec: 0.1, audioEndSec: 0.8)

        drillAudio.configureSlice(trackKey: "drill:1", url: wav1, stimulus: stim1, drillId: 1, autoPlay: false)
        drillAudio.configureSlice(trackKey: "drill:2", url: wav2, stimulus: stim2, drillId: 2, autoPlay: true)

        let readyAndPlaying = await IELTSTestSupport.waitUntil { drillAudio.isReady && drillAudio.isPlaying }
        XCTAssertTrue(readyAndPlaying, "DrillClipAudioController should finish async setup and start queued autoPlay")
        XCTAssertGreaterThan(drillAudio.clipDurationSec, 0)
    }

    @MainActor
    func testDrillClipAudioControllerReconfigureSliceFlushesSliceAWithOffsetAAndRecordsSliceBWithOffsetB() async throws {
        let wavURL = try makeListeningAudioFile(named: "drill_reconfigure_offsets.wav", durationSeconds: 12.0)

        let drillAudio = DrillClipAudioController()
        defer { drillAudio.cleanup() }

        var capturedSpans: [ObsAudioPlaySpanDraft] = []
        drillAudio.telemetryTracker.onPlaySpanCompleted = { draft in
            capturedSpans.append(draft)
        }

        // ClozeStimulus defaultAudioLeadInSec = 3.5, defaultAudioTailOutSec = 2.0:
        // Slice A: audioStartSec=4.5, audioEndSec=6.5 -> buffered window [1.0, 8.5] (offset A = 1.0)
        // Slice B: audioStartSec=9.5, audioEndSec=10.5 -> buffered window [6.0, 12.0] (offset B = 6.0)
        let stimA = ClozeStimulus(kind: .audioClip, part: 2, audioStartSec: 4.5, audioEndSec: 6.5)
        let stimB = ClozeStimulus(kind: .audioClip, part: 2, audioStartSec: 9.5, audioEndSec: 10.5)

        drillAudio.configureSlice(
            trackKey: "drill:reconfig",
            url: wavURL,
            stimulus: stimA,
            drillId: 701,
            autoPlay: true,
            logId: 42,
            partIndex: 2,
            trigger: "autoplay"
        )

        let playedSliceA = await IELTSTestSupport.waitUntil(timeout: 5.0) {
            drillAudio.isReady && drillAudio.isPlaying && drillAudio.currentRelativeTime >= 0.15
        }
        XCTAssertTrue(playedSliceA, "Slice A should become ready and play past minimum span threshold")
        XCTAssertEqual(drillAudio.windowStartSec, 1.0, accuracy: 0.001)

        // Mid-playback reconfigure on the SAME trackKey & URL to Slice B (offset B = 6.0).
        drillAudio.configureSlice(
            trackKey: "drill:reconfig",
            url: wavURL,
            stimulus: stimB,
            drillId: 701,
            autoPlay: true,
            logId: 42,
            partIndex: 2,
            trigger: "reconfigure"
        )

        XCTAssertEqual(drillAudio.windowStartSec, 6.0, accuracy: 0.001)
        XCTAssertEqual(capturedSpans.count, 1, "Reconfiguring mid-playback must immediately flush Slice A")
        let spanA = try XCTUnwrap(capturedSpans.first)
        XCTAssertEqual(spanA.endReason, "reconfigure")
        XCTAssertEqual(spanA.logId, 42)
        XCTAssertEqual(spanA.partIndex, 2)
        XCTAssertEqual(spanA.trackKind, "listening_slice")
        XCTAssertEqual(spanA.coordSpace, ObsAudioPlaySpanDraft.coordSpaceAbsolute)
        XCTAssertGreaterThanOrEqual(spanA.startSec, 1.0 - 0.01)
        XCTAssertLessThan(spanA.startSec, 2.0)
        XCTAssertGreaterThan(spanA.endSec, spanA.startSec + 0.05)
        XCTAssertLessThan(spanA.endSec, 5.5, "Slice A span must use offset A (1.0), never offset B (6.0)")

        let playedSliceB = await IELTSTestSupport.waitUntil(timeout: 5.0) {
            drillAudio.isReady && drillAudio.isPlaying && drillAudio.currentRelativeTime >= 0.15
        }
        XCTAssertTrue(playedSliceB, "Slice B should start playing from offset B after reconfigure")

        drillAudio.cleanup(endReason: "test_complete")

        XCTAssertEqual(capturedSpans.count, 2, "Stopping Slice B should flush its own span with offset B")
        let spanB = capturedSpans[1]
        XCTAssertEqual(spanB.logId, 42)
        XCTAssertEqual(spanB.partIndex, 2)
        XCTAssertEqual(spanB.trackKind, "listening_slice")
        XCTAssertEqual(spanB.coordSpace, ObsAudioPlaySpanDraft.coordSpaceAbsolute)
        XCTAssertGreaterThanOrEqual(spanB.startSec, 6.0 - 0.01)
        XCTAssertLessThan(spanB.startSec, 7.0)
        XCTAssertGreaterThan(spanB.endSec, spanB.startSec + 0.05)
        XCTAssertLessThanOrEqual(spanB.endSec, 12.0 + 0.01)
    }
}
