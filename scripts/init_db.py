#!/usr/bin/env python3
from __future__ import annotations

import argparse
from collections.abc import Iterator
from contextlib import contextmanager
from datetime import UTC, datetime
import json
import os
import sqlite3
import sys
from pathlib import Path

REPO_ROOT = Path(__file__).resolve().parent.parent
DEFAULT_DB_PATH = REPO_ROOT / "data" / "ielts.db"
SCHEMA_VERSION = "15.0"
USER_VERSION = 1500
MINIMUM_SUPPORTED_USER_VERSION = 1200

TABLE_SCHEMAS: dict[str, str] = {
    "settings": """(
        key   TEXT PRIMARY KEY,
        value TEXT NOT NULL
    )""",
    "writing_submissions": """(
        id                  INTEGER PRIMARY KEY AUTOINCREMENT,
        practiced_date      TEXT NOT NULL,
        task_type           TEXT NOT NULL CHECK (task_type IN ('task1','task2')),
        test_name           TEXT DEFAULT '',
        prompt_text         TEXT NOT NULL,
        image_paths_json    TEXT NOT NULL DEFAULT '[]',
        essay_text          TEXT NOT NULL,
        word_count          INTEGER NOT NULL,
        duration_sec        INTEGER DEFAULT 0,
        status              TEXT NOT NULL DEFAULT 'submitted' CHECK (status IN ('submitted','graded')),
        band_overall        REAL,
        tr_score            REAL,
        cc_score            REAL,
        lr_score            REAL,
        gra_score           REAL,
        review_json         TEXT NOT NULL DEFAULT '{}',
        capture_fingerprint TEXT NOT NULL DEFAULT '',
        source_url          TEXT NOT NULL DEFAULT '',
        canonical_test_key  TEXT NOT NULL DEFAULT '',
        canonical_unit_key  TEXT NOT NULL DEFAULT '',
        source_entity_id    TEXT NOT NULL DEFAULT '',
        attempt_status      TEXT NOT NULL DEFAULT 'active' CHECK (attempt_status IN ('active','archived'))
    )""",
    "speaking_sessions": """(
        id                  INTEGER PRIMARY KEY AUTOINCREMENT,
        practiced_date      TEXT NOT NULL,
        topic_title         TEXT NOT NULL,
        part_scope          TEXT NOT NULL DEFAULT '',
        status              TEXT NOT NULL DEFAULT 'graded' CHECK (status IN ('recorded','graded')),
        band_overall        REAL,
        fc_score            REAL,
        lr_score            REAL,
        gra_score           REAL,
        p_score             REAL,
        review_json         TEXT NOT NULL DEFAULT '{}',
        capture_fingerprint TEXT NOT NULL DEFAULT '',
        source_url          TEXT NOT NULL DEFAULT '',
        canonical_test_key  TEXT NOT NULL DEFAULT '',
        canonical_unit_key  TEXT NOT NULL DEFAULT '',
        source_entity_id    TEXT NOT NULL DEFAULT '',
        attempt_status      TEXT NOT NULL DEFAULT 'active' CHECK (attempt_status IN ('active','archived'))
    )""",
    "practice_logs": """(
        id                  INTEGER PRIMARY KEY AUTOINCREMENT,
        practiced_date      TEXT NOT NULL,
        skill               TEXT NOT NULL CHECK (skill IN ('listening','reading')),
        test_name           TEXT NOT NULL,
        raw_score           INTEGER,
        band_score          REAL,
        capture_fingerprint TEXT NOT NULL DEFAULT '',
        source_url          TEXT NOT NULL DEFAULT '',
        canonical_test_key  TEXT NOT NULL DEFAULT '',
        canonical_unit_key  TEXT NOT NULL DEFAULT '',
        source_entity_id    TEXT NOT NULL DEFAULT '',
        attempt_status      TEXT NOT NULL DEFAULT 'active' CHECK (attempt_status IN ('active','archived'))
    )""",
    "question_items": """(
        id                   INTEGER PRIMARY KEY AUTOINCREMENT,
        log_id               INTEGER NOT NULL REFERENCES practice_logs(id) ON DELETE CASCADE,
        q_num                INTEGER NOT NULL,
        part                 INTEGER NOT NULL,
        question_type        TEXT DEFAULT '',
        question_text        TEXT DEFAULT '',
        user_answer          TEXT DEFAULT '',
        correct_answer       TEXT NOT NULL,
        is_correct           INTEGER NOT NULL,
        is_guessed           INTEGER NOT NULL DEFAULT 0,
        auto_error_type      TEXT DEFAULT '',
        agy_error_type       TEXT DEFAULT '',
        agy_diagnosis        TEXT DEFAULT '',
        group_index          INTEGER,
        options_json         TEXT NOT NULL DEFAULT '[]',
        official_explanation TEXT NOT NULL DEFAULT '',
        evidence_anchor_json TEXT NOT NULL DEFAULT '{}'
    )""",
    "raw_captures": """(
        id           INTEGER PRIMARY KEY AUTOINCREMENT,
        source_url   TEXT NOT NULL,
        page_title   TEXT DEFAULT '',
        skill_hint   TEXT DEFAULT '',
        payload_json TEXT NOT NULL,
        status       TEXT NOT NULL DEFAULT 'pending' CHECK (status IN ('pending','parsed','failed')),
        created_at   TEXT NOT NULL DEFAULT (datetime('now', 'localtime'))
    )""",
    "speaking_turns": """(
        id                              INTEGER PRIMARY KEY AUTOINCREMENT,
        session_id                      INTEGER NOT NULL REFERENCES speaking_sessions(id) ON DELETE CASCADE,
        part                            INTEGER NOT NULL CHECK (part IN (1, 2, 3)),
        turn_order                      INTEGER NOT NULL,
        source_question_key             TEXT NOT NULL DEFAULT '',
        examiner_question               TEXT NOT NULL,
        question_audio_url              TEXT NOT NULL DEFAULT '',
        question_audio_local_path       TEXT NOT NULL DEFAULT '',
        question_audio_duration_sec     REAL,
        user_audio_url                  TEXT NOT NULL DEFAULT '',
        user_audio_local_path           TEXT NOT NULL DEFAULT '',
        user_audio_duration_sec         REAL,
        user_transcript                 TEXT NOT NULL DEFAULT '',
        analysis_json                   TEXT NOT NULL DEFAULT '{}',
        model_answer_text               TEXT NOT NULL DEFAULT '',
        model_answer_audio_local_path   TEXT NOT NULL DEFAULT '',
        model_answer_audio_duration_sec REAL
    )""",
    "study_clips": """(
        id               INTEGER PRIMARY KEY AUTOINCREMENT,
        selected_text    TEXT NOT NULL,
        context_sentence TEXT NOT NULL,
        highlight_start  INTEGER NOT NULL DEFAULT 0,
        highlight_end    INTEGER NOT NULL DEFAULT 0,
        note             TEXT NOT NULL DEFAULT '',
        meaning          TEXT NOT NULL DEFAULT '',
        priority         INTEGER NOT NULL DEFAULT 0 CHECK (priority IN (0, 1, 2, 3)),
        skill            TEXT NOT NULL DEFAULT 'reading' CHECK (skill IN ('listening','reading','writing','speaking')),
        source_test      TEXT NOT NULL DEFAULT '',
        source_url       TEXT NOT NULL DEFAULT '',
        is_mastered      INTEGER NOT NULL DEFAULT 0,
        mastered_at      TEXT,
        recall_streak    INTEGER NOT NULL DEFAULT 0,
        last_recalled_at TEXT,
        created_at       TEXT NOT NULL DEFAULT (datetime('now', 'localtime')),
        updated_at       TEXT NOT NULL DEFAULT (datetime('now', 'localtime'))
    )""",
    "practice_materials": """(
        id                   INTEGER PRIMARY KEY AUTOINCREMENT,
        log_id               INTEGER NOT NULL REFERENCES practice_logs(id) ON DELETE CASCADE,
        part                 INTEGER NOT NULL CHECK (part BETWEEN 1 AND 4),
        title                TEXT NOT NULL DEFAULT '',
        content_blocks_json  TEXT NOT NULL DEFAULT '[]',
        question_groups_json TEXT NOT NULL DEFAULT '[]',
        audio_url            TEXT NOT NULL DEFAULT '',
        audio_local_path     TEXT NOT NULL DEFAULT '',
        UNIQUE(log_id, part)
    )""",
    "review_drills": """(
        id                      INTEGER PRIMARY KEY AUTOINCREMENT,
        skill                   TEXT NOT NULL CHECK (skill IN ('listening','reading','writing','speaking')),
        log_id                  INTEGER REFERENCES practice_logs(id) ON DELETE CASCADE,
        question_item_id        INTEGER REFERENCES question_items(id) ON DELETE CASCADE,
        writing_submission_id   INTEGER REFERENCES writing_submissions(id) ON DELETE CASCADE,
        speaking_session_id     INTEGER REFERENCES speaking_sessions(id) ON DELETE CASCADE,
        speaking_turn_id        INTEGER REFERENCES speaking_turns(id) ON DELETE CASCADE,
        sort_order              INTEGER NOT NULL DEFAULT 0,
        payload_json            TEXT NOT NULL DEFAULT '{}',
        explanation             TEXT NOT NULL DEFAULT '',
        review_status           TEXT NOT NULL DEFAULT 'pending' CHECK (review_status IN ('pending','submitted','passed','retry')),
        user_audio_local_path   TEXT NOT NULL DEFAULT '',
        user_audio_duration_sec REAL,
        user_transcript         TEXT NOT NULL DEFAULT '',
        agy_feedback            TEXT NOT NULL DEFAULT '',
        CHECK (
            (skill IN ('listening','reading')
                AND log_id IS NOT NULL AND writing_submission_id IS NULL
                AND speaking_session_id IS NULL AND speaking_turn_id IS NULL)
            OR (skill = 'writing'
                AND writing_submission_id IS NOT NULL AND log_id IS NULL AND question_item_id IS NULL
                AND speaking_session_id IS NULL AND speaking_turn_id IS NULL)
            OR (skill = 'speaking'
                AND speaking_session_id IS NOT NULL AND log_id IS NULL AND question_item_id IS NULL
                AND writing_submission_id IS NULL)
        )
    )""",
    "obs_sessions": """(
        session_id     TEXT PRIMARY KEY,
        started_at     TEXT NOT NULL,
        ended_at       TEXT,
        app_version    TEXT,
        build_version  TEXT,
        git_sha        TEXT,
        os_version     TEXT,
        schema_version TEXT
    )""",
    "obs_ui_events": """(
        id          INTEGER PRIMARY KEY AUTOINCREMENT,
        session_id  TEXT NOT NULL,
        ts          TEXT NOT NULL,
        event_type  TEXT NOT NULL,
        entity_type TEXT,
        entity_id   TEXT,
        duration_ms INTEGER,
        meta_json   TEXT,
        source      TEXT NOT NULL DEFAULT 'native',
        surface     TEXT NOT NULL DEFAULT '',
        control_id  TEXT NOT NULL DEFAULT '',
        trace_id    TEXT
    )""",
    "obs_input_events": """(
        id            INTEGER PRIMARY KEY AUTOINCREMENT,
        session_id    TEXT NOT NULL,
        ts            TEXT NOT NULL,
        source        TEXT NOT NULL DEFAULT 'native',
        surface       TEXT NOT NULL DEFAULT '',
        field_name    TEXT NOT NULL DEFAULT '',
        action        TEXT NOT NULL DEFAULT 'submit',
        entity_type   TEXT NOT NULL DEFAULT '',
        entity_id     TEXT NOT NULL DEFAULT '',
        trigger       TEXT NOT NULL DEFAULT '',
        content_text  TEXT NOT NULL DEFAULT '',
        previous_text TEXT,
        content_hash  TEXT NOT NULL DEFAULT '',
        outcome       TEXT NOT NULL DEFAULT '',
        meta_json     TEXT
    )""",
    "obs_audio_play_spans": """(
        id               INTEGER PRIMARY KEY AUTOINCREMENT,
        session_id       TEXT NOT NULL,
        ts               TEXT NOT NULL,
        log_id           INTEGER NOT NULL,
        part_index       INTEGER NOT NULL,
        start_sec        REAL NOT NULL,
        end_sec          REAL NOT NULL,
        playback_rate    REAL NOT NULL DEFAULT 1.0,
        trigger          TEXT NOT NULL,
        skill            TEXT NOT NULL DEFAULT 'listening',
        entity_type      TEXT NOT NULL DEFAULT 'practice_log',
        entity_id        INTEGER NOT NULL DEFAULT 0,
        speaking_turn_id INTEGER,
        review_drill_id  INTEGER,
        bar_surface      TEXT NOT NULL DEFAULT '',
        track_kind       TEXT NOT NULL DEFAULT '',
        audio_take_id    INTEGER,
        audio_local_path TEXT NOT NULL DEFAULT '',
        play_session_id  TEXT NOT NULL DEFAULT '',
        track_duration_sec REAL,
        wall_listened_ms INTEGER,
        end_reason       TEXT NOT NULL DEFAULT '',
        coverage_ratio   REAL,
        coord_space      TEXT NOT NULL DEFAULT 'absolute'
    )""",
    "obs_audio_events": """(
        id                 INTEGER PRIMARY KEY AUTOINCREMENT,
        session_id         TEXT NOT NULL,
        ts                 TEXT NOT NULL,
        play_session_id    TEXT NOT NULL DEFAULT '',
        source             TEXT NOT NULL DEFAULT 'native',
        skill              TEXT NOT NULL DEFAULT '',
        bar_surface        TEXT NOT NULL DEFAULT '',
        entity_type        TEXT NOT NULL DEFAULT '',
        entity_id          INTEGER NOT NULL DEFAULT 0,
        speaking_turn_id   INTEGER,
        review_drill_id    INTEGER,
        track_kind         TEXT NOT NULL DEFAULT '',
        audio_take_id      INTEGER,
        audio_local_path   TEXT NOT NULL DEFAULT '',
        action             TEXT NOT NULL,
        from_sec           REAL,
        to_sec             REAL,
        delta_sec          REAL,
        track_duration_sec REAL,
        from_rate          REAL,
        to_rate            REAL,
        was_playing        INTEGER,
        trigger            TEXT NOT NULL DEFAULT '',
        end_reason         TEXT NOT NULL DEFAULT '',
        meta_json          TEXT
    )""",
    "speaking_audio_takes": """(
        id                    INTEGER PRIMARY KEY AUTOINCREMENT,
        created_at            TEXT NOT NULL,
        obs_session_id        TEXT NOT NULL DEFAULT '',
        speaking_session_id   INTEGER NOT NULL,
        speaking_turn_id      INTEGER NOT NULL,
        review_drill_id       INTEGER,
        source_kind           TEXT NOT NULL,
        take_index            INTEGER NOT NULL DEFAULT 1,
        run_id                TEXT NOT NULL DEFAULT '',
        is_active             INTEGER NOT NULL DEFAULT 1,
        superseded_by_take_id INTEGER,
        audio_local_path      TEXT NOT NULL,
        audio_url             TEXT NOT NULL DEFAULT '',
        audio_sha256          TEXT NOT NULL DEFAULT '',
        audio_bytes           INTEGER,
        duration_sec          REAL,
        sample_rate           INTEGER,
        channel_count         INTEGER,
        transcript            TEXT NOT NULL DEFAULT '',
        agy_feedback          TEXT NOT NULL DEFAULT '',
        review_status         TEXT NOT NULL DEFAULT ''
    )""",
    "obs_capture_runs": """(
        id                  INTEGER PRIMARY KEY AUTOINCREMENT,
        run_id              TEXT NOT NULL UNIQUE,
        session_id          TEXT NOT NULL,
        ts                  TEXT NOT NULL,
        source_url          TEXT NOT NULL,
        page_kind           TEXT NOT NULL,
        capture_fingerprint TEXT,
        outcome             TEXT NOT NULL,
        parse_ms            REAL NOT NULL DEFAULT 0,
        media_ms            REAL NOT NULL DEFAULT 0,
        db_ms               REAL NOT NULL DEFAULT 0,
        payload_bytes       INTEGER NOT NULL DEFAULT 0,
        error_code          TEXT,
        error_detail        TEXT,
        raw_capture_id      INTEGER,
        quality_json        TEXT,
        anomalies_json      TEXT,
        richness_before     INTEGER,
        richness_after      INTEGER,
        meta_json           TEXT,
        saved_log_id        INTEGER,
        target_table        TEXT,
        attempt_group_id    TEXT,
        parse_source        TEXT
    )""",
    "obs_perf_samples": """(
        id          INTEGER PRIMARY KEY AUTOINCREMENT,
        session_id  TEXT NOT NULL,
        ts          TEXT NOT NULL,
        sample_kind TEXT NOT NULL,
        metric_name TEXT NOT NULL,
        value       REAL NOT NULL,
        unit        TEXT NOT NULL,
        meta_json   TEXT
    )""",
}

