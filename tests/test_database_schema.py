from __future__ import annotations

import json
import sqlite3
import threading
from pathlib import Path

import pytest

from conftest import (
    BUILD_DIR,
    FIXTURES_DIR,
    INIT_DB_SCRIPT,
    LEGACY_V6_STUDY_CLIPS_DDL,
    REPO_ROOT,
    compile_and_run_swift,
    db_indexes,
    db_tables,
    init_db,
    load_script_module,
    open_conn,
    run_cli_raw,
    table_columns,
)

EXPECTED_TABLES: dict[str, set[str]] = {
    "settings": {"key", "value", "updated_at"},
    "practice_logs": {
        "id", "practiced_date", "skill", "test_name", "raw_score", "band_score",
        "total_questions", "part_breakdown_json", "notes", "writing_submission_id",
        "speaking_session_id", "capture_fingerprint", "source_url", "created_at",
    },
    "question_items": {
        "id", "log_id", "q_num", "part", "question_type", "question_text", "user_answer", "correct_answer",
        "is_correct", "is_guessed", "auto_error_type", "agy_error_type", "agy_diagnosis",
        "group_index", "options_json", "official_explanation", "evidence_anchor_json", "created_at",
    },
    "raw_captures": {"id", "source_url", "page_title", "skill_hint", "payload_json", "status", "linked_log_id", "created_at"},
    "writing_submissions": {
        "id", "task_type", "test_name", "prompt_text", "image_path", "extra_image_paths_json", "essay_text",
        "word_count", "duration_sec", "status", "band_overall", "tr_score", "cc_score", "lr_score", "gra_score",
        "feedback_md", "review_json", "capture_fingerprint", "source_url", "created_at", "graded_at",
    },
    "speaking_sessions": {
        "id", "practiced_date", "topic_title", "part_scope", "status", "band_overall",
        "fc_score", "lr_score", "gra_score", "p_score", "summary_md", "review_json",
        "capture_fingerprint", "source_url", "graded_at", "created_at", "updated_at",
    },
    "speaking_turns": {
        "id", "session_id", "part", "turn_order", "source_question_key", "examiner_question",
        "question_audio_url", "question_audio_local_path", "question_audio_duration_sec",
        "user_audio_url", "user_audio_local_path", "user_audio_duration_sec", "user_transcript",
        "turn_feedback", "analysis_json", "model_answer_text", "model_answer_audio_local_path",
        "model_answer_audio_duration_sec", "created_at", "updated_at",
    },
    "study_clips": {
        "id", "selected_text", "context_sentence", "highlight_start", "highlight_end", "note", "meaning",
        "priority", "skill", "source_test", "source_url", "is_mastered", "mastered_at",
        "recall_streak", "last_recalled_at", "created_at", "updated_at",
    },
    "practice_materials": {
        "id", "log_id", "part", "title", "content_blocks_json", "question_groups_json",
        "audio_url", "audio_local_path", "created_at", "updated_at",
    },
    "review_drills": {
        "id", "skill", "drill_kind", "log_id", "question_item_id", "writing_submission_id",
        "speaking_session_id", "speaking_turn_id", "sort_order", "payload_json",
        "explanation", "review_status", "user_audio_local_path", "user_audio_duration_sec",
        "user_transcript", "agy_feedback", "is_passed", "passed_at", "attempt_count",
        "last_attempt_at", "created_at", "updated_at",
    },
    "obs_sessions": {
        "session_id", "started_at", "ended_at", "app_version", "build_version",
        "git_sha", "os_version", "schema_version",
    },
    "obs_ui_events": {"id", "session_id", "ts", "event_type", "entity_type", "entity_id", "duration_ms", "meta_json"},
    "obs_audio_play_spans": {"id", "session_id", "ts", "log_id", "part_index", "start_sec", "end_sec", "playback_rate", "trigger"},
    "obs_capture_runs": {
        "id", "run_id", "session_id", "ts", "source_url", "page_kind", "capture_fingerprint", "outcome",
        "parse_ms", "media_ms", "db_ms", "payload_bytes", "error_code", "error_detail",
        "raw_capture_id", "quality_json", "anomalies_json", "richness_before", "richness_after", "meta_json",
        "saved_log_id", "target_table", "attempt_group_id", "parse_source",
    },
    "obs_perf_samples": {"id", "session_id", "ts", "sample_kind", "metric_name", "value", "unit", "meta_json"},
}

EXPECTED_INDEXES: set[str] = {
    "idx_logs_skill_date", "idx_logs_date_id", "idx_logs_capture_fingerprint",
    "idx_logs_writing_sub", "idx_logs_speaking_sess",
    "idx_writing_capture_fingerprint", "idx_writing_created_id", "idx_writing_status_task",
    "idx_speaking_date_id", "idx_speaking_capture_fingerprint", "idx_speaking_status_date_id",
    "idx_sturns_session", "idx_sturns_session_qkey",
    "idx_question_items_log_qnum", "idx_qitems_log_part_qnum", "idx_qitems_wrong_or_guessed_cover",
    "idx_clips_mastered_date", "idx_clips_mastered_priority_date", "idx_clips_skill_source",
    "idx_raw_captures_status_created", "idx_raw_captures_linked_log",
    "idx_obs_ui_events_ts", "idx_obs_ui_events_session_ts", "idx_obs_ui_events_type_ts",
    "idx_obs_audio_spans_log_part", "idx_obs_audio_spans_ts", "idx_obs_audio_spans_session",
    "idx_obs_capture_runs_ts", "idx_obs_capture_runs_outcome_ts", "idx_obs_capture_runs_fingerprint",
    "idx_obs_capture_runs_raw_capture", "idx_obs_capture_runs_session", "idx_obs_capture_runs_group",
    "idx_obs_perf_samples_kind_metric_ts", "idx_obs_perf_samples_ts",
    "idx_review_drills_log", "idx_review_drills_writing", "idx_review_drills_speaking",
    "idx_review_drills_qitem", "idx_review_drills_sturn",
}

PRUNED_OBSOLETE_INDEXES: set[str] = {
    "idx_qitems_log", "idx_qitems_error", "idx_qitems_log_part_correct",
    "idx_qitems_log_correct_qnum", "idx_qitems_log_error_cover",
    "idx_logs_skill_date_id", "idx_writing_status_band", "idx_clips_test",
    "idx_clips_mastered_skill_date", "idx_clips_mastered_updated",
    "idx_clips_skill_source_updated", "idx_clips_dedup_norm",
    "idx_clips_dedup_selected", "idx_clips_skill_trim_source",
    "idx_clips_skill_lower_source_updated",
    "idx_materials_log", "idx_raw_captures_status",
    "idx_plans_active_id", "idx_plan_tasks_plan_sort",
    "idx_obs_ui_events_entity", "idx_obs_perf_samples_session",
}

PRUNED_V91_COLUMNS: dict[str, set[str]] = {
    "practice_logs": {"criteria_json", "source_site", "duration_min"},
    "speaking_sessions": {"source_site", "duration_min"},
    "practice_materials": {"subtitle", "audio_duration_sec"},
    "speaking_turns": {"recorded_at"},
    "question_items": {"transcript_excerpt"},
    "obs_capture_runs": {"js_retries"},
    "obs_sessions": {"process_name"},
    "review_drills": {"focus_label"},
}

_LEGACY_V7_PLANS_DDL = """
DROP TABLE IF EXISTS plan_tasks;
DROP TABLE IF EXISTS plans;
CREATE TABLE plans (
    id                  INTEGER PRIMARY KEY AUTOINCREMENT,
    is_active           INTEGER NOT NULL DEFAULT 1,
    diagnosis_summary   TEXT NOT NULL,
    top_weaknesses_json TEXT NOT NULL DEFAULT '[]',
    speaking_focus_json TEXT NOT NULL DEFAULT '{}',
    created_at          TEXT NOT NULL DEFAULT (datetime('now', 'localtime'))
);
CREATE TABLE plan_tasks (
    id          INTEGER PRIMARY KEY AUTOINCREMENT,
    plan_id     INTEGER NOT NULL REFERENCES plans(id) ON DELETE CASCADE,
    sort_order  INTEGER NOT NULL DEFAULT 0,
    skill       TEXT NOT NULL,
    title       TEXT NOT NULL,
    detail      TEXT DEFAULT '',
    target_path TEXT DEFAULT '',
    is_done     INTEGER NOT NULL DEFAULT 0,
    done_at     TEXT
);
CREATE INDEX IF NOT EXISTS idx_plans_active_id ON plans(is_active, id DESC);
CREATE INDEX IF NOT EXISTS idx_plan_tasks_plan_sort ON plan_tasks(plan_id, sort_order, id);
"""

_LEGACY_V91_PLANS_DDL = """
DROP TABLE IF EXISTS plan_tasks;
DROP TABLE IF EXISTS plans;
CREATE TABLE plans (
    id                  INTEGER PRIMARY KEY AUTOINCREMENT,
    is_active           INTEGER NOT NULL DEFAULT 1,
    speaking_focus_json TEXT NOT NULL DEFAULT '{}',
    created_at          TEXT NOT NULL DEFAULT (datetime('now', 'localtime'))
);
CREATE TABLE plan_tasks (
    id          INTEGER PRIMARY KEY AUTOINCREMENT,
    plan_id     INTEGER NOT NULL REFERENCES plans(id) ON DELETE CASCADE,
    sort_order  INTEGER NOT NULL DEFAULT 0,
    skill       TEXT NOT NULL,
    title       TEXT NOT NULL,
    target_path TEXT DEFAULT '',
    is_done     INTEGER NOT NULL DEFAULT 0,
    done_at     TEXT
);
CREATE INDEX IF NOT EXISTS idx_plans_active_id ON plans(is_active, id DESC);
CREATE INDEX IF NOT EXISTS idx_plan_tasks_plan_sort ON plan_tasks(plan_id, sort_order, id);
"""


def _open(db_path: Path) -> sqlite3.Connection:
    conn = open_conn(db_path)
    conn.execute("PRAGMA busy_timeout = 5000;")
    return conn


def _insert_sample_speaking_session(conn: sqlite3.Connection) -> tuple[int, dict]:
    sample = json.loads((FIXTURES_DIR / "speaking_session_sample.json").read_text(encoding="utf-8"))
    sid = int(conn.execute(
        "INSERT INTO speaking_sessions (practiced_date, topic_title, band_overall, fc_score, lr_score, "
        "gra_score, p_score, summary_md) "
        "VALUES (?, ?, ?, ?, ?, ?, ?, ?);",
        tuple(sample[k] for k in (
            "practiced_date", "topic_title", "band_overall", "fc_score", "lr_score", "gra_score", "p_score",
            "summary_md"
        )),
    ).lastrowid)
    return sid, sample


def _build_legacy_v4_script(*, v42: bool) -> str:
    ver, ret_date = ("4.2", "2027-03-01") if v42 else ("4.0", "2027-04-15")
    w_extra = "capture_fingerprint TEXT NOT NULL DEFAULT ''," if v42 else ""
    l_cols = "band_score REAL, total_questions INTEGER," if v42 else "band_score REAL NOT NULL,"
    l_fp = "capture_fingerprint TEXT NOT NULL DEFAULT ''," if v42 else ""
    clips_ddl = """
    CREATE TABLE study_clips (
        id INTEGER PRIMARY KEY AUTOINCREMENT, selected_text TEXT NOT NULL, context_sentence TEXT NOT NULL,
        highlight_start INTEGER NOT NULL DEFAULT 0, highlight_end INTEGER NOT NULL DEFAULT 0,
        note TEXT NOT NULL DEFAULT '', skill TEXT NOT NULL DEFAULT 'reading' CHECK(skill IN ('listening','reading','writing','speaking')),
        source_test TEXT NOT NULL DEFAULT '', source_url TEXT NOT NULL DEFAULT '',
        is_mastered INTEGER NOT NULL DEFAULT 0 CHECK(is_mastered IN (0, 1)), mastered_at TEXT,
        created_at TEXT NOT NULL DEFAULT (datetime('now')), updated_at TEXT NOT NULL DEFAULT (datetime('now'))
    );
    """ if v42 else ""
    return f"""
    PRAGMA foreign_keys = ON;
    CREATE TABLE settings (key TEXT PRIMARY KEY, value TEXT NOT NULL, updated_at TEXT NOT NULL DEFAULT (datetime('now')));
    INSERT INTO settings (key, value) VALUES ('schema_version', '{ver}'), ('return_date', '{ret_date}');
    CREATE TABLE writing_submissions (
        id INTEGER PRIMARY KEY AUTOINCREMENT, task_type TEXT NOT NULL CHECK(task_type IN ('task1','task2')),
        test_name TEXT NOT NULL DEFAULT '', prompt_text TEXT NOT NULL, image_path TEXT NOT NULL DEFAULT '',
        essay_text TEXT NOT NULL, word_count INTEGER NOT NULL DEFAULT 0, duration_sec INTEGER NOT NULL DEFAULT 0,
        status TEXT NOT NULL DEFAULT 'submitted' CHECK(status IN ('submitted','graded')),
        band_overall REAL, tr_score REAL, cc_score REAL, lr_score REAL, gra_score REAL,
        feedback_md TEXT NOT NULL DEFAULT '', {w_extra}
        created_at TEXT NOT NULL DEFAULT (datetime('now')), graded_at TEXT
    );
    CREATE TABLE speaking_sessions (
        id INTEGER PRIMARY KEY AUTOINCREMENT, practiced_date TEXT NOT NULL, topic_title TEXT NOT NULL,
        duration_min INTEGER DEFAULT 0, band_overall REAL NOT NULL, fc_score REAL NOT NULL,
        lr_score REAL NOT NULL, gra_score REAL NOT NULL, p_score REAL NOT NULL,
        summary_md TEXT NOT NULL DEFAULT '', created_at TEXT NOT NULL DEFAULT (datetime('now'))
    );
    CREATE TABLE practice_logs (
        id INTEGER PRIMARY KEY AUTOINCREMENT, practiced_date TEXT NOT NULL,
        skill TEXT NOT NULL CHECK(skill IN ('listening','reading','writing','speaking')),
        source_site TEXT NOT NULL DEFAULT 'koolearn', test_name TEXT NOT NULL DEFAULT '',
        duration_min INTEGER DEFAULT 0, raw_score INTEGER, {l_cols}
        part_breakdown_json TEXT NOT NULL DEFAULT '{{}}', criteria_json TEXT NOT NULL DEFAULT '{{}}',
        notes TEXT NOT NULL DEFAULT '',
        writing_submission_id INTEGER REFERENCES writing_submissions(id) ON DELETE SET NULL,
        speaking_session_id INTEGER REFERENCES speaking_sessions(id) ON DELETE SET NULL,
        {l_fp} created_at TEXT NOT NULL DEFAULT (datetime('now'))
    );
    CREATE TABLE question_items (
        id INTEGER PRIMARY KEY AUTOINCREMENT, log_id INTEGER NOT NULL REFERENCES practice_logs(id) ON DELETE CASCADE,
        q_num INTEGER NOT NULL, part INTEGER NOT NULL DEFAULT 1, question_type TEXT NOT NULL DEFAULT '',
        question_text TEXT NOT NULL DEFAULT '', user_answer TEXT NOT NULL DEFAULT '', correct_answer TEXT NOT NULL DEFAULT '',
        is_correct INTEGER NOT NULL CHECK(is_correct IN (0, 1)), is_guessed INTEGER NOT NULL DEFAULT 0 CHECK(is_guessed IN (0, 1)),
        transcript_excerpt TEXT NOT NULL DEFAULT '', auto_error_type TEXT NOT NULL DEFAULT '',
        agy_error_type TEXT NOT NULL DEFAULT '', agy_diagnosis TEXT NOT NULL DEFAULT '',
        created_at TEXT NOT NULL DEFAULT (datetime('now'))
    );
    {clips_ddl}
    """


