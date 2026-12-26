# IELTS Workbench

`IELTS Workbench` 是一款本地优先（local-first）的原生 macOS 雅思备考工作台，采用 `SwiftUI + WKWebView + 本地 SQLite` 单一数据源架构。应用本身不内置任何付费大模型 API 密钥，也不会在后台拉起 CLI 或访问外部 AI 服务；需要深度错因诊断、作文精批、口语复盘或词句补释时，由用户手动打开本地 AI Coding Agent（如 Antigravity、Claude Code、Codex）直接读写本地 SQLite 数据库完成协作。

## 核心特性

### 1. 四页极简工作区

应用侧边栏固定为 `总览`、`刷题`、`复盘`、`词句` 四个主视图（底部常驻 `设置` 入口），所有个人练习记录、原始作答、本地音频与词句均保存在本机 SQLite 与附件目录中。

- **总览**：集中展示听、读、写、说四科近期均分与阶段目标进度（目标分可在数据库 `settings` 表中按需配置）。点击顶部四科指标即可原地切换左下纯展示诊断双图（听力/阅读错因分布与 Part/Passage 正确率，写作/口语四项小分与题型/近期均分）；右侧为直接由本地 SQLite 程序化计算的备考闭环栏（`已刷题 → 待复盘 → 词句巩固`），汇总四科完整套题量、按套聚合的待验收/待批改/待补题队列与今日待巩固词句进度，点击对应条目即可直达 `刷题`、目标 `复盘` 记录或 `词句` 页。
- **刷题**：内置原生 `WKWebView`，聚合新东方在线雅思（`ielts.koolearn.com` / `liuxue.koolearn.com`）的 `雅思真题`、`雅思模考` 与 `雅思真经` 三个互补入口。提供可一键关闭的纯净去广告模式，屏蔽推广横幅、站内查词弹窗与云端星标收藏按钮，保留原生登录态、音频播放与页面交互。
- **复盘**：按 `听力 / 阅读 / 写作 / 口语` 四个分段组织全部历史练习。
  - **听力与阅读**：左侧展示本地缓存的原文或听力脚本与音频播放器，右侧展示逐题作答差异、错因分类、证据句定位高亮与同义替换对照。
  - **写作**：采用单页双纸布局，左纸面呈现行内微纠错与点句展开的 `Band 7+` 升档建议，右纸面呈现四段示范重构、四项评分诊断与下次提分规矩。
  - **口语**：只读双轨对照视图，左侧播放题目录音与个人回答录音并展示逐字转译与行内纠错，右侧展示示范回答、表达升档与整场诊断。
- **词句**：在刷题页与复盘页任意划选英文文本，即可调用 macOS 本机离线词典 Look Up 查词，或按 `⌘S` 秒存至本地同源 `study_clips` 表。单词、短语、分句与整句统一保存完整原句与选区高亮，不拆分为两套表，不上传云端，内置四科来源树、个人备注与轻量三关阶梯巩固模式。

### 2. 事件驱动自动抓取与零轮询

- 正常浏览目录、答题与写作草稿保存期间全程零轮询；仅在交卷、正式提交作文、录制口语或进入结果解析路由时，由注入的本地被动桥接脚本汇总当前会话的同域响应与页面结构。
- 通过稳定指纹去重防止旧卷回看重复打扰；解析成功后弹出确认页，方便用户在记忆最新鲜时勾选听力/阅读「蒙对」（`is_guessed`）标记并核对套题名。
- 自动抓取重试耗尽时仅在结果页显示错误恢复条，支持点击重试或保存本地诊断快照至 `raw_captures`；工具栏右上角 `•••` 菜单底部保留「重新抓取当前页」兜底入口。

## 快速开始

### 环境要求

