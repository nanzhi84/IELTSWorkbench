from __future__ import annotations

import json
import os
import sqlite3
import subprocess
import sys
from pathlib import Path
from typing import Any

import pytest

REPO_ROOT = Path(__file__).resolve().parent.parent
INIT_DB_SCRIPT = REPO_ROOT / "scripts" / "init_db.py"
CLI_BIN = REPO_ROOT / "app" / ".build" / "debug" / "ielts-cli"


def _run_init_db(db_path: Path) -> None:
    env = os.environ.copy()
    env["IELTS_DB_PATH"] = str(db_path)
    result = subprocess.run(
        [sys.executable, str(INIT_DB_SCRIPT)],
        env=env,
        cwd=str(REPO_ROOT),
        capture_output=True,
        text=True,
        timeout=15,
    )
    assert result.returncode == 0, f"init_db.py failed:\n{result.stdout}\n{result.stderr}"


def _open_conn(db_path: Path) -> sqlite3.Connection:
    conn = sqlite3.connect(str(db_path), timeout=5.0)
    conn.execute("PRAGMA foreign_keys = ON;")
    conn.execute("PRAGMA busy_timeout = 5000;")
    return conn


def _cli(subcommand: str, payload: Any, db_path: Path | None = None) -> dict[str, Any]:
    assert CLI_BIN.exists(), f"ielts-cli missing: {CLI_BIN}"
    env = os.environ.copy()
    if db_path is not None:
        env["IELTS_DB_PATH"] = str(db_path)
    result = subprocess.run(
        [str(CLI_BIN), subcommand],
        input=json.dumps(payload, ensure_ascii=False),
        env=env,
        cwd=str(REPO_ROOT),
        capture_output=True,
        text=True,
        timeout=15,
    )
    assert result.returncode == 0, (
        f"ielts-cli {subcommand} failed (exit={result.returncode})\n"
        f"stdout: {result.stdout}\nstderr: {result.stderr}"
    )
    return json.loads(result.stdout)


def _insert_objective_log(
    conn: sqlite3.Connection,
    *,
    practiced_date: str,
    skill: str,
    test_name: str,
    part_specs: list[tuple[int, int, int]],
    band_score: float | None = None,
    total_questions: int | None = None,
    part_breakdown_json: str | None = None,
    created_at: str | None = None,
    create_items: bool = True,
    error_type: str = "tfng_logic",
) -> int:
    """Helper to seed realistic objective practice_logs + question_items rows.

    part_specs: list of (part, correct_count, total_count)
    """
    raw_score = sum(c for _, c, _ in part_specs)
    computed_total = sum(t for _, _, t in part_specs)
    stored_total = computed_total if total_questions is None else total_questions
    if part_breakdown_json is None:
        breakdown = {f"p{p}": c for p, c, _ in part_specs}
        part_breakdown_json = json.dumps(breakdown)

    if created_at is not None:
        cursor = conn.execute(
            """
            INSERT INTO practice_logs (
                practiced_date, skill, source_site, test_name, raw_score, band_score,
                total_questions, part_breakdown_json, created_at
            )
            VALUES (?, ?, 'koolearn', ?, ?, ?, ?, ?, ?);
            """,
            (
                practiced_date,
                skill,
                test_name,
                raw_score,
                band_score,
                stored_total,
                part_breakdown_json,
                created_at,
            ),
        )
    else:
        cursor = conn.execute(
            """
            INSERT INTO practice_logs (
                practiced_date, skill, source_site, test_name, raw_score, band_score,
                total_questions, part_breakdown_json
            )
            VALUES (?, ?, 'koolearn', ?, ?, ?, ?, ?);
            """,
            (
                practiced_date,
                skill,
                test_name,
                raw_score,
                band_score,
                stored_total,
                part_breakdown_json,
            ),
        )
    log_id = int(cursor.lastrowid)

    if create_items:
        q_num = 1
        for part, correct_cnt, total_cnt in part_specs:
            for idx in range(total_cnt):
                is_correct = 1 if idx < correct_cnt else 0
                conn.execute(
                    """
                    INSERT INTO question_items (
                        log_id, q_num, part, user_answer, correct_answer,
                        is_correct, is_guessed, auto_error_type
                    )
                    VALUES (?, ?, ?, ?, 'TRUE', ?, 0, ?);
                    """,
                    (
                        log_id,
                        q_num,
                        part,
                        "TRUE" if is_correct else "FALSE",
                        is_correct,
                        "" if is_correct else error_type,
                    ),
                )
                q_num += 1
    return log_id


