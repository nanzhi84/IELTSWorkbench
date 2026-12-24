# IELTS Workbench 本地可观测性规范

本文档定义 `IELTS Workbench` 的本地可观测性架构原则、SQLite Schema v14.0 观测与复盘验收表及索引字典、低噪载荷约定、跨表时区契约、事件与性能指标口径、抓取链路遥测与审计规则、复盘验收/本地录音/AGY 口语批改汇总口径、统一日志与脱敏/隐私护栏，以及无 TTL 全量留存策略与 12 项 SLO 健康预算（v14.0 增补细节与新东方刷题 `WKWebView` 活动采集契约同步参见 [schema-v14-observability-supplement.md](schema-v14-observability-supplement.md)）。

全部表结构、枚举常量与采样实现以 [init_db.py](../../scripts/init_db.py)、[ObservabilityModels.swift](../../app/Sources/Data/ObservabilityModels.swift)、[ReviewDrillModels.swift](../../app/Sources/Data/ReviewDrillModels.swift)、[ReviewVerificationEngine.swift](../../app/Sources/Data/ReviewVerificationEngine.swift)、[DatabaseManager.swift](../../app/Sources/Data/DatabaseManager.swift)、[DatabaseManager+Observability.swift](../../app/Sources/Data/DatabaseManager+Observability.swift)、[ObservabilityRecorder.swift](../../app/Sources/Data/ObservabilityRecorder.swift)、[RuntimePerfSampler.swift](../../app/Sources/Data/RuntimePerfSampler.swift)、[CaptureQualityAuditor.swift](../../app/Sources/Data/CaptureQualityAuditor.swift) 与 [LocalAudioRecorder.swift](../../app/Sources/Views/Shared/LocalAudioRecorder.swift) 为事实源。

---

## 1. 架构原则与红线

### 1.1 本地单源与领域红线

1. **本地 SQLite 单源**：全部观测数据与业务数据同库存储于本地 SQLite（默认 `data/ielts.db`，启用 `WAL` 模式，`PRAGMA busy_timeout = 5000`），避免引入独立日志库、外部守护进程或额外存储格式。
2. **零云端上传与零后台 AI**：严格遵守 [AGENTS.md](../../AGENTS.md) 红线。客户端严禁向任何远端服务上报遥测、崩溃或行为数据，严禁调用 `agy -p`、拉起 Agent 子进程或请求外部 LLM API；巡检与分析仅由用户在本地通过 `ielts-cli`、系统 `log` 工具、菜单栏只读诊断面板或手动打开本地 AI Coding Agent 完成。
3. **视图层零重渲染隔离**：`observabilityRecorder` 严禁标记为 `@Published`、`@ObservedObject` 或 `@StateObject`；临时追踪对象（如 `ReviewDwellTracker`、`ReadingPartTrackingBox`）均为非观察引用类型；所有视图接收默认值为 `nil` 的 `observabilityRecorder: ObservabilityRecorder? = nil`，确保预览与测试零副作用。

### 1.2 零空闲轮询与按需落盘

1. **严禁空闲轮询定时器**：应用层与视图层禁止引入 `Timer.scheduledTimer`、`Timer.publish`、`DispatchSource.makeTimerSource` 或 `CADisplayLink` 作为心跳、看门狗或周期采样器（受 [test_obs_ui_runtime.py](../../tests/test_obs_ui_runtime.py) 静态门禁约束）。
2. **`CFRunLoopObserver` 主线程卡顿监测**：`MainThreadHangObserver` 在主线程 RunLoop 注册 `.entry`/`.afterWaiting`/`.beforeTimers`（起始）与 `.beforeWaiting`/`.exit`（结束）两枚 `CFRunLoopObserver`，以 `mach_absolute_time()`（活跃时钟，排除休眠时长）测量单轮主线程执行耗时；仅在单轮耗时达到阈值（默认 `250ms`，下限 `16ms`）时触发回调并记录 `fluidity/hang_ms`，进程空闲等待时零唤醒、零 CPU 消耗。
3. **合并批量异步落盘与退避防风暴**：`ObservabilityRecorder` 默认配置 `flushBatchSize = 20`、`flushIntervalSeconds = 8.0`、`maxBufferedItems = 4096`（累计待落盘输入正文达到 `64_000` 字节时主动提前刷盘）。缓冲为空时不挂任何延时任务；缓冲非空时合并启动单次 `.utility` 延时任务，达到 `flushBatchSize` 时立即触发落盘。`performFlush()` 通过 `database.performAsync(qos: .utility)` 在后台队列执行写库，避免阻塞 actor。写库失败时记录 `ObsLog.observability.error` 并写入内存近期错误环形缓冲（最多保留 30 条，供菜单栏诊断窗口只读查看；诊断窗口同时支持切换持久化 SQLite `obs_ui_events.ui_error` 与 `trace_id` 历史查询），将批次放回队头并按 `2s` 起步、上限 `60s` 的指数退避重试，退避期间屏蔽达到 `flushBatchSize` 引发的连续撞库风暴。
4. **自健康指标聚合**：缓冲溢出按 **`perfSamples` 优先**顺序依次淘汰最旧条目（`perfSamples` → `uiEvents` → `audioSpans` → `audioEvents` → `inputEvents` → `captureRuns`），以优先保护交互、输入与音频轨迹不丢；溢出丢弃与落盘失败计数在每次刷盘前及退出前经 `recordSelfHealthIfNeeded()` 增量汇总写入 `obs_perf_samples`（`obs_dropped_overflow`、`obs_failed_flush`、`obs_backpressure_count`）。
5. **批量截图门禁与冒烟模式**：当检测到 `IELTS_CAPTURE_DIR` 或 `IELTS_CAPTURE_OUTPUT_DIR` 非空（UI 离线批量截图模式）时，全量关闭 `ObservabilityRecorder`、`MXMetricManager` 订阅与启动后台维护；运行真 GUI 观测冒烟验证时可设置 `IELTS_OBS_SMOKE=1`，保持录制器开启并在 TTI 落盘及异步刷盘完成后自动退出。

### 1.3 `databaseChangeToken` 隔离与真只读契约

1. **`databaseChangeToken` 隔离**：`DatabaseManager.databaseChangeToken()` 返回 `"me:<mutationEpoch>|ext:<externalChangeEpoch>"`（探针异常时返回 `"me:<mutationEpoch>|ext:fallback"`）。该令牌不读取主库或 `-wal` 文件 `stat`，也不直接拼接同进程多连接易受内部写自增影响的原始 `PRAGMA data_version`：
   - 观测写统一经由 `performObservabilityWrite` 串行提交，不递增业务 `mutationEpoch`，不清空业务读缓存；提交完成后立即刷新独立只读探针连接 `versionCheckConn` 的 `lastObservedDataVersion`。
   - 仅当外部进程（如用户手动通过 AGY 写库）引发 `PRAGMA data_version` 相对上次观测值变化时，才递增 `externalChangeEpoch` 并失效全量读缓存。
   - 前台热恢复通过 `DatabaseManager.hasExternalChange(from:to:)` 比较 `ext:` 段，确保切出前台刷盘观测数据不会误判为外部库变更，避免击穿热恢复缓存。
2. **真只读数据库连接**：`DatabaseManager(path:readOnly: true)` 使用 `SQLITE_OPEN_READONLY` 与 `PRAGMA query_only = ON` 打开数据库，直接跳过目录创建、建表与迁移 DDL，任何写路径均抛出 `DatabaseError.readOnlyDatabase`。所有只读巡检子命令均经由此路径运行，可在 `chmod 444` 只读文件与 `chmod 555` 只读目录下无损执行，不会在路径拼错时意外创建空库，也不会改写历史备份文件。
3. **读连接自愈与运行时统计**：读连接池容量为 4，遇 `SQLITE_CORRUPT`、`SQLITE_IOERR`、`SQLITE_SCHEMA`、`SQLITE_NOTADB` 或 `SQLITE_PROTOCOL` 时自动销毁重建连接；所有 `sqlite3_bind_*` 均校验返回码；单次 `SQLITE_BUSY`/`SQLITE_LOCKED` 最多退避重试 6 次并累加 `busy_retry_count`，单条 SQL 耗时达到 `100ms`（`slowQueryThresholdNs = 100_000_000`）时写入 `ObsLog.database.warning` 并累加 `slow_query_count`。
4. **附件索引防毁损**：`AttachmentStore` 对 `data/attachments/media_url_index.json` 使用 `flock` 互斥（失败抛 `AttachmentStoreError.lockFailed`）；严格区分文件不存在（`ENOENT`）与 JSON 损坏，遇损坏先备份为 `.corrupt.<timestamp>`，读路径绝不覆写清空，孤儿清理遇损坏立即中止；本地缓存命中与存在性校验均通过 `stat` 验证 `st_size > 0`。

---

## 2. Schema v14.0 完整字典与时区契约

当前数据库基线为 **Schema v14.0**（`PRAGMA user_version = 1400`，`settings.schema_version = '14.0'`，全库共 **18 张表**：11 张业务与轨迹主表含 `speaking_audio_takes` + **7 张 `obs_*` 观测表**，**56 条显式索引**）。支持从 `user_version >= 1200`（v12 / v13）幂等升级至 `1400`（详见 [schema-v14-observability-supplement.md](schema-v14-observability-supplement.md)）：新增 `obs_input_events`、`obs_audio_events` 与 `speaking_audio_takes` 3 张表、扩展 `obs_ui_events`（+4 列：`source`、`surface`、`control_id`、`trace_id`）与 `obs_audio_play_spans`（+14 列，最短有效片段下调至 `0.05s`）、新增 12 条观测/轨迹索引（由 v13 的 44 条增至 56 条），并启用全量行为轨迹无 TTL 长期留存策略。

### 2.1 观测表清单（7 张 `obs_*` 表 + 业务轨迹表 `speaking_audio_takes`）

#### 1) `obs_sessions`（会话版本与环境元表）

| 列名 | 类型与约束 | 说明 |
|---|---|---|
| `session_id` | `TEXT PRIMARY KEY` | 会话 UUID（小写），与其余 6 张 `obs_*` 表的 `session_id` 关联 |
| `started_at` | `TEXT NOT NULL` | 会话启动时间（UTC ISO-8601） |
| `ended_at` | `TEXT` | 会话正常退出时间（UTC ISO-8601）；崩溃或强杀时为 `NULL` |
| `app_version` | `TEXT` | `Info.plist` 中的 `CFBundleShortVersionString` |
| `build_version` | `TEXT` | `Info.plist` 中的 `CFBundleVersion`（构建号，来自 `git rev-list --count HEAD`） |
| `git_sha` | `TEXT` | `Info.plist` 中的 `IELTSGitSHA`（12 位短 SHA，脏工作区带 `-dirty`） |
| `os_version` | `TEXT` | `ProcessInfo.operatingSystemVersionString` |
| `schema_version` | `TEXT` | 开库时的 Schema 版本（如 `14.0`） |

#### 2) `obs_ui_events`（交互、导航与运行时健康事件流，v14.0 扩展 +4 列）

