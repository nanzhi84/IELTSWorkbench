from __future__ import annotations

import json
import os
import sqlite3
import subprocess
import time
import wave
from pathlib import Path
from typing import Any

import pytest

REPO_ROOT = Path(__file__).resolve().parent.parent
CLI_BIN = REPO_ROOT / "app" / ".build" / "debug" / "ielts-cli"
FIXTURES_DIR = Path(__file__).resolve().parent / "fixtures"


def _write_test_wav(path: Path, duration_sec: float = 0.5, sample_rate: int = 16_000, byte_seed: int = 0) -> Path:
    """Creates a minimal valid PCM WAV file whose duration AVAudioFile/AVURLAsset can probe deterministically."""
    n_frames = max(160, int(duration_sec * sample_rate))
    # Vary sample pattern slightly by byte_seed so distinct recordings get distinct SHA-256 hashes.
    frame = bytes([(byte_seed & 0xFF), ((byte_seed >> 8) & 0x7F)])
    with wave.open(str(path), "wb") as wf:
        wf.setnchannels(1)
        wf.setsampwidth(2)
        wf.setframerate(sample_rate)
        wf.writeframes(frame * n_frames)
    return path


def _run_cli(
    args: list[str],
    db_path: Path,
    stdin_payload: dict[str, Any] | str | None = None,
    expect_ok: bool = True,
) -> tuple[int, str, str]:
    assert CLI_BIN.exists(), f"Missing ielts-cli binary at {CLI_BIN}; build with swift build --product ielts-cli"
    env = os.environ.copy()
    env["IELTS_DB_PATH"] = str(db_path)
    if isinstance(stdin_payload, dict):
        input_str: str | None = json.dumps(stdin_payload, ensure_ascii=False)
    else:
        input_str = stdin_payload
    proc = subprocess.run(
        [str(CLI_BIN), *args],
        input=input_str,
        text=True,
        capture_output=True,
        env=env,
        cwd=str(REPO_ROOT),
        timeout=30,
    )
    if expect_ok:
        assert proc.returncode == 0, (
            f"ielts-cli {' '.join(args)} failed (code={proc.returncode})\n"
            f"stdout: {proc.stdout}\nstderr: {proc.stderr}"
        )
    return proc.returncode, proc.stdout, proc.stderr


def _run_cli_json(
    args: list[str],
    db_path: Path,
    stdin_payload: dict[str, Any] | str | None = None,
) -> Any:
    _, stdout, _ = _run_cli(args, db_path=db_path, stdin_payload=stdin_payload, expect_ok=True)
    return json.loads(stdout)


def _open_conn(db_path: Path) -> sqlite3.Connection:
    conn = sqlite3.connect(str(db_path), timeout=5.0)
    conn.execute("PRAGMA foreign_keys = ON;")
    return conn


class TestSpeakingCaptureAndSaveCLI:
    def test_parse_capture_and_save_capture_all_speaking_fixtures_and_fingerprint_merge(
        self, tmp_path: Path
    ) -> None:
        db_path = tmp_path / "speaking_fixtures.db"

        fixture_expectations = [
            ("koolearn_speaking_cam16_part1_answer.json", "koolearn:speaking:q:4179:2026-12-07", "part1", 4),
            ("koolearn_speaking_cam16_part1_my_records.json", "koolearn:speaking:q:4179:2026-12-07", "part1", 4),
            ("koolearn_speaking_cam16_part2.json", "koolearn:speaking:q:4180:2026-12-07", "part2", 1),
            ("koolearn_speaking_seasonal_part23.json", "koolearn:speaking:part23:1353:2026-12-07", "part2_3", 3),
        ]

        saved_ids: dict[str, int] = {}
        for filename, expected_fp, expected_scope, min_questions in fixture_expectations:
            raw_text = (FIXTURES_DIR / filename).read_text(encoding="utf-8")
            parsed = _run_cli_json(["parse-capture"], db_path, stdin_payload=raw_text)
            assert parsed["mode"] == "structured"
            assert parsed["skill"] == "speaking"
            assert parsed["capture_fingerprint"] == expected_fp
            assert parsed["part_scope"] == expected_scope
            assert len(parsed["questions"]) >= min_questions

            saved = _run_cli_json(["save-capture"], db_path, stdin_payload=raw_text)
            assert saved["mode"] == "speaking"
            assert isinstance(saved["id"], int) and saved["id"] > 0
            saved_ids[filename] = saved["id"]

        # Part 1 answer & my_records share the same deterministic fingerprint -> merged into 1 session
        assert (
            saved_ids["koolearn_speaking_cam16_part1_answer.json"]
            == saved_ids["koolearn_speaking_cam16_part1_my_records.json"]
        )
        assert len(set(saved_ids.values())) == 3

        # capture-fingerprint-exists & capture-richness must recognize speaking sessions
        fp_exists = _run_cli_json(
            ["capture-fingerprint-exists"],
            db_path,
            stdin_payload={"fingerprint": "koolearn:speaking:q:4179:2026-12-07"},
        )
        assert fp_exists == {"exists": True}

        richness = _run_cli_json(
            ["capture-richness"],
            db_path,
            stdin_payload={"fingerprint": "koolearn:speaking:q:4179:2026-12-07"},
        )
        assert richness["richness"] is not None
        assert richness["richness"]["tier"] == 3
        assert richness["richness"]["has_uncached_media"] is True

        # Pending inspect lists all 3 ungraded sessions; zero practice_logs created
        pending = _run_cli_json(["speaking-review-inspect", "--db", str(db_path), "--pending"], db_path)
        assert pending["count"] == 3
        for item in pending["items"]:
            assert item["session"]["status"] == "recorded"
            assert item["session"]["band_overall"] is None
            assert item["recorded_turn_count"] >= 1

        with _open_conn(db_path) as conn:
            log_count = conn.execute("SELECT COUNT(*) FROM practice_logs WHERE skill = 'speaking';").fetchone()[0]
            assert log_count == 0


