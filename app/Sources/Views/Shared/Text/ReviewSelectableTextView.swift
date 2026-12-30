import AppKit
import IELTSData
import os
import SwiftUI

enum ReviewSentenceExtractor {
    private static let abbreviations: Set<String> = [
        "dr", "mr", "mrs", "ms", "prof", "sr", "jr", "st", "vs", "etc",
        "fig", "no", "jan", "feb", "mar", "apr", "aug", "sept", "oct", "nov", "dec",
        "e.g", "i.e", "u.s", "u.k", "a.m", "p.m",
    ]
    private static let terminators: Set<Character> = [".", "?", "!", "。", "？", "！"]
    private static let closingPunct: Set<Character> = ["\"", "'", "”", "’", ")", "]"]
    private static let scalarReplacements: [UInt32: UnicodeScalar] = [
        0x00A0: " ", 0x2018: "'", 0x2019: "'", 0x201C: "\"", 0x201D: "\"",
    ]

    struct Result: Equatable, Sendable {
        let contextSentence: String
        let highlightStart: Int
        let highlightEnd: Int
    }

    static func trimWhitespaceRange(_ range: Range<String.Index>, in text: String) -> Range<String.Index>? {
        let slice = text[range]
        guard let lo = slice.firstIndex(where: { !$0.isWhitespace }),
              let hi = slice.lastIndex(where: { !$0.isWhitespace }) else { return nil }
        return lo..<text.index(after: hi)
    }

    static func extract(selectedRange: NSRange, in blockText: String) -> Result {
        guard let swiftRange = Range(selectedRange, in: blockText) else {
            let trimmed = clean(blockText)
            return Result(contextSentence: trimmed, highlightStart: 0, highlightEnd: trimmed.count)
        }
        guard let sel = trimWhitespaceRange(swiftRange, in: blockText) else {
            return Result(contextSentence: "", highlightStart: 0, highlightEnd: 0)
        }

        let sentStart: String.Index = {
            guard let hit = blockText[..<sel.lowerBound].indices.reversed().first(where: {
                blockText[$0].isNewline || isSentenceTerminator(at: $0, in: blockText)
            }) else { return blockText.startIndex }
            let after = blockText.index(after: hit)
            guard !blockText[hit].isNewline else { return after }
            return blockText[after..<sel.lowerBound].firstIndex { !$0.isWhitespace && !closingPunct.contains($0) } ?? sel.lowerBound
        }()

        let skipClosing = { (from: String.Index) in blockText[from...].firstIndex { !closingPunct.contains($0) } ?? blockText.endIndex }
        let sentEnd: String.Index = {
            if let last = blockText[sel].lastIndex(where: { !closingPunct.contains($0) }),
               isSentenceTerminator(at: last, in: blockText) { return skipClosing(sel.upperBound) }
            guard let hit = blockText[sel.upperBound...].indices.first(where: {
                blockText[$0].isNewline || isSentenceTerminator(at: $0, in: blockText)
            }) else { return blockText.endIndex }
            return blockText[hit].isNewline ? hit : skipClosing(blockText.index(after: hit))
        }()

        let trimmedSent = trimWhitespaceRange(sentStart..<sentEnd, in: blockText) ?? sel
        let lo = min(trimmedSent.lowerBound, sel.lowerBound)
        let hi = max(trimmedSent.upperBound, sel.upperBound)
        let startOff = max(0, blockText.distance(from: lo, to: sel.lowerBound))
        let endOff = max(startOff, blockText.distance(from: lo, to: sel.upperBound))
        return Result(contextSentence: normalizeSpaces(String(blockText[lo..<hi])), highlightStart: startOff, highlightEnd: endOff)
    }

    static func normalizeSpaces(_ raw: String) -> String {
        (!raw.utf8.allSatisfy { $0 < 0x80 } && raw.contains("\u{00A0}")) ? raw.replacingOccurrences(of: "\u{00A0}", with: " ") : raw
    }

    static func clean(_ raw: String) -> String { normalizeSpaces(raw).dsTrimmed }

    static func normalizeForMatching(_ raw: String) -> String {
        guard !raw.utf8.allSatisfy({ $0 < 0x80 }),
              raw.unicodeScalars.contains(where: { scalarReplacements[$0.value] != nil }) else { return raw }
        return String(String.UnicodeScalarView(raw.unicodeScalars.map { scalarReplacements[$0.value] ?? $0 }))
    }

    private static func isSentenceTerminator(at index: String.Index, in text: String) -> Bool {
        let ch = text[index]
        guard terminators.contains(ch) else { return false }
        if ch != "." { return true }
        let next = text.index(after: index)
        if next < text.endIndex {
            let nextChar = text[next]
            guard nextChar.isWhitespace || nextChar.isNewline || closingPunct.contains(nextChar) else { return false }
            if index > text.startIndex && text[text.index(before: index)].isNumber && nextChar.isNumber { return false }
        }
        let tokenStart = text[..<index].indices.reversed()
            .first { !(text[$0].isLetter || text[$0] == ".") }.map { text.index(after: $0) } ?? text.startIndex
        let token = text[tokenStart..<index].lowercased()
        return !abbreviations.contains(token) && !(token.count == 1 && token.first?.isLetter == true)
    }
}

public struct ReviewClipTargetContext: Equatable, Sendable {
    public var skill: Skill
    public var sourceTest: String
    public var sourceURL: String = ""
}

public enum ReviewHoverDismissReason: Sendable {
    case scroll, dragSelectionStart, contextMenu, windowResigned, escape, otherPaneActive, dismantle
}

@MainActor
public protocol ReviewClipHoverSink: AnyObject {
    func handleClippableTargetHover(
        payload: ReviewClipSelectionPayload, sourceTextView: ReviewSelectableNSTextView,
        targetRange: NSRange, isAlreadyClipped: Bool, context: ReviewClipTargetContext
    )
    func handleClippableTargetHoverExit(sourceTextView: ReviewSelectableNSTextView)
    func handleClippableTargetClick(
        payload: ReviewClipSelectionPayload, sourceTextView: ReviewSelectableNSTextView,
        targetRange: NSRange, isAlreadyClipped: Bool, context: ReviewClipTargetContext
    )
    func dismissHoverPreviewIfNeeded(reason: ReviewHoverDismissReason)
}

@MainActor
public final class ReviewOverlayAnchorRef: ObservableObject {
    public weak var anchorView: NSView?
    public weak var hoverSink: (any ReviewClipHoverSink)?
    public var clipTargetContext: ReviewClipTargetContext?
    public init() {}
}

internal struct ReviewOverlayCoordinateAnchor: NSViewRepresentable {
    var anchorRef: ReviewOverlayAnchorRef
    var hoverSink: (any ReviewClipHoverSink)? = nil
    var clipTargetContext: ReviewClipTargetContext? = nil

    func makeNSView(context: Context) -> DSPassiveNSView {
        let view = DSPassiveNSView()
        view.usesFlippedCoordinates = true
        updateNSView(view, context: context)
        return view
    }

    func updateNSView(_ nsView: DSPassiveNSView, context: Context) {
        anchorRef.anchorView = nsView
        if let hoverSink { anchorRef.hoverSink = hoverSink }
        if let clipTargetContext { anchorRef.clipTargetContext = clipTargetContext }
    }
}

@MainActor
public final class ReviewTextSelectionCoordinator: ObservableObject {
    fileprivate weak var activeTextView: ReviewSelectableNSTextView?
    public init() {}
    public var hasActiveSelection: Bool { (activeTextView?.selectedRange().length ?? 0) > 0 }

    fileprivate func registerSelection(in textView: ReviewSelectableNSTextView) {
        if let existing = activeTextView, existing !== textView { existing.setSelectedRange(NSRange(location: 0, length: 0)) }
        activeTextView = textView
    }

    public func clearSelection() {
        if let existing = activeTextView {
            if existing.selectedRange().length > 0 { existing.setSelectedRange(NSRange(location: 0, length: 0)) }
            if existing.window?.firstResponder === existing { existing.window?.makeFirstResponder(nil) }
        }
        activeTextView = nil
    }

    @discardableResult
    public func lookUpCurrentSelection(fallbackText: String? = nil) -> Bool {
        activeTextView?.window != nil ? (activeTextView?.lookUpCurrentSelection(fallbackText: fallbackText) ?? false) : false
    }
}

public struct ReviewClippableTarget: Equatable, Hashable, Sendable {
    public let phrase: String
    public let context: String
    public let meaningHint: String
    public init(phrase: String, context: String, meaningHint: String = "") {
        self.phrase = phrase
        self.context = context
        self.meaningHint = meaningHint
    }
}

public struct ReviewClipSelectionPayload: Equatable, Sendable {
    public var selectedText: String
    public var contextSentence: String
    public var highlightStart: Int
    public var highlightEnd: Int
    public var noteHint: String = ""
    public var blockId: String? = nil
    public var anchorRect: CGRect

    public func toSelectionClipDraft(skill: Skill, sourceTest: String, sourceURL: String = "") -> SelectionClipDraft {
        SelectionClipDraft(
            selectedText: selectedText, contextSentence: contextSentence,
            highlightStart: highlightStart, highlightEnd: highlightEnd,
            note: "", meaning: noteHint.dsTrimmed,
            skill: skill, sourceTest: sourceTest, sourceURL: sourceURL,
            anchorX: Double(anchorRect.minX), anchorY: Double(anchorRect.minY),
            anchorWidth: Double(anchorRect.width), anchorHeight: Double(anchorRect.height),
            overlapsHighlight: false, pageHighlightCount: 0
        )
    }
}

public enum ReviewSelectionContextMode: Equatable, Hashable, Sendable {
    case defaultSentence
    case preferredSentences([String])
}

public struct ReviewExtraMenuItem: Equatable, Sendable {
    public var title: String
    public var text: String
    public var contextSentence: String
    public var noteHint: String = ""
}

public struct ReviewSelectableContextMenuExtras: Equatable, Sendable {
    public var clipItems: [ReviewExtraMenuItem] = []
    public var copyItems: [ReviewExtraMenuItem] = []
    public var fallbackLookupTerm: String? = nil
}

internal enum ReviewParagraphStyleCache {
    private static let cache = BoundedValueCache<Int, NSParagraphStyle>(countLimit: 32)

    static func style(lineSpacing: CGFloat) -> NSParagraphStyle {
        let safe = lineSpacing.isFinite ? lineSpacing : 0
        return cache.getOrInsert(Int((safe * 10).rounded())) {
            let mutable = NSMutableParagraphStyle()
            mutable.lineSpacing = safe
            return (mutable.copy() as? NSParagraphStyle) ?? mutable
        }
    }
}

