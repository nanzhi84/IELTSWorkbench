import SwiftUI

public struct DSChip: View, Equatable {
    public enum Tone: Hashable, Sendable { case neutral, muted, accent }

    public enum Size: Hashable, Sendable {
        case regular, compact
        var height: CGFloat { self == .regular ? DS.Space.s6 : DS.Font.lh20 }
    }

    public let title: String
    public let tone: Tone
    public let size: Size
    internal let backgroundOverride: Color?

    init(_ title: String, tone: Tone = .neutral, size: Size = .regular, backgroundOverride: Color? = nil) {
        self.title = title
        self.tone = tone
        self.size = size
        self.backgroundOverride = backgroundOverride
    }

    public var body: some View {
        let fg = tone == .accent ? DS.Color.accent : (tone == .muted ? DS.Color.inkSecondary : DS.Color.ink)
        let bg = backgroundOverride ?? (tone == .accent ? DS.Color.accentTint : DS.Color.fillHover)
        Text(title).font(DS.Font.body).foregroundStyle(fg).lineLimit(1).truncationMode(.tail)
            .padding(.horizontal, DS.Space.s2).frame(height: size.height)
            .background { RoundedRectangle(cornerRadius: DS.Radius.r8, style: .continuous).fill(bg) }
    }
}
