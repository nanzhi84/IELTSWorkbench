# IELTS Workbench Schema v14.0 全量学习轨迹观测、无 TTL 留存与刷题活动采集增补规范

本文档作为 [schema-v13-canonical-identity-supplement.md](schema-v13-canonical-identity-supplement.md) 与 [observability-spec.md](observability-spec.md) 的增补规范，记录 Schema v14.0（`PRAGMA user_version = 1400`，`settings.schema_version = '14.0'`）的全量交互/输入/音频轨迹表结构、无 TTL 长期留存策略、`ObsSanitizer` 脱敏边界收窄、新东方刷题 `WKWebView` 活动采集契约（`ieltsWorkbenchPracticeActivity`）以及只读 CLI 扩展接口。

事实源：[init_db.py](../../scripts/init_db.py)、[ObservabilityModels.swift](../../app/Sources/Data/ObservabilityModels.swift)、[ObservabilityRecorder.swift](../../app/Sources/Data/ObservabilityRecorder.swift)、[DatabaseManager+Observability.swift](../../app/Sources/Data/DatabaseManager+Observability.swift)、[KoolearnCaptureBridge.js](../../app/Sources/Web/KoolearnCaptureBridge.js)、[KoolearnWebView.swift](../../app/Sources/Web/KoolearnWebView.swift) 与 [main.swift](../../app/Sources/CoreCLI/main.swift)。

---

## 1. Schema v14.0 基线变更与 v15.0 抓取去重索引增补（18 张表 / 67 条显式索引）

全库由 v13.0 的 15 张表扩展为 **18 张表**（11 张业务与轨迹主表 + 7 张 `obs_*` 观测表），显式索引由 v13.0 的 44 条增至 v14.0 的 57 条，并在 Schema v15.0（`PRAGMA user_version = 1500`，`settings.schema_version = '15.0'`）中为抓取去重键（`normalized_fingerprint`、`authoritative_record_key`、`content_digest`、`user_audio_match_key`）再增 10 条部分索引至 **67 条显式索引**。支持从 `user_version >= 1200`（v12 / v13 / v14）幂等平滑升级至 `1500`，迁移前自动在 `backups/` 生成 WAL 安全单文件快照。

### 1.1 新增 3 张表（15 → 18）

| 表名 | 归类 | 列数 | 职责与留存语义 |
| :--- | :--- | :---: | :--- |
| `obs_input_events` | 观测轨迹 | 15 | 统一记录原生与新东方刷题页内的学习输入、编辑、提交、草稿快照与预存修改（`content_text`、`previous_text`、`content_hash`、`source`、`surface`、`field_name`、`action`、`trigger`、`outcome`、`meta_json`） |
| `obs_audio_events` | 观测轨迹 | 25 | 精细记录听/口原生播放器和刷题网页音频的播放、暂停、跳转、拖动（`scrub_start`/`scrub_commit`/`scrub_cancel`）、倍速、切轨、打点点击与加载错误事件（按 `play_session_id` 串联） |
| `speaking_audio_takes` | 业务轨迹（只增不删） | 21 | 口语录音全历史留档（`source_kind` 区分 `koolearn_capture`、`drill_submitted` 等；`take_index` 递增、`is_active` / `superseded_by_take_id` 标记最新有效版），所有引用路径自动纳入附件孤儿清理保护白名单 |

### 1.2 扩展既有表列与迁移回填

1. **`obs_ui_events`（+4 列）**：
   - 新增 `source TEXT NOT NULL DEFAULT 'native'`、`surface TEXT NOT NULL DEFAULT ''`、`control_id TEXT NOT NULL DEFAULT ''`、`trace_id TEXT`。
   - 迁移时从存量 `meta_json` 自动回填 `trace_id`，支持 `obs-events` / `obs-trace` 走索引检索。
   - `ObsUIEventType` 增至 **42 项**，新增：`ui_click`、`menu_action`、`web_click`、`web_route`、`web_submit`。
