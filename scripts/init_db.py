#!/usr/bin/env python3
from __future__ import annotations

from collections.abc import Callable, Iterator
from contextlib import contextmanager
import os
import sqlite3
import sys
from pathlib import Path

REPO_ROOT = Path(__file__).resolve().parent.parent
DEFAULT_DB_PATH = REPO_ROOT / "data" / "ielts.db"
SCHEMA_VERSION = "11.0"
USER_VERSION = 1100

TABLE_SCHEMAS: dict[str, str] = {
    "settings": """(
        key         TEXT PRIMARY KEY,
        value       TEXT NOT NULL,
        updated_at  TEXT NOT NULL DEFAULT (datetime('now', 'localtime'))
    )""",
    "writing_submissions": """(
        id                     INTEGER PRIMARY KEY AUTOINCREMENT,
        task_type              TEXT NOT NULL CHECK (task_type IN ('task1','task2')),
        test_name              TEXT DEFAULT '',
        prompt_text            TEXT NOT NULL,
        image_path             TEXT DEFAULT '',
        extra_image_paths_json TEXT NOT NULL DEFAULT '[]',
        essay_text             TEXT NOT NULL,
        word_count             INTEGER NOT NULL,
        duration_sec           INTEGER DEFAULT 0,
        status                 TEXT NOT NULL DEFAULT 'submitted' CHECK (status IN ('submitted','graded')),
        band_overall           REAL,
        tr_score               REAL,
        cc_score               REAL,
        lr_score               REAL,
        gra_score              REAL,
        feedback_md            TEXT DEFAULT '',
        review_json            TEXT NOT NULL DEFAULT '{}',
        created_at             TEXT NOT NULL DEFAULT (datetime('now', 'localtime')),
        graded_at              TEXT,
        capture_fingerprint    TEXT NOT NULL DEFAULT '',
        source_url             TEXT NOT NULL DEFAULT ''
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
        summary_md          TEXT DEFAULT '',
        review_json         TEXT NOT NULL DEFAULT '{}',
        capture_fingerprint TEXT NOT NULL DEFAULT '',
        source_url          TEXT NOT NULL DEFAULT '',
        graded_at           TEXT,
        created_at          TEXT NOT NULL DEFAULT (datetime('now', 'localtime')),
        updated_at          TEXT NOT NULL DEFAULT (datetime('now', 'localtime'))
    )""",
    "practice_logs": """(
        id                    INTEGER PRIMARY KEY AUTOINCREMENT,
        practiced_date        TEXT NOT NULL,
        skill                 TEXT NOT NULL CHECK (skill IN ('listening','reading','writing','speaking')),
        test_name             TEXT NOT NULL,
        raw_score             INTEGER,
        band_score            REAL,
        total_questions       INTEGER NOT NULL DEFAULT 0,
        part_breakdown_json   TEXT DEFAULT '{}',
        notes                 TEXT DEFAULT '',
        writing_submission_id INTEGER REFERENCES writing_submissions(id) ON DELETE SET NULL,
        speaking_session_id   INTEGER REFERENCES speaking_sessions(id) ON DELETE SET NULL,
        created_at            TEXT NOT NULL DEFAULT (datetime('now', 'localtime')),
        capture_fingerprint   TEXT NOT NULL DEFAULT '',
        source_url            TEXT NOT NULL DEFAULT ''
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
        evidence_anchor_json TEXT NOT NULL DEFAULT '{}',
        created_at           TEXT NOT NULL DEFAULT (datetime('now', 'localtime'))
    )""",
    "raw_captures": """(
        id            INTEGER PRIMARY KEY AUTOINCREMENT,
        source_url    TEXT NOT NULL,
        page_title    TEXT DEFAULT '',
        skill_hint    TEXT DEFAULT '',
        payload_json  TEXT NOT NULL,
        status        TEXT NOT NULL DEFAULT 'pending' CHECK (status IN ('pending','parsed','failed')),
        linked_log_id INTEGER REFERENCES practice_logs(id) ON DELETE SET NULL,
        created_at    TEXT NOT NULL DEFAULT (datetime('now', 'localtime'))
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
        turn_feedback                   TEXT DEFAULT '',
        analysis_json                   TEXT NOT NULL DEFAULT '{}',
        model_answer_text               TEXT NOT NULL DEFAULT '',
        model_answer_audio_local_path   TEXT NOT NULL DEFAULT '',
        model_answer_audio_duration_sec REAL,
        created_at                      TEXT NOT NULL DEFAULT (datetime('now', 'localtime')),
        updated_at                      TEXT NOT NULL DEFAULT ''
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
        created_at           TEXT NOT NULL DEFAULT (datetime('now', 'localtime')),
        updated_at           TEXT NOT NULL DEFAULT (datetime('now', 'localtime')),
        UNIQUE(log_id, part)
    )""",
    "review_drills": """(
        id                      INTEGER PRIMARY KEY AUTOINCREMENT,
        skill                   TEXT NOT NULL CHECK (skill IN ('listening','reading','writing','speaking')),
        drill_kind              TEXT NOT NULL CHECK (drill_kind IN ('cloze','spoken_retell')),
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
            OR (skill = 'speaking' AND drill_kind = 'spoken_retell'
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
        meta_json   TEXT
    )""",
    "obs_audio_play_spans": """(
        id            INTEGER PRIMARY KEY AUTOINCREMENT,
        session_id    TEXT NOT NULL,
        ts            TEXT NOT NULL,
        log_id        INTEGER NOT NULL,
        part_index    INTEGER NOT NULL,
        start_sec     REAL NOT NULL,
        end_sec       REAL NOT NULL,
        playback_rate REAL NOT NULL DEFAULT 1.0,
        trigger       TEXT NOT NULL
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

OBSOLETE_INDEXES: tuple[str, ...] = (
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
)

OBSOLETE_COLUMNS: dict[str, tuple[str, ...]] = {
    "practice_logs": ("criteria_json", "source_site", "duration_min"),
    "speaking_sessions": ("source_site", "duration_min"),
    "practice_materials": ("subtitle", "audio_duration_sec"),
    "speaking_turns": ("recorded_at",),
    "question_items": ("transcript_excerpt",),
    "obs_capture_runs": ("js_retries",),
    "obs_sessions": ("process_name",),
    "review_drills": ("focus_label",),
}

INDEX_DEFINITIONS: tuple[tuple[str, str, str | None, bool], ...] = (
    ("idx_logs_skill_date", "practice_logs(skill, practiced_date DESC, id DESC)", "id desc", False),
    ("idx_logs_date_id", "practice_logs(practiced_date DESC, id DESC)", None, False),
    ("idx_logs_capture_fingerprint", "practice_logs(capture_fingerprint)", None, False),
    ("idx_logs_writing_sub", "practice_logs(writing_submission_id) WHERE writing_submission_id IS NOT NULL", "where", False),
    ("idx_logs_speaking_sess", "practice_logs(speaking_session_id) WHERE speaking_session_id IS NOT NULL", "where", False),
    ("idx_writing_capture_fingerprint", "writing_submissions(capture_fingerprint)", None, False),
    ("idx_writing_created_id", "writing_submissions(created_at DESC, id DESC)", None, False),
    ("idx_writing_status_task", "writing_submissions(status, task_type, band_overall, tr_score, cc_score, lr_score, gra_score)", "band_overall", False),
    ("idx_speaking_date_id", "speaking_sessions(practiced_date DESC, id DESC)", None, False),
    ("idx_speaking_capture_fingerprint", "speaking_sessions(capture_fingerprint)", None, False),
    ("idx_speaking_status_date_id", "speaking_sessions(status, practiced_date DESC, id DESC)", None, False),
    ("idx_sturns_session", "speaking_turns(session_id, part, turn_order)", None, False),
    ("idx_sturns_session_qkey", "speaking_turns(session_id, source_question_key) WHERE source_question_key != ''", None, False),
    ("idx_question_items_log_qnum", "question_items(log_id, q_num)", None, True),
    ("idx_qitems_log_part_qnum", "question_items(log_id, part, q_num, is_correct)", "is_correct", False),
    ("idx_qitems_wrong_or_guessed_cover", "question_items(log_id, is_correct, is_guessed, agy_error_type, auto_error_type, (CASE WHEN TRIM(agy_diagnosis) != '' OR (TRIM(evidence_anchor_json) != '' AND TRIM(evidence_anchor_json) != '{}') THEN 1 ELSE 0 END)) WHERE is_correct = 0 OR is_guessed = 1", "agy_diagnosis", False),
    ("idx_clips_mastered_date", "study_clips(is_mastered, created_at DESC, id DESC)", "id desc", False),
    ("idx_clips_mastered_priority_date", "study_clips(is_mastered, priority DESC, created_at DESC, id DESC)", "id desc", False),
    ("idx_clips_skill_source", "study_clips(skill, source_test)", None, False),
    ("idx_raw_captures_status_created", "raw_captures(status, created_at DESC, id DESC)", None, False),
    ("idx_raw_captures_linked_log", "raw_captures(linked_log_id) WHERE linked_log_id IS NOT NULL", "where", False),
    ("idx_obs_ui_events_ts", "obs_ui_events(ts)", None, False),
    ("idx_obs_ui_events_session_ts", "obs_ui_events(session_id, ts)", None, False),
    ("idx_obs_ui_events_type_ts", "obs_ui_events(event_type, ts)", None, False),
    ("idx_obs_audio_spans_log_part", "obs_audio_play_spans(log_id, part_index)", None, False),
    ("idx_obs_audio_spans_ts", "obs_audio_play_spans(ts)", None, False),
    ("idx_obs_audio_spans_session", "obs_audio_play_spans(session_id, ts)", None, False),
    ("idx_obs_capture_runs_ts", "obs_capture_runs(ts)", None, False),
    ("idx_obs_capture_runs_outcome_ts", "obs_capture_runs(outcome, ts)", None, False),
    ("idx_obs_capture_runs_fingerprint", "obs_capture_runs(capture_fingerprint)", None, False),
    ("idx_obs_capture_runs_raw_capture", "obs_capture_runs(raw_capture_id) WHERE raw_capture_id IS NOT NULL", None, False),
    ("idx_obs_capture_runs_session", "obs_capture_runs(session_id, ts)", None, False),
    ("idx_obs_capture_runs_group", "obs_capture_runs(attempt_group_id) WHERE attempt_group_id IS NOT NULL", None, False),
    ("idx_obs_perf_samples_kind_metric_ts", "obs_perf_samples(sample_kind, metric_name, ts)", None, False),
    ("idx_obs_perf_samples_ts", "obs_perf_samples(ts)", None, False),
    ("idx_review_drills_log", "review_drills(log_id, sort_order, id) WHERE log_id IS NOT NULL", "where", False),
    ("idx_review_drills_writing", "review_drills(writing_submission_id, sort_order, id) WHERE writing_submission_id IS NOT NULL", "where", False),
    ("idx_review_drills_speaking", "review_drills(speaking_session_id, sort_order, id) WHERE speaking_session_id IS NOT NULL", "where", False),
    ("idx_review_drills_qitem", "review_drills(question_item_id) WHERE question_item_id IS NOT NULL", "where", False),
    ("idx_review_drills_sturn", "review_drills(speaking_turn_id) WHERE speaking_turn_id IS NOT NULL", "where", False),
)

def _index_sql(name: str, on_clause: str, unique: bool = False) -> str:
    return f"CREATE {'UNIQUE ' if unique else ''}INDEX IF NOT EXISTS {name} ON {on_clause};"

COLUMN_MIGRATIONS: dict[str, tuple[tuple[str, str], ...]] = {
    "practice_logs": (
        ("capture_fingerprint", "TEXT NOT NULL DEFAULT ''"),
        ("total_questions", "INTEGER NOT NULL DEFAULT 0"),
        ("source_url", "TEXT NOT NULL DEFAULT ''"),
    ),
    "writing_submissions": (
        ("capture_fingerprint", "TEXT NOT NULL DEFAULT ''"),
        ("source_url", "TEXT NOT NULL DEFAULT ''"),
        ("extra_image_paths_json", "TEXT NOT NULL DEFAULT '[]'"),
        ("review_json", "TEXT NOT NULL DEFAULT '{}'"),
    ),
    "speaking_sessions": (
        ("part_scope", "TEXT NOT NULL DEFAULT ''"),
        ("status", "TEXT NOT NULL DEFAULT 'graded' CHECK (status IN ('recorded','graded'))"),
        ("review_json", "TEXT NOT NULL DEFAULT '{}'"),
        ("capture_fingerprint", "TEXT NOT NULL DEFAULT ''"),
        ("source_url", "TEXT NOT NULL DEFAULT ''"),
        ("graded_at", "TEXT"),
        ("updated_at", "TEXT NOT NULL DEFAULT ''"),
    ),
    "speaking_turns": (
        ("source_question_key", "TEXT NOT NULL DEFAULT ''"),
        ("question_audio_url", "TEXT NOT NULL DEFAULT ''"),
        ("question_audio_local_path", "TEXT NOT NULL DEFAULT ''"),
        ("question_audio_duration_sec", "REAL"),
        ("user_audio_url", "TEXT NOT NULL DEFAULT ''"),
        ("user_audio_local_path", "TEXT NOT NULL DEFAULT ''"),
        ("user_audio_duration_sec", "REAL"),
        ("analysis_json", "TEXT NOT NULL DEFAULT '{}'"),
        ("model_answer_text", "TEXT NOT NULL DEFAULT ''"),
        ("model_answer_audio_local_path", "TEXT NOT NULL DEFAULT ''"),
        ("model_answer_audio_duration_sec", "REAL"),
        ("updated_at", "TEXT NOT NULL DEFAULT ''"),
    ),
    "question_items": (
        ("group_index", "INTEGER"),
        ("options_json", "TEXT NOT NULL DEFAULT '[]'"),
        ("official_explanation", "TEXT NOT NULL DEFAULT ''"),
        ("evidence_anchor_json", "TEXT NOT NULL DEFAULT '{}'"),
    ),
    "study_clips": (
        ("meaning", "TEXT NOT NULL DEFAULT ''"),
        ("priority", "INTEGER NOT NULL DEFAULT 0 CHECK (priority IN (0, 1, 2, 3))"),
        ("recall_streak", "INTEGER NOT NULL DEFAULT 0"),
        ("last_recalled_at", "TEXT"),
    ),
    "review_drills": (
        ("review_status", "TEXT NOT NULL DEFAULT 'pending' CHECK (review_status IN ('pending','submitted','passed','retry'))"),
        ("user_audio_local_path", "TEXT NOT NULL DEFAULT ''"),
        ("user_audio_duration_sec", "REAL"),
        ("user_transcript", "TEXT NOT NULL DEFAULT ''"),
        ("agy_feedback", "TEXT NOT NULL DEFAULT ''"),
    ),
    "obs_capture_runs": (
        ("saved_log_id", "INTEGER"),
        ("target_table", "TEXT"),
        ("attempt_group_id", "TEXT"),
        ("parse_source", "TEXT"),
    ),
}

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

def _table_info(conn: sqlite3.Connection, table: str) -> list[tuple]:
    return conn.execute(f"PRAGMA table_info({table});").fetchall()

def _fetch_sqlite_sequence(conn: sqlite3.Connection, table: str) -> int | None:
    if not conn.execute("SELECT 1 FROM sqlite_master WHERE type = 'table' AND name = 'sqlite_sequence';").fetchone():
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

def _table_ddl(conn: sqlite3.Connection, table: str) -> str:
    row = conn.execute(
        "SELECT sql FROM sqlite_master WHERE type = 'table' AND name = ?;", (table,)
    ).fetchone()
    return (row[0] or "") if row is not None else ""

def _rebuild_table(
    conn: sqlite3.Connection,
    table: str,
    needs_rebuild: Callable[[sqlite3.Connection], bool],
    select_overrides: dict[str, str] | None = None,
    where_clause: str | None = None,
) -> None:
    if not needs_rebuild(conn):
        return
    if conn.in_transaction:
        conn.execute("COMMIT;")
    prev_iso = conn.isolation_level
    conn.isolation_level = None
    overrides = select_overrides or {}
    migrated = f"{table}_migrated"
    table_indexes = [
        _index_sql(name, on_clause, unique)
        for name, on_clause, _, unique in INDEX_DEFINITIONS
        if on_clause.startswith(f"{table}(")
    ]
    where_sql = f" WHERE {where_clause}" if where_clause else ""
    try:
        conn.execute("PRAGMA foreign_keys = OFF;")
        with _immediate_tx(conn):
            if not needs_rebuild(conn):
                return
            previous_seq = _fetch_sqlite_sequence(conn, table)
            conn.execute(f"DROP TABLE IF EXISTS {migrated};")
            conn.execute(f"CREATE TABLE {migrated} {TABLE_SCHEMAS[table]};")
            columns = [row[1] for row in _table_info(conn, migrated)]
            col_list = ", ".join(columns)
            sel_list = ", ".join(overrides.get(c, c) for c in columns)
            conn.execute(f"INSERT INTO {migrated} ({col_list}) SELECT {sel_list} FROM {table}{where_sql};")
            conn.execute(f"DROP TABLE {table};")
            conn.execute(f"ALTER TABLE {migrated} RENAME TO {table};")
            for idx_sql in table_indexes:
                conn.execute(idx_sql)
            if previous_seq is not None:
                _restore_sqlite_sequence(conn, table, previous_seq)
            fk_violations = conn.execute("PRAGMA foreign_key_check;").fetchall()
            if fk_violations:
                raise sqlite3.IntegrityError(f"Foreign key check failed after {table} migration: {fk_violations}")
    finally:
        if not conn.in_transaction:
            conn.execute("PRAGMA foreign_keys = ON;")
        conn.isolation_level = prev_iso

def _review_drills_needs_rebuild(conn: sqlite3.Connection) -> bool:
    ddl = _table_ddl(conn, "review_drills").lower()
    if not ddl:
        return False
    return ("'spoken_retell'" not in ddl) or ("'spoken_short_answer'" in ddl)

def _run_legacy_table_rebuilds(conn: sqlite3.Connection) -> None:
    score_cols = {"band_overall", "fc_score", "lr_score", "gra_score", "p_score"}
    rebuilds: tuple[tuple[str, Callable[[sqlite3.Connection], bool], dict[str, str] | None, str | None], ...] = (
        ("practice_logs", lambda c: any(r[1] == "band_score" and r[3] != 0 for r in _table_info(c, "practice_logs")), None, None),
        (
            "speaking_sessions",
            lambda c: any(r[1] in score_cols and r[3] != 0 for r in _table_info(c, "speaking_sessions")),
            {
                "status": "CASE WHEN status IN ('recorded', 'graded') THEN status ELSE 'graded' END",
                "updated_at": "CASE WHEN TRIM(updated_at) != '' THEN updated_at ELSE created_at END",
            },
            None,
        ),
        (
            "review_drills",
            _review_drills_needs_rebuild,
            {
                "review_status": (
                    "CASE WHEN review_status = 'submitted' THEN 'submitted' "
                    "WHEN is_passed = 1 THEN 'passed' "
                    "WHEN review_status = 'retry' OR attempt_count > 0 THEN 'retry' "
                    "ELSE 'pending' END"
                ),
                "user_audio_local_path": "COALESCE(user_audio_local_path, '')",
                "user_transcript": "COALESCE(user_transcript, '')",
                "agy_feedback": "COALESCE(agy_feedback, '')",
            },
            "drill_kind IN ('cloze', 'spoken_retell')",
        ),
    )
    for table, predicate, overrides, where_clause in rebuilds:
        _rebuild_table(conn, table, predicate, overrides, where_clause)

def _deduplicate_question_items(conn: sqlite3.Connection) -> None:
    if not conn.execute(
        "SELECT 1 FROM question_items GROUP BY log_id, q_num HAVING COUNT(*) > 1 LIMIT 1;"
    ).fetchone():
        return
    conn.execute(
        """
        DELETE FROM question_items
        WHERE id NOT IN (
            SELECT id FROM (
                SELECT id, ROW_NUMBER() OVER (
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
            ) WHERE rn = 1
        );
        """
    )

def _migrate_transcript_excerpt_to_official_explanation(conn: sqlite3.Connection) -> None:
    cols = {row[1] for row in _table_info(conn, "question_items")}
    if "transcript_excerpt" not in cols or "official_explanation" not in cols:
        return
    conn.execute(
        """
        UPDATE question_items
        SET official_explanation = transcript_excerpt
        WHERE TRIM(COALESCE(official_explanation, '')) = ''
          AND TRIM(COALESCE(transcript_excerpt, '')) != '';
        """
    )

def _drop_obsolete_columns(conn: sqlite3.Connection) -> None:
    for table, dead_cols in OBSOLETE_COLUMNS.items():
        existing = {row[1] for row in _table_info(conn, table)}
        for col in dead_cols:
            if col in existing:
                conn.execute(f"ALTER TABLE {table} DROP COLUMN {col};")

def _sync_indexes(conn: sqlite3.Connection) -> None:
    for obsolete in OBSOLETE_INDEXES:
        conn.execute(f"DROP INDEX IF EXISTS {obsolete};")
    existing_sql = {
        row[0]: (row[1] or "").lower()
        for row in conn.execute(
            "SELECT name, sql FROM sqlite_master WHERE type = 'index' AND sql IS NOT NULL;"
        ).fetchall()
    }
    for name, on_clause, required_fragment, unique in INDEX_DEFINITIONS:
        current = existing_sql.get(name)
        if current is not None and required_fragment and required_fragment not in current:
            conn.execute(f"DROP INDEX IF EXISTS {name};")
        conn.execute(_index_sql(name, on_clause, unique))

def resolve_db_path() -> Path:
    override = os.environ.get("IELTS_DB_PATH", "").strip()
    return Path(override).expanduser() if override else DEFAULT_DB_PATH

def init_db(db_path: Path | None = None) -> Path:
    target = db_path if db_path is not None else resolve_db_path()
    target.parent.mkdir(parents=True, exist_ok=True)

    conn = sqlite3.connect(str(target), timeout=5.0, isolation_level=None)
    try:
        for pragma in (
            "PRAGMA busy_timeout = 5000;",
            "PRAGMA journal_mode = WAL;",
            "PRAGMA synchronous = NORMAL;",
            "PRAGMA foreign_keys = ON;",
            "PRAGMA cache_size = -16000;",
            "PRAGMA temp_store = MEMORY;",
            "PRAGMA mmap_size = 67108864;",
        ):
            conn.execute(pragma)

        with _immediate_tx(conn):
            for table, schema_body in TABLE_SCHEMAS.items():
                conn.execute(f"CREATE TABLE IF NOT EXISTS {table} {schema_body};")
            for table, col_defs in COLUMN_MIGRATIONS.items():
                existing = {row[1] for row in _table_info(conn, table)}
                for column, definition in col_defs:
                    if column not in existing:
                        conn.execute(f"ALTER TABLE {table} ADD COLUMN {column} {definition};")

        _run_legacy_table_rebuilds(conn)

        with _immediate_tx(conn):
            _migrate_transcript_excerpt_to_official_explanation(conn)
            _deduplicate_question_items(conn)
            conn.execute(
                """
                UPDATE practice_logs
                SET total_questions = (SELECT COUNT(*) FROM question_items qi WHERE qi.log_id = practice_logs.id)
                WHERE total_questions = 0
                  AND EXISTS (SELECT 1 FROM question_items qi WHERE qi.log_id = practice_logs.id);
                """
            )
            conn.execute("UPDATE speaking_sessions SET updated_at = created_at WHERE TRIM(updated_at) = '';")
            conn.execute("UPDATE speaking_turns SET updated_at = created_at WHERE TRIM(updated_at) = '';")
            conn.execute("DROP TABLE IF EXISTS plan_tasks;")
            conn.execute("DROP TABLE IF EXISTS plans;")
            _sync_indexes(conn)
            _drop_obsolete_columns(conn)
            conn.executemany("INSERT OR IGNORE INTO settings (key, value) VALUES (?, ?);", DEFAULT_SETTINGS)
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

        conn.execute("PRAGMA foreign_keys = ON;")
    finally:
        conn.close()

    return target

def main() -> int:
    print(f"Initialized IELTS Workbench SQLite database at {init_db()}")
    return 0

if __name__ == "__main__":
    sys.exit(main())
