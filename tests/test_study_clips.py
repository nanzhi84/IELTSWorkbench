from __future__ import annotations

import copy
import json
import re
import sqlite3
from pathlib import Path
from typing import Any

import pytest

from conftest import (
    APP_SOURCES,
    FIXTURES_DIR,
    REPO_ROOT,
    VIEWS_DIR,
    compile_and_run_swift,
    db_indexes,
    db_tables,
    extract_method_body,
    init_db,
    open_conn,
    run_cli_json,
    run_cli_raw,
    table_columns,
)

EXPECTED_STUDY_CLIPS_COLUMNS = {
    "id",
    "selected_text",
    "context_sentence",
    "highlight_start",
    "highlight_end",
    "note",
    "meaning",
    "priority",
    "skill",
    "source_test",
    "source_url",
    "is_mastered",
    "mastered_at",
    "recall_streak",
    "last_recalled_at",
    "created_at",
    "updated_at",
}
EXPECTED_STUDY_CLIPS_INDEXES = {
    "idx_clips_mastered_date",
    "idx_clips_mastered_priority_date",
    "idx_clips_skill_source",
}


def _cmd(subcommand: str, payload: dict[str, Any], db_path: Path) -> dict[str, Any]:
    return run_cli_json(subcommand, payload=payload, db_path=db_path, timeout=15.0)


def _cli(args: list[str], db_path: Path) -> dict[str, Any]:
    return run_cli_json(args, db_path=db_path, timeout=15.0)


def _upsert(db_path: Path, selected_text: str, context_sentence: str, **extra: Any) -> dict[str, Any]:
    return _cmd("clip-upsert", {"selected_text": selected_text, "context_sentence": context_sentence, **extra}, db_path)


def _seed_four_skill_database(db_path: Path, seed: dict[str, Any]) -> None:
    init_db(db_path)
    with open_conn(db_path) as conn:
        for log_key in ("listening_log", "reading_log"):
            log = seed[log_key]
            log_id = conn.execute(
                "INSERT INTO practice_logs (practiced_date, skill, test_name, raw_score, band_score, "
                "capture_fingerprint) VALUES (?, ?, ?, ?, ?, ?);",
                (
                    log["practiced_date"],
                    log["skill"],
                    log["test_name"],
                    log["raw_score"],
                    log["band_score"],
                    log.get("capture_fingerprint", ""),
                ),
            ).lastrowid
            conn.executemany(
                "INSERT INTO question_items (log_id, q_num, part, user_answer, correct_answer, is_correct, "
                "is_guessed, auto_error_type, agy_error_type) VALUES (?, ?, ?, ?, 'answer', ?, ?, ?, ?);",
                [
                    (
                        log_id,
                        it["q_num"],
                        it["part"],
                        "answer" if it["is_correct"] else "wrong",
                        it["is_correct"],
                        it["is_guessed"],
                        it["auto_error_type"],
                        it["agy_error_type"],
                    )
                    for it in log["items"]
                ],
            )
        for e in seed["writing_submissions"]:
            conn.execute(
                "INSERT INTO writing_submissions (practiced_date, task_type, test_name, prompt_text, essay_text, word_count, status, "
                "band_overall, tr_score, cc_score, lr_score, gra_score, capture_fingerprint) "
                "VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?);",
                (
                    e["practiced_date"],
                    e["task_type"],
                    e["test_name"],
                    e["prompt_text"],
                    e["essay_text"],
                    e["word_count"],
                    e["status"],
                    e["band_overall"],
                    e["tr_score"],
                    e["cc_score"],
                    e["lr_score"],
                    e["gra_score"],
                    e.get("capture_fingerprint", ""),
                ),
            )
        for s in seed["speaking_sessions"]:
            conn.execute(
                "INSERT INTO speaking_sessions (practiced_date, topic_title, status, band_overall, fc_score, "
                "lr_score, gra_score, p_score) VALUES (?, ?, 'graded', ?, ?, ?, ?, ?);",
                (
                    s["practiced_date"],
                    s["topic_title"],
                    s["band_overall"],
                    s["fc_score"],
                    s["lr_score"],
                    s["gra_score"],
                    s["p_score"],
                ),
            )
        conn.commit()


class TestStudyClipsSchemaAndMigration:
    def test_fresh_initialization_creates_study_clips_table_indexes_and_fingerprint_columns(
        self, tmp_path: Path
    ) -> None:
        db_path = tmp_path / "ielts.db"
        init_db(db_path)

        with open_conn(db_path) as conn:
            assert "study_clips" in db_tables(conn)
            assert table_columns(conn, "study_clips") == EXPECTED_STUDY_CLIPS_COLUMNS
            indexes = db_indexes(conn)
            assert EXPECTED_STUDY_CLIPS_INDEXES.issubset(indexes), (
                f"Missing indexes: {EXPECTED_STUDY_CLIPS_INDEXES - indexes}"
            )
            assert "capture_fingerprint" in table_columns(conn, "practice_logs")
            assert "capture_fingerprint" in table_columns(conn, "writing_submissions")

            clip_id = conn.execute(
                "INSERT INTO study_clips (selected_text, context_sentence) VALUES ('ubiquitous', 'Sensors are now ubiquitous in cities.');"
            ).lastrowid
            row = conn.execute(
                "SELECT highlight_start, highlight_end, note, meaning, priority, skill, source_test, source_url, "
                "is_mastered, mastered_at, recall_streak, last_recalled_at, created_at, updated_at "
                "FROM study_clips WHERE id = ?;",
                (clip_id,),
            ).fetchone()
            assert row is not None
            assert row[:12] == (0, 0, "", "", 0, "reading", "", "", 0, None, 0, None)
            assert row[12]
            assert row[13]

    def test_study_clips_constraint_rejects_invalid_skill_values(self, tmp_path: Path) -> None:
        db_path = tmp_path / "ielts.db"
        init_db(db_path)

        with open_conn(db_path) as conn:
            for valid_skill in ("listening", "reading", "writing", "speaking"):
                conn.execute(
                    "INSERT INTO study_clips (selected_text, context_sentence, skill) VALUES (?, ?, ?);",
                    (f"term_{valid_skill}", f"Context for {valid_skill} clip.", valid_skill),
                )
            conn.commit()
            for invalid_skill in ("grammar", "vocabulary", "READING", ""):
                with pytest.raises(sqlite3.IntegrityError):
                    conn.execute(
                        "INSERT INTO study_clips (selected_text, context_sentence, skill) "
                        "VALUES ('invalid', 'Invalid skill test sentence.', ?);",
                        (invalid_skill,),
                    )


class TestStudyClipsStorageAndDeduplication:
    def test_unified_clip_upsert_stores_word_phrase_clause_and_full_sentence(self, tmp_path: Path) -> None:
        db_path = tmp_path / "ielts.db"
        init_db(db_path)
        fixture = json.loads((FIXTURES_DIR / "study_clips_sample.json").read_text(encoding="utf-8"))

        created_ids: list[int] = []
        fields = (
            "selected_text",
            "context_sentence",
            "highlight_start",
            "highlight_end",
            "note",
            "skill",
            "source_test",
            "source_url",
        )
        for entry in fixture["clips"]:
            resp = _cmd("clip-upsert", {k: entry[k] for k in fields}, db_path)
            assert resp["inserted"] is True
            assert isinstance(resp["id"], int)
            assert resp["id"] > 0
            created_ids.append(resp["id"])
            clip = resp["clip"]
            assert clip["id"] == resp["id"]
            for k in fields:
                assert clip[k] == entry[k]
            assert clip["context_sentence"][clip["highlight_start"] : clip["highlight_end"]] == entry["selected_text"]
            assert clip["meaning"] == ""
            assert clip["is_mastered"] is False
            assert clip["mastered_at"] is None
            assert clip["created_at"] and clip["updated_at"]

        assert len(set(created_ids)) == len(fixture["clips"])
        with open_conn(db_path) as conn:
            assert conn.execute("SELECT COUNT(*) FROM study_clips;").fetchone()[0] == len(fixture["clips"])

    def test_invalid_or_zero_highlight_offsets_fall_back_to_exact_substring_match(self, tmp_path: Path) -> None:
        db_path = tmp_path / "ielts.db"
        init_db(db_path)
        fixture = json.loads((FIXTURES_DIR / "study_clips_sample.json").read_text(encoding="utf-8"))
        fields = (
            "selected_text",
            "context_sentence",
            "highlight_start",
            "highlight_end",
            "note",
            "skill",
            "source_test",
            "source_url",
        )

        for case in fixture["fallback_offset_cases"]:
            resp = _cmd("clip-upsert", {k: case[k] for k in fields}, db_path)
            assert resp["inserted"] is True
            clip = resp["clip"]
            assert clip["highlight_start"] == case["expected_start"], case["label"]
            assert clip["highlight_end"] == case["expected_end"], case["label"]
            assert clip["context_sentence"][clip["highlight_start"] : clip["highlight_end"]] == case["selected_text"]

    def test_duplicate_normalized_clip_updates_nonempty_note_and_preserves_existing_note_when_blank(
        self, tmp_path: Path
    ) -> None:
        db_path = tmp_path / "ielts.db"
        init_db(db_path)
        sentence = "Smartphone sensors have become ubiquitous in modern urban infrastructure monitoring."
        meta = {"skill": "reading", "source_test": "剑18 Test 1", "source_url": "/ielts/read/answer/?id=18101"}

        first = _upsert(
            db_path, "ubiquitous", sentence, highlight_start=31, highlight_end=41, note="adj. 无处不在的", **meta
        )
        assert first["inserted"] is True
        first_id = first["id"]

        second = _upsert(
            db_path, "  UBIQUITOUS  ", f"  {sentence.upper()}  ", highlight_start=0, highlight_end=0, note="", **meta
        )
        assert second["inserted"] is False
        assert second["id"] == first_id
        assert second["clip"]["note"] == "adj. 无处不在的"

        third = _upsert(
            db_path,
            "Ubiquitous",
            sentence,
            highlight_start=31,
            highlight_end=41,
            note="adj. 无处不在的；同义替换 prevalent / pervasive",
            **meta,
        )
        assert third["inserted"] is False
        assert third["id"] == first_id
        assert third["clip"]["note"] == "adj. 无处不在的；同义替换 prevalent / pervasive"

        with open_conn(db_path) as conn:
            assert conn.execute("SELECT COUNT(*) FROM study_clips;").fetchone()[0] == 1

    def test_swift_post_processing_snaps_boundary_slips_on_display_and_upsert(self, tmp_path: Path) -> None:
        db_path = tmp_path / "post_process_clips.db"
        init_db(db_path)

        instinct_sent = "Alternative explorations – where experimentation and human instinct lead to progress and new ideas – are effectively discouraged."
        deterred_sent = "Meanwhile, staff are deterred from experimenting and using their own 33, and are therefore prevented from achieving innovation."
        quote_sent = '\'One way of learning about a job is "legitimate peripheral participation" – a novice stands next to experts and learns by observation.'

        display_cases = [
            ("instinct l", instinct_sent, 59, 69, "instinct", 59, 67),
            ("n instinct", instinct_sent, 57, 67, "instinct", 59, 67),
            ("n instinct l", instinct_sent, 57, 69, "instinct", 59, 67),
            ("instinc", instinct_sent, 59, 66, "instinct", 59, 67),
            ("deterred fro", deterred_sent, 21, 33, "deterred from", 21, 34),
            ("innovation.", deterred_sent, 116, 127, "innovation", 116, 126),
            ('"legitimate peripheral', quote_sent, 36, 58, "legitimate peripheral", 37, 58),
            (
                '"legitimate peripheral participation"',
                quote_sent,
                36,
                73,
                '"legitimate peripheral participation"',
                36,
                73,
            ),
        ]
        for raw_sel, sent, raw_s, raw_e, exp_sel, exp_s, exp_e in display_cases:
            resolved = _cmd(
                "clip-resolve-display",
                {"selected_text": raw_sel, "context_sentence": sent, "highlight_start": raw_s, "highlight_end": raw_e},
                db_path,
            )
            assert resolved["selected_text"] == exp_sel, raw_sel
            assert resolved["highlight_start"] == exp_s, raw_sel
            assert resolved["highlight_end"] == exp_e, raw_sel
            assert sent[exp_s:exp_e] == exp_sel

        meta = {"skill": "reading", "source_test": "剑16 Test 1 Passage 3", "source_url": "/ielts/read/answer/?id=4219"}
        first = _upsert(
            db_path, "instinct l", instinct_sent, highlight_start=59, highlight_end=69, note="n. 本能、直觉", **meta
        )
        assert first["inserted"] is True
        assert first["clip"]["selected_text"] == "instinct"
        assert first["clip"]["highlight_start"] == 59
        assert first["clip"]["highlight_end"] == 67

        second = _upsert(
            db_path,
            "instinct",
            instinct_sent,
            highlight_start=59,
            highlight_end=67,
            note="n. 本能、直觉（同义替换 intuition）",
            **meta,
        )
        assert second["inserted"] is False
        assert second["id"] == first["id"]
        assert second["clip"]["selected_text"] == "instinct"
        assert second["clip"]["note"] == "n. 本能、直觉（同义替换 intuition）"

    def test_macos_dictionary_phonetic_parser_handles_noad_ode_bilingual_and_inflections(self, tmp_path: Path) -> None:
        db_path = tmp_path / "phonetic_dummy.db"
        init_db(db_path)

        cases = [
            (
                "noad_instinct",
                "instinct",
                "instinct in·stinctnoun | ˈinstiNG(k)t, ˈinztiNG(k)t, ˈinstiNGk(t) | an innate pattern",
                "en-GB",
                "/ˈɪnstɪŋ(k)t/",
                "noad_to_ipa",
            ),
            (
                "noad_innovation",
                "innovation",
                "innovation in·no·va·tion | ˌinəˈvāSHən | noun the action or process of innovating",
                "en-GB",
                "/ˌɪnəˈveɪʃən/",
                "noad_to_ipa",
            ),
            (
                "noad_intuition",
                "intuition",
                "intuition in·tu·i·tion | ˌinto͞oˈiSHən | noun the ability to understand something",
                "en-GB",
                "/ˌɪntuːˈɪʃən/",
                "noad_to_ipa",
            ),
            (
                "noad_redundancy",
                "redundancy",
                "redundancy re·dun·dan·cy | rəˈdənd(ə)n(t)sē | noun (plural redundancies)",
                "en-GB",
                "/rəˈdʌnd(ə)n(t)si/",
                "noad_to_ipa",
            ),
            (
                "noad_underneath_stressed_vs_unstressed_schwa",
                "underneath",
                "underneath un·der·neath | ˌəndərˈnēTH | preposition 1 situated directly below",
                "en-GB",
                "/ˌʌndərˈniːθ/",
                "noad_to_ipa",
            ),
            (
                "noad_inflected_deterred",
                "deterred",
                "deter de·ter | dəˈtər | verb (deters) (, deterring | dəˈtəriNG |) (, deterred | dəˈtərd, dēˈtərd |) [with object]",
                "en-GB",
                "/dəˈtɜːrd/",
                "noad_to_ipa",
            ),
            (
                "ode_british_ipa",
                "novice",
                "novice | ˈnɒvɪs | noun a person new to and inexperienced in a job or situation.",
                "en-GB",
                "/ˈnɒvɪs/",
                "ipa",
            ),
            (
                "bilingual_prefers_bre",
                "schedule",
                "schedule BrE /ˈʃɛdjuːl/ NAmE /ˈskɛdʒuːl/ noun 时间表",
                "en-GB",
                "/ˈʃɛdjuːl/",
                "ipa",
            ),
            (
                "bilingual_prefers_name_for_us",
                "schedule",
                "schedule BrE /ˈʃɛdjuːl/ NAmE /ˈskɛdʒuːl/ noun 时间表",
                "en-US",
                "/ˈskɛdʒuːl/",
                "ipa",
            ),
        ]
        for label, term, definition, accent, expected_ipa, expected_notation in cases:
            parsed = _cmd(
                "phonetic-parse", {"definition": definition, "queried_term": term, "accent": accent}, db_path
            )["parsed"]
            assert parsed is not None, f"{label}: expected parsed pronunciation, got null"
            assert (parsed["ipa"], parsed["source_notation"]) == (expected_ipa, expected_notation), label

        assert (
            _cmd(
                "phonetic-parse",
                {
                    "definition": "foo noun 1 a sample entry: first example | second | third example.",
                    "queried_term": "foo",
                    "accent": "en-GB",
                },
                db_path,
            )["parsed"]
            is None
        )


