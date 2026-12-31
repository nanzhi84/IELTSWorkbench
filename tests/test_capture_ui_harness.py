from __future__ import annotations

import hashlib
import json
import os
import plistlib
import shutil
import sqlite3
import struct
import subprocess
import sys
import zlib
from pathlib import Path
from typing import Any

from conftest import FIXTURES_DIR, REPO_ROOT, init_db, open_conn

CAPTURE_SCRIPT = REPO_ROOT / "scripts" / "capture_ui_screenshots.py"
SPEAKING_FIXTURE = FIXTURES_DIR / "speaking_session_sample.json"


def _run_capture_cli(
    args: list[str],
    *,
    extra_env: dict[str, str] | None = None,
    timeout: float = 25.0,
) -> subprocess.CompletedProcess[str]:
    env = os.environ.copy()
    if extra_env:
        env.update(extra_env)
    return subprocess.run(
        [sys.executable, str(CAPTURE_SCRIPT), *args],
        cwd=str(REPO_ROOT),
        env=env,
        capture_output=True,
        text=True,
        timeout=timeout,
    )


def _parse_leading_json(stdout: str) -> dict[str, Any]:
    obj, _ = json.JSONDecoder().raw_decode(stdout.lstrip())
    assert isinstance(obj, dict)
    return obj


def _head_short_sha() -> str:
    res = subprocess.run(
        ["git", "rev-parse", "--short=12", "HEAD"],
        cwd=str(REPO_ROOT),
        capture_output=True,
        text=True,
        timeout=10,
    )
    assert res.returncode == 0, res.stderr
    return res.stdout.strip()


def _make_png(width: int, height: int, rgb_fn: Any, *, pad_bytes: int = 1200) -> bytes:
    def _chunk(ctype: bytes, data: bytes) -> bytes:
        crc = zlib.crc32(ctype + data) & 0xFFFFFFFF
        return struct.pack(">I", len(data)) + ctype + data + struct.pack(">I", crc)

    ihdr = struct.pack(">IIBBBBB", width, height, 8, 2, 0, 0, 0)
    raw_rows = bytearray()
    for y in range(height):
        raw_rows.append(0)  # Filter None
        for x in range(width):
            r, g, b = rgb_fn(x, y)
            raw_rows.extend((r, g, b))
    idat = zlib.compress(bytes(raw_rows))
    chunks = [b"\x89PNG\r\n\x1a\n", _chunk(b"IHDR", ihdr), _chunk(b"IDAT", idat)]
    if pad_bytes > 0:
        chunks.append(_chunk(b"tEXt", b"Comment\x00" + (b"x" * pad_bytes)))
    chunks.append(_chunk(b"IEND", b""))
    return b"".join(chunks)


def _make_stub_app_bundle(bundle_dir: Path, *, git_sha: str, executable_body: str = "#!/bin/sh\nexit 0\n") -> Path:
    exe = bundle_dir / "Contents" / "MacOS" / "IELTSWorkbench"
    exe.parent.mkdir(parents=True, exist_ok=True)
    exe.write_text(executable_body, encoding="utf-8")
    exe.chmod(0o755)
    plist_path = bundle_dir / "Contents" / "Info.plist"
    plist_path.write_bytes(plistlib.dumps({"IELTSGitSHA": git_sha}))
    return bundle_dir


