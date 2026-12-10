#!/usr/bin/env python3
"""Authoritative SQLite schema definition and idempotent initializer for IELTS Workbench."""

from __future__ import annotations

import os
import sqlite3
import sys
from pathlib import Path

REPO_ROOT = Path(__file__).resolve().parent.parent
DEFAULT_DB_PATH = REPO_ROOT / "data" / "ielts.db"

SCHEMA_SQL = """
CREATE TABLE IF NOT EXISTS settings (
    key         TEXT PRIMARY KEY,
    value       TEXT NOT NULL,
    updated_at  TEXT NOT NULL DEFAULT (datetime('now', 'localtime'))
);

CREATE TABLE IF NOT EXISTS writing_submissions (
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
    review_json          TEXT NOT NULL DEFAULT '{}',
    created_at           TEXT NOT NULL DEFAULT (datetime('now', 'localtime')),
    graded_at            TEXT,
    capture_fingerprint  TEXT NOT NULL DEFAULT '',
    source_url           TEXT NOT NULL DEFAULT ''
);

CREATE TABLE IF NOT EXISTS speaking_sessions (
    id                  INTEGER PRIMARY KEY AUTOINCREMENT,
    practiced_date      TEXT NOT NULL,
    topic_title         TEXT NOT NULL,
    part_scope          TEXT NOT NULL DEFAULT '',
    duration_min        INTEGER DEFAULT 0,
    status              TEXT NOT NULL DEFAULT 'graded' CHECK (status IN ('recorded','graded')),
    band_overall        REAL,
    fc_score            REAL,
    lr_score            REAL,
    gra_score           REAL,
    p_score             REAL,
    summary_md          TEXT DEFAULT '',
    review_json         TEXT NOT NULL DEFAULT '{}',
    source_site         TEXT NOT NULL DEFAULT 'agy_voice',
    capture_fingerprint TEXT NOT NULL DEFAULT '',
    source_url          TEXT NOT NULL DEFAULT '',
    graded_at           TEXT,
    created_at          TEXT NOT NULL DEFAULT (datetime('now', 'localtime')),
    updated_at          TEXT NOT NULL DEFAULT (datetime('now', 'localtime'))
);

CREATE TABLE IF NOT EXISTS practice_logs (
    id                    INTEGER PRIMARY KEY AUTOINCREMENT,
    practiced_date        TEXT NOT NULL,
    skill                 TEXT NOT NULL CHECK (skill IN ('listening','reading','writing','speaking')),
    source_site           TEXT NOT NULL DEFAULT 'koolearn',
    test_name             TEXT NOT NULL,
    duration_min          INTEGER,
    raw_score             INTEGER,
    band_score            REAL,
    total_questions       INTEGER NOT NULL DEFAULT 0,
    part_breakdown_json   TEXT DEFAULT '{}',
    criteria_json         TEXT DEFAULT '{}',
    notes                 TEXT DEFAULT '',
    writing_submission_id INTEGER REFERENCES writing_submissions(id) ON DELETE SET NULL,
    speaking_session_id   INTEGER REFERENCES speaking_sessions(id) ON DELETE SET NULL,
    created_at            TEXT NOT NULL DEFAULT (datetime('now', 'localtime')),
    capture_fingerprint   TEXT NOT NULL DEFAULT '',
    source_url            TEXT NOT NULL DEFAULT ''
);

CREATE TABLE IF NOT EXISTS question_items (
    id                  INTEGER PRIMARY KEY AUTOINCREMENT,
    log_id              INTEGER NOT NULL REFERENCES practice_logs(id) ON DELETE CASCADE,
    q_num               INTEGER NOT NULL,
    part                INTEGER NOT NULL,
    question_type       TEXT DEFAULT '',
    question_text       TEXT DEFAULT '',
    user_answer         TEXT DEFAULT '',
    correct_answer      TEXT NOT NULL,
    is_correct          INTEGER NOT NULL,
    is_guessed          INTEGER NOT NULL DEFAULT 0,
    transcript_excerpt  TEXT DEFAULT '',
    auto_error_type     TEXT DEFAULT '',
    agy_error_type      TEXT DEFAULT '',
    agy_diagnosis       TEXT DEFAULT '',
    group_index         INTEGER,
    options_json        TEXT NOT NULL DEFAULT '[]',
    official_explanation TEXT NOT NULL DEFAULT '',
    evidence_anchor_json TEXT NOT NULL DEFAULT '{}',
    created_at          TEXT NOT NULL DEFAULT (datetime('now', 'localtime'))
);

CREATE TABLE IF NOT EXISTS raw_captures (
    id            INTEGER PRIMARY KEY AUTOINCREMENT,
    source_url    TEXT NOT NULL,
    page_title    TEXT DEFAULT '',
    skill_hint    TEXT DEFAULT '',
    payload_json  TEXT NOT NULL,
    status        TEXT NOT NULL DEFAULT 'pending' CHECK (status IN ('pending','parsed','failed')),
    linked_log_id INTEGER REFERENCES practice_logs(id) ON DELETE SET NULL,
    created_at    TEXT NOT NULL DEFAULT (datetime('now', 'localtime'))
);

CREATE TABLE IF NOT EXISTS speaking_turns (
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
    turn_feedback                   TEXT DEFAULT '',
    analysis_json                   TEXT NOT NULL DEFAULT '{}',
    model_answer_text               TEXT NOT NULL DEFAULT '',
    model_answer_audio_local_path   TEXT NOT NULL DEFAULT '',
    model_answer_audio_duration_sec REAL,
    recorded_at                     TEXT,
    created_at                      TEXT NOT NULL DEFAULT (datetime('now', 'localtime')),
    updated_at                      TEXT NOT NULL DEFAULT ''
);
CREATE INDEX IF NOT EXISTS idx_sturns_session ON speaking_turns(session_id, part, turn_order);

CREATE TABLE IF NOT EXISTS plans (
    id                    INTEGER PRIMARY KEY AUTOINCREMENT,
    is_active             INTEGER NOT NULL DEFAULT 1,
    speaking_focus_json   TEXT NOT NULL DEFAULT '{}',
    created_at            TEXT NOT NULL DEFAULT (datetime('now', 'localtime'))
);

CREATE TABLE IF NOT EXISTS plan_tasks (
    id           INTEGER PRIMARY KEY AUTOINCREMENT,
    plan_id      INTEGER NOT NULL REFERENCES plans(id) ON DELETE CASCADE,
    sort_order   INTEGER NOT NULL DEFAULT 0,
    skill        TEXT NOT NULL,
    title        TEXT NOT NULL,
    target_path  TEXT DEFAULT '',
    is_done      INTEGER NOT NULL DEFAULT 0,
    done_at      TEXT
);

CREATE TABLE IF NOT EXISTS study_clips (
    id                INTEGER PRIMARY KEY AUTOINCREMENT,
    selected_text     TEXT NOT NULL,
    context_sentence  TEXT NOT NULL,
    highlight_start   INTEGER NOT NULL DEFAULT 0,
    highlight_end     INTEGER NOT NULL DEFAULT 0,
    note              TEXT NOT NULL DEFAULT '',
    meaning           TEXT NOT NULL DEFAULT '',
    priority          INTEGER NOT NULL DEFAULT 0 CHECK (priority IN (0, 1, 2, 3)),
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
CREATE INDEX IF NOT EXISTS idx_clips_mastered_date ON study_clips(is_mastered, created_at DESC, id DESC);

CREATE TABLE IF NOT EXISTS practice_materials (
    id                    INTEGER PRIMARY KEY AUTOINCREMENT,
    log_id                INTEGER NOT NULL REFERENCES practice_logs(id) ON DELETE CASCADE,
    part                  INTEGER NOT NULL CHECK (part BETWEEN 1 AND 4),
    title                 TEXT NOT NULL DEFAULT '',
    subtitle              TEXT NOT NULL DEFAULT '',
    content_blocks_json   TEXT NOT NULL DEFAULT '[]',
    question_groups_json  TEXT NOT NULL DEFAULT '[]',
    audio_url             TEXT NOT NULL DEFAULT '',
    audio_local_path      TEXT NOT NULL DEFAULT '',
    audio_duration_sec    REAL,
    created_at            TEXT NOT NULL DEFAULT (datetime('now', 'localtime')),
    updated_at            TEXT NOT NULL DEFAULT (datetime('now', 'localtime')),
    UNIQUE(log_id, part)
);
CREATE INDEX IF NOT EXISTS idx_materials_log ON practice_materials(log_id, part);

CREATE TABLE IF NOT EXISTS obs_ui_events (
    id          INTEGER PRIMARY KEY AUTOINCREMENT,
    session_id  TEXT NOT NULL,
    ts          TEXT NOT NULL,
    event_type  TEXT NOT NULL,
    entity_type TEXT,
    entity_id   TEXT,
    duration_ms INTEGER,
    meta_json   TEXT
);
CREATE INDEX IF NOT EXISTS idx_obs_ui_events_ts ON obs_ui_events(ts);
CREATE INDEX IF NOT EXISTS idx_obs_ui_events_session_ts ON obs_ui_events(session_id, ts);
CREATE INDEX IF NOT EXISTS idx_obs_ui_events_type_ts ON obs_ui_events(event_type, ts);
CREATE INDEX IF NOT EXISTS idx_obs_ui_events_entity ON obs_ui_events(entity_type, entity_id);

CREATE TABLE IF NOT EXISTS obs_audio_play_spans (
    id            INTEGER PRIMARY KEY AUTOINCREMENT,
    session_id    TEXT NOT NULL,
    ts            TEXT NOT NULL,
    log_id        INTEGER NOT NULL,
    part_index    INTEGER NOT NULL,
    start_sec     REAL NOT NULL,
    end_sec       REAL NOT NULL,
    playback_rate REAL NOT NULL DEFAULT 1.0,
    trigger       TEXT NOT NULL
);
CREATE INDEX IF NOT EXISTS idx_obs_audio_spans_log_part ON obs_audio_play_spans(log_id, part_index);
CREATE INDEX IF NOT EXISTS idx_obs_audio_spans_ts ON obs_audio_play_spans(ts);

CREATE TABLE IF NOT EXISTS obs_capture_runs (
    id                  INTEGER PRIMARY KEY AUTOINCREMENT,
    run_id              TEXT NOT NULL UNIQUE,
    session_id          TEXT NOT NULL,
    ts                  TEXT NOT NULL,
    source_url          TEXT NOT NULL,
    page_kind           TEXT NOT NULL,
    capture_fingerprint TEXT,
    outcome             TEXT NOT NULL,
    js_retries          INTEGER NOT NULL DEFAULT 0,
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
    meta_json           TEXT
);
CREATE INDEX IF NOT EXISTS idx_obs_capture_runs_ts ON obs_capture_runs(ts);
CREATE INDEX IF NOT EXISTS idx_obs_capture_runs_outcome_ts ON obs_capture_runs(outcome, ts);
CREATE INDEX IF NOT EXISTS idx_obs_capture_runs_fingerprint ON obs_capture_runs(capture_fingerprint);
CREATE INDEX IF NOT EXISTS idx_obs_capture_runs_raw_capture ON obs_capture_runs(raw_capture_id) WHERE raw_capture_id IS NOT NULL;

CREATE TABLE IF NOT EXISTS obs_perf_samples (
    id          INTEGER PRIMARY KEY AUTOINCREMENT,
    session_id  TEXT NOT NULL,
    ts          TEXT NOT NULL,
    sample_kind TEXT NOT NULL,
    metric_name TEXT NOT NULL,
    value       REAL NOT NULL,
    unit        TEXT NOT NULL,
    meta_json   TEXT
);
CREATE INDEX IF NOT EXISTS idx_obs_perf_samples_kind_metric_ts ON obs_perf_samples(sample_kind, metric_name, ts);
"""

