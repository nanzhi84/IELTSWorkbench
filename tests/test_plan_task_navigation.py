"""Black-box verification of atomic plan-task target parsing & SQLite deep-link resolution.

Exercises ``ielts-cli resolve-plan-target --db <path> --target <target_path>``
against isolated temporary SQLite databases initialized via ``scripts/init_db.py``
(never touching ``data/ielts.db``).
"""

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

from test_design_system_lint import lint_swift_source, strip_swift_comments_and_strings

REPO_ROOT = Path(__file__).resolve().parent.parent
INIT_DB_SCRIPT = REPO_ROOT / "scripts" / "init_db.py"
CLI_BIN = REPO_ROOT / "app" / ".build" / "debug" / "ielts-cli"
DASHBOARD_VIEW_SWIFT = REPO_ROOT / "app" / "Sources" / "Views" / "Dashboard" / "DashboardView.swift"


def _run_init_db(db_path: Path) -> None:
    assert INIT_DB_SCRIPT.exists(), f"Missing initializer: {INIT_DB_SCRIPT}"
    env = os.environ.copy()
    env["IELTS_DB_PATH"] = str(db_path)
    res = subprocess.run(
        [sys.executable, str(INIT_DB_SCRIPT)],
        cwd=str(REPO_ROOT),
        env=env,
        capture_output=True,
        text=True,
        timeout=20,
    )
    assert res.returncode == 0, f"init_db.py failed:\n{res.stdout}\n{res.stderr}"


def _resolve_plan_target(db_path: Path, target: str) -> dict[str, Any]:
    assert CLI_BIN.exists(), f"ielts-cli binary not built: {CLI_BIN}"
    env = os.environ.copy()
    env["IELTS_DB_PATH"] = str(db_path)
    res = subprocess.run(
        [
            str(CLI_BIN),
            "resolve-plan-target",
            "--db",
            str(db_path),
            "--target",
            target,
        ],
        cwd=str(REPO_ROOT),
        env=env,
        capture_output=True,
        text=True,
        timeout=20,
    )
    assert res.returncode == 0, (
        f"ielts-cli resolve-plan-target failed (rc={res.returncode}) for target={target!r}\n"
        f"stdout: {res.stdout}\nstderr: {res.stderr}"
    )
    return json.loads(res.stdout)


