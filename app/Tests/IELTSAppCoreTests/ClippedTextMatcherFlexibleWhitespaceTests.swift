import Foundation
import XCTest
import IELTSViews

final class ClippedTextMatcherFlexibleWhitespaceTests: XCTestCase {
    private struct BlockMatch: Equatable {
        let blockIndex: Int
        let range: NSRange
    }

    private static func matchAcrossBlocks(
        using matcher: ClippedTextMatcher,
        blocks: [String],
        maxMatchesPerNeedle: Int = 3
    ) -> [BlockMatch] {
        guard !matcher.isEmpty, !blocks.isEmpty, maxMatchesPerNeedle > 0 else { return [] }
        let haystacks = blocks.map(ClippedTextMatcher.PreparedHaystack.init)
        var results: [BlockMatch] = []
        var localMatches: [NSRange] = []
        localMatches.reserveCapacity(maxMatchesPerNeedle)
        for entry in matcher.entries {
            var entryHits = 0
            for (blockIndex, haystack) in haystacks.enumerated() where entryHits < maxMatchesPerNeedle {
                localMatches.removeAll(keepingCapacity: true)
                let remaining = maxMatchesPerNeedle - entryHits
                matcher.appendMatches(for: entry, in: haystack, maxMatches: remaining, into: &localMatches)
                if localMatches.isEmpty && entry.hasWhitespace {
                    matcher.appendFlexibleWhitespaceMatches(
                        for: entry, in: haystack, maxMatches: remaining, into: &localMatches
                    )
                }
                for range in localMatches {
                    results.append(BlockMatch(blockIndex: blockIndex, range: range))
                    entryHits += 1
                }
            }
        }
        return results
    }
    // MARK: - Reference Regex Fallback (Previous Implementation)

    private static func isASCIIWordChar(_ ch: Character) -> Bool {
        ch.isASCII && (ch.isLetter || ch.isNumber || ch == "_")
    }

    private static func isWordBoundarySafe(
        _ range: Range<String.Index>,
        in text: String,
        checkLeading: Bool,
        checkTrailing: Bool
    ) -> Bool {
        if checkLeading && range.lowerBound > text.startIndex && isASCIIWordChar(text[text.index(before: range.lowerBound)]) {
            return false
        }
        if checkTrailing && range.upperBound < text.endIndex && isASCIIWordChar(text[range.upperBound]) {
            return false
        }
        return true
    }

    private static func referenceFlexibleRegex(for trimmed: String) -> NSRegularExpression? {
        guard !trimmed.isEmpty, trimmed.count <= 400 else { return nil }
        let tokens = trimmed
            .replacingOccurrences(of: "’", with: "'")
            .replacingOccurrences(of: "‘", with: "'")
            .replacingOccurrences(of: "“", with: "\"")
            .replacingOccurrences(of: "”", with: "\"")
            .split(whereSeparator: { $0.isWhitespace || $0.isNewline })
            .map {
                NSRegularExpression.escapedPattern(for: String($0))
                    .replacingOccurrences(of: "'", with: "['’‘]")
                    .replacingOccurrences(of: "\"", with: "[\"“”]")
            }
        guard !tokens.isEmpty else { return nil }
        return try? NSRegularExpression(pattern: tokens.joined(separator: "\\s+"), options: [.caseInsensitive])
    }

