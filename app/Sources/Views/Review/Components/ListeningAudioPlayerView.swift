import AVFoundation
import Combine
import Foundation
import IELTSData
import SwiftUI

public struct AudioPartSegment: Identifiable, Hashable, Equatable, Sendable {
    public var id: Int { part }
    public let part: Int
    public let title: String
    public var startSec: Double? = nil
    public var localAudioURL: URL? = nil
}

public struct AudioQuestionMarker: Identifiable, Equatable, Sendable {
    public var id: String {
        let safeTenths = startSec.isFinite ? Int((min(max(startSec, 0), 86_400) * 10).rounded()) : -1
        return "\(part)-\(qNum)-\(safeTenths)"
    }

    public let qNum: Int
    public let part: Int
    public let startSec: Double
    public let isWrong: Bool

    init(qNum: Int, part: Int, startSec: Double, isWrong: Bool) {
        self.qNum = qNum
        self.part = part
        self.startSec = startSec.isFinite ? max(0, startSec) : 0
        self.isWrong = isWrong
    }
}

public typealias ListeningAudioTimeState = AudioPlaybackTimeState
typealias ListeningAudioWholeSecondState = AudioPlaybackWholeSecondState

@MainActor
public final class ListeningAudioController: ObservableObject {
    public static let supportedRates: [Float] = [0.75, 1.0, 1.25, 1.5]
    private let allowedRates: [Float]
    private let rateDefaultsKey: String
    private let missingFileErrorMessage: String?

    private let engine = LocalAudioPlaybackEngine()

    public var timeState: ListeningAudioTimeState { engine.timeState }
    var wholeSecondState: ListeningAudioWholeSecondState { engine.wholeSecondState }
    public var currentTime: Double { engine.currentTime }
    public var onCurrentTimeChanged: ((Double) -> Void)?
    public var onAudioPlaySpanCompleted: ((ObsAudioPlaySpanDraft) -> Void)?
    public var onPartSwitched: ((_ fromPart: Int, _ toPart: Int, _ trigger: String) -> Void)?

    @Published public private(set) var duration: Double = 0
    @Published public private(set) var isPlaying = false
    @Published public private(set) var isReady = false
    @Published public private(set) var isLoading = false
    @Published public private(set) var loadErrorMessage: String?
    @Published public private(set) var activePart = 1
    @Published public private(set) var loadedURL: URL?
    @Published public var playbackRate: Float {
        didSet {
            let normalized = LocalAudioPlaybackEngine.closestRate(playbackRate, in: allowedRates)
            if !playbackRate.isFinite || abs(normalized - playbackRate) > 0.001 {
                playbackRate = normalized
                return
            }
            let rateChanged = abs(normalized - lastAppliedRate) > 0.001
            lastAppliedRate = normalized
            LocalAudioPlaybackEngine.persistRate(normalized, defaultsKey: rateDefaultsKey)
            guard isPlaying else { return }
            if rateChanged {
                let splitPos = resolvedPlaybackPositionSeconds()
                flushActiveSpan(endSec: splitPos)
                player?.rate = normalized
                openActiveSpan(at: splitPos, trigger: "rate_change")
            } else {
                player?.rate = normalized
            }
        }
    }

    private struct ActiveAudioSpan {
        let logId: Int64
        let partIndex: Int
        let startSec: Double
        let playbackRate: Double
        let trigger: String
    }

    private var player: AVPlayer? { engine.player }
    private var cleanupBox: LocalAudioPlayerCleanupBox { engine.cleanupBox }
    private var activeLogId: Int64?
    private var activeSpan: ActiveAudioSpan?
    private var pendingPlayTrigger = ObsAudioTrigger.playButton.rawValue
    private var lastAppliedRate: Float = 1.0
    public private(set) var configuredParts: [AudioPartSegment] = [] {
        didSet {
            cachedUsesCombinedSingleFile = configuredParts.count > 1 && Set(configuredParts.compactMap(\.localAudioURL)).count <= 1
            cachedTimedParts = configuredParts.compactMap { seg in
                seg.startSec.flatMap { $0.isFinite ? (seg.part, $0) : nil }
            }
        }
    }
    private var cachedUsesCombinedSingleFile = false
    private var cachedTimedParts: [(Int, Double)] = []
    private var pendingSeekAfterReady: (seconds: Double, autoPlay: Bool?, trigger: String)?
    private var pendingPlayAfterReady = false

