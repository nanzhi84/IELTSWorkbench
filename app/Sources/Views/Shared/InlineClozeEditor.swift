import AppKit
import IELTSData
import SwiftUI

public enum ClozeConfirmAction: Equatable, Sendable {
    case focusBlank(Int)
    case submit
}

public enum ClozeKeyboardRouting {
    public static func resolveConfirm(
        blankIndices: [Int],
        inputs: [Int: String],
        focusedBlankIndex: Int?
    ) -> ClozeConfirmAction? {
        let ordered = blankIndices.sorted()
        guard !ordered.isEmpty else { return nil }
        let emptyIndices = ordered.filter { (inputs[$0] ?? "").dsTrimmed.isEmpty }
        if !emptyIndices.isEmpty {
            if let current = focusedBlankIndex {
                if emptyIndices.contains(current) {
                    return .focusBlank(current)
                }
                if let nextAfterCurrent = emptyIndices.first(where: { $0 > current }) {
                    return .focusBlank(nextAfterCurrent)
                }
            }
            return .focusBlank(emptyIndices[0])
        }
        return .submit
    }
}

public enum InlineClozeToken: Identifiable, Hashable, Sendable {
    case word(id: String, text: String, gluedToPrevious: Bool)
    case blank(id: String, index: Int, leadingText: String, trailingText: String, gluedToPrevious: Bool)
    case lineBreak(id: String)

    public var id: String {
        switch self {
        case .word(let id, _, _),
             .blank(let id, _, _, _, _),
             .lineBreak(let id):
            return id
        }
    }
}

public enum InlineClozeTokenizer {
    public static func tokenize(_ segments: [ClozeTemplateSegment]) -> [InlineClozeToken] {
        var tokens: [InlineClozeToken] = []
        var pendingLeading = ""
        var gluedAfterBlank = false
        var seq = 0

        func nextId(_ prefix: String) -> String {
            defer { seq += 1 }
            return "\(prefix)-\(seq)"
        }

        func appendTrailingToLastBlank(_ suffix: String) {
            guard !suffix.isEmpty, let lastIndex = tokens.indices.last else { return }
            if case .blank(let id, let blankIdx, let leading, let trailing, let glued) = tokens[lastIndex] {
                tokens[lastIndex] = .blank(
                    id: id,
                    index: blankIdx,
                    leadingText: leading,
                    trailingText: trailing + suffix,
                    gluedToPrevious: glued
                )
            }
        }

        for segment in segments {
            switch segment {
            case .text(let raw):
                let normalized = raw.replacingOccurrences(of: "\r\n", with: "\n")
                let lines = normalized.split(separator: "\n", omittingEmptySubsequences: false)
                for (lineIdx, lineSub) in lines.enumerated() {
                    if lineIdx > 0 {
                        if !pendingLeading.isEmpty {
                            tokens.append(.word(id: nextId("w"), text: pendingLeading, gluedToPrevious: false))
                            pendingLeading = ""
                        }
                        tokens.append(.lineBreak(id: nextId("br")))
                        gluedAfterBlank = false
                    }

                    var remaining = String(lineSub)
                    if remaining.isEmpty { continue }

                    if gluedAfterBlank {
                        if let firstChar = remaining.first, !firstChar.isWhitespace {
                            if let wsIdx = remaining.firstIndex(where: \.isWhitespace) {
                                let suffix = String(remaining[..<wsIdx])
                                appendTrailingToLastBlank(suffix)
                                remaining = String(remaining[wsIdx...])
                                gluedAfterBlank = false
                            } else {
                                appendTrailingToLastBlank(remaining)
                                remaining = ""
                                continue
                            }
                        } else {
                            gluedAfterBlank = false
                        }
                    }

                    let startsWithWhitespace = remaining.first?.isWhitespace ?? true
                    let endsWithWhitespace = remaining.last?.isWhitespace ?? true
                    var chunks = remaining.split(whereSeparator: \.isWhitespace).map(String.init)

                    if chunks.isEmpty {
                        if !pendingLeading.isEmpty {
                            tokens.append(.word(id: nextId("w"), text: pendingLeading, gluedToPrevious: false))
                            pendingLeading = ""
                        }
                        continue
                    }

                    if !pendingLeading.isEmpty {
                        if startsWithWhitespace {
                            tokens.append(.word(id: nextId("w"), text: pendingLeading, gluedToPrevious: false))
                        } else {
                            chunks[0] = pendingLeading + chunks[0]
                        }
                        pendingLeading = ""
                    }

                    let emitCount = endsWithWhitespace ? chunks.count : max(0, chunks.count - 1)
                    for idx in 0..<emitCount {
                        tokens.append(.word(id: nextId("w"), text: chunks[idx], gluedToPrevious: false))
                    }
                    if !endsWithWhitespace, let trailingChunk = chunks.last {
                        pendingLeading = trailingChunk
                    }
                }

            case .blank(let blankIndex):
                let leading = pendingLeading
                pendingLeading = ""
                let glued = gluedAfterBlank && leading.isEmpty
                tokens.append(
                    .blank(
                        id: nextId("b\(blankIndex)"),
                        index: blankIndex,
                        leadingText: leading,
                        trailingText: "",
                        gluedToPrevious: glued
                    )
                )
                gluedAfterBlank = true
            }
        }

        if !pendingLeading.isEmpty {
            tokens.append(.word(id: nextId("w"), text: pendingLeading, gluedToPrevious: false))
        }

        return tokens
    }
}

