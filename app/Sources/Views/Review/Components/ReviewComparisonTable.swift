import AppKit
import IELTSData
import SwiftUI

public struct ReviewComparisonRow: Hashable, Identifiable, Sendable {
    public let id: Int
    public let left: String
    public let right: String
}

public struct ReviewComparisonTable<Accessory: View>: View, Equatable {
    let leftHeader: String
    let rightHeader: String
    let rows: [ReviewComparisonRow]
    let clip: ClippableTextContext
    let leftMenuTitle: String
    let rightMenuTitle: String
    var showsLeadBar = true
    var showsHeader = true
    let onTapRow: ((ReviewComparisonRow) -> Void)?
    @ViewBuilder let accessory: (ReviewComparisonRow, Bool) -> Accessory

    @Environment(\.isIntentRevealActive) private var isSurfaceActive
    @Environment(\.observabilityRecorder) private var envRecorder
    @Environment(\.obsScreen) private var obsScreen
    @Environment(\.obsEntityContext) private var obsEntityContext
    @StateObject private var hoverStoreBox = UnobservedBox(ComparisonRowHoverStore())

    private var hoverStore: ComparisonRowHoverStore { hoverStoreBox.value }
    private var hasAccessory: Bool { Accessory.self != EmptyView.self }

    public static func == (lhs: ReviewComparisonTable, rhs: ReviewComparisonTable) -> Bool {
        lhs.leftHeader == rhs.leftHeader && lhs.rightHeader == rhs.rightHeader && lhs.rows == rhs.rows
            && lhs.leftMenuTitle == rhs.leftMenuTitle && lhs.rightMenuTitle == rhs.rightMenuTitle
            && lhs.showsLeadBar == rhs.showsLeadBar && lhs.showsHeader == rhs.showsHeader
            && (lhs.onTapRow != nil) == (rhs.onTapRow != nil) && lhs.clip.isStructurallyEqual(to: rhs.clip)
    }

    public var body: some View {
        Group {
            if showsLeadBar {
                ReviewLeadBarLayout {
                    Capsule().fill(DS.Color.chartMuted).frame(width: 2)
                    tableGrid
                }
            } else {
                tableGrid
            }
        }
        .reviewLeadingFill()
        .onChange(of: isSurfaceActive) { _, active in if !active { hoverStore.clearAll() } }
        .onChange(of: rows) { _, nextRows in hoverStore.prune(keeping: Set(nextRows.map(\.id))) }
    }

