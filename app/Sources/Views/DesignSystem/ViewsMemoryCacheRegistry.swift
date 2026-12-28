import Foundation
import IELTSData
import os

public final class ViewsMemoryEvictionToken: Sendable {
    private let cancelAction: OSAllocatedUnfairLock<(@Sendable () -> Void)?>

    internal init(cancelAction: @escaping @Sendable () -> Void) {
        self.cancelAction = OSAllocatedUnfairLock(initialState: cancelAction)
    }
    deinit { cancel() }

    public func cancel() {
        let action = cancelAction.withLock { current -> (@Sendable () -> Void)? in
            defer { current = nil }
            return current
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

public final class ViewsMemoryCacheRegistry: Sendable {
    public static let shared = ViewsMemoryCacheRegistry()

    private struct PurgeEntry: Sendable {
        let id: UUID
        let label: String?
        let handler: @Sendable () -> Void
    }

    private struct EvictionEntry: Sendable {
        let label: String?
        let handler: @MainActor @Sendable () -> Void
    }

    private struct State: Sendable {
        var purgeEntries: [PurgeEntry] = []
        var mainActorEvictionHandlers: [UUID: EvictionEntry] = [:]
    }

    private let state = OSAllocatedUnfairLock<State>(initialState: State())

    private init() {}

    @discardableResult
    public func registerPurgeHandler(
        label: String? = nil,
        _ handler: @escaping @Sendable () -> Void
    ) -> ViewsMemoryPurgeToken {
        let id = UUID()
        state.withLock { state in
            state.purgeEntries.append(PurgeEntry(id: id, label: label, handler: handler))
        }
        return ViewsMemoryPurgeToken { [weak self] in
            self?.state.withLock { state in
                state.purgeEntries.removeAll { $0.id == id }
            }
        }
    }

    @discardableResult
    public func registerMainActorEvictionHandler(
        label: String? = nil,
        _ handler: @escaping @MainActor @Sendable () -> Void
    ) -> ViewsMemoryEvictionToken {
        let id = UUID()
        state.withLock { $0.mainActorEvictionHandlers[id] = EvictionEntry(label: label, handler: handler) }
        return ViewsMemoryEvictionToken { [weak self] in
            self?.state.withLock { _ = $0.mainActorEvictionHandlers.removeValue(forKey: id) }
        }
    }

    public func registeredHandlerCounts() -> (purgeHandlers: Int, mainActorEvictionHandlers: Int) {
        state.withLock { ($0.purgeEntries.count, $0.mainActorEvictionHandlers.count) }
    }

    @discardableResult
    public func purgeAll() -> ViewsMemoryPurgeReport {
        let startNs = RuntimePerfSampler.monotonicUptimeNanoseconds()
        let (purges, evictions) = state.withLock { ($0.purgeEntries, Array($0.mainActorEvictionHandlers.values)) }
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
