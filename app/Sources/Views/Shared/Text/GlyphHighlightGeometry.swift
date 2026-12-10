import AppKit
import Foundation

public enum GlyphHighlightGeometry {
    public struct SelectionLookupAnchor: Equatable, Sendable {
        public let term: String
        public let rect: NSRect
    }

    public static func quantize(_ value: CGFloat) -> Int {
        value.isFinite ? Int((min(max(value, -100_000), 100_000) * 2).rounded()) : 0
    }

    public static func isValidRange(_ range: NSRange, inLength length: Int) -> Bool {
        range.location != NSNotFound && range.location >= 0 && range.length >= 0 && length >= 0
            && range.location <= length && range.length <= length - range.location
    }

    public static func clampedRange(_ range: NSRange, inLength length: Int) -> NSRange? {
        guard range.location != NSNotFound, length > 0 else { return nil }
        let loc = min(max(0, range.location), length)
        let len = min(max(0, range.length), length - loc)
        return len > 0 ? NSRange(location: loc, length: len) : nil
    }

    public static func trimmedWhitespaceRange(_ range: NSRange, in text: NSString) -> NSRange? {
        guard isValidRange(range, inLength: text.length), range.length > 0 else { return nil }
        let ws = CharacterSet.whitespacesAndNewlines
        var start = range.location
        var end = range.location + range.length
        while start < end, let s = UnicodeScalar(text.character(at: start)), ws.contains(s) { start += 1 }
        while end > start, let s = UnicodeScalar(text.character(at: end - 1)), ws.contains(s) { end -= 1 }
        return end > start ? NSRange(location: start, length: end - start) : nil
    }

    @MainActor
    public static func textColumnHorizontalBounds(
        in textView: NSTextView, hasHangingGutter: Bool = false, gutterWidth: CGFloat = DS.Space.hangingGutter
    ) -> ClosedRange<CGFloat>? {
        guard let tc = textView.textContainer else { return nil }
        let ox = textView.textContainerOrigin.x
        let w = tc.containerSize.width
        guard ox.isFinite, w.isFinite, w > 0 else { return nil }
        let minX = ox + (hasHangingGutter ? max(0, gutterWidth) : 0)
        return ox + w > minX ? (minX...(ox + w)) : nil
    }

    @MainActor
    private static func preparedGlyphRange(
        for charRange: NSRange, in textView: NSTextView
    ) -> (lm: NSLayoutManager, storage: NSTextStorage, glyphRange: NSRange)? {
        guard let lm = textView.layoutManager, let storage = textView.textStorage,
              let clamped = clampedRange(charRange, inLength: storage.length) else { return nil }
        lm.ensureLayout(forCharacterRange: clamped)
        let gr = lm.glyphRange(forCharacterRange: clamped, actualCharacterRange: nil)
        return gr.length > 0 ? (lm, storage, gr) : nil
    }

    private static func font(at charLoc: Int, in storage: NSTextStorage, fallback: NSFont) -> NSFont {
        let idx = min(max(0, charLoc), max(0, storage.length - 1))
        return (storage.attribute(.font, at: idx, effectiveRange: nil) as? NSFont) ?? fallback
    }

    @MainActor
    public static func lineHighlightRects(
        forCharacterRange charRange: NSRange, in textView: NSTextView, horizontalBounds: ClosedRange<CGFloat>? = nil,
        fallbackFont: NSFont = DS.Font.nsReading, verticalOutset: CGFloat = 2.0
    ) -> [NSRect] {
        guard let (lm, storage, fullGlyphRange) = preparedGlyphRange(for: charRange, in: textView) else { return [] }
        let nsString = storage.string as NSString
        let origin = textView.textContainerOrigin
        let viewMaxY = textView.bounds.maxY
        var rects: [NSRect] = []

        lm.enumerateLineFragments(forGlyphRange: fullGlyphRange) { lineRect, usedRect, container, lineGlyphRange, _ in
            let rawInter = NSIntersectionRange(fullGlyphRange, lineGlyphRange)
            guard rawInter.length > 0 else { return }
            let rawChar = lm.characterRange(forGlyphRange: rawInter, actualGlyphRange: nil)
            guard let trimmedChar = trimmedWhitespaceRange(rawChar, in: nsString) else { return }
            let trimmedGlyph = lm.glyphRange(forCharacterRange: trimmedChar, actualCharacterRange: nil)
            guard trimmedGlyph.length > 0 else { return }
            let gb = lm.boundingRect(forGlyphRange: trimmedGlyph, in: container)
            guard gb.width > 0.5 else { return }

            var minX = origin.x + gb.minX
            var maxX = min(origin.x + gb.maxX, origin.x + usedRect.maxX)
            if let hb = horizontalBounds {
                minX = max(minX, hb.lowerBound)
                maxX = min(maxX, hb.upperBound)
            }
            guard maxX - minX > 0.5 else { return }

            let font = Self.font(at: trimmedChar.location, in: storage, fallback: fallbackFont)
            let baselineY = origin.y + lineRect.minY + lm.location(forGlyphAt: trimmedGlyph.location).y
            let topY = max(origin.y + lineRect.minY, baselineY - (ceil(font.capHeight + 0.5) + verticalOutset))
            let bottomY = min(max(origin.y + lineRect.maxY, viewMaxY), baselineY + ceil(abs(font.descender) * 0.75) + verticalOutset)
            if bottomY > topY { rects.append(NSRect(x: minX, y: topY, width: maxX - minX, height: bottomY - topY)) }
        }
        return rects
    }