INDEX_DEFINITIONS: tuple[tuple[str, str, bool], ...] = (
    ("idx_logs_skill_date", "practice_logs(skill, practiced_date DESC, id DESC)", False),
    ("idx_logs_date_id", "practice_logs(practiced_date DESC, id DESC)", False),
    ("idx_logs_capture_fingerprint", "practice_logs(capture_fingerprint)", False),
    ("idx_logs_status_skill_date", "practice_logs(attempt_status, skill, practiced_date DESC, id DESC)", False),
    ("idx_logs_active_canonical", "practice_logs(skill, canonical_test_key, canonical_unit_key) WHERE canonical_test_key != '' AND attempt_status = 'active'", True),
    ("idx_writing_capture_fingerprint", "writing_submissions(capture_fingerprint)", False),
    ("idx_writing_date_id", "writing_submissions(practiced_date DESC, id DESC)", False),
    ("idx_writing_status_task", "writing_submissions(status, task_type, band_overall, tr_score, cc_score, lr_score, gra_score)", False),
    ("idx_writing_status_active_date", "writing_submissions(attempt_status, practiced_date DESC, id DESC)", False),
    ("idx_writing_active_canonical", "writing_submissions(task_type, canonical_test_key, canonical_unit_key) WHERE canonical_test_key != '' AND attempt_status = 'active'", True),
    ("idx_speaking_date_id", "speaking_sessions(practiced_date DESC, id DESC)", False),
    ("idx_speaking_capture_fingerprint", "speaking_sessions(capture_fingerprint)", False),
    ("idx_speaking_status_date_id", "speaking_sessions(status, practiced_date DESC, id DESC)", False),
    ("idx_speaking_status_active_date", "speaking_sessions(attempt_status, practiced_date DESC, id DESC)", False),
    ("idx_speaking_active_canonical", "speaking_sessions(canonical_test_key, canonical_unit_key) WHERE canonical_test_key != '' AND attempt_status = 'active'", True),
    ("idx_sturns_session", "speaking_turns(session_id, part, turn_order)", False),
    ("idx_sturns_session_qkey_uniq", "speaking_turns(session_id, LOWER(source_question_key)) WHERE source_question_key != ''", True),
    ("idx_sturns_closed_loop_cover", "speaking_turns(session_id, part, (CASE WHEN TRIM(analysis_json) != '' AND TRIM(analysis_json) != '{}' THEN 1 ELSE 0 END))", False),
    ("idx_question_items_log_qnum", "question_items(log_id, q_num)", True),
    ("idx_qitems_log_part_qnum", "question_items(log_id, part, q_num, is_correct)", False),
    ("idx_qitems_wrong_or_guessed_cover", "question_items(log_id, is_correct, is_guessed, agy_error_type, auto_error_type, (CASE WHEN TRIM(agy_diagnosis) != '' OR (TRIM(evidence_anchor_json) != '' AND TRIM(evidence_anchor_json) != '{}') THEN 1 ELSE 0 END)) WHERE is_correct = 0 OR is_guessed = 1", False),
    ("idx_clips_mastered_date", "study_clips(is_mastered, created_at DESC, id DESC)", False),
    ("idx_clips_mastered_priority_date", "study_clips(is_mastered, priority DESC, created_at DESC, id DESC)", False),
    ("idx_clips_mastered_skill_source_date", "study_clips(is_mastered, skill, source_test, created_at DESC, id DESC)", False),
    ("idx_clips_skill_source_date", "study_clips(skill, source_test, created_at DESC, id DESC)", False),
    ("idx_clips_skill_source_loop_cover", "study_clips(skill, source_test, is_mastered, recall_streak, last_recalled_at, mastered_at, updated_at)", False),
    ("idx_clips_loop_summary_cover", "study_clips(is_mastered, recall_streak, last_recalled_at, mastered_at, updated_at)", False),
    ("idx_clips_norm_text_ctx", "study_clips(LOWER(TRIM(selected_text)), LOWER(TRIM(context_sentence)))", False),
    ("idx_clips_writing_norm_text", "study_clips(LOWER(TRIM(selected_text)), source_test) WHERE skill = 'writing' AND source_test != ''", False),
    ("idx_raw_captures_status_created", "raw_captures(status, created_at DESC, id DESC)", False),
    ("idx_raw_captures_parsed_unpruned", "raw_captures(status, created_at DESC, id DESC) WHERE status = 'parsed' AND payload_json != '{\"pruned\":true}'", False),
    ("idx_obs_sessions_started", "obs_sessions(started_at DESC)", False),
    ("idx_obs_ui_events_ts", "obs_ui_events(ts)", False),
    ("idx_obs_ui_events_session_ts", "obs_ui_events(session_id, ts)", False),
    ("idx_obs_ui_events_type_ts", "obs_ui_events(event_type, ts)", False),
    ("idx_obs_ui_events_trace_id", "obs_ui_events(trace_id) WHERE trace_id IS NOT NULL", False),
    ("idx_obs_ui_events_surface_ts", "obs_ui_events(surface, ts)", False),
    ("idx_obs_input_events_ts", "obs_input_events(ts)", False),
    ("idx_obs_input_events_session_ts", "obs_input_events(session_id, ts)", False),
    ("idx_obs_input_events_entity_ts", "obs_input_events(entity_type, entity_id, ts)", False),
    ("idx_obs_input_events_surface_ts", "obs_input_events(surface, ts)", False),
    ("idx_obs_audio_spans_log_part", "obs_audio_play_spans(log_id, part_index)", False),
    ("idx_obs_audio_spans_ts", "obs_audio_play_spans(ts)", False),
    ("idx_obs_audio_spans_session", "obs_audio_play_spans(session_id, ts)", False),
    ("idx_obs_audio_spans_skill_ts", "obs_audio_play_spans(skill, ts, log_id, part_index)", False),
    ("idx_obs_audio_events_ts", "obs_audio_events(ts)", False),
    ("idx_obs_audio_events_session_ts", "obs_audio_events(session_id, ts)", False),
    ("idx_obs_audio_events_entity_ts", "obs_audio_events(entity_type, entity_id, ts)", False),
    ("idx_speaking_audio_takes_turn", "speaking_audio_takes(speaking_turn_id, take_index)", False),
    ("idx_speaking_audio_takes_turn_active", "speaking_audio_takes(speaking_turn_id, source_kind, is_active, id DESC) WHERE review_drill_id IS NULL", False),
    ("idx_speaking_audio_takes_drill", "speaking_audio_takes(review_drill_id, take_index)", False),
    ("idx_speaking_audio_takes_drill_active", "speaking_audio_takes(review_drill_id, source_kind, is_active, id DESC) WHERE review_drill_id IS NOT NULL", False),
    ("idx_speaking_audio_takes_session", "speaking_audio_takes(speaking_session_id, created_at)", False),
    ("idx_obs_capture_runs_ts", "obs_capture_runs(ts)", False),
    ("idx_obs_capture_runs_outcome_ts", "obs_capture_runs(outcome, ts)", False),
    ("idx_obs_capture_runs_fingerprint", "obs_capture_runs(capture_fingerprint)", False),
    ("idx_obs_capture_runs_raw_capture", "obs_capture_runs(raw_capture_id) WHERE raw_capture_id IS NOT NULL", False),
    ("idx_obs_capture_runs_session", "obs_capture_runs(session_id, ts)", False),
    ("idx_obs_capture_runs_group", "obs_capture_runs(attempt_group_id) WHERE attempt_group_id IS NOT NULL", False),
    ("idx_obs_capture_runs_trace_id", "obs_capture_runs(json_extract(meta_json, '$.trace_id'), ts, id) WHERE json_valid(meta_json) AND json_extract(meta_json, '$.trace_id') IS NOT NULL", False),
    ("idx_obs_perf_samples_kind_metric_ts", "obs_perf_samples(sample_kind, metric_name, ts)", False),
    ("idx_obs_perf_samples_ts", "obs_perf_samples(ts)", False),
    ("idx_obs_perf_samples_trace_id", "obs_perf_samples(json_extract(meta_json, '$.trace_id'), ts, id) WHERE json_valid(meta_json) AND json_extract(meta_json, '$.trace_id') IS NOT NULL", False),
    ("idx_review_drills_log", "review_drills(log_id, sort_order, id) WHERE log_id IS NOT NULL", False),
    ("idx_review_drills_writing_cover", "review_drills(writing_submission_id, sort_order, id, review_status) WHERE writing_submission_id IS NOT NULL", False),
    ("idx_review_drills_speaking_cover", "review_drills(speaking_session_id, sort_order, id, review_status) WHERE speaking_session_id IS NOT NULL", False),
    ("idx_review_drills_qitem", "review_drills(question_item_id) WHERE question_item_id IS NOT NULL", False),
    ("idx_review_drills_sturn", "review_drills(speaking_turn_id) WHERE speaking_turn_id IS NOT NULL", False),
    ("idx_review_drills_counts_cover", "review_drills(skill, log_id, writing_submission_id, speaking_session_id, review_status)", False),
)