| 列名 | 类型与约束 | 说明 |
|---|---|---|
| `id` | `INTEGER PRIMARY KEY AUTOINCREMENT` | 自增主键 |
| `session_id` | `TEXT NOT NULL` | 所属会话 ID |
| `ts` | `TEXT NOT NULL` | 事件发生时间（UTC ISO-8601） |
| `event_type` | `TEXT NOT NULL` | 事件类型枚举（见第 3.1 节 `ObsUIEventType`，共 42 项） |
| `entity_type` | `TEXT` | 关联实体类别（如 `test`、`practice_log`、`question`、`clip`、`web`、`ui`） |
| `entity_id` | `TEXT` | 关联实体标识（如 `log_id`、`q_num`、`clip_id`、页面分段名） |
| `duration_ms` | `INTEGER` | 停留或操作耗时（毫秒，可空） |
| `meta_json` | `TEXT` | 紧凑有序 JSON 扩展字段（写入前自动经 `ObsSanitizer` 脱敏）；低噪约定：不复读表列字段，无扩展字段时存 `NULL`（不再存 `"{}"`） |
| `source` | `TEXT NOT NULL DEFAULT 'native'` | **v14.0 新增**：事件来源（`native` / `koolearn_web`） |
| `surface` | `TEXT NOT NULL DEFAULT ''` | **v14.0 新增**：触发界面/面板标识（如 `diagnostics_sheet`、`review_panel`、`koolearn.reading`） |
| `control_id` | `TEXT NOT NULL DEFAULT ''` | **v14.0 新增**：具体控件标识（如 `btn.submit`、`diagnostics.refresh`） |
| `trace_id` | `TEXT` | **v14.0 新增**：独立索引化的链路追踪 ID（如 `tr_...`），支持 `obs-events --trace-id` 与 `obs-trace` 走索引检索 |

#### 3) `obs_audio_play_spans`（听/口语音频有效播放区间，v14.0 扩展 +14 列）

| 列名 | 类型与约束 | 说明 |
|---|---|---|
| `id` | `INTEGER PRIMARY KEY AUTOINCREMENT` | 自增主键 |
| `session_id` | `TEXT NOT NULL` | 所属会话 ID |
| `ts` | `TEXT NOT NULL` | 播放段结算时间（UTC ISO-8601） |
| `log_id` | `INTEGER NOT NULL` | 关联业务记录 ID（听力对应 `practice_logs.id`；口语按场次/轮次约定关联） |
| `part_index` | `INTEGER NOT NULL` | 音频所属 Part 编号（听力 `1..4`，口语 `1..3`） |
| `start_sec` | `REAL NOT NULL` | 播放起始秒数（`>= 0`） |
| `end_sec` | `REAL NOT NULL` | 播放结束秒数（满足 `end_sec - start_sec >= 0.05`） |
| `playback_rate` | `REAL NOT NULL DEFAULT 1.0` | 播放倍速（`> 0`） |
| `trigger` | `TEXT NOT NULL` | 触发来源（见第 3.2 节） |
| `skill` / `entity_type` / `entity_id` 等 14 列 | `TEXT` / `INTEGER` / `REAL` | **v14.0 新增**：`skill`、`entity_type`、`entity_id`、`speaking_turn_id`、`review_drill_id`、`bar_surface`、`track_kind`、`audio_take_id`、`audio_local_path`、`play_session_id`、`track_duration_sec`、`wall_listened_ms`、`end_reason`、`coverage_ratio`（完整定义见 [schema-v14-observability-supplement.md](schema-v14-observability-supplement.md)） |

#### 4) `obs_capture_runs`（抓取链路单次执行与质量审计记录；v9.1 已移除死列 `js_retries`）

| 列名 | 类型与约束 | 说明 |
|---|---|---|
| `id` | `INTEGER PRIMARY KEY AUTOINCREMENT` | 自增主键 |
| `run_id` | `TEXT NOT NULL UNIQUE` | 单次抓取执行唯一 ID（支持 `ON CONFLICT(run_id) DO UPDATE` 幂等补全） |
| `session_id` | `TEXT NOT NULL` | 所属会话 ID |
| `ts` | `TEXT NOT NULL` | 本次执行落盘时间（UTC ISO-8601） |
| `source_url` | `TEXT NOT NULL` | 脱敏后的抓取源 URL |
| `page_kind` | `TEXT NOT NULL` | 页面类别（`listening`、`reading`、`writing`、`writing_task1`、`writing_task2`、`speaking` 等） |
| `capture_fingerprint` | `TEXT` | 套题/作答去重指纹 |
| `outcome` | `TEXT NOT NULL` | 执行终态（见第 3.4 节 `ObsCaptureOutcome`） |
| `parse_ms` | `REAL NOT NULL DEFAULT 0` | Swift 结构化解析耗时（毫秒） |
| `media_ms` | `REAL NOT NULL DEFAULT 0` | 音频/图表媒体缓存耗时（毫秒） |
| `db_ms` | `REAL NOT NULL DEFAULT 0` | 业务库落盘耗时（毫秒） |
| `payload_bytes` | `INTEGER NOT NULL DEFAULT 0` | 原始抓取负载字节数 |
| `error_code` | `TEXT` | 规范化错误码（如 `invalid_json`、`snapshot_fallback`、`media_download_failed`） |
| `error_detail` | `TEXT` | 脱敏并截断（≤ 512 字符）的错误详情 |
| `raw_capture_id` | `INTEGER` | 关联的 `raw_captures.id`（用于 `obs-raw-capture --id` 下钻） |
| `quality_json` | `TEXT` | `CaptureQualityMetrics` 紧凑 JSON（**v9.1 低噪约定**：省略零值冗余键；无异常的纯 `skipped_duplicate` 运行可省略并存 `NULL`） |
| `anomalies_json` | `TEXT` | `[CaptureQualityAnomaly]` 紧凑 JSON（无异常时为 `[]`） |
| `richness_before` | `INTEGER` | 覆盖/升级前库内既有富度分（`detailScore`） |
| `richness_after` | `INTEGER` | 本次解析结果的富度分（`detailScore`） |
| `meta_json` | `TEXT` | 扩展遥测 JSON（含 `route_to_dispatch_ms`、`js_capture_ms`、`eval_js_ms`、`recent_errors`、媒体缓存命中/下载拆分、兜底拒因等；**v9.1 起不再双写已独立建列的 `saved_log_id`/`target_table`/`attempt_group_id`/`parse_source`**，无其余扩展字段存 `NULL`） |
| `saved_log_id` | `INTEGER` | **v8.1 新增**：本次落盘写入的业务记录主键 ID |
| `target_table` | `TEXT` | **v8.1 新增**：`saved_log_id` 对应的目标业务表名（`practice_logs`、`writing_submissions`、`speaking_sessions` 等） |
| `attempt_group_id` | `TEXT` | **v8.1 新增**：同页抓取尝试组 ID（由 JS 侧生成，串联同页防抖、退避重试、手动重抓与失败上报） |
| `parse_source` | `TEXT` | **v8.1 新增**：解析来源标记（`api_split`、`api_direct`、`ssr_next_data`、`dom_fallback`、`snapshot_fallback`） |

#### 5) `obs_perf_samples`（启动、流畅度、资源与稳定性指标样本）

| 列名 | 类型与约束 | 说明 |
|---|---|---|
| `id` | `INTEGER PRIMARY KEY AUTOINCREMENT` | 自增主键 |
| `session_id` | `TEXT NOT NULL` | 所属会话 ID |
| `ts` | `TEXT NOT NULL` | 采样时间（UTC ISO-8601） |
| `sample_kind` | `TEXT NOT NULL` | 指标大类（`launch`、`fluidity`、`memory`、`cpu`、`energy`、`disk`、`stability`、`database`、`capture`、`cache`、`trace`） |
| `metric_name` | `TEXT NOT NULL` | 指标名（见第 3.3 节） |
| `value` | `REAL NOT NULL` | 有限浮点数采样值（非有限值落盘前丢弃） |
| `unit` | `TEXT NOT NULL` | 计量单位（`ms`、`bytes`、`pct`、`count`、`level`、`wakeups_per_s`、`s`、`ratio`） |
| `meta_json` | `TEXT` | 采样诊断上下文 JSON（**低噪约定**：仅在携带有效诊断负载如 `db_changed`、`clock_source`、`hang_ms` 上下文、MetricKit `callStackTree`、内存压力级别、trace Span 属性等时写入，常规检查点为 `NULL`） |

#### 6) `obs_input_events`（**v14.0 新增**，15 列，学习输入/编辑/草稿轨迹）

统一记录原生与新东方刷题页内的学习输入、编辑、提交与草稿快照（含 `source`、`surface`、`field_name`、`action`、`entity_type`、`entity_id`、`trigger`、`content_text`、`previous_text`、`content_hash`、`outcome`、`meta_json`），正文使用 `ObsSanitizer.capLearningContent` 保留学习内容并计算 SHA-256 摘要，详见 [schema-v14-observability-supplement.md](schema-v14-observability-supplement.md)。

#### 7) `obs_audio_events`（**v14.0 新增**，25 列，听/口音频精细交互事件）

按 `play_session_id` 串联记录播放、暂停、跳转、拖动（`scrub_start`/`scrub_commit`/`scrub_cancel`）、倍速、切轨、打点点击与加载错误事件（含 `from_sec`、`to_sec`、`delta_sec`、`from_rate`、`to_rate`、`was_playing`、`trigger`、`end_reason`），详见 [schema-v14-observability-supplement.md](schema-v14-observability-supplement.md)。

#### 8) `speaking_audio_takes`（**v14.0 新增业务轨迹表**，21 列，口语录音全历史版本，只增不删）

记录口语录音全历史版本（`source_kind`、`take_index`、`is_active`、`superseded_by_take_id`、`audio_local_path`、`transcript`、`agy_feedback`、`review_status`），所有引用路径自动纳入 `AttachmentStore` 孤儿清理保护白名单。

### 2.2 复盘验收表（`review_drills`，11 张业务领域与轨迹表之一，共 22 列）

`review_drills` 统一承载听/读/写填空验收（`cloze`）与口语语义复述验收（`spoken_retell`）及闭环状态，采用**读写分工**与**单一真相实时聚合**（任意记录满足 `total_count > 0 AND passed_count == total_count` 即视为「已复盘通过」；口语记录满足 `total_count > 0 AND !is_record_passed AND passed_count + submitted_count >= total_count` 即进入「待 AGY 批改」`is_awaiting_agy_review`）：AGY 经 `ielts-cli review-drills-sync`（或 `writing-review-update`/`speaking-review-update` 顶层 `review_drills`）写入题目定义列；听/读/写由 Mac App 本地确定性自动判分并更新 `review_status`、`is_passed`、`passed_at`、`attempt_count`、`last_attempt_at`；口语由 Mac App 纯本地录制 `.m4a` 后调用 `submitSpokenReviewDrillRecording` 写入 `review_status = 'submitted'`、`user_audio_local_path`、`user_audio_duration_sec`、`attempt_count`、`last_attempt_at`，再由用户手动触发 AGY 经 `ielts-cli review-drills-grade`（`gradeReviewDrills`）原子回写 `user_transcript`、`agy_feedback` 与 `review_status`（`passed`/`retry`）；重测失败绝不清空既有 `is_passed = 1` / `passed_at`。

