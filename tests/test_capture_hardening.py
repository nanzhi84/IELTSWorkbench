from __future__ import annotations

import json
import sqlite3
from pathlib import Path
from typing import Any

from conftest import compile_and_run_swift, create_attachment, init_db, open_conn, run_cli_json


def _cli(cmd: str, payload: Any, db_path: Path, extra_args: list[str] | None = None) -> dict[str, Any]:
    return run_cli_json(
        [cmd, *(extra_args or [])],
        raw_input="" if payload is None else json.dumps(payload, ensure_ascii=False),
        db_path=db_path,
    )


def _richness(db_path: Path, fp: str) -> dict[str, Any] | None:
    return _cli("capture-richness", {"fingerprint": fp}, db_path)["richness"]


def _att(db_path: Path, rel_under_attachments: str, content: bytes) -> str:
    create_attachment(db_path, rel_under_attachments, content)
    return f"attachments/{rel_under_attachments}"


def _sample_blocks(count: int) -> str:
    return json.dumps(
        [
            {"id": f"p{i}", "label": chr(64 + i), "text": f"Paragraph {i} authentic source text."}
            for i in range(1, count + 1)
        ],
        ensure_ascii=False,
    )


def _sample_group(
    group_index: int = 0,
    q_start: int = 1,
    q_end: int = 5,
    image_urls: list[str] | None = None,
    image_local_paths: list[str] | None = None,
    *,
    question_type: str | None = None,
    instruction: str = "Label the diagram below.",
) -> dict[str, Any]:
    group: dict[str, Any] = {
        "group_index": group_index,
        "q_start": q_start,
        "q_end": q_end,
        "question_type": question_type or ("map" if (image_urls or image_local_paths) else "gap_fill"),
        "instruction": instruction,
        "shared_stem": "",
        "options": [],
        "allow_reuse": False,
    }
    if image_urls is not None:
        group["image_urls"] = image_urls
    if image_local_paths is not None:
        group["image_local_paths"] = image_local_paths
    return group


def _add_log(conn: sqlite3.Connection, skill: str, test_name: str, fp: str, *, date: str = "2026-12-06") -> int:
    return int(
        conn.execute(
            "INSERT INTO practice_logs (practiced_date, skill, test_name, capture_fingerprint) VALUES (?, ?, ?, ?);",
            (date, skill, test_name, fp),
        ).lastrowid
    )


def _add_mat(
    conn: sqlite3.Connection,
    log_id: int,
    part: int,
    title: str,
    *,
    blocks: str = "[]",
    groups: Any = None,
    audio_url: str = "",
    audio_local: str = "",
) -> None:
    groups_json = "[]" if groups is None else (groups if isinstance(groups, str) else json.dumps(groups))
    conn.execute(
        """
        INSERT INTO practice_materials (
            log_id, part, title, content_blocks_json, question_groups_json, audio_url, audio_local_path
        ) VALUES (?, ?, ?, ?, ?, ?, ?);
        """,
        (log_id, part, title, blocks, groups_json, audio_url, audio_local),
    )


def _add_writing(
    conn: sqlite3.Connection,
    task_type: str,
    test_name: str,
    prompt: str,
    essay: str,
    word_count: int,
    fp: str,
    *,
    image_paths: list[str] | None = None,
    date: str = "2026-12-06",
) -> int:
    return int(
        conn.execute(
            """
            INSERT INTO writing_submissions (
                practiced_date, task_type, test_name, prompt_text, image_paths_json,
                essay_text, word_count, capture_fingerprint
            ) VALUES (?, ?, ?, ?, ?, ?, ?, ?);
            """,
            (date, task_type, test_name, prompt, json.dumps(image_paths or []), essay, word_count, fp),
        ).lastrowid
    )


