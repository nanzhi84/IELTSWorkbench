import SwiftUI

struct VerificationRetryBadge: View {
    var body: some View { DSChip("本轮重测", tone: .muted, size: .compact) }
}

struct VerificationEvaluationBanner: View {
    let passed: Bool

    var body: some View {
        HStack(alignment: .center, spacing: DS.Space.s2) {
            Reicon(passed ? .tickCircle : .xmark, size: .body, color: passed ? DS.Color.accent : DS.Color.ink)
            Text(passed ? "通过" : "未通过").font(DS.Font.bodyStrong).foregroundStyle(passed ? DS.Color.accent : DS.Color.ink)
            if !passed {
                Text("已排至本轮队尾，稍后重测").font(DS.Font.body).foregroundStyle(DS.Color.inkSecondary)
            }
        }
    }
}

struct VerificationLabeledSection<Trailing: View, Content: View>: View {
    let label: String?
    let spacing: CGFloat
    @ViewBuilder let trailing: () -> Trailing
    @ViewBuilder let content: () -> Content

    init(
        _ label: String?, spacing: CGFloat = DS.Space.s1,
        @ViewBuilder trailing: @escaping () -> Trailing, @ViewBuilder content: @escaping () -> Content
    ) {
        (self.label, self.spacing, self.trailing, self.content) = (label, spacing, trailing, content)
    }

    var body: some View {
        let hasLabel = !(label?.isEmpty ?? true)
        let hasTrailing = Trailing.self != EmptyView.self
        VStack(alignment: .leading, spacing: spacing) {
            if hasLabel || hasTrailing {
                HStack(alignment: .center, spacing: DS.Space.s2) {
                    if let label, !label.isEmpty {
                        Text(label).font(DS.Font.bodyStrong).foregroundStyle(DS.Color.inkSecondary)
                    }
                    if hasTrailing {
                        Spacer(minLength: DS.Space.s2)
                        trailing()
                    }
                }
            }
            content()
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

extension VerificationLabeledSection where Trailing == EmptyView {
    init(_ label: String?, spacing: CGFloat = DS.Space.s1, @ViewBuilder content: @escaping () -> Content) {
        self.init(label, spacing: spacing, trailing: { EmptyView() }, content: content)
    }
}
