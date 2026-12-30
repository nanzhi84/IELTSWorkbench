import AppKit
import Observation
import QuartzCore
import SwiftUI

struct SubjectiveReviewSplitShell<Record, Left: View, Right: View, Overlay: View>: View {
    let record: Record?
    let ratioStorageKey: String
    var emptyMessage = "暂无记录"
    let isActive: Bool
    let isKeyDownActive: Bool
    let leftVersion: (Record) -> AnyHashable
    let rightVersion: (Record) -> AnyHashable
    let rightTabStore: SubjectiveReviewRightTabStore
    let onBeforeTabSwitch: () -> Void
    let onKeyDown: (NSEvent) -> Bool
    @ViewBuilder let left: (Record) -> Left
    @ViewBuilder let right: (Record) -> Right
    @ViewBuilder let overlay: (Record) -> Overlay

    var body: some View {
        Group {
            if let record {
                ZStack(alignment: .topLeading) {
                    ReviewSplitContainer(
                        minLeftWidth: 380, minRightWidth: 380, defaultRatio: DS.Layout.reviewSplitRatio,
                        ratioStorageKey: ratioStorageKey, lockRatio: true, isActive: isActive,
                        leftVersion: leftVersion(record), rightVersion: rightVersion(record),
                        left: { left(record) }, right: { right(record) }
                    )
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    overlay(record)
                }
                .background(DS.Color.canvas)
                .background {
                    WindowKeyDownMonitor(isActive: isKeyDownActive, ignoreWhenTextInputFocused: true, handler: onKeyDown)
                        .frame(width: 0, height: 0)
                }
            } else {
                DSEmptyState(emptyMessage).background(DS.Color.canvas)
            }
        }
        .environment(\.isIntentRevealActive, isActive)
        .onAppear { rightTabStore.onBeforeSwitch = onBeforeTabSwitch }
        .onDisappear { rightTabStore.onBeforeSwitch = nil }
    }
}

enum SubjectiveReviewRightTab: String, CaseIterable, Identifiable, Hashable, Sendable {
    case modelAnswer
    case diagnosis
    var id: String { rawValue }
}

@Observable
@MainActor
final class SubjectiveReviewRightTabStore {
    private(set) var selectedTab: SubjectiveReviewRightTab = .modelAnswer
    @ObservationIgnored var onBeforeSwitch: (() -> Void)?
    @ObservationIgnored var onTabSwitched: ((_ from: SubjectiveReviewRightTab, _ to: SubjectiveReviewRightTab, _ trigger: String) -> Void)?

    func select(_ tab: SubjectiveReviewRightTab) { select(tab, trigger: "tab") }

    func select(_ tab: SubjectiveReviewRightTab, trigger: String) {
        guard selectedTab != tab else { return }
        let previous = selectedTab
        LocalDictionaryPopoverPresenter.shared.dismiss()
        onBeforeSwitch?()
        selectedTab = tab
        onTabSwitched?(previous, tab, trigger)
    }

    func toggle() { select(selectedTab == .diagnosis ? .modelAnswer : .diagnosis, trigger: "score_strip") }
    func reset() { select(.modelAnswer, trigger: "reset") }
}

enum SubjectiveTabMotion {
    static let duration: Double = 0.22

    static func indicatorAnimation(reduceMotion: Bool) -> Animation? {
        reduceMotion ? nil : .timingCurve(0.22, 1.0, 0.36, 1.0, duration: duration)
    }

    static func coreAnimationTimingFunction() -> CAMediaTimingFunction {
        CAMediaTimingFunction(controlPoints: 0.22, 1.0, 0.36, 1.0)
    }
}

public struct ReviewPaneTitleTabs: View {
    var primaryTitle = "示范作答"
    var secondaryTitle = "整场诊断"
    var showsPrimary = true
    var showsSecondary = true
    let selection: SubjectiveReviewRightTab
    let onSelect: (SubjectiveReviewRightTab) -> Void

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Namespace private var indicatorNamespace
    @State private var hoveredTab: SubjectiveReviewRightTab?