def _build_subjective_score_triggers() -> tuple[tuple[str, str], ...]:
    specs = (
        ("writing_submissions", "writing", ("tr_score", "cc_score", "lr_score", "gra_score")),
        ("speaking_sessions", "speaking", ("fc_score", "lr_score", "gra_score", "p_score")),
    )
    out: list[tuple[str, str]] = []
    for table, prefix, cols in specs:
        invalid = " OR ".join(
            f"(NEW.{c} IS NOT NULL AND (typeof(NEW.{c}) NOT IN ('integer','real') "
            f"OR NEW.{c} < 0 OR NEW.{c} > 9 OR NEW.{c} != CAST(NEW.{c} AS INTEGER)))"
            for c in cols
        )
        all_present = " AND ".join(f"NEW.{c} IS NOT NULL" for c in cols)
        col_list = ", ".join(cols)
        derived = f"((({' + '.join(f'CAST(NEW.{c} AS INTEGER)' for c in cols)}) / 2) * 0.5)"
        out.extend([
            (
                f"trg_{prefix}_criteria_int_ins",
                f"CREATE TRIGGER IF NOT EXISTS trg_{prefix}_criteria_int_ins "
                f"BEFORE INSERT ON {table} WHEN {invalid} "
                f"BEGIN SELECT RAISE(ABORT, '{prefix} criterion scores must be integers in 0..9'); END;",
            ),
            (
                f"trg_{prefix}_criteria_int_upd",
                f"CREATE TRIGGER IF NOT EXISTS trg_{prefix}_criteria_int_upd "
                f"BEFORE UPDATE OF {col_list} ON {table} WHEN {invalid} "
                f"BEGIN SELECT RAISE(ABORT, '{prefix} criterion scores must be integers in 0..9'); END;",
            ),
            (
                f"trg_{prefix}_derive_band_ins",
                f"CREATE TRIGGER IF NOT EXISTS trg_{prefix}_derive_band_ins "
                f"AFTER INSERT ON {table} WHEN {all_present} AND NEW.band_overall IS NOT {derived} "
                f"BEGIN UPDATE {table} SET band_overall = {derived} WHERE id = NEW.id; END;",
            ),
            (
                f"trg_{prefix}_derive_band_upd",
                f"CREATE TRIGGER IF NOT EXISTS trg_{prefix}_derive_band_upd "
                f"AFTER UPDATE OF band_overall, {col_list} ON {table} "
                f"WHEN {all_present} AND NEW.band_overall IS NOT {derived} "
                f"BEGIN UPDATE {table} SET band_overall = {derived} WHERE id = NEW.id; END;",
            ),
        ])
    return tuple(out)