private struct InlineClozeBreakKey: LayoutValueKey {
    static let defaultValue = false
}

private struct InlineClozeGluedKey: LayoutValueKey {
    static let defaultValue = false
}

public struct InlineClozeFlowLayout: Layout {
    public var wordSpacing: CGFloat
    public var lineSpacing: CGFloat
    public var minRowAscent: CGFloat
    public var minRowDescent: CGFloat

    public init(
        wordSpacing: CGFloat = DS.Space.s1,
        lineSpacing: CGFloat = DS.Font.lineSpacingReading,
        minRowAscent: CGFloat = 20,
        minRowDescent: CGFloat = 8
    ) {
        self.wordSpacing = wordSpacing
        self.lineSpacing = lineSpacing
        self.minRowAscent = minRowAscent
        self.minRowDescent = minRowDescent
    }

    fileprivate struct MeasuredItem {
        let subviewIndex: Int
        let width: CGFloat
        let height: CGFloat
        let ascent: CGFloat
        let descent: CGFloat
        let x: CGFloat
    }

    fileprivate struct MeasuredRow {
        var items: [MeasuredItem] = []
        var width: CGFloat = 0
        var ascent: CGFloat = 0
        var descent: CGFloat = 0

        var height: CGFloat { ascent + descent }
    }

    public struct Cache {
        fileprivate var subviewCount = 0
        fileprivate var boundedWidth: CGFloat?
        fileprivate var boundedResult: CGSize = .zero
        fileprivate var boundedRows: [MeasuredRow] = []
        fileprivate var unconstrainedResult: CGSize?
        public fileprivate(set) var buildRowsCount = 0

        fileprivate init(subviewCount: Int = 0) {
            self.subviewCount = subviewCount
        }
    }

    public func makeCache(subviews: Subviews) -> Cache {
        Cache(subviewCount: subviews.count)
    }

    public func updateCache(_ cache: inout Cache, subviews: Subviews) {
        cache = makeCache(subviews: subviews)
    }

