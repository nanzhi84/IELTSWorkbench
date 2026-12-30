from __future__ import annotations

import json
import os
import time
from pathlib import Path
from typing import Any

import pytest

from conftest import APP_SOURCES, FIXTURES_DIR, VIEWS_DIR, open_conn, run_cli_json, run_cli_raw, write_test_wav

def _cli(args: list[str], db_path: Path, payload: dict[str, Any] | str | None = None) -> Any:
    if isinstance(payload, str):
        return run_cli_json(args, raw_input=payload, db_path=db_path, timeout=30.0)
    return run_cli_json(args, payload=payload, db_path=db_path, timeout=30.0)

def _cli_fail(args: list[str], db_path: Path, payload: dict[str, Any]) -> str:
    res = run_cli_raw(args, payload=payload, db_path=db_path, timeout=30.0)
    assert res.returncode != 0
    return res.stderr

def _imp(db_path: Path, payload: dict[str, Any]) -> dict[str, Any]:
    return _cli(["speaking-import", "--db", str(db_path)], db_path, payload)

def _inspect(db_path: Path, *extra: str) -> dict[str, Any]:
    return _cli(["speaking-review-inspect", "--db", str(db_path), *extra], db_path)

def _upd(db_path: Path, sid: int, payload: dict[str, Any], *, strict: bool = True) -> dict[str, Any]:
    args = ["speaking-review-update", "--db", str(db_path), "--id", str(sid)] + (["--strict"] if strict else [])
    return _cli(args, db_path, payload)

@pytest.mark.requires_macos
class TestSpeakingCaptureAndSaveCLI:
    def test_parse_capture_and_save_capture_all_speaking_fixtures_and_fingerprint_merge(
        self, tmp_path: Path
    ) -> None:
        db_path = tmp_path / "speaking_fixtures.db"
        fixture_expectations = [
            ("koolearn_speaking_cam16_part1_answer.json", "koolearn:speaking:q:4179", "part1", 4),
            ("koolearn_speaking_cam16_part1_my_records.json", "koolearn:speaking:q:4179", "part1", 4),
            ("koolearn_speaking_cam16_part2.json", "koolearn:speaking:q:4180", "part2", 1),
            ("koolearn_speaking_seasonal_part23.json", "koolearn:speaking:part23:1353", "part2_3", 3),
        ]

        saved_ids: dict[str, int] = {}
        for filename, expected_fp, expected_scope, min_questions in fixture_expectations:
            raw_text = (FIXTURES_DIR / filename).read_text(encoding="utf-8")
            parsed = _cli(["parse-capture"], db_path, raw_text)
            assert parsed["mode"] == "structured"
            assert parsed["skill"] == "speaking"
            assert parsed["capture_fingerprint"] == expected_fp
            assert parsed["part_scope"] == expected_scope
            assert len(parsed["questions"]) >= min_questions

            saved = _cli(["save-capture"], db_path, raw_text)
            assert saved["mode"] == "speaking"
            assert isinstance(saved["id"], int)
            assert saved["id"] > 0
            saved_ids[filename] = saved["id"]

        assert saved_ids["koolearn_speaking_cam16_part1_answer.json"] == saved_ids["koolearn_speaking_cam16_part1_my_records.json"]
        assert len(set(saved_ids.values())) == 3

        fp = "koolearn:speaking:q:4179"
        assert _cli(["capture-fingerprint-exists"], db_path, {"fingerprint": fp}) == {"exists": True}
        richness = _cli(["capture-richness"], db_path, {"fingerprint": fp})["richness"]
        assert richness is not None
        assert richness["tier"] == 3
        assert richness["has_uncached_media"] is True

        pending = _inspect(db_path, "--pending")
        assert pending["count"] == 3
        for item in pending["items"]:
            assert item["session"]["status"] == "recorded"
            assert item["session"]["band_overall"] is None
            assert item["recorded_turn_count"] >= 1

        with open_conn(db_path) as conn:
            assert conn.execute("SELECT COUNT(*) FROM practice_logs WHERE skill = 'speaking';").fetchone()[0] == 0

