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
        if let duration { dsWithMotion(reduceMotion: reduceMotion, duration: duration) { displayedOpacity = target } }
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
                    let delaySeconds = max(0, fadeOutDelay)
                    hideTask = Task { @MainActor in
                        if delaySeconds > 0 { try? await Task.sleep(for: .seconds(delaySeconds), clock: .suspending) }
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
            ObservedScrollSuppressedIntentReveal(scrollState: coordinator.scrollState, isVisible: isVisible, fadeOutDelay: fadeOutDelay) { self }
        } else {
            modifier(IntentRevealModifier(isVisible: isVisible, fadeOutDelay: fadeOutDelay))
        }
    }
}

private struct ObservedScrollSuppressedIntentReveal<Content: View>: View {
    @ObservedObject var scrollState: ScrollReadingFocusCoordinator.ScrollActivityState
    let isVisible: Bool
    let fadeOutDelay: Double
    let content: () -> Content
    var body: some View { content().intentReveal(isVisible: isVisible && !scrollState.isScrolling, fadeOutDelay: fadeOutDelay) }
}

private struct PointerProximityMonitor: NSViewRepresentable {
    var proximityOutset: CGFloat = 48
    var isEnabled = true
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

        deinit { trackingArea.map(removeTrackingArea) }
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
            trackingArea.map(removeTrackingArea)
            trackingArea = nil
            trackedRect = nil
            setInside(false, notify: notify)
        }

        func refreshTrackingArea(notifyOnDisable: Bool = true) {
            guard isTrackingEnabled, window != nil else { return teardown(notify: notifyOnDisable) }
            let expanded = bounds.insetBy(dx: -proximityOutset, dy: -proximityOutset)
            guard trackingArea == nil || trackedRect != expanded else { return }
            trackingArea.map(removeTrackingArea)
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
    var isSelectedOrActive = false
    var isSuppressed = false
    var proximityOutset: CGFloat = 48
    @ViewBuilder var content: (Bool) -> Content
    @Environment(\.isIntentRevealActive) private var isSurfaceActive
    @State private var isPointerNear = false
    @State private var isHovered = false

    public var body: some View {
        content(isSelectedOrActive || (!isSuppressed && isSurfaceActive && (isHovered || isPointerNear)))
            .background {
                PointerProximityMonitor(proximityOutset: proximityOutset, isEnabled: !isSuppressed && isSurfaceActive) {
                    if isPointerNear != $0 { isPointerNear = $0 }
                }
            }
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
    @MainActor
    public final class ScrollActivityState: ObservableObject {
        public fileprivate(set) var isScrolling = false

        fileprivate init() {}

        fileprivate func setScrolling(_ next: Bool) {
            guard isScrolling != next else { return }
            objectWillChange.send()
            isScrolling = next
        }
    }

    @MainActor
    public final class PaneHoverState: ObservableObject {
        public fileprivate(set) var isHovered = false

        fileprivate init() {}

        public func setHovered(_ next: Bool) {
            guard isHovered != next else { return }
            objectWillChange.send()
            isHovered = next
        }
    }

    @MainActor
    public final class RowRevealState: ObservableObject {
        public fileprivate(set) var isRevealed: Bool

        fileprivate init(isRevealed: Bool) {
            self.isRevealed = isRevealed
        }

        fileprivate func setRevealed(_ next: Bool) {
            guard isRevealed != next else { return }
            objectWillChange.send()
            isRevealed = next
        }
    }

    private final class WeakRowRevealBox {
        weak var value: RowRevealState?
        init(_ value: RowRevealState) { self.value = value }
    }

    public let scrollState = ScrollActivityState()
    public let paneHoverState = PaneHoverState()
    public var isScrolling: Bool { scrollState.isScrolling }
    public var isPaneHovered: Bool { paneHoverState.isHovered }
    private var readingFocusRowId: AnyHashable?
    private var _hoveredRowId: AnyHashable?
    private var _activeRowId: AnyHashable?

    public var hoveredRowId: AnyHashable? {
        get { _hoveredRowId }
        set {
            guard _hoveredRowId != newValue else { return }
            let oldValue = _hoveredRowId
            _hoveredRowId = newValue
            notifyAffectedRowChannels(oldValue, newValue, readingFocusRowId, _activeRowId)
        }
    }

    public var activeRowId: AnyHashable? {
        get { _activeRowId }
        set {
            guard _activeRowId != newValue else { return }
            let oldValue = _activeRowId
            _activeRowId = newValue
            notifyAffectedRowChannels(oldValue, newValue)
        }
    }

    private var rowFrames: [AnyHashable: CGRect] = [:]
    private var rowRevealChannels: [AnyHashable: WeakRowRevealBox] = [:]
    private var viewportHeight: CGFloat = 0
    private var settleTask: Task<Void, Never>?
    private var lastScrollUptime: TimeInterval = 0
    private var recomputeScheduled = false
    private var recomputeGeneration: UInt64 = 0

    public init() {}

    deinit { settleTask?.cancel() }

    public var activeRowRevealChannelCount: Int { rowRevealChannels.count }

    public func rowRevealState(for id: AnyHashable) -> RowRevealState {
        if let existing = rowRevealChannels[id]?.value {
            return existing
        }
        if rowRevealChannels.count >= 64 {
            pruneRetiredRowRevealChannels()
        }
        let channel = RowRevealState(isRevealed: shouldRevealControls(for: id, isSelected: false))
        rowRevealChannels[id] = WeakRowRevealBox(channel)
        return channel
    }

    public func pruneRetiredRowRevealChannels() {
        rowRevealChannels = rowRevealChannels.filter { $0.value.value != nil }
    }

    private func setScrolling(_ next: Bool) {
        guard scrollState.isScrolling != next else { return }
        scrollState.setScrolling(next)
        notifyAffectedRowChannels(_hoveredRowId, readingFocusRowId, _activeRowId)
    }

    private func setReadingFocusRowId(_ next: AnyHashable?) {
        guard readingFocusRowId != next else { return }
        let oldValue = readingFocusRowId
        readingFocusRowId = next
        notifyAffectedRowChannels(oldValue, next)
    }

    private func finishScrollSettle(nextReadingFocusRowId: AnyHashable?) {
        let oldFocus = readingFocusRowId
        let wasScrolling = scrollState.isScrolling
        guard wasScrolling || oldFocus != nextReadingFocusRowId else { return }
        readingFocusRowId = nextReadingFocusRowId
        scrollState.setScrolling(false)
        notifyAffectedRowChannels(oldFocus, nextReadingFocusRowId, _hoveredRowId, _activeRowId)
    }

    private func notifyAffectedRowChannels(_ candidates: AnyHashable?...) {
        var seen: Set<AnyHashable> = []
        for candidate in candidates {
            guard let id = candidate, seen.insert(id).inserted else { continue }
            guard let box = rowRevealChannels[id] else { continue }
            if let channel = box.value {
                channel.setRevealed(shouldRevealControls(for: id, isSelected: false))
            } else {
                rowRevealChannels.removeValue(forKey: id)
            }
        }
    }

    public func reportScrollActivity() {
        lastScrollUptime = ProcessInfo.processInfo.systemUptime
        recomputeGeneration &+= 1
        recomputeScheduled = false
        setScrolling(true)
        guard settleTask == nil else { return }
        settleTask = Task { @MainActor [weak self] in
            while let self, !Task.isCancelled {
                let remaining = 0.15 - (ProcessInfo.processInfo.systemUptime - self.lastScrollUptime)
                if remaining <= 0.002 { break }
                try? await Task.sleep(for: .seconds(remaining), clock: .suspending)
            }
            guard !Task.isCancelled, let self else { return }
            self.settleTask = nil
            let nextFocus = self.computeReadingFocusRow()
            self.finishScrollSettle(nextReadingFocusRowId: nextFocus)
        }
    }

    public func reportRowFrame(id: AnyHashable, frame: CGRect, viewportHeight: CGFloat) {
        if let prev = rowFrames[id], abs(self.viewportHeight - viewportHeight) < 0.5,
           abs(prev.minY - frame.minY) < 0.5, abs(prev.height - frame.height) < 0.5 { return }
        self.viewportHeight = viewportHeight
        rowFrames[id] = frame
        guard !isScrolling, !recomputeScheduled else { return }
        recomputeScheduled = true
        let gen = recomputeGeneration
        DispatchQueue.main.async { [weak self] in
            guard let self, self.recomputeGeneration == gen else { return }
            self.recomputeScheduled = false
            if !self.isScrolling { self.setReadingFocusRowId(self.computeReadingFocusRow()) }
        }
    }

    public func removeRowFrame(id: AnyHashable) {
        rowFrames.removeValue(forKey: id)
        if readingFocusRowId == id { setReadingFocusRowId(nil) }
        pruneRetiredRowRevealChannels()
    }

    public func reset() {
        settleTask?.cancel()
        settleTask = nil
        recomputeGeneration &+= 1
        recomputeScheduled = false
        rowFrames.removeAll()
        let oldFocus = readingFocusRowId
        let oldHovered = _hoveredRowId
        let oldActive = _activeRowId
        if isScrolling || oldFocus != nil || oldHovered != nil || oldActive != nil {
            readingFocusRowId = nil
            _hoveredRowId = nil
            _activeRowId = nil
            scrollState.setScrolling(false)
            notifyAffectedRowChannels(oldFocus, oldHovered, oldActive)
        }
        pruneRetiredRowRevealChannels()
    }

    public func shouldRevealControls(for id: AnyHashable, isSelected: Bool = false) -> Bool {
        (isSelected || _activeRowId == id) || (!isScrolling && (_hoveredRowId ?? readingFocusRowId) == id)
    }

    private func computeReadingFocusRow() -> AnyHashable? {
        guard viewportHeight > 0, !rowFrames.isEmpty else { return nil }
        let targetY = viewportHeight / 3.0
        let visible = rowFrames.filter { $0.value.maxY > 0 && $0.value.minY < viewportHeight }
        let intersecting = visible.filter { $0.value.minY <= targetY && $0.value.maxY >= targetY }
        return (intersecting.isEmpty ? visible : intersecting).min { abs($0.value.midY - targetY) < abs($1.value.midY - targetY) }?.key
    }
}
