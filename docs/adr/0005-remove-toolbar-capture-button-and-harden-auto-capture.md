# ADR-0005: 移除工具栏主抓取按钮、保留溢出兜底并加固自动抓取链路

- **状态 (Status)**：Accepted
- **日期 (Date)**：2026-12-07
- **关联决策 (Related)**：修订 [ADR-0002](0002-dual-layer-passive-js-capture-snapshot-fallback.md) 与 [ADR-0004](0004-unified-study-clips-and-event-driven-capture.md)（收敛工具栏入口与失败兜底快照路径，完整保留 ADR-0004 方案 A 的 `CaptureSheetView` 确认流程）

## 1. 背景与上下文 (Context)

在 [ADR-0004](0004-unified-study-clips-and-event-driven-capture.md) 引入事件驱动自动抓取后，`刷题` 页工具栏右上角仍常驻蓝色主按钮「抓取」（`DSPrimaryButton`）。高频刷题过程中，该入口带来两类体验问题：

1. **主操作冗余与误触发**：正常交卷或提交作文后 800ms 内已自动触发结构化抓取，常驻蓝色主 CTA 显得多余；同时该按钮在目录页、答题页与模考汇总页同样醒目，用户难以判断应当在哪个页面点击，误点后会弹出「原始页面快照」确认窗。由于 `复盘` 已精简为 `听力 / 阅读 / 写作 / 口语` 4 分段（移除独立 `复盘 · 快照` 分段），误存至 `raw_captures` 的快照在 App 内缺乏可见去向。
2. **自动抓取链路尚存边界盲区**：直接删除工具栏主抓取按钮前，代码审计发现 6 类可能造成漏抓或卡死的缺口：结果页自动解析 3 次退避耗尽或 DOM 观察超时后静默停止且无法落盘 Layer 2 诊断快照；误点弹窗「取消」会通过会话忽略表永久锁死该指纹直至重启；Swift 端单一解析任务在并发推送时会取消前一个指纹且不回传 NACK，且页面加载完成后缺少桥接脚本晚注入自愈；模考双写作共用结果 URL 导致指纹碰撞、未批改作文修订重提不会再次触发、多 Part 模考解析页加载 Part 1 后即锁死在 Tier 3 忽略后续懒加载标签页；跨 App 重启后内存丰富度表重置，且离线补全检查采用任意单 Part 存在即放行的宽松判断，漏检缺失 Part 与未缓存题组图表。

本决策在严格维持 [AGENTS.md](../../AGENTS.md) 全部红线（零外部 LLM API、零 `agy -p`、单一题源零云端上传、本地单一 SQLite、站点逻辑严格收敛于 `app/Sources/Web/`）的前提下，完成工具栏收敛与自动抓取可靠性加固。

## 2. 决策方案 (Decision)

### 2.1 工具栏回归纯浏览器控件、保留 `•••` 溢出兜底与 `CaptureSheetView`

1. **移除顶部蓝色「抓取」主 CTA**：
   - 从 [PracticeStudioView.swift](../../app/Sources/Views/Practice/PracticeStudioView.swift) 的 `PracticeToolbarView` 移除蓝色主按钮 `抓取`，顶部工具栏精简为纯浏览器导航与三段入口：`← → ↻ | 雅思真题 / 雅思模考 / 雅思真经 | ••• [登录]`（其中左侧刷新按钮 `↻` 与右侧溢出按钮 `•••` 常驻可见，`登录` 按钮仅在未登录时按需展示）。
2. **在 `•••`（`practice.more`）底部保留低调兜底项**：
   - 在 `•••` 溢出菜单底部独立分组（`practice.captureGroup`，与上方分组以 8pt 间距分隔，遵循 M4 无分隔线规范）保留单项「重新抓取当前页」（抓取进行中禁用），继续复用 `triggerCapture()` 与 `captureCurrentPage()`。该入口仅面向未正式提交的作文草稿页（`/write/answer`）、边界重抓与 `SOP 5` 适配器样本采集，日常不占用主工具栏视觉焦点。
