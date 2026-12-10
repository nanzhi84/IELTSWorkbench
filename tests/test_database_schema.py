from __future__ import annotations

import importlib.util
import json
import os
import sqlite3
import subprocess
import sys
import threading
from pathlib import Path

import pytest

REPO_ROOT = Path(__file__).resolve().parent.parent
INIT_DB_SCRIPT = REPO_ROOT / "scripts" / "init_db.py"
FIXTURES_DIR = Path(__file__).resolve().parent / "fixtures"

EXPECTED_TABLES: dict[str, set[str]] = {
    "settings": {"key", "value", "updated_at"},
    "practice_logs": {
        "id",
        "practiced_date",
        "skill",
        "source_site",
        "test_name",
        "duration_min",
        "raw_score",
        "band_score",
        "total_questions",
        "part_breakdown_json",
        "criteria_json",
        "notes",
        "writing_submission_id",
        "speaking_session_id",
        "capture_fingerprint",
        "source_url",
        "created_at",
    },
    "question_items": {
        "id",
        "log_id",
        "q_num",
        "part",
        "question_type",
        "question_text",
        "user_answer",
        "correct_answer",
        "is_correct",
        "is_guessed",
        "transcript_excerpt",
        "auto_error_type",
        "agy_error_type",
        "agy_diagnosis",
        "group_index",
        "options_json",
        "official_explanation",
        "evidence_anchor_json",
        "created_at",
    },
    "raw_captures": {
        "id",
        "source_url",
        "page_title",
        "skill_hint",
        "payload_json",
        "status",
        "linked_log_id",
        "created_at",
    },
    "writing_submissions": {
        "id",
        "task_type",
        "test_name",
        "prompt_text",
        "image_path",
        "extra_image_paths_json",
        "essay_text",
        "word_count",
        "duration_sec",
        "status",
        "band_overall",
        "tr_score",
        "cc_score",
        "lr_score",
        "gra_score",
        "feedback_md",
        "review_json",
        "capture_fingerprint",
        "source_url",
        "created_at",
        "graded_at",
    },
    "speaking_sessions": {
        "id",
        "practiced_date",
        "topic_title",
        "part_scope",
        "duration_min",
        "status",
        "band_overall",
        "fc_score",
        "lr_score",
        "gra_score",
        "p_score",
        "summary_md",
        "review_json",
        "source_site",
        "capture_fingerprint",
        "source_url",
        "graded_at",
        "created_at",
        "updated_at",
    },
    "speaking_turns": {
        "id",
        "session_id",
        "part",
        "turn_order",
        "source_question_key",
        "examiner_question",
        "question_audio_url",
        "question_audio_local_path",
        "question_audio_duration_sec",
        "user_audio_url",
        "user_audio_local_path",
        "user_audio_duration_sec",
        "user_transcript",
        "turn_feedback",
        "analysis_json",
        "model_answer_text",
        "model_answer_audio_local_path",
        "model_answer_audio_duration_sec",
        "recorded_at",
        "created_at",
        "updated_at",
    },
    "plans": {
        "id",
        "is_active",
        "speaking_focus_json",
        "created_at",
    },
    "plan_tasks": {
        "id",
        "plan_id",
        "sort_order",
        "skill",
        "title",
        "target_path",
        "is_done",
        "done_at",
    },
    "study_clips": {
        "id",
        "selected_text",
        "context_sentence",
        "highlight_start",
        "highlight_end",
        "note",
        "meaning",
        "priority",
        "skill",
        "source_test",
        "source_url",
        "is_mastered",
        "mastered_at",
        "recall_streak",
        "last_recalled_at",
        "created_at",
        "updated_at",
    },
    "practice_materials": {
        "id",
        "log_id",
        "part",
        "title",
        "subtitle",
        "content_blocks_json",
        "question_groups_json",
        "audio_url",
        "audio_local_path",
        "audio_duration_sec",
        "created_at",
        "updated_at",
    },
    "obs_ui_events": {
        "id",
        "session_id",
        "ts",
        "event_type",
        "entity_type",
        "entity_id",
        "duration_ms",
        "meta_json",
    },
    "obs_audio_play_spans": {
        "id",
        "session_id",
        "ts",
        "log_id",
        "part_index",
        "start_sec",
        "end_sec",
        "playback_rate",
        "trigger",
    },
    "obs_capture_runs": {
        "id",
        "run_id",
        "session_id",
        "ts",
        "source_url",
        "page_kind",
        "capture_fingerprint",
        "outcome",
        "js_retries",
        "parse_ms",
        "media_ms",
        "db_ms",
        "payload_bytes",
        "error_code",
        "error_detail",
        "raw_capture_id",
        "quality_json",
        "anomalies_json",
        "richness_before",
        "richness_after",
        "meta_json",
    },
    "obs_perf_samples": {
        "id",
        "session_id",
        "ts",
        "sample_kind",
        "metric_name",
        "value",
        "unit",
        "meta_json",
    },
}

EXPECTED_INDEXES: set[str] = {
    "idx_logs_skill_date",
    "idx_logs_date_id",
    "idx_question_items_log_qnum",
    "idx_qitems_log_part_qnum",
    "idx_qitems_wrong_or_guessed_cover",
    "idx_writing_created_id",
    "idx_writing_status_task",
    "idx_speaking_date_id",
    "idx_speaking_capture_fingerprint",
    "idx_speaking_status_date_id",
    "idx_sturns_session",
    "idx_sturns_session_qkey",
    "idx_clips_mastered_date",
    "idx_clips_mastered_priority_date",
    "idx_clips_skill_source",
    "idx_materials_log",
    "idx_obs_ui_events_ts",
    "idx_obs_ui_events_session_ts",
    "idx_obs_ui_events_type_ts",
    "idx_obs_ui_events_entity",
    "idx_obs_audio_spans_log_part",
    "idx_obs_audio_spans_ts",
    "idx_obs_capture_runs_ts",
    "idx_obs_capture_runs_outcome_ts",
    "idx_obs_capture_runs_fingerprint",
    "idx_obs_capture_runs_raw_capture",
    "idx_obs_perf_samples_kind_metric_ts",
}

PRUNED_OBSOLETE_INDEXES: set[str] = {
    "idx_qitems_log",
    "idx_qitems_error",
    "idx_qitems_log_part_correct",
    "idx_logs_skill_date_id",
    "idx_writing_status_band",
    "idx_clips_test",
    "idx_clips_mastered_skill_date",
}


def _run_init_db(db_path: Path) -> subprocess.CompletedProcess[str]:
    assert INIT_DB_SCRIPT.exists(), f"Database initializer script missing: {INIT_DB_SCRIPT}"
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
    assert result.returncode == 0, (
        f"init_db.py failed with code {result.returncode}\n"
        f"stdout: {result.stdout}\nstderr: {result.stderr}"
    )
    return result


def _open_connection(db_path: Path) -> sqlite3.Connection:
    conn = sqlite3.connect(str(db_path), timeout=5.0)
    conn.execute("PRAGMA foreign_keys = ON;")
    conn.execute("PRAGMA busy_timeout = 5000;")
    return conn


