from __future__ import annotations

import json
import os
import sqlite3
import subprocess
import sys
from pathlib import Path

import pytest

REPO_ROOT = Path(__file__).resolve().parent.parent
INIT_DB_SCRIPT = REPO_ROOT / "scripts" / "init_db.py"
CLI_BINARY = REPO_ROOT / "app" / ".build" / "debug" / "ielts-cli"


def _run_init_db(db_path: Path) -> None:
    env = os.environ.copy()
    env["IELTS_DB_PATH"] = str(db_path)
    res = subprocess.run(
        [sys.executable, str(INIT_DB_SCRIPT)],
        env=env,
        cwd=str(REPO_ROOT),
        capture_output=True,
        text=True,
        timeout=15,
    )
    assert res.returncode == 0, f"init_db.py failed:\nstdout={res.stdout}\nstderr={res.stderr}"


def _open_conn(db_path: Path) -> sqlite3.Connection:
    conn = sqlite3.connect(str(db_path), timeout=5.0)
    conn.execute("PRAGMA foreign_keys = ON;")
    conn.execute("PRAGMA busy_timeout = 5000;")
    return conn


def _run_cli(
    args: list[str],
    db_path: Path,
    payload: dict | None = None,
    timeout: int = 20,
) -> dict:
    assert CLI_BINARY.exists(), f"Missing ielts-cli binary at {CLI_BINARY}; build app first."
    env = os.environ.copy()
    env["IELTS_DB_PATH"] = str(db_path)
    stdin_text = json.dumps(payload, ensure_ascii=False) if payload is not None else None
    res = subprocess.run(
        [str(CLI_BINARY), *args],
        input=stdin_text,
        env=env,
        cwd=str(REPO_ROOT),
        capture_output=True,
        text=True,
        timeout=timeout,
    )
    assert res.returncode == 0, (
        f"ielts-cli {' '.join(args)} failed (rc={res.returncode})\n"
        f"stdout={res.stdout}\nstderr={res.stderr}"
    )
    return json.loads(res.stdout)


