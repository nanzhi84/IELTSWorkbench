from __future__ import annotations

import base64
import copy
import json
import os
import sqlite3
import time
from concurrent.futures import ThreadPoolExecutor
from pathlib import Path
from typing import Any

import pytest

from conftest import compile_and_run_swift, create_attachment, db_indexes, init_db, open_conn, run_cli_json, run_cli_raw


def _cli(cmd: str, payload: Any, db_path: Path, extra_args: list[str] | None = None) -> Any:
    args = [cmd, *(extra_args or [])]
    return run_cli_json(args, raw_input="" if payload is None else json.dumps(payload, ensure_ascii=False), db_path=db_path)


def _save_att(db_path: Path, kind: str, data: bytes, ext: str, remote_url: str | None = None) -> str:
    payload: dict[str, Any] = {
        "action": "save",
        "kind": kind,
        "base64": base64.b64encode(data).decode("ascii"),
        "extension": ext,
    }
    if remote_url is not None:
        payload["remote_url"] = remote_url
    return _cli("attachment-index", payload, db_path)["relative_path"]


def _reading_payload(title: str, questions: list[dict[str, Any]]) -> dict[str, Any]:
    return {
        "source_url": "https://liuxue.koolearn.com/ielts/read/result/?id=8801&test=99001",
        "page_title": title,
        "skill_hint": "reading",
        "source_fingerprint": "koolearn:reading:result:99001",
        "dom": {"title": title},
        "network_cache": [
            {
                "url": "https://liuxue.koolearn.com/api/read/report?testResultId=99001",
                "method": "GET",
                "status": 200,
                "body": {"code": 0, "data": {"paperName": title, "skill": "reading", "questions": questions}},
            }
        ],
    }


LEGACY_V4_DDL = """
CREATE TABLE settings (key TEXT PRIMARY KEY, value TEXT NOT NULL, updated_at TEXT NOT NULL DEFAULT (datetime('now')));
INSERT INTO settings (key, value) VALUES ('schema_version', '4.0');
CREATE TABLE writing_submissions (
    id INTEGER PRIMARY KEY AUTOINCREMENT, task_type TEXT NOT NULL CHECK (task_type IN ('task1','task2')),
    test_name TEXT DEFAULT '', prompt_text TEXT NOT NULL, image_path TEXT DEFAULT '', essay_text TEXT NOT NULL,
    word_count INTEGER NOT NULL, duration_sec INTEGER DEFAULT 0,
    status TEXT NOT NULL DEFAULT 'submitted' CHECK (status IN ('submitted','graded')),
    band_overall REAL, tr_score REAL, cc_score REAL, lr_score REAL, gra_score REAL, feedback_md TEXT DEFAULT '',
    created_at TEXT NOT NULL DEFAULT (datetime('now')), graded_at TEXT
);
CREATE TABLE speaking_sessions (
    id INTEGER PRIMARY KEY AUTOINCREMENT, practiced_date TEXT NOT NULL, topic_title TEXT NOT NULL,
    duration_min INTEGER DEFAULT 0, band_overall REAL NOT NULL, fc_score REAL NOT NULL, lr_score REAL NOT NULL,
    gra_score REAL NOT NULL, p_score REAL NOT NULL, summary_md TEXT DEFAULT '',
    created_at TEXT NOT NULL DEFAULT (datetime('now'))
);
CREATE TABLE practice_logs (
    id INTEGER PRIMARY KEY AUTOINCREMENT, practiced_date TEXT NOT NULL,
    skill TEXT NOT NULL CHECK (skill IN ('listening','reading','writing','speaking')),
    source_site TEXT NOT NULL DEFAULT 'koolearn', test_name TEXT NOT NULL, duration_min INTEGER, raw_score INTEGER,
    band_score REAL NOT NULL, part_breakdown_json TEXT DEFAULT '{}', criteria_json TEXT DEFAULT '{}', notes TEXT DEFAULT '',
    writing_submission_id INTEGER REFERENCES writing_submissions(id) ON DELETE SET NULL,
    speaking_session_id INTEGER REFERENCES speaking_sessions(id) ON DELETE SET NULL,
    created_at TEXT NOT NULL DEFAULT (datetime('now'))
);
CREATE TABLE question_items (
    id INTEGER PRIMARY KEY AUTOINCREMENT, log_id INTEGER NOT NULL REFERENCES practice_logs(id) ON DELETE CASCADE,
    q_num INTEGER NOT NULL, part INTEGER NOT NULL, question_type TEXT DEFAULT '', question_text TEXT DEFAULT '',
    user_answer TEXT DEFAULT '', correct_answer TEXT NOT NULL, is_correct INTEGER NOT NULL,
    is_guessed INTEGER NOT NULL DEFAULT 0, transcript_excerpt TEXT DEFAULT '', auto_error_type TEXT DEFAULT '',
    agy_error_type TEXT DEFAULT '', agy_diagnosis TEXT DEFAULT '', created_at TEXT NOT NULL DEFAULT (datetime('now'))
);
INSERT INTO practice_logs (id, practiced_date, skill, test_name, raw_score, band_score)
VALUES (1, '2026-12-01', 'reading', '剑16 Test 1 Passage 1', 10, 6.5);
INSERT INTO question_items (id, log_id, q_num, part, user_answer, correct_answer, is_correct, agy_error_type, agy_diagnosis)
VALUES
    (1, 1, 1, 1, 'FALSE', 'TRUE', 0, '', ''),
    (2, 1, 1, 1, 'FALSE', 'TRUE', 0, 'tfng_logic', 'AGY diagnosis must win dedup');
"""