    private var tableGrid: some View {
        let store = hoverStore
        return ParaphraseTableLayout(
            showsHeader: showsHeader,
            headerLeft: leftHeader,
            headerRight: rightHeader,
            leftTexts: rows.map(\.left),
            rightTexts: rows.map(\.right),
            columnGap: DS.Space.s4, accessoryGap: DS.Space.s2,
            minLeft: showsHeader ? DS.Space.s12 : DS.Space.s4,
            accessoryWidth: hasAccessory ? DS.Space.iconFlushSlotWidth : 0, stackedBreakpoint: 320
        ) {
            if showsHeader {
                headerLabel(leftHeader)
                Reicon(.arrowRight5, size: .inline, color: DS.Color.inkSecondary)
                    .frame(width: DS.Space.s4, height: DS.Font.lh20)
                    .frame(minWidth: 0, maxWidth: .infinity, minHeight: 0, maxHeight: .infinity)
                    .clipped().allowsHitTesting(false)
                headerLabel(rightHeader)
            }
            ForEach(rows) { row in
                let rowHoverState = store.state(for: row.id)
                let tapAction = onTapRow.map { h in
                    {
                        let recorder = envRecorder ?? ObservabilityLifecycleBridge.shared.recorder
                        var meta = obsEntityContext
                        meta["row_id"] = "\(row.id)"
                        meta["question_phrase"] = row.left
                        meta["source_phrase"] = row.right
                        let (entityType, entityId) = ObsContextHelper.resolveEntity(from: meta)
                        recorder?.recordClick(
                            controlId: "paraphrase_row",
                            surface: obsScreen,
                            eventType: .uiClick,
                            entityType: entityType,
                            entityId: entityId,
                            meta: meta
                        )
                        h(row)
                    }
                }
                let rowTooltip: String? = onTapRow != nil ? "点击定位同义替换，划词可收入" : nil

                if let tapAction {
                    Color.clear.contentShape(Rectangle()).onTapGesture(perform: tapAction).dsOptionalHelp(rowTooltip)
                } else {
                    Color.clear.allowsHitTesting(false)
                }
                makeComparisonCellView(
                    text: row.left, isStrong: false, isAccentActive: false,
                    menuTitle: leftMenuTitle, clip: clip, tapAction: tapAction, tooltip: rowTooltip
                )
                if onTapRow != nil {
                    ComparisonRowArrowLeaf(hoverState: rowHoverState, isSurfaceActive: isSurfaceActive)
                } else {
                    Reicon(.arrowRight5, size: .inline, color: DS.Color.inkSecondary)
                        .frame(width: DS.Space.s4, height: DS.Font.lh20).allowsHitTesting(false)
                }
                if let tapAction {
                    ComparisonRowRightCellLeaf(
                        hoverState: rowHoverState, isSurfaceActive: isSurfaceActive,
                        text: row.right, menuTitle: rightMenuTitle, clip: clip, tapAction: tapAction, tooltip: rowTooltip
                    )
                } else {
                    makeComparisonCellView(
                        text: row.right, isStrong: true, isAccentActive: false,
                        menuTitle: rightMenuTitle, clip: clip, tapAction: nil, tooltip: rowTooltip
                    )
                }
                if hasAccessory {
                    ComparisonRowAccessoryLeaf(
                        hoverState: rowHoverState, isSurfaceActive: isSurfaceActive,
                        row: row, accessory: accessory
                    )
                    .frame(width: DS.Space.iconFlushSlotWidth, height: DS.Font.lh20, alignment: .trailing)
                }
                ComparisonRowHoverTracker(
                    showsPointingHand: onTapRow != nil,
                    isEnabled: isSurfaceActive && (onTapRow != nil || hasAccessory)
                ) { hovering in
                    store.setHovered(hovering, for: row.id)
                }
            }
        }
        .reviewLeadingFill()
    }

    private func headerLabel(_ text: String) -> some View {
        Text(text).font(DS.Font.body).foregroundStyle(DS.Color.inkSecondary).lineLimit(1)
            .frame(minHeight: DS.Font.lh20, alignment: .leading)
    }
}

@MainActor
public final class ComparisonRowHoverState: ObservableObject {
    public private(set) var isHovered = false

    public func setHovered(_ next: Bool) {
        guard isHovered != next else { return }
        objectWillChange.send()
        isHovered = next
    }
}

@MainActor
public final class ComparisonRowHoverStore {
    private var states: [Int: ComparisonRowHoverState] = [:]
    private var activeRowId: Int?

    public init() {}

    public var trackedRowCount: Int { states.count }

    public func state(for rowId: Int) -> ComparisonRowHoverState {
        if let existing = states[rowId] { return existing }
        let created = ComparisonRowHoverState()
        states[rowId] = created
        return created
    }

    public func setHovered(_ hovering: Bool, for rowId: Int) {
        if hovering {
            if let previous = activeRowId, previous != rowId {
                states[previous]?.setHovered(false)
            }
            activeRowId = rowId
            state(for: rowId).setHovered(true)
        } else {
            states[rowId]?.setHovered(false)
            if activeRowId == rowId {
                activeRowId = nil
            }
        }
    }

    public func clearAll() {
        activeRowId = nil
        for state in states.values where state.isHovered {
            state.setHovered(false)
        }
    }

    public func prune(keeping validRowIds: Set<Int>) {
        if let active = activeRowId, !validRowIds.contains(active) {
            activeRowId = nil
        }
        states = states.filter { validRowIds.contains($0.key) }
    }
}

private struct ComparisonRowArrowLeaf: View {
    @ObservedObject var hoverState: ComparisonRowHoverState
    let isSurfaceActive: Bool

    var body: some View {
        let isAccentActive = isSurfaceActive && hoverState.isHovered
        Reicon(.arrowRight5, size: .inline, color: isAccentActive ? DS.Color.accent : DS.Color.inkSecondary)
            .frame(width: DS.Space.s4, height: DS.Font.lh20).allowsHitTesting(false)
    }
}

private struct ComparisonRowRightCellLeaf: View {
    @ObservedObject var hoverState: ComparisonRowHoverState
    let isSurfaceActive: Bool
    let text: String
    let menuTitle: String
    let clip: ClippableTextContext
    let tapAction: () -> Void
    let tooltip: String?

