import Charts
import IELTSData
import SwiftUI

// MARK: - Dashboard Numeric & Formatting Helpers

public enum DashboardChartStyle {
    static func safeRoundedInt(_ value: Double, min lower: Int = 0, max upper: Int = 100) -> Int {
        value.isFinite ? Int(min(max(value, Double(lower)), Double(upper)).rounded()) : lower
    }

    static func safeClampedDouble(_ value: Double, min lower: Double, max upper: Double) -> Double {
        value.isFinite ? min(max(value, lower), upper) : lower
    }

    /// Allocation-light 1-decimal formatter matching `String(format: "%.1f", value)` (banker's rounding + FMA half-integer fix).
    public static func formatOneDecimal(_ value: Double) -> String {
        guard value.isFinite else { return "0.0" }
        guard abs(value) < 1e14 else { return String(format: "%.1f", value) }
        let scaled = value * 10.0
        var rounded = scaled.rounded(.toNearestOrEven)
        if abs(scaled - rounded) == 0.5 {
            let err = (-scaled).addingProduct(value, 10.0)
            if err > 0 { rounded = scaled.rounded(.up) } else if err < 0 { rounded = scaled.rounded(.down) }
        }
        let tenths = Int(rounded)
        if tenths < 0 { return "-\((-tenths) / 10).\((-tenths) % 10)" }
        if tenths == 0 && value.sign == .minus { return "-0.0" }
        return "\(tenths / 10).\(tenths % 10)"
    }

    static func safeBarWidth(fraction: Double, containerWidth: CGFloat, minimumBarWidth: CGFloat = 16) -> CGFloat {
        guard fraction.isFinite, containerWidth.isFinite, containerWidth > 0 else { return 0 }
        let clamped = min(max(fraction, 0), 1)
        return clamped > 0 ? min(containerWidth, max(min(minimumBarWidth, containerWidth), containerWidth * CGFloat(clamped))) : 0
    }
}

// MARK: - Precomputed Immutable Dashboard Render Models

public struct DashboardDailyTrendPoint: Identifiable, Equatable, Sendable {
    public let id: String
    public let skill: Skill
    public let date: Date
    public let bandScore: Double
    public let shortDateLabel: String
}

public struct DashboardPreparedTrendData: Equatable, Sendable {
    public let dailyPoints: [DashboardDailyTrendPoint]
    public let pointsBySkill: [Skill: [DashboardDailyTrendPoint]]
    public let mutedPointsBySkill: [Skill: [DashboardDailyTrendPoint]]
    public let singlePointSkills: Set<Skill>
    public let lastPointBySkill: [Skill: DashboardDailyTrendPoint]
    public let xAxisTickDates: [Date]
    public let shortDateByTick: [Date: String]
    public let singleDateDomain: ClosedRange<Date>?
    public let yAxisScale: TrendYAxisScale
    public let clampedTargetBand: Double

    public static let emptyYScale = BandCalculator.trendYAxisScale(for: [])