@pytest.mark.requires_macos
class TestIncrementalSpeakingMergeAndReviewCLI:
    def test_incremental_q1_to_q2_merge_rerecord_reset_and_key_collision_guard(
        self, tmp_path: Path
    ) -> None:
        db_path = tmp_path / "incremental_speaking.db"
        fp = "koolearn:speaking:q:4179"

        q1_prompt_wav = write_test_wav(tmp_path / "q1_prompt.wav", 0.4, seed=1)
        q1_user_v1_wav = write_test_wav(tmp_path / "q1_user_v1.wav", 1.2, seed=2)
        q1_model_wav = write_test_wav(tmp_path / "q1_model.wav", 1.5, seed=3)
        q2_prompt_wav = write_test_wav(tmp_path / "q2_prompt.wav", 0.5, seed=4)
        q2_user_wav = write_test_wav(tmp_path / "q2_user.wav", 1.1, seed=5)
        q1_user_v2_wav = write_test_wav(tmp_path / "q1_user_v2.wav", 1.4, seed=6)

        base_meta = {
            "source_site": "koolearn", "topic_title": "C16-T1-P1 Work or study",
            "part_scope": "part1", "practiced_date": "2026-12-07", "capture_fingerprint": fp,
        }
        imp1 = _imp(db_path, {
            **base_meta, "source_url": "https://liuxue.koolearn.com/ielts/speak/4179.html",
            "questions": [{
                "part": 1, "turn_order": 1, "source_question_key": "ielts--c16_ky_t1_p1__1",
                "examiner_question": "Who do you spend most of your time studying with?",
                "question_audio_url": "https://example.invalid/speaking/prompts/p1_q1.mp3",
                "question_audio_source_file": str(q1_prompt_wav),
                "user_audio_url": "https://example.invalid/speaking/recordings/ieltsRecord_1001.mp3",
                "user_audio_source_file": str(q1_user_v1_wav),
                "recorded_at": "2026-12-07 23:08:00",
            }],
        })
        session_id = imp1["id"]
        assert imp1["mode"] == "speaking"
        assert imp1["turn_count"] == 1
        assert imp1["recorded_turn_count"] == 1
        assert len(imp1["ingested_audio_paths"]) == 2

        inspected1 = _inspect(db_path, "--id", str(session_id))
        assert inspected1["session"]["status"] == "recorded"
        q1_before = inspected1["turns"][0]
        assert q1_before["question_audio_exists"] is True
        assert q1_before["user_audio_exists"] is True
        assert q1_before["needs_agy_review"] is True
        assert q1_before["user_audio_duration_sec"] == pytest.approx(1.2, abs=0.05)
        q1_v1_local_path, q1_prompt_local_path = q1_before["user_audio_local_path"], q1_before["question_audio_local_path"]

        transcript_v1 = "I usually study alone in library because noisy tables often destract me from finishing my assignments."
        model_answer_q1 = (
            "Honestly, I spend the vast majority of my study time on my own, "
            "as working solo keeps me completely focused without getting sidetracked."
        )
        upd1 = _upd(db_path, session_id, {
            "status": "recorded",
            "turns": [{
                "source_question_key": "ielts--c16_ky_t1_p1__1",
                "user_transcript": transcript_v1,
                "analysis": {
                    "schema_version": 1, "estimated_band": 5.5,
                    "summary": "主体意思清晰，但存在冠词遗漏与重音偏差。",
                    "inline_annotations": [
                        {"original_slice": "study alone in library", "replacement": "study on my own in the library",
                         "category": "grammar", "note": "单数可数名词 library 前需补定冠词 the"},
                        {"original_slice": "destract me", "replacement": "distract me", "category": "pronunciation",
                         "note": "重音应落在第二音节，首音节轻读", "ipa_or_tip": "/dɪˈstrækt/"},
                    ],
                    "pronunciation_notes": ["注意 distract 的双音节重音位置"],
                    "fluency_notes": ["句间停顿略长，可用缓冲词衔接"],
                    "upgrades": [{"original": "study alone", "upgraded": "working solo",
                                  "context": "I find working solo keeps me completely focused.", "meaning_hint": "独自学习/工作"}],
                    "model_answer_highlights": ["vast majority", "getting sidetracked"],
                    "clippable_phrases": [{"phrase": "getting sidetracked",
                                           "context": "Working solo keeps me focused without getting sidetracked.",
                                           "meaning_hint": "分心跑偏"}],
                },
                "model_answer_text": model_answer_q1,
                "model_answer_audio_source_file": str(q1_model_wav),
            }],
        })
        assert upd1["updated"] is True
        assert upd1["status"] == "recorded"
        assert "linked_log_id" not in upd1
        assert upd1["turns_updated"] == 1
        assert upd1["alignment_errors"] == []
        assert len(upd1["ingested_audio_paths"]) == 1
        q1_model_local_path = upd1["ingested_audio_paths"][0]

        imp2 = _imp(db_path, {
            **base_meta,
            "questions": [{
                "part": 1, "turn_order": 1, "source_question_key": "ielts--c16_ky_t1_p1__2",
                "examiner_question": "What kinds of things do you study with other people?",
                "question_audio_url": "https://example.invalid/speaking/prompts/p1_q2.mp3",
                "question_audio_source_file": str(q2_prompt_wav),
                "user_audio_url": "https://example.invalid/speaking/recordings/ieltsRecord_2002.mp3",
                "user_audio_source_file": str(q2_user_wav),
            }],
        })
        assert imp2["id"] == session_id
        assert imp2["turn_count"] == 2
        assert imp2["recorded_turn_count"] == 2

        turns_by_key = {t["source_question_key"]: t for t in _inspect(db_path, "--id", str(session_id))["turns"]}
        assert set(turns_by_key.keys()) == {"ielts--c16_ky_t1_p1__1", "ielts--c16_ky_t1_p1__2"}
        q1_after_q2, q2_turn = turns_by_key["ielts--c16_ky_t1_p1__1"], turns_by_key["ielts--c16_ky_t1_p1__2"]
        assert q1_after_q2["user_audio_local_path"] == q1_v1_local_path
        assert q1_after_q2["user_transcript"] == transcript_v1
        assert q1_after_q2["has_analysis_json"] is True
        assert q1_after_q2["model_answer_text"] == model_answer_q1
        assert q1_after_q2["model_answer_audio_local_path"] == q1_model_local_path
        assert q1_after_q2["model_answer_audio_exists"] is True
        assert q1_after_q2["needs_agy_review"] is False
        assert q1_after_q2["model_answer_audio_duration_sec"] == pytest.approx(1.5, abs=0.05)
        assert q2_turn["user_audio_exists"] is True and q2_turn["needs_agy_review"] is True

        imp3 = _imp(db_path, {
            **base_meta,
            "questions": [{
                "part": 1, "turn_order": 1, "source_question_key": "ielts--c16_ky_t1_p1__1",
                "examiner_question": "Who do you spend most of your time studying with?",
                "user_audio_url": "https://example.invalid/speaking/recordings/ieltsRecord_3003.mp3",
                "user_audio_source_file": str(q1_user_v2_wav),
            }],
        })
        assert (imp3["id"], imp3["turn_count"]) == (session_id, 2)

        turns_after = {t["source_question_key"]: t for t in _inspect(db_path, "--id", str(session_id))["turns"]}
        q1_rr = turns_after["ielts--c16_ky_t1_p1__1"]
        assert q1_rr["user_audio_local_path"] != q1_v1_local_path
        assert q1_rr["user_audio_exists"] is True
        assert q1_rr["user_transcript"] == ""
        assert q1_rr["has_analysis_json"] is False
        assert q1_rr["needs_agy_review"] is True
        assert q1_rr["question_audio_local_path"] == q1_prompt_local_path
        assert q1_rr["model_answer_text"] == model_answer_q1
        assert q1_rr["model_answer_audio_local_path"] == q1_model_local_path
        assert turns_after["ielts--c16_ky_t1_p1__2"]["user_audio_local_path"] == q2_turn["user_audio_local_path"]

    def test_strict_validation_rejects_misaligned_annotations_and_lenient_turn_ids_decode(
        self, tmp_path: Path
    ) -> None:
        db_path = tmp_path / "strict_speaking.db"
        u_wav = write_test_wav(tmp_path / "u.wav", 0.8, seed=11)

        session_id = _imp(db_path, {
            "topic_title": "Strict Alignment Check", "capture_fingerprint": "koolearn:speaking:q:9999:2026-12-07",
            "questions": [{"part": 1, "turn_order": 1, "source_question_key": "q_strict_1",
                           "examiner_question": "Do you like reading?", "user_audio_source_file": str(u_wav)}],
        })["id"]
        turn_id = _inspect(db_path, "--id", str(session_id))["turns"][0]["id"]
        strict_args = ["speaking-review-update", "--db", str(db_path), "--id", str(session_id), "--strict"]

        err1 = _cli_fail(strict_args, db_path, {
            "turns": [{"turn_id": turn_id, "user_transcript": "Yes I enjoy novels.",
                       "analysis": {"schema_version": 1, "inline_annotations": [
                           {"original_slice": "nonexistent phrase", "replacement": "real phrase", "category": "lexical"}
                       ]}}]
        })
        assert "Strict alignment validation failed" in err1

        err2 = _cli_fail(strict_args, db_path, {
            "turns": [{"turn_id": turn_id, "user_transcript": "Yes I enjoy novels.", "model_answer_text": "",
                       "analysis": {"schema_version": 1, "model_answer_highlights": ["avid reader"]}}]
        })
        assert "model_answer_text is empty" in err2
        assert _inspect(db_path, "--id", str(session_id))["turns"][0]["user_transcript"] == ""

        err3 = _cli_fail(strict_args, db_path, {"turns": [{"turn_id": 99999, "user_transcript": "Nope"}]})
        assert "99999" in err3

        ok_upd = _upd(db_path, session_id, {
            "turns": [{
                "turn_id": str(turn_id), "part": "1", "turn_order": "1",
                "user_transcript": "Yes, I really enjoy reading mystery novels.",
                "model_answer_text": "I'm quite an avid reader, especially when it comes to detective fiction.",
                "model_answer_audio_duration_sec": "11.5",
                "analysis": {"schema_version": 1, "summary": "表达自然流畅。", "model_answer_highlights": ["avid reader"]},
            }]
        })
        assert (ok_upd["turns_updated"], ok_upd["alignment_errors"]) == (1, [])