def _seed_navigation_db(db_path: Path) -> dict[str, int]:
    """Creates an isolated SQLite DB mirroring real per-part, full-test, writing & speaking records."""
    _run_init_db(db_path)
    ids: dict[str, int] = {}

    conn = sqlite3.connect(str(db_path), timeout=5.0)
    try:
        conn.execute("PRAGMA foreign_keys = ON;")

        # --- Reading: Cam 16 Test 1 stored as 3 per-passage logs ---
        reading_specs = [
            ("r_p1", "2026-12-04", "剑16 Test 1 Passage 1", 1, 12, 13, [(10, "locator_miss")]),
            ("r_p2", "2026-12-05", "剑16 Test 1 Passage 2", 2, 6, 13, [(15, "paraphrase_miss"), (22, "time_out")]),
            ("r_p3", "2026-12-05", "剑16 Test 1 Passage 3", 3, 11, 14, [(31, "detail_trap")]),
        ]
        for key, dt, name, part, raw, total, errs in reading_specs:
            log_id = int(
                conn.execute(
                    """
                    INSERT INTO practice_logs (
                        practiced_date, skill, source_site, test_name, raw_score, band_score, total_questions
                    )
                    VALUES (?, 'reading', 'koolearn', ?, ?, NULL, ?);
                    """,
                    (dt, name, raw, total),
                ).lastrowid
            )
            ids[key] = log_id
            for q_num, err in errs:
                conn.execute(
                    """
                    INSERT INTO question_items (
                        log_id, q_num, part, user_answer, correct_answer,
                        is_correct, is_guessed, auto_error_type, agy_error_type
                    )
                    VALUES (?, ?, ?, 'A', 'B', 0, 0, ?, ?);
                    """,
                    (log_id, q_num, part, err, err),
                )

        # --- Listening: Cam 16 Test 1 stored as 4 per-part logs ---
        listening_specs = [
            ("l_p1", "2026-12-05", "剑16 Test 1 Part 1", 1, 5, [(4, "spelling_form")]),
            ("l_p2", "2026-12-05", "剑16 Test 1 Part 2", 2, 4, [(17, "lost_track"), (18, "distractor_trap")]),
            ("l_p3", "2026-12-05", "剑16 Test 1 Part 3", 3, 1, [(24, "paraphrase_miss"), (25, "lost_track")]),
            ("l_p4", "2026-12-05", "剑16 Test 1 Part 4", 4, 4, [(35, "lost_track"), (38, "spelling_form")]),
        ]
        for key, dt, name, part, raw, errs in listening_specs:
            log_id = int(
                conn.execute(
                    """
                    INSERT INTO practice_logs (
                        practiced_date, skill, source_site, test_name, raw_score, band_score, total_questions
                    )
                    VALUES (?, 'listening', 'koolearn', ?, ?, NULL, 10);
                    """,
                    (dt, name, raw),
                ).lastrowid
            )
            ids[key] = log_id
            for q_num, err in errs:
                conn.execute(
                    """
                    INSERT INTO question_items (
                        log_id, q_num, part, user_answer, correct_answer,
                        is_correct, is_guessed, auto_error_type, agy_error_type
                    )
                    VALUES (?, ?, ?, 'x', 'y', 0, 0, ?, ?);
                    """,
                    (log_id, q_num, part, err, err),
                )

        # --- Listening: Cam 17 Test 2 stored as a single full-test (4-part) log ---
        l_full_id = int(
            conn.execute(
                """
                INSERT INTO practice_logs (
                    practiced_date, skill, source_site, test_name, raw_score, band_score, total_questions
                )
                VALUES ('2026-12-06', 'listening', 'koolearn', '剑17 Test 2', 26, 6.5, 40);
                """
            ).lastrowid
        )
        ids["l_c17_full"] = l_full_id
        for q_num, part, err in ((5, 1, "missed_blank"), (23, 3, "vocab_blocker"), (36, 4, "spelling_form")):
            conn.execute(
                """
                INSERT INTO question_items (
                    log_id, q_num, part, user_answer, correct_answer,
                    is_correct, is_guessed, auto_error_type, agy_error_type
                )
                VALUES (?, ?, ?, 'wrong', 'right', 0, 0, ?, ?);
                """,
                (l_full_id, q_num, part, err, err),
            )

        # --- Writing: Cam 16 Test 1 Task 1 (graded) + Task 2 (submitted) ---
        w_t1_id = int(
            conn.execute(
                """
                INSERT INTO writing_submissions (
                    task_type, test_name, prompt_text, essay_text, word_count,
                    duration_sec, status, band_overall
                )
                VALUES (
                    'task1', '剑16 Test 1 Task 1', 'Charts prompt', 'Task 1 essay body',
                    160, 1020, 'graded', 5.0
                );
                """
            ).lastrowid
        )
        ids["w_t1"] = w_t1_id
        ids["w_t1_log"] = int(
            conn.execute(
                """
                INSERT INTO practice_logs (
                    practiced_date, skill, source_site, test_name, band_score, writing_submission_id
                )
                VALUES ('2026-12-05', 'writing', 'koolearn', '剑16 Test 1 Task 1', 5.0, ?);
                """,
                (w_t1_id,),
            ).lastrowid
        )

        w_t2_id = int(
            conn.execute(
                """
                INSERT INTO writing_submissions (
                    task_type, test_name, prompt_text, essay_text, word_count,
                    duration_sec, status, band_overall
                )
                VALUES (
                    'task2', '剑16 Test 1 Task 2', 'History of houses prompt', 'Task 2 essay body',
                    272, 2340, 'submitted', NULL
                );
                """
            ).lastrowid
        )
        ids["w_t2"] = w_t2_id

        # --- Speaking: 2 sessions ---
        s1_id = int(
            conn.execute(
                """
                INSERT INTO speaking_sessions (
                    practiced_date, topic_title, duration_min, band_overall,
                    fc_score, lr_score, gra_score, p_score
                )
                VALUES ('2026-12-05', 'Hometown & Daily Routine', 14, 6.0, 6.0, 5.5, 5.5, 6.0);
                """
            ).lastrowid
        )
        ids["s1"] = s1_id
        ids["s1_log"] = int(
            conn.execute(
                """
                INSERT INTO practice_logs (
                    practiced_date, skill, source_site, test_name, band_score, speaking_session_id
                )
                VALUES ('2026-12-05', 'speaking', 'agy_voice', 'Hometown & Daily Routine', 6.0, ?);
                """,
                (s1_id,),
            ).lastrowid
        )

        s2_id = int(
            conn.execute(
                """
                INSERT INTO speaking_sessions (
                    practiced_date, topic_title, duration_min, band_overall,
                    fc_score, lr_score, gra_score, p_score
                )
                VALUES ('2026-12-06', 'Urban Green Spaces', 15, 6.5, 6.5, 6.0, 6.0, 6.5);
                """
            ).lastrowid
        )
        ids["s2"] = s2_id

        conn.commit()
    finally:
        conn.close()

    return ids


