import AppKit
import Foundation
import IELTSData
import IELTSViews
import SwiftUI

struct DiagnosticsSheetView: View {
    private enum ConsoleTab: String, CaseIterable, Identifiable, Hashable {
        case overview, performance, storage, events
        var id: String { rawValue }
        var title: String {
            switch self {
            case .overview: "概览与 SLO"
            case .performance: "性能与链路"
            case .storage: "存储与队列"
            case .events: "事件与错误"
            }
        }
    }

    private enum DataSourceMode: String, CaseIterable, Hashable {
        case memory, sqlite
    }

    private struct DiagnosticsSnapshot: Sendable {
        let capturedAt, sessionId, appVersion, buildVersion, gitSha, osVersion, databasePath: String
        let dbInitError, dbHealthError: String?
        let dbHealth: DatabaseHealthReport?
        let dbRuntime: DatabaseRuntimeMetrics?
        let queryCacheStats: ObsQueryAndCacheSnapshot
        let livePerf: RuntimePerfSnapshot
        let sloReport: ObsSLOReport?
        let obsSummary: ObsSummaryReport?
        let recorderStats: ObservabilityRecorderStats?
        let recentSpans, recentSlowOps: [ObsCompletedSpan]
        let recentErrors: [ObsRecentErrorEvent]
        let keyMonitorStats: WindowKeyDownMonitorStats
        let cacheCounts: (purgeHandlers: Int, mainActorEvictionHandlers: Int)
    }

    let controller: WorkbenchController

    @Environment(\.dismiss) private var dismiss
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Namespace private var tabNamespace

    @State private var snapshot: DiagnosticsSnapshot?
    @State private var selectedTab: ConsoleTab = .overview
    @State private var hoveredTab: ConsoleTab?
    @State private var isLoading = true
    @State private var didCopySummary = false
    @State private var showEnvironmentDetails = false
    @State private var showTableDetails = false
    @State private var showOnlySlowSpans = false
    @State private var expandedSpanId: String?
    @State private var spanDataSource: DataSourceMode = .memory
    @State private var traceLookupQuery = ""
    @State private var traceTimeline: ObsTraceTimeline?
    @State private var isLoadingTrace = false
    @State private var traceLookupError: String?
    @State private var errorDataSource: DataSourceMode = .memory
    @State private var persistedErrors: [ObsUIEventRecord] = []
    @State private var isLoadingPersistedErrors = false
    @State private var persistedErrorsLoaded = false
    @State private var persistedErrorsError: String?
    @State private var showInputEventsDrawer = false
    @State private var persistedInputEvents: [ObsInputEventRecord] = []
    @State private var isLoadingInputEvents = false
    @State private var inputEventsLoaded = false
    @State private var inputEventsError: String?
    @State private var showAudioEventsDrawer = false
    @State private var persistedAudioEvents: [ObsAudioEventRecord] = []
    @State private var isLoadingAudioEvents = false
    @State private var audioEventsLoaded = false
    @State private var audioEventsError: String?
    @State private var showSpeakingTakesDrawer = false
    @State private var persistedSpeakingTakes: [SpeakingAudioTakeRecord] = []
    @State private var isLoadingSpeakingTakes = false
    @State private var speakingTakesLoaded = false
    @State private var speakingTakesError: String?
    @State private var showFailedCaptureRunsDrawer = false
    @State private var persistedFailedCaptureRuns: [ObsCaptureRunRecord] = []
    @State private var isLoadingFailedCaptureRuns = false
    @State private var failedCaptureRunsLoaded = false
    @State private var failedCaptureRunsError: String?
    @State private var copyFeedbackTask: Task<Void, Never>?

