# IELTS Workbench 本地可观测性 Stage 2 增补规范

本文档作为 [observability-spec.md](observability-spec.md) 的增补规范，在不修改 SQLite Schema v11.0 既有表与索引结构（零迁移、100% 向后兼容）的前提下，定义端到端链路追踪（Trace/Span）、双阈值主线程卡顿监测、SQLite/缓存运行时追踪、产品与 UX 遥测、抓取分阶段与幂等去重指标、本地 SLO 自动评估引擎、只读 CLI 扩展命令，以及四页签诊断控制台。

事实源：[ObservabilityModels.swift](../../app/Sources/Data/ObservabilityModels.swift)、[ObservabilityRecorder.swift](../../app/Sources/Data/ObservabilityRecorder.swift)、[RuntimePerfSampler.swift](../../app/Sources/Data/RuntimePerfSampler.swift)、[DatabaseManager+Observability.swift](../../app/Sources/Data/DatabaseManager+Observability.swift)、[DiagnosticsSheetView.swift](../../app/Sources/App/DiagnosticsSheetView.swift) 与 [main.swift](../../app/Sources/CoreCLI/main.swift)。

---

## 1. 端到端链路追踪（Trace / Span）

无需新增 SQLite 表，链路上下文以低噪紧凑键写入既有观测表的 `meta_json`：

- **标识格式（`ObsTraceID` / `ObsTraceContext`）**：
  - `trace_id`：`tr_<16hex>`（单次用户操作或抓取全链路共享）
  - `span_id`：`sp_<12hex>`（单个阶段唯一标识）
  - `parent_span_id`：父级 Span ID（根 Span 省略）
- **Span 分类（`ObsSpanKind`）**：`ui_action`、`navigation`、`view_render`、`db_query`、`db_transaction`、`capture_stage`、`media`、`audio`、`drill`、`optimistic_update`、`cache`、`custom`。
- **Span 终态（`ObsSpanStatus`）**：`ok`、`error`、`cancelled`、`rolled_back`、`skipped_duplicate`。
- **采集与内存环形缓冲（`ObservabilityRecorder`）**：
  - 提供零阻塞 `nonisolated` 接口：`startTrace(...)`、`startSpan(...)`、`recordSpan(...)`、`measureSpan(...)`、`measureAsyncSpan(...)` 与 `ObsActiveSpan.child(...)`。
  - 内存维护最近 **64** 条完整 Span（`recentSpans(limit:)`）与最近 **32** 条慢操作/异常 Span（`>= 50ms` 或非 `ok`，`recentSlowOperations(limit:)`），零空闲轮询定时器。
  - 满足 `persistPerfSample` 与 `minPersistMs` 时写入 `obs_perf_samples`（默认指标 `span_duration_ms` 或调用方指定阶段指标名）。
- **跨表还原（`DatabaseManager.fetchTraceTimeline` / `ielts-cli obs-trace`）**：
  - 跨 `obs_ui_events`、`obs_perf_samples`、`obs_capture_runs` 按 `trace_id` 精确匹配并按 UTC `ts ASC` 输出 `ObsTraceTimeline`（含 `span_count`、`error_count` 与 `entries`）。

---

## 2. 新增事件类型与性能指标字典

### 2.1 新增 `ObsUIEventType`（8 项，全量共 38 项）

| `event_type` | 辅助写入方法 | 核心语义与 `meta_json` |
|---|---|---|
| `screen_impression` | `recordScreenImpression` | 页面曝光与停留 `duration_ms`（`tab`、`segment`、可选 `trace_id`） |
| `funnel_transition` | `recordFunnelTransition` | 闭环流转（`ObsFunnelStage`：`dashboard` → `practice` → `capture` → `review` → `drill` → `clip_sprint`/`clips`/`settings`） |
| `optimistic_update` | `recordOptimisticUpdate` | 乐观更新终态（`ObsOptimisticOutcome`：`committed`/`rolled_back`/`superseded`），同步落盘 `optimistic_commit_ms` / `optimistic_rollback_ms` 与 `optimistic_rollback_count` |
| `edge_state` | `recordEdgeState` | 边缘状态触达（`ObsEdgeStateKind`：`empty_db`、`empty_filter`、`untested_skill`、`zero_pending_review`、`all_goals_met`、`ungraded_waiting`、`offline_or_network`、`auth_required`、`permission_denied`、`media_missing`、`media_fallback`、`capture_partial`、`capture_duplicate`、`recording_too_short`） |
| `error_recovery` | `recordErrorAndRecovery` | 错误分类（`ObsErrorCategory`）与恢复动作（`ObsRecoveryAction`：`retry`/`dismiss`/`rollback`/`reload_web`/`open_settings`/`reset_filter`/`reauth`/`fallback`/`manual_inspect`） |
| `capture_dedup` | `recordCaptureDedup` | 抓取幂等去重结果（`ObsDedupOutcome`：`new_record`/`skipped_duplicate`/`upgraded_in_place`/`rejected_lower_quality`/`retake_distinct`） |
| `span_event` | `recordUIEvent` | 结构化链路里程碑事件 |
| `settings_change` | `recordUIEvent` | 目标分、考试日期、偏好设置等配置变更 |