    private static func referenceFlexibleMatches(
        clippedTexts: [String],
        in blocks: [String],
        maxMatchesPerNeedle: Int = 3
    ) -> [BlockMatch] {
        let matcher = ClippedTextMatcher(clippedTexts: clippedTexts)
        guard !matcher.isEmpty, !blocks.isEmpty, maxMatchesPerNeedle > 0 else { return [] }
        var results: [BlockMatch] = []
        for entry in matcher.entries {
            let singleMatcher = ClippedTextMatcher(clippedTexts: [entry.normalized])
            let checkLeading = entry.normalized.first.map(isASCIIWordChar) ?? false
            let checkTrailing = entry.normalized.last.map(isASCIIWordChar) ?? false
            let hasWhitespace = entry.normalized.contains(where: { $0.isWhitespace || $0.isNewline })
            var entryHits = 0
            for (blockIndex, block) in blocks.enumerated() where entryHits < maxMatchesPerNeedle {
                let remaining = maxMatchesPerNeedle - entryHits
                let exact = singleMatcher.matchedRanges(in: block, maxMatchesPerNeedle: remaining)
                if !exact.isEmpty {
                    for range in exact {
                        results.append(BlockMatch(blockIndex: blockIndex, range: range))
                        entryHits += 1
                    }
                } else if hasWhitespace, let regex = referenceFlexibleRegex(for: entry.normalized) {
                    let fullRange = NSRange(block.startIndex..., in: block)
                    for match in regex.matches(in: block, range: fullRange) where entryHits < maxMatchesPerNeedle {
                        if match.range.location != NSNotFound,
                           let swiftRange = Range(match.range, in: block),
                           isWordBoundarySafe(swiftRange, in: block, checkLeading: checkLeading, checkTrailing: checkTrailing) {
                            results.append(BlockMatch(blockIndex: blockIndex, range: match.range))
                            entryHits += 1
                        }
                    }
                }
            }
        }
        return results
    }

    // MARK: - Equivalence Tests

    func testFlexibleWhitespaceEquivalenceAgainstReferenceRegex() {
        let needles: [String] = [
            "rely on",
            "sustainable   urban transit",
            "don\u{2019}t give up",
            "\u{201C}quoted\u{201D} words",
            "local caf\u{00E9}",
            "na\u{00EF}ve visitor",
            "aa b",
            "a b",
            "foo_bar baz",
            "同义 替换",
            "sustainable 方案",
            "line one\r\nline two",
            "eco-friendly\tnetworks",
        ]

        let haystacks: [String] = [
            "Commuters rely\ton public policy and rely\n\non transit, not barely online or rely_on.",
            "Modern cities adopt sustainable\nurban\t\ttransit systems alongside sustainable   urban   transit.",
            "Students don't\ngive\u{00A0}up and never don\u{2018}t   give\tup even when tired.",
            "She said \"quoted\"\nwords and \u{201C}quoted\u{201D}\t\twords matter.",
            "The local\ncaf\u{00E9} serves a na\u{00EF}ve\tvisitor and a local\u{00A0}caf\u{00E9} menu.",
            "Compare aaa  b with xaa  b and aa\nb and cab and a\tb.",
            "Check xfoo_bar baz vs foo_bar\nbaz vs foo_bar baz_2.",
            "这里展示 同义\n替换 以及 sustainable\t方案 的典型用法。",
            "Line one\r\nLine two appears here, and line one\n\tline two appears again.",
            "Many eco-friendly\nnetworks operate across northern regions.",
            "Completely unrelated block with zero matches for any clip.",
            "",
        ]

        let matcher = ClippedTextMatcher(clippedTexts: needles)
        for (idx, text) in haystacks.enumerated() {
            let expected = Self.referenceFlexibleMatches(clippedTexts: needles, in: [text], maxMatchesPerNeedle: 3).map(\.range)
            let actual = Self.matchAcrossBlocks(using: matcher, blocks: [text], maxMatchesPerNeedle: 3).map(\.range)
            XCTAssertEqual(actual, expected, "Flexible whitespace parity mismatch at haystack[\(idx)]: \(text)")
        }

        let expectedMulti = Self.referenceFlexibleMatches(clippedTexts: needles, in: haystacks, maxMatchesPerNeedle: 3)
        let actualMulti = Self.matchAcrossBlocks(using: matcher, blocks: haystacks, maxMatchesPerNeedle: 3)
        XCTAssertEqual(actualMulti, expectedMulti)
    }

