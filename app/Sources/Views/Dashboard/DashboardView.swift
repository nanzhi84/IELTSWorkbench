import IELTSData
import IELTSWeb
import SwiftUI

public struct DashboardView: View {
    private let snapshot: DashboardSnapshot
    private let externalPreparedModel: DashboardPreparedModel?
    private let observabilityRecorder: ObservabilityRecorder?
    private let onToggleTask: (PlanTask) -> Void
    private let onSelectListeningError: (String) -> Void
    private let onSelectReadingError: (String) -> Void
    private let onSelectSkillReview: (Skill) -> Void
    private let onNavigateTaskTarget: (String) -> Void

    @State private var selectedSkill: Skill
    @State private var hasManualSkillSelection = false
    @State private var localPreparedModel: DashboardPreparedModel?
    @Namespace private var skillIndicatorNamespace
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    public init(
        snapshot: DashboardSnapshot, preparedModel: DashboardPreparedModel? = nil,
        observabilityRecorder: ObservabilityRecorder? = nil,
        onToggleTask: @escaping (PlanTask) -> Void, onSelectListeningError: @escaping (String) -> Void,
        onSelectReadingError: @escaping (String) -> Void = { _ in },
        onSelectSkillReview: @escaping (Skill) -> Void = { _ in }, onNavigateTaskTarget: @escaping (String) -> Void
    ) {
        self.snapshot = snapshot
        self.externalPreparedModel = preparedModel
        self.observabilityRecorder = observabilityRecorder
        self.onToggleTask = onToggleTask
        self.onSelectListeningError = onSelectListeningError
        self.onSelectReadingError = onSelectReadingError
        self.onSelectSkillReview = onSelectSkillReview
        self.onNavigateTaskTarget = onNavigateTaskTarget
        _selectedSkill = State(initialValue: snapshot.diagnostics.weakestSkill)
        _localPreparedModel = State(initialValue: preparedModel == nil ? DashboardPreparedModel(snapshot: snapshot) : nil)
    }

    private var activePreparedModel: DashboardPreparedModel {
        externalPreparedModel ?? localPreparedModel ?? DashboardPreparedModel(snapshot: snapshot)
    }