class TestDatabaseInitialization:
    def test_fresh_workspace_creates_all_eleven_tables_and_required_indexes(self, tmp_path: Path) -> None:
        db_path = tmp_path / "ielts.db"
        _run_init_db(db_path)
        assert db_path.exists()

        with _open_connection(db_path) as conn:
            tables = {
                row[0]
                for row in conn.execute(
                    "SELECT name FROM sqlite_master WHERE type='table' AND name NOT LIKE 'sqlite_%';"
                ).fetchall()
            }
            assert tables == set(EXPECTED_TABLES.keys())

            for table_name, expected_columns in EXPECTED_TABLES.items():
                actual_columns = {
                    row[1]
                    for row in conn.execute(f"PRAGMA table_info({table_name});").fetchall()
                }
                assert actual_columns == expected_columns, (
                    f"Column mismatch in table {table_name}: "
                    f"missing={expected_columns - actual_columns}, extra={actual_columns - expected_columns}"
                )

            indexes = {
                row[0]
                for row in conn.execute(
                    "SELECT name FROM sqlite_master WHERE type='index' AND name NOT LIKE 'sqlite_%';"
                ).fetchall()
            }
            assert EXPECTED_INDEXES.issubset(indexes), (
                f"Missing indexes: {EXPECTED_INDEXES - indexes}"
            )
            assert indexes.isdisjoint(PRUNED_OBSOLETE_INDEXES), (
                f"Obsolete redundant indexes should not be present: {indexes & PRUNED_OBSOLETE_INDEXES}"
            )

            schema_version = conn.execute(
                "SELECT value FROM settings WHERE key = 'schema_version';"
            ).fetchone()
            assert schema_version == ("8.0",)

    def test_fresh_workspace_enables_wal_journal_mode(self, tmp_path: Path) -> None:
        db_path = tmp_path / "ielts.db"
        _run_init_db(db_path)

        with _open_connection(db_path) as conn:
            journal_mode = conn.execute("PRAGMA journal_mode;").fetchone()[0]
            assert str(journal_mode).lower() == "wal"

    def test_repeated_initialization_is_idempotent_and_preserves_existing_records(
        self, tmp_path: Path
    ) -> None:
        db_path = tmp_path / "ielts.db"
        _run_init_db(db_path)

        with _open_connection(db_path) as conn:
            conn.execute(
                "INSERT OR REPLACE INTO settings (key, value) VALUES (?, ?);",
                ("return_date", "2027-03-15"),
            )
            cursor = conn.execute(
                """
                INSERT INTO practice_logs (practiced_date, skill, source_site, test_name, raw_score, band_score)
                VALUES (?, ?, ?, ?, ?, ?);
                """,
                ("2026-12-03", "listening", "koolearn", "Cambridge 18 Test 1", 25, 6.0),
            )
            log_id = cursor.lastrowid
            conn.execute(
                """
                INSERT INTO question_items (log_id, q_num, part, user_answer, correct_answer, is_correct, is_guessed)
                VALUES (?, ?, ?, ?, ?, ?, ?);
                """,
                (log_id, 4, 1, "", "suitcases", 0, 0),
            )
            conn.commit()

        # Re-run initialization on the populated database
        _run_init_db(db_path)

        with _open_connection(db_path) as conn:
            return_date = conn.execute(
                "SELECT value FROM settings WHERE key = ?;", ("return_date",)
            ).fetchone()
            assert return_date == ("2027-03-15",)

            log_row = conn.execute(
                "SELECT test_name, raw_score, band_score FROM practice_logs WHERE id = ?;",
                (log_id,),
            ).fetchone()
            assert log_row == ("Cambridge 18 Test 1", 25, 6.0)

            item_count = conn.execute(
                "SELECT COUNT(*) FROM question_items WHERE log_id = ?;", (log_id,)
            ).fetchone()[0]
            assert item_count == 1

    def test_env_override_creates_database_in_nested_custom_directory(self, tmp_path: Path) -> None:
        nested_db = tmp_path / "isolated_run" / "sub" / "custom_ielts.db"
        _run_init_db(nested_db)
        assert nested_db.exists()

        with _open_connection(nested_db) as conn:
            settings = dict(conn.execute("SELECT key, value FROM settings;").fetchall())
            assert settings.get("return_date") == "2027-03-01"
            assert settings.get("schema_version")