class TestSchemaMigrationOptionA:
    def test_legacy_not_null_band_score_migrates_preserving_fks_and_backfilling_total_questions(
        self, tmp_path: Path
    ) -> None:
        """Migrating a v4.1 DB (band_score REAL NOT NULL, no total_questions) must:
        - preserve all existing practice_logs, question_items, raw_captures links verbatim
        - backfill total_questions from COUNT(question_items)
        - allow NULL band_score on newly inserted single-section rows
        - keep ON DELETE CASCADE / ON DELETE SET NULL foreign keys intact
        """
        db_path = tmp_path / "legacy_v41.db"
        with _open_conn(db_path) as conn:
            conn.executescript(
                """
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
                    band_overall REAL, tr_score REAL, cc_score REAL, lr_score REAL, gra_score REAL,
                    feedback_md TEXT DEFAULT '',
                    created_at TEXT NOT NULL DEFAULT (datetime('now', 'localtime')),
                    graded_at TEXT,
                    capture_fingerprint TEXT NOT NULL DEFAULT ''
                );
                CREATE TABLE speaking_sessions (
                    id INTEGER PRIMARY KEY AUTOINCREMENT,
                    practiced_date TEXT NOT NULL,
                    topic_title TEXT NOT NULL,
                    duration_min INTEGER DEFAULT 0,
                    band_overall REAL NOT NULL,
                    fc_score REAL NOT NULL, lr_score REAL NOT NULL, gra_score REAL NOT NULL, p_score REAL NOT NULL,
                    summary_md TEXT DEFAULT '',
                    created_at TEXT NOT NULL DEFAULT (datetime('now', 'localtime'))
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
                    created_at TEXT NOT NULL DEFAULT (datetime('now', 'localtime')),
                    capture_fingerprint TEXT NOT NULL DEFAULT ''
                );
                CREATE TABLE question_items (
                    id INTEGER PRIMARY KEY AUTOINCREMENT,
                    log_id INTEGER NOT NULL REFERENCES practice_logs(id) ON DELETE CASCADE,
                    q_num INTEGER NOT NULL, part INTEGER NOT NULL,
                    question_type TEXT DEFAULT '', question_text TEXT DEFAULT '',
                    user_answer TEXT DEFAULT '', correct_answer TEXT NOT NULL,
                    is_correct INTEGER NOT NULL, is_guessed INTEGER NOT NULL DEFAULT 0,
                    transcript_excerpt TEXT DEFAULT '', auto_error_type TEXT DEFAULT '',
                    agy_error_type TEXT DEFAULT '', agy_diagnosis TEXT DEFAULT '',
                    created_at TEXT NOT NULL DEFAULT (datetime('now', 'localtime'))
                );
                CREATE TABLE raw_captures (
                    id INTEGER PRIMARY KEY AUTOINCREMENT,
                    source_url TEXT NOT NULL, page_title TEXT DEFAULT '',
                    skill_hint TEXT DEFAULT '', payload_json TEXT NOT NULL,
                    status TEXT NOT NULL DEFAULT 'pending' CHECK (status IN ('pending','parsed','failed')),
                    linked_log_id INTEGER REFERENCES practice_logs(id) ON DELETE SET NULL,
                    created_at TEXT NOT NULL DEFAULT (datetime('now', 'localtime'))
                );
                """
            )
            log_id = conn.execute(
                """
                INSERT INTO practice_logs (
                    practiced_date, skill, source_site, test_name, raw_score, band_score, part_breakdown_json
                )
                VALUES ('2026-12-04', 'reading', 'koolearn', '剑16 Test 1 Passage 1', 12, 8.5, '{"p1":12,"p2":0,"p3":0}');
                """
            ).lastrowid
            for q in range(1, 14):
                conn.execute(
                    """
                    INSERT INTO question_items (log_id, q_num, part, user_answer, correct_answer, is_correct)
                    VALUES (?, ?, 1, ?, 'A', ?);
                    """,
                    (log_id, q, "A" if q <= 12 else "B", 1 if q <= 12 else 0),
                )
            cap_id = conn.execute(
                """
                INSERT INTO raw_captures (source_url, page_title, skill_hint, payload_json, status, linked_log_id)
                VALUES ('https://ielts.koolearn.com/r/1', 'P1', 'reading', '{}', 'parsed', ?);
                """,
                (log_id,),
            ).lastrowid
            conn.commit()

        # Also verify Python init_db.py migrates an identical v4.1 legacy DB cleanly first
        py_db_path = tmp_path / "legacy_v41_python_first.db"
        py_db_path.write_bytes(db_path.read_bytes())
        _run_init_db(py_db_path)
        _run_init_db(py_db_path)
        with _open_conn(py_db_path) as conn:
            py_cols = {row[1]: row for row in conn.execute("PRAGMA table_info(practice_logs);").fetchall()}
            assert py_cols["band_score"][3] == 0
            assert conn.execute(
                "SELECT test_name, raw_score, band_score, total_questions FROM practice_logs WHERE id = ?;",
                (log_id,),
            ).fetchone() == ("剑16 Test 1 Passage 1", 12, 8.5, 13)
            assert conn.execute("SELECT COUNT(*) FROM question_items WHERE log_id = ?;", (log_id,)).fetchone()[0] == 13
            assert conn.execute("SELECT linked_log_id FROM raw_captures WHERE id = ?;", (cap_id,)).fetchone() == (log_id,)
            assert conn.execute("PRAGMA foreign_key_check;").fetchall() == []

        # Migrate via Swift DatabaseManager (through CLI) first, then run Python init_db for idempotency
        snap = _cli("dashboard-snapshot", {}, db_path)
        assert snap["skills"]["reading"] is None
        assert snap["trend_points"] == []
        _run_init_db(db_path)
        _run_init_db(db_path)

        with _open_conn(db_path) as conn:
            # band_score must now be nullable (notnull == 0)
            cols = {row[1]: row for row in conn.execute("PRAGMA table_info(practice_logs);").fetchall()}
            assert "total_questions" in cols
            assert cols["band_score"][3] == 0

            # Existing historical row must remain completely intact with total_questions backfilled to 13
            row = conn.execute(
                "SELECT test_name, raw_score, band_score, total_questions FROM practice_logs WHERE id = ?;",
                (log_id,),
            ).fetchone()
            assert row == ("剑16 Test 1 Passage 1", 12, 8.5, 13)
            assert conn.execute("SELECT COUNT(*) FROM question_items WHERE log_id = ?;", (log_id,)).fetchone()[0] == 13
            assert conn.execute("SELECT linked_log_id FROM raw_captures WHERE id = ?;", (cap_id,)).fetchone() == (log_id,)

            # New single-section row can store NULL band_score cleanly
            new_id = conn.execute(
                """
                INSERT INTO practice_logs (practiced_date, skill, test_name, raw_score, band_score, total_questions)
                VALUES ('2026-12-05', 'reading', '剑16 Test 1 Passage 2', 6, NULL, 13);
                """
            ).lastrowid
            assert new_id > log_id

            # FK integrity: deleting original log cascades question_items and nullifies raw_captures.linked_log_id
            conn.execute("DELETE FROM practice_logs WHERE id = ?;", (log_id,))
            conn.commit()
            assert conn.execute("SELECT COUNT(*) FROM question_items WHERE log_id = ?;", (log_id,)).fetchone()[0] == 0
            assert conn.execute("SELECT linked_log_id FROM raw_captures WHERE id = ?;", (cap_id,)).fetchone() == (None,)
            assert conn.execute("PRAGMA foreign_key_check;").fetchall() == []

    def test_migration_preserves_sqlite_sequence_after_tail_deletions_in_both_python_and_swift(
        self, tmp_path: Path
    ) -> None:
        v41_ddl = """
        CREATE TABLE writing_submissions (
            id INTEGER PRIMARY KEY AUTOINCREMENT,
            task_type TEXT NOT NULL CHECK (task_type IN ('task1','task2')),
            test_name TEXT DEFAULT '', prompt_text TEXT NOT NULL, image_path TEXT DEFAULT '',
            essay_text TEXT NOT NULL, word_count INTEGER NOT NULL, duration_sec INTEGER DEFAULT 0,
            status TEXT NOT NULL DEFAULT 'submitted' CHECK (status IN ('submitted','graded')),
            band_overall REAL, tr_score REAL, cc_score REAL, lr_score REAL, gra_score REAL,
            feedback_md TEXT DEFAULT '', created_at TEXT NOT NULL DEFAULT (datetime('now', 'localtime')),
            graded_at TEXT, capture_fingerprint TEXT NOT NULL DEFAULT ''
        );
        CREATE TABLE speaking_sessions (
            id INTEGER PRIMARY KEY AUTOINCREMENT,
            practiced_date TEXT NOT NULL, topic_title TEXT NOT NULL, duration_min INTEGER DEFAULT 0,
            band_overall REAL NOT NULL, fc_score REAL NOT NULL, lr_score REAL NOT NULL,
            gra_score REAL NOT NULL, p_score REAL NOT NULL, summary_md TEXT DEFAULT '',
            created_at TEXT NOT NULL DEFAULT (datetime('now', 'localtime'))
        );
        CREATE TABLE practice_logs (
            id INTEGER PRIMARY KEY AUTOINCREMENT,
            practiced_date TEXT NOT NULL,
            skill TEXT NOT NULL CHECK (skill IN ('listening','reading','writing','speaking')),
            source_site TEXT NOT NULL DEFAULT 'koolearn',
            test_name TEXT NOT NULL, duration_min INTEGER, raw_score INTEGER,
            band_score REAL NOT NULL,
            part_breakdown_json TEXT DEFAULT '{}', criteria_json TEXT DEFAULT '{}', notes TEXT DEFAULT '',
            writing_submission_id INTEGER REFERENCES writing_submissions(id) ON DELETE SET NULL,
            speaking_session_id INTEGER REFERENCES speaking_sessions(id) ON DELETE SET NULL,
            created_at TEXT NOT NULL DEFAULT (datetime('now', 'localtime')),
            capture_fingerprint TEXT NOT NULL DEFAULT ''
        );
        CREATE TABLE question_items (
            id INTEGER PRIMARY KEY AUTOINCREMENT,
            log_id INTEGER NOT NULL REFERENCES practice_logs(id) ON DELETE CASCADE,
            q_num INTEGER NOT NULL, part INTEGER NOT NULL, question_type TEXT DEFAULT '',
            question_text TEXT DEFAULT '', user_answer TEXT DEFAULT '', correct_answer TEXT NOT NULL,
            is_correct INTEGER NOT NULL, is_guessed INTEGER NOT NULL DEFAULT 0,
            transcript_excerpt TEXT DEFAULT '', auto_error_type TEXT DEFAULT '',
            agy_error_type TEXT DEFAULT '', agy_diagnosis TEXT DEFAULT '',
            created_at TEXT NOT NULL DEFAULT (datetime('now', 'localtime'))
        );
        CREATE TABLE raw_captures (
            id INTEGER PRIMARY KEY AUTOINCREMENT,
            source_url TEXT NOT NULL, page_title TEXT DEFAULT '', skill_hint TEXT DEFAULT '',
            payload_json TEXT NOT NULL,
            status TEXT NOT NULL DEFAULT 'pending' CHECK (status IN ('pending','parsed','failed')),
            linked_log_id INTEGER REFERENCES practice_logs(id) ON DELETE SET NULL,
            created_at TEXT NOT NULL DEFAULT (datetime('now', 'localtime'))
        );
        """

        def _make_seq_db(name: str, delete_all: bool) -> Path:
            p = tmp_path / name
            with _open_conn(p) as conn:
                conn.executescript(v41_ddl)
                for idx in (1, 2, 3):
                    conn.execute(
                        """
                        INSERT INTO practice_logs (practiced_date, skill, test_name, band_score)
                        VALUES ('2026-12-01', 'reading', ?, 6.5);
                        """,
                        (f"剑16 Test {idx}",),
                    )
                if delete_all:
                    conn.execute("DELETE FROM practice_logs;")
                else:
                    conn.execute("DELETE FROM practice_logs WHERE id = 3;")
                conn.commit()
                seq = conn.execute(
                    "SELECT seq FROM sqlite_sequence WHERE name = 'practice_logs';"
                ).fetchone()
                assert seq == (3,)
            return p

        # Test both partial tail-delete and empty-after-delete across both Python init_db and Swift DatabaseManager
        for delete_all in (False, True):
            tag = "empty" if delete_all else "tail"
            py_db = _make_seq_db(f"seq_py_{tag}.db", delete_all=delete_all)
            _run_init_db(py_db)

            swift_db = _make_seq_db(f"seq_swift_{tag}.db", delete_all=delete_all)
            _cli("dashboard-snapshot", {}, swift_db)

            for migrated in (py_db, swift_db):
                with _open_conn(migrated) as conn:
                    seq = conn.execute(
                        "SELECT seq FROM sqlite_sequence WHERE name = 'practice_logs';"
                    ).fetchone()
                    assert seq == (3,), f"{migrated.name}: expected sqlite_sequence seq=3, got {seq}"
                    next_id = conn.execute(
                        """
                        INSERT INTO practice_logs (practiced_date, skill, test_name, band_score)
                        VALUES ('2026-12-05', 'reading', '剑16 Test 4', NULL);
                        """
                    ).lastrowid
                    assert next_id == 4, f"{migrated.name}: expected next autoincrement id=4, got {next_id}"
                    indexes = {
                        row[0]
                        for row in conn.execute(
                            "SELECT name FROM sqlite_master WHERE type='index' AND tbl_name='practice_logs';"
                        ).fetchall()
                    }
                    assert {"idx_logs_skill_date", "idx_logs_capture_fingerprint"}.issubset(indexes)


