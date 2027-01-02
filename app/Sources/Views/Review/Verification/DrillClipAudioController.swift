import AVFoundation
import Foundation
import IELTSData
import Observation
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

@Observable
@MainActor
public final class DrillClipAudioController {
    static let supportedRates: [Float] = [0.75, 1.0, 1.25]

    private let engine = LocalAudioPlaybackEngine()
    private let boundaryBox = DrillBoundaryObserverBox()
    public let telemetryTracker = AudioPlaybackTelemetryTracker()
    @ObservationIgnored private weak var observabilityRecorder: ObservabilityRecorder?
    @ObservationIgnored private var currentSkill: ReviewDrillSkill = .listening
    @ObservationIgnored private var currentDrillId: Int64 = 0
    @ObservationIgnored private var currentTrackKind: String = "listening_slice"
    @ObservationIgnored private var currentStimulus: ClozeStimulus?
    @ObservationIgnored private var loadStartNs: UInt64?
    @ObservationIgnored private var pendingAutoPlayAfterReady = false
    @ObservationIgnored private var pendingPlayTrigger = ObsAudioTrigger.playButton.rawValue
    @ObservationIgnored private var pendingSeekAfterReady: (
        seconds: Double,
        autoPlay: Bool,
        trigger: String,
        playActionOverride: ObsAudioEventAction?,
        fromRelSec: Double?
    )?

    private(set) var activeTrackKey: String?
    private(set) var loadedURL: URL?
    public private(set) var isPlaying = false
    public private(set) var isReady = false
    private(set) var isLoading = false
    private(set) var loadErrorMessage: String?
    private(set) var assetDuration: Double = 0
    public private(set) var windowStartSec: Double = 0
    private(set) var windowEndSec: Double?
    private(set) var playbackRate: Float = 1.0

    var relativeTimeState: AudioPlaybackTimeState { engine.timeState }
    public var relativeWholeSecondState: AudioPlaybackWholeSecondState { engine.wholeSecondState }

    var effectiveWindowEndSec: Double {
        if let end = windowEndSec, end.isFinite, end > windowStartSec {
            return assetDuration > 0 ? min(end, assetDuration) : end
        }
        return assetDuration > windowStartSec ? assetDuration : windowStartSec
    }

    public var clipDurationSec: Double { max(0, effectiveWindowEndSec - windowStartSec) }

    public var currentRelativeTime: Double {
        let raw = engine.currentTime
        guard raw.isFinite else { return 0 }
        let nonNegative = max(0, raw)
        return clipDurationSec > 0 ? min(nonNegative, clipDurationSec) : nonNegative
    }

    public init() {
        let lifecycleToken = ObservabilityLifecycleBridge.shared.register(
            onResignActive: { [weak self] in
                self?.flushForLifecycle(endReason: "resign_active", isStillPlaying: self?.isPlaying ?? false)
            },
            onTerminate: { [weak self] in
                self?.flushForLifecycle(endReason: "app_terminate", isStillPlaying: false)
            }
        )
        engine.cleanupBox.onMainDeinit = { ObservabilityLifecycleBridge.shared.unregister(lifecycleToken) }
    }

    deinit {
        let box = boundaryBox
        dsRunOnMain { box.removeOnMain() }
    }

    func configureObservability(recorder: ObservabilityRecorder?, skill: ReviewDrillSkill) {
        (observabilityRecorder, currentSkill) = (recorder, skill)
        telemetryTracker.attachRecorder(recorder)
    }

    func isPlayingTrack(_ trackKey: String) -> Bool { activeTrackKey == trackKey && isPlaying }
    func isLoadingTrack(_ trackKey: String) -> Bool { activeTrackKey == trackKey && isLoading }
    func errorMessage(for trackKey: String) -> String? { activeTrackKey == trackKey ? loadErrorMessage : nil }

