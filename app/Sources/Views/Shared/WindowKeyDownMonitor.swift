import AppKit
import SwiftUI

internal final class UncheckedSendableBox<Value>: @unchecked Sendable {
    let value: Value
    init(_ value: Value) { self.value = value }
}

@MainActor
internal final class UnobservedBox<Value>: ObservableObject {
    var value: Value
    init(_ value: Value) { self.value = value }
}

internal final class BoundedValueCache<Key: Hashable, Value>: @unchecked Sendable {
    private final class KeyBox: NSObject {
        let key: Key
        init(_ key: Key) { self.key = key }
        override var hash: Int { key.hashValue }
        override func isEqual(_ object: Any?) -> Bool { (object as? KeyBox)?.key == key }
    }
    private final class ValueBox: NSObject {
        let value: Value
        init(_ value: Value) { self.value = value }
    }
    private let cache = NSCache<KeyBox, ValueBox>()

    init(countLimit: Int, registerMemoryPurge: Bool = true) {
        cache.countLimit = countLimit
        if registerMemoryPurge {
            ViewsMemoryCacheRegistry.shared.registerPurgeHandler { [weak self] in self?.cache.removeAllObjects() }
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

internal enum SharedEventMonitorTokenBox {
    static func removeSafely(_ monitor: Any?) {
        guard let monitor else { return }
        if Thread.isMainThread { NSEvent.removeMonitor(monitor) }
        else {
            let boxed = UncheckedSendableBox(monitor)
            DispatchQueue.main.async { NSEvent.removeMonitor(boxed.value) }
        }
    }
}

public struct WindowKeyDownMonitor: NSViewRepresentable {
    var isActive: Bool
    var ignoreWhenTextInputFocused = false
    var handler: (NSEvent) -> Bool
    @Environment(\.isIntentRevealActive) private var isSurfaceActive

    @MainActor
    public static func isTextInputFocused(in window: NSWindow? = nil) -> Bool {
        guard let responder = (window ?? NSApp.keyWindow)?.firstResponder else { return false }
        return (responder is NSTextField) || ((responder as? NSTextView).map { $0.isEditable || $0.isFieldEditor } ?? false)
    }

    @MainActor
    public static func hasMarkedText(in window: NSWindow? = nil) -> Bool {
        ((window ?? NSApp.keyWindow)?.firstResponder as? NSTextView)?.hasMarkedText() ?? false
    }

    @MainActor
    public final class Coordinator {
        weak var hostView: NSView?
        var isActive = false
        var ignoreWhenTextInputFocused = false
        var handler: ((NSEvent) -> Bool)?
        private var monitor: Any?

        func syncMonitorState() {
            guard isActive else { return uninstall() }
            guard monitor == nil else { return }
            monitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
                guard Thread.isMainThread else { return event }
                let handled = MainActor.assumeIsolated {
                    guard let self, self.isActive, let hostView = self.hostView, !hostView.isHiddenOrHasHiddenAncestor,
                          let hostWindow = hostView.window, let eventWindow = event.window,
                          hostWindow === eventWindow, hostWindow.isKeyWindow else { return false }
                    if self.ignoreWhenTextInputFocused && WindowKeyDownMonitor.isTextInputFocused(in: eventWindow) { return false }
                    return self.handler?(event) ?? false
                }
                return handled ? nil : event
            }
        }

        func uninstall() {
            guard let monitor else { return }
            self.monitor = nil
            NSEvent.removeMonitor(monitor)
        }

        deinit { SharedEventMonitorTokenBox.removeSafely(monitor) }
    }

    public func makeCoordinator() -> Coordinator { Coordinator() }

    private func sync(_ coordinator: Coordinator, hostView: NSView, context: Context) {
        coordinator.hostView = hostView
        coordinator.isActive = isActive && isSurfaceActive && context.environment.isIntentRevealActive
        coordinator.ignoreWhenTextInputFocused = ignoreWhenTextInputFocused
        coordinator.handler = handler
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
        coordinator.hostView = nil
        coordinator.uninstall()
    }
}