TRIGGER_DEFINITIONS: tuple[tuple[str, str], ...] = _build_subjective_score_triggers()

DEFAULT_SETTINGS: tuple[tuple[str, str], ...] = (
    ("schema_version", SCHEMA_VERSION),
    ("return_date", "2027-03-01"),
    ("stage1_overall", "6.5"),
    ("stage1_min", "6.0"),
    ("stage2_overall", "7.0"),
    ("stage2_min", "6.5"),
    ("active_stage", "1"),
)


@contextmanager
def _immediate_tx(conn: sqlite3.Connection) -> Iterator[None]:
    conn.execute("BEGIN IMMEDIATE;")
    try:
        yield
        conn.execute("COMMIT;")
    except Exception:
        if conn.in_transaction:
            conn.execute("ROLLBACK;")
        raise


def resolve_db_path() -> Path:
    override = os.environ.get("IELTS_DB_PATH", "").strip()
    return Path(override).expanduser() if override else DEFAULT_DB_PATH


V13_MIGRATION_COLUMNS: tuple[tuple[str, str], ...] = (
    ("canonical_test_key", "TEXT NOT NULL DEFAULT ''"),
    ("canonical_unit_key", "TEXT NOT NULL DEFAULT ''"),
    ("source_entity_id", "TEXT NOT NULL DEFAULT ''"),
    ("attempt_status", "TEXT NOT NULL DEFAULT 'active' CHECK (attempt_status IN ('active','archived'))"),
)

