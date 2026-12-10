import Foundation
import SwiftUI

@MainActor
public final class ObservabilityLifecycleBridge {
    public static let shared = ObservabilityLifecycleBridge()
    private var nextToken: UInt64 = 0
    private typealias Handlers = (
        resign: (() -> Void)?, active: (() -> Void)?, visible: ((Bool) -> Void)?, terminate: (() -> Void)?
    )
    private var entries: [UInt64: Handlers] = [:]
    private init() {}

    @discardableResult
    public func register(
        onResignActive: (() -> Void)? = nil, onBecomeActive: (() -> Void)? = nil,
        onVisibilityChanged: ((Bool) -> Void)? = nil, onTerminate: (() -> Void)? = nil
    ) -> UInt64 {
        nextToken &+= 1
        entries[nextToken] = (onResignActive, onBecomeActive, onVisibilityChanged, onTerminate)
        return nextToken
    }

    public func unregister(_ token: UInt64) { entries.removeValue(forKey: token) }
    public func notifyWillResignActive() { entries.values.forEach { $0.resign?() } }
    public func notifyDidBecomeActive() { entries.values.forEach { $0.active?() } }
    public func notifyWindowVisibilityChanged(isVisible: Bool) { entries.values.forEach { $0.visible?(isVisible) } }
    public func notifyWillTerminate() { entries.values.forEach { $0.terminate?() } }
}

public extension View {
    func intentRevealActive(_ isActive: Bool) -> some View { environment(\.isIntentRevealActive, isActive) }
}