@pytest.mark.requires_macos
class TestDashboardIsolationSwitcherAndPruneProtection:
    def test_ungraded_speaking_does_not_corrupt_dashboard_and_attachments_survive_prune(
        self, tmp_path: Path
    ) -> None:
        db_path = tmp_path / "dashboard_isolation.db"
        q_wav = write_test_wav(tmp_path / "q.wav", 0.4, seed=21)
        u_wav = write_test_wav(tmp_path / "u.wav", 0.9, seed=22)
        m_wav = write_test_wav(tmp_path / "m.wav", 1.3, seed=23)

        recorded_id = _imp(db_path, {
            "source_site": "koolearn", "topic_title": "C16-T1-P1 一起工作/学习的人", "part_scope": "part1",
            "practiced_date": "2026-12-07", "capture_fingerprint": "koolearn:speaking:q:4179:2026-12-07",
            "questions": [{
                "part": 1, "turn_order": 1, "source_question_key": "ielts--c16_ky_t1_p1__1",
                "examiner_question": "Who do you spend most of your time studying with?",
                "question_audio_source_file": str(q_wav), "user_audio_source_file": str(u_wav),
            }],
        })["id"]
        _upd(db_path, recorded_id, {
            "status": "recorded",
            "turns": [{
                "source_question_key": "ielts--c16_ky_t1_p1__1",
                "user_transcript": "I study by myself most of the time.",
                "model_answer_text": "I mostly study on my own because it helps me stay in the zone.",
                "model_answer_audio_source_file": str(m_wav),
            }],
        })

        with open_conn(db_path) as conn:
            legacy_id = conn.execute(
                """
                INSERT INTO speaking_sessions (
                    practiced_date, topic_title, status, band_overall,
                    fc_score, lr_score, gra_score, p_score
                )
                VALUES ('2026-12-05', 'Legacy AGY Voice Mock', 'graded', 6.5, 7, 6, 7, 6);
                """
            ).lastrowid
            conn.commit()

        diag_before = _cli(["dashboard-diagnostics"], db_path)
        assert diag_before["speaking_criteria"]["session_count"] == 1
        assert diag_before["speaking_criteria"]["fc"] == pytest.approx(7.0)
        assert diag_before["speaking_criteria"]["lr"] == pytest.approx(6.0)
        assert len(diag_before["recent_speaking"]) == 1
        assert diag_before["recent_speaking"][0]["topic_title"] == "Legacy AGY Voice Mock"
        assert _cli(["dashboard-snapshot"], db_path)["skills"]["speaking"] == pytest.approx(6.5)

        switcher = _cli(["review-switcher-inspect", "--db", str(db_path), "--segment", "speaking"], db_path)
        leaf_scores: dict[int, str] = {}

        def _collect(nodes: list[dict[str, Any]]) -> None:
            for node in nodes:
                if node["kind"] == "item":
                    leaf_scores[node["record_id"]] = node.get("trailing_text") or ""
                elif node["kind"] == "group":
                    _collect(node.get("items", []))
                elif node["kind"] == "submenu":
                    _collect(node.get("children", []))

        _collect(switcher["nodes"])
        assert (leaf_scores[recorded_id], leaf_scores[legacy_id]) == ("待批改", "6.5")

        stray_audio = tmp_path / "attachments" / "audio" / "deadbeefdeadbeef.mp3"
        stray_audio.parent.mkdir(parents=True, exist_ok=True)
        stray_audio.write_bytes(b"ID3dummy-stray-audio")
        old_time = time.time() - 3600
        os.utime(stray_audio, (old_time, old_time))

        t0 = _inspect(db_path, "--id", str(recorded_id))["turns"][0]
        audio_keys = ("question_audio_abs_path", "user_audio_abs_path", "model_answer_audio_abs_path")
        for key in audio_keys:
            p = Path(t0[key])
            assert p.exists(), f"Expected audio file to exist before prune: {p}"
            os.utime(p, (old_time, old_time))

        assert _cli(["attachment-prune"], db_path, {"minimum_age_seconds": 60})["deleted"] == 1
        assert not stray_audio.exists()
        for key in audio_keys:
            assert Path(t0[key]).exists(), f"Referenced speaking audio was wrongly pruned: {key}"

        graded = _upd(db_path, recorded_id, {
            "status": "graded", "band_overall": 7.0, "fc_score": 7.0, "lr_score": 7.0, "gra_score": 7.0, "p_score": 7.0,
            "review": {
                "schema_version": 1, "executive_diagnosis": "回答自然，结构完整。",
                "criteria": [
                    {"code": "FC", "score": 7.0, "summary": "流畅自然", "code_tokens": ["极少停顿"]},
                    {"code": "LR", "score": 7.0, "summary": "搭配恰当", "code_tokens": ["stay in the zone"]},
                    {"code": "GRA", "score": 7.0, "summary": "语法准确", "code_tokens": ["复合句稳定"]},
                    {"code": "P", "score": 7.0, "summary": "重音清晰", "code_tokens": ["语调自然"]},
                ],
                "next_rules": [{"title": "Part 1 展开 3 句", "detail": "观点 + 原因 + 细节例子。"}],
            },
        })
        assert graded["status"] == "graded"
        assert "linked_log_id" not in graded
        assert graded["has_review_json"] is True
        with open_conn(db_path) as conn:
            (sp_review_raw,) = conn.execute(
                "SELECT review_json FROM speaking_sessions WHERE id = ?;", (recorded_id,)
            ).fetchone()
        assert "\n" not in sp_review_raw and ": " not in sp_review_raw
        sp_review_obj = json.loads(sp_review_raw)
        assert all("code_tokens" not in c and c["score"] == 7.0 for c in sp_review_obj["criteria"])

        # Non-integer criterion scores (both column and review.criteria[*].score) are rejected without mutating DB.
        _cli_fail(["speaking-review-update", "--db", str(db_path), "--id", str(recorded_id)], db_path, {"fc_score": 7.5})
        _cli_fail(
            ["speaking-review-update", "--db", str(db_path), "--id", str(recorded_id)],
            db_path,
            {"review": {"schema_version": 1, "criteria": [{"code": "FC", "score": 7.5, "summary": "bad"}]}},
        )
        # Updating integer criteria auto-derives band_overall (ignoring conflicting manual band_overall): (8+8+7+7)/4 = 7.5
        graded2 = _upd(db_path, recorded_id, {"band_overall": 9.0, "fc_score": 8, "lr_score": 8})
        assert graded2["status"] == "graded"
        assert graded2["band_overall"] == 7.5
        with open_conn(db_path) as conn:
            assert conn.execute(
                "SELECT band_overall, fc_score, lr_score FROM speaking_sessions WHERE id = ?;", (recorded_id,)
            ).fetchone() == (7.5, 8.0, 8.0)
            assert conn.execute("SELECT COUNT(*) FROM practice_logs;").fetchone()[0] == 0

        diag_after = _cli(["dashboard-diagnostics"], db_path)
        assert diag_after["speaking_criteria"]["session_count"] == 2
        assert len(diag_after["recent_speaking"]) == 1
        assert diag_after["recent_speaking"][0]["topic_title"] == "Legacy AGY Voice Mock"
        assert _inspect(db_path, "--pending")["count"] == 0

        p23_id = _imp(db_path, {
            "source_site": "koolearn", "topic_title": "C16-T1-P23 一起工作/学习的人", "part_scope": "part2_3",
            "practiced_date": "2026-12-08", "capture_fingerprint": "koolearn:speaking:q:4180:2026-12-08",
            "questions": [{
                "part": 2, "turn_order": 1, "source_question_key": "ielts--c16_ky_t1_p2__1",
                "examiner_question": "Describe a person you like to work or study with.",
                "user_audio_source_file": str(u_wav),
            }],
        })["id"]
        _upd(db_path, p23_id, {
            "status": "graded", "band_overall": 6.0, "fc_score": 6.0, "lr_score": 6.0, "gra_score": 6.0, "p_score": 6.0,
        })
        diag_complete = _cli(["dashboard-diagnostics"], db_path)
        assert diag_complete["speaking_criteria"]["session_count"] == 2
        assert len(diag_complete["recent_speaking"]) == 2
        assert diag_complete["recent_speaking"][-1]["topic_title"] == "剑16 Test 1"
        assert diag_complete["recent_speaking"][-1]["practiced_date"] == "2026-12-08"
        assert diag_complete["recent_speaking"][-1]["band_overall"] == pytest.approx(6.5)

