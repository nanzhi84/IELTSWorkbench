"""Black-box verification of atomic plan-task target parsing & SQLite deep-link resolution.

Exercises ``ielts-cli resolve-plan-target --db <path> --target <target_path>``
against isolated temporary SQLite databases initialized via ``scripts/init_db.py``.
"""

from __future__ import annotations

import re
from pathlib import Path
from typing import Any

import pytest

from conftest import VIEWS_DIR, init_db, open_conn, run_cli_json
from test_design_system_lint import strip_swift_comments_and_strings

DASHBOARD_VIEW_SWIFT = VIEWS_DIR / "Dashboard" / "DashboardView.swift"


def _resolve_plan_target(db_path: Path, target: str) -> dict[str, Any]:
    return run_cli_json(["resolve-plan-target", "--db", str(db_path), "--target", target], db_path=db_path)


def _seed_navigation_db(db_path: Path) -> dict[str, int]:
    """Creates an isolated SQLite DB mirroring real per-part, full-test, writing & speaking records."""
    init_db(db_path)
    ids: dict[str, int] = {}

    with open_conn(db_path) as conn:
        def insert_obj(
            key: str, dt: str, skill: str, name: str, raw: int, band: float | None, total: int, errs: list[tuple[int, int, str]]
        ) -> None:
            log_id = int(conn.execute(
                "INSERT INTO practice_logs (practiced_date, skill, source_site, test_name, raw_score, band_score, total_questions) "
                "VALUES (?, ?, 'koolearn', ?, ?, ?, ?);",
                (dt, skill, name, raw, band, total),
            ).lastrowid)
            ids[key] = log_id
            conn.executemany(
                "INSERT INTO question_items (log_id, q_num, part, user_answer, correct_answer, is_correct, "
                "is_guessed, auto_error_type, agy_error_type) "
                "VALUES (?, ?, ?, 'A', 'B', 0, 0, ?, ?);",
                [(log_id, q, part, err, err) for q, part, err in errs],
            )

        for key, dt, name, part, raw, total, errs in (
            ("r_p1", "2026-12-04", "剑16 Test 1 Passage 1", 1, 12, 13, [(10, 1, "locator_miss")]),
            ("r_p2", "2026-12-05", "剑16 Test 1 Passage 2", 2, 6, 13, [(15, 2, "paraphrase_miss"), (22, 2, "time_out")]),
            ("r_p3", "2026-12-05", "剑16 Test 1 Passage 3", 3, 11, 14, [(31, 3, "detail_trap")]),
        ):
            insert_obj(key, dt, "reading", name, raw, None, total, errs)

        for key, dt, name, part, raw, errs in (
            ("l_p1", "2026-12-05", "剑16 Test 1 Part 1", 1, 5, [(4, 1, "spelling_form")]),
            ("l_p2", "2026-12-05", "剑16 Test 1 Part 2", 2, 4, [(17, 2, "lost_track"), (18, 2, "distractor_trap")]),
            ("l_p3", "2026-12-05", "剑16 Test 1 Part 3", 3, 1, [(24, 3, "paraphrase_miss"), (25, 3, "lost_track")]),
            ("l_p4", "2026-12-05", "剑16 Test 1 Part 4", 4, 4, [(35, 4, "lost_track"), (38, 4, "spelling_form")]),
        ):
            insert_obj(key, dt, "listening", name, raw, None, 10, errs)

        insert_obj(
            "l_c17_full", "2026-12-06", "listening", "剑17 Test 2", 26, 6.5, 40,
            [(5, 1, "missed_blank"), (23, 3, "vocab_blocker"), (36, 4, "spelling_form")],
        )

        # Writing: Cam 16 Test 1 Task 1 (graded) + Task 2 (submitted)
        ids["w_t1"] = int(conn.execute(
            "INSERT INTO writing_submissions (task_type, test_name, prompt_text, essay_text, word_count, "
            "duration_sec, status, band_overall) "
            "VALUES ('task1', '剑16 Test 1 Task 1', 'Charts prompt', 'Task 1 essay body', 160, 1020, 'graded', 5.0);"
        ).lastrowid)
        ids["w_t1_log"] = int(conn.execute(
            "INSERT INTO practice_logs (practiced_date, skill, source_site, test_name, band_score, writing_submission_id) "
            "VALUES ('2026-12-05', 'writing', 'koolearn', '剑16 Test 1 Task 1', 5.0, ?);",
            (ids["w_t1"],),
        ).lastrowid)
        ids["w_t2"] = int(conn.execute(
            "INSERT INTO writing_submissions (task_type, test_name, prompt_text, essay_text, word_count, "
            "duration_sec, status, band_overall) "
            "VALUES ('task2', '剑16 Test 1 Task 2', 'History of houses prompt', 'Task 2 essay body', 272, 2340, 'submitted', NULL);"
        ).lastrowid)

        # Speaking: 2 sessions
        ids["s1"] = int(conn.execute(
            "INSERT INTO speaking_sessions (practiced_date, topic_title, duration_min, band_overall, fc_score, "
            "lr_score, gra_score, p_score) "
            "VALUES ('2026-12-05', 'Hometown & Daily Routine', 14, 6.0, 6.0, 5.5, 5.5, 6.0);"
        ).lastrowid)
        ids["s1_log"] = int(conn.execute(
            "INSERT INTO practice_logs (practiced_date, skill, source_site, test_name, band_score, speaking_session_id) "
            "VALUES ('2026-12-05', 'speaking', 'agy_voice', 'Hometown & Daily Routine', 6.0, ?);",
            (ids["s1"],),
        ).lastrowid)
        ids["s2"] = int(conn.execute(
            "INSERT INTO speaking_sessions (practiced_date, topic_title, duration_min, band_overall, fc_score, "
            "lr_score, gra_score, p_score) "
            "VALUES ('2026-12-06', 'Urban Green Spaces', 15, 6.5, 6.5, 6.0, 6.0, 6.5);"
        ).lastrowid)
        conn.commit()
    return ids


