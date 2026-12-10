import IELTSData
import SwiftUI

struct ErrorTypeTag: View {
    let skill: Skill
    let errorCode: String
    var alignment: DesktopMenuAlignment = .trailing
    var flushRail: DSFlushRail = .horizontal
    let onUpdateErrorType: (String?) -> Void
    var onOpenChanged: ((Bool) -> Void)? = nil

    var body: some View {
        DesktopMenuButton(
            title: ErrorTypeMenuBuilder.shortLabel(skill: skill, code: errorCode),
            chevron: .none, style: .muted, flushRail: flushRail, compactSlot: true,
            alignment: alignment, tooltip: "修改错因", onOpenChanged: onOpenChanged,
            nodes: { ErrorTypeMenuBuilder.pickerNodes(skill: skill, current: errorCode, onSelect: onUpdateErrorType) }
        )
    }
}