class TestIncrementalSpeakingMergeAndReviewCLI:
    def test_incremental_q1_to_q2_merge_rerecord_reset_and_key_collision_guard(
        self, tmp_path: Path
    ) -> None:
        db_path = tmp_path / "incremental_speaking.db"
        fp = "koolearn:speaking:q:4179:2026-12-07"

        q1_prompt_wav = _write_test_wav(tmp_path / "q1_prompt.wav", duration_sec=0.4, byte_seed=1)
        q1_user_v1_wav = _write_test_wav(tmp_path / "q1_user_v1.wav", duration_sec=1.2, byte_seed=2)
        q1_model_wav = _write_test_wav(tmp_path / "q1_model.wav", duration_sec=1.5, byte_seed=3)
        q2_prompt_wav = _write_test_wav(tmp_path / "q2_prompt.wav", duration_sec=0.5, byte_seed=4)
        q2_user_wav = _write_test_wav(tmp_path / "q2_user.wav", duration_sec=1.1, byte_seed=5)
        q1_user_v2_wav = _write_test_wav(tmp_path / "q1_user_v2.wav", duration_sec=1.4, byte_seed=6)

        # Step 1: Import Q1 only
        imp1 = _run_cli_json(
            ["speaking-import", "--db", str(db_path)],
            db_path,
            stdin_payload={
                "source_site": "koolearn",
                "topic_title": "C16-T1-P1 Work or study",
                "part_scope": "part1",
                "practiced_date": "2026-12-07",
                "capture_fingerprint": fp,
                "source_url": "https://liuxue.koolearn.com/ielts/speak/4179.html",
                "questions": [
                    {
                        "part": 1,
                        "turn_order": 1,
                        "source_question_key": "ielts--c16_ky_t1_p1__1",
                        "examiner_question": "Who do you spend most of your time studying with?",
                        "question_audio_url": "https://example.invalid/speaking/prompts/p1_q1.mp3",
                        "question_audio_source_file": str(q1_prompt_wav),
                        "user_audio_url": "https://example.invalid/speaking/recordings/ieltsRecord_1001.mp3",
                        "user_audio_source_file": str(q1_user_v1_wav),
                        "recorded_at": "2026-12-07 23:08:00",
                    }
                ],
            },
        )
        session_id = imp1["id"]
        assert imp1["mode"] == "speaking"
        assert imp1["turn_count"] == 1
        assert imp1["recorded_turn_count"] == 1
        assert len(imp1["ingested_audio_paths"]) == 2

        inspected1 = _run_cli_json(
            ["speaking-review-inspect", "--db", str(db_path), "--id", str(session_id)],
            db_path,
        )
        assert inspected1["session"]["status"] == "recorded"
        q1_before = inspected1["turns"][0]
        assert q1_before["question_audio_exists"] is True
        assert q1_before["user_audio_exists"] is True
        assert q1_before["user_audio_duration_sec"] == pytest.approx(1.2, abs=0.05)
        assert q1_before["needs_agy_review"] is True
        q1_v1_local_path = q1_before["user_audio_local_path"]
        q1_prompt_local_path = q1_before["question_audio_local_path"]

        # Step 2: AGY writes verbatim transcript + structured analysis + model answer + TTS audio for Q1
        transcript_v1 = (
            "I usually study alone in library because noisy tables often destract me from finishing my assignments."
        )
        model_answer_q1 = (
            "Honestly, I spend the vast majority of my study time on my own, "
            "as working solo keeps me completely focused without getting sidetracked."
        )
        upd1 = _run_cli_json(
            ["speaking-review-update", "--db", str(db_path), "--id", str(session_id), "--strict"],
            db_path,
            stdin_payload={
                "status": "recorded",
                "turns": [
                    {
                        "source_question_key": "ielts--c16_ky_t1_p1__1",
                        "user_transcript": transcript_v1,
                        "turn_feedback": "study alone in library -> study on my own in the library",
                        "analysis": {
                            "schema_version": 1,
                            "estimated_band": 5.5,
                            "summary": "主体意思清晰，但存在冠词遗漏与重音偏差。",
                            "inline_annotations": [
                                {
                                    "original_slice": "study alone in library",
                                    "replacement": "study on my own in the library",
                                    "category": "grammar",
                                    "note": "单数可数名词 library 前需补定冠词 the",
                                },
                                {
                                    "original_slice": "destract me",
                                    "replacement": "distract me",
                                    "category": "pronunciation",
                                    "note": "重音应落在第二音节，首音节轻读",
                                    "ipa_or_tip": "/dɪˈstrækt/",
                                },
                            ],
                            "pronunciation_notes": ["注意 distract 的双音节重音位置"],
                            "fluency_notes": ["句间停顿略长，可用缓冲词衔接"],
                            "upgrades": [
                                {
                                    "original": "study alone",
                                    "upgraded": "working solo",
                                    "context": "I find working solo keeps me completely focused.",
                                    "meaning_hint": "独自学习/工作",
                                }
                            ],
                            "model_answer_highlights": ["vast majority", "getting sidetracked"],
                            "clippable_phrases": [
                                {
                                    "phrase": "getting sidetracked",
                                    "context": "Working solo keeps me focused without getting sidetracked.",
                                    "meaning_hint": "分心跑偏",
                                }
                            ],
                        },
                        "model_answer_text": model_answer_q1,
                        "model_answer_audio_source_file": str(q1_model_wav),
                    }
                ],
            },
        )
        assert upd1["updated"] is True
        assert upd1["status"] == "recorded"
        assert upd1["linked_log_id"] is None
        assert upd1["turns_updated"] == 1
        assert upd1["alignment_errors"] == []
        assert len(upd1["ingested_audio_paths"]) == 1
        q1_model_local_path = upd1["ingested_audio_paths"][0]

        # Step 3: Incrementally import Q2 ONLY (deliberately using turn_order=1 to verify key-collision guard!)
        imp2 = _run_cli_json(
            ["speaking-import", "--db", str(db_path)],
            db_path,
            stdin_payload={
                "source_site": "koolearn",
                "topic_title": "C16-T1-P1 Work or study",
                "part_scope": "part1",
                "practiced_date": "2026-12-07",
                "capture_fingerprint": fp,
                "questions": [
                    {
                        "part": 1,
                        "turn_order": 1,
                        "source_question_key": "ielts--c16_ky_t1_p1__2",
                        "examiner_question": "What kinds of things do you study with other people?",
                        "question_audio_url": "https://example.invalid/speaking/prompts/p1_q2.mp3",
                        "question_audio_source_file": str(q2_prompt_wav),
                        "user_audio_url": "https://example.invalid/speaking/recordings/ieltsRecord_2002.mp3",
                        "user_audio_source_file": str(q2_user_wav),
                    }
                ],
            },
        )
        assert imp2["id"] == session_id
        assert imp2["turn_count"] == 2
        assert imp2["recorded_turn_count"] == 2

        inspected2 = _run_cli_json(
            ["speaking-review-inspect", "--db", str(db_path), "--id", str(session_id)],
            db_path,
        )
        turns_by_key = {t["source_question_key"]: t for t in inspected2["turns"]}
        assert set(turns_by_key.keys()) == {"ielts--c16_ky_t1_p1__1", "ielts--c16_ky_t1_p1__2"}
        # Q1 audio + AGY transcript + analysis + model answer MUST be 100% preserved!
        q1_after_q2 = turns_by_key["ielts--c16_ky_t1_p1__1"]
        assert q1_after_q2["user_audio_local_path"] == q1_v1_local_path
        assert q1_after_q2["user_transcript"] == transcript_v1
        assert q1_after_q2["has_analysis_json"] is True
        assert q1_after_q2["model_answer_text"] == model_answer_q1
        assert q1_after_q2["model_answer_audio_local_path"] == q1_model_local_path
        assert q1_after_q2["model_answer_audio_exists"] is True
        assert q1_after_q2["model_answer_audio_duration_sec"] == pytest.approx(1.5, abs=0.05)
        assert q1_after_q2["needs_agy_review"] is False
        # Q2 newly inserted and awaiting AGY review
        q2_turn = turns_by_key["ielts--c16_ky_t1_p1__2"]
        assert q2_turn["user_audio_exists"] is True
        assert q2_turn["needs_agy_review"] is True

        # Step 4: Re-record Q1 with genuinely different audio -> resets stale transcript/analysis, keeps model answer & prompt
        imp3 = _run_cli_json(
            ["speaking-import", "--db", str(db_path)],
            db_path,
            stdin_payload={
                "source_site": "koolearn",
                "topic_title": "C16-T1-P1 Work or study",
                "part_scope": "part1",
                "practiced_date": "2026-12-07",
                "capture_fingerprint": fp,
                "questions": [
                    {
                        "part": 1,
                        "turn_order": 1,
                        "source_question_key": "ielts--c16_ky_t1_p1__1",
                        "examiner_question": "Who do you spend most of your time studying with?",
                        "user_audio_url": "https://example.invalid/speaking/recordings/ieltsRecord_3003.mp3",
                        "user_audio_source_file": str(q1_user_v2_wav),
                    }
                ],
            },
        )
        assert imp3["id"] == session_id
        assert imp3["turn_count"] == 2

        inspected3 = _run_cli_json(
            ["speaking-review-inspect", "--db", str(db_path), "--id", str(session_id)],
            db_path,
        )
        turns_after_rerecord = {t["source_question_key"]: t for t in inspected3["turns"]}
        q1_rerecorded = turns_after_rerecord["ielts--c16_ky_t1_p1__1"]
        assert q1_rerecorded["user_audio_local_path"] != q1_v1_local_path
        assert q1_rerecorded["user_audio_exists"] is True
        assert q1_rerecorded["user_transcript"] == ""
        assert q1_rerecorded["turn_feedback"] == ""
        assert q1_rerecorded["has_analysis_json"] is False
        assert q1_rerecorded["needs_agy_review"] is True
        # Question audio and model answer + TTS survive re-recording!
        assert q1_rerecorded["question_audio_local_path"] == q1_prompt_local_path
        assert q1_rerecorded["model_answer_text"] == model_answer_q1
        assert q1_rerecorded["model_answer_audio_local_path"] == q1_model_local_path
        # Q2 completely untouched
        assert turns_after_rerecord["ielts--c16_ky_t1_p1__2"]["user_audio_local_path"] == q2_turn["user_audio_local_path"]

    def test_strict_validation_rejects_misaligned_annotations_and_lenient_turn_ids_decode(
        self, tmp_path: Path
    ) -> None:
        db_path = tmp_path / "strict_speaking.db"
        u_wav = _write_test_wav(tmp_path / "u.wav", duration_sec=0.8, byte_seed=11)

        imp = _run_cli_json(
            ["speaking-import", "--db", str(db_path)],
            db_path,
            stdin_payload={
                "topic_title": "Strict Alignment Check",
                "capture_fingerprint": "koolearn:speaking:q:9999:2026-12-07",
                "questions": [
                    {
                        "part": 1,
                        "turn_order": 1,
                        "source_question_key": "q_strict_1",
                        "examiner_question": "Do you like reading?",
                        "user_audio_source_file": str(u_wav),
                    }
                ],
            },
        )
        session_id = imp["id"]
        turn_id = _run_cli_json(
            ["speaking-review-inspect", "--db", str(db_path), "--id", str(session_id)],
            db_path,
        )["turns"][0]["id"]

        # 1. Misaligned inline_annotations rejected under --strict without mutating DB
        code1, _, stderr1 = _run_cli(
            ["speaking-review-update", "--db", str(db_path), "--id", str(session_id), "--strict"],
            db_path,
            stdin_payload={
                "turns": [
                    {
                        "turn_id": turn_id,
                        "user_transcript": "Yes I enjoy novels.",
                        "analysis": {
                            "schema_version": 1,
                            "inline_annotations": [
                                {
                                    "original_slice": "nonexistent phrase",
                                    "replacement": "real phrase",
                                    "category": "lexical",
                                }
                            ],
                        },
                    }
                ]
            },
            expect_ok=False,
        )
        assert code1 != 0
        assert "Strict alignment validation failed" in stderr1

        # 2. model_answer_highlights against empty model_answer_text rejected under --strict
        code2, _, stderr2 = _run_cli(
            ["speaking-review-update", "--db", str(db_path), "--id", str(session_id), "--strict"],
            db_path,
            stdin_payload={
                "turns": [
                    {
                        "turn_id": turn_id,
                        "user_transcript": "Yes I enjoy novels.",
                        "model_answer_text": "",
                        "analysis": {
                            "schema_version": 1,
                            "model_answer_highlights": ["avid reader"],
                        },
                    }
                ]
            },
            expect_ok=False,
        )
        assert code2 != 0
        assert "model_answer_text is empty" in stderr2

        # Verify DB remained untouched after both strict rejections
        after_fail = _run_cli_json(
            ["speaking-review-inspect", "--db", str(db_path), "--id", str(session_id)],
            db_path,
        )
        assert after_fail["turns"][0]["user_transcript"] == ""

        # 3. Missing explicit turn_id throws clear error
        code3, _, stderr3 = _run_cli(
            ["speaking-review-update", "--db", str(db_path), "--id", str(session_id), "--strict"],
            db_path,
            stdin_payload={"turns": [{"turn_id": 99999, "user_transcript": "Nope"}]},
            expect_ok=False,
        )
        assert code3 != 0
        assert "99999" in stderr3

        # 4. Stringified numeric fields + "id" alias decode cleanly without silently dropping the turn
        ok_upd = _run_cli_json(
            ["speaking-review-update", "--db", str(db_path), "--id", str(session_id), "--strict"],
            db_path,
            stdin_payload={
                "turns": [
                    {
                        "id": str(turn_id),
                        "part": "1",
                        "turn_order": "1",
                        "user_transcript": "Yes, I really enjoy reading mystery novels.",
                        "model_answer_text": "I'm quite an avid reader, especially when it comes to detective fiction.",
                        "model_answer_audio_duration_sec": "11.5",
                        "analysis": {
                            "schema_version": 1,
                            "summary": "表达自然流畅。",
                            "model_answer_highlights": ["avid reader"],
                        },
                    }
                ]
            },
        )
        assert ok_upd["turns_updated"] == 1
        assert ok_upd["alignment_errors"] == []