class TestNonJumpableAndClipsTargets:
    @pytest.mark.parametrize(
        "raw_target",
        [
            "",
            "   ",
            "none",
            "NONE",
            "agy",
            "agy:speaking",
            "agy:voice_mock",
            "https://example.com/ielts/practice/listen/",
            "http://example.com/malicious",
            "https://evil-koolearn.com/ielts/practice/listen/",
            "ftp://liuxue.koolearn.com/ielts/practice/listen/",
            "unknown:listening",
            "not-a-valid-target",
        ],
    )
    def test_agy_empty_external_and_invalid_targets_are_non_jumpable(
        self, tmp_path: Path, raw_target: str
    ) -> None:
        db_path = tmp_path / "empty.db"
        _run_init_db(db_path)

        result = _resolve_plan_target(db_path, raw_target)
        assert result["kind"] == "none"
        assert result["is_jumpable"] is False
        assert result.get("review") is None
        assert result.get("practice") is None

    @pytest.mark.parametrize("raw_target", ["clips", "clips:unmastered", "clips?skill=reading"])
    def test_clips_targets_resolve_to_clips_tab(self, tmp_path: Path, raw_target: str) -> None:
        db_path = tmp_path / "empty.db"
        _run_init_db(db_path)

        result = _resolve_plan_target(db_path, raw_target)
        assert result["kind"] == "clips"
        assert result["is_jumpable"] is True
        assert result.get("review") is None
        assert result.get("practice") is None


