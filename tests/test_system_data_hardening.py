from __future__ import annotations

import hashlib
import json
import os
import re
import sqlite3
import subprocess
from pathlib import Path

import pytest

from conftest import (
    APP_SOURCES,
    CLI_BIN,
    compile_and_run_swift,
    create_attachment,
    db_indexes,
    init_db,
    open_conn,
    run_cli_json,
    run_cli_raw,
)


def _create_synthetic_v12_db(db_path: Path, *, with_speaking_dups: bool = False) -> None:
    """Create a realistic v12 (user_version=1200) DB lacking v13 canonical columns."""
    with sqlite3.connect(str(db_path)) as conn:
        conn.executescript(
            """
            PRAGMA journal_mode = WAL;
            PRAGMA foreign_keys = ON;
            CREATE TABLE settings (key TEXT PRIMARY KEY, value TEXT NOT NULL);
            INSERT INTO settings (key, value) VALUES ('schema_version', '12.0');
            CREATE TABLE practice_logs (
                id INTEGER PRIMARY KEY AUTOINCREMENT,
                practiced_date TEXT NOT NULL,
                skill TEXT NOT NULL CHECK (skill IN ('listening','reading')),
                test_name TEXT NOT NULL,
                raw_score INTEGER,
                band_score REAL,
                capture_fingerprint TEXT NOT NULL DEFAULT '',
                source_url TEXT NOT NULL DEFAULT ''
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
                is_correct INTEGER NOT NULL DEFAULT 0,
                is_guessed INTEGER NOT NULL DEFAULT 0,
                auto_error_type TEXT NOT NULL DEFAULT '',
                agy_error_type TEXT NOT NULL DEFAULT '',
                agy_diagnosis TEXT NOT NULL DEFAULT '',
                group_index INTEGER NOT NULL DEFAULT 0,
                options_json TEXT NOT NULL DEFAULT '[]',
                official_explanation TEXT NOT NULL DEFAULT '',
                evidence_anchor_json TEXT NOT NULL DEFAULT '{}'
            );
            CREATE TABLE practice_materials (
                id INTEGER PRIMARY KEY AUTOINCREMENT,
                log_id INTEGER NOT NULL REFERENCES practice_logs(id) ON DELETE CASCADE,
                part INTEGER NOT NULL,
                title TEXT NOT NULL DEFAULT '',
                content_blocks_json TEXT NOT NULL DEFAULT '[]',
                question_groups_json TEXT NOT NULL DEFAULT '[]',
                audio_url TEXT NOT NULL DEFAULT '',
                audio_local_path TEXT NOT NULL DEFAULT '',
                UNIQUE (log_id, part)
            );
            CREATE TABLE raw_captures (
                id INTEGER PRIMARY KEY AUTOINCREMENT,
                source_url TEXT NOT NULL DEFAULT '',
                page_title TEXT NOT NULL DEFAULT '',
                skill_hint TEXT NOT NULL DEFAULT '',
                payload_json TEXT NOT NULL,
                status TEXT NOT NULL DEFAULT 'pending',
                created_at TEXT NOT NULL DEFAULT (datetime('now'))
            );
            CREATE TABLE writing_submissions (
                id INTEGER PRIMARY KEY AUTOINCREMENT,
                practiced_date TEXT NOT NULL,
                task_type TEXT NOT NULL CHECK (task_type IN ('task1','task2')),
                test_name TEXT DEFAULT '',
                prompt_text TEXT NOT NULL DEFAULT '',
                image_paths_json TEXT NOT NULL DEFAULT '[]',
                essay_text TEXT NOT NULL,
                word_count INTEGER NOT NULL,
                duration_sec INTEGER DEFAULT 0,
                status TEXT NOT NULL DEFAULT 'submitted' CHECK (status IN ('submitted','graded')),
                band_overall REAL, tr_score REAL, cc_score REAL, lr_score REAL, gra_score REAL,
                review_json TEXT NOT NULL DEFAULT '{}',
                capture_fingerprint TEXT NOT NULL DEFAULT '',
                source_url TEXT NOT NULL DEFAULT ''
            );
            CREATE TABLE speaking_sessions (
                id INTEGER PRIMARY KEY AUTOINCREMENT,
                practiced_date TEXT NOT NULL,
                topic_title TEXT NOT NULL,
                part_scope TEXT NOT NULL DEFAULT '',
                status TEXT NOT NULL DEFAULT 'graded' CHECK (status IN ('recorded','graded')),
                band_overall REAL, fc_score REAL, lr_score REAL, gra_score REAL, p_score REAL,
                review_json TEXT NOT NULL DEFAULT '{}',
                capture_fingerprint TEXT NOT NULL DEFAULT '',
                source_url TEXT NOT NULL DEFAULT ''
            );
            CREATE TABLE speaking_turns (
                id INTEGER PRIMARY KEY AUTOINCREMENT,
                session_id INTEGER NOT NULL REFERENCES speaking_sessions(id) ON DELETE CASCADE,
                part INTEGER NOT NULL CHECK (part IN (1, 2, 3)),
                turn_order INTEGER NOT NULL,
                source_question_key TEXT NOT NULL DEFAULT '',
                examiner_question TEXT NOT NULL,
                question_audio_url TEXT NOT NULL DEFAULT '',
                question_audio_local_path TEXT NOT NULL DEFAULT '',
                question_audio_duration_sec REAL,
                user_audio_url TEXT NOT NULL DEFAULT '',
                user_audio_local_path TEXT NOT NULL DEFAULT '',
                user_audio_duration_sec REAL,
                user_transcript TEXT NOT NULL DEFAULT '',
                analysis_json TEXT NOT NULL DEFAULT '{}',
                model_answer_text TEXT NOT NULL DEFAULT '',
                model_answer_audio_local_path TEXT NOT NULL DEFAULT '',
                model_answer_audio_duration_sec REAL
            );
            CREATE TABLE study_clips (
                id INTEGER PRIMARY KEY AUTOINCREMENT,
                selected_text TEXT NOT NULL,
                context_sentence TEXT NOT NULL DEFAULT '',
                highlight_start INTEGER NOT NULL DEFAULT 0,
                highlight_end INTEGER NOT NULL DEFAULT 0,
                note TEXT NOT NULL DEFAULT '',
                meaning TEXT NOT NULL DEFAULT '',
                priority INTEGER NOT NULL DEFAULT 0,
                skill TEXT NOT NULL DEFAULT 'reading',
                source_test TEXT NOT NULL DEFAULT '',
                source_url TEXT NOT NULL DEFAULT '',
                is_mastered INTEGER NOT NULL DEFAULT 0,
                mastered_at TEXT,
                recall_streak INTEGER NOT NULL DEFAULT 0,
                last_recalled_at TEXT,
                created_at TEXT NOT NULL DEFAULT (datetime('now')),
                updated_at TEXT NOT NULL DEFAULT (datetime('now'))
            );
            CREATE TABLE review_drills (
                id INTEGER PRIMARY KEY AUTOINCREMENT,
                skill TEXT NOT NULL CHECK (skill IN ('listening','reading','writing','speaking')),
                log_id INTEGER REFERENCES practice_logs(id) ON DELETE CASCADE,
                question_item_id INTEGER REFERENCES question_items(id) ON DELETE CASCADE,
                writing_submission_id INTEGER REFERENCES writing_submissions(id) ON DELETE CASCADE,
                speaking_session_id INTEGER REFERENCES speaking_sessions(id) ON DELETE CASCADE,
                speaking_turn_id INTEGER REFERENCES speaking_turns(id) ON DELETE CASCADE,
                sort_order INTEGER NOT NULL DEFAULT 1,
                payload_json TEXT NOT NULL DEFAULT '{}',
                explanation TEXT NOT NULL DEFAULT '',
                review_status TEXT NOT NULL DEFAULT 'pending',
                user_audio_local_path TEXT NOT NULL DEFAULT '',
                user_audio_duration_sec REAL,
                user_transcript TEXT NOT NULL DEFAULT '',
                agy_feedback TEXT NOT NULL DEFAULT ''
            );
            CREATE TABLE obs_sessions (
                session_id TEXT PRIMARY KEY,
                started_at TEXT NOT NULL,
                ended_at TEXT,
                app_version TEXT NOT NULL DEFAULT '',
                build_version TEXT NOT NULL DEFAULT '',
                git_sha TEXT NOT NULL DEFAULT '',
                os_version TEXT NOT NULL DEFAULT '',
                schema_version TEXT NOT NULL DEFAULT ''
            );
            CREATE TABLE obs_ui_events (
                id INTEGER PRIMARY KEY AUTOINCREMENT,
                session_id TEXT NOT NULL DEFAULT '',
                ts TEXT NOT NULL,
                event_type TEXT NOT NULL,
                entity_type TEXT, entity_id TEXT, duration_ms INTEGER, meta_json TEXT
            );
            CREATE TABLE obs_audio_play_spans (
                id INTEGER PRIMARY KEY AUTOINCREMENT,
                session_id TEXT NOT NULL DEFAULT '',
                ts TEXT NOT NULL, log_id INTEGER NOT NULL, part_index INTEGER NOT NULL,
                start_sec REAL NOT NULL, end_sec REAL NOT NULL,
                playback_rate REAL NOT NULL DEFAULT 1.0, trigger TEXT NOT NULL DEFAULT 'play_button'
            );
            CREATE TABLE obs_capture_runs (
                id INTEGER PRIMARY KEY AUTOINCREMENT,
                run_id TEXT NOT NULL UNIQUE,
                session_id TEXT NOT NULL DEFAULT '',
                ts TEXT NOT NULL, source_url TEXT NOT NULL DEFAULT '', page_kind TEXT NOT NULL DEFAULT '',
                capture_fingerprint TEXT, outcome TEXT NOT NULL,
                parse_ms REAL NOT NULL DEFAULT 0, media_ms REAL NOT NULL DEFAULT 0, db_ms REAL NOT NULL DEFAULT 0,
                payload_bytes INTEGER NOT NULL DEFAULT 0, error_code TEXT, error_detail TEXT,
                raw_capture_id INTEGER REFERENCES raw_captures(id) ON DELETE SET NULL,
                quality_json TEXT, anomalies_json TEXT, richness_before INTEGER, richness_after INTEGER,
                meta_json TEXT, saved_log_id INTEGER, target_table TEXT, attempt_group_id TEXT, parse_source TEXT
            );
            CREATE TABLE obs_perf_samples (
                id INTEGER PRIMARY KEY AUTOINCREMENT,
                session_id TEXT NOT NULL DEFAULT '',
                ts TEXT NOT NULL, sample_kind TEXT NOT NULL, metric_name TEXT NOT NULL,
                value REAL NOT NULL, unit TEXT NOT NULL DEFAULT '', meta_json TEXT
            );
            CREATE INDEX idx_sturns_session_qkey ON speaking_turns(session_id, source_question_key);
            INSERT INTO practice_logs (practiced_date, skill, test_name, raw_score, capture_fingerprint)
            VALUES ('2026-12-08', 'reading', '剑18 Test 1 Passage 1', 12, 'koolearn:reading:result:901');
            INSERT INTO study_clips (selected_text, context_sentence, highlight_start, highlight_end, skill, source_test)
            VALUES ('meticulous', 'A meticulous approach avoids errors.', 2, 12, 'reading', '  剑18 Test 1  ');
            """
        )
        if with_speaking_dups:
            conn.executescript(
                """
                INSERT INTO speaking_sessions (id, practiced_date, topic_title, part_scope, status)
                VALUES (1, '2026-12-08', 'Hometown', 'part1', 'recorded');
                -- Duplicate pair 1: keeper (id=1) has empty transcript/audio/model_answer/analysis; duplicate (id=2) has rich values
                INSERT INTO speaking_turns (
                    id, session_id, part, turn_order, source_question_key, examiner_question,
                    user_audio_local_path, user_audio_duration_sec, user_transcript, analysis_json,
                    model_answer_text, model_answer_audio_local_path, model_answer_audio_duration_sec
                ) VALUES
                    (1, 1, 1, 1, 'q_home_1', 'Where is your hometown?', '', NULL, '', '{}', '', '', NULL),
                    (2, 1, 1, 1, 'q_home_1', 'Where is your hometown?',
                     'attachments/audio/user_home.mp3', 14.2, 'I grew up in Hangzhou.',
                     '{"schema_version":1,"estimated_band":6.5,"summary":"Good"}',
                     'I hail from Hangzhou, a scenic city.', 'attachments/audio/model_home.mp3', 11.5);
                -- Duplicate pair 2: differing non-empty transcripts -> newest keeper (id=4) keeps its own transcript & inherits model_answer_text from dup (id=3)
                INSERT INTO speaking_turns (
                    id, session_id, part, turn_order, source_question_key, examiner_question,
                    user_transcript, model_answer_text
                ) VALUES
                    (3, 1, 1, 2, 'q_home_2', 'Do you like it?', 'Older transcript.', 'Model answer from dup.'),
                    (4, 1, 1, 2, 'q_home_2', 'Do you like it?', 'Keeper transcript.', '');
                """
            )
        conn.execute("PRAGMA user_version = 1200;")
        conn.commit()


