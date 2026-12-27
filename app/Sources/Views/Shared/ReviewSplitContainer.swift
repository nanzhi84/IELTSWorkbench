import AppKit
import IELTSData
import SwiftUI

internal struct SplitLayoutConfig {
    var minLeftWidth: CGFloat
    var minRightWidth: CGFloat
    var defaultRatio: CGFloat
    var ratioStorageKey: String
    var lockRatio: Bool

    static func clampRatio(_ value: CGFloat, fallback: CGFloat) -> CGFloat {
        let fb = fallback.isFinite ? min(max(fallback, 0.25), 0.75) : 0.52
        return (value.isFinite && value > 0) ? min(max(value, 0.25), 0.75) : fb
    }

    func sanitized(fallbackLeft: CGFloat = 340, fallbackRight: CGFloat = 360) -> SplitLayoutConfig {
        SplitLayoutConfig(
            minLeftWidth: minLeftWidth.isFinite ? max(120, minLeftWidth) : fallbackLeft,
            minRightWidth: minRightWidth.isFinite ? max(120, minRightWidth) : fallbackRight,
            defaultRatio: Self.clampRatio(defaultRatio, fallback: 0.52),
            ratioStorageKey: ratioStorageKey, lockRatio: lockRatio
        )
    }
}

public struct ReviewSplitContainer<Left: View, Right: View>: NSViewControllerRepresentable {
    private let config: SplitLayoutConfig
    public let isActive: Bool
    public let leftVersion: AnyHashable?
    public let rightVersion: AnyHashable?
    private let leftBuilder: () -> Left
    private let rightBuilder: () -> Right
    @Environment(\.isIntentRevealActive) private var environmentIsActive
    @Environment(\.observabilityRecorder) private var observabilityRecorder
    @Environment(\.obsScreen) private var obsScreen
    @Environment(\.obsEntityContext) private var obsEntityContext

    public init(
        minLeftWidth: CGFloat = 340, minRightWidth: CGFloat = 360, defaultRatio: CGFloat = 0.52,
        ratioStorageKey: String = "ielts.review.splitRatio", lockRatio: Bool = false, isActive: Bool = true,
        leftVersion: AnyHashable? = nil, rightVersion: AnyHashable? = nil,
        @ViewBuilder left: @escaping () -> Left, @ViewBuilder right: @escaping () -> Right
    ) {
        self.config = SplitLayoutConfig(
            minLeftWidth: minLeftWidth, minRightWidth: minRightWidth,
            defaultRatio: defaultRatio, ratioStorageKey: ratioStorageKey, lockRatio: lockRatio
        )
        self.isActive = isActive
        self.leftVersion = leftVersion
        self.rightVersion = rightVersion
        self.leftBuilder = left
        self.rightBuilder = right
    }

    public func makeNSViewController(context: Context) -> ReviewSplitViewController<Left, Right> {
        ReviewSplitViewController(
            leftView: leftBuilder(), rightView: rightBuilder(), leftVersion: leftVersion, rightVersion: rightVersion,
            isActive: isActive && environmentIsActive && context.environment.isIntentRevealActive,
            observabilityRecorder: observabilityRecorder,
            obsScreen: obsScreen,
            obsEntityContext: obsEntityContext,
            config: config
        )
    }

    public func updateNSViewController(_ controller: ReviewSplitViewController<Left, Right>, context: Context) {
        controller.update(
            leftBuilder: leftBuilder, rightBuilder: rightBuilder, leftVersion: leftVersion, rightVersion: rightVersion,
            isActive: isActive && environmentIsActive && context.environment.isIntentRevealActive,
            observabilityRecorder: observabilityRecorder,
            obsScreen: obsScreen,
            obsEntityContext: obsEntityContext,
            config: config
        )
    }

    public static func dismantleNSViewController(_ nsViewController: ReviewSplitViewController<Left, Right>, coordinator: ()) {
        nsViewController.cancelPendingPersist(flush: true)
    }
}

