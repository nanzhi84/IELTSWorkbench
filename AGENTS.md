# AGENTS.md

`IELTS Workbench` 是本地原生 macOS 雅思备考工作台，采用 SwiftUI + WKWebView + 本地 SQLite 单一数据源架构，目标分与阶段底线在数据库 `settings` 表中按需配置。

## 验证命令

```bash
harness watch --timeout 30s -- harness doctor
harness watch --timeout 5m -- swift build --package-path app -Xswiftc -warnings-as-errors
harness watch --timeout 3m -- swift test --package-path app -Xswiftc -warnings-as-errors
harness watch --timeout 30s -- sh -c '! grep -rnF --exclude-dir=__pycache__ "Task.sleep(nanoseconds:" app/Sources app/Tests tests'
harness watch --timeout 1m -- uv run --frozen pytest -m linux_fast -v
harness watch --timeout 2m -- uv run --frozen pytest -m "not linux_fast" -v
harness run verify-tests --timeout 2m -- uv run --frozen pytest tests/ -v
```

> `tests/` 默认归入 `linux_fast` 并在 Ubuntu CI 上运行；macOS CI 仅运行 `-m "not linux_fast"` 分区以避免重复执行，本地可按需运行全量 `pytest tests/ -v`。依赖 macOS、SwiftPM/`swiftc` 或已构建 `ielts-cli` 的新测试必须显式标注 `@pytest.mark.requires_macos`（整文件均为 macOS 专属时登记到 `tests/conftest.py` 的 `MACOS_ONLY_TEST_FILES`）。

## 领域红线

- **零后台 AI/CLI 与外部付费 API**：严禁调用 `agy -p`、拉起 Agent 子进程或请求外部 LLM API；智能复盘、批改、补释与口语模考一律由用户手动打开本地 AI Coding Agent（如 Antigravity、Claude Code、Codex）触发（详见 [docs/runbooks/agy-workflow.md](docs/runbooks/agy-workflow.md)）。
- **单一在线题源与零云端上传**：`刷题` 仅接入新东方在线雅思（`ielts.koolearn.com` / `liuxue.koolearn.com`）3 个入口，屏蔽站内查词与星标云端上传，禁止多站点书签池、重复快录弹窗与非授权批量爬虫。
- **同源词句表（`study_clips`）**：单词、短语、分句与整句统一存入本地 `study_clips`（原句配选区高亮，不拆分生词/句子两套结构）；不提供导出（Anki/CSV）、不自建离线词典或重型 SRS 排程器。
- **原始作答真实留档**：保留逐题原始作答、作文原文、口语转译与 `is_guessed` 标记，禁止伪造练习数据或篡改历史成绩。