    public func configureSlice(
        trackKey: String,
        url: URL?,
        stimulus: ClozeStimulus,
        drillId: Int64,
        autoPlay: Bool = false,
        logId: Int64? = nil,
        partIndex: Int? = nil,
        audioLocalPath: String = "",
        trigger: String = "autoplay"
    ) {
        let isReconfiguringLoadedTrack = activeTrackKey == trackKey
            && loadedURL == url
            && ((isReady && engine.player != nil) || isLoading)
            && loadErrorMessage == nil
        let initialWindow = stimulus.bufferedAudioWindow(
            totalDurationSec: (isReconfiguringLoadedTrack && assetDuration > 0) ? assetDuration : nil
        )
        let start = max(0, initialWindow?.startSec ?? 0)
        let end = initialWindow?.endSec
        let initialSliceDur = end.flatMap { ($0.isFinite && $0 > start) ? ($0 - start) : nil }
        let resolvedPart = partIndex ?? stimulus.part ?? 1
        let ctx = AudioTrackContext(
            skill: "listening",
            entityType: "review_drill",
            entityId: drillId,
            legacyLogId: logId ?? 0,
            partIndex: resolvedPart,
            speakingTurnId: nil,
            reviewDrillId: drillId,
            barSurface: "listening_cloze_bar",
            trackKind: "listening_slice",
            audioTakeId: nil,
            audioLocalPath: AudioTrackContext.normalizedAudioPath(from: url, explicitRelativePath: audioLocalPath),
            trackDurationSec: initialSliceDur,
            spanTimeOffsetSec: start
        )
        if isReconfiguringLoadedTrack {
            let previousRelPos = currentRelativePlaybackPosition()
            let wasPlaying = isPlaying
            let prevContext = telemetryTracker.context
            let didChangeSliceOrTrack = (prevContext.map { !$0.isSameTrackIdentity(as: ctx) } ?? false)
                || abs(windowStartSec - start) > 0.0001

            // Flush any active span from the previous slice BEFORE updating windowStartSec or context offset.
            telemetryTracker.setContext(
                ctx,
                currentPositionSec: previousRelPos,
                wasPlaying: wasPlaying,
                endReason: "reconfigure",
                emitTrackSwitch: false,
                trigger: trigger
            )
            currentDrillId = drillId
            currentStimulus = stimulus
            applyWindowBounds(start: start, end: end)
            if autoPlay {
                if didChangeSliceOrTrack {
                    replayFromStart(trigger: trigger, actionOverride: .play, fromRelSec: 0)
                } else {
                    replayFromStart(trigger: trigger)
                }
            } else if didChangeSliceOrTrack {
                if isLoading && !isReady {
                    pendingAutoPlayAfterReady = false
                    pendingSeekAfterReady = windowStartSec > 0
                        ? (seconds: windowStartSec, autoPlay: false, trigger: trigger, playActionOverride: nil, fromRelSec: 0)
                        : nil
                } else if isReady {
                    if wasPlaying {
                        engine.player?.pause()
                        isPlaying = false
                    }
                    seekAbsolute(to: windowStartSec, autoPlay: false, trigger: trigger, reopenSpanOnly: false)
                }
            }
            return
        }
        currentDrillId = drillId
        currentStimulus = stimulus
        currentTrackKind = "listening_slice"
        applyTrackTelemetryContext(ctx, for: trackKey, trigger: trigger)
        loadTrack(trackKey: trackKey, url: url, startSec: start, endSec: end, autoPlay: autoPlay, playTrigger: trigger)
    }

