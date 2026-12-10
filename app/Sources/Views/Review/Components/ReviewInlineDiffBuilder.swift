import AppKit
import Foundation
import IELTSData
import SwiftUI

/// Bounded-cache AppKit `NSAttributedString` inline diff builder & clip payload sanitizer
/// shared by `WritingDraftPaperView` and `SpeakingUserAttemptPaneView`.
public enum ReviewInlineDiffBuilder {
    public struct Edit: Hashable, Sendable {
        public enum Mode: Hashable, Sendable { case replace, highlight }
        public let originalSlice: String
        public let replacement: String
        public var mode: Mode = .replace
    }

    private struct CacheKey: Hashable, Sendable {
        let original: String
        let edits: [Edit]
    }

    public struct DiffSegment: Equatable, Sendable {
        public enum Kind: Equatable, Sendable { case unchanged, highlighted, removed, separator, added }
        public let kind: Kind
        public let text: String
        public let charStart: Int
        public let charEnd: Int
    }

    public struct NSInlineDiffResult: @unchecked Sendable {
        public let original: String
        public let attributed: NSAttributedString
        public let renderedText: String
        public let correctedSentence: String
        public let segments: [DiffSegment]
        public let hasAppliedFixes: Bool
        public var correctedTranscript: String { correctedSentence }
    }

    private static let cache = ReviewBoundedCache<CacheKey, NSInlineDiffResult>(countLimit: 192)

    public static func plainFallback(for original: String) -> NSInlineDiffResult {
        let attr = ReviewSelectableTextView.makePlainAttributedString(
            original, font: DS.Font.nsReading, color: DS.Color.nsInk, lineSpacing: DS.Font.lineSpacingReading
        )
        let segs = original.isEmpty ? [] : [DiffSegment(kind: .unchanged, text: original, charStart: 0, charEnd: original.count)]
        return NSInlineDiffResult(
            original: original, attributed: attr, renderedText: original,
            correctedSentence: original, segments: segs, hasAppliedFixes: false
        )
    }

    public static func nsInlineDiff(original: String, fixes: [WritingInlineFix]) -> NSInlineDiffResult {
        nsInlineDiff(original: original, edits: fixes.map { Edit(originalSlice: $0.originalSlice, replacement: $0.replacement) })
    }

    public static func nsInlineDiff(original: String, annotations: [SpeakingInlineAnnotation]) -> NSInlineDiffResult {
        nsInlineDiff(original: original, edits: annotations.map {
            Edit(
                originalSlice: $0.originalSlice, replacement: $0.replacement,
                mode: ($0.replacement.trimmedReviewText.isEmpty && $0.category == .pronunciation) ? .highlight : .replace
            )
        })
    }

    public static func nsInlineDiff(original: String, edits: [Edit]) -> NSInlineDiffResult {
        guard !original.isEmpty else {
            return NSInlineDiffResult(
                original: "", attributed: NSAttributedString(), renderedText: "",
                correctedSentence: "", segments: [], hasAppliedFixes: false
            )
        }
        return cache.getOrInsert(CacheKey(original: original, edits: edits)) { computeNSInlineDiff(original: original, edits: edits) }
    }

