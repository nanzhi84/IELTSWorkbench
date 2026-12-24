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
- 数据库启用 `WAL` 模式，表结构与索引以 [scripts/init_db.py](../../scripts/init_db.py)、[Models.swift](../../app/Sources/Data/Models.swift)、[CanonicalTestIdentity.swift](../../app/Sources/Data/CanonicalTestIdentity.swift) 与 [ReviewDrillModels.swift](../../app/Sources/Data/ReviewDrillModels.swift) 为单一事实源（当前 **Schema v14.0**，`PRAGMA user_version = 1400`，共 **18 张表** = 11 张业务与轨迹表 + 7 张 `obs_*` 表、**57 条显式索引**；三张作答主表包含 `canonical_test_key` / `canonical_unit_key` / `source_entity_id` / `attempt_status` 规范身份与归档留档列，`practice_logs` 严格承载听/读客观题，`writing_submissions` 使用 `practiced_date` 与 `image_paths_json`，`review_drills` 保持 15 列，新增 `obs_input_events` / `obs_audio_events` / `speaking_audio_takes` 全量轨迹与无 TTL 长期留存；详见 [schema-v13-canonical-identity-supplement.md](../reference/schema-v13-canonical-identity-supplement.md) 与 [schema-v14-observability-supplement.md](../reference/schema-v14-observability-supplement.md)）。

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

## 4. 步骤 3：运行全量领域黑盒测试与 SwiftPM 单元测试

按修订后的 [ADR-0003](../adr/0003-black-box-core-cli-verification.md) 双轨验证架构执行回归测试：

1. **跨语言黑盒测试（`pytest`）**：零 Mock，直接驱动真实 Python 建表脚本、Swift `ielts-cli` 二进制与 Node.js 采集桥（`tests/conftest.py` 内置基于内容哈希的 Swift 探针二进制缓存于 `app/.build/pytest-swift-cache/`，大幅缩短重复运行耗时）：

```bash
uv run --with pytest python -m pytest tests/ -v
# 使用 harness 包裹（回执落盘至 artifacts/）：
# harness run verify-tests --timeout 2m -- uv run --with pytest python -m pytest tests/ -v
```

2. **Swift 原生单元测试（`swift test`）**：在 `app/Package.swift` 拆分 `IELTSAppCore` 库目标并接入原生 `.testTarget`（`app/Tests/`）后，同步运行 SwiftPM 单元测试验证 `WorkbenchController`、`LocalAudioPlaybackEngine` 及应用层状态机：

```bash
swift test --package-path app
# 使用 harness 包裹：
# harness watch --timeout 3m -- swift test --package-path app
```

`tests/` 目录按领域组织，核心入口包括：
- [test_database_schema.py](../../tests/test_database_schema.py)：Schema v14.0 全表结构（18 张表 = 11 张业务与轨迹表 + 7 张 `obs_*` 表、57 条显式索引，含三张作答主表规范身份与 `attempt_status` 列及部分唯一索引、15 列 `review_drills` 与 5 条局部索引、`obs_input_events` / `obs_audio_events` / `speaking_audio_takes` 与扩展列，Python/Swift 建库 100% 一致）、`CHECK` 约束、外键 `CASCADE` / `SET NULL` 与 WAL 读写并发。
- [test_band_calculator.py](../../tests/test_band_calculator.py)：Academic Listening / Reading 40 题换算、官方 `0.25 -> .5` / `0.75 -> +1.0` 进位、总览同套完整四科配对（近 3 套折算均分）与四科最近 3 次统一 0.5 档进位计算。
- [test_error_classifier.py](../../tests/test_error_classifier.py)：听力自动错因初筛全规则（`lost_track`、`missed_blank`、`spelling_form`、`distractor_trap`、`guessed_lucky`、`needs_review`）。
- [test_koolearn_capture.py](../../tests/test_koolearn_capture.py)：[KoolearnCaptureBridge.js](../../app/Sources/Web/KoolearnCaptureBridge.js) 同域被动缓存环形队列与 `ielts-cli parse-capture` 结构化解析及快照兜底。
- [test_docs_and_build_hygiene.py](../../tests/test_docs_and_build_hygiene.py)：文档与 Schema v14.0 版本/表数/索引数漂移断言、`build_app.sh` 严格编译与本地代码签名接线校验、共享脚本环境变量与工作区清理安全性断言。
- 其余专项套件覆盖规范身份去重与归档（`test_capture_canonical_dedup.py`）、事件驱动自动抓取与加固、作文与口语结构化复盘、四科复盘验收与本地录音/AGY 批改闭环（含 `test_review_verification.py`）、同源 `study_clips` 巩固状态机、本地可观测性、性能基准及设计系统静态 Lint。