class TestPracticeTargetResolution:
    def test_canonical_cambridge_writing_maps_to_cambridge_write_catalog(self, tmp_path: Path) -> None:
        db_path = tmp_path / "practice.db"
        _run_init_db(db_path)

        res = _resolve_plan_target(db_path, "practice:writing?entry=cambridge&book=16&test=1&task=2")
        assert res["kind"] == "practice"
        assert res["is_jumpable"] is True
        assert res.get("review") is None

        practice = res["practice"]
        assert practice["skill"] == "writing"
        assert practice["entry"] == "cambridge"
        assert practice["path"] == "/ielts/practice/write/"
        assert practice["book"] == 16
        assert practice["test"] == 1
        assert practice["task"] == 2

    def test_canonical_listening_reading_mock_and_zhenjing_entries(self, tmp_path: Path) -> None:
        db_path = tmp_path / "practice.db"
        _run_init_db(db_path)

        listening = _resolve_plan_target(db_path, "practice:listening?entry=cambridge&book=16&test=2")
        assert listening["kind"] == "practice"
        assert listening["is_jumpable"] is True
        assert listening["practice"]["skill"] == "listening"
        assert listening["practice"]["entry"] == "cambridge"
        assert listening["practice"]["path"] == "/ielts/practice/listen/"
        assert listening["practice"]["book"] == 16
        assert listening["practice"]["test"] == 2
        assert listening["practice"].get("task") is None

        reading = _resolve_plan_target(db_path, "practice:reading?entry=cambridge&book=16&test=2")
        assert reading["kind"] == "practice"
        assert reading["is_jumpable"] is True
        assert reading["practice"]["skill"] == "reading"
        assert reading["practice"]["entry"] == "cambridge"
        assert reading["practice"]["path"] == "/ielts/practice/read/"
        assert reading["practice"]["book"] == 16
        assert reading["practice"]["test"] == 2

        mock = _resolve_plan_target(db_path, "practice:listening?entry=mock&book=18&test=4")
        assert mock["kind"] == "practice"
        assert mock["is_jumpable"] is True
        assert mock["practice"]["entry"] == "mock"
        assert mock["practice"]["path"] == "/ielts/newmock/"
        assert mock["practice"]["book"] == 18
        assert mock["practice"]["test"] == 4

        zhenjing = _resolve_plan_target(db_path, "practice:writing?entry=zhenjing")
        assert zhenjing["kind"] == "practice"
        assert zhenjing["is_jumpable"] is True
        assert zhenjing["practice"]["entry"] == "zhenjing"
        assert zhenjing["practice"]["path"] == "/ielts/practice/practical/write/"

    def test_legacy_koolearn_paths_and_allowlisted_urls_remain_compatible(self, tmp_path: Path) -> None:
        db_path = tmp_path / "legacy_practice.db"
        _run_init_db(db_path)

        cases = [
            ("/ielts/practice/listen/", "cambridge", {"/ielts/practice/listen/"}),
            ("/ielts/practice/read/", "cambridge", {"/ielts/practice/read/"}),
            ("/ielts/practice/write/", "cambridge", {"/ielts/practice/write/"}),
            ("/ielts/practice/practical/write/", "zhenjing", {"/ielts/practice/practical/write/"}),
            ("/ielts/newmock/", "mock", {"/ielts/newmock/"}),
            (
                "https://liuxue.koolearn.com/ielts/practice/write/",
                "cambridge",
                {"/ielts/practice/write/", "https://liuxue.koolearn.com/ielts/practice/write/"},
            ),
            (
                "https://ielts.koolearn.com/ielts/practice/listen/",
                "cambridge",
                {"/ielts/practice/listen/", "https://ielts.koolearn.com/ielts/practice/listen/"},
            ),
        ]
        for raw, expected_entry, allowed_paths in cases:
            res = _resolve_plan_target(db_path, raw)
            assert res["kind"] == "practice", f"Expected practice for {raw!r}, got {res}"
            assert res["is_jumpable"] is True
            assert res["practice"]["entry"] == expected_entry
            assert res["practice"]["path"] in allowed_paths