| 列名 | 类型与约束 | 说明 |
|---|---|---|
| `id` | `INTEGER PRIMARY KEY AUTOINCREMENT` | 自增主键 |
| `skill` | `TEXT NOT NULL CHECK (skill IN ('listening','reading','writing','speaking'))` | 所属科目（4 科小写枚举） |
| `drill_kind` | `TEXT NOT NULL CHECK (drill_kind IN ('cloze','spoken_retell'))` | 验收题型（听/读/写固定 `cloze`，口语固定 `spoken_retell`） |
| `log_id` | `INTEGER REFERENCES practice_logs(id) ON DELETE CASCADE` | 听/读关联套题主键（听/读必填，写/口为 `NULL`） |
| `question_item_id` | `INTEGER REFERENCES question_items(id) ON DELETE CASCADE` | 听/读关联错题主键（可选，须归属同一 `log_id`；写/口为 `NULL`） |
| `writing_submission_id` | `INTEGER REFERENCES writing_submissions(id) ON DELETE CASCADE` | 写作关联作文主键（写作必填，其余科目为 `NULL`） |
| `speaking_session_id` | `INTEGER REFERENCES speaking_sessions(id) ON DELETE CASCADE` | 口语关联场次主键（口语必填，其余科目为 `NULL`） |
| `speaking_turn_id` | `INTEGER REFERENCES speaking_turns(id) ON DELETE CASCADE` | 口语关联问答轮次主键（非口语为 `NULL`；`spoken_retell` 由 Swift 领域校验与同步强约束非空、归属同一 `speaking_session_id` 且同场次每轮至多 1 题） |
| `sort_order` | `INTEGER NOT NULL DEFAULT 0` | 同一目标记录内的展示与重排序号 |
| `payload_json` | `TEXT NOT NULL DEFAULT '{}'` | 规范化紧凑 JSON 题目负载（`ClozeDrillPayload` 或极简 `SpokenRetellPayload`，后者仅含 `schema_version` 与 `semantic_points_zh`） |
| `explanation` | `TEXT NOT NULL DEFAULT ''` | 纯文本教学解析或口语注意事项（无 Markdown） |
| `review_status` | `TEXT NOT NULL DEFAULT 'pending' CHECK (review_status IN ('pending','submitted','passed','retry'))` | **v11.0 新增**：当前验收流转状态（`pending` 待完成 / `submitted` 待 AGY 批改 / `passed` 已通过 / `retry` 需重练） |
| `user_audio_local_path` | `TEXT NOT NULL DEFAULT ''` | **v11.0 新增**：口语复述本地 `.m4a` 录音相对路径（如 `attachments/audio/<sha256_16>.m4a`），已纳入 `AttachmentStore` 孤儿清理保护白名单 |
| `user_audio_duration_sec` | `REAL` | **v11.0 新增**：口语复述录音时长（秒，非负有限浮点或 `NULL`） |
| `user_transcript` | `TEXT NOT NULL DEFAULT ''` | **v11.0 新增**：AGY 多模态实听复述录音后的逐字英文转写 |
| `agy_feedback` | `TEXT NOT NULL DEFAULT ''` | **v11.0 新增**：AGY 教学式纯文本中文评语（无 Markdown） |
| `is_passed` | `INTEGER NOT NULL DEFAULT 0 CHECK (is_passed IN (0, 1))` | 是否已独立通过（`0` 未通过 / `1` 已通过；重测失败不回退为 `0`） |
| `passed_at` | `TEXT` | 首次通过时间戳（本机本地时间，未通过为 `NULL`） |
| `attempt_count` | `INTEGER NOT NULL DEFAULT 0` | 累计作答/录音提交尝试次数 |
| `last_attempt_at` | `TEXT` | 最近一次作答/提交时间戳（本机本地时间） |
| `created_at` | `TEXT NOT NULL DEFAULT (datetime('now', 'localtime'))` | 创建时间（本机本地时间） |
| `updated_at` | `TEXT NOT NULL DEFAULT (datetime('now', 'localtime'))` | 更新时间（本机本地时间） |

表级互斥 `CHECK` 约束强制三路外键严格排他：
- `listening` / `reading`：`drill_kind = 'cloze'`、`log_id IS NOT NULL` 且 `writing_submission_id`、`speaking_session_id`、`speaking_turn_id` 均为 `NULL`；
- `writing`：`drill_kind = 'cloze'`、`writing_submission_id IS NOT NULL` 且 `log_id`、`question_item_id`、`speaking_session_id`、`speaking_turn_id` 均为 `NULL`；
- `speaking`：`drill_kind = 'spoken_retell'`、`speaking_session_id IS NOT NULL` 且 `log_id`、`question_item_id`、`writing_submission_id` 均为 `NULL`（同时在领域校验与同步写入阶段强约束 `speaking_turn_id` 非空、归属同一 `speaking_session_id` 且每轮唯一）。

### 2.3 全部索引清单

以下观测、轨迹与复盘验收索引由 `init_db.py` 与 `DatabaseManager.swift` 双端同步维护（Schema v14.0 全库显式索引总计 **56 条**，其中 `obs_*` 与 `speaking_audio_takes` 索引共 27 条）：

| 索引名 | 所属表与定义 | 主要服务的查询 |
|---|---|---|
| `idx_obs_sessions_started` | `obs_sessions(started_at DESC)` | 近期会话倒序列表（`obs-sessions`） |
| `idx_obs_ui_events_ts` | `obs_ui_events(ts)` | 时间窗范围查询与按需 opt-in 清理 |
| `idx_obs_ui_events_session_ts` | `obs_ui_events(session_id, ts)` | 按会话筛选事件流与近期会话聚合 |
| `idx_obs_ui_events_type_ts` | `obs_ui_events(event_type, ts)` | 按事件类型筛选、`GROUP BY event_type`、高频实体统计、`web_health` 与 `review_drills_summary` 聚合 |
| `idx_obs_ui_events_trace_id` | `obs_ui_events(trace_id) WHERE trace_id IS NOT NULL` | **v14.0 新增**：按 `trace_id` 索引检索事件与时间线 |
| `idx_obs_ui_events_surface_ts` | `obs_ui_events(surface, ts)` | **v14.0 新增**：按界面 `surface` 筛选交互事件 |
| `idx_obs_input_events_ts` | `obs_input_events(ts)` | **v14.0 新增**：输入轨迹时间窗倒序查询 |
| `idx_obs_input_events_session_ts` | `obs_input_events(session_id, ts)` | **v14.0 新增**：按会话查询输入事件 |
| `idx_obs_input_events_entity_ts` | `obs_input_events(entity_type, entity_id, ts)` | **v14.0 新增**：按关联实体查询输入历史 |
| `idx_obs_input_events_surface_ts` | `obs_input_events(surface, ts)` | **v14.0 新增**：按界面筛选输入事件 |
| `idx_obs_audio_spans_log_part` | `obs_audio_play_spans(log_id, part_index)` | 听力/口语分 Part 播放聚合与热区关联 |
| `idx_obs_audio_spans_ts` | `obs_audio_play_spans(ts)` | 时间窗过滤与按需 opt-in 清理 |
| `idx_obs_audio_spans_session` | `obs_audio_play_spans(session_id, ts)` | 按会话过滤音频播放段 |
| `idx_obs_audio_events_ts` | `obs_audio_events(ts)` | **v14.0 新增**：音频交互事件时间窗倒序查询 |
| `idx_obs_audio_events_session_ts` | `obs_audio_events(session_id, ts)` | **v14.0 新增**：按会话筛选音频交互事件 |
| `idx_obs_audio_events_entity_ts` | `obs_audio_events(entity_type, entity_id, ts)` | **v14.0 新增**：按业务实体检索音频交互事件 |
| `idx_speaking_audio_takes_turn` | `speaking_audio_takes(speaking_turn_id, take_index)` | **v14.0 新增**：按口语轮次查询历史录音版本 |
| `idx_speaking_audio_takes_drill` | `speaking_audio_takes(review_drill_id, take_index)` | **v14.0 新增**：按复盘验收题查询口语历史版本 |
| `idx_speaking_audio_takes_session` | `speaking_audio_takes(speaking_session_id, created_at)` | **v14.0 新增**：按口语场次检索录音版本 |
| `idx_obs_capture_runs_ts` | `obs_capture_runs(ts)` | 时间窗审计、清理与最新记录倒序 |
| `idx_obs_capture_runs_outcome_ts` | `obs_capture_runs(outcome, ts)` | 按终态分布统计与失败记录下钻 |
| `idx_obs_capture_runs_fingerprint` | `obs_capture_runs(capture_fingerprint)` | 按指纹查询历史最新富度分 |
| `idx_obs_capture_runs_raw_capture` | `obs_capture_runs(raw_capture_id) WHERE raw_capture_id IS NOT NULL` | `raw_captures` 反向关联及清理保护白名单 |
| `idx_obs_capture_runs_session` | `obs_capture_runs(session_id, ts)` | 按会话筛选抓取记录 |
| `idx_obs_capture_runs_group` | `obs_capture_runs(attempt_group_id) WHERE attempt_group_id IS NOT NULL` | 按 `attempt_group_id` 串联同页多次抓取 |
| `idx_obs_perf_samples_kind_metric_ts` | `obs_perf_samples(sample_kind, metric_name, ts)` | 按类别与指标名做分位数聚合（含 `drill_eval_ms`、`recording_start_ms` 与 `recording_stop_ms`） |
| `idx_obs_perf_samples_ts` | `obs_perf_samples(ts)` | 全表时间窗扫描与按需 opt-in 清理 |
| `idx_raw_captures_status_created` | `raw_captures(status, created_at DESC, id DESC)` | 待解析/失败快照倒序检索（并前缀覆盖 `status` 单列查询） |
| `idx_review_drills_log` | `review_drills(log_id, sort_order, id) WHERE log_id IS NOT NULL` | 听/读套题有序拉取验收题与 `< 0.1ms` 进度聚合 |
| `idx_review_drills_writing` | `review_drills(writing_submission_id, sort_order, id) WHERE writing_submission_id IS NOT NULL` | 写作篇目有序拉取验收题与通关聚合 |
| `idx_review_drills_speaking` | `review_drills(speaking_session_id, sort_order, id) WHERE speaking_session_id IS NOT NULL` | 口语场次有序拉取验收题与通关聚合 |
| `idx_review_drills_qitem` | `review_drills(question_item_id) WHERE question_item_id IS NOT NULL` | 按 `question_items.id` 关联与外键级联删除加速 |
| `idx_review_drills_sturn` | `review_drills(speaking_turn_id) WHERE speaking_turn_id IS NOT NULL` | 按 `speaking_turns.id` 关联与外键级联删除加速 |

