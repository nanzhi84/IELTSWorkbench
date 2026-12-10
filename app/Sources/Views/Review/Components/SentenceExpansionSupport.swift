import AppKit
import SwiftUI

public struct SentenceScrollRequest: Equatable, Hashable {
    public let scope: AnyHashable
    public let index: Int
    public var token = UUID()
}

@MainActor
public final class ReviewSentenceExpansionStore: ObservableObject {
    private var expandedByScope: [AnyHashable: Set<Int>] = [:]
    private var _scrollRequest: SentenceScrollRequest?
    public private(set) var lastFocusedIndex: [AnyHashable: Int] = [:]
    public var scrollRequest: SentenceScrollRequest? { _scrollRequest }

    public func expandedIndices(in scope: AnyHashable, defaultIndex: Int?) -> Set<Int> {
        expandedByScope[scope] ?? defaultIndex.map { [$0] } ?? []
    }

    public func expandedCount(in scope: AnyHashable, defaultIndex: Int?) -> Int {
        expandedIndices(in: scope, defaultIndex: defaultIndex).count
    }

    public func toggle(_ index: Int, in scope: AnyHashable, defaultIndex: Int?) {
        var current = expandedIndices(in: scope, defaultIndex: defaultIndex)
        let didInsert = current.remove(index) == nil
        if didInsert { current.insert(index) }
        objectWillChange.send()
        expandedByScope[scope] = current
        if didInsert { lastFocusedIndex[scope] = index }
        else if current.isEmpty { lastFocusedIndex.removeValue(forKey: scope) }
        else if lastFocusedIndex[scope] == index || lastFocusedIndex[scope] == nil {
            lastFocusedIndex[scope] = Self.nearestIndex(to: index, in: current)
        }
    }

    @discardableResult
    public func collapseAll(in scope: AnyHashable, defaultIndex: Int?) -> Bool {
        guard !expandedIndices(in: scope, defaultIndex: defaultIndex).isEmpty else { return false }
        objectWillChange.send()
        expandedByScope[scope] = []
        lastFocusedIndex.removeValue(forKey: scope)
        return true
    }

    @discardableResult
    public func step(delta: Int, expandableIndices: [Int], in scope: AnyHashable, defaultIndex: Int?) -> Int? {
        guard !expandableIndices.isEmpty else { return nil }
        let current = expandedIndices(in: scope, defaultIndex: defaultIndex)
        let anchorPos: Int? = if current.isEmpty { nil }
        else if let f = lastFocusedIndex[scope], current.contains(f), let pos = expandableIndices.firstIndex(of: f) { pos }
        else { delta >= 0 ? expandableIndices.lastIndex(where: current.contains) : expandableIndices.firstIndex(where: current.contains) }
        let targetIndex = anchorPos.map { expandableIndices[min(max(0, $0 + delta), expandableIndices.count - 1)] } ?? expandableIndices[0]
        objectWillChange.send()
        expandedByScope[scope] = [targetIndex]
        lastFocusedIndex[scope] = targetIndex
        _scrollRequest = SentenceScrollRequest(scope: scope, index: targetIndex)
        return targetIndex
    }

    public func reconcile(in scope: AnyHashable, validExpandableIndices: [Int], defaultIndex: Int?) {
        guard let existing = expandedByScope[scope] else { return }
        let validSet = Set(validExpandableIndices)
        var next = existing.intersection(validSet)
        if !existing.isEmpty && next.isEmpty, let defaultIndex, validSet.contains(defaultIndex) { next = [defaultIndex] }
        let nextFocused: Int? = if let focused = lastFocusedIndex[scope], next.contains(focused) { focused }
        else if next.isEmpty { nil }
        else if let prev = lastFocusedIndex[scope] { Self.nearestIndex(to: prev, in: next) }
        else { next.max() }
        guard next != existing || lastFocusedIndex[scope] != nextFocused else { return }
        if next != existing { objectWillChange.send() }
        expandedByScope[scope] = next
        lastFocusedIndex[scope] = nextFocused
    }

    public func resetAll() {
        guard !expandedByScope.isEmpty || !lastFocusedIndex.isEmpty || _scrollRequest != nil else { return }
        objectWillChange.send()
        expandedByScope.removeAll(keepingCapacity: false)
        lastFocusedIndex.removeAll(keepingCapacity: false)
        _scrollRequest = nil
    }

    private static func nearestIndex(to target: Int, in indices: Set<Int>) -> Int? {
        indices.min { (abs($0 - target), $0) < (abs($1 - target), $1) }
    }
}

public enum SentenceExpansionMotion {
    public static func toggleAnimation(reduceMotion: Bool) -> Animation? {
        reduceMotion ? nil : .snappy(duration: 0.24, extraBounce: 0)
    }