    public var body: some View {
        if showsPrimary && showsSecondary {
            HStack(alignment: .center, spacing: DS.Space.s6) {
                tabButton(tab: .modelAnswer, title: primaryTitle)
                tabButton(tab: .diagnosis, title: secondaryTitle)
            }
            .fixedSize()
            .animation(SubjectiveTabMotion.indicatorAnimation(reduceMotion: reduceMotion), value: selection)
        } else if showsPrimary || showsSecondary {
            Text(showsPrimary ? primaryTitle : secondaryTitle).font(DS.Font.title).foregroundStyle(DS.Color.ink).fixedSize()
        }
    }

    private func tabButton(tab: SubjectiveReviewRightTab, title: String) -> some View {
        let isSelected = selection == tab
        let isHovered = hoveredTab == tab
        return DSPressableButton(action: { if selection != tab { onSelect(tab) } }) { isPressed in
            Text(title)
                .font(DS.Font.title)
                .foregroundStyle((isSelected || isHovered || isPressed) ? DS.Color.ink : DS.Color.inkSecondary)
                .opacity(isPressed ? 0.72 : 1.0)
                .animation(DS.Motion.hoverAnimation(reduceMotion: reduceMotion), value: isHovered)
                .fixedSize()
                .overlay(alignment: .bottom) {
                    if isSelected {
                        Capsule()
                            .fill(DS.Color.ink).frame(height: 2).offset(y: DS.Space.s1)
                            .matchedGeometryEffect(id: "review-pane-tab-indicator", in: indicatorNamespace)
                            .transition(.identity)
                    }
                }
                .padding(.vertical, DS.Space.s1)
                .contentShape(Rectangle())
        }
        .onHover { hovering in
            if hovering { hoveredTab = tab } else if hoveredTab == tab { hoveredTab = nil }
        }
        .accessibilityLabel(title)
        .accessibilityAddTraits(isSelected ? .isSelected : [])
    }
}

@MainActor
private final class RetainedTabActivityState: ObservableObject {
    @Published private(set) var isActive = true
    func setActive(_ next: Bool) { if isActive != next { isActive = next } }
}

private struct RetainedTabHostRoot<Content: View>: View {
    @ObservedObject var activity: RetainedTabActivityState
    let content: Content
    var body: some View { content.environment(\.isIntentRevealActive, activity.isActive) }
}

struct ReviewRetainedTabStage<Primary: View, Secondary: View>: NSViewRepresentable {
    let recordIdentity: AnyHashable
    let activeTab: SubjectiveReviewRightTab
    let showsPrimary: Bool
    let showsSecondary: Bool
    let primaryVersion: AnyHashable
    let secondaryVersion: AnyHashable
    let reduceMotion: Bool
    @ViewBuilder let primary: () -> Primary
    @ViewBuilder let secondary: () -> Secondary

    @Environment(\.isIntentRevealActive) private var environmentIsActive

    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeNSView(context: Context) -> NSView {
        let container = NSView(frame: .zero)
        container.wantsLayer = true
        container.layer?.masksToBounds = true
        context.coordinator.sync(container: container, with: self, isSurfaceActive: environmentIsActive, initial: true)
        return container
    }

    func updateNSView(_ nsView: NSView, context: Context) {
        context.coordinator.sync(container: nsView, with: self, isSurfaceActive: environmentIsActive, initial: false)
    }

    static func dismantleNSView(_ nsView: NSView, coordinator: Coordinator) { coordinator.teardown() }

    @MainActor
    final class Coordinator {
        @MainActor
        private struct Slot<V: View> {
            var host: NSHostingView<RetainedTabHostRoot<V>>?
            var version: AnyHashable?

            mutating func teardown(dirty: inout Bool) {
                host?.layer?.removeAllAnimations()
                host?.removeFromSuperview()
                host = nil
                version = nil
                dirty = false
            }