**Schema v10.0 新增下线 2 条计划表索引**（随 `plan_tasks` / `plans` 表一并在迁移时幂等 `DROP INDEX IF EXISTS` / `DROP TABLE IF EXISTS` 清理）：
- `idx_plans_active_id`（`plans(is_active, id DESC)`）：原激活计划检索索引，随 `plans` 表下线一并移除；
- `idx_plan_tasks_plan_sort`（`plan_tasks(plan_id, sort_order, id)`）：原计划任务排序索引，随 `plan_tasks` 表下线一并移除。

**Schema v9.1 已下线 4 条冗余/过度索引**（均于迁移时幂等 `DROP INDEX IF EXISTS` 清理）：
- `idx_materials_log`（`practice_materials(log_id, part)`）：与建表 `UNIQUE(log_id, part)` 自动唯一索引 100% 重复；
- `idx_raw_captures_status`（`raw_captures(status)`）：已被 `idx_raw_captures_status_created` 严格前缀覆盖；
- `idx_obs_ui_events_entity`（`obs_ui_events(entity_type, entity_id)`）：查询统一走 `idx_obs_ui_events_type_ts`，移除以消除 `obs_ui_events` 索引体积反超表体；
- `idx_obs_perf_samples_session`（`obs_perf_samples(session_id, ts)`）：保留 `idx_obs_perf_samples_ts` 与 `idx_obs_perf_samples_kind_metric_ts`，移除以避免性能表索引体积反超表体。

### 2.4 时区契约与跨表 SQL 换算

1. **`obs_*` 表统一采用 UTC ISO-8601**：`obs_sessions.started_at`/`ended_at` 与其余 4 张 `obs_*` 表的 `ts` 列均由 `ObsTimestamp` 使用 `gmtime_r` 格式化为 `YYYY-MM-DDTHH:MM:SS.sssZ`（固定 24 字符）。字符串比较与时间先后顺序完全一致，可直接走索引范围扫描（例如 `WHERE ts >= '2026-12-01T00:00:00.000Z'`）。
2. **业务表与 `raw_captures` 采用本机本地时间**：`practice_logs.created_at`、`writing_submissions.created_at`/`graded_at`、`speaking_sessions.created_at`/`updated_at`、`study_clips.created_at`/`updated_at`、`review_drills.passed_at`/`last_attempt_at`/`created_at`/`updated_at`、`raw_captures.created_at` 等均以 SQLite `datetime('now', 'localtime')` 写入 `YYYY-MM-DD HH:MM:SS`（无时区后缀）。
3. **跨表时间关联规则**：严禁直接比较裸 `obs_*.ts` 与裸 `*.created_at`。跨表关联时必须显式对齐到同一时区：

```sql
-- 方式 A：将 obs_* 的 UTC 时间转为本机时间再与业务表/raw_captures 对比
SELECT r.run_id,
       datetime(r.ts, 'localtime') AS run_local_ts,
       rc.id AS raw_capture_id,
       rc.created_at AS raw_local_ts
FROM obs_capture_runs r
JOIN raw_captures rc ON rc.id = r.raw_capture_id
WHERE datetime(r.ts, 'localtime') >= datetime('now', 'localtime', '-7 days');

-- 方式 B：将业务表/raw_captures 的本地时间转为 UTC 再与 obs_* 对比
SELECT rc.id, rc.status, datetime(rc.created_at, 'utc') AS raw_utc_ts
FROM raw_captures rc
WHERE datetime(rc.created_at, 'utc') >= datetime('2026-12-08T00:00:00.000Z');
```

### 2.5 低噪载荷约定（v9.1 起生效，v11.0 延续）

为抑制观测表随使用时长产生的体积膨胀，同时完整保留排障所需的真实诊断信号，自 Schema v9.1 起（v11.0 延续）对 3 张核心观测表的 JSON 载荷执行以下低噪约束：

1. **`obs_perf_samples.meta_json`（按需写入，常规检查点为 `NULL`）**：
   - 仅在携带有效诊断负载时写入紧凑 JSON，包括：`warm_resume_ms` 的 `db_changed` / 活跃页上下文、`pre_main_ms` 的 `clock_source`、`hang_ms` 的 `source` 与活跃页/分段上下文、MetricKit `callStackTree` 与异常明细、内存压力级别（`memory_pressure`）、`thermal_state` 档位标签、`disk_writes_bytes` 逻辑/物理写盘明细，以及 `obs_dropped_overflow` / `obs_failed_flush` 累计上下文。
   - 常规 `RuntimePerfSampler` 检查点（如 `launch_tti`、`tab_switch`、`app_resign_active`、`capture_complete`、`app_terminate`）不再向每条采样重复写入 `{"checkpoint":"..."}` 常量；无有效诊断负载时统一存 `NULL`。
2. **`obs_ui_events.meta_json`（零表列复读，空值存 `NULL`）**：
   - 严禁在 `meta_json` 中复读表列已有字段（例如 `tab_switch` 不再重复写与 `duration_ms` 同值的 `prev_duration_ms`、`clip_recall` 不再重复写与 `entity_id` 同值的 `clip_id`、`dict_lookup` 不再重复写与 `duration_ms` 同值的 `lookup_ms`、`test_open`/`test_leave` 不再重复写 `record_id`）。
   - 无额外扩展字段时统一存 `NULL`，不再写入空对象字符串 `"{}"`。
3. **`obs_capture_runs`（去双写 + 精简质量快照）**：
   - `meta_json` 不再双写已提升为独立列的 `saved_log_id`、`target_table`、`attempt_group_id`、`parse_source`（读路径优先读独立列，仅在独立列为空时回退读取历史行 `meta_json`），无其余遥测扩展字段时存 `NULL`。
   - `quality_json` 采用紧凑 JSON 并省略零值冗余键，仅编码非零或具有审计意义的字段；无异常的纯 `skipped_duplicate` 运行可省略 `quality_json` 存 `NULL`。

---

## 3. 事件与指标字典

### 3.1 `ObsUIEventType` 完整字典（42 项）

> 遵循第 2.5 节低噪载荷约定（v9.1 起生效）：`meta_json` 仅记录表列（`entity_type`、`entity_id`、`duration_ms`）未涵盖的扩展属性，空值统一存 `NULL`。

| `event_type` | 分组 | 典型 `entity_type` / `entity_id` | `duration_ms` 与核心 `meta_json` 说明 |
|---|---|---|---|
| `tab_switch` | 导航 | `tab` / 目标侧栏页名 | 记录上一活跃页停留时长 `duration_ms`；退出前结算最后活跃页 |
| `window_focus` | 生命周期 | `window` / `become_active` 等 | 须位于 `0.15s` 防抖之后触发，避免高频重复；开库前早期事件暂存缓冲后补录 |
| `practice_nav` | 刷题 | `practice` / 入口或路由 | 刷题页入口切换（剑雅/模考/真经）与路由跳转 |
| `test_open` | 复盘 | `test` 或 `practice_log` / 记录 ID | 打开套题复盘页，与 `test_leave` 成对统计 |
| `test_leave` | 复盘 | `test` 或 `practice_log` / 记录 ID | 离开套题复盘页并结算该次停留 `duration_ms` |
| `part_switch` | 复盘 | `part` / Part 编号 | 听/读复盘切换 Part 或 Passage |
| `question_click` | 复盘 | `question` / `<log_id>:Q<n>` 或题号 | 点击右侧错题定位原文或触发回放 |
| `transcript_block_click` | 复盘 | `transcript_block` / `block_id` | 点击阅读段落或听力脚本分句 |
| `review_action` | 复盘 | `review` / 动作类型 | 错因与蒙对标记修改、写作/口语右栏切换、口语 Turn 切换等操作 |
| `dashboard_action` | 总览 | `dashboard_skill` / `dashboard_pending_review` / `dashboard_clip_loop` / `dashboard` 等 | 总览四科切换（`skill_switch`）、手动刷新及右侧备考闭环动作（`meta_json.action` 含 `open_practice`、`open_pending_review`、`open_clips` 等） |
| `clip_open` | 词句 | `clip` / `clip_id` | 在词句页选中查看单条词句详情 |
| `clip_recall` | 词句 | `clip` / `clip_id` | 词句巩固单题提取结果与阶梯推进 |
| `clip_save` | 词句 | `clip` / `clip_id` 或 `skill` | 划词入库结果（`skill`、`inserted`、`has_note`、`trigger`） |
| `clip_action` | 词句 | `clip` / 动作名 | 词句搜索、筛选、排序、权重调整、标记掌握与删除 |
| `sprint_session` | 词句 | `sprint` / 会话标识 | 词句巩固冲刺起止、净耗时 `duration_ms`（接入窗口生命周期暂停/恢复）与通过率 |
| `dict_lookup` | 词句 | `dict` / 查词来源 | 本地查词气泡触发与耗时 |
| `capture_sheet_open` | 抓取 | `capture_sheet` / 页面类别 | 手动打开抓取确认 Sheet |
| `capture_queued` | 抓取 | `capture` / `page_kind` | 抓取任务进入解析/下载队列 |
| `ui_error` | 故障诊断 | `source_module` / 错误码 | 统一记录所有错误 Toast/告警（含音频加载、图片解码、词句读取、验收落库失败），同步写 `ObsLog.error` 与近期错误缓冲 |
| `web_health` | Web 健康 | `web` / 事件子类型 | 记录 `WKWebContent` 进程终止（含 30s 内崩溃次数与是否触发手动恢复）、非取消类导航失败（保留 `domain`/`code`/`provisional`、脱敏 host+path）、脚本注入/加载失败、内容规则编译失败 |
| `auth_state` | 登录态 | `auth` / 状态值 | 仅在登录态真实跃迁、收到 `api_401`/`api_7206`、`dom_api_conflict` 或 4 次探测未决时记录（附白名单 `reason`，严禁记凭证） |
| `media_gate` | 媒体下载 | `media_gate` / 触发原因 | `MediaDownloadGate` 触发 429/401/403 冷却或 5 分钟请求预算耗尽时的告警 |
| `memory_purge` | 内存治理 | `memory` / `warning` 或 `critical` | 响应系统内存压力执行 `ViewsMemoryCacheRegistry.purgeAll()` 的处理器数量、耗时与前后足迹变化 |
| `hotkey_action` | 快捷操作 | `hotkey` / 快捷键标识 | `WindowKeyDownMonitor` 快捷键命中记录 |
| `drill_session` | 复盘验收 | `practice_log` / `writing_submission` / `speaking_session` 与记录 ID | **v9.0 新增 / v11.0 扩展**：四科验收会话起止、通关/提交待批/中途退出/重测结算；接入 `ObservabilityLifecycleBridge` 暂停/恢复统计净前台时长 `duration_ms`；`meta_json` 含 `skill`、`target_table`、`target_id`、`outcome`（`started`/`passed`/`completed`/`cleared`/`submitted`/`awaiting_agy_review`/`abandoned`/`cancelled`）、`total_count`、`passed_count`、`attempts`、`all_passed`、`is_retest`、`exit_reason` |
| `drill_attempt` | 复盘验收 | `review_drill` 或科目名 / `drill_id` | **v9.0 新增 / v11.0 扩展**：听/读/写单题填空本地自动判分记录与口语复述录音提交记录；听/读/写 `meta_json` 含 `skill`、`drill_kind`（`cloze`）、`drill_id`、`attempt_number`、`passed`、`fail_reason`（`empty_input`/`incomplete_and_mismatch`/`mismatch`/`no_blanks`）、`blank_count`、`correct_blanks`、`eval_ms`、`is_requeue_retry`；口语提交 `meta_json` 含 `skill`（`"speaking"`）、`drill_kind`（`"spoken_retell"`）、`drill_id`、`speaking_turn_id`、`attempt_number`、`outcome`（`"submitted"`，无 `passed` 键，待 AGY 评判）、`audio_duration_ms`、`file_bytes`、`run_id`、`is_requeue_retry`（`duration_ms` 记录录音毫秒数） |
| `audio_recording` | 本地录音 | `audio_recorder` 或 `review_drill` / `run_id` 或 `drill_id` | **v11.0 新增**：`LocalAudioRecorder` 纯本地 `.m4a` 录音阶段遥测（`LocalAudioRecordingTelemetryStage`：`auth_request`/`mic_denied`/`recording_start`/`recorded`/`too_short`/`cancelled`/`error`）；`meta_json` 由 `LocalAudioRecordingTelemetryEvent.toObservabilityMeta` 生成（`run_id`、`stage`、`outcome`、`reason`、`start_ms`、`stop_ms`、`audio_duration_ms`、`file_bytes`、`sample_rate`、`channel_count`、`error_domain`、`error_code`、`error_message`），仅含聚合计量与脱敏错误元数据。历史库中残存的旧 `speech_recognition` 行在 `obs-summary` 读路径仍自动折叠计入 `recording_*` 统计桶 |
| `drill_sync` | 复盘验收 | `practice_logs` / `writing_submissions` / `speaking_sessions` 与记录 ID | **v9.0 新增**：`ielts-cli review-drills-sync` 与 `writing-review-update`/`speaking-review-update` 同步验收题落库审计；`meta_json` 含 `skill`、`target_table`、`target_id`、`total`、`inserted`、`updated`、`preserved_passed`、`deleted`、`strict`、`reset_progress`、`source` |
| `drill_grade` | 复盘验收 | `speaking_sessions` / `<session_id>` 或 `<id1,id2,...>` | `ielts-cli review-drills-grade` 单事务原子评判口语复述录音后的落库审计；`duration_ms` 为批改写库耗时，`meta_json` 含 `graded_count`、`passed_count`、`retry_count`、`drill_ids`、`session_ids`、`source`（`"review-drills-grade"`） |
| `screen_impression` | UX 遥测 | `screen` / 页面标识 | 页面曝光与净前台停留时长 `duration_ms` |
| `funnel_transition` | UX 遥测 | `funnel` / `from->to` | 核心备考闭环阶段流转（`dashboard` → `practice` → `capture` → `review` → `drill` / `clip_sprint`） |
| `optimistic_update` | UX 遥测 | 目标实体类型 / 实体 ID | 乐观更新提交（`committed`）或失败回滚（`rolled_back`）及耗时 |
| `edge_state` | UX 遥测 | `edge_state` / 边缘态枚举 | 空库、权限被拒、离线/空数据等边缘状态触达记录 |
| `error_recovery` | 故障诊断 | `recovery` / 动作类型 | 错误恢复路径（重试、降级、忽略等）记录 |
| `capture_dedup` | 抓取 | `capture` / 指纹或结果 | 重复抓取命中去重或原地升级记录 |
| `span_event` | 链路追踪 | `span` / `span_id` | 与 `trace_id` 关联的轻量链路事件标记 |
| `settings_change` | 设置 | `settings` / 配置键名 | 本地偏好或目标分设置变更审计 |
| `ui_click` | 全量交互（v14.0） | 控件或实体类型 / 控件 ID | 原生界面按钮、标签页、折叠面板点击（配 `source = 'native'`、`surface`、`control_id`） |
| `menu_action` | 全量交互（v14.0） | `menu` / 菜单项标识 | macOS 菜单栏与上下文菜单命令触发 |
| `web_click` | 刷题活动（v14.0） | `koolearn_web` / 控件标识 | 新东方刷题页内真实用户点击（`isTrusted`，150ms 防抖，标签截断 ≤120 字符） |
| `web_route` | 刷题活动（v14.0） | `koolearn_web` / 路由路径 | 新东方刷题页内 SPA 路由切换（`pushState`/`replaceState`/`popstate`/`hashchange`） |
| `web_submit` | 刷题活动（v14.0） | `koolearn_web` / 接口或提交类型 | 新东方刷题页提交作答或保存笔记（同步旁路写入 `obs_input_events`） |

