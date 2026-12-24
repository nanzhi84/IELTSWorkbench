#!/usr/bin/env python3
from __future__ import annotations

import argparse
from collections.abc import Iterator
from contextlib import contextmanager
from datetime import datetime, timezone
import json
import os
import re
import sqlite3
import sys
from pathlib import Path
from urllib.parse import parse_qsl, urlencode, urlsplit, urlunsplit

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
        attempt_status      TEXT NOT NULL DEFAULT 'active' CHECK (attempt_status IN ('active','archived')),
        normalized_fingerprint   TEXT NOT NULL DEFAULT '',
        authoritative_record_key TEXT NOT NULL DEFAULT ''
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
        attempt_status      TEXT NOT NULL DEFAULT 'active' CHECK (attempt_status IN ('active','archived')),
        normalized_fingerprint   TEXT NOT NULL DEFAULT '',
        authoritative_record_key TEXT NOT NULL DEFAULT ''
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
        attempt_status      TEXT NOT NULL DEFAULT 'active' CHECK (attempt_status IN ('active','archived')),
        normalized_fingerprint   TEXT NOT NULL DEFAULT '',
        authoritative_record_key TEXT NOT NULL DEFAULT '',
        content_digest           TEXT NOT NULL DEFAULT ''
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
        model_answer_audio_duration_sec REAL,
        user_audio_match_key            TEXT NOT NULL DEFAULT ''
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
        coverage_ratio   REAL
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
    ("idx_logs_norm_fp", "practice_logs(normalized_fingerprint, skill, attempt_status, id DESC) WHERE normalized_fingerprint != ''", False),
    ("idx_logs_auth_key", "practice_logs(skill, authoritative_record_key, attempt_status) WHERE authoritative_record_key != ''", False),
    ("idx_logs_active_content_digest", "practice_logs(skill, content_digest) WHERE content_digest != '' AND attempt_status = 'active'", False),
    ("idx_writing_capture_fingerprint", "writing_submissions(capture_fingerprint)", False),
    ("idx_writing_date_id", "writing_submissions(practiced_date DESC, id DESC)", False),
    ("idx_writing_status_task", "writing_submissions(status, task_type, band_overall, tr_score, cc_score, lr_score, gra_score)", False),
    ("idx_writing_status_active_date", "writing_submissions(attempt_status, practiced_date DESC, id DESC)", False),
    ("idx_writing_active_canonical", "writing_submissions(task_type, canonical_test_key, canonical_unit_key) WHERE canonical_test_key != '' AND attempt_status = 'active'", True),
    ("idx_writing_norm_fp", "writing_submissions(normalized_fingerprint, task_type, attempt_status, id DESC) WHERE normalized_fingerprint != ''", False),
    ("idx_writing_auth_key", "writing_submissions(task_type, authoritative_record_key, attempt_status, status) WHERE authoritative_record_key != ''", False),
    ("idx_writing_active_dedup", "writing_submissions(task_type, status, id DESC) WHERE attempt_status = 'active'", False),
    ("idx_speaking_date_id", "speaking_sessions(practiced_date DESC, id DESC)", False),
    ("idx_speaking_capture_fingerprint", "speaking_sessions(capture_fingerprint)", False),
    ("idx_speaking_status_date_id", "speaking_sessions(status, practiced_date DESC, id DESC)", False),
    ("idx_speaking_status_active_date", "speaking_sessions(attempt_status, practiced_date DESC, id DESC)", False),
    ("idx_speaking_active_canonical", "speaking_sessions(canonical_test_key, canonical_unit_key) WHERE canonical_test_key != '' AND attempt_status = 'active'", True),
    ("idx_speaking_norm_fp", "speaking_sessions(normalized_fingerprint, attempt_status, id DESC) WHERE normalized_fingerprint != ''", False),
    ("idx_speaking_auth_key", "speaking_sessions(authoritative_record_key, attempt_status, status) WHERE authoritative_record_key != ''", False),
    ("idx_sturns_session", "speaking_turns(session_id, part, turn_order)", False),
    ("idx_sturns_session_qkey_uniq", "speaking_turns(session_id, LOWER(source_question_key)) WHERE source_question_key != ''", True),
    ("idx_sturns_user_audio_match_key", "speaking_turns(user_audio_match_key) WHERE user_audio_match_key != ''", False),
    ("idx_sturns_user_audio_local_path", "speaking_turns(user_audio_local_path) WHERE user_audio_local_path != ''", False),
    ("idx_question_items_log_qnum", "question_items(log_id, q_num)", True),
    ("idx_qitems_log_part_qnum", "question_items(log_id, part, q_num, is_correct)", False),
    ("idx_qitems_wrong_or_guessed_cover", "question_items(log_id, is_correct, is_guessed, agy_error_type, auto_error_type, (CASE WHEN TRIM(agy_diagnosis) != '' OR (TRIM(evidence_anchor_json) != '' AND TRIM(evidence_anchor_json) != '{}') THEN 1 ELSE 0 END)) WHERE is_correct = 0 OR is_guessed = 1", False),
    ("idx_clips_mastered_date", "study_clips(is_mastered, created_at DESC, id DESC)", False),
    ("idx_clips_mastered_priority_date", "study_clips(is_mastered, priority DESC, created_at DESC, id DESC)", False),
    ("idx_clips_skill_source", "study_clips(skill, source_test)", False),
    ("idx_clips_loop_summary_cover", "study_clips(is_mastered, recall_streak, last_recalled_at, mastered_at, updated_at)", False),
    ("idx_raw_captures_status_created", "raw_captures(status, created_at DESC, id DESC)", False),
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
    ("idx_obs_audio_events_ts", "obs_audio_events(ts)", False),
    ("idx_obs_audio_events_session_ts", "obs_audio_events(session_id, ts)", False),
    ("idx_obs_audio_events_entity_ts", "obs_audio_events(entity_type, entity_id, ts)", False),
    ("idx_speaking_audio_takes_turn", "speaking_audio_takes(speaking_turn_id, take_index)", False),
    ("idx_speaking_audio_takes_drill", "speaking_audio_takes(review_drill_id, take_index)", False),
    ("idx_speaking_audio_takes_session", "speaking_audio_takes(speaking_session_id, created_at)", False),
    ("idx_obs_capture_runs_ts", "obs_capture_runs(ts)", False),
    ("idx_obs_capture_runs_outcome_ts", "obs_capture_runs(outcome, ts)", False),
    ("idx_obs_capture_runs_fingerprint", "obs_capture_runs(capture_fingerprint)", False),
    ("idx_obs_capture_runs_raw_capture", "obs_capture_runs(raw_capture_id) WHERE raw_capture_id IS NOT NULL", False),
    ("idx_obs_capture_runs_session", "obs_capture_runs(session_id, ts)", False),
    ("idx_obs_capture_runs_group", "obs_capture_runs(attempt_group_id) WHERE attempt_group_id IS NOT NULL", False),
    ("idx_obs_perf_samples_kind_metric_ts", "obs_perf_samples(sample_kind, metric_name, ts)", False),
    ("idx_obs_perf_samples_ts", "obs_perf_samples(ts)", False),
    ("idx_review_drills_log", "review_drills(log_id, sort_order, id) WHERE log_id IS NOT NULL", False),
    ("idx_review_drills_writing", "review_drills(writing_submission_id, sort_order, id) WHERE writing_submission_id IS NOT NULL", False),
    ("idx_review_drills_speaking", "review_drills(speaking_session_id, sort_order, id) WHERE speaking_session_id IS NOT NULL", False),
    ("idx_review_drills_qitem", "review_drills(question_item_id) WHERE question_item_id IS NOT NULL", False),
    ("idx_review_drills_sturn", "review_drills(speaking_turn_id) WHERE speaking_turn_id IS NOT NULL", False),
)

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
    ts = datetime.now(timezone.utc).strftime("%Y%m%dT%H%M%S%fZ")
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
    os.replace(tmp_path, backup_path)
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
        WHERE trigger NOT LIKE 'speaking:%' AND entity_id = 0;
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


