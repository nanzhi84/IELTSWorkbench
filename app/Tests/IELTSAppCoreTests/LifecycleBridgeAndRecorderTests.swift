import Foundation
import IELTSData
import IELTSViews
import XCTest

final class LifecycleBridgeAndRecorderTests: XCTestCase {
    @MainActor
    func testBridgeDispatchesObserversInAscendingRegistrationOrder() {
        let bridge = ObservabilityLifecycleBridge.shared
        let previousVisible = bridge.isWindowVisible
        bridge.notifyWindowVisibilityChanged(isVisible: true)
        defer { bridge.notifyWindowVisibilityChanged(isVisible: previousVisible) }

        let expectedOrder = Array(0..<12)
        var resignOrder: [Int] = []
        var activeOrder: [Int] = []
        var visibleOrder: [(Int, Bool)] = []
        var terminateOrder: [Int] = []
        var tokens: [UInt64] = []
        defer { tokens.forEach { bridge.unregister($0) } }

        for index in expectedOrder {
            let token = bridge.register(
                onResignActive: { resignOrder.append(index) },
                onBecomeActive: { activeOrder.append(index) },
                onVisibilityChanged: { isVisible in visibleOrder.append((index, isVisible)) },
                onTerminate: { terminateOrder.append(index) }
            )
            tokens.append(token)
        }

        // Repeat dispatch cycles to ensure zero order variance.
        for _ in 0..<5 {
            resignOrder.removeAll()
            activeOrder.removeAll()
            visibleOrder.removeAll()
            terminateOrder.removeAll()

            bridge.notifyWillResignActive()
            bridge.notifyDidBecomeActive()
            bridge.notifyWindowVisibilityChanged(isVisible: false)
            bridge.notifyWindowVisibilityChanged(isVisible: true)
            bridge.notifyWillTerminate()

            XCTAssertEqual(resignOrder, expectedOrder)
            XCTAssertEqual(activeOrder, expectedOrder)
            XCTAssertEqual(visibleOrder.map(\.0), expectedOrder + expectedOrder)
            XCTAssertEqual(visibleOrder.prefix(expectedOrder.count).map(\.1), Array(repeating: false, count: expectedOrder.count))
            XCTAssertEqual(visibleOrder.suffix(expectedOrder.count).map(\.1), Array(repeating: true, count: expectedOrder.count))
            XCTAssertEqual(terminateOrder, expectedOrder)
        }
    }

    @MainActor
    func testBridgeSnapshotSafetyDuringUnregisterAndRegisterInCallback() {
        let bridge = ObservabilityLifecycleBridge.shared
        var events: [String] = []
        var tokenA: UInt64 = 0
        var tokenB: UInt64 = 0
        var tokenC: UInt64 = 0
        var tokenLate: UInt64?

        tokenA = bridge.register(onResignActive: {
            events.append("A")
            // Self-unregister and unregister B during dispatch, plus register a new observer.
            bridge.unregister(tokenA)
            bridge.unregister(tokenB)
            tokenLate = bridge.register(onResignActive: {
                events.append("late")
            })
        })
        tokenB = bridge.register(onResignActive: {
            events.append("B")
        })
        tokenC = bridge.register(onResignActive: {
            events.append("C")
        })

        defer {
            bridge.unregister(tokenA)
            bridge.unregister(tokenB)
            bridge.unregister(tokenC)
            if let tokenLate { bridge.unregister(tokenLate) }
        }

        // First dispatch: A runs, unregisters itself and B, registers late (not in snapshot), then C runs.
        bridge.notifyWillResignActive()
        XCTAssertEqual(events, ["A", "C"])

        // Second dispatch: only C and late remain, in registration order.
        events.removeAll()
        bridge.notifyWillResignActive()
        XCTAssertEqual(events, ["C", "late"])
    }

