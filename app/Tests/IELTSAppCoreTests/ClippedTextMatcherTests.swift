import Foundation
import XCTest
import IELTSViews

final class ClippedTextMatcherTests: XCTestCase {
    // MARK: - Reference ICU Matcher

    private func normalizeForMatching(_ raw: String) -> String {
        raw.replacingOccurrences(of: "\u{00A0}", with: " ")
            .replacingOccurrences(of: "\u{2018}", with: "'")
            .replacingOccurrences(of: "\u{2019}", with: "'")
            .replacingOccurrences(of: "\u{201C}", with: "\"")
            .replacingOccurrences(of: "\u{201D}", with: "\"")
    }

    private func icuReferenceRanges(
        for matcher: ClippedTextMatcher,
        in rawText: String,
        maxMatchesPerNeedle: Int = 3
    ) -> [NSRange] {
        guard !matcher.entries.isEmpty, !rawText.isEmpty, maxMatchesPerNeedle > 0 else { return [] }
        let normalized = normalizeForMatching(rawText)
        let utf16Length = normalized.utf16.count
        var ranges: [NSRange] = []
        for entry in matcher.entries {
            let matches = ReviewSelectableTextView.findWordBoundedRanges(
                of: entry.normalized,
                in: normalized,
                maxMatches: maxMatchesPerNeedle
            )
            for sr in matches {
                let r = NSRange(sr, in: normalized)
                if r.location != NSNotFound, r.length > 0, r.location >= 0, r.location + r.length <= utf16Length {
                    ranges.append(r)
                }
            }
        }
        return ranges
    }

    // MARK: - Allowlist Regression Tests

    func testPreparedHaystackRetainsFastLowerAndASCIIMaskForAll12NonFoldingIELTSAndUICharacters() {
        let requiredCharacters: [(label: String, scalar: UnicodeScalar)] = [
            ("U+2014 em dash", "\u{2014}"),
            ("U+2013 en dash", "\u{2013}"),
            ("U+2026 horizontal ellipsis", "\u{2026}"),
            ("U+00A3 pound sign", "\u{00A3}"),
            ("U+20AC euro sign", "\u{20AC}"),
            ("U+00B0 degree sign", "\u{00B0}"),
            ("U+00B7 middle dot", "\u{00B7}"),
            ("U+2192 right arrow", "\u{2192}"),
            ("U+2022 bullet", "\u{2022}"),
            ("U+FF5E fullwidth tilde", "\u{FF5E}"),
            ("U+FF05 fullwidth percent", "\u{FF05}"),
            ("U+000D carriage return", "\u{000D}"),
        ]

        let matcher = ClippedTextMatcher(clippedTexts: ["sustainable", "urban policy", "cost effective"])

        for (label, scalar) in requiredCharacters {
            let block = "Prefix \(Character(scalar)) sustainable urban policy suffix"
            let haystack = ClippedTextMatcher.PreparedHaystack(block)
            XCTAssertNotNil(haystack.fastLower, "Expected non-nil fastLower for \(label)")
            XCTAssertEqual(haystack.fastLower?.count, haystack.utf16Length, "UTF-16 offset alignment drifted for \(label)")
            XCTAssertNotEqual(haystack.asciiMask, 0, "Expected non-zero asciiMask for \(label)")

            let actual = matcher.matchedRanges(in: block, maxMatchesPerNeedle: 3)
            let expected = icuReferenceRanges(for: matcher, in: block, maxMatchesPerNeedle: 3)
            XCTAssertEqual(actual, expected, "Range mismatch for \(label)")
            XCTAssertEqual(actual.count, 2, "Expected both matching needles to hit for \(label)")
        }

        // Additional required non-folding symbols: yen, basic math signs, CJK symbols, fullwidth punctuation.
        let extraBlock = "¥500 ± 10 × 2 ÷ 4 ≈ 250 ≤ 300 ≥ 200 − 10，注意（sustainable）！"
        let extraHaystack = ClippedTextMatcher.PreparedHaystack(extraBlock)
        XCTAssertNotNil(extraHaystack.fastLower)
        XCTAssertNotEqual(extraHaystack.asciiMask, 0)
        XCTAssertEqual(extraHaystack.fastLower?.count, extraHaystack.utf16Length)
    }

