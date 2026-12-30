#!/usr/bin/env python3
from __future__ import annotations

import argparse
import json
import math
import os
import shutil
import sqlite3
import struct
import subprocess
import sys
import tempfile
import time
import zlib
from collections.abc import Sequence
from contextlib import closing
from dataclasses import asdict, dataclass
from datetime import datetime
from pathlib import Path
from typing import Any

_SCRIPTS_DIR = Path(__file__).resolve().parent
if str(_SCRIPTS_DIR) not in sys.path:
    sys.path.insert(0, str(_SCRIPTS_DIR))

from _common import (
    REPO_ROOT,
    StaleBinaryError,
    check_binary_freshness,
    collect_git_metadata,
    compile_window_probe,
    resolve_app_binary as _common_resolve_app_binary,
    strip_stale_app_env,
    write_window_probe_script,
)

DEFAULT_SOURCE_DB = REPO_ROOT / "data" / "ielts.db"
DEFAULT_SOURCE_ATTACHMENTS = REPO_ROOT / "data" / "attachments"
DEFAULT_SPEAKING_FIXTURE = REPO_ROOT / "tests" / "fixtures" / "speaking_session_sample.json"
DEFAULT_CAPTURE_FIXTURE = REPO_ROOT / "tests" / "fixtures" / "koolearn_listening_capture.json"
INIT_DB_SCRIPT = REPO_ROOT / "scripts" / "init_db.py"

DEFAULT_SIZES: tuple[str, ...] = ("1280x820", "1024x680")
DEFAULT_APPEARANCES: tuple[str, ...] = ("light", "dark")

BATCH_SCENES: tuple[str, ...] = (
    "dashboard",
    "settings",
    "review-listening", "review-listening-cards",
    "review-reading", "review-reading-cards",
    "review-writing", "review-speaking",
    "clips", "clips-hover", "clips-sprint", "clips-sprint-revealed",
    "menu-debug", "menu-clips-scope", "menu-practice-more",
)
LIVE_SCENES: tuple[str, ...] = ("practice", "capture-sheet", "clip-popover")
ALL_SCENES: tuple[str, ...] = (BATCH_SCENES[0], *LIVE_SCENES, *BATCH_SCENES[1:])

MENU_DEBUG_SCENES: frozenset[str] = frozenset({"menu-debug", "menu-clips-scope", "menu-practice-more"})
MULTI_WINDOW_SCENES: frozenset[str] = frozenset({"capture-sheet", *MENU_DEBUG_SCENES})

ERR_PERMISSION_DENIED = "permission_denied"
ERR_WINDOW_NOT_FOUND = "window_not_found"
ERR_SCREENCAPTURE_FAILED = "screencapture_failed"
ERR_BLANK_FRAME = "blank_frame"
DEFAULT_MIN_PIXEL_STDDEV = 1.5

_LIVE_SCENE_ENV: dict[str, dict[str, str]] = {
    "dashboard": {"IELTS_INITIAL_TAB": "dashboard"},
    "settings": {"IELTS_INITIAL_TAB": "settings"},
    "practice": {"IELTS_INITIAL_TAB": "practice", "IELTS_PURE_MODE": "1", "IELTS_PRACTICE_TAB": "cambridge"},
    "capture-sheet": {"IELTS_INITIAL_TAB": "practice", "IELTS_PURE_MODE": "1"},
    "clip-popover": {"IELTS_INITIAL_TAB": "practice", "IELTS_PURE_MODE": "1", "IELTS_PREVIEW_CLIP_POPOVER": "1"},
    "review-listening": {"IELTS_INITIAL_TAB": "review", "IELTS_INITIAL_REVIEW": "listening"},
    "review-listening-cards": {"IELTS_INITIAL_TAB": "review", "IELTS_INITIAL_REVIEW": "listening"},
    "review-reading": {"IELTS_INITIAL_TAB": "review", "IELTS_INITIAL_REVIEW": "reading"},
    "review-reading-cards": {"IELTS_INITIAL_TAB": "review", "IELTS_INITIAL_REVIEW": "reading"},
    "review-writing": {"IELTS_INITIAL_TAB": "review", "IELTS_INITIAL_REVIEW": "writing"},
    "review-speaking": {"IELTS_INITIAL_TAB": "review", "IELTS_INITIAL_REVIEW": "speaking"},
    "clips": {"IELTS_INITIAL_TAB": "clips"},
    "clips-hover": {"IELTS_INITIAL_TAB": "clips"},
    "clips-sprint": {"IELTS_INITIAL_TAB": "clips", "IELTS_INITIAL_CLIPS_SPRINT": "1"},
    "clips-sprint-revealed": {"IELTS_INITIAL_TAB": "clips", "IELTS_INITIAL_CLIPS_SPRINT": "1"},
    "menu-debug": {"IELTS_INITIAL_TAB": "review", "IELTS_INITIAL_REVIEW": "listening", "IELTS_MENU_DEBUG": "1", "IELTS_INITIAL_MENU_DEBUG": "1"},
    "menu-clips-scope": {"IELTS_INITIAL_TAB": "clips", "IELTS_MENU_DEBUG": "1", "IELTS_INITIAL_MENU_DEBUG": "1"},
    "menu-practice-more": {"IELTS_INITIAL_TAB": "practice", "IELTS_PURE_MODE": "1", "IELTS_MENU_DEBUG": "1", "IELTS_INITIAL_MENU_DEBUG": "1"},
}

_PART2_CUE_BULLETS: tuple[str, ...] = (
    "You should say:",
    "- what the product is",
    "- when and how you started using it",
    "- what features make it useful in daily life",
    "- and explain how it has made your life or studies easier",
)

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
    error_category: str = ""
    pixel_stddev: float | None = None

def default_ui_capture_dir(now: datetime | None = None) -> Path:
    ts = (now or datetime.now()).strftime("%Y%m%d-%H%M%S")
    return (REPO_ROOT / "artifacts" / f"{ts}-ui-capture").resolve()

def parse_size(raw: str) -> tuple[int, int]:
    cleaned = raw.strip().lower()
    if "x" not in cleaned:
        raise ValueError(f"Invalid size '{raw}': expected '<width>x<height>', e.g. '1280x820'")
    width, height = (int(p) for p in cleaned.split("x", 1))
    if width < 640 or height < 480:
        raise ValueError(f"Window size too small: {width}x{height} (minimum 640x480)")
    return width, height

