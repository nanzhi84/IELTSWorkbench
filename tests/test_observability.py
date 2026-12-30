from __future__ import annotations

import hashlib
import json
import sqlite3
import stat
import statistics
import time
from collections.abc import Callable
from pathlib import Path
from typing import Any

import pytest

from conftest import (
    APP_SOURCES,
    compile_and_run_swift,
    create_attachment,
    db_indexes,
    db_tables,
    init_db,
    open_conn,
    run_cli_json,
    run_cli_raw,
)


def _obs(cmd: str, db_path: Path, payload: dict[str, Any] | None = None, *extra: str) -> dict[str, Any]:
    return run_cli_json([cmd, "--db", str(db_path), *extra], db_path=db_path, payload=payload)


def _audit_draft(db_path: Path, payload: dict[str, Any]) -> dict[str, Any]:
    return run_cli_json(["obs-audit-draft"], db_path=db_path, payload=payload)


def _obj_items(
    q_nums: Any,
    part_fn: Callable[[int], int],
    *,
    ans: str = "ans",
    prefix: str = "Q",
    rich: bool = False,
) -> list[dict[str, Any]]:
    items: list[dict[str, Any]] = []
    for q in q_nums:
        item: dict[str, Any] = {
            "q_num": q, "part": part_fn(q), "question_text": f"{prefix}{q}",
            "user_answer": ans, "correct_answer": ans, "is_correct": True,
        }
        if rich:
            item["official_explanation"] = f"Explanation {q}"
        items.append(item)
    return items


@pytest.mark.requires_macos
class TestObservabilitySchema:
    def test_fresh_v12_database_initializes_obs_tables_indexes_and_unique_run_id(
        self, tmp_path: Path
    ) -> None:
        db_path = tmp_path / "v12_obs.db"
        init_db(db_path)

        run_cli_json("practice-logs", raw_input="", db_path=db_path)
        audit = _obs("obs-audit", db_path)
        assert (audit["total_runs_scanned"], audit["issue_count"]) == (0, 0)

        with open_conn(db_path) as conn:
            assert {
                "obs_sessions", "obs_ui_events", "obs_input_events", "obs_audio_play_spans",
                "obs_audio_events", "obs_capture_runs", "obs_perf_samples", "speaking_audio_takes",
            }.issubset(db_tables(conn))
            expected_obs_indexes = {
                "idx_obs_sessions_started",
                "idx_obs_ui_events_ts", "idx_obs_ui_events_session_ts", "idx_obs_ui_events_type_ts",
                "idx_obs_ui_events_trace_id", "idx_obs_ui_events_surface_ts",
                "idx_obs_input_events_ts", "idx_obs_input_events_session_ts",
                "idx_obs_input_events_entity_ts", "idx_obs_input_events_surface_ts",
                "idx_obs_audio_spans_log_part", "idx_obs_audio_spans_ts",
                "idx_obs_audio_spans_session", "idx_obs_audio_spans_skill_ts",
                "idx_obs_audio_events_ts", "idx_obs_audio_events_session_ts", "idx_obs_audio_events_entity_ts",
                "idx_speaking_audio_takes_turn", "idx_speaking_audio_takes_turn_active",
                "idx_speaking_audio_takes_drill", "idx_speaking_audio_takes_drill_active",
                "idx_speaking_audio_takes_session",
                "idx_obs_capture_runs_ts", "idx_obs_capture_runs_outcome_ts", "idx_obs_capture_runs_fingerprint",
                "idx_obs_capture_runs_raw_capture", "idx_obs_capture_runs_session", "idx_obs_capture_runs_group",
                "idx_obs_capture_runs_trace_id",
                "idx_obs_perf_samples_kind_metric_ts", "idx_obs_perf_samples_ts", "idx_obs_perf_samples_trace_id",
            }
            indexes = db_indexes(conn)
            assert expected_obs_indexes.issubset(indexes), f"Missing obs indexes: {expected_obs_indexes - indexes}"
            assert conn.execute("PRAGMA user_version;").fetchone() == (1500,)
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


@pytest.mark.requires_macos
class TestObservabilityRecorder:
    def test_records_all_ui_event_types_filters_short_audio_spans_and_keeps_mutation_epoch_stable(
        self, tmp_path: Path
    ) -> None:
        db_path = tmp_path / "recorder.db"
        init_db(db_path)

        all_event_types = [
            "tab_switch", "test_open", "test_leave", "part_switch", "question_click",
            "transcript_block_click", "clip_open", "clip_recall", "dict_lookup",
            "practice_nav", "window_focus",
        ]
        ui_events = [
            {
                "event_type": ev, "entity_type": "test" if ev in ("test_open", "test_leave") else "ui",
                "entity_id": f"ent-{idx}", "duration_ms": 120 * (idx + 1), "meta_json": json.dumps({"idx": idx}),
            }
            for idx, ev in enumerate(all_event_types)
        ]
        audio_spans = [
            {"log_id": 1, "part_index": 1, "start_sec": 10.0, "end_sec": 10.0, "trigger": "seek"},
            {"log_id": 1, "part_index": 1, "start_sec": 10.0, "end_sec": 10.04, "trigger": "play_button"},
            {"log_id": 1, "part_index": 1, "start_sec": 12.0, "end_sec": 11.0, "trigger": "seek"},
            {"log_id": 1, "part_index": 1, "start_sec": 10.0, "end_sec": 10.5, "playback_rate": 1.0, "trigger": "block_click"},
            {"log_id": 1, "part_index": 1, "start_sec": 20.0, "end_sec": 24.5, "playback_rate": 1.25, "trigger": "replay"},
        ]
        resp = _obs("obs-record-batch", db_path, {
            "session_id": "sess-alpha", "flush_batch_size": 20, "flush_interval_sec": 8.0,
            "ui_events": ui_events, "audio_spans": audio_spans,
        })
        stats = resp["stats_after_flush"]
        assert resp["session_id"] == "sess-alpha"
        assert resp["accepted_audio_spans"] == 2
        assert resp["dropped_audio_spans"] == 3
        assert stats["buffered_count"] == 0
        assert stats["total_flushed_count"] == 13
        assert stats["dropped_short_audio_span_count"] == 3
        assert stats["is_timer_scheduled"] is False
        assert resp["mutation_epoch_before"] == resp["mutation_epoch_after"]

        with open_conn(db_path) as conn:
            assert [r[0] for r in conn.execute("SELECT event_type FROM obs_ui_events ORDER BY id ASC;")] == all_event_types
            assert conn.execute(
                "SELECT start_sec, end_sec, playback_rate, trigger FROM obs_audio_play_spans ORDER BY id ASC;"
            ).fetchall() == [(10.0, 10.5, 1.0, "block_click"), (20.0, 24.5, 1.25, "replay")]

    def test_auto_flushes_at_batch_threshold_and_via_coalesced_timer_with_zero_idle_timer_after(
        self, tmp_path: Path
    ) -> None:
        db_path = tmp_path / "auto_flush.db"
        init_db(db_path)

        threshold_resp = _obs("obs-record-batch", db_path, {
            "session_id": "sess-threshold", "flush_batch_size": 20, "flush_interval_sec": 8.0,
            "wait_ms_before_flush": 150, "skip_explicit_flush": True, "concurrent_readers": True,
            "ui_events": [{"event_type": "question_click", "entity_type": "question", "entity_id": f"q-{i}"} for i in range(20)],
        })
        ts = threshold_resp["stats_after_flush"]
        assert ts["buffered_count"] == 0
        assert ts["total_flushed_count"] == 20
        assert ts["flush_count"] >= 1
        assert ts["is_timer_scheduled"] is False
        assert threshold_resp["mutation_epoch_before"] == threshold_resp["mutation_epoch_after"]

        timer_resp = _obs("obs-record-batch", db_path, {
            "session_id": "sess-timer", "flush_batch_size": 20, "flush_interval_sec": 0.12,
            "wait_ms_before_flush": 350, "skip_explicit_flush": True,
            "ui_events": [{"event_type": "tab_switch", "entity_type": "tab", "entity_id": f"tab-{i}"} for i in range(3)],
        })
        tms = timer_resp["stats_after_flush"]
        assert tms["buffered_count"] == 0
        assert tms["total_flushed_count"] == 3
        assert tms["flush_count"] == 1
        assert tms["is_timer_scheduled"] is False

        with open_conn(db_path) as conn:
            assert conn.execute("SELECT COUNT(*) FROM obs_ui_events;").fetchone()[0] == 23


