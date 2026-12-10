import Foundation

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

public final class ViewsMemoryCacheRegistry: @unchecked Sendable {
    public static let shared = ViewsMemoryCacheRegistry()
    private let lock = NSLock()
    private var purgeHandlers: [@Sendable () -> Void] = []
    private var mainActorEvictionHandlers: [UUID: @MainActor @Sendable () -> Void] = [:]

    private init() {}

    public func registerPurgeHandler(_ handler: @escaping @Sendable () -> Void) { lock.withLock { purgeHandlers.append(handler) } }

    @discardableResult
    public func registerMainActorEvictionHandler(_ handler: @escaping @MainActor @Sendable () -> Void) -> ViewsMemoryEvictionToken {
        let id = UUID()
        lock.withLock { mainActorEvictionHandlers[id] = handler }
        return ViewsMemoryEvictionToken { [weak self] in
            self?.lock.withLock { _ = self?.mainActorEvictionHandlers.removeValue(forKey: id) }
        }
    }

    public func purgeAll() {
        let (purges, evictions) = lock.withLock { (purgeHandlers, Array(mainActorEvictionHandlers.values)) }
        purges.forEach { $0() }
        let runMain: @Sendable () -> Void = { MainActor.assumeIsolated { evictions.forEach { $0() } } }
        if Thread.isMainThread { runMain() } else { DispatchQueue.main.async(execute: runMain) }
    }
}