@MainActor
private final class SplitPaneActivityState: ObservableObject {
    @Published private(set) var isActive: Bool
    @Published private(set) var obsScreen: String
    @Published private(set) var obsEntityContext: [String: String]
    weak var observabilityRecorder: ObservabilityRecorder?
    init(
        isActive: Bool,
        observabilityRecorder: ObservabilityRecorder?,
        obsScreen: String = "",
        obsEntityContext: [String: String] = [:]
    ) {
        self.isActive = isActive
        self.observabilityRecorder = observabilityRecorder
        self.obsScreen = obsScreen
        self.obsEntityContext = obsEntityContext
    }
    func setActive(_ next: Bool) { if isActive != next { isActive = next } }
    func setObsContext(screen: String, entityContext: [String: String]) {
        if obsScreen != screen { obsScreen = screen }
        if obsEntityContext != entityContext { obsEntityContext = entityContext }
    }
}

private struct SplitPaneHostRoot<Content: View>: View {
    @ObservedObject var activity: SplitPaneActivityState
    let content: Content
    var body: some View {
        content
            .environment(\.isIntentRevealActive, activity.isActive)
            .environment(\.observabilityRecorder, activity.observabilityRecorder)
            .environment(\.obsScreen, activity.obsScreen)
            .environment(\.obsEntityContext, activity.obsEntityContext)
    }
}

public final class ReviewSplitViewController<Left: View, Right: View>: NSSplitViewController {
    private let activityState: SplitPaneActivityState
    private let leftHosting: NSHostingController<SplitPaneHostRoot<Left>>
    private let rightHosting: NSHostingController<SplitPaneHostRoot<Right>>
    private let leftItem: NSSplitViewItem
    private let rightItem: NSSplitViewItem

    private var isSurfaceActive: Bool
    private var lastLeftVersion: AnyHashable?
    private var lastRightVersion: AnyHashable?
    private var config: SplitLayoutConfig
    private var ratioConstraint: NSLayoutConstraint?
    private var activeConstraintRatio: CGFloat?
    private var suspendedDragRatio: CGFloat?
    private var hasUserDragged = false
    private var isApplyingRatio = false
    private var applyGeneration = 0
    private var pendingPersistTask: Task<Void, Never>?
    private var pendingPersistRatio: Double?

    init(
        leftView: Left, rightView: Right, leftVersion: AnyHashable?,
        rightVersion: AnyHashable?, isActive: Bool, observabilityRecorder: ObservabilityRecorder?,
        obsScreen: String = "", obsEntityContext: [String: String] = [:], config: SplitLayoutConfig
    ) {
        let activity = SplitPaneActivityState(
            isActive: isActive, observabilityRecorder: observabilityRecorder,
            obsScreen: obsScreen, obsEntityContext: obsEntityContext
        )
        self.activityState = activity
        self.leftHosting = NSHostingController(rootView: SplitPaneHostRoot(activity: activity, content: leftView))
        self.rightHosting = NSHostingController(rootView: SplitPaneHostRoot(activity: activity, content: rightView))
        self.leftHosting.sizingOptions = []
        self.rightHosting.sizingOptions = []
        self.leftItem = NSSplitViewItem(viewController: leftHosting)
        self.rightItem = NSSplitViewItem(viewController: rightHosting)
        self.isSurfaceActive = isActive
        self.lastLeftVersion = leftVersion
        self.lastRightVersion = rightVersion
        self.config = config.sanitized()
        super.init(nibName: nil, bundle: nil)
    }

    deinit {
        pendingPersistTask?.cancel()
        if let ratio = pendingPersistRatio { Self.writeRatio(ratio, config: config) }
    }

    private nonisolated static func writeRatio(_ ratio: Double, config: SplitLayoutConfig) {
        if !config.lockRatio, !config.ratioStorageKey.isEmpty, ratio.isFinite { UserDefaults.standard.set(ratio, forKey: config.ratioStorageKey) }
    }

