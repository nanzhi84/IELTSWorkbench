import AppKit
import SwiftUI

private struct IntentRevealActiveKey: EnvironmentKey { static let defaultValue = true }

internal extension EnvironmentValues {
    var isIntentRevealActive: Bool {
        get { self[IntentRevealActiveKey.self] }
        set { self[IntentRevealActiveKey.self] = newValue }
    }
}

private struct IntentRevealModifier: ViewModifier {
    private let isVisible: Bool
    private let fadeOutDelay: Double
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.isIntentRevealActive) private var isSurfaceActive
    @State private var displayedOpacity: Double
    @State private var hideTask: Task<Void, Never>?
    @State private var isMounted = true

    init(isVisible: Bool, fadeOutDelay: Double = 0.60) {
        self.isVisible = isVisible
        self.fadeOutDelay = fadeOutDelay
        self._displayedOpacity = State(initialValue: isVisible ? 1.0 : 0.0)
    }

    private func cancelHide() {
        hideTask?.cancel()
        hideTask = nil
    }

    private func setOpacity(_ target: Double, duration: Double?) {
        if let duration, !reduceMotion { withAnimation(.easeOut(duration: duration)) { displayedOpacity = target } }
        else if abs(displayedOpacity - target) > 0.001 { displayedOpacity = target }
    }

    func body(content: Content) -> some View {
        content.opacity(displayedOpacity).allowsHitTesting(displayedOpacity > 0.01)
            .onAppear {
                isMounted = true
                setOpacity(isVisible ? 1.0 : 0.0, duration: nil)
            }
            .onChange(of: isSurfaceActive) { _, _ in
                cancelHide()
                setOpacity(isVisible ? 1.0 : 0.0, duration: nil)
            }
            .onChange(of: isVisible) { _, nextVisible in
                cancelHide()
                guard isSurfaceActive else { return setOpacity(nextVisible ? 1.0 : 0.0, duration: nil) }
                if nextVisible {
                    if displayedOpacity < 0.999 { setOpacity(1.0, duration: 0.12) }
                } else if displayedOpacity > 0.001 {
                    let delayNs = UInt64(max(0, fadeOutDelay) * 1_000_000_000)
                    hideTask = Task { @MainActor in
                        if delayNs > 0 { try? await Task.sleep(nanoseconds: delayNs) }
                        guard !Task.isCancelled, isMounted, displayedOpacity > 0.001 else { return }
                        setOpacity(0.0, duration: 0.16)
                    }
                }
            }
            .onDisappear {
                isMounted = false
                cancelHide()
            }
    }
}

public extension View {
    func intentReveal(isVisible: Bool, fadeOutDelay: Double = 0.60) -> some View {
        modifier(IntentRevealModifier(isVisible: isVisible, fadeOutDelay: fadeOutDelay))
    }

    @ViewBuilder
    func intentReveal(
        isVisible: Bool, suppressedBy coordinator: ScrollReadingFocusCoordinator?, fadeOutDelay: Double = 0.60
    ) -> some View {
        if let coordinator {
            ObservedScrollSuppressedIntentReveal(coordinator: coordinator, isVisible: isVisible, fadeOutDelay: fadeOutDelay) { self }
        } else {
            modifier(IntentRevealModifier(isVisible: isVisible, fadeOutDelay: fadeOutDelay))
        }
    }
}

private struct ObservedScrollSuppressedIntentReveal<Content: View>: View {
    @ObservedObject var coordinator: ScrollReadingFocusCoordinator
    let isVisible: Bool
    let fadeOutDelay: Double
    let content: () -> Content
    var body: some View { content().intentReveal(isVisible: isVisible && !coordinator.isScrolling, fadeOutDelay: fadeOutDelay) }
}

private struct PointerProximityMonitor: NSViewRepresentable {
    var proximityOutset: CGFloat = 48
    var isEnabled: Bool = true
    var onProximityChanged: (Bool) -> Void

    func makeNSView(context: Context) -> ProximityTrackingNSView {
        let v = ProximityTrackingNSView()
        v.configure(outset: proximityOutset, enabled: isEnabled, onChanged: onProximityChanged, refresh: false)
        return v
    }

