# ADR-0002: 双层被动 JS 采集与原始快照兜底架构

- **状态 (Status)**：Accepted
- **日期 (Date)**：2026-12-03

## 1. 背景与上下文 (Context)

新东方在线雅思（`https://ielts.koolearn.com`）采用单页应用（SPA）渲染模考与解析结果。听力原文、逐题题干、个人作答与标准答案常折叠在不同 Tab 中，未展开时不会完整出现在可见 DOM 内；同时前端样式与接口字段可能随站点升级调整。另一方面，[AGENTS.md](../../AGENTS.md) 明确禁止编写非授权批量爬虫或绕过站点登录与验证码。

系统需要在合规前提下完成两项任务：刷题时屏蔽广告与营销浮窗且不误伤登录/音频，交卷后一键将逐题明细或作文完整落盘 SQLite，并在站点改版时做到数据零丢失。

## 2. 决策方案 (Decision)

采用注入式双层被动采集与可逆纯净模式，全部站点适配逻辑严格收敛于 `app/Sources/Web/`（受 `.agents/harness.json` 中 `AST001` 与 `AST002` 门禁约束）：

1. **被动同域 JSON 环形缓存（`KoolearnCaptureBridge.js`）**：
   - 在 `WKWebView` 的 `.atDocumentStart` 阶段注入纯本地脚本，仅旁路记录页面自身发起的同域 `fetch` / `XMLHttpRequest` 响应。
   - 仅保留 URL 或响应体包含题目、报告、解析、试卷关键词的 JSON 响应，内存环形队列上限 15 条，绝不主动发起额外网络请求。
2. **第一层：结构化精确适配器**：
   - 用户点击工具栏「抓取」后，调用 `window.__ieltsWorkbenchBridge.capture()` 汇总同域 JSON 缓存与当前页面 DOM。
   - 听/读结果页提取套题名、科目、对题数与逐题列表（`q_num`、`part`、`question_type`、`question_text`、`user_answer`、`correct_answer`、`is_correct`、`transcript_excerpt`），由 `app/Sources/Data/` 完成 Band 分换算与听力错因规则初筛（`ErrorClassifier`），在「抓取确认 Sheet」支持勾选 `is_guessed` 后以单事务写入 `practice_logs` 与 `question_items`。
   - 机考写作页提取 `task_type`、题干、图表地址、作文正文、字数与用时，确认后写入 `writing_submissions`（`status = 'submitted'`）。
3. **第二层：原始快照兜底（永不丢数）**：
   - 若页面未命中精确字段映射或站点结构变化，自动降级为快照模式，将可见页面结构与同域 JSON 片段打包写入 `raw_captures`（`status = 'pending'`），在 `复盘 · 快照` 标注待解析橙点。
   - 用户随后在 Antigravity 手动发起解析与校准（见 [agy-workflow.md](../runbooks/agy-workflow.md)），既完成当次入库，又可依据真实样本迭代更新适配器。
4. **可逆纯净考试模式**：
   - `WKContentRuleListStore` 仅拦截第三方广告联盟、埋点统计与在线客服弹窗域，显式放行 `koolearn.com` / `xdf.cn` 自身的登录鉴权、题库接口、图片与音频流。
   - `WKUserScript` 通过可切换的根样式类隐藏推广横幅、扫码浮窗与客服气泡，并由工具栏「纯净」开关一键秒关，防止验证码或登录弹窗被误伤。

### 备选方案权衡

- **纯 DOM 抓取**：SPA 折叠 Tab 导致未展开的听力原文与解析缺失，且对 CSS 类名变动过于敏感。
- **独立 Python 爬虫脚本抓站内接口**：需要复制维护登录态、易触发风控，且违背禁止非授权批量抓取的红线。
- **手工逐题录入**：40 题逐条填录成本过高，难以维持高频模考后的持续复盘。

## 3. 影响与后果 (Consequences)

- **收益**：零额外外站请求，无反爬与合规风险；结构化命中时 1 秒入库，改版失效时仍有 `raw_captures` 无损兜底；净化规则支持一键熔断回退。
- **代价与演进边界**：站点域名、DOM 选择器与接口字段键名严禁渗入 `app/Sources/Data/`；首次实测新东方页面时可能需要通过首份真实 `raw_captures` 样本执行一次适配器校准。