    func toggleShortTrack(
        trackKey: String,
        url: URL?,
        drillId: Int64,
        trackKind: String,
        speakingSessionId: Int64? = nil,
        speakingTurnId: Int64? = nil,
        partIndex: Int = 1,
        barSurface: String = "",
        audioTakeId: Int64? = nil,
        audioLocalPath: String = "",
        knownDurationSec: Double? = nil,
        trigger: String = ObsAudioTrigger.playButton.rawValue
    ) {
        if activeTrackKey == trackKey, loadedURL == url, ((isReady && engine.player != nil) || isLoading), loadErrorMessage == nil {
            togglePlayPause(trigger: trigger)
            return
        }
        let resolvedSurface = barSurface.dsNonEmpty ?? Self.defaultBarSurface(for: trackKind)
        let ctx = AudioTrackContext(
            skill: "speaking",
            entityType: "review_drill",
            entityId: drillId,
            legacyLogId: speakingSessionId ?? 0,
            partIndex: partIndex,
            speakingTurnId: speakingTurnId,
            reviewDrillId: drillId,
            barSurface: resolvedSurface,
            trackKind: trackKind,
            audioTakeId: audioTakeId,
            audioLocalPath: AudioTrackContext.normalizedAudioPath(from: url, explicitRelativePath: audioLocalPath),
            trackDurationSec: knownDurationSec
        )
        applyTrackTelemetryContext(ctx, for: trackKey, trigger: trigger)
        (currentDrillId, currentTrackKind, currentStimulus) = (drillId, trackKind, nil)
        loadTrack(trackKey: trackKey, url: url, startSec: 0, endSec: nil, autoPlay: true, playTrigger: trigger)
    }

    func togglePlayPause(trigger: String = ObsAudioTrigger.playButton.rawValue) {
        if isPlaying {
            pause(trigger: trigger, endReason: "pause")
        } else {
            play(trigger: trigger)
        }
    }

    func play(trigger: String = ObsAudioTrigger.playButton.rawValue) {
        if isLoading && !isReady {
            pendingAutoPlayAfterReady = true
            pendingPlayTrigger = trigger
            return
        }
        guard isReady, let player = engine.player else { return }
        let absPos = currentAbsolutePosition()
        let relPos = currentRelativePlaybackPosition()
        if (clipDurationSec > 0 && absPos >= effectiveWindowEndSec - 0.15) || absPos < windowStartSec - 0.05 {
            replayFromStart(trigger: trigger, actionOverride: .replayFromEnd, fromRelSec: relPos)
            return
        }
        player.playImmediately(atRate: playbackRate)
        isPlaying = true
        telemetryTracker.recordPlayStarted(
            fromSec: relPos, toSec: relPos, playbackRate: playbackRate, trigger: trigger
        )
    }

    func replayFromStart(
        trigger: String = ObsAudioTrigger.replay.rawValue,
        actionOverride: ObsAudioEventAction? = nil,
        fromRelSec: Double? = nil
    ) {
        guard loadedURL != nil else { return }
        let fromPos = fromRelSec ?? currentRelativePlaybackPosition()
        let wasPlaying = isPlaying
        if isLoading && !isReady {
            pendingSeekAfterReady = (
                seconds: windowStartSec, autoPlay: true, trigger: trigger,
                playActionOverride: actionOverride, fromRelSec: fromPos
            )
            pendingAutoPlayAfterReady = true
            pendingPlayTrigger = trigger
            return
        }
        guard isReady else { return }
        if wasPlaying && actionOverride == nil {
            telemetryTracker.recordSeek(fromSec: fromPos, toSec: 0, wasPlaying: true, trigger: trigger)
            seekAbsolute(to: windowStartSec, autoPlay: true, trigger: trigger, reopenSpanOnly: true)
        } else {
            if wasPlaying {
                telemetryTracker.flushSpan(endSec: fromPos, endReason: "replay_from_end")
            }
            let resolvedAction = actionOverride ?? (fromPos > 0.1 ? .replayFromEnd : .play)
            seekAbsolute(
                to: windowStartSec, autoPlay: true, trigger: trigger,
                reopenSpanOnly: false, playActionOverride: resolvedAction, playFromRelSec: fromPos
            )
        }
    }