class TestNonJumpableAndClipsTargets:
    @pytest.mark.parametrize(
        "raw_target",
        [
            "", "   ", "none", "NONE", "agy", "agy:speaking", "agy:voice_mock",
            "https://example.com/ielts/practice/listen/", "http://example.com/malicious",
            "https://evil-koolearn.com/ielts/practice/listen/", "ftp://liuxue.koolearn.com/ielts/practice/listen/",
            "unknown:listening", "not-a-valid-target",
        ],
    )
    def test_agy_empty_external_and_invalid_targets_are_non_jumpable(self, tmp_path: Path, raw_target: str) -> None:
        db_path = tmp_path / "empty.db"
        init_db(db_path)
        result = _resolve_plan_target(db_path, raw_target)
        assert result["kind"] == "none" and result["is_jumpable"] is False
        assert result.get("review") is None and result.get("practice") is None

    @pytest.mark.parametrize("raw_target", ["clips", "clips:unmastered", "clips?skill=reading"])
    def test_clips_targets_resolve_to_clips_tab(self, tmp_path: Path, raw_target: str) -> None:
        db_path = tmp_path / "empty.db"
        init_db(db_path)
        result = _resolve_plan_target(db_path, raw_target)
        assert result["kind"] == "clips" and result["is_jumpable"] is True
        assert result.get("review") is None and result.get("practice") is None


class TestPracticeTargetResolution:
    def test_canonical_cambridge_writing_maps_to_cambridge_write_catalog(self, tmp_path: Path) -> None:
        db_path = tmp_path / "practice.db"
        init_db(db_path)
        res = _resolve_plan_target(db_path, "practice:writing?entry=cambridge&book=16&test=1&task=2")
        assert res["kind"] == "practice"
        assert res["is_jumpable"] is True
        assert res.get("review") is None
        p = res["practice"]
        assert p["skill"] == "writing"
        assert p["entry"] == "cambridge"
        assert p["path"] == "/ielts/practice/write/"
        assert p["book"] == 16
        assert p["test"] == 1
        assert p["task"] == 2

    def test_canonical_listening_reading_mock_and_zhenjing_entries(self, tmp_path: Path) -> None:
        db_path = tmp_path / "practice.db"
        init_db(db_path)
        cases = (
            (
                "practice:listening?entry=cambridge&book=16&test=2",
                {"skill": "listening", "entry": "cambridge", "path": "/ielts/practice/listen/", "book": 16, "test": 2, "task": None},
            ),
            (
                "practice:reading?entry=cambridge&book=16&test=2",
                {"skill": "reading", "entry": "cambridge", "path": "/ielts/practice/read/", "book": 16, "test": 2},
            ),
            ("practice:listening?entry=mock&book=18&test=4", {"entry": "mock", "path": "/ielts/newmock/", "book": 18, "test": 4}),
            ("practice:writing?entry=zhenjing", {"entry": "zhenjing", "path": "/ielts/practice/practical/write/"}),
        )
        for target, expected in cases:
            res = _resolve_plan_target(db_path, target)
            assert res["kind"] == "practice" and res["is_jumpable"] is True
            for k, v in expected.items():
                assert res["practice"].get(k) == v

    def test_legacy_koolearn_paths_and_allowlisted_urls_remain_compatible(self, tmp_path: Path) -> None:
        db_path = tmp_path / "legacy_practice.db"
        init_db(db_path)
        for raw, expected_entry, allowed_paths in (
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
        ):
            res = _resolve_plan_target(db_path, raw)
            assert res["kind"] == "practice" and res["is_jumpable"] is True
            assert res["practice"]["entry"] == expected_entry and res["practice"]["path"] in allowed_paths