class TestPartialCaptureAndPersistence:
    def test_partial_capture_persists_null_band_total_questions_and_no_zero_fill(
        self, tmp_path: Path
    ) -> None:
        db_path = tmp_path / "partial_capture.db"
        _run_init_db(db_path)

        payload = {
            "source_url": "https://liuxue.koolearn.com/ielts/read/result/?id=4218&test=90101",
            "page_title": "剑16 Test 1 Passage 2",
            "skill_hint": "reading",
            "source_fingerprint": "koolearn:reading:result:90101",
            "dom": {"title": "剑16 Test 1 Passage 2"},
            "network_cache": [
                {
                    "url": "https://liuxue.koolearn.com/api/read/report?testResultId=90101",
                    "method": "GET",
                    "status": 200,
                    "body": {
                        "code": 0,
                        "data": {
                            "paperName": "剑16 Test 1 Passage 2",
                            "skill": "reading",
                            "questions": [
                                {
                                    "q_num": i,
                                    "part": 2,
                                    "correct_answer": "TRUE",
                                    "user_answer": "TRUE" if i < 20 else "FALSE",
                                    "is_correct": i < 20,
                                }
                                for i in range(14, 27)
                            ],
                        },
                    },
                }
            ],
        }

        parsed = _cli("parse-capture", payload)
        assert parsed["mode"] == "structured"
        assert parsed["raw_score"] == 6
        assert parsed["total_questions"] == 13
        assert parsed["band_score"] is None
        assert parsed["part_breakdown"] == {"p2": 6}

        saved = _cli("save-capture", payload, db_path)
        assert saved["mode"] == "objective"

        with _open_conn(db_path) as conn:
            row = conn.execute(
                "SELECT raw_score, band_score, total_questions, part_breakdown_json FROM practice_logs WHERE id = ?;",
                (saved["id"],),
            ).fetchone()
            assert row[0] == 6
            assert row[1] is None
            assert row[2] == 13
            assert json.loads(row[3]) == {"p2": 6}

        logs_resp = _cli("practice-logs", {"skill": "reading"}, db_path)
        assert len(logs_resp["logs"]) == 1
        entry = logs_resp["logs"][0]
        assert entry["is_single_section"] is True
        assert entry["band_score"] is None
        assert entry["official_band_score"] is None
        assert entry["raw_score_summary"] == "6/13 (46%)"