    public init(trendPoints: [SkillTrendPoint], targetBand: Double) {
        let calendar = Calendar.current
        var grouped: [String: (skill: Skill, date: Date, sum: Double, count: Int)] = [:]
        var dayCache: [String: Date] = [:]
        var dateLabels: [Date: String] = [:]
        for point in trendPoints where point.bandScore.isFinite {
            let day = dayCache[point.practicedDate] ?? {
                let d = calendar.startOfDay(for: point.date)
                dayCache[point.practicedDate] = d
                return d
            }()
            let key = "\(point.skill.rawValue)|\(point.practicedDate)"
            let prev = grouped[key]
            grouped[key] = (point.skill, day, (prev?.sum ?? 0) + min(max(point.bandScore, 0), 9), (prev?.count ?? 0) + 1)
        }
        func shortLabel(for date: Date) -> String {
            if let cached = dateLabels[date] { return cached }
            let c = calendar.dateComponents([.month, .day], from: date)
            let m = max(1, min(99, c.month ?? 1))
            let d = max(1, min(99, c.day ?? 1))
            let label = "\(m < 10 ? "0" : "")\(m)/\(d < 10 ? "0" : "")\(d)"
            dateLabels[date] = label
            return label
        }
        let points = grouped.compactMap { key, e -> DashboardDailyTrendPoint? in
            let avg = e.sum / Double(e.count)
            guard e.count > 0, avg.isFinite else { return nil }
            return .init(id: key, skill: e.skill, date: e.date, bandScore: avg, shortDateLabel: shortLabel(for: e.date))
        }
        .sorted { $0.date != $1.date ? $0.date < $1.date : $0.skill.rawValue < $1.skill.rawValue }
        var bySkill: [Skill: [DashboardDailyTrendPoint]] = [:]
        var lastBySkill: [Skill: DashboardDailyTrendPoint] = [:]
        var mutedBySkill = Dictionary(uniqueKeysWithValues: Skill.allCases.map { ($0, [DashboardDailyTrendPoint]()) })
        var uniqueDates: [Date] = []
        for p in points {
            bySkill[p.skill, default: []].append(p)
            lastBySkill[p.skill] = p
            if uniqueDates.last != p.date { uniqueDates.append(p.date) }
            for skill in Skill.allCases where skill != p.skill { mutedBySkill[skill, default: []].append(p) }
        }
        let tickDates: [Date] = uniqueDates.count <= 5 ? uniqueDates : (0..<5).reduce(into: []) { acc, idx in
            let i = min(max(Int((Double(idx) * Double(uniqueDates.count - 1) / 4.0).rounded()), 0), uniqueDates.count - 1)
            if acc.last != uniqueDates[i] { acc.append(uniqueDates[i]) }
        }
        self.dailyPoints = points
        self.pointsBySkill = bySkill
        self.mutedPointsBySkill = mutedBySkill
        self.singlePointSkills = Set(bySkill.compactMap { $0.value.count == 1 ? $0.key : nil })
        self.lastPointBySkill = lastBySkill
        self.xAxisTickDates = tickDates
        self.shortDateByTick = Dictionary(uniqueKeysWithValues: tickDates.map { ($0, shortLabel(for: $0)) })
        self.singleDateDomain = (uniqueDates.count == 1 ? uniqueDates.first : nil).map { only in
            let lo = calendar.date(byAdding: .day, value: -1, to: only) ?? only.addingTimeInterval(-86_400)
            let hi = calendar.date(byAdding: .day, value: 1, to: only) ?? only.addingTimeInterval(86_400)
            return lo...hi
        }
        self.yAxisScale = BandCalculator.trendYAxisScale(for: points.map(\.bandScore) + (targetBand.isFinite ? [targetBand] : []))
        self.clampedTargetBand = DashboardChartStyle.safeClampedDouble(targetBand, min: 0.0, max: 9.0)
    }

    func activePoints(for skill: Skill) -> [DashboardDailyTrendPoint] { pointsBySkill[skill] ?? [] }
    func mutedPoints(for skill: Skill) -> [DashboardDailyTrendPoint] { mutedPointsBySkill[skill] ?? [] }

    func nearestPoint(to date: Date, preferredSkill: Skill) -> DashboardDailyTrendPoint? {
        let pool = activePoints(for: preferredSkill)
        let candidates = pool.isEmpty ? dailyPoints : pool
        guard !candidates.isEmpty else { return nil }
        if candidates.count == 1 { return candidates[0] }
        let target = date.timeIntervalSinceReferenceDate
        var lo = 0
        var hi = candidates.count
        while lo < hi {
            let mid = lo + (hi - lo) / 2
            if candidates[mid].date.timeIntervalSinceReferenceDate < target { lo = mid + 1 } else { hi = mid }
        }
        if lo == 0 { return candidates[0] }
        if lo >= candidates.count { return candidates[candidates.count - 1] }
        let prev = candidates[lo - 1]
        let next = candidates[lo]
        return abs(next.date.timeIntervalSinceReferenceDate - target)
            < abs(prev.date.timeIntervalSinceReferenceDate - target) ? next : prev
    }
}

public struct DashboardPreparedBarRow: Identifiable, Equatable, Sendable {
    public let id: String
    public let label: String
    public let fraction: Double
    public let valueText: String
    public let isTopItem: Bool
    public let actionKey: String?
}

public struct DashboardPreparedBarChart: Equatable, Sendable {
    public let rows: [DashboardPreparedBarRow]
    public let hasData: Bool
    public let labelWidth: CGFloat
    public let valueWidth: CGFloat