OBSOLETE_INDEX_CLEANUP_SQL = """
DROP INDEX IF EXISTS idx_qitems_log;
DROP INDEX IF EXISTS idx_qitems_error;
DROP INDEX IF EXISTS idx_qitems_log_part_correct;
DROP INDEX IF EXISTS idx_qitems_log_correct_qnum;
DROP INDEX IF EXISTS idx_qitems_log_error_cover;
DROP INDEX IF EXISTS idx_logs_skill_date_id;
DROP INDEX IF EXISTS idx_writing_status_band;
DROP INDEX IF EXISTS idx_clips_test;
DROP INDEX IF EXISTS idx_clips_mastered_skill_date;
DROP INDEX IF EXISTS idx_clips_mastered_updated;
DROP INDEX IF EXISTS idx_clips_skill_source_updated;
DROP INDEX IF EXISTS idx_clips_dedup_norm;
DROP INDEX IF EXISTS idx_clips_dedup_selected;
DROP INDEX IF EXISTS idx_clips_skill_trim_source;
DROP INDEX IF EXISTS idx_clips_skill_lower_source_updated;
"""

UPGRADED_INDEX_DEFINITIONS: tuple[tuple[str, str, str], ...] = (
    (
        "idx_logs_skill_date",
        "id desc",
        "CREATE INDEX IF NOT EXISTS idx_logs_skill_date ON practice_logs(skill, practiced_date DESC, id DESC);",
    ),
    (
        "idx_logs_writing_sub",
        "where",
        "CREATE INDEX IF NOT EXISTS idx_logs_writing_sub ON practice_logs(writing_submission_id) WHERE writing_submission_id IS NOT NULL;",
    ),
    (
        "idx_logs_speaking_sess",
        "where",
        "CREATE INDEX IF NOT EXISTS idx_logs_speaking_sess ON practice_logs(speaking_session_id) WHERE speaking_session_id IS NOT NULL;",
    ),
    (
        "idx_qitems_log_part_qnum",
        "is_correct",
        "CREATE INDEX IF NOT EXISTS idx_qitems_log_part_qnum ON question_items(log_id, part, q_num, is_correct);",
    ),
    (
        "idx_writing_status_task",
        "band_overall",
        "CREATE INDEX IF NOT EXISTS idx_writing_status_task ON writing_submissions(status, task_type, band_overall, tr_score, cc_score, lr_score, gra_score);",
    ),
    (
        "idx_raw_captures_linked_log",
        "where",
        "CREATE INDEX IF NOT EXISTS idx_raw_captures_linked_log ON raw_captures(linked_log_id) WHERE linked_log_id IS NOT NULL;",
    ),
    (
        "idx_clips_mastered_date",
        "id desc",
        "CREATE INDEX IF NOT EXISTS idx_clips_mastered_date ON study_clips(is_mastered, created_at DESC, id DESC);",
    ),
    (
        "idx_clips_mastered_priority_date",
        "id desc",
        "CREATE INDEX IF NOT EXISTS idx_clips_mastered_priority_date ON study_clips(is_mastered, priority DESC, created_at DESC, id DESC);",
    ),
)

