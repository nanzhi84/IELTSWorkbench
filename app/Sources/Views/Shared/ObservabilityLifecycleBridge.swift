import Foundation
import IELTSData
import SwiftUI

private final class ObservabilityRecorderStorage: @unchecked Sendable {
    static let shared = ObservabilityRecorderStorage()
    let lock = NSLock()
    weak var recorder: ObservabilityRecorder?
}

@MainActor
public final class ObservabilityLifecycleBridge {
    public static let shared = ObservabilityLifecycleBridge()
    public private(set) var isWindowVisible = true
    public var recorder: ObservabilityRecorder? {
        get { ObservabilityRecorderStorage.shared.lock.withLock { ObservabilityRecorderStorage.shared.recorder } }
        set { ObservabilityRecorderStorage.shared.lock.withLock { ObservabilityRecorderStorage.shared.recorder = newValue } }
    }
    internal nonisolated static var currentRecorder: ObservabilityRecorder? {
        ObservabilityRecorderStorage.shared.lock.withLock { ObservabilityRecorderStorage.shared.recorder }
    }
    private var nextToken: UInt64 = 0
    private typealias Handlers = (
        resign: (() -> Void)?, active: (() -> Void)?, visible: ((Bool) -> Void)?, terminate: (() -> Void)?
    )
    private struct Entry {
        let token: UInt64
        let handlers: Handlers
    }
    private var entries: [Entry] = []
    private init() {}

    @discardableResult
    public func register(
        onResignActive: (() -> Void)? = nil, onBecomeActive: (() -> Void)? = nil,
        onVisibilityChanged: ((Bool) -> Void)? = nil, onTerminate: (() -> Void)? = nil
    ) -> UInt64 {
        nextToken &+= 1
        let token = nextToken
        entries.append(Entry(
            token: token,
            handlers: (onResignActive, onBecomeActive, onVisibilityChanged, onTerminate)
        ))
        return token
    }

    public func unregister(_ token: UInt64) {
        entries.removeAll { $0.token == token }
    }

    private func dispatch(_ invoke: (Handlers) -> Void) {
        let snapshot = entries
        for entry in snapshot {
            guard entries.contains(where: { $0.token == entry.token }) else { continue }
            invoke(entry.handlers)
        }
    }

    public func notifyWillResignActive() { dispatch { $0.resign?() } }
    public func notifyDidBecomeActive() { dispatch { $0.active?() } }
    public func notifyWindowVisibilityChanged(isVisible: Bool) {
        isWindowVisible = isVisible
        dispatch { $0.visible?(isVisible) }
    }
    public func notifyWillTerminate() { dispatch { $0.terminate?() } }
}

internal enum ObsContextHelper {
    static func resolveEntity(from context: [String: String]) -> (entityType: String?, entityId: String?) {
        if let explicitType = context["entity_type"], !explicitType.isEmpty,
           let explicitId = context["entity_id"], !explicitId.isEmpty {
            return (explicitType, explicitId)
        }
        if let drillId = context["drill_id"], !drillId.isEmpty { return ("review_drill", drillId) }
        if let clipId = context["clip_id"], !clipId.isEmpty { return ("study_clip", clipId) }
        if let turnId = context["turn_id"], !turnId.isEmpty { return ("speaking_turn", turnId) }
        if let speakingSessionId = context["speaking_session_id"], !speakingSessionId.isEmpty {
            return ("speaking_session", speakingSessionId)
        }
        if let logId = context["log_id"], !logId.isEmpty { return ("practice_log", logId) }
        return (nil, nil)
    }
}

private struct ObservabilityRecorderEnvironmentKey: EnvironmentKey {
    static let defaultValue: ObservabilityRecorder? = nil
}

private struct ObsScreenEnvironmentKey: EnvironmentKey {
    static let defaultValue: String = ""
}

private struct ObsEntityContextEnvironmentKey: EnvironmentKey {
    static let defaultValue: [String: String] = [:]
}

private struct ObsControlIdEnvironmentKey: EnvironmentKey {
    static let defaultValue: String? = nil
}

private struct ObsSkipAutoClickEnvironmentKey: EnvironmentKey {
    static let defaultValue: Bool = false
}

public extension EnvironmentValues {
    var observabilityRecorder: ObservabilityRecorder? {
        get { self[ObservabilityRecorderEnvironmentKey.self] }
        set { self[ObservabilityRecorderEnvironmentKey.self] = newValue }
    }

    var obsScreen: String {
        get { self[ObsScreenEnvironmentKey.self] }
        set { self[ObsScreenEnvironmentKey.self] = newValue }
    }

    var obsEntityContext: [String: String] {
        get { self[ObsEntityContextEnvironmentKey.self] }
        set { self[ObsEntityContextEnvironmentKey.self] = newValue }
    }

    var obsControlId: String? {
        get { self[ObsControlIdEnvironmentKey.self] }
        set { self[ObsControlIdEnvironmentKey.self] = newValue }
    }

    var obsSkipAutoClick: Bool {
        get { self[ObsSkipAutoClickEnvironmentKey.self] }
        set { self[ObsSkipAutoClickEnvironmentKey.self] = newValue }
    }
}

private struct ObsTapGestureModifier: ViewModifier {
    let controlId: String
    let surface: String?
    let meta: [String: String]?
    let action: () -> Void

    @Environment(\.observabilityRecorder) private var envRecorder
    @Environment(\.obsScreen) private var envScreen
    @Environment(\.obsEntityContext) private var entityContext

    func body(content: Content) -> some View {
        content.onTapGesture {
            let recorder = envRecorder ?? ObservabilityLifecycleBridge.shared.recorder
            let resolvedSurface = surface.flatMap { $0.isEmpty ? nil : $0 } ?? envScreen
            var mergedMeta = entityContext
            if let meta {
                for (k, v) in meta { mergedMeta[k] = v }
            }
            let (entityType, entityId) = ObsContextHelper.resolveEntity(from: mergedMeta)
            recorder?.recordClick(
                controlId: controlId,
                surface: resolvedSurface,
                eventType: .uiClick,
                entityType: entityType,
                entityId: entityId,
                meta: mergedMeta.isEmpty ? nil : mergedMeta
            )
            action()
        }
    }
}

public extension View {
    func intentRevealActive(_ isActive: Bool) -> some View { environment(\.isIntentRevealActive, isActive) }

    func obsScreen(_ screen: String) -> some View {
        environment(\.obsScreen, screen)
    }

    func obsEntityContext(_ context: [String: String]) -> some View {
        environment(\.obsEntityContext, context)
    }

    func obsControlId(_ id: String?) -> some View {
        environment(\.obsControlId, id)
    }

    func obsSkipAutoClick(_ skip: Bool = true) -> some View {
        environment(\.obsSkipAutoClick, skip)
    }

    func obsTap(
        controlId: String,
        surface: String? = nil,
        meta: [String: String]? = nil,
        action: @escaping () -> Void
    ) -> some View {
        modifier(ObsTapGestureModifier(controlId: controlId, surface: surface, meta: meta, action: action))
    }
}
