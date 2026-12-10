#!/usr/bin/env python3
"""Deterministic visual acceptance screenshot harness for IELTS Workbench.

Prepares an isolated temporary SQLite database (cloned from `data/ielts.db` +
`data/attachments/` via APFS copy-on-write, NEVER touching production files)
and seeds 1 rich realistic Speaking session from
`tests/fixtures/speaking_session_sample.json` so Speaking Review & Dashboard
4-skill metrics are richly populated.

Captures all required acceptance views across:
  - Window sizes: `1280x820` and `1024x680`
  - Appearances:  `light` and `dark`
  - Scenes:
      * Fast in-app batch snapshot (`IELTS_CAPTURE_DIR`):
          dashboard, review-listening, review-listening-cards, review-reading,
          review-reading-cards, review-writing, review-speaking, clips,
          clips-hover, clips-sprint, clips-sprint-revealed, menu-debug,
          menu-clips-scope, menu-practice-more
      * Live `dist/IELTSWorkbench.app` via macOS `screencapture`:
          practice, capture-sheet, clip-popover

Role B App-Side Env-Var Protocol
--------------------------------
  IELTS_DB_PATH                 Isolated temporary SQLite path (already supported)
  IELTS_APPEARANCE              `light` | `dark` (already supported)
  IELTS_CAPTURE_SIZE            `<W>x<H>`, e.g. `1280x820` or `1024x680`
  IELTS_CAPTURE_DIR             Output dir -> enables fast in-app batch snapshot & exit(0)
  IELTS_CAPTURE_SCENES          Comma-separated scene IDs for batch mode
  IELTS_MENU_DEBUG              `1` -> draw 1px accent Safe Aim Triangle overlay (Spec §3.4)
  IELTS_INITIAL_TAB             `dashboard` | `practice` | `review` | `clips`
  IELTS_INITIAL_REVIEW          `listening` | `reading` | `writing` | `speaking`
  IELTS_INITIAL_CLIPS_SPRINT    `1` -> open Clips directly in Consolidation Sprint
  IELTS_INITIAL_MENU_DEBUG      `1` -> open multi-level DesktopMenu demo on launch (live mode)
  IELTS_PREVIEW_CAPTURE_FIXTURE Path to capture JSON fixture (CaptureSheet modal)
  IELTS_PREVIEW_CLIP_POPOVER    `1` -> display SelectionClipPopover preview
  IELTS_PURE_MODE               `1` | `0` -> Koolearn Purifier focus CSS
  IELTS_PRACTICE_TAB            `cambridge` | `mock` | `zhenjing`
"""

from __future__ import annotations

import argparse
import json
import os
import shutil
import sqlite3
import struct
import subprocess
import sys
import tempfile
import time
from dataclasses import asdict, dataclass
from datetime import datetime
from pathlib import Path
from typing import Any

REPO_ROOT = Path(__file__).resolve().parent.parent
DEFAULT_SOURCE_DB = REPO_ROOT / "data" / "ielts.db"
DEFAULT_SOURCE_ATTACHMENTS = REPO_ROOT / "data" / "attachments"
DEFAULT_SPEAKING_FIXTURE = REPO_ROOT / "tests" / "fixtures" / "speaking_session_sample.json"
DEFAULT_CAPTURE_FIXTURE = REPO_ROOT / "tests" / "fixtures" / "koolearn_listening_capture.json"
INIT_DB_SCRIPT = REPO_ROOT / "scripts" / "init_db.py"

DEFAULT_SIZES: tuple[str, ...] = ("1280x820", "1024x680")
DEFAULT_APPEARANCES: tuple[str, ...] = ("light", "dark")

BATCH_SCENES: tuple[str, ...] = (
    "dashboard",
    "review-listening",
    "review-listening-cards",
    "review-reading",
    "review-reading-cards",
    "review-writing",
    "review-speaking",
    "clips",
    "clips-hover",
    "clips-sprint",
    "clips-sprint-revealed",
    "menu-debug",
    "menu-clips-scope",
    "menu-practice-more",
)

LIVE_SCENES: tuple[str, ...] = (
    "practice",
    "capture-sheet",
    "clip-popover",
)

ALL_SCENES: tuple[str, ...] = (
    "dashboard",
    "practice",
    "capture-sheet",
    "clip-popover",
    "review-listening",
    "review-listening-cards",
    "review-reading",
    "review-reading-cards",
    "review-writing",
    "review-speaking",
    "clips",
    "clips-hover",
    "clips-sprint",
    "clips-sprint-revealed",
    "menu-debug",
    "menu-clips-scope",
    "menu-practice-more",
)

MENU_DEBUG_SCENES: frozenset[str] = frozenset(
    {"menu-debug", "menu-clips-scope", "menu-practice-more"}
)

# Scenes that display child windows / sheets / NSPanels on top of the main window
MULTI_WINDOW_SCENES: frozenset[str] = frozenset(
    {"capture-sheet", "menu-debug", "menu-clips-scope", "menu-practice-more"}
)

# Standard IELTS Part 2 Cue Card sub-bullets appended only when the fixture prompt is single-line
_PART2_CUE_BULLETS: tuple[str, ...] = (
    "You should say:",
    "- what the product is",
    "- when and how you started using it",
    "- what features make it useful in daily life",
    "- and explain how it has made your life or studies easier",
)

