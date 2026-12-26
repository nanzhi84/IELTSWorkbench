import Foundation
import IELTSData

public enum ClipsTelemetry {
    public nonisolated static func recordTTSAudio(
        recorder: ObservabilityRecorder?,
        clipId: Int64,
        text: String,
        sentence: Bool,
        action: ObsAudioEventAction,
        wasPlaying: Bool,
        trigger: String,
        accent: String,
        surface: String,
        extraMeta: [String: String] = [:]
    ) {
        let trimmed = text.dsTrimmed
        guard !trimmed.isEmpty, ClipsHelpers.hasSpeakableContent(trimmed) else { return }
        var meta: [String: String] = [
            "text": trimmed,
            "accent": accent,
            "surface": surface,
        ]
        for (key, value) in extraMeta {
            meta[key] = value
        }
        recorder?.recordAudioEvent(
            action: action,
            source: "native",
            skill: "clips_tts",
            barSurface: sentence ? "clips_sentence_tts" : "clips_headword_tts",
            entityType: "study_clip",
            entityId: clipId,
            trackKind: sentence ? "sentence" : "headword",
            wasPlaying: wasPlaying,
            trigger: trigger,
            meta: meta
        )
    }

    public nonisolated static func recordNoteSaveCommitted(
        recorder: ObservabilityRecorder?,
        action: String,
        surface: String,
        clipId: Int64,
        contentText: String,
        previousText: String,
        trigger: String,
        elapsedMs: Double,
        optimisticExtra: [String: String]? = nil,
        inputMeta: [String: String]? = nil,
        onBeforeInputEvent: () -> Void = {}
    ) {
        recorder?.recordOptimisticUpdate(
            action: action,
            entityType: "clip",
            entityId: "\(clipId)",
            outcome: .committed,
            durationMs: elapsedMs,
            extra: optimisticExtra
        )
        onBeforeInputEvent()
        recorder?.recordInputEvent(
            surface: surface,
            fieldName: "clip_note",
            action: "save",
            contentText: contentText,
            previousText: previousText,
            entityType: "study_clip",
            entityId: "\(clipId)",
            trigger: trigger,
            outcome: "committed",
            meta: inputMeta
        )
    }

    public nonisolated static func recordNoteSaveFailed(
        recorder: ObservabilityRecorder?,
        action: String,
        surface: String,
        errorSource: String,
        clipId: Int64,
        contentText: String,
        previousText: String,
        trigger: String,
        elapsedMs: Double,
        errorMessage: String,
        inputMeta: [String: String]? = nil
    ) {
        recorder?.recordOptimisticUpdate(
            action: action,
            entityType: "clip",
            entityId: "\(clipId)",
            outcome: .rolledBack,
            durationMs: elapsedMs,
            errorCategory: .database,
            errorMessage: errorMessage
        )
        recorder?.recordErrorAndRecovery(
            category: .optimisticRollback,
            source: errorSource,
            code: action,
            message: errorMessage,
            recovery: .rollback
        )
        recorder?.recordInputEvent(
            surface: surface,
            fieldName: "clip_note",
            action: "save",
            contentText: contentText,
            previousText: previousText,
            entityType: "study_clip",
            entityId: "\(clipId)",
            trigger: trigger,
            outcome: "failed",
            meta: inputMeta
        )
    }
}
