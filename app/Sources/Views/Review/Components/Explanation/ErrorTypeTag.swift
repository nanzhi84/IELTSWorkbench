import IELTSData
import SwiftUI

public struct ErrorTypeTag: View {
    public let skill: Skill
    public let errorCode: String
    public var alignment: DesktopMenuAlignment = .trailing
    public var flushRail: DSFlushRail = .horizontal
    public let onUpdateErrorType: (String?) -> Void
    public var onOpenChanged: ((Bool) -> Void)? = nil

    public var body: some View {
        DesktopMenuButton(
            title: ErrorTypeMenuBuilder.shortLabel(skill: skill, code: errorCode),
            chevron: .none, style: .muted, flushRail: flushRail, compactSlot: true,
            alignment: alignment, tooltip: "修改错因", onOpenChanged: onOpenChanged,
            nodes: { ErrorTypeMenuBuilder.pickerNodes(skill: skill, current: errorCode, onSelect: onUpdateErrorType) }
        )
    }
}