@pytest.mark.requires_macos
class TestSpeakingAuditAndAttachmentSaveFileCLI:
    def test_obs_audit_draft_speaking_and_attachment_index_save_file(self, tmp_path: Path) -> None:
        db_path = tmp_path / "audit_speaking.db"
        sample_wav = write_test_wav(tmp_path / "tts_sample.wav", 0.6, seed=99)
        remote_url = "https://example.invalid/speaking/recordings/ieltsRecord_999.wav"

        rel = _cli(["attachment-index"], db_path, {
            "action": "save-file", "kind": "audio", "source_path": str(sample_wav),
            "extension": "wav", "remote_url": remote_url,
        })["relative_path"]
        assert rel.startswith("attachments/audio/")
        assert rel.endswith(".wav")
        assert (tmp_path / rel).exists()
        assert _cli(["attachment-index"], db_path, {"action": "lookup", "remote_url": remote_url})["relative_path"] == rel

        empty_audit = _cli(["obs-audit-draft"], db_path, {"mode": "speaking", "topic_title": "Empty", "questions": []})
        assert any(a["code"] == "empty_speaking_questions" for a in empty_audit["anomalies"])

        uncached_audit = _cli(["obs-audit-draft"], db_path, {
            "mode": "speaking", "topic_title": "Uncached", "part_scope": "part1",
            "questions": [{"part": 1, "turn_order": 1, "examiner_question": "Where do you live?",
                           "user_audio_url": "https://example.invalid/speaking/recordings/ieltsRecord_1.mp3"}],
        })
        assert any(a["code"] == "uncached_speaking_user_audio" for a in uncached_audit["anomalies"])

        clean_audit = _cli(["obs-audit-draft"], db_path, {
            "mode": "speaking", "topic_title": "Clean", "part_scope": "part1", "check_local_media_cache": True,
            "questions": [{"part": 1, "turn_order": 1, "examiner_question": "Where do you live?",
                           "question_audio_local_path": rel, "user_audio_local_path": rel}],
        })
        assert clean_audit["anomalies"] == []
        assert clean_audit["richness_tier"] == 3
        assert clean_audit["metrics"]["kind"] == "speaking_part1"

    def test_strict_empty_json_clearing_and_side_effect_free_multiturn_preflight(
        self, tmp_path: Path
    ) -> None:
        db_path = tmp_path / "preflight_guard.db"
        audio_dir = tmp_path / "attachments" / "audio"
        valid_wav = write_test_wav(tmp_path / "valid_turn1.wav", 0.8, seed=77)
        missing_wav = tmp_path / "does_not_exist.wav"

        err_imp = _cli_fail(["speaking-import", "--db", str(db_path)], db_path, {
            "source_site": "koolearn", "topic_title": "Preflight Import Check", "part_scope": "part1",
            "capture_fingerprint": "koolearn:speaking:q:9001:2026-12-07",
            "questions": [
                {
                    "part": 1, "turn_order": 1, "source_question_key": "preflight__1", "examiner_question": "Q1?",
                    "user_audio_source_file": str(valid_wav)
                },
                {
                    "part": 1, "turn_order": 2, "source_question_key": "preflight__2", "examiner_question": "Q2?",
                    "user_audio_source_file": str(missing_wav)
                },
            ],
        })
        assert "not found" in err_imp and (not audio_dir.exists() or list(audio_dir.iterdir()) == [])

        sid = _imp(db_path, {
            "source_site": "koolearn", "topic_title": "Preflight Update Check", "part_scope": "part1",
            "capture_fingerprint": "koolearn:speaking:q:9002:2026-12-07",
            "questions": [{
                "part": 1,
                "turn_order": 1,
                "source_question_key": "preflight_upd__1",
                "examiner_question": "Do you enjoy reading?",
            }],
        })["id"]

        err_upd1 = _cli_fail(["speaking-review-update", "--db", str(db_path), "--id", str(sid), "--strict"], db_path, {
            "turns": [
                {"source_question_key": "preflight_upd__1", "model_answer_audio_source_file": str(valid_wav)},
                {
                    "source_question_key": "preflight_upd__2",
                    "examiner_question": "What books do you read?",
                    "model_answer_audio_source_file": str(missing_wav),
                },
            ]
        })
        assert "not found" in err_upd1 and (not audio_dir.exists() or list(audio_dir.iterdir()) == [])

        err_upd2 = _cli_fail(["speaking-review-update", "--db", str(db_path), "--id", str(sid)], db_path, {
            "turns": [
                {"source_question_key": "preflight_upd__1", "model_answer_audio_source_file": str(valid_wav)},
                {"source_question_key": "unmatched_no_question"},
            ]
        })
        assert "examiner_question" in err_upd2 and (not audio_dir.exists() or list(audio_dir.iterdir()) == [])

        for payload in (
            {"review_json": "{}", "turns": [{"source_question_key": "preflight_upd__1", "analysis_json": "{}"}]},
            {"review": {}, "turns": [{"source_question_key": "preflight_upd__1", "analysis": {}}]},
        ):
            cleared = _upd(db_path, sid, payload)
            assert cleared["updated"] is True
            assert cleared["has_review_json"] is False
            assert cleared["alignment_errors"] == []