class TestDashboardIsolationSwitcherAndPruneProtection:
    def test_ungraded_speaking_does_not_corrupt_dashboard_and_attachments_survive_prune(
        self, tmp_path: Path
    ) -> None:
        db_path = tmp_path / "dashboard_isolation.db"
        q_wav = _write_test_wav(tmp_path / "q.wav", duration_sec=0.4, byte_seed=21)
        u_wav = _write_test_wav(tmp_path / "u.wav", duration_sec=0.9, byte_seed=22)
        m_wav = _write_test_wav(tmp_path / "m.wav", duration_sec=1.3, byte_seed=23)

        # 1. Seed a recorded (ungraded) speaking session with all 3 local audio types
        imp = _run_cli_json(
            ["speaking-import", "--db", str(db_path)],
            db_path,
            stdin_payload={
                "source_site": "koolearn",
                "topic_title": "C16-T1-P1 一起工作/学习的人",
                "part_scope": "part1",
                "practiced_date": "2026-12-07",
                "capture_fingerprint": "koolearn:speaking:q:4179:2026-12-07",
                "questions": [
                    {
                        "part": 1,
                        "turn_order": 1,
                        "source_question_key": "ielts--c16_ky_t1_p1__1",
                        "examiner_question": "Who do you spend most of your time studying with?",
                        "question_audio_source_file": str(q_wav),
                        "user_audio_source_file": str(u_wav),
                    }
                ],
            },
        )
        recorded_id = imp["id"]

        # Attach model-answer TTS audio (NOT in media_url_index.json!) while still 'recorded'
        _run_cli_json(
            ["speaking-review-update", "--db", str(db_path), "--id", str(recorded_id), "--strict"],
            db_path,
            stdin_payload={
                "status": "recorded",
                "turns": [
                    {
                        "source_question_key": "ielts--c16_ky_t1_p1__1",
                        "user_transcript": "I study by myself most of the time.",
                        "model_answer_text": "I mostly study on my own because it helps me stay in the zone.",
                        "model_answer_audio_source_file": str(m_wav),
                    }
                ],
            },
        )

        # 2. Seed one legacy graded AGY voice session directly in SQLite (verifying SOP 3 compatibility)
        with _open_conn(db_path) as conn:
            cur = conn.execute(
                """
                INSERT INTO speaking_sessions (
                    practiced_date, topic_title, duration_min,
                    band_overall, fc_score, lr_score, gra_score, p_score, summary_md
                )
                VALUES ('2026-12-05', 'Legacy AGY Voice Mock', 14, 6.5, 6.5, 6.0, 6.5, 6.5, 'Solid baseline.');
                """
            )
            legacy_id = cur.lastrowid
            conn.execute(
                """
                INSERT INTO practice_logs (
                    practiced_date, skill, source_site, test_name, duration_min,
                    band_score, criteria_json, speaking_session_id
                )
                VALUES (
                    '2026-12-05', 'speaking', 'agy_voice', 'Legacy AGY Voice Mock', 14,
                    6.5, '{"FC":6.5,"LR":6.0,"GRA":6.5,"P":6.5}', ?
                );
                """,
                (legacy_id,),
            )
            conn.commit()

        # 3. Dashboard diagnostics MUST exclude the 'recorded' session completely
        diag_before = _run_cli_json(["dashboard-diagnostics"], db_path)
        assert diag_before["speaking_criteria"]["session_count"] == 1
        assert diag_before["speaking_criteria"]["fc"] == pytest.approx(6.5)
        assert diag_before["speaking_criteria"]["lr"] == pytest.approx(6.0)
        assert len(diag_before["recent_speaking"]) == 1
        assert diag_before["recent_speaking"][0]["topic_title"] == "Legacy AGY Voice Mock"

        snap_before = _run_cli_json(["dashboard-snapshot"], db_path)
        assert snap_before["skills"]["speaking"] == pytest.approx(6.5)

        # 4. Review switcher displays "待批改" for ungraded and "6.5" for graded
        switcher = _run_cli_json(
            ["review-switcher-inspect", "--db", str(db_path), "--segment", "speaking"],
            db_path,
        )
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
        assert leaf_scores[recorded_id] == "待批改"
        assert leaf_scores[legacy_id] == "6.5"

        # 5. Orphan attachment pruning deletes ONLY an unreferenced stray file and protects all 3 speaking audios
        stray_audio = tmp_path / "attachments" / "audio" / "deadbeefdeadbeef.mp3"
        stray_audio.parent.mkdir(parents=True, exist_ok=True)
        stray_audio.write_bytes(b"ID3dummy-stray-audio")
        old_time = time.time() - 3600
        os.utime(stray_audio, (old_time, old_time))

        # Backdate all real audio files too so only DB references protect them (NOT grace period!)
        inspected_pre_prune = _run_cli_json(
            ["speaking-review-inspect", "--db", str(db_path), "--id", str(recorded_id)],
            db_path,
        )
        t0 = inspected_pre_prune["turns"][0]
        for key in ("question_audio_abs_path", "user_audio_abs_path", "model_answer_audio_abs_path"):
            p = Path(t0[key])
            assert p.exists(), f"Expected audio file to exist before prune: {p}"
            os.utime(p, (old_time, old_time))

        pruned = _run_cli_json(["attachment-prune"], db_path, stdin_payload={"minimum_age_seconds": 60})
        assert pruned["deleted"] == 1
        assert not stray_audio.exists()
        for key in ("question_audio_abs_path", "user_audio_abs_path", "model_answer_audio_abs_path"):
            assert Path(t0[key]).exists(), f"Referenced speaking audio was wrongly pruned: {key}"

        # 6. Grade the recorded session -> upserts single practice_logs row & updates dashboard
        graded = _run_cli_json(
            ["speaking-review-update", "--db", str(db_path), "--id", str(recorded_id), "--strict"],
            db_path,
            stdin_payload={
                "status": "graded",
                "band_overall": 7.0,
                "fc_score": 7.0,
                "lr_score": 7.0,
                "gra_score": 7.0,
                "p_score": 7.0,
                "summary_md": "流畅度与用词明显提升。",
                "review": {
                    "schema_version": 1,
                    "executive_diagnosis": "回答自然，结构完整。",
                    "criteria": [
                        {"code": "FC", "score": 7.0, "summary": "流畅自然", "code_tokens": ["极少停顿"]},
                        {"code": "LR", "score": 7.0, "summary": "搭配恰当", "code_tokens": ["stay in the zone"]},
                        {"code": "GRA", "score": 7.0, "summary": "语法准确", "code_tokens": ["复合句稳定"]},
                        {"code": "P", "score": 7.0, "summary": "重音清晰", "code_tokens": ["语调自然"]},
                    ],
                    "next_rules": [
                        {"title": "Part 1 展开 3 句", "detail": "观点 + 原因 + 细节例子。"}
                    ],
                },
            },
        )
        assert graded["status"] == "graded"
        assert isinstance(graded["linked_log_id"], int) and graded["linked_log_id"] > 0
        assert graded["has_review_json"] is True

        # Re-updating the graded session reuses the same linked practice_logs row (no duplicates)
        graded2 = _run_cli_json(
            ["speaking-review-update", "--db", str(db_path), "--id", str(recorded_id), "--strict"],
            db_path,
            stdin_payload={"band_overall": 7.5, "fc_score": 7.5},
        )
        assert graded2["linked_log_id"] == graded["linked_log_id"]

        with _open_conn(db_path) as conn:
            cnt = conn.execute(
                "SELECT COUNT(*), MAX(band_score) FROM practice_logs WHERE speaking_session_id = ?;",
                (recorded_id,),
            ).fetchone()
            assert cnt == (1, 7.5)

        diag_after = _run_cli_json(["dashboard-diagnostics"], db_path)
        assert diag_after["speaking_criteria"]["session_count"] == 2
        assert len(diag_after["recent_speaking"]) == 2

        pending_after = _run_cli_json(
            ["speaking-review-inspect", "--db", str(db_path), "--pending"],
            db_path,
        )
        assert pending_after["count"] == 0