class TestDatabaseInitialization:
    def test_fresh_workspace_creates_all_eleven_tables_and_required_indexes(self, tmp_path: Path) -> None:
        db_path = tmp_path / "ielts.db"
        init_db(db_path)
        assert db_path.exists()
        with _open(db_path) as conn:
            assert len(EXPECTED_TABLES) == 15
            assert len(EXPECTED_TABLES["review_drills"]) == 22
            assert len(EXPECTED_INDEXES) == 40
            assert db_tables(conn) == set(EXPECTED_TABLES.keys())
            assert {"plans", "plan_tasks"}.isdisjoint(db_tables(conn))
            for table_name, expected_cols in EXPECTED_TABLES.items():
                actual_cols = table_columns(conn, table_name)
                msg = f"{table_name}: missing={expected_cols - actual_cols}, extra={actual_cols - expected_cols}"
                assert actual_cols == expected_cols, msg
                if table_name in PRUNED_V91_COLUMNS:
                    assert actual_cols.isdisjoint(PRUNED_V91_COLUMNS[table_name])
            indexes = db_indexes(conn)
            assert indexes == EXPECTED_INDEXES, f"Index mismatch: missing={EXPECTED_INDEXES - indexes}, extra={indexes - EXPECTED_INDEXES}"
            assert indexes.isdisjoint(PRUNED_OBSOLETE_INDEXES), f"Obsolete indexes present: {indexes & PRUNED_OBSOLETE_INDEXES}"
            assert conn.execute("SELECT value FROM settings WHERE key = 'schema_version';").fetchone() == ("11.0",)
            assert conn.execute("PRAGMA user_version;").fetchone() == (1100,)

    def test_fresh_workspace_enables_wal_journal_mode(self, tmp_path: Path) -> None:
        db_path = tmp_path / "ielts.db"
        init_db(db_path)
        with _open(db_path) as conn:
            assert str(conn.execute("PRAGMA journal_mode;").fetchone()[0]).lower() == "wal"

    def test_repeated_initialization_is_idempotent_and_preserves_existing_records(self, tmp_path: Path) -> None:
        db_path = tmp_path / "ielts.db"
        init_db(db_path)
        with _open(db_path) as conn:
            conn.execute("INSERT OR REPLACE INTO settings (key, value) VALUES ('return_date', '2027-03-15');")
            log_id = conn.execute(
                "INSERT INTO practice_logs (practiced_date, skill, test_name, raw_score, band_score) "
                "VALUES ('2026-12-03', 'listening', 'Cambridge 18 Test 1', 25, 6.0);"
            ).lastrowid
            conn.execute(
                "INSERT INTO question_items (log_id, q_num, part, user_answer, correct_answer, is_correct, is_guessed) "
                "VALUES (?, 4, 1, '', 'suitcases', 0, 0);", (log_id,),
            )
            conn.commit()

        init_db(db_path)
        with _open(db_path) as conn:
            assert conn.execute("SELECT value FROM settings WHERE key = 'return_date';").fetchone() == ("2027-03-15",)
            assert conn.execute(
                "SELECT test_name, raw_score, band_score FROM practice_logs WHERE id = ?;",
                (log_id,),
            ).fetchone() == ("Cambridge 18 Test 1", 25, 6.0)
            assert conn.execute("SELECT COUNT(*) FROM question_items WHERE log_id = ?;", (log_id,)).fetchone()[0] == 1

    def test_env_override_creates_database_in_nested_custom_directory(self, tmp_path: Path) -> None:
        nested_db = tmp_path / "isolated_run" / "sub" / "custom_ielts.db"
        init_db(nested_db)
        assert nested_db.exists()
        with _open(nested_db) as conn:
            settings = dict(conn.execute("SELECT key, value FROM settings;").fetchall())
            assert settings.get("return_date") == "2027-03-01" and settings.get("schema_version")