    public convenience init() {
        self.init(supportedRates: Self.supportedRates, rateDefaultsKey: "ielts.review.listeningPlaybackRate", missingFileError: nil)
    }

    init(supportedRates: [Float], rateDefaultsKey: String, missingFileError: String?) {
        allowedRates = supportedRates
        self.rateDefaultsKey = rateDefaultsKey
        missingFileErrorMessage = missingFileError
        let initialRate = LocalAudioPlaybackEngine.loadPersistedRate(defaultsKey: rateDefaultsKey, supportedRates: supportedRates)
        lastAppliedRate = initialRate
        playbackRate = initialRate
        let lifecycleToken = ObservabilityLifecycleBridge.shared.register(onTerminate: { [weak self] in
            self?.flushActiveSpanForTermination()
        })
        cleanupBox.onMainDeinit = { ObservabilityLifecycleBridge.shared.unregister(lifecycleToken) }
    }

    private func targetAudioURL(for segment: AudioPartSegment) -> URL? {
        segment.localAudioURL ?? configuredParts.compactMap(\.localAudioURL).first
    }

    public func configure(parts: [AudioPartSegment], initialPart: Int? = nil, logId: Int64? = nil) {
        if activeLogId != logId {
            flushActiveSpan()
            activeLogId = logId
        }
        let sorted = parts.sorted { $0.part < $1.part }
        if configuredParts != sorted { configuredParts = sorted }
        guard let chosen = initialPart.flatMap({ p in sorted.first { $0.part == p } })
            ?? sorted.first(where: { $0.part == activePart }) ?? sorted.first else {
            cleanup()
            return
        }
        load(localURL: targetAudioURL(for: chosen), part: chosen.part)
    }

    public func load(localURL: URL?, part: Int = 1) {
        if activePart != part { activePart = part }
        let url: URL
        switch LocalAudioPlaybackEngine.validateLocalFile(localURL) {
        case .valid(let validated): url = validated
        case .missing:
            teardownPlayer()
            resetPlaybackState(loadedURL: missingFileErrorMessage != nil ? localURL : nil, errorMessage: missingFileErrorMessage)
            return
        case .emptyOrDirectory(let message), .unreadable(let message):
            teardownPlayer()
            resetPlaybackState(loadedURL: localURL, errorMessage: message)
            return
        }
        if loadedURL == url, player != nil, (isReady || isLoading), loadErrorMessage == nil { return }

        teardownPlayer()
        let session = engine.preparePlayer(for: url)
        resetPlaybackState(loadedURL: url, isLoading: true, errorMessage: nil)
        attachObservers(to: session.player, item: session.item, generation: session.generation)
        engine.startDurationValidation(
            for: session, isStillCurrent: { [weak self] in self?.loadedURL == url },
            onDurationLoaded: { [weak self] in self?.duration = $0 },
            onUnplayable: { [weak self] msg in
                self?.flushActiveSpan(endSec: self?.resolvedPlaybackPositionSeconds())
                self?.markFailed(msg)
            },
            onDecodeError: { [weak self] msg in
                guard let self, !self.isReady && self.loadErrorMessage == nil else { return }
                self.isLoading = false
                self.loadErrorMessage = msg
            }
        )
    }