            mutating func reconcile(
                isActive: Bool, shows: Bool, recordChanged: Bool, targetVersion: AnyHashable,
                dirty: inout Bool, activity: RetainedTabActivityState, builder: () -> V, in container: NSView
            ) -> (coldMounted: Bool, mutated: Bool) {
                if !shows || (recordChanged && !isActive) {
                    teardown(dirty: &dirty)
                    return (false, false)
                }
                guard isActive else {
                    if host != nil, version != targetVersion { dirty = true }
                    return (false, false)
                }
                let coldMounted: Bool
                if let existing = host {
                    guard dirty || version != targetVersion else { return (false, false) }
                    existing.rootView = RetainedTabHostRoot(activity: activity, content: builder())
                    coldMounted = false
                } else {
                    let created = NSHostingView(rootView: RetainedTabHostRoot(activity: activity, content: builder()))
                    created.frame = container.bounds
                    created.autoresizingMask = [.width, .height]
                    created.wantsLayer = true
                    created.layer?.backgroundColor = NSColor.clear.cgColor
                    container.addSubview(created)
                    host = created
                    coldMounted = true
                }
                version = targetVersion
                dirty = false
                return (coldMounted, !coldMounted)
            }
        }

        private let activityState = RetainedTabActivityState()
        private var isSurfaceActive = true
        private var primary = Slot<Primary>()
        private var secondary = Slot<Secondary>()
        private var isPrimaryDirty = false
        private var isSecondaryDirty = false
        private var lastRecordIdentity: AnyHashable?
        private var currentTab: SubjectiveReviewRightTab?
        private var transitionGeneration: UInt64 = 0
        private var isTransitionInFlight = false
        private var evictionToken: ViewsMemoryEvictionToken?

        init() {
            evictionToken = ViewsMemoryCacheRegistry.shared.registerMainActorEvictionHandler { [weak self] in
                self?.evictInactiveHost()
            }
        }

        private static func withoutImplicitCA(_ updates: () -> Void) {
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            updates()
            CATransaction.commit()
        }

        private static func resetLayer(_ view: NSView?, visible: Bool, alpha: CGFloat) {
            view?.layer?.removeAllAnimations()
            view?.layer?.transform = CATransform3DIdentity
            view?.alphaValue = alpha
            view?.isHidden = !visible
        }

        private func resetTransition(inFlight: Bool = false) -> UInt64 {
            transitionGeneration &+= 1
            isTransitionInFlight = inFlight
            return transitionGeneration
        }

        fileprivate func teardown() {
            _ = resetTransition()
            evictionToken?.cancel()
            evictionToken = nil
            primary.teardown(dirty: &isPrimaryDirty)
            secondary.teardown(dirty: &isSecondaryDirty)
            currentTab = nil
            lastRecordIdentity = nil
        }

        private func evictInactiveHost() {
            _ = resetTransition()
            if currentTab != .modelAnswer { primary.teardown(dirty: &isPrimaryDirty) }
            if currentTab != .diagnosis { secondary.teardown(dirty: &isSecondaryDirty) }
            if let tab = currentTab { Self.withoutImplicitCA { Self.resetLayer(hostView(for: tab), visible: true, alpha: 1.0) } }
        }

        fileprivate func sync(
            container: NSView, with parent: ReviewRetainedTabStage<Primary, Secondary>,
            isSurfaceActive: Bool, initial: Bool
        ) {
            if initial {
                self.isSurfaceActive = isSurfaceActive
                activityState.setActive(isSurfaceActive)
            } else if self.isSurfaceActive != isSurfaceActive {
                self.isSurfaceActive = isSurfaceActive
                DispatchQueue.main.async { [weak self] in
                    if let self { self.activityState.setActive(self.isSurfaceActive) }
                }
            }

            let recordChanged = lastRecordIdentity != parent.recordIdentity
            lastRecordIdentity = parent.recordIdentity
            let targetTab: SubjectiveReviewRightTab = (parent.showsPrimary && parent.showsSecondary)
                ? parent.activeTab : (parent.showsPrimary ? .modelAnswer : .diagnosis)

            let primaryRes = primary.reconcile(
                isActive: targetTab == .modelAnswer, shows: parent.showsPrimary, recordChanged: recordChanged,
                targetVersion: parent.primaryVersion, dirty: &isPrimaryDirty,
                activity: activityState, builder: parent.primary, in: container
            )
            let secondaryRes = secondary.reconcile(
                isActive: targetTab == .diagnosis, shows: parent.showsSecondary, recordChanged: recordChanged,
                targetVersion: parent.secondaryVersion, dirty: &isSecondaryDirty,
                activity: activityState, builder: parent.secondary, in: container
            )
            let slotResult = targetTab == .modelAnswer ? primaryRes : secondaryRes

            let previousTab = currentTab
            currentTab = targetTab
            let shouldAnimate = !initial && !recordChanged && !parent.reduceMotion
                && previousTab != nil && previousTab != targetTab && primary.host != nil && secondary.host != nil
            if shouldAnimate, let prev = previousTab {
                animateTransition(
                    in: container, from: prev, to: targetTab,
                    incomingNeedsLayout: slotResult.mutated, coldMount: slotResult.coldMounted
                )
            } else if !(!initial && !recordChanged && previousTab == targetTab && isTransitionInFlight) {
                applyImmediate(in: container, activeTab: targetTab)
            }
        }

