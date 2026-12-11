import SwiftUI

struct ReviewScoreStrip: View {
    let overall: Double?
    let criteria: [(label: String, score: Double?)]
    let ungradedTitle: String
    var isDiagnosisActive = false
    var onTap: (() -> Void)? = nil

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var isHovered = false

    var body: some View {
        if let overall, overall.isFinite {
            let overallText = ReviewFormatting.band(overall)
            let criteriaSummary = criteria.map { "\($0.label) \(ReviewFormatting.band($0.score))" }.joined(separator: " · ")
            let scoreDetail = criteriaSummary.isEmpty ? "总分 \(overallText)" : "总分 \(overallText) · \(criteriaSummary)"
            let content = ViewThatFits(in: .horizontal) {
                HStack(alignment: .firstTextBaseline, spacing: DS.Space.s4) {
                    Text(overallText).font(DS.Font.focalTabular).foregroundStyle(DS.Color.accent).fixedSize()
                    if !criteria.isEmpty {
                        HStack(alignment: .firstTextBaseline, spacing: DS.Space.s2) {
                            ForEach(Array(criteria.enumerated()), id: \.offset) { _, item in
                                Text("\(item.label) \(ReviewFormatting.band(item.score))")
                                    .font(DS.Font.bodyTabular).foregroundStyle(DS.Color.inkSecondary)
                            }
                        }
                        .fixedSize()
                    }
                }
                .fixedSize()
                Text(overallText).font(DS.Font.focalTabular).foregroundStyle(DS.Color.accent).fixedSize()
            }

            if let onTap {
                let actionLabel = isDiagnosisActive ? "返回示范作答" : "查看整场诊断"
                let tooltip = criteriaSummary.isEmpty ? actionLabel : "\(actionLabel)（\(scoreDetail)）"
                let hoverAnim = DS.Motion.hoverAnimation(reduceMotion: reduceMotion)
                DSPressableButton(action: onTap) { isPressed in
                    let fill = dsInteractiveFill(isDisabled: false, isPressed: isPressed, isActive: isDiagnosisActive, isHovered: isHovered)
                    content
                        .dsFlushRailPill(fill: fill, leadingOutset: DS.Space.s2, trailingOutset: DS.Space.s2, verticalOutset: DS.Space.s1)
                        .animation(hoverAnim, value: isHovered)
                        .animation(hoverAnim, value: isPressed)
                        .animation(hoverAnim, value: isDiagnosisActive)
                        .dsTrackHover($isHovered)
                }
                .help(tooltip)
                .accessibilityLabel(scoreDetail)
                .accessibilityHint(actionLabel)
                .accessibilityAddTraits(isDiagnosisActive ? .isSelected : [])
            } else {
                content
                    .help(scoreDetail)
                    .accessibilityElement(children: .combine)
                    .accessibilityLabel(scoreDetail)
            }
        } else {
            Text(ungradedTitle)
                .font(DS.Font.body)
                .foregroundStyle(DS.Color.inkSecondary)
                .fixedSize()
                .help("等待本地 AI 批改后显示评分与诊断")
        }
    }
}
