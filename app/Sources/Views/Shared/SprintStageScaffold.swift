import SwiftUI

public struct SprintStageToolbar<Trailing: View>: View {
    let backTitle: String
    let backTooltip: String?
    let currentStep: Int?
    let totalSteps: Int
    let progress: Double?
    let onBack: () -> Void
    @ViewBuilder let trailing: () -> Trailing

    public init(
        backTitle: String,
        backTooltip: String? = nil,
        currentStep: Int? = nil,
        totalSteps: Int = 0,
        progress: Double? = nil,
        onBack: @escaping () -> Void,
        @ViewBuilder trailing: @escaping () -> Trailing
    ) {
        self.backTitle = backTitle
        self.backTooltip = backTooltip
        self.currentStep = currentStep
        self.totalSteps = totalSteps
        self.progress = progress
        self.onBack = onBack
        self.trailing = trailing
    }

    public var body: some View {
        DSPageToolbar(progress: progress) {
            DSTextButton(
                backTitle,
                icon: .arrowLeft5,
                flushRail: .leading,
                tooltip: backTooltip ?? "返回\(backTitle)",
                action: onBack
            )
        } center: {
            if let currentStep, totalSteps > 0 {
                Text("\(currentStep) / \(totalSteps)")
                    .font(DS.Font.bodyStrongTabular)
                    .foregroundStyle(DS.Color.ink)
            }
        } trailing: {
            trailing()
        }
    }
}

extension SprintStageToolbar where Trailing == EmptyView {
    public init(
        backTitle: String,
        backTooltip: String? = nil,
        currentStep: Int? = nil,
        totalSteps: Int = 0,
        progress: Double? = nil,
        onBack: @escaping () -> Void
    ) {
        self.init(
            backTitle: backTitle,
            backTooltip: backTooltip,
            currentStep: currentStep,
            totalSteps: totalSteps,
            progress: progress,
            onBack: onBack,
            trailing: { EmptyView() }
        )
    }
}

public struct SprintCenteredStageCanvas<Content: View>: View {
    let maxWidth: CGFloat
    @ViewBuilder let content: () -> Content

    public init(
        maxWidth: CGFloat = DS.Layout.sprintStageMaxWidth,
        @ViewBuilder content: @escaping () -> Content
    ) {
        self.maxWidth = maxWidth
        self.content = content
    }

    public var body: some View {
        GeometryReader { geo in
            ScrollView(.vertical) {
                VStack(alignment: .leading, spacing: 0) {
                    content()
                }
                .frame(maxWidth: maxWidth, alignment: .leading)
                .padding(.horizontal, DS.Space.s9)
                .padding(.vertical, DS.Space.s12)
                .frame(maxWidth: .infinity, minHeight: geo.size.height, alignment: .center)
            }
        }
    }
}

public struct SprintStateAction {
    public let title: String
    public let action: () -> Void

    public init(_ title: String, action: @escaping () -> Void) {
        self.title = title
        self.action = action
    }
}

public struct SprintStateStage: View {
    let icon: ReiconName?
    let iconColor: Color
    let title: String
    let subtitle: String?
    let metrics: [DSMetricColumn]
    let secondaryAction: SprintStateAction?
    let primaryAction: SprintStateAction?
    let maxWidth: CGFloat

    public init(
        icon: ReiconName? = nil,
        iconColor: Color = DS.Color.inkSecondary,
        title: String,
        subtitle: String? = nil,
        metrics: [DSMetricColumn] = [],
        secondary: SprintStateAction? = nil,
        primary: SprintStateAction? = nil,
        maxWidth: CGFloat = DS.Layout.sprintStageMaxWidth
    ) {
        self.icon = icon
        self.iconColor = iconColor
        self.title = title
        self.subtitle = subtitle
        self.metrics = metrics
        self.secondaryAction = secondary
        self.primaryAction = primary
        self.maxWidth = maxWidth
    }

    public var body: some View {
        VStack(alignment: .center, spacing: DS.Space.s9) {
            VStack(alignment: .center, spacing: DS.Space.s2) {
                if let icon {
                    Reicon(icon, size: .standard, color: iconColor)
                }
                Text(title)
                    .font(DS.Font.title)
                    .foregroundStyle(DS.Color.ink)
                if let subtitle, !subtitle.isEmpty {
                    Text(subtitle)
                        .font(DS.Font.body)
                        .foregroundStyle(DS.Color.inkSecondary)
                        .multilineTextAlignment(.center)
                        .lineLimit(2)
                        .truncationMode(.tail)
                }
            }

            if !metrics.isEmpty {
                HStack(spacing: DS.Space.s12) {
                    ForEach(Array(metrics.enumerated()), id: \.offset) { _, metric in
                        metric
                    }
                }
            }

            if secondaryAction != nil || primaryAction != nil {
                HStack(spacing: DS.Space.s3) {
                    if let secondaryAction {
                        DSSecondaryButton(secondaryAction.title, action: secondaryAction.action)
                    }
                    if let primaryAction {
                        DSPrimaryButton(primaryAction.title, action: primaryAction.action)
                    }
                }
            }
        }
        .frame(maxWidth: maxWidth)
        .padding(DS.Space.s12)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .center)
    }
}

public struct SprintActionRow<Leading: View, Trailing: View>: View {
    let spacing: CGFloat
    let topPadding: CGFloat
    @ViewBuilder let leading: () -> Leading
    @ViewBuilder let trailing: () -> Trailing

    public init(
        spacing: CGFloat = DS.Space.s3,
        topPadding: CGFloat = 0,
        @ViewBuilder leading: @escaping () -> Leading,
        @ViewBuilder trailing: @escaping () -> Trailing
    ) {
        self.spacing = spacing
        self.topPadding = topPadding
        self.leading = leading
        self.trailing = trailing
    }

    public var body: some View {
        HStack(alignment: .center, spacing: spacing) {
            leading()
            Spacer(minLength: DS.Space.s4)
            trailing()
        }
        .padding(.top, topPadding)
    }
}

extension SprintActionRow where Leading == EmptyView {
    public init(
        spacing: CGFloat = DS.Space.s3,
        topPadding: CGFloat = 0,
        @ViewBuilder trailing: @escaping () -> Trailing
    ) {
        self.init(
            spacing: spacing,
            topPadding: topPadding,
            leading: { EmptyView() },
            trailing: trailing
        )
    }
}