class TestDatabaseIntegrityConstraints:
    def test_practice_log_rejects_invalid_skill_value(self, tmp_path: Path) -> None:
        db_path = tmp_path / "ielts.db"
        _run_init_db(db_path)

        with _open_connection(db_path) as conn:
            with pytest.raises(sqlite3.IntegrityError):
                conn.execute(
                    """
                    INSERT INTO practice_logs (practiced_date, skill, test_name, band_score)
                    VALUES ('2026-12-03', 'grammar', 'Invalid Skill Test', 6.5);
                    """
                )

    def test_raw_capture_rejects_invalid_status_value(self, tmp_path: Path) -> None:
        db_path = tmp_path / "ielts.db"
        _run_init_db(db_path)

        with _open_connection(db_path) as conn:
            with pytest.raises(sqlite3.IntegrityError):
                conn.execute(
                    """
                    INSERT INTO raw_captures (source_url, payload_json, status)
                    VALUES ('https://ielts.koolearn.com/report/1', '{}', 'archived');
                    """
                )

    def test_writing_submission_rejects_invalid_task_type_and_status(self, tmp_path: Path) -> None:
        db_path = tmp_path / "ielts.db"
        _run_init_db(db_path)

        with _open_connection(db_path) as conn:
            with pytest.raises(sqlite3.IntegrityError):
                conn.execute(
                    """
                    INSERT INTO writing_submissions (task_type, prompt_text, essay_text, word_count, status)
                    VALUES ('task3', 'Prompt', 'Essay body', 200, 'submitted');
                    """
                )
            with pytest.raises(sqlite3.IntegrityError):
                conn.execute(
                    """
                    INSERT INTO writing_submissions (task_type, prompt_text, essay_text, word_count, status)
                    VALUES ('task2', 'Prompt', 'Essay body', 260, 'draft');
                    """
                )

    def test_speaking_turn_rejects_part_outside_one_to_three(self, tmp_path: Path) -> None:
        db_path = tmp_path / "ielts.db"
        _run_init_db(db_path)
        sample = json.loads((FIXTURES_DIR / "speaking_session_sample.json").read_text(encoding="utf-8"))

        with _open_connection(db_path) as conn:
            session_id = conn.execute(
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
                    sample["duration_min"],
                    sample["band_overall"],
                    sample["fc_score"],
                    sample["lr_score"],
                    sample["gra_score"],
                    sample["p_score"],
                    sample["summary_md"],
                ),
            ).lastrowid

            for invalid_part in (0, 4):
                with pytest.raises(sqlite3.IntegrityError):
                    conn.execute(
                        """
                        INSERT INTO speaking_turns (session_id, part, turn_order, examiner_question, user_transcript)
                        VALUES (?, ?, 1, 'Question?', 'Answer.');
                        """,
                        (session_id, invalid_part),
                    )

    def test_deleting_practice_log_cascades_to_question_items(self, tmp_path: Path) -> None:
        db_path = tmp_path / "ielts.db"
        _run_init_db(db_path)

        with _open_connection(db_path) as conn:
            log_id = conn.execute(
                """
                INSERT INTO practice_logs (practiced_date, skill, test_name, raw_score, band_score)
                VALUES ('2026-12-03', 'listening', 'Cambridge 18 Test 1', 25, 6.0);
                """
            ).lastrowid
            conn.execute(
                """
                INSERT INTO question_items (log_id, q_num, part, user_answer, correct_answer, is_correct)
                VALUES (?, 1, 1, '45', '45', 1), (?, 4, 1, '', 'suitcases', 0);
                """,
                (log_id, log_id),
            )
            conn.commit()

            assert conn.execute("SELECT COUNT(*) FROM question_items;").fetchone()[0] == 2
            conn.execute("DELETE FROM practice_logs WHERE id = ?;", (log_id,))
            conn.commit()
            assert conn.execute("SELECT COUNT(*) FROM question_items;").fetchone()[0] == 0

    def test_deleting_speaking_session_cascades_to_turns_and_nullifies_log_link(
        self, tmp_path: Path
    ) -> None:
        db_path = tmp_path / "ielts.db"
        _run_init_db(db_path)
        sample = json.loads((FIXTURES_DIR / "speaking_session_sample.json").read_text(encoding="utf-8"))

        with _open_connection(db_path) as conn:
            session_id = conn.execute(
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
                    sample["duration_min"],
                    sample["band_overall"],
                    sample["fc_score"],
                    sample["lr_score"],
                    sample["gra_score"],
                    sample["p_score"],
                    sample["summary_md"],
                ),
            ).lastrowid

            for turn in sample["turns"]:
                conn.execute(
                    """
                    INSERT INTO speaking_turns (
                        session_id, part, turn_order, examiner_question, user_transcript, turn_feedback
                    )
                    VALUES (?, ?, ?, ?, ?, ?);
                    """,
                    (
                        session_id,
                        turn["part"],
                        turn["turn_order"],
                        turn["examiner_question"],
                        turn["user_transcript"],
                        turn["turn_feedback"],
                    ),
                )

            log_id = conn.execute(
                """
                INSERT INTO practice_logs (
                    practiced_date, skill, source_site, test_name, band_score, speaking_session_id
                )
                VALUES (?, 'speaking', 'agy_voice', ?, ?, ?);
                """,
                (sample["practiced_date"], sample["topic_title"], sample["band_overall"], session_id),
            ).lastrowid
            conn.commit()

            assert conn.execute("SELECT COUNT(*) FROM speaking_turns;").fetchone()[0] == 3
            conn.execute("DELETE FROM speaking_sessions WHERE id = ?;", (session_id,))
            conn.commit()

            assert conn.execute("SELECT COUNT(*) FROM speaking_turns;").fetchone()[0] == 0
            linked = conn.execute(
                "SELECT speaking_session_id FROM practice_logs WHERE id = ?;", (log_id,)
            ).fetchone()
            assert linked == (None,)

    def test_deleting_writing_submission_nullifies_practice_log_link(self, tmp_path: Path) -> None:
        db_path = tmp_path / "ielts.db"
        _run_init_db(db_path)

        with _open_connection(db_path) as conn:
            sub_id = conn.execute(
                """
                INSERT INTO writing_submissions (
                    task_type, test_name, prompt_text, essay_text, word_count, status, band_overall
                )
                VALUES ('task2', 'C18 T2', 'Public transport prompt', 'Full essay text', 250, 'graded', 6.5);
                """
            ).lastrowid
            log_id = conn.execute(
                """
                INSERT INTO practice_logs (
                    practiced_date, skill, source_site, test_name, band_score, writing_submission_id
                )
                VALUES ('2026-12-03', 'writing', 'koolearn', 'C18 T2', 6.5, ?);
                """,
                (sub_id,),
            ).lastrowid
            conn.commit()

            conn.execute("DELETE FROM writing_submissions WHERE id = ?;", (sub_id,))
            conn.commit()

            linked = conn.execute(
                "SELECT writing_submission_id FROM practice_logs WHERE id = ?;", (log_id,)
            ).fetchone()
            assert linked == (None,)

    def test_deleting_practice_log_nullifies_raw_capture_link(self, tmp_path: Path) -> None:
        db_path = tmp_path / "ielts.db"
        _run_init_db(db_path)

        with _open_connection(db_path) as conn:
            log_id = conn.execute(
                """
                INSERT INTO practice_logs (practiced_date, skill, test_name, raw_score, band_score)
                VALUES ('2026-12-03', 'reading', 'Cambridge 18 Test 1', 32, 7.0);
                """
            ).lastrowid
            capture_id = conn.execute(
                """
                INSERT INTO raw_captures (source_url, page_title, skill_hint, payload_json, status, linked_log_id)
                VALUES ('https://ielts.koolearn.com/report/1', 'Report', 'reading', '{}', 'parsed', ?);
                """,
                (log_id,),
            ).lastrowid
            conn.commit()

            conn.execute("DELETE FROM practice_logs WHERE id = ?;", (log_id,))
            conn.commit()

            linked = conn.execute(
                "SELECT linked_log_id FROM raw_captures WHERE id = ?;", (capture_id,)
            ).fetchone()
            assert linked == (None,)

    def test_deleting_plan_cascades_to_plan_tasks(self, tmp_path: Path) -> None:
        db_path = tmp_path / "ielts.db"
        _run_init_db(db_path)

        with _open_connection(db_path) as conn:
            plan_id = conn.execute(
                """
                INSERT INTO plans (is_active, speaking_focus_json)
                VALUES (1, '{"topic":"tech"}');
                """
            ).lastrowid
            conn.execute(
                """
                INSERT INTO plan_tasks (plan_id, sort_order, skill, title)
                VALUES (?, 1, 'listening', 'Part 2 shadowing'),
                       (?, 2, 'writing', 'Task 2 body paragraph drill');
                """,
                (plan_id, plan_id),
            )
            conn.commit()

            assert conn.execute("SELECT COUNT(*) FROM plan_tasks;").fetchone()[0] == 2
            conn.execute("DELETE FROM plans WHERE id = ?;", (plan_id,))
            conn.commit()
            assert conn.execute("SELECT COUNT(*) FROM plan_tasks;").fetchone()[0] == 0

    def test_practice_material_enforces_part_range_and_unique_log_part(self, tmp_path: Path) -> None:
        db_path = tmp_path / "ielts.db"
        _run_init_db(db_path)

        with _open_connection(db_path) as conn:
            log_id = conn.execute(
                """
                INSERT INTO practice_logs (practiced_date, skill, test_name, raw_score, band_score)
                VALUES ('2026-12-05', 'reading', '剑16 Test 1 Passage 2', 10, NULL);
                """
            ).lastrowid

            for invalid_part in (0, 5):
                with pytest.raises(sqlite3.IntegrityError):
                    conn.execute(
                        """
                        INSERT INTO practice_materials (log_id, part, title)
                        VALUES (?, ?, 'Invalid Part');
                        """,
                        (log_id, invalid_part),
                    )

            conn.execute(
                """
                INSERT INTO practice_materials (log_id, part, title, content_blocks_json)
                VALUES (?, 2, 'The Step Pyramid of Djoser', '[{"id":"A","label":"A","text":"Pyramids..."}]');
                """,
                (log_id,),
            )
            conn.commit()

            with pytest.raises(sqlite3.IntegrityError):
                conn.execute(
                    """
                    INSERT INTO practice_materials (log_id, part, title)
                    VALUES (?, 2, 'Duplicate Part 2');
                    """,
                    (log_id,),
                )

            conn.execute(
                """
                INSERT INTO practice_materials (log_id, part, title)
                VALUES (?, 3, 'Part 3 Material');
                """,
                (log_id,),
            )
            conn.commit()
            assert conn.execute("SELECT COUNT(*) FROM practice_materials WHERE log_id = ?;", (log_id,)).fetchone()[0] == 2

    def test_deleting_practice_log_cascades_to_practice_materials(self, tmp_path: Path) -> None:
        db_path = tmp_path / "ielts.db"
        _run_init_db(db_path)

        with _open_connection(db_path) as conn:
            log_id = conn.execute(
                """
                INSERT INTO practice_logs (practiced_date, skill, test_name, raw_score, band_score)
                VALUES ('2026-12-05', 'listening', '剑16 Test 1 Listening', 30, 7.0);
                """
            ).lastrowid
            conn.execute(
                """
                INSERT INTO practice_materials (log_id, part, title, audio_local_path)
                VALUES (?, 1, 'Part 1', 'attachments/audio/0123456789abcdef.mp3'),
                       (?, 2, 'Part 2', 'attachments/audio/fedcba9876543210.mp3');
                """,
                (log_id, log_id),
            )
            conn.commit()

            assert conn.execute("SELECT COUNT(*) FROM practice_materials;").fetchone()[0] == 2
            conn.execute("DELETE FROM practice_logs WHERE id = ?;", (log_id,))
            conn.commit()
            assert conn.execute("SELECT COUNT(*) FROM practice_materials;").fetchone()[0] == 0

    def test_study_clips_priority_defaults_to_zero_and_enforces_check_constraint(
        self, tmp_path: Path
    ) -> None:
        db_path = tmp_path / "ielts.db"
        _run_init_db(db_path)

        with _open_connection(db_path) as conn:
            default_id = conn.execute(
                """
                INSERT INTO study_clips (selected_text, context_sentence)
                VALUES ('excavated', 'Archaeologists excavated the royal burial site.');
                """
            ).lastrowid
            assert conn.execute(
                "SELECT priority FROM study_clips WHERE id = ?;", (default_id,)
            ).fetchone() == (0,)

            for valid_priority in (0, 1, 2, 3):
                conn.execute(
                    """
                    INSERT INTO study_clips (selected_text, context_sentence, priority)
                    VALUES (?, ?, ?);
                    """,
                    (f"term_{valid_priority}", f"Sentence for priority {valid_priority}.", valid_priority),
                )
            conn.commit()

            for invalid_priority in (-1, 4, 99):
                with pytest.raises(sqlite3.IntegrityError):
                    conn.execute(
                        """
                        INSERT INTO study_clips (selected_text, context_sentence, priority)
                        VALUES ('invalid', 'Invalid priority check.', ?);
                        """,
                        (invalid_priority,),
                    )
                with pytest.raises(sqlite3.IntegrityError):
                    conn.execute(
                        "UPDATE study_clips SET priority = ? WHERE id = ?;",
                        (invalid_priority, default_id),
                    )


