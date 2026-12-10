from __future__ import annotations

import base64
import json
import os
import sqlite3
import subprocess
import sys
import time
from concurrent.futures import ThreadPoolExecutor
from pathlib import Path
from typing import Any

import pytest

REPO_ROOT = Path(__file__).resolve().parent.parent
INIT_DB_SCRIPT = REPO_ROOT / "scripts" / "init_db.py"
CLI_BIN = REPO_ROOT / "app" / ".build" / "debug" / "ielts-cli"


def _run_init_db(db_path: Path) -> subprocess.CompletedProcess[str]:
    env = os.environ.copy()
    env["IELTS_DB_PATH"] = str(db_path)
    return subprocess.run(
        [sys.executable, str(INIT_DB_SCRIPT)],
        cwd=str(REPO_ROOT),
        env=env,
        capture_output=True,
        text=True,
        timeout=20,
    )


def _invoke_cli_raw(
    subcommand: str,
    raw_stdin: str,
    db_path: Path,
    extra_args: list[str] | None = None,
) -> subprocess.CompletedProcess[str]:
    assert CLI_BIN.exists(), f"Core CLI executable not built yet: {CLI_BIN}"
    env = os.environ.copy()
    env["IELTS_DB_PATH"] = str(db_path)
    cmd = [str(CLI_BIN), subcommand, *(extra_args or [])]
    return subprocess.run(
        cmd,
        input=raw_stdin,
        cwd=str(REPO_ROOT),
        env=env,
        capture_output=True,
        text=True,
        timeout=20,
    )


def _invoke_cli(
    subcommand: str,
    payload: Any,
    db_path: Path,
    extra_args: list[str] | None = None,
) -> dict[str, Any]:
    raw_stdin = "" if payload is None else json.dumps(payload, ensure_ascii=False)
    res = _invoke_cli_raw(subcommand, raw_stdin, db_path, extra_args=extra_args)
    assert res.returncode == 0, (
        f"ielts-cli {subcommand} failed (rc={res.returncode})\n"
        f"stdout: {res.stdout}\nstderr: {res.stderr}"
    )
    return json.loads(res.stdout)


def _open_conn(db_path: Path) -> sqlite3.Connection:
    conn = sqlite3.connect(str(db_path), timeout=5.0)
    conn.execute("PRAGMA busy_timeout = 5000;")
    conn.execute("PRAGMA foreign_keys = ON;")
    return conn


