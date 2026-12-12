# IELTS Workbench Schema v13.0 规范身份去重与归档留档增补规范

本文档作为 [schema-v12-observability-supplement.md](schema-v12-observability-supplement.md) 的增补规范，记录 Schema v13.0（`PRAGMA user_version = 1300`，`settings.schema_version = '13.0'`）的规范套题身份（Canonical Identity）、槽位唯一约束、重做归档留档与只读/备份/校验运维契约。

事实源：[init_db.py](../../scripts/init_db.py)、[CanonicalTestIdentity.swift](../../app/Sources/Data/CanonicalTestIdentity.swift)、[Models.swift](../../app/Sources/Data/Models.swift)、[DatabaseManager.swift](../../app/Sources/Data/DatabaseManager.swift)、[DatabaseManager+Observability.swift](../../app/Sources/Data/DatabaseManager+Observability.swift) 与 [main.swift](../../app/Sources/CoreCLI/main.swift)。

---

## 1. Schema v13.0 基线变更（15 张表 / 44 条显式索引）

全库维持 **15 张表**（10 张业务领域表 + 5 张 `obs_*` 观测表），显式索引由 v12.0 的 37 条增至 **44 条**（净增 7 条），在三张作答主表引入规范身份与重做状态列：

### 1.1 新增列（三张作答主表一致）

`practice_logs`（12 列）、`writing_submissions`（22 列）与 `speaking_sessions`（17 列）统一新增以下 4 列：

| 列名 | 类型与约束 | 语义 |
| :--- | :--- | :--- |
| `canonical_test_key` | `TEXT NOT NULL DEFAULT ''` | 规范套题键（如 `cambridge:16:test:1`、`zhenjing:...`、`mock:...`、`seasonal:...`、`entity:...`），由 `CanonicalTestIdentity` 基于标题、URL 与站点实体提示统一归一化生成 |
| `canonical_unit_key` | `TEXT NOT NULL DEFAULT ''` | 规范单元槽位键（听力 `mock` / `part:1..4`、阅读 `mock` / `passage:1..3`、写作 `mock:task1|2` / `task1|2`、口语 `mock` / `part1:<topic>` / `part2` / `part23` / `part3`） |
| `source_entity_id` | `TEXT NOT NULL DEFAULT ''` | 源站实体标识（用于跨页/多入口同一套题的实体锚定与防冲突隔离） |
| `attempt_status` | `TEXT NOT NULL DEFAULT 'active' CHECK (attempt_status IN ('active','archived'))` | 作答生命周期状态；`active` 为当前默认展示与统计记录，`archived` 为重做后原样保留的历史作答留档 |

### 1.2 v13.0 新增 7 条索引（37 → 44）

1. **`practice_logs`（+2，共 5 索引）**：
   - `idx_logs_status_skill_date`：`practice_logs(attempt_status, skill, practiced_date DESC, id DESC)` — 加速按 `attempt_status = 'active'` 与科目倒序拉取。
   - `idx_logs_active_canonical`（**UNIQUE 局部索引**）：`practice_logs(skill, canonical_test_key, canonical_unit_key) WHERE canonical_test_key != '' AND attempt_status = 'active'` — 数据库级强制同一听/读规范槽位至多存在 1 条 `active` 记录。
2. **`writing_submissions`（+2，共 5 索引）**：
   - `idx_writing_status_active_date`：`writing_submissions(attempt_status, practiced_date DESC, id DESC)`。
   - `idx_writing_active_canonical`（**UNIQUE 局部索引**）：`writing_submissions(task_type, canonical_test_key, canonical_unit_key) WHERE canonical_test_key != '' AND attempt_status = 'active'`。
3. **`speaking_sessions`（+2，共 5 索引）**：
   - `idx_speaking_status_active_date`：`speaking_sessions(attempt_status, practiced_date DESC, id DESC)`。
   - `idx_speaking_active_canonical`（**UNIQUE 局部索引**）：`speaking_sessions(canonical_test_key, canonical_unit_key) WHERE canonical_test_key != '' AND attempt_status = 'active'`。