class TestReviewTargetResolution:
    def test_explicit_log_id_resolves_exact_record_and_clears_error_filter(self, tmp_path: Path) -> None:
        db_path = tmp_path / "nav.db"
        ids = _seed_navigation_db(db_path)

        res = _resolve_plan_target(
            db_path,
            f"review:listening?log_id={ids['l_p2']}&test=%E5%89%9116%20Test%201&part=2",
        )
        assert res["kind"] == "review"
        assert res["is_jumpable"] is True
        assert res.get("practice") is None

        rev = res["review"]
        assert rev["skill"] == "listening"
        assert rev["record_id"] == ids["l_p2"]
        assert rev["preferred_part"] == 2
        assert rev.get("error_filter") is None
        assert rev["clears_error_filter"] is True
        assert rev["found"] is True

    def test_test_and_part_resolve_both_percent_encoded_and_raw_cjk_names(self, tmp_path: Path) -> None:
        db_path = tmp_path / "nav.db"
        ids = _seed_navigation_db(db_path)

        # Percent-encoded test name + part=2 -> Cam 16 Test 1 Passage 2
        encoded = _resolve_plan_target(db_path, "review:reading?test=%E5%89%9116%20Test%201&part=2")
        assert encoded["kind"] == "review"
        assert encoded["is_jumpable"] is True
        assert encoded["review"]["skill"] == "reading"
        assert encoded["review"]["record_id"] == ids["r_p2"]
        assert encoded["review"]["preferred_part"] == 2
        assert encoded["review"]["clears_error_filter"] is True
        assert encoded["review"]["found"] is True

        # Raw CJK + spaces ("剑雅 16 Test 1") + part=4 -> Cam 16 Test 1 Part 4
        raw_cjk = _resolve_plan_target(db_path, "review:listening?test=剑雅 16 Test 1&part=4")
        assert raw_cjk["kind"] == "review"
        assert raw_cjk["is_jumpable"] is True
        assert raw_cjk["review"]["skill"] == "listening"
        assert raw_cjk["review"]["record_id"] == ids["l_p4"]
        assert raw_cjk["review"]["preferred_part"] == 4
        assert raw_cjk["review"]["clears_error_filter"] is True
        assert raw_cjk["review"]["found"] is True

        # Multi-part full-test log ("剑17 Test 2") + part=3 -> full log with preferred_part=3
        full_test = _resolve_plan_target(db_path, "review:listening?test=剑17 Test 2&part=3")
        assert full_test["kind"] == "review"
        assert full_test["review"]["record_id"] == ids["l_c17_full"]
        assert full_test["review"]["preferred_part"] == 3
        assert full_test["review"]["found"] is True

    def test_test_only_and_legacy_error_filter_semantics(self, tmp_path: Path) -> None:
        db_path = tmp_path / "nav.db"
        ids = _seed_navigation_db(db_path)

        # test-only matches Cam 16 Test 1 reading (earliest passage) and clears error filter
        test_only = _resolve_plan_target(db_path, "review:reading?test=剑16 Test 1")
        assert test_only["kind"] == "review"
        assert test_only["review"]["found"] is True
        assert test_only["review"]["record_id"] in {ids["r_p1"], ids["r_p2"], ids["r_p3"]}
        assert test_only["review"].get("error_filter") is None
        assert test_only["review"]["clears_error_filter"] is True

        # test + error narrows to the passage in that test carrying that error
        test_with_err = _resolve_plan_target(db_path, "review:reading?test=剑16 Test 1&error=detail_trap")
        assert test_with_err["review"]["record_id"] == ids["r_p3"]
        assert test_with_err["review"]["error_filter"] == "detail_trap"
        assert test_with_err["review"]["clears_error_filter"] is False
        assert test_with_err["review"]["found"] is True

        # legacy ?error= only resolves first log containing that error without clearing filter
        legacy_err = _resolve_plan_target(db_path, "review:listening?error=paraphrase_miss")
        assert legacy_err["kind"] == "review"
        assert legacy_err["review"]["skill"] == "listening"
        assert legacy_err["review"]["record_id"] == ids["l_p3"]
        assert legacy_err["review"]["error_filter"] == "paraphrase_miss"
        assert legacy_err["review"]["clears_error_filter"] is False
        assert legacy_err["review"]["found"] is True

    def test_skill_mismatch_on_explicit_log_id_falls_back_to_test_and_part(self, tmp_path: Path) -> None:
        db_path = tmp_path / "nav.db"
        ids = _seed_navigation_db(db_path)

        # Passing a listening log_id under review:reading must NOT bind to the listening log
        res = _resolve_plan_target(
            db_path,
            f"review:reading?log_id={ids['l_p2']}&test=%E5%89%9116%20Test%201&part=2",
        )
        assert res["review"]["skill"] == "reading"
        assert res["review"]["record_id"] == ids["r_p2"]
        assert res["review"]["found"] is True

    def test_writing_and_speaking_review_resolution(self, tmp_path: Path) -> None:
        db_path = tmp_path / "nav.db"
        ids = _seed_navigation_db(db_path)

        # Writing by explicit submission_id
        w_sub = _resolve_plan_target(db_path, f"review:writing?submission_id={ids['w_t1']}")
        assert w_sub["kind"] == "review"
        assert w_sub["review"]["skill"] == "writing"
        assert w_sub["review"]["record_id"] == ids["w_t1"]
        assert w_sub["review"]["found"] is True

        # Writing by log_id -> follows writing_submission_id
        w_log = _resolve_plan_target(db_path, f"review:writing?log_id={ids['w_t1_log']}")
        assert w_log["review"]["skill"] == "writing"
        assert w_log["review"]["record_id"] == ids["w_t1"]
        assert w_log["review"]["found"] is True

        # Writing by test + task=2
        w_task2 = _resolve_plan_target(db_path, "review:writing?test=剑雅 16 Test 1&task=2")
        assert w_task2["review"]["skill"] == "writing"
        assert w_task2["review"]["record_id"] == ids["w_t2"]
        assert w_task2["review"]["found"] is True

        # Speaking by explicit session_id
        s_sess = _resolve_plan_target(db_path, f"review:speaking?session_id={ids['s1']}")
        assert s_sess["kind"] == "review"
        assert s_sess["review"]["skill"] == "speaking"
        assert s_sess["review"]["record_id"] == ids["s1"]
        assert s_sess["review"]["found"] is True

        # Speaking by topic/test title
        s_topic = _resolve_plan_target(db_path, "review:speaking?test=Urban Green Spaces")
        assert s_topic["review"]["skill"] == "speaking"
        assert s_topic["review"]["record_id"] == ids["s2"]
        assert s_topic["review"]["found"] is True

    def test_review_skill_aliases_normalize_to_canonical_skills(self, tmp_path: Path) -> None:
        db_path = tmp_path / "nav.db"
        ids = _seed_navigation_db(db_path)

        for target, expected_skill, expected_id in (
            (f"review:listen?log_id={ids['l_p1']}", "listening", ids["l_p1"]),
            (f"review:read?log_id={ids['r_p1']}", "reading", ids["r_p1"]),
            (f"review:write?submission_id={ids['w_t1']}", "writing", ids["w_t1"]),
            (f"review:speak?session_id={ids['s1']}", "speaking", ids["s1"]),
        ):
            res = _resolve_plan_target(db_path, target)
            assert res["kind"] == "review"
            assert res["is_jumpable"] is True
            assert res["review"]["skill"] == expected_skill
            assert res["review"]["record_id"] == expected_id
            assert res["review"]["found"] is True

    def test_missing_review_records_fallback_gracefully_with_found_false(self, tmp_path: Path) -> None:
        empty_db = tmp_path / "empty_review.db"
        _run_init_db(empty_db)

        for target, expected_skill in (
            ("review:listening?log_id=999999", "listening"),
            ("review:reading?test=%E5%89%9199%20Test%204&part=2", "reading"),
            ("review:writing?submission_id=999999", "writing"),
            ("review:speaking?session_id=999999", "speaking"),
        ):
            res = _resolve_plan_target(empty_db, target)
            assert res["kind"] == "review"
            assert res["is_jumpable"] is True
            assert res["review"]["skill"] == expected_skill
            assert res["review"]["found"] is False
            assert res["review"].get("record_id") is None

    def test_six_atomic_cam16_plan_targets_resolve_deterministically(self, tmp_path: Path) -> None:
        db_path = tmp_path / "nav.db"
        ids = _seed_navigation_db(db_path)

        # 1. AGY Speaking mock -> non-jumpable
        t1 = _resolve_plan_target(db_path, "")
        assert t1["kind"] == "none" and t1["is_jumpable"] is False

        # 2. Cam 16 Test 1 Task 2 Writing practice -> Cambridge writing catalog
        t2 = _resolve_plan_target(db_path, "practice:writing?entry=cambridge&book=16&test=1&task=2")
        assert t2["kind"] == "practice"
        assert t2["practice"]["path"] == "/ielts/practice/write/"
        assert (t2["practice"]["book"], t2["practice"]["test"], t2["practice"]["task"]) == (16, 1, 2)

        # 3. Cam 16 Test 1 Listening review -> Part 2 log without error lock
        t3 = _resolve_plan_target(
            db_path, f"review:listening?log_id={ids['l_p2']}&test=%E5%89%9116%20Test%201&part=2"
        )
        assert t3["kind"] == "review"
        assert t3["review"]["record_id"] == ids["l_p2"]
        assert t3["review"]["clears_error_filter"] is True

        # 4. Cam 16 Test 2 Listening practice
        t4 = _resolve_plan_target(db_path, "practice:listening?entry=cambridge&book=16&test=2")
        assert t4["kind"] == "practice"
        assert t4["practice"]["path"] == "/ielts/practice/listen/"

        # 5. Cam 16 Test 1 Reading review -> Passage 2 log without error lock
        t5 = _resolve_plan_target(
            db_path, f"review:reading?log_id={ids['r_p2']}&test=%E5%89%9116%20Test%201&part=2"
        )
        assert t5["kind"] == "review"
        assert t5["review"]["record_id"] == ids["r_p2"]
        assert t5["review"]["clears_error_filter"] is True

        # 6. Cam 16 Test 2 Reading practice
        t6 = _resolve_plan_target(db_path, "practice:reading?entry=cambridge&book=16&test=2")
        assert t6["kind"] == "practice"
        assert t6["practice"]["path"] == "/ielts/practice/read/"