class TestConcurrentInitAndAtomicMigrations:
    def test_parallel_init_db_and_cli_startup_succeed_without_busy_or_duplicate_column(
        self, tmp_path: Path
    ) -> None:
        db_path = tmp_path / "concurrent_legacy.db"
        # Seed a legacy v4.0 DB with NOT NULL band_score, missing columns, and duplicate (log_id, q_num).
        conn = sqlite3.connect(str(db_path))
        try:
            conn.executescript(
                """
                CREATE TABLE settings (key TEXT PRIMARY KEY, value TEXT NOT NULL, updated_at TEXT NOT NULL DEFAULT (datetime('now')));
                INSERT INTO settings (key, value) VALUES ('schema_version', '4.0');
                CREATE TABLE writing_submissions (
                    id INTEGER PRIMARY KEY AUTOINCREMENT,
                    task_type TEXT NOT NULL CHECK (task_type IN ('task1','task2')),
                    test_name TEXT DEFAULT '',
                    prompt_text TEXT NOT NULL,
                    image_path TEXT DEFAULT '',
                    essay_text TEXT NOT NULL,
                    word_count INTEGER NOT NULL,
                    duration_sec INTEGER DEFAULT 0,
                    status TEXT NOT NULL DEFAULT 'submitted' CHECK (status IN ('submitted','graded')),
                    band_overall REAL,
                    tr_score REAL,
                    cc_score REAL,
                    lr_score REAL,
                    gra_score REAL,
                    feedback_md TEXT DEFAULT '',
                    created_at TEXT NOT NULL DEFAULT (datetime('now')),
                    graded_at TEXT
                );
                CREATE TABLE speaking_sessions (
                    id INTEGER PRIMARY KEY AUTOINCREMENT,
                    practiced_date TEXT NOT NULL,
                    topic_title TEXT NOT NULL,
                    duration_min INTEGER DEFAULT 0,
                    band_overall REAL NOT NULL,
                    fc_score REAL NOT NULL,
                    lr_score REAL NOT NULL,
                    gra_score REAL NOT NULL,
                    p_score REAL NOT NULL,
                    summary_md TEXT DEFAULT '',
                    created_at TEXT NOT NULL DEFAULT (datetime('now'))
                );
                CREATE TABLE practice_logs (
                    id INTEGER PRIMARY KEY AUTOINCREMENT,
                    practiced_date TEXT NOT NULL,
                    skill TEXT NOT NULL CHECK (skill IN ('listening','reading','writing','speaking')),
                    source_site TEXT NOT NULL DEFAULT 'koolearn',
                    test_name TEXT NOT NULL,
                    duration_min INTEGER,
                    raw_score INTEGER,
                    band_score REAL NOT NULL,
                    part_breakdown_json TEXT DEFAULT '{}',
                    criteria_json TEXT DEFAULT '{}',
                    notes TEXT DEFAULT '',
                    writing_submission_id INTEGER REFERENCES writing_submissions(id) ON DELETE SET NULL,
                    speaking_session_id INTEGER REFERENCES speaking_sessions(id) ON DELETE SET NULL,
                    created_at TEXT NOT NULL DEFAULT (datetime('now'))
                );
                CREATE TABLE question_items (
                    id INTEGER PRIMARY KEY AUTOINCREMENT,
                    log_id INTEGER NOT NULL REFERENCES practice_logs(id) ON DELETE CASCADE,
                    q_num INTEGER NOT NULL,
                    part INTEGER NOT NULL,
                    question_type TEXT DEFAULT '',
                    question_text TEXT DEFAULT '',
                    user_answer TEXT DEFAULT '',
                    correct_answer TEXT NOT NULL,
                    is_correct INTEGER NOT NULL,
                    is_guessed INTEGER NOT NULL DEFAULT 0,
                    transcript_excerpt TEXT DEFAULT '',
                    auto_error_type TEXT DEFAULT '',
                    agy_error_type TEXT DEFAULT '',
                    agy_diagnosis TEXT DEFAULT '',
                    created_at TEXT NOT NULL DEFAULT (datetime('now'))
                );
                INSERT INTO practice_logs (id, practiced_date, skill, test_name, raw_score, band_score)
                VALUES (1, '2026-12-01', 'reading', '剑16 Test 1 Passage 1', 10, 6.5);
                -- Duplicate (log_id=1, q_num=1): row 2 carries AGY diagnosis and must survive deduplication.
                INSERT INTO question_items (id, log_id, q_num, part, user_answer, correct_answer, is_correct, agy_error_type, agy_diagnosis)
                VALUES
                    (1, 1, 1, 1, 'FALSE', 'TRUE', 0, '', ''),
                    (2, 1, 1, 1, 'FALSE', 'TRUE', 0, 'tfng_logic', 'AGY diagnosis must win dedup');
                """
            )
            conn.commit()
        finally:
            conn.close()

        def worker(idx: int) -> tuple[int, str]:
            if idx % 2 == 0:
                res = _run_init_db(db_path)
            else:
                res = _invoke_cli_raw("practice-logs", "", db_path)
            return (res.returncode, res.stderr)

        with ThreadPoolExecutor(max_workers=6) as pool:
            outcomes = list(pool.map(worker, range(6)))

        for rc, stderr in outcomes:
            assert rc == 0, f"Concurrent startup/migration failed: rc={rc}, stderr={stderr}"

        with _open_conn(db_path) as check:
            assert check.execute("PRAGMA user_version;").fetchone() == (800,)
            rows = check.execute(
                "SELECT id, agy_error_type, agy_diagnosis FROM question_items WHERE log_id = 1 AND q_num = 1;"
            ).fetchall()
            assert rows == [(2, "tfng_logic", "AGY diagnosis must win dedup")]

            indexes = {
                r[0]
                for r in check.execute(
                    "SELECT name FROM sqlite_master WHERE type='index' AND name NOT LIKE 'sqlite_%';"
                ).fetchall()
            }
            for required_idx in (
                "idx_question_items_log_qnum",
                "idx_qitems_log_part_qnum",
                "idx_clips_skill_source",
                "idx_raw_captures_status",
                "idx_raw_captures_linked_log",
                "idx_writing_status_task",
                "idx_plans_active_id",
                "idx_plan_tasks_plan_sort",
                "idx_logs_writing_sub",
                "idx_logs_speaking_sess",
            ):
                assert required_idx in indexes, f"Missing index {required_idx}"

            # UNIQUE(log_id, q_num) must reject duplicate q_num inserts.
            with pytest.raises(sqlite3.IntegrityError):
                check.execute(
                    """
                    INSERT INTO question_items (log_id, q_num, part, correct_answer, is_correct)
                    VALUES (1, 1, 1, 'TRUE', 1);
                    """
                )