V14_UI_EVENT_COLUMNS: tuple[tuple[str, str], ...] = (
    ("source", "TEXT NOT NULL DEFAULT 'native'"),
    ("surface", "TEXT NOT NULL DEFAULT ''"),
    ("control_id", "TEXT NOT NULL DEFAULT ''"),
    ("trace_id", "TEXT"),
)

V14_AUDIO_SPAN_COLUMNS: tuple[tuple[str, str], ...] = (
    ("skill", "TEXT NOT NULL DEFAULT 'listening'"),
    ("entity_type", "TEXT NOT NULL DEFAULT 'practice_log'"),
    ("entity_id", "INTEGER NOT NULL DEFAULT 0"),
    ("speaking_turn_id", "INTEGER"),
    ("review_drill_id", "INTEGER"),
    ("bar_surface", "TEXT NOT NULL DEFAULT ''"),
    ("track_kind", "TEXT NOT NULL DEFAULT ''"),
    ("audio_take_id", "INTEGER"),
    ("audio_local_path", "TEXT NOT NULL DEFAULT ''"),
    ("play_session_id", "TEXT NOT NULL DEFAULT ''"),
    ("track_duration_sec", "REAL"),
    ("wall_listened_ms", "INTEGER"),
    ("end_reason", "TEXT NOT NULL DEFAULT ''"),
    ("coverage_ratio", "REAL"),
)


