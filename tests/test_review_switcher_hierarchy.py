from __future__ import annotations

import copy
import sqlite3
from pathlib import Path
from typing import Any

from conftest import FIXTURES_DIR, init_db, open_conn, run_cli_json


def _inspect(db_path: Path, segment: str, selected_id: int) -> dict[str, Any]:
    return run_cli_json(
        ["review-switcher-inspect", "--db", str(db_path), "--segment", segment, "--selected-id", str(selected_id)],
        db_path=db_path,
    )


def _parse(payload: Any) -> dict[str, Any]:
    if isinstance(payload, str):
        return run_cli_json(["parse-capture"], raw_input=payload)
    return run_cli_json(["parse-capture"], payload=payload)


def _save(db_path: Path, payload: dict[str, Any]) -> dict[str, Any]:
    return run_cli_json(["save-capture", "--db", str(db_path)], db_path=db_path, payload=payload)


def _insert_practice_log(
    conn: sqlite3.Connection,
    *,
    skill: str,
    test_name: str,
    practiced_date: str = "2026-12-05",
    raw_score: int | None = 10,
    total_questions: int = 13,
    band_score: float | None = None,
    created_at: str = "2026-12-05 10:00:00",
    capture_fingerprint: str = "",
    writing_submission_id: int | None = None,
) -> int:
    cur = conn.execute(
        """
        INSERT INTO practice_logs (
            practiced_date, skill, source_site, test_name, raw_score,
            band_score, total_questions, capture_fingerprint, writing_submission_id, created_at
        ) VALUES (?, ?, 'koolearn', ?, ?, ?, ?, ?, ?, ?);
        """,
        (practiced_date, skill, test_name, raw_score, band_score, total_questions, capture_fingerprint, writing_submission_id, created_at),
    )
    assert cur.lastrowid is not None
    return int(cur.lastrowid)


def _insert_writing_submission(
    conn: sqlite3.Connection,
    *,
    task_type: str,
    test_name: str,
    status: str = "graded",
    band_overall: float | None = 5.0,
    prompt_text: str = "The charts below show changes in appliance ownership.",
    essay_text: str = "The charts illustrate household electrical appliance trends over time.",
    capture_fingerprint: str = "",
    created_at: str = "2026-12-05 05:08:22",
) -> int:
    cur = conn.execute(
        """
        INSERT INTO writing_submissions (
            task_type, test_name, prompt_text, essay_text, word_count,
            duration_sec, status, band_overall, capture_fingerprint, created_at
        ) VALUES (?, ?, ?, ?, ?, 1020, ?, ?, ?, ?);
        """,
        (task_type, test_name, prompt_text, essay_text, len(essay_text.split()), status,
         band_overall if status == "graded" else None, capture_fingerprint, created_at),
    )
    assert cur.lastrowid is not None
    return int(cur.lastrowid)


def _insert_writing_clip(conn: sqlite3.Connection, selected_text: str, source_test: str, source_url: str = "") -> None:
    conn.execute(
        """
        INSERT INTO study_clips (selected_text, context_sentence, highlight_start, highlight_end, skill, source_test, source_url)
        VALUES (?, ?, 0, ?, 'writing', ?, ?);
        """,
        (selected_text, f"Context sentence containing {selected_text} for test verification.", len(selected_text), source_test, source_url),
    )


def _insert_speaking_session(
    conn: sqlite3.Connection,
    *,
    topic_title: str,
    part_scope: str = "",
    practiced_date: str = "2026-12-07",
    status: str = "graded",
    band_overall: float | None = 6.5,
    created_at: str = "2026-12-07 10:00:00",
) -> int:
    band = band_overall if status == "graded" else None
    cur = conn.execute(
        """
        INSERT INTO speaking_sessions (
            practiced_date, topic_title, part_scope, duration_min, status,
            band_overall, fc_score, lr_score, gra_score, p_score, created_at
        ) VALUES (?, ?, ?, 14, ?, ?, ?, ?, ?, ?, ?);
        """,
        (practiced_date, topic_title, part_scope, status, band, band, band, band, band, created_at),
    )
    assert cur.lastrowid is not None
    return int(cur.lastrowid)


