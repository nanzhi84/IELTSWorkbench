# 本地建库、编译、验收与打包 SOP (Build & Verify)

本手册提供 IELTS Workbench 在本地 macOS 环境下的建库、构建、黑盒测试、应用打包与仓库治理自检命令。贡献者在维护仓库时推荐通过 `harness watch` 或 `harness run` 包裹执行（见 [AGENTS.md](../../AGENTS.md)）；若本地未安装 `harness` CLI，去掉命令前缀即可直接运行底层命令。

## 1. 环境前置要求

- **操作系统**：macOS 14.0+（Sonoma 及以上）
- **Swift 工具链**：Swift 5.9+ 与 Xcode Command Line Tools（提供 `swift` / `SwiftPM`、`SwiftUI`、`Swift Charts`、`WebKit` 与系统 `libsqlite3`）
- **Python 3 与 uv**：`python3` 与 `uv`（用于运行 `scripts/init_db.py` 与 `uv run --with pytest`）
- **Node.js**：用于执行 `KoolearnCaptureBridge.js` 黑盒测试（以及可选的 `harness` CLI）
- **可选：Universal Harness CLI**：将 `harness` 注册至 `PATH`，用于仓库结构、文档链接与分层静态检查

以下命令均在仓库根目录（`<repo-root>`）下执行。

---

## 2. 步骤 1：幂等初始化 SQLite 数据库

本地数据库路径解析顺序如下（均支持 `~` 展开）：

1. **`scripts/init_db.py`**：若设置了 `IELTS_DB_PATH` 环境变量则使用该路径，否则默认初始化 `<repo-root>/data/ielts.db`（基于脚本自身位置推算，不依赖固定仓库目录名）。
2. **App 与 `ielts-cli`（`DatabaseManager.resolveDatabasePath`）**：
   1. 优先读取环境变量 `IELTS_DB_PATH`；
   2. 检查当前工作目录下的 `data/ielts.db`（在 `app/` 子目录运行时自动检查 `../data/ielts.db`）；
   3. 检查相对于 `.app` Bundle 的 `../data/ielts.db` 或 `../../data/ielts.db`（例如从 `dist/IELTSWorkbench.app` 启动时自动命中 `<repo-root>/data/ielts.db`）；
   4. 若以上位置均不存在（例如将应用拖入 `/Applications` 独立运行），自动回退至 `~/Library/Application Support/IELTSWorkbench/ielts.db` 并在首次打开时创建父目录。

`data/*.db*`、`data/backups/` 与 `data/attachments/` 均已被 [.gitignore](../../.gitignore) 忽略。执行建表脚本 [scripts/init_db.py](../../scripts/init_db.py)：

```bash
python3 scripts/init_db.py
# 使用 harness 包裹：
# harness watch --timeout 30s -- python3 scripts/init_db.py
```

如需在不触碰正式库的情况下验证建表脚本，通过 `IELTS_DB_PATH` 指向临时路径：

```bash
IELTS_DB_PATH=/tmp/ielts-verify.db python3 scripts/init_db.py
# 使用 harness 包裹：
# harness watch --timeout 30s -- env IELTS_DB_PATH=/tmp/ielts-verify.db python3 scripts/init_db.py
```

**核对点**：
- 重复执行 `scripts/init_db.py` 保持无害幂等，不清空或覆盖已有行。
- 数据库启用 `WAL` 模式，表结构、迁移与索引以 [scripts/init_db.py](../../scripts/init_db.py) 与 [Models.swift](../../app/Sources/Data/Models.swift) 为单一事实源（当前 Schema v8.0）。

---

## 3. 步骤 2：构建 Swift 核心引擎与黑盒 CLI

编译 SwiftPM Debug 目标（声明于 [Package.swift](../../app/Package.swift)，包含主程序 `IELTSWorkbench` 与黑盒验收 CLI `ielts-cli`，设计详见 [ADR-0003](../adr/0003-black-box-core-cli-verification.md)）：

```bash
swift build --package-path app -Xswiftc -warnings-as-errors
# 使用 harness 包裹：
# harness watch --timeout 5m -- swift build --package-path app -Xswiftc -warnings-as-errors
```

**核对点**：
- 编译 0 警告、0 报错，`app/.build/debug/ielts-cli` 生成成功且可执行。
- 可用最小标准输入做冒烟核对（纯本地零网络）：

```bash
printf '{"skill":"listening","raw_score":30}' | app/.build/debug/ielts-cli band
```

---

## 4. 步骤 3：运行全量领域黑盒测试

执行全量 `pytest` 回归测试（零 Mock，直接驱动真实 Python 建表脚本、Swift `ielts-cli` 二进制与 Node.js 采集桥）：

```bash
uv run --with pytest python -m pytest tests/ -v
# 使用 harness 包裹（回执落盘至 artifacts/）：
# harness run verify-tests --timeout 2m -- uv run --with pytest python -m pytest tests/ -v
```

