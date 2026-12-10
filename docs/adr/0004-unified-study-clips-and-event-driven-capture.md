# ADR-0004: 同源词句语境沉淀、总览四科联动与事件驱动自动抓取

- **状态 (Status)**：Accepted
- **日期 (Date)**：2026-12-03

## 1. 背景与上下文 (Context)

在 [ADR-0001](0001-native-swiftui-wkwebview-local-sqlite.md) 确立的原生 macOS 与本地单一 SQLite 架构，以及 [ADR-0002](0002-dual-layer-passive-js-capture-snapshot-fallback.md) 确立的被动 JS 采集与快照兜底架构之上，实际在 `ielts.koolearn.com` / `liuxue.koolearn.com` 高频刷题与复盘时暴露出三类体验与数据完整性痛点：

1. **划词沉淀割裂与云端外泄**：刷题或精听时拖选英文文本，新东方页面自带的查词浮层与精听单句星标按钮（`collectSentence`）会触发登录态收藏并上传至新东方「我的雅思」，导致个人生词与句型散落在第三方云端，无法与本地 `ielts.db` 联动；若在本地拆分为「生词表」与「句子表」，则会迫使用户在阅读中做分类决策并割裂原句语境。
2. **总览诊断视角偏科**：总览左下并排双图原先固定展示听力错因与听力 Part 正确率，无法在不堆砌新卡片或额外次级 Tab 的前提下，快速切换查看阅读错因与 Passage 正确率、写作四项小分与 Task 1/2 对比，或口语四项小分与近期走势。
3. **交卷后手动抓取易遗漏**：原先仅支持交卷后手动点击工具栏「抓取」，高强度模考或写作提交后容易忘记入库；若改用持续轮询 DOM，既会带来平时刷题的持续开销与写作文草稿自动保存时的误触，也会在用户回看历史结果页时反复弹窗打扰。

本决策在严格维持 [AGENTS.md](../../AGENTS.md) 硬红线（零外部 LLM API、零 `agy -p`、本地 SSOT SQLite、单向分层纯净度）的前提下，给出统一架构方案。

## 2. 决策方案 (Decision)

### 2.1 同源 `study_clips` 语境沉淀与屏蔽站内云端收藏

1. **主导航与刷题三段收敛**：
   - 侧边栏由 3 项扩展为 4 项：`总览`、`刷题`、`复盘`、`词句`；`复盘` 严格保留 `听力 / 阅读 / 作文 / 口语 / 快照` 5 分段且 `口语` 保持只读。
   - `刷题` 页工具栏采用互补且无重叠的 3 分段入口（`雅思真题` | `雅思模考` | `雅思真经`），纯净模式下屏蔽营销首页并补齐真经详情页推广侧栏隐藏。
2. **单一路径同源表（`study_clips`，第 10 张表）**：
   - 在 [scripts/init_db.py](../../scripts/init_db.py) 中幂等新增 `study_clips` 表，不设 `word` / `sentence` 类型区分字段：单词、短语、分句与整句全部统一保存为完整原句 `context_sentence`、划选片段 `selected_text`、高亮字符区间 `(highlight_start, highlight_end)`（异常或全零偏移时自动回退子串定位）、可选 `note`、`skill`（`CHECK` 约束为 4 科小写枚举）、`source_test`、`source_url` 与掌握状态（`is_mastered`、`mastered_at`）。
   - 对规范化后的 `(context_sentence, selected_text)`（去首尾空白、忽略大小写）执行去重合并：重复收入时保留原记录 ID，新备注非空则覆盖更新 `note` 与 `updated_at`，新备注为空则保留既有备注。
   - 「词句」页固定渲染完整 `context_sentence` 并用柔和系统蓝底高亮 `selected_text`，提供 `未掌握 / 已掌握 / 全部` 分段、科目过滤、按套题分组及「遮挡释义」自测开关；明确不提供 Anki/CSV 导出、不自建离线词典引擎或重型间隔重复（SRS）排程器。