POST_MIGRATION_INDEX_SQL = """
CREATE INDEX IF NOT EXISTS idx_logs_skill_date ON practice_logs(skill, practiced_date DESC, id DESC);
CREATE INDEX IF NOT EXISTS idx_logs_date_id ON practice_logs(practiced_date DESC, id DESC);
CREATE INDEX IF NOT EXISTS idx_logs_capture_fingerprint ON practice_logs(capture_fingerprint);
CREATE INDEX IF NOT EXISTS idx_logs_writing_sub ON practice_logs(writing_submission_id) WHERE writing_submission_id IS NOT NULL;
CREATE INDEX IF NOT EXISTS idx_logs_speaking_sess ON practice_logs(speaking_session_id) WHERE speaking_session_id IS NOT NULL;
CREATE INDEX IF NOT EXISTS idx_writing_capture_fingerprint ON writing_submissions(capture_fingerprint);
CREATE INDEX IF NOT EXISTS idx_writing_created_id ON writing_submissions(created_at DESC, id DESC);
CREATE INDEX IF NOT EXISTS idx_writing_status_task ON writing_submissions(status, task_type, band_overall, tr_score, cc_score, lr_score, gra_score);
CREATE INDEX IF NOT EXISTS idx_speaking_date_id ON speaking_sessions(practiced_date DESC, id DESC);
CREATE INDEX IF NOT EXISTS idx_speaking_capture_fingerprint ON speaking_sessions(capture_fingerprint);
CREATE INDEX IF NOT EXISTS idx_speaking_status_date_id ON speaking_sessions(status, practiced_date DESC, id DESC);
CREATE INDEX IF NOT EXISTS idx_sturns_session_qkey ON speaking_turns(session_id, source_question_key) WHERE source_question_key != '';
CREATE INDEX IF NOT EXISTS idx_materials_log ON practice_materials(log_id, part);
CREATE UNIQUE INDEX IF NOT EXISTS idx_question_items_log_qnum ON question_items(log_id, q_num);
CREATE INDEX IF NOT EXISTS idx_qitems_log_part_qnum ON question_items(log_id, part, q_num, is_correct);
CREATE INDEX IF NOT EXISTS idx_qitems_wrong_or_guessed_cover ON question_items(log_id, is_correct, is_guessed, agy_error_type, auto_error_type) WHERE is_correct = 0 OR is_guessed = 1;
CREATE INDEX IF NOT EXISTS idx_clips_mastered_date ON study_clips(is_mastered, created_at DESC, id DESC);
CREATE INDEX IF NOT EXISTS idx_clips_mastered_priority_date ON study_clips(is_mastered, priority DESC, created_at DESC, id DESC);
CREATE INDEX IF NOT EXISTS idx_clips_skill_source ON study_clips(skill, source_test);
CREATE INDEX IF NOT EXISTS idx_raw_captures_status ON raw_captures(status);
CREATE INDEX IF NOT EXISTS idx_raw_captures_linked_log ON raw_captures(linked_log_id) WHERE linked_log_id IS NOT NULL;
CREATE INDEX IF NOT EXISTS idx_plans_active_id ON plans(is_active, id DESC);
CREATE INDEX IF NOT EXISTS idx_plan_tasks_plan_sort ON plan_tasks(plan_id, sort_order, id);
CREATE INDEX IF NOT EXISTS idx_obs_ui_events_ts ON obs_ui_events(ts);
CREATE INDEX IF NOT EXISTS idx_obs_ui_events_session_ts ON obs_ui_events(session_id, ts);
CREATE INDEX IF NOT EXISTS idx_obs_ui_events_type_ts ON obs_ui_events(event_type, ts);
CREATE INDEX IF NOT EXISTS idx_obs_ui_events_entity ON obs_ui_events(entity_type, entity_id);
CREATE INDEX IF NOT EXISTS idx_obs_audio_spans_log_part ON obs_audio_play_spans(log_id, part_index);
CREATE INDEX IF NOT EXISTS idx_obs_audio_spans_ts ON obs_audio_play_spans(ts);
CREATE INDEX IF NOT EXISTS idx_obs_capture_runs_ts ON obs_capture_runs(ts);
CREATE INDEX IF NOT EXISTS idx_obs_capture_runs_outcome_ts ON obs_capture_runs(outcome, ts);
CREATE INDEX IF NOT EXISTS idx_obs_capture_runs_fingerprint ON obs_capture_runs(capture_fingerprint);
CREATE INDEX IF NOT EXISTS idx_obs_capture_runs_raw_capture ON obs_capture_runs(raw_capture_id) WHERE raw_capture_id IS NOT NULL;
CREATE INDEX IF NOT EXISTS idx_obs_perf_samples_kind_metric_ts ON obs_perf_samples(sample_kind, metric_name, ts);
"""