_WINDOW_PROBE_SWIFT = r"""
import AppKit
import CoreGraphics
import Foundation

guard CommandLine.arguments.count >= 2, let targetPID = Int32(CommandLine.arguments[1]) else {
    fputs("Usage: window_probe <pid> [--activate]\n", stderr)
    exit(2)
}
let shouldActivate = CommandLine.arguments.contains("--activate")
if shouldActivate {
    if let app = NSRunningApplication(processIdentifier: targetPID) {
        app.activate(options: [.activateAllWindows, .activateIgnoringOtherApps])
    }
}

let hasAccess = CGPreflightScreenCaptureAccess()
let options: CGWindowListOption = [.optionOnScreenOnly, .excludeDesktopElements]
var windows: [[String: Any]] = []

if let rawList = CGWindowListCopyWindowInfo(options, kCGNullWindowID) as? [[String: Any]] {
    for info in rawList {
        guard let ownerPID = info[kCGWindowOwnerPID as String] as? Int32, ownerPID == targetPID else {
            continue
        }
        let alpha = info[kCGWindowAlpha as String] as? Double ?? 1.0
        guard alpha > 0.01 else { continue }
        guard let bounds = info[kCGWindowBounds as String] as? [String: Any],
              let x = bounds["X"] as? Double,
              let y = bounds["Y"] as? Double,
              let w = bounds["Width"] as? Double,
              let h = bounds["Height"] as? Double,
              w >= 80, h >= 60
        else { continue }

        let wid = info[kCGWindowNumber as String] as? Int ?? 0
        let layer = info[kCGWindowLayer as String] as? Int ?? 0
        let title = info[kCGWindowName as String] as? String ?? ""
        windows.append([
            "wid": wid,
            "layer": layer,
            "x": Int(x.rounded()),
            "y": Int(y.rounded()),
            "w": Int(w.rounded()),
            "h": Int(h.rounded()),
            "title": title,
        ])
    }
}

let payload: [String: Any] = [
    "screen_capture_access": hasAccess,
    "windows": windows,
]
if let data = try? JSONSerialization.data(withJSONObject: payload, options: []),
   let text = String(data: data, encoding: .utf8) {
    print(text)
} else {
    print("{\"screen_capture_access\":false,\"windows\":[]}")
}
"""


@dataclass
class CaptureRecord:
    scene: str
    appearance: str
    size: str
    mode: str
    path: str
    status: str
    pixel_width: int = 0
    pixel_height: int = 0
    file_bytes: int = 0
    elapsed_ms: int = 0
    error: str = ""


# ---------------------------------------------------------------------------
# Parsing & Binary Discovery Helpers
# ---------------------------------------------------------------------------


def parse_size(raw: str) -> tuple[int, int]:
    cleaned = raw.strip().lower()
    if "x" not in cleaned:
        raise ValueError(f"Invalid size '{raw}': expected '<width>x<height>', e.g. '1280x820'")
    parts = cleaned.split("x", 1)
    width, height = int(parts[0]), int(parts[1])
    if width < 640 or height < 480:
        raise ValueError(f"Window size too small: {width}x{height} (minimum 640x480)")
    return width, height


def parse_png_dimensions(path: Path) -> tuple[int, int]:
    """Read `(width, height)` from a PNG file's IHDR chunk without external dependencies."""
    header = path.read_bytes()[:24]
    if len(header) < 24 or header[:8] != b"\x89PNG\r\n\x1a\n" or header[12:16] != b"IHDR":
        raise ValueError(f"Not a valid PNG file: {path}")
    width, height = struct.unpack(">II", header[16:24])
    return int(width), int(height)


def resolve_app_binary(explicit: Path | None = None) -> Path:
    if explicit is not None:
        resolved = explicit.expanduser().resolve()
        if resolved.suffix == ".app":
            resolved = resolved / "Contents" / "MacOS" / "IELTSWorkbench"
        if not resolved.is_file() or not os.access(resolved, os.X_OK):
            raise FileNotFoundError(f"App binary not found or not executable: {resolved}")
        return resolved

    candidates = [
        REPO_ROOT / "dist" / "IELTSWorkbench.app" / "Contents" / "MacOS" / "IELTSWorkbench",
        REPO_ROOT / "app" / ".build" / "release" / "IELTSWorkbench",
        REPO_ROOT / "app" / ".build" / "debug" / "IELTSWorkbench",
    ]
    for cand in candidates:
        if cand.is_file() and os.access(cand, os.X_OK):
            return cand
    raise FileNotFoundError(
        "No built IELTSWorkbench binary found. Checked:\n  "
        + "\n  ".join(str(c) for c in candidates)
    )


# ---------------------------------------------------------------------------
# Isolated Visual-Test Database Preparation (Zero Production Writes)
# ---------------------------------------------------------------------------