class TestStudyClipsFilteringAndLifecycle:
    def test_clip_list_filters_by_mastered_status_skill_and_source_test(self, tmp_path: Path) -> None:
        db_path = tmp_path / "ielts.db"
        init_db(db_path)
        fixture = json.loads((FIXTURES_DIR / "study_clips_sample.json").read_text(encoding="utf-8"))
        fields = (
            "selected_text",
            "context_sentence",
            "highlight_start",
            "highlight_end",
            "note",
            "skill",
            "source_test",
            "source_url",
        )
        ids_by_kind = {
            e["kind"]: _cmd("clip-upsert", {k: e[k] for k in fields}, db_path)["id"] for e in fixture["clips"]
        }

        _cmd("clip-toggle-mastered", {"id": ids_by_kind["word"], "is_mastered": True}, db_path)

        all_resp = _cmd("clip-list", {"mastered": "all", "skill": None, "source_test": None}, db_path)
        assert all_resp["total_count"] == 5 and len(all_resp["clips"]) == 5
        assert "test_groups" not in all_resp
        assert {
            (g["skill"], src["source_test"]): src["count"]
            for g in all_resp["skill_source_groups"]
            for src in g["sources"]
        } == {
            ("reading", "剑18 Test 1"): 2,
            ("listening", "剑17 Test 3"): 1,
            ("writing", "剑18 Test 2"): 1,
            ("speaking", "当季口语 9-12月"): 1,
        }

        unmastered = _cmd("clip-list", {"mastered": "unmastered", "skill": None, "source_test": None}, db_path)
        assert unmastered["total_count"] == 4
        assert len(unmastered["clips"]) == 4
        assert all(not c["is_mastered"] for c in unmastered["clips"])

        mastered = _cmd("clip-list", {"mastered": "mastered", "skill": None, "source_test": None}, db_path)
        assert mastered["total_count"] == 1 and len(mastered["clips"]) == 1
        assert mastered["clips"][0]["id"] == ids_by_kind["word"]
        assert mastered["clips"][0]["is_mastered"] is True

        reading = _cmd("clip-list", {"mastered": "all", "skill": "reading", "source_test": None}, db_path)
        assert len(reading["clips"]) == 2 and all(c["skill"] == "reading" for c in reading["clips"])

        by_test = _cmd("clip-list", {"mastered": "all", "skill": "reading", "source_test": "剑18 Test 1"}, db_path)
        assert len(by_test["clips"]) == 2 and all(c["source_test"] == "剑18 Test 1" for c in by_test["clips"])

        combined = _cmd(
            "clip-list", {"mastered": "unmastered", "skill": "reading", "source_test": "剑18 Test 1"}, db_path
        )
        assert [c["id"] for c in combined["clips"]] == [ids_by_kind["phrase"]]

    def test_toggle_mastered_sets_and_clears_mastered_timestamp(self, tmp_path: Path) -> None:
        db_path = tmp_path / "ielts.db"
        init_db(db_path)

        created = _upsert(
            db_path,
            "ubiquitous",
            "Smartphone sensors have become ubiquitous in modern urban infrastructure monitoring.",
            highlight_start=31,
            highlight_end=41,
            note="无处不在的",
            skill="reading",
            source_test="剑18 Test 1",
            source_url="/ielts/read/answer/?id=18101",
        )
        clip_id = created["id"]
        assert created["clip"]["is_mastered"] is False and created["clip"]["mastered_at"] is None

        mastered = _cmd("clip-toggle-mastered", {"id": clip_id, "is_mastered": True}, db_path)["clip"]
        assert mastered["id"] == clip_id
        assert mastered["is_mastered"] is True
        assert mastered["recall_streak"] == 3
        assert isinstance(mastered["mastered_at"], str) and mastered["mastered_at"]
        assert isinstance(mastered["last_recalled_at"], str) and mastered["last_recalled_at"]

        reverted = _cmd("clip-toggle-mastered", {"id": clip_id, "is_mastered": False}, db_path)["clip"]
        assert reverted["id"] == clip_id
        assert reverted["is_mastered"] is False
        assert reverted["mastered_at"] is None
        assert reverted["recall_streak"] == 0
        assert reverted["last_recalled_at"] is None

    def test_update_note_and_delete_clip_persist_changes(self, tmp_path: Path) -> None:
        db_path = tmp_path / "ielts.db"
        init_db(db_path)

        clip_id = _upsert(
            db_path,
            "give rise to",
            "Prolonged coastal erosion can give rise to severe habitat loss across tidal estuaries.",
            highlight_start=30,
            highlight_end=42,
            note="",
            skill="reading",
            source_test="剑18 Test 1",
            source_url="/ielts/read/answer/?id=18102",
        )["id"]

        with open_conn(db_path) as conn:
            conn.execute("UPDATE study_clips SET updated_at = '2026-01-01 00:00:00' WHERE id = ?;", (clip_id,))
            conn.commit()

        updated = _cmd(
            "clip-update-note", {"id": clip_id, "note": "导致，引发（因果替换 trigger / lead to）"}, db_path
        )["clip"]
        assert updated["id"] == clip_id
        assert updated["note"] == "导致，引发（因果替换 trigger / lead to）"
        assert updated["updated_at"] != "2026-01-01 00:00:00"

        assert _cmd("clip-delete", {"id": clip_id}, db_path) == {"deleted": True}
        after = _cmd("clip-list", {"mastered": "all", "skill": None, "source_test": None}, db_path)
        assert after["total_count"] == 0 and after["clips"] == []

    def test_note_and_meaning_are_strictly_independent_across_cli_and_upsert(self, tmp_path: Path) -> None:
        db_path = tmp_path / "note_meaning_separation.db"
        init_db(db_path)
        sentence = "Happiness could be achieved by leading a virtuous life."

        created = _upsert(
            db_path,
            "virtuous",
            sentence,
            highlight_start=41,
            highlight_end=49,
            note="第一行：和 virtual 区分\n第二行：听力 Part 4 易拼错",
            skill="listening",
            source_test="剑16 Test 1 Part 4",
            source_url="https://liuxue.koolearn.com/ielts/listen/answer/?id=4203",
        )
        clip_id = created["id"]
        assert (created["clip"]["note"], created["clip"]["meaning"]) == (
            "第一行：和 virtual 区分\n第二行：听力 Part 4 易拼错",
            "",
        )

        m1 = "adj. 有美德的、品行端正的（= moral / righteous）；搭配 lead a virtuous life"
        c1 = _cli(["clip-update", "--id", str(clip_id), "--meaning", m1], db_path)["clip"]
        assert (c1["note"], c1["meaning"]) == ("第一行：和 virtual 区分\n第二行：听力 Part 4 易拼错", m1)

        c2 = _cmd("clip-update-note", {"id": clip_id, "note": "已记住：virtue（美德）-> virtuous"}, db_path)["clip"]
        assert (c2["note"], c2["meaning"]) == ("已记住：virtue（美德）-> virtuous", m1)

        m2 = "adj. 有道德的（= ethical / righteous）"
        c3 = _cmd("clip-update-meaning", {"id": clip_id, "meaning": m2}, db_path)["clip"]
        assert (c3["note"], c3["meaning"]) == ("已记住：virtue（美德）-> virtuous", m2)

        c4 = _cmd("clip-update", {"id": clip_id, "note": "个人联想：Stoicism 核心词"}, db_path)["clip"]
        assert (c4["note"], c4["meaning"]) == ("个人联想：Stoicism 核心词", m2)

        c5 = _upsert(
            db_path, "VIRTUOUS", sentence, note="复听再确认拼写", skill="listening", source_test="剑16 Test 1 Part 4"
        )
        assert c5["inserted"] is False
        assert c5["id"] == clip_id
        assert c5["clip"]["note"] == "复听再确认拼写"
        assert c5["clip"]["meaning"] == m2

        m3 = "adj. 高尚的、有德行的（= noble / moral）"
        c6 = _upsert(
            db_path, "virtuous", sentence, note="", meaning=m3, skill="listening", source_test="剑16 Test 1 Part 4"
        )
        assert c6["inserted"] is False
        assert c6["id"] == clip_id
        assert c6["clip"]["note"] == "复听再确认拼写"
        assert c6["clip"]["meaning"] == m3

        listed = _cmd("clip-list", {"mastered": "unmastered", "skill": "listening", "source_test": None}, db_path)
        assert listed["total_count"] == 1
        item = listed["clips"][0]
        assert item["note"] == "复听再确认拼写"
        assert item["meaning"] == m3
        assert item["priority"] == 0

    def test_clip_priority_updates_via_cli_preserve_note_meaning_and_recall_state(self, tmp_path: Path) -> None:
        db_path = tmp_path / "priority_cli.db"
        init_db(db_path)
        sentence = "AI could affect the number of jobs available in the manufacturing sector."
        note = "我记错了，不是大量而是数量"

        created = _upsert(
            db_path, "the number of", sentence, note=note, skill="reading", source_test="剑16 Test 1 Passage 3"
        )
        clip_id = created["id"]
        assert created["clip"]["priority"] == 0

        recalled = _cmd("clip-record-recall", {"id": clip_id, "passed": True, "now": "2026-12-01 10:00:00"}, db_path)[
            "clip"
        ]
        assert (recalled["recall_streak"], recalled["last_recalled_at"]) == (1, "2026-12-01 10:00:00")

        p_high = _cli(["clip-update", "--id", str(clip_id), "--priority", "high"], db_path)["clip"]
        assert p_high["priority"] == 3
        assert p_high["note"] == note
        assert p_high["meaning"] == ""
        assert p_high["recall_streak"] == 1
        assert p_high["last_recalled_at"] == "2026-12-01 10:00:00"
        assert p_high["is_mastered"] is False

        meaning = "……的数量（谓语单数）；对比 a number of（许多，谓语复数）"
        p_med = _cli(
            ["clip-update", "--db", str(db_path), "--id", str(clip_id), "--meaning", meaning, "--priority=2"], db_path
        )["clip"]
        assert p_med["priority"] == 2
        assert p_med["meaning"] == meaning
        assert p_med["note"] == note
        assert p_med["recall_streak"] == 1
        assert p_med["last_recalled_at"] == "2026-12-01 10:00:00"

        p_low = _cmd("clip-update", {"id": clip_id, "priority": "low"}, db_path)["clip"]
        assert p_low["priority"] == 1
        assert p_low["note"] == note
        assert p_low["meaning"] == meaning
        assert p_low["recall_streak"] == 1
        assert p_low["last_recalled_at"] == "2026-12-01 10:00:00"

        p_back = _cmd("clip-update-priority", {"id": clip_id, "priority": 3}, db_path)["clip"]
        assert p_back["priority"] == 3
        assert p_back["note"] == note
        assert p_back["recall_streak"] == 1
        assert (
            _cli(["clip-update-priority", "--id", str(clip_id), "--priority", "unrated"], db_path)["clip"]["priority"]
            == 0
        )

        _cli(["clip-update-priority", "--id", str(clip_id), "--priority", "3"], db_path)
        reup = _upsert(
            db_path, "the number of", sentence, note="", skill="reading", source_test="剑16 Test 1 Passage 3"
        )
        assert reup["inserted"] is False and reup["clip"]["priority"] == 3

        for bad_val in ("-1", "4", "urgent"):
            assert (
                run_cli_raw(
                    ["clip-update", "--id", str(clip_id), "--priority", bad_val], db_path=db_path, timeout=15.0
                ).returncode
                != 0
            )

        c_low = _upsert(db_path, "inward incline", "The wall had an inward incline.", priority=1, skill="reading")["id"]
        c_unrated = _upsert(db_path, "new_unrated", "A new_unrated term clipped today.", skill="reading")["id"]
        c_medium = _upsert(
            db_path, "astounding", "The museum holds astounding artefacts.", priority="medium", skill="reading"
        )["id"]

        sorted_list = _cmd(
            "clip-list", {"mastered": "unmastered", "sort": "priority_first", "navigation_mode": True}, db_path
        )
        assert [c["id"] for c in sorted_list["clips"]] == [clip_id, c_medium, c_unrated, c_low]
        assert [c["priority"] for c in sorted_list["clips"]] == [3, 2, 0, 1]

        high_only = _cmd("clip-list", {"mastered": "unmastered", "priority": "high", "navigation_mode": True}, db_path)
        assert [c["id"] for c in high_only["clips"]] == [clip_id] and high_only["total_count"] == 4