    public func selectPart(_ part: Int, autoPlay: Bool = false, trigger: String = "tab") {
        flushActiveSpan()
        let previousPart = activePart
        activePart = part
        guard let segment = configuredParts.first(where: { $0.part == part }) else {
            if previousPart != part { onPartSwitched?(previousPart, part, trigger) }
            return
        }
        let targetURL = targetAudioURL(for: segment)
        let isSameFile = targetURL != nil && targetURL == loadedURL && player != nil && loadErrorMessage == nil
        if previousPart != part { onPartSwitched?(previousPart, part, trigger) }
        if !isSameFile { load(localURL: targetURL, part: part) }
        if let start = segment.startSec, start.isFinite, (isSameFile || start > 0) {
            seek(to: start, autoPlay: autoPlay, trigger: trigger)
        } else if autoPlay {
            play(trigger: trigger)
        }
    }

    public func play(trigger: String = ObsAudioTrigger.playButton.rawValue) {
        if isLoading && !isReady && player != nil {
            pendingPlayAfterReady = true
            pendingPlayTrigger = trigger
            return
        }
        guard isReady, let player else { return }
        if duration > 0 && currentTime >= duration - 0.15 {
            flushActiveSpan(endSec: duration)
            player.seek(to: .zero, toleranceBefore: .zero, toleranceAfter: .zero)
            setCurrentTime(0)
            syncActivePartForCurrentTime(0, fromPlaybackTick: false)
        } else if activeSpan != nil {
            flushActiveSpan()
        }
        player.playImmediately(atRate: playbackRate)
        isPlaying = true
        openActiveSpan(at: currentTime, trigger: trigger)
    }

    public func pause() {
        flushActiveSpan()
        cancelPendingScrub()
        engine.cancelPendingSeek()
        pendingPlayAfterReady = false
        pendingSeekAfterReady = nil
        player?.pause()
        isPlaying = false
    }

    public func togglePlayPause(trigger: String = ObsAudioTrigger.playButton.rawValue) {
        if isPlaying { pause() } else { play(trigger: trigger) }
    }

    public func scrubPreview(to seconds: Double) {
        guard isReady, seconds.isFinite, player != nil else { return }
        if engine.pendingScrubTargetSeconds == nil { flushActiveSpan() }
        let clamped = engine.clampTime(seconds, duration: duration)
        setCurrentTime(clamped)
        syncActivePartForCurrentTime(clamped, fromPlaybackTick: false)
        engine.scheduleThrottledScrubSeek(to: clamped, toleranceSeconds: 0.15)
    }

    public func commitScrub(to seconds: Double) {
        cancelPendingScrub()
        seek(to: seconds, autoPlay: nil, trigger: "scrub")
    }

    public func cancelPendingScrub() { engine.cancelPendingScrub() }

    public func seek(to seconds: Double, autoPlay: Bool? = nil, trigger: String = ObsAudioTrigger.seek.rawValue) {
        flushActiveSpan()
        cancelPendingScrub()
        guard seconds.isFinite else { return }
        if isLoading && !isReady && player != nil {
            let safe = max(0, seconds)
            pendingSeekAfterReady = (safe, autoPlay, trigger)
            setCurrentTime(safe)
            syncActivePartForCurrentTime(safe, fromPlaybackTick: false)
            return
        }
        guard isReady, player != nil else { return }
        let clamped = engine.clampTime(seconds, duration: duration)
        setCurrentTime(clamped)
        syncActivePartForCurrentTime(clamped, fromPlaybackTick: false)
        engine.performExactSeek(to: clamped) { [weak self] in
            guard let self else { return }
            if let autoPlay { if autoPlay { self.play(trigger: trigger) } else { self.pause() } }
            else if self.isPlaying {
                self.player?.rate = self.playbackRate
                self.openActiveSpan(at: clamped, trigger: trigger)
            }
        }
    }

    public func skip(by delta: Double, trigger: String = "skip") {
        if delta.isFinite { seek(to: currentTime + delta, autoPlay: nil, trigger: trigger) }
    }

    public func playFrom(seconds: Double, leadIn: Double = 3.0, trigger: String = ObsAudioTrigger.replay.rawValue) {
        guard seconds.isFinite else { return }
        seek(to: max(0, seconds - (leadIn.isFinite ? max(0, leadIn) : 3.0)), autoPlay: true, trigger: trigger)
    }