def _clone_directory_isolated(src: Path, dst: Path) -> None:
    """Copy `src` directory to `dst` cleanly (using macOS APFS clonefile `cp -cR` when available)."""
    if not src.is_dir():
        return
    dst.parent.mkdir(parents=True, exist_ok=True)
    if sys.platform == "darwin":
        res = subprocess.run(
            ["/bin/cp", "-cR", str(src), str(dst)],
            capture_output=True,
            text=True,
        )
        if res.returncode == 0:
            return
    shutil.copytree(src, dst, dirs_exist_ok=True)


def _enrich_part2_cue_card(question_text: str) -> str:
    trimmed = question_text.strip()
    if not trimmed or "\n" in trimmed:
        return trimmed
    return "\n".join([trimmed, *_PART2_CUE_BULLETS])


def seed_speaking_session(
    db_path: Path,
    fixture_path: Path = DEFAULT_SPEAKING_FIXTURE,
    *,
    force: bool = False,
) -> dict[str, Any]:
    """Seed 1 rich Speaking session + turns + linked practice_log into an isolated SQLite DB.

    No-op if `speaking_sessions` already contains rows unless `force=True`.
    """
    sample = json.loads(fixture_path.read_text(encoding="utf-8"))
    conn = sqlite3.connect(str(db_path), timeout=5.0)
    try:
        conn.execute("PRAGMA foreign_keys = ON;")
        conn.execute("PRAGMA busy_timeout = 5000;")

        existing_count = int(conn.execute("SELECT COUNT(*) FROM speaking_sessions;").fetchone()[0])
        if existing_count > 0 and not force:
            return {"seeded": False, "existing_speaking_sessions": existing_count}

        cursor = conn.execute(
            """
            INSERT INTO speaking_sessions (
                practiced_date, topic_title, duration_min, band_overall,
                fc_score, lr_score, gra_score, p_score, summary_md
            )
            VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?);
            """,
            (
                sample["practiced_date"],
                sample["topic_title"],
                int(sample.get("duration_min", 14)),
                float(sample["band_overall"]),
                float(sample["fc_score"]),
                float(sample["lr_score"]),
                float(sample["gra_score"]),
                float(sample["p_score"]),
                sample.get("summary_md", ""),
            ),
        )
        session_id = int(cursor.lastrowid)

        turns = sample.get("turns", [])
        for turn in turns:
            part = int(turn["part"])
            question = str(turn["examiner_question"])
            if part == 2:
                question = _enrich_part2_cue_card(question)
            conn.execute(
                """
                INSERT INTO speaking_turns (
                    session_id, part, turn_order, examiner_question, user_transcript, turn_feedback
                )
                VALUES (?, ?, ?, ?, ?, ?);
                """,
                (
                    session_id,
                    part,
                    int(turn["turn_order"]),
                    question,
                    str(turn["user_transcript"]),
                    str(turn.get("turn_feedback", "")),
                ),
            )

        criteria_json = json.dumps(
            {
                "fc": float(sample["fc_score"]),
                "lr": float(sample["lr_score"]),
                "gra": float(sample["gra_score"]),
                "p": float(sample["p_score"]),
            },
            ensure_ascii=False,
        )
        log_cursor = conn.execute(
            """
            INSERT INTO practice_logs (
                practiced_date, skill, source_site, test_name,
                duration_min, band_score, criteria_json, speaking_session_id
            )
            VALUES (?, 'speaking', 'agy_voice', ?, ?, ?, ?, ?);
            """,
            (
                sample["practiced_date"],
                sample["topic_title"],
                int(sample.get("duration_min", 14)),
                float(sample["band_overall"]),
                criteria_json,
                session_id,
            ),
        )
        log_id = int(log_cursor.lastrowid)
        conn.commit()
        return {
            "seeded": True,
            "speaking_session_id": session_id,
            "practice_log_id": log_id,
            "turns_inserted": len(turns),
        }
    finally:
        conn.close()


def prepare_isolated_visual_db(
    work_dir: Path,
    *,
    source_db: Path = DEFAULT_SOURCE_DB,
    source_attachments: Path = DEFAULT_SOURCE_ATTACHMENTS,
    speaking_fixture: Path = DEFAULT_SPEAKING_FIXTURE,
    force_seed_speaking: bool = False,
) -> tuple[Path, dict[str, Any]]:
    """Create a fully isolated copy of `data/ielts.db` + `attachments/` inside `work_dir`.

    Copies `-wal` / `-shm` sidecars alongside the main DB file before checkpointing the
    *temp copy* so production `data/ielts.db` is never opened, locked, or touched.
    """
    work_dir.mkdir(parents=True, exist_ok=True)
    temp_db = work_dir / "ielts.db"
    used_source = False

    if source_db.is_file():
        used_source = True
        shutil.copy2(source_db, temp_db)
        for suffix in ("-wal", "-shm"):
            sidecar = Path(f"{source_db}{suffix}")
            if sidecar.is_file():
                shutil.copy2(sidecar, Path(f"{temp_db}{suffix}"))

        # Consolidate any copied WAL frames purely inside the isolated temp DB
        conn = sqlite3.connect(str(temp_db), timeout=5.0)
        try:
            conn.execute("PRAGMA wal_checkpoint(TRUNCATE);")
        finally:
            conn.close()
    else:
        env = os.environ.copy()
        env["IELTS_DB_PATH"] = str(temp_db)
        res = subprocess.run(
            [sys.executable, str(INIT_DB_SCRIPT)],
            env=env,
            cwd=str(REPO_ROOT),
            capture_output=True,
            text=True,
            timeout=15,
        )
        if res.returncode != 0:
            raise RuntimeError(
                f"Failed to initialize fallback temp DB via init_db.py:\n{res.stdout}\n{res.stderr}"
            )

    # Clone attachments inside `work_dir/attachments` so AttachmentStore resolves local images/audio
    # without symlink escapes and without ever writing to production `data/attachments/`.
    temp_attachments = work_dir / "attachments"
    if source_attachments.is_dir():
        _clone_directory_isolated(source_attachments, temp_attachments)

    seed_info = seed_speaking_session(
        temp_db,
        fixture_path=speaking_fixture,
        force=force_seed_speaking,
    )

    # Summarize table counts for manifest traceability
    conn = sqlite3.connect(str(temp_db), timeout=5.0)
    try:
        tables = [
            row[0]
            for row in conn.execute(
                "SELECT name FROM sqlite_master WHERE type='table' AND name NOT LIKE 'sqlite_%';"
            ).fetchall()
        ]
        counts = {
            t: int(conn.execute(f"SELECT COUNT(*) FROM {t};").fetchone()[0])
            for t in sorted(tables)
        }
    finally:
        conn.close()

    return temp_db, {
        "db_path": str(temp_db),
        "cloned_from_production": used_source,
        "attachments_cloned": temp_attachments.is_dir(),
        "speaking_seed": seed_info,
        "table_counts": counts,
    }