    public func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout Cache) -> CGSize {
        let count = subviews.count
        guard count > 0 else { return .zero }
        if cache.subviewCount != count {
            cache = makeCache(subviews: subviews)
        }
        if let proposedWidth = proposal.width, proposedWidth.isFinite {
            if proposedWidth > 0 {
                if let cachedWidth = cache.boundedWidth, abs(cachedWidth - proposedWidth) < 0.001 {
                    return cache.boundedResult
                }
                let rows = buildRows(subviews: subviews, maxWidth: proposedWidth, cache: &cache)
                let result = CGSize(width: proposedWidth, height: totalHeight(for: rows))
                cache.subviewCount = count
                cache.boundedWidth = proposedWidth
                cache.boundedResult = result
                cache.boundedRows = rows
                return result
            } else {
                let rows = buildRows(subviews: subviews, maxWidth: .greatestFiniteMagnitude, cache: &cache)
                return CGSize(width: proposedWidth, height: totalHeight(for: rows))
            }
        }
        if proposal.width == nil, let cached = cache.unconstrainedResult {
            return cached
        }
        let rows = buildRows(subviews: subviews, maxWidth: .greatestFiniteMagnitude, cache: &cache)
        let contentWidth = rows.map(\.width).max() ?? 0
        let result = CGSize(width: contentWidth, height: totalHeight(for: rows))
        if proposal.width == nil {
            cache.subviewCount = count
            cache.unconstrainedResult = result
        }
        return result
    }

    public func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout Cache) {
        guard !subviews.isEmpty else { return }
        let isBoundedWidth = bounds.width.isFinite && bounds.width > 0
        let maxWidth = isBoundedWidth ? bounds.width : .greatestFiniteMagnitude
        let rows: [MeasuredRow]
        if isBoundedWidth,
           cache.subviewCount == subviews.count,
           let cachedWidth = cache.boundedWidth,
           abs(cachedWidth - maxWidth) < 0.001
        {
            rows = cache.boundedRows
        } else {
            rows = buildRows(subviews: subviews, maxWidth: maxWidth, cache: &cache)
        }
        var y = bounds.minY
        for (rowIdx, row) in rows.enumerated() {
            if rowIdx > 0 { y += lineSpacing }
            for item in row.items {
                let itemY = y + (row.ascent - item.ascent)
                subviews[item.subviewIndex].place(
                    at: CGPoint(x: bounds.minX + item.x, y: itemY),
                    anchor: .topLeading,
                    proposal: ProposedViewSize(width: item.width, height: item.height)
                )
            }
            y += row.height
        }
    }

    private func totalHeight(for rows: [MeasuredRow]) -> CGFloat {
        rows.enumerated().reduce(CGFloat(0)) { partial, pair in
            partial + pair.element.height + (pair.offset > 0 ? lineSpacing : 0)
        }
    }

    private func buildRows(subviews: Subviews, maxWidth: CGFloat, cache: inout Cache) -> [MeasuredRow] {
        cache.buildRowsCount += 1
        var rows: [MeasuredRow] = []
        var current = MeasuredRow(items: [], width: 0, ascent: minRowAscent, descent: minRowDescent)
        let subProposal = ProposedViewSize(width: maxWidth, height: nil)

        func flushCurrent() {
            if !current.items.isEmpty {
                rows.append(current)
                current = MeasuredRow(items: [], width: 0, ascent: minRowAscent, descent: minRowDescent)
            }
        }

        for (idx, subview) in subviews.enumerated() {
            if subview[InlineClozeBreakKey.self] {
                if current.items.isEmpty {
                    rows.append(MeasuredRow(items: [], width: 0, ascent: minRowAscent, descent: minRowDescent))
                } else {
                    flushCurrent()
                }
                continue
            }

            let dim = subview.dimensions(in: subProposal)
            let w = min(dim.width.isFinite ? dim.width : 0, maxWidth)
            let h = dim.height.isFinite ? dim.height : 0
            let rawBaseline = dim[.firstTextBaseline]
            let ascent = (rawBaseline.isFinite && rawBaseline > 0 && rawBaseline <= h) ? rawBaseline : h
            let descent = max(0, h - ascent)
            let gap: CGFloat = current.items.isEmpty ? 0 : (subview[InlineClozeGluedKey.self] ? 0 : wordSpacing)

            if !current.items.isEmpty && current.width + gap + w > maxWidth + 0.5 {
                flushCurrent()
            }

            let placedGap: CGFloat = current.items.isEmpty ? 0 : (subview[InlineClozeGluedKey.self] ? 0 : wordSpacing)
            let x = current.width + placedGap
            current.items.append(
                MeasuredItem(
                    subviewIndex: idx,
                    width: w,
                    height: h,
                    ascent: ascent,
                    descent: descent,
                    x: x
                )
            )
            current.width = x + w
            current.ascent = max(current.ascent, ascent)
            current.descent = max(current.descent, descent)
        }

        flushCurrent()
        return rows
    }
}