class TestDatabaseIntegrityConstraints:
    @pytest.mark.parametrize(
        "sql",
        [
            pytest.param(
                "INSERT INTO practice_logs (practiced_date, skill, test_name, band_score) "
                "VALUES ('2026-12-03', 'grammar', 'Invalid Skill Test', 6.5);",
                id="invalid_skill",
            ),
            pytest.param(
                "INSERT INTO raw_captures (source_url, payload_json, status) "
                "VALUES ('https://ielts.koolearn.com/report/1', '{}', 'archived');",
                id="invalid_raw_status",
            ),
            pytest.param(
                "INSERT INTO writing_submissions (task_type, prompt_text, essay_text, word_count, status) "
                "VALUES ('task3', 'Prompt', 'Essay body', 200, 'submitted');",
                id="invalid_task_type",
            ),
            pytest.param(
                "INSERT INTO writing_submissions (task_type, prompt_text, essay_text, word_count, status) "
                "VALUES ('task2', 'Prompt', 'Essay body', 260, 'draft');",
                id="invalid_writing_status",
            ),
        ],
    )
    def test_check_constraints_reject_invalid_enum_values(self, tmp_path: Path, sql: str) -> None:
        db_path = tmp_path / "ielts.db"
        init_db(db_path)
        with _open(db_path) as conn:
            with pytest.raises(sqlite3.IntegrityError):
                conn.execute(sql)

    def test_speaking_turn_rejects_part_outside_one_to_three(self, tmp_path: Path) -> None:
        db_path = tmp_path / "ielts.db"
        init_db(db_path)
        with _open(db_path) as conn:
            sid, _ = _insert_sample_speaking_session(conn)
            for invalid_part in (0, 4):
                with pytest.raises(sqlite3.IntegrityError):
                    conn.execute(
                        "INSERT INTO speaking_turns (session_id, part, turn_order, examiner_question, "
                        "user_transcript) VALUES (?, ?, 1, 'Question?', 'Answer.');",
                        (sid, invalid_part),
                    )

    def test_deleting_practice_log_cascades_to_question_items(self, tmp_path: Path) -> None:
        db_path = tmp_path / "ielts.db"
        init_db(db_path)
        with _open(db_path) as conn:
            log_id = conn.execute(
                "INSERT INTO practice_logs (practiced_date, skill, test_name, raw_score, band_score) "
                "VALUES ('2026-12-03', 'listening', 'Cambridge 18 Test 1', 25, 6.0);"
            ).lastrowid
            conn.execute(
                "INSERT INTO question_items (log_id, q_num, part, user_answer, correct_answer, is_correct) "
                "VALUES (?, 1, 1, '45', '45', 1), (?, 4, 1, '', 'suitcases', 0);",
                (log_id, log_id),
            )
            conn.commit()
            assert conn.execute("SELECT COUNT(*) FROM question_items;").fetchone()[0] == 2
            conn.execute("DELETE FROM practice_logs WHERE id = ?;", (log_id,))
            conn.commit()
            assert conn.execute("SELECT COUNT(*) FROM question_items;").fetchone()[0] == 0

    def test_deleting_speaking_session_cascades_to_turns_and_nullifies_log_link(self, tmp_path: Path) -> None:
        db_path = tmp_path / "ielts.db"
        init_db(db_path)
        with _open(db_path) as conn:
            sid, sample = _insert_sample_speaking_session(conn)
            conn.executemany(
                "INSERT INTO speaking_turns (session_id, part, turn_order, examiner_question, user_transcript, "
                "turn_feedback) VALUES (?, ?, ?, ?, ?, ?);",
                [(
                    sid, t["part"], t["turn_order"], t["examiner_question"], t["user_transcript"], t["turn_feedback"]
                ) for t in sample["turns"]],
            )
            log_id = conn.execute(
                "INSERT INTO practice_logs (practiced_date, skill, test_name, band_score, "
                "speaking_session_id) VALUES (?, 'speaking', ?, ?, ?);",
                (sample["practiced_date"], sample["topic_title"], sample["band_overall"], sid),
            ).lastrowid
            conn.commit()
            assert conn.execute("SELECT COUNT(*) FROM speaking_turns;").fetchone()[0] == 3
            conn.execute("DELETE FROM speaking_sessions WHERE id = ?;", (sid,))
            conn.commit()
            assert conn.execute("SELECT COUNT(*) FROM speaking_turns;").fetchone()[0] == 0
            assert conn.execute("SELECT speaking_session_id FROM practice_logs WHERE id = ?;", (log_id,)).fetchone() == (None,)

    def test_deleting_writing_submission_nullifies_practice_log_link(self, tmp_path: Path) -> None:
        db_path = tmp_path / "ielts.db"
        init_db(db_path)
        with _open(db_path) as conn:
            sub_id = conn.execute(
                "INSERT INTO writing_submissions "
                "(task_type, test_name, prompt_text, essay_text, word_count, status, band_overall) "
                "VALUES ('task2', 'C18 T2', 'Public transport prompt', 'Full essay text', 250, 'graded', 6.5);"
            ).lastrowid
            log_id = conn.execute(
                "INSERT INTO practice_logs (practiced_date, skill, test_name, band_score, "
                "writing_submission_id) VALUES ('2026-12-03', 'writing', 'C18 T2', 6.5, ?);",
                (sub_id,),
            ).lastrowid
            conn.commit()
            conn.execute("DELETE FROM writing_submissions WHERE id = ?;", (sub_id,))
            conn.commit()
            assert conn.execute("SELECT writing_submission_id FROM practice_logs WHERE id = ?;", (log_id,)).fetchone() == (None,)

    def test_deleting_practice_log_nullifies_raw_capture_link(self, tmp_path: Path) -> None:
        db_path = tmp_path / "ielts.db"
        init_db(db_path)
        with _open(db_path) as conn:
            log_id = conn.execute(
                "INSERT INTO practice_logs (practiced_date, skill, test_name, raw_score, band_score) "
                "VALUES ('2026-12-03', 'reading', 'Cambridge 18 Test 1', 32, 7.0);"
            ).lastrowid
            cid = conn.execute(
                "INSERT INTO raw_captures (source_url, page_title, skill_hint, payload_json, status, "
                "linked_log_id) VALUES ('https://ielts.koolearn.com/report/1', 'Report', 'reading', '{}', 'parsed', "
                "?);",
                (log_id,),
            ).lastrowid
            conn.commit()
            conn.execute("DELETE FROM practice_logs WHERE id = ?;", (log_id,))
            conn.commit()
            assert conn.execute("SELECT linked_log_id FROM raw_captures WHERE id = ?;", (cid,)).fetchone() == (None,)

    def test_practice_material_enforces_part_range_and_unique_log_part(self, tmp_path: Path) -> None:
        db_path = tmp_path / "ielts.db"
        init_db(db_path)
        with _open(db_path) as conn:
            log_id = conn.execute(
                "INSERT INTO practice_logs (practiced_date, skill, test_name, raw_score, band_score) "
                "VALUES ('2026-12-05', 'reading', '剑16 Test 1 Passage 2', 10, NULL);"
            ).lastrowid
            for invalid_part in (0, 5):
                with pytest.raises(sqlite3.IntegrityError):
                    conn.execute(
                        "INSERT INTO practice_materials (log_id, part, title) VALUES (?, ?, 'Invalid Part');",
                        (log_id, invalid_part),
                    )
            conn.execute(
                "INSERT INTO practice_materials (log_id, part, title, content_blocks_json) "
                "VALUES (?, 2, 'The Step Pyramid of Djoser', "
                "'[{\"id\":\"A\",\"label\":\"A\",\"text\":\"Pyramids...\"}]');",
                (log_id,),
            )
            conn.commit()
            with pytest.raises(sqlite3.IntegrityError):
                conn.execute("INSERT INTO practice_materials (log_id, part, title) VALUES (?, 2, 'Duplicate Part 2');", (log_id,))
            conn.execute("INSERT INTO practice_materials (log_id, part, title) VALUES (?, 3, 'Part 3 Material');", (log_id,))
            conn.commit()
            assert conn.execute("SELECT COUNT(*) FROM practice_materials WHERE log_id = ?;", (log_id,)).fetchone()[0] == 2

    def test_deleting_practice_log_cascades_to_practice_materials(self, tmp_path: Path) -> None:
        db_path = tmp_path / "ielts.db"
        init_db(db_path)
        with _open(db_path) as conn:
            log_id = conn.execute(
                "INSERT INTO practice_logs (practiced_date, skill, test_name, raw_score, band_score) "
                "VALUES ('2026-12-05', 'listening', '剑16 Test 1 Listening', 30, 7.0);"
            ).lastrowid
            conn.execute(
                "INSERT INTO practice_materials (log_id, part, title, audio_local_path) "
                "VALUES (?, 1, 'Part 1', 'attachments/audio/0123456789abcdef.mp3'), (?, 2, 'Part 2', "
                "'attachments/audio/fedcba9876543210.mp3');",
                (log_id, log_id),
            )
            conn.commit()
            assert conn.execute("SELECT COUNT(*) FROM practice_materials;").fetchone()[0] == 2
            conn.execute("DELETE FROM practice_logs WHERE id = ?;", (log_id,))
            conn.commit()
            assert conn.execute("SELECT COUNT(*) FROM practice_materials;").fetchone()[0] == 0

    def test_study_clips_priority_defaults_to_zero_and_enforces_check_constraint(self, tmp_path: Path) -> None:
        db_path = tmp_path / "ielts.db"
        init_db(db_path)
        with _open(db_path) as conn:
            default_id = conn.execute(
                "INSERT INTO study_clips (selected_text, context_sentence) "
                "VALUES ('excavated', 'Archaeologists excavated the royal burial site.');"
            ).lastrowid
            assert conn.execute("SELECT priority FROM study_clips WHERE id = ?;", (default_id,)).fetchone() == (0,)
            for p in (0, 1, 2, 3):
                conn.execute(
                    "INSERT INTO study_clips (selected_text, context_sentence, priority) VALUES (?, ?, ?);",
                    (f"term_{p}", f"Sentence for priority {p}.", p),
                )
            conn.commit()
            for invalid_p in (-1, 4, 99):
                with pytest.raises(sqlite3.IntegrityError):
                    conn.execute(
                        "INSERT INTO study_clips (selected_text, context_sentence, priority) "
                        "VALUES ('invalid', 'Invalid priority check.', ?);",
                        (invalid_p,),
                    )
                with pytest.raises(sqlite3.IntegrityError):
                    conn.execute("UPDATE study_clips SET priority = ? WHERE id = ?;", (invalid_p, default_id))

    def test_review_drills_check_constraints_and_all_five_foreign_key_cascades(self, tmp_path: Path) -> None:
        db_path = tmp_path / "review_drills_fk.db"
        init_db(db_path)
        with _open(db_path) as conn:
            log_id = conn.execute(
                "INSERT INTO practice_logs (practiced_date, skill, test_name, raw_score, band_score) "
                "VALUES ('2026-12-10', 'listening', '剑18 Test 1 Listening', 32, 7.5);"
            ).lastrowid
            qitem_id = conn.execute(
                "INSERT INTO question_items (log_id, q_num, part, user_answer, correct_answer, is_correct) "
                "VALUES (?, 11, 2, 'wrong', 'museum', 0);",
                (log_id,),
            ).lastrowid
            writing_id = conn.execute(
                "INSERT INTO writing_submissions (task_type, test_name, prompt_text, essay_text, word_count, status) "
                "VALUES ('task2', 'C18 T1 W2', 'Prompt', 'Essay text.', 250, 'graded');"
            ).lastrowid
            speaking_id, _ = _insert_sample_speaking_session(conn)
            turn_id = conn.execute(
                "INSERT INTO speaking_turns (session_id, part, turn_order, examiner_question, user_transcript) "
                "VALUES (?, 1, 1, 'Where do you live?', 'I live in a small town.');",
                (speaking_id,),
            ).lastrowid
            conn.commit()

            invalid_inserts = [
                (
                    "INSERT INTO review_drills (skill, drill_kind, log_id, payload_json) VALUES ('vocab', 'cloze', ?, '{}');",
                    (log_id,),
                ),
                (
                    "INSERT INTO review_drills (skill, drill_kind, log_id, payload_json) VALUES ('listening', 'spoken_retell', ?, '{}');",
                    (log_id,),
                ),
                (
                    "INSERT INTO review_drills (skill, drill_kind, speaking_session_id, payload_json) VALUES ('speaking', 'spoken_short_answer', ?, '{}');",
                    (speaking_id,),
                ),
                (
                    "INSERT INTO review_drills (skill, drill_kind, speaking_session_id, payload_json) VALUES ('speaking', 'cloze', ?, '{}');",
                    (speaking_id,),
                ),
                (
                    "INSERT INTO review_drills (skill, drill_kind, log_id, writing_submission_id, payload_json) "
                    "VALUES ('listening', 'cloze', ?, ?, '{}');",
                    (log_id, writing_id),
                ),
                (
                    "INSERT INTO review_drills (skill, drill_kind, writing_submission_id, question_item_id, payload_json) "
                    "VALUES ('writing', 'cloze', ?, ?, '{}');",
                    (writing_id, qitem_id),
                ),
                (
                    "INSERT INTO review_drills (skill, drill_kind, speaking_session_id, log_id, payload_json) "
                    "VALUES ('speaking', 'spoken_retell', ?, ?, '{}');",
                    (speaking_id, log_id),
                ),
                (
                    "INSERT INTO review_drills (skill, drill_kind, writing_submission_id, payload_json, is_passed) "
                    "VALUES ('writing', 'cloze', ?, '{}', 2);",
                    (writing_id,),
                ),
                (
                    "INSERT INTO review_drills (skill, drill_kind, speaking_session_id, payload_json, review_status) "
                    "VALUES ('speaking', 'spoken_retell', ?, '{}', 'graded');",
                    (speaking_id,),
                ),
            ]
            for sql, params in invalid_inserts:
                with pytest.raises(sqlite3.IntegrityError):
                    conn.execute(sql, params)

            d_log_only = conn.execute(
                "INSERT INTO review_drills (skill, drill_kind, log_id, sort_order, payload_json) "
                "VALUES ('listening', 'cloze', ?, 0, '{}');",
                (log_id,),
            ).lastrowid
            d_qitem = conn.execute(
                "INSERT INTO review_drills (skill, drill_kind, log_id, question_item_id, sort_order, payload_json, review_status) "
                "VALUES ('listening', 'cloze', ?, ?, 1, '{}', 'retry');",
                (log_id, qitem_id),
            ).lastrowid
            d_writing = conn.execute(
                "INSERT INTO review_drills (skill, drill_kind, writing_submission_id, sort_order, payload_json, review_status, is_passed) "
                "VALUES ('writing', 'cloze', ?, 0, '{}', 'passed', 1);",
                (writing_id,),
            ).lastrowid
            d_sess_only = conn.execute(
                "INSERT INTO review_drills (skill, drill_kind, speaking_session_id, sort_order, payload_json) "
                "VALUES ('speaking', 'spoken_retell', ?, 0, '{}');",
                (speaking_id,),
            ).lastrowid
            d_turn = conn.execute(
                "INSERT INTO review_drills (skill, drill_kind, speaking_session_id, speaking_turn_id, sort_order, payload_json, "
                "review_status, user_audio_local_path, user_audio_duration_sec, user_transcript, agy_feedback) "
                "VALUES ('speaking', 'spoken_retell', ?, ?, 1, '{}', 'submitted', 'attachments/audio/retell.m4a', 14.5, '', '');",
                (speaking_id, turn_id),
            ).lastrowid
            conn.commit()
            assert conn.execute("SELECT COUNT(*) FROM review_drills;").fetchone()[0] == 5
            assert conn.execute(
                "SELECT review_status, user_audio_local_path, user_audio_duration_sec, user_transcript, agy_feedback "
                "FROM review_drills WHERE id = ?;",
                (d_sess_only,),
            ).fetchone() == ("pending", "", None, "", "")
            assert conn.execute(
                "SELECT review_status, user_audio_local_path, user_audio_duration_sec "
                "FROM review_drills WHERE id = ?;",
                (d_turn,),
            ).fetchone() == ("submitted", "attachments/audio/retell.m4a", 14.5)
            with pytest.raises(sqlite3.IntegrityError):
                conn.execute("UPDATE review_drills SET review_status = 'invalid' WHERE id = ?;", (d_turn,))

            conn.execute("DELETE FROM question_items WHERE id = ?;", (qitem_id,))
            conn.commit()
            remaining_ids = {r[0] for r in conn.execute("SELECT id FROM review_drills;").fetchall()}
            assert d_qitem not in remaining_ids and d_log_only in remaining_ids

            conn.execute("DELETE FROM practice_logs WHERE id = ?;", (log_id,))
            conn.commit()
            remaining_ids = {r[0] for r in conn.execute("SELECT id FROM review_drills;").fetchall()}
            assert d_log_only not in remaining_ids

            conn.execute("DELETE FROM writing_submissions WHERE id = ?;", (writing_id,))
            conn.commit()
            remaining_ids = {r[0] for r in conn.execute("SELECT id FROM review_drills;").fetchall()}
            assert d_writing not in remaining_ids

            conn.execute("DELETE FROM speaking_turns WHERE id = ?;", (turn_id,))
            conn.commit()
            remaining_ids = {r[0] for r in conn.execute("SELECT id FROM review_drills;").fetchall()}
            assert d_turn not in remaining_ids and d_sess_only in remaining_ids

            conn.execute("DELETE FROM speaking_sessions WHERE id = ?;", (speaking_id,))
            conn.commit()
            assert conn.execute("SELECT COUNT(*) FROM review_drills;").fetchone()[0] == 0
            assert conn.execute("PRAGMA foreign_key_check;").fetchall() == []


class TestSchemaV5Migration:
    def test_legacy_v4_0_database_migrates_idempotently_to_v5_0(self, tmp_path: Path) -> None:
        db_path = tmp_path / "legacy_v4_0.db"
        with sqlite3.connect(str(db_path)) as conn:
            conn.executescript(
                _build_legacy_v4_script(v42=False) + """
                INSERT INTO writing_submissions (task_type, test_name, prompt_text, essay_text, word_count)
                VALUES ('task2', 'C16 T1 W2', 'Legacy prompt', 'Legacy essay', 275);
                INSERT INTO practice_logs (practiced_date, skill, source_site, test_name, raw_score, band_score)
                VALUES ('2026-12-01', 'reading', 'koolearn', '剑16 Test 1 Passage 2', 9, 6.0);
                INSERT INTO question_items (
                    log_id, q_num, part, question_type, question_text, user_answer,
                    correct_answer, is_correct, is_guessed, agy_error_type, agy_diagnosis
                )
                VALUES (
                    1, 14, 2, 'gap_fill', 'Paragraph A ___', 'vii', 'iv',
                    0, 0, 'locator_miss', 'Existing diagnosis must survive migration.'
                );
                """
            )
            conn.commit()

        init_db(db_path)
        init_db(db_path)
        with _open(db_path) as conn:
            assert db_tables(conn) == set(EXPECTED_TABLES.keys())
            for tbl, exp_cols in EXPECTED_TABLES.items():
                assert table_columns(conn, tbl) == exp_cols
            settings = dict(conn.execute("SELECT key, value FROM settings;").fetchall())
            assert settings["schema_version"] == "11.0" and settings["return_date"] == "2027-04-15"
            assert conn.execute("SELECT test_name, raw_score, band_score, source_url FROM practice_logs WHERE id = 1;").fetchone() == (
                "剑16 Test 1 Passage 2",
                9,
                6.0,
                "",
            )
            assert conn.execute(
                "SELECT user_answer, correct_answer, is_correct, agy_error_type, agy_diagnosis, group_index, "
                "options_json, official_explanation, evidence_anchor_json "
                "FROM question_items WHERE log_id = 1 AND q_num = 14;"
            ).fetchone() == ("vii", "iv", 0, "locator_miss", "Existing diagnosis must survive migration.", None, "[]", "", "{}")
            assert conn.execute(
                "SELECT test_name, source_url, review_json FROM writing_submissions WHERE id = 1;"
            ).fetchone() == ("C16 T1 W2", "", "{}")
            conn.execute(
                "INSERT INTO practice_logs (practiced_date, skill, test_name, raw_score, band_score, total_questions) "
                "VALUES ('2026-12-05', 'reading', '剑16 Test 1 Passage 3', 11, NULL, 14);"
            )
            conn.commit()
            assert conn.execute("PRAGMA foreign_key_check;").fetchall() == []

    def test_v4_2_database_migrates_idempotently_to_v5_0(self, tmp_path: Path) -> None:
        db_path = tmp_path / "legacy_v4_2.db"
        with sqlite3.connect(str(db_path)) as conn:
            conn.executescript(
                _build_legacy_v4_script(v42=True) + """
                INSERT INTO study_clips (
                    selected_text, context_sentence, highlight_start, highlight_end,
                    note, skill, source_test, source_url
                )
                VALUES (
                    'monumental', 'It was a monumental achievement.', 9, 19,
                    '不要和 monument 混淆', 'reading', '剑16 Test 1 Passage 2',
                    'https://ielts.koolearn.com/practice/123'
                );
                """
            )
            conn.commit()

        init_db(db_path)
        init_db(db_path)
        with _open(db_path) as conn:
            assert conn.execute("SELECT value FROM settings WHERE key = 'schema_version';").fetchone() == ("11.0",)
            assert conn.execute("SELECT note, meaning, priority, recall_streak, last_recalled_at FROM study_clips;").fetchone() == (
                "不要和 monument 混淆", "", 0, 0, None
            )
            assert db_indexes(conn) == EXPECTED_INDEXES
            assert "idx_materials_log" not in db_indexes(conn)
            assert conn.execute("PRAGMA foreign_key_check;").fetchall() == []


