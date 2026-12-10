import AVFoundation
import Foundation
import IELTSData
import SwiftUI

private final class DrillBoundaryObserverBox: @unchecked Sendable {
    var player: AVPlayer?
    var boundaryToken: Any?

    func removeOnMain() {
        if let token = boundaryToken {
            player?.removeTimeObserver(token)
            boundaryToken = nil
        }
        player = nil
    }
}

@MainActor
final class DrillClipAudioController: ObservableObject {
    static let supportedRates: [Float] = [0.75, 1.0, 1.25]

    private let engine = LocalAudioPlaybackEngine()
    private let boundaryBox = DrillBoundaryObserverBox()
    private weak var observabilityRecorder: ObservabilityRecorder?
    private var currentSkill: ReviewDrillSkill = .listening
    private var currentDrillId: Int64 = 0
    private var currentTrackKind: String = "slice"
    private var currentStimulus: ClozeStimulus?
    private var loadStartNs: UInt64?
    private var pendingAutoPlayAfterReady = false
    private var pendingSeekAfterReady: (seconds: Double, autoPlay: Bool)?

    @Published private(set) var activeTrackKey: String?
    @Published private(set) var loadedURL: URL?
    @Published private(set) var isPlaying = false
    @Published private(set) var isReady = false
    @Published private(set) var isLoading = false
    @Published private(set) var loadErrorMessage: String?
    @Published private(set) var assetDuration: Double = 0
    @Published private(set) var windowStartSec: Double = 0
    @Published private(set) var windowEndSec: Double?
    @Published private(set) var playbackRate: Float = 1.0

    var relativeTimeState: AudioPlaybackTimeState { engine.timeState }
    var relativeWholeSecondState: AudioPlaybackWholeSecondState { engine.wholeSecondState }

    var effectiveWindowEndSec: Double {
        if let end = windowEndSec, end.isFinite, end > windowStartSec {
            return assetDuration > 0 ? min(end, assetDuration) : end
        }
        return assetDuration > windowStartSec ? assetDuration : windowStartSec
    }

    var clipDurationSec: Double {
        max(0, effectiveWindowEndSec - windowStartSec)
    }

    var currentRelativeTime: Double {
        let raw = engine.currentTime
        guard raw.isFinite else { return 0 }
        let nonNegative = max(0, raw)
        return clipDurationSec > 0 ? min(nonNegative, clipDurationSec) : nonNegative
    }

    deinit {
        let box = boundaryBox
        dsRunOnMain { box.removeOnMain() }
    }

    func configureObservability(recorder: ObservabilityRecorder?, skill: ReviewDrillSkill) {
        observabilityRecorder = recorder
        currentSkill = skill
    }

    func isPlayingTrack(_ trackKey: String) -> Bool {
        activeTrackKey == trackKey && isPlaying
    }

    func isLoadingTrack(_ trackKey: String) -> Bool {
        activeTrackKey == trackKey && isLoading
    }

    func errorMessage(for trackKey: String) -> String? {
        activeTrackKey == trackKey ? loadErrorMessage : nil
    }

    func configureSlice(
        trackKey: String,
        url: URL?,
        stimulus: ClozeStimulus,
        drillId: Int64,
        autoPlay: Bool = false
    ) {
        let initialWindow = stimulus.bufferedAudioWindow(totalDurationSec: nil)
        let start = initialWindow?.startSec ?? 0
        let end = initialWindow?.endSec

        if activeTrackKey == trackKey, loadedURL == url, engine.player != nil, (isReady || isLoading), loadErrorMessage == nil {
            currentDrillId = drillId
            currentStimulus = stimulus
            applyWindowBounds(start: start, end: end)
            if autoPlay { replayFromStart() }
            return
        }

        currentDrillId = drillId
        currentTrackKind = "listening_slice"
        currentStimulus = stimulus
        loadTrack(trackKey: trackKey, url: url, startSec: start, endSec: end, autoPlay: autoPlay)
    }

    func toggleShortTrack(
        trackKey: String,
        url: URL?,
        drillId: Int64,
        trackKind: String
    ) {
        if activeTrackKey == trackKey, loadedURL == url, engine.player != nil, loadErrorMessage == nil, (isReady || isLoading) {
            togglePlayPause()
            return
        }
        currentDrillId = drillId
        currentTrackKind = trackKind
        currentStimulus = nil
        loadTrack(trackKey: trackKey, url: url, startSec: 0, endSec: nil, autoPlay: true)
    }

    func togglePlayPause() {
        if isPlaying {
            pause()
        } else {
            play()
        }
    }

