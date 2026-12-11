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
            INSERT INTO review_drills (skill, drill_kind, log_id, writing_submission_id, sort_order, payload_json, is_passed)
            VALUES (?, 'cloze', ?, ?, ?, ?, ?);
            """,
            (skill, log_id, writing_id, sort_order, payload, is_passed),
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
                skill, drill_kind, speaking_session_id, speaking_turn_id, sort_order,
                payload_json, review_status, is_passed
            )
            VALUES ('speaking', 'spoken_retell', ?, ?, ?, ?, ?, ?);
            """,
            (session_id, speaking_turn_id, sort_order, payload, resolved_status, is_passed),
        ).lastrowid
    )


class TestDashboardClosedLoopPracticeVolume:
    def test_four_skill_per_test_counting_with_writing_reconciliation_and_speaking_turns(
        self, tmp_path: Path
    ) -> None:
        db_path = tmp_path / "closed_loop_volume.db"
        init_db(db_path)

        with open_conn(db_path) as conn:
            # 1. Listening:
            # - 剑16 Test 1 (Parts 1..4 on 2026-12-04 -> exact 7d boundary for now=2026-12-10 -> included!)
            for part in (1, 2, 3, 4):
                conn.execute(
                    "INSERT INTO practice_logs (practiced_date, skill, test_name, raw_score, total_questions, part_breakdown_json) "
                    "VALUES ('2026-12-04', 'listening', ?, 8, 10, ?);",
                    (f"剑16 Test 1 Part {part}", json.dumps({f"p{part}": 8})),
                )
            # - 剑16 Test 2 (Part 1 only -> in_progress)
            conn.execute(
                "INSERT INTO practice_logs (practiced_date, skill, test_name, raw_score, total_questions, part_breakdown_json) "
                "VALUES ('2026-12-08', 'listening', '剑16 Test 2 Part 1', 7, 10, '{\"p1\":7}');"
            )
            # - 剑15 Test 1 full 40-question log on 2026-12-03 (7 days before 2026-12-10 -> OUTSIDE [today-6d...today]!)
            conn.execute(
                "INSERT INTO practice_logs (practiced_date, skill, test_name, raw_score, band_score, total_questions) "
                "VALUES ('2026-12-03', 'listening', '剑15 Test 1', 30, 7.0, 40);"
            )
            # - Unnamed single-section drill -> standalone
            conn.execute(
                "INSERT INTO practice_logs (practiced_date, skill, test_name, raw_score, total_questions, part_breakdown_json) "
                "VALUES ('2026-12-09', 'listening', '精听单节 Part 3', 6, 10, '{\"p3\":6}');"
            )
            # - Unnamed full mock (40 questions, future date 2026-12-11 -> complete, NOT in [today-6d...today])
            conn.execute(
                "INSERT INTO practice_logs (practiced_date, skill, test_name, raw_score, band_score, total_questions) "
                "VALUES ('2026-12-11', 'listening', '全真模考听力', 32, 7.5, 40);"
            )

            # 2. Reading:
            # - Cross-alias C18-T1-P1 + Cambridge 18 Test 1 Passage 2 + 剑雅18 Test 1 Passage 3 -> 1 complete Test (recent7d)
            for idx, name in enumerate(
                ("C18-T1-P1", "Cambridge 18 Test 1 Passage 2", "剑雅18 Test 1 Passage 3"), start=1
            ):
                conn.execute(
                    "INSERT INTO practice_logs (practiced_date, skill, test_name, raw_score, total_questions, part_breakdown_json) "
                    "VALUES ('2026-12-10', 'reading', ?, 11, 13, ?);",
                    (name, json.dumps({f"p{idx}": 11})),
                )
            # - 剑17 Test 3 Passage 1 + 2 -> in_progress
            conn.execute(
                "INSERT INTO practice_logs (practiced_date, skill, test_name, raw_score, total_questions, part_breakdown_json) "
                "VALUES ('2026-12-09', 'reading', '剑17 Test 3 Passage 1', 10, 13, '{\"p1\":10}');"
            )
            conn.execute(
                "INSERT INTO practice_logs (practiced_date, skill, test_name, raw_score, total_questions, part_breakdown_json) "
                "VALUES ('2026-12-09', 'reading', '剑17 Test 3 Passage 2', 9, 13, '{\"p2\":9}');"
            )
            # - Book-only without Test number -> standalone (allowBookSeries=false)
            conn.execute(
                "INSERT INTO practice_logs (practiced_date, skill, test_name, raw_score, total_questions, part_breakdown_json) "
                "VALUES ('2026-12-09', 'reading', '剑16 Passage 2', 10, 13, '{\"p2\":10}');"
            )

            # 3. Writing:
            # - Sub 1 has raw test_name='剑16', reconciled via linked practice_log -> '剑16 Test 1 Task 1'
            w1_id = int(
                conn.execute(
                    "INSERT INTO writing_submissions (task_type, test_name, prompt_text, essay_text, word_count, status, band_overall, created_at, capture_fingerprint) "
                    "VALUES ('task1', '剑16', 'Chart', 'Essay 1', 165, 'graded', 6.0, '2026-12-05 10:00:00', 'fp:w1');"
                ).lastrowid
            )
            conn.execute(
                "INSERT INTO practice_logs (practiced_date, skill, test_name, band_score, writing_submission_id, capture_fingerprint) "
                "VALUES ('2026-12-05', 'writing', '剑16 Test 1 Task 1', 6.0, ?, 'fp:w1');",
                (w1_id,),
            )
            # - Sub 2 is '剑16 Test 1 Task 2' -> pairs with Sub 1 into 1 complete Writing Test (recent7d)
            conn.execute(
                "INSERT INTO writing_submissions (task_type, test_name, prompt_text, essay_text, word_count, status, band_overall, created_at) "
                "VALUES ('task2', '剑16 Test 1 Task 2', 'Opinion', 'Essay 2', 270, 'graded', 6.5, '2026-12-07 10:00:00');"
            )
            # - Partial named test: 剑17 Test 2 Task 1 -> in_progress
            conn.execute(
                "INSERT INTO writing_submissions (task_type, test_name, prompt_text, essay_text, word_count, status, created_at) "
                "VALUES ('task1', '剑17 Test 2 Task 1', 'Map', 'Essay 3', 155, 'submitted', '2026-12-08 10:00:00');"
            )
            # - Bare '剑16' WITHOUT linked log -> standalone (must NOT pair with 剑16 Test 1!)
            conn.execute(
                "INSERT INTO writing_submissions (task_type, test_name, prompt_text, essay_text, word_count, status, created_at) "
                "VALUES ('task2', '剑16', 'Bare book essay', 'Essay 4', 260, 'submitted', '2026-12-08 12:00:00');"
            )

            # 4. Speaking:
            # - Named Test 剑16 Test 1: Session A (part_scope='part1') + Session B (part_scope='part2', turns cover parts 2 & 3) -> 1 complete Test!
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
            # - Named Test 剑16 Test 2: only Part 1 -> in_progress
            conn.execute(
                "INSERT INTO speaking_sessions (practiced_date, topic_title, part_scope, status) "
                "VALUES ('2026-12-09', '剑16 Test 2 Part 1', 'part1', 'recorded');"
            )
            # - Unnamed full mock with misleading 'Part 2' in title but turns covering Parts 1, 2, 3 -> 1 complete Test (recent7d)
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
            # - Unnamed single-part drill -> standalone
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