class TestRichnessPreservingMerges:
    def test_partial_objective_recapture_never_downgrades_scores_titles_notes_or_materials(
        self, tmp_path: Path
    ) -> None:
        db_path = tmp_path / "rich_merge.db"
        assert _run_init_db(db_path).returncode == 0

        full_questions = [
            {
                "q_num": i,
                "part": 1 if i <= 13 else (2 if i <= 26 else 3),
                "question_type": "tfng",
                "correct_answer": "TRUE",
                "user_answer": "TRUE" if i <= 33 else "FALSE",
                "is_correct": i <= 33,
                "is_guessed": (i == 1),
            }
            for i in range(1, 41)
        ]
        full_payload = {
            "source_url": "https://liuxue.koolearn.com/ielts/read/result/?id=8801&test=99001",
            "page_title": "剑18 Test 1",
            "skill_hint": "reading",
            "source_fingerprint": "koolearn:reading:result:99001",
            "dom": {"title": "剑18 Test 1"},
            "network_cache": [
                {
                    "url": "https://liuxue.koolearn.com/api/read/report?testResultId=99001",
                    "method": "GET",
                    "status": 200,
                    "body": {
                        "code": 0,
                        "data": {
                            "paperName": "剑18 Test 1",
                            "skill": "reading",
                            "questions": full_questions,
                        },
                    },
                }
            ],
        }
        first = _invoke_cli("save-capture", full_payload, db_path)
        log_id = first["id"]

        # Simulate user-edited notes, AGY diagnosis, and rich existing practice_materials.
        rich_blocks = json.dumps(
            [
                {"id": "p1", "label": "A", "text": "Long detailed passage paragraph A with rich content." * 4},
                {"id": "p2", "label": "B", "text": "Long detailed passage paragraph B with rich content." * 4},
            ]
        )
        rich_groups = json.dumps(
            [
                {
                    "group_index": 0,
                    "q_start": 1,
                    "q_end": 13,
                    "question_type": "tfng",
                    "instruction": "Do the following statements agree with the information given in Reading Passage 1?",
                    "shared_stem": "",
                    "options": [{"key": "A", "text": "Option A"}],
                    "allow_reuse": False,
                    "image_local_paths": ["attachments/images/map1234567890abcd.png"],
                }
            ]
        )
        with _open_conn(db_path) as conn:
            conn.execute(
                "UPDATE practice_logs SET notes = '我的手动复盘备注', test_name = '剑18 Test 1（整套模考）' WHERE id = ?;",
                (log_id,),
            )
            conn.execute(
                """
                INSERT INTO practice_materials (log_id, part, title, content_blocks_json, question_groups_json)
                VALUES (?, 1, 'Passage 1 Full', ?, ?)
                ON CONFLICT(log_id, part) DO UPDATE SET
                    title = excluded.title,
                    content_blocks_json = excluded.content_blocks_json,
                    question_groups_json = excluded.question_groups_json;
                """,
                (log_id, rich_blocks, rich_groups),
            )
            conn.commit()

        # Re-capture the SAME fingerprint with a sparse 2-question partial payload (is_guessed=False on Q1).
        sparse_payload = {
            "source_url": "https://liuxue.koolearn.com/ielts/read/result/?id=8801&test=99001",
            "page_title": "剑18",
            "skill_hint": "reading",
            "source_fingerprint": "koolearn:reading:result:99001",
            "dom": {"title": "剑18"},
            "network_cache": [
                {
                    "url": "https://liuxue.koolearn.com/api/read/report?testResultId=99001",
                    "method": "GET",
                    "status": 200,
                    "body": {
                        "code": 0,
                        "data": {
                            "paperName": "剑18",
                            "skill": "reading",
                            "questions": [
                                {"q_num": 1, "part": 1, "correct_answer": "TRUE", "user_answer": "TRUE", "is_correct": True, "is_guessed": False},
                                {"q_num": 2, "part": 1, "correct_answer": "TRUE", "user_answer": "TRUE", "is_correct": True, "is_guessed": False},
                            ],
                        },
                    },
                }
            ],
        }
        second = _invoke_cli("save-capture", sparse_payload, db_path)
        assert second["id"] == log_id

        with _open_conn(db_path) as conn:
            row = conn.execute(
                "SELECT test_name, raw_score, band_score, total_questions, notes FROM practice_logs WHERE id = ?;",
                (log_id,),
            ).fetchone()
            assert row == ("剑18 Test 1（整套模考）", 33, 7.5, 40, "我的手动复盘备注")

            # Default auto-recapture preserves is_guessed=1 monotonically.
            q1_auto = conn.execute(
                "SELECT is_guessed, auto_error_type FROM question_items WHERE log_id = ? AND q_num = 1;",
                (log_id,),
            ).fetchone()
            assert q1_auto == (1, "guessed_lucky")

            # Rich practice_materials survived intact.
            mat = conn.execute(
                "SELECT content_blocks_json, question_groups_json FROM practice_materials WHERE log_id = ? AND part = 1;",
                (log_id,),
            ).fetchone()
            assert len(json.loads(mat[0])) == 2
            assert json.loads(mat[1])[0]["image_local_paths"] == ["attachments/images/map1234567890abcd.png"]

        # Explicit CaptureSheet save with --allow-clear-guessed allows unchecking is_guessed on Q1.
        third = _invoke_cli("save-capture", sparse_payload, db_path, extra_args=["--allow-clear-guessed"])
        assert third["id"] == log_id
        with _open_conn(db_path) as conn:
            q1_explicit = conn.execute(
                "SELECT is_guessed, auto_error_type FROM question_items WHERE log_id = ? AND q_num = 1;",
                (log_id,),
            ).fetchone()
            assert q1_explicit == (0, "")

    def test_writing_recapture_protects_graded_rows_and_fuller_submitted_essays(self, tmp_path: Path) -> None:
        db_path = tmp_path / "writing_merge.db"
        assert _run_init_db(db_path).returncode == 0

        full_essay = " ".join(["sustainable"] * 260)
        full_prompt = "Some people believe technology improves education while others disagree. Discuss both views and give your own opinion."
        first_payload = {
            "source_url": "https://ielts.koolearn.com/practice/writing/result/w-5501",
            "page_title": "剑18 Test 1 Task 2",
            "skill_hint": "writing",
            "source_fingerprint": "koolearn:writing:note-5501",
            "dom": {"title": "剑18 Test 1 Task 2"},
            "network_cache": [
                {
                    "url": "https://ielts.koolearn.com/api/practice/writing/report?submissionId=w-5501",
                    "method": "GET",
                    "status": 200,
                    "body": {
                        "code": 0,
                        "data": {
                            "paperName": "剑18 Test 1 Task 2",
                            "skill": "writing",
                            "taskType": "task2",
                            "promptText": full_prompt,
                            "essayText": full_essay,
                            "wordCount": 260,
                            "durationSec": 2100,
                            "imageUrl": "",
                        },
                    },
                }
            ],
        }
        first = _invoke_cli("save-capture", first_payload, db_path)
        assert first["mode"] == "writing"
        wid = first["id"]

        # Shorter recapture on status='submitted' must NOT downgrade essay or prompt.
        short_payload = json.loads(json.dumps(first_payload))
        short_payload["dom"]["title"] = "剑18"
        short_payload["network_cache"][0]["body"]["data"]["promptText"] = "Short prompt"
        short_payload["network_cache"][0]["body"]["data"]["essayText"] = "Truncated draft"
        short_payload["network_cache"][0]["body"]["data"]["wordCount"] = 2
        short_payload["network_cache"][0]["body"]["data"]["paperName"] = "剑18"
        _invoke_cli("save-capture", short_payload, db_path)

        with _open_conn(db_path) as conn:
            row = conn.execute(
                "SELECT test_name, prompt_text, essay_text, word_count FROM writing_submissions WHERE id = ?;",
                (wid,),
            ).fetchone()
            assert row == ("剑18 Test 1 Task 2", full_prompt, full_essay, 260)

            # Grade the essay, then re-capture with completely different title/prompt/essay -> MUST stay immutable.
            conn.execute(
                "UPDATE writing_submissions SET status = 'graded', band_overall = 6.5 WHERE id = ?;",
                (wid,),
            )
            conn.commit()

        mutated_payload = json.loads(json.dumps(first_payload))
        mutated_payload["dom"]["title"] = "剑18 Test 1 Task 2 (Mutated Longer Title)"
        mutated_payload["network_cache"][0]["body"]["data"]["paperName"] = "剑18 Test 1 Task 2 (Mutated Longer Title)"
        mutated_payload["network_cache"][0]["body"]["data"]["promptText"] = full_prompt + " Extra mutated suffix."
        mutated_payload["network_cache"][0]["body"]["data"]["essayText"] = full_essay + " Extra mutated words."
        _invoke_cli("save-capture", mutated_payload, db_path)

        with _open_conn(db_path) as conn:
            graded_row = conn.execute(
                "SELECT test_name, prompt_text, essay_text, word_count FROM writing_submissions WHERE id = ?;",
                (wid,),
            ).fetchone()
            assert graded_row == ("剑18 Test 1 Task 2", full_prompt, full_essay, 260)