    private static func build(
        _ items: [(id: String, label: String, value: Double?, actionKey: String?)],
        isPercent: Bool, hasData: Bool, labelWidth: CGFloat, valueWidth: CGFloat
    ) -> DashboardPreparedBarChart {
        let maxBound: Double = isPercent ? 100 : 9
        let clamped: [(id: String, raw: Double, safe: Double)] = items.compactMap {
            guard let v = $0.value, v.isFinite else { return nil }
            return ($0.id, v, DashboardChartStyle.safeClampedDouble(v, min: 0, max: maxBound))
        }
        let topId = clamped.max { $0.raw < $1.raw }?.id
        let scaleMax = clamped.map(\.safe).max() ?? 0
        let rows = items.map { item -> DashboardPreparedBarRow in
            let safeVal = item.value.map { DashboardChartStyle.safeClampedDouble($0, min: 0, max: maxBound) } ?? 0
            let text: String = item.value.flatMap { v in
                guard v.isFinite else { return nil }
                return isPercent ? "\(DashboardChartStyle.safeRoundedInt(safeVal))%" : DashboardChartStyle.formatOneDecimal(safeVal)
            } ?? ""
            return .init(
                id: item.id, label: item.label, fraction: scaleMax > 0 ? (safeVal / scaleMax) : 0,
                valueText: text, isTopItem: item.id == topId && safeVal > 0, actionKey: item.actionKey
            )
        }
        return .init(rows: rows, hasData: hasData, labelWidth: labelWidth, valueWidth: valueWidth)
    }

    static func fromErrorStats(skill: Skill, stats: [ErrorTypeStat]) -> DashboardPreparedBarChart {
        let items = stats.prefix(4).map { s -> (String, String, Double?, String?) in
            let label = (skill == .reading ? ReadingErrorType(rawValue: s.errorType)?.shortName : nil)
                ?? (skill == .listening ? ListeningErrorType(rawValue: s.errorType)?.shortName : nil)
                ?? (!s.shortName.isEmpty ? s.shortName : (s.displayName.isEmpty ? s.errorType : s.displayName))
            return (s.id, label, s.percentage, s.errorType)
        }
        return build(items, isPercent: true, hasData: !items.isEmpty, labelWidth: 112, valueWidth: 40)
    }

    static func fromPartAccuracies(_ stats: [PartAccuracyStat]) -> DashboardPreparedBarChart {
        let sorted = stats.sorted { $0.part < $1.part }
        return build(
            sorted.map { ("\($0.id)", $0.label, $0.totalCount > 0 ? Optional($0.accuracyPercent) : nil, nil) },
            isPercent: true, hasData: sorted.contains { $0.totalCount > 0 }, labelWidth: 40, valueWidth: 40
        )
    }

    static func fromCriteria(items: [CriteriaScoreItem], hasData: Bool) -> DashboardPreparedBarChart {
        build(
            items.map { ($0.id, $0.label, $0.score, nil) }, isPercent: false,
            hasData: hasData && !items.isEmpty, labelWidth: 40, valueWidth: 36
        )
    }

    static func fromWritingTasks(_ stats: [WritingTaskAverageStat]) -> DashboardPreparedBarChart {
        let ordered = stats.sorted { $0.taskType != $1.taskType && $0.taskType == .task1 }
        return build(
            ordered.map { ($0.id, $0.label, $0.count > 0 ? $0.averageBand : nil, nil) },
            isPercent: false, hasData: ordered.contains { $0.count > 0 }, labelWidth: 56, valueWidth: 36
        )
    }

    static func fromRecentSpeaking(_ points: [SpeakingScorePoint]) -> DashboardPreparedBarChart {
        let items = points.suffix(5).map { ("\($0.id)", $0.shortDateLabel, Optional($0.bandOverall), nil as String?) }
        return build(items, isPercent: false, hasData: !items.isEmpty, labelWidth: 48, valueWidth: 36)
    }
}

public struct DashboardPreparedModel: Equatable, Sendable {
    public let trend: DashboardPreparedTrendData
    public let listeningErrors: DashboardPreparedBarChart
    public let listeningParts: DashboardPreparedBarChart
    public let readingErrors: DashboardPreparedBarChart
    public let readingPassages: DashboardPreparedBarChart
    public let writingCriteria: DashboardPreparedBarChart
    public let writingTasks: DashboardPreparedBarChart
    public let speakingCriteria: DashboardPreparedBarChart
    public let recentSpeaking: DashboardPreparedBarChart

