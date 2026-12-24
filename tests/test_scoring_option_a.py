from __future__ import annotations

import sqlite3
from pathlib import Path
from typing import Any

import pytest

from conftest import init_db, open_conn, run_cli_json


def _open(db_path: Path) -> sqlite3.Connection:
    conn = open_conn(db_path)
    conn.execute("PRAGMA busy_timeout = 5000;")
    return conn


def _cli(subcommand: str, payload: Any, db_path: Path | None = None) -> dict[str, Any]:
    return run_cli_json(subcommand, payload=payload, db_path=db_path, timeout=15.0)


def _insert_obj(
    conn: sqlite3.Connection,
    *,
    practiced_date: str,
    skill: str,
    test_name: str,
    part_specs: list[tuple[int, int, int]],
    band_score: float | None = None,
    create_items: bool = True,
    error_type: str = "tfng_logic",
) -> int:
    raw_score = sum(c for _, c, _ in part_specs)
    log_id = int(
        conn.execute(
            "INSERT INTO practice_logs (practiced_date, skill, test_name, raw_score, band_score) VALUES (?, ?, ?, ?, ?);",
            (practiced_date, skill, test_name, raw_score, band_score),
        ).lastrowid
    )

    if create_items:
        rows = []
        q_num = 1
        for part, correct_cnt, total_cnt in part_specs:
            for idx in range(total_cnt):
                ok = 1 if idx < correct_cnt else 0
                rows.append((log_id, q_num, part, "TRUE" if ok else "FALSE", ok, "" if ok else error_type))
                q_num += 1
        conn.executemany(
            "INSERT INTO question_items (log_id, q_num, part, user_answer, correct_answer, is_correct, is_guessed, auto_error_type) "
            "VALUES (?, ?, ?, ?, 'TRUE', ?, 0, ?);",
            rows,
        )
    return log_id


class TestPartialCaptureAndPersistence:
    def test_partial_capture_persists_null_band_total_questions_and_no_zero_fill(self, tmp_path: Path) -> None:
        db_path = tmp_path / "partial_capture.db"
        init_db(db_path)
        payload = {
            "source_url": "https://liuxue.koolearn.com/ielts/read/result/?id=4218&test=90101",
            "page_title": "剑16 Test 1 Passage 2",
            "skill_hint": "reading",
            "source_fingerprint": "koolearn:reading:result:90101",
            "dom": {"title": "剑16 Test 1 Passage 2"},
            "network_cache": [
                {
                    "url": "https://liuxue.koolearn.com/api/read/report?testResultId=90101",
                    "method": "GET",
                    "status": 200,
                    "body": {
                        "code": 0,
                        "data": {
                            "paperName": "剑16 Test 1 Passage 2",
                            "skill": "reading",
                            "questions": [
                                {
                                    "q_num": i,
                                    "part": 2,
                                    "correct_answer": "TRUE",
                                    "user_answer": "TRUE" if i < 20 else "FALSE",
                                    "is_correct": i < 20,
                                }
                                for i in range(14, 27)
                            ],
                        },
                    },
                }
            ],
        }
        parsed = _cli("parse-capture", payload)
        assert parsed["mode"] == "structured"
        assert parsed["raw_score"] == 6
        assert parsed["total_questions"] == 13
        assert parsed["band_score"] is None
        assert parsed["part_breakdown"] == {"p2": 6}
        saved = _cli("save-capture", payload, db_path)
        assert saved["mode"] == "objective"
        with _open(db_path) as conn:
            row = conn.execute(
                "SELECT raw_score, band_score FROM practice_logs WHERE id = ?;",
                (saved["id"],),
            ).fetchone()
            assert row == (6, None)
            assert conn.execute("SELECT COUNT(*) FROM question_items WHERE log_id = ?;", (saved["id"],)).fetchone() == (
                13,
            )

        entry = _cli("practice-logs", {"skill": "reading"}, db_path)["logs"][0]
        assert entry["is_single_section"] is True
        assert entry["total_questions"] == 13
        assert entry["band_score"] is None
        assert entry["official_band_score"] is None
        assert entry["raw_score_summary"] == "6/13 (46%)"