    @MainActor
    func testLocalAudioRecorderDecouplesBecomeActiveFromAutoCancel() throws {
        let bridge = ObservabilityLifecycleBridge.shared
        let previousVisible = bridge.isWindowVisible
        bridge.notifyWindowVisibilityChanged(isVisible: true)
        defer { bridge.notifyWindowVisibilityChanged(isVisible: previousVisible) }

        let tempDir = try makeTempDirectory(prefix: "ielts-recorder-lifecycle")
        let tempURL = tempDir.appending(component: "manual-owner.m4a", directoryHint: .notDirectory)
        try Data("stub".utf8).write(to: tempURL)

        let recorder = LocalAudioRecorder(autoCancelOnLifecycleLoss: false)
        defer { recorder.cancelRecording(reason: "test_cleanup") }

        let expectedAvailableState = recorder.refreshAvailability()
        recorder.setStateForTesting(.error("simulated"))
        XCTAssertEqual(recorder.state, .error("simulated"))

        // Even with autoCancelOnLifecycleLoss == false, onBecomeActive must still refresh availability.
        bridge.notifyDidBecomeActive()
        XCTAssertEqual(recorder.state, expectedAvailableState)

        // Lifecycle loss must NOT auto-cancel when autoCancelOnLifecycleLoss == false.
        recorder.activateSimulatedRecordingForTesting(runId: "run-no-auto-cancel", tempFileURL: tempURL)
        XCTAssertTrue(recorder.isRecording)

        bridge.notifyWillResignActive()
        XCTAssertTrue(recorder.isRecording)

        bridge.notifyWindowVisibilityChanged(isVisible: false)
        XCTAssertTrue(recorder.isRecording)

        bridge.notifyWillTerminate()
        XCTAssertTrue(recorder.isRecording)
    }

    @MainActor
    func testLocalAudioRecorderDefaultAutoCancelPreservedForStandaloneCallers() throws {
        let bridge = ObservabilityLifecycleBridge.shared
        let previousVisible = bridge.isWindowVisible
        bridge.notifyWindowVisibilityChanged(isVisible: true)
        defer { bridge.notifyWindowVisibilityChanged(isVisible: previousVisible) }

        let tempDir = try makeTempDirectory(prefix: "ielts-recorder-standalone")
        let recorder = LocalAudioRecorder()
        defer { recorder.cancelRecording(reason: "test_cleanup") }

        var cancelReasons: [String] = []
        recorder.onTelemetryEvent = { event in
            if event.stage == .cancelled, let reason = event.reason {
                cancelReasons.append(reason)
            }
        }

        let url1 = tempDir.appending(component: "standalone-resign.m4a", directoryHint: .notDirectory)
        try Data("stub".utf8).write(to: url1)
        recorder.activateSimulatedRecordingForTesting(runId: "standalone-1", tempFileURL: url1)
        bridge.notifyWillResignActive()
        XCTAssertFalse(recorder.isRecording)
        XCTAssertEqual(cancelReasons, ["app_resign_active"])

        let url2 = tempDir.appending(component: "standalone-hide.m4a", directoryHint: .notDirectory)
        try Data("stub".utf8).write(to: url2)
        recorder.activateSimulatedRecordingForTesting(runId: "standalone-2", tempFileURL: url2)
        bridge.notifyWindowVisibilityChanged(isVisible: false)
        XCTAssertFalse(recorder.isRecording)
        XCTAssertEqual(cancelReasons, ["app_resign_active", "window_hidden"])

        let url3 = tempDir.appending(component: "standalone-term.m4a", directoryHint: .notDirectory)
        try Data("stub".utf8).write(to: url3)
        recorder.activateSimulatedRecordingForTesting(runId: "standalone-3", tempFileURL: url3)
        bridge.notifyWillTerminate()
        XCTAssertFalse(recorder.isRecording)
        XCTAssertEqual(cancelReasons, ["app_resign_active", "window_hidden", "app_terminate"])
    }