3. **保留 ADR-0004 方案 A 的 `CaptureSheetView` 确认流程，并彻底移除面向用户的「补抓原文」/ 引导补全与缺图提示 UI**：
   - 自动抓取命中结构化 `.objectiveTest` 或 `.writing` 后，继续弹出 `CaptureSheetView`，保留交卷后记忆最新鲜时勾选听力/阅读「蒙对」（`is_guessed`）与校对套题标题的确认窗口。
   - 移除 `复盘` 顶部工具栏「补抓 / 补抓原文」下拉菜单（`ReviewBackfillTriggerLabel`）、`刷题` 顶部引导补抓状态条（`PracticeBackfillStatusBar`）、题组内「题目配图未缓存，可通过右上角「补抓原文」补全」提示（`missingDiagramHintView`）及应用层引导补抓队列状态，避免在界面上暴露低层数据完整性概念；配图与原文补全统一收敛为后台无感机制（重访结果页自动升级 + 本地缓存路径回退）。
   - [ADR-0002](0002-dual-layer-passive-js-capture-snapshot-fallback.md) 的 Layer 2 原始快照兜底（`raw_captures`）能力继续保留，但收敛为仅在自动抓取失败恢复条或 `••• -> 重新抓取当前页` 中显式触发，平时不再向用户暴露未识别页面的快照噪点。

### 2.2 自动抓取链路五项加固

1. **仅错误态呈现的恢复条（Error-only Recovery Bar）与诊断快照**：
   - 在 [KoolearnCaptureBridge.js](../../app/Sources/Web/KoolearnCaptureBridge.js) 中，仅当处于真实结果页、解析页或写作提交路由，且满足 3 次 `incomplete` 退避耗尽（`incomplete_exhausted`）或 10 秒 `ResultDomObserver` 超时仍无已接受入库（`dom_observer_timeout`）时，通过 `ieltsWorkbenchAutoCapture` 通道发送单次去重的失败事件 `{ event: "autoCaptureFailed", reason, url, pageKind, fingerprint, retries }`；目录页、登录页、答题页、`/end` 与模考汇总页严禁发送。
   - `window.__ieltsWorkbenchBridge` 新增 `retryAutoCapture()`（保留既有 `resetFingerprint(fp)`），清除当前路由/指纹的重试计数、已派发等级、快照哈希与失败标记并立即重跑自动抓取。
   - [KoolearnWebView.swift](../../app/Sources/Web/KoolearnWebView.swift) 解析 `autoCaptureFailed` 并回调 `onAutoCaptureFailed`；[PracticeStudioView.swift](../../app/Sources/Views/Practice/PracticeStudioView.swift) 展示无着色轻提示条 `PracticeCaptureRecoveryBar`（页面跳转、显式刷新或自动抓取成功后自动收起），提供「重试」（调用 `retryAutoCapture()`）、「保存诊断快照」（将 `.snapshot` 直接写入本地 `raw_captures` 供 Antigravity `SOP 1` / `SOP 5` 处理；若重抓成功恢复为结构化结果则直接弹出 `CaptureSheetView`）与关闭操作。
2. **显式刷新解除会话忽略锁与高完整度升级放行**：
   - 将 `PracticeAutoCaptureSession` 中的忽略状态由纯指纹集合升级为 `dismissedRichnessByFingerprint`（记录忽略时的 `tier` 与 `detailScore`）：用户取消一次不完整的 Tier 1/2 预览后，不会拦截同一指纹后续到达的严格更丰富 Tier 2/3 自动升级。
   - 用户触发显式刷新（`⌘R` 或工具栏 `↻`）时清空会话忽略记录与错误恢复条，确保刷新页面即可重新获得完整的自动抓取机会。
3. **按指纹隔离 Swift 异步解析与 `didFinish` 晚注入自愈**：
   - 在 [KoolearnWebView.swift](../../app/Sources/Web/KoolearnWebView.swift) 中，将单任务 `activeAutoCaptureParseTask` 替换为按指纹隔离的 `activeAutoCaptureParseTasks: [String: Task<Void, Never>]`，避免新指纹到达时误取消前一个指纹的在途解析；若同一指纹被新任务覆盖或在送达前取消，及时向 JS 回传 `incomplete` NACK，防止 JS 端 `dispatchedTierByFp` 长期锁死。
   - 在 `handleNavigationFinished(in:)` 中检查受支持的新东方页面是否已挂载 `window.__ieltsWorkbenchBridge.__installed`，若 `.atDocumentStart` 注入缺失则自动晚注入桥接脚本。
4. **写作修订重提、模考双任务指纹隔离与多 Part 懒加载合并**：
   - 在 [KoolearnCaptureBridge.js](../../app/Sources/Web/KoolearnCaptureBridge.js) 中，对模考写作 Task 1 与 Task 2 按 `taskType` / `questionId` 隔离指纹，防止共用 URL `test` / `testResultId` 时互相覆盖；对 `saveUserNote(status === 1)` 正式提交纳入规范化作文正文哈希，允许未批改作文修改重提后再次触发自动抓取。
   - 在多 Part 模考听力/阅读解析页中，将已加载 Part 数与题目数纳入完整度与快照哈希判定，用户切换懒加载标签页加载 Parts 2–4 时可发出升级抓取；同时在 [KoolearnCaptureParser.swift](../../app/Sources/Web/KoolearnCaptureParser.swift) 的 `resolveKoolearnQuestionRoot` 中对分 Part 返回的多条 `getQuestionByCode` 子节点做去重合并，保持单根解析兼容。
