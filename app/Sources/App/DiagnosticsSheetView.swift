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

    private struct DiagnosticsSnapshot: Sendable {
        let capturedAt: String
        let sessionId: String
        let appVersion: String
        let buildVersion: String
        let gitSha: String
        let osVersion: String
        let databasePath: String
        let dbInitError: String?
        let dbHealth: DatabaseHealthReport?
        let dbHealthError: String?
        let dbRuntime: DatabaseRuntimeMetrics?
        let queryCacheStats: ObsQueryAndCacheSnapshot
        let livePerf: RuntimePerfSnapshot
        let sloReport: ObsSLOReport?
        let obsSummary: ObsSummaryReport?
        let recorderStats: ObservabilityRecorderStats?
        let recentSpans: [ObsCompletedSpan]
        let recentSlowOps: [ObsCompletedSpan]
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
    @State private var copyFeedbackTask: Task<Void, Never>?

    var body: some View {
        VStack(alignment: .leading, spacing: DS.Space.s4) {
            headerBar
            if isLoading && snapshot == nil {
                DSLoadingState()
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else if let snapshot {
                summaryStrip(snapshot)
                tabBar(snapshot)
                ScrollView(.vertical) {
                    VStack(alignment: .leading, spacing: DS.Space.s6) {
                        if let initErr = snapshot.dbInitError {
                            diagnosticBanner("数据库初始化失败：\(initErr)")
                        } else if let healthErr = snapshot.dbHealthError {
                            diagnosticBanner("健康检查读取失败：\(healthErr)")
                        }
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
        .onDisappear {
            copyFeedbackTask?.cancel()
            copyFeedbackTask = nil
        }
    }

    private var headerBar: some View {
        HStack(alignment: .center, spacing: DS.Space.s3) {
            VStack(alignment: .leading, spacing: DS.Space.s1) {
                HStack(alignment: .center, spacing: DS.Space.s2) {
                    Text("诊断信息")
                        .font(DS.Font.title)
                        .foregroundStyle(DS.Color.ink)
                    if let overall = snapshot?.sloReport?.overall_status {
                        statusBadge(overall)
                    }
                }
                if let snapshot {
                    Text("本地只读观测快照 · \(Self.shortTimestamp(snapshot.capturedAt)) · 零云端上传")
                        .font(DS.Font.bodyTabular)
                        .foregroundStyle(DS.Color.inkSecondary)
                } else {
                    Text("正在采集本地 SQLite、SLO 预算与运行指标…")
                        .font(DS.Font.body)
                        .foregroundStyle(DS.Color.inkSecondary)
                }
            }
            Spacer(minLength: DS.Space.s4)
            DSTextButton(
                isLoading ? "刷新中…" : "刷新",
                icon: .rotateRight,
                muted: true,
                isDisabled: isLoading,
                tooltip: "重新采集实时内存、数据库健康与 SLO 指标"
            ) {
                Task { await reloadDiagnostics() }
            }
        }
    }

    private func summaryStrip(_ snap: DiagnosticsSnapshot) -> some View {
        let sloText: String = if let slo = snap.sloReport {
            "\(slo.healthy_count)/\(slo.checks.count) 达标"
        } else {
            "未评估"
        }
        let sloAccent = snap.sloReport?.overall_status == .healthy
        let memText = Self.formatBytes(Int64(snap.livePerf.phys_footprint_bytes))
        let walText = snap.dbHealth.map { Self.formatBytes($0.wal_file_bytes) } ?? "—"
        let queueText: String = if let st = snap.recorderStats {
            "\(st.buffered_count) 待写 / \(st.total_flushed_count)"
        } else {
            "已静默"
        }

        return HStack(spacing: DS.Space.s3) {
            metricTile(title: "SLO 预算", value: sloText, subtitle: Self.sloSubtitle(snap.sloReport), accent: sloAccent)
            metricTile(
                title: "实时内存足迹",
                value: memText,
                subtitle: "峰值 \(Self.formatBytes(Int64(snap.livePerf.peak_footprint_bytes))) · \(snap.livePerf.thread_count) 线程"
            )
            metricTile(
                title: "SQLite WAL",
                value: walText,
                subtitle: snap.dbHealth.map { $0.wal_file_bytes <= 2_097_152 ? "≤ 2 MB 健康水位" : "建议触发 checkpoint" } ?? "数据库未就绪"
            )
            metricTile(
                title: "观测队列",
                value: queueText,
                subtitle: snap.recorderStats.map { "溢出 \($0.dropped_overflow_count) · 错误 \(snap.recentErrors.count)" } ?? "批处理或未建库"
            )
        }
    }

    private func metricTile(title: String, value: String, subtitle: String, accent: Bool = false) -> some View {
        VStack(alignment: .leading, spacing: DS.Space.s1) {
            Text(title)
                .font(DS.Font.body)
                .foregroundStyle(DS.Color.inkSecondary)
                .lineLimit(1)
            Text(value)
                .font(DS.Font.titleTabular)
                .foregroundStyle(accent ? DS.Color.accent : DS.Color.ink)
                .lineLimit(1)
            Text(subtitle)
                .font(DS.Font.bodyTabular)
                .foregroundStyle(DS.Color.inkSecondary)
                .lineLimit(1)
                .truncationMode(.tail)
        }
        .padding(DS.Space.s3)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(
            RoundedRectangle(cornerRadius: DS.Radius.r12, style: .continuous)
                .fill(DS.Color.surface)
        )
    }

    private func tabBar(_ snap: DiagnosticsSnapshot) -> some View {
        let shape = RoundedRectangle(cornerRadius: DS.Radius.r8, style: .continuous)
        return HStack(spacing: DS.Space.s1) {
            ForEach(ConsoleTab.allCases) { tab in
                let isSelected = selectedTab == tab
                let isHovered = hoveredTab == tab
                let suffix: String = switch tab {
                case .events where !snap.recentErrors.isEmpty: " (\(snap.recentErrors.count))"
                case .performance where !snap.recentSpans.isEmpty: " (\(snap.recentSpans.count))"
                default: ""
                }
                DSPressableButton(action: {
                    if reduceMotion { selectedTab = tab }
                    else { withAnimation(DS.Motion.tabIndicatorAnimation(reduceMotion: false)) { selectedTab = tab } }
                }) { isPressed in
                    Text("\(tab.title)\(suffix)")
                        .font(isSelected ? DS.Font.bodyStrongTabular : DS.Font.bodyTabular)
                        .foregroundStyle((isSelected || isHovered || isPressed) ? DS.Color.ink : DS.Color.inkSecondary)
                        .lineLimit(1)
                        .padding(.horizontal, DS.Space.s3)
                        .frame(height: DS.Space.buttonHeight)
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
                .onHover { hovering in
                    hoveredTab = hovering ? tab : (hoveredTab == tab ? nil : hoveredTab)
                }
                .accessibilityAddTraits(isSelected ? .isSelected : [])
            }
            Spacer(minLength: DS.Space.s2)
        }
    }

    private func diagnosticBanner(_ message: String) -> some View {
        HStack(alignment: .center, spacing: DS.Space.s3) {
            Reicon(.warning, size: .body, color: DS.Color.ink)
            Text(message)
                .font(DS.Font.body)
                .foregroundStyle(DS.Color.ink)
                .lineLimit(2)
                .frame(maxWidth: .infinity, alignment: .leading)
            DSTextButton("重试", icon: .rotateRight, muted: false) {
                Task { await reloadDiagnostics() }
            }
        }
        .padding(.horizontal, DS.Space.s4)
        .padding(.vertical, DS.Space.s3)
        .background(
            RoundedRectangle(cornerRadius: DS.Radius.r12, style: .continuous)
                .fill(DS.Color.fillHover)
        )
    }

    private func statusBadge(_ status: ObsSLOStatus) -> some View {
        let label: String
        let icon: ReiconName
        let isAccent: Bool
        switch status {
        case .healthy:
            label = "全部达标"
            icon = .tickCircle
            isAccent = true
        case .warning:
            label = "需关注"
            icon = .warning
            isAccent = false
        case .critical:
            label = "超出阈值"
            icon = .warning
            isAccent = false
        case .noData:
            label = "待采集"
            icon = .infoCircle3
            isAccent = false
        }
        return HStack(spacing: DS.Space.s1) {
            Reicon(icon, size: .inline, color: isAccent ? DS.Color.accent : DS.Color.ink)
            Text(label)
                .font(DS.Font.bodyStrong)
                .foregroundStyle(isAccent ? DS.Color.accent : DS.Color.ink)
        }
        .padding(.horizontal, DS.Space.s2)
        .frame(height: DS.Space.s6)
        .background(
            RoundedRectangle(cornerRadius: DS.Radius.r8, style: .continuous)
                .fill(isAccent ? DS.Color.accentTint : DS.Color.fillSelected)
        )
    }

    private func sectionCard<Content: View>(
        title: String,
        subtitle: String? = nil,
        @ViewBuilder content: () -> Content
    ) -> some View {
        VStack(alignment: .leading, spacing: DS.Space.s3) {
            VStack(alignment: .leading, spacing: DS.Space.s1) {
                Text(title)
                    .font(DS.Font.bodyStrong)
                    .foregroundStyle(DS.Color.ink)
                if let subtitle, !subtitle.isEmpty {
                    Text(subtitle)
                        .font(DS.Font.body)
                        .foregroundStyle(DS.Color.inkSecondary)
                }
            }
            VStack(alignment: .leading, spacing: DS.Space.s2) {
                content()
            }
            .padding(DS.Space.s4)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(
                RoundedRectangle(cornerRadius: DS.Radius.r12, style: .continuous)
                    .fill(DS.Color.surface)
            )
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func kvRow(_ label: String, _ value: String, tabular: Bool = false, accent: Bool = false) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: DS.Space.s4) {
            Text(label)
                .font(DS.Font.body)
                .foregroundStyle(DS.Color.inkSecondary)
                .frame(width: 148, alignment: .leading)
            Text(value)
                .font(tabular ? DS.Font.bodyTabular : DS.Font.body)
                .foregroundStyle(accent ? DS.Color.accent : DS.Color.ink)
                .textSelection(.enabled)
                .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    private func emptyNotice(_ text: String) -> some View {
        HStack(spacing: DS.Space.s2) {
            Reicon(.infoCircle3, size: .body, color: DS.Color.inkSecondary)
            Text(text)
                .font(DS.Font.body)
                .foregroundStyle(DS.Color.inkSecondary)
        }
        .padding(.vertical, DS.Space.s1)
    }

    private func sloSection(_ snap: DiagnosticsSnapshot) -> some View {
        sectionCard(
            title: "健康预算（SLO 检查项）",
            subtitle: "对照本地可观测性规范自动评估启动、流畅度、数据库、抓取与队列自健康"
        ) {
            if let slo = snap.sloReport, !slo.checks.isEmpty {
                VStack(alignment: .leading, spacing: DS.Space.s2) {
                    ForEach(Array(slo.checks.enumerated()), id: \.element.id) { idx, check in
                        HStack(alignment: .top, spacing: DS.Space.s3) {
                            Reicon(
                                Self.sloIcon(check.status),
                                size: .body,
                                color: check.status == .healthy ? DS.Color.accent : (check.status == .noData ? DS.Color.inkSecondary : DS.Color.ink)
                            )
                            VStack(alignment: .leading, spacing: DS.Space.s1) {
                                HStack(alignment: .firstTextBaseline, spacing: DS.Space.s2) {
                                    Text(check.title)
                                        .font(DS.Font.bodyStrong)
                                        .foregroundStyle(DS.Color.ink)
                                    Text(Self.sloStatusLabel(check.status))
                                        .font(DS.Font.body)
                                        .foregroundStyle(check.status == .healthy ? DS.Color.accent : DS.Color.inkSecondary)
                                    Spacer(minLength: DS.Space.s2)
                                    Text(check.observed_summary)
                                        .font(DS.Font.bodyTabular)
                                        .foregroundStyle(DS.Color.ink)
                                        .multilineTextAlignment(.trailing)
                                }
                                Text("目标：\(check.target_summary)")
                                    .font(DS.Font.body)
                                    .foregroundStyle(DS.Color.inkSecondary)
                            }
                        }
                        if idx < slo.checks.count - 1 {
                            DS.Color.hairline.frame(height: 1)
                        }
                    }
                }
            } else {
                emptyNotice("数据库未就绪或尚无 SLO 样本，可先正常浏览页面或刷题后再刷新查看。")
            }
        }
    }

    private func liveRuntimeSection(_ snap: DiagnosticsSnapshot) -> some View {
        let perf = snap.livePerf
        let cpuDesc = perf.active_cpu_pct.map { String(format: "%.1f%%", $0) } ?? "首采基准"
        let wakeDesc = perf.idle_wakeups_per_s.map { String(format: "%.1f /s", $0) } ?? "首采基准"
        let webMem = perf.webkit_phys_footprint_bytes.map { Self.formatBytes(Int64($0)) } ?? "0 B（未加载 Web）"
        return sectionCard(
            title: "实时进程资源",
            subtitle: "按需采样的单次快照（无后台空闲轮询定时器）"
        ) {
            kvRow(
                "物理 / 峰值内存",
                "\(Self.formatBytes(Int64(perf.phys_footprint_bytes))) · 峰值 \(Self.formatBytes(Int64(perf.peak_footprint_bytes))) · 压缩 \(Self.formatBytes(Int64(perf.compressed_bytes)))",
                tabular: true
            )
            kvRow("WebKit 子进程", webMem, tabular: true)
            kvRow("活跃 CPU / 线程", "\(cpuDesc) · \(perf.thread_count) 线程 · 空闲唤醒 \(wakeDesc)", tabular: true)
            kvRow(
                "热状态 / 累计写盘",
                "\(perf.thermal_state_label) (档位 \(perf.thermal_state)) · 写盘 \(Self.formatBytes(Int64(max(perf.logical_writes_bytes, perf.diskio_bytes_written))))",
                tabular: true
            )
        }
    }

    private func sessionSection(_ snap: DiagnosticsSnapshot) -> some View {
        sectionCard(title: "应用与会话") {
            kvRow("Session ID", snap.sessionId, tabular: true)
            kvRow("版本 / 构建", "\(snap.appVersion) (\(snap.buildVersion)) · \(snap.gitSha)", tabular: true)
            kvRow(
                "快捷键监听",
                "活跃 \(snap.keyMonitorStats.activeMonitorCount) · 命中 \(snap.keyMonitorStats.handledCount) · 文本放行 \(snap.keyMonitorStats.bypassedTextInputCount)",
                tabular: true
            )
            kvRow(
                "缓存清理注册",
                "\(snap.cacheCounts.purgeHandlers) 项缓存 / \(snap.cacheCounts.mainActorEvictionHandlers) 项视图驱逐",
                tabular: true
            )
            DSTextButton(
                showEnvironmentDetails ? "收起环境详情" : "展开系统与路径详情",
                icon: showEnvironmentDetails ? .chevronDown : .chevronRight,
                muted: true,
                flushRail: .leading
            ) {
                if reduceMotion { showEnvironmentDetails.toggle() }
                else { withAnimation(.easeOut(duration: DS.Motion.reveal)) { showEnvironmentDetails.toggle() } }
            }
            if showEnvironmentDetails {
                kvRow("macOS", snap.osVersion)
                kvRow("数据库路径", snap.databasePath)
            }
        }
    }

    private func latencyBreakdownSection(_ snap: DiagnosticsSnapshot) -> some View {
        let highlights = snap.sloReport?.latency_highlights ?? []
        return sectionCard(
            title: "核心延迟分位数（p50 / p95 / p99）",
            subtitle: "涵盖启动、导航切换、视图渲染、主线程卡顿、数据库查询、抓取流水线与复盘验收"
        ) {
            if highlights.isEmpty {
                emptyNotice("暂无延迟指标样本，交互与刷题后将自动按批次异步汇总。")
            } else {
                VStack(alignment: .leading, spacing: DS.Space.s2) {
                    HStack(spacing: DS.Space.s2) {
                        Text("指标")
                            .font(DS.Font.bodyStrong)
                            .foregroundStyle(DS.Color.inkSecondary)
                            .frame(maxWidth: .infinity, alignment: .leading)
                        Text("样本")
                            .font(DS.Font.bodyStrong)
                            .foregroundStyle(DS.Color.inkSecondary)
                            .frame(width: 48, alignment: .trailing)
                        Text("p50")
                            .font(DS.Font.bodyStrong)
                            .foregroundStyle(DS.Color.inkSecondary)
                            .frame(width: 72, alignment: .trailing)
                        Text("p95")
                            .font(DS.Font.bodyStrong)
                            .foregroundStyle(DS.Color.inkSecondary)
                            .frame(width: 72, alignment: .trailing)
                        Text("p99")
                            .font(DS.Font.bodyStrong)
                            .foregroundStyle(DS.Color.inkSecondary)
                            .frame(width: 72, alignment: .trailing)
                    }
                    DS.Color.hairline.frame(height: 1)
                    ForEach(Array(highlights.enumerated()), id: \.offset) { idx, item in
                        HStack(spacing: DS.Space.s2) {
                            Text("\(item.sample_kind)/\(item.metric_name)")
                                .font(DS.Font.body)
                                .foregroundStyle(DS.Color.ink)
                                .lineLimit(1)
                                .truncationMode(.middle)
                                .frame(maxWidth: .infinity, alignment: .leading)
                            Text("\(item.count)")
                                .font(DS.Font.bodyTabular)
                                .foregroundStyle(DS.Color.inkSecondary)
                                .frame(width: 48, alignment: .trailing)
                            Text(Self.formatMs(item.p50))
                                .font(DS.Font.bodyTabular)
                                .foregroundStyle(DS.Color.ink)
                                .frame(width: 72, alignment: .trailing)
                            Text(Self.formatMs(item.p95))
                                .font(DS.Font.bodyTabular)
                                .foregroundStyle(DS.Color.ink)
                                .frame(width: 72, alignment: .trailing)
                            Text(Self.formatMs(item.p99))
                                .font(DS.Font.bodyStrongTabular)
                                .foregroundStyle(DS.Color.ink)
                                .frame(width: 72, alignment: .trailing)
                        }
                        if idx < highlights.count - 1 {
                            DS.Color.hairline.frame(height: 1)
                        }
                    }
                }
            }
        }
    }

    private func queryCacheSection(_ snap: DiagnosticsSnapshot) -> some View {
        let qc = snap.queryCacheStats
        let persistedRates = snap.sloReport?.cache_hit_rates ?? [:]
        return sectionCard(
            title: "SQLite 运行时与缓存命中率",
            subtitle: "监控慢查询环形缓冲、事务耗时及语句/读缓存命中率"
        ) {
            if let rt = snap.dbRuntime {
                kvRow(
                    "SQLite 引擎计数",
                    "busy 重试 \(rt.busy_retry_count) · 慢查询(≥100ms) \(rt.slow_query_count) · 最慢 \(Self.formatMs(rt.max_query_ms))",
                    tabular: true
                )
            }
            if qc.total_queries > 0 || qc.total_transactions > 0 {
                kvRow(
                    "追踪查询 / 事务",
                    "\(qc.total_queries) 次查询（均 \(Self.formatMs(qc.avg_query_ms))，最慢 \(Self.formatMs(qc.max_query_ms))）· \(qc.total_transactions) 次事务",
                    tabular: true
                )
            }
            if !qc.caches.isEmpty {
                ForEach(qc.caches, id: \.cache_name) { cache in
                    kvRow(
                        "缓存 \(cache.cache_name)",
                        "命中率 \(Self.formatPct(cache.hit_rate))（命中 \(cache.hits) / 未命中 \(cache.misses) / 驱逐 \(cache.evictions)）",
                        tabular: true
                    )
                }
            } else if !persistedRates.isEmpty {
                ForEach(persistedRates.keys.sorted(), id: \.self) { key in
                    kvRow("缓存 \(key)", Self.formatPct(persistedRates[key] ?? 0), tabular: true)
                }
            } else {
                emptyNotice("当前会话暂无缓存命中率采样。")
            }
            if !qc.recent_slow_queries.isEmpty {
                DS.Color.hairline.frame(height: 1)
                Text("近期慢 SQL / 事务（最多 5 条）")
                    .font(DS.Font.bodyStrong)
                    .foregroundStyle(DS.Color.inkSecondary)
                ForEach(Array(qc.recent_slow_queries.prefix(5).enumerated()), id: \.offset) { _, sq in
                    VStack(alignment: .leading, spacing: DS.Space.s1) {
                        HStack(spacing: DS.Space.s2) {
                            Text(Self.shortTimestamp(sq.ts))
                                .font(DS.Font.bodyTabular)
                                .foregroundStyle(DS.Color.inkSecondary)
                            Text(Self.formatMs(sq.duration_ms))
                                .font(DS.Font.bodyStrongTabular)
                                .foregroundStyle(DS.Color.accent)
                            if sq.is_transaction {
                                Text("TX")
                                    .font(DS.Font.bodyStrong)
                                    .foregroundStyle(DS.Color.ink)
                            }
                        }
                        Text(sq.sql_preview)
                            .font(DS.Font.body)
                            .foregroundStyle(DS.Color.ink)
                            .lineLimit(2)
                            .textSelection(.enabled)
                    }
                }
            }
        }
    }

    private func recentSpansSection(_ snap: DiagnosticsSnapshot) -> some View {
        let spans = showOnlySlowSpans ? snap.recentSlowOps : snap.recentSpans
        return sectionCard(
            title: "近期链路追踪（Spans）",
            subtitle: "内存环形缓冲保留最近 64 条完整 Span，点击单条展开 trace_id 与属性明细"
        ) {
            HStack(spacing: DS.Space.s2) {
                DSTextButton(
                    "全部 (\(snap.recentSpans.count))",
                    tabular: true,
                    isActive: !showOnlySlowSpans
                ) {
                    showOnlySlowSpans = false
                }
                DSTextButton(
                    "慢操作/异常 (\(snap.recentSlowOps.count))",
                    tabular: true,
                    isActive: showOnlySlowSpans
                ) {
                    showOnlySlowSpans = true
                }
                Spacer(minLength: DS.Space.s2)
            }
            if spans.isEmpty {
                emptyNotice(showOnlySlowSpans ? "暂无 ≥50ms 或异常状态的慢操作 Span。" : "当前会话尚未记录链路 Span。")
            } else {
                VStack(alignment: .leading, spacing: DS.Space.s2) {
                    ForEach(Array(spans.prefix(20).enumerated()), id: \.element.span_id) { idx, span in
                        let isExpanded = expandedSpanId == span.span_id
                        VStack(alignment: .leading, spacing: DS.Space.s1) {
                            DSPressableButton(action: {
                                expandedSpanId = isExpanded ? nil : span.span_id
                            }) { _ in
                                HStack(alignment: .firstTextBaseline, spacing: DS.Space.s2) {
                                    Reicon(isExpanded ? .chevronDown : .chevronRight, size: .chevron, color: DS.Color.inkSecondary)
                                    Text(span.name)
                                        .font(DS.Font.bodyStrong)
                                        .foregroundStyle(DS.Color.ink)
                                        .lineLimit(1)
                                    Text(span.kind)
                                        .font(DS.Font.body)
                                        .foregroundStyle(DS.Color.inkSecondary)
                                        .lineLimit(1)
                                    Spacer(minLength: DS.Space.s2)
                                    if span.status != ObsSpanStatus.ok.rawValue {
                                        Text(span.status)
                                            .font(DS.Font.bodyStrong)
                                            .foregroundStyle(DS.Color.ink)
                                    }
                                    Text(Self.formatMs(span.duration_ms))
                                        .font(DS.Font.bodyStrongTabular)
                                        .foregroundStyle(span.duration_ms >= 50.0 ? DS.Color.accent : DS.Color.ink)
                                }
                            }
                            if isExpanded {
                                VStack(alignment: .leading, spacing: DS.Space.s1) {
                                    Text("trace=\(span.trace_id) · span=\(span.span_id)\(span.parent_span_id.map { " · parent=\($0)" } ?? "")")
                                        .font(DS.Font.bodyTabular)
                                        .foregroundStyle(DS.Color.inkSecondary)
                                        .textSelection(.enabled)
                                    if let attrs = span.attributes, !attrs.isEmpty {
                                        Text(attrs.keys.sorted().map { "\($0)=\(attrs[$0] ?? "")" }.joined(separator: " · "))
                                            .font(DS.Font.body)
                                            .foregroundStyle(DS.Color.ink)
                                            .textSelection(.enabled)
                                    }
                                }
                                .padding(.leading, DS.Space.s4)
                            }
                        }
                        if idx < min(spans.count, 20) - 1 {
                            DS.Color.hairline.frame(height: 1)
                        }
                    }
                }
            }
        }
    }

    private func databaseHealthSection(_ snap: DiagnosticsSnapshot) -> some View {
        sectionCard(title: "数据库健康与存储占比") {
            kvRow("数据库路径", snap.databasePath)
            if let dbInitError = snap.dbInitError {
                kvRow("初始化状态", "失败：\(dbInitError)")
            } else if let err = snap.dbHealthError {
                kvRow("健康检查失败", err)
            } else if let health = snap.dbHealth {
                let schemaLabel = "\(health.schema_version ?? "unknown") (user_version=\(health.user_version))"
                let checkLabel = health.quick_check_ok && health.foreign_key_violations == 0
                    ? "OK（FK 违规 0）"
                    : "异常（quick_check=\(health.quick_check_ok ? "ok" : "fail"), FK=\(health.foreign_key_violations)）"
                kvRow("Schema / 模式", "\(schemaLabel) · \(health.journal_mode.uppercased())", tabular: true)
                kvRow("完整性校验", checkLabel, tabular: true, accent: health.quick_check_ok && health.foreign_key_violations == 0)
                kvRow(
                    "文件体积",
                    "DB \(Self.formatBytes(health.db_file_bytes)) · WAL \(Self.formatBytes(health.wal_file_bytes)) · SHM \(Self.formatBytes(health.shm_file_bytes))",
                    tabular: true
                )
                kvRow("obs_* 占比", Self.formatObsRatio(tables: health.tables), tabular: true)
                ratioBar(ratio: Self.obsShareRatio(tables: health.tables), caption: "预算上限 40%")
                if !health.tables.isEmpty {
                    DSTextButton(
                        showTableDetails ? "收起各表行数明细" : "展开全部 \(health.tables.count) 张表行数与体积",
                        icon: showTableDetails ? .chevronDown : .chevronRight,
                        muted: true,
                        flushRail: .leading
                    ) {
                        if reduceMotion { showTableDetails.toggle() }
                        else { withAnimation(.easeOut(duration: DS.Motion.reveal)) { showTableDetails.toggle() } }
                    }
                    if showTableDetails {
                        DS.Color.hairline.frame(height: 1)
                        LazyVGrid(
                            columns: [GridItem(.flexible(), spacing: DS.Space.s3), GridItem(.flexible(), spacing: DS.Space.s3)],
                            alignment: .leading, spacing: DS.Space.s1
                        ) {
                            ForEach(health.tables, id: \.name) { table in
                                HStack(spacing: DS.Space.s2) {
                                    Text(table.name)
                                        .font(DS.Font.body)
                                        .foregroundStyle(table.name.hasPrefix("obs_") ? DS.Color.ink : DS.Color.inkSecondary)
                                        .lineLimit(1)
                                        .truncationMode(.tail)
                                    Spacer(minLength: DS.Space.s1)
                                    Text(Self.formatTableStat(table))
                                        .font(DS.Font.bodyTabular)
                                        .foregroundStyle(DS.Color.ink)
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
                let width = max(0, proxy.size.width)
                ZStack(alignment: .leading) {
                    Capsule().fill(DS.Color.chartMuted).frame(height: 4)
                    Capsule().fill(DS.Color.accent).frame(width: width * CGFloat(clamped), height: 4)
                }
            }
            .frame(height: 4)
            HStack {
                Text("观测表占比 \(Self.formatPct(clamped))")
                    .font(DS.Font.bodyTabular)
                    .foregroundStyle(DS.Color.inkSecondary)
                Spacer()
                Text(caption)
                    .font(DS.Font.body)
                    .foregroundStyle(DS.Color.inkSecondary)
            }
        }
        .padding(.top, DS.Space.s1)
    }

    private func observabilitySection(_ snap: DiagnosticsSnapshot) -> some View {
        sectionCard(
            title: "观测队列（ObservabilityRecorder）",
            subtitle: "合并异步批量落盘，队列为空时零后台定时器唤醒"
        ) {
            if let stats = snap.recorderStats {
                kvRow(
                    "待刷盘 / 已刷盘",
                    "\(stats.buffered_count) 待写（峰值 \(stats.peak_buffered_count)）· 累计 \(stats.total_flushed_count) 条（\(stats.flush_count) 次刷盘）",
                    tabular: true
                )
                kvRow(
                    "落盘耗时",
                    "最近 \(Self.formatMs(stats.last_flush_duration_ms)) · 最慢 \(Self.formatMs(stats.max_flush_duration_ms))",
                    tabular: true
                )
                kvRow(
                    "自健康与背压",
                    "溢出丢弃 \(stats.dropped_overflow_count) · 背压 \(stats.backpressure_events_count) · 刷盘失败 \(stats.failed_flush_count) · 过短音频 \(stats.dropped_short_audio_span_count)",
                    tabular: true
                )
                kvRow("延迟刷盘定时器", stats.is_timer_scheduled ? "已挂起（非空队列合并中）" : "空闲（零轮询）")
            } else {
                emptyNotice("录制器未启用（批处理截图模式或数据库未就绪）。")
            }
        }
    }

    private func uxTelemetrySection(_ snap: DiagnosticsSnapshot) -> some View {
        sectionCard(
            title: "交互遥测与抓取幂等摘要",
            subtitle: "本地统计页面停留、闭环转化、乐观更新可靠性与重复抓取抑制率"
        ) {
            if let summary = snap.obsSummary {
                kvRow(
                    "事件与会话",
                    "累计 \(summary.ui_events.total_events) 条事件 · \(summary.ui_events.session_count) 个会话 · \(summary.audio_play_spans.total_spans) 段听力回放",
                    tabular: true
                )
                let cap = summary.capture_runs
                if cap.total_runs > 0 {
                    kvRow(
                        "抓取与去重",
                        "总计 \(cap.total_runs) 次 · 有效成功率 \(Self.formatPct(cap.effective_success_rate)) · 去重率 \(Self.formatPct(cap.dedup_hit_rate)) · 原地升级 \(cap.upgrade_count) 次",
                        tabular: true
                    )
                }
                if let ux = summary.ux_telemetry {
                    if ux.optimistic_total > 0 {
                        kvRow(
                            "乐观更新",
                            "提交 \(ux.optimistic_committed) · 回滚 \(ux.optimistic_rolled_back)（回滚率 \(Self.formatPct(ux.optimistic_rollback_rate))）",
                            tabular: true
                        )
                    }
                    if !ux.funnel_transitions.isEmpty {
                        let topFunnel = ux.funnel_transitions
                            .sorted { ($0.value, $1.key) > ($1.value, $0.key) }
                            .prefix(4)
                            .map { "\($0.key): \($0.value)" }
                            .joined(separator: " · ")
                        kvRow("闭环流转", topFunnel, tabular: true)
                    }
                    if !ux.edge_state_counts.isEmpty {
                        let edgeText = ux.edge_state_counts
                            .sorted { ($0.value, $1.key) > ($1.value, $0.key) }
                            .prefix(4)
                            .map { "\($0.key): \($0.value)" }
                            .joined(separator: " · ")
                        kvRow("边缘状态触达", edgeText, tabular: true)
                    }
                }
            } else {
                emptyNotice("暂无事件与抓取汇总数据。")
            }
        }
    }

    private func recentErrorsSection(_ snap: DiagnosticsSnapshot) -> some View {
        sectionCard(title: "最近错误（最多 20 条）") {
            if snap.recentErrors.isEmpty {
                emptyNotice("暂无近期错误，系统运行平稳。")
            } else {
                VStack(alignment: .leading, spacing: DS.Space.s2) {
                    ForEach(Array(snap.recentErrors.enumerated()), id: \.offset) { idx, err in
                        VStack(alignment: .leading, spacing: DS.Space.s1) {
                            HStack(alignment: .firstTextBaseline, spacing: DS.Space.s2) {
                                Text(Self.shortTimestamp(err.ts))
                                    .font(DS.Font.bodyTabular)
                                    .foregroundStyle(DS.Color.inkSecondary)
                                Text(err.source)
                                    .font(DS.Font.bodyStrong)
                                    .foregroundStyle(DS.Color.ink)
                                if let code = err.code, !code.isEmpty {
                                    Text(code)
                                        .font(DS.Font.bodyTabular)
                                        .foregroundStyle(DS.Color.accent)
                                }
                            }
                            Text(err.message)
                                .font(DS.Font.body)
                                .foregroundStyle(DS.Color.ink)
                                .lineSpacing(DS.Font.lineSpacingBodyMultiline)
                                .textSelection(.enabled)
                        }
                        if idx < snap.recentErrors.count - 1 {
                            DS.Color.hairline.frame(height: 1)
                        }
                    }
                }
            }
        }
    }

    private var footerBar: some View {
        HStack(alignment: .center, spacing: DS.Space.s3) {
            DSTextButton("打开数据目录") { controller.revealDataDirectoryInFinder() }
            Spacer(minLength: DS.Space.s4)
            DSSecondaryButton(didCopySummary ? "已复制摘要" : "复制诊断摘要") {
                copyDiagnosticSummary()
            }
            DSPrimaryButton("关闭") { dismiss() }
                .keyboardShortcut(.cancelAction)
        }
    }

    private func reloadDiagnostics() async {
        isLoading = true
        let build = WorkbenchController.appBuildMetadata()
        let db = controller.databaseManager
        let recorder = controller.observabilityRecorder
        let dbPath = controller.databasePath
        let dbInitErr = controller.dbInitError
        let recentErrors = controller.recentDiagnosticErrors(limit: 20)
        let recentSpans = recorder?.recentSpans(limit: 30) ?? []
        let recentSlowOps = recorder?.recentSlowOperations(limit: 20) ?? []
        let keyStats = WindowKeyDownMonitor.stats()
        let cacheCounts = ViewsMemoryCacheRegistry.shared.registeredHandlerCounts()
        let queryCacheStats = ObsQueryRuntimeTracker.shared.snapshot()

        let recorderStats: ObservabilityRecorderStats? = if let recorder { await recorder.stats() } else { nil }
        let livePerf = await Task.detached(priority: .userInitiated) {
            RuntimePerfSampler.shared.sample(checkpoint: "diagnostics_sheet")
        }.value

        let dbResult: (
            health: DatabaseHealthReport?,
            runtime: DatabaseRuntimeMetrics?,
            slo: ObsSLOReport?,
            summary: ObsSummaryReport?,
            error: String?
        ) = if let db {
            await Task.detached(priority: .userInitiated) {
                do {
                    let health = try db.fetchDatabaseHealth()
                    let slo = try? db.fetchSLOReport()
                    let summary = try? db.fetchObservabilitySummary(topLimit: 8)
                    return (health, db.runtimeMetrics(), slo, summary, nil)
                } catch {
                    return (nil, db.runtimeMetrics(), nil, nil, ObsSanitizer.sanitizeText(error.localizedDescription, maxLength: 256))
                }
            }.value
        } else {
            (nil, nil, nil, nil, nil)
        }

        snapshot = DiagnosticsSnapshot(
            capturedAt: ObsTimestamp.nowISO8601(),
            sessionId: recorder?.sessionId ?? "未启用",
            appVersion: build.appVersion ?? "dev",
            buildVersion: build.buildVersion ?? "0",
            gitSha: build.gitSha ?? "unknown",
            osVersion: build.osVersion,
            databasePath: dbPath,
            dbInitError: dbInitErr,
            dbHealth: dbResult.health,
            dbHealthError: dbResult.error,
            dbRuntime: dbResult.runtime,
            queryCacheStats: queryCacheStats,
            livePerf: livePerf,
            sloReport: dbResult.slo,
            obsSummary: dbResult.summary,
            recorderStats: recorderStats,
            recentSpans: recentSpans,
            recentSlowOps: recentSlowOps,
            recentErrors: recentErrors,
            keyMonitorStats: keyStats,
            cacheCounts: cacheCounts
        )
        isLoading = false
    }

    private func copyDiagnosticSummary() {
        guard let snapshot else { return }
        let text = Self.buildPlainTextSummary(snapshot)
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
        didCopySummary = true
        copyFeedbackTask?.cancel()
        copyFeedbackTask = Task { @MainActor in
            try? await Task.sleep(nanoseconds: 2_000_000_000)
            guard !Task.isCancelled else { return }
            didCopySummary = false
        }
    }

    private static func sloIcon(_ status: ObsSLOStatus) -> ReiconName {
        switch status {
        case .healthy: .tickCircle
        case .warning, .critical: .warning
        case .noData: .infoCircle3
        }
    }

    private static func sloStatusLabel(_ status: ObsSLOStatus) -> String {
        switch status {
        case .healthy: "达标"
        case .warning: "关注"
        case .critical: "告警"
        case .noData: "待采集"
        }
    }

    private static func sloSubtitle(_ slo: ObsSLOReport?) -> String {
        guard let slo else { return "等待数据库就绪" }
        if slo.critical_count > 0 { return "\(slo.critical_count) 项告警 · \(slo.warning_count) 项关注" }
        if slo.warning_count > 0 { return "\(slo.warning_count) 项需关注 · \(slo.no_data_count) 项待采" }
        return "0 告警 · \(slo.no_data_count) 项待采"
    }

    private static func shortTimestamp(_ iso: String) -> String {
        if iso.count >= 19, let tIdx = iso.firstIndex(of: "T") {
            let afterT = iso.index(after: tIdx)
            let timePart = iso[afterT...].prefix(8)
            return "\(iso.prefix(10)) \(timePart)Z"
        }
        return iso
    }

    private static func formatMs(_ ms: Double) -> String {
        if ms >= 1000.0 { return String(format: "%.2fs", ms / 1000.0) }
        return String(format: "%.1fms", ms)
    }

    private static func formatPct(_ ratio: Double) -> String {
        String(format: "%.1f%%", max(0, ratio) * 100.0)
    }

    private static func formatBytes(_ bytes: Int64) -> String {
        let clamped = max(0, bytes)
        if clamped >= 1_048_576 { return String(format: "%.2f MB", Double(clamped) / 1_048_576.0) }
        if clamped >= 1_024 { return String(format: "%.1f KB", Double(clamped) / 1_024.0) }
        return "\(clamped) B"
    }

    private static func obsShareRatio(tables: [DatabaseHealthTableStat]) -> Double {
        let totalBytes = tables.compactMap(\.approx_bytes).reduce(Int64(0), +)
        if totalBytes > 0 {
            let obsBytes = tables.filter { $0.name.hasPrefix("obs_") }.compactMap(\.approx_bytes).reduce(Int64(0), +)
            return Double(obsBytes) / Double(totalBytes)
        }
        let totalRows = tables.reduce(Int64(0)) { $0 + $1.row_count }
        guard totalRows > 0 else { return 0 }
        let obsRows = tables.filter { $0.name.hasPrefix("obs_") }.reduce(Int64(0)) { $0 + $1.row_count }
        return Double(obsRows) / Double(totalRows)
    }

    private static func formatObsRatio(tables: [DatabaseHealthTableStat]) -> String {
        let totalRows = tables.reduce(Int64(0)) { $0 + $1.row_count }
        let obsRows = tables.filter { $0.name.hasPrefix("obs_") }.reduce(Int64(0)) { $0 + $1.row_count }
        let rowPct = totalRows > 0 ? (Double(obsRows) / Double(totalRows) * 100.0) : 0.0
        let totalBytes = tables.compactMap(\.approx_bytes).reduce(Int64(0), +)
        let obsBytes = tables.filter { $0.name.hasPrefix("obs_") }.compactMap(\.approx_bytes).reduce(Int64(0), +)
        if totalBytes > 0 {
            let bytePct = Double(obsBytes) / Double(totalBytes) * 100.0
            return "\(formatBytes(obsBytes)) / \(formatBytes(totalBytes)) (\(String(format: "%.1f", bytePct))%) · 行数 \(obsRows)/\(totalRows) (\(String(format: "%.1f", rowPct))%)"
        }
        return "行数 \(obsRows)/\(totalRows) (\(String(format: "%.1f", rowPct))%)"
    }

    private static func formatTableStat(_ table: DatabaseHealthTableStat) -> String {
        if let bytes = table.approx_bytes {
            return "\(table.row_count) 行 · \(formatBytes(bytes))"
        }
        return "\(table.row_count) 行"
    }

    private static func buildPlainTextSummary(_ snap: DiagnosticsSnapshot) -> String {
        var lines: [String] = [
            "=== IELTS Workbench Diagnostics ===",
            "captured_at: \(snap.capturedAt)",
            "session_id: \(snap.sessionId)",
            "app_version: \(snap.appVersion) (\(snap.buildVersion))",
            "git_sha: \(snap.gitSha)",
            "os_version: \(snap.osVersion)",
            "database_path: \(snap.databasePath)",
            "live_perf: phys=\(formatBytes(Int64(snap.livePerf.phys_footprint_bytes))), peak=\(formatBytes(Int64(snap.livePerf.peak_footprint_bytes))), threads=\(snap.livePerf.thread_count), thermal=\(snap.livePerf.thermal_state_label)",
        ]
        if let err = snap.dbInitError { lines.append("db_init_error: \(ObsSanitizer.sanitizeText(err, maxLength: 256))") }
        if let health = snap.dbHealth {
            lines.append("schema: \(health.schema_version ?? "unknown") (user_version=\(health.user_version), mode=\(health.journal_mode))")
            lines.append("integrity: quick_check_ok=\(health.quick_check_ok), fk_violations=\(health.foreign_key_violations)")
            lines.append("sizes: db=\(formatBytes(health.db_file_bytes)), wal=\(formatBytes(health.wal_file_bytes)), shm=\(formatBytes(health.shm_file_bytes))")
            lines.append("obs_ratio: \(formatObsRatio(tables: health.tables))")
            let tableSummary = health.tables.map { "\($0.name)=\($0.row_count)" }.joined(separator: ", ")
            lines.append("tables: \(tableSummary)")
        } else if let err = snap.dbHealthError {
            lines.append("db_health_error: \(err)")
        }
        if let rt = snap.dbRuntime {
            lines.append("db_runtime: busy_retries=\(rt.busy_retry_count), slow_queries=\(rt.slow_query_count), max_query_ms=\(String(format: "%.1f", rt.max_query_ms))")
        }
        if let slo = snap.sloReport {
            lines.append("slo_overall: \(slo.overall_status.rawValue) (healthy=\(slo.healthy_count), warning=\(slo.warning_count), critical=\(slo.critical_count), no_data=\(slo.no_data_count))")
            for c in slo.checks {
                lines.append("  - [\(c.status.rawValue)] \(c.id): \(c.observed_summary)")
            }
            if !slo.latency_highlights.isEmpty {
                lines.append("latency_highlights:")
                for item in slo.latency_highlights {
                    lines.append("  - \(item.sample_kind)/\(item.metric_name): n=\(item.count) p50=\(formatMs(item.p50)) p95=\(formatMs(item.p95)) p99=\(formatMs(item.p99))")
                }
            }
        }
        if let st = snap.recorderStats {
            lines.append("recorder: buffered=\(st.buffered_count), peak=\(st.peak_buffered_count), total_flushed=\(st.total_flushed_count), flushes=\(st.flush_count), last_flush_ms=\(String(format: "%.1f", st.last_flush_duration_ms)), dropped_overflow=\(st.dropped_overflow_count), backpressure=\(st.backpressure_events_count), failed_flush=\(st.failed_flush_count), dropped_short_audio=\(st.dropped_short_audio_span_count)")
        }
        lines.append("key_monitor: active=\(snap.keyMonitorStats.activeMonitorCount), handled=\(snap.keyMonitorStats.handledCount), bypassed_text=\(snap.keyMonitorStats.bypassedTextInputCount)")
        lines.append("caches: purge_handlers=\(snap.cacheCounts.purgeHandlers), main_evictions=\(snap.cacheCounts.mainActorEvictionHandlers)")
        if !snap.recentSlowOps.isEmpty {
            lines.append("recent_slow_spans (\(snap.recentSlowOps.count)):")
            for sp in snap.recentSlowOps.prefix(10) {
                lines.append("  - \(sp.started_at) \(sp.name) [\(sp.kind)/\(sp.status)] \(formatMs(sp.duration_ms)) trace=\(sp.trace_id)")
            }
        }
        lines.append("recent_errors (\(snap.recentErrors.count)):")
        for err in snap.recentErrors {
            let code = err.code.map { " [\($0)]" } ?? ""
            lines.append("  - \(err.ts) \(err.source)\(code): \(err.message)")
        }
        return lines.joined(separator: "\n")
    }
}