class TestPersistedCaptureRichness:
    def test_missing_or_empty_fingerprint_returns_none(self, tmp_path: Path) -> None:
        db_path = tmp_path / "richness_empty.db"
        init_db(db_path)
        for fp in ("", "   \n\t ", "koolearn:reading:result:999999"):
            assert _cli("capture-richness", {"fingerprint": fp}, db_path) == {"richness": None}

    def test_objective_tiers_detail_score_and_multipart_aggregation(self, tmp_path: Path) -> None:
        db_path = tmp_path / "richness_objective_tiers.db"
        init_db(db_path)

        cached_audio_p1 = _att(db_path, "audio/p1.mp3", b"ID3\x03\x00\x00\x00\x00\x00\x00")
        cached_audio_p2 = _att(db_path, "audio/p2.mp3", b"ID3\x03\x00\x00\x00\x00\x00\x01")
        cached_map = _att(db_path, "images/map1.png", b"\x89PNG\r\n\x1a\n" + b"\x11" * 16)

        with open_conn(db_path) as conn:
            q_sql = "INSERT INTO question_items (log_id, q_num, part, user_answer, correct_answer, is_correct) VALUES (?, ?, ?, ?, ?, 1);"

            log_t1 = _add_log(conn, "reading", "剑18 Test 1 Passage 1", "fp:obj:tier1")
            conn.executemany(q_sql, [(log_t1, q, 1, "TRUE", "TRUE") for q in range(1, 14)])

            log_t2_mat = _add_log(conn, "reading", "剑18 Test 1 Passage 2", "fp:obj:tier2_mat")
            conn.executemany(q_sql, [(log_t2_mat, q, 2, "A", "A") for q in range(14, 24)])
            _add_mat(
                conn,
                log_t2_mat,
                2,
                "Passage 2",
                blocks=_sample_blocks(5),
                groups=[_sample_group(0, 14, 18), _sample_group(1, 19, 23)],
            )

            log_t2_media = _add_log(conn, "listening", "剑18 Test 1 Part 1", "fp:obj:tier2_media")
            conn.executemany(q_sql, [(log_t2_media, q, 1, "ans", "ans") for q in range(1, 11)])
            _add_mat(conn, log_t2_media, 1, "Part 1", audio_url="https://chuguo-cos.koocdn.com/p1.mp3")

            log_t3 = _add_log(conn, "listening", "剑18 Test 1 Full", "fp:obj:tier3_full")
            conn.executemany(q_sql, [(log_t3, q, 1 if q <= 10 else 2, "ans", "ans") for q in range(1, 21)])
            _add_mat(
                conn,
                log_t3,
                1,
                "Part 1",
                blocks=_sample_blocks(3),
                groups=[_sample_group(0, 1, 10)],
                audio_url="https://chuguo-cos.koocdn.com/p1.mp3",
                audio_local=cached_audio_p1,
            )
            _add_mat(
                conn,
                log_t3,
                2,
                "Part 2",
                blocks=_sample_blocks(2),
                groups=[
                    _sample_group(
                        0,
                        11,
                        20,
                        image_urls=["https://uploadimg.koolearn.com/map1.png"],
                        image_local_paths=[cached_map],
                    )
                ],
                audio_url="https://chuguo-cos.koocdn.com/p2.mp3",
                audio_local=cached_audio_p2,
            )
            conn.commit()

        assert _richness(db_path, "  fp:obj:tier1 \n") == {
            "tier": 1,
            "detail_score": 13,
            "essay_normalized_text": None,
            "has_uncached_media": False,
        }
        assert _richness(db_path, "fp:obj:tier2_mat") == {
            "tier": 2,
            "detail_score": 46,
            "essay_normalized_text": None,
            "has_uncached_media": False,
        }
        assert _richness(db_path, "fp:obj:tier2_media") == {
            "tier": 2,
            "detail_score": 30,
            "essay_normalized_text": None,
            "has_uncached_media": True,
        }
        assert _richness(db_path, "fp:obj:tier3_full") == {
            "tier": 3,
            "detail_score": 116,
            "essay_normalized_text": None,
            "has_uncached_media": False,
        }

    def test_objective_uncached_audio_and_group_diagrams(self, tmp_path: Path) -> None:
        db_path = tmp_path / "richness_objective_media.db"
        init_db(db_path)

        cached_audio = _att(db_path, "audio/cached.mp3", b"ID3\x03\x00\x00\x00\x00\x00\x00")
        cached_diag_1 = _att(db_path, "images/diag1.png", b"\x89PNG\r\n\x1a\n" + b"\x22" * 16)
        cached_diag_2 = _att(db_path, "images/diag2.png", b"\x89PNG\r\n\x1a\n" + b"\x33" * 16)
        diag_urls = ["https://uploadimg.koolearn.com/diag1.png", "https://uploadimg.koolearn.com/diag2.png"]

        with open_conn(db_path) as conn:
            log_uncached_audio = _add_log(conn, "listening", "Uncached Audio", "fp:uncached:audio")
            _add_mat(
                conn,
                log_uncached_audio,
                1,
                "Part 1",
                blocks=_sample_blocks(2),
                audio_url="https://chuguo-cos.koocdn.com/a1.mp3",
            )

            log_partial_diag = _add_log(conn, "reading", "Partial Diagram", "fp:partial:diag")
            _add_mat(
                conn,
                log_partial_diag,
                1,
                "Passage 1",
                blocks=_sample_blocks(3),
                groups=[_sample_group(0, 1, 6, image_urls=diag_urls, image_local_paths=[cached_diag_1])],
            )

            log_missing_disk = _add_log(conn, "listening", "Deleted Audio", "fp:missing:disk_audio")
            _add_mat(
                conn,
                log_missing_disk,
                1,
                "Part 1",
                blocks=_sample_blocks(1),
                audio_url="https://chuguo-cos.koocdn.com/deleted.mp3",
                audio_local="attachments/audio/deleted.mp3",
            )
            conn.commit()

        assert _richness(db_path, "fp:uncached:audio") == {
            "tier": 3,
            "detail_score": 28,
            "essay_normalized_text": None,
            "has_uncached_media": True,
        }
        assert _richness(db_path, "fp:partial:diag") == {
            "tier": 3,
            "detail_score": 60,
            "essay_normalized_text": None,
            "has_uncached_media": True,
        }
        assert _richness(db_path, "fp:missing:disk_audio")["has_uncached_media"] is True

        with open_conn(db_path) as conn:
            conn.execute(
                "UPDATE practice_materials SET audio_local_path = ? WHERE log_id = ?;",
                (cached_audio, log_uncached_audio),
            )
            conn.execute(
                "UPDATE practice_materials SET question_groups_json = ? WHERE log_id = ?;",
                (
                    json.dumps(
                        [_sample_group(0, 1, 6, image_urls=diag_urls, image_local_paths=[cached_diag_1, cached_diag_2])]
                    ),
                    log_partial_diag,
                ),
            )
            conn.commit()

        assert _richness(db_path, "fp:uncached:audio")["has_uncached_media"] is False
        assert _richness(db_path, "fp:partial:diag")["has_uncached_media"] is False

    def test_writing_tiers_normalized_essay_and_task1_chart_caching(self, tmp_path: Path) -> None:
        db_path = tmp_path / "richness_writing.db"
        init_db(db_path)

        chart_primary = _att(db_path, "images/chart_primary.png", b"\x89PNG\r\n\x1a\n" + b"\x44" * 16)
        chart_extra = _att(db_path, "images/chart_extra.png", b"\x89PNG\r\n\x1a\n" + b"\x55" * 16)

        with open_conn(db_path) as conn:
            _add_writing(conn, "task2", "T1 No Prompt", "   ", "  Draft essay body.\n ", 110, "fp:writing:t1")
            _add_writing(
                conn,
                "task2",
                "剑18 Test 1 Task 2",
                "Discuss both views and give your opinion.",
                "\n  Public transport reduces emissions.  \n",
                265,
                "fp:writing:t2",
            )
            _add_writing(
                conn,
                "task1",
                "剑18 Test 1 Task 1",
                "The bar chart illustrates...",
                "Overall, the trend rose steadily.",
                175,
                "fp:writing:t3_uncached_primary",
                image_paths=["https://uploadimg.koolearn.com/chart1.png"],
            )
            _add_writing(
                conn,
                "task1",
                "剑18 Test 2 Task 1",
                "The two maps compare...",
                "  The island underwent major changes.  ",
                180,
                "fp:writing:t3_uncached_extra",
                image_paths=[chart_primary, "https://uploadimg.koolearn.com/chart2.png"],
            )
            _add_writing(
                conn,
                "task1",
                "剑18 Test 3 Task 1",
                "The two charts compare...",
                "Both charts show divergence.",
                190,
                "fp:writing:t3_cached_all",
                image_paths=[chart_primary, chart_extra],
            )
            _add_writing(
                conn,
                "task2",
                "剑18 Test 4 Task 2",
                "Some argue cities should expand parks.",
                "Urban green space improves mental health.",
                250,
                "fp:writing:linked_log",
            )
            conn.commit()

        expected = [
            ("fp:writing:t1", 1, 110, "Draft essay body.", False),
            ("fp:writing:t2", 2, 285, "Public transport reduces emissions.", False),
            ("fp:writing:t3_uncached_primary", 3, 245, "Overall, the trend rose steadily.", True),
            ("fp:writing:t3_uncached_extra", 3, 300, "The island underwent major changes.", True),
            ("fp:writing:t3_cached_all", 3, 310, "Both charts show divergence.", False),
            ("fp:writing:linked_log", 2, 270, "Urban green space improves mental health.", False),
        ]
        for fp, tier, detail, norm, uncached in expected:
            assert _richness(db_path, fp) == {
                "tier": tier,
                "detail_score": detail,
                "essay_normalized_text": norm,
                "has_uncached_media": uncached,
            }

        (db_path.parent / chart_extra).unlink()
        assert _richness(db_path, "fp:writing:t3_cached_all")["has_uncached_media"] is True

    def test_save_writing_capture_preserves_remote_extra_charts_for_retry_detection(self, tmp_path: Path) -> None:
        db_path = tmp_path / "writing_extra_retry.db"
        init_db(db_path)

        payload = {
            "source_url": "https://liuxue.koolearn.com/ielts/write/result/?id=7701&test=88001",
            "page_title": "剑18 Test 1 Task 1",
            "skill_hint": "writing",
            "source_fingerprint": "koolearn:writing:result:88001",
            "dom": {"title": "剑18 Test 1 Task 1"},
            "network_cache": [
                {
                    "url": "https://liuxue.koolearn.com/api/write/report?testResultId=88001",
                    "method": "GET",
                    "status": 200,
                    "body": {
                        "code": 0,
                        "data": {
                            "paperName": "剑18 Test 1 Task 1",
                            "skill": "writing",
                            "taskType": "task1",
                            "promptText": "The charts below show water usage in 1990 and 2020.",
                            "essayText": "Water consumption shifted dramatically between 1990 and 2020.",
                            "wordCount": 165,
                            "durationSec": 1200,
                            "imageUrl": "https://uploadimg.koolearn.com/ielts/w1_chart1.png",
                            "imageUrls": [
                                "https://uploadimg.koolearn.com/ielts/w1_chart1.png",
                                "https://uploadimg.koolearn.com/ielts/w1_chart2.png",
                            ],
                        },
                    },
                }
            ],
        }
        assert _cli("save-capture", payload, db_path)["mode"] == "writing"
        richness = _richness(db_path, "koolearn:writing:result:88001:task1")
        assert richness is not None
        assert richness["tier"] == 3
        assert richness["has_uncached_media"] is True
        assert richness["essay_normalized_text"] == "Water consumption shifted dramatically between 1990 and 2020."