    public func playFrom(part: Int, seconds: Double, leadIn: Double = 3.0, trigger: String = ObsAudioTrigger.replay.rawValue) {
        guard seconds.isFinite else { return }
        flushActiveSpan()
        let previousPart = activePart
        if let segment = configuredParts.first(where: { $0.part == part }),
           let targetURL = targetAudioURL(for: segment), targetURL != loadedURL || loadErrorMessage != nil {
            load(localURL: targetURL, part: part)
        } else {
            activePart = part
        }
        if previousPart != part { onPartSwitched?(previousPart, part, trigger == "marker_tick" ? "marker" : "question") }
        playFrom(seconds: seconds, leadIn: leadIn, trigger: trigger)
    }

    public func flushActiveSpanForTermination() { flushActiveSpan() }
    public func setPlaybackRate(_ rate: Float) { playbackRate = LocalAudioPlaybackEngine.closestRate(rate, in: allowedRates) }
    var usesCombinedSingleFile: Bool { cachedUsesCombinedSingleFile }

    public func cleanup() {
        teardownPlayer()
        activeLogId = nil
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
        let safe = seconds.isFinite ? max(0, seconds) : 0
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
                if !self.isReady { self.isReady = true }
                if self.duration <= 0, let dur = self.engine.resolveItemDuration() { self.duration = dur }
                if let pendingSeek = self.pendingSeekAfterReady {
                    self.pendingSeekAfterReady = nil
                    self.pendingPlayAfterReady = false
                    self.seek(to: pendingSeek.seconds, autoPlay: pendingSeek.autoPlay, trigger: pendingSeek.trigger)
                } else if self.pendingPlayAfterReady {
                    let trigger = self.pendingPlayTrigger
                    self.pendingPlayAfterReady = false
                    self.play(trigger: trigger)
                }
            },
            onFailed: { [weak self] errorMessage in
                guard let self else { return }
                self.flushActiveSpan(endSec: self.resolvedPlaybackPositionSeconds())
                self.markFailed(errorMessage)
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
                if self.duration <= 0, let dur = self.engine.resolveItemDuration(from: observedPlayer) { self.duration = dur }
                self.syncActivePartForCurrentTime(self.currentTime, fromPlaybackTick: true)
            }
        }

        engine.observePlaybackNotifications(
            for: item,
            generation: generation,
            onDidPlayToEnd: { [weak self] in
                guard let self else { return }
                let endSec = self.duration > 0 ? self.duration : self.resolvedPlaybackPositionSeconds()
                self.flushActiveSpan(endSec: endSec)
                self.isPlaying = false
                if self.duration > 0 { self.setCurrentTime(self.duration) }
            },
            onFailedToPlayToEnd: { [weak self] errorMessage in
                guard let self else { return }
                self.flushActiveSpan(endSec: self.resolvedPlaybackPositionSeconds())
                self.isPlaying = false
                self.loadErrorMessage = errorMessage
            }
        )
    }

    private func resolvedPlaybackPositionSeconds() -> Double { engine.resolvedPlaybackPositionSeconds(duration: duration) }

    private func clampToDuration(_ seconds: Double) -> Double {
        max(0, (duration > 0 && duration.isFinite) ? min(seconds, duration) : seconds)
    }

    private func openActiveSpan(at startSec: Double, trigger: String) {
        guard let logId = activeLogId, startSec.isFinite else {
            activeSpan = nil
            return
        }
        activeSpan = ActiveAudioSpan(
            logId: logId, partIndex: activePart, startSec: clampToDuration(startSec),
            playbackRate: Double(playbackRate), trigger: trigger
        )
    }

    private func flushActiveSpan(endSec explicitEnd: Double? = nil) {
        guard let span = activeSpan else { return }
        activeSpan = nil
        let resolvedEnd = explicitEnd ?? resolvedPlaybackPositionSeconds()
        guard resolvedEnd.isFinite else { return }
        let safeEnd = clampToDuration(resolvedEnd)
        guard safeEnd - span.startSec >= ObsAudioPlaySpanDraft.minimumPersistedDurationSec else { return }
        onAudioPlaySpanCompleted?(ObsAudioPlaySpanDraft(
            logId: span.logId, partIndex: span.partIndex, startSec: span.startSec,
            endSec: safeEnd, playbackRate: span.playbackRate, trigger: span.trigger
        ))
    }

    private func teardownPlayer() {
        flushActiveSpan()
        pendingSeekAfterReady = nil
        pendingPlayAfterReady = false
        engine.resetGenerationsAndTasks()
        cleanupBox.cleanupOnMain()
        engine.clearPlayerReference()
    }

    private func syncActivePartForCurrentTime(_ seconds: Double, fromPlaybackTick: Bool) {
        guard cachedUsesCombinedSingleFile, seconds.isFinite, !cachedTimedParts.isEmpty else { return }
        var resolved = cachedTimedParts[0].0
        for (part, start) in cachedTimedParts where seconds + 0.15 >= start { resolved = part }
        guard activePart != resolved else { return }
        let previousPart = activePart
        if fromPlaybackTick && isPlaying && activeSpan != nil {
            flushActiveSpan(endSec: seconds)
            activePart = resolved
            openActiveSpan(at: seconds, trigger: "part_boundary")
        } else {
            activePart = resolved
        }
        if fromPlaybackTick { onPartSwitched?(previousPart, resolved, "playback_boundary") }
    }
}

