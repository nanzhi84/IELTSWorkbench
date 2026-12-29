from __future__ import annotations

import json
import sqlite3
from pathlib import Path

import pytest

from conftest import (
    APP_SOURCES,
    BUILD_DIR,
    VIEWS_DIR,
    WEBVIEW_SWIFT,
    compile_and_run_swift,
    extract_brace_block,
    extract_method_body,
    has_swift_module,
    init_db,
    open_conn,
    run_cli_json,
)

DASHBOARD_VIEW_SWIFT = VIEWS_DIR / "Dashboard" / "DashboardView.swift"
MAIN_WINDOW_VIEW_SWIFT = APP_SOURCES / "App" / "MainWindowView.swift"
WORKBENCH_CONTROLLER_SWIFT = APP_SOURCES / "App" / "WorkbenchController.swift"
VOCAB_CLIPS_VIEW_SWIFT = VIEWS_DIR / "Clips" / "VocabClipsView.swift"

def _snapshot(db_path: Path, *, now: str = "2026-12-10 12:00:00") -> dict:
    return run_cli_json(["dashboard-snapshot", "--db", str(db_path), "--now", now], raw_input="", db_path=db_path)

def _insert_cloze_drill(
    conn: sqlite3.Connection,
    *,
    skill: str,
    log_id: int | None = None,
    writing_id: int | None = None,
    sort_order: int = 0,
    is_passed: int = 0,
) -> int:
    payload = json.dumps({
        "schema_version": 1,
        "template": "The answer is {{1}}.",
        "blanks": [{"index": 1, "answer": "museum", "accepted_answers": ["museum"]}],
        "stimulus": {"kind": "transfer_prompt"} if skill == "writing" else {"kind": "text_snippet", "snippet": "Visit the museum."},
    })
    return int(
        conn.execute(
            """
            INSERT INTO review_drills (skill, log_id, writing_submission_id, sort_order, payload_json, review_status)
            VALUES (?, ?, ?, ?, ?, ?);
            """,
            (skill, log_id, writing_id, sort_order, payload, "passed" if is_passed else "pending"),
        ).lastrowid
    )

def _insert_speaking_drill(
    conn: sqlite3.Connection,
    *,
    session_id: int,
    speaking_turn_id: int | None = None,
    sort_order: int = 0,
    is_passed: int = 0,
    review_status: str | None = None,
) -> int:
    payload = json.dumps({
        "schema_version": 1,
        "semantic_points_zh": ["直接说明自己目前的工作内容与主要职责"],
    }, ensure_ascii=False)
    resolved_status = review_status if review_status is not None else ("passed" if is_passed else "pending")
    return int(
        conn.execute(
            """
            INSERT INTO review_drills (
                skill, speaking_session_id, speaking_turn_id, sort_order,
                payload_json, review_status
            )
            VALUES ('speaking', ?, ?, ?, ?, ?);
            """,
            (session_id, speaking_turn_id, sort_order, payload, resolved_status),
        ).lastrowid
    )

@pytest.mark.requires_macos
class TestDashboardClosedLoopPracticeVolume:
    def test_four_skill_per_test_counting_with_writing_reconciliation_and_speaking_turns(
        self, tmp_path: Path
    ) -> None:
        db_path = tmp_path / "closed_loop_volume.db"
        init_db(db_path)

        with open_conn(db_path) as conn:
            for part in (1, 2, 3, 4):
                conn.execute(
                    "INSERT INTO practice_logs (practiced_date, skill, test_name, raw_score) "
                    "VALUES ('2026-12-04', 'listening', ?, 8);",
                    (f"剑16 Test 1 Part {part}",),
                )
            conn.execute(
                "INSERT INTO practice_logs (practiced_date, skill, test_name, raw_score) "
                "VALUES ('2026-12-08', 'listening', '剑16 Test 2 Part 1', 7);"
            )
            conn.execute(
                "INSERT INTO practice_logs (practiced_date, skill, test_name, raw_score, band_score) "
                "VALUES ('2026-12-03', 'listening', '剑15 Test 1', 30, 7.0);"
            )
            conn.execute(
                "INSERT INTO practice_logs (practiced_date, skill, test_name, raw_score) "
                "VALUES ('2026-12-09', 'listening', '精听单节 Part 3', 6);"
            )
            conn.execute(
                "INSERT INTO practice_logs (practiced_date, skill, test_name, raw_score, band_score) "
                "VALUES ('2026-12-11', 'listening', '全真模考听力', 32, 7.5);"
            )

            for name in ("C18-T1-P1", "Cambridge 18 Test 1 Passage 2", "剑雅18 Test 1 Passage 3"):
                conn.execute(
                    "INSERT INTO practice_logs (practiced_date, skill, test_name, raw_score) "
                    "VALUES ('2026-12-10', 'reading', ?, 11);",
                    (name,),
                )
            conn.execute(
                "INSERT INTO practice_logs (practiced_date, skill, test_name, raw_score) "
                "VALUES ('2026-12-09', 'reading', '剑17 Test 3 Passage 1', 10);"
            )
            conn.execute(
                "INSERT INTO practice_logs (practiced_date, skill, test_name, raw_score) "
                "VALUES ('2026-12-09', 'reading', '剑17 Test 3 Passage 2', 9);"
            )
            conn.execute(
                "INSERT INTO practice_logs (practiced_date, skill, test_name, raw_score) "
                "VALUES ('2026-12-09', 'reading', '剑16 Passage 2', 10);"
            )

            conn.execute(
                "INSERT INTO writing_submissions (practiced_date, task_type, test_name, prompt_text, essay_text, word_count, status, band_overall, capture_fingerprint) "
                "VALUES ('2026-12-05', 'task1', '剑16 Test 1 Task 1', 'Chart', 'Essay 1', 165, 'graded', 6.0, 'fp:w1');"
            )
            conn.execute(
                "INSERT INTO writing_submissions (practiced_date, task_type, test_name, prompt_text, essay_text, word_count, status, band_overall) "
                "VALUES ('2026-12-07', 'task2', '剑16 Test 1 Task 2', 'Opinion', 'Essay 2', 270, 'graded', 6.5);"
            )
            conn.execute(
                "INSERT INTO writing_submissions (practiced_date, task_type, test_name, prompt_text, essay_text, word_count, status) "
                "VALUES ('2026-12-08', 'task1', '剑17 Test 2 Task 1', 'Map', 'Essay 3', 155, 'submitted');"
            )
            conn.execute(
                "INSERT INTO writing_submissions (practiced_date, task_type, test_name, prompt_text, essay_text, word_count, status) "
                "VALUES ('2026-12-08', 'task2', '剑16', 'Bare book essay', 'Essay 4', 260, 'submitted');"
            )

            s1_id = int(
                conn.execute(
                    "INSERT INTO speaking_sessions (practiced_date, topic_title, part_scope, status, band_overall) "
                    "VALUES ('2026-12-08', '剑16 Test 1 Part 1', 'part1', 'graded', 6.0);"
                ).lastrowid
            )
            conn.execute(
                "INSERT INTO speaking_turns (session_id, part, turn_order, examiner_question, user_transcript) "
                "VALUES (?, 1, 1, 'Where do you live?', 'I live in Beijing.');",
                (s1_id,),
            )
            s2_id = int(
                conn.execute(
                    "INSERT INTO speaking_sessions (practiced_date, topic_title, part_scope, status, band_overall) "
                    "VALUES ('2026-12-09', '剑16 Test 1 Part 2', 'part2', 'graded', 6.5);"
                ).lastrowid
            )
            conn.executemany(
                "INSERT INTO speaking_turns (session_id, part, turn_order, examiner_question, user_transcript) VALUES (?, ?, ?, ?, ?);",
                [
                    (s2_id, 2, 1, "Describe a book", "I read a great history book."),
                    (s2_id, 3, 1, "Do people read less?", "Many read digitally now."),
                ],
            )
            conn.execute(
                "INSERT INTO speaking_sessions (practiced_date, topic_title, part_scope, status) "
                "VALUES ('2026-12-09', '剑16 Test 2 Part 1', 'part1', 'recorded');"
            )
            s_full_id = int(
                conn.execute(
                    "INSERT INTO speaking_sessions (practiced_date, topic_title, part_scope, status, band_overall) "
                    "VALUES ('2026-12-06', '科技与日常 / Part 2 创新产品', '', 'graded', 6.5);"
                ).lastrowid
            )
            conn.executemany(
                "INSERT INTO speaking_turns (session_id, part, turn_order, examiner_question, user_transcript) VALUES (?, ?, ?, ?, ?);",
                [
                    (s_full_id, 1, 1, "Q1", "A1"),
                    (s_full_id, 2, 1, "Q2", "A2"),
                    (s_full_id, 3, 1, "Q3", "A3"),
                ],
            )
            conn.execute(
                "INSERT INTO speaking_sessions (practiced_date, topic_title, part_scope, status, band_overall) "
                "VALUES ('2026-12-08', 'Work and Study', 'part1', 'graded', 6.0);"
            )
            conn.commit()

        snap = _snapshot(db_path, now="2026-12-10 12:00:00")
        vol = snap["closed_loop"]["practice_volume"]
        by_skill = {item["skill"]: item for item in vol["by_skill"]}

        assert [item["skill"] for item in vol["by_skill"]] == ["listening", "reading", "writing", "speaking"]
        assert by_skill["listening"] == {
            "skill": "listening", "complete_test_count": 3, "in_progress_test_count": 1, "standalone_count": 1,
        }
        assert by_skill["reading"] == {
            "skill": "reading", "complete_test_count": 1, "in_progress_test_count": 1, "standalone_count": 1,
        }
        assert by_skill["writing"] == {
            "skill": "writing", "complete_test_count": 1, "in_progress_test_count": 1, "standalone_count": 1,
        }
        assert by_skill["speaking"] == {
            "skill": "speaking", "complete_test_count": 2, "in_progress_test_count": 1, "standalone_count": 1,
        }
        assert vol["total_complete_tests"] == 7
        assert "recent_7d_complete_tests" not in vol

