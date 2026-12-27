# ADR-0003: 基于黑盒核心 CLI 的跨语言自动化验收架构

- **状态 (Status)**：Accepted (Amended 2026-12-12)
- **日期 (Date)**：2026-12-03（修订：2026-12-12）

## 1. 背景与上下文 (Context)

IELTS Workbench 包含三类生产代码：Python 数据库初始化脚本（`scripts/init_db.py`）、Swift 核心引擎（40 题换算、0.25/0.75 官方进位、听力错因自动初筛与抓取载荷解析）以及注入 `WKWebView` 的浏览器端采集脚本（`app/Sources/Web/KoolearnCaptureBridge.js`）。

按照 [AGENTS.md](../../AGENTS.md) 的 TDD 与高价值黑盒测试纪律，测试须由独立子代理先于实现编写，禁止 Mock 业务逻辑或针对内部私有符号编写脆弱断言。如果用 Python 重新实现一套算分或分类逻辑做测试，会与真实 Swift 生产代码脱节；如果完全依赖 GUI 自动化（XCUITest），则受窗口焦点与渲染时序影响且无法与数据库、JS 桥测试收口到统一命令。

## 2. 决策方案 (Decision)

在 `app/Package.swift` 中独立声明纯本地、零网络的命令行可执行目标 `ielts-cli`（编译产物 `app/.build/debug/ielts-cli`），直接链接并调用 `app/Sources/Data/` 与 `app/Sources/Web/` 的生产解析与计算模块，通过标准输入输出（stdin/stdout JSON）暴露确定性黑盒契约：

1. `ielts-cli band`：接收 `{"skill", "raw_score"}`，输出官方 Academic Listening / Reading 40 题换算后的 `{"band_score"}`；非法科目或越界分数返回非零退出码。
2. `ielts-cli overall`、`ielts-cli skill-band` 与 `ielts-cli dashboard-overall`：验证总分官方 `0.25 -> .5`、`0.75 -> +1.0` 向上进位逻辑、写作/口语单科四维均值向下截断至 0.5 档（`0.25 -> .0`、`0.75 -> .5`）逻辑，以及总览页“总分按同一规范套题配对完整四科并取最近最多 3 套先折算再均分进位、无完整四科套题时返回 `null`，四科单项各自取最近最多 3 次正式成绩统一按 0.5 档滚动进位”行为。
3. `ielts-cli classify-listening`：接收 40 题作答数组，输出每题 `auto_error_type`（覆盖 `lost_track`、`missed_blank`、`spelling_form`、`distractor_trap`、`guessed_lucky`、`needs_review` 与正确未蒙对空串）。
4. `ielts-cli parse-capture`：接收抓取载荷 JSON，输出听/读/写 `structured` 解析结果或无法识别时的 `snapshot`（`status = "pending"`）兜底结果。

配套地，`tests/` 目录的 4 个领域测试文件使用 `pytest` 统一驱动真实黑盒执行（全部子进程调用均带显式 `timeout`）：

- `tests/test_database_schema.py`：子进程运行 `scripts/init_db.py`（通过 `IELTS_DB_PATH` 隔离临时库），验证 9 张表、索引、幂等性、`CHECK` 约束、外键级联/置空与 WAL 读写并发。
- `tests/test_band_calculator.py`、`tests/test_error_classifier.py`：直接调用编译后的 `app/.build/debug/ielts-cli` 验证真实 Swift 生产计算逻辑。
- `tests/test_koolearn_capture.py`：同时在 Node.js 轻量浏览器宿主环境中直接求值真实 `KoolearnCaptureBridge.js`，并调用 `ielts-cli parse-capture` 验证完整抓取与兜底链路。

### 备选方案权衡

- **纯 XCTest 单元测试**：与 Python 数据库契约测试及 Node.js 脚本测试割裂，需要两套独立测试执行与报告体系。
- **仅在 Python 测试中复写 Swift 规则**：不执行 Swift 生产代码，无法拦截 Swift 端实现偏差。
- **全量 GUI 端到端测试**：执行慢、易受桌面状态干扰，适合人工视觉抽检而不适合高频回归门禁。