class TestStudyClipsSkillGroupingAndConsolidation:
    def test_four_skill_source_grouping_isolates_part_collisions_sorts_naturally_and_handles_unclassified(
        self, tmp_path: Path
    ) -> None:
        db_path = tmp_path / "skill_grouping.db"
        init_db(db_path)
        seed_rows = [
            ("listening", "剑16 Test 1 Part 4", "virtuous", "Leading a virtuous life.", "2026-12-05 04:38:00"),
            ("listening", "剑16 Test 1 Part 2", "premises", "The company premises were moved.", "2026-12-05 03:43:00"),
            ("listening", "剑16 Test 1 Part 3", "continuity", "Discuss the continuity of life.", "2026-12-05 04:31:00"),
            ("listening", "剑16 Test 1 Part 1", "reservation", "Confirm the hotel reservation.", "2026-12-05 03:20:00"),
            ("reading", "剑16 Test 1 Passage 3", "instinct", "Human instinct drives ideas.", "2026-12-05 02:00:00"),
            ("reading", "剑16 Test 1 Passage 1", "underneath", "Fat underneath their skin.", "2026-12-04 23:08:00"),
            ("reading", "剑16 Test 1 Passage 2", "trench", "Ringed by a deep trench.", "2026-12-05 01:26:00"),
            ("reading", "", "unclassified_term", "A manual unclassified_term example.", "2026-12-05 02:30:00"),
            (
                "writing",
                "剑16 C16-T1-T2",
                "detrimental",
                "Excessive screen time is detrimental.",
                "2026-12-05 04:55:00",
            ),
            ("writing", "剑16 C16-T1-T1", "households", "Ownership in households rose sharply.", "2026-12-05 04:52:00"),
            ("speaking", "剑16 Test 1 Part 2", "memorable", "A memorable journey I took.", "2026-12-05 05:00:00"),
        ]
        with open_conn(db_path) as conn:
            conn.executemany(
                "INSERT INTO study_clips (selected_text, context_sentence, skill, source_test, created_at, "
                "updated_at) VALUES (?, ?, ?, ?, ?, ?);",
                [(sel, ctx, skill, src, ts, ts) for skill, src, sel, ctx, ts in seed_rows],
            )
            conn.commit()

        full = _cmd("clip-list", {"mastered": "unmastered", "navigation_mode": True}, db_path)
        assert full["total_count"] == len(seed_rows)
        groups = full["skill_source_groups"]
        assert [g["skill"] for g in groups] == ["listening", "reading", "writing", "speaking"]
        assert sum(g["total_count"] for g in groups) == full["total_count"]
        assert [s["display_name"] for s in groups[0]["sources"]] == [f"剑16 Test 1 Part {i}" for i in range(1, 5)]
        assert [s["display_name"] for s in groups[1]["sources"]] == [
            "剑16 Test 1 Passage 1",
            "剑16 Test 1 Passage 2",
            "剑16 Test 1 Passage 3",
            "未归类来源",
        ]
        assert groups[1]["sources"][-1]["is_unclassified"] is True
        assert groups[1]["sources"][-1]["source_test"] == ""
        assert [(s["source_test"], s["display_name"]) for s in groups[2]["sources"]] == [
            ("剑16 C16-T1-T1", "剑16 Test 1 Task 1"),
            ("剑16 C16-T1-T2", "剑16 Test 1 Task 2"),
        ]

        lp2 = _cmd(
            "clip-list",
            {
                "mastered": "unmastered",
                "skill": "listening",
                "source_test": "剑16 Test 1 Part 2",
                "navigation_mode": True,
            },
            db_path,
        )
        assert len(lp2["clips"]) == 1
        assert lp2["clips"][0]["skill"] == "listening"
        assert lp2["clips"][0]["selected_text"] == "premises"
        assert [g["skill"] for g in lp2["skill_source_groups"]] == ["listening", "reading", "writing", "speaking"]

        unclassified = _cmd(
            "clip-list",
            {"mastered": "unmastered", "skill": "reading", "unclassified": True, "navigation_mode": True},
            db_path,
        )
        assert [c["selected_text"] for c in unclassified["clips"]] == ["unclassified_term"]

    def test_ac_three_tier_cooldown_progression_early_practice_and_miss_reset(self, tmp_path: Path) -> None:
        db_path = tmp_path / "ac_cooldown.db"
        init_db(db_path)

        c1 = _upsert(
            db_path,
            "virtuous",
            "Happiness could be achieved by leading a virtuous life.",
            skill="listening",
            source_test="剑16 Test 1 Part 4",
        )["id"]

        r1 = _cmd("clip-record-recall", {"id": c1, "passed": True, "now": "2026-12-01 10:00:00"}, db_path)
        assert r1["clip"]["recall_streak"] == 1
        assert r1["clip"]["is_mastered"] is False
        assert r1["clip"]["last_recalled_at"] == "2026-12-01 10:00:00"

        q_day1 = _cmd("clip-sprint-queue", {"now": "2026-12-02 10:00:00"}, db_path)
        assert q_day1["items"] == []
        assert q_day1["cooling_down_count"] == 1
        assert q_day1["earliest_next_ready_days"] == 1

        q_early = _cmd("clip-sprint-queue", {"now": "2026-12-02 10:00:00", "include_early_cooldown": True}, db_path)
        assert len(q_early["items"]) == 1 and q_early["items"][0]["is_early_cooldown_practice"] is True

        r_early = _cmd(
            "clip-record-recall",
            {"id": c1, "passed": True, "is_early_cooldown": True, "now": "2026-12-02 18:00:00"},
            db_path,
        )
        assert r_early["transition"]["kept_cooldown_unchanged"] is True
        assert r_early["clip"]["recall_streak"] == 1
        assert r_early["clip"]["last_recalled_at"] == "2026-12-01 10:00:00"

        q_day2 = _cmd("clip-sprint-queue", {"now": "2026-12-03 08:00:00"}, db_path)
        assert [i["clip"]["id"] for i in q_day2["items"]] == [c1]
        assert q_day2["items"][0]["is_early_cooldown_practice"] is False

        r2 = _cmd("clip-record-recall", {"id": c1, "passed": True, "now": "2026-12-03 08:00:00"}, db_path)
        assert r2["clip"]["recall_streak"] == 2
        assert r2["clip"]["is_mastered"] is False
        assert r2["clip"]["last_recalled_at"] == "2026-12-03 08:00:00"

        q_day8 = _cmd("clip-sprint-queue", {"now": "2026-12-09 20:00:00"}, db_path)
        assert q_day8["items"] == []
        assert q_day8["cooling_down_count"] == 1
        assert q_day8["earliest_next_ready_days"] == 1

        r_soon = _cmd("clip-record-recall", {"id": c1, "passed": True, "now": "2026-12-09 20:00:00"}, db_path)
        assert r_soon["transition"]["kept_cooldown_unchanged"] is True
        assert r_soon["clip"]["recall_streak"] == 2
        assert r_soon["clip"]["is_mastered"] is False

        r3 = _cmd("clip-record-recall", {"id": c1, "passed": True, "now": "2026-12-10 09:00:00"}, db_path)
        assert r3["clip"]["recall_streak"] == 3
        assert r3["clip"]["is_mastered"] is True
        assert r3["clip"]["mastered_at"] == "2026-12-10 09:00:00"
        assert r3["transition"]["newly_promoted_to_mastered"] is True

        c2 = _upsert(
            db_path,
            "premises",
            "What does the speaker say about the company premises?",
            skill="listening",
            source_test="剑16 Test 1 Part 2",
        )["id"]
        _cmd("clip-record-recall", {"id": c2, "passed": True, "now": "2026-12-01 10:00:00"}, db_path)
        missed = _cmd(
            "clip-record-recall",
            {"id": c2, "passed": False, "is_early_cooldown": True, "now": "2026-12-02 10:00:00"},
            db_path,
        )
        assert missed["clip"]["recall_streak"] == 0
        assert missed["transition"]["should_requeue_in_sprint"] is True

        retried = _cmd(
            "clip-record-recall",
            {"id": c2, "passed": True, "had_missed_earlier": True, "now": "2026-12-02 10:05:00"},
            db_path,
        )
        assert retried["clip"]["recall_streak"] == 1
        assert retried["clip"]["is_mastered"] is False
        assert retried["transition"]["should_requeue_in_sprint"] is False

    def test_long_term_21_day_spot_check_mix_in_pass_and_demotion(self, tmp_path: Path) -> None:
        db_path = tmp_path / "spot_check.db"
        init_db(db_path)

        with open_conn(db_path) as conn:
            conn.executemany(
                """
                INSERT INTO study_clips (
                    id, selected_text, context_sentence, skill, source_test,
                    is_mastered, mastered_at, recall_streak, last_recalled_at, created_at, updated_at
                )
                VALUES (?, ?, ?, 'reading', '剑16 Test 1 Passage 1', ?, ?, ?, ?, ?, ?);
                """,
                [
                    (
                        1,
                        "ancient_mastered",
                        "An ancient_mastered term in context.",
                        1,
                        "2026-11-01 10:00:00",
                        3,
                        "2026-11-05 10:00:00",
                        "2026-11-01 10:00:00",
                        "2026-11-05 10:00:00",
                    ),
                    (
                        2,
                        "older_mastered",
                        "An older_mastered term in context.",
                        1,
                        "2026-11-05 10:00:00",
                        3,
                        "2026-11-08 10:00:00",
                        "2026-11-05 10:00:00",
                        "2026-11-08 10:00:00",
                    ),
                    (
                        3,
                        "recent_mastered",
                        "A recent_mastered term in context.",
                        1,
                        "2026-11-20 10:00:00",
                        3,
                        "2026-11-20 10:00:00",
                        "2026-11-20 10:00:00",
                        "2026-11-20 10:00:00",
                    ),
                    (
                        4,
                        "ready_s2",
                        "A ready_s2 term in context.",
                        0,
                        None,
                        2,
                        "2026-11-20 10:00:00",
                        "2026-11-10 10:00:00",
                        "2026-11-20 10:00:00",
                    ),
                    (
                        5,
                        "ready_s1",
                        "A ready_s1 term in context.",
                        0,
                        None,
                        1,
                        "2026-11-25 10:00:00",
                        "2026-11-11 10:00:00",
                        "2026-11-25 10:00:00",
                    ),
                    (
                        6,
                        "fresh_s0",
                        "A fresh_s0 term in context.",
                        0,
                        None,
                        0,
                        None,
                        "2026-11-29 10:00:00",
                        "2026-11-29 10:00:00",
                    ),
                ],
            )
            conn.commit()

        now_str = "2026-11-30 10:00:00"
        q_small = _cmd("clip-sprint-queue", {"now": now_str}, db_path)
        assert [i["clip"]["id"] for i in q_small["items"]] == [1, 4, 5, 6]
        assert q_small["items"][0]["is_long_term_spot_check"] is True
        assert all(not i["is_long_term_spot_check"] for i in q_small["items"][1:])

        with open_conn(db_path) as conn:
            conn.executemany(
                """
                INSERT INTO study_clips (
                    id, selected_text, context_sentence, skill, source_test,
                    is_mastered, recall_streak, created_at, updated_at
                )
                VALUES (?, ?, ?, 'reading', '剑16 Test 1 Passage 1', 0, 0, ?, ?);
                """,
                [
                    (7, "fresh_s0_b", "A fresh_s0_b term in context.", "2026-11-30 08:00:00", "2026-11-30 08:00:00"),
                    (8, "fresh_s0_c", "A fresh_s0_c term in context.", "2026-11-30 09:00:00", "2026-11-30 09:00:00"),
                ],
            )
            conn.commit()

        q_large = _cmd("clip-sprint-queue", {"now": now_str}, db_path)
        assert [i["clip"]["id"] for i in q_large["items"]] == [1, 2, 4, 5, 8, 7, 6]
        assert q_large["items"][0]["is_long_term_spot_check"] is True
        assert q_large["items"][1]["is_long_term_spot_check"] is True
        assert all(i["clip"]["id"] != 3 for i in q_large["items"])

        pass_spot = _cmd("clip-record-recall", {"id": 1, "passed": True, "now": now_str}, db_path)
        assert pass_spot["clip"]["is_mastered"] is True
        assert pass_spot["clip"]["recall_streak"] == 3
        assert pass_spot["clip"]["last_recalled_at"] == now_str
        assert pass_spot["transition"]["demoted_from_mastered"] is False
        fail_spot = _cmd("clip-record-recall", {"id": 2, "passed": False, "now": now_str}, db_path)
        assert fail_spot["clip"]["is_mastered"] is False
        assert fail_spot["clip"]["mastered_at"] is None
        assert fail_spot["clip"]["recall_streak"] == 0
        assert fail_spot["transition"]["demoted_from_mastered"] is True
        assert fail_spot["transition"]["should_requeue_in_sprint"] is True

    def test_mode_routing_edge_cases_spoiler_masking_and_spelling_diff(self, tmp_path: Path) -> None:
        db_path = tmp_path / "routing_and_eval.db"
        init_db(db_path)

        listening_id = _upsert(
            db_path,
            "virtuous",
            "· Happiness could be achieved by leading a virtuous life.",
            skill="listening",
            source_test="剑16 Test 1 Part 4",
        )["id"]
        reading_id = _upsert(
            db_path,
            "instinct",
            "Alternative explorations where human instinct leads to progress are discouraged.",
            skill="reading",
            source_test="剑16 Test 1 Passage 3",
        )["id"]
        short_ctx_id = _upsert(
            db_path, "intuition", "C intuition", skill="reading", source_test="剑16 Test 1 Passage 3"
        )["id"]
        writing_cue_id = _upsert(
            db_path,
            "electrical appliances",
            "The charts show changes in ownership of electrical appliances in households.",
            note="家用电器",
            skill="writing",
            source_test="剑16 Test 1 Task 1",
        )["id"]
        writing_no_cue_id = _upsert(
            db_path,
            "households",
            "The charts show changes in ownership of electrical appliances in households.",
            skill="writing",
            source_test="剑16 Test 1 Task 1",
        )["id"]
        long_phrase_id = _upsert(
            db_path,
            "tombs were rectangular monuments made of dried clay brick",
            "Prior to Djoser's reign, tombs were rectangular monuments made of dried clay brick, which covered underground passages where the deceased person was buried.",
            skill="reading",
            source_test="剑16 Test 1 Passage 2",
        )["id"]
        full_sentence_id = _upsert(
            db_path,
            "NB You may use any letter more than once.",
            "NB You may use any letter more than once.",
            skill="reading",
            source_test="剑16 Test 1 Passage 3",
        )["id"]

        assert _cmd("clip-resolve-mode", {"id": listening_id}, db_path)["mode"] == "audio_dictation"
        assert _cmd("clip-resolve-mode", {"id": listening_id, "is_muted": True}, db_path)["mode"] == "audio_dictation"
        assert _cmd("clip-resolve-mode", {"id": reading_id}, db_path)["mode"] == "context_cloze"
        short_res = _cmd("clip-resolve-mode", {"id": short_ctx_id}, db_path)
        assert short_res["surrounding_word_count"] < 3 and short_res["mode"] == "audio_dictation"
        assert _cmd("clip-resolve-mode", {"id": writing_cue_id}, db_path)["mode"] == "cue_to_expression"
        assert _cmd("clip-resolve-mode", {"id": writing_no_cue_id}, db_path)["mode"] == "context_cloze"

        long_res = _cmd("clip-resolve-mode", {"id": long_phrase_id}, db_path)
        assert long_res["mode"] == "sentence_recall"
        assert long_res["requires_typing"] is False
        assert long_res["is_full_sentence"] is False
        assert long_res["has_distinct_context_sentence"] is True
        sent_res = _cmd("clip-resolve-mode", {"id": full_sentence_id}, db_path)
        assert sent_res["mode"] == "sentence_recall"
        assert sent_res["requires_typing"] is False
        assert sent_res["is_full_sentence"] is True
        assert sent_res["has_distinct_context_sentence"] is False

        standalone_word_id = _upsert(
            db_path,
            "decorate",
            "decorate",
            note="记不住拼写",
            meaning="v. 装饰、布置、粉刷",
            skill="listening",
            source_test="剑16 Test 1 Part 1",
        )["id"]
        standalone_phrase_id = _upsert(
            db_path,
            "give rise to",
            "give rise to",
            meaning="引发、导致",
            skill="writing",
            source_test="剑16 Test 1 Task 2",
        )["id"]
        with open_conn(db_path) as conn:
            standalone_empty_ctx_id = conn.execute(
                "INSERT INTO study_clips (selected_text, context_sentence, meaning, skill, source_test) "
                "VALUES ('ubiquitous', '', 'adj. 无处不在的', 'reading', '剑16 Test 1 Passage 1');"
            ).lastrowid
            conn.commit()
        standalone_punct_id = _upsert(
            db_path, "innovation.", "innovation.", skill="reading", source_test="剑16 Test 1 Passage 3"
        )["id"]
        near_full_id = _upsert(
            db_path,
            "Rapid urbanisation has placed unprecedented strain on municipal water network",
            "Rapid urbanisation has placed unprecedented strain on municipal water networks.",
            skill="reading",
            source_test="剑18 Test 2",
        )["id"]

        for req, (exp_full, exp_distinct, exp_mode, exp_typing) in [
            ({"id": standalone_word_id}, (False, False, "audio_dictation", True)),
            ({"id": standalone_word_id, "is_muted": True}, (False, False, "audio_dictation", True)),
            ({"id": standalone_phrase_id}, (False, False, "cue_to_expression", True)),
            ({"id": standalone_empty_ctx_id}, (False, False, "audio_dictation", True)),
            ({"id": standalone_punct_id}, (False, False, "audio_dictation", True)),
            ({"id": near_full_id}, (True, False, "sentence_recall", False)),
        ]:
            r = _cmd("clip-resolve-mode", req, db_path)
            assert r["is_full_sentence"] is exp_full
            assert r["has_distinct_context_sentence"] is exp_distinct
            assert r["mode"] == exp_mode
            assert r["requires_typing"] is exp_typing

        masked = _cmd(
            "clip-mask-spoiler",
            {"text": "常见搭配 human instinct，原文常写 Instinct，注意区分 distinct。", "target": "instinct"},
            db_path,
        )["masked"]
        assert masked == "常见搭配 human ___，原文常写 ___，注意区分 distinct。"

        assert (
            _cmd(
                "clip-eval-answer",
                {"input": "  Being   INTENDED for. ", "expected": "being intended for"},
                db_path,
            )["is_correct"]
            is True
        )
        bad_eval = _cmd("clip-eval-answer", {"input": "virtous", "expected": "virtuous"}, db_path)
        assert bad_eval["is_correct"] is False
        assert any(seg["kind"] == "missing" and "u" in seg["text"] for seg in bad_eval["diff_segments"])

    def test_multi_word_phrase_typing_thresholds_and_sentence_recall_ui_contract(self, tmp_path: Path) -> None:
        db_path = tmp_path / "phrase_thresholds.db"
        init_db(db_path)

        clip_4w_id = _upsert(
            db_path,
            "deliberate and focussed manipulation",
            "In other studies, such as one by Alison Ames in 2008, polar bears showed deliberate and focussed manipulation.",
            meaning="有意识且专注的操控/摆弄（deliberate = 有意的；focussed = 专注的；manipulation = 操控）",
            skill="reading",
            source_test="剑16 Test 1 Passage 1",
        )["id"]
        clip_5w_id = _upsert(
            db_path,
            "dislodge a piece of meat",
            "The bear used a tree branch to dislodge a piece of meat hung out of reach.",
            meaning="把一块肉弄下来",
            skill="reading",
            source_test="剑16 Test 1 Passage 1",
        )["id"]
        clip_6w_id = _upsert(
            db_path,
            "keen to uncover the historical background",
            "In several parts of the world, a growing number of residents are keen to uncover the historical background of their homes.",
            meaning="热衷于发掘……的历史背景",
            skill="writing",
            source_test="剑16 Test 1 Task 2",
        )["id"]
        standalone_4w_id = _upsert(
            db_path,
            "deliberate and focussed manipulation",
            "deliberate and focussed manipulation",
            meaning="有意识且专注的操控/摆弄",
            skill="writing",
            source_test="剑16 Test 1 Passage 1",
        )["id"]
        standalone_6w_id = _upsert(
            db_path,
            "fosters a stronger sense of belonging",
            "fosters a stronger sense of belonging",
            meaning="增强归属感",
            skill="writing",
            source_test="剑16 Test 1 Task 2",
        )["id"]
        exact_49c = "deliberate focused manipulation experimentation x"
        exact_50c = "deliberate focused manipulation experimentation xx"
        assert len(exact_49c) == 49 and len(exact_50c) == 50
        clip_49c_id = _upsert(
            db_path,
            exact_49c,
            f"Researchers repeatedly recorded {exact_49c} across multiple trials.",
            skill="reading",
            source_test="剑16 Test 1 Passage 1",
        )["id"]
        clip_50c_id = _upsert(
            db_path,
            exact_50c,
            f"Researchers repeatedly recorded {exact_50c} across multiple trials.",
            skill="reading",
            source_test="剑16 Test 1 Passage 1",
        )["id"]
        clip_7w_id = _upsert(
            db_path,
            "It can be said without exaggeration that",
            "Egyptologist Verner writes that It can be said without exaggeration that this complex is a milestone.",
            meaning="毫不夸张地说……",
            skill="reading",
            source_test="剑16 Test 1 Passage 2",
        )["id"]
        standalone_7w_id = _upsert(
            db_path,
            "It can be said without exaggeration that",
            "It can be said without exaggeration that",
            meaning="毫不夸张地说……",
            skill="reading",
            source_test="剑16 Test 1 Passage 2",
        )["id"]

        for req, (exp_mode, exp_typing, exp_full, exp_cloze) in [
            ({"id": clip_4w_id}, ("context_cloze", True, False, True)),
            ({"id": clip_4w_id, "preference": "sentence_recall"}, ("context_cloze", True, False, True)),
            ({"id": clip_4w_id, "preference": "audio_dictation"}, ("context_cloze", True, False, True)),
            ({"id": clip_5w_id}, ("context_cloze", True, False, True)),
            ({"id": clip_6w_id}, ("cue_to_expression", True, False, True)),
            ({"id": standalone_4w_id}, ("cue_to_expression", True, False, False)),
            ({"id": standalone_6w_id}, ("cue_to_expression", True, False, False)),
            ({"id": clip_49c_id}, ("context_cloze", True, False, True)),
            ({"id": clip_50c_id}, ("sentence_recall", False, False, True)),
            ({"id": clip_7w_id}, ("sentence_recall", False, False, True)),
            ({"id": standalone_7w_id}, ("sentence_recall", False, True, False)),
        ]:
            res = _cmd("clip-resolve-mode", req, db_path)
            assert res["mode"] == exp_mode, req
            assert res["requires_typing"] is exp_typing, req
            assert res["is_full_sentence"] is exp_full, req
            assert res["has_usable_cloze_context"] is exp_cloze, req

        sprint_src = (VIEWS_DIR / "Clips" / "ClipConsolidationSprintView.swift").read_text(encoding="utf-8")
        prompt_body = extract_method_body(sprint_src, r"private func promptingStageBody\b[^{]*\{")
        assert "if activeMode == .sentenceRecall {" in prompt_body
        assert "DSChip(activeMode.displayName, tone: .muted)" in prompt_body
        assert (
            "let showsClozeContext = !cache.metadata.isFullSentence && cache.metadata.hasUsableClozeContext"
            in prompt_body
        )
        assert "if showsClozeContext {" in prompt_body
        assert "} else if card.hintLevel >= 1 {" in prompt_body

        autoplay_body = extract_method_body(sprint_src, r"private func autoPlayIfAppropriate\b[^{]*\{")
        assert "cache.metadata.isFullSentence || !cache.metadata.hasUsableClozeContext" in autoplay_body

    def test_anti_spoiler_masking_covers_word_families_phrases_syllables_ipa_and_preserves_lookalikes(
        self, tmp_path: Path
    ) -> None:
        db_path = tmp_path / "anti_spoiler_matrix.db"
        init_db(db_path)

        cases = [
            (
                "modesty",
                "n. 谦逊（形容词 modest「谦虚的」= humble / unassuming）",
                "n. 谦逊（形容词 ___「谦虚的」= humble / unassuming）",
            ),
            (
                "impartiality",
                "n. 公正（形容词 impartial = unbiased，反义 partiality / bias；impartiality ↔ objectivity）",
                "n. 公正（形容词 ___ = unbiased，反义 ___ / bias；___ ↔ objectivity）",
            ),
            (
                "justice",
                "n. 正义（= fairness / equity，反义 injustice「不公」，形容词 just「公正的」）",
                "n. 正义（= fairness / equity，反义 ___「不公」，形容词 ___「公正的」）",
            ),
            (
                "fertility",
                "n. 生育力（形容词 fertile，反义 infertility / barrenness；soil fertility）",
                "n. 生育力（形容词 ___，反义 ___ / barrenness；soil ___）",
            ),
            (
                "integration",
                "n. 融合（动词 integrate = combination / blending，反义 segregation）",
                "n. 融合（动词 ___ = combination / blending，反义 segregation）",
            ),
            (
                "inhabit",
                "v. 栖息于（= live in；名词 inhabitant「居民」、habitat「栖息地」）",
                "v. 栖息于（= live in；名词 ___「居民」、___「栖息地」）",
            ),
            (
                "plentiful",
                "adj. 丰富的（= abundant / ample，名词 plenty，反义 scarce）",
                "adj. 丰富的（= abundant / ample，名词 ___，反义 scarce）",
            ),
            (
                "markedly",
                "adv. 显著地（= remarkably / noticeably，形容词 marked「显著的」）",
                "adv. 显著地（= remarkably / noticeably，形容词 ___「显著的」）",
            ),
            ("conscious", "adj. 有意识的（= deliberate；反义 unconscious）", "adj. 有意识的（= deliberate；反义 ___）"),
            (
                "occupation",
                "n. 职业（= job / profession）；区分动词 occupy 与名词 occupants",
                "n. 职业（= job / profession）；区分动词 ___ 与名词 ___",
            ),
            ("intrusion", "n. 侵入（= interference，动词 intrude）", "n. 侵入（= interference，动词 ___）"),
            ("continuity", "n. 连续性（同根词 continue / continuous）", "n. 连续性（同根词 ___ / ___）"),
            (
                "genetic",
                "adj. 基因的（同根词 gene / genome）；genetic structure",
                "adj. 基因的（同根词 ___ / ___）；___ structure",
            ),
            ("burial", "n. 埋葬（动词 bury）；burial structures", "n. 埋葬（动词 ___）；___ structures"),
            ("robbers", "n. 盗贼（= thieves，动词 rob）", "n. 盗贼（= thieves，动词 ___）"),
            ("Stoicism", "n. 斯多葛学派；形容词 Stoic", "n. 斯多葛学派；形容词 ___"),
            ("unfolds", "v. 展开（原形 unfold，= develops / emerges）", "v. 展开（原形 ___，= develops / emerges）"),
            (
                "sheds",
                "搭配 shed light on = 阐明（= clarify / reveal）",
                "搭配 ___ light on = 阐明（= clarify / reveal）",
            ),
            ("thieves", "n. 盗贼（单数 thief → thieves，= robbers）", "n. 盗贼（单数 ___ → ___，= robbers）"),
            ("lorries", "n. 卡车（单数 lorry；美式 trucks）", "n. 卡车（单数 ___；美式 trucks）"),
            (
                "artefacts",
                "n. 人工制品（美式拼作 artifacts，= historical objects）",
                "n. 人工制品（美式拼作 ___，= historical objects）",
            ),
            ("stylised", "adj. 风格化的（美式 stylized，反义 realistic）", "adj. 风格化的（美式 ___，反义 realistic）"),
            (
                "worshipped",
                "v. 崇拜（原形 worship，美式 worshiped，= revered）",
                "v. 崇拜（原形 ___，美式 ___，= revered）",
            ),
            (
                "archaeologists",
                "n. 考古学家（学科 archaeology，形容词 archaeological，美式 archeologist）",
                "n. 考古学家（学科 ___，形容词 ___，美式 ___）",
            ),
            (
                "steep slope",
                "n. 陡坡（steep「陡峭的」↔ gradual，slope「斜坡」= incline / hillside）",
                "n. 陡坡（___「陡峭的」↔ gradual，___「斜坡」= incline / hillside）",
            ),
            (
                "deterred from",
                "v. 阻止（deter sb from doing = discourage sb from doing）",
                "v. 阻止（___ sb from doing = discourage sb from doing）",
            ),
            (
                "came about",
                "v. 发生（原形 come about，= happened；never came about）",
                "v. 发生（原形 ___ about，= happened；never ___）",
            ),
            (
                "edging down to",
                "小幅缓降至（原形 edge down to，反义 edge up to）",
                "小幅缓降至（原形 ___ down to，反义 ___ up to）",
            ),
            (
                "the number of",
                "……的数量（中心词是 number；切忌与 a number of 混淆）",
                "……的数量（中心词是 ___；切忌与 a ___ of 混淆）",
            ),
            (
                "symbiotic relationship",
                "n. 共生关系（symbiotic = 共生的，名词 symbiosis，= mutually dependent relationship）",
                "n. 共生关系（___ = 共生的，名词 ___，= mutually dependent ___）",
            ),
            (
                "decorate",
                "v. 装饰（= adorn / embellish，名词 decoration）；拆音节 de-co-rate（词根 decor，读 /ˈdekəreɪt/）",
                "v. 装饰（= adorn / embellish，名词 ___）；拆音节 ___（词根 ___，读 ___）",
            ),
            (
                "cemetery",
                "n. 墓地（= graveyard），注意拼写全为 e（ce-me-te-ry）",
                "n. 墓地（= graveyard），注意拼写全为 e（___）",
            ),
            (
                "apprenticeship",
                "n. 学徒期（词根 apprentice + -ship，拼写 ap-pren-tice-ship，finish an apprenticeship）",
                "n. 学徒期（词根 ___ + -ship，拼写 ___，finish an ___）",
            ),
            (
                "fragile",
                "adj. 易碎的（= delicate / vulnerable），英音读 /ˈfrædʒaɪl/",
                "adj. 易碎的（= delicate / vulnerable），英音读 ___",
            ),
            (
                "virtuous",
                "adj. 有美德的（名词 virtue，注意区分 virtual，发音 /ˈvɜːtʃuəs/）",
                "adj. 有美德的（名词 ___，注意区分 virtual，发音 ___）",
            ),
            (
                "astounding",
                "adj. 令人震惊的（= astonishing / remarkable，动词 astound）",
                "adj. 令人震惊的（= astonishing / remarkable，动词 ___）",
            ),
            (
                "deceased",
                "adj. 已故的（= dead / late；区分 diseased 与 decreased）",
                "adj. 已故的（= dead / late；区分 diseased 与 decreased）",
            ),
            (
                "capable machines",
                "注意形近词！capable = 有能力的（不是 capital「资本」）",
                "注意形近词！___ = 有能力的（不是 capital「资本」）",
            ),
            (
                "steel industry",
                "n. 钢铁工业（steel，注意与 steal 同音不同拼）",
                "n. 钢铁工业（___，注意与 steal 同音不同拼）",
            ),
            (
                "tributes",
                "n. 致敬（pay tribute to；注意勿混 distribute）",
                "n. 致敬（pay ___ to；注意勿混 distribute）",
            ),
            (
                "outlive",
                "v. 活得更久（out- + live，= outlast，同类 outweigh / outnumber）",
                "v. 活得更久（out- + ___，= outlast，同类 outweigh / outnumber）",
            ),
            (
                "underneath",
                "prep. 在下面（= beneath / under）；underneath their skin = under the skin",
                "prep. 在下面（= beneath / under）；___ their skin = under the skin",
            ),
            ("workforce", "n. 劳动力（= labour force / employees）", "n. 劳动力（= labour force / employees）"),
        ]
        for target, text, expected in cases:
            got = _cmd("clip-mask-spoiler", {"text": text, "target": target}, db_path)["masked"]
            assert got == expected, f"target={target!r}\n  got: {got!r}\n  exp: {expected!r}"

    def test_cloze_self_leak_masking_and_option_bank_mode_routing(self, tmp_path: Path) -> None:
        db_path = tmp_path / "cloze_and_option_bank.db"
        init_db(db_path)

        occ_id = _upsert(
            db_path,
            "occupation",
            "Workers may need to switch to a different occupation within 15 years, and all workers will adapt as their occupations evolve.",
            meaning="n. 职业（= job / profession）",
            skill="reading",
            source_test="剑16 Test 1 Passage 3",
        )["id"]
        occ_res = _cmd("clip-resolve-mode", {"id": occ_id}, db_path)
        assert occ_res["mode"] == "context_cloze" and occ_res["has_usable_cloze_context"] is True
        assert "occupations" not in occ_res["cloze"]["after"]
        assert "as their ___ evolve." in occ_res["cloze"]["after"]

        corp_id = _upsert(
            db_path,
            "corporate revolution",
            "Just as the industrial revolution changed farming, the corporate revolution enabled mass production.",
            meaning="n. 企业革命",
            skill="reading",
            source_test="剑16 Test 1 Passage 3",
        )["id"]
        corp_res = _cmd("clip-resolve-mode", {"id": corp_id}, db_path)
        assert corp_res["mode"] == "context_cloze" and "industrial revolution" in corp_res["cloze"]["before"]

        bank_id = _upsert(
            db_path,
            "modesty",
            "A opinions B confidence C view D modesty E problems F objectivity G fairness H experiences I range J reasons",
            meaning="n. 谦逊（形容词 modest = humble）",
            skill="reading",
            source_test="剑16 Test 2 Passage 3",
        )["id"]
        bank_res = _cmd("clip-resolve-mode", {"id": bank_id}, db_path)
        assert bank_res["has_usable_cloze_context"] is False and bank_res["mode"] == "audio_dictation"
        bank_legacy_muted = _cmd("clip-resolve-mode", {"id": bank_id, "is_muted": True}, db_path)
        assert bank_legacy_muted["has_usable_cloze_context"] is False and bank_legacy_muted["mode"] == "audio_dictation"

    def test_sprint_queue_prioritizes_high_medium_unrated_low_while_preserving_cooldown_and_spot_check(
        self, tmp_path: Path
    ) -> None:
        db_path = tmp_path / "priority_sprint_queue.db"
        init_db(db_path)

        with open_conn(db_path) as conn:
            conn.executemany(
                """
                INSERT INTO study_clips (
                    id, selected_text, context_sentence, priority, skill, source_test,
                    is_mastered, mastered_at, recall_streak, last_recalled_at, created_at, updated_at
                )
                VALUES (?, ?, ?, ?, 'reading', '剑16 Test 1 Passage 1', ?, ?, ?, ?, ?, ?);
                """,
                [
                    (
                        10,
                        "old_low_mastered",
                        "An old_low_mastered term.",
                        1,
                        1,
                        "2026-10-01 10:00:00",
                        3,
                        "2026-10-02 10:00:00",
                        "2026-10-01 10:00:00",
                        "2026-10-02 10:00:00",
                    ),
                    (
                        11,
                        "high_mastered",
                        "A high_mastered term.",
                        3,
                        1,
                        "2026-11-01 10:00:00",
                        3,
                        "2026-11-05 10:00:00",
                        "2026-11-01 10:00:00",
                        "2026-11-05 10:00:00",
                    ),
                    (
                        20,
                        "low_due_s2",
                        "A low_due_s2 jargon term.",
                        1,
                        0,
                        None,
                        2,
                        "2026-11-10 10:00:00",
                        "2026-11-30 09:50:00",
                        "2026-11-10 10:00:00",
                    ),
                    (
                        21,
                        "low_fresh",
                        "A low_fresh jargon term.",
                        1,
                        0,
                        None,
                        0,
                        None,
                        "2026-11-30 09:55:00",
                        "2026-11-30 09:55:00",
                    ),
                    (
                        22,
                        "unrated_fresh",
                        "An unrated_fresh clip.",
                        0,
                        0,
                        None,
                        0,
                        None,
                        "2026-11-29 10:00:00",
                        "2026-11-29 10:00:00",
                    ),
                    (
                        23,
                        "med_fresh",
                        "A med_fresh clip.",
                        2,
                        0,
                        None,
                        0,
                        None,
                        "2026-11-28 10:00:00",
                        "2026-11-28 10:00:00",
                    ),
                    (
                        24,
                        "med_due_s1",
                        "A med_due_s1 clip.",
                        2,
                        0,
                        None,
                        1,
                        "2026-11-25 10:00:00",
                        "2026-11-20 10:00:00",
                        "2026-11-25 10:00:00",
                    ),
                    (
                        25,
                        "high_fresh",
                        "A high_fresh clip.",
                        3,
                        0,
                        None,
                        0,
                        None,
                        "2026-11-15 10:00:00",
                        "2026-11-15 10:00:00",
                    ),
                    (
                        26,
                        "high_due_s1",
                        "A high_due_s1 clip.",
                        3,
                        0,
                        None,
                        1,
                        "2026-11-26 10:00:00",
                        "2026-11-14 10:00:00",
                        "2026-11-26 10:00:00",
                    ),
                    (
                        27,
                        "high_due_s2",
                        "A high_due_s2 clip.",
                        3,
                        0,
                        None,
                        2,
                        "2026-11-20 10:00:00",
                        "2026-11-13 10:00:00",
                        "2026-11-20 10:00:00",
                    ),
                    (
                        28,
                        "high_cooling",
                        "A high_cooling clip.",
                        3,
                        0,
                        None,
                        1,
                        "2026-11-29 10:00:00",
                        "2026-11-29 10:00:00",
                        "2026-11-29 10:00:00",
                    ),
                ],
            )
            conn.commit()

        now_str = "2026-11-30 10:00:00"
        expected_ids = [11, 10, 27, 26, 25, 24, 23, 22, 20, 21]
        q = _cmd("clip-sprint-queue", {"now": now_str, "max_count": 20}, db_path)
        assert [i["clip"]["id"] for i in q["items"]] == expected_ids
        assert q["items"][0]["is_long_term_spot_check"] is True
        assert q["items"][1]["is_long_term_spot_check"] is True
        assert [i["clip"]["priority"] for i in q["items"][2:]] == [3, 3, 3, 2, 2, 0, 1, 1]
        assert q["cooling_down_count"] == 1
        assert q["earliest_next_ready_days"] == 1
        assert q["ready_unmastered_count"] == 8

        q_early = _cmd("clip-sprint-queue", {"now": now_str, "max_count": 20, "include_early_cooldown": True}, db_path)
        assert [i["clip"]["id"] for i in q_early["items"]] == [*expected_ids, 28]
        assert q_early["items"][-1]["is_early_cooldown_practice"] is True

        q_cli = _cli(["clip-sprint-queue", "--db", str(db_path), "--now", now_str, "--max-count", "20"], db_path)
        assert [i["clip"]["id"] for i in q_cli["items"]] == expected_ids

    def test_sprint_single_algorithm_no_mute_and_desktop_menu_gutter_contract(self, tmp_path: Path) -> None:
        consolidation_src = (APP_SOURCES / "Data" / "StudyClipConsolidation.swift").read_text(encoding="utf-8")
        assert "ConsolidationModePreference" not in consolidation_src
        resolve_body = extract_method_body(
            consolidation_src, r"public static func resolveMode\s*\(\s*for\s+clip\s*:\s*StudyClip\s*\)[^{]*\{"
        )
        assert "isMuted" not in resolve_body
        assert "preference" not in resolve_body
        assert "switch clip.skill {" in resolve_body

        sprint_src = (VIEWS_DIR / "Clips" / "ClipConsolidationSprintView.swift").read_text(encoding="utf-8")
        for forbidden in (
            "sprintModePreference",
            "sprintMuted",
            "modePreferenceRaw",
            "modePreference",
            "isMuted",
            "clips-sprint-settings-menu",
            "m7:mode",
            "m7:mute",
            "静音",
            "高频优先",
            "按权重优先",
            "mode_pref",
        ):
            assert forbidden not in sprint_src, f"ClipConsolidationSprintView must not retain {forbidden!r}"

        toolbar_body = extract_method_body(sprint_src, r"private var sprintToolbar\s*:\s*some\s+View\s*\{")
        assert 'debugId: "clips-sprint-accent-menu"' not in toolbar_body
        assert "DesktopMenuButton(" not in toolbar_body
        assert "DesktopMenuIconButton(" not in toolbar_body
        assert "accentMenuGroup(" not in toolbar_body

        menu_builders_src = (VIEWS_DIR / "Clips" / "ClipsMenuBuilders.swift").read_text(encoding="utf-8")
        assert "static func accentOptionItems(" not in menu_builders_src
        assert "static func accentMenuGroup(" not in menu_builders_src

        menu_model_src = (VIEWS_DIR / "DesignSystem" / "DesktopMenu" / "DesktopMenuModel.swift").read_text(
            encoding="utf-8"
        )
        init_body = extract_method_body(menu_model_src, r"init\s*\(\s*nodes\s*:\s*\[DesktopMenuNode\]\s*\)\s*\{")
        assert "anyCheck = true" not in init_body, "Unchecked .toggle rows must not force a leading check gutter"
        assert "anyCheck = anyCheck || row.isChecked" in init_body
        assert "static func rowLeadingPadding(hasCheckGutter: Bool) -> CGFloat" in menu_model_src
        assert "compactMinWidth" in menu_model_src

        menu_view_src = (VIEWS_DIR / "DesignSystem" / "DesktopMenu" / "DesktopMenuView.swift").read_text(
            encoding="utf-8"
        )
        row_body = extract_method_body(
            menu_view_src, r"private func rowView\s*\(\s*for\s+row\s*:\s*DesktopMenuRowModel\s*\)[^{]*\{"
        )
        assert "if state.model.needsCheckGutter {" in row_body
        assert "DesktopMenuLevelModel.rowLeadingPadding(hasCheckGutter: state.model.needsCheckGutter)" in row_body

        swift_probe = r"""
import AppKit
import Foundation
import IELTSData
import IELTSViews

@main
struct DesktopMenuGutterProbe {
    @MainActor
    static func main() {
        _ = NSApplication.shared
        GeistFontRegistry.registerIfNeeded()
        let window = NSWindow(
            contentRect: NSRect(x: 100, y: 100, width: 800, height: 600),
            styleMask: [.titled], backing: .buffered, defer: false
        )
        let anchor = NSView(frame: NSRect(x: 600, y: 500, width: 64, height: 32))
        window.contentView?.addSubview(anchor)

        func measureLogicalWidth(_ nodes: [DesktopMenuNode]) -> CGFloat {
            DesktopMenuManager.shared.openMenu(triggerId: UUID(), nodes: nodes, triggerView: anchor, alignment: .trailing)
            let w = (DesktopMenuManager.shared.activePanelWindows.first?.frame.width ?? 0) - 56
            DesktopMenuManager.shared.closeActiveMenu(animated: false)
            return w
        }

        let wideTitle = "LongToggleRowSampleTitleForGutter"
        let offW = measureLogicalWidth([.toggle(id: "t", title: wideTitle, isOn: false, action: {})])
        let onW = measureLogicalWidth([.toggle(id: "t", title: wideTitle, isOn: true, action: {})])
        guard abs((onW - offW) - 16.0) < 0.5 else {
            fputs("Expected checked toggle gutter delta == 16, got off=\(offW) on=\(onW)\n", stderr)
            exit(1)
        }

        let accentW = measureLogicalWidth([
            .item(id: "uk", title: "英音", isSelected: true, action: {}),
            .item(id: "us", title: "美音", isSelected: false, action: {}),
            .item(id: "au", title: "澳音", isSelected: false, action: {}),
        ])
        guard abs(accentW - 112.0) < 0.5 else {
            fputs("Expected compact 1-level accent menu width == 112, got \(accentW)\n", stderr)
            exit(2)
        }

        let submenuW = measureLogicalWidth([
            .submenu(id: "accent", title: "口音", trailingText: "英音", children: [
                .item(id: "uk", title: "英音", isSelected: true, action: {}),
                .item(id: "us", title: "美音", isSelected: false, action: {}),
            ]),
        ])
        guard abs(submenuW - 168.0) < 0.5 else {
            fputs("Expected standard submenu width == 168, got \(submenuW)\n", stderr)
            exit(3)
        }
        print("OK")
    }
}
"""
        stdout = compile_and_run_swift(
            tmp_path,
            "desktop_menu_gutter_probe",
            swift_probe,
            modules=("IELTSViews", "IELTSWeb", "IELTSData"),
            frameworks=("WebKit", "AppKit", "AVFoundation", "CoreText", "SwiftUI"),
            parse_as_library=True,
            symlink_views_bundle=True,
            compile_timeout=60.0,
            run_timeout=30.0,
        )
        assert stdout.strip().splitlines()[-1] == "OK"