class TestSpeakingUpgradeCleanContract:
    @pytest.mark.requires_macos
    def test_upgrades_persist_without_reason_and_view_renders_pure_two_column_rows(
        self, tmp_path: Path
    ) -> None:
        db_path = tmp_path / "speaking_upgrade_clean.db"
        u_wav = write_test_wav(tmp_path / "u_clean.wav", 0.9, seed=41)

        sid = _imp(db_path, {
            "source_site": "koolearn", "topic_title": "C16-T1-P1 Work or study", "part_scope": "part1",
            "practiced_date": "2026-12-08", "capture_fingerprint": "koolearn:speaking:q:4179:2026-12-08",
            "questions": [{"part": 1, "turn_order": 1, "source_question_key": "upgrade_clean__1",
                           "examiner_question": "Who do you spend most of your time studying with?",
                           "user_audio_source_file": str(u_wav)}],
        })["id"]

        upgrades_payload = [
            {
                "original": "study alone in library", "upgraded": "study on my own at the library",
                "reason": "legacy commentary should be ignored and omitted on re-encode",
                "context": "To be honest, I prefer to study on my own at the library.", "meaning_hint": "独自在图书馆学习",
            },
            {
                "original": "", "upgraded": "team up with classmates",
                "context": "That said, I occasionally team up with classmates before exams.", "meaning_hint": "和同学组队学习",
            },
        ]
        upd = _upd(db_path, sid, {
            "status": "recorded",
            "turns": [{
                "source_question_key": "upgrade_clean__1",
                "user_transcript": "I usually study alone in library before exams.",
                "model_answer_text": "To be honest, I prefer to study on my own at the library. That said, I occasionally team up with classmates before exams.",
                "analysis": {"schema_version": 1, "estimated_band": 5.5, "summary": "立场清晰，表达可进一步升档。", "upgrades": upgrades_payload},
            }],
        })
        assert upd["updated"] is True and upd["alignment_errors"] == []

        with open_conn(db_path) as conn:
            decoded = json.loads(conn.execute("SELECT analysis_json FROM speaking_turns WHERE session_id = ?;", (sid,)).fetchone()[0])
        assert len(decoded["upgrades"]) == 2
        for item in decoded["upgrades"]:
            assert set(item.keys()) == {"original", "upgraded", "context", "meaning_hint"}
            assert "reason" not in item
        assert decoded["upgrades"][0] == {k: v for k, v in upgrades_payload[0].items() if k != "reason"}
        assert decoded["upgrades"][1] == upgrades_payload[1]

        models_src = (APP_SOURCES / "Data" / "SpeakingReviewModels.swift").read_text(encoding="utf-8")
        up_start = models_src.index("public struct SpeakingUpgradeItem:")
        up_end = models_src.index("public struct SpeakingClippablePhrase:")
        upgrade_block = models_src[up_start:up_end]
        assert "reason" not in upgrade_block
        assert "public let meaningHint: String" in upgrade_block
        assert "public let context: String" in upgrade_block

        speaking_views = VIEWS_DIR / "Review" / "Speaking"
        prepared_src = (speaking_views / "SpeakingReviewPreparedModels.swift").read_text(encoding="utf-8")
        assert "let reason: String" not in prepared_src and "item.reason" not in prepared_src
        assert "let meaningHint = item.meaningHint.trimmingCharacters(in: .whitespacesAndNewlines)" in prepared_src
        assert '"原表达：\\(orig)"' in prepared_src

        pane_src = (speaking_views / "SpeakingModelAndDiagnosisPaneView.swift").read_text(encoding="utf-8")
        table_block = pane_src[pane_src.index("private func upgradeComparisonTable(") : pane_src.index("private func upgradeClipContext(")]
        for absent in ("phrase.reason", "detailMenuTitle", "升档理由"):
            assert absent not in pane_src
        assert "detail:" not in table_block and "reason" not in table_block
        for token in ('leftHeader: "原表达"', 'rightHeader: "升档表达"', "onToggleUpgradeClip(phrase)"):
            assert token in table_block

    def test_speaking_right_pane_decouples_session_diagnosis_into_dual_title_tabs(self) -> None:
        speaking_views = VIEWS_DIR / "Review" / "Speaking"
        pane_src = (speaking_views / "SpeakingModelAndDiagnosisPaneView.swift").read_text(encoding="utf-8")
        left_src = (speaking_views / "SpeakingUserAttemptPaneView.swift").read_text(encoding="utf-8")

        for token in ("ReviewPaneTitleTabs(", 'primaryTitle: "示范作答"', 'secondaryTitle: "整场诊断"', "Band 7+ 示范", "mirrorMetaSlot("):
            assert token in pane_src
        assert '"示范回答"' not in pane_src

        stage_start = pane_src.index("private func turnAndSessionStage(")
        model_start = pane_src.index("private func modelAnswerScrollView(")
        diag_start = pane_src.index("private var sessionDiagnosisScrollView:")
        empty_start = pane_src.index("private var sessionOnlyScrollView:", diag_start)
        stage_body = pane_src[stage_start:model_start]
        model_branch = pane_src[model_start:diag_start]
        diag_branch = pane_src[diag_start:empty_start]

        assert "ReviewRetainedTabStage(" in stage_body
        assert "upgradeComparisonTable(" in model_branch
        assert "sessionDiagnosisContent" not in model_branch
        assert "ReviewNextRulesList(" not in model_branch
        assert "sessionDiagnosisContent" in diag_branch
        assert "ReviewNextRulesList(" in diag_branch
        assert "topScrollToken" not in diag_branch
        expected_slot = (
            "onPromptSlotHeightChanged(nextHeight)\n"
            "                        }\n"
            "                        .padding(.top, DS.Space.s6)"
        )
        assert expected_slot in left_src
        assert ".padding(.top, DS.Space.s6)" in model_branch and ".padding(.top, DS.Space.s6)" in diag_branch

    def test_speaking_missing_model_audio_alignment_and_audio_error_recovery_contracts(self) -> None:
        speaking_views = VIEWS_DIR / "Review" / "Speaking"
        pane_src = (speaking_views / "SpeakingModelAndDiagnosisPaneView.swift").read_text(encoding="utf-8")
        left_src = (speaking_views / "SpeakingUserAttemptPaneView.swift").read_text(encoding="utf-8")
        bar_src = (VIEWS_DIR / "Review" / "Components" / "SpeakingAudioPlayerBar.swift").read_text(encoding="utf-8")

        assert "modelAnswerAudioLocalPath" in pane_src
        assert 'AudioPlayerStatusRow(icon: .volumeSlash, message: "本地示范音频暂不可用")' in pane_src
        assert "modelAnswerAudioLocalPath" in left_src
        assert "isPhraseClipped(" in pane_src
        assert "isPlayEnabled: !hasLoadError" in bar_src
        assert "onRetry:" in bar_src

    def test_speaking_bookmark_buttons_toggle_directly_without_redundant_popover(self) -> None:
        speaking_views = VIEWS_DIR / "Review" / "Speaking"
        model_src = (speaking_views / "SpeakingModelAndDiagnosisPaneView.swift").read_text(encoding="utf-8")
        attempt_src = (speaking_views / "SpeakingUserAttemptPaneView.swift").read_text(encoding="utf-8")
        review_src = (VIEWS_DIR / "Review" / "SpeakingReviewView.swift").read_text(encoding="utf-8")

        for src in (model_src, attempt_src, review_src):
            assert "presentDirectPhrase" not in src
            assert "ReviewClickAnchorResolver" not in src

        assert 'label: isModelClipped ? "取消收录整段示范" : "收入整段示范"' in model_src
        assert 'tooltip: isModelClipped ? "取消收录" : "收入整段示范"' in model_src
        assert 'label: isClipped ? "取消收录" : "收入词句"' in model_src
        assert "onToggleDirectClip(turn.trimmedModelAnswer, turn.trimmedModelAnswer" in model_src
        assert "onToggleUpgradeClip(phrase)" in model_src
        assert "onToggleDirectClip(phrase, context, hint)" in attempt_src
        assert "clipHost.toggleDirectPhrase(" in review_src
        assert "deleteScope: .source(skill: .speaking, sourceTest: sessionTitle)" in review_src
        assert "onClipRemoved: onClipRemoved" in review_src