class TestConcurrentInitAndAtomicMigrations:
    def test_parallel_init_db_and_cli_startup_succeed_without_busy_or_duplicate_column(
        self, tmp_path: Path
    ) -> None:
        db_path = tmp_path / "concurrent_legacy.db"
        with sqlite3.connect(str(db_path)) as conn:
            conn.executescript(LEGACY_V4_DDL)

        def worker(idx: int) -> tuple[int, str]:
            res = init_db(db_path, check=False) if idx % 2 == 0 else run_cli_raw("practice-logs", raw_input="", db_path=db_path)
            return (res.returncode, res.stderr)

        with ThreadPoolExecutor(max_workers=6) as pool:
            outcomes = list(pool.map(worker, range(6)))

        for rc, stderr in outcomes:
            assert rc == 0, f"Concurrent startup/migration failed: rc={rc}, stderr={stderr}"

        with open_conn(db_path) as check:
            assert check.execute("PRAGMA user_version;").fetchone() == (1100,)
            rows = check.execute(
                "SELECT id, agy_error_type, agy_diagnosis FROM question_items WHERE log_id = 1 AND q_num = 1;"
            ).fetchall()
            assert rows == [(2, "tfng_logic", "AGY diagnosis must win dedup")]

            indexes = db_indexes(check)
            required = {
                "idx_question_items_log_qnum", "idx_qitems_log_part_qnum", "idx_clips_skill_source",
                "idx_raw_captures_status_created", "idx_raw_captures_linked_log", "idx_writing_status_task",
                "idx_logs_writing_sub", "idx_logs_speaking_sess",
                "idx_review_drills_log", "idx_review_drills_writing", "idx_review_drills_speaking",
                "idx_review_drills_qitem", "idx_review_drills_sturn",
            }
            assert required.issubset(indexes), f"Missing indexes: {required - indexes}"
            assert "idx_raw_captures_status" not in indexes
            assert "idx_plans_active_id" not in indexes
            assert "idx_plan_tasks_plan_sort" not in indexes

            with pytest.raises(sqlite3.IntegrityError):
                check.execute(
                    "INSERT INTO question_items (log_id, q_num, part, correct_answer, is_correct) VALUES (1, 1, 1, 'TRUE', 1);"
                )


