import AVFoundation
import Combine
import IELTSData
import SwiftUI

struct AudioPartSegment: Identifiable, Hashable, Equatable, Sendable {
    var id: Int { part }
    let part: Int
    let title: String
    var startSec: Double? = nil
    var localAudioURL: URL? = nil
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

@MainActor
final class ListeningAudioController: ObservableObject {
    nonisolated static let supportedRates: [Float] = [0.75, 1.0, 1.25, 1.5]
    private let allowedRates: [Float]
    private let rateDefaultsKey: String
    private let missingFileErrorMessage: String?

    private let engine = LocalAudioPlaybackEngine()

    var timeState: AudioPlaybackTimeState { engine.timeState }
    var wholeSecondState: AudioPlaybackWholeSecondState { engine.wholeSecondState }
    var currentTime: Double { engine.currentTime }
    var onCurrentTimeChanged: ((Double) -> Void)?
    var onAudioPlaySpanCompleted: ((ObsAudioPlaySpanDraft) -> Void)?
    var onPartSwitched: ((_ fromPart: Int, _ toPart: Int, _ trigger: String) -> Void)?
    var onAudioError: ((_ code: String, _ message: String) -> Void)?
    var onAudioLoaded: ((_ loadMs: Double, _ url: URL) -> Void)?
    var onAudioRetry: ((_ previousError: String) -> Void)?

    @Published private(set) var duration: Double = 0
    @Published private(set) var isPlaying = false
    @Published private(set) var isReady = false
    @Published private(set) var isLoading = false
    @Published private(set) var loadErrorMessage: String?
    @Published private(set) var activePart = 1
    @Published private(set) var loadedURL: URL?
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
    private var spanTriggerPrefix: String?
    private var loadStartNs: UInt64?
    private var activeSpan: ActiveAudioSpan?
    private var pendingPlayTrigger = ObsAudioTrigger.playButton.rawValue
    private var lastAppliedRate: Float = 1.0
    private(set) var configuredParts: [AudioPartSegment] = [] {
        didSet {
            usesCombinedSingleFile = configuredParts.count > 1 && Set(configuredParts.compactMap(\.localAudioURL)).count <= 1
            cachedTimedParts = configuredParts.compactMap { seg in
                seg.startSec.flatMap { $0.isFinite ? (seg.part, $0) : nil }
            }
        }
    }
    private(set) var usesCombinedSingleFile = false
    private var cachedTimedParts: [(Int, Double)] = []
    private var pendingSeekAfterReady: (seconds: Double, autoPlay: Bool?, trigger: String)?
    private var pendingPlayAfterReady = false

    init(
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
        let lifecycleToken = ObservabilityLifecycleBridge.shared.register(onTerminate: { [weak self] in
            self?.flushActiveSpanForTermination()
        })
        cleanupBox.onMainDeinit = { ObservabilityLifecycleBridge.shared.unregister(lifecycleToken) }
    }

    private func targetAudioURL(for segment: AudioPartSegment) -> URL? {
        segment.localAudioURL ?? configuredParts.compactMap(\.localAudioURL).first
    }

    func setObservabilityContext(logId: Int64?, part: Int = 1, triggerPrefix: String? = nil) {
        if activeLogId != logId { flushActiveSpan() }
        activeLogId = logId
        activePart = part
        spanTriggerPrefix = triggerPrefix
    }

    func configure(parts: [AudioPartSegment], initialPart: Int? = nil, logId: Int64? = nil) {
        spanTriggerPrefix = nil
        if activeLogId != logId {
            flushActiveSpan()
            activeLogId = logId
        }
        let sorted = parts.sortedByKeyIfNeeded(\.part)
        if configuredParts != sorted { configuredParts = sorted }
        guard let chosen = initialPart.flatMap({ p in sorted.first { $0.part == p } })
            ?? sorted.first(where: { $0.part == activePart }) ?? sorted.first else {
            cleanup()
            return
        }
        load(localURL: targetAudioURL(for: chosen), part: chosen.part)
    }