class TestSchemaV6Migration:
    def test_v5_0_database_migrates_idempotently_to_v6_0_adding_writing_review_json(self, tmp_path: Path) -> None:
        db_path = tmp_path / "legacy_v5_0.db"
        init_db(db_path)
        with _open(db_path) as conn:
            conn.execute("PRAGMA foreign_keys = OFF;")
            conn.executescript(
                """
                DROP TABLE writing_submissions;
                CREATE TABLE writing_submissions (
                    id INTEGER PRIMARY KEY AUTOINCREMENT, task_type TEXT NOT NULL CHECK (task_type IN ('task1','task2')),
                    test_name TEXT DEFAULT '', prompt_text TEXT NOT NULL, image_path TEXT DEFAULT '',
                    extra_image_paths_json TEXT NOT NULL DEFAULT '[]', essay_text TEXT NOT NULL,
                    word_count INTEGER NOT NULL, duration_sec INTEGER DEFAULT 0,
                    status TEXT NOT NULL DEFAULT 'submitted' CHECK (status IN ('submitted','graded')),
                    band_overall REAL, tr_score REAL, cc_score REAL, lr_score REAL, gra_score REAL,
                    feedback_md TEXT DEFAULT '', created_at TEXT NOT NULL DEFAULT (datetime('now', 'localtime')),
                    graded_at TEXT, capture_fingerprint TEXT NOT NULL DEFAULT '', source_url TEXT NOT NULL DEFAULT ''
                );
                INSERT INTO writing_submissions (
                    task_type, test_name, prompt_text, essay_text, word_count, duration_sec,
                    status, band_overall, tr_score, cc_score, lr_score, gra_score, feedback_md
                )
                VALUES (
                    'task1', '剑16', 'Chart prompt', 'Original untouched essay.', 159, 1020,
                    'graded', 5.0, 5.0, 5.0, 5.0, 5.0, '## 总体诊断\nLegacy markdown.'
                );
                UPDATE settings SET value = '5.0' WHERE key = 'schema_version';
                PRAGMA user_version = 501;
                """
            )
            conn.execute("PRAGMA foreign_keys = ON;")
            conn.commit()

        init_db(db_path)
        init_db(db_path)
        with _open(db_path) as conn:
            cols = table_columns(conn, "writing_submissions")
            assert cols == EXPECTED_TABLES["writing_submissions"] and "review_json" in cols
            assert conn.execute("SELECT value FROM settings WHERE key = 'schema_version';").fetchone() == ("11.0",)
            assert conn.execute("PRAGMA user_version;").fetchone() == (1100,)
            assert conn.execute(
                "SELECT test_name, essay_text, feedback_md, review_json, band_overall "
                "FROM writing_submissions WHERE id = 1;"
            ).fetchone() == (
                "剑16", "Original untouched essay.", "## 总体诊断\nLegacy markdown.", "{}", 5.0
            )
            assert conn.execute("PRAGMA foreign_key_check;").fetchall() == []

    def test_v6_0_database_without_study_clips_priority_migrates_idempotently(self, tmp_path: Path) -> None:
        db_path = tmp_path / "legacy_v6_no_priority.db"
        init_db(db_path)
        with _open(db_path) as conn:
            conn.executescript(
                LEGACY_V6_STUDY_CLIPS_DDL + """
                INSERT INTO study_clips (
                    selected_text, context_sentence, highlight_start, highlight_end, note,
                    meaning, skill, source_test, is_mastered, recall_streak, last_recalled_at
                )
                VALUES (
                    'the number of', 'AI could affect the number of jobs available.', 16, 29,
                    '用户原备注不可丢失', '', 'reading', '剑16 Test 1 Passage 3',
                    0, 2, '2026-12-01 10:00:00'
                );
                PRAGMA user_version = 600;
                """
            )
            conn.commit()

        init_db(db_path)
        init_db(db_path)
        with _open(db_path) as conn:
            assert table_columns(conn, "study_clips") == EXPECTED_TABLES["study_clips"]
            assert "idx_clips_mastered_priority_date" in db_indexes(conn)
            assert conn.execute(
                "SELECT selected_text, note, meaning, priority, recall_streak, last_recalled_at "
                "FROM study_clips WHERE id = 1;"
            ).fetchone() == (
                "the number of", "用户原备注不可丢失", "", 0, 2, "2026-12-01 10:00:00"
            )
            for invalid_p in (-1, 4):
                with pytest.raises(sqlite3.IntegrityError):
                    conn.execute("UPDATE study_clips SET priority = ? WHERE id = 1;", (invalid_p,))


class TestSchemaV7Migration:
    def test_v6_0_speaking_database_migrates_idempotently_to_v7_0_preserving_legacy_graded_rows(self, tmp_path: Path) -> None:
        db_path = tmp_path / "legacy_v6_0_speaking.db"
        init_db(db_path)
        with _open(db_path) as conn:
            conn.execute("PRAGMA foreign_keys = OFF;")
            conn.executescript(
                """
                DROP TABLE speaking_turns;
                DROP TABLE speaking_sessions;
                CREATE TABLE speaking_sessions (
                    id INTEGER PRIMARY KEY AUTOINCREMENT, practiced_date TEXT NOT NULL, topic_title TEXT NOT NULL,
                    duration_min INTEGER DEFAULT 0, band_overall REAL NOT NULL, fc_score REAL NOT NULL,
                    lr_score REAL NOT NULL, gra_score REAL NOT NULL, p_score REAL NOT NULL,
                    summary_md TEXT DEFAULT '', created_at TEXT NOT NULL DEFAULT (datetime('now', 'localtime'))
                );
                CREATE TABLE speaking_turns (
                    id INTEGER PRIMARY KEY AUTOINCREMENT, session_id INTEGER NOT NULL REFERENCES speaking_sessions(id) ON DELETE CASCADE,
                    part INTEGER NOT NULL CHECK (part IN (1, 2, 3)), turn_order INTEGER NOT NULL,
                    examiner_question TEXT NOT NULL, user_transcript TEXT NOT NULL,
                    turn_feedback TEXT DEFAULT '', created_at TEXT NOT NULL DEFAULT (datetime('now', 'localtime'))
                );
                INSERT INTO speaking_sessions (
                    practiced_date, topic_title, duration_min, band_overall,
                    fc_score, lr_score, gra_score, p_score, summary_md, created_at
                )
                VALUES (
                    '2026-12-06', 'AGY Voice Mock: Work & Study', 14, 6.5,
                    6.5, 6.0, 6.5, 6.5, 'Legacy SOP 3 summary.', '2026-12-06 18:00:00'
                );
                INSERT INTO speaking_turns (
                    session_id, part, turn_order, examiner_question,
                    user_transcript, turn_feedback, created_at
                )
                VALUES (
                    1, 1, 1, 'Do you work or are you a student?',
                    'I am currently a university student studying computer science.',
                    'good -> pretty solid', '2026-12-06 18:02:00'
                );
                INSERT INTO practice_logs (
                    practiced_date, skill, test_name, band_score, speaking_session_id
                )
                VALUES (
                    '2026-12-06', 'speaking', 'AGY Voice Mock: Work & Study', 6.5, 1
                );
                UPDATE settings SET value = '6.0' WHERE key = 'schema_version';
                PRAGMA user_version = 600;
                """
            )
            conn.execute("PRAGMA foreign_keys = ON;")
            conn.commit()

        init_db(db_path)
        init_db(db_path)
        with _open(db_path) as conn:
            assert conn.execute("SELECT value FROM settings WHERE key = 'schema_version';").fetchone() == ("11.0",)
            assert conn.execute("PRAGMA user_version;").fetchone() == (1100,)
            assert conn.execute("PRAGMA foreign_key_check;").fetchall() == []
            assert table_columns(conn, "speaking_sessions") == EXPECTED_TABLES["speaking_sessions"]
            assert table_columns(conn, "speaking_turns") == EXPECTED_TABLES["speaking_turns"]
            assert conn.execute(
                "SELECT topic_title, status, band_overall, fc_score, "
                "review_json, created_at, updated_at FROM speaking_sessions WHERE id = 1;"
            ).fetchone() == (
                "AGY Voice Mock: Work & Study", "graded", 6.5, 6.5, "{}", "2026-12-06 18:00:00", "2026-12-06 18:00:00"
            )
            assert conn.execute(
                "SELECT examiner_question, user_transcript, turn_feedback, analysis_json, question_audio_local_path, "
                "user_audio_local_path, model_answer_text, model_answer_audio_local_path, updated_at "
                "FROM speaking_turns WHERE session_id = 1;"
            ).fetchone() == (
                "Do you work or are you a student?", "I am currently a university student studying computer science.",
                "good -> pretty solid", "{}", "", "", "", "", "2026-12-06 18:02:00"
            )
            assert conn.execute(
                "SELECT speaking_session_id, band_score FROM practice_logs WHERE skill = 'speaking';"
            ).fetchone() == (1, 6.5)

            recorded_id = conn.execute(
                "INSERT INTO speaking_sessions (practiced_date, topic_title, part_scope, status, band_overall, "
                "fc_score, lr_score, gra_score, p_score, capture_fingerprint, source_url) "
                "VALUES ('2026-12-07', 'C16-T1-P1 一起工作/学习的人', 'part1', 'recorded', NULL, NULL, NULL, NULL, NULL, "
                "'koolearn:speaking:q:4179:2026-12-07', "
                "'https://ielts.koolearn.com/ielts/speak/4179.html');"
            ).lastrowid
            assert recorded_id is not None and recorded_id > 1
            with pytest.raises(sqlite3.IntegrityError):
                conn.execute(
                    "INSERT INTO speaking_sessions (practiced_date, topic_title, status) "
                    "VALUES ('2026-12-07', 'Invalid Status', 'draft');"
                )
            cur_legacy = conn.execute(
                "INSERT INTO speaking_sessions (practiced_date, topic_title, band_overall, fc_score, "
                "lr_score, gra_score, p_score, summary_md) "
                "VALUES ('2026-12-07', 'Legacy SOP3 Insert', 7.0, 7.0, 6.5, 7.0, 7.0, 'Nice work.');"
            )
            assert conn.execute(
                "SELECT status, band_overall FROM speaking_sessions WHERE id = ?;",
                (cur_legacy.lastrowid,),
            ).fetchone() == ("graded", 7.0)
            conn.commit()


class TestSchemaV10PlanRetirementMigration:
    @pytest.mark.parametrize(
        ("source_version", "source_user_version", "legacy_ddl", "runner"),
        [
            pytest.param("7.0", 700, _LEGACY_V7_PLANS_DDL, "python", id="v7_0_plans_to_v10_python"),
            pytest.param("7.0", 700, _LEGACY_V7_PLANS_DDL, "swift", id="v7_0_plans_to_v10_swift"),
            pytest.param("8.0", 800, _LEGACY_V91_PLANS_DDL, "python", id="v8_0_plans_to_v10_python"),
            pytest.param("8.0", 800, _LEGACY_V91_PLANS_DDL, "swift", id="v8_0_plans_to_v10_swift"),
            pytest.param("9.1", 901, _LEGACY_V91_PLANS_DDL, "python", id="v9_1_plans_to_v10_python"),
            pytest.param("9.1", 901, _LEGACY_V91_PLANS_DDL, "swift", id="v9_1_plans_to_v10_swift"),
        ],
    )
    def test_legacy_plans_databases_migrate_losslessly_to_v10_dropping_plan_tables_and_indexes(
        self, tmp_path: Path, source_version: str, source_user_version: int, legacy_ddl: str, runner: str
    ) -> None:
        db_path = tmp_path / f"legacy_{source_user_version}_{runner}_plans.db"
        init_db(db_path)
        with _open(db_path) as conn:
            conn.execute("PRAGMA foreign_keys = OFF;")
            if source_user_version == 700:
                seed_sql = """
                INSERT INTO plans (id, is_active, diagnosis_summary, top_weaknesses_json, speaking_focus_json, created_at) VALUES
                    (3, 0, 'Old inactive wall of text', '[{"skill":"listening"}]', '{"mode":"old"}', '2026-12-05 10:00:00'),
                    (4, 1, 'Verbose 600-char summary', '[{"skill":"writing"}]', '{"mode":"baseline"}', '2026-12-08 06:37:38');
                INSERT INTO plan_tasks (id, plan_id, sort_order, skill, title, detail, target_path, is_done, done_at) VALUES
                    (17, 4, 1, 'listening', '精听复盘 剑16 Test 1 听力', 'Redundant prose', 'review:listening?log_id=6', 0, NULL),
                    (18, 4, 2, 'speaking', '语音完成首场 AGY 口语摸底', 'Another note', '', 1, '2026-12-08 09:00:00');
                """
            else:
                seed_sql = """
                INSERT INTO plans (id, is_active, speaking_focus_json, created_at)
                VALUES (4, 1, '{"mode":"baseline"}', '2026-12-08 06:37:38');
                INSERT INTO plan_tasks (id, plan_id, sort_order, skill, title, target_path, is_done)
                VALUES (17, 4, 1, 'reading', '复盘 剑16 Test 2 阅读', 'review:reading?test=剑16%20Test%202', 0);
                """
            conn.executescript(
                legacy_ddl + seed_sql + f"""
                INSERT INTO practice_logs (id, practiced_date, skill, test_name, raw_score, band_score, total_questions)
                VALUES (55, '2026-12-08', 'reading', '剑16 Test 2 Passage 1', 11, NULL, 13);
                INSERT INTO obs_sessions (session_id, started_at, app_version, schema_version)
                VALUES ('sess-legacy-plan', '2026-12-08T08:00:00.000Z', '1.0', '{source_version}');
                INSERT INTO obs_ui_events (session_id, ts, event_type, entity_type, entity_id)
                VALUES ('sess-legacy-plan', '2026-12-08T08:01:00.000Z', 'plan_task_click', 'plan_task', '17');
                UPDATE settings SET value = '{source_version}' WHERE key = 'schema_version';
                PRAGMA user_version = {source_user_version};
                """
            )
            conn.execute("PRAGMA foreign_keys = ON;")
            conn.commit()
            assert {"plans", "plan_tasks"}.issubset(db_tables(conn))
            assert {"idx_plans_active_id", "idx_plan_tasks_plan_sort"}.issubset(db_indexes(conn))

        if runner == "python":
            init_db(db_path)
            init_db(db_path)
        else:
            res = run_cli_raw("practice-logs", raw_input="", db_path=db_path)
            assert res.returncode == 0, f"ielts-cli migration pass 1 failed: {res.stdout}\n{res.stderr}"
            stats_res = run_cli_raw(["db-stats", "--db", str(db_path)], raw_input="", db_path=db_path)
            assert stats_res.returncode == 0, f"ielts-cli db-stats pass 2 failed: {stats_res.stdout}\n{stats_res.stderr}"

        with _open(db_path) as conn:
            assert conn.execute("PRAGMA integrity_check;").fetchall() == [("ok",)]
            assert conn.execute("PRAGMA foreign_key_check;").fetchall() == []
            assert conn.execute("SELECT value FROM settings WHERE key = 'schema_version';").fetchone() == ("11.0",)
            assert conn.execute("PRAGMA user_version;").fetchone() == (1100,)
            tables = db_tables(conn)
            assert tables == set(EXPECTED_TABLES.keys())
            assert "plans" not in tables and "plan_tasks" not in tables
            indexes = db_indexes(conn)
            assert indexes == EXPECTED_INDEXES
            assert "idx_plans_active_id" not in indexes and "idx_plan_tasks_plan_sort" not in indexes
            assert conn.execute("SELECT test_name FROM practice_logs WHERE id = 55;").fetchone() == ("剑16 Test 2 Passage 1",)
            assert conn.execute(
                "SELECT event_type, entity_id FROM obs_ui_events WHERE session_id = 'sess-legacy-plan';"
            ).fetchall() == [("plan_task_click", "17")]