    func play() {
        if isLoading && !isReady && engine.player != nil {
            pendingAutoPlayAfterReady = true
            return
        }
        guard isReady, let player = engine.player else { return }
        let absPos = currentAbsolutePosition()
        let endSec = effectiveWindowEndSec
        let nearEnd = (clipDurationSec > 0 && absPos >= endSec - 0.15) || absPos < windowStartSec - 0.05
        if nearEnd {
            replayFromStart()
            return
        }
        player.playImmediately(atRate: playbackRate)
        isPlaying = true
    }

    func replayFromStart() {
        guard loadedURL != nil else { return }
        if isLoading && !isReady && engine.player != nil {
            pendingSeekAfterReady = (seconds: windowStartSec, autoPlay: true)
            pendingAutoPlayAfterReady = true
            return
        }
        guard isReady else { return }
        seekAbsolute(to: windowStartSec, autoPlay: true)
    }

    func pause() {
        engine.cancelPendingScrub()
        engine.cancelPendingSeek()
        pendingAutoPlayAfterReady = false
        pendingSeekAfterReady = nil
        engine.player?.pause()
        isPlaying = false
    }

    func setPlaybackRate(_ rate: Float) {
        let normalized = LocalAudioPlaybackEngine.closestRate(rate, in: Self.supportedRates)
        playbackRate = normalized
        if isPlaying {
            engine.player?.rate = normalized
        }
    }

    func skip(by delta: Double) {
        engine.cancelPendingScrub()
        guard isReady, delta.isFinite, clipDurationSec > 0 else { return }
        let targetRel = min(max(0, currentRelativeTime + delta), clipDurationSec)
        seekRelative(to: targetRel)
    }

    func scrubPreview(relativeSeconds: Double) {
        guard isReady, relativeSeconds.isFinite, engine.player != nil else { return }
        let clampedRel = min(max(0, relativeSeconds), clipDurationSec)
        engine.updateClocks(clampedRel)
        engine.scheduleThrottledScrubSeek(to: windowStartSec + clampedRel, toleranceSeconds: 0.1)
    }

    func commitScrub(relativeSeconds: Double) {
        engine.cancelPendingScrub()
        guard isReady, relativeSeconds.isFinite else { return }
        let clampedRel = min(max(0, relativeSeconds), clipDurationSec)
        seekRelative(to: clampedRel)
    }

    func cancelScrub() {
        engine.cancelPendingScrub()
    }

    func stop() {
        pause()
    }

    func cleanup() {
        teardownPlayer()
        activeTrackKey = nil
        loadedURL = nil
        currentStimulus = nil
        isPlaying = false
        isReady = false
        isLoading = false
        loadErrorMessage = nil
        assetDuration = 0
        windowStartSec = 0
        windowEndSec = nil
        engine.updateClocks(0)
    }

    private func loadTrack(trackKey: String, url: URL?, startSec: Double, endSec: Double?, autoPlay: Bool) {
        teardownPlayer()
        activeTrackKey = trackKey
        loadedURL = url
        windowStartSec = max(0, startSec)
        windowEndSec = endSec
        assetDuration = 0
        engine.updateClocks(0)

        let validatedURL: URL
        switch LocalAudioPlaybackEngine.validateLocalFile(url) {
        case .valid(let valid):
            validatedURL = valid
        case .missing:
            let name = url?.lastPathComponent ?? "nil"
            reportAudioError(code: "audio_file_missing", userMessage: "本地切片音频文件不可用", detail: "Missing local audio file (\(name))")
            return
        case .emptyOrDirectory(let message):
            let name = url?.lastPathComponent ?? "nil"
            reportAudioError(code: "audio_file_empty", userMessage: message, detail: "\(message) (\(name))")
            return
        case .unreadable(let message):
            let name = url?.lastPathComponent ?? "nil"
            reportAudioError(code: "audio_file_unreadable", userMessage: message, detail: "\(message) (\(name))")
            return
        }

        loadStartNs = RuntimePerfSampler.monotonicUptimeNanoseconds()
        pendingAutoPlayAfterReady = autoPlay
        pendingSeekAfterReady = windowStartSec > 0 ? (seconds: windowStartSec, autoPlay: autoPlay) : nil
        isLoading = true
        isReady = false
        isPlaying = false
        loadErrorMessage = nil

        let session = engine.preparePlayer(for: validatedURL)
        attachObservers(to: session.player, item: session.item, generation: session.generation, url: validatedURL)
        engine.startDurationValidation(
            for: session,
            isStillCurrent: { [weak self] in self?.activeTrackKey == trackKey && self?.loadedURL == validatedURL },
            onDurationLoaded: { [weak self] durationSec in
                self?.handleDurationLoaded(durationSec)
            },
            onUnplayable: { [weak self] message in
                self?.loadStartNs = nil
                self?.reportAudioError(
                    code: "audio_unplayable",
                    userMessage: message,
                    detail: "\(message) (\(validatedURL.lastPathComponent))"
                )
            },
            onDecodeError: { [weak self] message in
                guard let self, !self.isReady && self.loadErrorMessage == nil else { return }
                self.loadStartNs = nil
                self.isLoading = false
                self.loadErrorMessage = message
            },
            onDecodeFailureDetail: { [weak self] detail, _ in
                self?.recordAudioErrorTelemetry(code: "audio_decode_failed", detail: "\(validatedURL.lastPathComponent): \(detail)")
            }
        )
    }