class TestDashboardClosedLoopPendingReviews:
    def test_option_b_grouping_status_priority_target_resolution_and_zero_truncation(self, tmp_path: Path) -> None:
        db_path = tmp_path / "closed_loop_pending.db"
        init_db(db_path)

        with open_conn(db_path) as conn:
            # Group 1 (Reading 剑16 Test 1): mixed status
            # - Passage 1: all drills passed (2/2) -> NOT pending, still aggregated into total/passed drills
            # - Passage 2: pending drills (1/3) -> winning kind = pending_drills, targetRecordId = r_p2, part = 2
            # - Passage 3: wrong question unanalyzed -> pending_grading
            r_p1 = int(conn.execute(
                "INSERT INTO practice_logs (practiced_date, skill, test_name, raw_score, total_questions) "
                "VALUES ('2026-12-04', 'reading', '剑16 Test 1 Passage 1', 12, 13);"
            ).lastrowid)
            _insert_cloze_drill(conn, skill="reading", log_id=r_p1, sort_order=0, is_passed=1)
            _insert_cloze_drill(conn, skill="reading", log_id=r_p1, sort_order=1, is_passed=1)

            r_p2 = int(conn.execute(
                "INSERT INTO practice_logs (practiced_date, skill, test_name, raw_score, total_questions) "
                "VALUES ('2026-12-05', 'reading', '剑16 Test 1 Passage 2', 10, 13);"
            ).lastrowid)
            _insert_cloze_drill(conn, skill="reading", log_id=r_p2, sort_order=0, is_passed=1)
            _insert_cloze_drill(conn, skill="reading", log_id=r_p2, sort_order=1, is_passed=0)
            _insert_cloze_drill(conn, skill="reading", log_id=r_p2, sort_order=2, is_passed=0)

            r_p3 = int(conn.execute(
                "INSERT INTO practice_logs (practiced_date, skill, test_name, raw_score, total_questions) "
                "VALUES ('2026-12-06', 'reading', '剑16 Test 1 Passage 3', 12, 14);"
            ).lastrowid)
            conn.execute(
                "INSERT INTO question_items (log_id, q_num, part, user_answer, correct_answer, is_correct) "
                "VALUES (?, 27, 3, 'NO', 'YES', 0);",
                (r_p3,),
            )

            # Group 2 (Listening 剑16 Test 1): zero wrong/guessed and zero drills -> EXCLUDED completely
            l_clean = int(conn.execute(
                "INSERT INTO practice_logs (practiced_date, skill, test_name, raw_score, total_questions) "
                "VALUES ('2026-12-09', 'listening', '剑16 Test 1 Part 1', 10, 10);"
            ).lastrowid)
            conn.execute(
                "INSERT INTO question_items (log_id, q_num, part, user_answer, correct_answer, is_correct, is_guessed) "
                "VALUES (?, 1, 1, 'park', 'park', 1, 0);",
                (l_clean,),
            )

            # Group 3 (Listening 剑16 Test 2): analyzed via agy_diagnosis only (agy_error_type empty), 0 drills -> missing_drills
            l_missing = int(conn.execute(
                "INSERT INTO practice_logs (practiced_date, skill, test_name, raw_score, total_questions) "
                "VALUES ('2026-12-09', 'listening', '剑16 Test 2 Part 2', 8, 10);"
            ).lastrowid)
            conn.execute(
                "INSERT INTO question_items (log_id, q_num, part, user_answer, correct_answer, is_correct, agy_diagnosis) "
                "VALUES (?, 11, 2, 'A', 'B', 0, 'Missed speaker self-correction');",
                (l_missing,),
            )

            # Group 4 (Writing 剑17 Test 1): ungraded submitted -> pending_grading
            w_ungraded = int(conn.execute(
                "INSERT INTO writing_submissions (task_type, test_name, prompt_text, essay_text, word_count, status, created_at) "
                "VALUES ('task2', '剑17 Test 1 Task 2', 'Prompt', 'Body', 260, 'submitted', '2026-12-10 09:00:00');"
            ).lastrowid)

            # Group 5 (Speaking 剑17 Test 1): graded with 0 drills -> missing_drills
            s_missing = int(conn.execute(
                "INSERT INTO speaking_sessions (practiced_date, topic_title, part_scope, status, band_overall) "
                "VALUES ('2026-12-10', '剑17 Test 1 Part 1', 'part1', 'graded', 6.5);"
            ).lastrowid)

            # Standalone records + extra pending tests to prove ZERO truncation (>10 items)
            for idx in range(1, 10):
                lid = int(conn.execute(
                    "INSERT INTO practice_logs (practiced_date, skill, test_name, raw_score, total_questions) "
                    "VALUES (?, 'listening', ?, 7, 10);",
                    (f"2026-11-{10 + idx:02d}", f"随机精听 #{idx}"),
                ).lastrowid)
                _insert_cloze_drill(conn, skill="listening", log_id=lid, sort_order=0, is_passed=0)

            # Pending raw captures (2 pending, 1 parsed, 1 failed -> pending_capture_count == 2)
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
        # 1 (R C16T1) + 9 (standalone L pending_drills) + 1 (W C17T1 pending_grading) + 2 (S C17T1 & L C16T2 missing_drills) = 13
        assert len(pending) == 13
        assert all(item["id"] != "listening::cambridge:16:test:1" for item in pending)

        # Verify strict kind bucket ordering: pending_drills -> pending_grading -> missing_drills
        kinds = [item["kind"] for item in pending]
        assert kinds == ["pending_drills"] * 10 + ["pending_grading"] * 1 + ["missing_drills"] * 2

        # First item is Reading 剑16 Test 1 (latest date 2026-12-06 > 2026-11-xx)
        first = pending[0]
        assert first == {
            "id": "reading::cambridge:16:test:1",
            "skill": "reading",
            "title": "剑16 Test 1",
            "kind": "pending_drills",
            "passed_drill_count": 3,      # 2 (P1) + 1 (P2)
            "submitted_drill_count": 0,
            "total_drill_count": 5,       # 2 (P1) + 3 (P2)
            "pending_unit_count": 2,      # P2 + P3
            "total_unit_count": 3,        # P1 + P2 + P3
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
            # Session A (剑17 Test 2): 1 passed + 2 submitted out of 3 -> awaiting AGY ("待 AGY")
            sa_id = int(
                conn.execute(
                    "INSERT INTO speaking_sessions (practiced_date, topic_title, part_scope, status, band_overall) "
                    "VALUES ('2026-12-10', '剑17 Test 2 Part 1', 'part1', 'graded', 6.5);"
                ).lastrowid
            )
            _insert_speaking_drill(conn, session_id=sa_id, sort_order=0, is_passed=1, review_status="passed")
            _insert_speaking_drill(conn, session_id=sa_id, sort_order=1, is_passed=0, review_status="submitted")
            _insert_speaking_drill(conn, session_id=sa_id, sort_order=2, is_passed=0, review_status="submitted")

            # Session B (剑17 Test 3): 1 passed + 1 submitted + 1 retry + 1 pending out of 4 -> partially recorded ("已录 2/4")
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

            # Session C (剑17 Test 4): retest submitted on an already-passed drill MUST NOT double-count into submitted_drill_count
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
        assert item_c["passed_drill_count"] == 1
        assert item_c["submitted_drill_count"] == 0
        assert item_c["total_drill_count"] == 2

        # DashboardView PendingReviewRow statusText contract for "待 AGY" and "已录 X/Y"
        dv = DASHBOARD_VIEW_SWIFT.read_text(encoding="utf-8")
        pending_row_idx = dv.index("private struct PendingReviewRow: View, Equatable")
        pending_row_block = extract_brace_block(dv, dv.index("{", pending_row_idx))
        status_body = extract_method_body(pending_row_block, r"\bprivate\s+var\s+statusText\s*:\s*String\s*\{")
        assert "item.submittedDrillCount > 0 && (item.passedDrillCount + item.submittedDrillCount) >= item.totalDrillCount" in status_body
        assert 'return "待 AGY"' in status_body
        assert r'return "已录 \(item.passedDrillCount + item.submittedDrillCount)/\(item.totalDrillCount)"' in status_body
        assert r'return "\(item.passedDrillCount)/\(item.totalDrillCount)"' in status_body


class TestDashboardClosedLoopStudyClips:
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
                    # 1. Unmastered streak 0 -> ready
                    ("c1", "Sentence 1", "释义1", 0, 0, None, 0, None, "2026-12-10 08:00:00"),
                    # 2. Unmastered streak 1, recalled 1d ago -> cooling down (not ready)
                    ("c2", "Sentence 2", "释义2", 3, 0, None, 1, "2026-12-09 09:00:00", "2026-12-09 09:00:00"),
                    # 3. Unmastered streak 1, recalled 2d ago -> ready!
                    ("c3", "Sentence 3", "", 2, 0, None, 1, "2026-12-08 09:00:00", "2026-12-08 09:00:00"),
                    # 4. Unmastered streak 2, recalled 4d ago -> cooling down (not ready)
                    ("c4", "Sentence 4", "释义4", 2, 0, None, 2, "2026-12-06 09:00:00", "2026-12-06 09:00:00"),
                    # 5. Unmastered streak 2, recalled 7d ago -> ready!
                    ("c5", "Sentence 5", "释义5", 3, 0, None, 2, "2026-12-03 09:00:00", "2026-12-03 09:00:00"),
                    # 6. Mastered verified 20d ago -> NOT due for spot check
                    ("c6", "Sentence 6", "释义6", 3, 1, "2026-11-20 09:00:00", 3, "2026-11-20 09:00:00", "2026-11-20 09:00:00"),
                    # 7. Mastered verified 21d ago -> DUE for long-term spot check!
                    ("c7", "Sentence 7", "   ", 1, 1, "2026-11-19 09:00:00", 3, "2026-11-19 09:00:00", "2026-11-19 09:00:00"),
                ],
            )
            conn.commit()

        snap = _snapshot(db_path, now="2026-12-10 12:00:00")
        assert snap["closed_loop"]["clip_loop"] == {
            "ready_due_count": 4,   # 3 ready unmastered + 1 due spot check
            "unmastered_count": 5,
            "mastered_count": 2,
            "total_count": 7,
        }