    @MainActor
    func testSpokenRecordingBackgroundCancellationEmitsLifecycleTelemetryAndNotice() async throws {
        let bridge = ObservabilityLifecycleBridge.shared
        let previousVisible = bridge.isWindowVisible
        bridge.notifyWindowVisibilityChanged(isVisible: true)
        defer { bridge.notifyWindowVisibilityChanged(isVisible: previousVisible) }

        let tempDir = try makeTempDirectory(prefix: "ielts-spoken-bg-cancel")
        let sessionId = "sess-spoken-bg-\(UUID().uuidString)"
        let (db, dbURL, obsRecorder) = try IELTSTestSupport.makeTestDBAndRecorder(
            in: tempDir,
            name: "spoken_bg",
            sessionId: sessionId
        )
        seedSpeakingVerificationDrill(dbPath: dbURL.path)

        // Register concurrent observers before and after model creation to exercise bridge ordering.
        var preOrderEvents: [String] = []
        var postOrderEvents: [String] = []
        let preToken = bridge.register(
            onResignActive: { preOrderEvents.append("resign") },
            onVisibilityChanged: { visible in
                if !visible { preOrderEvents.append("hidden") }
            }
        )
        defer { bridge.unregister(preToken) }

        let model = ReviewVerificationSessionModel(
            databaseManager: db,
            request: ReviewVerificationRequest(
                segment: .speaking,
                target: .speakingSession(1),
                recordTitle: "Daily Routine",
                isRetest: false
            ),
            isActive: true,
            observabilityRecorder: obsRecorder,
            onProgressChanged: {},
            onShowNotice: nil
        )
        defer { model.teardown(exitReason: "test_cleanup") }

        model.attachAndStart()

        let postToken = bridge.register(
            onResignActive: { postOrderEvents.append("resign") },
            onVisibilityChanged: { visible in
                if !visible { postOrderEvents.append("hidden") }
            }
        )
        defer { bridge.unregister(postToken) }

        let loaded = await IELTSTestSupport.waitUntil(timeout: 5.0) {
            model.phase == .active
        }
        XCTAssertTrue(loaded, "Expected ReviewVerificationSessionModel to reach .active phase")

        let audioRecorder = try XCTUnwrap(model.audioRecorder)

        // 1) App resign active -> cancels once with lifecycle_background, trigger=lifecycle, edge_state + notice.
        let resignTempURL = tempDir.appending(component: "spoken-resign.m4a", directoryHint: .notDirectory)
        try Data("stub".utf8).write(to: resignTempURL)
        audioRecorder.activateSimulatedRecordingForTesting(runId: "run-resign-1", tempFileURL: resignTempURL)

        bridge.notifyWillResignActive()
        XCTAssertFalse(audioRecorder.isRecording)
        XCTAssertEqual(model.spokenTooShortMessage, "应用切换至后台，本次录音已中断，请重新录制。")
        XCTAssertEqual(preOrderEvents, ["resign"])
        XCTAssertEqual(postOrderEvents, ["resign"])

        // Restore active state, then test window hiding.
        bridge.notifyDidBecomeActive()
        let hideTempURL = tempDir.appending(component: "spoken-hide.m4a", directoryHint: .notDirectory)
        try Data("stub".utf8).write(to: hideTempURL)
        audioRecorder.activateSimulatedRecordingForTesting(runId: "run-hide-2", tempFileURL: hideTempURL)

        bridge.notifyWindowVisibilityChanged(isVisible: false)
        XCTAssertFalse(audioRecorder.isRecording)
        XCTAssertEqual(model.spokenTooShortMessage, "应用切换至后台，本次录音已中断，请重新录制。")
        XCTAssertEqual(preOrderEvents, ["resign", "hidden"])
        XCTAssertEqual(postOrderEvents, ["resign", "hidden"])

        _ = obsRecorder.flushSynchronouslyForTermination()

        let cancelEvents = try db.fetchObservabilityAudioEvents(sessionID: sessionId, action: "record_cancel")
        XCTAssertEqual(cancelEvents.count, 2)
        for event in cancelEvents {
            XCTAssertEqual(event.trigger, "lifecycle")
            XCTAssertEqual(event.end_reason, "lifecycle_background")
        }

        let edgeEvents = try db.fetchObservabilityEvents(
            sessionID: sessionId,
            eventType: ObsUIEventType.edgeState.rawValue
        )
        let bgEdgeDetails = edgeEvents.compactMap {
            IELTSTestSupport.decodeMetaDict($0.meta_json)["detail"] as? String
        }.filter { $0 == "recording_interrupted_lifecycle_background" }
        XCTAssertEqual(bgEdgeDetails.count, 2)
    }