class TestRichnessPreservingMerges:
    def test_partial_objective_recapture_never_downgrades_scores_titles_notes_or_materials(
        self, tmp_path: Path
    ) -> None:
        db_path = tmp_path / "rich_merge.db"
        init_db(db_path)

        full_questions = [
            {
                "q_num": i, "part": 1 if i <= 13 else (2 if i <= 26 else 3), "question_type": "tfng",
                "correct_answer": "TRUE", "user_answer": "TRUE" if i <= 33 else "FALSE",
                "is_correct": i <= 33, "is_guessed": (i == 1),
            }
            for i in range(1, 41)
        ]
        log_id = _cli("save-capture", _reading_payload("剑18 Test 1", full_questions), db_path)["id"]

        rich_blocks = json.dumps([
            {"id": "p1", "label": "A", "text": "Long detailed passage paragraph A with rich content." * 4},
            {"id": "p2", "label": "B", "text": "Long detailed passage paragraph B with rich content." * 4},
        ])
        rich_groups = json.dumps([{
            "group_index": 0, "q_start": 1, "q_end": 13, "question_type": "tfng",
            "instruction": "Do the following statements agree with the information given in Reading Passage 1?",
            "shared_stem": "", "options": [{"key": "A", "text": "Option A"}],
            "allow_reuse": False, "image_local_paths": ["attachments/images/map1234567890abcd.png"],
        }])
        with open_conn(db_path) as conn:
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

        sparse_payload = _reading_payload("剑18", [
            {"q_num": 1, "part": 1, "correct_answer": "TRUE", "user_answer": "TRUE", "is_correct": True, "is_guessed": False},
            {"q_num": 2, "part": 1, "correct_answer": "TRUE", "user_answer": "TRUE", "is_correct": True, "is_guessed": False},
        ])
        assert _cli("save-capture", sparse_payload, db_path)["id"] == log_id

        with open_conn(db_path) as conn:
            row = conn.execute(
                "SELECT test_name, raw_score, band_score, total_questions, notes FROM practice_logs WHERE id = ?;",
                (log_id,),
            ).fetchone()
            assert row == ("剑18 Test 1（整套模考）", 33, 7.5, 40, "我的手动复盘备注")
            assert conn.execute(
                "SELECT is_guessed, auto_error_type FROM question_items WHERE log_id = ? AND q_num = 1;", (log_id,)
            ).fetchone() == (1, "guessed_lucky")
            mat = conn.execute(
                "SELECT content_blocks_json, question_groups_json FROM practice_materials WHERE log_id = ? AND part = 1;",
                (log_id,),
            ).fetchone()
            assert len(json.loads(mat[0])) == 2
            assert json.loads(mat[1])[0]["image_local_paths"] == ["attachments/images/map1234567890abcd.png"]

        assert _cli("save-capture", sparse_payload, db_path, extra_args=["--allow-clear-guessed"])["id"] == log_id
        with open_conn(db_path) as conn:
            assert conn.execute(
                "SELECT is_guessed, auto_error_type FROM question_items WHERE log_id = ? AND q_num = 1;", (log_id,)
            ).fetchone() == (0, "")

    def test_writing_recapture_protects_graded_rows_and_fuller_submitted_essays(self, tmp_path: Path) -> None:
        db_path = tmp_path / "writing_merge.db"
        init_db(db_path)

        full_essay = " ".join(["sustainable"] * 260)
        full_prompt = "Some people believe technology improves education while others disagree. Discuss both views and give your own opinion."
        first_payload = {
            "source_url": "https://ielts.koolearn.com/practice/writing/result/w-5501",
            "page_title": "剑18 Test 1 Task 2",
            "skill_hint": "writing",
            "source_fingerprint": "koolearn:writing:note-5501",
            "dom": {"title": "剑18 Test 1 Task 2"},
            "network_cache": [{
                "url": "https://ielts.koolearn.com/api/practice/writing/report?submissionId=w-5501",
                "method": "GET",
                "status": 200,
                "body": {
                    "code": 0,
                    "data": {
                        "paperName": "剑18 Test 1 Task 2", "skill": "writing", "taskType": "task2",
                        "promptText": full_prompt, "essayText": full_essay,
                        "wordCount": 260, "durationSec": 2100, "imageUrl": "",
                    },
                },
            }],
        }
        first = _cli("save-capture", first_payload, db_path)
        assert first["mode"] == "writing"
        wid = first["id"]

        short_payload = copy.deepcopy(first_payload)
        short_payload["dom"]["title"] = "剑18"
        short_payload["network_cache"][0]["body"]["data"].update(
            paperName="剑18", promptText="Short prompt", essayText="Truncated draft", wordCount=2
        )
        _cli("save-capture", short_payload, db_path)

        with open_conn(db_path) as conn:
            assert conn.execute(
                "SELECT test_name, prompt_text, essay_text, word_count FROM writing_submissions WHERE id = ?;", (wid,)
            ).fetchone() == ("剑18 Test 1 Task 2", full_prompt, full_essay, 260)
            conn.execute("UPDATE writing_submissions SET status = 'graded', band_overall = 6.5 WHERE id = ?;", (wid,))
            conn.commit()

        mutated_payload = copy.deepcopy(first_payload)
        mutated_payload["dom"]["title"] = "剑18 Test 1 Task 2 (Mutated Longer Title)"
        mutated_payload["network_cache"][0]["body"]["data"].update(
            paperName="剑18 Test 1 Task 2 (Mutated Longer Title)",
            promptText=full_prompt + " Extra mutated suffix.",
            essayText=full_essay + " Extra mutated words.",
        )
        _cli("save-capture", mutated_payload, db_path)

        with open_conn(db_path) as conn:
            assert conn.execute(
                "SELECT test_name, prompt_text, essay_text, word_count FROM writing_submissions WHERE id = ?;", (wid,)
            ).fetchone() == ("剑18 Test 1 Task 2", full_prompt, full_essay, 260)


