import Combine
import IELTSData
import SwiftUI

enum SpeakingAudioTrackKind: String, Hashable, Sendable {
    case question
    case userAnswer
    case modelAnswer

    var barSurface: String {
        switch self {
        case .question: return "speaking_question_inline"
        case .userAnswer: return "speaking_user_bar"
        case .modelAnswer: return "speaking_model_bar"
        }
    }

    var telemetryTrackKind: String {
        switch self {
        case .question: return "question"
        case .userAnswer: return "user_answer"
        case .modelAnswer: return "model_answer"
        }
    }
}

struct SpeakingAudioTrackID: Hashable, Sendable {
    let turnId: Int64
    let kind: SpeakingAudioTrackKind
}

@MainActor
final class SpeakingAudioPlaybackController: ObservableObject {
    static let supportedRates: [Float] = [0.75, 1.0, 1.25]

    let base = ListeningAudioController(
        supportedRates: supportedRates,
        rateDefaultsKey: "ielts.review.speakingPlaybackRate",
        missingFileError: "本地音频文件不存在"
    )
    private var forwardCancellable: AnyCancellable?
    private weak var observabilityRecorder: ObservabilityRecorder?
    private var activeSessionId: Int64?
    private var turnPartResolver: ((Int64) -> Int)?
    private var audioPathResolver: ((SpeakingAudioTrackID) -> String?)?
    private var audioTakeIdResolver: ((SpeakingAudioTrackID) -> Int64?)?
    @Published private(set) var activeTrackId: SpeakingAudioTrackID?

    init() {
        forwardCancellable = base.objectWillChange.sink { [weak self] _ in self?.objectWillChange.send() }
    }

    func configureObservability(
        sessionId: Int64?,
        recorder: ObservabilityRecorder?,
        turnPartResolver: @escaping (Int64) -> Int,
        audioPathResolver: ((SpeakingAudioTrackID) -> String?)? = nil,
        audioTakeIdResolver: ((SpeakingAudioTrackID) -> Int64?)? = nil
    ) {
        self.activeSessionId = sessionId
        self.observabilityRecorder = recorder
        self.turnPartResolver = turnPartResolver
        self.audioPathResolver = audioPathResolver
        self.audioTakeIdResolver = audioTakeIdResolver
        base.attachObservabilityRecorder(recorder)
        base.onAudioPlaySpanCompleted = { [weak recorder] span in
            recorder?.recordAudioSpan(span)
        }
        base.onAudioError = { [weak self, weak recorder] code, message in
            let track = self?.activeTrackId
            let sanitized = ObsSanitizer.sanitizeText(message, maxLength: 256)
            recorder?.recordError(
                category: .audio, source: "speaking_audio", operation: "audio_playback",
                code: code, message: sanitized,
                extra: [
                    "source_module": "speaking_audio",
                    "speaking_session_id": "\(self?.activeSessionId ?? 0)",
                    "turn_id": "\(track?.turnId ?? 0)", "track_kind": track?.kind.telemetryTrackKind ?? "unknown",
                ]
            )
            recorder?.recordEdgeState(
                kind: .mediaMissing, screen: "review.speaking", detail: code,
                extra: [
                    "speaking_session_id": "\(self?.activeSessionId ?? 0)",
                    "turn_id": "\(track?.turnId ?? 0)", "track_kind": track?.kind.telemetryTrackKind ?? "unknown",
                ]
            )
        }
        base.onAudioLoaded = { [weak self, weak recorder] loadMs, url in
            guard loadMs > 50.0 else { return }
            let track = self?.activeTrackId
            recorder?.recordPerfSample(
                kind: .fluidity, metricName: ObsPerfMetricName.audioLoadMs,
                value: (loadMs * 1000.0).rounded() / 1000.0, unit: "ms",
                meta: [
                    "skill": "speaking", "speaking_session_id": "\(self?.activeSessionId ?? 0)",
                    "turn_id": "\(track?.turnId ?? 0)", "track_kind": track?.kind.telemetryTrackKind ?? "unknown",
                    "file": url.lastPathComponent,
                ]
            )
        }
    }

    func clearObservabilityCallbacks() {
        base.onAudioPlaySpanCompleted = nil
        base.onAudioError = nil
        base.onAudioLoaded = nil
        base.attachObservabilityRecorder(nil)
        observabilityRecorder = nil
        activeSessionId = nil
        turnPartResolver = nil
        audioPathResolver = nil
        audioTakeIdResolver = nil
    }

