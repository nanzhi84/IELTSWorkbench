import AppKit
import QuartzCore
import SwiftUI

public struct SubjectiveReviewSplitShell<Record, Left: View, Right: View, Overlay: View>: View {
    let record: Record?
    let ratioStorageKey: String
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

    public var body: some View {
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
                .background(
                    WindowKeyDownMonitor(isActive: isKeyDownActive, ignoreWhenTextInputFocused: true, handler: onKeyDown)
                        .frame(width: 0, height: 0)
                )
            } else {
                DSEmptyState("暂无记录").background(DS.Color.canvas)
            }
        }
        .environment(\.isIntentRevealActive, isActive)
        .onAppear {
            rightTabStore.onBeforeSwitch = {
                LocalDictionaryPopoverPresenter.shared.dismiss()
                onBeforeTabSwitch()
            }
        }
        .onDisappear { rightTabStore.onBeforeSwitch = nil }
    }
}

public enum SubjectiveReviewRightTab: String, CaseIterable, Identifiable, Hashable, Sendable {
    case modelAnswer
    case diagnosis
    public var id: String { rawValue }
}

@MainActor
public final class SubjectiveReviewRightTabStore: ObservableObject {
    @Published public private(set) var selectedTab: SubjectiveReviewRightTab = .modelAnswer
    public var onBeforeSwitch: (() -> Void)?

    public func select(_ tab: SubjectiveReviewRightTab) {
        guard selectedTab != tab else { return }
        LocalDictionaryPopoverPresenter.shared.dismiss()
        onBeforeSwitch?()
        selectedTab = tab
    }

    public func toggle() { select(selectedTab == .diagnosis ? .modelAnswer : .diagnosis) }
    public func reset() { select(.modelAnswer) }
}

public enum SubjectiveTabMotion {
    public static let duration: Double = 0.22

    public static func indicatorAnimation(reduceMotion: Bool) -> Animation? {
        reduceMotion ? nil : .timingCurve(0.22, 1.0, 0.36, 1.0, duration: duration)
    }