public struct ListeningAudioPlayerView: View {
    @ObservedObject public var controller: ListeningAudioController
    public var parts: [AudioPartSegment] = []
    public var markers: [AudioQuestionMarker] = []
    public var cleanupOnDisappear = true
    public var onSelectPart: ((Int) -> Void)? = nil
    public var onSelectMarker: ((AudioQuestionMarker) -> Void)? = nil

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

    public var body: some View {
        let visible = markers.filter { $0.isWrong && $0.startSec.isFinite && $0.startSec >= 0 }
        let currentMarkers = (controller.usesCombinedSingleFile || parts.count <= 1)
            ? visible : visible.filter { $0.part == controller.activePart }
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
            isPlayEnabled: controller.isReady, isScrubEnabled: controller.isReady,
            isSkipEnabled: controller.isReady, isSpeedMenuEnabled: controller.isReady,
            isTimeHighlighted: controller.isReady, duration: controller.duration,
            playbackRate: controller.playbackRate, supportedRates: ListeningAudioController.supportedRates,
            errorMessage: controller.loadErrorMessage, secondaryControls: .intentRevealed,
            accessibilityLabel: "听力音频", playLabel: "播放", pauseLabel: "暂停",
            playTooltip: "播放 Space", pauseTooltip: "暂停 Space",
            skipBackwardTooltip: "快退 5 秒 ⌥←", skipForwardTooltip: "快进 5 秒 ⌥→",
            speedMenuDebugId: "listening-speed-menu", dividers: scrubberDividers, markers: scrubberMarkers,
            onTogglePlayPause: { controller.togglePlayPause() }, onSkip: { controller.skip(by: $0, trigger: "skip") },
            onSelectPlaybackRate: { controller.setPlaybackRate($0) }, onScrubPreview: { controller.scrubPreview(to: $0) },
            onCommitScrub: { controller.commitScrub(to: $0) }, onCancelScrub: { controller.cancelPendingScrub() },
            onSelectMarker: { scrubberMarker in
                guard let marker = currentMarkers.first(where: { $0.id == scrubberMarker.id }) else { return }
                controller.playFrom(part: marker.part, seconds: marker.startSec, leadIn: 3.0, trigger: "marker_tick")
                onSelectMarker?(marker)
            }
        ) {
            if parts.count > 1 { FlatTabs(items: parts, selection: partSelectionBinding, title: { "P\($0.part)" }) }
        }
        .padding(.top, DS.Space.splitInset).padding(.horizontal, DS.Space.splitInset)
        .padding(.bottom, DS.Space.s4).background(DS.Color.canvas)
        .onDisappear { if cleanupOnDisappear { controller.cleanup() } else { controller.cancelPendingScrub() } }
    }
}