    func updateNSView(_ nsView: ProximityTrackingNSView, context: Context) {
        nsView.configure(outset: proximityOutset, enabled: isEnabled, onChanged: onProximityChanged, refresh: true)
    }

    static func dismantleNSView(_ nsView: ProximityTrackingNSView, coordinator: ()) {
        nsView.teardown(notify: false)
        nsView.onProximityChanged = nil
    }

    final class ProximityTrackingNSView: NSView {
        var proximityOutset: CGFloat = 48
        var isTrackingEnabled = true
        var onProximityChanged: ((Bool) -> Void)?
        private var trackingArea: NSTrackingArea?
        private var trackedRect: CGRect?
        private var isPointerInside = false

        deinit { if let existing = trackingArea { removeTrackingArea(existing) } }
        override func hitTest(_ point: NSPoint) -> NSView? { nil }
        override func mouseEntered(with event: NSEvent) { if isTrackingEnabled { setInside(true) } }
        override func mouseExited(with event: NSEvent) { setInside(false) }
        override func updateTrackingAreas() {
            super.updateTrackingAreas()
            refreshTrackingArea()
        }
        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            if window == nil { teardown() } else { refreshTrackingArea() }
        }

        func configure(outset: CGFloat, enabled: Bool, onChanged: @escaping (Bool) -> Void, refresh: Bool) {
            let changed = proximityOutset != outset || isTrackingEnabled != enabled
            proximityOutset = outset
            isTrackingEnabled = enabled
            onProximityChanged = onChanged
            if refresh && changed { refreshTrackingArea(notifyOnDisable: false) }
        }

        func teardown(notify: Bool = true) {
            if let existing = trackingArea { removeTrackingArea(existing) }
            trackingArea = nil
            trackedRect = nil
            setInside(false, notify: notify)
        }

        func refreshTrackingArea(notifyOnDisable: Bool = true) {
            guard isTrackingEnabled, window != nil else { return teardown(notify: notifyOnDisable) }
            let expanded = bounds.insetBy(dx: -proximityOutset, dy: -proximityOutset)
            guard trackingArea == nil || trackedRect != expanded else { return }
            if let existing = trackingArea { removeTrackingArea(existing) }
            let area = NSTrackingArea(
                rect: expanded, options: [.mouseEnteredAndExited, .activeInKeyWindow, .assumeInside], owner: self, userInfo: nil
            )
            addTrackingArea(area)
            trackingArea = area
            trackedRect = expanded
        }

        private func setInside(_ inside: Bool, notify: Bool = true) {
            guard isPointerInside != inside else { return }
            isPointerInside = inside
            if notify { onProximityChanged?(inside) }
        }
    }
}

public struct IntentRevealContainer<Content: View>: View {
    var isSelectedOrActive: Bool = false
    var isSuppressed: Bool = false
    var proximityOutset: CGFloat = 48
    @ViewBuilder var content: (Bool) -> Content
    @Environment(\.isIntentRevealActive) private var isSurfaceActive
    @State private var isPointerNear = false
    @State private var isHovered = false

    public var body: some View {
        content(isSelectedOrActive || (!isSuppressed && isSurfaceActive && (isHovered || isPointerNear)))
            .background(PointerProximityMonitor(proximityOutset: proximityOutset, isEnabled: !isSuppressed && isSurfaceActive) {
                if isPointerNear != $0 { isPointerNear = $0 }
            })
            .onHover { if (isSurfaceActive || !$0) && isHovered != $0 { isHovered = $0 } }
            .onChange(of: isSurfaceActive) { _, active in
                guard !active else { return }
                if isPointerNear { isPointerNear = false }
                if isHovered { isHovered = false }
            }
            .onChange(of: isSuppressed) { _, suppressed in if suppressed && isPointerNear { isPointerNear = false } }
    }
}

@MainActor
public final class ScrollReadingFocusCoordinator: ObservableObject {
    public private(set) var isScrolling = false
    private var readingFocusRowId: AnyHashable?
    private var _hoveredRowId: AnyHashable?
    private var _activeRowId: AnyHashable?