    private func makeTrackContext(
        trackId: SpeakingAudioTrackID,
        localURL: URL,
        knownDuration: Double? = nil
    ) -> AudioTrackContext {
        let resolvedPart = turnPartResolver?(trackId.turnId) ?? 1
        let explicitPath = audioPathResolver?(trackId) ?? ""
        let path = AudioTrackContext.normalizedAudioPath(from: localURL, explicitRelativePath: explicitPath)
        let takeId = audioTakeIdResolver?(trackId)
        let sid = activeSessionId ?? 0
        let resolvedDuration = effectiveDuration(for: trackId, localURL: localURL, knownDuration: knownDuration)
        return AudioTrackContext(
            skill: "speaking",
            entityType: "speaking_session",
            entityId: sid,
            legacyLogId: sid,
            partIndex: resolvedPart,
            speakingTurnId: trackId.turnId,
            reviewDrillId: nil,
            barSurface: trackId.kind.barSurface,
            trackKind: trackId.kind.telemetryTrackKind,
            audioTakeId: takeId,
            audioLocalPath: path,
            trackDurationSec: resolvedDuration
        )
    }

    func isActiveTrack(_ trackId: SpeakingAudioTrackID, localURL: URL) -> Bool {
        activeTrackId == trackId && base.loadedURL == localURL
    }

    func effectiveDuration(for trackId: SpeakingAudioTrackID, localURL: URL, knownDuration: Double?) -> Double? {
        (isActiveTrack(trackId, localURL: localURL) ? base.duration.positiveFiniteDuration : nil) ?? knownDuration?.positiveFiniteDuration
    }

    private func isCurrentTrack(_ trackId: SpeakingAudioTrackID, localURL: URL) -> Bool {
        isActiveTrack(trackId, localURL: localURL) && base.loadErrorMessage == nil && (base.isReady || base.isLoading)
    }

    func togglePlayPause(
        trackId: SpeakingAudioTrackID,
        localURL: URL,
        knownDuration: Double? = nil,
        trigger: String = ObsAudioTrigger.playButton.rawValue
    ) {
        if isCurrentTrack(trackId, localURL: localURL) {
            base.togglePlayPause(trigger: trigger)
        } else {
            loadAndPlay(
                trackId: trackId, localURL: localURL, knownDuration: knownDuration,
                seekTo: nil, trigger: trigger, emitSeekEvent: false
            )
        }
    }

    func retryTrack(trackId: SpeakingAudioTrackID, localURL: URL, knownDuration: Double? = nil) {
        let prevError = base.loadErrorMessage ?? "audio_retry"
        observabilityRecorder?.recordRecovery(
            category: .audio, source: "speaking_audio", action: .retry,
            operation: "retry_audio_track", code: "audio_retry",
            message: prevError,
            extra: [
                "speaking_session_id": "\(activeSessionId ?? 0)",
                "turn_id": "\(trackId.turnId)", "track_kind": trackId.kind.telemetryTrackKind,
            ]
        )
        let ctx = makeTrackContext(trackId: trackId, localURL: localURL, knownDuration: knownDuration)
        let pos = isActiveTrack(trackId, localURL: localURL) ? base.currentTime : 0
        base.telemetryTracker.recordRetry(at: pos, previousError: prevError, trigger: "retry_button", contextOverride: ctx)
        loadAndPlay(
            trackId: trackId, localURL: localURL, knownDuration: knownDuration,
            seekTo: nil, trigger: "retry", emitSeekEvent: false
        )
    }

    func playTrack(
        _ trackId: SpeakingAudioTrackID,
        localURL: URL,
        seekTo seconds: Double,
        knownDuration: Double? = nil,
        trigger: String = "autoplay"
    ) {
        seekOrLoad(
            trackId: trackId, localURL: localURL, knownDuration: knownDuration,
            seconds: seconds, autoPlay: true, trigger: trigger
        )
    }

    func skip(
        by delta: Double,
        for trackId: SpeakingAudioTrackID,
        localURL: URL,
        knownDuration: Double? = nil,
        trigger: String = "skip"
    ) {
        guard delta.isFinite else { return }
        if isCurrentTrack(trackId, localURL: localURL) {
            base.skip(by: delta, trigger: trigger)
        } else {
            let ctx = makeTrackContext(trackId: trackId, localURL: localURL, knownDuration: knownDuration)
            let dur = ctx.trackDurationSec ?? 0
            let target = delta > 0 ? (dur > 0 ? min(delta, dur) : delta) : 0
            base.telemetryTracker.recordSkip(
                fromSec: 0, toSec: target, requestedDelta: delta,
                wasPlaying: false, trigger: trigger, contextOverride: ctx
            )
            if delta > 0 {
                let actionRaw = ObsAudioEventAction.skipForward.rawValue
                loadAndPlay(
                    trackId: trackId, localURL: localURL, knownDuration: knownDuration,
                    seekTo: target, trigger: actionRaw, emitSeekEvent: false
                )
            }
        }
    }