internal struct ExactClipPhraseIndex: Sendable {
    static let empty = ExactClipPhraseIndex()

    private var fastLowerSet: Set<String>
    private var unicodeFallback: [String]

    init() {
        self.fastLowerSet = []
        self.unicodeFallback = []
    }

    init(texts: [String]) {
        var fast = Set<String>()
        fast.reserveCapacity(texts.count)
        var fallback: [String] = []
        for raw in texts {
            guard !raw.isEmpty else { continue }
            if let key = Self.fastLowerKey(for: raw) {
                fast.insert(key)
            } else {
                fallback.append(raw)
            }
        }
        self.fastLowerSet = fast
        self.unicodeFallback = fallback
    }

    mutating func insert(_ raw: String) {
        guard !raw.isEmpty else { return }
        if let key = Self.fastLowerKey(for: raw) {
            fastLowerSet.insert(key)
        } else {
            unicodeFallback.append(raw)
        }
    }

    func contains(_ phrase: String) -> Bool {
        guard let needle = phrase.dsNonEmpty else { return false }
        if fastLowerSet.isEmpty && unicodeFallback.isEmpty { return false }
        if let key = Self.fastLowerKey(for: needle) {
            if fastLowerSet.contains(key) { return true }
            if unicodeFallback.isEmpty { return false }
            return unicodeFallback.contains { $0.caseInsensitiveCompare(needle) == .orderedSame }
        }
        if unicodeFallback.contains(where: { $0.caseInsensitiveCompare(needle) == .orderedSame }) {
            return true
        }
        return fastLowerSet.contains { $0.caseInsensitiveCompare(needle) == .orderedSame }
    }

    private static func fastLowerKey(for raw: String) -> String? {
        guard let scanned = ClippedTextMatcher.scanUTF16Lower(raw, allowNonFoldingBMP: true) else {
            return nil
        }
        return String(utf16CodeUnits: scanned.units, count: scanned.units.count)
    }
}

public final class ClippedTextMatcher: @unchecked Sendable {
    public struct CompiledNeedle: Sendable {
        public let rawTrimmed: String
        public let normalized: String
        public let normalizedTokens: [String]
        public let asciiLower: [UInt16]?
        let asciiLowerTokens: [[UInt16]]?
        let requiredMask: UInt64
        let nonWhitespaceMask: UInt64
        let minFlexibleLength: Int
        let firstUnit: UInt16
        let checkLeading: Bool
        let checkTrailing: Bool
        let hasWhitespace: Bool
    }

    public struct BlockMatch: Equatable, Sendable {
        public let blockIndex: Int
        public let range: NSRange

        public init(blockIndex: Int, range: NSRange) {
            self.blockIndex = blockIndex
            self.range = range
        }
    }

    public static let empty = ClippedTextMatcher(clippedTexts: [])

    @inline(__always)
    public static func isNonFoldingBMPUnit(_ u: UInt16) -> Bool {
        // CJK Unified Ideographs and CJK Symbols/Punctuation (excluding 0x3000 space & 0x302A...0x302F combining marks).
        if (u >= 0x4E00 && u <= 0x9FFF) || (u >= 0x3001 && u <= 0x301F) { return true }
        // General Punctuation: dashes (en/em), quotes, bullet, ellipsis, primes, etc.
        // Excludes 0x2000...0x200F (spaces/ZWJ/bidi) and 0x2028...0x202F (separators/bidi).
        if (u >= 0x2010 && u <= 0x2027) || (u >= 0x2030 && u <= 0x205E) { return true }
        // Fullwidth ASCII punctuation (excludes fullwidth digits 0xFF10...0xFF19 and letters 0xFF21...0xFF3A, 0xFF41...0xFF5A).
        if (u >= 0xFF01 && u <= 0xFF0F) || (u >= 0xFF1A && u <= 0xFF20)
            || (u >= 0xFF3B && u <= 0xFF40) || (u >= 0xFF5B && u <= 0xFF5E) { return true }
        // Assigned Currency Symbols (includes Euro U+20AC; excludes 0x20A8 Rupee compatibility ligature).
        if u >= 0x20A0 && u <= 0x20C0 && u != 0x20A8 { return true }
        // Arrows (includes right arrow U+2192).
        if u >= 0x2190 && u <= 0x21FF { return true }
        // Latin-1 non-folding punctuation, currency (£, ¥), degree (°), middle dot (·), and basic math signs.
        // Excludes ordinals, soft hyphen, compatibility superscripts (², ³, ¹), micro (µ), fractions, and all Latin letters.
        if (u >= 0x00A1 && u <= 0x00A7)
            || u == 0x00A9 || u == 0x00AB || u == 0x00AC || u == 0x00AE
            || u == 0x00B0 || u == 0x00B1 || u == 0x00B6 || u == 0x00B7
            || u == 0x00BB || u == 0x00BF || u == 0x00D7 || u == 0x00F7 { return true }
        // Basic Math Operators without canonical ASCII decompositions (excludes ≠ U+2260, ≮ U+226E, ≯ U+226F).
        return u == 0x2212 || u == 0x221E || u == 0x2248 || u == 0x2264 || u == 0x2265
    }

    @inline(__always)
    private static func isASCIIWhitespace(_ u: UInt16) -> Bool {
        u == 0x0020 || (u >= 0x0009 && u <= 0x000D)
    }

    private static func asciiNonWhitespaceMask(of string: String) -> UInt64 {
        var mask: UInt64 = 0
        for u in string.utf16 where u < 0x0080 && !isASCIIWhitespace(u) {
            let lo = (u >= 65 && u <= 90) ? (u | 32) : u
            mask |= UInt64(1) &<< UInt64(lo & 63)
        }
        return mask
    }

    fileprivate static func scanUTF16Lower(_ string: String, allowNonFoldingBMP: Bool) -> (units: [UInt16], mask: UInt64)? {
        var units: [UInt16] = []
        units.reserveCapacity(string.utf16.count)
        var mask: UInt64 = 0
        for u in string.utf16 {
            if u < 0x0080 {
                // Route multiline needles containing LF/CR to ICU to preserve \r\n grapheme boundaries.
                if !allowNonFoldingBMP && (u == 0x000A || u == 0x000D) { return nil }
                let lo = (u >= 65 && u <= 90) ? (u | 32) : u
                units.append(lo)
                mask |= UInt64(1) &<< UInt64(lo & 63)
            } else if allowNonFoldingBMP && isNonFoldingBMPUnit(u) {
                units.append(u)
            } else { return nil }
        }
        return (units, mask)
    }

    public let entries: [CompiledNeedle]
    public var isEmpty: Bool { entries.isEmpty }
    private let minASCIILen: Int
    private let hasUnicode: Bool
    private let exactPhraseIndex: ExactClipPhraseIndex

    public init(clippedTexts: [String]) {
        self.exactPhraseIndex = ExactClipPhraseIndex(texts: clippedTexts)
        var compiled: [CompiledNeedle] = []
        compiled.reserveCapacity(clippedTexts.count)
        var seen = Set<String>()
        var minLen = Int.max
        var anyUnicode = false

        for raw in clippedTexts {
            let trimmed = raw.dsTrimmed
            guard !trimmed.isEmpty else { continue }
            let normalized = ReviewSentenceExtractor.normalizeForMatching(trimmed)
            guard normalized.count >= 2 else { continue }
            let lead = normalized.first.map(ReviewSelectableTextView.isASCIIWordChar) ?? false
            let trail = normalized.last.map(ReviewSelectableTextView.isASCIIWordChar) ?? false
            if lead && trail && normalized.count < 3 { continue }

            let ascii = Self.scanUTF16Lower(normalized, allowNonFoldingBMP: false)
            let dedupKey = ascii.map { String(utf16CodeUnits: $0.units, count: $0.units.count) } ?? normalized
            guard seen.insert(dedupKey).inserted else { continue }
            if let ascii, !ascii.units.isEmpty { minLen = min(minLen, ascii.units.count) } else { anyUnicode = true }

            let hasWhitespace = normalized.contains(where: { $0.isWhitespace || $0.isNewline })
            let normalizedTokens = hasWhitespace
                ? normalized.split(whereSeparator: { $0.isWhitespace || $0.isNewline }).map(String.init)
                : [normalized]
            var asciiTokens: [[UInt16]]? = nil
            var nonWhitespaceMask: UInt64 = 0
            var minFlexibleLength = 0
            if normalizedTokens.count >= 2 {
                var tokenUnits: [[UInt16]] = []
                tokenUnits.reserveCapacity(normalizedTokens.count)
                var allASCII = true
                for token in normalizedTokens {
                    if let scanned = Self.scanUTF16Lower(token, allowNonFoldingBMP: false) {
                        tokenUnits.append(scanned.units)
                        nonWhitespaceMask |= scanned.mask
                        minFlexibleLength += scanned.units.count
                    } else {
                        allASCII = false
                        nonWhitespaceMask |= Self.asciiNonWhitespaceMask(of: token)
                    }
                }
                if allASCII {
                    asciiTokens = tokenUnits
                    minFlexibleLength += normalizedTokens.count - 1
                } else {
                    minFlexibleLength = 0
                }
            } else {
                nonWhitespaceMask = Self.asciiNonWhitespaceMask(of: normalized)
                minFlexibleLength = ascii?.units.count ?? 0
            }

            compiled.append(CompiledNeedle(
                rawTrimmed: trimmed, normalized: normalized, normalizedTokens: normalizedTokens,
                asciiLower: ascii?.units, asciiLowerTokens: asciiTokens,
                requiredMask: ascii?.mask ?? 0, nonWhitespaceMask: nonWhitespaceMask,
                minFlexibleLength: minFlexibleLength, firstUnit: ascii?.units.first ?? 0,
                checkLeading: lead, checkTrailing: trail, hasWhitespace: hasWhitespace
            ))
        }
        self.entries = compiled
        self.minASCIILen = minLen
        self.hasUnicode = anyUnicode
    }

    public static func shared(for clippedTexts: [String]) -> ClippedTextMatcher {
        clippedTexts.isEmpty ? .empty : ClippedTextMatcherCache.shared.matcher(for: clippedTexts)
    }

    public func containsExactPhrase(_ phrase: String) -> Bool {
        exactPhraseIndex.contains(phrase)
    }

    public struct PreparedHaystack: Sendable {
        public let normalizedText: String
        public let utf16Length: Int
        public let fastLower: [UInt16]?
        public let asciiMask: UInt64