    public init(snapshot: DashboardSnapshot) {
        let d = snapshot.diagnostics
        self.trend = DashboardPreparedTrendData(trendPoints: snapshot.trendPoints, targetBand: snapshot.config.currentMinTarget)
        self.listeningErrors = .fromErrorStats(skill: .listening, stats: d.listeningErrors)
        self.listeningParts = .fromPartAccuracies(d.listeningParts)
        self.readingErrors = .fromErrorStats(skill: .reading, stats: d.readingErrors)
        self.readingPassages = .fromPartAccuracies(d.readingPassages)
        self.writingCriteria = .fromCriteria(items: d.writingCriteria.items, hasData: d.writingCriteria.hasData)
        self.writingTasks = .fromWritingTasks(d.writingTasks)
        self.speakingCriteria = .fromCriteria(items: d.speakingCriteria.items, hasData: d.speakingCriteria.hasData)
        self.recentSpeaking = .fromRecentSpeaking(d.recentSpeaking)
    }
}

// MARK: - 4-Skill Band Trend Chart (§4.2, Equatable Canvas + Isolated Leaf Scrubbing)

@MainActor
private final class TrendChartHoverState: ObservableObject {
    @Published private(set) var hoveredPoint: DashboardDailyTrendPoint?
    func setHoveredPoint(_ next: DashboardDailyTrendPoint?) { if hoveredPoint != next { hoveredPoint = next } }
}

struct DashboardTrendChartView: View, Equatable {
    let prepared: DashboardPreparedTrendData
    let selectedSkill: Skill
    @State private var hoverBox = ClipUnobservedBox(TrendChartHoverState())

    static func == (lhs: DashboardTrendChartView, rhs: DashboardTrendChartView) -> Bool {
        lhs.prepared == rhs.prepared && lhs.selectedSkill == rhs.selectedSkill
    }

    var body: some View {
        let hoverState = hoverBox.value
        VStack(alignment: .leading, spacing: DS.Space.s6) {
            HStack(alignment: .firstTextBaseline, spacing: DS.Space.s4) {
                Text("趋势").font(DS.Font.title).foregroundStyle(DS.Color.ink)
                Spacer(minLength: DS.Space.s4)
                TrendHoverReadoutLeaf(hoverState: hoverState)
            }
            if prepared.dailyPoints.isEmpty {
                ZStack {
                    Chart { trendTargetRuleMark(band: prepared.clampedTargetBand) }
                        .chartYScale(domain: DashboardPreparedTrendData.emptyYScale.domain)
                        .chartXAxis(.hidden)
                        .trendBandYAxis(ticks: DashboardPreparedTrendData.emptyYScale.ticks, clampedTarget: prepared.clampedTargetBand)
                    DSEmptyState("暂无记录", layout: .compact)
                }
                .frame(height: 240)
            } else {
                DashboardStaticTrendChartCanvas(prepared: prepared, selectedSkill: selectedSkill)
                    .equatable()
                    .chartOverlay { proxy in
                        TrendHoverScrubOverlay(proxy: proxy, prepared: prepared, selectedSkill: selectedSkill, hoverState: hoverState)
                    }
                    .frame(height: 240)
            }
        }
        .onChange(of: selectedSkill) { _, _ in hoverState.setHoveredPoint(nil) }
        .onChange(of: prepared) { _, _ in hoverState.setHoveredPoint(nil) }
    }
}

private struct TrendHoverReadoutLeaf: View {
    @ObservedObject var hoverState: TrendChartHoverState

    var body: some View {
        let text = hoverState.hoveredPoint.map {
            "\($0.shortDateLabel)  \($0.skill.displayName) \(String(format: "%.1f", $0.bandScore))"
        } ?? "00/00  0.0"
        Text(text).font(DS.Font.bodyTabular).foregroundStyle(DS.Color.inkSecondary)
            .intentReveal(isVisible: hoverState.hoveredPoint != nil)
    }
}

private struct TrendHoverDotLeaf: View {
    let proxy: ChartProxy
    let plotOrigin: CGPoint
    @ObservedObject var hoverState: TrendChartHoverState

    var body: some View {
        if let point = hoverState.hoveredPoint,
           let px = proxy.position(forX: point.date), let py = proxy.position(forY: point.bandScore)
        {
            Circle().fill(DS.Color.accent).frame(width: DS.Space.s2, height: DS.Space.s2)
                .position(x: plotOrigin.x + px, y: plotOrigin.y + py).allowsHitTesting(false)
        }
    }
}

private struct TrendHoverScrubOverlay: View {
    let proxy: ChartProxy
    let prepared: DashboardPreparedTrendData
    let selectedSkill: Skill
    let hoverState: TrendChartHoverState