    public func seekToSliceTime(
        absoluteSeconds: Double,
        autoPlay: Bool = true,
        trigger: String = "transcript_timestamp"
    ) {
        engine.cancelPendingScrub()
        guard loadedURL != nil, absoluteSeconds.isFinite else { return }
        let clampedAbs = clampAbsoluteTime(absoluteSeconds)
        let targetRel = max(0, clampedAbs - windowStartSec)
        let fromPos = currentRelativePlaybackPosition()
        let wasPlaying = isPlaying
        if isLoading && !isReady {
            pendingSeekAfterReady = (
                seconds: clampedAbs, autoPlay: autoPlay, trigger: trigger,
                playActionOverride: autoPlay ? .play : nil, fromRelSec: fromPos
            )
            if autoPlay {
                pendingAutoPlayAfterReady = true
                pendingPlayTrigger = trigger
            }
            return
        }
        guard isReady else { return }
        telemetryTracker.recordSeek(fromSec: fromPos, toSec: targetRel, wasPlaying: wasPlaying, trigger: trigger)
        seekAbsolute(
            to: clampedAbs,
            autoPlay: autoPlay || wasPlaying,
            trigger: trigger,
            reopenSpanOnly: wasPlaying,
            playActionOverride: wasPlaying ? nil : .play
        )
    }

    func recordRetry(previousError: String?, trigger: String = "retry_button") {
        telemetryTracker.recordRetry(
            at: currentRelativePlaybackPosition(),
            previousError: previousError,
            trigger: trigger
        )
    }

    public func pause(trigger: String = ObsAudioTrigger.playButton.rawValue, endReason: String = "pause") {
        haltPlayback(recordStop: false, trigger: trigger, endReason: endReason)
    }

    func setPlaybackRate(_ rate: Float, trigger: String = "speed_menu") {
        let prevRate = playbackRate
        let normalized = LocalAudioPlaybackEngine.closestRate(rate, in: Self.supportedRates)
        playbackRate = normalized
        if abs(normalized - prevRate) > 0.001 {
            telemetryTracker.recordRateChange(
                fromRate: prevRate, toRate: normalized,
                at: currentRelativePlaybackPosition(),
                wasPlaying: isPlaying, trigger: trigger
            )
        }
        if isPlaying { engine.player?.rate = normalized }
    }

    public func skip(by delta: Double) {
        performSkip(by: delta, trigger: "skip")
    }

    func performSkip(by delta: Double, trigger: String) {
        engine.cancelPendingScrub()
        guard isReady, delta.isFinite, clipDurationSec > 0 else { return }
        let fromPos = currentRelativeTime
        let wasPlaying = isPlaying
        let targetRel = min(max(0, fromPos + delta), clipDurationSec)
        let actionRaw = delta < 0 ? ObsAudioEventAction.skipBackward.rawValue : ObsAudioEventAction.skipForward.rawValue
        telemetryTracker.recordSkip(
            fromSec: fromPos, toSec: targetRel, requestedDelta: delta,
            wasPlaying: wasPlaying, trigger: trigger
        )
        seekRelative(to: targetRel, trigger: actionRaw)
    }

    func scrubPreview(relativeSeconds: Double) {
        guard isReady, relativeSeconds.isFinite, engine.player != nil else { return }
        if !telemetryTracker.isScrubActive {
            telemetryTracker.recordScrubStart(
                at: currentRelativePlaybackPosition(), wasPlaying: isPlaying, trigger: "scrubber"
            )
        }
        let clampedRel = min(max(0, relativeSeconds), clipDurationSec)
        engine.updateClocks(clampedRel)
        engine.scheduleThrottledScrubSeek(to: windowStartSec + clampedRel, toleranceSeconds: 0.1)
    }

    func commitScrub(relativeSeconds: Double, trigger: String = "scrubber") {
        let fromPos = currentRelativePlaybackPosition()
        let wasPlaying = isPlaying
        engine.cancelPendingScrub()
        guard isReady, relativeSeconds.isFinite else { return }
        let targetRel = min(max(0, relativeSeconds), clipDurationSec)
        telemetryTracker.recordScrubCommit(fromSec: fromPos, toSec: targetRel, wasPlaying: wasPlaying, trigger: trigger)
        seekRelative(to: targetRel, trigger: "scrub")
    }

    func cancelScrub() {
        telemetryTracker.recordScrubCancel(
            at: currentRelativePlaybackPosition(),
            wasPlaying: isPlaying,
            reopenSpanIfPlaying: isPlaying,
            playbackRate: playbackRate
        )
        engine.cancelPendingScrub()
    }

    public func stop(endReason: String = "stop") {
        haltPlayback(recordStop: true, trigger: "lifecycle", endReason: endReason)
    }

