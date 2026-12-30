from __future__ import annotations

import json
import os
import sqlite3
import subprocess
import sys
import threading
from pathlib import Path

import pytest

from conftest import (
    FIXTURES_DIR,
    INIT_DB_SCRIPT,
    REPO_ROOT,
    assert_study_clips_query_plans,
    compile_and_run_swift,
    db_indexes,
    db_tables,
    has_swift_module,
    init_db,
    open_conn,
    run_cli_raw,
    table_columns,
)

EXPECTED_TABLES: dict[str, set[str]] = {
    "settings": {"key", "value"},
    "practice_logs": {
        "id", "practiced_date", "skill", "test_name", "raw_score", "band_score",
        "capture_fingerprint", "source_url",
        "canonical_test_key", "canonical_unit_key", "source_entity_id", "attempt_status",
    },
    "question_items": {
        "id", "log_id", "q_num", "part", "question_type", "question_text", "user_answer", "correct_answer",
        "is_correct", "is_guessed", "auto_error_type", "agy_error_type", "agy_diagnosis",
        "group_index", "options_json", "official_explanation", "evidence_anchor_json",
    },
    "raw_captures": {"id", "source_url", "page_title", "skill_hint", "payload_json", "status", "created_at"},
    "writing_submissions": {
        "id", "practiced_date", "task_type", "test_name", "prompt_text", "image_paths_json", "essay_text",
        "word_count", "duration_sec", "status", "band_overall", "tr_score", "cc_score", "lr_score", "gra_score",
        "review_json", "capture_fingerprint", "source_url",
        "canonical_test_key", "canonical_unit_key", "source_entity_id", "attempt_status",
    },
    "speaking_sessions": {
        "id", "practiced_date", "topic_title", "part_scope", "status", "band_overall",
        "fc_score", "lr_score", "gra_score", "p_score", "review_json",
        "capture_fingerprint", "source_url",
        "canonical_test_key", "canonical_unit_key", "source_entity_id", "attempt_status",
    },
    "speaking_turns": {
        "id", "session_id", "part", "turn_order", "source_question_key", "examiner_question",
        "question_audio_url", "question_audio_local_path", "question_audio_duration_sec",
        "user_audio_url", "user_audio_local_path", "user_audio_duration_sec", "user_transcript",
        "analysis_json", "model_answer_text", "model_answer_audio_local_path",
        "model_answer_audio_duration_sec",
    },
    "study_clips": {
        "id", "selected_text", "context_sentence", "highlight_start", "highlight_end", "note", "meaning",
        "priority", "skill", "source_test", "source_url", "is_mastered", "mastered_at",
        "recall_streak", "last_recalled_at", "created_at", "updated_at",
    },
    "practice_materials": {
        "id", "log_id", "part", "title", "content_blocks_json", "question_groups_json",
        "audio_url", "audio_local_path",
    },
    "review_drills": {
        "id", "skill", "log_id", "question_item_id", "writing_submission_id",
        "speaking_session_id", "speaking_turn_id", "sort_order", "payload_json",
        "explanation", "review_status", "user_audio_local_path", "user_audio_duration_sec",
        "user_transcript", "agy_feedback",
    },
    "obs_sessions": {
        "session_id", "started_at", "ended_at", "app_version", "build_version",
        "git_sha", "os_version", "schema_version",
    },
    "obs_ui_events": {
        "id", "session_id", "ts", "event_type", "entity_type", "entity_id", "duration_ms", "meta_json",
        "source", "surface", "control_id", "trace_id",
    },
    "obs_input_events": {
        "id", "session_id", "ts", "source", "surface", "field_name", "action",
        "entity_type", "entity_id", "trigger", "content_text", "previous_text",
        "content_hash", "outcome", "meta_json",
    },
    "obs_audio_play_spans": {
        "id", "session_id", "ts", "log_id", "part_index", "start_sec", "end_sec", "playback_rate", "trigger",
        "skill", "entity_type", "entity_id", "speaking_turn_id", "review_drill_id",
        "bar_surface", "track_kind", "audio_take_id", "audio_local_path", "play_session_id",
        "track_duration_sec", "wall_listened_ms", "end_reason", "coverage_ratio", "coord_space",
    },
    "obs_audio_events": {
        "id", "session_id", "ts", "play_session_id", "source", "skill", "bar_surface",
        "entity_type", "entity_id", "speaking_turn_id", "review_drill_id",
        "track_kind", "audio_take_id", "audio_local_path", "action",
        "from_sec", "to_sec", "delta_sec", "track_duration_sec", "from_rate", "to_rate",
        "was_playing", "trigger", "end_reason", "meta_json",
    },
    "speaking_audio_takes": {
        "id", "created_at", "obs_session_id", "speaking_session_id", "speaking_turn_id", "review_drill_id",
        "source_kind", "take_index", "run_id", "is_active", "superseded_by_take_id",
        "audio_local_path", "audio_url", "audio_sha256", "audio_bytes", "duration_sec",
        "sample_rate", "channel_count", "transcript", "agy_feedback", "review_status",
    },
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
    "idx_logs_status_skill_date", "idx_logs_active_canonical",
    "idx_writing_capture_fingerprint", "idx_writing_date_id", "idx_writing_status_task",
    "idx_writing_status_active_date", "idx_writing_active_canonical",
    "idx_speaking_date_id", "idx_speaking_capture_fingerprint", "idx_speaking_status_date_id",
    "idx_speaking_status_active_date", "idx_speaking_active_canonical",
    "idx_sturns_session", "idx_sturns_session_qkey_uniq", "idx_sturns_closed_loop_cover",
    "idx_question_items_log_qnum", "idx_qitems_log_part_qnum", "idx_qitems_wrong_or_guessed_cover",
    "idx_clips_mastered_date", "idx_clips_mastered_priority_date",
    "idx_clips_mastered_skill_source_date", "idx_clips_skill_source_date", "idx_clips_skill_source_loop_cover",
    "idx_clips_loop_summary_cover", "idx_clips_norm_text_ctx", "idx_clips_writing_norm_text",
    "idx_raw_captures_status_created", "idx_raw_captures_parsed_unpruned",
    "idx_obs_sessions_started",
    "idx_obs_ui_events_ts", "idx_obs_ui_events_session_ts", "idx_obs_ui_events_type_ts",
    "idx_obs_ui_events_trace_id", "idx_obs_ui_events_surface_ts",
    "idx_obs_input_events_ts", "idx_obs_input_events_session_ts",
    "idx_obs_input_events_entity_ts", "idx_obs_input_events_surface_ts",
    "idx_obs_audio_spans_log_part", "idx_obs_audio_spans_ts", "idx_obs_audio_spans_session",
    "idx_obs_audio_spans_skill_ts",
    "idx_obs_audio_events_ts", "idx_obs_audio_events_session_ts", "idx_obs_audio_events_entity_ts",
    "idx_speaking_audio_takes_turn", "idx_speaking_audio_takes_turn_active",
    "idx_speaking_audio_takes_drill", "idx_speaking_audio_takes_drill_active",
    "idx_speaking_audio_takes_session",
    "idx_obs_capture_runs_ts", "idx_obs_capture_runs_outcome_ts", "idx_obs_capture_runs_fingerprint",
    "idx_obs_capture_runs_raw_capture", "idx_obs_capture_runs_session", "idx_obs_capture_runs_group",
    "idx_obs_capture_runs_trace_id",
    "idx_obs_perf_samples_kind_metric_ts", "idx_obs_perf_samples_ts", "idx_obs_perf_samples_trace_id",
    "idx_review_drills_log", "idx_review_drills_writing_cover", "idx_review_drills_speaking_cover",
    "idx_review_drills_qitem", "idx_review_drills_sturn",
    "idx_review_drills_counts_cover",
}

