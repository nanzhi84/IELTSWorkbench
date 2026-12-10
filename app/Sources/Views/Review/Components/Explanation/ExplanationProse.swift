import AppKit
import SwiftUI

public struct ExplanationProse: View {
    public let diagnosis: String
    public let correctAnswer: String
    public var clip: ClippableTextContext? = nil
    public var onTap: (() -> Void)? = nil

    public var body: some View {
        let trimmed = diagnosis.trimmedReviewText
        if !trimmed.isEmpty {
            let formatted = DiagnosisFormatter.attributedDiagnosis(diagnosis: trimmed, correctAnswer: correctAnswer)
            Group {
                if formatted.hasHeadline {
                    ClippableText(
                        attributed: formatted.attributed, contentKey: AnyHashable("diag-h-\(formatted.displayText)"),
                        menuTitle: "解析", clip: clip, onTap: onTap
                    )
                } else {
                    ClippableText(formatted.displayText, tone: .secondary, menuTitle: "解析", clip: clip, onTap: onTap)
                }
            }
            .frame(maxWidth: DS.Layout.proseMaxWidth, alignment: .leading)
            .reviewLeadingFill()
        }
    }
}