class TestDashboardFourSkillDiagnostics:
    def test_empty_database_defaults_weakest_skill_to_listening_with_empty_breakdowns(self, tmp_path: Path) -> None:
        db_path = tmp_path / "empty_ielts.db"
        init_db(db_path)

        diag = _cmd("dashboard-diagnostics", {}, db_path)
        assert diag["weakest_skill"] == "listening"
        assert diag["listening_errors"] == []
        assert diag["reading_errors"] == []
        assert diag["writing_criteria"]["graded_count"] == 0
        assert diag["speaking_criteria"]["session_count"] == 0
        assert diag["recent_speaking"] == []

    def test_four_skill_dataset_computes_accurate_breakdowns_and_ignores_ungraded_essays(self, tmp_path: Path) -> None:
        db_path = tmp_path / "four_skill.db"
        _seed_four_skill_database(
            db_path, json.loads((FIXTURES_DIR / "dashboard_four_skill_seed.json").read_text(encoding="utf-8"))
        )

        diag = _cmd("dashboard-diagnostics", {}, db_path)
        assert diag["weakest_skill"] == "listening"

        l_errors = diag["listening_errors"]
        assert [(e["error_type"], e["count"]) for e in l_errors] == [
            ("lost_track", 5),
            ("distractor_trap", 4),
            ("spelling_form", 3),
            ("paraphrase_miss", 2),
        ]
        for err, exp_pct in zip(l_errors, (5 / 15, 4 / 15, 3 / 15, 2 / 15), strict=True):
            assert err["percentage"] == pytest.approx(exp_pct, abs=0.01)

        l_parts = {p["part"]: p for p in diag["listening_parts"]}
        assert set(l_parts.keys()) == {1, 2, 3, 4}
        for part, acc in ((1, 0.9), (2, 0.6), (3, 0.5), (4, 0.5)):
            assert l_parts[part]["total"] == 10 and l_parts[part]["accuracy"] == pytest.approx(acc, abs=1e-4)

        r_errors = diag["reading_errors"]
        assert [(e["error_type"], e["count"]) for e in r_errors] == [
            ("tfng_logic", 4),
            ("paraphrase_miss", 3),
            ("locator_miss", 2),
            ("long_sentence", 1),
        ]
        for err, exp_pct in zip(r_errors, (0.4, 0.3, 0.2, 0.1), strict=True):
            assert err["percentage"] == pytest.approx(exp_pct, abs=0.01)

        r_passages = {p["part"]: p for p in diag["reading_passages"]}
        assert set(r_passages.keys()) == {1, 2, 3}
        for part, total, acc in ((1, 13, 11 / 13), (2, 13, 10 / 13), (3, 14, 9 / 14)):
            assert r_passages[part]["total"] == total
            assert r_passages[part]["accuracy"] == pytest.approx(acc, abs=1e-4)

        w_crit = diag["writing_criteria"]
        assert w_crit["graded_count"] == 2
        for k, v in (("tr", 5.5), ("cc", 6.5), ("lr", 6.5), ("gra", 5.5)):
            assert w_crit[k] == pytest.approx(v, abs=1e-4)

        w_tasks = {t["task_type"]: t for t in diag["writing_tasks"]}
        assert set(w_tasks.keys()) == {"task1", "task2"}
        assert w_tasks["task1"]["count"] == 1
        assert w_tasks["task1"]["average_band"] == pytest.approx(6.5, abs=1e-4)
        assert w_tasks["task2"]["count"] == 1
        assert w_tasks["task2"]["average_band"] == pytest.approx(6.0, abs=1e-4)

        s_crit = diag["speaking_criteria"]
        assert s_crit["session_count"] == 6
        for k, v in (("fc", 6.0), ("lr", 5.5), ("gra", 5.5), ("p", 6.0)):
            assert s_crit[k] == pytest.approx(v, abs=1e-4)

        recent_s = diag["recent_speaking"]
        assert [s["practiced_date"] for s in recent_s] == [f"2026-12-0{d}" for d in range(2, 7)]
        assert recent_s[0]["topic_title"] == "Urban Green Spaces"
        assert recent_s[0]["band_overall"] == pytest.approx(6.5, abs=1e-4)
        assert recent_s[-1]["topic_title"] == "Lifelong Skill Learning"
        assert recent_s[-1]["band_overall"] == pytest.approx(7.0, abs=1e-4)

    def test_reading_diagnostics_caps_at_top_four_and_includes_guessed_lucky_items(self, tmp_path: Path) -> None:
        db_path = tmp_path / "reading_top4.db"
        init_db(db_path)

        spec = (
            [(1, 0, 0, "tfng_logic")] * 5
            + [(2, 1, 1, "guessed_lucky")] * 4
            + [(2, 0, 0, "paraphrase_miss")] * 3
            + [(3, 0, 0, "detail_trap")] * 2
            + [(3, 0, 0, "time_out")]
        )
        with open_conn(db_path) as conn:
            log_id = conn.execute(
                "INSERT INTO practice_logs (practiced_date, skill, test_name, raw_score, "
                "band_score) VALUES ('2026-12-07', 'reading', '剑18 Test 4', 28, 6.5);"
            ).lastrowid
            conn.executemany(
                "INSERT INTO question_items (log_id, q_num, part, user_answer, correct_answer, is_correct, "
                "is_guessed, auto_error_type, agy_error_type) VALUES (?, ?, ?, ?, 'TRUE', ?, ?, ?, '');",
                [
                    (log_id, q, part, "TRUE" if ok else "FALSE", ok, guessed, err)
                    for q, (part, ok, guessed, err) in enumerate(spec, 1)
                ],
            )
            conn.commit()

        r_errors = _cmd("dashboard-diagnostics", {}, db_path)["reading_errors"]
        assert [(e["error_type"], e["count"]) for e in r_errors] == [
            ("tfng_logic", 5),
            ("guessed_lucky", 4),
            ("paraphrase_miss", 3),
            ("detail_trap", 2),
        ]

    def test_weakest_skill_selects_lowest_active_skill_across_partial_and_full_profiles(self, tmp_path: Path) -> None:
        cases = [
            (
                "partial.db",
                [
                    ("2026-12-01", "reading", "剑18 Test 1", 7.5),
                    ("2026-12-02", "writing", "剑18 Test 1 Task 1", 5.5),
                    ("2026-12-02", "writing", "剑18 Test 1 Task 2", 5.5),
                ],
                "writing",
            ),
            (
                "speaking_low.db",
                [
                    ("2026-12-01", "listening", "剑18 Test 1", 7.0),
                    ("2026-12-01", "reading", "剑18 Test 1", 7.5),
                    ("2026-12-01", "writing", "剑18 Test 1", 6.5),
                    ("2026-12-01", "speaking", "Urban Parks", 5.5),
                ],
                "speaking",
            ),
            (
                "reading_low.db",
                [
                    ("2026-12-01", "listening", "剑18 Test 1", 7.0),
                    ("2026-12-01", "reading", "剑18 Test 1", 5.5),
                    ("2026-12-01", "writing", "剑18 Test 1", 6.5),
                    ("2026-12-01", "speaking", "Urban Parks", 6.5),
                ],
                "reading",
            ),
        ]
        for fname, rows, expected in cases:
            db = tmp_path / fname
            init_db(db)
            with open_conn(db) as conn:
                for dt, skill, name, band in rows:
                    if skill in ("listening", "reading"):
                        conn.execute(
                            "INSERT INTO practice_logs (practiced_date, skill, test_name, band_score) VALUES (?, ?, ?, ?);",
                            (dt, skill, name, band),
                        )
                    elif skill == "writing":
                        if "Task 1" in name or "Task 2" in name:
                            tt = "task1" if "Task 1" in name else "task2"
                            conn.execute(
                                "INSERT INTO writing_submissions (practiced_date, task_type, test_name, prompt_text, "
                                "essay_text, word_count, status, band_overall) VALUES (?, ?, ?, 'P', 'E', 200, 'graded', ?);",
                                (dt, tt, name, band),
                            )
                        else:
                            for tt, suffix in (("task1", "Task 1"), ("task2", "Task 2")):
                                conn.execute(
                                    "INSERT INTO writing_submissions (practiced_date, task_type, test_name, prompt_text, "
                                    "essay_text, word_count, status, band_overall) VALUES (?, ?, ?, 'P', 'E', 200, 'graded', ?);",
                                    (dt, tt, f"{name} {suffix}", band),
                                )
                    else:
                        conn.execute(
                            "INSERT INTO speaking_sessions (practiced_date, topic_title, part_scope, status, band_overall, "
                            "fc_score, lr_score, gra_score, p_score) VALUES (?, ?, 'full', 'graded', ?, ?, ?, ?, ?);",
                            (dt, name, band, band, band, band, band),
                        )
                conn.commit()
            assert _cmd("dashboard-diagnostics", {}, db)["weakest_skill"] == expected


