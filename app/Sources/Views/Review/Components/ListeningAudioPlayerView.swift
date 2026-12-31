import AVFoundation
import IELTSData
import Observation
import SwiftUI

public struct AudioPartSegment: Identifiable, Hashable, Equatable, Sendable {
    public var id: Int { part }
    public let part: Int
    public let title: String
    public var startSec: Double?
    public var localAudioURL: URL?

    public init(part: Int, title: String, startSec: Double? = nil, localAudioURL: URL? = nil) {
        self.part = part
        self.title = title
        self.startSec = startSec
        self.localAudioURL = localAudioURL
    }
}

struct AudioQuestionMarker: Identifiable, Equatable, Sendable {
    var id: String {
        let safeTenths = startSec.isFinite ? Int((min(max(startSec, 0), 86_400) * 10).rounded()) : -1
        return "\(part)-\(qNum)-\(safeTenths)"
    }

    let qNum, part: Int
    let startSec: Double

    init(qNum: Int, part: Int, startSec: Double) {
        (self.qNum, self.part, self.startSec) = (qNum, part, LocalAudioPlaybackEngine.finiteNonNegative(startSec))
    }
}

@Observable
@MainActor
public final class ListeningAudioController {
    public nonisolated static let supportedRates: [Float] = [0.75, 1.0, 1.25, 1.5]
    private let allowedRates: [Float]
    private let rateDefaultsKey: String
    private let missingFileErrorMessage: String?

    private let engine = LocalAudioPlaybackEngine()
    public let telemetryTracker = AudioPlaybackTelemetryTracker()

    var timeState: AudioPlaybackTimeState { engine.timeState }
    var wholeSecondState: AudioPlaybackWholeSecondState { engine.wholeSecondState }
    var currentTime: Double { engine.currentTime }
    @ObservationIgnored var onCurrentTimeChanged: ((Double) -> Void)?
    @ObservationIgnored var onAudioPlaySpanCompleted: ((ObsAudioPlaySpanDraft) -> Void)? {
        didSet { telemetryTracker.onPlaySpanCompleted = onAudioPlaySpanCompleted }
    }
    @ObservationIgnored var onPartSwitched: ((_ fromPart: Int, _ toPart: Int, _ trigger: String) -> Void)?
    @ObservationIgnored var onAudioError: ((_ code: String, _ message: String) -> Void)?
    @ObservationIgnored var onAudioLoaded: ((_ loadMs: Double, _ url: URL) -> Void)?
    @ObservationIgnored var onAudioRetry: ((_ previousError: String) -> Void)?

    public private(set) var duration: Double = 0
    public private(set) var isPlaying = false
    public private(set) var isReady = false
    public private(set) var isLoading = false
    public private(set) var loadErrorMessage: String?
    public private(set) var activePart = 1
    public private(set) var loadedURL: URL?
    public var playbackRate: Float {
        didSet {
            let normalized = LocalAudioPlaybackEngine.closestRate(playbackRate, in: allowedRates)
            if !playbackRate.isFinite || abs(normalized - playbackRate) > 0.001 {
                playbackRate = normalized
                return
            }
            let previousRate = lastAppliedRate
            let rateChanged = abs(normalized - previousRate) > 0.001
            let trigger = pendingRateChangeTrigger
            pendingRateChangeTrigger = "speed_menu"
            let suppressTelemetry = suppressNextRateTelemetry
            suppressNextRateTelemetry = false
            lastAppliedRate = normalized
            LocalAudioPlaybackEngine.persistRate(normalized, defaultsKey: rateDefaultsKey)
            if rateChanged && !suppressTelemetry {
                let splitPos = resolvedPlaybackPositionSeconds()
                if isPlaying {
                    flushActiveSpan(endSec: splitPos, endReason: "rate_change")
                }
                telemetryTracker.recordRateChange(
                    fromRate: previousRate, toRate: normalized, at: splitPos,
                    wasPlaying: isPlaying, trigger: trigger, manageSpans: false
                )
                if isPlaying {
                    player?.rate = normalized
                    openActiveSpan(at: splitPos, trigger: "rate_change")
                }
            } else if isPlaying {
                player?.rate = normalized
            }
        }
    }

