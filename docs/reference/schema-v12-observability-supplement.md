# IELTS Workbench Schema v12.0 与可观测性演进增补规范

本文档作为 [observability-spec.md](observability-spec.md) 与 [observability-stage2-supplement.md](observability-stage2-supplement.md) 的增补规范，记录 Schema v12.0（`PRAGMA user_version = 1200`，`settings.schema_version = '12.0'`）及遗留兼容层清理后的现行契约。

事实源：[init_db.py](../../scripts/init_db.py)、[Models.swift](../../app/Sources/Data/Models.swift)、[ReviewDrillModels.swift](../../app/Sources/Data/ReviewDrillModels.swift)、[ObservabilityModels.swift](../../app/Sources/Data/ObservabilityModels.swift)、[DatabaseManager.swift](../../app/Sources/Data/DatabaseManager.swift)、[DatabaseManager+Observability.swift](../../app/Sources/Data/DatabaseManager+Observability.swift)、[RuntimePerfSampler.swift](../../app/Sources/Data/RuntimePerfSampler.swift)、[LocalAudioRecorder.swift](../../app/Sources/Views/Shared/LocalAudioRecorder.swift) 与 [main.swift](../../app/Sources/CoreCLI/main.swift)。

---

## 1. Schema v12.0 精简基线（15 张表 / 37 条显式索引）

全库保持 10 张业务领域表 + 5 张 `obs_*` 观测表（5 张观测表及 14 条 `obs_*` 索引保持不变），移除 28 个历史冗余/派生列、3 条冗余索引以及 `practice_logs` 写作/口语镜像行：

1. **`practice_logs`（8 列，3 索引）**：仅存储听/读客观题（`CHECK (skill IN ('listening','reading'))`），移除 `total_questions`、`part_breakdown_json`、`notes`、`writing_submission_id`、`speaking_session_id`、`created_at` 及索引 `idx_logs_writing_sub`、`idx_logs_speaking_sess`。
2. **`writing_submissions`（18 列，3 索引）**：新增 `practiced_date TEXT NOT NULL`，合并图表路径为 `image_paths_json TEXT NOT NULL DEFAULT '[]'`，移除 `feedback_md`、`image_path`、`extra_image_paths_json`、`created_at`、`graded_at`；索引 `idx_writing_date_id` 按 `(practiced_date DESC, id DESC)` 排序。
3. **`speaking_sessions`（13 列）与 `speaking_turns`（17 列）**：移除 `summary_md`、`graded_at`、`created_at`、`updated_at` 以及 `turn_feedback`、`created_at`、`updated_at`；结构化 `review_json` / `analysis_json` 为唯一批改事实源。
4. **`review_drills`（15 列，5 条局部索引）**：移除 `drill_kind`、`is_passed`、`passed_at`、`attempt_count`、`last_attempt_at`、`created_at`、`updated_at`；`drillKind` 由 `skill == .speaking ? .spokenRetell : .cloze` 计算，`isPassed` 等价于 `reviewStatus == .passed`。
5. **其余业务表精简**：`practice_materials` 移除 `created_at`、`updated_at`；`question_items` 移除 `created_at`；`raw_captures` 移除 `linked_log_id` 及 `idx_raw_captures_linked_log`（保留 `created_at` 支撑 TTL 清理）；`settings` 移除 `updated_at`；`study_clips` 维持全部 17 列不变。

---

## 2. 可观测性与运行时契约收口

1. **批量截图门禁环境变量**：统一收口为单一环境变量 `IELTS_CAPTURE_DIR`（移除遗留别名 `IELTS_CAPTURE_OUTPUT_DIR`）。
2. **事件枚举与汇总口径**：
   - `ObsUIEventType` 移除已下线的历史兼容枚举 `plan_task_click`（全量共 37 项）。
   - `ObsSummaryReport` 仅暴露规范字段 `review_drills_summary`（移除 Swift 兼容别名 `reviewDrillsSummary`），且 `obs-summary` 不再向后折叠历史 `speech_recognition` 行（统一按 `audio_recording` 统计）。
   - `obs_capture_runs` 读路径直接读取独立列 `saved_log_id`、`target_table`、`attempt_group_id`、`parse_source`，不再回退解析历史 `meta_json`。
3. **主线程流畅度监测与本地录音器**：
   - `MainThreadHangObserver` 统一使用双阈值构造 `init(hitchThresholdMs:hangThresholdMs:hitchCooldownSeconds:recorder:metaProvider:)`（移除 Stage 1 单阈值便捷构造）。
   - `LocalAudioRecorder` 移除顶层 `inputLevel` / `elapsedSeconds` 转发属性及无参兼容包装，统一经 `meterState.inputLevel` / `meterState.elapsedSeconds` 暴露高频仪表状态。
4. **CLI 与视图规范接口**：
   - `writing-review-update` 统一使用 `--input-file`（移除 `--review-json-file` 与无操作 `--strict-drills`）；`speaking-review-update` 移除 `--strict-drills`；`review-drills-sync` 统一使用顶层键 `"review_drills"`；`review-drills-inspect` 移除重复计数键；移除 `legacy-recover` 与 `resolve-reading-result-url` 别名。
   - 视图层移除遗留 Markdown 渲染组件 `ReviewFlatMarkdownView`，并将客观题材料规整工具统一命名为 `ObjectiveMaterialNormalizer`。