class TestCorruptDataAndNumericResilience:
    def test_corrupt_settings_band_scores_rollover_date_and_partial_json_never_crash_dashboard(
        self, tmp_path: Path
    ) -> None:
        db_path = tmp_path / "corrupt_resilience.db"
        assert _run_init_db(db_path).returncode == 0

        with _open_conn(db_path) as conn:
            # Corrupt settings: NaN/Inf targets + impossible Feb 31 return_date
            conn.execute("UPDATE settings SET value = 'nan' WHERE key = 'stage1_overall';")
            conn.execute("UPDATE settings SET value = 'inf' WHERE key = 'stage1_min';")
            conn.execute("UPDATE settings SET value = '99.5' WHERE key = 'stage2_overall';")
            conn.execute("UPDATE settings SET value = '2026-02-31' WHERE key = 'return_date';")

            # One valid full reading test + one corrupt out-of-range band_score row (99.0) + one negative raw_score
            conn.execute(
                """
                INSERT INTO practice_logs (practiced_date, skill, test_name, raw_score, band_score, total_questions, part_breakdown_json)
                VALUES
                    ('2026-12-01', 'reading', '剑18 Test 1', 30, 7.0, 40, '{"p1": 10, "p2": "10", "p3": "bad"}'),
                    ('2026-12-02', 'listening', 'Corrupt Score Row', -5, 99.0, 40, '{not json');
                """
            )
            # Material with 1 valid block (string start_sec) + 1 malformed null element
            conn.execute(
                """
                INSERT INTO practice_materials (log_id, part, title, content_blocks_json, question_groups_json)
                VALUES (1, 1, 'P1', '[{"id":"b1","text":"Valid block","start_sec":"12.5"}, null, 123]', '[{"group_index":"0","q_start":1,"q_end":5,"options":[{"key":"A","text":"Opt A"}, 42]}]');
                """
            )
            conn.commit()

        snap = _invoke_cli("dashboard-snapshot", {}, db_path)
        # Valid reading 7.0 survives; corrupt listening 99.0 is ignored instead of crashing Dashboard!
        assert snap["skills"]["reading"] == pytest.approx(7.0, abs=1e-6)
        assert snap["skills"]["listening"] is None
        assert len(snap["trend_points"]) == 1

        # Practice logs endpoint handles negative raw_score without negative accuracy or crash.
        logs_resp = _invoke_cli("practice-logs", None, db_path)
        assert len(logs_resp["logs"]) == 2

    def test_band_calculator_rejects_extreme_or_invalid_inputs_cleanly(self, tmp_path: Path) -> None:
        db_path = tmp_path / "band_bounds.db"
        res_neg = _invoke_cli_raw("band", json.dumps({"skill": "reading", "raw_score": -1}), db_path)
        assert res_neg.returncode != 0
        err_payload = json.loads(res_neg.stderr)
        assert "error" in err_payload

        res_over = _invoke_cli_raw("overall", json.dumps({"scores": [12.0, 6.0]}), db_path)
        assert res_over.returncode != 0