class TestReviewTargetResolution:
    def test_explicit_log_id_resolves_exact_record_and_clears_error_filter(self, tmp_path: Path) -> None:
        db_path = tmp_path / "nav.db"
        ids = _seed_navigation_db(db_path)
        res = _resolve_plan_target(db_path, f"review:listening?log_id={ids['l_p2']}&test=%E5%89%9116%20Test%201&part=2")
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
        for target, skill, rec_id, part, check_clear in (
            ("review:reading?test=%E5%89%9116%20Test%201&part=2", "reading", ids["r_p2"], 2, True),
            ("review:listening?test=剑雅 16 Test 1&part=4", "listening", ids["l_p4"], 4, True),
            ("review:listening?test=剑17 Test 2&part=3", "listening", ids["l_c17_full"], 3, False),
        ):
            res = _resolve_plan_target(db_path, target)
            assert res["kind"] == "review" and res["is_jumpable"] is True
            rev = res["review"]
            assert rev["skill"] == skill
            assert rev["record_id"] == rec_id
            assert rev["preferred_part"] == part
            assert rev["found"] is True
            if check_clear:
                assert rev["clears_error_filter"] is True

    def test_test_only_and_legacy_error_filter_semantics(self, tmp_path: Path) -> None:
        db_path = tmp_path / "nav.db"
        ids = _seed_navigation_db(db_path)

        test_only = _resolve_plan_target(db_path, "review:reading?test=剑16 Test 1")["review"]
        assert test_only["found"] is True
        assert test_only["record_id"] in {ids["r_p1"], ids["r_p2"], ids["r_p3"]}
        assert test_only.get("error_filter") is None and test_only["clears_error_filter"] is True

        for target, skill, rec_id, err in (
            ("review:reading?test=剑16 Test 1&error=detail_trap", "reading", ids["r_p3"], "detail_trap"),
            ("review:listening?error=paraphrase_miss", "listening", ids["l_p3"], "paraphrase_miss"),
        ):
            res = _resolve_plan_target(db_path, target)
            assert res["kind"] == "review"
            rev = res["review"]
            assert rev["skill"] == skill
            assert rev["record_id"] == rec_id
            assert rev["error_filter"] == err
            assert rev["clears_error_filter"] is False
            assert rev["found"] is True

    def test_skill_mismatch_on_explicit_log_id_falls_back_to_test_and_part(self, tmp_path: Path) -> None:
        db_path = tmp_path / "nav.db"
        ids = _seed_navigation_db(db_path)
        rev = _resolve_plan_target(db_path, f"review:reading?log_id={ids['l_p2']}&test=%E5%89%9116%20Test%201&part=2")["review"]
        assert rev["skill"] == "reading"
        assert rev["record_id"] == ids["r_p2"]
        assert rev["found"] is True

    def test_writing_and_speaking_review_resolution(self, tmp_path: Path) -> None:
        db_path = tmp_path / "nav.db"
        ids = _seed_navigation_db(db_path)
        for target, skill, rec_id in (
            (f"review:writing?submission_id={ids['w_t1']}", "writing", ids["w_t1"]),
            (f"review:writing?log_id={ids['w_t1_log']}", "writing", ids["w_t1"]),
            ("review:writing?test=剑雅 16 Test 1&task=2", "writing", ids["w_t2"]),
            (f"review:speaking?session_id={ids['s1']}", "speaking", ids["s1"]),
            ("review:speaking?test=Urban Green Spaces", "speaking", ids["s2"]),
        ):
            res = _resolve_plan_target(db_path, target)
            assert res["kind"] == "review"
            assert res["review"]["skill"] == skill
            assert res["review"]["record_id"] == rec_id
            assert res["review"]["found"] is True

    def test_review_skill_aliases_normalize_to_canonical_skills(self, tmp_path: Path) -> None:
        db_path = tmp_path / "nav.db"
        ids = _seed_navigation_db(db_path)
        for target, skill, rec_id in (
            (f"review:listen?log_id={ids['l_p1']}", "listening", ids["l_p1"]),
            (f"review:read?log_id={ids['r_p1']}", "reading", ids["r_p1"]),
            (f"review:write?submission_id={ids['w_t1']}", "writing", ids["w_t1"]),
            (f"review:speak?session_id={ids['s1']}", "speaking", ids["s1"]),
        ):
            res = _resolve_plan_target(db_path, target)
            assert res["kind"] == "review" and res["is_jumpable"] is True
            assert res["review"]["skill"] == skill
            assert res["review"]["record_id"] == rec_id
            assert res["review"]["found"] is True

    def test_missing_review_records_fallback_gracefully_with_found_false(self, tmp_path: Path) -> None:
        empty_db = tmp_path / "empty_review.db"
        init_db(empty_db)
        for target, skill in (
            ("review:listening?log_id=999999", "listening"),
            ("review:reading?test=%E5%89%9199%20Test%204&part=2", "reading"),
            ("review:writing?submission_id=999999", "writing"),
            ("review:speaking?session_id=999999", "speaking"),
        ):
            res = _resolve_plan_target(empty_db, target)
            assert res["kind"] == "review" and res["is_jumpable"] is True
            assert res["review"]["skill"] == skill
            assert res["review"]["found"] is False
            assert res["review"].get("record_id") is None

    def test_six_atomic_cam16_plan_targets_resolve_deterministically(self, tmp_path: Path) -> None:
        db_path = tmp_path / "nav.db"
        ids = _seed_navigation_db(db_path)

        t1 = _resolve_plan_target(db_path, "")
        assert t1["kind"] == "none" and t1["is_jumpable"] is False

        t2 = _resolve_plan_target(db_path, "practice:writing?entry=cambridge&book=16&test=1&task=2")
        assert t2["kind"] == "practice" and t2["practice"]["path"] == "/ielts/practice/write/"
        assert t2["practice"]["book"] == 16
        assert t2["practice"]["test"] == 1
        assert t2["practice"]["task"] == 2

        for target, rec_id in (
            (f"review:listening?log_id={ids['l_p2']}&test=%E5%89%9116%20Test%201&part=2", ids["l_p2"]),
            (f"review:reading?log_id={ids['r_p2']}&test=%E5%89%9116%20Test%201&part=2", ids["r_p2"]),
        ):
            res = _resolve_plan_target(db_path, target)
            assert res["kind"] == "review"
            assert res["review"]["record_id"] == rec_id
            assert res["review"]["clears_error_filter"] is True

        for target, path in (
            ("practice:listening?entry=cambridge&book=16&test=2", "/ielts/practice/listen/"),
            ("practice:reading?entry=cambridge&book=16&test=2", "/ielts/practice/read/"),
        ):
            res = _resolve_plan_target(db_path, target)
            assert res["kind"] == "practice" and res["practice"]["path"] == path


