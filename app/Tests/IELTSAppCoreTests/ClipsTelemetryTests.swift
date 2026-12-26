import Foundation
import IELTSData
import IELTSViews
import XCTest

final class ClipsTelemetryTests: XCTestCase {
    private var tempDir: URL!

    override func setUpWithError() throws {
        try super.setUpWithError()
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("ielts-clips-telemetry-tests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        tempDir = dir
    }

    override func tearDownWithError() throws {
        if let tempDir {
            try? FileManager.default.removeItem(at: tempDir)
        }
        tempDir = nil
        try super.tearDownWithError()
    }

    private func makeTestDBAndRecorder(
        name: String,
        sessionId: String
    ) throws -> (db: DatabaseManager, recorder: ObservabilityRecorder) {
        let dbURL = tempDir.appendingPathComponent("\(name).db")
        let db = try DatabaseManager(path: dbURL.path)
        let recorder = ObservabilityRecorder(
            database: db,
            sessionId: sessionId,
            flushBatchSize: 200,
            flushIntervalSeconds: 60.0
        )
        return (db, recorder)
    }

    private func decodeMeta(_ metaJSON: String?) throws -> [String: String] {
        let raw = try XCTUnwrap(metaJSON)
        let data = Data(raw.utf8)
        let obj = try JSONSerialization.jsonObject(with: data)
        return try XCTUnwrap(obj as? [String: String])
    }

    func testRecordTTSAudioEmitsExpectedPayloadsAndSkipsNonSpeakableText() async throws {
        let sessionId = "sess-clips-tts-telemetry"
        let (db, recorder) = try makeTestDBAndRecorder(name: "clips_tts", sessionId: sessionId)

        // Non-speakable inputs must be ignored without recording events.
        ClipsTelemetry.recordTTSAudio(
            recorder: recorder,
            clipId: 10,
            text: "   \n\t  ",
            sentence: false,
            action: .play,
            wasPlaying: false,
            trigger: "hotkey",
            accent: "uk",
            surface: "clips.browse"
        )
        ClipsTelemetry.recordTTSAudio(
            recorder: recorder,
            clipId: 10,
            text: " ... — !? ",
            sentence: true,
            action: .play,
            wasPlaying: false,
            trigger: "button",
            accent: "uk",
            surface: "clips.sprint",
            extraMeta: ["mode": "audio_dictation"]
        )

        // Sentence event from Sprint (action remains .play even when wasPlaying is true, extraMeta merged).
        ClipsTelemetry.recordTTSAudio(
            recorder: recorder,
            clipId: 42,
            text: "  Climate policy requires sustained investment.  ",
            sentence: true,
            action: .play,
            wasPlaying: true,
            trigger: "hotkey",
            accent: "uk",
            surface: "clips.sprint",
            extraMeta: ["mode": "sentence_recall"]
        )

        // Headword toggle-stop event from Browse/Detail.
        ClipsTelemetry.recordTTSAudio(
            recorder: recorder,
            clipId: 43,
            text: "  ubiquitous  ",
            sentence: false,
            action: .stop,
            wasPlaying: true,
            trigger: "button",
            accent: "us",
            surface: "clips.detail"
        )

        _ = await recorder.flushNow()

        let rows = try db.fetchObservabilityAudioEvents(sessionID: sessionId).sorted { $0.id < $1.id }
        XCTAssertEqual(rows.count, 2)

        let sentenceRow = rows[0]
        XCTAssertEqual(sentenceRow.action, "play")
        XCTAssertEqual(sentenceRow.source, "native")
        XCTAssertEqual(sentenceRow.skill, "clips_tts")
        XCTAssertEqual(sentenceRow.bar_surface, "clips_sentence_tts")
        XCTAssertEqual(sentenceRow.entity_type, "study_clip")
        XCTAssertEqual(sentenceRow.entity_id, 42)
        XCTAssertEqual(sentenceRow.track_kind, "sentence")
        XCTAssertEqual(sentenceRow.was_playing, true)
        XCTAssertEqual(sentenceRow.trigger, "hotkey")
        let sentenceMeta = try decodeMeta(sentenceRow.meta_json)
        XCTAssertEqual(sentenceMeta["text"], "Climate policy requires sustained investment.")
        XCTAssertEqual(sentenceMeta["accent"], "uk")
        XCTAssertEqual(sentenceMeta["surface"], "clips.sprint")
        XCTAssertEqual(sentenceMeta["mode"], "sentence_recall")

        let headwordRow = rows[1]
        XCTAssertEqual(headwordRow.action, "stop")
        XCTAssertEqual(headwordRow.source, "native")
        XCTAssertEqual(headwordRow.skill, "clips_tts")
        XCTAssertEqual(headwordRow.bar_surface, "clips_headword_tts")
        XCTAssertEqual(headwordRow.entity_type, "study_clip")
        XCTAssertEqual(headwordRow.entity_id, 43)
        XCTAssertEqual(headwordRow.track_kind, "headword")
        XCTAssertEqual(headwordRow.was_playing, true)
        XCTAssertEqual(headwordRow.trigger, "button")
        let headwordMeta = try decodeMeta(headwordRow.meta_json)
        XCTAssertEqual(headwordMeta["text"], "ubiquitous")
        XCTAssertEqual(headwordMeta["accent"], "us")
        XCTAssertEqual(headwordMeta["surface"], "clips.detail")
        XCTAssertNil(headwordMeta["mode"])
    }

    func testRecordNoteSaveCommittedPreservesPayloadAndOrder() async throws {
        let sessionId = "sess-clips-note-committed"
        let (db, recorder) = try makeTestDBAndRecorder(name: "clips_note_committed", sessionId: sessionId)

        var hookInvoked = false
        ClipsTelemetry.recordNoteSaveCommitted(
            recorder: recorder,
            action: "note_save",
            surface: "clips.detail",
            clipId: 77,
            contentText: "Revised IELTS note",
            previousText: "Initial note",
            trigger: "save_button",
            elapsedMs: 12.4,
            optimisticExtra: ["detached": "0", "trigger": "save_button"],
            inputMeta: ["detached": "0", "selected_text": "mitigate"],
            onBeforeInputEvent: {
                hookInvoked = true
                recorder.recordUIEvent(
                    type: .clipAction,
                    entityType: "clip",
                    entityId: "77",
                    meta: [
                        "action": "save_note",
                        "has_note": "1",
                        "trigger": "save_button",
                        "selected_text": "mitigate",
                    ]
                )
                recorder.recordInputEvent(
                    surface: "clips.detail",
                    fieldName: "order_probe",
                    action: "probe",
                    contentText: "probe",
                    entityType: "study_clip",
                    entityId: "77",
                    trigger: "save_button",
                    outcome: "probe"
                )
            }
        )

        XCTAssertTrue(hookInvoked)
        _ = await recorder.flushNow()

        let uiRows = try db.fetchObservabilityEvents(sessionID: sessionId).sorted { $0.id < $1.id }
        XCTAssertEqual(uiRows.map(\.event_type), ["optimistic_update", "clip_action"])
        XCTAssertEqual(uiRows[0].entity_type, "clip")
        XCTAssertEqual(uiRows[0].entity_id, "77")
        XCTAssertEqual(uiRows[0].duration_ms, 12)
        let optMeta = try decodeMeta(uiRows[0].meta_json)
        XCTAssertEqual(optMeta["action"], "note_save")
        XCTAssertEqual(optMeta["outcome"], "committed")
        XCTAssertEqual(optMeta["detached"], "0")
        XCTAssertEqual(optMeta["trigger"], "save_button")

        let inputRows = try db.fetchObservabilityInputEvents(sessionID: sessionId).sorted { $0.id < $1.id }
        XCTAssertEqual(inputRows.map(\.field_name), ["order_probe", "clip_note"])
        let noteInput = inputRows[1]
        XCTAssertEqual(noteInput.surface, "clips.detail")
        XCTAssertEqual(noteInput.field_name, "clip_note")
        XCTAssertEqual(noteInput.action, "save")
        XCTAssertEqual(noteInput.content_text, "Revised IELTS note")
        XCTAssertEqual(noteInput.previous_text, "Initial note")
        XCTAssertEqual(noteInput.entity_type, "study_clip")
        XCTAssertEqual(noteInput.entity_id, "77")
        XCTAssertEqual(noteInput.trigger, "save_button")
        XCTAssertEqual(noteInput.outcome, "committed")
        let inputMeta = try decodeMeta(noteInput.meta_json)
        XCTAssertEqual(inputMeta["detached"], "0")
        XCTAssertEqual(inputMeta["selected_text"], "mitigate")
    }

    func testRecordNoteSaveFailedEmitsThreeStepRollbackSequence() async throws {
        let sessionId = "sess-clips-note-failed"
        let (db, recorder) = try makeTestDBAndRecorder(name: "clips_note_failed", sessionId: sessionId)

        ClipsTelemetry.recordNoteSaveFailed(
            recorder: recorder,
            action: "sprint_quick_note",
            surface: "clips.sprint",
            errorSource: "clips_sprint_note",
            clipId: 91,
            contentText: "Failed draft note",
            previousText: "Old note",
            trigger: "hotkey",
            elapsedMs: 25.8,
            errorMessage: "database is locked",
            inputMeta: ["selected_text": "alleviate"]
        )

        _ = await recorder.flushNow()

        let uiRows = try db.fetchObservabilityEvents(sessionID: sessionId).sorted { $0.id < $1.id }
        XCTAssertEqual(uiRows.map(\.event_type), ["optimistic_update", "error_recovery"])

        let rollbackRow = uiRows[0]
        XCTAssertEqual(rollbackRow.entity_type, "clip")
        XCTAssertEqual(rollbackRow.entity_id, "91")
        XCTAssertEqual(rollbackRow.duration_ms, 26)
        let rollbackMeta = try decodeMeta(rollbackRow.meta_json)
        XCTAssertEqual(rollbackMeta["action"], "sprint_quick_note")
        XCTAssertEqual(rollbackMeta["outcome"], "rolled_back")
        XCTAssertEqual(rollbackMeta["error_category"], "database")
        XCTAssertEqual(rollbackMeta["error"], "database is locked")

        let recoveryRow = uiRows[1]
        XCTAssertEqual(recoveryRow.entity_type, "clips_sprint_note")
        XCTAssertEqual(recoveryRow.entity_id, "sprint_quick_note")
        let recoveryMeta = try decodeMeta(recoveryRow.meta_json)
        XCTAssertEqual(recoveryMeta["category"], "optimistic_rollback")
        XCTAssertEqual(recoveryMeta["source"], "clips_sprint_note")
        XCTAssertEqual(recoveryMeta["code"], "sprint_quick_note")
        XCTAssertEqual(recoveryMeta["message"], "database is locked")
        XCTAssertEqual(recoveryMeta["recovery"], "rollback")

        let inputRows = try db.fetchObservabilityInputEvents(sessionID: sessionId).sorted { $0.id < $1.id }
        XCTAssertEqual(inputRows.count, 1)
        let failedInput = inputRows[0]
        XCTAssertEqual(failedInput.surface, "clips.sprint")
        XCTAssertEqual(failedInput.field_name, "clip_note")
        XCTAssertEqual(failedInput.action, "save")
        XCTAssertEqual(failedInput.content_text, "Failed draft note")
        XCTAssertEqual(failedInput.previous_text, "Old note")
        XCTAssertEqual(failedInput.entity_type, "study_clip")
        XCTAssertEqual(failedInput.entity_id, "91")
        XCTAssertEqual(failedInput.trigger, "hotkey")
        XCTAssertEqual(failedInput.outcome, "failed")
        let failedMeta = try decodeMeta(failedInput.meta_json)
        XCTAssertEqual(failedMeta["selected_text"], "alleviate")
    }
}
