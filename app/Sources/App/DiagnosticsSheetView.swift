import AppKit
import Foundation
import IELTSData
import IELTSViews
import SwiftUI

struct DiagnosticsSheetView: View {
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
        let recorderStats: ObservabilityRecorderStats?
        let recentErrors: [ObsRecentErrorEvent]
        let keyMonitorStats: WindowKeyDownMonitorStats
        let cacheCounts: (purgeHandlers: Int, mainActorEvictionHandlers: Int)
    }

    let controller: WorkbenchController

    @Environment(\.dismiss) private var dismiss
    @State private var snapshot: DiagnosticsSnapshot?
    @State private var isLoading = true
    @State private var didCopySummary = false
    @State private var copyFeedbackTask: Task<Void, Never>?

    var body: some View {
        VStack(alignment: .leading, spacing: DS.Space.s6) {
            headerBar
            if isLoading && snapshot == nil {
                DSLoadingState()
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else if let snapshot {
                ScrollView(.vertical) {
                    VStack(alignment: .leading, spacing: DS.Space.s6) {
                        sessionSection(snapshot)
                        databaseHealthSection(snapshot)
                        observabilitySection(snapshot)
                        recentErrorsSection(snapshot)
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.trailing, DS.Space.s2)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
            footerBar
        }
        .padding(DS.Space.s6)
        .frame(width: 680, height: 600)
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
                Text("诊断信息")
                    .font(DS.Font.title)
                    .foregroundStyle(DS.Color.ink)
                if let snapshot {
                    Text("只读运行状态快照 · \(snapshot.capturedAt)")
                        .font(DS.Font.bodyTabular)
                        .foregroundStyle(DS.Color.inkSecondary)
                }
            }
            Spacer(minLength: DS.Space.s4)
            DSTextButton(isLoading ? "刷新中…" : "刷新", icon: .rotateRight, muted: true, isDisabled: isLoading) {
                Task { await reloadDiagnostics() }
            }
        }
    }

    private func sectionCard<Content: View>(title: String, @ViewBuilder content: () -> Content) -> some View {
        VStack(alignment: .leading, spacing: DS.Space.s3) {
            Text(title)
                .font(DS.Font.bodyStrong)
                .foregroundStyle(DS.Color.ink)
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

    private func sessionSection(_ snap: DiagnosticsSnapshot) -> some View {
        sectionCard(title: "应用与会话") {
            kvRow("Session ID", snap.sessionId, tabular: true)
            kvRow("版本 / 构建", "\(snap.appVersion) (\(snap.buildVersion))", tabular: true)
            kvRow("Git SHA", snap.gitSha, tabular: true)
            kvRow("macOS", snap.osVersion)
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
        }
    }

    private func databaseHealthSection(_ snap: DiagnosticsSnapshot) -> some View {
        sectionCard(title: "数据库健康") {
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
                kvRow("完整性校验", checkLabel, tabular: true)
                kvRow(
                    "文件体积",
                    "DB \(Self.formatBytes(health.db_file_bytes)) · WAL \(Self.formatBytes(health.wal_file_bytes)) · SHM \(Self.formatBytes(health.shm_file_bytes))",
                    tabular: true
                )
                kvRow("obs_* 占比", Self.formatObsRatio(tables: health.tables), tabular: true)
                if let rt = snap.dbRuntime {
                    kvRow(
                        "运行时指标",
                        "busy 重试 \(rt.busy_retry_count) · 慢查询(≥100ms) \(rt.slow_query_count) · 最慢 \(String(format: "%.1f", rt.max_query_ms))ms",
                        tabular: true
                    )
                }
                if !health.tables.isEmpty {
                    DS.Color.hairline.frame(height: 1).padding(.vertical, DS.Space.s1) // hairline
                    VStack(alignment: .leading, spacing: DS.Space.s1) {
                        Text("表行数（共 \(health.tables.count) 张表）")
                            .font(DS.Font.bodyStrong)
                            .foregroundStyle(DS.Color.inkSecondary)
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

    private func observabilitySection(_ snap: DiagnosticsSnapshot) -> some View {
        sectionCard(title: "观测队列（ObservabilityRecorder）") {
            if let stats = snap.recorderStats {
                kvRow("待刷盘 / 已刷盘", "\(stats.buffered_count) 待写 · 累计 \(stats.total_flushed_count) 条（\(stats.flush_count) 次刷盘）", tabular: true)
                kvRow(
                    "异常计数",
                    "溢出丢弃 \(stats.dropped_overflow_count) · 刷盘失败 \(stats.failed_flush_count) · 过短音频丢弃 \(stats.dropped_short_audio_span_count)",
                    tabular: true
                )
                kvRow("延迟刷盘定时器", stats.is_timer_scheduled ? "已挂起（非空队列合并中）" : "空闲（零轮询）")
            } else {
                kvRow("录制状态", "未启用（批处理模式或数据库未就绪）")
            }
        }
    }

    private func recentErrorsSection(_ snap: DiagnosticsSnapshot) -> some View {
        sectionCard(title: "最近错误（最多 20 条）") {
            if snap.recentErrors.isEmpty {
                Text("暂无近期错误")
                    .font(DS.Font.body)
                    .foregroundStyle(DS.Color.inkSecondary)
            } else {
                VStack(alignment: .leading, spacing: DS.Space.s2) {
                    ForEach(Array(snap.recentErrors.enumerated()), id: \.offset) { idx, err in
                        VStack(alignment: .leading, spacing: DS.Space.s1) {
                            HStack(alignment: .firstTextBaseline, spacing: DS.Space.s2) {
                                Text(err.ts)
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
                            DS.Color.hairline.frame(height: 1) // hairline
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
        let keyStats = WindowKeyDownMonitor.stats()
        let cacheCounts = ViewsMemoryCacheRegistry.shared.registeredHandlerCounts()

        let recorderStats: ObservabilityRecorderStats? = if let recorder { await recorder.stats() } else { nil }
        let dbResult: (health: DatabaseHealthReport?, runtime: DatabaseRuntimeMetrics?, error: String?) = if let db {
            await Task.detached(priority: .userInitiated) {
                do {
                    let health = try db.fetchDatabaseHealth()
                    return (health, db.runtimeMetrics(), nil)
                } catch {
                    return (nil, db.runtimeMetrics(), ObsSanitizer.sanitizeText(error.localizedDescription, maxLength: 256))
                }
            }.value
        } else {
            (nil, nil, nil)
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
            recorderStats: recorderStats,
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

    private static func formatBytes(_ bytes: Int64) -> String {
        let clamped = max(0, bytes)
        if clamped >= 1_048_576 { return String(format: "%.2f MB", Double(clamped) / 1_048_576.0) }
        if clamped >= 1_024 { return String(format: "%.1f KB", Double(clamped) / 1_024.0) }
        return "\(clamped) B"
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
        if let st = snap.recorderStats {
            lines.append("recorder: buffered=\(st.buffered_count), total_flushed=\(st.total_flushed_count), flushes=\(st.flush_count), dropped_overflow=\(st.dropped_overflow_count), failed_flush=\(st.failed_flush_count), dropped_short_audio=\(st.dropped_short_audio_span_count)")
        }
        lines.append("key_monitor: active=\(snap.keyMonitorStats.activeMonitorCount), handled=\(snap.keyMonitorStats.handledCount), bypassed_text=\(snap.keyMonitorStats.bypassedTextInputCount)")
        lines.append("caches: purge_handlers=\(snap.cacheCounts.purgeHandlers), main_evictions=\(snap.cacheCounts.mainActorEvictionHandlers)")
        lines.append("recent_errors (\(snap.recentErrors.count)):")
        for err in snap.recentErrors {
            let code = err.code.map { " [\($0)]" } ?? ""
            lines.append("  - \(err.ts) \(err.source)\(code): \(err.message)")
        }
        return lines.joined(separator: "\n")
    }
}