---

## 5. 步骤 4：打包独立 macOS 应用 (`dist/IELTSWorkbench.app`)

执行一键 Release 编译与 `.app` Bundle 打包脚本 [build_app.sh](../../app/scripts/build_app.sh)（默认 `--release`，也支持 `--debug`；应用版本号默认为 `1.0.0`，可通过 `APP_VERSION` 环境变量或 `--version <semver>` 参数注入严格数字语义版本；Bundle Identifier 默认为 `io.github.nanzhi84.IELTSWorkbench`，可通过 `BUNDLE_ID` 与 `CODESIGN_IDENTITY` 环境变量覆盖）：

```bash
# （推荐，仅首次在交互式终端执行一次）创建并信任本地自签名代码签名证书 "IELTSWorkbench Local Dev"，
# 使重打包 dist/IELTSWorkbench.app 后保留 macOS TCC 麦克风权限：
bash app/scripts/setup_local_codesign.sh

# 打包 Release 应用（自动检测 "IELTSWorkbench Local Dev" 证书，未信任时自动回退至 ad-hoc '-'）
bash app/scripts/build_app.sh
# 指定发布版本号打包（与 CI Tag 发布脚本保持一致，写入 CFBundleShortVersionString）：
# APP_VERSION=1.2.3 bash app/scripts/build_app.sh --release
# 或通过 CLI 参数传入：
# bash app/scripts/build_app.sh --release --version 1.2.3
# 自定义 Bundle ID 或签名身份示例：
# BUNDLE_ID=com.example.IELTSWorkbench CODESIGN_IDENTITY="-" bash app/scripts/build_app.sh
# 使用 harness 包裹：
# harness run build-app --timeout 5m -- bash app/scripts/build_app.sh
```

**核对点**：
- 应用产物生成于 `dist/IELTSWorkbench.app`（`dist/` 已被 `.gitignore` 忽略）。
- **零警告严格编译**：`build_app.sh` 在 Release 与 Debug 模式下均启用 `-Xswiftc -warnings-as-errors`，与 `swift build` 检查保持一致。
- **本地自签名证书与 TCC 麦克风权限持久化**：
  - [setup_local_codesign.sh](../../app/scripts/setup_local_codesign.sh) 幂等生成 10 年期本地自签名 Code Signing 证书 `IELTSWorkbench Local Dev` 并导入 `~/Library/Keychains/login.keychain-db`（附带 `-T /usr/bin/codesign`）。当本机登录钥匙串中存在已信任的 `IELTSWorkbench Local Dev` 身份（或显式传入 `CODESIGN_IDENTITY`）时，`build_app.sh` 结合 [IELTSWorkbench.entitlements](../../app/scripts/IELTSWorkbench.entitlements)（声明 `com.apple.security.device.audio-input = true`、保持非沙盒且不开启会阻断本地 `DYLD_INSERT_LIBRARIES`/`sample`/`leaks` 与 `WKWebView` JIT 的 `--options runtime`）执行签名，生成绑定证书叶指纹的稳定 Designated Requirement，从而避免每次重打包丢失 macOS TCC 麦克风授权；若本机尚未信任该证书，`build_app.sh` 会自动回退为 ad-hoc 签名（`-`）并打印一行初始化提示。