    @MainActor
    func testHandleAudioRecordingTelemetryMapsExplicitCancelTriggersWithoutStaleTrigger() async throws {
        let tempDir = try makeTempDirectory(prefix: "ielts-spoken-explicit-trigger")
        let sessionId = "sess-spoken-trigger-\(UUID().uuidString)"
        let (db, dbURL, obsRecorder) = try IELTSTestSupport.makeTestDBAndRecorder(
            in: tempDir,
            name: "spoken_triggers",
            sessionId: sessionId
        )
        seedSpeakingVerificationDrill(dbPath: dbURL.path)

        let model = ReviewVerificationSessionModel(
            databaseManager: db,
            request: ReviewVerificationRequest(
                segment: .speaking,
                target: .speakingSession(1),
                recordTitle: "Daily Routine",
                isRetest: false
            ),
            isActive: true,
            observabilityRecorder: obsRecorder,
            onProgressChanged: {},
            onShowNotice: nil
        )
        defer { model.teardown(exitReason: "test_cleanup") }

        model.attachAndStart()
        let loaded = await IELTSTestSupport.waitUntil(timeout: 5.0) {
            model.phase == .active
        }
        XCTAssertTrue(loaded)

        let audioRecorder = try XCTUnwrap(model.audioRecorder)

        // Direct audio_configuration_changed cancellation must map trigger to "system".
        let cfgURL = tempDir.appending(component: "cfg-change.m4a", directoryHint: .notDirectory)
        try Data("stub".utf8).write(to: cfgURL)
        audioRecorder.activateSimulatedRecordingForTesting(runId: "run-cfg-1", tempFileURL: cfgURL)
        audioRecorder.cancelRecording(reason: "audio_configuration_changed")
        XCTAssertEqual(model.spokenTooShortMessage, "音频输入设备发生变化，本次录音已中断，请重新录制。")

        // Direct app_resign_active and window_hidden cancellations must map trigger to "lifecycle" and emit background notice.
        let resignURL = tempDir.appending(component: "direct-resign.m4a", directoryHint: .notDirectory)
        try Data("stub".utf8).write(to: resignURL)
        audioRecorder.activateSimulatedRecordingForTesting(runId: "run-direct-resign", tempFileURL: resignURL)
        audioRecorder.cancelRecording(reason: "app_resign_active")
        XCTAssertEqual(model.spokenTooShortMessage, "应用切换至后台，本次录音已中断，请重新录制。")

        let hiddenURL = tempDir.appending(component: "direct-hidden.m4a", directoryHint: .notDirectory)
        try Data("stub".utf8).write(to: hiddenURL)
        audioRecorder.activateSimulatedRecordingForTesting(runId: "run-direct-hidden", tempFileURL: hiddenURL)
        audioRecorder.cancelRecording(reason: "window_hidden")
        XCTAssertEqual(model.spokenTooShortMessage, "应用切换至后台，本次录音已中断，请重新录制。")

        _ = obsRecorder.flushSynchronouslyForTermination()

        let cancelEvents = try db.fetchObservabilityAudioEvents(sessionID: sessionId, action: "record_cancel")
        let byRunId = Dictionary(uniqueKeysWithValues: cancelEvents.map { ($0.play_session_id, $0) })
        XCTAssertEqual(byRunId["run-cfg-1"]?.trigger, "system")
        XCTAssertEqual(byRunId["run-cfg-1"]?.end_reason, "audio_configuration_changed")
        XCTAssertEqual(byRunId["run-direct-resign"]?.trigger, "lifecycle")
        XCTAssertEqual(byRunId["run-direct-resign"]?.end_reason, "app_resign_active")
        XCTAssertEqual(byRunId["run-direct-hidden"]?.trigger, "lifecycle")
        XCTAssertEqual(byRunId["run-direct-hidden"]?.end_reason, "window_hidden")

        let edgeEvents = try db.fetchObservabilityEvents(
            sessionID: sessionId,
            eventType: ObsUIEventType.edgeState.rawValue
        )
        let details = edgeEvents.compactMap {
            IELTSTestSupport.decodeMetaDict($0.meta_json)["detail"] as? String
        }
        XCTAssertEqual(details.filter { $0 == "recording_interrupted_audio_configuration_changed" }.count, 1)
        XCTAssertEqual(details.filter { $0 == "recording_interrupted_lifecycle_background" }.count, 2)
    }

