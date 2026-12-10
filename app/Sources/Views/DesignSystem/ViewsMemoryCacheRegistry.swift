import Foundation
import IELTSData

public final class ViewsMemoryEvictionToken: @unchecked Sendable {
    private let lock = NSLock()
    private var cancelAction: (@Sendable () -> Void)?

    internal init(cancelAction: @escaping @Sendable () -> Void) { self.cancelAction = cancelAction }
    deinit { cancel() }

    public func cancel() {
        let action = lock.withLock { () -> (@Sendable () -> Void)? in
            defer { cancelAction = nil }
            return cancelAction
        }
        action?()
    }
}

public struct ViewsMemoryPurgeToken: Sendable {
    private let cancelAction: @Sendable () -> Void

    internal init(cancelAction: @escaping @Sendable () -> Void) { self.cancelAction = cancelAction }

    public func cancel() { cancelAction() }
}

public struct ViewsMemoryPurgeReport: Equatable, Sendable {
    public let handlerCount: Int
    public let mainActorEvictionCount: Int
    public let durationMs: Double
    public let labels: [String]
}

public final class ViewsMemoryCacheRegistry: @unchecked Sendable {
    public static let shared = ViewsMemoryCacheRegistry()

    private struct PurgeEntry {
        let id: UUID
        let label: String?
        let handler: @Sendable () -> Void
    }

    private struct EvictionEntry {
        let label: String?
        let handler: @MainActor @Sendable () -> Void
    }

    private let lock = NSLock()
    private var purgeEntries: [PurgeEntry] = []
    private var mainActorEvictionHandlers: [UUID: EvictionEntry] = [:]

    private init() {}

    @discardableResult
    public func registerPurgeHandler(
        label: String? = nil,
        _ handler: @escaping @Sendable () -> Void
    ) -> ViewsMemoryPurgeToken {
        let id = UUID()
        lock.withLock {
            purgeEntries.append(PurgeEntry(id: id, label: label, handler: handler))
        }
        return ViewsMemoryPurgeToken { [weak self] in
            self?.lock.withLock {
                self?.purgeEntries.removeAll { $0.id == id }
            }
        }
    }

    @discardableResult
    public func registerMainActorEvictionHandler(
        label: String? = nil,
        _ handler: @escaping @MainActor @Sendable () -> Void
    ) -> ViewsMemoryEvictionToken {
        let id = UUID()
        lock.withLock { mainActorEvictionHandlers[id] = EvictionEntry(label: label, handler: handler) }
        return ViewsMemoryEvictionToken { [weak self] in
            self?.lock.withLock { _ = self?.mainActorEvictionHandlers.removeValue(forKey: id) }
        }
    }

    public func registeredHandlerCounts() -> (purgeHandlers: Int, mainActorEvictionHandlers: Int) {
        lock.withLock { (purgeEntries.count, mainActorEvictionHandlers.count) }
    }

    @discardableResult
    public func purgeAll() -> ViewsMemoryPurgeReport {
        let startNs = RuntimePerfSampler.monotonicUptimeNanoseconds()
        let (purges, evictions) = lock.withLock { (purgeEntries, Array(mainActorEvictionHandlers.values)) }
        purges.forEach { $0.handler() }
        let runMain: @Sendable () -> Void = { MainActor.assumeIsolated { evictions.forEach { $0.handler() } } }
        if Thread.isMainThread { runMain() } else { DispatchQueue.main.async(execute: runMain) }
        let endNs = RuntimePerfSampler.monotonicUptimeNanoseconds()
        let durationMs = Double(endNs >= startNs ? (endNs - startNs) : 0) / 1_000_000.0
        let labels = purges.compactMap(\.label) + evictions.compactMap(\.label)
        return ViewsMemoryPurgeReport(
            handlerCount: purges.count,
            mainActorEvictionCount: evictions.count,
            durationMs: durationMs,
            labels: labels
        )
    }
}