### 3.2 音频播放段口径（`obs_audio_play_spans`）

- **最短持久化阈值**：`ObsAudioPlaySpanDraft.minimumPersistedDurationSec = 0.05` 秒（v14.0 自 `0.5s` 下调至 `0.05s` 以完整保留短句点播/跟读片段）。单次播放跨度小于 `0.05s` 或起止时间/倍速非有限正数时不入库，累加至 `ObservabilityRecorderStats.dropped_short_audio_span_count`。
- **标准触发源**：核心枚举 `ObsAudioTrigger` 包含 `play_button`、`seek`、`replay`、`question_replay`、`marker_tick`、`block_click`、`rate_change`；复盘组件另支持口语音频回放触发标识。
- **重听热区算法与科目隔离**：`fetchObservabilitySummary` 仅关联 `skill = 'listening'` 的播放段（与 `skill = 'speaking'` 严格隔离，防止同数值 `log_id` 碰撞），批量查询对应 `practice_materials.content_blocks_json`（分块 500 个 `log_id` 一批，消除 N+1），计算播放段 `[start_sec, end_sec]` 与各脚本句段的时间重叠，按命中次数与累计重叠秒数倒序输出 `transcript_block_heat`。

### 3.3 `ObsPerfMetricName` 与性能指标完整字典

`ObsPerfSampleKind` 包含 7 类枚举：`launch`、`fluidity`、`memory`、`cpu`、`energy`、`disk`、`stability`。

#### A. 启动与恢复（`sample_kind = 'launch'`）

| `metric_name` | 单位 | 采集方式与语义约束 |
|---|---|---|
| `pre_main_ms` | `ms` | 通过 `sysctl(KERN_PROC_PID)` 读取 `kp_proc.p_starttime` 与 `gettimeofday` 作差（`ObsLaunchClock.processAgeAtMainMs`）。属于 **wall-clock 语义**，在 `meta_json` 中显式标注 `"clock_source":"wall_clock_proc_starttime"`。重编 ad-hoc 包首次启动因 AMFI/Gatekeeper 扫描可能呈双峰分布，禁止与 post-main 单调时钟起点混算。 |
| `did_finish_launching_ms` | `ms` | 自 `ObsLaunchClock.mainEntryUptimeNs`（`mach_continuous_time()`）起算至 `applicationDidFinishLaunching` 回调的耗时。 |
| `db_open_ms` | `ms` | 本地 SQLite 打开与冷启动探针（`coldOpenProbeSQL`）或迁移完成的耗时。 |
| `initial_query_ms` | `ms` | 首屏初始总览数据加载完成耗时。 |
| `first_frame_ms` | `ms` | 自 `mainEntryUptimeNs` 起算至主窗口首帧 `CATransaction` 提交完成的耗时。 |
| `tti_ms` | `ms` | 经 `ObsLaunchClock.computeMonotonicTTIMs(firstFrameMs:initialQueryMs:)` 在「首帧渲染」与「首屏查库」两者皆就绪后结算，**强制满足冷启动单调序约束**：`did_finish_launching_ms <= first_frame_ms <= tti_ms`。 |
| `warm_resume_ms` | `ms` | 窗口从后台切回前台完成状态同步的耗时；`meta_json` 标注 `db_changed`（`"0"` 或 `"1"`，由 `DatabaseManager.hasExternalChange(from:to:)` 判定）。 |

#### B. 流畅度与交互响应（`sample_kind = 'fluidity'`）

| `metric_name` | 单位 | 采集方式与语义约束 |
|---|---|---|
| `hang_ms` | `ms` | 主线程卡顿时长。日常本地真来源为 `MainThreadHangObserver`（`CFRunLoopObserver`，默认阈值 `250ms`，`meta_json` 含 `source: "runloop_observer"` 与活跃页/分段）；同时兼容 MetricKit `MXHangDiagnostic`（`source: "metrickit"`）。 |
| `render_ms` | `ms` | 视图渲染模型构建（`buildRenderModel`）或总览数据模型装配超过 `50ms` 阈值时按需落盘的耗时。 |
| `audio_load_ms` | `ms` | 本地音频从发起加载至 `readyToPlay` 的耗时（慢路径采样，含验收切片音频 `> 50ms` 采样）。 |
| `image_load_ms` | `ms` | 作文图表与题目大图解码加载耗时（慢路径采样）。 |
| `drill_eval_ms` | `ms` | **v9.0 新增**（`ObsPerfMetricName.reviewDrillMetrics`）：本地确定性判分器（`ReviewVerificationEngine.evaluateCloze`）单次填空判分耗时（对应 `ObsSignposter.drills` 区间 `evaluateCloze`）。 |
| `recording_start_ms` | `ms` | **v11.0 新增**（`ObsPerfMetricName.reviewDrillMetrics`）：`LocalAudioRecorder` 初始化 `AVAudioEngine`、`LocalAudioFileWriter`（`.m4a` AAC 编码器）并启动本地麦克风采集的耗时（`LocalAudioRecorder` Signpost `start` 区间）。 |
| `recording_stop_ms` | `ms` | **v11.0 新增**（`ObsPerfMetricName.reviewDrillMetrics`）：自调用 `finishRecording()` 至停麦、冲刷并同步关闭 `AVAudioFile`（确保 `.m4a` `moov` 原子完整落盘）的收口耗时（`LocalAudioRecorder` Signpost `stop` 区间）。 |

#### C. 内存与缓存回收（`sample_kind = 'memory'`）

| `metric_name` | 单位 | 采集方式与语义约束 |
|---|---|---|
| `phys_footprint_bytes` | `bytes` | 主进程物理内存足迹（优先 `task_vm_info.phys_footprint`，回退 `rusage_info_v4.ri_phys_footprint`）。 |
| `peak_footprint_bytes` | `bytes` | 主进程生命周期峰值足迹（`max(ri_lifetime_max_phys_footprint, phys_footprint)`）。 |
| `compressed_bytes` | `bytes` | 主进程压缩内存字节（`task_vm_info.compressed`）。采用**稀疏落盘**：仅在值 `> 0` 或较上次采样发生变化时写入，消除内存充裕时 100% 恒零行噪音。 |
| `webkit_phys_footprint_bytes` | `bytes` | 通过 `proc_listchildpids` 遍历当前进程子进程并经 `proc_pid_rusage` 累加 `ri_phys_footprint`（覆盖 `WKWebContent` 等 WebKit 子进程），仅总值 `> 0` 时写入。 |
| `metrickit_peak_footprint_bytes` | `bytes` | MetricKit `MXMetricPayload.memoryMetrics.peakMemoryUsage` 独立指标名，与 `RuntimePerfSampler` 的 `peak_footprint_bytes` 隔离存储，避免不同统计周期与口径混桶。 |
| `purge_reclaimed_bytes` | `bytes` | 收到系统内存压力信号执行 `ViewsMemoryCacheRegistry.purgeAll()` 前后的 `phys_footprint_bytes` 回收差值。 |