    public func cleanup(endReason: String = "view_disappear") {
        let relPos = currentRelativePlaybackPosition()
        let wasPlaying = isPlaying
        teardownPlayer(endReason: endReason, emitStopIfPlaying: wasPlaying)
        telemetryTracker.reset(endSec: relPos, endReason: endReason)
        (activeTrackKey, loadedURL, currentStimulus) = (nil, nil, nil)
        (isPlaying, isReady, isLoading, loadErrorMessage) = (false, false, false, nil)
        (assetDuration, windowStartSec, windowEndSec) = (0, 0, nil)
        engine.updateClocks(0)
    }

    private func applyTrackTelemetryContext(_ context: AudioTrackContext, for trackKey: String, trigger: String) {
        let switchedTrack = activeTrackKey != nil && activeTrackKey != trackKey
        telemetryTracker.setContext(
            context,
            currentPositionSec: currentRelativePlaybackPosition(),
            wasPlaying: isPlaying,
            endReason: switchedTrack ? "track_switch" : "load",
            emitTrackSwitch: switchedTrack,
            trigger: trigger
        )
    }

    private func haltPlayback(recordStop: Bool, trigger: String, endReason: String) {
        let wasPlaying = isPlaying
        let relPos = currentRelativePlaybackPosition()
        if telemetryTracker.isScrubActive {
            telemetryTracker.recordScrubCancel(at: relPos, wasPlaying: wasPlaying)
        }
        engine.cancelPendingScrub()
        engine.cancelPendingSeek()
        pendingAutoPlayAfterReady = false
        pendingSeekAfterReady = nil
        engine.player?.pause()
        isPlaying = false
        if wasPlaying || telemetryTracker.hasActiveSpan {
            if recordStop {
                telemetryTracker.recordStop(at: relPos, wasPlaying: wasPlaying, trigger: trigger, endReason: endReason)
            } else {
                telemetryTracker.recordPause(at: relPos, wasPlaying: wasPlaying, trigger: trigger, endReason: endReason)
            }
        }
    }

    private func flushForLifecycle(endReason: String, isStillPlaying: Bool) {
        telemetryTracker.flushForLifecycle(
            at: currentRelativePlaybackPosition(),
            isStillPlaying: isStillPlaying,
            playbackRate: playbackRate,
            endReason: endReason
        )
    }

    private static func defaultBarSurface(for trackKind: String) -> String {
        switch trackKind {
        case "question": return "spoken_drill_question"
        case "drill_previous", "previous_user_audio": return "spoken_drill_previous"
        case "drill_draft", "draft_preview": return "spoken_drill_draft"
        default: return "listening_cloze_bar"
        }
    }