COLUMN_MIGRATIONS: tuple[tuple[str, str, str], ...] = (
    ("practice_logs", "capture_fingerprint", "TEXT NOT NULL DEFAULT ''"),
    ("practice_logs", "total_questions", "INTEGER NOT NULL DEFAULT 0"),
    ("practice_logs", "source_url", "TEXT NOT NULL DEFAULT ''"),
    ("writing_submissions", "capture_fingerprint", "TEXT NOT NULL DEFAULT ''"),
    ("writing_submissions", "source_url", "TEXT NOT NULL DEFAULT ''"),
    ("writing_submissions", "extra_image_paths_json", "TEXT NOT NULL DEFAULT '[]'"),
    ("writing_submissions", "review_json", "TEXT NOT NULL DEFAULT '{}'"),
    ("speaking_sessions", "part_scope", "TEXT NOT NULL DEFAULT ''"),
    ("speaking_sessions", "status", "TEXT NOT NULL DEFAULT 'graded' CHECK (status IN ('recorded','graded'))"),
    ("speaking_sessions", "review_json", "TEXT NOT NULL DEFAULT '{}'"),
    ("speaking_sessions", "source_site", "TEXT NOT NULL DEFAULT 'agy_voice'"),
    ("speaking_sessions", "capture_fingerprint", "TEXT NOT NULL DEFAULT ''"),
    ("speaking_sessions", "source_url", "TEXT NOT NULL DEFAULT ''"),
    ("speaking_sessions", "graded_at", "TEXT"),
    ("speaking_sessions", "updated_at", "TEXT NOT NULL DEFAULT ''"),
    ("speaking_turns", "source_question_key", "TEXT NOT NULL DEFAULT ''"),
    ("speaking_turns", "question_audio_url", "TEXT NOT NULL DEFAULT ''"),
    ("speaking_turns", "question_audio_local_path", "TEXT NOT NULL DEFAULT ''"),
    ("speaking_turns", "question_audio_duration_sec", "REAL"),
    ("speaking_turns", "user_audio_url", "TEXT NOT NULL DEFAULT ''"),
    ("speaking_turns", "user_audio_local_path", "TEXT NOT NULL DEFAULT ''"),
    ("speaking_turns", "user_audio_duration_sec", "REAL"),
    ("speaking_turns", "analysis_json", "TEXT NOT NULL DEFAULT '{}'"),
    ("speaking_turns", "model_answer_text", "TEXT NOT NULL DEFAULT ''"),
    ("speaking_turns", "model_answer_audio_local_path", "TEXT NOT NULL DEFAULT ''"),
    ("speaking_turns", "model_answer_audio_duration_sec", "REAL"),
    ("speaking_turns", "recorded_at", "TEXT"),
    ("speaking_turns", "updated_at", "TEXT NOT NULL DEFAULT ''"),
    ("question_items", "group_index", "INTEGER"),
    ("question_items", "options_json", "TEXT NOT NULL DEFAULT '[]'"),
    ("question_items", "official_explanation", "TEXT NOT NULL DEFAULT ''"),
    ("question_items", "evidence_anchor_json", "TEXT NOT NULL DEFAULT '{}'"),
    ("study_clips", "meaning", "TEXT NOT NULL DEFAULT ''"),
    ("study_clips", "priority", "INTEGER NOT NULL DEFAULT 0 CHECK (priority IN (0, 1, 2, 3))"),
    ("study_clips", "recall_streak", "INTEGER NOT NULL DEFAULT 0"),
    ("study_clips", "last_recalled_at", "TEXT"),
)