    public static func sanitizeClipPayload(
        _ payload: ReviewClipSelectionPayload, diffResult: NSInlineDiffResult
    ) -> ReviewClipSelectionPayload {
        guard diffResult.hasAppliedFixes else { return payload }
        let renderedSpaces = ReviewSentenceExtractor.normalizeSpaces(diffResult.renderedText)
        let renderedNorm = renderedSpaces.trimmedReviewText
        let contextNorm = ReviewSentenceExtractor.normalizeSpaces(payload.contextSentence).trimmedReviewText
        let correctedNorm = ReviewSentenceExtractor.normalizeSpaces(diffResult.correctedSentence).trimmedReviewText
        let originalNorm = ReviewSentenceExtractor.normalizeSpaces(diffResult.original).trimmedReviewText
        let fellBack = renderedNorm != correctedNorm && renderedNorm != originalNorm
            && (contextNorm == renderedNorm || (!contextNorm.isEmpty && renderedNorm.contains(contextNorm)
                && !correctedNorm.contains(contextNorm) && !originalNorm.contains(contextNorm)))
        if fellBack {
            let baseOffset = (contextNorm != renderedNorm ? renderedSpaces.range(of: contextNorm) : nil)
                .map { renderedSpaces.distance(from: renderedSpaces.startIndex, to: $0.lowerBound) }
                ?? renderedSpaces.prefix(while: \.isWhitespace).count
            let rawStart = max(0, min(baseOffset + payload.highlightStart, diffResult.renderedText.count))
            let rawEnd = max(rawStart, min(baseOffset + payload.highlightEnd, diffResult.renderedText.count))
            if rawStart < rawEnd {
                let preferCorrected = (payload.highlightStart == 0 && payload.highlightEnd >= contextNorm.count)
                    || diffResult.segments.contains { max($0.charStart, rawStart) < min($0.charEnd, rawEnd) && $0.kind == .added }
                let keptKind: DiffSegment.Kind = preferCorrected ? .added : .removed
                let cleanSelected = normalizeCleanSentence(diffResult.segments.compactMap { seg -> String? in
                    let lo = max(seg.charStart, rawStart)
                    let hi = min(seg.charEnd, rawEnd)
                    guard lo < hi, seg.kind == .unchanged || seg.kind == .highlighted || seg.kind == keptKind else { return nil }
                    let sLo = max(0, min(lo - seg.charStart, seg.text.count))
                    let sHi = max(sLo, min(hi - seg.charStart, seg.text.count))
                    guard sLo < sHi else { return nil }
                    let loIdx = seg.text.index(seg.text.startIndex, offsetBy: sLo)
                    return String(seg.text[loIdx..<seg.text.index(seg.text.startIndex, offsetBy: sHi)])
                }.joined())
                let targetFull = preferCorrected ? correctedNorm : originalNorm
                if !cleanSelected.isEmpty, !targetFull.isEmpty {
                    let fullMatch = targetFull.range(of: cleanSelected)
                        ?? targetFull.range(of: cleanSelected, options: [.caseInsensitive, .diacriticInsensitive])
                    let ext: ReviewSentenceExtractor.Result = fullMatch.map {
                        ReviewSentenceExtractor.extract(selectedRange: NSRange($0, in: targetFull), in: targetFull)
                    } ?? {
                        let r = StudyClip.resolveHighlightRange(
                            selectedText: cleanSelected, contextSentence: targetFull, start: 0, end: cleanSelected.count
                        )
                        return .init(contextSentence: targetFull, highlightStart: r.start, highlightEnd: r.end)
                    }()
                    return .init(
                        selectedText: cleanSelected, contextSentence: ext.contextSentence.nonEmptyReview ?? targetFull,
                        highlightStart: ext.highlightStart, highlightEnd: ext.highlightEnd,
                        noteHint: payload.noteHint, anchorRect: payload.anchorRect
                    )
                }
            }
        }
        if contextNorm == correctedNorm, !originalNorm.isEmpty, originalNorm != correctedNorm,
           payload.highlightStart >= 0, payload.highlightEnd > payload.highlightStart, payload.highlightEnd <= correctedNorm.count {
            let matched = correctedNorm.index(correctedNorm.startIndex, offsetBy: payload.highlightStart)
                ..< correctedNorm.index(correctedNorm.startIndex, offsetBy: payload.highlightEnd)
            if !isWordBoundarySafe(matched, in: correctedNorm, checkEndpoints: true),
               let m = ReviewTextSpanSearch.findWordBoundedRange(of: payload.selectedText, in: originalNorm, options: [])
                   ?? ReviewTextSpanSearch.findWordBoundedRange(
                       of: payload.selectedText, in: originalNorm, options: [.caseInsensitive, .diacriticInsensitive]
                   ) {
                let start = max(0, originalNorm.distance(from: originalNorm.startIndex, to: m.lowerBound))
                let end = max(start, originalNorm.distance(from: originalNorm.startIndex, to: m.upperBound))
                return .init(
                    selectedText: payload.selectedText, contextSentence: originalNorm, highlightStart: start, highlightEnd: end,
                    noteHint: payload.noteHint, anchorRect: payload.anchorRect
                )
            }
        }
        return payload
    }

    public static func findNonOverlapping(
        needle: String, in haystack: String, existing: [Range<String.Index>]
    ) -> Range<String.Index>? {
        let passes: [(String.CompareOptions, Bool)] = needle.allSatisfy(ReviewTextSpanSearch.isASCIIAlnum)
            ? [([], true), ([.caseInsensitive], true), ([], false), ([.caseInsensitive], false)]
            : [([], false), ([.caseInsensitive], false)]
        for (options, requireBoundary) in passes {
            var searchStart = haystack.startIndex
            while searchStart < haystack.endIndex,
                  let found = haystack.range(of: needle, options: options, range: searchStart..<haystack.endIndex) {
                if !existing.contains(where: { $0.overlaps(found) })
                    && (!requireBoundary || isWordBoundarySafe(found, in: haystack, checkEndpoints: false)) { return found }
                searchStart = found.upperBound
            }
        }
        return nil
    }