    @MainActor
    func testSpokenRecordingPermissionGrantWithoutAutoStartDoesNotPersistSpan() async throws {
        let tempDir = try makeTempDirectory(prefix: "ielts-spoken-perm-no-autostart")
        let sessionId = "sess-spoken-perm-\(UUID().uuidString)"
        let (db, dbURL, obsRecorder) = try IELTSTestSupport.makeTestDBAndRecorder(
            in: tempDir,
            name: "spoken_perm",
            sessionId: sessionId
        )
        seedSpeakingVerificationDrill(dbPath: dbURL.path)

        let model = ReviewVerificationSessionModel(
            databaseManager: db,
            request: ReviewVerificationRequest(
                segment: .speaking,
                target: .speakingSession(1),
                recordTitle: "Daily Routine",
                isRetest: false
            ),
            isActive: true,
            observabilityRecorder: obsRecorder,
            onProgressChanged: {},
            onShowNotice: nil
        )
        defer { model.teardown(exitReason: "test_cleanup") }

        model.attachAndStart()
        let loaded = await IELTSTestSupport.waitUntil(timeout: 5.0) {
            model.phase == .active
        }
        XCTAssertTrue(loaded)

        let audioRecorder = try XCTUnwrap(model.audioRecorder)

        // Simulate hold-to-speak permission flow with autoStartAfterPermission: false:
        // .authRequest("microphone") -> user grants access -> state becomes .ready ->
        // .authRequest("microphone_granted") without starting audio capture.
        audioRecorder.setStateForTesting(.requestingPermission)
        audioRecorder.onTelemetryEvent?(LocalAudioRecordingTelemetryEvent(
            runId: "run-perm-1",
            stage: .authRequest,
            reason: "microphone"
        ))
        // Duplicate hold-to-speak call during .requestingPermission must be ignored.
        model.beginSpokenRecording(autoStartAfterPermission: false, trigger: "space_hold")

        audioRecorder.setStateForTesting(.ready)
        audioRecorder.onTelemetryEvent?(LocalAudioRecordingTelemetryEvent(
            runId: "run-perm-1",
            stage: .authRequest,
            reason: "microphone_granted"
        ))

        // Teardown after idle period must not flush a leaked spoken_drill_recording span.
        model.teardown(exitReason: "test_cleanup")
        _ = obsRecorder.flushSynchronouslyForTermination()

        let authEvents = try db.fetchObservabilityAudioEvents(sessionID: sessionId, action: "record_auth")
            .sorted { $0.id < $1.id }
        XCTAssertEqual(authEvents.map(\.end_reason), ["microphone", "microphone_granted"])
        XCTAssertEqual(authEvents.map(\.trigger), ["button", "button"])

        let recentRecordingSpans = obsRecorder.recentSpans(limit: 50).filter { $0.name == "spoken_drill_recording" }
        XCTAssertTrue(recentRecordingSpans.isEmpty, "Expected no spoken_drill_recording spans when capture never started")

        let persistedRecordingSpans = fetchSpokenRecordingSpanSamples(at: dbURL.path, sessionId: sessionId)
        XCTAssertTrue(persistedRecordingSpans.isEmpty, "Expected no obs_perf_samples rows for spoken_drill_recording")
    }

