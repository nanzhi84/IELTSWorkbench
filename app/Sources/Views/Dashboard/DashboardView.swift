import IELTSData
import SwiftUI

public struct DashboardView: View {
    private static let pendingReviewsScrollHeight: CGFloat = DS.Space.menuRowHeight * 5 + DS.Space.s1 * 4
    fileprivate static let trailingArrowOverhang: CGFloat = DS.Space.s1 + DS.Space.iconFlushSlotWidth + DS.Space.s2

    private let snapshot: DashboardSnapshot
    private let externalPreparedModel: DashboardPreparedModel?
    private let observabilityRecorder: ObservabilityRecorder?
    private let onOpenPractice: (Skill) -> Void
    private let onOpenPendingReview: (DashboardPendingReviewItem) -> Void
    private let onOpenClips: () -> Void

    @State private var selectedSkill: Skill
    @State private var hasManualSkillSelection = false
    @State private var localPreparedModel: DashboardPreparedModel?
    @Namespace private var skillIndicatorNamespace
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    public init(
        snapshot: DashboardSnapshot,
        preparedModel: DashboardPreparedModel? = nil,
        observabilityRecorder: ObservabilityRecorder? = nil,
        onOpenPractice: @escaping (Skill) -> Void = { _ in },
        onOpenPendingReview: @escaping (DashboardPendingReviewItem) -> Void = { _ in },
        onOpenClips: @escaping () -> Void = {}
    ) {
        self.snapshot = snapshot
        self.externalPreparedModel = preparedModel
        self.observabilityRecorder = observabilityRecorder
        self.onOpenPractice = onOpenPractice
        self.onOpenPendingReview = onOpenPendingReview
        self.onOpenClips = onOpenClips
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
                        closedLoopColumn.frame(width: 280, alignment: .topLeading)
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

    private func barChart(_ title: String, model: DashboardPreparedBarChart) -> some View {
        DashboardPreparedBarChartView(title: title, model: model, scopeSkill: selectedSkill)
            .equatable().frame(maxWidth: .infinity, alignment: .topLeading)
    }

    @ViewBuilder
    private func diagnosticChartPair(prepared: DashboardPreparedModel) -> some View {
        switch selectedSkill {
        case .listening:
            barChart("听力错因", model: prepared.listeningErrors)
            barChart("Part 正确率", model: prepared.listeningParts)
        case .reading:
            barChart("阅读错因", model: prepared.readingErrors)
            barChart("Passage 正确率", model: prepared.readingPassages)
        case .writing:
            barChart("四项小分", model: prepared.writingCriteria)
            barChart("题型均分", model: prepared.writingTasks)
        case .speaking:
            barChart("四项小分", model: prepared.speakingCriteria)
            barChart("近期口语", model: prepared.recentSpeaking)
        }
    }

    private var closedLoopColumn: some View {
        let loop = snapshot.closedLoop
        let hasAnyPractice = loop.practiceVolume.bySkill.contains {
            $0.completeTestCount > 0 || $0.inProgressTestCount > 0 || $0.standaloneCount > 0
        }
        return VStack(alignment: .leading, spacing: DS.Space.s9) {
            practiceVolumeSection(loop.practiceVolume)
            pendingReviewsSection(
                loop.pendingReviews, pendingCaptureCount: loop.pendingCaptureCount, hasAnyPractice: hasAnyPractice
            )
            clipConsolidationSection(loop.clipLoop)
        }
    }

    private func practiceVolumeSection(_ volume: DashboardPracticeVolume) -> some View {
        let rows = volume.bySkill.isEmpty ? DashboardPracticeVolume.empty.bySkill : volume.bySkill
        return VStack(alignment: .leading, spacing: DS.Space.s3) {
            HStack(alignment: .firstTextBaseline, spacing: DS.Space.s2) {
                Text("已刷题").font(DS.Font.title).foregroundStyle(DS.Color.ink)
                Spacer(minLength: DS.Space.s2)
                Text("\(volume.totalCompleteTests) 套")
                    .font(DS.Font.bodyTabular)
                    .foregroundStyle(DS.Color.inkSecondary)
            }

            VStack(alignment: .leading, spacing: DS.Space.s1) {
                ForEach(rows) { item in
                    PracticeSkillRow(item: item) { onOpenPractice(item.skill) }.equatable()
                }
            }
            .padding(.leading, -DS.Space.s3)
            .padding(.trailing, -Self.trailingArrowOverhang)
        }
    }

    private func pendingReviewsSection(
        _ pending: [DashboardPendingReviewItem], pendingCaptureCount: Int, hasAnyPractice: Bool
    ) -> some View {
        VStack(alignment: .leading, spacing: DS.Space.s3) {
            HStack(alignment: .firstTextBaseline, spacing: DS.Space.s2) {
                Text("待复盘").font(DS.Font.title).foregroundStyle(DS.Color.ink)
                Spacer(minLength: DS.Space.s2)
                Text(Self.pendingHeaderSummary(pendingCount: pending.count, hasAnyPractice: hasAnyPractice))
                    .font(DS.Font.bodyTabular)
                    .foregroundStyle(DS.Color.inkSecondary)
            }

            if pending.isEmpty {
                if hasAnyPractice {
                    Text("全部已验收").font(DS.Font.body).foregroundStyle(DS.Color.inkSecondary)
                } else {
                    DSEmptyState("暂无待复盘", layout: .compact)
                }
            } else {
                ScrollView(.vertical, showsIndicators: false) {
                    LazyVStack(alignment: .leading, spacing: DS.Space.s1) {
                        ForEach(pending) { item in
                            PendingReviewRow(item: item) { onOpenPendingReview(item) }.equatable()
                        }
                    }
                }
                .frame(height: Self.pendingReviewsScrollHeight, alignment: .top)
                .padding(.leading, -DS.Space.s3)
                .padding(.trailing, -Self.trailingArrowOverhang)
            }

            if pendingCaptureCount > 0 {
                Text("另有 \(pendingCaptureCount) 条待确认抓取")
                    .font(DS.Font.bodyTabular)
                    .foregroundStyle(DS.Color.inkSecondary)
            }
        }
    }

    private func clipConsolidationSection(_ clipLoop: DashboardClipLoopSummary) -> some View {
        VStack(alignment: .leading, spacing: DS.Space.s3) {
            HStack(alignment: .firstTextBaseline, spacing: DS.Space.s2) {
                Text("词句巩固").font(DS.Font.title).foregroundStyle(DS.Color.ink)
                Spacer(minLength: DS.Space.s2)
                Text(Self.clipHeaderSummary(for: clipLoop))
                    .font(DS.Font.bodyTabular)
                    .foregroundStyle(DS.Color.inkSecondary)
            }
            ClipLoopActionRow(clipLoop: clipLoop, action: onOpenClips).equatable()
        }
    }

    private static func pendingHeaderSummary(pendingCount: Int, hasAnyPractice: Bool) -> String {
        if pendingCount > 0 { return "\(pendingCount) 项" }
        return hasAnyPractice ? "已清零" : "0 项"
    }

    private static func clipHeaderSummary(for clipLoop: DashboardClipLoopSummary) -> String {
        if clipLoop.totalCount == 0 { return "0 待掌握" }
        return clipLoop.unmasteredCount > 0 ? "\(clipLoop.unmasteredCount) 待掌握" : "已掌握"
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

private struct PracticeSkillRow: View, Equatable {
    let item: DashboardSkillPracticeVolume
    let action: () -> Void
    @State private var isHovered = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    static func == (lhs: PracticeSkillRow, rhs: PracticeSkillRow) -> Bool { lhs.item == rhs.item }

    private var extraText: String? {
        var parts: [String] = []
        if item.inProgressTestCount > 0 { parts.append("\(item.inProgressTestCount) 进行中") }
        if item.standaloneCount > 0 { parts.append("\(item.standaloneCount) 单练") }
        return parts.isEmpty ? nil : "· " + parts.joined(separator: " · ")
    }

    private var accessibilityStatus: String {
        if let extraText { return "\(item.completeTestCount) 套 \(extraText)" }
        return "\(item.completeTestCount) 套"
    }

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: DS.Radius.r8, style: .continuous)
        DSPressableButton(action: action) { isPressed in
            let engaged = isHovered || isPressed
            let fill = dsInteractiveFill(isDisabled: false, isPressed: isPressed, isActive: false, isHovered: isHovered)
            HStack(alignment: .center, spacing: DS.Space.s2) {
                Text(item.skill.displayName)
                    .font(DS.Font.body)
                    .foregroundStyle(engaged ? DS.Color.ink : DS.Color.inkSecondary)
                    .fixedSize()
                Spacer(minLength: DS.Space.s2)
                HStack(alignment: .firstTextBaseline, spacing: DS.Space.s1) {
                    Text("\(item.completeTestCount) 套")
                        .font(DS.Font.bodyStrongTabular)
                        .foregroundStyle(item.completeTestCount > 0 ? DS.Color.ink : DS.Color.inkSecondary)
                    if let extraText {
                        Text(extraText)
                            .font(DS.Font.bodyTabular)
                            .foregroundStyle(DS.Color.inkSecondary)
                            .lineLimit(1)
                    }
                }
                .fixedSize()
                Reicon(.arrowRight5, size: .chevron, color: engaged ? DS.Color.ink : DS.Color.inkSecondary)
                    .frame(width: DS.Space.iconFlushSlotWidth, height: DS.Space.iconSlotSize, alignment: .center)
                    .padding(.leading, -DS.Space.s1)
                    .intentReveal(isVisible: engaged)
            }
            .padding(.leading, DS.Space.s3)
            .padding(.trailing, DS.Space.s2)
            .frame(maxWidth: .infinity, minHeight: DS.Space.menuRowHeight, maxHeight: DS.Space.menuRowHeight, alignment: .leading)
            .background(
                shape.fill(fill)
                    .animation(DS.Motion.hoverAnimation(reduceMotion: reduceMotion), value: isHovered)
                    .animation(reduceMotion ? nil : .easeOut(duration: 0.06), value: isPressed)
            )
            .contentShape(shape)
        }
        .dsTrackHover($isHovered)
        .help("前往雅思真题：\(item.skill.displayName)")
        .accessibilityLabel("\(item.skill.displayName)，\(accessibilityStatus)")
    }
}

private struct PendingReviewRow: View, Equatable {
    let item: DashboardPendingReviewItem
    let onSelect: () -> Void
    @State private var isHovered = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    static func == (lhs: PendingReviewRow, rhs: PendingReviewRow) -> Bool { lhs.item == rhs.item }