    func beginScrub(at seconds: Double, for trackId: SpeakingAudioTrackID, localURL: URL, knownDuration: Double? = nil) {
        if isCurrentTrack(trackId, localURL: localURL) {
            base.beginScrub(at: seconds)
        } else {
            let ctx = makeTrackContext(trackId: trackId, localURL: localURL, knownDuration: knownDuration)
            base.telemetryTracker.recordScrubStart(at: seconds, wasPlaying: false, trigger: "scrubber", contextOverride: ctx)
        }
    }

    func commitScrub(to seconds: Double, for trackId: SpeakingAudioTrackID, localURL: URL, knownDuration: Double? = nil) {
        guard seconds.isFinite else { return }
        if isCurrentTrack(trackId, localURL: localURL) {
            base.commitScrub(to: seconds, trigger: "scrubber")
        } else {
            let ctx = makeTrackContext(trackId: trackId, localURL: localURL, knownDuration: knownDuration)
            let clampedTarget = max(0, seconds)
            base.telemetryTracker.recordScrubCommit(
                fromSec: 0, toSec: clampedTarget, wasPlaying: false, trigger: "scrubber", contextOverride: ctx
            )
            loadAndPlay(
                trackId: trackId, localURL: localURL, knownDuration: knownDuration,
                seekTo: clampedTarget, trigger: "scrub", emitSeekEvent: false
            )
        }
    }

    func cancelScrub(at seconds: Double, for trackId: SpeakingAudioTrackID, localURL: URL, knownDuration: Double? = nil) {
        if isCurrentTrack(trackId, localURL: localURL) {
            base.cancelPendingScrub(recordEvent: true)
        } else {
            let ctx = makeTrackContext(trackId: trackId, localURL: localURL, knownDuration: knownDuration)
            base.telemetryTracker.recordScrubCancel(at: seconds, wasPlaying: false, trigger: "scrubber", contextOverride: ctx)
        }
    }

    func setPlaybackRate(
        _ rate: Float,
        for trackId: SpeakingAudioTrackID,
        localURL: URL,
        knownDuration: Double? = nil,
        trigger: String = "speed_menu"
    ) {
        if isCurrentTrack(trackId, localURL: localURL) {
            base.setPlaybackRate(rate, trigger: trigger)
        } else {
            let prevRate = base.playbackRate
            let normalized = LocalAudioPlaybackEngine.closestRate(rate, in: Self.supportedRates)
            base.setPlaybackRate(normalized, trigger: trigger, suppressTelemetry: true)
            if abs(normalized - prevRate) > 0.001 {
                let ctx = makeTrackContext(trackId: trackId, localURL: localURL, knownDuration: knownDuration)
                base.telemetryTracker.recordRateChange(
                    fromRate: prevRate, toRate: normalized, at: 0,
                    wasPlaying: false, trigger: trigger, contextOverride: ctx
                )
            }
        }
    }

    func cleanup(endReason: String = "view_disappear") {
        base.cleanup(endReason: endReason)
        activeTrackId = nil
    }

    private func seekOrLoad(
        trackId: SpeakingAudioTrackID,
        localURL: URL,
        knownDuration: Double?,
        seconds: Double,
        autoPlay: Bool?,
        trigger: String
    ) {
        guard seconds.isFinite else { return }
        if isCurrentTrack(trackId, localURL: localURL) {
            base.seek(to: seconds, autoPlay: autoPlay, trigger: trigger)
        } else {
            loadAndPlay(
                trackId: trackId, localURL: localURL, knownDuration: knownDuration,
                seekTo: max(0, seconds), trigger: trigger, emitSeekEvent: true
            )
        }
    }