class TestDashboardClosedLoopRealShapeAndContracts:
    def test_real_db_shaped_fixture_matches_expected_volume_and_pending_order(self, tmp_path: Path) -> None:
        db_path = tmp_path / "real_shaped.db"
        init_db(db_path)

        with open_conn(db_path) as conn:
            # Reading C16T1 (3 passages, 2026-12-04..05) + C16T2 (3 passages, 2026-12-08)
            r1 = int(conn.execute("INSERT INTO practice_logs (practiced_date, skill, test_name, raw_score, total_questions, part_breakdown_json) VALUES ('2026-12-04', 'reading', '剑16 Test 1 Passage 1', 12, 13, '{\"p1\":12}');").lastrowid)
            r2 = int(conn.execute("INSERT INTO practice_logs (practiced_date, skill, test_name, raw_score, total_questions, part_breakdown_json) VALUES ('2026-12-05', 'reading', '剑16 Test 1 Passage 2', 6, 13, '{\"p2\":6}');").lastrowid)
            r3 = int(conn.execute("INSERT INTO practice_logs (practiced_date, skill, test_name, raw_score, total_questions, part_breakdown_json) VALUES ('2026-12-05', 'reading', '剑16 Test 1 Passage 3', 11, 14, '{\"p3\":11}');").lastrowid)
            for lid, count in ((r1, 4), (r2, 9), (r3, 3)):
                for i in range(count):
                    _insert_cloze_drill(conn, skill="reading", log_id=lid, sort_order=i, is_passed=0)

            r4 = int(conn.execute("INSERT INTO practice_logs (practiced_date, skill, test_name, raw_score, total_questions, part_breakdown_json) VALUES ('2026-12-08', 'reading', '剑16 Test 2 Passage 1', 9, 13, '{\"p1\":9}');").lastrowid)
            r5 = int(conn.execute("INSERT INTO practice_logs (practiced_date, skill, test_name, raw_score, total_questions, part_breakdown_json) VALUES ('2026-12-08', 'reading', '剑16 Test 2 Passage 2', 12, 13, '{\"p2\":12}');").lastrowid)
            r6 = int(conn.execute("INSERT INTO practice_logs (practiced_date, skill, test_name, raw_score, total_questions, part_breakdown_json) VALUES ('2026-12-08', 'reading', '剑16 Test 2 Passage 3', 11, 14, '{\"p3\":11}');").lastrowid)
            for lid, count in ((r4, 4), (r5, 1), (r6, 3)):
                for i in range(count):
                    _insert_cloze_drill(conn, skill="reading", log_id=lid, sort_order=i, is_passed=0)

            # Listening C16T1 (Parts 1..4, 2026-12-05) + C16T2 (Part 1, 2026-12-07)
            l_ids = []
            for part, drill_n in ((1, 5), (2, 8), (3, 9), (4, 6)):
                lid = int(conn.execute(
                    "INSERT INTO practice_logs (practiced_date, skill, test_name, raw_score, total_questions, part_breakdown_json) "
                    "VALUES ('2026-12-05', 'listening', ?, 5, 10, ?);",
                    (f"剑16 Test 1 Part {part}", json.dumps({f"p{part}": 5})),
                ).lastrowid)
                l_ids.append(lid)
                for i in range(drill_n):
                    _insert_cloze_drill(conn, skill="listening", log_id=lid, sort_order=i, is_passed=0)
            l_t2 = int(conn.execute("INSERT INTO practice_logs (practiced_date, skill, test_name, raw_score, total_questions, part_breakdown_json) VALUES ('2026-12-07', 'listening', '剑16 Test 2 Part 1', 6, 10, '{\"p1\":6}');").lastrowid)
            for i in range(4):
                _insert_cloze_drill(conn, skill="listening", log_id=l_t2, sort_order=i, is_passed=0)

            # Writing C16T1: Sub 1 raw='剑16' reconciled via linked practice_log -> '剑16 Test 1 Task 1', Sub 2 -> '剑16 Test 1 Task 2'
            w1 = int(conn.execute("INSERT INTO writing_submissions (task_type, test_name, prompt_text, essay_text, word_count, status, band_overall, created_at, capture_fingerprint) VALUES ('task1', '剑16', 'Chart', 'Essay 1', 160, 'graded', 5.0, '2026-12-05 05:08:22', 'fp:real:w1');").lastrowid)
            conn.execute("INSERT INTO practice_logs (practiced_date, skill, test_name, band_score, writing_submission_id, capture_fingerprint) VALUES ('2026-12-05', 'writing', '剑16 Test 1 Task 1', 5.0, ?, 'fp:real:w1');", (w1,))
            w2 = int(conn.execute("INSERT INTO writing_submissions (task_type, test_name, prompt_text, essay_text, word_count, status, band_overall, created_at, capture_fingerprint) VALUES ('task2', '剑16 Test 1 Task 2', 'Essay', 'Essay 2', 260, 'graded', 5.0, '2026-12-07 22:25:10', 'fp:real:w2');").lastrowid)
            conn.execute("INSERT INTO practice_logs (practiced_date, skill, test_name, band_score, writing_submission_id, capture_fingerprint) VALUES ('2026-12-07', 'writing', '剑16 Test 1 Task 2', 5.0, ?, 'fp:real:w2');", (w2,))
            for i in range(8):
                _insert_cloze_drill(conn, skill="writing", writing_id=w1, sort_order=i, is_passed=0)
            for i in range(8):
                _insert_cloze_drill(conn, skill="writing", writing_id=w2, sort_order=i, is_passed=1 if i == 0 else 0)

            # Speaking C16T1 (Parts 1, 2, 3 on 2026-12-08)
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

    def test_dashboard_cache_invalidates_on_drill_pass_and_clip_mutation(self, tmp_path: Path) -> None:
        if not (BUILD_DIR / "IELTSData.swiftmodule").exists():
            pytest.skip("IELTSData.swiftmodule not built yet")
        db_path = tmp_path / "cache_invalidation.db"
        init_db(db_path)
        with open_conn(db_path) as conn:
            lid = int(conn.execute(
                "INSERT INTO practice_logs (practiced_date, skill, test_name, raw_score, total_questions) "
                "VALUES ('2026-12-10', 'reading', '剑16 Test 1 Passage 1', 10, 13);"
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
        print("OK")
    }}
}}
"""
        out = compile_and_run_swift(tmp_path, "dashboard_cache_probe", swift_code, modules=("IELTSData",), parse_as_library=True)
        assert out.strip() == "OK", f"CacheProbe failed:\n{out}"

    def test_dashboard_view_closed_loop_layout_and_live_refresh_contracts(self) -> None:
        dv = DASHBOARD_VIEW_SWIFT.read_text(encoding="utf-8")
        assert "import IELTSWeb" not in dv
        for removed in (
            "PlanTaskRow", "activePlan", "circleEmpty", "tickCircle", "onToggleTask", "onNavigateTaskTarget",
            "近 7 天完成", "冷却中", "条待补释", "recent7dCompleteTests", "coolingDownCount", "needsEnrichmentCount",
            "去刷题", "ClosedLoopHeaderActionButton", "未掌握",
        ):
            assert removed not in dv, f"Legacy/slimmed token still present in DashboardView.swift: {removed}"

        # Exact right-column section order: 已刷题 -> 待复盘 -> 词句巩固
        idx_p = dv.find("practiceVolumeSection(")
        idx_r = dv.find("pendingReviewsSection(")
        idx_c = dv.find("clipConsolidationSection(")
        assert -1 not in (idx_p, idx_r, idx_c) and idx_p < idx_r < idx_c

        # All 3 right-column headers align symmetrically on the trailing rail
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

        # Clickable 4-skill rows reuse the exact 32pt / overhang hover-arrow pattern
        skill_row_idx = dv.index("private struct PracticeSkillRow: View, Equatable")
        skill_row_block = extract_brace_block(dv, dv.index("{", skill_row_idx))
        for tok in (
            "DSPressableButton(action: action)",
            "DS.Space.menuRowHeight",
            "Reicon(.arrowRight5",
            ".intentReveal(isVisible:",
            ".dsTrackHover($isHovered)",
        ):
            assert tok in skill_row_block, f"PracticeSkillRow missing {tok}"

        # Typed skill callback wiring DashboardView <-> MainWindowView <-> WorkbenchController
        assert "private let onOpenPractice: (Skill) -> Void" in dv
        main_win = MAIN_WINDOW_VIEW_SWIFT.read_text(encoding="utf-8")
        assert "onOpenPractice: { controller.openPracticeFromDashboard(skill: $0) }" in main_win

        # Standardized 32pt (menuRowHeight) rhythm & fixed-height infinite scroll without prefix truncation
        assert "DS.Space.menuRowHeight * 5 + DS.Space.s1 * 4" in dv
        assert "ScrollView(.vertical, showsIndicators: false)" in dv
        assert "LazyVStack(" in dv
        assert ".frame(height: Self.pendingReviewsScrollHeight" in dv
        assert "pending.prefix(" not in dv

        # Live clips refresh wiring
        ctrl = WORKBENCH_CONTROLLER_SWIFT.read_text(encoding="utf-8")
        assert "func notifyExternalClipSaved()" in ctrl
        notify_start = ctrl.index("func notifyExternalClipSaved()")
        notify_slice = ctrl[notify_start : notify_start + 260]
        assert "needsDashboardRefreshOnActivation = true" in notify_slice

        clips_view = VOCAB_CLIPS_VIEW_SWIFT.read_text(encoding="utf-8")
        assert clips_view.count("onClipsMutated(true)") >= 3

        # Keep KoolearnWebView lean with zero revival of PlanTask / catalogFocus dead code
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

    def test_cambridge_practice_skill_urls_and_cold_start_pending_navigation(self, tmp_path: Path) -> None:
        if not (BUILD_DIR / "IELTSWeb.swiftmodule").exists():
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

        for tok in ("showDelayedSkeleton", "DSSkeletonBar(", "DSIndeterminateHairline(", "PendingCaptureNoticeRow(", "已达标", "目标日已到"):
            assert tok in dv, f"DashboardView missing Stage 1 polish token: {tok}"
        for tok in ("虚线为底线", "暂无分数走势", "fullLabel", "emptyDetail"):
            assert tok in dc, f"DashboardCharts missing Stage 1 polish token: {tok}"
        for tok in ("WorkbenchRefreshHairlineOverlay", "DatabaseInitErrorView", "DSInlineDisclosure(", "tab.shortcutHint"):
            assert tok in main_win, f"MainWindowView missing Stage 1 polish token: {tok}"
        for tok in ("refreshingStore", "isLoadingInitial", "openPracticePendingCaptures()", "copyDatabasePathToPasteboard()"):
            assert tok in ctrl, f"WorkbenchController missing Stage 1 polish token: {tok}"
        for tok in ("PracticeLoginNoticeBar", "PracticeOfflineFallbackHost", "handlePureModeToggle", "DSIndeterminateHairline("):
            assert tok in practice, f"PracticeStudioView missing Stage 1 polish token: {tok}"
        for tok in ("showOnlyAttentionItems", "updateStatusBadge", "查看快照来源信息", "重试存入", "DSIndeterminateHairline("):
            assert tok in capture_sheet, f"CaptureSheetView missing Stage 1 polish token: {tok}"