        public init(_ rawText: String) {
            let normalized = ReviewSentenceExtractor.normalizeForMatching(rawText)
            let scanned = ClippedTextMatcher.scanUTF16Lower(normalized, allowNonFoldingBMP: true)
            self.normalizedText = normalized
            self.utf16Length = scanned?.units.count ?? normalized.utf16.count
            self.fastLower = scanned?.units
            self.asciiMask = scanned?.mask ?? 0
        }
    }

    public func matchedRanges(in text: String, maxMatchesPerNeedle: Int = 3) -> [NSRange] {
        guard !entries.isEmpty, !text.isEmpty, maxMatchesPerNeedle > 0 else { return [] }
        if !hasUnicode && text.utf8.count < minASCIILen { return [] }
        let haystack = PreparedHaystack(text)
        guard haystack.utf16Length > 0 else { return [] }
        var ranges: [NSRange] = []
        for entry in entries { appendMatches(for: entry, in: haystack, maxMatches: maxMatchesPerNeedle, into: &ranges) }
        return ranges
    }

    public func flexibleWhitespaceMatchedRanges(in text: String, maxMatchesPerNeedle: Int = 3) -> [NSRange] {
        guard !entries.isEmpty, !text.isEmpty, maxMatchesPerNeedle > 0 else { return [] }
        let haystack = PreparedHaystack(text)
        guard haystack.utf16Length > 0 else { return [] }
        var ranges: [NSRange] = []
        var localMatches: [NSRange] = []
        localMatches.reserveCapacity(maxMatchesPerNeedle)
        for entry in entries {
            localMatches.removeAll(keepingCapacity: true)
            appendMatches(for: entry, in: haystack, maxMatches: maxMatchesPerNeedle, into: &localMatches)
            if !localMatches.isEmpty {
                ranges.append(contentsOf: localMatches)
            } else if entry.hasWhitespace {
                appendFlexibleWhitespaceMatches(for: entry, in: haystack, maxMatches: maxMatchesPerNeedle, into: &localMatches)
                if !localMatches.isEmpty { ranges.append(contentsOf: localMatches) }
            }
        }
        return ranges
    }

    public func matchedRangesAcrossBlocks(_ blocks: [String], maxMatchesPerNeedle: Int = 3) -> [BlockMatch] {
        guard !entries.isEmpty, !blocks.isEmpty, maxMatchesPerNeedle > 0 else { return [] }
        let haystacks = blocks.map(PreparedHaystack.init)
        var results: [BlockMatch] = []
        var localMatches: [NSRange] = []
        localMatches.reserveCapacity(maxMatchesPerNeedle)
        for entry in entries {
            var entryHits = 0
            for (blockIndex, haystack) in haystacks.enumerated() where entryHits < maxMatchesPerNeedle {
                localMatches.removeAll(keepingCapacity: true)
                let remaining = maxMatchesPerNeedle - entryHits
                appendMatches(for: entry, in: haystack, maxMatches: remaining, into: &localMatches)
                if localMatches.isEmpty && entry.hasWhitespace {
                    appendFlexibleWhitespaceMatches(for: entry, in: haystack, maxMatches: remaining, into: &localMatches)
                }
                for range in localMatches {
                    results.append(BlockMatch(blockIndex: blockIndex, range: range))
                    entryHits += 1
                }
            }
        }
        return results
    }

    internal func appendMatches(
        for entry: CompiledNeedle, in haystack: PreparedHaystack, maxMatches: Int, into outRanges: inout [NSRange]
    ) {
        guard maxMatches > 0, haystack.utf16Length > 0 else { return }
        if let lower = haystack.fastLower, let needle = entry.asciiLower {
            guard needle.count <= lower.count, (entry.requiredMask & ~haystack.asciiMask) == 0 else { return }
            return Self.scanUTF16(needle: needle, entry: entry, in: lower, maxMatches: maxMatches, into: &outRanges)
        }
        let matches = ReviewSelectableTextView.findWordBoundedRanges(
            of: entry.normalized, in: haystack.normalizedText, maxMatches: maxMatches
        )
        for sr in matches {
            let r = NSRange(sr, in: haystack.normalizedText)
            if GlyphHighlightGeometry.isValidRange(r, inLength: haystack.utf16Length), r.length > 0 { outRanges.append(r) }
        }
    }

    internal func appendFlexibleWhitespaceMatches(
        for entry: CompiledNeedle, in haystack: PreparedHaystack, maxMatches: Int, into outRanges: inout [NSRange]
    ) {
        guard maxMatches > 0, haystack.utf16Length > 0, entry.normalizedTokens.count >= 2 else { return }
        if let lower = haystack.fastLower {
            if entry.nonWhitespaceMask != 0 && (entry.nonWhitespaceMask & ~haystack.asciiMask) != 0 { return }
            if let asciiTokens = entry.asciiLowerTokens {
                guard lower.count >= entry.minFlexibleLength else { return }
                return Self.scanUTF16FlexibleWhitespace(
                    tokens: asciiTokens, entry: entry, in: lower, maxMatches: maxMatches, into: &outRanges
                )
            }
        }
        Self.scanUnicodeFlexibleWhitespace(
            tokens: entry.normalizedTokens, entry: entry, in: haystack.normalizedText,
            utf16Length: haystack.utf16Length, maxMatches: maxMatches, into: &outRanges
        )
    }

    @inline(__always)
    private static func isASCIIWordLower(_ u: UInt16) -> Bool { (u >= 97 && u <= 122) || (u >= 48 && u <= 57) || u == 95 }

    private static func scanUTF16(
        needle: [UInt16], entry: CompiledNeedle, in haystack: [UInt16], maxMatches: Int, into outRanges: inout [NSRange]
    ) {
        let hCount = haystack.count
        let nCount = needle.count
        let lastStart = hCount - nCount
        guard lastStart >= 0 else { return }
        haystack.withUnsafeBufferPointer { hBuf in
            needle.withUnsafeBufferPointer { nBuf in
                guard let hPtr = hBuf.baseAddress, let nPtr = nBuf.baseAddress else { return }
                var foundCount = 0
                var pos = 0
                while pos <= lastStart && foundCount < maxMatches {
                    var k = 0
                    if hPtr[pos] == entry.firstUnit {
                        k = 1
                        while k < nCount && hPtr[pos + k] == nPtr[k] { k += 1 }
                    }
                    guard k == nCount else {
                        pos += 1
                        continue
                    }
                    let endPos = pos + nCount
                    if (!entry.checkLeading || pos == 0 || !isASCIIWordLower(hPtr[pos - 1]))
                        && (!entry.checkTrailing || endPos == hCount || !isASCIIWordLower(hPtr[endPos])) {
                        outRanges.append(NSRange(location: pos, length: nCount))
                        foundCount += 1
                    }
                    pos = endPos
                }
            }
        }
    }

    private static func scanUTF16FlexibleWhitespace(
        tokens: [[UInt16]], entry: CompiledNeedle, in haystack: [UInt16], maxMatches: Int, into outRanges: inout [NSRange]
    ) {
        let hCount = haystack.count
        let minLen = entry.minFlexibleLength
        guard tokens.count >= 2, minLen > 0, hCount >= minLen else { return }
        let firstToken = tokens[0]
        let firstLen = firstToken.count
        guard firstLen > 0 else { return }
        let firstUnit = firstToken[0]
        let lastStart = hCount - minLen
        let tokenCount = tokens.count

        haystack.withUnsafeBufferPointer { hBuf in
            guard let hPtr = hBuf.baseAddress else { return }
            var foundCount = 0
            var pos = 0
            while pos <= lastStart && foundCount < maxMatches {
                if hPtr[pos] != firstUnit {
                    pos += 1
                    continue
                }
                var k = 1
                while k < firstLen && hPtr[pos + k] == firstToken[k] { k += 1 }
                guard k == firstLen else {
                    pos += 1
                    continue
                }

                var cursor = pos + firstLen
                var matchedAll = true
                var tokenIdx = 1
                while tokenIdx < tokenCount {
                    let wsStart = cursor
                    while cursor < hCount && isASCIIWhitespace(hPtr[cursor]) { cursor += 1 }
                    guard cursor > wsStart else {
                        matchedAll = false
                        break
                    }
                    let token = tokens[tokenIdx]
                    let tLen = token.count
                    guard cursor + tLen <= hCount else {
                        matchedAll = false
                        break
                    }
                    var j = 0
                    while j < tLen && hPtr[cursor + j] == token[j] { j += 1 }
                    guard j == tLen else {
                        matchedAll = false
                        break
                    }
                    cursor += tLen
                    tokenIdx += 1
                }

                guard matchedAll else {
                    pos += 1
                    continue
                }

                let endPos = cursor
                if (!entry.checkLeading || pos == 0 || !isASCIIWordLower(hPtr[pos - 1]))
                    && (!entry.checkTrailing || endPos == hCount || !isASCIIWordLower(hPtr[endPos])) {
                    outRanges.append(NSRange(location: pos, length: endPos - pos))
                    foundCount += 1
                }
                pos = endPos
            }
        }
    }

    private static func scanUnicodeFlexibleWhitespace(
        tokens: [String], entry: CompiledNeedle, in haystack: String, utf16Length: Int,
        maxMatches: Int, into outRanges: inout [NSRange]
    ) {
        guard tokens.count >= 2, !haystack.isEmpty, maxMatches > 0 else { return }
        let firstToken = tokens[0]
        guard !firstToken.isEmpty else { return }
        let end = haystack.endIndex
        var searchStart = haystack.startIndex
        var foundCount = 0

        while searchStart < end && foundCount < maxMatches,
              let firstRange = haystack.range(of: firstToken, options: [.caseInsensitive], range: searchStart..<end) {
            var cursor = firstRange.upperBound
            var matchedAll = true
            for tokenIdx in 1..<tokens.count {
                let wsStart = cursor
                while cursor < end && (haystack[cursor].isWhitespace || haystack[cursor].isNewline) {
                    cursor = haystack.index(after: cursor)
                }
                guard cursor > wsStart else {
                    matchedAll = false
                    break
                }
                guard let tokenRange = haystack.range(
                    of: tokens[tokenIdx], options: [.caseInsensitive, .anchored], range: cursor..<end
                ) else {
                    matchedAll = false
                    break
                }
                cursor = tokenRange.upperBound
            }

            guard matchedAll else {
                searchStart = firstRange.lowerBound < end ? haystack.index(after: firstRange.lowerBound) : end
                continue
            }

            let matchRange = firstRange.lowerBound..<cursor
            if ReviewTextSpanSearch.isWordBoundarySafe(
                matchRange, in: haystack, checkLeading: entry.checkLeading, checkTrailing: entry.checkTrailing, allowUnderscore: true
            ) {
                let nsRange = NSRange(matchRange, in: haystack)
                if GlyphHighlightGeometry.isValidRange(nsRange, inLength: utf16Length), nsRange.length > 0 {
                    outRanges.append(nsRange)
                    foundCount += 1
                }
            }
            searchStart = cursor
        }
    }
}