class TestCaptureFingerprintLookup:
    def test_fingerprint_lookup_detects_practice_and_writing_records_and_ignores_empty_key(
        self, tmp_path: Path
    ) -> None:
        db_path = tmp_path / "fingerprints.db"
        init_db(db_path)

        with open_conn(db_path) as conn:
            conn.execute(
                """
                INSERT INTO practice_logs (practiced_date, skill, test_name, raw_score, band_score, capture_fingerprint)
                VALUES ('2026-12-03', 'listening', '剑18 Test 1', 25, 6.0, 'koolearn:result:9981'),
                       ('2026-12-03', 'reading', '剑18 Test 2', 30, 7.0, '');
                """
            )
            conn.execute(
                """
                INSERT INTO writing_submissions (practiced_date, task_type, test_name, prompt_text, essay_text, word_count, status, capture_fingerprint)
                VALUES ('2026-12-03', 'task2', '剑18 Test 2 Task 2', 'Prompt', 'Essay body', 260, 'submitted', 'koolearn:writing:note-4412'),
                       ('2026-12-03', 'task1', '剑18 Test 1 Task 1', 'Chart prompt', 'Chart essay', 160, 'submitted', '');
                """
            )
            conn.commit()

        for fp, exists in [
            ("koolearn:result:9981", True),
            ("koolearn:writing:note-4412", True),
            ("koolearn:result:never-seen", False),
            ("", False),
        ]:
            assert _cmd("capture-fingerprint-exists", {"fingerprint": fp}, db_path) == {"exists": exists}

    def test_saving_duplicate_capture_fingerprint_merges_in_place_and_preserves_agy_diagnosis(
        self, tmp_path: Path
    ) -> None:
        db_path = tmp_path / "merge_captures.db"
        init_db(db_path)

        payload_first = {
            "source_url": "https://liuxue.koolearn.com/ielts/read/result/?id=4217&test=90002001",
            "page_title": "剑16 Test 1 Passage 1",
            "skill_hint": "reading",
            "source_fingerprint": "koolearn:reading:result:90002001",
            "dom": {"title": "剑16 Test 1 Passage 1"},
            "network_cache": [
                {
                    "url": "https://liuxue.koolearn.com/api/read/report?testResultId=90002001",
                    "method": "GET",
                    "status": 200,
                    "body": {
                        "code": 0,
                        "data": {
                            "paperName": "剑16 Test 1 Passage 1",
                            "skill": "reading",
                            "questions": [
                                {
                                    "q_num": 1,
                                    "part": 1,
                                    "correct_answer": "FALSE",
                                    "user_answer": "FALSE",
                                    "is_correct": True,
                                    "is_guessed": False,
                                },
                                {
                                    "q_num": 2,
                                    "part": 1,
                                    "correct_answer": "game",
                                    "user_answer": "agile",
                                    "is_correct": False,
                                    "is_guessed": False,
                                },
                            ],
                        },
                    },
                }
            ],
        }
        first_res = _cmd("save-capture", payload_first, db_path)
        assert first_res["mode"] == "objective"
        first_id = first_res["id"]

        with open_conn(db_path) as conn:
            conn.execute(
                "UPDATE question_items "
                "SET agy_error_type = 'paraphrase_miss', agy_diagnosis = '错过 similar to 与 appeared to be 同义替换' "
                "WHERE log_id = ? AND q_num = 2;",
                (first_id,),
            )
            conn.commit()

        payload_second = copy.deepcopy(payload_first)
        payload_second["network_cache"][0]["body"]["data"]["questions"][0]["is_guessed"] = True
        assert _cmd("save-capture", payload_second, db_path)["id"] == first_id

        payload_other = copy.deepcopy(payload_first)
        payload_other["source_fingerprint"] = "koolearn:reading:result:90002009"
        assert _cmd("save-capture", payload_other, db_path)["id"] != first_id

        with open_conn(db_path) as conn:
            assert conn.execute("SELECT COUNT(*) FROM practice_logs;").fetchone()[0] == 2
            assert conn.execute(
                "SELECT is_guessed, auto_error_type FROM question_items WHERE log_id = ? AND q_num = 1;",
                (first_id,),
            ).fetchone() == (1, "guessed_lucky")
            assert conn.execute(
                "SELECT agy_error_type, agy_diagnosis FROM question_items WHERE log_id = ? AND q_num = 2;",
                (first_id,),
            ).fetchone() == ("paraphrase_miss", "错过 similar to 与 appeared to be 同义替换")


