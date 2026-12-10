from __future__ import annotations

import json
import os
import re
import sqlite3
import subprocess
import sys
from pathlib import Path
from typing import Any

import pytest

REPO_ROOT = Path(__file__).resolve().parent.parent
INIT_DB_SCRIPT = REPO_ROOT / "scripts" / "init_db.py"
CLI_BIN = REPO_ROOT / "app" / ".build" / "debug" / "ielts-cli"
FIXTURES_DIR = Path(__file__).resolve().parent / "fixtures"

EXPECTED_STUDY_CLIPS_COLUMNS: set[str] = {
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
}

EXPECTED_STUDY_CLIPS_INDEXES: set[str] = {
    "idx_clips_mastered_date",
    "idx_clips_mastered_priority_date",
    "idx_clips_skill_source",
}

LEGACY_V40_DDL = """
PRAGMA journal_mode = WAL;
PRAGMA foreign_keys = ON;

CREATE TABLE settings (
    key        TEXT PRIMARY KEY,
    value      TEXT NOT NULL,
    updated_at TEXT NOT NULL DEFAULT (datetime('now', 'localtime'))
);

CREATE TABLE writing_submissions (
    id            INTEGER PRIMARY KEY AUTOINCREMENT,
    task_type     TEXT NOT NULL CHECK (task_type IN ('task1','task2')),
    test_name     TEXT NOT NULL DEFAULT '',
    prompt_text   TEXT NOT NULL,
    image_path    TEXT NOT NULL DEFAULT '',
    essay_text    TEXT NOT NULL,
    word_count    INTEGER NOT NULL,
    duration_sec  INTEGER,
    status        TEXT NOT NULL DEFAULT 'submitted' CHECK (status IN ('submitted','graded')),
    band_overall  REAL,
    tr_score      REAL,
    cc_score      REAL,
    lr_score      REAL,
    gra_score     REAL,
    feedback_md   TEXT NOT NULL DEFAULT '',
    created_at    TEXT NOT NULL DEFAULT (datetime('now', 'localtime')),
    graded_at     TEXT
);

CREATE TABLE speaking_sessions (
    id             INTEGER PRIMARY KEY AUTOINCREMENT,
    practiced_date TEXT NOT NULL,
    topic_title    TEXT NOT NULL,
    duration_min   INTEGER,
    band_overall   REAL NOT NULL,
    fc_score       REAL NOT NULL,
    lr_score       REAL NOT NULL,
    gra_score      REAL NOT NULL,
    p_score        REAL NOT NULL,
    summary_md     TEXT NOT NULL DEFAULT '',
    created_at     TEXT NOT NULL DEFAULT (datetime('now', 'localtime'))
);

CREATE TABLE practice_logs (
    id                    INTEGER PRIMARY KEY AUTOINCREMENT,
    practiced_date        TEXT NOT NULL,
    skill                 TEXT NOT NULL CHECK (skill IN ('listening','reading','writing','speaking')),
    source_site           TEXT NOT NULL DEFAULT 'koolearn',
    test_name             TEXT NOT NULL,
    duration_min          INTEGER,
    raw_score             INTEGER,
    band_score            REAL NOT NULL,
    part_breakdown_json   TEXT NOT NULL DEFAULT '{}',
    criteria_json         TEXT NOT NULL DEFAULT '{}',
    notes                 TEXT NOT NULL DEFAULT '',
    writing_submission_id INTEGER REFERENCES writing_submissions(id) ON DELETE SET NULL,
    speaking_session_id   INTEGER REFERENCES speaking_sessions(id) ON DELETE SET NULL,
    created_at            TEXT NOT NULL DEFAULT (datetime('now', 'localtime'))
);

CREATE TABLE question_items (
    id                 INTEGER PRIMARY KEY AUTOINCREMENT,
    log_id             INTEGER NOT NULL REFERENCES practice_logs(id) ON DELETE CASCADE,
    q_num              INTEGER NOT NULL,
    part               INTEGER NOT NULL,
    question_type      TEXT NOT NULL DEFAULT '',
    question_text      TEXT NOT NULL DEFAULT '',
    user_answer        TEXT NOT NULL DEFAULT '',
    correct_answer     TEXT NOT NULL DEFAULT '',
    is_correct         INTEGER NOT NULL DEFAULT 0,
    is_guessed         INTEGER NOT NULL DEFAULT 0,
    transcript_excerpt TEXT NOT NULL DEFAULT '',
    auto_error_type    TEXT NOT NULL DEFAULT '',
    agy_error_type     TEXT NOT NULL DEFAULT '',
    agy_diagnosis      TEXT NOT NULL DEFAULT '',
    created_at         TEXT NOT NULL DEFAULT (datetime('now', 'localtime'))
);

CREATE TABLE raw_captures (
    id            INTEGER PRIMARY KEY AUTOINCREMENT,
    source_url    TEXT NOT NULL,
    page_title    TEXT NOT NULL DEFAULT '',
    skill_hint    TEXT NOT NULL DEFAULT 'unknown',
    payload_json  TEXT NOT NULL,
    status        TEXT NOT NULL DEFAULT 'pending' CHECK (status IN ('pending','parsed','failed')),
    linked_log_id INTEGER REFERENCES practice_logs(id) ON DELETE SET NULL,
    created_at    TEXT NOT NULL DEFAULT (datetime('now', 'localtime'))
);

CREATE TABLE speaking_turns (
    id                INTEGER PRIMARY KEY AUTOINCREMENT,
    session_id        INTEGER NOT NULL REFERENCES speaking_sessions(id) ON DELETE CASCADE,
    part              INTEGER NOT NULL CHECK (part IN (1,2,3)),
    turn_order        INTEGER NOT NULL,
    examiner_question TEXT NOT NULL,
    user_transcript   TEXT NOT NULL,
    turn_feedback     TEXT NOT NULL DEFAULT '',
    created_at        TEXT NOT NULL DEFAULT (datetime('now', 'localtime'))
);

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
    sort_order  INTEGER NOT NULL,
    skill       TEXT NOT NULL,
    title       TEXT NOT NULL,
    detail      TEXT NOT NULL DEFAULT '',
    target_path TEXT NOT NULL DEFAULT '',
    is_done     INTEGER NOT NULL DEFAULT 0,
    done_at     TEXT
);

CREATE INDEX idx_logs_skill_date ON practice_logs(skill, practiced_date DESC);
CREATE INDEX idx_qitems_log ON question_items(log_id, q_num);
CREATE INDEX idx_qitems_error ON question_items(auto_error_type, agy_error_type);
CREATE INDEX idx_sturns_session ON speaking_turns(session_id, part, turn_order);
"""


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


def _invoke_workbench_command(
    subcommand: str, payload: dict[str, Any], db_path: Path
) -> dict[str, Any]:
    assert CLI_BIN.exists(), f"Workbench core command executable not built yet: {CLI_BIN}"
    env = os.environ.copy()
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
        f"ielts-cli {subcommand} failed with code {result.returncode}\n"
        f"stdout: {result.stdout}\nstderr: {result.stderr}"
    )
    return json.loads(result.stdout)


def _invoke_workbench_cli_args(args: list[str], db_path: Path) -> dict[str, Any]:
    assert CLI_BIN.exists(), f"Workbench core command executable not built yet: {CLI_BIN}"
    env = os.environ.copy()
    env["IELTS_DB_PATH"] = str(db_path)
    result = subprocess.run(
        [str(CLI_BIN), *args],
        env=env,
        cwd=str(REPO_ROOT),
        capture_output=True,
        text=True,
        timeout=15,
    )
    assert result.returncode == 0, (
        f"ielts-cli {' '.join(args)} failed with code {result.returncode}\n"
        f"stdout: {result.stdout}\nstderr: {result.stderr}"
    )
    return json.loads(result.stdout)


def _seed_four_skill_database(db_path: Path, seed: dict[str, Any]) -> None:
    _run_init_db(db_path)
    with _open_connection(db_path) as conn:
        for log_key in ("listening_log", "reading_log"):
            log = seed[log_key]
            log_id = conn.execute(
                """
                INSERT INTO practice_logs (
                    practiced_date, skill, source_site, test_name, raw_score, band_score, capture_fingerprint
                )
                VALUES (?, ?, ?, ?, ?, ?, ?);
                """,
                (
                    log["practiced_date"],
                    log["skill"],
                    log["source_site"],
                    log["test_name"],
                    log["raw_score"],
                    log["band_score"],
                    log.get("capture_fingerprint", ""),
                ),
            ).lastrowid
            for item in log["items"]:
                conn.execute(
                    """
                    INSERT INTO question_items (
                        log_id, q_num, part, user_answer, correct_answer,
                        is_correct, is_guessed, auto_error_type, agy_error_type
                    )
                    VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?);
                    """,
                    (
                        log_id,
                        item["q_num"],
                        item["part"],
                        "answer" if item["is_correct"] else "wrong",
                        "answer",
                        item["is_correct"],
                        item["is_guessed"],
                        item["auto_error_type"],
                        item["agy_error_type"],
                    ),
                )

        for essay in seed["writing_submissions"]:
            sub_id = conn.execute(
                """
                INSERT INTO writing_submissions (
                    task_type, test_name, prompt_text, essay_text, word_count,
                    status, band_overall, tr_score, cc_score, lr_score, gra_score,
                    capture_fingerprint
                )
                VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?);
                """,
                (
                    essay["task_type"],
                    essay["test_name"],
                    essay["prompt_text"],
                    essay["essay_text"],
                    essay["word_count"],
                    essay["status"],
                    essay["band_overall"],
                    essay["tr_score"],
                    essay["cc_score"],
                    essay["lr_score"],
                    essay["gra_score"],
                    essay.get("capture_fingerprint", ""),
                ),
            ).lastrowid
            if essay["status"] == "graded" and essay["band_overall"] is not None:
                conn.execute(
                    """
                    INSERT INTO practice_logs (
                        practiced_date, skill, source_site, test_name, band_score, writing_submission_id
                    )
                    VALUES (?, 'writing', 'koolearn', ?, ?, ?);
                    """,
                    (essay["practiced_date"], essay["test_name"], essay["band_overall"], sub_id),
                )

        for session in seed["speaking_sessions"]:
            session_id = conn.execute(
                """
                INSERT INTO speaking_sessions (
                    practiced_date, topic_title, duration_min, band_overall,
                    fc_score, lr_score, gra_score, p_score, summary_md
                )
                VALUES (?, ?, ?, ?, ?, ?, ?, ?, '');
                """,
                (
                    session["practiced_date"],
                    session["topic_title"],
                    session["duration_min"],
                    session["band_overall"],
                    session["fc_score"],
                    session["lr_score"],
                    session["gra_score"],
                    session["p_score"],
                ),
            ).lastrowid
            conn.execute(
                """
                INSERT INTO practice_logs (
                    practiced_date, skill, source_site, test_name, band_score, speaking_session_id
                )
                VALUES (?, 'speaking', 'agy_voice', ?, ?, ?);
                """,
                (
                    session["practiced_date"],
                    session["topic_title"],
                    session["band_overall"],
                    session_id,
                ),
            )
        conn.commit()