class TestSchemaV5Migration:
    def test_legacy_v4_0_database_migrates_idempotently_to_v5_0(self, tmp_path: Path) -> None:
        db_path = tmp_path / "legacy_v4_0.db"
        conn = sqlite3.connect(str(db_path))
        try:
            conn.executescript(
                """
                PRAGMA foreign_keys = ON;
                CREATE TABLE settings (
                    key TEXT PRIMARY KEY,
                    value TEXT NOT NULL,
                    updated_at TEXT NOT NULL DEFAULT (datetime('now'))
                );
                INSERT INTO settings (key, value) VALUES
                    ('schema_version', '4.0'),
                    ('return_date', '2027-04-15');

                CREATE TABLE writing_submissions (
                    id INTEGER PRIMARY KEY AUTOINCREMENT,
                    task_type TEXT NOT NULL CHECK(task_type IN ('task1', 'task2')),
                    test_name TEXT NOT NULL DEFAULT '',
                    prompt_text TEXT NOT NULL,
                    image_path TEXT NOT NULL DEFAULT '',
                    essay_text TEXT NOT NULL,
                    word_count INTEGER NOT NULL DEFAULT 0,
                    duration_sec INTEGER NOT NULL DEFAULT 0,
                    status TEXT NOT NULL DEFAULT 'submitted' CHECK(status IN ('submitted', 'graded')),
                    band_overall REAL,
                    tr_score REAL,
                    cc_score REAL,
                    lr_score REAL,
                    gra_score REAL,
                    feedback_md TEXT NOT NULL DEFAULT '',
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
                    summary_md TEXT NOT NULL DEFAULT '',
                    created_at TEXT NOT NULL DEFAULT (datetime('now'))
                );

                CREATE TABLE practice_logs (
                    id INTEGER PRIMARY KEY AUTOINCREMENT,
                    practiced_date TEXT NOT NULL,
                    skill TEXT NOT NULL CHECK(skill IN ('listening', 'reading', 'writing', 'speaking')),
                    source_site TEXT NOT NULL DEFAULT 'koolearn',
                    test_name TEXT NOT NULL DEFAULT '',
                    duration_min INTEGER DEFAULT 0,
                    raw_score INTEGER,
                    band_score REAL NOT NULL,
                    part_breakdown_json TEXT NOT NULL DEFAULT '{}',
                    criteria_json TEXT NOT NULL DEFAULT '{}',
                    notes TEXT NOT NULL DEFAULT '',
                    writing_submission_id INTEGER REFERENCES writing_submissions(id) ON DELETE SET NULL,
                    speaking_session_id INTEGER REFERENCES speaking_sessions(id) ON DELETE SET NULL,
                    created_at TEXT NOT NULL DEFAULT (datetime('now'))
                );

                CREATE TABLE question_items (
                    id INTEGER PRIMARY KEY AUTOINCREMENT,
                    log_id INTEGER NOT NULL REFERENCES practice_logs(id) ON DELETE CASCADE,
                    q_num INTEGER NOT NULL,
                    part INTEGER NOT NULL DEFAULT 1,
                    question_type TEXT NOT NULL DEFAULT '',
                    question_text TEXT NOT NULL DEFAULT '',
                    user_answer TEXT NOT NULL DEFAULT '',
                    correct_answer TEXT NOT NULL DEFAULT '',
                    is_correct INTEGER NOT NULL CHECK(is_correct IN (0, 1)),
                    is_guessed INTEGER NOT NULL DEFAULT 0 CHECK(is_guessed IN (0, 1)),
                    transcript_excerpt TEXT NOT NULL DEFAULT '',
                    auto_error_type TEXT NOT NULL DEFAULT '',
                    agy_error_type TEXT NOT NULL DEFAULT '',
                    agy_diagnosis TEXT NOT NULL DEFAULT '',
                    created_at TEXT NOT NULL DEFAULT (datetime('now'))
                );

                INSERT INTO writing_submissions (task_type, test_name, prompt_text, essay_text, word_count)
                VALUES ('task2', 'C16 T1 W2', 'Legacy prompt', 'Legacy essay', 275);

                INSERT INTO practice_logs (practiced_date, skill, source_site, test_name, raw_score, band_score)
                VALUES ('2026-12-01', 'reading', 'koolearn', '剑16 Test 1 Passage 2', 9, 6.0);

                INSERT INTO question_items (
                    log_id, q_num, part, question_type, question_text,
                    user_answer, correct_answer, is_correct, is_guessed,
                    agy_error_type, agy_diagnosis
                )
                VALUES (
                    1, 14, 2, 'gap_fill', 'Paragraph A ___',
                    'vii', 'iv', 0, 0,
                    'locator_miss', 'Existing diagnosis must survive migration.'
                );
                """
            )
            conn.commit()
        finally:
            conn.close()

        # Run migration twice to confirm idempotency
        _run_init_db(db_path)
        _run_init_db(db_path)

        with _open_connection(db_path) as conn:
            tables = {
                row[0]
                for row in conn.execute(
                    "SELECT name FROM sqlite_master WHERE type='table' AND name NOT LIKE 'sqlite_%';"
                ).fetchall()
            }
            assert tables == set(EXPECTED_TABLES.keys())
            for table_name, expected_columns in EXPECTED_TABLES.items():
                actual_columns = {
                    row[1]
                    for row in conn.execute(f"PRAGMA table_info({table_name});").fetchall()
                }
                assert actual_columns == expected_columns

            settings = dict(conn.execute("SELECT key, value FROM settings;").fetchall())
            assert settings["schema_version"] == "8.0"
            assert settings["return_date"] == "2027-04-15"

            log_row = conn.execute(
                "SELECT test_name, raw_score, band_score, source_url FROM practice_logs WHERE id = 1;"
            ).fetchone()
            assert log_row == ("剑16 Test 1 Passage 2", 9, 6.0, "")

            item_row = conn.execute(
                """
                SELECT user_answer, correct_answer, is_correct, agy_error_type, agy_diagnosis,
                       group_index, options_json, official_explanation, evidence_anchor_json
                FROM question_items
                WHERE log_id = 1 AND q_num = 14;
                """
            ).fetchone()
            assert item_row == (
                "vii",
                "iv",
                0,
                "locator_miss",
                "Existing diagnosis must survive migration.",
                None,
                "[]",
                "",
                "{}",
            )

            writing_row = conn.execute(
                "SELECT test_name, source_url, review_json FROM writing_submissions WHERE id = 1;"
            ).fetchone()
            assert writing_row == ("C16 T1 W2", "", "{}")

            # Verify migrated practice_logs allows nullable band_score (single-passage reading)
            conn.execute(
                """
                INSERT INTO practice_logs (practiced_date, skill, test_name, raw_score, band_score, total_questions)
                VALUES ('2026-12-05', 'reading', '剑16 Test 1 Passage 3', 11, NULL, 14);
                """
            )
            conn.commit()
            assert conn.execute("PRAGMA foreign_key_check;").fetchall() == []

    def test_v4_2_database_migrates_idempotently_to_v5_0(self, tmp_path: Path) -> None:
        db_path = tmp_path / "legacy_v4_2.db"
        conn = sqlite3.connect(str(db_path))
        try:
            conn.executescript(
                """
                PRAGMA foreign_keys = ON;
                CREATE TABLE settings (
                    key TEXT PRIMARY KEY,
                    value TEXT NOT NULL,
                    updated_at TEXT NOT NULL DEFAULT (datetime('now'))
                );
                INSERT INTO settings (key, value) VALUES
                    ('schema_version', '4.2'),
                    ('return_date', '2027-03-01');

                CREATE TABLE writing_submissions (
                    id INTEGER PRIMARY KEY AUTOINCREMENT,
                    task_type TEXT NOT NULL CHECK(task_type IN ('task1', 'task2')),
                    test_name TEXT NOT NULL DEFAULT '',
                    prompt_text TEXT NOT NULL,
                    image_path TEXT NOT NULL DEFAULT '',
                    essay_text TEXT NOT NULL,
                    word_count INTEGER NOT NULL DEFAULT 0,
                    duration_sec INTEGER NOT NULL DEFAULT 0,
                    status TEXT NOT NULL DEFAULT 'submitted' CHECK(status IN ('submitted', 'graded')),
                    band_overall REAL,
                    tr_score REAL,
                    cc_score REAL,
                    lr_score REAL,
                    gra_score REAL,
                    feedback_md TEXT NOT NULL DEFAULT '',
                    capture_fingerprint TEXT NOT NULL DEFAULT '',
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
                    summary_md TEXT NOT NULL DEFAULT '',
                    created_at TEXT NOT NULL DEFAULT (datetime('now'))
                );

                CREATE TABLE practice_logs (
                    id INTEGER PRIMARY KEY AUTOINCREMENT,
                    practiced_date TEXT NOT NULL,
                    skill TEXT NOT NULL CHECK(skill IN ('listening', 'reading', 'writing', 'speaking')),
                    source_site TEXT NOT NULL DEFAULT 'koolearn',
                    test_name TEXT NOT NULL DEFAULT '',
                    duration_min INTEGER DEFAULT 0,
                    raw_score INTEGER,
                    band_score REAL,
                    total_questions INTEGER,
                    part_breakdown_json TEXT NOT NULL DEFAULT '{}',
                    criteria_json TEXT NOT NULL DEFAULT '{}',
                    notes TEXT NOT NULL DEFAULT '',
                    writing_submission_id INTEGER REFERENCES writing_submissions(id) ON DELETE SET NULL,
                    speaking_session_id INTEGER REFERENCES speaking_sessions(id) ON DELETE SET NULL,
                    capture_fingerprint TEXT NOT NULL DEFAULT '',
                    created_at TEXT NOT NULL DEFAULT (datetime('now'))
                );

                CREATE TABLE question_items (
                    id INTEGER PRIMARY KEY AUTOINCREMENT,
                    log_id INTEGER NOT NULL REFERENCES practice_logs(id) ON DELETE CASCADE,
                    q_num INTEGER NOT NULL,
                    part INTEGER NOT NULL DEFAULT 1,
                    question_type TEXT NOT NULL DEFAULT '',
                    question_text TEXT NOT NULL DEFAULT '',
                    user_answer TEXT NOT NULL DEFAULT '',
                    correct_answer TEXT NOT NULL DEFAULT '',
                    is_correct INTEGER NOT NULL CHECK(is_correct IN (0, 1)),
                    is_guessed INTEGER NOT NULL DEFAULT 0 CHECK(is_guessed IN (0, 1)),
                    transcript_excerpt TEXT NOT NULL DEFAULT '',
                    auto_error_type TEXT NOT NULL DEFAULT '',
                    agy_error_type TEXT NOT NULL DEFAULT '',
                    agy_diagnosis TEXT NOT NULL DEFAULT '',
                    created_at TEXT NOT NULL DEFAULT (datetime('now'))
                );

                CREATE TABLE study_clips (
                    id INTEGER PRIMARY KEY AUTOINCREMENT,
                    selected_text TEXT NOT NULL,
                    context_sentence TEXT NOT NULL,
                    highlight_start INTEGER NOT NULL DEFAULT 0,
                    highlight_end INTEGER NOT NULL DEFAULT 0,
                    note TEXT NOT NULL DEFAULT '',
                    skill TEXT NOT NULL DEFAULT 'reading' CHECK(skill IN ('listening', 'reading', 'writing', 'speaking')),
                    source_test TEXT NOT NULL DEFAULT '',
                    source_url TEXT NOT NULL DEFAULT '',
                    is_mastered INTEGER NOT NULL DEFAULT 0 CHECK(is_mastered IN (0, 1)),
                    mastered_at TEXT,
                    created_at TEXT NOT NULL DEFAULT (datetime('now')),
                    updated_at TEXT NOT NULL DEFAULT (datetime('now'))
                );

                INSERT INTO study_clips (selected_text, context_sentence, highlight_start, highlight_end, note, skill, source_test, source_url)
                VALUES ('monumental', 'It was a monumental achievement.', 9, 19, '不要和 monument 混淆', 'reading', '剑16 Test 1 Passage 2', 'https://ielts.koolearn.com/practice/123');
                """
            )
            conn.commit()
        finally:
            conn.close()

        _run_init_db(db_path)
        _run_init_db(db_path)

        with _open_connection(db_path) as conn:
            assert conn.execute("SELECT value FROM settings WHERE key = 'schema_version';").fetchone() == ("8.0",)
            clip_row = conn.execute(
                "SELECT note, meaning, priority, recall_streak, last_recalled_at FROM study_clips;"
            ).fetchone()
            assert clip_row == ("不要和 monument 混淆", "", 0, 0, None)
            indexes = {
                row[0]
                for row in conn.execute(
                    "SELECT name FROM sqlite_master WHERE type='index' AND name NOT LIKE 'sqlite_%';"
                ).fetchall()
            }
            assert "idx_materials_log" in indexes
            assert conn.execute("PRAGMA foreign_key_check;").fetchall() == []