private final class ClippedTextMatcherCache: Sendable {
    static let shared = ClippedTextMatcherCache()
    private static let maxEntries = 24

    private struct State {
        var entries: [(texts: [String], addr: UnsafeRawPointer?, count: Int, matcher: ClippedTextMatcher, access: UInt64)] = []
        var clock: UInt64 = 0
    }

    private let state = OSAllocatedUnfairLock<State>(uncheckedState: State())

    private init() {
        ViewsMemoryCacheRegistry.shared.registerPurgeHandler { [weak self] in
            self?.state.withLockUnchecked { $0.entries.removeAll(keepingCapacity: false) }
        }
    }

    func matcher(for texts: [String]) -> ClippedTextMatcher {
        let count = texts.count
        let addr = texts.withUnsafeBufferPointer { $0.baseAddress.map { UnsafeRawPointer($0) } }
        if let hit: ClippedTextMatcher = state.withLockUnchecked({ state in
            let idx = addr.flatMap { a in state.entries.indices.first { state.entries[$0].count == count && state.entries[$0].addr == a } }
                ?? state.entries.indices.first { state.entries[$0].count == count && state.entries[$0].texts == texts }
            guard let idx else { return nil }
            state.clock &+= 1
            state.entries[idx].access = state.clock
            return state.entries[idx].matcher
        }) { return hit }

        let built = ClippedTextMatcher(clippedTexts: texts)
        state.withLockUnchecked { state in
            if state.entries.count >= Self.maxEntries, let oldest = state.entries.indices.min(by: { state.entries[$0].access < state.entries[$1].access }) {
                state.entries.remove(at: oldest)
            }
            state.clock &+= 1
            state.entries.append((texts, addr, count, built, state.clock))
        }
        return built
    }
}

public struct ReviewQuestionClipContext {
    public let clippedTexts: [String]
    internal let clippedMatcher: ClippedTextMatcher
    public let overlayAnchorRef: ReviewOverlayAnchorRef
    public let selectionCoordinator: ReviewTextSelectionCoordinator
    public let onClipSelection: (ReviewClipSelectionPayload) -> Void
    public let onQuickClip: (ReviewClipSelectionPayload) -> Void
    public let onToggleDirectClip: (ReviewClipSelectionPayload) -> Void
    public let onClearSelection: () -> Void
    public let onLookUp: (String, CGPoint) -> Void

    public init(
        clippedTexts: [String], overlayAnchorRef: ReviewOverlayAnchorRef, selectionCoordinator: ReviewTextSelectionCoordinator,
        onClipSelection: @escaping (ReviewClipSelectionPayload) -> Void, onQuickClip: @escaping (ReviewClipSelectionPayload) -> Void,
        onToggleDirectClip: @escaping (ReviewClipSelectionPayload) -> Void = { _ in },
        onClearSelection: @escaping () -> Void, onLookUp: @escaping (String, CGPoint) -> Void
    ) {
        self.clippedTexts = clippedTexts
        self.clippedMatcher = ClippedTextMatcher.shared(for: clippedTexts)
        self.overlayAnchorRef = overlayAnchorRef
        self.selectionCoordinator = selectionCoordinator
        self.onClipSelection = onClipSelection
        self.onQuickClip = onQuickClip
        self.onToggleDirectClip = onToggleDirectClip
        self.onClearSelection = onClearSelection
        self.onLookUp = onLookUp
    }

    public func isStructurallyEqual(to other: ReviewQuestionClipContext) -> Bool {
        (clippedMatcher === other.clippedMatcher || clippedTexts == other.clippedTexts)
            && overlayAnchorRef === other.overlayAnchorRef && selectionCoordinator === other.selectionCoordinator
    }

    public func isPhraseClipped(_ phrase: String) -> Bool {
        clippedMatcher.containsExactPhrase(phrase)
    }
}

internal extension NSAttributedString.Key {
    static let reviewClippableIndex = NSAttributedString.Key("ielts.review.clippableIndex")
    static let reviewNeutralHighlight = NSAttributedString.Key("ielts.review.neutralHighlight")
}

public struct ReviewSelectableTextView: NSViewRepresentable {
    internal struct PlainTextSpec: Hashable {
        let text: String
        let font: NSFont
        let color: NSColor
        let lineSpacingTenths: Int
        let mark: DS.TextMark?
    }

    internal enum ContentSource {
        case attributed(NSAttributedString)
        case lazyAttributed(() -> NSAttributedString)
        case plain(PlainTextSpec)

        func resolve() -> NSAttributedString {
            switch self {
            case .attributed(let attr): return attr
            case .lazyAttributed(let builder): return builder()
            case .plain(let s):
                return ReviewSelectableTextView.makePlainAttributedString(
                    s.text, font: s.font, color: s.color, lineSpacing: CGFloat(s.lineSpacingTenths) / 10.0, mark: s.mark
                )
            }
        }
    }

    internal let contentSource: ContentSource
    public var attributedText: NSAttributedString { contentSource.resolve() }
    public let contentKey: AnyHashable
    public var maximumNumberOfLines: Int? = nil
    public var clippableTargets: [ReviewClippableTarget] = []
    public var clippedTexts: [String] = []
    public var contextMode: ReviewSelectionContextMode = .defaultSentence
    public var wholeUnitMenuTitle = "整段"
    public var sentenceMenuTitle = "所在原句"
    public var fillsProposedWidth = true
    public var menuExtras: ReviewSelectableContextMenuExtras? = nil
    public let overlayAnchorRef: ReviewOverlayAnchorRef
    public let selectionCoordinator: ReviewTextSelectionCoordinator
    public var onTap: (() -> Void)? = nil
    public let onClipSelection: (ReviewClipSelectionPayload) -> Void
    public var onQuickClip: ((ReviewClipSelectionPayload) -> Void)? = nil
    public let onClearSelection: () -> Void
    public let onLookUp: (String, CGPoint) -> Void

    @Environment(\.isIntentRevealActive) private var isIntentRevealActive

    public static func makePlainAttributedString(
        _ text: String, font: NSFont = DS.Font.nsBody, color: NSColor = DS.Color.nsInk,
        lineSpacing: CGFloat = DS.Font.lineSpacingBodyMultiline, mark: DS.TextMark? = nil
    ) -> NSAttributedString {
        var attrs: [NSAttributedString.Key: Any] = [
            .font: font, .foregroundColor: color, .paragraphStyle: ReviewParagraphStyleCache.style(lineSpacing: lineSpacing),
        ]
        if let mark { attrs.merge(mark.nsAttributes()) { _, new in new } }
        return NSAttributedString(string: text, attributes: attrs)
    }

    @MainActor
    public final class Coordinator {
        var lastContentKey: AnyHashable?
        var lastClippableTargets: [ReviewClippableTarget] = []
        var lastClippedMatcher: ClippedTextMatcher?
        var lastClippedRanges: [NSRange] = []
        var hasAppliedContent = false
    }

    public func makeCoordinator() -> Coordinator { Coordinator() }

    public func makeNSView(context: Context) -> ReviewSelectableNSTextView {
        let storage = NSTextStorage()
        let lm = NSLayoutManager()
        storage.addLayoutManager(lm)
        let tc = NSTextContainer(size: NSSize(width: 420, height: CGFloat.greatestFiniteMagnitude))
        tc.widthTracksTextView = false
        tc.lineFragmentPadding = 0
        lm.addTextContainer(tc)

        let tv = ReviewSelectableNSTextView(frame: .zero, textContainer: tc)
        tv.isEditable = false
        tv.isSelectable = true
        tv.drawsBackground = false
        tv.backgroundColor = .clear
        tv.textContainerInset = .zero
        tv.isRichText = true
        tv.importsGraphics = false
        tv.allowsUndo = false
        tv.isAutomaticLinkDetectionEnabled = false
        tv.isAutomaticQuoteSubstitutionEnabled = false
        tv.isAutomaticDashSubstitutionEnabled = false
        tv.isVerticallyResizable = false
        tv.isHorizontallyResizable = false
        syncView(tv, context: context, isInitialMount: true)
        return tv
    }

    public func updateNSView(_ nsView: ReviewSelectableNSTextView, context: Context) {
        syncView(nsView, context: context, isInitialMount: false)
    }

    private func syncView(_ tv: ReviewSelectableNSTextView, context: Context, isInitialMount: Bool) {
        tv.props = self
        tv.overlayAnchorRef = overlayAnchorRef
        tv.selectionCoordinator = selectionCoordinator
        tv.obsSurface = context.environment.obsScreen.dsNonEmpty ?? "review.text"
        tv.obsEntityContext = context.environment.obsEntityContext
        tv.setHoverTrackingEnabled(isIntentRevealActive && context.environment.isIntentRevealActive)
        if let tc = tv.textContainer {
            let limit = max(0, maximumNumberOfLines ?? 0)
            let mode: NSLineBreakMode = limit > 0 ? .byTruncatingTail : .byWordWrapping
            if tc.maximumNumberOfLines != limit || tc.lineBreakMode != mode {
                tc.maximumNumberOfLines = limit
                tc.lineBreakMode = mode
                tv.resetLayoutMeasurementCaches()
                tv.needsDisplay = true
                if !isInitialMount && tv.superview != nil { tv.invalidateIntrinsicContentSize() }
            }
        }
        applyContent(to: tv, coordinator: context.coordinator, isInitialMount: isInitialMount)
    }

    public static func dismantleNSView(_ nsView: ReviewSelectableNSTextView, coordinator: Coordinator) {
        nsView.clearHoverState(clearActiveCard: true, dismissReason: .dismantle, removeTracking: true)
        if nsView.window?.firstResponder === nsView { nsView.window?.makeFirstResponder(nil) }
        if nsView.selectionCoordinator?.activeTextView === nsView { nsView.selectionCoordinator?.activeTextView = nil }
        nsView.props = nil
        nsView.overlayAnchorRef = nil
        nsView.selectionCoordinator = nil
        coordinator.hasAppliedContent = false
    }