class TestStudyClipsSchemaAndMigration:
    def test_fresh_initialization_creates_study_clips_table_indexes_and_fingerprint_columns(
        self, tmp_path: Path
    ) -> None:
        db_path = tmp_path / "ielts.db"
        _run_init_db(db_path)

        with _open_connection(db_path) as conn:
            tables = {
                row[0]
                for row in conn.execute(
                    "SELECT name FROM sqlite_master WHERE type='table' AND name NOT LIKE 'sqlite_%';"
                ).fetchall()
            }
            assert "study_clips" in tables

            clip_columns = {
                row[1] for row in conn.execute("PRAGMA table_info(study_clips);").fetchall()
            }
            assert clip_columns == EXPECTED_STUDY_CLIPS_COLUMNS

            indexes = {
                row[0]
                for row in conn.execute(
                    "SELECT name FROM sqlite_master WHERE type='index' AND name NOT LIKE 'sqlite_%';"
                ).fetchall()
            }
            assert EXPECTED_STUDY_CLIPS_INDEXES.issubset(indexes), (
                f"Missing study_clips indexes: {EXPECTED_STUDY_CLIPS_INDEXES - indexes}"
            )

            log_columns = {
                row[1] for row in conn.execute("PRAGMA table_info(practice_logs);").fetchall()
            }
            writing_columns = {
                row[1] for row in conn.execute("PRAGMA table_info(writing_submissions);").fetchall()
            }
            assert "capture_fingerprint" in log_columns
            assert "capture_fingerprint" in writing_columns

            cursor = conn.execute(
                """
                INSERT INTO study_clips (selected_text, context_sentence)
                VALUES ('ubiquitous', 'Sensors are now ubiquitous in cities.');
                """
            )
            clip_id = cursor.lastrowid
            row = conn.execute(
                """
                SELECT highlight_start, highlight_end, note, meaning, priority, skill, source_test, source_url,
                       is_mastered, mastered_at, recall_streak, last_recalled_at, created_at, updated_at
                FROM study_clips WHERE id = ?;
                """,
                (clip_id,),
            ).fetchone()
            assert row is not None
            assert row[0] == 0
            assert row[1] == 0
            assert row[2] == ""
            assert row[3] == ""
            assert row[4] == 0
            assert row[5] == "reading"
            assert row[6] == ""
            assert row[7] == ""
            assert row[8] == 0
            assert row[9] is None
            assert row[10] == 0
            assert row[11] is None
            assert row[12]
            assert row[13]

    def test_study_clips_constraint_rejects_invalid_skill_values(self, tmp_path: Path) -> None:
        db_path = tmp_path / "ielts.db"
        _run_init_db(db_path)

        with _open_connection(db_path) as conn:
            for valid_skill in ("listening", "reading", "writing", "speaking"):
                conn.execute(
                    """
                    INSERT INTO study_clips (selected_text, context_sentence, skill)
                    VALUES (?, ?, ?);
                    """,
                    (f"term_{valid_skill}", f"Context for {valid_skill} clip.", valid_skill),
                )
            conn.commit()

            for invalid_skill in ("grammar", "vocabulary", "READING", ""):
                with pytest.raises(sqlite3.IntegrityError):
                    conn.execute(
                        """
                        INSERT INTO study_clips (selected_text, context_sentence, skill)
                        VALUES ('invalid', 'Invalid skill test sentence.', ?);
                        """,
                        (invalid_skill,),
                    )

    def test_legacy_database_migrates_idempotently_and_preserves_existing_records(
        self, tmp_path: Path
    ) -> None:
        db_path = tmp_path / "legacy_v40.db"
        with _open_connection(db_path) as conn:
            conn.executescript(LEGACY_V40_DDL)
            conn.execute(
                "INSERT INTO settings (key, value) VALUES ('return_date', '2027-04-10'), ('schema_version', '4.0');"
            )
            sub_id = conn.execute(
                """
                INSERT INTO writing_submissions (
                    task_type, test_name, prompt_text, essay_text, word_count, status, band_overall
                )
                VALUES ('task2', '剑18 Test 2', 'Transit prompt', 'Existing essay body', 260, 'graded', 6.5);
                """
            ).lastrowid
            log_id = conn.execute(
                """
                INSERT INTO practice_logs (
                    practiced_date, skill, source_site, test_name, raw_score, band_score, writing_submission_id
                )
                VALUES ('2026-12-02', 'listening', 'koolearn', '剑18 Test 1', 26, 6.5, NULL),
                       ('2026-12-03', 'writing', 'koolearn', '剑18 Test 2', NULL, 6.5, ?);
                """,
                (sub_id,),
            ).lastrowid
            first_log_id = log_id - 1
            conn.execute(
                """
                INSERT INTO question_items (log_id, q_num, part, user_answer, correct_answer, is_correct)
                VALUES (?, 4, 1, '', 'suitcases', 0);
                """,
                (first_log_id,),
            )
            conn.commit()

        # Run migration twice to guarantee idempotency
        _run_init_db(db_path)
        _run_init_db(db_path)

        with _open_connection(db_path) as conn:
            tables = {
                row[0]
                for row in conn.execute(
                    "SELECT name FROM sqlite_master WHERE type='table' AND name NOT LIKE 'sqlite_%';"
                ).fetchall()
            }
            assert "study_clips" in tables
            clip_columns = {
                row[1] for row in conn.execute("PRAGMA table_info(study_clips);").fetchall()
            }
            assert clip_columns == EXPECTED_STUDY_CLIPS_COLUMNS

            indexes = {
                row[0]
                for row in conn.execute(
                    "SELECT name FROM sqlite_master WHERE type='index' AND name NOT LIKE 'sqlite_%';"
                ).fetchall()
            }
            assert EXPECTED_STUDY_CLIPS_INDEXES.issubset(indexes)

            log_columns = {
                row[1] for row in conn.execute("PRAGMA table_info(practice_logs);").fetchall()
            }
            writing_columns = {
                row[1] for row in conn.execute("PRAGMA table_info(writing_submissions);").fetchall()
            }
            assert "capture_fingerprint" in log_columns
            assert "capture_fingerprint" in writing_columns

            # Verify existing user data survived completely intact with default empty fingerprint
            assert conn.execute(
                "SELECT value FROM settings WHERE key = 'return_date';"
            ).fetchone() == ("2027-04-10",)

            logs = conn.execute(
                "SELECT test_name, band_score, capture_fingerprint FROM practice_logs ORDER BY id ASC;"
            ).fetchall()
            assert logs == [
                ("剑18 Test 1", 6.5, ""),
                ("剑18 Test 2", 6.5, ""),
            ]

            essays = conn.execute(
                "SELECT test_name, essay_text, capture_fingerprint FROM writing_submissions;"
            ).fetchall()
            assert essays == [("剑18 Test 2", "Existing essay body", "")]

            qitems = conn.execute(
                "SELECT q_num, correct_answer FROM question_items;"
            ).fetchall()
            assert qitems == [(4, "suitcases")]

    def test_legacy_study_clips_without_meaning_migrates_non_destructively_and_preserves_notes(
        self, tmp_path: Path
    ) -> None:
        db_path = tmp_path / "legacy_study_clips_no_meaning.db"
        with _open_connection(db_path) as conn:
            conn.executescript(
                """
                PRAGMA journal_mode = WAL;
                PRAGMA foreign_keys = ON;
                CREATE TABLE study_clips (
                    id                INTEGER PRIMARY KEY AUTOINCREMENT,
                    selected_text     TEXT NOT NULL,
                    context_sentence  TEXT NOT NULL,
                    highlight_start   INTEGER NOT NULL DEFAULT 0,
                    highlight_end     INTEGER NOT NULL DEFAULT 0,
                    note              TEXT NOT NULL DEFAULT '',
                    skill             TEXT NOT NULL DEFAULT 'reading'
                                      CHECK (skill IN ('listening','reading','writing','speaking')),
                    source_test       TEXT NOT NULL DEFAULT '',
                    source_url        TEXT NOT NULL DEFAULT '',
                    is_mastered       INTEGER NOT NULL DEFAULT 0,
                    mastered_at       TEXT,
                    created_at        TEXT NOT NULL DEFAULT (datetime('now', 'localtime')),
                    updated_at        TEXT NOT NULL DEFAULT (datetime('now', 'localtime'))
                );
                """
            )
            conn.execute(
                """
                INSERT INTO study_clips (selected_text, context_sentence, highlight_start, highlight_end, note, skill, source_test)
                VALUES
                    ('capable', 'Increasingly capable machines are reshaping work.', 13, 20, '易和 capital 混淆\n注意读音', 'reading', '剑16 Test 1 Passage 3'),
                    ('virtuous', 'Happiness could be achieved by leading a virtuous life.', 41, 49, '', 'listening', '剑16 Test 1 Part 4');
                """
            )
            conn.commit()

        # Swift DatabaseManager migration path (via ielts-cli) runs idempotently without init_db.py
        listed = _invoke_workbench_command(
            "clip-list",
            {"mastered": "all", "skill": None, "source_test": None},
            db_path,
        )
        assert listed["total_count"] == 2
        by_term = {c["selected_text"]: c for c in listed["clips"]}
        assert by_term["capable"]["note"] == "易和 capital 混淆\n注意读音"
        assert by_term["capable"]["meaning"] == ""
        assert by_term["virtuous"]["note"] == ""
        assert by_term["virtuous"]["meaning"] == ""
        assert by_term["capable"]["priority"] == 0
        assert by_term["virtuous"]["priority"] == 0

        # Python init_db.py migration path is equally idempotent and non-destructive
        _run_init_db(db_path)
        _run_init_db(db_path)
        with _open_connection(db_path) as conn:
            cols = {row[1] for row in conn.execute("PRAGMA table_info(study_clips);").fetchall()}
            assert cols == EXPECTED_STUDY_CLIPS_COLUMNS
            rows = conn.execute(
                "SELECT selected_text, note, meaning, priority FROM study_clips ORDER BY id ASC;"
            ).fetchall()
            assert rows == [
                ("capable", "易和 capital 混淆\n注意读音", "", 0),
                ("virtuous", "", "", 0),
            ]

    def test_swift_database_manager_migrates_legacy_v6_study_clips_without_priority_idempotently(
        self, tmp_path: Path
    ) -> None:
        db_path = tmp_path / "legacy_v6_swift_priority_migration.db"
        _run_init_db(db_path)

        # Simulate an existing v6.0 DB (user_version=600) whose study_clips lacks priority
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
                    note, meaning, skill, source_test, recall_streak, last_recalled_at
                )
                VALUES (
                    'excavated',
                    'Archaeologists excavated the monument in 1924.',
                    15, 24,
                    '个人笔记保留',
                    'v. 发掘、出土',
                    'reading',
                    '剑16 Test 1 Passage 2',
                    2,
                    '2026-12-01 09:00:00'
                );
                PRAGMA user_version = 600;
                """
            )
            conn.commit()

        # Swift DatabaseManager opens the v6.0 DB directly and must add priority + index without losing data
        listed = _invoke_workbench_command(
            "clip-list",
            {"mastered": "all", "skill": None, "source_test": None},
            db_path,
        )
        assert listed["total_count"] == 1
        clip = listed["clips"][0]
        assert clip["selected_text"] == "excavated"
        assert clip["note"] == "个人笔记保留"
        assert clip["meaning"] == "v. 发掘、出土"
        assert clip["priority"] == 0
        assert clip["recall_streak"] == 2
        assert clip["last_recalled_at"] == "2026-12-01 09:00:00"

        with _open_connection(db_path) as conn:
            cols = {row[1] for row in conn.execute("PRAGMA table_info(study_clips);").fetchall()}
            assert cols == EXPECTED_STUDY_CLIPS_COLUMNS
            indexes = {
                row[0]
                for row in conn.execute(
                    "SELECT name FROM sqlite_master WHERE type='index' AND name NOT LIKE 'sqlite_%';"
                ).fetchall()
            }
            assert "idx_clips_mastered_priority_date" in indexes
            for invalid_priority in (-1, 4):
                with pytest.raises(sqlite3.IntegrityError):
                    conn.execute(
                        "UPDATE study_clips SET priority = ? WHERE id = 1;",
                        (invalid_priority,),
                    )


class TestStudyClipsStorageAndDeduplication:
    def test_unified_clip_upsert_stores_word_phrase_clause_and_full_sentence(
        self, tmp_path: Path
    ) -> None:
        db_path = tmp_path / "ielts.db"
        _run_init_db(db_path)
        fixture = json.loads(
            (FIXTURES_DIR / "study_clips_sample.json").read_text(encoding="utf-8")
        )

        created_ids: list[int] = []
        for entry in fixture["clips"]:
            payload = {
                "selected_text": entry["selected_text"],
                "context_sentence": entry["context_sentence"],
                "highlight_start": entry["highlight_start"],
                "highlight_end": entry["highlight_end"],
                "note": entry["note"],
                "skill": entry["skill"],
                "source_test": entry["source_test"],
                "source_url": entry["source_url"],
            }
            resp = _invoke_workbench_command("clip-upsert", payload, db_path)
            assert resp["inserted"] is True
            assert isinstance(resp["id"], int) and resp["id"] > 0
            created_ids.append(resp["id"])

            clip = resp["clip"]
            assert clip["id"] == resp["id"]
            assert clip["selected_text"] == entry["selected_text"]
            assert clip["context_sentence"] == entry["context_sentence"]
            assert clip["highlight_start"] == entry["highlight_start"]
            assert clip["highlight_end"] == entry["highlight_end"]
            assert (
                clip["context_sentence"][clip["highlight_start"] : clip["highlight_end"]]
                == entry["selected_text"]
            )
            assert clip["note"] == entry["note"]
            assert clip["meaning"] == ""
            assert clip["skill"] == entry["skill"]
            assert clip["source_test"] == entry["source_test"]
            assert clip["source_url"] == entry["source_url"]
            assert clip["is_mastered"] is False
            assert clip["mastered_at"] is None
            assert clip["created_at"]
            assert clip["updated_at"]

        assert len(set(created_ids)) == len(fixture["clips"])
        with _open_connection(db_path) as conn:
            row_count = conn.execute("SELECT COUNT(*) FROM study_clips;").fetchone()[0]
            assert row_count == len(fixture["clips"])

    def test_invalid_or_zero_highlight_offsets_fall_back_to_exact_substring_match(
        self, tmp_path: Path
    ) -> None:
        db_path = tmp_path / "ielts.db"
        _run_init_db(db_path)
        fixture = json.loads(
            (FIXTURES_DIR / "study_clips_sample.json").read_text(encoding="utf-8")
        )

        for case in fixture["fallback_offset_cases"]:
            resp = _invoke_workbench_command(
                "clip-upsert",
                {
                    "selected_text": case["selected_text"],
                    "context_sentence": case["context_sentence"],
                    "highlight_start": case["highlight_start"],
                    "highlight_end": case["highlight_end"],
                    "note": case["note"],
                    "skill": case["skill"],
                    "source_test": case["source_test"],
                    "source_url": case["source_url"],
                },
                db_path,
            )
            assert resp["inserted"] is True
            clip = resp["clip"]
            assert clip["highlight_start"] == case["expected_start"], (
                f"{case['label']}: expected start {case['expected_start']}, got {clip['highlight_start']}"
            )
            assert clip["highlight_end"] == case["expected_end"], (
                f"{case['label']}: expected end {case['expected_end']}, got {clip['highlight_end']}"
            )
            assert (
                clip["context_sentence"][clip["highlight_start"] : clip["highlight_end"]]
                == case["selected_text"]
            )

    def test_duplicate_normalized_clip_updates_nonempty_note_and_preserves_existing_note_when_blank(
        self, tmp_path: Path
    ) -> None:
        db_path = tmp_path / "ielts.db"
        _run_init_db(db_path)

        sentence = "Smartphone sensors have become ubiquitous in modern urban infrastructure monitoring."
        first = _invoke_workbench_command(
            "clip-upsert",
            {
                "selected_text": "ubiquitous",
                "context_sentence": sentence,
                "highlight_start": 31,
                "highlight_end": 41,
                "note": "adj. 无处不在的",
                "skill": "reading",
                "source_test": "剑18 Test 1",
                "source_url": "/ielts/read/answer/?id=18101",
            },
            db_path,
        )
        assert first["inserted"] is True
        first_id = first["id"]

        # Re-upsert same (context_sentence, selected_text) with outer spaces & uppercase + empty note
        second = _invoke_workbench_command(
            "clip-upsert",
            {
                "selected_text": "  UBIQUITOUS  ",
                "context_sentence": f"  {sentence.upper()}  ",
                "highlight_start": 0,
                "highlight_end": 0,
                "note": "",
                "skill": "reading",
                "source_test": "剑18 Test 1",
                "source_url": "/ielts/read/answer/?id=18101",
            },
            db_path,
        )
        assert second["inserted"] is False
        assert second["id"] == first_id
        assert second["clip"]["note"] == "adj. 无处不在的"

        # Re-upsert again with non-empty updated note -> overwrites note without creating duplicate row
        third = _invoke_workbench_command(
            "clip-upsert",
            {
                "selected_text": "Ubiquitous",
                "context_sentence": sentence,
                "highlight_start": 31,
                "highlight_end": 41,
                "note": "adj. 无处不在的；同义替换 prevalent / pervasive",
                "skill": "reading",
                "source_test": "剑18 Test 1",
                "source_url": "/ielts/read/answer/?id=18101",
            },
            db_path,
        )
        assert third["inserted"] is False
        assert third["id"] == first_id
        assert third["clip"]["note"] == "adj. 无处不在的；同义替换 prevalent / pervasive"

        with _open_connection(db_path) as conn:
            assert conn.execute("SELECT COUNT(*) FROM study_clips;").fetchone()[0] == 1

    def test_swift_post_processing_snaps_boundary_slips_on_display_and_upsert(
        self, tmp_path: Path
    ) -> None:
        db_path = tmp_path / "post_process_clips.db"
        _run_init_db(db_path)

        instinct_sentence = (
            "Alternative explorations – where experimentation and human instinct lead to progress "
            "and new ideas – are effectively discouraged."
        )
        deterred_sentence = (
            "Meanwhile, staff are deterred from experimenting and using their own 33, "
            "and are therefore prevented from achieving innovation."
        )
        quote_sentence = (
            "'One way of learning about a job is \"legitimate peripheral participation\" – "
            "a novice stands next to experts and learns by observation."
        )

        # 1. Display-time post-processing cleans legacy stored slips without requiring DB mutation
        display_cases = [
            ("instinct l", instinct_sentence, 59, 69, "instinct", 59, 67),
            ("n instinct", instinct_sentence, 57, 67, "instinct", 59, 67),
            ("n instinct l", instinct_sentence, 57, 69, "instinct", 59, 67),
            ("instinc", instinct_sentence, 59, 66, "instinct", 59, 67),
            ("deterred fro", deterred_sentence, 21, 33, "deterred from", 21, 34),
            ("innovation.", deterred_sentence, 116, 127, "innovation", 116, 126),
            ('"legitimate peripheral', quote_sentence, 36, 58, "legitimate peripheral", 37, 58),
            (
                '"legitimate peripheral participation"',
                quote_sentence,
                36,
                73,
                '"legitimate peripheral participation"',
                36,
                73,
            ),
        ]
        for raw_sel, sent, raw_s, raw_e, exp_sel, exp_s, exp_e in display_cases:
            resolved = _invoke_workbench_command(
                "clip-resolve-display",
                {
                    "selected_text": raw_sel,
                    "context_sentence": sent,
                    "highlight_start": raw_s,
                    "highlight_end": raw_e,
                },
                db_path,
            )
            assert resolved["selected_text"] == exp_sel, (
                f"{raw_sel!r}: expected {exp_sel!r}, got {resolved['selected_text']!r}"
            )
            assert resolved["highlight_start"] == exp_s
            assert resolved["highlight_end"] == exp_e
            assert sent[exp_s:exp_e] == exp_sel

        # 2. Write-time post-processing normalizes slips before dedup & persistence
        first = _invoke_workbench_command(
            "clip-upsert",
            {
                "selected_text": "instinct l",
                "context_sentence": instinct_sentence,
                "highlight_start": 59,
                "highlight_end": 69,
                "note": "n. 本能、直觉",
                "skill": "reading",
                "source_test": "剑16 Test 1 Passage 3",
                "source_url": "/ielts/read/answer/?id=4219",
            },
            db_path,
        )
        assert first["inserted"] is True
        assert first["clip"]["selected_text"] == "instinct"
        assert first["clip"]["highlight_start"] == 59
        assert first["clip"]["highlight_end"] == 67

        # Re-clipping clean "instinct" in the same sentence deduplicates onto the same row
        second = _invoke_workbench_command(
            "clip-upsert",
            {
                "selected_text": "instinct",
                "context_sentence": instinct_sentence,
                "highlight_start": 59,
                "highlight_end": 67,
                "note": "n. 本能、直觉（同义替换 intuition）",
                "skill": "reading",
                "source_test": "剑16 Test 1 Passage 3",
                "source_url": "/ielts/read/answer/?id=4219",
            },
            db_path,
        )
        assert second["inserted"] is False
        assert second["id"] == first["id"]
        assert second["clip"]["selected_text"] == "instinct"
        assert second["clip"]["note"] == "n. 本能、直觉（同义替换 intuition）"

    def test_macos_dictionary_phonetic_parser_handles_noad_ode_bilingual_and_inflections(
        self, tmp_path: Path
    ) -> None:
        db_path = tmp_path / "phonetic_dummy.db"
        _run_init_db(db_path)

        cases = [
            # NOAD US diacriticals -> standard IPA (takes primary variant before comma)
            (
                "noad_instinct",
                "instinct",
                "instinct in·stinctnoun | ˈinstiNG(k)t, ˈinztiNG(k)t, ˈinstiNGk(t) | an innate pattern",
                "en-GB",
                "/ˈɪnstɪŋ(k)t/",
                "noad_to_ipa",
            ),
            (
                "noad_innovation",
                "innovation",
                "innovation in·no·va·tion | ˌinəˈvāSHən | noun the action or process of innovating",
                "en-GB",
                "/ˌɪnəˈveɪʃən/",
                "noad_to_ipa",
            ),
            (
                "noad_intuition",
                "intuition",
                "intuition in·tu·i·tion | ˌinto͞oˈiSHən | noun the ability to understand something",
                "en-GB",
                "/ˌɪntuːˈɪʃən/",
                "noad_to_ipa",
            ),
            (
                "noad_redundancy",
                "redundancy",
                "redundancy re·dun·dan·cy | rəˈdənd(ə)n(t)sē | noun (plural redundancies)",
                "en-GB",
                "/rəˈdʌnd(ə)n(t)si/",
                "noad_to_ipa",
            ),
            (
                "noad_underneath_stressed_vs_unstressed_schwa",
                "underneath",
                "underneath un·der·neath | ˌəndərˈnēTH | preposition 1 situated directly below",
                "en-GB",
                "/ˌʌndərˈniːθ/",
                "noad_to_ipa",
            ),
            (
                "noad_inflected_deterred",
                "deterred",
                "deter de·ter | dəˈtər | verb (deters) (, deterring | dəˈtəriNG |) (, deterred | dəˈtərd, dēˈtərd |) [with object]",
                "en-GB",
                "/dəˈtɜːrd/",
                "noad_to_ipa",
            ),
            # Oxford Dictionary of English (British) native IPA preserved verbatim
            (
                "ode_british_ipa",
                "novice",
                "novice | ˈnɒvɪs | noun a person new to and inexperienced in a job or situation.",
                "en-GB",
                "/ˈnɒvɪs/",
                "ipa",
            ),
            # Oxford Simplified Chinese - English bilingual BrE / NAmE IPA selection
            (
                "bilingual_prefers_bre",
                "schedule",
                "schedule BrE /ˈʃɛdjuːl/ NAmE /ˈskɛdʒuːl/ noun 时间表",
                "en-GB",
                "/ˈʃɛdjuːl/",
                "ipa",
            ),
            (
                "bilingual_prefers_name_for_us",
                "schedule",
                "schedule BrE /ˈʃɛdjuːl/ NAmE /ˈskɛdʒuːl/ noun 时间表",
                "en-US",
                "/ˈskɛdʒuːl/",
                "ipa",
            ),
        ]

        for label, term, definition, accent, expected_ipa, expected_notation in cases:
            resp = _invoke_workbench_command(
                "phonetic-parse",
                {"definition": definition, "queried_term": term, "accent": accent},
                db_path,
            )
            parsed = resp["parsed"]
            assert parsed is not None, f"{label}: expected parsed pronunciation, got null"
            assert parsed["ipa"] == expected_ipa, (
                f"{label}: expected {expected_ipa!r}, got {parsed['ipa']!r}"
            )
            assert parsed["source_notation"] == expected_notation

        # Example-separator '|' after a colon must never be misread as IPA
        no_ipa = _invoke_workbench_command(
            "phonetic-parse",
            {
                "definition": "foo noun 1 a sample entry: first example | second | third example.",
                "queried_term": "foo",
                "accent": "en-GB",
            },
            db_path,
        )
        assert no_ipa["parsed"] is None


class TestStudyClipsFilteringAndLifecycle:
    def test_clip_list_filters_by_mastered_status_skill_and_source_test(
        self, tmp_path: Path
    ) -> None:
        db_path = tmp_path / "ielts.db"
        _run_init_db(db_path)
        fixture = json.loads(
            (FIXTURES_DIR / "study_clips_sample.json").read_text(encoding="utf-8")
        )

        ids_by_kind: dict[str, int] = {}
        for entry in fixture["clips"]:
            resp = _invoke_workbench_command(
                "clip-upsert",
                {
                    "selected_text": entry["selected_text"],
                    "context_sentence": entry["context_sentence"],
                    "highlight_start": entry["highlight_start"],
                    "highlight_end": entry["highlight_end"],
                    "note": entry["note"],
                    "skill": entry["skill"],
                    "source_test": entry["source_test"],
                    "source_url": entry["source_url"],
                },
                db_path,
            )
            ids_by_kind[entry["kind"]] = resp["id"]

        # Mark the first reading clip ("word" from 剑18 Test 1) as mastered
        _invoke_workbench_command(
            "clip-toggle-mastered",
            {"id": ids_by_kind["word"], "is_mastered": True},
            db_path,
        )

        all_resp = _invoke_workbench_command(
            "clip-list",
            {"mastered": "all", "skill": None, "source_test": None},
            db_path,
        )
        assert all_resp["total_count"] == 5
        assert len(all_resp["clips"]) == 5
        groups_map = {g["source_test"]: g["count"] for g in all_resp["test_groups"]}
        assert groups_map == {
            "剑18 Test 1": 2,
            "剑18 Test 2": 1,
            "剑17 Test 3": 1,
            "当季口语 9-12月": 1,
        }

        unmastered_resp = _invoke_workbench_command(
            "clip-list",
            {"mastered": "unmastered", "skill": None, "source_test": None},
            db_path,
        )
        assert unmastered_resp["total_count"] == 4
        assert len(unmastered_resp["clips"]) == 4
        assert all(c["is_mastered"] is False for c in unmastered_resp["clips"])

        mastered_resp = _invoke_workbench_command(
            "clip-list",
            {"mastered": "mastered", "skill": None, "source_test": None},
            db_path,
        )
        assert mastered_resp["total_count"] == 1
        assert len(mastered_resp["clips"]) == 1
        assert mastered_resp["clips"][0]["id"] == ids_by_kind["word"]
        assert mastered_resp["clips"][0]["is_mastered"] is True

        reading_resp = _invoke_workbench_command(
            "clip-list",
            {"mastered": "all", "skill": "reading", "source_test": None},
            db_path,
        )
        assert len(reading_resp["clips"]) == 2
        assert all(c["skill"] == "reading" for c in reading_resp["clips"])

        by_test_resp = _invoke_workbench_command(
            "clip-list",
            {"mastered": "all", "skill": None, "source_test": "剑18 Test 1"},
            db_path,
        )
        assert len(by_test_resp["clips"]) == 2
        assert all(c["source_test"] == "剑18 Test 1" for c in by_test_resp["clips"])

        combined_resp = _invoke_workbench_command(
            "clip-list",
            {"mastered": "unmastered", "skill": "reading", "source_test": "剑18 Test 1"},
            db_path,
        )
        assert len(combined_resp["clips"]) == 1
        assert combined_resp["clips"][0]["id"] == ids_by_kind["phrase"]

    def test_toggle_mastered_sets_and_clears_mastered_timestamp(self, tmp_path: Path) -> None:
        db_path = tmp_path / "ielts.db"
        _run_init_db(db_path)

        created = _invoke_workbench_command(
            "clip-upsert",
            {
                "selected_text": "ubiquitous",
                "context_sentence": "Smartphone sensors have become ubiquitous in modern urban infrastructure monitoring.",
                "highlight_start": 31,
                "highlight_end": 41,
                "note": "无处不在的",
                "skill": "reading",
                "source_test": "剑18 Test 1",
                "source_url": "/ielts/read/answer/?id=18101",
            },
            db_path,
        )
        clip_id = created["id"]
        assert created["clip"]["is_mastered"] is False
        assert created["clip"]["mastered_at"] is None

        mastered = _invoke_workbench_command(
            "clip-toggle-mastered",
            {"id": clip_id, "is_mastered": True},
            db_path,
        )
        assert mastered["clip"]["id"] == clip_id
        assert mastered["clip"]["is_mastered"] is True
        assert isinstance(mastered["clip"]["mastered_at"], str) and len(mastered["clip"]["mastered_at"]) > 0
        assert mastered["clip"]["recall_streak"] == 3
        assert isinstance(mastered["clip"]["last_recalled_at"], str) and len(mastered["clip"]["last_recalled_at"]) > 0

        reverted = _invoke_workbench_command(
            "clip-toggle-mastered",
            {"id": clip_id, "is_mastered": False},
            db_path,
        )
        assert reverted["clip"]["id"] == clip_id
        assert reverted["clip"]["is_mastered"] is False
        assert reverted["clip"]["mastered_at"] is None
        assert reverted["clip"]["recall_streak"] == 0
        assert reverted["clip"]["last_recalled_at"] is None

    def test_update_note_and_delete_clip_persist_changes(self, tmp_path: Path) -> None:
        db_path = tmp_path / "ielts.db"
        _run_init_db(db_path)

        created = _invoke_workbench_command(
            "clip-upsert",
            {
                "selected_text": "give rise to",
                "context_sentence": "Prolonged coastal erosion can give rise to severe habitat loss across tidal estuaries.",
                "highlight_start": 30,
                "highlight_end": 42,
                "note": "",
                "skill": "reading",
                "source_test": "剑18 Test 1",
                "source_url": "/ielts/read/answer/?id=18102",
            },
            db_path,
        )
        clip_id = created["id"]

        # Backdate updated_at so timestamp advancement is observable without sleeping
        with _open_connection(db_path) as conn:
            conn.execute(
                "UPDATE study_clips SET updated_at = '2026-01-01 00:00:00' WHERE id = ?;",
                (clip_id,),
            )
            conn.commit()

        updated = _invoke_workbench_command(
            "clip-update-note",
            {"id": clip_id, "note": "导致，引发（因果替换 trigger / lead to）"},
            db_path,
        )
        assert updated["clip"]["id"] == clip_id
        assert updated["clip"]["note"] == "导致，引发（因果替换 trigger / lead to）"
        assert updated["clip"]["updated_at"] != "2026-01-01 00:00:00"

        deleted = _invoke_workbench_command("clip-delete", {"id": clip_id}, db_path)
        assert deleted == {"deleted": True}

        after_delete = _invoke_workbench_command(
            "clip-list",
            {"mastered": "all", "skill": None, "source_test": None},
            db_path,
        )
        assert after_delete["total_count"] == 0
        assert after_delete["clips"] == []

    def test_note_and_meaning_are_strictly_independent_across_cli_and_upsert(
        self, tmp_path: Path
    ) -> None:
        db_path = tmp_path / "note_meaning_separation.db"
        _run_init_db(db_path)

        sentence = "Happiness could be achieved by leading a virtuous life."
        created = _invoke_workbench_command(
            "clip-upsert",
            {
                "selected_text": "virtuous",
                "context_sentence": sentence,
                "highlight_start": 41,
                "highlight_end": 49,
                "note": "第一行：和 virtual 区分\n第二行：听力 Part 4 易拼错",
                "skill": "listening",
                "source_test": "剑16 Test 1 Part 4",
                "source_url": "https://liuxue.koolearn.com/ielts/listen/answer/?id=4203",
            },
            db_path,
        )
        clip_id = created["id"]
        assert created["clip"]["note"] == "第一行：和 virtual 区分\n第二行：听力 Part 4 易拼错"
        assert created["clip"]["meaning"] == ""

        # 1. AGY SOP 6 enriches `meaning` via `clip-update --id <id> --meaning ...` -> user `note` MUST stay untouched
        after_meaning_flag = _invoke_workbench_cli_args(
            [
                "clip-update",
                "--id",
                str(clip_id),
                "--meaning",
                "adj. 有美德的、品行端正的（= moral / righteous）；搭配 lead a virtuous life",
            ],
            db_path,
        )
        assert after_meaning_flag["clip"]["note"] == "第一行：和 virtual 区分\n第二行：听力 Part 4 易拼错"
        assert (
            after_meaning_flag["clip"]["meaning"]
            == "adj. 有美德的、品行端正的（= moral / righteous）；搭配 lead a virtuous life"
        )

        # 2. User edits personal `note` via `clip-update-note` -> `meaning` MUST stay untouched
        after_note_edit = _invoke_workbench_command(
            "clip-update-note",
            {"id": clip_id, "note": "已记住：virtue（美德）-> virtuous"},
            db_path,
        )
        assert after_note_edit["clip"]["note"] == "已记住：virtue（美德）-> virtuous"
        assert (
            after_note_edit["clip"]["meaning"]
            == "adj. 有美德的、品行端正的（= moral / righteous）；搭配 lead a virtuous life"
        )

        # 3. `clip-update-meaning` updates `meaning` only -> `note` MUST stay untouched
        after_meaning_json = _invoke_workbench_command(
            "clip-update-meaning",
            {"id": clip_id, "meaning": "adj. 有道德的（= ethical / righteous）"},
            db_path,
        )
        assert after_meaning_json["clip"]["note"] == "已记住：virtue（美德）-> virtuous"
        assert after_meaning_json["clip"]["meaning"] == "adj. 有道德的（= ethical / righteous）"

        # 4. `clip-update` JSON stdin with only `note` updates `note` without touching `meaning`
        after_partial_json = _invoke_workbench_command(
            "clip-update",
            {"id": clip_id, "note": "个人联想：Stoicism 核心词"},
            db_path,
        )
        assert after_partial_json["clip"]["note"] == "个人联想：Stoicism 核心词"
        assert after_partial_json["clip"]["meaning"] == "adj. 有道德的（= ethical / righteous）"

        # 5. Re-upserting duplicate clip with new `note` and empty `meaning` preserves existing `meaning`
        reupsert_note = _invoke_workbench_command(
            "clip-upsert",
            {
                "selected_text": "VIRTUOUS",
                "context_sentence": sentence,
                "note": "复听再确认拼写",
                "skill": "listening",
                "source_test": "剑16 Test 1 Part 4",
            },
            db_path,
        )
        assert reupsert_note["inserted"] is False
        assert reupsert_note["id"] == clip_id
        assert reupsert_note["clip"]["note"] == "复听再确认拼写"
        assert reupsert_note["clip"]["meaning"] == "adj. 有道德的（= ethical / righteous）"

        # 6. Re-upserting duplicate clip with empty `note` and new `meaning` preserves existing `note`
        reupsert_meaning = _invoke_workbench_command(
            "clip-upsert",
            {
                "selected_text": "virtuous",
                "context_sentence": sentence,
                "note": "",
                "meaning": "adj. 高尚的、有德行的（= noble / moral）",
                "skill": "listening",
                "source_test": "剑16 Test 1 Part 4",
            },
            db_path,
        )
        assert reupsert_meaning["inserted"] is False
        assert reupsert_meaning["id"] == clip_id
        assert reupsert_meaning["clip"]["note"] == "复听再确认拼写"
        assert reupsert_meaning["clip"]["meaning"] == "adj. 高尚的、有德行的（= noble / moral）"

        # 7. `clip-list` exposes both `note` and `meaning` alongside all existing fields
        listed = _invoke_workbench_command(
            "clip-list",
            {"mastered": "unmastered", "skill": "listening", "source_test": None},
            db_path,
        )
        assert listed["total_count"] == 1
        item = listed["clips"][0]
        assert item["note"] == "复听再确认拼写"
        assert item["meaning"] == "adj. 高尚的、有德行的（= noble / moral）"
        assert item["priority"] == 0

    def test_clip_priority_updates_via_cli_preserve_note_meaning_and_recall_state(
        self, tmp_path: Path
    ) -> None:
        db_path = tmp_path / "priority_cli.db"
        _run_init_db(db_path)

        sentence = "AI could affect the number of jobs available in the manufacturing sector."
        created = _invoke_workbench_command(
            "clip-upsert",
            {
                "selected_text": "the number of",
                "context_sentence": sentence,
                "note": "我记错了，不是大量而是数量",
                "skill": "reading",
                "source_test": "剑16 Test 1 Passage 3",
            },
            db_path,
        )
        clip_id = created["id"]
        assert created["clip"]["priority"] == 0

        # Advance recall streak to 1 so we verify priority updates never touch recall_streak / last_recalled_at
        recalled = _invoke_workbench_command(
            "clip-record-recall",
            {"id": clip_id, "passed": True, "now": "2026-12-01 10:00:00"},
            db_path,
        )
        assert recalled["clip"]["recall_streak"] == 1
        assert recalled["clip"]["last_recalled_at"] == "2026-12-01 10:00:00"

        # 1. `clip-update --id <id> --priority high` updates priority ONLY
        p_high = _invoke_workbench_cli_args(
            ["clip-update", "--id", str(clip_id), "--priority", "high"],
            db_path,
        )["clip"]
        assert p_high["priority"] == 3
        assert p_high["note"] == "我记错了，不是大量而是数量"
        assert p_high["meaning"] == ""
        assert p_high["recall_streak"] == 1
        assert p_high["last_recalled_at"] == "2026-12-01 10:00:00"
        assert p_high["is_mastered"] is False

        # 2. `clip-update --id <id> --meaning ... --priority 2` updates both meaning & priority, preserves note & recall state
        p_med = _invoke_workbench_cli_args(
            [
                "clip-update",
                "--db",
                str(db_path),
                "--id",
                str(clip_id),
                "--meaning",
                "……的数量（谓语单数）；对比 a number of（许多，谓语复数）",
                "--priority=2",
            ],
            db_path,
        )["clip"]
        assert p_med["priority"] == 2
        assert p_med["meaning"] == "……的数量（谓语单数）；对比 a number of（许多，谓语复数）"
        assert p_med["note"] == "我记错了，不是大量而是数量"
        assert p_med["recall_streak"] == 1
        assert p_med["last_recalled_at"] == "2026-12-01 10:00:00"

        # 3. `clip-update` JSON stdin with priority only preserves note, meaning, recall state
        p_low = _invoke_workbench_command(
            "clip-update",
            {"id": clip_id, "priority": "low"},
            db_path,
        )["clip"]
        assert p_low["priority"] == 1
        assert p_low["note"] == "我记错了，不是大量而是数量"
        assert p_low["meaning"] == "……的数量（谓语单数）；对比 a number of（许多，谓语复数）"
        assert p_low["recall_streak"] == 1
        assert p_low["last_recalled_at"] == "2026-12-01 10:00:00"

        # 4. `clip-update-priority` subcommand works with both JSON stdin and CLI args
        p_back_high = _invoke_workbench_command(
            "clip-update-priority",
            {"id": clip_id, "priority": 3},
            db_path,
        )["clip"]
        assert p_back_high["priority"] == 3
        assert p_back_high["note"] == "我记错了，不是大量而是数量"
        assert p_back_high["recall_streak"] == 1

        p_unrated = _invoke_workbench_cli_args(
            ["clip-update-priority", "--id", str(clip_id), "--priority", "unrated"],
            db_path,
        )["clip"]
        assert p_unrated["priority"] == 0

        # 5. Re-upserting duplicate clip without explicit priority preserves existing priority
        _invoke_workbench_cli_args(
            ["clip-update-priority", "--id", str(clip_id), "--priority", "3"],
            db_path,
        )
        reupserted = _invoke_workbench_command(
            "clip-upsert",
            {
                "selected_text": "the number of",
                "context_sentence": sentence,
                "note": "",
                "skill": "reading",
                "source_test": "剑16 Test 1 Passage 3",
            },
            db_path,
        )
        assert reupserted["inserted"] is False
        assert reupserted["clip"]["priority"] == 3

        # 6. Invalid priority values are cleanly rejected by CLI
        for bad_val in ("-1", "4", "urgent"):
            env = os.environ.copy()
            env["IELTS_DB_PATH"] = str(db_path)
            bad_proc = subprocess.run(
                [str(CLI_BIN), "clip-update", "--id", str(clip_id), "--priority", bad_val],
                env=env,
                cwd=str(REPO_ROOT),
                capture_output=True,
                text=True,
                timeout=15,
            )
            assert bad_proc.returncode != 0

        # 7. `clip-list` supports priority filtering and `priority_first` sort (`high > medium > unrated > low`)
        c_low = _invoke_workbench_command(
            "clip-upsert",
            {
                "selected_text": "inward incline",
                "context_sentence": "The wall had an inward incline.",
                "priority": 1,
                "skill": "reading",
            },
            db_path,
        )["id"]
        c_unrated = _invoke_workbench_command(
            "clip-upsert",
            {
                "selected_text": "new_unrated",
                "context_sentence": "A new_unrated term clipped today.",
                "skill": "reading",
            },
            db_path,
        )["id"]
        c_medium = _invoke_workbench_command(
            "clip-upsert",
            {
                "selected_text": "astounding",
                "context_sentence": "The museum holds astounding artefacts.",
                "priority": "medium",
                "skill": "reading",
            },
            db_path,
        )["id"]

        sorted_list = _invoke_workbench_command(
            "clip-list",
            {"mastered": "unmastered", "sort": "priority_first", "navigation_mode": True},
            db_path,
        )
        assert [c["id"] for c in sorted_list["clips"]] == [clip_id, c_medium, c_unrated, c_low]
        assert [c["priority"] for c in sorted_list["clips"]] == [3, 2, 0, 1]

        high_only = _invoke_workbench_command(
            "clip-list",
            {"mastered": "unmastered", "priority": "high", "navigation_mode": True},
            db_path,
        )
        assert [c["id"] for c in high_only["clips"]] == [clip_id]
        assert high_only["total_count"] == 4


class TestStudyClipsSkillGroupingAndConsolidation:
    def test_four_skill_source_grouping_isolates_part_collisions_sorts_naturally_and_handles_unclassified(
        self, tmp_path: Path
    ) -> None:
        db_path = tmp_path / "skill_grouping.db"
        _run_init_db(db_path)

        seed_rows = [
            ("listening", "剑16 Test 1 Part 4", "virtuous", "Leading a virtuous life.", "2026-12-05 04:38:00"),
            ("listening", "剑16 Test 1 Part 2", "premises", "The company premises were moved.", "2026-12-05 03:43:00"),
            ("listening", "剑16 Test 1 Part 3", "continuity", "Discuss the continuity of life.", "2026-12-05 04:31:00"),
            ("listening", "剑16 Test 1 Part 1", "reservation", "Confirm the hotel reservation.", "2026-12-05 03:20:00"),
            ("reading", "剑16 Test 1 Passage 3", "instinct", "Human instinct drives ideas.", "2026-12-05 02:00:00"),
            ("reading", "剑16 Test 1 Passage 1", "underneath", "Fat underneath their skin.", "2026-12-04 23:08:00"),
            ("reading", "剑16 Test 1 Passage 2", "trench", "Ringed by a deep trench.", "2026-12-05 01:26:00"),
            ("reading", "", "unclassified_term", "A manual unclassified_term example.", "2026-12-05 02:30:00"),
            ("writing", "剑16 C16-T1-T2", "detrimental", "Excessive screen time is detrimental.", "2026-12-05 04:55:00"),
            ("writing", "剑16 C16-T1-T1", "households", "Ownership in households rose sharply.", "2026-12-05 04:52:00"),
            # Deliberate collision with Listening "剑16 Test 1 Part 2"
            ("speaking", "剑16 Test 1 Part 2", "memorable", "A memorable journey I took.", "2026-12-05 05:00:00"),
        ]
        with _open_connection(db_path) as conn:
            for skill, source_test, sel, ctx, created_at in seed_rows:
                conn.execute(
                    """
                    INSERT INTO study_clips (selected_text, context_sentence, skill, source_test, created_at, updated_at)
                    VALUES (?, ?, ?, ?, ?, ?);
                    """,
                    (sel, ctx, skill, source_test, created_at, created_at),
                )
            conn.commit()

        # 1. Full navigation query returns fixed IELTS skill order, natural section sorting,
        #    C16-T1-T1 display normalization, and unclassified bucket at the end of Reading.
        full = _invoke_workbench_command(
            "clip-list",
            {"mastered": "unmastered", "navigation_mode": True},
            db_path,
        )
        assert full["total_count"] == len(seed_rows)
        groups = full["skill_source_groups"]
        assert [g["skill"] for g in groups] == ["listening", "reading", "writing", "speaking"]
        assert sum(g["total_count"] for g in groups) == full["total_count"]

        listening_sources = [s["display_name"] for s in groups[0]["sources"]]
        assert listening_sources == [
            "剑16 Test 1 Part 1",
            "剑16 Test 1 Part 2",
            "剑16 Test 1 Part 3",
            "剑16 Test 1 Part 4",
        ]

        reading_sources = [s["display_name"] for s in groups[1]["sources"]]
        assert reading_sources == [
            "剑16 Test 1 Passage 1",
            "剑16 Test 1 Passage 2",
            "剑16 Test 1 Passage 3",
            "未归类来源",
        ]
        assert groups[1]["sources"][-1]["is_unclassified"] is True
        assert groups[1]["sources"][-1]["source_test"] == ""

        writing_sources = [(s["source_test"], s["display_name"]) for s in groups[2]["sources"]]
        assert writing_sources == [
            ("剑16 C16-T1-T1", "剑16 Test 1 Task 1"),
            ("剑16 C16-T1-T2", "剑16 Test 1 Task 2"),
        ]

        # 2. Selecting Listening "剑16 Test 1 Part 2" strictly excludes Speaking's colliding Part 2
        #    while keeping all 4 skills stable in skill_source_groups.
        listening_p2 = _invoke_workbench_command(
            "clip-list",
            {
                "mastered": "unmastered",
                "skill": "listening",
                "source_test": "剑16 Test 1 Part 2",
                "navigation_mode": True,
            },
            db_path,
        )
        assert len(listening_p2["clips"]) == 1
        assert listening_p2["clips"][0]["skill"] == "listening"
        assert listening_p2["clips"][0]["selected_text"] == "premises"
        assert [g["skill"] for g in listening_p2["skill_source_groups"]] == [
            "listening",
            "reading",
            "writing",
            "speaking",
        ]

        # 3. Selecting unclassified bucket under Reading returns ONLY empty-source_test Reading clips
        unclassified_read = _invoke_workbench_command(
            "clip-list",
            {
                "mastered": "unmastered",
                "skill": "reading",
                "unclassified": True,
                "navigation_mode": True,
            },
            db_path,
        )
        assert [c["selected_text"] for c in unclassified_read["clips"]] == ["unclassified_term"]

    def test_ac_three_tier_cooldown_progression_early_practice_and_miss_reset(
        self, tmp_path: Path
    ) -> None:
        db_path = tmp_path / "ac_cooldown.db"
        _run_init_db(db_path)

        c1 = _invoke_workbench_command(
            "clip-upsert",
            {
                "selected_text": "virtuous",
                "context_sentence": "Happiness could be achieved by leading a virtuous life.",
                "skill": "listening",
                "source_test": "剑16 Test 1 Part 4",
            },
            db_path,
        )["id"]

        # Day 0: 0/3 -> 1/3
        r1 = _invoke_workbench_command(
            "clip-record-recall",
            {"id": c1, "passed": True, "now": "2026-12-01 10:00:00"},
            db_path,
        )
        assert r1["clip"]["recall_streak"] == 1
        assert r1["clip"]["is_mastered"] is False
        assert r1["clip"]["last_recalled_at"] == "2026-12-01 10:00:00"

        # Day 1 (< 2d cooldown): excluded from normal sprint queue, reported as cooling down (1d remaining)
        q_day1 = _invoke_workbench_command(
            "clip-sprint-queue",
            {"now": "2026-12-02 10:00:00"},
            db_path,
        )
        assert q_day1["items"] == []
        assert q_day1["cooling_down_count"] == 1
        assert q_day1["earliest_next_ready_days"] == 1

        # Opt-in early cooldown practice includes item flagged `is_early_cooldown_practice=True`
        q_early = _invoke_workbench_command(
            "clip-sprint-queue",
            {"now": "2026-12-02 10:00:00", "include_early_cooldown": True},
            db_path,
        )
        assert len(q_early["items"]) == 1
        assert q_early["items"][0]["is_early_cooldown_practice"] is True

        # Passing during early cooldown MUST NOT advance streak AND MUST NOT delay `last_recalled_at`
        r_early = _invoke_workbench_command(
            "clip-record-recall",
            {
                "id": c1,
                "passed": True,
                "is_early_cooldown": True,
                "now": "2026-12-02 18:00:00",
            },
            db_path,
        )
        assert r_early["transition"]["kept_cooldown_unchanged"] is True
        assert r_early["clip"]["recall_streak"] == 1
        assert r_early["clip"]["last_recalled_at"] == "2026-12-01 10:00:00"

        # Day 2 (>= 2 calendar days since Dec 1): ready -> 1/3 -> 2/3
        q_day2 = _invoke_workbench_command(
            "clip-sprint-queue",
            {"now": "2026-12-03 08:00:00"},
            db_path,
        )
        assert [i["clip"]["id"] for i in q_day2["items"]] == [c1]
        assert q_day2["items"][0]["is_early_cooldown_practice"] is False

        r2 = _invoke_workbench_command(
            "clip-record-recall",
            {"id": c1, "passed": True, "now": "2026-12-03 08:00:00"},
            db_path,
        )
        assert r2["clip"]["recall_streak"] == 2
        assert r2["clip"]["is_mastered"] is False
        assert r2["clip"]["last_recalled_at"] == "2026-12-03 08:00:00"

        # Day 8 (6 days after Dec 3, < 7d cooldown): still cooling down with 1 day left
        q_day8 = _invoke_workbench_command(
            "clip-sprint-queue",
            {"now": "2026-12-09 20:00:00"},
            db_path,
        )
        assert q_day8["items"] == []
        assert q_day8["cooling_down_count"] == 1
        assert q_day8["earliest_next_ready_days"] == 1

        # Defensive cooldown guard even if caller omits `is_early_cooldown`
        r_too_soon = _invoke_workbench_command(
            "clip-record-recall",
            {"id": c1, "passed": True, "now": "2026-12-09 20:00:00"},
            db_path,
        )
        assert r_too_soon["transition"]["kept_cooldown_unchanged"] is True
        assert r_too_soon["clip"]["recall_streak"] == 2
        assert r_too_soon["clip"]["is_mastered"] is False

        # Day 9 (>= 7 calendar days after Dec 3): 2/3 -> 3/3 auto-mastered!
        r3 = _invoke_workbench_command(
            "clip-record-recall",
            {"id": c1, "passed": True, "now": "2026-12-10 09:00:00"},
            db_path,
        )
        assert r3["clip"]["recall_streak"] == 3
        assert r3["clip"]["is_mastered"] is True
        assert r3["clip"]["mastered_at"] == "2026-12-10 09:00:00"
        assert r3["transition"]["newly_promoted_to_mastered"] is True

        # Mid-ladder miss resets to 0 and requeues; retry pass sets 1/3 (never 2/3)
        c2 = _invoke_workbench_command(
            "clip-upsert",
            {
                "selected_text": "premises",
                "context_sentence": "What does the speaker say about the company premises?",
                "skill": "listening",
                "source_test": "剑16 Test 1 Part 2",
            },
            db_path,
        )["id"]
        _invoke_workbench_command(
            "clip-record-recall",
            {"id": c2, "passed": True, "now": "2026-12-01 10:00:00"},
            db_path,
        )
        missed = _invoke_workbench_command(
            "clip-record-recall",
            {"id": c2, "passed": False, "is_early_cooldown": True, "now": "2026-12-02 10:00:00"},
            db_path,
        )
        assert missed["clip"]["recall_streak"] == 0
        assert missed["transition"]["should_requeue_in_sprint"] is True

        retried = _invoke_workbench_command(
            "clip-record-recall",
            {"id": c2, "passed": True, "had_missed_earlier": True, "now": "2026-12-02 10:05:00"},
            db_path,
        )
        assert retried["clip"]["recall_streak"] == 1
        assert retried["clip"]["is_mastered"] is False
        assert retried["transition"]["should_requeue_in_sprint"] is False

    def test_long_term_21_day_spot_check_mix_in_pass_and_demotion(self, tmp_path: Path) -> None:
        db_path = tmp_path / "spot_check.db"
        _run_init_db(db_path)

        with _open_connection(db_path) as conn:
            # 3 mastered clips: 25d old, 22d old, 10d old (only 25d & 22d eligible for >=21d spot check)
            conn.execute(
                """
                INSERT INTO study_clips (id, selected_text, context_sentence, skill, source_test, is_mastered, mastered_at, recall_streak, last_recalled_at, created_at, updated_at)
                VALUES
                    (1, 'ancient_mastered', 'An ancient_mastered term in context.', 'reading', '剑16 Test 1 Passage 1', 1, '2026-11-01 10:00:00', 3, '2026-11-05 10:00:00', '2026-11-01 10:00:00', '2026-11-05 10:00:00'),
                    (2, 'older_mastered', 'An older_mastered term in context.', 'reading', '剑16 Test 1 Passage 1', 1, '2026-11-05 10:00:00', 3, '2026-11-08 10:00:00', '2026-11-05 10:00:00', '2026-11-08 10:00:00'),
                    (3, 'recent_mastered', 'A recent_mastered term in context.', 'reading', '剑16 Test 1 Passage 1', 1, '2026-11-20 10:00:00', 3, '2026-11-20 10:00:00', '2026-11-20 10:00:00', '2026-11-20 10:00:00'),
                    (4, 'ready_s2', 'A ready_s2 term in context.', 'reading', '剑16 Test 1 Passage 1', 0, NULL, 2, '2026-11-20 10:00:00', '2026-11-10 10:00:00', '2026-11-20 10:00:00'),
                    (5, 'ready_s1', 'A ready_s1 term in context.', 'reading', '剑16 Test 1 Passage 1', 0, NULL, 1, '2026-11-25 10:00:00', '2026-11-11 10:00:00', '2026-11-25 10:00:00'),
                    (6, 'fresh_s0', 'A fresh_s0 term in context.', 'reading', '剑16 Test 1 Passage 1', 0, NULL, 0, NULL, '2026-11-29 10:00:00', '2026-11-29 10:00:00');
                """
            )
            conn.commit()

        now_str = "2026-11-30 10:00:00"
        # Total pool < 6 (3 ready unmastered + 2 eligible = 5 < 6) -> at most 1 spot-check (oldest #1)
        q_small = _invoke_workbench_command("clip-sprint-queue", {"now": now_str}, db_path)
        assert [i["clip"]["id"] for i in q_small["items"]] == [1, 4, 5, 6]
        assert q_small["items"][0]["is_long_term_spot_check"] is True
        assert all(not i["is_long_term_spot_check"] for i in q_small["items"][1:])

        # Add 2 more fresh unmastered clips -> total >= 6 -> mixes in BOTH >=21d spot-checks (#1, #2)
        with _open_connection(db_path) as conn:
            conn.execute(
                """
                INSERT INTO study_clips (id, selected_text, context_sentence, skill, source_test, is_mastered, recall_streak, created_at, updated_at)
                VALUES
                    (7, 'fresh_s0_b', 'A fresh_s0_b term in context.', 'reading', '剑16 Test 1 Passage 1', 0, 0, '2026-11-30 08:00:00', '2026-11-30 08:00:00'),
                    (8, 'fresh_s0_c', 'A fresh_s0_c term in context.', 'reading', '剑16 Test 1 Passage 1', 0, 0, '2026-11-30 09:00:00', '2026-11-30 09:00:00');
                """
            )
            conn.commit()

        q_large = _invoke_workbench_command("clip-sprint-queue", {"now": now_str}, db_path)
        assert [i["clip"]["id"] for i in q_large["items"]] == [1, 2, 4, 5, 8, 7, 6]
        assert q_large["items"][0]["is_long_term_spot_check"] is True
        assert q_large["items"][1]["is_long_term_spot_check"] is True
        assert all(i["clip"]["id"] != 3 for i in q_large["items"])

        # Spot-check PASS on #1 refreshes last_recalled_at and stays mastered
        pass_spot = _invoke_workbench_command(
            "clip-record-recall",
            {"id": 1, "passed": True, "now": now_str},
            db_path,
        )
        assert pass_spot["clip"]["is_mastered"] is True
        assert pass_spot["clip"]["recall_streak"] == 3
        assert pass_spot["clip"]["last_recalled_at"] == now_str
        assert pass_spot["transition"]["demoted_from_mastered"] is False

        # Spot-check FAIL on #2 demotes back to unmastered (streak=0, mastered_at=None) & requeues
        fail_spot = _invoke_workbench_command(
            "clip-record-recall",
            {"id": 2, "passed": False, "now": now_str},
            db_path,
        )
        assert fail_spot["clip"]["is_mastered"] is False
        assert fail_spot["clip"]["mastered_at"] is None
        assert fail_spot["clip"]["recall_streak"] == 0
        assert fail_spot["transition"]["demoted_from_mastered"] is True
        assert fail_spot["transition"]["should_requeue_in_sprint"] is True

    def test_mode_routing_edge_cases_spoiler_masking_and_spelling_diff(self, tmp_path: Path) -> None:
        db_path = tmp_path / "routing_and_eval.db"
        _run_init_db(db_path)

        listening_id = _invoke_workbench_command(
            "clip-upsert",
            {
                "selected_text": "virtuous",
                "context_sentence": "· Happiness could be achieved by leading a virtuous life.",
                "skill": "listening",
                "source_test": "剑16 Test 1 Part 4",
            },
            db_path,
        )["id"]
        reading_id = _invoke_workbench_command(
            "clip-upsert",
            {
                "selected_text": "instinct",
                "context_sentence": "Alternative explorations where human instinct leads to progress are discouraged.",
                "skill": "reading",
                "source_test": "剑16 Test 1 Passage 3",
            },
            db_path,
        )["id"]
        short_ctx_id = _invoke_workbench_command(
            "clip-upsert",
            {
                "selected_text": "intuition",
                "context_sentence": "C intuition",
                "skill": "reading",
                "source_test": "剑16 Test 1 Passage 3",
            },
            db_path,
        )["id"]
        writing_with_cue_id = _invoke_workbench_command(
            "clip-upsert",
            {
                "selected_text": "electrical appliances",
                "context_sentence": "The charts show changes in ownership of electrical appliances in households.",
                "note": "家用电器",
                "skill": "writing",
                "source_test": "剑16 Test 1 Task 1",
            },
            db_path,
        )["id"]
        writing_no_cue_id = _invoke_workbench_command(
            "clip-upsert",
            {
                "selected_text": "households",
                "context_sentence": "The charts show changes in ownership of electrical appliances in households.",
                "skill": "writing",
                "source_test": "剑16 Test 1 Task 1",
            },
            db_path,
        )["id"]
        long_phrase_id = _invoke_workbench_command(
            "clip-upsert",
            {
                "selected_text": "dislodge a piece of meat",
                "context_sentence": "The bear used a tree branch to dislodge a piece of meat hung out of reach.",
                "skill": "reading",
                "source_test": "剑16 Test 1 Passage 1",
            },
            db_path,
        )["id"]
        full_sentence_id = _invoke_workbench_command(
            "clip-upsert",
            {
                "selected_text": "NB You may use any letter more than once.",
                "context_sentence": "NB You may use any letter more than once.",
                "skill": "reading",
                "source_test": "剑16 Test 1 Passage 3",
            },
            db_path,
        )["id"]

        assert _invoke_workbench_command("clip-resolve-mode", {"id": listening_id}, db_path)["mode"] == "audio_dictation"
        assert _invoke_workbench_command("clip-resolve-mode", {"id": listening_id, "is_muted": True}, db_path)["mode"] == "context_cloze"
        assert _invoke_workbench_command("clip-resolve-mode", {"id": reading_id}, db_path)["mode"] == "context_cloze"
        short_res = _invoke_workbench_command("clip-resolve-mode", {"id": short_ctx_id}, db_path)
        assert short_res["surrounding_word_count"] < 3
        assert short_res["mode"] == "audio_dictation"
        assert _invoke_workbench_command("clip-resolve-mode", {"id": writing_with_cue_id}, db_path)["mode"] == "cue_to_expression"
        assert _invoke_workbench_command("clip-resolve-mode", {"id": writing_no_cue_id}, db_path)["mode"] == "context_cloze"
        long_res = _invoke_workbench_command("clip-resolve-mode", {"id": long_phrase_id}, db_path)
        assert long_res["mode"] == "sentence_recall" and long_res["requires_typing"] is False
        assert long_res["is_full_sentence"] is False
        assert long_res["has_distinct_context_sentence"] is True
        sent_res = _invoke_workbench_command("clip-resolve-mode", {"id": full_sentence_id}, db_path)
        assert sent_res["mode"] == "sentence_recall" and sent_res["requires_typing"] is False
        assert sent_res["is_full_sentence"] is True
        assert sent_res["has_distinct_context_sentence"] is False

        # Standalone word/short phrase with identical, punctuation-only, or empty context
        # MUST remain a headword clip (is_full_sentence=False, has_distinct_context_sentence=False)
        standalone_word_id = _invoke_workbench_command(
            "clip-upsert",
            {
                "selected_text": "decorate",
                "context_sentence": "decorate",
                "note": "记不住拼写",
                "meaning": "v. 装饰、布置、粉刷",
                "skill": "listening",
                "source_test": "剑16 Test 1 Part 1",
            },
            db_path,
        )["id"]
        standalone_phrase_id = _invoke_workbench_command(
            "clip-upsert",
            {
                "selected_text": "give rise to",
                "context_sentence": "give rise to",
                "meaning": "引发、导致",
                "skill": "writing",
                "source_test": "剑16 Test 1 Task 2",
            },
            db_path,
        )["id"]
        with _open_connection(db_path) as conn:
            standalone_empty_ctx_id = conn.execute(
                """
                INSERT INTO study_clips (selected_text, context_sentence, meaning, skill, source_test)
                VALUES ('ubiquitous', '', 'adj. 无处不在的', 'reading', '剑16 Test 1 Passage 1');
                """
            ).lastrowid
            conn.commit()
        standalone_punct_ctx_id = _invoke_workbench_command(
            "clip-upsert",
            {
                "selected_text": "innovation.",
                "context_sentence": "innovation.",
                "skill": "reading",
                "source_test": "剑16 Test 1 Passage 3",
            },
            db_path,
        )["id"]
        near_full_sentence_id = _invoke_workbench_command(
            "clip-upsert",
            {
                "selected_text": "Rapid urbanisation has placed unprecedented strain on municipal water network",
                "context_sentence": "Rapid urbanisation has placed unprecedented strain on municipal water networks.",
                "skill": "reading",
                "source_test": "剑18 Test 2",
            },
            db_path,
        )["id"]

        decorate_res = _invoke_workbench_command("clip-resolve-mode", {"id": standalone_word_id}, db_path)
        assert decorate_res["is_full_sentence"] is False
        assert decorate_res["has_distinct_context_sentence"] is False
        assert decorate_res["mode"] == "audio_dictation"
        assert decorate_res["requires_typing"] is True

        decorate_muted_res = _invoke_workbench_command(
            "clip-resolve-mode",
            {"id": standalone_word_id, "is_muted": True},
            db_path,
        )
        assert decorate_muted_res["is_full_sentence"] is False
        assert decorate_muted_res["mode"] == "cue_to_expression"
        assert decorate_muted_res["requires_typing"] is True

        phrase_res = _invoke_workbench_command("clip-resolve-mode", {"id": standalone_phrase_id}, db_path)
        assert phrase_res["is_full_sentence"] is False
        assert phrase_res["has_distinct_context_sentence"] is False
        assert phrase_res["mode"] == "cue_to_expression"
        assert phrase_res["requires_typing"] is True

        empty_ctx_res = _invoke_workbench_command("clip-resolve-mode", {"id": standalone_empty_ctx_id}, db_path)
        assert empty_ctx_res["is_full_sentence"] is False
        assert empty_ctx_res["has_distinct_context_sentence"] is False
        assert empty_ctx_res["mode"] == "audio_dictation"
        assert empty_ctx_res["requires_typing"] is True

        punct_res = _invoke_workbench_command("clip-resolve-mode", {"id": standalone_punct_ctx_id}, db_path)
        assert punct_res["is_full_sentence"] is False
        assert punct_res["has_distinct_context_sentence"] is False
        assert punct_res["mode"] == "audio_dictation"

        near_full_res = _invoke_workbench_command("clip-resolve-mode", {"id": near_full_sentence_id}, db_path)
        assert near_full_res["is_full_sentence"] is True
        assert near_full_res["mode"] == "sentence_recall"
        assert near_full_res["requires_typing"] is False

        # Anti-spoiler masking (case-insensitive whole-word, preserves distinct/superstrings)
        masked = _invoke_workbench_command(
            "clip-mask-spoiler",
            {
                "text": "常见搭配 human instinct，原文常写 Instinct，注意区分 distinct。",
                "target": "instinct",
            },
            db_path,
        )["masked"]
        assert masked == "常见搭配 human ___，原文常写 ___，注意区分 distinct。"

        # Spelling normalization & character-level diff
        ok_eval = _invoke_workbench_command(
            "clip-eval-answer",
            {"input": "  Being   INTENDED for. ", "expected": "being intended for"},
            db_path,
        )
        assert ok_eval["is_correct"] is True

        bad_eval = _invoke_workbench_command(
            "clip-eval-answer",
            {"input": "virtous", "expected": "virtuous"},
            db_path,
        )
        assert bad_eval["is_correct"] is False
        assert any(seg["kind"] == "missing" and "u" in seg["text"] for seg in bad_eval["diff_segments"])

    def test_anti_spoiler_masking_covers_word_families_phrases_syllables_ipa_and_preserves_lookalikes(
        self, tmp_path: Path
    ) -> None:
        db_path = tmp_path / "anti_spoiler_matrix.db"
        _run_init_db(db_path)

        cases = [
            # Derivational word families & negative prefixes
            (
                "modesty",
                "n. 谦逊（形容词 modest「谦虚的」= humble / unassuming）",
                "n. 谦逊（形容词 ___「谦虚的」= humble / unassuming）",
            ),
            (
                "impartiality",
                "n. 公正（形容词 impartial = unbiased，反义 partiality / bias；impartiality ↔ objectivity）",
                "n. 公正（形容词 ___ = unbiased，反义 ___ / bias；___ ↔ objectivity）",
            ),
            (
                "justice",
                "n. 正义（= fairness / equity，反义 injustice「不公」，形容词 just「公正的」）",
                "n. 正义（= fairness / equity，反义 ___「不公」，形容词 ___「公正的」）",
            ),
            (
                "fertility",
                "n. 生育力（形容词 fertile，反义 infertility / barrenness；soil fertility）",
                "n. 生育力（形容词 ___，反义 ___ / barrenness；soil ___）",
            ),
            (
                "integration",
                "n. 融合（动词 integrate = combination / blending，反义 segregation）",
                "n. 融合（动词 ___ = combination / blending，反义 segregation）",
            ),
            (
                "inhabit",
                "v. 栖息于（= live in；名词 inhabitant「居民」、habitat「栖息地」）",
                "v. 栖息于（= live in；名词 ___「居民」、___「栖息地」）",
            ),
            (
                "plentiful",
                "adj. 丰富的（= abundant / ample，名词 plenty，反义 scarce）",
                "adj. 丰富的（= abundant / ample，名词 ___，反义 scarce）",
            ),
            (
                "markedly",
                "adv. 显著地（= remarkably / noticeably，形容词 marked「显著的」）",
                "adv. 显著地（= remarkably / noticeably，形容词 ___「显著的」）",
            ),
            (
                "conscious",
                "adj. 有意识的（= deliberate；反义 unconscious）",
                "adj. 有意识的（= deliberate；反义 ___）",
            ),
            (
                "occupation",
                "n. 职业（= job / profession）；区分动词 occupy 与名词 occupants",
                "n. 职业（= job / profession）；区分动词 ___ 与名词 ___",
            ),
            (
                "intrusion",
                "n. 侵入（= interference，动词 intrude）",
                "n. 侵入（= interference，动词 ___）",
            ),
            (
                "continuity",
                "n. 连续性（同根词 continue / continuous）",
                "n. 连续性（同根词 ___ / ___）",
            ),
            (
                "genetic",
                "adj. 基因的（同根词 gene / genome）；genetic structure",
                "adj. 基因的（同根词 ___ / ___）；___ structure",
            ),
            (
                "burial",
                "n. 埋葬（动词 bury）；burial structures",
                "n. 埋葬（动词 ___）；___ structures",
            ),
            (
                "robbers",
                "n. 盗贼（= thieves，动词 rob）",
                "n. 盗贼（= thieves，动词 ___）",
            ),
            (
                "Stoicism",
                "n. 斯多葛学派；形容词 Stoic",
                "n. 斯多葛学派；形容词 ___",
            ),
            # Inflections, irregulars & UK/US spelling variants
            (
                "unfolds",
                "v. 展开（原形 unfold，= develops / emerges）",
                "v. 展开（原形 ___，= develops / emerges）",
            ),
            (
                "sheds",
                "搭配 shed light on = 阐明（= clarify / reveal）",
                "搭配 ___ light on = 阐明（= clarify / reveal）",
            ),
            (
                "thieves",
                "n. 盗贼（单数 thief → thieves，= robbers）",
                "n. 盗贼（单数 ___ → ___，= robbers）",
            ),
            (
                "lorries",
                "n. 卡车（单数 lorry；美式 trucks）",
                "n. 卡车（单数 ___；美式 trucks）",
            ),
            (
                "artefacts",
                "n. 人工制品（美式拼作 artifacts，= historical objects）",
                "n. 人工制品（美式拼作 ___，= historical objects）",
            ),
            (
                "stylised",
                "adj. 风格化的（美式 stylized，反义 realistic）",
                "adj. 风格化的（美式 ___，反义 realistic）",
            ),
            (
                "worshipped",
                "v. 崇拜（原形 worship，美式 worshiped，= revered）",
                "v. 崇拜（原形 ___，美式 ___，= revered）",
            ),
            (
                "archaeologists",
                "n. 考古学家（学科 archaeology，形容词 archaeological，美式 archeologist）",
                "n. 考古学家（学科 ___，形容词 ___，美式 ___）",
            ),
            # Multi-word phrases (mask full phrase & content words, keep function words & synonyms)
            (
                "steep slope",
                "n. 陡坡（steep「陡峭的」↔ gradual，slope「斜坡」= incline / hillside）",
                "n. 陡坡（___「陡峭的」↔ gradual，___「斜坡」= incline / hillside）",
            ),
            (
                "deterred from",
                "v. 阻止（deter sb from doing = discourage sb from doing）",
                "v. 阻止（___ sb from doing = discourage sb from doing）",
            ),
            (
                "came about",
                "v. 发生（原形 come about，= happened；never came about）",
                "v. 发生（原形 ___ about，= happened；never ___）",
            ),
            (
                "edging down to",
                "小幅缓降至（原形 edge down to，反义 edge up to）",
                "小幅缓降至（原形 ___ down to，反义 ___ up to）",
            ),
            (
                "the number of",
                "……的数量（中心词是 number；切忌与 a number of 混淆）",
                "……的数量（中心词是 ___；切忌与 a ___ of 混淆）",
            ),
            (
                "symbiotic relationship",
                "n. 共生关系（symbiotic = 共生的，名词 symbiosis，= mutually dependent relationship）",
                "n. 共生关系（___ = 共生的，名词 ___，= mutually dependent ___）",
            ),
            # Hyphenated syllable spelling hints & embedded IPA (preserves n./v. and slash synonyms)
            (
                "decorate",
                "v. 装饰（= adorn / embellish，名词 decoration）；拆音节 de-co-rate（词根 decor，读 /ˈdekəreɪt/）",
                "v. 装饰（= adorn / embellish，名词 ___）；拆音节 ___（词根 ___，读 ___）",
            ),
            (
                "cemetery",
                "n. 墓地（= graveyard），注意拼写全为 e（ce-me-te-ry）",
                "n. 墓地（= graveyard），注意拼写全为 e（___）",
            ),
            (
                "apprenticeship",
                "n. 学徒期（词根 apprentice + -ship，拼写 ap-pren-tice-ship，finish an apprenticeship）",
                "n. 学徒期（词根 ___ + -ship，拼写 ___，finish an ___）",
            ),
            (
                "fragile",
                "adj. 易碎的（= delicate / vulnerable），英音读 /ˈfrædʒaɪl/",
                "adj. 易碎的（= delicate / vulnerable），英音读 ___",
            ),
            # Strict false-positive guardrails (look-alikes & distinct synonyms MUST remain visible)
            (
                "virtuous",
                "adj. 有美德的（名词 virtue，注意区分 virtual，发音 /ˈvɜːtʃuəs/）",
                "adj. 有美德的（名词 ___，注意区分 virtual，发音 ___）",
            ),
            (
                "astounding",
                "adj. 令人震惊的（= astonishing / remarkable，动词 astound）",
                "adj. 令人震惊的（= astonishing / remarkable，动词 ___）",
            ),
            (
                "deceased",
                "adj. 已故的（= dead / late；区分 diseased 与 decreased）",
                "adj. 已故的（= dead / late；区分 diseased 与 decreased）",
            ),
            (
                "capable machines",
                "注意形近词！capable = 有能力的（不是 capital「资本」）",
                "注意形近词！___ = 有能力的（不是 capital「资本」）",
            ),
            (
                "steel industry",
                "n. 钢铁工业（steel，注意与 steal 同音不同拼）",
                "n. 钢铁工业（___，注意与 steal 同音不同拼）",
            ),
            (
                "tributes",
                "n. 致敬（pay tribute to；注意勿混 distribute）",
                "n. 致敬（pay ___ to；注意勿混 distribute）",
            ),
            (
                "outlive",
                "v. 活得更久（out- + live，= outlast，同类 outweigh / outnumber）",
                "v. 活得更久（out- + ___，= outlast，同类 outweigh / outnumber）",
            ),
            (
                "underneath",
                "prep. 在下面（= beneath / under）；underneath their skin = under the skin",
                "prep. 在下面（= beneath / under）；___ their skin = under the skin",
            ),
            (
                "workforce",
                "n. 劳动力（= labour force / employees）",
                "n. 劳动力（= labour force / employees）",
            ),
        ]

        for target, text, expected in cases:
            got = _invoke_workbench_command(
                "clip-mask-spoiler",
                {"text": text, "target": target},
                db_path,
            )["masked"]
            assert got == expected, f"target={target!r}\n  got: {got!r}\n  exp: {expected!r}"

    def test_cloze_self_leak_masking_and_option_bank_mode_routing(self, tmp_path: Path) -> None:
        db_path = tmp_path / "cloze_and_option_bank.db"
        _run_init_db(db_path)

        # 1. Single-word target whose plural also appears later in the same sentence MUST be masked in cloze.after
        occ_id = _invoke_workbench_command(
            "clip-upsert",
            {
                "selected_text": "occupation",
                "context_sentence": (
                    "Workers may need to switch to a different occupation within 15 years, "
                    "and all workers will adapt as their occupations evolve."
                ),
                "meaning": "n. 职业（= job / profession）",
                "skill": "reading",
                "source_test": "剑16 Test 1 Passage 3",
            },
            db_path,
        )["id"]
        occ_res = _invoke_workbench_command("clip-resolve-mode", {"id": occ_id}, db_path)
        assert occ_res["mode"] == "context_cloze"
        assert occ_res["has_usable_cloze_context"] is True
        assert "occupations" not in occ_res["cloze"]["after"]
        assert "as their ___ evolve." in occ_res["cloze"]["after"]

        # 2. Multi-word phrase keeps partial contrast word in surrounding cloze text
        corp_id = _invoke_workbench_command(
            "clip-upsert",
            {
                "selected_text": "corporate revolution",
                "context_sentence": (
                    "Just as the industrial revolution changed farming, "
                    "the corporate revolution enabled mass production."
                ),
                "meaning": "n. 企业革命",
                "skill": "reading",
                "source_test": "剑16 Test 1 Passage 3",
            },
            db_path,
        )["id"]
        corp_res = _invoke_workbench_command("clip-resolve-mode", {"id": corp_id}, db_path)
        assert corp_res["mode"] == "context_cloze"
        assert "industrial revolution" in corp_res["cloze"]["before"]

        # 3. IELTS summary word-bank option list (`A ... B ... C ... D ...`) MUST NOT route to context_cloze
        bank_id = _invoke_workbench_command(
            "clip-upsert",
            {
                "selected_text": "modesty",
                "context_sentence": (
                    "A opinions B confidence C view D modesty E problems "
                    "F objectivity G fairness H experiences I range J reasons"
                ),
                "meaning": "n. 谦逊（形容词 modest = humble）",
                "skill": "reading",
                "source_test": "剑16 Test 2 Passage 3",
            },
            db_path,
        )["id"]
        bank_res = _invoke_workbench_command("clip-resolve-mode", {"id": bank_id}, db_path)
        assert bank_res["has_usable_cloze_context"] is False
        assert bank_res["mode"] == "audio_dictation"

        bank_muted = _invoke_workbench_command(
            "clip-resolve-mode",
            {"id": bank_id, "is_muted": True},
            db_path,
        )
        assert bank_muted["has_usable_cloze_context"] is False
        assert bank_muted["mode"] == "cue_to_expression"

    def test_sprint_queue_prioritizes_high_medium_unrated_low_while_preserving_cooldown_and_spot_check(
        self, tmp_path: Path
    ) -> None:
        db_path = tmp_path / "priority_sprint_queue.db"
        _run_init_db(db_path)

        with _open_connection(db_path) as conn:
            conn.execute(
                """
                INSERT INTO study_clips (
                    id, selected_text, context_sentence, priority, skill, source_test,
                    is_mastered, mastered_at, recall_streak, last_recalled_at, created_at, updated_at
                )
                VALUES
                    -- Overdue mastered spot-checks (>=21d): high priority (#11) must precede older low priority (#10)
                    (10, 'old_low_mastered', 'An old_low_mastered term.', 1, 'reading', '剑16 Test 1 Passage 1', 1, '2026-10-01 10:00:00', 3, '2026-10-02 10:00:00', '2026-10-01 10:00:00', '2026-10-02 10:00:00'),
                    (11, 'high_mastered', 'A high_mastered term.', 3, 'reading', '剑16 Test 1 Passage 1', 1, '2026-11-01 10:00:00', 3, '2026-11-05 10:00:00', '2026-11-01 10:00:00', '2026-11-05 10:00:00'),

                    -- Ready unmastered across all 4 weights (deliberately newer timestamps & higher streaks on lower weights)
                    (20, 'low_due_s2', 'A low_due_s2 jargon term.', 1, 'reading', '剑16 Test 1 Passage 1', 0, NULL, 2, '2026-11-10 10:00:00', '2026-11-30 09:50:00', '2026-11-10 10:00:00'),
                    (21, 'low_fresh', 'A low_fresh jargon term.', 1, 'reading', '剑16 Test 1 Passage 1', 0, NULL, 0, NULL, '2026-11-30 09:55:00', '2026-11-30 09:55:00'),
                    (22, 'unrated_fresh', 'An unrated_fresh clip.', 0, 'reading', '剑16 Test 1 Passage 1', 0, NULL, 0, NULL, '2026-11-29 10:00:00', '2026-11-29 10:00:00'),
                    (23, 'med_fresh', 'A med_fresh clip.', 2, 'reading', '剑16 Test 1 Passage 1', 0, NULL, 0, NULL, '2026-11-28 10:00:00', '2026-11-28 10:00:00'),
                    (24, 'med_due_s1', 'A med_due_s1 clip.', 2, 'reading', '剑16 Test 1 Passage 1', 0, NULL, 1, '2026-11-25 10:00:00', '2026-11-20 10:00:00', '2026-11-25 10:00:00'),
                    (25, 'high_fresh', 'A high_fresh clip.', 3, 'reading', '剑16 Test 1 Passage 1', 0, NULL, 0, NULL, '2026-11-15 10:00:00', '2026-11-15 10:00:00'),
                    (26, 'high_due_s1', 'A high_due_s1 clip.', 3, 'reading', '剑16 Test 1 Passage 1', 0, NULL, 1, '2026-11-26 10:00:00', '2026-11-14 10:00:00', '2026-11-26 10:00:00'),
                    (27, 'high_due_s2', 'A high_due_s2 clip.', 3, 'reading', '剑16 Test 1 Passage 1', 0, NULL, 2, '2026-11-20 10:00:00', '2026-11-13 10:00:00', '2026-11-20 10:00:00'),

                    -- High-priority clip STILL cooling down (streak=1 recalled 1 day ago < 2d cooldown): must stay excluded unless opt-in
                    (28, 'high_cooling', 'A high_cooling clip.', 3, 'reading', '剑16 Test 1 Passage 1', 0, NULL, 1, '2026-11-29 10:00:00', '2026-11-29 10:00:00', '2026-11-29 10:00:00');
                """
            )
            conn.commit()

        now_str = "2026-11-30 10:00:00"
        q = _invoke_workbench_command(
            "clip-sprint-queue",
            {"now": now_str, "max_count": 20},
            db_path,
        )
        ids = [item["clip"]["id"] for item in q["items"]]
        # Spot-checks first (#11 high > #10 low), then unmastered by effective rank:
        # high (3): #27 (s2) -> #26 (s1) -> #25 (s0)
        # medium (2): #24 (s1) -> #23 (s0)
        # unrated (0): #22 (s0)
        # low (1): #20 (s2) -> #21 (s0)
        assert ids == [11, 10, 27, 26, 25, 24, 23, 22, 20, 21]
        assert q["items"][0]["is_long_term_spot_check"] is True
        assert q["items"][1]["is_long_term_spot_check"] is True
        assert [item["clip"]["priority"] for item in q["items"][2:]] == [3, 3, 3, 2, 2, 0, 1, 1]
        assert q["cooling_down_count"] == 1
        assert q["earliest_next_ready_days"] == 1
        assert q["ready_unmastered_count"] == 8

        # Opt-in early cooldown appends #28 with is_early_cooldown_practice=True
        q_early = _invoke_workbench_command(
            "clip-sprint-queue",
            {"now": now_str, "max_count": 20, "include_early_cooldown": True},
            db_path,
        )
        assert [item["clip"]["id"] for item in q_early["items"]] == [11, 10, 27, 26, 25, 24, 23, 22, 20, 21, 28]
        assert q_early["items"][-1]["is_early_cooldown_practice"] is True

        # CLI `--db` invocation (no stdin required) returns the same high > medium > unrated > low order
        q_cli = _invoke_workbench_cli_args(
            ["clip-sprint-queue", "--db", str(db_path), "--now", now_str, "--max-count", "20"],
            db_path,
        )
        assert [item["clip"]["id"] for item in q_cli["items"]] == [11, 10, 27, 26, 25, 24, 23, 22, 20, 21]


class TestDashboardFourSkillDiagnostics:
    def test_empty_database_defaults_weakest_skill_to_listening_with_empty_breakdowns(
        self, tmp_path: Path
    ) -> None:
        db_path = tmp_path / "empty_ielts.db"
        _run_init_db(db_path)

        diag = _invoke_workbench_command("dashboard-diagnostics", {}, db_path)
        assert diag["weakest_skill"] == "listening"
        assert diag["listening_errors"] == []
        assert diag["reading_errors"] == []
        assert diag["writing_criteria"]["graded_count"] == 0
        assert diag["speaking_criteria"]["session_count"] == 0
        assert diag["recent_speaking"] == []

    def test_four_skill_dataset_computes_accurate_breakdowns_and_ignores_ungraded_essays(
        self, tmp_path: Path
    ) -> None:
        db_path = tmp_path / "four_skill.db"
        seed = json.loads(
            (FIXTURES_DIR / "dashboard_four_skill_seed.json").read_text(encoding="utf-8")
        )
        _seed_four_skill_database(db_path, seed)

        diag = _invoke_workbench_command("dashboard-diagnostics", {}, db_path)

        # Weakest skill: listening (6.0) vs reading (7.0), writing (6.25), speaking (6.5 / 6.67)
        assert diag["weakest_skill"] == "listening"

        # Listening top-4 errors (15 total errors; 5th category vocab_blocker=1 must be excluded)
        # Also verifies agy_error_type overrides auto_error_type on q19 (distractor_trap)
        l_errors = diag["listening_errors"]
        assert len(l_errors) == 4
        assert [(e["error_type"], e["count"]) for e in l_errors] == [
            ("lost_track", 5),
            ("distractor_trap", 4),
            ("spelling_form", 3),
            ("paraphrase_miss", 2),
        ]
        assert l_errors[0]["percentage"] == pytest.approx(5 / 15, abs=0.01)
        assert l_errors[1]["percentage"] == pytest.approx(4 / 15, abs=0.01)
        assert l_errors[2]["percentage"] == pytest.approx(3 / 15, abs=0.01)
        assert l_errors[3]["percentage"] == pytest.approx(2 / 15, abs=0.01)

        # Listening P1-P4 accuracies
        l_parts = {p["part"]: p for p in diag["listening_parts"]}
        assert set(l_parts.keys()) == {1, 2, 3, 4}
        assert l_parts[1]["total"] == 10 and l_parts[1]["accuracy"] == pytest.approx(0.9, abs=1e-4)
        assert l_parts[2]["total"] == 10 and l_parts[2]["accuracy"] == pytest.approx(0.6, abs=1e-4)
        assert l_parts[3]["total"] == 10 and l_parts[3]["accuracy"] == pytest.approx(0.5, abs=1e-4)
        assert l_parts[4]["total"] == 10 and l_parts[4]["accuracy"] == pytest.approx(0.5, abs=1e-4)

        # Reading top-4 errors (10 total errors; q12 agy_error_type='tfng_logic' overrides 'needs_review')
        r_errors = diag["reading_errors"]
        assert len(r_errors) == 4
        assert [(e["error_type"], e["count"]) for e in r_errors] == [
            ("tfng_logic", 4),
            ("paraphrase_miss", 3),
            ("locator_miss", 2),
            ("long_sentence", 1),
        ]
        assert r_errors[0]["percentage"] == pytest.approx(0.4, abs=0.01)
        assert r_errors[1]["percentage"] == pytest.approx(0.3, abs=0.01)
        assert r_errors[2]["percentage"] == pytest.approx(0.2, abs=0.01)
        assert r_errors[3]["percentage"] == pytest.approx(0.1, abs=0.01)

        # Reading P1-P3 passage accuracies (13, 13, 14 questions)
        r_passages = {p["part"]: p for p in diag["reading_passages"]}
        assert set(r_passages.keys()) == {1, 2, 3}
        assert r_passages[1]["total"] == 13 and r_passages[1]["accuracy"] == pytest.approx(11 / 13, abs=1e-4)
        assert r_passages[2]["total"] == 13 and r_passages[2]["accuracy"] == pytest.approx(10 / 13, abs=1e-4)
        assert r_passages[3]["total"] == 14 and r_passages[3]["accuracy"] == pytest.approx(9 / 14, abs=1e-4)

        # Writing criteria & task averages must strictly ignore status='submitted' essays
        w_crit = diag["writing_criteria"]
        assert w_crit["graded_count"] == 2
        assert w_crit["tr"] == pytest.approx(5.5, abs=1e-4)
        assert w_crit["cc"] == pytest.approx(6.5, abs=1e-4)
        assert w_crit["lr"] == pytest.approx(6.5, abs=1e-4)
        assert w_crit["gra"] == pytest.approx(5.5, abs=1e-4)

        w_tasks = {t["task_type"]: t for t in diag["writing_tasks"]}
        assert set(w_tasks.keys()) == {"task1", "task2"}
        assert w_tasks["task1"]["count"] == 1 and w_tasks["task1"]["average_band"] == pytest.approx(6.5, abs=1e-4)
        assert w_tasks["task2"]["count"] == 1 and w_tasks["task2"]["average_band"] == pytest.approx(6.0, abs=1e-4)

        # Speaking criteria across all 6 sessions + max-5 recent sessions ordered chronologically
        s_crit = diag["speaking_criteria"]
        assert s_crit["session_count"] == 6
        assert s_crit["fc"] == pytest.approx(6.0, abs=1e-4)
        assert s_crit["lr"] == pytest.approx(5.5, abs=1e-4)
        assert s_crit["gra"] == pytest.approx(5.5, abs=1e-4)
        assert s_crit["p"] == pytest.approx(6.0, abs=1e-4)

        recent_s = diag["recent_speaking"]
        assert len(recent_s) == 5
        assert [s["practiced_date"] for s in recent_s] == [
            "2026-12-02",
            "2026-12-03",
            "2026-12-04",
            "2026-12-05",
            "2026-12-06",
        ]
        assert recent_s[0]["topic_title"] == "Urban Green Spaces"
        assert recent_s[0]["band_overall"] == pytest.approx(6.5, abs=1e-4)
        assert recent_s[-1]["topic_title"] == "Lifelong Skill Learning"
        assert recent_s[-1]["band_overall"] == pytest.approx(7.0, abs=1e-4)

    def test_reading_diagnostics_caps_at_top_four_and_includes_guessed_lucky_items(
        self, tmp_path: Path
    ) -> None:
        db_path = tmp_path / "reading_top4.db"
        _run_init_db(db_path)

        with _open_connection(db_path) as conn:
            log_id = conn.execute(
                """
                INSERT INTO practice_logs (practiced_date, skill, source_site, test_name, raw_score, band_score)
                VALUES ('2026-12-07', 'reading', 'koolearn', '剑18 Test 4', 28, 6.5);
                """
            ).lastrowid
            # 5 distinct categories: tfng_logic (5), guessed_lucky via is_correct=1 & is_guessed=1 (4),
            # paraphrase_miss (3), detail_trap (2), time_out (1 -> excluded from Top 4)
            rows: list[tuple[int, int, int, int, str]] = []
            q = 1
            for _ in range(5):
                rows.append((q, 1, 0, 0, "tfng_logic"))
                q += 1
            for _ in range(4):
                rows.append((q, 2, 1, 1, "guessed_lucky"))
                q += 1
            for _ in range(3):
                rows.append((q, 2, 0, 0, "paraphrase_miss"))
                q += 1
            for _ in range(2):
                rows.append((q, 3, 0, 0, "detail_trap"))
                q += 1
            rows.append((q, 3, 0, 0, "time_out"))

            for q_num, part, is_correct, is_guessed, err in rows:
                conn.execute(
                    """
                    INSERT INTO question_items (
                        log_id, q_num, part, user_answer, correct_answer,
                        is_correct, is_guessed, auto_error_type, agy_error_type
                    )
                    VALUES (?, ?, ?, ?, 'TRUE', ?, ?, ?, '');
                    """,
                    (
                        log_id,
                        q_num,
                        part,
                        "TRUE" if is_correct else "FALSE",
                        is_correct,
                        is_guessed,
                        err,
                    ),
                )
            conn.commit()

        diag = _invoke_workbench_command("dashboard-diagnostics", {}, db_path)
        r_errors = diag["reading_errors"]
        assert len(r_errors) == 4
        assert [(e["error_type"], e["count"]) for e in r_errors] == [
            ("tfng_logic", 5),
            ("guessed_lucky", 4),
            ("paraphrase_miss", 3),
            ("detail_trap", 2),
        ]

    def test_weakest_skill_selects_lowest_active_skill_across_partial_and_full_profiles(
        self, tmp_path: Path
    ) -> None:
        # Case 1: Only reading (7.5) and writing (5.5) exist -> writing is weakest active skill
        partial_db = tmp_path / "partial.db"
        _run_init_db(partial_db)
        with _open_connection(partial_db) as conn:
            conn.execute(
                """
                INSERT INTO practice_logs (practiced_date, skill, test_name, band_score)
                VALUES ('2026-12-01', 'reading', '剑18 Test 1', 7.5),
                       ('2026-12-02', 'writing', '剑18 Test 1 Task 2', 5.5);
                """
            )
            conn.commit()
        assert (
            _invoke_workbench_command("dashboard-diagnostics", {}, partial_db)["weakest_skill"]
            == "writing"
        )

        # Case 2: All 4 skills present, speaking lowest (5.5)
        speaking_low_db = tmp_path / "speaking_low.db"
        _run_init_db(speaking_low_db)
        with _open_connection(speaking_low_db) as conn:
            conn.execute(
                """
                INSERT INTO practice_logs (practiced_date, skill, test_name, band_score)
                VALUES ('2026-12-01', 'listening', '剑18 Test 1', 7.0),
                       ('2026-12-01', 'reading', '剑18 Test 1', 7.5),
                       ('2026-12-01', 'writing', '剑18 Test 1', 6.5),
                       ('2026-12-01', 'speaking', 'Urban Parks', 5.5);
                """
            )
            conn.commit()
        assert (
            _invoke_workbench_command("dashboard-diagnostics", {}, speaking_low_db)["weakest_skill"]
            == "speaking"
        )

        # Case 3: All 4 skills present, reading lowest (5.5)
        reading_low_db = tmp_path / "reading_low.db"
        _run_init_db(reading_low_db)
        with _open_connection(reading_low_db) as conn:
            conn.execute(
                """
                INSERT INTO practice_logs (practiced_date, skill, test_name, band_score)
                VALUES ('2026-12-01', 'listening', '剑18 Test 1', 7.0),
                       ('2026-12-01', 'reading', '剑18 Test 1', 5.5),
                       ('2026-12-01', 'writing', '剑18 Test 1', 6.5),
                       ('2026-12-01', 'speaking', 'Urban Parks', 6.5);
                """
            )
            conn.commit()
        assert (
            _invoke_workbench_command("dashboard-diagnostics", {}, reading_low_db)["weakest_skill"]
            == "reading"
        )


class TestCaptureFingerprintLookup:
    def test_fingerprint_lookup_detects_practice_and_writing_records_and_ignores_empty_key(
        self, tmp_path: Path
    ) -> None:
        db_path = tmp_path / "fingerprints.db"
        _run_init_db(db_path)

        with _open_connection(db_path) as conn:
            conn.execute(
                """
                INSERT INTO practice_logs (
                    practiced_date, skill, source_site, test_name, raw_score, band_score, capture_fingerprint
                )
                VALUES ('2026-12-03', 'listening', 'koolearn', '剑18 Test 1', 25, 6.0, 'koolearn:result:9981'),
                       ('2026-12-03', 'reading', 'koolearn', '剑18 Test 2', 30, 7.0, '');
                """
            )
            conn.execute(
                """
                INSERT INTO writing_submissions (
                    task_type, test_name, prompt_text, essay_text, word_count, status, capture_fingerprint
                )
                VALUES ('task2', '剑18 Test 2 Task 2', 'Prompt', 'Essay body', 260, 'submitted', 'koolearn:writing:note-4412'),
                       ('task1', '剑18 Test 1 Task 1', 'Chart prompt', 'Chart essay', 160, 'submitted', '');
                """
            )
            conn.commit()

        assert _invoke_workbench_command(
            "capture-fingerprint-exists", {"fingerprint": "koolearn:result:9981"}, db_path
        ) == {"exists": True}
        assert _invoke_workbench_command(
            "capture-fingerprint-exists", {"fingerprint": "koolearn:writing:note-4412"}, db_path
        ) == {"exists": True}
        assert _invoke_workbench_command(
            "capture-fingerprint-exists", {"fingerprint": "koolearn:result:never-seen"}, db_path
        ) == {"exists": False}
        assert _invoke_workbench_command(
            "capture-fingerprint-exists", {"fingerprint": ""}, db_path
        ) == {"exists": False}

    def test_saving_duplicate_capture_fingerprint_merges_in_place_and_preserves_agy_diagnosis(
        self, tmp_path: Path
    ) -> None:
        db_path = tmp_path / "merge_captures.db"
        _run_init_db(db_path)

        payload_first = {
            "source_url": "https://liuxue.koolearn.com/ielts/read/result/?id=4217&test=90002001",
            "page_title": "剑16 Test 1 Passage 1",
            "skill_hint": "reading",
            "source_fingerprint": "koolearn:reading:result:90002001",
            "dom": {"title": "剑16 Test 1 Passage 1"},
            "network_cache": [
                {
                    "url": "https://liuxue.koolearn.com/api/read/report?testResultId=90002001",
                    "method": "GET",
                    "status": 200,
                    "body": {
                        "code": 0,
                        "data": {
                            "paperName": "剑16 Test 1 Passage 1",
                            "skill": "reading",
                            "questions": [
                                {"q_num": 1, "part": 1, "correct_answer": "FALSE", "user_answer": "FALSE", "is_correct": True, "is_guessed": False},
                                {"q_num": 2, "part": 1, "correct_answer": "game", "user_answer": "agile", "is_correct": False, "is_guessed": False},
                            ],
                        },
                    },
                }
            ],
        }

        first_res = _invoke_workbench_command("save-capture", payload_first, db_path)
        assert first_res["mode"] == "objective"
        first_id = first_res["id"]

        # Simulate AGY writing semantic attribution on the wrong question
        with _open_connection(db_path) as conn:
            conn.execute(
                """
                UPDATE question_items
                SET agy_error_type = 'paraphrase_miss',
                    agy_diagnosis = '错过 similar to 与 appeared to be 同义替换'
                WHERE log_id = ? AND q_num = 2;
                """,
                (first_id,),
            )
            conn.commit()

        # Re-capture the EXACT same fingerprint with Q1 now marked guessed
        payload_second = json.loads(json.dumps(payload_first))
        payload_second["network_cache"][0]["body"]["data"]["questions"][0]["is_guessed"] = True
        second_res = _invoke_workbench_command("save-capture", payload_second, db_path)
        assert second_res["id"] == first_id

        # A distinct fingerprint must still create a separate practice_logs row
        payload_other = json.loads(json.dumps(payload_first))
        payload_other["source_fingerprint"] = "koolearn:reading:result:90002009"
        other_res = _invoke_workbench_command("save-capture", payload_other, db_path)
        assert other_res["id"] != first_id

        with _open_connection(db_path) as conn:
            log_count = conn.execute("SELECT COUNT(*) FROM practice_logs;").fetchone()[0]
            assert log_count == 2
            q1 = conn.execute(
                "SELECT is_guessed, auto_error_type FROM question_items WHERE log_id = ? AND q_num = 1;",
                (first_id,),
            ).fetchone()
            assert q1 == (1, "guessed_lucky")
            q2 = conn.execute(
                "SELECT agy_error_type, agy_diagnosis FROM question_items WHERE log_id = ? AND q_num = 2;",
                (first_id,),
            ).fetchone()
            assert q2 == ("paraphrase_miss", "错过 similar to 与 appeared to be 同义替换")


class TestClipMeaningRoutingContract:
    """Regression guards ensuring SOP 2/3/6 separation between system `meaning` and user-owned `note`."""

    @staticmethod
    def _extract_brace_block(source: str, open_brace_idx: int) -> str:
        depth = 0
        for idx in range(open_brace_idx, len(source)):
            ch = source[idx]
            if ch == "{":
                depth += 1
            elif ch == "}":
                depth -= 1
                if depth == 0:
                    return source[open_brace_idx : idx + 1]
        raise AssertionError("Unbalanced braces while inspecting Swift source")

    def test_selection_clip_draft_and_database_manager_forward_meaning_independently(
        self, tmp_path: Path
    ) -> None:
        models_src = (REPO_ROOT / "app" / "Sources" / "Data" / "Models.swift").read_text(
            encoding="utf-8"
        )
        draft_match = re.search(r"public struct SelectionClipDraft\b[^{]*\{", models_src)
        assert draft_match is not None, "SelectionClipDraft struct missing in Models.swift"
        draft_body = self._extract_brace_block(models_src, draft_match.end() - 1)
        assert "public var meaning: String" in draft_body
        assert 'meaning: String = ""' in draft_body
        assert 'decodeIfPresent(String.self, forKey: .meaning) ?? ""' in draft_body

        db_src = (REPO_ROOT / "app" / "Sources" / "Data" / "DatabaseManager.swift").read_text(
            encoding="utf-8"
        )
        upsert_match = re.search(
            r"public func upsertStudyClip\s*\(\s*_\s+draft\s*:\s*SelectionClipDraft\s*\)[^{]*\{",
            db_src,
        )
        assert upsert_match is not None, "upsertStudyClip(_ draft: SelectionClipDraft) missing"
        upsert_body = self._extract_brace_block(db_src, upsert_match.end() - 1)
        assert "note: draft.note" in upsert_body
        assert "meaning: draft.meaning" in upsert_body

        # Behavioral verification via SQLite/CLI upsert path
        db_path = tmp_path / "meaning_routing.db"
        _run_init_db(db_path)
        sentence = (
            "In several parts of the world, a growing number of residents are keen to uncover "
            "the historical background of their homes."
        )
        hint = "热衷于发掘……的历史背景（同义替换 become interested in finding out about the history of）"

        first = _invoke_workbench_command(
            "clip-upsert",
            {
                "selected_text": "keen to uncover the historical background",
                "context_sentence": sentence,
                "highlight_start": 66,
                "highlight_end": 107,
                "note": "",
                "meaning": hint,
                "skill": "writing",
                "source_test": "剑16 Test 1 Task 2",
            },
            db_path,
        )
        assert first["inserted"] is True
        assert first["clip"]["note"] == ""
        assert first["clip"]["meaning"] == hint

        # User adds personal note without meaning -> meaning MUST remain intact
        with_user_note = _invoke_workbench_command(
            "clip-upsert",
            {
                "selected_text": "keen to uncover the historical background",
                "context_sentence": sentence,
                "note": "大作文开头段可用",
                "meaning": "",
                "skill": "writing",
                "source_test": "剑16 Test 1 Task 2",
            },
            db_path,
        )
        assert with_user_note["inserted"] is False
        assert with_user_note["id"] == first["id"]
        assert with_user_note["clip"]["note"] == "大作文开头段可用"
        assert with_user_note["clip"]["meaning"] == hint

        # Re-clipping same target with empty note and enriched meaning MUST preserve user note
        enriched_hint = f"{hint}；搭配 be keen to do sth."
        reclipped = _invoke_workbench_command(
            "clip-upsert",
            {
                "selected_text": "keen to uncover the historical background",
                "context_sentence": sentence,
                "note": "",
                "meaning": enriched_hint,
                "skill": "writing",
                "source_test": "剑16 Test 1 Task 2",
            },
            db_path,
        )
        assert reclipped["inserted"] is False
        assert reclipped["id"] == first["id"]
        assert reclipped["clip"]["note"] == "大作文开头段可用"
        assert reclipped["clip"]["meaning"] == enriched_hint

    def test_review_selection_payload_and_overlay_route_hints_to_meaning_never_user_note(
        self,
    ) -> None:
        text_view_src = (
            REPO_ROOT / "app" / "Sources" / "Views" / "Shared" / "Text" / "ReviewSelectableTextView.swift"
        ).read_text(encoding="utf-8")

        # Keep initializer parameter backwards-compatible while routing noteHint -> meaning
        payload_match = re.search(r"public struct ReviewClipSelectionPayload\b[^{]*\{", text_view_src)
        assert payload_match is not None
        payload_body = self._extract_brace_block(text_view_src, payload_match.end() - 1)
        assert 'noteHint: String = ""' in payload_body

        to_draft_match = re.search(r"public func toSelectionClipDraft\s*\([^{]*\{", payload_body)
        assert to_draft_match is not None
        to_draft_body = self._extract_brace_block(payload_body, to_draft_match.end() - 1)
        assert 'note: ""' in to_draft_body
        assert "note: noteHint" not in to_draft_body
        assert "meaning: noteHint" in to_draft_body

        # Clippable targets must NOT attach sluggish native AppKit `.toolTip`; they use our silky hover card
        decorate_match = re.search(
            r"private static func decorateAttributedStringWithRanges\s*\([^{]*\{", text_view_src
        )
        assert decorate_match is not None
        decorate_body = self._extract_brace_block(text_view_src, decorate_match.end() - 1)
        assert ".toolTip" not in decorate_body

        # ReviewSelectableNSTextView tracks hover via a single visible-rect NSTrackingArea only when clippableRanges is non-empty
        tracking_match = re.search(r"public override func updateTrackingAreas\s*\(\s*\)[^{]*\{", text_view_src)
        assert tracking_match is not None
        tracking_body = self._extract_brace_block(text_view_src, tracking_match.end() - 1)
        assert "guard !clippableRanges.isEmpty else { return }" in tracking_body
        assert ".mouseMoved" in tracking_body
        assert ".mouseEnteredAndExited" in tracking_body
        assert ".inVisibleRect" in tracking_body
        assert "hoverSink.handleClippableTargetHover(" in text_view_src
        assert "hoverSink?.handleClippableTargetHoverExit(" in text_view_src
        assert "hoverSink.handleClippableTargetClick(" in text_view_src
        assert "dismissHoverPreviewIfNeeded(reason: .dragSelectionStart)" in text_view_src
        assert "dismissHoverPreviewIfNeeded(reason: .contextMenu)" in text_view_src

        # SelectionClipHostOverlay forwards meaning, keeps note strictly user-owned, and drives the silky hover state machine
        overlay_src = (
            REPO_ROOT / "app" / "Sources" / "Views" / "Shared" / "SelectionClipHostOverlay.swift"
        ).read_text(encoding="utf-8")
        assert "public final class SelectionClipHostBox: ObservableObject" in overlay_src
        assert "extension SelectionClipHostController: ReviewClipHoverSink" in overlay_src
        assert "hoverOpenDelayNs" in overlay_src
        assert "hoverTargetExitGraceNs" in overlay_src
        assert "hoverPopoverExitGraceNs" in overlay_src
        assert "setPointerInsidePopover(" in overlay_src
        assert "pinActiveDraft()" in overlay_src
        assert "NSWindow.didResignKeyNotification" in overlay_src
        assert "NSScrollView.willStartLiveScrollNotification" in overlay_src
        assert "SelectionPopoverPlacement.estimatedHeight(for: draft)" in overlay_src
        assert "controller.setPointerInsidePopover(isInside)" in overlay_src

        present_match = re.search(r"public func present\s*\([^{]*\{", overlay_src)
        assert present_match is not None
        present_body = self._extract_brace_block(overlay_src, present_match.end() - 1)
        present_code_lines = "\n".join(
            line for line in present_body.splitlines() if not line.lstrip().startswith("//")
        )
        assert "draft?.meaning" not in present_code_lines
        assert "draft.meaning" not in present_code_lines
        assert "draft.note" in present_code_lines

        save_match = re.search(r"public func save\s*\([^{]*\{", overlay_src)
        assert save_match is not None
        save_body = self._extract_brace_block(overlay_src, save_match.end() - 1)
        assert "note: resolvedNote," in save_body
        assert "meaning: resolvedMeaning," in save_body

        # SelectionClipPopoverView renders read-only meaning preview, already-clipped state, and pins on note expand
        popover_src = (
            REPO_ROOT / "app" / "Sources" / "Views" / "Shared" / "SelectionClipPopoverView.swift"
        ).read_text(encoding="utf-8")
        assert "static func estimatedHeight(for draft: SelectionClipDraft)" in popover_src
        assert "draft.meaning" in popover_src
        assert "Text(trimmedMeaning)" in popover_src
        assert "text: $note" in popover_src
        assert "isAlreadyClipped" in popover_src
        assert 'DSSecondaryButton(' in popover_src
        assert "onPinInteraction?()" in popover_src

        # WritingReviewView & SpeakingReviewView must use SelectionClipHostBox (zero full-pane redraw on hover/click)
        for review_rel in (
            "app/Sources/Views/Review/WritingReviewView.swift",
            "app/Sources/Views/Review/SpeakingReviewView.swift",
        ):
            review_src = (REPO_ROOT / review_rel).read_text(encoding="utf-8")
            assert "SelectionClipHostBox()" in review_src, f"{review_rel} must use SelectionClipHostBox"
            assert "@StateObject private var leftClipController = SelectionClipHostController()" not in review_src
            assert "@StateObject private var rightClipController = SelectionClipHostController()" not in review_src
            assert "@State private var lastPresentedClipText" not in review_src
            assert "clipTargetContext: ReviewClipTargetContext(" in review_src

        # No SelectionClipDraft(...) constructor across app/Sources/ may prefill user `note:` with hints
        sources_root = REPO_ROOT / "app" / "Sources"
        draft_calls = 0
        for swift_file in sorted(sources_root.rglob("*.swift")):
            content = swift_file.read_text(encoding="utf-8")
            for match in re.finditer(r"SelectionClipDraft\s*\(", content):
                draft_calls += 1
                # Capture balanced call arguments
                depth = 0
                end_idx = match.end() - 1
                for idx in range(match.end() - 1, len(content)):
                    if content[idx] == "(":
                        depth += 1
                    elif content[idx] == ")":
                        depth -= 1
                        if depth == 0:
                            end_idx = idx
                            break
                call_args = content[match.end() : end_idx]
                note_arg = re.search(r"\bnote\s*:\s*([^,\n)]+)", call_args)
                assert note_arg is None or note_arg.group(1).strip() == '""', (
                    f"{swift_file.relative_to(REPO_ROOT)} pre-fills SelectionClipDraft.note with "
                    f"{note_arg.group(1).strip()!r}; route system hints to `meaning:` instead"
                )
        assert draft_calls >= 6, f"Expected >= 6 SelectionClipDraft call sites, found {draft_calls}"