class TestObservabilitySchemaAndMigration:
    def test_v6_0_existing_database_without_obs_tables_migrates_via_swift_and_python(
        self, tmp_path: Path
    ) -> None:
        db_path = tmp_path / "legacy_v6_no_obs.db"
        _run_init_db(db_path)

        # Simulate an existing pre-observability v6.0 database (user_version = 600, no obs_* tables).
        with _open_conn(db_path) as conn:
            conn.executescript(
                """
                DROP TABLE obs_ui_events;
                DROP TABLE obs_audio_play_spans;
                DROP TABLE obs_capture_runs;
                DROP TABLE obs_perf_samples;
                INSERT INTO practice_logs (practiced_date, skill, test_name, raw_score, band_score, total_questions)
                VALUES ('2026-12-06', 'listening', 'Cambridge 18 Test 2', 32, 7.5, 40);
                PRAGMA user_version = 600;
                """
            )
            conn.commit()

        # Opening via Swift DatabaseManager (ielts-cli obs-audit) must lazily and idempotently
        # create all 4 obs_* tables and all observability indexes without touching business data.
        audit = _run_cli(["obs-audit", "--db", str(db_path)], db_path)
        assert audit["total_runs_scanned"] == 0
        assert audit["issue_count"] == 0

        with _open_conn(db_path) as conn:
            tables = {
                r[0]
                for r in conn.execute(
                    "SELECT name FROM sqlite_master WHERE type='table' AND name NOT LIKE 'sqlite_%';"
                ).fetchall()
            }
            for obs_table in (
                "obs_ui_events",
                "obs_audio_play_spans",
                "obs_capture_runs",
                "obs_perf_samples",
            ):
                assert obs_table in tables

            indexes = {
                r[0]
                for r in conn.execute(
                    "SELECT name FROM sqlite_master WHERE type='index' AND name NOT LIKE 'sqlite_%';"
                ).fetchall()
            }
            expected_obs_indexes = {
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
            assert expected_obs_indexes.issubset(indexes), (
                f"Missing obs indexes after Swift migration: {expected_obs_indexes - indexes}"
            )

            # Verify existing business record is untouched and schema migrated to v8.0.
            assert conn.execute("PRAGMA user_version;").fetchone() == (800,)
            row = conn.execute("SELECT test_name, raw_score, band_score FROM practice_logs;").fetchone()
            assert row == ("Cambridge 18 Test 2", 32, 7.5)

            # Verify obs_capture_runs.run_id UNIQUE constraint is active.
            conn.execute(
                """
                INSERT INTO obs_capture_runs (run_id, session_id, ts, source_url, page_kind, outcome)
                VALUES ('run-dup-1', 's1', '2026-12-07T00:00:00.000Z', 'https://ielts.koolearn.com/a', 'listening', 'saved');
                """
            )
            with pytest.raises(sqlite3.IntegrityError):
                conn.execute(
                    """
                    INSERT INTO obs_capture_runs (run_id, session_id, ts, source_url, page_kind, outcome)
                    VALUES ('run-dup-1', 's1', '2026-12-07T00:00:01.000Z', 'https://ielts.koolearn.com/a', 'listening', 'saved');
                    """
                )


class TestObservabilityRecorder:
    def test_records_all_ui_event_types_filters_short_audio_spans_and_keeps_mutation_epoch_stable(
        self, tmp_path: Path
    ) -> None:
        db_path = tmp_path / "recorder.db"
        _run_init_db(db_path)

        all_event_types = [
            "tab_switch",
            "test_open",
            "test_leave",
            "part_switch",
            "question_click",
            "transcript_block_click",
            "clip_open",
            "clip_recall",
            "dict_lookup",
            "plan_task_click",
            "practice_nav",
            "window_focus",
        ]
        ui_events = [
            {
                "event_type": ev_type,
                "entity_type": "test" if ev_type in ("test_open", "test_leave") else "ui",
                "entity_id": f"ent-{idx}",
                "duration_ms": 120 * (idx + 1),
                "meta_json": json.dumps({"idx": idx}),
            }
            for idx, ev_type in enumerate(all_event_types)
        ]

        audio_spans = [
            # Too short / invalid -> MUST be dropped before persistence
            {"log_id": 1, "part_index": 1, "start_sec": 10.0, "end_sec": 10.0, "trigger": "seek"},
            {"log_id": 1, "part_index": 1, "start_sec": 10.0, "end_sec": 10.49, "trigger": "play_button"},
            {"log_id": 1, "part_index": 1, "start_sec": 12.0, "end_sec": 11.0, "trigger": "seek"},
            # Valid (>= 0.5s) -> MUST be persisted
            {"log_id": 1, "part_index": 1, "start_sec": 10.0, "end_sec": 10.5, "playback_rate": 1.0, "trigger": "block_click"},
            {"log_id": 1, "part_index": 1, "start_sec": 20.0, "end_sec": 24.5, "playback_rate": 1.25, "trigger": "replay"},
        ]

        resp = _run_cli(
            ["obs-record-batch", "--db", str(db_path)],
            db_path,
            payload={
                "session_id": "sess-alpha",
                "flush_batch_size": 20,
                "flush_interval_sec": 8.0,
                "ui_events": ui_events,
                "audio_spans": audio_spans,
            },
        )

        assert resp["session_id"] == "sess-alpha"
        assert resp["accepted_audio_spans"] == 2
        assert resp["dropped_audio_spans"] == 3
        assert resp["stats_after_flush"]["buffered_count"] == 0
        assert resp["stats_after_flush"]["total_flushed_count"] == 14
        assert resp["stats_after_flush"]["dropped_short_audio_span_count"] == 3
        assert resp["stats_after_flush"]["is_timer_scheduled"] is False
        # Observability writes must NOT bump DatabaseManager mutationEpoch!
        assert resp["mutation_epoch_before"] == resp["mutation_epoch_after"]

        with _open_conn(db_path) as conn:
            saved_types = [
                r[0] for r in conn.execute("SELECT event_type FROM obs_ui_events ORDER BY id ASC;").fetchall()
            ]
            assert saved_types == all_event_types

            saved_spans = conn.execute(
                "SELECT start_sec, end_sec, playback_rate, trigger FROM obs_audio_play_spans ORDER BY id ASC;"
            ).fetchall()
            assert saved_spans == [
                (10.0, 10.5, 1.0, "block_click"),
                (20.0, 24.5, 1.25, "replay"),
            ]

    def test_auto_flushes_at_batch_threshold_and_via_coalesced_timer_with_zero_idle_timer_after(
        self, tmp_path: Path
    ) -> None:
        db_path = tmp_path / "auto_flush.db"
        _run_init_db(db_path)

        # 1. Threshold flush at 20 items without explicit flushNow() + concurrent cachedReads
        events_20 = [
            {"event_type": "question_click", "entity_type": "question", "entity_id": f"q-{i}"}
            for i in range(20)
        ]
        threshold_resp = _run_cli(
            ["obs-record-batch", "--db", str(db_path)],
            db_path,
            payload={
                "session_id": "sess-threshold",
                "flush_batch_size": 20,
                "flush_interval_sec": 8.0,
                "wait_ms_before_flush": 150,
                "skip_explicit_flush": True,
                "concurrent_readers": True,
                "ui_events": events_20,
            },
        )
        assert threshold_resp["stats_after_flush"]["buffered_count"] == 0
        assert threshold_resp["stats_after_flush"]["total_flushed_count"] == 20
        assert threshold_resp["stats_after_flush"]["flush_count"] >= 1
        assert threshold_resp["stats_after_flush"]["is_timer_scheduled"] is False
        assert threshold_resp["mutation_epoch_before"] == threshold_resp["mutation_epoch_after"]

        # 2. Coalesced timer flush for < 20 items without explicit flushNow()
        events_3 = [
            {"event_type": "tab_switch", "entity_type": "tab", "entity_id": f"tab-{i}"}
            for i in range(3)
        ]
        timer_resp = _run_cli(
            ["obs-record-batch", "--db", str(db_path)],
            db_path,
            payload={
                "session_id": "sess-timer",
                "flush_batch_size": 20,
                "flush_interval_sec": 0.12,
                "wait_ms_before_flush": 350,
                "skip_explicit_flush": True,
                "ui_events": events_3,
            },
        )
        assert timer_resp["stats_after_flush"]["buffered_count"] == 0
        assert timer_resp["stats_after_flush"]["total_flushed_count"] == 3
        assert timer_resp["stats_after_flush"]["flush_count"] == 1
        assert timer_resp["stats_after_flush"]["is_timer_scheduled"] is False

        with _open_conn(db_path) as conn:
            total = conn.execute("SELECT COUNT(*) FROM obs_ui_events;").fetchone()[0]
            assert total == 23


class TestCaptureQualityAuditor:
    def test_clean_full_listening_and_clean_single_section_reading_have_zero_anomalies(
        self, tmp_path: Path
    ) -> None:
        db_path = tmp_path / "audit_clean.db"
        _run_init_db(db_path)

        # Full 40-question Listening test with 4 audio parts & content blocks
        items = [
            {
                "q_num": q,
                "part": ((q - 1) // 10) + 1,
                "question_text": f"Question {q} text",
                "user_answer": "ans",
                "correct_answer": "ans",
                "is_correct": True,
                "transcript_excerpt": f"Excerpt {q}",
                "official_explanation": f"Explanation {q}",
            }
            for q in range(1, 41)
        ]
        materials = [
            {
                "part": part,
                "title": f"Part {part}",
                "content_blocks": [{"id": f"p{part}-b1", "text": "Transcript line", "start_sec": 0.0, "end_sec": 12.0}],
                "question_groups": [
                    {"group_index": 1, "q_start": (part - 1) * 10 + 1, "q_end": part * 10, "question_type": "gap_fill"}
                ],
                "audio_url": f"https://cdn.koolearn.com/p{part}.mp3",
                "audio_local_path": f"audio/p{part}.mp3",
            }
            for part in range(1, 5)
        ]
        listening_res = _run_cli(
            ["obs-audit-draft"],
            db_path,
            payload={
                "mode": "objective",
                "skill": "listening",
                "total_questions": 40,
                "band_score": 8.0,
                "items": items,
                "materials": materials,
            },
        )
        assert listening_res["anomalies"] == []
        assert listening_res["anomalies_json"] == "[]"
        assert listening_res["has_regression"] is False
        assert listening_res["metrics"]["is_full_test"] is True
        assert listening_res["metrics"]["expected_questions"] == 40
        # 40 items + 4*4 blocks + 4*8 groups + 4*20 audio = 168
        assert listening_res["richness_score"] == 168

        # Single-section Reading Passage 3 (Q27..Q40, 14 questions, part=3) must NOT trigger full-test 40Q error
        passage3_items = [
            {
                "q_num": q,
                "part": 3,
                "question_text": f"Passage 3 Q{q}",
                "user_answer": "TRUE",
                "correct_answer": "TRUE",
                "is_correct": True,
            }
            for q in range(27, 41)
        ]
        passage3_res = _run_cli(
            ["obs-audit-draft"],
            db_path,
            payload={
                "mode": "objective",
                "skill": "reading",
                "total_questions": 14,
                "items": passage3_items,
                "materials": [
                    {
                        "part": 3,
                        "title": "Passage 3",
                        "content_blocks": [{"id": "b1", "label": "A", "text": "Paragraph A content"}],
                        "question_groups": [],
                    }
                ],
            },
        )
        assert passage3_res["metrics"]["is_full_test"] is False
        assert passage3_res["anomalies"] == []

    def test_detects_gaps_missing_fields_missing_media_and_richness_regression(
        self, tmp_path: Path
    ) -> None:
        db_path = tmp_path / "audit_anomalies.db"
        _run_init_db(db_path)

        # Full listening test missing Q20 & Q40, missing correct_answer on Q1, missing audio on Part 2,
        # failed download, AND richness regression from 250 down to current score.
        items = []
        for q in range(1, 41):
            if q in (20, 40):
                continue
            items.append(
                {
                    "q_num": q,
                    "part": ((q - 1) // 10) + 1,
                    "question_text": "",
                    "user_answer": "a",
                    "correct_answer": "" if q == 1 else "a",
                    "is_correct": q != 1,
                    "transcript_excerpt": "",
                    "official_explanation": "",
                }
            )

        res = _run_cli(
            ["obs-audit-draft"],
            db_path,
            payload={
                "mode": "objective",
                "skill": "listening",
                "total_questions": 40,
                "items": items,
                "materials": [
                    {
                        "part": 1,
                        "audio_url": "https://cdn.koolearn.com/p1.mp3",
                        "audio_local_path": "",
                    }
                ],
                "richness_before": 250,
                "failed_media_downloads": 2,
            },
        )
        codes = {a["code"] for a in res["anomalies"]}
        assert "incomplete_question_count" in codes
        assert "missing_correct_answer" in codes
        assert "missing_question_text" in codes
        assert "missing_listening_transcript" in codes
        assert "missing_listening_audio" in codes
        assert "uncached_listening_audio" in codes
        assert "media_download_failed" in codes
        assert "regression" in codes
        assert res["has_regression"] is True
        assert res["metrics"]["missing_question_numbers"] == [20, 40]
        assert res["metrics"]["missing_correct_answer_count"] == 1
        assert res["metrics"]["missing_question_text_count"] == 38
        assert res["metrics"]["missing_transcript_excerpt_count"] == 38
        assert res["metrics"]["missing_official_explanation_count"] == 38

        # Writing Task 1 missing chart image -> error; Task 2 without image -> clean
        task1_missing = _run_cli(
            ["obs-audit-draft"],
            db_path,
            payload={
                "mode": "writing",
                "task_type": "task1",
                "prompt_text": "The chart below shows...",
                "essay_text": "Overall, the chart illustrates...",
                "word_count": 175,
                "richness_before": 300,
            },
        )
        t1_codes = {a["code"] for a in task1_missing["anomalies"]}
        assert "missing_task1_chart_image" in t1_codes
        assert "regression" in t1_codes
        assert task1_missing["has_regression"] is True

        task2_clean = _run_cli(
            ["obs-audit-draft"],
            db_path,
            payload={
                "mode": "writing",
                "task_type": "task2",
                "prompt_text": "Some people think...",
                "essay_text": "In contemporary society...",
                "word_count": 280,
            },
        )
        assert task2_clean["anomalies"] == []

    def test_writing_revision_pre_media_cache_and_per_part_score_invariants(
        self, tmp_path: Path
    ) -> None:
        db_path = tmp_path / "audit_invariants.db"
        _run_init_db(db_path)

        # 1. Normal shortened writing revision (280w -> 245w, prompt + essay + chart intact) -> NO regression!
        revised_t1 = _run_cli(
            ["obs-audit-draft"],
            db_path,
            payload={
                "mode": "writing",
                "task_type": "task1",
                "prompt_text": "The bar chart shows...",
                "essay_text": "Revised tighter Task 1 essay...",
                "word_count": 245,
                "image_url": "https://cdn.koolearn.com/chart.png",
                "image_path": "images/chart.png",
                "richness_before": 350,  # e.g., 280w + 50 img + 20 prompt
            },
        )
        assert revised_t1["anomalies"] == []
        assert revised_t1["has_regression"] is False

        # Severe collapse (280w -> 40w, richness 300 -> 60 < 150) -> MUST flag regression!
        collapsed_t2 = _run_cli(
            ["obs-audit-draft"],
            db_path,
            payload={
                "mode": "writing",
                "task_type": "task2",
                "prompt_text": "Some people think...",
                "essay_text": "Truncated snippet.",
                "word_count": 40,
                "richness_before": 300,
            },
        )
        assert collapsed_t2["has_regression"] is True
        assert "regression" in {a["code"] for a in collapsed_t2["anomalies"]}

        # 2. Pre-media-cache audit (check_local_media_cache=False) suppresses uncached_* warnings
        # while still catching truly missing audio/chart images.
        pre_cache_t1 = _run_cli(
            ["obs-audit-draft"],
            db_path,
            payload={
                "mode": "writing",
                "task_type": "task1",
                "prompt_text": "The line graph illustrates...",
                "essay_text": "Overall, temperatures rose...",
                "word_count": 180,
                "image_url": "https://cdn.koolearn.com/chart.png",
                "image_path": "",
                "check_local_media_cache": False,
            },
        )
        assert pre_cache_t1["anomalies"] == []

        pre_cache_listening = _run_cli(
            ["obs-audit-draft"],
            db_path,
            payload={
                "mode": "objective",
                "skill": "listening",
                "total_questions": 10,
                "items": [
                    {
                        "q_num": q,
                        "part": 1,
                        "question_text": f"Q{q}",
                        "user_answer": "a",
                        "correct_answer": "a",
                        "is_correct": True,
                    }
                    for q in range(1, 11)
                ],
                "materials": [
                    {
                        "part": 1,
                        "content_blocks": [{"id": "b1", "text": "Hello"}],
                        "audio_url": "https://cdn.koolearn.com/p1.mp3",
                        "audio_local_path": "",
                    }
                ],
                "check_local_media_cache": False,
            },
        )
        assert pre_cache_listening["anomalies"] == []

        # 3. Multi-part Reading missing passage blocks on Parts 2 & 3 + score_mismatch + 39Q contiguous warning
        reading_items = [
            {
                "q_num": q,
                "part": 1 if q <= 13 else (2 if q <= 26 else 3),
                "question_text": f"Q{q}",
                "user_answer": "TRUE",
                "correct_answer": "TRUE",
                "is_correct": True,
            }
            for q in range(1, 40)  # Contiguous 1..39 (39 questions -> warning, not error)
        ]
        reading_audit = _run_cli(
            ["obs-audit-draft"],
            db_path,
            payload={
                "mode": "objective",
                "skill": "reading",
                "raw_score": 25,  # Mismatch: 39 items are is_correct=True!
                "total_questions": 39,
                "items": reading_items,
                "materials": [
                    {
                        "part": 1,
                        "content_blocks": [{"id": "p1-b1", "text": "Passage 1 body"}],
                    }
                    # Parts 2 & 3 lack content_blocks -> missing_reading_passage
                ],
            },
        )
        by_code = {a["code"]: a for a in reading_audit["anomalies"]}
        assert "incomplete_question_count" in by_code
        assert by_code["incomplete_question_count"]["severity"] == "warning"
        assert "score_mismatch" in by_code
        assert by_code["score_mismatch"]["severity"] == "error"
        assert "missing_reading_passage" in by_code
        assert by_code["missing_reading_passage"]["severity"] == "error"
        assert by_code["missing_reading_passage"]["details"]["parts"] == "2,3"

        # 4. Multi-part Listening where Part 1 has transcript blocks but Part 2 has none
        listening_2part = _run_cli(
            ["obs-audit-draft"],
            db_path,
            payload={
                "mode": "objective",
                "skill": "listening",
                "total_questions": 20,
                "items": [
                    {
                        "q_num": q,
                        "part": 1 if q <= 10 else 2,
                        "question_text": f"Q{q}",
                        "user_answer": "x",
                        "correct_answer": "x",
                        "is_correct": True,
                    }
                    for q in range(1, 21)
                ],
                "materials": [
                    {
                        "part": 1,
                        "content_blocks": [{"id": "p1-b1", "text": "Part 1 script"}],
                        "audio_url": "https://cdn.koolearn.com/p1.mp3",
                        "audio_local_path": "audio/p1.mp3",
                    },
                    {
                        "part": 2,
                        "content_blocks": [],
                        "audio_url": "https://cdn.koolearn.com/p2.mp3",
                        "audio_local_path": "audio/p2.mp3",
                    },
                ],
            },
        )
        l_by_code = {a["code"]: a for a in listening_2part["anomalies"]}
        assert "missing_listening_transcript" in l_by_code
        assert l_by_code["missing_listening_transcript"]["severity"] == "warning"
        assert l_by_code["missing_listening_transcript"]["details"]["parts"] == "2"


class TestRawCaptureRetention:
    def test_prunes_only_old_clean_captures_and_preserves_failed_anomalous_regressed_and_latest_clean(
        self, tmp_path: Path
    ) -> None:
        db_path = tmp_path / "retention.db"
        _run_init_db(db_path)

        large_payload = json.dumps({"dom": "x" * 2048})
        old_ts = "2020-01-01 10:00:00"
        recent_ts = "2099-01-01 10:00:00"

        with _open_conn(db_path) as conn:
            # 1..4: Old clean parsed captures (keep_latest_clean=1 will protect #4, prune #1, #2, #3)
            ids: dict[str, int] = {}
            for label, status, created_at in [
                ("old_clean_1", "parsed", "2020-01-01 08:00:00"),
                ("old_clean_2", "parsed", "2020-01-02 08:00:00"),
                ("old_clean_3", "parsed", "2020-01-03 08:00:00"),
                ("recent_clean", "parsed", recent_ts),
                ("old_failed_status", "failed", old_ts),
                ("old_pending_status", "pending", old_ts),
                ("old_parse_error_run", "parsed", old_ts),
                ("old_anomalous_run", "parsed", old_ts),
                ("old_regressed_run", "parsed", old_ts),
            ]:
                cur = conn.execute(
                    """
                    INSERT INTO raw_captures (source_url, page_title, skill_hint, payload_json, status, created_at)
                    VALUES (?, ?, 'listening', ?, ?, ?);
                    """,
                    (f"https://ielts.koolearn.com/{label}", label, large_payload, status, created_at),
                )
                ids[label] = int(cur.lastrowid)

            # Link obs_capture_runs rows
            conn.executemany(
                """
                INSERT INTO obs_capture_runs (
                    run_id, session_id, ts, source_url, page_kind, outcome,
                    raw_capture_id, anomalies_json, richness_before, richness_after
                )
                VALUES (?, 's1', '2026-12-07T00:00:00.000Z', 'https://ielts.koolearn.com/x', 'listening', ?, ?, ?, ?, ?);
                """,
                [
                    ("run-clean-1", "saved", ids["old_clean_1"], "[]", 100, 120),
                    ("run-clean-2", "upgraded", ids["old_clean_2"], "[]", 120, 140),
                    ("run-parse-err", "parse_error", ids["old_parse_error_run"], "[]", None, 0),
                    ("run-anomalous", "saved", ids["old_anomalous_run"], '[{"code":"missing_listening_audio"}]', None, 80),
                    ("run-regressed", "saved", ids["old_regressed_run"], "[]", 200, 90),
                ],
            )
            conn.commit()

        # Keep latest 2 clean captures (recent_clean and old_clean_3); prune old_clean_1 & old_clean_2
        first = _run_cli(
            [
                "obs-prune-raw-captures",
                "--db",
                str(db_path),
                "--older-than-days",
                "14",
                "--keep-latest-clean",
                "2",
            ],
            db_path,
        )
        assert first["pruned_count"] == 2
        assert first["reclaimed_bytes"] > 3000
        assert first["kept_latest_clean_count"] == 2
        assert first["preserved_anomalous_count"] == 4

        with _open_conn(db_path) as conn:
            payloads = dict(conn.execute("SELECT id, payload_json FROM raw_captures;").fetchall())
            assert payloads[ids["old_clean_1"]] == '{"pruned":true}'
            assert payloads[ids["old_clean_2"]] == '{"pruned":true}'
            # Strictly preserved:
            for preserved_key in (
                "old_clean_3",
                "recent_clean",
                "old_failed_status",
                "old_pending_status",
                "old_parse_error_run",
                "old_anomalous_run",
                "old_regressed_run",
            ):
                assert payloads[ids[preserved_key]] == large_payload, f"{preserved_key} was unexpectedly pruned!"

        # Second invocation must be idempotent (0 rows pruned)
        second = _run_cli(
            [
                "obs-prune-raw-captures",
                "--db",
                str(db_path),
                "--older-than-days",
                "14",
                "--keep-latest-clean",
                "2",
            ],
            db_path,
        )
        assert second["pruned_count"] == 0
        assert second["reclaimed_bytes"] == 0


class TestReadOnlyCLICommands:
    def test_obs_audit_obs_summary_with_transcript_heat_and_obs_perf_with_live_sample(
        self, tmp_path: Path
    ) -> None:
        db_path = tmp_path / "cli_reports.db"
        _run_init_db(db_path)

        # Seed a real listening practice log + timed transcript blocks for heat intersection
        with _open_conn(db_path) as conn:
            log_id = int(
                conn.execute(
                    """
                    INSERT INTO practice_logs (practiced_date, skill, test_name, raw_score, band_score, total_questions)
                    VALUES ('2026-12-07', 'listening', 'Cambridge 19 Test 1', 30, 7.0, 40);
                    """
                ).lastrowid
            )
            blocks = [
                {"id": "b1", "label": "00:00", "text": "Good morning, welcome to the library.", "start_sec": 0.0, "end_sec": 10.0},
                {"id": "b2", "label": "00:10", "text": "The exhibition opens on Tuesday at 9am.", "start_sec": 10.0, "end_sec": 22.0},
                {"id": "b3", "label": "00:22", "text": "Please register at the main desk.", "start_sec": 22.0, "end_sec": 35.0},
            ]
            conn.execute(
                """
                INSERT INTO practice_materials (log_id, part, title, content_blocks_json)
                VALUES (?, 1, 'Part 1', ?);
                """,
                (log_id, json.dumps(blocks)),
            )
            conn.commit()

        # Populate telemetry via real ObservabilityRecorder
        _run_cli(
            ["obs-record-batch", "--db", str(db_path)],
            db_path,
            payload={
                "session_id": "sess-report-1",
                "ui_events": [
                    {"ts": "2026-12-07T10:00:00.000Z", "event_type": "test_open", "entity_type": "practice_log", "entity_id": f"log:{log_id}"},
                    {"ts": "2026-12-07T10:01:00.000Z", "event_type": "test_leave", "entity_type": "practice_log", "entity_id": f"log:{log_id}", "duration_ms": 60000},
                    {"ts": "2026-12-07T10:02:00.000Z", "event_type": "question_click", "entity_type": "question", "entity_id": "q:14"},
                    {"ts": "2026-12-07T10:03:00.000Z", "event_type": "question_click", "entity_type": "question", "entity_id": "q:14"},
                    {"ts": "2026-12-07T10:04:00.000Z", "event_type": "clip_recall", "entity_type": "clip", "entity_id": "clip:7"},
                ],
                "audio_spans": [
                    # Hits b2 three times, b1 once, b3 zero times
                    {"ts": "2026-12-07T10:00:10.000Z", "log_id": log_id, "part_index": 1, "start_sec": 8.0, "end_sec": 15.0, "playback_rate": 1.0, "trigger": "play_button"},
                    {"ts": "2026-12-07T10:00:20.000Z", "log_id": log_id, "part_index": 1, "start_sec": 11.0, "end_sec": 18.0, "playback_rate": 0.75, "trigger": "replay"},
                    {"ts": "2026-12-07T10:00:30.000Z", "log_id": log_id, "part_index": 1, "start_sec": 12.0, "end_sec": 20.0, "playback_rate": 1.0, "trigger": "block_click"},
                ],
                "capture_runs": [
                    {
                        "run_id": "run-ok",
                        "ts": "2026-12-07T10:00:00.000Z",
                        "source_url": "https://ielts.koolearn.com/ok",
                        "page_kind": "listening",
                        "capture_fingerprint": "fp-ok",
                        "outcome": "saved",
                        "parse_ms": 12.0,
                        "media_ms": 40.0,
                        "db_ms": 3.0,
                        "anomalies_json": "[]",
                        "richness_before": 100,
                        "richness_after": 168,
                    },
                    {
                        "run_id": "run-parse-err",
                        "ts": "2026-12-07T10:01:00.000Z",
                        "source_url": "https://ielts.koolearn.com/err",
                        "page_kind": "reading",
                        "outcome": "parse_error",
                        "parse_ms": 5.0,
                        "error_code": "json_decode_failed",
                        "error_detail": "unexpected EOF",
                    },
                    {
                        "run_id": "run-regressed",
                        "ts": "2026-12-07T10:02:00.000Z",
                        "source_url": "https://ielts.koolearn.com/reg",
                        "page_kind": "writing_task1",
                        "capture_fingerprint": "fp-w1",
                        "outcome": "upgraded",
                        "anomalies_json": '[{"code":"regression","severity":"error","message":"drop"}]',
                        "richness_before": 220,
                        "richness_after": 150,
                    },
                ],
                "perf_samples": [
                    {"ts": "2026-12-07T10:00:00.000Z", "sample_kind": "launch", "metric_name": "tti_ms", "value": 120.0, "unit": "ms"},
                    {"ts": "2026-12-07T10:01:00.000Z", "sample_kind": "launch", "metric_name": "tti_ms", "value": 180.0, "unit": "ms"},
                    {"ts": "2026-12-07T10:02:00.000Z", "sample_kind": "launch", "metric_name": "tti_ms", "value": 150.0, "unit": "ms"},
                    {"ts": "2026-12-07T10:02:00.000Z", "sample_kind": "memory", "metric_name": "phys_footprint_bytes", "value": 64_000_000.0, "unit": "bytes"},
                ],
            },
        )

        # 1. obs-audit
        audit = _run_cli(["obs-audit", "--db", str(db_path)], db_path)
        assert audit["total_runs_scanned"] == 3
        assert audit["issue_count"] == 2
        assert audit["parse_error_count"] == 1
        assert audit["anomalous_count"] == 1
        assert audit["regression_count"] == 1
        issue_run_ids = {item["run_id"] for item in audit["issues"]}
        assert issue_run_ids == {"run-parse-err", "run-regressed"}

        # 2. obs-summary
        summary = _run_cli(["obs-summary", "--db", str(db_path)], db_path)
        assert summary["ui_events"]["total_events"] == 5
        assert summary["ui_events"]["session_count"] == 1
        assert summary["ui_events"]["top_tests"][0]["entity_id"] == f"log:{log_id}"
        assert summary["ui_events"]["top_tests"][0]["count"] == 1
        assert summary["ui_events"]["top_tests"][0]["total_duration_ms"] == 60000
        assert summary["ui_events"]["top_questions"][0]["entity_id"] == "q:14"
        assert summary["ui_events"]["top_questions"][0]["count"] == 2
        assert summary["ui_events"]["top_clips"][0]["entity_id"] == "clip:7"

        assert summary["audio_play_spans"]["total_spans"] == 3
        assert summary["audio_play_spans"]["total_played_sec"] == pytest.approx(22.0, abs=1e-3)
        assert len(summary["audio_play_spans"]["per_log_part"]) == 1
        heat = summary["audio_play_spans"]["transcript_block_heat"]
        assert len(heat) == 2
        assert heat[0]["block_id"] == "b2"
        assert heat[0]["hit_count"] == 3
        # Overlaps with b2 (10..22): [10..15]=5 + [11..18]=7 + [12..20]=8 = 20s
        assert heat[0]["total_overlap_sec"] == pytest.approx(20.0, abs=1e-3)
        assert heat[1]["block_id"] == "b1"
        assert heat[1]["hit_count"] == 1
        assert heat[1]["total_overlap_sec"] == pytest.approx(2.0, abs=1e-3)

        assert summary["capture_runs"]["total_runs"] == 3
        assert summary["capture_runs"]["success_count"] == 2
        assert summary["capture_runs"]["failure_count"] == 1
        assert summary["capture_runs"]["effective_success_rate"] == pytest.approx(2 / 3, abs=1e-4)

        # 3. obs-perf (stored aggregates + real macOS --live-sample via RuntimePerfSampler)
        perf = _run_cli(["obs-perf", "--db", str(db_path), "--live-sample"], db_path)
        assert perf["total_samples"] == 4
        launch_metrics = perf["by_category"]["launch"]
        assert len(launch_metrics) == 1
        tti = launch_metrics[0]
        assert tti["metric_name"] == "tti_ms"
        assert tti["count"] == 3
        assert tti["min"] == 120.0
        assert tti["max"] == 180.0
        assert tti["avg"] == 150.0
        assert tti["p50"] == 150.0
        assert tti["latest"] == 150.0

        live = perf["live_sample"]
        assert live is not None
        assert live["checkpoint"] == "cli_live_sample"
        assert live["phys_footprint_bytes"] > 0
        assert live["peak_footprint_bytes"] >= live["phys_footprint_bytes"]
        assert live["thread_count"] >= 1
        assert live["thermal_state"] in (0, 1, 2, 3)
        assert live["thermal_state_label"] in ("nominal", "fair", "serious", "critical")
        assert live["user_time_ms"] >= 0.0
        assert live["system_time_ms"] >= 0.0

        # Filter by --kind
        perf_mem = _run_cli(["obs-perf", "--db", str(db_path), "--kind", "memory"], db_path)
        assert list(perf_mem["by_category"].keys()) == ["memory"]
        assert perf_mem["live_sample"] is None

        # Filter by --since and --limit on obs-audit
        audit_since = _run_cli(
            ["obs-audit", "--db", str(db_path), "--since", "2026-12-07T10:01:30.000Z"],
            db_path,
        )
        assert audit_since["total_runs_scanned"] == 1
        assert audit_since["issues"][0]["run_id"] == "run-regressed"

        # Verify single-section question gap, duplicate q_num, missing diagram image, and snapshot regression
        gap_res = _run_cli(
            ["obs-audit-draft"],
            db_path,
            payload={
                "mode": "objective",
                "skill": "reading",
                "total_questions": 3,
                "items": [
                    {"q_num": 14, "part": 2, "question_text": "Q14", "user_answer": "A", "correct_answer": "A", "is_correct": True},
                    {"q_num": 14, "part": 2, "question_text": "Q14 dup", "user_answer": "A", "correct_answer": "A", "is_correct": True},
                    {"q_num": 17, "part": 2, "question_text": "Q17", "user_answer": "B", "correct_answer": "B", "is_correct": True},
                ],
                "materials": [
                    {
                        "part": 2,
                        "question_groups": [
                            {"group_index": 1, "q_start": 14, "q_end": 17, "question_type": "map_labeling"}
                        ],
                    }
                ],
            },
        )
        gap_codes = {a["code"] for a in gap_res["anomalies"]}
        assert "duplicate_question_numbers" in gap_codes
        assert "question_number_gap" in gap_codes
        assert "missing_diagram_image" in gap_codes
        assert gap_res["metrics"]["missing_question_numbers"] == [15, 16]
        assert gap_res["metrics"]["duplicate_question_numbers"] == [14]

        snap_res = _run_cli(
            ["obs-audit-draft"],
            db_path,
            payload={
                "mode": "snapshot",
                "source_url": "https://ielts.koolearn.com/fallback",
                "skill_hint": "listening",
                "richness_before": 120,
            },
        )
        snap_codes = {a["code"] for a in snap_res["anomalies"]}
        assert snap_codes == {"snapshot_fallback", "regression"}
        assert snap_res["has_regression"] is True
        assert snap_res["richness_score"] == 0

    def test_user_dismissed_outcome_and_capture_sheet_breadcrumbs_in_obs_audit_and_summary(
        self, tmp_path: Path
    ) -> None:
        db_path = tmp_path / "user_dismissed_obs.db"
        _run_init_db(db_path)

        _run_cli(
            ["obs-record-batch", "--db", str(db_path)],
            db_path,
            payload={
                "session_id": "sess-dismiss-audit",
                "ui_events": [
                    {
                        "ts": "2026-12-08T03:04:19.100Z",
                        "event_type": "capture_sheet_open",
                        "entity_type": "capture",
                        "entity_id": "koolearn:reading:result:4221",
                        "meta_json": json.dumps(
                            {
                                "mode": "auto",
                                "page_kind": "reading",
                                "queue_depth": "0",
                                "run_id": "run-p2-dismissed",
                                "trigger_source": "network:objective_result",
                            }
                        ),
                    },
                    {
                        "ts": "2026-12-08T03:04:20.000Z",
                        "event_type": "capture_queued",
                        "entity_type": "capture",
                        "entity_id": "koolearn:reading:result:4222",
                        "meta_json": json.dumps(
                            {
                                "page_kind": "reading",
                                "queue_depth": "1",
                                "queue_reason": "sheet_presenting",
                                "run_id": "run-p3-queued",
                                "trigger_source": "host_route_sync",
                            }
                        ),
                    },
                ],
                "capture_runs": [
                    {
                        "run_id": "run-p1-saved",
                        "ts": "2026-12-08T03:00:00.000Z",
                        "source_url": "https://liuxue.koolearn.com/ielts/read/result/?id=4220",
                        "page_kind": "reading",
                        "capture_fingerprint": "koolearn:reading:result:4220",
                        "outcome": "saved",
                        "parse_ms": 8.0,
                        "db_ms": 2.0,
                        "anomalies_json": "[]",
                        "richness_after": 110,
                    },
                    {
                        "run_id": "run-p2-dismissed",
                        "ts": "2026-12-08T03:04:25.000Z",
                        "source_url": "https://liuxue.koolearn.com/ielts/read/result/?id=4221",
                        "page_kind": "reading",
                        "capture_fingerprint": "koolearn:reading:result:4221",
                        "outcome": "user_dismissed",
                        "parse_ms": 6.5,
                        "payload_bytes": 4096,
                        "anomalies_json": "[]",
                        "meta_json": json.dumps(
                            {"capture_mode": "auto", "dismiss_trigger": "cancel_button"}
                        ),
                    },
                    {
                        "run_id": "run-p3-dismissed-esc",
                        "ts": "2026-12-08T03:40:15.000Z",
                        "source_url": "https://liuxue.koolearn.com/ielts/read/result/?id=4222",
                        "page_kind": "reading",
                        "capture_fingerprint": "koolearn:reading:result:4222",
                        "outcome": "user_dismissed",
                        "parse_ms": 7.0,
                        "payload_bytes": 4200,
                        "anomalies_json": "[]",
                        "meta_json": json.dumps(
                            {"capture_mode": "auto", "dismiss_trigger": "sheet_dismiss"}
                        ),
                    },
                    {
                        "run_id": "run-real-parse-err",
                        "ts": "2026-12-08T03:50:00.000Z",
                        "source_url": "https://liuxue.koolearn.com/ielts/read/result/?id=9999",
                        "page_kind": "reading",
                        "outcome": "parse_error",
                        "parse_ms": 1.0,
                        "error_code": "invalid_json",
                        "error_detail": "unexpected token",
                    },
                ],
            },
        )

        # obs-audit must count user_dismissed cleanly without classifying it as an issue or parser crash.
        audit = _run_cli(["obs-audit", "--db", str(db_path)], db_path)
        assert audit["total_runs_scanned"] == 4
        assert audit["outcome_counts"]["saved"] == 1
        assert audit["outcome_counts"]["user_dismissed"] == 2
        assert audit["outcome_counts"]["parse_error"] == 1
        assert audit["parse_error_count"] == 1
        assert audit["media_failed_count"] == 0
        assert audit["incomplete_count"] == 0
        assert audit["anomalous_count"] == 0
        assert audit["regression_count"] == 0
        assert audit["issue_count"] == 1
        assert [item["run_id"] for item in audit["issues"]] == ["run-real-parse-err"]

        # obs-summary must expose capture_sheet_open / capture_queued UI breadcrumbs and keep
        # effective_success_rate unaffected by user_dismissed runs.
        summary = _run_cli(["obs-summary", "--db", str(db_path)], db_path)
        assert summary["ui_events"]["total_events"] == 2
        assert summary["ui_events"]["by_event_type"]["capture_sheet_open"] == 1
        assert summary["ui_events"]["by_event_type"]["capture_queued"] == 1
        assert summary["ui_events"]["top_tests"] == []
        assert summary["ui_events"]["top_questions"] == []
        assert summary["ui_events"]["top_clips"] == []

        cap = summary["capture_runs"]
        assert cap["total_runs"] == 4
        assert cap["success_count"] == 1
        assert cap["failure_count"] == 1
        assert cap["by_outcome"]["user_dismissed"] == 2
        assert cap["effective_success_rate"] == pytest.approx(0.5, abs=1e-4)