    var body: some View {
        makeComparisonCellView(
            text: text, isStrong: true, isAccentActive: isSurfaceActive && hoverState.isHovered,
            menuTitle: menuTitle, clip: clip, tapAction: tapAction, tooltip: tooltip
        )
    }
}

private struct ComparisonRowAccessoryLeaf<Accessory: View>: View {
    @ObservedObject var hoverState: ComparisonRowHoverState
    let isSurfaceActive: Bool
    let row: ReviewComparisonRow
    let accessory: (ReviewComparisonRow, Bool) -> Accessory

    var body: some View {
        accessory(row, isSurfaceActive && hoverState.isHovered)
    }
}

private func makeComparisonCellView(
    text: String, isStrong: Bool, isAccentActive: Bool, menuTitle: String,
    clip: ClippableTextContext, tapAction: (() -> Void)?, tooltip: String?
) -> some View {
    let mark: DS.TextMark? = (isStrong && isAccentActive) ? .paraphrase(active: true) : nil
    return Group {
        if let tapAction {
            ClippableText(
                contentKey: AnyHashable("\(isStrong ? 1 : 0)|\(isAccentActive ? 1 : 0)|\(text)"),
                lazyAttributed: {
                    let attrs = (mark?.nsAttributes() ?? [:]).merging([
                        .font: isStrong ? DS.Font.nsBodyStrong : DS.Font.nsBody,
                        .foregroundColor: isStrong ? (isAccentActive ? DS.Color.nsAccent : DS.Color.nsInk) : DS.Color.nsInkSecondary,
                        .paragraphStyle: ReviewParagraphStyleCache.style(lineSpacing: DS.Font.lineSpacingBodyMultiline),
                        .cursor: NSCursor.pointingHand,
                    ]) { existing, _ in existing }
                    return NSAttributedString(string: text, attributes: attrs)
                },
                menuTitle: menuTitle, clip: clip, onTap: tapAction
            )
        } else {
            ClippableText(
                text, style: isStrong ? .bodyStrong : .body, tone: isStrong ? (isAccentActive ? .accent : .ink) : .secondary,
                mark: mark, menuTitle: menuTitle, clip: clip, onTap: nil
            )
        }
    }
    .dsOptionalHelp(tooltip)
}

private enum ComparisonLeftTextMeasurer {
    private struct CacheKey: Hashable {
        let texts: [String]
        let widthBucket: Int
    }

    private final class TextKitStack: @unchecked Sendable {
        let lock = NSLock()
        let storage = NSTextStorage()
        let layoutManager = NSLayoutManager()
        let container = NSTextContainer(size: NSSize(width: 16, height: CGFloat.greatestFiniteMagnitude))

        init() {
            container.lineFragmentPadding = 0
            storage.addLayoutManager(layoutManager)
            layoutManager.addTextContainer(container)
        }
    }

    private static let reusableStack = TextKitStack()
    private static let widthCache = BoundedValueCache<CacheKey, CGFloat>(countLimit: 256, label: "ComparisonLeftTextMeasurer")

    static func maxTightWrappedWidth(texts: [String], maxWidth: CGFloat) -> CGFloat {
        guard !texts.isEmpty, maxWidth.isFinite, maxWidth > 0 else { return 0 }
        let clampedWidth = max(16, maxWidth)
        let bucket = Int((clampedWidth / 2.0).rounded()) * 2
        let key = CacheKey(texts: texts, widthBucket: bucket)
        return widthCache.getOrInsert(key) {
            let attrs: [NSAttributedString.Key: Any] = [
                .font: DS.Font.nsBody, .paragraphStyle: ReviewParagraphStyleCache.style(lineSpacing: DS.Font.lineSpacingBodyMultiline),
            ]
            let stack = reusableStack
            return stack.lock.withLock {
                stack.container.size = NSSize(width: CGFloat(bucket), height: CGFloat.greatestFiniteMagnitude)
                var maxW: CGFloat = 0
                for text in texts where !text.isEmpty {
                    stack.storage.setAttributedString(NSAttributedString(string: text, attributes: attrs))
                    stack.layoutManager.ensureLayout(for: stack.container)
                    let glyphRange = stack.layoutManager.glyphRange(for: stack.container)
                    guard glyphRange.length > 0 else { continue }
                    let nsText = text as NSString
                    stack.layoutManager.enumerateLineFragments(forGlyphRange: glyphRange) { _, _, _, lineGlyphs, _ in
                        var cr = stack.layoutManager.characterRange(forGlyphRange: lineGlyphs, actualGlyphRange: nil)
                        guard cr.location != NSNotFound, cr.location < nsText.length else { return }
                        cr.length = min(cr.length, nsText.length - cr.location)
                        while cr.length > 0, [0x20, 0x09, 0x0A, 0x0D, 0x00A0].contains(nsText.character(at: NSMaxRange(cr) - 1)) { cr.length -= 1 }
                        guard cr.length > 0 else { return }
                        let trimmed = stack.layoutManager.glyphRange(forCharacterRange: cr, actualCharacterRange: nil)
                        let rect = trimmed.length > 0 ? stack.layoutManager.boundingRect(forGlyphRange: trimmed, in: stack.container) : .zero
                        if rect.maxX.isFinite { maxW = max(maxW, rect.maxX) }
                    }
                }
                stack.storage.setAttributedString(NSAttributedString())
                return maxW > 0 ? ceil(maxW + 1) : 0
            }
        }
    }
}

