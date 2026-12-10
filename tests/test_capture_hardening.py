from __future__ import annotations

import json
import os
import sqlite3
import subprocess
import sys
from pathlib import Path
from typing import Any

import pytest

REPO_ROOT = Path(__file__).resolve().parent.parent
INIT_DB_SCRIPT = REPO_ROOT / "scripts" / "init_db.py"
CLI_BIN = REPO_ROOT / "app" / ".build" / "debug" / "ielts-cli"


def _run_init_db(db_path: Path) -> None:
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
    assert res.returncode == 0, f"init_db.py failed:\nstdout={res.stdout}\nstderr={res.stderr}"


def _invoke_cli(
    subcommand: str,
    payload: Any,
    db_path: Path,
    extra_args: list[str] | None = None,
) -> dict[str, Any]:
    assert CLI_BIN.exists(), f"Core CLI executable not built yet: {CLI_BIN}"
    env = os.environ.copy()
    env["IELTS_DB_PATH"] = str(db_path)
    raw_stdin = "" if payload is None else json.dumps(payload, ensure_ascii=False)
    res = subprocess.run(
        [str(CLI_BIN), subcommand, *(extra_args or [])],
        input=raw_stdin,
        cwd=str(REPO_ROOT),
        env=env,
        capture_output=True,
        text=True,
        timeout=20,
    )
    assert res.returncode == 0, (
        f"ielts-cli {subcommand} failed (rc={res.returncode})\n"
        f"stdout: {res.stdout}\nstderr: {res.stderr}"
    )
    return json.loads(res.stdout)


def _open_conn(db_path: Path) -> sqlite3.Connection:
    conn = sqlite3.connect(str(db_path), timeout=5.0)
    conn.execute("PRAGMA busy_timeout = 5000;")
    conn.execute("PRAGMA foreign_keys = ON;")
    return conn


def _create_attachment(db_path: Path, subdir: str, filename: str, content: bytes) -> str:
    rel = f"attachments/{subdir}/{filename}"
    target = db_path.parent / rel
    target.parent.mkdir(parents=True, exist_ok=True)
    target.write_bytes(content)
    return rel


def _sample_blocks(count: int) -> str:
    return json.dumps(
        [{"id": f"p{i}", "label": chr(64 + i), "text": f"Paragraph {i} authentic source text."} for i in range(1, count + 1)],
        ensure_ascii=False,
    )


def _sample_group(
    group_index: int = 0,
    q_start: int = 1,
    q_end: int = 5,
    image_urls: list[str] | None = None,
    image_local_paths: list[str] | None = None,
) -> dict[str, Any]:
    group: dict[str, Any] = {
        "group_index": group_index,
        "q_start": q_start,
        "q_end": q_end,
        "question_type": "map" if (image_urls or image_local_paths) else "gap_fill",
        "instruction": "Label the diagram below.",
        "shared_stem": "",
        "options": [],
        "allow_reuse": False,
    }
    if image_urls is not None:
        group["image_urls"] = image_urls
    if image_local_paths is not None:
        group["image_local_paths"] = image_local_paths
    return group