# ---------------------------------------------------------------------------
# Env-Var Builders (Role B Contract)
# ---------------------------------------------------------------------------


def build_batch_env(
    *,
    db_path: Path,
    capture_dir: Path,
    appearance: str,
    size: str,
    scenes: list[str],
    capture_fixture: Path = DEFAULT_CAPTURE_FIXTURE,
) -> dict[str, str]:
    """Construct the deterministic env-var payload for Role B's in-app batch snapshot runner."""
    env = os.environ.copy()
    # Clear stale single-scene override hooks from caller environment
    for key in (
        "IELTS_INITIAL_TAB",
        "IELTS_INITIAL_REVIEW",
        "IELTS_INITIAL_CLIPS_SPRINT",
        "IELTS_INITIAL_MENU_DEBUG",
        "IELTS_DASHBOARD_SKILL",
        "IELTS_PREVIEW_CLIP_POPOVER",
        "IELTS_PREVIEW_CAPTURE_FIXTURE",
        "IELTS_MENU_DEBUG",
    ):
        env.pop(key, None)

    env["IELTS_DB_PATH"] = str(db_path)
    env["IELTS_APPEARANCE"] = appearance
    env["IELTS_CAPTURE_DIR"] = str(capture_dir)
    env["IELTS_CAPTURE_SIZE"] = size
    env["IELTS_CAPTURE_SCENES"] = ",".join(scenes)

    if any(s in MENU_DEBUG_SCENES for s in scenes):
        env["IELTS_MENU_DEBUG"] = "1"
    if "capture-sheet" in scenes and capture_fixture.is_file():
        env["IELTS_PREVIEW_CAPTURE_FIXTURE"] = str(capture_fixture)
    return env


def build_live_env(
    *,
    db_path: Path,
    appearance: str,
    size: str,
    scene: str,
    capture_fixture: Path = DEFAULT_CAPTURE_FIXTURE,
) -> dict[str, str]:
    """Construct the deterministic env-var payload for launching a single live `.app` scene."""
    env = os.environ.copy()
    for key in (
        "IELTS_CAPTURE_DIR",
        "IELTS_CAPTURE_SCENES",
        "IELTS_INITIAL_TAB",
        "IELTS_INITIAL_REVIEW",
        "IELTS_INITIAL_CLIPS_SPRINT",
        "IELTS_INITIAL_MENU_DEBUG",
        "IELTS_DASHBOARD_SKILL",
        "IELTS_PREVIEW_CLIP_POPOVER",
        "IELTS_PREVIEW_CAPTURE_FIXTURE",
        "IELTS_MENU_DEBUG",
    ):
        env.pop(key, None)

    env["IELTS_DB_PATH"] = str(db_path)
    env["IELTS_APPEARANCE"] = appearance
    env["IELTS_CAPTURE_SIZE"] = size

    if scene == "dashboard":
        env["IELTS_INITIAL_TAB"] = "dashboard"
    elif scene == "practice":
        env["IELTS_INITIAL_TAB"] = "practice"
        env["IELTS_PURE_MODE"] = "1"
        env["IELTS_PRACTICE_TAB"] = "cambridge"
    elif scene == "capture-sheet":
        env["IELTS_INITIAL_TAB"] = "practice"
        env["IELTS_PURE_MODE"] = "1"
        env["IELTS_PREVIEW_CAPTURE_FIXTURE"] = str(capture_fixture)
    elif scene == "clip-popover":
        env["IELTS_INITIAL_TAB"] = "practice"
        env["IELTS_PURE_MODE"] = "1"
        env["IELTS_PREVIEW_CLIP_POPOVER"] = "1"
    elif scene in {"review-listening", "review-listening-cards"}:
        env["IELTS_INITIAL_TAB"] = "review"
        env["IELTS_INITIAL_REVIEW"] = "listening"
    elif scene in {"review-reading", "review-reading-cards"}:
        env["IELTS_INITIAL_TAB"] = "review"
        env["IELTS_INITIAL_REVIEW"] = "reading"
    elif scene == "review-writing":
        env["IELTS_INITIAL_TAB"] = "review"
        env["IELTS_INITIAL_REVIEW"] = "writing"
    elif scene == "review-speaking":
        env["IELTS_INITIAL_TAB"] = "review"
        env["IELTS_INITIAL_REVIEW"] = "speaking"
    elif scene in {"clips", "clips-hover"}:
        env["IELTS_INITIAL_TAB"] = "clips"
    elif scene in {"clips-sprint", "clips-sprint-revealed"}:
        env["IELTS_INITIAL_TAB"] = "clips"
        env["IELTS_INITIAL_CLIPS_SPRINT"] = "1"
    elif scene == "menu-debug":
        env["IELTS_INITIAL_TAB"] = "review"
        env["IELTS_INITIAL_REVIEW"] = "listening"
        env["IELTS_MENU_DEBUG"] = "1"
        env["IELTS_INITIAL_MENU_DEBUG"] = "1"
    elif scene == "menu-clips-scope":
        env["IELTS_INITIAL_TAB"] = "clips"
        env["IELTS_MENU_DEBUG"] = "1"
        env["IELTS_INITIAL_MENU_DEBUG"] = "1"
    elif scene == "menu-practice-more":
        env["IELTS_INITIAL_TAB"] = "practice"
        env["IELTS_PURE_MODE"] = "1"
        env["IELTS_MENU_DEBUG"] = "1"
        env["IELTS_INITIAL_MENU_DEBUG"] = "1"
    else:
        raise ValueError(f"Unsupported scene: {scene}")

    return env