    private func loadTrack(
        trackKey: String,
        url: URL?,
        startSec: Double,
        endSec: Double?,
        autoPlay: Bool,
        playTrigger: String
    ) {
        teardownPlayer(endReason: "track_switch", emitStopIfPlaying: false)
        (activeTrackKey, loadedURL, windowStartSec, windowEndSec, assetDuration) = (trackKey, url, max(0, startSec), endSec, 0)
        engine.updateClocks(0)

        loadStartNs = RuntimePerfSampler.monotonicUptimeNanoseconds()
        pendingAutoPlayAfterReady = autoPlay
        pendingPlayTrigger = playTrigger
        pendingSeekAfterReady = windowStartSec > 0
            ? (seconds: windowStartSec, autoPlay: autoPlay, trigger: playTrigger, playActionOverride: nil, fromRelSec: 0)
            : nil
        (isLoading, isReady, isPlaying, loadErrorMessage) = (true, false, false, nil)

        let expectedGeneration = engine.playerGeneration
        let name = url?.lastPathComponent ?? "nil"
        engine.startPreparePlayer(
            for: url,
            isStillCurrent: { [weak self] in
                guard let self else { return false }
                return self.engine.playerGeneration == expectedGeneration
                    && self.activeTrackKey == trackKey
                    && self.loadedURL == url
            },
            onComplete: { [weak self] result in
                guard let self,
                      self.engine.playerGeneration == expectedGeneration,
                      self.activeTrackKey == trackKey,
                      self.loadedURL == url
                else { return }
                switch result {
                case .invalid(let validation):
                    self.loadStartNs = nil
                    switch validation {
                    case .valid:
                        break
                    case .missing:
                        self.reportAudioError(code: "audio_file_missing", userMessage: "本地切片音频文件不可用", detail: "Missing local audio file (\(name))")
                    case .emptyOrDirectory(let message):
                        self.reportAudioError(code: "audio_file_empty", userMessage: message, detail: "\(message) (\(name))")
                    case .unreadable(let message):
                        self.reportAudioError(code: "audio_file_unreadable", userMessage: message, detail: "\(message) (\(name))")
                    }
                case .ready(let session):
                    let validatedURL = session.asset.url
                    self.attachObservers(to: session.player, item: session.item, generation: session.generation, url: validatedURL)
                    self.engine.startDurationValidation(
                        for: session,
                        isStillCurrent: { [weak self] in self?.activeTrackKey == trackKey && self?.loadedURL == validatedURL },
                        onDurationLoaded: { [weak self] in self?.handleDurationLoaded($0) },
                        onUnplayable: { [weak self] msg in
                            self?.loadStartNs = nil
                            self?.reportAudioError(code: "audio_unplayable", userMessage: msg, detail: "\(msg) (\(validatedURL.lastPathComponent))")
                        },
                        onDecodeError: { [weak self] msg in
                            guard let self, !self.isReady && self.loadErrorMessage == nil else { return }
                            (self.loadStartNs, self.isLoading, self.loadErrorMessage) = (nil, false, msg)
                        },
                        onDecodeFailureDetail: { [weak self] detail, _ in
                            guard let self else { return }
                            self.telemetryTracker.recordLoadError(
                                code: "audio_decode_failed", message: "\(validatedURL.lastPathComponent): \(detail)",
                                at: self.currentRelativePlaybackPosition(), wasPlaying: self.isPlaying
                            )
                            self.recordAudioErrorTelemetry(code: "audio_decode_failed", detail: "\(validatedURL.lastPathComponent): \(detail)")
                        }
                    )
                }
            }
        )
    }

