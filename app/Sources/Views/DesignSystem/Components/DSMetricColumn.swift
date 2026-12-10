import SwiftUI

public struct DSMetricColumn: View, Equatable {
    public enum Emphasis: Hashable, Sendable { case title, focal }

    public var label: String
    public var value: String
    public var emphasis: Emphasis = .title
    public var valueTone: Color = DS.Color.ink
    public var alignment: HorizontalAlignment = .leading

    public var body: some View {
        VStack(alignment: alignment, spacing: DS.Space.s1) {
            Text(label).font(DS.Font.body).foregroundStyle(DS.Color.inkSecondary).lineLimit(1)
            Text(value).font(emphasis == .focal ? DS.Font.focalTabular : DS.Font.titleTabular).foregroundStyle(valueTone).lineLimit(1)
        }
        .fixedSize()
    }
}