@pytest.mark.requires_macos
class TestCaptureQualityAuditor:
    def test_clean_full_listening_and_clean_single_section_reading_have_zero_anomalies(
        self, tmp_path: Path
    ) -> None:
        db_path = tmp_path / "audit_clean.db"
        init_db(db_path)

        materials = [
            {
                "part": p, "title": f"Part {p}",
                "content_blocks": [{"id": f"p{p}-b1", "text": "Transcript line", "start_sec": 0.0, "end_sec": 12.0}],
                "question_groups": [{"group_index": 1, "q_start": (p - 1) * 10 + 1, "q_end": p * 10, "question_type": "gap_fill"}],
                "audio_url": f"https://cdn.koolearn.com/p{p}.mp3", "audio_local_path": f"audio/p{p}.mp3",
            }
            for p in range(1, 5)
        ]
        listening_res = _audit_draft(db_path, {
            "mode": "objective", "skill": "listening", "total_questions": 40, "band_score": 8.0,
            "items": _obj_items(range(1, 41), lambda q: ((q - 1) // 10) + 1, prefix="Question ", rich=True),
            "materials": materials,
        })
        assert listening_res["anomalies"] == [] and listening_res["anomalies_json"] == "[]"
        assert listening_res["has_regression"] is False
        assert listening_res["metrics"]["is_full_test"] is True
        assert listening_res["metrics"]["expected_questions"] == 40
        assert listening_res["richness_score"] == 168

        passage3_res = _audit_draft(db_path, {
            "mode": "objective", "skill": "reading", "total_questions": 14,
            "items": _obj_items(range(27, 41), lambda _: 3, ans="TRUE", prefix="Passage 3 Q"),
            "materials": [{
                "part": 3,
                "title": "Passage 3",
                "content_blocks": [{"id": "b1", "label": "A", "text": "Paragraph A content"}],
                "question_groups": [],
            }],
        })
        assert "is_full_test" not in passage3_res["metrics"]
        assert passage3_res["metrics"].get("is_full_test", False) is False
        assert passage3_res["anomalies"] == []

    def test_detects_gaps_missing_fields_missing_media_and_richness_regression(
        self, tmp_path: Path
    ) -> None:
        db_path = tmp_path / "audit_anomalies.db"
        init_db(db_path)

        items = [
            {
                "q_num": q, "part": ((q - 1) // 10) + 1, "question_text": "", "user_answer": "a",
                "correct_answer": "" if q == 1 else "a", "is_correct": q != 1,
                "transcript_excerpt": "", "official_explanation": "",
            }
            for q in range(1, 41) if q not in (20, 40)
        ]
        res = _audit_draft(db_path, {
            "mode": "objective", "skill": "listening", "total_questions": 40, "items": items,
            "materials": [{"part": 1, "audio_url": "https://cdn.koolearn.com/p1.mp3", "audio_local_path": ""}],
            "richness_before": 250, "failed_media_downloads": 2,
        })
        codes = {a["code"] for a in res["anomalies"]}
        assert {
            "incomplete_question_count", "missing_correct_answer", "missing_question_text",
            "missing_listening_transcript", "missing_listening_audio", "uncached_listening_audio",
            "media_download_failed", "regression",
        }.issubset(codes)
        assert res["has_regression"] is True
        m = res["metrics"]
        assert m["missing_question_numbers"] == [20, 40]
        assert m["missing_correct_answer_count"] == 1
        assert m["missing_question_text_count"] == 38
        assert "missing_transcript_excerpt_count" not in m
        assert m["missing_official_explanation_count"] == 38

        task1_missing = _audit_draft(db_path, {
            "mode": "writing", "task_type": "task1", "prompt_text": "The chart below shows...",
            "essay_text": "Overall, the chart illustrates...", "word_count": 175, "richness_before": 300,
        })
        assert {"missing_task1_chart_image", "regression"}.issubset({a["code"] for a in task1_missing["anomalies"]})
        assert task1_missing["has_regression"] is True

        task2_clean = _audit_draft(db_path, {
            "mode": "writing", "task_type": "task2", "prompt_text": "Some people think...",
            "essay_text": "In contemporary society...", "word_count": 280,
        })
        assert task2_clean["anomalies"] == []

    def test_writing_revision_pre_media_cache_and_per_part_score_invariants(
        self, tmp_path: Path
    ) -> None:
        db_path = tmp_path / "audit_invariants.db"
        init_db(db_path)

        revised_t1 = _audit_draft(db_path, {
            "mode": "writing", "task_type": "task1", "prompt_text": "The bar chart shows...",
            "essay_text": "Revised tighter Task 1 essay...", "word_count": 245,
            "image_url": "https://cdn.koolearn.com/chart.png", "image_path": "images/chart.png", "richness_before": 350,
        })
        assert revised_t1["anomalies"] == [] and revised_t1["has_regression"] is False

        collapsed_t2 = _audit_draft(db_path, {
            "mode": "writing", "task_type": "task2", "prompt_text": "Some people think...",
            "essay_text": "Truncated snippet.", "word_count": 40, "richness_before": 300,
        })
        assert collapsed_t2["has_regression"] is True
        assert "regression" in {a["code"] for a in collapsed_t2["anomalies"]}

        pre_cache_t1 = _audit_draft(db_path, {
            "mode": "writing", "task_type": "task1", "prompt_text": "The line graph illustrates...",
            "essay_text": "Overall, temperatures rose...", "word_count": 180,
            "image_url": "https://cdn.koolearn.com/chart.png", "image_path": "", "check_local_media_cache": False,
        })
        assert pre_cache_t1["anomalies"] == []

        pre_cache_listening = _audit_draft(db_path, {
            "mode": "objective", "skill": "listening", "total_questions": 10,
            "items": _obj_items(range(1, 11), lambda _: 1, ans="a"),
            "materials": [{
                "part": 1,
                "content_blocks": [{"id": "b1", "text": "Hello"}],
                "audio_url": "https://cdn.koolearn.com/p1.mp3",
                "audio_local_path": "",
            }],
            "check_local_media_cache": False,
        })
        assert pre_cache_listening["anomalies"] == []

        reading_audit = _audit_draft(db_path, {
            "mode": "objective", "skill": "reading", "raw_score": 25, "total_questions": 39,
            "items": _obj_items(range(1, 40), lambda q: 1 if q <= 13 else (2 if q <= 26 else 3), ans="TRUE"),
            "materials": [{"part": 1, "content_blocks": [{"id": "p1-b1", "text": "Passage 1 body"}]}],
        })
        by_code = {a["code"]: a for a in reading_audit["anomalies"]}
        assert by_code["incomplete_question_count"]["severity"] == "warning"
        assert by_code["score_mismatch"]["severity"] == "error"
        assert by_code["missing_reading_passage"]["severity"] == "error"
        assert by_code["missing_reading_passage"]["details"]["parts"] == "2,3"

        listening_2part = _audit_draft(db_path, {
            "mode": "objective", "skill": "listening", "total_questions": 20,
            "items": _obj_items(range(1, 21), lambda q: 1 if q <= 10 else 2, ans="x"),
            "materials": [
                {
                    "part": 1,
                    "content_blocks": [{"id": "p1-b1", "text": "Part 1 script"}],
                    "audio_url": "https://cdn.koolearn.com/p1.mp3",
                    "audio_local_path": "audio/p1.mp3",
                },
                {"part": 2, "content_blocks": [], "audio_url": "https://cdn.koolearn.com/p2.mp3", "audio_local_path": "audio/p2.mp3"},
            ],
        })
        l_by_code = {a["code"]: a for a in listening_2part["anomalies"]}
        assert l_by_code["missing_listening_transcript"]["severity"] == "warning"
        assert l_by_code["missing_listening_transcript"]["details"]["parts"] == "2"


class TestRawCaptureRetention:
    @pytest.mark.requires_macos
    def test_prunes_only_old_clean_captures_and_preserves_failed_anomalous_regressed_and_latest_clean(
        self, tmp_path: Path
    ) -> None:
        db_path = tmp_path / "retention.db"
        init_db(db_path)

        large_payload = json.dumps({"dom": "x" * 2048})
        old_ts, recent_ts = "2020-01-01 10:00:00", "2099-01-01 10:00:00"
        seed_rows = [
            ("old_clean_1", "parsed", "2020-01-01 08:00:00"),
            ("old_clean_2", "parsed", "2020-01-02 08:00:00"),
            ("old_clean_3", "parsed", "2020-01-03 08:00:00"),
            ("recent_clean", "parsed", recent_ts),
            ("old_failed_status", "failed", old_ts),
            ("old_failed_protected", "failed", old_ts),
            ("old_pending_status", "pending", old_ts),
            ("old_pending_protected", "pending", old_ts),
            ("old_parse_error_run", "parsed", old_ts),
            ("old_anomalous_run", "parsed", old_ts),
            ("old_regressed_run", "parsed", old_ts),
        ]
        with open_conn(db_path) as conn:
            ids: dict[str, int] = {}
            for label, status, created_at in seed_rows:
                cur = conn.execute(
                    "INSERT INTO raw_captures (source_url, page_title, skill_hint, payload_json, status, "
                    "created_at) VALUES (?, ?, 'listening', ?, ?, ?);",
                    (f"https://ielts.koolearn.com/{label}", label, large_payload, status, created_at),
                )
                ids[label] = int(cur.lastrowid)
            conn.executemany(
                """
                INSERT INTO obs_capture_runs (run_id, session_id, ts, source_url, page_kind, outcome,
                    raw_capture_id, anomalies_json, richness_before, richness_after)
                VALUES (?, 's1', '2026-12-07T00:00:00.000Z', 'https://ielts.koolearn.com/x', 'listening', ?, ?, ?, ?, ?);
                """,
                [
                    ("run-clean-1", "saved", ids["old_clean_1"], "[]", 100, 120),
                    ("run-clean-2", "upgraded", ids["old_clean_2"], "[]", 120, 140),
                    ("run-failed-anomalous", "saved", ids["old_failed_protected"], '[{"code":"parse_failed"}]', None, 0),
                    ("run-pending-anomalous", "saved", ids["old_pending_protected"], '[{"code":"pending_stuck"}]', None, 0),
                    ("run-parse-err", "parse_error", ids["old_parse_error_run"], "[]", None, 0),
                    ("run-anomalous", "saved", ids["old_anomalous_run"], '[{"code":"missing_listening_audio"}]', None, 80),
                    ("run-regressed", "saved", ids["old_regressed_run"], "[]", 200, 90),
                ],
            )
            conn.commit()

        prune_args = ("--older-than-days", "14", "--keep-latest-clean", "2")
        first = _obs("obs-prune-raw-captures", db_path, None, *prune_args)
        assert first["pruned_count"] == 2
        assert first["kept_latest_clean_count"] == 2
        assert first["preserved_anomalous_count"] == 6
        assert first["reclaimed_bytes"] > 3000

        with open_conn(db_path) as conn:
            payloads = dict(conn.execute("SELECT id, payload_json FROM raw_captures;").fetchall())
            assert payloads[ids["old_clean_1"]] == '{"pruned":true}'
            assert payloads[ids["old_clean_2"]] == '{"pruned":true}'
            for key in (
                "old_clean_3", "recent_clean", "old_failed_status", "old_failed_protected",
                "old_pending_status", "old_pending_protected",
                "old_parse_error_run", "old_anomalous_run", "old_regressed_run",
            ):
                assert payloads[ids[key]] == large_payload, f"{key} was unexpectedly pruned!"

        second = _obs("obs-prune-raw-captures", db_path, None, *prune_args)
        assert (second["pruned_count"], second["reclaimed_bytes"]) == (0, 0)
        assert second["kept_latest_clean_count"] == 2
        assert second["preserved_anomalous_count"] == 6

        zero_days = _obs("obs-prune-raw-captures", db_path, None, "--older-than-days", "0", "--keep-latest-clean", "1")
        assert zero_days["pruned_count"] == 1
        assert zero_days["kept_latest_clean_count"] == 1
        assert zero_days["preserved_anomalous_count"] == 6
        assert zero_days["reclaimed_bytes"] > 1500

        ro_probe = f"""
import Foundation
import IELTSData

let db = try DatabaseManager(path: {json.dumps(str(db_path))}, readOnly: true)
var threwReadOnly = false
do {{
    _ = try db.pruneOldCleanRawCaptures(olderThanDays: 14, keepLatestClean: 20)
}} catch DatabaseError.readOnlyDatabase {{
    threwReadOnly = true
}}
precondition(threwReadOnly, "Expected DatabaseError.readOnlyDatabase on read-only no-op prune")
print("OK")
"""
        assert compile_and_run_swift(
            tmp_path, "raw_capture_prune_ro_probe", ro_probe, modules=("IELTSData",), run_timeout=25.0
        ).strip() == "OK"

    def test_prune_discovery_uses_covering_index_and_avoids_temp_btree_and_write_lock(
        self, tmp_path: Path
    ) -> None:
        db_path = tmp_path / "prune_plan_and_bench.db"
        init_db(db_path)

        tombstone = '{"pruned":true}'
        with open_conn(db_path) as conn:
            plan_queries: list[tuple[str, str, tuple[Any, ...], str]] = [
                (
                    "failed_count",
                    "SELECT COUNT(*) FROM raw_captures WHERE status = 'failed';",
                    (),
                    "COVERING INDEX idx_raw_captures_status_created",
                ),
                (
                    "pending_ids",
                    "SELECT id FROM raw_captures WHERE status = 'pending';",
                    (),
                    "COVERING INDEX idx_raw_captures_status_created",
                ),
                (
                    "parsed_meta_days",
                    "SELECT id, CASE WHEN datetime(created_at) < datetime('now', 'localtime', ?) THEN 1 ELSE 0 END "
                    "FROM raw_captures WHERE status = 'parsed' AND payload_json != '{\"pruned\":true}' "
                    "ORDER BY created_at DESC, id DESC;",
                    ("-14 days",),
                    "idx_raw_captures_parsed_unpruned",
                ),
                (
                    "parsed_meta_zero_days",
                    "SELECT id, 1 FROM raw_captures WHERE status = 'parsed' AND payload_json != '{\"pruned\":true}' "
                    "ORDER BY created_at DESC, id DESC;",
                    (),
                    "idx_raw_captures_parsed_unpruned",
                ),
                (
                    "batch_inspect_pk",
                    "SELECT id, LENGTH(CAST(payload_json AS BLOB)) FROM raw_captures "
                    "WHERE id IN (?, ?, ?) AND status = 'parsed' AND payload_json != ?;",
                    (1, 2, 3, tombstone),
                    "INTEGER PRIMARY KEY",
                ),
            ]
            for label, sql, params, expected_token in plan_queries:
                details = " | ".join(str(row[3]) for row in conn.execute("EXPLAIN QUERY PLAN " + sql, params).fetchall())
                assert expected_token in details, f"{label} plan missing '{expected_token}': {details}"
                assert "TEMP B-TREE" not in details, f"{label} unexpectedly used temp B-tree: {details}"

        obs_swift = (APP_SOURCES / "Data" / "DatabaseManager+Observability.swift").read_text(encoding="utf-8")
        fn_start = obs_swift.index("public func pruneOldCleanRawCaptures(")
        fn_end = obs_swift.index("public func pruneObservabilityTables(", fn_start)
        fn_body = obs_swift[fn_start:fn_end]
        assert "if isReadOnly { throw DatabaseError.readOnlyDatabase }" in fn_body
        assert fn_body.index("if isReadOnly") < fn_body.index("performReadTx")
        assert fn_body.index("performReadTx") < fn_body.index("performRawCaptureRetentionWrite")
        assert "WHERE status = 'parsed' AND payload_json != '\\(tombstone)'" in fn_body
        assert "ORDER BY created_at DESC, id DESC" in fn_body
        assert "discovery.toPrune.isEmpty" in fn_body
        assert "let inspectSQL" not in fn_body
        assert "stride(from: 0, to: eligibleIds.count, by: 500)" in fn_body
        assert "WHERE id IN (\\(ph)) AND status = 'parsed' AND payload_json != ?" in fn_body
        assert "WHERE id = ? AND status = 'parsed' AND payload_json != ?" in fn_body

        # Steady-state benchmark & concurrent writer probe (600 rows, ~37 MiB total, 0 eligible to prune)
        large_blob = json.dumps({"dom": "x" * 65_000})
        rows: list[tuple[str, str, str, str, str, str]] = []
        for i in range(20):
            rows.append((f"https://ielts.koolearn.com/r/{i}", f"recent_{i}", "listening", large_blob, "parsed", f"2099-01-01 10:00:{i:02d}"))
        for i in range(580):
            rows.append((f"https://ielts.koolearn.com/f/{i}", f"failed_{i}", "listening", large_blob, "failed", f"2020-01-01 10:{i // 60:02d}:{i % 60:02d}"))
        with open_conn(db_path) as conn:
            conn.executemany(
                "INSERT INTO raw_captures (source_url, page_title, skill_hint, payload_json, status, created_at) "
                "VALUES (?, ?, ?, ?, ?, ?);",
                rows,
            )
            conn.commit()

        legacy_sql = (
            "SELECT id, status, LENGTH(CAST(payload_json AS BLOB)), "
            "CASE WHEN payload_json = ? THEN 1 ELSE 0 END, "
            "CASE WHEN datetime(created_at) < datetime('now', 'localtime', ?) THEN 1 ELSE 0 END "
            "FROM raw_captures ORDER BY created_at DESC, id DESC;"
        )
        indexed_failed_sql = "SELECT COUNT(*) FROM raw_captures WHERE status = 'failed';"
        indexed_parsed_sql = (
            "SELECT id, CASE WHEN datetime(created_at) < datetime('now', 'localtime', ?) THEN 1 ELSE 0 END "
            "FROM raw_captures WHERE status = 'parsed' AND payload_json != '{\"pruned\":true}' "
            "ORDER BY created_at DESC, id DESC;"
        )

        reader = sqlite3.connect(db_path, isolation_level=None)
        writer = sqlite3.connect(db_path, isolation_level=None)
        writer.execute("PRAGMA busy_timeout = 0;")
        try:
            # Verify legacy BEGIN IMMEDIATE blocks concurrent writer, whereas BEGIN DEFERRED does not
            reader.execute("BEGIN IMMEDIATE;")
            with pytest.raises(sqlite3.OperationalError, match="locked"):
                writer.execute("BEGIN IMMEDIATE;")
            reader.execute("ROLLBACK;")

            reader.execute("BEGIN DEFERRED;")
            assert reader.execute(indexed_failed_sql).fetchone()[0] == 580
            writer.execute("BEGIN IMMEDIATE;")
            writer.execute("ROLLBACK;")
            reader.execute("ROLLBACK;")

            legacy_samples_ms: list[float] = []
            indexed_samples_ms: list[float] = []
            for _ in range(5):
                t0 = time.perf_counter()
                reader.execute("BEGIN IMMEDIATE;")
                _ = reader.execute(legacy_sql, (tombstone, "-14 days")).fetchall()
                reader.execute("COMMIT;")
                legacy_samples_ms.append((time.perf_counter() - t0) * 1000.0)

                t1 = time.perf_counter()
                reader.execute("BEGIN DEFERRED;")
                failed_cnt = reader.execute(indexed_failed_sql).fetchone()[0]
                parsed_rows = reader.execute(indexed_parsed_sql, ("-14 days",)).fetchall()
                reader.execute("COMMIT;")
                indexed_samples_ms.append((time.perf_counter() - t1) * 1000.0)
                assert failed_cnt == 580 and len(parsed_rows) == 20

            legacy_med = statistics.median(legacy_samples_ms)
            indexed_med = statistics.median(indexed_samples_ms)
            assert indexed_med < legacy_med, (
                f"Expected indexed discovery ({indexed_med:.2f} ms) to beat legacy full scan ({legacy_med:.2f} ms)"
            )

            # Steady-state scaling regression with 10,000 historical tombstoned rows
            tombstone_rows = [
                (
                    f"https://ielts.koolearn.com/t/{i}",
                    f"tombstone_{i}",
                    "listening",
                    tombstone,
                    "parsed",
                    f"2021-01-{(i % 28) + 1:02d} {(i // 3600) % 24:02d}:{(i // 60) % 60:02d}:{i % 60:02d}",
                )
                for i in range(10_000)
            ]
            writer.execute("BEGIN IMMEDIATE;")
            writer.executemany(
                "INSERT INTO raw_captures (source_url, page_title, skill_hint, payload_json, status, created_at) "
                "VALUES (?, ?, ?, ?, ?, ?);",
                tombstone_rows,
            )
            writer.execute("COMMIT;")

            unfiltered_parsed_sql = (
                "SELECT id, CASE WHEN datetime(created_at) < datetime('now', 'localtime', ?) THEN 1 ELSE 0 END "
                "FROM raw_captures WHERE status = 'parsed' ORDER BY created_at DESC, id DESC;"
            )
            legacy_inspect_sql = (
                "SELECT LENGTH(CAST(payload_json AS BLOB)) FROM raw_captures "
                "WHERE id = ? AND status = 'parsed' AND payload_json != ?;"
            )

            n1_samples_ms: list[float] = []
            partial_samples_ms: list[float] = []
            n1_query_count = 0
            partial_query_count = 0
            for _ in range(3):
                t0 = time.perf_counter()
                reader.execute("BEGIN DEFERRED;")
                all_parsed = reader.execute(unfiltered_parsed_sql, ("-14 days",)).fetchall()
                q_count = 1
                old_candidates = [row[0] for row in all_parsed[20:] if row[1]]
                n1_to_prune = []
                for rid in old_candidates:
                    q_count += 1
                    if reader.execute(legacy_inspect_sql, (rid, tombstone)).fetchone() is not None:
                        n1_to_prune.append(rid)
                reader.execute("COMMIT;")
                n1_samples_ms.append((time.perf_counter() - t0) * 1000.0)
                n1_query_count = q_count
                assert n1_to_prune == []

                t1 = time.perf_counter()
                reader.execute("BEGIN DEFERRED;")
                unpruned_parsed = reader.execute(indexed_parsed_sql, ("-14 days",)).fetchall()
                p_count = 1
                partial_to_prune = [row[0] for row in unpruned_parsed[20:] if row[1]]
                reader.execute("COMMIT;")
                partial_samples_ms.append((time.perf_counter() - t1) * 1000.0)
                partial_query_count = p_count
                assert len(unpruned_parsed) == 20 and partial_to_prune == []

            assert n1_query_count == 10_001
            assert partial_query_count == 1
            n1_med = statistics.median(n1_samples_ms)
            partial_med = statistics.median(partial_samples_ms)
            assert partial_med < n1_med, (
                f"Expected partial-index discovery ({partial_med:.2f} ms) to beat N+1 tombstone scan ({n1_med:.2f} ms)"
            )
        finally:
            reader.close()
            writer.close()


@pytest.mark.requires_macos
class TestReadOnlyCLICommands:
    def test_obs_audit_obs_summary_with_transcript_heat_and_obs_perf_with_live_sample(
        self, tmp_path: Path
    ) -> None:
        db_path = tmp_path / "cli_reports.db"
        init_db(db_path)

        with open_conn(db_path) as conn:
            log_id = int(
                conn.execute(
                    "INSERT INTO practice_logs (practiced_date, skill, test_name, raw_score, band_score) "
                    "VALUES ('2026-12-07', 'listening', 'Cambridge 19 Test 1', 30, 7.0);"
                ).lastrowid
            )
            blocks = [
                {"id": "b1", "label": "00:00", "text": "Good morning, welcome to the library.", "start_sec": 0.0, "end_sec": 10.0},
                {"id": "b2", "label": "00:10", "text": "The exhibition opens on Tuesday at 9am.", "start_sec": 10.0, "end_sec": 22.0},
                {"id": "b3", "label": "00:22", "text": "Please register at the main desk.", "start_sec": 22.0, "end_sec": 35.0},
            ]
            conn.execute(
                "INSERT INTO practice_materials (log_id, part, title, content_blocks_json) VALUES (?, 1, 'Part 1', ?);",
                (log_id, json.dumps(blocks)),
            )
            conn.commit()

        _obs("obs-record-batch", db_path, {
            "session_id": "sess-report-1",
            "ui_events": [
                {"ts": "2026-12-07T10:00:00.000Z", "event_type": "test_open", "entity_type": "practice_log", "entity_id": f"log:{log_id}"},
                {
                    "ts": "2026-12-07T10:01:00.000Z", "event_type": "test_leave", "entity_type": "practice_log",
                    "entity_id": f"log:{log_id}", "duration_ms": 60000
                },
                {"ts": "2026-12-07T10:02:00.000Z", "event_type": "question_click", "entity_type": "question", "entity_id": "q:14"},
                {"ts": "2026-12-07T10:03:00.000Z", "event_type": "question_click", "entity_type": "question", "entity_id": "q:14"},
                {"ts": "2026-12-07T10:04:00.000Z", "event_type": "clip_recall", "entity_type": "clip", "entity_id": "clip:7"},
            ],
            "audio_spans": [
                {
                    "ts": "2026-12-07T10:00:10.000Z", "log_id": log_id, "part_index": 1, "start_sec": 8.0, "end_sec": 15.0,
                    "playback_rate": 1.0, "trigger": "play_button"
                },
                {
                    "ts": "2026-12-07T10:00:20.000Z", "log_id": log_id, "part_index": 1, "start_sec": 11.0, "end_sec": 18.0,
                    "playback_rate": 0.75, "trigger": "replay"
                },
                {
                    "ts": "2026-12-07T10:00:30.000Z", "log_id": log_id, "part_index": 1, "start_sec": 12.0, "end_sec": 20.0,
                    "playback_rate": 1.0, "trigger": "block_click"
                },
            ],
            "capture_runs": [
                {"run_id": "run-ok", "ts": "2026-12-07T10:00:00.000Z", "source_url": "https://ielts.koolearn.com/ok",
                 "page_kind": "listening", "capture_fingerprint": "fp-ok", "outcome": "saved",
                 "parse_ms": 12.0, "media_ms": 40.0, "db_ms": 3.0, "anomalies_json": "[]", "richness_before": 100, "richness_after": 168},
                {"run_id": "run-parse-err", "ts": "2026-12-07T10:01:00.000Z", "source_url": "https://ielts.koolearn.com/err",
                 "page_kind": "reading", "outcome": "parse_error", "parse_ms": 5.0,
                 "error_code": "json_decode_failed", "error_detail": "unexpected EOF"},
                {"run_id": "run-regressed", "ts": "2026-12-07T10:02:00.000Z", "source_url": "https://ielts.koolearn.com/reg",
                 "page_kind": "writing_task1", "capture_fingerprint": "fp-w1", "outcome": "upgraded",
                 "anomalies_json": '[{"code":"regression","severity":"error","message":"drop"}]',
                 "richness_before": 220, "richness_after": 150},
            ],
            "perf_samples": [
                {"ts": "2026-12-07T10:00:00.000Z", "sample_kind": "launch", "metric_name": "tti_ms", "value": 120.0, "unit": "ms"},
                {"ts": "2026-12-07T10:01:00.000Z", "sample_kind": "launch", "metric_name": "tti_ms", "value": 180.0, "unit": "ms"},
                {"ts": "2026-12-07T10:02:00.000Z", "sample_kind": "launch", "metric_name": "tti_ms", "value": 150.0, "unit": "ms"},
                {
                    "ts": "2026-12-07T10:02:00.000Z", "sample_kind": "memory", "metric_name": "phys_footprint_bytes",
                    "value": 64_000_000.0, "unit": "bytes"
                },
            ],
        })

        audit = _obs("obs-audit", db_path)
        assert audit["total_runs_scanned"] == 3
        assert audit["issue_count"] == 2
        assert audit["parse_error_count"] == 1
        assert audit["anomalous_count"] == 1
        assert audit["regression_count"] == 1
        assert {item["run_id"] for item in audit["issues"]} == {"run-parse-err", "run-regressed"}

        summary = _obs("obs-summary", db_path)
        ui = summary["ui_events"]
        assert (ui["total_events"], ui["session_count"]) == (5, 1)
        assert ui["top_tests"][0]["entity_id"] == f"log:{log_id}"
        assert ui["top_tests"][0]["count"] == 1
        assert ui["top_tests"][0]["total_duration_ms"] == 60000
        assert (ui["top_questions"][0]["entity_id"], ui["top_questions"][0]["count"]) == ("q:14", 2)
        assert ui["top_clips"][0]["entity_id"] == "clip:7"

        spans = summary["audio_play_spans"]
        assert spans["total_spans"] == 3 and len(spans["per_log_part"]) == 1
        assert spans["total_played_sec"] == pytest.approx(22.0, abs=1e-3)
        heat = spans["transcript_block_heat"]
        assert len(heat) == 2
        assert (heat[0]["block_id"], heat[0]["hit_count"]) == ("b2", 3)
        assert heat[0]["total_overlap_sec"] == pytest.approx(20.0, abs=1e-3)
        assert (heat[1]["block_id"], heat[1]["hit_count"]) == ("b1", 1)
        assert heat[1]["total_overlap_sec"] == pytest.approx(2.0, abs=1e-3)

        cr = summary["capture_runs"]
        assert cr["total_runs"] == 3
        assert cr["success_count"] == 2
        assert cr["failure_count"] == 1
        assert cr["effective_success_rate"] == pytest.approx(2 / 3, abs=1e-4)

        perf = _obs("obs-perf", db_path, None, "--live-sample")
        assert perf["total_samples"] == 4 and len(perf["by_category"]["launch"]) == 1
        tti = perf["by_category"]["launch"][0]
        assert tti["metric_name"] == "tti_ms"
        assert tti["count"] == 3
        assert tti["min"] == 120.0
        assert tti["max"] == 180.0
        assert tti["avg"] == 150.0
        assert tti["p50"] == 150.0
        assert tti["latest"] == 150.0
        live = perf["live_sample"]
        assert live is not None and live["checkpoint"] == "cli_live_sample"
        assert live["phys_footprint_bytes"] > 0
        assert live["peak_footprint_bytes"] >= live["phys_footprint_bytes"]
        assert live["thread_count"] >= 1 and live["thermal_state"] in (0, 1, 2, 3)
        assert live["thermal_state_label"] in ("nominal", "fair", "serious", "critical")
        assert live["user_time_ms"] >= 0.0 and live["system_time_ms"] >= 0.0

        perf_mem = _obs("obs-perf", db_path, None, "--kind", "memory")
        assert list(perf_mem["by_category"].keys()) == ["memory"] and perf_mem["live_sample"] is None

        audit_since = _obs("obs-audit", db_path, None, "--since", "2026-12-07T10:01:30.000Z")
        assert audit_since["total_runs_scanned"] == 1
        assert audit_since["issues"][0]["run_id"] == "run-regressed"

        gap_res = _audit_draft(db_path, {
            "mode": "objective", "skill": "reading", "total_questions": 3,
            "items": [
                {"q_num": 14, "part": 2, "question_text": "Q14", "user_answer": "A", "correct_answer": "A", "is_correct": True},
                {"q_num": 14, "part": 2, "question_text": "Q14 dup", "user_answer": "A", "correct_answer": "A", "is_correct": True},
                {"q_num": 17, "part": 2, "question_text": "Q17", "user_answer": "B", "correct_answer": "B", "is_correct": True},
            ],
            "materials": [{
                "part": 2,
                "question_groups": [{"group_index": 1, "q_start": 14, "q_end": 17, "question_type": "map_labeling"}],
            }],
        })
        assert {"duplicate_question_numbers", "question_number_gap", "missing_diagram_image"}.issubset(
            {a["code"] for a in gap_res["anomalies"]}
        )
        assert gap_res["metrics"]["missing_question_numbers"] == [15, 16]
        assert gap_res["metrics"]["duplicate_question_numbers"] == [14]

        snap_res = _audit_draft(db_path, {
            "mode": "snapshot", "source_url": "https://ielts.koolearn.com/fallback",
            "skill_hint": "listening", "richness_before": 120,
        })
        assert {a["code"] for a in snap_res["anomalies"]} == {"snapshot_fallback", "regression"}
        assert snap_res["has_regression"] is True and snap_res["richness_score"] == 0

    def test_user_dismissed_outcome_and_capture_sheet_breadcrumbs_in_obs_audit_and_summary(
        self, tmp_path: Path
    ) -> None:
        db_path = tmp_path / "user_dismissed_obs.db"
        init_db(db_path)

        _obs("obs-record-batch", db_path, {
            "session_id": "sess-dismiss-audit",
            "ui_events": [
                {
                    "ts": "2026-12-08T03:04:19.100Z", "event_type": "capture_sheet_open",
                    "entity_type": "capture", "entity_id": "koolearn:reading:result:4221",
                    "meta_json": json.dumps({"mode": "auto", "page_kind": "reading", "queue_depth": "0",
                                             "run_id": "run-p2-dismissed", "trigger_source": "network:objective_result"}),
                },
                {
                    "ts": "2026-12-08T03:04:20.000Z", "event_type": "capture_queued",
                    "entity_type": "capture", "entity_id": "koolearn:reading:result:4222",
                    "meta_json": json.dumps({"page_kind": "reading", "queue_depth": "1",
                                             "queue_reason": "sheet_presenting", "run_id": "run-p3-queued",
                                             "trigger_source": "host_route_sync"}),
                },
            ],
            "capture_runs": [
                {"run_id": "run-p1-saved", "ts": "2026-12-08T03:00:00.000Z",
                 "source_url": "https://liuxue.koolearn.com/ielts/read/result/?id=4220", "page_kind": "reading",
                 "capture_fingerprint": "koolearn:reading:result:4220", "outcome": "saved",
                 "parse_ms": 8.0, "db_ms": 2.0, "anomalies_json": "[]", "richness_after": 110},
                {"run_id": "run-p2-dismissed", "ts": "2026-12-08T03:04:25.000Z",
                 "source_url": "https://liuxue.koolearn.com/ielts/read/result/?id=4221", "page_kind": "reading",
                 "capture_fingerprint": "koolearn:reading:result:4221", "outcome": "user_dismissed",
                 "parse_ms": 6.5, "payload_bytes": 4096, "anomalies_json": "[]",
                 "meta_json": json.dumps({"capture_mode": "auto", "dismiss_trigger": "cancel_button"})},
                {"run_id": "run-p3-dismissed-esc", "ts": "2026-12-08T03:40:15.000Z",
                 "source_url": "https://liuxue.koolearn.com/ielts/read/result/?id=4222", "page_kind": "reading",
                 "capture_fingerprint": "koolearn:reading:result:4222", "outcome": "user_dismissed",
                 "parse_ms": 7.0, "payload_bytes": 4200, "anomalies_json": "[]",
                 "meta_json": json.dumps({"capture_mode": "auto", "dismiss_trigger": "sheet_dismiss"})},
                {"run_id": "run-real-parse-err", "ts": "2026-12-08T03:50:00.000Z",
                 "source_url": "https://liuxue.koolearn.com/ielts/read/result/?id=9999", "page_kind": "reading",
                 "outcome": "parse_error", "parse_ms": 1.0,
                 "error_code": "invalid_json", "error_detail": "unexpected token"},
            ],
        })

        audit = _obs("obs-audit", db_path)
        assert audit["total_runs_scanned"] == 4
        assert audit["outcome_counts"] == {"saved": 1, "user_dismissed": 2, "parse_error": 1} or (
            audit["outcome_counts"]["saved"] == 1
            and audit["outcome_counts"]["user_dismissed"] == 2
            and audit["outcome_counts"]["parse_error"] == 1
        )
        assert audit["parse_error_count"] == 1
        assert audit["media_failed_count"] == 0
        assert audit["incomplete_count"] == 0
        assert audit["anomalous_count"] == 0
        assert audit["regression_count"] == 0
        assert audit["issue_count"] == 1
        assert [item["run_id"] for item in audit["issues"]] == ["run-real-parse-err"]

        summary = _obs("obs-summary", db_path)
        ui = summary["ui_events"]
        assert ui["total_events"] == 2
        assert (ui["by_event_type"]["capture_sheet_open"], ui["by_event_type"]["capture_queued"]) == (1, 1)
        assert ui["top_tests"] == []
        assert ui["top_questions"] == []
        assert ui["top_clips"] == []

        cap = summary["capture_runs"]
        assert cap["total_runs"] == 4
        assert cap["success_count"] == 1
        assert cap["failure_count"] == 1
        assert cap["by_outcome"]["user_dismissed"] == 2
        assert cap["effective_success_rate"] == pytest.approx(0.5, abs=1e-4)


@pytest.mark.requires_macos
class TestDatabaseChangeTokenIdentity:
    def test_change_token_invariant_under_obs_writes_and_sensitive_to_business_and_external_writes(
        self, tmp_path: Path
    ) -> None:
        db_path = tmp_path / "change_token.db"
        init_db(db_path, timeout=15.0)

        swift_code = f"""
import Foundation
import IELTSData
import SQLite3

let dbPath = {json.dumps(str(db_path))}
let db = try DatabaseManager(path: dbPath)
let t0 = db.databaseChangeToken()
precondition(t0.hasPrefix("me:") && t0.contains("|ext:") && !t0.contains("fallback"), "Unexpected initial token: \\(t0)")

let batch = ObsBatch(
    uiEvents: [
        ObsUIEventDraft(
            sessionId: "sess-token", ts: "2026-12-10T01:00:00.000Z",
            rawEventType: ObsUIEventType.tabSwitch.rawValue, entityType: "tab", entityId: "review", durationMs: 1200
        )
    ],
    perfSamples: [
        ObsPerfSampleDraft(
            sessionId: "sess-token", ts: "2026-12-10T01:00:01.000Z",
            sampleKind: .memory, metricName: "phys_footprint_bytes", value: 42_000_000.0, unit: "bytes"
        )
    ]
)
_ = try db.insertObservabilityBatch(batch)
let tAfterObs = db.databaseChangeToken()
precondition(tAfterObs == t0, "insertObservabilityBatch mutated changeToken: \\(t0) -> \\(tAfterObs)")

_ = try db.saveRawSnapshot(
    RawSnapshotDraft(
        sourceUrl: "https://liuxue.koolearn.com/ielts/listen/result/?id=9901",
        pageTitle: "Diagnostic Failed Snapshot",
        skillHint: "listening",
        payloadJson: #"{{"ok":false}}"#,
        status: .failed
    )
)
let tAfterFailedSnap = db.databaseChangeToken()
precondition(tAfterFailedSnap == t0, "saveRawSnapshot(.failed) mutated changeToken: \\(t0) -> \\(tAfterFailedSnap)")

_ = try db.saveRawSnapshot(
    RawSnapshotDraft(
        sourceUrl: "https://liuxue.koolearn.com/ielts/listen/result/?id=9902",
        pageTitle: "Diagnostic Parsed Snapshot",
        skillHint: "listening",
        payloadJson: #"{{"ok":true}}"#,
        status: .parsed
    )
)
let tAfterParsedSnap = db.databaseChangeToken()
precondition(tAfterParsedSnap == t0, "saveRawSnapshot(.parsed) mutated changeToken: \\(t0) -> \\(tAfterParsedSnap)")

_ = try db.checkpointWALPassive()
let tAfterCheckpoint = db.databaseChangeToken()
precondition(tAfterCheckpoint == t0, "checkpointWALPassive mutated changeToken: \\(t0) -> \\(tAfterCheckpoint)")

try db.updateSetting(key: "token_biz_probe", value: "v1")
let tAfterBiz = db.databaseChangeToken()
precondition(tAfterBiz != t0, "Same-process business write failed to advance changeToken: \\(t0) == \\(tAfterBiz)")
precondition(!DatabaseManager.hasExternalChange(from: t0, to: tAfterBiz), "Same-process write misclassified as external")

var extHandle: OpaquePointer?
precondition(sqlite3_open_v2(dbPath, &extHandle, SQLITE_OPEN_READWRITE, nil) == SQLITE_OK && extHandle != nil)
let extSQL = "PRAGMA busy_timeout=5000; INSERT INTO settings (key, value) VALUES ('token_ext_probe', 'ext1');"
precondition(sqlite3_exec(extHandle!, extSQL, nil, nil, nil) == SQLITE_OK)
sqlite3_close_v2(extHandle!)

let tAfterExt = db.databaseChangeToken()
precondition(tAfterExt != tAfterBiz, "External process write failed to advance changeToken: \\(tAfterBiz) == \\(tAfterExt)")
precondition(DatabaseManager.hasExternalChange(from: tAfterBiz, to: tAfterExt), "External write not detected by hasExternalChange")

print("OK")
"""
        stdout = compile_and_run_swift(
            tmp_path,
            "change_token_identity_probe",
            swift_code,
            modules=("IELTSData",),
            run_timeout=25.0,
        )
        assert stdout.strip() == "OK"


@pytest.mark.requires_macos
class TestTrueReadOnlyCLIContract:
    def test_all_read_only_subcommands_succeed_on_chmod_555_dir_444_wal_db_with_zero_mutation(
        self, tmp_path: Path
    ) -> None:
        ro_dir = tmp_path / "readonly wal #1"
        ro_dir.mkdir()
        db_path = ro_dir / "sealed.db"
        init_db(db_path, timeout=15.0)

        with open_conn(db_path) as conn:
            conn.execute("PRAGMA journal_mode = WAL;")
            raw_id = int(
                conn.execute(
                    "INSERT INTO raw_captures (source_url, page_title, skill_hint, payload_json, status) "
                    "VALUES ('https://liuxue.koolearn.com/ielts/read/result/?id=101', 'Read 101', 'reading', "
                    "'{\"sample\":true}', 'failed');"
                ).lastrowid
            )
            conn.execute(
                "INSERT INTO obs_sessions (session_id, started_at, ended_at, app_version, build_version, git_sha, "
                "os_version, schema_version) "
                "VALUES ('sess-ro-1', '2026-12-10T01:00:00.000Z', '2026-12-10T01:05:00.000Z', '1.0', '31', 'abc123', "
                "'macOS', '11.0');"
            )
            conn.execute(
                "INSERT INTO obs_ui_events (session_id, ts, event_type, entity_type, entity_id, duration_ms, meta_json) "
                "VALUES ('sess-ro-1', '2026-12-10T01:01:00.000Z', 'tab_switch', 'tab', 'review', 500, '{\"to\":\"review\"}');"
            )
            conn.execute(
                "INSERT INTO obs_capture_runs (run_id, session_id, ts, source_url, page_kind, outcome, raw_capture_id, "
                "parse_ms, attempt_group_id, parse_source) "
                "VALUES ('run-ro-1', 'sess-ro-1', '2026-12-10T01:02:00.000Z', 'https://liuxue.koolearn.com/r/101', "
                "'reading', 'saved', ?, 11.5, 'ag_ro_1', 'api_split');",
                (raw_id,),
            )
            conn.execute(
                "INSERT INTO obs_perf_samples (session_id, ts, sample_kind, metric_name, value, unit) "
                "VALUES ('sess-ro-1', '2026-12-10T01:03:00.000Z', 'launch', 'tti_ms', 142.0, 'ms');"
            )
            clip_id = int(
                conn.execute(
                    "INSERT INTO study_clips (selected_text, context_sentence, highlight_start, highlight_end, skill, source_test) "
                    "VALUES ('resilient', 'A resilient system handles faults cleanly.', 2, 11, 'reading', 'C18 Test 1');"
                ).lastrowid
            )
            conn.commit()
            conn.execute("PRAGMA wal_checkpoint(TRUNCATE);")
            conn.commit()

        for sidecar in (Path(str(db_path) + "-wal"), Path(str(db_path) + "-shm")):
            if sidecar.exists():
                sidecar.unlink()

        sha_before = hashlib.sha256(db_path.read_bytes()).hexdigest()
        entries_before = sorted(p.name for p in ro_dir.iterdir())

        db_path.chmod(0o444)
        ro_dir.chmod(0o555)
        try:
            commands: list[tuple[list[str], str]] = [
                (["obs-audit", "--db", str(db_path)], ""),
                (["obs-summary", "--db", str(db_path)], ""),
                (["obs-perf", "--db", str(db_path)], ""),
                (["obs-slo", "--db", str(db_path)], ""),
                (["obs-trace", "--db", str(db_path), "--trace-id", "tr_ro_probe"], ""),
                (["db-health", "--db", str(db_path)], ""),
                (["db-stats", "--db", str(db_path)], ""),
                (["obs-events", "--db", str(db_path)], ""),
                (["obs-runs", "--db", str(db_path)], ""),
                (["obs-sessions", "--db", str(db_path)], ""),
                (["obs-raw-capture", "--db", str(db_path), "--id", str(raw_id)], ""),
                (["review-drills-inspect", "--db", str(db_path)], ""),
                (["agy-lint", "--db", str(db_path)], ""),
                (["clip-list", "--db", str(db_path)], ""),
                (["clip-sprint-queue", "--db", str(db_path)], ""),
                (["clip-resolve-mode", "--db", str(db_path)], json.dumps({"id": clip_id})),
                (["dashboard-diagnostics", "--db", str(db_path)], ""),
                (["dashboard-snapshot", "--db", str(db_path)], ""),
                (["practice-logs", "--db", str(db_path)], ""),
                (["capture-fingerprint-exists", "--db", str(db_path)], json.dumps({"fingerprint": "koolearn:missing:1"})),
                (["capture-richness", "--db", str(db_path)], json.dumps({"fingerprint": "koolearn:missing:1"})),
                (["backfill-candidates", "--db", str(db_path)], ""),
                (["writing-review-inspect", "--db", str(db_path)], ""),
                (["speaking-review-inspect", "--db", str(db_path)], ""),
                (["review-switcher-inspect", "--db", str(db_path), "--segment", "reading"], ""),
            ]
            results: dict[str, Any] = {}
            for cmd, raw_stdin in commands:
                out = run_cli_json(cmd, raw_input=raw_stdin, db_path=db_path)
                results[cmd[0]] = out

            assert results["obs-audit"]["total_runs_scanned"] == 1
            assert results["obs-summary"]["ui_events"]["total_events"] == 1
            assert results["obs-perf"]["total_samples"] == 1
            assert results["obs-slo"]["overall_status"] in ("healthy", "warning", "critical", "no_data")
            assert results["obs-trace"]["trace_id"] == "tr_ro_probe" and results["obs-trace"]["entry_count"] == 0
            assert results["db-health"]["is_read_only"] is True
            assert results["db-health"]["quick_check_ok"] is True
            assert results["db-stats"]["backfill_count"] == 0
            assert results["obs-events"]["count"] == 1
            assert results["obs-runs"]["count"] == 1
            assert results["obs-sessions"]["count"] == 1
            assert results["obs-raw-capture"]["id"] == raw_id
            assert results["obs-raw-capture"]["related_run_ids"] == ["run-ro-1"]
            assert results["review-drills-inspect"]["total_count"] == 0
            assert results["agy-lint"]["ok"] is True
            assert results["clip-list"]["total_count"] == 1
            assert results["clip-resolve-mode"]["mode"] in ("context_cloze", "recall_card", "sentence_context", "flashcard", "cloze", "recall")
            assert results["practice-logs"]["logs"] == []
            assert results["capture-fingerprint-exists"]["exists"] is False
            assert results["capture-richness"]["richness"] is None
            assert results["backfill-candidates"]["count"] == 0
            assert results["writing-review-inspect"]["count"] == 0
            assert results["speaking-review-inspect"]["count"] == 0
            assert results["review-switcher-inspect"]["segment"] == "reading"

            assert sorted(p.name for p in ro_dir.iterdir()) == entries_before, "Read-only CLI created sidecar/new files!"
            assert hashlib.sha256(db_path.read_bytes()).hexdigest() == sha_before, "Read-only CLI modified DB bytes!"
        finally:
            ro_dir.chmod(stat.S_IRWXU | stat.S_IRGRP | stat.S_IXGRP | stat.S_IROTH | stat.S_IXOTH)
            db_path.chmod(stat.S_IRUSR | stat.S_IWUSR | stat.S_IRGRP | stat.S_IROTH)

        missing_db = tmp_path / "never_create_me.db"
        for cmd, raw_stdin in (
            (["obs-audit", "--db", str(missing_db)], ""),
            (["obs-summary", "--db", str(missing_db)], ""),
            (["obs-perf", "--db", str(missing_db)], ""),
            (["obs-slo", "--db", str(missing_db)], ""),
            (["obs-trace", "--db", str(missing_db), "--trace-id", "tr_missing"], ""),
            (["db-health", "--db", str(missing_db)], ""),
            (["db-stats", "--db", str(missing_db)], ""),
            (["obs-events", "--db", str(missing_db)], ""),
            (["obs-runs", "--db", str(missing_db)], ""),
            (["obs-sessions", "--db", str(missing_db)], ""),
            (["obs-raw-capture", "--db", str(missing_db), "--id", "1"], ""),
            (["review-drills-inspect", "--db", str(missing_db)], ""),
            (["agy-lint", "--db", str(missing_db)], ""),
            (["clip-list", "--db", str(missing_db)], ""),
            (["clip-sprint-queue", "--db", str(missing_db)], ""),
            (["clip-resolve-mode", "--db", str(missing_db)], json.dumps({"id": 1})),
            (["dashboard-diagnostics", "--db", str(missing_db)], ""),
            (["dashboard-snapshot", "--db", str(missing_db)], ""),
            (["practice-logs", "--db", str(missing_db)], ""),
            (["capture-fingerprint-exists", "--db", str(missing_db)], json.dumps({"fingerprint": "fp"})),
            (["capture-richness", "--db", str(missing_db)], json.dumps({"fingerprint": "fp"})),
            (["backfill-candidates", "--db", str(missing_db)], ""),
            (["writing-review-inspect", "--db", str(missing_db)], ""),
            (["speaking-review-inspect", "--db", str(missing_db)], ""),
            (["review-switcher-inspect", "--db", str(missing_db), "--segment", "reading"], ""),
        ):
            res = run_cli_raw(cmd, raw_input=raw_stdin, db_path=missing_db)
            assert res.returncode != 0, f"{cmd[0]} unexpectedly succeeded on missing DB"
            assert not missing_db.exists(), f"{cmd[0]} created an empty DB file at {missing_db}!"
            assert not Path(str(missing_db) + "-wal").exists()
            assert not Path(str(missing_db) + "-shm").exists()


@pytest.mark.requires_macos
class TestObsAuditPushdownAndSubcommands:
    def test_obs_audit_excludes_skipped_duplicate_regression_and_pushes_where_before_limit(
        self, tmp_path: Path
    ) -> None:
        db_path = tmp_path / "audit_pushdown.db"
        init_db(db_path, timeout=15.0)

        with open_conn(db_path) as conn:
            conn.execute(
                """
                INSERT INTO obs_capture_runs (
                    run_id, session_id, ts, source_url, page_kind, outcome, error_code, error_detail, anomalies_json
                ) VALUES (
                    'run-early-anomaly', 'sess-push', '2026-12-01T00:00:00.000Z',
                    'https://liuxue.koolearn.com/r/early', 'reading', 'parse_error',
                    'invalid_json', 'truncated body', '[]'
                );
                """
            )
            conn.execute(
                """
                INSERT INTO obs_capture_runs (
                    run_id, session_id, ts, source_url, page_kind, outcome, anomalies_json, richness_before, richness_after
                ) VALUES
                    ('run-dup-lower-richness', 'sess-push', '2026-12-05T00:00:00.000Z',
                     'https://liuxue.koolearn.com/r/dup', 'reading', 'skipped_duplicate', '[]', 240, 120),
                    ('run-cancel-lower-richness', 'sess-push', '2026-12-05T00:01:00.000Z',
                     'https://liuxue.koolearn.com/r/cancel', 'reading', 'cancelled_superseded', '[]', 240, 80);
                """
            )
            recent_clean = [
                (
                    f"run-clean-{i:03d}",
                    "sess-push",
                    f"2026-12-09T{10 + (i // 60):02d}:{i % 60:02d}:00.000Z",
                    f"https://liuxue.koolearn.com/r/{i}",
                    "reading",
                    "saved",
                    "[]",
                    100,
                    150,
                )
                for i in range(115)
            ]
            conn.executemany(
                """
                INSERT INTO obs_capture_runs (
                    run_id, session_id, ts, source_url, page_kind, outcome, anomalies_json, richness_before, richness_after
                ) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?);
                """,
                recent_clean,
            )
            conn.commit()

        audit = _obs("obs-audit", db_path, None, "--limit", "10")
        assert audit["total_runs_scanned"] == 118
        assert audit["regression_count"] == 0, f"skipped_duplicate/cancelled_superseded falsely flagged as regression: {audit}"
        assert audit["issue_count"] == 1
        assert [item["run_id"] for item in audit["issues"]] == ["run-early-anomaly"]

    def test_new_cli_subcommands_help_health_drilldown_prune_perf_audit_draft_and_crash_reports(
        self, tmp_path: Path
    ) -> None:
        db_path = tmp_path / "subcommands.db"
        init_db(db_path, timeout=15.0)

        help_a = run_cli_json(["help"])
        help_b = run_cli_json(["--help"])
        assert help_a["cli"] == "ielts-cli" and help_a["command_count"] == len(help_a["commands"])
        assert help_a["command_count"] == help_b["command_count"] and help_a["command_count"] >= 20
        cmd_by_name = {c["name"]: c for c in help_a["commands"]}
        for ro_name in (
            "db-health", "db-verify-backup", "agy-lint", "db-stats", "obs-audit", "obs-summary", "obs-perf",
            "obs-slo", "obs-trace", "obs-events", "obs-inputs", "obs-audio-events", "speaking-takes",
            "obs-runs", "obs-sessions", "obs-raw-capture",
            "obs-crash-reports", "obs-audit-draft", "review-drills-inspect",
            "clip-list", "clip-sprint-queue", "clip-resolve-mode", "dashboard-diagnostics", "dashboard-snapshot",
            "practice-logs", "capture-fingerprint-exists", "capture-richness", "backfill-candidates",
            "writing-review-inspect", "speaking-review-inspect", "review-switcher-inspect",
        ):
            assert ro_name in cmd_by_name and cmd_by_name[ro_name]["read_only"] is True
        for rw_name in ("review-drills-sync", "review-drills-grade", "clip-delete-matching", "db-backup"):
            assert rw_name in cmd_by_name and cmd_by_name[rw_name]["read_only"] is False
        single_help = run_cli_json(["--help", "--command", "db-health"])
        assert single_help["command_count"] == 1 and single_help["commands"][0]["name"] == "db-health"

        with open_conn(db_path) as conn:
            raw_id = int(
                conn.execute(
                    "INSERT INTO raw_captures (source_url, page_title, skill_hint, payload_json, status) "
                    "VALUES ('https://liuxue.koolearn.com/ielts/listen/result/?id=701', 'Listen 701', 'listening', "
                    "'{\"k\":\"v\"}', 'failed');"
                ).lastrowid
            )
            conn.executemany(
                """
                INSERT INTO obs_sessions (session_id, started_at, ended_at, app_version, build_version, git_sha,
                    os_version, schema_version)
                VALUES (?, ?, ?, '1.0', '31', 'deadbeef1234', 'macOS', '11.0');
                """,
                [
                    ("sess-old", "2020-01-01T00:00:00.000Z", "2020-01-01T00:10:00.000Z"),
                    ("sess-new", "2026-12-10T02:00:00.000Z", "2026-12-10T02:15:00.000Z"),
                ],
            )
            conn.commit()

        _obs("obs-record-batch", db_path, {
            "session_id": "sess-old",
            "ui_events": [
                {"ts": "2020-01-01T00:01:00.000Z", "event_type": "tab_switch", "entity_type": "tab", "entity_id": "review"},
            ],
            "audio_spans": [
                {"ts": "2020-01-01T00:02:00.000Z", "log_id": 1, "part_index": 1, "start_sec": 0.0, "end_sec": 5.0, "trigger": "play_button"},
            ],
            "capture_runs": [
                {
                    "run_id": "run-old-clean", "ts": "2020-01-01T00:03:00.000Z",
                    "source_url": "https://liuxue.koolearn.com/old", "page_kind": "reading",
                    "outcome": "saved", "anomalies_json": "[]", "attempt_group_id": "ag_old", "parse_source": "api_split",
                },
            ],
            "perf_samples": [
                {"ts": "2020-01-01T00:04:00.000Z", "sample_kind": "memory", "metric_name": "phys_footprint_bytes", "value": 100.0, "unit": "bytes"},
            ],
        })
        _obs("obs-record-batch", db_path, {
            "session_id": "sess-new",
            "ui_events": [
                {"ts": "2026-12-10T02:01:00.000Z", "event_type": "tab_switch", "entity_type": "tab", "entity_id": "clips"},
                {"ts": "2026-12-10T02:02:00.000Z", "event_type": "clip_save", "entity_type": "study_clip", "entity_id": "1"},
            ],
            "capture_runs": [
                {
                    "run_id": "run-new-linked", "ts": "2026-12-10T02:03:00.000Z",
                    "source_url": "https://liuxue.koolearn.com/new", "page_kind": "listening",
                    "outcome": "incomplete", "raw_capture_id": raw_id, "error_code": "snapshot_fallback",
                    "attempt_group_id": "ag_new_1", "parse_source": "snapshot_fallback", "target_table": "raw_captures",
                    "saved_log_id": raw_id,
                },
                {
                    "run_id": "run-new-saved", "ts": "2026-12-10T02:04:00.000Z",
                    "source_url": "https://liuxue.koolearn.com/new", "page_kind": "listening",
                    "outcome": "saved", "attempt_group_id": "ag_new_1", "parse_source": "dom_fallback",
                    "target_table": "practice_logs", "saved_log_id": 42,
                },
            ],
            "perf_samples": [
                {"ts": "2026-12-10T02:05:00.000Z", "sample_kind": "launch", "metric_name": "tti_ms", "value": 195.0, "unit": "ms"},
            ],
        })

        health = _obs("db-health", db_path)
        assert health["is_read_only"] is True
        assert health["quick_check_ok"] is True and health["quick_check"]["ok"] is True
        assert health["foreign_key_violations"] == 0 and health["foreign_key_check"]["ok"] is True
        assert health["user_version"] == 1500 and health["schema_version"] == "15.0"
        assert health["db_file_bytes"] > 0 and health["obs_storage"]["obs_table_count"] == 7
        assert health["obs_storage"]["no_ttl_enabled"] is True
        assert health["obs_within_budget"] is True
        assert health["raw_captures_by_status"].get("failed") == 1
        assert "busy_retry_count" in health["runtime_metrics"]

        raw_detail = _obs("obs-raw-capture", db_path, None, "--id", str(raw_id))
        assert raw_detail["id"] == raw_id
        assert raw_detail["payload_json"] == '{"k":"v"}'
        assert raw_detail["related_run_ids"] == ["run-new-linked"]

        ev_filtered = _obs(
            "obs-events", db_path, None,
            "--session-id", "sess-new", "--event-type", "clip_save",
            "--since", "2026-12-10T02:00:00.000Z", "--until", "2026-12-10T02:10:00.000Z", "--limit", "5",
        )
        assert ev_filtered["count"] == 1
        assert ev_filtered["events"][0]["event_type"] == "clip_save"

        runs_by_group = _obs("obs-runs", db_path, None, "--attempt-group-id", "ag_new_1", "--outcome", "saved")
        assert runs_by_group["count"] == 1
        run_rec = runs_by_group["runs"][0]
        assert run_rec["run_id"] == "run-new-saved"
        assert run_rec["attempt_group_id"] == "ag_new_1"
        assert run_rec["parse_source"] == "dom_fallback"
        assert run_rec["saved_log_id"] == 42 and run_rec["target_table"] == "practice_logs"

        bad_outcome = run_cli_raw(["obs-runs", "--db", str(db_path), "--outcome", "bogus"], db_path=db_path)
        assert bad_outcome.returncode != 0 and "error" in json.loads(bad_outcome.stderr)

        sessions = _obs("obs-sessions", db_path, None, "--limit", "1")
        assert sessions["count"] == 1 and sessions["sessions"][0]["session_id"] == "sess-new"

        bad_kind = run_cli_raw(["obs-perf", "--db", str(db_path), "--kind", "invalid"], db_path=db_path)
        assert bad_kind.returncode != 0 and "error" in json.loads(bad_kind.stderr)

        perf_live = _obs("obs-perf", db_path, None, "--live-sample", "--session-id", "sess-new", "--metric", "tti_ms")
        assert perf_live["total_samples"] == 1
        assert perf_live["live_sample"]["process"] == "ielts-cli"
        assert perf_live["live_sample"]["pid"] > 0

        prune_res = _obs(
            "obs-prune", db_path, None,
            "--ui-days", "30", "--perf-days", "30", "--audio-days", "30", "--capture-days", "30", "--checkpoint",
        )
        assert prune_res["ui_events_deleted"] == 1
        assert prune_res["perf_samples_deleted"] == 1
        assert prune_res["audio_spans_deleted"] == 1
        assert prune_res["capture_runs_deleted"] == 1
        assert prune_res["sessions_deleted"] == 1
        assert prune_res["total_deleted"] == 5
        assert prune_res["incremental_vacuum_ran"] is True
        assert prune_res["checkpoint_requested"] is True
        assert prune_res["wal_checkpoint"] is not None
        assert "checkpointed_frames" in prune_res["wal_checkpoint"]

        create_attachment(db_path, "audio/zero_byte.mp3", b"")
        create_attachment(db_path, "audio/valid_p3.mp3", b"ID3\x03\x00\x00\x00\x00\x00\x01")
        draft_audit = run_cli_json(
            ["obs-audit-draft", "--db", str(db_path)],
            db_path=db_path,
            payload={
                "mode": "objective", "skill": "listening", "total_questions": 30,
                "items": _obj_items(range(1, 31), lambda q: ((q - 1) // 10) + 1),
                "materials": [
                    {
                        "part": 1, "content_blocks": [{"id": "b1", "text": "P1", "start_sec": 0.0, "end_sec": 5.0}],
                        "audio_url": "https://cdn.koolearn.com/p1.mp3",
                        "audio_local_path": "attachments/audio/missing_file.mp3",
                    },
                    {
                        "part": 2, "content_blocks": [{"id": "b2", "text": "P2", "start_sec": 0.0, "end_sec": 5.0}],
                        "audio_url": "https://cdn.koolearn.com/p2.mp3",
                        "audio_local_path": "attachments/audio/zero_byte.mp3",
                    },
                    {
                        "part": 3, "content_blocks": [{"id": "b3", "text": "P3", "start_sec": 0.0, "end_sec": 5.0}],
                        "audio_url": "https://cdn.koolearn.com/p3.mp3",
                        "audio_local_path": "attachments/audio/valid_p3.mp3",
                    },
                ],
            },
        )
        draft_codes = {a["code"] for a in draft_audit["anomalies"]}
        assert "empty_media_file" in draft_codes
        assert "uncached_listening_audio" in draft_codes
        assert draft_audit["metrics"]["audio_local_cached_count"] == 1

        ips_dir = tmp_path / "ips_reports"
        ips_dir.mkdir()
        fake_dsym = tmp_path / "IELTSWorkbench.app.dSYM"
        dwarf_bin = fake_dsym / "Contents" / "Resources" / "DWARF" / "IELTSWorkbench"
        dwarf_bin.parent.mkdir(parents=True)
        dwarf_bin.write_bytes(b"FAKE_DWARF")
        ips_header = {
            "app_name": "IELTSWorkbench",
            "app_version": "1.0",
            "build_version": "31",
            "os_version": "macOS 15.0",
            "timestamp": "2026-12-10 09:00:00.00 -0800",
            "bug_type": "309",
            "slice_uuid": "11111111-2222-3333-4444-555555555555",
            "incident_id": "INC-TEST-001",
        }
        ips_payload = {
            "procName": "IELTSWorkbench",
            "pid": 4321,
            "cpuType": "ARM-64",
            "captureTime": "2026-12-10 09:00:00.0000 -0800",
            "exception": {"type": "EXC_BAD_ACCESS", "signal": "SIGSEGV"},
            "termination": {"namespace": "SIGNAL", "code": 11, "indicator": "Segmentation fault: 11"},
            "faultingThread": 0,
            "usedImages": [
                {
                    "name": "IELTSWorkbench",
                    "path": "/Applications/IELTSWorkbench.app/Contents/MacOS/IELTSWorkbench",
                    "arch": "arm64",
                    "uuid": "11111111-2222-3333-4444-555555555555",
                    "base": 0x104000000,
                    "size": 0x800000,
                }
            ],
            "threads": [
                {
                    "triggered": True,
                    "queue": "com.apple.main-thread",
                    "frames": [
                        {"imageIndex": 0, "imageOffset": 0x1234, "symbol": "crashSite"},
                        {"imageIndex": 0, "imageOffset": 0x5678, "symbol": "callerSite"},
                    ],
                }
            ],
        }
        ips_file = ips_dir / "IELTSWorkbench-2026-12-10-090000.ips"
        ips_file.write_text(json.dumps(ips_header) + "\n" + json.dumps(ips_payload), encoding="utf-8")
        (ips_dir / "OtherApp-2026-12-10.ips").write_text("{}\n{}", encoding="utf-8")

        crash_res = run_cli_json(["obs-crash-reports", "--dir", str(ips_dir), "--dsym", str(fake_dsym), "--limit", "5"])
        assert crash_res["directory_exists"] is True
        assert crash_res["total_matching_files"] == 1 and crash_res["count"] == 1
        rep = crash_res["reports"][0]
        assert rep["parse_error"] is None
        assert rep["proc_name"] == "IELTSWorkbench"
        assert rep["binary_load_address"] == "0x104000000"
        assert rep["binary_frame_addresses"] == ["0x104001234", "0x104005678"]
        assert rep["dsym_exists"] is True
        assert rep["exception"]["signal"] == "SIGSEGV"
        assert rep["atos_command"].startswith("atos -arch arm64 -o ")
        assert "-l 0x104000000 0x104001234 0x104005678" in rep["atos_command"]

    def test_obs_summary_attempt_group_dedup_fallback_counts_and_percentiles(self, tmp_path: Path) -> None:
        db_path = tmp_path / "summary_metrics.db"
        init_db(db_path, timeout=15.0)

        _obs("obs-record-batch", db_path, {
            "session_id": "sess-metrics",
            "capture_runs": [
                {
                    "run_id": "r-g1-retry1", "ts": "2026-12-10T03:00:01.000Z",
                    "source_url": "https://liuxue.koolearn.com/r/1", "page_kind": "reading",
                    "outcome": "incomplete", "attempt_group_id": "ag_1", "parse_source": "snapshot_fallback",
                    "error_code": "snapshot_fallback", "parse_ms": 10.0, "media_ms": 0.0, "db_ms": 0.0,
                },
                {
                    "run_id": "r-g1-retry2", "ts": "2026-12-10T03:00:02.000Z",
                    "source_url": "https://liuxue.koolearn.com/r/1", "page_kind": "reading",
                    "outcome": "incomplete", "attempt_group_id": "ag_1", "parse_source": "snapshot_fallback",
                    "error_code": "snapshot_fallback", "parse_ms": 20.0, "media_ms": 0.0, "db_ms": 0.0,
                },
                {
                    "run_id": "r-g1-ok", "ts": "2026-12-10T03:00:03.000Z",
                    "source_url": "https://liuxue.koolearn.com/r/1", "page_kind": "reading",
                    "outcome": "saved", "attempt_group_id": "ag_1", "parse_source": "dom_fallback",
                    "parse_ms": 30.0, "media_ms": 100.0, "db_ms": 4.0,
                },
                {
                    "run_id": "r-g2-err1", "ts": "2026-12-10T03:01:01.000Z",
                    "source_url": "https://liuxue.koolearn.com/r/2", "page_kind": "listening",
                    "outcome": "parse_error", "attempt_group_id": "ag_2",
                    "error_code": "invalid_json", "parse_ms": 40.0, "media_ms": 0.0, "db_ms": 0.0,
                },
                {
                    "run_id": "r-g2-err2", "ts": "2026-12-10T03:01:02.000Z",
                    "source_url": "https://liuxue.koolearn.com/r/2", "page_kind": "listening",
                    "outcome": "parse_error", "attempt_group_id": "ag_2",
                    "error_code": "invalid_json", "parse_ms": 100.0, "media_ms": 0.0, "db_ms": 0.0,
                },
                {
                    "run_id": "r-g3-dismiss", "ts": "2026-12-10T03:02:00.000Z",
                    "source_url": "https://liuxue.koolearn.com/r/3", "page_kind": "reading",
                    "outcome": "user_dismissed", "attempt_group_id": "ag_3", "parse_source": "dom_fallback",
                    "parse_ms": 0.0, "media_ms": 200.0, "db_ms": 8.0,
                },
            ],
        })

        summary = _obs("obs-summary", db_path, None, "--session-id", "sess-metrics")
        cap = summary["capture_runs"]
        assert cap["total_runs"] == 6
        assert cap["success_count"] == 1
        assert cap["failure_count"] == 4
        assert cap["user_dismissed_count"] == 1
        assert cap["snapshot_fallback_count"] == 2
        assert cap["dom_fallback_count"] == 2
        assert cap["attempt_group_count"] == 3
        assert cap["effective_success_rate"] == pytest.approx(0.5, abs=1e-4)

        assert cap["avg_parse_ms"] == pytest.approx(40.0, abs=1e-3)
        assert cap["p50_parse_ms"] == pytest.approx(30.0, abs=1e-3)
        assert cap["p95_parse_ms"] == pytest.approx(100.0, abs=1e-3)
        assert cap["avg_media_ms"] == pytest.approx(150.0, abs=1e-3)
        assert cap["p50_media_ms"] == pytest.approx(100.0, abs=1e-3)
        assert cap["p95_media_ms"] == pytest.approx(200.0, abs=1e-3)
        assert cap["avg_db_ms"] == pytest.approx(6.0, abs=1e-3)
        assert cap["p50_db_ms"] == pytest.approx(4.0, abs=1e-3)
        assert cap["p95_db_ms"] == pytest.approx(8.0, abs=1e-3)


@pytest.mark.requires_macos
class TestSchemaV91PayloadSlimmingGates:
    def test_obs_perf_samples_routine_checkpoints_store_null_while_diagnostic_metrics_preserve_meta(
        self, tmp_path: Path
    ) -> None:
        db_path = tmp_path / "v91_perf_meta_gate.db"
        init_db(db_path, timeout=15.0)

        swift_code = f"""
import Foundation
import IELTSData

@main
struct V91PerfMetaProbe {{
    static func main() async throws {{
        let db = try DatabaseManager(path: {json.dumps(str(db_path))})
        let recorder = ObservabilityRecorder(
            database: db, sessionId: "sess-v91-perf", flushBatchSize: 100, flushIntervalSeconds: 60.0
        )
        let snap1 = RuntimePerfSampler.shared.sample(checkpoint: "tab_switch")
        for draft in snap1.toPerfSampleDrafts(sessionId: "sess-v91-perf") {{
            recorder.recordPerfSample(draft)
        }}
        usleep(15_000)
        let snap2 = RuntimePerfSampler.shared.sample(checkpoint: "app_resign_active")
        for draft in snap2.toPerfSampleDrafts(sessionId: "sess-v91-perf") {{
            recorder.recordPerfSample(draft)
        }}

        await recorder.recordPerfSample(
            kind: .launch, metricName: ObsPerfMetricName.warmResumeMs, value: 42.5, unit: "ms",
            meta: ["away_sec": "12.0", "db_changed": "1", "tab": "review"]
        )
        await recorder.recordPerfSample(
            kind: .launch, metricName: ObsPerfMetricName.preMainMs, value: 88.0, unit: "ms",
            meta: ["phase": "launch_cold", "clock_source": "wall_clock_proc_starttime"]
        )
        await recorder.recordPerfSample(
            kind: .fluidity, metricName: ObsPerfMetricName.hangMs, value: 265.0, unit: "ms",
            meta: ["source": "runloop_observer", "tab": "review", "segment": "listening"]
        )
        await recorder.recordPerfSample(
            kind: .memory, metricName: ObsPerfMetricName.metrickitPeakFootprintBytes, value: 128_000_000.0, unit: "bytes",
            meta: ["source": "metrickit", "payload_type": "metric", "begin_ts": "2026-12-09T00:00:00.000Z", "end_ts": "2026-12-10T00:00:00.000Z"]
        )
        await recorder.recordPerfSample(
            kind: .disk, metricName: ObsPerfMetricName.metrickitDiskWritesBytes, value: 4_096_000.0, unit: "bytes",
            meta: ["source": "metrickit", "payload_type": "metric"]
        )
        // Empty / whitespace JSON objects on routine metrics must normalize to NULL
        await recorder.recordPerfSample(
            kind: .disk, metricName: "db_file_bytes", value: 2_800_000.0, unit: "bytes", metaJSON: "{{}}"
        )
        await recorder.recordPerfSample(
            kind: .disk, metricName: "db_wal_bytes", value: 4096.0, unit: "bytes", metaJSON: "  {{ }}  "
        )
        _ = await recorder.flushNow()
        print("OK")
    }}
}}
"""
        out = compile_and_run_swift(
            tmp_path, "v91_perf_meta_probe", swift_code, modules=("IELTSData",), parse_as_library=True, run_timeout=25.0
        )
        assert out.strip() == "OK"

        with open_conn(db_path, row_factory=sqlite3.Row) as conn:
            rows = [dict(r) for r in conn.execute("SELECT metric_name, meta_json FROM obs_perf_samples ORDER BY id ASC;").fetchall()]

        assert rows, "Expected perf sample rows"
        by_metric: dict[str, list[str | None]] = {}
        for r in rows:
            by_metric.setdefault(r["metric_name"], []).append(r["meta_json"])
            if r["meta_json"] is not None:
                parsed = json.loads(r["meta_json"])
                assert "checkpoint" not in parsed, f"Legacy checkpoint key leaked in {r}"

        for routine_metric in (
            "phys_footprint_bytes", "peak_footprint_bytes", "thread_count",
            "db_file_bytes", "db_wal_bytes",
        ):
            assert routine_metric in by_metric, f"Missing routine metric {routine_metric}"
            assert all(m is None for m in by_metric[routine_metric]), (
                f"Expected NULL meta_json for routine metric {routine_metric}, got {by_metric[routine_metric]}"
            )
        for optional_routine in ("compressed_bytes", "disk_writes_delta_bytes", "active_cpu_pct", "idle_wakeups_per_s"):
            if optional_routine in by_metric:
                assert all(m is None for m in by_metric[optional_routine]), (
                    f"Expected NULL meta_json for {optional_routine}, got {by_metric[optional_routine]}"
                )

        if "thermal_state" in by_metric:
            for raw_meta in by_metric["thermal_state"]:
                assert raw_meta is not None
                t_meta = json.loads(raw_meta)
                assert "label" in t_meta and "checkpoint" not in t_meta

        warm_meta = json.loads(by_metric["warm_resume_ms"][0] or "{}")
        assert warm_meta.get("db_changed") == "1"
        pre_main_meta = json.loads(by_metric["pre_main_ms"][0] or "{}")
        assert pre_main_meta.get("clock_source") == "wall_clock_proc_starttime"
        hang_meta = json.loads(by_metric["hang_ms"][0] or "{}")
        assert hang_meta.get("source") == "runloop_observer" and hang_meta.get("tab") == "review"
        mk_peak_meta = json.loads(by_metric["metrickit_peak_footprint_bytes"][0] or "{}")
        assert mk_peak_meta.get("source") == "metrickit" and mk_peak_meta.get("payload_type") == "metric"
        mk_disk_meta = json.loads(by_metric["metrickit_disk_writes_bytes"][0] or "{}")
        assert mk_disk_meta.get("source") == "metrickit"

        ctrl_src = (APP_SOURCES / "App" / "WorkbenchController.swift").read_text(encoding="utf-8")
        app_src = (APP_SOURCES / "App" / "IELTSWorkbenchApp.swift").read_text(encoding="utf-8")
        assert '"db_changed"' in ctrl_src and '"clock_source"' in ctrl_src
        assert '"source": "metrickit"' in app_src

    def test_obs_ui_events_strip_redundant_column_keys_and_store_empty_meta_as_null(self, tmp_path: Path) -> None:
        db_path = tmp_path / "v91_ui_meta_gate.db"
        init_db(db_path, timeout=15.0)

        swift_code = f"""
import Foundation
import IELTSData

@main
struct V91UIMetaProbe {{
    static func main() async throws {{
        let db = try DatabaseManager(path: {json.dumps(str(db_path))})
        let recorder = ObservabilityRecorder(
            database: db, sessionId: "sess-v91-ui", flushBatchSize: 100, flushIntervalSeconds: 60.0
        )

        // 1. Recorder dict path strips redundant column keys and preserves non-redundant fields
        await recorder.recordUIEvent(
            type: .tabSwitch, entityType: "tab", entityId: "review", durationMs: 1200,
            meta: ["from": "dashboard", "to": "review", "prev_duration_ms": "1200", "dwell_ms": "1200", "last_tab": "dashboard"]
        )
        await recorder.recordUIEvent(
            type: .tabSwitch, entityType: "tab", entityId: "clips", durationMs: 800,
            meta: ["prev_duration_ms": "800", "dwell_ms": "800", "last_tab": "review"]
        )
        await recorder.recordUIEvent(
            type: .clipRecall, entityType: "clip", entityId: "clip:42",
            meta: ["clip_id": "42", "passed": "1", "mode": "cloze"]
        )
        await recorder.recordUIEvent(
            type: .clipRecall, entityType: "clip", entityId: "clip:43",
            meta: ["clip_id": "43"]
        )
        await recorder.recordUIEvent(
            type: .dictLookup, entityType: "dictionary", entityId: "resilient", durationMs: 14,
            meta: ["term": "resilient", "found": "1", "lookup_ms": "14.20"]
        )
        await recorder.recordUIEvent(
            type: .dictLookup, entityType: "dictionary", entityId: "only_ms", durationMs: 5,
            meta: ["lookup_ms": "5.00"]
        )
        await recorder.recordUIEvent(
            type: .testOpen, entityType: "practice_log", entityId: "log:7",
            meta: ["record_id": "7", "skill": "listening"]
        )
        await recorder.recordUIEvent(
            type: .testLeave, entityType: "practice_log", entityId: "log:7", durationMs: 9000,
            meta: ["record_id": "7"]
        )

        // 2. Raw draft path + direct DB batch path must also strip redundant keys and normalize empty JSON to NULL
        recorder.recordUIEvent(ObsUIEventDraft(
            sessionId: "sess-v91-ui", ts: "2026-12-10T10:00:00.000Z",
            rawEventType: ObsUIEventType.questionClick.rawValue, entityType: "question", entityId: "q:empty_obj",
            metaJSON: "{{}}"
        ))
        recorder.recordUIEvent(ObsUIEventDraft(
            sessionId: "sess-v91-ui", ts: "2026-12-10T10:00:01.000Z",
            rawEventType: ObsUIEventType.questionClick.rawValue, entityType: "question", entityId: "q:blank",
            metaJSON: "   "
        ))
        _ = await recorder.flushNow()

        _ = try db.insertObservabilityBatch(ObsBatch(uiEvents: [
            ObsUIEventDraft(
                sessionId: "sess-v91-ui", ts: "2026-12-10T10:00:02.000Z",
                rawEventType: ObsUIEventType.tabSwitch.rawValue, entityType: "tab", entityId: "direct_batch",
                durationMs: 300,
                metaJSON: "{{\\"from\\":\\"clips\\",\\"prev_duration_ms\\":\\"300\\",\\"dwell_ms\\":\\"300\\",\\"last_tab\\":\\"clips\\"}}"
            ),
            ObsUIEventDraft(
                sessionId: "sess-v91-ui", ts: "2026-12-10T10:00:03.000Z",
                rawEventType: ObsUIEventType.testLeave.rawValue, entityType: "practice_log", entityId: "direct_null",
                durationMs: 400,
                metaJSON: "{{\\"record_id\\":\\"99\\"}}"
            ),
        ]))
        print("OK")
    }}
}}
"""
        out = compile_and_run_swift(
            tmp_path, "v91_ui_meta_probe", swift_code, modules=("IELTSData",), parse_as_library=True, run_timeout=25.0
        )
        assert out.strip() == "OK"

        with open_conn(db_path, row_factory=sqlite3.Row) as conn:
            by_entity = {
                (r["event_type"], r["entity_id"]): r["meta_json"]
                for r in conn.execute("SELECT event_type, entity_id, meta_json FROM obs_ui_events ORDER BY id ASC;").fetchall()
            }

        assert by_entity[("tab_switch", "review")] == '{"from":"dashboard","to":"review"}'
        assert by_entity[("tab_switch", "clips")] is None
        assert by_entity[("clip_recall", "clip:42")] == '{"mode":"cloze","passed":"1"}'
        assert by_entity[("clip_recall", "clip:43")] is None
        assert by_entity[("dict_lookup", "resilient")] == '{"found":"1","term":"resilient"}'
        assert by_entity[("dict_lookup", "only_ms")] is None
        assert by_entity[("test_open", "log:7")] == '{"skill":"listening"}'
        assert by_entity[("test_leave", "log:7")] is None
        assert by_entity[("question_click", "q:empty_obj")] is None
        assert by_entity[("question_click", "q:blank")] is None
        assert by_entity[("tab_switch", "direct_batch")] == '{"from":"clips"}'
        assert by_entity[("test_leave", "direct_null")] is None

    def test_writing_and_speaking_review_json_are_compact_strip_dead_keys_and_preserve_paragraph_index(
        self, tmp_path: Path
    ) -> None:
        db_path = tmp_path / "v91_review_json_gate.db"
        init_db(db_path, timeout=15.0)

        essay = (
            "Public transport is rising very fast in big cities.\n\n"
            "Governments should invest more money to keep fares affordable for everyone."
        )
        with open_conn(db_path) as conn:
            sub_id = int(
                conn.execute(
                    """
                    INSERT INTO writing_submissions (
                        practiced_date, task_type, test_name, prompt_text, essay_text, word_count, duration_sec,
                        status, band_overall, tr_score, cc_score, lr_score, gra_score
                    ) VALUES (
                        '2026-12-10', 'task2', 'C18 T4 W2', 'Should public transport be subsidized?', ?, 20, 1800,
                        'graded', 6.5, 7, 7, 6, 6
                    );
                    """,
                    (essay,),
                ).lastrowid
            )
            sid = int(
                conn.execute(
                    "INSERT INTO speaking_sessions (practiced_date, topic_title, part_scope, status) "
                    "VALUES ('2026-12-10', 'C18-T4-P1 Reading', 'part1', 'recorded');"
                ).lastrowid
            )
            conn.execute(
                "INSERT INTO speaking_turns (session_id, part, turn_order, source_question_key, examiner_question, user_transcript) "
                "VALUES (?, 1, 1, 'q_sp_1', 'Do you like reading?', 'I very like reading history books.');",
                (sid,),
            )
            conn.commit()

        writing_payload = {
            "schema_version": 1,
            "structural_tag": "双段测试",
            "executive_diagnosis": "论点清晰，但首句口语动词需升档。",
            "criteria": [
                {"code": "TR", "score": 6.5, "summary": "扣题明确", "code_tokens": ["subsidized"]},
                {"code": "CC", "score": 6.5, "summary": "两段衔接自然", "code_tokens": ["two paragraphs"]},
                {"code": "LR", "score": 6.0, "summary": "动词偏口语", "code_tokens": ["rising very fast -> expanding rapidly"]},
                {"code": "GRA", "score": 6.5, "summary": "句型较稳定", "code_tokens": ["modal verb"]},
            ],
            "sentences": [
                {
                    "index": 1, "paragraph_index": 1,
                    "original": "Public transport is rising very fast in big cities.",
                    "inline_fixes": [{"original_slice": "rising very fast", "replacement": "expanding rapidly", "category": "lexical"}],
                    "band7_rewrite": "Urban public transit networks are expanding rapidly across metropolitan areas.",
                    "rationale": "替换口语化表达。",
                    "clippable_phrases": [{"phrase": "expanding rapidly", "context": "Urban public transit networks are expanding rapidly across metropolitan areas."}],
                },
                {
                    "index": 2, "paragraph_index": 2,
                    "original": "Governments should invest more money to keep fares affordable for everyone.",
                    "inline_fixes": [],
                    "band7_rewrite": "Municipal authorities should allocate greater funding to maintain affordable fares.",
                    "rationale": "提升学术动词搭配。",
                    "clippable_phrases": [],
                },
            ],
            "model_essay": {
                "title": "Band 7.0 示范",
                "word_count": 26,
                "paragraph_count": 2,
                "paragraphs": [
                    {"role_label": "引言", "role_kind": "intro", "text": "Urban public transit networks are expanding rapidly across metropolitan areas.", "highlights": [{"phrase": "expanding rapidly", "meaning_hint": "迅速扩张"}]},
                    {"role_label": "主体", "role_kind": "body1", "text": "Municipal authorities should allocate greater funding to maintain affordable fares.", "highlights": [{"phrase": "allocate greater funding", "meaning_hint": "划拨更多资金"}]},
                ],
            },
            "next_rules": [{"title": "动词升档", "detail": "避免 very fast，改用 rapidly / markedly。"}],
        }
        w_file = tmp_path / "pretty_writing_review.json"
        w_file.write_text(json.dumps(writing_payload, ensure_ascii=False, indent=2), encoding="utf-8")
        w_res = run_cli_json(
            ["writing-review-update", "--db", str(db_path), "--id", str(sub_id), "--input-file", str(w_file)],
            db_path=db_path,
        )
        assert w_res["updated"] is True and w_res["alignment_errors"] == []

        sp_res = run_cli_json(
            ["speaking-review-update", "--db", str(db_path), "--id", str(sid), "--strict"],
            db_path=db_path,
            payload={
                "status": "graded", "fc_score": 7, "lr_score": 6, "gra_score": 7, "p_score": 6,
                "review": {
                    "schema_version": 1,
                    "executive_diagnosis": "流利度良好，需修正中式搭配。",
                    "criteria": [
                        {"code": "FC", "score": 7, "summary": "流畅度稳定", "code_tokens": ["steady pace"]},
                        {"code": "LR", "score": 6, "summary": "搭配略平", "code_tokens": ["very like -> keen on"]},
                        {"code": "GRA", "score": 7, "summary": "语法基本准确", "code_tokens": ["simple clause"]},
                        {"code": "P", "score": 6, "summary": "重音清晰", "code_tokens": ["clear stress"]},
                    ],
                    "next_rules": [{"title": "替换中式表达", "detail": "用 keen on 替代 very like。"}],
                },
                "turns": [{
                    "source_question_key": "q_sp_1",
                    "user_transcript": "I very like reading history books.",
                    "model_answer_text": "I am really keen on reading history books in my spare time.",
                    "analysis": {
                        "schema_version": 1,
                        "estimated_band": 6.5,
                        "summary": "表达清晰但存在中式直译。",
                        "inline_annotations": [
                            {"original_slice": "very like", "replacement": "am really keen on", "category": "lexical", "note": "地道搭配"}
                        ],
                        "model_answer_highlights": ["really keen on"],
                    },
                }],
            },
        )
        assert sp_res["updated"] is True and sp_res["alignment_errors"] == []

        with open_conn(db_path) as conn:
            raw_writing = conn.execute("SELECT review_json FROM writing_submissions WHERE id = ?;", (sub_id,)).fetchone()[0]
            raw_speaking = conn.execute(
                "SELECT review_json FROM speaking_sessions WHERE id = ?;", (sid,)
            ).fetchone()[0]
            raw_turn_analysis = conn.execute(
                "SELECT analysis_json FROM speaking_turns WHERE session_id = ?;", (sid,)
            ).fetchone()[0]

        assert "\n" not in raw_writing and ": " not in raw_writing
        w_obj = json.loads(raw_writing)
        assert raw_writing == json.dumps(w_obj, ensure_ascii=False, separators=(",", ":"), sort_keys=True)
        assert "structural_tag" not in w_obj
        assert all("code_tokens" not in c and "score" not in c for c in w_obj["criteria"])
        assert not ({"title", "word_count", "paragraph_count"} & set(w_obj["model_essay"].keys()))
        assert all("role_label" not in p and "role_kind" not in p for p in w_obj["model_essay"]["paragraphs"])
        assert [s["paragraph_index"] for s in w_obj["sentences"]] == [1, 2]

        assert "\n" not in raw_speaking and ": " not in raw_speaking
        assert "\n" not in raw_turn_analysis and ": " not in raw_turn_analysis
        s_obj = json.loads(raw_speaking)
        assert raw_speaking == json.dumps(s_obj, ensure_ascii=False, separators=(",", ":"), sort_keys=True)
        assert all("code_tokens" not in c for c in s_obj["criteria"])
        assert [c["score"] for c in s_obj["criteria"]] == [7, 6, 7, 6]


class TestStage2ComprehensiveObservability:
    @pytest.mark.requires_macos
    def test_trace_span_correlation_parent_child_ring_buffer_and_obs_trace_cli(self, tmp_path: Path) -> None:
        db_path = tmp_path / "trace_spans.db"
        init_db(db_path, timeout=15.0)

        swift_code = f"""
import Foundation
import IELTSData

@main
struct TraceSpanProbe {{
    static func main() async throws {{
        let db = try DatabaseManager(path: {json.dumps(str(db_path))})
        let recorder = ObservabilityRecorder(
            database: db, sessionId: "sess-trace-1", flushBatchSize: 100, flushIntervalSeconds: 60.0
        )

        let rootSpan = recorder.startTrace(name: "open_review_screen", kind: .navigation, attributes: ["tab": "review"])
        let trace = rootSpan.context
        recorder.recordUIEvent(
            type: .screenImpression, entityType: "screen", entityId: "review_listening",
            durationMs: 420, trace: trace, meta: ["segment": "listening"]
        )
        let dbValue: Int = recorder.measureSpan(
            "fetch_listening_log", kind: .dbQuery, metricName: ObsPerfMetricName.dbQueryMs,
            parent: trace, attributes: ["table": "practice_logs"]
        ) {{
            usleep(4_000)
            return 42
        }}
        precondition(dbValue == 42)
        let renderVal: String = await recorder.measureAsyncSpan(
            "render_review_split", kind: .viewRender, metricName: ObsPerfMetricName.viewRenderMs,
            parent: trace, attributes: ["pane": "split"]
        ) {{
            try? await Task.sleep(for: .milliseconds(5), clock: .suspending)
            return "rendered"
        }}
        precondition(renderVal == "rendered")

        let childSlow = rootSpan.child(name: "slow_fallback_op", kind: .custom)
        childSlow.setAttribute("reason", "synthetic_slow")
        _ = childSlow.end(status: .error, attributes: ["detail": "token=secret_123"])
        _ = rootSpan.end(status: .ok)

        let recent = recorder.recentSpans(limit: 10)
        precondition(recent.count == 4, "Expected 4 recent spans, got \\(recent.count)")
        let slowOps = recorder.recentSlowOperations(limit: 10)
        let errorSlowOps = slowOps.filter {{ $0.name == "slow_fallback_op" }}
        precondition(
            errorSlowOps.count == 1 && errorSlowOps[0].status == "error",
            "Expected slow_fallback_op error span in slowOps: \\(slowOps.map(\\.name))"
        )
        precondition(!(errorSlowOps[0].attributes?["detail"] ?? "").contains("secret_123"))
        precondition(
            slowOps.allSatisfy {{ $0.status != ObsSpanStatus.ok.rawValue || $0.duration_ms >= 50.0 }},
            "Unexpected fast ok span in recentSlowOperations: \\(slowOps)"
        )
        precondition(recent.allSatisfy {{ $0.trace_id == trace.traceId }})
        let children = recent.filter {{ $0.parent_span_id == trace.spanId }}
        precondition(children.count == 3, "Expected 3 child spans linked to root spanId")

        _ = await recorder.flushNow()
        let stats = await recorder.stats()
        precondition(stats.recent_spans_count == 4 && stats.total_flushed_count >= 5)
        print(trace.traceId)
    }}
}}
"""
        trace_id = compile_and_run_swift(
            tmp_path, "trace_span_probe", swift_code, modules=("IELTSData",), parse_as_library=True, run_timeout=25.0
        ).strip()
        assert trace_id.startswith("tr_")

        events = _obs("obs-events", db_path, None, "--trace-id", trace_id)
        assert events["count"] == 1
        assert events["events"][0]["event_type"] == "screen_impression"

        timeline = _obs("obs-trace", db_path, None, "--trace-id", trace_id)
        assert timeline["trace_id"] == trace_id
        assert timeline["entry_count"] == 5
        assert timeline["span_count"] == 5
        assert timeline["error_count"] == 1
        names = {e["name"] for e in timeline["entries"]}
        assert {"screen_impression", "open_review_screen", "fetch_listening_log", "render_review_split", "slow_fallback_op"} == names

        other_timeline = _obs("obs-trace", db_path, None, "--trace-id", trace_id + "_other")
        assert other_timeline["entry_count"] == 0

    @pytest.mark.requires_macos
    def test_ux_telemetry_optimistic_rollback_edge_states_and_summary_aggregation(self, tmp_path: Path) -> None:
        db_path = tmp_path / "ux_telemetry.db"
        init_db(db_path, timeout=15.0)

        empty_summary = _obs("obs-summary", db_path)
        assert "ux_telemetry" not in empty_summary

        swift_code = f"""
import Foundation
import IELTSData

@main
struct UXTelemetryProbe {{
    static func main() async throws {{
        let db = try DatabaseManager(path: {json.dumps(str(db_path))})
        let recorder = ObservabilityRecorder(
            database: db, sessionId: "sess-ux-1", flushBatchSize: 100, flushIntervalSeconds: 60.0
        )
        let trace = ObsTraceContext.root()
        recorder.recordScreenImpression(screen: "dashboard", tab: "dashboard", dwellMs: 2400, trace: trace)
        recorder.recordScreenImpression(screen: "dashboard", tab: "dashboard", dwellMs: 3600, trace: trace)
        recorder.recordScreenImpression(screen: "review_reading", tab: "review", segment: "reading", dwellMs: 9000, trace: trace)
        recorder.recordFunnelTransition(from: .dashboard, to: .practice, trigger: "cta_button", trace: trace)
        recorder.recordFunnelTransition(from: .practice, to: .capture, trigger: "auto_capture", trace: trace)
        recorder.recordFunnelTransition(from: .review, to: .drill, trigger: "start_drill", trace: trace)
        recorder.recordFunnelTransition(from: .review, to: .clipSprint, trigger: "start_sprint", trace: trace)
        recorder.recordOptimisticUpdate(
            action: "toggle_guessed", entityType: "question_item", entityId: "q:12",
            outcome: .committed, durationMs: 1.8, trace: trace
        )
        recorder.recordOptimisticUpdate(
            action: "save_note", entityType: "study_clip", entityId: "clip:9",
            outcome: .committed, durationMs: 2.2, trace: trace
        )
        recorder.recordOptimisticUpdate(
            action: "save_note", entityType: "study_clip", entityId: "clip:10",
            outcome: .rolledBack, durationMs: 14.5, errorCategory: .database,
            errorMessage: "SQLITE_BUSY on token=secret_xyz", trace: trace
        )
        recorder.recordEdgeState(kind: .emptyDB, screen: "dashboard", detail: "first_launch")
        recorder.recordEdgeState(kind: .permissionDenied, screen: "spoken_drill", detail: "mic_denied")
        recorder.recordErrorAndRecovery(
            category: .media, source: "audio_player", code: "file_missing",
            message: "Audio file missing", recovery: .fallback
        )
        recorder.recordUIEvent(type: .settingsChange, entityType: "settings", entityId: "target_overall")
        _ = await recorder.flushNow()
        let errs = recorder.recentErrorEvents(limit: 10)
        precondition(errs.contains {{ $0.source == "optimistic:study_clip" && !$0.message.contains("secret_xyz") }})
        print("OK")
    }}
}}
"""
        out = compile_and_run_swift(
            tmp_path, "ux_telemetry_probe", swift_code, modules=("IELTSData",), parse_as_library=True, run_timeout=25.0
        )
        assert out.strip() == "OK"

        summary = _obs("obs-summary", db_path)
        ux = summary["ux_telemetry"]
        screens = {s["screen"]: s for s in ux["screen_impressions"]}
        assert screens["dashboard"]["impressions"] == 2
        assert screens["dashboard"]["total_dwell_ms"] == 6000
        assert screens["dashboard"]["avg_dwell_ms"] == pytest.approx(3000.0)
        assert screens["review_reading"]["total_dwell_ms"] == 9000
        assert ux["funnel_transitions"] == {
            "dashboard->practice": 1, "practice->capture": 1, "review->drill": 1, "review->clip_sprint": 1
        }
        assert ux["optimistic_total"] == 3
        assert ux["optimistic_committed"] == 2
        assert ux["optimistic_rolled_back"] == 1
        assert ux["optimistic_rollback_rate"] == pytest.approx(1 / 3, abs=1e-4)
        assert ux["edge_state_counts"] == {"empty_db": 1, "permission_denied": 1}
        assert ux["error_by_category"]["media"] == 1
        assert ux["recovery_by_action"]["fallback"] == 1
        assert ux["settings_change_count"] == 1

        perf = _obs("obs-perf", db_path, None, "--kind", "fluidity")
        fl_metrics = {m["metric_name"]: m for m in perf["by_category"]["fluidity"]}
        assert fl_metrics["optimistic_commit_ms"]["count"] == 2
        assert fl_metrics["optimistic_rollback_ms"]["count"] == 1

    @pytest.mark.requires_macos
    def test_query_cache_tracker_disk_growth_and_p99_perf_metrics(self, tmp_path: Path) -> None:
        db_path = tmp_path / "query_cache_p99.db"
        init_db(db_path, timeout=15.0)

        swift_code = f"""
import Foundation
import IELTSData

@main
struct QueryCachePerfProbe {{
    static func main() async throws {{
        ObsQueryRuntimeTracker.shared.reset()
        let db = try DatabaseManager(path: {json.dumps(str(db_path))})
        let recorder = ObservabilityRecorder(
            database: db, sessionId: "sess-perf-p99", flushBatchSize: 200, flushIntervalSeconds: 60.0
        )

        for i in 1...100 {{
            recorder.recordNavigationLatency(from: "dashboard", to: "review", durationMs: Double(i))
        }}
        recorder.recordViewRender(view: "ListeningReviewView", durationMs: 8.0, minThresholdMs: 16.0)
        recorder.recordViewRender(view: "ListeningReviewView", durationMs: 24.5, minThresholdMs: 16.0)
        recorder.recordScrollHitch(view: "VocabClipsView", durationMs: 41.2)
        recorder.recordDatabaseQuery(operation: "SELECT * FROM practice_logs", durationMs: 1.5)
        recorder.recordDatabaseQuery(operation: "SELECT * FROM study_clips WHERE token='abc'", durationMs: 125.0)
        recorder.recordDatabaseQuery(operation: "saveCaptureDraft", durationMs: 140.0, isTransaction: true)

        ObsQueryRuntimeTracker.shared.recordPreparedStatement(hit: true)
        ObsQueryRuntimeTracker.shared.recordPreparedStatement(hit: true)
        ObsQueryRuntimeTracker.shared.recordPreparedStatement(hit: false)
        ObsQueryRuntimeTracker.shared.recordReadCache(hit: true)
        ObsQueryRuntimeTracker.shared.recordReadCache(hit: true)
        ObsQueryRuntimeTracker.shared.recordReadCache(hit: true)
        ObsQueryRuntimeTracker.shared.recordReadCache(hit: false, eviction: true)
        ObsQueryRuntimeTracker.shared.recordMediaCache(hit: true)

        let qcSnap = ObsQueryRuntimeTracker.shared.snapshot()
        precondition(qcSnap.total_queries == 2 && qcSnap.slow_query_count == 1)
        precondition(qcSnap.total_transactions == 1 && qcSnap.slow_transaction_count == 1)
        precondition(qcSnap.recent_slow_queries.count == 2)
        precondition(!qcSnap.recent_slow_queries.contains {{ $0.sql_preview.contains("abc") }})
        for cache in qcSnap.caches {{
            recorder.recordCacheHitRate(cacheName: cache.cache_name, hits: cache.hits, misses: cache.misses, evictions: cache.evictions)
        }}

        let s1 = RuntimePerfSampler.shared.sampleDatabaseStorage(databasePath: db.databasePath, sessionId: recorder.sessionId)
        recorder.recordPerfSamples(s1.drafts)
        try db.updateSetting(key: "growth_probe", value: String(repeating: "x", count: 8192))
        let s2 = RuntimePerfSampler.shared.sampleDatabaseStorage(databasePath: db.databasePath, sessionId: recorder.sessionId)
        recorder.recordPerfSamples(s2.drafts)
        let cp = try db.checkpointWALPassive()
        recorder.recordWALCheckpoint(result: cp, durationMs: 3.4)

        _ = await recorder.flushNow()
        print("OK")
    }}
}}
"""
        out = compile_and_run_swift(
            tmp_path, "query_cache_perf_probe", swift_code, modules=("IELTSData",), parse_as_library=True, run_timeout=25.0
        )
        assert out.strip() == "OK"

        perf_fl = _obs("obs-perf", db_path, None, "--kind", "fluidity")
        fl_map = {m["metric_name"]: m for m in perf_fl["by_category"]["fluidity"]}
        nav = fl_map["nav_switch_ms"]
        assert (nav["count"], nav["p50"], nav["p95"], nav["p99"]) == (100, 50.0, 95.0, 99.0)
        assert fl_map["view_render_ms"]["count"] == 1
        assert fl_map["scroll_hitch_ms"]["count"] == 1

        perf_db = _obs("obs-perf", db_path, None, "--kind", "database")
        db_map = {m["metric_name"]: m for m in perf_db["by_category"]["database"]}
        assert db_map["db_query_ms"]["count"] == 2
        assert db_map["db_transaction_ms"]["count"] == 1
        assert db_map["db_checkpoint_ms"]["count"] == 1

        perf_cache = _obs("obs-perf", db_path, None, "--kind", "cache")
        c_map = {m["metric_name"]: m for m in perf_cache["by_category"]["cache"]}
        assert c_map["prepared_stmt_hit_rate"]["latest"] == pytest.approx(0.667, abs=0.002)
        assert c_map["read_cache_hit_rate"]["latest"] == pytest.approx(0.75, abs=0.002)
        assert c_map["media_cache_hit_rate"]["latest"] == pytest.approx(1.0, abs=0.001)

    @pytest.mark.requires_macos
    def test_recorder_backpressure_overflow_priority_and_self_health_metrics(self, tmp_path: Path) -> None:
        db_path = tmp_path / "backpressure.db"
        init_db(db_path, timeout=15.0)

        swift_code = f"""
import Foundation
import IELTSData

@main
struct BackpressureProbe {{
    static func main() async throws {{
        let db = try DatabaseManager(path: {json.dumps(str(db_path))})
        let epoch0 = db.currentMutationEpoch
        let recorder = ObservabilityRecorder(
            database: db, sessionId: "sess-bp", flushBatchSize: 50, flushIntervalSeconds: 60.0, maxBufferedItems: 50
        )
        for i in 0..<65 {{
            recorder.recordUIEvent(type: .questionClick, entityType: "question", entityId: "q:\\(i)")
        }}
        _ = await recorder.flushNow()
        let stats = await recorder.stats()
        precondition(stats.dropped_overflow_count > 0, "Expected overflow drops > 0")
        precondition(stats.backpressure_events_count > 0, "Expected backpressure count > 0")
        precondition(stats.total_enqueued_count == 65, "Expected total_enqueued_count == 65, got \\(stats.total_enqueued_count)")
        precondition(stats.peak_buffered_count <= 50)
        precondition(stats.buffered_count == 0 && !stats.is_timer_scheduled)
        precondition(db.currentMutationEpoch == epoch0)
        print("OK")
    }}
}}
"""
        out = compile_and_run_swift(
            tmp_path, "backpressure_probe", swift_code, modules=("IELTSData",), parse_as_library=True, run_timeout=25.0
        )
        assert out.strip() == "OK"

        perf_stab = _obs("obs-perf", db_path, None, "--kind", "stability")
        stab_map = {m["metric_name"]: m for m in perf_stab["by_category"]["stability"]}
        assert "obs_dropped_overflow" in stab_map
        assert "obs_backpressure_count" in stab_map

    @pytest.mark.requires_macos
    def test_obs_slo_evaluation_healthy_warning_critical_and_no_data(self, tmp_path: Path) -> None:
        empty_db = tmp_path / "slo_empty.db"
        init_db(empty_db, timeout=15.0)
        empty_slo = _obs("obs-slo", empty_db)
        assert empty_slo["overall_status"] == "healthy"
        assert empty_slo["no_data_count"] >= 4
        assert empty_slo["critical_count"] == 0

        healthy_db = tmp_path / "slo_healthy.db"
        init_db(healthy_db, timeout=15.0)
        _obs("obs-record-batch", healthy_db, {
            "session_id": "sess-slo-ok",
            "ui_events": [
                {"event_type": "optimistic_update", "entity_type": "study_clip", "entity_id": "1",
                 "meta_json": json.dumps({"action": "note", "outcome": "committed"})},
            ],
            "capture_runs": [
                {"run_id": "r-ok-1", "source_url": "https://ielts.koolearn.com/r/1", "page_kind": "reading",
                 "outcome": "saved", "parse_ms": 8.0, "media_ms": 15.0, "db_ms": 2.0, "anomalies_json": "[]",
                 "attempt_group_id": "ag-ok-1", "parse_source": "api_split"},
            ],
            "perf_samples": [
                {"sample_kind": "launch", "metric_name": "tti_ms", "value": 180.0, "unit": "ms"},
                {"sample_kind": "launch", "metric_name": "warm_resume_ms", "value": 4.2, "unit": "ms"},
                {"sample_kind": "cache", "metric_name": "read_cache_hit_rate", "value": 0.94, "unit": "ratio"},
            ],
            "spans": [
                {"trace_id": "tr_slo_1", "span_id": "sp_slo_1", "name": "dashboard_load", "kind": "view_render",
                 "duration_ms": 9.5, "metric_name": "view_render_ms"},
            ],
        })
        h_slo = _obs("obs-slo", healthy_db)
        assert h_slo["overall_status"] == "healthy"
        assert h_slo["critical_count"] == 0 and h_slo["warning_count"] == 0
        assert h_slo["cache_hit_rates"]["read_cache_hit_rate"] == pytest.approx(0.94, abs=1e-4)
        assert len(h_slo["latency_highlights"]) >= 3

        degraded_db = tmp_path / "slo_degraded.db"
        init_db(degraded_db, timeout=15.0)
        _obs("obs-record-batch", degraded_db, {
            "session_id": "sess-slo-bad",
            "ui_events": [
                {"event_type": "optimistic_update", "entity_type": "study_clip", "entity_id": "1",
                 "meta_json": json.dumps({"action": "note", "outcome": "rolled_back"})},
                {"event_type": "ui_error", "entity_type": "db", "entity_id": "write_fail",
                 "meta_json": json.dumps({"category": "database"})},
            ],
            "capture_runs": [
                {"run_id": "r-bad-1", "source_url": "https://ielts.koolearn.com/r/1", "page_kind": "reading",
                 "outcome": "parse_error", "error_code": "invalid_json", "attempt_group_id": "ag-bad-1"},
                {"run_id": "r-reg-1", "source_url": "https://ielts.koolearn.com/r/2", "page_kind": "writing",
                 "outcome": "upgraded", "richness_before": 250, "richness_after": 90, "attempt_group_id": "ag-bad-2"},
            ],
            "perf_samples": [
                {"sample_kind": "launch", "metric_name": "tti_ms", "value": 920.0, "unit": "ms"},
                {"sample_kind": "fluidity", "metric_name": "hang_ms", "value": 640.0, "unit": "ms"},
                {"sample_kind": "stability", "metric_name": "obs_dropped_overflow", "value": 5.0, "unit": "count"},
            ],
        })
        d_slo = _obs("obs-slo", degraded_db)
        assert d_slo["overall_status"] == "critical"
        assert d_slo["critical_count"] >= 4
        by_id = {c["id"]: c["status"] for c in d_slo["checks"]}
        assert by_id["cold_launch_tti"] == "critical"
        assert by_id["main_thread_fluidity"] == "critical"
        assert by_id["capture_effective_success"] == "critical"
        assert by_id["capture_regressions"] == "critical"
        assert by_id["optimistic_reliability"] == "critical"
        assert by_id["recorder_self_health"] == "critical"
        assert d_slo["dropped_overflow_total"] == 5
        assert d_slo["error_rate"] == pytest.approx(0.5, abs=1e-4)

        for label, outcome in (
            ("dedup_only", "skipped_duplicate"),
            ("dismissed_only", "user_dismissed"),
            ("superseded_only", "cancelled_superseded"),
        ):
            non_effective_db = tmp_path / f"slo_{label}.db"
            init_db(non_effective_db, timeout=15.0)
            _obs("obs-record-batch", non_effective_db, {
                "session_id": f"sess-slo-{label}",
                "capture_runs": [
                    {
                        "run_id": f"r-{label}-1",
                        "source_url": "https://ielts.koolearn.com/r/1",
                        "page_kind": "reading",
                        "outcome": outcome,
                        "anomalies_json": "[]",
                        "attempt_group_id": f"ag-{label}-1",
                    },
                ],
            })
            ne_slo = _obs("obs-slo", non_effective_db)
            assert ne_slo["overall_status"] == "healthy"
            assert ne_slo["critical_count"] == 0 and ne_slo["warning_count"] == 0
            ne_checks = {c["id"]: c for c in ne_slo["checks"]}
            assert ne_checks["capture_effective_success"]["status"] == "no_data"
            assert ne_checks["capture_effective_success"].get("metric_value") is None
            assert ne_checks["capture_regressions"]["status"] == "healthy"

        dismissed_reg_db = tmp_path / "slo_dismissed_regression.db"
        init_db(dismissed_reg_db, timeout=15.0)
        _obs("obs-record-batch", dismissed_reg_db, {
            "session_id": "sess-slo-dismissed-reg",
            "capture_runs": [
                {
                    "run_id": "r-dismissed-reg-1",
                    "source_url": "https://ielts.koolearn.com/r/1",
                    "page_kind": "writing",
                    "outcome": "user_dismissed",
                    "richness_before": 250,
                    "richness_after": 90,
                    "attempt_group_id": "ag-dismissed-reg-1",
                },
            ],
        })
        dr_slo = _obs("obs-slo", dismissed_reg_db)
        dr_checks = {c["id"]: c for c in dr_slo["checks"]}
        assert dr_checks["capture_effective_success"]["status"] == "no_data"
        assert dr_checks["capture_effective_success"].get("metric_value") is None
        assert dr_checks["capture_regressions"]["status"] == "critical"
        assert dr_slo["overall_status"] == "critical"

    @pytest.mark.requires_macos
    def test_v14_inputs_audio_events_speaking_takes_trace_index_skill_isolation_and_no_ttl_slo(
        self, tmp_path: Path
    ) -> None:
        db_path = tmp_path / "v14_observability.db"
        init_db(db_path, timeout=15.0)

        with open_conn(db_path) as conn:
            log_id = int(conn.execute(
                "INSERT INTO practice_logs (practiced_date, skill, test_name, raw_score, band_score) "
                "VALUES ('2026-12-10', 'listening', 'Cambridge 19 Test 1', 32, 7.5);"
            ).lastrowid)
            conn.execute(
                "INSERT INTO practice_materials (log_id, part, title, content_blocks_json) VALUES (?, 1, 'P1', ?);",
                (log_id, json.dumps([{"id": "b1", "label": "Speaker", "text": "Booking line.", "start_sec": 0.0, "end_sec": 30.0}])),
            )
            conn.commit()

        long_note = ("Renewable energy policy discussion: session=keep user=alice. " * 14).strip()
        assert len(long_note) > 600
        _obs("obs-record-batch", db_path, {
            "session_id": "sess-v14",
            "ui_events": [
                {
                    "ts": "2026-12-12T10:00:00.000Z", "event_type": "ui_click",
                    "source": "native", "surface": "review_panel", "control_id": "btn.submit",
                    "trace_id": "tr_v14_idx", "meta_json": json.dumps({"drill_session_id": "ds-999"}),
                },
                {
                    "ts": "2020-01-01T00:00:00.000Z", "event_type": "ui_click",
                    "source": "native", "surface": "legacy_panel", "control_id": "btn.old",
                },
            ],
            "input_events": [
                {
                    "ts": "2026-12-12T10:01:00.000Z", "source": "native", "surface": "clips_editor",
                    "field_name": "note", "action": "submit", "entity_type": "study_clip", "entity_id": "12",
                    "trigger": "save_button", "content_text": long_note, "previous_text": "old note",
                    "outcome": "saved",
                },
            ],
            "audio_spans": [
                # Listening span on log_id
                {
                    "ts": "2026-12-12T10:02:00.000Z", "log_id": log_id, "part_index": 1,
                    "start_sec": 2.0, "end_sec": 12.0, "playback_rate": 1.0, "trigger": "play_button",
                    "skill": "listening", "entity_type": "practice_log", "entity_id": log_id,
                },
                # Speaking span sharing the exact same numeric log_id — must NOT collide with listening heat!
                {
                    "ts": "2026-12-12T10:03:00.000Z", "log_id": log_id, "part_index": 1,
                    "start_sec": 0.0, "end_sec": 20.0, "playback_rate": 1.0, "trigger": "speaking:user_answer",
                    "skill": "speaking", "entity_type": "speaking_session", "entity_id": log_id,
                    "speaking_turn_id": 5, "bar_surface": "turn_bar", "track_kind": "user_answer",
                    "play_session_id": "ps-speak-1", "track_duration_sec": 25.0, "wall_listened_ms": 20000,
                    "end_reason": "pause",
                },
            ],
            "audio_events": [
                {
                    "ts": "2026-12-12T10:03:00.000Z", "play_session_id": "ps-speak-1", "source": "native",
                    "skill": "speaking", "bar_surface": "turn_bar", "entity_type": "speaking_session",
                    "entity_id": log_id, "speaking_turn_id": 5, "track_kind": "user_answer",
                    "action": "scrub_commit", "from_sec": 2.0, "to_sec": 9.5, "was_playing": True,
                },
            ],
            "perf_samples": [
                {"ts": "2026-12-12T10:04:00.000Z", "sample_kind": "launch", "metric_name": "tti_ms", "value": 150.0, "unit": "ms"},
                {"ts": "2020-01-01T00:01:00.000Z", "sample_kind": "launch", "metric_name": "tti_ms", "value": 999.0, "unit": "ms"},
            ],
        })

        # 1. Indexed trace_id lookup (no full-table scan!)
        with open_conn(db_path) as conn:
            plan = " | ".join(
                r[3] for r in conn.execute(
                    "EXPLAIN QUERY PLAN SELECT id FROM obs_ui_events WHERE trace_id = 'tr_v14_idx';"
                ).fetchall()
            )
            assert "idx_obs_ui_events_trace_id" in plan, f"Expected idx_obs_ui_events_trace_id, got: {plan}"

            perf_plan = " | ".join(
                r[3] for r in conn.execute(
                    "EXPLAIN QUERY PLAN "
                    "SELECT session_id, ts, sample_kind, metric_name, value, unit, meta_json "
                    "FROM obs_perf_samples "
                    "WHERE json_valid(meta_json) AND json_extract(meta_json, '$.trace_id') = 'tr_v14_idx' "
                    "ORDER BY ts ASC, id ASC LIMIT 200;"
                ).fetchall()
            )
            assert "SEARCH" in perf_plan and "idx_obs_perf_samples_trace_id" in perf_plan, (
                f"Expected SEARCH with idx_obs_perf_samples_trace_id, got: {perf_plan}"
            )
            assert "USE TEMP B-TREE" not in perf_plan, f"Unexpected TEMP B-TREE for perf trace query: {perf_plan}"

            capture_plan = " | ".join(
                r[3] for r in conn.execute(
                    "EXPLAIN QUERY PLAN "
                    "SELECT session_id, ts, run_id, page_kind, outcome, parse_ms, media_ms, db_ms, meta_json "
                    "FROM obs_capture_runs "
                    "WHERE json_valid(meta_json) AND json_extract(meta_json, '$.trace_id') = 'tr_v14_idx' "
                    "ORDER BY ts ASC, id ASC LIMIT 200;"
                ).fetchall()
            )
            assert "SEARCH" in capture_plan and "idx_obs_capture_runs_trace_id" in capture_plan, (
                f"Expected SEARCH with idx_obs_capture_runs_trace_id, got: {capture_plan}"
            )
            assert "USE TEMP B-TREE" not in capture_plan, f"Unexpected TEMP B-TREE for capture trace query: {capture_plan}"

        ev_by_trace = _obs("obs-events", db_path, None, "--trace-id", "tr_v14_idx")
        assert ev_by_trace["count"] == 1
        assert ev_by_trace["events"][0]["control_id"] == "btn.submit"
        assert ev_by_trace["events"][0]["surface"] == "review_panel"
        assert ev_by_trace["events"][0]["trace_id"] == "tr_v14_idx"

        # 2. obs-inputs returns full >600 char text with SHA-256 hash
        inputs_res = _obs("obs-inputs", db_path, None, "--surface", "clips_editor", "--field-name", "note")
        assert inputs_res["count"] == 1
        inp_row = inputs_res["inputs"][0]
        assert inp_row["content_text"] == long_note
        assert inp_row["previous_text"] == "old note"
        assert inp_row["content_hash"] == hashlib.sha256(long_note.encode("utf-8")).hexdigest()

        # 3. obs-audio-events returns speaking bar interaction with computed delta_sec
        ae_res = _obs("obs-audio-events", db_path, None, "--play-session-id", "ps-speak-1")
        assert ae_res["count"] == 1
        assert ae_res["audio_events"][0]["action"] == "scrub_commit"
        assert ae_res["audio_events"][0]["delta_sec"] == pytest.approx(7.5)
        assert ae_res["audio_events"][0]["was_playing"] is True

        # 4. Default 30d window excludes 2020 rows; --since all includes them; speaking span isolated from listening summary!
        recent_summary = _obs("obs-summary", db_path)
        assert recent_summary["ui_events"]["total_events"] == 1
        assert recent_summary["input_events_count"] == 1
        assert recent_summary["audio_events_count"] == 1
        assert recent_summary["audio_play_spans"]["total_spans"] == 1
        assert recent_summary["audio_play_spans"]["total_played_sec"] == pytest.approx(10.0)
        assert recent_summary["audio_play_spans"]["transcript_block_heat"][0]["total_overlap_sec"] == pytest.approx(10.0)

        all_summary = _obs("obs-summary", db_path, None, "--since", "all")
        assert all_summary["ui_events"]["total_events"] == 2
        recent_perf = _obs("obs-perf", db_path)
        assert recent_perf["total_samples"] == 1
        all_perf = _obs("obs-perf", db_path, None, "--since", "all")
        assert all_perf["total_samples"] == 2

        # 5. No-TTL SLO: even when obs_* rows dominate DB (>95% of rows), sqlite_wal_health stays healthy!
        _obs("obs-record-batch", db_path, {
            "session_id": "sess-bulk",
            "ui_events": [
                {"ts": "2026-12-12T11:00:00.000Z", "event_type": "ui_click", "surface": "s", "control_id": f"c{i}"}
                for i in range(150)
            ],
        })
        slo = _obs("obs-slo", db_path)
        by_id = {c["id"]: c for c in slo["checks"]}
        assert by_id["sqlite_wal_health"]["status"] == "healthy", by_id["sqlite_wal_health"]
        assert "40%" not in by_id["sqlite_wal_health"]["target_summary"]

        # 6. speaking-takes read-only CLI works cleanly
        takes = _obs("speaking-takes", db_path)
        assert takes["count"] == 0 and takes["takes"] == []

    @pytest.mark.requires_macos
    def test_failing_cli_command_exits_nonzero_with_zero_obs_ui_events_writes(self, tmp_path: Path) -> None:
        db_path = tmp_path / "cli_fail_no_db_write.db"
        init_db(db_path)

        # Writable command failing on missing target + read-only command failing on invalid flag
        failing_invocations = [
            (["update-writing-review", "--db", str(db_path), "--id", "999999"], "{}"),
            (["obs-events", "--db", str(db_path), "--nonexistent-flag"], None),
        ]
        for args, raw_input in failing_invocations:
            res = run_cli_raw(args, db_path=db_path, raw_input=raw_input)
            assert res.returncode != 0, f"Expected non-zero exit for {args}, got 0"
            assert res.stdout.strip() == "", f"Failing CLI must not pollute stdout: {res.stdout!r}"
            err_payload = json.loads(res.stderr)
            assert isinstance(err_payload.get("error"), str) and err_payload["error"]

        with open_conn(db_path) as conn:
            ui_event_count = conn.execute("SELECT COUNT(*) FROM obs_ui_events;").fetchone()[0]
            assert ui_event_count == 0, f"Failing CLI commands must not write obs_ui_events rows, found {ui_event_count}"

    def test_trace_id_meta_json_partial_index_plans_and_malformed_rows(self, tmp_path: Path) -> None:
        db_path = tmp_path / "trace_meta_idx_sqlite.db"
        init_db(db_path)

        target_trace = "tr_meta_idx_001"
        with open_conn(db_path) as conn:
            # Insert matching rows, missing trace_id rows, NULL meta_json, and malformed JSON rows
            conn.executemany(
                "INSERT INTO obs_perf_samples (session_id, ts, sample_kind, metric_name, value, unit, meta_json) "
                "VALUES (?, ?, ?, ?, ?, ?, ?);",
                [
                    ("sess-1", "2026-12-12T10:00:02.000Z", "db", "fetch_ms", 12.5, "ms",
                     json.dumps({"trace_id": target_trace, "span_id": "sp_perf_2", "span_name": "perf_late"})),
                    ("sess-1", "2026-12-12T10:00:01.000Z", "db", "fetch_ms", 8.0, "ms",
                     json.dumps({"trace_id": target_trace, "span_id": "sp_perf_1", "span_name": "perf_early"})),
                    ("sess-1", "2026-12-12T10:00:03.000Z", "db", "fetch_ms", 9.0, "ms",
                     json.dumps({"span_id": "sp_no_trace"})),
                    ("sess-1", "2026-12-12T10:00:04.000Z", "db", "fetch_ms", 10.0, "ms", None),
                    ("sess-1", "2026-12-12T10:00:05.000Z", "db", "fetch_ms", 11.0, "ms", "{malformed json"),
                    ("sess-1", "2026-12-12T10:00:06.000Z", "db", "fetch_ms", 13.0, "ms",
                     json.dumps({"trace_id": target_trace + "_other"})),
                ],
            )
            conn.executemany(
                "INSERT INTO obs_capture_runs (run_id, session_id, ts, source_url, page_kind, outcome, parse_ms, media_ms, db_ms, meta_json) "
                "VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?);",
                [
                    ("run-late", "sess-1", "2026-12-12T10:00:02.500Z", "https://ielts.koolearn.com/r2", "reading", "saved", 5.0, 1.0, 2.0,
                     json.dumps({"trace_id": target_trace, "span_id": "sp_cap_2"})),
                    ("run-early", "sess-1", "2026-12-12T10:00:00.500Z", "https://ielts.koolearn.com/r1", "listening", "saved", 3.0, 1.0, 1.0,
                     json.dumps({"trace_id": target_trace, "span_id": "sp_cap_1"})),
                    ("run-no-trace", "sess-1", "2026-12-12T10:00:03.500Z", "https://ielts.koolearn.com/r3", "reading", "saved", 1.0, 0.0, 1.0,
                     json.dumps({"span_id": "sp_cap_missing"})),
                    ("run-null-meta", "sess-1", "2026-12-12T10:00:04.500Z", "https://ielts.koolearn.com/r4", "reading", "saved", 1.0, 0.0, 1.0, None),
                    ("run-bad-json", "sess-1", "2026-12-12T10:00:05.500Z", "https://ielts.koolearn.com/r5", "reading", "saved", 1.0, 0.0, 1.0, "{bad_json"),
                ],
            )
            conn.commit()

            perf_sql = (
                "SELECT session_id, ts, sample_kind, metric_name, value, unit, meta_json "
                "FROM obs_perf_samples "
                "WHERE json_valid(meta_json) AND json_extract(meta_json, '$.trace_id') = ? "
                "ORDER BY ts ASC, id ASC LIMIT ?;"
            )
            capture_sql = (
                "SELECT session_id, ts, run_id, page_kind, outcome, parse_ms, media_ms, db_ms, meta_json "
                "FROM obs_capture_runs "
                "WHERE json_valid(meta_json) AND json_extract(meta_json, '$.trace_id') = ? "
                "ORDER BY ts ASC, id ASC LIMIT ?;"
            )

            perf_plan = " | ".join(r[3] for r in conn.execute("EXPLAIN QUERY PLAN " + perf_sql, (target_trace, 200)).fetchall())
            assert "SEARCH" in perf_plan and "idx_obs_perf_samples_trace_id" in perf_plan, perf_plan
            assert "USE TEMP B-TREE" not in perf_plan, perf_plan

            cap_plan = " | ".join(r[3] for r in conn.execute("EXPLAIN QUERY PLAN " + capture_sql, (target_trace, 200)).fetchall())
            assert "SEARCH" in cap_plan and "idx_obs_capture_runs_trace_id" in cap_plan, cap_plan
            assert "USE TEMP B-TREE" not in cap_plan, cap_plan

            perf_rows = conn.execute(perf_sql, (target_trace, 200)).fetchall()
            assert [r[1] for r in perf_rows] == ["2026-12-12T10:00:01.000Z", "2026-12-12T10:00:02.000Z"]

            cap_rows = conn.execute(capture_sql, (target_trace, 200)).fetchall()
            assert [r[2] for r in cap_rows] == ["run-early", "run-late"]

    @pytest.mark.requires_macos
    def test_obs_trace_cli_handles_malformed_meta_json_missing_trace_id_and_ordering(self, tmp_path: Path) -> None:
        db_path = tmp_path / "obs_trace_malformed_ordering.db"
        init_db(db_path)

        target_trace = "tr_cli_order_001"
        with open_conn(db_path) as conn:
            conn.execute(
                "INSERT INTO obs_ui_events (session_id, ts, event_type, trace_id, meta_json) VALUES (?, ?, ?, ?, ?);",
                ("sess-1", "2026-12-12T10:00:01.500Z", "ui_click", target_trace, json.dumps({"span_id": "sp_ui_1"})),
            )
            conn.executemany(
                "INSERT INTO obs_perf_samples (session_id, ts, sample_kind, metric_name, value, unit, meta_json) "
                "VALUES (?, ?, ?, ?, ?, ?, ?);",
                [
                    ("sess-1", "2026-12-12T10:00:02.000Z", "db", "fetch_ms", 14.0, "ms",
                     json.dumps({"trace_id": target_trace, "span_id": "sp_perf_2", "span_name": "perf_step_2"})),
                    ("sess-1", "2026-12-12T10:00:01.000Z", "db", "fetch_ms", 7.0, "ms",
                     json.dumps({"trace_id": target_trace, "span_id": "sp_perf_1", "span_name": "perf_step_1"})),
                    ("sess-1", "2026-12-12T10:00:03.000Z", "db", "fetch_ms", 5.0, "ms", "{corrupted"),
                    ("sess-1", "2026-12-12T10:00:04.000Z", "db", "fetch_ms", 6.0, "ms", json.dumps({"other": "val"})),
                ],
            )
            conn.executemany(
                "INSERT INTO obs_capture_runs (run_id, session_id, ts, source_url, page_kind, outcome, parse_ms, media_ms, db_ms, meta_json) "
                "VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?);",
                [
                    ("run-2", "sess-1", "2026-12-12T10:00:02.500Z", "https://ielts.koolearn.com/2", "reading", "saved", 4.0, 1.0, 2.0,
                     json.dumps({"trace_id": target_trace, "span_id": "sp_cap_2"})),
                    ("run-1", "sess-1", "2026-12-12T10:00:00.500Z", "https://ielts.koolearn.com/1", "listening", "saved", 2.0, 1.0, 1.0,
                     json.dumps({"trace_id": target_trace, "span_id": "sp_cap_1"})),
                    ("run-bad", "sess-1", "2026-12-12T10:00:03.500Z", "https://ielts.koolearn.com/3", "reading", "saved", 1.0, 0.0, 1.0, "[invalid"),
                    ("run-missing", "sess-1", "2026-12-12T10:00:04.500Z", "https://ielts.koolearn.com/4", "reading", "saved", 1.0, 0.0, 1.0, "{}"),
                ],
            )
            conn.commit()

        timeline = _obs("obs-trace", db_path, None, "--trace-id", target_trace)
        assert timeline["trace_id"] == target_trace
        assert timeline["entry_count"] == 5
        assert [(e["source"], e["name"], e["ts"]) for e in timeline["entries"]] == [
            ("capture_run", "capture:listening", "2026-12-12T10:00:00.500Z"),
            ("perf_sample", "perf_step_1", "2026-12-12T10:00:01.000Z"),
            ("ui_event", "ui_click", "2026-12-12T10:00:01.500Z"),
            ("perf_sample", "perf_step_2", "2026-12-12T10:00:02.000Z"),
            ("capture_run", "capture:reading", "2026-12-12T10:00:02.500Z"),
        ]

        missing_timeline = _obs("obs-trace", db_path, None, "--trace-id", "tr_does_not_exist")
        assert missing_timeline["entry_count"] == 0
        assert missing_timeline["entries"] == []


class TestObservabilityScanConsolidationAndHealthCaching:
    def test_single_pass_ui_and_audio_scan_equivalence_and_source_contracts(self, tmp_path: Path) -> None:
        repo_root = Path(__file__).resolve().parents[1]
        obs_swift = (repo_root / "app" / "Sources" / "Data" / "DatabaseManager+Observability.swift").read_text(encoding="utf-8")
        db_swift = (repo_root / "app" / "Sources" / "Data" / "DatabaseManager.swift").read_text(encoding="utf-8")
        pool_swift = (repo_root / "app" / "Sources" / "Data" / "DatabaseManager+ConnectionPool.swift").read_text(encoding="utf-8")
        diag_swift = (repo_root / "app" / "Sources" / "App" / "DiagnosticsSheetView.swift").read_text(encoding="utf-8")

        assert "idx_obs_audio_spans_skill_ts ON obs_audio_play_spans(skill, ts, log_id, part_index)" in db_swift
        assert "deepHealthCacheTTLNs: UInt64 = 60_000_000_000" in db_swift
        assert "cachedDeepDatabaseHealth" in db_swift
        assert "observabilityWriteEpoch" in db_swift
        assert "observabilityWriteEpoch &+= 1" in pool_swift
        assert "cachedDeepDatabaseHealth = nil" in pool_swift

        summary_start = obs_swift.index("internal func fetchObservabilitySummaryUnlocked(")
        summary_end = obs_swift.index("private struct EntityAgg {", summary_start)
        summary_body = obs_swift[summary_start:summary_end]
        assert summary_body.count("FROM obs_ui_events") == 1, "fetchObservabilitySummaryUnlocked must scan obs_ui_events once"
        assert summary_body.count("FROM obs_audio_play_spans") == 1, "fetchObservabilitySummaryUnlocked must scan obs_audio_play_spans once"
        assert 'tableColumnNamesUnlocked(table: "obs_audio_play_spans"' in summary_body
        assert "entity_type IN ('practice_log', 'review_drill')" in summary_body
        assert '("track_kind != ?", "web_audio")' in summary_body
        assert "log_id > 0 AND part_index > 0" in summary_body
        assert "ObsAudioPlaySpanDraft.coordSpaceAbsolute" in summary_body

        slo_start = obs_swift.index("public func fetchSLOReport(")
        slo_end = obs_swift.index("private func fetchSLOSummaryInputsUnlocked(", slo_start)
        slo_body = obs_swift[slo_start:slo_end]
        assert "fetchDiagnosticsBundle" not in slo_body, "fetchSLOReport must be decoupled from fetchDiagnosticsBundle"
        assert "allowCachedDeepChecks: true" in slo_body
        assert "includeDeepChecks: true" in slo_body
        assert "fetchPerfReportUnlocked(" in slo_body
        assert "fetchCaptureAuditReportUnlocked(" in slo_body

        health_start = obs_swift.index("internal func fetchDatabaseHealthUnlocked(")
        health_end = obs_swift.index("private static func statFileBytes(", health_start)
        health_body = obs_swift[health_start:health_end]
        assert "includeDeepChecks: Bool = true" in health_body
        assert 'quickCheckMsgs = ["skipped"]' in health_body
        assert "PRAGMA data_version;" not in health_body
        assert "refreshExternalDataVersionIfNeeded()" in health_body
        assert "observabilityWriteEpoch" in health_body
        assert "deepHealthCacheTTLNs" in health_body

        assert "fetchDiagnosticsBundle(topLimit: 8)" in diag_swift
        assert "forceRefreshDeepHealth: true" in diag_swift
        assert "diagnostics.deep_health_recheck" in diag_swift

        # Pure-Python SQLite equivalence check: legacy multi-query SQL vs single-pass aggregation
        db_path = tmp_path / "scan_equiv.db"
        init_db(db_path)
        with open_conn(db_path) as conn:
            conn.executemany(
                """
                INSERT INTO obs_ui_events (session_id, ts, event_type, entity_type, entity_id, duration_ms, meta_json)
                VALUES (?, ?, ?, ?, ?, ?, ?);
                """,
                [
                    ("sess-a", "2026-12-10T10:00:00.000Z", "test_open", "listening", "log:1", 100, None),
                    ("sess-a", "2026-12-10T10:05:00.000Z", "test_leave", "", "log:1", 450, None),
                    ("sess-b", "2026-12-10T10:06:00.000Z", "test_leave", None, "log:2", 200, None),
                    ("CLI-1", "2026-12-10T10:07:00.000Z", "question_click", "question", "q:1", 50, None),
                    ("cli-2", "2026-12-10T10:08:00.000Z", "question_click", "question", "q:1", 70, None),
                    ("sess-b", "2026-12-10T10:09:00.000Z", "clip_open", "clip", "clip:9", 30, None),
                    ("sess-b", "2026-12-10T10:10:00.000Z", "clip_recall", "", "clip:9", 80, None),
                ],
            )
            conn.executemany(
                """
                INSERT INTO obs_audio_play_spans (session_id, ts, log_id, part_index, start_sec, end_sec, playback_rate, trigger, skill)
                VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?);
                """,
                [
                    ("sess-a", "2026-12-10T10:01:00.000Z", 1, 1, 10.0, 25.0, 1.0, "play_button", "listening"),
                    ("sess-a", "2026-12-10T10:02:00.000Z", 1, 1, 20.0, 30.0, 1.5, "transcript_click", "listening"),
                    ("sess-b", "2026-12-10T10:03:00.000Z", 2, 2, 5.0, 12.0, 1.25, "play_button", "listening"),
                    ("sess-b", "2026-12-10T10:04:00.000Z", 99, 1, 0.0, 10.0, 1.0, "play_button", "speaking"),
                ],
            )
            conn.commit()

            # Legacy SQL results
            legacy_by_type = dict(conn.execute("SELECT event_type, COUNT(*) FROM obs_ui_events GROUP BY event_type;").fetchall())
            legacy_sessions = conn.execute(
                "SELECT session_id, MIN(ts), MAX(ts), COUNT(*) FROM obs_ui_events "
                "WHERE session_id NOT LIKE 'cli-%' GROUP BY session_id ORDER BY MAX(ts) DESC, session_id ASC;"
            ).fetchall()
            legacy_top_tests = conn.execute(
                """
                SELECT entity_id, COALESCE(NULLIF(MIN(NULLIF(entity_type, '')), ''), 'test'),
                       CASE WHEN SUM(CASE WHEN event_type = 'test_open' THEN 1 ELSE 0 END) > 0
                            THEN SUM(CASE WHEN event_type = 'test_open' THEN 1 ELSE 0 END) ELSE COUNT(*) END AS cnt,
                       SUM(CASE WHEN duration_ms > 0 THEN duration_ms ELSE 0 END) AS total_dur
                FROM obs_ui_events
                WHERE event_type IN ('test_open', 'test_leave') AND entity_id IS NOT NULL AND entity_id != ''
                GROUP BY entity_id ORDER BY cnt DESC, total_dur DESC, entity_id ASC;
                """
            ).fetchall()
            legacy_audio = conn.execute(
                """
                SELECT log_id, part_index, COUNT(*),
                       ROUND(SUM(CASE WHEN end_sec > start_sec THEN (end_sec - start_sec) ELSE 0.0 END), 3),
                       ROUND(AVG(playback_rate), 3)
                FROM obs_audio_play_spans WHERE skill = 'listening'
                GROUP BY log_id, part_index
                ORDER BY COUNT(*) DESC, SUM(CASE WHEN end_sec > start_sec THEN (end_sec - start_sec) ELSE 0.0 END) DESC, log_id ASC, part_index ASC;
                """
            ).fetchall()

            # Single-pass in-memory aggregation matching Swift implementation
            sp_by_type: dict[str, int] = {}
            sp_sessions: dict[str, list[Any]] = {}
            sp_tests: dict[str, list[Any]] = {}
            for sid, ts, ev, et, eid, dur in conn.execute(
                "SELECT session_id, ts, event_type, entity_type, entity_id, duration_ms FROM obs_ui_events;"
            ).fetchall():
                sp_by_type[ev] = sp_by_type.get(ev, 0) + 1
                if not sid.lower().startswith("cli-"):
                    if sid not in sp_sessions:
                        sp_sessions[sid] = [ts, ts, 1]
                    else:
                        sp_sessions[sid][0] = min(sp_sessions[sid][0], ts)
                        sp_sessions[sid][1] = max(sp_sessions[sid][1], ts)
                        sp_sessions[sid][2] += 1
                if ev in ("test_open", "test_leave") and eid:
                    cur = sp_tests.setdefault(eid, [None, 0, 0, 0])
                    if et:
                        cur[0] = et if cur[0] is None else min(cur[0], et)
                    cur[1] += 1
                    if ev == "test_open":
                        cur[2] += 1
                    if dur and dur > 0:
                        cur[3] += dur

            sp_sessions_sorted = sorted(
                [(sid, v[0], v[1], v[2]) for sid, v in sp_sessions.items()],
                key=lambda x: x[0],
            )
            sp_sessions_sorted.sort(key=lambda x: x[2], reverse=True)
            sp_tests_sorted = sorted(
                [
                    (eid, v[0] or "test", v[2] if v[2] > 0 else v[1], v[3])
                    for eid, v in sp_tests.items()
                ],
                key=lambda x: (-x[2], -x[3], x[0]),
            )

            sp_audio: dict[tuple[int, int], list[Any]] = {}
            for lid, part, s_sec, e_sec, rate, _trig in conn.execute(
                "SELECT log_id, part_index, start_sec, end_sec, playback_rate, trigger "
                "FROM obs_audio_play_spans WHERE skill = 'listening';"
            ).fetchall():
                cur = sp_audio.setdefault((lid, part), [0, 0.0, 0.0])
                cur[0] += 1
                cur[1] += max(0.0, e_sec - s_sec)
                cur[2] += rate
            sp_audio_sorted = [
                (k[0], k[1], v[0], round(v[1], 3), round(v[2] / v[0], 3))
                for k, v in sorted(sp_audio.items(), key=lambda kv: (-kv[1][0], -kv[1][1], kv[0][0], kv[0][1]))
            ]

            assert sp_by_type == legacy_by_type
            assert [tuple(r) for r in legacy_sessions] == sp_sessions_sorted
            assert [tuple(r) for r in legacy_top_tests] == sp_tests_sorted
            assert [tuple(r) for r in legacy_audio] == sp_audio_sorted

            # Verify filtered v1500 audio summary query still hits idx_obs_audio_spans_skill_ts
            filtered_plan = " | ".join(
                r[3]
                for r in conn.execute(
                    "EXPLAIN QUERY PLAN "
                    "SELECT log_id, part_index, start_sec, end_sec, playback_rate, trigger, coord_space "
                    "FROM obs_audio_play_spans "
                    "WHERE ts >= ? AND skill = ? AND track_kind != ? "
                    "AND entity_type IN ('practice_log', 'review_drill') AND log_id > 0 AND part_index > 0;",
                    ("2026-12-01T00:00:00.000Z", "listening", "web_audio"),
                ).fetchall()
            )
            assert "idx_obs_audio_spans_skill_ts" in filtered_plan, f"Unexpected audio summary plan: {filtered_plan}"

    @pytest.mark.requires_macos
    def test_swift_summary_bundle_slo_parity_and_deep_health_caching(self, tmp_path: Path) -> None:
        db_path = tmp_path / "swift_obs_consolidation.db"
        init_db(db_path)
        with open_conn(db_path) as conn:
            log_id = int(
                conn.execute(
                    """
                    INSERT INTO practice_logs (skill, practiced_date, test_name, raw_score, band_score)
                    VALUES ('listening', '2026-12-12', '剑18 Test 2', 34, 7.5);
                    """
                ).lastrowid
            )
            conn.execute(
                """
                INSERT INTO practice_materials (log_id, part, title, content_blocks_json)
                VALUES (?, 1, 'Part 1', ?);
                """,
                (
                    log_id,
                    json.dumps([{"id": "b1", "label": "S1", "text": "Welcome to the library orientation.", "start_sec": 10, "end_sec": 25}]),
                ),
            )
            conn.commit()

        probe = f"""
import Foundation
import IELTSData

@main
struct Probe {{
    static func main() throws {{
        let db = try DatabaseManager(path: {json.dumps(str(db_path))})
        defer {{ db.close() }}

        let logId: Int64 = {log_id}
        let ts = ObsTimestamp.nowISO8601()
        _ = try db.insertObservabilityBatch(ObsBatch(
            uiEvents: [
                ObsUIEventDraft(sessionId: "sess-1", ts: ts, rawEventType: "test_open", entityType: "listening", entityId: "log:\\(logId)", durationMs: 120),
                ObsUIEventDraft(sessionId: "sess-1", ts: ts, rawEventType: "test_leave", entityType: "", entityId: "log:\\(logId)", durationMs: 480),
                ObsUIEventDraft(sessionId: "cli-probe", ts: ts, rawEventType: "question_click", entityType: "question", entityId: "q:1", durationMs: 40),
                ObsUIEventDraft(sessionId: "sess-1", ts: ts, rawEventType: "clip_open", entityType: "clip", entityId: "clip:7", durationMs: 90),
                ObsUIEventDraft(sessionId: "sess-1", ts: ts, rawEventType: "drill_session", entityType: "listening", entityId: "d1", metaJSON: #"{{"outcome":"passed"}}"#),
                ObsUIEventDraft(sessionId: "sess-1", ts: ts, rawEventType: "audio_recording", entityType: "speaking", entityId: "r1", metaJSON: #"{{"outcome":"recorded"}}"#),
                ObsUIEventDraft(sessionId: "sess-1", ts: ts, rawEventType: "optimistic_update", entityType: "clip", entityId: "clip:7", metaJSON: #"{{"outcome":"committed"}}"#),
                ObsUIEventDraft(sessionId: "sess-1", ts: ts, rawEventType: "ui_error", entityType: "network", entityId: "e1", metaJSON: #"{{"category":"timeout"}}"#),
            ],
            audioSpans: [
                ObsAudioPlaySpanDraft(sessionId: "sess-1", ts: ts, logId: logId, partIndex: 1, startSec: 12, endSec: 22, playbackRate: 1.25, trigger: "play_button", skill: "listening"),
                ObsAudioPlaySpanDraft(sessionId: "sess-1", ts: ts, logId: logId, partIndex: 1, startSec: 15, endSec: 20, playbackRate: 1.0, trigger: "transcript_click", skill: "listening"),
                ObsAudioPlaySpanDraft(sessionId: "sess-1", ts: ts, logId: logId, partIndex: 1, startSec: 0, endSec: 10, playbackRate: 1.0, trigger: "play_button", skill: "speaking"),
            ],
            captureRuns: [
                ObsCaptureRunDraft(runId: "r-ok", sessionId: "sess-1", ts: ts, sourceUrl: "https://ielts.koolearn.com/a", pageKind: "listening", outcome: .saved, parseMs: 25, mediaMs: 50, dbMs: 10, attemptGroupID: "grp-1", parseSource: "api_json"),
            ]
        ))

        let summary = try db.fetchObservabilitySummary(sinceTS: nil, topLimit: 8)
        let bundle1 = try db.fetchDiagnosticsBundle(topLimit: 8, sinceTS: nil)
        let bundle2 = try db.fetchDiagnosticsBundle(topLimit: 8, sinceTS: nil)
        let bundleForced = try db.fetchDiagnosticsBundle(topLimit: 8, sinceTS: nil, forceRefreshDeepHealth: true)
        let sloDirect = try db.fetchSLOReport(sinceTS: nil)
        let directHealth = try db.fetchDatabaseHealth()

        precondition(summary == bundle1.summary)
        precondition(bundle1.summary.ui_events.total_events == 8)
        precondition(bundle1.summary.ui_events.session_count == 1)
        precondition(bundle1.summary.ui_events.top_tests.first?.count == 1)
        precondition(bundle1.summary.ui_events.top_tests.first?.total_duration_ms == 600)
        precondition(bundle1.summary.audio_play_spans.total_spans == 2)
        precondition(bundle1.summary.audio_play_spans.transcript_block_heat.first?.hit_count == 2)
        precondition(bundle1.summary.review_drills_summary?.session_passed_count == 1)
        precondition(bundle1.summary.ux_telemetry?.optimistic_committed == 1)
        precondition(bundle1.health.quick_check_ok && bundle2.health.quick_check_ok && bundleForced.health.quick_check_ok)
        precondition(bundle1.health.tables == bundle2.health.tables)
        precondition(directHealth.quick_check_ok && directHealth.tables.count == 18)

        // Decoupled fetchSLOReport matches bundle SLO including cached deep-health table stats and ratios
        precondition(sloDirect.overall_status == bundle1.slo.overall_status)
        precondition(sloDirect.error_rate == bundle1.slo.error_rate)
        precondition(sloDirect.optimistic_rollback_rate == bundle1.slo.optimistic_rollback_rate)
        precondition(sloDirect.capture_effective_success_rate == bundle1.slo.capture_effective_success_rate)
        precondition(sloDirect.capture_dedup_rate == bundle1.slo.capture_dedup_rate)
        precondition(sloDirect.obs_row_ratio == bundle1.slo.obs_row_ratio)
        precondition(sloDirect.obs_bytes_ratio == bundle1.slo.obs_bytes_ratio)
        let walCheck = sloDirect.checks.first(where: {{ $0.id == "sqlite_wal_health" }})
        precondition(walCheck?.status == .healthy)
        precondition(walCheck?.sample_count == 18)
        print("OK")
    }}
}}
"""
        out = compile_and_run_swift(
            tmp_path, "obs_consolidation_probe", probe, modules=("IELTSData",), parse_as_library=True, run_timeout=30.0
        )
        assert out.strip() == "OK"

        # Verify fetchSLOReport (obs-slo) surfaces real FK corruption as critical instead of masking it
        with open_conn(db_path) as conn:
            conn.execute("PRAGMA foreign_keys = OFF;")
            conn.execute(
                "INSERT INTO practice_materials (log_id, part, title) VALUES (999999, 1, 'Orphan Material');"
            )
            conn.commit()
        corrupt_slo = _obs("obs-slo", db_path)
        wal_corrupt = next(c for c in corrupt_slo["checks"] if c["id"] == "sqlite_wal_health")
        assert wal_corrupt["status"] == "critical", f"Expected critical SLO status on FK violation: {wal_corrupt}"
        assert "FK 1" in wal_corrupt["observed_summary"], wal_corrupt
        assert corrupt_slo["overall_status"] == "critical"

    @pytest.mark.requires_macos
    def test_obs_summary_cli_read_only_succeeds_on_unmigrated_v1400_db(self, tmp_path: Path) -> None:
        db_path = tmp_path / "unmigrated_v1400_ro.db"
        init_db(db_path)
        with open_conn(db_path) as conn:
            log_id = int(
                conn.execute(
                    """
                    INSERT INTO practice_logs (skill, practiced_date, test_name, raw_score, band_score)
                    VALUES ('listening', '2026-12-24', 'Cambridge 18 Test 4', 33, 7.5);
                    """
                ).lastrowid
            )
            conn.execute(
                """
                INSERT INTO practice_materials (log_id, part, title, content_blocks_json)
                VALUES (?, 2, 'Part 2', ?);
                """,
                (
                    log_id,
                    json.dumps([
                        {"id": "p2-open", "label": "S1", "text": "Opening line.", "start_sec": 0.0, "end_sec": 15.0},
                        {"id": "p2-mid", "label": "S2", "text": "Target segment.", "start_sec": 100.0, "end_sec": 120.0},
                    ]),
                ),
            )
            conn.execute("ALTER TABLE obs_audio_play_spans DROP COLUMN coord_space;")
            conn.executemany(
                """
                INSERT INTO obs_audio_play_spans (
                    session_id, ts, log_id, part_index, start_sec, end_sec, playback_rate, trigger,
                    skill, entity_type, entity_id, bar_surface, track_kind
                ) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?);
                """,
                [
                    ("sess-ro-cli", "2026-12-24T10:00:00.000Z", log_id, 2, 1.0, 9.0, 1.0, "play_button", "listening", "review_drill", 601, "listening_cloze_bar", "listening_slice"),
                    ("sess-ro-cli", "2026-12-24T10:01:00.000Z", log_id, 2, 105.0, 115.0, 1.0, "play_button", "listening", "practice_log", log_id, "listening_main_bar", "listening_part"),
                    ("sess-ro-cli", "2026-12-24T10:02:00.000Z", 0, 0, 2.0, 20.0, 1.0, "web:pause", "listening", "koolearn_web", 9901, "koolearn_web_audio", "web_audio"),
                ],
            )
            conn.execute("UPDATE settings SET value = '14.0' WHERE key = 'schema_version';")
            conn.execute("PRAGMA user_version = 1400;")
            conn.commit()

        summary = _obs("obs-summary", db_path, None, "--since", "all", "--session-id", "sess-ro-cli")
        spans = summary["audio_play_spans"]
        assert spans["total_spans"] == 2
        assert spans["total_played_sec"] == pytest.approx(18.0, abs=1e-3)
        assert len(spans["per_log_part"]) == 1
        assert spans["per_log_part"][0]["log_id"] == log_id
        assert spans["per_log_part"][0]["part_index"] == 2
        assert len(spans["transcript_block_heat"]) == 1
        assert spans["transcript_block_heat"][0]["block_id"] == "p2-mid"
        assert spans["transcript_block_heat"][0]["hit_count"] == 1

        # Strictly read-only CLI must leave v1400 DB untouched without adding coord_space.
        with open_conn(db_path) as conn:
            assert conn.execute("PRAGMA user_version;").fetchone() == (1400,)
            cols = {r[1].lower() for r in conn.execute("PRAGMA table_info(obs_audio_play_spans);").fetchall()}
            assert "coord_space" not in cols