SCHEMA_VERSION = "8.0"
USER_VERSION = 800

DEFAULT_SETTINGS: tuple[tuple[str, str], ...] = (
    ("schema_version", SCHEMA_VERSION),
    ("return_date", "2027-03-01"),
    ("stage1_overall", "6.5"),
    ("stage1_min", "6.0"),
    ("stage2_overall", "7.0"),
    ("stage2_min", "6.5"),
    ("active_stage", "1"),
)


def _ensure_column_exists(conn: sqlite3.Connection, table: str, column: str, definition: str) -> None:
    existing = {row[1] for row in conn.execute(f"PRAGMA table_info({table});").fetchall()}
    if column not in existing:
        conn.execute(f"ALTER TABLE {table} ADD COLUMN {column} {definition};")


def _fetch_sqlite_sequence(conn: sqlite3.Connection, table: str) -> int | None:
    has_seq = conn.execute(
        "SELECT 1 FROM sqlite_master WHERE type = 'table' AND name = 'sqlite_sequence';"
    ).fetchone()
    if not has_seq:
        return None
    row = conn.execute("SELECT seq FROM sqlite_sequence WHERE name = ?;", (table,)).fetchone()
    return int(row[0]) if row is not None else None


def _restore_sqlite_sequence(conn: sqlite3.Connection, table: str, previous_seq: int) -> None:
    current_seq = _fetch_sqlite_sequence(conn, table)
    target_seq = max(previous_seq, current_seq or 0)
    if current_seq is not None:
        if target_seq > current_seq:
            conn.execute("UPDATE sqlite_sequence SET seq = ? WHERE name = ?;", (target_seq, table))
    else:
        conn.execute("INSERT INTO sqlite_sequence (name, seq) VALUES (?, ?);", (table, target_seq))


def _is_practice_logs_band_score_not_null(conn: sqlite3.Connection) -> bool:
    info = conn.execute("PRAGMA table_info(practice_logs);").fetchall()
    band_col = next((row for row in info if row[1] == "band_score"), None)
    return band_col is not None and band_col[3] != 0


def _ensure_practice_logs_band_score_nullable(conn: sqlite3.Connection) -> None:
    if not _is_practice_logs_band_score_not_null(conn):
        return

    if conn.in_transaction:
        conn.execute("COMMIT;")
    previous_isolation = conn.isolation_level
    conn.isolation_level = None
    try:
        conn.execute("PRAGMA foreign_keys = OFF;")
        conn.execute("BEGIN IMMEDIATE;")
        try:
            # Re-check inside BEGIN IMMEDIATE to prevent duplicate rebuild races across processes.
            if not _is_practice_logs_band_score_not_null(conn):
                conn.execute("COMMIT;")
                return
            previous_seq = _fetch_sqlite_sequence(conn, "practice_logs")
            conn.execute("DROP TABLE IF EXISTS practice_logs_migrated;")
            conn.execute(
                """
                CREATE TABLE practice_logs_migrated (
                    id                    INTEGER PRIMARY KEY AUTOINCREMENT,
                    practiced_date        TEXT NOT NULL,
                    skill                 TEXT NOT NULL CHECK (skill IN ('listening','reading','writing','speaking')),
                    source_site           TEXT NOT NULL DEFAULT 'koolearn',
                    test_name             TEXT NOT NULL,
                    duration_min          INTEGER,
                    raw_score             INTEGER,
                    band_score            REAL,
                    total_questions       INTEGER NOT NULL DEFAULT 0,
                    part_breakdown_json   TEXT DEFAULT '{}',
                    criteria_json         TEXT DEFAULT '{}',
                    notes                 TEXT DEFAULT '',
                    writing_submission_id INTEGER REFERENCES writing_submissions(id) ON DELETE SET NULL,
                    speaking_session_id   INTEGER REFERENCES speaking_sessions(id) ON DELETE SET NULL,
                    created_at            TEXT NOT NULL DEFAULT (datetime('now', 'localtime')),
                    capture_fingerprint   TEXT NOT NULL DEFAULT '',
                    source_url            TEXT NOT NULL DEFAULT ''
                );
                """
            )
            conn.execute(
                """
                INSERT INTO practice_logs_migrated (
                    id, practiced_date, skill, source_site, test_name, duration_min,
                    raw_score, band_score, total_questions, part_breakdown_json,
                    criteria_json, notes, writing_submission_id, speaking_session_id,
                    created_at, capture_fingerprint, source_url
                )
                SELECT
                    id, practiced_date, skill, source_site, test_name, duration_min,
                    raw_score, band_score, total_questions, part_breakdown_json,
                    criteria_json, notes, writing_submission_id, speaking_session_id,
                    created_at, capture_fingerprint, source_url
                FROM practice_logs;
                """
            )
            conn.execute("DROP TABLE practice_logs;")
            conn.execute("ALTER TABLE practice_logs_migrated RENAME TO practice_logs;")
            conn.execute(
                "CREATE INDEX IF NOT EXISTS idx_logs_skill_date ON practice_logs(skill, practiced_date DESC, id DESC);"
            )
            conn.execute(
                "CREATE INDEX IF NOT EXISTS idx_logs_capture_fingerprint ON practice_logs(capture_fingerprint);"
            )
            if previous_seq is not None:
                _restore_sqlite_sequence(conn, "practice_logs", previous_seq)
            fk_violations = conn.execute("PRAGMA foreign_key_check;").fetchall()
            if fk_violations:
                raise sqlite3.IntegrityError(f"Foreign key check failed after practice_logs migration: {fk_violations}")
            conn.execute("COMMIT;")
        except Exception:
            if conn.in_transaction:
                conn.execute("ROLLBACK;")
            raise
    finally:
        if not conn.in_transaction:
            conn.execute("PRAGMA foreign_keys = ON;")
        conn.isolation_level = previous_isolation