5. **跨重启无感丰富度/媒体自动升级与本地配图缓存回退**：
   - 在 [DatabaseManager.swift](../../app/Sources/Data/DatabaseManager.swift) 新增 `PersistedCaptureRichness` 与 `fetchPersistedCaptureRichness(forFingerprint:)`，使用与前端一致的 `tier` / `detailScore` 公式，同时返回写作规范化正文与 `hasUncachedMedia`（覆盖未缓存本地音频、题组未缓存远程图表 `imageUrls` 以及写作 Task 1 主图与附图）。
   - `PracticeAutoCaptureCoordinator` 改用 `fetchPersistedCaptureRichness` 执行持久化去重：无需用户手动触发「补抓原文」，用户任意重访结果页或跨 App 重启后，若新抓取数据严格更丰富、库内仍含未缓存媒体、或写作正文存在修订，系统自动无感升级并补全本地资料。
   - 在 [ReviewHelpers.swift](../../app/Sources/Views/Review/ReviewHelpers.swift) 的 `resolveGroupImagePaths` 中保留 `AttachmentStore.cachedRelativePath(forRemoteURL:)` 本地缓存回退，只要对应远程配图已落盘即可直接无感渲染；同时保留 [DatabaseManager.swift](../../app/Sources/Data/DatabaseManager.swift) 中逐 Part 内容块、听力离线音频与未缓存题组图表的完整性校验（`fetchMaterialBackfillSummaryUnlocked` / `fetchLogsNeedingMaterialBackfill`）供 CLI 诊断与无感升级判定使用。

### 备选方案权衡

- **同时删除 `CaptureSheetView` 改为纯后台静默入库（方案 A）**：会取消交卷后即时勾选听力/阅读「蒙对」（`is_guessed`）与修正套题名的确认点，并波及侧边栏待确认提示；现阶段保留确认弹窗，优先消除冗余主按钮、手动补抓 UI 与自动抓取盲区。
- **按页面路由动态显隐工具栏「抓取」按钮（方案 C）**：在结果页上自动抓取本就会在 800ms 内触发，按钮动态出现既冗余又造成工具栏抖动；当站点改版导致路由判定失效时，上下文按钮也会一并消失，恰在最需要人工兜底时失效，故放弃。
- **彻底不留 `•••` 菜单项**：未正式提交的作文草稿页（`/write/answer`）与 `SOP 5` 主动采样本仍需极低频率的手工入口；收进 `•••` 底部既保持主工具栏简洁，又避免把用户锁在边界场景外。

## 3. 影响与后果 (Consequences)

- **与既有 ADR 的演进关系**：
  - **修订 [ADR-0002](0002-dual-layer-passive-js-capture-snapshot-fallback.md)**：取消工具栏蓝色主「抓取」按钮作为主要触发口，保留双层被动采集与 `raw_captures` 零丢数机制；原始快照转为仅通过失败恢复条或 `••• -> 重新抓取当前页` 写入，并由 Antigravity `SOP 1` 与 `SOP 5` 通过 SQLite 直接读取与流转，App 内不再保留独立 `复盘 · 快照` 分段。
  - **修订 [ADR-0004](0004-unified-study-clips-and-event-driven-capture.md)**：移除第 2.3 节保留的工具栏蓝色主抓取按钮，完整延续其双事件驱动、0 轮询及方案 A `CaptureSheetView` 确认流程，同时补齐静默失败反馈、会话忽略解锁、并发解析隔离、多任务写作与多 Part 模考合并以及跨重启媒体补全。
- **收益**：
  - `刷题` 工具栏回归原生浏览器控件语义，消除「何时该点抓取」的学习成本与非结果页误存快照噪点。
  - 自动抓取在失败、误取消、多 Part 懒加载、双任务写作、作文重提与媒体下载失败等场景下均具备明确自愈或恢复闭环。
- **代价与演进边界**：
  - 诊断快照不在 App `复盘` 页展示，排查与适配器校准统一按 [agy-workflow.md](../runbooks/agy-workflow.md) 的 `SOP 1`、`SOP 5` 及只读 SQL 开展。
  - 若新东方站点再次重构接口或路由，用户可通过失败恢复条「保存诊断快照」或 `••• -> 重新抓取当前页` 留存样本，在 `app/Sources/Web/` 单层完成适配更新。