public struct ParaphraseTableLayout: Layout {
    fileprivate struct StructuralSignature: Equatable {
        let showsHeader: Bool
        let headerLeft: String
        let headerRight: String
        let leftTexts: [String]
        let rightTexts: [String]
        let columnGap: CGFloat
        let accessoryGap: CGFloat
        let minLeft: CGFloat
        let accessoryWidth: CGFloat
        let stackedBreakpoint: CGFloat
        let subviewCount: Int
    }

    public let showsHeader: Bool
    public var headerLeft: String
    public var headerRight: String
    public let leftTexts: [String]
    public var rightTexts: [String]
    public let columnGap: CGFloat
    public let accessoryGap: CGFloat
    public let minLeft: CGFloat
    public let accessoryWidth: CGFloat
    public let stackedBreakpoint: CGFloat

    public init(
        showsHeader: Bool,
        headerLeft: String = "",
        headerRight: String = "",
        leftTexts: [String],
        rightTexts: [String] = [],
        columnGap: CGFloat,
        accessoryGap: CGFloat,
        minLeft: CGFloat,
        accessoryWidth: CGFloat,
        stackedBreakpoint: CGFloat
    ) {
        self.showsHeader = showsHeader
        self.headerLeft = headerLeft
        self.headerRight = headerRight
        self.leftTexts = leftTexts
        self.rightTexts = rightTexts
        self.columnGap = columnGap
        self.accessoryGap = accessoryGap
        self.minLeft = minLeft
        self.accessoryWidth = accessoryWidth
        self.stackedBreakpoint = stackedBreakpoint
    }

    private let arrowWidth = DS.Space.s4
    private var headerCount: Int { showsHeader ? 3 : 0 }
    private var hasAccessory: Bool { accessoryWidth > 0.5 }
    private var trackerOffset: Int { hasAccessory ? 5 : 4 }
    private var dataStride: Int { trackerOffset + 1 }

    fileprivate struct RowMetrics {
        let height: CGFloat
        let left: CGSize
        let arrow: CGSize
        let right: CGSize
        let acc: CGSize
    }

    public struct Cache {
        fileprivate var signature: StructuralSignature?
        fileprivate var width: CGFloat = -1
        public fileprivate(set) var isStacked = false
        fileprivate var leftWidth: CGFloat = 0
        fileprivate var rightWidth: CGFloat = 0
        fileprivate var stackedHeaderLeftW: CGFloat = 0
        fileprivate var headerLeft = CGSize.zero
        fileprivate var headerRight = CGSize.zero
        fileprivate var headerHeight: CGFloat = 0
        fileprivate var rows: [RowMetrics] = []
        fileprivate var totalHeight: CGFloat = 0
        public fileprivate(set) var measureCount = 0
    }

    private func currentSignature(subviewCount: Int) -> StructuralSignature {
        StructuralSignature(
            showsHeader: showsHeader,
            headerLeft: showsHeader ? headerLeft : "",
            headerRight: showsHeader ? headerRight : "",
            leftTexts: leftTexts,
            rightTexts: rightTexts,
            columnGap: columnGap,
            accessoryGap: accessoryGap,
            minLeft: minLeft,
            accessoryWidth: accessoryWidth,
            stackedBreakpoint: stackedBreakpoint,
            subviewCount: subviewCount
        )
    }