def _is_speaking_sessions_scores_not_null(conn: sqlite3.Connection) -> bool:
    target_cols = {"band_overall", "fc_score", "lr_score", "gra_score", "p_score"}
    info = conn.execute("PRAGMA table_info(speaking_sessions);").fetchall()
    return any(row[1] in target_cols and row[3] != 0 for row in info)


def _ensure_speaking_sessions_scores_nullable(conn: sqlite3.Connection) -> None:
    if not _is_speaking_sessions_scores_not_null(conn):
        return

    if conn.in_transaction:
        conn.execute("COMMIT;")
    previous_isolation = conn.isolation_level
    conn.isolation_level = None
    try:
        conn.execute("PRAGMA foreign_keys = OFF;")
        conn.execute("BEGIN IMMEDIATE;")
        try:
            if not _is_speaking_sessions_scores_not_null(conn):
                conn.execute("COMMIT;")
                return
            previous_seq = _fetch_sqlite_sequence(conn, "speaking_sessions")
            conn.execute("DROP TABLE IF EXISTS speaking_sessions_migrated;")
            conn.execute(
                """
                CREATE TABLE speaking_sessions_migrated (
                    id                  INTEGER PRIMARY KEY AUTOINCREMENT,
                    practiced_date      TEXT NOT NULL,
                    topic_title         TEXT NOT NULL,
                    part_scope          TEXT NOT NULL DEFAULT '',
                    duration_min        INTEGER DEFAULT 0,
                    status              TEXT NOT NULL DEFAULT 'graded' CHECK (status IN ('recorded','graded')),
                    band_overall        REAL,
                    fc_score            REAL,
                    lr_score            REAL,
                    gra_score           REAL,
                    p_score             REAL,
                    summary_md          TEXT DEFAULT '',
                    review_json         TEXT NOT NULL DEFAULT '{}',
                    source_site         TEXT NOT NULL DEFAULT 'agy_voice',
                    capture_fingerprint TEXT NOT NULL DEFAULT '',
                    source_url          TEXT NOT NULL DEFAULT '',
                    graded_at           TEXT,
                    created_at          TEXT NOT NULL DEFAULT (datetime('now', 'localtime')),
                    updated_at          TEXT NOT NULL DEFAULT (datetime('now', 'localtime'))
                );
                """
            )
            conn.execute(
                """
                INSERT INTO speaking_sessions_migrated (
                    id, practiced_date, topic_title, part_scope, duration_min,
                    status, band_overall, fc_score, lr_score, gra_score, p_score,
                    summary_md, review_json, source_site, capture_fingerprint, source_url,
                    graded_at, created_at, updated_at
                )
                SELECT
                    id, practiced_date, topic_title, part_scope, duration_min,
                    CASE WHEN status IN ('recorded', 'graded') THEN status ELSE 'graded' END,
                    band_overall, fc_score, lr_score, gra_score, p_score,
                    summary_md, review_json, source_site, capture_fingerprint, source_url,
                    graded_at, created_at,
                    CASE WHEN TRIM(updated_at) != '' THEN updated_at ELSE created_at END
                FROM speaking_sessions;
                """
            )
            conn.execute("DROP TABLE speaking_sessions;")
            conn.execute("ALTER TABLE speaking_sessions_migrated RENAME TO speaking_sessions;")
            conn.execute(
                "CREATE INDEX IF NOT EXISTS idx_speaking_date_id ON speaking_sessions(practiced_date DESC, id DESC);"
            )
            conn.execute(
                "CREATE INDEX IF NOT EXISTS idx_speaking_capture_fingerprint ON speaking_sessions(capture_fingerprint);"
            )
            conn.execute(
                "CREATE INDEX IF NOT EXISTS idx_speaking_status_date_id ON speaking_sessions(status, practiced_date DESC, id DESC);"
            )
            if previous_seq is not None:
                _restore_sqlite_sequence(conn, "speaking_sessions", previous_seq)
            fk_violations = conn.execute("PRAGMA foreign_key_check;").fetchall()
            if fk_violations:
                raise sqlite3.IntegrityError(
                    f"Foreign key check failed after speaking_sessions migration: {fk_violations}"
                )
            conn.execute("COMMIT;")
        except Exception:
            if conn.in_transaction:
                conn.execute("ROLLBACK;")
            raise
    finally:
        if not conn.in_transaction:
            conn.execute("PRAGMA foreign_keys = ON;")
        conn.isolation_level = previous_isolation


def _has_legacy_plans_columns(conn: sqlite3.Connection) -> bool:
    cols = {row[1] for row in conn.execute("PRAGMA table_info(plans);").fetchall()}
    return bool(cols & {"diagnosis_summary", "top_weaknesses_json"})