#### D. CPU 与数据库耗时（`sample_kind = 'cpu'`）

| `metric_name` | 单位 | 采集方式与语义约束 |
|---|---|---|
| `active_cpu_pct` | `pct` | 两次采样区间内的进程 CPU 占用率（`(deltaUser + deltaSystem) / elapsedWallNs * 100`），要求间隔 `>= 1ms`。 |
| `thread_count` | `count` | 当前 Mach 线程数（`task_threads`）。 |
| `slow_query_ms` | `ms` | SQLite 单条查询达到 `>= 100ms` 阈值时记录的耗时。 |
| `metrickit_cumulative_cpu_s` | `s` | MetricKit `MXMetricPayload.cpuMetrics.cumulativeCPUTime` 累计 CPU 秒数（扩展指标名）。 |

#### E. 能耗与热状态（`sample_kind = 'energy'`）

| `metric_name` | 单位 | 采集方式与语义约束 |
|---|---|---|
| `idle_wakeups_per_s` | `wakeups_per_s` | 两次采样区间内 `(deltaPkgIdleWakeups + deltaInterruptWakeups) / elapsedSec`。 |
| `thermal_state` | `level` | 系统热状态档位（`0=nominal`、`1=fair`、`2=serious`、`3=critical`）。采用**稀疏落盘**：仅在档位 `> 0` 或状态变化时写入（附 `label` 元数据）。 |

#### F. 磁盘与数据库体积（`sample_kind = 'disk'`）

| `metric_name` | 单位 | 采集方式与语义约束 |
|---|---|---|
| `disk_writes_bytes` | `bytes` | 进程累计写盘字节（`max(ri_logical_writes, ri_diskio_byteswritten)`，`meta_json` 同时附两者明细）。 |
| `disk_writes_delta_bytes` | `bytes` | 相对上次采样的增量写盘字节（非负时写入），用于定位单段操作写放大。 |
| `metrickit_disk_writes_bytes` | `bytes` | MetricKit `MXMetricPayload.diskIOMetrics.cumulativeLogicalWrites` 独立指标名，避免与 `RuntimePerfSampler` 累计桶混杂。 |
| `db_file_bytes` | `bytes` | 运行时对主库文件 `data/ielts.db` 执行 `stat` 得到的字节数（`WorkbenchController` 采样）。 |
| `db_wal_bytes` | `bytes` | 运行时对 `data/ielts.db-wal` 执行 `stat` 得到的字节数，用于监控 WAL 水位。 |

#### G. 稳定性与自健康（`sample_kind = 'stability'`）

| `metric_name` | 单位 | 采集方式与语义约束 |
|---|---|---|
| `crash_count` | `count` | 崩溃计数（MetricKit `MXCrashDiagnostic` 或 WebKit 内容进程崩溃统计）。MetricKit 诊断在 `meta_json` 中保留截断至约 8KB 的 `callStackTree` JSON 以及 `exceptionType`/`signal`/`terminationReason`。 |
| `hang_count` | `count` | MetricKit `MXHangDiagnostic` 次数。 |
| `abnormal_exit_count` | `count` | MetricKit 前台异常退出、bad access 与 watchdog 退出总次数（`meta_json` 保留分项明细）。 |
| `db_busy_retries` | `count` | SQLite 发生 `SQLITE_BUSY`/`SQLITE_LOCKED` 退避重试的计数。 |
| `obs_dropped_overflow` | `count` | `ObservabilityRecorder` 因超出 `maxBufferedItems = 4096` 丢弃条目的增量（`meta_json.total_dropped` 记累计值）。 |
| `obs_failed_flush` | `count` | `ObservabilityRecorder` 异步落盘失败的增量（`meta_json.total_failed` 记累计值）。 |
| `metrickit_*` 扩展计数 | `count` | 包括 `metrickit_metric_payload_count`、`metrickit_cpu_exception_count`、`metrickit_disk_exception_count`。 |

### 3.4 抓取链路遥测、`parse_source` 与质量审计口径

#### 1) JS 桥接层遥测字段（[KoolearnCaptureBridge.js](../../app/Sources/Web/KoolearnCaptureBridge.js)）

自动抓取 IPC 信封、手动 `capture()` 与 `autoCaptureFailed` IPC 统一透传以下可观测字段（由 Swift 侧解析后将 `attempt_group_id`、`saved_log_id`、`target_table`、`parse_source` 写入各自独立列，仅将 `route_to_dispatch_ms`、`js_capture_ms`、`eval_js_ms`、`recent_errors`、媒体拆分与兜底拒因等其余遥测字段写入 `obs_capture_runs.meta_json`，严禁在 `meta_json` 重复双写上述 4 个独立列）：

| 字段 | 类型 | 语义与生命周期 |
|---|---|---|
| `attempt_group_id` | `string` | 格式 `ag_<ts36>_<seq>_<rand>`。冷加载或真实路由切换时生成；同页防抖、退避重试、`incomplete_retry`、`retryAutoCapture`、手动 `capture()` 与 `autoCaptureFailed` 共用同一 ID，真实路由切换才重置。 |
| `route_to_dispatch_ms` | `number` | 从进入当前路由到发出自动抓取 IPC 或手动 `capture()` 完成的耗时（ms，2 位小数，非负）。 |
| `js_capture_ms` | `number` | 自动抓取为 `capture()` + `JSON.stringify` 总耗时（ms）；手动为 `capture()` 执行耗时（ms）。 |
| `recent_errors` | `array` | 有界环形缓冲（最多 5 条 `[{stage, name, msg}]`），`msg` 最长 160 字符并前置脱敏 Cookie/Bearer/token/ticket/邮箱/手机号；包含 `tryRun`/`safeRun` 捕获及匹配桥接白名单的 `window.error`/`unhandledrejection`（5s 窗口限频 ≤ 3 条且连续去重）。 |
| `diagnostics` | `object` | 按路由重置计数（`js_errors`、`trimmed_excerpt`、`evicted_result_api`）及页生命周期累计计数（`total_js_errors`、`total_trimmed_excerpt`、`total_evicted_result_api`）。 |
| 登录态 `reason` | `string` | `ieltsWorkbenchLoginState` 白名单无凭证诊断原因：`api_401`、`api_7206`、`api_logout`、`api_not_login`、`api_auth_info`、`dom_logged_in`、`dom_logged_out`、`dom_api_conflict`、`cookie_change`、`poll_unresolved` 等。 |

#### 2) 抓取终态与解析来源枚举

- **`ObsCaptureOutcome`（8 项）**：
  - 成功类：`saved`（新写入）、`upgraded`（以更高富度覆盖升级）
  - 幂等/取消类：`skipped_duplicate`（指纹已存在且无更优数据）、`cancelled_superseded`（被新路由或新抓取取代）、`user_dismissed`（用户在确认弹窗取消）
  - 失败类（`isFailure == true`）：`incomplete`（数据不完整且重试耗尽）、`parse_error`（JSON/结构解析失败）、`media_failed`（必要音频或图表媒体缓存失败）
- **`parse_source` 枚举（5 项）**：
  - `api_split`：通过同域拆分接口（题干/解析/报告分离接口）组装解析
  - `api_direct`：通过单一结构化同域 API 响应直接解析
  - `ssr_next_data`：通过服务端渲染注入数据（如 `__NEXT_DATA__`）解析
  - `dom_fallback`：由 `parseDOMObjective` 等 DOM 兜底路径提取（`obs-summary` 单独统计 `dom_fallback_count`）
  - `snapshot_fallback`：结构化解析各分支均未命中，降级落盘 `raw_captures` 诊断快照（`obs-summary` 单独统计 `snapshot_fallback_count`，并在诊断元数据中记录脱敏命中 endpoint 路径及客观/写作/口语分支拒因）
- **媒体下载明细（`MediaCacheOutcome`）**：区分本地命中 `cacheHitCount` 与新下载 `downloadedCount`（恒有 `cachedCount == cacheHitCount + downloadedCount`），记录逐 URL 失败明细 `failures`（`kind`、`host`、`errorCode`、`httpStatus`、`retries`、脱敏 path）。

#### 3) 质量审计（`CaptureQualityAuditor`）与汇总口径

1. **统一富度评分**：所有抓取草稿的 `richness_tier` 与 `richness_score`（`detailScore`）均由 `CaptureRichnessScore.evaluate(_:attachmentStore:)` 单一口径计算，杜绝审计与升级判定口径不一致。
2. **异常码清单（`anomalies_json`）**：
   - 客观题：`empty_items`、`duplicate_question_numbers`、`incomplete_question_count`、`question_number_gap`、`score_mismatch`、`missing_correct_answer`、`all_empty_user_answers`、`missing_question_text`、`missing_reading_passage`、`missing_listening_transcript`、`missing_listening_audio`、`uncached_listening_audio`、`missing_listening_timestamps`、`missing_diagram_image`、`uncached_group_image`
   - 写作：`missing_writing_prompt`、`missing_writing_essay`、`zero_word_count`、`missing_task1_chart_image`、`uncached_writing_image`
   - 口语：`empty_speaking_questions`、`missing_speaking_user_audio`、`missing_speaking_question_text`、`uncached_speaking_user_audio`、`uncached_speaking_question_audio`
   - 通用：`media_download_failed`、`empty_media_file`（本地缓存文件存在但为 0 字节）、`snapshot_fallback`（动态记录实际 `persistedStatus` 或 `draft_status`，不再硬编码 `status=pending`）、`regression`
3. **回归判定与防误报**：
   - `obs-audit` 判定 `regression` 必须同时满足 `richness_after < richness_before` 且 `outcome NOT IN ('skipped_duplicate', 'cancelled_superseded')`，消除重复访问结果页跳过入库造成的假阳性回归。
   - 写作回归检测仅在缺题干/缺正文/零词数/Task 1 缺图，或 `richnessBefore >= 60` 且跌破 `75%` 时触发；口语回归检测在缺题/缺用户录音，或 `richnessBefore > 0` 且跌破 `85%` 时触发。
4. **成功率与耗时分位数**：
   - `overall_success_rate = (saved + upgraded + skipped_duplicate) / total_runs`。
   - `effective_success_rate` 按 `attempt_group_id`（为空时回退 `run_id`）去重统计：同组只要存在 `saved` 或 `upgraded` 记为有效成功组，仅含失败终态记为失败组，计算 `effective_ok_groups / (effective_ok_groups + effective_fail_groups)`。
   - `parse_ms`、`media_ms`、`db_ms` 的 `avg`/`p50`/`p95` 仅纳入严格大于 `0` 的有限样本，避免跳过或未执行阶段的 `0ms` 拉低延迟分布。