    public var body: some View {
        let prepared = activePreparedModel
        GeometryReader { proxy in
            let detailWidth = proxy.size.width.isFinite ? proxy.size.width : 1080
            let mainColumnWidth = max(0, detailWidth - DS.Space.pageInset * 2 - 280 - DS.Space.s12)

            ScrollView(.vertical) {
                VStack(alignment: .leading, spacing: DS.Space.s12) {
                    topMetricRow(detailWidth: detailWidth)
                    HStack(alignment: .top, spacing: DS.Space.s12) {
                        leftPrimaryArea(mainColumnWidth: mainColumnWidth, prepared: prepared)
                            .frame(maxWidth: .infinity, alignment: .topLeading)
                        planColumn.frame(width: 280, alignment: .topLeading)
                    }
                }
                .padding(DS.Space.pageInset)
                .frame(maxWidth: .infinity, alignment: .topLeading)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
            .background(DS.Color.canvas)
        }
        .onChange(of: snapshot.diagnostics.weakestSkill) { _, newWeakest in
            if !hasManualSkillSelection && selectedSkill != newWeakest { selectedSkill = newWeakest }
        }
        .onChange(of: snapshot.trendPoints) { _, _ in refreshLocalPreparedIfNeeded() }
        .onChange(of: snapshot.diagnostics) { _, _ in refreshLocalPreparedIfNeeded() }
        .onChange(of: snapshot.config.currentMinTarget) { _, _ in refreshLocalPreparedIfNeeded() }
    }

    private func refreshLocalPreparedIfNeeded() {
        guard externalPreparedModel == nil else { return }
        let t0 = RuntimePerfSampler.monotonicUptimeNanoseconds()
        let built = DashboardPreparedModel(snapshot: snapshot)
        let elapsedMs = Double(RuntimePerfSampler.monotonicUptimeNanoseconds() &- t0) / 1_000_000.0
        localPreparedModel = built
        if elapsedMs > 50.0 {
            observabilityRecorder?.recordPerfSample(
                kind: .fluidity, metricName: ObsPerfMetricName.renderMs,
                value: (elapsedMs * 1000.0).rounded() / 1000.0, unit: "ms",
                meta: ["component": "dashboard_prepared_model_local"]
            )
        }
    }

    private func topMetricRow(detailWidth: CGFloat) -> some View {
        let overall = snapshot.overallResult.overall.flatMap { $0.isFinite ? $0 : nil }
        let minTarget = snapshot.config.currentMinTarget
        return HStack(alignment: .top, spacing: detailWidth >= 900 ? DS.Space.s12 : DS.Space.s6) {
            DSMetricColumn(
                label: "总分", value: Self.formatBand(overall), emphasis: .focal,
                valueTone: overall != nil ? DS.Color.accent : DS.Color.inkSecondary, alignment: .leading
            )
            .fixedSize(horizontal: true, vertical: false)

            ForEach(Skill.allCases) { skill in
                let score = snapshot.overallResult.skills[skill].flatMap { $0.isFinite ? $0 : nil }
                let scoreColor: Color = score.map { $0 + 1e-9 >= minTarget ? DS.Color.inkSecondary : DS.Color.ink } ?? DS.Color.inkSecondary
                SkillMetricSelectorColumn(
                    skill: skill, scoreText: Self.formatBand(score), scoreColor: scoreColor,
                    isSelected: selectedSkill == skill, indicatorNamespace: skillIndicatorNamespace
                ) {
                    guard selectedSkill != skill || !hasManualSkillSelection else { return }
                    let previousSkill = selectedSkill
                    hasManualSkillSelection = true
                    selectedSkill = skill
                    observabilityRecorder?.recordUIEvent(
                        type: .dashboardAction, entityType: "dashboard_skill", entityId: skill.rawValue,
                        meta: ["action": "skill_switch", "from": previousSkill.rawValue, "to": skill.rawValue]
                    )
                }
                .fixedSize(horizontal: true, vertical: false)
            }

            Spacer(minLength: DS.Space.s4)

            if let days = snapshot.countdownDays {
                DSMetricColumn(label: "考试", value: "\(days) 天", emphasis: .title, valueTone: DS.Color.ink, alignment: .trailing)
                    .fixedSize(horizontal: true, vertical: false)
            }
        }
        .animation(DS.Motion.tabIndicatorAnimation(reduceMotion: reduceMotion), value: selectedSkill)
    }

    private func leftPrimaryArea(mainColumnWidth: CGFloat, prepared: DashboardPreparedModel) -> some View {
        let layout = mainColumnWidth < 560
            ? AnyLayout(VStackLayout(alignment: .leading, spacing: DS.Space.s12))
            : AnyLayout(HStackLayout(alignment: .top, spacing: DS.Space.s12))
        return VStack(alignment: .leading, spacing: DS.Space.s12) {
            DashboardTrendChartView(prepared: prepared.trend, selectedSkill: selectedSkill).equatable()
            layout { diagnosticChartPair(prepared: prepared) }
        }
    }

    private func barChart(_ title: String, model: DashboardPreparedBarChart, onSelect: ((String) -> Void)? = nil) -> some View {
        DashboardPreparedBarChartView(title: title, model: model, scopeSkill: selectedSkill, onSelect: onSelect)
            .equatable().frame(maxWidth: .infinity, alignment: .topLeading)
    }

    @ViewBuilder
    private func diagnosticChartPair(prepared: DashboardPreparedModel) -> some View {
        switch selectedSkill {
        case .listening:
            barChart("听力错因", model: prepared.listeningErrors, onSelect: onSelectListeningError)
            barChart("Part 正确率", model: prepared.listeningParts)
        case .reading:
            barChart("阅读错因", model: prepared.readingErrors, onSelect: onSelectReadingError)
            barChart("Passage 正确率", model: prepared.readingPassages)
        case .writing:
            barChart("四项小分", model: prepared.writingCriteria) { _ in onSelectSkillReview(.writing) }
            barChart("题型均分", model: prepared.writingTasks) { _ in onSelectSkillReview(.writing) }
        case .speaking:
            barChart("四项小分", model: prepared.speakingCriteria) { _ in onSelectSkillReview(.speaking) }
            barChart("近期口语", model: prepared.recentSpeaking) { _ in onSelectSkillReview(.speaking) }
        }
    }

    private var planColumn: some View {
        VStack(alignment: .leading, spacing: DS.Space.s6) {
            Text("计划").font(DS.Font.title).foregroundStyle(DS.Color.ink)
            if let tasks = snapshot.activePlan?.tasks, !tasks.isEmpty {
                VStack(alignment: .leading, spacing: DS.Space.s1) {
                    ForEach(tasks) { task in
                        PlanTaskRow(task: task, onToggle: { onToggleTask(task) }, onNavigate: onNavigateTaskTarget).equatable()
                    }
                }
            } else {
                DSEmptyState("暂无计划", layout: .compact)
            }
        }
    }

    private static func formatBand(_ score: Double?) -> String {
        score.map(DashboardChartStyle.formatOneDecimal) ?? "待测"
    }
}

private struct SkillMetricSelectorColumn: View {
    let skill: Skill
    let scoreText: String
    let scoreColor: Color
    let isSelected: Bool
    let indicatorNamespace: Namespace.ID
    let onSelect: () -> Void
    @State private var isHovered = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        DSPressableButton(action: onSelect) { isPressed in
            VStack(alignment: .leading, spacing: 0) {
                DSMetricColumn(
                    label: skill.displayName, value: scoreText,
                    emphasis: .title, valueTone: scoreColor, alignment: .leading
                )
                ZStack(alignment: .leading) {
                    Capsule().fill(isPressed ? DS.Color.inkSecondary : DS.Color.chartMuted)
                        .frame(width: DS.Space.s6, height: 2)
                        .opacity(!isSelected && (isHovered || isPressed) ? 1 : 0)
                        .animation(DS.Motion.hoverAnimation(reduceMotion: reduceMotion), value: isHovered)
                    if isSelected {
                        Capsule().fill(DS.Color.accent).frame(width: DS.Space.s6, height: 2)
                            .matchedGeometryEffect(id: "activeSkillUnderline", in: indicatorNamespace)
                            .transition(.identity)
                    }
                }
                .frame(height: 2).padding(.top, DS.Space.s2)
            }
            .contentShape(Rectangle())
        }
        .dsTrackHover($isHovered)
        .accessibilityLabel(skill.displayName)
        .accessibilityAddTraits(isSelected ? [.isButton, .isSelected] : .isButton)
    }
}

