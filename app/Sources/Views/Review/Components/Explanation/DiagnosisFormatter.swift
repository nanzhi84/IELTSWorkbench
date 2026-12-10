import AppKit
import Foundation
import IELTSData

/// Display-only formatting helpers for `ExplanationProse` (raw DB answers/diagnoses are never mutated).
public enum DiagnosisFormatter {
    private static let maxHeadlineLength = 40
    private static let answerEchoRegex = try? NSRegularExpression(pattern: #"[ \t]*[（(]答案([^）)]*)[）)]"#)
    private static let leadingAnswerEchoRegex = try? NSRegularExpression(pattern: #"^答案[：: \t]*([^。]{1,40})。[ \t]*"#)

    public static func stripAnswerEcho(from diagnosis: String, correctAnswer: String) -> String {
        var result = diagnosis.trimmedReviewText
        let variants = normalizedAnswerVariants(from: correctAnswer)
        guard !result.isEmpty, !variants.isEmpty else { return result }
        if let m = leadingAnswerEchoRegex?.firstMatch(in: result, range: NSRange(result.startIndex..., in: result)),
           m.numberOfRanges >= 2, let full = Range(m.range, in: result), let inner = Range(m.range(at: 1), in: result) {
            let remainder = String(result[full.upperBound...]).trimmedReviewText
            if !remainder.isEmpty && isPureAnswerEcho(String(result[inner]), answerVariants: variants) { result = remainder }
        }
        for m in (answerEchoRegex?.matches(in: result, range: NSRange(result.startIndex..., in: result)) ?? []).reversed() {
            if m.numberOfRanges >= 2, let full = Range(m.range, in: result), let inner = Range(m.range(at: 1), in: result),
               parentheticalContainsAnswer(String(result[inner]), answerVariants: variants) { result.removeSubrange(full) }
        }
        return result.trimmedReviewText
    }

    public static func splitHeadline(_ text: String) -> (headline: String?, rest: String) {
        let trimmed = text.trimmedReviewText
        guard !trimmed.isEmpty else { return (nil, "") }
        let prefix = trimmed.prefix(maxHeadlineLength)
        guard let periodIdx = prefix.firstIndex(of: "。") else { return (nil, trimmed) }
        let rest = String(trimmed[trimmed.index(after: periodIdx)...])
        return rest.trimmedReviewText.isEmpty ? (nil, trimmed) : (String(trimmed[...periodIdx]), rest)
    }

    public static func attributedDiagnosis(
        diagnosis: String, correctAnswer: String
    ) -> (attributed: NSAttributedString, displayText: String, hasHeadline: Bool) {
        let cleaned = stripAnswerEcho(from: diagnosis, correctAnswer: correctAnswer)
        let paragraph = ReviewParagraphStyleCache.style(lineSpacing: DS.Font.lineSpacingBodyMultiline)
        let bodyAttrs: [NSAttributedString.Key: Any] = [
            .font: DS.Font.nsBody, .foregroundColor: DS.Color.nsInkSecondary, .paragraphStyle: paragraph,
        ]
        let (headline, rest) = splitHeadline(cleaned)
        guard let headline else { return (NSAttributedString(string: cleaned, attributes: bodyAttrs), cleaned, false) }
        let mutable = NSMutableAttributedString(
            string: headline,
            attributes: [.font: DS.Font.nsBodyStrong, .foregroundColor: DS.Color.nsInk, .paragraphStyle: paragraph]
        )
        mutable.append(NSAttributedString(string: rest, attributes: bodyAttrs))
        return (mutable, cleaned, true)
    }

    private static func normalizedAnswerVariants(from rawAnswer: String) -> [String] {
        let trimmed = rawAnswer.trimmedReviewText
        guard !trimmed.isEmpty else { return [] }
        let parts = trimmed.split(whereSeparator: { "/;；|".contains($0) }).map(String.init)
        var seen = Set<String>()
        return ([trimmed] + (parts.count > 1 ? parts : [])).compactMap { raw in
            let norm = normalizeForComparison(raw)
            return (!norm.isEmpty && seen.insert(norm).inserted) ? norm : nil
        }
    }

    private static func isPureAnswerEcho(_ inner: String, answerVariants: [String]) -> Bool {
        let trimmed = inner.trimmedReviewText
        guard !trimmed.isEmpty, !trimmed.contains(where: { "(（)）".contains($0) }) else { return false }
        let variantSet = Set(answerVariants)
        let norms = trimmed.split(whereSeparator: { "/／;；、|,".contains($0) })
            .map { normalizeForComparison(String($0)) }
            .filter { !$0.isEmpty }
        return !norms.isEmpty && norms.allSatisfy(variantSet.contains)
    }

    private static func parentheticalContainsAnswer(_ inner: String, answerVariants: [String]) -> Bool {
        let normInner = normalizeForComparison(inner)
        guard !normInner.isEmpty else { return false }
        let lowerInner = inner.lowercased()
        return answerVariants.contains { variant in
            (variant.count <= 2 && variant.allSatisfy { $0.isASCII && $0.isLetter })
                ? ReviewTextSpanSearch.findWordBoundedRange(of: variant, in: lowerInner, options: []) != nil
                : normInner.contains(variant)
        }
    }

    private static func normalizeForComparison(_ text: String) -> String { String(text.lowercased().filter { $0.isLetter || $0.isNumber }) }
}
