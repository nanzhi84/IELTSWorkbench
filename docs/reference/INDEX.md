# 参考规范索引 (Reference Index)

> **维护纪律**：`docs/reference/` 存放长期有效的基线设计规范与外部参考资料，所有文件均须在此索引中登记。

| 文件路径 | 内容说明 | 备注 |
| :--- | :--- | :--- |
| [ui-design-system.md](ui-design-system.md) | `IELTS Workbench` 原生 macOS UI 设计系统规范（视觉风格、Geist 排版体系、90/10 语义色彩、4pt 布局与对齐网格、Reicon 图标与静态设计门禁） | 与 `app/Sources/Views/DesignSystem/` 现行令牌及 `tests/test_design_system_lint.py` 一一对齐 |
| [observability-spec.md](observability-spec.md) | `IELTS Workbench` 本地可观测性规范字典（架构与零空闲原则、`databaseChangeToken` 隔离、Schema v11.0 15 表与 40 索引字典含观测表与 22 列 `review_drills`、低噪载荷约定、跨表 UTC/本地时区契约、30 项事件含 `audio_recording`/`drill_grade` 与总览闭环动作及性能指标口径、抓取遥测与复盘验收 `review_drills_summary`、`ObsLog` / `ObsSanitizer` 与 `LocalAudioRecorder` 隐私/TCC/零定时器护栏、数据留存与 SLO 预算） | 适用于埋点开发、性能/抓取/复盘验收与本地录音排障、只读 CLI 巡检及基准对照；与 `scripts/init_db.py`、`app/Sources/Data/` 及 `app/Sources/Views/Shared/LocalAudioRecorder.swift` 现行实现一一对齐 |
| [observability-stage2-supplement.md](observability-stage2-supplement.md) | `IELTS Workbench` 本地可观测性 Stage 2 增补规范（零 Schema 迁移的端到端 Trace/Span 关联、8 项产品/UX/幂等去重事件、4 类扩展性能指标与 `p99` 分位、双阈值 Hitch/Hang 监测、`ObsQueryRuntimeTracker` 慢 SQL/缓存追踪、背压自健康、9 项本地 SLO 引擎、`obs-slo`/`obs-trace` 只读 CLI 与四页签诊断控制台） | 增补自 `observability-spec.md`，保持 Schema v11.0 100% 向后兼容 |
| [schema-v12-observability-supplement.md](schema-v12-observability-supplement.md) | `IELTS Workbench` Schema v12.0 与可观测性演进增补规范（15 表 37 索引精简基线、去除写/口镜像行与冗余 Markdown/审计列、`IELTS_CAPTURE_DIR` 单一环境变量、37 项 `ObsUIEventType`、双阈值 `MainThreadHangObserver`、`LocalAudioRecorder.meterState` 与规范 CLI 接口） | 增补自 `observability-spec.md` 与 `observability-stage2-supplement.md`，与 Schema v12.0 基线对齐 |
| [schema-v13-canonical-identity-supplement.md](schema-v13-canonical-identity-supplement.md) | `IELTS Workbench` Schema v13.0 规范身份去重与归档留档增补规范（`user_version=1300`、15 表 44 索引基线、三张作答主表 `canonical_test_key`/`canonical_unit_key`/`source_entity_id`/`attempt_status` 列与 4 条唯一局部索引、重做归档留档与原位补全冻结契约、迁移前快照与 `db-backup`/`db-verify-backup`/`agy-lint` 运维接口） | 增补自 `schema-v12-observability-supplement.md`，与 Schema v13.0 现行实现一一对齐 |
