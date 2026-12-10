import AVFoundation
import Foundation

public enum LocalAudioFileValidation: Equatable, Sendable {
    case valid(URL), missing
    case emptyOrDirectory(message: String)
    case unreadable(message: String)
}

public final class LocalAudioPlayerCleanupBox: @unchecked Sendable {
    public var player: AVPlayer?
    public var timeObserverToken: Any?
    var itemObservers: [NSObjectProtocol] = []
    var statusObservation: NSKeyValueObservation?
    public var onMainDeinit: (@MainActor @Sendable () -> Void)?

    public func cleanupOnMain() {
        statusObservation?.invalidate()
        statusObservation = nil
        if let token = timeObserverToken {
            player?.removeTimeObserver(token)
            timeObserverToken = nil
        }
        itemObservers.forEach(NotificationCenter.default.removeObserver)
        itemObservers.removeAll()
        player?.pause()
        player?.replaceCurrentItem(with: nil)
        player = nil
    }

    @MainActor
    func runMainDeinitCleanup() {
        let cb = onMainDeinit
        onMainDeinit = nil
        cb?()
    }
}

public struct LocalAudioPlaybackSession {
    public let player: AVPlayer
    public let item: AVPlayerItem
    public let asset: AVURLAsset
    public let generation: UInt64
}

@MainActor
public final class LocalAudioPlaybackEngine {
    public static let periodicObserverInterval = CMTime(seconds: 0.2, preferredTimescale: 600)
    public let timeState = AudioPlaybackTimeState()
    public let wholeSecondState = AudioPlaybackWholeSecondState()
    public var currentTime: Double { timeState.currentTime }
    public let cleanupBox = LocalAudioPlayerCleanupBox()

    public private(set) var player: AVPlayer?
    public private(set) var playerGeneration: UInt64 = 0
    public private(set) var seekGeneration: UInt64 = 0
    public private(set) var isSeeking = false
    public private(set) var pendingScrubTargetSeconds: Double?

    private var durationLoadTask: Task<Void, Never>?
    private var scrubSeekTask: Task<Void, Never>?
    private var lastLiveScrubSeekUptime: TimeInterval = 0

    deinit {
        durationLoadTask?.cancel()
        scrubSeekTask?.cancel()
        let box = cleanupBox
        let run: @Sendable () -> Void = {
            box.cleanupOnMain()
            MainActor.assumeIsolated { box.runMainDeinitCleanup() }
        }
        if Thread.isMainThread { run() } else { DispatchQueue.main.async(execute: run) }
    }

    private static func cmTime(_ seconds: Double) -> CMTime { CMTime(seconds: seconds, preferredTimescale: 600) }

    public nonisolated static func validateLocalFile(_ url: URL?) -> LocalAudioFileValidation {
        guard let url, url.isFileURL, FileManager.default.fileExists(atPath: url.path) else { return .missing }
        guard let attrs = try? FileManager.default.attributesOfItem(atPath: url.path) else {
            return .unreadable(message: "无法读取本地音频文件")
        }
        let isDir = (attrs[.type] as? FileAttributeType) == .typeDirectory
        let size = (attrs[.size] as? NSNumber)?.int64Value ?? 0
        return (isDir || size <= 0) ? .emptyOrDirectory(message: "本地音频文件为空或已损坏") : .valid(url)
    }

    public nonisolated static func closestRate(_ rate: Float, in supportedRates: [Float]) -> Float {
        rate.isFinite ? (supportedRates.min { abs($0 - rate) < abs($1 - rate) } ?? 1.0) : 1.0
    }

    public static func loadPersistedRate(defaultsKey: String, supportedRates: [Float], fallback: Float = 1.0) -> Float {
        UserDefaults.standard.object(forKey: defaultsKey) != nil
            ? closestRate(Float(UserDefaults.standard.double(forKey: defaultsKey)), in: supportedRates) : fallback
    }

    public static func persistRate(_ rate: Float, defaultsKey: String) { UserDefaults.standard.set(Double(rate), forKey: defaultsKey) }