    @MainActor
    public static func blockHighlightRect(
        forCharacterRange charRange: NSRange, in textView: NSTextView, horizontalBounds: ClosedRange<CGFloat>,
        topPadding: CGFloat = DS.Space.s1, bottomPadding: CGFloat = DS.Space.s1,
        fallbackFont: NSFont = DS.Font.nsReading
    ) -> NSRect? {
        guard let (lm, storage, glyphRange) = preparedGlyphRange(for: charRange, in: textView) else { return nil }
        let origin = textView.textContainerOrigin
        var minY = CGFloat.greatestFiniteMagnitude
        var maxY = -CGFloat.greatestFiniteMagnitude

        lm.enumerateLineFragments(forGlyphRange: glyphRange) { lineRect, _, _, lineGlyphRange, _ in
            let inter = NSIntersectionRange(glyphRange, lineGlyphRange)
            guard inter.length > 0 else { return }
            let charLoc = lm.characterRange(forGlyphRange: inter, actualGlyphRange: nil).location
            let font = Self.font(at: charLoc, in: storage, fallback: fallbackFont)
            let baselineY = origin.y + lineRect.minY + lm.location(forGlyphAt: inter.location).y
            minY = min(minY, baselineY - font.ascender)
            maxY = max(maxY, baselineY - font.descender)
        }
        let width = horizontalBounds.upperBound - horizontalBounds.lowerBound
        guard minY.isFinite, maxY.isFinite, maxY > minY, width > 0 else { return nil }
        return NSRect(
            x: horizontalBounds.lowerBound, y: minY - topPadding,
            width: width, height: (maxY - minY) + topPadding + bottomPadding
        )
    }

    @MainActor
    public static func boundingRect(forCharacterRange charRange: NSRange, in textView: NSTextView) -> NSRect? {
        guard let lm = textView.layoutManager, let tc = textView.textContainer,
              let storage = textView.textStorage, isValidRange(charRange, inLength: storage.length) else { return nil }
        if charRange.length > 0 { lm.ensureLayout(forCharacterRange: charRange) }
        var rect = lm.boundingRect(forGlyphRange: lm.glyphRange(forCharacterRange: charRange, actualCharacterRange: nil), in: tc)
        rect.origin.x += textView.textContainerOrigin.x
        rect.origin.y += textView.textContainerOrigin.y
        return (rect.minX.isFinite && rect.minY.isFinite && rect.maxX.isFinite && rect.maxY.isFinite) ? rect : nil
    }

    @MainActor
    public static func selectionLookupAnchor(
        in textView: NSTextView, fallbackText: String? = nil, requireVisibleRect: Bool = false
    ) -> SelectionLookupAnchor? {
        guard let storage = textView.textStorage else { return nil }
        if requireVisibleRect && (storage.length == 0 || textView.visibleRect.isEmpty) { return nil }
        let sel = textView.selectedRange()
        let nsString = storage.string as NSString
        let fallback = fallbackText?.dsTrimmed ?? ""
        let validSel = sel.length > 0 && isValidRange(sel, inLength: nsString.length)
        let raw = validSel ? ReviewSentenceExtractor.clean(nsString.substring(with: sel)) : ""
        let term = raw.isEmpty ? fallback : raw
        let anchorRange = validSel ? sel : NSRange(location: 0, length: min(1, nsString.length))
        guard !term.isEmpty, let rect = boundingRect(forCharacterRange: anchorRange, in: textView) else { return nil }
        return SelectionLookupAnchor(term: term, rect: rect)
    }

    @MainActor
    public static func clampedTopDownAnchorRect(
        from localRect: NSRect, in containerView: NSView, minimumSize: CGSize = CGSize(width: 12, height: 18)
    ) -> CGRect {
        let b = containerView.bounds
        guard [localRect.minX, localRect.minY, localRect.width, localRect.height, b.width, b.height].allSatisfy(\.isFinite),
              b.width > 0, b.height > 0 else { return .zero }
        let topDownY = containerView.isFlipped ? localRect.minY : (b.height - localRect.maxY)
        func clampAxis(_ lo: CGFloat, _ hi: CGFloat, _ limit: CGFloat, _ minSpan: CGFloat) -> (CGFloat, CGFloat) {
            let a = min(max(lo, 0), limit)
            let span = min(max(min(max(hi, a), limit) - a, minSpan), max(minSpan, limit - a))
            return (a, span)
        }
        let (x0, w) = clampAxis(localRect.minX, localRect.maxX, b.width, minimumSize.width)
        let (y0, h) = clampAxis(topDownY, topDownY + localRect.height, b.height, minimumSize.height)
        return CGRect(x: x0, y: y0, width: w, height: h)
    }

    @MainActor
    public static func popoverAnchorRect(
        forCharacterRange charRange: NSRange, in textView: NSTextView,
        relativeTo targetView: NSView, preferFirstLineRect: Bool = false
    ) -> CGRect {
        guard let storage = textView.textStorage, let clamped = clampedRange(charRange, inLength: storage.length),
              let win = textView.window, targetView.window === win else { return .zero }
        let converted: NSRect
        if preferFirstLineRect {
            let screenRect = textView.firstRect(forCharacterRange: clamped, actualRange: nil)
            converted = targetView.convert(win.convertFromScreen(screenRect), from: nil)
        } else {
            guard let localRect = boundingRect(forCharacterRange: clamped, in: textView) else { return .zero }
            converted = textView.convert(localRect, to: targetView)
        }
        return clampedTopDownAnchorRect(from: converted, in: targetView)
    }
}