    var body: some View {
        GeometryReader { geo in
            ZStack(alignment: .topLeading) {
                TrendHoverDotLeaf(proxy: proxy, plotOrigin: proxy.plotFrame.map { geo[$0].origin } ?? .zero, hoverState: hoverState)
                Rectangle().fill(.clear).contentShape(Rectangle()).onContinuousHover { phase in
                    switch phase {
                    case .active(let loc):
                        guard let frame = proxy.plotFrame, let date: Date = proxy.value(atX: loc.x - geo[frame].origin.x) else { return }
                        hoverState.setHoveredPoint(prepared.nearestPoint(to: date, preferredSkill: selectedSkill))
                    case .ended:
                        hoverState.setHoveredPoint(nil)
                    }
                }
            }
        }
    }
}

@ChartContentBuilder
private func trendTargetRuleMark(band: Double) -> some ChartContent {
    RuleMark(y: .value("目标", band)).foregroundStyle(DS.Color.hairline).lineStyle(StrokeStyle(lineWidth: 1, dash: [4, 4]))
}

private extension View {
    func trendBandYAxis(ticks: [Double], clampedTarget: Double) -> some View {
        chartYAxis {
            AxisMarks(position: .leading, values: ticks) { value in
                AxisValueLabel {
                    if let tick = value.as(Double.self) {
                        let isTarget = abs(tick - clampedTarget) < 0.001
                        Text(DashboardChartStyle.formatOneDecimal(tick))
                            .font(isTarget ? DS.Font.bodyStrongTabular : DS.Font.bodyTabular)
                            .foregroundStyle(isTarget ? DS.Color.ink : DS.Color.inkSecondary)
                    }
                }
            }
        }
    }
}

private struct DashboardStaticTrendChartCanvas: View, Equatable {
    let prepared: DashboardPreparedTrendData
    let selectedSkill: Skill

    @ChartContentBuilder
    private func seriesMarks(
        points: [DashboardDailyTrendPoint], color: Color, lineWidth: CGFloat, symbolSize: CGFloat
    ) -> some ChartContent {
        ForEach(points) { point in
            LineMark(x: .value("日期", point.date), y: .value("分数", point.bandScore), series: .value("科目", point.skill.rawValue))
                .foregroundStyle(color)
                .interpolationMethod(.monotone)
                .lineStyle(StrokeStyle(lineWidth: lineWidth, lineCap: .round, lineJoin: .round))
            if prepared.singlePointSkills.contains(point.skill) {
                PointMark(x: .value("日期", point.date), y: .value("分数", point.bandScore))
                    .foregroundStyle(color).symbolSize(symbolSize)
            }
        }
    }

    var body: some View {
        let baseChart = Chart {
            trendTargetRuleMark(band: prepared.clampedTargetBand)
            seriesMarks(points: prepared.mutedPoints(for: selectedSkill), color: DS.Color.chartMuted, lineWidth: 1.5, symbolSize: 24)
            seriesMarks(points: prepared.activePoints(for: selectedSkill), color: DS.Color.accent, lineWidth: 2, symbolSize: 36)
            ForEach(Skill.allCases) { skill in
                if let last = prepared.lastPointBySkill[skill] {
                    PointMark(x: .value("日期", last.date), y: .value("分数", last.bandScore))
                        .foregroundStyle(.clear)
                        .annotation(position: .trailing, alignment: .center, spacing: DS.Space.s2) {
                            Text(skill.displayName)
                                .font(skill == selectedSkill ? DS.Font.bodyStrong : DS.Font.body)
                                .foregroundStyle(skill == selectedSkill ? DS.Color.accent : DS.Color.inkSecondary)
                                .fixedSize()
                                .padding(.horizontal, DS.Space.s1)
                                .background(DS.Color.canvas)
                        }
                }
            }
        }
        .chartLegend(.hidden)
        .chartYScale(domain: prepared.yAxisScale.domain)
        .trendBandYAxis(ticks: prepared.yAxisScale.ticks, clampedTarget: prepared.clampedTargetBand)
        .chartXAxis {
            AxisMarks(values: prepared.xAxisTickDates) { value in
                AxisValueLabel(anchor: .top) {
                    if let date = value.as(Date.self), let label = prepared.shortDateByTick[date] {
                        Text(label).font(DS.Font.bodyTabular).foregroundStyle(DS.Color.inkSecondary)
                            .fixedSize().padding(.top, DS.Space.s1)
                    }
                }
            }
        }
        if let domain = prepared.singleDateDomain {
            baseChart.chartXScale(domain: domain, range: .plotDimension(startPadding: 28, endPadding: 52))
        } else {
            baseChart.chartXScale(range: .plotDimension(startPadding: 28, endPadding: 52))
        }
    }
}