    @MainActor
    func testBeginSpokenRecordingGuardsBusyRecorderStates() async throws {
        let tempDir = try makeTempDirectory(prefix: "ielts-spoken-busy-guard")
        let sessionId = "sess-spoken-busy-\(UUID().uuidString)"
        let (db, dbURL, obsRecorder) = try IELTSTestSupport.makeTestDBAndRecorder(
            in: tempDir,
            name: "spoken_busy",
            sessionId: sessionId
        )
        seedSpeakingVerificationDrill(dbPath: dbURL.path)

        let model = ReviewVerificationSessionModel(
            databaseManager: db,
            request: ReviewVerificationRequest(
                segment: .speaking,
                target: .speakingSession(1),
                recordTitle: "Daily Routine",
                isRetest: false
            ),
            isActive: true,
            observabilityRecorder: obsRecorder,
            onProgressChanged: {},
            onShowNotice: nil
        )
        defer { model.teardown(exitReason: "test_cleanup") }

        model.attachAndStart()
        let loaded = await IELTSTestSupport.waitUntil(timeout: 5.0) {
            model.phase == .active
        }
        XCTAssertTrue(loaded)

        let audioRecorder = try XCTUnwrap(model.audioRecorder)

        // Create a pending draft and a too-short notice so we can verify busy calls leave them intact.
        let draftURL = tempDir.appending(component: "existing-draft.m4a", directoryHint: .notDirectory)
        try Data("existing-draft".utf8).write(to: draftURL)
        let draftMetrics = LocalAudioRecordingMetrics(
            runId: "run-existing-draft",
            startMs: 10.0,
            stopMs: 5.0,
            audioDurationMs: 1800.0,
            fileBytes: 14,
            sampleRate: 48_000,
            channelCount: 1
        )
        audioRecorder.onRecordingFinished?(draftURL, 1.8, draftMetrics)
        XCTAssertTrue(FileManager.default.fileExists(atPath: draftURL.path))

        audioRecorder.onRecordingTooShort?(
            0.2,
            LocalAudioRecordingMetrics(runId: "run-short-notice", audioDurationMs: 200.0, fileBytes: 128)
        )
        let priorNotice = try XCTUnwrap(model.spokenTooShortMessage)

        // 1) Busy during .requestingPermission: must return early before mutating trigger, notice, or draft.
        audioRecorder.setStateForTesting(.requestingPermission)
        model.beginSpokenRecording(autoStartAfterPermission: true, trigger: "space_hold")
        XCTAssertEqual(model.spokenTooShortMessage, priorNotice)
        XCTAssertTrue(FileManager.default.fileExists(atPath: draftURL.path))

        audioRecorder.onTelemetryEvent?(LocalAudioRecordingTelemetryEvent(
            runId: "run-perm-busy",
            stage: .authRequest,
            reason: "microphone"
        ))

        // 2) Busy during .recording: must not cancel the live spoken_drill_recording span or overwrite trigger.
        let activeURL = tempDir.appending(component: "live-recording.m4a", directoryHint: .notDirectory)
        try Data("live-audio".utf8).write(to: activeURL)
        audioRecorder.activateSimulatedRecordingForTesting(runId: "run-live-1", tempFileURL: activeURL)
        audioRecorder.onTelemetryEvent?(LocalAudioRecordingTelemetryEvent(
            runId: "run-live-1",
            stage: .recordingStart,
            startMs: 15.0,
            sampleRate: 48_000,
            channelCount: 1
        ))

        model.beginSpokenRecording(autoStartAfterPermission: false, trigger: "space_hold")
        XCTAssertTrue(
            obsRecorder.recentSpans(limit: 50).filter { $0.name == "spoken_drill_recording" }.isEmpty,
            "Duplicate beginSpokenRecording while .recording must not cancel the live span"
        )
        XCTAssertTrue(FileManager.default.fileExists(atPath: draftURL.path))

        let liveMetrics = LocalAudioRecordingMetrics(
            runId: "run-live-1",
            startMs: 15.0,
            stopMs: 6.0,
            audioDurationMs: 2400.0,
            fileBytes: 10,
            sampleRate: 48_000,
            channelCount: 1
        )
        audioRecorder.setStateForTesting(.ready)
        audioRecorder.onTelemetryEvent?(LocalAudioRecordingTelemetryEvent(stage: .recorded, metrics: liveMetrics))
        audioRecorder.onRecordingFinished?(activeURL, 2.4, liveMetrics)

        _ = obsRecorder.flushSynchronouslyForTermination()

        let authEvents = try db.fetchObservabilityAudioEvents(sessionID: sessionId, action: "record_auth")
        XCTAssertEqual(authEvents.count, 1)
        XCTAssertEqual(authEvents.first?.trigger, "button")

        let cancelEvents = try db.fetchObservabilityAudioEvents(sessionID: sessionId, action: "record_cancel")
        XCTAssertTrue(
            cancelEvents.filter { $0.end_reason == "restart_recording" }.isEmpty,
            "Busy calls must not discard pendingSpokenDraft with restart_recording"
        )

        let recordingSpans = fetchSpokenRecordingSpanSamples(at: dbURL.path, sessionId: sessionId)
        XCTAssertEqual(recordingSpans.count, 1)
        let meta = IELTSTestSupport.decodeMetaDict(recordingSpans[0].metaJSON)
        XCTAssertEqual(meta["span_name"] as? String, "spoken_drill_recording")
        XCTAssertEqual(meta["drill_id"] as? String, "1")
        XCTAssertEqual(meta["trigger"] as? String, "button")
        XCTAssertEqual(meta["run_id"] as? String, "run-live-1")
        XCTAssertNil(meta["status"], "Completed .ok span should not carry error/cancelled status")
        XCTAssertNil(meta["reason"])
    }

