import SwiftUI

public struct ReviewSentenceFixItem: Identifiable, Hashable, Sendable {
    public let id: String
    public let category: String
    public let original: String
    public var replacement = ""
    public var isHighlightOnly = false
    public var tip = ""
    public var note = ""
    public var canClip = false
}

public struct ReviewSentenceFixList: View {
    public let items: [ReviewSentenceFixItem]
    public let clipContext: ClippableTextContext
    public var focusCoordinator: ScrollReadingFocusCoordinator? = nil
    public var onClipItem: ((ReviewSentenceFixItem) -> Void)? = nil

    private var railWidth: CGFloat {
        let maxChars = items.map(\.category.count).max() ?? 0
        return maxChars >= 4 ? DS.Space.s16 : (maxChars >= 3 ? DS.Space.hangingGutter : DS.Space.s9)
    }

    public var body: some View {
        let resolvedRailWidth = railWidth
        VStack(alignment: .leading, spacing: DS.Space.s4) {
            ForEach(items) { item in
                ReviewSentenceFixRowView(
                    item: item,
                    railWidth: resolvedRailWidth,
                    clipContext: clipContext,
                    focusCoordinator: focusCoordinator,
                    onClipItem: onClipItem
                )
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

private struct ReviewSentenceFixRowView: View {
    let item: ReviewSentenceFixItem
    let railWidth: CGFloat
    let clipContext: ClippableTextContext
    let focusCoordinator: ScrollReadingFocusCoordinator?
    let onClipItem: ((ReviewSentenceFixItem) -> Void)?

    @Environment(\.isIntentRevealActive) private var isSurfaceActive
    @State private var isHovered = false

    var body: some View {
        let cleanOriginal = item.original.dsTrimmed
        let cleanReplacement = item.replacement.dsTrimmed
        let cleanTip = item.tip.dsTrimmed
        let cleanNote = item.note.dsTrimmed
        let hasDiffHeader = !cleanOriginal.isEmpty || !cleanReplacement.isEmpty
        let showsClip = item.canClip && onClipItem != nil
        let isRowHovered = showsClip && isSurfaceActive && isHovered
        let contentSignature = ReviewFixRowLayout.ContentSignature(
            category: item.category,
            original: cleanOriginal,
            replacement: cleanReplacement,
            isHighlightOnly: item.isHighlightOnly,
            tip: cleanTip,
            note: cleanNote,
            showsClip: showsClip
        )

        let rowContent = ReviewFixRowLayout(railWidth: railWidth, contentSignature: contentSignature) {
            Text(item.category).font(DS.Font.bodyStrong).foregroundStyle(DS.Color.inkSecondary)
                .lineLimit(1).frame(maxWidth: .infinity, alignment: .leading)
            VStack(alignment: .leading, spacing: DS.Space.s2) {
                if hasDiffHeader {
                    rowLine(showsClip: showsClip, isRowHovered: isRowHovered) {
                        ReviewFixDiffHeader(original: cleanOriginal, replacement: cleanReplacement, isHighlightOnly: item.isHighlightOnly)
                    }
                }
                if !cleanTip.isEmpty || !cleanNote.isEmpty {
                    VStack(alignment: .leading, spacing: DS.Space.s1) {
                        if !cleanTip.isEmpty {
                            rowLine(showsClip: !hasDiffHeader && showsClip, isRowHovered: isRowHovered) {
                                ClippableText(cleanTip, menuTitle: "要点", clip: clipContext)
                            }
                        }
                        if !cleanNote.isEmpty {
                            rowLine(showsClip: !hasDiffHeader && cleanTip.isEmpty && showsClip, isRowHovered: isRowHovered) {
                                ClippableText(cleanNote, tone: .secondary, clip: clipContext)
                            }
                        }
                    }
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .frame(maxWidth: .infinity, alignment: .leading)

        if showsClip {
            rowContent
                .contentShape(Rectangle())
                .onHover { hovering in
                    let next = isSurfaceActive && hovering
                    if isHovered != next { isHovered = next }
                }
                .onChange(of: isSurfaceActive) { _, active in
                    if !active && isHovered { isHovered = false }
                }
        } else {
            rowContent
        }
    }

    private func rowLine<Content: View>(
        showsClip: Bool, isRowHovered: Bool, @ViewBuilder content: () -> Content
    ) -> some View {
        HStack(alignment: .top, spacing: DS.Space.s2) {
            content().frame(maxWidth: .infinity, alignment: .leading)
            if showsClip, let onClipItem {
                let clipPhrase = item.replacement.dsTrimmed.isEmpty ? item.original.dsTrimmed : item.replacement.dsTrimmed
                let isClipped = clipContext.isPhraseClipped(clipPhrase)
                DSIconButton(
                    isClipped ? .frame5Filled : .frame5,
                    label: isClipped ? "取消收录" : "收入词句",
                    tooltip: isClipped ? "取消收录" : "收入词句",
                    layout: .flushSlot,
                    isActive: isClipped
                ) { onClipItem(item) }
                    .intentReveal(isVisible: isRowHovered || isClipped, suppressedBy: focusCoordinator)
            }
        }
    }
}

private struct ReviewFixDiffHeader: View {
    let original: String
    let replacement: String
    let isHighlightOnly: Bool

    var body: some View {
        if !original.isEmpty && !replacement.isEmpty {
            ViewThatFits(in: .horizontal) {
                HStack(alignment: .center, spacing: DS.Space.s2) {
                    Text(original).font(DS.Font.body).textMark(.deleted).lineLimit(1).fixedSize(horizontal: true, vertical: false)
                    Reicon(.arrowRight5, size: .inline, color: DS.Color.inkSecondary).fixedSize()
                    Text(replacement).font(DS.Font.bodyStrong).foregroundStyle(DS.Color.accent)
                        .lineLimit(1).fixedSize(horizontal: true, vertical: false)
                }
                VStack(alignment: .leading, spacing: DS.Space.s1) {
                    multilineBlock(Text(original).font(DS.Font.body).textMark(.deleted))
                    replacementLine
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        } else if !replacement.isEmpty {
            replacementLine
        } else if !original.isEmpty {
            multilineBlock(Group {
                if isHighlightOnly { Text(original).font(DS.Font.bodyStrong).foregroundStyle(DS.Color.ink) }
                else { Text(original).font(DS.Font.body).textMark(.deleted) }
            })
        }
    }

    private var replacementLine: some View {
        HStack(alignment: .top, spacing: DS.Space.s1) {
            Reicon(.arrowRight5, size: .inline, color: DS.Color.inkSecondary)
                .frame(width: DS.Space.s4, height: DS.Font.lh20, alignment: .center).fixedSize()
            multilineBlock(Text(replacement).font(DS.Font.bodyStrong).foregroundStyle(DS.Color.accent))
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func multilineBlock<V: View>(_ view: V) -> some View {
        view.lineSpacing(DS.Font.lineSpacingBodyMultiline).multilineTextAlignment(.leading)
            .fixedSize(horizontal: false, vertical: true).frame(maxWidth: .infinity, alignment: .leading)
    }
}

public struct ReviewFixRowLayout: Layout {
    public struct ContentSignature: Equatable {
        public let category: String
        public let original: String
        public let replacement: String
        public let isHighlightOnly: Bool
        public let tip: String
        public let note: String
        public let showsClip: Bool

        public init(
            category: String = "",
            original: String = "",
            replacement: String = "",
            isHighlightOnly: Bool = false,
            tip: String = "",
            note: String = "",
            showsClip: Bool = false
        ) {
            self.category = category
            self.original = original
            self.replacement = replacement
            self.isHighlightOnly = isHighlightOnly
            self.tip = tip
            self.note = note
            self.showsClip = showsClip
        }
    }

    fileprivate struct StructuralSignature: Equatable {
        let railWidth: CGFloat
        let content: ContentSignature
        let subviewCount: Int
    }

    public let railWidth: CGFloat
    public var contentSignature: ContentSignature

    public init(railWidth: CGFloat, contentSignature: ContentSignature = ContentSignature()) {
        self.railWidth = railWidth
        self.contentSignature = contentSignature
    }

    public struct Cache {
        fileprivate var signature: StructuralSignature?
        fileprivate var measuredWidth: CGFloat = -1
        public fileprivate(set) var isStacked = false
        fileprivate var labelSize: CGSize = .zero
        fileprivate var bodySize: CGSize = .zero
        fileprivate var totalSize: CGSize = .zero
        public fileprivate(set) var measureCount = 0
    }

    private func currentSignature(subviewCount: Int) -> StructuralSignature {
        StructuralSignature(railWidth: railWidth, content: contentSignature, subviewCount: subviewCount)
    }

    public func makeCache(subviews: Subviews) -> Cache {
        Cache(signature: currentSignature(subviewCount: subviews.count))
    }

    public func updateCache(_ cache: inout Cache, subviews: Subviews) {
        let nextSignature = currentSignature(subviewCount: subviews.count)
        guard cache.signature != nextSignature else { return }
        cache.signature = nextSignature
        cache.measuredWidth = -1
    }

    public func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout Cache) -> CGSize {
        guard subviews.count >= 2 else { return .zero }
        let raw = proposal.width ?? 420
        let width = max(0, raw.isFinite ? raw : 420)
        guard width > 0 else { return .zero }
        ensureMeasured(width: width, subviews: subviews, cache: &cache)
        return cache.totalSize
    }

    public func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout Cache) {
        guard subviews.count >= 2, bounds.width > 0 else { return }
        ensureMeasured(width: bounds.width, subviews: subviews, cache: &cache)
        let labelW = cache.isStacked ? bounds.width : railWidth
        let bodyW = cache.isStacked ? bounds.width : max(0, bounds.width - railWidth - DS.Space.s3)
        let bodyOrigin = cache.isStacked
            ? CGPoint(x: bounds.minX, y: bounds.minY + cache.labelSize.height + DS.Space.s1)
            : CGPoint(x: bounds.minX + railWidth + DS.Space.s3, y: bounds.minY)
        subviews[0].place(at: bounds.origin, anchor: .topLeading, proposal: .init(width: labelW, height: cache.labelSize.height))
        subviews[1].place(at: bodyOrigin, anchor: .topLeading, proposal: .init(width: bodyW, height: cache.bodySize.height))
    }

    private func ensureMeasured(width: CGFloat, subviews: Subviews, cache: inout Cache) {
        let nextSignature = currentSignature(subviewCount: subviews.count)
        guard cache.signature != nextSignature || abs(cache.measuredWidth - width) >= 0.01 else { return }
        let isStacked = width < 320
        let labelSize = subviews[0].sizeThatFits(.init(width: isStacked ? width : railWidth, height: nil))
        let bodySize = subviews[1].sizeThatFits(.init(width: isStacked ? width : max(0, width - railWidth - DS.Space.s3), height: nil))
        let totalH = isStacked ? (labelSize.height + DS.Space.s1 + bodySize.height) : max(labelSize.height, bodySize.height)
        cache = Cache(
            signature: nextSignature,
            measuredWidth: width, isStacked: isStacked, labelSize: labelSize,
            bodySize: bodySize, totalSize: CGSize(width: width, height: totalH),
            measureCount: cache.measureCount + 1
        )
    }
}
