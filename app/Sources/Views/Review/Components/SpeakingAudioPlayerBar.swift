import Combine
import Foundation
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
    @Published private(set) var activeTrackId: SpeakingAudioTrackID?

    init() {
        forwardCancellable = base.objectWillChange.sink { [weak self] _ in self?.objectWillChange.send() }
    }

    func isActiveTrack(_ trackId: SpeakingAudioTrackID, localURL: URL) -> Bool {
        activeTrackId == trackId && base.loadedURL == localURL
    }

    func effectiveDuration(for trackId: SpeakingAudioTrackID, localURL: URL, knownDuration: Double?) -> Double? {
        if isActiveTrack(trackId, localURL: localURL), base.duration.isFinite, base.duration > 0 { return base.duration }
        return knownDuration.flatMap { ($0.isFinite && $0 > 0) ? $0 : nil }
    }

    private func isCurrentTrack(_ trackId: SpeakingAudioTrackID, localURL: URL) -> Bool {
        isActiveTrack(trackId, localURL: localURL) && base.loadErrorMessage == nil && (base.isReady || base.isLoading)
    }

    func togglePlayPause(trackId: SpeakingAudioTrackID, localURL: URL, knownDuration: Double? = nil) {
        if isCurrentTrack(trackId, localURL: localURL) { base.togglePlayPause() }
        else { loadAndPlay(trackId: trackId, localURL: localURL, seekTo: nil) }
    }

    func playTrack(_ trackId: SpeakingAudioTrackID, localURL: URL, seekTo seconds: Double, knownDuration: Double? = nil) {
        seekOrLoad(trackId: trackId, localURL: localURL, seconds: seconds, autoPlay: true)
    }

    func skip(by delta: Double, for trackId: SpeakingAudioTrackID, localURL: URL, knownDuration: Double? = nil) {
        guard delta.isFinite else { return }
        if isCurrentTrack(trackId, localURL: localURL) {
            base.seek(to: base.currentTime + delta, autoPlay: nil)
        } else if delta > 0 {
            let upper = knownDuration.flatMap { ($0.isFinite && $0 > 0) ? $0 : nil } ?? delta
            loadAndPlay(trackId: trackId, localURL: localURL, seekTo: min(delta, upper))
        }
    }

    func commitScrub(to seconds: Double, for trackId: SpeakingAudioTrackID, localURL: URL, knownDuration: Double? = nil) {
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
        base.load(localURL: localURL)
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
        let effectiveDuration = controller.effectiveDuration(for: trackId, localURL: localURL, knownDuration: knownDuration) ?? 0
        let interactive = effectiveDuration > 0 && (!isActiveTrack || base.isReady)
        AudioPlayerBar(
            timeState: base.timeState, wholeSecondState: base.wholeSecondState,
            isActiveTrack: isActiveTrack, isPlaying: isActiveTrack && base.isPlaying,
            isLoading: isActiveTrack && base.isLoading, isPlayEnabled: true,
            isScrubEnabled: interactive, isSkipEnabled: interactive, isSpeedMenuEnabled: true, isTimeHighlighted: true,
            duration: effectiveDuration, playbackRate: base.playbackRate,
            supportedRates: SpeakingAudioPlaybackController.supportedRates,
            errorMessage: isActiveTrack ? base.loadErrorMessage : nil,
            secondaryControls: .persistent, accessibilityLabel: label,
            playLabel: "播放\(label)", pauseLabel: "暂停\(label)", playTooltip: "播放\(label)", pauseTooltip: "暂停\(label)",
            skipBackwardTooltip: "快退 5 秒", skipForwardTooltip: "快进 5 秒",
            speedMenuDebugId: "speaking-speed-\(trackId.turnId)-\(trackId.kind.rawValue)",
            onTogglePlayPause: { controller.togglePlayPause(trackId: trackId, localURL: localURL, knownDuration: knownDuration) },
            onSkip: { controller.skip(by: $0, for: trackId, localURL: localURL, knownDuration: knownDuration) },
            onSelectPlaybackRate: { base.setPlaybackRate($0) },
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
                scrubbingTrackId = nil
                if isActiveTrack { base.cancelPendingScrub() }
            }
        )
        .onChange(of: trackId) { oldTrackId, _ in
            scrubbingTrackId = nil
            if controller.activeTrackId == oldTrackId { base.cancelPendingScrub() }
        }
    }
}