    public func makeCache(subviews: Subviews) -> Cache {
        Cache(signature: currentSignature(subviewCount: subviews.count))
    }

    public func updateCache(_ cache: inout Cache, subviews: Subviews) {
        let nextSignature = currentSignature(subviewCount: subviews.count)
        guard cache.signature != nextSignature else { return }
        cache.signature = nextSignature
        cache.width = -1
        cache.rows.removeAll(keepingCapacity: true)
    }

    private static func place(_ s: LayoutSubview, x: CGFloat, y: CGFloat, w: CGFloat, h: CGFloat) {
        s.place(at: CGPoint(x: x, y: y), proposal: .init(width: w, height: h))
    }

    private static func measure(_ s: LayoutSubview, _ w: CGFloat) -> CGSize { s.sizeThatFits(.init(width: w, height: nil)) }

    public func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout Cache) -> CGSize {
        guard subviews.count >= headerCount else { return .zero }
        let raw = proposal.width ?? 360
        let width = max(0, raw.isFinite ? raw : 360)
        guard width > 0 else { return .zero }
        ensureMeasured(availableWidth: width, subviews: subviews, cache: &cache)
        return CGSize(width: width, height: cache.totalHeight)
    }

    public func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout Cache) {
        guard subviews.count >= headerCount, bounds.width > 0 else { return }
        ensureMeasured(availableWidth: bounds.width, subviews: subviews, cache: &cache)
        let dataCount = cache.rows.count
        let leftX = bounds.minX
        let accX = bounds.maxX - accessoryWidth
        let arrowX = leftX + cache.leftWidth + columnGap
        let rightX = arrowX + arrowWidth + columnGap

        if showsHeader {
            if cache.isStacked {
                let hLeftW = cache.stackedHeaderLeftW
                let hArrowX = leftX + hLeftW + DS.Space.s2
                let hRightW = max(0, cache.leftWidth - hLeftW - arrowWidth - DS.Space.s2 * 2)
                Self.place(subviews[0], x: leftX, y: bounds.minY, w: hLeftW, h: cache.headerLeft.height)
                Self.place(subviews[1], x: hArrowX, y: bounds.minY, w: arrowWidth, h: DS.Font.lh20)
                Self.place(subviews[2], x: hArrowX + arrowWidth + DS.Space.s2, y: bounds.minY, w: hRightW, h: cache.headerRight.height)
            } else {
                Self.place(subviews[0], x: leftX, y: bounds.minY, w: cache.leftWidth, h: cache.headerLeft.height)
                Self.place(subviews[1], x: arrowX, y: bounds.minY, w: 0, h: 0)
                Self.place(subviews[2], x: rightX, y: bounds.minY, w: cache.rightWidth, h: cache.headerRight.height)
            }
        }

        var y = bounds.minY + (showsHeader ? (cache.headerHeight + DS.Space.s1) : 0)
        for rowIdx in 0..<dataCount {
            let base = headerCount + rowIdx * dataStride
            let m = cache.rows[rowIdx]
            Self.place(subviews[base], x: leftX, y: y, w: bounds.width, h: m.height)
            Self.place(subviews[base + 1], x: leftX, y: y + 1, w: cache.leftWidth, h: m.left.height)
            if cache.isStacked {
                let line2Y = y + m.left.height + 1 + DS.Space.s1
                Self.place(subviews[base + 2], x: leftX, y: line2Y, w: arrowWidth, h: m.arrow.height)
                Self.place(subviews[base + 3], x: leftX + arrowWidth + DS.Space.s2, y: line2Y + 1, w: cache.rightWidth, h: m.right.height)
            } else {
                Self.place(subviews[base + 2], x: arrowX, y: y, w: arrowWidth, h: m.arrow.height)
                Self.place(subviews[base + 3], x: rightX, y: y + 1, w: cache.rightWidth, h: m.right.height)
            }
            if hasAccessory { Self.place(subviews[base + 4], x: accX, y: y, w: accessoryWidth, h: m.acc.height) }
            Self.place(subviews[base + trackerOffset], x: leftX, y: y, w: bounds.width, h: m.height)
            y += m.height + DS.Space.s2
        }
    }

    private func ensureMeasured(availableWidth: CGFloat, subviews: Subviews, cache: inout Cache) {
        let nextSignature = currentSignature(subviewCount: subviews.count)
        if cache.signature == nextSignature, abs(cache.width - availableWidth) < 0.001 { return }
        let dataCount = max(0, (subviews.count - headerCount) / dataStride)
        let isStacked = availableWidth < stackedBreakpoint
        let accessorySlot = hasAccessory ? (accessoryWidth + accessoryGap) : 0
        var rows: [RowMetrics] = []
        rows.reserveCapacity(dataCount)

        var leftWidth: CGFloat
        var rightWidth: CGFloat
        var stackedHeaderLeftW: CGFloat = 0
        var headerLeft = CGSize.zero
        var headerRight = CGSize.zero
        var premeasuredLeft: [CGSize] = []

        if isStacked {
            leftWidth = max(0, availableWidth - accessorySlot)
            rightWidth = max(0, leftWidth - arrowWidth - DS.Space.s2)
            if showsHeader {
                stackedHeaderLeftW = min(leftWidth, subviews[0].sizeThatFits(.unspecified).width)
                headerLeft = Self.measure(subviews[0], stackedHeaderLeftW)
                headerRight = Self.measure(subviews[2], max(0, leftWidth - stackedHeaderLeftW - arrowWidth - DS.Space.s2 * 2))
            }
        } else {
            let budget = max(0, availableWidth - arrowWidth - columnGap * 2 - accessorySlot)
            let maxAllowedLeft = floor(budget * 0.44)
            let effectiveMinLeft = min(minLeft, maxAllowedLeft)
            let rawHeaderW = showsHeader ? ceil(subviews[0].sizeThatFits(.unspecified).width) : 0
            let headerNaturalW = rawHeaderW.isFinite ? rawHeaderW : 0
            let maxNaturalLeft = (0..<dataCount).reduce(headerNaturalW) { acc, rowIdx in
                let w = ceil(subviews[headerCount + rowIdx * dataStride + 1].sizeThatFits(.unspecified).width)
                return w.isFinite ? max(acc, w) : acc
            }
            let initialLeftWidth = min(max(maxNaturalLeft, effectiveMinLeft), maxAllowedLeft)
            headerLeft = showsHeader ? Self.measure(subviews[0], initialLeftWidth) : .zero
            var leftSizes = (0..<dataCount).map { Self.measure(subviews[headerCount + $0 * dataStride + 1], initialLeftWidth) }
            leftWidth = initialLeftWidth

            if maxNaturalLeft > initialLeftWidth, leftTexts.count == dataCount {
                let measuredVisible = ComparisonLeftTextMeasurer.maxTightWrappedWidth(texts: leftTexts, maxWidth: initialLeftWidth)
                let targetTight = min(initialLeftWidth, max(effectiveMinLeft, max(showsHeader ? headerNaturalW : 0, measuredVisible)))
                let candidates = [
                    targetTight, min(initialLeftWidth, targetTight + DS.Space.s1), min(initialLeftWidth, targetTight + DS.Space.s2),
                ]
                for candidate in candidates where candidate < initialLeftWidth - 0.5 {
                    let nextHeader = showsHeader ? Self.measure(subviews[0], candidate) : headerLeft
                    if showsHeader && nextHeader.height > headerLeft.height + 0.5 { continue }
                    var nextSizes: [CGSize] = []
                    for rowIdx in 0..<dataCount {
                        let candidateSize = Self.measure(subviews[headerCount + rowIdx * dataStride + 1], candidate)
                        if candidateSize.height > leftSizes[rowIdx].height + 0.5 { break }
                        nextSizes.append(candidateSize)
                    }
                    if nextSizes.count == dataCount {
                        leftWidth = candidate
                        headerLeft = nextHeader
                        leftSizes = nextSizes
                        break
                    }
                }
            }
            premeasuredLeft = leftSizes
            rightWidth = max(0, budget - leftWidth)
            if showsHeader { headerRight = Self.measure(subviews[2], rightWidth) }
        }

        let headerHeight = showsHeader ? max(headerLeft.height, DS.Font.lh20, headerRight.height) : 0
        var y = headerHeight + (showsHeader && dataCount > 0 ? DS.Space.s1 : 0)
        for rowIdx in 0..<dataCount {
            let base = headerCount + rowIdx * dataStride
            let l = isStacked ? Self.measure(subviews[base + 1], leftWidth) : premeasuredLeft[rowIdx]
            let a = Self.measure(subviews[base + 2], arrowWidth)
            let r = Self.measure(subviews[base + 3], rightWidth)
            let acc = hasAccessory ? Self.measure(subviews[base + 4], accessoryWidth) : .zero
            let pairH = isStacked ? (l.height + 1) + DS.Space.s1 + max(a.height, r.height + 1) : max(l.height + 1, a.height, r.height + 1)
            let rowH = max(pairH, acc.height)
            rows.append(RowMetrics(height: rowH, left: l, arrow: a, right: r, acc: acc))
            y += rowH + (rowIdx + 1 < dataCount ? DS.Space.s2 : 0)
        }
        cache = Cache(
            signature: nextSignature,
            width: availableWidth, isStacked: isStacked, leftWidth: leftWidth, rightWidth: rightWidth,
            stackedHeaderLeftW: stackedHeaderLeftW, headerLeft: headerLeft, headerRight: headerRight,
            headerHeight: headerHeight, rows: rows, totalHeight: y,
            measureCount: cache.measureCount + 1
        )
    }
}