    @discardableResult
    public func updateClocks(_ seconds: Double) -> Bool {
        let safe = seconds.isFinite ? max(0, seconds) : 0
        wholeSecondState.update(seconds: safe)
        return timeState.update(safe)
    }

    public func clampTime(_ seconds: Double, duration: Double) -> Double {
        min(max(0, seconds), duration > 0 ? duration : max(seconds, 0))
    }

    public func resolveItemDuration(from targetPlayer: AVPlayer? = nil) -> Double? {
        (targetPlayer ?? player)?.currentItem.map { CMTimeGetSeconds($0.duration) }.flatMap { ($0.isFinite && $0 > 0) ? $0 : nil }
    }

    public func resolvedPlaybackPositionSeconds(duration: Double) -> Double {
        let raw = player.map { CMTimeGetSeconds($0.currentTime()) }.flatMap { $0.isFinite ? $0 : nil } ?? currentTime
        let low = max(0, raw.isFinite ? raw : 0)
        return (duration > 0 && duration.isFinite) ? min(low, duration) : low
    }

    public func preparePlayer(for url: URL) -> LocalAudioPlaybackSession {
        let asset = AVURLAsset(url: url)
        let item = AVPlayerItem(asset: asset)
        let newPlayer = AVPlayer(playerItem: item)
        newPlayer.automaticallyWaitsToMinimizeStalling = false
        player = newPlayer
        cleanupBox.player = newPlayer
        return LocalAudioPlaybackSession(player: newPlayer, item: item, asset: asset, generation: playerGeneration)
    }

    public func startDurationValidation(
        for session: LocalAudioPlaybackSession, isStillCurrent: @escaping @MainActor @Sendable () -> Bool,
        onDurationLoaded: @escaping @MainActor @Sendable (Double) -> Void,
        onUnplayable: @escaping @MainActor @Sendable (String) -> Void,
        onDecodeError: @escaping @MainActor @Sendable (String) -> Void
    ) {
        durationLoadTask?.cancel()
        durationLoadTask = Task { @MainActor [weak self] in
            let loaded = try? await session.asset.load(.isPlayable, .duration)
            guard !Task.isCancelled, let self, self.playerGeneration == session.generation, isStillCurrent() else { return }
            guard let (isPlayable, cmDuration) = loaded else { return onDecodeError("本地音频无法解码") }
            guard isPlayable else { return onUnplayable("本地音频格式不受支持或已损坏") }
            let secs = CMTimeGetSeconds(cmDuration)
            if secs.isFinite && secs > 0 { onDurationLoaded(secs) }
        }
    }

    public func observeStatus(
        of item: AVPlayerItem, generation: UInt64,
        onReady: @escaping @MainActor @Sendable () -> Void,
        onFailed: @escaping @MainActor @Sendable (String) -> Void
    ) {
        cleanupBox.statusObservation = item.observe(\.status, options: [.initial, .new]) { [weak self, weak item] _, _ in
            let status = item?.status ?? .unknown
            let err = item?.error?.localizedDescription
            Task { @MainActor [weak self] in
                guard let self, self.playerGeneration == generation else { return }
                if status == .readyToPlay { onReady() } else if status == .failed { onFailed(err ?? "本地音频无法解码") }
            }
        }
    }

    public func observePeriodicTime(
        on targetPlayer: AVPlayer, generation: UInt64,
        onTick: @escaping @MainActor @Sendable (Double, AVPlayer) -> Void
    ) {
        cleanupBox.timeObserverToken = targetPlayer.addPeriodicTimeObserver(
            forInterval: Self.periodicObserverInterval, queue: .main
        ) { [weak self, weak targetPlayer] time in
            let secs = CMTimeGetSeconds(time)
            guard secs.isFinite else { return }
            MainActor.assumeIsolated {
                guard let self, self.playerGeneration == generation,
                      let observed = targetPlayer, self.player === observed, !self.isSeeking else { return }
                onTick(max(0, secs), observed)
            }
        }
    }