class TestSchemaV6Migration:
    def test_v5_0_database_migrates_idempotently_to_v6_0_adding_writing_review_json(
        self, tmp_path: Path
    ) -> None:
        db_path = tmp_path / "legacy_v5_0.db"
        _run_init_db(db_path)

        # Simulate a v5.0 writing_submissions table without review_json and user_version = 501
        with _open_connection(db_path) as conn:
            conn.execute("PRAGMA foreign_keys = OFF;")
            conn.executescript(
                """
                DROP TABLE writing_submissions;
                CREATE TABLE writing_submissions (
                    id            INTEGER PRIMARY KEY AUTOINCREMENT,
                    task_type     TEXT NOT NULL CHECK (task_type IN ('task1','task2')),
                    test_name     TEXT DEFAULT '',
                    prompt_text   TEXT NOT NULL,
                    image_path    TEXT DEFAULT '',
                    extra_image_paths_json TEXT NOT NULL DEFAULT '[]',
                    essay_text    TEXT NOT NULL,
                    word_count    INTEGER NOT NULL,
                    duration_sec  INTEGER DEFAULT 0,
                    status        TEXT NOT NULL DEFAULT 'submitted' CHECK (status IN ('submitted','graded')),
                    band_overall  REAL,
                    tr_score      REAL,
                    cc_score      REAL,
                    lr_score      REAL,
                    gra_score     REAL,
                    feedback_md          TEXT DEFAULT '',
                    created_at           TEXT NOT NULL DEFAULT (datetime('now', 'localtime')),
                    graded_at            TEXT,
                    capture_fingerprint  TEXT NOT NULL DEFAULT '',
                    source_url           TEXT NOT NULL DEFAULT ''
                );
                INSERT INTO writing_submissions (
                    task_type, test_name, prompt_text, essay_text, word_count,
                    duration_sec, status, band_overall, tr_score, cc_score, lr_score, gra_score, feedback_md
                )
                VALUES (
                    'task1', '剑16', 'Chart prompt', 'Original untouched essay.', 159,
                    1020, 'graded', 5.0, 5.0, 5.0, 5.0, 5.0, '## 总体诊断\nLegacy markdown.'
                );
                UPDATE settings SET value = '5.0' WHERE key = 'schema_version';
                PRAGMA user_version = 501;
                """
            )
            conn.execute("PRAGMA foreign_keys = ON;")
            conn.commit()

        # Run migration twice to guarantee idempotency
        _run_init_db(db_path)
        _run_init_db(db_path)

        with _open_connection(db_path) as conn:
            cols = {
                row[1]
                for row in conn.execute("PRAGMA table_info(writing_submissions);").fetchall()
            }
            assert cols == EXPECTED_TABLES["writing_submissions"]
            assert "review_json" in cols
            assert conn.execute("SELECT value FROM settings WHERE key = 'schema_version';").fetchone() == ("8.0",)
            assert conn.execute("PRAGMA user_version;").fetchone() == (800,)

            row = conn.execute(
                """
                SELECT test_name, essay_text, feedback_md, review_json, band_overall
                FROM writing_submissions WHERE id = 1;
                """
            ).fetchone()
            assert row == ("剑16", "Original untouched essay.", "## 总体诊断\nLegacy markdown.", "{}", 5.0)
            assert conn.execute("PRAGMA foreign_key_check;").fetchall() == []

    def test_v6_0_database_without_study_clips_priority_migrates_idempotently(
        self, tmp_path: Path
    ) -> None:
        db_path = tmp_path / "legacy_v6_no_priority.db"
        _run_init_db(db_path)

        with _open_connection(db_path) as conn:
            conn.executescript(
                """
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
                INSERT INTO study_clips (
                    selected_text, context_sentence, highlight_start, highlight_end,
                    note, meaning, skill, source_test, is_mastered, recall_streak, last_recalled_at
                )
                VALUES (
                    'the number of',
                    'AI could affect the number of jobs available.',
                    16, 29,
                    '用户原备注不可丢失',
                    '',
                    'reading',
                    '剑16 Test 1 Passage 3',
                    0, 2, '2026-12-01 10:00:00'
                );
                PRAGMA user_version = 600;
                """
            )
            conn.commit()

        _run_init_db(db_path)
        _run_init_db(db_path)

        with _open_connection(db_path) as conn:
            cols = {
                row[1]
                for row in conn.execute("PRAGMA table_info(study_clips);").fetchall()
            }
            assert cols == EXPECTED_TABLES["study_clips"]
            indexes = {
                row[0]
                for row in conn.execute(
                    "SELECT name FROM sqlite_master WHERE type='index' AND name NOT LIKE 'sqlite_%';"
                ).fetchall()
            }
            assert "idx_clips_mastered_priority_date" in indexes

            row = conn.execute(
                """
                SELECT selected_text, note, meaning, priority, recall_streak, last_recalled_at
                FROM study_clips WHERE id = 1;
                """
            ).fetchone()
            assert row == (
                "the number of",
                "用户原备注不可丢失",
                "",
                0,
                2,
                "2026-12-01 10:00:00",
            )

            for invalid_priority in (-1, 4):
                with pytest.raises(sqlite3.IntegrityError):
                    conn.execute(
                        "UPDATE study_clips SET priority = ? WHERE id = 1;",
                        (invalid_priority,),
                    )