class TestSpeakingBatchAudioIngestContract:
    def test_batch_audio_ingest_and_single_index_commit_contracts(self) -> None:
        store_src = (APP_SOURCES / "Data" / "AttachmentStore.swift").read_text(encoding="utf-8")
        cli_src = (APP_SOURCES / "CoreCLI" / "main.swift").read_text(encoding="utf-8")

        assert "public func recordCachedMediaBatch(" in store_src
        save_idx_start = store_src.index("private func saveMediaIndexUnlocked(")
        save_idx_end = store_src.index("private static let staticMediaExtensions:", save_idx_start)
        save_idx_body = store_src[save_idx_start:save_idx_end]
        assert ".write(to: tempURL)" in save_idx_body
        assert "options: [.atomic]" not in save_idx_body

        probe_start = cli_src.index("private func probeLocalAudioDurationSeconds(")
        probe_end = cli_src.index("private func resolveExistingFileURL(", probe_start)
        probe_body = cli_src[probe_start:probe_end]
        assert ") async -> Double?" in probe_body
        assert "withTaskGroup(of: Double?.self)" in probe_body
        assert "Task.sleep(for: timeout, clock: .suspending)" in probe_body
        assert "runAsyncSync(" not in probe_body

        ingestor_start = cli_src.index("private struct AudioIngestor {")
        ingestor_end = cli_src.index("private func writeClipListResultJSON(", ingestor_start)
        ingestor_body = cli_src[ingestor_start:ingestor_end]
        assert "withThrowingTaskGroup(of: UniqueAudioOutcome.self)" in ingestor_body
        assert "store.saveAttachment(" in ingestor_body
        assert "store.recordCachedMediaBatch(" in ingestor_body
        assert "saveAndRecordCachedMedia" not in ingestor_body
        assert "saveFileToStore(" not in ingestor_body