    public func observePlaybackNotifications(
        for item: AVPlayerItem, generation: UInt64,
        onDidPlayToEnd: @escaping @MainActor @Sendable () -> Void,
        onFailedToPlayToEnd: @escaping @MainActor @Sendable (String) -> Void
    ) {
        let specs: [(Notification.Name, @MainActor @Sendable (Notification) -> Void)] = [
            (.AVPlayerItemDidPlayToEndTime, { _ in onDidPlayToEnd() }),
            (.AVPlayerItemFailedToPlayToEndTime, { note in
                let err = (note.userInfo?[AVPlayerItemFailedToPlayToEndTimeErrorKey] as? NSError)?.localizedDescription
                onFailedToPlayToEnd(err ?? "本地音频播放中断")
            }),
        ]
        cleanupBox.itemObservers = specs.map { name, handler in
            NotificationCenter.default.addObserver(forName: name, object: item, queue: .main) { [weak self] note in
                MainActor.assumeIsolated { if self?.playerGeneration == generation { handler(note) } }
            }
        }
    }

    private func issueTolerantSeek(on activePlayer: AVPlayer, to seconds: Double, toleranceSeconds: Double) {
        let tol = Self.cmTime(toleranceSeconds)
        activePlayer.seek(to: Self.cmTime(seconds), toleranceBefore: tol, toleranceAfter: tol) { _ in }
    }

    public func scheduleThrottledScrubSeek(to clampedSeconds: Double, toleranceSeconds: Double = 0.15) {
        guard let player else { return }
        pendingScrubTargetSeconds = clampedSeconds
        let now = ProcessInfo.processInfo.systemUptime
        let elapsed = now - lastLiveScrubSeekUptime
        if elapsed >= 0.09 {
            scrubSeekTask?.cancel()
            scrubSeekTask = nil
            lastLiveScrubSeekUptime = now
            return issueTolerantSeek(on: player, to: clampedSeconds, toleranceSeconds: toleranceSeconds)
        }
        guard scrubSeekTask == nil else { return }
        let expectedGen = playerGeneration
        let delayNs = UInt64(max(0.01, 0.09 - elapsed) * 1_000_000_000)
        scrubSeekTask = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: delayNs)
            guard !Task.isCancelled, let self, self.playerGeneration == expectedGen,
                  let targetSec = self.pendingScrubTargetSeconds, let active = self.player else { return }
            self.scrubSeekTask = nil
            self.lastLiveScrubSeekUptime = ProcessInfo.processInfo.systemUptime
            self.issueTolerantSeek(on: active, to: targetSec, toleranceSeconds: toleranceSeconds)
        }
    }

    public func cancelPendingScrub() {
        scrubSeekTask?.cancel()
        scrubSeekTask = nil
        pendingScrubTargetSeconds = nil
    }

    public func cancelPendingSeek() {
        seekGeneration &+= 1
        isSeeking = false
    }

    public func performExactSeek(to clampedSeconds: Double, onComplete: @escaping @MainActor @Sendable () -> Void) {
        guard let player else { return }
        seekGeneration &+= 1
        let gen = seekGeneration
        let expectedPlayerGen = playerGeneration
        isSeeking = true
        player.seek(to: Self.cmTime(clampedSeconds), toleranceBefore: .zero, toleranceAfter: .zero) { [weak self] finished in
            Task { @MainActor [weak self] in
                guard let self, self.playerGeneration == expectedPlayerGen, self.seekGeneration == gen else { return }
                self.isSeeking = false
                if finished { onComplete() }
            }
        }
    }

    public func resetGenerationsAndTasks() {
        playerGeneration &+= 1
        cancelPendingSeek()
        cancelPendingScrub()
        durationLoadTask?.cancel()
        durationLoadTask = nil
    }

    public func clearPlayerReference() { player = nil }

    public func teardown() {
        resetGenerationsAndTasks()
        cleanupBox.cleanupOnMain()
        player = nil
    }
}