def _ensure_plans_lean_schema(conn: sqlite3.Connection) -> None:
    if not _has_legacy_plans_columns(conn):
        return

    if conn.in_transaction:
        conn.execute("COMMIT;")
    previous_isolation = conn.isolation_level
    conn.isolation_level = None
    try:
        conn.execute("PRAGMA foreign_keys = OFF;")
        conn.execute("BEGIN IMMEDIATE;")
        try:
            if not _has_legacy_plans_columns(conn):
                conn.execute("COMMIT;")
                return
            previous_seq = _fetch_sqlite_sequence(conn, "plans")
            conn.execute("DROP TABLE IF EXISTS plans_migrated;")
            conn.execute(
                """
                CREATE TABLE plans_migrated (
                    id                    INTEGER PRIMARY KEY AUTOINCREMENT,
                    is_active             INTEGER NOT NULL DEFAULT 1,
                    speaking_focus_json   TEXT NOT NULL DEFAULT '{}',
                    created_at            TEXT NOT NULL DEFAULT (datetime('now', 'localtime'))
                );
                """
            )
            conn.execute(
                """
                INSERT INTO plans_migrated (
                    id, is_active, speaking_focus_json, created_at
                )
                SELECT
                    id,
                    is_active,
                    COALESCE(speaking_focus_json, '{}'),
                    created_at
                FROM plans;
                """
            )
            conn.execute("DROP TABLE plans;")
            conn.execute("ALTER TABLE plans_migrated RENAME TO plans;")
            conn.execute(
                "CREATE INDEX IF NOT EXISTS idx_plans_active_id ON plans(is_active, id DESC);"
            )
            if previous_seq is not None:
                _restore_sqlite_sequence(conn, "plans", previous_seq)
            fk_violations = conn.execute("PRAGMA foreign_key_check;").fetchall()
            if fk_violations:
                raise sqlite3.IntegrityError(
                    f"Foreign key check failed after plans migration: {fk_violations}"
                )
            conn.execute("COMMIT;")
        except Exception:
            if conn.in_transaction:
                conn.execute("ROLLBACK;")
            raise
    finally:
        if not conn.in_transaction:
            conn.execute("PRAGMA foreign_keys = ON;")
        conn.isolation_level = previous_isolation


def _has_legacy_plan_tasks_detail(conn: sqlite3.Connection) -> bool:
    cols = {row[1] for row in conn.execute("PRAGMA table_info(plan_tasks);").fetchall()}
    return "detail" in cols


def _ensure_plan_tasks_lean_schema(conn: sqlite3.Connection) -> None:
    if not _has_legacy_plan_tasks_detail(conn):
        return

    if conn.in_transaction:
        conn.execute("COMMIT;")
    previous_isolation = conn.isolation_level
    conn.isolation_level = None
    try:
        conn.execute("PRAGMA foreign_keys = OFF;")
        conn.execute("BEGIN IMMEDIATE;")
        try:
            if not _has_legacy_plan_tasks_detail(conn):
                conn.execute("COMMIT;")
                return
            previous_seq = _fetch_sqlite_sequence(conn, "plan_tasks")
            conn.execute("DROP TABLE IF EXISTS plan_tasks_migrated;")
            conn.execute(
                """
                CREATE TABLE plan_tasks_migrated (
                    id           INTEGER PRIMARY KEY AUTOINCREMENT,
                    plan_id      INTEGER NOT NULL REFERENCES plans(id) ON DELETE CASCADE,
                    sort_order   INTEGER NOT NULL DEFAULT 0,
                    skill        TEXT NOT NULL,
                    title        TEXT NOT NULL,
                    target_path  TEXT DEFAULT '',
                    is_done      INTEGER NOT NULL DEFAULT 0,
                    done_at      TEXT
                );
                """
            )
            conn.execute(
                """
                INSERT INTO plan_tasks_migrated (
                    id, plan_id, sort_order, skill, title, target_path, is_done, done_at
                )
                SELECT
                    id, plan_id, sort_order, skill, title, COALESCE(target_path, ''), is_done, done_at
                FROM plan_tasks;
                """
            )
            conn.execute("DROP TABLE plan_tasks;")
            conn.execute("ALTER TABLE plan_tasks_migrated RENAME TO plan_tasks;")
            conn.execute(
                "CREATE INDEX IF NOT EXISTS idx_plan_tasks_plan_sort ON plan_tasks(plan_id, sort_order, id);"
            )
            if previous_seq is not None:
                _restore_sqlite_sequence(conn, "plan_tasks", previous_seq)
            fk_violations = conn.execute("PRAGMA foreign_key_check;").fetchall()
            if fk_violations:
                raise sqlite3.IntegrityError(
                    f"Foreign key check failed after plan_tasks migration: {fk_violations}"
                )
            conn.execute("COMMIT;")
        except Exception:
            if conn.in_transaction:
                conn.execute("ROLLBACK;")
            raise
    finally:
        if not conn.in_transaction:
            conn.execute("PRAGMA foreign_keys = ON;")
        conn.isolation_level = previous_isolation


def _backfill_speaking_updated_at(conn: sqlite3.Connection) -> None:
    conn.execute("UPDATE speaking_sessions SET updated_at = created_at WHERE TRIM(updated_at) = '';")
    conn.execute("UPDATE speaking_turns SET updated_at = created_at WHERE TRIM(updated_at) = '';")


