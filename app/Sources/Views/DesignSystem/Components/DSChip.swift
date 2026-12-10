import SwiftUI

public struct DSChip: View, Equatable {
    public enum Tone: Hashable, Sendable { case neutral, muted, accent }

    public enum Size: Hashable, Sendable {
        case regular, compact
        var height: CGFloat { self == .regular ? DS.Space.s6 : DS.Font.lh20 }
    }

    public let title: String
    public let icon: ReiconName?
    public let tone: Tone
    public let size: Size
    internal let backgroundOverride: Color?

    private var foregroundColor: Color {
        tone == .accent ? DS.Color.accent : (tone == .muted ? DS.Color.inkSecondary : DS.Color.ink)
    }

    private var backgroundColor: Color {
        backgroundOverride ?? (tone == .accent ? DS.Color.accentTint : DS.Color.fillHover)
    }

    public var body: some View {
        HStack(alignment: .center, spacing: DS.Space.s1) {
            if let icon { Reicon(icon, size: .inline, color: foregroundColor) }
            Text(title).font(DS.Font.body).foregroundStyle(foregroundColor).lineLimit(1).truncationMode(.tail)
        }
        .padding(.horizontal, DS.Space.s2).frame(height: size.height)
        .background(RoundedRectangle(cornerRadius: DS.Radius.r8, style: .continuous).fill(backgroundColor))
    }
}

extension DSChip {
    init(_ title: String, icon: ReiconName? = nil, tone: Tone = .neutral, size: Size = .regular, backgroundOverride: Color? = nil) {
        self.init(title: title, icon: icon, tone: tone, size: size, backgroundOverride: backgroundOverride)
    }
}