class TestSchemaV9Migration:
    @pytest.mark.parametrize(
        ("source_schema_ver", "source_user_ver", "runner"),
        [
            pytest.param("8.0", 800, "python", id="v8_0_to_v9_0_python"),
            pytest.param("8.1", 801, "python", id="v8_1_to_v9_0_python"),
            pytest.param("8.0", 800, "swift", id="v8_0_to_v9_0_swift"),
            pytest.param("8.1", 801, "swift", id="v8_1_to_v9_0_swift"),
        ],
    )
    def test_v8_databases_migrate_idempotently_to_v9_0_preserving_records(
        self, tmp_path: Path, source_schema_ver: str, source_user_ver: int, runner: str
    ) -> None:
        db_path = tmp_path / f"legacy_{source_user_ver}_{runner}.db"
        init_db(db_path)
        with _open(db_path) as conn:
            conn.execute("PRAGMA foreign_keys = OFF;")
            conn.executescript(
                f"""
                DROP TABLE IF EXISTS review_drills;
                INSERT INTO practice_logs (id, practiced_date, skill, test_name, raw_score, band_score, total_questions)
                VALUES (10, '2026-12-09', 'reading', '剑18 Test 2 Passage 1', 11, 7.0, 13);
                INSERT INTO question_items (id, log_id, q_num, part, user_answer, correct_answer, is_correct, agy_diagnosis)
                VALUES (100, 10, 5, 1, 'FALSE', 'TRUE', 0, 'Existing reading diagnosis');
                INSERT INTO writing_submissions (id, task_type, test_name, prompt_text, essay_text, word_count, status, band_overall)
                VALUES (20, 'task2', 'C18 T2 W2', 'Prompt', 'Preserved essay body.', 260, 'graded', 6.5);
                INSERT INTO speaking_sessions (id, practiced_date, topic_title, status, band_overall)
                VALUES (30, '2026-12-09', 'Work & Routine', 'graded', 6.5);
                INSERT INTO speaking_turns (id, session_id, part, turn_order, examiner_question, user_transcript)
                VALUES (300, 30, 1, 1, 'What do you do?', 'I work as a software engineer.');
                UPDATE settings SET value = '{source_schema_ver}' WHERE key = 'schema_version';
                PRAGMA user_version = {source_user_ver};
                """
            )
            conn.execute("PRAGMA foreign_keys = ON;")
            conn.commit()
            assert "review_drills" not in db_tables(conn)

        if runner == "python":
            init_db(db_path)
            init_db(db_path)
        else:
            res1 = run_cli_raw("practice-logs", raw_input="", db_path=db_path)
            assert res1.returncode == 0, f"Swift migration pass 1 failed: {res1.stdout}\n{res1.stderr}"
            res2 = run_cli_raw(["db-stats", "--db", str(db_path)], raw_input="", db_path=db_path)
            assert res2.returncode == 0, f"Swift migration pass 2 failed: {res2.stdout}\n{res2.stderr}"

        with _open(db_path) as conn:
            assert db_tables(conn) == set(EXPECTED_TABLES.keys())
            assert table_columns(conn, "review_drills") == EXPECTED_TABLES["review_drills"]
            assert db_indexes(conn) == EXPECTED_INDEXES
            assert conn.execute("SELECT value FROM settings WHERE key = 'schema_version';").fetchone() == ("11.0",)
            assert conn.execute("PRAGMA user_version;").fetchone() == (1100,)
            assert conn.execute("PRAGMA foreign_key_check;").fetchall() == []
            assert conn.execute("SELECT test_name, band_score FROM practice_logs WHERE id = 10;").fetchone() == (
                "剑18 Test 2 Passage 1", 7.0
            )
            assert conn.execute("SELECT agy_diagnosis FROM question_items WHERE id = 100;").fetchone() == (
                "Existing reading diagnosis",
            )
            assert conn.execute("SELECT essay_text FROM writing_submissions WHERE id = 20;").fetchone() == (
                "Preserved essay body.",
            )
            assert conn.execute("SELECT user_transcript FROM speaking_turns WHERE id = 300;").fetchone() == (
                "I work as a software engineer.",
            )


_LEGACY_V10_REVIEW_DRILLS_DDL = """
DROP TABLE IF EXISTS review_drills;
CREATE TABLE review_drills (
    id                      INTEGER PRIMARY KEY AUTOINCREMENT,
    skill                   TEXT NOT NULL CHECK (skill IN ('listening','reading','writing','speaking')),
    drill_kind              TEXT NOT NULL CHECK (drill_kind IN ('cloze','spoken_short_answer')),
    log_id                  INTEGER REFERENCES practice_logs(id) ON DELETE CASCADE,
    question_item_id        INTEGER REFERENCES question_items(id) ON DELETE CASCADE,
    writing_submission_id   INTEGER REFERENCES writing_submissions(id) ON DELETE CASCADE,
    speaking_session_id     INTEGER REFERENCES speaking_sessions(id) ON DELETE CASCADE,
    speaking_turn_id        INTEGER REFERENCES speaking_turns(id) ON DELETE CASCADE,
    sort_order              INTEGER NOT NULL DEFAULT 0,
    payload_json            TEXT NOT NULL DEFAULT '{}',
    explanation             TEXT NOT NULL DEFAULT '',
    is_passed               INTEGER NOT NULL DEFAULT 0 CHECK (is_passed IN (0, 1)),
    passed_at               TEXT,
    attempt_count           INTEGER NOT NULL DEFAULT 0,
    last_attempt_at         TEXT,
    created_at              TEXT NOT NULL DEFAULT (datetime('now', 'localtime')),
    updated_at              TEXT NOT NULL DEFAULT (datetime('now', 'localtime')),
    CHECK (
        (skill IN ('listening','reading') AND drill_kind = 'cloze'
            AND log_id IS NOT NULL AND writing_submission_id IS NULL
            AND speaking_session_id IS NULL AND speaking_turn_id IS NULL)
        OR (skill = 'writing' AND drill_kind = 'cloze'
            AND writing_submission_id IS NOT NULL AND log_id IS NULL AND question_item_id IS NULL
            AND speaking_session_id IS NULL AND speaking_turn_id IS NULL)
        OR (skill = 'speaking' AND drill_kind = 'spoken_short_answer'
            AND speaking_session_id IS NOT NULL AND log_id IS NULL AND question_item_id IS NULL
            AND writing_submission_id IS NULL)
    )
);
CREATE INDEX IF NOT EXISTS idx_review_drills_log ON review_drills(log_id, sort_order, id) WHERE log_id IS NOT NULL;
CREATE INDEX IF NOT EXISTS idx_review_drills_writing ON review_drills(writing_submission_id, sort_order, id) WHERE writing_submission_id IS NOT NULL;
CREATE INDEX IF NOT EXISTS idx_review_drills_speaking ON review_drills(speaking_session_id, sort_order, id) WHERE speaking_session_id IS NOT NULL;
CREATE INDEX IF NOT EXISTS idx_review_drills_qitem ON review_drills(question_item_id) WHERE question_item_id IS NOT NULL;
CREATE INDEX IF NOT EXISTS idx_review_drills_sturn ON review_drills(speaking_turn_id) WHERE speaking_turn_id IS NOT NULL;
"""