        private func hostView(for tab: SubjectiveReviewRightTab) -> NSView? {
            tab == .modelAnswer ? primary.host : secondary.host
        }

        private func applyImmediate(in container: NSView, activeTab: SubjectiveReviewRightTab) {
            _ = resetTransition()
            for tab in SubjectiveReviewRightTab.allCases {
                guard let view = hostView(for: tab) else { continue }
                let isActive = tab == activeTab
                Self.resetLayer(view, visible: isActive, alpha: isActive ? 1.0 : 0.0)
                if isActive {
                    if view.frame != container.bounds { view.frame = container.bounds }
                    if container.subviews.last !== view { container.addSubview(view, positioned: .above, relativeTo: nil) }
                }
            }
        }

        private func animateTransition(
            in container: NSView, from outgoingTab: SubjectiveReviewRightTab, to incomingTab: SubjectiveReviewRightTab,
            incomingNeedsLayout: Bool, coldMount: Bool, forceStartFromRest: Bool = false
        ) {
            guard let outgoing = hostView(for: outgoingTab), let incoming = hostView(for: incomingTab),
                  let outLayer = outgoing.layer, let inLayer = incoming.layer else {
                applyImmediate(in: container, activeTab: incomingTab)
                return
            }
            let expectedGen = resetTransition(inFlight: true)
            let startX: CGFloat = incomingTab == .diagnosis ? DS.Space.s2 : -DS.Space.s2
            if coldMount {
                Self.withoutImplicitCA {
                    Self.resetLayer(incoming, visible: true, alpha: 0.0)
                    if incoming.frame != container.bounds { incoming.frame = container.bounds }
                    inLayer.transform = CATransform3DMakeTranslation(startX, 0, 0)
                    outgoing.isHidden = false
                }
                DispatchQueue.main.async { [weak self, weak container] in
                    guard let self, let container, self.transitionGeneration == expectedGen, self.currentTab == incomingTab else { return }
                    self.animateTransition(
                        in: container, from: outgoingTab, to: incomingTab,
                        incomingNeedsLayout: false, coldMount: false, forceStartFromRest: true
                    )
                }
                return
            }

            let targetOut = CATransform3DMakeTranslation(-startX * 0.75, 0, 0)
            func layerState(_ view: NSView, _ layer: CALayer, fromRest: Bool) -> (Float, CATransform3D) {
                fromRest ? (0, CATransform3DMakeTranslation(startX, 0, 0))
                    : (layer.presentation()?.opacity ?? Float(view.alphaValue), layer.presentation()?.transform ?? layer.transform)
            }
            let (curOutOp, curOutTx) = layerState(outgoing, outLayer, fromRest: false)
            let (curInOp, curInTx) = layerState(incoming, inLayer, fromRest: forceStartFromRest || incoming.isHidden)
            let timing = SubjectiveTabMotion.coreAnimationTimingFunction()
            let duration = SubjectiveTabMotion.duration
            Self.withoutImplicitCA {
                Self.resetLayer(outgoing, visible: true, alpha: 0.0)
                outLayer.transform = targetOut
                Self.resetLayer(incoming, visible: true, alpha: 1.0)
            }
            let boundsChanged = incoming.frame != container.bounds
            if boundsChanged { incoming.frame = container.bounds }
            if boundsChanged || incomingNeedsLayout { incoming.layoutSubtreeIfNeeded() }
            container.addSubview(incoming, positioned: .above, relativeTo: outgoing)

            CATransaction.begin()
            CATransaction.setAnimationDuration(duration)
            CATransaction.setAnimationTimingFunction(timing)
            CATransaction.setCompletionBlock { [weak self, weak outgoing, weak incoming] in
                MainActor.assumeIsolated {
                    guard let self, self.transitionGeneration == expectedGen else { return }
                    self.isTransitionInFlight = false
                    Self.withoutImplicitCA {
                        Self.resetLayer(outgoing, visible: false, alpha: 0.0)
                        Self.resetLayer(incoming, visible: true, alpha: 1.0)
                    }
                }
            }
            for (layer, opFrom, opTo, txFrom, txTo) in [
                (outLayer, curOutOp, Float(0), curOutTx, targetOut),
                (inLayer, curInOp, Float(1), curInTx, CATransform3DIdentity),
            ] {
                for (path, from, to, key) in [
                    ("opacity", opFrom as Any, opTo as Any, "tabFade"),
                    ("transform", NSValue(caTransform3D: txFrom) as Any, NSValue(caTransform3D: txTo) as Any, "tabSlide"),
                ] {
                    let anim = CABasicAnimation(keyPath: path)
                    anim.fromValue = from
                    anim.toValue = to
                    anim.duration = duration
                    anim.timingFunction = timing
                    layer.add(anim, forKey: key)
                }
            }
            CATransaction.commit()
        }
    }
}

