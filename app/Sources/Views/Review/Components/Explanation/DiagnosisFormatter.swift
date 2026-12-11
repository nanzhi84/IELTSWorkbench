import AppKit

enum DiagnosisFormatter {
    private static let maxHeadlineLength = 40
    private static let answerEchoRegex = try? NSRegularExpression(pattern: #"[ \t]*[（(]答案([^）)]*)[）)]"#)
    private static let leadingAnswerEchoRegex = try? NSRegularExpression(pattern: #"^答案[：: \t]*([^。]{1,40})。[ \t]*"#)

    private static func captureRanges(_ m: NSTextCheckingResult, in s: String) -> (Range<String.Index>, Range<String.Index>)? {
        guard m.numberOfRanges >= 2, let full = Range(m.range, in: s), let inner = Range(m.range(at: 1), in: s) else { return nil }
        return (full, inner)
    }

    private static func stripAnswerEcho(from diagnosis: String, correctAnswer: String) -> String {
        var result = diagnosis.dsTrimmed
        let variants = normalizedAnswerVariants(from: correctAnswer)
        guard !result.isEmpty, !variants.isEmpty else { return result }
        if let m = leadingAnswerEchoRegex?.firstMatch(in: result, range: NSRange(result.startIndex..., in: result)),
           let (full, inner) = captureRanges(m, in: result) {
            let remainder = String(result[full.upperBound...]).dsTrimmed
            if !remainder.isEmpty && isPureAnswerEcho(String(result[inner]), answerVariants: variants) { result = remainder }
        }
        for m in (answerEchoRegex?.matches(in: result, range: NSRange(result.startIndex..., in: result)) ?? []).reversed() {
            if let (full, inner) = captureRanges(m, in: result),
               parentheticalContainsAnswer(String(result[inner]), answerVariants: variants) { result.removeSubrange(full) }
        }
        return result.dsTrimmed
    }

    private static func splitHeadline(_ text: String) -> (headline: String?, rest: String) {
        let trimmed = text.dsTrimmed
        guard let periodIdx = trimmed.prefix(maxHeadlineLength).firstIndex(of: "。") else { return (nil, trimmed) }
        let rest = String(trimmed[trimmed.index(after: periodIdx)...])
        return rest.dsTrimmed.isEmpty ? (nil, trimmed) : (String(trimmed[...periodIdx]), rest)
    }

    private struct RunInCacheKey: Hashable {
        let lead: String?
        let rest: String
        let secondaryRest: Bool
        let appearance: String
    }

    private struct DiagnosisCacheKey: Hashable {
        let diagnosis: String
        let correctAnswer: String
        let appearance: String
    }

    private static let runInCache = BoundedValueCache<RunInCacheKey, NSAttributedString>(
        countLimit: 256, label: "DiagnosisFormatterRunIn"
    )
    private static let diagnosisCache = BoundedValueCache<
        DiagnosisCacheKey, (attributed: NSAttributedString, displayText: String, hasHeadline: Bool)
    >(countLimit: 256, label: "DiagnosisFormatterDiagnosis")

    @MainActor
    static func nsRunInAttributed(lead: String?, rest: String, secondaryRest: Bool = true) -> NSAttributedString {
        let appearance = NSApp?.effectiveAppearance.name.rawValue ?? ""
        let key = RunInCacheKey(lead: lead, rest: rest, secondaryRest: secondaryRest, appearance: appearance)
        return runInCache.getOrInsert(key) {
            let paragraph = ReviewParagraphStyleCache.style(lineSpacing: DS.Font.lineSpacingBodyMultiline)
            var bodyAttrs: [NSAttributedString.Key: Any] = [
                .font: DS.Font.nsBody, .foregroundColor: DS.Color.nsInkSecondary, .paragraphStyle: paragraph,
            ]
            if !secondaryRest { bodyAttrs[.foregroundColor] = DS.Color.nsInk }
            guard let lead, !lead.isEmpty else { return NSAttributedString(string: rest, attributes: bodyAttrs) }
            let mutable = NSMutableAttributedString(
                string: lead,
                attributes: [.font: DS.Font.nsBodyStrong, .foregroundColor: DS.Color.nsInk, .paragraphStyle: paragraph]
            )
            mutable.append(NSAttributedString(string: rest, attributes: bodyAttrs))
            return NSAttributedString(attributedString: mutable)
        }
    }

    @MainActor
    static func attributedDiagnosis(
        diagnosis: String, correctAnswer: String
    ) -> (attributed: NSAttributedString, displayText: String, hasHeadline: Bool) {
        let appearance = NSApp?.effectiveAppearance.name.rawValue ?? ""
        let key = DiagnosisCacheKey(diagnosis: diagnosis, correctAnswer: correctAnswer, appearance: appearance)
        return diagnosisCache.getOrInsert(key) {
            let cleaned = stripAnswerEcho(from: diagnosis, correctAnswer: correctAnswer)
            let (headline, rest) = splitHeadline(cleaned)
            return (nsRunInAttributed(lead: headline, rest: rest), cleaned, headline != nil)
        }
    }

    private static func normalizedAnswerVariants(from rawAnswer: String) -> [String] {
        let trimmed = rawAnswer.dsTrimmed
        guard !trimmed.isEmpty else { return [] }
        let parts = trimmed.split(whereSeparator: { "/;；|".contains($0) }).map(String.init)
        var seen = Set<String>()
        return ([trimmed] + (parts.count > 1 ? parts : [])).compactMap {
            let norm = normalizeForComparison($0)
            return (!norm.isEmpty && seen.insert(norm).inserted) ? norm : nil
        }
    }

    private static func isPureAnswerEcho(_ inner: String, answerVariants: [String]) -> Bool {
        let trimmed = inner.dsTrimmed
        guard !trimmed.isEmpty, !trimmed.contains(where: { "(（)）".contains($0) }) else { return false }
        let variantSet = Set(answerVariants)
        let norms = trimmed.split(whereSeparator: { "/／;；、|,".contains($0) })
            .map { normalizeForComparison(String($0)) }.filter { !$0.isEmpty }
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