def _create_pre_migration_backup(conn: sqlite3.Connection, target: Path, target_version: int) -> Path:
    backup_dir = target.parent / "backups"
    backup_dir.mkdir(parents=True, exist_ok=True)
    ts = datetime.now(UTC).strftime("%Y%m%dT%H%M%S%fZ")
    backup_path = backup_dir / f"pre-v{target_version}-{ts}.db"
    tmp_path = backup_dir / f".{backup_path.name}.{os.getpid()}.tmp"
    dst = sqlite3.connect(str(tmp_path), timeout=5.0, isolation_level=None)
    try:
        conn.backup(dst)
        dst.execute("PRAGMA journal_mode = DELETE;")
    finally:
        dst.close()
    for suffix in ("-wal", "-shm"):
        sidecar = Path(str(tmp_path) + suffix)
        if sidecar.exists():
            sidecar.unlink()
    tmp_path.replace(backup_path)
    return backup_path


def _merge_duplicate_speaking_turns(conn: sqlite3.Connection) -> None:
    rows = conn.execute(
        """
        SELECT id, session_id, LOWER(source_question_key), examiner_question,
               question_audio_url, question_audio_local_path, question_audio_duration_sec,
               user_audio_url, user_audio_local_path, user_audio_duration_sec,
               user_transcript, analysis_json, model_answer_text,
               model_answer_audio_local_path, model_answer_audio_duration_sec
        FROM speaking_turns
        WHERE source_question_key != '';
        """
    ).fetchall()
    groups: dict[tuple[int, str], list[tuple]] = {}
    for row in rows:
        groups.setdefault((int(row[1]), str(row[2])), []).append(row)

    for (session_id, qkey), group in groups.items():
        if len(group) <= 1:
            continue

        def _rank(r: tuple) -> tuple[int, int, int, int]:
            analysis = (r[11] or "").strip()
            has_analysis = 1 if (analysis and analysis != "{}") else 0
            has_transcript = 1 if (r[10] or "").strip() else 0
            has_local_audio = 1 if (r[8] or "").strip() else 0
            return (has_analysis, has_transcript, has_local_audio, int(r[0]))

        ordered = sorted(group, key=_rank, reverse=True)
        keeper = list(ordered[0])
        keeper_id = int(keeper[0])
        for dup in ordered[1:]:
            dup_id = int(dup[0])
            keeper_tr = (keeper[10] or "").strip()
            dup_tr = (dup[10] or "").strip()
            if keeper_tr and dup_tr and keeper_tr != dup_tr:
                print(
                    f"[init_db] WARNING: differing non-empty user_transcript during speaking_turns merge "
                    f"(session_id={session_id}, key={qkey!r}, keeper_id={keeper_id}, dup_id={dup_id})",
                    file=sys.stderr,
                )
            for idx in (3, 4, 5, 7, 8, 10, 12, 13):
                if not (keeper[idx] or "").strip() and (dup[idx] or "").strip():
                    keeper[idx] = dup[idx]
            keeper_analysis = (keeper[11] or "").strip()
            dup_analysis = (dup[11] or "").strip()
            if (not keeper_analysis or keeper_analysis == "{}") and dup_analysis and dup_analysis != "{}":
                keeper[11] = dup[11]
            for idx in (6, 9, 14):
                if keeper[idx] is None and dup[idx] is not None:
                    keeper[idx] = dup[idx]
            conn.execute("UPDATE review_drills SET speaking_turn_id = ? WHERE speaking_turn_id = ?;", (keeper_id, dup_id))
            conn.execute("DELETE FROM speaking_turns WHERE id = ?;", (dup_id,))

        conn.execute(
            """
            UPDATE speaking_turns
            SET examiner_question = ?, question_audio_url = ?, question_audio_local_path = ?,
                question_audio_duration_sec = ?, user_audio_url = ?, user_audio_local_path = ?,
                user_audio_duration_sec = ?, user_transcript = ?, analysis_json = ?,
                model_answer_text = ?, model_answer_audio_local_path = ?, model_answer_audio_duration_sec = ?
            WHERE id = ?;
            """,
            (
                keeper[3], keeper[4], keeper[5], keeper[6], keeper[7], keeper[8],
                keeper[9], keeper[10], keeper[11], keeper[12], keeper[13], keeper[14],
                keeper_id,
            ),
        )