- `Info.plist` 自动写入版本与构建溯源字段：`CFBundleIdentifier`（默认 `io.github.nanzhi84.IELTSWorkbench`）、`CFBundleShortVersionString`（来自 `APP_VERSION` 环境变量或 `--version <semver>`，默认 `1.0.0`，运行时由 `WorkbenchController.appBuildMetadata()` 读取）、`CFBundleVersion`（来自 `git rev-list --count HEAD`）、`IELTSGitSHA`（12 位短 SHA，脏工作区附 `-dirty`）、`IELTSBuildConfiguration`（`release` 或 `debug`），最低系统版本 `14.0`。`NSAllowsArbitraryLoadsInWebContent` 明确保留且仅作用于 `WKWebView` 网页内容（以兼容新东方及合作 CDN 的 HTTP 媒体与跳转），原生 `URLSession` 继续受 macOS 默认 ATS 约束。
- **自动 `Info.plist` 与 macOS TCC 权限声明校验（口语本地录音必需）**：`Info.plist` 写入完成后，`build_app.sh` 自动执行 `plutil -lint` 校验清单语法，并提取校验 `NSMicrophoneUsageDescription` 非空（口语复述验收采用纯本地 `.m4a` 录音，不再申请系统语音识别权限，避免首次麦克风采集触发 macOS TCC `SIGABRT`）。如需人工抽查打包结果，也可执行：
  ```bash
  plutil -extract CFBundleShortVersionString raw dist/IELTSWorkbench.app/Contents/Info.plist
  plutil -extract NSMicrophoneUsageDescription raw dist/IELTSWorkbench.app/Contents/Info.plist
  ```
- **Release 符号表归档（`--release`，默认）**：编译开启 `-Xswiftc -g`（同时保留 `-warnings-as-errors`、`-Osize`、`-cross-module-optimization`、`-dead_strip`），在执行 `strip -x` 前调用 `dsymutil` 将 DWARF 调试符号归档至 `dist/IELTSWorkbench.app.dSYM`，并自动校验非空 DWARF、`dwarfdump --uuid` 与主二进制 UUID 一致以及非零 compile units。
- 脚本同步完成资源与签名校验：复制 `IELTSWorkbench_IELTSWeb.bundle` 与 `IELTSWorkbench_IELTSViews.bundle` 至 `Contents/Resources/` 并确认包含 `KoolearnCaptureBridge.js` 与 `Geist` 字体、生成 `AppIcon.icns`、附带 `IELTSWorkbench.entitlements` 执行代码签名并通过 `codesign --verify --deep --strict`。
- 从非仓库目录启动位于 `dist/` 中的应用，验证 Bundle 相对路径仍能定位 `<repo-root>/data/ielts.db`：

```bash
APP_PATH="$PWD/dist/IELTSWorkbench.app"
(cd /tmp && open "$APP_PATH")
```

- 确认侧边栏包含顶部 `总览`、`刷题`、`复盘`、`词句` 4 个主视图与底部 `设置` 入口，刷题页默认打开 `https://ielts.koolearn.com` 且「纯净」开关可一键切换。日常使用可直接打开 `dist/IELTSWorkbench.app`，或将其拖入 `/Applications`（此时自动读写 `~/Library/Application Support/IELTSWorkbench/ielts.db`，也可通过 `IELTS_DB_PATH` 指定共享库路径）。

### 5.1 使用 `.dSYM` 与 `atos` 符号化本地崩溃日志

Release 主程序经 `strip -x` 去除本地符号后，遇到崩溃时需结合同次构建归档的 `dist/IELTSWorkbench.app.dSYM` 符号化 macOS 诊断报告（`~/Library/Logs/DiagnosticReports/*.ips`）：

1. **只读扫描本地 `.ips` 崩溃日志并提取基址与帧地址**：
   ```bash
   app/.build/debug/ielts-cli obs-crash-reports \
     --limit 5 \
     --dsym dist/IELTSWorkbench.app.dSYM
   ```
   输出 JSON 包含每份报告的 `procName`、`captureTime`、`exception`、`termination`、崩溃线程前若干栈帧、主程序加载基址（`load_address`）及可直接执行的 `atos` 命令提示（可通过 `--dir <path>` 覆盖默认扫描目录）。
2. **核对 `.dSYM` 与崩溃镜像 UUID 一致**：
   ```bash
   dwarfdump --uuid dist/IELTSWorkbench.app.dSYM
   ```
   确认输出 UUID 与 `.ips` `usedImages` 中 `IELTSWorkbench` 条目的 `uuid` 一致（若已重新打包覆盖 `dist/`，请先通过 `obs-sessions` 对照崩溃时间点的 `git_sha` 切回对应提交重新编译）。
3. **执行 `atos` 还原 Swift 函数与源码行号**：
   ```bash
   atos -arch arm64 \
     -o dist/IELTSWorkbench.app.dSYM/Contents/Resources/DWARF/IELTSWorkbench \
     -l <load_address> <frame_address_1> [<frame_address_2> ...]
   ```