private struct ComparisonRowHoverTracker: NSViewRepresentable {
    let showsPointingHand: Bool
    let isEnabled: Bool
    let onHoverChanged: @MainActor (Bool) -> Void

    func makeNSView(context: Context) -> ComparisonRowHoverNSView {
        let v = ComparisonRowHoverNSView()
        v.configure(showsPointingHand: showsPointingHand, isEnabled: isEnabled, onHoverChanged: onHoverChanged)
        return v
    }

    func updateNSView(_ view: ComparisonRowHoverNSView, context: Context) {
        view.configure(showsPointingHand: showsPointingHand, isEnabled: isEnabled, onHoverChanged: onHoverChanged)
    }

    static func dismantleNSView(_ view: ComparisonRowHoverNSView, coordinator: ()) {
        view.teardown()
        view.onHoverChanged = nil
    }
}

private final class ComparisonRowHoverNSView: NSView {
    var showsPointingHand = false
    var isTrackingEnabled = true
    var onHoverChanged: (@MainActor (Bool) -> Void)?
    private var trackingArea: NSTrackingArea?
    private var isPointerInside = false
    private var hasPushedCursor = false

    deinit { if let area = trackingArea { removeTrackingArea(area) } }
    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    func configure(showsPointingHand: Bool, isEnabled: Bool, onHoverChanged: @escaping @MainActor (Bool) -> Void) {
        let cursorChanged = self.showsPointingHand != showsPointingHand
        let enabledChanged = self.isTrackingEnabled != isEnabled
        self.showsPointingHand = showsPointingHand
        self.isTrackingEnabled = isEnabled
        self.onHoverChanged = onHoverChanged
        if enabledChanged { if isEnabled { updateTrackingAreas() } else { teardown() } }
        else if cursorChanged { syncCursor() }
    }