    private var statusText: String {
        switch item.kind {
        case .pendingDrills:
            if item.submittedDrillCount > 0 && (item.passedDrillCount + item.submittedDrillCount) >= item.totalDrillCount {
                return "待 AGY"
            }
            if item.submittedDrillCount > 0 {
                return "已录 \(item.passedDrillCount + item.submittedDrillCount)/\(item.totalDrillCount)"
            }
            return "\(item.passedDrillCount)/\(item.totalDrillCount)"
        case .pendingGrading: return (item.skill == .listening || item.skill == .reading) ? "待分析" : "待批改"
        case .missingDrills: return "待补题"
        }
    }

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: DS.Radius.r8, style: .continuous)
        DSPressableButton(action: onSelect) { isPressed in
            let fill = dsInteractiveFill(isDisabled: false, isPressed: isPressed, isActive: false, isHovered: isHovered)
            HStack(alignment: .center, spacing: DS.Space.s2) {
                Text(item.skill.displayName)
                    .font(DS.Font.body)
                    .foregroundStyle(DS.Color.inkSecondary)
                    .fixedSize()
                Text(item.title)
                    .font(DS.Font.body)
                    .foregroundStyle(DS.Color.ink)
                    .lineLimit(1)
                    .truncationMode(.tail)
                    .frame(maxWidth: .infinity, alignment: .leading)
                Text(statusText)
                    .font(DS.Font.bodyTabular)
                    .foregroundStyle(DS.Color.inkSecondary)
                    .fixedSize()
                Reicon(.arrowRight5, size: .chevron, color: (isHovered || isPressed) ? DS.Color.ink : DS.Color.inkSecondary)
                    .frame(width: DS.Space.iconFlushSlotWidth, height: DS.Space.iconSlotSize, alignment: .center)
                    .padding(.leading, -DS.Space.s1)
                    .intentReveal(isVisible: isHovered || isPressed)
            }
            .padding(.leading, DS.Space.s3)
            .padding(.trailing, DS.Space.s2)
            .frame(height: DS.Space.menuRowHeight, alignment: .leading)
            .background(
                shape.fill(fill)
                    .animation(DS.Motion.hoverAnimation(reduceMotion: reduceMotion), value: isHovered)
                    .animation(reduceMotion ? nil : .easeOut(duration: 0.06), value: isPressed)
            )
            .contentShape(shape)
        }
        .dsTrackHover($isHovered)
        .help("前往复盘：\(item.skill.displayName) · \(item.title)")
        .accessibilityLabel("\(item.skill.displayName) \(item.title)，\(statusText)")
    }
}