_AUTH_ID_KINDS = frozenset({"result", "report", "note", "record", "exam", "attempt"})
_GENERIC_ATTEMPT_TOKENS = frozenset({
    "latest", "index", "list", "answer", "result", "report", "analysis", "detail",
    "practice", "test", "mock", "newmock", "paper", "practical", "end", "lyric",
    "part1", "part2", "part3", "part23", "task1", "task2", "null", "undefined",
})
_STRONG_AUTH_QUERY_KEYS = (
    "testResultId", "test_result_id", "resultId", "result_id",
    "reportId", "report_id", "recordId", "record_id",
    "examId", "exam_id", "attemptId", "attempt_id",
    "writingNoteId", "writing_note_id",
)
_AUTH_TEST_QUERY_ROUTE_TOKENS = ("/result", "/report", "/answer", "/analysis", "/detail")
_AUTH_PATH_SEGMENTS = frozenset({"report", "result", "analysis", "detail"})
_SPEAKING_RECORD_FILENAME_RE = re.compile(r"ieltsrecord_\d{10,}", re.IGNORECASE)
_STATIC_MEDIA_EXTENSIONS = (
    ".mp3", ".m4a", ".wav", ".aac", ".ogg", ".webm", ".mp4",
    ".png", ".jpg", ".jpeg", ".webp", ".gif", ".svg", ".bmp",
)
_VOLATILE_SIGNED_QUERY_KEYS = frozenset({
    "expires", "expire", "signature", "sig", "sign", "ossaccesskeyid", "accesskeyid",
    "security-token", "security_token", "auth_key", "auth", "token", "access_token",
    "e", "t", "_t", "ts", "timestamp", "nonce", "rnd", "_", "spm", "from", "ref",
    "v", "ver", "version", "policy", "key-pair-id", "response-content-disposition",
    "x-oss-signature", "x-oss-expires", "x-oss-access-key-id", "x-oss-security-token",
})
_SKILL_TOKEN_MAP = {
    "listening": "listening", "listen": "listening",
    "reading": "reading", "read": "reading",
    "writing": "writing", "write": "writing",
    "speaking": "speaking", "speak": "speaking",
}