def _apply_v12_to_v13_column_upgrades(conn: sqlite3.Connection) -> bool:
    added_any = False
    for table in ("practice_logs", "writing_submissions", "speaking_sessions"):
        existing_cols = {row[1].lower() for row in conn.execute(f"PRAGMA table_info({table});").fetchall()}
        if not existing_cols:
            continue
        for col_name, col_def in V13_MIGRATION_COLUMNS:
            if col_name not in existing_cols:
                conn.execute(f"ALTER TABLE {table} ADD COLUMN {col_name} {col_def};")
                added_any = True
    return added_any


def _apply_v14_upgrades_and_backfills(conn: sqlite3.Connection, tx_uv: int) -> None:
    added_any = False
    for table, cols in (
        ("obs_ui_events", V14_UI_EVENT_COLUMNS),
        ("obs_audio_play_spans", V14_AUDIO_SPAN_COLUMNS),
    ):
        existing_cols = {row[1].lower() for row in conn.execute(f"PRAGMA table_info({table});").fetchall()}
        if not existing_cols:
            continue
        for col_name, col_def in cols:
            if col_name not in existing_cols:
                conn.execute(f"ALTER TABLE {table} ADD COLUMN {col_name} {col_def};")
                added_any = True

    if tx_uv >= 1400 and not added_any:
        return

    conn.execute(
        """
        UPDATE obs_audio_play_spans
        SET skill = 'speaking', entity_type = 'speaking_session', entity_id = log_id
        WHERE trigger LIKE 'speaking:%'
          AND (skill != 'speaking' OR entity_type != 'speaking_session' OR entity_id = 0);
        """
    )
    conn.execute(
        """
        UPDATE obs_audio_play_spans
        SET skill = 'listening', entity_type = 'practice_log', entity_id = log_id
        WHERE trigger NOT LIKE 'speaking:%' AND entity_id = 0 AND entity_type IN ('', 'practice_log');
        """
    )

    trace_rows = conn.execute(
        """
        SELECT id, meta_json FROM obs_ui_events
        WHERE trace_id IS NULL AND meta_json IS NOT NULL AND INSTR(meta_json, '"trace_id"') > 0;
        """
    ).fetchall()
    trace_updates: list[tuple[str, int]] = []
    for row_id, raw_meta in trace_rows:
        try:
            obj = json.loads(raw_meta)
        except Exception:
            continue
        if isinstance(obj, dict):
            tid = obj.get("trace_id")
            if isinstance(tid, str) and tid.strip():
                trace_updates.append((tid.strip(), int(row_id)))
    if trace_updates:
        conn.executemany("UPDATE obs_ui_events SET trace_id = ? WHERE id = ?;", trace_updates)

    conn.execute(
        """
        INSERT INTO speaking_audio_takes (
            created_at, obs_session_id, speaking_session_id, speaking_turn_id, review_drill_id,
            source_kind, take_index, run_id, is_active, superseded_by_take_id,
            audio_local_path, audio_url, audio_sha256, audio_bytes, duration_sec,
            sample_rate, channel_count, transcript, agy_feedback, review_status
        )
        SELECT datetime('now', 'localtime'), '', st.session_id, st.id, NULL,
               'koolearn_capture', 1, '', 1, NULL,
               TRIM(st.user_audio_local_path), st.user_audio_url, '', NULL, st.user_audio_duration_sec,
               NULL, NULL, st.user_transcript, '', ''
        FROM speaking_turns st
        WHERE TRIM(st.user_audio_local_path) != ''
          AND NOT EXISTS (
              SELECT 1 FROM speaking_audio_takes sat
              WHERE sat.speaking_turn_id = st.id
                AND sat.review_drill_id IS NULL
                AND sat.source_kind = 'koolearn_capture'
                AND sat.audio_local_path = TRIM(st.user_audio_local_path)
          );
        """
    )
    conn.execute(
        """
        INSERT INTO speaking_audio_takes (
            created_at, obs_session_id, speaking_session_id, speaking_turn_id, review_drill_id,
            source_kind, take_index, run_id, is_active, superseded_by_take_id,
            audio_local_path, audio_url, audio_sha256, audio_bytes, duration_sec,
            sample_rate, channel_count, transcript, agy_feedback, review_status
        )
        SELECT datetime('now', 'localtime'), '', rd.speaking_session_id, rd.speaking_turn_id, rd.id,
               'drill_submitted', 1, '', 1, NULL,
               TRIM(rd.user_audio_local_path), '', '', NULL, rd.user_audio_duration_sec,
               NULL, NULL, rd.user_transcript, rd.agy_feedback, rd.review_status
        FROM review_drills rd
        WHERE rd.skill = 'speaking'
          AND rd.speaking_session_id IS NOT NULL
          AND rd.speaking_turn_id IS NOT NULL
          AND TRIM(rd.user_audio_local_path) != ''
          AND NOT EXISTS (
              SELECT 1 FROM speaking_audio_takes sat
              WHERE sat.review_drill_id = rd.id
                AND sat.source_kind = 'drill_submitted'
                AND sat.audio_local_path = TRIM(rd.user_audio_local_path)
          );
        """
    )


