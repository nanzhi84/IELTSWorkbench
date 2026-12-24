import AppKit
import IELTSData
import SwiftUI

internal final class UncheckedSendableBox<Value>: @unchecked Sendable {
    var value: Value
    init(_ value: Value) { self.value = value }
}

internal func dsRunOnMain(_ work: @escaping @Sendable () -> Void) {
    if Thread.isMainThread { work() } else { DispatchQueue.main.async(execute: work) }
}

@MainActor
internal final class UnobservedBox<Value>: ObservableObject {
    var value: Value
    init(_ value: Value) { self.value = value }
}

internal final class BoundedValueCache<Key: Hashable, Value>: @unchecked Sendable {
    private final class KeyBox: NSObject {
        let key: Key
        private let cachedHash: Int
        init(_ key: Key) { (self.key, cachedHash) = (key, key.hashValue) }
        override var hash: Int { cachedHash }
        override func isEqual(_ object: Any?) -> Bool { (object as? KeyBox).map { cachedHash == $0.cachedHash && key == $0.key } ?? false }
    }
    private final class ValueBox: NSObject {
        let value: Value
        init(_ value: Value) { self.value = value }
    }
    private let cache = NSCache<KeyBox, ValueBox>()

    init(countLimit: Int, registerMemoryPurge: Bool = true, label: String? = nil) {
        cache.countLimit = max(1, countLimit)
        if registerMemoryPurge {
            ViewsMemoryCacheRegistry.shared.registerPurgeHandler(label: label ?? "BoundedValueCache<\(Key.self)>") { [weak self] in
                self?.cache.removeAllObjects()
            }
        }
    }

    func value(for key: Key) -> Value? { cache.object(forKey: KeyBox(key))?.value }
    func set(_ value: Value, for key: Key) { cache.setObject(ValueBox(value), forKey: KeyBox(key)) }
    func removeAll() { cache.removeAllObjects() }

    func getOrInsert(_ key: Key, build: () -> Value) -> Value {
        let boxed = KeyBox(key)
        if let existing = cache.object(forKey: boxed) { return existing.value }
        let built = build()
        cache.setObject(ValueBox(built), forKey: boxed)
        return built
    }
}

public struct WindowKeyDownMonitorStats: Equatable, Sendable {
    public let activeMonitorCount: Int
    public let handledCount: Int64
    public let bypassedTextInputCount: Int64
    public let passedUnhandledCount: Int64
}

public struct WindowKeyDownMonitor: NSViewRepresentable {
    private final class StatsBox: @unchecked Sendable {
        let lock = NSLock()
        var activeMonitorCount = 0
        var handledCount: Int64 = 0
        var bypassedTextInputCount: Int64 = 0
        var passedUnhandledCount: Int64 = 0
    }

    private nonisolated static let statsBox = StatsBox()

    public nonisolated static func stats() -> WindowKeyDownMonitorStats {
        statsBox.lock.withLock {
            WindowKeyDownMonitorStats(
                activeMonitorCount: statsBox.activeMonitorCount,
                handledCount: statsBox.handledCount,
                bypassedTextInputCount: statsBox.bypassedTextInputCount,
                passedUnhandledCount: statsBox.passedUnhandledCount
            )
        }
    }

    fileprivate nonisolated static func recordMonitorDelta(_ delta: Int) {
        statsBox.lock.withLock { statsBox.activeMonitorCount = max(0, statsBox.activeMonitorCount + delta) }
    }

    fileprivate nonisolated static func recordEventOutcome(handled: Bool, bypassedForTextInput: Bool) {
        statsBox.lock.withLock {
            if bypassedForTextInput { statsBox.bypassedTextInputCount += 1 }
            else if handled { statsBox.handledCount += 1 }
            else { statsBox.passedUnhandledCount += 1 }
        }
    }

    nonisolated static func removeMonitorSafely(_ monitor: Any?) {
        guard let monitor else { return }
        let boxed = UncheckedSendableBox(monitor)
        dsRunOnMain { NSEvent.removeMonitor(boxed.value) }
    }
    var isActive: Bool
    var ignoreWhenTextInputFocused = false
    var onKeyUp: ((NSEvent) -> Bool)? = nil
    var handler: (NSEvent) -> Bool
    @Environment(\.isIntentRevealActive) private var isSurfaceActive

    @MainActor
    public static func isTextInputFocused(in window: NSWindow? = nil) -> Bool {
        guard let responder = (window ?? NSApp?.keyWindow)?.firstResponder else { return false }
        return (responder is NSTextField) || ((responder as? NSTextView).map { $0.isEditable || $0.isFieldEditor } ?? false)
    }

    @MainActor
    public static func hasMarkedText(in window: NSWindow? = nil) -> Bool {
        ((window ?? NSApp?.keyWindow)?.firstResponder as? NSTextView)?.hasMarkedText() ?? false
    }