### 5.2 标签触发的 GitHub Release 自动化发布与溯源校验

推送符合语义版本的 Git 标签（`v*.*.*`，如 `v1.2.3`）会自动触发 [.github/workflows/release.yml](../../.github/workflows/release.yml)（亦支持在 GitHub Actions 中通过 `workflow_dispatch` 执行不发布 Release 的 dry-run 打包校验）：

- **最小权限双阶段 Job**：顶层与 `build` Job 仅声明 `contents: read`，在 macOS Runner 上调用 `APP_VERSION=<version> bash app/scripts/build_app.sh --release` 完成编译、`plutil -lint`、`codesign --verify --deep --strict`、使用 `ditto -c -k --keepParent` 打包 `IELTSWorkbench-<version>-macos.app.zip` 与 `IELTSWorkbench-<version>-macos.dSYM.zip` 并生成 `SHA256SUMS.txt`；仅 `publish` Job 在标签推送时获得 `contents: write`、`id-token: write` 与 `attestations: write`，通过 `actions/attest-build-provenance` 为两份归档生成 SLSA 构建溯源证明并发布 GitHub Release。
- **下载后校验归档完整性与 SLSA 溯源**：
  ```bash
  shasum -a 256 -c SHA256SUMS.txt
  gh attestation verify IELTSWorkbench-<version>-macos.app.zip --repo nanzhi84/IELTSWorkbench
  gh attestation verify IELTSWorkbench-<version>-macos.dSYM.zip --repo nanzhi84/IELTSWorkbench
  ```
- **Gatekeeper 提示说明**：CI 发布的归档采用 ad-hoc 签名（`-`），未包含 Apple Developer ID 证书或公证（Notarization），首次启动会触发 macOS Gatekeeper 隔离提示；校验完 SHA-256 与构建溯源后，可通过右键菜单选择「打开」或执行 `xattr -dr com.apple.quarantine IELTSWorkbench.app` 启动。

---

## 6. 本地可观测性与复盘验收 CLI 巡检与维护

`ielts-cli` 提供纯本地 JSON 接口用于数据库体检、行为与性能巡检、四科复盘验收题同步/巡检及表留存维护（完整表字典、时区契约与指标口径见 [observability-spec.md](../reference/observability-spec.md)）。

### 6.1 严格只读巡检子命令

以下只读子命令统一经由 `DatabaseManager(path: ..., readOnly: true)` 打开 SQLite（底层启用 `SQLITE_OPEN_READONLY` 与 `PRAGMA query_only = ON`，跳过建库 DDL），可在正式运行库、`chmod 444` 只读文件或历史备份上安全执行，零写入、零改写 WAL：