    public var hoveredRowId: AnyHashable? { get { _hoveredRowId } set { update(&_hoveredRowId, to: newValue) } }
    public var activeRowId: AnyHashable? { get { _activeRowId } set { update(&_activeRowId, to: newValue) } }

    private var rowFrames: [AnyHashable: CGRect] = [:]
    private var viewportHeight: CGFloat = 0
    private var settleTask: Task<Void, Never>?
    private var lastScrollUptime: TimeInterval = 0
    private var recomputeScheduled = false
    private var recomputeGeneration: UInt64 = 0

    deinit { settleTask?.cancel() }

    private func update<T: Equatable>(_ storage: inout T, to value: T) {
        guard storage != value else { return }
        objectWillChange.send()
        storage = value
    }

    public func reportScrollActivity() {
        lastScrollUptime = ProcessInfo.processInfo.systemUptime
        recomputeGeneration &+= 1
        recomputeScheduled = false
        update(&isScrolling, to: true)
        guard settleTask == nil else { return }
        settleTask = Task { @MainActor [weak self] in
            while let self, !Task.isCancelled {
                let remaining = 0.15 - (ProcessInfo.processInfo.systemUptime - self.lastScrollUptime)
                if remaining <= 0.002 { break }
                try? await Task.sleep(nanoseconds: UInt64(remaining * 1_000_000_000))
            }
            guard !Task.isCancelled, let self else { return }
            self.settleTask = nil
            let nextFocus = self.computeReadingFocusRow()
            if self.isScrolling || self.readingFocusRowId != nextFocus {
                self.objectWillChange.send()
                self.isScrolling = false
                self.readingFocusRowId = nextFocus
            }
        }
    }

    public func reportRowFrame(id: AnyHashable, frame: CGRect, viewportHeight: CGFloat) {
        if let existing = rowFrames[id], abs(self.viewportHeight - viewportHeight) < 0.5,
           abs(existing.minY - frame.minY) < 0.5, abs(existing.height - frame.height) < 0.5 { return }
        self.viewportHeight = viewportHeight
        rowFrames[id] = frame
        guard !isScrolling, !recomputeScheduled else { return }
        recomputeScheduled = true
        let expectedGen = recomputeGeneration
        DispatchQueue.main.async { [weak self] in
            guard let self, self.recomputeGeneration == expectedGen else { return }
            self.recomputeScheduled = false
            if !self.isScrolling { self.update(&self.readingFocusRowId, to: self.computeReadingFocusRow()) }
        }
    }

    public func removeRowFrame(id: AnyHashable) {
        rowFrames.removeValue(forKey: id)
        if readingFocusRowId == id { update(&readingFocusRowId, to: nil) }
    }

    public func reset() {
        settleTask?.cancel()
        settleTask = nil
        recomputeGeneration &+= 1
        recomputeScheduled = false
        rowFrames.removeAll()
        guard isScrolling || readingFocusRowId != nil || _hoveredRowId != nil || _activeRowId != nil else { return }
        objectWillChange.send()
        isScrolling = false
        readingFocusRowId = nil
        _hoveredRowId = nil
        _activeRowId = nil
    }

    public func shouldRevealControls(for id: AnyHashable, isSelected: Bool = false) -> Bool {
        (isSelected || _activeRowId == id) || (!isScrolling && (_hoveredRowId ?? readingFocusRowId) == id)
    }

    private func computeReadingFocusRow() -> AnyHashable? {
        guard viewportHeight > 0, !rowFrames.isEmpty else { return nil }
        let targetY = viewportHeight / 3.0
        let visible = rowFrames.filter { $0.value.maxY > 0 && $0.value.minY < viewportHeight }
        let intersecting = visible.filter { $0.value.minY <= targetY && $0.value.maxY >= targetY }
        let pool = intersecting.isEmpty ? visible : intersecting
        return pool.min { abs($0.value.midY - targetY) < abs($1.value.midY - targetY) }?.key
    }
}