    public static func coreAnimationTimingFunction() -> CAMediaTimingFunction {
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
                        Capsule() // line primitive
                            .fill(DS.Color.ink).frame(height: 2).offset(y: DS.Space.s1)
                            .matchedGeometryEffect(id: "review-pane-tab-indicator", in: indicatorNamespace)
                            .transition(.identity)
                    }
                }
                .padding(.vertical, DS.Space.s1)
                .contentShape(Rectangle())
        }
        .onHover { hovering in
            let next = hovering ? tab : (hoveredTab == tab ? nil : hoveredTab)
            if hoveredTab != next { hoveredTab = next }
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

public struct ReviewRetainedTabStage<Primary: View, Secondary: View>: NSViewRepresentable {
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

    public func makeCoordinator() -> Coordinator { Coordinator() }

    public func makeNSView(context: Context) -> NSView {
        let container = NSView(frame: .zero)
        container.wantsLayer = true
        container.layer?.masksToBounds = true
        let active = environmentIsActive && context.environment.isIntentRevealActive
        context.coordinator.sync(container: container, with: self, isSurfaceActive: active, initial: true)
        return container
    }

    public func updateNSView(_ nsView: NSView, context: Context) {
        let active = environmentIsActive && context.environment.isIntentRevealActive
        context.coordinator.sync(container: nsView, with: self, isSurfaceActive: active, initial: false)
    }

    public static func dismantleNSView(_ nsView: NSView, coordinator: Coordinator) { coordinator.teardown() }

    @MainActor
    public final class Coordinator {
        @MainActor
        private struct Slot<V: View> {
            var host: NSHostingView<RetainedTabHostRoot<V>>?
            var version: AnyHashable?
            var isDirty = false

            mutating func teardown() {
                host?.layer?.removeAllAnimations()
                host?.removeFromSuperview()
                host = nil
                version = nil
                isDirty = false
            }

            mutating func sync(
                targetVersion: AnyHashable, activity: RetainedTabActivityState, builder: () -> V, in container: NSView
            ) -> (coldMounted: Bool, mutated: Bool) {
                if let existing = host {
                    guard isDirty || version != targetVersion else { return (false, false) }
                    existing.rootView = RetainedTabHostRoot(activity: activity, content: builder())
                    version = targetVersion
                    isDirty = false
                    return (false, true)
                }
                let created = NSHostingView(rootView: RetainedTabHostRoot(activity: activity, content: builder()))
                created.frame = container.bounds
                created.autoresizingMask = [.width, .height]
                created.wantsLayer = true
                created.layer?.backgroundColor = NSColor.clear.cgColor
                container.addSubview(created)
                host = created
                version = targetVersion
                isDirty = false
                return (true, false)
            }
        }

        private let activityState = RetainedTabActivityState()
        private var isSurfaceActive = true
        private var primary = Slot<Primary>()
        private var secondary = Slot<Secondary>()
        private var isPrimaryDirty: Bool {
            get { primary.isDirty }
            set { primary.isDirty = newValue }
        }
        private var isSecondaryDirty: Bool {
            get { secondary.isDirty }
            set { secondary.isDirty = newValue }
        }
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
            primary.teardown()
            secondary.teardown()
            currentTab = nil
            lastRecordIdentity = nil
        }

        private func evictInactiveHost() {
            _ = resetTransition()
            if currentTab != .modelAnswer { primary.teardown() }
            if currentTab != .diagnosis { secondary.teardown() }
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

            if !parent.showsPrimary || (recordChanged && targetTab != .modelAnswer) { primary.teardown() }
            if !parent.showsSecondary || (recordChanged && targetTab != .diagnosis) { secondary.teardown() }
            if targetTab != .modelAnswer, parent.showsPrimary, primary.host != nil, primary.version != parent.primaryVersion {
                isPrimaryDirty = true
            }
            if targetTab != .diagnosis, parent.showsSecondary, secondary.host != nil, secondary.version != parent.secondaryVersion {
                isSecondaryDirty = true
            }

            let slotResult: (coldMounted: Bool, mutated: Bool) = switch targetTab {
            case .modelAnswer where parent.showsPrimary:
                primary.sync(targetVersion: parent.primaryVersion, activity: activityState, builder: parent.primary, in: container)
            case .diagnosis where parent.showsSecondary:
                secondary.sync(targetVersion: parent.secondaryVersion, activity: activityState, builder: parent.secondary, in: container)
            default: (false, false)
            }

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
            let fromRest = forceStartFromRest || incoming.isHidden
            let curOutOp = outLayer.presentation()?.opacity ?? Float(outgoing.alphaValue)
            let curOutTx = outLayer.presentation()?.transform ?? outLayer.transform
            let curInOp: Float = fromRest ? 0.0 : (inLayer.presentation()?.opacity ?? Float(incoming.alphaValue))
            let curInTx = fromRest ? CATransform3DMakeTranslation(startX, 0, 0) : (inLayer.presentation()?.transform ?? inLayer.transform)
            let timing = SubjectiveTabMotion.coreAnimationTimingFunction()
            let duration = SubjectiveTabMotion.duration
            outgoing.isHidden = false
            incoming.isHidden = false
            let boundsChanged = incoming.frame != container.bounds
            if boundsChanged { incoming.frame = container.bounds }
            if boundsChanged || incomingNeedsLayout { incoming.layoutSubtreeIfNeeded() }
            container.addSubview(incoming, positioned: .above, relativeTo: outgoing)

            Self.withoutImplicitCA {
                outLayer.removeAllAnimations()
                inLayer.removeAllAnimations()
                outgoing.alphaValue = 0.0
                outLayer.transform = targetOut
                incoming.alphaValue = 1.0
                inLayer.transform = CATransform3DIdentity
            }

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

public struct ReviewCriterionDiagnosisItem: Identifiable, Hashable, Sendable {
    public let id: String
    public let title: String
    public var score: Double? = nil
    public let summary: String
}

public struct ReviewCriteriaDiagnosisList: View {
    let items: [ReviewCriterionDiagnosisItem]
    let clip: ClippableTextContext?

    public var body: some View {
        VStack(alignment: .leading, spacing: DS.Space.s4) {
            ForEach(items) { item in
                VStack(alignment: .leading, spacing: DS.Space.s1) {
                    HStack(alignment: .firstTextBaseline, spacing: DS.Space.s2) {
                        Text(item.title).font(DS.Font.bodyStrong).foregroundStyle(DS.Color.ink)
                        if let score = item.score, score.isFinite {
                            Text(ReviewFormatting.band(score)).font(DS.Font.bodyTabular).foregroundStyle(DS.Color.inkSecondary)
                        }
                    }
                    if let cleaned = item.summary.replacingOccurrences(of: "`", with: "").nonEmptyReview {
                        ClippableText(cleaned, tone: .secondary, clip: clip)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

public struct ReviewNextRuleItem: Identifiable, Hashable, Sendable {
    public let id: String
    public let title: String
    public let detail: String
}

public struct ReviewNextRulesList: View {
    var title = "下次提分"
    let rules: [ReviewNextRuleItem]
    let clip: ClippableTextContext?

    public var body: some View {
        VStack(alignment: .leading, spacing: DS.Space.s4) {
            Text(title).font(DS.Font.title).foregroundStyle(DS.Color.ink)
            VStack(alignment: .leading, spacing: DS.Space.s3) {
                ForEach(Array(rules.enumerated()), id: \.element.id) { idx, rule in
                    HStack(alignment: .top, spacing: DS.Space.s2) {
                        Text("\(idx + 1).")
                            .font(DS.Font.bodyStrongTabular).foregroundStyle(DS.Color.inkSecondary)
                            .lineLimit(1).frame(width: DS.Space.s6, alignment: .leading).fixedSize(horizontal: true, vertical: false)
                        ClippableText(
                            attributed: Self.nsFormattedRuleLine(rule),
                            contentKey: AnyHashable("review-next-rule-\(idx)-\(rule.title)-\(rule.detail)"),
                            menuTitle: "整条", clip: clip
                        )
                    }
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    @MainActor
    public static func nsFormattedRuleLine(_ rule: ReviewNextRuleItem) -> NSAttributedString {
        let title = rule.title.trimmedReviewText
        let detail = rule.detail.trimmedReviewText
        let para = ReviewParagraphStyleCache.style(lineSpacing: DS.Font.lineSpacingBodyMultiline)
        let bodyAttrs: [NSAttributedString.Key: Any] = [.font: DS.Font.nsBody, .foregroundColor: DS.Color.nsInk, .paragraphStyle: para]
        guard !title.isEmpty, !detail.isEmpty else {
            return NSAttributedString(string: title.isEmpty ? detail : title, attributes: bodyAttrs)
        }
        let result = NSMutableAttributedString(
            string: "\(title)：",
            attributes: [.font: DS.Font.nsBodyStrong, .foregroundColor: DS.Color.nsInk, .paragraphStyle: para]
        )
        result.append(NSAttributedString(string: detail, attributes: bodyAttrs))
        return result
    }
}
