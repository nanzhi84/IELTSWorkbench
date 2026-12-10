# Antigravity 人工联动操作规程 (AGY Workflow SOP)

本手册定义用户在手动打开本地 AI Coding Agent（如 Antigravity、Claude Code、Codex，下称 AGY）并输入文本或开启语音时，读写本地 SQLite 数据库（默认 `<repo-root>/data/ielts.db`，或由环境变量 `IELTS_DB_PATH` 指定的路径）的标准操作协议。

## 1. 前提与硬性边界

1. **严格人工触发**：全部流程仅由用户亲自打开 Antigravity 发起；Mac App 绝不调用 `agy -p`、任何后台 CLI 或外部大模型 API（参见 [AGENTS.md](../../AGENTS.md) 与 [ADR-0001](../adr/0001-native-swiftui-wkwebview-local-sqlite.md)）。
2. **数据库连接配置**：每次连接本地数据库（默认 `data/ielts.db`，或 `IELTS_DB_PATH` 指定的路径）时，必须先执行：
   ```sql
   PRAGMA journal_mode = WAL;
   PRAGMA busy_timeout = 5000;
   PRAGMA foreign_keys = ON;
   ```
3. **写库原子性与数据保护**：
   - 关联多表写回（如 `practice_logs` + `practice_materials` + `question_items`、`speaking_sessions` + `speaking_turns`、`plans` + `plan_tasks`）必须在单个 SQLite 事务内提交。
   - 严禁篡改历史原始作答（`user_answer`、`correct_answer`、`is_correct`、`is_guessed`）或伪造练习记录；深度归因只写入 `agy_error_type`、`agy_diagnosis` 与 `evidence_anchor_json`，保留 `auto_error_type` 原始初筛值。
   - 读写同源词句表 `study_clips` 时，严禁篡改原始语境原句（`context_sentence`）、划选片段（`selected_text`）及高亮偏移（`highlight_start`、`highlight_end`）；`note` 为用户独享的「我的备注」（AGY 仅可只读参考，**严禁**覆写或清空），`meaning` 为 AGY `SOP 6` 专属的「语境释义与考点」，`priority` 为词句备考权重（`0` 未标 / `1` 低频背景 / `2` 中频常考 / `3` 高频必背）。`SOP 6` 补释与标权**仅更新 `meaning`、`priority` 与 `updated_at`**（严禁改动 `note`、`selected_text`、`context_sentence`、`highlight_start`、`highlight_end`、`is_mastered`、`recall_streak` 与 `last_recalled_at`，既有非空 `meaning` 保持原样不改写）；达标标记掌握时同步写入 `is_mastered = 1`、`mastered_at`、`recall_streak = 3`、`last_recalled_at` 与 `updated_at`。
   - 写入四科复盘验收表 `review_drills`（Schema v9.1）时严格执行**读写分离**：AGY 仅通过 `ielts-cli review-drills-sync --strict` 或 `writing-review-update` / `speaking-review-update` 顶层 `review_drills` 写入题目定义字段，严禁手动伪造或清空用户通关状态（`is_passed`、`passed_at`、`attempt_count`、`last_attempt_at`），亦严禁修改任何原始作答或既有批改 JSON。
   - **Schema v9.1 紧凑 JSON 与零冗余双存契约**：写入 `evidence_anchor_json`、`review_json`、`analysis_json`、`content_blocks_json`、`question_groups_json`、`payload_json` 时必须序列化为无 pretty-print 缩进空白的紧凑 JSON（如 Python `json.dumps(..., ensure_ascii=False, separators=(",", ":"))`），且省略已下线死键；存在结构化 `review_json` / `analysis_json` 时，不再同步生成大段冗余 Markdown（`writing_submissions.feedback_md`、`speaking_sessions.summary_md`、`speaking_turns.turn_feedback` 留空 `""`，仅作历史旧数据回退列）；严禁引用或写入 v9.1 已移除的 11 个零 UI 死列（`practice_logs.{criteria_json, source_site, duration_min}`、`speaking_sessions.{source_site, duration_min}`、`speaking_turns.recorded_at`、`practice_materials.{subtitle, audio_duration_sec}`、`question_items.transcript_excerpt`、`obs_capture_runs.js_retries`、`obs_sessions.process_name`）。
   - `plans` 表同一时刻至多存在一条 `is_active = 1` 的记录。
   - `plan_tasks` 必须满足**单一动作原子性**与**套题级粒度**：每条任务仅允许包含一个动作（`刷题`、`复盘`、`词句巩固` 或 `AGY 交互`），严禁将「复盘 + 刷题」合并为同一条任务；粒度对齐到单套 Test（仅写作允许按 `Task 1` / `Task 2` 拆分，听力与阅读不拆成单 Part / 单 Passage 碎片任务），`target_path` 严格遵循 [SOP 4](#sop-4基于近期数据更新动态计划) 跳转契约（AGY 交互任务留空 `""`）。
   - 所有科目与错因代码必须严格匹配 [AGENTS.md](../../AGENTS.md) 定义的小写枚举，不得自造新标签。
4. **切回 App 同步**：AGY 事务提交完成后，用户切回 `IELTSWorkbench.app` 前台窗口，App 自动响应 `didBecomeActive` 重读 SQLite 刷新页面（也可点击总览右上角刷新图标手动刷新）。
5. **教学式解析硬原则（What + Why + 可迁移规则）**：
   - 所有面向用户复盘学习的中文解析字段（写作 `sentences[].rationale` / `inline_fixes[].note`、口语 `inline_annotations[].note`、听/读 `agy_diagnosis`、验收题 `review_drills.explanation` 及词句 `meaning`），**严禁只写改稿清单（仅陈述改了什么 What）或只抛未解释的语法术语**（如仅写“修正双限定词”“-ed/-ing 误用”“过去分词误作谓语”“词性搭配错误”“宾语前置倒装”）。
   - 每处核心语言/逻辑错误都必须用大白话讲透三步：**① 错在哪（What）→ ② 为什么不能这么用（Why，讲清底层语法/语义/搭配/语域/题型逻辑）→ ③ 下次怎么分辨与套用（可迁移判据或对比正误例）**。
   - App 复盘页对 `rationale`、口语 `note`、听/读 `agy_diagnosis` 与验收题 `explanation` 按纯文本渲染，**严禁**写入 Markdown 标记（如 `**粗体**`、`` `代码` ``）；单句含 2 个及以上独立考点时，宜用换行 `\n` + `• ` 分条拆解，兼顾可读性与教学深度。

### 统一枚举与核心表速查

- **科目（`skill`）**：`listening`、`reading`、`writing`、`speaking`
- **听力错因（`agy_error_type` / `auto_error_type`）**：`missed_blank`、`lost_track`、`spelling_form`、`phonetic_confusion`、`distractor_trap`、`paraphrase_miss`、`vocab_blocker`、`guessed_lucky`、`needs_review`
- **阅读错因（`agy_error_type` / `auto_error_type`）**：`tfng_logic`、`locator_miss`、`paraphrase_miss`、`long_sentence`、`detail_trap`、`time_out`、`guessed_lucky`、`needs_review`
- **目标分数线（可配置）**：从 `settings` 表读取用户两阶段目标分（`stage1_overall` / `stage1_min` 与 `stage2_overall` / `stage2_min`，默认分别为 `6.5 / 单项 >= 6.0` 与 `7.0 / 单项 >= 6.5`）；总分按雅思官方规则 `0.25 -> .5`、`0.75 -> +1.0` 进位。
- **同源词句表（`study_clips`，第 10 张表）**：单词、短语、分句、整句统一存放在同一结构中，不设类型拆分字段（设计权衡见 [ADR-0004](../adr/0004-unified-study-clips-and-event-driven-capture.md)）。核心列为 `selected_text`、`context_sentence`、`highlight_start`、`highlight_end`、`note`（我的备注，100% 用户独享，AGY 只读）、`meaning`（语境释义与考点，AGY `SOP 6` 专属）、`priority`（词句权重：`0` 未标 / `1` 低频背景 / `2` 中频常考 / `3` 高频必背，默认 `0`；巩固队列按高权重优先顺序 `3 > 2 > 0 > 1` 排序，确保高频核心词句优先浮现且新收未标词句不被埋在低频专词之后）、`skill`（4 科小写枚举）、`source_test`、`source_url`、`is_mastered`（`0` 未掌握 / `1` 已掌握）、`mastered_at`、`recall_streak`（巩固阶梯 `0..3`，`0→1→2→3` 达标自动掌握）、`last_recalled_at`（最近一次巩固或远期抽查时间戳）、`created_at`、`updated_at`；规范化 `(context_sentence, selected_text)` 唯一去重，100% 本地私有、不上传新东方云端且无导出功能。
- **原文与素材表（`practice_materials`，第 11 张表，Schema v9.1 精简）**：按 `(log_id, part)` 唯一存储每套阅读文章分块或听力脚本分句（`content_blocks_json`）、共享题组指令与选项池（`question_groups_json`，默认省略无用的 `allow_reuse: false`）以及本地离线音频相对路径（`audio_local_path`），供复盘对照与 SOP 1 原文证据锚定使用（v9.1 已移除 `subtitle`、`audio_duration_sec` 及与 `UNIQUE(log_id, part)` 重复的 `idx_materials_log`，音频时长由播放器通过 `AVAsset` 实测）。
- **复盘验收表（`review_drills`，第 12 张业务表，v9.0 引入 / 现行 Schema v9.1）**：统一存储听/读/写/口四科结构化验收题与一次性通关状态（`drill_kind`：`cloze` 对应听/读/写，`spoken_short_answer` 对应口语；`stimulus.kind`：听力 `audio_clip`、阅读 `passage_block`、写作 `transfer_prompt`）。通过 3 路互斥外键（`log_id`+`question_item_id` / `writing_submission_id` / `speaking_session_id`+`speaking_turn_id`，均带 `ON DELETE CASCADE`）与目标记录绑定；任意记录满足 `total_count > 0 AND passed_count == total_count` 即由库实时聚合判定为「已复盘通过」，Mac App 100% 本地确定性自动判分（口语仅使用纯离线 `en-US` `SFSpeechRecognizer`，零云端、零后台 AI），重测失败绝不清空既有 `is_passed = 1` / `passed_at`。
  - **统一写入 CLI**：`app/.build/debug/ielts-cli review-drills-sync --db data/ielts.db --input-file <json> --strict [--reset-progress]`（单事务校验并原子同步；默认按 `(sort_order, canonical_payload_signature)` 保留既有通关与尝试进度，仅显式传 `--reset-progress` 清零；`writing-review-update` 与 `speaking-review-update` 亦支持顶层 `review_drills: [...]` 单事务一体回填）。
  - **统一只读巡检 CLI**：`app/.build/debug/ielts-cli review-drills-inspect --db data/ielts.db [--skill listening|reading|writing|speaking] [--log-id <id> | --writing-id <id> | --speaking-id <id>] [--pending]`（真只读 `readOnly: true`，返回 `total_count`、`passed_count`、`is_record_passed`、`alignment_errors` 及全库缺失验收题的已批改记录 `missing_drills_records`）。

---

## 2. 高频指令速查表

| 用户在 AGY 中手动输入的指令 | 对应规程 | 主要读写表 |
|---|---|---|
| 「分析我刚抓的那套听力/阅读」 | [SOP 1](#sop-1分析刚抓的听力与阅读套题) | `raw_captures`, `practice_logs`, `practice_materials`, `question_items`, `review_drills`, `plans`, `plan_tasks` |
| 「批改刚抓的那篇作文」 | [SOP 2](#sop-2批改刚抓的机考作文) | `writing_submissions`, `practice_logs`, `review_drills` |
| 「复盘刚录的口语」或语音模式：「按数据库里的弱项模拟一场雅思口语」 | [SOP 3](#sop-3口语录音深度复盘与语音模考) | `plans`, `speaking_sessions`, `speaking_turns`, `practice_logs`, `review_drills`, `data/attachments/audio/` |
| 「看一下最近数据，更新动态计划」 | [SOP 4](#sop-4基于近期数据更新动态计划) | `settings`, `practice_logs`, `question_items`, `writing_submissions`, `speaking_sessions`, `review_drills`（只读）, `plans`, `plan_tasks` |
| 「按我刚抓的新东方样本校准 JS 适配器」 | [SOP 5](#sop-5按真实新东方快照校准-js-适配器) | `raw_captures`（只读）+ `app/Sources/Web/` 与 `tests/` |
| 「帮我补全刚收的词句释义和考点」 | [SOP 6](#sop-6补全词句语境释义与考点) | `study_clips` |
| 「用我最近没掌握的词句练一场口语 / 写段改写」 | [SOP 7](#sop-7用未掌握词句开展口语模考或作文升档改写) | `study_clips`, `speaking_sessions`, `speaking_turns`, `writing_submissions`, `practice_logs` |

---

## 3. 标准执行规程

### SOP 1：分析刚抓的听力与阅读套题

**触发口令**：「分析我刚抓的那套听力/阅读」

1. **前置检查待解析快照**：
   - 查询 `raw_captures WHERE status = 'pending' ORDER BY created_at DESC`（正常交卷与提交作文后由事件驱动自动抓取直接结构化入库，工具栏不设常驻抓取主按钮；仅当结果页自动抓取重试耗尽时点击错误恢复条「保存诊断快照」，或经工具栏右上角 `••• -> 重新抓取当前页` 兜底采集时才会写入待解析快照）。
   - 若存在待解析的听/读快照：读取 `payload_json`，拆解套题名、`skill`（`listening` 或 `reading`）、40 题逐题明细、各 Part 对题数（听力 `{"p1":..,"p2":..,"p3":..,"p4":..}`，阅读 `{"p1":..,"p2":..,"p3":..}`）与官方 Academic 40 题换算 `band_score`。在单事务中插入 `practice_logs`（Schema v9.1 已移除 `criteria_json`、`source_site`、`duration_min`）与 `question_items`（官方解析统一写入 `official_explanation`，已移除 `transcript_excerpt`），并更新该 `raw_captures` 为 `status = 'parsed', linked_log_id = <log_id>`。若快照缺失关键作答或答案字段导致无法还原，标记 `status = 'failed'` 并告知用户在结果页按 `⌘R`（或点击 `↻`）刷新以重新触发自动抓取，或通过 `••• -> 重新抓取当前页` 兜底重抓。
   - 若无待解析快照（已由自动抓取精确适配器直接入库）：定位最近一条 `practice_logs`（`skill IN ('listening','reading') ORDER BY id DESC LIMIT 1`），并一并读取其关联的 `practice_materials`（`SELECT part, title, content_blocks_json, question_groups_json, audio_local_path FROM practice_materials WHERE log_id = ? ORDER BY part ASC`；v9.1 已移除 `subtitle` 与 `audio_duration_sec`）与 `question_items`。
2. **逐题语义级归因与原文证据锚定**：
   - 拉取该次练习全部 `is_correct = 0`、`is_guessed = 1` 或 `auto_error_type = 'needs_review'` 的 `question_items`（包含 `q_num`、`part`、`group_index`、`question_type`、`question_text`、`options_json`、`user_answer`、`correct_answer`、`official_explanation`；v9.1 已统一归口 `official_explanation` 并移除 `transcript_excerpt`），结合对应 `part` 的 `practice_materials.content_blocks_json` 与 `question_groups_json` 对照原文。
   - 逐题在单个 SQLite 事务内更新 `agy_error_type`（严格使用标准枚举）、唯一的教学式中文解析 `agy_diagnosis`（首句精炼总结错因且控制在 40 字内以 `。` 结尾，配合 App 自动加粗首句导语；正文一次性用直白语言讲清**为什么错选/漏抓（含干扰项与定位陷阱）**、**为什么正解成立**及**下次破题判据**；涉及语序倒装、修饰后置、词性限制、从句结构等语法机制时必须白话拆解其识别线索，严禁只扔语法名词）以及纯结构化的原文/音频定位字段 `evidence_anchor_json`（落库时序列化为无缩进紧凑 JSON）：
     ```json
     {
       "version": 1,
       "block_id": "A",
       "block_label": "Paragraph A",
       "evidence_quote": "Verbatim continuous English substring from content_blocks_json[block_id].text",
       "secondary_quotes": [],
       "paraphrase_pairs": [
         {"question": "stem or option phrase", "source": "verbatim phrase in passage/transcript"}
       ],
       "audio_start_sec": null
     }
     ```
   - `evidence_anchor_json` 硬性契约：
     - `evidence_anchor_json` **仅承载结构化原文/音频锚点**，不写入中文解析段落（定位依据、干扰项分析与破题要点统一写入 `agy_diagnosis`），且落库必须采用无 pretty-print 缩进空白的紧凑 JSON。
     - `version` 固定填 `1`。
     - `block_id` 必须严格等于 `practice_materials.content_blocks_json` 中目标块的 `id`（如阅读带字母段落 `"A"`–`"G"`、无字母段落 `"p1"`–`"pN"`、听力脚本分句 `"s1"`–`"sN"`）；若题目为 `NOT GIVEN` 等全文无直接依据题或历史记录暂缺 `practice_materials`，可将 `block_id` 与 `evidence_quote` 置为 `""`。
     - `evidence_quote` 必须是 `content_blocks_json[block_id].text` 中的**逐字连续英文子串**（verbatim substring），**严禁**使用 `...` 省略截断、改写单词或改动标点大小写，否则 App 原文区无法精准匹配高亮。
     - `secondary_quotes` 为补充佐证的逐字英文子串数组（通常为 `[]`）；`paraphrase_pairs` 建议提炼 0–3 组核心题干 ↔ 原文同义替换，其中 `source` 尽量保留原文原词以便原文区叠加虚线下划线标注。
     - 听力题若 `practice_materials.content_blocks_json` 含时间戳（`start_sec`），仅写入浮点秒数 `audio_start_sec` 供 App 复盘页一键前推 3 秒回放本地原音，**不再写入 `audio_end_sec`**（听力盲听切片区间由 `review_drills.payload.stimulus.audio_end_sec` 独立承载）；阅读题可置 `null` 或省略 `audio_start_sec`。
   - 严禁修改 `user_answer`、`correct_answer`、`is_correct`、`is_guessed` 与 `auto_error_type`。
3. **顺手生成并原子同步复盘验收题（`review_drills`，Schema v9.1）**：
   - **范围与数量**：为该次练习中全部 `is_correct = 0 OR is_guessed = 1` 的错题与蒙对题，**每题生成 1 条** `drill_kind = "cloze"` 验收题（绑定对应 `question_item_id` 与递增 `sort_order`；不得设置 `speaking_turn_id`）。
   - **`ClozeDrillPayload` 通用强校验（`validateAlignment`）**：
     - `schema_version` 固定为 `1`；`blanks` 数量严格在 `1...4`（建议 1–2 空），`blanks[i].index == i + 1`；
     - `template` 中 `{{1}}`…`{{N}}` 必须各出现**恰好一次**，严禁残留未声明或未闭合花括号；
     - 每个 `blank.answer` 非空且词数 `1...5`（阅读/听力建议 1–3 词）；`accepted_answers` 非空且自动包含 `answer`（本地判分内置英美拼写归一化与首尾标点裁剪）；
     - **彻底无提示原则**：听/读题的 `cue` 常规留空 `""`，严禁在 `cue` 中写入首字母、词长、下划线遮罩（如 `s___`、`首字母 s`、`5 个字母`）或泄露目标答案；
     - `explanation` 写纯文本教学解析（严禁 Markdown 符号），仅在答错后揭晓。
   - **听力质量红线（`stimulus.kind = "audio_clip"`）**：
     - 全部题型（填空 / 单选 / 多选 / 匹配 / 地图）统一改编为**原音切片 + 1–2 空盲听填空**，挖空落在真正决定答案的关键词或核心同义替换词上，**绝不考选项字母**；
     - `stimulus.part` 须在 `1...4`，`audio_start_sec` 必填且 `>= 0`，若提供 `audio_end_sec` 则须 `> audio_start_sec`（App 播放切片时自动前推 `3.5s`、后延 `2.0s` 并受音频总时长裁剪，**彻底隐藏原文脚本、旧答案与原卷选项**）。
   - **阅读质量红线（`stimulus.kind = "passage_block"`）**：
     - 全部题型（TFNG / Heading / 选择 / 匹配 / 填空 / `NOT GIVEN`）统一改编为**无高亮原段落 + 1–2 空原文原词填空**；`NOT GIVEN` 题须改写为检验「原文实际仅陈述了什么边界」的原词填空；
     - `stimulus.part` 须在 `1...3`，`block_ids` 非空且最多 2 个，每个 `block_id` 必须真实存在于对应 `practice_materials.content_blocks_json`；
     - **原文原词硬校验**：每个 `blank.answer` 必须能在 `block_ids` 拼接后的段落原文中忽略大小写按完整词边界精确命中（App 渲染上方原段落时关闭全部证据高亮与下划线）。
   - **标准输入 JSON 样例与严格同步命令**：
     ```json
     {
       "log_id": 12,
       "drills": [
         {
           "question_item_id": 405,
           "sort_order": 0,
           "focus_label": "Q14 · 同义替换定位",
           "explanation": "原文用 removing the overlying grass 对应题干去掉表层草皮，从而露出下方 white chalk。",
           "payload": {
             "schema_version": 1,
             "template": "Rather than placing white chalk on the hillside, people actually created the figures by removing the {{1}} to expose the {{2}} underneath.",
             "blanks": [
               {"index": 1, "answer": "overlying grass", "accepted_answers": ["overlying grass", "grass"], "cue": ""},
               {"index": 2, "answer": "white chalk", "accepted_answers": ["white chalk", "gleaming white chalk"], "cue": ""}
             ],
             "stimulus": {
               "kind": "passage_block",
               "part": 1,
               "block_ids": ["p2"],
               "instruction": "阅读上方段落，填入原文原词（每空 1–3 词）"
             }
           }
         }
       ]
     }
     ```
     （听力将 `stimulus.kind` 改为 `"audio_clip"`，填 `part`、`audio_start_sec`、`audio_end_sec` 并省略 `block_ids`；顶层亦支持 `review_drills` 键名或 `target_type: "practice_log", record_id: <id>`。）执行单事务严格同步：
     ```bash
     app/.build/debug/ielts-cli review-drills-sync \
       --db data/ielts.db \
       --input-file /tmp/review_drills_log_<id>.json --strict
     ```
     默认重跑时若某条验收题的 `(sort_order, canonical_payload_signature)` 语义未变，自动保留其 `id`、`is_passed`、`passed_at`、`attempt_count` 与 `last_attempt_at`；仅显式附加 `--reset-progress` 时才清零。`--strict` 校验失败时整体回滚并返回非零退出码及 `alignment_errors` JSON。
4. **联动刷新动态计划**：
   - 若本次数据使近 3–5 套（120–200 题）失分根因占比出现明显变化，按 [SOP 4](#sop-4基于近期数据更新动态计划) 同步刷新 `plans` 与 `plan_tasks`。
5. **验收核对**：
   - SQL 确认该 `log_id` 下所有错题与蒙对题均已写入非空 `agy_error_type`、`agy_diagnosis`，且存在 `practice_materials` 的题目均已写入合法 JSON 的 `evidence_anchor_json`（非 `NOT GIVEN` 题的 `evidence_quote` 为对应块原文精确子串）。
   - 运行只读 CLI 校验验收题覆盖率与对齐错误：
     ```bash
     app/.build/debug/ielts-cli review-drills-inspect --db data/ielts.db --log-id <log_id>
     ```
     确认 `total_count` 与本套错题/蒙对题数量一致且 `alignment_errors` 为 `[]`。
   - 切回 App `复盘 · 听力` 或 `复盘 · 阅读`，确认点击右侧错题时左侧原文/脚本自动滚动定位并高亮 `evidence_quote`、同义替换词对与错因诊断清晰展示（听力可点击前推 3 秒回放本地音频），且顶栏右侧出现「开始验收」主按钮；若处理过诊断快照，通过 SQLite 只读查询确认对应 `raw_captures` 记录已更新为 `status = 'parsed'` 且 `linked_log_id` 非空（`复盘` 页仅保留 `听力 / 阅读 / 写作 / 口语` 4 分段，不设独立快照页）。

---

### SOP 2：批改刚抓的机考作文

**触发口令**：「批改刚抓的那篇作文」

1. **读取待批作文**：
   - 查询 `writing_submissions WHERE status = 'submitted' ORDER BY created_at DESC LIMIT 1`（若用户指定篇目或执行存量回填，则按 `id` 读取）。
   - 核对 `task_type`（`task1` / `task2`）、`test_name`、`prompt_text`、`image_path`（Task 1 若关联本地截图，先读取图片核对数据趋势）、`essay_text`、`word_count`、`duration_sec`。
2. **按雅思官方四项独立评分并生成结构化精修（`review_json` v1）**：
   - 分别以 0.5 步长评定 `tr_score`（Task 1 对应 `TA`，Task 2 对应 `TR`）、`cc_score`（CC）、`lr_score`（LR）、`gra_score`（GRA）。
   - 计算四项均值并按 `0.25 -> .5`、`0.75 -> +1.0` 进位得到 `band_overall`。
   - 生成符合 Schema v9.1 / Payload v1 精简规范的紧凑 JSON 写入 `review_json`：**有结构化 `review_json` 时不再同步生成大段 `feedback_md`（留空 `""`）**，且**不再输出 7 个零 UI 死键**（`structural_tag`、`criteria[*].code_tokens`、`criteria[*].score`、`model_essay.title`/`word_count`/`paragraph_count`、`paragraphs[*].role_label`/`role_kind`）；**必须保留 `sentences[*].paragraph_index`**（驱动左纸面按自然段分组渲染）：
     ```json
     {
       "schema_version": 1,
       "executive_diagnosis": "1–2 句核心总评与提分杠杆。",
       "criteria": [
         {
           "code": "TA",
           "summary": "1–2 行核心扣分点概述。"
         }
       ],
       "sentences": [
         {
           "index": 1,
           "paragraph_index": 1,
           "original": "Verbatim continuous substring from essay_text in order.",
           "inline_fixes": [
             {
               "original_slice": "Verbatim substring inside original",
               "replacement": "concise inline correction",
               "category": "spelling | grammar | lexical | cohesion | task_data",
               "note": "单点教学式中文解析（纯文本，App 展开句卡时会逐条渲染在「类别 · 原片段 → 修正」下方）：写清错在哪 + 为什么不能这么用（底层规则/语境原因）+ 下次怎么分辨"
             }
           ],
           "band7_rewrite": "Full Band 7+ upgraded English sentence.",
           "rationale": "整句升档思路（1–2 句纯文本，无 Markdown 符号）：说明 band7_rewrite 在句式重构、数据/论据补全、段落功能上的提升，以及未被单条 inline_fix 覆盖的整句要点（如大写/标点/重复词合并）；避免把下方 inline_fixes[].note 的内容逐字复述一遍。",
           "clippable_phrases": [
             {
               "phrase": "Verbatim substring of both band7_rewrite and context",
               "context": "Full English context sentence (usually band7_rewrite).",
               "meaning_hint": "简短语境释义与搭配考点（收词句时写入 meaning，严禁写入用户 note）"
             }
           ]
         }
       ],
       "model_essay": {
         "paragraphs": [
           {
             "text": "Full Band 7.0 model paragraph text.",
             "highlights": ["Verbatim high-band phrase inside text"]
           }
         ]
       },
       "next_rules": [
         {
           "title": "强制四段式",
           "detail": "1 句可立即执行的下次写作硬规矩。"
         }
       ]
     }
     ```
   - **`writing_submissions.review_json` 硬性对齐契约**（由 `WritingReviewPayload.validateAlignment(against:)` 强制校验）：
     - `schema_version` 固定为 `1`；`criteria` 固定 4 项（Task 1 首项 `code` 为 `"TA"`，Task 2 为 `"TR"`，其余为 `"CC"`、`"LR"`、`"GRA"`），仅输出 `code` 与 `summary`（不写 `score` 与 `code_tokens`）；`model_essay` 仅输出 `paragraphs[].{text, highlights}`（不写 `title`/`word_count`/`paragraph_count`/`role_label`/`role_kind`）；不输出 `structural_tag`；`inline_fixes[].category` 严格取 `"spelling" | "grammar" | "lexical" | "cohesion" | "task_data"`；落库时统一序列化为无缩进紧凑 JSON。
     - `sentences[].index` 从 `1` 起严格递增不重复，**保留 `sentences[].paragraph_index`（`>= 1`）**；每条 `sentences[].original` 必须是 `writing_submissions.essay_text` 中**按序、不重叠的逐字连续子串**，严禁私自修补原稿拼写（例如必须保留原稿中的 `"enviroment"`、`"teh"`、`"electrcity"` 等拼写错误）。
     - 每条 `inline_fixes[].original_slice` 必须是所属 `sentences[].original` 中**互不重叠的逐字连续子串**。
     - 每条 `clippable_phrases[].phrase` 必须同时是所属 `band7_rewrite` 与 `clippable_phrases[].context` 的**逐字连续子串**（严禁包含 `...` 省略号）。
     - 每条 `model_essay.paragraphs[].highlights[]` 必须是所属范文段落 `text` 的**逐字连续子串**。
   - **逐句解析（`rationale` & `inline_fixes[].note`）职责分工与教学深度硬规范**：
     - **UI 渲染分工**：App 写作复盘左栏点句展开后按「**`band7_rewrite` + `rationale`（整句升档思路）** → **逐条 `inline_fixes`（`类别 · 原片段 → 修正` + `note`）**」分层呈现；两层各司其职、避免重复：
       - **`inline_fixes[].note`**：针对该处行内纠错，用大白话讲透 **What → Why → 可迁移规则**，严禁只写改稿结论或扔未解释的语法黑话。
       - **`rationale`**：聚焦整句 `band7_rewrite` 的高分重构逻辑、数据/例证补充、段落职责及整句级规范（如普通名词不首字母大写、非限制性定语从句逗号），不要把下方已逐条写明的 `inline_fixes[].note` 再抄一遍。
     - **反例（禁止）**：`修正双限定词 The another 与 -ed/-ing 形容词误用（astonished），理顺“查明历史以核实安全与隐患”的逻辑关系并删去口语词 maybe。`（只陈述改了什么、抛未解释的术语，读者看完仍不知为何不能用 `The another` 或 `astonished`）。
     - **正例（标准）**：对应 `inline_fixes[].note` 写清原理，例如 `The another → Another` 的 `note` 写作：`为什么不能用 The another：another 本身就是 an + other 合成的词，词里已经自带不定冠词 an；英语规定同一个名词前只能放一个中心限定词，绝不能把 the 和 an 叠放在一起。泛指“诸多原因中的另一个”直接写 Another reason；只有在明确“总共就两个、特指剩下的那一个”时，才用 The other reason。`；`rationale` 则点明整句如何以 `A further practical reason` 与 `structurally sound and free from...` 承接前段并补出具体房屋隐患。有结构化 `review_json` 时 `feedback_md` 留空 `""`，无需双写 Markdown。
3. **顺手生成写作迁移验收题（`review_drills`，`stimulus.kind = "transfer_prompt"`）**：
   - **范围与数量**：围绕本篇最核心的扣分病根（语法错误、拼写、假朋友、搭配不当、数据表述与逻辑连接），精选生成 **5–8 条** `drill_kind = "cloze"` 验收题（不得设置 `question_item_id` 或 `speaking_turn_id`）。
   - **质量红线（`validateAlignment` 强制校验）**：
     - **100% 全新语境迁移句（Jaccard `< 0.70`）**：每条 `template`（分别对去占位符文本与填答后完整句检测）与 `writing_submissions.essay_text` 中任一原句的词级 Jaccard 相似度必须严格 **`< 0.70`**，彻底防止背诵旧作文原句；
     - **语义条件 `cue` 无泄题**：每个空可在 `cue` 中写清中文语义与时态/词性条件（如 `"稳步上升 · 过去时"`），但**严禁**写入任何首字母、词长、下划线遮罩或目标答案原文；提供 2–3 个语法正确且语义等价的 `accepted_answers`；
     - **`source_mistake_ref` 判分后揭晓**：可在 `stimulus.source_mistake_ref` 填入对应原作文病句溯源（如 `"原作文误写：monotonously → steadily"`），App 仅在提交判分后揭晓，作答前绝不展示以防泄题；
     - `explanation` 遵循纯文本教学式三步法（What + Why + 可迁移规则，无 Markdown 符号）。
   - **单条写作验收题示例**：
     ```json
     {
       "sort_order": 0,
       "focus_label": "副词搭配 · 趋势描写",
       "explanation": "monotonously 指“单调乏味地”，含贬义，不能形容数据平稳增长；描述图表数据稳步上升应使用 steadily 或 gradually。",
       "payload": {
         "schema_version": 1,
         "template": "Between 2010 and 2020, municipal recycling rates {{1}} from 18% to 47%.",
         "blanks": [
           {
             "index": 1,
             "answer": "rose steadily",
             "accepted_answers": ["rose steadily", "increased steadily", "grew steadily"],
             "cue": "稳步上升 · 过去时"
           }
         ],
         "stimulus": {
           "kind": "transfer_prompt",
           "instruction": "按语义条件完成全新语境迁移填空（不设首字母提示）",
           "source_mistake_ref": "原作文误写：rose monotonously → rose steadily"
         }
       }
     }
     ```
4. **单事务写回（零篡改原稿，支持顶层 `review_drills` 一体回填）**：
   - 新批改作文：单事务更新 `writing_submissions` 的 `status = 'graded'`、`band_overall`、`tr_score`、`cc_score`、`lr_score`、`gra_score`、`feedback_md = ''`（有结构化 `review_json` 时留空 `""`，不再双存大段 Markdown）、紧凑 `review_json`、`graded_at = datetime('now', 'localtime')`；并向 `practice_logs` 插入唯一关联记录：`practiced_date`（当天 `YYYY-MM-DD`）、`skill = 'writing'`、`test_name`、`band_score = band_overall`、`writing_submission_id = <submission_id>`（**不再写入 v9.1 已移除的 `source_site`、`duration_min`、`criteria_json`，亦停止向 `practice_logs.notes` 写入写作死数据**，该列仅服务听/读）；随后同步写入验收题。
   - **结构化回填 / 修订一体写回（推荐）**：事务前先备份 `data/ielts.db`。在传给 `writing-review-update` 的 JSON 顶层直接附带可选字段 `"review_drills": [...]`，单次调用即经 `updateWritingReviewWithDrills` 在**同一个 SQLite 事务**内同时更新 `writing_submissions.review_json` 与同步 `review_drills`（附带 `review_drills` 时默认开启严格校验，任一对齐错误整体回滚，返回 JSON 包含 `review_drills_sync`；可选 `--strict-drills` / `--reset-drill-progress`）：
     ```bash
     app/.build/debug/ielts-cli writing-review-update \
       --db data/ielts.db --id <id> \
       --review-json-file /tmp/writing_review_with_drills.json
     ```
   - 仅单独补充或修订已有作文的验收题时，可调用 `ielts-cli review-drills-sync --db data/ielts.db --input-file /tmp/review_drills_writing_<id>.json --strict`（输入 JSON 顶层带 `"writing_submission_id": <id>` 与 `"drills": [...]`）。
   - 严禁篡改原始考试与作答字段：`task_type`、`test_name`、`prompt_text`、`image_path`、`essay_text`、`word_count`、`duration_sec`、`created_at`、`capture_fingerprint`、`source_url`。
5. **验收核对**：
   - 运行只读 CLI 同时校验批改对齐与验收题对齐：
     ```bash
     app/.build/debug/ielts-cli writing-review-inspect --db data/ielts.db --id <id>
     app/.build/debug/ielts-cli review-drills-inspect --db data/ielts.db --writing-id <id>
     ```
     确认 `has_review_json` 为 `true`、`writing-review-inspect` 与 `review-drills-inspect` 的 `alignment_errors` 均为 `[]`，且 `review_drills` 数量在 5–8 条。
   - SQL 确认 `writing_submissions.status = 'graded'`、`json_valid(review_json) = 1`，且 `practice_logs` 存在唯一关联行。
   - 切回 App `复盘 · 作文`（单页双纸布局），确认顶部紧凑抬头条展示总分、四项小分与右侧「开始验收」入口，左纸面行内红绿纠错与点句原位展开 `Band 7+` 升档卡清晰无错位、右纸面四段范文与四项诊断及 3 条硬规矩完整呈现；`总览` 写作折线同步更新。

---

### SOP 3：口语录音深度复盘与语音模考

本规程包含两条完全兼容的路径：**路径 A（复盘新东方口语录制抓取）**与**路径 B（语音模式全真口语模考，100% 兼容旧版 SOP 3）**。

#### 路径 A：复盘刚录的新东方口语（含本地转录、结构化纠错与 TTS 示范音）

**触发口令**：「复盘/批改我刚录的口语」

1. **只读检视待复盘场次与本地音频路径**：
   - 运行 CLI 列出 `status = 'recorded'` 或含未分析录音轮次的场次：
     ```bash
     app/.build/debug/ielts-cli speaking-review-inspect --db data/ielts.db --pending
     ```
     （若用户指定某场次，使用 `--id <session_id>`）。
   - 核对每道题的 `id`（`turn_id`）、`part`、`turn_order`、`source_question_key`、`examiner_question`、`question_audio_abs_path` 与 `user_audio_abs_path`（确认 `user_audio_exists == true`）。
2. **逐题听原音并生成严格对齐的转录、诊断与单题范文**：
   - 亲自使用多模态音频读取能力收听每道已录音题的 `user_audio_abs_path`（**严禁编造或润色用户原话**），写出严格逐字的原声转译 `user_transcript`（忠实保留停顿、重复、语法误用与易混发音词）。
   - 为每道题生成符合 Schema v9.1 / Payload v1 规范的紧凑结构化 `analysis`（写入 `speaking_turns.analysis_json`），以及紧贴该题的 Band 7.0–7.5 自然口语单题示范回答 `model_answer_text`；**有结构化 `analysis_json` 时不再同步生成大段 `turn_feedback`（留空 `""`）**（Schema v9.1 已移除 `speaking_turns.recorded_at` 列）：
     ```json
     {
       "schema_version": 1,
       "estimated_band": 6.0,
       "summary": "1–2 句本题核心表现与失分杠杆。",
       "inline_annotations": [
         {
           "original_slice": "Verbatim non-overlapping substring inside user_transcript",
           "replacement": "concise natural spoken correction",
           "category": "grammar | lexical | pronunciation | fluency",
           "note": "教学式中文诊断（纯文本）：说清错在哪 + 为什么不地道/不合规（语法规则、语义歧义、搭配边界、发音重音/连读或流利度影响）+ 正确套用方法",
           "ipa_or_tip": "可选音标或发音要领，例如 /ˈɪnfluəns/"
         }
       ],
       "pronunciation_notes": ["本题语音语调、重音或尾音吞音要点（写清误读词与正确音标/重音位差异）"],
       "fluency_notes": ["本题停顿、填充词或展开度要点（写清问题表现、对 FC 的影响及替代话术）"],
       "upgrades": [
         {
           "original": "原表达（可空）",
           "upgraded": "Band 7+ 地道口语替换",
           "context": "包含 upgraded 的完整自然英文例句（供一键收入 study_clips）",
           "meaning_hint": "简短语境释义与搭配考点（仅写入 study_clips.meaning，严禁写入用户 note）"
         }
       ],
       "model_answer_highlights": ["Verbatim substring inside model_answer_text"],
       "clippable_phrases": [
         {
           "phrase": "Verbatim substring of context",
           "context": "Full English sentence",
           "meaning_hint": "语境释义与考点"
         }
       ]
     }
     ```
   - **`speaking_turns.analysis_json` 硬性对齐契约**（由 `SpeakingTurnAnalysisPayload.validateAlignment(against:modelAnswerText:)` 强制校验；落库统一序列化为无缩进紧凑 JSON）：
     - 每条 `inline_annotations[].original_slice` 必须是 `user_transcript` 中**互不重叠的逐字连续子串**；`category` 严格取 `grammar | lexical | pronunciation | fluency`。
     - 每条 `model_answer_highlights[]` 必须是 `model_answer_text` 的**逐字连续子串**；每条 `clippable_phrases[].phrase` 必须是所属 `context` 的**逐字连续子串**。
3. **可选：使用本机 TTS 工具为单题示范回答合成离线 MP3（仅限人工 Agent 流程，绝不从 Mac App 调用）**：
   - 若本机配置了可用的离线或命令行 TTS 工具（例如 macOS `say` 配合 `ffmpeg` 转码，或用户自配的 TTS CLI），可将每道题的 `model_answer_text` 合成为临时 `.mp3`（例如 `/tmp/ielts_speaking_model_q1.mp3`，执行过程严禁输出任何凭据）。
   - 在回写 JSON 的对应 turn 中提供 `model_answer_audio_source_file`（临时 `.mp3` 路径）；`ielts-cli speaking-review-update` 会自动经 `AttachmentStore` 以内容寻址方式落盘至 `data/attachments/audio/<sha256_16>.mp3`，并写入规范相对路径 `attachments/audio/<sha256_16>.mp3` 到 `speaking_turns.model_answer_audio_local_path`（自动纳入孤儿清理白名单）。若无需示范音频，可省略该字段。
4. **顺手生成口语自由短答验收题（`review_drills`，`drill_kind = "spoken_short_answer"`）**：
   - **范围与数量**：为本场每道已分析的 `speaking_turn` 生成 **1–2 条** `spoken_short_answer` 验收题（整场约 4–8 条），绑定归属同一 `speaking_session_id` 的 `speaking_turn_id`（不得设置 `question_item_id`）。
   - **质量红线（`SpokenShortAnswerPayload.validateAlignment` 强制校验）**：
     - `schema_version = 1`；`intent_zh`（中文回答意图）与 `reference_answer`（未通过时才揭晓的完整参考口语回答）均非空；`min_word_count` 严格在 `5...25`（默认 `8`）；
     - `required_groups` 严格包含 **`1...2` 组**，每组 `label` 非空且 `accepted_phrases` 包含 **`1...6` 个**语法正确、自然地道的英文口语等价表达（本地判分器内置 20+ 常见英语口语缩写双向展开与英美拼写归一化，按完整词边界匹配；离线识别引擎绝不注入 `contextualStrings` 偏置）；
     - `forbidden_patterns` 包含 **`0...4` 项**，覆盖该轮真实暴露的旧错表达或易误读词（如把 `influence` 误读成 `in front`）；**严禁与任何 `required_groups[].accepted_phrases` 存在双向连续词序列包含冲突**（经缩写与英美拼写归一化校验，防止必用组与禁忌词自相矛盾）；
     - 关联的 `speaking_turn_id` 必须归属同一 `speaking_session_id`（App 验收舞台自动复用该 Turn 的 `examiner_question`、`question_audio_local_path`，并在未通过揭晓后允许试听 `model_answer_audio_local_path`）。
   - **单条口语验收题示例**：
     ```json
     {
       "speaking_turn_id": 18,
       "sort_order": 0,
       "focus_label": "P1 Q2 · 独自学习 + 避开误读",
       "explanation": "表示“独自学习”要带介词 by（study by myself 或 on my own），不能漏介词说 studying myself。",
       "payload": {
         "schema_version": 1,
         "intent_zh": "回答你通常和谁一起学习，说明你更喜欢独自学习，并解释和别人一起容易变成闲聊。",
         "required_groups": [
           {"label": "独自学习", "accepted_phrases": ["by myself", "on my own", "alone"]},
           {"label": "变成闲聊 / 容易分心", "accepted_phrases": ["casual chatting", "chat with them", "end up chatting", "get distracted"]}
         ],
         "forbidden_patterns": [
           {"pattern": "studying myself", "reason": "漏掉介词 by，独自学习应说 study by myself 或 on my own"},
           {"pattern": "in front me", "reason": "不要把 influence /ˈɪnfluəns/ 误读成 in front"}
         ],
         "min_word_count": 8,
         "reference_answer": "I usually study by myself because studying with other people often turns into casual chatting."
       }
     }
     ```
5. **单事务原子写回评分、逐题分析、`practice_logs` 与 `review_drills`**：
   - 独立评定 `fc_score`、`lr_score`、`gra_score`、`p_score`（0.5 步长）及按官方规则进位的 `band_overall`，生成紧凑结构化 `review`（写入 `speaking_sessions.review_json`，遵循 `SpeakingSessionReviewPayload`）：**不再输出 `criteria[*].code_tokens`**，且**有结构化 `review_json` 时不再同步生成大段 `summary_md`（留空 `""`）**（App 渲染口语复盘时存在 `review_json` 会直接跳过 `summary_md` 的 Markdown 解析缓存）；Schema v9.1 已移除 `speaking_sessions.{source_site, duration_min}` 与 `speaking_turns.recorded_at`：
     ```json
     {
       "schema_version": 1,
       "executive_diagnosis": "1–2 句整场口语核心诊断与提分杠杆。",
       "criteria": [
         {"code": "FC", "score": 6.0, "summary": "1–2 行流利连贯扣分点概述。"},
         {"code": "LR", "score": 6.0, "summary": "1–2 行词汇资源扣分点概述。"},
         {"code": "GRA", "score": 5.5, "summary": "1–2 行语法准确扣分点概述。"},
         {"code": "P", "score": 6.0, "summary": "1–2 行发音语调扣分点概述。"}
       ],
       "next_rules": [
         {"title": "先给观点再举例", "detail": "1 句可立即执行的下次口语硬规矩。"}
       ]
     }
     ```
   - 在输入 JSON 顶层一并放入可选数组 `"review_drills": [...]`，执行原子回写（带 `--strict` 强制零对齐错误，可选 `--strict-drills` / `--reset-drill-progress`；经 `updateSpeakingReviewWithDrills` 在**单个事务**中同时写回评分、逐题分析、`practice_logs` 与 `review_drills`，任何对齐校验失败整体回滚，返回 JSON 附带 `review_drills_sync`）：
     ```bash
     app/.build/debug/ielts-cli speaking-review-update \
       --db data/ielts.db --id <session_id> \
       --input-file /tmp/speaking_review_payload.json --strict
     ```
   - 仅单独补充或更新口语验收题时，使用 `ielts-cli review-drills-sync --db data/ielts.db --input-file /tmp/review_drills_speaking_<id>.json --strict`（顶层带 `"speaking_session_id": <id>` 与 `"drills": [...]`）。
   - 若用户仅录了整题组中的部分题目（例如先录 Q1），可按需保留 `status = 'recorded'`（只回写 Q1 转录、分析、示范音频及对应验收题，暂不写 `practice_logs`），待录完全部题目后再给出整场四项分与 `status = 'graded'`；或按单题表现直接结单评分。
6. **验收核对**：
   - 运行只读 CLI 验收批改与口语验收题：
     ```bash
     app/.build/debug/ielts-cli speaking-review-inspect --db data/ielts.db --id <session_id>
     app/.build/debug/ielts-cli review-drills-inspect --db data/ielts.db --speaking-id <session_id>
     ```
     确认每道已分析题的 `alignment_errors` 与 `review-drills-inspect` 的 `alignment_errors` 均为 `[]`、`user_audio_exists` 与 `model_answer_audio_exists` 均为 `true`；若已结单评分，确认 `status == "graded"` 且 `practice_logs` 存在唯一关联行。
   - 切回 App `复盘 · 口语`，确认顶部展示评分（或待批状态）与右侧「开始验收」入口、每题依次可播放「原始题目录音 / 我的原始录音 / 单题示范音频」，转录区行内纠错高亮与单题示范卡清晰可读且支持划词收藏到 `study_clips`。

#### 路径 B：语音模式全真口语模考（兼容旧版 SOP 3）

**触发口令**（语音模式）：「按数据库里的弱项模拟一场雅思口语」

1. **开场读库定位弱项**：
   - 查询当前激活计划 `SELECT speaking_focus_json FROM plans WHERE is_active = 1 LIMIT 1`（用于读取本轮口语话题卡、考期与诊断重点；四科分差与错因直接查询实时 `practice_logs` / `question_items`）。
   - 查询最近 3 场 `speaking_sessions WHERE status = 'graded'` 及关联 `speaking_turns`，梳理历史高频语法错误、词汇单一表达与薄弱话题。
2. **全真三部分语音模考**：
   - AGY 扮演雅思口语考官，按顺序完成 Part 1（日常问答）、Part 2（给定话题卡 + 1 分钟准备 + 2 分钟独白）、Part 3（围绕弱项延伸抽象追问）。
   - 模考过程中完整记录每一轮考官原问题与用户语音回答的真实转译，不做润色篡改。
3. **结束后单事务落库**：
   - 计算四项评分 `fc_score`、`lr_score`、`gra_score`、`p_score`（0.5 步长）与按官方规则进位后的 `band_overall`，生成紧凑结构化 `review_json`（`SpeakingSessionReviewPayload`，不含 `criteria[*].code_tokens`；有结构化 `review_json` 时 `summary_md` 留空 `""`，仅无结构化 JSON 时写回退 `summary_md`）。
   - 插入 `speaking_sessions` 获取 `session_id`（`status = 'graded'`；Schema v9.1 已移除 `speaking_sessions.source_site` 与 `duration_min` 列）。
   - 按 `part IN (1, 2, 3)` 与递增 `turn_order` 批量插入全部 `speaking_turns`（含 `examiner_question`、`user_transcript`、紧凑结构化 `analysis_json`、`model_answer_text` 及可选经本机 TTS 工具合成落盘的 `model_answer_audio_local_path`；有结构化 `analysis_json` 时 `turn_feedback` 留空 `""`，仅无结构化 JSON 时写回退文本；Schema v9.1 已移除 `speaking_turns.recorded_at` 列）。
   - 插入关联 `practice_logs`：`practiced_date`、`skill = 'speaking'`、`test_name = topic_title`、`band_score = band_overall`、`speaking_session_id = <session_id>`（Schema v9.1 已移除 `practice_logs.source_site`、`duration_min` 与 `criteria_json` 列）。
   - 按路径 A 第 4 步质量红线，顺手通过 `ielts-cli review-drills-sync --db data/ielts.db --input-file <json> --strict`（或 `speaking-review-update` 顶层 `review_drills`）为本场已分析轮次写入 `spoken_short_answer` 验收题。
4. **验收核对**：
   - SQL 确认 `speaking_turns` 行数与本场问答轮次一致且 `part` 均在 `1..3` 内，运行 `ielts-cli review-drills-inspect --db data/ielts.db --speaking-id <session_id>` 确认验收题 `alignment_errors == []`。
   - 切回 App `复盘 · 口语`（严格只读），确认新场次出现在顶部切换器，正栏按 Part 1/2/3 分节展示四项分、考官原问题、回答转译与逐轮纠错，顶栏右侧出现验收入口。

---

### SOP 4：基于近期数据更新动态计划

**触发口令**：「看一下最近数据，更新动态计划」

1. **多维度汇总读库（含 `review_drills` 通关态）**：
   - 从 `settings` 读取用户配置的两阶段目标分（`stage1_*` / `stage2_*` / `active_stage`）与目标截止日期（`return_date` 字段，可在 `settings` 表中按个人考期自定义）。
   - 统计近 14 天 `practice_logs` 四科分数趋势与各科最近最多 3 次均值，对照当前阶段单项底线识别短板科目。
   - 按 `COALESCE(NULLIF(agy_error_type, ''), auto_error_type)` 统计 `question_items` 听力与阅读失分根因占比，并统计听力各 Part（`P1–P4`）平均正确率。
   - 检查近期 `writing_submissions` 与 `speaking_sessions` 四项小分短板，以及上一条激活计划的 `plan_tasks` 完成率（`is_done` / `done_at`）。
   - **只读巡检四科复盘验收通关进度（Schema v9.1）**：运行只读 CLI 排查所有未通关或缺失验收题的已批改记录：
     ```bash
     app/.build/debug/ielts-cli review-drills-inspect --db data/ielts.db --pending
     ```
     对照各记录的 `passed_count / total_count`、`is_record_passed` 与 `is_missing_drills`：
     - **优先排入复盘**：对「已批改但未验收通过」（`total_count > 0` 且 `is_record_passed == false`）的套题/作文/口语场次，优先生成对应 `review:<skill>?...` 复盘验收任务；
     - **已通关不再重复排入**：已满足 `total_count > 0 AND passed_count == total_count`（`is_record_passed == true`）的记录不再重复生成复盘任务，把每日配额留给新刷题或薄弱环节；
     - 若存在已批改但 `is_missing_drills == true` 的历史记录，向用户提示可按对应 SOP 补齐验收题。
2. **单事务切换唯一激活计划（强制原子任务与跳转契约）**：
   - 将旧激活计划失活：`UPDATE plans SET is_active = 0 WHERE is_active = 1;`
   - 插入新 `plans` 记录（`is_active = 1`、`speaking_focus_json`；Schema v8.0 已移除 `diagnosis_summary` 与 `top_weaknesses_json`，总览右侧不再展示顶部诊断长文，`speaking_focus_json` 仅供 AGY 语音口语模考后台读取）。
   - 为新 `plan_id` 写入 **3–6 条**高收益、短周期可执行的 `plan_tasks`（`sort_order`、`skill`、`title`、`target_path`；Schema v8.0 已移除 `detail` 小字列），并严格遵守以下硬性规则：
     - **单一动作原子性（硬规则）**：每条 `plan_tasks` 仅允许包含**一个**动作：`刷题`（`practice:...`）、`复盘`（`review:...`）、`词句巩固`（`clips`）或 `AGY 交互`（`target_path = ""`）；**严禁**在同一条任务中混合「复盘 + 刷题」（例如复盘剑雅 16 Test 1 与限时刷剑雅 16 Test 2 必须拆为两条独立任务，切忌为了压条数而合并）。
     - **套题级粒度与精简标题**：任务粒度对齐到**单套 Test**（如 `剑16 Test 1 阅读`、`剑16 Test 2 听力`），标题采用「动作 + 套题 + 必要括号焦点」短句（建议 ≤ 22 字，直接自说明）。听力与阅读**严禁拆成**多个单 Part / 单 Passage 碎片任务，如需强调重点部分，仅在标题括号中注明（如 `复盘 剑16 Test 1 阅读（P2 标题）`）；**仅写作允许**将 `Task 1` 与 `Task 2` 拆成独立任务。
     - **标准 `target_path` 跳转契约**：
       - **刷题（`practice`）**：`practice:<skill>?entry=cambridge&book=<N>&test=<N>[&task=<1|2>]`（`entry` 支持 `cambridge | mock | zhenjing`，默认 `cambridge`）。目录映射：`listening` → `/ielts/practice/listen/`，`reading` → `/ielts/practice/read/`，`writing`（剑雅真题）→ `/ielts/practice/write/`，`speaking`（剑雅真题）→ `/ielts/practice/speak/`，`entry=mock` → `/ielts/newmock/`，`entry=zhenjing`（雅思真经）写作 → `/ielts/practice/practical/write/`、口语 → `/ielts/practice/practical/speak/`。**注意区分**：剑雅写作真题务必用 `entry=cambridge`（映射 `/ielts/practice/write/`），切勿误指向雅思真经 `/ielts/practice/practical/write/`；**口语默认统一走新东方口语录音（`practice:speaking` → `/ielts/practice/speak/`）+ AGY 批改复盘（`review:speaking`）闭环**，不再默认生成「AGY 语音口语全真摸底」任务。同时向后兼容 `/ielts/...` 与允许域名（`ielts.koolearn.com` / `liuxue.koolearn.com`）URL，外部非新东方域名视为不可跳转。
       - **复盘（`review`）**：`review:<skill>?[log_id=<id>&][submission_id=<id>&][session_id=<id>&]test=<name>[&part=<1-4>][&task=<1|2>][&error=<code>]`（`<name>` 建议 URL 编码如 `%E5%89%9116%20Test%201`，App 亦兼容原始中文与空格）。库内已存在目标记录时，优先附精确 `log_id`（听/读）、`submission_id`（写作）或 `session_id`（口语）并配 `test` 与可选 `part`；若任务旨在复盘整套或多个错因，**不要**附带 `&error=` 以免隐藏其他错因（省略 `error` 时 App 会自动清空旧的错因筛选）。
       - **词句巩固（`clips`）**：`clips`（直达 `词句` 页）。
       - **AGY 交互任务**（仅在用户明确要求非跳页 AGY 互动时使用，例如词句改写或主动发起语音对练；常规口语练习优先生成 `practice:speaking` / `review:speaking`）：`target_path` 置空 `""`，App 总览列表不渲染右箭头且不触发页面跳转。
3. **验收核对**：
   - 执行只读核对 SQL，确认 `is_active = 1` 严格等于 `1`，且当前激活计划下每条 `plan_tasks` 均满足单一动作、套题粒度与合法 `target_path`：
     ```sql
     SELECT COUNT(*) AS active_plan_cnt FROM plans WHERE is_active = 1;

     SELECT pt.id, pt.sort_order, pt.skill, pt.title, pt.target_path, pt.is_done
     FROM plan_tasks pt
     JOIN plans p ON p.id = pt.plan_id
     WHERE p.is_active = 1
     ORDER BY pt.sort_order ASC, pt.id ASC;
     ```
   - 核查：无任何任务标题混写「复盘 + 刷题」；每条非 AGY 任务均有明确的 `practice:` / `review:` / `clips` 目标且引用的 `log_id` / `submission_id` / `session_id` 在库内真实存在；每条 AGY 任务 `target_path = ''`。
   - 切回 App `总览`，确认右侧「计划」列仅展示标题与最新 3–6 条极简原子任务（无顶部诊断长文与任务小字）；点左侧圆圈切换完成，点击非 AGY 任务标题或悬停右箭头（`→`）均可精准直达目标页面，AGY 任务不显示右箭头。

---

### SOP 5：按真实新东方快照校准 JS 适配器

**触发口令**：「按我刚抓的新东方样本校准 JS 适配器」

1. **读取真实诊断快照样本**：
   - 样本来源：刷题工具栏不设常驻蓝色抓取主按钮，正常交卷由事件驱动自动抓取入库；当结果页自动抓取重试耗尽时，用户在错误恢复条点击「保存诊断快照」写入 `raw_captures`，也可在目标页面通过右上角 `••• -> 重新抓取当前页` 兜底采集（详见 [ADR-0005](../adr/0005-remove-toolbar-capture-button-and-harden-auto-capture.md)）。
   - 直接通过 SQLite 查询 `raw_captures` 中最新待校准记录的 `source_url`、`page_title`、`skill_hint` 与 `payload_json`，定位真实 DOM 结构与同域 JSON 键名路径。
2. **先补脱敏黑盒测试（TDD）**：
   - 将脱敏后的页面结构与 JSON 样例存入 `tests/fixtures/`，在 `tests/test_koolearn_capture.py` 补充针对该新格式的黑盒回归用例并先运行确认失败。
3. **仅在站点适配层更新解析逻辑**：
   - 修改 `app/Sources/Web/KoolearnCaptureBridge.js` 及 `app/Sources/Web/` 下的 Swift 解析适配器。
   - 严禁将 `koolearn.com`、`xdf.cn` 域名或 DOM 选择器写入 `app/Sources/Data/`（避免触发 `AST001` / `AST002`）。
4. **全量验证与重新打包**：
   - 按 [build-and-verify.md](build-and-verify.md) 执行 `swift build`、`pytest tests/`、`harness doctor` 与 `app/scripts/build_app.sh`。
   - 同步将本次用于校准的 `raw_captures` 按 [SOP 1](#sop-1分析刚抓的听力与阅读套题) 完成入库并置为 `parsed`（通过 SQLite 核验，App `复盘` 页不设独立快照分段）。

---

### SOP 6：补全词句语境释义与考点

**触发口令**：「帮我补全刚收的词句释义和考点」

1. **读取待补释与待标权词句**：
   - 查询 `study_clips WHERE TRIM(meaning) = '' OR priority = 0 ORDER BY created_at DESC`（若用户指定套题或科目，可附加 `source_test` 或 `skill` 过滤），同时带出已有 `meaning`、`priority` 及用户个人备注 `note`（只读参考上下文）。
2. **结合原句与用户备注提炼自包含释义并评定备考权重**：
   - 对照每条记录的 `selected_text`、完整 `context_sentence`、`skill`、`source_test` 及用户已有的只读 `note`（若用户在 `note` 中写下了猜测、疑问或易混词，可在 `meaning` 中顺带澄清点拨，**但绝不修改 `note` 本身**）：
     - **仅对 `TRIM(meaning) = ''` 的记录补写 `meaning`**（已有非空 `meaning` 保持原样不改写），确保高密度且完全自包含：
       - **脱离原卷自包含与防泄题（硬规则）**：`词句` 页用于脱离单次试卷独立复习，**严禁**写入依赖原卷才能看懂的外部指针（如 `Q33`、`Q30 干扰项 A`、`Q29 干扰项 B`、`P2`、`词库 C`、`对应 Q10 填空答案`、`定位句` 等）或依赖临时对话上下文的口语开场（如 `对！`）；具体题号错因与干扰项解析归属 `复盘` 页（`question_items.agy_diagnosis`）。若要保留同义替换，必须直接写出完整英文词对（如 `intuition ↔ instinct`、`ringed by = encircled`）。巩固揭晓前 App 会自动对 `meaning` / `note` 中的原词、曲折变形、同根派生词、英美拼写变体、短语实词、音节拆分（如 `de-co-rate`）与内嵌音标执行脱敏掩码；撰写释义时仍应以精准中文释义 + 独立同义替换/搭配为主，避免在中文解释里直接拼出零散字母线索。
       - **单词或短语**：写入该语境下的精准中文释义 + 1–2 个高频雅思同义替换、固定搭配或易混辨析（遇语法陷阱、中式假朋友或语域限制时一并点明**为什么这么用/不能怎么用**；听力条目可补充连读/弱读或易错拼写点）。
       - **分句或整句**：提炼句子主干、转折/因果结构或可复用的写作/口语句式要点，并简明说明**为何这样组织更地道/更稳妥**。
     - **为所有 `priority = 0` 的记录评定明确权重（`3` / `2` / `1`，不得留 `0`）**：
       - **`3`（高频必背）**：跨科高频核心实词、核心同义替换词、易混功能词或逻辑连接（如 `the number of` vs `a number of`、`owing to`、`parallels with`、`occupation`、`redundancy`、`deterred from`、`archaeologists`、`excavated`、`artefacts`）。
       - **`2`（中频常考）**：常见雅思场景词、实用搭配、写作口语提分表达与句式（如 `creep into`、`astounding`、`novice`、`resentful`、`intrusion`、`precautions and intricate design`、`It can be said without exaggeration that`）。
       - **`1`（低频背景）**：冷门学科专词、特定文章背景术语或仅需考场跳过的低频词（如 `Stoicism`、`legitimate peripheral`、`inward incline`、`subsistence agriculture`、`corporate revolution`）。
3. **单事务写回**：
   - 在单个 SQLite 事务中**仅更新 `meaning`、`priority` 与 `updated_at = datetime('now', 'localtime')`**（既有非空 `meaning` 仅更新 `priority` 与 `updated_at`）；也可通过 CLI 写回：
     ```bash
     app/.build/debug/ielts-cli clip-update --id <id> --meaning "..." --priority <3|2|1>
     ```
     （若仅补标权重，可只传 `--priority <3|2|1>`）。
   - **严禁**修改 `note`（我的备注）、`selected_text`、`context_sentence`、`highlight_start`、`highlight_end`、`is_mastered`、`recall_streak` 与 `last_recalled_at`。
4. **验收核对**：
   - SQL 确认目标记录均满足 `TRIM(meaning) != ''` 且 `priority IN (1, 2, 3)`（无残留 `priority = 0`），新写 `meaning` 无题号指针，且用户原有 `note`、既有 `meaning`、原句、高亮偏移与巩固进度完全未发生变更。
   - 切回 App `词句` 页，确认权重标签、详情区「语境释义」已自动刷新且「我的备注」保持原样；进入「开始巩固」时按高权重优先（`3 > 2 > 0 > 1`）排队并可正常作为脱敏线索参与主动提取训练。

---

### SOP 7：用未掌握词句开展口语模考或作文升档改写

**触发口令**：「用我最近没掌握的词句练一场口语 / 写段改写」

1. **读取未掌握词句池**：
   - 查询 `study_clips WHERE is_mastered = 0 ORDER BY CASE priority WHEN 3 THEN 3 WHEN 2 THEN 2 WHEN 0 THEN 1 ELSE 0 END DESC, created_at DESC LIMIT 8`（高权重优先抽取 5–8 条；若用户指定主题、科目或套题，按 `skill` / `source_test` 筛选）。
   - 向用户呈现本轮目标词句清单及其语境释义，明确练习目标。
2. **在真实输出中引导运用**：
   - **口语模考路径**：结合当前激活计划的 `speaking_focus_json` 或当季口语题库，按 [SOP 3](#sop-3口语录音深度复盘与语音模考) 开展 Part 1–3 或专项追问，引导用户在口语回答中自然运用目标词句；结束后按 SOP 3 单事务写回 `speaking_sessions`、`speaking_turns` 与 `practice_logs`。
   - **作文升档改写路径**：选取用户近期 `writing_submissions` 段落或真经写作题干，引导用户使用目标词句或其同义替换完成句段改写，并逐句反馈搭配准确性、语域恰当度与语法自然度。
3. **按实际表现更新掌握状态**：
   - 仅针对用户在本轮中准确且自然用出的词句，在单个 SQLite 事务中标记已掌握并同步巩固阶梯与时间戳：
     `UPDATE study_clips SET is_mastered = 1, mastered_at = datetime('now', 'localtime'), recall_streak = 3, last_recalled_at = datetime('now', 'localtime'), updated_at = datetime('now', 'localtime') WHERE id = ?`
   - 尚未熟练或误用的词句保持 `is_mastered = 0`，可在 `meaning` 中追加一条简短易错提示，严禁覆写用户 `note`，也不强行勾选掌握。
4. **验收核对**：
   - SQL 确认达标词句的 `is_mastered = 1`、`mastered_at`、`recall_streak = 3` 与 `last_recalled_at` 均已写入，未达标词句仍留在未掌握集合。
   - 切回 App `词句` 页，确认已达标词句从「未掌握」分段流转至「已掌握」分段；若同时完成整场口语模考，同步核对 `复盘 · 口语` 新场次。

---

## 4. 常用只读诊断 SQL 速查

```sql
-- 1. 查看所有待解析快照
SELECT id, created_at, skill_hint, source_url, LENGTH(payload_json) AS payload_bytes
FROM raw_captures
WHERE status = 'pending'
ORDER BY created_at DESC;

-- 2. 统计听力错因分布（优先 agy_error_type，空值回退 auto_error_type）
SELECT COALESCE(NULLIF(qi.agy_error_type, ''), qi.auto_error_type) AS error_type,
       COUNT(*) AS cnt
FROM question_items qi
JOIN practice_logs pl ON pl.id = qi.log_id
WHERE pl.skill = 'listening'
  AND (qi.is_correct = 0 OR qi.is_guessed = 1)
GROUP BY error_type
ORDER BY cnt DESC;

-- 3. 查看各科最近最多 3 次练习记录
WITH ranked AS (
  SELECT skill, practiced_date, test_name, band_score,
         ROW_NUMBER() OVER (PARTITION BY skill ORDER BY practiced_date DESC, id DESC) AS rn
  FROM practice_logs
)
SELECT skill, practiced_date, test_name, band_score
FROM ranked
WHERE rn <= 3
ORDER BY skill, rn;

-- 4. 查看待补释或待标权词句（meaning 为空或 priority = 0，同时带出用户只读 note）
SELECT id, skill, source_test, priority, selected_text, context_sentence, meaning, note, created_at
FROM study_clips
WHERE TRIM(meaning) = '' OR priority = 0
ORDER BY created_at DESC;

-- 5. 查看高权重优先的 8 条未掌握词句（排序 3 > 2 > 0 > 1，供口语/写作主动运用）
SELECT id, skill, source_test, priority, selected_text, context_sentence, meaning, note, created_at
FROM study_clips
WHERE is_mastered = 0
ORDER BY CASE priority WHEN 3 THEN 3 WHEN 2 THEN 2 WHEN 0 THEN 1 ELSE 0 END DESC,
         created_at DESC
LIMIT 8;

-- 6. 查看最近一条听/读套题的原文素材与错题锚点覆盖情况
SELECT pm.log_id, pm.part, pm.title,
       LENGTH(pm.content_blocks_json) AS blocks_bytes,
       LENGTH(pm.question_groups_json) AS groups_bytes,
       pm.audio_local_path,
       (SELECT COUNT(*) FROM question_items qi
        WHERE qi.log_id = pm.log_id AND qi.part = pm.part
          AND qi.evidence_anchor_json != '{}') AS anchored_questions
FROM practice_materials pm
WHERE pm.log_id = (
  SELECT id FROM practice_logs
  WHERE skill IN ('listening', 'reading')
  ORDER BY id DESC
  LIMIT 1
)
ORDER BY pm.part ASC;

-- 7. 检查当前激活计划的原子任务与 target_path 跳转契约
SELECT pt.id, pt.sort_order, pt.skill, pt.title, pt.target_path, pt.is_done
FROM plan_tasks pt
JOIN plans p ON p.id = pt.plan_id
WHERE p.is_active = 1
ORDER BY pt.sort_order ASC, pt.id ASC;

-- 8. 按科目汇总四科复盘验收题（review_drills）的通关与待测进度
SELECT skill,
       COUNT(*) AS total_drills,
       SUM(is_passed) AS passed_drills,
       SUM(CASE WHEN is_passed = 0 THEN 1 ELSE 0 END) AS pending_drills,
       SUM(attempt_count) AS total_attempts
FROM review_drills
GROUP BY skill
ORDER BY CASE skill WHEN 'listening' THEN 1 WHEN 'reading' THEN 2 WHEN 'writing' THEN 3 ELSE 4 END;
```

---

## 5. 本地可观测性只读 CLI 巡检与崩溃排障

在手动触发周度复盘（[SOP 4](#sop-4基于近期数据更新动态计划)）或排查抓取、复盘验收、离线语音、性能与崩溃问题（[SOP 5](#sop-5按真实新东方快照校准-js-适配器)）时，可通过以下**严格真只读** CLI 命令检视本地 SQLite（Schema v9.1）及本机崩溃报告（零写库、零触发迁移、零云端上传、零外部 API 调用）。完整表结构、指标字典与时区契约见 [observability-spec.md](../reference/observability-spec.md)。

- **真只读保证**：下列所有数据库巡检命令均经由 `DatabaseManager(path: ..., readOnly: true)` 打开 SQLite（底层使用 `SQLITE_OPEN_READONLY` 与 `PRAGMA query_only = ON`，跳过文件创建与 DDL 迁移），可在 `chmod 444` 只读文件、正式运行库或 `data/backups/` 历史备份上无损运行。
- **时间参数口径**：`obs_*` 表时间字段与 `--since` / `--until` 参数统一为 **UTC ISO-8601**（如 `2026-12-01T00:00:00.000Z`）；跨表关联本地时间的业务表（含 `review_drills`）或 `raw_captures.created_at` 时须显式使用 `datetime(ts, 'localtime')` 或 `datetime(created_at, 'utc')`。

```bash
# 0. 查看完整 JSON 命令目录（含各子命令只读/读写属性与参数说明）
app/.build/debug/ielts-cli help

# 1. 数据库完整性与空间健康体检（quick_check、foreign_key_check、DB/WAL/SHM 体积、各表行数与 dbstat 占用、obs_* 占比、busy/慢查询统计）
app/.build/debug/ielts-cli db-health --db data/ielts.db

# 2. 抓取质量与失败审计（排查 parse_error、media_failed、incomplete、异常与富度退化，返回 raw_capture_id、saved_log_id、target_table、attempt_group_id、parse_source）
app/.build/debug/ielts-cli obs-audit --db data/ielts.db [--limit 100] [--since <utc_iso>] [--until <utc_iso>] [--session-id <uuid>]

# 3. 学习行为、听力重听热区、抓取管道与复盘验收汇总（存在验收/离线语音事件时自动附带 review_drills_summary）
app/.build/debug/ielts-cli obs-summary --db data/ielts.db [--since <utc_iso>] [--until <utc_iso>] [--session-id <uuid>] [--top 10]

# 4. 启动、流畅度、内存、CPU、能耗、磁盘与稳定性聚合（支持 drill_eval_ms / speech_start_ms / speech_first_partial_ms / speech_finalize_ms）
app/.build/debug/ielts-cli obs-perf --db data/ielts.db [--since <utc_iso>] [--until <utc_iso>] [--session-id <uuid>] \
  [--kind launch|fluidity|memory|cpu|energy|disk|stability] [--metric <metric_name>] [--live-sample]

# 5. 查询 UI、复盘验收、离线语音与运行健康事件明细（支持 drill_session / drill_attempt / speech_recognition / drill_sync / ui_error / web_health 等）
app/.build/debug/ielts-cli obs-events --db data/ielts.db [--since <utc_iso>] [--until <utc_iso>] [--session-id <uuid>] [--event-type <type>] [--limit 200]

# 6. 查询抓取执行明细（按 --attempt-group-id 串联同页自动重试、手动补抓与失败上报）
app/.build/debug/ielts-cli obs-runs --db data/ielts.db [--since <utc_iso>] [--until <utc_iso>] [--session-id <uuid>] \
  [--run-id <id>] [--outcome <outcome>] [--attempt-group-id <group_id>] [--limit 200]

# 7. 查询会话版本与环境元表（起止时间、App 版本、构建号、Git SHA、OS 与 Schema 版本）
app/.build/debug/ielts-cli obs-sessions --db data/ielts.db [--limit 50]

# 8. 按 ID 下钻 raw_captures 原始诊断快照与关联 run_id（衔接 obs-audit 返回的 raw_capture_id）
app/.build/debug/ielts-cli obs-raw-capture --db data/ielts.db --id <raw_capture_id>

# 9. 只读扫描本机 macOS 崩溃日志（~/Library/Logs/DiagnosticReports/ 中的 IELTSWorkbench*.ips / ielts-cli*.ips）
app/.build/debug/ielts-cli obs-crash-reports [--limit 10] [--dir ~/Library/Logs/DiagnosticReports] [--dsym dist/IELTSWorkbench.app.dSYM]

# 10. 只读巡检四科复盘验收题通关状态、缺失验收题记录与对齐错误（支持 --pending 仅看待通关/缺题/异常记录）
app/.build/debug/ielts-cli review-drills-inspect --db data/ielts.db \
  [--skill listening|reading|writing|speaking] \
  [--log-id <id> | --writing-id <id> | --speaking-id <id>] [--pending]
```

- **`db-health`**：先核验 `quick_check_ok`、`foreign_key_violations`、`wal_file_bytes` 与 `obs_*` 表占比；若 WAL 接近 4 MB 或观测表体积膨胀，按 [build-and-verify.md](build-and-verify.md) 执行维护命令 `obs-prune --checkpoint`（写维护命令不在纯巡检阶段自动执行）。
- **`obs-audit` + `obs-runs` + `obs-raw-capture`**：先通过 `obs-audit` 筛出失败或退化抓取（已排除 `skipped_duplicate` 与 `cancelled_superseded` 误报），再用 `obs-runs --attempt-group-id <id>` 串联同页完整重试过程，最后对非空 `raw_capture_id` 执行 `obs-raw-capture --id <id>` 直接检视原始负载以推进 [SOP 5](#sop-5按真实新东方快照校准-js-适配器)。
- **`obs-summary` + `obs-events` + `obs-perf`**：周度复盘时结合 `audio_play_spans.transcript_block_heat` 定位反复回听的听力卡壳句段；性能排查时核对 `launch` 单调序（`did_finish_launching_ms <= first_frame_ms <= tti_ms`）、`warm_resume_ms` 的 `db_changed` 比例与 `fluidity/hang_ms` 卡顿分布，并按时间窗查 `obs-events` 与 `obs-sessions`。
- **四科复盘验收与离线语音排障（Schema v9.1）**：
  1. **总览巡检 `review_drills_summary`**：运行 `ielts-cli obs-summary --db data/ielts.db [--since <utc_iso>]`，当时间窗内存在任意验收或离线语音事件时，返回 JSON 自动附带 `review_drills_summary`（无事件时省略该字段以兼容旧消费方），集中检视：
     - 会话完结率：`session_total`、`session_passed_count`、`session_abandoned_count`、`session_by_outcome`；
     - 四科答题表现：`attempt_total`、`attempt_pass_rate`、`attempt_by_skill` 及 `attempt_fail_reasons`（如 `mismatch`、`word_count_short`、`missing_required`、`forbidden_hit`）；
     - 离线语音健康度：`speech_total`、`speech_success_count`、`speech_failed_count`、`speech_permission_denied_count`、`speech_no_speech_count`、`speech_by_outcome` 及 `sync_count`。
  2. **按事件类型下钻排障**：
     ```bash
     # 验收会话（查中途放弃、净耗时与重测标记）
     app/.build/debug/ielts-cli obs-events --db data/ielts.db --event-type drill_session --limit 50
     # 单题判分（查 fail_reason、各科通过率与重排重试）
     app/.build/debug/ielts-cli obs-events --db data/ielts.db --event-type drill_attempt --limit 100
     # 离线语音识别（定位 auth_denied / mic_denied / on_device_unavailable / no_speech_detected / error，不含口语原文）
     app/.build/debug/ielts-cli obs-events --db data/ielts.db --event-type speech_recognition --limit 100
     # 验收题同步审计（核对 inserted / updated / preserved_passed / deleted / strict / reset_progress）
     app/.build/debug/ielts-cli obs-events --db data/ielts.db --event-type drill_sync --limit 50
     ```
  3. **判分与离线语音延迟检查**：
     ```bash
     app/.build/debug/ielts-cli obs-perf --db data/ielts.db --kind fluidity --metric drill_eval_ms
     app/.build/debug/ielts-cli obs-perf --db data/ielts.db --kind fluidity --metric speech_start_ms
     app/.build/debug/ielts-cli obs-perf --db data/ielts.db --kind fluidity --metric speech_first_partial_ms
     app/.build/debug/ielts-cli obs-perf --db data/ielts.db --kind fluidity --metric speech_finalize_ms
     ```
  4. **系统统一日志关联**：若出现权限拒绝、离线模型不可用或音频引擎启动异常，配合系统日志排查（口语转写原文默认受 `privacy: .private` 保护，不入公开日志亦不入 `obs_ui_events`）：
     ```bash
     log show --predicate 'subsystem == "io.github.nanzhi84.IELTSWorkbench" AND category IN {"ReviewDrills", "OfflineSpeech", "OfflineSpeechRecognizer"}' --last 1h --info
     ```

### 5.1 崩溃排障闭环（`.ips` + `.dSYM`）

当应用发生意外退出或用户反馈闪退时，按以下 4 步纯本地闭环完成定位：

1. **扫描并解析最新 `.ips` 报告**：
   ```bash
   app/.build/debug/ielts-cli obs-crash-reports --limit 5 --dsym dist/IELTSWorkbench.app.dSYM
   ```
   获取最新崩溃报告的 `captureTime`、`exception`、`termination`、崩溃线程前若干栈帧、主程序加载基址及自动生成的 `atos` 符号化命令。
2. **核对构建版本与 `.dSYM` UUID**：
   运行 `app/.build/debug/ielts-cli obs-sessions --db data/ielts.db --limit 10` 对照崩溃时间点对应会话的 `build_version` 与 `git_sha`（异常终止会话的 `ended_at` 通常为空）；再用 `dwarfdump --uuid dist/IELTSWorkbench.app.dSYM` 确认本地 `.dSYM` 的 UUID 与 `.ips` 中 `IELTSWorkbench` 镜像 UUID 匹配。
3. **使用 `atos` 符号化崩溃栈帧**：
   直接运行 `obs-crash-reports` 提示的 `atos` 命令（格式如下），还原出具体 Swift 符号与源码文件行号：
   ```bash
   atos -arch arm64 \
     -o dist/IELTSWorkbench.app.dSYM/Contents/Resources/DWARF/IELTSWorkbench \
     -l <load_address> <frame_address_1> [<frame_address_2> ...]
   ```
4. **关联崩溃前运行时上下文**：
   将崩溃时间窗传入 `obs-events`（重点查看 `ui_error`、`web_health`、`memory_purge`）、`obs-perf --kind fluidity|memory|stability` 与系统统一日志：
   ```bash
   log show --predicate 'subsystem == "io.github.nanzhi84.IELTSWorkbench"' --last 1h --info --debug
   ```
   结合还原出的崩溃栈帧定位根因并补充回归测试，修复后按 [build-and-verify.md](build-and-verify.md) 重新执行 `bash app/scripts/build_app.sh --release` 生成匹配的新 `.app` 与 `.dSYM`。
