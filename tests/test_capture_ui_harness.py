"""Unit tests for the isolated visual acceptance harness (`scripts/capture_ui_screenshots.py`)."""

from __future__ import annotations

import hashlib
import importlib.util
import json
import sqlite3
import struct
import subprocess
import sys
from pathlib import Path

import pytest

REPO_ROOT = Path(__file__).resolve().parent.parent
HARNESS_SCRIPT = REPO_ROOT / "scripts" / "capture_ui_screenshots.py"
INIT_DB_SCRIPT = REPO_ROOT / "scripts" / "init_db.py"
SPEAKING_FIXTURE = REPO_ROOT / "tests" / "fixtures" / "speaking_session_sample.json"


def _load_harness_module():
    spec = importlib.util.spec_from_file_location("capture_ui_screenshots", HARNESS_SCRIPT)
    assert spec is not None and spec.loader is not None
    module = importlib.util.module_from_spec(spec)
    sys.modules[spec.name] = module
    spec.loader.exec_module(module)
    return module


harness = _load_harness_module()


def _init_temp_source_db(db_path: Path) -> None:
    res = subprocess.run(
        [sys.executable, str(INIT_DB_SCRIPT)],
        env={"PATH": "/usr/bin:/bin:/opt/homebrew/bin", "IELTS_DB_PATH": str(db_path)},
        cwd=str(REPO_ROOT),
        capture_output=True,
        text=True,
        timeout=15,
    )
    assert res.returncode == 0, f"init_db.py failed: {res.stderr}"


class TestIsolatedVisualDatabase:
    def test_clones_db_and_attachments_and_seeds_speaking_without_touching_source(
        self, tmp_path: Path
    ) -> None:
        prod_dir = tmp_path / "prod"
        prod_dir.mkdir()
        prod_db = prod_dir / "ielts.db"
        _init_temp_source_db(prod_db)

        # Populate a sample attachment & practice log in the "production" DB
        img_dir = prod_dir / "attachments" / "images"
        img_dir.mkdir(parents=True)
        prod_img = img_dir / "chart_sample.png"
        prod_img.write_bytes(b"\x89PNG\r\n\x1a\nfake-chart-bytes")

        with sqlite3.connect(str(prod_db)) as conn:
            conn.execute(
                """
                INSERT INTO practice_logs (practiced_date, skill, test_name, raw_score, band_score)
                VALUES ('2026-12-05', 'reading', '剑16 Test 1 Passage 1', 11, NULL);
                """
            )
            conn.commit()

        before_sha = hashlib.sha256(prod_db.read_bytes()).hexdigest()
        before_stat = prod_db.stat()

        work_dir = tmp_path / "isolated_run"
        temp_db, summary = harness.prepare_isolated_visual_db(
            work_dir,
            source_db=prod_db,
            source_attachments=prod_dir / "attachments",
            speaking_fixture=SPEAKING_FIXTURE,
        )

        # 1. Source DB must be completely untouched
        assert hashlib.sha256(prod_db.read_bytes()).hexdigest() == before_sha
        assert prod_db.stat().st_mtime_ns == before_stat.st_mtime_ns
        with sqlite3.connect(f"file:{prod_db}?mode=ro", uri=True) as src_conn:
            assert src_conn.execute("SELECT COUNT(*) FROM speaking_sessions;").fetchone()[0] == 0

        # 2. Isolated temp DB has original rows + seeded Speaking session, turns, and practice_log
        assert temp_db.is_file()
        assert summary["cloned_from_production"] is True
        assert summary["attachments_cloned"] is True
        assert summary["speaking_seed"]["seeded"] is True
        assert summary["table_counts"]["speaking_sessions"] == 1
        assert summary["table_counts"]["speaking_turns"] == 3
        assert summary["table_counts"]["practice_logs"] == 2

        with sqlite3.connect(str(temp_db)) as conn:
            conn.execute("PRAGMA foreign_keys = ON;")
            assert conn.execute("PRAGMA foreign_key_check;").fetchall() == []
            p2_prompt = conn.execute(
                "SELECT examiner_question FROM speaking_turns WHERE part = 2;"
            ).fetchone()[0]
            assert "You should say:" in p2_prompt
            assert "\n- " in p2_prompt

            speaking_log = conn.execute(
                "SELECT skill, band_score, criteria_json, speaking_session_id "
                "FROM practice_logs WHERE skill = 'speaking';"
            ).fetchone()
            assert speaking_log is not None
            assert speaking_log[0] == "speaking"
            assert speaking_log[1] == 6.5
            criteria = json.loads(speaking_log[2])
            assert criteria == {"fc": 6.5, "lr": 6.5, "gra": 6.0, "p": 6.5}
            assert speaking_log[3] == summary["speaking_seed"]["speaking_session_id"]

        # 3. Cloned attachment is a real file inside isolated work_dir (no symlink escape)
        cloned_img = work_dir / "attachments" / "images" / "chart_sample.png"
        assert cloned_img.is_file()
        assert not cloned_img.is_symlink()
        assert cloned_img.read_bytes() == prod_img.read_bytes()

        # 4. Re-seeding without force is an idempotent no-op
        second_seed = harness.seed_speaking_session(temp_db, fixture_path=SPEAKING_FIXTURE)
        assert second_seed["seeded"] is False
        assert second_seed["existing_speaking_sessions"] == 1


