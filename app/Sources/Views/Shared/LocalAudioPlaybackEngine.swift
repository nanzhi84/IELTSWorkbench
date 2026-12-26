import AVFoundation
import Foundation
import IELTSData

extension Double {
    var positiveFiniteDuration: Double? { (isFinite && self > 0) ? self : nil }
}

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
        let stalePlayer = player
        player = nil
        stalePlayer?.pause()
        if let stalePlayer {
            Self.disposePlayerOffMain(stalePlayer)
        }
    }

    internal static func disposePlayerOffMain(_ player: AVPlayer) {
        let box = UncheckedSendableBox(player)
        Task.detached(priority: .utility) {
            box.value.replaceCurrentItem(with: nil)
        }
    }
}

public enum LocalAudioPreparationResult {
    case ready(LocalAudioPlaybackSession)
    case invalid(LocalAudioFileValidation)
}

private enum DetachedPreparationPayload: @unchecked Sendable {
    case cancelled
    case prepared(asset: AVURLAsset, item: AVPlayerItem, player: AVPlayer)
    case invalid(LocalAudioFileValidation)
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
    public private(set) var isSeeking = false
    public private(set) var pendingScrubTargetSeconds: Double?

    private var seekGeneration: UInt64 = 0
    private var prepareLoadTask: Task<Void, Never>?
    private var durationLoadTask: Task<Void, Never>?
    private var scrubSeekTask: Task<Void, Never>?
    private var lastLiveScrubSeekUptime: TimeInterval = 0

    public init() {}

    deinit {
        prepareLoadTask?.cancel()
        durationLoadTask?.cancel()
        scrubSeekTask?.cancel()
        let box = cleanupBox
        dsRunOnMain {
            box.cleanupOnMain()
            MainActor.assumeIsolated {
                let cb = box.onMainDeinit
                box.onMainDeinit = nil
                cb?()
            }
        }
    }

    private static func cmTime(_ seconds: Double) -> CMTime { CMTime(seconds: seconds, preferredTimescale: 600) }
    nonisolated static func finiteNonNegative(_ seconds: Double) -> Double { seconds.isFinite ? max(0, seconds) : 0 }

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
        let safe = Self.finiteNonNegative(seconds)
        wholeSecondState.update(seconds: safe)
        return timeState.update(safe)
    }

    public func clampTime(_ seconds: Double, duration: Double) -> Double {
        let safe = Self.finiteNonNegative(seconds)
        return (duration > 0 && duration.isFinite) ? min(safe, duration) : safe
    }

    public func resolveItemDuration(from targetPlayer: AVPlayer? = nil) -> Double? {
        (targetPlayer ?? player)?.currentItem.flatMap { CMTimeGetSeconds($0.duration).positiveFiniteDuration }
    }

    public func resolvedPlaybackPositionSeconds(duration: Double) -> Double {
        let raw = player.map { CMTimeGetSeconds($0.currentTime()) }.flatMap { $0.isFinite ? $0 : nil } ?? currentTime
        return clampTime(raw, duration: duration)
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

    public func startPreparePlayer(
        for url: URL?,
        isStillCurrent: @escaping @MainActor @Sendable () -> Bool = { true },
        onComplete: @escaping @MainActor @Sendable (LocalAudioPreparationResult) -> Void
    ) {
        prepareLoadTask?.cancel()
        let expectedGeneration = playerGeneration
        prepareLoadTask = Task { @MainActor [weak self] in
            let detachedTask = Task.detached(priority: .userInitiated) { () -> DetachedPreparationPayload in
                guard !Task.isCancelled else { return .cancelled }
                let validation = Self.validateLocalFile(url)
                switch validation {
                case .valid(let validURL):
                    guard !Task.isCancelled else { return .cancelled }
                    let asset = AVURLAsset(url: validURL)
                    let item = AVPlayerItem(asset: asset)
                    let newPlayer = AVPlayer(playerItem: item)
                    newPlayer.automaticallyWaitsToMinimizeStalling = false
                    if Task.isCancelled {
                        newPlayer.replaceCurrentItem(with: nil)
                        return .cancelled
                    }
                    return .prepared(asset: asset, item: item, player: newPlayer)
                case .missing, .emptyOrDirectory, .unreadable:
                    return .invalid(validation)
                }
            }
            let payload = await withTaskCancellationHandler {
                await detachedTask.value
            } onCancel: {
                detachedTask.cancel()
            }

            guard !Task.isCancelled, let self, self.playerGeneration == expectedGeneration, isStillCurrent() else {
                if case .prepared(_, _, let stalePlayer) = payload {
                    LocalAudioPlayerCleanupBox.disposePlayerOffMain(stalePlayer)
                }
                return
            }

            self.prepareLoadTask = nil
            switch payload {
            case .cancelled:
                return
            case .invalid(let validation):
                onComplete(.invalid(validation))
            case .prepared(let asset, let item, let newPlayer):
                self.player = newPlayer
                self.cleanupBox.player = newPlayer
                let session = LocalAudioPlaybackSession(
                    player: newPlayer,
                    item: item,
                    asset: asset,
                    generation: expectedGeneration
                )
                onComplete(.ready(session))
            }
        }
    }

    public func startDurationValidation(
        for session: LocalAudioPlaybackSession, isStillCurrent: @escaping @MainActor @Sendable () -> Bool,
        onDurationLoaded: @escaping @MainActor @Sendable (Double) -> Void,
        onUnplayable: @escaping @MainActor @Sendable (String) -> Void,
        onDecodeError: @escaping @MainActor @Sendable (String) -> Void,
        onDecodeFailureDetail: (@MainActor @Sendable (String, Error) -> Void)? = nil
    ) {
        durationLoadTask?.cancel()
        durationLoadTask = Task { @MainActor [weak self] in
            do {
                let (isPlayable, cmDuration) = try await session.asset.load(.isPlayable, .duration)
                guard !Task.isCancelled, let self, self.playerGeneration == session.generation, isStillCurrent() else { return }
                guard isPlayable else {
                    ObsLog.ui.warning("Local audio marked unplayable: \(session.asset.url.lastPathComponent, privacy: .public)")
                    return onUnplayable("本地音频格式不受支持或已损坏")
                }
                if let secs = CMTimeGetSeconds(cmDuration).positiveFiniteDuration { onDurationLoaded(secs) }
            } catch {
                guard !Task.isCancelled, let self, self.playerGeneration == session.generation, isStillCurrent() else { return }
                let detail = ObsSanitizer.sanitizeText(error.localizedDescription, maxLength: 256)
                ObsLog.ui.error(
                    "Local audio asset load failed (\(session.asset.url.lastPathComponent, privacy: .public)): \(detail, privacy: .public)"
                )
                onDecodeFailureDetail?(detail, error)
                onDecodeError("本地音频无法解码")
            }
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
        let delaySeconds = max(0.01, 0.09 - elapsed)
        scrubSeekTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .seconds(delaySeconds), clock: .suspending)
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
        prepareLoadTask?.cancel()
        prepareLoadTask = nil
        durationLoadTask?.cancel()
        durationLoadTask = nil
    }

    public func clearPlayerReference() { player = nil }
}