4. **`speaking_turns`（+1，共 3 索引）**：
   - `idx_sturns_session_qkey_uniq`（**UNIQUE 局部索引**）：`speaking_turns(session_id, LOWER(source_question_key)) WHERE source_question_key != ''` — 防止同一口语场次内重复抓取同一题目键产生重复轮次行。

> **注**：全库 5 张 `obs_*` 表结构不变；`study_clips`、`practice_materials`、`question_items`、`raw_captures`、`review_drills` 与 `settings` 表列定义与 v12.0 保持一致。

---

## 2. 规范身份、原位补全与重做归档契约

1. **统一身份归口（`CanonicalTestIdentity`）**：
   - 支持 `CanonicalTestSeries` 6 类来源：`cambridge`、`zhenjing`、`mock`、`custom`、`seasonal`、`entity`。
   - 跨浏览器桥（`KoolearnCaptureBridge.js` `identity_hints`）、Swift 解析器（`KoolearnCaptureParser.swift`）与数据层（`CanonicalTestIdentity.swift`）共享同一套规范键口径，消除「剑16 Test 1」与「C16-T1」等别名分裂问题。
2. **同次作答重复抓取：原位无损补全**：
   - 当再次抓取同一 `capture_fingerprint` 或同一规范槽位下的未变更作答时，原位补全缺失字段（如解析、音频或补录题项）而不生成重复记录。
   - **锚点与验收保护**：若既有记录已包含人工/AGY 写入的 `evidence_anchor_json` 或 `review_drills`，重复抓取自动冻结既有 `practice_materials.content_blocks_json`，避免破坏已对齐的原文块 ID 与引用子串。
3. **真实重做（Retake）：单事务归档旧记录 + 插入新 `active` 记录**：
   - 依据 [AGENTS.md](../../AGENTS.md)「原始作答真实留档」红线，真实重做绝不删除或覆写历史作答与评分。
   - 写入方在单个 SQLite 事务内先将旧 `active` 行更新为 `attempt_status = 'archived'`（完整保留其 `question_items`、`practice_materials`、`speaking_turns`、`review_drills` 与评分），再插入新的 `attempt_status = 'active'` 行，天然满足部分唯一索引约束。
4. **默认查询与统计过滤**：
   - App 总览、复盘切换器、CLI 默认巡检与 AGY SOP 查询默认均过滤 `attempt_status = 'active'`；仅当用户显式指定历史 `id` 时回查 `archived` 记录（且历史归档记录保持只读留档语义）。

---

## 3. 迁移安全护栏、本地备份与 AGY 写后校验契约

1. **版本边界与迁移前自动快照**：
   - 仅支持从 `user_version >= 1200` 平滑升级至 `1300`；打开 `user_version > 1300`（未来版本库）或不受支持的过旧库时明确报错退出，避免在错误版本上执行 DDL。
   - 在实际磁盘库执行跨版本 Schema 迁移前，先在同级 `backups/`（默认 `data/backups/`）通过 WAL 安全的 SQLite `VACUUM INTO` 生成单文件快照，并附带媒体清单元数据，确保可完整回滚；`scripts/init_db.py` 保持幂等且支持安全校验存量库状态。
2. **只读 CLI 与备份/校验运维接口**：
   - 所有只读/巡检类 `ielts-cli` 子命令统一以 `readOnly: true`（`SQLITE_OPEN_READONLY` + `PRAGMA query_only = ON`）打开 SQLite，零创建文件、零触发隐式迁移。
   - 新增系统运维子命令（执行示例见 [build-and-verify.md](../runbooks/build-and-verify.md) 与 [agy-workflow.md](../runbooks/agy-workflow.md)）：
     - `ielts-cli db-backup --db <path> [--out-dir <dir>] [--keep <N>]`：WAL 安全全库单文件备份（含滚动保留与 `attachments` 清单）。
     - `ielts-cli db-verify-backup --backup <path>`：只读校验备份文件 `PRAGMA quick_check`、外键完整性与 Schema 版本。
     - `ielts-cli agy-lint --db <path>`：只读校验 AGY 写回后的 `review_json`、`analysis_json`、`evidence_anchor_json`、`review_drills` 与 `study_clips` 对齐完整性及紧凑 JSON 契约，作为 AGY 每次写库后的标准收口步骤。