class TestAutoAssemblyAndDashboardKPI:
    def test_incomplete_reading_p1_and_p2_excludes_fake_band_while_keeping_diagnostics_and_review_summary(
        self, tmp_path: Path
    ) -> None:
        db_path = tmp_path / "incomplete_p1_p2.db"
        init_db(db_path)
        with _open(db_path) as conn:
            _insert_obj(
                conn,
                practiced_date="2026-12-04",
                skill="reading",
                test_name="剑16 Test 1 Passage 1",
                part_specs=[(1, 12, 13)],
                band_score=8.5,
                error_type="paraphrase_miss",
            )
            _insert_obj(
                conn,
                practiced_date="2026-12-05",
                skill="reading",
                test_name="剑16 Test 1 Passage 2",
                part_specs=[(2, 6, 13)],
                band_score=5.0,
                error_type="tfng_logic",
            )
            conn.commit()

        snap = _cli("dashboard-snapshot", {}, db_path)
        assert snap["overall"] is None
        assert snap["skills"]["reading"] is None
        assert snap["trend_points"] == []
        diag = snap["diagnostics"]
        assert diag["weakest_skill"] == "reading"
        passages = {p["part"]: (p["correct"], p["total"]) for p in diag["reading_passages"]}
        assert passages == {1: (12, 13), 2: (6, 13), 3: (0, 0)}
        assert {e["error_type"]: e["count"] for e in diag["reading_errors"]} == {"tfng_logic": 7, "paraphrase_miss": 1}

        by_name = {r["test_name"]: r for r in _cli("practice-logs", {"skill": "reading"}, db_path)["logs"]}
        for name, summary in (("剑16 Test 1 Passage 1", "12/13 (92%)"), ("剑16 Test 1 Passage 2", "6/13 (46%)")):
            assert by_name[name]["is_single_section"] is True
            assert by_name[name]["official_band_score"] is None
            assert by_name[name]["raw_score_summary"] == summary

    def test_completed_reading_p1_p2_p3_assembles_single_official_band_dated_on_latest_part(
        self, tmp_path: Path
    ) -> None:
        db_path = tmp_path / "assembled_reading.db"
        init_db(db_path)
        with _open(db_path) as conn:
            _insert_obj(
                conn,
                practiced_date="2026-12-04",
                skill="reading",
                test_name="剑16 Test 1 Passage 1",
                part_specs=[(1, 12, 13)],
                band_score=8.5,
            )
            _insert_obj(
                conn,
                practiced_date="2026-12-05",
                skill="reading",
                test_name="剑16 Test 1 Part 2",
                part_specs=[(2, 6, 13)],
            )
            p3_id = _insert_obj(
                conn,
                practiced_date="2026-12-05",
                skill="reading",
                test_name="剑16 Test 1 Passage 3",
                part_specs=[(3, 11, 14)],
            )
            conn.commit()

        snap = _cli("dashboard-snapshot", {}, db_path)
        assert snap["skills"]["reading"] == pytest.approx(6.5, abs=1e-6) and len(snap["trend_points"]) == 1
        pt = snap["trend_points"][0]
        assert pt["log_id"] == p3_id
        assert pt["skill"] == "reading"
        assert pt["practiced_date"] == "2026-12-05"
        assert pt["band_score"] == 6.5
        assert pt["test_name"] == "剑16 Test 1"

    def test_listening_requires_all_four_parts_and_uses_official_listening_table(self, tmp_path: Path) -> None:
        db_path = tmp_path / "assembled_listening.db"
        init_db(db_path)
        with _open(db_path) as conn:
            for dt, name, p, raw, err in (
                ("2026-12-01", "C18 T2 Part 1", 1, 9, "spelling_form"),
                ("2026-12-01", "C18 Test 2 Section 2", 2, 8, "distractor_trap"),
                ("2026-12-02", "C18 Test 2 P3", 3, 8, "lost_track"),
            ):
                _insert_obj(
                    conn,
                    practiced_date=dt,
                    skill="listening",
                    test_name=name,
                    part_specs=[(p, raw, 10)],
                    error_type=err,
                )
            conn.commit()

        snap_before = _cli("dashboard-snapshot", {}, db_path)
        assert snap_before["skills"]["listening"] is None and snap_before["trend_points"] == []

        with _open(db_path) as conn:
            p4_id = _insert_obj(
                conn,
                practiced_date="2026-12-03",
                skill="listening",
                test_name="C18 Test 2 Part 4",
                part_specs=[(4, 7, 10)],
                error_type="missed_blank",
            )
            conn.commit()

        snap_after = _cli("dashboard-snapshot", {}, db_path)
        assert snap_after["skills"]["listening"] == pytest.approx(7.5, abs=1e-6)
        assert len(snap_after["trend_points"]) == 1
        pt = snap_after["trend_points"][0]
        assert pt["log_id"] == p4_id
        assert pt["practiced_date"] == "2026-12-03"
        assert pt["skill"] == "listening"
        assert pt["band_score"] == 7.5
        assert pt["test_name"] == "剑18 Test 2"

    def test_retake_uses_latest_attempt_per_part_deterministically(self, tmp_path: Path) -> None:
        db_path = tmp_path / "retake_precedence.db"
        init_db(db_path)
        with _open(db_path) as conn:
            _insert_obj(
                conn,
                practiced_date="2026-12-04",
                skill="reading",
                test_name="剑16 Test 1 Passage 1",
                part_specs=[(1, 12, 13)],
            )
            _insert_obj(
                conn,
                practiced_date="2026-12-05",
                skill="reading",
                test_name="剑16 Test 1 Passage 2",
                part_specs=[(2, 6, 13)],
            )
            _insert_obj(
                conn,
                practiced_date="2026-12-05",
                skill="reading",
                test_name="剑16 Test 1 Passage 3",
                part_specs=[(3, 11, 14)],
            )
            retake_id = _insert_obj(
                conn,
                practiced_date="2026-12-06",
                skill="reading",
                test_name="剑16 Test 1 Passage 2",
                part_specs=[(2, 10, 13)],
            )
            conn.commit()

        snap = _cli("dashboard-snapshot", {}, db_path)
        assert snap["skills"]["reading"] == pytest.approx(7.5, abs=1e-6) and len(snap["trend_points"]) == 1
        pt = snap["trend_points"][0]
        assert pt["log_id"] == retake_id
        assert pt["practiced_date"] == "2026-12-06"
        assert pt["band_score"] == 7.5

    def test_full_test_coexistence_and_precedence_avoids_double_counting(self, tmp_path: Path) -> None:
        db_path = tmp_path / "full_vs_assembled.db"
        init_db(db_path)
        with _open(db_path) as conn:
            for p, raw, tot in ((1, 12, 13), (2, 6, 13), (3, 11, 14)):
                _insert_obj(
                    conn,
                    practiced_date="2026-12-05",
                    skill="reading",
                    test_name=f"剑16 Test 1 Passage {p}",
                    part_specs=[(p, raw, tot)],
                )
            full_same_id = _insert_obj(
                conn,
                practiced_date="2026-12-05",
                skill="reading",
                test_name="剑16 Test 1",
                part_specs=[(1, 12, 13), (2, 11, 13), (3, 12, 14)],
                band_score=8.0,
            )
            for p, tot in ((1, 13), (2, 13)):
                _insert_obj(
                    conn,
                    practiced_date="2026-12-07",
                    skill="reading",
                    test_name=f"剑16 Test 2 Passage {p}",
                    part_specs=[(p, 10, tot)],
                )
            t2_p3_id = _insert_obj(
                conn,
                practiced_date="2026-12-07",
                skill="reading",
                test_name="剑16 Test 2 Passage 3",
                part_specs=[(3, 10, 14)],
            )
            manual_id = conn.execute(
                "INSERT INTO practice_logs (practiced_date, skill, test_name, band_score) "
                "VALUES ('2026-12-01', 'reading', '剑15 Test 1', 6.0);"
            ).lastrowid
            conn.commit()

        snap = _cli("dashboard-snapshot", {}, db_path)
        assert [(p["log_id"], p["practiced_date"], p["band_score"], p["test_name"]) for p in snap["trend_points"]] == [
            (manual_id, "2026-12-01", 6.0, "剑15 Test 1"),
            (full_same_id, "2026-12-05", 8.0, "剑16 Test 1"),
            (t2_p3_id, "2026-12-07", 7.0, "剑16 Test 2"),
        ]
        assert snap["skills"]["reading"] == pytest.approx(7.0, abs=1e-6)

    def test_refuses_to_assemble_unidentifiable_parent_names_or_under_38_questions(self, tmp_path: Path) -> None:
        db_path = tmp_path / "refuse_assembly.db"
        init_db(db_path)
        with _open(db_path) as conn:
            for dt, names, specs in (
                ("2026-12-01", ["剑16"] * 3, [(1, 12, 13), (2, 11, 13), (3, 12, 14)]),
                (
                    "2026-12-02",
                    ["剑16 Passage 1", "剑16 Passage 2", "剑16 Passage 3"],
                    [(1, 12, 13), (2, 11, 13), (3, 12, 14)],
                ),
                (
                    "2026-12-03",
                    ["剑17 Test 1 Passage 1", "剑17 Test 1 Passage 2", "剑17 Test 1 Passage 3"],
                    [(1, 5, 5), (2, 5, 5), (3, 5, 5)],
                ),
            ):
                for name, spec in zip(names, specs, strict=True):
                    _insert_obj(conn, practiced_date=dt, skill="reading", test_name=name, part_specs=[spec])
            conn.commit()

        snap = _cli("dashboard-snapshot", {}, db_path)
        assert snap["skills"]["reading"] is None and snap["trend_points"] == []

    def test_title_part_fallback_without_question_items_does_not_corrupt_unpracticed_parts(
        self, tmp_path: Path
    ) -> None:
        db_path = tmp_path / "fallback_no_items.db"
        init_db(db_path)
        with _open(db_path) as conn:
            _insert_obj(
                conn,
                practiced_date="2026-12-01",
                skill="reading",
                test_name="剑16 Test 3 Passage 2",
                part_specs=[(2, 10, 13)],
                create_items=False,
            )
            _insert_obj(
                conn,
                practiced_date="2026-12-02",
                skill="reading",
                test_name="剑16 Test 3 Passage 1",
                part_specs=[(1, 11, 13)],
                band_score=8.0,
                create_items=False,
            )
            conn.commit()

        snap = _cli("dashboard-snapshot", {}, db_path)
        assert snap["skills"]["reading"] is None
        assert {p["part"]: (p["correct"], p["total"]) for p in snap["diagnostics"]["reading_passages"]} == {
            1: (11, 13),
            2: (10, 13),
            3: (0, 0),
        }

        with _open(db_path) as conn:
            _insert_obj(
                conn,
                practiced_date="2026-12-03",
                skill="reading",
                test_name="剑16 Test 3 Passage 3",
                part_specs=[(3, 12, 14)],
                create_items=False,
            )
            conn.commit()
        snap_complete = _cli("dashboard-snapshot", {}, db_path)
        assert snap_complete["skills"]["reading"] == pytest.approx(7.5, abs=1e-6)
        assert len(snap_complete["trend_points"]) == 1
        assert snap_complete["trend_points"][0]["practiced_date"] == "2026-12-03"

    def test_partial_question_items_without_title_part_never_fabricates_full_band(self, tmp_path: Path) -> None:
        for fname, specs, band in (
            ("partial_13q.db", [(1, 12, 13)], 8.5),
            ("partial_15q.db", [(1, 5, 5), (2, 5, 5), (3, 5, 5)], None),
        ):
            p = tmp_path / fname
            init_db(p)
            with _open(p) as conn:
                _insert_obj(
                    conn,
                    practiced_date="2026-12-04",
                    skill="reading",
                    test_name="剑16 Test 1",
                    part_specs=specs,
                    band_score=band,
                    create_items=True,
                )
                conn.commit()
            snap = _cli("dashboard-snapshot", {}, p)
            assert snap["skills"]["reading"] is None and snap["trend_points"] == []

        db_26 = tmp_path / "partial_26q.db"
        init_db(db_26)
        with _open(db_26) as conn:
            _insert_obj(
                conn,
                practiced_date="2026-12-04",
                skill="reading",
                test_name="剑16 Test 1",
                part_specs=[(1, 12, 13), (2, 10, 13)],
                band_score=6.0,
                create_items=True,
            )
            conn.commit()
        snap_26 = _cli("dashboard-snapshot", {}, db_26)
        assert snap_26["skills"]["reading"] is None and snap_26["trend_points"] == []

        with _open(db_26) as conn:
            _insert_obj(
                conn,
                practiced_date="2026-12-05",
                skill="reading",
                test_name="剑16 Test 1 Passage 3",
                part_specs=[(3, 8, 14)],
                create_items=True,
            )
            conn.commit()
        snap_done = _cli("dashboard-snapshot", {}, db_26)
        assert snap_done["skills"]["reading"] == pytest.approx(7.0, abs=1e-6)
        assert len(snap_done["trend_points"]) == 1

    def test_compact_chinese_and_trailing_skill_label_test_names_assemble_cleanly(self, tmp_path: Path) -> None:
        db_compact = tmp_path / "compact_names.db"
        init_db(db_compact)
        with _open(db_compact) as conn:
            groups = (
                ("2026-12-01", ("C16T1P1", "C16T1P2", "C16T1P3"), (10, 10, 10)),
                ("2026-12-02", ("剑16Test1Passage1", "剑16Test1Passage2", "剑16Test1Passage3"), (12, 11, 12)),
                (
                    "2026-12-03",
                    ("剑雅16 Test 1 Passage 1", "剑雅 16 Test 01 Passage 2", "剑雅16Test1 Passage 3"),
                    (9, 9, 9),
                ),
                (
                    "2026-12-04",
                    ("剑18 Test 2 Passage 1 阅读", "剑18 Test 2 Passage 2 阅读", "剑18 Test 2 Passage 3 阅读"),
                    (11, 11, 11),
                ),
                ("2026-12-05", ("全真模考1 Passage 1", "全真模考 01 Passage 2", "全真模考1 Passage 3"), (8, 8, 7)),
            )
            for dt, names, raws in groups:
                for p, name, raw, tot in zip((1, 2, 3), names, raws, (13, 13, 14), strict=True):
                    _insert_obj(conn, practiced_date=dt, skill="reading", test_name=name, part_specs=[(p, raw, tot)])
            conn.commit()

        snap = _cli("dashboard-snapshot", {}, db_compact)
        # C16T1, 剑16Test1, and 剑雅16 Test 1 all unify to canonical cambridge:16:test:1 (latest 2026-12-03 wins).
        assert [(p["practiced_date"], p["test_name"], p["band_score"]) for p in snap["trend_points"]] == [
            ("2026-12-03", "剑16 Test 1", 6.5),
            ("2026-12-04", "剑18 Test 2", 7.5),
            ("2026-12-05", "全真模考 1", 6.0),
        ]

        db_fb = tmp_path / "trailing_skill_fallback.db"
        init_db(db_fb)
        with _open(db_fb) as conn:
            _insert_obj(
                conn,
                practiced_date="2026-12-05",
                skill="reading",
                test_name="剑16 Test 1 Passage 2 阅读",
                part_specs=[(2, 6, 13)],
                band_score=5.0,
                create_items=False,
            )
            conn.commit()
        passages = {
            p["part"]: (p["correct"], p["total"])
            for p in _cli("dashboard-snapshot", {}, db_fb)["diagnostics"]["reading_passages"]
        }
        assert passages[1][1] == 0
        assert passages[2] == (6, 13)
        assert passages[3][1] == 0

    def test_combined_question_boundary_37_refused_38_39_scaled_40_exact(self, tmp_path: Path) -> None:
        db_37 = tmp_path / "boundary_37.db"
        init_db(db_37)
        with _open(db_37) as conn:
            for p, tot in ((1, 12), (2, 12), (3, 13)):
                _insert_obj(
                    conn,
                    practiced_date="2026-12-01",
                    skill="reading",
                    test_name=f"剑17 Test 1 Passage {p}",
                    part_specs=[(p, 10, tot)],
                )
            conn.commit()
        snap_37 = _cli("dashboard-snapshot", {}, db_37)
        assert snap_37["skills"]["reading"] is None and snap_37["trend_points"] == []

        db_valid = tmp_path / "boundary_38_39_40.db"
        init_db(db_valid)
        with _open(db_valid) as conn:
            for dt, test_no, specs in (
                ("2026-12-01", 1, [(1, 10, 12), (2, 9, 13), (3, 9, 13)]),
                ("2026-12-02", 2, [(1, 10, 13), (2, 10, 13), (3, 10, 13)]),
                ("2026-12-03", 3, [(1, 12, 13), (2, 6, 13), (3, 11, 14)]),
            ):
                for p, raw, tot in specs:
                    _insert_obj(
                        conn,
                        practiced_date=dt,
                        skill="reading",
                        test_name=f"剑17 Test {test_no} Passage {p}",
                        part_specs=[(p, raw, tot)],
                    )
            conn.commit()
        snap_valid = _cli("dashboard-snapshot", {}, db_valid)
        assert [(p["practiced_date"], p["test_name"], p["band_score"]) for p in snap_valid["trend_points"]] == [
            ("2026-12-01", "剑17 Test 1", 6.5),
            ("2026-12-02", "剑17 Test 2", 7.0),
            ("2026-12-03", "剑17 Test 3", 6.5),
        ]

    def test_earlier_full_test_and_later_assembled_retake_coexist_chronologically(self, tmp_path: Path) -> None:
        db_path = tmp_path / "full_earlier_assembled_later.db"
        init_db(db_path)
        with _open(db_path) as conn:
            _insert_obj(
                conn,
                practiced_date="2026-12-01",
                skill="reading",
                test_name="剑16 Test 1",
                part_specs=[(1, 8, 13), (2, 8, 13), (3, 8, 14)],
                band_score=6.0,
            )
            _insert_obj(
                conn,
                practiced_date="2026-12-04",
                skill="reading",
                test_name="剑16 Test 1 Passage 1",
                part_specs=[(1, 11, 13)],
            )
            _insert_obj(
                conn,
                practiced_date="2026-12-05",
                skill="reading",
                test_name="剑16 Test 1 Passage 2",
                part_specs=[(2, 10, 13)],
            )
            p3_id = _insert_obj(
                conn,
                practiced_date="2026-12-05",
                skill="reading",
                test_name="剑16 Test 1 Passage 3",
                part_specs=[(3, 11, 14)],
            )
            conn.commit()

        snap = _cli("dashboard-snapshot", {}, db_path)
        # Newer full 3-passage assembled retake supersedes older full mock for cambridge:16:test:1 (no double-counting).
        assert [(p["log_id"], p["practiced_date"], p["band_score"], p["test_name"]) for p in snap["trend_points"]] == [
            (p3_id, "2026-12-05", 7.0, "剑16 Test 1"),
        ]
        assert snap["skills"]["reading"] == pytest.approx(7.0, abs=1e-6)