测试套件按领域组织在 `tests/` 目录，核心入口包括：
- [test_database_schema.py](../../tests/test_database_schema.py)：Schema v8.0 全表结构、索引、幂等迁移、`CHECK` 约束、外键 `CASCADE` / `SET NULL` 与 WAL 读写并发。
- [test_band_calculator.py](../../tests/test_band_calculator.py)：Academic Listening / Reading 40 题换算、官方 `0.25 -> .5` / `0.75 -> +1.0` 进位与总览近 3 次均值计算。
- [test_error_classifier.py](../../tests/test_error_classifier.py)：听力自动错因初筛全规则（`lost_track`、`missed_blank`、`spelling_form`、`distractor_trap`、`guessed_lucky`、`needs_review`）。
- [test_koolearn_capture.py](../../tests/test_koolearn_capture.py)：[KoolearnCaptureBridge.js](../../app/Sources/Web/KoolearnCaptureBridge.js) 同域被动缓存环形队列与 `ielts-cli parse-capture` 结构化解析及快照兜底。
- 其余专项套件覆盖事件驱动自动抓取与加固、作文与口语结构化复盘、同源 `study_clips` 巩固状态机、本地可观测性、性能基准及设计系统静态 Lint。

---

## 5. 步骤 4：打包独立 macOS 应用 (`dist/IELTSWorkbench.app`)

执行一键 Release 编译与 `.app` Bundle 打包脚本 [build_app.sh](../../app/scripts/build_app.sh)（默认 `--release`，也支持 `--debug`；Bundle Identifier 默认为 `io.github.nanzhi84.IELTSWorkbench`，可通过 `BUNDLE_ID` 环境变量覆盖）：

```bash
bash app/scripts/build_app.sh
# 自定义 Bundle ID 示例：
# BUNDLE_ID=com.example.IELTSWorkbench bash app/scripts/build_app.sh
# 使用 harness 包裹：
# harness run build-app --timeout 5m -- bash app/scripts/build_app.sh
```

**核对点**：
- 产物生成于 `dist/IELTSWorkbench.app`（`dist/` 已被 `.gitignore` 忽略）。
- 脚本自动完成以下校验：复制 `IELTSWorkbench_IELTSWeb.bundle` 与 `IELTSWorkbench_IELTSViews.bundle` 至 `Contents/Resources/` 并确认包含 `KoolearnCaptureBridge.js` 与 `Geist` 字体、生成 `AppIcon.icns`、写入 `Info.plist`（默认 `io.github.nanzhi84.IELTSWorkbench`，最低 macOS 14.0）、执行 ad-hoc 签名并通过 `codesign --verify --deep --strict`。
- 从非仓库目录启动位于 `dist/` 中的应用，验证 Bundle 相对路径仍能定位 `<repo-root>/data/ielts.db`：

```bash
APP_PATH="$PWD/dist/IELTSWorkbench.app"
(cd /tmp && open "$APP_PATH")
```

- 确认侧边栏包含 `总览`、`刷题`、`复盘`、`词句` 4 项，刷题页默认打开 `https://ielts.koolearn.com` 且「纯净」开关可一键切换。日常使用可直接打开 `dist/IELTSWorkbench.app`，或将其拖入 `/Applications`（此时自动读写 `~/Library/Application Support/IELTSWorkbench/ielts.db`，也可通过 `IELTS_DB_PATH` 指定共享库路径）。

---

## 6. 步骤 5：仓库治理门禁与工作区自检

如本机安装了 `harness` CLI，每次代码或文档变更后运行 `harness doctor` 确认 0 报错：

```bash
harness watch --timeout 30s -- harness doctor
```

检查项涵盖：
- 目录与文档生命周期：`CFG001`、`DIR001`、`GIT001`、`ADR001/002`、`REF001/002`、`LNK001/002`、`VOX001`、`SUP001`。
- 测试纪律：`TST001`–`TST004`（领域命名、禁 Mock、子进程显式超时）。
- 架构分层与红线门禁（由 [.agents/harness.json](../../.agents/harness.json) 声明）：`AST001`（`app/Sources/Data/` 禁止反向依赖 `Web` / `Views` / `App` / `CoreCLI`）与 `AST002`（禁止站点域名、DOM 选择器泄漏入 `Data`，禁止源码引入 `agy -p` 或外部大模型 API）。

最后核对 Git 状态，确保运行数据、编译产物与沙盒文件均未进入版本跟踪：

```bash
git status --short
```

确认输出中不包含 `data/ielts.db*`、`data/attachments/`、`data/backups/`、`app/.build/`、`dist/`、`work/`、`artifacts/`，且 `data/.gitkeep` 正常保留。

---

## 7. 常见问题排查

| 现象 | 排查与修复 |
|---|---|
| `sqlite3.OperationalError: database is locked` | 核对连接是否开启 `PRAGMA journal_mode = WAL;` 与 `PRAGMA busy_timeout = 5000;`，并确认没有残留未提交的交互式写事务。 |
| `pytest` 找不到 `app/.build/debug/ielts-cli` | 先执行步骤 2 `swift build --package-path app -Xswiftc -warnings-as-errors` 再重跑测试。 |
| `harness doctor` 报 `DIR001` | 检查是否在根目录放入未申报目录或临时文件；运行产物移至 `work/`、`artifacts/` 或 `dist/`。 |
| `harness doctor` 报 `LNK001` / `LNK002` | 检查 Markdown 链接相对路径与标题锚点是否真实存在；尚未创建的源码路径应使用行内代码而非 Markdown 链接。 |
| `harness doctor` 报 `AST001` / `AST002` | 将新东方域名与 DOM 选择器收口回 `app/Sources/Web/`，确保 `app/Sources/Data/` 零站点耦合且全仓零 `agy -p` / 外部 LLM API 调用。 |