    private var player: AVPlayer? { engine.player }
    private var cleanupBox: LocalAudioPlayerCleanupBox { engine.cleanupBox }
    @ObservationIgnored private var activeLogId: Int64?
    @ObservationIgnored private var isCustomTrackContext = false
    @ObservationIgnored private var loadStartNs: UInt64?
    @ObservationIgnored private var pendingPlayTrigger = ObsAudioTrigger.playButton.rawValue
    @ObservationIgnored private var pendingRateChangeTrigger = "speed_menu"
    @ObservationIgnored private var suppressNextRateTelemetry = false
    @ObservationIgnored private var nextSpanEndReason = "pause"
    @ObservationIgnored private var lastAppliedRate: Float = 1.0
    @ObservationIgnored private(set) var configuredParts: [AudioPartSegment] = [] {
        didSet {
            usesCombinedSingleFile = configuredParts.count > 1 && Set(configuredParts.compactMap(\.localAudioURL)).count <= 1
            cachedTimedParts = configuredParts.compactMap { seg in
                seg.startSec.flatMap { $0.isFinite ? (seg.part, $0) : nil }
            }
        }
    }
    @ObservationIgnored private(set) var usesCombinedSingleFile = false
    @ObservationIgnored private var cachedTimedParts: [(Int, Double)] = []
    @ObservationIgnored private var pendingSeekAfterReady: (seconds: Double, autoPlay: Bool?, trigger: String, emitSeekEvent: Bool)?
    @ObservationIgnored private var pendingPlayAfterReady = false

    public init(
        supportedRates: [Float] = ListeningAudioController.supportedRates,
        rateDefaultsKey: String = "ielts.review.listeningPlaybackRate",
        missingFileError: String? = nil
    ) {
        allowedRates = supportedRates
        self.rateDefaultsKey = rateDefaultsKey
        missingFileErrorMessage = missingFileError
        let initialRate = LocalAudioPlaybackEngine.loadPersistedRate(defaultsKey: rateDefaultsKey, supportedRates: supportedRates)
        lastAppliedRate = initialRate
        playbackRate = initialRate
        let lifecycleToken = ObservabilityLifecycleBridge.shared.register(
            onResignActive: { [weak self] in
                self?.flushActiveSpanForResignActive()
            },
            onTerminate: { [weak self] in
                self?.flushActiveSpanForTermination()
            }
        )
        cleanupBox.onMainDeinit = { ObservabilityLifecycleBridge.shared.unregister(lifecycleToken) }
    }

    private func targetAudioURL(for segment: AudioPartSegment) -> URL? {
        segment.localAudioURL ?? configuredParts.compactMap(\.localAudioURL).first
    }

    private func makeListeningTrackContext(
        logId: Int64,
        part: Int,
        targetURL: URL?,
        trackDurationSec: Double? = nil
    ) -> AudioTrackContext {
        AudioTrackContext(
            skill: "listening",
            entityType: "practice_log",
            entityId: logId,
            legacyLogId: logId,
            partIndex: part,
            barSurface: "listening_main_bar",
            trackKind: "listening_part",
            audioLocalPath: AudioTrackContext.normalizedAudioPath(from: targetURL),
            trackDurationSec: trackDurationSec
        )
    }

    private func syncPartSwitchContextAndLoad(
        part: Int,
        targetURL: URL?,
        currentPositionSec: Double,
        wasPlaying: Bool,
        emitTrackSwitch: Bool,
        trigger: String
    ) {
        if !isCustomTrackContext, let logId = activeLogId {
            let nextCtx = makeListeningTrackContext(logId: logId, part: part, targetURL: targetURL)
            telemetryTracker.setContext(
                nextCtx,
                currentPositionSec: currentPositionSec,
                wasPlaying: wasPlaying,
                endReason: "part_switch",
                emitTrackSwitch: emitTrackSwitch,
                trigger: trigger
            )
        }
        load(localURL: targetURL, part: part)
    }

    public func attachObservabilityRecorder(_ recorder: ObservabilityRecorder?) {
        telemetryTracker.attachRecorder(recorder)
    }

    public func setTrackContext(
        _ context: AudioTrackContext?,
        endReason: String = "track_switch",
        emitTrackSwitch: Bool = false,
        trigger: String = "track_switch"
    ) {
        isCustomTrackContext = context != nil
        activeLogId = context?.legacyLogId
        if let part = context?.partIndex { activePart = part }
        telemetryTracker.setContext(
            context,
            currentPositionSec: resolvedPlaybackPositionSeconds(),
            wasPlaying: isPlaying,
            endReason: endReason,
            emitTrackSwitch: emitTrackSwitch,
            trigger: trigger
        )
    }

    public func configure(parts: [AudioPartSegment], initialPart: Int? = nil, logId: Int64? = nil) {
        isCustomTrackContext = false
        let previousLogId = activeLogId
        activeLogId = logId
        let sorted = parts.sortedByKeyIfNeeded(\.part)
        if configuredParts != sorted { configuredParts = sorted }
        guard let chosen = initialPart.flatMap({ p in sorted.first { $0.part == p } })
            ?? sorted.first(where: { $0.part == activePart }) ?? sorted.first else {
            cleanup(endReason: "reconfigure_empty")
            return
        }
        let targetURL = targetAudioURL(for: chosen)
        if let logId {
            let switchedLog = previousLogId != nil && previousLogId != logId
            let ctx = makeListeningTrackContext(
                logId: logId,
                part: chosen.part,
                targetURL: targetURL,
                trackDurationSec: (loadedURL == targetURL ? duration.positiveFiniteDuration : nil)
            )
            telemetryTracker.setContext(
                ctx,
                currentPositionSec: resolvedPlaybackPositionSeconds(),
                wasPlaying: isPlaying,
                endReason: switchedLog ? "track_switch" : "reconfigure",
                emitTrackSwitch: switchedLog,
                trigger: "configure"
            )
        } else {
            telemetryTracker.setContext(
                nil,
                currentPositionSec: resolvedPlaybackPositionSeconds(),
                wasPlaying: isPlaying,
                endReason: "cleanup"
            )
        }
        load(localURL: targetURL, part: chosen.part)
    }

