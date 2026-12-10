"""Shared test helpers, path constants, and subprocess runners for IELTS Workbench tests."""

from __future__ import annotations

import importlib.util
import json
import os
import re
import shutil
import sqlite3
import subprocess
import sys
from pathlib import Path
from typing import Any

REPO_ROOT = Path(__file__).resolve().parent.parent
APP_DIR = REPO_ROOT / "app"
APP_SOURCES = APP_DIR / "Sources"
VIEWS_DIR = APP_SOURCES / "Views"
BUILD_DIR = APP_DIR / ".build" / "debug"
CLI_BIN = Path(os.environ.get("IELTS_CLI_BIN") or (BUILD_DIR / "ielts-cli"))
INIT_DB_SCRIPT = REPO_ROOT / "scripts" / "init_db.py"
BRIDGE_JS = APP_SOURCES / "Web" / "KoolearnCaptureBridge.js"
PURIFIER_SWIFT = APP_SOURCES / "Web" / "KoolearnPurifier.swift"
WEBVIEW_SWIFT = APP_SOURCES / "Web" / "KoolearnWebView.swift"
FIXTURES_DIR = Path(__file__).resolve().parent / "fixtures"
BRIDGE_HARNESS_JS = FIXTURES_DIR / "capture_regression" / "bridge_harness.js"

# Legacy v6.0 study_clips DDL (before priority column was added in v6.1+)
LEGACY_V6_STUDY_CLIPS_DDL = """
DROP TABLE study_clips;
CREATE TABLE study_clips (
    id                INTEGER PRIMARY KEY AUTOINCREMENT,
    selected_text     TEXT NOT NULL,
    context_sentence  TEXT NOT NULL,
    highlight_start   INTEGER NOT NULL DEFAULT 0,
    highlight_end     INTEGER NOT NULL DEFAULT 0,
    note              TEXT NOT NULL DEFAULT '',
    meaning           TEXT NOT NULL DEFAULT '',
    skill             TEXT NOT NULL DEFAULT 'reading'
                      CHECK (skill IN ('listening','reading','writing','speaking')),
    source_test       TEXT NOT NULL DEFAULT '',
    source_url        TEXT NOT NULL DEFAULT '',
    is_mastered       INTEGER NOT NULL DEFAULT 0,
    mastered_at       TEXT,
    recall_streak     INTEGER NOT NULL DEFAULT 0,
    last_recalled_at  TEXT,
    created_at        TEXT NOT NULL DEFAULT (datetime('now', 'localtime')),
    updated_at        TEXT NOT NULL DEFAULT (datetime('now', 'localtime'))
);
"""


def init_db(db_path: Path, *, check: bool = True, timeout: float = 20.0) -> subprocess.CompletedProcess[str]:
    env = os.environ.copy()
    env["IELTS_DB_PATH"] = str(db_path)
    res = subprocess.run(
        [sys.executable, str(INIT_DB_SCRIPT)],
        env=env,
        cwd=str(REPO_ROOT),
        capture_output=True,
        text=True,
        timeout=timeout,
    )
    if check:
        assert res.returncode == 0, f"init_db.py failed (rc={res.returncode}):\nstdout={res.stdout}\nstderr={res.stderr}"
    return res


def open_conn(db_path: Path, *, row_factory: Any = None) -> sqlite3.Connection:
    conn = sqlite3.connect(str(db_path), timeout=5.0)
    conn.execute("PRAGMA busy_timeout = 5000;")
    conn.execute("PRAGMA foreign_keys = ON;")
    if row_factory is not None:
        conn.row_factory = row_factory
    return conn


def db_tables(conn: sqlite3.Connection) -> set[str]:
    return {
        row[0]
        for row in conn.execute(
            "SELECT name FROM sqlite_master WHERE type='table' AND name NOT LIKE 'sqlite_%';"
        ).fetchall()
    }


def db_indexes(conn: sqlite3.Connection) -> set[str]:
    return {
        row[0]
        for row in conn.execute(
            "SELECT name FROM sqlite_master WHERE type='index' AND name NOT LIKE 'sqlite_%';"
        ).fetchall()
    }


def table_columns(conn: sqlite3.Connection, table: str) -> set[str]:
    return {row[1] for row in conn.execute(f"PRAGMA table_info({table});").fetchall()}


def resolve_cli_bin() -> Path:
    env_bin = os.environ.get("IELTS_CLI_BIN")
    if env_bin:
        p = Path(env_bin)
        assert p.is_file(), f"IELTS_CLI_BIN missing: {p}"
        return p
    assert CLI_BIN.is_file(), f"ielts-cli binary missing at {CLI_BIN} (run `swift build --package-path app`)"
    return CLI_BIN


def run_cli_raw(
    args: list[str] | str,
    *,
    payload: Any = None,
    raw_input: str | None = None,
    db_path: Path | None = None,
    extra_env: dict[str, str] | None = None,
    timeout: float = 20.0,
) -> subprocess.CompletedProcess[str]:
    cli = resolve_cli_bin()
    cmd = [str(cli), *([args] if isinstance(args, str) else list(args))]
    env = os.environ.copy()
    if db_path is not None:
        env["IELTS_DB_PATH"] = str(db_path)
    if extra_env:
        env.update(extra_env)
    stdin_text = raw_input if raw_input is not None else (json.dumps(payload, ensure_ascii=False) if payload is not None else None)
    return subprocess.run(
        cmd,
        input=stdin_text,
        cwd=str(REPO_ROOT),
        env=env,
        capture_output=True,
        text=True,
        timeout=timeout,
    )