class TestClipMeaningRoutingContract:
    def test_selection_clip_draft_and_database_manager_forward_meaning_independently(self, tmp_path: Path) -> None:
        models_src = (APP_SOURCES / "Data" / "Models.swift").read_text(encoding="utf-8")
        draft_body = extract_method_body(models_src, r"public struct SelectionClipDraft\b[^{]*\{")
        for tok in (
            "public var meaning: String",
            'meaning: String = ""',
            'decodeIfPresent(String.self, forKey: .meaning) ?? ""',
        ):
            assert tok in draft_body

        db_src = (APP_SOURCES / "Data" / "DatabaseManager.swift").read_text(encoding="utf-8")
        upsert_body = extract_method_body(
            db_src, r"public func upsertStudyClip\s*\(\s*_\s+draft\s*:\s*SelectionClipDraft\s*\)[^{]*\{"
        )
        assert "note: draft.note" in upsert_body and "meaning: draft.meaning" in upsert_body

        db_path = tmp_path / "meaning_routing.db"
        init_db(db_path)
        sentence = "In several parts of the world, a growing number of residents are keen to uncover the historical background of their homes."
        hint = "热衷于发掘……的历史背景（同义替换 become interested in finding out about the history of）"
        meta = {"skill": "writing", "source_test": "剑16 Test 1 Task 2"}

        first = _upsert(
            db_path,
            "keen to uncover the historical background",
            sentence,
            highlight_start=66,
            highlight_end=107,
            note="",
            meaning=hint,
            **meta,
        )
        assert first["inserted"] is True and (first["clip"]["note"], first["clip"]["meaning"]) == ("", hint)

        with_note = _upsert(
            db_path, "keen to uncover the historical background", sentence, note="大作文开头段可用", meaning="", **meta
        )
        assert with_note["inserted"] is False
        assert with_note["id"] == first["id"]
        assert with_note["clip"]["note"] == "大作文开头段可用"
        assert with_note["clip"]["meaning"] == hint

        enriched_hint = f"{hint}；搭配 be keen to do sth."
        reclipped = _upsert(
            db_path, "keen to uncover the historical background", sentence, note="", meaning=enriched_hint, **meta
        )
        assert reclipped["inserted"] is False
        assert reclipped["id"] == first["id"]
        assert reclipped["clip"]["note"] == "大作文开头段可用"
        assert reclipped["clip"]["meaning"] == enriched_hint

    def test_review_selection_payload_and_overlay_route_hints_to_meaning_never_user_note(self) -> None:
        text_view_src = (VIEWS_DIR / "Shared" / "Text" / "ReviewSelectableTextView.swift").read_text(encoding="utf-8")
        payload_body = extract_method_body(text_view_src, r"public struct ReviewClipSelectionPayload\b[^{]*\{")
        assert 'noteHint: String = ""' in payload_body

        to_draft_body = extract_method_body(payload_body, r"public func toSelectionClipDraft\s*\([^{]*\{")
        assert 'note: ""' in to_draft_body
        assert "note: noteHint" not in to_draft_body
        assert "meaning: noteHint" in to_draft_body

        decorate_body = extract_method_body(
            text_view_src, r"private static func decorateAttributedStringWithRanges\s*\([^{]*\{"
        )
        assert ".toolTip" not in decorate_body

        tracking_body = extract_method_body(text_view_src, r"public override func updateTrackingAreas\s*\(\s*\)[^{]*\{")
        for tok in (
            "guard !clippableRanges.isEmpty else { return }",
            ".mouseMoved",
            ".mouseEnteredAndExited",
            ".inVisibleRect",
        ):
            assert tok in tracking_body
        for tok in (
            "hoverSink.handleClippableTargetHover(",
            "hoverSink?.handleClippableTargetHoverExit(",
            "hoverSink.handleClippableTargetClick(",
            "dismissHoverPreviewIfNeeded(reason: .dragSelectionStart)",
            "dismissHoverPreviewIfNeeded(reason: .contextMenu)",
        ):
            assert tok in text_view_src

        overlay_src = (VIEWS_DIR / "Shared" / "SelectionClipHostOverlay.swift").read_text(encoding="utf-8")
        for tok in (
            "public final class SelectionClipHostBox: ObservableObject",
            "extension SelectionClipHostController: ReviewClipHoverSink",
            "hoverOpenDelayNs",
            "hoverTargetExitGraceNs",
            "hoverPopoverExitGraceNs",
            "setPointerInsidePopover(",
            "pinActiveDraft()",
            "NSWindow.didResignKeyNotification",
            "NSScrollView.willStartLiveScrollNotification",
            "SelectionPopoverPlacement.estimatedHeight(for: draft)",
            "controller.setPointerInsidePopover(isInside)",
        ):
            assert tok in overlay_src

        present_body = extract_method_body(overlay_src, r"public func present\s*\([^{]*\{")
        present_code = "\n".join(ln for ln in present_body.splitlines() if not ln.lstrip().startswith("//"))
        assert "draft?.meaning" not in present_code
        assert "draft.meaning" not in present_code
        assert "draft.note" in present_code

        save_body = extract_method_body(overlay_src, r"public func save\s*\([^{]*\{")
        assert "note: resolvedNote," in save_body and "meaning: resolvedMeaning," in save_body

        popover_src = (VIEWS_DIR / "Shared" / "SelectionClipPopoverView.swift").read_text(encoding="utf-8")
        for tok in (
            "static func estimatedHeight(for draft: SelectionClipDraft)",
            "draft.meaning",
            "Text(trimmedMeaning)",
            "text: $note",
            "isAlreadyClipped",
            "DSSecondaryButton(",
            "onPinInteraction?()",
        ):
            assert tok in popover_src

        for review_rel in ("WritingReviewView.swift", "SpeakingReviewView.swift"):
            review_src = (VIEWS_DIR / "Review" / review_rel).read_text(encoding="utf-8")
            assert "SelectionClipHostBox()" in review_src
            assert "clipTargetContext: ReviewClipTargetContext(" in review_src
            for absent in (
                "@StateObject private var leftClipController = SelectionClipHostController()",
                "@StateObject private var rightClipController = SelectionClipHostController()",
                "@State private var lastPresentedClipText",
            ):
                assert absent not in review_src

        draft_calls = 0
        for swift_file in sorted(APP_SOURCES.rglob("*.swift")):
            content = swift_file.read_text(encoding="utf-8")
            for match in re.finditer(r"SelectionClipDraft\s*\(", content):
                draft_calls += 1
                depth, end_idx = 0, match.end() - 1
                for idx in range(match.end() - 1, len(content)):
                    depth += 1 if content[idx] == "(" else (-1 if content[idx] == ")" else 0)
                    if depth == 0:
                        end_idx = idx
                        break
                note_arg = re.search(r"\bnote\s*:\s*([^,\n)]+)", content[match.end() : end_idx])
                assert note_arg is None or note_arg.group(1).strip() == '""', (
                    f"{swift_file.relative_to(REPO_ROOT)} pre-fills SelectionClipDraft.note with {note_arg.group(1).strip()!r}"
                )
        assert draft_calls >= 6, f"Expected >= 6 SelectionClipDraft call sites, found {draft_calls}"