@pytest.mark.requires_macos
class TestP0BackupVerifyAndMigrationSafety:
    def test_db_backup_wal_safe_manifest_rolling_retention_and_verify(self, tmp_path: Path) -> None:
        db_path = tmp_path / "ielts.db"
        init_db(db_path)

        # Create sample attachments (plus a .tmp file that must be excluded from manifest)
        att_audio = create_attachment(db_path, "audio/sample_clip.mp3", b"ID3\x03\x00\x00\x00\x00\x00\x01TESTAUDIO")
        att_img = create_attachment(db_path, "images/chart_1.png", b"\x89PNG\r\n\x1a\nFAKEPNG")
        create_attachment(db_path, ".tmp/in_progress.part", b"partial")

        # Write rows into active WAL without checkpointing so backup must capture WAL state
        with open_conn(db_path) as conn:
            conn.execute("PRAGMA journal_mode = WAL;")
            conn.execute("PRAGMA wal_autocheckpoint = 0;")
            conn.execute(
                "INSERT INTO practice_logs (practiced_date, skill, test_name, raw_score, band_score) "
                "VALUES ('2026-12-11', 'listening', 'WAL Active Test', 34, 7.5);"
            )
            conn.commit()

        out_dir = tmp_path / "custom_backups"
        b1 = run_cli_json(
            ["db-backup", "--db", str(db_path), "--out-dir", str(out_dir), "--keep", "2", "--prefix", "nightly"],
            db_path=db_path,
        )
        backup_file = Path(b1["backup_path"])
        manifest_file = Path(b1["manifest_path"])
        assert backup_file.is_file() and manifest_file.is_file()
        assert backup_file.parent == out_dir
        assert not Path(str(backup_file) + "-wal").exists()
        assert not Path(str(backup_file) + "-shm").exists()
        assert b1["attachment_count"] == 2
        assert b1["attachment_total_bytes"] == att_audio.stat().st_size + att_img.stat().st_size

        # Verify WAL-only row is present in single-file backup
        with sqlite3.connect(str(backup_file)) as bconn:
            assert bconn.execute("SELECT test_name FROM practice_logs;").fetchall() == [("WAL Active Test",)]
            assert str(bconn.execute("PRAGMA journal_mode;").fetchone()[0]).lower() == "delete"

        # Verify manifest SHA-256 and sizes
        manifest = json.loads(manifest_file.read_text(encoding="utf-8"))
        assert manifest["file_count"] == 2
        by_rel = {e["relative_path"]: e for e in manifest["entries"]}
        assert set(by_rel.keys()) == {"attachments/audio/sample_clip.mp3", "attachments/images/chart_1.png"}
        assert by_rel["attachments/audio/sample_clip.mp3"]["sha256"] == hashlib.sha256(att_audio.read_bytes()).hexdigest()
        assert by_rel["attachments/images/chart_1.png"]["size_bytes"] == att_img.stat().st_size

        # Verify valid snapshot via db-verify-backup
        v_ok = run_cli_json(["db-verify-backup", "--backup", str(backup_file)], db_path=db_path)
        assert v_ok["ok"] is True
        assert v_ok["quick_check_ok"] is True
        assert v_ok["foreign_key_violations"] == 0
        assert v_ok["user_version"] == 1500
        assert v_ok["schema_version"] == "15.0"
        assert v_ok["manifest_present"] is True and v_ok["manifest_valid"] is True
        assert v_ok["errors"] == []

        # Create 2 more backups with --keep 2 -> oldest snapshot + manifest pruned!
        b2 = run_cli_json(
            ["db-backup", "--db", str(db_path), "--out-dir", str(out_dir), "--keep", "2", "--prefix", "nightly"],
            db_path=db_path,
        )
        b3 = run_cli_json(
            ["db-backup", "--db", str(db_path), "--out-dir", str(out_dir), "--keep", "2", "--prefix", "nightly"],
            db_path=db_path,
        )
        remaining_dbs = sorted(out_dir.glob("nightly-*.db"))
        assert len(remaining_dbs) == 2
        assert Path(b2["backup_path"]).exists() and Path(b3["backup_path"]).exists()
        assert len(b3["pruned_old_backups"]) == 1
        assert not backup_file.exists() and not manifest_file.exists()

        # Tampered manifest must fail db-verify-backup with non-zero exit
        tampered_manifest = Path(b2["manifest_path"])
        tampered_manifest.write_text("{not valid json", encoding="utf-8")
        v_bad_manifest = run_cli_raw(["db-verify-backup", "--backup", b2["backup_path"]], db_path=db_path)
        assert v_bad_manifest.returncode != 0
        bad_m_json = json.loads(v_bad_manifest.stdout)
        assert bad_m_json["ok"] is False and bad_m_json["manifest_valid"] is False

        # Corrupt DB bytes must fail db-verify-backup with non-zero exit
        corrupt_db = tmp_path / "corrupt.db"
        corrupt_db.write_bytes(b"NOT_A_VALID_SQLITE_DATABASE_HEADER" * 64)
        v_corrupt = run_cli_raw(["db-verify-backup", "--backup", str(corrupt_db)], db_path=db_path)
        assert v_corrupt.returncode != 0
        corrupt_json = json.loads(v_corrupt.stdout)
        assert corrupt_json["ok"] is False and corrupt_json["quick_check_ok"] is False

    def test_swift_migration_auto_snapshot_schema_version_guards_and_blind_spot_3_merge(self, tmp_path: Path) -> None:
        v12_db = tmp_path / "swift_v12" / "ielts.db"
        v12_db.parent.mkdir()
        _create_synthetic_v12_db(v12_db, with_speaking_dups=True)
        create_attachment(v12_db, "audio/user_home.mp3", b"ID3\x03USERAUDIO")

        # Trigger Swift v12 -> v15 migration via read-write CLI
        run_cli_json(["obs-prune"], db_path=v12_db)

        # Auto-snapshot created in <dbDir>/backups/pre-v1500-*.db with pre-migration v1200 state
        backup_dir = v12_db.parent / "backups"
        pre_snaps = sorted(backup_dir.glob("pre-v1500-*.db"))
        assert len(pre_snaps) == 1, f"Expected 1 pre-v1500 backup, found {pre_snaps}"
        v_pre = run_cli_json(["db-verify-backup", "--backup", str(pre_snaps[0])], db_path=v12_db)
        assert v_pre["ok"] is True and v_pre["user_version"] == 1200 and v_pre["manifest_valid"] is True

        # Verify Blind Spot #3 merge preserved rich fields & durations from duplicate speaking_turns
        with open_conn(v12_db, row_factory=sqlite3.Row) as conn:
            assert conn.execute("PRAGMA user_version;").fetchone()[0] == 1500
            turns = {
                r["source_question_key"]: dict(r)
                for r in conn.execute("SELECT * FROM speaking_turns WHERE session_id = 1;").fetchall()
            }
            assert len(turns) == 2
            t1 = turns["q_home_1"]
            assert t1["user_transcript"] == "I grew up in Hangzhou."
            assert t1["user_audio_local_path"] == "attachments/audio/user_home.mp3"
            assert t1["user_audio_duration_sec"] == pytest.approx(14.2)
            assert t1["model_answer_text"] == "I hail from Hangzhou, a scenic city."
            assert t1["model_answer_audio_local_path"] == "attachments/audio/model_home.mp3"
            assert t1["model_answer_audio_duration_sec"] == pytest.approx(11.5)
            assert "estimated_band" in t1["analysis_json"]

            t2 = turns["q_home_2"]
            assert t2["user_transcript"] == "Keeper transcript."
            assert t2["model_answer_text"] == "Model answer from dup."

            # Verify source_test trimmed & index swap completed
            assert conn.execute("SELECT source_test FROM study_clips;").fetchone()[0] == "剑18 Test 1"
            idxs = db_indexes(conn)
            assert "idx_sturns_session_qkey" not in idxs and "idx_obs_sessions_started" in idxs

        # Verify Swift rejects unsupported future (uv=1600) & legacy (uv=1100) schemas without mutating DB
        future_db = tmp_path / "future_v16.db"
        init_db(future_db)
        conn_future = open_conn(future_db)
        try:
            conn_future.execute("PRAGMA user_version = 1600;")
            conn_future.commit()
            conn_future.execute("PRAGMA wal_checkpoint(TRUNCATE);")
        finally:
            conn_future.close()
        future_sha = hashlib.sha256(future_db.read_bytes()).hexdigest()

        legacy_db = tmp_path / "legacy_v11.db"
        init_db(legacy_db)
        conn_legacy = open_conn(legacy_db)
        try:
            conn_legacy.execute("PRAGMA user_version = 1100;")
            conn_legacy.commit()
            conn_legacy.execute("PRAGMA wal_checkpoint(TRUNCATE);")
        finally:
            conn_legacy.close()
        legacy_sha = hashlib.sha256(legacy_db.read_bytes()).hexdigest()

        probe = f"""
import Foundation
import IELTSData

var futureRejected = false
do {{
    _ = try DatabaseManager(path: {json.dumps(str(future_db))})
}} catch DatabaseError.unsupportedFutureSchema(let found, let supported) {{
    futureRejected = (found == 1600 && supported == 1500)
}}

var legacyRejected = false
do {{
    _ = try DatabaseManager(path: {json.dumps(str(legacy_db))})
}} catch DatabaseError.unsupportedLegacySchema(let found, let minimum) {{
    legacyRejected = (found == 1100 && minimum == 1200)
}}

precondition(futureRejected, "Expected unsupportedFutureSchema(1600, 1500)")
precondition(legacyRejected, "Expected unsupportedLegacySchema(1100, 1200)")
print("OK")
"""
        out = compile_and_run_swift(tmp_path, "schema_guard_probe", probe, modules=("IELTSData",))
        assert out.strip() == "OK"
        assert hashlib.sha256(future_db.read_bytes()).hexdigest() == future_sha
        assert hashlib.sha256(legacy_db.read_bytes()).hexdigest() == legacy_sha

    def test_python_init_db_idempotent_v12_upgrade_and_version_guards(self, tmp_path: Path) -> None:
        v12_db = tmp_path / "py_v12" / "ielts.db"
        v12_db.parent.mkdir()
        _create_synthetic_v12_db(v12_db, with_speaking_dups=True)

        # First upgrade run on v12 DB must succeed without 'no such column: attempt_status'
        init_db(v12_db)
        pre_snaps = sorted((v12_db.parent / "backups").glob("pre-v1500-*.db"))
        assert len(pre_snaps) == 1

        # Second run must be cleanly idempotent and create no extra pre-v1500 backups
        init_db(v12_db)
        assert len(sorted((v12_db.parent / "backups").glob("pre-v1500-*.db"))) == 1

        with open_conn(v12_db, row_factory=sqlite3.Row) as conn:
            assert conn.execute("PRAGMA user_version;").fetchone()[0] == 1500
            assert conn.execute("SELECT value FROM settings WHERE key = 'schema_version';").fetchone()[0] == "15.0"
            assert conn.execute("SELECT attempt_status FROM practice_logs;").fetchone()[0] == "active"
            assert conn.execute("SELECT source_test FROM study_clips;").fetchone()[0] == "剑18 Test 1"
            t1 = dict(conn.execute("SELECT * FROM speaking_turns WHERE source_question_key = 'q_home_1';").fetchone())
            assert t1["user_transcript"] == "I grew up in Hangzhou."
            assert t1["model_answer_text"] == "I hail from Hangzhou, a scenic city."
            # v14 backfill seeded speaking_audio_takes from existing speaking_turns.user_audio_local_path
            takes = [dict(r) for r in conn.execute("SELECT * FROM speaking_audio_takes;").fetchall()]
            assert len(takes) == 1 and takes[0]["audio_local_path"] == "attachments/audio/user_home.mp3"
            assert takes[0]["source_kind"] == "koolearn_capture"
            idxs = db_indexes(conn)
            assert (
                len(idxs) == 69
                and "idx_raw_captures_parsed_unpruned" in idxs
                and "idx_sturns_closed_loop_cover" in idxs
                and "idx_clips_mastered_skill_source_date" in idxs
                and "idx_clips_skill_source_date" in idxs
                and "idx_clips_skill_source_loop_cover" in idxs
                and "idx_clips_skill_source" not in idxs
                and "idx_clips_loop_summary_cover" in idxs
                and "idx_clips_norm_text_ctx" in idxs
                and "idx_clips_writing_norm_text" in idxs
                and "idx_review_drills_counts_cover" in idxs
                and "idx_obs_sessions_started" in idxs
                and "idx_obs_audio_spans_skill_ts" in idxs
                and "idx_speaking_audio_takes_turn_active" in idxs
                and "idx_speaking_audio_takes_drill_active" in idxs
                and "idx_sturns_session_qkey" not in idxs
            )

        # Fresh Python & Swift DBs both enable PRAGMA auto_vacuum = 2 (INCREMENTAL)
        fresh_py = tmp_path / "fresh_av_py.db"
        init_db(fresh_py)
        fresh_sw = tmp_path / "fresh_av_sw.db"
        run_cli_json(["obs-prune"], db_path=fresh_sw)
        for p in (fresh_py, fresh_sw):
            with open_conn(p) as conn:
                assert conn.execute("PRAGMA auto_vacuum;").fetchone()[0] == 2

        # Reject legacy (1100) and future (1600) DBs cleanly in init_db.py
        for bad_uv in (1100, 1600):
            bad_db = tmp_path / f"bad_uv_{bad_uv}.db"
            init_db(bad_db)
            with open_conn(bad_db) as conn:
                conn.execute(f"PRAGMA user_version = {bad_uv};")
                conn.commit()
            res = init_db(bad_db, check=False)
            assert res.returncode != 0