DROPPED_LEGACY_COLUMNS: dict[str, set[str]] = {
    "settings": {"updated_at"},
    "practice_logs": {"total_questions", "part_breakdown_json", "notes", "writing_submission_id", "speaking_session_id", "created_at"},
    "question_items": {"created_at", "transcript_excerpt"},
    "practice_materials": {"created_at", "updated_at"},
    "raw_captures": {"linked_log_id"},
    "writing_submissions": {"image_path", "extra_image_paths_json", "feedback_md", "created_at", "graded_at"},
    "speaking_sessions": {"summary_md", "graded_at", "created_at", "updated_at"},
    "speaking_turns": {"turn_feedback", "created_at", "updated_at"},
    "review_drills": {"drill_kind", "is_passed", "passed_at", "attempt_count", "last_attempt_at", "created_at", "updated_at"},
}


def _open(db_path: Path) -> sqlite3.Connection:
    conn = open_conn(db_path)
    conn.execute("PRAGMA busy_timeout = 5000;")
    return conn


def _insert_sample_speaking_session(conn: sqlite3.Connection) -> tuple[int, dict]:
    sample = json.loads((FIXTURES_DIR / "speaking_session_sample.json").read_text(encoding="utf-8"))
    sid = int(conn.execute(
        "INSERT INTO speaking_sessions (practiced_date, topic_title, part_scope, status, band_overall, fc_score, lr_score, "
        "gra_score, p_score, review_json) "
        "VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?);",
        (
            sample["practiced_date"], sample["topic_title"], sample["part_scope"], sample["status"],
            sample["band_overall"], sample["fc_score"], sample["lr_score"], sample["gra_score"],
            sample["p_score"], json.dumps(sample["review"], ensure_ascii=False),
        ),
    ).lastrowid)
    return sid, sample