def _fnv1a64_hex(text: str) -> str:
    h = 0xCBF29CE484222325
    for b in text.encode("utf-8"):
        h = ((h ^ b) * 0x00000100000001B3) & 0xFFFFFFFFFFFFFFFF
    return f"{h:016x}"


def _clean_id_segment(raw: str) -> str:
    s = (raw or "").strip().lower()
    while s.endswith("/"):
        s = s[:-1]
    for suffix in (".html.json", ".html", ".json"):
        if s.endswith(suffix):
            s = s[: -len(suffix)]
            break
    return s.strip()


def _normalize_lookup_fingerprint(raw: str) -> str:
    trimmed = (raw or "").strip()
    if not trimmed:
        return ""
    parts = trimmed.split(":")
    if len(parts) < 4:
        return _clean_id_segment(trimmed)
    provider = parts[0].strip().lower()
    skill = parts[1].strip().lower()
    kind = parts[2].strip().lower()
    if not provider or not skill or not kind:
        return trimmed
    norm_parts = [provider, skill, kind, _clean_id_segment(parts[3])]
    if len(parts) > 4:
        norm_parts.extend(_clean_id_segment(p) for p in parts[4:])
    return ":".join(norm_parts)


def _valid_attempt_token(raw: str | None) -> str | None:
    norm = _clean_id_segment(raw or "")
    if not norm or norm in _GENERIC_ATTEMPT_TOKENS:
        return None
    return norm


def _authoritative_id_from_fingerprint(fingerprint: str, expected_skill: str | None) -> str | None:
    norm = _normalize_lookup_fingerprint(fingerprint)
    if not norm:
        return None
    parts = norm.split(":")
    if len(parts) < 4 or parts[2] not in _AUTH_ID_KINDS:
        return None
    if expected_skill is not None and _SKILL_TOKEN_MAP.get(parts[1]) != expected_skill:
        return None
    return _valid_attempt_token(parts[3])


def _authoritative_id_from_url(source_url: str) -> str | None:
    trimmed = (source_url or "").strip()
    if not trimmed:
        return None
    try:
        parsed = urlsplit(trimmed)
    except ValueError:
        return None
    lower_path = parsed.path.lower()
    query_items = parse_qsl(parsed.query, keep_blank_values=True)
    if query_items:
        for key in _STRONG_AUTH_QUERY_KEYS:
            key_lower = key.lower()
            for qk, qv in query_items:
                if qk.lower() == key_lower:
                    tok = _valid_attempt_token(qv)
                    if tok is not None:
                        return tok
                    break
        if any(route_tok in lower_path for route_tok in _AUTH_TEST_QUERY_ROUTE_TOKENS):
            for qk, qv in query_items:
                if qk.lower() == "test":
                    tok = _valid_attempt_token(qv)
                    if tok is not None and len(tok) >= 5 and tok.isascii() and tok.isdigit():
                        return tok
                    break
    segs = [s for s in lower_path.split("/") if s]
    for idx in range(len(segs) - 1):
        if segs[idx] in _AUTH_PATH_SEGMENTS:
            tok = _valid_attempt_token(segs[idx + 1])
            if tok is not None:
                return tok
    return None