2. **`obs_audio_play_spans`（+14 列）**：
   - 新增 `skill`、`entity_type`、`entity_id`、`speaking_turn_id`、`review_drill_id`、`bar_surface`、`track_kind`、`audio_take_id`、`audio_local_path`、`play_session_id`、`track_duration_sec`、`wall_listened_ms`、`end_reason`、`coverage_ratio`。
   - 迁移时按 `trigger LIKE 'speaking:%'` 与否回填存量行的 `skill` / `entity_type` / `entity_id`，并固定听力热区统计仅关联 `skill = 'listening'` 记录；最短入库片段阈值调整为 `0.05s`。
3. **`speaking_audio_takes` 存量回填**：
   - 迁移时幂等回填存量 `speaking_turns.user_audio_local_path`（`source_kind = 'koolearn_capture'`）与 `review_drills.user_audio_local_path`（`source_kind = 'drill_submitted'`）。

### 1.3 v14.0 新增 12 条索引（44 → 56）

1. **`obs_ui_events`（+2，共 5 索引）**：
   - `idx_obs_ui_events_trace_id`：`obs_ui_events(trace_id) WHERE trace_id IS NOT NULL`
   - `idx_obs_ui_events_surface_ts`：`obs_ui_events(surface, ts)`
2. **`obs_input_events`（+4）**：
   - `idx_obs_input_events_ts`：`obs_input_events(ts)`
   - `idx_obs_input_events_session_ts`：`obs_input_events(session_id, ts)`
   - `idx_obs_input_events_entity_ts`：`obs_input_events(entity_type, entity_id, ts)`
   - `idx_obs_input_events_surface_ts`：`obs_input_events(surface, ts)`
3. **`obs_audio_events`（+3）**：
   - `idx_obs_audio_events_ts`：`obs_audio_events(ts)`
   - `idx_obs_audio_events_session_ts`：`obs_audio_events(session_id, ts)`
   - `idx_obs_audio_events_entity_ts`：`obs_audio_events(entity_type, entity_id, ts)`
4. **`speaking_audio_takes`（+3）**：
   - `idx_speaking_audio_takes_turn`：`speaking_audio_takes(speaking_turn_id, take_index)`
   - `idx_speaking_audio_takes_drill`：`speaking_audio_takes(review_drill_id, take_index)`
   - `idx_speaking_audio_takes_session`：`speaking_audio_takes(speaking_session_id, created_at)`

---

## 2. 无 TTL 长期留存策略与诊断默认时间窗

1. **全量行为轨迹无 TTL 留存**：
   - 全部 7 张 `obs_*` 表与 `speaking_audio_takes` 默认**不设自动 TTL 淘汰**，App 启动维护任务已移除 `pruneObservabilityTables()` 自动清理。
   - `ielts-cli obs-prune` 不传任何正向 `--*-days` / `--max-*-rows` 时执行安全空操作（删除 0 行）；仅在用户显式传入 opt-in 保留参数（如 `--ui-days`、`--perf-days`、`--audio-days`、`--capture-days`、`--input-days`、`--audio-events-days`、`--max-*-rows`）时才裁剪指定表。
   - `db-health` 与 `obs-slo` 豁免无 TTL 模式下的 `obs_*` 40% 体积占比告警（输出 `no_ttl_enabled: true` 并拆分轨迹表与性能表占用），继续监控 `quick_check`、外键完整性与 WAL 体积（`<= 2 MB` 正常、`> 4 MB` 告警；应用退后台若 `-wal > 2 MB` 自动触发被动 `PASSIVE` checkpoint）。
2. **`raw_captures` 保留 14 天清洁快照瘦身**：
   - 仅 `raw_captures` 维持启动后 14 天清洁快照 `payload_json` 瘦身（`pruneOldCleanRawCaptures(olderThanDays: 14, keepLatestClean: 20)`，替换为 `{"pruned":true}`），所有 `status = 'failed'` 及存在异常/退化的快照永久保留。