class TestDashboardMinimalStudyPlanContract:
    """Regression contracts ensuring DashboardView keeps the study plan minimal and directly jumpable."""

    def test_dashboard_omits_plan_diagnosis_summary_and_task_detail_clutter(self) -> None:
        raw = DASHBOARD_VIEW_SWIFT.read_text(encoding="utf-8")
        code = strip_swift_comments_and_strings(raw)
        for forbidden in ("PlanDiagnosisSummaryView", "diagnosisSummary", "topWeaknessesJson", "task.detail", "PlanTextMetrics"):
            assert forbidden not in code
        assert '"展开"' not in raw and '"收起"' not in raw

    def test_plan_task_row_supports_direct_jump_and_toggle_with_equatable_conformance(self) -> None:
        code = strip_swift_comments_and_strings(DASHBOARD_VIEW_SWIFT.read_text(encoding="utf-8"))
        row_match = re.search(r"\bprivate\s+struct\s+PlanTaskRow\s*:\s*View\s*,\s*Equatable\b", code)
        assert row_match is not None, "PlanTaskRow must preserve Equatable conformance"
        row_code = code[row_match.start() :]
        assert re.search(r"PlanTaskRow\s*\([\s\S]{0,400}?\)\s*\.equatable\(\)", code)
        for token in ("onToggle()", "onNavigate(trimmedTargetPath)", "if isJumpable", ".arrowRight5", ".intentReveal("):
            assert token in row_code