    func testMatchedRangesAcrossBlocksPreservesMaxMatchesCap() {
        let blocks: [String] = [
            "First block has rely on as an exact match.",
            "Second block is unrelated.",
            "Third block has rely\non across a newline.",
            "Fourth block has rely\t\ton and rely   on in one block.",
            "Fifth block also has rely on which must be skipped due to cap.",
        ]
        let matcher = ClippedTextMatcher(clippedTexts: ["rely on"])
        let matches = Self.matchAcrossBlocks(using: matcher, blocks: blocks, maxMatchesPerNeedle: 3)
        XCTAssertEqual(matches.count, 3)
        XCTAssertEqual(matches.map(\.blockIndex), [0, 2, 3])
        XCTAssertEqual((blocks[0] as NSString).substring(with: matches[0].range), "rely on")
        XCTAssertEqual((blocks[2] as NSString).substring(with: matches[1].range), "rely\non")
        XCTAssertEqual((blocks[3] as NSString).substring(with: matches[2].range), "rely\t\ton")
    }

    func testCompiledNeedleNormalizedTokensExcludeWhitespace() {
        let matcher = ClippedTextMatcher(clippedTexts: [
            "don\u{2019}t   give\u{00A0}\nup",
            "singleword",
        ])
        XCTAssertEqual(matcher.entries.count, 2)
        XCTAssertEqual(matcher.entries[0].normalizedTokens, ["don't", "give", "up"])
        XCTAssertEqual(matcher.entries[1].normalizedTokens, ["singleword"])
    }

    // MARK: - Benchmark & Zero-Regex Regression Tests

    func testReadingAndListeningWorkloadsFasterThanRegexBaseline() {
        let readingBlocks: [String] = (0..<40).map { idx in
            if idx == 7 {
                return "Paragraph \(idx): Policymakers argue that sustainable\nurban\ttransit reduces metropolitan congestion over time."
            }
            if idx == 23 {
                return "Paragraph \(idx): Coastal communities don\u{2019}t\nrely\u{00A0}on single-source aquifers during dry seasons."
            }
            return "Paragraph \(idx): Historical records describe how regional trade routes evolved across mountain valleys and river deltas."
        }
        let readingClips: [String] = (0..<248).map { "academic phrase \($0) zebra_quill_\($0)" } + [
            "sustainable urban transit",
            "don't rely on",
        ]

        let listeningBlocks: [String] = (0..<80).map { idx in
            if idx == 12 {
                return "Speaker A: We should review the museum\nopening\thours before booking the coach."
            }
            if idx == 55 {
                return "Speaker B: Yes, they\u{2019}ve updated the gallery\u{00A0}admission\npolicy for student groups."
            }
            return "Speaker \(idx % 2 == 0 ? "A" : "B"): Let us confirm the seminar schedule and campus map details for next Thursday."
        }
        let listeningClips: [String] = (0..<148).map { "listening collocation \($0) quartz_field_\($0)" } + [
            "museum opening hours",
            "gallery admission policy",
        ]

        let clock = ContinuousClock()
        let milliseconds: (Duration) -> Double = {
            (Double($0.components.seconds) + Double($0.components.attoseconds) * 1e-18) * 1000.0
        }

        for (label, blocks, clips) in [
            ("reading_40x250", readingBlocks, readingClips),
            ("listening_80x150", listeningBlocks, listeningClips),
        ] {
            let expected = Self.referenceFlexibleMatches(clippedTexts: clips, in: blocks, maxMatchesPerNeedle: 3)
            let matcher = ClippedTextMatcher(clippedTexts: clips)

            let tRefStart = clock.now
            let refHits = Self.referenceFlexibleMatches(clippedTexts: clips, in: blocks, maxMatchesPerNeedle: 3)
            let refMs = milliseconds(tRefStart.duration(to: clock.now))

            let tFastStart = clock.now
            let fastHits = Self.matchAcrossBlocks(using: matcher, blocks: blocks, maxMatchesPerNeedle: 3)
            let fastMs = max(0.001, milliseconds(tFastStart.duration(to: clock.now)))

            XCTAssertEqual(fastHits, expected, "Result mismatch for \(label)")
            XCTAssertEqual(refHits, expected, "Reference mismatch for \(label)")
            XCTAssertEqual(fastHits.count, 2, "Expected 2 multi-word flexible matches for \(label)")
            XCTAssertLessThan(
                fastMs,
                refMs,
                "Expected prefiltered scanner (\(fastMs)ms) to beat regex fallback (\(refMs)ms) on \(label)"
            )
        }
    }
}