class TestDatabaseInitialization:
    @pytest.mark.requires_macos
    def test_fresh_workspace_creates_canonical_v12_tables_and_indexes(self, tmp_path: Path) -> None:
        db_path = tmp_path / "ielts.db"
        init_db(db_path)
        assert db_path.exists()
        with _open(db_path) as conn:
            assert len(EXPECTED_TABLES) == 18
            assert len(EXPECTED_TABLES["review_drills"]) == 15
            assert len(EXPECTED_INDEXES) == 69
            assert db_tables(conn) == set(EXPECTED_TABLES.keys())
            assert {"plans", "plan_tasks"}.isdisjoint(db_tables(conn))
            for table_name, expected_cols in EXPECTED_TABLES.items():
                actual_cols = table_columns(conn, table_name)
                msg = f"{table_name}: missing={expected_cols - actual_cols}, extra={actual_cols - expected_cols}"
                assert actual_cols == expected_cols, msg
                if table_name in DROPPED_LEGACY_COLUMNS:
                    assert actual_cols.isdisjoint(DROPPED_LEGACY_COLUMNS[table_name])
            indexes = db_indexes(conn)
            assert indexes == EXPECTED_INDEXES, f"Index mismatch: missing={EXPECTED_INDEXES - indexes}, extra={indexes - EXPECTED_INDEXES}"
            assert conn.execute("SELECT value FROM settings WHERE key = 'schema_version';").fetchone() == ("15.0",)
            assert conn.execute("PRAGMA user_version;").fetchone() == (1500,)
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
            clip_plan = " | ".join(
                r[3]
                for r in conn.execute(
                    "EXPLAIN QUERY PLAN "
                    "SELECT COUNT(*), "
                    "COALESCE(SUM(CASE WHEN is_mastered != 0 THEN 1 ELSE 0 END), 0), "
                    "COALESCE(SUM(CASE WHEN is_mastered = 0 THEN 1 ELSE 0 END), 0), "
                    "COALESCE(SUM(CASE WHEN is_mastered != 0 THEN CASE WHEN anchor IS NOT NULL AND substr(anchor, 1, 10) <= ? THEN 1 ELSE 0 END "
                    "WHEN recall_streak <= 0 THEN 1 "
                    "WHEN recall_streak = 1 THEN CASE WHEN anchor IS NULL OR substr(anchor, 1, 10) <= ? THEN 1 ELSE 0 END "
                    "ELSE CASE WHEN anchor IS NULL OR substr(anchor, 1, 10) <= ? THEN 1 ELSE 0 END END), 0), "
                    "COALESCE(SUM(CASE WHEN is_mastered = 0 AND recall_streak <= 0 THEN 0 WHEN anchor IS NULL THEN 0 "
                    "WHEN (length(anchor) = 19 AND datetime(anchor) = anchor AND anchor >= '0001') "
                    "OR (length(anchor) = 10 AND date(anchor) = anchor AND anchor >= '0001') THEN 0 ELSE 1 END), 0) "
                    "FROM (SELECT is_mastered, recall_streak, "
                    "CASE WHEN is_mastered != 0 THEN COALESCE(last_recalled_at, mastered_at, updated_at) "
                    "ELSE COALESCE(last_recalled_at, updated_at) END AS anchor FROM study_clips);",
                    ("2026-11-19", "2026-12-08", "2026-12-03"),
                ).fetchall()
            )
            assert "COVERING INDEX idx_clips_loop_summary_cover" in clip_plan, f"Unexpected clip summary plan: {clip_plan}"
            review_drills_plan = " | ".join(
                r[3]
                for r in conn.execute(
                    "EXPLAIN QUERY PLAN "
                    "SELECT skill, log_id, writing_submission_id, speaking_session_id, "
                    "COUNT(*), "
                    "COALESCE(SUM(CASE WHEN review_status = 'passed' THEN 1 ELSE 0 END), 0), "
                    "COALESCE(SUM(CASE WHEN review_status = 'submitted' THEN 1 ELSE 0 END), 0) "
                    "FROM review_drills "
                    "GROUP BY skill, log_id, writing_submission_id, speaking_session_id;"
                ).fetchall()
            )
            assert "COVERING INDEX idx_review_drills_counts_cover" in review_drills_plan, (
                f"Unexpected review_drills summary plan: {review_drills_plan}"
            )
            assert "TEMP B-TREE" not in review_drills_plan.upper(), (
                f"Unexpected TEMP B-TREE in review_drills summary plan: {review_drills_plan}"
            )
            sturns_plan = " | ".join(
                r[3]
                for r in conn.execute(
                    "EXPLAIN QUERY PLAN "
                    "SELECT session_id, part, "
                    "MAX(CASE WHEN TRIM(analysis_json) != '' AND TRIM(analysis_json) != '{}' THEN 1 ELSE 0 END) "
                    "FROM speaking_turns "
                    "GROUP BY session_id, part;"
                ).fetchall()
            )
            assert "COVERING INDEX idx_sturns_closed_loop_cover" in sturns_plan, (
                f"Unexpected speaking_turns closed-loop plan: {sturns_plan}"
            )
            assert "TEMP B-TREE" not in sturns_plan.upper(), (
                f"Unexpected TEMP B-TREE in speaking_turns closed-loop plan: {sturns_plan}"
            )
            clip_group_plan = " | ".join(
                r[3]
                for r in conn.execute(
                    "EXPLAIN QUERY PLAN "
                    "SELECT skill, source_test, COUNT(*), MAX(created_at) "
                    "FROM study_clips WHERE is_mastered = 0 GROUP BY skill, source_test;"
                ).fetchall()
            )
            assert "COVERING INDEX idx_clips_mastered_skill_source_date" in clip_group_plan, (
                f"Unexpected unmastered clip group plan: {clip_group_plan}"
            )
            assert "TEMP B-TREE" not in clip_group_plan.upper(), (
                f"Unexpected TEMP B-TREE in unmastered clip group plan: {clip_group_plan}"
            )
            clip_filtered_summary_plan = " | ".join(
                r[3]
                for r in conn.execute(
                    "EXPLAIN QUERY PLAN "
                    "SELECT is_mastered, recall_streak, last_recalled_at, mastered_at, updated_at "
                    "FROM study_clips WHERE skill = 'reading';"
                ).fetchall()
            )
            assert "COVERING INDEX idx_clips_skill_source_loop_cover" in clip_filtered_summary_plan, (
                f"Unexpected filtered clip summary plan: {clip_filtered_summary_plan}"
            )

    def test_study_clips_covering_indexes_replace_legacy_index_on_upgrade(self, tmp_path: Path) -> None:
        db_path = tmp_path / "study_clips_cover_upgrade.db"
        init_db(db_path)

        with _open(db_path) as conn:
            conn.execute("DROP INDEX idx_clips_mastered_skill_source_date;")
            conn.execute("DROP INDEX idx_clips_skill_source_date;")
            conn.execute("DROP INDEX idx_clips_skill_source_loop_cover;")
            conn.execute("CREATE INDEX idx_clips_skill_source ON study_clips(skill, source_test);")
            conn.commit()
            assert "idx_clips_skill_source" in db_indexes(conn)

        init_db(db_path)

        with _open(db_path) as conn:
            indexes = db_indexes(conn)
            assert "idx_clips_skill_source" not in indexes
            assert {
                "idx_clips_mastered_skill_source_date",
                "idx_clips_skill_source_date",
                "idx_clips_skill_source_loop_cover",
            }.issubset(indexes)
            unmastered_group_plan = " | ".join(
                r[3]
                for r in conn.execute(
                    "EXPLAIN QUERY PLAN "
                    "SELECT skill, source_test, COUNT(*), MAX(created_at) "
                    "FROM study_clips WHERE is_mastered = 0 GROUP BY skill, source_test;"
                ).fetchall()
            )
            assert "USING COVERING INDEX idx_clips_mastered_skill_source_date" in unmastered_group_plan, (
                f"Unexpected unmastered group plan after upgrade: {unmastered_group_plan}"
            )
            assert "TEMP B-TREE" not in unmastered_group_plan.upper(), (
                f"Unexpected TEMP B-TREE after upgrade: {unmastered_group_plan}"
            )
            filtered_summary_plan = " | ".join(
                r[3]
                for r in conn.execute(
                    "EXPLAIN QUERY PLAN "
                    "SELECT is_mastered, recall_streak, last_recalled_at, mastered_at, updated_at "
                    "FROM study_clips WHERE skill = 'reading' AND source_test = '剑18 Test 1';"
                ).fetchall()
            )
            assert "USING COVERING INDEX idx_clips_skill_source_loop_cover" in filtered_summary_plan, (
                f"Unexpected filtered summary plan after upgrade: {filtered_summary_plan}"
            )

    @pytest.mark.requires_macos
    def test_speaking_turns_closed_loop_covering_index_auto_created_on_v14_upgrade(
        self, tmp_path: Path
    ) -> None:
        db_path = tmp_path / "sturns_cover_upgrade.db"
        init_db(db_path)

        with _open(db_path) as conn:
            conn.execute("DROP INDEX idx_sturns_closed_loop_cover;")
            sid = int(conn.execute(
                "INSERT INTO speaking_sessions (practiced_date, topic_title, part_scope, status) "
                "VALUES ('2026-12-20', 'Upgrade Test', 'part1_2_3', 'graded');"
            ).lastrowid)
            conn.executemany(
                "INSERT INTO speaking_turns (session_id, part, turn_order, examiner_question, user_transcript, analysis_json) "
                "VALUES (?, ?, ?, ?, ?, ?);",
                [
                    (sid, 1, 1, "Q1", "A1", "{}"),
                    (sid, 2, 1, "Q2", "A2", '{"summary":"good"}'),
                    (sid, 3, 1, "Q3", "A3", "   "),
                ],
            )
            conn.commit()
            assert "idx_sturns_closed_loop_cover" not in db_indexes(conn)

        # Re-initializing an existing v15 DB must create idx_sturns_closed_loop_cover without bumping user_version.
        init_db(db_path)
        with _open(db_path) as conn:
            assert conn.execute("PRAGMA user_version;").fetchone() == (1500,)
            assert "idx_sturns_closed_loop_cover" in db_indexes(conn)
            sql = (
                "SELECT session_id, part, "
                "MAX(CASE WHEN TRIM(analysis_json) != '' AND TRIM(analysis_json) != '{}' THEN 1 ELSE 0 END) "
                "FROM speaking_turns "
                "GROUP BY session_id, part;"
            )
            plan = " | ".join(r[3] for r in conn.execute("EXPLAIN QUERY PLAN " + sql).fetchall())
            assert "COVERING INDEX idx_sturns_closed_loop_cover" in plan, f"Unexpected plan: {plan}"
            assert "TEMP B-TREE" not in plan.upper(), f"Unexpected TEMP B-TREE: {plan}"
            rows = conn.execute(sql).fetchall()
            assert rows == [(sid, 1, 0), (sid, 2, 1), (sid, 3, 0)]

    def test_study_clips_normalized_expression_indexes_hit_explain_query_plan_and_allow_legacy_duplicates(
        self, tmp_path: Path
    ) -> None:
        db_path = tmp_path / "clips_expr_idx.db"
        init_db(db_path)

        with _open(db_path) as conn:
            # Simulate an existing v14 DB before the two new indexes existed, with legacy duplicate normalized rows.
            conn.execute("DROP INDEX idx_clips_norm_text_ctx;")
            conn.execute("DROP INDEX idx_clips_writing_norm_text;")
            conn.executemany(
                "INSERT INTO study_clips (selected_text, context_sentence, skill, source_test) VALUES (?, ?, ?, ?);",
                [
                    ("  Ubiquitous ", " Sensors are Ubiquitous today. ", "reading", "Cambridge 18 Test 1"),
                    ("ubiquitous", "sensors are ubiquitous today.", "reading", "Cambridge 18 Test 1"),
                    ("  Cohesive ", " Cohesive devices matter. ", "writing", "Task 2 Essay 1"),
                    ("cohesive", "Cohesive devices matter.", "writing", "Task 2 Essay 1"),
                ],
            )
            conn.commit()

        # Re-initializing must auto-create both non-unique expression indexes without failing on duplicates or bumping user_version.
        init_db(db_path)
        with _open(db_path) as conn:
            assert conn.execute("PRAGMA user_version;").fetchone() == (1500,)
            indexes = db_indexes(conn)
            assert "idx_clips_norm_text_ctx" in indexes
            assert "idx_clips_writing_norm_text" in indexes

            assert_study_clips_query_plans(conn)

    def test_v14_to_v15_coord_space_migration_creates_backup_and_tags_legacy_slices_idempotently(self, tmp_path: Path) -> None:
        db_dir = tmp_path / "v14_to_v15_py"
        db_dir.mkdir()
        db_path = db_dir / "ielts.db"
        init_db(db_path)

        with _open(db_path) as conn:
            # Simulate an existing v1400 DB before coord_space existed.
            conn.execute("ALTER TABLE obs_audio_play_spans DROP COLUMN coord_space;")
            conn.executemany(
                """
                INSERT INTO obs_audio_play_spans (
                    session_id, ts, log_id, part_index, start_sec, end_sec, playback_rate, trigger,
                    skill, entity_type, entity_id, bar_surface, track_kind
                ) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?);
                """,
                [
                    ("sess-legacy", "2026-12-20T10:00:00.000Z", 10, 2, 1.0, 9.0, 1.0, "play_button", "listening", "review_drill", 501, "listening_cloze_bar", "listening_slice"),
                    ("sess-legacy", "2026-12-20T10:01:00.000Z", 10, 2, 120.0, 132.0, 1.0, "play_button", "listening", "practice_log", 10, "listening_main_bar", "listening_part"),
                    ("sess-legacy", "2026-12-20T10:02:00.000Z", 0, 0, 5.0, 15.0, 1.0, "web:pause", "listening", "koolearn_web", 0, "koolearn_web_audio", "web_audio"),
                ],
            )
            conn.execute("UPDATE settings SET value = '14.0' WHERE key = 'schema_version';")
            conn.execute("PRAGMA user_version = 1400;")
            conn.commit()
            assert "coord_space" not in table_columns(conn, "obs_audio_play_spans")

        # First upgrade creates a pre-v1500 backup, bumps user_version to 1500, adds coord_space,
        # and tags pre-existing listening_slice rows as slice_relative.
        init_db(db_path)
        pre_snaps = sorted((db_dir / "backups").glob("pre-v1500-*.db"))
        assert len(pre_snaps) == 1, f"Expected 1 pre-v1500 backup snapshot, found {pre_snaps}"
        with _open(pre_snaps[0]) as snap_conn:
            assert snap_conn.execute("PRAGMA user_version;").fetchone() == (1400,)
            assert "coord_space" not in table_columns(snap_conn, "obs_audio_play_spans")

        with _open(db_path) as conn:
            assert conn.execute("PRAGMA user_version;").fetchone() == (1500,)
            assert conn.execute("SELECT value FROM settings WHERE key = 'schema_version';").fetchone() == ("15.0",)
            assert "coord_space" in table_columns(conn, "obs_audio_play_spans")
            rows = conn.execute(
                "SELECT track_kind, entity_type, coord_space FROM obs_audio_play_spans ORDER BY id ASC;"
            ).fetchall()
            assert rows == [
                ("listening_slice", "review_drill", "slice_relative"),
                ("listening_part", "practice_log", "absolute"),
                ("web_audio", "koolearn_web", "absolute"),
            ]

            # Insert a newly normalized listening_slice row with absolute coordinates.
            conn.execute(
                """
                INSERT INTO obs_audio_play_spans (
                    session_id, ts, log_id, part_index, start_sec, end_sec, playback_rate, trigger,
                    skill, entity_type, entity_id, bar_surface, track_kind, coord_space
                ) VALUES ('sess-new', '2026-12-21T10:00:00.000Z', 10, 2, 122.0, 136.0, 1.0, 'play_button',
                          'listening', 'review_drill', 502, 'listening_cloze_bar', 'listening_slice', 'absolute');
                """
            )
            conn.commit()

        # Re-running init_db must be idempotent, create no second backup, and preserve the normalized 'absolute' row.
        init_db(db_path)
        assert len(sorted((db_dir / "backups").glob("pre-v1500-*.db"))) == 1
        with _open(db_path) as conn:
            rows_after = conn.execute(
                "SELECT session_id, track_kind, coord_space FROM obs_audio_play_spans ORDER BY id ASC;"
            ).fetchall()
            assert rows_after == [
                ("sess-legacy", "listening_slice", "slice_relative"),
                ("sess-legacy", "listening_part", "absolute"),
                ("sess-legacy", "web_audio", "absolute"),
                ("sess-new", "listening_slice", "absolute"),
            ]

    @pytest.mark.requires_macos
    def test_fresh_init_python_and_swift_produce_identical_v12_schema_parity(self, tmp_path: Path) -> None:
        fresh_py = tmp_path / "v12_fresh_py.db"
        fresh_sw = tmp_path / "v12_fresh_sw.db"
        init_db(fresh_py)
        res = run_cli_raw("obs-prune", raw_input="", db_path=fresh_sw)
        assert res.returncode == 0, f"Swift fresh v13 init failed: {res.stdout}\n{res.stderr}"

        def schema_snapshot(path: Path) -> tuple[dict[str, set[str]], set[str], set[str], int, str]:
            with _open(path) as conn:
                tables = sorted(db_tables(conn))
                triggers = {
                    r[0] for r in conn.execute("SELECT name FROM sqlite_master WHERE type='trigger';").fetchall()
                }
                return (
                    {t: table_columns(conn, t) for t in tables},
                    db_indexes(conn),
                    triggers,
                    int(conn.execute("PRAGMA user_version;").fetchone()[0]),
                    str(conn.execute("SELECT value FROM settings WHERE key = 'schema_version';").fetchone()[0]),
                )

        snap_py = schema_snapshot(fresh_py)
        snap_sw = schema_snapshot(fresh_sw)
        assert snap_py == snap_sw
        assert len(snap_py[2]) == 8
        assert snap_py[3] == 1500 and snap_py[4] == "15.0"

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
            assert settings.get("return_date") == "2027-03-01" and settings.get("schema_version") == "15.0"

    def test_init_db_cli_help_db_flag_and_unknown_flag_safety(self, tmp_path: Path) -> None:
        sentinel_env_db = tmp_path / "env_sentinel" / "should_not_exist.db"
        cli_target_db = tmp_path / "cli_flag_target" / "explicit.db"
        base_env = os.environ.copy()
        base_env["IELTS_DB_PATH"] = str(sentinel_env_db)

        # 1) --help prints usage and exits 0 WITHOUT touching any DB
        help_res = subprocess.run(
            [sys.executable, str(INIT_DB_SCRIPT), "--help"],
            env=base_env, cwd=str(REPO_ROOT), capture_output=True, text=True, timeout=15.0,
        )
        assert help_res.returncode == 0, help_res.stderr
        assert "--db" in help_res.stdout
        assert not sentinel_env_db.exists() and not sentinel_env_db.parent.exists()

        # 2) Unknown CLI flags exit with code 2 WITHOUT touching any DB
        bad_res = subprocess.run(
            [sys.executable, str(INIT_DB_SCRIPT), "--bogus-unknown-flag"],
            env=base_env, cwd=str(REPO_ROOT), capture_output=True, text=True, timeout=15.0,
        )
        assert bad_res.returncode == 2
        assert "unrecognized arguments" in bad_res.stderr
        assert not sentinel_env_db.exists() and not sentinel_env_db.parent.exists()

        # 3) Empty --db exits with code 2 WITHOUT touching any DB
        empty_res = subprocess.run(
            [sys.executable, str(INIT_DB_SCRIPT), "--db", "   "],
            env=base_env, cwd=str(REPO_ROOT), capture_output=True, text=True, timeout=15.0,
        )
        assert empty_res.returncode == 2
        assert not sentinel_env_db.exists()

        # 4) --db <path> initializes/migrates explicit path and overrides IELTS_DB_PATH
        ok_res = subprocess.run(
            [sys.executable, str(INIT_DB_SCRIPT), "--db", str(cli_target_db)],
            env=base_env, cwd=str(REPO_ROOT), capture_output=True, text=True, timeout=15.0,
        )
        assert ok_res.returncode == 0, ok_res.stderr
        assert str(cli_target_db) in ok_res.stdout
        assert cli_target_db.is_file()
        assert not sentinel_env_db.exists()
        with _open(cli_target_db) as conn:
            assert conn.execute("PRAGMA user_version;").fetchone() == (1500,)
            assert conn.execute("SELECT value FROM settings WHERE key = 'schema_version';").fetchone() == ("15.0",)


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
                "INSERT INTO practice_logs (practiced_date, skill, test_name, band_score) "
                "VALUES ('2026-12-03', 'writing', 'Forbidden Mirror Writing', 6.5);",
                id="practice_logs_rejects_writing",
            ),
            pytest.param(
                "INSERT INTO practice_logs (practiced_date, skill, test_name, band_score) "
                "VALUES ('2026-12-03', 'speaking', 'Forbidden Mirror Speaking', 6.5);",
                id="practice_logs_rejects_speaking",
            ),
            pytest.param(
                "INSERT INTO raw_captures (source_url, payload_json, status) "
                "VALUES ('https://ielts.koolearn.com/report/1', '{}', 'archived');",
                id="invalid_raw_status",
            ),
            pytest.param(
                "INSERT INTO writing_submissions (practiced_date, task_type, prompt_text, essay_text, word_count, status) "
                "VALUES ('2026-12-03', 'task3', 'Prompt', 'Essay body', 200, 'submitted');",
                id="invalid_task_type",
            ),
            pytest.param(
                "INSERT INTO writing_submissions (practiced_date, task_type, prompt_text, essay_text, word_count, status) "
                "VALUES ('2026-12-03', 'task2', 'Prompt', 'Essay body', 260, 'draft');",
                id="invalid_writing_status",
            ),
            pytest.param(
                "INSERT INTO writing_submissions (task_type, prompt_text, essay_text, word_count, status) "
                "VALUES ('task2', 'Prompt', 'Essay body', 260, 'submitted');",
                id="writing_requires_practiced_date",
            ),
        ],
    )
    def test_check_constraints_reject_invalid_enum_values(self, tmp_path: Path, sql: str) -> None:
        db_path = tmp_path / "ielts.db"
        init_db(db_path)
        with _open(db_path) as conn:
            with pytest.raises(sqlite3.IntegrityError):
                conn.execute(sql)

    @pytest.mark.requires_macos
    def test_subjective_criteria_triggers_enforce_integers_and_auto_derive_band_overall(self, tmp_path: Path) -> None:
        py_db = tmp_path / "triggers_py.db"
        sw_db = tmp_path / "triggers_sw.db"
        init_db(py_db)
        assert run_cli_raw("obs-prune", raw_input="", db_path=sw_db, timeout=15.0).returncode == 0

        for db_path in (py_db, sw_db):
            with _open(db_path) as conn:
                # Reject non-integer, out-of-range, and non-numeric criteria on INSERT
                for bad in (6.5, 4.5, 5.1, -1, 10, "abc"):
                    with pytest.raises(sqlite3.IntegrityError):
                        conn.execute(
                            "INSERT INTO writing_submissions (practiced_date, task_type, prompt_text, essay_text, word_count, tr_score) "
                            "VALUES ('2026-12-10', 'task2', 'P', 'E', 100, ?);",
                            (bad,),
                        )
                    with pytest.raises(sqlite3.IntegrityError):
                        conn.execute(
                            "INSERT INTO speaking_sessions (practiced_date, topic_title, p_score) "
                            "VALUES ('2026-12-10', 'Work', ?);",
                            (bad,),
                        )

                # Auto-derive band_overall when all 4 integer criteria are inserted (NULL or conflicting manual value)
                w1 = conn.execute(
                    "INSERT INTO writing_submissions (practiced_date, task_type, prompt_text, essay_text, word_count, status, tr_score, cc_score, lr_score, gra_score) "
                    "VALUES ('2026-12-10', 'task2', 'P', 'E', 100, 'graded', 6, 6, 6, 7);"
                ).lastrowid
                assert conn.execute("SELECT band_overall FROM writing_submissions WHERE id = ?;", (w1,)).fetchone() == (6.0,)

                w2 = conn.execute(
                    "INSERT INTO writing_submissions (practiced_date, task_type, prompt_text, essay_text, word_count, status, band_overall, tr_score, cc_score, lr_score, gra_score) "
                    "VALUES ('2026-12-10', 'task2', 'P', 'E', 100, 'graded', 7.0, 6, 7, 7, 7);"
                ).lastrowid
                assert conn.execute("SELECT band_overall FROM writing_submissions WHERE id = ?;", (w2,)).fetchone() == (6.5,)

                # Updating a criterion recomputes band_overall; rejecting .5 on UPDATE; tampering band_overall is overwritten
                conn.execute("UPDATE writing_submissions SET tr_score = 7 WHERE id = ?;", (w1,))
                assert conn.execute("SELECT band_overall FROM writing_submissions WHERE id = ?;", (w1,)).fetchone() == (6.5,)
                with pytest.raises(sqlite3.IntegrityError):
                    conn.execute("UPDATE writing_submissions SET cc_score = 6.5 WHERE id = ?;", (w1,))
                conn.execute("UPDATE writing_submissions SET band_overall = 9.0 WHERE id = ?;", (w1,))
                assert conn.execute("SELECT band_overall FROM writing_submissions WHERE id = ?;", (w1,)).fetchone() == (6.5,)

                # Speaking triggers mirror writing triggers; NULL criteria keep manual band_overall
                s1 = conn.execute(
                    "INSERT INTO speaking_sessions (practiced_date, topic_title, status, band_overall, fc_score, lr_score, gra_score, p_score) "
                    "VALUES ('2026-12-10', 'Work', 'graded', 6.5, 6, 6, 6, 7);"
                ).lastrowid
                assert conn.execute("SELECT band_overall FROM speaking_sessions WHERE id = ?;", (s1,)).fetchone() == (6.0,)
                s_manual = conn.execute(
                    "INSERT INTO speaking_sessions (practiced_date, topic_title, status, band_overall) "
                    "VALUES ('2026-12-10', 'Legacy', 'graded', 6.5);"
                ).lastrowid
                assert conn.execute("SELECT band_overall FROM speaking_sessions WHERE id = ?;", (s_manual,)).fetchone() == (6.5,)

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

    def test_deleting_speaking_session_cascades_to_turns(self, tmp_path: Path) -> None:
        db_path = tmp_path / "ielts.db"
        init_db(db_path)
        with _open(db_path) as conn:
            sid, sample = _insert_sample_speaking_session(conn)
            conn.executemany(
                "INSERT INTO speaking_turns (session_id, part, turn_order, examiner_question, user_transcript, "
                "analysis_json) VALUES (?, ?, ?, ?, ?, ?);",
                [(
                    sid, t["part"], t["turn_order"], t["examiner_question"], t["user_transcript"],
                    json.dumps(t["analysis"], ensure_ascii=False),
                ) for t in sample["turns"]],
            )
            conn.commit()
            assert conn.execute("SELECT COUNT(*) FROM speaking_turns;").fetchone()[0] == 3
            conn.execute("DELETE FROM speaking_sessions WHERE id = ?;", (sid,))
            conn.commit()
            assert conn.execute("SELECT COUNT(*) FROM speaking_turns;").fetchone()[0] == 0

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
                "INSERT INTO writing_submissions (practiced_date, task_type, test_name, prompt_text, essay_text, word_count, status) "
                "VALUES ('2026-12-10', 'task2', 'C18 T1 W2', 'Prompt', 'Essay text.', 250, 'graded');"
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
                    "INSERT INTO review_drills (skill, log_id, payload_json) VALUES ('vocab', ?, '{}');",
                    (log_id,),
                ),
                (
                    "INSERT INTO review_drills (skill, log_id, writing_submission_id, payload_json) "
                    "VALUES ('listening', ?, ?, '{}');",
                    (log_id, writing_id),
                ),
                (
                    "INSERT INTO review_drills (skill, writing_submission_id, question_item_id, payload_json) "
                    "VALUES ('writing', ?, ?, '{}');",
                    (writing_id, qitem_id),
                ),
                (
                    "INSERT INTO review_drills (skill, speaking_session_id, log_id, payload_json) "
                    "VALUES ('speaking', ?, ?, '{}');",
                    (speaking_id, log_id),
                ),
                (
                    "INSERT INTO review_drills (skill, speaking_session_id, payload_json, review_status) "
                    "VALUES ('speaking', ?, '{}', 'graded');",
                    (speaking_id,),
                ),
            ]
            for sql, params in invalid_inserts:
                with pytest.raises(sqlite3.IntegrityError):
                    conn.execute(sql, params)

            d_log_only = conn.execute(
                "INSERT INTO review_drills (skill, log_id, sort_order, payload_json) "
                "VALUES ('listening', ?, 0, '{}');",
                (log_id,),
            ).lastrowid
            d_qitem = conn.execute(
                "INSERT INTO review_drills (skill, log_id, question_item_id, sort_order, payload_json, review_status) "
                "VALUES ('listening', ?, ?, 1, '{}', 'retry');",
                (log_id, qitem_id),
            ).lastrowid
            d_writing = conn.execute(
                "INSERT INTO review_drills (skill, writing_submission_id, sort_order, payload_json, review_status) "
                "VALUES ('writing', ?, 0, '{}', 'passed');",
                (writing_id,),
            ).lastrowid
            d_sess_only = conn.execute(
                "INSERT INTO review_drills (skill, speaking_session_id, sort_order, payload_json) "
                "VALUES ('speaking', ?, 0, '{}');",
                (speaking_id,),
            ).lastrowid
            d_turn = conn.execute(
                "INSERT INTO review_drills (skill, speaking_session_id, speaking_turn_id, sort_order, payload_json, "
                "review_status, user_audio_local_path, user_audio_duration_sec, user_transcript, agy_feedback) "
                "VALUES ('speaking', ?, ?, 1, '{}', 'submitted', 'attachments/audio/retell.m4a', 14.5, '', '');",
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
    def test_init_db_default_path_is_repo_relative_and_supports_env_override(self, tmp_path: Path) -> None:
        isolated_repo = tmp_path / "RenamedWorkbench"
        copied_script = isolated_repo / "scripts" / "init_db.py"
        copied_script.parent.mkdir(parents=True)
        copied_script.write_text(INIT_DB_SCRIPT.read_text(encoding="utf-8"), encoding="utf-8")

        clean_env = os.environ.copy()
        clean_env.pop("IELTS_DB_PATH", None)
        res_default = subprocess.run(
            [sys.executable, str(copied_script)],
            env=clean_env,
            cwd=str(tmp_path),
            capture_output=True,
            text=True,
            timeout=15,
        )
        expected_default_db = isolated_repo / "data" / "ielts.db"
        assert res_default.returncode == 0, res_default.stderr
        assert expected_default_db.is_file()
        assert str(expected_default_db.resolve()) in res_default.stdout

        custom = tmp_path / "override" / "custom.db"
        env_override = clean_env.copy()
        env_override["IELTS_DB_PATH"] = str(custom)
        res_env = subprocess.run(
            [sys.executable, str(INIT_DB_SCRIPT)],
            env=env_override,
            cwd=str(REPO_ROOT),
            capture_output=True,
            text=True,
            timeout=15,
        )
        assert res_env.returncode == 0, res_env.stderr
        assert custom.is_file()
        assert str(custom.resolve()) in res_env.stdout

        explicit_db = tmp_path / "cli_arg" / "explicit.db"
        res_cli = subprocess.run(
            [sys.executable, str(INIT_DB_SCRIPT), "--db", str(explicit_db)],
            env=env_override,
            cwd=str(REPO_ROOT),
            capture_output=True,
            text=True,
            timeout=15,
        )
        assert res_cli.returncode == 0, res_cli.stderr
        assert explicit_db.is_file()
        assert str(explicit_db.resolve()) in res_cli.stdout

    def test_build_app_script_uses_configurable_open_source_bundle_id(self) -> None:
        build_sh = (REPO_ROOT / "app" / "scripts" / "build_app.sh").read_text(encoding="utf-8")
        assert 'BUNDLE_ID="${BUNDLE_ID:-io.github.nanzhi84.IELTSWorkbench}"' in build_sh
        assert 'APP_NAME="IELTSWorkbench"' in build_sh

    @pytest.mark.requires_macos
    def test_swift_database_manager_resolve_database_path_precedence_and_fallback(self, tmp_path: Path) -> None:
        if not has_swift_module("IELTSData"):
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


@pytest.mark.requires_macos
class TestStage3CaptureIdempotency:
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
precondition(richContent?.dedupMatchKind == .canonicalKey || richContent?.dedupMatchKind == .objectiveContentFallback, "Expected canonicalKey or objectiveContentFallback, got \\(String(describing: richContent?.dedupMatchKind))")
let objId2Upgraded = try db.saveCaptureDraft(.objectiveTest(objAuthFull))
precondition(objId2Upgraded == objId2, "Partial-to-full upgrade failed to merge: \\(objId2Upgraded) vs \\(objId2)")
let upgradedLog = try db.fetchPracticeLogs(skill: .reading).first {{ $0.id == objId2 }}
precondition(upgradedLog?.captureFingerprint == "koolearn:reading:result:99002", "Expected fingerprint promotion to authoritative ID, got \\(String(describing: upgradedLog?.captureFingerprint))")

// Same answers under distinct resultId merges in-place (0 duplicate active rows); materially different retake archives old row and keeps 1 active row per slot!
let objSameAnsDiffId = CapturedObjectiveTestDraft(
    skill: .reading, testName: "剑18 Test 3 Passage 1", practicedDate: "2026-12-11",
    rawScore: 8, bandScore: nil, totalQuestions: 12, partBreakdown: ["p1": 8],
    items: makeItems(12, prefix: "r2"), captureFingerprint: "koolearn:reading:result:99003",
    sourceUrl: "https://example.test/ielts/report/99003"
)
let objIdSameMerged = try db.saveCaptureDraft(.objectiveTest(objSameAnsDiffId))
precondition(objIdSameMerged == objId2, "Same answers under distinct resultId must enrich in-place, got \\(objIdSameMerged) vs \\(objId2)")

let objGenuineRetake = CapturedObjectiveTestDraft(
    skill: .reading, testName: "剑18 Test 3 Passage 1", practicedDate: "2026-12-12",
    rawScore: 10, bandScore: nil, totalQuestions: 12, partBreakdown: ["p1": 10],
    items: makeItems(12, prefix: "r2_retake_diff"), captureFingerprint: "koolearn:reading:result:99004",
    sourceUrl: "https://example.test/ielts/report/99004"
)
let objId3 = try db.saveCaptureDraft(.objectiveTest(objGenuineRetake))
precondition(objId3 != objId2 && objId3 != objId1, "Genuine retake with materially different answers must archive prior row and insert new active row")
let activeReadingLogs = try db.fetchPracticeLogs(skill: .reading)
let allReadingLogs = try db.fetchPracticeLogs(skill: .reading, includeArchived: true)
precondition(activeReadingLogs.count == 2, "Expected strictly 2 active reading logs (T2P1 + T3P1), got \\(activeReadingLogs.count)")
precondition(allReadingLogs.count == 3 && allReadingLogs.first(where: {{ $0.id == objId2 }})?.attemptStatus == .archived, "Prior T3P1 attempt must be preserved as archived")

let blank1 = CapturedObjectiveTestDraft(
    skill: .listening, testName: "Custom Blank Shell A", practicedDate: "2026-12-11",
    rawScore: 0, bandScore: nil, totalQuestions: 5, partBreakdown: [:],
    items: (1...5).map {{ q in CapturedQuestionDraft(qNum: q, part: 1, questionType: "gap", questionText: "Blank \\(q)", userAnswer: "", correctAnswer: "", isCorrect: false) }},
    captureFingerprint: "koolearn:listening:hash:blank_a", sourceUrl: "https://example.test/ielts/listen/?id=1"
)
let blank2 = CapturedObjectiveTestDraft(
    skill: .listening, testName: "Custom Blank Shell B", practicedDate: "2026-12-11",
    rawScore: 0, bandScore: nil, totalQuestions: 5, partBreakdown: [:],
    items: (1...5).map {{ q in CapturedQuestionDraft(qNum: q, part: 1, questionType: "gap", questionText: "Blank \\(q)", userAnswer: "", correctAnswer: "", isCorrect: false) }},
    captureFingerprint: "koolearn:listening:hash:blank_b", sourceUrl: "https://example.test/ielts/listen/?id=2"
)
let bId1 = try db.saveCaptureDraft(.objectiveTest(blank1))
let bId2 = try db.saveCaptureDraft(.objectiveTest(blank2))
precondition(bId1 != bId2, "Empty unkeyed shells with distinct fingerprints and entity IDs must not content-merge")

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
    essayText: "A completely rewritten Task 2 retake essay examining municipal green infrastructure investment, biodiversity corridors, and public health benefits across metropolitan areas.",
    wordCount: 22, durationSec: 2100, captureFingerprint: "koolearn:writing:note:77002:task2",
    sourceUrl: "https://example.test/ielts/write/report/77002"
)
let wId3 = try db.saveCaptureDraft(.writing(wTask2Retake))
precondition(wId3 != wId2, "Genuine writing retake with distinct authoritative ID and essay must archive prior row and insert new active row")
let activeWritingCount = try db.fetchWritingSubmissions().count
let allWriting = try db.fetchWritingSubmissions(includeArchived: true)
precondition(activeWritingCount == 2, "Expected strictly 2 active writing submissions (Task 1 + Task 2), got \\(activeWritingCount)")
precondition(allWriting.count == 3 && allWriting.first(where: {{ $0.id == wId2 }})?.attemptStatus == .archived, "Prior Task 2 must be preserved as archived")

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

let sSameAudioDiffRec = CapturedSpeakingDraft(
    topicTitle: "剑18 Test 2 Part 1", partScope: "part1", practicedDate: "2026-12-11",
    questions: [CapturedSpeakingQuestionDraft(
        part: 1, turnOrder: 1, sourceQuestionKey: "c18_t2_p1_1", examinerQuestion: "Do you enjoy museums?",
        userAudioUrl: "https://cdn.example.test/audio/s88001.mp3?Expires=999&Signature=sigZ"
    )],
    captureFingerprint: "koolearn:speaking:record:88002", sourceUrl: "https://example.test/ielts/speak/record/88002"
)
let sIdMerged = try db.saveCaptureDraft(.speaking(sSameAudioDiffRec))
precondition(sIdMerged == sId1, "Identical speaking recording must merge in-place into active session")
let speakingCount = try db.fetchSpeakingSessions().count
precondition(speakingCount == 1, "Expected strictly 1 active speaking session for the same Part 1 slot, got \\(speakingCount)")
print("OK")
"""
        out = compile_and_run_swift(tmp_path, "four_layer_idempotency_probe", swift_code, modules=("IELTSData",))
        assert out.strip() == "OK", f"Four-layer capture idempotency probe failed:\n{out}"