class TestDynamicTrendYAxisScale:
    @pytest.mark.parametrize("scores", [[], [6.0, 6.5, 7.0]])
    def test_default_base_range_for_empty_and_midband_scores(self, scores: list[float]) -> None:
        res = _cli("trend-y-axis", {"scores": scores})
        assert res["ticks"] == [5.5, 6.0, 6.5, 7.0, 7.5]
        assert res["lower"] == pytest.approx(5.35, abs=1e-6) and res["upper"] == pytest.approx(7.65, abs=1e-6)

    def test_expands_ticks_and_domain_to_enclose_extreme_and_fractional_scores(self) -> None:
        wide = _cli("trend-y-axis", {"scores": [5.0, 8.5]})
        assert wide["ticks"] == [5.0, 5.5, 6.0, 6.5, 7.0, 7.5, 8.0, 8.5]
        assert wide["lower"] == pytest.approx(4.85, abs=1e-6)
        assert wide["upper"] == pytest.approx(8.65, abs=1e-6)

        frac = _cli("trend-y-axis", {"scores": [5.25, 7.75]})
        assert frac["ticks"] == [5.0, 5.5, 6.0, 6.5, 7.0, 7.5, 8.0]
        assert frac["lower"] <= 5.0 <= 5.25 and 7.75 <= 8.0 <= frac["upper"]

        clamped = _cli("trend-y-axis", {"scores": [0.0, 9.0]})
        assert clamped["ticks"][0] == 0.0
        assert clamped["ticks"][-1] == 9.0
        assert len(clamped["ticks"]) == 19
        assert clamped["lower"] == pytest.approx(0.0, abs=1e-6)
        assert clamped["upper"] == pytest.approx(9.0, abs=1e-6)