    func load(localURL: URL?, part: Int = 1) {
        if activePart != part { activePart = part }
        telemetryTracker.updatePartIndex(part)
        if !isCustomTrackContext {
            let normalizedPath = AudioTrackContext.normalizedAudioPath(from: localURL)
            if !normalizedPath.isEmpty { telemetryTracker.updateAudioLocalPath(normalizedPath) }
        } else if (telemetryTracker.context?.audioLocalPath.isEmpty ?? false), let localURL {
            telemetryTracker.updateAudioLocalPath(AudioTrackContext.normalizedAudioPath(from: localURL))
        }
        if let localURL, loadedURL == localURL, ((isReady && player != nil) || isLoading), loadErrorMessage == nil { return }

        teardownPlayer(endReason: "track_switch")
        loadStartNs = RuntimePerfSampler.monotonicUptimeNanoseconds()
        resetPlaybackState(loadedURL: localURL, isLoading: true, errorMessage: nil)
        let expectedGeneration = engine.playerGeneration
        engine.startPreparePlayer(
            for: localURL,
            isStillCurrent: { [weak self] in
                guard let self else { return false }
                return self.engine.playerGeneration == expectedGeneration && self.loadedURL == localURL
            },
            onComplete: { [weak self] result in
                guard let self, self.engine.playerGeneration == expectedGeneration, self.loadedURL == localURL else { return }
                switch result {
                case .invalid(let validation):
                    self.handleValidationFailure(validation, for: localURL)
                case .ready(let session):
                    let url = session.asset.url
                    self.attachObservers(to: session.player, item: session.item, generation: session.generation)
                    self.engine.startDurationValidation(
                        for: session, isStillCurrent: { [weak self] in self?.loadedURL == url },
                        onDurationLoaded: { [weak self] dur in
                            self?.duration = dur
                            self?.telemetryTracker.updateDuration(dur)
                        },
                        onUnplayable: { [weak self] msg in
                            guard let self else { return }
                            let pos = self.resolvedPlaybackPositionSeconds()
                            let wasPlaying = self.isPlaying
                            self.loadStartNs = nil
                            self.markFailed(msg)
                            self.telemetryTracker.recordLoadError(
                                code: "audio_unplayable", message: "\(msg) (\(url.lastPathComponent))",
                                at: pos, wasPlaying: wasPlaying
                            )
                            self.onAudioError?("audio_unplayable", "\(msg) (\(url.lastPathComponent))")
                        },
                        onDecodeError: { [weak self] msg in
                            guard let self, !self.isReady && self.loadErrorMessage == nil else { return }
                            self.loadStartNs = nil
                            self.isLoading = false
                            self.loadErrorMessage = msg
                        },
                        onDecodeFailureDetail: { [weak self] detail, _ in
                            guard let self else { return }
                            self.telemetryTracker.recordLoadError(
                                code: "audio_decode_failed", message: "\(url.lastPathComponent): \(detail)",
                                at: self.resolvedPlaybackPositionSeconds(), wasPlaying: self.isPlaying
                            )
                            self.onAudioError?("audio_decode_failed", "\(url.lastPathComponent): \(detail)")
                        }
                    )
                }
            }
        )
    }

    private func handleValidationFailure(_ validation: LocalAudioFileValidation, for localURL: URL?) {
        switch validation {
        case .valid:
            break
        case .missing:
            if let msg = missingFileErrorMessage {
                let name = localURL?.lastPathComponent ?? "nil"
                ObsLog.ui.warning("Local audio file missing (\(name, privacy: .public)): \(msg, privacy: .public)")
                telemetryTracker.recordLoadError(
                    code: "audio_file_missing", message: "\(msg) (\(name))",
                    at: resolvedPlaybackPositionSeconds(), wasPlaying: isPlaying
                )
                onAudioError?("audio_file_missing", "\(msg) (\(name))")
            }
            failLoad(loadedURL: missingFileErrorMessage != nil ? localURL : nil, errorMessage: missingFileErrorMessage)
        case .emptyOrDirectory(let message):
            let name = localURL?.lastPathComponent ?? "nil"
            ObsLog.ui.error("Local audio file empty/dir (\(name, privacy: .public)): \(message, privacy: .public)")
            telemetryTracker.recordLoadError(
                code: "audio_file_empty", message: "\(message) (\(name))",
                at: resolvedPlaybackPositionSeconds(), wasPlaying: isPlaying
            )
            onAudioError?("audio_file_empty", "\(message) (\(name))")
            failLoad(loadedURL: localURL, errorMessage: message)
        case .unreadable(let message):
            let name = localURL?.lastPathComponent ?? "nil"
            ObsLog.ui.error("Local audio file unreadable (\(name, privacy: .public)): \(message, privacy: .public)")
            telemetryTracker.recordLoadError(
                code: "audio_file_unreadable", message: "\(message) (\(name))",
                at: resolvedPlaybackPositionSeconds(), wasPlaying: isPlaying
            )
            onAudioError?("audio_file_unreadable", "\(message) (\(name))")
            failLoad(loadedURL: localURL, errorMessage: message)
        }
    }