class TestSchemaV91SlimMigration:
    @staticmethod
    def _build_v90_database(db_path: Path) -> None:
        init_db(db_path)
        with _open(db_path) as conn:
            conn.executescript(
                """
                ALTER TABLE practice_logs ADD COLUMN criteria_json TEXT DEFAULT '{}';
                ALTER TABLE practice_logs ADD COLUMN source_site TEXT NOT NULL DEFAULT 'koolearn';
                ALTER TABLE practice_logs ADD COLUMN duration_min INTEGER DEFAULT 0;
                ALTER TABLE speaking_sessions ADD COLUMN source_site TEXT NOT NULL DEFAULT 'agy_voice';
                ALTER TABLE speaking_sessions ADD COLUMN duration_min INTEGER DEFAULT 0;
                ALTER TABLE practice_materials ADD COLUMN subtitle TEXT NOT NULL DEFAULT '';
                ALTER TABLE practice_materials ADD COLUMN audio_duration_sec REAL;
                ALTER TABLE speaking_turns ADD COLUMN recorded_at TEXT NOT NULL DEFAULT '';
                ALTER TABLE question_items ADD COLUMN transcript_excerpt TEXT DEFAULT '';
                ALTER TABLE obs_capture_runs ADD COLUMN js_retries INTEGER NOT NULL DEFAULT 0;
                ALTER TABLE obs_sessions ADD COLUMN process_name TEXT;
                """ + _LEGACY_V10_REVIEW_DRILLS_DDL + """
                ALTER TABLE review_drills ADD COLUMN focus_label TEXT NOT NULL DEFAULT '';

                CREATE INDEX idx_materials_log ON practice_materials(log_id);
                CREATE INDEX idx_raw_captures_status ON raw_captures(status);
                CREATE INDEX idx_obs_ui_events_entity ON obs_ui_events(entity_type, entity_id);
                CREATE INDEX idx_obs_perf_samples_session ON obs_perf_samples(session_id, ts);
                """ + _LEGACY_V91_PLANS_DDL + """

                INSERT INTO practice_logs (
                    id, practiced_date, skill, source_site, test_name, duration_min,
                    raw_score, band_score, total_questions, criteria_json
                ) VALUES (10, '2026-12-09', 'listening', 'koolearn', '剑18 Test 3 Listening', 30, 31, 7.0, 40, '{}');

                INSERT INTO question_items (
                    id, log_id, q_num, part, question_text, user_answer, correct_answer, is_correct,
                    official_explanation, transcript_excerpt
                ) VALUES
                    (101, 10, 1, 1, 'Q1 stem', 'wrong', 'museum', 0, '', 'kept text'),
                    (102, 10, 2, 1, 'Q2 stem', 'wrong', 'library', 0, 'existing official', 'do not overwrite'),
                    (103, 10, 3, 1, 'Q3 stem', 'wrong', 'harbor', 0, '   ', 'kept whitespace fallback');

                INSERT INTO practice_materials (
                    id, log_id, part, title, subtitle, content_blocks_json, audio_duration_sec
                ) VALUES (11, 10, 1, 'Part 1', 'Legacy Subtitle', '[{"id":"b1","label":"1","text":"Audio script"}]', 195.5);

                INSERT INTO writing_submissions (
                    id, task_type, test_name, prompt_text, essay_text, word_count, status, band_overall
                ) VALUES (20, 'task2', 'C18 T3 W2', 'Prompt', 'Preserved essay body.', 260, 'graded', 6.5);

                INSERT INTO speaking_sessions (
                    id, practiced_date, topic_title, part_scope, source_site, duration_min, status, band_overall
                ) VALUES (30, '2026-12-09', 'C18-T3-P1 Hometown', 'part1', 'koolearn', 12, 'graded', 6.5);

                INSERT INTO speaking_turns (
                    id, session_id, part, turn_order, examiner_question, user_transcript, recorded_at
                ) VALUES (301, 30, 1, 1, 'Where is your hometown?', 'I grew up in a coastal city.', '2026-12-09 10:00:00');

                INSERT INTO review_drills (
                    id, skill, drill_kind, log_id, question_item_id, sort_order, focus_label,
                    payload_json, explanation, is_passed, passed_at, attempt_count, last_attempt_at
                ) VALUES (
                    401, 'listening', 'cloze', 10, 101, 0, '自纠干扰项',
                    '{"schema_version":1,"template":"Visit the {{1}}.","blanks":[{"index":1,"answer":"museum","accepted_answers":["museum"]}],"stimulus":{"kind":"audio_clip","part":1,"audio_start_sec":10.0,"audio_end_sec":20.0}}',
                    'Listen for self-correction.', 1, '2026-12-09 12:00:00', 2, '2026-12-09 12:00:00'
                );
                INSERT INTO review_drills (
                    id, skill, drill_kind, writing_submission_id, sort_order, focus_label,
                    payload_json, explanation, is_passed, attempt_count
                ) VALUES (
                    402, 'writing', 'cloze', 20, 0, '学术动词升档',
                    '{"schema_version":1,"template":"Solar power has {{1}}.","blanks":[{"index":1,"answer":"expanded rapidly","accepted_answers":["expanded rapidly"]}],"stimulus":{"kind":"transfer_prompt"}}',
                    'Use academic collocation.', 0, 1
                );
                INSERT INTO review_drills (
                    id, skill, drill_kind, speaking_session_id, speaking_turn_id, sort_order, focus_label,
                    payload_json, explanation, is_passed, passed_at, attempt_count
                ) VALUES (
                    403, 'speaking', 'spoken_short_answer', 30, 301, 0, '地道表达',
                    '{"schema_version":1,"intent_zh":"描述家乡位置","required_groups":[{"label":"海滨","accepted_phrases":["coastal city"]}],"forbidden_patterns":[],"min_word_count":8,"reference_answer":"I grew up in a vibrant coastal city by the bay."}',
                    'Keep fluency steady.', 1, '2026-12-09 12:30:00', 1
                );

                INSERT INTO obs_sessions (
                    session_id, started_at, app_version, schema_version, process_name
                ) VALUES ('sess-v90', '2026-12-09T09:00:00.000Z', '1.0', '9.0', 'IELTSWorkbench');

                INSERT INTO obs_capture_runs (
                    run_id, session_id, ts, source_url, page_kind, outcome, js_retries
                ) VALUES ('run-v90', 'sess-v90', '2026-12-09T09:01:00.000Z', 'https://liuxue.koolearn.com/r/1', 'listening', 'saved', 2);

                UPDATE settings SET value = '9.0' WHERE key = 'schema_version';
                PRAGMA user_version = 900;
                """
            )
            conn.commit()
            for tbl, dead_cols in PRUNED_V91_COLUMNS.items():
                assert dead_cols.issubset(table_columns(conn, tbl)), f"Precondition missing legacy cols on {tbl}"
            pre_indexes = db_indexes(conn)
            for removed_idx in (
                "idx_materials_log", "idx_raw_captures_status",
                "idx_obs_ui_events_entity", "idx_obs_perf_samples_session",
            ):
                assert removed_idx in pre_indexes, f"Precondition missing legacy index {removed_idx}"
            assert len(pre_indexes) == 46

    @pytest.mark.parametrize("runner", ["python", "swift"])
    def test_v90_migrates_losslessly_to_v91_dropping_12_dead_columns_and_4_indexes(
        self, tmp_path: Path, runner: str
    ) -> None:
        db_path = tmp_path / f"v90_to_v91_{runner}.db"
        self._build_v90_database(db_path)

        if runner == "python":
            init_db(db_path)
            init_db(db_path)
        else:
            res1 = run_cli_raw("practice-logs", raw_input="", db_path=db_path)
            assert res1.returncode == 0, f"Swift v9.0->v9.1 migration pass 1 failed: {res1.stdout}\n{res1.stderr}"
            res2 = run_cli_raw(["db-stats", "--db", str(db_path)], raw_input="", db_path=db_path)
            assert res2.returncode == 0, f"Swift v9.0->v9.1 migration pass 2 failed: {res2.stdout}\n{res2.stderr}"

        with _open(db_path) as conn:
            assert conn.execute("PRAGMA integrity_check;").fetchall() == [("ok",)]
            assert conn.execute("PRAGMA foreign_key_check;").fetchall() == []
            assert conn.execute("PRAGMA user_version;").fetchone() == (1100,)
            assert conn.execute("SELECT value FROM settings WHERE key = 'schema_version';").fetchone() == ("11.0",)

            assert db_tables(conn) == set(EXPECTED_TABLES.keys())
            assert len(EXPECTED_TABLES) == 15
            for tbl, expected_cols in EXPECTED_TABLES.items():
                actual_cols = table_columns(conn, tbl)
                assert actual_cols == expected_cols, (
                    f"{runner} {tbl}: missing={expected_cols - actual_cols}, extra={actual_cols - expected_cols}"
                )
                if tbl in PRUNED_V91_COLUMNS:
                    assert actual_cols.isdisjoint(PRUNED_V91_COLUMNS[tbl])

            indexes = db_indexes(conn)
            assert indexes == EXPECTED_INDEXES and len(indexes) == 40
            for removed_idx in (
                "idx_materials_log", "idx_raw_captures_status",
                "idx_plans_active_id", "idx_plan_tasks_plan_sort",
                "idx_obs_ui_events_entity", "idx_obs_perf_samples_session",
            ):
                assert removed_idx not in indexes

            q_expl = dict(
                conn.execute("SELECT id, official_explanation FROM question_items WHERE log_id = 10 ORDER BY id;").fetchall()
            )
            assert q_expl == {
                101: "kept text",
                102: "existing official",
                103: "kept whitespace fallback",
            }

            drills = conn.execute(
                "SELECT id, skill, drill_kind, log_id, question_item_id, writing_submission_id, "
                "speaking_session_id, speaking_turn_id, explanation, review_status, is_passed, passed_at, attempt_count "
                "FROM review_drills ORDER BY id;"
            ).fetchall()
            assert drills == [
                (401, "listening", "cloze", 10, 101, None, None, None, "Listen for self-correction.", "passed", 1, "2026-12-09 12:00:00", 2),
                (402, "writing", "cloze", None, None, 20, None, None, "Use academic collocation.", "retry", 0, None, 1),
            ]

            assert conn.execute("SELECT test_name, raw_score, band_score FROM practice_logs WHERE id = 10;").fetchone() == (
                "剑18 Test 3 Listening", 31, 7.0
            )
            assert conn.execute("SELECT title FROM practice_materials WHERE id = 11;").fetchone() == ("Part 1",)
            assert conn.execute("SELECT topic_title, band_overall FROM speaking_sessions WHERE id = 30;").fetchone() == (
                "C18-T3-P1 Hometown", 6.5
            )
            assert conn.execute("SELECT user_transcript FROM speaking_turns WHERE id = 301;").fetchone() == (
                "I grew up in a coastal city.",
            )
            assert conn.execute("SELECT session_id FROM obs_sessions WHERE session_id = 'sess-v90';").fetchone() == ("sess-v90",)
            assert conn.execute("SELECT run_id, outcome FROM obs_capture_runs WHERE run_id = 'run-v90';").fetchone() == (
                "run-v90", "saved"
            )

    def test_v90_to_v91_python_and_swift_produce_identical_schema_parity(self, tmp_path: Path) -> None:
        py_db = tmp_path / "parity_py.db"
        sw_db = tmp_path / "parity_sw.db"
        self._build_v90_database(py_db)
        sw_db.write_bytes(py_db.read_bytes())

        init_db(py_db)
        res = run_cli_raw("practice-logs", raw_input="", db_path=sw_db)
        assert res.returncode == 0, f"Swift migration failed: {res.stdout}\n{res.stderr}"

        def snapshot(path: Path) -> tuple[dict[str, set[str]], set[str], int, str]:
            with _open(path) as conn:
                tables = sorted(db_tables(conn))
                return (
                    {t: table_columns(conn, t) for t in tables},
                    db_indexes(conn),
                    int(conn.execute("PRAGMA user_version;").fetchone()[0]),
                    str(conn.execute("SELECT value FROM settings WHERE key = 'schema_version';").fetchone()[0]),
                )

        assert snapshot(py_db) == snapshot(sw_db)


class TestSchemaV11SpokenRetellMigration:
    @staticmethod
    def _build_v10_database(db_path: Path) -> None:
        init_db(db_path)
        with _open(db_path) as conn:
            conn.execute("PRAGMA foreign_keys = OFF;")
            conn.executescript(
                _LEGACY_V10_REVIEW_DRILLS_DDL + """
                INSERT INTO practice_logs (
                    id, practiced_date, skill, test_name, raw_score, band_score, total_questions
                ) VALUES
                    (10, '2026-12-10', 'listening', '剑18 Test 4 Listening', 31, 7.0, 40),
                    (11, '2026-12-10', 'reading', '剑18 Test 4 Reading', 30, 7.0, 40);

                INSERT INTO question_items (id, log_id, q_num, part, user_answer, correct_answer, is_correct) VALUES
                    (101, 10, 4, 1, 'Monday', 'Thursday', 0),
                    (102, 11, 7, 1, 'rivers', 'wetlands', 0);

                INSERT INTO writing_submissions (
                    id, task_type, test_name, prompt_text, essay_text, word_count, status, band_overall
                ) VALUES (20, 'task2', 'C18 T4 W2', 'Prompt', 'Essay text body.', 265, 'graded', 6.5);

                INSERT INTO speaking_sessions (
                    id, practiced_date, topic_title, part_scope, status, band_overall
                ) VALUES (30, '2026-12-10', 'C18-T4-P1 Study Habits', 'part1', 'graded', 6.5);

                INSERT INTO speaking_turns (
                    id, session_id, part, turn_order, examiner_question, user_transcript, model_answer_text
                ) VALUES
                    (301, 30, 1, 1, 'Do you prefer studying alone?', 'I prefer studying alone.', 'Honestly, I prefer studying on my own.'),
                    (302, 30, 1, 2, 'Where do you usually study?', 'Usually in a quiet library.', 'I tend to study in the university library.');

                -- Cloze row 1: passed (is_passed=1, attempt_count=2) -> review_status='passed'
                INSERT INTO review_drills (
                    id, skill, drill_kind, log_id, question_item_id, sort_order, payload_json, explanation,
                    is_passed, passed_at, attempt_count, last_attempt_at, created_at, updated_at
                ) VALUES (
                    501, 'listening', 'cloze', 10, 101, 0,
                    '{"blanks":[{"accepted_answers":["Thursday"],"answer":"Thursday","cue":"星期","index":1}],"schema_version":1,"stimulus":{"audio_end_sec":20,"audio_start_sec":10,"instruction":"","kind":"audio_clip","part":1,"source_mistake_ref":""},"template":"Opens on {{1}}."}',
                    'Self-correction to Thursday.', 1, '2026-12-10 09:00:00', 2, '2026-12-10 09:00:00',
                    '2026-12-10 08:00:00', '2026-12-10 09:00:00'
                );

                -- Cloze row 2: attempted but unpassed (is_passed=0, attempt_count=3) -> review_status='retry'
                INSERT INTO review_drills (
                    id, skill, drill_kind, log_id, question_item_id, sort_order, payload_json, explanation,
                    is_passed, passed_at, attempt_count, last_attempt_at, created_at, updated_at
                ) VALUES (
                    502, 'reading', 'cloze', 11, 102, 0,
                    '{"blanks":[{"accepted_answers":["wetlands"],"answer":"wetlands","cue":"生态区域","index":1}],"schema_version":1,"stimulus":{"block_ids":["p1-a"],"instruction":"","kind":"passage_block","part":1,"source_mistake_ref":""},"template":"Protected {{1}}."}',
                    'Exact passage noun.', 0, NULL, 3, '2026-12-10 09:30:00',
                    '2026-12-10 08:10:00', '2026-12-10 09:30:00'
                );

                -- Cloze row 3: untouched (is_passed=0, attempt_count=0) -> review_status='pending'
                INSERT INTO review_drills (
                    id, skill, drill_kind, writing_submission_id, sort_order, payload_json, explanation,
                    is_passed, passed_at, attempt_count, last_attempt_at, created_at, updated_at
                ) VALUES (
                    503, 'writing', 'cloze', 20, 0,
                    '{"blanks":[{"accepted_answers":["expanded rapidly"],"answer":"expanded rapidly","cue":"迅速扩张","index":1}],"schema_version":1,"stimulus":{"instruction":"","kind":"transfer_prompt","source_mistake_ref":""},"template":"Adoption has {{1}}."}',
                    'Academic collocation.', 0, NULL, 0, NULL,
                    '2026-12-10 08:20:00', '2026-12-10 08:20:00'
                );

                -- Legacy speaking spoken_short_answer rows (ids 504, 505) -> MUST be cleanly purged & sqlite_sequence preserved (>= 505)
                INSERT INTO review_drills (
                    id, skill, drill_kind, speaking_session_id, speaking_turn_id, sort_order, payload_json, explanation,
                    is_passed, passed_at, attempt_count, last_attempt_at
                ) VALUES
                    (504, 'speaking', 'spoken_short_answer', 30, 301, 0, '{"schema_version":1,"intent_zh":"旧版题1"}', 'Legacy 1', 1, '2026-12-10 10:00:00', 1, '2026-12-10 10:00:00'),
                    (505, 'speaking', 'spoken_short_answer', 30, 302, 1, '{"schema_version":1,"intent_zh":"旧版题2"}', 'Legacy 2', 0, NULL, 0, NULL);

                UPDATE settings SET value = '10.0' WHERE key = 'schema_version';
                PRAGMA user_version = 1000;
                """
            )
            conn.execute("PRAGMA foreign_keys = ON;")
            conn.commit()
            assert len(table_columns(conn, "review_drills")) == 17
            assert conn.execute("SELECT COUNT(*) FROM review_drills;").fetchone()[0] == 5
            assert conn.execute("SELECT seq FROM sqlite_sequence WHERE name = 'review_drills';").fetchone() == (505,)
            conn.execute("PRAGMA wal_checkpoint(TRUNCATE);")
        conn.close()

    @pytest.mark.parametrize("runner", ["python", "swift"])
    def test_v10_database_migrates_losslessly_to_v11_mapping_cloze_status_purging_legacy_speaking_and_preserving_sequence(
        self, tmp_path: Path, runner: str
    ) -> None:
        db_path = tmp_path / f"v10_to_v11_{runner}.db"
        self._build_v10_database(db_path)

        if runner == "python":
            init_db(db_path)
            init_db(db_path)
        else:
            res1 = run_cli_raw("practice-logs", raw_input="", db_path=db_path)
            assert res1.returncode == 0, f"Swift v10->v11 pass 1 failed: {res1.stdout}\n{res1.stderr}"
            res2 = run_cli_raw(["db-health", "--db", str(db_path)], raw_input="", db_path=db_path)
            assert res2.returncode == 0, f"Swift v10->v11 pass 2 failed: {res2.stdout}\n{res2.stderr}"

        with _open(db_path) as conn:
            assert conn.execute("PRAGMA integrity_check;").fetchall() == [("ok",)]
            assert conn.execute("PRAGMA foreign_key_check;").fetchall() == []
            assert conn.execute("PRAGMA user_version;").fetchone() == (1100,)
            assert conn.execute("SELECT value FROM settings WHERE key = 'schema_version';").fetchone() == ("11.0",)
            assert db_tables(conn) == set(EXPECTED_TABLES.keys())
            assert table_columns(conn, "review_drills") == EXPECTED_TABLES["review_drills"]
            assert db_indexes(conn) == EXPECTED_INDEXES

            rows = conn.execute(
                """
                SELECT id, skill, drill_kind, review_status, is_passed, passed_at, attempt_count, last_attempt_at,
                       user_audio_local_path, user_audio_duration_sec, user_transcript, agy_feedback
                FROM review_drills
                ORDER BY id;
                """
            ).fetchall()
            assert rows == [
                (501, "listening", "cloze", "passed", 1, "2026-12-10 09:00:00", 2, "2026-12-10 09:00:00", "", None, "", ""),
                (502, "reading", "cloze", "retry", 0, None, 3, "2026-12-10 09:30:00", "", None, "", ""),
                (503, "writing", "cloze", "pending", 0, None, 0, None, "", None, "", ""),
            ]

            assert conn.execute("SELECT COUNT(*) FROM speaking_sessions WHERE id = 30;").fetchone()[0] == 1
            assert conn.execute("SELECT COUNT(*) FROM speaking_turns WHERE session_id = 30;").fetchone()[0] == 2

            seq_val = conn.execute("SELECT seq FROM sqlite_sequence WHERE name = 'review_drills';").fetchone()
            assert seq_val is not None and seq_val[0] >= 505

            with pytest.raises(sqlite3.IntegrityError):
                conn.execute(
                    "INSERT INTO review_drills (skill, drill_kind, speaking_session_id, speaking_turn_id, payload_json) "
                    "VALUES ('speaking', 'spoken_short_answer', 30, 301, '{}');"
                )
            new_id = conn.execute(
                "INSERT INTO review_drills (skill, drill_kind, speaking_session_id, speaking_turn_id, payload_json) "
                "VALUES ('speaking', 'spoken_retell', 30, 301, '{\"schema_version\":1,\"semantic_points_zh\":[\"偏好独自学习\"]}');"
            ).lastrowid
            assert new_id is not None and new_id > 505
            conn.commit()
            assert conn.execute("PRAGMA foreign_key_check;").fetchall() == []

    def test_v10_to_v11_and_fresh_init_python_and_swift_produce_identical_schema_parity(self, tmp_path: Path) -> None:
        mig_py = tmp_path / "v11_mig_py.db"
        mig_sw = tmp_path / "v11_mig_sw.db"
        self._build_v10_database(mig_py)
        mig_sw.write_bytes(mig_py.read_bytes())

        init_db(mig_py)
        res_mig = run_cli_raw("practice-logs", raw_input="", db_path=mig_sw)
        assert res_mig.returncode == 0, f"Swift v10->v11 migration failed: {res_mig.stdout}\n{res_mig.stderr}"

        fresh_py = tmp_path / "v11_fresh_py.db"
        fresh_sw = tmp_path / "v11_fresh_sw.db"
        init_db(fresh_py)
        res_fresh = run_cli_raw("practice-logs", raw_input="", db_path=fresh_sw)
        assert res_fresh.returncode == 0, f"Swift fresh v11 init failed: {res_fresh.stdout}\n{res_fresh.stderr}"

        def schema_snapshot(path: Path) -> tuple[dict[str, set[str]], set[str], int, str]:
            with _open(path) as conn:
                tables = sorted(db_tables(conn))
                return (
                    {t: table_columns(conn, t) for t in tables},
                    db_indexes(conn),
                    int(conn.execute("PRAGMA user_version;").fetchone()[0]),
                    str(conn.execute("SELECT value FROM settings WHERE key = 'schema_version';").fetchone()[0]),
                )

        assert schema_snapshot(mig_py) == schema_snapshot(mig_sw)
        assert schema_snapshot(fresh_py) == schema_snapshot(fresh_sw)
        assert schema_snapshot(mig_py) == schema_snapshot(fresh_py)

        with _open(mig_py) as c_py, _open(mig_sw) as c_sw:
            q = (
                "SELECT id, skill, drill_kind, review_status, is_passed, passed_at, attempt_count, "
                "user_audio_local_path, user_audio_duration_sec, user_transcript, agy_feedback "
                "FROM review_drills ORDER BY id;"
            )
            assert c_py.execute(q).fetchall() == c_sw.execute(q).fetchall()
            assert c_py.execute("SELECT seq FROM sqlite_sequence WHERE name = 'review_drills';").fetchone() == (505,)
            assert c_sw.execute("SELECT seq FROM sqlite_sequence WHERE name = 'review_drills';").fetchone() == (505,)