# ---------------------------------------------------------------------------
# Execution Engines: Fast In-App Batch & Live `.app` Window Screencapture
# ---------------------------------------------------------------------------


def _probe_windows(probe_script: Path, pid: int, *, activate: bool = False) -> dict[str, Any]:
    cmd = ["/usr/bin/swift", str(probe_script), str(pid)]
    if activate:
        cmd.append("--activate")
    res = subprocess.run(cmd, capture_output=True, text=True, timeout=10)
    if res.returncode != 0:
        return {"screen_capture_access": False, "windows": [], "stderr": res.stderr.strip()}
    try:
        return json.loads(res.stdout.strip() or "{}")
    except json.JSONDecodeError:
        return {"screen_capture_access": False, "windows": [], "raw": res.stdout.strip()}


def _wait_for_app_windows(
    probe_script: Path,
    proc: subprocess.Popen[str],
    *,
    timeout_sec: float = 12.0,
) -> tuple[bool, list[dict[str, Any]]]:
    deadline = time.monotonic() + timeout_sec
    last_access = False
    while time.monotonic() < deadline:
        if proc.poll() is not None:
            return last_access, []
        info = _probe_windows(probe_script, proc.pid)
        last_access = bool(info.get("screen_capture_access", False))
        windows = info.get("windows", [])
        main_candidates = [w for w in windows if w.get("w", 0) >= 600 and w.get("h", 0) >= 400]
        if main_candidates:
            return last_access, windows
        time.sleep(0.25)
    return last_access, []


def run_batch_capture(
    *,
    binary_path: Path,
    db_path: Path,
    subdir: Path,
    appearance: str,
    size: str,
    scenes: list[str],
    capture_fixture: Path,
    timeout_sec: float,
) -> list[CaptureRecord]:
    """Run one fast in-app batch snapshot invocation for `(appearance, size)`."""
    subdir.mkdir(parents=True, exist_ok=True)
    env = build_batch_env(
        db_path=db_path,
        capture_dir=subdir,
        appearance=appearance,
        size=size,
        scenes=scenes,
        capture_fixture=capture_fixture,
    )

    started = time.monotonic()
    try:
        proc = subprocess.run(
            [str(binary_path)],
            env=env,
            cwd=str(REPO_ROOT),
            capture_output=True,
            text=True,
            timeout=timeout_sec,
        )
    except subprocess.TimeoutExpired:
        elapsed_ms = int((time.monotonic() - started) * 1000)
        return [
            CaptureRecord(
                scene=s,
                appearance=appearance,
                size=size,
                mode="batch",
                path=str(subdir / f"{s}.png"),
                status="timeout",
                elapsed_ms=elapsed_ms,
                error=(
                    f"Batch capture timed out after {timeout_sec:.0f}s "
                    "(verify Role B wired `IELTS_CAPTURE_DIR` / `IELTS_CAPTURE_SCENES` to auto-exit)."
                ),
            )
            for s in scenes
        ]

    elapsed_ms = int((time.monotonic() - started) * 1000)
    records: list[CaptureRecord] = []
    for scene in scenes:
        png_path = subdir / f"{scene}.png"
        if png_path.is_file() and png_path.stat().st_size > 1024:
            try:
                pw, ph = parse_png_dimensions(png_path)
                records.append(
                    CaptureRecord(
                        scene=scene,
                        appearance=appearance,
                        size=size,
                        mode="batch",
                        path=str(png_path),
                        status="ok",
                        pixel_width=pw,
                        pixel_height=ph,
                        file_bytes=png_path.stat().st_size,
                        elapsed_ms=elapsed_ms,
                    )
                )
            except ValueError as exc:
                records.append(
                    CaptureRecord(
                        scene=scene,
                        appearance=appearance,
                        size=size,
                        mode="batch",
                        path=str(png_path),
                        status="error",
                        elapsed_ms=elapsed_ms,
                        error=str(exc),
                    )
                )
        else:
            err_tail = (proc.stderr or proc.stdout or "").strip()[-300:]
            records.append(
                CaptureRecord(
                    scene=scene,
                    appearance=appearance,
                    size=size,
                    mode="batch",
                    path=str(png_path),
                    status="missing",
                    elapsed_ms=elapsed_ms,
                    error=(
                        f"Expected PNG not produced by batch run (exit={proc.returncode}). "
                        + (f"Output: {err_tail}" if err_tail else "")
                    ).strip(),
                )
            )
    return records


