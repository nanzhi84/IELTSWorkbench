import Combine
import IELTSData
import SwiftUI

enum SpeakingAudioTrackKind: String, Hashable, Sendable {
    case question
    case userAnswer
    case modelAnswer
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
    @Published private(set) var activeTrackId: SpeakingAudioTrackID?

    init() {
        forwardCancellable = base.objectWillChange.sink { [weak self] _ in self?.objectWillChange.send() }
    }

    func configureObservability(
        sessionId: Int64?,
        recorder: ObservabilityRecorder?,
        turnPartResolver: @escaping (Int64) -> Int
    ) {
        self.activeSessionId = sessionId
        self.observabilityRecorder = recorder
        self.turnPartResolver = turnPartResolver
        base.onAudioPlaySpanCompleted = { [weak recorder] span in
            recorder?.recordAudioSpan(span)
        }
        base.onAudioError = { [weak self, weak recorder] code, message in
            let track = self?.activeTrackId
            let sanitized = ObsSanitizer.sanitizeText(message, maxLength: 256)
            recorder?.recordUIEvent(
                type: .uiError, entityType: "speaking_audio", entityId: code,
                meta: [
                    "source_module": "speaking_audio", "source": "speaking_audio",
                    "code": code, "session_id": "\(self?.activeSessionId ?? 0)",
                    "turn_id": "\(track?.turnId ?? 0)", "track_kind": track?.kind.rawValue ?? "unknown",
                    "message": sanitized,
                ]
            )
            recorder?.recordEdgeState(
                kind: .mediaMissing, screen: "review.speaking", detail: code,
                extra: [
                    "session_id": "\(self?.activeSessionId ?? 0)",
                    "turn_id": "\(track?.turnId ?? 0)", "track_kind": track?.kind.rawValue ?? "unknown",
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
                    "skill": "speaking", "session_id": "\(self?.activeSessionId ?? 0)",
                    "turn_id": "\(track?.turnId ?? 0)", "track_kind": track?.kind.rawValue ?? "unknown",
                    "file": url.lastPathComponent,
                ]
            )
        }
    }

    func clearObservabilityCallbacks() {
        base.onAudioPlaySpanCompleted = nil
        base.onAudioError = nil
        base.onAudioLoaded = nil
        observabilityRecorder = nil
        activeSessionId = nil
        turnPartResolver = nil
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

    func togglePlayPause(trackId: SpeakingAudioTrackID, localURL: URL) {
        if isCurrentTrack(trackId, localURL: localURL) { base.togglePlayPause() }
        else { loadAndPlay(trackId: trackId, localURL: localURL, seekTo: nil) }
    }

    func retryTrack(trackId: SpeakingAudioTrackID, localURL: URL) {
        observabilityRecorder?.recordErrorAndRecovery(
            category: .audio, source: "speaking_audio", code: "audio_retry",
            message: base.loadErrorMessage ?? "audio_retry", recovery: .retry,
            extra: [
                "session_id": "\(activeSessionId ?? 0)",
                "turn_id": "\(trackId.turnId)", "track_kind": trackId.kind.rawValue,
            ]
        )
        togglePlayPause(trackId: trackId, localURL: localURL)
    }

    func playTrack(_ trackId: SpeakingAudioTrackID, localURL: URL, seekTo seconds: Double) {
        seekOrLoad(trackId: trackId, localURL: localURL, seconds: seconds, autoPlay: true)
    }

    func skip(by delta: Double, for trackId: SpeakingAudioTrackID, localURL: URL, knownDuration: Double? = nil) {
        guard delta.isFinite else { return }
        if isCurrentTrack(trackId, localURL: localURL) {
            base.seek(to: base.currentTime + delta, autoPlay: nil)
        } else if delta > 0 {
            loadAndPlay(trackId: trackId, localURL: localURL, seekTo: min(delta, knownDuration?.positiveFiniteDuration ?? delta))
        }
    }

    func commitScrub(to seconds: Double, for trackId: SpeakingAudioTrackID, localURL: URL) {
        base.cancelPendingScrub()
        seekOrLoad(trackId: trackId, localURL: localURL, seconds: seconds, autoPlay: nil)
    }

    func cleanup() {
        activeTrackId = nil
        base.cleanup()
    }

    private func seekOrLoad(trackId: SpeakingAudioTrackID, localURL: URL, seconds: Double, autoPlay: Bool?) {
        guard seconds.isFinite else { return }
        if isCurrentTrack(trackId, localURL: localURL) { base.seek(to: seconds, autoPlay: autoPlay) }
        else { loadAndPlay(trackId: trackId, localURL: localURL, seekTo: max(0, seconds)) }
    }

    private func loadAndPlay(trackId: SpeakingAudioTrackID, localURL: URL, seekTo initialSeekSeconds: Double?) {
        activeTrackId = trackId
        base.cleanup()
        let resolvedPart = turnPartResolver?(trackId.turnId) ?? 1
        base.setObservabilityContext(
            logId: activeSessionId, part: resolvedPart,
            triggerPrefix: "speaking:\(trackId.kind.rawValue):t\(trackId.turnId):"
        )
        base.load(localURL: localURL, part: resolvedPart)
        if let seek = initialSeekSeconds, seek > 0 { base.seek(to: seek, autoPlay: true) } else { base.play() }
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
            onTogglePlayPause: { controller.togglePlayPause(trackId: trackId, localURL: localURL) },
            onSkip: { controller.skip(by: $0, for: trackId, localURL: localURL, knownDuration: knownDuration) },
            onSelectPlaybackRate: { base.setPlaybackRate($0) },
            onScrubPreview: {
                scrubbingTrackId = trackId
                if controller.activeTrackId == trackId { base.scrubPreview(to: $0) }
            },
            onCommitScrub: { seconds in
                let shouldCommit = scrubbingTrackId == nil || scrubbingTrackId == trackId
                scrubbingTrackId = nil
                if shouldCommit { controller.commitScrub(to: seconds, for: trackId, localURL: localURL) }
            },
            onCancelScrub: {
                scrubbingTrackId = nil
                if isActiveTrack { base.cancelPendingScrub() }
            },
            onRetry: { controller.retryTrack(trackId: trackId, localURL: localURL) }
        ) { EmptyView() }
        .onChange(of: trackId) { oldTrackId, _ in
            scrubbingTrackId = nil
            if controller.activeTrackId == oldTrackId { base.cancelPendingScrub() }
        }
    }
}