public struct InlineClozeEditorView: View {
    let payload: ClozeDrillPayload
    @Binding var inputs: [Int: String]
    let evaluation: ClozeDrillEvaluation?
    @FocusState.Binding var focusedBlankIndex: Int?
    let simulatedFocusedBlankIndex: Int?
    let orderedBlanks: [ClozeBlank]
    let tokens: [InlineClozeToken]

    @Environment(\.observabilityRecorder) private var envRecorder
    @Environment(\.obsScreen) private var obsScreen
    @Environment(\.obsEntityContext) private var obsEntityContext
    @State private var lastExplicitClickBlank: Int?
    @State private var lastExplicitClickUptime: TimeInterval = 0

    public init(
        payload: ClozeDrillPayload,
        inputs: Binding<[Int: String]>,
        evaluation: ClozeDrillEvaluation?,
        focusedBlankIndex: FocusState<Int?>.Binding,
        simulatedFocusedBlankIndex: Int? = nil,
        orderedBlanks: [ClozeBlank]? = nil,
        pretokenizedTokens: [InlineClozeToken]? = nil
    ) {
        self.payload = payload
        self._inputs = inputs
        self.evaluation = evaluation
        self._focusedBlankIndex = focusedBlankIndex
        self.simulatedFocusedBlankIndex = simulatedFocusedBlankIndex
        self.orderedBlanks = orderedBlanks ?? payload.blanks.sorted { $0.index < $1.index }
        self.tokens = pretokenizedTokens ?? InlineClozeTokenizer.tokenize(payload.templateSegments())
    }

    private var isMultiBlank: Bool {
        orderedBlanks.count > 1
    }

    private var activeFocusedIndex: Int? {
        simulatedFocusedBlankIndex ?? focusedBlankIndex
    }

    private var nonEmptyCueBlanks: [ClozeBlank] {
        orderedBlanks.filter { $0.cue.dsNonEmpty != nil }
    }

    private var evalByBlankIndex: [Int: ClozeBlankEvaluation] {
        guard let evaluation else { return [:] }
        return Dictionary(uniqueKeysWithValues: evaluation.blankResults.map { ($0.index, $0) })
    }

    private var resolvedSurface: String {
        obsScreen.isEmpty ? "review.cloze_drill" : obsScreen
    }

    private func recordBlankFocus(index: Int, fromIndex: Int?, trigger: String) {
        var meta = obsEntityContext
        meta["blank_index"] = "\(index)"
        meta["trigger"] = trigger
        if let fromIndex { meta["from_blank"] = "\(fromIndex)" }
        (envRecorder ?? ObservabilityLifecycleBridge.shared.recorder)?.recordClick(
            controlId: "cloze_blank_\(index)",
            surface: resolvedSurface,
            entityType: "cloze_blank",
            entityId: "\(index)",
            meta: meta
        )
    }