    private func clearTrackingArea() {
        if let area = trackingArea { removeTrackingArea(area) }
        trackingArea = nil
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        clearTrackingArea()
        guard isTrackingEnabled, window != nil, bounds.width > 0, bounds.height > 0 else { return }
        let area = NSTrackingArea(rect: bounds, options: [.mouseEnteredAndExited, .activeInKeyWindow, .inVisibleRect], owner: self)
        addTrackingArea(area)
        trackingArea = area
    }

    override func viewWillMove(toWindow newWindow: NSWindow?) {
        if newWindow == nil { teardown() }
        super.viewWillMove(toWindow: newWindow)
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if window == nil { teardown() } else { updateTrackingAreas() }
    }

    private func syncCursor() {
        let wantCursor = isPointerInside && showsPointingHand
        guard wantCursor != hasPushedCursor else { return }
        if wantCursor { NSCursor.pointingHand.push() } else { NSCursor.pop() }
        hasPushedCursor = wantCursor
    }

    private func setPointerInside(_ inside: Bool) {
        if isPointerInside != inside {
            isPointerInside = inside
            onHoverChanged?(inside)
        }
        syncCursor()
    }

    func teardown() {
        clearTrackingArea()
        setPointerInside(false)
    }

    override func mouseEntered(with event: NSEvent) { if isTrackingEnabled { setPointerInside(true) } }
    override func mouseExited(with event: NSEvent) { setPointerInside(false) }
}