class TestIsolatedVisualDatabase:
    def test_clones_db_and_attachments_and_seeds_speaking_without_touching_source(self, tmp_path: Path) -> None:
        prod_dir = tmp_path / "prod"
        prod_dir.mkdir()
        prod_db = prod_dir / "ielts.db"
        init_db(prod_db, timeout=15.0)

        prod_img = prod_dir / "attachments" / "images" / "chart_sample.png"
        prod_img.parent.mkdir(parents=True)
        prod_img.write_bytes(b"\x89PNG\r\n\x1a\nfake-chart-bytes")

        with open_conn(prod_db) as conn:
            conn.execute(
                "INSERT INTO practice_logs (practiced_date, skill, test_name, raw_score, band_score) "
                "VALUES ('2026-12-05', 'reading', '剑16 Test 1 Passage 1', 11, NULL);"
            )
            conn.commit()

        before_sha = hashlib.sha256(prod_db.read_bytes()).hexdigest()
        before_mtime = prod_db.stat().st_mtime_ns

        res = _run_capture_cli(
            [
                "--prepare-db-only",
                "--keep-temp-db",
                "--source-db", str(prod_db),
                "--speaking-fixture", str(SPEAKING_FIXTURE),
            ],
            timeout=20.0,
        )
        assert res.returncode == 0, f"stdout:\n{res.stdout}\nstderr:\n{res.stderr}"
        summary = _parse_leading_json(res.stdout)
        temp_db = Path(summary["db_path"])
        temp_root = temp_db.parent.parent

        try:
            assert hashlib.sha256(prod_db.read_bytes()).hexdigest() == before_sha
            assert prod_db.stat().st_mtime_ns == before_mtime
            with sqlite3.connect(f"file:{prod_db}?mode=ro", uri=True) as src_conn:
                assert src_conn.execute("SELECT COUNT(*) FROM speaking_sessions;").fetchone()[0] == 0

            assert temp_db.is_file()
            assert summary["cloned_from_production"] is True
            assert summary["attachments_cloned"] is True
            assert summary["speaking_seed"]["seeded"] is True
            assert summary["table_counts"]["speaking_sessions"] == 1
            assert summary["table_counts"]["speaking_turns"] == 3
            assert summary["table_counts"]["practice_logs"] == 1

            with open_conn(temp_db) as conn:
                assert conn.execute("PRAGMA foreign_key_check;").fetchall() == []
                p2_prompt = conn.execute("SELECT examiner_question FROM speaking_turns WHERE part = 2;").fetchone()[0]
                assert "You should say:" in p2_prompt and "\n- " in p2_prompt

                session_id = summary["speaking_seed"]["speaking_session_id"]
                speaking_row = conn.execute(
                    "SELECT status, band_overall, fc_score, lr_score, gra_score, p_score, review_json "
                    "FROM speaking_sessions WHERE id = ?;",
                    (session_id,),
                ).fetchone()
                assert speaking_row is not None
                assert speaking_row[:6] == ("graded", 6.5, 7.0, 7.0, 6.0, 6.0)
                review_obj = json.loads(speaking_row[6])
                assert review_obj.get("schema_version") == 1 and review_obj.get("executive_diagnosis")
                turn_rows = conn.execute(
                    "SELECT analysis_json, model_answer_text FROM speaking_turns WHERE session_id = ? ORDER BY part, turn_order;",
                    (session_id,),
                ).fetchall()
                assert len(turn_rows) == 3
                assert all(json.loads(r[0]).get("schema_version") == 1 and r[1] for r in turn_rows)

            cloned_img = temp_db.parent / "attachments" / "images" / "chart_sample.png"
            assert cloned_img.is_file() and not cloned_img.is_symlink()
            assert cloned_img.read_bytes() == prod_img.read_bytes()

            second = _run_capture_cli(
                [
                    "--prepare-db-only",
                    "--source-db", str(temp_db),
                    "--speaking-fixture", str(SPEAKING_FIXTURE),
                ],
                timeout=20.0,
            )
            assert second.returncode == 0, second.stderr
            second_summary = _parse_leading_json(second.stdout)
            assert second_summary["speaking_seed"]["seeded"] is False
            assert second_summary["speaking_seed"]["existing_speaking_sessions"] == 1
        finally:
            shutil.rmtree(temp_root, ignore_errors=True)


