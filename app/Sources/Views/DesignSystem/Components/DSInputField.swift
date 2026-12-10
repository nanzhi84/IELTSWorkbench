import SwiftUI

public struct DSInputField: View {
    public enum Size: Hashable, Sendable { case regular, large }

    @Binding var text: String
    var placeholder: String
    var icon: ReiconName? = nil
    var size: Size = .regular
    var showsFocusRing: Bool = false
    var showsClearButton: Bool = false
    var clearTooltip: String = "清除"
    var onClear: (() -> Void)? = nil
    var onSubmit: (() -> Void)? = nil

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @FocusState private var isFocused: Bool
    @State private var isHovered = false

    public var body: some View {
        let regular = size == .regular
        let shape = RoundedRectangle(cornerRadius: regular ? DS.Radius.r8 : DS.Radius.r12, style: .continuous)
        let borderColor: Color = isFocused ? (showsFocusRing ? DS.Color.accent : DS.Color.hairline) : .clear

        HStack(alignment: .center, spacing: DS.Space.s2) {
            if let icon {
                Reicon(icon, size: regular ? .body : .standard, color: isFocused ? DS.Color.ink : DS.Color.inkSecondary)
            }
            inputControl
            if showsClearButton && !text.isEmpty {
                DSIconButton(.xmark, label: "清除输入", tooltip: clearTooltip, layout: .inlineSlot, iconSize: .inline) {
                    if let onClear { onClear() } else { text = "" }
                }
            }
        }
        .padding(.horizontal, regular ? DS.Space.s3 : DS.Space.s4)
        .frame(height: regular ? DS.Space.listRowMinHeight : DS.Space.s12)
        .background(shape.fill((isHovered && !isFocused) ? DS.Color.fillSelected : DS.Color.fillHover))
        .overlay(shape.strokeBorder(borderColor, lineWidth: (isFocused && showsFocusRing) ? 1.5 : 1.0))
        .dsTrackHover($isHovered)
        .animation(DS.Motion.hoverAnimation(reduceMotion: reduceMotion), value: isHovered)
    }

    @ViewBuilder
    private var inputControl: some View {
        let field = TextField(placeholder, text: $text).textFieldStyle(.plain)
            .font(size == .regular ? DS.Font.body : DS.Font.reading).foregroundStyle(DS.Color.ink).focused($isFocused)
        if let onSubmit { field.onSubmit(onSubmit) } else { field }
    }
}