def _insert_speaking(
    conn: sqlite3.Connection,
    *,
    practiced_date: str,
    topic_title: str,
    part_scope: str,
    band: float,
    criteria: tuple[float, float, float, float] = (5.0, 5.0, 5.0, 5.0),
) -> int:
    fc, lr, gra, p = criteria
    return int(
        conn.execute(
            "INSERT INTO speaking_sessions (practiced_date, topic_title, part_scope, status, band_overall, "
            "fc_score, lr_score, gra_score, p_score) VALUES (?, ?, ?, 'graded', ?, ?, ?, ?, ?);",
            (practiced_date, topic_title, part_scope, band, fc, lr, gra, p),
        ).lastrowid
    )


def _insert_writing(
    conn: sqlite3.Connection,
    *,
    practiced_date: str,
    task_type: str,
    test_name: str,
    band: float,
) -> int:
    return int(
        conn.execute(
            "INSERT INTO writing_submissions (practiced_date, task_type, test_name, prompt_text, essay_text, word_count, "
            "status, band_overall, tr_score, cc_score, lr_score, gra_score) "
            "VALUES (?, ?, ?, 'Prompt', 'Essay body.', 200, 'graded', ?, ?, ?, ?, ?);",
            (practiced_date, task_type, test_name, band, band, band, band, band),
        ).lastrowid
    )