- macOS 14.0+（Sonoma 及以上）
- Swift 5.9+ 与 Xcode Command Line Tools
- Python 3.11+ 与 [uv](https://docs.astral.sh/uv/)（用于数据库初始化与黑盒测试）
- Node.js（用于运行 `KoolearnCaptureBridge.js` 采集桥黑盒测试）

### 1. 克隆仓库并初始化本地数据库

```bash
git clone https://github.com/nanzhi84/IELTSWorkbench.git
cd IELTSWorkbench
python3 scripts/init_db.py
```

`scripts/init_db.py` 保持幂等，可安全重复执行。数据库路径解析规则如下（均支持 `~` 展开）：

- **`scripts/init_db.py`**：若设置了 `IELTS_DB_PATH` 则使用该路径，否则默认初始化 `<repo-root>/data/ielts.db`。
- **`IELTSWorkbench.app` 与 `ielts-cli`**：按顺序解析 `IELTS_DB_PATH` 环境变量、当前工作目录下的 `data/ielts.db`（在 `app/` 下运行时自动向上查找 `../data/ielts.db`）、相对于 `.app` Bundle 的 `../data/ielts.db` 或 `../../data/ielts.db`（例如从 `dist/IELTSWorkbench.app` 启动时直接命中 `<repo-root>/data/ielts.db`）；若以上均不存在（例如将应用拖入 `/Applications` 独立运行），自动回退至 `~/Library/Application Support/IELTSWorkbench/ielts.db` 并在首次打开时创建父目录。

### 2. 打包独立 macOS 应用

```bash
bash app/scripts/build_app.sh
```

脚本会以 Release 模式构建并打包至 `dist/IELTSWorkbench.app`，自动校验资源包与字体完整性、生成应用图标并执行 ad-hoc 签名。默认 Bundle Identifier 为 `io.github.nanzhi84.IELTSWorkbench`，可通过环境变量覆盖：

```bash
BUNDLE_ID=com.example.IELTSWorkbench bash app/scripts/build_app.sh
```

构建完成后可直接运行：

```bash
open dist/IELTSWorkbench.app
```

### 3. 编译核心引擎并运行 Swift 单元测试与黑盒测试

```bash
swift build --package-path app -Xswiftc -warnings-as-errors
swift test --package-path app -Xswiftc -warnings-as-errors
uv run --frozen pytest tests/ -v
```

如果本机安装了 Universal Harness CLI，还可选运行仓库结构、文档链接与架构分层自检：

```bash
harness watch --timeout 30s -- harness doctor
```

详细建库、测试与排障步骤见 [docs/runbooks/build-and-verify.md](docs/runbooks/build-and-verify.md)。

## 本地 AI Agent 协作工作流

应用本身保持 100% 离线被动运行，所有智能分析均通过共享本地 SQLite 契约完成。在仓库目录下手动打开你使用的本地 AI Coding Agent（如 Antigravity、Claude Code、Codex），让 Agent 阅读 [docs/runbooks/agy-workflow.md](docs/runbooks/agy-workflow.md) 并按对应 SOP 读写本地数据库（默认 `data/ielts.db`，或 `IELTS_DB_PATH` 指定路径）：

| 常见场景 | 对应 SOP | 说明 |
|---|---|---|
| 听力与阅读深度错因归因 | SOP 1 | 逐题写入 `agy_error_type`、`agy_diagnosis` 与逐字对齐的 `evidence_anchor_json` |
| 机考作文四项评分与逐句精修 | SOP 2 | 按官方四维标准评分，生成结构化 `review_json`、行内纠错与四段示范重构 |
| 口语录音复盘或语音全真模考 | SOP 3 | 听原音逐字转译、输出行内纠错与单题示范，或开展 Part 1–3 模考落库 |
| 站点改版快照校准 | SOP 5 | 基于本地 `raw_captures` 诊断快照补齐黑盒测试并更新 `app/Sources/Web/` 适配器 |
| 词句语境补释、标权与输出练习 | SOP 6 / SOP 7 | 补全 `study_clips.meaning` 与备考权重（不覆盖用户 `note`），或围绕未掌握词句开展改写与口语练习 |

Agent 完成 SQLite 事务提交后，切回 `IELTSWorkbench.app` 前台窗口即可自动重读刷新。

## 架构与文档索引

项目在 `app/Sources/` 内严格划分单向依赖层次（由 `.agents/harness.json` 静态门禁约束）：

- `app/Sources/Data/`：本地 SQLite 引擎、Schema 模型、官方 40 题算分与进位、听力错因初筛、词句巩固状态机与可观测性（严禁依赖 Web/UI 及任何站点域名或 DOM 选择器）。
- `app/Sources/Web/`：`WKWebView` 封装、广告与弹窗可逆净化规则、`KoolearnCaptureBridge.js` 被动采集桥与本地媒体缓存。
- `app/Sources/Views/`：SwiftUI 四页工作区与原生设计系统组件。
- `app/Sources/App/`：应用入口与窗口协调器。
- `app/Sources/CoreCLI/`：纯本地零网络命令行工具 `ielts-cli`，供自动化黑盒测试与 Agent 校验调用。

延伸阅读：

- **开发规范、验证命令与领域红线**：[AGENTS.md](AGENTS.md)
- **架构决策记录（ADR）**：
  - [ADR-0001 原生 SwiftUI + WKWebView 与本地 SSOT SQLite](docs/adr/0001-native-swiftui-wkwebview-local-sqlite.md)
  - [ADR-0002 双层被动 JS 采集与原始快照兜底](docs/adr/0002-dual-layer-passive-js-capture-snapshot-fallback.md)
  - [ADR-0003 基于黑盒核心 CLI 的跨语言自动化验收架构](docs/adr/0003-black-box-core-cli-verification.md)
  - [ADR-0004 同源词句语境沉淀、总览四科联动与事件驱动自动抓取](docs/adr/0004-unified-study-clips-and-event-driven-capture.md)
  - [ADR-0005 移除工具栏主抓取按钮与自动抓取加固](docs/adr/0005-remove-toolbar-capture-button-and-harden-auto-capture.md)
- **操作手册（Runbooks）**：[AI Agent 人工联动 SOP](docs/runbooks/agy-workflow.md) · [建库、编译与验收 SOP](docs/runbooks/build-and-verify.md)
- **规范与参考索引**：[UI 设计系统规范](docs/standards/ui-design-system.md) · [docs/reference/INDEX.md](docs/reference/INDEX.md)

## 法律声明与免责声明 / Legal & Disclaimer

- **非官方独立项目与商标声明**：本项目为独立的非官方开源学习辅助工具。`IELTS` 是 British Council、IDP Education 与 Cambridge University Press & Assessment 的注册商标；本项目与上述机构以及任何第三方在线题库平台（包括新东方在线）均无隶属、赞助或背书关系。
  - *Independent, unofficial open-source study tool. `IELTS` is a registered trademark of British Council, IDP Education, and Cambridge University Press & Assessment. This project is not affiliated with, sponsored by, or endorsed by any of those organizations or any third-party test-prep platform.*
- **零版权题库与零爬虫声明**：本仓库不包含任何受版权保护的雅思真题题库、阅读文章、试卷内容或音频文件，也不包含任何自动化爬虫、批量抓取或绕过登录与验证机制的代码。客户端仅提供本地 `WKWebView` 浏览器容器，在用户自行登录的合法会话中被动记录其本人提交的练习结果与学习笔记至本机私有 SQLite 数据库。用户在使用第三方学习网站时，应自行遵守对应站点的服务条款与版权规定。
  - *This repository ships no copyrighted IELTS test banks, reading passages, question papers, or audio recordings, and performs no automated crawling, scraping, or authentication bypass. It provides a local browser wrapper that passively records the user's own practice submissions from their authenticated session into a local private SQLite database. Users are responsible for complying with the terms of service of any website they access.*

## 许可证

本项目代码采用 [MIT License](LICENSE) 开源；随应用打包的 Geist 字体遵循其原始 SIL Open Font License（见 [app/Sources/Views/Resources/Fonts/OFL.txt](app/Sources/Views/Resources/Fonts/OFL.txt)）。
