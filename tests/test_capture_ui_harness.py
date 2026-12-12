from __future__ import annotations

import hashlib
import json
import os
import plistlib
import sqlite3
import struct
import zlib
from pathlib import Path
from typing import Any

import pytest

from conftest import FIXTURES_DIR, REPO_ROOT, init_db, load_script_module, open_conn

SPEAKING_FIXTURE = FIXTURES_DIR / "speaking_session_sample.json"
harness = load_script_module("capture_ui_screenshots", REPO_ROOT / "scripts" / "capture_ui_screenshots.py")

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

        work_dir = tmp_path / "isolated_run"
        temp_db, summary = harness.prepare_isolated_visual_db(
            work_dir,
            source_db=prod_db,
            source_attachments=prod_dir / "attachments",
            speaking_fixture=SPEAKING_FIXTURE,
        )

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
            assert speaking_row[:6] == ("graded", 6.5, 6.5, 6.5, 6.0, 6.5)
            review_obj = json.loads(speaking_row[6])
            assert review_obj.get("schema_version") == 1 and review_obj.get("executive_diagnosis")
            turn_rows = conn.execute(
                "SELECT analysis_json, model_answer_text FROM speaking_turns WHERE session_id = ? ORDER BY part, turn_order;",
                (session_id,),
            ).fetchall()
            assert len(turn_rows) == 3
            assert all(json.loads(r[0]).get("schema_version") == 1 and r[1] for r in turn_rows)

        cloned_img = work_dir / "attachments" / "images" / "chart_sample.png"
        assert cloned_img.is_file() and not cloned_img.is_symlink()
        assert cloned_img.read_bytes() == prod_img.read_bytes()

        second_seed = harness.seed_speaking_session(temp_db, fixture_path=SPEAKING_FIXTURE)
        assert second_seed["seeded"] is False
        assert second_seed["existing_speaking_sessions"] == 1

class TestCaptureEnvProtocolAndHelpers:
    def test_parse_size_and_png_dimensions(self, tmp_path: Path) -> None:
        assert harness.parse_size("1280x820") == (1280, 820)
        assert harness.parse_size("1024X680") == (1024, 680)
        for bad in ("bad", "320x200"):
            with pytest.raises(ValueError):
                harness.parse_size(bad)

        png = tmp_path / "sample.png"
        png.write_bytes(b"\x89PNG\r\n\x1a\n" + struct.pack(">I", 13) + b"IHDR" + struct.pack(">II", 2560, 1640) + b"\x00" * 16)
        assert harness.parse_png_dimensions(png) == (2560, 1640)

        bad_png = tmp_path / "bad.png"
        bad_png.write_bytes(b"not a png")
        with pytest.raises(ValueError):
            harness.parse_png_dimensions(bad_png)

    def test_batch_env_protocol_contract(self, tmp_path: Path) -> None:
        env = harness.build_batch_env(
            db_path=tmp_path / "ielts.db", capture_dir=tmp_path / "out",
            appearance="dark", size="1024x680", scenes=list(harness.BATCH_SCENES),
        )
        assert env["IELTS_DB_PATH"] == str(tmp_path / "ielts.db")
        assert env["IELTS_APPEARANCE"] == "dark"
        assert env["IELTS_CAPTURE_DIR"] == str(tmp_path / "out")
        assert env["IELTS_CAPTURE_SIZE"] == "1024x680"
        assert env["IELTS_CAPTURE_SCENES"] == ",".join(harness.BATCH_SCENES)
        assert env["IELTS_MENU_DEBUG"] == "1"

        for menu_scene in ("menu-debug", "menu-clips-scope", "menu-practice-more"):
            single = harness.build_batch_env(
                db_path=tmp_path / "ielts.db", capture_dir=tmp_path / "out",
                appearance="light", size="1280x820", scenes=[menu_scene],
            )
            assert single["IELTS_MENU_DEBUG"] == "1"

    def test_live_env_protocol_covers_all_scenes(self, tmp_path: Path) -> None:
        expected_r2 = {
            "settings",
            "review-listening-cards", "review-reading-cards", "clips-sprint-revealed",
            "clips-hover", "menu-clips-scope", "menu-practice-more",
        }
        assert expected_r2.issubset(set(harness.ALL_SCENES))
        assert expected_r2.issubset(set(harness.BATCH_SCENES))

        for scene in harness.ALL_SCENES:
            env = harness.build_live_env(db_path=tmp_path / "ielts.db", appearance="light", size="1280x820", scene=scene)
            assert env["IELTS_DB_PATH"] == str(tmp_path / "ielts.db")
            assert env["IELTS_APPEARANCE"] == "light" and env["IELTS_CAPTURE_SIZE"] == "1280x820"
            assert "IELTS_CAPTURE_DIR" not in env and "IELTS_INITIAL_TAB" in env
            if scene == "settings":
                assert env["IELTS_INITIAL_TAB"] == "settings"
            if scene in harness.MENU_DEBUG_SCENES:
                assert env["IELTS_MENU_DEBUG"] == "1" and env["IELTS_INITIAL_MENU_DEBUG"] == "1"
            if scene in {"clips-sprint", "clips-sprint-revealed"}:
                assert env["IELTS_INITIAL_CLIPS_SPRINT"] == "1"
            if scene == "clip-popover":
                assert env["IELTS_PREVIEW_CLIP_POPOVER"] == "1"
            if scene == "capture-sheet":
                assert "IELTS_PREVIEW_CAPTURE_FIXTURE" in env

    def test_blank_frame_variance_detection_flags_solid_png_and_accepts_textured_png(self, tmp_path: Path) -> None:
        def _make_png(width: int, height: int, rgb_fn: Any) -> bytes:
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
            return b"\x89PNG\r\n\x1a\n" + _chunk(b"IHDR", ihdr) + _chunk(b"IDAT", idat) + _chunk(b"IEND", b"")

        solid_png = tmp_path / "solid_white.png"
        solid_png.write_bytes(_make_png(32, 32, lambda _x, _y: (255, 255, 255)))
        is_blank, stddev = harness.check_png_blank_frame(solid_png)
        assert is_blank is True
        assert stddev == 0.0

        ui_png = tmp_path / "textured_ui.png"
        ui_png.write_bytes(_make_png(32, 32, lambda x, y: (240, 240, 245) if (x + y) % 2 == 0 else (28, 32, 42)))
        is_blank_ui, stddev_ui = harness.check_png_blank_frame(ui_png)
        assert is_blank_ui is False
        assert stddev_ui > 50.0

    def test_app_bundle_freshness_gate_blocks_stale_and_allows_opt_in(self, tmp_path: Path) -> None:
        bundle = tmp_path / "IELTSWorkbench.app"
        exe = bundle / "Contents" / "MacOS" / "IELTSWorkbench"
        exe.parent.mkdir(parents=True)
        exe.write_text("#!/bin/sh\nexit 0\n", encoding="utf-8")
        os.chmod(exe, 0o755)
        plist_path = bundle / "Contents" / "Info.plist"
        plist_path.write_bytes(plistlib.dumps({"IELTSGitSHA": "000000000000"}))

        with pytest.raises(harness.StaleBinaryError):
            harness.resolve_app_binary(bundle)

        resolved_allowed = harness.resolve_app_binary(bundle, allow_stale=True)
        assert resolved_allowed == exe.resolve()

        head_short = harness.collect_git_metadata()["git_commit_short"]
        plist_path.write_bytes(plistlib.dumps({"IELTSGitSHA": f"{head_short}-dirty"}))
        resolved_fresh = harness.resolve_app_binary(bundle)
        assert resolved_fresh == exe.resolve()