class TestAutoAssemblyAndDashboardKPI:
    def test_incomplete_reading_p1_and_p2_excludes_fake_band_while_keeping_diagnostics_and_review_summary(
        self, tmp_path: Path
    ) -> None:
        db_path = tmp_path / "incomplete_p1_p2.db"
        _run_init_db(db_path)

        with _open_conn(db_path) as conn:
            # Mirror real legacy rows: P1 (12/13, legacy band 8.5) & P2 (6/13, legacy band 5.0)
            _insert_objective_log(
                conn,
                practiced_date="2026-12-04",
                skill="reading",
                test_name="剑16 Test 1 Passage 1",
                part_specs=[(1, 12, 13)],
                band_score=8.5,
                part_breakdown_json='{"p1":12,"p2":0,"p3":0}',
                created_at="2026-12-04 23:49:35",
                error_type="paraphrase_miss",
            )
            _insert_objective_log(
                conn,
                practiced_date="2026-12-05",
                skill="reading",
                test_name="剑16 Test 1 Passage 2",
                part_specs=[(2, 6, 13)],
                band_score=5.0,
                part_breakdown_json='{"p1":0,"p2":6,"p3":0}',
                created_at="2026-12-05 01:34:29",
                error_type="tfng_logic",
            )
            conn.commit()

        snap = _cli("dashboard-snapshot", {}, db_path)
        assert snap["overall"] is None
        assert snap["skills"]["reading"] is None
        assert snap["trend_points"] == []

        # Diagnostics must still accurately populate Reading Passage accuracy and errors,
        # and weakest_skill must select reading so the user can view Reading diagnostics immediately.
        diag = snap["diagnostics"]
        assert diag["weakest_skill"] == "reading"
        passages = {p["part"]: p for p in diag["reading_passages"]}
        assert passages[1]["correct"] == 12 and passages[1]["total"] == 13
        assert passages[2]["correct"] == 6 and passages[2]["total"] == 13
        assert passages[3]["correct"] == 0 and passages[3]["total"] == 0

        r_errors = {e["error_type"]: e["count"] for e in diag["reading_errors"]}
        assert r_errors == {"tfng_logic": 7, "paraphrase_miss": 1}

        # Review logs display raw score & accuracy instead of legacy 8.5 / 5.0
        logs = _cli("practice-logs", {"skill": "reading"}, db_path)["logs"]
        by_name = {row["test_name"]: row for row in logs}
        assert by_name["剑16 Test 1 Passage 1"]["is_single_section"] is True
        assert by_name["剑16 Test 1 Passage 1"]["official_band_score"] is None
        assert by_name["剑16 Test 1 Passage 1"]["raw_score_summary"] == "12/13 (92%)"
        assert by_name["剑16 Test 1 Passage 2"]["is_single_section"] is True
        assert by_name["剑16 Test 1 Passage 2"]["official_band_score"] is None
        assert by_name["剑16 Test 1 Passage 2"]["raw_score_summary"] == "6/13 (46%)"

    def test_completed_reading_p1_p2_p3_assembles_single_official_band_dated_on_latest_part(
        self, tmp_path: Path
    ) -> None:
        db_path = tmp_path / "assembled_reading.db"
        _run_init_db(db_path)

        with _open_conn(db_path) as conn:
            _insert_objective_log(
                conn,
                practiced_date="2026-12-04",
                skill="reading",
                test_name="剑16 Test 1 Passage 1",
                part_specs=[(1, 12, 13)],
                band_score=8.5,
                created_at="2026-12-04 23:49:35",
            )
            _insert_objective_log(
                conn,
                practiced_date="2026-12-05",
                skill="reading",
                test_name="剑16 Test 1 Part 2",
                part_specs=[(2, 6, 13)],
                band_score=None,
                created_at="2026-12-05 01:34:29",
            )
            p3_id = _insert_objective_log(
                conn,
                practiced_date="2026-12-05",
                skill="reading",
                test_name="剑16 Test 1 Passage 3",
                part_specs=[(3, 11, 14)],
                band_score=None,
                created_at="2026-12-05 02:08:34",
            )
            conn.commit()

        # Combined raw = 12 + 6 + 11 = 29 / 40 -> Academic Reading Band 6.5
        snap = _cli("dashboard-snapshot", {}, db_path)
        assert snap["skills"]["reading"] == pytest.approx(6.5, abs=1e-6)
        assert len(snap["trend_points"]) == 1
        pt = snap["trend_points"][0]
        assert pt["log_id"] == p3_id
        assert pt["skill"] == "reading"
        assert pt["practiced_date"] == "2026-12-05"
        assert pt["band_score"] == 6.5
        assert pt["test_name"] == "剑16 Test 1"

    def test_listening_requires_all_four_parts_and_uses_official_listening_table(
        self, tmp_path: Path
    ) -> None:
        db_path = tmp_path / "assembled_listening.db"
        _run_init_db(db_path)

        with _open_conn(db_path) as conn:
            _insert_objective_log(
                conn,
                practiced_date="2026-12-01",
                skill="listening",
                test_name="C18 T2 Part 1",
                part_specs=[(1, 9, 10)],
                created_at="2026-12-01 10:00:00",
                error_type="spelling_form",
            )
            _insert_objective_log(
                conn,
                practiced_date="2026-12-01",
                skill="listening",
                test_name="C18 Test 2 Section 2",
                part_specs=[(2, 8, 10)],
                created_at="2026-12-01 11:00:00",
                error_type="distractor_trap",
            )
            _insert_objective_log(
                conn,
                practiced_date="2026-12-02",
                skill="listening",
                test_name="C18 Test 2 P3",
                part_specs=[(3, 8, 10)],
                created_at="2026-12-02 09:00:00",
                error_type="lost_track",
            )
            conn.commit()

        # Only P1-P3 -> still incomplete!
        snap_before = _cli("dashboard-snapshot", {}, db_path)
        assert snap_before["skills"]["listening"] is None
        assert snap_before["trend_points"] == []

        with _open_conn(db_path) as conn:
            p4_id = _insert_objective_log(
                conn,
                practiced_date="2026-12-03",
                skill="listening",
                test_name="C18 Test 2 Part 4",
                part_specs=[(4, 7, 10)],
                created_at="2026-12-03 18:30:00",
                error_type="missed_blank",
            )
            conn.commit()

        # Combined raw = 9 + 8 + 8 + 7 = 32 / 40 -> Listening Band 7.5 (Academic Reading would be 7.0)
        snap_after = _cli("dashboard-snapshot", {}, db_path)
        assert snap_after["skills"]["listening"] == pytest.approx(7.5, abs=1e-6)
        assert len(snap_after["trend_points"]) == 1
        pt = snap_after["trend_points"][0]
        assert pt["log_id"] == p4_id
        assert pt["practiced_date"] == "2026-12-03"
        assert pt["skill"] == "listening"
        assert pt["band_score"] == 7.5
        assert pt["test_name"] == "C18 Test 2"

    def test_retake_uses_latest_attempt_per_part_deterministically(self, tmp_path: Path) -> None:
        db_path = tmp_path / "retake_precedence.db"
        _run_init_db(db_path)

        with _open_conn(db_path) as conn:
            _insert_objective_log(
                conn,
                practiced_date="2026-12-04",
                skill="reading",
                test_name="剑16 Test 1 Passage 1",
                part_specs=[(1, 12, 13)],
                created_at="2026-12-04 20:00:00",
            )
            # First P2 attempt: 6/13
            _insert_objective_log(
                conn,
                practiced_date="2026-12-05",
                skill="reading",
                test_name="剑16 Test 1 Passage 2",
                part_specs=[(2, 6, 13)],
                created_at="2026-12-05 01:00:00",
            )
            _insert_objective_log(
                conn,
                practiced_date="2026-12-05",
                skill="reading",
                test_name="剑16 Test 1 Passage 3",
                part_specs=[(3, 11, 14)],
                created_at="2026-12-05 02:00:00",
            )
            # Retake P2 later -> 10/13 (total becomes 12 + 10 + 11 = 33/40 -> Band 7.5 on 2026-12-06)
            retake_id = _insert_objective_log(
                conn,
                practiced_date="2026-12-06",
                skill="reading",
                test_name="剑16 Test 1 Passage 2",
                part_specs=[(2, 10, 13)],
                created_at="2026-12-06 10:00:00",
            )
            conn.commit()

        snap = _cli("dashboard-snapshot", {}, db_path)
        assert snap["skills"]["reading"] == pytest.approx(7.5, abs=1e-6)
        assert len(snap["trend_points"]) == 1
        assert snap["trend_points"][0]["log_id"] == retake_id
        assert snap["trend_points"][0]["practiced_date"] == "2026-12-06"
        assert snap["trend_points"][0]["band_score"] == 7.5

    def test_full_test_coexistence_and_precedence_avoids_double_counting(self, tmp_path: Path) -> None:
        db_path = tmp_path / "full_vs_assembled.db"
        _run_init_db(db_path)

        with _open_conn(db_path) as conn:
            # Single-section P1+P2+P3 for 剑16 Test 1 on 2026-12-05 (raw=29 -> 6.5)
            _insert_objective_log(
                conn,
                practiced_date="2026-12-05",
                skill="reading",
                test_name="剑16 Test 1 Passage 1",
                part_specs=[(1, 12, 13)],
                created_at="2026-12-05 09:00:00",
            )
            _insert_objective_log(
                conn,
                practiced_date="2026-12-05",
                skill="reading",
                test_name="剑16 Test 1 Passage 2",
                part_specs=[(2, 6, 13)],
                created_at="2026-12-05 09:30:00",
            )
            _insert_objective_log(
                conn,
                practiced_date="2026-12-05",
                skill="reading",
                test_name="剑16 Test 1 Passage 3",
                part_specs=[(3, 11, 14)],
                created_at="2026-12-05 10:00:00",
            )
            # Full 40Q log for the SAME 剑16 Test 1 on same date (raw=35 -> 8.0) -> supersedes assembled!
            full_same_id = _insert_objective_log(
                conn,
                practiced_date="2026-12-05",
                skill="reading",
                test_name="剑16 Test 1",
                part_specs=[(1, 12, 13), (2, 11, 13), (3, 12, 14)],
                band_score=8.0,
                created_at="2026-12-05 15:00:00",
            )
            # Separate Test 2 assembled set (raw=30 -> 7.0) -> coexists cleanly!
            _insert_objective_log(
                conn,
                practiced_date="2026-12-07",
                skill="reading",
                test_name="剑16 Test 2 Passage 1",
                part_specs=[(1, 10, 13)],
                created_at="2026-12-07 10:00:00",
            )
            _insert_objective_log(
                conn,
                practiced_date="2026-12-07",
                skill="reading",
                test_name="剑16 Test 2 Passage 2",
                part_specs=[(2, 10, 13)],
                created_at="2026-12-07 10:30:00",
            )
            t2_p3_id = _insert_objective_log(
                conn,
                practiced_date="2026-12-07",
                skill="reading",
                test_name="剑16 Test 2 Passage 3",
                part_specs=[(3, 10, 14)],
                created_at="2026-12-07 11:00:00",
            )
            # Legacy/manual full-test log with 0 question_items and valid band_score=6.0 -> still counts!
            manual_id = conn.execute(
                """
                INSERT INTO practice_logs (practiced_date, skill, source_site, test_name, band_score)
                VALUES ('2026-12-01', 'reading', 'manual', '剑15 Test 1', 6.0);
                """
            ).lastrowid
            conn.commit()

        snap = _cli("dashboard-snapshot", {}, db_path)
        pts = snap["trend_points"]
        assert [(p["log_id"], p["practiced_date"], p["band_score"], p["test_name"]) for p in pts] == [
            (manual_id, "2026-12-01", 6.0, "剑15 Test 1"),
            (full_same_id, "2026-12-05", 8.0, "剑16 Test 1"),
            (t2_p3_id, "2026-12-07", 7.0, "剑16 Test 2"),
        ]
        # Average of latest 3 = (6.0 + 8.0 + 7.0) / 3 = 7.0
        assert snap["skills"]["reading"] == pytest.approx(7.0, abs=1e-6)

    def test_refuses_to_assemble_unidentifiable_parent_names_or_under_38_questions(
        self, tmp_path: Path
    ) -> None:
        db_path = tmp_path / "refuse_assembly.db"
        _run_init_db(db_path)

        with _open_conn(db_path) as conn:
            # Bare "剑16" (no Test number) covering P1, P2, P3 -> MUST refuse to assemble
            _insert_objective_log(conn, practiced_date="2026-12-01", skill="reading", test_name="剑16", part_specs=[(1, 12, 13)])
            _insert_objective_log(conn, practiced_date="2026-12-01", skill="reading", test_name="剑16", part_specs=[(2, 11, 13)])
            _insert_objective_log(conn, practiced_date="2026-12-01", skill="reading", test_name="剑16", part_specs=[(3, 12, 14)])

            # "剑16 Passage 1/2/3" (still missing Test number) -> MUST refuse to assemble
            _insert_objective_log(conn, practiced_date="2026-12-02", skill="reading", test_name="剑16 Passage 1", part_specs=[(1, 12, 13)])
            _insert_objective_log(conn, practiced_date="2026-12-02", skill="reading", test_name="剑16 Passage 2", part_specs=[(2, 11, 13)])
            _insert_objective_log(conn, practiced_date="2026-12-02", skill="reading", test_name="剑16 Passage 3", part_specs=[(3, 12, 14)])

            # Identifiable name "剑17 Test 1", all 3 parts present, but combined total only 15 (< 38) -> MUST refuse
            _insert_objective_log(conn, practiced_date="2026-12-03", skill="reading", test_name="剑17 Test 1 Passage 1", part_specs=[(1, 5, 5)])
            _insert_objective_log(conn, practiced_date="2026-12-03", skill="reading", test_name="剑17 Test 1 Passage 2", part_specs=[(2, 5, 5)])
            _insert_objective_log(conn, practiced_date="2026-12-03", skill="reading", test_name="剑17 Test 1 Passage 3", part_specs=[(3, 5, 5)])
            conn.commit()

        snap = _cli("dashboard-snapshot", {}, db_path)
        assert snap["skills"]["reading"] is None
        assert snap["trend_points"] == []

    def test_part_breakdown_fallback_without_question_items_does_not_corrupt_unpracticed_parts(
        self, tmp_path: Path
    ) -> None:
        db_path = tmp_path / "fallback_no_items.db"
        _run_init_db(db_path)

        with _open_conn(db_path) as conn:
            # Clean non-zero-filled single-section row without question_items
            _insert_objective_log(
                conn,
                practiced_date="2026-12-01",
                skill="reading",
                test_name="剑16 Test 3 Passage 2",
                part_specs=[(2, 10, 13)],
                band_score=None,
                total_questions=13,
                part_breakdown_json='{"p2": 10}',
                create_items=False,
            )
            # Legacy zero-filled single-section row without question_items
            _insert_objective_log(
                conn,
                practiced_date="2026-12-02",
                skill="reading",
                test_name="剑16 Test 3 Passage 1",
                part_specs=[(1, 11, 13)],
                band_score=8.0,
                total_questions=13,
                part_breakdown_json='{"p1": 11, "p2": 0, "p3": 0}',
                create_items=False,
            )
            conn.commit()

        snap = _cli("dashboard-snapshot", {}, db_path)
        assert snap["skills"]["reading"] is None  # Only P1 + P2 so far
        passages = {p["part"]: p for p in snap["diagnostics"]["reading_passages"]}
        assert passages[1]["correct"] == 11 and passages[1]["total"] == 13
        assert passages[2]["correct"] == 10 and passages[2]["total"] == 13
        assert passages[3]["correct"] == 0 and passages[3]["total"] == 0

        # Add P3 without question_items (title + raw_score fallback) -> auto-assembles 11+10+12 = 33/40 -> 7.5
        with _open_conn(db_path) as conn:
            _insert_objective_log(
                conn,
                practiced_date="2026-12-03",
                skill="reading",
                test_name="剑16 Test 3 Passage 3",
                part_specs=[(3, 12, 14)],
                band_score=None,
                total_questions=14,
                part_breakdown_json="{}",
                create_items=False,
            )
            conn.commit()

        snap_complete = _cli("dashboard-snapshot", {}, db_path)
        assert snap_complete["skills"]["reading"] == pytest.approx(7.5, abs=1e-6)
        assert len(snap_complete["trend_points"]) == 1
        assert snap_complete["trend_points"][0]["practiced_date"] == "2026-12-03"

    def test_legacy_zero_filled_part_breakdown_without_title_part_never_fabricates_full_band(
        self, tmp_path: Path
    ) -> None:
        # Case A: 13Q row with test_name='剑16 Test 1' (no Passage suffix) and legacy {"p1":12,"p2":0,"p3":0}
        db_13 = tmp_path / "legacy_zerofill_13q.db"
        _run_init_db(db_13)
        with _open_conn(db_13) as conn:
            _insert_objective_log(
                conn,
                practiced_date="2026-12-04",
                skill="reading",
                test_name="剑16 Test 1",
                part_specs=[(1, 12, 13)],
                band_score=8.5,
                total_questions=13,
                part_breakdown_json='{"p1": 12, "p2": 0, "p3": 0}',
                create_items=False,
            )
            conn.commit()
        snap_13 = _cli("dashboard-snapshot", {}, db_13)
        assert snap_13["skills"]["reading"] is None
        assert snap_13["trend_points"] == []

        # Case B: 26Q P1+P2 row with test_name='剑16 Test 1' and legacy {"p1":12,"p2":10,"p3":0}
        db_26 = tmp_path / "legacy_zerofill_26q.db"
        _run_init_db(db_26)
        with _open_conn(db_26) as conn:
            _insert_objective_log(
                conn,
                practiced_date="2026-12-04",
                skill="reading",
                test_name="剑16 Test 1",
                part_specs=[(1, 12, 13), (2, 10, 13)],
                band_score=6.0,
                total_questions=26,
                part_breakdown_json='{"p1": 12, "p2": 10, "p3": 0}',
                create_items=False,
            )
            conn.commit()
        snap_26 = _cli("dashboard-snapshot", {}, db_26)
        assert snap_26["skills"]["reading"] is None
        assert snap_26["trend_points"] == []

        # Completing P3 (8/14) cleanly assembles 12+10+8 = 30/40 -> 7.0
        with _open_conn(db_26) as conn:
            _insert_objective_log(
                conn,
                practiced_date="2026-12-05",
                skill="reading",
                test_name="剑16 Test 1 Passage 3",
                part_specs=[(3, 8, 14)],
                band_score=None,
                total_questions=14,
                part_breakdown_json='{"p3": 8}',
                create_items=False,
            )
            conn.commit()
        snap_26_done = _cli("dashboard-snapshot", {}, db_26)
        assert snap_26_done["skills"]["reading"] == pytest.approx(7.0, abs=1e-6)
        assert len(snap_26_done["trend_points"]) == 1

        # Case C: 15Q drill with all 3 parts non-zero and no items -> refuses to fabricate 40Q Band
        db_15 = tmp_path / "legacy_all_nonzero_15q.db"
        _run_init_db(db_15)
        with _open_conn(db_15) as conn:
            _insert_objective_log(
                conn,
                practiced_date="2026-12-04",
                skill="reading",
                test_name="剑16 Test 1",
                part_specs=[(1, 5, 5), (2, 5, 5), (3, 5, 5)],
                band_score=None,
                total_questions=15,
                part_breakdown_json='{"p1": 5, "p2": 5, "p3": 5}',
                create_items=False,
            )
            conn.commit()
        snap_15 = _cli("dashboard-snapshot", {}, db_15)
        assert snap_15["skills"]["reading"] is None
        assert snap_15["trend_points"] == []

    def test_compact_chinese_and_trailing_skill_label_test_names_assemble_cleanly(
        self, tmp_path: Path
    ) -> None:
        # 1. C16T1P1..3 compact format
        db_compact = tmp_path / "compact_names.db"
        _run_init_db(db_compact)
        with _open_conn(db_compact) as conn:
            _insert_objective_log(conn, practiced_date="2026-12-01", skill="reading", test_name="C16T1P1", part_specs=[(1, 10, 13)])
            _insert_objective_log(conn, practiced_date="2026-12-01", skill="reading", test_name="C16T1P2", part_specs=[(2, 10, 13)])
            _insert_objective_log(conn, practiced_date="2026-12-01", skill="reading", test_name="C16T1P3", part_specs=[(3, 10, 14)])
            # 2. 剑16Test1Passage1..3 compact format
            _insert_objective_log(conn, practiced_date="2026-12-02", skill="reading", test_name="剑16Test1Passage1", part_specs=[(1, 12, 13)])
            _insert_objective_log(conn, practiced_date="2026-12-02", skill="reading", test_name="剑16Test1Passage2", part_specs=[(2, 11, 13)])
            _insert_objective_log(conn, practiced_date="2026-12-02", skill="reading", test_name="剑16Test1Passage3", part_specs=[(3, 12, 14)])
            # 3. 剑雅16 mixed spacing + leading zero in Test 01
            _insert_objective_log(conn, practiced_date="2026-12-03", skill="reading", test_name="剑雅16 Test 1 Passage 1", part_specs=[(1, 9, 13)])
            _insert_objective_log(conn, practiced_date="2026-12-03", skill="reading", test_name="剑雅 16 Test 01 Passage 2", part_specs=[(2, 9, 13)])
            _insert_objective_log(conn, practiced_date="2026-12-03", skill="reading", test_name="剑雅16Test1 Passage 3", part_specs=[(3, 9, 14)])
            # 4. Trailing Chinese skill label ("... Passage N 阅读")
            _insert_objective_log(conn, practiced_date="2026-12-04", skill="reading", test_name="剑18 Test 2 Passage 1 阅读", part_specs=[(1, 11, 13)])
            _insert_objective_log(conn, practiced_date="2026-12-04", skill="reading", test_name="剑18 Test 2 Passage 2 阅读", part_specs=[(2, 11, 13)])
            _insert_objective_log(conn, practiced_date="2026-12-04", skill="reading", test_name="剑18 Test 2 Passage 3 阅读", part_specs=[(3, 11, 14)])
            # 5. Unspaced Chinese numbered mock ("全真模考1 Passage N")
            _insert_objective_log(conn, practiced_date="2026-12-05", skill="reading", test_name="全真模考1 Passage 1", part_specs=[(1, 8, 13)])
            _insert_objective_log(conn, practiced_date="2026-12-05", skill="reading", test_name="全真模考 01 Passage 2", part_specs=[(2, 8, 13)])
            _insert_objective_log(conn, practiced_date="2026-12-05", skill="reading", test_name="全真模考1 Passage 3", part_specs=[(3, 7, 14)])
            conn.commit()

        snap = _cli("dashboard-snapshot", {}, db_compact)
        pts = [(p["practiced_date"], p["test_name"], p["band_score"]) for p in snap["trend_points"]]
        assert pts == [
            ("2026-12-01", "C16 Test 1", 7.0),        # 30/40
            ("2026-12-02", "剑16 Test 1", 8.0),       # 35/40
            ("2026-12-03", "剑雅16 Test 1", 6.5),     # 27/40
            ("2026-12-04", "剑18 Test 2", 7.5),       # 33/40
            ("2026-12-05", "全真模考1", 6.0),         # 23/40
        ]

        # Also verify DatabaseManager fallback accuracy with total_questions=0 and trailing "阅读" does not corrupt P1/P3
        db_fallback = tmp_path / "trailing_skill_fallback.db"
        _run_init_db(db_fallback)
        with _open_conn(db_fallback) as conn:
            _insert_objective_log(
                conn,
                practiced_date="2026-12-05",
                skill="reading",
                test_name="剑16 Test 1 Passage 2 阅读",
                part_specs=[(2, 6, 13)],
                band_score=5.0,
                total_questions=0,
                part_breakdown_json='{"p1": 0, "p2": 6, "p3": 0}',
                create_items=False,
            )
            conn.commit()
        snap_fb = _cli("dashboard-snapshot", {}, db_fallback)
        passages = {p["part"]: p for p in snap_fb["diagnostics"]["reading_passages"]}
        assert passages[1]["total"] == 0
        assert passages[2]["correct"] == 6 and passages[2]["total"] == 13
        assert passages[3]["total"] == 0

    def test_combined_question_boundary_37_refused_38_39_scaled_40_exact(self, tmp_path: Path) -> None:
        # 37Q total (12 + 12 + 13) -> refused (< 38)
        db_37 = tmp_path / "boundary_37.db"
        _run_init_db(db_37)
        with _open_conn(db_37) as conn:
            _insert_objective_log(conn, practiced_date="2026-12-01", skill="reading", test_name="剑17 Test 1 Passage 1", part_specs=[(1, 10, 12)])
            _insert_objective_log(conn, practiced_date="2026-12-01", skill="reading", test_name="剑17 Test 1 Passage 2", part_specs=[(2, 10, 12)])
            _insert_objective_log(conn, practiced_date="2026-12-01", skill="reading", test_name="剑17 Test 1 Passage 3", part_specs=[(3, 10, 13)])
            conn.commit()
        snap_37 = _cli("dashboard-snapshot", {}, db_37)
        assert snap_37["skills"]["reading"] is None
        assert snap_37["trend_points"] == []

        # 38Q (28/38 -> round(29.47)=29 -> 6.5), 39Q (30/39 -> round(30.77)=31 -> 7.0), 40Q (29/40 -> exact 29 -> 6.5)
        db_valid = tmp_path / "boundary_38_39_40.db"
        _run_init_db(db_valid)
        with _open_conn(db_valid) as conn:
            _insert_objective_log(conn, practiced_date="2026-12-01", skill="reading", test_name="剑17 Test 1 Passage 1", part_specs=[(1, 10, 12)])
            _insert_objective_log(conn, practiced_date="2026-12-01", skill="reading", test_name="剑17 Test 1 Passage 2", part_specs=[(2, 9, 13)])
            _insert_objective_log(conn, practiced_date="2026-12-01", skill="reading", test_name="剑17 Test 1 Passage 3", part_specs=[(3, 9, 13)])

            _insert_objective_log(conn, practiced_date="2026-12-02", skill="reading", test_name="剑17 Test 2 Passage 1", part_specs=[(1, 10, 13)])
            _insert_objective_log(conn, practiced_date="2026-12-02", skill="reading", test_name="剑17 Test 2 Passage 2", part_specs=[(2, 10, 13)])
            _insert_objective_log(conn, practiced_date="2026-12-02", skill="reading", test_name="剑17 Test 2 Passage 3", part_specs=[(3, 10, 13)])

            _insert_objective_log(conn, practiced_date="2026-12-03", skill="reading", test_name="剑17 Test 3 Passage 1", part_specs=[(1, 12, 13)])
            _insert_objective_log(conn, practiced_date="2026-12-03", skill="reading", test_name="剑17 Test 3 Passage 2", part_specs=[(2, 6, 13)])
            _insert_objective_log(conn, practiced_date="2026-12-03", skill="reading", test_name="剑17 Test 3 Passage 3", part_specs=[(3, 11, 14)])
            conn.commit()

        snap_valid = _cli("dashboard-snapshot", {}, db_valid)
        assert [(p["practiced_date"], p["test_name"], p["band_score"]) for p in snap_valid["trend_points"]] == [
            ("2026-12-01", "剑17 Test 1", 6.5),
            ("2026-12-02", "剑17 Test 2", 7.0),
            ("2026-12-03", "剑17 Test 3", 6.5),
        ]

    def test_earlier_full_test_and_later_assembled_retake_coexist_chronologically(
        self, tmp_path: Path
    ) -> None:
        db_path = tmp_path / "full_earlier_assembled_later.db"
        _run_init_db(db_path)

        with _open_conn(db_path) as conn:
            full_id = _insert_objective_log(
                conn,
                practiced_date="2026-12-01",
                skill="reading",
                test_name="剑16 Test 1",
                part_specs=[(1, 8, 13), (2, 8, 13), (3, 8, 14)],
                band_score=6.0,
                created_at="2026-12-01 10:00:00",
            )
            _insert_objective_log(
                conn,
                practiced_date="2026-12-04",
                skill="reading",
                test_name="剑16 Test 1 Passage 1",
                part_specs=[(1, 11, 13)],
                created_at="2026-12-04 09:00:00",
            )
            _insert_objective_log(
                conn,
                practiced_date="2026-12-05",
                skill="reading",
                test_name="剑16 Test 1 Passage 2",
                part_specs=[(2, 10, 13)],
                created_at="2026-12-05 09:00:00",
            )
            p3_id = _insert_objective_log(
                conn,
                practiced_date="2026-12-05",
                skill="reading",
                test_name="剑16 Test 1 Passage 3",
                part_specs=[(3, 11, 14)],
                created_at="2026-12-05 10:00:00",
            )
            conn.commit()

        snap = _cli("dashboard-snapshot", {}, db_path)
        assert [(p["log_id"], p["practiced_date"], p["band_score"], p["test_name"]) for p in snap["trend_points"]] == [
            (full_id, "2026-12-01", 6.0, "剑16 Test 1"),
            (p3_id, "2026-12-05", 7.0, "剑16 Test 1"),
        ]
        assert snap["skills"]["reading"] == pytest.approx(6.5, abs=1e-6)