3. **30 天默认诊断查询窗**：
   - `obs-summary`、`obs-perf`、`obs-slo` 与 App 内诊断面板默认聚合最近 **30 天**（`DatabaseManager.defaultDiagnosticsWindowDays = 30`）；CLI 显式传入 `--since all` 或 `--session-id <uuid>` 可查全历史。
4. **写入缓冲背压与防丢**：
   - `ObservabilityRecorder` 内存缓冲上限提升至 `maxBufferedItems = 4096`，溢出时优先淘汰高频 `perfSamples` 以保护交互/输入/音频轨迹不丢；累计待落盘输入正文达到 `64_000` 字节时主动提前刷盘。

---

## 3. `ObsSanitizer` 脱敏边界收窄与学习内容保护

为保证真实学习输入（作文草稿、填空答案、词句摘录、口语转写）不被误伤或截断，同时严守凭据零泄露红线，v14.0 明确区分两类文本管线：

1. **学习正文专用截断（禁止调用 `ObsSanitizer.sanitizeText`）**：
   - 作文草稿、填空作答、词句摘录、高亮文本与预存编辑内容统一使用 `ObsSanitizer.capLearningContent(_:maxLength:)`（作文上限 `32_768` 字符，客观题/短输入上限 `500` 字符，点击标签上限 `120` 字符）与 `ObsSanitizer.sha256Hex(_:)` 计算内容摘要，**严禁**经过 512 字符截断及键值对正则脱敏。
2. **严格凭据/PII 脱敏边界**：
   - `ObsSanitizer.isSensitiveParameterName` 仅命中严格凭据与支付键名（`password`、`passwd`、`pwd`、`token`、`ticket`、`cookie`、`authorization`、`secret`、`sms_code`、`verify_code`、`captcha`、`credit_card`、`cvv`、`api_key`、`access_key`、`private_key`、`auth_token`、`refresh_token`、`session_token`、`session_cookie`、`sid`、`jsessionid`）。
   - 明确保留领域业务标识字段，不再误脱敏：`drill_session_id`、`speaking_session_id`、`play_session_id`、`session_id`、`user_answer`、`user_input`、`user_transcript`、`shortcut_key`、`field_key`、`passage_key`。
   - `ObsSanitizer.sanitizeURL` 仅对敏感查询参数值脱敏，完整保留 `id`、`questionNo`、`tab`、`part`、`source` 等练习路由参数。

---

## 4. 新东方刷题 `WKWebView` 活动采集契约（`ieltsWorkbenchPracticeActivity`）

遵循 [AGENTS.md](../../AGENTS.md) 单一题源与零云端上传红线，[KoolearnCaptureBridge.js](../../app/Sources/Web/KoolearnCaptureBridge.js) 通过独立 IPC 通道 `ieltsWorkbenchPracticeActivity` 被动观察用户在新东方刷题页的真实操作，与自动抓取 `networkCache` 及去重状态机完全解耦：

1. **通道与包结构**：
   - 仅在主帧（`window === window.top`）且协议为 `https`、域名属于 `ielts.koolearn.com` / `liuxue.koolearn.com` 时启用（严禁对 `login.koolearn.com` / `i.koolearn.com` 放行活动上报）。
   - 载荷包格式：`{ "schema_version": 1, "events": [ ... ] }`，单批最多 `32` 条事件 / `64 KB` UTF-8；常规按 `10` 条或 `1500ms` 批量上报，遇 `web_submit`、`web_route`、`pagehide`、`beforeunload`、`visibilitychange(hidden)` 或宿主主动调用 `window.__ieltsWorkbenchBridge.flushPracticeActivity()`（切页、失活、窗口隐藏、销毁）立即刷出。