class TestDatabaseConcurrency:
    def test_concurrent_reader_and_writer_succeed_under_wal_mode(self, tmp_path: Path) -> None:
        db_path = tmp_path / "ielts.db"
        init_db(db_path)
        writer_started, reader_finished = threading.Event(), threading.Event()
        errors: list[BaseException] = []
        observed_counts: list[int] = []

        def writer_worker() -> None:
            try:
                with _open(db_path) as conn:
                    conn.execute("BEGIN IMMEDIATE;")
                    conn.executemany(
                        "INSERT INTO practice_logs (practiced_date, skill, test_name, raw_score, band_score) "
                        "VALUES ('2026-12-03', 'listening', ?, 25, 6.0);",
                        [(f"Concurrent Test {i}",) for i in range(1, 21)],
                    )
                    writer_started.set()
                    assert reader_finished.wait(timeout=5.0), "Reader did not complete while writer held lock"
                    conn.commit()
            except BaseException as exc:
                errors.append(exc)
                writer_started.set()

        def reader_worker() -> None:
            try:
                assert writer_started.wait(timeout=5.0), "Writer did not acquire transaction in time"
                with _open(db_path) as conn:
                    observed_counts.append(conn.execute("SELECT COUNT(*) FROM practice_logs;").fetchone()[0])
                reader_finished.set()
            except BaseException as exc:
                errors.append(exc)
                reader_finished.set()

        t_w, t_r = threading.Thread(target=writer_worker), threading.Thread(target=reader_worker)
        t_w.start()
        t_r.start()
        t_w.join(timeout=10.0)
        t_r.join(timeout=10.0)
        assert not errors, f"Concurrent WAL access raised errors: {errors}"
        assert observed_counts == [0]
        with _open(db_path) as conn:
            assert conn.execute("SELECT COUNT(*) FROM practice_logs;").fetchone()[0] == 20


class TestDatabasePathResolutionAndPackaging:
    def test_init_db_default_path_is_repo_relative_and_supports_env_override(self, tmp_path: Path, monkeypatch: pytest.MonkeyPatch) -> None:
        mod = load_script_module("init_db_path_check", INIT_DB_SCRIPT)
        assert mod.DEFAULT_DB_PATH == REPO_ROOT / "data" / "ielts.db"
        monkeypatch.delenv("IELTS_DB_PATH", raising=False)
        assert mod.resolve_db_path() == REPO_ROOT / "data" / "ielts.db"
        custom = tmp_path / "override" / "custom.db"
        monkeypatch.setenv("IELTS_DB_PATH", str(custom))
        assert mod.resolve_db_path() == custom

    def test_build_app_script_uses_configurable_open_source_bundle_id(self) -> None:
        build_sh = (REPO_ROOT / "app" / "scripts" / "build_app.sh").read_text(encoding="utf-8")
        assert 'BUNDLE_ID="${BUNDLE_ID:-io.github.nanzhi84.IELTSWorkbench}"' in build_sh
        assert 'APP_NAME="IELTSWorkbench"' in build_sh

    def test_swift_database_manager_resolve_database_path_precedence_and_fallback(self, tmp_path: Path) -> None:
        if not (BUILD_DIR / "IELTSData.swiftmodule").exists():
            pytest.skip("IELTSData.swiftmodule not built yet; run swift build --package-path app first")

        renamed_repo = tmp_path / "IELTSWorkbench"
        for d in (renamed_repo / "data", renamed_repo / "app", renamed_repo / "dist" / "IELTSWorkbench.app",
                  renamed_repo / "IELTSWorkbench.app", tmp_path / "StandaloneApps" / "IELTSWorkbench.app",
                  tmp_path / "empty_cwd", tmp_path / "fake_home"):
            d.mkdir(parents=True)
        (renamed_repo / "app" / "Package.swift").write_text("// stub\n", encoding="utf-8")

        swift_code = f"""
import Foundation
import IELTSData

@main
struct DBPathProbe {{
    static func main() throws {{
        let renamedRepo = {json.dumps(str(renamed_repo))}
        let renamedRepoAppDir = {json.dumps(str(renamed_repo / "app"))}
        let distApp = URL(fileURLWithPath: {json.dumps(str(renamed_repo / "dist" / "IELTSWorkbench.app"))}, isDirectory: true)
        let rootApp = URL(fileURLWithPath: {json.dumps(str(renamed_repo / "IELTSWorkbench.app"))}, isDirectory: true)
        let standaloneApp = URL(fileURLWithPath: {json.dumps(str(tmp_path / "StandaloneApps" / "IELTSWorkbench.app"))}, isDirectory: true)
        let emptyCwd = {json.dumps(str(tmp_path / "empty_cwd"))}
        let fakeHome = {json.dumps(str(tmp_path / "fake_home"))}
        let overridePath = {json.dumps(str(tmp_path / "explicit_env" / "custom.db"))}
        let expectedRepoDB = {json.dumps(str(renamed_repo / "data" / "ielts.db"))}
        let expectedFallbackDB = {
            json.dumps(str(tmp_path / "fake_home" / "Library" / "Application Support" / "IELTSWorkbench" / "ielts.db"))
        }

        func canonical(_ path: String) -> String {{
            let std = (path as NSString).standardizingPath
            return std.hasPrefix("/private/") ? String(std.dropFirst("/private".count)) : std
        }}
        func expect(_ env: [String: String], _ cwd: String, _ bundle: URL, _ want: String, _ label: String) -> String {{
            let got = DatabaseManager.resolveDatabasePath(environment: env, currentDirectoryPath: cwd, bundleURL: bundle)
            precondition(canonical(got) == canonical(want), "\\(label): expected \\(want), got \\(got)")
            return got
        }}

        _ = expect(["IELTS_DB_PATH": overridePath, "HOME": fakeHome], renamedRepo, distApp, overridePath, "env")
        _ = expect(["HOME": fakeHome], renamedRepo, standaloneApp, expectedRepoDB, "cwd")
        _ = expect(["HOME": fakeHome], renamedRepoAppDir, standaloneApp, expectedRepoDB, "appDir")
        _ = expect(["HOME": fakeHome], "/", distApp, expectedRepoDB, "distApp")
        _ = expect(["HOME": fakeHome], "/", rootApp, expectedRepoDB, "rootApp")
        let pFallback = expect(["HOME": fakeHome], emptyCwd, standaloneApp, expectedFallbackDB, "fallback")

        let db = try DatabaseManager(path: pFallback)
        precondition(FileManager.default.fileExists(atPath: db.databasePath), "Database file not created at fallback path")
        print("OK")
    }}
}}
"""
        out = compile_and_run_swift(tmp_path, "db_path_probe", swift_code, modules=("IELTSData",), parse_as_library=True)
        assert out.strip() == "OK", f"DBPathProbe failed:\n{out}"