    private static func computeNSInlineDiff(original: String, edits: [Edit]) -> NSInlineDiffResult {
        guard !edits.isEmpty else { return plainFallback(for: original) }
        var matches: [(range: Range<String.Index>, edit: Edit)] = []
        for edit in edits {
            if let needle = edit.originalSlice.nonEmptyReview,
               let found = findNonOverlapping(needle: needle, in: original, existing: matches.map(\.range)) {
                matches.append((found, edit))
            }
        }
        guard !matches.isEmpty else { return plainFallback(for: original) }
        matches.sort { $0.range.lowerBound < $1.range.lowerBound }

        let para = ReviewParagraphStyleCache.style(lineSpacing: DS.Font.lineSpacingReading)
        let baseAttrs: [NSAttributedString.Key: Any] = [.font: DS.Font.nsReading, .foregroundColor: DS.Color.nsInk, .paragraphStyle: para]
        let removedAttrs = DS.TextMark.deleted.nsAttributes().merging([.font: DS.Font.nsReading, .paragraphStyle: para]) { a, _ in a }
        let highlightedAttrs = baseAttrs.merging([.reviewNeutralHighlight: true]) { $1 }
        let addedAttrs: [NSAttributedString.Key: Any] = [
            .font: DS.Font.nsReadingStrong, .foregroundColor: DS.Color.nsAccent, .paragraphStyle: para,
        ]

        let result = NSMutableAttributedString()
        var segments: [DiffSegment] = []
        var charCursor = 0
        var corrected = ""
        var cursor = original.startIndex

        func append(_ text: String, kind: DiffSegment.Kind, attrs: [NSAttributedString.Key: Any], keepInCorrected: Bool = false) {
            guard !text.isEmpty else { return }
            result.append(NSAttributedString(string: text, attributes: attrs))
            segments.append(.init(kind: kind, text: text, charStart: charCursor, charEnd: charCursor + text.count))
            charCursor += text.count
            if keepInCorrected { corrected.append(text) }
        }

        for (range, edit) in matches {
            if cursor < range.lowerBound {
                append(String(original[cursor..<range.lowerBound]), kind: .unchanged, attrs: baseAttrs, keepInCorrected: true)
            }
            let slice = String(original[range])
            let repl = edit.replacement.trimmedReviewText
            if edit.mode == .highlight {
                append(slice, kind: .highlighted, attrs: highlightedAttrs, keepInCorrected: true)
            } else {
                append(slice, kind: .removed, attrs: removedAttrs)
                if !repl.isEmpty {
                    append(" ", kind: .separator, attrs: baseAttrs)
                    append(repl, kind: .added, attrs: addedAttrs, keepInCorrected: true)
                }
            }
            cursor = range.upperBound
        }
        if cursor < original.endIndex { append(String(original[cursor...]), kind: .unchanged, attrs: baseAttrs, keepInCorrected: true) }

        let cleaned = normalizeCleanSentence(corrected)
        return NSInlineDiffResult(
            original: original, attributed: result, renderedText: result.string,
            correctedSentence: cleaned.isEmpty ? original : cleaned, segments: segments, hasAppliedFixes: true
        )
    }

    private static func normalizeCleanSentence(_ raw: String) -> String {
        var cleaned = ReviewSentenceExtractor.normalizeSpaces(raw)
        while cleaned.contains("  ") { cleaned = cleaned.replacingOccurrences(of: "  ", with: " ") }
        for punct in [".", ",", ";", ":", "?", "!"] { cleaned = cleaned.replacingOccurrences(of: " \(punct)", with: punct) }
        return cleaned.trimmedReviewText
    }

    private static func isWordBoundarySafe(_ range: Range<String.Index>, in text: String, checkEndpoints: Bool) -> Bool {
        let selected = text[range]
        let isAlnum = ReviewTextSpanSearch.isASCIIAlnum
        let checkLeading = !checkEndpoints || (selected.first.map(isAlnum) ?? false)
        let checkTrailing = !checkEndpoints || (selected.last.map(isAlnum) ?? false)
        if checkLeading && range.lowerBound > text.startIndex && isAlnum(text[text.index(before: range.lowerBound)]) { return false }
        if checkTrailing && range.upperBound < text.endIndex && isAlnum(text[range.upperBound]) { return false }
        return true
    }
}