    func testPreparedHaystackRetainsFastPathOnFormattedReviewAndFixtureStrings() {
        let formattedSamples = [
            "Part 2 · Cue Card → sustainable urban transit…",
            "Band 6.5 – 7.5 — coherence and cohesion…",
            "The museum charges £12.50 per adult and £6.00 for students.",
            "Government subsidies can mitigate urban heat island effects…",
        ]
        for sample in formattedSamples {
            let haystack = ClippedTextMatcher.PreparedHaystack(sample)
            XCTAssertNotNil(haystack.fastLower, "Unexpected fastLower bailout on: \(sample)")
            XCTAssertNotEqual(haystack.asciiMask, 0, "Unexpected zero asciiMask on: \(sample)")
        }
    }

    // MARK: - Fallback Guard Tests

    func testPreparedHaystackFallsBackToICUForFoldableCombiningSuperscriptAndSurrogateInputs() {
        let bailoutSamples: [(label: String, text: String)] = [
            ("U+00E9 latin e-acute", "The local caf\u{00E9} serves sustainable coffee."),
            ("U+00EF latin i-diaeresis", "A na\u{00EF}ve assumption about urban policy."),
            ("U+0301 combining acute", "The local cafe\u{0301} serves sustainable coffee."),
            ("U+00B2 compatibility superscript", "Area is 25 m\u{00B2} in downtown."),
            ("Non-BMP surrogate pair", "Great progress 😀 on sustainable transit."),
            ("U+2260 canonical decomposition to =", "Value a \u{2260} b in the table."),
            ("Fullwidth ASCII letter", "Section \u{FF21} discusses policy."),
        ]

        for (label, text) in bailoutSamples {
            let haystack = ClippedTextMatcher.PreparedHaystack(text)
            XCTAssertNil(haystack.fastLower, "Expected ICU fallback (fastLower == nil) for \(label)")
            XCTAssertEqual(haystack.asciiMask, 0, "Expected zero asciiMask on ICU fallback for \(label)")
        }

        // Verify diacritic-insensitive matching remains exact: ASCII needles still match accented Latin words.
        let matcher = ClippedTextMatcher(clippedTexts: ["cafe", "naive", "sustainable"])
        let accentedBlock = "The local caf\u{00E9} and cafe\u{0301} welcomed a na\u{00EF}ve guest for sustainable tea."
        let actual = matcher.matchedRanges(in: accentedBlock, maxMatchesPerNeedle: 3)
        let expected = icuReferenceRanges(for: matcher, in: accentedBlock, maxMatchesPerNeedle: 3)
        XCTAssertEqual(actual, expected)
        XCTAssertEqual(actual.count, 4)
    }

    // MARK: - Exact NSRange Parity Tests

    func testMatchedRangesExactParityWithICUAcrossASCIIPunctuationCJKCRLFAndAccentedInputs() {
        let needles = [
            "in", "to", "a", "art", "sustainable", "eco-friendly", "don't",
            "urban\u{00A0}transit", "cafe", "naïve", "同义替换", "aba", "\"quoted\"", "rely on",
            "Line one", "Line two", "Line one\r\nLine two", "Line one\nLine two", "Line one\rLine two",
            "£12", "→",
        ]
        let haystacks = [
            "Starting part 1 with sustainable art, Art, ART, and art again (cap at 3).",
            "Commuters don\u{2019}t always choose eco-friendly urban transit networks.",
            "Cost: £12 — €15 – ¥2000 · 25°C → bullet • 50％～80％… sustainable policy.",
            "注意：这里 sustainable 对应原文 eco-friendly，体现同义替换，而非 sustain。",
            "The local café and cafe\u{0301} serve a naive or naïve visitor.",
            "She said \u{201C}quoted\u{201D} words rely\u{00A0}on context.",
            "cababa aba ababa aba",
            "Line one\r\nLine two rely on sustainable policy.\r\nLine one again.",
            "Completely unrelated plain text — with £50 and → arrows…",
            "😀 Emoji surrogate pair with sustainable art and eco-friendly transit.",
            "",
        ]

        let matcher = ClippedTextMatcher(clippedTexts: needles)
        for (idx, text) in haystacks.enumerated() {
            let actual = matcher.matchedRanges(in: text, maxMatchesPerNeedle: 3)
            let expected = icuReferenceRanges(for: matcher, in: text, maxMatchesPerNeedle: 3)
            XCTAssertEqual(actual, expected, "NSRange parity mismatch at haystack index \(idx): \(text)")
        }
    }

