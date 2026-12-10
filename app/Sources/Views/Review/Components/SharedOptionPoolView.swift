import IELTSData
import SwiftUI

/// Hanging typographic option list for Cambridge IELTS word banks, heading lists, and matching pools.
public struct SharedOptionPoolView: View, Equatable {
    public let group: QuestionGroup
    public var clipContext: ReviewQuestionClipContext? = nil
    public var topPadding: CGFloat = DS.Space.s6
    public var bottomPadding: CGFloat = DS.Space.s6

    @State private var isWideEnoughForTwoColumns = false

    public static func == (lhs: SharedOptionPoolView, rhs: SharedOptionPoolView) -> Bool {
        lhs.group == rhs.group && lhs.topPadding == rhs.topPadding
            && lhs.bottomPadding == rhs.bottomPadding && ReviewClipEquality.equal(lhs.clipContext, rhs.clipContext)
    }

    private var normalizedType: String { group.questionType.trimmedReviewText.lowercased() }
    private var canUseTwoColumnWordBank: Bool {
        (normalizedType == "summary_word_bank" || normalizedType == "word_bank") && group.options.count >= 4
    }

    private var poolTitle: String? {
        switch normalizedType {
        case "heading", "headings", "list_of_headings":
            "List of Headings"
        case "summary_word_bank", "word_bank":
            Self.extractListTitle(from: group.instruction)
                ?? (group.instruction.localizedCaseInsensitiveContains("list of words") ? "List of words" : nil)
        case "matching", "match", "feature_matching", "info_matching", "paragraph_matching":
            Self.extractListTitle(from: group.instruction)
                ?? (group.instruction.localizedCaseInsensitiveContains("personal meaning") ? "Personal meanings" : nil)
        default:
            Self.extractListTitle(from: group.instruction)
        }
    }

    public var body: some View {
        if !group.options.isEmpty {
            VStack(alignment: .leading, spacing: DS.Space.s3) {
                if let title = poolTitle { ClippableText(title, style: .bodyStrong, menuTitle: "标题", clip: clipContext) }
                if canUseTwoColumnWordBank && isWideEnoughForTwoColumns {
                    let col = GridItem(.flexible(minimum: 120), spacing: DS.Space.s9, alignment: .leading)
                    LazyVGrid(columns: [col, col], alignment: .leading, spacing: DS.Space.s2) {
                        ForEach(group.options, content: optionRow)
                    }
                    .reviewLeadingFill()
                } else {
                    VStack(alignment: .leading, spacing: DS.Space.s2) { ForEach(group.options, content: optionRow) }
                        .reviewLeadingFill()
                }
            }
            .reviewLeadingFill().padding(.top, topPadding).padding(.bottom, bottomPadding)
            .onGeometryChange(for: Bool.self) { $0.size.width.isFinite && $0.size.width >= 560 } action: { next in
                if canUseTwoColumnWordBank && isWideEnoughForTwoColumns != next { isWideEnoughForTwoColumns = next }
            }
        }
    }

    private func optionRow(_ option: QuestionOption) -> some View {
        HangingKeyRow(key: option.key, keyWidth: DS.Space.optionKeyColumn) {
            ClippableText(option.text, menuTitle: "选项", clip: clipContext)
        }
    }

    private static let listTitleRegex = try? NSRegularExpression(
        pattern: #"\blist\s+of\s+([A-Za-z][A-Za-z\s'\-]{0,28}?)"#
            + #"(?=\s+(?:below|above|given|in|from|on|to|next|with|who|which|that)\b|[,.;:()\n]|$)"#,
        options: [.caseInsensitive]
    )

    private static func extractListTitle(from instruction: String) -> String? {
        guard instruction.localizedCaseInsensitiveContains("list"),
              let match = listTitleRegex?.firstMatch(in: instruction, range: NSRange(instruction.startIndex..., in: instruction)),
              match.numberOfRanges >= 2, let range = Range(match.range(at: 1), in: instruction)
        else { return nil }
        let words = instruction[range].trimmingCharacters(in: .whitespacesAndNewlines)
            .trimmingCharacters(in: CharacterSet(charactersIn: ".:,-"))
            .split(whereSeparator: \.isWhitespace).map { $0.lowercased() }
        guard !words.isEmpty, words.count <= 4 else { return nil }
        let joined = words.joined(separator: " ")
        return joined == "headings" ? "List of Headings" : "List of \(joined)"
    }
}