def run_live_scene_capture(
    *,
    binary_path: Path,
    db_path: Path,
    subdir: Path,
    appearance: str,
    size: str,
    scene: str,
    capture_fixture: Path,
    probe_script: Path,
    settle_sec: float,
) -> CaptureRecord:
    """Launch `dist/IELTSWorkbench.app` live and capture via macOS `screencapture`."""
    subdir.mkdir(parents=True, exist_ok=True)
    out_png = subdir / f"{scene}.png"
    if out_png.exists():
        out_png.unlink()

    env = build_live_env(
        db_path=db_path,
        appearance=appearance,
        size=size,
        scene=scene,
        capture_fixture=capture_fixture,
    )

    started = time.monotonic()
    proc = subprocess.Popen(
        [str(binary_path)],
        env=env,
        cwd=str(REPO_ROOT),
        stdout=subprocess.PIPE,
        stderr=subprocess.PIPE,
        text=True,
    )
    try:
        has_access, windows = _wait_for_app_windows(probe_script, proc, timeout_sec=12.0)
        if not windows:
            return CaptureRecord(
                scene=scene,
                appearance=appearance,
                size=size,
                mode="live",
                path=str(out_png),
                status="error",
                elapsed_ms=int((time.monotonic() - started) * 1000),
                error=f"App window did not appear within 12s (pid={proc.pid}, exit={proc.poll()}).",
            )
        if not has_access:
            return CaptureRecord(
                scene=scene,
                appearance=appearance,
                size=size,
                mode="live",
                path=str(out_png),
                status="error",
                elapsed_ms=int((time.monotonic() - started) * 1000),
                error="Screen Recording permission is not granted (CGPreflightScreenCaptureAccess() == false).",
            )

        # Allow SwiftUI async loads / WKWebView navigation + KoolearnPurifier CSS injection to settle
        time.sleep(max(0.2, settle_sec))

        # Re-probe right before capture (sheets / NSPanels may have opened during settle)
        use_rect = scene in MULTI_WINDOW_SCENES
        info = _probe_windows(probe_script, proc.pid, activate=use_rect)
        live_windows = info.get("windows", []) or windows
        if use_rect:
            time.sleep(0.25)
            info = _probe_windows(probe_script, proc.pid, activate=False)
            live_windows = info.get("windows", []) or live_windows

        # Largest window is the primary IELTS Workbench main window
        main_win = max(live_windows, key=lambda w: w.get("w", 0) * w.get("h", 0))
        wid = int(main_win["wid"])

        if use_rect or len(live_windows) > 1:
            # Capture union rect of main window + child sheets/NSPanels on top
            min_x = min(int(w["x"]) for w in live_windows)
            min_y = min(int(w["y"]) for w in live_windows)
            max_x = max(int(w["x"]) + int(w["w"]) for w in live_windows)
            max_y = max(int(w["y"]) + int(w["h"]) for w in live_windows)
            rect_arg = f"{min_x},{min_y},{max_x - min_x},{max_y - min_y}"
            sc_cmd = ["/usr/sbin/screencapture", "-x", "-R", rect_arg, str(out_png)]
        else:
            sc_cmd = ["/usr/sbin/screencapture", "-x", "-o", "-l", str(wid), str(out_png)]

        sc = subprocess.run(sc_cmd, capture_output=True, text=True, timeout=15)
        if sc.returncode != 0 or not out_png.is_file() or out_png.stat().st_size <= 1024:
            # Fallback to single-window `-l <wid>` if rect capture failed
            fallback = subprocess.run(
                ["/usr/sbin/screencapture", "-x", "-o", "-l", str(wid), str(out_png)],
                capture_output=True,
                text=True,
                timeout=15,
            )
            if fallback.returncode != 0 or not out_png.is_file():
                return CaptureRecord(
                    scene=scene,
                    appearance=appearance,
                    size=size,
                    mode="live",
                    path=str(out_png),
                    status="error",
                    elapsed_ms=int((time.monotonic() - started) * 1000),
                    error=f"screencapture failed: {sc.stderr.strip()} / {fallback.stderr.strip()}",
                )

        pw, ph = parse_png_dimensions(out_png)
        return CaptureRecord(
            scene=scene,
            appearance=appearance,
            size=size,
            mode="live",
            path=str(out_png),
            status="ok",
            pixel_width=pw,
            pixel_height=ph,
            file_bytes=out_png.stat().st_size,
            elapsed_ms=int((time.monotonic() - started) * 1000),
        )
    finally:
        if proc.poll() is None:
            proc.terminate()
            try:
                proc.wait(timeout=3.0)
            except subprocess.TimeoutExpired:
                proc.kill()
                proc.wait(timeout=2.0)