2. **7 类采集事件与落表映射**：
   - `web_click` → `obs_ui_events`（`event_type = 'web_click'`，`source = 'koolearn_web'`，`surface = 'koolearn.<skill>'`；仅真实用户点击 `isTrusted`，150ms 同目标防抖，标签上限 `120` 字符）。
   - `web_route` → `obs_ui_events`（`event_type = 'web_route'`；记录 `pushState` / `replaceState` / `popstate` / `hashchange` 完整脱敏 URL 与查询参数）。
   - `web_input_commit` / `web_option_select` → `obs_input_events`（短输入按 `change` / `blur` / `compositionend` / `1500ms` 静默变更去重提交，上限 `500` 字符；跳过 IME 组合态）。
   - `web_draft_snapshot` → `obs_input_events`（写作 `textarea` / `contenteditable` 按 `4000ms` 停顿且变化 `>= 20` 字符或满 `30s`、`blur`、`pagehide`、路由切换或 `saveUserNote` 触发；保留 JS 侧 `content_hash` 去重，正文上限 `32_768` 字符）。
   - `web_submit` → 同时写入 `obs_ui_events`（`event_type = 'web_submit'`）与 `obs_input_events`（正文或作答非空时，`field_name = 'web_submit'`，`action = 'submit' | 'draft_snapshot'`）；在 `fetch` / `XHR` 被动旁路分流，位于 `IGNORED_PATH_PATTERNS` 之前且零修改 `networkCache`。
   - `web_audio` → 写入 `obs_audio_events`（`source = 'koolearn_web'`，`bar_surface = 'koolearn_web_audio'`），当 `end_sec > start_sec` 时同步写入 `obs_audio_play_spans`（`entity_type = 'koolearn_web'`）。
3. **三层纵深敏感/登录/支付隔离（硬安全门禁）**：
   - **Layer 1（JS 路由与登录浮层拦截）**：`location.pathname` 命中 `/(login|sso|signin|auth|register|logout|account|user|pay|vip|order|checkout)/i` 或页面存在可见 `.dxlogin-root` / `[class*="dxlogin"]` 时硬禁用点击文本、输入与草稿采集，并在离开受阻路由时清空 `prev_url`。
   - **Layer 2（JS 元素与祖先黑名单）**：读取 `.value` / `.textContent` 前先校验目标与祖先是否命中登录/滑块/验证码/支付选择器，或 `input.type` 属于 `password | tel | email | hidden`，或 `autocomplete` / `name` / `id` / `placeholder` / `aria-label` 命中凭据关键词；命中则直接丢弃。
   - **Layer 3（Swift 接收端复检）**：[KoolearnWebView.swift](../../app/Sources/Web/KoolearnWebView.swift) 通过 `isAllowedScriptMessage` 校验主帧 HTTPS 练习域名，通过 `isAllowedPracticeActivityURL` 复检原始及百分号解码路径，使用 `ObsSanitizer.sanitizeURL` 脱敏所有 URL 并强制执行各类长度与批次上限。

---

## 5. 新增与扩展只读 CLI 接口

所有新增观测查询子命令严格保持真只读（`SQLITE_OPEN_READONLY` + `PRAGMA query_only = ON`，零写库、零隐式迁移）：

- `ielts-cli obs-inputs --db <path> [--since <iso>] [--until <iso>] [--session-id <id>] [--source <src>] [--surface <surface>] [--field-name <name>] [--action <action>] [--entity-type <type>] [--entity-id <id>] [--limit <n>]`
- `ielts-cli obs-audio-events --db <path> [--since <iso>] [--until <iso>] [--session-id <id>] [--play-session-id <id>] [--skill <skill>] [--bar-surface <surface>] [--entity-type <type>] [--entity-id <id>] [--speaking-turn-id <id>] [--review-drill-id <id>] [--action <action>] [--limit <n>]`
- `ielts-cli speaking-takes --db <path> [--speaking-session-id <id>] [--speaking-turn-id <id>] [--review-drill-id <id>] [--source-kind <kind>] [--active-only] [--limit <n>]`
- `ielts-cli obs-events` 新增 `--source`、`--surface`、`--control-id` 筛选参数；`obs-summary` 返回新增 `input_events_count`、`audio_events_count`、`speaking_audio_takes_count` 汇总计数。