    private func attachObservers(to player: AVPlayer, item: AVPlayerItem, generation: UInt64, url: URL) {
        engine.observeStatus(
            of: item,
            generation: generation,
            onReady: { [weak self] in
                self?.handlePlayerReady(url: url)
            },
            onFailed: { [weak self] message in
                self?.loadStartNs = nil
                self?.reportAudioError(
                    code: "audio_item_failed",
                    userMessage: "本地音频无法解码",
                    detail: "\(url.lastPathComponent): \(message)"
                )
            }
        )

        engine.observePlaybackNotifications(
            for: item,
            generation: generation,
            onDidPlayToEnd: { [weak self] in
                guard let self else { return }
                self.isPlaying = false
                self.engine.updateClocks(self.clipDurationSec)
            },
            onFailedToPlayToEnd: { [weak self] message in
                self?.isPlaying = false
                self?.reportAudioError(
                    code: "audio_playback_failed",
                    userMessage: "音频播放中断",
                    detail: "\(url.lastPathComponent): \(message)"
                )
            }
        )

        engine.cleanupBox.timeObserverToken = player.addPeriodicTimeObserver(
            forInterval: LocalAudioPlaybackEngine.periodicObserverInterval,
            queue: .main
        ) { [weak self] time in
            MainActor.assumeIsolated {
                guard let self, self.engine.playerGeneration == generation else { return }
                self.handlePeriodicTimeTick(CMTimeGetSeconds(time))
            }
        }
        installBoundaryObserverIfNeeded()
    }

    private func handlePlayerReady(url: URL) {
        if let startNs = loadStartNs {
            loadStartNs = nil
            let elapsedMs = Double(RuntimePerfSampler.monotonicUptimeNanoseconds() &- startNs) / 1_000_000.0
            if elapsedMs > 50.0 {
                observabilityRecorder?.recordPerfSample(
                    kind: .fluidity,
                    metricName: ObsPerfMetricName.audioLoadMs,
                    value: (elapsedMs * 1000.0).rounded() / 1000.0,
                    unit: "ms",
                    meta: [
                        "skill": currentSkill.rawValue,
                        "drill_id": "\(currentDrillId)",
                        "track_kind": currentTrackKind,
                        "file": url.lastPathComponent,
                    ]
                )
            }
        }
        if assetDuration <= 0, let itemDuration = engine.resolveItemDuration() {
            handleDurationLoaded(itemDuration)
        }
        isReady = true
        isLoading = false
        loadErrorMessage = nil

        if let pendingSeek = pendingSeekAfterReady {
            pendingSeekAfterReady = nil
            let shouldPlay = pendingSeek.autoPlay || pendingAutoPlayAfterReady
            pendingAutoPlayAfterReady = false
            seekAbsolute(to: max(windowStartSec, pendingSeek.seconds), autoPlay: shouldPlay)
        } else if pendingAutoPlayAfterReady {
            pendingAutoPlayAfterReady = false
            play()
        }
    }

    private func handleDurationLoaded(_ durationSec: Double) {
        assetDuration = durationSec
        if let stimulus = currentStimulus,
           let clampedWindow = stimulus.bufferedAudioWindow(totalDurationSec: durationSec) {
            applyWindowBounds(start: clampedWindow.startSec, end: clampedWindow.endSec)
        } else {
            installBoundaryObserverIfNeeded()
        }
    }

    private func applyWindowBounds(start: Double, end: Double?) {
        windowStartSec = max(0, start)
        if let end, end.isFinite, end > windowStartSec {
            windowEndSec = assetDuration > 0 ? min(end, assetDuration) : end
        } else {
            windowEndSec = nil
        }
        installBoundaryObserverIfNeeded()
    }

