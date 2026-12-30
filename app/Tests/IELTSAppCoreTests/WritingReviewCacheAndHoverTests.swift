import Foundation
import IELTSData
import IELTSViews
import XCTest

final class WritingReviewCacheAndHoverTests: XCTestCase {
    private func makeReviewJSON(
        sentenceCount: Int,
        paragraphCount: Int,
        tag: String
    ) throws -> String {
        let sentences: [[String: Any]] = (1...sentenceCount).map { idx in
            let paragraphIndex = ((idx - 1) % max(1, paragraphCount)) + 1
            return [
                "index": idx,
                "paragraph_index": paragraphIndex,
                "original": "Sentence \(idx) \(tag) discusses urban transport efficiency in modern cities.",
                "inline_fixes": [
                    [
                        "original_slice": "urban transport",
                        "replacement": "metropolitan transit",
                        "category": "lexical",
                        "note": "Use a more precise academic collocation (\(tag)).",
                    ],
                ],
                "band7_rewrite": "Sentence \(idx) \(tag) evaluates metropolitan transit efficiency across contemporary cities.",
                "rationale": "Upgrades lexical precision for sentence \(idx) (\(tag)).",
                "clippable_phrases": [
                    [
                        "phrase": "metropolitan transit efficiency",
                        "context": "Sentence \(idx) \(tag) evaluates metropolitan transit efficiency across contemporary cities.",
                        "meaning_hint": "大都市交通效率",
                    ],
                ],
            ]
        }

        let paragraphs: [[String: Any]] = (1...paragraphCount).map { idx in
            let phraseA = "sustainable mobility \(tag) p\(idx)"
            let phraseB = "long-term civic investment \(tag) p\(idx)"
            return [
                "role_label": "Body \(idx)",
                "role_kind": "body\(idx)",
                "text": "Paragraph \(idx) highlights \(phraseA) alongside \(phraseB) as decisive policy levers for urban commuters.",
                "highlights": [
                    ["phrase": phraseA, "meaning_hint": "可持续出行"],
                    ["phrase": phraseB, "meaning_hint": "长期市政投资"],
                ],
            ]
        }

        let payload: [String: Any] = [
            "schema_version": 1,
            "executive_diagnosis": "Diagnosis summary for \(tag).",
            "sentences": sentences,
            "model_essay": [
                "title": "Model Essay \(tag)",
                "paragraphs": paragraphs,
            ],
        ]
        let data = try JSONSerialization.data(withJSONObject: payload, options: [])
        return String(decoding: data, as: UTF8.self)
    }

    private func makeSubmission(id: Int64, reviewJSON: String, essayText: String = "Paragraph one.\nParagraph two.") -> WritingSubmission {
        WritingSubmission(
            id: id,
            practicedDate: "2026-12-30",
            taskType: .task2,
            testName: "Writing Cache Test",
            promptText: "Discuss both views and give your own opinion.",
            essayText: essayText,
            wordCount: 280,
            durationSec: 1800,
            status: .graded,
            bandOverall: 7.0,
            trScore: 7.0,
            ccScore: 7.0,
            lrScore: 7.0,
            graScore: 7.0,
            reviewJSON: reviewJSON
        )
    }

    @MainActor
    func testUpdatingReviewJSONProducesDistinctRevisionAndFreshCacheResults() throws {
        WritingReviewPayloadCache.clearPayloadCache()

        let jsonV1 = try makeReviewJSON(sentenceCount: 4, paragraphCount: 2, tag: "v1")
        let jsonV2 = try makeReviewJSON(sentenceCount: 4, paragraphCount: 2, tag: "v2")
        let subV1 = makeSubmission(id: 9001, reviewJSON: jsonV1)
        let subV2 = makeSubmission(id: 9001, reviewJSON: jsonV2)

        let snapV1First = WritingReviewPayloadCache.resolveSnapshot(for: subV1)
        let snapV1Second = WritingReviewPayloadCache.resolveSnapshot(for: subV1)
        XCTAssertEqual(snapV1First.contentRevision, snapV1Second.contentRevision)
        let reviewV1 = try XCTUnwrap(snapV1First.review)

        let sentencesV1 = WritingReviewPayloadCache.preparedDraftSentenceOriginals(
            for: subV1.id, contentRevision: snapV1First.contentRevision, review: reviewV1
        )
        let highlightsV1 = WritingReviewPayloadCache.preparedBenchmarkHighlightPhrases(
            for: subV1.id, contentRevision: snapV1First.contentRevision, review: reviewV1
        )
        XCTAssertTrue(sentencesV1.allSatisfy { $0.contains("v1") })
        XCTAssertTrue(highlightsV1.flatMap { $0 }.allSatisfy { $0.contains("v1") })

        // Updating reviewJSON for the same submission.id yields a strictly greater revision and fresh rows/highlights.
        let snapV2 = WritingReviewPayloadCache.resolveSnapshot(for: subV2)
        XCTAssertGreaterThan(snapV2.contentRevision, snapV1First.contentRevision)
        let reviewV2 = try XCTUnwrap(snapV2.review)

        let sentencesV2 = WritingReviewPayloadCache.preparedDraftSentenceOriginals(
            for: subV2.id, contentRevision: snapV2.contentRevision, review: reviewV2
        )
        let highlightsV2 = WritingReviewPayloadCache.preparedBenchmarkHighlightPhrases(
            for: subV2.id, contentRevision: snapV2.contentRevision, review: reviewV2
        )
        XCTAssertTrue(sentencesV2.allSatisfy { $0.contains("v2") })
        XCTAssertTrue(highlightsV2.flatMap { $0 }.allSatisfy { $0.contains("v2") })
        XCTAssertNotEqual(sentencesV1, sentencesV2)
        XCTAssertNotEqual(highlightsV1, highlightsV2)
    }