class TestSubjectivePerTestUnitAssembly:
    def test_speaking_three_parts_same_day_assemble_into_single_test_and_weight_one_criteria(
        self, tmp_path: Path
    ) -> None:
        db_path = tmp_path / "speaking_test_unit.db"
        init_db(db_path)
        with _open(db_path) as conn:
            legacy_sid = _insert_speaking(
                conn,
                practiced_date="2026-12-05",
                topic_title="Legacy Voice Mock",
                part_scope="full",
                band=7.0,
                criteria=(7.0, 7.0, 7.0, 7.0),
            )
            _insert_speaking(
                conn,
                practiced_date="2026-12-08",
                topic_title="剑16 Test 1 Part 1 一起工作/学习的人",
                part_scope="part1",
                band=5.0,
                criteria=(5.0, 5.0, 5.0, 5.5),
            )
            _insert_speaking(
                conn,
                practiced_date="2026-12-08",
                topic_title="剑16 Test 1 Part 2",
                part_scope="part2",
                band=5.0,
                criteria=(4.5, 5.0, 4.5, 5.0),
            )
            p3_sid = _insert_speaking(
                conn,
                practiced_date="2026-12-08",
                topic_title="剑16 Test 1 Part 3",
                part_scope="part3",
                band=5.0,
                criteria=(4.5, 5.0, 4.5, 5.0),
            )
            conn.commit()

        snap = _cli("dashboard-snapshot", {}, db_path)
        assert snap["skills"]["speaking"] == pytest.approx(6.0, abs=1e-6)
        assert [(p["log_id"], p["practiced_date"], p["band_score"], p["test_name"]) for p in snap["trend_points"]] == [
            (legacy_sid, "2026-12-05", 7.0, "Legacy Voice Mock"),
            (p3_sid, "2026-12-08", 5.0, "剑16 Test 1"),
        ]
        diag = snap["diagnostics"]
        assert [
            (r["id"], r["practiced_date"], r["band_overall"], r["topic_title"]) for r in diag["recent_speaking"]
        ] == [
            (legacy_sid, "2026-12-05", 7.0, "Legacy Voice Mock"),
            (p3_sid, "2026-12-08", 5.0, "剑16 Test 1"),
        ]
        sc = diag["speaking_criteria"]
        assert sc["session_count"] == 2
        assert sc["fc"] == pytest.approx(((5.0 + 4.5 + 4.5) / 3.0 + 7.0) / 2.0, abs=1e-6)
        assert sc["lr"] == pytest.approx((5.0 + 7.0) / 2.0, abs=1e-6)
        assert sc["gra"] == pytest.approx(((5.0 + 4.5 + 4.5) / 3.0 + 7.0) / 2.0, abs=1e-6)
        assert sc["p"] == pytest.approx(((5.5 + 5.0 + 5.0) / 3.0 + 7.0) / 2.0, abs=1e-6)

    def test_speaking_partial_part1_alone_excluded_from_official_and_recent_speaking(self, tmp_path: Path) -> None:
        db_path = tmp_path / "speaking_partial_only.db"
        init_db(db_path)
        with _open(db_path) as conn:
            _insert_speaking(
                conn,
                practiced_date="2026-12-08",
                topic_title="剑16 Test 2 Part 1",
                part_scope="part1",
                band=6.5,
                criteria=(6.5, 6.0, 6.5, 6.0),
            )
            conn.commit()

        snap = _cli("dashboard-snapshot", {}, db_path)
        assert snap["skills"]["speaking"] is None
        assert snap["trend_points"] == []
        assert snap["diagnostics"]["recent_speaking"] == []
        sc = snap["diagnostics"]["speaking_criteria"]
        assert sc["session_count"] == 1
        assert sc["fc"] == pytest.approx(6.5, abs=1e-6)

        with _open(db_path) as conn:
            _insert_speaking(
                conn,
                practiced_date="2026-12-09",
                topic_title="剑16 Test 3",
                part_scope="part1",
                band=6.0,
                criteria=(6.0, 6.0, 6.0, 6.0),
            )
            conn.commit()
        snap_linked = _cli("dashboard-snapshot", {}, db_path)
        assert snap_linked["skills"]["speaking"] is None
        assert snap_linked["trend_points"] == []
        assert snap_linked["diagnostics"]["recent_speaking"] == []
        assert snap_linked["diagnostics"]["speaking_criteria"]["session_count"] == 2

    def test_speaking_part1_plus_part23_slot_weighting_and_retake_deduplication(self, tmp_path: Path) -> None:
        db_path = tmp_path / "speaking_part23_retake.db"
        init_db(db_path)
        with _open(db_path) as conn:
            _insert_speaking(
                conn,
                practiced_date="2026-12-07",
                topic_title="剑16 Test 1 Part 1",
                part_scope="part1",
                band=5.0,
                criteria=(5.0, 5.0, 5.0, 5.0),
            )
            p23_sid = _insert_speaking(
                conn,
                practiced_date="2026-12-08",
                topic_title="剑16 Test 1 Part 2 & 3",
                part_scope="part2_3",
                band=6.0,
                criteria=(6.5, 6.0, 6.0, 6.0),
            )
            conn.commit()

        snap1 = _cli("dashboard-snapshot", {}, db_path)
        assert snap1["skills"]["speaking"] == pytest.approx(5.5, abs=1e-6)
        assert [(p["log_id"], p["practiced_date"], p["band_score"], p["test_name"]) for p in snap1["trend_points"]] == [
            (p23_sid, "2026-12-08", 5.5, "剑16 Test 1"),
        ]
        assert [
            (r["id"], r["practiced_date"], r["band_overall"], r["topic_title"])
            for r in snap1["diagnostics"]["recent_speaking"]
        ] == [
            (p23_sid, "2026-12-08", 5.5, "剑16 Test 1"),
        ]
        assert snap1["diagnostics"]["speaking_criteria"]["session_count"] == 1
        assert snap1["diagnostics"]["speaking_criteria"]["fc"] == pytest.approx((5.0 + 6.5 + 6.5) / 3.0, abs=1e-6)

        with _open(db_path) as conn:
            retake_sid = _insert_speaking(
                conn,
                practiced_date="2026-12-09",
                topic_title="剑16 Test 1 Part 2",
                part_scope="part2",
                band=6.5,
                criteria=(7.0, 6.5, 6.5, 6.5),
            )
            conn.commit()

        snap2 = _cli("dashboard-snapshot", {}, db_path)
        assert snap2["skills"]["speaking"] == pytest.approx(6.0, abs=1e-6)
        assert [(p["log_id"], p["practiced_date"], p["band_score"], p["test_name"]) for p in snap2["trend_points"]] == [
            (retake_sid, "2026-12-09", 6.0, "剑16 Test 1"),
        ]
        assert [
            (r["id"], r["practiced_date"], r["band_overall"], r["topic_title"])
            for r in snap2["diagnostics"]["recent_speaking"]
        ] == [
            (retake_sid, "2026-12-09", 6.0, "剑16 Test 1"),
        ]
        assert snap2["diagnostics"]["speaking_criteria"]["session_count"] == 1
        assert snap2["diagnostics"]["speaking_criteria"]["fc"] == pytest.approx((5.0 + 7.0 + 6.5) / 3.0, abs=1e-6)

    def test_speaking_full_session_precedence_and_chronological_coexistence(self, tmp_path: Path) -> None:
        db_path = tmp_path / "speaking_full_vs_partial.db"
        init_db(db_path)
        with _open(db_path) as conn:
            for part in ("part1", "part2", "part3"):
                _insert_speaking(
                    conn,
                    practiced_date="2026-12-08",
                    topic_title=f"剑16 Test 1 Part {part[-1]}",
                    part_scope=part,
                    band=5.0,
                    criteria=(5.0, 5.0, 5.0, 5.0),
                )
            full_t1_sid = _insert_speaking(
                conn,
                practiced_date="2026-12-08",
                topic_title="剑16 Test 1",
                part_scope="full",
                band=7.0,
                criteria=(7.0, 7.0, 7.0, 7.0),
            )
            _insert_speaking(
                conn,
                practiced_date="2026-12-01",
                topic_title="剑16 Test 2",
                part_scope="full",
                band=6.0,
                criteria=(6.0, 6.0, 6.0, 6.0),
            )
            for part in ("part1", "part2"):
                _insert_speaking(
                    conn,
                    practiced_date="2026-12-09",
                    topic_title=f"剑16 Test 2 Part {part[-1]}",
                    part_scope=part,
                    band=7.5,
                    criteria=(7.5, 7.5, 7.5, 7.5),
                )
            t2_p3_sid = _insert_speaking(
                conn,
                practiced_date="2026-12-09",
                topic_title="剑16 Test 2 Part 3",
                part_scope="part3",
                band=7.5,
                criteria=(7.5, 7.5, 7.5, 7.5),
            )
            conn.commit()

        snap = _cli("dashboard-snapshot", {}, db_path)
        # Strictly 1 official band record per canonical test (newer assembled Test 2 supersedes older full Test 2).
        assert [(p["log_id"], p["practiced_date"], p["band_score"], p["test_name"]) for p in snap["trend_points"]] == [
            (full_t1_sid, "2026-12-08", 7.0, "剑16 Test 1"),
            (t2_p3_sid, "2026-12-09", 7.5, "剑16 Test 2"),
        ]
        assert [(r["id"], r["practiced_date"], r["band_overall"]) for r in snap["diagnostics"]["recent_speaking"]] == [
            (full_t1_sid, "2026-12-08", 7.0),
            (t2_p3_sid, "2026-12-09", 7.5),
        ]
        assert snap["diagnostics"]["speaking_criteria"]["session_count"] == 2
        assert snap["diagnostics"]["speaking_criteria"]["fc"] == pytest.approx((7.0 + 7.5) / 2.0, abs=1e-6)

    def test_writing_task1_and_task2_assemble_with_official_weighting_and_single_task_excluded(
        self, tmp_path: Path
    ) -> None:
        db_path = tmp_path / "writing_test_unit.db"
        init_db(db_path)
        with _open(db_path) as conn:
            _insert_writing(
                conn, practiced_date="2026-12-05", task_type="task1", test_name="剑16 Test 1 Task 1", band=5.0
            )
            conn.commit()

        snap_partial = _cli("dashboard-snapshot", {}, db_path)
        assert snap_partial["skills"]["writing"] is None
        assert snap_partial["trend_points"] == []

        with _open(db_path) as conn:
            t2_id = _insert_writing(
                conn, practiced_date="2026-12-07", task_type="task2", test_name="剑16 Test 1 Task 2", band=6.5
            )
            conn.commit()

        snap_complete = _cli("dashboard-snapshot", {}, db_path)
        assert snap_complete["skills"]["writing"] == pytest.approx(6.0, abs=1e-6)
        assert [
            (p["log_id"], p["practiced_date"], p["band_score"], p["test_name"]) for p in snap_complete["trend_points"]
        ] == [
            (t2_id, "2026-12-07", 6.0, "剑16 Test 1"),
        ]

        with _open(db_path) as conn:
            retake_t1_id = _insert_writing(
                conn, practiced_date="2026-12-08", task_type="task1", test_name="剑16 Test 1 Task 1", band=6.5
            )
            _insert_writing(conn, practiced_date="2026-12-08", task_type="task1", test_name="剑16 Test 2", band=5.5)
            conn.commit()

        snap_retake = _cli("dashboard-snapshot", {}, db_path)
        assert snap_retake["skills"]["writing"] == pytest.approx(6.5, abs=1e-6)
        assert [
            (p["log_id"], p["practiced_date"], p["band_score"], p["test_name"]) for p in snap_retake["trend_points"]
        ] == [
            (retake_t1_id, "2026-12-08", 6.5, "剑16 Test 1"),
        ]

    def test_standalone_unnumbered_writing_and_speaking_count_directly(self, tmp_path: Path) -> None:
        db_path = tmp_path / "subjective_standalone.db"
        init_db(db_path)
        with _open(db_path) as conn:
            w1_id = _insert_writing(
                conn, practiced_date="2026-12-05", task_type="task1", test_name="剑16 Task 1", band=6.0
            )
            w2_id = _insert_writing(
                conn, practiced_date="2026-12-06", task_type="task2", test_name="独立大作文", band=7.0
            )
            # Partial seasonal Part 1 speaking is gated out of full official band; only full standalone mock counts directly.
            _insert_speaking(
                conn,
                practiced_date="2026-12-07",
                topic_title="Work and Study",
                part_scope="part1",
                band=6.5,
                criteria=(6.5, 6.5, 6.5, 6.5),
            )
            full_s_sid = _insert_speaking(
                conn,
                practiced_date="2026-12-08",
                topic_title="Standalone Full Mock",
                part_scope="full",
                band=7.0,
                criteria=(7.0, 7.0, 7.0, 7.0),
            )
            conn.commit()

        snap = _cli("dashboard-snapshot", {}, db_path)
        assert snap["skills"]["writing"] == pytest.approx(6.5, abs=1e-6)
        assert snap["skills"]["speaking"] == pytest.approx(7.0, abs=1e-6)
        assert [(p["log_id"], p["skill"], p["band_score"], p["test_name"]) for p in snap["trend_points"]] == [
            (w1_id, "writing", 6.0, "剑16 Task 1"),
            (w2_id, "writing", 7.0, "独立大作文"),
            (full_s_sid, "speaking", 7.0, "Standalone Full Mock"),
        ]
        assert [(r["id"], r["band_overall"], r["topic_title"]) for r in snap["diagnostics"]["recent_speaking"]] == [
            (full_s_sid, 7.0, "Standalone Full Mock"),
        ]