def _deduplicate_question_items(conn: sqlite3.Connection) -> None:
    has_dup = conn.execute(
        """
        SELECT 1 FROM question_items
        GROUP BY log_id, q_num
        HAVING COUNT(*) > 1
        LIMIT 1;
        """
    ).fetchone()
    if not has_dup:
        return
    conn.execute(
        """
        DELETE FROM question_items
        WHERE id NOT IN (
            SELECT id FROM (
                SELECT id,
                       ROW_NUMBER() OVER (
                           PARTITION BY log_id, q_num
                           ORDER BY
                               CASE WHEN TRIM(agy_diagnosis) != '' THEN 1 ELSE 0 END DESC,
                               CASE WHEN TRIM(agy_error_type) != '' THEN 1 ELSE 0 END DESC,
                               CASE WHEN TRIM(evidence_anchor_json) NOT IN ('', '{}') THEN 1 ELSE 0 END DESC,
                               CASE WHEN TRIM(official_explanation) != '' THEN 1 ELSE 0 END DESC,
                               LENGTH(TRIM(question_text)) DESC,
                               is_guessed DESC,
                               id ASC
                       ) AS rn
                FROM question_items
            )
            WHERE rn = 1
        );
        """
    )


def _execute_statements(conn: sqlite3.Connection, sql_script: str) -> None:
    """Executes semicolon-delimited DDL statements inside the caller's explicit transaction
    (unlike sqlite3.Connection.executescript, which implicitly commits first)."""
    buffer = ""
    for line in sql_script.splitlines(keepends=True):
        buffer += line
        if sqlite3.complete_statement(buffer):
            stmt = buffer.strip()
            if stmt:
                conn.execute(stmt)
            buffer = ""
    tail = buffer.strip()
    if tail:
        conn.execute(tail)


def _upgrade_legacy_indexes(conn: sqlite3.Connection) -> None:
    existing_sql = {
        row[0]: (row[1] or "").lower()
        for row in conn.execute(
            "SELECT name, sql FROM sqlite_master WHERE type = 'index' AND sql IS NOT NULL;"
        ).fetchall()
    }
    for name, required_fragment, create_sql in UPGRADED_INDEX_DEFINITIONS:
        current = existing_sql.get(name)
        if current is not None and required_fragment not in current:
            conn.execute(f"DROP INDEX IF EXISTS {name};")
            conn.execute(create_sql)


def _backfill_total_questions(conn: sqlite3.Connection) -> None:
    conn.execute(
        """
        UPDATE practice_logs
        SET total_questions = (
            SELECT COUNT(*) FROM question_items qi WHERE qi.log_id = practice_logs.id
        )
        WHERE total_questions = 0
          AND EXISTS (SELECT 1 FROM question_items qi WHERE qi.log_id = practice_logs.id);
        """
    )


def resolve_db_path() -> Path:
    override = os.environ.get("IELTS_DB_PATH", "").strip()
    if override:
        return Path(override).expanduser()
    return DEFAULT_DB_PATH


def init_db(db_path: Path | None = None) -> Path:
    target = db_path if db_path is not None else resolve_db_path()
    target.parent.mkdir(parents=True, exist_ok=True)

    conn = sqlite3.connect(str(target), timeout=5.0, isolation_level=None)
    try:
        # busy_timeout MUST be configured before WAL/DDL pragmas so concurrent opens wait cleanly.
        conn.execute("PRAGMA busy_timeout = 5000;")
        conn.execute("PRAGMA journal_mode = WAL;")
        conn.execute("PRAGMA synchronous = NORMAL;")
        conn.execute("PRAGMA foreign_keys = ON;")
        conn.execute("PRAGMA cache_size = -16000;")
        conn.execute("PRAGMA temp_store = MEMORY;")
        conn.execute("PRAGMA mmap_size = 67108864;")

        # Phase 1: Atomically create missing tables and add any missing legacy columns.
        conn.execute("BEGIN IMMEDIATE;")
        try:
            _execute_statements(conn, SCHEMA_SQL)
            for table, column, definition in COLUMN_MIGRATIONS:
                _ensure_column_exists(conn, table, column, definition)
            conn.execute("COMMIT;")
        except Exception:
            if conn.in_transaction:
                conn.execute("ROLLBACK;")
            raise

        # Phase 2: Legacy table rebuilds (need foreign_keys = OFF outside tx).
        _ensure_practice_logs_band_score_nullable(conn)
        _ensure_speaking_sessions_scores_nullable(conn)
        _ensure_plans_lean_schema(conn)
        _ensure_plan_tasks_lean_schema(conn)

        # Phase 3: Deduplicate items, backfill totals & timestamps, prune obsolete indexes,
        # upgrade/create indexes, seed defaults & user_version.
        conn.execute("BEGIN IMMEDIATE;")
        try:
            _deduplicate_question_items(conn)
            _backfill_total_questions(conn)
            _backfill_speaking_updated_at(conn)
            _execute_statements(conn, OBSOLETE_INDEX_CLEANUP_SQL)
            _upgrade_legacy_indexes(conn)
            _execute_statements(conn, POST_MIGRATION_INDEX_SQL)
            conn.executemany(
                "INSERT OR IGNORE INTO settings (key, value) VALUES (?, ?);",
                DEFAULT_SETTINGS,
            )
            conn.execute(
                """
                INSERT INTO settings (key, value, updated_at)
                VALUES ('schema_version', ?, datetime('now', 'localtime'))
                ON CONFLICT(key) DO UPDATE SET
                    value = excluded.value,
                    updated_at = datetime('now', 'localtime');
                """,
                (SCHEMA_VERSION,),
            )
            conn.execute(f"PRAGMA user_version = {USER_VERSION};")
            conn.execute("COMMIT;")
        except Exception:
            if conn.in_transaction:
                conn.execute("ROLLBACK;")
            raise

        conn.execute("PRAGMA foreign_keys = ON;")
    finally:
        conn.close()

    return target


def main() -> int:
    path = init_db()
    print(f"Initialized IELTS Workbench SQLite database at {path}")
    return 0


if __name__ == "__main__":
    sys.exit(main())