    func load(localURL: URL?, part: Int = 1) {
        if activePart != part { activePart = part }
        let url: URL
        switch LocalAudioPlaybackEngine.validateLocalFile(localURL) {
        case .valid(let validated): url = validated
        case .missing:
            if let msg = missingFileErrorMessage {
                let name = localURL?.lastPathComponent ?? "nil"
                ObsLog.ui.warning("Local audio file missing (\(name, privacy: .public)): \(msg, privacy: .public)")
                onAudioError?("audio_file_missing", "\(msg) (\(name))")
            }
            return failLoad(loadedURL: missingFileErrorMessage != nil ? localURL : nil, errorMessage: missingFileErrorMessage)
        case .emptyOrDirectory(let message):
            let name = localURL?.lastPathComponent ?? "nil"
            ObsLog.ui.error("Local audio file empty/dir (\(name, privacy: .public)): \(message, privacy: .public)")
            onAudioError?("audio_file_empty", "\(message) (\(name))")
            return failLoad(loadedURL: localURL, errorMessage: message)
        case .unreadable(let message):
            let name = localURL?.lastPathComponent ?? "nil"
            ObsLog.ui.error("Local audio file unreadable (\(name, privacy: .public)): \(message, privacy: .public)")
            onAudioError?("audio_file_unreadable", "\(message) (\(name))")
            return failLoad(loadedURL: localURL, errorMessage: message)
        }
        if loadedURL == url, player != nil, (isReady || isLoading), loadErrorMessage == nil { return }

        teardownPlayer()
        loadStartNs = RuntimePerfSampler.monotonicUptimeNanoseconds()
        let session = engine.preparePlayer(for: url)
        resetPlaybackState(loadedURL: url, isLoading: true, errorMessage: nil)
        attachObservers(to: session.player, item: session.item, generation: session.generation)
        engine.startDurationValidation(
            for: session, isStillCurrent: { [weak self] in self?.loadedURL == url },
            onDurationLoaded: { [weak self] in self?.duration = $0 },
            onUnplayable: { [weak self] msg in
                self?.flushActiveSpan(endSec: self?.resolvedPlaybackPositionSeconds())
                self?.loadStartNs = nil
                self?.markFailed(msg)
                self?.onAudioError?("audio_unplayable", "\(msg) (\(url.lastPathComponent))")
            },
            onDecodeError: { [weak self] msg in
                guard let self, !self.isReady && self.loadErrorMessage == nil else { return }
                self.loadStartNs = nil
                self.isLoading = false
                self.loadErrorMessage = msg
            },
            onDecodeFailureDetail: { [weak self] detail, _ in
                self?.onAudioError?("audio_decode_failed", "\(url.lastPathComponent): \(detail)")
            }
        )
    }

    private func failLoad(loadedURL: URL?, errorMessage: String?) {
        teardownPlayer()
        resetPlaybackState(loadedURL: loadedURL, errorMessage: errorMessage)
    }

    func selectPart(_ part: Int, autoPlay: Bool = false, trigger: String = "tab") {
        flushActiveSpan()
        let previousPart = activePart
        activePart = part
        if previousPart != part { onPartSwitched?(previousPart, part, trigger) }
        guard let segment = configuredParts.first(where: { $0.part == part }) else { return }
        let targetURL = targetAudioURL(for: segment)
        let isSameFile = targetURL != nil && targetURL == loadedURL && player != nil && loadErrorMessage == nil
        if !isSameFile { load(localURL: targetURL, part: part) }
        if let start = segment.startSec, start.isFinite, (isSameFile || start > 0) {
            seek(to: start, autoPlay: autoPlay, trigger: trigger)
        } else if autoPlay {
            play(trigger: trigger)
        }
    }