    public static func scrollAnimation(reduceMotion: Bool) -> Animation? {
        reduceMotion ? nil : .easeOut(duration: 0.20)
    }
}

public struct SentenceRevealDrawer<Content: View>: View {
    private let isExpanded: Bool
    private let content: () -> Content

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.isIntentRevealActive) private var isSurfaceActive
    @State private var isMounted: Bool
    @State private var revealProgress: CGFloat
    @State private var targetExpanded: Bool
    @State private var transitionGeneration: UInt64 = 0

    init(isExpanded: Bool, @ViewBuilder content: @escaping () -> Content) {
        self.isExpanded = isExpanded
        self.content = content
        _isMounted = State(initialValue: isExpanded)
        _revealProgress = State(initialValue: isExpanded ? 1 : 0)
        _targetExpanded = State(initialValue: isExpanded)
    }

    public var body: some View {
        Group {
            if isMounted {
                let clamped = min(max(revealProgress, 0), 1)
                SentenceRevealHeightLayout(progress: clamped) { VStack(alignment: .leading, spacing: 0) { content() } }
                    .opacity(Double(clamped))
                    .clipped()
                    .allowsHitTesting(isExpanded)
                    .accessibilityHidden(!isExpanded)
                    .transition(.identity)
            }
        }
        .onChange(of: isExpanded) { _, next in handleExpansionChange(next) }
        .onChange(of: isSurfaceActive) { _, active in if !active { snap(to: targetExpanded) } }
        .onDisappear {
            transitionGeneration &+= 1
            if !targetExpanded && isMounted { snap(to: false) }
        }
    }

    private func handleExpansionChange(_ nextExpanded: Bool) {
        transitionGeneration &+= 1
        let expectedGen = transitionGeneration
        targetExpanded = nextExpanded
        guard let animation = isSurfaceActive ? SentenceExpansionMotion.toggleAnimation(reduceMotion: reduceMotion) : nil else {
            snap(to: nextExpanded)
            return
        }
        if nextExpanded {
            if !isMounted {
                reviewWithoutAnimation {
                    revealProgress = 0
                    isMounted = true
                }
                DispatchQueue.main.async {
                    guard transitionGeneration == expectedGen, targetExpanded else { return }
                    withAnimation(animation) { revealProgress = 1 }
                }
            } else {
                withAnimation(animation) { revealProgress = 1 }
            }
        } else if isMounted {
            if revealProgress <= 0.001 {
                snap(to: false)
                return
            }
            withAnimation(animation, completionCriteria: .logicallyComplete) { revealProgress = 0 } completion: {
                guard transitionGeneration == expectedGen, !targetExpanded else { return }
                reviewWithoutAnimation { isMounted = false }
            }
        }
    }

    private func snap(to expanded: Bool) {
        transitionGeneration &+= 1
        reviewWithoutAnimation {
            isMounted = expanded
            revealProgress = expanded ? 1 : 0
        }
    }
}

private struct SentenceRevealHeightLayout: Layout {
    struct Cache {
        var measuredWidth: CGFloat?
        var measuredSize: CGSize = .zero
    }

    var progress: CGFloat
    var animatableData: CGFloat {
        get { progress }
        set { progress = newValue }
    }

    func makeCache(subviews: Subviews) -> Cache { Cache() }
    func updateCache(_ cache: inout Cache, subviews: Subviews) { cache.measuredWidth = nil }

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout Cache) -> CGSize {
        guard let first = subviews.first else { return .zero }
        let full = resolvedFullSize(proposedWidth: proposal.width, subview: first, cache: &cache)
        let scaledH = full.height * min(max(progress, 0), 1)
        return CGSize(width: full.width.isFinite ? max(0, full.width) : 0, height: scaledH.isFinite ? max(0, scaledH) : 0)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout Cache) {
        guard let first = subviews.first else { return }
        let full = resolvedFullSize(proposedWidth: bounds.width, subview: first, cache: &cache)
        first.place(at: bounds.origin, anchor: .topLeading, proposal: .init(width: bounds.width, height: full.height))
    }

    private func resolvedFullSize(proposedWidth: CGFloat?, subview: LayoutSubview, cache: inout Cache) -> CGSize {
        if let width = proposedWidth, let cached = cache.measuredWidth, abs(cached - width) < 0.25, cache.measuredSize.height > 0 {
            return cache.measuredSize
        }
        let size = subview.sizeThatFits(.init(width: proposedWidth, height: nil))
        if let width = proposedWidth, width.isFinite, width > 0 {
            cache.measuredWidth = width
            cache.measuredSize = size
        }
        return size
    }
}