    func testMultilineNeedlesRouteToICUWhileSingleLineNeedlesStayFastOnCRLFHaystack() {
        let crlfBlock = "Line one\r\nLine two with sustainable policy\r\nLine three"
        let haystack = ClippedTextMatcher.PreparedHaystack(crlfBlock)
        XCTAssertNotNil(haystack.fastLower)
        XCTAssertNotEqual(haystack.asciiMask, 0)

        let matcher = ClippedTextMatcher(clippedTexts: [
            "Line one",
            "Line two",
            "Line one\r\nLine two",
            "Line one\nLine two",
            "Line one\rLine two",
        ])

        // Single-line ASCII needles compile to asciiLower; multiline needles defer to ICU.
        let byNormalized = Dictionary(uniqueKeysWithValues: matcher.entries.map { ($0.normalized, $0) })
        XCTAssertNotNil(byNormalized["Line one"]?.asciiLower)
        XCTAssertNotNil(byNormalized["Line two"]?.asciiLower)
        XCTAssertNotNil(byNormalized["Line one\r\nLine two"])
        XCTAssertNil(byNormalized["Line one\r\nLine two"]?.asciiLower)
        XCTAssertNotNil(byNormalized["Line one\nLine two"])
        XCTAssertNil(byNormalized["Line one\nLine two"]?.asciiLower)
        XCTAssertNotNil(byNormalized["Line one\rLine two"])
        XCTAssertNil(byNormalized["Line one\rLine two"]?.asciiLower)

        let actual = matcher.matchedRanges(in: crlfBlock, maxMatchesPerNeedle: 3)
        let expected = icuReferenceRanges(for: matcher, in: crlfBlock, maxMatchesPerNeedle: 3)
        XCTAssertEqual(actual, expected)
        XCTAssertEqual(actual.count, 3)
    }

    // MARK: - Before-and-After Microbenchmark

    func testPunctuationHeavyBenchmarkIsFasterThanICUFallback() {
        let clips = (1...100).map { "academic_collocation_\($0)" }
        let matcher = ClippedTextMatcher(clippedTexts: clips)

        let blocks: [String] = (1...60).map { i in
            if i % 15 == 0 {
                return "Section \(i) · Cost £\(i * 5) — target academic_collocation_\(i) → outcome 95％… (20°C)"
            }
            return "Section \(i) · Cost £\(i * 5) – summarize coastal demographic shifts → 50％～80％… (20°C)"
        }

        // Verify every benchmark block stays on the fast path.
        for block in blocks {
            let h = ClippedTextMatcher.PreparedHaystack(block)
            XCTAssertNotNil(h.fastLower)
            XCTAssertNotEqual(h.asciiMask, 0)
        }

        // Warm up.
        let warmupFast = blocks.reduce(0) { $0 + matcher.matchedRanges(in: $1, maxMatchesPerNeedle: 3).count }
        let warmupICU = blocks.reduce(0) { $0 + icuReferenceRanges(for: matcher, in: $1, maxMatchesPerNeedle: 3).count }
        XCTAssertEqual(warmupFast, warmupICU)
        XCTAssertEqual(warmupFast, 4)

        let iterations = 5

        let clock = ContinuousClock()
        let seconds: (Duration) -> Double = {
            Double($0.components.seconds) + Double($0.components.attoseconds) * 1e-18
        }

        // "Before" baseline: ICU findWordBoundedRanges fallback for every clip on every block.
        let icuStart = clock.now
        var icuHits = 0
        for _ in 0..<iterations {
            for block in blocks {
                icuHits += icuReferenceRanges(for: matcher, in: block, maxMatchesPerNeedle: 3).count
            }
        }
        let icuElapsed = seconds(icuStart.duration(to: clock.now))

        // "After" fast path: PreparedHaystack with expanded BMP allowlist + asciiMask prefilter.
        let fastStart = clock.now
        var fastHits = 0
        for _ in 0..<iterations {
            for block in blocks {
                fastHits += matcher.matchedRanges(in: block, maxMatchesPerNeedle: 3).count
            }
        }
        let fastElapsed = max(1e-6, seconds(fastStart.duration(to: clock.now)))

        XCTAssertEqual(fastHits, icuHits)
        XCTAssertLessThan(
            fastElapsed,
            icuElapsed,
            String(
                format: "Expected fast path (%.3f ms) to beat ICU fallback (%.3f ms), speedup=%.2fx",
                fastElapsed * 1000.0,
                icuElapsed * 1000.0,
                icuElapsed / fastElapsed
            )
        )
    }