class TestSchemaV7Migration:
    def test_v6_0_speaking_database_migrates_idempotently_to_v7_0_preserving_legacy_graded_rows(
        self, tmp_path: Path
    ) -> None:
        db_path = tmp_path / "legacy_v6_0_speaking.db"
        _run_init_db(db_path)

        # Simulate a v6.0 speaking_sessions (NOT NULL scores) + speaking_turns + linked practice_logs row
        with _open_connection(db_path) as conn:
            conn.execute("PRAGMA foreign_keys = OFF;")
            conn.executescript(
                """
                DROP TABLE speaking_turns;
                DROP TABLE speaking_sessions;
                CREATE TABLE speaking_sessions (
                    id              INTEGER PRIMARY KEY AUTOINCREMENT,
                    practiced_date  TEXT NOT NULL,
                    topic_title     TEXT NOT NULL,
                    duration_min    INTEGER DEFAULT 0,
                    band_overall    REAL NOT NULL,
                    fc_score        REAL NOT NULL,
                    lr_score        REAL NOT NULL,
                    gra_score       REAL NOT NULL,
                    p_score         REAL NOT NULL,
                    summary_md      TEXT DEFAULT '',
                    created_at      TEXT NOT NULL DEFAULT (datetime('now', 'localtime'))
                );
                CREATE TABLE speaking_turns (
                    id                INTEGER PRIMARY KEY AUTOINCREMENT,
                    session_id        INTEGER NOT NULL REFERENCES speaking_sessions(id) ON DELETE CASCADE,
                    part              INTEGER NOT NULL CHECK (part IN (1, 2, 3)),
                    turn_order        INTEGER NOT NULL,
                    examiner_question TEXT NOT NULL,
                    user_transcript   TEXT NOT NULL,
                    turn_feedback     TEXT DEFAULT '',
                    created_at        TEXT NOT NULL DEFAULT (datetime('now', 'localtime'))
                );
                INSERT INTO speaking_sessions (
                    practiced_date, topic_title, duration_min,
                    band_overall, fc_score, lr_score, gra_score, p_score, summary_md, created_at
                )
                VALUES (
                    '2026-12-06', 'AGY Voice Mock: Work & Study', 14,
                    6.5, 6.5, 6.0, 6.5, 6.5, 'Legacy SOP 3 summary.', '2026-12-06 18:00:00'
                );
                INSERT INTO speaking_turns (
                    session_id, part, turn_order, examiner_question, user_transcript, turn_feedback, created_at
                )
                VALUES (
                    1, 1, 1,
                    'Do you work or are you a student?',
                    'I am currently a university student studying computer science.',
                    'good -> pretty solid',
                    '2026-12-06 18:02:00'
                );
                INSERT INTO practice_logs (
                    practiced_date, skill, source_site, test_name, duration_min,
                    band_score, criteria_json, speaking_session_id
                )
                VALUES (
                    '2026-12-06', 'speaking', 'agy_voice', 'AGY Voice Mock: Work & Study', 14,
                    6.5, '{"FC":6.5,"LR":6.0,"GRA":6.5,"P":6.5}', 1
                );
                UPDATE settings SET value = '6.0' WHERE key = 'schema_version';
                PRAGMA user_version = 600;
                """
            )
            conn.execute("PRAGMA foreign_keys = ON;")
            conn.commit()

        # Run migration twice to guarantee idempotency
        _run_init_db(db_path)
        _run_init_db(db_path)

        with _open_connection(db_path) as conn:
            assert conn.execute("SELECT value FROM settings WHERE key = 'schema_version';").fetchone() == ("8.0",)
            assert conn.execute("PRAGMA user_version;").fetchone() == (800,)
            assert conn.execute("PRAGMA foreign_key_check;").fetchall() == []

            sess_cols = {row[1] for row in conn.execute("PRAGMA table_info(speaking_sessions);").fetchall()}
            turn_cols = {row[1] for row in conn.execute("PRAGMA table_info(speaking_turns);").fetchall()}
            assert sess_cols == EXPECTED_TABLES["speaking_sessions"]
            assert turn_cols == EXPECTED_TABLES["speaking_turns"]

            # Verify migrated legacy session survived as 'graded' with all foreign keys intact
            sess_row = conn.execute(
                """
                SELECT topic_title, status, band_overall, fc_score, source_site, review_json, created_at, updated_at
                FROM speaking_sessions WHERE id = 1;
                """
            ).fetchone()
            assert sess_row == (
                "AGY Voice Mock: Work & Study",
                "graded",
                6.5,
                6.5,
                "agy_voice",
                "{}",
                "2026-12-06 18:00:00",
                "2026-12-06 18:00:00",
            )

            turn_row = conn.execute(
                """
                SELECT examiner_question, user_transcript, turn_feedback, analysis_json,
                       question_audio_local_path, user_audio_local_path, model_answer_text,
                       model_answer_audio_local_path, updated_at
                FROM speaking_turns WHERE session_id = 1;
                """
            ).fetchone()
            assert turn_row == (
                "Do you work or are you a student?",
                "I am currently a university student studying computer science.",
                "good -> pretty solid",
                "{}",
                "",
                "",
                "",
                "",
                "2026-12-06 18:02:00",
            )

            linked_log = conn.execute(
                "SELECT speaking_session_id, band_score FROM practice_logs WHERE skill = 'speaking';"
            ).fetchone()
            assert linked_log == (1, 6.5)

            # Verify new ungraded 'recorded' session accepts NULL scores and rejects invalid status
            cur = conn.execute(
                """
                INSERT INTO speaking_sessions (
                    practiced_date, topic_title, part_scope, status,
                    band_overall, fc_score, lr_score, gra_score, p_score,
                    source_site, capture_fingerprint, source_url
                )
                VALUES (
                    '2026-12-07', 'C16-T1-P1 一起工作/学习的人', 'part1', 'recorded',
                    NULL, NULL, NULL, NULL, NULL,
                    'koolearn', 'koolearn:speaking:q:4179:2026-12-07', 'https://ielts.koolearn.com/ielts/speak/4179.html'
                );
                """
            )
            recorded_id = cur.lastrowid
            assert recorded_id is not None and recorded_id > 1

            with pytest.raises(sqlite3.IntegrityError):
                conn.execute(
                    """
                    INSERT INTO speaking_sessions (practiced_date, topic_title, status)
                    VALUES ('2026-12-07', 'Invalid Status', 'draft');
                    """
                )

            # Verify legacy SOP 3 INSERT (without status/source_site) still defaults to 'graded' / 'agy_voice'
            cur_legacy = conn.execute(
                """
                INSERT INTO speaking_sessions (
                    practiced_date, topic_title, duration_min,
                    band_overall, fc_score, lr_score, gra_score, p_score, summary_md
                )
                VALUES ('2026-12-07', 'Legacy SOP3 Insert', 12, 7.0, 7.0, 6.5, 7.0, 7.0, 'Nice work.');
                """
            )
            legacy_check = conn.execute(
                "SELECT status, source_site FROM speaking_sessions WHERE id = ?;",
                (cur_legacy.lastrowid,),
            ).fetchone()
            assert legacy_check == ("graded", "agy_voice")
            conn.commit()


