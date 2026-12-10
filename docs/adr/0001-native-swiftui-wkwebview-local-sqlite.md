# ADR-0001: Native SwiftUI + WKWebView 与零 API 本地 SSOT SQLite 架构

- **状态 (Status)**：Accepted
- **日期 (Date)**：2026-12-03

## 1. 背景与上下文 (Context)

IELTS Workbench 是面向个人备考的本地原生 macOS 雅思工作台（两阶段目标分在 `settings` 表中按需配置，默认阶段一 `6.5 / 单项 >= 6.0`、阶段二 `7.0 / 单项 >= 6.5`），唯一外站题源为新东方在线雅思（`https://ielts.koolearn.com`）。系统需要同时满足四项硬约束（见 [AGENTS.md](../../AGENTS.md)）：

1. 日常刷题打开即用，保留新东方登录 Cookie、音频播放、网页划线与 macOS 查词体验。
2. 客户端严禁拉起 `agy -p`、任何后台 CLI 子进程或调用付费大模型 API，所有深度诊断、作文批改、语音口语模考与计划更新必须由用户手动打开 Antigravity 发起。
3. App 与 Antigravity 会话共享同一份全科目细粒度数据（逐题明细、作文原文、口语逐轮问答转译），且个人备考数据留存本地不入 Git。
4. 侧边栏限定 `总览`、`刷题`、`复盘`（`听力 / 阅读 / 作文 / 口语 / 快照` 5 分段）三个主导航，避免派生页面与重复快录入口。

## 2. 决策方案 (Decision)

1. **客户端技术栈**：采用原生 `Swift` + `SwiftUI` + `Swift Charts` + `WKWebView`（SwiftPM 构建，打包为独立可固定到 Dock 的 `dist/IELTSWorkbench.app`，面向 macOS 14+ arm64）。
   - `WKWebView` 共享 `WKWebsiteDataStore.default()` 持久化新东方登录态，原生支持音频播放、三指轻点查词（Look Up）与页面缩放。
   - 界面全面采用 macOS 动态语义色与系统排版层级，避免内嵌 Web 容器或第三方 UI 框架的割裂感。
2. **单一本地数据源（SSOT）**：直接使用系统内置 `libsqlite3`，无第三方 ORM 或重依赖。
   - 默认优先解析仓库目录内的 `<repo-root>/data/ielts.db`（支持通过 `IELTS_DB_PATH` 环境变量覆盖；当独立 `.app` 未位于仓库目录树内运行时，例如移入 `/Applications`，自动回退至 `~/Library/Application Support/IELTSWorkbench/ielts.db`），确保客户端与本地 AI Agent 读写同一份私有数据库。
   - 强制启用 `PRAGMA journal_mode = WAL;`、`PRAGMA busy_timeout = 5000;` 与 `PRAGMA foreign_keys = ON;`，以 9 张规范化表保存原始细粒度明细，不建派生的 `mistakes` 冗余表。
   - App 监听 `NSApplication.didBecomeActiveNotification` 与数据库变更，在用户从 Antigravity 切回前台时自动重读刷新。
3. **零 API / 零后台 CLI 边界**：客户端保持纯本地被动行为，只负责网页承载、去广告净化、数据抓取落库与本地图表渲染；智能交互与写库协议统一沉淀于 [agy-workflow.md](../runbooks/agy-workflow.md)。

### 备选方案权衡

- **Electron / Tauri + 本地 Web 服务**：增加常驻内存开销与本地服务进程管理，缺少原生 Look Up 查词、磨砂侧边栏与系统动态语义色适配，故放弃。
- **App 内置大模型 API 或自动执行 `agy -p`**：引入密钥管理、调用费用失控与后台子进程耦合风险，违背人工触发智能复盘的产品边界，故明确禁止。
- **云端同步数据库或独立派生错题表**：带来双写一致性问题与同步复杂度；本地单库 WAL 配合明细表实时 SQL 聚合即可覆盖全部统计视角。

## 3. 影响与后果 (Consequences)

- **收益**：零外部重依赖、启动迅速、个人备考数据完全本地隔离（由 `.gitignore` 阻止入库）；App 与 Antigravity 通过共享 SQLite 契约解耦，行为清晰可审计。
- **代价与演进边界**：仅支持 macOS 14+ (arm64)，不支持跨平台与云同步；App 内无法一键唤起 AI 分析，需用户主动切至 Antigravity 输入指令或开启语音；未来所有数据模型演进以 `scripts/init_db.py` 为单一权威建表入口并保持幂等升级。