def _apply_v15_upgrades_and_backfills(conn: sqlite3.Connection, tx_uv: int) -> None:
    existing_cols = {row[1].lower() for row in conn.execute("PRAGMA table_info(obs_audio_play_spans);").fetchall()}
    if not existing_cols:
        return
    added_coord_space = False
    if "coord_space" not in existing_cols:
        conn.execute("ALTER TABLE obs_audio_play_spans ADD COLUMN coord_space TEXT NOT NULL DEFAULT 'absolute';")
        added_coord_space = True

    if tx_uv >= 1500 and not added_coord_space:
        return

    if added_coord_space:
        conn.execute(
            """
            UPDATE obs_audio_play_spans
            SET coord_space = 'slice_relative'
            WHERE track_kind = 'listening_slice'
               OR (skill = 'listening' AND (entity_type = 'review_drill' OR bar_surface = 'listening_cloze_bar'));
            """
        )


def init_db(db_path: Path | None = None) -> Path:
    target = db_path if db_path is not None else resolve_db_path()
    target.parent.mkdir(parents=True, exist_ok=True)

    conn = sqlite3.connect(str(target), timeout=5.0, isolation_level=None)
    try:
        conn.execute("PRAGMA busy_timeout = 5000;")
        uv = int(conn.execute("PRAGMA user_version;").fetchone()[0])
        if uv > USER_VERSION:
            raise RuntimeError(
                f"Unsupported future schema version user_version={uv} (supported: {USER_VERSION}) at {target}"
            )
        if 0 < uv < MINIMUM_SUPPORTED_USER_VERSION:
            raise RuntimeError(
                f"Unsupported legacy schema version user_version={uv} (minimum supported: {MINIMUM_SUPPORTED_USER_VERSION}) at {target}"
            )

        page_count = int(conn.execute("PRAGMA page_count;").fetchone()[0])
        if uv == 0 and page_count == 0:
            try:
                conn.execute("PRAGMA auto_vacuum = INCREMENTAL;")
            except sqlite3.OperationalError:
                pass

        for pragma in (
            "PRAGMA journal_mode = WAL;",
            "PRAGMA synchronous = NORMAL;",
            "PRAGMA foreign_keys = ON;",
            "PRAGMA cache_size = -16000;",
            "PRAGMA temp_store = MEMORY;",
            "PRAGMA mmap_size = 67108864;",
        ):
            conn.execute(pragma)

        if 0 < uv < USER_VERSION:
            _create_pre_migration_backup(conn, target, USER_VERSION)

        with _immediate_tx(conn):
            tx_uv = int(conn.execute("PRAGMA user_version;").fetchone()[0])
            if tx_uv > USER_VERSION:
                raise RuntimeError(
                    f"Unsupported future schema version user_version={tx_uv} (supported: {USER_VERSION}) at {target}"
                )
            if 0 < tx_uv < MINIMUM_SUPPORTED_USER_VERSION:
                raise RuntimeError(
                    f"Unsupported legacy schema version user_version={tx_uv} (minimum supported: {MINIMUM_SUPPORTED_USER_VERSION}) at {target}"
                )
            for table, schema_body in TABLE_SCHEMAS.items():
                conn.execute(f"CREATE TABLE IF NOT EXISTS {table} {schema_body};")
            added_cols = _apply_v12_to_v13_column_upgrades(conn)
            if (0 < tx_uv < 1300) or added_cols:
                _merge_duplicate_speaking_turns(conn)
                conn.execute("UPDATE study_clips SET source_test = TRIM(source_test) WHERE source_test != TRIM(source_test);")
            _apply_v14_upgrades_and_backfills(conn, tx_uv)
            _apply_v15_upgrades_and_backfills(conn, tx_uv)
            conn.execute("DROP INDEX IF EXISTS idx_sturns_session_qkey;")
            conn.execute("DROP INDEX IF EXISTS idx_review_drills_writing;")
            conn.execute("DROP INDEX IF EXISTS idx_review_drills_speaking;")
            conn.execute("DROP INDEX IF EXISTS idx_clips_skill_source;")
            for name, on_clause, unique in INDEX_DEFINITIONS:
                conn.execute(f"CREATE {'UNIQUE ' if unique else ''}INDEX IF NOT EXISTS {name} ON {on_clause};")
            for _, trigger_sql in TRIGGER_DEFINITIONS:
                conn.execute(trigger_sql)
            conn.executemany("INSERT OR IGNORE INTO settings (key, value) VALUES (?, ?);", DEFAULT_SETTINGS)
            conn.execute(
                """
                INSERT INTO settings (key, value)
                VALUES ('schema_version', ?)
                ON CONFLICT(key) DO UPDATE SET value = excluded.value;
                """,
                (SCHEMA_VERSION,),
            )
            conn.execute(f"PRAGMA user_version = {USER_VERSION};")

        conn.execute("PRAGMA foreign_keys = ON;")
    finally:
        conn.close()

    return target


def build_arg_parser() -> argparse.ArgumentParser:
    parser = argparse.ArgumentParser(
        description="Initialize or migrate the IELTS Workbench SQLite database.",
    )
    parser.add_argument(
        "--db",
        type=str,
        default=None,
        help="Path to SQLite database file (defaults to IELTS_DB_PATH env var, or data/ielts.db).",
    )
    return parser


def main(argv: list[str] | None = None) -> int:
    parser = build_arg_parser()
    args = parser.parse_args(argv)
    target: Path | None = None
    if args.db is not None:
        raw_db = args.db.strip()
        if not raw_db:
            parser.error("--db path must not be empty")
        target = Path(raw_db).expanduser()
    print(f"Initialized IELTS Workbench SQLite database at {init_db(target)}")
    return 0


if __name__ == "__main__":
    sys.exit(main())