class TestClipsStage1UIPolishContracts:
    def test_clips_views_cover_self_explanatory_readiness_origin_and_dynamic_shortcuts(self) -> None:
        clips_dir = VIEWS_DIR / "Clips"
        tokens_src = (clips_dir / "ClipsVisualTokens.swift").read_text(encoding="utf-8")
        detail_src = (clips_dir / "ClipDetailPaneView.swift").read_text(encoding="utf-8")
        headword_src = (clips_dir / "ClipHeadwordBlock.swift").read_text(encoding="utf-8")
        sprint_src = (clips_dir / "ClipConsolidationSprintView.swift").read_text(encoding="utf-8")
        vocab_src = (clips_dir / "VocabClipsView.swift").read_text(encoding="utf-8")
        lexicon_src = (clips_dir / "ClipLexiconServices.swift").read_text(encoding="utf-8")
        note_editor_src = (clips_dir / "ClipsNoteEditor.swift").read_text(encoding="utf-8")

        for tok in (
            "enum ClipConsolidationReadiness",
            "case masteredSpotCheckDue(days: Int)",
            "case readyForNextStep(streak: Int)",
            "case coolingDown(streak: Int, remainingDays: Int)",
            "enum ClipsShortcutText",
            "func originDisplayText(for clip: StudyClip)",
            "func hasSpeakableContent(_ text: String)",
        ):
            assert tok in tokens_src
        assert "func shortDateLabel(" not in tokens_src

        for tok in (
            "ClipConsolidationReadiness.evaluate(for: clip)",
            "ClipsHelpers.originDisplayText(for: clip)",
            "private var moreActionsButton: some View",
            "private func meaningSection(",
            "private var noteStatusTrailingView: some View",
            "noteSaveSuccessToken",
            "noteFlusher.clearFailedDraft(for: loadedClipId)",
            "geo.size.width < 520 ? DS.Space.splitInset : DS.Space.pageInset",
        ):
            assert tok in detail_src

        for forbidden_dup in ("masteryToggleButton", "标记已掌握", "重置巩固进度"):
            assert forbidden_dup not in detail_src
        header_row_body = extract_method_body(detail_src, r"private func headerRow\b[^{]*\{")
        assert "extraActions: { moreActionsButton }" in header_row_body
        assert "onPlayAudio:" in header_row_body
        full_sentence_body = extract_method_body(detail_src, r"private func fullSentenceHeaderAndBody\b[^{]*\{")
        assert "moreActionsButton" in full_sentence_body
        assert ".volumeHigh" in full_sentence_body
        assert ".rotateRight" not in full_sentence_body
        assert ".tickCircle" not in full_sentence_body

        menu_builders_src = (clips_dir / "ClipsMenuBuilders.swift").read_text(encoding="utf-8")
        action_menu_body = extract_method_body(menu_builders_src, r"enum ClipActionMenuBuilder\s*\{")
        for forbidden_speak in (
            "朗读",
            "m6:speak",
            "onPlayTerm",
            "onPlaySentence",
            "isFullSentence",
            "hasContextSentence",
        ):
            assert forbidden_speak not in action_menu_body
        for expected_menu_tok in (
            '"m6:priority"',
            '"权重"',
            '"m6:master"',
            '"标记已掌握"',
            '"m6:reset"',
            '"重置巩固进度"',
            '"m6:delete"',
            '"删除"',
        ):
            assert expected_menu_tok in action_menu_body

        callback_box_body = extract_method_body(vocab_src, r"private final class ClipsBrowseCallbackBox\s*\{")
        assert "onPlayTerm" not in callback_box_body
        assert "onPlaySentence" not in callback_box_body

        for forbidden_lifecycle in ("lifecycleFooter", "收录于", "上次复验", "掌握于"):
            assert forbidden_lifecycle not in detail_src

        assert "if text.isEmpty && !isFocused {" in note_editor_src
        assert ".foregroundStyle(DS.Color.inkSecondary.opacity(DS.Color.disabledOpacity))" in note_editor_src

        for forbidden_note_hint in ("⌘↩ 完成", "⌘↩ 保存"):
            assert forbidden_note_hint not in detail_src
            assert forbidden_note_hint not in sprint_src
        note_status_body = extract_method_body(detail_src, r"private var noteStatusTrailingView:\s*some View\s*\{")
        assert "isNoteFocused" not in note_status_body
        for status_tok in ('"保存中…"', '"已保存"', '"待保存"', "EmptyView()"):
            assert status_tok in note_status_body

        assert "ViewThatFits(in: .horizontal)" in headword_src
        assert "isAudioUnavailable ? .volumeSlash : .volumeHigh" in headword_src
        assert "isFullSentence || highlightedSentence.characters.isEmpty" in headword_src

        for tok in (
            "enum ClipPhoneticLookupState",
            "func cachedLookup(for term: String, accent: ClipSpeechAccent)",
            "@Published private(set) var isVoiceAvailable = true",
            "var onUnavailable: ((String) -> Void)?",
        ):
            assert tok in lexicon_src

        for tok in (
            "private func sprintContextChips(for item: SprintQueueItem)",
            "private func outcomeSummary(for item: SprintQueueItem, transition: RecallTransitionResult)",
            "minHeight: 340, alignment: .topLeading",
            "sprintInlineError",
            "card.quickNoteError",
            "guard isActive, speechPlayer.isVoiceAvailable",
            "prefs.matches(.lookupDictionary, event: event)",
            "prefs.matches(.editNote, event: event)",
        ):
            assert tok in sprint_src
        for forbidden_legend in ("shortcutLegend", "promptingShortcutLegend", "revealedShortcutLegend"):
            assert forbidden_legend not in sprint_src

        for tok in (
            "private struct ClipsEmptyStateView: View",
            "private func listFilterSummaryRow(visibleCount: Int)",
            "private var consolidateButtonTooltip: String",
            "private var inlineErrorBanner: BrowseInlineError?",
            "mutationSequence == context.sequence",
            "listScrollAnchor",
            "词句本还是空的",
            "未找到匹配词句",
            "词句已全部掌握",
        ):
            assert tok in vocab_src

    def test_clips_views_respect_reduce_motion_and_stay_comment_free(self) -> None:
        clips_dir = VIEWS_DIR / "Clips"
        for swift_file in sorted(clips_dir.glob("*.swift")):
            raw = swift_file.read_text(encoding="utf-8")
            assert "//" not in raw and "/*" not in raw, f"{swift_file.name} should remain clean and comment-free"
        for name in (
            "VocabClipsView.swift",
            "ClipDetailPaneView.swift",
            "ClipConsolidationSprintView.swift",
            "ClipsNoteEditor.swift",
        ):
            src = (clips_dir / name).read_text(encoding="utf-8")
            assert "@Environment(\\.accessibilityReduceMotion)" in src, f"{name} must observe accessibilityReduceMotion"


class TestClipsStage3ViewPerfContracts:
    def test_note_editor_reuses_main_actor_textkit_sizer_and_registered_cache(self) -> None:
        src = (VIEWS_DIR / "Clips" / "ClipsNoteEditor.swift").read_text(encoding="utf-8")
        for tok in (
            "final class ClipsNoteTextSizer",
            "static let shared = ClipsNoteTextSizer()",
            "private let storage = NSTextStorage()",
            "private let layoutManager = NSLayoutManager()",
            "private let container = NSTextContainer(",
            'BoundedValueCache<MeasureKey, CGFloat>(countLimit: 128, label: "ClipsNoteTextSizer")',
            "func sizeThatFits(_ proposal: ProposedViewSize, nsView: NSScrollView, context: Context)",
            "ClipsNoteTextSizer.shared.measureHeight(",
        ):
            assert tok in src
        assert ".opacity(0)" not in src

    def test_vocab_clips_isolates_subviews_uses_stable_callback_box_and_coalesces_search(self) -> None:
        src = (VIEWS_DIR / "Clips" / "VocabClipsView.swift").read_text(encoding="utf-8")
        for tok in (
            "private final class ClipsBrowseCallbackBox",
            "lazy var itemActions: ClipItemActions",
            "private struct ClipsBrowseToolbarView: View, Equatable",
            "private struct ClipsListPaneView<EmptyContent: View>: View",
            "private struct ClipDetailPlaybackHost: View",
            "lhs.callbacks === rhs.callbacks",
            "searchBlob: String",
            "searchCoalesceTask",
            "appliedSearchQuery",
            'isSearchEmptyInSplit ? appliedSearchQuery : ""',
        ):
            assert tok in src
        for method in (
            r"private func suspendBrowseInteractions\s*\(\s*\)\s*\{",
            r"private func recomputeFilteredRows\s*\([^{]*\{",
        ):
            assert "cancelSearchCoalesce()" in extract_method_body(src, method)


class TestClipsStage2ObservabilityWiringContracts:
    def test_clips_browse_and_sprint_wire_stage2_observability_apis_cleanly(self) -> None:
        vocab_src = (VIEWS_DIR / "Clips" / "VocabClipsView.swift").read_text(encoding="utf-8")
        sprint_src = (VIEWS_DIR / "Clips" / "ClipConsolidationSprintView.swift").read_text(encoding="utf-8")
        detail_src = (VIEWS_DIR / "Clips" / "ClipDetailPaneView.swift").read_text(encoding="utf-8")

        for tok in (
            "private final class ClipsBrowseObsBox",
            "recordScreenImpression(",
            "recordFunnelTransition(",
            "recordOptimisticUpdate(",
            "recordEdgeState(",
            "recordErrorAndRecovery(",
            "recordViewRender(",
            'view: "VocabClipsView.filter"',
            "minThresholdMs: 16.0",
            'detail: "speech_voice_unavailable"',
        ):
            assert tok in vocab_src
        assert "ObservableObject" not in vocab_src.split("private final class ClipsBrowseObsBox", 1)[1].split("{", 1)[0]

        for tok in (
            "recordScreenImpression(",
            "recordFunnelTransition(",
            "recordOptimisticUpdate(",
            "recordEdgeState(",
            "recordErrorAndRecovery(",
            'trigger: "sprint_completed"',
            'action: "sprint_quick_note"',
        ):
            assert tok in sprint_src

        assert "onNoteErrorRecovery?(.retry, errorMessage)" in detail_src
        assert "onNoteErrorRecovery?(.dismiss, errorMessage)" in detail_src