    @MainActor
    func testSpokenRecordingSpanStartsOnCaptureAndPersistsOnFinishAndCancel() async throws {
        let tempDir = try makeTempDirectory(prefix: "ielts-spoken-span-lifecycle")
        let sessionId = "sess-spoken-span-\(UUID().uuidString)"
        let (db, dbURL, obsRecorder) = try IELTSTestSupport.makeTestDBAndRecorder(
            in: tempDir,
            name: "spoken_span_lifecycle",
            sessionId: sessionId
        )
        seedSpeakingVerificationDrill(dbPath: dbURL.path)

        let model = ReviewVerificationSessionModel(
            databaseManager: db,
            request: ReviewVerificationRequest(
                segment: .speaking,
                target: .speakingSession(1),
                recordTitle: "Daily Routine",
                isRetest: false
            ),
            isActive: true,
            observabilityRecorder: obsRecorder,
            onProgressChanged: {},
            onShowNotice: nil
        )
        defer { model.teardown(exitReason: "test_cleanup") }

        model.attachAndStart()
        let loaded = await IELTSTestSupport.waitUntil(timeout: 5.0) {
            model.phase == .active
        }
        XCTAssertTrue(loaded)

        let audioRecorder = try XCTUnwrap(model.audioRecorder)

        // 1) Normal .recordingStart -> finish persists one .ok spoken_drill_recording span.
        let finishURL = tempDir.appending(component: "finish-take.m4a", directoryHint: .notDirectory)
        try Data("finish-audio".utf8).write(to: finishURL)
        audioRecorder.activateSimulatedRecordingForTesting(runId: "run-finish-1", tempFileURL: finishURL)
        audioRecorder.onTelemetryEvent?(LocalAudioRecordingTelemetryEvent(
            runId: "run-finish-1",
            stage: .recordingStart,
            startMs: 11.0,
            sampleRate: 48_000,
            channelCount: 1
        ))
        let finishMetrics = LocalAudioRecordingMetrics(
            runId: "run-finish-1",
            startMs: 11.0,
            stopMs: 5.0,
            audioDurationMs: 1650.0,
            fileBytes: 12,
            sampleRate: 48_000,
            channelCount: 1
        )
        audioRecorder.setStateForTesting(.ready)
        audioRecorder.onTelemetryEvent?(LocalAudioRecordingTelemetryEvent(stage: .recorded, metrics: finishMetrics))
        audioRecorder.onRecordingFinished?(finishURL, 1.65, finishMetrics)

        // 2) .recordingStart -> stale restart -> .cancelled persists both cancelled spans.
        let cancelURL = tempDir.appending(component: "cancel-take.m4a", directoryHint: .notDirectory)
        try Data("cancel-audio".utf8).write(to: cancelURL)
        audioRecorder.activateSimulatedRecordingForTesting(runId: "run-stale-2", tempFileURL: cancelURL)
        audioRecorder.onTelemetryEvent?(LocalAudioRecordingTelemetryEvent(
            runId: "run-stale-2",
            stage: .recordingStart,
            startMs: 9.0,
            sampleRate: 48_000,
            channelCount: 1
        ))
        audioRecorder.activateSimulatedRecordingForTesting(runId: "run-cancel-3", tempFileURL: cancelURL)
        audioRecorder.onTelemetryEvent?(LocalAudioRecordingTelemetryEvent(
            runId: "run-cancel-3",
            stage: .recordingStart,
            startMs: 10.0,
            sampleRate: 48_000,
            channelCount: 1
        ))
        audioRecorder.cancelRecording(reason: "user_cancelled")

        _ = obsRecorder.flushSynchronouslyForTermination()

        let recordingSpans = fetchSpokenRecordingSpanSamples(at: dbURL.path, sessionId: sessionId)
        XCTAssertEqual(recordingSpans.count, 3)

        let metaByRunId: [String: [String: Any]] = Dictionary(uniqueKeysWithValues: recordingSpans.compactMap { row in
            let meta = IELTSTestSupport.decodeMetaDict(row.metaJSON)
            guard let runId = meta["run_id"] as? String else { return nil }
            return (runId, meta)
        })

        let finishedMeta = try XCTUnwrap(metaByRunId["run-finish-1"])
        XCTAssertEqual(finishedMeta["drill_id"] as? String, "1")
        XCTAssertEqual(finishedMeta["trigger"] as? String, "button")
        XCTAssertEqual(finishedMeta["duration_ms"] as? String, "1650")
        XCTAssertNil(finishedMeta["status"])

        let staleMeta = try XCTUnwrap(metaByRunId["run-stale-2"])
        XCTAssertEqual(staleMeta["drill_id"] as? String, "1")
        XCTAssertEqual(staleMeta["trigger"] as? String, "button")
        XCTAssertEqual(staleMeta["status"] as? String, ObsSpanStatus.cancelled.rawValue)
        XCTAssertEqual(staleMeta["reason"] as? String, "restarted")

        let cancelledMeta = try XCTUnwrap(metaByRunId["run-cancel-3"])
        XCTAssertEqual(cancelledMeta["drill_id"] as? String, "1")
        XCTAssertEqual(cancelledMeta["trigger"] as? String, "button")
        XCTAssertEqual(cancelledMeta["status"] as? String, ObsSpanStatus.cancelled.rawValue)
        XCTAssertEqual(cancelledMeta["reason"] as? String, "user_cancelled")
    }