def _authoritative_record_key(
    fingerprint: str, source_url: str, skill: str, task_type: str | None = None
) -> str:
    auth_id = _authoritative_id_from_fingerprint(fingerprint, skill) or _authoritative_id_from_url(source_url)
    if not auth_id:
        return ""
    if skill == "writing":
        if task_type:
            return f"writing:rec:{auth_id}:{task_type}"
        parts = _normalize_lookup_fingerprint(fingerprint).split(":")
        for seg in parts[4:]:
            if seg in ("task1", "task2"):
                return f"writing:rec:{auth_id}:{seg}"
    return f"{skill}:rec:{auth_id}"


def _normalize_answer_token(raw: str) -> str:
    trimmed = (raw or "").strip()
    if not trimmed:
        return ""
    out: list[str] = []
    pending_space = False
    for ch in trimmed:
        v = ord(ch)
        if v in (0x20, 0x09, 0x0A, 0x0D, 0x00A0, 0x3000):
            if out:
                pending_space = True
            continue
        if pending_space:
            out.append(" ")
            pending_space = False
        if v in (0x2018, 0x2019):
            out.append("'")
        elif v in (0x201C, 0x201D):
            out.append('"')
        elif v in (0x2013, 0x2014):
            out.append("-")
        elif 0x41 <= v <= 0x5A:
            out.append(chr(v + 32))
        elif v < 0x80:
            out.append(ch)
        else:
            out.append(ch.lower())
    return "".join(out)


def _objective_content_digest(skill: str, items_by_qnum: dict[int, tuple[str, str]]) -> str:
    if not items_by_qnum:
        return ""
    buf_parts = [f"obj|{skill}"]
    for q_num in sorted(items_by_qnum):
        if q_num > 0:
            u, c = items_by_qnum[q_num]
            buf_parts.append(f"{q_num}:{u}={c}")
    return _fnv1a64_hex("|".join(buf_parts))


def _canonical_speaking_audio_match_key(raw: str) -> str:
    trimmed = (raw or "").strip()
    if not trimmed:
        return ""
    m = _SPEAKING_RECORD_FILENAME_RE.search(trimmed)
    if m:
        return f"ieltsrecord:{m.group(0).lower()}"
    try:
        parsed = urlsplit(trimmed)
    except ValueError:
        return trimmed
    if not parsed.scheme and not parsed.netloc:
        return trimmed
    scheme = parsed.scheme.lower()
    host = (parsed.hostname or "").lower()
    port = parsed.port
    if (scheme == "https" and port == 443) or (scheme == "http" and port == 80):
        port = None
    netloc = f"{host}:{port}" if (host and port is not None) else host
    path = parsed.path
    while "//" in path:
        path = path.replace("//", "/")
    lower_path = path.lower()
    if any(lower_path.endswith(ext) for ext in _STATIC_MEDIA_EXTENSIONS) or _SPEAKING_RECORD_FILENAME_RE.search(lower_path):
        query = ""
    elif parsed.query:
        kept: list[tuple[str, str]] = []
        for k, v in parse_qsl(parsed.query, keep_blank_values=True):
            kl = k.strip().lower()
            if (
                not kl
                or kl.startswith("x-amz-")
                or kl.startswith("x-oss-")
                or kl.startswith("utm_")
                or kl in _VOLATILE_SIGNED_QUERY_KEYS
            ):
                continue
            kept.append((kl, v.strip()))
        kept.sort()
        query = urlencode(kept)
    else:
        query = ""
    normalized = urlunsplit((scheme, netloc, path, query, ""))
    return normalized or trimmed


V15_MIGRATION_COLUMNS: tuple[tuple[str, tuple[tuple[str, str], ...]], ...] = (
    (
        "practice_logs",
        (
            ("normalized_fingerprint", "TEXT NOT NULL DEFAULT ''"),
            ("authoritative_record_key", "TEXT NOT NULL DEFAULT ''"),
            ("content_digest", "TEXT NOT NULL DEFAULT ''"),
        ),
    ),
    (
        "writing_submissions",
        (
            ("normalized_fingerprint", "TEXT NOT NULL DEFAULT ''"),
            ("authoritative_record_key", "TEXT NOT NULL DEFAULT ''"),
        ),
    ),
    (
        "speaking_sessions",
        (
            ("normalized_fingerprint", "TEXT NOT NULL DEFAULT ''"),
            ("authoritative_record_key", "TEXT NOT NULL DEFAULT ''"),
        ),
    ),
    (
        "speaking_turns",
        (
            ("user_audio_match_key", "TEXT NOT NULL DEFAULT ''"),
        ),
    ),
)