# ---------------------------------------------------------------------------
# CLI Orchestrator
# ---------------------------------------------------------------------------


def _parse_csv_choice(raw: str, allowed: tuple[str, ...], *, allow_all: bool = False) -> list[str]:
    tokens = [tok.strip().lower() for tok in raw.split(",") if tok.strip()]
    if allow_all and (not tokens or tokens == ["all"]):
        return list(allowed)
    invalid = [tok for tok in tokens if tok not in allowed]
    if invalid:
        raise ValueError(f"Unsupported value(s) {invalid}; expected subset of {list(allowed)}")
    # Preserve order while deduplicating
    seen: set[str] = set()
    ordered: list[str] = []
    for tok in tokens:
        if tok not in seen:
            seen.add(tok)
            ordered.append(tok)
    return ordered


def main(argv: list[str] | None = None) -> int:
    parser = argparse.ArgumentParser(
        description="Capture deterministic light/dark visual acceptance screenshots for IELTS Workbench."
    )
    parser.add_argument(
        "--out-dir",
        type=Path,
        default=None,
        help="Destination directory for captured PNGs + manifest.json (default: artifacts/visual-qa/<timestamp>)",
    )
    parser.add_argument(
        "--sizes",
        default=",".join(DEFAULT_SIZES),
        help="Comma-separated window sizes (default: 1280x820,1024x680)",
    )
    parser.add_argument(
        "--appearances",
        default=",".join(DEFAULT_APPEARANCES),
        help="Comma-separated appearances: light,dark (default: light,dark)",
    )
    parser.add_argument(
        "--scenes",
        default="all",
        help=f"Comma-separated scenes or 'all' (available: {','.join(ALL_SCENES)})",
    )
    parser.add_argument(
        "--mode",
        choices=("auto", "batch", "live"),
        default="auto",
        help=(
            "Capture mode: 'auto' uses fast IELTS_CAPTURE_DIR batch for native views + "
            "live screencapture for practice/capture-sheet/clip-popover; "
            "'batch' runs all scenes via IELTS_CAPTURE_DIR; "
            "'live' runs every scene via live dist/IELTSWorkbench.app + screencapture."
        ),
    )
    parser.add_argument(
        "--binary",
        type=Path,
        default=None,
        help="Optional explicit path to IELTSWorkbench executable or .app bundle",
    )
    parser.add_argument(
        "--source-db",
        type=Path,
        default=DEFAULT_SOURCE_DB,
        help=f"Source SQLite DB to clone read-only (default: {DEFAULT_SOURCE_DB})",
    )
    parser.add_argument(
        "--speaking-fixture",
        type=Path,
        default=DEFAULT_SPEAKING_FIXTURE,
        help=f"Speaking session JSON fixture to seed into isolated DB (default: {DEFAULT_SPEAKING_FIXTURE})",
    )
    parser.add_argument(
        "--capture-fixture",
        type=Path,
        default=DEFAULT_CAPTURE_FIXTURE,
        help=f"CaptureSheet JSON fixture for capture-sheet scene (default: {DEFAULT_CAPTURE_FIXTURE})",
    )
    parser.add_argument(
        "--force-seed-speaking",
        action="store_true",
        help="Insert the fixture Speaking session even if source DB already has speaking_sessions",
    )
    parser.add_argument(
        "--practice-settle",
        type=float,
        default=3.5,
        help="Seconds to wait for WKWebView + KoolearnPurifier CSS in live practice scene (default: 3.5)",
    )
    parser.add_argument(
        "--live-settle",
        type=float,
        default=1.5,
        help="Seconds to wait for non-practice live scenes before screencapture (default: 1.5)",
    )
    parser.add_argument(
        "--batch-timeout",
        type=float,
        default=60.0,
        help="Timeout in seconds per (appearance, size) batch invocation (default: 60)",
    )
    parser.add_argument(
        "--keep-temp-db",
        action="store_true",
        help="Preserve the isolated temporary DB directory on exit for inspection",
    )
    parser.add_argument(
        "--prepare-db-only",
        action="store_true",
        help="Only prepare & verify the isolated temp DB + Speaking seed, print JSON summary, and exit",
    )
    parser.add_argument(
        "--dry-run",
        action="store_true",
        help="Print the exact planned isolated DB + env-var invocations without launching the app",
    )
    parser.add_argument(
        "--allow-partial",
        action="store_true",
        help="Exit 0 even if some scenes fail or are missing",
    )
    args = parser.parse_args(argv)

    sizes = [s.strip().lower() for s in args.sizes.split(",") if s.strip()]
    for s in sizes:
        parse_size(s)
    appearances = _parse_csv_choice(args.appearances, DEFAULT_APPEARANCES)
    scenes = _parse_csv_choice(args.scenes, ALL_SCENES, allow_all=True)

    if args.out_dir is not None:
        out_dir = args.out_dir.expanduser().resolve()
    else:
        stamp = datetime.now().strftime("%Y%m%d_%H%M%S")
        out_dir = (REPO_ROOT / "artifacts" / "visual-qa" / stamp).resolve()

    temp_root = Path(tempfile.mkdtemp(prefix="ielts_visual_qa_"))
    try:
        temp_db, db_summary = prepare_isolated_visual_db(
            temp_root / "db",
            source_db=args.source_db.expanduser().resolve(),
            source_attachments=args.source_db.expanduser().resolve().parent / "attachments",
            speaking_fixture=args.speaking_fixture.expanduser().resolve(),
            force_seed_speaking=args.force_seed_speaking,
        )

        if args.prepare_db_only:
            print(json.dumps(db_summary, ensure_ascii=False, indent=2))
            return 0

        binary_path = resolve_app_binary(args.binary)
        capture_fixture = args.capture_fixture.expanduser().resolve()

        # Partition scenes according to --mode
        if args.mode == "batch":
            batch_scenes = list(scenes)
            live_scenes: list[str] = []
        elif args.mode == "live":
            batch_scenes = []
            live_scenes = list(scenes)
        else:
            batch_scenes = [s for s in scenes if s in BATCH_SCENES]
            live_scenes = [s for s in scenes if s in LIVE_SCENES]

        if args.dry_run:
            plan = {
                "binary": str(binary_path),
                "out_dir": str(out_dir),
                "mode": args.mode,
                "sizes": sizes,
                "appearances": appearances,
                "batch_scenes": batch_scenes,
                "live_scenes": live_scenes,
                "isolated_db": db_summary,
            }
            print(json.dumps(plan, ensure_ascii=False, indent=2))
            return 0

        out_dir.mkdir(parents=True, exist_ok=True)
        probe_script = temp_root / "window_probe.swift"
        probe_script.write_text(_WINDOW_PROBE_SWIFT, encoding="utf-8")

        all_records: list[CaptureRecord] = []
        total_start = time.monotonic()

        for appearance in appearances:
            for size in sizes:
                subdir = out_dir / f"{appearance}_{size}"
                print(f"==> [{appearance} | {size}] -> {subdir}")

                if batch_scenes:
                    print(f"    batch ({len(batch_scenes)} scenes): {', '.join(batch_scenes)}")
                    batch_records = run_batch_capture(
                        binary_path=binary_path,
                        db_path=temp_db,
                        subdir=subdir,
                        appearance=appearance,
                        size=size,
                        scenes=batch_scenes,
                        capture_fixture=capture_fixture,
                        timeout_sec=args.batch_timeout,
                    )
                    for rec in batch_records:
                        dim = f"{rec.pixel_width}x{rec.pixel_height}" if rec.status == "ok" else rec.error
                        print(f"      - {rec.scene:18s} [{rec.status}] {dim}")
                    all_records.extend(batch_records)

                for live_scene in live_scenes:
                    settle = args.practice_settle if live_scene == "practice" else args.live_settle
                    print(f"    live  ({live_scene}, settle={settle:.1f}s)...")
                    rec = run_live_scene_capture(
                        binary_path=binary_path,
                        db_path=temp_db,
                        subdir=subdir,
                        appearance=appearance,
                        size=size,
                        scene=live_scene,
                        capture_fixture=capture_fixture,
                        probe_script=probe_script,
                        settle_sec=settle,
                    )
                    dim = f"{rec.pixel_width}x{rec.pixel_height}" if rec.status == "ok" else rec.error
                    print(f"      - {rec.scene:18s} [{rec.status}] {dim}")
                    all_records.append(rec)

        total_elapsed_ms = int((time.monotonic() - total_start) * 1000)
        ok_count = sum(1 for r in all_records if r.status == "ok")
        failed_count = len(all_records) - ok_count

        manifest = {
            "generated_at": datetime.now().isoformat(timespec="seconds"),
            "binary": str(binary_path),
            "mode": args.mode,
            "sizes": sizes,
            "appearances": appearances,
            "scenes": scenes,
            "isolated_db": db_summary,
            "summary": {
                "total": len(all_records),
                "ok": ok_count,
                "failed": failed_count,
                "elapsed_ms": total_elapsed_ms,
            },
            "captures": [asdict(r) for r in all_records],
        }
        manifest_path = out_dir / "manifest.json"
        manifest_path.write_text(json.dumps(manifest, ensure_ascii=False, indent=2), encoding="utf-8")

        print(
            f"\nDone: {ok_count}/{len(all_records)} screenshots captured in {total_elapsed_ms / 1000:.1f}s."
        )
        print(f"Manifest: {manifest_path}")
        return 0 if (failed_count == 0 or args.allow_partial) else 1
    finally:
        if args.keep_temp_db:
            print(f"Kept isolated temp directory: {temp_root}")
        else:
            shutil.rmtree(temp_root, ignore_errors=True)


if __name__ == "__main__":
    sys.exit(main())