    public var body: some View {
        VStack(alignment: .leading, spacing: DS.Space.s3) {
            InlineClozeFlowLayout(wordSpacing: DS.Space.s1, lineSpacing: DS.Font.lineSpacingReading) {
                ForEach(tokens) { token in
                    tokenView(token)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)

            if evaluation == nil && !nonEmptyCueBlanks.isEmpty {
                cuesSection
            }
        }
        .onChange(of: focusedBlankIndex) { oldIndex, newIndex in
            guard evaluation == nil, let newIndex, newIndex != oldIndex else { return }
            if lastExplicitClickBlank == newIndex {
                lastExplicitClickBlank = nil
                if (ProcessInfo.processInfo.systemUptime - lastExplicitClickUptime) < 0.15 { return }
            }
            guard let event = NSApp.currentEvent else { return }
            switch event.type {
            case .keyDown:
                let blankSwitch = WorkbenchPreferencesStore.shared.matchesBlankSwitch(event, isTextInputFocused: false)
                if blankSwitch.matched {
                    recordBlankFocus(index: newIndex, fromIndex: oldIndex, trigger: blankSwitch.backward ? "shift_tab" : "tab")
                } else if event.keyCode == 48
                    || event.charactersIgnoringModifiers == "\t"
                    || event.charactersIgnoringModifiers == "\u{19}"
                {
                    let isBackward = event.charactersIgnoringModifiers == "\u{19}"
                        || event.modifierFlags.contains(.shift)
                    recordBlankFocus(index: newIndex, fromIndex: oldIndex, trigger: isBackward ? "shift_tab" : "tab")
                } else if event.keyCode == 36 || event.keyCode == 76 {
                    recordBlankFocus(index: newIndex, fromIndex: oldIndex, trigger: "enter_focus")
                }
            case .leftMouseDown, .leftMouseUp:
                recordBlankFocus(index: newIndex, fromIndex: oldIndex, trigger: "field_click")
            default:
                break
            }
        }
    }

    @ViewBuilder
    private func tokenView(_ token: InlineClozeToken) -> some View {
        switch token {
        case .lineBreak:
            Color.clear
                .frame(width: 0, height: 0)
                .layoutValue(key: InlineClozeBreakKey.self, value: true)

        case .word(_, let text, let glued):
            Group {
                if evaluation != nil {
                    Text(text)
                        .font(DS.Font.reading)
                        .foregroundStyle(DS.Color.ink)
                        .textSelection(.enabled)
                } else {
                    Text(text)
                        .font(DS.Font.reading)
                        .foregroundStyle(DS.Color.ink)
                }
            }
            .layoutValue(key: InlineClozeGluedKey.self, value: glued)

        case .blank(_, let index, let leadingText, let trailingText, let glued):
            if let blankEval = evalByBlankIndex[index] {
                evaluatedBlankCluster(
                    index: index,
                    leadingText: leadingText,
                    trailingText: trailingText,
                    answerText: blankEval.matchedAcceptedAnswer ?? blankEval.expectedAnswer
                )
                .layoutValue(key: InlineClozeGluedKey.self, value: glued)
            } else {
                InlineBlankSlot(
                    blankIndex: index,
                    isMultiBlank: isMultiBlank,
                    leadingText: leadingText,
                    trailingText: trailingText,
                    text: bindingForBlank(index),
                    isVisuallyFocused: activeFocusedIndex == index,
                    focusedBlankIndex: $focusedBlankIndex,
                    surface: resolvedSurface,
                    onWillTapBlank: { idx in
                        lastExplicitClickBlank = idx
                        lastExplicitClickUptime = ProcessInfo.processInfo.systemUptime
                    }
                )
                .layoutValue(key: InlineClozeGluedKey.self, value: glued)
            }
        }
    }

    private func evaluatedBlankCluster(
        index: Int,
        leadingText: String,
        trailingText: String,
        answerText: String
    ) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 0) {
            if !leadingText.isEmpty {
                Text(leadingText)
                    .font(DS.Font.reading)
                    .foregroundStyle(DS.Color.ink)
            }
            if isMultiBlank {
                Text("\(index)")
                    .font(DS.Font.bodyStrongTabular)
                    .foregroundStyle(DS.Color.inkSecondary)
                    .padding(.trailing, DS.Space.s1)
            }
            Text(answerText)
                .font(DS.Font.readingStrong)
                .foregroundStyle(DS.Color.accent)
                .textMark(.saved)
                .textSelection(.enabled)
            if !trailingText.isEmpty {
                Text(trailingText)
                    .font(DS.Font.reading)
                    .foregroundStyle(DS.Color.ink)
            }
        }
    }

    private var cuesSection: some View {
        VStack(alignment: .leading, spacing: DS.Space.s1) {
            ForEach(nonEmptyCueBlanks) { blank in
                if let cue = blank.cue.dsNonEmpty {
                    if isMultiBlank {
                        let isFocused = activeFocusedIndex == blank.index
                        HStack(alignment: .firstTextBaseline, spacing: DS.Space.s2) {
                            Text("\(blank.index)")
                                .font(DS.Font.bodyStrongTabular)
                                .foregroundStyle(isFocused ? DS.Color.accent : DS.Color.inkSecondary)
                                .fixedSize()
                            Text(cue)
                                .font(DS.Font.body)
                                .foregroundStyle(DS.Color.inkSecondary)
                                .lineSpacing(DS.Font.lineSpacingBodyMultiline)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                    } else {
                        Text(cue)
                            .font(DS.Font.body)
                            .foregroundStyle(DS.Color.inkSecondary)
                            .lineSpacing(DS.Font.lineSpacingBodyMultiline)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
            }
        }
    }

    private func bindingForBlank(_ index: Int) -> Binding<String> {
        Binding(
            get: { inputs[index] ?? "" },
            set: { inputs[index] = $0 }
        )
    }
}

private struct InlineBlankSlot: View {
    let blankIndex: Int
    let isMultiBlank: Bool
    let leadingText: String
    let trailingText: String
    @Binding var text: String
    let isVisuallyFocused: Bool
    @FocusState.Binding var focusedBlankIndex: Int?
    let surface: String
    let onWillTapBlank: (Int) -> Void

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var isHovered = false

    private var minBlankWidth: CGFloat {
        isMultiBlank ? 88 : 112
    }

    private var sizerText: String {
        text.isEmpty ? "M" : " \(text) "
    }

    var body: some View {
        let slotShape = UnevenRoundedRectangle(
            topLeadingRadius: DS.Radius.r8,
            bottomLeadingRadius: 0,
            bottomTrailingRadius: 0,
            topTrailingRadius: DS.Radius.r8,
            style: .continuous
        )
        let backgroundFill: Color = isVisuallyFocused
            ? DS.Color.accentTint
            : (isHovered ? DS.Color.fillHover : .clear)
        let baselineColor: Color = isVisuallyFocused
            ? DS.Color.accent
            : (isHovered ? DS.Color.inkSecondary : DS.Color.chartMuted)
        let baselineHeight: CGFloat = isVisuallyFocused ? 2 : 1.5

        HStack(alignment: .firstTextBaseline, spacing: 0) {
            if !leadingText.isEmpty {
                Text(leadingText)
                    .font(DS.Font.reading)
                    .foregroundStyle(DS.Color.ink)
            }

            if isMultiBlank {
                Text("\(blankIndex)")
                    .font(DS.Font.bodyStrongTabular)
                    .foregroundStyle(isVisuallyFocused ? DS.Color.accent : DS.Color.inkSecondary)
                    .padding(.trailing, DS.Space.s1)
                    .contentShape(Rectangle())
                    .obsTap(
                        controlId: "cloze_blank_\(blankIndex)",
                        surface: surface,
                        meta: ["blank_index": "\(blankIndex)", "trigger": "badge_click"]
                    ) {
                        onWillTapBlank(blankIndex)
                        focusedBlankIndex = blankIndex
                    }
            }

            Text(sizerText)
                .font(DS.Font.readingStrong)
                .lineLimit(1)
                .padding(.horizontal, DS.Space.s2)
                .padding(.vertical, DS.Space.s1)
                .frame(minWidth: minBlankWidth, alignment: .center)
                .opacity(0)
                .accessibilityHidden(true)
                .overlay(alignment: .center) {
                    InlineBlankTextField(
                        text: $text,
                        accessibilityLabelText: isMultiBlank ? "第 \(blankIndex) 空答案" : "填空答案"
                    )
                    .multilineTextAlignment(.center)
                    .focused($focusedBlankIndex, equals: blankIndex)
                    .padding(.horizontal, DS.Space.s2)
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .center)
                }
                .background {
                    slotShape
                        .fill(backgroundFill)
                        .obsTap(
                            controlId: "cloze_blank_\(blankIndex)",
                            surface: surface,
                            meta: ["blank_index": "\(blankIndex)", "trigger": "slot_click"]
                        ) {
                            onWillTapBlank(blankIndex)
                            focusedBlankIndex = blankIndex
                        }
                }
                .overlay(alignment: .bottom) {
                    Capsule()
                        .fill(baselineColor)
                        .frame(height: baselineHeight)
                        .allowsHitTesting(false)
                }
                .contentShape(Rectangle())
                .dsTrackHover($isHovered)
                .animation(DS.Motion.hoverAnimation(reduceMotion: reduceMotion), value: isHovered)
                .animation(DS.Motion.hoverAnimation(reduceMotion: reduceMotion), value: isVisuallyFocused)

            if !trailingText.isEmpty {
                Text(trailingText)
                    .font(DS.Font.reading)
                    .foregroundStyle(DS.Color.ink)
            }
        }
    }
}

private final class ClozeSlotNSTextField: NSTextField {
    private var pendingGeometrySync = false

    override var acceptsFirstResponder: Bool { true }

    override func becomeFirstResponder() -> Bool {
        let accepted = super.becomeFirstResponder()
        if accepted {
            syncFieldEditorGeometry()
            scheduleDeferredGeometrySync()
        }
        return accepted
    }

    override func layout() {
        super.layout()
        syncFieldEditorGeometry()
    }

    override func setFrameSize(_ newSize: NSSize) {
        super.setFrameSize(newSize)
        syncFieldEditorGeometry()
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        textColor = DS.Color.nsInk
        if let editor = currentEditor() as? NSTextView {
            editor.textColor = DS.Color.nsInk
            editor.insertionPointColor = DS.Color.nsAccent
        }
    }

    func scheduleDeferredGeometrySync() {
        guard !pendingGeometrySync else { return }
        pendingGeometrySync = true
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            self.pendingGeometrySync = false
            self.syncFieldEditorGeometry()
        }
    }

    func syncFieldEditorGeometry() {
        guard let editor = currentEditor() as? NSTextView,
              let cell = self.cell as? NSTextFieldCell else { return }
        let drawRect = cell.drawingRect(forBounds: bounds)
        guard drawRect.width > 0 && drawRect.height > 0 else { return }

        if editor.alignment != alignment {
            editor.alignment = alignment
        }
        editor.insertionPointColor = DS.Color.nsAccent

        let lfp = editor.textContainer?.lineFragmentPadding ?? 0
        let contentWidth: CGFloat
        if editor.string.isEmpty && !editor.hasMarkedText() {
            contentWidth = 0
            var attrs = editor.typingAttributes
            let para = (attrs[.paragraphStyle] as? NSParagraphStyle)?.mutableCopy() as? NSMutableParagraphStyle
                ?? NSMutableParagraphStyle()
            if para.alignment != alignment {
                para.alignment = alignment
                attrs[.paragraphStyle] = para
                editor.typingAttributes = attrs
            }
        } else {
            contentWidth = ceil(editor.attributedString().size().width + lfp * 2)
        }

        let targetWidth = max(drawRect.width, contentWidth)
        editor.minSize = NSSize(width: drawRect.width, height: drawRect.height)

        let needsResize = abs(editor.frame.width - targetWidth) > 0.25
            || abs(editor.frame.height - drawRect.height) > 0.25
        if needsResize {
            editor.setFrameSize(NSSize(width: targetWidth, height: drawRect.height))
        }

        if let lm = editor.layoutManager, let tc = editor.textContainer {
            lm.ensureLayout(for: tc)
        }

        if targetWidth <= drawRect.width + 0.5 {
            if abs(editor.frame.origin.x) > 0.25 {
                editor.setFrameOrigin(NSPoint(x: 0, y: editor.frame.origin.y))
            }
            if let clipView = editor.superview as? NSClipView {
                let desiredOriginX = clipView.frame.origin.x - drawRect.origin.x
                if abs(clipView.bounds.origin.x - desiredOriginX) > 0.25 {
                    clipView.setBoundsOrigin(NSPoint(x: desiredOriginX, y: clipView.bounds.origin.y))
                }
            }
        } else {
            editor.scrollRangeToVisible(editor.selectedRange())
        }

        editor.updateInsertionPointStateAndRestartTimer(true)
    }
}