@pytest.mark.requires_macos
class TestP0P1CoreCLIParityLintBatchingAndTilde:
    def test_cli_command_catalog_and_help_have_100_percent_switch_parity(self) -> None:
        main_src = (APP_SOURCES / "CoreCLI" / "main.swift").read_text(encoding="utf-8")
        switch_start = main_src.index("switch subcommand {")
        switch_end = main_src.index("default:\n        throw CLIError.unknownSubcommand(subcommand)", switch_start)
        switch_body = main_src[switch_start:switch_end]

        switch_cases: set[str] = set()
        for line in switch_body.splitlines():
            if line.startswith("    case ") and line.rstrip().endswith(":"):
                for name in re.findall(r'"([^"]+)"', line):
                    switch_cases.add(name)

        help_out = run_cli_json(["help"])
        catalog_names = [c["name"] for c in help_out["commands"]]
        assert len(catalog_names) == len(set(catalog_names)), "Duplicate entries in cliCommandCatalog!"

        catalog_with_aliases: set[str] = set()
        for c in help_out["commands"]:
            assert c["description"].strip(), f"Empty description for {c['name']}"
            catalog_with_aliases.add(c["name"])
            for alias in c["aliases"]:
                catalog_with_aliases.add(alias)

        assert switch_cases == catalog_with_aliases, (
            f"CLI catalog parity drift: in_switch_only={switch_cases - catalog_with_aliases}, "
            f"in_catalog_only={catalog_with_aliases - switch_cases}"
        )

    def test_tilde_expansion_consistent_across_cli_handlers(self, tmp_path: Path) -> None:
        env = os.environ.copy()
        env.pop("IELTS_DB_PATH", None)

        cli_bin = str(CLI_BIN)
        assert CLI_BIN.is_file(), f"Missing built CLI binary at {CLI_BIN}"
        tilde_probe = "~/__ielts_tilde_expansion_probe_nonexistent__.db"
        expected_expanded = str(Path.home() / "__ielts_tilde_expansion_probe_nonexistent__.db")
        for args in (
            ["practice-logs", "--db", tilde_probe],
            ["writing-review-inspect", "--db", tilde_probe],
            ["speaking-review-inspect", "--db", tilde_probe],
            ["review-switcher-inspect", "--db", tilde_probe, "--segment", "reading"],
            ["clip-list", "--db", tilde_probe],
            ["agy-lint", "--db", tilde_probe],
            ["db-backup", "--db", tilde_probe, "--out-dir", str(tmp_path / "bk")],
        ):
            proc = subprocess.run([cli_bin, *args], input="", text=True, capture_output=True, env=env, timeout=15)
            assert proc.returncode != 0
            err_msg = json.loads(proc.stderr)["error"]
            assert expected_expanded in err_msg and tilde_probe not in err_msg, (
                f"Expected ~ expansion to '{expected_expanded}' for {args}, got stderr={err_msg!r}"
            )

    def test_agy_lint_passes_clean_db_and_catches_cross_table_corruption(self, tmp_path: Path) -> None:
        db_path = tmp_path / "lint_clean.db"
        init_db(db_path)

        with open_conn(db_path) as conn:
            log_id = int(conn.execute(
                "INSERT INTO practice_logs (practiced_date, skill, test_name, raw_score, band_score) "
                "VALUES ('2026-12-10', 'reading', '剑18 Test 1 Passage 1', 12, 7.5);"
            ).lastrowid)
            q_id = int(conn.execute(
                "INSERT INTO question_items (log_id, q_num, part, question_type, user_answer, correct_answer, is_correct, options_json, evidence_anchor_json) "
                "VALUES (?, 1, 1, 'tfng', 'TRUE', 'TRUE', 1, '[]', '{\"part\":1,\"block_id\":\"p1_b1\"}');",
                (log_id,),
            ).lastrowid)
            w_id = int(conn.execute(
                "INSERT INTO writing_submissions (practiced_date, task_type, test_name, prompt_text, essay_text, word_count, duration_sec, status, tr_score, cc_score, lr_score, gra_score, review_json) "
                "VALUES ('2026-12-10', 'task2', 'C18 T1 W2', 'Prompt', 'Cities grow fast.', 3, 1800, 'graded', 7, 7, 6, 6, '{}');"
            ).lastrowid)
            s_id = int(conn.execute(
                "INSERT INTO speaking_sessions (practiced_date, topic_title, part_scope, status, fc_score, lr_score, gra_score, p_score, review_json) "
                "VALUES ('2026-12-10', 'Work', 'part1', 'graded', 7, 7, 6, 6, '{}');"
            ).lastrowid)
            t_id = int(conn.execute(
                "INSERT INTO speaking_turns (session_id, part, turn_order, source_question_key, examiner_question, user_transcript, analysis_json) "
                "VALUES (?, 1, 1, 'q1', 'What do you do?', 'I work as an engineer.', '{}');",
                (s_id,),
            ).lastrowid)
            conn.execute(
                "INSERT INTO practice_materials (log_id, part, title, content_blocks_json, question_groups_json) "
                "VALUES (?, 1, 'Passage 1', '[{\"id\":\"p1_b1\",\"text\":\"The measurement must be precise.\"}]', '[]');",
                (log_id,),
            )
            valid_cloze_payload = json.dumps({
                "schema_version": 1,
                "template": "The measurement must be {{1}}.",
                "blanks": [{"index": 1, "answer": "precise", "accepted": ["precise"]}],
                "stimulus": {"kind": "passage_block", "part": 1, "block_ids": ["p1_b1"]},
            })
            conn.execute(
                "INSERT INTO review_drills (skill, log_id, question_item_id, sort_order, payload_json, review_status) "
                "VALUES ('reading', ?, ?, 1, ?, 'pending');",
                (log_id, q_id, valid_cloze_payload),
            )
            conn.execute(
                "INSERT INTO study_clips (selected_text, context_sentence, highlight_start, highlight_end, skill, source_test) "
                "VALUES ('engineer', 'I work as an engineer.', 13, 21, 'speaking', 'Work');"
            )
            conn.commit()

        clean = run_cli_json(["agy-lint", "--db", str(db_path)], db_path=db_path)
        assert clean["ok"] is True and clean["error_count"] == 0 and clean["issues"] == []
        assert len(clean["checked_tables"]) == 7

        # Now inject invalid data across all 7 tables and verify agy-lint catches each and exits non-zero
        with open_conn(db_path) as conn:
            conn.execute("UPDATE practice_logs SET practiced_date = 'not-a-date', band_score = 11.0 WHERE id = ?;", (log_id,))
            conn.execute("UPDATE question_items SET options_json = '{bad_json', evidence_anchor_json = 'not_json' WHERE id = ?;", (q_id,))
            conn.execute("UPDATE writing_submissions SET review_json = '{broken' WHERE id = ?;", (w_id,))
            # Clear criteria so band_overall derivation trigger doesn't overwrite the injected 9.5 lint probe.
            conn.execute(
                "UPDATE speaking_sessions SET band_overall = 9.5, fc_score = NULL, lr_score = NULL, gra_score = NULL, p_score = NULL WHERE id = ?;",
                (s_id,),
            )
            conn.execute("UPDATE speaking_turns SET analysis_json = '[invalid' WHERE id = ?;", (t_id,))
            conn.execute("UPDATE review_drills SET payload_json = '{bad' WHERE log_id = ?;", (log_id,))
            conn.execute("UPDATE study_clips SET highlight_start = 50, highlight_end = 10;")
            conn.commit()

        bad = run_cli_raw(["agy-lint", "--db", str(db_path)], db_path=db_path)
        assert bad.returncode != 0
        report = json.loads(bad.stdout)
        assert report["ok"] is False and report["error_count"] >= 7
        tables_with_errors = {i["table"] for i in report["issues"] if i["severity"] == "error"}
        assert {
            "practice_logs", "question_items", "writing_submissions",
            "speaking_sessions", "speaking_turns", "review_drills", "study_clips",
        }.issubset(tables_with_errors)

    def test_agy_lint_reports_clean_outdated_schema_on_synthetic_v12_db(self, tmp_path: Path) -> None:
        v12_db = tmp_path / "synthetic_v12.db"
        _create_synthetic_v12_db(v12_db, with_speaking_dups=False)

        res = run_cli_raw(["agy-lint", "--db", str(v12_db)], db_path=v12_db)
        assert res.returncode == 1, f"Expected exit 1 for outdated schema, got rc={res.returncode}, stderr={res.stderr}"
        assert res.stderr.strip() == "", f"Expected clean JSON report without SQLite crash on stderr, got: {res.stderr!r}"

        report = json.loads(res.stdout)
        assert report["ok"] is False
        assert report["error_count"] == 1
        assert report["warning_count"] == 0
        assert len(report["issues"]) == 1
        issue = report["issues"][0]
        assert issue["severity"] == "error"
        assert issue["table"] == "schema"
        assert issue["field"] == "user_version"
        assert issue["code"] == "schema_version_outdated"
        assert "1200" in issue["message"] and "1500" in issue["message"]

        # Read-only agy-lint must leave v12 DB untouched
        with sqlite3.connect(str(v12_db)) as conn:
            assert conn.execute("PRAGMA user_version;").fetchone() == (1200,)

    def test_attachment_store_default_directory_respects_env_overrides_and_explicit_db(self, tmp_path: Path) -> None:
        isolated_att = tmp_path / "custom_media_root"
        isolated_db = tmp_path / "custom_db_dir" / "ielts.db"
        explicit_db = tmp_path / "explicit_db_dir" / "ielts.db"
        probe = f"""
import Foundation
import IELTSData

let attDir = AttachmentStore.defaultDirectoryURL(
    environment: [
        "IELTS_ATTACHMENTS_DIR": {json.dumps(str(isolated_att))},
        "IELTS_DB_PATH": {json.dumps(str(isolated_db))},
    ]
)
precondition(attDir.path == URL(fileURLWithPath: {json.dumps(str(isolated_att))}).standardizedFileURL.path,
             "IELTS_ATTACHMENTS_DIR must take precedence for default AttachmentStore: \\(attDir.path)")

let fromDBEnv = AttachmentStore.defaultDirectoryURL(
    environment: ["IELTS_DB_PATH": {json.dumps(str(isolated_db))}]
)
precondition(fromDBEnv.path == URL(fileURLWithPath: {json.dumps(str(isolated_db.parent / "attachments"))}).standardizedFileURL.path,
             "IELTS_DB_PATH must redirect default AttachmentStore away from live data/attachments: \\(fromDBEnv.path)")

let explicitStore = AttachmentStore(
    databasePath: {json.dumps(str(explicit_db))},
    environment: ["IELTS_ATTACHMENTS_DIR": {json.dumps(str(isolated_att))}]
)
precondition(explicitStore.attachmentsDirectoryURL.path == URL(fileURLWithPath: {json.dumps(str(explicit_db.parent / "attachments"))}).standardizedFileURL.path,
             "Explicit databasePath must still derive sibling attachments dir: \\(explicitStore.attachmentsDirectoryURL.path)")

// Custom non-'attachments' dir basename still resolves attachments/... relative paths cleanly
let customStore = AttachmentStore(environment: ["IELTS_ATTACHMENTS_DIR": {json.dumps(str(isolated_att))}])
let savedRel = try! customStore.saveAttachment(data: Data("hello".utf8), kind: .audio, preferredExtension: "mp3")
precondition(savedRel.hasPrefix("attachments/audio/"))
let resolved = customStore.existingFileURL(forRelativePath: savedRel)
precondition(resolved != nil && resolved!.path.hasPrefix(customStore.attachmentsDirectoryURL.resolvingSymlinksInPath().path))
print("OK")
"""
        out = compile_and_run_swift(tmp_path, "attachment_store_env_probe", probe, modules=("IELTSData",))
        assert out.strip() == "OK"

    def test_batched_speaking_turns_and_cli_sessions_excluded_from_obs_summary(self, tmp_path: Path) -> None:
        db_path = tmp_path / "batch_and_cli_sessions.db"
        init_db(db_path)

        with open_conn(db_path) as conn:
            for idx in (1, 2, 3):
                conn.execute(
                    "INSERT INTO speaking_sessions (id, practiced_date, topic_title, part_scope, status) "
                    "VALUES (?, '2026-12-10', ?, 'part1', 'recorded');",
                    (idx, f"Topic {idx}"),
                )
                for turn_order in (1, 2):
                    conn.execute(
                        "INSERT INTO speaking_turns (session_id, part, turn_order, source_question_key, examiner_question, user_transcript) "
                        "VALUES (?, 1, ?, ?, ?, ?);",
                        (idx, turn_order, f"s{idx}_q{turn_order}", f"Q {idx}.{turn_order}", f"Ans {idx}.{turn_order}"),
                    )
            log_id = int(conn.execute(
                "INSERT INTO practice_logs (practiced_date, skill, test_name, raw_score, band_score) "
                "VALUES ('2026-12-10', 'reading', '剑18 Test 1 Passage 1', 10, 6.5);"
            ).lastrowid)
            q_id = int(conn.execute(
                "INSERT INTO question_items (log_id, q_num, part, question_type, user_answer, correct_answer, is_correct) "
                "VALUES (?, 1, 1, 'gap_fill', 'wrong', 'precise', 0);",
                (log_id,),
            ).lastrowid)
            conn.execute(
                "INSERT INTO practice_materials (log_id, part, title, content_blocks_json, question_groups_json) "
                "VALUES (?, 1, 'Passage 1', '[{\"id\":\"p1_b1\",\"text\":\"The measurement must be precise.\"}]', '[]');",
                (log_id,),
            )
            conn.commit()

        # Verify speaking-review-inspect (batched path) returns all 3 sessions with exact ordered turns
        inspected = run_cli_json(["speaking-review-inspect", "--db", str(db_path)], db_path=db_path)
        assert inspected["count"] == 3
        assert all(item["turn_count"] == 2 for item in inspected["items"])

        # Seed 1 GUI session + trigger CLI drill sync (writes cli-<uuid> session_id to obs_ui_events)
        run_cli_json(
            ["obs-record-batch", "--db", str(db_path)],
            db_path=db_path,
            payload={
                "session_id": "sess-gui-real-1",
                "ui_events": [
                    {"event_type": "tab_switch", "entity_type": "tab", "entity_id": "review"},
                ],
            },
        )
        run_cli_json(
            ["review-drills-sync", "--db", str(db_path), "--log-id", str(log_id)],
            db_path=db_path,
            payload={
                "review_drills": [
                    {
                        "skill": "reading",
                        "drill_kind": "cloze",
                        "question_item_id": q_id,
                        "sort_order": 1,
                        "payload": {
                            "schema_version": 1,
                            "template": "The measurement must be {{1}}.",
                            "blanks": [{"index": 1, "answer": "precise", "accepted": ["precise"]}],
                            "stimulus": {"kind": "passage_block", "part": 1, "block_ids": ["p1_b1"]},
                        },
                        "explanation": "Check synonym.",
                    }
                ]
            },
        )

        summary = run_cli_json(["obs-summary", "--db", str(db_path)], db_path=db_path)
        ui = summary["ui_events"]
        assert ui["session_count"] == 1, f"CLI session inflated GUI session_count: {ui}"
        assert [s["session_id"] for s in ui["recent_sessions"]] == ["sess-gui-real-1"]
        assert ui["by_event_type"].get("drill_sync", 0) == 1
        assert summary["review_drills_summary"]["sync_count"] == 1