class TestSpeakingAuditAndAttachmentSaveFileCLI:
    def test_obs_audit_draft_speaking_and_attachment_index_save_file(self, tmp_path: Path) -> None:
        db_path = tmp_path / "audit_speaking.db"
        sample_wav = _write_test_wav(tmp_path / "tts_sample.wav", duration_sec=0.6, byte_seed=99)

        # attachment-index save-file ingests file into content-addressed store + records URL index
        saved = _run_cli_json(
            ["attachment-index"],
            db_path,
            stdin_payload={
                "action": "save-file",
                "kind": "audio",
                "source_path": str(sample_wav),
                "extension": "wav",
                "remote_url": "https://example.invalid/speaking/recordings/ieltsRecord_999.wav",
            },
        )
        rel = saved["relative_path"]
        assert rel.startswith("attachments/audio/") and rel.endswith(".wav")
        assert (tmp_path / rel).exists()

        lookup = _run_cli_json(
            ["attachment-index"],
            db_path,
            stdin_payload={
                "action": "lookup",
                "remote_url": "https://example.invalid/speaking/recordings/ieltsRecord_999.wav",
            },
        )
        assert lookup["relative_path"] == rel

        # obs-audit-draft speaking: empty vs uncached vs clean cached
        empty_audit = _run_cli_json(
            ["obs-audit-draft"],
            db_path,
            stdin_payload={"mode": "speaking", "topic_title": "Empty", "questions": []},
        )
        assert any(a["code"] == "empty_speaking_questions" for a in empty_audit["anomalies"])

        uncached_audit = _run_cli_json(
            ["obs-audit-draft"],
            db_path,
            stdin_payload={
                "mode": "speaking",
                "topic_title": "Uncached",
                "part_scope": "part1",
                "questions": [
                    {
                        "part": 1,
                        "turn_order": 1,
                        "examiner_question": "Where do you live?",
                        "user_audio_url": "https://example.invalid/speaking/recordings/ieltsRecord_1.mp3",
                    }
                ],
            },
        )
        assert any(a["code"] == "uncached_speaking_user_audio" for a in uncached_audit["anomalies"])

        clean_audit = _run_cli_json(
            ["obs-audit-draft"],
            db_path,
            stdin_payload={
                "mode": "speaking",
                "topic_title": "Clean",
                "part_scope": "part1",
                "check_local_media_cache": True,
                "questions": [
                    {
                        "part": 1,
                        "turn_order": 1,
                        "examiner_question": "Where do you live?",
                        "question_audio_local_path": rel,
                        "user_audio_local_path": rel,
                    }
                ],
            },
        )
        assert clean_audit["anomalies"] == []
        assert clean_audit["richness_tier"] == 3
        assert clean_audit["metrics"]["kind"] == "speaking_part1"

    def test_strict_empty_json_clearing_and_side_effect_free_multiturn_preflight(
        self, tmp_path: Path
    ) -> None:
        db_path = tmp_path / "preflight_guard.db"
        audio_dir = tmp_path / "attachments" / "audio"

        valid_wav = _write_test_wav(tmp_path / "valid_turn1.wav", duration_sec=0.8, byte_seed=77)
        missing_wav = tmp_path / "does_not_exist.wav"

        # 1. speaking-import must fail before copying Q1's audio if Q2 references a missing file.
        rc_imp, _, err_imp = _run_cli(
            ["speaking-import", "--db", str(db_path)],
            db_path=db_path,
            stdin_payload={
                "source_site": "koolearn",
                "topic_title": "Preflight Import Check",
                "part_scope": "part1",
                "capture_fingerprint": "koolearn:speaking:q:9001:2026-12-07",
                "questions": [
                    {
                        "part": 1,
                        "turn_order": 1,
                        "source_question_key": "preflight__1",
                        "examiner_question": "Q1?",
                        "user_audio_source_file": str(valid_wav),
                    },
                    {
                        "part": 1,
                        "turn_order": 2,
                        "source_question_key": "preflight__2",
                        "examiner_question": "Q2?",
                        "user_audio_source_file": str(missing_wav),
                    },
                ],
            },
            expect_ok=False,
        )
        assert rc_imp != 0
        assert "not found" in err_imp
        assert not audio_dir.exists() or list(audio_dir.iterdir()) == []

        # Create clean 1-turn session without local audio yet
        imp_ok = _run_cli_json(
            ["speaking-import", "--db", str(db_path)],
            db_path,
            stdin_payload={
                "source_site": "koolearn",
                "topic_title": "Preflight Update Check",
                "part_scope": "part1",
                "capture_fingerprint": "koolearn:speaking:q:9002:2026-12-07",
                "questions": [
                    {
                        "part": 1,
                        "turn_order": 1,
                        "source_question_key": "preflight_upd__1",
                        "examiner_question": "Do you enjoy reading?",
                    }
                ],
            },
        )
        sid = imp_ok["id"]

        # 2. speaking-review-update with valid Turn 1 audio + missing Turn 2 audio leaves audio_dir untouched.
        rc_upd1, _, err_upd1 = _run_cli(
            ["speaking-review-update", "--db", str(db_path), "--id", str(sid), "--strict"],
            db_path=db_path,
            stdin_payload={
                "turns": [
                    {
                        "source_question_key": "preflight_upd__1",
                        "model_answer_audio_source_file": str(valid_wav),
                    },
                    {
                        "source_question_key": "preflight_upd__2",
                        "examiner_question": "What books do you read?",
                        "model_answer_audio_source_file": str(missing_wav),
                    },
                ]
            },
            expect_ok=False,
        )
        assert rc_upd1 != 0
        assert "not found" in err_upd1
        assert not audio_dir.exists() or list(audio_dir.iterdir()) == []

        # 3. speaking-review-update with valid Turn 1 audio + unmatched Turn 2 lacking examiner_question leaves audio_dir untouched.
        rc_upd2, _, err_upd2 = _run_cli(
            ["speaking-review-update", "--db", str(db_path), "--id", str(sid)],
            db_path=db_path,
            stdin_payload={
                "turns": [
                    {
                        "source_question_key": "preflight_upd__1",
                        "model_answer_audio_source_file": str(valid_wav),
                    },
                    {
                        "source_question_key": "unmatched_no_question",
                    },
                ]
            },
            expect_ok=False,
        )
        assert rc_upd2 != 0
        assert "examiner_question" in err_upd2
        assert not audio_dir.exists() or list(audio_dir.iterdir()) == []

        # 4. --strict allows clearing review_json/analysis_json via "{}" and review/analysis via {}.
        cleared_str = _run_cli_json(
            ["speaking-review-update", "--db", str(db_path), "--id", str(sid), "--strict"],
            db_path,
            stdin_payload={
                "review_json": "{}",
                "turns": [
                    {
                        "source_question_key": "preflight_upd__1",
                        "analysis_json": "{}",
                    }
                ],
            },
        )
        assert cleared_str["updated"] is True
        assert cleared_str["has_review_json"] is False
        assert cleared_str["alignment_errors"] == []

        cleared_obj = _run_cli_json(
            ["speaking-review-update", "--db", str(db_path), "--id", str(sid), "--strict"],
            db_path,
            stdin_payload={
                "review": {},
                "turns": [
                    {
                        "source_question_key": "preflight_upd__1",
                        "analysis": {},
                    }
                ],
            },
        )
        assert cleared_obj["updated"] is True
        assert cleared_obj["has_review_json"] is False
        assert cleared_obj["alignment_errors"] == []


