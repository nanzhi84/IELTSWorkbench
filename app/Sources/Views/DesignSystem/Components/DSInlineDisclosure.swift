import SwiftUI

public struct DSInlineDisclosure<Content: View>: View {
    private let title: String
    private let trailingSummary: String?
    private let externalExpanded: Binding<Bool>?
    private let content: () -> Content

    @State private var localExpanded: Bool
    @State private var isHovered = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    public init(
        _ title: String,
        trailingSummary: String? = nil,
        initiallyExpanded: Bool = false,
        @ViewBuilder content: @escaping () -> Content
    ) {
        self.title = title
        self.trailingSummary = trailingSummary
        self.externalExpanded = nil
        self._localExpanded = State(initialValue: initiallyExpanded)
        self.content = content
    }

    public init(
        _ title: String,
        trailingSummary: String? = nil,
        isExpanded: Binding<Bool>,
        @ViewBuilder content: @escaping () -> Content
    ) {
        self.title = title
        self.trailingSummary = trailingSummary
        self.externalExpanded = isExpanded
        self._localExpanded = State(initialValue: isExpanded.wrappedValue)
        self.content = content
    }

    private var isExpanded: Bool { externalExpanded?.wrappedValue ?? localExpanded }

    private func toggleExpanded() {
        dsWithMotion(reduceMotion: reduceMotion, duration: DS.Motion.select) {
            if let externalExpanded { externalExpanded.wrappedValue.toggle() }
            else { localExpanded.toggle() }
        }
    }

    public var body: some View {
        VStack(alignment: .leading, spacing: DS.Space.s2) {
            DSPressableButton(action: toggleExpanded) { isPressed in
                let engaged = isHovered || isPressed || isExpanded
                let fill = dsInteractiveFill(isDisabled: false, isPressed: isPressed, isActive: false, isHovered: isHovered)
                HStack(alignment: .center, spacing: DS.Space.s2) {
                    Reicon(.chevronRight, size: .chevron, color: engaged ? DS.Color.ink : DS.Color.inkSecondary)
                        .rotationEffect(.degrees(isExpanded ? 90 : 0))
                        .animation(reduceMotion ? nil : .easeOut(duration: DS.Motion.select), value: isExpanded)
                    Text(title)
                        .font(DS.Font.body)
                        .foregroundStyle(engaged ? DS.Color.ink : DS.Color.inkSecondary)
                        .lineLimit(1)
                    if let trailingSummary = trailingSummary?.dsNonEmpty {
                        Spacer(minLength: DS.Space.s2)
                        Text(trailingSummary)
                            .font(DS.Font.bodyTabular)
                            .foregroundStyle(DS.Color.inkSecondary)
                            .lineLimit(1)
                    }
                }
                .frame(height: DS.Space.buttonHeight, alignment: .leading)
                .dsFlushRailPill(fill: fill, leadingOutset: DS.Space.s2, trailingOutset: DS.Space.s2)
                .animation(DS.Motion.hoverAnimation(reduceMotion: reduceMotion), value: isHovered)
            }
            .dsTrackHover($isHovered)
            .accessibilityLabel(title)
            .accessibilityValue(isExpanded ? "已展开" : "已折叠")

            if isExpanded {
                content()
                    .padding(.leading, DS.Space.s4)
                    .transition(reduceMotion ? .identity : .opacity)
            }
        }
    }
}