class TestPersistedCaptureRichness:
    def test_missing_or_empty_fingerprint_returns_none(self, tmp_path: Path) -> None:
        db_path = tmp_path / "richness_empty.db"
        _run_init_db(db_path)

        for fp in ("", "   \n\t ", "koolearn:reading:result:999999"):
            resp = _invoke_cli("capture-richness", {"fingerprint": fp}, db_path)
            assert resp == {"richness": None}

    def test_objective_tiers_detail_score_and_multipart_aggregation(self, tmp_path: Path) -> None:
        db_path = tmp_path / "richness_objective_tiers.db"
        _run_init_db(db_path)

        cached_audio_p1 = _create_attachment(db_path, "audio", "p1.mp3", b"ID3\x03\x00\x00\x00\x00\x00\x00")
        cached_audio_p2 = _create_attachment(db_path, "audio", "p2.mp3", b"ID3\x03\x00\x00\x00\x00\x00\x01")
        cached_map = _create_attachment(db_path, "images", "map1.png", b"\x89PNG\r\n\x1a\n" + b"\x11" * 16)

        with _open_conn(db_path) as conn:
            # Tier 1: 13 question items, 0 materials -> detailScore = 13
            log_t1 = int(
                conn.execute(
                    """
                    INSERT INTO practice_logs (practiced_date, skill, test_name, capture_fingerprint)
                    VALUES ('2026-12-06', 'reading', '剑18 Test 1 Passage 1', 'fp:obj:tier1');
                    """
                ).lastrowid
            )
            conn.executemany(
                """
                INSERT INTO question_items (log_id, q_num, part, user_answer, correct_answer, is_correct)
                VALUES (?, ?, 1, 'TRUE', 'TRUE', 1);
                """,
                [(log_t1, q) for q in range(1, 14)],
            )

            # Tier 2 (materials only): 10 items, 5 blocks, 2 groups, no media
            # detailScore = 10 + 5*4 + 2*8 = 46
            log_t2_mat = int(
                conn.execute(
                    """
                    INSERT INTO practice_logs (practiced_date, skill, test_name, capture_fingerprint)
                    VALUES ('2026-12-06', 'reading', '剑18 Test 1 Passage 2', 'fp:obj:tier2_mat');
                    """
                ).lastrowid
            )
            conn.executemany(
                """
                INSERT INTO question_items (log_id, q_num, part, user_answer, correct_answer, is_correct)
                VALUES (?, ?, 2, 'A', 'A', 1);
                """,
                [(log_t2_mat, q) for q in range(14, 24)],
            )
            conn.execute(
                """
                INSERT INTO practice_materials (log_id, part, title, content_blocks_json, question_groups_json)
                VALUES (?, 2, 'Passage 2', ?, ?);
                """,
                (log_t2_mat, _sample_blocks(5), json.dumps([_sample_group(0, 14, 18), _sample_group(1, 19, 23)])),
            )

            # Tier 2 (media only): 10 items, 0 blocks, 0 groups, 1 remote audio (uncached)
            # detailScore = 10 + 1*20 = 30
            log_t2_media = int(
                conn.execute(
                    """
                    INSERT INTO practice_logs (practiced_date, skill, test_name, capture_fingerprint)
                    VALUES ('2026-12-06', 'listening', '剑18 Test 1 Part 1', 'fp:obj:tier2_media');
                    """
                ).lastrowid
            )
            conn.executemany(
                """
                INSERT INTO question_items (log_id, q_num, part, user_answer, correct_answer, is_correct)
                VALUES (?, ?, 1, 'ans', 'ans', 1);
                """,
                [(log_t2_media, q) for q in range(1, 11)],
            )
            conn.execute(
                """
                INSERT INTO practice_materials (log_id, part, title, content_blocks_json, question_groups_json, audio_url, audio_local_path)
                VALUES (?, 1, 'Part 1', '[]', '[]', 'https://chuguo-cos.koocdn.com/p1.mp3', '');
                """,
                (log_t2_media,),
            )

            # Tier 3 (multi-part complete with cached audio + cached map diagram):
            # 20 items; Part 1 (3 blocks, 1 group, audio) + Part 2 (2 blocks, 1 group w/ 1 image, audio)
            # blockCount = 5, groupCount = 2, audioCount = 2, imageCount = 1
            # detailScore = 20 + 5*4 + 2*8 + 2*20 + 1*20 = 116
            log_t3 = int(
                conn.execute(
                    """
                    INSERT INTO practice_logs (practiced_date, skill, test_name, capture_fingerprint)
                    VALUES ('2026-12-06', 'listening', '剑18 Test 1 Full', 'fp:obj:tier3_full');
                    """
                ).lastrowid
            )
            conn.executemany(
                """
                INSERT INTO question_items (log_id, q_num, part, user_answer, correct_answer, is_correct)
                VALUES (?, ?, ?, 'ans', 'ans', 1);
                """,
                [(log_t3, q, 1 if q <= 10 else 2) for q in range(1, 21)],
            )
            conn.execute(
                """
                INSERT INTO practice_materials (
                    log_id, part, title, content_blocks_json, question_groups_json, audio_url, audio_local_path
                )
                VALUES
                    (?, 1, 'Part 1', ?, ?, 'https://chuguo-cos.koocdn.com/p1.mp3', ?),
                    (?, 2, 'Part 2', ?, ?, 'https://chuguo-cos.koocdn.com/p2.mp3', ?);
                """,
                (
                    log_t3,
                    _sample_blocks(3),
                    json.dumps([_sample_group(0, 1, 10)]),
                    cached_audio_p1,
                    log_t3,
                    _sample_blocks(2),
                    json.dumps(
                        [
                            _sample_group(
                                0,
                                11,
                                20,
                                image_urls=["https://uploadimg.koolearn.com/map1.png"],
                                image_local_paths=[cached_map],
                            )
                        ]
                    ),
                    cached_audio_p2,
                ),
            )
            conn.commit()

        r_t1 = _invoke_cli("capture-richness", {"fingerprint": "  fp:obj:tier1 \n"}, db_path)["richness"]
        assert r_t1 == {
            "tier": 1,
            "detail_score": 13,
            "essay_normalized_text": None,
            "has_uncached_media": False,
        }

        r_t2_mat = _invoke_cli("capture-richness", {"fingerprint": "fp:obj:tier2_mat"}, db_path)["richness"]
        assert r_t2_mat == {
            "tier": 2,
            "detail_score": 46,
            "essay_normalized_text": None,
            "has_uncached_media": False,
        }

        r_t2_media = _invoke_cli("capture-richness", {"fingerprint": "fp:obj:tier2_media"}, db_path)["richness"]
        assert r_t2_media == {
            "tier": 2,
            "detail_score": 30,
            "essay_normalized_text": None,
            "has_uncached_media": True,
        }

        r_t3 = _invoke_cli("capture-richness", {"fingerprint": "fp:obj:tier3_full"}, db_path)["richness"]
        assert r_t3 == {
            "tier": 3,
            "detail_score": 116,
            "essay_normalized_text": None,
            "has_uncached_media": False,
        }

    def test_objective_uncached_audio_and_group_diagrams(self, tmp_path: Path) -> None:
        db_path = tmp_path / "richness_objective_media.db"
        _run_init_db(db_path)

        cached_audio = _create_attachment(db_path, "audio", "cached.mp3", b"ID3\x03\x00\x00\x00\x00\x00\x00")
        cached_diag_1 = _create_attachment(db_path, "images", "diag1.png", b"\x89PNG\r\n\x1a\n" + b"\x22" * 16)
        cached_diag_2 = _create_attachment(db_path, "images", "diag2.png", b"\x89PNG\r\n\x1a\n" + b"\x33" * 16)

        with _open_conn(db_path) as conn:
            # 1. Remote audio with empty audio_local_path -> has_uncached_media = True
            log_uncached_audio = int(
                conn.execute(
                    """
                    INSERT INTO practice_logs (practiced_date, skill, test_name, capture_fingerprint)
                    VALUES ('2026-12-06', 'listening', 'Uncached Audio', 'fp:uncached:audio');
                    """
                ).lastrowid
            )
            conn.execute(
                """
                INSERT INTO practice_materials (log_id, part, title, content_blocks_json, audio_url, audio_local_path)
                VALUES (?, 1, 'Part 1', ?, 'https://chuguo-cos.koocdn.com/a1.mp3', '');
                """,
                (log_uncached_audio, _sample_blocks(2)),
            )

            # 2. Reading with 2 remote diagram URLs, only 1 cached locally -> has_uncached_media = True
            log_partial_diag = int(
                conn.execute(
                    """
                    INSERT INTO practice_logs (practiced_date, skill, test_name, capture_fingerprint)
                    VALUES ('2026-12-06', 'reading', 'Partial Diagram', 'fp:partial:diag');
                    """
                ).lastrowid
            )
            conn.execute(
                """
                INSERT INTO practice_materials (log_id, part, title, content_blocks_json, question_groups_json)
                VALUES (?, 1, 'Passage 1', ?, ?);
                """,
                (
                    log_partial_diag,
                    _sample_blocks(3),
                    json.dumps(
                        [
                            _sample_group(
                                0,
                                1,
                                6,
                                image_urls=[
                                    "https://uploadimg.koolearn.com/diag1.png",
                                    "https://uploadimg.koolearn.com/diag2.png",
                                ],
                                image_local_paths=[cached_diag_1],
                            )
                        ]
                    ),
                ),
            )

            # 3. Listening with cached audio + missing-on-disk audio file
            log_missing_disk = int(
                conn.execute(
                    """
                    INSERT INTO practice_logs (practiced_date, skill, test_name, capture_fingerprint)
                    VALUES ('2026-12-06', 'listening', 'Deleted Audio', 'fp:missing:disk_audio');
                    """
                ).lastrowid
            )
            conn.execute(
                """
                INSERT INTO practice_materials (log_id, part, title, content_blocks_json, audio_url, audio_local_path)
                VALUES (?, 1, 'Part 1', ?, 'https://chuguo-cos.koocdn.com/deleted.mp3', 'attachments/audio/deleted.mp3');
                """,
                (log_missing_disk, _sample_blocks(1)),
            )
            conn.commit()

        r_audio = _invoke_cli("capture-richness", {"fingerprint": "fp:uncached:audio"}, db_path)["richness"]
        assert r_audio == {
            "tier": 3,
            "detail_score": 28,  # 0 items + 2*4 blocks + 0 groups + 1*20 audio
            "essay_normalized_text": None,
            "has_uncached_media": True,
        }

        r_partial = _invoke_cli("capture-richness", {"fingerprint": "fp:partial:diag"}, db_path)["richness"]
        assert r_partial == {
            "tier": 3,
            "detail_score": 60,  # 0 items + 3*4 blocks + 1*8 groups + 2*20 images
            "essay_normalized_text": None,
            "has_uncached_media": True,
        }

        r_missing = _invoke_cli("capture-richness", {"fingerprint": "fp:missing:disk_audio"}, db_path)["richness"]
        assert r_missing["has_uncached_media"] is True

        # Upgrade log_partial_diag with both local paths + log_uncached_audio with cached_audio -> both become False
        with _open_conn(db_path) as conn:
            conn.execute(
                "UPDATE practice_materials SET audio_local_path = ? WHERE log_id = ?;",
                (cached_audio, log_uncached_audio),
            )
            conn.execute(
                "UPDATE practice_materials SET question_groups_json = ? WHERE log_id = ?;",
                (
                    json.dumps(
                        [
                            _sample_group(
                                0,
                                1,
                                6,
                                image_urls=[
                                    "https://uploadimg.koolearn.com/diag1.png",
                                    "https://uploadimg.koolearn.com/diag2.png",
                                ],
                                image_local_paths=[cached_diag_1, cached_diag_2],
                            )
                        ]
                    ),
                    log_partial_diag,
                ),
            )
            conn.commit()

        assert _invoke_cli("capture-richness", {"fingerprint": "fp:uncached:audio"}, db_path)["richness"]["has_uncached_media"] is False
        assert _invoke_cli("capture-richness", {"fingerprint": "fp:partial:diag"}, db_path)["richness"]["has_uncached_media"] is False

    def test_writing_tiers_normalized_essay_and_task1_chart_caching(self, tmp_path: Path) -> None:
        db_path = tmp_path / "richness_writing.db"
        _run_init_db(db_path)

        chart_primary = _create_attachment(db_path, "images", "chart_primary.png", b"\x89PNG\r\n\x1a\n" + b"\x44" * 16)
        chart_extra = _create_attachment(db_path, "images", "chart_extra.png", b"\x89PNG\r\n\x1a\n" + b"\x55" * 16)

        with _open_conn(db_path) as conn:
            # Tier 1: essay without prompt -> tier=1, detailScore = 110
            conn.execute(
                """
                INSERT INTO writing_submissions (
                    task_type, test_name, prompt_text, image_path, extra_image_paths_json,
                    essay_text, word_count, capture_fingerprint
                )
                VALUES ('task2', 'T1 No Prompt', '   ', '', '[]', '  Draft essay body.\n ', 110, 'fp:writing:t1');
                """
            )
            # Tier 2: Task 2 prompt + essay, no chart -> tier=2, detailScore = 265 + 20 = 285
            conn.execute(
                """
                INSERT INTO writing_submissions (
                    task_type, test_name, prompt_text, image_path, extra_image_paths_json,
                    essay_text, word_count, capture_fingerprint
                )
                VALUES (
                    'task2', '剑18 Test 1 Task 2', 'Discuss both views and give your opinion.',
                    '', '[]', '\n  Public transport reduces emissions.  \n', 265, 'fp:writing:t2'
                );
                """
            )
            # Tier 3: Task 1 with uncached remote primary chart -> has_uncached_media = True
            conn.execute(
                """
                INSERT INTO writing_submissions (
                    task_type, test_name, prompt_text, image_path, extra_image_paths_json,
                    essay_text, word_count, capture_fingerprint
                )
                VALUES (
                    'task1', '剑18 Test 1 Task 1', 'The bar chart illustrates...',
                    'https://uploadimg.koolearn.com/chart1.png', '[]',
                    'Overall, the trend rose steadily.', 175, 'fp:writing:t3_uncached_primary'
                );
                """
            )
            # Tier 3: Task 1 with cached primary chart + uncached remote extra chart -> detailScore = 180 + 2*50 + 20 = 300
            conn.execute(
                """
                INSERT INTO writing_submissions (
                    task_type, test_name, prompt_text, image_path, extra_image_paths_json,
                    essay_text, word_count, capture_fingerprint
                )
                VALUES (
                    'task1', '剑18 Test 2 Task 1', 'The two maps compare...',
                    ?, '["https://uploadimg.koolearn.com/chart2.png"]',
                    '  The island underwent major changes.  ', 180, 'fp:writing:t3_uncached_extra'
                );
                """,
                (chart_primary,),
            )
            # Tier 3: Task 1 with BOTH primary & extra charts cached on disk -> has_uncached_media = False
            conn.execute(
                """
                INSERT INTO writing_submissions (
                    task_type, test_name, prompt_text, image_path, extra_image_paths_json,
                    essay_text, word_count, capture_fingerprint
                )
                VALUES (
                    'task1', '剑18 Test 3 Task 1', 'The two charts compare...',
                    ?, ?, 'Both charts show divergence.', 190, 'fp:writing:t3_cached_all'
                );
                """,
                (chart_primary, json.dumps([chart_extra])),
            )
            # Writing submission that ALSO has a linked `practice_logs` row with the same capture_fingerprint
            # (as created during AGY SOP 2 writing grading) must still resolve writing richness!
            sub_linked = int(
                conn.execute(
                    """
                    INSERT INTO writing_submissions (
                        task_type, test_name, prompt_text, image_path, extra_image_paths_json,
                        essay_text, word_count, capture_fingerprint
                    )
                    VALUES (
                        'task2', '剑18 Test 4 Task 2', 'Some argue cities should expand parks.',
                        '', '[]', 'Urban green space improves mental health.', 250, 'fp:writing:linked_log'
                    );
                    """
                ).lastrowid
            )
            conn.execute(
                """
                INSERT INTO practice_logs (
                    practiced_date, skill, test_name, band_score, writing_submission_id, capture_fingerprint
                )
                VALUES ('2026-12-06', 'writing', '剑18 Test 4 Task 2', 6.5, ?, 'fp:writing:linked_log');
                """,
                (sub_linked,),
            )
            conn.commit()

        assert _invoke_cli("capture-richness", {"fingerprint": "fp:writing:t1"}, db_path)["richness"] == {
            "tier": 1,
            "detail_score": 110,
            "essay_normalized_text": "Draft essay body.",
            "has_uncached_media": False,
        }
        assert _invoke_cli("capture-richness", {"fingerprint": "fp:writing:t2"}, db_path)["richness"] == {
            "tier": 2,
            "detail_score": 285,
            "essay_normalized_text": "Public transport reduces emissions.",
            "has_uncached_media": False,
        }
        assert _invoke_cli("capture-richness", {"fingerprint": "fp:writing:t3_uncached_primary"}, db_path)["richness"] == {
            "tier": 3,
            "detail_score": 245,
            "essay_normalized_text": "Overall, the trend rose steadily.",
            "has_uncached_media": True,
        }
        assert _invoke_cli("capture-richness", {"fingerprint": "fp:writing:t3_uncached_extra"}, db_path)["richness"] == {
            "tier": 3,
            "detail_score": 300,
            "essay_normalized_text": "The island underwent major changes.",
            "has_uncached_media": True,
        }
        assert _invoke_cli("capture-richness", {"fingerprint": "fp:writing:t3_cached_all"}, db_path)["richness"] == {
            "tier": 3,
            "detail_score": 310,
            "essay_normalized_text": "Both charts show divergence.",
            "has_uncached_media": False,
        }
        assert _invoke_cli("capture-richness", {"fingerprint": "fp:writing:linked_log"}, db_path)["richness"] == {
            "tier": 2,
            "detail_score": 270,
            "essay_normalized_text": "Urban green space improves mental health.",
            "has_uncached_media": False,
        }

        # Deleting a cached chart file on disk flips has_uncached_media to True
        (db_path.parent / chart_extra).unlink()
        assert _invoke_cli("capture-richness", {"fingerprint": "fp:writing:t3_cached_all"}, db_path)["richness"][
            "has_uncached_media"
        ] is True

    def test_save_writing_capture_preserves_remote_extra_charts_for_retry_detection(self, tmp_path: Path) -> None:
        db_path = tmp_path / "writing_extra_retry.db"
        _run_init_db(db_path)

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
        saved = _invoke_cli("save-capture", payload, db_path)
        assert saved["mode"] == "writing"

        richness = _invoke_cli(
            "capture-richness", {"fingerprint": "koolearn:writing:result:88001"}, db_path
        )["richness"]
        assert richness is not None
        assert richness["tier"] == 3
        assert richness["has_uncached_media"] is True
        assert richness["essay_normalized_text"] == "Water consumption shifted dramatically between 1990 and 2020."