class TestObjectiveSwitcherHierarchy:
    def test_reading_single_test_eliminates_duplicate_recent_items_and_uses_test_level_1(
        self, tmp_path: Path
    ) -> None:
        db_path = tmp_path / "reading_single_test.db"
        init_db(db_path)

        with open_conn(db_path) as conn:
            p1 = _insert_practice_log(
                conn, skill="reading", test_name="剑16 Test 1 Passage 1", raw_score=6, total_questions=13,
                created_at="2026-12-04 23:49:35"
            )
            p2 = _insert_practice_log(
                conn, skill="reading", test_name="剑16 Test 1 Passage 2", raw_score=11, total_questions=13,
                created_at="2026-12-05 01:34:29"
            )
            p3 = _insert_practice_log(
                conn, skill="reading", test_name="剑16 Test 1 Passage 3", raw_score=6, total_questions=14,
                created_at="2026-12-05 02:08:34"
            )
            conn.commit()

        inspected = _inspect(db_path, "reading", p2)
        assert inspected["trigger_title"] == "剑16 Test 1 Passage 2"
        groups = inspected["nodes"]
        assert [g["id"] for g in groups] == ["tests"], "No duplicate flat 'recent' group allowed"
        assert len(groups[0]["items"]) == 1
        test_node = groups[0]["items"][0]
        assert test_node["kind"] == "submenu"
        assert test_node["title"] == "剑16 Test 1"
        assert test_node["is_selected"] is True
        assert test_node["preserves_single_child"] is True
        assert [(c["title"], c["trailing_text"], c["is_selected"], c["record_id"]) for c in test_node["children"]] == [
            ("Passage 1", "6/13", False, p1),
            ("Passage 2", "11/13", True, p2),
            ("Passage 3", "6/14", False, p3),
        ]

    def test_multi_test_and_multi_book_stays_strictly_at_test_level_with_fallback_and_repeats(
        self, tmp_path: Path
    ) -> None:
        db_path = tmp_path / "listening_multi_test.db"
        init_db(db_path)

        with open_conn(db_path) as conn:
            c16_t1_full = _insert_practice_log(
                conn, skill="listening", test_name="剑16 Test 1", practiced_date="2026-12-01", raw_score=33, total_questions=40,
                band_score=7.5, created_at="2026-12-01 09:00:00"
            )
            c16_t1_p1 = _insert_practice_log(
                conn, skill="listening", test_name="剑16 Test 1 Part 1", practiced_date="2026-12-02", raw_score=9,
                total_questions=10, created_at="2026-12-02 10:00:00"
            )
            c16_t1_p2_old = _insert_practice_log(
                conn, skill="listening", test_name="剑16 Test 1 Part 2", practiced_date="2026-12-03", raw_score=7,
                total_questions=10, created_at="2026-12-03 10:00:00"
            )
            c16_t1_p2_new = _insert_practice_log(
                conn, skill="listening", test_name="剑16 Test 1 Part 2", practiced_date="2026-12-05", raw_score=9,
                total_questions=10, created_at="2026-12-05 14:00:00"
            )
            c16_t2_p1 = _insert_practice_log(
                conn, skill="listening", test_name="剑16 Test 2 Part 1", practiced_date="2026-12-06", raw_score=8,
                total_questions=10, created_at="2026-12-06 10:00:00"
            )
            c17_t1_p3 = _insert_practice_log(
                conn, skill="listening", test_name="Cambridge 17 Test 1 Section 3", practiced_date="2026-12-04", raw_score=6,
                total_questions=10, created_at="2026-12-04 10:00:00"
            )
            custom_id = _insert_practice_log(
                conn, skill="listening", test_name="BBC 6 Minute English", practiced_date="2026-12-05", raw_score=8,
                total_questions=10, created_at="2026-12-05 18:00:00"
            )
            conn.commit()

        groups = _inspect(db_path, "listening", c16_t2_p1)["nodes"]
        assert [g["id"] for g in groups] == ["tests", "fallback"]

        test_nodes = groups[0]["items"]
        assert [n["title"] for n in test_nodes] == ["剑17 Test 1", "剑16 Test 1", "剑16 Test 2"]
        assert all(n["kind"] == "submenu" and n["preserves_single_child"] is True for n in test_nodes)
        assert [n["is_selected"] for n in test_nodes] == [False, False, True]
        assert [(c["title"], c["record_id"]) for c in test_nodes[0]["children"]] == [("Part 3", c17_t1_p3)]
        assert [(c["title"], c["trailing_text"], c["record_id"]) for c in test_nodes[1]["children"]] == [
            ("全套", "7.5", c16_t1_full), ("Part 1", "9/10", c16_t1_p1),
            ("Part 2 12-05", "9/10", c16_t1_p2_new), ("Part 2 12-03", "7/10", c16_t1_p2_old),
        ]
        assert [(c["title"], c["is_selected"], c["record_id"]) for c in test_nodes[2]["children"]] == [("Part 1", True, c16_t2_p1)]

        fallback = groups[1]["items"]
        assert len(fallback) == 1
        assert fallback[0]["kind"] == "item"
        assert fallback[0]["title"] == "BBC 6 Minute English"
        assert fallback[0]["record_id"] == custom_id