    @available(*, unavailable) required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    public override func loadView() {
        let hairline = ResettableHairlineSplitView()
        hairline.isVertical = true
        hairline.dividerStyle = .thin
        hairline.delegate = self
        hairline.onDoubleClickDivider = { [weak self] in self?.resetDividerToDefault() }
        hairline.onDragEdge = { [weak self] began, didMove in
            guard let self, !self.config.lockRatio else { return }
            if began {
                self.suspendedDragRatio = self.activeConstraintRatio
                self.removeRatioConstraint()
                self.hasUserDragged = true
            } else {
                if !didMove, let prev = self.suspendedDragRatio {
                    self.hasUserDragged = false
                    self.installRatioConstraint(for: prev)
                } else if didMove {
                    let total = self.splitView.bounds.width - self.splitView.dividerThickness
                    let leftWidth = self.splitView.arrangedSubviews.first?.frame.width ?? 0
                    let ratio = (total.isFinite && total > 0 && leftWidth.isFinite)
                        ? Double(SplitLayoutConfig.clampRatio(leftWidth / total, fallback: self.config.defaultRatio))
                        : Double(self.config.defaultRatio)
                    self.recordSplitInteraction(controlId: "split_divider_drag", trigger: "drag", ratio: ratio)
                }
                self.suspendedDragRatio = nil
            }
        }
        splitView = hairline
        super.loadView()
    }

    public override func viewDidLoad() {
        super.viewDidLoad()
        for (item, minW, prio) in [
            (leftItem, config.minLeftWidth, Float(config.lockRatio ? 250 : 251)),
            (rightItem, config.minRightWidth, Float(250)),
        ] {
            item.canCollapse = false
            item.minimumThickness = minW
            item.holdingPriority = NSLayoutConstraint.Priority(prio)
            addSplitViewItem(item)
        }
        installRatioConstraint(for: storedOrDefaultRatio())
        splitView.isHidden = !isSurfaceActive
    }

    func update(
        leftBuilder: () -> Left, rightBuilder: () -> Right, leftVersion: AnyHashable?,
        rightVersion: AnyHashable?, isActive: Bool, observabilityRecorder: ObservabilityRecorder?,
        obsScreen: String = "", obsEntityContext: [String: String] = [:], config next: SplitLayoutConfig
    ) {
        if activityState.observabilityRecorder !== observabilityRecorder {
            activityState.observabilityRecorder = observabilityRecorder
        }
        activityState.setObsContext(screen: obsScreen, entityContext: obsEntityContext)
        if isViewLoaded && splitView.isHidden != !isActive { splitView.isHidden = !isActive }
        if isSurfaceActive != isActive {
            isSurfaceActive = isActive
            DispatchQueue.main.async { [weak self] in if let self { self.activityState.setActive(self.isSurfaceActive) } }
            if isViewLoaded {
                if !isActive {
                    cancelPendingPersist(flush: true)
                    if let w = splitView.window, let r = w.firstResponder as? NSView, r.isDescendant(of: splitView) {
                        w.makeFirstResponder(nil)
                    }
                }
                splitView.window?.invalidateCursorRects(for: splitView)
            }
        }

        let safe = next.sanitized(fallbackLeft: config.minLeftWidth, fallbackRight: config.minRightWidth)
        let storageChanged = config.ratioStorageKey != next.ratioStorageKey
        let lockChanged = config.lockRatio != next.lockRatio
        let defaultChanged = abs(config.defaultRatio - safe.defaultRatio) > 0.0001
        if config.minLeftWidth != safe.minLeftWidth { leftItem.minimumThickness = safe.minLeftWidth }
        if config.minRightWidth != safe.minRightWidth { rightItem.minimumThickness = safe.minRightWidth }
        if lockChanged { leftItem.holdingPriority = NSLayoutConstraint.Priority(next.lockRatio ? 250 : 251) }
        else if storageChanged { cancelPendingPersist(flush: true) }
        config = safe

        if lockChanged || storageChanged {
            hasUserDragged = false
            suspendedDragRatio = nil
            if isViewLoaded { installRatioConstraint(for: storedOrDefaultRatio()) }
        } else if defaultChanged && isViewLoaded && (config.lockRatio || (!hasUserDragged && !hasStoredRatio)) {
            installRatioConstraint(for: storedOrDefaultRatio())
        }

        guard isActive else { return }
        if leftVersion == nil || leftVersion != lastLeftVersion {
            leftHosting.rootView = SplitPaneHostRoot(activity: activityState, content: leftBuilder())
            lastLeftVersion = leftVersion
        }
        if rightVersion == nil || rightVersion != lastRightVersion {
            rightHosting.rootView = SplitPaneHostRoot(activity: activityState, content: rightBuilder())
            lastRightVersion = rightVersion
        }
    }