def parse_png_dimensions(path: Path) -> tuple[int, int]:
    header = path.read_bytes()[:24]
    if len(header) < 24 or header[:8] != b"\x89PNG\r\n\x1a\n" or header[12:16] != b"IHDR":
        raise ValueError(f"Not a valid PNG file: {path}")
    width, height = struct.unpack(">II", header[16:24])
    return int(width), int(height)

def _paeth_predictor(a: int, b: int, c: int) -> int:
    p = a + b - c
    pa, pb, pc = abs(p - a), abs(p - b), abs(p - c)
    if pa <= pb and pa <= pc:
        return a
    return b if pb <= pc else c

def _channel_max_stddev(channels: list[list[int]]) -> float:
    max_std = 0.0
    for vals in channels:
        n = len(vals)
        if n <= 1:
            continue
        mean = sum(vals) / n
        var = sum((v - mean) ** 2 for v in vals) / n
        max_std = max(max_std, math.sqrt(var))
    return max_std

def _decode_bmp_stddev(bmp_bytes: bytes) -> float | None:
    if len(bmp_bytes) < 54 or bmp_bytes[:2] != b"BM":
        return None
    pixel_offset = struct.unpack_from("<I", bmp_bytes, 10)[0]
    width = struct.unpack_from("<i", bmp_bytes, 18)[0]
    height = abs(struct.unpack_from("<i", bmp_bytes, 22)[0])
    bpp = struct.unpack_from("<H", bmp_bytes, 28)[0]
    compression = struct.unpack_from("<I", bmp_bytes, 30)[0]
    if width <= 0 or height <= 0 or bpp not in (24, 32) or compression not in (0, 3):
        return None
    bytes_per_px = bpp // 8
    stride = ((width * bytes_per_px + 3) // 4) * 4
    if pixel_offset + stride * height > len(bmp_bytes):
        return None
    r_vals: list[int] = []
    g_vals: list[int] = []
    b_vals: list[int] = []
    for y in range(height):
        row_start = pixel_offset + y * stride
        for x in range(width):
            idx = row_start + x * bytes_per_px
            b_vals.append(bmp_bytes[idx])
            g_vals.append(bmp_bytes[idx + 1])
            r_vals.append(bmp_bytes[idx + 2])
    return _channel_max_stddev([r_vals, g_vals, b_vals])

def _decode_png_stddev_pure_python(raw: bytes) -> float:
    if len(raw) < 33 or raw[:8] != b"\x89PNG\r\n\x1a\n":
        raise ValueError("Invalid PNG header")
    pos = 8
    width = height = bit_depth = color_type = interlace = 0
    idat_parts: list[bytes] = []
    while pos + 8 <= len(raw):
        chunk_len, chunk_type = struct.unpack_from(">I4s", raw, pos)
        pos += 8
        chunk_data = raw[pos : pos + chunk_len]
        pos += chunk_len + 4  # skip CRC
        if chunk_type == b"IHDR" and len(chunk_data) >= 13:
            width, height, bit_depth, color_type, _, _, interlace = struct.unpack(">IIBBBBB", chunk_data[:13])
        elif chunk_type == b"IDAT":
            idat_parts.append(chunk_data)
        elif chunk_type == b"IEND":
            break
    if width <= 0 or height <= 0 or not idat_parts:
        raise ValueError("PNG missing IHDR or IDAT")
    if bit_depth != 8 or interlace != 0 or color_type not in (0, 2, 4, 6):
        raise ValueError(f"Unsupported PNG format for pure-Python decoder (depth={bit_depth}, color={color_type}, interlace={interlace})")

    bpp = {0: 1, 2: 3, 4: 2, 6: 4}[color_type]
    row_bytes = width * bpp
    try:
        decompressed = zlib.decompress(b"".join(idat_parts))
    except zlib.error as exc:
        raise ValueError(f"Corrupt PNG IDAT stream: {exc}") from exc
    expected_len = height * (1 + row_bytes)
    if len(decompressed) < expected_len:
        raise ValueError(f"Truncated PNG IDAT data ({len(decompressed)} < {expected_len})")

    channels: list[list[int]] = [[] for _ in range(1 if color_type in (0, 4) else 3)]
    prev_row = bytearray(row_bytes)
    row_step = max(1, height // 64)
    col_step = max(1, width // 64)
    offset = 0
    for y in range(height):
        flt = decompressed[offset]
        offset += 1
        cur = bytearray(decompressed[offset : offset + row_bytes])
        offset += row_bytes
        if flt == 1:
            for i in range(bpp, row_bytes):
                cur[i] = (cur[i] + cur[i - bpp]) & 0xFF
        elif flt == 2:
            for i in range(row_bytes):
                cur[i] = (cur[i] + prev_row[i]) & 0xFF
        elif flt == 3:
            for i in range(row_bytes):
                left = cur[i - bpp] if i >= bpp else 0
                cur[i] = (cur[i] + ((left + prev_row[i]) >> 1)) & 0xFF
        elif flt == 4:
            for i in range(row_bytes):
                a = cur[i - bpp] if i >= bpp else 0
                b = prev_row[i]
                c = prev_row[i - bpp] if i >= bpp else 0
                cur[i] = (cur[i] + _paeth_predictor(a, b, c)) & 0xFF
        elif flt != 0:
            raise ValueError(f"Unknown PNG filter byte: {flt}")

        if y % row_step == 0:
            n_ch = len(channels)
            for x in range(0, width, col_step):
                px = x * bpp
                for ch in range(n_ch):
                    channels[ch].append(cur[px + ch])
        prev_row = cur
    return _channel_max_stddev(channels)

def compute_png_pixel_stddev(path: Path) -> float:
    width, height = parse_png_dimensions(path)
    if width * height > 65536 and sys.platform == "darwin" and Path("/usr/bin/sips").is_file():
        with tempfile.TemporaryDirectory(prefix="ielts_png_var_") as td:
            bmp_out = Path(td) / "thumb.bmp"
            res = subprocess.run(
                ["/usr/bin/sips", "-z", "64", "64", "-s", "format", "bmp", str(path), "--out", str(bmp_out)],
                capture_output=True, text=True, timeout=10,
            )
            if res.returncode == 0 and bmp_out.is_file():
                std = _decode_bmp_stddev(bmp_out.read_bytes())
                if std is not None and std >= DEFAULT_MIN_PIXEL_STDDEV:
                    return round(std, 3)
    return round(_decode_png_stddev_pure_python(path.read_bytes()), 3)

def compute_png_pixel_stddevs_batch(
    paths: Sequence[Path],
    *,
    dimensions: dict[Path, tuple[int, int]] | None = None,
) -> tuple[dict[Path, float], dict[Path, str]]:
    results: dict[Path, float] = {}
    errors: dict[Path, str] = {}
    large_paths: list[Path] = []
    fallback_paths: list[Path] = []
    can_use_sips = sys.platform == "darwin" and Path("/usr/bin/sips").is_file()

    for path in paths:
        try:
            width, height = dimensions[path] if (dimensions and path in dimensions) else parse_png_dimensions(path)
        except ValueError as exc:
            errors[path] = str(exc)
            continue
        if width * height > 65536 and can_use_sips:
            large_paths.append(path)
        else:
            fallback_paths.append(path)

    if large_paths:
        with tempfile.TemporaryDirectory(prefix="ielts_png_var_") as td:
            td_path = Path(td)
            seen_stems: set[str] = set()
            batch_candidates: list[Path] = []
            for path in large_paths:
                if path.stem not in seen_stems:
                    seen_stems.add(path.stem)
                    batch_candidates.append(path)
            if len(batch_candidates) == 1:
                only = batch_candidates[0]
                sips_cmd = [
                    "/usr/bin/sips", "-z", "64", "64", "-s", "format", "bmp",
                    str(only), "--out", str(td_path / f"{only.stem}.bmp"),
                ]
            else:
                sips_cmd = [
                    "/usr/bin/sips", "-z", "64", "64", "-s", "format", "bmp",
                    *(str(p) for p in batch_candidates),
                    "--out", str(td_path),
                ]
            try:
                res = subprocess.run(
                    sips_cmd,
                    capture_output=True, text=True,
                    timeout=max(15, 5 * len(batch_candidates)),
                )
            except (OSError, subprocess.SubprocessError):
                res = None
            if res is not None and res.returncode == 0:
                for path in batch_candidates:
                    bmp_out = td_path / f"{path.stem}.bmp"
                    if bmp_out.is_file():
                        std = _decode_bmp_stddev(bmp_out.read_bytes())
                        if std is not None and std >= DEFAULT_MIN_PIXEL_STDDEV:
                            results[path] = round(std, 3)

        for path in large_paths:
            if path not in results:
                fallback_paths.append(path)

    for path in fallback_paths:
        try:
            results[path] = round(_decode_png_stddev_pure_python(path.read_bytes()), 3)
        except ValueError as exc:
            errors[path] = str(exc)

    return results, errors

def check_png_blank_frame(path: Path, *, min_stddev: float = DEFAULT_MIN_PIXEL_STDDEV) -> tuple[bool, float]:
    stddev = compute_png_pixel_stddev(path)
    return (stddev < min_stddev), stddev

def resolve_app_binary(
    explicit: Path | None = None,
    *,
    allow_stale: bool = False,
    check_freshness: bool = True,
) -> Path:
    return _common_resolve_app_binary(
        explicit,
        config="auto",
        repo_root=REPO_ROOT,
        check_freshness=check_freshness,
        allow_stale=allow_stale,
    )

def _clone_directory_isolated(src: Path, dst: Path) -> None:
    if not src.is_dir():
        return
    dst.parent.mkdir(parents=True, exist_ok=True)
    if sys.platform == "darwin":
        if subprocess.run(["/bin/cp", "-cR", str(src), str(dst)], capture_output=True, text=True).returncode == 0:
            return
    shutil.copytree(src, dst, dirs_exist_ok=True)

def _enrich_part2_cue_card(question_text: str) -> str:
    trimmed = question_text.strip()
    return trimmed if (not trimmed or "\n" in trimmed) else "\n".join([trimmed, *_PART2_CUE_BULLETS])

def seed_speaking_session(
    db_path: Path,
    fixture_path: Path = DEFAULT_SPEAKING_FIXTURE,
    *,
    force: bool = False,
) -> dict[str, Any]:
    sample = json.loads(fixture_path.read_text(encoding="utf-8"))
    with closing(sqlite3.connect(str(db_path), timeout=5.0)) as conn:
        conn.execute("PRAGMA foreign_keys = ON;")
        conn.execute("PRAGMA busy_timeout = 5000;")

        existing = int(conn.execute("SELECT COUNT(*) FROM speaking_sessions;").fetchone()[0])
        if existing > 0 and not force:
            return {"seeded": False, "existing_speaking_sessions": existing}

        scores = {k: float(sample[f"{k}_score"]) for k in ("fc", "lr", "gra", "p")}
        band = float(sample["band_overall"])
        review_payload = sample.get("review") or {}
        review_json = json.dumps(review_payload, ensure_ascii=False, separators=(",", ":")) if review_payload else ""
        session_id = int(
            conn.execute(
                """
                INSERT INTO speaking_sessions (
                    practiced_date, topic_title, part_scope, status, band_overall,
                    fc_score, lr_score, gra_score, p_score, review_json
                ) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?);
                """,
                (
                    sample["practiced_date"], sample["topic_title"], sample.get("part_scope", "full"),
                    sample.get("status", "graded"), band,
                    scores["fc"], scores["lr"], scores["gra"], scores["p"], review_json,
                ),
            ).lastrowid
        )

        turns = sample.get("turns", [])
        conn.executemany(
            """
            INSERT INTO speaking_turns (
                session_id, part, turn_order, examiner_question, user_transcript,
                analysis_json, model_answer_text
            ) VALUES (?, ?, ?, ?, ?, ?, ?);
            """,
            [
                (
                    session_id, int(t["part"]), int(t["turn_order"]),
                    _enrich_part2_cue_card(str(t["examiner_question"])) if int(t["part"]) == 2 else str(t["examiner_question"]),
                    str(t["user_transcript"]),
                    json.dumps(t["analysis"], ensure_ascii=False, separators=(",", ":")) if t.get("analysis") else "",
                    str(t.get("model_answer_text", "")),
                )
                for t in turns
            ],
        )

        conn.commit()
        return {"seeded": True, "speaking_session_id": session_id, "turns_inserted": len(turns)}

def prepare_isolated_visual_db(
    work_dir: Path,
    *,
    source_db: Path = DEFAULT_SOURCE_DB,
    source_attachments: Path = DEFAULT_SOURCE_ATTACHMENTS,
    speaking_fixture: Path = DEFAULT_SPEAKING_FIXTURE,
    force_seed_speaking: bool = False,
) -> tuple[Path, dict[str, Any]]:
    work_dir.mkdir(parents=True, exist_ok=True)
    temp_db = work_dir / "ielts.db"
    used_source = source_db.is_file()

    if used_source:
        shutil.copy2(source_db, temp_db)
        for suffix in ("-wal", "-shm"):
            sidecar = Path(f"{source_db}{suffix}")
            if sidecar.is_file():
                shutil.copy2(sidecar, Path(f"{temp_db}{suffix}"))
        with closing(sqlite3.connect(str(temp_db), timeout=5.0)) as conn:
            conn.execute("PRAGMA wal_checkpoint(TRUNCATE);")
    else:
        env = {**os.environ, "IELTS_DB_PATH": str(temp_db)}
        res = subprocess.run([sys.executable, str(INIT_DB_SCRIPT)], env=env, cwd=str(REPO_ROOT), capture_output=True, text=True, timeout=15)
        if res.returncode != 0:
            raise RuntimeError(f"Failed to initialize fallback temp DB via init_db.py:\n{res.stdout}\n{res.stderr}")

    temp_attachments = work_dir / "attachments"
    if source_attachments.is_dir():
        _clone_directory_isolated(source_attachments, temp_attachments)

    seed_info = seed_speaking_session(temp_db, fixture_path=speaking_fixture, force=force_seed_speaking)

    with closing(sqlite3.connect(str(temp_db), timeout=5.0)) as conn:
        tables = [
            row[0]
            for row in conn.execute("SELECT name FROM sqlite_master WHERE type='table' AND name NOT LIKE 'sqlite_%';").fetchall()
        ]
        counts = {t: int(conn.execute(f"SELECT COUNT(*) FROM {t};").fetchone()[0]) for t in sorted(tables)}

    return temp_db, {
        "db_path": str(temp_db),
        "cloned_from_production": used_source,
        "attachments_cloned": temp_attachments.is_dir(),
        "speaking_seed": seed_info,
        "table_counts": counts,
    }

def _base_capture_env(db_path: Path, appearance: str, size: str) -> dict[str, str]:
    env = strip_stale_app_env()
    env.update({"IELTS_DB_PATH": str(db_path), "IELTS_APPEARANCE": appearance, "IELTS_CAPTURE_SIZE": size})
    return env

def build_batch_env(
    *,
    db_path: Path,
    capture_dir: Path,
    appearance: str,
    size: str,
    scenes: list[str],
    capture_fixture: Path = DEFAULT_CAPTURE_FIXTURE,
) -> dict[str, str]:
    env = _base_capture_env(db_path, appearance, size)
    env["IELTS_CAPTURE_DIR"] = str(capture_dir)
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
    scene_vars = _LIVE_SCENE_ENV.get(scene)
    if scene_vars is None:
        raise ValueError(f"Unsupported scene: {scene}")
    env = _base_capture_env(db_path, appearance, size)
    env.update(scene_vars)
    if scene == "capture-sheet":
        env["IELTS_PREVIEW_CAPTURE_FIXTURE"] = str(capture_fixture)
    return env

def _classify_screencapture_failure(stderr_text: str, *, screen_capture_access: bool) -> str:
    if not screen_capture_access:
        return ERR_PERMISSION_DENIED
    lowered = (stderr_text or "").lower()
    if any(tok in lowered for tok in ("not permitted", "permission denied", "screen recording", "tcc", "authorization", "denied")):
        return ERR_PERMISSION_DENIED
    return ERR_SCREENCAPTURE_FAILED

def _prepare_window_probe_cmd(work_dir: Path) -> list[str]:
    swiftc_bin = Path("/usr/bin/swiftc")
    if swiftc_bin.is_file() and os.access(swiftc_bin, os.X_OK):
        try:
            probe_bin = compile_window_probe(work_dir, filename="window_probe", timeout=30.0)
            if probe_bin is not None:
                return [str(probe_bin)]
        except (OSError, subprocess.SubprocessError):
            pass
    probe_script = write_window_probe_script(work_dir)
    return ["/usr/bin/swift", str(probe_script)]

def preflight_live_capture(probe_cmd: Sequence[str], temp_dir: Path) -> dict[str, Any]:
    result: dict[str, Any] = {
        "checked": True,
        "ok": False,
        "category": "",
        "reason": "",
        "screen_capture_access": False,
        "has_display": False,
        "gui_session": False,
        "on_console": False,
        "screen_locked": False,
        "onscreen_window_count": 0,
        "screencapture_probe_ok": False,
    }
    screencapture_bin = Path("/usr/sbin/screencapture")
    if not (screencapture_bin.is_file() and os.access(screencapture_bin, os.X_OK)):
        result["category"] = ERR_SCREENCAPTURE_FAILED
        result["reason"] = f"macOS screencapture binary not found or not executable: {screencapture_bin}"
        return result

    try:
        res = subprocess.run(
            [*probe_cmd, "--preflight"],
            capture_output=True, text=True, timeout=15,
        )
    except Exception as exc:
        result["category"] = ERR_SCREENCAPTURE_FAILED
        result["reason"] = f"Live window-probe preflight failed to execute: {exc}"
        return result

    if res.returncode != 0:
        result["category"] = ERR_SCREENCAPTURE_FAILED
        result["reason"] = f"Live window-probe preflight exited {res.returncode}: {(res.stderr or res.stdout).strip()}"
        return result

    try:
        info = json.loads(res.stdout.strip() or "{}")
    except json.JSONDecodeError:
        result["category"] = ERR_SCREENCAPTURE_FAILED
        result["reason"] = f"Live window-probe preflight returned invalid JSON: {res.stdout.strip()[:200]}"
        return result

    has_access = bool(info.get("screen_capture_access", False))
    has_display = bool(info.get("has_display", False))
    gui_session = bool(info.get("gui_session", False))
    on_console = bool(info.get("on_console", False))
    screen_locked = bool(info.get("screen_locked", False))
    onscreen_count = int(info.get("onscreen_window_count", 0) or 0)
    result.update({
        "screen_capture_access": has_access,
        "has_display": has_display,
        "gui_session": gui_session,
        "on_console": on_console,
        "screen_locked": screen_locked,
        "onscreen_window_count": onscreen_count,
    })

    if not has_access:
        result["category"] = ERR_PERMISSION_DENIED
        result["reason"] = (
            "Screen Recording permission is not granted (CGPreflightScreenCaptureAccess() == false). "
            "Enable Screen Recording for your terminal/IDE in System Settings -> Privacy & Security -> Screen & System Audio Recording."
        )
        return result

    if screen_locked:
        result["category"] = ERR_SCREENCAPTURE_FAILED
        result["reason"] = "GUI session screen is locked (CGSSessionScreenIsLocked=true); screencapture cannot capture live windows."
        return result

    if not has_display or not gui_session:
        result["category"] = ERR_SCREENCAPTURE_FAILED
        result["reason"] = f"No active GUI display/window-server session available (has_display={has_display}, gui_session={gui_session})."
        return result

    probe_png = temp_dir / "preflight_probe.png"
    probe_png.unlink(missing_ok=True)
    try:
        sc = subprocess.run(
            [str(screencapture_bin), "-x", "-R", "0,0,1,1", str(probe_png)],
            capture_output=True, text=True, timeout=10,
        )
        if sc.returncode != 0 or not probe_png.is_file():
            err_text = (sc.stderr or sc.stdout or "").strip()
            cat = _classify_screencapture_failure(err_text, screen_capture_access=has_access)
            result["category"] = cat
            result["reason"] = (
                f"Pre-flight screencapture probe failed (exit={sc.returncode})"
                + (f": {err_text}" if err_text else ": could not create image from display/rect.")
            )
            return result
        try:
            parse_png_dimensions(probe_png)
        except ValueError as exc:
            result["category"] = ERR_SCREENCAPTURE_FAILED
            result["reason"] = f"Pre-flight screencapture produced invalid PNG: {exc}"
            return result
    except Exception as exc:
        result["category"] = ERR_SCREENCAPTURE_FAILED
        result["reason"] = f"Pre-flight screencapture probe error: {exc}"
        return result
    finally:
        probe_png.unlink(missing_ok=True)

    result["ok"] = True
    result["screencapture_probe_ok"] = True
    return result

def _probe_windows(probe_cmd: Sequence[str], pid: int, *, activate: bool = False) -> dict[str, Any]:
    cmd = [*probe_cmd, str(pid), *(["--activate"] if activate else [])]
    res = subprocess.run(cmd, capture_output=True, text=True, timeout=10)
    if res.returncode != 0:
        return {"screen_capture_access": False, "windows": [], "stderr": res.stderr.strip()}
    try:
        return json.loads(res.stdout.strip() or "{}")
    except json.JSONDecodeError:
        return {"screen_capture_access": False, "windows": [], "raw": res.stdout.strip()}

def _wait_for_app_windows(
    probe_cmd: Sequence[str],
    proc: subprocess.Popen[str],
    *,
    timeout_sec: float = 12.0,
) -> tuple[bool, list[dict[str, Any]]]:
    if proc.poll() is not None:
        return False, []
    timeout_ms = max(100, int(timeout_sec * 1000))
    cmd = [*probe_cmd, "wait", str(proc.pid), str(timeout_ms)]
    try:
        wait_proc = subprocess.Popen(cmd, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
    except OSError:
        return False, []

    deadline = time.monotonic() + timeout_sec + 3.0
    try:
        while True:
            if proc.poll() is not None:
                return False, []
            remaining = deadline - time.monotonic()
            if remaining <= 0:
                break
            try:
                wait_proc.wait(timeout=min(0.05, remaining))
                break
            except subprocess.TimeoutExpired:
                continue
    finally:
        if wait_proc.poll() is None:
            wait_proc.terminate()
            try:
                wait_proc.wait(timeout=2.0)
            except subprocess.TimeoutExpired:
                wait_proc.kill()
                wait_proc.wait(timeout=2.0)

    if proc.poll() is not None:
        return False, []
    info = _probe_windows(probe_cmd, proc.pid)
    has_access = bool(info.get("screen_capture_access", False))
    windows = info.get("windows", [])
    if any(w.get("w", 0) >= 600 and w.get("h", 0) >= 400 for w in windows):
        return has_access, windows
    return has_access, []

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
    unsupported = [s for s in scenes if s not in BATCH_SCENES]
    if unsupported:
        raise ValueError(
            f"Live-only scene(s) cannot run in batch mode: {', '.join(unsupported)}. "
            "Use '--mode live' or '--mode auto'."
        )
    subdir.mkdir(parents=True, exist_ok=True)
    for scene in scenes:
        (subdir / f"{scene}.png").unlink(missing_ok=True)
    env = build_batch_env(
        db_path=db_path, capture_dir=subdir, appearance=appearance, size=size,
        scenes=scenes, capture_fixture=capture_fixture,
    )

    def _rec(scene: str, status: str, elapsed_ms: int, **kw: Any) -> CaptureRecord:
        return CaptureRecord(
            scene=scene, appearance=appearance, size=size, mode="batch",
            path=str(subdir / f"{scene}.png"), status=status, elapsed_ms=elapsed_ms, **kw,
        )

    started = time.monotonic()
    try:
        proc = subprocess.run([str(binary_path)], env=env, cwd=str(REPO_ROOT), capture_output=True, text=True, timeout=timeout_sec)
    except subprocess.TimeoutExpired:
        elapsed_ms = int((time.monotonic() - started) * 1000)
        msg = (
            f"Batch capture timed out after {timeout_sec:.0f}s "
            "(verify Role B wired `IELTS_CAPTURE_DIR` / `IELTS_CAPTURE_SCENES` to auto-exit)."
        )
        return [_rec(s, "timeout", elapsed_ms, error=msg, error_category="timeout") for s in scenes]

    elapsed_ms = int((time.monotonic() - started) * 1000)
    err_tail = (proc.stderr or proc.stdout or "").strip()[-300:]
    existing_dims: dict[Path, tuple[int, int]] = {}
    existing_bytes: dict[Path, int] = {}
    invalid_errors: dict[Path, str] = {}
    valid_paths: list[Path] = []
    for scene in scenes:
        png_path = subdir / f"{scene}.png"
        if png_path.is_file() and png_path.stat().st_size > 1024:
            existing_bytes[png_path] = png_path.stat().st_size
            try:
                existing_dims[png_path] = parse_png_dimensions(png_path)
                valid_paths.append(png_path)
            except ValueError as exc:
                invalid_errors[png_path] = str(exc)

    stddevs, decode_errors = compute_png_pixel_stddevs_batch(valid_paths, dimensions=existing_dims)
    invalid_errors.update(decode_errors)

    records: list[CaptureRecord] = []
    for scene in scenes:
        png_path = subdir / f"{scene}.png"
        if png_path in existing_bytes:
            if png_path in invalid_errors:
                records.append(_rec(scene, "error", elapsed_ms, error=invalid_errors[png_path], error_category="invalid_png"))
                continue
            pw, ph = existing_dims[png_path]
            stddev = stddevs[png_path]
            file_bytes = existing_bytes[png_path]
            if stddev < DEFAULT_MIN_PIXEL_STDDEV:
                records.append(
                    _rec(
                        scene, ERR_BLANK_FRAME, elapsed_ms,
                        pixel_width=pw, pixel_height=ph, file_bytes=file_bytes,
                        pixel_stddev=stddev, error_category=ERR_BLANK_FRAME,
                        error=f"[{ERR_BLANK_FRAME}] Captured PNG appears blank/solid (pixel_stddev={stddev:.3f} < {DEFAULT_MIN_PIXEL_STDDEV}).",
                    )
                )
            else:
                records.append(_rec(scene, "ok", elapsed_ms, pixel_width=pw, pixel_height=ph, file_bytes=file_bytes, pixel_stddev=stddev))
        else:
            msg = f"Expected PNG not produced by batch run (exit={proc.returncode})." + (f" Output: {err_tail}" if err_tail else "")
            records.append(_rec(scene, "missing", elapsed_ms, error=msg.strip(), error_category="missing"))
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
    probe_cmd: Sequence[str],
    settle_sec: float,
) -> CaptureRecord:
    subdir.mkdir(parents=True, exist_ok=True)
    out_png = subdir / f"{scene}.png"
    out_png.unlink(missing_ok=True)
    env = build_live_env(db_path=db_path, appearance=appearance, size=size, scene=scene, capture_fixture=capture_fixture)
    started = time.monotonic()

    def _rec(status: str, **kw: Any) -> CaptureRecord:
        return CaptureRecord(
            scene=scene, appearance=appearance, size=size, mode="live", path=str(out_png),
            status=status, elapsed_ms=int((time.monotonic() - started) * 1000), **kw,
        )

    proc = subprocess.Popen([str(binary_path)], env=env, cwd=str(REPO_ROOT), stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True)
    try:
        has_access, windows = _wait_for_app_windows(probe_cmd, proc, timeout_sec=12.0)
        if not windows:
            if not has_access and proc.poll() is None:
                return _rec(
                    ERR_PERMISSION_DENIED,
                    error_category=ERR_PERMISSION_DENIED,
                    error=f"[{ERR_PERMISSION_DENIED}] Screen Recording permission is not granted (CGPreflightScreenCaptureAccess() == false).",
                )
            return _rec(
                ERR_WINDOW_NOT_FOUND,
                error_category=ERR_WINDOW_NOT_FOUND,
                error=f"[{ERR_WINDOW_NOT_FOUND}] App window did not appear within 12s (pid={proc.pid}, exit={proc.poll()}).",
            )
        if not has_access:
            return _rec(
                ERR_PERMISSION_DENIED,
                error_category=ERR_PERMISSION_DENIED,
                error=f"[{ERR_PERMISSION_DENIED}] Screen Recording permission is not granted (CGPreflightScreenCaptureAccess() == false).",
            )

        time.sleep(max(0.2, settle_sec))
        use_rect = scene in MULTI_WINDOW_SCENES
        probe_after = _probe_windows(probe_cmd, proc.pid, activate=use_rect)
        live_windows = probe_after.get("windows", []) or windows
        if use_rect:
            time.sleep(0.25)
            probe_after = _probe_windows(probe_cmd, proc.pid, activate=False)
            live_windows = probe_after.get("windows", []) or live_windows

        if not live_windows:
            return _rec(
                ERR_WINDOW_NOT_FOUND,
                error_category=ERR_WINDOW_NOT_FOUND,
                error=f"[{ERR_WINDOW_NOT_FOUND}] Target app window disappeared before screencapture (pid={proc.pid}, exit={proc.poll()}).",
            )

        main_win = max(live_windows, key=lambda w: w.get("w", 0) * w.get("h", 0))
        wid = int(main_win["wid"])
        single_cmd = ["/usr/sbin/screencapture", "-x", "-o", "-l", str(wid), str(out_png)]
        if use_rect or len(live_windows) > 1:
            min_x = min(int(w["x"]) for w in live_windows)
            min_y = min(int(w["y"]) for w in live_windows)
            max_x = max(int(w["x"]) + int(w["w"]) for w in live_windows)
            max_y = max(int(w["y"]) + int(w["h"]) for w in live_windows)
            sc_cmd = ["/usr/sbin/screencapture", "-x", "-R", f"{min_x},{min_y},{max_x - min_x},{max_y - min_y}", str(out_png)]
        else:
            sc_cmd = single_cmd

        sc = subprocess.run(sc_cmd, capture_output=True, text=True, timeout=15)
        if sc.returncode != 0 or not out_png.is_file() or out_png.stat().st_size <= 1024:
            fallback = subprocess.run(single_cmd, capture_output=True, text=True, timeout=15)
            if fallback.returncode != 0 or not out_png.is_file() or out_png.stat().st_size <= 1024:
                combined_err = f"{sc.stderr.strip()} / {fallback.stderr.strip()}".strip(" /")
                cat = _classify_screencapture_failure(
                    combined_err,
                    screen_capture_access=bool(probe_after.get("screen_capture_access", has_access)),
                )
                return _rec(
                    cat,
                    error_category=cat,
                    error=f"[{cat}] screencapture failed: {combined_err or 'no valid PNG created'}",
                )

        try:
            pw, ph = parse_png_dimensions(out_png)
            is_blank, stddev = check_png_blank_frame(out_png)
        except ValueError as exc:
            return _rec(
                ERR_SCREENCAPTURE_FAILED,
                error_category=ERR_SCREENCAPTURE_FAILED,
                error=f"[{ERR_SCREENCAPTURE_FAILED}] screencapture wrote invalid PNG: {exc}",
            )
        if is_blank:
            return _rec(
                ERR_BLANK_FRAME,
                pixel_width=pw, pixel_height=ph, file_bytes=out_png.stat().st_size,
                pixel_stddev=stddev, error_category=ERR_BLANK_FRAME,
                error=f"[{ERR_BLANK_FRAME}] Captured PNG appears blank/solid (pixel_stddev={stddev:.3f} < {DEFAULT_MIN_PIXEL_STDDEV}).",
            )
        return _rec("ok", pixel_width=pw, pixel_height=ph, file_bytes=out_png.stat().st_size, pixel_stddev=stddev)
    finally:
        if proc.poll() is None:
            proc.terminate()
            try:
                proc.wait(timeout=3.0)
            except subprocess.TimeoutExpired:
                proc.kill()
                proc.wait(timeout=2.0)

def _parse_csv_choice(raw: str, allowed: tuple[str, ...], *, allow_all: bool = False) -> list[str]:
    tokens = [tok.strip().lower() for tok in raw.split(",") if tok.strip()]
    if allow_all and (not tokens or tokens == ["all"]):
        return list(allowed)
    invalid = [tok for tok in tokens if tok not in allowed]
    if invalid:
        raise ValueError(f"Unsupported value(s) {invalid}; expected subset of {list(allowed)}")
    return list(dict.fromkeys(tokens))

def resolve_mode_scenes(raw_scenes: str, mode: str) -> tuple[list[str], list[str], list[str]]:
    tokens = [tok.strip().lower() for tok in raw_scenes.split(",") if tok.strip()]
    is_all = (not tokens) or (tokens == ["all"])
    if mode == "batch":
        if is_all:
            batch_scenes = list(BATCH_SCENES)
            return batch_scenes, batch_scenes, []
        scenes = _parse_csv_choice(raw_scenes, ALL_SCENES, allow_all=False)
        live_only = [s for s in scenes if s not in BATCH_SCENES]
        if live_only:
            raise ValueError(
                f"Scene(s) {live_only} only support '--mode live' (or '--mode auto'), not '--mode batch'. "
                f"Supported batch scenes: {', '.join(BATCH_SCENES)}"
            )
        return scenes, list(scenes), []

    scenes = _parse_csv_choice(raw_scenes, ALL_SCENES, allow_all=True)
    if mode == "live":
        return scenes, [], list(scenes)
    batch_scenes = [s for s in scenes if s in BATCH_SCENES]
    live_scenes = [s for s in scenes if s in LIVE_SCENES]
    return scenes, batch_scenes, live_scenes

def main(argv: list[str] | None = None) -> int:
    parser = argparse.ArgumentParser(description="Capture deterministic light/dark visual acceptance screenshots for IELTS Workbench.")
    parser.add_argument("--out-dir", type=Path, default=None, help="Output directory for PNGs + manifest.json (default: artifacts/<timestamp>-ui-capture)")
    parser.add_argument("--sizes", default=",".join(DEFAULT_SIZES), help="Comma-separated window sizes (default: 1280x820,1024x680)")
    parser.add_argument("--appearances", default=",".join(DEFAULT_APPEARANCES), help="Comma-separated appearances: light,dark (default: light,dark)")
    parser.add_argument("--scenes", default="all", help=f"Comma-separated scenes or 'all' (available: {','.join(ALL_SCENES)})")
    parser.add_argument("--mode", choices=("auto", "batch", "live"), default="auto", help="Capture mode: 'auto' (batch native + live web), 'batch', or 'live'.")
    parser.add_argument("--binary", type=Path, default=None, help="Explicit path to IELTSWorkbench executable or .app bundle")
    parser.add_argument("--source-db", type=Path, default=DEFAULT_SOURCE_DB, help=f"Source SQLite DB to clone read-only (default: {DEFAULT_SOURCE_DB})")
    parser.add_argument("--speaking-fixture", type=Path, default=DEFAULT_SPEAKING_FIXTURE, help=f"Speaking session JSON fixture (default: {DEFAULT_SPEAKING_FIXTURE})")
    parser.add_argument("--capture-fixture", type=Path, default=DEFAULT_CAPTURE_FIXTURE, help=f"CaptureSheet JSON fixture (default: {DEFAULT_CAPTURE_FIXTURE})")
    parser.add_argument("--force-seed-speaking", action="store_true", help="Insert fixture Speaking session even if source DB already has speaking_sessions")
    parser.add_argument("--practice-settle", type=float, default=3.5, help="Seconds to wait for WKWebView + Purifier in live practice scene (default: 3.5)")
    parser.add_argument("--live-settle", type=float, default=1.5, help="Seconds to wait for non-practice live scenes (default: 1.5)")
    parser.add_argument("--batch-timeout", type=float, default=60.0, help="Timeout seconds per (appearance, size) batch invocation (default: 60)")
    parser.add_argument("--keep-temp-db", action="store_true", help="Preserve isolated temp DB directory on exit")
    parser.add_argument("--prepare-db-only", action="store_true", help="Only prepare & verify isolated temp DB + Speaking seed, print JSON, and exit")
    parser.add_argument("--dry-run", action="store_true", help="Print planned isolated DB + invocations without launching the app")
    parser.add_argument("--allow-stale", action="store_true", help="Allow running against a dist .app bundle whose IELTSGitSHA differs from git HEAD")
    parser.add_argument("--allow-partial", action="store_true", help="Exit 0 even if some scenes fail or are missing")
    args = parser.parse_args(argv)

    try:
        sizes = [s.strip().lower() for s in args.sizes.split(",") if s.strip()]
        if not sizes:
            raise ValueError("At least one window size must be specified via --sizes")
        for s in sizes:
            parse_size(s)
        appearances = _parse_csv_choice(args.appearances, DEFAULT_APPEARANCES)
        scenes, batch_scenes, live_scenes = resolve_mode_scenes(args.scenes, args.mode)
    except ValueError as exc:
        print(f"Error: {exc}", file=sys.stderr)
        return 2

    git_meta = collect_git_metadata()
    out_dir = (
        args.out_dir.expanduser().resolve()
        if args.out_dir is not None
        else default_ui_capture_dir()
    )
    temp_root = Path(tempfile.mkdtemp(prefix="ielts_visual_qa_"))
    try:
        src_db = args.source_db.expanduser().resolve()
        temp_db, db_summary = prepare_isolated_visual_db(
            temp_root / "db",
            source_db=src_db,
            source_attachments=src_db.parent / "attachments",
            speaking_fixture=args.speaking_fixture.expanduser().resolve(),
            force_seed_speaking=args.force_seed_speaking,
        )
        if args.prepare_db_only:
            print(json.dumps(db_summary, ensure_ascii=False, indent=2))
            return 0

        try:
            binary_path = resolve_app_binary(args.binary, allow_stale=args.allow_stale)
        except StaleBinaryError as exc:
            print(f"Error: {exc}", file=sys.stderr)
            return 2
        freshness = check_binary_freshness(binary_path, repo_root=REPO_ROOT, allow_stale=True)
        capture_fixture = args.capture_fixture.expanduser().resolve()

        if args.dry_run:
            plan = {
                "git_commit": git_meta["git_commit"],
                "git_dirty": git_meta["git_dirty"],
                "binary": str(binary_path), "binary_freshness": freshness,
                "out_dir": str(out_dir), "mode": args.mode,
                "sizes": sizes, "appearances": appearances,
                "batch_scenes": batch_scenes, "live_scenes": live_scenes, "isolated_db": db_summary,
            }
            print(json.dumps(plan, ensure_ascii=False, indent=2))
            return 0

        out_dir.mkdir(parents=True, exist_ok=True)
        probe_cmd: list[str] | None = None
        live_preflight: dict[str, Any] | None = None
        if live_scenes:
            probe_cmd = _prepare_window_probe_cmd(temp_root)
            print("==> Running pre-flight screen capture availability probe for live scenes...")
            live_preflight = preflight_live_capture(probe_cmd, temp_root)
            if live_preflight["ok"]:
                print(
                    f"    preflight [ok] screen_capture_access={live_preflight['screen_capture_access']} "
                    f"onscreen_windows={live_preflight['onscreen_window_count']}"
                )
            else:
                print(
                    f"    preflight [{live_preflight['category']}] {live_preflight['reason']}",
                    file=sys.stderr,
                )

        all_records: list[CaptureRecord] = []
        total_start = time.monotonic()

        def _log_records(recs: list[CaptureRecord]) -> None:
            for rec in recs:
                detail = f"{rec.pixel_width}x{rec.pixel_height}" if rec.status == "ok" else rec.error
                print(f"      - {rec.scene:18s} [{rec.status}] {detail}")
            all_records.extend(recs)

        for appearance in appearances:
            for size in sizes:
                subdir = out_dir / f"{appearance}_{size}"
                print(f"==> [{appearance} | {size}] -> {subdir}")
                if batch_scenes:
                    print(f"    batch ({len(batch_scenes)} scenes): {', '.join(batch_scenes)}")
                    _log_records(
                        run_batch_capture(
                            binary_path=binary_path, db_path=temp_db, subdir=subdir,
                            appearance=appearance, size=size, scenes=batch_scenes,
                            capture_fixture=capture_fixture, timeout_sec=args.batch_timeout,
                        )
                    )
                for live_scene in live_scenes:
                    if live_preflight is not None and not live_preflight["ok"]:
                        cat = str(live_preflight.get("category") or ERR_SCREENCAPTURE_FAILED)
                        reason = str(live_preflight.get("reason") or "Live screen capture pre-flight probe failed.")
                        _log_records([
                            CaptureRecord(
                                scene=live_scene,
                                appearance=appearance,
                                size=size,
                                mode="live",
                                path=str(subdir / f"{live_scene}.png"),
                                status=cat,
                                elapsed_ms=0,
                                error=f"[{cat}] {reason}",
                                error_category=cat,
                            )
                        ])
                        continue
                    assert probe_cmd is not None
                    settle = args.practice_settle if live_scene == "practice" else args.live_settle
                    print(f"    live  ({live_scene}, settle={settle:.1f}s)...")
                    _log_records([
                        run_live_scene_capture(
                            binary_path=binary_path, db_path=temp_db, subdir=subdir,
                            appearance=appearance, size=size, scene=live_scene,
                            capture_fixture=capture_fixture, probe_cmd=probe_cmd, settle_sec=settle,
                        )
                    ])

        total_elapsed_ms = int((time.monotonic() - total_start) * 1000)
        ok_count = sum(1 for r in all_records if r.status == "ok")
        failed_count = len(all_records) - ok_count
        status_counts: dict[str, int] = {}
        error_category_counts: dict[str, int] = {}
        for rec in all_records:
            status_counts[rec.status] = status_counts.get(rec.status, 0) + 1
            if rec.error_category:
                error_category_counts[rec.error_category] = error_category_counts.get(rec.error_category, 0) + 1

        manifest = {
            "generated_at": datetime.now().isoformat(timespec="seconds"),
            "git_commit": git_meta["git_commit"],
            "git_commit_short": git_meta["git_commit_short"],
            "git_branch": git_meta["git_branch"],
            "git_dirty": git_meta["git_dirty"],
            "binary": str(binary_path), "binary_freshness": freshness,
            "mode": args.mode, "sizes": sizes,
            "appearances": appearances, "scenes": scenes, "isolated_db": db_summary,
            "live_preflight": live_preflight,
            "summary": {
                "total": len(all_records), "ok": ok_count, "failed": failed_count,
                "elapsed_ms": total_elapsed_ms,
                "by_status": status_counts,
                "error_categories": error_category_counts,
            },
            "captures": [asdict(r) for r in all_records],
        }
        manifest_path = out_dir / "manifest.json"
        manifest_path.write_text(json.dumps(manifest, ensure_ascii=False, indent=2), encoding="utf-8")
        print(f"\nDone: {ok_count}/{len(all_records)} screenshots captured in {total_elapsed_ms / 1000:.1f}s.")
        print(f"Manifest: {manifest_path}")
        if not all_records:
            print("Error: No screenshots were scheduled or captured.", file=sys.stderr)
            return 1
        return 0 if (failed_count == 0 or args.allow_partial) else 1
    finally:
        if args.keep_temp_db:
            print(f"Kept isolated temp directory: {temp_root}")
        else:
            shutil.rmtree(temp_root, ignore_errors=True)

if __name__ == "__main__":
    sys.exit(main())