    func play(trigger: String = ObsAudioTrigger.playButton.rawValue) {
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

    func pause() {
        flushActiveSpan()
        cancelPendingScrub()
        engine.cancelPendingSeek()
        pendingPlayAfterReady = false
        pendingSeekAfterReady = nil
        player?.pause()
        isPlaying = false
    }

    func togglePlayPause(trigger: String = ObsAudioTrigger.playButton.rawValue) {
        if isPlaying { pause() } else { play(trigger: trigger) }
    }

    func scrubPreview(to seconds: Double) {
        guard isReady, seconds.isFinite, player != nil else { return }
        if engine.pendingScrubTargetSeconds == nil { flushActiveSpan() }
        let clamped = clamped(seconds)
        setCurrentTime(clamped)
        syncActivePartForCurrentTime(clamped, fromPlaybackTick: false)
        engine.scheduleThrottledScrubSeek(to: clamped, toleranceSeconds: 0.15)
    }

    func commitScrub(to seconds: Double) {
        cancelPendingScrub()
        seek(to: seconds, autoPlay: nil, trigger: "scrub")
    }

    func cancelPendingScrub() { engine.cancelPendingScrub() }

    func seek(to seconds: Double, autoPlay: Bool? = nil, trigger: String = ObsAudioTrigger.seek.rawValue) {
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
        let clamped = clamped(seconds)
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

    func skip(by delta: Double, trigger: String = "skip") {
        if delta.isFinite { seek(to: currentTime + delta, autoPlay: nil, trigger: trigger) }
    }

    func playFrom(part: Int, seconds: Double, leadIn: Double = 3.0, trigger: String = ObsAudioTrigger.replay.rawValue) {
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
        seek(to: max(0, seconds - (leadIn.isFinite ? max(0, leadIn) : 3.0)), autoPlay: true, trigger: trigger)
    }

    func flushActiveSpanForTermination() { flushActiveSpan() }
    func setPlaybackRate(_ rate: Float) { playbackRate = LocalAudioPlaybackEngine.closestRate(rate, in: allowedRates) }

    func retryLoad() {
        let targetURL = configuredParts.first(where: { $0.part == activePart }).flatMap(targetAudioURL(for:)) ?? loadedURL
        guard targetURL != nil else { return }
        onAudioRetry?(loadErrorMessage ?? "audio_retry")
        load(localURL: targetURL, part: activePart)
    }

    func cleanup() {
        teardownPlayer()
        activeLogId = nil
        spanTriggerPrefix = nil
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
                self.loadStartNs = nil
                self.flushActiveSpan(endSec: self.resolvedPlaybackPositionSeconds())
                self.markFailed(errorMessage)
                let sanitized = ObsSanitizer.sanitizeText(errorMessage, maxLength: 256)
                ObsLog.ui.error("AVPlayerItem failed: \(sanitized, privacy: .public)")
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
                let sanitized = ObsSanitizer.sanitizeText(errorMessage, maxLength: 256)
                ObsLog.ui.error("AVPlayerItem failed to play to end: \(sanitized, privacy: .public)")
                self.onAudioError?("failed_to_play_to_end", sanitized)
            }
        )
    }

    private func resolvedPlaybackPositionSeconds() -> Double { engine.resolvedPlaybackPositionSeconds(duration: duration) }
    private func clamped(_ seconds: Double) -> Double { engine.clampTime(seconds, duration: duration) }

    private func openActiveSpan(at startSec: Double, trigger: String) {
        guard let logId = activeLogId, startSec.isFinite else {
            activeSpan = nil
            return
        }
        let resolvedTrigger = spanTriggerPrefix.map { "\($0)\(trigger)" } ?? trigger
        activeSpan = ActiveAudioSpan(
            logId: logId, partIndex: activePart, startSec: clamped(startSec),
            playbackRate: Double(playbackRate), trigger: resolvedTrigger
        )
    }

    private func flushActiveSpan(endSec explicitEnd: Double? = nil) {
        guard let span = activeSpan else { return }
        activeSpan = nil
        let resolvedEnd = explicitEnd ?? resolvedPlaybackPositionSeconds()
        guard resolvedEnd.isFinite else { return }
        let safeEnd = clamped(resolvedEnd)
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
        guard usesCombinedSingleFile, seconds.isFinite, !cachedTimedParts.isEmpty else { return }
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

struct ListeningAudioPlayerView: View {
    @ObservedObject var controller: ListeningAudioController
    var parts: [AudioPartSegment] = []
    var markers: [AudioQuestionMarker] = []
    var onSelectPart: ((Int) -> Void)? = nil
    var onSelectMarker: ((AudioQuestionMarker) -> Void)? = nil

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
            onSelectPlaybackRate: { controller.setPlaybackRate($0) }, onScrubPreview: { controller.scrubPreview(to: $0) },
            onCommitScrub: { controller.commitScrub(to: $0) }, onCancelScrub: { controller.cancelPendingScrub() },
            onSelectMarker: { scrubberMarker in
                guard let marker = currentMarkers.first(where: { $0.id == scrubberMarker.id }) else { return }
                controller.playFrom(part: marker.part, seconds: marker.startSec, leadIn: 3.0, trigger: "marker_tick")
                onSelectMarker?(marker)
            },
            onRetry: { controller.retryLoad() }
        ) {
            if parts.count > 1 { FlatTabs(items: parts, selection: partSelectionBinding, title: { "P\($0.part)" }) }
        }
        .padding(.top, DS.Space.splitInset).padding(.horizontal, DS.Space.splitInset)
        .padding(.bottom, DS.Space.s4).background(DS.Color.canvas)
        .onDisappear { controller.cleanup() }
    }
}
