import SwiftUI

/// Shared trailing toolbar score strip for Writing (`TA/TR · CC · LR · GRA`) and Speaking (`FC · LR · GRA · P`).
public struct ReviewScoreStrip: View {
    let overall: Double?
    let criteria: [(label: String, score: Double?)]
    let ungradedTitle: String
    var isDiagnosisActive = false
    var onTap: (() -> Void)? = nil
    var tapTooltip: String? = nil

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var isHovered = false

    public var body: some View {
        if let overall, overall.isFinite {
            let content = HStack(alignment: .firstTextBaseline, spacing: DS.Space.s4) {
                Text(ReviewFormatting.band(overall)).font(DS.Font.focalTabular).foregroundStyle(DS.Color.accent).fixedSize()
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

            if let onTap {
                let tooltip = (tapTooltip?.isEmpty == false) ? (tapTooltip ?? "") : (isDiagnosisActive ? "返回示范作答" : "查看整场诊断")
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
                .help(tooltip).accessibilityLabel(tooltip)
            } else {
                content
            }
        } else {
            Text(ungradedTitle).font(DS.Font.body).foregroundStyle(DS.Color.inkSecondary).fixedSize()
        }
    }
}
