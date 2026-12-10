import SwiftUI

public struct DSInlineBanner<Actions: View>: View {
    public enum Style: Hashable, Sendable { case bar, compact }

    private let message: String
    private let icon: ReiconName
    private let style: Style
    private let horizontalInset: CGFloat
    private let actions: Actions

    public var body: some View {
        let isBar = style == .bar
        HStack(alignment: .center, spacing: DS.Space.s3) {
            HStack(alignment: .top, spacing: DS.Space.s2) {
                Reicon(icon, size: .body, color: DS.Color.ink)
                Text(message).font(DS.Font.body).foregroundStyle(DS.Color.ink).lineLimit(2).truncationMode(.tail)
            }
            Spacer(minLength: DS.Space.s3)
            HStack(alignment: .center, spacing: DS.Space.s2) { actions }.fixedSize()
        }
        .padding(.horizontal, isBar ? horizontalInset : DS.Space.s3)
        .padding(.vertical, isBar ? 0 : DS.Space.s1)
        .frame(minHeight: isBar ? DS.Space.s12 : DS.Space.buttonHeight)
        .frame(maxWidth: .infinity, alignment: isBar ? .center : .leading)
        .background {
            if isBar { DS.Color.canvas }
            else { RoundedRectangle(cornerRadius: DS.Radius.r8, style: .continuous).fill(DS.Color.fillHover) }
        }
    }
}

extension DSInlineBanner {
    init(
        _ message: String, icon: ReiconName = .warning, style: Style = .bar,
        horizontalInset: CGFloat = DS.Space.s6, @ViewBuilder actions: () -> Actions
    ) {
        self.init(message: message, icon: icon, style: style, horizontalInset: horizontalInset, actions: actions())
    }
}

extension DSInlineBanner where Actions == EmptyView {
    init(_ message: String, icon: ReiconName = .warning, style: Style = .bar, horizontalInset: CGFloat = DS.Space.s6) {
        self.init(message, icon: icon, style: style, horizontalInset: horizontalInset) { EmptyView() }
    }
}
