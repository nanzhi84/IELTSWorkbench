import SwiftUI

public struct HangingIconRow<Content: View>: View {
    var icon: ReiconName?
    var iconColor: Color = DS.Color.inkSecondary
    var gutter: CGFloat = DS.Space.s9
    @ViewBuilder var content: () -> Content

    public var body: some View {
        HStack(alignment: .top, spacing: 0) {
            Group {
                if let icon { Reicon(icon, size: .body, color: iconColor) } else { Color.clear }
            }
            .frame(width: Reicon.OpticalSize.body.frameSize, height: DS.Font.lh20, alignment: .center)
            .frame(width: gutter, alignment: .leading)
            content().frame(minWidth: 0, maxWidth: .infinity, alignment: .leading)
        }
    }
}

public struct HangingKeyRow<Content: View>: View {
    var key: String
    var keyWidth: CGFloat = DS.Space.optionKeyColumn
    @ViewBuilder var content: () -> Content

    public var body: some View {
        HStack(alignment: .top, spacing: DS.Space.s3) {
            Text(key).font(DS.Font.bodyStrong).foregroundStyle(DS.Color.inkSecondary).lineLimit(1)
                .frame(width: keyWidth, alignment: .leading).fixedSize(horizontal: true, vertical: false)
            content().frame(minWidth: 0, maxWidth: .infinity, alignment: .leading)
        }
    }
}
