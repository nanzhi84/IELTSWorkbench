import SwiftUI

public struct DSMetricColumn: View, Equatable {
    public enum Emphasis: Hashable, Sendable { case title, focal }

    public var label: String
    public var value: String
    public var detail: String? = nil
    public var emphasis: Emphasis = .title
    public var valueTone: Color = DS.Color.ink
    public var alignment: HorizontalAlignment = .leading

    public init(
        label: String,
        value: String,
        detail: String? = nil,
        emphasis: Emphasis = .title,
        valueTone: Color = DS.Color.ink,
        alignment: HorizontalAlignment = .leading
    ) {
        self.label = label
        self.value = value
        self.detail = detail
        self.emphasis = emphasis
        self.valueTone = valueTone
        self.alignment = alignment
    }

    public var body: some View {
        VStack(alignment: alignment, spacing: DS.Space.s1) {
            Text(label).font(DS.Font.body).foregroundStyle(DS.Color.inkSecondary).lineLimit(1)
            Text(value).font(emphasis == .focal ? DS.Font.focalTabular : DS.Font.titleTabular).foregroundStyle(valueTone).lineLimit(1)
            if let detail, !detail.isEmpty {
                Text(detail).font(DS.Font.bodyTabular).foregroundStyle(DS.Color.inkSecondary).lineLimit(1)
            }
        }
        .fixedSize()
    }
}