### 3.5 复盘验收、本地录音与口语批改汇总口径（`ObsSummaryReport.review_drills_summary`）

`DatabaseManager.fetchObservabilitySummary`（及 `ielts-cli obs-summary`）在 `ObsSummaryReport` 中提供可选字段 `review_drills_summary: ObsReviewDrillsSummary?`（Swift 便捷属性 `reviewDrillsSummary`）：

- **向后兼容省略与历史折叠原则**：仅当查询时间窗与会话过滤条件内存在至少 1 条 `drill_session`、`drill_attempt`、`audio_recording`（含向后兼容折叠的历史 `speech_recognition` 行）、`drill_sync` 或 `drill_grade` 事件时，才执行二次聚合查询并输出 `review_drills_summary`；无相关事件时保持 `nil` 并在 JSON 中省略，确保既有调用方 100% 兼容。
- **`ObsReviewDrillsSummary` 字段口径**：

| 字段名 | 类型 | 聚合口径说明 |
|---|---|---|
| `session_total` | `Int` | 验收会话终态总数（存在终态事件时统计终态行并排除 `started`；仅含 `started` 时回退原始行数） |
| `session_passed_count` | `Int` | `outcome`/`status`/`action` 为 `passed`、`completed`、`cleared` 的会话数 |
| `session_submitted_count` | `Int` | **v11.0 新增**：`outcome`/`status`/`action` 为 `submitted`、`awaiting_agy_review` 的会话数（口语复述完成录音提交、等待 AGY 批改） |
| `session_abandoned_count` | `Int` | `outcome`/`status`/`action` 为 `abandoned`、`cancelled`、`canceled`、`exited`、`quit` 的会话数 |
| `session_by_outcome` | `[String: Int]` | `drill_session` 原始终态/动作分布字典 |
| `attempt_total` | `Int` | `drill_attempt` 总尝试次数（`attempt_passed_count + attempt_failed_count + attempt_submitted_count`） |
| `attempt_passed_count` / `attempt_failed_count` | `Int` | 已判分尝试的通过次数与失败次数（优先读 `meta.passed`，回退 `meta.outcome`/`result`；未带 `passed` 且 `outcome` 为 `submitted` / `awaiting_agy_review` 的口语待评提交不计入 `attempt_failed_count`） |
| `attempt_submitted_count` | `Int` | **v11.0 新增**：未带 `meta.passed` 且 `meta.outcome`/`result` 为 `submitted` 或 `awaiting_agy_review` 的口语提交待评次数 |
| `attempt_pass_rate` | `Double` | 已判分通过率：`attempt_passed_count / (attempt_passed_count + attempt_failed_count)`（排除未评判的 `submitted` 行，无已判分样本时为 `0`，保留 4 位小数） |
| `attempt_by_skill` | `[ObsReviewDrillSkillStat]` | 按 `listening → reading → writing → speaking` 固定顺序输出各科 `attempt_count`（`passed_count + failed_count + submitted_count`）、`passed_count`、`failed_count`、`submitted_count`、`pass_rate`（`passed_count / (passed_count + failed_count)`） |
| `attempt_fail_reasons` | `[String: Int]` | 失败尝试的 `fail_reason` / `reason` / `error_code` 计数分布（排除未评判的 `submitted` 行） |
| `recording_total` | `Int` | **v11.0 新增**：`audio_recording` 遥测事件总数（同时向后兼容折叠历史 `speech_recognition` 行） |
| `recording_success_count` | `Int` | **v11.0 新增**：`outcome`/`stage`/`status`/`error_code` 为 `recorded`、`submitted`、`success`、`ok`、`recognized`、`finalized` 的次数 |
| `recording_failed_count` | `Int` | **v11.0 新增**：其余异常或失败终态次数（已排除 `cancelled`/`canceled`/`auth_request`/`authrequest`/`recording_start`/`recordingstart` 中间态与主动取消态） |
| `recording_mic_denied_count` | `Int` | **v11.0 新增**：`mic_denied`、`micdenied`、`permission_denied`、`denied`、`restricted`、`not_authorized`、`unauthorized`、`speech_denied` 次数 |
| `recording_too_short_count` | `Int` | **v11.0 新增**：`too_short`、`tooshort`、`no_speech`、`empty`、`silence`、`no_audio`、`empty_transcript` 次数 |
| `recording_by_outcome` | `[String: Int]` | **v11.0 新增**：本地录音（及折叠的历史语音行）各阶段/终态分布字典 |
| `sync_count` | `Int` | `drill_sync` 事件总次数（含 `review-drills-sync` 与写作/口语一体回填同步） |
| `grade_batch_count` | `Int` | **v11.0 新增**：`drill_grade` 口语复述批改批次总次数 |
| `grade_passed_count` | `Int` | **v11.0 新增**：`drill_grade` 累计判定通过的口语复述题数（累加 `meta.passed_count` / `passed`） |
| `grade_retry_count` | `Int` | **v11.0 新增**：`drill_grade` 累计判定需重练的口语复述题数（累加 `meta.retry_count` / `failed_count` / `retry`） |

---

## 4. 统一日志（`ObsLog`）、脱敏护栏（`ObsSanitizer`）与本地录音隐私护栏

### 4.1 统一日志子系统与分类

全仓 Swift 模块（`Data`、`Web`、`Views`、`App`）以及 `ObsSignposter`、`build_app.sh` 默认 `CFBundleIdentifier` 统一使用单一标识：

- **Subsystem**：`io.github.nanzhi84.IELTSWorkbench`
- **标准 Category**：
  - `Database`：建库、迁移、只读探针、慢查询（`>= 100ms`）、`SQLITE_BUSY` 重试、读连接重建、SQLite 绑定/执行错误
  - `Observability`：`ObservabilityRecorder` 刷盘失败、退避状态、终止同步刷盘错误、表清理与 WAL checkpoint 摘要
  - `Attachments`：附件落盘、`flock` 加锁、`media_url_index.json` 损坏备份、图片缓存清理
  - `Performance`：`MainThreadHangObserver` 主线程卡顿告警、`ObsSignposter` 区间打点、内存压力回收
  - `Capture`：解析降级、质量审计告警、媒体下载与防封熔断
  - `UI`：错误 Toast 留痕、音频加载/图片解码/字体注册/词句读取异常
  - `Web`：`WKWebContent` 进程终止、导航失败、脚本注入失败、内容规则编译错误、登录态跃迁
  - `Lifecycle`：会话起止、前台恢复、应用退出清理
  - `ReviewDrills`（`ObsLog.drills` / `ObsSignposter.drills`，**v9.0 新增**）：`syncReviewDrills`、`submitSpokenReviewDrillRecording`、`gradeReviewDrills` 原子写库摘要、本地填空判分（`beginDrillsInterval(_:)`）、切片音频加载与验收写库错误
  - `LocalAudioRecorder`（`ObsLog.audioRecorder` / `ObsSignposter.audioRecorder`，**v11.0 新增**）：纯本地 `.m4a` 录音器（`LocalAudioRecorder.swift`）启停、麦克风权限状态、Signpost 区间（`start` / `recording` / `stop`、`beginAudioRecorderInterval(_:)`）与编码写入错误
  - `General`：通用默认分类

### 4.2 常用 `log show` / `log stream` 排查命令

```bash
# 1. 查看最近 1 小时全部警告与错误日志
log show --predicate 'subsystem == "io.github.nanzhi84.IELTSWorkbench" AND messageType >= 16' --last 1h --style compact

# 2. 按分类查看数据库或抓取链路详细日志（含 info / debug）
log show --predicate 'subsystem == "io.github.nanzhi84.IELTSWorkbench" AND category IN {"Database", "Capture", "Web"}' --last 30m --info --debug

# 3. 排查主线程卡顿与内存回收日志
log show --predicate 'subsystem == "io.github.nanzhi84.IELTSWorkbench" AND category == "Performance"' --last 2h --info

# 4. 排查四科复盘验收同步/批改与本地录音日志（仅输出聚合计量与脱敏错误元数据）
log show --predicate 'subsystem == "io.github.nanzhi84.IELTSWorkbench" AND category IN {"ReviewDrills", "LocalAudioRecorder"}' --last 1h --info

# 5. 实时流式观测当前运行实例日志
log stream --predicate 'subsystem == "io.github.nanzhi84.IELTSWorkbench"' --level info
```

说明：`messageType >= 16` 对应 `error`（16）与 `fault`（17）；如需包含 `default`/`info` 级别的 warning/notice，可去掉 `messageType` 条件并附带 `--info`。

### 4.3 `ObsSanitizer` 脱敏规则

所有进入 `obs_*` 表、`raw_captures`、`ObsLog` 与内存近期错误缓冲的外部 URL、错误详情及元数据均强制经过 `ObsSanitizer`：

1. **URL 脱敏（`sanitizeURL`）**：
   - 使用 `URLComponents` 解析并清洗：`user` 与 `password` 替换为 `REDACTED`；命中敏感参数名的 query item 与 `#fragment` 键值统一替换为 `REDACTED`；URL 非法无法解析时回退正则替换。
   - 敏感参数识别同时覆盖：
     - 精确词表：`token`、`ticket`、`cookie`、`auth`、`authorization`、`sign`、`signature`、`key`、`secret`、`password`、`passwd`、`pwd`、`session`、`sid`、`jsessionid`、`phone`、`mobile`、`email`、`mail`、`user`、`username`、`userid`、`account`、`accountid`
     - 敏感子串：`token`、`ticket`、`cookie`、`auth`、`signature`、`secret`、`password`、`passwd`、`session`、`phone`、`mobile`、`email`、`account`
     - 标识符切词：对下划线、连字符、点号、中括号及驼峰命名（如 `accessToken`、`xdf_sid`）拆词后匹配精确词表
2. **自由文本脱敏（`sanitizeText(_:maxLength:)`，默认 `maxLength = 512`）**：
   - 先扫描文本中内嵌的 `http(s)://` URL 并调用 `sanitizeURL`；
   - 将 `Bearer <value>` 替换为 `Bearer REDACTED`；
   - 将敏感键值对（`token=...`、`cookie:...`、`api_key=...`、`phone=...` 等）的值替换为 `REDACTED`；
   - 将邮箱地址替换为 `[REDACTED_EMAIL]`，中国大陆 11 位手机号替换为 `[REDACTED_PHONE]`；
   - 超过 `maxLength` 时截断并追加 `…`。
3. **字典元数据脱敏（`sanitizeMetaDictionary`）**：
   - 键名为 `url`/`source_url` 或以 `_url` 结尾时走 `sanitizeURL`；
   - 键名命中敏感参数名时整值替换为 `REDACTED`；
   - 键名包含 `error`/`detail`/`message` 时走 `sanitizeText(..., maxLength: 512)`。