    private func attachObservers(to player: AVPlayer, item: AVPlayerItem, generation: UInt64, url: URL) {
        engine.observeStatus(
            of: item, generation: generation,
            onReady: { [weak self] in self?.handlePlayerReady(url: url) },
            onFailed: { [weak self] message in
                self?.loadStartNs = nil
                self?.reportAudioError(code: "audio_item_failed", userMessage: "本地音频无法解码", detail: "\(url.lastPathComponent): \(message)")
            }
        )
        engine.observePlaybackNotifications(
            for: item, generation: generation,
            onDidPlayToEnd: { [weak self] in
                guard let self else { return }
                let endRel = self.clipDurationSec > 0 ? self.clipDurationSec : self.currentRelativePlaybackPosition()
                self.telemetryTracker.recordComplete(at: endRel, trigger: "playback_end")
                self.isPlaying = false
                self.engine.updateClocks(self.clipDurationSec)
            },
            onFailedToPlayToEnd: { [weak self] message in
                self?.isPlaying = false
                self?.reportAudioError(code: "audio_playback_failed", userMessage: "音频播放中断", detail: "\(url.lastPathComponent): \(message)")
            }
        )
        engine.cleanupBox.timeObserverToken = player.addPeriodicTimeObserver(
            forInterval: LocalAudioPlaybackEngine.periodicObserverInterval, queue: .main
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
                    kind: .fluidity, metricName: ObsPerfMetricName.audioLoadMs,
                    value: (elapsedMs * 1000.0).rounded() / 1000.0, unit: "ms",
                    meta: [
                        "skill": currentSkill.rawValue, "drill_id": "\(currentDrillId)",
                        "track_kind": currentTrackKind, "file": url.lastPathComponent,
                    ]
                )
            }
        }
        if assetDuration <= 0, let itemDuration = engine.resolveItemDuration() { handleDurationLoaded(itemDuration) }
        (isReady, isLoading, loadErrorMessage) = (true, false, nil)

        if let pendingSeek = pendingSeekAfterReady {
            pendingSeekAfterReady = nil
            let shouldPlay = pendingSeek.autoPlay || pendingAutoPlayAfterReady
            let trigger = pendingSeek.trigger
            pendingAutoPlayAfterReady = false
            seekAbsolute(
                to: max(windowStartSec, pendingSeek.seconds),
                autoPlay: shouldPlay,
                trigger: trigger,
                reopenSpanOnly: false,
                playActionOverride: pendingSeek.playActionOverride,
                playFromRelSec: pendingSeek.fromRelSec
            )
        } else if pendingAutoPlayAfterReady {
            let trigger = pendingPlayTrigger
            pendingAutoPlayAfterReady = false
            play(trigger: trigger)
        }
    }

    private func handleDurationLoaded(_ durationSec: Double) {
        assetDuration = durationSec
        if let clampedWindow = currentStimulus?.bufferedAudioWindow(totalDurationSec: durationSec) {
            applyWindowBounds(start: clampedWindow.startSec, end: clampedWindow.endSec)
        } else {
            installBoundaryObserverIfNeeded()
        }
        if clipDurationSec > 0 {
            telemetryTracker.updateDuration(clipDurationSec)
        }
    }

    private func applyWindowBounds(start: Double, end: Double?) {
        windowStartSec = max(0, start)
        windowEndSec = (end.flatMap { ($0.isFinite && $0 > windowStartSec) ? $0 : nil }).map {
            assetDuration > 0 ? min($0, assetDuration) : $0
        }
        if clipDurationSec > 0 {
            telemetryTracker.updateDuration(clipDurationSec)
        }
        telemetryTracker.updateSpanTimeOffset(windowStartSec)
        installBoundaryObserverIfNeeded()
    }

    private func installBoundaryObserverIfNeeded() {
        boundaryBox.removeOnMain()
        guard let player = engine.player, let endSec = windowEndSec, endSec.isFinite, endSec > windowStartSec else { return }
        if assetDuration > 0 && endSec >= assetDuration - 0.05 { return }
        let generation = engine.playerGeneration
        boundaryBox.player = player
        boundaryBox.boundaryToken = player.addBoundaryTimeObserver(
            forTimes: [NSValue(time: CMTime(seconds: endSec, preferredTimescale: 600))], queue: .main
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
            return finishSlicePlaybackAtBoundary()
        }
        let rel = max(0, absSeconds - windowStartSec)
        let clampedRel = clipDurationSec > 0 ? min(rel, clipDurationSec) : rel
        engine.updateClocks(clampedRel)
        if isPlaying {
            telemetryTracker.notePlaybackProgress(clampedRel)
        }
    }

    private func finishSlicePlaybackAtBoundary() {
        engine.player?.pause()
        isPlaying = false
        let endRel = clipDurationSec > 0 ? clipDurationSec : currentRelativePlaybackPosition()
        telemetryTracker.recordComplete(at: endRel, trigger: "playback_end")
        engine.updateClocks(clipDurationSec)
    }

    private func seekRelative(to clampedRelativeSeconds: Double, trigger: String) {
        if isPlaying && clipDurationSec > 0 && clampedRelativeSeconds >= clipDurationSec - 0.04 {
            engine.player?.pause()
            isPlaying = false
            seekAbsolute(to: windowStartSec + clipDurationSec, autoPlay: false, trigger: trigger, reopenSpanOnly: true)
        } else {
            seekAbsolute(to: windowStartSec + clampedRelativeSeconds, autoPlay: isPlaying, trigger: trigger, reopenSpanOnly: true)
        }
    }

    private func seekAbsolute(
        to rawAbsoluteSec: Double,
        autoPlay: Bool,
        trigger: String,
        reopenSpanOnly: Bool = false,
        playActionOverride: ObsAudioEventAction? = nil,
        playFromRelSec: Double? = nil
    ) {
        guard let player = engine.player else { return }
        let clampedAbs = clampAbsoluteTime(rawAbsoluteSec)
        let targetRel = max(0, clampedAbs - windowStartSec)
        engine.updateClocks(targetRel)
        engine.performExactSeek(to: clampedAbs) { [weak self] in
            guard let self else { return }
            let resolvedRel = max(0, clampedAbs - self.windowStartSec)
            self.engine.updateClocks(resolvedRel)
            if autoPlay {
                player.playImmediately(atRate: self.playbackRate)
                self.isPlaying = true
                if reopenSpanOnly {
                    self.telemetryTracker.reopenSpanAfterTransition(
                        at: resolvedRel, playbackRate: self.playbackRate, trigger: trigger
                    )
                } else {
                    self.telemetryTracker.recordPlayStarted(
                        fromSec: playFromRelSec ?? resolvedRel,
                        toSec: resolvedRel,
                        playbackRate: self.playbackRate,
                        trigger: trigger,
                        actionOverride: playActionOverride
                    )
                }
            }
        }
    }

    private func currentAbsolutePosition() -> Double {
        guard let player = engine.player else { return windowStartSec }
        let raw = CMTimeGetSeconds(player.currentTime())
        return raw.isFinite ? max(0, raw) : windowStartSec
    }

    private func currentRelativePlaybackPosition() -> Double {
        let rel = max(0, currentAbsolutePosition() - windowStartSec)
        return clipDurationSec > 0 ? min(rel, clipDurationSec) : rel
    }

    private func clampAbsoluteTime(_ absSec: Double) -> Double {
        let upper = effectiveWindowEndSec
        return upper > windowStartSec ? min(max(absSec, windowStartSec), upper) : max(windowStartSec, absSec)
    }

    private func teardownPlayer(endReason: String = "track_switch", emitStopIfPlaying: Bool = false) {
        let relPos = currentRelativePlaybackPosition()
        if emitStopIfPlaying {
            telemetryTracker.recordStop(at: relPos, wasPlaying: true, trigger: "lifecycle", endReason: endReason)
        } else {
            telemetryTracker.flushSpan(endSec: relPos, endReason: endReason)
        }
        (loadStartNs, pendingAutoPlayAfterReady, pendingSeekAfterReady) = (nil, false, nil)
        engine.resetGenerationsAndTasks()
        boundaryBox.removeOnMain()
        engine.clearPlayerReference()
        engine.cleanupBox.cleanupOnMain()
    }

    private func reportAudioError(code: String, userMessage: String, detail: String) {
        let relPos = currentRelativePlaybackPosition()
        let wasPlaying = isPlaying
        telemetryTracker.recordLoadError(code: code, message: detail, at: relPos, wasPlaying: wasPlaying)
        teardownPlayer(endReason: "error", emitStopIfPlaying: false)
        (isPlaying, isReady, isLoading, loadErrorMessage) = (false, false, false, userMessage)
        recordAudioErrorTelemetry(code: code, detail: detail)
    }

    private func recordAudioErrorTelemetry(code: String, detail: String) {
        let sanitized = ObsSanitizer.sanitizeText(detail, maxLength: 256)
        ObsLog.drills.error(
            "Drill audio error (skill=\(self.currentSkill.rawValue, privacy: .public), drill_id=\(self.currentDrillId), kind=\(self.currentTrackKind, privacy: .public), code=\(code, privacy: .public)): \(sanitized, privacy: .public)"
        )
        observabilityRecorder?.recordUIEvent(
            type: .uiError, entityType: "drill_audio", entityId: code,
            meta: [
                "source": "drill_audio", "source_module": "drill_audio", "skill": currentSkill.rawValue,
                "drill_id": "\(currentDrillId)", "track_kind": currentTrackKind, "code": code, "message": sanitized,
            ]
        )
        observabilityRecorder?.recordEdgeState(
            kind: .mediaMissing, screen: "review.verification.audio", detail: code,
            extra: ["skill": currentSkill.rawValue, "drill_id": "\(currentDrillId)", "track_kind": currentTrackKind]
        )
    }
}