@pytest.mark.requires_macos
class TestP1ObservabilityAccuracyAndHooks:
    def test_ui_error_single_ring_entry_drill_span_isolation_diagnostics_bundle_and_db_hooks(
        self, tmp_path: Path
    ) -> None:
        db_path = tmp_path / "obs_hardening.db"
        init_db(db_path)

        probe = f"""
import Foundation
import IELTSData

@main
struct ObsHardeningProbe {{
    static func main() async throws {{
        ObsQueryRuntimeTracker.shared.reset()
        let db = try DatabaseManager(path: {json.dumps(str(db_path))})
        let recorder = ObservabilityRecorder(
            database: db, sessionId: "sess-hardening", flushBatchSize: 200, flushIntervalSeconds: 60.0
        )

        // 1. uiError must push exactly ONCE into recentErrorEvents with human-readable message (no raw JSON duplicate)
        recorder.recordUIEvent(
            type: .uiError, entityType: "database", entityId: "save_clip",
            meta: ["message": "Disk quota exceeded", "code": "SQLITE_FULL"]
        )
        let errs = recorder.recentErrorEvents(limit: 10)
        precondition(errs.count == 1, "Expected exactly 1 recentErrorEvent, got \\(errs.count): \\(errs)")
        precondition(errs[0].message == "Disk quota exceeded", "Unexpected error message: \\(errs[0].message)")
        precondition(!errs[0].message.hasPrefix("{{"), "Raw JSON leaked into recentErrorEvents")

        // 2. ObsSpanKind.drill maps to .trace, and human-scale review_verification_session never pollutes fluidity/slowOps
        precondition(ObsSpanKind.drill.defaultPerfSampleKind == .trace)
        let drillSpan = ObsCompletedSpan(
            trace_id: ObsTraceID.newTraceId(), span_id: ObsTraceID.newSpanId(), parent_span_id: nil,
            name: "review_verification_session", kind: ObsSpanKind.drill.rawValue, status: ObsSpanStatus.ok.rawValue,
            started_at: ObsTimestamp.nowISO8601(), duration_ms: 125_000.0, attributes: ["skill": "reading"]
        )
        recorder.recordSpan(drillSpan, persistPerfSample: true)
        precondition(recorder.recentSlowOperations(limit: 10).isEmpty, "Human-scale drill session polluted recentSlowOperations")

        // 3. DatabaseManager callbacks + SQLite cache hit rates snapshot
        recorder.recordSlowQuerySample(operation: "SELECT heavy_probe", durationMs: 88.5)
        recorder.recordBusyRetrySample(rc: 5, attempt: 1, operation: "step")
        _ = try db.fetchDashboardSnapshot()
        _ = try db.fetchDashboardSnapshot()
        recorder.recordSQLiteCacheHitRatesSnapshot()

        // Add enough obs_ui_events rows to exercise index pages in dbstat
        for i in 0..<80 {{
            recorder.recordUIEvent(type: .questionClick, entityType: "question", entityId: "q:\\(i)")
        }}
        _ = await recorder.flushNow()

        // 4. Single-pass fetchDiagnosticsBundle returns complete consistent tuple
        let bundle = try db.fetchDiagnosticsBundle(topLimit: 5)
        precondition(bundle.health.quick_check_ok)
        precondition(bundle.summary.ui_events.total_events >= 81)
        precondition(bundle.perf.by_category["fluidity"]?.contains(where: {{ $0.metric_name == "span_duration_ms" }}) != true)
        precondition(bundle.perf.by_category["cpu"]?.contains(where: {{ $0.metric_name == ObsPerfMetricName.slowQueryMs }}) == true)
        precondition(bundle.perf.by_category["database"]?.contains(where: {{ $0.metric_name == ObsPerfMetricName.dbBusyRetries }}) == true)
        precondition(bundle.perf.by_category["cache"]?.contains(where: {{ $0.metric_name == ObsPerfMetricName.preparedStmtHitRate }}) == true)
        precondition(bundle.perf.by_category["cache"]?.contains(where: {{ $0.metric_name == ObsPerfMetricName.readCacheHitRate }}) == true)

        // 5. Batched fetchSpeakingTurns(sessionIds:) handles empty and multi-session sets
        let emptyTurns = try db.fetchSpeakingTurns(sessionIds: [])
        precondition(emptyTurns.isEmpty)

        print("OK")
    }}
}}
"""
        out = compile_and_run_swift(
            tmp_path, "obs_hardening_probe", probe, modules=("IELTSData",), parse_as_library=True, run_timeout=30.0
        )
        assert out.strip() == "OK"

        # Verify db-health obs_ui_events approx_bytes includes idx_obs_ui_events_* index pages!
        health = run_cli_json(["db-health", "--db", str(db_path)], db_path=db_path)
        by_table = {t["name"]: t for t in health["tables"]}
        with open_conn(db_path) as conn:
            try:
                table_only = int(conn.execute("SELECT SUM(pgsize) FROM dbstat WHERE name = 'obs_ui_events';").fetchone()[0] or 0)
                with_indexes = int(
                    conn.execute(
                        "SELECT SUM(d.pgsize) FROM dbstat d JOIN sqlite_master m ON m.name = d.name "
                        "WHERE m.tbl_name = 'obs_ui_events' AND m.type IN ('table', 'index');"
                    ).fetchone()[0] or 0
                )
            except sqlite3.OperationalError:
                table_only, with_indexes = 0, 0
        if with_indexes > 0:
            assert by_table["obs_ui_events"]["approx_bytes"] == with_indexes
            assert with_indexes > table_only, "Expected obs_ui_events index pages to be counted in approx_bytes"

    def test_obs_prune_defaults_preserve_referenced_old_sessions_and_prune_orphans(self, tmp_path: Path) -> None:
        db_path = tmp_path / "obs_prune_sessions.db"
        init_db(db_path)

        with open_conn(db_path) as conn:
            conn.executemany(
                "INSERT INTO obs_sessions (session_id, started_at, ended_at) VALUES (?, ?, ?);",
                [
                    ("sess-old-orphan", "2020-01-01T00:00:00.000Z", "2020-01-01T00:05:00.000Z"),
                    ("sess-old-with-child", "2020-01-02T00:00:00.000Z", "2020-01-02T00:05:00.000Z"),
                    ("sess-recent", "2026-12-10T00:00:00.000Z", "2026-12-10T00:05:00.000Z"),
                ],
            )
            conn.execute(
                "INSERT INTO obs_ui_events (session_id, ts, event_type) VALUES ('sess-old-with-child', '2026-12-10T00:01:00.000Z', 'tab_switch');"
            )
            conn.commit()

        # Bare obs-prune has NO TTL by default and deletes 0 rows
        bare = run_cli_json(["obs-prune", "--db", str(db_path)], db_path=db_path)
        assert bare["total_deleted"] == 0
        assert all(v is None for v in bare["retention_days"].values())

        # Zero-day guard must also never wipe rows
        zero_res = run_cli_json(
            ["obs-prune", "--db", str(db_path), "--ui-days", "0", "--session-days", "0", "--max-ui-rows", "0"],
            db_path=db_path,
        )
        assert zero_res["total_deleted"] == 0

        # Explicit opt-in retention prunes only unreferenced old sessions and preserves referenced ones
        pruned = run_cli_json(
            ["obs-prune", "--db", str(db_path), "--ui-days", "30", "--session-days", "180"],
            db_path=db_path,
        )
        assert pruned["retention_days"]["ui"] == 30 and pruned["retention_days"]["sessions"] == 180
        assert pruned["sessions_deleted"] == 1
        assert pruned["incremental_vacuum_ran"] is True

        with open_conn(db_path) as conn:
            remaining = {r[0] for r in conn.execute("SELECT session_id FROM obs_sessions;").fetchall()}
            assert remaining == {"sess-old-with-child", "sess-recent"}