    private func loadAndPlay(
        trackId: SpeakingAudioTrackID,
        localURL: URL,
        knownDuration: Double?,
        seekTo initialSeekSeconds: Double?,
        trigger: String,
        emitSeekEvent: Bool
    ) {
        let previousTrack = activeTrackId
        let nextContext = makeTrackContext(trackId: trackId, localURL: localURL, knownDuration: knownDuration)
        let isTrackSwitch = previousTrack != nil && previousTrack != trackId
        if isTrackSwitch {
            base.setTrackContext(nextContext, endReason: "track_switch", emitTrackSwitch: true, trigger: trigger)
        }
        base.cleanup(endReason: isTrackSwitch ? "track_switch" : "load", emitStopIfPlaying: false)
        activeTrackId = trackId
        base.setTrackContext(nextContext, endReason: "load", emitTrackSwitch: false, trigger: trigger)
        base.load(localURL: localURL, part: nextContext.partIndex)
        if let seek = initialSeekSeconds, seek > 0 {
            base.seek(to: seek, autoPlay: true, trigger: trigger, emitSeekEvent: emitSeekEvent)
        } else {
            base.play(trigger: trigger)
        }
    }
}

struct SpeakingAudioPlayerBar: View {
    @ObservedObject var controller: SpeakingAudioPlaybackController
    let trackId: SpeakingAudioTrackID
    let localURL: URL
    let label: String
    var knownDuration: Double? = nil
    @State private var scrubbingTrackId: SpeakingAudioTrackID?

    var body: some View {
        let base = controller.base
        let isActiveTrack = controller.isActiveTrack(trackId, localURL: localURL)
        let activeError = isActiveTrack ? base.loadErrorMessage : nil
        let hasLoadError = !(activeError?.dsTrimmed.isEmpty ?? true)
        let effectiveDuration = controller.effectiveDuration(for: trackId, localURL: localURL, knownDuration: knownDuration) ?? 0
        let interactive = effectiveDuration > 0 && (!isActiveTrack || base.isReady)
        AudioPlayerBar(
            timeState: base.timeState, wholeSecondState: base.wholeSecondState,
            isActiveTrack: isActiveTrack, isPlaying: isActiveTrack && base.isPlaying,
            isLoading: isActiveTrack && base.isLoading, isPlayEnabled: !hasLoadError,
            isScrubEnabled: interactive, isSkipEnabled: interactive, isSpeedMenuEnabled: !hasLoadError, isTimeHighlighted: true,
            duration: effectiveDuration, playbackRate: base.playbackRate,
            supportedRates: SpeakingAudioPlaybackController.supportedRates,
            errorMessage: activeError,
            secondaryControls: .persistent, accessibilityLabel: label,
            playLabel: "播放\(label)", pauseLabel: "暂停\(label)", playTooltip: "播放\(label)", pauseTooltip: "暂停\(label)",
            skipBackwardTooltip: "快退 5 秒", skipForwardTooltip: "快进 5 秒",
            speedMenuDebugId: "speaking-speed-\(trackId.turnId)-\(trackId.kind.rawValue)",
            onTogglePlayPause: {
                controller.togglePlayPause(trackId: trackId, localURL: localURL, knownDuration: knownDuration)
            },
            onSkip: {
                controller.skip(by: $0, for: trackId, localURL: localURL, knownDuration: knownDuration)
            },
            onSelectPlaybackRate: {
                controller.setPlaybackRate($0, for: trackId, localURL: localURL, knownDuration: knownDuration)
            },
            onScrubStart: { startSec in
                scrubbingTrackId = trackId
                controller.beginScrub(at: startSec, for: trackId, localURL: localURL, knownDuration: knownDuration)
            },
            onScrubPreview: {
                scrubbingTrackId = trackId
                if controller.activeTrackId == trackId { base.scrubPreview(to: $0) }
            },
            onCommitScrub: { seconds in
                let shouldCommit = scrubbingTrackId == nil || scrubbingTrackId == trackId
                scrubbingTrackId = nil
                if shouldCommit {
                    controller.commitScrub(to: seconds, for: trackId, localURL: localURL, knownDuration: knownDuration)
                }
            },
            onCancelScrub: {
                let wasThisTrack = scrubbingTrackId == trackId || isActiveTrack
                scrubbingTrackId = nil
                if wasThisTrack {
                    controller.cancelScrub(
                        at: isActiveTrack ? base.currentTime : 0,
                        for: trackId, localURL: localURL, knownDuration: knownDuration
                    )
                }
            },
            onScrubCancel: { previewSec in
                scrubbingTrackId = nil
                controller.cancelScrub(at: previewSec, for: trackId, localURL: localURL, knownDuration: knownDuration)
            },
            onRetry: { controller.retryTrack(trackId: trackId, localURL: localURL, knownDuration: knownDuration) }
        ) { EmptyView() }
        .onChange(of: trackId) { oldTrackId, _ in
            scrubbingTrackId = nil
            if controller.activeTrackId == oldTrackId { base.cancelPendingScrub(recordEvent: true) }
        }
    }
}