class TestCorruptDataAndNumericResilience:
    def test_corrupt_settings_band_scores_rollover_date_and_partial_json_never_crash_dashboard(
        self, tmp_path: Path
    ) -> None:
        db_path = tmp_path / "corrupt_resilience.db"
        init_db(db_path)

        with open_conn(db_path) as conn:
            conn.executemany(
                "UPDATE settings SET value = ? WHERE key = ?;",
                [("nan", "stage1_overall"), ("inf", "stage1_min"), ("99.5", "stage2_overall"), ("2026-02-31", "return_date")],
            )
            conn.execute(
                """
                INSERT INTO practice_logs (practiced_date, skill, test_name, raw_score, band_score, total_questions, part_breakdown_json)
                VALUES
                    ('2026-12-01', 'reading', '剑18 Test 1', 30, 7.0, 40, '{"p1": 10, "p2": "10", "p3": "bad"}'),
                    ('2026-12-02', 'listening', 'Corrupt Score Row', -5, 99.0, 40, '{not json');
                """
            )
            conn.execute(
                """
                INSERT INTO practice_materials (log_id, part, title, content_blocks_json, question_groups_json)
                VALUES (1, 1, 'P1', '[{"id":"b1","text":"Valid block","start_sec":"12.5"}, null, 123]',
                        '[{"group_index":"0","q_start":1,"q_end":5,"options":[{"key":"A","text":"Opt A"}, 42]}]');
                """
            )
            conn.commit()

        snap = _cli("dashboard-snapshot", {}, db_path)
        assert snap["skills"]["reading"] == pytest.approx(7.0, abs=1e-6)
        assert snap["skills"]["listening"] is None
        assert len(snap["trend_points"]) == 1
        assert len(_cli("practice-logs", None, db_path)["logs"]) == 2

    def test_band_calculator_rejects_extreme_or_invalid_inputs_cleanly(self, tmp_path: Path) -> None:
        db_path = tmp_path / "band_bounds.db"
        res_neg = run_cli_raw("band", payload={"skill": "reading", "raw_score": -1}, db_path=db_path)
        assert res_neg.returncode != 0
        assert "error" in json.loads(res_neg.stderr)

        res_over = run_cli_raw("overall", payload={"scores": [12.0, 6.0]}, db_path=db_path)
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
        init_db(db_path)

        audio_bytes = b"ID3" + (b"\x11\x22\x33\x44" * 64)
        with ThreadPoolExecutor(max_workers=6) as pool:
            saved_paths = list(pool.map(lambda _: _save_att(db_path, "audio", audio_bytes, "mp3"), range(6)))
        assert len(set(saved_paths)) == 1
        audio_rel = saved_paths[0]

        map_rel = _save_att(db_path, "image", b"\x89PNG\r\n\x1a\n" + (b"\xaa" * 64), "png")
        extra_chart_rel = _save_att(db_path, "image", b"\x89PNG\r\n\x1a\n" + (b"\xbb" * 64), "png")
        remote_url = "https://chuguo-cos.koocdn.com/ielts/proactive_cam16_p1.mp3"
        proactive_rel = _save_att(db_path, "audio", b"ID3" + (b"\x55\x66\x77\x88" * 64), "mp3", remote_url)
        orphan_rel = _save_att(db_path, "audio", b"ID3" + (b"\x99\x00\xaa\xbb" * 64), "mp3")

        lookup_http = _cli(
            "attachment-index",
            {"action": "lookup", "remote_url": "HTTP://CHUGUO-COS.KOOCDN.COM/ielts/proactive_cam16_p1.mp3"},
            db_path,
        )
        assert lookup_http["relative_path"] == proactive_rel
        assert proactive_rel in _cli("attachment-index", {"action": "protected"}, db_path)["protected_paths"]

        symlinked_audio_abs = str(link_dir / audio_rel)
        with open_conn(db_path) as conn:
            log_id = conn.execute(
                "INSERT INTO practice_logs (practiced_date, skill, test_name) VALUES ('2026-12-05', 'listening', '剑16 Test 1 Part 2');"
            ).lastrowid
            groups_json = json.dumps([{
                "group_index": 0, "q_start": 15, "q_end": 20, "question_type": "map",
                "instruction": "Label the map", "shared_stem": "", "options": [],
                "allow_reuse": False, "image_local_paths": [map_rel],
            }])
            conn.execute(
                "INSERT INTO practice_materials (log_id, part, title, audio_local_path, question_groups_json) "
                "VALUES (?, 2, 'Part 2 Map', ?, ?);",
                (log_id, symlinked_audio_abs, groups_json),
            )
            conn.execute(
                """
                INSERT INTO writing_submissions (
                    task_type, test_name, prompt_text, image_path,
                    extra_image_paths_json, essay_text, word_count
                )
                VALUES ('task1', '剑16 Test 1 Task 1', 'Two charts', '', ?, 'Essay', 180);
                """,
                (json.dumps([extra_chart_rel]),),
            )
            conn.commit()

        stale_tmp = real_dir / "attachments" / "audio" / ".crash-leftover.tmp"
        fresh_tmp = real_dir / "attachments" / "audio" / ".inflight.tmp"
        stale_tmp.write_bytes(b"stale")
        fresh_tmp.write_bytes(b"fresh")
        two_hours_ago = time.time() - 7200
        os.utime(stale_tmp, (two_hours_ago, two_hours_ago))

        assert _cli("attachment-prune", {"minimum_age_seconds": 0}, db_path)["deleted"] == 1
        assert (real_dir / audio_rel).exists(), "Symlinked live audio was falsely pruned!"
        assert (real_dir / map_rel).exists(), "Map image in question_groups_json was falsely pruned!"
        assert (real_dir / extra_chart_rel).exists(), "Extra chart in extra_image_paths_json was falsely pruned!"
        assert (real_dir / proactive_rel).exists(), "Proactively cloned audio was falsely pruned!"
        assert not (real_dir / orphan_rel).exists(), "True orphan should have been deleted"
        assert not stale_tmp.exists(), "Stale crash .tmp should have been cleaned"
        assert fresh_tmp.exists(), "Fresh in-flight .tmp must not be deleted"

        (real_dir / proactive_rel).unlink()
        assert _cli("attachment-index", {"action": "lookup", "remote_url": remote_url}, db_path)["relative_path"] is None

    def test_dedup_hit_refreshes_mtime_so_reused_attachment_survives_orphan_prune(
        self, tmp_path: Path
    ) -> None:
        db_path = tmp_path / "dedup_mtime.db"
        init_db(db_path)

        chart_bytes = b"\x89PNG\r\n\x1a\n" + (b"\x42\x43\x44\x45" * 48)
        rel = _save_att(db_path, "image", chart_bytes, "png")
        abs_path = tmp_path / rel
        assert abs_path.exists()

        two_hours_ago = time.time() - 7200
        os.utime(abs_path, (two_hours_ago, two_hours_ago))
        assert abs_path.stat().st_mtime < time.time() - 3600

        before_resave = time.time()
        assert _save_att(db_path, "image", chart_bytes, "png") == rel
        refreshed_mtime = abs_path.stat().st_mtime
        assert refreshed_mtime >= before_resave - 2.0, f"Dedup hit failed to refresh mtime: {refreshed_mtime}"

        assert _cli("attachment-prune", {"minimum_age_seconds": 60}, db_path)["deleted"] == 0
        assert abs_path.exists(), "Reused attachment was falsely pruned despite dedup mtime refresh!"

        os.utime(abs_path, (two_hours_ago, two_hours_ago))
        assert _cli("attachment-prune", {"minimum_age_seconds": 60}, db_path)["deleted"] == 1
        assert not abs_path.exists()

    def test_cross_process_concurrent_media_index_writes_and_orphan_prune_have_zero_lost_updates(
        self, tmp_path: Path
    ) -> None:
        db_path = tmp_path / "cross_proc_index.db"
        init_db(db_path)

        two_hours_ago = time.time() - 7200
        aged_orphans: list[Path] = []
        for idx in range(2):
            orphan_abs = tmp_path / _save_att(db_path, "audio", b"ID3" + bytes([0xA0 + idx]) * 96, "mp3")
            os.utime(orphan_abs, (two_hours_ago, two_hours_ago))
            aged_orphans.append(orphan_abs)

        expected_urls = [f"https://chuguo-cos.koocdn.com/ielts/concurrent_part_{i}.mp3" for i in range(8)]

        def run_worker(task_id: int) -> tuple[str, Any]:
            if task_id < 8:
                url = expected_urls[task_id]
                rel = _save_att(db_path, "audio", b"ID3" + bytes([0x10 + task_id]) * 128, "mp3", url)
                return ("save", (url, rel))
            return ("prune", _cli("attachment-prune", {"minimum_age_seconds": 60}, db_path)["deleted"])

        with ThreadPoolExecutor(max_workers=11) as pool:
            results = list(pool.map(run_worker, range(11)))

        saved_map = {url: rel for kind, payload in results if kind == "save" for url, rel in [payload]}
        assert len(saved_map) == 8

        index_path = tmp_path / "attachments" / "media_url_index.json"
        assert index_path.exists()
        index_data = json.loads(index_path.read_text(encoding="utf-8"))
        for url, rel in saved_map.items():
            assert index_data.get(url) == rel, f"Lost index entry for {url}: {index_data}"
            assert (tmp_path / rel).exists(), f"Indexed attachment missing on disk: {rel}"

        protected = set(_cli("attachment-index", {"action": "protected"}, db_path)["protected_paths"])
        assert set(saved_map.values()).issubset(protected)
        for orphan_abs in aged_orphans:
            assert not orphan_abs.exists(), f"Aged orphan was not pruned: {orphan_abs}"

        for rel in saved_map.values():
            os.utime(tmp_path / rel, (two_hours_ago, two_hours_ago))
        assert _cli("attachment-prune", {"minimum_age_seconds": 0}, db_path)["deleted"] == 0
        for rel in saved_map.values():
            assert (tmp_path / rel).exists()

    def test_corrupt_media_url_index_backs_up_without_silent_wipe_and_rejects_zero_byte_cache_files(
        self, tmp_path: Path
    ) -> None:
        db_path = tmp_path / "corrupt_and_zero_byte.db"
        init_db(db_path, timeout=15.0)

        existing_audio_rel = _save_att(
            db_path, "audio", b"ID3" + (b"\x21\x22\x23\x24" * 32), "mp3",
            "https://chuguo-cos.koocdn.com/ielts/existing_before_corrupt.mp3",
        )
        assert (tmp_path / existing_audio_rel).is_file()

        index_path = tmp_path / "attachments" / "media_url_index.json"
        corrupt_bytes = b"{corrupt_media_index_not_valid_json!!!"
        index_path.write_bytes(corrupt_bytes)

        lookup_res = _cli(
            "attachment-index",
            {"action": "lookup", "remote_url": "https://chuguo-cos.koocdn.com/ielts/existing_before_corrupt.mp3"},
            db_path,
        )
        assert lookup_res["relative_path"] is None

        backups = sorted((tmp_path / "attachments").glob("media_url_index.json.corrupt.*"))
        assert len(backups) >= 1, "Expected AttachmentStore to back up corrupt media_url_index.json to .corrupt.<ts>"
        assert backups[0].read_bytes() == corrupt_bytes
        assert index_path.read_bytes() == corrupt_bytes, "Read path must NOT silently wipe or overwrite corrupt media_url_index.json"

        two_hours_ago = time.time() - 7200
        os.utime(tmp_path / existing_audio_rel, (two_hours_ago, two_hours_ago))
        assert _cli("attachment-prune", {"minimum_age_seconds": 0}, db_path)["deleted"] == 0
        assert (tmp_path / existing_audio_rel).exists(), "Orphan prune must abort safely when media_url_index.json is corrupted!"

        recovered_url = "https://chuguo-cos.koocdn.com/ielts/recovered_after_corrupt.mp3"
        recovered_rel = _save_att(db_path, "audio", b"ID3" + (b"\x31\x32\x33\x34" * 32), "mp3", recovered_url)
        assert (tmp_path / recovered_rel).is_file()
        assert backups[0].exists() and backups[0].read_bytes() == corrupt_bytes
        recovered_index = json.loads(index_path.read_text(encoding="utf-8"))
        assert recovered_index == {recovered_url: recovered_rel}

        zero_file = create_attachment(db_path, "audio/zero_byte_cached.mp3", b"")
        assert zero_file.stat().st_size == 0
        zero_url = "https://chuguo-cos.koocdn.com/ielts/zero_byte_cached.mp3"
        zero_rel = "attachments/audio/zero_byte_cached.mp3"

        swift_code = f"""
import Foundation
import IELTSData

let store = AttachmentStore(databasePath: {json.dumps(str(db_path))})
let zeroRel = {json.dumps(zero_rel)}
let zeroUrl = {json.dumps(zero_url)}

try store.recordCachedMedia(remoteURL: zeroUrl, relativePath: zeroRel)
precondition(store.fileSizeBytes(forRelativePath: zeroRel) == 0, "Expected fileSizeBytes == 0")
precondition(store.existingFileURL(forRelativePath: zeroRel) == nil, "0-byte file must be rejected by existingFileURL")
precondition(!store.protectedRelativePaths().contains(zeroRel), "0-byte file must not be in protectedRelativePaths")
precondition(store.cachedRelativePath(forRemoteURL: zeroUrl) == nil, "0-byte file must be rejected as uncached")

var rejectedEmptySave = false
do {{
    _ = try store.saveAttachment(data: Data(), kind: .audio, preferredExtension: "mp3")
}} catch AttachmentStoreError.emptyPayload {{
    rejectedEmptySave = true
}}
precondition(rejectedEmptySave, "saveAttachment must throw emptyPayload on 0-byte Data")
print("OK")
"""
        stdout = compile_and_run_swift(
            tmp_path,
            "attachment_zero_byte_probe",
            swift_code,
            modules=("IELTSData",),
            run_timeout=20.0,
        )
        assert stdout.strip() == "OK"
        assert _cli("attachment-index", {"action": "lookup", "remote_url": zero_url}, db_path)["relative_path"] is None
        assert zero_rel not in _cli("attachment-index", {"action": "protected"}, db_path)["protected_paths"]