class TestDynamicTrendYAxisScale:
    def test_default_base_range_for_empty_and_midband_scores(self) -> None:
        empty = _cli("trend-y-axis", {"scores": []})
        assert empty["ticks"] == [5.5, 6.0, 6.5, 7.0, 7.5]
        assert empty["lower"] == pytest.approx(5.35, abs=1e-6)
        assert empty["upper"] == pytest.approx(7.65, abs=1e-6)

        mid = _cli("trend-y-axis", {"scores": [6.0, 6.5, 7.0]})
        assert mid["ticks"] == [5.5, 6.0, 6.5, 7.0, 7.5]
        assert mid["lower"] == pytest.approx(5.35, abs=1e-6)
        assert mid["upper"] == pytest.approx(7.65, abs=1e-6)

    def test_expands_ticks_and_domain_to_enclose_extreme_and_fractional_scores(self) -> None:
        wide = _cli("trend-y-axis", {"scores": [5.0, 8.5]})
        assert wide["ticks"] == [5.0, 5.5, 6.0, 6.5, 7.0, 7.5, 8.0, 8.5]
        assert wide["lower"] == pytest.approx(4.85, abs=1e-6)
        assert wide["upper"] == pytest.approx(8.65, abs=1e-6)

        fractional = _cli("trend-y-axis", {"scores": [5.25, 7.75]})
        assert fractional["ticks"] == [5.0, 5.5, 6.0, 6.5, 7.0, 7.5, 8.0]
        assert fractional["lower"] <= 5.0 <= 5.25
        assert 7.75 <= 8.0 <= fractional["upper"]

        clamped = _cli("trend-y-axis", {"scores": [0.0, 9.0]})
        assert clamped["ticks"][0] == 0.0
        assert clamped["ticks"][-1] == 9.0
        assert len(clamped["ticks"]) == 19
        assert clamped["lower"] == pytest.approx(0.0, abs=1e-6)
        assert clamped["upper"] == pytest.approx(9.0, abs=1e-6)