struct ReviewCriterionDiagnosisItem: Identifiable, Hashable, Sendable {
    let id: String
    let title: String
    var score: Double? = nil
    let summary: String
}

struct ReviewCriteriaDiagnosisList: View {
    let items: [ReviewCriterionDiagnosisItem]
    let clip: ClippableTextContext

    var body: some View {
        VStack(alignment: .leading, spacing: DS.Space.s4) {
            ForEach(items) { item in
                VStack(alignment: .leading, spacing: DS.Space.s1) {
                    HStack(alignment: .firstTextBaseline, spacing: DS.Space.s2) {
                        Text(item.title).font(DS.Font.bodyStrong).foregroundStyle(DS.Color.ink)
                        if let score = item.score, score.isFinite {
                            Text(ReviewFormatting.band(score)).font(DS.Font.bodyTabular).foregroundStyle(DS.Color.inkSecondary)
                        }
                    }
                    if let cleaned = item.summary.replacingOccurrences(of: "`", with: "").dsNonEmpty {
                        ClippableText(cleaned, tone: .secondary, clip: clip)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

struct ReviewNextRuleItem: Identifiable, Hashable, Sendable {
    let id: String
    let title: String
    let detail: String
}

struct ReviewNextRulesList: View {
    let rules: [ReviewNextRuleItem]
    let clip: ClippableTextContext

    var body: some View {
        VStack(alignment: .leading, spacing: DS.Space.s4) {
            Text("下次提分").font(DS.Font.title).foregroundStyle(DS.Color.ink)
            VStack(alignment: .leading, spacing: DS.Space.s3) {
                ForEach(Array(rules.enumerated()), id: \.element.id) { idx, rule in
                    let title = rule.title.dsTrimmed
                    let detail = rule.detail.dsTrimmed
                    let hasBoth = !title.isEmpty && !detail.isEmpty
                    HStack(alignment: .top, spacing: DS.Space.s2) {
                        Text("\(idx + 1).")
                            .font(DS.Font.bodyStrongTabular).foregroundStyle(DS.Color.inkSecondary)
                            .lineLimit(1).frame(width: DS.Space.s6, alignment: .leading).fixedSize(horizontal: true, vertical: false)
                        ClippableText(
                            attributed: DiagnosisFormatter.nsRunInAttributed(
                                lead: hasBoth ? "\(title)：" : nil,
                                rest: hasBoth ? detail : (title.isEmpty ? detail : title),
                                secondaryRest: false
                            ),
                            contentKey: AnyHashable("review-next-rule-\(idx)-\(rule.title)-\(rule.detail)"),
                            menuTitle: "整条", clip: clip
                        )
                    }
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}