    public func sizeThatFits(_ proposal: ProposedViewSize, nsView: ReviewSelectableNSTextView, context: Context) -> CGSize? {
        guard let pw = proposal.width, pw.isFinite else { return nsView.measuredUnconstrainedSize() }
        return pw > 8
            ? nsView.measuredSize(forWidth: pw, fillsProposedWidth: fillsProposedWidth)
            : CGSize(width: max(0, pw), height: nsView.minimumLineHeight())
    }

    private func applyContent(to textView: ReviewSelectableNSTextView, coordinator: Coordinator, isInitialMount: Bool) {
        let matcher = ClippedTextMatcher.shared(for: clippedTexts)
        let baseChanged = !coordinator.hasAppliedContent
            || coordinator.lastContentKey != contentKey || coordinator.lastClippableTargets != clippableTargets
        guard baseChanged || coordinator.lastClippedMatcher !== matcher else { return }

        coordinator.lastClippedMatcher = matcher
        let resolvedBase = baseChanged ? contentSource.resolve() : nil
        let nextClippedRanges = matcher.matchedRanges(in: resolvedBase?.string ?? textView.sourceText, maxMatchesPerNeedle: 3)
        if !baseChanged { guard nextClippedRanges != coordinator.lastClippedRanges else { return } }
        let baseAttr = resolvedBase ?? contentSource.resolve()
        if baseChanged {
            coordinator.hasAppliedContent = true
            coordinator.lastContentKey = contentKey
            coordinator.lastClippableTargets = clippableTargets
        }
        coordinator.lastClippedRanges = nextClippedRanges

        let savedSelection = (baseChanged && isInitialMount) ? NSRange(location: 0, length: 0) : textView.selectedRange()
        let prevText = textView.sourceText
        let (decorated, clippableRanges) = Self.decorateAttributedStringWithRanges(
            baseAttr, clippableTargets: clippableTargets, precomputedClippedRanges: nextClippedRanges
        )
        var neutralRanges: [NSRange] = []
        decorated.enumerateAttribute(.reviewNeutralHighlight, in: NSRange(location: 0, length: decorated.length)) { val, r, _ in
            if (val as? Bool) == true, r.length > 0 { neutralRanges.append(r) }
        }

        let sameText = !baseChanged || (!isInitialMount && prevText == decorated.string)
        if baseChanged { textView.sourceText = decorated.string }
        textView.textStorage?.setAttributedString(decorated)
        textView.applyKnownClippableRanges(
            clippableRanges, neutralHighlightRanges: neutralRanges,
            savedClippedRanges: nextClippedRanges, invalidateLayoutCaches: baseChanged
        )
        if baseChanged && !isInitialMount && textView.superview != nil { textView.invalidateIntrinsicContentSize() }
        if savedSelection.length > 0 {
            let valid = sameText && GlyphHighlightGeometry.isValidRange(savedSelection, inLength: textView.textStorage?.length ?? 0)
            textView.setSelectedRange(valid ? savedSelection : NSRange(location: 0, length: 0))
        }
    }

    private static func decorateAttributedStringWithRanges(
        _ base: NSAttributedString, clippableTargets: [ReviewClippableTarget], precomputedClippedRanges: [NSRange]
    ) -> (attributed: NSAttributedString, clippableRanges: [(range: NSRange, targetIndex: Int)]) {
        let docLen = base.length
        guard (!clippableTargets.isEmpty || !precomputedClippedRanges.isEmpty), docLen > 0 else { return (base, []) }

        var foundClippable: [(range: NSRange, targetIndex: Int)] = []
        if !clippableTargets.isEmpty {
            let normalizedFull = ReviewSentenceExtractor.normalizeForMatching(base.string)
            var occupied: [NSRange] = []
            for (index, target) in clippableTargets.enumerated() {
                let needle = ReviewSentenceExtractor.normalizeForMatching(target.phrase.dsTrimmed)
                guard !needle.isEmpty,
                      let sr = findNonOverlappingRange(of: needle, in: normalizedFull, occupiedNSRanges: occupied) else { continue }
                let nsRange = NSRange(sr, in: normalizedFull)
                guard nsRange.length > 0, GlyphHighlightGeometry.isValidRange(nsRange, inLength: docLen) else { continue }
                occupied.append(nsRange)
                foundClippable.append((nsRange, index))
            }
        }
        guard !foundClippable.isEmpty || !precomputedClippedRanges.isEmpty else { return (base, []) }

        let mutable = NSMutableAttributedString(attributedString: base)
        for item in foundClippable {
            let existingFont = mutable.attribute(.font, at: item.range.location, effectiveRange: nil) as? NSFont
            let font = (existingFont?.pointSize ?? 16) >= 15 ? DS.Font.nsReadingStrong : DS.Font.nsBodyStrong
            mutable.addAttributes(
                [.font: font, .foregroundColor: DS.Color.nsInk, .reviewClippableIndex: item.targetIndex], range: item.range
            )
        }
        if !precomputedClippedRanges.isEmpty {
            let clippedAttrs = DS.TextMark.saved.nsAttributes()
            for r in precomputedClippedRanges where r.length > 0 && GlyphHighlightGeometry.isValidRange(r, inLength: docLen) {
                mutable.addAttributes(clippedAttrs, range: r)
            }
        }
        return (mutable, foundClippable)
    }

    private static func findNonOverlappingRange(
        of needle: String, in haystack: String, occupiedNSRanges: [NSRange]
    ) -> Range<String.Index>? {
        for options in [String.CompareOptions([]), [.caseInsensitive, .diacriticInsensitive]] {
            var start = haystack.startIndex
            while start < haystack.endIndex, let found = haystack.range(of: needle, options: options, range: start..<haystack.endIndex) {
                let candidate = NSRange(found, in: haystack)
                if !occupiedNSRanges.contains(where: { NSIntersectionRange($0, candidate).length > 0 }) { return found }
                start = found.upperBound
            }
        }
        return nil
    }

    static func isASCIIWordChar(_ ch: Character) -> Bool { ch.isASCII && (ch.isLetter || ch.isNumber || ch == "_") }

    public static func findWordBoundedRanges(
        of needle: String, in haystack: String, maxMatches: Int,
        options: String.CompareOptions = [.caseInsensitive, .diacriticInsensitive], allowShortASCII: Bool = false
    ) -> [Range<String.Index>] {
        guard !needle.isEmpty, !haystack.isEmpty, maxMatches > 0 else { return [] }
        let checkLead = needle.first.map(isASCIIWordChar) ?? false
        let checkTrail = needle.last.map(isASCIIWordChar) ?? false
        if !allowShortASCII && checkLead && checkTrail && needle.count < 3 { return [] }
        var results: [Range<String.Index>] = []
        var start = haystack.startIndex
        while start < haystack.endIndex && results.count < maxMatches,
              let found = haystack.range(of: needle, options: options, range: start..<haystack.endIndex) {
            let leadOK = !checkLead || found.lowerBound == haystack.startIndex
                || !isASCIIWordChar(haystack[haystack.index(before: found.lowerBound)])
            let trailOK = !checkTrail || found.upperBound == haystack.endIndex || !isASCIIWordChar(haystack[found.upperBound])
            if leadOK && trailOK { results.append(found) }
            start = found.upperBound
        }
        return results
    }
}

extension ReviewSelectableTextView {
    public init(
        plainText: String, font: NSFont = DS.Font.nsBody, color: NSColor = DS.Color.nsInk,
        lineSpacing: CGFloat = DS.Font.lineSpacingBodyMultiline, mark: DS.TextMark? = nil,
        maximumNumberOfLines: Int? = nil, clippableTargets: [ReviewClippableTarget] = [], clippedTexts: [String] = [],
        contextMode: ReviewSelectionContextMode = .defaultSentence, wholeUnitMenuTitle: String = "整段",
        sentenceMenuTitle: String = "所在原句", fillsProposedWidth: Bool = true,
        menuExtras: ReviewSelectableContextMenuExtras? = nil, overlayAnchorRef: ReviewOverlayAnchorRef,
        selectionCoordinator: ReviewTextSelectionCoordinator, onTap: (() -> Void)? = nil,
        onClipSelection: @escaping (ReviewClipSelectionPayload) -> Void, onQuickClip: ((ReviewClipSelectionPayload) -> Void)? = nil,
        onClearSelection: @escaping () -> Void, onLookUp: @escaping (String, CGPoint) -> Void
    ) {
        let spec = PlainTextSpec(
            text: plainText, font: font, color: color, lineSpacingTenths: Int((lineSpacing * 10).rounded()), mark: mark
        )
        self.init(
            contentSource: .plain(spec), contentKey: AnyHashable(spec),
            maximumNumberOfLines: maximumNumberOfLines, clippableTargets: clippableTargets, clippedTexts: clippedTexts,
            contextMode: contextMode, wholeUnitMenuTitle: wholeUnitMenuTitle, sentenceMenuTitle: sentenceMenuTitle,
            fillsProposedWidth: fillsProposedWidth, menuExtras: menuExtras, overlayAnchorRef: overlayAnchorRef,
            selectionCoordinator: selectionCoordinator, onTap: onTap, onClipSelection: onClipSelection,
            onQuickClip: onQuickClip, onClearSelection: onClearSelection, onLookUp: onLookUp
        )
    }
}

public final class ReviewSelectableNSTextView: NSTextView {
    private typealias RectGroup = (range: NSRange, targetIndex: Int, rects: [NSRect])
    private typealias TargetHit = (range: NSRange, targetIndex: Int, target: ReviewClippableTarget, rects: [NSRect], hitRect: NSRect)

    private final class MenuActionBox: NSObject {
        let run: () -> Void
        init(_ run: @escaping () -> Void) { self.run = run }
    }

    fileprivate var props: ReviewSelectableTextView?
    weak var overlayAnchorRef: ReviewOverlayAnchorRef?
    weak var selectionCoordinator: ReviewTextSelectionCoordinator?
    var sourceText = ""
    var obsSurface: String = "review.text"
    var obsEntityContext: [String: String] = [:]

    private var clippableTargets: [ReviewClippableTarget] { props?.clippableTargets ?? [] }
    private var clippableRanges: [(range: NSRange, targetIndex: Int)] = []
    private var neutralHighlightRanges: [NSRange] = []
    private var savedClippedRanges: [NSRange] = []
    private var contentVersion: UInt64 = 0
    private var cachedGeometryKey: (UInt64, Int, Int, Int, Int, NSAppearance.Name)?
    private var cachedClippableGroups: [RectGroup] = []
    private var cachedNeutralHighlightRects: [NSRect] = []
    private var measuredCache: [(version: UInt64, widthBucket: Int, fills: Bool, size: CGSize)] = []
    private var lastUnconstrainedVersion: UInt64?
    private var lastUnconstrainedSize: CGSize = .zero
    private var lastCursorKey: (UInt64, Int)?
    public private(set) var isHoverTrackingEnabled = true
    private var clippableTrackingArea: NSTrackingArea?
    private var hoveredClippableTargetIndex: Int?
    private var activeCardClippableRange: NSRange?
    private var lastEmittedHoverRange: NSRange?