## 3. 影响与后果 (Consequences)

- **收益**：单条 `pytest tests/`（配合 `harness run`）即可对 Python Schema、Swift 生产核心与 JS 采集桥做零 Mock 黑盒回归验证；具体执行步骤见 [build-and-verify.md](../runbooks/build-and-verify.md)。
- **代价与演进边界**：`app/Package.swift` 必须将核心领域代码与 SwiftUI 视图层解耦，使 App 与 `ielts-cli` 共享同一套实现；`ielts-cli` 仅用于开发与验证，不向最终用户暴露界面入口，且同样受零网络、零外部 API 红线约束。

## 4. 演进修订 (Amendment — 2026-12-12)

### 修订背景

随着应用演进至 Schema v13.0，原单轨 `pytest` + 临时 `swiftc` 探针暴露出两项结构性瓶颈：

1. **应用层运行时状态机难以黑盒直测**：`WorkbenchController`、Tab 生命周期协调、内存回收触发与 `LocalAudioPlaybackEngine` 等 SwiftUI/AppKit 运行时核心目前直接编译在可执行目标 `IELTSWorkbench` 内，无法被 `ielts-cli` 或测试目标直接 `import`，导致部分回归只能依赖源码静态正则或高成本临时编译脚本。
2. **高频冷编译开销逼近门禁上限**：数十个跨文件测试通过 `tests/conftest.py` 反复调用冷 `swiftc` 编译独立探针，使全量 `pytest` 耗时逼近 120s 验证门禁。

### 修订决策

经项目维护者确认，将验证架构演进为**双轨互补验收架构**，同时保留既有零 Mock 与零网络/零外部付费 API 红线：

1. **保留并加速跨语言黑盒验收主干（`ielts-cli` + `pytest` + Node.js）**：
   - 继续以 `ielts-cli`、`scripts/init_db.py` 与 Node.js 采集桥测试覆盖 Python Schema、Swift 核心数据/解析引擎与浏览器端 `KoolearnCaptureBridge.js` 的跨语言端到端黑盒契约。
   - 在 `tests/conftest.py` 的 `compile_and_run_swift()` 中引入确定性内容哈希二进制缓存（缓存目录位于 `.gitignore` 忽略的 `app/.build/pytest-swift-cache/`，按 Swift 工具链版本、模块级源码与包清单哈希、编译/链接参数与探针源码哈希键控并原子重命名），消除重复冷编译开销。
2. **拆分 `IELTSAppCore` 库目标并引入原生 SwiftPM `.testTarget`（`app/Tests/`）**：
   - 在 `app/Package.swift` 中将应用层核心控制器与本地运行时引擎（包括 `WorkbenchController`、`LocalAudioPlaybackEngine` 及生命周期/媒体状态协调逻辑）从可执行入口 `IELTSWorkbench` 抽离为可导入库目标 `IELTSAppCore`；可执行入口保持极薄包装。
   - 引入原生 SwiftPM `.testTarget`（存放于 `app/Tests/`），通过 `swift test --package-path app` 直接执行针对 `IELTSAppCore` / `IELTSData` / `IELTSWeb` 的 Swift 原生单元测试与异步状态机测试，不再用临时内联字符串绕道测试 Swift 原生类型。

### 修订后果

- **互补分工**：跨语言契约、SQLite Python/Swift 一致性与 JS 采集桥回归继续由 `uv run --with pytest python -m pytest tests/ -v` 守门；Swift 应用控制器、本地音频播放器与内存/生命周期状态机回归由 `swift test --package-path app` 守门，二者共同纳入 [build-and-verify.md](../runbooks/build-and-verify.md) 标准验收流程。
- **纪律不变**：新增的 `app/Tests/` 同样严格遵循零 Mock 业务逻辑、零后台 AI/CLI、零外部付费 API 及零修改线上 `data/ielts.db` 红线。