def _seed_canonical_four_skill_test(
    conn: sqlite3.Connection,
    *,
    test_title: str,
    bands: tuple[float, float, float, float],
    dates: str | tuple[str, str, str, str],
) -> None:
    l_band, r_band, w_band, s_band = bands
    l_dt, r_dt, w_dt, s_dt = (dates, dates, dates, dates) if isinstance(dates, str) else dates
    conn.execute(
        "INSERT INTO practice_logs (practiced_date, skill, test_name, band_score) VALUES (?, 'listening', ?, ?);",
        (l_dt, test_title, l_band),
    )
    conn.execute(
        "INSERT INTO practice_logs (practiced_date, skill, test_name, band_score) VALUES (?, 'reading', ?, ?);",
        (r_dt, test_title, r_band),
    )
    _insert_writing(conn, practiced_date=w_dt, task_type="task1", test_name=f"{test_title} Task 1", band=w_band)
    _insert_writing(conn, practiced_date=w_dt, task_type="task2", test_name=f"{test_title} Task 2", band=w_band)
    _insert_speaking(
        conn,
        practiced_date=s_dt,
        topic_title=test_title,
        part_scope="full",
        band=s_band,
        criteria=(s_band, s_band, s_band, s_band),
    )


class TestDashboardSameTestPairingAndUniformRounding:
    def test_mismatched_four_skills_across_different_tests_keep_overall_null(self, tmp_path: Path) -> None:
        db_path = tmp_path / "mismatched_four_skills.db"
        init_db(db_path)
        with _open(db_path) as conn:
            # Each skill has a complete official record, but on 4 different canonical tests -> 0 complete 4-skill sets.
            conn.execute(
                "INSERT INTO practice_logs (practiced_date, skill, test_name, band_score) VALUES ('2026-12-01', 'listening', '剑16 Test 1', 6.5);"
            )
            conn.execute(
                "INSERT INTO practice_logs (practiced_date, skill, test_name, band_score) VALUES ('2026-12-02', 'reading', '剑16 Test 2', 7.0);"
            )
            _insert_writing(
                conn, practiced_date="2026-12-03", task_type="task1", test_name="剑16 Test 3 Task 1", band=6.0
            )
            _insert_writing(
                conn, practiced_date="2026-12-03", task_type="task2", test_name="剑16 Test 3 Task 2", band=6.0
            )
            _insert_speaking(
                conn,
                practiced_date="2026-12-04",
                topic_title="剑16 Test 4",
                part_scope="full",
                band=6.5,
                criteria=(6.5, 6.5, 6.5, 6.5),
            )
            conn.commit()

        snap = _cli("dashboard-snapshot", {}, db_path)
        assert snap["overall"] is None
        assert snap["skills"] == {"listening": 6.5, "reading": 7.0, "writing": 6.0, "speaking": 6.5}

    def test_assembled_four_skills_pair_same_test_while_incomplete_second_test_updates_only_reading(
        self, tmp_path: Path
    ) -> None:
        db_path = tmp_path / "assembled_same_test_and_incomplete_t2.db"
        init_db(db_path)
        with _open(db_path) as conn:
            # 剑16 Test 1 assembled across all 4 skills (empty canonical_test_key column -> resolved by ObjectiveSetAssembler):
            # Listening: 4+4+3+3 = 14/40 -> 4.5
            for p, raw in ((1, 4), (2, 4), (3, 3), (4, 3)):
                _insert_obj(
                    conn,
                    practiced_date="2026-12-05",
                    skill="listening",
                    test_name=f"剑16 Test 1 Part {p}",
                    part_specs=[(p, raw, 10)],
                )
            # Reading: 12+6+11 = 29/40 -> 6.5
            for p, raw, tot in ((1, 12, 13), (2, 6, 13), (3, 11, 14)):
                _insert_obj(
                    conn,
                    practiced_date="2026-12-05",
                    skill="reading",
                    test_name=f"剑16 Test 1 Passage {p}",
                    part_specs=[(p, raw, tot)],
                )
            # Writing: Task 1 (5.0) + Task 2 (5.0) -> 5.0
            _insert_writing(
                conn, practiced_date="2026-12-06", task_type="task1", test_name="剑16 Test 1 Task 1", band=5.0
            )
            _insert_writing(
                conn, practiced_date="2026-12-07", task_type="task2", test_name="剑16 Test 1 Task 2", band=5.0
            )
            # Speaking: Part 1 + Part 2 + Part 3 (5.0 each) -> 5.0
            for p in (1, 2, 3):
                _insert_speaking(
                    conn,
                    practiced_date="2026-12-08",
                    topic_title=f"剑16 Test 1 Part {p}",
                    part_scope=f"part{p}",
                    band=5.0,
                    criteria=(5.0, 5.0, 5.0, 5.0),
                )
            # 剑16 Test 2: Reading completed (9+12+11 = 32/40 -> 7.0), Listening only Part 1 (incomplete), no W/S
            for p, raw, tot in ((1, 9, 13), (2, 12, 13), (3, 11, 14)):
                _insert_obj(
                    conn,
                    practiced_date="2026-12-09",
                    skill="reading",
                    test_name=f"剑16 Test 2 Passage {p}",
                    part_specs=[(p, raw, tot)],
                )
            _insert_obj(
                conn,
                practiced_date="2026-12-09",
                skill="listening",
                test_name="剑16 Test 2 Part 1",
                part_specs=[(1, 8, 10)],
            )
            conn.commit()

        snap = _cli("dashboard-snapshot", {}, db_path)
        # Overall comes strictly from 剑16 Test 1: (4.5 + 6.5 + 5.0 + 5.0) / 4 = 5.25 -> 5.5
        assert snap["overall"] == pytest.approx(5.5, abs=1e-6)
        # Reading recent-3 avg: (6.5 + 7.0) / 2 = 6.75 -> 7.0 (uniform 0.5 rounding)
        assert snap["skills"] == {
            "listening": pytest.approx(4.5, abs=1e-6),
            "reading": pytest.approx(7.0, abs=1e-6),
            "writing": pytest.approx(5.0, abs=1e-6),
            "speaking": pytest.approx(5.0, abs=1e-6),
        }

    def test_db_snapshot_per_test_overall_average_diverges_from_skill_averages(self, tmp_path: Path) -> None:
        db_path = tmp_path / "divergence_db.db"
        init_db(db_path)
        with _open(db_path) as conn:
            # T1: (6.5+6.5+6.0+6.0)/4 = 6.25 -> 6.5
            # T2: (6.0+6.0+6.5+6.5)/4 = 6.25 -> 6.5
            # T3: (6.0+6.0+6.0+6.0)/4 = 6.00 -> 6.0
            # Every skill has avg 6.1667 -> 6.0, whereas avg of per-test overalls is (6.5+6.5+6.0)/3 = 6.3333 -> 6.5.
            _seed_canonical_four_skill_test(
                conn, test_title="剑16 Test 1", bands=(6.5, 6.5, 6.0, 6.0), dates="2026-12-01"
            )
            _seed_canonical_four_skill_test(
                conn, test_title="剑16 Test 2", bands=(6.0, 6.0, 6.5, 6.5), dates="2026-12-02"
            )
            _seed_canonical_four_skill_test(
                conn, test_title="剑16 Test 3", bands=(6.0, 6.0, 6.0, 6.0), dates="2026-12-03"
            )
            conn.commit()

        snap = _cli("dashboard-snapshot", {}, db_path)
        assert snap["skills"] == {"listening": 6.0, "reading": 6.0, "writing": 6.0, "speaking": 6.0}
        assert snap["overall"] == pytest.approx(6.5, abs=1e-6)

    def test_latest_three_complete_sets_window_and_completion_date_promotion_on_retake(self, tmp_path: Path) -> None:
        db_path = tmp_path / "latest_three_sets_retake.db"
        init_db(db_path)
        with _open(db_path) as conn:
            # 4 complete sets: T1 (12-01, 5.0), T2 (12-02, 6.0), T3 (12-03, 6.5), T4 (12-04, 7.0)
            _seed_canonical_four_skill_test(
                conn, test_title="剑17 Test 1", bands=(5.0, 5.0, 5.0, 5.0), dates="2026-12-01"
            )
            _seed_canonical_four_skill_test(
                conn, test_title="剑17 Test 2", bands=(6.0, 6.0, 6.0, 6.0), dates="2026-12-02"
            )
            _seed_canonical_four_skill_test(
                conn, test_title="剑17 Test 3", bands=(6.5, 6.5, 6.5, 6.5), dates="2026-12-03"
            )
            _seed_canonical_four_skill_test(
                conn, test_title="剑17 Test 4", bands=(7.0, 7.0, 7.0, 7.0), dates="2026-12-04"
            )
            conn.commit()

        snap_before = _cli("dashboard-snapshot", {}, db_path)
        # Oldest T1 (5.0) dropped -> latest 3 are [6.0, 6.5, 7.0] -> avg 6.5 -> 6.5
        assert snap_before["overall"] == pytest.approx(6.5, abs=1e-6)
        assert snap_before["skills"] == {"listening": 6.5, "reading": 6.5, "writing": 6.5, "speaking": 6.5}

        # Retake 剑17 Test 1 Speaking on 2026-12-10 with band 9.0 -> T1 completionDate jumps to 2026-12-10
        # (T1 overall = (5.0+5.0+5.0+9.0)/4 = 6.0). Now latest 3 complete sets are T3(6.5), T4(7.0), T1(6.0);
        # T2(6.0) drops out; avg = (6.5+7.0+6.0)/3 = 6.5.
        # Add an even higher retake on Listening+Reading+Writing for T1 on 2026-12-10 to make the shift unambiguous:
        with _open(db_path) as conn:
            conn.execute(
                "INSERT INTO speaking_sessions (practiced_date, topic_title, part_scope, status, band_overall, fc_score, lr_score, gra_score, p_score) "
                "VALUES ('2026-12-10', '剑17 Test 1', 'full', 'graded', 9.0, 9.0, 9.0, 9.0, 9.0);"
            )
            conn.execute(
                "INSERT INTO practice_logs (practiced_date, skill, test_name, band_score) "
                "VALUES ('2026-12-10', 'listening', '剑17 Test 1', 9.0);"
            )
            conn.execute(
                "INSERT INTO practice_logs (practiced_date, skill, test_name, band_score) "
                "VALUES ('2026-12-10', 'reading', '剑17 Test 1', 9.0);"
            )
            _insert_writing(
                conn, practiced_date="2026-12-10", task_type="task1", test_name="剑17 Test 1 Task 1", band=9.0
            )
            _insert_writing(
                conn, practiced_date="2026-12-10", task_type="task2", test_name="剑17 Test 1 Task 2", band=9.0
            )
            conn.commit()

        snap_after = _cli("dashboard-snapshot", {}, db_path)
        # Latest 3 sets: T3 (6.5), T4 (7.0), T1 (9.0) -> avg 22.5/3 = 7.5!
        assert snap_after["overall"] == pytest.approx(7.5, abs=1e-6)
        assert snap_after["skills"] == {"listening": 7.5, "reading": 7.5, "writing": 7.5, "speaking": 7.5}

    def test_standalone_partial_and_archived_records_never_form_complete_four_skill_set(self, tmp_path: Path) -> None:
        db_path = tmp_path / "standalone_and_archived.db"
        init_db(db_path)
        with _open(db_path) as conn:
            # 1. Standalone unkeyed/seasonal full records across all 4 skills -> skills show bands, overall stays None.
            conn.execute(
                "INSERT INTO practice_logs (practiced_date, skill, test_name, band_score) VALUES ('2026-12-01', 'listening', '全真听力模考', 6.5);"
            )
            conn.execute(
                "INSERT INTO practice_logs (practiced_date, skill, test_name, band_score) VALUES ('2026-12-02', 'reading', '独立阅读模考', 7.0);"
            )
            _insert_writing(conn, practiced_date="2026-12-03", task_type="task2", test_name="独立大作文", band=6.5)
            _insert_speaking(
                conn,
                practiced_date="2026-12-04",
                topic_title="Standalone Full Mock",
                part_scope="full",
                band=6.0,
                criteria=(6.0, 6.0, 6.0, 6.0),
            )
            # 2. Archived speaking record for 剑18 Test 1 must NOT pair with active L/R/W of 剑18 Test 1.
            conn.execute(
                "INSERT INTO practice_logs (practiced_date, skill, test_name, band_score) VALUES ('2026-12-05', 'listening', '剑18 Test 1', 7.0);"
            )
            conn.execute(
                "INSERT INTO practice_logs (practiced_date, skill, test_name, band_score) VALUES ('2026-12-05', 'reading', '剑18 Test 1', 7.5);"
            )
            _insert_writing(
                conn, practiced_date="2026-12-05", task_type="task1", test_name="剑18 Test 1 Task 1", band=7.0
            )
            _insert_writing(
                conn, practiced_date="2026-12-05", task_type="task2", test_name="剑18 Test 1 Task 2", band=7.0
            )
            conn.execute(
                "INSERT INTO speaking_sessions (practiced_date, topic_title, part_scope, status, band_overall, "
                "fc_score, lr_score, gra_score, p_score, canonical_test_key, canonical_unit_key, attempt_status) "
                "VALUES ('2026-12-05', '剑18 Test 1', 'full', 'graded', 7.5, 7.5, 7.5, 7.5, 7.5, 'cambridge:18:test:1', 'mock', 'archived');"
            )
            # 3. Partial speaking (Part 1 only) for 剑18 Test 1 must NOT complete Speaking either.
            _insert_speaking(
                conn,
                practiced_date="2026-12-06",
                topic_title="剑18 Test 1 Part 1",
                part_scope="part1",
                band=7.5,
                criteria=(7.5, 7.5, 7.5, 7.5),
            )
            conn.commit()

        snap = _cli("dashboard-snapshot", {}, db_path)
        assert snap["overall"] is None
        # L: [6.5, 7.0] -> 6.75 -> 7.0; R: [7.0, 7.5] -> 7.25 -> 7.5; W: [6.5, 7.0] -> 6.75 -> 7.0; S: [6.0] -> 6.0
        assert snap["skills"] == {
            "listening": pytest.approx(7.0, abs=1e-6),
            "reading": pytest.approx(7.5, abs=1e-6),
            "writing": pytest.approx(7.0, abs=1e-6),
            "speaking": pytest.approx(6.0, abs=1e-6),
        }

    def test_custom_and_mock_series_pair_within_same_key_only(self, tmp_path: Path) -> None:
        db_path = tmp_path / "custom_and_mock_series.db"
        init_db(db_path)
        with _open(db_path) as conn:
            # custom:真经:test:1 complete across all 4 skills: (6.0+7.0+6.5+6.5)/4 = 6.5
            _seed_canonical_four_skill_test(
                conn, test_title="真经 Test 1", bands=(6.0, 7.0, 6.5, 6.5), dates="2026-12-01"
            )
            # cambridge:16:mock:1 has only L/R, while cambridge:16:test:1 has only W/S -> must NOT cross-pair!
            conn.execute(
                "INSERT INTO practice_logs (practiced_date, skill, test_name, band_score) VALUES ('2026-12-02', 'listening', '剑16 模考 1', 8.5);"
            )
            conn.execute(
                "INSERT INTO practice_logs (practiced_date, skill, test_name, band_score) VALUES ('2026-12-02', 'reading', '剑16 模考 1', 8.5);"
            )
            _insert_writing(
                conn, practiced_date="2026-12-02", task_type="task1", test_name="剑16 Test 1 Task 1", band=8.5
            )
            _insert_writing(
                conn, practiced_date="2026-12-02", task_type="task2", test_name="剑16 Test 1 Task 2", band=8.5
            )
            _insert_speaking(
                conn,
                practiced_date="2026-12-02",
                topic_title="剑16 Test 1",
                part_scope="full",
                band=8.5,
                criteria=(8.5, 8.5, 8.5, 8.5),
            )
            conn.commit()

        snap = _cli("dashboard-snapshot", {}, db_path)
        # Only 真经 Test 1 is complete across all 4 skills -> overall = 6.5 (not contaminated by 8.5 records!)
        assert snap["overall"] == pytest.approx(6.5, abs=1e-6)
        # Skills independently average their latest records with 0.5 rounding:
        # L: [6.0, 8.5] -> 7.25 -> 7.5; R: [7.0, 8.5] -> 7.75 -> 8.0; W: [6.5, 8.5] -> 7.5; S: [6.5, 8.5] -> 7.5
        assert snap["skills"] == {
            "listening": pytest.approx(7.5, abs=1e-6),
            "reading": pytest.approx(8.0, abs=1e-6),
            "writing": pytest.approx(7.5, abs=1e-6),
            "speaking": pytest.approx(7.5, abs=1e-6),
        }
