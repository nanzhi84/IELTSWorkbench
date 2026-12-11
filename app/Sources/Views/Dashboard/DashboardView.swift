import IELTSData
import SwiftUI

public struct DashboardView: View {
    private static let pendingReviewsScrollHeight: CGFloat = DS.Space.menuRowHeight * 5 + DS.Space.s1 * 4
    fileprivate static let trailingArrowOverhang: CGFloat = DS.Space.s1 + DS.Space.iconFlushSlotWidth + DS.Space.s2

    private let snapshot: DashboardSnapshot
    private let externalPreparedModel: DashboardPreparedModel?
    private let isLoading: Bool
    private let observabilityRecorder: ObservabilityRecorder?
    private let onOpenPractice: (Skill) -> Void
    private let onOpenPendingReview: (DashboardPendingReviewItem) -> Void
    private let onOpenPendingCaptures: (() -> Void)?
    private let onOpenClips: () -> Void

    @State private var selectedSkill: Skill
    @State private var hasManualSkillSelection = false
    @State private var localPreparedModel: DashboardPreparedModel?
    @State private var showDelayedSkeleton = false
    @Namespace private var skillIndicatorNamespace
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    public init(
        snapshot: DashboardSnapshot,
        preparedModel: DashboardPreparedModel? = nil,
        isLoading: Bool = false,
        observabilityRecorder: ObservabilityRecorder? = nil,
        onOpenPractice: @escaping (Skill) -> Void = { _ in },
        onOpenPendingReview: @escaping (DashboardPendingReviewItem) -> Void = { _ in },
        onOpenPendingCaptures: (() -> Void)? = nil,
        onOpenClips: @escaping () -> Void = {}
    ) {
        self.snapshot = snapshot
        self.externalPreparedModel = preparedModel
        self.isLoading = isLoading
        self.observabilityRecorder = observabilityRecorder
        self.onOpenPractice = onOpenPractice
        self.onOpenPendingReview = onOpenPendingReview
        self.onOpenPendingCaptures = onOpenPendingCaptures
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
                    if isLoading {
                        if showDelayedSkeleton {
                            loadingSkeletonContent(detailWidth: detailWidth, mainColumnWidth: mainColumnWidth)
                                .transition(.opacity)
                        }
                    } else {
                        topMetricRow(detailWidth: detailWidth)
                        HStack(alignment: .top, spacing: DS.Space.s12) {
                            leftPrimaryArea(mainColumnWidth: mainColumnWidth, prepared: prepared)
                                .frame(maxWidth: .infinity, alignment: .topLeading)
                            closedLoopColumn.frame(width: 280, alignment: .topLeading)
                        }
                    }
                }
                .padding(DS.Space.pageInset)
                .frame(maxWidth: .infinity, alignment: .topLeading)
            }
            .overlay(alignment: .top) { DSIndeterminateHairline(isActive: isLoading && showDelayedSkeleton) }
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
            .background(DS.Color.canvas)
            .task(id: isLoading) {
                guard isLoading else {
                    showDelayedSkeleton = false
                    return
                }
                try? await Task.sleep(nanoseconds: 120_000_000)
                guard !Task.isCancelled, isLoading else { return }
                dsWithMotion(reduceMotion: reduceMotion, duration: DS.Motion.reveal) {
                    showDelayedSkeleton = true
                }
            }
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

    private func loadingSkeletonContent(detailWidth: CGFloat, mainColumnWidth: CGFloat) -> some View {
        let diagLayout = mainColumnWidth < 560
            ? AnyLayout(VStackLayout(alignment: .leading, spacing: DS.Space.s12))
            : AnyLayout(HStackLayout(alignment: .top, spacing: DS.Space.s12))
        return VStack(alignment: .leading, spacing: DS.Space.s12) {
            HStack(alignment: .top, spacing: detailWidth >= 900 ? DS.Space.s12 : DS.Space.s6) {
                ForEach(0..<5, id: \.self) { _ in
                    VStack(alignment: .leading, spacing: DS.Space.s2) {
                        DSSkeletonBar(width: 36, height: DS.Space.s4)
                        DSSkeletonBar(width: 56, height: DS.Space.s6)
                        DSSkeletonBar(width: 64, height: DS.Space.s4)
                    }
                }
                Spacer(minLength: DS.Space.s4)
                VStack(alignment: .trailing, spacing: DS.Space.s2) {
                    DSSkeletonBar(width: 36, height: DS.Space.s4)
                    DSSkeletonBar(width: 56, height: DS.Space.s6)
                    DSSkeletonBar(width: 80, height: DS.Space.s4)
                }
            }
            HStack(alignment: .top, spacing: DS.Space.s12) {
                VStack(alignment: .leading, spacing: DS.Space.s12) {
                    VStack(alignment: .leading, spacing: DS.Space.s6) {
                        DSSkeletonBar(width: 140, height: DS.Space.s6)
                        DSSkeletonBar(height: 240, cornerRadius: DS.Radius.r12)
                    }
                    diagLayout {
                        ForEach(0..<2, id: \.self) { _ in
                            VStack(alignment: .leading, spacing: DS.Space.s4) {
                                DSSkeletonBar(width: 96, height: DS.Space.s6)
                                ForEach(0..<4, id: \.self) { _ in
                                    DSSkeletonBar(height: DS.Space.s4)
                                }
                            }
                            .frame(maxWidth: .infinity, alignment: .topLeading)
                        }
                    }
                }
                .frame(maxWidth: .infinity, alignment: .topLeading)
                VStack(alignment: .leading, spacing: DS.Space.s9) {
                    ForEach(0..<3, id: \.self) { idx in
                        VStack(alignment: .leading, spacing: DS.Space.s3) {
                            DSSkeletonBar(width: 112, height: DS.Space.s6)
                            ForEach(0..<(idx == 2 ? 1 : 4), id: \.self) { _ in
                                DSSkeletonBar(height: DS.Space.s6)
                            }
                        }
                    }
                }
                .frame(width: 280, alignment: .topLeading)
            }
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("正在载入总览数据")
    }

    private func topMetricRow(detailWidth: CGFloat) -> some View {
        let overall = snapshot.overallResult.overall.flatMap { $0.isFinite ? $0 : nil }
        let overallTarget = snapshot.config.activeStage == .stage2 ? snapshot.config.stage2Overall : snapshot.config.stage1Overall
        let minTarget = snapshot.config.currentMinTarget
        let overallTargetText = DashboardChartStyle.formatOneDecimal(overallTarget)
        let minTargetText = DashboardChartStyle.formatOneDecimal(minTarget)
        let overallDetail: String = {
            guard let overall else { return "目标 \(overallTargetText)" }
            let delta = overallTarget - overall
            return delta <= 1e-9 ? "已达 \(overallTargetText)" : "差 \(DashboardChartStyle.formatOneDecimal(delta))"
        }()
        let overallHelp: String = {
            let stageLabel = snapshot.config.activeStage == .stage2 ? "第二阶段" : "第一阶段"
            guard let overall else {
                return "\(stageLabel)总分目标 \(overallTargetText)，完成四科测验后自动计算综合均分"
            }
            let delta = overallTarget - overall
            return delta <= 1e-9
                ? "当前总分 \(DashboardChartStyle.formatOneDecimal(overall))，已达\(stageLabel)目标 \(overallTargetText)"
                : "当前总分 \(DashboardChartStyle.formatOneDecimal(overall))，距\(stageLabel)目标 \(overallTargetText) 还差 \(DashboardChartStyle.formatOneDecimal(delta))"
        }()

        return HStack(alignment: .top, spacing: detailWidth >= 900 ? DS.Space.s12 : DS.Space.s6) {
            DSMetricColumn(
                label: "总分", value: Self.formatBand(overall), detail: overallDetail, emphasis: .focal,
                valueTone: overall != nil ? DS.Color.accent : DS.Color.inkSecondary, alignment: .leading
            )
            .fixedSize(horizontal: true, vertical: false)
            .help(overallHelp)

            ForEach(Skill.allCases) { skill in
                let score = snapshot.overallResult.skills[skill].flatMap { $0.isFinite ? $0 : nil }
                let metTarget = score.map { $0 + 1e-9 >= minTarget } ?? false
                let scoreColor: Color = score.map { $0 + 1e-9 >= minTarget ? DS.Color.inkSecondary : DS.Color.ink } ?? DS.Color.inkSecondary
                let detailText: String = {
                    guard let score else { return "底线 \(minTargetText)" }
                    return metTarget ? "已达标" : "差 \(DashboardChartStyle.formatOneDecimal(minTarget - score))"
                }()
                let tooltipText: String = {
                    guard let score else {
                        return "切换至\(skill.displayName)诊断 · 暂无成绩，阶段底线 \(minTargetText)"
                    }
                    let formatted = DashboardChartStyle.formatOneDecimal(score)
                    return metTarget
                        ? "切换至\(skill.displayName)诊断 · 当前 \(formatted) 已达底线 \(minTargetText)"
                        : "切换至\(skill.displayName)诊断 · 当前 \(formatted)，距底线 \(minTargetText) 差 \(DashboardChartStyle.formatOneDecimal(minTarget - score))"
                }()
                SkillMetricSelectorColumn(
                    skill: skill, scoreText: Self.formatBand(score), detailText: detailText,
                    tooltipText: tooltipText, scoreColor: scoreColor,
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
                let dateDetail = days == 0 ? "目标日已到" : snapshot.config.returnDate
                let examHelp = days == 0
                    ? "目标考试日 \(snapshot.config.returnDate) 已到"
                    : "距离目标考试日 \(snapshot.config.returnDate) 还有 \(days) 天"
                DSMetricColumn(
                    label: "考试", value: "\(days) 天", detail: dateDetail,
                    emphasis: .title, valueTone: DS.Color.ink, alignment: .trailing
                )
                .fixedSize(horizontal: true, vertical: false)
                .help(examHelp)
            }
        }
        .animation(DS.Motion.tabIndicatorAnimation(reduceMotion: reduceMotion), value: selectedSkill)
    }

    private func leftPrimaryArea(mainColumnWidth: CGFloat, prepared: DashboardPreparedModel) -> some View {
        let layout = mainColumnWidth < 560
            ? AnyLayout(VStackLayout(alignment: .leading, spacing: DS.Space.s12))
            : AnyLayout(HStackLayout(alignment: .top, spacing: DS.Space.s12))
        return VStack(alignment: .leading, spacing: DS.Space.s12) {
            DashboardTrendChartView(
                prepared: prepared.trend,
                selectedSkill: selectedSkill,
                onStartPractice: { onOpenPractice(selectedSkill) }
            )
            .equatable()
            layout { diagnosticChartPair(prepared: prepared) }
        }
    }

    private func barChart(_ title: String, model: DashboardPreparedBarChart, emptyDetail: String) -> some View {
        DashboardPreparedBarChartView(title: title, model: model, scopeSkill: selectedSkill, emptyDetail: emptyDetail)
            .equatable().frame(maxWidth: .infinity, alignment: .topLeading)
    }

    @ViewBuilder
    private func diagnosticChartPair(prepared: DashboardPreparedModel) -> some View {
        switch selectedSkill {
        case .listening:
            barChart("听力错因", model: prepared.listeningErrors, emptyDetail: "在听力复盘中归因错题后自动统计占比")
            barChart("Part 正确率", model: prepared.listeningParts, emptyDetail: "存入听力练习后按 Part 汇总正确率")
        case .reading:
            barChart("阅读错因", model: prepared.readingErrors, emptyDetail: "在阅读复盘中归因错题后自动统计占比")
            barChart("Passage 正确率", model: prepared.readingPassages, emptyDetail: "存入阅读练习后按篇汇总正确率")
        case .writing:
            barChart("四项小分", model: prepared.writingCriteria, emptyDetail: "完成作文批改后展示四项评分维度均分")
            barChart("题型均分", model: prepared.writingTasks, emptyDetail: "批改 Task 1 / Task 2 后对比两类题型均分")
        case .speaking:
            barChart("四项小分", model: prepared.speakingCriteria, emptyDetail: "完成口语评分后展示四项维度均分")
            barChart("近期口语", model: prepared.recentSpeaking, emptyDetail: "完成口语测评并评分后展示最近 5 次走势")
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
                    VStack(alignment: .leading, spacing: DS.Space.s1) {
                        HStack(spacing: DS.Space.s2) {
                            Reicon(.check, size: .inline, color: DS.Color.accent)
                            Text("全部已验收").font(DS.Font.bodyStrong).foregroundStyle(DS.Color.ink)
                        }
                        Text("所有已刷套题均已完成复盘与验收")
                            .font(DS.Font.body)
                            .foregroundStyle(DS.Color.inkSecondary)
                            .lineSpacing(DS.Font.lineSpacingBodyMultiline)
                    }
                    .padding(.vertical, DS.Space.s1)
                } else {
                    DSEmptyState("暂无待复盘", detail: "在上方任选一科刷题，存入后将自动进入复盘队列", layout: .compact)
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

                if pending.count > 5 {
                    Text("上下滚动查看全部 \(pending.count) 项")
                        .font(DS.Font.bodyTabular)
                        .foregroundStyle(DS.Color.inkSecondary)
                }
            }

            if pendingCaptureCount > 0 {
                PendingCaptureNoticeRow(count: pendingCaptureCount) {
                    if let onOpenPendingCaptures { onOpenPendingCaptures() }
                    else { onOpenPractice(selectedSkill) }
                }
                .equatable()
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
    let detailText: String
    let tooltipText: String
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
                    label: skill.displayName, value: scoreText, detail: detailText,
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
        .help(tooltipText)
        .accessibilityLabel("\(skill.displayName)，\(scoreText)，\(detailText)")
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
        .help("前往雅思真题：\(item.skill.displayName)（\(accessibilityStatus)）")
        .accessibilityLabel("\(item.skill.displayName)，\(accessibilityStatus)")
    }
}

private struct PendingCaptureNoticeRow: View, Equatable {
    let count: Int
    let action: () -> Void
    @State private var isHovered = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    static func == (lhs: PendingCaptureNoticeRow, rhs: PendingCaptureNoticeRow) -> Bool { lhs.count == rhs.count }

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: DS.Radius.r8, style: .continuous)
        DSPressableButton(action: action) { isPressed in
            let engaged = isHovered || isPressed
            let fill = dsInteractiveFill(isDisabled: false, isPressed: isPressed, isActive: false, isHovered: isHovered)
            HStack(alignment: .center, spacing: DS.Space.s2) {
                Circle().fill(DS.Color.accent).frame(width: DS.Space.s2, height: DS.Space.s2)
                Text("另有 \(count) 条待确认抓取")
                    .font(DS.Font.bodyTabular)
                    .foregroundStyle(engaged ? DS.Color.ink : DS.Color.inkSecondary)
                    .lineLimit(1)
                Spacer(minLength: DS.Space.s2)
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
        .padding(.leading, -DS.Space.s3)
        .padding(.trailing, -DashboardView.trailingArrowOverhang)
        .dsTrackHover($isHovered)
        .help("前往刷题页确认并存入待处理的抓取记录")
        .accessibilityLabel("另有 \(count) 条待确认抓取，点击前往刷题页处理")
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

    private var tooltipText: String {
        let base = "前往复盘：\(item.skill.displayName) · \(item.title)"
        switch item.kind {
        case .pendingDrills:
            if item.submittedDrillCount > 0 && (item.passedDrillCount + item.submittedDrillCount) >= item.totalDrillCount {
                return "\(base)（已录完 \(item.submittedDrillCount) 题，待在本地 AI Agent 中复核）"
            }
            if item.submittedDrillCount > 0 {
                return "\(base)（已通过 \(item.passedDrillCount) 题、待复核 \(item.submittedDrillCount) 题，共 \(item.totalDrillCount) 题）"
            }
            return "\(base)（验收进度 \(item.passedDrillCount)/\(item.totalDrillCount) 题）"
        case .pendingGrading:
            return (item.skill == .listening || item.skill == .reading)
                ? "\(base)（有错题或蒙对题待本地 AI Agent 分析诊断）"
                : "\(base)（作答已存入，待本地 AI Agent 批改评分）"
        case .missingDrills:
            return "\(base)（已完成分析，待补充针对性验收题）"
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
        .help(tooltipText)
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

    private var tooltipText: String {
        if clipLoop.totalCount == 0 {
            return "前往词句页面 · 在刷题或复盘中划选单词与句子即可统一收藏"
        }
        return "前往词句页面 · 共 \(clipLoop.totalCount) 条词句，已掌握 \(clipLoop.masteredCount) 条"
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
        .help(tooltipText)
        .accessibilityLabel("词句巩固，\(accessibilityStatus)")
    }
}