```bash
# 0. 输出结构化 JSON 命令目录（含子命令只读/读写属性与参数说明）
app/.build/debug/ielts-cli help
# 或 --help / -h

# 1. 数据库完整性与空间健康体检（quick_check、foreign_key_check、DB/WAL/SHM 体积、各表行数与 dbstat 占用、obs_* 占比、busy/慢查询统计）
app/.build/debug/ielts-cli db-health --db data/ielts.db
# 轻量表行数统计命令同样为只读模式：app/.build/debug/ielts-cli db-stats --db data/ielts.db

# 2. 抓取质量与失败审计（支持 --since / --until UTC ISO-8601 与 --session-id，排除 skipped_duplicate/cancelled_superseded 假阳性回归）
app/.build/debug/ielts-cli obs-audit --db data/ielts.db [--limit 100] [--since 2026-12-01T00:00:00.000Z] [--until 2026-12-31T23:59:59.999Z] [--session-id <uuid>]

# 3. 学习行为、听力重听热区、抓取与复盘验收汇总（存在验收/本地录音/口语批改事件时自动附带 review_drills_summary）
app/.build/debug/ielts-cli obs-summary --db data/ielts.db [--since <iso>] [--until <iso>] [--session-id <uuid>] [--top 10]

# 4. 性能指标聚合（严格校验 --kind 枚举；支持 drill_eval_ms / recording_start_ms / recording_stop_ms；--live-sample 附带当前 CLI 采样并标注 "process": "ielts-cli"）
app/.build/debug/ielts-cli obs-perf --db data/ielts.db [--since <iso>] [--until <iso>] [--session-id <uuid>] \
  [--kind launch|fluidity|memory|cpu|energy|disk|stability] [--metric <metric_name>] [--live-sample]

# 5. UI、复盘验收、本地录音、口语批改与运行健康事件明细（支持 drill_session / drill_attempt / audio_recording / drill_sync / drill_grade / ui_error / web_health / auth_state / media_gate / memory_purge 等）
app/.build/debug/ielts-cli obs-events --db data/ielts.db [--since <iso>] [--until <iso>] [--session-id <uuid>] [--event-type <type>] [--limit 200]

# 6. 抓取执行明细（支持按 --attempt-group-id 串联同页自动重试与手动补抓全链路）
app/.build/debug/ielts-cli obs-runs --db data/ielts.db [--since <iso>] [--until <iso>] [--session-id <uuid>] \
  [--run-id <id>] [--outcome <outcome>] [--attempt-group-id <group_id>] [--limit 200]

# 7. 会话版本与环境元信息（起止时间、App 版本、构建号、Git SHA、OS 与 Schema 版本）
app/.build/debug/ielts-cli obs-sessions --db data/ielts.db [--limit 50]

# 8. 按 ID 下钻 raw_captures 原始诊断快照详情与关联 run_id（衔接 obs-audit 返回的 raw_capture_id）
app/.build/debug/ielts-cli obs-raw-capture --db data/ielts.db --id <raw_capture_id>

# 9. 只读扫描 macOS DiagnosticReports 中的 IELTSWorkbench*.ips / ielts-cli*.ips 崩溃报告
app/.build/debug/ielts-cli obs-crash-reports [--limit 10] [--dir ~/Library/Logs/DiagnosticReports] [--dsym dist/IELTSWorkbench.app.dSYM]

# 10. 只读巡检四科复盘验收题通关状态、待 AGY 批改的口语复述录音、缺失验收题的已批改记录与对齐校验错误（支持 --pending 与 --submitted）
app/.build/debug/ielts-cli review-drills-inspect --db data/ielts.db \
  [--skill listening|reading|writing|speaking] \
  [--log-id <id> | --writing-id <id> | --speaking-id <id>] [--pending] [--submitted]

# 11. 只读校验备份文件完整性（PRAGMA quick_check、外键约束与 Schema 版本校验）
app/.build/debug/ielts-cli db-verify-backup --backup data/backups/<snapshot>.db

# 12. 只读校验 AGY 写库产物完整性（核查 review_json / analysis_json / evidence_anchor_json / review_drills / study_clips 紧凑 JSON 与对齐规则，存在错误返回非零退出码）
app/.build/debug/ielts-cli agy-lint --db data/ielts.db
```

### 6.2 写维护、本地备份、复盘验收同步与离线草稿审计子命令

写维护与同步命令以读写模式打开目标数据库；执行正式库清理或大批量写回前建议先使用 `db-backup` 生成 WAL 安全快照至 `data/backups/`：

```bash
# WAL 安全热备份（VACUUM INTO 单文件快照 + attachments 清单 + 滚动保留最近 N 份，默认保留 7 份）
app/.build/debug/ielts-cli db-backup --db data/ielts.db [--out-dir data/backups] [--keep 7]
app/.build/debug/ielts-cli db-verify-backup --backup data/backups/<snapshot>.db

# 单事务校验并原子同步某条记录（log_id / writing_submission_id / speaking_session_id 或 target_type+record_id）的 review_drills
# 默认按 (sort_order, speaking_turn_id, canonical_payload_signature) 保留已有通关与提交进度；仅 --reset-progress 时清零；--strict 校验失败整体回滚并输出 alignment_errors
app/.build/debug/ielts-cli review-drills-sync --db data/ielts.db --input-file /tmp/review_drills.json [--strict] [--reset-progress]
# 写作与口语批改支持在输入 JSON 顶层附带 review_drills: [...] 一次调用单事务一体回填（详见 docs/runbooks/agy-workflow.md SOP 2 & SOP 3）

# 单事务原子评判待批改的口语复述录音（回写 user_transcript / agy_feedback / passed，并写入 drill_grade 观测事件）
app/.build/debug/ielts-cli review-drills-grade --db data/ielts.db --input-file /tmp/speaking_drill_grades.json

# 观测明细表默认无 TTL 全量留存（不传保留参数时删除 0 行）；仅显式传入正向 --*-days / --max-*-rows 时按需裁剪，可选 --checkpoint 追加执行 PRAGMA wal_checkpoint(PASSIVE)
app/.build/debug/ielts-cli obs-prune --db data/ielts.db \
  [--ui-days 90] [--perf-days 90] [--audio-days 180] [--capture-days 180] [--input-days 180] [--audio-events-days 180] [--checkpoint]

# 瘦身超期且无异常的已解析 raw_captures.payload_json（替换为 {"pruned":true}，保留失败及异常引用快照）
app/.build/debug/ielts-cli obs-prune-raw-captures --db data/ielts.db [--older-than-days 14] [--keep-latest-clean 20]

# 从 stdin 审计抓取草稿质量（传入 --db 时使用同级 attachments/ 校验本地媒体缓存文件非空）
cat /tmp/draft.json | app/.build/debug/ielts-cli obs-audit-draft [--db data/ielts.db]
```

