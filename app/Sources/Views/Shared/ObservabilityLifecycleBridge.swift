import Foundation
import IELTSData
import SwiftUI

@MainActor
public final class ObservabilityLifecycleBridge {
    public static let shared = ObservabilityLifecycleBridge()
    public private(set) var isWindowVisible = true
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
    public func notifyWindowVisibilityChanged(isVisible: Bool) {
        isWindowVisible = isVisible
        entries.values.forEach { $0.visible?(isVisible) }
    }
    public func notifyWillTerminate() { entries.values.forEach { $0.terminate?() } }
}

private struct ObservabilityRecorderEnvironmentKey: EnvironmentKey {
    static let defaultValue: ObservabilityRecorder? = nil
}

public extension EnvironmentValues {
    var observabilityRecorder: ObservabilityRecorder? {
        get { self[ObservabilityRecorderEnvironmentKey.self] }
        set { self[ObservabilityRecorderEnvironmentKey.self] = newValue }
    }
}

public extension View {
    func intentRevealActive(_ isActive: Bool) -> some View { environment(\.isIntentRevealActive, isActive) }
}