    var body: some View {
        VStack(alignment: .leading, spacing: DS.Space.s4) {
            headerBar
            if isLoading && snapshot == nil {
                DSLoadingState().frame(maxWidth: .infinity, maxHeight: .infinity)
            } else if let snapshot {
                summaryStrip(snapshot)
                tabBar(snapshot)
                ScrollView(.vertical) {
                    VStack(alignment: .leading, spacing: DS.Space.s6) {
                        if let initErr = snapshot.dbInitError { diagnosticBanner("数据库初始化失败：\(initErr)") }
                        else if let healthErr = snapshot.dbHealthError { diagnosticBanner("健康检查读取失败：\(healthErr)") }
                        switch selectedTab {
                        case .overview:
                            sloSection(snapshot)
                            liveRuntimeSection(snapshot)
                            sessionSection(snapshot)
                        case .performance:
                            latencyBreakdownSection(snapshot)
                            queryCacheSection(snapshot)
                            recentSpansSection(snapshot)
                        case .storage:
                            databaseHealthSection(snapshot)
                            observabilitySection(snapshot)
                        case .events:
                            uxTelemetrySection(snapshot)
                            recentErrorsSection(snapshot)
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.trailing, DS.Space.s2)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
            footerBar
        }
        .padding(DS.Space.s6)
        .frame(width: 740, height: 620)
        .background(DS.Color.canvas)
        .clipShape(RoundedRectangle(cornerRadius: DS.Radius.r24, style: .continuous))
        .presentationCornerRadius(DS.Radius.r24)
        .task { await reloadDiagnostics() }
        .onDisappear { copyFeedbackTask?.cancel(); copyFeedbackTask = nil }
    }

    private var headerBar: some View {
        HStack(alignment: .center, spacing: DS.Space.s3) {
            VStack(alignment: .leading, spacing: DS.Space.s1) {
                HStack(alignment: .center, spacing: DS.Space.s2) {
                    Text("诊断信息").font(DS.Font.title).foregroundStyle(DS.Color.ink)
                    if let overall = snapshot?.sloReport?.overall_status { statusBadge(overall) }
                }
                if let snapshot {
                    Text("本地只读观测快照 · \(Self.shortTimestamp(snapshot.capturedAt)) · 零云端上传")
                        .font(DS.Font.bodyTabular).foregroundStyle(DS.Color.inkSecondary)
                } else {
                    Text("正在采集本地 SQLite、SLO 预算与运行指标…")
                        .font(DS.Font.body).foregroundStyle(DS.Color.inkSecondary)
                }
            }
            Spacer(minLength: DS.Space.s4)
            DSTextButton(
                isLoading ? "刷新中…" : "刷新", icon: .rotateRight, muted: true,
                isDisabled: isLoading, tooltip: "重新采集实时内存、数据库健康与 SLO 指标"
            ) {
                controller.recordClick(controlId: "diagnostics.refresh", surface: "diagnostics_sheet", meta: ["tab": selectedTab.rawValue])
                Task { await reloadDiagnostics() }
            }
        }
    }

    private func summaryStrip(_ snap: DiagnosticsSnapshot) -> some View {
        let sloText = snap.sloReport.map { "\($0.healthy_count)/\($0.checks.count) 达标" } ?? "未评估"
        let queueText = snap.recorderStats.map { "\($0.buffered_count) 待写 / \($0.total_flushed_count)" } ?? "已静默"
        return HStack(spacing: DS.Space.s3) {
            metricTile("SLO 预算", sloText, Self.sloSubtitle(snap.sloReport), accent: snap.sloReport?.overall_status == .healthy)
            metricTile("实时内存足迹", Self.formatBytes(Int64(snap.livePerf.phys_footprint_bytes)),
                       "峰值 \(Self.formatBytes(Int64(snap.livePerf.peak_footprint_bytes))) · \(snap.livePerf.thread_count) 线程")
            metricTile("SQLite WAL", snap.dbHealth.map { Self.formatBytes($0.wal_file_bytes) } ?? "—",
                       snap.dbHealth.map { $0.wal_file_bytes <= 2_097_152 ? "≤ 2 MB 健康水位" : "建议触发 checkpoint" } ?? "数据库未就绪")
            metricTile("观测队列", queueText,
                       snap.recorderStats.map { "溢出 \($0.dropped_overflow_count) · 错误 \(snap.recentErrors.count)" } ?? "批处理或未建库")
        }
    }

    private func metricTile(_ title: String, _ value: String, _ subtitle: String, accent: Bool = false) -> some View {
        VStack(alignment: .leading, spacing: DS.Space.s1) {
            Text(title).font(DS.Font.body).foregroundStyle(DS.Color.inkSecondary).lineLimit(1)
            Text(value).font(DS.Font.titleTabular).foregroundStyle(accent ? DS.Color.accent : DS.Color.ink).lineLimit(1)
            Text(subtitle).font(DS.Font.bodyTabular).foregroundStyle(DS.Color.inkSecondary).lineLimit(1).truncationMode(.tail)
        }
        .padding(DS.Space.s3)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(RoundedRectangle(cornerRadius: DS.Radius.r12, style: .continuous).fill(DS.Color.surface))
    }

    private func tabBar(_ snap: DiagnosticsSnapshot) -> some View {
        let shape = RoundedRectangle(cornerRadius: DS.Radius.r8, style: .continuous)
        return HStack(spacing: DS.Space.s1) {
            ForEach(ConsoleTab.allCases) { tab in
                let isSelected = selectedTab == tab, isHovered = hoveredTab == tab
                let suffix: String = switch tab {
                case .events where !snap.recentErrors.isEmpty: " (\(snap.recentErrors.count))"
                case .performance where !snap.recentSpans.isEmpty: " (\(snap.recentSpans.count))"
                default: ""
                }
                DSPressableButton(action: {
                    let prevTab = selectedTab.rawValue
                    controller.recordClick(
                        controlId: "diagnostics.tab.\(tab.rawValue)", surface: "diagnostics_sheet",
                        entityType: "diagnostics_tab", entityId: tab.rawValue,
                        meta: ["from": prevTab, "to": tab.rawValue]
                    )
                    if reduceMotion { selectedTab = tab }
                    else { withAnimation(DS.Motion.tabIndicatorAnimation(reduceMotion: false)) { selectedTab = tab } }
                }) { isPressed in
                    Text("\(tab.title)\(suffix)")
                        .font(isSelected ? DS.Font.bodyStrongTabular : DS.Font.bodyTabular)
                        .foregroundStyle((isSelected || isHovered || isPressed) ? DS.Color.ink : DS.Color.inkSecondary)
                        .lineLimit(1).padding(.horizontal, DS.Space.s3).frame(height: DS.Space.buttonHeight)
                        .background {
                            ZStack {
                                if isSelected {
                                    shape.fill(DS.Color.fillSelected)
                                        .matchedGeometryEffect(id: "diag-tab-pill", in: tabNamespace)
                                        .transition(.identity)
                                } else {
                                    shape.fill(isPressed ? DS.Color.fillPressed : (isHovered ? DS.Color.fillHover : Color.clear))
                                }
                            }
                        }
                        .contentShape(shape)
                }
                .onHover { hoveredTab = $0 ? tab : (hoveredTab == tab ? nil : hoveredTab) }
                .accessibilityAddTraits(isSelected ? .isSelected : [])
            }
            Spacer(minLength: DS.Space.s2)
        }
    }

    private func diagnosticBanner(_ message: String) -> some View {
        HStack(alignment: .center, spacing: DS.Space.s3) {
            Reicon(.warning, size: .body, color: DS.Color.ink)
            Text(message).font(DS.Font.body).foregroundStyle(DS.Color.ink).lineLimit(2).frame(maxWidth: .infinity, alignment: .leading)
            DSTextButton("重试", icon: .rotateRight, muted: false) {
                controller.recordClick(controlId: "diagnostics.retry", surface: "diagnostics_sheet", meta: ["tab": selectedTab.rawValue])
                Task { await reloadDiagnostics() }
            }
        }
        .padding(.horizontal, DS.Space.s4).padding(.vertical, DS.Space.s3)
        .background(RoundedRectangle(cornerRadius: DS.Radius.r12, style: .continuous).fill(DS.Color.fillHover))
    }

    private func statusBadge(_ status: ObsSLOStatus) -> some View {
        let isAccent = status == .healthy
        let label: String = switch status {
        case .healthy: "全部达标"
        case .warning: "需关注"
        case .critical: "超出阈值"
        case .noData: "待采集"
        }
        return HStack(spacing: DS.Space.s1) {
            Reicon(Self.sloIcon(status), size: .inline, color: isAccent ? DS.Color.accent : DS.Color.ink)
            Text(label).font(DS.Font.bodyStrong).foregroundStyle(isAccent ? DS.Color.accent : DS.Color.ink)
        }
        .padding(.horizontal, DS.Space.s2).frame(height: DS.Space.s6)
        .background(RoundedRectangle(cornerRadius: DS.Radius.r8, style: .continuous).fill(isAccent ? DS.Color.accentTint : DS.Color.fillSelected))
    }

    private func sectionCard<Content: View>(title: String, subtitle: String? = nil, @ViewBuilder content: () -> Content) -> some View {
        VStack(alignment: .leading, spacing: DS.Space.s3) {
            VStack(alignment: .leading, spacing: DS.Space.s1) {
                Text(title).font(DS.Font.bodyStrong).foregroundStyle(DS.Color.ink)
                if let subtitle, !subtitle.isEmpty { Text(subtitle).font(DS.Font.body).foregroundStyle(DS.Color.inkSecondary) }
            }
            VStack(alignment: .leading, spacing: DS.Space.s2) { content() }
                .padding(DS.Space.s4)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(RoundedRectangle(cornerRadius: DS.Radius.r12, style: .continuous).fill(DS.Color.surface))
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func kvRow(_ label: String, _ value: String, tabular: Bool = false, accent: Bool = false) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: DS.Space.s4) {
            Text(label).font(DS.Font.body).foregroundStyle(DS.Color.inkSecondary).frame(width: 148, alignment: .leading)
            Text(value).font(tabular ? DS.Font.bodyTabular : DS.Font.body)
                .foregroundStyle(accent ? DS.Color.accent : DS.Color.ink)
                .textSelection(.enabled).frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    private func disclosureToggle(_ title: String, controlId: String, isOpen: Binding<Bool>, onToggle: ((Bool) -> Void)? = nil) -> some View {
        DSTextButton(title, icon: isOpen.wrappedValue ? .chevronDown : .chevronRight, muted: true, flushRail: .leading) {
            let nextOpen = !isOpen.wrappedValue
            controller.recordClick(controlId: controlId, surface: "diagnostics_sheet", meta: ["open": nextOpen ? "1" : "0"])
            if reduceMotion { isOpen.wrappedValue.toggle() }
            else { withAnimation(.easeOut(duration: DS.Motion.reveal)) { isOpen.wrappedValue.toggle() } }
            onToggle?(nextOpen)
        }
    }

    private func tableCell(_ text: String, width: CGFloat, font: Font = DS.Font.bodyTabular, color: Color = DS.Color.ink) -> some View {
        Text(text).font(font).foregroundStyle(color).frame(width: width, alignment: .trailing)
    }

    private func emptyNotice(_ text: String) -> some View {
        HStack(spacing: DS.Space.s2) {
            Reicon(.infoCircle3, size: .body, color: DS.Color.inkSecondary)
            Text(text).font(DS.Font.body).foregroundStyle(DS.Color.inkSecondary)
        }
        .padding(.vertical, DS.Space.s1)
    }

    private func sloSection(_ snap: DiagnosticsSnapshot) -> some View {
        sectionCard(title: "健康预算（SLO 检查项）", subtitle: "对照本地可观测性规范自动评估启动、流畅度、数据库、抓取与队列自健康") {
            if let slo = snap.sloReport, !slo.checks.isEmpty {
                VStack(alignment: .leading, spacing: DS.Space.s2) {
                    ForEach(Array(slo.checks.enumerated()), id: \.element.id) { idx, check in
                        HStack(alignment: .top, spacing: DS.Space.s3) {
                            Reicon(Self.sloIcon(check.status), size: .body,
                                   color: check.status == .healthy ? DS.Color.accent : (check.status == .noData ? DS.Color.inkSecondary : DS.Color.ink))
                            VStack(alignment: .leading, spacing: DS.Space.s1) {
                                HStack(alignment: .firstTextBaseline, spacing: DS.Space.s2) {
                                    Text(check.title).font(DS.Font.bodyStrong).foregroundStyle(DS.Color.ink)
                                    Text(Self.sloStatusLabel(check.status)).font(DS.Font.body)
                                        .foregroundStyle(check.status == .healthy ? DS.Color.accent : DS.Color.inkSecondary)
                                    Spacer(minLength: DS.Space.s2)
                                    Text(check.observed_summary).font(DS.Font.bodyTabular).foregroundStyle(DS.Color.ink).multilineTextAlignment(.trailing)
                                }
                                Text("目标：\(check.target_summary)").font(DS.Font.body).foregroundStyle(DS.Color.inkSecondary)
                            }
                        }
                        if idx < slo.checks.count - 1 { DS.Color.hairline.frame(height: 1) }
                    }
                }
            } else {
                emptyNotice("数据库未就绪或尚无 SLO 样本，可先正常浏览页面或刷题后再刷新查看。")
            }
        }
    }

    private func liveRuntimeSection(_ snap: DiagnosticsSnapshot) -> some View {
        let p = snap.livePerf
        let cpuDesc = p.active_cpu_pct.map { String(format: "%.1f%%", $0) } ?? "首采基准"
        let wakeDesc = p.idle_wakeups_per_s.map { String(format: "%.1f /s", $0) } ?? "首采基准"
        return sectionCard(title: "实时进程资源", subtitle: "按需采样的单次快照（无后台空闲轮询定时器）") {
            kvRow("物理 / 峰值内存", "\(Self.formatBytes(Int64(p.phys_footprint_bytes))) · 峰值 \(Self.formatBytes(Int64(p.peak_footprint_bytes))) · 压缩 \(Self.formatBytes(Int64(p.compressed_bytes)))", tabular: true)
            kvRow("WebKit 子进程", p.webkit_phys_footprint_bytes.map { Self.formatBytes(Int64($0)) } ?? "0 B（未加载 Web）", tabular: true)
            kvRow("活跃 CPU / 线程", "\(cpuDesc) · \(p.thread_count) 线程 · 空闲唤醒 \(wakeDesc)", tabular: true)
            kvRow("热状态 / 累计写盘", "\(p.thermal_state_label) (档位 \(p.thermal_state)) · 写盘 \(Self.formatBytes(Int64(max(p.logical_writes_bytes, p.diskio_bytes_written))))", tabular: true)
        }
    }

    private func sessionSection(_ snap: DiagnosticsSnapshot) -> some View {
        sectionCard(title: "应用与会话") {
            kvRow("Session ID", snap.sessionId, tabular: true)
            kvRow("版本 / 构建", "\(snap.appVersion) (\(snap.buildVersion)) · \(snap.gitSha)", tabular: true)
            kvRow("快捷键监听", "活跃 \(snap.keyMonitorStats.activeMonitorCount) · 命中 \(snap.keyMonitorStats.handledCount) · 文本放行 \(snap.keyMonitorStats.bypassedTextInputCount)", tabular: true)
            kvRow("缓存清理注册", "\(snap.cacheCounts.purgeHandlers) 项缓存 / \(snap.cacheCounts.mainActorEvictionHandlers) 项视图驱逐", tabular: true)
            disclosureToggle(showEnvironmentDetails ? "收起环境详情" : "展开系统与路径详情", controlId: "diagnostics.disclosure.environment", isOpen: $showEnvironmentDetails)
            if showEnvironmentDetails {
                kvRow("macOS", snap.osVersion)
                kvRow("数据库路径", snap.databasePath)
            }
        }
    }

    private func latencyBreakdownSection(_ snap: DiagnosticsSnapshot) -> some View {
        let highlights = snap.sloReport?.latency_highlights ?? []
        return sectionCard(title: "核心延迟分位数（p50 / p95 / p99）", subtitle: "涵盖启动、导航切换、视图渲染、主线程卡顿、数据库查询、抓取流水线与复盘验收") {
            if highlights.isEmpty {
                emptyNotice("暂无延迟指标样本，交互与刷题后将自动按批次异步汇总。")
            } else {
                VStack(alignment: .leading, spacing: DS.Space.s2) {
                    HStack(spacing: DS.Space.s2) {
                        Text("指标").font(DS.Font.bodyStrong).foregroundStyle(DS.Color.inkSecondary).frame(maxWidth: .infinity, alignment: .leading)
                        tableCell("样本", width: 48, font: DS.Font.bodyStrong, color: DS.Color.inkSecondary)
                        tableCell("p50", width: 72, font: DS.Font.bodyStrong, color: DS.Color.inkSecondary)
                        tableCell("p95", width: 72, font: DS.Font.bodyStrong, color: DS.Color.inkSecondary)
                        tableCell("p99", width: 72, font: DS.Font.bodyStrong, color: DS.Color.inkSecondary)
                    }
                    DS.Color.hairline.frame(height: 1)
                    ForEach(Array(highlights.enumerated()), id: \.offset) { idx, item in
                        HStack(spacing: DS.Space.s2) {
                            Text("\(item.sample_kind)/\(item.metric_name)").font(DS.Font.body).foregroundStyle(DS.Color.ink)
                                .lineLimit(1).truncationMode(.middle).frame(maxWidth: .infinity, alignment: .leading)
                            tableCell("\(item.count)", width: 48, color: DS.Color.inkSecondary)
                            tableCell(Self.formatMs(item.p50), width: 72)
                            tableCell(Self.formatMs(item.p95), width: 72)
                            tableCell(Self.formatMs(item.p99), width: 72, font: DS.Font.bodyStrongTabular)
                        }
                        if idx < highlights.count - 1 { DS.Color.hairline.frame(height: 1) }
                    }
                }
            }
        }
    }

    private func queryCacheSection(_ snap: DiagnosticsSnapshot) -> some View {
        let qc = snap.queryCacheStats, persistedRates = snap.sloReport?.cache_hit_rates ?? [:]
        return sectionCard(title: "SQLite 运行时与缓存命中率", subtitle: "监控慢查询环形缓冲、事务耗时及语句/读缓存命中率") {
            if let rt = snap.dbRuntime {
                kvRow("SQLite 引擎计数", "busy 重试 \(rt.busy_retry_count) · 慢查询(≥100ms) \(rt.slow_query_count) · 最慢 \(Self.formatMs(rt.max_query_ms))", tabular: true)
            }
            if qc.total_queries > 0 || qc.total_transactions > 0 {
                kvRow("追踪查询 / 事务", "\(qc.total_queries) 次查询（均 \(Self.formatMs(qc.avg_query_ms))，最慢 \(Self.formatMs(qc.max_query_ms))）· \(qc.total_transactions) 次事务", tabular: true)
            }
            if !qc.caches.isEmpty {
                ForEach(qc.caches, id: \.cache_name) { c in
                    kvRow("缓存 \(c.cache_name)", "命中率 \(Self.formatPct(c.hit_rate))（命中 \(c.hits) / 未命中 \(c.misses) / 驱逐 \(c.evictions)）", tabular: true)
                }
            } else if !persistedRates.isEmpty {
                ForEach(persistedRates.keys.sorted(), id: \.self) { k in kvRow("缓存 \(k)", Self.formatPct(persistedRates[k] ?? 0), tabular: true) }
            } else {
                emptyNotice("当前会话暂无缓存命中率采样。")
            }
            if !qc.recent_slow_queries.isEmpty {
                DS.Color.hairline.frame(height: 1)
                Text("近期慢 SQL / 事务（最多 5 条）").font(DS.Font.bodyStrong).foregroundStyle(DS.Color.inkSecondary)
                ForEach(Array(qc.recent_slow_queries.prefix(5).enumerated()), id: \.offset) { _, sq in
                    VStack(alignment: .leading, spacing: DS.Space.s1) {
                        HStack(spacing: DS.Space.s2) {
                            Text(Self.shortTimestamp(sq.ts)).font(DS.Font.bodyTabular).foregroundStyle(DS.Color.inkSecondary)
                            Text(Self.formatMs(sq.duration_ms)).font(DS.Font.bodyStrongTabular).foregroundStyle(DS.Color.accent)
                            if sq.is_transaction { Text("TX").font(DS.Font.bodyStrong).foregroundStyle(DS.Color.ink) }
                        }
                        Text(sq.sql_preview).font(DS.Font.body).foregroundStyle(DS.Color.ink).lineLimit(2).textSelection(.enabled)
                    }
                }
            }
        }
    }

    private func recentSpansSection(_ snap: DiagnosticsSnapshot) -> some View {
        let spans = showOnlySlowSpans ? snap.recentSlowOps : snap.recentSpans
        return sectionCard(title: "近期链路追踪（Spans）", subtitle: "支持切换当前会话内存环形缓冲或按 trace_id 查询本地持久化 SQLite 链路（最多 20 条）") {
            HStack(spacing: DS.Space.s2) {
                DSTextButton("当前会话内存 (\(snap.recentSpans.count))", tabular: true, isActive: spanDataSource == .memory) {
                    controller.recordClick(controlId: "diagnostics.spans.source.memory", surface: "diagnostics_sheet")
                    spanDataSource = .memory
                }
                DSTextButton("持久化 trace_id 查询", tabular: true, isActive: spanDataSource == .sqlite) {
                    controller.recordClick(controlId: "diagnostics.spans.source.sqlite", surface: "diagnostics_sheet")
                    spanDataSource = .sqlite
                }
                Spacer(minLength: DS.Space.s2)
            }
            if spanDataSource == .memory {
                HStack(spacing: DS.Space.s2) {
                    DSTextButton("全部 (\(snap.recentSpans.count))", tabular: true, isActive: !showOnlySlowSpans) {
                        controller.recordClick(controlId: "diagnostics.spans.filter.all", surface: "diagnostics_sheet")
                        showOnlySlowSpans = false
                    }
                    DSTextButton("慢操作/异常 (\(snap.recentSlowOps.count))", tabular: true, isActive: showOnlySlowSpans) {
                        controller.recordClick(controlId: "diagnostics.spans.filter.slow", surface: "diagnostics_sheet")
                        showOnlySlowSpans = true
                    }
                    Spacer(minLength: DS.Space.s2)
                }
                if spans.isEmpty {
                    emptyNotice(showOnlySlowSpans ? "暂无 ≥50ms 或异常状态的慢操作 Span。" : "当前会话尚未记录链路 Span，可切换至“持久化 trace_id 查询”检索重启前记录。")
                } else {
                    VStack(alignment: .leading, spacing: DS.Space.s2) {
                        ForEach(Array(spans.prefix(20).enumerated()), id: \.element.span_id) { idx, span in
                            let isExpanded = expandedSpanId == span.span_id
                            VStack(alignment: .leading, spacing: DS.Space.s1) {
                                DSPressableButton(action: {
                                    let nextExpanded = !isExpanded
                                    controller.recordClick(
                                        controlId: "diagnostics.spans.expand", surface: "diagnostics_sheet",
                                        entityType: "span", entityId: span.span_id,
                                        meta: ["expanded": nextExpanded ? "1" : "0", "span_name": span.name]
                                    )
                                    expandedSpanId = nextExpanded ? span.span_id : nil
                                }) { _ in
                                    HStack(alignment: .firstTextBaseline, spacing: DS.Space.s2) {
                                        Reicon(isExpanded ? .chevronDown : .chevronRight, size: .chevron, color: DS.Color.inkSecondary)
                                        Text(span.name).font(DS.Font.bodyStrong).foregroundStyle(DS.Color.ink).lineLimit(1)
                                        Text(span.kind).font(DS.Font.body).foregroundStyle(DS.Color.inkSecondary).lineLimit(1)
                                        Spacer(minLength: DS.Space.s2)
                                        if span.status != ObsSpanStatus.ok.rawValue { Text(span.status).font(DS.Font.bodyStrong).foregroundStyle(DS.Color.ink) }
                                        Text(Self.formatMs(span.duration_ms)).font(DS.Font.bodyStrongTabular)
                                            .foregroundStyle(span.duration_ms >= 50.0 ? DS.Color.accent : DS.Color.ink)
                                    }
                                }
                                if isExpanded {
                                    VStack(alignment: .leading, spacing: DS.Space.s1) {
                                        HStack(spacing: DS.Space.s2) {
                                            Text("trace=\(span.trace_id) · span=\(span.span_id)\(span.parent_span_id.map { " · parent=\($0)" } ?? "")")
                                                .font(DS.Font.bodyTabular).foregroundStyle(DS.Color.inkSecondary).textSelection(.enabled)
                                            Spacer(minLength: DS.Space.s2)
                                            DSTextButton("查持久化链路", muted: true) {
                                                openPersistedTrace(span.trace_id)
                                            }
                                        }
                                        if let attrs = span.attributes, !attrs.isEmpty {
                                            Text(attrs.keys.sorted().map { "\($0)=\(attrs[$0] ?? "")" }.joined(separator: " · "))
                                                .font(DS.Font.body).foregroundStyle(DS.Color.ink).textSelection(.enabled)
                                        }
                                    }
                                    .padding(.leading, DS.Space.s4)
                                }
                            }
                            if idx < min(spans.count, 20) - 1 { DS.Color.hairline.frame(height: 1) }
                        }
                    }
                }
            } else {
                persistedTraceLookupContent
            }
        }
    }

    @ViewBuilder
    private var persistedTraceLookupContent: some View {
        HStack(spacing: DS.Space.s2) {
            DSInputField(
                text: $traceLookupQuery,
                placeholder: "输入 trace_id（如 tr_…）后按回车查询 SQLite 链路",
                icon: .searchNormal,
                size: .regular,
                showsClearButton: true,
                onClear: {
                    traceLookupQuery = ""
                    traceTimeline = nil
                    traceLookupError = nil
                },
                onSubmit: { Task { await lookupPersistedTrace() } }
            )
            DSTextButton(isLoadingTrace ? "查询中…" : "查询", icon: .searchNormal, isDisabled: isLoadingTrace) {
                controller.recordClick(controlId: "diagnostics.trace.lookup", surface: "diagnostics_sheet")
                Task { await lookupPersistedTrace() }
            }
        }
        if isLoadingTrace {
            emptyNotice("正在从本地 SQLite 查询 trace_id 时间线…")
        } else if let err = traceLookupError {
            emptyNotice("查询失败：\(err)")
        } else if let timeline = traceTimeline {
            if timeline.entries.isEmpty {
                emptyNotice("未找到 trace_id = \(timeline.trace_id) 对应的持久化记录。")
            } else {
                kvRow("时间线摘要", "共 \(timeline.entry_count) 条 · Span \(timeline.span_count) · 错误 \(timeline.error_count)", tabular: true)
                DS.Color.hairline.frame(height: 1)
                VStack(alignment: .leading, spacing: DS.Space.s2) {
                    ForEach(Array(timeline.entries.prefix(20).enumerated()), id: \.offset) { idx, entry in
                        VStack(alignment: .leading, spacing: DS.Space.s1) {
                            HStack(alignment: .firstTextBaseline, spacing: DS.Space.s2) {
                                Text(Self.shortTimestamp(entry.ts)).font(DS.Font.bodyTabular).foregroundStyle(DS.Color.inkSecondary)
                                Text(entry.source).font(DS.Font.bodyTabular).foregroundStyle(DS.Color.inkSecondary)
                                Text(entry.name).font(DS.Font.bodyStrong).foregroundStyle(DS.Color.ink).lineLimit(1)
                                Spacer(minLength: DS.Space.s2)
                                if let status = entry.status, !status.isEmpty, status != "ok" {
                                    Text(status).font(DS.Font.bodyStrong).foregroundStyle(DS.Color.accent)
                                }
                                if let ms = entry.duration_ms {
                                    Text(Self.formatMs(ms)).font(DS.Font.bodyTabular).foregroundStyle(DS.Color.ink)
                                }
                            }
                            if let meta = entry.meta_json, !meta.isEmpty {
                                Text(ObsSanitizer.sanitizeText(meta, maxLength: 160))
                                    .font(DS.Font.body).foregroundStyle(DS.Color.inkSecondary).lineLimit(2).textSelection(.enabled)
                            }
                        }
                        if idx < min(timeline.entries.count, 20) - 1 { DS.Color.hairline.frame(height: 1) }
                    }
                }
            }
        } else {
            emptyNotice("输入任意历史 trace_id 查询重启前的跨表事件、性能 Span 与抓取记录。")
        }
    }

    private func databaseHealthSection(_ snap: DiagnosticsSnapshot) -> some View {
        sectionCard(title: "数据库健康与存储占比") {
            kvRow("数据库路径", snap.databasePath)
            if let dbInitError = snap.dbInitError { kvRow("初始化状态", "失败：\(dbInitError)") }
            else if let err = snap.dbHealthError { kvRow("健康检查失败", err) }
            else if let h = snap.dbHealth {
                let ok = h.quick_check_ok && h.foreign_key_violations == 0
                let obsInfo = Self.obsTableMetrics(h.tables)
                kvRow("Schema / 模式", "\(h.schema_version ?? "unknown") (user_version=\(h.user_version)) · \(h.journal_mode.uppercased())", tabular: true)
                kvRow("完整性校验", ok ? "OK（FK 违规 0）" : "异常（quick_check=\(h.quick_check_ok ? "ok" : "fail"), FK=\(h.foreign_key_violations)）", tabular: true, accent: ok)
                kvRow("文件体积", "DB \(Self.formatBytes(h.db_file_bytes)) · WAL \(Self.formatBytes(h.wal_file_bytes)) · SHM \(Self.formatBytes(h.shm_file_bytes))", tabular: true)
                kvRow("obs_* 占比", obsInfo.summary, tabular: true)
                kvRow("轨迹 / 性能拆分", obsInfo.breakdown, tabular: true)
                ratioBar(ratio: obsInfo.share, caption: h.no_ttl_enabled ? "无 TTL 全量留存（仅统计参考）" : "已启用自动 TTL 留存策略")
                if !h.tables.isEmpty {
                    disclosureToggle(showTableDetails ? "收起各表行数明细" : "展开全部 \(h.tables.count) 张表行数与体积", controlId: "diagnostics.disclosure.tables", isOpen: $showTableDetails)
                    if showTableDetails {
                        DS.Color.hairline.frame(height: 1)
                        LazyVGrid(columns: [GridItem(.flexible(), spacing: DS.Space.s3), GridItem(.flexible(), spacing: DS.Space.s3)],
                                  alignment: .leading, spacing: DS.Space.s1) {
                            ForEach(h.tables, id: \.name) { table in
                                HStack(spacing: DS.Space.s2) {
                                    Text(table.name).font(DS.Font.body)
                                        .foregroundStyle(table.name.hasPrefix("obs_") ? DS.Color.ink : DS.Color.inkSecondary)
                                        .lineLimit(1).truncationMode(.tail)
                                    Spacer(minLength: DS.Space.s1)
                                    Text(table.approx_bytes.map { "\(table.row_count) 行 · \(Self.formatBytes($0))" } ?? "\(table.row_count) 行")
                                        .font(DS.Font.bodyTabular).foregroundStyle(DS.Color.ink)
                                }
                            }
                        }
                    }
                }
            }
        }
    }

    private func ratioBar(ratio: Double, caption: String) -> some View {
        let clamped = min(max(ratio, 0), 1)
        return VStack(alignment: .leading, spacing: DS.Space.s1) {
            GeometryReader { proxy in
                ZStack(alignment: .leading) {
                    Capsule().fill(DS.Color.chartMuted).frame(height: 4)
                    Capsule().fill(DS.Color.accent).frame(width: max(0, proxy.size.width) * CGFloat(clamped), height: 4)
                }
            }
            .frame(height: 4)
            HStack {
                Text("观测表占比 \(Self.formatPct(clamped))").font(DS.Font.bodyTabular).foregroundStyle(DS.Color.inkSecondary)
                Spacer()
                Text(caption).font(DS.Font.body).foregroundStyle(DS.Color.inkSecondary)
            }
        }
        .padding(.top, DS.Space.s1)
    }

    private func observabilitySection(_ snap: DiagnosticsSnapshot) -> some View {
        sectionCard(title: "观测队列（ObservabilityRecorder）", subtitle: "合并异步批量落盘，队列为空时零后台定时器唤醒") {
            if let st = snap.recorderStats {
                kvRow("待刷盘 / 已刷盘", "\(st.buffered_count) 待写（峰值 \(st.peak_buffered_count)）· 累计 \(st.total_flushed_count) 条（\(st.flush_count) 次刷盘）", tabular: true)
                kvRow("落盘耗时", "最近 \(Self.formatMs(st.last_flush_duration_ms)) · 最慢 \(Self.formatMs(st.max_flush_duration_ms))", tabular: true)
                kvRow("自健康与背压", "溢出丢弃 \(st.dropped_overflow_count) · 背压 \(st.backpressure_events_count) · 刷盘失败 \(st.failed_flush_count) · 过短音频 \(st.dropped_short_audio_span_count)", tabular: true)
                kvRow("延迟刷盘定时器", st.is_timer_scheduled ? "已挂起（非空队列合并中）" : "空闲（零轮询）")
            } else {
                emptyNotice("录制器未启用（批处理截图模式或数据库未就绪）。")
            }
        }
    }

    private func uxTelemetrySection(_ snap: DiagnosticsSnapshot) -> some View {
        sectionCard(title: "交互遥测与抓取幂等摘要", subtitle: "本地统计页面停留、闭环转化、乐观更新可靠性与重复抓取抑制率") {
            if let summary = snap.obsSummary {
                kvRow("事件与会话", "累计 \(summary.ui_events.total_events) 条事件 · \(summary.ui_events.session_count) 个会话 · \(summary.audio_play_spans.total_spans) 段听力回放", tabular: true)
                kvRow("输入 / 音频 / 录音", "输入记录 \(summary.input_events_count) · 音频交互 \(summary.audio_events_count) · 口语历史版本 \(summary.speaking_audio_takes_count)", tabular: true)
                let cap = summary.capture_runs
                if cap.total_runs > 0 {
                    kvRow("抓取与去重", "总计 \(cap.total_runs) 次 · 有效成功率 \(Self.formatPct(cap.effective_success_rate)) · 去重率 \(Self.formatPct(cap.dedup_hit_rate)) · 原地升级 \(cap.upgrade_count) 次", tabular: true)
                }
                if let ux = summary.ux_telemetry {
                    if ux.optimistic_total > 0 {
                        kvRow("乐观更新", "提交 \(ux.optimistic_committed) · 回滚 \(ux.optimistic_rolled_back)（回滚率 \(Self.formatPct(ux.optimistic_rollback_rate))）", tabular: true)
                    }
                    if !ux.funnel_transitions.isEmpty { kvRow("闭环流转", Self.topCountSummary(ux.funnel_transitions), tabular: true) }
                    if !ux.edge_state_counts.isEmpty { kvRow("边缘状态触达", Self.topCountSummary(ux.edge_state_counts), tabular: true) }
                }
                DS.Color.hairline.frame(height: 1)
                v14DrillDownDrawers(summary)
            } else {
                emptyNotice("暂无事件与抓取汇总数据。")
            }
        }
    }

    @ViewBuilder
    private func v14DrillDownDrawers(_ summary: ObsSummaryReport) -> some View {
        disclosureToggle(
            showInputEventsDrawer ? "收起近期输入事件（obs_input_events）" : "展开近期输入事件（\(summary.input_events_count) 条，最多显示 20 条）",
            controlId: "diagnostics.disclosure.input_events", isOpen: $showInputEventsDrawer
        ) { isOpen in
            if isOpen && !inputEventsLoaded { Task { await loadInputEvents() } }
        }
        if showInputEventsDrawer {
            if isLoadingInputEvents {
                emptyNotice("正在从 SQLite 读取输入事件…")
            } else if let err = inputEventsError {
                emptyNotice("读取失败：\(err)")
            } else if persistedInputEvents.isEmpty {
                emptyNotice("暂无持久化输入事件记录。")
            } else {
                VStack(alignment: .leading, spacing: DS.Space.s2) {
                    ForEach(Array(persistedInputEvents.prefix(20).enumerated()), id: \.element.id) { idx, row in
                        VStack(alignment: .leading, spacing: DS.Space.s1) {
                            HStack(alignment: .firstTextBaseline, spacing: DS.Space.s2) {
                                Text(Self.shortTimestamp(row.ts)).font(DS.Font.bodyTabular).foregroundStyle(DS.Color.inkSecondary)
                                Text("\(row.source)/\(row.surface).\(row.field_name)").font(DS.Font.bodyStrong).foregroundStyle(DS.Color.ink).lineLimit(1)
                                Spacer(minLength: DS.Space.s2)
                                Text(row.outcome.isEmpty ? row.action : "\(row.action)·\(row.outcome)").font(DS.Font.bodyTabular).foregroundStyle(DS.Color.inkSecondary)
                            }
                            if !row.content_text.isEmpty {
                                Text(ObsSanitizer.sanitizeText(row.content_text, maxLength: 140))
                                    .font(DS.Font.body).foregroundStyle(DS.Color.inkSecondary).lineLimit(2).textSelection(.enabled)
                            }
                        }
                        if idx < min(persistedInputEvents.count, 20) - 1 { DS.Color.hairline.frame(height: 1) }
                    }
                }
                .padding(.leading, DS.Space.s3)
            }
        }

        disclosureToggle(
            showAudioEventsDrawer ? "收起近期音频交互（obs_audio_events）" : "展开近期音频交互（\(summary.audio_events_count) 条，最多显示 20 条）",
            controlId: "diagnostics.disclosure.audio_events", isOpen: $showAudioEventsDrawer
        ) { isOpen in
            if isOpen && !audioEventsLoaded { Task { await loadAudioEvents() } }
        }
        if showAudioEventsDrawer {
            if isLoadingAudioEvents {
                emptyNotice("正在从 SQLite 读取音频交互…")
            } else if let err = audioEventsError {
                emptyNotice("读取失败：\(err)")
            } else if persistedAudioEvents.isEmpty {
                emptyNotice("暂无持久化音频交互记录。")
            } else {
                VStack(alignment: .leading, spacing: DS.Space.s2) {
                    ForEach(Array(persistedAudioEvents.prefix(20).enumerated()), id: \.element.id) { idx, row in
                        HStack(alignment: .firstTextBaseline, spacing: DS.Space.s2) {
                            Text(Self.shortTimestamp(row.ts)).font(DS.Font.bodyTabular).foregroundStyle(DS.Color.inkSecondary)
                            Text("\(row.skill)/\(row.action)").font(DS.Font.bodyStrong).foregroundStyle(DS.Color.ink).lineLimit(1)
                            if !row.bar_surface.isEmpty {
                                Text(ObsSanitizer.sanitizeText(row.bar_surface, maxLength: 48)).font(DS.Font.body).foregroundStyle(DS.Color.inkSecondary).lineLimit(1)
                            }
                            Spacer(minLength: DS.Space.s2)
                            Text(Self.formatAudioEventDetail(row)).font(DS.Font.bodyTabular).foregroundStyle(DS.Color.ink)
                        }
                        if idx < min(persistedAudioEvents.count, 20) - 1 { DS.Color.hairline.frame(height: 1) }
                    }
                }
                .padding(.leading, DS.Space.s3)
            }
        }

        disclosureToggle(
            showSpeakingTakesDrawer ? "收起口语历史录音（speaking_audio_takes）" : "展开口语历史录音（\(summary.speaking_audio_takes_count) 条，最多显示 20 条）",
            controlId: "diagnostics.disclosure.speaking_takes", isOpen: $showSpeakingTakesDrawer
        ) { isOpen in
            if isOpen && !speakingTakesLoaded { Task { await loadSpeakingTakes() } }
        }
        if showSpeakingTakesDrawer {
            if isLoadingSpeakingTakes {
                emptyNotice("正在从 SQLite 读取口语录音版本…")
            } else if let err = speakingTakesError {
                emptyNotice("读取失败：\(err)")
            } else if persistedSpeakingTakes.isEmpty {
                emptyNotice("暂无口语历史录音记录。")
            } else {
                VStack(alignment: .leading, spacing: DS.Space.s2) {
                    ForEach(Array(persistedSpeakingTakes.prefix(20).enumerated()), id: \.element.id) { idx, row in
                        VStack(alignment: .leading, spacing: DS.Space.s1) {
                            HStack(alignment: .firstTextBaseline, spacing: DS.Space.s2) {
                                Text(row.created_at).font(DS.Font.bodyTabular).foregroundStyle(DS.Color.inkSecondary)
                                Text("S\(row.speaking_session_id)·T\(row.speaking_turn_id) #\(row.take_index)").font(DS.Font.bodyStrongTabular).foregroundStyle(DS.Color.ink)
                                Text(row.source_kind).font(DS.Font.body).foregroundStyle(DS.Color.inkSecondary)
                                Spacer(minLength: DS.Space.s2)
                                Text(row.is_active ? "有效" : "历史").font(DS.Font.bodyStrong).foregroundStyle(row.is_active ? DS.Color.accent : DS.Color.inkSecondary)
                                if let dur = row.duration_sec {
                                    Text(String(format: "%.1fs", dur)).font(DS.Font.bodyTabular).foregroundStyle(DS.Color.ink)
                                }
                            }
                            if !row.transcript.isEmpty {
                                Text(ObsSanitizer.sanitizeText(row.transcript, maxLength: 140))
                                    .font(DS.Font.body).foregroundStyle(DS.Color.inkSecondary).lineLimit(2).textSelection(.enabled)
                            }
                        }
                        if idx < min(persistedSpeakingTakes.count, 20) - 1 { DS.Color.hairline.frame(height: 1) }
                    }
                }
                .padding(.leading, DS.Space.s3)
            }
        }

        disclosureToggle(
            showFailedCaptureRunsDrawer ? "收起失败抓取记录（obs_capture_runs）" : "展开失败抓取记录（\(summary.capture_runs.failure_count) 次，最多显示 20 条）",
            controlId: "diagnostics.disclosure.failed_captures", isOpen: $showFailedCaptureRunsDrawer
        ) { isOpen in
            if isOpen && !failedCaptureRunsLoaded { Task { await loadFailedCaptureRuns() } }
        }
        if showFailedCaptureRunsDrawer {
            if isLoadingFailedCaptureRuns {
                emptyNotice("正在从 SQLite 读取失败抓取记录…")
            } else if let err = failedCaptureRunsError {
                emptyNotice("读取失败：\(err)")
            } else if persistedFailedCaptureRuns.isEmpty {
                emptyNotice("暂无失败抓取记录。")
            } else {
                VStack(alignment: .leading, spacing: DS.Space.s2) {
                    ForEach(Array(persistedFailedCaptureRuns.prefix(20).enumerated()), id: \.element.id) { idx, run in
                        VStack(alignment: .leading, spacing: DS.Space.s1) {
                            HStack(alignment: .firstTextBaseline, spacing: DS.Space.s2) {
                                Text(Self.shortTimestamp(run.ts)).font(DS.Font.bodyTabular).foregroundStyle(DS.Color.inkSecondary)
                                Text(run.outcome).font(DS.Font.bodyStrong).foregroundStyle(DS.Color.accent)
                                Text(run.page_kind).font(DS.Font.body).foregroundStyle(DS.Color.ink)
                                Spacer(minLength: DS.Space.s2)
                                if let code = run.error_code, !code.isEmpty {
                                    Text(ObsSanitizer.sanitizeText(code, maxLength: 64)).font(DS.Font.bodyTabular).foregroundStyle(DS.Color.inkSecondary)
                                }
                            }
                            Text(ObsSanitizer.sanitizeURL(run.source_url))
                                .font(DS.Font.bodyTabular).foregroundStyle(DS.Color.inkSecondary).lineLimit(1).truncationMode(.middle).textSelection(.enabled)
                            if let detail = run.error_detail, !detail.isEmpty {
                                Text(ObsSanitizer.sanitizeText(detail, maxLength: 160))
                                    .font(DS.Font.body).foregroundStyle(DS.Color.ink).lineLimit(2).textSelection(.enabled)
                            }
                        }
                        if idx < min(persistedFailedCaptureRuns.count, 20) - 1 { DS.Color.hairline.frame(height: 1) }
                    }
                }
                .padding(.leading, DS.Space.s3)
            }
        }
    }

    private func recentErrorsSection(_ snap: DiagnosticsSnapshot) -> some View {
        sectionCard(title: "最近错误（最多 20 条）", subtitle: "支持切换当前会话内存环形缓冲或持久化 SQLite（obs_ui_events.ui_error）") {
            HStack(spacing: DS.Space.s2) {
                DSTextButton("当前会话内存 (\(snap.recentErrors.count))", tabular: true, isActive: errorDataSource == .memory) {
                    controller.recordClick(controlId: "diagnostics.errors.source.memory", surface: "diagnostics_sheet")
                    errorDataSource = .memory
                }
                DSTextButton("持久化 SQLite\(persistedErrorsLoaded ? " (\(persistedErrors.count))" : "")", tabular: true, isActive: errorDataSource == .sqlite) {
                    controller.recordClick(controlId: "diagnostics.errors.source.sqlite", surface: "diagnostics_sheet")
                    errorDataSource = .sqlite
                    if !persistedErrorsLoaded { Task { await loadPersistedErrors() } }
                }
                Spacer(minLength: DS.Space.s2)
            }
            if errorDataSource == .memory {
                if snap.recentErrors.isEmpty {
                    emptyNotice("当前会话暂无内存错误；可切换至“持久化 SQLite”查看重启前的历史 ui_error。")
                } else {
                    VStack(alignment: .leading, spacing: DS.Space.s2) {
                        ForEach(Array(snap.recentErrors.enumerated()), id: \.offset) { idx, err in
                            VStack(alignment: .leading, spacing: DS.Space.s1) {
                                HStack(alignment: .firstTextBaseline, spacing: DS.Space.s2) {
                                    Text(Self.shortTimestamp(err.ts)).font(DS.Font.bodyTabular).foregroundStyle(DS.Color.inkSecondary)
                                    Text(err.source).font(DS.Font.bodyStrong).foregroundStyle(DS.Color.ink)
                                    if let code = err.code, !code.isEmpty { Text(code).font(DS.Font.bodyTabular).foregroundStyle(DS.Color.accent) }
                                }
                                Text(err.message).font(DS.Font.body).foregroundStyle(DS.Color.ink)
                                    .lineSpacing(DS.Font.lineSpacingBodyMultiline).textSelection(.enabled)
                            }
                            if idx < snap.recentErrors.count - 1 { DS.Color.hairline.frame(height: 1) }
                        }
                    }
                }
            } else {
                if isLoadingPersistedErrors {
                    emptyNotice("正在从 SQLite 读取持久化 ui_error 记录…")
                } else if let err = persistedErrorsError {
                    emptyNotice("读取持久化错误失败：\(err)")
                } else if persistedErrors.isEmpty {
                    emptyNotice("本地 SQLite 暂无 ui_error 记录，系统运行平稳。")
                } else {
                    VStack(alignment: .leading, spacing: DS.Space.s2) {
                        ForEach(Array(persistedErrors.prefix(20).enumerated()), id: \.element.id) { idx, ev in
                            VStack(alignment: .leading, spacing: DS.Space.s1) {
                                HStack(alignment: .firstTextBaseline, spacing: DS.Space.s2) {
                                    Text(Self.shortTimestamp(ev.ts)).font(DS.Font.bodyTabular).foregroundStyle(DS.Color.inkSecondary)
                                    Text(ev.entity_type ?? ev.source).font(DS.Font.bodyStrong).foregroundStyle(DS.Color.ink)
                                    if let eid = ev.entity_id, !eid.isEmpty {
                                        Text(ObsSanitizer.sanitizeText(eid, maxLength: 64)).font(DS.Font.bodyTabular).foregroundStyle(DS.Color.accent)
                                    }
                                    Spacer(minLength: DS.Space.s2)
                                    if let tid = ev.trace_id, !tid.isEmpty {
                                        DSTextButton("trace:\(tid)", tabular: true, muted: true) {
                                            openPersistedTrace(tid)
                                        }
                                    }
                                }
                                if let meta = ev.meta_json, !meta.isEmpty {
                                    Text(ObsSanitizer.sanitizeText(meta, maxLength: 200))
                                        .font(DS.Font.body).foregroundStyle(DS.Color.ink)
                                        .lineSpacing(DS.Font.lineSpacingBodyMultiline).textSelection(.enabled)
                                }
                            }
                            if idx < min(persistedErrors.count, 20) - 1 { DS.Color.hairline.frame(height: 1) }
                        }
                    }
                }
            }
        }
    }

    private var footerBar: some View {
        HStack(alignment: .center, spacing: DS.Space.s3) {
            DSTextButton("打开数据目录") {
                controller.recordClick(controlId: "diagnostics.open_data_dir", surface: "diagnostics_sheet")
                controller.revealDataDirectoryInFinder()
            }
            Spacer(minLength: DS.Space.s4)
            DSSecondaryButton(didCopySummary ? "已复制摘要" : "复制诊断摘要") {
                controller.recordClick(controlId: "diagnostics.copy_summary", surface: "diagnostics_sheet")
                copyDiagnosticSummary()
            }
            DSPrimaryButton("关闭") {
                controller.recordClick(controlId: "diagnostics.close", surface: "diagnostics_sheet")
                dismiss()
            }.keyboardShortcut(.cancelAction)
        }
    }

    private func reloadDiagnostics() async {
        isLoading = true
        let build = WorkbenchController.appBuildMetadata(), db = controller.databaseManager, recorder = controller.observabilityRecorder
        let dbPath = controller.databasePath, dbInitErr = controller.dbInitError
        let recentErrors = controller.recentDiagnosticErrors(limit: 20)
        let recentSpans = recorder?.recentSpans(limit: 30) ?? [], recentSlowOps = recorder?.recentSlowOperations(limit: 20) ?? []
        let keyStats = WindowKeyDownMonitor.stats(), cacheCounts = ViewsMemoryCacheRegistry.shared.registeredHandlerCounts()
        let queryCacheStats = ObsQueryRuntimeTracker.shared.snapshot()
        let recorderStats: ObservabilityRecorderStats? = if let recorder { await recorder.stats() } else { nil }
        let livePerf = await Task.detached(priority: .userInitiated) { RuntimePerfSampler.shared.sample(checkpoint: "diagnostics_sheet") }.value
        let dbResult: (health: DatabaseHealthReport?, runtime: DatabaseRuntimeMetrics?, slo: ObsSLOReport?, summary: ObsSummaryReport?, error: String?) = if let db {
            await Task.detached(priority: .userInitiated) {
                do {
                    let bundle = try db.fetchDiagnosticsBundle(topLimit: 8)
                    return (bundle.health, db.runtimeMetrics(), bundle.slo, bundle.summary, nil)
                } catch {
                    return (nil, db.runtimeMetrics(), nil, nil, ObsSanitizer.sanitizeText(error.localizedDescription, maxLength: 256))
                }
            }.value
        } else { (nil, nil, nil, nil, nil) }

        snapshot = DiagnosticsSnapshot(
            capturedAt: ObsTimestamp.nowISO8601(), sessionId: recorder?.sessionId ?? "未启用",
            appVersion: build.appVersion ?? "dev", buildVersion: build.buildVersion ?? "0",
            gitSha: build.gitSha ?? "unknown", osVersion: build.osVersion, databasePath: dbPath,
            dbInitError: dbInitErr, dbHealthError: dbResult.error, dbHealth: dbResult.health,
            dbRuntime: dbResult.runtime, queryCacheStats: queryCacheStats, livePerf: livePerf,
            sloReport: dbResult.slo, obsSummary: dbResult.summary, recorderStats: recorderStats,
            recentSpans: recentSpans, recentSlowOps: recentSlowOps, recentErrors: recentErrors,
            keyMonitorStats: keyStats, cacheCounts: cacheCounts
        )
        persistedErrorsLoaded = false
        inputEventsLoaded = false
        audioEventsLoaded = false
        speakingTakesLoaded = false
        failedCaptureRunsLoaded = false
        isLoading = false
        if errorDataSource == .sqlite { await loadPersistedErrors() }
        if showInputEventsDrawer { await loadInputEvents() }
        if showAudioEventsDrawer { await loadAudioEvents() }
        if showSpeakingTakesDrawer { await loadSpeakingTakes() }
        if showFailedCaptureRunsDrawer { await loadFailedCaptureRuns() }
    }

    private func openPersistedTrace(_ traceId: String) {
        traceLookupQuery = traceId
        spanDataSource = .sqlite
        selectedTab = .performance
        Task { await lookupPersistedTrace() }
    }

    private func lookupPersistedTrace() async {
        let trimmed = traceLookupQuery.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            traceTimeline = nil
            traceLookupError = nil
            return
        }
        guard let db = controller.databaseManager else {
            traceLookupError = "数据库未就绪"
            return
        }
        isLoadingTrace = true
        traceLookupError = nil
        let result: (ObsTraceTimeline?, String?) = await Task.detached(priority: .userInitiated) {
            do { return (try db.fetchTraceTimeline(traceID: trimmed, limit: 20), nil) }
            catch { return (nil, ObsSanitizer.sanitizeText(error.localizedDescription, maxLength: 200)) }
        }.value
        traceTimeline = result.0
        traceLookupError = result.1
        isLoadingTrace = false
    }

    private func loadPersistedErrors() async {
        guard let db = controller.databaseManager else {
            persistedErrorsError = "数据库未就绪"
            return
        }
        isLoadingPersistedErrors = true
        persistedErrorsError = nil
        let result: ([ObsUIEventRecord], String?) = await Task.detached(priority: .userInitiated) {
            do { return (try db.fetchObservabilityEvents(eventType: ObsUIEventType.uiError.rawValue, limit: 20), nil) }
            catch { return ([], ObsSanitizer.sanitizeText(error.localizedDescription, maxLength: 200)) }
        }.value
        persistedErrors = result.0
        persistedErrorsError = result.1
        persistedErrorsLoaded = true
        isLoadingPersistedErrors = false
    }

    private func loadInputEvents() async {
        guard let db = controller.databaseManager else { inputEventsError = "数据库未就绪"; return }
        isLoadingInputEvents = true
        inputEventsError = nil
        let result: ([ObsInputEventRecord], String?) = await Task.detached(priority: .userInitiated) {
            do { return (try db.fetchObservabilityInputEvents(limit: 20), nil) }
            catch { return ([], ObsSanitizer.sanitizeText(error.localizedDescription, maxLength: 200)) }
        }.value
        persistedInputEvents = result.0
        inputEventsError = result.1
        inputEventsLoaded = true
        isLoadingInputEvents = false
    }

    private func loadAudioEvents() async {
        guard let db = controller.databaseManager else { audioEventsError = "数据库未就绪"; return }
        isLoadingAudioEvents = true
        audioEventsError = nil
        let result: ([ObsAudioEventRecord], String?) = await Task.detached(priority: .userInitiated) {
            do { return (try db.fetchObservabilityAudioEvents(limit: 20), nil) }
            catch { return ([], ObsSanitizer.sanitizeText(error.localizedDescription, maxLength: 200)) }
        }.value
        persistedAudioEvents = result.0
        audioEventsError = result.1
        audioEventsLoaded = true
        isLoadingAudioEvents = false
    }

    private func loadSpeakingTakes() async {
        guard let db = controller.databaseManager else { speakingTakesError = "数据库未就绪"; return }
        isLoadingSpeakingTakes = true
        speakingTakesError = nil
        let result: ([SpeakingAudioTakeRecord], String?) = await Task.detached(priority: .userInitiated) {
            do { return (try db.fetchSpeakingAudioTakes(limit: 20), nil) }
            catch { return ([], ObsSanitizer.sanitizeText(error.localizedDescription, maxLength: 200)) }
        }.value
        persistedSpeakingTakes = result.0
        speakingTakesError = result.1
        speakingTakesLoaded = true
        isLoadingSpeakingTakes = false
    }

    private func loadFailedCaptureRuns() async {
        guard let db = controller.databaseManager else { failedCaptureRunsError = "数据库未就绪"; return }
        isLoadingFailedCaptureRuns = true
        failedCaptureRunsError = nil
        let result: ([ObsCaptureRunRecord], String?) = await Task.detached(priority: .userInitiated) {
            do {
                let outcomes = [
                    ObsCaptureOutcome.incomplete.rawValue,
                    ObsCaptureOutcome.parseError.rawValue,
                    ObsCaptureOutcome.mediaFailed.rawValue,
                ]
                var merged: [ObsCaptureRunRecord] = []
                for outcome in outcomes {
                    merged.append(contentsOf: try db.fetchObservabilityRuns(outcome: outcome, limit: 20))
                }
                merged.sort { ($0.ts, $0.id) > ($1.ts, $1.id) }
                return (Array(merged.prefix(20)), nil)
            } catch {
                return ([], ObsSanitizer.sanitizeText(error.localizedDescription, maxLength: 200))
            }
        }.value
        persistedFailedCaptureRuns = result.0
        failedCaptureRunsError = result.1
        failedCaptureRunsLoaded = true
        isLoadingFailedCaptureRuns = false
    }

    private func copyDiagnosticSummary() {
        guard let snapshot else { return }
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(Self.buildPlainTextSummary(snapshot), forType: .string)
        didCopySummary = true
        copyFeedbackTask?.cancel()
        copyFeedbackTask = Task { @MainActor in
            try? await Task.sleep(nanoseconds: 2_000_000_000)
            guard !Task.isCancelled else { return }
            didCopySummary = false
        }
    }

    private static func sloIcon(_ status: ObsSLOStatus) -> ReiconName {
        switch status { case .healthy: .tickCircle; case .warning, .critical: .warning; case .noData: .infoCircle3 }
    }
    private static func sloStatusLabel(_ status: ObsSLOStatus) -> String {
        switch status { case .healthy: "达标"; case .warning: "关注"; case .critical: "告警"; case .noData: "待采集" }
    }
    private static func sloSubtitle(_ slo: ObsSLOReport?) -> String {
        guard let slo else { return "等待数据库就绪" }
        if slo.critical_count > 0 { return "\(slo.critical_count) 项告警 · \(slo.warning_count) 项关注" }
        if slo.warning_count > 0 { return "\(slo.warning_count) 项需关注 · \(slo.no_data_count) 项待采" }
        return "0 告警 · \(slo.no_data_count) 项待采"
    }
    private static func topCountSummary(_ dict: [String: Int]) -> String {
        dict.sorted { ($0.value, $1.key) > ($1.value, $0.key) }.prefix(4).map { "\($0.key): \($0.value)" }.joined(separator: " · ")
    }
    private static func shortTimestamp(_ iso: String) -> String {
        guard iso.count >= 19, let tIdx = iso.firstIndex(of: "T") else { return iso }
        return "\(iso.prefix(10)) \(iso[iso.index(after: tIdx)...].prefix(8))Z"
    }
    private static func formatMs(_ ms: Double) -> String { ms >= 1000.0 ? String(format: "%.2fs", ms / 1000.0) : String(format: "%.1fms", ms) }
    private static func formatPct(_ ratio: Double) -> String { String(format: "%.1f%%", max(0, ratio) * 100.0) }
    private static func formatAudioEventDetail(_ row: ObsAudioEventRecord) -> String {
        if let from = row.from_sec, let to = row.to_sec {
            return String(format: "%.1fs → %.1fs", from, to)
        }
        if let fromRate = row.from_rate, let toRate = row.to_rate {
            return String(format: "%.2fx → %.2fx", fromRate, toRate)
        }
        if let delta = row.delta_sec {
            return String(format: "Δ%.1fs", delta)
        }
        return row.trigger.isEmpty ? "—" : ObsSanitizer.sanitizeText(row.trigger, maxLength: 32)
    }

    private static func formatBytes(_ bytes: Int64) -> String {
        let c = max(0, bytes)
        if c >= 1_048_576 { return String(format: "%.2f MB", Double(c) / 1_048_576.0) }
        return c >= 1_024 ? String(format: "%.1f KB", Double(c) / 1_024.0) : "\(c) B"
    }

    private static func obsTableMetrics(_ tables: [DatabaseHealthTableStat]) -> (share: Double, summary: String, breakdown: String) {
        let obsTables = tables.filter { $0.name.hasPrefix("obs_") }
        let trajectoryTables = obsTables.filter { $0.name != "obs_perf_samples" }
        let perfTables = obsTables.filter { $0.name == "obs_perf_samples" }
        let totalRows = tables.reduce(Int64(0)) { $0 + $1.row_count }, obsRows = obsTables.reduce(Int64(0)) { $0 + $1.row_count }
        let trajRows = trajectoryTables.reduce(Int64(0)) { $0 + $1.row_count }
        let perfRows = perfTables.reduce(Int64(0)) { $0 + $1.row_count }
        let rowRatio = totalRows > 0 ? Double(obsRows) / Double(totalRows) : 0
        let totalBytes = tables.compactMap(\.approx_bytes).reduce(Int64(0), +)
        let obsBytes = obsTables.compactMap(\.approx_bytes).reduce(Int64(0), +)
        let trajBytes = trajectoryTables.compactMap(\.approx_bytes).reduce(Int64(0), +)
        let perfBytes = perfTables.compactMap(\.approx_bytes).reduce(Int64(0), +)
        if totalBytes > 0 {
            let byteRatio = Double(obsBytes) / Double(totalBytes)
            return (
                byteRatio,
                "\(formatBytes(obsBytes)) / \(formatBytes(totalBytes)) (\(formatPct(byteRatio))) · 行数 \(obsRows)/\(totalRows) (\(formatPct(rowRatio)))",
                "学习轨迹 \(formatBytes(trajBytes)) (\(trajRows) 行) · 性能样本 \(formatBytes(perfBytes)) (\(perfRows) 行)"
            )
        }
        return (
            rowRatio,
            "行数 \(obsRows)/\(totalRows) (\(formatPct(rowRatio)))",
            "学习轨迹 \(trajRows) 行 · 性能样本 \(perfRows) 行"
        )
    }

    private static func buildPlainTextSummary(_ snap: DiagnosticsSnapshot) -> String {
        var lines = [
            "=== IELTS Workbench Diagnostics ===",
            "captured_at: \(snap.capturedAt)", "session_id: \(snap.sessionId)",
            "app_version: \(snap.appVersion) (\(snap.buildVersion))", "git_sha: \(snap.gitSha)",
            "os_version: \(snap.osVersion)", "database_path: \(snap.databasePath)",
            "live_perf: phys=\(formatBytes(Int64(snap.livePerf.phys_footprint_bytes))), peak=\(formatBytes(Int64(snap.livePerf.peak_footprint_bytes))), threads=\(snap.livePerf.thread_count), thermal=\(snap.livePerf.thermal_state_label)",
        ]
        if let err = snap.dbInitError { lines.append("db_init_error: \(ObsSanitizer.sanitizeText(err, maxLength: 256))") }
        if let h = snap.dbHealth {
            lines.append("schema: \(h.schema_version ?? "unknown") (user_version=\(h.user_version), mode=\(h.journal_mode), no_ttl_enabled=\(h.no_ttl_enabled))")
            lines.append("integrity: quick_check_ok=\(h.quick_check_ok), fk_violations=\(h.foreign_key_violations)")
            lines.append("sizes: db=\(formatBytes(h.db_file_bytes)), wal=\(formatBytes(h.wal_file_bytes)), shm=\(formatBytes(h.shm_file_bytes))")
            lines.append("obs_ratio: \(obsTableMetrics(h.tables).summary)")
            lines.append("tables: \(h.tables.map { "\($0.name)=\($0.row_count)" }.joined(separator: ", "))")
        } else if let err = snap.dbHealthError { lines.append("db_health_error: \(err)") }
        if let rt = snap.dbRuntime {
            lines.append("db_runtime: busy_retries=\(rt.busy_retry_count), slow_queries=\(rt.slow_query_count), max_query_ms=\(String(format: "%.1f", rt.max_query_ms))")
        }
        if let slo = snap.sloReport {
            lines.append("slo_overall: \(slo.overall_status.rawValue) (healthy=\(slo.healthy_count), warning=\(slo.warning_count), critical=\(slo.critical_count), no_data=\(slo.no_data_count))")
            lines.append(contentsOf: slo.checks.map { "  - [\($0.status.rawValue)] \($0.id): \($0.observed_summary)" })
            if !slo.latency_highlights.isEmpty {
                lines.append("latency_highlights:")
                lines.append(contentsOf: slo.latency_highlights.map { "  - \($0.sample_kind)/\($0.metric_name): n=\($0.count) p50=\(formatMs($0.p50)) p95=\(formatMs($0.p95)) p99=\(formatMs($0.p99))" })
            }
        }
        if let st = snap.recorderStats {
            lines.append("recorder: buffered=\(st.buffered_count), peak=\(st.peak_buffered_count), total_flushed=\(st.total_flushed_count), flushes=\(st.flush_count), last_flush_ms=\(String(format: "%.1f", st.last_flush_duration_ms)), dropped_overflow=\(st.dropped_overflow_count), backpressure=\(st.backpressure_events_count), failed_flush=\(st.failed_flush_count), dropped_short_audio=\(st.dropped_short_audio_span_count)")
        }
        lines.append("key_monitor: active=\(snap.keyMonitorStats.activeMonitorCount), handled=\(snap.keyMonitorStats.handledCount), bypassed_text=\(snap.keyMonitorStats.bypassedTextInputCount)")
        lines.append("caches: purge_handlers=\(snap.cacheCounts.purgeHandlers), main_evictions=\(snap.cacheCounts.mainActorEvictionHandlers)")
        if !snap.recentSlowOps.isEmpty {
            lines.append("recent_slow_spans (\(snap.recentSlowOps.count)):")
            lines.append(contentsOf: snap.recentSlowOps.prefix(10).map { "  - \($0.started_at) \($0.name) [\($0.kind)/\($0.status)] \(formatMs($0.duration_ms)) trace=\($0.trace_id)" })
        }
        lines.append("recent_errors (\(snap.recentErrors.count)):")
        lines.append(contentsOf: snap.recentErrors.map { "  - \($0.ts) \($0.source)\($0.code.map { " [\($0)]" } ?? ""): \($0.message)" })
        return lines.joined(separator: "\n")
    }
}