---

## 7. 性能基准回归门禁与 UI 视觉验收截图

> **产物归档硬规范**：性能基准报告（JSON / Markdown）与 UI 视觉验收截图（PNG + `manifest.json`）**必须归档于仓库根目录的 `artifacts/<runId>/`**（两套脚本未显式指定输出路径时已默认落盘至 `artifacts/<timestamp>-perf-bench/` 与 `artifacts/<timestamp>-ui-capture/`，且 `artifacts/` 已被 `.gitignore` 忽略）。严禁仅将验收报告或截图留在 `/tmp` 或临时 scratch 目录。

### 7.1 7 维度性能基准与回归门禁 (`scripts/benchmark_perf.py`)

[benchmark_perf.py](../../scripts/benchmark_perf.py) 在隔离临时合成库上运行 7 维度性能压测（启动、UI 响应、内存、CPU/并发、能耗/热状态、磁盘/WAL、稳定性），自动校验 `data/ielts.db` SHA-256 零变动，并在 JSON 顶层与 Markdown 报告顶部写入 `git_commit`、`git_branch`、`git_dirty`：

```bash
# 1. 标准运行（--mode quick 为快速 GUI 冒烟配置，默认落盘至 artifacts/<timestamp>-perf-bench/report.{json,md}）
python3 scripts/benchmark_perf.py --mode quick --config release
# 仅 CLI / 数据库层快速基准（无 GUI 依赖；可选 --seed-obs 注入真实分布 obs_* 行并压测 obs-slo/obs-summary/obs-prune）：
python3 scripts/benchmark_perf.py --mode cli-only --config release --seed-obs

# 2. 对照基线启用回归门禁（存在未忽略的 REGRESSED 项时退出码为 2）
python3 scripts/benchmark_perf.py \
  --mode quick --config release \
  --compare artifacts/<baseline-runId>/report.json \
  --fail-on-regression \
  --regression-ignore "launch.app_pre_main_ms,energy.*"

# 3. 离线对比两份历史基准 JSON（同样支持 --fail-on-regression）
python3 scripts/benchmark_perf.py \
  --compare artifacts/<base-runId>/report.json \
  --against artifacts/<cand-runId>/report.json \
  --fail-on-regression \
  --json-out artifacts/<runId>/comparison.json \
  --md-out artifacts/<runId>/comparison.md

# 4. 实验室基准 vs 真实运行态对照（以 file:<path>?mode=ro + PRAGMA query_only=ON 严格只读读取 obs_perf_samples，前后校验 DB/WAL SHA-256）
python3 scripts/benchmark_perf.py \
  --mode cli-only --config release \
  --compare-live-obs data/ielts.db
```