class TestClipsNoteEditorFocusRuntime:
    def test_note_editor_outside_click_monitor_blurs_and_cleans_up_runtime(self, tmp_path: Path) -> None:
        swift_probe = r"""
import AppKit
import Foundation
import IELTSViews

@main
struct NoteEditorFocusProbe {
    @MainActor
    static func main() {
        let app = NSApplication.shared
        app.setActivationPolicy(.prohibited)

        func require(_ cond: Bool, _ msg: String) {
            if !cond {
                fputs("FAIL: \(msg)\n", stderr)
                exit(1)
            }
        }

        require(ReiconName.frame5Filled.isFilled, "frame5Filled.isFilled must be true")
        require(!ReiconName.frame5.isFilled, "frame5.isFilled must be false")

        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 640, height: 480),
            styleMask: [.titled, .closable],
            backing: .buffered,
            defer: false
        )
        let otherWindow = NSWindow(
            contentRect: NSRect(x: 700, y: 0, width: 240, height: 180),
            styleMask: [.titled, .closable],
            backing: .buffered,
            defer: false
        )
        let rootView = NSView(frame: NSRect(x: 0, y: 0, width: 640, height: 480))
        window.contentView = rootView

        let scrollView = NSScrollView(frame: NSRect(x: 100, y: 100, width: 300, height: 80))
        let textView = NoteEditorNSTextView(frame: NSRect(x: 0, y: 0, width: 300, height: 80))
        scrollView.documentView = textView
        rootView.addSubview(scrollView)
        rootView.layoutSubtreeIfNeeded()

        var focusEvents: [Bool] = []
        textView.onFocusChanged = { focusEvents.append($0) }

        func makeMouseEvent(_ type: NSEvent.EventType, location: NSPoint, windowNumber: Int) -> NSEvent {
            guard let ev = NSEvent.mouseEvent(
                with: type,
                location: location,
                modifierFlags: [],
                timestamp: 0,
                windowNumber: windowNumber,
                context: nil,
                eventNumber: 1,
                clickCount: 1,
                pressure: 1
            ) else {
                fputs("FAIL: failed to construct NSEvent\n", stderr)
                exit(2)
            }
            return ev
        }

        require(!textView.isOutsideClickMonitorInstalled, "monitor must not be installed before focus")

        require(window.makeFirstResponder(textView), "textView must accept first responder")
        require(window.firstResponder === textView, "textView must be first responder")
        require(textView.isOutsideClickMonitorInstalled, "monitor must install on becomeFirstResponder")
        require(focusEvents == [true], "focusEvents should record initial focus")

        let insideEvent = makeMouseEvent(.leftMouseDown, location: NSPoint(x: 200, y: 140), windowNumber: window.windowNumber)
        let insideReturned = textView.handleOutsideClickEvent(insideEvent)
        require(insideReturned === insideEvent, "inside click event must be returned untouched")
        require(window.firstResponder === textView, "inside click must preserve focus")
        require(textView.isOutsideClickMonitorInstalled, "monitor must stay installed on inside click")

        let paddedMarginPoint = NSPoint(
            x: 100 - NoteEditorNSTextView.containerHorizontalPadding + 2,
            y: 100 - NoteEditorNSTextView.containerVerticalPadding + 2
        )
        require(textView.containsWindowPoint(paddedMarginPoint), "padded margin point must count as inside container")
        let marginEvent = makeMouseEvent(.leftMouseDown, location: paddedMarginPoint, windowNumber: window.windowNumber)
        let marginReturned = textView.handleOutsideClickEvent(marginEvent)
        require(marginReturned === marginEvent, "margin click event must be returned untouched")
        require(window.firstResponder === textView, "padded margin click must preserve focus")

        let otherWindowEvent = makeMouseEvent(.leftMouseDown, location: NSPoint(x: 10, y: 10), windowNumber: otherWindow.windowNumber)
        let otherReturned = textView.handleOutsideClickEvent(otherWindowEvent)
        require(otherReturned === otherWindowEvent, "other window click event must be returned untouched")
        require(window.firstResponder === textView, "other window click must never steal focus")
        require(textView.isOutsideClickMonitorInstalled, "monitor must remain installed after other window click")

        let outsideLeftEvent = makeMouseEvent(.leftMouseDown, location: NSPoint(x: 20, y: 20), windowNumber: window.windowNumber)
        let outsideLeftReturned = textView.handleOutsideClickEvent(outsideLeftEvent)
        require(outsideLeftReturned === outsideLeftEvent, "outside left click must pass event through untouched")
        require(window.firstResponder !== textView, "outside left click must resign first responder")
        require(!textView.isOutsideClickMonitorInstalled, "monitor must be removed on resignFirstResponder")
        require(focusEvents == [true, false], "focusEvents should record blur after outside click")

        require(window.makeFirstResponder(textView), "textView must re-focus cleanly")
        require(textView.isOutsideClickMonitorInstalled, "monitor must re-install on re-focus")
        let outsideRightEvent = makeMouseEvent(.rightMouseDown, location: NSPoint(x: 520, y: 400), windowNumber: window.windowNumber)
        let outsideRightReturned = textView.handleOutsideClickEvent(outsideRightEvent)
        require(outsideRightReturned === outsideRightEvent, "outside right click must pass event through untouched")
        require(window.firstResponder !== textView, "outside right click must resign first responder")
        require(!textView.isOutsideClickMonitorInstalled, "monitor must be removed after outside right click")

        require(window.makeFirstResponder(textView), "textView must focus before detach test")
        require(textView.isOutsideClickMonitorInstalled, "monitor must be installed before detach")
        scrollView.removeFromSuperview()
        require(!textView.isOutsideClickMonitorInstalled, "monitor must clean up when detached from window")

        print("OK")
    }
}
"""
        stdout = compile_and_run_swift(
            tmp_path,
            "note_editor_focus_probe",
            swift_probe,
            modules=("IELTSViews", "IELTSWeb", "IELTSData"),
            frameworks=("WebKit", "AppKit", "AVFoundation", "CoreText", "SwiftUI"),
            parse_as_library=True,
            symlink_views_bundle=True,
            compile_timeout=60.0,
            run_timeout=30.0,
        )
        assert stdout.strip().splitlines()[-1] == "OK"


class TestClipToggleAndUnclipBehavior:
    def test_delete_study_clip_matching_exact_source_and_writing_submission_scopes(self, tmp_path: Path) -> None:
        db_path = tmp_path / "clip_unclip_scopes.db"
        init_db(db_path)

        c1 = _upsert(
            db_path,
            "rose steadily",
            "Subway ridership rose steadily from 1990 to 2010.",
            skill="reading",
            source_test="剑18 Test 1 Passage 1",
        )
        c2 = _upsert(
            db_path,
            "rose steadily",
            "Electricity demand rose steadily over the decade.",
            skill="reading",
            source_test="剑18 Test 2 Passage 1",
        )
        exact_del = _cmd(
            "clip-delete-matching",
            {
                "selected_text": "ROSE STEADILY",
                "context_sentence": "Subway ridership rose steadily from 1990 to 2010.",
                "scope": "exact",
            },
            db_path,
        )
        assert exact_del == {"deleted": True, "deleted_ids": [c1["id"]]}
        with open_conn(db_path) as conn:
            remaining = [r[0] for r in conn.execute("SELECT id FROM study_clips ORDER BY id;").fetchall()]
        assert remaining == [c2["id"]]

        s1 = _upsert(
            db_path,
            "working solo",
            "I find working solo keeps me focused.",
            skill="speaking",
            source_test="剑16 Test 1 Part 1",
        )
        s2 = _upsert(
            db_path,
            "working solo",
            "Honestly, working solo helps me finish faster.",
            skill="speaking",
            source_test="剑16 Test 1 Part 1",
        )
        s_other = _upsert(
            db_path,
            "working solo",
            "Sometimes working solo feels quiet.",
            skill="speaking",
            source_test="剑17 Test 2 Part 1",
        )
        source_del = _cmd(
            "clip-delete-matching",
            {
                "selected_text": "working solo",
                "context_sentence": "Unrelated context from card button.",
                "scope": "source",
                "skill": "speaking",
                "source_test": "剑16 Test 1 Part 1",
            },
            db_path,
        )
        assert source_del["deleted"] is True
        assert sorted(source_del["deleted_ids"]) == sorted([s1["id"], s2["id"]])
        with open_conn(db_path) as conn:
            speaking_ids = [
                r[0]
                for r in conn.execute("SELECT id FROM study_clips WHERE skill = 'speaking' ORDER BY id;").fetchall()
            ]
        assert speaking_ids == [s_other["id"]]

        with open_conn(db_path) as conn:
            sub16_id = int(
                conn.execute(
                    "INSERT INTO writing_submissions (practiced_date, task_type, test_name, prompt_text, essay_text, word_count, status) "
                    "VALUES ('2026-12-10', 'task1', '剑16', 'Line graphs prompt', 'Essay text.', 2, 'graded');"
                ).lastrowid
            )
            conn.commit()
        w1 = _upsert(
            db_path,
            "the proportion of households owning",
            "The two line graphs illustrate the proportion of households owning three appliances.",
            skill="writing",
            source_test="剑16",
        )
        w_other = _upsert(
            db_path,
            "the proportion of households owning",
            "Another chart shows the proportion of households owning electric cars.",
            skill="writing",
            source_test="剑17 Task 1",
        )
        inspected_before = _cli(
            ["review-switcher-inspect", "--db", str(db_path), "--segment", "writing", "--selected-id", str(sub16_id)],
            db_path,
        )
        assert "the proportion of households owning" in inspected_before["writing_clipped_texts"]

        w_del = _cmd(
            "clip-delete-matching",
            {
                "selected_text": "the proportion of households owning",
                "context_sentence": "Different context sentence from model paragraph.",
                "scope": "writing_submission",
                "writing_submission_id": sub16_id,
            },
            db_path,
        )
        assert w_del == {"deleted": True, "deleted_ids": [w1["id"]]}
        inspected_after = _cli(
            ["review-switcher-inspect", "--db", str(db_path), "--segment", "writing", "--selected-id", str(sub16_id)],
            db_path,
        )
        assert "the proportion of households owning" not in inspected_after["writing_clipped_texts"]
        with open_conn(db_path) as conn:
            writing_ids = [
                r[0] for r in conn.execute("SELECT id FROM study_clips WHERE skill = 'writing' ORDER BY id;").fetchall()
            ]
        assert writing_ids == [w_other["id"]]

        re_inserted = _upsert(
            db_path,
            "the proportion of households owning",
            "The two line graphs illustrate the proportion of households owning three appliances.",
            skill="writing",
            source_test="剑16 Task 1",
        )
        assert re_inserted["inserted"] is True

    def test_selection_clip_popover_and_review_clip_state_toggle_and_rollback_runtime(self, tmp_path: Path) -> None:
        popover_src = (VIEWS_DIR / "Shared" / "SelectionClipPopoverView.swift").read_text(encoding="utf-8")
        overlay_src = (VIEWS_DIR / "Shared" / "SelectionClipHostOverlay.swift").read_text(encoding="utf-8")
        helpers_src = (VIEWS_DIR / "Review" / "ReviewHelpers.swift").read_text(encoding="utf-8")

        assert (
            'DSSecondaryButton("已收入", icon: .frame5Filled, compact: true, tooltip: "取消收录", action: onRemove)'
            in popover_src
        )
        assert "let onRemove: () -> Void" in popover_src
        assert "public final class SelectionClipMutationChain" in overlay_src
        assert "public func remove(" in overlay_src
        assert 'action: "clip_remove"' in overlay_src
        assert "isDraftClipped" in overlay_src
        assert "presentDirectPhrase(" not in helpers_src
        assert "func toggleDirectPhrase(" in helpers_src
        assert "func toggleDraft(" in helpers_src
        assert "optimisticRemovedTexts" in helpers_src

        db_path = tmp_path / "runtime_clip_toggle.db"
        init_db(db_path)
        swift_probe = f"""
import Foundation
import SwiftUI
import IELTSData
import IELTSViews

@main
struct ClipToggleRuntimeProbe {{
    @MainActor
    static func main() async {{
        func require(_ cond: Bool, _ msg: String) {{
            if !cond {{
                fputs("FAIL: \\(msg)\\n", stderr)
                exit(1)
            }}
        }}

        var state = ReviewClipState()
        let t1 = state.applyOptimistic("rose steadily")
        require(state.contains("Rose Steadily"), "optimistic add must match case-insensitively")
        state.replace(with: [])
        require(state.contains("rose steadily"), "concurrent reload must preserve in-flight optimistic add")
        let t2 = state.applyOptimisticRemoval("rose steadily")
        require(!state.contains("rose steadily"), "optimistic removal must clear phrase immediately")
        state.replace(with: ["rose steadily"])
        require(!state.contains("rose steadily"), "concurrent reload must hide in-flight optimistic removal")
        state.confirm("rose steadily", token: t1)
        require(!state.contains("rose steadily"), "stale save confirm must not clobber newer removal")
        state.rollback("rose steadily", token: t1)
        require(!state.contains("rose steadily"), "stale save rollback must not clobber newer removal")
        state.rollbackRemoval("rose steadily", token: t2)
        require(state.contains("rose steadily"), "rollbackRemoval must restore phrase")
        let t3 = state.applyOptimisticRemoval("rose steadily")
        state.reset(clearTexts: true)
        state.rollbackRemoval("rose steadily", token: t3)
        require(!state.contains("rose steadily"), "reset scopeEpoch must ignore rollback from previous record")

        do {{
            let db = try DatabaseManager(path: {json.dumps(str(db_path))})
            let coordinator = ReviewMultiPaneClipCoordinator<Int>(paneBoxes: [
                (0, SelectionClipHostBox()), (1, SelectionClipHostBox()),
            ])
            var clipState = ReviewClipState()
            var savedCallbacks = 0
            var removedCallbacks = 0
            let binding = Binding(get: {{ clipState }}, set: {{ clipState = $0 }})
            let saveCtx = ReviewClipSaveContext.standard(
                databaseManager: db, clipState: binding,
                deleteScope: .source(skill: .speaking, sourceTest: "剑16 Test 1 Part 1"),
                onClipSaved: {{ savedCallbacks += 1 }},
                onClipRemoved: {{ removedCallbacks += 1 }}
            )
            coordinator.clipController(for: 0).isDraftClipped = {{ saveCtx.isDraftClipped($0) }}
            coordinator.clipController(for: 1).isDraftClipped = {{ saveCtx.isDraftClipped($0) }}

            let phrase = "the proportion of households owning"
            let ctxSentence = "The two line graphs illustrate the proportion of households owning three appliances."

            coordinator.toggleDirectPhrase(
                in: 0, phrase: phrase, contextSentence: ctxSentence, noteHint: "家庭拥有比例",
                skill: .speaking, sourceTest: "剑16 Test 1 Part 1", save: saveCtx, trigger: "bookmark"
            )
            require(coordinator.clipController(for: 0).activeDraft == nil, "direct bookmark toggle must NOT open popover")
            require(clipState.contains(phrase), "direct toggle add must immediately update ReviewClipState")

            try await Task.sleep(nanoseconds: 250_000_000)
            let afterAdd = try db.fetchStudyClips(mastered: .all, filter: .source(skill: .speaking, sourceTest: "剑16 Test 1 Part 1")).clips
            require(afterAdd.count == 1 && afterAdd[0].selectedText == phrase, "direct toggle add must persist clip to SQLite")
            require(savedCallbacks == 1, "onClipSaved must fire once after direct save")

            coordinator.toggleDirectPhrase(
                in: 0, phrase: phrase, contextSentence: ctxSentence, noteHint: "家庭拥有比例",
                skill: .speaking, sourceTest: "剑16 Test 1 Part 1", save: saveCtx, trigger: "bookmark"
            )
            require(coordinator.clipController(for: 0).activeDraft == nil, "direct bookmark unclip must NOT open popover")
            require(!clipState.contains(phrase), "direct toggle remove must immediately remove phrase from ReviewClipState")

            try await Task.sleep(nanoseconds: 250_000_000)
            let afterRemove = try db.fetchStudyClips(mastered: .all, filter: .source(skill: .speaking, sourceTest: "剑16 Test 1 Part 1")).clips
            require(afterRemove.isEmpty, "direct toggle remove must delete clip from SQLite")
            require(removedCallbacks == 1, "onClipRemoved must fire once after direct unclip")

            let draft = SelectionClipDraft(
                selectedText: phrase, contextSentence: ctxSentence, highlightStart: 31, highlightEnd: 66,
                note: "", meaning: "家庭拥有比例", skill: .speaking, sourceTest: "剑16 Test 1 Part 1",
                sourceURL: "", anchorX: 10, anchorY: 10, anchorWidth: 80, anchorHeight: 20,
                overlapsHighlight: false, pageHighlightCount: 0
            )
            coordinator.saveDraft(draft, in: 0, save: saveCtx, trigger: "hover_popover")
            coordinator.removeDraft(draft, in: 1, save: saveCtx, trigger: "hover_popover")
            require(!clipState.contains(phrase), "rapid cross-pane save+remove must leave state unclipped")

            try await Task.sleep(nanoseconds: 350_000_000)
            let afterRapid = try db.fetchStudyClips(mastered: .all, filter: .source(skill: .speaking, sourceTest: "剑16 Test 1 Part 1")).clips
            require(afterRapid.isEmpty, "serialized mutationChain must ensure DB ends deleted after rapid save+remove")
            require(removedCallbacks == 2, "onClipRemoved must fire after popover remove")

            print("OK")
        }} catch {{
            fputs("FAIL: \\(error)\\n", stderr)
            exit(1)
        }}
    }}
}}
"""
        stdout = compile_and_run_swift(
            tmp_path,
            "clip_toggle_runtime_probe",
            swift_probe,
            modules=("IELTSViews", "IELTSWeb", "IELTSData"),
            frameworks=("WebKit", "AppKit", "AVFoundation", "CoreText", "SwiftUI"),
            parse_as_library=True,
            symlink_views_bundle=True,
            compile_timeout=60.0,
            run_timeout=30.0,
        )
        assert stdout.strip().splitlines()[-1] == "OK"