4. **诊断快照与 JS 侧前置脱敏**：`KoolearnCaptureParser` 对非 JSON 原始文本同样先脱敏再截断，不原样落盘；`KoolearnCaptureBridge.js` 的 `recent_errors` 在跨 IPC 传给 Swift 前已执行一轮凭证脱敏与 160 字符截断。

### 4.4 本地录音器隐私、TCC 与零定时器护栏（Schema v11.0）

口语语义复述验收（`spoken_retell`）使用的 [LocalAudioRecorder.swift](../../app/Sources/Views/Shared/LocalAudioRecorder.swift) 严格遵守以下 4 条本地隐私、TCC 权限与零定时器运行红线：

1. **纯本地 `.m4a` 录制与零云端上传（无语音识别框架依赖）**：仅依赖 `AVFoundation` 与 `AppKit`，**零 `Speech` 框架引入、零云端上传、零后台 AI 调用**。`LocalAudioFileWriter` 线程安全地接受任意 macOS 硬件麦克风 `AVAudioFormat`（兼容 1ch/2ch/多声道、8kHz–96kHz、Float32/Int16/Int32、交错/非交错格式）并编码为本地 `.m4a`（`kAudioFormatMPEG4AAC`），调用 `finishRecording()` 时先同步冲刷并关闭 `AVAudioFile`（确保 `moov` 原子完整落盘）再触发 `onRecordingFinished`；提交落盘的附件相对路径写入 `review_drills.user_audio_local_path` 并自动纳入 `AttachmentStore` 孤儿清理保护白名单。
2. **仅需麦克风 TCC 权限（已移除语音识别权限与离线识别依赖）**：[build_app.sh](../../app/scripts/build_app.sh) 生成的 `Info.plist` **仅需声明 `NSMicrophoneUsageDescription`**，由 `AVCaptureDevice.authorizationStatus(for: .audio)` / `AVCaptureDevice.requestAccess(for: .audio)` 统一校验与申请；权限被拒或受限时进入 `.microphonePermissionDenied` 状态并上报 `stage = "mic_denied"`，提供 `openMicrophonePrivacySettings()` 直达系统设置麦克风隐私页。
3. **低噪隐私遥测与临时文件零泄漏**：`LocalAudioRecordingMetrics.toObservabilityMeta` 与 `LocalAudioRecordingTelemetryEvent.toObservabilityMeta` 仅输出 `run_id`、`stage`、`outcome`、`reason`、`start_ms`、`stop_ms`、`audio_duration_ms`、`file_bytes`、`sample_rate`、`channel_count` 及经 `ObsSanitizer.sanitizeOptionalText(..., maxLength: 256)` 脱敏截断的错误字段，绝不写入本地路径或口语内容；录音过短（默认 `defaultMinValidDurationSec = 0.6` 秒）、空文件、取消、写入异常或 `deinit` 时立即删除临时 `.m4a` 文件，防止残留临时音频。
4. **生命周期自动清理与零空闲定时器**：接入 `ObservabilityLifecycleBridge`，窗口失焦（`app_resign_active`）、隐藏（`window_hidden`）、应用退出（`app_terminate`）或音频硬件配置变更（`audio_configuration_changed`）时自动停麦、卸载 `AVAudioEngine` Tap 并删除未提交临时文件；`inputLevel` 与 `elapsedSeconds` 直接由音频 Tap 回调经 `OSAllocatedUnfairLock` 按 `50ms`（20Hz）节流回主线程，全链路零空闲轮询定时器。

---

## 5. 无 TTL 留存策略与 12 项 SLO 健康预算

### 5.1 观测表与诊断快照留存配置（Schema v14.0 无 TTL 策略）

自 Schema v14.0 起，全部 7 张 `obs_*` 表与 `speaking_audio_takes` 采用**默认无 TTL 长期留存**策略（`DatabaseHealthReport.no_ttl_enabled` 动态反映实际策略，默认在 `user_version >= 1400` 且未配置 `settings.obs_no_ttl_enabled = 0` 时为 `true`）：

| 目标表 | 默认留存策略 | opt-in 手动裁剪（`ielts-cli obs-prune`） | 特殊保留规则 |
|---|---|---|---|
| `obs_ui_events` / `obs_input_events` / `obs_audio_events` / `obs_audio_play_spans` / `obs_perf_samples` / `obs_capture_runs` / `obs_sessions` | **无自动 TTL / 无行数自动淘汰** | 不传正向 `--*-days` / `--max-*-rows` 时执行安全空操作（删 0 行）；显式传参时按 `ts ASC, id ASC` 裁剪指定表 | `obs_capture_runs` 异常/失败/升级记录保留 `max(captureRetentionDays * 2, 365)` 天 |
| `speaking_audio_takes` | **只增不删（永久留档）** | 不参与 `obs-prune` | 所有引用音频路径纳入 `AttachmentStore` 孤儿清理保护白名单 |
| `raw_captures` | 14 天清洁快照瘦身（保留最近 20 条干净 `parsed` 快照） | `obs-prune-raw-captures` | 超期干净 `parsed` 记录将 `payload_json` 替换为 `{"pruned":true}`；永久保留 `status = 'failed'` 及被异常 `obs_capture_runs` 引用的快照 |

默认诊断查询时间窗为 **30 天**（`DatabaseManager.defaultDiagnosticsWindowDays = 30`）；CLI 传入 `--since all` 或 `--session-id <uuid>` 可查全历史。

### 5.2 启动低优先级维护与 `data/backups/` 滚动清理

1. **启动后台维护流水线**：冷启动就绪后（非批量截图模式），应用在 `.utility` 后台队列执行维护（**已移除自动 `pruneObservabilityTables()`**）：
   1. `pruneOldCleanRawCaptures(olderThanDays: 14, keepLatestClean: 20)`：瘦身超期干净诊断快照；
   2. `checkpointWALPassive()`：执行 `PRAGMA wal_checkpoint(PASSIVE)`，在不阻塞读写连接的前提下将 WAL 帧回写主库，压降 `-wal` 水位（退后台若 `-wal > 2 MB` 亦自动触发被动 checkpoint）。
   各步结果记入 `ObsLog.observability.info`，异常记入 `ObsLog.observability.error`。如需手动裁剪观测表，可通过 `ielts-cli obs-prune --db data/ielts.db --ui-days <N> ... --checkpoint` 显式 opt-in 触发。
2. **`data/backups/` 滚动清理建议**：`data/backups/` 用于手工备份（已被 `.gitignore` 忽略，不由 App 自动删除）。建议操作大版本 Schema 迁移或批量 AGY 写回前按日期创建备份，日常按滚动策略保留最近 **7 天**或最近 **5 组**备份；删除旧备份时须将配套的 `.db`、`.db-wal`、`.db-shm` 成组移除，避免残留孤立 WAL 文件占用磁盘或引发误恢复。

### 5.3 关键 SLO 预算与健康基线（`evaluateSLOReport` 12 项检查）

日常通过 `ielts-cli obs-slo`、`ielts-cli db-health`、`ielts-cli obs-perf`、`ielts-cli obs-summary`、App 内 `DiagnosticsSheetView` 以及 `scripts/benchmark_perf.py --compare-live-obs data/ielts.db` 对照以下预算巡检：

| 维度（SLO Check ID） | 监控指标 | 健康目标（SLO） | 警戒阈值与处置 |
|---|---|---|---|
| 冷启动时序（`cold_launch_tti`） | `tti_ms` 与阶段单调序 | p50 ≤ 350ms、p95 ≤ 600ms；恒满足 `did_finish_launching_ms <= first_frame_ms <= tti_ms` | p95 > 800ms 为 critical；排查 `db_open_ms` / `initial_query_ms` 与首帧挂载路径 |
| 热恢复缓存（`warm_resume_cache`） | `warm_resume_ms` 与 `db_changed` | 非外部写切回前台 `db_changed="0"` 占比 100%，p50 ≤ 15ms、p95 ≤ 40ms | p95 > 100ms 为 critical；若无外部写仍出现 `db_changed="1"`，核查 `databaseChangeToken()` |
| 主线程流畅度（`main_thread_fluidity`） | `fluidity/hang_ms`、`hitch_ms` | 日常会话 `hang_ms`（≥ 250ms）为 0 次，单次 < 500ms；轻卡顿 p95 < 120ms | 单次 ≥ 500ms 或累计 ≥ 3 次为 critical；联查 `obs-events` 与 `log show --category Performance` |
| SQLite 与 WAL（`sqlite_wal_health`） | `db_wal_bytes`、完整性（无 TTL 豁免 40% 占比） | `db_wal_bytes` ≤ 2 MB；`quick_check_ok = true`、`foreign_key_violations = 0`、`db_busy_retries = 0`、单条 SQL < 100ms；动态输出 `no_ttl_enabled` | `db_wal_bytes > 4 MB` 或完整性/FK 异常为 critical；可触发被动 checkpoint |
| 抓取成功率与回归（`capture_effective_success`、`capture_regressions`） | `effective_success_rate`、`regression_count` | 按 `attempt_group_id` 去重有效成功率 ≥ 98%，`regression_count = 0`，`empty_media_file = 0` | 成功率 < 90% 或 `regression_count > 0` 为 critical；通过 `obs-audit` / `obs-runs` 排查 |
| 复盘验收与录音（`review_drills_recording`） | `drill_eval_ms`、`recording_start_ms`、`recording_stop_ms`、`recording_failed_count` | `drill_eval_ms` p95 ≤ 10ms；`recording_start_ms` p95 ≤ 300ms；`recording_stop_ms` p95 ≤ 200ms；`recording_failed_count = 0` | 录音失败 > 0 为 critical；排查 `obs-events --event-type audio_recording` |
| 乐观更新可靠性（`optimistic_reliability`） | `optimistic_rollback_rate` | 回滚率 ≤ 2.0% | 回滚率 > 10.0% 为 critical；排查 `obs-events --event-type optimistic_update` |
| 观测队列自健康（`recorder_self_health`） | `obs_dropped_overflow`、`obs_failed_flush`、`obs_backpressure_count` | 溢出丢弃 0、刷盘失败 0、背压 0 | 溢出或刷盘失败 > 0 为 critical，背压 > 0 为 warning |
| UI 错误率（`ui_error_rate`） | `ui_error / total_events` | 错误率 ≤ 1.0% | > 1.0% 为 warning，> 5.0% 为 critical；在 `DiagnosticsSheetView` 切至持久化 SQLite 或运行 `obs-events --event-type ui_error` |
| WebView 运行健康（`web_health_failures`） | `web_health` 失败与 `WKWebContent` 进程终止 | 失败 0 次 | ≥ 1 次失败为 warning，≥ 3 次失败或出现进程终止为 critical；排查 `obs-events --event-type web_health` |
| v14 轨迹表写入健康（`v14_telemetry_ingestion`） | `obs_input_events`、`obs_audio_events`、`speaking_audio_takes` | 3 张 v14 表齐全且活跃会话有正常写入 | 缺表为 critical；存在音频播放段但 `obs_audio_events = 0` 或活跃 UI ≥ 20 但 v14 轨迹为 0 为 warning |
