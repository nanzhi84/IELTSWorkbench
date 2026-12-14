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
    @State private var hoveredRowId: Int?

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
                ParaphraseLeadBarLayout {
                    Capsule().fill(DS.Color.chartMuted).frame(width: 2)
                    tableGrid
                }
            } else {
                tableGrid
            }
        }
        .reviewLeadingFill()
        .onChange(of: isSurfaceActive) { _, active in if !active { hoveredRowId = nil } }
    }

    private var tableGrid: some View {
        ParaphraseTableLayout(
            showsHeader: showsHeader, leftTexts: rows.map(\.left),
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
                let isRowHovered = isSurfaceActive && hoveredRowId == row.id
                let isAccentActive = onTapRow != nil && isRowHovered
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
                cellView(
                    text: row.left, isStrong: false, isAccentActive: false,
                    menuTitle: leftMenuTitle, tapAction: tapAction, tooltip: rowTooltip
                )
                Reicon(.arrowRight5, size: .inline, color: isAccentActive ? DS.Color.accent : DS.Color.inkSecondary)
                    .frame(width: DS.Space.s4, height: DS.Font.lh20).allowsHitTesting(false)
                cellView(
                    text: row.right, isStrong: true, isAccentActive: isAccentActive,
                    menuTitle: rightMenuTitle, tapAction: tapAction, tooltip: rowTooltip
                )
                if hasAccessory {
                    accessory(row, isRowHovered).frame(width: DS.Space.iconFlushSlotWidth, height: DS.Font.lh20, alignment: .trailing)
                }
                ComparisonRowHoverTracker(showsPointingHand: onTapRow != nil, isEnabled: isSurfaceActive) { hovering in
                    if hovering { hoveredRowId = row.id } else if hoveredRowId == row.id { hoveredRowId = nil }
                }
            }
        }
        .reviewLeadingFill()
    }

    private func headerLabel(_ text: String) -> some View {
        Text(text).font(DS.Font.body).foregroundStyle(DS.Color.inkSecondary).lineLimit(1)
            .frame(minHeight: DS.Font.lh20, alignment: .leading)
    }

    private func cellView(
        text: String, isStrong: Bool, isAccentActive: Bool, menuTitle: String, tapAction: (() -> Void)?, tooltip: String?
    ) -> some View {
        let mark: DS.TextMark? = (isStrong && isAccentActive) ? .paraphrase(active: true) : nil
        return Group {
            if let tapAction {
                let attrs = (mark?.nsAttributes() ?? [:]).merging([
                    .font: isStrong ? DS.Font.nsBodyStrong : DS.Font.nsBody,
                    .foregroundColor: isStrong ? (isAccentActive ? DS.Color.nsAccent : DS.Color.nsInk) : DS.Color.nsInkSecondary,
                    .paragraphStyle: ReviewParagraphStyleCache.style(lineSpacing: DS.Font.lineSpacingBodyMultiline),
                    .cursor: NSCursor.pointingHand,
                ]) { existing, _ in existing }
                ClippableText(
                    attributed: NSAttributedString(string: text, attributes: attrs),
                    contentKey: AnyHashable("\(isStrong ? 1 : 0)|\(isAccentActive ? 1 : 0)|\(text)"),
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

struct ParaphraseTableLayout: Layout {
    let showsHeader: Bool
    let leftTexts: [String]
    let columnGap: CGFloat
    let accessoryGap: CGFloat
    let minLeft: CGFloat
    let accessoryWidth: CGFloat
    let stackedBreakpoint: CGFloat

    private let arrowWidth = DS.Space.s4
    private var headerCount: Int { showsHeader ? 3 : 0 }
    private var hasAccessory: Bool { accessoryWidth > 0.5 }
    private var trackerOffset: Int { hasAccessory ? 5 : 4 }
    private var dataStride: Int { trackerOffset + 1 }

    struct RowMetrics {
        let height: CGFloat
        let left: CGSize
        let arrow: CGSize
        let right: CGSize
        let acc: CGSize
    }

    struct Cache {
        var width: CGFloat = -1
        var isStacked = false
        var leftWidth: CGFloat = 0
        var rightWidth: CGFloat = 0
        var stackedHeaderLeftW: CGFloat = 0
        var headerLeft = CGSize.zero
        var headerRight = CGSize.zero
        var headerHeight: CGFloat = 0
        var rows: [RowMetrics] = []
        var totalHeight: CGFloat = 0
    }

    func makeCache(subviews: Subviews) -> Cache { Cache() }
    func updateCache(_ cache: inout Cache, subviews: Subviews) {
        cache.width = -1
        cache.rows.removeAll(keepingCapacity: true)
    }

    private static func place(_ s: LayoutSubview, x: CGFloat, y: CGFloat, w: CGFloat, h: CGFloat) {
        s.place(at: CGPoint(x: x, y: y), proposal: .init(width: w, height: h))
    }

    private static func measure(_ s: LayoutSubview, _ w: CGFloat) -> CGSize { s.sizeThatFits(.init(width: w, height: nil)) }

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout Cache) -> CGSize {
        guard subviews.count >= headerCount else { return .zero }
        let raw = proposal.width ?? 360
        let width = max(0, raw.isFinite ? raw : 360)
        guard width > 0 else { return .zero }
        ensureMeasured(availableWidth: width, subviews: subviews, cache: &cache)
        return CGSize(width: width, height: cache.totalHeight)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout Cache) {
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
        if abs(cache.width - availableWidth) < 0.001 { return }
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
            width: availableWidth, isStacked: isStacked, leftWidth: leftWidth, rightWidth: rightWidth,
            stackedHeaderLeftW: stackedHeaderLeftW, headerLeft: headerLeft, headerRight: headerRight,
            headerHeight: headerHeight, rows: rows, totalHeight: y
        )
    }
}

private struct ComparisonRowHoverTracker: NSViewRepresentable {
    let showsPointingHand: Bool
    let isEnabled: Bool
    let onHoverChanged: (Bool) -> Void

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
    var onHoverChanged: ((Bool) -> Void)?
    private var trackingArea: NSTrackingArea?
    private var isPointerInside = false
    private var hasPushedCursor = false

    deinit { if let area = trackingArea { removeTrackingArea(area) } }
    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    func configure(showsPointingHand: Bool, isEnabled: Bool, onHoverChanged: @escaping (Bool) -> Void) {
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

private struct ParaphraseLeadBarLayout: Layout {
    private static let offset = 2 + DS.Space.s3

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        guard subviews.count == 2 else { return .zero }
        let contentSize = subviews[1].sizeThatFits(.init(width: proposal.width.map { max(0, $0 - Self.offset) }, height: nil))
        return CGSize(width: proposal.width ?? (Self.offset + contentSize.width), height: contentSize.height)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        guard subviews.count == 2 else { return }
        subviews[0].place(at: bounds.origin, proposal: .init(width: 2, height: bounds.height))
        subviews[1].place(
            at: CGPoint(x: bounds.minX + Self.offset, y: bounds.minY),
            proposal: .init(width: max(0, bounds.width - Self.offset), height: bounds.height)
        )
    }
}