说明：
- `--output` / `--json-out` 与 `--markdown` / `--md-out` 互为别名；未传参时自动创建 `artifacts/<timestamp>-perf-bench/`。
- `--seed-obs` 会在临时合成库中注入覆盖 5 张 `obs_*` 表的真实分布样本（含近期与超期记录），并自动对 `obs-slo`、`obs-summary` 与 `obs-prune` 做延迟基准采样。
- 当 GUI 模式选中 `dist/IELTSWorkbench.app` 时，共享脚本层 [scripts/_common.py](../../scripts/_common.py) 会自动校验 `Info.plist` 中的 `IELTSGitSHA` 是否匹配当前 `git HEAD`；若已过期将快速报错提示重新打包，确需对旧包跑数时可显式传入 `--allow-stale`。
- `--regression-ignore` 可重复传入，支持逗号分隔与 glob 通配符。
- `--compare-live-obs` 仅在只读 URI 下统计真实库 `obs_perf_samples` 的 p50/p95 并输出对照表；若前后校验发现目标 DB 或 `-wal` SHA-256 变化，脚本直接返回退出码 `1`。

### 7.2 UI 视觉验收截图 (`scripts/capture_ui_screenshots.py`)

[capture_ui_screenshots.py](../../scripts/capture_ui_screenshots.py) 自动将源库只读克隆至隔离临时目录（不触碰正式库），在亮/暗外观与多窗口尺寸下生成 PNG 与 `manifest.json`（内置 `git_commit`、`git_dirty`、`binary_freshness` 与 `live_preflight` 诊断信息），默认输出至 `artifacts/<timestamp>-ui-capture/`。每张截图自动执行像素方差空白帧检测（纯白/纯黑/单色空白帧标记为 `blank_frame` 而非误报 `ok`），并在运行前校验 `dist/IELTSWorkbench.app` 的 `IELTSGitSHA` 新鲜度（可用 `--allow-stale` 显式放行）。

两种运行模式职责明确区分：
- **`batch` 模式（15 个原生离屏场景）**：`dashboard`、`settings`、`review-listening`、`review-listening-cards`、`review-reading`、`review-reading-cards`、`review-writing`、`review-speaking`、`clips`、`clips-hover`、`clips-sprint`、`clips-sprint-revealed`、`menu-debug`、`menu-clips-scope`、`menu-practice-more`。无需屏幕录制权限，适合本地快速回归与无头终端；传入 `--mode batch --scenes all` 自动解析为上述 15 个场景；若在 `--mode batch` 下显式指定 live-only 场景，脚本前置报错并退出（退出码 `2`），避免 `0/N` 假成功。
- **`live` / `auto` 模式（含 3 个 Web/浮层实窗场景）**：`practice`、`capture-sheet`、`clip-popover` 依赖真实 `WKWebView` 与系统 `screencapture`。执行 `live` 场景前，脚本自动运行共享 `window_probe.swift --preflight` 预检屏幕录制权限（`CGPreflightScreenCaptureAccess`）、GUI 会话、显示器与 `screencapture` 可用性；失败时在终端与 `manifest.json`（`live_preflight` / `error_category`）中按 `permission_denied`、`window_not_found`、`screencapture_failed` 明确分类。

```bash
# 1. 仅抓取全部 15 个原生离屏场景（无需录屏权限，默认归档于 artifacts/<timestamp>-ui-capture/）
python3 scripts/capture_ui_screenshots.py --mode batch --scenes all

# 2. 抓取全量场景（原生走 batch，Web/浮层走 live 并自动执行 preflight 预检）
python3 scripts/capture_ui_screenshots.py --mode auto --scenes all --out-dir artifacts/<runId>-ui-capture

# 3. 仅抓取特定场景或演练计划（--dry-run 不启动 App）
python3 scripts/capture_ui_screenshots.py --mode live --scenes practice,capture-sheet
python3 scripts/capture_ui_screenshots.py --mode auto --scenes all --dry-run
```

### 7.3 安全清理历史运行产物 (`scripts/prune_workspace.py`)

[prune_workspace.py](../../scripts/prune_workspace.py) 默认以 `--dry-run` 只读预览模式运行，用于按保留份数清理过期的 `artifacts/` 历史运行目录（默认保留最新 5 份）、移除空 `work/` 子目录及失效的孤儿 `tests/__pycache__/*.pyc`，**严格内置护栏绝不触碰 `data/` 目录**：

```bash
# 仅预览可回收条目（默认 --dry-run）
python3 scripts/prune_workspace.py --keep-artifacts 5

# 确认无误后执行清理
python3 scripts/prune_workspace.py --apply --keep-artifacts 5
```

---

## 8. 步骤 5：仓库治理门禁与工作区自检

如本机安装了 `harness` CLI，每次代码或文档变更后运行 `harness doctor` 确认 0 报错：