    private func failLoad(loadedURL: URL?, errorMessage: String?) {
        loadStartNs = nil
        teardownPlayer(endReason: "error")
        resetPlaybackState(loadedURL: loadedURL, errorMessage: errorMessage)
    }

    public func selectPart(_ part: Int, autoPlay: Bool = false, trigger: String = "tab") {
        let fromPos = resolvedPlaybackPositionSeconds()
        let wasPlaying = isPlaying
        let previousPart = activePart
        activePart = part
        if previousPart != part {
            telemetryTracker.flushSpan(endSec: fromPos, endReason: "part_switch")
            onPartSwitched?(previousPart, part, trigger)
        }
        guard let segment = configuredParts.first(where: { $0.part == part }) else {
            telemetryTracker.updatePartIndex(part)
            return
        }
        let targetURL = targetAudioURL(for: segment)
        let isSameFile = targetURL != nil && targetURL == loadedURL && ((isReady && player != nil) || isLoading) && loadErrorMessage == nil
        if !isSameFile {
            syncPartSwitchContextAndLoad(
                part: part,
                targetURL: targetURL,
                currentPositionSec: fromPos,
                wasPlaying: wasPlaying,
                emitTrackSwitch: previousPart != part,
                trigger: trigger
            )
        } else {
            telemetryTracker.updatePartIndex(part)
        }
        if let start = segment.startSec, start.isFinite, (isSameFile || start > 0) {
            seek(to: start, autoPlay: autoPlay, trigger: trigger)
        } else if autoPlay {
            play(trigger: trigger)
        }
    }

    func play(trigger: String = ObsAudioTrigger.playButton.rawValue) {
        if isLoading && !isReady {
            pendingPlayAfterReady = true
            pendingPlayTrigger = trigger
            return
        }
        guard isReady, let player else { return }
        let fromPos = resolvedPlaybackPositionSeconds()
        if duration > 0 && fromPos >= duration - 0.15 {
            telemetryTracker.flushSpan(endSec: duration, endReason: "replay_from_end")
            player.seek(to: .zero, toleranceBefore: .zero, toleranceAfter: .zero)
            setCurrentTime(0)
            syncActivePartForCurrentTime(0, fromPlaybackTick: false)
            player.playImmediately(atRate: playbackRate)
            isPlaying = true
            telemetryTracker.recordPlayStarted(
                fromSec: fromPos, toSec: 0, playbackRate: playbackRate,
                trigger: trigger, actionOverride: .replayFromEnd
            )
            return
        }
        player.playImmediately(atRate: playbackRate)
        isPlaying = true
        telemetryTracker.recordPlayStarted(
            fromSec: fromPos, toSec: fromPos, playbackRate: playbackRate, trigger: trigger
        )
    }

    func pause(trigger: String = ObsAudioTrigger.playButton.rawValue, endReason: String = "pause") {
        let wasPlaying = isPlaying
        let pos = resolvedPlaybackPositionSeconds()
        nextSpanEndReason = endReason
        flushActiveSpan()
        if telemetryTracker.isScrubActive {
            telemetryTracker.recordScrubCancel(at: pos, wasPlaying: wasPlaying)
        }
        engine.cancelPendingScrub()
        engine.cancelPendingSeek()
        pendingPlayAfterReady = false
        pendingSeekAfterReady = nil
        player?.pause()
        isPlaying = false
        if wasPlaying {
            telemetryTracker.recordPause(at: pos, wasPlaying: wasPlaying, trigger: trigger, endReason: endReason)
        }
    }

    func togglePlayPause(trigger: String = ObsAudioTrigger.playButton.rawValue) {
        if isPlaying { pause(trigger: trigger, endReason: "pause") } else { play(trigger: trigger) }
    }

    func beginScrub(at seconds: Double? = nil) {
        guard isReady, player != nil else { return }
        let startSec = seconds.flatMap { $0.isFinite ? clamped($0) : nil } ?? resolvedPlaybackPositionSeconds()
        telemetryTracker.recordScrubStart(at: startSec, wasPlaying: isPlaying, trigger: "scrubber")
    }