class TestSpeakingUpgradeCleanContract:
    def test_upgrades_persist_without_reason_and_view_renders_pure_two_column_rows(
        self, tmp_path: Path
    ) -> None:
        db_path = tmp_path / "speaking_upgrade_clean.db"
        u_wav = _write_test_wav(tmp_path / "u_clean.wav", duration_sec=0.9, byte_seed=41)

        imp = _run_cli_json(
            ["speaking-import", "--db", str(db_path)],
            db_path,
            stdin_payload={
                "source_site": "koolearn",
                "topic_title": "C16-T1-P1 Work or study",
                "part_scope": "part1",
                "practiced_date": "2026-12-08",
                "capture_fingerprint": "koolearn:speaking:q:4179:2026-12-08",
                "questions": [
                    {
                        "part": 1,
                        "turn_order": 1,
                        "source_question_key": "upgrade_clean__1",
                        "examiner_question": "Who do you spend most of your time studying with?",
                        "user_audio_source_file": str(u_wav),
                    }
                ],
            },
        )
        sid = imp["id"]

        # Include a legacy "reason" key on the first item to confirm lenient decoding ignores & strips it.
        upgrades_payload = [
            {
                "original": "study alone in library",
                "upgraded": "study on my own at the library",
                "reason": "legacy commentary should be ignored and omitted on re-encode",
                "context": "To be honest, I prefer to study on my own at the library.",
                "meaning_hint": "独自在图书馆学习",
            },
            {
                "original": "",
                "upgraded": "team up with classmates",
                "context": "That said, I occasionally team up with classmates before exams.",
                "meaning_hint": "和同学组队学习",
            },
        ]
        upd = _run_cli_json(
            ["speaking-review-update", "--db", str(db_path), "--id", str(sid), "--strict"],
            db_path,
            stdin_payload={
                "status": "recorded",
                "turns": [
                    {
                        "source_question_key": "upgrade_clean__1",
                        "user_transcript": "I usually study alone in library before exams.",
                        "model_answer_text": (
                            "To be honest, I prefer to study on my own at the library. "
                            "That said, I occasionally team up with classmates before exams."
                        ),
                        "analysis": {
                            "schema_version": 1,
                            "estimated_band": 5.5,
                            "summary": "立场清晰，表达可进一步升档。",
                            "upgrades": upgrades_payload,
                        },
                    }
                ],
            },
        )
        assert upd["updated"] is True
        assert upd["alignment_errors"] == []

        with _open_conn(db_path) as conn:
            raw_analysis = conn.execute(
                "SELECT analysis_json FROM speaking_turns WHERE session_id = ?;",
                (sid,),
            ).fetchone()[0]
        decoded = json.loads(raw_analysis)
        assert len(decoded["upgrades"]) == 2
        for item in decoded["upgrades"]:
            assert set(item.keys()) == {"original", "upgraded", "context", "meaning_hint"}
            assert "reason" not in item
        assert decoded["upgrades"][0] == {
            "original": "study alone in library",
            "upgraded": "study on my own at the library",
            "context": "To be honest, I prefer to study on my own at the library.",
            "meaning_hint": "独自在图书馆学习",
        }
        assert decoded["upgrades"][1] == {
            "original": "",
            "upgraded": "team up with classmates",
            "context": "That said, I occasionally team up with classmates before exams.",
            "meaning_hint": "和同学组队学习",
        }

        # Verify `SpeakingUpgradeItem` model omits `reason` while keeping `meaning_hint` & `context`.
        review_models_src = (
            REPO_ROOT / "app" / "Sources" / "Data" / "SpeakingReviewModels.swift"
        ).read_text(encoding="utf-8")
        upgrade_item_start = review_models_src.index("public struct SpeakingUpgradeItem:")
        upgrade_item_end = review_models_src.index("public struct SpeakingClippablePhrase:")
        upgrade_item_block = review_models_src[upgrade_item_start:upgrade_item_end]
        assert "reason" not in upgrade_item_block
        assert "public let meaningHint: String" in upgrade_item_block
        assert "public let context: String" in upgrade_item_block

        # Verify Speaking prepared model omits `reason` and resolves `noteHint` from `meaningHint` / `原表达`.
        prepared_src = (
            REPO_ROOT / "app" / "Sources" / "Views" / "Review" / "Speaking" / "SpeakingReviewPreparedModels.swift"
        ).read_text(encoding="utf-8")
        assert "let reason: String" not in prepared_src
        assert "item.reason" not in prepared_src
        assert "let meaningHint = item.meaningHint.trimmingCharacters(in: .whitespacesAndNewlines)" in prepared_src
        assert '"原表达：\\(orig)"' in prepared_src

        # Verify Speaking right pane renders pure 2-column upgrade rows with NO `detail:` / `reason`.
        pane_src = (
            REPO_ROOT
            / "app"
            / "Sources"
            / "Views"
            / "Review"
            / "Speaking"
            / "SpeakingModelAndDiagnosisPaneView.swift"
        ).read_text(encoding="utf-8")
        upgrade_table_start = pane_src.index("private func upgradeComparisonTable(")
        upgrade_table_end = pane_src.index("private func upgradeClipContext(")
        upgrade_table_block = pane_src[upgrade_table_start:upgrade_table_end]
        assert "phrase.reason" not in pane_src
        assert "detailMenuTitle" not in pane_src
        assert "升档理由" not in pane_src
        assert "detail:" not in upgrade_table_block
        assert "reason" not in upgrade_table_block
        assert 'leftHeader: "原表达"' in upgrade_table_block
        assert 'rightHeader: "升档表达"' in upgrade_table_block
        assert "onClipUpgrade(phrase, rect)" in upgrade_table_block

    def test_speaking_right_pane_decouples_session_diagnosis_into_dual_title_tabs(self) -> None:
        pane_src = (
            REPO_ROOT
            / "app"
            / "Sources"
            / "Views"
            / "Review"
            / "Speaking"
            / "SpeakingModelAndDiagnosisPaneView.swift"
        ).read_text(encoding="utf-8")
        left_src = (
            REPO_ROOT
            / "app"
            / "Sources"
            / "Views"
            / "Review"
            / "Speaking"
            / "SpeakingUserAttemptPaneView.swift"
        ).read_text(encoding="utf-8")

        # Unified terminology: `示范作答` + `整场诊断` via shared typographic `ReviewPaneTitleTabs`
        assert "ReviewPaneTitleTabs(" in pane_src
        assert 'primaryTitle: "示范作答"' in pane_src
        assert 'secondaryTitle: "整场诊断"' in pane_src
        assert '"示范回答"' not in pane_src
        assert "Band 7+ 示范" in pane_src
        assert "mirrorMetaSlot(" in pane_src

        # Retained GPU-composited stage keeps `示范作答` and `整场诊断` warm in separate ScrollViews
        stage_start = pane_src.index("private func turnAndSessionStage(")
        model_start = pane_src.index("private func modelAnswerScrollView(")
        diag_start = pane_src.index("private var sessionDiagnosisScrollView:")
        empty_start = pane_src.index("// MARK: - Empty-Turns Fallback", diag_start)

        stage_body = pane_src[stage_start:model_start]
        model_branch = pane_src[model_start:diag_start]
        diag_branch = pane_src[diag_start:empty_start]

        assert "ReviewRetainedTabStage(" in stage_body
        assert "upgradeComparisonTable(" in model_branch
        assert "sessionDiagnosisContent" not in model_branch
        assert "ReviewNextRulesList(" not in model_branch

        assert "sessionDiagnosisContent" in diag_branch
        assert "ReviewNextRulesList(" in diag_branch
        # Speaking left (`我的作答`) and right (`示范作答` / `整场诊断`) all use `24pt` (`DS.Space.s6`) below header, matching Writing
        assert "onPromptSlotHeightChanged(nextHeight)\n                        }\n                        .padding(.top, DS.Space.s6)" in left_src
        assert ".padding(.top, DS.Space.s6)" in model_branch
        assert ".padding(.top, DS.Space.s6)" in diag_branch
        # Separate scroll view for diagnosis means switching turns on left never scrolls diagnosis
        assert "topScrollToken" not in diag_branch