3. **屏蔽站内云端弹窗与原生划词浮层**：
   - 在 [KoolearnPurifier.swift](../../app/Sources/Web/KoolearnPurifier.swift) 的可逆门控类 `html.ielts-wb-pure` 下隐藏新东方查词浮层（`style_dictionary*`、`style_dict-*`）与精听单句星标上传按钮（`collectSentence`），严禁对 React 托管节点执行 `.remove()`，并完整保留页面正常文本拖选与音频交互，确保零划词数据上传至新东方「我的雅思」。
   - 在 [KoolearnCaptureBridge.js](../../app/Sources/Web/KoolearnCaptureBridge.js) 实现纯本地选区原句提取（兼容 `Dr.`、`Mr.`、`e.g.`、`i.e.`、`U.S.` 等常见缩写避免提前断句），经 `WKScriptMessageHandler` 唤起原生 macOS 极简悬浮气泡，提供本机离线系统词典查词（Look Up）、可选单行备注、`⌘S` 静默秒存与右键「收入词句」。

### 2.2 总览四科动态诊断联动（零新增视觉密度）

1. **复用顶部四科指标行直接切换**：直接将总览顶部 `听力`、`阅读`、`写作`、`口语` 四个指标设为可点击切换目标，仅在当前选中科目下方渲染一条 `2pt` `Color.accentColor` 细底线，不新增独立 Tab 栏或额外诊断卡片。
2. **自动默认聚焦最弱科目**：应用启动时由 [DatabaseManager.swift](../../app/Sources/Data/DatabaseManager.swift) 实时计算 `weakestSkill`（优先选中当前离阶段目标底线最远或分数最低的有效科目；全科无数据时默认选中 `listening`），用户手动点击切换后保留当次会话选择。
3. **左下双图按科目动态映射并支持钻取**：
   - **听力**：听力错因 Top 4（优先 `agy_error_type`，空值回退 `auto_error_type`）+ `P1–P4` 正确率柱状图；点击错因条跳转 `复盘 · 听力` 并带入错因筛选。
   - **阅读**：阅读错因 Top 4（按阅读 7 类错因实时聚合）+ `P1–P3` 正确率柱状图；点击错因条跳转 `复盘 · 阅读` 并带入错因筛选。
   - **写作**：已批改作文的四项小分均值（`TR / CC / LR / GRA`，低于阶段底线标系统红）+ `Task 1` vs `Task 2` 均分对比柱状图；点击跳转 `复盘 · 作文`。
   - **口语**：四项小分均值（`FC / LR / GRA / P`，低于阶段底线标系统红）+ 最近最多 5 场口语得分柱状图（`MM/dd`）；点击跳转 `复盘 · 口语`。

### 2.3 事件驱动自动抓取、有限次退避补齐与指纹去重（方案 A）

1. **零空转轮询的双事件驱动**：扩展 [KoolearnCaptureBridge.js](../../app/Sources/Web/KoolearnCaptureBridge.js)，平时浏览目录页、做题与写草稿全程 0 轮询，仅由两类被动事件触发抓取评估：
   - **同域结果/提交响应事件**：听/读单科 `getTestResultInfoByResultId`（配合 `getQuestionData`）、全真模考 `getMockReport` / `mockTest/test/getTestResultInfoByResultId`，以及写作 `saveUserNote`（严格校验请求体含 `status === 1` 正式提交，忽略草稿自动保存）、`getUserNoteList`、`myWriteAnswer`、`writing/report`。
   - **SPA 路由事件**：拦截 `history.pushState`、`replaceState` 与 `popstate`，仅在进入 `/result`、`/analysis/`、`/write/report/` 等结果解析路径时触发。