class TestStage3CaptureIdempotencyAndIndexUpgrade:
    @pytest.mark.parametrize("runner", ["python", "swift"])
    def test_upgraded_wrong_or_guessed_cover_index_migrates_idempotently_in_python_and_swift(
        self, tmp_path: Path, runner: str
    ) -> None:
        db_path = tmp_path / f"cover_idx_upgrade_{runner}.db"
        init_db(db_path)
        with _open(db_path) as conn:
            conn.executescript(
                """
                DROP INDEX IF EXISTS idx_qitems_wrong_or_guessed_cover;
                CREATE INDEX idx_qitems_wrong_or_guessed_cover
                    ON question_items(log_id, is_correct, is_guessed, agy_error_type, auto_error_type)
                    WHERE is_correct = 0 OR is_guessed = 1;
                """
            )
            conn.commit()
            old_ddl = conn.execute(
                "SELECT sql FROM sqlite_master WHERE type = 'index' AND name = 'idx_qitems_wrong_or_guessed_cover';"
            ).fetchone()[0]
            assert "TRIM(agy_diagnosis)" not in old_ddl

        if runner == "python":
            init_db(db_path)
            init_db(db_path)
        else:
            res1 = run_cli_raw("practice-logs", raw_input="", db_path=db_path)
            assert res1.returncode == 0, f"Swift index upgrade pass 1 failed: {res1.stdout}\n{res1.stderr}"
            res2 = run_cli_raw("practice-logs", raw_input="", db_path=db_path)
            assert res2.returncode == 0, f"Swift index upgrade pass 2 failed: {res2.stdout}\n{res2.stderr}"

        with _open(db_path) as conn:
            assert db_indexes(conn) == EXPECTED_INDEXES and len(EXPECTED_INDEXES) == 40
            assert conn.execute("PRAGMA user_version;").fetchone() == (1100,)
            assert conn.execute("SELECT value FROM settings WHERE key = 'schema_version';").fetchone() == ("11.0",)
            new_ddl = conn.execute(
                "SELECT sql FROM sqlite_master WHERE type = 'index' AND name = 'idx_qitems_wrong_or_guessed_cover';"
            ).fetchone()[0]
            assert "TRIM(agy_diagnosis)" in new_ddl and "evidence_anchor_json" in new_ddl
            plan = " | ".join(
                r[3]
                for r in conn.execute(
                    "EXPLAIN QUERY PLAN "
                    "SELECT log_id, is_correct, is_guessed, agy_error_type, auto_error_type, "
                    "(CASE WHEN TRIM(agy_diagnosis) != '' OR (TRIM(evidence_anchor_json) != '' AND TRIM(evidence_anchor_json) != '{}') THEN 1 ELSE 0 END) "
                    "FROM question_items WHERE is_correct = 0 OR is_guessed = 1;"
                ).fetchall()
            )
            assert "COVERING INDEX idx_qitems_wrong_or_guessed_cover" in plan, f"Unexpected plan: {plan}"

    def test_four_layer_db_capture_idempotency_and_retake_preservation(self, tmp_path: Path) -> None:
        db_path = tmp_path / "four_layer_idempotency.db"
        init_db(db_path)

        swift_code = f"""
import Foundation
import IELTSData

let db = try DatabaseManager(path: {json.dumps(str(db_path))})

func makeItems(_ count: Int, prefix: String) -> [CapturedQuestionDraft] {{
    (1...count).map {{ q in
        CapturedQuestionDraft(
            qNum: q, part: q <= 13 ? 1 : 2, questionType: "tfng", questionText: "Stem \\(q)",
            userAnswer: q % 3 == 0 ? "\\(prefix)_wrong_\\(q)" : "\\(prefix)_ok_\\(q)",
            correctAnswer: "\\(prefix)_ok_\\(q)", isCorrect: q % 3 != 0
        )
    }}
}}

let objBase = CapturedObjectiveTestDraft(
    skill: .reading, testName: "剑18 Test 2 Passage 1", practicedDate: "2026-12-11",
    rawScore: 8, bandScore: nil, totalQuestions: 12, partBreakdown: ["p1": 8],
    items: makeItems(12, prefix: "r1"), captureFingerprint: "koolearn:reading:result:99001",
    sourceUrl: "https://example.test/ielts/report/99001.html?from=list"
)
let objId1 = try db.saveCaptureDraft(.objectiveTest(objBase))

let objAlias = CapturedObjectiveTestDraft(
    skill: .reading, testName: "剑18 Test 2 Passage 1", practicedDate: "2026-12-11",
    rawScore: 8, bandScore: nil, totalQuestions: 12, partBreakdown: ["p1": 8],
    items: makeItems(12, prefix: "r1"), captureFingerprint: "koolearn:reading:report:99001",
    sourceUrl: "https://example.test/ielts/result?testResultId=99001"
)
let richAlias = try db.fetchPersistedCaptureRichness(
    forFingerprint: objAlias.captureFingerprint, fallbackDraft: .objectiveTest(objAlias)
)
precondition(richAlias?.dedupMatchKind == .authoritativeAlias, "Expected authoritativeAlias, got \\(String(describing: richAlias?.dedupMatchKind))")
let objIdAlias = try db.saveCaptureDraft(.objectiveTest(objAlias))
precondition(objIdAlias == objId1, "Authoritative alias created duplicate row: \\(objIdAlias) vs \\(objId1)")

let objHashPartial = CapturedObjectiveTestDraft(
    skill: .reading, testName: "剑18 Test 3 Passage 1", practicedDate: "2026-12-11",
    rawScore: 4, bandScore: nil, totalQuestions: 6, partBreakdown: ["p1": 4],
    items: makeItems(6, prefix: "r2"), captureFingerprint: "koolearn:reading:hash:partial99002",
    sourceUrl: "https://example.test/ielts/answer/?id=501"
)
let objId2 = try db.saveCaptureDraft(.objectiveTest(objHashPartial))
precondition(objId2 != objId1, "Distinct test collided with objId1")

let objAuthFull = CapturedObjectiveTestDraft(
    skill: .reading, testName: "剑18 Test 3 Passage 1", practicedDate: "2026-12-11",
    rawScore: 8, bandScore: nil, totalQuestions: 12, partBreakdown: ["p1": 8],
    items: makeItems(12, prefix: "r2"), captureFingerprint: "koolearn:reading:result:99002",
    sourceUrl: "https://example.test/ielts/report/99002"
)
let richContent = try db.fetchPersistedCaptureRichness(
    forFingerprint: objAuthFull.captureFingerprint, fallbackDraft: .objectiveTest(objAuthFull)
)
precondition(richContent?.dedupMatchKind == .objectiveContentFallback, "Expected objectiveContentFallback, got \\(String(describing: richContent?.dedupMatchKind))")
let objId2Upgraded = try db.saveCaptureDraft(.objectiveTest(objAuthFull))
precondition(objId2Upgraded == objId2, "Partial-to-full content fallback failed to merge: \\(objId2Upgraded) vs \\(objId2)")
let upgradedLog = try db.fetchPracticeLogs(skill: .reading).first {{ $0.id == objId2 }}
precondition(upgradedLog?.captureFingerprint == "koolearn:reading:result:99002", "Expected fingerprint promotion to authoritative ID, got \\(String(describing: upgradedLog?.captureFingerprint))")

let objRetake = CapturedObjectiveTestDraft(
    skill: .reading, testName: "剑18 Test 3 Passage 1", practicedDate: "2026-12-11",
    rawScore: 8, bandScore: nil, totalQuestions: 12, partBreakdown: ["p1": 8],
    items: makeItems(12, prefix: "r2"), captureFingerprint: "koolearn:reading:result:99003",
    sourceUrl: "https://example.test/ielts/report/99003"
)
let objId3 = try db.saveCaptureDraft(.objectiveTest(objRetake))
precondition(objId3 != objId2 && objId3 != objId1, "Genuine retake with distinct authoritative ID must create a new row")
let readingCount = try db.fetchPracticeLogs(skill: .reading).count
precondition(readingCount == 3, "Expected 3 reading rows after alias+upgrade+retake")

let blank1 = CapturedObjectiveTestDraft(
    skill: .listening, testName: "剑18 Test 4 Part 1", practicedDate: "2026-12-11",
    rawScore: 0, bandScore: nil, totalQuestions: 5, partBreakdown: [:],
    items: (1...5).map {{ q in CapturedQuestionDraft(qNum: q, part: 1, questionType: "gap", questionText: "Blank \\(q)", userAnswer: "", correctAnswer: "", isCorrect: false) }},
    captureFingerprint: "koolearn:listening:hash:blank_a", sourceUrl: "https://example.test/ielts/listen/?id=1"
)
let blank2 = CapturedObjectiveTestDraft(
    skill: .listening, testName: "剑18 Test 4 Part 1", practicedDate: "2026-12-11",
    rawScore: 0, bandScore: nil, totalQuestions: 5, partBreakdown: [:],
    items: (1...5).map {{ q in CapturedQuestionDraft(qNum: q, part: 1, questionType: "gap", questionText: "Blank \\(q)", userAnswer: "", correctAnswer: "", isCorrect: false) }},
    captureFingerprint: "koolearn:listening:hash:blank_b", sourceUrl: "https://example.test/ielts/listen/?id=2"
)
let bId1 = try db.saveCaptureDraft(.objectiveTest(blank1))
let bId2 = try db.saveCaptureDraft(.objectiveTest(blank2))
precondition(bId1 != bId2, "Empty unkeyed shells with distinct fingerprints must not content-merge")

let wTask1 = CapturedWritingDraft(
    taskType: .task1, testName: "剑18 Test 2 Writing", promptText: "Describe the chart showing solar output.",
    essayText: "The bar chart illustrates solar generation across four regions from 2010 to 2020 with clear upward trends.",
    wordCount: 18, durationSec: 1200, captureFingerprint: "koolearn:writing:note:77001:task1",
    sourceUrl: "https://example.test/ielts/write/report/77001"
)
let wTask2 = CapturedWritingDraft(
    taskType: .task2, testName: "剑18 Test 2 Writing", promptText: "Discuss urban green spaces.",
    essayText: "Expanding urban parks strengthens community wellbeing and moderates city heat islands across dense neighborhoods.",
    wordCount: 14, durationSec: 2100, captureFingerprint: "koolearn:writing:note:77001:task2",
    sourceUrl: "https://example.test/ielts/write/report/77001"
)
let wId1 = try db.saveCaptureDraft(.writing(wTask1))
let wId2 = try db.saveCaptureDraft(.writing(wTask2))
precondition(wId1 != wId2, "Task 1 and Task 2 sharing mock test note ID must remain separate rows")

let wTask1Alias = CapturedWritingDraft(
    taskType: .task1, testName: "剑18 Test 2 Writing", promptText: "Describe the chart showing solar output.",
    essayText: "The bar chart illustrates solar generation across four regions from 2010 to 2020 with clear upward trends.",
    wordCount: 18, durationSec: 1200, captureFingerprint: "koolearn:writing:record:77001:task1",
    sourceUrl: "https://example.test/ielts/write/result?writingNoteId=77001"
)
let wId1Alias = try db.saveCaptureDraft(.writing(wTask1Alias))
precondition(wId1Alias == wId1, "Writing alias failed to merge into Task 1 row")

let wTask2Retake = CapturedWritingDraft(
    taskType: .task2, testName: "剑18 Test 2 Writing", promptText: "Discuss urban green spaces.",
    essayText: "Expanding urban parks strengthens community wellbeing and moderates city heat islands across dense neighborhoods.",
    wordCount: 14, durationSec: 2100, captureFingerprint: "koolearn:writing:note:77002:task2",
    sourceUrl: "https://example.test/ielts/write/report/77002"
)
let wId3 = try db.saveCaptureDraft(.writing(wTask2Retake))
precondition(wId3 != wId2, "Genuine writing retake with distinct authoritative ID must not collide")
let writingCount = try db.fetchWritingSubmissions().count
precondition(writingCount == 3, "Expected 3 writing submissions")

let sBase = CapturedSpeakingDraft(
    topicTitle: "剑18 Test 2 Part 1", partScope: "part1", practicedDate: "2026-12-11",
    questions: [CapturedSpeakingQuestionDraft(
        part: 1, turnOrder: 1, sourceQuestionKey: "c18_t2_p1_1", examinerQuestion: "Do you enjoy museums?",
        userAudioUrl: "https://cdn.example.test/audio/s88001.mp3?Expires=100&Signature=sigA"
    )],
    captureFingerprint: "koolearn:speaking:record:88001", sourceUrl: "https://example.test/ielts/speak/record/88001"
)
let sId1 = try db.saveCaptureDraft(.speaking(sBase))

let sAlias = CapturedSpeakingDraft(
    topicTitle: "剑18 Test 2 Part 1", partScope: "part1", practicedDate: "2026-12-11",
    questions: [CapturedSpeakingQuestionDraft(
        part: 1, turnOrder: 1, sourceQuestionKey: "c18_t2_p1_1", examinerQuestion: "Do you enjoy museums?",
        userAudioUrl: "https://cdn.example.test/audio/s88001.mp3?Expires=200&Signature=sigB"
    )],
    captureFingerprint: "koolearn:speaking:report:88001", sourceUrl: "https://example.test/ielts/speak/report/88001"
)
let sId1Alias = try db.saveCaptureDraft(.speaking(sAlias))
precondition(sId1Alias == sId1, "Speaking alias failed to merge")

let sAudioFallback = CapturedSpeakingDraft(
    topicTitle: "剑18 Test 2 Part 1", partScope: "part1", practicedDate: "2026-12-11",
    questions: [CapturedSpeakingQuestionDraft(
        part: 1, turnOrder: 1, sourceQuestionKey: "c18_t2_p1_1", examinerQuestion: "Do you enjoy museums?",
        userAudioUrl: "https://cdn.example.test/audio/s88001.mp3?Expires=999&Signature=sigZ"
    )],
    captureFingerprint: "koolearn:speaking:hash:domfallback88001", sourceUrl: "https://example.test/ielts/speak/practice/?id=701"
)
let sId1Audio = try db.saveCaptureDraft(.speaking(sAudioFallback))
precondition(sId1Audio == sId1, "Speaking signed-token audio fallback failed to merge")

let sRetake = CapturedSpeakingDraft(
    topicTitle: "剑18 Test 2 Part 1", partScope: "part1", practicedDate: "2026-12-11",
    questions: [CapturedSpeakingQuestionDraft(
        part: 1, turnOrder: 1, sourceQuestionKey: "c18_t2_p1_1", examinerQuestion: "Do you enjoy museums?",
        userAudioUrl: "https://cdn.example.test/audio/s88001.mp3?Expires=999&Signature=sigZ"
    )],
    captureFingerprint: "koolearn:speaking:record:88002", sourceUrl: "https://example.test/ielts/speak/record/88002"
)
let sId2 = try db.saveCaptureDraft(.speaking(sRetake))
precondition(sId2 != sId1, "Genuine speaking retake with distinct authoritative ID must create a new row")
let speakingCount = try db.fetchSpeakingSessions().count
precondition(speakingCount == 2, "Expected 2 speaking sessions")
print("OK")
"""
        out = compile_and_run_swift(tmp_path, "four_layer_idempotency_probe", swift_code, modules=("IELTSData",))
        assert out.strip() == "OK", f"Four-layer capture idempotency probe failed:\n{out}"