private struct ClipLoopActionRow: View, Equatable {
    let clipLoop: DashboardClipLoopSummary
    let action: () -> Void
    @State private var isHovered = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    static func == (lhs: ClipLoopActionRow, rhs: ClipLoopActionRow) -> Bool { lhs.clipLoop == rhs.clipLoop }

    private var accessibilityStatus: String {
        if clipLoop.totalCount == 0 { return "暂无词句" }
        if clipLoop.readyDueCount > 0 {
            return clipLoop.unmasteredCount > 0
                ? "\(clipLoop.readyDueCount) 待练，\(clipLoop.unmasteredCount) 待掌握"
                : "\(clipLoop.readyDueCount) 待抽查"
        }
        return clipLoop.unmasteredCount > 0
            ? "今日已清零，\(clipLoop.unmasteredCount) 待掌握"
            : "已全部掌握"
    }

    @ViewBuilder
    private var trailingSummary: some View {
        if clipLoop.totalCount == 0 {
            Text("暂无词句")
                .font(DS.Font.body)
                .foregroundStyle(DS.Color.inkSecondary)
                .fixedSize()
        } else if clipLoop.readyDueCount > 0 && clipLoop.unmasteredCount > 0 {
            Text("\(clipLoop.readyDueCount) 待练")
                .font(DS.Font.bodyStrongTabular)
                .foregroundStyle(DS.Color.ink)
                .fixedSize()
        } else if clipLoop.readyDueCount > 0 {
            Text("\(clipLoop.readyDueCount) 待抽查")
                .font(DS.Font.bodyStrongTabular)
                .foregroundStyle(DS.Color.ink)
                .fixedSize()
        } else if clipLoop.unmasteredCount > 0 {
            Text("今日已清零")
                .font(DS.Font.bodyStrong)
                .foregroundStyle(DS.Color.ink)
                .fixedSize()
        } else {
            Text("已全部掌握")
                .font(DS.Font.body)
                .foregroundStyle(DS.Color.inkSecondary)
                .fixedSize()
        }
    }

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: DS.Radius.r8, style: .continuous)
        DSPressableButton(action: action) { isPressed in
            let fill = dsInteractiveFill(isDisabled: false, isPressed: isPressed, isActive: false, isHovered: isHovered)
            HStack(alignment: .center, spacing: DS.Space.s2) {
                Text("今日待巩固")
                    .font(DS.Font.body)
                    .foregroundStyle(DS.Color.inkSecondary)
                    .fixedSize()
                Spacer(minLength: DS.Space.s2)
                trailingSummary
                Reicon(.arrowRight5, size: .chevron, color: (isHovered || isPressed) ? DS.Color.ink : DS.Color.inkSecondary)
                    .frame(width: DS.Space.iconFlushSlotWidth, height: DS.Space.iconSlotSize, alignment: .center)
                    .padding(.leading, -DS.Space.s1)
                    .intentReveal(isVisible: isHovered || isPressed)
            }
            .padding(.leading, DS.Space.s3)
            .padding(.trailing, DS.Space.s2)
            .frame(maxWidth: .infinity, minHeight: DS.Space.menuRowHeight, maxHeight: DS.Space.menuRowHeight, alignment: .leading)
            .background(
                shape.fill(fill)
                    .animation(DS.Motion.hoverAnimation(reduceMotion: reduceMotion), value: isHovered)
                    .animation(reduceMotion ? nil : .easeOut(duration: 0.06), value: isPressed)
            )
            .contentShape(shape)
        }
        .padding(.leading, -DS.Space.s3)
        .padding(.trailing, -DashboardView.trailingArrowOverhang)
        .dsTrackHover($isHovered)
        .help("前往词句页面")
        .accessibilityLabel("词句巩固，\(accessibilityStatus)")
    }
}