class TestPerPartAndDiagramMaterialBackfill:
    def test_multipart_listening_partial_materials_are_caught_by_backfill(self, tmp_path: Path) -> None:
        db_path = tmp_path / "backfill_multipart_listening.db"
        init_db(db_path)

        audio_p1 = _att(db_path, "audio/listen_p1.mp3", b"ID3\x03\x00\x00\x00\x00\x00\x01")
        audio_p2 = _att(db_path, "audio/listen_p2.mp3", b"ID3\x03\x00\x00\x00\x00\x00\x02")
        q_sql = "INSERT INTO question_items (log_id, q_num, part, correct_answer, is_correct) VALUES (?, ?, ?, 'A', 1);"

        with open_conn(db_path) as conn:
            log_missing_p2 = _add_log(conn, "listening", "Mock Missing Part 2 Row", "fp:l:missing_p2")
            conn.executemany(q_sql, [(log_missing_p2, 1, 1), (log_missing_p2, 11, 2)])
            _add_mat(conn, log_missing_p2, 1, "Part 1", blocks=_sample_blocks(2), audio_local=audio_p1)

            log_p2_no_audio = _add_log(conn, "listening", "Mock Part 2 Missing Audio", "fp:l:p2_no_audio")
            conn.executemany(q_sql, [(log_p2_no_audio, 1, 1), (log_p2_no_audio, 11, 2)])
            _add_mat(conn, log_p2_no_audio, 1, "Part 1", blocks=_sample_blocks(2), audio_local=audio_p1)
            _add_mat(conn, log_p2_no_audio, 2, "Part 2", blocks=_sample_blocks(2))

            log_p2_no_blocks = _add_log(conn, "listening", "Mock Part 2 Empty Blocks", "fp:l:p2_no_blocks")
            _add_mat(conn, log_p2_no_blocks, 1, "Part 1", blocks=_sample_blocks(2), audio_local=audio_p1)
            _add_mat(conn, log_p2_no_blocks, 2, "Part 2", blocks="[]", audio_local=audio_p2)

            log_complete = _add_log(conn, "listening", "Mock Complete Listening", "fp:l:complete")
            conn.executemany(q_sql, [(log_complete, 1, 1), (log_complete, 11, 2)])
            _add_mat(conn, log_complete, 1, "Part 1", blocks=_sample_blocks(2), audio_local=audio_p1)
            _add_mat(conn, log_complete, 2, "Part 2", blocks=_sample_blocks(2), audio_local=audio_p2)
            conn.commit()

        candidates = _cli("backfill-candidates", {"skill": "listening"}, db_path)
        assert [row["test_name"] for row in candidates["logs"]] == [
            "Mock Missing Part 2 Row",
            "Mock Part 2 Missing Audio",
            "Mock Part 2 Empty Blocks",
        ]
        assert candidates["count"] == 3
        assert _cli("db-stats", {"skill": "listening"}, db_path)["backfill_count"] == 3

    def test_multipart_reading_partial_materials_and_zero_false_positives(self, tmp_path: Path) -> None:
        db_path = tmp_path / "backfill_multipart_reading.db"
        init_db(db_path)
        q_sql = (
            "INSERT INTO question_items (log_id, q_num, part, correct_answer, is_correct) VALUES (?, ?, ?, 'TRUE', 1);"
        )

        with open_conn(db_path) as conn:
            log_missing_p2 = _add_log(conn, "reading", "Reading Missing P2", "fp:r:missing_p2")
            conn.executemany(q_sql, [(log_missing_p2, 1, 1), (log_missing_p2, 14, 2)])
            _add_mat(conn, log_missing_p2, 1, "Passage 1", blocks=_sample_blocks(3))

            log_complete = _add_log(conn, "reading", "Reading Complete 3P", "fp:r:complete")
            conn.executemany(q_sql, [(log_complete, 1, 1), (log_complete, 14, 2), (log_complete, 27, 3)])
            for p in (1, 2, 3):
                _add_mat(conn, log_complete, p, f"Passage {p}", blocks=_sample_blocks(3))
            conn.commit()

        candidates = _cli("backfill-candidates", {"skill": "reading"}, db_path)
        assert [row["test_name"] for row in candidates["logs"]] == ["Reading Missing P2"]
        assert candidates["count"] == 1
        assert _cli("db-stats", {"skill": "reading"}, db_path)["backfill_count"] == 1

    def test_uncached_question_group_diagrams_flagged_for_reading_and_listening(self, tmp_path: Path) -> None:
        db_path = tmp_path / "backfill_diagrams.db"
        init_db(db_path)

        audio_ok = _att(db_path, "audio/map_part2.mp3", b"ID3\x03\x00\x00\x00\x00\x00\x03")
        img_1 = _att(db_path, "images/d1.png", b"\x89PNG\r\n\x1a\n" + b"\x66" * 16)
        img_2 = _att(db_path, "images/d2.png", b"\x89PNG\r\n\x1a\n" + b"\x77" * 16)
        d_urls = ["https://uploadimg.koolearn.com/d1.png", "https://uploadimg.koolearn.com/d2.png"]

        with open_conn(db_path) as conn:
            log_r_uncached = _add_log(conn, "reading", "Reading Uncached Diagram", "fp:r:diag_uncached")
            _add_mat(
                conn,
                log_r_uncached,
                1,
                "Passage 1",
                blocks=_sample_blocks(2),
                groups=[_sample_group(0, 1, 5, image_urls=[d_urls[0]])],
            )

            log_r_partial = _add_log(conn, "reading", "Reading Partial Diagrams", "fp:r:diag_partial")
            _add_mat(
                conn,
                log_r_partial,
                1,
                "Passage 1",
                blocks=_sample_blocks(2),
                groups=[_sample_group(0, 1, 5, image_urls=d_urls, image_local_paths=[img_1])],
            )

            log_r_complete = _add_log(conn, "reading", "Reading Cached Diagrams", "fp:r:diag_complete")
            _add_mat(
                conn,
                log_r_complete,
                1,
                "Passage 1",
                blocks=_sample_blocks(2),
                groups=[_sample_group(0, 1, 5, image_urls=d_urls, image_local_paths=[img_1, img_2])],
            )

            log_l_missing_map = _add_log(conn, "listening", "Listening Missing Map File", "fp:l:map_missing")
            _add_mat(
                conn,
                log_l_missing_map,
                2,
                "Part 2",
                blocks=_sample_blocks(2),
                audio_local=audio_ok,
                groups=[
                    _sample_group(
                        0,
                        15,
                        20,
                        image_urls=["https://uploadimg.koolearn.com/map_missing.png"],
                        image_local_paths=["attachments/images/nonexistent_map.png"],
                    )
                ],
            )

            log_l_complete_map = _add_log(conn, "listening", "Listening Cached Map", "fp:l:map_complete")
            _add_mat(
                conn,
                log_l_complete_map,
                2,
                "Part 2",
                blocks=_sample_blocks(2),
                audio_local=audio_ok,
                groups=[_sample_group(0, 15, 20, image_urls=[d_urls[0]], image_local_paths=[img_1])],
            )
            conn.commit()

        all_candidates = _cli("backfill-candidates", {}, db_path)
        assert [row["test_name"] for row in all_candidates["logs"]] == [
            "Reading Uncached Diagram",
            "Reading Partial Diagrams",
            "Listening Missing Map File",
        ]
        assert all_candidates["count"] == 3
        assert _cli("db-stats", {"skill": "reading"}, db_path)["backfill_count"] == 2
        assert _cli("db-stats", {"skill": "listening"}, db_path)["backfill_count"] == 1

        with open_conn(db_path) as conn:
            conn.execute(
                "UPDATE practice_materials SET question_groups_json = ? WHERE log_id = ?;",
                (
                    json.dumps([_sample_group(0, 1, 5, image_urls=d_urls, image_local_paths=[img_1, img_2])]),
                    log_r_partial,
                ),
            )
            conn.commit()

        assert _cli("db-stats", {"skill": "reading"}, db_path)["backfill_count"] == 1
        assert [r["test_name"] for r in _cli("backfill-candidates", {"skill": "reading"}, db_path)["logs"]] == [
            "Reading Uncached Diagram"
        ]

    def test_legacy_map_without_image_keys_triggers_backfill_and_richness_then_clears_on_cache(
        self, tmp_path: Path
    ) -> None:
        db_path = tmp_path / "backfill_legacy_map.db"
        init_db(db_path)

        audio_ok = _att(db_path, "audio/cam16_t1_p2.mp3", b"ID3\x03\x00\x00\x00\x00\x00\x04")
        cached_map = _att(db_path, "images/stevensons_site.png", b"\x89PNG\r\n\x1a\n" + b"\x88" * 16)
        cached_diag = _att(db_path, "images/reading_diag.png", b"\x89PNG\r\n\x1a\n" + b"\x99" * 16)

        legacy_listening_groups = [
            _sample_group(
                0, 11, 14, question_type="mcq", instruction="Questions 11–14 Choose the correct letter, A, B or C."
            ),
            _sample_group(
                1,
                15,
                20,
                question_type="map",
                instruction="Questions 15–20 Label the map below. Write the correct letter, A–J, next to Questions 15–20.",
            ),
        ]
        legacy_reading_diagram_groups = [_sample_group(0, 1, 5, question_type="diagram_labeling")]
        non_visual_groups = [
            _sample_group(
                0,
                1,
                5,
                question_type="gap_fill",
                instruction="Complete the notes about the ancient map and diagram archive.",
            )
        ]

        with open_conn(db_path) as conn:
            log_legacy_map = _add_log(
                conn, "listening", "剑16 Test 1 Part 2", "koolearn:listening:result:90002005", date="2026-12-05"
            )
            conn.executemany(
                "INSERT INTO question_items (log_id, q_num, part, question_type, group_index, user_answer, "
                "correct_answer, is_correct) VALUES (?, ?, 2, ?, ?, 'A', 'A', 1);",
                [(log_legacy_map, q, "mcq", 0) for q in range(11, 15)]
                + [(log_legacy_map, q, "map", 1) for q in range(15, 21)],
            )
            _add_mat(
                conn,
                log_legacy_map,
                2,
                "Part 2",
                blocks=_sample_blocks(3),
                groups=legacy_listening_groups,
                audio_url="https://daxue-oss.koocdn.com/upload/ti/sardine/sample-set/audio.mp3",
                audio_local=audio_ok,
            )

            log_legacy_diag = _add_log(
                conn, "reading", "剑16 Test 2 Passage 1", "koolearn:reading:result:90002006", date="2026-12-05"
            )
            _add_mat(
                conn, log_legacy_diag, 1, "Passage 1", blocks=_sample_blocks(3), groups=legacy_reading_diagram_groups
            )

            log_text_only = _add_log(
                conn, "reading", "剑16 Test 3 Passage 1", "koolearn:reading:result:90002007", date="2026-12-05"
            )
            _add_mat(conn, log_text_only, 1, "Passage 1", blocks=_sample_blocks(3), groups=non_visual_groups)
            conn.commit()

        all_candidates = _cli("backfill-candidates", {}, db_path)
        assert [row["test_name"] for row in all_candidates["logs"]] == ["剑16 Test 2 Passage 1", "剑16 Test 1 Part 2"]
        assert all_candidates["count"] == 2
        assert _cli("db-stats", {"skill": "listening"}, db_path)["backfill_count"] == 1
        assert _cli("db-stats", {"skill": "reading"}, db_path)["backfill_count"] == 1
        assert _richness(db_path, "koolearn:listening:result:90002005")["has_uncached_media"] is True
        assert _richness(db_path, "koolearn:reading:result:90002006")["has_uncached_media"] is True
        assert _richness(db_path, "koolearn:reading:result:90002007")["has_uncached_media"] is False

        cached_listening_groups = [
            legacy_listening_groups[0],
            {
                **legacy_listening_groups[1],
                "image_urls": ["https://daxue-oss.koocdn.com/upload/ti/sardine/sample-set/plan.png"],
                "image_local_paths": [cached_map],
            },
        ]
        cached_reading_groups = [{**legacy_reading_diagram_groups[0], "image_local_paths": [cached_diag]}]
        with open_conn(db_path) as conn:
            conn.execute(
                "UPDATE practice_materials SET question_groups_json = ? WHERE log_id = ?;",
                (json.dumps(cached_listening_groups), log_legacy_map),
            )
            conn.execute(
                "UPDATE practice_materials SET question_groups_json = ? WHERE log_id = ?;",
                (json.dumps(cached_reading_groups), log_legacy_diag),
            )
            conn.commit()

        assert _cli("backfill-candidates", {}, db_path)["count"] == 0
        assert _cli("db-stats", {"skill": "listening"}, db_path)["backfill_count"] == 0
        assert _cli("db-stats", {"skill": "reading"}, db_path)["backfill_count"] == 0
        assert _richness(db_path, "koolearn:listening:result:90002005")["has_uncached_media"] is False
        assert _richness(db_path, "koolearn:reading:result:90002006")["has_uncached_media"] is False

    def test_legacy_recover_and_review_bundle_preserve_group_images_and_range_fallback(self, tmp_path: Path) -> None:
        db_path = tmp_path / "recover_preserves_images.db"
        init_db(db_path)

        cached_map = _att(db_path, "images/plan_site.png", b"\x89PNG\r\n\x1a\n" + b"\xaa" * 16)
        cached_diag = _att(db_path, "images/diagram_part1.png", b"\x89PNG\r\n\x1a\n" + b"\xbb" * 16)
        map_url = "https://daxue-oss.koocdn.com/upload/ti/sardine/synthetic-assets/sample-set/plan.png"
        diag_url = "https://daxue-oss.koocdn.com/upload/ti/sardine/reading_diag.png"

        with open_conn(db_path) as conn:
            log_listen = _add_log(conn, "listening", "剑16 Test 1 Part 2", "fp:recover:listen_map", date="2026-12-07")
            conn.executemany(
                "INSERT INTO question_items (log_id, q_num, part, question_type, question_text, group_index, "
                "user_answer, correct_answer, is_correct) VALUES (?, ?, 2, ?, ?, ?, 'A', 'A', 1);",
                [(log_listen, q, "mcq", f"{q} MCQ stem?", 0) for q in range(11, 15)]
                + [(log_listen, q, "map", f"{q} Map place", 1) for q in range(15, 21)],
            )
            _add_mat(
                conn,
                log_listen,
                2,
                "Part 2",
                blocks=_sample_blocks(2),
                groups=[
                    _sample_group(0, 11, 14),
                    _sample_group(1, 15, 20, image_urls=[map_url], image_local_paths=[cached_map]),
                ],
            )

            log_read = _add_log(conn, "reading", "剑16 Test 1 Passage 1", "fp:recover:read_diag", date="2026-12-07")
            conn.executemany(
                "INSERT INTO question_items (log_id, q_num, part, question_type, question_text, group_index, "
                "user_answer, correct_answer, is_correct) VALUES (?, ?, 1, 'diagram', ?, 9, 'wheel', 'wheel', 1);",
                [(log_read, q, f"{q} Label part {q}") for q in range(1, 5)],
            )
            _add_mat(
                conn,
                log_read,
                1,
                "Passage 1",
                blocks=_sample_blocks(2),
                groups=[
                    _sample_group(
                        0, 1, 4, question_type="diagram", image_urls=[diag_url], image_local_paths=[cached_diag]
                    )
                ],
            )
            conn.commit()

        swift_src = f"""
import Foundation
import IELTSData

let db = try DatabaseManager(path: {json.dumps(str(db_path))})
let recListen = ObjectiveMaterialNormalizer.recoverGroups(
    for: try db.fetchQuestionItems(logId: {log_listen}),
    existingMaterials: try db.fetchPracticeMaterials(logId: {log_listen})
)
precondition(recListen.groups.count == 2)
precondition(recListen.groups[0].imageUrls == nil && recListen.groups[0].imageLocalPaths == nil)
precondition(recListen.groups[1].imageUrls == [{json.dumps(map_url)}])
precondition(recListen.groups[1].imageLocalPaths == [{json.dumps(cached_map)}])

let recRead = ObjectiveMaterialNormalizer.recoverGroups(
    for: try db.fetchQuestionItems(logId: {log_read}),
    existingMaterials: try db.fetchPracticeMaterials(logId: {log_read})
)
precondition(recRead.groups.count == 1)
precondition(recRead.groups[0].imageUrls == [{json.dumps(diag_url)}])
precondition(recRead.groups[0].imageLocalPaths == [{json.dumps(cached_diag)}])

let listenBundle = try db.fetchObjectiveLogReviewBundle(logId: {log_listen})
precondition(listenBundle.recoveredGroups.groups.count == 2)
let mapGroup = listenBundle.recoveredGroups.groups[1]
precondition(mapGroup.imageUrls == [{json.dumps(map_url)}], "Lost map imageUrls: \\(String(describing: mapGroup.imageUrls))")
precondition(
    mapGroup.imageLocalPaths == [{json.dumps(cached_map)}],
    "Lost map imageLocalPaths: \\(String(describing: mapGroup.imageLocalPaths))",
)

let readBundle = try db.fetchObjectiveLogReviewBundle(logId: {log_read})
precondition(readBundle.recoveredGroups.groups.count == 1)
let diagGroup = readBundle.recoveredGroups.groups[0]
precondition(diagGroup.imageUrls == [{json.dumps(diag_url)}], "Lost diag imageUrls: \\(String(describing: diagGroup.imageUrls))")
precondition(
    diagGroup.imageLocalPaths == [{json.dumps(cached_diag)}],
    "Lost diag imageLocalPaths: \\(String(describing: diagGroup.imageLocalPaths))",
)
print("OK")
"""
        assert compile_and_run_swift(tmp_path, "review_bundle_images", swift_src).strip() == "OK"

    def test_swift_api_contract_partial_extra_chart_retry_and_inprocess_backfill_cache_invalidation(
        self, tmp_path: Path
    ) -> None:
        db_path = tmp_path / "swift_contract.db"
        init_db(db_path)

        audio_p1 = _att(db_path, "audio/p1.mp3", b"ID3\x03\x00\x00\x00\x00\x00\x01")
        audio_p2 = _att(db_path, "audio/p2.mp3", b"ID3\x03\x00\x00\x00\x00\x00\x02")
        chart_primary = _att(db_path, "images/primary.png", b"\x89PNG\r\n\x1a\n" + b"\x01" * 16)
        chart_extra1 = _att(db_path, "images/extra1.png", b"\x89PNG\r\n\x1a\n" + b"\x02" * 16)
        chart_extra2 = _att(db_path, "images/extra2.png", b"\x89PNG\r\n\x1a\n" + b"\x03" * 16)

        swift_src = f"""
import Foundation
import IELTSData

let db = try DatabaseManager(path: {json.dumps(str(db_path))})

let expectedNil: PersistedCaptureRichness? = try db.fetchPersistedCaptureRichness(forFingerprint: "missing")
precondition(expectedNil == nil, "Expected nil for missing fingerprint")
let sampleDefault = PersistedCaptureRichness(tier: 2, detailScore: 42)
precondition(sampleDefault == PersistedCaptureRichness(tier: 2, detailScore: 42, essayNormalizedText: nil, hasUncachedMedia: false))

let fpWrite = "koolearn:writing:task1:partial-extra"
let partialWriting = CapturedWritingDraft(
    taskType: .task1, testName: "剑18 Test 2 Task 1", promptText: "Compare the three charts.",
    essayText: "  All three charts show clear growth.  ", wordCount: 185, durationSec: 1100,
    imageUrl: "https://uploadimg.koolearn.com/primary.png", imagePath: {json.dumps(chart_primary)},
    captureFingerprint: fpWrite, sourceUrl: "https://liuxue.koolearn.com/ielts/write/result/?id=1&test=2",
    extraImageUrls: ["https://uploadimg.koolearn.com/extra1.png", "https://uploadimg.koolearn.com/extra2.png"],
    extraImagePaths: [{json.dumps(chart_extra1)}, ""]
)
_ = try db.saveWritingCapture(partialWriting)
let partialRichness = try db.fetchPersistedCaptureRichness(forFingerprint: fpWrite)
let expectedPartial = PersistedCaptureRichness(
    tier: 3,
    detailScore: 185 + 3 * 50 + 20,
    essayNormalizedText: "All three charts show clear growth.",
    hasUncachedMedia: true
)
precondition(
    partialRichness == expectedPartial,
    "Unexpected partial writing richness: \\(String(describing: partialRichness))"
)

var cachedWriting = partialWriting
cachedWriting.extraImagePaths = [{json.dumps(chart_extra1)}, {json.dumps(chart_extra2)}]
_ = try db.saveWritingCapture(cachedWriting)
let cachedRichness = try db.fetchPersistedCaptureRichness(forFingerprint: fpWrite)
let expectedCached = PersistedCaptureRichness(
    tier: 3,
    detailScore: 185 + 3 * 50 + 20,
    essayNormalizedText: "All three charts show clear growth.",
    hasUncachedMedia: false
)
precondition(
    cachedRichness == expectedCached,
    "Unexpected cached writing richness: \\(String(describing: cachedRichness))"
)

let objDraft = CapturedObjectiveTestDraft(
    skill: .listening, testName: "剑18 Test 2 Full Listening", practicedDate: "2026-12-06",
    rawScore: 2, bandScore: nil, partBreakdown: ["p1": 1, "p2": 1],
    items: [
        CapturedQuestionDraft(
            qNum: 1, part: 1, questionType: "gap_fill", questionText: "Q1",
            userAnswer: "a", correctAnswer: "a", isCorrect: true
        ),
        CapturedQuestionDraft(
            qNum: 11, part: 2, questionType: "gap_fill", questionText: "Q11",
            userAnswer: "b", correctAnswer: "b", isCorrect: true
        )
    ],
    captureFingerprint: "koolearn:listening:result:cache-test",
    sourceUrl: "https://liuxue.koolearn.com/ielts/listen/result/?id=10&test=20",
    materials: [
        PracticeMaterialDraft(
            part: 1,
            title: "Part 1",
            contentBlocks: [ContentBlock(id: "b1", label: "A", text: "Transcript part 1.")],
            questionGroups: [],
            audioUrl: "https://chuguo-cos.koocdn.com/p1.mp3",
            audioLocalPath: {json.dumps(audio_p1)}
        )
    ]
)
let logId = try db.saveCaptureDraft(.objectiveTest(objDraft))
let beforeCount = try db.countLogsNeedingMaterialBackfill(skill: .listening)
precondition(beforeCount == 1, "Expected 1 incomplete listening log before Part 2 backfill, got \\(beforeCount)")

try db.upsertPracticeMaterials(logId: logId, materials: [
    PracticeMaterialDraft(
        part: 2,
        title: "Part 2",
        contentBlocks: [ContentBlock(id: "b2", label: "A", text: "Transcript part 2.")],
        questionGroups: [],
        audioUrl: "https://chuguo-cos.koocdn.com/p2.mp3",
        audioLocalPath: {json.dumps(audio_p2)}
    )
])
let afterCount = try db.countLogsNeedingMaterialBackfill(skill: .listening)
precondition(afterCount == 0, "Expected 0 incomplete listening logs after Part 2 backfill, got \\(afterCount)")
print("OK")
"""
        assert compile_and_run_swift(tmp_path, "contract_harness", swift_src).strip() == "OK"

    def test_writing_persisted_richness_fallback_dedups_legacy_hash_and_whitespace_variants(
        self, tmp_path: Path
    ) -> None:
        db_path = tmp_path / "writing_richness_fallback.db"
        init_db(db_path)

        swift_src = f"""
import Foundation
import IELTSData

let db = try DatabaseManager(path: {json.dumps(str(db_path))})
let p1 = "In some countries, more and more people are becoming interested in finding out about the history of the house they live in."
let p2 = "First, local museums and family interviews provide reliable historical clues."
let p3 = "In conclusion, researching a building's background is practical and worthwhile."

let answerDraft = CapturedWritingDraft(
    taskType: .task2, testName: "剑16 Test 1 Task 2",
    promptText: "In some countries, people research their house history.\\n\\nWhat are the reasons?",
    essayText: "\\(p1) \\n\\n\\(p2) \\n\\n\\(p3)", wordCount: 44, durationSec: 1395,
    captureFingerprint: "koolearn:writing:hash:df2b11281f6ad500",
    sourceUrl: "https://liuxue.koolearn.com/ielts/write/answer/?id=4192"
)
let savedId = try db.saveWritingCapture(answerDraft)

let resultSameEssay = CapturedWritingDraft(
    taskType: .task2,
    testName: "剑16 Test 1 Task 2",
    promptText: "You should spend about 40 minutes on this task. "
        + "In some countries, people research their house history. What are the reasons?",
    essayText: "\\(p1)\\n\\n\\(p2)\\n\\n\\(p3)",
    wordCount: 44,
    durationSec: 1395,
    captureFingerprint: "koolearn:writing:hash:new_canonical_4192",
    sourceUrl: "https://liuxue.koolearn.com/ielts/write/result/?id=4192"
)
let matchedPersisted = try db.fetchPersistedCaptureRichness(
    forFingerprint: resultSameEssay.captureFingerprint,
    fallbackDraft: .writing(resultSameEssay)
)
precondition(matchedPersisted != nil, "Expected fallback richness match for legacy writing hash")
precondition(matchedPersisted?.shouldUpgrade(for: .writing(resultSameEssay), attachmentStore: db.attachmentStore) == false,
             "Whitespace-only writing difference must NOT request an upgrade popup")

let resultFlattened = CapturedWritingDraft(
    taskType: .task2, testName: "剑16", promptText: resultSameEssay.promptText,
    essayText: "\\(p1) \\(p2) \\(p3)", wordCount: 44, durationSec: 1395,
    captureFingerprint: "koolearn:writing:hash:dbc2351a023baa73",
    sourceUrl: "https://liuxue.koolearn.com/ielts/write/result/?id=4192"
)
precondition(matchedPersisted?.shouldUpgrade(for: .writing(resultFlattened), attachmentStore: db.attachmentStore) == false,
             "Flattened variant of identical essay must NOT request an upgrade popup")

let revisedDraft = CapturedWritingDraft(
    taskType: .task2, testName: "剑16 Test 1 Task 2", promptText: answerDraft.promptText,
    essayText: "\\(p1)\\n\\n\\(p2) Archival city maps are also helpful.\\n\\n\\(p3)", wordCount: 50, durationSec: 1450,
    captureFingerprint: "koolearn:writing:hash:df2b11281f6ad500",
    sourceUrl: "https://liuxue.koolearn.com/ielts/write/answer/?id=4192"
)
precondition(matchedPersisted?.shouldUpgrade(for: .writing(revisedDraft), attachmentStore: db.attachmentStore) == true,
             "Genuine writing revision must still trigger upgrade")

let mergedId = try db.saveWritingCapture(resultFlattened)
precondition(mergedId == savedId, "Expected in-place merge onto savedId \\(savedId), got \\(mergedId)")
print("OK")
"""
        assert compile_and_run_swift(tmp_path, "writing_fallback_check", swift_src).strip() == "OK"