class TestAttachmentStoreSymlinkConcurrencyAndProactiveIndex:
    def test_symlinked_paths_extra_charts_map_images_and_proactive_index_survive_orphan_prune(
        self, tmp_path: Path
    ) -> None:
        real_dir = tmp_path / "real_workspace"
        real_dir.mkdir()
        link_dir = tmp_path / "symlink_workspace"
        link_dir.symlink_to(real_dir)

        db_path = real_dir / "ielts.db"
        assert _run_init_db(db_path).returncode == 0

        audio_bytes = b"ID3" + (b"\x11\x22\x33\x44" * 64)
        map_bytes = b"\x89PNG\r\n\x1a\n" + (b"\xaa" * 64)
        extra_chart_bytes = b"\x89PNG\r\n\x1a\n" + (b"\xbb" * 64)
        proactive_bytes = b"ID3" + (b"\x55\x66\x77\x88" * 64)
        orphan_bytes = b"ID3" + (b"\x99\x00\xaa\xbb" * 64)

        # 1. Concurrent identical saves must all succeed without NSFileWriteFileExistsError.
        def save_same(_: int) -> str:
            resp = _invoke_cli(
                "attachment-index",
                {
                    "action": "save",
                    "kind": "audio",
                    "base64": base64.b64encode(audio_bytes).decode("ascii"),
                    "extension": "mp3",
                },
                db_path,
            )
            return resp["relative_path"]

        with ThreadPoolExecutor(max_workers=6) as pool:
            saved_paths = list(pool.map(save_same, range(6)))
        assert len(set(saved_paths)) == 1
        audio_rel = saved_paths[0]

        map_rel = _invoke_cli(
            "attachment-index",
            {
                "action": "save",
                "kind": "image",
                "base64": base64.b64encode(map_bytes).decode("ascii"),
                "extension": "png",
            },
            db_path,
        )["relative_path"]

        extra_chart_rel = _invoke_cli(
            "attachment-index",
            {
                "action": "save",
                "kind": "image",
                "base64": base64.b64encode(extra_chart_bytes).decode("ascii"),
                "extension": "png",
            },
            db_path,
        )["relative_path"]

        # Proactively cloned audio with NO SQLite reference at all (protected by media_url_index.json).
        remote_url = "https://chuguo-cos.koocdn.com/ielts/proactive_cam16_p1.mp3"
        proactive_rel = _invoke_cli(
            "attachment-index",
            {
                "action": "save",
                "kind": "audio",
                "base64": base64.b64encode(proactive_bytes).decode("ascii"),
                "extension": "mp3",
                "remote_url": remote_url,
            },
            db_path,
        )["relative_path"]

        # Truly unreferenced orphan file (never indexed, never in SQLite).
        orphan_rel = _invoke_cli(
            "attachment-index",
            {
                "action": "save",
                "kind": "audio",
                "base64": base64.b64encode(orphan_bytes).decode("ascii"),
                "extension": "mp3",
            },
            db_path,
        )["relative_path"]

        # Verify http/https case-insensitive lookup hit and protected list.
        lookup_http = _invoke_cli(
            "attachment-index",
            {"action": "lookup", "remote_url": "HTTP://CHUGUO-COS.KOOCDN.COM/ielts/proactive_cam16_p1.mp3"},
            db_path,
        )
        assert lookup_http["relative_path"] == proactive_rel

        protected_resp = _invoke_cli("attachment-index", {"action": "protected"}, db_path)
        assert proactive_rel in protected_resp["protected_paths"]

        # Store symlinked absolute path for audio_rel, plus map_rel in question_groups_json and extra_chart_rel in extra_image_paths_json.
        symlinked_audio_abs = str(link_dir / audio_rel)
        with _open_conn(db_path) as conn:
            log_id = conn.execute(
                "INSERT INTO practice_logs (practiced_date, skill, test_name) VALUES ('2026-12-05', 'listening', '剑16 Test 1 Part 2');"
            ).lastrowid
            groups_json = json.dumps(
                [
                    {
                        "group_index": 0,
                        "q_start": 15,
                        "q_end": 20,
                        "question_type": "map",
                        "instruction": "Label the map",
                        "shared_stem": "",
                        "options": [],
                        "allow_reuse": False,
                        "image_local_paths": [map_rel],
                    }
                ]
            )
            conn.execute(
                """
                INSERT INTO practice_materials (log_id, part, title, audio_local_path, question_groups_json)
                VALUES (?, 2, 'Part 2 Map', ?, ?);
                """,
                (log_id, symlinked_audio_abs, groups_json),
            )
            conn.execute(
                """
                INSERT INTO writing_submissions (task_type, test_name, prompt_text, image_path, extra_image_paths_json, essay_text, word_count)
                VALUES ('task1', '剑16 Test 1 Task 1', 'Two charts', '', ?, 'Essay', 180);
                """,
                (json.dumps([extra_chart_rel]),),
            )
            conn.commit()

        # Create one stale .tmp file (2h old) and one fresh .tmp file (now).
        stale_tmp = real_dir / "attachments" / "audio" / ".crash-leftover.tmp"
        fresh_tmp = real_dir / "attachments" / "audio" / ".inflight.tmp"
        stale_tmp.write_bytes(b"stale")
        fresh_tmp.write_bytes(b"fresh")
        two_hours_ago = time.time() - 7200
        os.utime(stale_tmp, (two_hours_ago, two_hours_ago))

        prune_resp = _invoke_cli("attachment-prune", {"minimum_age_seconds": 0}, db_path)
        assert prune_resp["deleted"] == 1

        # All 4 protected/referenced attachments survive; orphan & stale tmp deleted; fresh tmp kept!
        assert (real_dir / audio_rel).exists(), "Symlinked live audio was falsely pruned!"
        assert (real_dir / map_rel).exists(), "Map image in question_groups_json was falsely pruned!"
        assert (real_dir / extra_chart_rel).exists(), "Extra chart in extra_image_paths_json was falsely pruned!"
        assert (real_dir / proactive_rel).exists(), "Proactively cloned audio was falsely pruned!"
        assert not (real_dir / orphan_rel).exists(), "True orphan should have been deleted"
        assert not stale_tmp.exists(), "Stale crash .tmp should have been cleaned"
        assert fresh_tmp.exists(), "Fresh in-flight .tmp must not be deleted"

        # If a proactively cached file is manually removed from disk, lookup cleans the stale entry and returns None.
        (real_dir / proactive_rel).unlink()
        lookup_after_delete = _invoke_cli(
            "attachment-index",
            {"action": "lookup", "remote_url": remote_url},
            db_path,
        )
        assert lookup_after_delete["relative_path"] is None

    def test_dedup_hit_refreshes_mtime_so_reused_attachment_survives_orphan_prune(
        self, tmp_path: Path
    ) -> None:
        db_path = tmp_path / "dedup_mtime.db"
        assert _run_init_db(db_path).returncode == 0

        chart_bytes = b"\x89PNG\r\n\x1a\n" + (b"\x42\x43\x44\x45" * 48)
        payload = {
            "action": "save",
            "kind": "image",
            "base64": base64.b64encode(chart_bytes).decode("ascii"),
            "extension": "png",
        }

        rel = _invoke_cli("attachment-index", payload, db_path)["relative_path"]
        abs_path = tmp_path / rel
        assert abs_path.exists()

        # Simulate an older attachment on disk whose original DB row was just deleted.
        two_hours_ago = time.time() - 7200
        os.utime(abs_path, (two_hours_ago, two_hours_ago))
        assert abs_path.stat().st_mtime < time.time() - 3600

        # Re-saving the identical bytes hits the content-hash dedup fast path and MUST refresh mtime.
        before_resave = time.time()
        rel_dedup = _invoke_cli("attachment-index", payload, db_path)["relative_path"]
        assert rel_dedup == rel
        refreshed_mtime = abs_path.stat().st_mtime
        assert refreshed_mtime >= before_resave - 2.0, (
            f"Dedup hit failed to refresh mtime: {refreshed_mtime} < {before_resave - 2.0}"
        )

        # Default 60s orphan prune must preserve the freshly reused attachment.
        prune_fresh = _invoke_cli("attachment-prune", {"minimum_age_seconds": 60}, db_path)
        assert prune_fresh["deleted"] == 0
        assert abs_path.exists(), "Reused attachment was falsely pruned despite dedup mtime refresh!"

        # Once genuinely aged again without reuse or reference, orphan prune cleans it up.
        os.utime(abs_path, (two_hours_ago, two_hours_ago))
        prune_aged = _invoke_cli("attachment-prune", {"minimum_age_seconds": 60}, db_path)
        assert prune_aged["deleted"] == 1
        assert not abs_path.exists()

    def test_cross_process_concurrent_media_index_writes_and_orphan_prune_have_zero_lost_updates(
        self, tmp_path: Path
    ) -> None:
        db_path = tmp_path / "cross_proc_index.db"
        assert _run_init_db(db_path).returncode == 0

        # Seed two aged unreferenced orphans before the concurrent storm.
        two_hours_ago = time.time() - 7200
        aged_orphans: list[Path] = []
        for idx in range(2):
            orphan_bytes = b"ID3" + bytes([0xA0 + idx]) * 96
            orphan_rel = _invoke_cli(
                "attachment-index",
                {
                    "action": "save",
                    "kind": "audio",
                    "base64": base64.b64encode(orphan_bytes).decode("ascii"),
                    "extension": "mp3",
                },
                db_path,
            )["relative_path"]
            orphan_abs = tmp_path / orphan_rel
            os.utime(orphan_abs, (two_hours_ago, two_hours_ago))
            aged_orphans.append(orphan_abs)

        expected_urls = [
            f"https://chuguo-cos.koocdn.com/ielts/concurrent_part_{i}.mp3" for i in range(8)
        ]

        def run_worker(task_id: int) -> tuple[str, Any]:
            if task_id < 8:
                url = expected_urls[task_id]
                audio_bytes = b"ID3" + bytes([0x10 + task_id]) * 128
                resp = _invoke_cli(
                    "attachment-index",
                    {
                        "action": "save",
                        "kind": "audio",
                        "base64": base64.b64encode(audio_bytes).decode("ascii"),
                        "extension": "mp3",
                        "remote_url": url,
                    },
                    db_path,
                )
                return ("save", (url, resp["relative_path"]))
            prune_resp = _invoke_cli("attachment-prune", {"minimum_age_seconds": 60}, db_path)
            return ("prune", prune_resp["deleted"])

        with ThreadPoolExecutor(max_workers=11) as pool:
            results = list(pool.map(run_worker, range(11)))

        saved_map = {url: rel for kind, payload in results if kind == "save" for url, rel in [payload]}
        assert len(saved_map) == 8

        # Cross-process flock() must preserve every single remote URL in media_url_index.json (zero lost updates).
        index_path = tmp_path / "attachments" / "media_url_index.json"
        assert index_path.exists()
        index_data = json.loads(index_path.read_text(encoding="utf-8"))
        for url, rel in saved_map.items():
            assert index_data.get(url) == rel, f"Lost index entry for {url}: {index_data}"
            assert (tmp_path / rel).exists(), f"Indexed attachment missing on disk: {rel}"

        protected_resp = _invoke_cli("attachment-index", {"action": "protected"}, db_path)
        assert set(saved_map.values()).issubset(set(protected_resp["protected_paths"]))

        # Both pre-seeded aged orphans should have been cleaned up by the concurrent pruners.
        for orphan_abs in aged_orphans:
            assert not orphan_abs.exists(), f"Aged orphan was not pruned: {orphan_abs}"

        # Even if all 8 indexed files are backdated > 2h and pruned with minimum_age_seconds=0, all 8 MUST survive.
        for rel in saved_map.values():
            os.utime(tmp_path / rel, (two_hours_ago, two_hours_ago))
        zero_age_prune = _invoke_cli("attachment-prune", {"minimum_age_seconds": 0}, db_path)
        assert zero_age_prune["deleted"] == 0
        for rel in saved_map.values():
            assert (tmp_path / rel).exists()