### 2.2 新增 `ObsPerfSampleKind`（4 项，全量共 11 项）与新增 `ObsPerfMetricName`

新增 `sample_kind`：`database`、`capture`、`cache`、`trace`（既有 7 类指标口径与低噪 `NULL` 约定 100% 保持不变）。

| `sample_kind` | `metric_name` | 单位 | 说明 |
|---|---|---|---|
| `fluidity` | `nav_switch_ms`、`view_render_ms`、`scroll_hitch_ms`、`hitch_ms`、`optimistic_commit_ms`、`optimistic_rollback_ms` | `ms` | 导航切换、视图渲染（默认 `>= 16ms`）、滚动抖动、主线程轻卡顿（`32ms..250ms`）与乐观更新耗时 |
| `capture` | `bridge_extract_ms`、`parse_ms`、`dedup_check_ms`、`media_download_ms`、`db_commit_ms`、`capture_total_ms` | `ms` | 抓取全链路分阶段延迟（`ObsCaptureStage`） |
| `capture` | `capture_dup_suppressed_count`、`capture_upgrade_count` | `count` | 重复抓取抑制与原地升级计数 |
| `database` | `db_query_ms`、`db_transaction_ms`、`db_checkpoint_ms` | `ms` | SQLite 查询、事务与 WAL checkpoint 耗时 |
| `database` | `db_file_growth_bytes`、`db_wal_growth_bytes` | `bytes` | 由 `RuntimePerfSampler.sampleDatabaseStorage` 计算的 DB/WAL 增量（非零写入） |
| `cache` | `prepared_stmt_hit_rate`、`read_cache_hit_rate`、`media_cache_hit_rate` | `ratio` | SQLite 预编译语句缓存、业务读缓存与媒体缓存命中率（`0..1`） |
| `stability` | `obs_backpressure_count`、`obs_flush_ms`、`optimistic_rollback_count` | `count` / `ms` | 队列背压触发次数、慢刷盘耗时（`>= 25ms`）与乐观更新回滚计数 |
| `trace` | `span_duration_ms` | `ms` | 通用结构化 Span 耗时 |

---

## 3. 运行时监测、背压自健康与 SLO 汇总

1. **双阈值主线程流畅度监测（`MainThreadHangObserver`）**：
   - 保持既有 `init(thresholdMs:recorder:metaProvider:)` 行为不变；新增 `init(hitchThresholdMs:hangThresholdMs:hitchCooldownSeconds:recorder:metaProvider:)` 支持在同一组 `CFRunLoopObserver` 上零定时器区分轻卡顿（`hitch_ms`，默认 `32ms`、冷却 `1s`）与重卡顿（`hang_ms`，默认 `250ms`），并暴露 `fluidityStats() -> MainThreadFluidityStats`。
2. **SQLite 慢查询与缓存追踪器（`ObsQueryRuntimeTracker.shared`）**：
   - 锁保护零分配计数器 + 最近 **32** 条脱敏慢 SQL/事务环形缓冲（`recordQuery`/`recordTransaction`/`recordPreparedStatement`/`recordReadCache`/`recordMediaCache`/`snapshot()`）。
3. **录制器背压与队列自观测（`ObservabilityRecorderStats`）**：
   - 增补 `total_enqueued_count`、`backpressure_events_count`、`peak_buffered_count`、`last_flush_duration_ms`、`max_flush_duration_ms`、`recent_spans_count`。
   - 慢刷盘耗时（`>= 25ms`）暂存并于下次落盘前汇总至 `stability/obs_flush_ms`，空闲时绝不自我唤醒。
4. **聚合汇总与真只读 CLI 增强**：
   - `obs-perf`：全部指标新增 `p99` 分位，支持全部 11 类 `--kind`。
   - `obs-summary`：`capture_runs` 增补 `p99_parse_ms`/`p99_media_ms`/`p99_db_ms`、`dedup_hit_rate`、`upgrade_count`、`by_parse_source`；仅在存在 UX 遥测事件时按需输出可选 `ux_telemetry`（保持无事件时 100% 向后兼容）。
   - `obs-events`：支持 `--trace-id <id>` 精确过滤。
   - `obs-slo`（新增真只读命令）：输出 `ObsSLOReport`，自动评估 9 项 SLO（`cold_launch_tti`、`warm_resume_cache`、`main_thread_fluidity`、`sqlite_wal_health`、`capture_effective_success`、`capture_regressions`、`review_drills_recording`、`optimistic_reliability`、`recorder_self_health`）及 `latency_highlights`、`cache_hit_rates`、`capture_dedup_rate`、`error_rate`、`optimistic_rollback_rate`。
   - `obs-trace`（新增真只读命令）：按 `--trace-id <id>` 跨表输出按时间排序的调用链时间线。
   - `db-health`：增补 `wal_within_budget` 与 `obs_within_budget` 预算判定布尔位。
5. **四页签诊断控制台（`DiagnosticsSheetView`）**：
   - 菜单栏只读面板（`⌥⌘D`）升级为 `概览与 SLO`、`性能与链路`、`存储与队列`、`事件与错误` 四个渐进式披露页签，遵守 `ui-design-system.md`（零 SF Symbols、零非网格间距、零定时器、纯本地只读）。