    private func clampPosition(_ proposed: CGFloat, total: CGFloat) -> CGFloat {
        let lo = min(config.minLeftWidth, total * 0.5)
        return min(max(proposed, lo), max(lo, total - config.minRightWidth))
    }

    public override func splitView(
        _ splitView: NSSplitView, constrainSplitPosition proposedPosition: CGFloat, ofSubviewAt dividerIndex: Int
    ) -> CGFloat {
        let total = splitView.bounds.width - splitView.dividerThickness
        guard total > 0 else { return proposedPosition }
        if config.lockRatio { return clampPosition(total * config.defaultRatio, total: total) }
        if !isApplyingRatio, ratioConstraint != nil {
            removeRatioConstraint()
            hasUserDragged = true
        }
        return clampPosition(proposedPosition, total: total)
    }

    public override func splitViewDidResizeSubviews(_ notification: Notification) {
        super.splitViewDidResizeSubviews(notification)
        guard !config.lockRatio, hasUserDragged, !isApplyingRatio, ratioConstraint == nil,
              splitView.arrangedSubviews.count >= 2, !config.ratioStorageKey.isEmpty else { return }
        let total = splitView.bounds.width - splitView.dividerThickness
        let leftWidth = splitView.arrangedSubviews[0].frame.width
        guard total.isFinite, total >= config.minLeftWidth + config.minRightWidth, total > 0, leftWidth.isFinite else { return }
        let ratio = Double(SplitLayoutConfig.clampRatio(leftWidth / total, fallback: config.defaultRatio))
        guard ratio.isFinite else { return }
        pendingPersistRatio = ratio
        pendingPersistTask?.cancel()
        let snapshot = config
        pendingPersistTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .milliseconds(250), clock: .suspending)
            guard !Task.isCancelled, let self else { return }
            Self.writeRatio(ratio, config: snapshot)
            if self.pendingPersistRatio == ratio {
                self.pendingPersistRatio = nil
                self.pendingPersistTask = nil
            }
        }
    }

    func cancelPendingPersist(flush: Bool = false) {
        pendingPersistTask?.cancel()
        if flush, let ratio = pendingPersistRatio { Self.writeRatio(ratio, config: config) }
        pendingPersistTask = nil
        pendingPersistRatio = nil
    }

    private func installRatioConstraint(for ratio: CGFloat) {
        let safe = SplitLayoutConfig.clampRatio(ratio, fallback: config.defaultRatio)
        if let active = activeConstraintRatio, ratioConstraint != nil, abs(active - safe) < 0.0001 { return }
        removeRatioConstraint()
        guard let leftWrapper = splitView.arrangedSubviews.first else { return }
        let c = leftWrapper.widthAnchor.constraint(
            equalTo: splitView.widthAnchor, multiplier: safe, constant: -splitView.dividerThickness * safe
        )
        c.priority = NSLayoutConstraint.Priority(480)
        c.isActive = true
        ratioConstraint = c
        activeConstraintRatio = safe
    }

    private func removeRatioConstraint() {
        ratioConstraint?.isActive = false
        ratioConstraint = nil
        activeConstraintRatio = nil
    }

    private var hasStoredRatio: Bool {
        !config.ratioStorageKey.isEmpty && UserDefaults.standard.object(forKey: config.ratioStorageKey) != nil
    }

    private func storedOrDefaultRatio() -> CGFloat {
        guard !config.lockRatio, hasStoredRatio else { return config.defaultRatio }
        let stored = CGFloat(UserDefaults.standard.double(forKey: config.ratioStorageKey))
        return SplitLayoutConfig.clampRatio(stored, fallback: config.defaultRatio)
    }

    private func recordSplitInteraction(controlId: String, trigger: String, ratio: Double) {
        let recorder = activityState.observabilityRecorder ?? ObservabilityLifecycleBridge.shared.recorder
        var meta = activityState.obsEntityContext
        meta["storage_key"] = config.ratioStorageKey
        meta["ratio"] = String(format: "%.3f", ratio)
        meta["trigger"] = trigger
        recorder?.recordClick(
            controlId: controlId,
            surface: activityState.obsScreen.isEmpty ? "review.split" : activityState.obsScreen,
            eventType: .uiClick,
            entityType: "split_container",
            entityId: config.ratioStorageKey.isEmpty ? "split" : config.ratioStorageKey,
            meta: meta
        )
    }

    private func resetDividerToDefault() {
        let safe = config.defaultRatio
        recordSplitInteraction(controlId: "split_divider_reset", trigger: "double_click", ratio: Double(safe))
        cancelPendingPersist()
        suspendedDragRatio = nil
        hasUserDragged = false
        Self.writeRatio(Double(safe), config: config)

        let total = splitView.bounds.width - splitView.dividerThickness
        let target = clampPosition(total * safe, total: total)
        let leftW = splitView.arrangedSubviews.count >= 2 ? splitView.arrangedSubviews[0].frame.width : .nan
        guard total.isFinite, total > 0, target.isFinite, !(leftW.isFinite && abs(leftW - target) < 0.5) else {
            return installRatioConstraint(for: safe)
        }

        removeRatioConstraint()
        applyGeneration &+= 1
        let gen = applyGeneration
        isApplyingRatio = true
        if NSWorkspace.shared.accessibilityDisplayShouldReduceMotion {
            splitView.setPosition(target, ofDividerAt: 0)
            splitView.layoutSubtreeIfNeeded()
            isApplyingRatio = false
            if !hasUserDragged { installRatioConstraint(for: safe) }
            return
        }
        NSAnimationContext.runAnimationGroup({ ctx in
            ctx.duration = 0.18
            ctx.allowsImplicitAnimation = true
            splitView.setPosition(target, ofDividerAt: 0)
            splitView.layoutSubtreeIfNeeded()
        }, completionHandler: { [weak self] in
            Task { @MainActor [weak self] in
                guard let self, self.applyGeneration == gen else { return }
                self.isApplyingRatio = false
                if !self.hasUserDragged { self.installRatioConstraint(for: safe) }
            }
        })
    }
}

private final class ResettableHairlineSplitView: NSSplitView {
    var onDoubleClickDivider: (() -> Void)?
    var onDragEdge: ((_ began: Bool, _ didMove: Bool) -> Void)?
    override var dividerThickness: CGFloat { 1 }
    override var dividerColor: NSColor { DS.Color.nsHairline }

    override func mouseDown(with event: NSEvent) {
        guard subviews.count >= 2, abs(convert(event.locationInWindow, from: nil).x - subviews[0].frame.maxX) <= 6 else {
            return super.mouseDown(with: event)
        }
        if event.clickCount == 2 { return onDoubleClickDivider?() ?? () }
        let startW = subviews[0].frame.width
        onDragEdge?(true, false)
        super.mouseDown(with: event)
        onDragEdge?(false, abs((subviews.count >= 2 ? subviews[0].frame.width : startW) - startW) > 0.5)
    }
}