class TestCaptureEnvProtocolAndHelpers:
    def test_dry_run_validates_sizes_routes_all_scenes_and_enforces_freshness_gate(self, tmp_path: Path) -> None:
        prod_db = tmp_path / "source.db"
        init_db(prod_db, timeout=15.0)
        head_short = _head_short_sha()

        stale_bundle = _make_stub_app_bundle(tmp_path / "Stale.app", git_sha="000000000000")
        fresh_bundle = _make_stub_app_bundle(tmp_path / "Fresh.app", git_sha=f"{head_short}-dirty")

        for bad_size in ("bad", "320x200"):
            res_bad = _run_capture_cli(
                [
                    "--dry-run",
                    "--sizes", bad_size,
                    "--binary", str(fresh_bundle),
                    "--source-db", str(prod_db),
                ],
                timeout=15.0,
            )
            assert res_bad.returncode == 2, f"Expected exit 2 for --sizes {bad_size}, got {res_bad.returncode}"

        res_stale = _run_capture_cli(
            [
                "--dry-run",
                "--mode", "batch",
                "--scenes", "dashboard",
                "--binary", str(stale_bundle),
                "--source-db", str(prod_db),
            ],
            timeout=15.0,
        )
        assert res_stale.returncode == 2, f"Stale app bundle must be rejected with exit 2, got {res_stale.returncode}"
        assert "--allow-stale" in res_stale.stderr

        res_allowed = _run_capture_cli(
            [
                "--dry-run",
                "--mode", "batch",
                "--scenes", "dashboard",
                "--binary", str(stale_bundle),
                "--source-db", str(prod_db),
                "--allow-stale",
            ],
            timeout=15.0,
        )
        assert res_allowed.returncode == 0, res_allowed.stderr
        allowed_plan = _parse_leading_json(res_allowed.stdout)
        assert Path(allowed_plan["binary"]) == (stale_bundle / "Contents" / "MacOS" / "IELTSWorkbench").resolve()

        res_fresh = _run_capture_cli(
            [
                "--dry-run",
                "--mode", "auto",
                "--scenes", "all",
                "--sizes", "1280x820,1024X680",
                "--binary", str(fresh_bundle),
                "--source-db", str(prod_db),
            ],
            timeout=15.0,
        )
        assert res_fresh.returncode == 0, res_fresh.stderr
        plan = _parse_leading_json(res_fresh.stdout)
        assert plan["sizes"] == ["1280x820", "1024x680"]
        assert plan["appearances"] == ["light", "dark"]
        expected_r2 = {
            "settings",
            "review-listening-cards",
            "review-reading-cards",
            "clips-sprint-revealed",
            "clips-hover",
            "menu-clips-scope",
            "menu-practice-more",
        }
        assert expected_r2.issubset(set(plan["batch_scenes"]))
        assert set(plan["live_scenes"]) == {"practice", "capture-sheet", "clip-popover"}

    def test_batch_capture_protocol_png_dimensions_and_blank_frame_variance_end_to_end(self, tmp_path: Path) -> None:
        prod_db = tmp_path / "batch_src.db"
        init_db(prod_db, timeout=15.0)

        textured_path = tmp_path / "fixture_textured.png"
        solid_path = tmp_path / "fixture_solid.png"
        textured_path.write_bytes(
            _make_png(64, 48, lambda x, y: (240, 240, 245) if (x + y) % 2 == 0 else (28, 32, 42))
        )
        solid_path.write_bytes(_make_png(32, 32, lambda _x, _y: (255, 255, 255)))
        env_dump_path = tmp_path / "received_env.json"

        stub_body = (
            f"#!{sys.executable}\n"
            "import json, os, shutil\n"
            "from pathlib import Path\n"
            f"Path({str(env_dump_path)!r}).write_text(json.dumps({{k: v for k, v in os.environ.items() if k.startswith('IELTS_')}}), encoding='utf-8')\n"
            "out_dir = Path(os.environ['IELTS_CAPTURE_DIR'])\n"
            "out_dir.mkdir(parents=True, exist_ok=True)\n"
            f"shutil.copyfile({str(textured_path)!r}, out_dir / 'dashboard.png')\n"
            f"shutil.copyfile({str(solid_path)!r}, out_dir / 'settings.png')\n"
            "(out_dir / 'menu-debug.png').write_bytes(b'not-a-valid-png' * 120)\n"
        )
        stub_bundle = _make_stub_app_bundle(
            tmp_path / "StubWorkbench.app",
            git_sha=f"{_head_short_sha()}-dirty",
            executable_body=stub_body,
        )

        out_dir = tmp_path / "captures"
        res_strict = _run_capture_cli(
            [
                "--mode", "batch",
                "--appearances", "dark",
                "--sizes", "1024x680",
                "--scenes", "dashboard,settings,menu-debug",
                "--out-dir", str(out_dir),
                "--source-db", str(prod_db),
                "--binary", str(stub_bundle),
            ],
            extra_env={"IELTS_DASHBOARD_SKILL": "reading"},
            timeout=20.0,
        )
        assert res_strict.returncode == 1, f"Expected exit 1 when blank/invalid frames occur without --allow-partial:\n{res_strict.stdout}\n{res_strict.stderr}"

        received_env = json.loads(env_dump_path.read_text(encoding="utf-8"))
        assert received_env["IELTS_APPEARANCE"] == "dark"
        assert received_env["IELTS_CAPTURE_SIZE"] == "1024x680"
        assert received_env["IELTS_CAPTURE_SCENES"] == "dashboard,settings,menu-debug"
        assert received_env["IELTS_MENU_DEBUG"] == "1"
        assert received_env["IELTS_CAPTURE_DIR"] == str(out_dir / "dark_1024x680")
        assert Path(received_env["IELTS_DB_PATH"]).resolve() != prod_db.resolve()
        assert "IELTS_DASHBOARD_SKILL" not in received_env

        manifest = json.loads((out_dir / "manifest.json").read_text(encoding="utf-8"))
        by_scene = {rec["scene"]: rec for rec in manifest["captures"]}
        assert by_scene["dashboard"]["status"] == "ok"
        assert by_scene["dashboard"]["pixel_width"] == 64
        assert by_scene["dashboard"]["pixel_height"] == 48
        assert by_scene["dashboard"]["pixel_stddev"] > 50.0

        assert by_scene["settings"]["status"] == "blank_frame"
        assert by_scene["settings"]["error_category"] == "blank_frame"
        assert by_scene["settings"]["pixel_width"] == 32
        assert by_scene["settings"]["pixel_height"] == 32
        assert by_scene["settings"]["pixel_stddev"] == 0.0

        assert by_scene["menu-debug"]["status"] == "error"
        assert by_scene["menu-debug"]["error_category"] == "invalid_png"

        # Passing --allow-partial exits 0 even with blank/invalid scenes
        res_partial = _run_capture_cli(
            [
                "--mode", "batch",
                "--appearances", "dark",
                "--sizes", "1024x680",
                "--scenes", "dashboard,settings,menu-debug",
                "--out-dir", str(tmp_path / "captures_partial"),
                "--source-db", str(prod_db),
                "--binary", str(stub_bundle),
                "--allow-partial",
            ],
            timeout=20.0,
        )
        assert res_partial.returncode == 0, res_partial.stderr

    def test_batch_capture_mixed_large_small_blank_and_corrupt_pngs_without_window_probe(self, tmp_path: Path) -> None:
        prod_db = tmp_path / "batch_mixed.db"
        init_db(prod_db, timeout=15.0)

        def _make_corrupt_idat_png(width: int, height: int) -> bytes:
            def _chunk(ctype: bytes, data: bytes) -> bytes:
                crc = zlib.crc32(ctype + data) & 0xFFFFFFFF
                return struct.pack(">I", len(data)) + ctype + data + struct.pack(">I", crc)

            ihdr = struct.pack(">IIBBBBB", width, height, 8, 2, 0, 0, 0)
            bad_idat = b"corrupt-zlib-payload" * 80
            return b"".join([b"\x89PNG\r\n\x1a\n", _chunk(b"IHDR", ihdr), _chunk(b"IDAT", bad_idat), _chunk(b"IEND", b"")])

        large_valid = tmp_path / "large_valid.png"
        large_blank = tmp_path / "large_blank.png"
        small_valid = tmp_path / "small_valid.png"
        small_blank = tmp_path / "small_blank.png"
        large_corrupt_idat = tmp_path / "large_corrupt_idat.png"

        large_valid.write_bytes(
            _make_png(300, 240, lambda x, y: (240, 240, 245) if ((x // 8) + (y // 8)) % 2 == 0 else (28, 32, 42))
        )
        large_blank.write_bytes(_make_png(300, 240, lambda _x, _y: (248, 248, 248)))
        small_valid.write_bytes(
            _make_png(64, 48, lambda x, y: (230, 235, 240) if (x + y) % 2 == 0 else (20, 25, 35))
        )
        small_blank.write_bytes(_make_png(32, 32, lambda _x, _y: (255, 255, 255)))
        large_corrupt_idat.write_bytes(_make_corrupt_idat_png(300, 240))

        stub_body = (
            f"#!{sys.executable}\n"
            "import os, shutil\n"
            "from pathlib import Path\n"
            "out_dir = Path(os.environ['IELTS_CAPTURE_DIR'])\n"
            "out_dir.mkdir(parents=True, exist_ok=True)\n"
            "scenes = [s for s in os.environ['IELTS_CAPTURE_SCENES'].split(',') if s]\n"
            "mapping = {\n"
            f"    'dashboard': {str(large_valid)!r},\n"
            f"    'settings': {str(large_blank)!r},\n"
            f"    'clips': {str(small_valid)!r},\n"
            f"    'clips-hover': {str(small_blank)!r},\n"
            f"    'review-writing': {str(large_corrupt_idat)!r},\n"
            "}\n"
            "for scene in scenes:\n"
            "    if scene in mapping:\n"
            "        shutil.copyfile(mapping[scene], out_dir / f'{scene}.png')\n"
            "    elif scene == 'menu-debug':\n"
            "        (out_dir / 'menu-debug.png').write_bytes(b'not-a-valid-png' * 120)\n"
        )
        stub_bundle = _make_stub_app_bundle(
            tmp_path / "StubMixed.app",
            git_sha=f"{_head_short_sha()}-dirty",
            executable_body=stub_body,
        )

        # Case 1: valid large + blank large + small valid + small blank + corrupt-header
        # Exercises the batched sips happy path on macOS and verifies batch-only skips window_probe.
        out_dir = tmp_path / "captures_mixed"
        res_mixed = _run_capture_cli(
            [
                "--mode", "batch",
                "--appearances", "light",
                "--sizes", "1024x680",
                "--scenes", "dashboard,settings,clips,clips-hover,menu-debug",
                "--out-dir", str(out_dir),
                "--source-db", str(prod_db),
                "--binary", str(stub_bundle),
                "--keep-temp-db",
            ],
            timeout=25.0,
        )
        kept_line = next((ln for ln in res_mixed.stdout.splitlines() if ln.startswith("Kept isolated temp directory: ")), "")
        assert kept_line, f"Expected kept temp dir line in stdout:\n{res_mixed.stdout}"
        kept_temp_root = Path(kept_line.split("Kept isolated temp directory: ", 1)[1].strip())
        try:
            assert not (kept_temp_root / "window_probe").exists()
            assert not (kept_temp_root / "window_probe.swift").exists()
        finally:
            shutil.rmtree(kept_temp_root, ignore_errors=True)

        assert res_mixed.returncode == 1
        manifest = json.loads((out_dir / "manifest.json").read_text(encoding="utf-8"))
        assert manifest["live_preflight"] is None
        by_scene = {rec["scene"]: rec for rec in manifest["captures"]}
        assert by_scene["dashboard"]["status"] == "ok"
        assert (by_scene["dashboard"]["pixel_width"], by_scene["dashboard"]["pixel_height"]) == (300, 240)
        assert by_scene["dashboard"]["pixel_stddev"] > 50.0

        assert by_scene["settings"]["status"] == "blank_frame"
        assert by_scene["settings"]["error_category"] == "blank_frame"
        assert (by_scene["settings"]["pixel_width"], by_scene["settings"]["pixel_height"]) == (300, 240)
        assert by_scene["settings"]["pixel_stddev"] == 0.0

        assert by_scene["clips"]["status"] == "ok"
        assert (by_scene["clips"]["pixel_width"], by_scene["clips"]["pixel_height"]) == (64, 48)
        assert by_scene["clips"]["pixel_stddev"] > 50.0

        assert by_scene["clips-hover"]["status"] == "blank_frame"
        assert by_scene["clips-hover"]["error_category"] == "blank_frame"
        assert by_scene["clips-hover"]["pixel_stddev"] == 0.0

        assert by_scene["menu-debug"]["status"] == "error"
        assert by_scene["menu-debug"]["error_category"] == "invalid_png"

        # Case 2: large corrupt-IDAT PNG mixed with valid/blank large sibling scenes
        # Verifies per-file fallback isolates corrupt IDAT without breaking sibling scenes.
        out_fallback = tmp_path / "captures_fallback"
        res_fallback = _run_capture_cli(
            [
                "--mode", "batch",
                "--appearances", "light",
                "--sizes", "1024x680",
                "--scenes", "dashboard,settings,review-writing",
                "--out-dir", str(out_fallback),
                "--source-db", str(prod_db),
                "--binary", str(stub_bundle),
                "--allow-partial",
            ],
            timeout=25.0,
        )
        assert res_fallback.returncode == 0, res_fallback.stderr
        fb_manifest = json.loads((out_fallback / "manifest.json").read_text(encoding="utf-8"))
        fb_by_scene = {rec["scene"]: rec for rec in fb_manifest["captures"]}
        assert fb_by_scene["dashboard"]["status"] == "ok"
        assert fb_by_scene["dashboard"]["pixel_stddev"] > 50.0
        assert fb_by_scene["settings"]["status"] == "blank_frame"
        assert fb_by_scene["settings"]["error_category"] == "blank_frame"
        assert fb_by_scene["review-writing"]["status"] == "error"
        assert fb_by_scene["review-writing"]["error_category"] == "invalid_png"

    def test_single_file_png_stddev_and_blank_frame_match_batch_helper(self, tmp_path: Path) -> None:
        def _make_corrupt_idat_png(width: int, height: int) -> bytes:
            def _chunk(ctype: bytes, data: bytes) -> bytes:
                crc = zlib.crc32(ctype + data) & 0xFFFFFFFF
                return struct.pack(">I", len(data)) + ctype + data + struct.pack(">I", crc)

            ihdr = struct.pack(">IIBBBBB", width, height, 8, 2, 0, 0, 0)
            bad_idat = b"corrupt-zlib-payload" * 80
            return b"".join([b"\x89PNG\r\n\x1a\n", _chunk(b"IHDR", ihdr), _chunk(b"IDAT", bad_idat), _chunk(b"IEND", b"")])

        small_textured = tmp_path / "small_textured.png"
        large_textured = tmp_path / "large_textured.png"
        small_solid = tmp_path / "small_solid.png"
        large_solid = tmp_path / "large_solid.png"
        invalid_header = tmp_path / "invalid_header.png"
        corrupt_idat = tmp_path / "corrupt_idat.png"
        missing_png = tmp_path / "does_not_exist.png"

        small_textured.write_bytes(
            _make_png(64, 48, lambda x, y: (240, 240, 245) if (x + y) % 2 == 0 else (28, 32, 42))
        )
        large_textured.write_bytes(
            _make_png(300, 240, lambda x, y: (240, 240, 245) if ((x // 8) + (y // 8)) % 2 == 0 else (28, 32, 42))
        )
        small_solid.write_bytes(_make_png(32, 32, lambda _x, _y: (255, 255, 255)))
        large_solid.write_bytes(_make_png(300, 240, lambda _x, _y: (248, 248, 248)))
        invalid_header.write_bytes(b"not-a-valid-png" * 20)
        corrupt_idat.write_bytes(_make_corrupt_idat_png(64, 48))

        probe = (
            "import json, sys\n"
            "from pathlib import Path\n"
            "import capture_ui_screenshots as mod\n"
            "from capture_ui_screenshots import (\n"
            "    check_png_blank_frame,\n"
            "    compute_png_pixel_stddev,\n"
            "    compute_png_pixel_stddevs_batch,\n"
            ")\n"
            "small_textured, large_textured, small_solid, large_solid, invalid_header, corrupt_idat, missing_png = (\n"
            "    Path(p) for p in sys.argv[1:]\n"
            ")\n"
            "out = {'textured': [], 'solid': [], 'errors': [], 'missing_oserror': False, 'delegated': []}\n"
            "for path in (small_textured, large_textured):\n"
            "    batch_res, batch_err = compute_png_pixel_stddevs_batch([path])\n"
            "    assert batch_err == {}, batch_err\n"
            "    single_std = compute_png_pixel_stddev(path)\n"
            "    is_blank, blank_std = check_png_blank_frame(path)\n"
            "    assert single_std == batch_res[path] == blank_std\n"
            "    assert is_blank is False\n"
            "    out['textured'].append(single_std)\n"
            "for path in (small_solid, large_solid):\n"
            "    batch_res, batch_err = compute_png_pixel_stddevs_batch([path])\n"
            "    assert batch_err == {}, batch_err\n"
            "    single_std = compute_png_pixel_stddev(path)\n"
            "    is_blank, blank_std = check_png_blank_frame(path)\n"
            "    assert single_std == batch_res[path] == blank_std == 0.0\n"
            "    assert is_blank is True\n"
            "    out['solid'].append(single_std)\n"
            "for bad_path in (invalid_header, corrupt_idat):\n"
            "    batch_res, batch_err = compute_png_pixel_stddevs_batch([bad_path])\n"
            "    assert batch_res == {} and bad_path in batch_err\n"
            "    try:\n"
            "        compute_png_pixel_stddev(bad_path)\n"
            "        raise AssertionError(f'Expected ValueError for {bad_path}')\n"
            "    except ValueError as exc:\n"
            "        assert str(exc) == batch_err[bad_path]\n"
            "    try:\n"
            "        check_png_blank_frame(bad_path)\n"
            "        raise AssertionError(f'Expected ValueError for {bad_path}')\n"
            "    except ValueError as exc:\n"
            "        assert str(exc) == batch_err[bad_path]\n"
            "    out['errors'].append(batch_err[bad_path])\n"
            "try:\n"
            "    compute_png_pixel_stddev(missing_png)\n"
            "except OSError:\n"
            "    out['missing_oserror'] = True\n"
            "orig_batch = mod.compute_png_pixel_stddevs_batch\n"
            "def _spy_batch(paths, **kwargs):\n"
            "    out['delegated'].append([str(p) for p in paths])\n"
            "    return orig_batch(paths, **kwargs)\n"
            "mod.compute_png_pixel_stddevs_batch = _spy_batch\n"
            "assert compute_png_pixel_stddev(small_textured) > 50.0\n"
            "print(json.dumps(out))\n"
        )
        env = dict(os.environ)
        scripts_dir = str(REPO_ROOT / "scripts")
        env["PYTHONPATH"] = f"{scripts_dir}{os.pathsep}{env['PYTHONPATH']}" if env.get("PYTHONPATH") else scripts_dir
        res = subprocess.run(
            [
                sys.executable,
                "-c",
                probe,
                str(small_textured),
                str(large_textured),
                str(small_solid),
                str(large_solid),
                str(invalid_header),
                str(corrupt_idat),
                str(missing_png),
            ],
            cwd=str(REPO_ROOT),
            env=env,
            capture_output=True,
            text=True,
            check=False,
            timeout=20.0,
        )
        assert res.returncode == 0, f"stdout:\n{res.stdout}\nstderr:\n{res.stderr}"
        payload = json.loads(res.stdout)
        assert all(std > 50.0 for std in payload["textured"])
        assert payload["solid"] == [0.0, 0.0]
        assert len(payload["errors"]) == 2
        assert payload["missing_oserror"] is True
        assert payload["delegated"] == [[str(small_textured)]]