class TestWritingSwitcherReconciliationAndClips:
    def test_legacy_book_only_writing_reconciles_via_practice_logs_and_matches_legacy_clips(
        self, tmp_path: Path
    ) -> None:
        db_path = tmp_path / "writing_reconcile.db"
        init_db(db_path)
        fp = "koolearn:writing:hash:3285765797dd135b"

        with open_conn(db_path) as conn:
            sub1 = _insert_writing_submission(
                conn, task_type="task1", test_name="剑16", status="graded", band_overall=5.0, capture_fingerprint=fp
            )
            _insert_practice_log(conn, skill="writing", test_name="剑16 Test 1 Task 1", raw_score=None, total_questions=0,
                                 band_score=5.0, capture_fingerprint=fp, writing_submission_id=sub1, created_at="2026-12-05 10:49:14")
            sub2 = _insert_writing_submission(
                conn,
                task_type="task1",
                test_name="剑16 Test 2 Task 1",
                status="submitted",
                band_overall=None,
                capture_fingerprint="koolearn:writing:result:99002",
                created_at="2026-12-06 09:00:00",
            )
            for text, src in [
                ("electrical appliances", "剑16 C16-T1-T1"), ("households", "剑16 Test 1 Task 1"),
                ("legacy bare book clip", "剑16"), ("legacy task1 header clip", "Task 1 · 剑16"),
                ("task2 clip", "剑16 Test 1 Task 2"), ("legacy task2 clip", "Task 2 剑16"),
                ("test2 task1 clip", "剑16 Test 2 Task 1"),
            ]:
                _insert_writing_clip(conn, text, src)
            conn.commit()

        inspected1 = _inspect(db_path, "writing", sub1)
        assert inspected1["trigger_title"] == "剑16 Test 1 Task 1"
        assert inspected1["writing_clip_source_test"] == "剑16 Test 1 Task 1"
        assert set(inspected1["writing_clipped_texts"]) == {
            "electrical appliances", "households", "legacy bare book clip", "legacy task1 header clip"
        }

        groups = inspected1["nodes"]
        assert [g["id"] for g in groups] == ["tests"]
        test_nodes = groups[0]["items"]
        assert [n["title"] for n in test_nodes] == ["剑16 Test 1", "剑16 Test 2"]
        assert all(n["kind"] == "submenu" and n["preserves_single_child"] is True for n in test_nodes)
        assert [n["is_selected"] for n in test_nodes] == [True, False]
        assert [(
            c["title"],
            c["trailing_text"],
            c["is_selected"],
            c["record_id"],
        ) for c in test_nodes[0]["children"]] == [("Task 1", "5.0", True, sub1)]
        assert [(
            c["title"],
            c["trailing_text"],
            c["is_selected"],
            c["record_id"],
        ) for c in test_nodes[1]["children"]] == [("Task 1", "待批改", False, sub2)]

        inspected2 = _inspect(db_path, "writing", sub2)
        assert inspected2["trigger_title"] == "剑16 Test 2 Task 1"
        assert set(inspected2["writing_clipped_texts"]) == {"test2 task1 clip"}

        with open_conn(db_path) as conn:
            assert conn.execute("SELECT test_name FROM writing_submissions WHERE id = ?;", (sub1,)).fetchone() == ("剑16",)

    def test_writing_reconciliation_via_fingerprint_only_and_safety_guards(self, tmp_path: Path) -> None:
        db_path = tmp_path / "writing_reconcile_guards.db"
        init_db(db_path)

        with open_conn(db_path) as conn:
            sub_fp = _insert_writing_submission(
                conn, task_type="task2", test_name="剑16", band_overall=6.5,
                capture_fingerprint="koolearn:writing:hash:fp_only_match", created_at="2026-12-05 11:00:00"
            )
            _insert_practice_log(
                conn, skill="writing", test_name="剑16 Test 1 Task 2", capture_fingerprint="koolearn:writing:hash:fp_only_match",
                writing_submission_id=None
            )

            sub_bad_book = _insert_writing_submission(
                conn, task_type="task1", test_name="剑16", status="submitted", band_overall=None,
                capture_fingerprint="koolearn:writing:hash:bad_book", created_at="2026-12-05 12:00:00"
            )
            _insert_practice_log(
                conn, skill="writing", test_name="剑17 Test 1 Task 1", capture_fingerprint="koolearn:writing:hash:bad_book",
                writing_submission_id=sub_bad_book
            )

            sub_bad_task = _insert_writing_submission(
                conn, task_type="task1", test_name="剑18", status="submitted", band_overall=None,
                capture_fingerprint="koolearn:writing:hash:bad_task", created_at="2026-12-05 13:00:00"
            )
            _insert_practice_log(
                conn, skill="writing", test_name="剑18 Test 2 Task 2", capture_fingerprint="koolearn:writing:hash:bad_task",
                writing_submission_id=sub_bad_task
            )

            sub_explicit = _insert_writing_submission(
                conn, task_type="task1", test_name="剑17 Test 2 Task 1", band_overall=6.0,
                capture_fingerprint="koolearn:writing:hash:explicit_t2", created_at="2026-12-05 14:00:00"
            )
            _insert_practice_log(
                conn, skill="writing", test_name="剑17 Test 1 Task 1", capture_fingerprint="koolearn:writing:hash:explicit_t2",
                writing_submission_id=sub_explicit
            )

            sub_custom = _insert_writing_submission(
                conn, task_type="task2", test_name="科技与教育", status="submitted", band_overall=None,
                created_at="2026-12-05 15:00:00"
            )
            conn.commit()

        for sid, expected in [
            (sub_fp, "剑16 Test 1 Task 2"), (sub_bad_book, "剑16 Task 1"),
            (sub_bad_task, "剑18 Task 1"), (sub_explicit, "剑17 Test 2 Task 1"),
        ]:
            assert _inspect(db_path, "writing", sid)["trigger_title"] == expected

        custom_res = _inspect(db_path, "writing", sub_custom)
        assert custom_res["trigger_title"] == "科技与教育 Task 2"
        assert [g["id"] for g in custom_res["nodes"]] == ["tests", "fallback"]
        assert custom_res["nodes"][1]["items"][0]["title"] == "科技与教育 Task 2"

    def test_writing_same_test_task1_task2_and_repeated_attempts(self, tmp_path: Path) -> None:
        db_path = tmp_path / "writing_tasks_repeat.db"
        init_db(db_path)

        with open_conn(db_path) as conn:
            t1_old = _insert_writing_submission(
                conn, task_type="task1", test_name="剑16 Test 1 Task 1", band_overall=5.0, created_at="2026-12-05 05:08:22"
            )
            t1_new = _insert_writing_submission(
                conn, task_type="task1", test_name="剑16 Test 1 Task 1", band_overall=6.5, created_at="2026-12-05 18:45:00"
            )
            t2 = _insert_writing_submission(
                conn, task_type="task2", test_name="剑16 Test 1", status="submitted", band_overall=None,
                created_at="2026-12-05 20:10:00"
            )
            conn.commit()

        res = _inspect(db_path, "writing", t2)
        assert res["trigger_title"] == "剑16 Test 1 Task 2" and len(res["nodes"]) == 1
        test_node = res["nodes"][0]["items"][0]
        assert test_node["title"] == "剑16 Test 1"
        assert [(c["title"], c["trailing_text"], c["is_selected"], c["record_id"]) for c in test_node["children"]] == [
            ("Task 1 12-05 18:45", "6.5", False, t1_new),
            ("Task 1 12-05 05:08", "5.0", False, t1_old),
            ("Task 2", "待批改", True, t2),
        ]