    private func fetchSpokenRecordingSpanSamples(
        at dbPath: String,
        sessionId: String
    ) -> [(metricName: String, value: Double, metaJSON: String?)] {
        let sql = """
        SELECT metric_name, value, meta_json
        FROM obs_perf_samples
        WHERE session_id = ?
          AND metric_name = ?
        ORDER BY id ASC;
        """
        return IELTSTestSupport.querySQL(
            at: dbPath,
            sql: sql,
            parameters: [sessionId, ObsPerfMetricName.spanDurationMs]
        ) { row in
            (metricName: row.string(0), value: row.double(1), metaJSON: row.optionalString(2))
        }.filter { row in
            (IELTSTestSupport.decodeMetaDict(row.metaJSON)["span_name"] as? String) == "spoken_drill_recording"
        }
    }

    private func seedSpeakingVerificationDrill(dbPath: String) {
        IELTSTestSupport.executeRawSQL(at: dbPath, sql: """
            INSERT INTO speaking_sessions (
                id, practiced_date, topic_title, part_scope, status,
                review_json, capture_fingerprint, source_url,
                canonical_test_key, canonical_unit_key, source_entity_id, attempt_status
            ) VALUES (
                1, '2026-12-20', 'Daily Routine', 'part1', 'graded',
                '{}', 'fp:s-lifecycle-1', 'https://example.test/s1',
                'cambridge:18:test:1', 'part1', 's1', 'active'
            );
            INSERT INTO speaking_turns (id, session_id, part, turn_order, examiner_question) VALUES
            (1, 1, 1, 1, 'Describe your daily routine.');
            INSERT INTO review_drills (
                id, skill, speaking_session_id, speaking_turn_id, sort_order,
                payload_json, explanation, review_status
            ) VALUES (
                1, 'speaking', 1, 1, 0,
                '{"schema_version":1,"semantic_points_zh":["Describe morning routine clearly"]}',
                'Focus on fluent linking.', 'pending'
            );
            """)
    }
}