    // MARK: - Exact-Phrase Index Parity Tests

    private func referenceContainsExactPhrase(_ phrase: String, in clippedTexts: [String]) -> Bool {
        let needle = phrase.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !needle.isEmpty else { return false }
        return clippedTexts.contains { $0.caseInsensitiveCompare(needle) == .orderedSame }
    }

    func testExactPhraseLookupHandlesShortClipsUntrimmedEntriesAndPunctuation() {
        let clips = [
            "a",
            "to",
            "in",
            "→",
            "£1",
            "  untrimmed  ",
            "trimmed",
            "don\u{2019}t",
            "同义替换",
            "",
        ]
        let matcher = ClippedTextMatcher(clippedTexts: clips)
        let clipState = ReviewClipState(texts: clips)

        // 1-character and 2-character ASCII clips are filtered out of highlight entries,
        // but must remain present in the exact-phrase index.
        XCTAssertTrue(matcher.containsExactPhrase("A"))
        XCTAssertTrue(matcher.containsExactPhrase("TO"))
        XCTAssertTrue(matcher.containsExactPhrase("  in  "))
        XCTAssertTrue(matcher.containsExactPhrase("→"))
        XCTAssertTrue(matcher.containsExactPhrase("£1"))

        // Untrimmed stored clips must NOT match trimmed queries (exact caseInsensitiveCompare parity).
        XCTAssertFalse(matcher.containsExactPhrase("untrimmed"))
        XCTAssertFalse(matcher.containsExactPhrase("  untrimmed  "))
        // Trimmed stored clips DO match queries with surrounding whitespace because queries are trimmed.
        XCTAssertTrue(matcher.containsExactPhrase("  TRIMMED\n"))

        // Punctuation must not be normalized for exact-phrase matching.
        XCTAssertTrue(matcher.containsExactPhrase("DON\u{2019}T"))
        XCTAssertFalse(matcher.containsExactPhrase("don't"))

        // Empty / whitespace queries always return false.
        XCTAssertFalse(matcher.containsExactPhrase(""))
        XCTAssertFalse(matcher.containsExactPhrase("   \n\t "))

        let queries = [
            "a", "A", "to", "TO", "in", "IN", "b", "of",
            "→", "£1", "untrimmed", "  untrimmed  ", "trimmed", "  TRIMMED  ",
            "don\u{2019}t", "DON\u{2019}T", "don't", "同义替换", "", "   ",
        ]
        for query in queries {
            let expected = referenceContainsExactPhrase(query, in: clips)
            XCTAssertEqual(matcher.containsExactPhrase(query), expected, "ClippedTextMatcher parity mismatch for query: \(query)")
            XCTAssertEqual(clipState.contains(query), expected, "ReviewClipState parity mismatch for query: \(query)")
        }
    }