class TestWritingCaptureTitlePreservation:
    def test_dom_only_writing_capture_preserves_test_number_from_next_data_without_stem(self) -> None:
        payload = {
            "source_url": "https://liuxue.koolearn.com/ielts/write/answer/?id=4191",
            "page_title": "出国留学英语考试培训_新东方在线出国留学",
            "skill_hint": "writing",
            "route_context": {"passage_key": "write:4191", "entity_id": "4191", "result_id": "", "label_id": "1097", "serial_number": ""},
            "dom": {
                "title": "剑16",
                "next_data_question": {"questionInfo": {"id": "4191", "ieltsTreeName": "剑16", "questionName": "C16-T1-T1"}},
                "writing": {
                    "prompt_text": "The charts below show the changes in ownership of electrical appliances.",
                    "essay_text": "The two line graphs compare electrical appliance ownership from 1920 to 2019.",
                    "word_count": 159, "duration_sec": 1020,
                    "image_urls": ["https://uploadimg.koolearn.com/ielts/c16_t1_t1.png"],
                },
            },
            "network_cache": [{
                "url": "https://liuxue.koolearn.com/chuguoapi/ielts/label/getIeltsTreeName?labelId=1097",
                "method": "GET", "status": 200, "timestamp": "2026-12-06T01:10:01Z",
                "body": {"code": 0, "data": {"ieltsTreeName": "剑16"}},
            }],
        }
        parsed = _parse(payload)
        assert parsed["mode"] == "structured"
        assert parsed["skill"] == "writing"
        assert parsed["task_type"] == "task1"
        assert parsed["test_name"] == "剑16 Test 1 Task 1"

    def test_writing_capture_prefers_test_number_over_bare_task_and_appends_task_when_missing(
        self, tmp_path: Path
    ) -> None:
        payload_tree_combined = {
            "source_url": "https://liuxue.koolearn.com/ielts/write/result/?id=4191&test=77889",
            "page_title": "剑16 Test 1 Task 1 - 新东方",
            "skill_hint": "writing",
            "dom": {"title": "剑16 Test 1 Task 1"},
            "network_cache": [
                {
                    "url": "https://liuxue.koolearn.com/chuguoapi/ielts/label/getIeltsTreeName?labelId=1097",
                    "method": "GET", "status": 200, "timestamp": "2026-12-06T01:10:01Z",
                    "body": {"code": 0, "data": {"ieltsTreeName": "剑16", "questionName": "C16-T1-T1"}},
                },
                {
                    "url": "https://liuxue.koolearn.com/chuguoapi/ielts/writeModelEssay/getLastUserNote?questionId=4191",
                    "method": "GET", "status": 200, "timestamp": "2026-12-06T01:10:02Z",
                    "body": {"code": 0, "data": {
                        "questionName": "Task 1",
                        "stem": "<p>The charts below show household appliance ownership.</p>",
                        "content": "The charts illustrate appliance ownership over a century.",
                    }},
                },
            ],
        }
        assert _parse(payload_tree_combined)["test_name"] == "剑16 Test 1 Task 1"

        payload_test_only = {
            "source_url": "https://liuxue.koolearn.com/ielts/write/result/?id=4195&test=77890",
            "page_title": "C16-T2 - 新东方",
            "skill_hint": "writing",
            "dom": {"title": "C16-T2"},
            "network_cache": [{
                "url": "https://liuxue.koolearn.com/chuguoapi/ielts/writeModelEssay/getLastUserNote?questionId=4195",
                "method": "GET", "status": 200, "timestamp": "2026-12-06T01:10:02Z",
                "body": {"code": 0, "data": {
                    "stem": '<p>The graph below shows energy production.</p><img src="https://uploadimg.koolearn.com/ielts/chart.png" />',
                    "content": "The graph compares renewable and fossil energy production.",
                }},
            }],
        }
        parsed2 = _parse(payload_test_only)
        assert (parsed2["task_type"], parsed2["test_name"]) == ("task1", "剑16 Test 2 Task 1")

        db_path = tmp_path / "recapture_upgrade.db"
        init_db(db_path)
        fp = "koolearn:writing:result:77889"
        with open_conn(db_path) as conn:
            wid = _insert_writing_submission(
                conn, task_type="task1", test_name="剑16 Task 1", status="submitted", band_overall=None, capture_fingerprint=fp
            )
            conn.commit()
        payload_tree_combined["source_fingerprint"] = fp
        assert _save(db_path, payload_tree_combined)["id"] == wid
        with open_conn(db_path) as conn:
            assert conn.execute("SELECT test_name FROM writing_submissions WHERE id = ?;", (wid,)).fetchone() == ("剑16 Test 1 Task 1",)

    def test_writing_result_data_list_question_code_paragraphs_and_non_downgrade_db_merge(
        self, tmp_path: Path
    ) -> None:
        p1 = "In some countries, more and more people are becoming interested in finding out about the history of the house or building they live in."
        p2 = "So how can people research their house history? First, they can visit a local museum or speak with grandparents."
        p3 = "In conclusion, exploring a building's past is both enlightening and enjoyable."
        paragraphed_essay, flattened_essay = f"{p1}\n\n{p2}\n\n{p3}", f"{p1} {p2} {p3}"
        paragraphed_prompt = f"{p1}\n\nWhat are the reasons for this?\n\nHow can people research this?\n\nWrite at least 250 words."
        flattened_prompt = (
            f"You should spend about 40 minutes on this task. {p1} "
            "What are the reasons for this? How can people research this? Write at least 250 words."
        )

        result_payload = {
            "source_url": "https://liuxue.koolearn.com/ielts/write/result/?id=4192",
            "page_title": "雅思写作练习「新东方雅思官方网校」",
            "skill_hint": "writing",
            "route_context": {"passage_key": "write:4192", "entity_id": "4192", "result_id": "", "label_id": "", "serial_number": ""},
            "dom": {
                "title": "剑16",
                "next_data_question": {"id": 4192, "question": {}, "questionName": "剑16", "type": "analysis"},
                "writing": {"prompt_text": flattened_prompt, "essay_text": flattened_essay, "word_count": 56, "duration_sec": 1395},
            },
            "network_cache": [{
                "url": "https://liuxue.koolearn.com/chuguoapi/ielts/writeModelEssay/getUserNoteList?questionCode=ielts--c16_xz_t1_t2&validation=ABC",
                "method": "GET", "status": 200, "entity_id": "ielts--c16_xz_t1_t2",
                "passage_key": "write:4192", "timestamp": "2026-12-08T06:25:12Z",
                "body": {"status": 0, "message": "SUCCESS", "data": {
                    "count": 1,
                    "list": [{
                        "id": 99102, "questionCode": "ielts--c16_xz_t1_t2", "content": paragraphed_essay, "status": 1,
                        "useTime": 1395, "wordCount": 56
                    }],
                }},
            }],
        }
        parsed_result = _parse(result_payload)
        assert parsed_result["mode"] == "structured"
        assert parsed_result["skill"] == "writing"
        assert parsed_result["task_type"] == "task2"
        assert parsed_result["test_name"] == "剑16 Test 1 Task 2"
        assert parsed_result["essay_text"] == paragraphed_essay

        answer_payload = {
            "source_url": "https://liuxue.koolearn.com/ielts/write/answer/?id=4192",
            "page_title": "剑16 Test 1 Task 2",
            "skill_hint": "writing",
            "route_context": {"passage_key": "write:4192", "entity_id": "4192"},
            "dom": {
                "title": "剑16 Test 1 Task 2",
                "writing": {
                    "prompt_text": paragraphed_prompt,
                    "essay_text": f"{p1} \n\n{p2} \n\n{p3}",
                    "word_count": 56,
                    "duration_sec": 1395,
                },
            },
            "network_cache": [],
        }
        parsed_answer = _parse(answer_payload)
        assert parsed_answer["test_name"] == "剑16 Test 1 Task 2"
        assert parsed_answer["essay_text"] == paragraphed_essay

        db_fp_ans, db_fp_res = tmp_path / "fp_ans.db", tmp_path / "fp_res.db"
        init_db(db_fp_ans)
        init_db(db_fp_res)
        _save(db_fp_ans, answer_payload)
        _save(db_fp_res, result_payload)
        with open_conn(db_fp_ans) as ca, open_conn(db_fp_res) as cr:
            fp_ans = ca.execute("SELECT capture_fingerprint FROM writing_submissions;").fetchone()[0]
            fp_res = cr.execute("SELECT capture_fingerprint FROM writing_submissions;").fetchone()[0]
        assert fp_ans.startswith("koolearn:writing:hash:") and fp_ans == fp_res

        legacy_answer = copy.deepcopy(answer_payload)
        legacy_answer["source_fingerprint"] = "koolearn:writing:hash:df2b11281f6ad500"
        legacy_flattened_result = {
            "source_url": "https://liuxue.koolearn.com/ielts/write/result/?id=4192",
            "page_title": "剑16",
            "skill_hint": "writing",
            "source_fingerprint": "koolearn:writing:hash:dbc2351a023baa73",
            "dom": {
                "title": "剑16",
                "writing": {"prompt_text": flattened_prompt, "essay_text": flattened_essay, "word_count": 56, "duration_sec": 1395},
            },
            "network_cache": [],
        }

        for name, first_p, second_p in [
            ("writing_non_downgrade_a.db", legacy_answer, legacy_flattened_result),
            ("writing_upgrade_b.db", legacy_flattened_result, legacy_answer),
        ]:
            db = tmp_path / name
            init_db(db)
            s1, s2 = _save(db, first_p), _save(db, second_p)
            assert s2["id"] == s1["id"]
            with open_conn(db) as conn:
                rows = conn.execute("SELECT id, test_name, prompt_text, essay_text FROM writing_submissions ORDER BY id;").fetchall()
                assert rows == [(s1["id"], "剑16 Test 1 Task 2", paragraphed_prompt, paragraphed_essay)]

    def test_writing_cross_task_cache_isolation_rejects_task1_bleeding_into_task2(self) -> None:
        stale_task1_entry = {
            "url": "https://liuxue.koolearn.com/chuguoapi/ielts/writeModelEssay/getUserNoteList?questionCode=ielts--c16_xz_t1_t1",
            "method": "GET", "status": 200, "entity_id": "", "passage_key": "write:4191", "timestamp": "2026-12-08T06:20:00Z",
            "body": {"status": 0, "data": {"count": 1, "list": [
                {"id": 419101, "questionCode": "ielts--c16_xz_t1_t1", "content": "TASK ONE ESSAY ABOUT BAR CHART", "status": 1}
            ]}},
        }
        t2_essay = "Task two paragraph one discusses building history.\n\nTask two paragraph two proposes research methods."
        t2_prompt = "You should spend about 40 minutes on this task. Discuss why people research building history. Write at least 250 words."

        parsed_a = _parse({
            "source_url": "https://liuxue.koolearn.com/ielts/write/answer/?id=4192",
            "page_title": "雅思写作练习「新东方雅思官方网校」",
            "skill_hint": "writing",
            "route_context": {"passage_key": "write:4192", "entity_id": "4192"},
            "dom": {"title": "剑16", "writing": {"prompt_text": t2_prompt, "essay_text": t2_essay, "word_count": 16, "duration_sec": 1200}},
            "network_cache": [
                stale_task1_entry,
                {
                    "url": "https://liuxue.koolearn.com/chuguoapi/ielts/writeModelEssay/saveUserNote",
                    "method": "POST", "status": 200, "entity_id": "", "passage_key": "write:4192",
                    "timestamp": "2026-12-08T06:25:10Z",
                    "request_body": {"questionId": 4192, "content": t2_essay, "status": 1},
                    "body": {"status": 0, "data": True},
                },
            ],
        })
        assert parsed_a["mode"] == "structured"
        assert parsed_a["task_type"] == "task2"
        assert parsed_a["essay_text"] == t2_essay
        assert parsed_a["test_name"] != "剑16 Test 1 Task 1"

        parsed_b = _parse({
            "source_url": "https://liuxue.koolearn.com/ielts/write/answer/?id=4192",
            "page_title": "剑16 Test 1 Task 2",
            "skill_hint": "writing",
            "route_context": {"passage_key": "write:4192", "entity_id": "4192"},
            "dom": {
                "title": "剑16 Test 1 Task 2",
                "writing": {"prompt_text": t2_prompt, "essay_text": t2_essay, "word_count": 16, "duration_sec": 900},
            },
            "network_cache": [stale_task1_entry],
        })
        assert parsed_b["mode"] == "structured"
        assert parsed_b["task_type"] == "task2"
        assert parsed_b["test_name"] == "剑16 Test 1 Task 2"
        assert parsed_b["essay_text"] == t2_essay
        assert "TASK ONE ESSAY" not in parsed_b["essay_text"]