    @MainActor
    func testCacheEvictionOrRemountProducesDistinctRevisionAndNeverReturnsStaleData() throws {
        WritingReviewPayloadCache.clearPayloadCache()

        let jsonInitial = try makeReviewJSON(sentenceCount: 3, paragraphCount: 1, tag: "mount1")
        let subInitial = makeSubmission(id: 9002, reviewJSON: jsonInitial)
        let snap1 = WritingReviewPayloadCache.resolveSnapshot(for: subInitial)
        let review1 = try XCTUnwrap(snap1.review)
        let sentences1 = WritingReviewPayloadCache.preparedDraftSentenceOriginals(
            for: subInitial.id, contentRevision: snap1.contentRevision, review: review1
        )
        XCTAssertTrue(sentences1.allSatisfy { $0.contains("mount1") })

        // Simulate cache purge / view remount with updated payload for the same submission.id.
        WritingReviewPayloadCache.clearPayloadCache()
        let jsonRemount = try makeReviewJSON(sentenceCount: 3, paragraphCount: 1, tag: "mount2")
        let subRemount = makeSubmission(id: 9002, reviewJSON: jsonRemount)
        let snap2 = WritingReviewPayloadCache.resolveSnapshot(for: subRemount)
        XCTAssertGreaterThan(snap2.contentRevision, snap1.contentRevision)
        let review2 = try XCTUnwrap(snap2.review)

        let sentences2 = WritingReviewPayloadCache.preparedDraftSentenceOriginals(
            for: subRemount.id, contentRevision: snap2.contentRevision, review: review2
        )
        let highlights2 = WritingReviewPayloadCache.preparedBenchmarkHighlightPhrases(
            for: subRemount.id, contentRevision: snap2.contentRevision, review: review2
        )
        XCTAssertTrue(sentences2.allSatisfy { $0.contains("mount2") })
        XCTAssertTrue(highlights2.flatMap { $0 }.allSatisfy { $0.contains("mount2") })
    }

    @MainActor
    func testScalarCacheKeyLookupsAreO1AndFasterThanFullPayloadHashing() throws {
        WritingReviewPayloadCache.clearPayloadCache()

        let largeJSON = try makeReviewJSON(sentenceCount: 120, paragraphCount: 20, tag: "bench")
        let largeSub = makeSubmission(id: 9003, reviewJSON: largeJSON)
        let largeSnap = WritingReviewPayloadCache.resolveSnapshot(for: largeSub)
        let largeReview = try XCTUnwrap(largeSnap.review)
        let largeReviewCopy = try XCTUnwrap(WritingReviewPayload.decode(from: largeJSON))

        // Warm both caches once before timing cache hits.
        let warmSentences = WritingReviewPayloadCache.preparedDraftSentenceOriginals(
            for: largeSub.id, contentRevision: largeSnap.contentRevision, review: largeReview
        )
        let warmHighlights = WritingReviewPayloadCache.preparedBenchmarkHighlightPhrases(
            for: largeSub.id, contentRevision: largeSnap.contentRevision, review: largeReview
        )
        XCTAssertEqual(warmSentences.count, 120)
        XCTAssertEqual(warmHighlights.count, 20)

        let iterations = 500
        let baselineStart = CFAbsoluteTimeGetCurrent()
        var baselineChecksum = 0
        for _ in 0..<iterations {
            var sentencesHasher = Hasher()
            sentencesHasher.combine(largeSub.id)
            sentencesHasher.combine(largeReview.sentences)
            var reviewHasher = Hasher()
            reviewHasher.combine(largeSub.id)
            reviewHasher.combine(largeReview)
            if largeReview.sentences == largeReviewCopy.sentences && largeReview == largeReviewCopy {
                baselineChecksum &+= sentencesHasher.finalize() ^ reviewHasher.finalize()
            }
        }
        let baselineElapsed = CFAbsoluteTimeGetCurrent() - baselineStart

        let o1Start = CFAbsoluteTimeGetCurrent()
        var o1Count = 0
        for _ in 0..<iterations {
            o1Count &+= WritingReviewPayloadCache.preparedDraftSentenceCount(
                for: largeSub.id, contentRevision: largeSnap.contentRevision, review: largeReview
            )
            o1Count &+= WritingReviewPayloadCache.preparedBenchmarkParagraphCount(
                for: largeSub.id, contentRevision: largeSnap.contentRevision, review: largeReview
            )
        }
        let o1Elapsed = CFAbsoluteTimeGetCurrent() - o1Start

        XCTAssertNotEqual(baselineChecksum, 0)
        XCTAssertEqual(o1Count, iterations * (120 + 20))
        XCTAssertLessThan(
            o1Elapsed,
            baselineElapsed,
            "Expected O(1) scalar cache lookups (\(o1Elapsed)s) to be faster than full-payload hashing/equality (\(baselineElapsed)s)"
        )
    }
}