def _apply_v15_upgrades_and_backfills(conn: sqlite3.Connection, tx_uv: int) -> None:
    added_any = False
    for table, cols in V15_MIGRATION_COLUMNS:
        existing_cols = {row[1].lower() for row in conn.execute(f"PRAGMA table_info({table});").fetchall()}
        if not existing_cols:
            continue
        for col_name, col_def in cols:
            if col_name not in existing_cols:
                conn.execute(f"ALTER TABLE {table} ADD COLUMN {col_name} {col_def};")
                added_any = True

    if tx_uv >= USER_VERSION and not added_any:
        return

    items_by_log: dict[int, dict[int, tuple[str, str]]] = {}
    for log_id, q_num, user_ans, correct_ans in conn.execute(
        "SELECT log_id, q_num, user_answer, correct_answer FROM question_items;"
    ).fetchall():
        q = int(q_num)
        if q > 0:
            items_by_log.setdefault(int(log_id), {})[q] = (
                _normalize_answer_token(user_ans or ""),
                _normalize_answer_token(correct_ans or ""),
            )

    log_updates: list[tuple[str, str, str, int]] = []
    for row_id, skill, fp, url in conn.execute(
        "SELECT id, skill, capture_fingerprint, source_url FROM practice_logs;"
    ).fetchall():
        rid = int(row_id)
        norm_fp = _normalize_lookup_fingerprint(fp or "")
        auth_key = _authoritative_record_key(fp or "", url or "", skill or "")
        digest = _objective_content_digest(skill or "", items_by_log.get(rid, {}))
        log_updates.append((norm_fp, auth_key, digest, rid))
    if log_updates:
        conn.executemany(
            "UPDATE practice_logs SET normalized_fingerprint = ?, authoritative_record_key = ?, content_digest = ? WHERE id = ?;",
            log_updates,
        )

    writing_updates: list[tuple[str, str, int]] = []
    for row_id, task_type, fp, url in conn.execute(
        "SELECT id, task_type, capture_fingerprint, source_url FROM writing_submissions;"
    ).fetchall():
        norm_fp = _normalize_lookup_fingerprint(fp or "")
        auth_key = _authoritative_record_key(fp or "", url or "", "writing", task_type or None)
        writing_updates.append((norm_fp, auth_key, int(row_id)))
    if writing_updates:
        conn.executemany(
            "UPDATE writing_submissions SET normalized_fingerprint = ?, authoritative_record_key = ? WHERE id = ?;",
            writing_updates,
        )

    speaking_updates: list[tuple[str, str, int]] = []
    for row_id, fp, url in conn.execute(
        "SELECT id, capture_fingerprint, source_url FROM speaking_sessions;"
    ).fetchall():
        norm_fp = _normalize_lookup_fingerprint(fp or "")
        auth_key = _authoritative_record_key(fp or "", url or "", "speaking")
        speaking_updates.append((norm_fp, auth_key, int(row_id)))
    if speaking_updates:
        conn.executemany(
            "UPDATE speaking_sessions SET normalized_fingerprint = ?, authoritative_record_key = ? WHERE id = ?;",
            speaking_updates,
        )

    turn_updates: list[tuple[str, int]] = []
    for row_id, audio_url in conn.execute(
        "SELECT id, user_audio_url FROM speaking_turns WHERE TRIM(user_audio_url) != '';"
    ).fetchall():
        match_key = _canonical_speaking_audio_match_key(audio_url or "")
        if match_key:
            turn_updates.append((match_key, int(row_id)))
    if turn_updates:
        conn.executemany(
            "UPDATE speaking_turns SET user_audio_match_key = ? WHERE id = ?;",
            turn_updates,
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
            for name, on_clause, unique in INDEX_DEFINITIONS:
                conn.execute(f"CREATE {'UNIQUE ' if unique else ''}INDEX IF NOT EXISTS {name} ON {on_clause};")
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