    private func installBoundaryObserverIfNeeded() {
        boundaryBox.removeOnMain()
        guard let player = engine.player, let endSec = windowEndSec, endSec.isFinite, endSec > windowStartSec else { return }
        if assetDuration > 0 && endSec >= assetDuration - 0.05 { return }
        let generation = engine.playerGeneration
        let boundaryTime = CMTime(seconds: endSec, preferredTimescale: 600)
        boundaryBox.player = player
        boundaryBox.boundaryToken = player.addBoundaryTimeObserver(
            forTimes: [NSValue(time: boundaryTime)],
            queue: .main
        ) { [weak self] in
            MainActor.assumeIsolated {
                guard let self, self.engine.playerGeneration == generation, self.isPlaying else { return }
                self.finishSlicePlaybackAtBoundary()
            }
        }
    }

    private func handlePeriodicTimeTick(_ absSeconds: Double) {
        guard absSeconds.isFinite, !engine.isSeeking, engine.pendingScrubTargetSeconds == nil else { return }
        if let endSec = windowEndSec, endSec.isFinite, isPlaying, absSeconds >= endSec - 0.04 {
            finishSlicePlaybackAtBoundary()
            return
        }
        let rel = max(0, absSeconds - windowStartSec)
        let clampedRel = clipDurationSec > 0 ? min(rel, clipDurationSec) : rel
        engine.updateClocks(clampedRel)
    }

    private func finishSlicePlaybackAtBoundary() {
        engine.player?.pause()
        isPlaying = false
        engine.updateClocks(clipDurationSec)
    }

    private func seekRelative(to clampedRelativeSeconds: Double) {
        if isPlaying && clipDurationSec > 0 && clampedRelativeSeconds >= clipDurationSec - 0.04 {
            engine.player?.pause()
            isPlaying = false
            seekAbsolute(to: windowStartSec + clipDurationSec, autoPlay: false)
        } else {
            seekAbsolute(to: windowStartSec + clampedRelativeSeconds, autoPlay: isPlaying)
        }
    }

    private func seekAbsolute(to rawAbsoluteSec: Double, autoPlay: Bool) {
        guard let player = engine.player else { return }
        let clampedAbs = clampAbsoluteTime(rawAbsoluteSec)
        engine.updateClocks(max(0, clampedAbs - windowStartSec))
        engine.performExactSeek(to: clampedAbs) { [weak self] in
            guard let self else { return }
            self.engine.updateClocks(max(0, clampedAbs - self.windowStartSec))
            if autoPlay {
                player.playImmediately(atRate: self.playbackRate)
                self.isPlaying = true
            }
        }
    }

    private func currentAbsolutePosition() -> Double {
        guard let player = engine.player else { return windowStartSec }
        let raw = CMTimeGetSeconds(player.currentTime())
        guard raw.isFinite else { return windowStartSec }
        return max(0, raw)
    }

    private func clampAbsoluteTime(_ absSec: Double) -> Double {
        let lower = windowStartSec
        let upper = effectiveWindowEndSec
        if upper > lower {
            return min(max(absSec, lower), upper)
        }
        return max(lower, absSec)
    }

    private func teardownPlayer() {
        loadStartNs = nil
        pendingAutoPlayAfterReady = false
        pendingSeekAfterReady = nil
        engine.resetGenerationsAndTasks()
        boundaryBox.removeOnMain()
        engine.cleanupBox.cleanupOnMain()
        engine.clearPlayerReference()
    }

    private func reportAudioError(code: String, userMessage: String, detail: String) {
        teardownPlayer()
        isPlaying = false
        isReady = false
        isLoading = false
        loadErrorMessage = userMessage
        recordAudioErrorTelemetry(code: code, detail: detail)
    }

    private func recordAudioErrorTelemetry(code: String, detail: String) {
        let sanitized = ObsSanitizer.sanitizeText(detail, maxLength: 256)
        ObsLog.drills.error(
            "Drill audio error (skill=\(self.currentSkill.rawValue, privacy: .public), drill_id=\(self.currentDrillId), kind=\(self.currentTrackKind, privacy: .public), code=\(code, privacy: .public)): \(sanitized, privacy: .public)"
        )
        observabilityRecorder?.recordUIEvent(
            type: .uiError,
            entityType: "drill_audio",
            entityId: code,
            meta: [
                "source": "drill_audio",
                "source_module": "drill_audio",
                "skill": currentSkill.rawValue,
                "drill_id": "\(currentDrillId)",
                "track_kind": currentTrackKind,
                "code": code,
                "message": sanitized,
            ]
        )
    }
}