    func testExactPhraseLookupUnicodeFoldingParity() {
        let clipSets: [(label: String, clips: [String], queries: [String])] = [
            (
                label: "foldable clips with ASCII and Unicode queries",
                clips: ["ß", "caf\u{00E9}", "Σ", "na\u{00EF}ve", "sustainable"],
                queries: [
                    "ß", "SS", "ss", "Ss",
                    "caf\u{00E9}", "CAF\u{00C9}", "cafe\u{0301}", "CAFE\u{0301}", "cafe",
                    "Σ", "σ", "ς",
                    "na\u{00EF}ve", "NA\u{00CF}VE", "naive",
                    "SUSTAINABLE", "  caf\u{00E9}  ",
                ]
            ),
            (
                label: "ASCII clips with foldable Unicode queries",
                clips: ["SS", "cafe", "k"],
                queries: ["ß", "ss", "SS", "caf\u{00E9}", "cafe\u{0301}", "CAFE", "\u{212A}", "K"]
            ),
            (
                label: "decomposed and final sigma clips",
                clips: ["cafe\u{0301}", "ς"],
                queries: ["caf\u{00E9}", "CAF\u{00C9}", "cafe\u{0301}", "Σ", "σ", "ς"]
            ),
        ]

        for (label, clips, queries) in clipSets {
            let matcher = ClippedTextMatcher(clippedTexts: clips)
            let clipState = ReviewClipState(texts: clips)
            for query in queries {
                let expected = referenceContainsExactPhrase(query, in: clips)
                XCTAssertEqual(
                    matcher.containsExactPhrase(query),
                    expected,
                    "ClippedTextMatcher Unicode parity mismatch (\(label)) for query: \(query)"
                )
                XCTAssertEqual(
                    clipState.contains(query),
                    expected,
                    "ReviewClipState Unicode parity mismatch (\(label)) for query: \(query)"
                )
            }
        }

        // Canonical equivalence between precomposed and decomposed accented Latin must match.
        let precomposedMatcher = ClippedTextMatcher(clippedTexts: ["caf\u{00E9}"])
        XCTAssertTrue(precomposedMatcher.containsExactPhrase("cafe\u{0301}"))
        XCTAssertTrue(precomposedMatcher.containsExactPhrase("CAFE\u{0301}"))

        let decomposedMatcher = ClippedTextMatcher(clippedTexts: ["cafe\u{0301}"])
        XCTAssertTrue(decomposedMatcher.containsExactPhrase("caf\u{00E9}"))
        XCTAssertTrue(decomposedMatcher.containsExactPhrase("CAF\u{00C9}"))
    }

    func testReviewClipStateIndexStaysSynchronizedAcrossAllMutations() {
        var state = ReviewClipState(texts: ["initial phrase", "a", "caf\u{00E9}"])
        XCTAssertTrue(state.contains("INITIAL PHRASE"))
        XCTAssertTrue(state.contains("A"))
        XCTAssertTrue(state.contains("cafe\u{0301}"))
        XCTAssertFalse(state.contains("missing"))

        // Direct texts assignment and mutation must keep the index in sync.
        state.texts = ["direct assign", "to"]
        XCTAssertTrue(state.contains("DIRECT ASSIGN"))
        XCTAssertTrue(state.contains("TO"))
        XCTAssertFalse(state.contains("initial phrase"))

        state.texts.append("appended item")
        XCTAssertTrue(state.contains("APPENDED ITEM"))

        // Optimistic add + rollback.
        let addToken = state.applyOptimistic("  optimistic add  ")
        XCTAssertTrue(state.contains("OPTIMISTIC ADD"))
        state.rollback("optimistic add", token: addToken)
        XCTAssertFalse(state.contains("optimistic add"))

        // Optimistic add + confirm + replace preserving optimistic entries.
        let t1 = state.applyOptimistic("pending clip")
        XCTAssertTrue(state.contains("PENDING CLIP"))
        state.replace(with: ["loaded clip"])
        XCTAssertTrue(state.contains("LOADED CLIP"))
        XCTAssertTrue(state.contains("PENDING CLIP"))
        XCTAssertFalse(state.contains("direct assign"))
        state.confirm("pending clip", token: t1)
        XCTAssertTrue(state.contains("pending clip"))

        // Optimistic removal + rollbackRemoval + confirmRemoval.
        let remToken1 = state.applyOptimisticRemoval("loaded clip")
        XCTAssertFalse(state.contains("loaded clip"))
        state.replace(with: ["loaded clip", "second clip"])
        XCTAssertFalse(state.contains("loaded clip"))
        XCTAssertTrue(state.contains("SECOND CLIP"))
        state.rollbackRemoval("loaded clip", token: remToken1)
        XCTAssertTrue(state.contains("LOADED CLIP"))

        let remToken2 = state.applyOptimisticRemoval("second clip")
        XCTAssertFalse(state.contains("second clip"))
        state.confirmRemoval("second clip", token: remToken2)
        XCTAssertFalse(state.contains("second clip"))

        // Confirm adding a phrase that was not optimistically staged.
        state.confirm("confirmed directly")
        XCTAssertTrue(state.contains("CONFIRMED DIRECTLY"))

        // Reset with clearTexts: false keeps texts; clearTexts: true clears texts and index.
        state.reset(clearTexts: false)
        XCTAssertTrue(state.contains("CONFIRMED DIRECTLY"))
        state.reset(clearTexts: true)
        XCTAssertFalse(state.contains("CONFIRMED DIRECTLY"))
        XCTAssertFalse(state.contains("loaded clip"))
        XCTAssertTrue(state.texts.isEmpty)
    }