class TestSchemaV8Migration:
    def test_v7_0_plans_database_migrates_idempotently_to_v8_0_dropping_legacy_prose_columns(
        self, tmp_path: Path
    ) -> None:
        db_path = tmp_path / "legacy_v7_0_plans.db"
        _run_init_db(db_path)

        # Simulate a v7.0 DB where plans has diagnosis_summary/top_weaknesses_json and plan_tasks has detail
        with _open_connection(db_path) as conn:
            conn.execute("PRAGMA foreign_keys = OFF;")
            conn.executescript(
                """
                DROP TABLE plan_tasks;
                DROP TABLE plans;
                CREATE TABLE plans (
                    id                    INTEGER PRIMARY KEY AUTOINCREMENT,
                    is_active             INTEGER NOT NULL DEFAULT 1,
                    diagnosis_summary     TEXT NOT NULL,
                    top_weaknesses_json   TEXT NOT NULL DEFAULT '[]',
                    speaking_focus_json   TEXT NOT NULL DEFAULT '{}',
                    created_at            TEXT NOT NULL DEFAULT (datetime('now', 'localtime'))
                );
                CREATE TABLE plan_tasks (
                    id           INTEGER PRIMARY KEY AUTOINCREMENT,
                    plan_id      INTEGER NOT NULL REFERENCES plans(id) ON DELETE CASCADE,
                    sort_order   INTEGER NOT NULL DEFAULT 0,
                    skill        TEXT NOT NULL,
                    title        TEXT NOT NULL,
                    detail       TEXT DEFAULT '',
                    target_path  TEXT DEFAULT '',
                    is_done      INTEGER NOT NULL DEFAULT 0,
                    done_at      TEXT
                );
                INSERT INTO plans (id, is_active, diagnosis_summary, top_weaknesses_json, speaking_focus_json, created_at)
                VALUES
                    (3, 0, 'Old inactive wall of text', '[{"skill":"listening"}]', '{"mode":"old"}', '2026-12-05 10:00:00'),
                    (4, 1, 'Verbose 600-char summary', '[{"skill":"writing"}]', '{"mode":"baseline","target_band":6.5}', '2026-12-08 06:37:38');
                INSERT INTO plan_tasks (id, plan_id, sort_order, skill, title, detail, target_path, is_done, done_at)
                VALUES
                    (17, 4, 1, 'listening', '精听复盘 剑16 Test 1 听力（P2–P4）', 'Redundant prose detail', 'review:listening?log_id=6', 0, NULL),
                    (18, 4, 2, 'speaking', '语音完成首场 AGY 口语全真摸底', 'Another verbose note', '', 1, '2026-12-08 09:00:00');
                UPDATE settings SET value = '7.0' WHERE key = 'schema_version';
                PRAGMA user_version = 700;
                """
            )
            conn.execute("PRAGMA foreign_keys = ON;")
            conn.commit()

        # Run migration twice to guarantee idempotency
        _run_init_db(db_path)
        _run_init_db(db_path)

        with _open_connection(db_path) as conn:
            assert conn.execute("SELECT value FROM settings WHERE key = 'schema_version';").fetchone() == ("8.0",)
            assert conn.execute("PRAGMA user_version;").fetchone() == (800,)
            assert conn.execute("PRAGMA foreign_key_check;").fetchall() == []

            plans_cols = {row[1] for row in conn.execute("PRAGMA table_info(plans);").fetchall()}
            tasks_cols = {row[1] for row in conn.execute("PRAGMA table_info(plan_tasks);").fetchall()}
            assert plans_cols == EXPECTED_TABLES["plans"]
            assert tasks_cols == EXPECTED_TABLES["plan_tasks"]
            assert "diagnosis_summary" not in plans_cols
            assert "top_weaknesses_json" not in plans_cols
            assert "detail" not in tasks_cols

            # Verify preserved plan rows & speaking_focus_json
            plans_rows = conn.execute(
                "SELECT id, is_active, speaking_focus_json, created_at FROM plans ORDER BY id;"
            ).fetchall()
            assert plans_rows == [
                (3, 0, '{"mode":"old"}', "2026-12-05 10:00:00"),
                (4, 1, '{"mode":"baseline","target_band":6.5}', "2026-12-08 06:37:38"),
            ]

            # Verify preserved plan_tasks rows & completion state
            task_rows = conn.execute(
                "SELECT id, plan_id, sort_order, skill, title, target_path, is_done, done_at FROM plan_tasks ORDER BY id;"
            ).fetchall()
            assert task_rows == [
                (17, 4, 1, "listening", "精听复盘 剑16 Test 1 听力（P2–P4）", "review:listening?log_id=6", 0, None),
                (18, 4, 2, "speaking", "语音完成首场 AGY 口语全真摸底", "", 1, "2026-12-08 09:00:00"),
            ]

            # Verify indexes & ON DELETE CASCADE survived table rebuild
            indexes = {
                row[0]
                for row in conn.execute(
                    "SELECT name FROM sqlite_master WHERE type='index' AND name NOT LIKE 'sqlite_%';"
                ).fetchall()
            }
            assert "idx_plans_active_id" in indexes
            assert "idx_plan_tasks_plan_sort" in indexes

            conn.execute("DELETE FROM plans WHERE id = 4;")
            conn.commit()
            assert conn.execute("SELECT COUNT(*) FROM plan_tasks WHERE plan_id = 4;").fetchone()[0] == 0

    def test_swift_database_manager_migrates_v7_0_plans_to_v8_0_in_place(self, tmp_path: Path) -> None:
        cli_bin = REPO_ROOT / "app" / ".build" / "debug" / "ielts-cli"
        assert cli_bin.exists(), f"Missing Swift CLI binary: {cli_bin}"

        db_path = tmp_path / "swift_v7_0_plans.db"
        _run_init_db(db_path)

        with _open_connection(db_path) as conn:
            conn.execute("PRAGMA foreign_keys = OFF;")
            conn.executescript(
                """
                DROP TABLE plan_tasks;
                DROP TABLE plans;
                CREATE TABLE plans (
                    id                    INTEGER PRIMARY KEY AUTOINCREMENT,
                    is_active             INTEGER NOT NULL DEFAULT 1,
                    diagnosis_summary     TEXT NOT NULL,
                    top_weaknesses_json   TEXT NOT NULL DEFAULT '[]',
                    speaking_focus_json   TEXT NOT NULL DEFAULT '{}',
                    created_at            TEXT NOT NULL DEFAULT (datetime('now', 'localtime'))
                );
                CREATE TABLE plan_tasks (
                    id           INTEGER PRIMARY KEY AUTOINCREMENT,
                    plan_id      INTEGER NOT NULL REFERENCES plans(id) ON DELETE CASCADE,
                    sort_order   INTEGER NOT NULL DEFAULT 0,
                    skill        TEXT NOT NULL,
                    title        TEXT NOT NULL,
                    detail       TEXT DEFAULT '',
                    target_path  TEXT DEFAULT '',
                    is_done      INTEGER NOT NULL DEFAULT 0,
                    done_at      TEXT
                );
                INSERT INTO plans (id, is_active, diagnosis_summary, top_weaknesses_json, speaking_focus_json)
                VALUES (1, 1, 'Legacy summary', '[]', '{"part1_topics":["Work"]}');
                INSERT INTO plan_tasks (id, plan_id, sort_order, skill, title, detail, target_path, is_done)
                VALUES (1, 1, 1, 'reading', '复盘 剑16 Test 2 阅读', 'Legacy detail', 'review:reading?test=剑16%20Test%202', 0);
                UPDATE settings SET value = '7.0' WHERE key = 'schema_version';
                PRAGMA user_version = 700;
                """
            )
            conn.execute("PRAGMA foreign_keys = ON;")
            conn.commit()

        env = os.environ.copy()
        env["IELTS_DB_PATH"] = str(db_path)
        res = subprocess.run(
            [str(cli_bin), "db-stats", "--db", str(db_path)],
            cwd=str(REPO_ROOT),
            env=env,
            capture_output=True,
            text=True,
            timeout=20,
        )
        assert res.returncode == 0, f"ielts-cli db-stats failed: {res.stdout}\n{res.stderr}"

        with _open_connection(db_path) as conn:
            assert conn.execute("SELECT value FROM settings WHERE key = 'schema_version';").fetchone() == ("8.0",)
            assert conn.execute("PRAGMA user_version;").fetchone() == (800,)
            assert conn.execute("PRAGMA foreign_key_check;").fetchall() == []
            assert {r[1] for r in conn.execute("PRAGMA table_info(plans);").fetchall()} == EXPECTED_TABLES["plans"]
            assert {r[1] for r in conn.execute("PRAGMA table_info(plan_tasks);").fetchall()} == EXPECTED_TABLES["plan_tasks"]
            assert conn.execute("SELECT speaking_focus_json FROM plans WHERE id = 1;").fetchone() == (
                '{"part1_topics":["Work"]}',
            )
            assert conn.execute("SELECT title, target_path, is_done FROM plan_tasks WHERE id = 1;").fetchone() == (
                "复盘 剑16 Test 2 阅读",
                "review:reading?test=剑16%20Test%202",
                0,
            )