    public nonisolated static func normalizedKeyCombo(for event: NSEvent) -> String {
        let flags = event.modifierFlags.intersection([.control, .option, .shift, .command])
        var parts: [String] = []
        if flags.contains(.control) { parts.append("ctrl") }
        if flags.contains(.option) { parts.append("opt") }
        if flags.contains(.shift) { parts.append("shift") }
        if flags.contains(.command) { parts.append("cmd") }
        let keyName: String = switch event.keyCode {
        case 53: "esc"
        case 36, 76: "enter"
        case 48: "tab"
        case 49: "space"
        case 51: "delete"
        case 117: "forward_delete"
        case 123: "left"
        case 124: "right"
        case 125: "down"
        case 126: "up"
        case 115: "home"
        case 119: "end"
        case 116: "page_up"
        case 121: "page_down"
        default:
            event.charactersIgnoringModifiers?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased().dsNonEmpty
                ?? "key_\(event.keyCode)"
        }
        parts.append(keyName)
        return parts.joined(separator: "+")
    }

    public nonisolated static func recordHandledShortcut(
        actionId: String,
        surface: String,
        event: NSEvent,
        meta: [String: String]? = nil
    ) {
        var merged = meta ?? [:]
        merged["key_code"] = "\(event.keyCode)"
        recordHandledShortcut(
            actionId: actionId,
            surface: surface,
            keyCombo: normalizedKeyCombo(for: event),
            meta: merged
        )
    }

    public nonisolated static func recordHandledShortcut(
        actionId: String,
        surface: String,
        keyCombo: String,
        meta: [String: String]? = nil
    ) {
        guard let recorder = ObservabilityLifecycleBridge.currentRecorder else { return }
        var merged = meta ?? [:]
        merged["action_id"] = actionId
        merged["key_combo"] = keyCombo
        if !surface.isEmpty { merged["surface"] = surface }
        let (entityType, entityId) = ObsContextHelper.resolveEntity(from: merged)
        recorder.recordUIEvent(
            type: .hotkeyAction,
            entityType: entityType ?? (surface.isEmpty ? "shortcut" : surface),
            entityId: entityId ?? actionId,
            meta: merged,
            source: "native",
            surface: surface,
            controlId: actionId
        )
    }

    @MainActor
    public final class Coordinator {
        public weak var hostView: NSView?
        public var isActive = false
        public var ignoreWhenTextInputFocused = false
        public var handler: ((NSEvent) -> Bool)?
        public var onKeyUp: ((NSEvent) -> Bool)?
        private var monitor: Any?
        public private(set) var activeEventMask: NSEvent.EventTypeMask?

        public init() {}

        public func syncMonitorState() {
            guard isActive else { return uninstall() }
            let desiredMask: NSEvent.EventTypeMask = onKeyUp != nil ? [.keyDown, .keyUp] : .keyDown
            if monitor != nil {
                if activeEventMask == desiredMask { return }
                uninstall()
            }
            let installed = NSEvent.addLocalMonitorForEvents(matching: desiredMask) { [weak self] event in
                guard Thread.isMainThread else { return event }
                let handled = MainActor.assumeIsolated {
                    guard let self, self.isActive, let hostView = self.hostView, !hostView.isHiddenOrHasHiddenAncestor,
                          let hostWindow = hostView.window, let eventWindow = event.window,
                          hostWindow === eventWindow, hostWindow.isKeyWindow else { return false }
                    if self.ignoreWhenTextInputFocused && WindowKeyDownMonitor.isTextInputFocused(in: eventWindow) {
                        WindowKeyDownMonitor.recordEventOutcome(handled: false, bypassedForTextInput: true)
                        return false
                    }
                    let didHandle: Bool = switch event.type {
                    case .keyDown:
                        self.handler?(event) ?? false
                    case .keyUp:
                        self.onKeyUp?(event) ?? false
                    default:
                        false
                    }
                    WindowKeyDownMonitor.recordEventOutcome(handled: didHandle, bypassedForTextInput: false)
                    return didHandle
                }
                return handled ? nil : event
            }
            guard let installed else { return }
            monitor = installed
            activeEventMask = desiredMask
            WindowKeyDownMonitor.recordMonitorDelta(1)
        }

        public func uninstall() {
            guard let monitor else { return }
            self.monitor = nil
            self.activeEventMask = nil
            WindowKeyDownMonitor.recordMonitorDelta(-1)
            NSEvent.removeMonitor(monitor)
        }

        deinit {
            if monitor != nil { WindowKeyDownMonitor.recordMonitorDelta(-1) }
            WindowKeyDownMonitor.removeMonitorSafely(monitor)
        }
    }

    public func makeCoordinator() -> Coordinator { Coordinator() }

    private func sync(_ coordinator: Coordinator, hostView: NSView, context: Context) {
        coordinator.hostView = hostView
        coordinator.isActive = isActive && isSurfaceActive && context.environment.isIntentRevealActive
        coordinator.ignoreWhenTextInputFocused = ignoreWhenTextInputFocused
        coordinator.handler = handler
        coordinator.onKeyUp = onKeyUp
        coordinator.syncMonitorState()
    }

    public func makeNSView(context: Context) -> NSView {
        let view = DSPassiveNSView()
        sync(context.coordinator, hostView: view, context: context)
        return view
    }

    public func updateNSView(_ nsView: NSView, context: Context) { sync(context.coordinator, hostView: nsView, context: context) }

    public static func dismantleNSView(_ nsView: NSView, coordinator: Coordinator) {
        coordinator.isActive = false
        coordinator.handler = nil
        coordinator.onKeyUp = nil
        coordinator.hostView = nil
        coordinator.uninstall()
    }
}