    func scrubPreview(to seconds: Double) {
        guard isReady, seconds.isFinite, player != nil else { return }
        if engine.pendingScrubTargetSeconds == nil {
            nextSpanEndReason = "scrub"
            flushActiveSpan()
            if !telemetryTracker.isScrubActive {
                telemetryTracker.recordScrubStart(at: resolvedPlaybackPositionSeconds(), wasPlaying: isPlaying, trigger: "scrubber")
            }
        }
        let clamped = clamped(seconds)
        setCurrentTime(clamped)
        syncActivePartForCurrentTime(clamped, fromPlaybackTick: false)
        engine.scheduleThrottledScrubSeek(to: clamped, toleranceSeconds: 0.15)
    }

    func commitScrub(to seconds: Double, trigger: String = "scrubber") {
        let fromPos = resolvedPlaybackPositionSeconds()
        let wasPlaying = isPlaying
        engine.cancelPendingScrub()
        guard seconds.isFinite else { return }
        let target = clamped(seconds)
        telemetryTracker.recordScrubCommit(fromSec: fromPos, toSec: target, wasPlaying: wasPlaying, trigger: trigger)
        seek(to: target, autoPlay: nil, trigger: "scrub", emitSeekEvent: false)
    }

    func cancelPendingScrub(recordEvent: Bool = true) {
        if recordEvent {
            telemetryTracker.recordScrubCancel(
                at: resolvedPlaybackPositionSeconds(),
                wasPlaying: isPlaying,
                reopenSpanIfPlaying: isPlaying,
                playbackRate: playbackRate
            )
        }
        engine.cancelPendingScrub()
    }

    func seek(
        to seconds: Double,
        autoPlay: Bool? = nil,
        trigger: String = ObsAudioTrigger.seek.rawValue,
        emitSeekEvent: Bool = true,
        eventAction: ObsAudioEventAction = .seek,
        eventMeta: [String: String]? = nil
    ) {
        let fromPos = engine.isSeeking ? currentTime : resolvedPlaybackPositionSeconds()
        let wasPlaying = isPlaying
        nextSpanEndReason = eventAction == .seek ? trigger : eventAction.rawValue
        flushActiveSpan()
        engine.cancelPendingScrub()
        guard seconds.isFinite else { return }
        let targetForEvent = isReady ? clamped(seconds) : max(0, seconds)
        if emitSeekEvent {
            telemetryTracker.recordSeek(
                fromSec: fromPos, toSec: targetForEvent, wasPlaying: wasPlaying,
                trigger: trigger, action: eventAction, meta: eventMeta
            )
        }
        if isLoading && !isReady {
            let safe = max(0, seconds)
            pendingSeekAfterReady = (safe, autoPlay, trigger, false)
            setCurrentTime(safe)
            syncActivePartForCurrentTime(safe, fromPlaybackTick: false)
            return
        }
        guard isReady, player != nil else { return }
        let clamped = clamped(seconds)
        setCurrentTime(clamped)
        syncActivePartForCurrentTime(clamped, fromPlaybackTick: false)
        engine.performExactSeek(to: clamped) { [weak self] in
            guard let self else { return }
            if let autoPlay {
                if autoPlay {
                    if wasPlaying {
                        self.player?.playImmediately(atRate: self.playbackRate)
                        self.isPlaying = true
                        self.openActiveSpan(at: clamped, trigger: trigger)
                    } else {
                        self.play(trigger: trigger)
                    }
                } else {
                    self.pause(trigger: trigger, endReason: "seek")
                }
            } else if self.isPlaying {
                self.player?.rate = self.playbackRate
                self.openActiveSpan(at: clamped, trigger: trigger)
            }
        }
    }

    func skip(by delta: Double, trigger: String = "skip") {
        guard delta.isFinite else { return }
        let fromPos = engine.isSeeking ? currentTime : resolvedPlaybackPositionSeconds()
        let wasPlaying = isPlaying
        let target = clamped(fromPos + delta)
        let actionRaw = delta < 0 ? ObsAudioEventAction.skipBackward.rawValue : ObsAudioEventAction.skipForward.rawValue
        telemetryTracker.recordSkip(
            fromSec: fromPos, toSec: target, requestedDelta: delta,
            wasPlaying: wasPlaying, trigger: trigger
        )
        seek(to: target, autoPlay: nil, trigger: actionRaw, emitSeekEvent: false)
    }