class TestPerPartAndDiagramMaterialBackfill:
    def test_multipart_listening_partial_materials_are_caught_by_backfill(self, tmp_path: Path) -> None:
        db_path = tmp_path / "backfill_multipart_listening.db"
        _run_init_db(db_path)

        audio_p1 = _create_attachment(db_path, "audio", "listen_p1.mp3", b"ID3\x03\x00\x00\x00\x00\x00\x01")
        audio_p2 = _create_attachment(db_path, "audio", "listen_p2.mp3", b"ID3\x03\x00\x00\x00\x00\x00\x02")

        with _open_conn(db_path) as conn:
            # 1. Part 1 complete, Part 2 completely missing from practice_materials (expected via question_items) -> NEEDS backfill
            log_missing_p2 = int(
                conn.execute(
                    """
                    INSERT INTO practice_logs (practiced_date, skill, test_name, capture_fingerprint)
                    VALUES ('2026-12-06', 'listening', 'Mock Missing Part 2 Row', 'fp:l:missing_p2');
                    """
                ).lastrowid
            )
            conn.executemany(
                "INSERT INTO question_items (log_id, q_num, part, correct_answer, is_correct) VALUES (?, ?, ?, 'A', 1);",
                [(log_missing_p2, 1, 1), (log_missing_p2, 11, 2)],
            )
            conn.execute(
                """
                INSERT INTO practice_materials (log_id, part, title, content_blocks_json, audio_local_path)
                VALUES (?, 1, 'Part 1', ?, ?);
                """,
                (log_missing_p2, _sample_blocks(2), audio_p1),
            )

            # 2. Part 1 complete (blocks + audio), Part 2 has blocks ONLY (no audio) -> NEEDS backfill (fixes ANY-part bug!)
            log_p2_no_audio = int(
                conn.execute(
                    """
                    INSERT INTO practice_logs (practiced_date, skill, test_name, capture_fingerprint)
                    VALUES ('2026-12-06', 'listening', 'Mock Part 2 Missing Audio', 'fp:l:p2_no_audio');
                    """
                ).lastrowid
            )
            conn.executemany(
                "INSERT INTO question_items (log_id, q_num, part, correct_answer, is_correct) VALUES (?, ?, ?, 'A', 1);",
                [(log_p2_no_audio, 1, 1), (log_p2_no_audio, 11, 2)],
            )
            conn.execute(
                """
                INSERT INTO practice_materials (log_id, part, title, content_blocks_json, audio_local_path)
                VALUES
                    (?, 1, 'Part 1', ?, ?),
                    (?, 2, 'Part 2', ?, '');
                """,
                (log_p2_no_audio, _sample_blocks(2), audio_p1, log_p2_no_audio, _sample_blocks(2)),
            )

            # 3. Part 1 complete (blocks + audio), Part 2 has audio on disk but EMPTY content_blocks -> NEEDS backfill
            log_p2_no_blocks = int(
                conn.execute(
                    """
                    INSERT INTO practice_logs (practiced_date, skill, test_name, capture_fingerprint)
                    VALUES ('2026-12-06', 'listening', 'Mock Part 2 Empty Blocks', 'fp:l:p2_no_blocks');
                    """
                ).lastrowid
            )
            conn.execute(
                """
                INSERT INTO practice_materials (log_id, part, title, content_blocks_json, audio_local_path)
                VALUES
                    (?, 1, 'Part 1', ?, ?),
                    (?, 2, 'Part 2', '[]', ?);
                """,
                (log_p2_no_blocks, _sample_blocks(2), audio_p1, log_p2_no_blocks, audio_p2),
            )

            # 4. Part 1 AND Part 2 BOTH complete (blocks + audio on disk) -> COMPLETE (must NOT be flagged!)
            log_complete = int(
                conn.execute(
                    """
                    INSERT INTO practice_logs (practiced_date, skill, test_name, capture_fingerprint)
                    VALUES ('2026-12-06', 'listening', 'Mock Complete Listening', 'fp:l:complete');
                    """
                ).lastrowid
            )
            conn.executemany(
                "INSERT INTO question_items (log_id, q_num, part, correct_answer, is_correct) VALUES (?, ?, ?, 'A', 1);",
                [(log_complete, 1, 1), (log_complete, 11, 2)],
            )
            conn.execute(
                """
                INSERT INTO practice_materials (log_id, part, title, content_blocks_json, audio_local_path)
                VALUES
                    (?, 1, 'Part 1', ?, ?),
                    (?, 2, 'Part 2', ?, ?);
                """,
                (log_complete, _sample_blocks(2), audio_p1, log_complete, _sample_blocks(2), audio_p2),
            )
            conn.commit()

        candidates = _invoke_cli("backfill-candidates", {"skill": "listening"}, db_path)
        assert [row["test_name"] for row in candidates["logs"]] == [
            "Mock Missing Part 2 Row",
            "Mock Part 2 Missing Audio",
            "Mock Part 2 Empty Blocks",
        ]
        assert candidates["count"] == 3

        stats = _invoke_cli("db-stats", {"skill": "listening"}, db_path)
        assert stats["backfill_count"] == 3

    def test_multipart_reading_partial_materials_and_zero_false_positives(self, tmp_path: Path) -> None:
        db_path = tmp_path / "backfill_multipart_reading.db"
        _run_init_db(db_path)

        with _open_conn(db_path) as conn:
            # 1. Passage 1 complete, Passage 2 missing from practice_materials -> NEEDS backfill
            log_missing_p2 = int(
                conn.execute(
                    """
                    INSERT INTO practice_logs (practiced_date, skill, test_name, capture_fingerprint)
                    VALUES ('2026-12-06', 'reading', 'Reading Missing P2', 'fp:r:missing_p2');
                    """
                ).lastrowid
            )
            conn.executemany(
                "INSERT INTO question_items (log_id, q_num, part, correct_answer, is_correct) VALUES (?, ?, ?, 'TRUE', 1);",
                [(log_missing_p2, 1, 1), (log_missing_p2, 14, 2)],
            )
            conn.execute(
                """
                INSERT INTO practice_materials (log_id, part, title, content_blocks_json)
                VALUES (?, 1, 'Passage 1', ?);
                """,
                (log_missing_p2, _sample_blocks(3)),
            )

            # 2. Passages 1-3 all have blocks, no audio/images -> COMPLETE (zero false positives!)
            log_complete = int(
                conn.execute(
                    """
                    INSERT INTO practice_logs (practiced_date, skill, test_name, capture_fingerprint)
                    VALUES ('2026-12-06', 'reading', 'Reading Complete 3P', 'fp:r:complete');
                    """
                ).lastrowid
            )
            conn.executemany(
                "INSERT INTO question_items (log_id, q_num, part, correct_answer, is_correct) VALUES (?, ?, ?, 'TRUE', 1);",
                [(log_complete, 1, 1), (log_complete, 14, 2), (log_complete, 27, 3)],
            )
            conn.executemany(
                "INSERT INTO practice_materials (log_id, part, title, content_blocks_json) VALUES (?, ?, ?, ?);",
                [
                    (log_complete, 1, "Passage 1", _sample_blocks(3)),
                    (log_complete, 2, "Passage 2", _sample_blocks(3)),
                    (log_complete, 3, "Passage 3", _sample_blocks(3)),
                ],
            )
            conn.commit()

        candidates = _invoke_cli("backfill-candidates", {"skill": "reading"}, db_path)
        assert [row["test_name"] for row in candidates["logs"]] == ["Reading Missing P2"]
        assert candidates["count"] == 1

        stats = _invoke_cli("db-stats", {"skill": "reading"}, db_path)
        assert stats["backfill_count"] == 1

    def test_uncached_question_group_diagrams_flagged_for_reading_and_listening(self, tmp_path: Path) -> None:
        db_path = tmp_path / "backfill_diagrams.db"
        _run_init_db(db_path)

        audio_ok = _create_attachment(db_path, "audio", "map_part2.mp3", b"ID3\x03\x00\x00\x00\x00\x00\x03")
        img_1 = _create_attachment(db_path, "images", "d1.png", b"\x89PNG\r\n\x1a\n" + b"\x66" * 16)
        img_2 = _create_attachment(db_path, "images", "d2.png", b"\x89PNG\r\n\x1a\n" + b"\x77" * 16)

        with _open_conn(db_path) as conn:
            # 1. Reading with 1 uncached diagram URL (image_local_paths absent) -> NEEDS backfill
            log_r_uncached = int(
                conn.execute(
                    """
                    INSERT INTO practice_logs (practiced_date, skill, test_name, capture_fingerprint)
                    VALUES ('2026-12-06', 'reading', 'Reading Uncached Diagram', 'fp:r:diag_uncached');
                    """
                ).lastrowid
            )
            conn.execute(
                """
                INSERT INTO practice_materials (log_id, part, title, content_blocks_json, question_groups_json)
                VALUES (?, 1, 'Passage 1', ?, ?);
                """,
                (
                    log_r_uncached,
                    _sample_blocks(2),
                    json.dumps([_sample_group(0, 1, 5, image_urls=["https://uploadimg.koolearn.com/d1.png"])]),
                ),
            )

            # 2. Reading with 2 diagram URLs, only 1 cached on disk -> NEEDS backfill
            log_r_partial = int(
                conn.execute(
                    """
                    INSERT INTO practice_logs (practiced_date, skill, test_name, capture_fingerprint)
                    VALUES ('2026-12-06', 'reading', 'Reading Partial Diagrams', 'fp:r:diag_partial');
                    """
                ).lastrowid
            )
            conn.execute(
                """
                INSERT INTO practice_materials (log_id, part, title, content_blocks_json, question_groups_json)
                VALUES (?, 1, 'Passage 1', ?, ?);
                """,
                (
                    log_r_partial,
                    _sample_blocks(2),
                    json.dumps(
                        [
                            _sample_group(
                                0,
                                1,
                                5,
                                image_urls=[
                                    "https://uploadimg.koolearn.com/d1.png",
                                    "https://uploadimg.koolearn.com/d2.png",
                                ],
                                image_local_paths=[img_1],
                            )
                        ]
                    ),
                ),
            )

            # 3. Reading with 2 diagram URLs and BOTH cached on disk -> COMPLETE
            log_r_complete = int(
                conn.execute(
                    """
                    INSERT INTO practice_logs (practiced_date, skill, test_name, capture_fingerprint)
                    VALUES ('2026-12-06', 'reading', 'Reading Cached Diagrams', 'fp:r:diag_complete');
                    """
                ).lastrowid
            )
            conn.execute(
                """
                INSERT INTO practice_materials (log_id, part, title, content_blocks_json, question_groups_json)
                VALUES (?, 1, 'Passage 1', ?, ?);
                """,
                (
                    log_r_complete,
                    _sample_blocks(2),
                    json.dumps(
                        [
                            _sample_group(
                                0,
                                1,
                                5,
                                image_urls=[
                                    "https://uploadimg.koolearn.com/d1.png",
                                    "https://uploadimg.koolearn.com/d2.png",
                                ],
                                image_local_paths=[img_1, img_2],
                            )
                        ]
                    ),
                ),
            )

            # 4. Listening with blocks + cached audio, BUT map image is missing on disk -> NEEDS backfill
            log_l_missing_map = int(
                conn.execute(
                    """
                    INSERT INTO practice_logs (practiced_date, skill, test_name, capture_fingerprint)
                    VALUES ('2026-12-06', 'listening', 'Listening Missing Map File', 'fp:l:map_missing');
                    """
                ).lastrowid
            )
            conn.execute(
                """
                INSERT INTO practice_materials (
                    log_id, part, title, content_blocks_json, question_groups_json, audio_local_path
                )
                VALUES (?, 2, 'Part 2', ?, ?, ?);
                """,
                (
                    log_l_missing_map,
                    _sample_blocks(2),
                    json.dumps(
                        [
                            _sample_group(
                                0,
                                15,
                                20,
                                image_urls=["https://uploadimg.koolearn.com/map_missing.png"],
                                image_local_paths=["attachments/images/nonexistent_map.png"],
                            )
                        ]
                    ),
                    audio_ok,
                ),
            )

            # 5. Listening with blocks + cached audio + cached map file on disk -> COMPLETE
            log_l_complete_map = int(
                conn.execute(
                    """
                    INSERT INTO practice_logs (practiced_date, skill, test_name, capture_fingerprint)
                    VALUES ('2026-12-06', 'listening', 'Listening Cached Map', 'fp:l:map_complete');
                    """
                ).lastrowid
            )
            conn.execute(
                """
                INSERT INTO practice_materials (
                    log_id, part, title, content_blocks_json, question_groups_json, audio_local_path
                )
                VALUES (?, 2, 'Part 2', ?, ?, ?);
                """,
                (
                    log_l_complete_map,
                    _sample_blocks(2),
                    json.dumps(
                        [
                            _sample_group(
                                0,
                                15,
                                20,
                                image_urls=["https://uploadimg.koolearn.com/d1.png"],
                                image_local_paths=[img_1],
                            )
                        ]
                    ),
                    audio_ok,
                ),
            )
            conn.commit()

        all_candidates = _invoke_cli("backfill-candidates", {}, db_path)
        assert [row["test_name"] for row in all_candidates["logs"]] == [
            "Reading Uncached Diagram",
            "Reading Partial Diagrams",
            "Listening Missing Map File",
        ]
        assert all_candidates["count"] == 3

        assert _invoke_cli("db-stats", {"skill": "reading"}, db_path)["backfill_count"] == 2
        assert _invoke_cli("db-stats", {"skill": "listening"}, db_path)["backfill_count"] == 1

        # Cache the second diagram for Reading Partial Diagrams -> backfill count drops to 1 for reading
        with _open_conn(db_path) as conn:
            conn.execute(
                "UPDATE practice_materials SET question_groups_json = ? WHERE log_id = ?;",
                (
                    json.dumps(
                        [
                            _sample_group(
                                0,
                                1,
                                5,
                                image_urls=[
                                    "https://uploadimg.koolearn.com/d1.png",
                                    "https://uploadimg.koolearn.com/d2.png",
                                ],
                                image_local_paths=[img_1, img_2],
                            )
                        ]
                    ),
                    log_r_partial,
                ),
            )
            conn.commit()

        assert _invoke_cli("db-stats", {"skill": "reading"}, db_path)["backfill_count"] == 1
        assert [row["test_name"] for row in _invoke_cli("backfill-candidates", {"skill": "reading"}, db_path)["logs"]] == [
            "Reading Uncached Diagram"
        ]

    def test_legacy_map_without_image_keys_triggers_backfill_and_richness_then_clears_on_cache(
        self, tmp_path: Path
    ) -> None:
        db_path = tmp_path / "backfill_legacy_map.db"
        _run_init_db(db_path)

        audio_ok = _create_attachment(db_path, "audio", "cam16_t1_p2.mp3", b"ID3\x03\x00\x00\x00\x00\x00\x04")
        cached_map = _create_attachment(db_path, "images", "stevensons_site.png", b"\x89PNG\r\n\x1a\n" + b"\x88" * 16)
        cached_diag = _create_attachment(db_path, "images", "reading_diag.png", b"\x89PNG\r\n\x1a\n" + b"\x99" * 16)

        legacy_listening_groups = [
            {
                "group_index": 0,
                "q_start": 11,
                "q_end": 14,
                "question_type": "mcq",
                "instruction": "Questions 11–14 Choose the correct letter, A, B or C.",
                "shared_stem": "",
                "options": [],
                "allow_reuse": False,
            },
            {
                "group_index": 1,
                "q_start": 15,
                "q_end": 20,
                "question_type": "map",
                "instruction": "Questions 15–20 Label the map below. Write the correct letter, A–J, next to Questions 15–20.",
                "shared_stem": "",
                "options": [],
                "allow_reuse": False,
            },
        ]
        legacy_reading_diagram_groups = [
            {
                "group_index": 0,
                "q_start": 1,
                "q_end": 5,
                "question_type": "diagram_labeling",
                "instruction": "Label the diagram below.",
                "shared_stem": "",
                "options": [],
                "allow_reuse": False,
            }
        ]
        non_visual_mentioning_map_groups = [
            {
                "group_index": 0,
                "q_start": 1,
                "q_end": 5,
                "question_type": "gap_fill",
                "instruction": "Complete the notes about the ancient map and diagram archive.",
                "shared_stem": "",
                "options": [],
                "allow_reuse": False,
            }
        ]

        with _open_conn(db_path) as conn:
            # 1. Exact legacy `剑16 Test 1 Part 2` shape: transcript + cached audio + `question_type: "map"`
            #    with ZERO `image_urls` and ZERO `image_local_paths` keys -> MUST trigger backfill & has_uncached_media!
            log_legacy_map = int(
                conn.execute(
                    """
                    INSERT INTO practice_logs (practiced_date, skill, test_name, capture_fingerprint)
                    VALUES ('2026-12-05', 'listening', '剑16 Test 1 Part 2', 'koolearn:listening:result:90002005');
                    """
                ).lastrowid
            )
            conn.executemany(
                """
                INSERT INTO question_items (log_id, q_num, part, question_type, group_index, user_answer, correct_answer, is_correct)
                VALUES (?, ?, 2, ?, ?, 'A', 'A', 1);
                """,
                [(log_legacy_map, q, "mcq", 0) for q in range(11, 15)]
                + [(log_legacy_map, q, "map", 1) for q in range(15, 21)],
            )
            conn.execute(
                """
                INSERT INTO practice_materials (
                    log_id, part, title, content_blocks_json, question_groups_json, audio_url, audio_local_path
                )
                VALUES (?, 2, 'Part 2', ?, ?, 'https://daxue-oss.koocdn.com/upload/ti/sardine/sample-set/audio.mp3', ?);
                """,
                (log_legacy_map, _sample_blocks(3), json.dumps(legacy_listening_groups), audio_ok),
            )

            # 2. Legacy Reading `diagram_labeling` with no image keys -> MUST trigger backfill & has_uncached_media!
            log_legacy_diag = int(
                conn.execute(
                    """
                    INSERT INTO practice_logs (practiced_date, skill, test_name, capture_fingerprint)
                    VALUES ('2026-12-05', 'reading', '剑16 Test 2 Passage 1', 'koolearn:reading:result:90002006');
                    """
                ).lastrowid
            )
            conn.execute(
                """
                INSERT INTO practice_materials (log_id, part, title, content_blocks_json, question_groups_json)
                VALUES (?, 1, 'Passage 1', ?, ?);
                """,
                (log_legacy_diag, _sample_blocks(3), json.dumps(legacy_reading_diagram_groups)),
            )

            # 3. Non-visual `gap_fill` whose instruction text happens to contain "map" and "diagram" -> ZERO false positive!
            log_text_only = int(
                conn.execute(
                    """
                    INSERT INTO practice_logs (practiced_date, skill, test_name, capture_fingerprint)
                    VALUES ('2026-12-05', 'reading', '剑16 Test 3 Passage 1', 'koolearn:reading:result:90002007');
                    """
                ).lastrowid
            )
            conn.execute(
                """
                INSERT INTO practice_materials (log_id, part, title, content_blocks_json, question_groups_json)
                VALUES (?, 1, 'Passage 1', ?, ?);
                """,
                (log_text_only, _sample_blocks(3), json.dumps(non_visual_mentioning_map_groups)),
            )
            conn.commit()

        all_candidates = _invoke_cli("backfill-candidates", {}, db_path)
        assert [row["test_name"] for row in all_candidates["logs"]] == [
            "剑16 Test 2 Passage 1",
            "剑16 Test 1 Part 2",
        ]
        assert all_candidates["count"] == 2
        assert _invoke_cli("db-stats", {"skill": "listening"}, db_path)["backfill_count"] == 1
        assert _invoke_cli("db-stats", {"skill": "reading"}, db_path)["backfill_count"] == 1

        assert _invoke_cli(
            "capture-richness", {"fingerprint": "koolearn:listening:result:90002005"}, db_path
        )["richness"]["has_uncached_media"] is True
        assert _invoke_cli(
            "capture-richness", {"fingerprint": "koolearn:reading:result:90002006"}, db_path
        )["richness"]["has_uncached_media"] is True
        assert _invoke_cli(
            "capture-richness", {"fingerprint": "koolearn:reading:result:90002007"}, db_path
        )["richness"]["has_uncached_media"] is False

        # Once local diagram/map files are cached on disk, both backfill and has_uncached_media clear cleanly.
        cached_listening_groups = [
            legacy_listening_groups[0],
            {
                **legacy_listening_groups[1],
                "image_urls": ["https://daxue-oss.koocdn.com/upload/ti/sardine/sample-set/plan.png"],
                "image_local_paths": [cached_map],
            },
        ]
        cached_reading_groups = [
            {
                **legacy_reading_diagram_groups[0],
                "image_local_paths": [cached_diag],
            }
        ]
        with _open_conn(db_path) as conn:
            conn.execute(
                "UPDATE practice_materials SET question_groups_json = ? WHERE log_id = ?;",
                (json.dumps(cached_listening_groups), log_legacy_map),
            )
            conn.execute(
                "UPDATE practice_materials SET question_groups_json = ? WHERE log_id = ?;",
                (json.dumps(cached_reading_groups), log_legacy_diag),
            )
            conn.commit()

        assert _invoke_cli("backfill-candidates", {}, db_path)["count"] == 0
        assert _invoke_cli("db-stats", {"skill": "listening"}, db_path)["backfill_count"] == 0
        assert _invoke_cli("db-stats", {"skill": "reading"}, db_path)["backfill_count"] == 0
        assert _invoke_cli(
            "capture-richness", {"fingerprint": "koolearn:listening:result:90002005"}, db_path
        )["richness"]["has_uncached_media"] is False
        assert _invoke_cli(
            "capture-richness", {"fingerprint": "koolearn:reading:result:90002006"}, db_path
        )["richness"]["has_uncached_media"] is False

    def test_legacy_recover_and_review_bundle_preserve_group_images_and_range_fallback(
        self, tmp_path: Path
    ) -> None:
        db_path = tmp_path / "recover_preserves_images.db"
        _run_init_db(db_path)

        cached_map = _create_attachment(db_path, "images", "plan_site.png", b"\x89PNG\r\n\x1a\n" + b"\xaa" * 16)
        cached_diag = _create_attachment(db_path, "images", "diagram_part1.png", b"\x89PNG\r\n\x1a\n" + b"\xbb" * 16)
        map_url = "https://daxue-oss.koocdn.com/upload/ti/sardine/synthetic-assets/sample-set/plan.png"
        diag_url = "https://daxue-oss.koocdn.com/upload/ti/sardine/reading_diag.png"

        with _open_conn(db_path) as conn:
            log_listen = int(
                conn.execute(
                    """
                    INSERT INTO practice_logs (practiced_date, skill, test_name, capture_fingerprint)
                    VALUES ('2026-12-07', 'listening', '剑16 Test 1 Part 2', 'fp:recover:listen_map');
                    """
                ).lastrowid
            )
            conn.executemany(
                """
                INSERT INTO question_items (
                    log_id, q_num, part, question_type, question_text, group_index, user_answer, correct_answer, is_correct
                )
                VALUES (?, ?, 2, ?, ?, ?, 'A', 'A', 1);
                """,
                [(log_listen, q, "mcq", f"{q} MCQ stem?", 0) for q in range(11, 15)]
                + [(log_listen, q, "map", f"{q} Map place", 1) for q in range(15, 21)],
            )
            conn.execute(
                """
                INSERT INTO practice_materials (log_id, part, title, content_blocks_json, question_groups_json)
                VALUES (?, 2, 'Part 2', ?, ?);
                """,
                (
                    log_listen,
                    _sample_blocks(2),
                    json.dumps(
                        [
                            _sample_group(0, 11, 14),
                            _sample_group(1, 15, 20, image_urls=[map_url], image_local_paths=[cached_map]),
                        ]
                    ),
                ),
            )

            # Reading log where stored group has group_index=0 (Q1-Q4), but items carry stale global group_index=9
            log_read = int(
                conn.execute(
                    """
                    INSERT INTO practice_logs (practiced_date, skill, test_name, capture_fingerprint)
                    VALUES ('2026-12-07', 'reading', '剑16 Test 1 Passage 1', 'fp:recover:read_diag');
                    """
                ).lastrowid
            )
            conn.executemany(
                """
                INSERT INTO question_items (
                    log_id, q_num, part, question_type, question_text, group_index, user_answer, correct_answer, is_correct
                )
                VALUES (?, ?, 1, 'diagram', ?, 9, 'wheel', 'wheel', 1);
                """,
                [(log_read, q, f"{q} Label part {q}") for q in range(1, 5)],
            )
            conn.execute(
                """
                INSERT INTO practice_materials (log_id, part, title, content_blocks_json, question_groups_json)
                VALUES (?, 1, 'Passage 1', ?, ?);
                """,
                (
                    log_read,
                    _sample_blocks(2),
                    json.dumps(
                        [
                            {
                                "group_index": 0,
                                "q_start": 1,
                                "q_end": 4,
                                "question_type": "diagram",
                                "instruction": "Label the diagram below.",
                                "shared_stem": "",
                                "options": [],
                                "allow_reuse": False,
                                "image_urls": [diag_url],
                                "image_local_paths": [cached_diag],
                            }
                        ]
                    ),
                ),
            )
            conn.commit()

        # 1. Verify CLI `legacy-recover` preserves image_urls & image_local_paths on both Listening and Reading
        rec_listen = _invoke_cli("legacy-recover", {"log_id": log_listen}, db_path)
        assert len(rec_listen["groups"]) == 2
        assert rec_listen["groups"][0].get("image_urls") is None
        assert rec_listen["groups"][0].get("image_local_paths") is None
        assert rec_listen["groups"][1]["image_urls"] == [map_url]
        assert rec_listen["groups"][1]["image_local_paths"] == [cached_map]

        rec_read = _invoke_cli("legacy-recover", {"log_id": log_read}, db_path)
        assert len(rec_read["groups"]) == 1
        assert rec_read["groups"][0]["image_urls"] == [diag_url]
        assert rec_read["groups"][0]["image_local_paths"] == [cached_diag]

        # 2. Verify Swift `DatabaseManager.fetchObjectiveLogReviewBundle` (exact Review UI read path)
        build_dir = CLI_BIN.parent
        assert (build_dir / "IELTSData.swiftmodule").exists(), f"IELTSData.swiftmodule missing in {build_dir}"
        swift_src = tmp_path / "review_bundle_images.swift"
        exe = tmp_path / "review_bundle_images"
        swift_src.write_text(
            f"""
import Foundation
import IELTSData

let db = try DatabaseManager(path: {json.dumps(str(db_path))})
let listenBundle = try db.fetchObjectiveLogReviewBundle(logId: {log_listen})
precondition(listenBundle.recoveredGroups.groups.count == 2)
let mapGroup = listenBundle.recoveredGroups.groups[1]
precondition(mapGroup.imageUrls == [{json.dumps(map_url)}], "Lost map imageUrls: \\(String(describing: mapGroup.imageUrls))")
precondition(mapGroup.imageLocalPaths == [{json.dumps(cached_map)}], "Lost map imageLocalPaths: \\(String(describing: mapGroup.imageLocalPaths))")

let readBundle = try db.fetchObjectiveLogReviewBundle(logId: {log_read})
precondition(readBundle.recoveredGroups.groups.count == 1)
let diagGroup = readBundle.recoveredGroups.groups[0]
precondition(diagGroup.imageUrls == [{json.dumps(diag_url)}], "Lost diag imageUrls: \\(String(describing: diagGroup.imageUrls))")
precondition(diagGroup.imageLocalPaths == [{json.dumps(cached_diag)}], "Lost diag imageLocalPaths: \\(String(describing: diagGroup.imageLocalPaths))")
print("OK")
""",
            encoding="utf-8",
        )
        compile_res = subprocess.run(
            ["swiftc", "-I", str(build_dir), "-L", str(build_dir), "-lIELTSData", "-lsqlite3", str(swift_src), "-o", str(exe)],
            cwd=str(REPO_ROOT),
            capture_output=True,
            text=True,
            timeout=30,
        )
        assert compile_res.returncode == 0, f"swiftc failed:\n{compile_res.stderr}"
        run_res = subprocess.run([str(exe)], cwd=str(REPO_ROOT), capture_output=True, text=True, timeout=15)
        assert run_res.returncode == 0, f"Swift review bundle check failed:\nstdout={run_res.stdout}\nstderr={run_res.stderr}"
        assert run_res.stdout.strip() == "OK"

    def test_swift_api_contract_partial_extra_chart_retry_and_inprocess_backfill_cache_invalidation(
        self, tmp_path: Path
    ) -> None:
        db_path = tmp_path / "swift_contract.db"
        _run_init_db(db_path)

        audio_p1 = _create_attachment(db_path, "audio", "p1.mp3", b"ID3\x03\x00\x00\x00\x00\x00\x01")
        audio_p2 = _create_attachment(db_path, "audio", "p2.mp3", b"ID3\x03\x00\x00\x00\x00\x00\x02")
        chart_primary = _create_attachment(db_path, "images", "primary.png", b"\x89PNG\r\n\x1a\n" + b"\x01" * 16)
        chart_extra1 = _create_attachment(db_path, "images", "extra1.png", b"\x89PNG\r\n\x1a\n" + b"\x02" * 16)
        chart_extra2 = _create_attachment(db_path, "images", "extra2.png", b"\x89PNG\r\n\x1a\n" + b"\x03" * 16)

        build_dir = CLI_BIN.parent
        assert (build_dir / "IELTSData.swiftmodule").exists(), f"IELTSData.swiftmodule missing in {build_dir}"
        swift_src = tmp_path / "contract_harness.swift"
        exe = tmp_path / "contract_harness"
        swift_src.write_text(
            f"""
import Foundation
import IELTSData

let db = try DatabaseManager(path: {json.dumps(str(db_path))})

// 1. Verify exact PersistedCaptureRichness Equatable + Sendable + default-arg initializer contract
let expectedNil: PersistedCaptureRichness? = try db.fetchPersistedCaptureRichness(forFingerprint: "missing")
precondition(expectedNil == nil, "Expected nil for missing fingerprint")
let sampleDefault = PersistedCaptureRichness(tier: 2, detailScore: 42)
precondition(sampleDefault == PersistedCaptureRichness(tier: 2, detailScore: 42, essayNormalizedText: nil, hasUncachedMedia: false))

// 2. Verify saveWritingCapture preserves uncached extra chart URL when localPaths has empty slot,
//    and retry with cached local paths clears hasUncachedMedia.
let fpWrite = "koolearn:writing:task1:partial-extra"
let partialWriting = CapturedWritingDraft(
    taskType: .task1,
    testName: "剑18 Test 2 Task 1",
    promptText: "Compare the three charts.",
    essayText: "  All three charts show clear growth.  ",
    wordCount: 185,
    durationSec: 1100,
    imageUrl: "https://uploadimg.koolearn.com/primary.png",
    imagePath: {json.dumps(chart_primary)},
    captureFingerprint: fpWrite,
    sourceUrl: "https://liuxue.koolearn.com/ielts/write/result/?id=1&test=2",
    extraImageUrls: [
        "https://uploadimg.koolearn.com/extra1.png",
        "https://uploadimg.koolearn.com/extra2.png"
    ],
    extraImagePaths: [{json.dumps(chart_extra1)}, ""]
)
_ = try db.saveWritingCapture(partialWriting)
let partialRichness = try db.fetchPersistedCaptureRichness(forFingerprint: fpWrite)
precondition(
    partialRichness == PersistedCaptureRichness(
        tier: 3,
        detailScore: 185 + 3 * 50 + 20,
        essayNormalizedText: "All three charts show clear growth.",
        hasUncachedMedia: true
    ),
    "Unexpected partial writing richness: \\(String(describing: partialRichness))"
)

var cachedWriting = partialWriting
cachedWriting.extraImagePaths = [{json.dumps(chart_extra1)}, {json.dumps(chart_extra2)}]
_ = try db.saveWritingCapture(cachedWriting)
let cachedRichness = try db.fetchPersistedCaptureRichness(forFingerprint: fpWrite)
precondition(
    cachedRichness == PersistedCaptureRichness(
        tier: 3,
        detailScore: 185 + 3 * 50 + 20,
        essayNormalizedText: "All three charts show clear growth.",
        hasUncachedMedia: false
    ),
    "Unexpected cached writing richness: \\(String(describing: cachedRichness))"
)

// 3. Verify in-process readCache invalidation on countLogsNeedingMaterialBackfill when Part 2 is backfilled.
let objDraft = CapturedObjectiveTestDraft(
    skill: .listening,
    testName: "剑18 Test 2 Full Listening",
    practicedDate: "2026-12-06",
    durationMin: 30,
    rawScore: 2,
    bandScore: nil,
    partBreakdown: ["p1": 1, "p2": 1],
    items: [
        CapturedQuestionDraft(qNum: 1, part: 1, questionType: "gap_fill", questionText: "Q1", userAnswer: "a", correctAnswer: "a", isCorrect: true),
        CapturedQuestionDraft(qNum: 11, part: 2, questionType: "gap_fill", questionText: "Q11", userAnswer: "b", correctAnswer: "b", isCorrect: true)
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
// Populate readCache.materialBackfillSummary
let beforeCount = try db.countLogsNeedingMaterialBackfill(skill: .listening)
precondition(beforeCount == 1, "Expected 1 incomplete listening log before Part 2 backfill, got \\(beforeCount)")

try db.upsertPracticeMaterials(
    logId: logId,
    materials: [
        PracticeMaterialDraft(
            part: 2,
            title: "Part 2",
            contentBlocks: [ContentBlock(id: "b2", label: "A", text: "Transcript part 2.")],
            questionGroups: [],
            audioUrl: "https://chuguo-cos.koocdn.com/p2.mp3",
            audioLocalPath: {json.dumps(audio_p2)}
        )
    ]
)
let afterCount = try db.countLogsNeedingMaterialBackfill(skill: .listening)
precondition(afterCount == 0, "Expected 0 incomplete listening logs after Part 2 backfill, got \\(afterCount)")
print("OK")
""",
            encoding="utf-8",
        )
        compile_res = subprocess.run(
            ["swiftc", "-I", str(build_dir), "-L", str(build_dir), "-lIELTSData", "-lsqlite3", str(swift_src), "-o", str(exe)],
            cwd=str(REPO_ROOT),
            capture_output=True,
            text=True,
            timeout=30,
        )
        assert compile_res.returncode == 0, f"swiftc failed:\n{compile_res.stderr}"
        run_res = subprocess.run(
            [str(exe)],
            cwd=str(REPO_ROOT),
            capture_output=True,
            text=True,
            timeout=15,
        )
        assert run_res.returncode == 0, f"Swift contract harness failed:\nstdout={run_res.stdout}\nstderr={run_res.stderr}"
        assert run_res.stdout.strip() == "OK"

    def test_writing_persisted_richness_fallback_dedups_legacy_hash_and_whitespace_variants(
        self, tmp_path: Path
    ) -> None:
        db_path = tmp_path / "writing_richness_fallback.db"
        _run_init_db(db_path)

        build_dir = REPO_ROOT / "app" / ".build" / "debug"
        swift_src = tmp_path / "writing_fallback_check.swift"
        exe = tmp_path / "writing_fallback_check"
        swift_src.write_text(
            f"""
import Foundation
import IELTSData

let db = try DatabaseManager(path: {json.dumps(str(db_path))})

let p1 = "In some countries, more and more people are becoming interested in finding out about the history of the house they live in."
let p2 = "First, local museums and family interviews provide reliable historical clues."
let p3 = "In conclusion, researching a building's background is practical and worthwhile."

let answerDraft = CapturedWritingDraft(
    taskType: .task2,
    testName: "剑16 Test 1 Task 2",
    promptText: "In some countries, people research their house history.\\n\\nWhat are the reasons?",
    essayText: "\\(p1) \\n\\n\\(p2) \\n\\n\\(p3)",
    wordCount: 44,
    durationSec: 1395,
    captureFingerprint: "koolearn:writing:hash:df2b11281f6ad500",
    sourceUrl: "https://liuxue.koolearn.com/ielts/write/answer/?id=4192"
)
let savedId = try db.saveWritingCapture(answerDraft)

// 1. Incoming /result/?id=4192 capture with NEW canonical hash and whitespace-only difference
//    MUST hit fallback persisted richness and report shouldUpgrade == false (no second popup!).
let resultSameEssay = CapturedWritingDraft(
    taskType: .task2,
    testName: "剑16 Test 1 Task 2",
    promptText: "You should spend about 40 minutes on this task. In some countries, people research their house history. What are the reasons?",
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
precondition(
    matchedPersisted?.shouldUpgrade(for: .writing(resultSameEssay), attachmentStore: db.attachmentStore) == false,
    "Whitespace-only writing difference must NOT request an upgrade popup"
)

// Flattened single-line variant of identical essay must also NOT request an upgrade popup.
let resultFlattened = CapturedWritingDraft(
    taskType: .task2,
    testName: "剑16",
    promptText: resultSameEssay.promptText,
    essayText: "\\(p1) \\(p2) \\(p3)",
    wordCount: 44,
    durationSec: 1395,
    captureFingerprint: "koolearn:writing:hash:dbc2351a023baa73",
    sourceUrl: "https://liuxue.koolearn.com/ielts/write/result/?id=4192"
)
precondition(
    matchedPersisted?.shouldUpgrade(for: .writing(resultFlattened), attachmentStore: db.attachmentStore) == false,
    "Flattened variant of identical essay must NOT request an upgrade popup"
)

// Genuine word edit MUST still report shouldUpgrade == true.
let revisedDraft = CapturedWritingDraft(
    taskType: .task2,
    testName: "剑16 Test 1 Task 2",
    promptText: answerDraft.promptText,
    essayText: "\\(p1)\\n\\n\\(p2) Archival city maps are also helpful.\\n\\n\\(p3)",
    wordCount: 50,
    durationSec: 1450,
    captureFingerprint: "koolearn:writing:hash:df2b11281f6ad500",
    sourceUrl: "https://liuxue.koolearn.com/ielts/write/answer/?id=4192"
)
precondition(
    matchedPersisted?.shouldUpgrade(for: .writing(revisedDraft), attachmentStore: db.attachmentStore) == true,
    "Genuine writing revision must still trigger upgrade"
)

// 2. Saving flattened /result/ with a different hash merges in place without duplicating.
let mergedId = try db.saveWritingCapture(resultFlattened)
precondition(mergedId == savedId, "Expected in-place merge onto savedId \\(savedId), got \\(mergedId)")

print("OK")
""",
            encoding="utf-8",
        )
        compile_res = subprocess.run(
            ["swiftc", "-I", str(build_dir), "-L", str(build_dir), "-lIELTSData", "-lsqlite3", str(swift_src), "-o", str(exe)],
            cwd=str(REPO_ROOT),
            capture_output=True,
            text=True,
            timeout=30,
        )
        assert compile_res.returncode == 0, f"swiftc failed:\n{compile_res.stderr}"
        run_res = subprocess.run(
            [str(exe)],
            cwd=str(REPO_ROOT),
            capture_output=True,
            text=True,
            timeout=15,
        )
        assert run_res.returncode == 0, f"Swift fallback harness failed:\nstdout={run_res.stdout}\nstderr={run_res.stderr}"
        assert run_res.stdout.strip() == "OK"