    func testExactPhraseLookupBenchmarkScalesConstantlyAcross50To2000Clips() {
        let clipCounts = [50, 500, 2_000]
        let queryCount = 100
        let iterations = 4
        let clock = ContinuousClock()
        let seconds: (Duration) -> Double = {
            Double($0.components.seconds) + Double($0.components.attoseconds) * 1e-18
        }

        var linearTimings: [Int: Double] = [:]
        var matcherTimings: [Int: Double] = [:]
        var stateTimings: [Int: Double] = [:]

        for count in clipCounts {
            let clips = (0..<count).map { "academic_collocation_phrase_\($0)" }
            let matcher = ClippedTextMatcher(clippedTexts: clips)
            let clipState = ReviewClipState(texts: clips)

            let queries: [String] = (0..<queryCount).map { i in
                if i % 2 == 0 {
                    let target = (i * (count / max(1, queryCount / 2))) % count
                    return "  ACADEMIC_COLLOCATION_PHRASE_\(target)  "
                }
                return "unmatched_candidate_phrase_\(i)"
            }

            // Warm up and verify exact hit count parity.
            let warmupLinear = queries.reduce(0) { $0 + (referenceContainsExactPhrase($1, in: clips) ? 1 : 0) }
            let warmupMatcher = queries.reduce(0) { $0 + (matcher.containsExactPhrase($1) ? 1 : 0) }
            let warmupState = queries.reduce(0) { $0 + (clipState.contains($1) ? 1 : 0) }
            XCTAssertEqual(warmupMatcher, warmupLinear, "Warmup matcher hit mismatch at \(count) clips")
            XCTAssertEqual(warmupState, warmupLinear, "Warmup ReviewClipState hit mismatch at \(count) clips")
            XCTAssertEqual(warmupLinear, queryCount / 2)

            let linearStart = clock.now
            var linearHits = 0
            for _ in 0..<iterations {
                for query in queries {
                    if referenceContainsExactPhrase(query, in: clips) { linearHits += 1 }
                }
            }
            let linearElapsed = max(1e-6, seconds(linearStart.duration(to: clock.now)))

            let matcherStart = clock.now
            var matcherHits = 0
            for _ in 0..<iterations {
                for query in queries {
                    if matcher.containsExactPhrase(query) { matcherHits += 1 }
                }
            }
            let matcherElapsed = max(1e-6, seconds(matcherStart.duration(to: clock.now)))

            let stateStart = clock.now
            var stateHits = 0
            for _ in 0..<iterations {
                for query in queries {
                    if clipState.contains(query) { stateHits += 1 }
                }
            }
            let stateElapsed = max(1e-6, seconds(stateStart.duration(to: clock.now)))

            XCTAssertEqual(matcherHits, linearHits)
            XCTAssertEqual(stateHits, linearHits)

            linearTimings[count] = linearElapsed
            matcherTimings[count] = matcherElapsed
            stateTimings[count] = stateElapsed
        }

        let linear2000 = linearTimings[2_000]!
        let matcher2000 = matcherTimings[2_000]!
        let state2000 = stateTimings[2_000]!

        XCTAssertLessThan(
            matcher2000,
            linear2000 * 0.25,
            String(
                format: "Expected ClippedTextMatcher.containsExactPhrase (%.3f ms) to beat linear scan (%.3f ms) at 2,000 clips (speedup=%.2fx)",
                matcher2000 * 1000.0,
                linear2000 * 1000.0,
                linear2000 / matcher2000
            )
        )
        XCTAssertLessThan(
            state2000,
            linear2000 * 0.25,
            String(
                format: "Expected ReviewClipState.contains (%.3f ms) to beat linear scan (%.3f ms) at 2,000 clips (speedup=%.2fx)",
                state2000 * 1000.0,
                linear2000 * 1000.0,
                linear2000 / state2000
            )
        )
    }
}