    public func playFrom(
        part: Int,
        seconds: Double,
        leadIn: Double = 3.0,
        trigger: String = ObsAudioTrigger.replay.rawValue,
        markerQNum: Int? = nil
    ) {
        guard seconds.isFinite else { return }
        let fromPos = resolvedPlaybackPositionSeconds()
        let wasPlaying = isPlaying
        let previousPart = activePart
        if let segment = configuredParts.first(where: { $0.part == part }),
           let targetURL = targetAudioURL(for: segment), targetURL != loadedURL || loadErrorMessage != nil {
            syncPartSwitchContextAndLoad(
                part: part,
                targetURL: targetURL,
                currentPositionSec: fromPos,
                wasPlaying: wasPlaying,
                emitTrackSwitch: previousPart != part,
                trigger: trigger
            )
        } else {
            activePart = part
            telemetryTracker.updatePartIndex(part)
        }
        if previousPart != part { onPartSwitched?(previousPart, part, trigger == "marker_tick" ? "marker" : "question") }
        let targetSec = max(0, seconds - (leadIn.isFinite ? max(0, leadIn) : 3.0))
        let eventAction: ObsAudioEventAction = trigger == "marker_tick" ? .markerClick : .seek
        var meta: [String: String] = ["part": "\(part)"]
        if let markerQNum { meta["q_num"] = "\(markerQNum)" }
        seek(
            to: targetSec, autoPlay: true, trigger: trigger,
            emitSeekEvent: true, eventAction: eventAction, eventMeta: meta
        )
    }

    func flushActiveSpanForResignActive() {
        telemetryTracker.flushForLifecycle(
            at: resolvedPlaybackPositionSeconds(),
            isStillPlaying: isPlaying,
            playbackRate: playbackRate,
            endReason: "resign_active"
        )
    }

    func flushActiveSpanForTermination() {
        telemetryTracker.flushForLifecycle(
            at: resolvedPlaybackPositionSeconds(),
            isStillPlaying: false,
            playbackRate: playbackRate,
            endReason: "app_terminate"
        )
    }

    func setPlaybackRate(_ rate: Float, trigger: String = "speed_menu", suppressTelemetry: Bool = false) {
        pendingRateChangeTrigger = trigger
        suppressNextRateTelemetry = suppressTelemetry
        playbackRate = LocalAudioPlaybackEngine.closestRate(rate, in: allowedRates)
    }

    func retryLoad(trigger: String = "retry_button") {
        let targetURL = configuredParts.first(where: { $0.part == activePart }).flatMap(targetAudioURL(for:)) ?? loadedURL
        guard targetURL != nil else { return }
        let prevError = loadErrorMessage ?? "audio_retry"
        telemetryTracker.recordRetry(at: resolvedPlaybackPositionSeconds(), previousError: prevError, trigger: trigger)
        onAudioRetry?(prevError)
        load(localURL: targetURL, part: activePart)
    }

    public func cleanup(endReason: String = "view_disappear", emitStopIfPlaying: Bool = true) {
        let pos = resolvedPlaybackPositionSeconds()
        let wasPlaying = isPlaying
        teardownPlayer(endReason: endReason, emitStopIfPlaying: emitStopIfPlaying && wasPlaying)
        telemetryTracker.reset(endSec: pos, endReason: endReason)
        activeLogId = nil
        isCustomTrackContext = false
        loadStartNs = nil
        configuredParts = []
        resetPlaybackState(loadedURL: nil, errorMessage: nil)
    }

    private func resetPlaybackState(loadedURL: URL?, isLoading: Bool = false, errorMessage: String?) {
        self.loadedURL = loadedURL
        duration = 0
        setCurrentTime(0)
        markFailed(errorMessage, isLoading: isLoading)
    }

    private func markFailed(_ message: String?, isLoading: Bool = false) {
        self.isLoading = isLoading
        isReady = false
        isPlaying = false
        pendingSeekAfterReady = nil
        pendingPlayAfterReady = false
        loadErrorMessage = message
    }

    private func setCurrentTime(_ seconds: Double, forceNotify: Bool = true) {
        let safe = LocalAudioPlaybackEngine.finiteNonNegative(seconds)
        let timeDeltaChanged = engine.updateClocks(safe)
        if forceNotify || timeDeltaChanged { onCurrentTimeChanged?(safe) }
    }