    public override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    public override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        cachedGeometryKey = nil
        needsDisplay = true
    }

    public override func drawBackground(in rect: NSRect) {
        super.drawBackground(in: rect)
        guard !clippableRanges.isEmpty || !neutralHighlightRanges.isEmpty else { return }
        let (groups, neutralRects) = resolvedHighlightGeometry()
        let activeRects = (hoveredClippableTargetIndex != nil || activeCardClippableRange != nil)
            ? groups.filter {
                $0.targetIndex == hoveredClippableTargetIndex
                    || (activeCardClippableRange != nil && $0.range == activeCardClippableRange)
            }.flatMap(\.rects)
            : []
        let layers: [([NSRect], NSColor)] = [
            (neutralRects, DS.Color.nsFillSelected),
            (groups.flatMap(\.rects), DS.Color.nsAccentHighlight),
            (activeRects, DS.Color.nsAccentTint),
        ]
        for (rects, color) in layers where !rects.isEmpty {
            color.setFill()
            for r in rects where r.intersects(rect) { r.fill(using: .sourceOver) }
        }
    }

    func resetLayoutMeasurementCaches() {
        contentVersion &+= 1
        cachedGeometryKey = nil
        cachedClippableGroups = []
        cachedNeutralHighlightRects = []
        lastUnconstrainedVersion = nil
        measuredCache.removeAll(keepingCapacity: true)
    }

    func applyKnownClippableRanges(
        _ knownRanges: [(range: NSRange, targetIndex: Int)], neutralHighlightRanges nextNeutral: [NSRange] = [],
        savedClippedRanges nextSaved: [NSRange] = [], invalidateLayoutCaches: Bool
    ) {
        let hadClippable = !clippableRanges.isEmpty
        clippableRanges = knownRanges
        neutralHighlightRanges = nextNeutral
        savedClippedRanges = nextSaved
        if invalidateLayoutCaches {
            resetLayoutMeasurementCaches()
            hoveredClippableTargetIndex = nil
            activeCardClippableRange = nil
            lastEmittedHoverRange = nil
        } else {
            cachedGeometryKey = nil
            cachedNeutralHighlightRects = []
        }
        needsDisplay = true
        if isHoverTrackingEnabled && (!knownRanges.isEmpty || hadClippable) { window?.invalidateCursorRects(for: self) }
        if hadClippable != !knownRanges.isEmpty { updateTrackingAreas() }
    }

    func clearHoverState(clearActiveCard: Bool = false, dismissReason: ReviewHoverDismissReason? = nil, removeTracking: Bool = false) {
        if removeTracking, let existing = clippableTrackingArea {
            removeTrackingArea(existing)
            clippableTrackingArea = nil
        }
        let redraw = hoveredClippableTargetIndex != nil || (clearActiveCard && activeCardClippableRange != nil)
        hoveredClippableTargetIndex = nil
        if clearActiveCard { activeCardClippableRange = nil }
        if lastEmittedHoverRange != nil {
            lastEmittedHoverRange = nil
            if let dismissReason { overlayAnchorRef?.hoverSink?.dismissHoverPreviewIfNeeded(reason: dismissReason) }
            else { overlayAnchorRef?.hoverSink?.handleClippableTargetHoverExit(sourceTextView: self) }
        }
        if redraw && dismissReason == nil { needsDisplay = true }
    }

    public func setHoverTrackingEnabled(_ enabled: Bool) {
        guard isHoverTrackingEnabled != enabled else { return }
        isHoverTrackingEnabled = enabled
        if !enabled { clearHoverState(clearActiveCard: true, removeTracking: true) }
        else if !clippableRanges.isEmpty { updateTrackingAreas() }
        if !clippableRanges.isEmpty { window?.invalidateCursorRects(for: self) }
    }

    public func setActiveCardClippableRange(_ range: NSRange?) {
        guard activeCardClippableRange != range else { return }
        activeCardClippableRange = range
        if range == nil { hoveredClippableTargetIndex = nil }
        needsDisplay = true
    }

    @discardableResult
    private func syncContainerWidth(_ targetWidth: CGFloat) -> Bool {
        guard let tc = textContainer, abs(tc.containerSize.width - targetWidth) > 0.5 else { return false }
        tc.containerSize = NSSize(width: targetWidth, height: CGFloat.greatestFiniteMagnitude)
        cachedGeometryKey = nil
        return true
    }

    private func laidOutSize(lm: NSLayoutManager, tc: NSTextContainer, fixedWidth: CGFloat?) -> CGSize {
        let width: CGFloat = fixedWidth ?? {
            var maxW: CGFloat = 0
            let gr = lm.glyphRange(for: tc)
            if gr.length > 0 {
                lm.enumerateLineFragments(forGlyphRange: gr) { _, used, _, _, _ in if used.maxX.isFinite { maxW = max(maxW, used.maxX) } }
            }
            return max(8, ceil(maxW + 2))
        }()
        return CGSize(width: width, height: max(16, ceil(lm.usedRect(for: tc).height + 2)))
    }

    func measuredSize(forWidth width: CGFloat, fillsProposedWidth: Bool) -> CGSize {
        guard let tc = textContainer, let lm = layoutManager else { return CGSize(width: width, height: 20) }
        let targetWidth = max(16, width)
        let bucket = GlyphHighlightGeometry.quantize(targetWidth)
        let match = measuredCache.first {
            $0.version == contentVersion && $0.widthBucket == bucket && $0.fills == fillsProposedWidth
        }
        if let hit = match { return hit.size }
        syncContainerWidth(targetWidth)
        lm.ensureLayout(for: tc)
        let raw = laidOutSize(lm: lm, tc: tc, fixedWidth: fillsProposedWidth ? targetWidth : nil)
        let resolved = CGSize(width: min(targetWidth, raw.width), height: raw.height)
        if measuredCache.count >= 4 { measuredCache.removeFirst() }
        measuredCache.append((contentVersion, bucket, fillsProposedWidth, resolved))
        return resolved
    }

    func minimumLineHeight() -> CGFloat {
        guard let storage = textStorage, storage.length > 0,
              let font = storage.attribute(.font, at: 0, effectiveRange: nil) as? NSFont else { return 20 }
        return max(16, ceil(font.ascender - font.descender + font.leading + 2))
    }

    func measuredUnconstrainedSize() -> CGSize {
        if lastUnconstrainedVersion == contentVersion { return lastUnconstrainedSize }
        guard let tc = textContainer, let lm = layoutManager else { return CGSize(width: 120, height: 20) }
        let prevSize = tc.containerSize
        tc.containerSize = NSSize(width: CGFloat.greatestFiniteMagnitude, height: CGFloat.greatestFiniteMagnitude)
        lm.ensureLayout(for: tc)
        let resolved = laidOutSize(lm: lm, tc: tc, fixedWidth: nil)
        tc.containerSize = prevSize
        cachedGeometryKey = nil
        lastUnconstrainedVersion = contentVersion
        lastUnconstrainedSize = resolved
        return resolved
    }

    public override func layout() {
        super.layout()
        let targetWidth = max(16, bounds.width)
        let widthChanged = syncContainerWidth(targetWidth)
        guard isHoverTrackingEnabled, !isHiddenOrHasHiddenAncestor, !clippableRanges.isEmpty else { return }
        let key = (contentVersion, GlyphHighlightGeometry.quantize(targetWidth))
        if widthChanged || lastCursorKey.map({ $0 != key }) ?? true {
            lastCursorKey = key
            window?.invalidateCursorRects(for: self)
        }
    }

    public override func resetCursorRects() {
        super.resetCursorRects()
        guard isHoverTrackingEnabled, !isHiddenOrHasHiddenAncestor else { return }
        for g in resolvedHighlightGeometry().clippable { for r in g.rects { addCursorRect(r, cursor: .pointingHand) } }
    }

    public override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let existing = clippableTrackingArea { removeTrackingArea(existing) }
        clippableTrackingArea = nil
        guard isHoverTrackingEnabled, !isHiddenOrHasHiddenAncestor else { return }
        guard !clippableRanges.isEmpty else { return }
        let area = NSTrackingArea(
            rect: .zero, options: [.mouseEnteredAndExited, .mouseMoved, .activeInKeyWindow, .inVisibleRect], owner: self, userInfo: nil
        )
        addTrackingArea(area)
        clippableTrackingArea = area
    }

    public override func mouseEntered(with event: NSEvent) {
        super.mouseEntered(with: event)
        handlePointerHover(atWindowPoint: event.locationInWindow)
    }

    public override func mouseMoved(with event: NSEvent) {
        super.mouseMoved(with: event)
        handlePointerHover(atWindowPoint: event.locationInWindow)
    }

    public override func mouseExited(with event: NSEvent) {
        super.mouseExited(with: event)
        clearHoverState()
    }

    private func hoverPayload(for hit: TargetHit) -> ReviewClipSelectionPayload? {
        buildClipPayload(
            forCharacterRange: hit.range, explicitTarget: hit.target,
            anchorRectOverride: overlayRect(forCachedGroupRects: hit.rects, hitRect: hit.hitRect)
        )
    }

    private func isRangeClipped(_ range: NSRange) -> Bool {
        range.length > 0 && savedClippedRanges.contains { $0.location <= range.location && NSMaxRange($0) >= NSMaxRange(range) }
    }

    private func handlePointerHover(atWindowPoint windowPoint: NSPoint) {
        guard isHoverTrackingEnabled, !isHiddenOrHasHiddenAncestor, !clippableRanges.isEmpty,
              window?.isKeyWindow == true, NSEvent.pressedMouseButtons == 0,
              selectedRange().length == 0, selectionCoordinator?.hasActiveSelection != true,
              DesktopMenuManager.shared.activeSession == nil,
              let hit = clippableTargetHit(at: convert(windowPoint, from: nil))
        else { return clearHoverState() }

        if hoveredClippableTargetIndex != hit.targetIndex {
            hoveredClippableTargetIndex = hit.targetIndex
            needsDisplay = true
        }
        guard lastEmittedHoverRange != hit.range, let hoverSink = overlayAnchorRef?.hoverSink,
              let ctx = overlayAnchorRef?.clipTargetContext, let payload = hoverPayload(for: hit) else { return }
        lastEmittedHoverRange = hit.range
        hoverSink.handleClippableTargetHover(
            payload: payload, sourceTextView: self, targetRange: hit.range, isAlreadyClipped: isRangeClipped(hit.range), context: ctx
        )
    }

    private func activateSelection(_ range: NSRange, explicitTarget: ReviewClippableTarget? = nil) {
        selectionCoordinator?.registerSelection(in: self)
        if let payload = buildClipPayload(forCharacterRange: range, explicitTarget: explicitTarget) { props?.onClipSelection(payload) }
    }

    private func clearAndNotifySelection() {
        selectionCoordinator?.clearSelection()
        props?.onClearSelection()
    }

    public override func mouseDown(with event: NSEvent) {
        let startPoint = convert(event.locationInWindow, from: nil)
        let prevSelection = selectedRange()
        let hadSelection = prevSelection.length > 0
        super.mouseDown(with: event)

        let endPoint = convert(window?.mouseLocationOutsideOfEventStream ?? event.locationInWindow, from: nil)
        let selection = selectedRange()
        if selection.length > 0 {
            overlayAnchorRef?.hoverSink?.dismissHoverPreviewIfNeeded(reason: .dragSelectionStart)
            return activateSelection(selection)
        }
        guard hypot(endPoint.x - startPoint.x, endPoint.y - startPoint.y) < 4 else { return clearAndNotifySelection() }

        if let hit = clippableTargetHit(at: endPoint) {
            var meta = obsEntityContext
            meta["phrase"] = hit.target.phrase
            meta["is_clipped"] = isRangeClipped(hit.range) ? "1" : "0"
            if let unitTitle = props?.wholeUnitMenuTitle, !unitTitle.isEmpty { meta["unit_title"] = unitTitle }
            let (entityType, entityId) = ObsContextHelper.resolveEntity(from: meta)
            ObservabilityLifecycleBridge.shared.recorder?.recordClick(
                controlId: "clippable_target_tap",
                surface: obsSurface,
                eventType: .uiClick,
                entityType: entityType ?? "clippable_target",
                entityId: entityId ?? hit.target.phrase,
                meta: meta
            )
            if let hoverSink = overlayAnchorRef?.hoverSink, let ctx = overlayAnchorRef?.clipTargetContext,
               let payload = hoverPayload(for: hit) {
                selectionCoordinator?.clearSelection()
                lastEmittedHoverRange = hit.range
                hoverSink.handleClippableTargetClick(
                    payload: payload, sourceTextView: self, targetRange: hit.range,
                    isAlreadyClipped: isRangeClipped(hit.range), context: ctx
                )
                return
            }
            if hadSelection && prevSelection == hit.range { return clearAndNotifySelection() }
            setSelectedRange(hit.range)
            return activateSelection(hit.range, explicitTarget: hit.target)
        }
        clearAndNotifySelection()
        if !hadSelection && event.clickCount == 1 { props?.onTap?() }
    }

    public override func keyUp(with event: NSEvent) {
        super.keyUp(with: event)
        guard event.modifierFlags.contains(.shift)
            || ((123...126).contains(event.keyCode) && selectionCoordinator?.activeTextView === self) else { return }
        let sel = selectedRange()
        if sel.length > 0 { activateSelection(sel) } else { clearAndNotifySelection() }
    }

    public override func selectAll(_ sender: Any?) {
        super.selectAll(sender)
        if selectedRange().length > 0 {
            var meta = obsEntityContext
            meta["action"] = "select_all"
            if let unitTitle = props?.wholeUnitMenuTitle, !unitTitle.isEmpty { meta["unit_title"] = unitTitle }
            ObservabilityLifecycleBridge.shared.recorder?.recordClick(
                controlId: "selectable_text_select_all",
                surface: obsSurface,
                eventType: .menuAction,
                entityType: "text_selection",
                entityId: "select_all",
                meta: meta
            )
            activateSelection(selectedRange())
        }
    }

    public override func cancelOperation(_ sender: Any?) {
        if selectedRange().length > 0 || selectionCoordinator?.activeTextView === self {
            WindowKeyDownMonitor.recordHandledShortcut(
                actionId: "selectable_text_clear_selection",
                surface: obsSurface,
                keyCombo: "esc",
                meta: obsEntityContext.isEmpty ? nil : obsEntityContext
            )
            clearAndNotifySelection()
        }
        else { super.cancelOperation(sender) }
    }

    public override func performKeyEquivalent(with event: NSEvent) -> Bool {
        guard event.modifierFlags.intersection(.deviceIndependentFlagsMask) == .command,
              event.charactersIgnoringModifiers?.lowercased() == "s",
              window?.firstResponder === self, selectedRange().length > 0 else { return super.performKeyEquivalent(with: event) }
        WindowKeyDownMonitor.recordHandledShortcut(
            actionId: "selectable_text_quick_clip",
            surface: obsSurface,
            event: event,
            meta: obsEntityContext.isEmpty ? nil : obsEntityContext
        )
        if let payload = buildClipPayload(forCharacterRange: selectedRange(), explicitTarget: nil) {
            (props?.onQuickClip ?? props?.onClipSelection)?(payload)
        }
        return true
    }

    @discardableResult
    func lookUpCurrentSelection(fallbackText: String? = nil) -> Bool {
        guard let anchor = GlyphHighlightGeometry.selectionLookupAnchor(
            in: self, fallbackText: fallbackText, requireVisibleRect: true
        ) else { return false }
        LocalDictionaryPopoverPresenter.shared.present(term: anchor.term, relativeTo: anchor.rect, of: self)
        return true
    }

    @objc private func handleMenuAction(_ sender: NSMenuItem) { (sender.representedObject as? MenuActionBox)?.run() }

    private func makeMenuItem(_ title: String, itemId: String, key: String = "", action: @escaping () -> Void) -> NSMenuItem {
        let item = DSAppKitMenuBuilder.makeItem(
            title: title, action: #selector(handleMenuAction(_:)), keyEquivalent: key,
            target: self, representedObject: MenuActionBox(action),
            obsSurface: obsSurface, obsMenuId: "selectable_text_context_menu",
            obsItemId: itemId, obsMeta: obsEntityContext.isEmpty ? nil : obsEntityContext
        )
        if !key.isEmpty { item.keyEquivalentModifierMask = .command }
        return item
    }

    private func copyText(_ raw: String) {
        let copied = ReviewSentenceExtractor.clean(raw)
        guard !copied.isEmpty else { return }
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(copied, forType: .string)
    }

    public override func menu(for event: NSEvent) -> NSMenu? {
        overlayAnchorRef?.hoverSink?.dismissHoverPreviewIfNeeded(reason: .contextMenu)
        guard let storage = textStorage, storage.length > 0 else { return super.menu(for: event) }

        let wholeRange = NSRange(location: 0, length: storage.length)
        let localPoint = convert(event.locationInWindow, from: nil)
        let sel = selectedRange()
        let hit = (sel.length == 0) ? clippableTargetHit(at: localPoint) : nil
        let hasValidSel = sel.length > 0 && GlyphHighlightGeometry.isValidRange(sel, inLength: storage.length)
        let range = hasValidSel ? sel : (hit?.range ?? wholeRange)
        let target = hasValidSel ? nil : hit?.target
        let hasPartial = hasValidSel || hit != nil

        func clipRange(_ r: NSRange, target t: ReviewClippableTarget? = nil, quick: Bool = false) -> () -> Void {
            { [weak self] in
                guard let self else { return }
                if quick, let onQuick = self.props?.onQuickClip,
                   let clip = self.buildClipPayload(forCharacterRange: r, explicitTarget: t) { return onQuick(clip) }
                self.setSelectedRange(r)
                self.activateSelection(r, explicitTarget: t)
            }
        }
        func clipExtra(_ extra: ReviewExtraMenuItem, anchor: NSRange) -> () -> Void {
            { [weak self] in
                guard let self else { return }
                let text = ReviewSentenceExtractor.clean(extra.text)
                let ctx = ReviewSentenceExtractor.clean(extra.contextSentence)
                guard !text.isEmpty, !ctx.isEmpty else { return }
                let hl = StudyClip.resolveHighlightRange(selectedText: text, contextSentence: ctx, start: 0, end: text.count)
                self.selectionCoordinator?.clearSelection()
                self.props?.onClipSelection(ReviewClipSelectionPayload(
                    selectedText: text, contextSentence: ctx, highlightStart: hl.start, highlightEnd: hl.end,
                    noteHint: extra.noteHint.dsTrimmed, anchorRect: self.overlayRect(forCharacterRange: anchor)
                ))
            }
        }
        func copyRange(_ r: NSRange) -> () -> Void {
            { [weak self] in if let self, let sr = Range(r, in: self.sourceText) { self.copyText(String(self.sourceText[sr])) } }
        }

        var clipItems: [NSMenuItem] = []
        var copyItems: [NSMenuItem] = []
        let wholeTitle = props?.wholeUnitMenuTitle ?? "整段"
        if hasPartial {
            clipItems.append(makeMenuItem(
                target != nil ? "高分表达" : "选中内容", itemId: target != nil ? "selectable_menu_clip_target" : "selectable_menu_clip_selection",
                key: target == nil ? "s" : "",
                action: clipRange(range, target: target, quick: target == nil)
            ))
            copyItems.append(makeMenuItem("选中内容", itemId: "selectable_menu_copy_selection", key: "c", action: copyRange(range)))
            if let p = buildClipPayload(forCharacterRange: range, explicitTarget: nil),
               !p.contextSentence.isEmpty, p.contextSentence.caseInsensitiveCompare(p.selectedText) != .orderedSame {
                let extra = ReviewExtraMenuItem(
                    title: props?.sentenceMenuTitle ?? "所在原句", text: p.contextSentence, contextSentence: p.contextSentence
                )
                clipItems.append(makeMenuItem(extra.title, itemId: "selectable_menu_clip_sentence", action: clipExtra(extra, anchor: range)))
                copyItems.append(makeMenuItem(extra.title, itemId: "selectable_menu_copy_sentence") { [weak self] in self?.copyText(extra.text) })
            }
        } else {
            let extras = props?.menuExtras
            clipItems = (extras?.clipItems ?? []).map {
                makeMenuItem($0.title, itemId: "selectable_menu_clip_extra", action: clipExtra($0, anchor: wholeRange))
            }
            if clipItems.isEmpty {
                clipItems.append(makeMenuItem(wholeTitle, itemId: "selectable_menu_clip_whole", action: clipRange(wholeRange)))
                if let first = clippableRanges.first, clippableTargets.indices.contains(first.targetIndex) {
                    clipItems.append(makeMenuItem(
                        "高分表达", itemId: "selectable_menu_clip_target",
                        action: clipRange(first.range, target: clippableTargets[first.targetIndex])
                    ))
                }
            }
            copyItems = (extras?.copyItems ?? []).map { item in
                makeMenuItem(item.title, itemId: "selectable_menu_copy_extra") { [weak self] in self?.copyText(item.text) }
            }
            if copyItems.isEmpty { copyItems.append(makeMenuItem(wholeTitle, itemId: "selectable_menu_copy_whole", action: copyRange(wholeRange))) }
        }

        let lookupRange = hasPartial ? range : (wordRange(at: localPoint) ?? range)
        let menu = NSMenu()
        if !clipItems.isEmpty { menu.addItem(DSAppKitMenuBuilder.makeSubmenuItem(title: "收入", items: clipItems)) }
        if !copyItems.isEmpty { menu.addItem(DSAppKitMenuBuilder.makeSubmenuItem(title: "复制", items: copyItems)) }
        menu.addItem(makeMenuItem("查词", itemId: "selectable_menu_lookup") { [weak self] in
            guard let self else { return }
            let raw = Range(lookupRange, in: self.sourceText).map { ReviewSentenceExtractor.clean(String(self.sourceText[$0])) } ?? ""
            let term = raw.isEmpty ? (self.props?.menuExtras?.fallbackLookupTerm ?? "") : raw
            guard !term.isEmpty else { return }
            if lookupRange.length > 0, let rect = GlyphHighlightGeometry.boundingRect(forCharacterRange: lookupRange, in: self) {
                return LocalDictionaryPopoverPresenter.shared.present(term: term, relativeTo: rect, of: self)
            }
            let overlay = self.overlayRect(forCharacterRange: lookupRange)
            self.props?.onLookUp(term, CGPoint(x: overlay.midX, y: overlay.maxY))
        })
        var openMeta = obsEntityContext
        openMeta["has_selection"] = hasValidSel ? "1" : "0"
        openMeta["has_target_hit"] = hit != nil ? "1" : "0"
        openMeta["unit_title"] = wholeTitle
        DSAppKitMenuBuilder.recordMenuOpen(
            menuId: "selectable_text_context_menu",
            surface: obsSurface,
            itemCount: menu.items.count,
            meta: openMeta
        )
        return menu
    }

    private func wordRange(at localPoint: NSPoint) -> NSRange? {
        guard let storage = textStorage, storage.length > 0 else { return nil }
        let idx = min(characterIndexForInsertion(at: localPoint), storage.length - 1)
        for charIdx in (idx > 0 ? [idx, idx - 1] : [idx]) {
            let word = selectionRange(forProposedRange: NSRange(location: charIdx, length: 0), granularity: .selectByWord)
            if word.length > 0, let sr = Range(word, in: sourceText),
               ReviewSentenceExtractor.clean(String(sourceText[sr])).unicodeScalars.contains(where: CharacterSet.alphanumerics.contains) {
                return word
            }
        }
        return nil
    }

    private func clippableTargetHit(at localPoint: NSPoint) -> TargetHit? {
        for g in resolvedHighlightGeometry().clippable where clippableTargets.indices.contains(g.targetIndex) {
            if let hitRect = g.rects.first(where: { $0.insetBy(dx: -2, dy: -2).contains(localPoint) }) {
                return (g.range, g.targetIndex, clippableTargets[g.targetIndex], g.rects, hitRect)
            }
        }
        return nil
    }

    private func overlayRect(forCachedGroupRects groupRects: [NSRect], hitRect: NSRect) -> CGRect {
        guard let anchorView = overlayAnchorRef?.anchorView, let win = window, anchorView.window === win else { return .zero }
        let minY = groupRects.reduce(hitRect.minY) { min($0, $1.minY) }
        let maxY = groupRects.reduce(hitRect.maxY) { max($0, $1.maxY) }
        let local = NSRect(x: hitRect.minX, y: minY, width: hitRect.width, height: max(hitRect.height, maxY - minY))
        return GlyphHighlightGeometry.clampedTopDownAnchorRect(from: convert(local, to: anchorView), in: anchorView)
    }

    private func overlayRect(forCharacterRange range: NSRange) -> CGRect {
        overlayAnchorRef?.anchorView.map { GlyphHighlightGeometry.popoverAnchorRect(forCharacterRange: range, in: self, relativeTo: $0) }
            ?? .zero
    }

    private func buildClipPayload(
        forCharacterRange range: NSRange, explicitTarget: ReviewClippableTarget?, anchorRectOverride: CGRect? = nil
    ) -> ReviewClipSelectionPayload? {
        guard let sr = Range(range, in: sourceText) else { return nil }
        var selected = ReviewSentenceExtractor.clean(String(sourceText[sr]))
        guard !selected.isEmpty else { return nil }
        let matchedTarget = explicitTarget ?? clippableTargets.first {
            ReviewSentenceExtractor.normalizeForMatching($0.phrase.dsTrimmed)
                .caseInsensitiveCompare(ReviewSentenceExtractor.normalizeForMatching(selected)) == .orderedSame
        }

        let resolved: ReviewSentenceExtractor.Result = {
            if let targetCtx = matchedTarget?.context.dsNonEmpty {
                let cleanCtx = ReviewSentenceExtractor.normalizeSpaces(targetCtx)
                let hl = StudyClip.resolveHighlightRange(selectedText: selected, contextSentence: cleanCtx, start: 0, end: selected.count)
                if hl.end > hl.start { return .init(contextSentence: cleanCtx, highlightStart: hl.start, highlightEnd: hl.end) }
            }
            if case .preferredSentences(let candidates) = (props?.contextMode ?? .defaultSentence) {
                if let direct = Self.matchPreferredSentence(selectedText: selected, candidates: candidates) { return direct }
                if let clean = nonStrikethroughSelectionText(in: range), !clean.isEmpty,
                   let match = Self.matchPreferredSentence(selectedText: clean, candidates: candidates) {
                    selected = clean
                    return match
                }
            }
            return ReviewSentenceExtractor.extract(selectedRange: range, in: sourceText)
        }()

        return ReviewClipSelectionPayload(
            selectedText: selected, contextSentence: resolved.contextSentence,
            highlightStart: resolved.highlightStart, highlightEnd: resolved.highlightEnd,
            noteHint: matchedTarget?.meaningHint.dsTrimmed ?? "",
            anchorRect: anchorRectOverride ?? overlayRect(forCharacterRange: range)
        )
    }

    private func nonStrikethroughSelectionText(in range: NSRange) -> String? {
        guard let storage = textStorage, GlyphHighlightGeometry.isValidRange(range, inLength: storage.length),
              range.length > 0 else { return nil }
        var hasStrike = false
        var hasPlain = false
        var kept = ""
        storage.enumerateAttribute(.strikethroughStyle, in: range, options: []) { val, subRange, _ in
            if ((val as? NSNumber)?.intValue ?? 0) != 0 { hasStrike = true } else {
                hasPlain = true
                if let sr = Range(subRange, in: storage.string) { kept.append(contentsOf: storage.string[sr]) }
            }
        }
        guard hasStrike && hasPlain else { return nil }
        let spaced = ReviewSentenceExtractor.normalizeSpaces(kept).split { $0 == " " || $0 == "\t" }.joined(separator: " ")
        return [".", ",", ";", ":", "?", "!"].reduce(spaced) { $0.replacingOccurrences(of: " \($1)", with: $1) }.dsNonEmpty
    }

    private static func matchPreferredSentence(selectedText: String, candidates: [String]) -> ReviewSentenceExtractor.Result? {
        let needle = ReviewSentenceExtractor.normalizeForMatching(selectedText.dsTrimmed)
        let cleaned = candidates.compactMap { raw -> (clean: String, norm: String)? in
            let clean = ReviewSentenceExtractor.clean(raw)
            return clean.isEmpty ? nil : (clean, ReviewSentenceExtractor.normalizeForMatching(clean))
        }
        guard !needle.isEmpty, !cleaned.isEmpty else { return nil }
        for wholeWord in [true, false] {
            for options in [String.CompareOptions([]), [.caseInsensitive, .diacriticInsensitive]] {
                for c in cleaned {
                    let match: Range<String.Index>? = wholeWord
                        ? ReviewSelectableTextView.findWordBoundedRanges(
                            of: needle, in: c.norm, maxMatches: 1, options: options, allowShortASCII: true
                        ).first
                        : c.norm.range(of: needle, options: options)
                    if let match {
                        let s = min(max(0, c.norm.distance(from: c.norm.startIndex, to: match.lowerBound)), c.clean.count)
                        let e = min(max(s, c.norm.distance(from: c.norm.startIndex, to: match.upperBound)), c.clean.count)
                        return .init(contextSentence: c.clean, highlightStart: s, highlightEnd: e)
                    }
                }
            }
        }
        return nil
    }

    private func resolvedHighlightGeometry() -> (clippable: [RectGroup], neutral: [NSRect]) {
        guard (!clippableRanges.isEmpty || !neutralHighlightRanges.isEmpty), let tc = textContainer else {
            cachedClippableGroups = []
            cachedNeutralHighlightRects = []
            cachedGeometryKey = nil
            return ([], [])
        }
        let origin = textContainerOrigin
        let key = (
            contentVersion, GlyphHighlightGeometry.quantize(tc.containerSize.width),
            GlyphHighlightGeometry.quantize(bounds.height), GlyphHighlightGeometry.quantize(origin.x),
            GlyphHighlightGeometry.quantize(origin.y), effectiveAppearance.name
        )
        if let cached = cachedGeometryKey, cached == key { return (cachedClippableGroups, cachedNeutralHighlightRects) }
        func rects(for r: NSRange) -> [NSRect] {
            GlyphHighlightGeometry.lineHighlightRects(forCharacterRange: r, in: self, fallbackFont: DS.Font.nsReadingStrong)
        }
        cachedClippableGroups = clippableRanges.compactMap { item in
            let r = rects(for: item.range)
            return r.isEmpty ? nil : (item.range, item.targetIndex, r)
        }
        cachedNeutralHighlightRects = neutralHighlightRanges.flatMap(rects(for:))
        cachedGeometryKey = key
        return (cachedClippableGroups, cachedNeutralHighlightRects)
    }
}
