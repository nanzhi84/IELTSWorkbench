# 参考规范索引 (Reference Index)

> **维护纪律**：`docs/reference/` 存放长期有效的基线设计规范与外部参考资料，所有文件均须在此索引中登记。

| 文件路径 | 内容说明 | 备注 |
| :--- | :--- | :--- |
| [ui-design-system.md](ui-design-system.md) | `IELTS Workbench` 原生 macOS UI 设计系统规范（视觉风格、Geist 排版体系、90/10 语义色彩、4pt 布局与对齐网格、Reicon 图标与静态设计门禁） | 与 `app/Sources/Views/DesignSystem/` 现行令牌及 `tests/test_design_system_lint.py` 一一对齐 |
| [observability-spec.md](observability-spec.md) | `IELTS Workbench` 本地可观测性规范字典（架构与零空闲原则、`databaseChangeToken` 隔离、Schema v11.0 15 表与 40 索引字典含观测表与 22 列 `review_drills`、低噪载荷约定、跨表 UTC/本地时区契约、30 项事件含 `audio_recording`/`drill_grade` 与总览闭环动作及性能指标口径、抓取遥测与复盘验收 `review_drills_summary`、`ObsLog` / `ObsSanitizer` 与 `LocalAudioRecorder` 隐私/TCC/零定时器护栏、数据留存与 SLO 预算） | 适用于埋点开发、性能/抓取/复盘验收与本地录音排障、只读 CLI 巡检及基准对照；与 `scripts/init_db.py`、`app/Sources/Data/` 及 `app/Sources/Views/Shared/LocalAudioRecorder.swift` 现行实现一一对齐 |
