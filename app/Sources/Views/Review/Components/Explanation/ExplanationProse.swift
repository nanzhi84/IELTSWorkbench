import AppKit
import SwiftUI

struct ExplanationProse: View {
    let diagnosis: String
    let correctAnswer: String
    let clip: ClippableTextContext
    let onTap: () -> Void

    var body: some View {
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