def run_cli_json(
    args: list[str] | str,
    *,
    payload: Any = None,
    raw_input: str | None = None,
    db_path: Path | None = None,
    extra_env: dict[str, str] | None = None,
    timeout: float = 20.0,
) -> Any:
    res = run_cli_raw(args, payload=payload, raw_input=raw_input, db_path=db_path, extra_env=extra_env, timeout=timeout)
    assert res.returncode == 0, f"ielts-cli {args} failed (rc={res.returncode}):\nstdout={res.stdout}\nstderr={res.stderr}"
    return json.loads(res.stdout)


def compile_and_run_swift(
    tmp_path: Path,
    name: str,
    source: str,
    *,
    modules: tuple[str, ...] = ("IELTSData",),
    frameworks: tuple[str, ...] = (),
    parse_as_library: bool = False,
    symlink_views_bundle: bool = False,
    run_args: list[str] | None = None,
    stdin_input: str | None = None,
    env: dict[str, str] | None = None,
    compile_timeout: float = 60.0,
    run_timeout: float = 30.0,
    build_dir: Path = BUILD_DIR,
) -> str:
    for mod in modules:
        assert (build_dir / f"{mod}.swiftmodule").exists(), (
            f"{mod}.swiftmodule missing in {build_dir} (run `swift build --package-path app` first)"
        )
    swift_src = tmp_path / f"{name}.swift"
    exe = tmp_path / name
    swift_src.write_text(source, encoding="utf-8")

    if symlink_views_bundle:
        views_bundle = build_dir / "IELTSWorkbench_IELTSViews.bundle"
        if views_bundle.exists():
            link_target = tmp_path / views_bundle.name
            if not link_target.exists():
                link_target.symlink_to(views_bundle)

    cmd = ["swiftc"]
    if parse_as_library:
        cmd.append("-parse-as-library")
    cmd.extend(["-I", str(build_dir), "-L", str(build_dir)])
    for mod in modules:
        cmd.append(f"-l{mod}")
    cmd.append("-lsqlite3")
    for fw in frameworks:
        cmd.extend(["-framework", fw])
    cmd.extend([str(swift_src), "-o", str(exe)])

    comp = subprocess.run(cmd, cwd=str(REPO_ROOT), capture_output=True, text=True, timeout=compile_timeout)
    assert comp.returncode == 0, f"swiftc failed for {name}:\nstdout={comp.stdout}\nstderr={comp.stderr}"

    run_env = os.environ.copy()
    if env:
        run_env.update(env)
    run = subprocess.run(
        [str(exe), *(run_args or [])],
        input=stdin_input,
        cwd=str(REPO_ROOT),
        env=run_env,
        capture_output=True,
        text=True,
        timeout=run_timeout,
    )
    assert run.returncode == 0, f"Swift harness {name} failed (rc={run.returncode}):\nstdout={run.stdout}\nstderr={run.stderr}"
    return run.stdout


def run_bridge_harness(payload: dict[str, Any], *, bridge_js: Path = BRIDGE_JS, timeout: float = 25.0) -> dict[str, Any]:
    assert bridge_js.exists(), f"Capture bridge script missing: {bridge_js}"
    node_bin = shutil.which("node")
    assert node_bin is not None, "node executable not found on PATH"
    cfg = dict(payload)
    cfg.setdefault("bridgePath", str(bridge_js))
    res = subprocess.run(
        [node_bin, str(BRIDGE_HARNESS_JS)],
        input=json.dumps(cfg, ensure_ascii=False),
        cwd=str(REPO_ROOT),
        capture_output=True,
        text=True,
        timeout=timeout,
    )
    assert res.returncode == 0, f"bridge_harness.js failed (rc={res.returncode}):\nstdout={res.stdout}\nstderr={res.stderr}"
    return json.loads(res.stdout)


def create_attachment(db_path: Path, rel_path: str, payload: bytes) -> Path:
    full_path = db_path.parent / "attachments" / rel_path
    full_path.parent.mkdir(parents=True, exist_ok=True)
    full_path.write_bytes(payload)
    return full_path


def line_number_at(text: str, index: int) -> int:
    return text.count("\n", 0, index) + 1


def extract_brace_block(code: str, open_brace_idx: int) -> str:
    depth = 0
    for idx in range(open_brace_idx, len(code)):
        ch = code[idx]
        if ch == "{":
            depth += 1
        elif ch == "}":
            depth -= 1
            if depth == 0:
                return code[open_brace_idx : idx + 1]
    return code[open_brace_idx:]


def extract_method_body(code: str, func_pattern: str) -> str:
    match = re.search(func_pattern, code, re.DOTALL)
    assert match is not None, f"Could not find method matching {func_pattern!r}"
    brace_idx = code.find("{", match.end() - 1)
    assert brace_idx != -1, f"Could not find opening brace for {func_pattern!r}"
    return extract_brace_block(code, brace_idx)


def extract_class_body(code: str, class_name: str) -> str:
    match = re.search(rf"\bclass\s+{re.escape(class_name)}\b[^{{]*\{{", code)
    assert match is not None, f"Could not find class {class_name}"
    return extract_brace_block(code, match.end() - 1)


def strip_css_comments(css: str) -> str:
    return re.sub(r"/\*.*?\*/", "", css, flags=re.DOTALL)


def load_script_module(name: str, path: Path) -> Any:
    spec = importlib.util.spec_from_file_location(name, str(path))
    assert spec is not None and spec.loader is not None
    mod = importlib.util.module_from_spec(spec)
    sys.modules[name] = mod
    spec.loader.exec_module(mod)
    return mod