class TestDatabaseConcurrency:
    def test_concurrent_reader_and_writer_succeed_under_wal_mode(self, tmp_path: Path) -> None:
        db_path = tmp_path / "ielts.db"
        _run_init_db(db_path)

        writer_started = threading.Event()
        reader_finished = threading.Event()
        errors: list[BaseException] = []
        observed_counts: list[int] = []

        def writer_worker() -> None:
            try:
                conn = _open_connection(db_path)
                try:
                    conn.execute("BEGIN IMMEDIATE;")
                    for idx in range(1, 21):
                        conn.execute(
                            """
                            INSERT INTO practice_logs (practiced_date, skill, test_name, raw_score, band_score)
                            VALUES ('2026-12-03', 'listening', ?, 25, 6.0);
                            """,
                            (f"Concurrent Test {idx}",),
                        )
                    writer_started.set()
                    assert reader_finished.wait(timeout=5.0), "Reader did not complete while writer held lock"
                    conn.commit()
                finally:
                    conn.close()
            except BaseException as exc:  # pragma: no cover - surfaced in main thread assertion
                errors.append(exc)
                writer_started.set()

        def reader_worker() -> None:
            try:
                assert writer_started.wait(timeout=5.0), "Writer did not acquire transaction in time"
                conn = _open_connection(db_path)
                try:
                    count_during_write = conn.execute("SELECT COUNT(*) FROM practice_logs;").fetchone()[0]
                    observed_counts.append(count_during_write)
                finally:
                    conn.close()
                reader_finished.set()
            except BaseException as exc:  # pragma: no cover - surfaced in main thread assertion
                errors.append(exc)
                reader_finished.set()

        t_writer = threading.Thread(target=writer_worker)
        t_reader = threading.Thread(target=reader_worker)
        t_writer.start()
        t_reader.start()
        t_writer.join(timeout=10.0)
        t_reader.join(timeout=10.0)

        assert not errors, f"Concurrent WAL access raised errors: {errors}"
        assert observed_counts == [0]

        with _open_connection(db_path) as conn:
            final_count = conn.execute("SELECT COUNT(*) FROM practice_logs;").fetchone()[0]
            assert final_count == 20


class TestDatabasePathResolutionAndPackaging:
    def test_init_db_default_path_is_repo_relative_and_supports_env_override(
        self, tmp_path: Path, monkeypatch: pytest.MonkeyPatch
    ) -> None:
        spec = importlib.util.spec_from_file_location("init_db_path_check", str(INIT_DB_SCRIPT))
        assert spec is not None and spec.loader is not None
        mod = importlib.util.module_from_spec(spec)
        spec.loader.exec_module(mod)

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

    def test_swift_database_manager_resolve_database_path_precedence_and_fallback(
        self, tmp_path: Path
    ) -> None:
        build_dir = REPO_ROOT / "app" / ".build" / "debug"
        if not (build_dir / "IELTSData.swiftmodule").exists():
            pytest.skip("IELTSData.swiftmodule not built yet; run swift build --package-path app first")

        # Create a renamed repo layout (`IELTSWorkbench/`, not `IELTS/`) + standalone app layout + isolated HOME
        renamed_repo = tmp_path / "IELTSWorkbench"
        (renamed_repo / "data").mkdir(parents=True)
        (renamed_repo / "app").mkdir(parents=True)
        (renamed_repo / "app" / "Package.swift").write_text("// stub\n", encoding="utf-8")
        dist_app = renamed_repo / "dist" / "IELTSWorkbench.app"
        dist_app.mkdir(parents=True)
        root_app = renamed_repo / "IELTSWorkbench.app"
        root_app.mkdir(parents=True)

        standalone_app = tmp_path / "StandaloneApps" / "IELTSWorkbench.app"
        standalone_app.mkdir(parents=True)
        empty_cwd = tmp_path / "empty_cwd"
        empty_cwd.mkdir(parents=True)
        fake_home = tmp_path / "fake_home"
        fake_home.mkdir(parents=True)
        override_db = tmp_path / "explicit_env" / "custom.db"

        swift_src = tmp_path / "db_path_probe.swift"
        exe = tmp_path / "db_path_probe"
        swift_src.write_text(
            f"""
import Foundation
import IELTSData

@main
struct DBPathProbe {{
    static func main() throws {{
        let renamedRepo = {json.dumps(str(renamed_repo))}
        let renamedRepoAppDir = {json.dumps(str(renamed_repo / "app"))}
        let distApp = URL(fileURLWithPath: {json.dumps(str(dist_app))}, isDirectory: true)
        let rootApp = URL(fileURLWithPath: {json.dumps(str(root_app))}, isDirectory: true)
        let standaloneApp = URL(fileURLWithPath: {json.dumps(str(standalone_app))}, isDirectory: true)
        let emptyCwd = {json.dumps(str(empty_cwd))}
        let fakeHome = {json.dumps(str(fake_home))}
        let overridePath = {json.dumps(str(override_db))}
        let expectedRepoDB = {json.dumps(str(renamed_repo / "data" / "ielts.db"))}
        let expectedFallbackDB = {json.dumps(str(fake_home / "Library" / "Application Support" / "IELTSWorkbench" / "ielts.db"))}

        func canonical(_ path: String) -> String {{
            let std = (path as NSString).standardizingPath
            return std.hasPrefix("/private/") ? String(std.dropFirst("/private".count)) : std
        }}

        // 1. IELTS_DB_PATH env var always takes top precedence
        let pEnv = DatabaseManager.resolveDatabasePath(
            environment: ["IELTS_DB_PATH": overridePath, "HOME": fakeHome],
            currentDirectoryPath: renamedRepo,
            bundleURL: distApp
        )
        precondition(canonical(pEnv) == canonical(overridePath), "Expected env override \\(overridePath), got \\(pEnv)")

        // 2. Repo-local data/ relative to cwd (works for renamed IELTSWorkbench/ folder)
        let pCwd = DatabaseManager.resolveDatabasePath(
            environment: ["HOME": fakeHome],
            currentDirectoryPath: renamedRepo,
            bundleURL: standaloneApp
        )
        precondition(canonical(pCwd) == canonical(expectedRepoDB), "Expected cwd repo DB \\(expectedRepoDB), got \\(pCwd)")

        // 3. Running from `<repo>/app` resolves `<repo>/data/ielts.db`
        let pAppDir = DatabaseManager.resolveDatabasePath(
            environment: ["HOME": fakeHome],
            currentDirectoryPath: renamedRepoAppDir,
            bundleURL: standaloneApp
        )
        precondition(canonical(pAppDir) == canonical(expectedRepoDB), "Expected app-dir repo DB \\(expectedRepoDB), got \\(pAppDir)")

        // 4. Finder launch (`cwd == "/"`) of `dist/IELTSWorkbench.app` resolves `../../data/ielts.db`
        let pDistApp = DatabaseManager.resolveDatabasePath(
            environment: ["HOME": fakeHome],
            currentDirectoryPath: "/",
            bundleURL: distApp
        )
        precondition(canonical(pDistApp) == canonical(expectedRepoDB), "Expected dist .app repo DB \\(expectedRepoDB), got \\(pDistApp)")

        // 5. `.app` directly in repo root resolves `../data/ielts.db`
        let pRootApp = DatabaseManager.resolveDatabasePath(
            environment: ["HOME": fakeHome],
            currentDirectoryPath: "/",
            bundleURL: rootApp
        )
        precondition(canonical(pRootApp) == canonical(expectedRepoDB), "Expected root .app repo DB \\(expectedRepoDB), got \\(pRootApp)")

        // 6. Standalone `.app` with no nearby `data/` falls back to Application Support and auto-creates dirs on open
        let pFallback = DatabaseManager.resolveDatabasePath(
            environment: ["HOME": fakeHome],
            currentDirectoryPath: emptyCwd,
            bundleURL: standaloneApp
        )
        precondition(canonical(pFallback) == canonical(expectedFallbackDB), "Expected Application Support fallback \\(expectedFallbackDB), got \\(pFallback)")

        let db = try DatabaseManager(path: pFallback)
        precondition(FileManager.default.fileExists(atPath: db.databasePath), "Database file not created at fallback path")
        print("OK")
    }}
}}
""",
            encoding="utf-8",
        )
        comp = subprocess.run(
            [
                "swiftc",
                "-parse-as-library",
                "-I",
                str(build_dir),
                "-L",
                str(build_dir),
                "-lIELTSData",
                "-lsqlite3",
                str(swift_src),
                "-o",
                str(exe),
            ],
            cwd=str(REPO_ROOT),
            capture_output=True,
            text=True,
            timeout=60,
        )
        assert comp.returncode == 0, f"swiftc failed:\n{comp.stderr}"
        run = subprocess.run([str(exe)], cwd=str(tmp_path), capture_output=True, text=True, timeout=30)
        assert run.returncode == 0 and run.stdout.strip() == "OK", (
            f"DBPathProbe failed:\n{run.stdout}\n{run.stderr}"
        )