    private func attachObservers(to player: AVPlayer, item: AVPlayerItem, generation: UInt64) {
        engine.observeStatus(
            of: item,
            generation: generation,
            onReady: { [weak self] in
                guard let self else { return }
                self.isLoading = false
                self.loadErrorMessage = nil
                if let startNs = self.loadStartNs {
                    self.loadStartNs = nil
                    let endNs = RuntimePerfSampler.monotonicUptimeNanoseconds()
                    let loadMs = Double(endNs >= startNs ? (endNs - startNs) : 0) / 1_000_000.0
                    if let url = self.loadedURL { self.onAudioLoaded?(loadMs, url) }
                }
                if !self.isReady { self.isReady = true }
                if self.duration <= 0, let dur = self.engine.resolveItemDuration() {
                    self.duration = dur
                    self.telemetryTracker.updateDuration(dur)
                }
                if let pendingSeek = self.pendingSeekAfterReady {
                    self.pendingSeekAfterReady = nil
                    self.pendingPlayAfterReady = false
                    self.seek(
                        to: pendingSeek.seconds, autoPlay: pendingSeek.autoPlay,
                        trigger: pendingSeek.trigger, emitSeekEvent: pendingSeek.emitSeekEvent
                    )
                } else if self.pendingPlayAfterReady {
                    let trigger = self.pendingPlayTrigger
                    self.pendingPlayAfterReady = false
                    self.play(trigger: trigger)
                }
            },
            onFailed: { [weak self] errorMessage in
                guard let self else { return }
                let pos = self.resolvedPlaybackPositionSeconds()
                let wasPlaying = self.isPlaying
                self.loadStartNs = nil
                self.flushActiveSpan(endSec: pos, endReason: "error")
                self.markFailed(errorMessage)
                let sanitized = ObsSanitizer.sanitizeText(errorMessage, maxLength: 256)
                ObsLog.ui.error("AVPlayerItem failed: \(sanitized, privacy: .public)")
                self.telemetryTracker.recordLoadError(
                    code: "player_item_failed", message: sanitized, at: pos, wasPlaying: wasPlaying
                )
                self.onAudioError?("player_item_failed", sanitized)
            }
        )

        let observedPlayer = player
        cleanupBox.timeObserverToken = player.addPeriodicTimeObserver(
            forInterval: LocalAudioPlaybackEngine.periodicObserverInterval, queue: .main
        ) { [weak self, weak observedPlayer] time in
            let secs = CMTimeGetSeconds(time)
            guard secs.isFinite else { return }
            MainActor.assumeIsolated {
                guard let self, self.engine.playerGeneration == generation,
                      let observedPlayer, self.player === observedPlayer, !self.engine.isSeeking
                else { return }
                self.setCurrentTime(max(0, secs), forceNotify: false)
                if self.isPlaying { self.telemetryTracker.notePlaybackProgress(self.currentTime) }
                if self.duration <= 0, let dur = self.engine.resolveItemDuration(from: observedPlayer) {
                    self.duration = dur
                    self.telemetryTracker.updateDuration(dur)
                }
                self.syncActivePartForCurrentTime(self.currentTime, fromPlaybackTick: true)
            }
        }

        engine.observePlaybackNotifications(
            for: item,
            generation: generation,
            onDidPlayToEnd: { [weak self] in
                guard let self else { return }
                let endSec = self.duration > 0 ? self.duration : self.resolvedPlaybackPositionSeconds()
                self.telemetryTracker.recordComplete(at: endSec, trigger: "playback_end")
                self.isPlaying = false
                if self.duration > 0 { self.setCurrentTime(self.duration) }
            },
            onFailedToPlayToEnd: { [weak self] errorMessage in
                guard let self else { return }
                let pos = self.resolvedPlaybackPositionSeconds()
                let wasPlaying = self.isPlaying
                self.flushActiveSpan(endSec: pos, endReason: "error")
                self.isPlaying = false
                self.loadErrorMessage = errorMessage
                let sanitized = ObsSanitizer.sanitizeText(errorMessage, maxLength: 256)
                ObsLog.ui.error("AVPlayerItem failed to play to end: \(sanitized, privacy: .public)")
                self.telemetryTracker.recordLoadError(
                    code: "failed_to_play_to_end", message: sanitized, at: pos, wasPlaying: wasPlaying
                )
                self.onAudioError?("failed_to_play_to_end", sanitized)
            }
        )
    }

    private func resolvedPlaybackPositionSeconds() -> Double { engine.resolvedPlaybackPositionSeconds(duration: duration) }
    private func clamped(_ seconds: Double) -> Double { engine.clampTime(seconds, duration: duration) }

    private func openActiveSpan(at startSec: Double, trigger: String) {
        telemetryTracker.reopenSpanAfterTransition(at: clamped(startSec), playbackRate: playbackRate, trigger: trigger)
    }

    private func flushActiveSpan() {
        let reason = nextSpanEndReason
        nextSpanEndReason = "pause"
        flushActiveSpan(endSec: nil, endReason: reason)
    }

    private func flushActiveSpan(endSec explicitEnd: Double? = nil, endReason: String = "flush") {
        let resolvedEnd = explicitEnd ?? resolvedPlaybackPositionSeconds()
        telemetryTracker.flushSpan(endSec: resolvedEnd, endReason: endReason)
    }

    private func teardownPlayer(endReason: String = "track_switch", emitStopIfPlaying: Bool = false) {
        let pos = resolvedPlaybackPositionSeconds()
        nextSpanEndReason = endReason
        flushActiveSpan()
        if emitStopIfPlaying {
            telemetryTracker.recordStop(at: pos, wasPlaying: true, trigger: "lifecycle", endReason: endReason)
        }
        pendingSeekAfterReady = nil
        pendingPlayAfterReady = false
        engine.resetGenerationsAndTasks()
        engine.clearPlayerReference()
        cleanupBox.cleanupOnMain()
    }