private struct PlanTaskRow: View, Equatable {
    private static let firstLineSlotHeight: CGFloat = 18
    let task: PlanTask
    let trimmedTargetPath: String
    let isJumpable: Bool
    let onToggle: () -> Void
    let onNavigate: (String) -> Void
    @State private var isRowHovered = false
    @State private var isBodyPressed = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    init(task: PlanTask, onToggle: @escaping () -> Void, onNavigate: @escaping (String) -> Void) {
        let trimmed = task.targetPath.dsTrimmed
        self.task = task
        self.trimmedTargetPath = trimmed
        self.isJumpable = KoolearnWebController.parsePlanTaskTarget(trimmed).isJumpable
        self.onToggle = onToggle
        self.onNavigate = onNavigate
    }

    static func == (lhs: PlanTaskRow, rhs: PlanTaskRow) -> Bool { lhs.task == rhs.task }

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: DS.Radius.r8, style: .continuous)
        let fill = dsInteractiveFill(isDisabled: !isJumpable, isPressed: isBodyPressed, isActive: false, isHovered: isRowHovered)
        HStack(alignment: .top, spacing: DS.Space.s3) {
            DSIconButton(
                task.isDone ? .tickCircle : .circleEmpty, label: task.isDone ? "取消完成" : "标记完成",
                layout: .slot(width: DS.Space.iconFlushSlotWidth, height: Self.firstLineSlotHeight),
                showsHoverFill: !isJumpable
            ) { dsWithMotion(reduceMotion: reduceMotion) { onToggle() } }
            .accessibilityAddTraits(task.isDone ? .isSelected : [])
            if isJumpable {
                DSPressableButton(action: { onNavigate(trimmedTargetPath) }) { isPressed in
                    HStack(alignment: .top, spacing: DS.Space.s2) {
                        titleText
                        Reicon(.arrowRight5, size: .body, color: (isRowHovered || isPressed) ? DS.Color.ink : DS.Color.inkSecondary)
                            .frame(width: DS.Space.iconFlushSlotWidth, height: Self.firstLineSlotHeight, alignment: .center)
                            .intentReveal(isVisible: isRowHovered || isPressed)
                    }
                    .frame(maxWidth: .infinity, alignment: .leading).contentShape(Rectangle())
                    .onChange(of: isPressed) { _, pressed in if isBodyPressed != pressed { isBodyPressed = pressed } }
                }
                .help("前往任务").accessibilityLabel("跳转任务：\(task.title)")
            } else {
                titleText
            }
        }
        .padding(.vertical, DS.Space.s2).padding(.horizontal, DS.Space.s3)
        .frame(minHeight: DS.Space.listRowMinHeight, alignment: .leading)
        .background(
            shape.fill(fill)
                .animation(DS.Motion.hoverAnimation(reduceMotion: reduceMotion), value: isRowHovered)
                .animation(reduceMotion ? nil : .easeOut(duration: 0.06), value: isBodyPressed)
        )
        .contentShape(shape).padding(.horizontal, -DS.Space.s3).dsTrackHover($isRowHovered)
    }

    private var titleText: some View {
        Text(task.title).font(DS.Font.body).foregroundStyle(task.isDone ? DS.Color.inkSecondary : DS.Color.ink)
            .lineSpacing(DS.Font.lineSpacingBodyMultiline).multilineTextAlignment(.leading)
            .fixedSize(horizontal: false, vertical: true).frame(maxWidth: .infinity, alignment: .leading)
    }
}