class TestDPCapAnswerVariantsCLIAndRecovery:
    def test_long_input_dp_cap_completes_quickly_without_oom(self, tmp_path: Path) -> None:
        db_path = tmp_path / "dp_cap.db"
        long_a = "a" * 5000 + "x" + "b" * 5000
        long_b = "a" * 5000 + "y" + "c" * 5000

        t0 = time.monotonic()
        eval_resp = _cli("clip-eval-answer", {"input": long_a, "expected": long_b}, db_path)
        classify_resp = _cli(
            "classify-listening",
            [{"q_num": 1, "part": 1, "user_answer": long_a, "correct_answer": long_b,
              "is_correct": False, "is_guessed": False, "transcript_excerpt": ""}],
            db_path,
        )
        elapsed = time.monotonic() - t0
        assert elapsed < 3.0, f"Long-string DP took too long: {elapsed:.2f}s"
        assert eval_resp["is_correct"] is False
        assert classify_resp[0]["auto_error_type"] == "needs_review"

    def test_semicolon_slash_and_optional_parenthetical_answer_variants(self, tmp_path: Path) -> None:
        db_path = tmp_path / "variants.db"
        cases = [
            ("h", "H;h;", True), ("practise", "practice;practise;", True), ("color", "colour / color", True),
            ("books", "book(s)", True), ("book", "book(s)", True), ("harbour", "(the) harbour", True),
            ("the harbour", "(the) harbour", True), ("1", "1/2", False), ("1/2", "1/2", True),
        ]
        for user_ans, correct_ans, expected in cases:
            resp = _cli("answers-match", {"user_answer": user_ans, "correct_answer": correct_ans}, db_path)
            assert resp["matched"] is expected, f"{user_ans!r} vs {correct_ans!r}: {resp}"

        classified = _cli(
            "classify-listening",
            [
                {"q_num": 1, "part": 1, "user_answer": "practce", "correct_answer": "practice;practise;", "is_correct": False},
                {"q_num": 2, "part": 1, "user_answer": "boks", "correct_answer": "book(s)", "is_correct": False},
            ],
            db_path,
        )
        assert [c["auto_error_type"] for c in classified] == ["spelling_form", "spelling_form"]

    def test_core_cli_rejects_malformed_stdin_and_accepts_empty_stdin(self, tmp_path: Path) -> None:
        db_path = tmp_path / "cli_stdin.db"
        init_db(db_path)

        for cmd in ("practice-logs", "backfill-candidates"):
            assert run_cli_raw(cmd, raw_input="", db_path=db_path).returncode == 0
            assert run_cli_raw(cmd, raw_input="   \n\t ", db_path=db_path).returncode == 0
            bad = run_cli_raw(cmd, raw_input="{malformed json", db_path=db_path)
            assert bad.returncode != 0
            err = json.loads(bad.stderr)
            assert "error" in err and len(err["error"]) > 0

    def test_utf16_emoji_highlight_offset_resolves_second_occurrence(self, tmp_path: Path) -> None:
        db_path = tmp_path / "utf16_clip.db"
        init_db(db_path)

        sentence = "🚀 instinct drives instinct forward."
        resolved = _cli(
            "clip-resolve-display",
            {"selected_text": "instinct", "context_sentence": sentence, "highlight_start": 19, "highlight_end": 27},
            db_path,
        )
        assert resolved["selected_text"] == "instinct"
        assert resolved["highlight_start"] == 18
        assert resolved["highlight_end"] == 26
        assert sentence[18:26] == "instinct"

    def test_fast_db_stats_and_legacy_heading_instruction_preservation(self, tmp_path: Path) -> None:
        db_path = tmp_path / "stats_and_heading.db"
        init_db(db_path)

        heading_text = (
            "Questions 14-15 Reading Passage 2 has seven paragraphs, A-G. "
            "Choose the correct heading for each paragraph from the list of headings below. "
            "Write the correct number, i-x, in boxes 14-15 on your answer sheet. "
            "List of Headings i A new industrial approach ii Environmental impacts on coast "
            "14 Paragraph A ___ 15 Paragraph B ___"
        )
        with open_conn(db_path) as conn:
            log1 = conn.execute(
                "INSERT INTO practice_logs (practiced_date, skill, test_name) VALUES ('2026-12-01', 'reading', '剑16 Test 1 Passage 2');"
            ).lastrowid
            log2 = conn.execute(
                "INSERT INTO practice_logs (practiced_date, skill, test_name) VALUES ('2026-12-02', 'reading', '剑16 Test 2 Passage 1');"
            ).lastrowid
            conn.execute(
                """
                INSERT INTO question_items (
                    log_id, q_num, part, question_type, question_text,
                    user_answer, correct_answer, is_correct, is_guessed, auto_error_type
                )
                VALUES (?, 14, 2, 'heading', ?, 'i', 'ii', 0, 0, 'locator_miss'),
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

        stats = _cli("db-stats", {"skill": "reading", "only_wrong": True, "error_code": "locator_miss"}, db_path)
        assert stats["backfill_count"] == 2
        assert stats["clip_consolidation_count"] == 1
        assert stats["first_matching_log_id"] == log1

        stats_guessed = _cli("db-stats", {"skill": "reading", "only_wrong": True, "error_code": "guessed_lucky"}, db_path)
        assert stats_guessed["first_matching_log_id"] is None

        recovered = _cli("legacy-recover", {"log_id": log1}, db_path)
        assert len(recovered["groups"]) == 1
        group = recovered["groups"][0]
        assert "from the list of headings below" in group["instruction"]
        assert "on your answer sheet" in group["instruction"]
        assert [o["key"] for o in group["options"]] == ["i", "ii"]

    def test_concurrent_multi_instance_capture_idempotency_zero_duplicates(self, tmp_path: Path) -> None:
        db_path = tmp_path / "concurrent_capture_idem.db"
        init_db(db_path)

        swift_code = f"""
import Dispatch
import Foundation
import IELTSData

let dbPath = {json.dumps(str(db_path))}
let dbA = try DatabaseManager(path: dbPath)
let dbB = try DatabaseManager(path: dbPath)

let items: [CapturedQuestionDraft] = (1...20).map {{ q in
    CapturedQuestionDraft(
        qNum: q, part: q <= 10 ? 1 : 2, questionType: "gap_fill", questionText: "Stem \\(q)",
        userAnswer: q % 4 == 0 ? "miss\\(q)" : "ok\\(q)", correctAnswer: "ok\\(q)", isCorrect: q % 4 != 0
    )
}}
let objVariants: [CapturedObjectiveTestDraft] = [
    CapturedObjectiveTestDraft(
        skill: .listening, testName: "剑17 Test 3 Listening", practicedDate: "2026-12-11",
        rawScore: 15, bandScore: nil, totalQuestions: 20, partBreakdown: ["p1": 8, "p2": 7],
        items: items, captureFingerprint: "koolearn:listening:result:88441",
        sourceUrl: "https://example.test/ielts/listen/result/?test=88441"
    ),
    CapturedObjectiveTestDraft(
        skill: .listening, testName: "剑17 Test 3 Listening", practicedDate: "2026-12-11",
        rawScore: 15, bandScore: nil, totalQuestions: 20, partBreakdown: ["p1": 8, "p2": 7],
        items: items, captureFingerprint: "koolearn:listening:report:88441",
        sourceUrl: "https://example.test/ielts/listen/report/88441.html"
    ),
    CapturedObjectiveTestDraft(
        skill: .listening, testName: "IELTS Listening Practice", practicedDate: "2026-12-11",
        rawScore: 15, bandScore: nil, totalQuestions: 20, partBreakdown: ["p1": 8, "p2": 7],
        items: items, captureFingerprint: "koolearn:listening:hash:concurrentdom88441",
        sourceUrl: "https://example.test/ielts/listen/answer/?id=301"
    ),
    CapturedObjectiveTestDraft(
        skill: .listening, testName: "剑17 Test 3 Listening", practicedDate: "2026-12-11",
        rawScore: 15, bandScore: nil, totalQuestions: 20, partBreakdown: ["p1": 8, "p2": 7],
        items: items, captureFingerprint: "koolearn:listening:record:88441",
        sourceUrl: "https://example.test/ielts/listen/detail/88441"
    ),
]

let wVariants: [CapturedWritingDraft] = [
    CapturedWritingDraft(
        taskType: .task2, testName: "剑17 Test 3 Task 2", promptText: "Discuss renewable grids.",
        essayText: "Renewable grids improve energy resilience while steadily decreasing carbon emissions.",
        wordCount: 10, durationSec: 900, captureFingerprint: "koolearn:writing:result:88442",
        sourceUrl: "https://example.test/ielts/write/result/?id=302&test=88442"
    ),
    CapturedWritingDraft(
        taskType: .task2, testName: "剑17 Test 3 Task 2", promptText: "Discuss renewable grids.",
        essayText: "Renewable grids improve energy resilience while steadily decreasing carbon emissions.",
        wordCount: 10, durationSec: 900, captureFingerprint: "koolearn:writing:note:88442",
        sourceUrl: "https://example.test/ielts/write/report/88442.html"
    ),
]

let sVariants: [CapturedSpeakingDraft] = [
    CapturedSpeakingDraft(
        topicTitle: "剑17 Test 3 Part 1", partScope: "part1", practicedDate: "2026-12-11",
        questions: [CapturedSpeakingQuestionDraft(
            part: 1, turnOrder: 1, sourceQuestionKey: "c17_t3_p1_1", examinerQuestion: "Do you cycle?",
            userAudioUrl: "https://cdn.example.test/rec_88443.mp3?token=a"
        )],
        captureFingerprint: "koolearn:speaking:result:88443", sourceUrl: "https://example.test/ielts/speak/result/?test=88443"
    ),
    CapturedSpeakingDraft(
        topicTitle: "剑17 Test 3 Part 1", partScope: "part1", practicedDate: "2026-12-11",
        questions: [CapturedSpeakingQuestionDraft(
            part: 1, turnOrder: 1, sourceQuestionKey: "c17_t3_p1_1", examinerQuestion: "Do you cycle?",
            userAudioUrl: "https://cdn.example.test/rec_88443.mp3?token=b"
        )],
        captureFingerprint: "koolearn:speaking:record:88443", sourceUrl: "https://example.test/ielts/speak/record/88443"
    ),
]

let lock = NSLock()
var errors: [String] = []
var objIds = Set<Int64>()
var wIds = Set<Int64>()
var sIds = Set<Int64>()

DispatchQueue.concurrentPerform(iterations: 8) {{ idx in
    let db = idx % 2 == 0 ? dbA : dbB
    do {{
        let oid = try db.saveCaptureDraft(.objectiveTest(objVariants[idx % objVariants.count]))
        let wid = try db.saveCaptureDraft(.writing(wVariants[idx % wVariants.count]))
        let sid = try db.saveCaptureDraft(.speaking(sVariants[idx % sVariants.count]))
        lock.lock()
        objIds.insert(oid)
        wIds.insert(wid)
        sIds.insert(sid)
        lock.unlock()
    }} catch {{
        lock.lock()
        errors.append("worker \\(idx): \\(error)")
        lock.unlock()
    }}
}}

precondition(errors.isEmpty, "Concurrent capture errors: \\(errors)")
precondition(objIds.count == 1, "Expected 1 unique listening log id, got \\(objIds)")
precondition(wIds.count == 1, "Expected 1 unique writing submission id, got \\(wIds)")
precondition(sIds.count == 1, "Expected 1 unique speaking session id, got \\(sIds)")
let finalListenCount = try dbA.fetchPracticeLogs(skill: .listening).count
let finalWritingCount = try dbA.fetchWritingSubmissions().count
let finalSpeakingCount = try dbA.fetchSpeakingSessions().count
precondition(finalListenCount == 1, "Expected exactly 1 listening row in DB, got \\(finalListenCount)")
precondition(finalWritingCount == 1, "Expected exactly 1 writing row in DB, got \\(finalWritingCount)")
precondition(finalSpeakingCount == 1, "Expected exactly 1 speaking row in DB, got \\(finalSpeakingCount)")
print("OK")
"""
        out = compile_and_run_swift(tmp_path, "concurrent_capture_idem_probe", swift_code, modules=("IELTSData",))
        assert out.strip() == "OK", f"Concurrent idempotency probe failed:\n{out}"