    private func syncActivePartForCurrentTime(_ seconds: Double, fromPlaybackTick: Bool) {
        guard usesCombinedSingleFile, seconds.isFinite, !cachedTimedParts.isEmpty else { return }
        var resolved = cachedTimedParts[0].0
        for (part, start) in cachedTimedParts where seconds + 0.15 >= start { resolved = part }
        guard activePart != resolved else { return }
        let previousPart = activePart
        if fromPlaybackTick && isPlaying && telemetryTracker.hasActiveSpan {
            flushActiveSpan(endSec: seconds, endReason: "part_boundary")
            activePart = resolved
            telemetryTracker.updatePartIndex(resolved)
            openActiveSpan(at: seconds, trigger: "part_boundary")
        } else {
            activePart = resolved
            telemetryTracker.updatePartIndex(resolved)
        }
        if fromPlaybackTick { onPartSwitched?(previousPart, resolved, "playback_boundary") }
    }
}

struct ListeningAudioPlayerView: View {
    let controller: ListeningAudioController
    var parts: [AudioPartSegment] = []
    var markers: [AudioQuestionMarker] = []
    var onSelectPart: ((Int) -> Void)? = nil
    var onSelectMarker: ((AudioQuestionMarker) -> Void)? = nil
    @Environment(\.observabilityRecorder) private var observabilityRecorder

    private var scrubberDividers: [AudioScrubberDivider] {
        guard controller.usesCombinedSingleFile else { return [] }
        return parts.compactMap { seg in
            seg.startSec.flatMap { $0.isFinite ? AudioScrubberDivider(id: "part-\(seg.part)", seconds: $0) : nil }
        }
    }

    private var partSelectionBinding: Binding<AudioPartSegment> {
        Binding(
            get: {
                parts.first { $0.part == controller.activePart } ?? parts.first ?? AudioPartSegment(part: 1, title: "Part 1")
            },
            set: { selected in
                controller.selectPart(selected.part, autoPlay: controller.isPlaying, trigger: "tab")
                onSelectPart?(selected.part)
            }
        )
    }

    var body: some View {
        let ready = controller.isReady
        let currentMarkers = (controller.usesCombinedSingleFile || parts.count <= 1)
            ? markers : markers.filter { $0.part == controller.activePart }
        let scrubberMarkers = currentMarkers.map {
            AudioScrubberMarker(
                id: $0.id, seconds: $0.startSec,
                tooltip: "Q\($0.qNum) \(AudioPlayerFormatting.formatTime($0.startSec))",
                accessibilityLabel: "跳转到 Q\($0.qNum)"
            )
        }
        AudioPlayerBar(
            timeState: controller.timeState, wholeSecondState: controller.wholeSecondState,
            isActiveTrack: true, isPlaying: controller.isPlaying, isLoading: controller.isLoading,
            isPlayEnabled: ready, isScrubEnabled: ready, isSkipEnabled: ready,
            isSpeedMenuEnabled: ready, isTimeHighlighted: ready, duration: controller.duration,
            playbackRate: controller.playbackRate, supportedRates: ListeningAudioController.supportedRates,
            errorMessage: controller.loadErrorMessage, secondaryControls: .intentRevealed,
            accessibilityLabel: "听力音频", playLabel: "播放", pauseLabel: "暂停",
            playTooltip: "播放", pauseTooltip: "暂停",
            skipBackwardTooltip: "快退 5 秒", skipForwardTooltip: "快进 5 秒",
            speedMenuDebugId: "listening-speed-menu", dividers: scrubberDividers, markers: scrubberMarkers,
            onTogglePlayPause: { controller.togglePlayPause() }, onSkip: { controller.skip(by: $0, trigger: "skip") },
            onSelectPlaybackRate: { controller.setPlaybackRate($0, trigger: "speed_menu") },
            onScrubStart: { controller.beginScrub(at: $0) },
            onScrubPreview: { controller.scrubPreview(to: $0) },
            onCommitScrub: { controller.commitScrub(to: $0) }, onCancelScrub: { controller.cancelPendingScrub() },
            onScrubCancel: { _ in controller.cancelPendingScrub(recordEvent: true) },
            onSelectMarker: { scrubberMarker in
                guard let marker = currentMarkers.first(where: { $0.id == scrubberMarker.id }) else { return }
                controller.playFrom(
                    part: marker.part, seconds: marker.startSec, leadIn: 3.0,
                    trigger: "marker_tick", markerQNum: marker.qNum
                )
                onSelectMarker?(marker)
            },
            onRetry: { controller.retryLoad() }
        ) {
            if parts.count > 1 { FlatTabs(items: parts, selection: partSelectionBinding, title: { "P\($0.part)" }) }
        }
        .padding(.top, DS.Space.splitInset).padding(.horizontal, DS.Space.splitInset)
        .padding(.bottom, DS.Space.s4).background(DS.Color.canvas)
        .onAppear { controller.attachObservabilityRecorder(observabilityRecorder) }
        .onDisappear { controller.cleanup(endReason: "view_disappear") }
    }
}