2. **800ms 防抖与有限次退避补齐**：命中事件后延迟 `800ms` 聚合接口缓存与页面 DOM；若在结果页上数据仍未齐备（如听/读两个接口先后到达），仅按 `1s → 2s → 4s` 最多重试 3 次后自动停止，一旦跳离结果页立即取消定时器。
3. **稳定指纹去重与方案 A 确认弹窗**：
   - JS 桥从结果页 URL 参数（如 `testResultId`、`test`）或写作提交标识（`writingNoteId` / `questionId` + 正文哈希）提取稳定 `source_fingerprint`，随抓取载荷通过 `WKScriptMessageHandler`（`ieltsWorkbenchAutoCapture`）推送给 Swift 端。
   - 在 `practice_logs` 与 `writing_submissions` 中幂等新增带索引的 `capture_fingerprint TEXT NOT NULL DEFAULT ''` 列，实现跨重启持久化去重。
   - Swift 端收到自动推送后同时满足三项条件才自动弹出 `CaptureSheetView`（方案 A）：(1) 指纹未存在于 SQLite；(2) 指纹不在当前会话用户点「取消」的忽略集合内；(3) 经 [KoolearnCaptureParser.swift](../../app/Sources/Web/KoolearnCaptureParser.swift) 成功解析为结构化 `.objectiveTest` 或 `.writing`（绝不对未识别页面自动弹出快照噪点）。
   - 用户在弹窗中顺手勾选「蒙对」（`is_guessed`）后点击「存入」，记录与 `capture_fingerprint` 原子落盘；点击「取消」则将该指纹加入当次会话忽略集合，回看同一旧卷不再打扰。
   - 工具栏蓝色「抓取」按钮始终保留，点击时绕过去重直接手动触发，并保留写入 `raw_captures` 的原始快照兜底能力。

### 备选方案权衡

- **拆分 `words` 与 `sentences` 两表并加入 Anki/CSV 导出与 SRS 排程**：会增加划词时的分类负担与多视图切换成本，割裂词汇与雅思真题原句语境，并使应用滑向重型背词软件；选用同源 `study_clips` 配合「遮挡释义」轻自测与 AGY 人工语境演练更贴合冲刺闭环。
- **放行新东方原生查词与云端生词本**：会导致个人学习轨迹外流至第三方平台且无法供本地 SQLite 与 Antigravity 复用，故在纯净模式下可逆屏蔽并替换为 macOS 本机离线 Look Up 与本地沉淀。
- **在总览页新增四科子 Tab 栏或并排铺开 4 组独立诊断卡片**：会破坏总览 3 秒可读性与 macOS 原生留白密度，故复用顶部 4 科指标行作为隐形切换开关。
- **定时轮询 DOM（`setInterval`）**：在目录页与答题页持续消耗主线程，且容易在写作草稿自动保存或页面半渲染状态误触抓取，故放弃。
- **方案 B（后台静默自动入库，不弹确认 Sheet）**：虽然省去一次确认点击，但会剥夺用户在交卷记忆最新鲜时勾选听力/阅读「蒙对」（`is_guessed`）的唯一窗口，直接降低错因诊断保真度，故选用带确认 Sheet 的方案 A。
- **维持纯手动点击「抓取」**：无法解决高频练习后漏抓的摩擦，作为兜底与重抓入口保留，主路径升级为事件驱动自动触发。

## 3. 影响与后果 (Consequences)

- **收益**：
  - 划词、查词与词句沉淀 100% 本地闭环，零第三方云端上传、零外部大模型 API，并可直接通过 [agy-workflow.md](../runbooks/agy-workflow.md) 的人工 SOP 补释或驱动口语/写作主动复用。
  - 总览页在零新增视觉负担的前提下补齐听、读、写、说全四科深度诊断与一键钻取能力。
  - 交卷与写作提交后自动弹出结构化确认 Sheet，实现平时 0 轮询、草稿 0 误触、旧卷回看 0 打扰，同时保留手工「抓取」与快照兜底安全网。
- **代价与演进边界**：
  - 数据库由 9 张表演进为 10 张表（新增 `study_clips`），并在 `practice_logs` 与 `writing_submissions` 新增 `capture_fingerprint` 列；[scripts/init_db.py](../../scripts/init_db.py) 与 [DatabaseManager.swift](../../app/Sources/Data/DatabaseManager.swift) 必须保证对存量 v4.0 数据库无损幂等迁移。
  - 站点弹窗隐藏选择器、结果接口名与 SPA 路由规则严格收敛于 `app/Sources/Web/`（受 `.agents/harness.json` `AST001` / `AST002` 约束），后续新东方前端改版时通过 [agy-workflow.md](../runbooks/agy-workflow.md) 中的 `SOP 5` 集中校准。
  - `study_clips` 明确不提供导出接口与自动化记忆曲线排程，所有语境释义补全与主动输出训练严格保持由用户手动打开 Antigravity 触发。