@pytest.mark.requires_macos
class TestDashboardClosedLoopPendingReviews:
    def test_option_b_grouping_status_priority_target_resolution_and_zero_truncation(self, tmp_path: Path) -> None:
        db_path = tmp_path / "closed_loop_pending.db"
        init_db(db_path)

        with open_conn(db_path) as conn:
            r_p1 = int(conn.execute(
                "INSERT INTO practice_logs (practiced_date, skill, test_name, raw_score) "
                "VALUES ('2026-12-04', 'reading', '剑16 Test 1 Passage 1', 12);"
            ).lastrowid)
            _insert_cloze_drill(conn, skill="reading", log_id=r_p1, sort_order=0, is_passed=1)
            _insert_cloze_drill(conn, skill="reading", log_id=r_p1, sort_order=1, is_passed=1)

            r_p2 = int(conn.execute(
                "INSERT INTO practice_logs (practiced_date, skill, test_name, raw_score) "
                "VALUES ('2026-12-05', 'reading', '剑16 Test 1 Passage 2', 10);"
            ).lastrowid)
            _insert_cloze_drill(conn, skill="reading", log_id=r_p2, sort_order=0, is_passed=1)
            _insert_cloze_drill(conn, skill="reading", log_id=r_p2, sort_order=1, is_passed=0)
            _insert_cloze_drill(conn, skill="reading", log_id=r_p2, sort_order=2, is_passed=0)

            r_p3 = int(conn.execute(
                "INSERT INTO practice_logs (practiced_date, skill, test_name, raw_score) "
                "VALUES ('2026-12-06', 'reading', '剑16 Test 1 Passage 3', 12);"
            ).lastrowid)
            conn.execute(
                "INSERT INTO question_items (log_id, q_num, part, user_answer, correct_answer, is_correct) "
                "VALUES (?, 27, 3, 'NO', 'YES', 0);",
                (r_p3,),
            )

            l_clean = int(conn.execute(
                "INSERT INTO practice_logs (practiced_date, skill, test_name, raw_score) "
                "VALUES ('2026-12-09', 'listening', '剑16 Test 1 Part 1', 10);"
            ).lastrowid)
            conn.execute(
                "INSERT INTO question_items (log_id, q_num, part, user_answer, correct_answer, is_correct, is_guessed) "
                "VALUES (?, 1, 1, 'park', 'park', 1, 0);",
                (l_clean,),
            )

            l_missing = int(conn.execute(
                "INSERT INTO practice_logs (practiced_date, skill, test_name, raw_score) "
                "VALUES ('2026-12-09', 'listening', '剑16 Test 2 Part 2', 8);"
            ).lastrowid)
            conn.execute(
                "INSERT INTO question_items (log_id, q_num, part, user_answer, correct_answer, is_correct, agy_diagnosis) "
                "VALUES (?, 11, 2, 'A', 'B', 0, 'Missed speaker self-correction');",
                (l_missing,),
            )

            w_ungraded = int(conn.execute(
                "INSERT INTO writing_submissions (practiced_date, task_type, test_name, prompt_text, essay_text, word_count, status) "
                "VALUES ('2026-12-10', 'task2', '剑17 Test 1 Task 2', 'Prompt', 'Body', 260, 'submitted');"
            ).lastrowid)

            s_missing = int(conn.execute(
                "INSERT INTO speaking_sessions (practiced_date, topic_title, part_scope, status, band_overall) "
                "VALUES ('2026-12-10', '剑17 Test 1 Part 1', 'part1', 'graded', 6.5);"
            ).lastrowid)

            for idx in range(1, 10):
                lid = int(conn.execute(
                    "INSERT INTO practice_logs (practiced_date, skill, test_name, raw_score) "
                    "VALUES (?, 'listening', ?, 7);",
                    (f"2026-11-{10 + idx:02d}", f"随机精听 #{idx}"),
                ).lastrowid)
                _insert_cloze_drill(conn, skill="listening", log_id=lid, sort_order=0, is_passed=0)

            conn.executemany(
                "INSERT INTO raw_captures (source_url, payload_json, status) VALUES (?, '{}', ?);",
                [
                    ("https://ielts.koolearn.com/1", "pending"),
                    ("https://ielts.koolearn.com/2", "pending"),
                    ("https://ielts.koolearn.com/3", "parsed"),
                    ("https://ielts.koolearn.com/4", "failed"),
                ],
            )
            conn.commit()

        snap = _snapshot(db_path, now="2026-12-10 12:00:00")
        loop = snap["closed_loop"]
        pending = loop["pending_reviews"]

        assert loop["pending_capture_count"] == 2
        assert len(pending) == 13
        assert all(item["id"] != "listening::cambridge:16:test:1" for item in pending)

        kinds = [item["kind"] for item in pending]
        assert kinds == ["pending_drills"] * 10 + ["pending_grading"] * 1 + ["missing_drills"] * 2

        first = pending[0]
        assert first == {
            "id": "reading::cambridge:16:test:1",
            "skill": "reading",
            "title": "剑16 Test 1",
            "kind": "pending_drills",
            "passed_drill_count": 3,
            "submitted_drill_count": 0,
            "total_drill_count": 5,
            "pending_unit_count": 2,
            "total_unit_count": 3,
            "latest_practiced_date": "2026-12-06",
            "target_record_id": r_p2,
            "target_preferred_part": 2,
        }
        assert pending[10]["id"] == "writing::cambridge:17:test:1"
        assert pending[10]["target_record_id"] == w_ungraded
        assert pending[10]["target_preferred_part"] is None

        assert [item["id"] for item in pending[11:]] == [
            "speaking::cambridge:17:test:1",
            "listening::cambridge:16:test:2",
        ]
        assert pending[11]["target_record_id"] == s_missing
        assert pending[12]["target_record_id"] == l_missing
        assert pending[12]["target_preferred_part"] == 2

    def test_speaking_submitted_drill_count_and_dashboard_status_display_contracts(self, tmp_path: Path) -> None:
        db_path = tmp_path / "closed_loop_submitted.db"
        init_db(db_path)

        with open_conn(db_path) as conn:
            sa_id = int(
                conn.execute(
                    "INSERT INTO speaking_sessions (practiced_date, topic_title, part_scope, status, band_overall) "
                    "VALUES ('2026-12-10', '剑17 Test 2 Part 1', 'part1', 'graded', 6.5);"
                ).lastrowid
            )
            _insert_speaking_drill(conn, session_id=sa_id, sort_order=0, is_passed=1, review_status="passed")
            _insert_speaking_drill(conn, session_id=sa_id, sort_order=1, is_passed=0, review_status="submitted")
            _insert_speaking_drill(conn, session_id=sa_id, sort_order=2, is_passed=0, review_status="submitted")

            sb_id = int(
                conn.execute(
                    "INSERT INTO speaking_sessions (practiced_date, topic_title, part_scope, status, band_overall) "
                    "VALUES ('2026-12-09', '剑17 Test 3 Part 1', 'part1', 'graded', 6.0);"
                ).lastrowid
            )
            _insert_speaking_drill(conn, session_id=sb_id, sort_order=0, is_passed=1, review_status="passed")
            _insert_speaking_drill(conn, session_id=sb_id, sort_order=1, is_passed=0, review_status="submitted")
            _insert_speaking_drill(conn, session_id=sb_id, sort_order=2, is_passed=0, review_status="retry")
            _insert_speaking_drill(conn, session_id=sb_id, sort_order=3, is_passed=0, review_status="pending")

            sc_id = int(
                conn.execute(
                    "INSERT INTO speaking_sessions (practiced_date, topic_title, part_scope, status, band_overall) "
                    "VALUES ('2026-12-08', '剑17 Test 4 Part 1', 'part1', 'graded', 7.0);"
                ).lastrowid
            )
            _insert_speaking_drill(conn, session_id=sc_id, sort_order=0, is_passed=1, review_status="submitted")
            _insert_speaking_drill(conn, session_id=sc_id, sort_order=1, is_passed=0, review_status="pending")
            conn.commit()

        snap = _snapshot(db_path, now="2026-12-10 12:00:00")
        by_id = {item["id"]: item for item in snap["closed_loop"]["pending_reviews"]}

        item_a = by_id["speaking::cambridge:17:test:2"]
        assert item_a["kind"] == "pending_drills"
        assert item_a["passed_drill_count"] == 1
        assert item_a["submitted_drill_count"] == 2
        assert item_a["total_drill_count"] == 3

        item_b = by_id["speaking::cambridge:17:test:3"]
        assert item_b["kind"] == "pending_drills"
        assert item_b["passed_drill_count"] == 1
        assert item_b["submitted_drill_count"] == 1
        assert item_b["total_drill_count"] == 4

        item_c = by_id["speaking::cambridge:17:test:4"]
        assert item_c["passed_drill_count"] == 0
        assert item_c["submitted_drill_count"] == 1
        assert item_c["total_drill_count"] == 2

        dv = DASHBOARD_VIEW_SWIFT.read_text(encoding="utf-8")
        pending_row_idx = dv.index("private struct PendingReviewRow: View, Equatable")
        pending_row_block = extract_brace_block(dv, dv.index("{", pending_row_idx))
        status_body = extract_method_body(pending_row_block, r"\bprivate\s+var\s+statusText\s*:\s*String\s*\{")
        assert "item.submittedDrillCount > 0 && (item.passedDrillCount + item.submittedDrillCount) >= item.totalDrillCount" in status_body
        assert 'return "待 AGY"' in status_body
        assert r'return "已录 \(item.passedDrillCount + item.submittedDrillCount)/\(item.totalDrillCount)"' in status_body
        assert r'return "\(item.passedDrillCount)/\(item.totalDrillCount)"' in status_body