@pytest.mark.requires_macos
class TestSpeakingBatchAudioIngestCLI:
    def test_speaking_import_15_turn_batch_ingest_dedup_order_and_single_index_commit(
        self, tmp_path: Path
    ) -> None:
        db_path = tmp_path / "batch_import_15.db"
        attach_dir = tmp_path / "attachments"
        attach_dir.mkdir(parents=True, exist_ok=True)
        index_path = attach_dir / "media_url_index.json"

        # Pre-populate media_url_index.json to simulate an existing populated cache.
        existing_index = {
            f"https://example.invalid/speaking/existing_{idx}.mp3": {
                "path": f"attachments/audio/existing_{idx:04d}.mp3",
                "last_accessed_at": 1_750_000_000,
            }
            for idx in range(250)
        }
        index_path.write_text(json.dumps(existing_index, sort_keys=True), encoding="utf-8")

        shared_prompt_wav = write_test_wav(tmp_path / "shared_prompt.wav", 0.6, seed=101)
        questions: list[dict[str, Any]] = []
        expected_remote_urls: list[str] = []
        for idx in range(1, 16):
            # Reuse the same prompt WAV on turns 1 and 2 to verify batch deduplication.
            if idx in (1, 2):
                q_wav = shared_prompt_wav
            else:
                q_wav = write_test_wav(tmp_path / f"q_{idx:02d}.wav", 0.4 + 0.02 * idx, seed=100 + idx)
            u_wav = write_test_wav(tmp_path / f"u_{idx:02d}.wav", 0.8 + 0.03 * idx, seed=200 + idx)
            q_url = f"https://example.invalid/speaking/import15/q_{idx:02d}.wav"
            u_url = f"https://example.invalid/speaking/import15/u_{idx:02d}.wav"
            expected_remote_urls.extend([q_url, u_url])
            item: dict[str, Any] = {
                "part": 1 if idx <= 5 else (2 if idx == 6 else 3),
                "turn_order": idx,
                "source_question_key": f"batch15__{idx:02d}",
                "examiner_question": f"Batch question {idx}?",
                "question_audio_url": q_url,
                "question_audio_source_file": str(q_wav),
                "user_audio_url": u_url,
                "user_audio_source_file": str(u_wav),
            }
            # Turn 1 provides explicit duration while turn 2 omits it on the same shared file.
            if idx == 1:
                item["question_audio_duration_sec"] = 9.25
            questions.append(item)

        res = _imp(db_path, {
            "source_site": "koolearn",
            "topic_title": "Batch 15-Turn Speaking Import",
            "part_scope": "full_mock",
            "practiced_date": "2026-12-30",
            "capture_fingerprint": "koolearn:speaking:batch15:2026-12-30",
            "questions": questions,
        })
        assert res["turn_count"] == 15
        assert res["recorded_turn_count"] == 15
        assert len(res["ingested_audio_paths"]) == 30

        inspected = _inspect(db_path, "--id", str(res["id"]))
        turns = inspected["turns"]
        assert len(turns) == 15
        expected_order: list[str] = []
        for turn in turns:
            expected_order.append(turn["question_audio_local_path"])
            expected_order.append(turn["user_audio_local_path"])
            assert turn["question_audio_exists"] is True
            assert turn["user_audio_exists"] is True
            assert isinstance(turn["question_audio_duration_sec"], (int, float)) and turn["question_audio_duration_sec"] > 0
            assert isinstance(turn["user_audio_duration_sec"], (int, float)) and turn["user_audio_duration_sec"] > 0

        assert res["ingested_audio_paths"] == expected_order
        assert turns[0]["question_audio_local_path"] == turns[1]["question_audio_local_path"]
        assert turns[0]["question_audio_duration_sec"] == pytest.approx(9.25, abs=0.01)
        assert turns[1]["question_audio_duration_sec"] == pytest.approx(0.6, abs=0.08)

        updated_index = json.loads(index_path.read_text(encoding="utf-8"))
        assert len(updated_index) == 250 + 30
        for url in expected_remote_urls:
            assert url in updated_index

        leftover_tmps = [p for p in attach_dir.rglob("*.tmp")]
        assert leftover_tmps == []

    def test_speaking_review_update_15_turn_45_files_order_and_preflight_guard(
        self, tmp_path: Path
    ) -> None:
        db_path = tmp_path / "batch_review_45.db"
        attach_dir = tmp_path / "attachments"
        attach_dir.mkdir(parents=True, exist_ok=True)
        index_path = attach_dir / "media_url_index.json"

        existing_index = {
            f"https://example.invalid/speaking/review_seed_{idx}.mp3": {
                "path": f"attachments/audio/review_seed_{idx:04d}.mp3",
                "last_accessed_at": 1_750_000_000,
            }
            for idx in range(250)
        }
        index_bytes = json.dumps(existing_index, sort_keys=True).encode("utf-8")
        index_path.write_bytes(index_bytes)

        sid = _imp(db_path, {
            "source_site": "koolearn",
            "topic_title": "Batch 15-Turn Speaking Review Update",
            "part_scope": "full_mock",
            "practiced_date": "2026-12-30",
            "capture_fingerprint": "koolearn:speaking:review45:2026-12-30",
            "questions": [
                {
                    "part": 1 if idx <= 5 else (2 if idx == 6 else 3),
                    "turn_order": idx,
                    "source_question_key": f"rev45__{idx:02d}",
                    "examiner_question": f"Review question {idx}?",
                }
                for idx in range(1, 16)
            ],
        })["id"]

        turn_payloads: list[dict[str, Any]] = []
        expected_remote_urls: list[str] = []
        for idx in range(1, 16):
            q_wav = write_test_wav(tmp_path / f"rq_{idx:02d}.wav", 0.4, seed=300 + idx)
            u_wav = write_test_wav(tmp_path / f"ru_{idx:02d}.wav", 0.7, seed=400 + idx)
            m_wav = write_test_wav(tmp_path / f"rm_{idx:02d}.wav", 0.9, seed=500 + idx)
            q_url = f"https://example.invalid/speaking/review45/q_{idx:02d}.wav"
            u_url = f"https://example.invalid/speaking/review45/u_{idx:02d}.wav"
            expected_remote_urls.extend([q_url, u_url])
            turn_payloads.append({
                "source_question_key": f"rev45__{idx:02d}",
                "question_audio_url": q_url,
                "question_audio_source_file": str(q_wav),
                "user_audio_url": u_url,
                "user_audio_source_file": str(u_wav),
                "model_answer_audio_source_file": str(m_wav),
                "user_transcript": f"User answer {idx}.",
                "model_answer_text": f"Model answer {idx}.",
            })

        # Preflight failure on turn 15 must leave audio dir empty and media_url_index.json untouched.
        bad_turns = [dict(t) for t in turn_payloads]
        bad_turns[-1]["model_answer_audio_source_file"] = str(tmp_path / "missing_turn15_model.wav")
        index_inode_before = os.stat(index_path).st_ino
        err = _cli_fail(["speaking-review-update", "--db", str(db_path), "--id", str(sid)], db_path, {"turns": bad_turns})
        assert "not found" in err
        audio_dir = attach_dir / "audio"
        assert not audio_dir.exists() or list(audio_dir.iterdir()) == []
        assert os.stat(index_path).st_ino == index_inode_before
        assert index_path.read_bytes() == index_bytes

        # Valid 45-file update succeeds with deterministic turn-and-slot ordering.
        upd = _upd(db_path, sid, {"turns": turn_payloads}, strict=False)
        assert upd["updated"] is True
        assert upd["turns_updated"] == 15
        assert len(upd["ingested_audio_paths"]) == 45

        inspected = _inspect(db_path, "--id", str(sid))
        expected_order: list[str] = []
        for turn in inspected["turns"]:
            expected_order.extend([
                turn["question_audio_local_path"],
                turn["user_audio_local_path"],
                turn["model_answer_audio_local_path"],
            ])
            assert turn["question_audio_exists"] is True
            assert turn["user_audio_exists"] is True
            assert turn["model_answer_audio_exists"] is True

        assert upd["ingested_audio_paths"] == expected_order
        updated_index = json.loads(index_path.read_text(encoding="utf-8"))
        assert len(updated_index) == 250 + 30
        for url in expected_remote_urls:
            assert url in updated_index
        assert [p for p in attach_dir.rglob("*.tmp")] == []

    def test_speaking_batch_import_benchmark_on_populated_index(self, tmp_path: Path) -> None:
        batch_dir = tmp_path / "batch_run"
        serial_dir = tmp_path / "serial_run"
        batch_dir.mkdir(parents=True, exist_ok=True)
        serial_dir.mkdir(parents=True, exist_ok=True)
        batch_db = batch_dir / "bench.db"
        serial_db = serial_dir / "bench.db"

        seed_index = {
            f"https://example.invalid/speaking/bench_seed_{idx}.mp3": {
                "path": f"attachments/audio/bench_seed_{idx:04d}.mp3",
                "last_accessed_at": 1_750_000_000,
            }
            for idx in range(500)
        }
        seed_json = json.dumps(seed_index, sort_keys=True)
        for root in (batch_dir, serial_dir):
            adir = root / "attachments"
            adir.mkdir(parents=True, exist_ok=True)
            (adir / "media_url_index.json").write_text(seed_json, encoding="utf-8")

        wavs: list[tuple[Path, Path, str, str]] = []
        questions: list[dict[str, Any]] = []
        for idx in range(1, 16):
            q_wav = write_test_wav(tmp_path / f"bq_{idx:02d}.wav", 0.5, seed=600 + idx)
            u_wav = write_test_wav(tmp_path / f"bu_{idx:02d}.wav", 0.8, seed=700 + idx)
            q_url = f"https://example.invalid/speaking/bench/q_{idx:02d}.wav"
            u_url = f"https://example.invalid/speaking/bench/u_{idx:02d}.wav"
            wavs.append((q_wav, u_wav, q_url, u_url))
            questions.append({
                "part": 1 if idx <= 5 else (2 if idx == 6 else 3),
                "turn_order": idx,
                "source_question_key": f"bench15__{idx:02d}",
                "examiner_question": f"Bench question {idx}?",
                "question_audio_url": q_url,
                "question_audio_source_file": str(q_wav),
                "user_audio_url": u_url,
                "user_audio_source_file": str(u_wav),
            })

        t0 = time.perf_counter()
        batch_res = _imp(batch_db, {
            "source_site": "koolearn",
            "topic_title": "Bench 15-Turn Import",
            "part_scope": "full_mock",
            "practiced_date": "2026-12-30",
            "capture_fingerprint": "koolearn:speaking:bench15:2026-12-30",
            "questions": questions,
        })
        batch_sec = time.perf_counter() - t0
        assert len(batch_res["ingested_audio_paths"]) == 30

        t1 = time.perf_counter()
        for q_wav, u_wav, q_url, u_url in wavs:
            _cli(
                ["attachment-index"],
                serial_db,
                {"action": "save-file", "kind": "audio", "source_path": str(q_wav), "remote_url": q_url},
            )
            _cli(
                ["attachment-index"],
                serial_db,
                {"action": "save-file", "kind": "audio", "source_path": str(u_wav), "remote_url": u_url},
            )
        serial_sec = time.perf_counter() - t1

        assert batch_sec < serial_sec, (
            f"Expected batched 15-turn speaking-import ({batch_sec:.3f}s) to beat "
            f"30 serial attachment-index save-file writes ({serial_sec:.3f}s)"
        )