class TestCaptureEnvProtocolAndHelpers:
    def test_parse_size_and_png_dimensions(self, tmp_path: Path) -> None:
        assert harness.parse_size("1280x820") == (1280, 820)
        assert harness.parse_size("1024X680") == (1024, 680)
        with pytest.raises(ValueError):
            harness.parse_size("bad")
        with pytest.raises(ValueError):
            harness.parse_size("320x200")

        png = tmp_path / "sample.png"
        ihdr = b"\x89PNG\r\n\x1a\n" + struct.pack(">I", 13) + b"IHDR" + struct.pack(">II", 2560, 1640)
        png.write_bytes(ihdr + b"\x00" * 16)
        assert harness.parse_png_dimensions(png) == (2560, 1640)

        bad_png = tmp_path / "bad.png"
        bad_png.write_bytes(b"not a png")
        with pytest.raises(ValueError):
            harness.parse_png_dimensions(bad_png)

    def test_batch_env_protocol_contract(self, tmp_path: Path) -> None:
        env = harness.build_batch_env(
            db_path=tmp_path / "ielts.db",
            capture_dir=tmp_path / "out",
            appearance="dark",
            size="1024x680",
            scenes=list(harness.BATCH_SCENES),
        )
        assert env["IELTS_DB_PATH"] == str(tmp_path / "ielts.db")
        assert env["IELTS_APPEARANCE"] == "dark"
        assert env["IELTS_CAPTURE_DIR"] == str(tmp_path / "out")
        assert env["IELTS_CAPTURE_SIZE"] == "1024x680"
        assert env["IELTS_CAPTURE_SCENES"] == ",".join(harness.BATCH_SCENES)
        assert env["IELTS_MENU_DEBUG"] == "1"

        for menu_scene in ("menu-debug", "menu-clips-scope", "menu-practice-more"):
            single = harness.build_batch_env(
                db_path=tmp_path / "ielts.db",
                capture_dir=tmp_path / "out",
                appearance="light",
                size="1280x820",
                scenes=[menu_scene],
            )
            assert single["IELTS_MENU_DEBUG"] == "1"

    def test_live_env_protocol_covers_all_scenes(self, tmp_path: Path) -> None:
        expected_r2_scenes = {
            "review-listening-cards",
            "review-reading-cards",
            "clips-sprint-revealed",
            "clips-hover",
            "menu-clips-scope",
            "menu-practice-more",
        }
        assert expected_r2_scenes.issubset(set(harness.ALL_SCENES))
        assert expected_r2_scenes.issubset(set(harness.BATCH_SCENES))

        for scene in harness.ALL_SCENES:
            env = harness.build_live_env(
                db_path=tmp_path / "ielts.db",
                appearance="light",
                size="1280x820",
                scene=scene,
            )
            assert env["IELTS_DB_PATH"] == str(tmp_path / "ielts.db")
            assert env["IELTS_APPEARANCE"] == "light"
            assert env["IELTS_CAPTURE_SIZE"] == "1280x820"
            assert "IELTS_CAPTURE_DIR" not in env
            assert "IELTS_INITIAL_TAB" in env
            if scene in harness.MENU_DEBUG_SCENES:
                assert env["IELTS_MENU_DEBUG"] == "1"
                assert env["IELTS_INITIAL_MENU_DEBUG"] == "1"
            if scene in {"clips-sprint", "clips-sprint-revealed"}:
                assert env["IELTS_INITIAL_CLIPS_SPRINT"] == "1"
            if scene == "clip-popover":
                assert env["IELTS_PREVIEW_CLIP_POPOVER"] == "1"
            if scene == "capture-sheet":
                assert "IELTS_PREVIEW_CAPTURE_FIXTURE" in env