```bash
harness watch --timeout 30s -- harness doctor
```

检查项涵盖：
- 目录与文档生命周期：`CFG001`、`DIR001`、`GIT001`、`ADR001/002`、`REF001/002`、`LNK001/002`、`VOX001`、`SUP001`。
- 测试纪律：`TST001`–`TST005`（领域命名、禁 Mock、受保护路径、子进程显式超时，以及由 `.agents/harness.json` `testBoundaries` 启用的纯黑盒模块导入边界）。
- 架构分层与红线门禁（由 [.agents/harness.json](../../.agents/harness.json) 声明）：`AST001`（`app/Sources/Data/` 禁止反向依赖 `Web` / `Views` / `App` / `CoreCLI`）与 `AST002`（禁止站点域名、DOM 选择器泄漏入 `Data`，禁止源码引入 `agy -p` 或外部大模型 API，禁止 `tests/` 通过 `importlib` / `load_script_module` / `__import__` / `runpy` / `sys.path` / `exec` / `eval` / `@testable import` 绕过黑盒边界；`app/Tests/` 的零 `@testable import` 与库目标边界由 `tests/test_docs_and_build_hygiene.py` 守门）。

最后核对 Git 状态，确保运行数据、编译产物与沙盒文件均未进入版本跟踪：

```bash
git status --short
```

确认输出中不包含 `data/ielts.db*`、`data/attachments/`、`data/backups/`、`app/.build/`、`dist/`、`work/`、`artifacts/`，且 `data/.gitkeep` 正常保留。

---

## 9. 常见问题排查

| 现象 | 排查与修复 |
|---|---|
| `sqlite3.OperationalError: database is locked` | 核对连接是否开启 `PRAGMA journal_mode = WAL;` 与 `PRAGMA busy_timeout = 5000;`，并确认没有残留未提交的交互式写事务。 |
| `pytest` 找不到 `app/.build/debug/ielts-cli` | 先执行步骤 2 `swift build --package-path app -Xswiftc -warnings-as-errors` 再重跑测试。 |
| `ielts-cli obs-perf --kind ...` 报错退出 | `--kind` 严格校验 7 类枚举（`launch`/`fluidity`/`memory`/`cpu`/`energy`/`disk`/`stability`），执行 `ielts-cli help` 核对合法参数。 |
| 口语验收请求麦克风权限时闪退（TCC `SIGABRT`）或提示麦克风权限被拒 | 确认通过 `bash app/scripts/build_app.sh` 重新打包且 `dist/IELTSWorkbench.app/Contents/Info.plist` 包含 `NSMicrophoneUsageDescription`；在「系统设置 -> 隐私与安全性 -> 麦克风」中为 `IELTS Workbench` 授权后重试（录音纯本地保存为 `.m4a`，绝不上传云端）。 |
| `capture_ui_screenshots.py` 报 `permission_denied` 或退出码 `2` | 在系统设置「隐私与安全性 -> 屏幕录制」中为终端授权后再跑 `--mode live` / `auto`；无录屏权限或仅验收原生页面时改用 `--mode batch --scenes all`（不要向 `--mode batch` 传入 `practice`/`capture-sheet`/`clip-popover`）。 |
| `harness doctor` 报 `DIR001` | 检查是否在根目录放入未申报目录或临时文件；运行产物移至 `work/`、`artifacts/` 或 `dist/`。 |
| `harness doctor` 报 `LNK001` / `LNK002` | 检查 Markdown 链接相对路径与标题锚点是否真实存在；尚未创建的源码路径应使用行内代码而非 Markdown 链接。 |
| `harness doctor` 报 `TST005` | 测试文件禁止直接静态导入 `app/Sources/` 或 `scripts/` 下的内部模块（当前 `testBoundaries.publicEntries: []` 为纯黑盒模式）；改为通过 `ielts-cli`、`scripts/*.py` 子进程或独立宿主沙盒验证。 |
| `harness doctor` 报 `AST001` / `AST002` | 生产代码侧将新东方域名与 DOM 选择器收口回 `app/Sources/Web/`、保持全仓零 `agy -p` / 外部 LLM API；测试侧移除 `importlib` / `sys.path` / `runpy` / `@testable import` 等绕过写法，改经公开接口或 CLI 子进程验证。 |