class TestSpeakingSwitcherHierarchy:
    def test_speaking_single_cambridge_session_builds_two_level_test_to_part_without_chinese_suffix(
        self, tmp_path: Path
    ) -> None:
        db_path = tmp_path / "speaking_single_cambridge.db"
        init_db(db_path)

        with open_conn(db_path) as conn:
            s1 = _insert_speaking_session(
                conn, topic_title="剑16 Test 1 Part 1 一起工作/学习的人", part_scope="part1",
                status="recorded", band_overall=None, created_at="2026-12-08 00:38:49",
            )
            conn.commit()

        res = _inspect(db_path, "speaking", s1)
        assert res["trigger_title"] == "剑16 Test 1 Part 1"
        assert res["speaking_clip_source_test"] == "剑16 Test 1 Part 1"
        assert [g["id"] for g in res["nodes"]] == ["tests"] and len(res["nodes"][0]["items"]) == 1
        test_node = res["nodes"][0]["items"][0]
        assert test_node["kind"] == "submenu"
        assert test_node["title"] == "剑16 Test 1"
        assert test_node.get("trailing_text") is None
        assert test_node["is_selected"] is True
        assert test_node["preserves_single_child"] is True
        assert [(
            c["title"],
            c["trailing_text"],
            c["is_selected"],
            c["record_id"],
        ) for c in test_node["children"]] == [("Part 1", "待批改", True, s1)]

    def test_speaking_multi_test_multi_part_sorting_repeats_book_only_and_fallback(
        self, tmp_path: Path
    ) -> None:
        db_path = tmp_path / "speaking_multi_test.db"
        init_db(db_path)

        specs = [
            ("c16_t1_full", "剑16 Test 1 完整模考", "full", "2026-12-01", "graded", 7.0, "2026-12-01 09:00:00"),
            ("c16_t1_p1_old", "剑16 Test 1 Part 1 一起工作/学习的人", "part1", "2026-12-03", "graded", 6.0, "2026-12-03 10:00:00"),
            ("c16_t1_p1_same_early", "C16-T1-P1 Work or study", "", "2026-12-05", "graded", 6.5, "2026-12-05 09:30:00"),
            ("c16_t1_p1_same_late", "剑16 Test 1 Part 1 家乡与住所", "part1", "2026-12-05", "recorded", None, "2026-12-05 18:45:00"),
            ("c16_t1_p12", "剑16 Test 1 Part 1 & 2 综合练习", "part1_2", "2026-12-04", "graded", 6.5, "2026-12-04 11:00:00"),
            ("c16_t1_p2", "Cambridge 16 Test 1 Speaking Part 2 旅游景点", "", "2026-12-04", "graded", 6.0, "2026-12-04 12:00:00"),
            ("c16_t1_p23", "C16-T1-P2&3 难忘的旅行", "", "2026-12-04", "graded", 6.5, "2026-12-04 13:00:00"),
            ("c16_t1_p3", "剑16 Test 1 Part 3 社会讨论", "part3", "2026-12-06", "recorded", None, "2026-12-06 10:00:00"),
            ("c16_t2_p1", "剑16 Test 2 Part 1 音乐与休闲", "part1", "2026-12-06", "recorded", None, "2026-12-06 11:00:00"),
            ("c17_t1_p2", "剑17 Test 1 Part 2 创新产品", "part2", "2026-12-02", "graded", 7.5, "2026-12-02 15:00:00"),
            ("c16_series_p1", "剑16 Part 1 日常习惯", "part1", "2026-12-02", "graded", 6.0, "2026-12-02 12:00:00"),
            ("mock1_p2", "模考 1 Part 2 环保话题", "part2", "2026-12-02", "graded", 6.5, "2026-12-02 16:00:00"),
            (
                "seasonal_id", "当季口语 Part 2&3 Describe a person who helped you", "part2_3", "2026-12-07", "recorded", None,
                "2026-12-07 14:00:00"
            ),
            ("custom_new", "A Memorable Trip", "", "2026-12-06", "graded", 6.5, "2026-12-06 16:00:00"),
            ("custom_old", "A Useful Product", "", "2026-12-05", "graded", 6.0, "2026-12-05 16:00:00"),
        ]
        ids: dict[str, int] = {}
        with open_conn(db_path) as conn:
            for key, title, scope, dt, status, band, created in specs:
                ids[key] = _insert_speaking_session(
                    conn, topic_title=title, part_scope=scope, practiced_date=dt, status=status, band_overall=band,
                    created_at=created
                )
            conn.commit()

        res = _inspect(db_path, "speaking", ids["c16_t2_p1"])
        assert res["trigger_title"] == "剑16 Test 2 Part 1"
        assert res["speaking_clip_source_test"] == "剑16 Test 2 Part 1"
        groups = res["nodes"]
        assert [g["id"] for g in groups] == ["tests", "fallback"]

        test_nodes = groups[0]["items"]
        assert [n["title"] for n in test_nodes] == ["剑17 Test 1", "剑16 Test 1", "剑16 Test 2", "剑16", "模考 1"]
        assert all(n["kind"] == "submenu" and n["preserves_single_child"] is True for n in test_nodes)
        assert [n["is_selected"] for n in test_nodes] == [False, False, True, False, False]

        assert [(
            c["title"],
            c["trailing_text"],
            c["record_id"],
        ) for c in test_nodes[0]["children"]] == [("Part 2", "7.5", ids["c17_t1_p2"])]
        assert [(c["title"], c["trailing_text"], c["record_id"]) for c in test_nodes[1]["children"]] == [
            ("全套", "7.0", ids["c16_t1_full"]),
            ("Part 1 12-05 18:45", "待批改", ids["c16_t1_p1_same_late"]),
            ("Part 1 12-05 09:30", "6.5", ids["c16_t1_p1_same_early"]),
            ("Part 1 12-03", "6.0", ids["c16_t1_p1_old"]),
            ("Part 1 & 2", "6.5", ids["c16_t1_p12"]),
            ("Part 2", "6.0", ids["c16_t1_p2"]),
            ("Part 2 & 3", "6.5", ids["c16_t1_p23"]),
            ("Part 3", "待批改", ids["c16_t1_p3"]),
        ]
        assert [(
            c["title"],
            c["trailing_text"],
            c["is_selected"],
            c["record_id"],
        ) for c in test_nodes[2]["children"]] == [("Part 1", "待批改", True, ids["c16_t2_p1"])]
        assert [(
            c["title"],
            c["trailing_text"],
            c["record_id"],
        ) for c in test_nodes[3]["children"]] == [("Part 1", "6.0", ids["c16_series_p1"])]
        assert [(c["title"], c["trailing_text"], c["record_id"]) for c in test_nodes[4]["children"]] == [("Part 2", "6.5", ids["mock1_p2"])]
        assert [(c["title"], c["trailing_text"], c["record_id"]) for c in groups[1]["items"]] == [
            ("当季口语 Part 2&3 Describe a person who helped you", "待批改", ids["seasonal_id"]),
            ("A Memorable Trip", "6.5", ids["custom_new"]),
            ("A Useful Product", "6.0", ids["custom_old"]),
        ]

        for key, expected_title in [
            ("c16_t1_full", "剑16 Test 1 全套"), ("c16_t1_p1_same_early", "剑16 Test 1 Part 1"),
            ("c16_t1_p2", "剑16 Test 1 Part 2"), ("c16_t1_p23", "剑16 Test 1 Part 2 & 3"),
            ("c16_series_p1", "剑16 Part 1"), ("mock1_p2", "模考 1 Part 2"), ("custom_new", "A Memorable Trip"),
        ]:
            inspected = _inspect(db_path, "speaking", ids[key])
            assert inspected["trigger_title"] == expected_title
            assert inspected["speaking_clip_source_test"] == expected_title

    def test_speaking_capture_parser_produces_clean_cambridge_topic_titles_without_chinese_suffix(self) -> None:
        for fname, expected in [
            ("koolearn_speaking_cam16_part1_answer.json", "剑16 Test 1 Part 1"),
            ("koolearn_speaking_cam16_part2.json", "剑16 Test 1 Part 2"),
            ("koolearn_speaking_seasonal_part23.json", "当季口语 Part 2&3 Describe a person who helped you"),
        ]:
            assert _parse((FIXTURES_DIR / fname).read_text(encoding="utf-8"))["topic_title"] == expected