class TestDashboardClosedLoopStudyClips:
    @pytest.mark.requires_macos
    def test_clip_loop_reuses_day_clock_cooldown_and_spot_check_rules(self, tmp_path: Path) -> None:
        db_path = tmp_path / "closed_loop_clips.db"
        init_db(db_path)

        with open_conn(db_path) as conn:
            conn.executemany(
                """
                INSERT INTO study_clips (
                    selected_text, context_sentence, meaning, priority, skill,
                    is_mastered, mastered_at, recall_streak, last_recalled_at, updated_at
                ) VALUES (?, ?, ?, ?, 'reading', ?, ?, ?, ?, ?);
                """,
                [
                    ("c1", "Sentence 1", "释义1", 0, 0, None, 0, None, "2026-12-10 08:00:00"),
                    ("c2", "Sentence 2", "释义2", 3, 0, None, 1, "2026-12-09 09:00:00", "2026-12-09 09:00:00"),
                    ("c3", "Sentence 3", "", 2, 0, None, 1, "2026-12-08 09:00:00", "2026-12-08 09:00:00"),
                    ("c4", "Sentence 4", "释义4", 2, 0, None, 2, "2026-12-06 09:00:00", "2026-12-06 09:00:00"),
                    ("c5", "Sentence 5", "释义5", 3, 0, None, 2, "2026-12-03 09:00:00", "2026-12-03 09:00:00"),
                    ("c6", "Sentence 6", "释义6", 3, 1, "2026-11-20 09:00:00", 3, "2026-11-20 09:00:00", "2026-11-20 09:00:00"),
                    ("c7", "Sentence 7", "   ", 1, 1, "2026-11-19 09:00:00", 3, "2026-11-19 09:00:00", "2026-11-19 09:00:00"),
                ],
            )
            conn.commit()

        snap = _snapshot(db_path, now="2026-12-10 12:00:00")
        assert snap["closed_loop"]["clip_loop"] == {
            "ready_due_count": 4,
            "unmastered_count": 5,
            "mastered_count": 2,
            "total_count": 7,
        }

    def test_clip_loop_sql_aggregation_detects_non_canonical_timestamps_and_handles_empty(self, tmp_path: Path) -> None:
        db_path = tmp_path / "closed_loop_clips_sql_anomalies.db"
        init_db(db_path)
        dash_src = (APP_SOURCES / "Data" / "DatabaseManager+Dashboard.swift").read_text(encoding="utf-8")
        marker = 'private static let clipLoopSummaryAggSQL = """\n'
        start = dash_src.index(marker) + len(marker)
        end = dash_src.index('\n    """', start)
        agg_sql = dash_src[start:end]

        with open_conn(db_path) as conn:
            plan = " | ".join(
                r[3]
                for r in conn.execute(f"EXPLAIN QUERY PLAN {agg_sql}", ("2026-11-19", "2026-12-08", "2026-12-03")).fetchall()
            )
            assert "COVERING INDEX idx_clips_loop_summary_cover" in plan, f"Unexpected plan: {plan}"
            assert conn.execute(agg_sql, ("2026-11-19", "2026-12-08", "2026-12-03")).fetchone() == (0, 0, 0, 0, 0)

            conn.executemany(
                """
                INSERT INTO study_clips (
                    selected_text, context_sentence, skill,
                    is_mastered, mastered_at, recall_streak, last_recalled_at, updated_at
                ) VALUES (?, ?, 'reading', ?, ?, ?, ?, ?);
                """,
                [
                    ("canon1", "S1", 0, None, 0, None, "2026-12-10 08:00:00"),
                    ("canon2", "S2", 0, None, 1, "2026-12-08 09:00:00", "2026-12-08 09:00:00"),
                    ("canon3", "S3", 0, None, 1, "2026-12-09 09:00:00", "2026-12-09 09:00:00"),
                    ("canon4", "S4", 0, None, 2, "2026-12-03", "2026-12-03"),
                    ("canon5", "S5", 1, "2026-11-19 09:00:00", 3, None, "2026-12-10 08:00:00"),
                    ("canon6", "S6", 1, "2026-11-20 09:00:00", 3, "2026-11-20 09:00:00", "2026-12-10 08:00:00"),
                ],
            )
            conn.commit()
            assert conn.execute(agg_sql, ("2026-11-19", "2026-12-08", "2026-12-03")).fetchone() == (6, 2, 4, 4, 0)

            for idx, bad_ts in enumerate((
                "2026-12-08T09:00:00Z",
                "2026-12-08T09:00:00+08:00",
                "2026-12-08T09:00:00-05:00",
                " 2026-12-08 09:00:00",
                "",
                "2026-02-30 09:00:00",
                "not-a-date",
            )):
                conn.execute("DELETE FROM study_clips;")
                conn.execute(
                    """
                    INSERT INTO study_clips (
                        selected_text, context_sentence, skill,
                        is_mastered, mastered_at, recall_streak, last_recalled_at, updated_at
                    ) VALUES (?, 'S', 'reading', 0, NULL, 1, ?, '2026-12-10 08:00:00');
                    """,
                    (f"bad_{idx}", bad_ts),
                )
                row = conn.execute(agg_sql, ("2026-11-19", "2026-12-08", "2026-12-03")).fetchone()
                assert row is not None and row[4] == 1, f"Expected anomaly for {bad_ts!r}, got {row}"

    @pytest.mark.requires_macos
    def test_clip_loop_fallback_matches_swift_engine_on_iso8601_and_malformed_timestamps(self, tmp_path: Path) -> None:
        if not (BUILD_DIR / "ielts-cli").exists():
            pytest.skip("ielts-cli not built yet")
        db_path = tmp_path / "closed_loop_clips_fallback.db"
        init_db(db_path)

        with open_conn(db_path) as conn:
            conn.executemany(
                """
                INSERT INTO study_clips (
                    selected_text, context_sentence, skill,
                    is_mastered, mastered_at, recall_streak, last_recalled_at, updated_at
                ) VALUES (?, ?, 'reading', ?, ?, ?, ?, ?);
                """,
                [
                    ("iso_due", "S1", 0, None, 1, "2026-12-01T00:00:00Z", "2026-12-10 08:00:00"),
                    ("iso_cool", "S2", 0, None, 1, "2026-12-10T12:00:00+00:00", "2026-12-10 08:00:00"),
                    ("ws_due", "S3", 0, None, 2, " 2026-12-01 09:00:00", "2026-12-10 08:00:00"),
                    ("empty_due", "S4", 0, None, 1, "", "2026-12-10 08:00:00"),
                    ("bad_date_due", "S5", 0, None, 2, "2026-02-30 09:00:00", "2026-12-10 08:00:00"),
                    ("mastered_fallback_due", "S6", 1, "2026-11-01 09:00:00", 3, "", "2026-12-10 08:00:00"),
                    ("mastered_bad_not_due", "S7", 1, "2026-02-30 09:00:00", 3, "bad-ts", "2026-02-30 09:00:00"),
                ],
            )
            conn.commit()

        snap = _snapshot(db_path, now="2026-12-10 12:00:00")
        assert snap["closed_loop"]["clip_loop"] == {
            "ready_due_count": 5,
            "unmastered_count": 5,
            "mastered_count": 2,
            "total_count": 7,
        }