class TestDashboardMinimalStudyPlanContract:
    """Regression contracts ensuring DashboardView keeps the study plan minimal and directly jumpable."""

    def test_dashboard_omits_plan_diagnosis_summary_and_task_detail_clutter(self) -> None:
        raw = DASHBOARD_VIEW_SWIFT.read_text(encoding="utf-8")
        code = strip_swift_comments_and_strings(raw)

        assert "PlanDiagnosisSummaryView" not in code, (
            "DashboardView must not render legacy top diagnosis_summary prose blocks"
        )
        assert "diagnosisSummary" not in code
        assert "topWeaknessesJson" not in code
        assert "task.detail" not in code, "PlanTaskRow must not render redundant task.detail subtitles"
        assert "PlanTextMetrics" not in code
        assert '"展开"' not in raw and '"收起"' not in raw, (
            "DashboardView plan column must stay flat without expand/collapse toggles"
        )

    def test_plan_task_row_supports_direct_jump_and_toggle_with_equatable_conformance(self) -> None:
        raw = DASHBOARD_VIEW_SWIFT.read_text(encoding="utf-8")
        code = strip_swift_comments_and_strings(raw)

        row_match = re.search(r"\bprivate\s+struct\s+PlanTaskRow\s*:\s*View\s*,\s*Equatable\b", code)
        assert row_match is not None, "PlanTaskRow must preserve Equatable conformance"
        row_code = code[row_match.start() :]

        assert re.search(r"PlanTaskRow\s*\([\s\S]{0,400}?\)\s*\.equatable\(\)", code), (
            "PlanTaskRow must use .equatable() to avoid redundant Dashboard redraws"
        )
        assert "onToggle()" in row_code, "PlanTaskRow must preserve task completion toggle"
        assert "onNavigate(trimmedTargetPath)" in row_code, (
            "PlanTaskRow must navigate directly on click for jumpable tasks"
        )
        assert "if isJumpable" in row_code and ".arrowRight5" in row_code, (
            "Jump arrow must remain gated by isJumpable so AGY tasks never show a jump arrow"
        )
        assert ".intentReveal(" in row_code, "Jump arrow must remain intent-revealed"

    def test_dashboard_view_passes_design_system_lint_with_zero_violations(self) -> None:
        raw = DASHBOARD_VIEW_SWIFT.read_text(encoding="utf-8")
        rel = str(DASHBOARD_VIEW_SWIFT.relative_to(REPO_ROOT))
        violations = lint_swift_source(raw, rel)
        assert violations == [], "\n".join(v.format() for v in violations)