class TestP2QueryPlansMemoryPurgeLocksAndModularSplit:
    def test_query_plans_use_expected_indexes_and_no_trim_in_clip_queries(self, tmp_path: Path) -> None:
        db_path = tmp_path / "query_plans.db"
        init_db(db_path)

        with open_conn(db_path) as conn:
            def plan_text(sql: str) -> str:
                return " | ".join(r[3] for r in conn.execute("EXPLAIN QUERY PLAN " + sql).fetchall())

            p_sessions = plan_text("SELECT session_id FROM obs_sessions ORDER BY started_at DESC LIMIT 50;")
            assert "idx_obs_sessions_started" in p_sessions and "TEMP B-TREE" not in p_sessions.upper(), p_sessions

            p_clips = plan_text(
                "SELECT id FROM study_clips WHERE skill = 'reading' AND source_test = '剑18 Test 1' ORDER BY created_at DESC;"
            )
            assert "idx_clips_skill_source_date" in p_clips and "TEMP B-TREE" not in p_clips.upper(), p_clips

            p_fp = plan_text(
                "SELECT 1 FROM practice_logs WHERE capture_fingerprint = 'koolearn:reading:result:1' "
                "OR capture_fingerprint = 'koolearn:reading:result:1';"
            )
            assert "idx_logs_capture_fingerprint" in p_fp, p_fp

        clips_src = (APP_SOURCES / "Data" / "DatabaseManager+Clips.swift").read_text(encoding="utf-8")
        assert "TRIM(source_test)" not in clips_src, "TRIM(source_test) must not prevent idx_clips_skill_source_* usage!"

    @pytest.mark.requires_macos
    def test_two_step_fingerprint_exists_memory_purge_hooks_and_bounded_async_stress(self, tmp_path: Path) -> None:
        db_path = tmp_path / "p2_runtime.db"
        init_db(db_path)

        probe = f"""
import Foundation
import IELTSData

@main
struct P2RuntimeProbe {{
    static func main() async throws {{
        let db = try DatabaseManager(path: {json.dumps(str(db_path))})
        _ = try db.upsertStudyClip(
            selectedText: "ubiquitous", contextSentence: "Smartphones are ubiquitous today.",
            note: "无处不在", skill: .reading, sourceTest: "  剑18 Test 2  "
        )
        let clips = try db.fetchStudyClips(mastered: .all, filter: .source(skill: .reading, sourceTest: "剑18 Test 2"))
        precondition(clips.totalCount == 1 && clips.clips[0].sourceTest == "剑18 Test 2")

        // Verify 2-step captureFingerprintExists matches both exact and normalized legacy .html.json variants
        _ = try db.saveCaptureDraft(.writing(.init(
            taskType: .task2, testName: "剑18 Test 2 Task 2", promptText: "Prompt",
            essayText: "A well-structured essay body with enough words to persist cleanly.",
            wordCount: 11, captureFingerprint: "koolearn:writing:note:7788.html.json"
        )))
        let e1 = try db.captureFingerprintExists("koolearn:writing:note:7788.html.json")
        let e2 = try db.captureFingerprintExists("koolearn:writing:note:7788")
        let e3 = try db.captureFingerprintExists("KOOLEARN:WRITING:NOTE:7788.HTML")
        let e4 = try db.captureFingerprintExists("koolearn:writing:note:9999")
        precondition(e1 && e2 && e3 && !e4)

        // Exercise all memory cache purge hooks (DatabaseManager + 4 static Data helpers)
        _ = try db.fetchDashboardSnapshot()
        _ = LocalDictionaryFormatter.parse(definition: "test /test/ n. a test", queriedTerm: "test")
        _ = WritingInlineDiffEngine.attributedSentence(original: "It is good.", revised: "It is optimal.")
        _ = try db.fetchObjectiveSet()

        db.purgeMemoryCaches()
        DatabaseManager.purgeSharedMemoryCaches()
        LocalDictionaryFormatter.purgeMemoryCaches()
        WritingInlineDiffEngine.purgeMemoryCaches()
        DataDomainUtil.purgeMemoryCaches()
        ObjectiveSetAssembler.purgeMemoryCaches()

        // Subsequent queries remain completely accurate after full purge
        let afterPurge = try db.fetchStudyClips(mastered: .all, filter: .all)
        precondition(afterPurge.totalCount == 1)

        // Concurrent bounded performAsync + databaseChangeToken stress (verifies lock split has zero deadlocks)
        try await withThrowingTaskGroup(of: Int.self) {{ group in
            for i in 0..<16 {{
                group.addTask {{
                    _ = db.databaseChangeToken()
                    let list = try await db.performAsync {{ mgr in
                        try mgr.fetchStudyClips(mastered: .all, filter: .all)
                    }}
                    return list.totalCount + (i & 0)
                }}
            }}
            var count = 0
            for try await total in group {{
                precondition(total == 1)
                count += 1
            }}
            precondition(count == 16)
        }}

        print("OK")
    }}
}}
"""
        out = compile_and_run_swift(
            tmp_path, "p2_runtime_probe", probe, modules=("IELTSData",), parse_as_library=True, run_timeout=30.0
        )
        assert out.strip() == "OK"

    def test_database_manager_modular_split_structure(self) -> None:
        data_dir = APP_SOURCES / "Data"
        core_lines = (data_dir / "DatabaseManager.swift").read_text(encoding="utf-8").splitlines()
        assert len(core_lines) < 1600, f"DatabaseManager.swift should stay concise after split, got {len(core_lines)} lines"
        expected_extensions = [
            "DatabaseManager+ConnectionPool.swift",
            "DatabaseManager+SchemaMigration.swift",
            "DatabaseManager+BackupAndLint.swift",
            "DatabaseManager+Dashboard.swift",
            "DatabaseManager+Clips.swift",
            "DatabaseManager+Capture.swift",
            "DatabaseManager+ReviewDrills.swift",
            "DatabaseManager+Observability.swift",
        ]
        for fname in expected_extensions:
            assert (data_dir / fname).is_file(), f"Missing modular DatabaseManager extension: {fname}"