class TestDPCapAnswerVariantsCLIAndRecovery:
    def test_long_input_dp_cap_completes_quickly_without_oom(self, tmp_path: Path) -> None:
        db_path = tmp_path / "dp_cap.db"
        long_a = "a" * 5000 + "x" + "b" * 5000
        long_b = "a" * 5000 + "y" + "c" * 5000

        t0 = time.monotonic()
        eval_resp = _invoke_cli(
            "clip-eval-answer",
            {"input": long_a, "expected": long_b},
            db_path,
        )
        classify_resp = _invoke_cli(
            "classify-listening",
            [
                {
                    "q_num": 1,
                    "part": 1,
                    "user_answer": long_a,
                    "correct_answer": long_b,
                    "is_correct": False,
                    "is_guessed": False,
                    "transcript_excerpt": "",
                }
            ],
            db_path,
        )
        elapsed = time.monotonic() - t0
        assert elapsed < 3.0, f"Long-string DP took too long: {elapsed:.2f}s"
        assert eval_resp["is_correct"] is False
        assert classify_resp[0]["auto_error_type"] == "needs_review"

    def test_semicolon_slash_and_optional_parenthetical_answer_variants(self, tmp_path: Path) -> None:
        db_path = tmp_path / "variants.db"
        cases = [
            ("h", "H;h;", True),
            ("practise", "practice;practise;", True),
            ("color", "colour / color", True),
            ("books", "book(s)", True),
            ("book", "book(s)", True),
            ("harbour", "(the) harbour", True),
            ("the harbour", "(the) harbour", True),
            ("1", "1/2", False),  # numeric fraction must NOT split on '/'
            ("1/2", "1/2", True),
        ]
        for user_ans, correct_ans, expected in cases:
            resp = _invoke_cli(
                "answers-match",
                {"user_answer": user_ans, "correct_answer": correct_ans},
                db_path,
            )
            assert resp["matched"] is expected, f"{user_ans!r} vs {correct_ans!r}: {resp}"

        # Listening ErrorClassifier must detect spelling typo against semicolon variant ("practce" vs "practice;practise;")
        classified = _invoke_cli(
            "classify-listening",
            [
                {
                    "q_num": 1,
                    "part": 1,
                    "user_answer": "practce",
                    "correct_answer": "practice;practise;",
                    "is_correct": False,
                },
                {
                    "q_num": 2,
                    "part": 1,
                    "user_answer": "boks",
                    "correct_answer": "book(s)",
                    "is_correct": False,
                },
            ],
            db_path,
        )
        assert classified[0]["auto_error_type"] == "spelling_form"
        assert classified[1]["auto_error_type"] == "spelling_form"

    def test_core_cli_rejects_malformed_stdin_and_accepts_empty_stdin(self, tmp_path: Path) -> None:
        db_path = tmp_path / "cli_stdin.db"
        assert _run_init_db(db_path).returncode == 0

        for cmd in ("practice-logs", "backfill-candidates"):
            ok_empty = _invoke_cli_raw(cmd, "", db_path)
            assert ok_empty.returncode == 0, ok_empty.stderr

            ok_ws = _invoke_cli_raw(cmd, "   \n\t ", db_path)
            assert ok_ws.returncode == 0, ok_ws.stderr

            bad = _invoke_cli_raw(cmd, "{malformed json", db_path)
            assert bad.returncode != 0
            err = json.loads(bad.stderr)
            assert "error" in err and len(err["error"]) > 0

    def test_utf16_emoji_highlight_offset_resolves_second_occurrence(self, tmp_path: Path) -> None:
        db_path = tmp_path / "utf16_clip.db"
        assert _run_init_db(db_path).returncode == 0

        sentence = "🚀 instinct drives instinct forward."
        # In JS UTF-16 code units: "🚀" has length 2, so second "instinct" starts at UTF-16 index 19, ends at 27.
        # In Swift Characters: "🚀" has length 1, so second "instinct" is Character index 18..26!
        resolved = _invoke_cli(
            "clip-resolve-display",
            {
                "selected_text": "instinct",
                "context_sentence": sentence,
                "highlight_start": 19,
                "highlight_end": 27,
            },
            db_path,
        )
        assert resolved["selected_text"] == "instinct"
        assert resolved["highlight_start"] == 18
        assert resolved["highlight_end"] == 26
        assert sentence[18:26] == "instinct"

    def test_fast_db_stats_and_legacy_heading_instruction_preservation(self, tmp_path: Path) -> None:
        db_path = tmp_path / "stats_and_heading.db"
        assert _run_init_db(db_path).returncode == 0

        heading_text = (
            "Questions 14-15 Reading Passage 2 has seven paragraphs, A-G. "
            "Choose the correct heading for each paragraph from the list of headings below. "
            "Write the correct number, i-x, in boxes 14-15 on your answer sheet. "
            "List of Headings i A new industrial approach ii Environmental impacts on coast "
            "14 Paragraph A ___ 15 Paragraph B ___"
        )
        with _open_conn(db_path) as conn:
            log1 = conn.execute(
                "INSERT INTO practice_logs (practiced_date, skill, test_name) VALUES ('2026-12-01', 'reading', '剑16 Test 1 Passage 2');"
            ).lastrowid
            log2 = conn.execute(
                "INSERT INTO practice_logs (practiced_date, skill, test_name) VALUES ('2026-12-02', 'reading', '剑16 Test 2 Passage 1');"
            ).lastrowid
            conn.execute(
                """
                INSERT INTO question_items (log_id, q_num, part, question_type, question_text, user_answer, correct_answer, is_correct, is_guessed, auto_error_type)
                VALUES
                    (?, 14, 2, 'heading', ?, 'i', 'ii', 0, 0, 'locator_miss'),
                    (?, 15, 2, 'heading', ?, 'ii', 'i', 1, 1, 'guessed_lucky'),
                    (?, 1, 1, 'tfng', 'Statement 1', 'TRUE', 'TRUE', 1, 1, 'guessed_lucky');
                """,
                (log1, heading_text, log1, heading_text, log2),
            )
            conn.execute(
                """
                INSERT INTO study_clips (selected_text, context_sentence, skill, source_test)
                VALUES ('instinct', 'Human instinct.', 'reading', '剑16 Test 1 Passage 2'),
                       ('virtuous', 'Virtuous life.', 'listening', '剑16 Test 1 Part 4');
                """
            )
            conn.commit()

        # Verify fast DB stats: both reading logs lack materials -> backfill_count == 2; reading clips == 1;
        # only_wrong=True + error_code='locator_miss' returns log1 directly (never log2).
        stats = _invoke_cli(
            "db-stats",
            {"skill": "reading", "only_wrong": True, "error_code": "locator_miss"},
            db_path,
        )
        assert stats["backfill_count"] == 2
        assert stats["clip_consolidation_count"] == 1
        assert stats["first_matching_log_id"] == log1

        # Literal only_wrong=True must NOT match log2's guessed-correct item!
        stats_guessed = _invoke_cli(
            "db-stats",
            {"skill": "reading", "only_wrong": True, "error_code": "guessed_lucky"},
            db_path,
        )
        assert stats_guessed["first_matching_log_id"] is None

        # LegacyReviewRecovery.parseHeadingGroup must NOT truncate instruction at "from the"!
        recovered = _invoke_cli("legacy-recover", {"log_id": log1}, db_path)
        assert len(recovered["groups"]) == 1
        group = recovered["groups"][0]
        assert "from the list of headings below" in group["instruction"]
        assert "on your answer sheet" in group["instruction"]
        assert [o["key"] for o in group["options"]] == ["i", "ii"]