private struct InlineBlankTextField: NSViewRepresentable {
    @Binding var text: String
    let accessibilityLabelText: String

    @MainActor
    final class Coordinator: NSObject, NSTextFieldDelegate {
        var parent: InlineBlankTextField
        var isUpdatingFromSwiftUI = false

        init(_ parent: InlineBlankTextField) {
            self.parent = parent
        }

        func controlTextDidBeginEditing(_ obj: Notification) {
            guard let tf = obj.object as? ClozeSlotNSTextField else { return }
            tf.syncFieldEditorGeometry()
            tf.scheduleDeferredGeometrySync()
        }

        func controlTextDidChange(_ obj: Notification) {
            guard !isUpdatingFromSwiftUI, let tf = obj.object as? ClozeSlotNSTextField else { return }
            let next = tf.stringValue
            if parent.text != next {
                parent.text = next
            }
            tf.syncFieldEditorGeometry()
            tf.scheduleDeferredGeometrySync()
        }

        func control(_ control: NSControl, textView: NSTextView, doCommandBy commandSelector: Selector) -> Bool {
            if commandSelector == #selector(NSResponder.insertNewline(_:)) {
                return true
            }
            return false
        }
    }

    func makeCoordinator() -> Coordinator { Coordinator(self) }

    private static func nsAlignment(from alignment: TextAlignment) -> NSTextAlignment {
        switch alignment {
        case .leading: return .left
        case .center: return .center
        case .trailing: return .right
        }
    }

    func makeNSView(context: Context) -> ClozeSlotNSTextField {
        let tf = ClozeSlotNSTextField(frame: .zero)
        tf.isBordered = false
        tf.isBezeled = false
        tf.drawsBackground = false
        tf.focusRingType = .none
        tf.alignment = Self.nsAlignment(from: context.environment.multilineTextAlignment)
        tf.font = DS.Font.nsReadingStrong
        tf.textColor = DS.Color.nsInk
        tf.lineBreakMode = .byClipping
        tf.usesSingleLineMode = false
        tf.cell?.isScrollable = true
        tf.cell?.wraps = false
        tf.stringValue = text
        tf.delegate = context.coordinator
        tf.setAccessibilityLabel(accessibilityLabelText)
        return tf
    }

    func updateNSView(_ tf: ClozeSlotNSTextField, context: Context) {
        context.coordinator.parent = self
        let targetAlignment = Self.nsAlignment(from: context.environment.multilineTextAlignment)
        if tf.alignment != targetAlignment {
            tf.alignment = targetAlignment
        }
        tf.font = DS.Font.nsReadingStrong
        tf.textColor = DS.Color.nsInk
        tf.setAccessibilityLabel(accessibilityLabelText)

        let editor = tf.currentEditor() as? NSTextView
        let hasMarked = editor?.hasMarkedText() ?? false
        if !hasMarked && tf.stringValue != text {
            context.coordinator.isUpdatingFromSwiftUI = true
            tf.stringValue = text
            context.coordinator.isUpdatingFromSwiftUI = false
            tf.scheduleDeferredGeometrySync()
        }
        tf.syncFieldEditorGeometry()
    }

    func sizeThatFits(_ proposal: ProposedViewSize, nsView: ClozeSlotNSTextField, context: Context) -> CGSize? {
        let width = proposal.width ?? nsView.intrinsicContentSize.width
        let lineHeight = ceil(nsView.fittingSize.height)
        return CGSize(width: max(0, width), height: max(1, lineHeight))
    }

    static func dismantleNSView(_ nsView: ClozeSlotNSTextField, coordinator: Coordinator) {
        nsView.delegate = nil
    }
}