class TestDashboardClosedLoopRealShapeAndContracts:
    @pytest.mark.requires_macos
    def test_real_db_shaped_fixture_matches_expected_volume_and_pending_order(self, tmp_path: Path) -> None:
        db_path = tmp_path / "real_shaped.db"
        init_db(db_path)

        with open_conn(db_path) as conn:
            r1 = int(conn.execute("INSERT INTO practice_logs (practiced_date, skill, test_name, raw_score) VALUES ('2026-12-04', 'reading', '剑16 Test 1 Passage 1', 12);").lastrowid)
            r2 = int(conn.execute("INSERT INTO practice_logs (practiced_date, skill, test_name, raw_score) VALUES ('2026-12-05', 'reading', '剑16 Test 1 Passage 2', 6);").lastrowid)
            r3 = int(conn.execute("INSERT INTO practice_logs (practiced_date, skill, test_name, raw_score) VALUES ('2026-12-05', 'reading', '剑16 Test 1 Passage 3', 11);").lastrowid)
            for lid, count in ((r1, 4), (r2, 9), (r3, 3)):
                for i in range(count):
                    _insert_cloze_drill(conn, skill="reading", log_id=lid, sort_order=i, is_passed=0)

            r4 = int(conn.execute("INSERT INTO practice_logs (practiced_date, skill, test_name, raw_score) VALUES ('2026-12-08', 'reading', '剑16 Test 2 Passage 1', 9);").lastrowid)
            r5 = int(conn.execute("INSERT INTO practice_logs (practiced_date, skill, test_name, raw_score) VALUES ('2026-12-08', 'reading', '剑16 Test 2 Passage 2', 12);").lastrowid)
            r6 = int(conn.execute("INSERT INTO practice_logs (practiced_date, skill, test_name, raw_score) VALUES ('2026-12-08', 'reading', '剑16 Test 2 Passage 3', 11);").lastrowid)
            for lid, count in ((r4, 4), (r5, 1), (r6, 3)):
                for i in range(count):
                    _insert_cloze_drill(conn, skill="reading", log_id=lid, sort_order=i, is_passed=0)

            l_ids = []
            for part, drill_n in ((1, 5), (2, 8), (3, 9), (4, 6)):
                lid = int(conn.execute(
                    "INSERT INTO practice_logs (practiced_date, skill, test_name, raw_score) "
                    "VALUES ('2026-12-05', 'listening', ?, 5);",
                    (f"剑16 Test 1 Part {part}",),
                ).lastrowid)
                l_ids.append(lid)
                for i in range(drill_n):
                    _insert_cloze_drill(conn, skill="listening", log_id=lid, sort_order=i, is_passed=0)
            l_t2 = int(conn.execute("INSERT INTO practice_logs (practiced_date, skill, test_name, raw_score) VALUES ('2026-12-07', 'listening', '剑16 Test 2 Part 1', 6);").lastrowid)
            for i in range(4):
                _insert_cloze_drill(conn, skill="listening", log_id=l_t2, sort_order=i, is_passed=0)

            w1 = int(conn.execute("INSERT INTO writing_submissions (practiced_date, task_type, test_name, prompt_text, essay_text, word_count, status, band_overall, capture_fingerprint) VALUES ('2026-12-05', 'task1', '剑16 Test 1 Task 1', 'Chart', 'Essay 1', 160, 'graded', 5.0, 'fp:real:w1');").lastrowid)
            w2 = int(conn.execute("INSERT INTO writing_submissions (practiced_date, task_type, test_name, prompt_text, essay_text, word_count, status, band_overall, capture_fingerprint) VALUES ('2026-12-07', 'task2', '剑16 Test 1 Task 2', 'Essay', 'Essay 2', 260, 'graded', 5.0, 'fp:real:w2');").lastrowid)
            for i in range(8):
                _insert_cloze_drill(conn, skill="writing", writing_id=w1, sort_order=i, is_passed=0)
            for i in range(8):
                _insert_cloze_drill(conn, skill="writing", writing_id=w2, sort_order=i, is_passed=1 if i == 0 else 0)

            s_ids = []
            for part, title, drill_n in (
                (1, "剑16 Test 1 Part 1 一起工作/学习的人", 7),
                (2, "剑16 Test 1 Part 2", 4),
                (3, "剑16 Test 1 Part 3", 8),
            ):
                sid = int(conn.execute(
                    "INSERT INTO speaking_sessions (practiced_date, topic_title, part_scope, status, band_overall) "
                    "VALUES ('2026-12-08', ?, ?, 'graded', 5.0);",
                    (title, f"part{part}"),
                ).lastrowid)
                s_ids.append(sid)
                conn.execute(
                    "INSERT INTO speaking_turns (session_id, part, turn_order, examiner_question, user_transcript) VALUES (?, ?, 1, 'Q', 'A');",
                    (sid, part),
                )
                for i in range(drill_n):
                    _insert_speaking_drill(conn, session_id=sid, sort_order=i, is_passed=0)
            conn.commit()

        snap = _snapshot(db_path, now="2026-12-10 12:00:00")
        assert snap["overall"] == pytest.approx(5.5, abs=1e-6)
        assert snap["skills"] == {
            "listening": pytest.approx(5.5, abs=1e-6),
            "reading": pytest.approx(7.0, abs=1e-6),
            "writing": pytest.approx(5.0, abs=1e-6),
            "speaking": pytest.approx(5.0, abs=1e-6),
        }
        vol = snap["closed_loop"]["practice_volume"]
        by_skill = {item["skill"]: item for item in vol["by_skill"]}
        assert vol["total_complete_tests"] == 5
        assert "recent_7d_complete_tests" not in vol
        assert by_skill["listening"]["complete_test_count"] == 1 and by_skill["listening"]["in_progress_test_count"] == 1
        assert by_skill["reading"]["complete_test_count"] == 2
        assert by_skill["writing"]["complete_test_count"] == 1
        assert by_skill["speaking"]["complete_test_count"] == 1

        pending = snap["closed_loop"]["pending_reviews"]
        assert len(pending) == 6
        assert [(p["skill"], p["title"], p["passed_drill_count"], p["total_drill_count"], p["target_record_id"]) for p in pending] == [
            ("reading", "剑16 Test 2", 0, 8, r4),
            ("speaking", "剑16 Test 1", 0, 19, s_ids[0]),
            ("listening", "剑16 Test 2", 0, 4, l_t2),
            ("writing", "剑16 Test 1", 1, 16, w1),
            ("listening", "剑16 Test 1", 0, 28, l_ids[0]),
            ("reading", "剑16 Test 1", 0, 16, r1),
        ]

    @pytest.mark.requires_macos
    def test_dashboard_cache_invalidates_on_drill_pass_and_clip_mutation(self, tmp_path: Path) -> None:
        if not has_swift_module("IELTSData"):
            pytest.skip("IELTSData.swiftmodule not built yet")
        db_path = tmp_path / "cache_invalidation.db"
        init_db(db_path)
        with open_conn(db_path) as conn:
            lid = int(conn.execute(
                "INSERT INTO practice_logs (practiced_date, skill, test_name, raw_score) "
                "VALUES ('2026-12-10', 'reading', '剑16 Test 1 Passage 1', 10);"
            ).lastrowid)
            drill_id = _insert_cloze_drill(conn, skill="reading", log_id=lid, sort_order=0, is_passed=0)
            conn.commit()

        swift_code = f"""
import Foundation
import IELTSData

@main
struct CacheProbe {{
    static func main() throws {{
        let db = try DatabaseManager(path: {json.dumps(str(db_path))})
        let s0 = try db.fetchDashboardSnapshot()
        precondition(s0.closedLoop.pendingReviews.count == 1, "Expected 1 pending review initially")
        precondition(s0.closedLoop.clipLoop.totalCount == 0, "Expected 0 clips initially")

        _ = try db.recordReviewDrillAttempt(drillID: {drill_id}, passed: true)
        let s1 = try db.fetchDashboardSnapshot()
        precondition(s1.closedLoop.pendingReviews.isEmpty, "Expected drill pass to invalidate dashboard cache")

        let clip = try db.upsertStudyClip(
            selectedText: "ubiquitous", contextSentence: "Smartphones are ubiquitous today.",
            highlightStart: 16, highlightEnd: 26, skill: .reading, sourceTest: "剑16 Test 1 Passage 1"
        ).clip
        let s2 = try db.fetchDashboardSnapshot()
        precondition(s2.closedLoop.clipLoop.totalCount == 1 && s2.closedLoop.clipLoop.unmasteredCount == 1 && s2.closedLoop.clipLoop.readyDueCount == 1,
                     "Expected clip insert to invalidate dashboard cache")

        _ = try db.updateStudyClipPriority(id: clip.id, priority: .high)
        _ = try db.toggleStudyClipMastered(id: clip.id, isMastered: true)
        let s3 = try db.fetchDashboardSnapshot()
        precondition(s3.closedLoop.clipLoop.masteredCount == 1 && s3.closedLoop.clipLoop.readyDueCount == 0,
                     "Expected clip mastery update to invalidate dashboard cache")

        // Non-clip mutation invalidates dashboard core but preserves .studyClips summary cache
        try db.updateSetting(key: "stage1_overall", value: "6.5")
        let s4 = try db.fetchDashboardSnapshot()
        precondition(s4.closedLoop.clipLoop == s3.closedLoop.clipLoop,
                     "Expected non-clip dashboard refresh to preserve clip loop summary")
        print("OK")
    }}
}}
"""
        out = compile_and_run_swift(tmp_path, "dashboard_cache_probe", swift_code, modules=("IELTSData",), parse_as_library=True)
        assert out.strip() == "OK", f"CacheProbe failed:\n{out}"

    def test_clip_loop_summary_read_cache_domain_contracts(self) -> None:
        dm_src = (APP_SOURCES / "Data" / "DatabaseManager.swift").read_text(encoding="utf-8")
        dash_src = (APP_SOURCES / "Data" / "DatabaseManager+Dashboard.swift").read_text(encoding="utf-8")
        assert "var dashboardClipLoopSummaries: [Int: DashboardClipLoopSummary] = [:]" in dm_src
        clear_body = extract_method_body(dm_src, r"\bmutating\s+func\s+clear\s*\([^)]*\)\s*\{")
        study_clips_idx = clear_body.index("if domains.contains(.studyClips)")
        study_clips_block = extract_brace_block(clear_body, clear_body.index("{", study_clips_idx))
        assert "dashboardClipLoopSummaries = [:]" in study_clips_block
        assert "domainInFlight.hasAny(in: .studyClips)" in dash_src
        assert "readCache.dashboardClipLoopSummaries[dayKey]" in dash_src
        assert "cache.dashboardClipLoopSummaries" in dash_src

    def test_dashboard_view_closed_loop_layout_and_live_refresh_contracts(self) -> None:
        dv = DASHBOARD_VIEW_SWIFT.read_text(encoding="utf-8")
        assert "import IELTSWeb" not in dv
        for removed in (
            "PlanTaskRow", "activePlan", "circleEmpty", "tickCircle", "onToggleTask", "onNavigateTaskTarget",
            "近 7 天完成", "冷却中", "条待补释", "recent7dCompleteTests", "coolingDownCount", "needsEnrichmentCount",
            "去刷题", "ClosedLoopHeaderActionButton", "未掌握",
        ):
            assert removed not in dv, f"Legacy/slimmed token still present in DashboardView.swift: {removed}"

        idx_p = dv.find("practiceVolumeSection(")
        idx_r = dv.find("pendingReviewsSection(")
        idx_c = dv.find("clipConsolidationSection(")
        assert -1 not in (idx_p, idx_r, idx_c) and idx_p < idx_r < idx_c

        practice_sec = extract_method_body(dv, r"\bprivate\s+func\s+practiceVolumeSection\b[^{]*\{")
        assert 'Text("已刷题")' in practice_sec and "Spacer(minLength: DS.Space.s2)" in practice_sec
        assert r'Text("\(volume.totalCompleteTests) 套")' in practice_sec
        assert "PracticeSkillRow(item: item) { onOpenPractice(item.skill) }.equatable()" in practice_sec

        pending_sec = extract_method_body(dv, r"\bprivate\s+func\s+pendingReviewsSection\b[^{]*\{")
        assert 'Text("待复盘")' in pending_sec and "Spacer(minLength: DS.Space.s2)" in pending_sec
        assert "Self.pendingHeaderSummary(" in pending_sec
        assert '"已清零"' in dv

        clip_sec = extract_method_body(dv, r"\bprivate\s+func\s+clipConsolidationSection\b[^{]*\{")
        assert 'Text("词句巩固")' in clip_sec and "Spacer(minLength: DS.Space.s2)" in clip_sec
        assert "Self.clipHeaderSummary(for: clipLoop)" in clip_sec
        for tok in ('"0 待掌握"', r'\(clipLoop.unmasteredCount) 待掌握', '"已掌握"'):
            assert tok in dv, f"Missing clip header summary token: {tok}"

        skill_row_idx = dv.index("private struct PracticeSkillRow: View, Equatable")
        skill_row_block = extract_brace_block(dv, dv.index("{", skill_row_idx))
        for tok in (
            "ClosedLoopInteractiveRow(",
            "applyOverhang: false",
            "action: action",
            r'.obsControlId("dashboard_practice_\(item.skill.rawValue)")',
            '.obsEntityContext(["skill": item.skill.rawValue])',
        ):
            assert tok in skill_row_block, f"PracticeSkillRow missing {tok}"

        interactive_row_idx = dv.index("private struct ClosedLoopInteractiveRow<Content: View>: View")
        interactive_row_block = extract_brace_block(dv, dv.index("{", interactive_row_idx))
        for tok in (
            "DSPressableButton(action: action)",
            "DS.Space.menuRowHeight",
            "Reicon(.arrowRight5",
            ".intentReveal(isVisible:",
            ".dsTrackHover($isHovered)",
        ):
            assert tok in interactive_row_block, f"ClosedLoopInteractiveRow missing {tok}"

        assert "private let onOpenPractice: (Skill) -> Void" in dv
        main_win = MAIN_WINDOW_VIEW_SWIFT.read_text(encoding="utf-8")
        assert "onOpenPractice: { controller.openPracticeFromDashboard(skill: $0) }" in main_win

        assert "DS.Space.menuRowHeight * 5 + DS.Space.s1 * 4" in dv
        assert "ScrollView(.vertical, showsIndicators: false)" in dv
        assert "LazyVStack(" in dv
        assert ".frame(height: Self.pendingReviewsScrollHeight" in dv
        assert "pending.prefix(" not in dv

        ctrl = WORKBENCH_CONTROLLER_SWIFT.read_text(encoding="utf-8")
        assert "func notifyExternalClipSaved()" in ctrl
        notify_start = ctrl.index("func notifyExternalClipSaved()")
        notify_slice = ctrl[notify_start : notify_start + 260]
        assert "needsDashboardRefreshOnActivation = true" in notify_slice

        clips_view = VOCAB_CLIPS_VIEW_SWIFT.read_text(encoding="utf-8")
        assert clips_view.count("onClipsMutated(true)") >= 3

        wv = WEBVIEW_SWIFT.read_text(encoding="utf-8")
        for dead in ("PlanTask", "catalogFocus", "PendingCatalogFocus"):
            assert dead not in wv, f"Dead code token revived in KoolearnWebView.swift: {dead}"
        open_body = extract_method_body(wv, r"\bpublic\s+func\s+openCambridgePractice\b[^{]*\{")
        for tok in (
            "KoolearnPracticeTab.cambridgeURL(for: skill)",
            "activeTab != .cambridge",
            "!webProcessTerminatedNeedsManualReload",
            "!didLastNavigationFail",
            "Self.sameNormalizedPath(current, targetURL)",
            "load(url: targetURL)",
        ):
            assert tok in open_body, f"openCambridgePractice missing {tok}"

    @pytest.mark.requires_macos
    def test_cambridge_practice_skill_urls_and_cold_start_pending_navigation(self, tmp_path: Path) -> None:
        if not has_swift_module("IELTSWeb"):
            pytest.skip("IELTSWeb.swiftmodule not built yet")
        db_path = tmp_path / "skill_jump_obs.db"
        init_db(db_path)

        swift_code = f"""
import Foundation
import IELTSData
import IELTSWeb

@main
struct SkillJumpProbe {{
    @MainActor
    static func main() async throws {{
        let expected: [(Skill, String)] = [
            (.listening, "https://liuxue.koolearn.com/ielts/practice/listen/"),
            (.reading, "https://liuxue.koolearn.com/ielts/practice/read/"),
            (.writing, "https://liuxue.koolearn.com/ielts/practice/write/"),
            (.speaking, "https://liuxue.koolearn.com/ielts/practice/speak/"),
        ]
        for (skill, urlStr) in expected {{
            let resolved = KoolearnPracticeTab.cambridgeURL(for: skill)
            precondition(resolved.absoluteString == urlStr, "Unexpected URL for \\(skill): \\(resolved.absoluteString)")
        }}
        precondition(
            KoolearnPracticeTab.cambridge.url == KoolearnPracticeTab.cambridgeURL(for: .listening),
            "Cambridge tab default URL should match listening skill URL"
        )

        let db = try DatabaseManager(path: {json.dumps(str(db_path))})
        let recorder = ObservabilityRecorder(database: db, sessionId: "sess-skill-jump", flushBatchSize: 20, flushIntervalSeconds: 60)
        let suite = UserDefaults(suiteName: "test.skill.jump.\\(UUID().uuidString)")!
        let web = KoolearnWebController(userDefaults: suite)
        web.configureDatabaseManager(db)
        web.configureAttachmentStore(db.attachmentStore)
        web.observabilityRecorder = recorder

        // Cold-start (webView == nil): starting from another tab, jumping to any skill must set activeTab = .cambridge and pendingNavigationURL
        web.selectTab(.mock)
        precondition(web.activeTab == .mock && web.pendingNavigationURL == KoolearnPracticeTab.mock.url)

        for (skill, urlStr) in expected {{
            web.openCambridgePractice(skill: skill)
            precondition(web.activeTab == .cambridge, "Expected .cambridge tab after jumping to \\(skill)")
            precondition(
                web.pendingNavigationURL?.absoluteString == urlStr,
                "Cold-start pending URL mismatch for \\(skill): \\(String(describing: web.pendingNavigationURL))"
            )
        }}

        // Cold-start reload before WKWebView attaches must preserve the pending skill URL rather than falling back to /listen/
        web.openCambridgePractice(skill: .writing)
        web.reload()
        precondition(
            web.pendingNavigationURL?.absoluteString == "https://liuxue.koolearn.com/ielts/practice/write/",
            "reload() while webView == nil clobbered pending skill URL: \\(String(describing: web.pendingNavigationURL))"
        )

        web.tearDown()
        _ = await recorder.flushNow()
        print("OK")
    }}
}}
"""
        out = compile_and_run_swift(
            tmp_path,
            "skill_jump_probe",
            swift_code,
            modules=("IELTSWeb", "IELTSData"),
            frameworks=("WebKit", "AppKit", "AVFoundation"),
            parse_as_library=True,
        )
        assert out.strip() == "OK", f"SkillJumpProbe failed:\n{out}"

        with open_conn(db_path, row_factory=sqlite3.Row) as conn:
            rows = [
                dict(r)
                for r in conn.execute(
                    "SELECT event_type, entity_type, entity_id, meta_json FROM obs_ui_events WHERE event_type = 'practice_nav' ORDER BY id ASC;"
                ).fetchall()
            ]
        skill_events = [r for r in rows if json.loads(r["meta_json"] or "{}").get("action") == "open_cambridge_skill"]
        assert [json.loads(r["meta_json"])["path"] for r in skill_events] == [
            "/ielts/practice/listen",
            "/ielts/practice/read",
            "/ielts/practice/write",
            "/ielts/practice/speak",
            "/ielts/practice/write",
        ]
        assert all(json.loads(r["meta_json"]).get("tab") == "cambridge" for r in skill_events)

    def test_stage1_shell_dashboard_and_practice_polish_contracts(self) -> None:
        dv = DASHBOARD_VIEW_SWIFT.read_text(encoding="utf-8")
        dc = (VIEWS_DIR / "Dashboard" / "DashboardCharts.swift").read_text(encoding="utf-8")
        main_win = MAIN_WINDOW_VIEW_SWIFT.read_text(encoding="utf-8")
        ctrl = WORKBENCH_CONTROLLER_SWIFT.read_text(encoding="utf-8")
        practice = (VIEWS_DIR / "Practice" / "PracticeStudioView.swift").read_text(encoding="utf-8")
        capture_sheet = (VIEWS_DIR / "Practice" / "CaptureSheetView.swift").read_text(encoding="utf-8")

        for tok in ("showDelayedSkeleton", "DSSkeletonBar(", "DSIndeterminateHairline(", "PendingCaptureNoticeRow("):
            assert tok in dv, f"DashboardView missing Stage 1 polish token: {tok}"
        top_row = extract_method_body(dv, r"\bprivate\s+func\s+topMetricRow\b[^{]*\{")
        for forbidden in ("detail:", "overallDetail", "detailText", "已达标", "目标日已到"):
            assert forbidden not in top_row, f"DashboardView topMetricRow must not render 3rd-line detail subtitles ({forbidden})"
        skill_col_idx = dv.index("private struct SkillMetricSelectorColumn:")
        skill_col = extract_brace_block(dv, dv.index("{", skill_col_idx))
        assert "detail:" not in skill_col and "detailText" not in skill_col
        metric_skeleton = extract_method_body(dv, r"\bfunc\s+metricSkeleton\b[^{]*\{")
        assert metric_skeleton.count("DSSkeletonBar(") == 2
        for tok in ("虚线为底线", "暂无分数走势", "fullLabel", "emptyDetail"):
            assert tok in dc, f"DashboardCharts missing Stage 1 polish token: {tok}"
        for tok in ("WorkbenchRefreshHairlineOverlay", "DatabaseInitErrorView", "DSInlineDisclosure("):
            assert tok in main_win, f"MainWindowView missing Stage 1 polish token: {tok}"
        for forbidden in ("shortcutHint", "SidebarPracticeTrailingView"):
            assert forbidden not in main_win, f"MainWindowView must not show inline sidebar shortcut hints ({forbidden})"
            assert forbidden not in ctrl, f"WorkbenchController must not expose unused sidebar shortcutHint ({forbidden})"
        app_raw = (APP_SOURCES / "App" / "IELTSWorkbenchApp.swift").read_text(encoding="utf-8")
        assert '.keyboardShortcut(",", modifiers: .command)' in app_raw
        assert 'KeyEquivalent(Character("\\(idx + 1)"))' in app_raw
        for tok in ("refreshingStore", "isLoadingInitial", "openPracticePendingCaptures()", "copyDatabasePathToPasteboard()"):
            assert tok in ctrl, f"WorkbenchController missing Stage 1 polish token: {tok}"
        for tok in ("PracticeLoginNoticeBar", "PracticeOfflineFallbackHost", "handlePureModeToggle", "DSIndeterminateHairline("):
            assert tok in practice, f"PracticeStudioView missing Stage 1 polish token: {tok}"
        for tok in ("showOnlyAttentionItems", "updateStatusBadge", "查看快照来源信息", "重试存入", "DSIndeterminateHairline("):
            assert tok in capture_sheet, f"CaptureSheetView missing Stage 1 polish token: {tok}"

    def test_stage2_shell_dashboard_and_practice_observability_wiring(self) -> None:
        app_raw = (APP_SOURCES / "App" / "IELTSWorkbenchApp.swift").read_text(encoding="utf-8")
        ctrl_raw = WORKBENCH_CONTROLLER_SWIFT.read_text(encoding="utf-8")
        dv_raw = DASHBOARD_VIEW_SWIFT.read_text(encoding="utf-8")
        practice_raw = (VIEWS_DIR / "Practice" / "PracticeStudioView.swift").read_text(encoding="utf-8")
        capture_raw = (VIEWS_DIR / "Practice" / "CaptureSheetView.swift").read_text(encoding="utf-8")

        assert "hitchThresholdMs: 32.0" in app_raw and "hangThresholdMs: 250.0" in app_raw
        for tok in (
            "recordScreenImpression(",
            "recordNavigationLatency(",
            "recordFunnelTransition(",
            "startTrace(",
            "recordErrorAndRecovery(",
            "sampleDatabaseStorage(",
            "recordWALCheckpoint(",
            "recordViewRender(",
        ):
            assert tok in ctrl_raw, f"WorkbenchController missing Stage 2 observability hook: {tok}"
        for tok in ("recordEdgeState(", "recordViewRender(", "UnobservedBox(Set<String>())", ".emptyDB", ".untestedSkill", ".zeroPendingReview", ".allGoalsMet"):
            assert tok in dv_raw, f"DashboardView missing Stage 2 observability hook: {tok}"
        for tok in ("recordOptimisticUpdate(", "recordEdgeState(", "recordErrorAndRecovery(", "recordCaptureDedup(", ".authRequired", ".offlineOrNetwork"):
            assert tok in practice_raw, f"PracticeStudioView missing Stage 2 observability hook: {tok}"
        for tok in ("startTrace(", "recordOptimisticUpdate(", "recordEdgeState(", "recordErrorAndRecovery(", ".capturePartial", ".captureDuplicate"):
            assert tok in capture_raw, f"CaptureSheetView missing Stage 2 observability hook: {tok}"