// MARK: - Unified Horizontal Diagnostic Bar Row & Renderer (§4.2)

private struct DashboardHorizontalBarRow: View {
    let row: DashboardPreparedBarRow
    let labelWidth: CGFloat
    let valueWidth: CGFloat
    let action: (() -> Void)?
    @State private var isHovered = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        if let action {
            DSPressableButton(action: action) { isPressed in
                let engaged = isHovered || isPressed
                let fill = dsInteractiveFill(isDisabled: false, isPressed: isPressed, isActive: false, isHovered: isHovered)
                rowContent(isEngaged: engaged)
                    .overlay(alignment: .trailing) {
                        Reicon(.chevronRight, size: .chevron, color: engaged ? DS.Color.ink : DS.Color.inkSecondary)
                            .offset(x: DS.Space.s4).intentReveal(isVisible: engaged).allowsHitTesting(false)
                    }
                    .background(
                        RoundedRectangle(cornerRadius: DS.Radius.r8, style: .continuous).fill(fill)
                            .padding(.leading, -DS.Space.s2).padding(.trailing, -DS.Space.s6).padding(.vertical, -DS.Space.s1)
                            .animation(DS.Motion.hoverAnimation(reduceMotion: reduceMotion), value: isHovered)
                    )
                    .contentShape(DSOutsetRoundedRectShape(
                        cornerRadius: DS.Radius.r8, leadingOutset: DS.Space.s2,
                        trailingOutset: DS.Space.s2, verticalOutset: DS.Space.s1
                    ))
            }
            .dsTrackHover($isHovered)
            .accessibilityLabel("\(row.label)，\(row.valueText)")
        } else {
            rowContent(isEngaged: false)
        }
    }

    private func rowContent(isEngaged: Bool) -> some View {
        let textColor = isEngaged ? DS.Color.ink : DS.Color.inkSecondary
        return HStack(alignment: .center, spacing: DS.Space.s3) {
            Text(row.label).font(DS.Font.body).foregroundStyle(textColor).lineLimit(1).frame(width: labelWidth, alignment: .leading)
            GeometryReader { geo in
                let barWidth = DashboardChartStyle.safeBarWidth(fraction: row.fraction, containerWidth: geo.size.width)
                if barWidth > 0 {
                    RoundedRectangle(cornerRadius: DS.Radius.r8, style: .continuous)
                        .fill((row.isTopItem || isEngaged) ? DS.Color.accent : DS.Color.chartMuted)
                        .frame(width: barWidth, height: DS.Space.s4)
                        .animation(reduceMotion ? nil : .easeOut(duration: 0.16), value: row.fraction)
                }
            }
            .frame(height: DS.Space.s4)
            Text(row.valueText).font(DS.Font.bodyTabular).foregroundStyle(textColor).frame(width: valueWidth, alignment: .trailing)
        }
    }
}

struct DashboardPreparedBarChartView: View, Equatable {
    let title: String
    let model: DashboardPreparedBarChart
    let scopeSkill: Skill
    var onSelect: ((String) -> Void)? = nil

    static func == (lhs: DashboardPreparedBarChartView, rhs: DashboardPreparedBarChartView) -> Bool {
        lhs.title == rhs.title && lhs.model == rhs.model && lhs.scopeSkill == rhs.scopeSkill
            && (lhs.onSelect != nil) == (rhs.onSelect != nil)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: DS.Space.s6) {
            Text(title).font(DS.Font.title).foregroundStyle(DS.Color.ink)
            if !model.hasData {
                DSEmptyState("暂无数据", layout: .compact)
            } else {
                VStack(alignment: .leading, spacing: DS.Space.s4) {
                    ForEach(model.rows) { row in
                        let rowAction = onSelect.map { cb in { cb(row.actionKey ?? row.id) } }
                        DashboardHorizontalBarRow(
                            row: row, labelWidth: model.labelWidth, valueWidth: model.valueWidth, action: rowAction
                        )
                    }
                }
            }
        }
    }
}
