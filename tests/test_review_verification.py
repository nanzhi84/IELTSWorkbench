from __future__ import annotations

import hashlib
import json
import os
import plistlib
import re
import sqlite3
import stat
import wave
from pathlib import Path
from typing import Any

import pytest

from conftest import (
    APP_SOURCES,
    REPO_ROOT,
    VIEWS_DIR,
    compile_and_run_swift,
    extract_brace_block,
    extract_class_body,
    extract_method_body,
    init_db,
    open_conn,
    run_cli_json,
    run_cli_raw,
)
from test_design_system_lint import strip_swift_comments_and_strings


def _write_test_wav(path: Path, duration_sec: float = 0.4, sample_rate: int = 16_000, seed: int = 1) -> Path:
    n_frames = max(160, int(duration_sec * sample_rate))
    frame = bytes([(seed & 0xFF), ((seed >> 8) & 0x7F)])
    with wave.open(str(path), "wb") as wf:
        wf.setnchannels(1)
        wf.setsampwidth(2)
        wf.setframerate(sample_rate)
        wf.writeframes(frame * n_frames)
    return path


def _run_swift_data_json(tmp_path: Path, name: str, source: str, args: list[str] | None = None) -> dict[str, Any]:
    out = compile_and_run_swift(
        tmp_path,
        name,
        source,
        modules=("IELTSData",),
        parse_as_library=True,
        run_args=args,
        run_timeout=30.0,
    )
    return json.loads(out)


def _seed_listening_log(db_path: Path) -> tuple[int, int]:
    with open_conn(db_path) as conn:
        log_id = int(
            conn.execute(
                "INSERT INTO practice_logs (practiced_date, skill, test_name, raw_score, band_score, total_questions) "
                "VALUES ('2026-12-10', 'listening', '剑18 Test 1 Listening', 32, 7.5, 40);"
            ).lastrowid
        )
        qitem_id = int(
            conn.execute(
                "INSERT INTO question_items (log_id, q_num, part, question_type, question_text, user_answer, "
                "correct_answer, is_correct, is_guessed, agy_error_type, agy_diagnosis) "
                "VALUES (?, 14, 2, 'gap_fill', 'The gallery opens on {{1}}.', 'Tuesday', 'Thursday', 0, 0, "
                "'distractor_trap', 'Missed speaker self-correction.');",
                (log_id,),
            ).lastrowid
        )
        conn.execute(
            "INSERT INTO practice_materials (log_id, part, title, content_blocks_json, audio_local_path) "
            "VALUES (?, 2, 'Part 2', '[{\"id\":\"p2-b1\",\"label\":\"Speaker\",\"text\":\"Actually it opens on Thursday.\"}]', "
            "'attachments/audio/p2.mp3');",
            (log_id,),
        )
        conn.commit()
    return log_id, qitem_id


def _seed_reading_log(db_path: Path) -> tuple[int, int]:
    blocks = [
        {
            "id": "p1-a",
            "label": "A",
            "text": "Early coastal settlements relied heavily on seasonal tidal marshes for sustainable foraging.",
        },
        {
            "id": "p1-b",
            "label": "B",
            "text": "Researchers starting a new survey discovered that the island's stone causeway survived centuries.",
        },
    ]
    with open_conn(db_path) as conn:
        log_id = int(
            conn.execute(
                "INSERT INTO practice_logs (practiced_date, skill, test_name, raw_score, band_score, total_questions) "
                "VALUES ('2026-12-10', 'reading', '剑18 Test 1 Reading', 31, 7.0, 40);"
            ).lastrowid
        )
        qitem_id = int(
            conn.execute(
                "INSERT INTO question_items (log_id, q_num, part, question_type, question_text, user_answer, "
                "correct_answer, is_correct, is_guessed, agy_error_type, agy_diagnosis) "
                "VALUES (?, 6, 1, 'gap_fill', 'Communities depended on {{1}}.', 'rivers', 'tidal marshes', 0, 0, "
                "'paraphrase_miss', 'Missed lexical paraphrase for relied heavily on.');",
                (log_id,),
            ).lastrowid
        )
        conn.execute(
            "INSERT INTO practice_materials (log_id, part, title, content_blocks_json) VALUES (?, 1, 'Passage 1', ?);",
            (log_id, json.dumps(blocks, ensure_ascii=False)),
        )
        conn.commit()
    return log_id, qitem_id


SAMPLE_WRITING_ESSAY = (
    "Public transportation funding is rising very fast in modern cities today. "
    "Many citizens believe that free subway systems can reduce traffic congestion significantly. "
    "However, local governments often struggle with huge maintenance costs over time."
)


def _seed_writing_submission(db_path: Path, *, review_json: str = "{}", status: str = "graded") -> int:
    with open_conn(db_path) as conn:
        sub_id = int(
            conn.execute(
                "INSERT INTO writing_submissions ("
                "task_type, test_name, prompt_text, essay_text, word_count, duration_sec, status, "
                "band_overall, tr_score, cc_score, lr_score, gra_score, feedback_md, review_json"
                ") VALUES ('task2', '剑18 Test 2 Task 2', 'Should public transport be free?', ?, ?, 1800, ?, "
                "6.0, 6.0, 6.0, 6.0, 6.0, 'Initial feedback.', ?);",
                (SAMPLE_WRITING_ESSAY, len(SAMPLE_WRITING_ESSAY.split()), status, review_json),
            ).lastrowid
        )
        conn.commit()
    return sub_id


def _build_valid_writing_review() -> dict[str, Any]:
    s1_rw = "Investment in urban public transit has expanded rapidly across contemporary cities."
    return {
        "schema_version": 1,
        "structural_tag": "结构完整",
        "executive_diagnosis": "论点清晰但动词搭配与让步衔接偏弱。",
        "criteria": [
            {"code": "TR", "score": 6.0, "summary": "回应完整", "code_tokens": ["free transit"]},
            {"code": "CC", "score": 6.0, "summary": "衔接自然", "code_tokens": ["However"]},
            {"code": "LR", "score": 6.0, "summary": "用词略平", "code_tokens": ["rising very fast -> expanded rapidly"]},
            {"code": "GRA", "score": 6.0, "summary": "句型单一", "code_tokens": ["simple clause"]},
        ],
        "sentences": [
            {
                "index": 1,
                "paragraph_index": 1,
                "original": "Public transportation funding is rising very fast in modern cities today.",
                "inline_fixes": [
                    {"original_slice": "is rising very fast", "replacement": "has expanded rapidly", "category": "lexical"}
                ],
                "band7_rewrite": s1_rw,
                "rationale": "用学术动词搭配替换口语化 rising very fast。",
                "clippable_phrases": [
                    {"phrase": "expanded rapidly", "context": s1_rw, "meaning_hint": "迅速扩张"}
                ],
            }
        ],
        "model_essay": {
            "title": "Band 7.0 示范",
            "word_count": 32,
            "paragraph_count": 1,
            "paragraphs": [
                {
                    "role_label": "引言",
                    "role_kind": "intro",
                    "highlights": ["expanded rapidly"],
                    "text": s1_rw + " Nevertheless, municipal authorities must still balance capital upkeep.",
                }
            ],
        },
        "next_rules": [{"title": "替换口语程度副词", "detail": "避免 very fast，改用 markedly / rapidly。"}],
    }


def _seed_speaking_session(db_path: Path, *, status: str = "recorded") -> tuple[int, int, str]:
    qkey = "ielts--c18_sp_t1_p1__1"
    with open_conn(db_path) as conn:
        sid = int(
            conn.execute(
                "INSERT INTO speaking_sessions (practiced_date, topic_title, part_scope, status) "
                "VALUES ('2026-12-10', 'C18-T1-P1 Daily Routine', 'part1', ?);",
                (status,),
            ).lastrowid
        )
        tid = int(
            conn.execute(
                "INSERT INTO speaking_turns (session_id, part, turn_order, source_question_key, examiner_question, user_transcript) "
                "VALUES (?, 1, 1, ?, 'Do you prefer studying alone or in a group?', "
                "'I very like study alone because I can focus better.');",
                (sid, qkey),
            ).lastrowid
        )
        conn.commit()
    return sid, tid, qkey


def _valid_listening_drill(qitem_id: int | None = None, sort_order: int = 0) -> dict[str, Any]:
    d: dict[str, Any] = {
        "sort_order": sort_order,
        "payload": {
            "schema_version": 1,
            "template": "The renovated gallery actually reopens on {{1}} morning.",
            "blanks": [
                {"index": 1, "answer": "Thursday", "accepted_answers": ["Thursday"], "cue": "最终确认的星期"}
            ],
            "stimulus": {
                "kind": "audio_clip",
                "part": 2,
                "audio_start_sec": 42.5,
                "audio_end_sec": 56.0,
                "instruction": "重听切片并抓取说话人自我纠正后的开放日期",
            },
        },
        "explanation": "说话人先说 Tuesday，随即用 actually 纠正为 Thursday。",
    }
    if qitem_id is not None:
        d["question_item_id"] = qitem_id
    return d


def _valid_reading_drill(qitem_id: int | None = None, sort_order: int = 0) -> dict[str, Any]:
    d: dict[str, Any] = {
        "sort_order": sort_order,
        "payload": {
            "schema_version": 1,
            "template": "Ancient coastal communities depended on {{1}} for {{2}}.",
            "blanks": [
                {"index": 1, "answer": "tidal marshes", "accepted_answers": ["tidal marshes"], "cue": "自然湿地名词短语"},
                {"index": 2, "answer": "sustainable foraging", "accepted_answers": ["sustainable foraging"], "cue": "觅食方式"},
            ],
            "stimulus": {
                "kind": "passage_block",
                "part": 1,
                "block_ids": ["p1-a"],
                "instruction": "阅读段落 A，填入原文原词",
            },
        },
        "explanation": "depended on 对应原文 relied heavily on。",
    }
    if qitem_id is not None:
        d["question_item_id"] = qitem_id
    return d


def _valid_writing_drill(sort_order: int = 0) -> dict[str, Any]:
    return {
        "sort_order": sort_order,
        "payload": {
            "schema_version": 1,
            "template": "Over the past decade, solar adoption across rural provinces has {{1}}.",
            "blanks": [
                {
                    "index": 1,
                    "answer": "expanded rapidly",
                    "accepted_answers": ["expanded rapidly", "grown markedly"],
                    "cue": "表迅速增长的动词短语",
                }
            ],
            "stimulus": {
                "kind": "transfer_prompt",
                "instruction": "在新能源迁移语境中用学术表达替换口语化增长描述",
                "source_mistake_ref": "原作文误用 is rising very fast，需改为学术动词搭配",
            },
        },
        "explanation": "在新语境中用 expanded rapidly 替代口语化 rising very fast。",
    }


def _valid_speaking_drill(turn_id: int | None = None, sort_order: int = 0) -> dict[str, Any]:
    d: dict[str, Any] = {
        "sort_order": sort_order,
        "payload": {
            "schema_version": 1,
            "intent_zh": "自然说明你更偏好独自学习，因为这样可以避免分心并保持专注",
            "required_groups": [
                {"label": "偏好表达", "accepted_phrases": ["I am really keen on", "I prefer"]},
                {"label": "独自学习", "accepted_phrases": ["working solo", "studying on my own"]},
            ],
            "forbidden_patterns": [
                {"pattern": "very like", "reason": "避免中式直译 very like"},
            ],
            "min_word_count": 8,
            "reference_answer": "Honestly, I prefer working solo because it keeps me completely focused on my studies.",
        },
        "explanation": "用 prefer / keen on 替代中式 very like。",
    }
    if turn_id is not None:
        d["speaking_turn_id"] = turn_id
    return d


class TestFourSkillStrictValidation:
    def test_listening_audio_clip_validation_and_buffered_window(self, tmp_path: Path) -> None:
        swift_code = r"""
import Foundation
import IELTSData

@main
struct ListeningValidationProbe {
    static func main() throws {
        func makeCloze(
            schemaVersion: Int = 1,
            template: String = "The tour starts at {{1}}.",
            blanks: [ClozeBlank] = [ClozeBlank(index: 1, answer: "nine", acceptedAnswers: ["nine", "9"], cue: "出发时间")],
            stimulus: ClozeStimulus = ClozeStimulus(kind: .audioClip, part: 2, audioStartSec: 10.0, audioEndSec: 20.0)
        ) -> ClozeDrillPayload {
            ClozeDrillPayload(schemaVersion: schemaVersion, template: template, blanks: blanks, stimulus: stimulus)
        }

        // Buffered audio window checks (default lead-in 3.5s, tail-out 2.0s)
        let mid = ClozeStimulus(kind: .audioClip, part: 1, audioStartSec: 10.0, audioEndSec: 20.0)
            .bufferedAudioWindow(totalDurationSec: 120.0)!
        let startClamp = ClozeStimulus(kind: .audioClip, part: 1, audioStartSec: 1.5, audioEndSec: 8.0)
            .bufferedAudioWindow(totalDurationSec: 120.0)!
        let endClamp = ClozeStimulus(kind: .audioClip, part: 4, audioStartSec: 55.0, audioEndSec: 59.0)
            .bufferedAudioWindow(totalDurationSec: 60.0)!
        let openEnd = ClozeStimulus(kind: .audioClip, part: 3, audioStartSec: 12.0, audioEndSec: nil)
            .bufferedAudioWindow(totalDurationSec: 60.0)!
        let nonAudio = ClozeStimulus(kind: .transferPrompt).bufferedAudioWindow(totalDurationSec: 60.0)

        var validPartsOK = true
        for p in 1...4 {
            let errs = makeCloze(
                stimulus: ClozeStimulus(kind: .audioClip, part: p, audioStartSec: 0.0, audioEndSec: 12.5)
            ).validateAlignment(skill: .listening)
            if !errs.isEmpty { validPartsOK = false }
        }

        let errPart0 = makeCloze(stimulus: ClozeStimulus(kind: .audioClip, part: 0, audioStartSec: 5, audioEndSec: 10))
            .validateAlignment(skill: .listening)
        let errPart5 = makeCloze(stimulus: ClozeStimulus(kind: .audioClip, part: 5, audioStartSec: 5, audioEndSec: 10))
            .validateAlignment(skill: .listening)
        let errMissingPart = makeCloze(stimulus: ClozeStimulus(kind: .audioClip, part: nil, audioStartSec: 5, audioEndSec: 10))
            .validateAlignment(skill: .listening)
        let errNegStart = makeCloze(stimulus: ClozeStimulus(kind: .audioClip, part: 1, audioStartSec: -1.0, audioEndSec: 10))
            .validateAlignment(skill: .listening)
        let errInvertedWindow = makeCloze(stimulus: ClozeStimulus(kind: .audioClip, part: 1, audioStartSec: 15.0, audioEndSec: 15.0))
            .validateAlignment(skill: .listening)
        let errWrongKind = makeCloze(stimulus: ClozeStimulus(kind: .passageBlock, part: 1, blockIds: ["a"]))
            .validateAlignment(skill: .listening)
        let errTooManyBlanks = makeCloze(
            template: "{{1}} {{2}} {{3}} {{4}} {{5}}",
            blanks: (1...5).map { ClozeBlank(index: $0, answer: "w\($0)", acceptedAnswers: ["w\($0)"]) }
        ).validateAlignment(skill: .listening)
        let errNonConsecutive = makeCloze(
            template: "{{1}} {{3}}",
            blanks: [ClozeBlank(index: 1, answer: "a"), ClozeBlank(index: 3, answer: "b")]
        ).validateAlignment(skill: .listening)
        let errDuplicatePlaceholder = makeCloze(
            template: "{{1}} and again {{1}}",
            blanks: [ClozeBlank(index: 1, answer: "nine")]
        ).validateAlignment(skill: .listening)
        let errStrayBrace = makeCloze(
            template: "{{1}} with stray {{ unclosed",
            blanks: [ClozeBlank(index: 1, answer: "nine")]
        ).validateAlignment(skill: .listening)
        let errTooManyWords = makeCloze(
            blanks: [ClozeBlank(index: 1, answer: "one two three four five six")]
        ).validateAlignment(skill: .listening)
        let errEmptyAccepted = makeCloze(
            blanks: [ClozeBlank(index: 1, answer: "nine", acceptedAnswers: [])]
        ).validateAlignment(skill: .listening)

        let ctxWrongQ = ReviewDrillAlignmentContext(validQuestionItemIds: [10, 11], questionItemId: 99)
        let errWrongQ = makeCloze().validateAlignment(skill: .listening, context: ctxWrongQ)

        let draftWithTurn = ReviewDrillDraft(
            skill: .listening, drillKind: .cloze, speakingTurnId: 5, clozePayload: makeCloze()
        )
        let errSpeakingTurnOnListening = draftWithTurn.validateAlignment(expectedSkill: .listening)

        let out: [String: Any] = [
            "mid_start": mid.startSec,
            "mid_end": mid.endSec ?? -1,
            "start_clamp_start": startClamp.startSec,
            "start_clamp_end": startClamp.endSec ?? -1,
            "end_clamp_start": endClamp.startSec,
            "end_clamp_end": endClamp.endSec ?? -1,
            "open_end_start": openEnd.startSec,
            "open_end_is_nil": openEnd.endSec == nil,
            "non_audio_is_nil": nonAudio == nil,
            "valid_parts_ok": validPartsOK,
            "err_part0": errPart0,
            "err_part5": errPart5,
            "err_missing_part": errMissingPart,
            "err_neg_start": errNegStart,
            "err_inverted": errInvertedWindow,
            "err_wrong_kind": errWrongKind,
            "err_too_many_blanks": errTooManyBlanks,
            "err_non_consecutive": errNonConsecutive,
            "err_dup_placeholder": errDuplicatePlaceholder,
            "err_stray_brace": errStrayBrace,
            "err_too_many_words": errTooManyWords,
            "err_empty_accepted": errEmptyAccepted,
            "err_wrong_q": errWrongQ,
            "err_turn_on_listening": errSpeakingTurnOnListening,
        ]
        print(String(data: try JSONSerialization.data(withJSONObject: out), encoding: .utf8)!)
    }
}
"""
        res = _run_swift_data_json(tmp_path, "listening_validation_probe", swift_code)
        assert res["mid_start"] == pytest.approx(6.5)
        assert res["mid_end"] == pytest.approx(22.0)
        assert res["start_clamp_start"] == pytest.approx(0.0)
        assert res["start_clamp_end"] == pytest.approx(10.0)
        assert res["end_clamp_start"] == pytest.approx(51.5)
        assert res["end_clamp_end"] == pytest.approx(60.0)
        assert res["open_end_start"] == pytest.approx(8.5)
        assert res["open_end_is_nil"] is True
        assert res["non_audio_is_nil"] is True
        assert res["valid_parts_ok"] is True

        for key in (
            "err_part0", "err_part5", "err_missing_part", "err_neg_start", "err_inverted",
            "err_wrong_kind", "err_too_many_blanks", "err_non_consecutive", "err_dup_placeholder",
            "err_stray_brace", "err_too_many_words", "err_empty_accepted", "err_wrong_q", "err_turn_on_listening",
        ):
            assert res[key], f"Expected validation error for {key}, got empty"

    def test_reading_passage_block_validation_and_word_boundaries(self, tmp_path: Path) -> None:
        db_path = tmp_path / "reading_validation.db"
        init_db(db_path)
        log_id, qitem_id = _seed_reading_log(db_path)

        # Positive: case-insensitive verbatim word-boundary match across 2 real blocks (including smart apostrophe)
        valid_payload = {
            "log_id": log_id,
            "drills": [
                {
                    "question_item_id": qitem_id,
                    "sort_order": 0,
                    "payload": {
                        "schema_version": 1,
                        "template": "Communities relied on {{1}}, while the {{2}} remained intact.",
                        "blanks": [
                            {"index": 1, "answer": "TIDAL MARSHES", "accepted_answers": ["tidal marshes"], "cue": "自然地貌"},
                            {"index": 2, "answer": "island’s stone causeway", "accepted_answers": ["island's stone causeway"], "cue": "石质设施"},
                        ],
                        "stimulus": {"kind": "passage_block", "part": 1, "block_ids": ["p1-a", "p1-b"]},
                    },
                    "explanation": "答案必须原词精确命中。",
                }
            ],
        }
        ok = run_cli_json(["review-drills-sync", "--db", str(db_path), "--strict"], db_path=db_path, payload=valid_payload)
        assert ok["total_count"] == 1 and ok["alignment_errors"] == []

        negative_cases: list[tuple[str, dict[str, Any], str]] = [
            (
                "missing_block_id",
                {
                    "log_id": log_id,
                    "drills": [{
                        "sort_order": 0,
                        "payload": {
                            "schema_version": 1,
                            "template": "Found {{1}}.",
                            "blanks": [{"index": 1, "answer": "tidal marshes", "accepted_answers": ["tidal marshes"]}],
                            "stimulus": {"kind": "passage_block", "part": 1, "block_ids": ["p1-nonexistent"]},
                        },
                    }],
                },
                "does not exist",
            ),
            (
                "partial_word_boundary_rejected",
                {
                    # "art" appears inside "starting" in p1-b, must NOT pass full word-boundary validation!
                    "log_id": log_id,
                    "drills": [{
                        "sort_order": 0,
                        "payload": {
                            "schema_version": 1,
                            "template": "Survey focused on {{1}}.",
                            "blanks": [{"index": 1, "answer": "art", "accepted_answers": ["art"]}],
                            "stimulus": {"kind": "passage_block", "part": 1, "block_ids": ["p1-b"]},
                        },
                    }],
                },
                "exact case-insensitive substring",
            ),
            (
                "too_many_block_ids",
                {
                    "log_id": log_id,
                    "drills": [{
                        "sort_order": 0,
                        "payload": {
                            "schema_version": 1,
                            "template": "Found {{1}}.",
                            "blanks": [{"index": 1, "answer": "tidal marshes", "accepted_answers": ["tidal marshes"]}],
                            "stimulus": {"kind": "passage_block", "part": 1, "block_ids": ["p1-a", "p1-b", "p1-c"]},
                        },
                    }],
                },
                "at most 2 blocks",
            ),
            (
                "duplicate_block_ids",
                {
                    "log_id": log_id,
                    "drills": [{
                        "sort_order": 0,
                        "payload": {
                            "schema_version": 1,
                            "template": "Found {{1}}.",
                            "blanks": [{"index": 1, "answer": "tidal marshes", "accepted_answers": ["tidal marshes"]}],
                            "stimulus": {"kind": "passage_block", "part": 1, "block_ids": ["p1-a", "p1-a"]},
                        },
                    }],
                },
                "duplicate block_id",
            ),
            (
                "reading_part_4_rejected",
                {
                    "log_id": log_id,
                    "drills": [{
                        "sort_order": 0,
                        "payload": {
                            "schema_version": 1,
                            "template": "Found {{1}}.",
                            "blanks": [{"index": 1, "answer": "tidal marshes", "accepted_answers": ["tidal marshes"]}],
                            "stimulus": {"kind": "passage_block", "part": 4, "block_ids": ["p1-a"]},
                        },
                    }],
                },
                "1...3",
            ),
        ]

        for label, payload, expected_fragment in negative_cases:
            res = run_cli_raw(["review-drills-sync", "--db", str(db_path), "--strict"], db_path=db_path, payload=payload)
            assert res.returncode == 1, f"Case {label} unexpectedly succeeded: stdout={res.stdout}"
            err = json.loads(res.stderr)
            assert err["alignment_errors"], f"Case {label} missing alignment_errors: {err}"
            joined = " | ".join(err["alignment_errors"])
            assert expected_fragment in joined, f"Case {label} expected {expected_fragment!r} in {joined!r}"

    def test_writing_transfer_prompt_jaccard_and_no_hint_cue_rules(self, tmp_path: Path) -> None:
        db_path = tmp_path / "writing_validation.db"
        init_db(db_path)
        sub_id = _seed_writing_submission(db_path)

        # Positive: clean transfer prompt with low Jaccard and non-spoiler semantic cue
        ok = run_cli_json(
            ["review-drills-sync", "--db", str(db_path), "--strict"],
            db_path=db_path,
            payload={"writing_submission_id": sub_id, "drills": [_valid_writing_drill()]},
        )
        assert ok["total_count"] == 1 and ok["alignment_errors"] == []

        # Negative 1: high Jaccard (>= 0.70) against original essay sentence
        near_copy = {
            "writing_submission_id": sub_id,
            "drills": [{
                "sort_order": 0,
                "payload": {
                    "schema_version": 1,
                    "template": "Many citizens believe that free subway systems can {{1}} traffic congestion significantly.",
                    "blanks": [{"index": 1, "answer": "reduce", "accepted_answers": ["reduce"], "cue": "动词：减轻"}],
                    "stimulus": {"kind": "transfer_prompt", "instruction": "补全句子"},
                },
            }],
        }
        res_jaccard = run_cli_raw(["review-drills-sync", "--db", str(db_path), "--strict"], db_path=db_path, payload=near_copy)
        assert res_jaccard.returncode == 1
        err_j = json.loads(res_jaccard.stderr)
        assert any("Jaccard" in e for e in err_j["alignment_errors"]), err_j

        # Negative 2: all cue spoiler categories must be rejected
        bad_cues = [
            "首字母 e",
            "以 e 开头",
            "starts with e",
            "first letter e",
            "拼写提示",
            "8个字母",
            "词长 8",
            "8 letters",
            "word length 8",
            "e_______",
            "e _ _ _ _",
            "e...",
            "请填入 expanded 动词",  # leaks target answer verbatim
        ]
        for cue in bad_cues:
            bad_cue_payload = {
                "writing_submission_id": sub_id,
                "drills": [{
                    "sort_order": 0,
                    "payload": {
                        "schema_version": 1,
                        "template": "Solar adoption across rural provinces has {{1}} since 2015.",
                        "blanks": [{"index": 1, "answer": "expanded", "accepted_answers": ["expanded"], "cue": cue}],
                        "stimulus": {"kind": "transfer_prompt", "instruction": "填写学术动词"},
                    },
                }],
            }
            res = run_cli_raw(["review-drills-sync", "--db", str(db_path), "--strict"], db_path=db_path, payload=bad_cue_payload)
            assert res.returncode == 1, f"Cue {cue!r} should have been rejected"
            err = json.loads(res.stderr)
            assert any("no-hint rule" in e for e in err["alignment_errors"]), f"Cue {cue!r} error: {err}"

        # Negative 3: writing drill must not attach question_item_id or speaking_turn_id
        for bad_fk in ({"question_item_id": 1}, {"speaking_turn_id": 1}):
            drill = _valid_writing_drill()
            drill.update(bad_fk)
            res_fk = run_cli_raw(
                ["review-drills-sync", "--db", str(db_path), "--strict"],
                db_path=db_path,
                payload={"writing_submission_id": sub_id, "drills": [drill]},
            )
            assert res_fk.returncode == 1

    def test_speaking_short_answer_bounds_bidirectional_conflict_and_turn_ownership(self, tmp_path: Path) -> None:
        db_path = tmp_path / "speaking_validation.db"
        init_db(db_path)
        sid1, tid1, _ = _seed_speaking_session(db_path)
        sid2, tid2, _ = _seed_speaking_session(db_path)
        assert sid1 != sid2 and tid1 != tid2

        # Positive boundary checks: min_word_count=5 and 25, required_groups=1 and 2, forbidden_patterns=0 and 4
        boundary_drills = [
            {
                "speaking_turn_id": tid1,
                "sort_order": 0,
                "payload": {
                    "schema_version": 1,
                    "intent_zh": "简短回答偏好",
                    "required_groups": [{"label": "偏好", "accepted_phrases": ["I prefer"]}],
                    "forbidden_patterns": [],
                    "min_word_count": 5,
                    "reference_answer": "I prefer quiet study spaces.",
                },
            },
            {
                "speaking_turn_id": tid1,
                "sort_order": 1,
                "payload": {
                    "schema_version": 1,
                    "intent_zh": "展开理由",
                    "required_groups": [
                        {"label": "主推", "accepted_phrases": ["working solo", "studying alone"]},
                        {"label": "结果", "accepted_phrases": ["stay focused", "keep concentrated"]},
                    ],
                    "forbidden_patterns": [
                        {"pattern": "very like", "reason": "r1"},
                        {"pattern": "more better", "reason": "r2"},
                        {"pattern": "too much noisy", "reason": "r3"},
                        {"pattern": "I am agree", "reason": "r4"},
                    ],
                    "min_word_count": 25,
                    "reference_answer": "Honestly I find working solo makes it much easier for me to stay focused when preparing for challenging university exams throughout the academic semester every single year.",
                },
            },
        ]
        ok = run_cli_json(
            ["review-drills-sync", "--db", str(db_path), "--strict"],
            db_path=db_path,
            payload={"speaking_session_id": sid1, "drills": boundary_drills},
        )
        assert ok["total_count"] == 2 and ok["alignment_errors"] == []

        def _base_spoken(**overrides: Any) -> dict[str, Any]:
            p: dict[str, Any] = {
                "schema_version": 1,
                "intent_zh": "表达学习习惯",
                "required_groups": [{"label": "习惯", "accepted_phrases": ["working solo"]}],
                "forbidden_patterns": [],
                "min_word_count": 8,
                "reference_answer": "I really enjoy working solo in the library.",
            }
            p.update(overrides)
            return {"speaking_session_id": sid1, "drills": [{"speaking_turn_id": tid1, "sort_order": 0, "payload": p}]}

        negative_cases: list[tuple[str, dict[str, Any], str]] = [
            ("min_word_count_4", _base_spoken(min_word_count=4), "5...25"),
            ("min_word_count_26", _base_spoken(min_word_count=26), "5...25"),
            ("required_groups_0", _base_spoken(required_groups=[]), "1...2"),
            (
                "accepted_phrases_0",
                _base_spoken(required_groups=[{"label": "空组", "accepted_phrases": []}]),
                "1...6",
            ),
            (
                "accepted_phrases_7",
                _base_spoken(
                    required_groups=[{"label": "超限组", "accepted_phrases": [f"phrase {i}" for i in range(7)]}]
                ),
                "1...6",
            ),
            (
                "required_groups_3",
                _base_spoken(required_groups=[
                    {"label": "g1", "accepted_phrases": ["one"]},
                    {"label": "g2", "accepted_phrases": ["two"]},
                    {"label": "g3", "accepted_phrases": ["three"]},
                ]),
                "1...2",
            ),
            (
                "forbidden_patterns_5",
                _base_spoken(forbidden_patterns=[{"pattern": f"bad phrase {i}", "reason": "r"} for i in range(5)]),
                "0...4",
            ),
            # Bidirectional conflict A: forbidden is sub-sequence of accepted
            (
                "conflict_forbidden_in_accepted",
                _base_spoken(
                    required_groups=[{"label": "评价", "accepted_phrases": ["not very good"]}],
                    forbidden_patterns=[{"pattern": "very good", "reason": "avoid cliché"}],
                ),
                "conflicts with",
            ),
            # Bidirectional conflict B: accepted is sub-sequence of forbidden
            (
                "conflict_accepted_in_forbidden",
                _base_spoken(
                    required_groups=[{"label": "动作", "accepted_phrases": ["study"]}],
                    forbidden_patterns=[{"pattern": "study alone", "reason": "old error"}],
                ),
                "conflicts with",
            ),
            # Bidirectional conflict C: contraction equivalence (don't <-> do not)
            (
                "conflict_via_contraction",
                _base_spoken(
                    required_groups=[{"label": "否定", "accepted_phrases": ["I don't mind"]}],
                    forbidden_patterns=[{"pattern": "do not mind", "reason": "overlap"}],
                ),
                "conflicts with",
            ),
            # Bidirectional conflict D: UK/US spelling equivalence (organised <-> organized)
            (
                "conflict_via_uk_us_spelling",
                _base_spoken(
                    required_groups=[{"label": "有条理", "accepted_phrases": ["well organised"]}],
                    forbidden_patterns=[{"pattern": "organized", "reason": "overlap"}],
                ),
                "conflicts with",
            ),
        ]

        for label, payload, expected_fragment in negative_cases:
            res = run_cli_raw(["review-drills-sync", "--db", str(db_path), "--strict"], db_path=db_path, payload=payload)
            assert res.returncode == 1, f"Case {label} unexpectedly succeeded"
            err = json.loads(res.stderr)
            joined = " | ".join(err.get("alignment_errors", []))
            assert expected_fragment in joined, f"Case {label} expected {expected_fragment!r} in {err}"

        # Foreign turn ownership: tid2 belongs to sid2, must be rejected when syncing to sid1
        wrong_turn_payload = {
            "speaking_session_id": sid1,
            "drills": [_valid_speaking_drill(turn_id=tid2)],
        }
        res_turn = run_cli_raw(["review-drills-sync", "--db", str(db_path), "--strict"], db_path=db_path, payload=wrong_turn_payload)
        assert res_turn.returncode == 1
        err_turn = json.loads(res_turn.stderr)
        assert "speaking_turn_id" in json.dumps(err_turn, ensure_ascii=False)


class TestDeterministicLocalGradingEngine:
    def test_evaluate_cloze_multi_blank_uk_us_punctuation_diff_and_eval_ms(self, tmp_path: Path) -> None:
        swift_code = r"""
import Foundation
import IELTSData

@main
struct ClozeEvalProbe {
    static func main() throws {
        let payload = ClozeDrillPayload(
            template: "The {{1}} {{2}} {{3}} {{4}}.",
            blanks: [
                ClozeBlank(index: 1, answer: "centre", acceptedAnswers: ["centre"], cue: "地点"),
                ClozeBlank(index: 2, answer: "organisation", acceptedAnswers: ["organisation"], cue: "机构"),
                ClozeBlank(index: 3, answer: "analysed", acceptedAnswers: ["analysed"], cue: "动作"),
                ClozeBlank(index: 4, answer: "well-known", acceptedAnswers: ["well-known", "it's true"], cue: "状态"),
            ],
            stimulus: ClozeStimulus(kind: .transferPrompt)
        )

        // 1. Pass via US spelling equivalence + smart quotes/dashes + edge punctuation + extra spaces
        let passEval = ReviewVerificationEngine.evaluateCloze(
            payload,
            answers: [
                "  (CENTER!) ",
                "“Organization.”",
                "analyzed,",
                "well—known;",
            ]
        )

        // 2. Smart apostrophe normalization matching alternate accepted answer
        let smartQuoteEval = ReviewVerificationEngine.evaluateCloze(
            payload,
            answersByBlankIndex: [
                1: "centre",
                2: "organisation",
                3: "analysed",
                4: "it’s   true.",
            ]
        )

        // 3. ourExceptions protection: "flour" must NOT equate to "flor"
        let flourPayload = ClozeDrillPayload(
            template: "Add {{1}} and {{2}}.",
            blanks: [
                ClozeBlank(index: 1, answer: "flour", acceptedAnswers: ["flour"]),
                ClozeBlank(index: 2, answer: "paediatric", acceptedAnswers: ["paediatric"]),
            ],
            stimulus: ClozeStimulus(kind: .transferPrompt)
        )
        let flourEval = ReviewVerificationEngine.evaluateCloze(flourPayload, answers: ["flor", "pediatric"])

        // 4. Multi-blank failure: picks closest accepted answer, computes char-level AnswerDiffSegment & failReason
        let diffPayload = ClozeDrillPayload(
            template: "He chose {{1}} over {{2}}.",
            blanks: [
                ClozeBlank(index: 1, answer: "sustainable", acceptedAnswers: ["sustainable", "viable"]),
                ClozeBlank(index: 2, answer: "short-term", acceptedAnswers: ["short-term"]),
            ],
            stimulus: ClozeStimulus(kind: .transferPrompt)
        )
        let mismatchEval = ReviewVerificationEngine.evaluateCloze(diffPayload, answers: ["viabl", "short-termm"])
        let emptyEval = ReviewVerificationEngine.evaluateCloze(diffPayload, answers: ["", "   "])
        let mixedEval = ReviewVerificationEngine.evaluateCloze(diffPayload, answers: ["viabl", ""])

        let out: [String: Any] = [
            "pass_passed": passEval.passed,
            "pass_correct": passEval.correctBlanks,
            "pass_total": passEval.totalBlanks,
            "pass_fail_reason_nil": passEval.failReason == nil,
            "pass_eval_ms_valid": passEval.evalMs.isFinite && passEval.evalMs >= 0,
            "pass_spelling_flags": passEval.blankResults.map(\.matchedViaSpellingEquivalence),
            "smart_quote_passed": smartQuoteEval.passed,
            "smart_quote_matched_4": smartQuoteEval.blankResults[3].matchedAcceptedAnswer ?? "",
            "smart_quote_via_spelling_4": smartQuoteEval.blankResults[3].matchedViaSpellingEquivalence,
            "flour_b1_correct": flourEval.blankResults[0].isCorrect,
            "flour_b2_correct": flourEval.blankResults[1].isCorrect,
            "flour_b2_via_spelling": flourEval.blankResults[1].matchedViaSpellingEquivalence,
            "mismatch_passed": mismatchEval.passed,
            "mismatch_fail_reason": mismatchEval.failReason ?? "",
            "mismatch_b1_expected": mismatchEval.blankResults[0].expectedAnswer,
            "mismatch_b1_dist": mismatchEval.blankResults[0].editDistance,
            "mismatch_b1_diff_kinds": mismatchEval.blankResults[0].diffSegments.map(\.kind.rawValue),
            "mismatch_b2_diff_kinds": mismatchEval.blankResults[1].diffSegments.map(\.kind.rawValue),
            "empty_fail_reason": emptyEval.failReason ?? "",
            "mixed_fail_reason": mixedEval.failReason ?? "",
        ]
        print(String(data: try JSONSerialization.data(withJSONObject: out), encoding: .utf8)!)
    }
}
"""
        res = _run_swift_data_json(tmp_path, "cloze_eval_probe", swift_code)
        assert res["pass_passed"] is True
        assert res["pass_correct"] == 4 and res["pass_total"] == 4
        assert res["pass_fail_reason_nil"] is True
        assert res["pass_eval_ms_valid"] is True
        # First 3 matched via US/UK spelling equivalence, 4th via exact punctuation/dash normalization
        assert res["pass_spelling_flags"] == [True, True, True, False]

        assert res["smart_quote_passed"] is True
        assert res["smart_quote_matched_4"] == "it's true"
        assert res["smart_quote_via_spelling_4"] is False

        assert res["flour_b1_correct"] is False
        assert res["flour_b2_correct"] is True and res["flour_b2_via_spelling"] is True

        assert res["mismatch_passed"] is False
        assert res["mismatch_fail_reason"] == "mismatch"
        assert res["mismatch_b1_expected"] == "viable"  # min edit distance over "sustainable"
        assert res["mismatch_b1_dist"] == 1
        assert "matched" in res["mismatch_b1_diff_kinds"] and "missing" in res["mismatch_b1_diff_kinds"]
        assert "matched" in res["mismatch_b2_diff_kinds"] and "extra" in res["mismatch_b2_diff_kinds"]
        assert res["empty_fail_reason"] == "empty_input"
        assert res["mixed_fail_reason"] == "incomplete_and_mismatch"

    def test_evaluate_spoken_short_answer_contractions_boundaries_forbidden_and_highlights(self, tmp_path: Path) -> None:
        swift_code = r"""
import Foundation
import IELTSData

@main
struct SpokenEvalProbe {
    static func main() throws {
        // 1. Verify 24+ spoken contractions expand bidirectionally (including curly apostrophes)
        let contractionPairs: [(String, String)] = [
            ("don't", "do not"),
            ("I'm", "I am"),
            ("it’s", "it is"),
            ("can't", "can not"),
            ("cannot", "can not"),
            ("won't", "will not"),
            ("we're", "we are"),
            ("they're", "they are"),
            ("you're", "you are"),
            ("isn't", "is not"),
            ("aren't", "are not"),
            ("wasn't", "was not"),
            ("weren't", "were not"),
            ("doesn't", "does not"),
            ("didn't", "did not"),
            ("haven't", "have not"),
            ("hasn't", "has not"),
            ("hadn't", "had not"),
            ("wouldn't", "would not"),
            ("couldn't", "could not"),
            ("shouldn't", "should not"),
            ("I've", "I have"),
            ("I'll", "I will"),
            ("I'd", "I would"),
            ("there's", "there is"),
            ("that's", "that is"),
            ("let's", "let us"),
            ("gonna", "going to"),
            ("wanna", "want to"),
            ("gotta", "got to"),
        ]

        var bidirectionalPassed = 0
        for (contracted, expanded) in contractionPairs {
            // Direction A: transcript contracted -> accepted expanded
            let pA = SpokenShortAnswerPayload(
                intentZh: "test",
                requiredGroups: [SpokenRequiredGroup(label: "c", acceptedPhrases: [expanded])],
                minWordCount: 5,
                referenceAnswer: "ref"
            )
            let eA = ReviewVerificationEngine.evaluateSpokenShortAnswer(
                pA, transcript: "Honestly \(contracted) finish this project well today."
            )
            // Direction B: transcript expanded -> accepted contracted
            let pB = SpokenShortAnswerPayload(
                intentZh: "test",
                requiredGroups: [SpokenRequiredGroup(label: "c", acceptedPhrases: [contracted])],
                minWordCount: 5,
                referenceAnswer: "ref"
            )
            let eB = ReviewVerificationEngine.evaluateSpokenShortAnswer(
                pB, transcript: "Honestly \(expanded) finish this project well today."
            )
            if eA.passed && eB.passed { bidirectionalPassed += 1 }
        }

        // 2. UK/US spelling + strict full word boundary + highlight segment reconstruction
        let mainPayload = SpokenShortAnswerPayload(
            intentZh: "阐述工作方式并避开旧错",
            requiredGroups: [
                SpokenRequiredGroup(label: "有条理", acceptedPhrases: ["well organised"]),
                SpokenRequiredGroup(label: "通过考验", acceptedPhrases: ["pass"]),
            ],
            forbiddenPatterns: [
                SpokenForbiddenPattern(pattern: "very", reason: "avoid overusing very"),
            ],
            minWordCount: 8,
            referenceAnswer: "I stay well organised to pass every milestone calmly."
        )

        // Transcript uses US spelling "organized", exact word "pass", and "everyone" (contains "very" as substring -> MUST NOT trigger!)
        let passTranscript = "Honestly, everyone stays well organized so we can pass every exam."
        let passEval = ReviewVerificationEngine.evaluateSpokenShortAnswer(mainPayload, transcript: passTranscript)
        let reconstructedPass = passEval.highlightSegments.map(\.text).joined()

        // Word-boundary negative: "compassionate" contains "pass", must NOT satisfy required group "pass"
        let boundaryFail = ReviewVerificationEngine.evaluateSpokenShortAnswer(
            mainPayload,
            transcript: "Honestly, everyone stays well organized and remains compassionate all day."
        )

        // Forbidden hit + highlights + combined fail reasons (short + missing + forbidden)
        let comboTranscript = "I am very organized."
        let comboEval = ReviewVerificationEngine.evaluateSpokenShortAnswer(mainPayload, transcript: comboTranscript)
        let reconstructedCombo = comboEval.highlightSegments.map(\.text).joined()

        // Co-occurring required match + forbidden hit in a single transcript
        let mixedTranscript = "Honestly, I stay well organized yet very worried to pass every test."
        let mixedEval = ReviewVerificationEngine.evaluateSpokenShortAnswer(mainPayload, transcript: mixedTranscript)
        let reconstructedMixed = mixedEval.highlightSegments.map(\.text).joined()

        let emptyEval = ReviewVerificationEngine.evaluateSpokenShortAnswer(mainPayload, transcript: "   ")

        let out: [String: Any] = [
            "contraction_total": contractionPairs.count,
            "contraction_bidirectional_passed": bidirectionalPassed,
            "pass_passed": passEval.passed,
            "pass_word_count": passEval.wordCount,
            "pass_meets_min": passEval.meetsMinWordCount,
            "pass_matched_labels": passEval.matchedRequiredLabels,
            "pass_forbidden_count": passEval.forbiddenHits.count,
            "pass_reconstructed_exact": reconstructedPass == passTranscript,
            "pass_highlight_kinds": passEval.highlightSegments.map(\.kind.rawValue),
            "pass_eval_ms_valid": passEval.evalMs.isFinite && passEval.evalMs >= 0,
            "boundary_fail_passed": boundaryFail.passed,
            "boundary_fail_missing": boundaryFail.missingRequiredGroups.map(\.label),
            "combo_passed": comboEval.passed,
            "combo_fail_reason": comboEval.failReason ?? "",
            "combo_forbidden_patterns": comboEval.forbiddenHits.map(\.pattern),
            "combo_reconstructed_exact": reconstructedCombo == comboTranscript,
            "combo_highlight_kinds": comboEval.highlightSegments.map(\.kind.rawValue),
            "mixed_passed": mixedEval.passed,
            "mixed_fail_reason": mixedEval.failReason ?? "",
            "mixed_reconstructed_exact": reconstructedMixed == mixedTranscript,
            "mixed_highlight_kinds": mixedEval.highlightSegments.map(\.kind.rawValue),
            "empty_fail_reason": emptyEval.failReason ?? "",
        ]
        print(String(data: try JSONSerialization.data(withJSONObject: out), encoding: .utf8)!)
    }
}
"""
        res = _run_swift_data_json(tmp_path, "spoken_eval_probe", swift_code)
        assert res["contraction_total"] >= 20
        assert res["contraction_bidirectional_passed"] == res["contraction_total"]

        assert res["pass_passed"] is True
        assert res["pass_word_count"] == 11 and res["pass_meets_min"] is True
        assert res["pass_matched_labels"] == ["有条理", "通过考验"]
        assert res["pass_forbidden_count"] == 0
        assert res["pass_reconstructed_exact"] is True
        assert "required_matched" in res["pass_highlight_kinds"]
        assert "forbidden_hit" not in res["pass_highlight_kinds"]
        assert res["pass_eval_ms_valid"] is True

        assert res["boundary_fail_passed"] is False
        assert res["boundary_fail_missing"] == ["通过考验"]

        assert res["combo_passed"] is False
        assert res["combo_fail_reason"] == "word_count_short+missing_required+forbidden_hit"
        assert res["combo_forbidden_patterns"] == ["very"]
        assert res["combo_reconstructed_exact"] is True
        assert "forbidden_hit" in res["combo_highlight_kinds"]
        assert res["mixed_passed"] is False
        assert res["mixed_fail_reason"] == "forbidden_hit"
        assert res["mixed_reconstructed_exact"] is True
        assert "required_matched" in res["mixed_highlight_kinds"]
        assert "forbidden_hit" in res["mixed_highlight_kinds"]
        assert res["empty_fail_reason"] == "empty_transcript"


class TestDrillSyncLifecycleAndAtomicBackfill:
    def test_review_drills_sync_strict_rollback_retest_preserve_and_reset_progress(self, tmp_path: Path) -> None:
        db_path = tmp_path / "sync_lifecycle.db"
        init_db(db_path)
        log_id, qitem_id = _seed_listening_log(db_path)

        d0 = _valid_listening_drill(qitem_id=qitem_id, sort_order=0)
        d1 = {
            "sort_order": 1,
            "payload": {
                "schema_version": 1,
                "template": "Entry costs {{1}} pounds for students.",
                "blanks": [{"index": 1, "answer": "fifteen", "accepted_answers": ["fifteen", "15"], "cue": "学生票价"}],
                "stimulus": {"kind": "audio_clip", "part": 2, "audio_start_sec": 60.0, "audio_end_sec": 74.0},
            },
            "explanation": "原句提及 student discount is fifteen pounds。",
        }

        input_file = tmp_path / "listening_drills.json"
        input_file.write_text(json.dumps({"log_id": log_id, "drills": [d0, d1]}, ensure_ascii=False), encoding="utf-8")
        sync1 = run_cli_json(
            ["review-drills-sync", "--db", str(db_path), "--input-file", str(input_file), "--strict"],
            db_path=db_path,
        )
        assert sync1["total_count"] == 2
        assert sync1["inserted_count"] == 2
        assert sync1["preserved_passed_count"] == 0
        assert sync1["progress"]["passed_count"] == 0
        drill0_id = sync1["drills"][0]["id"]
        drill1_id = sync1["drills"][1]["id"]

        # Exercise recordReviewDrillAttempt (pass + retest failure must NEVER clear is_passed=1 / passed_at) + read-only guard
        swift_attempt_probe = f"""
import Foundation
import IELTSData

@main
struct AttemptProbe {{
    static func main() throws {{
        let dbPath = {json.dumps(str(db_path))}
        let db = try DatabaseManager(path: dbPath)
        let d0Id: Int64 = {drill0_id}
        let d1Id: Int64 = {drill1_id}
        let logId: Int64 = {log_id}

        let afterFailD1 = try db.recordReviewDrillAttempt(drillID: d1Id, passed: false)
        let afterPassD0 = try db.recordReviewDrillAttempt(drillID: d0Id, passed: true)
        let originalPassedAt = afterPassD0.passedAt ?? ""
        // Critical invariant: failed retest MUST keep is_passed=true and preserve original passed_at!
        let afterRetestFailD0 = try db.recordReviewDrillAttempt(drillID: d0Id, passed: false)
        let progMap = try db.fetchReviewDrillProgressMap(forSkill: .listening)
        let logProg = progMap[logId]!

        let roDB = try DatabaseManager(path: dbPath, readOnly: true)
        var roBlockedAttempt = false
        do {{
            _ = try roDB.recordReviewDrillAttempt(drillID: d0Id, passed: true)
        }} catch DatabaseError.readOnlyDatabase {{
            roBlockedAttempt = true
        }}
        var roBlockedSync = false
        do {{
            _ = try roDB.syncReviewDrills(target: .practiceLog(logId), drills: [], strict: true)
        }} catch DatabaseError.readOnlyDatabase {{
            roBlockedSync = true
        }}

        let out: [String: Any] = [
            "d1_passed": afterFailD1.isPassed,
            "d1_attempts": afterFailD1.attemptCount,
            "d0_passed_after_pass": afterPassD0.isPassed,
            "d0_passed_at_nonempty": !originalPassedAt.isEmpty,
            "d0_still_passed_after_retest_fail": afterRetestFailD0.isPassed,
            "d0_passed_at_preserved": afterRetestFailD0.passedAt == originalPassedAt,
            "d0_attempts_after_retest_fail": afterRetestFailD0.attemptCount,
            "prog_total": logProg.totalCount,
            "prog_passed": logProg.passedCount,
            "prog_pending": logProg.pendingCount,
            "prog_is_record_passed": logProg.isRecordPassed,
            "ro_blocked_attempt": roBlockedAttempt,
            "ro_blocked_sync": roBlockedSync,
        ]
        print(String(data: try JSONSerialization.data(withJSONObject: out), encoding: .utf8)!)
    }}
}}
"""
        attempt_res = _run_swift_data_json(tmp_path, "drill_attempt_probe", swift_attempt_probe)
        assert attempt_res["d1_passed"] is False and attempt_res["d1_attempts"] == 1
        assert attempt_res["d0_passed_after_pass"] is True and attempt_res["d0_passed_at_nonempty"] is True
        assert attempt_res["d0_still_passed_after_retest_fail"] is True
        assert attempt_res["d0_passed_at_preserved"] is True
        assert attempt_res["d0_attempts_after_retest_fail"] == 2
        assert attempt_res["prog_total"] == 2 and attempt_res["prog_passed"] == 1 and attempt_res["prog_pending"] == 1
        assert attempt_res["prog_is_record_passed"] is False
        assert attempt_res["ro_blocked_attempt"] is True and attempt_res["ro_blocked_sync"] is True

        # Strict sync with invalid payload must rollback cleanly and emit structured alignment_errors JSON
        bad_sync = run_cli_raw(
            ["review-drills-sync", "--db", str(db_path), "--strict"],
            db_path=db_path,
            payload={
                "log_id": log_id,
                "drills": [{
                    "sort_order": 0,
                    "payload": {
                        "schema_version": 1,
                        "template": "Broken {{1}}.",
                        "blanks": [{"index": 1, "answer": "Thursday", "accepted_answers": ["Thursday"]}],
                        "stimulus": {"kind": "audio_clip", "part": 9, "audio_start_sec": 30.0, "audio_end_sec": 10.0},
                    },
                }],
            },
        )
        assert bad_sync.returncode == 1
        bad_err = json.loads(bad_sync.stderr)
        assert bad_err["target_type"] == "practice_log" and bad_err["record_id"] == log_id
        assert len(bad_err["alignment_errors"]) >= 2
        with open_conn(db_path) as conn:
            rows = conn.execute("SELECT id, is_passed, attempt_count FROM review_drills ORDER BY sort_order;").fetchall()
            assert rows == [(drill0_id, 1, 2), (drill1_id, 0, 1)]

        # Re-sync with identical semantic payload (updated explanation & legacy ignored focus_label) preserves id & is_passed=1
        d0_meta_updated = json.loads(json.dumps(d0))
        d0_meta_updated["focus_label"] = "已下线字段应被静默忽略"
        d0_meta_updated["explanation"] = "更新后的解析不影响已通关状态。"
        sync2 = run_cli_json(
            ["review-drills-sync", "--db", str(db_path), "--strict"],
            db_path=db_path,
            payload={"log_id": log_id, "drills": [d0_meta_updated, d1]},
        )
        assert sync2["preserved_passed_count"] == 1
        assert sync2["updated_count"] == 1
        assert sync2["inserted_count"] == 0 and sync2["deleted_count"] == 0
        assert sync2["drills"][0]["id"] == drill0_id
        assert sync2["drills"][0]["is_passed"] is True
        assert sync2["drills"][0]["attempt_count"] == 2
        assert all("focus_label" not in drill for drill in sync2["drills"])

        # Semantic change on drill #1 resets ONLY drill #1 while preserving unchanged passed drill #0
        d1_changed = json.loads(json.dumps(d1))
        d1_changed["payload"]["blanks"][0]["answer"] = "sixteen"
        d1_changed["payload"]["blanks"][0]["accepted_answers"] = ["sixteen", "16"]
        sync_partial_change = run_cli_json(
            ["review-drills-sync", "--db", str(db_path), "--strict"],
            db_path=db_path,
            payload={"log_id": log_id, "drills": [d0_meta_updated, d1_changed]},
        )
        assert sync_partial_change["preserved_passed_count"] == 1
        assert sync_partial_change["inserted_count"] == 1 and sync_partial_change["deleted_count"] == 1
        assert sync_partial_change["drills"][0]["id"] == drill0_id and sync_partial_change["drills"][0]["is_passed"] is True
        assert sync_partial_change["drills"][1]["id"] != drill1_id and sync_partial_change["drills"][1]["is_passed"] is False

        # --reset-progress wipes all prior progress
        sync_reset = run_cli_json(
            ["review-drills-sync", "--db", str(db_path), "--strict", "--reset-progress"],
            db_path=db_path,
            payload={"log_id": log_id, "drills": [d0_meta_updated, d1]},
        )
        assert sync_reset["reset_progress"] is True
        assert sync_reset["preserved_passed_count"] == 0
        assert sync_reset["progress"]["passed_count"] == 0
        assert all(d["is_passed"] is False and d["attempt_count"] == 0 and d["passed_at"] is None for d in sync_reset["drills"])

    def test_writing_review_update_atomic_drills_sync_strip_and_rollback(self, tmp_path: Path) -> None:
        db_path = tmp_path / "writing_atomic.db"
        init_db(db_path)
        sub_id = _seed_writing_submission(db_path, review_json='{"sentinel":"original"}')

        # 1. Invalid review_drills (high Jaccard) must roll back BOTH review_json AND review_drills!
        bad_payload = {
            **_build_valid_writing_review(),
            "review_drills": [{
                "sort_order": 0,
                "payload": {
                    "schema_version": 1,
                    "template": "Public transportation funding is {{1}} very fast in modern cities today.",
                    "blanks": [{"index": 1, "answer": "rising", "accepted_answers": ["rising"]}],
                    "stimulus": {"kind": "transfer_prompt"},
                },
            }],
        }
        bad_file = tmp_path / "writing_bad.json"
        bad_file.write_text(json.dumps(bad_payload, ensure_ascii=False), encoding="utf-8")
        res_bad = run_cli_raw(
            ["writing-review-update", "--db", str(db_path), "--id", str(sub_id), "--input-file", str(bad_file)],
            db_path=db_path,
        )
        assert res_bad.returncode == 1
        err_bad = json.loads(res_bad.stderr)
        assert err_bad["target_type"] == "writing_submission" and err_bad["record_id"] == sub_id
        assert any("Jaccard" in e for e in err_bad["alignment_errors"])
        with open_conn(db_path) as conn:
            assert conn.execute("SELECT review_json FROM writing_submissions WHERE id = ?;", (sub_id,)).fetchone() == (
                '{"sentinel":"original"}',
            )
            assert conn.execute("SELECT COUNT(*) FROM review_drills;").fetchone()[0] == 0

        # 2. Valid review_drills syncs atomically and strips "review_drills" from writing_submissions.review_json
        good_payload = {
            **_build_valid_writing_review(),
            "review_drills": [_valid_writing_drill()],
        }
        good_file = tmp_path / "writing_good.json"
        good_file.write_text(json.dumps(good_payload, ensure_ascii=False), encoding="utf-8")
        res_ok = run_cli_json(
            ["writing-review-update", "--db", str(db_path), "--id", str(sub_id), "--input-file", str(good_file)],
            db_path=db_path,
        )
        assert res_ok["updated"] is True
        assert res_ok["alignment_errors"] == []
        assert res_ok["review_drills_sync"]["total_count"] == 1
        assert res_ok["review_drills_sync"]["inserted_count"] == 1
        with open_conn(db_path) as conn:
            raw_review = conn.execute("SELECT review_json FROM writing_submissions WHERE id = ?;", (sub_id,)).fetchone()[0]
            stored_review = json.loads(raw_review)
            assert "\n" not in raw_review and ": " not in raw_review
            assert "review_drills" not in stored_review
            assert "structural_tag" not in stored_review
            assert stored_review["executive_diagnosis"] == "论点清晰但动词搭配与让步衔接偏弱。"
            assert stored_review["sentences"][0]["paragraph_index"] == 1
            assert all("score" not in c and "code_tokens" not in c for c in stored_review["criteria"])
            assert conn.execute("SELECT COUNT(*) FROM review_drills WHERE writing_submission_id = ?;", (sub_id,)).fetchone()[0] == 1
        w_sync_evs = run_cli_json(["obs-events", "--db", str(db_path), "--event-type", "drill_sync"], db_path=db_path)
        assert w_sync_evs["count"] == 1
        assert json.loads(w_sync_evs["events"][0]["meta_json"])["source"] == "writing-review-update"

    def test_speaking_review_update_atomic_drills_sync_rollback_and_zero_orphan_audio(self, tmp_path: Path) -> None:
        db_path = tmp_path / "speaking_atomic.db"
        init_db(db_path)
        sid, tid, qkey = _seed_speaking_session(db_path, status="recorded")
        model_wav = _write_test_wav(tmp_path / "model_ans.wav", 0.5, seed=7)

        base_update = {
            "status": "graded",
            "band_overall": 6.5,
            "fc_score": 6.5,
            "lr_score": 6.0,
            "gra_score": 6.5,
            "p_score": 6.5,
            "summary_md": "Solid Part 1 response.",
            "turns": [{
                "source_question_key": qkey,
                "user_transcript": "I very like study alone because I can focus better.",
                "turn_feedback": "very like -> prefer",
                "model_answer_text": "Honestly, I prefer working solo because it keeps me completely focused.",
                "model_answer_audio_source_file": str(model_wav),
            }],
        }

        # 1. Invalid review_drills (forbidden conflicts with required) must fail BEFORE ingesting audio & roll back DB!
        bad_update = {
            **base_update,
            "review_drills": [{
                "speaking_turn_id": tid,
                "sort_order": 0,
                "payload": {
                    "schema_version": 1,
                    "intent_zh": "表达独自学习偏好",
                    "required_groups": [{"label": "冲突", "accepted_phrases": ["very like"]}],
                    "forbidden_patterns": [{"pattern": "very like", "reason": "conflict"}],
                    "min_word_count": 8,
                    "reference_answer": "I prefer working solo.",
                },
            }],
        }
        res_bad = run_cli_raw(
            ["speaking-review-update", "--db", str(db_path), "--id", str(sid)],
            db_path=db_path,
            payload=bad_update,
        )
        assert res_bad.returncode == 1
        err_bad = json.loads(res_bad.stderr)
        assert err_bad["target_type"] == "speaking_session" and err_bad["record_id"] == sid
        assert any("conflicts with" in e for e in err_bad["alignment_errors"])
        attachments_dir = db_path.parent / "attachments"
        ingested_after_fail = list(attachments_dir.rglob("*.wav")) if attachments_dir.exists() else []
        assert ingested_after_fail == [], f"Orphan audio leaked after rollback: {ingested_after_fail}"
        with open_conn(db_path) as conn:
            assert conn.execute("SELECT status, band_overall FROM speaking_sessions WHERE id = ?;", (sid,)).fetchone() == (
                "recorded", None
            )
            assert conn.execute("SELECT COUNT(*) FROM review_drills;").fetchone()[0] == 0

        # 2. Valid review_drills commits session + turns + audio + drills in one transaction
        good_update = {
            **base_update,
            "review_drills": [_valid_speaking_drill(turn_id=tid)],
        }
        res_ok = run_cli_json(
            ["speaking-review-update", "--db", str(db_path), "--id", str(sid)],
            db_path=db_path,
            payload=good_update,
        )
        assert res_ok["updated"] is True and res_ok["status"] == "graded"
        assert len(res_ok["ingested_audio_paths"]) == 1
        assert res_ok["review_drills_sync"]["total_count"] == 1
        assert res_ok["review_drills_sync"]["inserted_count"] == 1
        s_sync_evs = run_cli_json(["obs-events", "--db", str(db_path), "--event-type", "drill_sync"], db_path=db_path)
        assert s_sync_evs["count"] == 1
        assert json.loads(s_sync_evs["events"][0]["meta_json"])["source"] == "speaking-review-update"

    def test_review_drills_inspect_filters_missing_records_and_true_readonly_wal_db(self, tmp_path: Path) -> None:
        ro_dir = tmp_path / "readonly drills wal"
        ro_dir.mkdir()
        db_path = ro_dir / "inspect_ro.db"
        init_db(db_path)

        # Seed 4 records:
        # - listening log: synced & 100% passed
        # - reading log: graded (has agy_diagnosis) but MISSING drills
        # - writing sub: synced & pending (0/1 passed)
        # - speaking session: synced non-strict with an alignment error
        l_log_id, l_qitem_id = _seed_listening_log(db_path)
        r_log_id, _ = _seed_reading_log(db_path)
        w_sub_id = _seed_writing_submission(db_path)
        s_sess_id, s_turn_id, _ = _seed_speaking_session(db_path, status="graded")

        l_sync = run_cli_json(
            ["review-drills-sync", "--db", str(db_path), "--strict"],
            db_path=db_path,
            payload={"log_id": l_log_id, "drills": [_valid_listening_drill(qitem_id=l_qitem_id)]},
        )
        l_drill_id = l_sync["drills"][0]["id"]
        with open_conn(db_path) as conn:
            conn.execute(
                "UPDATE review_drills SET is_passed = 1, passed_at = datetime('now', 'localtime'), attempt_count = 1 WHERE id = ?;",
                (l_drill_id,),
            )
            conn.commit()

        run_cli_json(
            ["review-drills-sync", "--db", str(db_path), "--strict"],
            db_path=db_path,
            payload={"writing_submission_id": w_sub_id, "drills": [_valid_writing_drill()]},
        )
        # Non-strict sync with min_word_count=3 produces an alignment_error captured by inspect
        run_cli_json(
            ["review-drills-sync", "--db", str(db_path)],
            db_path=db_path,
            payload={
                "speaking_session_id": s_sess_id,
                "drills": [{
                    "speaking_turn_id": s_turn_id,
                    "sort_order": 0,
                    "payload": {
                        "schema_version": 1,
                        "intent_zh": "短答",
                        "required_groups": [{"label": "表达", "accepted_phrases": ["prefer"]}],
                        "forbidden_patterns": [],
                        "min_word_count": 3,
                        "reference_answer": "I prefer solo study.",
                    },
                }],
            },
        )

        # Full inspect
        full = run_cli_json(["review-drills-inspect", "--db", str(db_path)], db_path=db_path)
        assert full["scanned_record_count"] == 4
        assert full["total_records_with_drills"] == 3
        assert full["passed_record_count"] == 1
        assert full["pending_record_count"] == 2
        assert full["missing_drills_record_count"] == 1
        assert full["alignment_error_count"] >= 1
        assert [m["record_id"] for m in full["missing_drills_records"]] == [r_log_id]

        # --pending hides fully passed listening record, keeps reading (missing) + writing (pending) + speaking (pending+err)
        pending = run_cli_json(["review-drills-inspect", "--db", str(db_path), "--pending"], db_path=db_path)
        assert pending["pending_only"] is True
        pending_keys = {(it["target_type"], it["record_id"]) for it in pending["items"]}
        assert ("practice_log", l_log_id) not in pending_keys
        assert ("practice_log", r_log_id) in pending_keys
        assert ("writing_submission", w_sub_id) in pending_keys
        assert ("speaking_session", s_sess_id) in pending_keys

        # Single-target inspect
        single_l = run_cli_json(["review-drills-inspect", "--db", str(db_path), "--log-id", str(l_log_id)], db_path=db_path)
        assert single_l["is_record_passed"] is True and single_l["total_count"] == 1 and single_l["passed_count"] == 1

        # True read-only WAL test #1: ACTIVE non-empty -wal and -shm under chmod 444 files + chmod 555 directory
        wal_path = Path(str(db_path) + "-wal")
        shm_path = Path(str(db_path) + "-shm")
        # Keep an open connection with autocheckpoint disabled so -wal has live committed frames & -shm stays present
        live_conn = sqlite3.connect(str(db_path), timeout=5.0)
        try:
            live_conn.execute("PRAGMA journal_mode = WAL;")
            live_conn.execute("PRAGMA wal_autocheckpoint = 0;")
            live_conn.execute(
                "INSERT INTO settings (key, value) VALUES ('wal_probe_marker', 'live_wal_frame') "
                "ON CONFLICT(key) DO UPDATE SET value = excluded.value;"
            )
            live_conn.commit()
            assert wal_path.exists() and wal_path.stat().st_size > 0
            assert shm_path.exists() and shm_path.stat().st_size > 0

            db_sha_before = hashlib.sha256(db_path.read_bytes()).hexdigest()
            wal_sha_before = hashlib.sha256(wal_path.read_bytes()).hexdigest()
            entries_before = sorted(os.listdir(ro_dir))

            os.chmod(db_path, 0o444)
            os.chmod(wal_path, 0o444)
            os.chmod(shm_path, 0o444)
            os.chmod(ro_dir, 0o555)
            try:
                ro_active = run_cli_json(["review-drills-inspect", "--db", str(db_path), "--pending"], db_path=db_path)
                assert ro_active["scanned_record_count"] == 4
                assert ro_active["missing_drills_record_count"] == 1
                ro_writing = run_cli_json(
                    ["review-drills-inspect", "--db", str(db_path), "--writing-id", str(w_sub_id)], db_path=db_path
                )
                assert ro_writing["total_count"] == 1 and ro_writing["pending_count"] == 1
                assert sorted(os.listdir(ro_dir)) == entries_before
                assert hashlib.sha256(db_path.read_bytes()).hexdigest() == db_sha_before
                assert hashlib.sha256(wal_path.read_bytes()).hexdigest() == wal_sha_before
            finally:
                os.chmod(ro_dir, stat.S_IRWXU | stat.S_IRGRP | stat.S_IXGRP | stat.S_IROTH | stat.S_IXOTH)
                for p in (db_path, wal_path, shm_path):
                    if p.exists():
                        os.chmod(p, stat.S_IRUSR | stat.S_IWUSR | stat.S_IRGRP | stat.S_IROTH)
        finally:
            live_conn.close()

        # True read-only WAL test #2: SEALED DB (no sidecars) under chmod 444 + chmod 555 (immutable fallback)
        with open_conn(db_path) as conn:
            conn.execute("PRAGMA wal_checkpoint(TRUNCATE);")
            conn.commit()
        for sidecar in (wal_path, shm_path):
            if sidecar.exists():
                sidecar.unlink()
        sealed_sha = hashlib.sha256(db_path.read_bytes()).hexdigest()
        sealed_entries = sorted(os.listdir(ro_dir))
        os.chmod(db_path, 0o444)
        os.chmod(ro_dir, 0o555)
        try:
            ro_sealed = run_cli_json(["review-drills-inspect", "--db", str(db_path), "--skill", "writing"], db_path=db_path)
            assert ro_sealed["total_count"] == 1 and ro_sealed["pending_count"] == 1
            assert sorted(os.listdir(ro_dir)) == sealed_entries
            assert hashlib.sha256(db_path.read_bytes()).hexdigest() == sealed_sha
        finally:
            os.chmod(ro_dir, stat.S_IRWXU | stat.S_IRGRP | stat.S_IXGRP | stat.S_IROTH | stat.S_IXOTH)
            os.chmod(db_path, stat.S_IRUSR | stat.S_IWUSR | stat.S_IRGRP | stat.S_IROTH)

        missing_db = tmp_path / "missing_inspect_target.db"
        res_missing = run_cli_raw(["review-drills-inspect", "--db", str(missing_db)], db_path=missing_db)
        assert res_missing.returncode != 0
        assert not missing_db.exists()
        assert not Path(str(missing_db) + "-wal").exists()
        assert not Path(str(missing_db) + "-shm").exists()


class TestReviewVerificationObservabilitySpeechAndUI:
    def test_drill_telemetry_obs_summary_omission_aggregation_events_and_perf_metrics(self, tmp_path: Path) -> None:
        db_path = tmp_path / "drill_obs.db"
        init_db(db_path)

        # 1. Without any drill events, obs-summary MUST omit review_drills_summary
        run_cli_json(
            ["obs-record-batch", "--db", str(db_path)],
            db_path=db_path,
            payload={
                "session_id": "sess-no-drills",
                "ui_events": [
                    {"ts": "2026-12-10T01:00:00.000Z", "event_type": "tab_switch", "entity_type": "tab", "entity_id": "review"}
                ],
            },
        )
        summary_empty = run_cli_json(["obs-summary", "--db", str(db_path)], db_path=db_path)
        assert "review_drills_summary" not in summary_empty

        # 2. Emit drill_sync automatically via review-drills-sync CLI
        sub_id = _seed_writing_submission(db_path)
        run_cli_json(
            ["review-drills-sync", "--db", str(db_path), "--strict"],
            db_path=db_path,
            payload={"writing_submission_id": sub_id, "drills": [_valid_writing_drill()]},
        )
        sync_events = run_cli_json(
            ["obs-events", "--db", str(db_path), "--event-type", "drill_sync"],
            db_path=db_path,
        )
        assert sync_events["count"] == 1
        sync_meta = json.loads(sync_events["events"][0]["meta_json"])
        assert sync_meta["skill"] == "writing"
        assert sync_meta["target_table"] == "writing_submissions"
        assert sync_meta["target_id"] == sub_id
        assert sync_meta["total"] == 1 and sync_meta["inserted"] == 1
        assert sync_meta["strict"] is True and sync_meta["source"] == "review-drills-sync"

        # 3. Record drill_session, drill_attempt, speech_recognition & all 4 new fluidity perf metrics
        run_cli_json(
            ["obs-record-batch", "--db", str(db_path)],
            db_path=db_path,
            payload={
                "session_id": "sess-drills-1",
                "ui_events": [
                    {
                        "ts": "2026-12-10T02:00:00.000Z", "event_type": "drill_session",
                        "entity_type": "writing_submission", "entity_id": str(sub_id),
                        "meta_json": json.dumps({"outcome": "started", "skill": "writing"}),
                    },
                    {
                        "ts": "2026-12-10T02:01:00.000Z", "event_type": "drill_session",
                        "entity_type": "writing_submission", "entity_id": str(sub_id), "duration_ms": 60000,
                        "meta_json": json.dumps({"outcome": "passed", "skill": "writing", "all_passed": "1"}),
                    },
                    {
                        "ts": "2026-12-10T02:02:00.000Z", "event_type": "drill_session",
                        "entity_type": "speaking_session", "entity_id": "9", "duration_ms": 15000,
                        "meta_json": json.dumps({"outcome": "abandoned", "skill": "speaking", "all_passed": "0"}),
                    },
                    {
                        "ts": "2026-12-10T02:00:10.000Z", "event_type": "drill_attempt",
                        "entity_type": "review_drill", "entity_id": "1",
                        "meta_json": json.dumps({"skill": "listening", "passed": "1"}),
                    },
                    {
                        "ts": "2026-12-10T02:00:20.000Z", "event_type": "drill_attempt",
                        "entity_type": "review_drill", "entity_id": "2",
                        "meta_json": json.dumps({"skill": "reading", "passed": "0", "fail_reason": "mismatch"}),
                    },
                    {
                        "ts": "2026-12-10T02:00:30.000Z", "event_type": "drill_attempt",
                        "entity_type": "review_drill", "entity_id": "3",
                        "meta_json": json.dumps({"skill": "writing", "passed": "1"}),
                    },
                    {
                        "ts": "2026-12-10T02:00:40.000Z", "event_type": "drill_attempt",
                        "entity_type": "review_drill", "entity_id": "4",
                        "meta_json": json.dumps({"skill": "speaking", "passed": "0", "fail_reason": "forbidden_hit"}),
                    },
                    {
                        "ts": "2026-12-10T02:00:41.000Z", "event_type": "speech_recognition",
                        "entity_type": "review_drill", "entity_id": "4", "duration_ms": 220,
                        "meta_json": json.dumps({"outcome": "success", "locale": "en-US", "on_device": "1"}),
                    },
                    {
                        "ts": "2026-12-10T02:00:42.000Z", "event_type": "speech_recognition",
                        "entity_type": "review_drill", "entity_id": "4",
                        "meta_json": json.dumps({"outcome": "speech_denied"}),
                    },
                    {
                        "ts": "2026-12-10T02:00:43.000Z", "event_type": "speech_recognition",
                        "entity_type": "review_drill", "entity_id": "4",
                        "meta_json": json.dumps({"outcome": "no_speech"}),
                    },
                    {
                        "ts": "2026-12-10T02:00:44.000Z", "event_type": "speech_recognition",
                        "entity_type": "review_drill", "entity_id": "4",
                        "meta_json": json.dumps({"outcome": "error"}),
                    },
                ],
                "perf_samples": [
                    {"ts": "2026-12-10T02:00:10.000Z", "sample_kind": "fluidity", "metric_name": "drill_eval_ms", "value": 0.42, "unit": "ms"},
                    {"ts": "2026-12-10T02:00:11.000Z", "sample_kind": "fluidity", "metric_name": "drill_eval_ms", "value": 0.88, "unit": "ms"},
                    {"ts": "2026-12-10T02:00:12.000Z", "sample_kind": "fluidity", "metric_name": "speech_start_ms", "value": 124.5, "unit": "ms"},
                    {"ts": "2026-12-10T02:00:13.000Z", "sample_kind": "fluidity", "metric_name": "speech_first_partial_ms", "value": 310.0, "unit": "ms"},
                    {"ts": "2026-12-10T02:00:14.000Z", "sample_kind": "fluidity", "metric_name": "speech_finalize_ms", "value": 605.2, "unit": "ms"},
                ],
            },
        )

        # Verify obs-summary review_drills_summary complete aggregation
        summary = run_cli_json(["obs-summary", "--db", str(db_path)], db_path=db_path)
        rds = summary["review_drills_summary"]
        assert rds["session_total"] == 2
        assert rds["session_passed_count"] == 1
        assert rds["session_abandoned_count"] == 1
        assert rds["session_by_outcome"] == {"started": 1, "passed": 1, "abandoned": 1}
        assert rds["attempt_total"] == 4
        assert rds["attempt_passed_count"] == 2
        assert rds["attempt_failed_count"] == 2
        assert rds["attempt_pass_rate"] == pytest.approx(0.5, abs=1e-4)
        assert [s["skill"] for s in rds["attempt_by_skill"]] == ["listening", "reading", "writing", "speaking"]
        assert rds["attempt_fail_reasons"] == {"mismatch": 1, "forbidden_hit": 1}
        assert rds["speech_total"] == 4
        assert rds["speech_success_count"] == 1
        assert rds["speech_permission_denied_count"] == 1
        assert rds["speech_no_speech_count"] == 1
        assert rds["speech_failed_count"] == 1
        assert rds["sync_count"] == 1

        # Verify obs-events --event-type supports all 4 drill event types
        expected_counts = {
            "drill_session": 3,
            "drill_attempt": 4,
            "speech_recognition": 4,
            "drill_sync": 1,
        }
        for ev_type, exp_count in expected_counts.items():
            ev_res = run_cli_json(
                ["obs-events", "--db", str(db_path), "--event-type", ev_type],
                db_path=db_path,
            )
            assert ev_res["count"] == exp_count
            assert all(e["event_type"] == ev_type for e in ev_res["events"])

        # Verify obs-perf --metric supports all 4 new fluidity metrics
        for metric, exp_n in (
            ("drill_eval_ms", 2),
            ("speech_start_ms", 1),
            ("speech_first_partial_ms", 1),
            ("speech_finalize_ms", 1),
        ):
            perf_res = run_cli_json(
                ["obs-perf", "--db", str(db_path), "--kind", "fluidity", "--metric", metric],
                db_path=db_path,
            )
            assert perf_res["total_samples"] == exp_n
            fluidity = perf_res["by_category"]["fluidity"]
            assert len(fluidity) == 1 and fluidity[0]["metric_name"] == metric and fluidity[0]["count"] == exp_n

    def test_local_offline_speech_recognizer_and_packaging_contracts(self, tmp_path: Path) -> None:
        recognizer_path = VIEWS_DIR / "Shared" / "LocalOfflineSpeechRecognizer.swift"
        assert recognizer_path.is_file()
        raw = recognizer_path.read_text(encoding="utf-8")
        code = strip_swift_comments_and_strings(raw)

        # Strict offline en-US + zero contextualStrings + zero cloud fallback
        assert 'enforcedLocaleIdentifier = "en-US"' in raw
        assert "request.requiresOnDeviceRecognition = true" in code
        assert "request.shouldReportPartialResults = true" in code
        assert "request.contextualStrings = []" in code
        assert "recognizer.supportsOnDeviceRecognition" in code
        assert "requiresOnDeviceRecognition = false" not in code
        assert not re.search(r"contextualStrings\s*=\s*\[[^\]]+\]", code), "contextualStrings must always stay empty"

        # Zero idle polling timers
        forbidden_timers = re.compile(
            r"\b(?:Timer\.scheduledTimer|Timer\.publish|DispatchSource\.makeTimerSource|CADisplayLink)\b"
        )
        assert not forbidden_timers.search(code), "LocalOfflineSpeechRecognizer must not use polling timers"

        # Lifecycle & observability privacy contracts
        assert "ObservabilityLifecycleBridge.shared.register(" in code
        assert 'ObsLog.logger(category: "OfflineSpeechRecognizer")' in raw
        assert 'ObsSignposter(category: "OfflineSpeech")' in raw
        assert "privacy: .private" in raw

        # Packaging contract: Info.plist in build_app.sh must declare valid NSSpeechRecognitionUsageDescription
        build_sh = (REPO_ROOT / "app" / "scripts" / "build_app.sh").read_text(encoding="utf-8")
        plist_match = re.search(r"cat > \"\$CONTENTS_DIR/Info\.plist\" <<EOF\n(.*?)\nEOF", build_sh, re.DOTALL)
        assert plist_match is not None, "Could not locate Info.plist heredoc in build_app.sh"
        plist_xml = re.sub(r"\$\{[A-Z_]+\}", "TEST_VAL", plist_match.group(1))
        parsed_plist = plistlib.loads(plist_xml.encode("utf-8"))
        assert parsed_plist.get("NSMicrophoneUsageDescription")
        speech_desc = parsed_plist.get("NSSpeechRecognitionUsageDescription", "")
        assert isinstance(speech_desc, str) and len(speech_desc.strip()) > 0
        assert "离线" in speech_desc

        # Runtime check of LocalSpeechRunMetrics & LocalSpeechTelemetryEvent serialization
        swift_views_probe = r"""
import Foundation
import IELTSData
import IELTSViews

@main
struct SpeechModelProbe {
    static func main() throws {
        let ev = LocalSpeechTelemetryEvent(
            runId: "run-1",
            stage: .finalized,
            reason: "is_final",
            startMs: 85.4,
            firstPartialMs: 210.2,
            finalizeMs: 590.6,
            audioDurationMs: 2400.0,
            partialUpdateCount: 6,
            wordCount: LocalOfflineSpeechRecognizer.countWords(in: "Honestly I prefer working solo daily"),
            noSpeechDetected: false
        )
        let meta = ev.toObservabilityMeta(extra: ["drill_id": "7"])
        let errEv = LocalSpeechTelemetryEvent(runId: "run-2", stage: .onDeviceUnavailable, reason: "unsupported")
        let out: [String: Any] = [
            "locale": LocalOfflineSpeechRecognizer.enforcedLocaleIdentifier,
            "word_count": ev.wordCount,
            "duration_ms": ev.durationMs ?? -1,
            "is_error": ev.isError,
            "err_is_error": errEv.isError,
            "meta_locale": meta["locale"] ?? "",
            "meta_on_device": meta["on_device"] ?? "",
            "meta_stage": meta["stage"] ?? "",
            "meta_drill_id": meta["drill_id"] ?? "",
        ]
        print(String(data: try JSONSerialization.data(withJSONObject: out), encoding: .utf8)!)
    }
}
"""
        stdout = compile_and_run_swift(
            tmp_path,
            "speech_model_probe",
            swift_views_probe,
            modules=("IELTSViews", "IELTSWeb", "IELTSData"),
            frameworks=("WebKit", "AppKit", "AVFoundation", "Speech", "CoreText", "SwiftUI"),
            parse_as_library=True,
            symlink_views_bundle=True,
            compile_timeout=60.0,
            run_timeout=30.0,
        )
        probe = json.loads(stdout)
        assert probe["locale"] == "en-US"
        assert probe["word_count"] == 6
        assert probe["duration_ms"] == 591
        assert probe["is_error"] is False and probe["err_is_error"] is True
        assert probe["meta_locale"] == "en-US" and probe["meta_on_device"] == "1"
        assert probe["meta_stage"] == "finalized" and probe["meta_drill_id"] == "7"

    def test_review_verification_ui_no_hint_post_grade_reveal_and_design_system_contracts(self, tmp_path: Path) -> None:
        verification_dir = VIEWS_DIR / "Review" / "Verification"
        shared_dir = VIEWS_DIR / "Shared"
        sprint_path = verification_dir / "ReviewVerificationSprintView.swift"
        components_path = verification_dir / "VerificationStageComponents.swift"
        cloze_path = verification_dir / "ClozeDrillStageView.swift"
        spoken_path = verification_dir / "SpokenDrillStageView.swift"
        session_path = verification_dir / "ReviewVerificationSessionModel.swift"
        audio_path = verification_dir / "DrillClipAudioController.swift"
        scaffold_path = shared_dir / "SprintStageScaffold.swift"
        inline_cloze_path = shared_dir / "InlineClozeEditor.swift"
        clips_sprint_path = VIEWS_DIR / "Clips" / "ClipConsolidationSprintView.swift"
        review_path = VIEWS_DIR / "Review" / "ReviewView.swift"

        for p in (
            sprint_path,
            components_path,
            cloze_path,
            spoken_path,
            session_path,
            audio_path,
            scaffold_path,
            inline_cloze_path,
            clips_sprint_path,
            review_path,
        ):
            assert p.is_file(), f"Missing expected verification/shared UI file: {p}"

        sprint_raw = sprint_path.read_text(encoding="utf-8")
        components_raw = components_path.read_text(encoding="utf-8")
        cloze_raw = cloze_path.read_text(encoding="utf-8")
        spoken_raw = spoken_path.read_text(encoding="utf-8")
        session_raw = session_path.read_text(encoding="utf-8")
        audio_raw = audio_path.read_text(encoding="utf-8")
        scaffold_raw = scaffold_path.read_text(encoding="utf-8")
        inline_cloze_raw = inline_cloze_path.read_text(encoding="utf-8")
        clips_sprint_raw = clips_sprint_path.read_text(encoding="utf-8")
        review_raw = review_path.read_text(encoding="utf-8")

        sprint_code = strip_swift_comments_and_strings(sprint_raw)
        components_code = strip_swift_comments_and_strings(components_raw)
        cloze_code = strip_swift_comments_and_strings(cloze_raw)
        spoken_code = strip_swift_comments_and_strings(spoken_raw)
        session_code = strip_swift_comments_and_strings(session_raw)
        audio_code = strip_swift_comments_and_strings(audio_raw)
        scaffold_code = strip_swift_comments_and_strings(scaffold_raw)
        inline_cloze_code = strip_swift_comments_and_strings(inline_cloze_raw)
        clips_sprint_code = strip_swift_comments_and_strings(clips_sprint_raw)

        # 1. Zero hint buttons / hint state across all sprint, component & stage views
        hint_pat = re.compile(r'"[^"]*(?:显示提示|看提示|首字母提示|给我提示|提示字母)[^"]*"|\bhintLevel\b|\brevealHint\b')
        for label, raw_src in (
            ("sprint", sprint_raw),
            ("components", components_raw),
            ("inline_cloze", inline_cloze_raw),
            ("scaffold", scaffold_raw),
            ("cloze", cloze_raw),
            ("spoken", spoken_raw),
        ):
            assert not hint_pat.search(raw_src), f"Forbidden hint UI found in {label} view"

        # 2. source_mistake_ref MUST ONLY be rendered post-grading (inside evaluationFeedbackSection), NEVER pre-grading
        assert "sourceMistakeRef" in cloze_code
        assert "sourceMistakeRef" not in components_code and "sourceMistakeRef" not in inline_cloze_code
        eval_feedback_body = extract_method_body(cloze_code, r"\bfunc\s+evaluationFeedbackSection\b[^{]*\{")
        assert "sourceMistakeRef" in eval_feedback_body
        for pre_grade_prop in (
            r"\bvar\s+stimulusSection\b[^{]*\{",
            r"\bvar\s+clozeTaskSection\b[^{]*\{",
            r"\bvar\s+promptActionRow\b[^{]*\{",
        ):
            assert "sourceMistakeRef" not in extract_method_body(cloze_code, pre_grade_prop), (
                f"sourceMistakeRef leaked into pre-grading section {pre_grade_prop}"
            )

        # 3. Speaking reference_answer MUST ONLY be revealed post-grading when !eval.passed
        spoken_eval_body = extract_method_body(spoken_code, r"\bfunc\s+evaluationSection\b[^{]*\{")
        assert "referenceAnswer" in spoken_eval_body
        assert "if !eval.passed" in spoken_eval_body
        for pre_grade_prop in (
            r"\bvar\s+examinerPromptSection\b[^{]*\{",
            r"\bvar\s+criteriaChecklistSection\b[^{]*\{",
            r"\bvar\s+recordingSection\b[^{]*\{",
        ):
            assert "referenceAnswer" not in extract_method_body(spoken_code, pre_grade_prop)

        # 4. Zero idle polling timers & non-observed tracker / recorder discipline
        forbidden_timers = re.compile(
            r"\b(?:Timer\.scheduledTimer|Timer\.publish|DispatchSource\.makeTimerSource|CADisplayLink)\b"
        )
        for p, code_src in (
            (sprint_path, sprint_code),
            (components_path, components_code),
            (cloze_path, cloze_code),
            (spoken_path, spoken_code),
            (session_path, session_code),
            (audio_path, audio_code),
            (scaffold_path, scaffold_code),
            (inline_cloze_path, inline_cloze_code),
        ):
            assert not forbidden_timers.search(code_src), f"Polling timer forbidden in {p.name}"
            assert not re.search(r"@(?:Published|ObservedObject|StateObject)[^\n]*observabilityRecorder", code_src), (
                f"observabilityRecorder must not be observable in {p.name}"
            )

        tracker_header = re.search(r"\bclass\s+ReviewVerificationSessionTracker\b([^{]*)\{", session_code)
        assert tracker_header is not None
        assert "ObservableObject" not in tracker_header.group(1)
        assert "@Published" not in extract_class_body(session_code, "ReviewVerificationSessionTracker")

        # 5. Full telemetry, shared scaffold & design system wiring contracts
        for token in (
            ".drillSession",
            ".drillAttempt",
            ".speechRecognition",
            "ObsPerfMetricName.drillEvalMs",
            "ObsPerfMetricName.speechStartMs",
            "ObsPerfMetricName.speechFirstPartialMs",
            "ObsPerfMetricName.speechFinalizeMs",
            "ObsLog.drills",
            "ObsLog.speech",
            "recordRecentError(",
            "recordReviewDrillAttempt(",
        ):
            assert token in session_code, f"ReviewVerificationSessionModel missing {token}"

        assert "DSPageToolbar(" in scaffold_code
        assert "minHeight: geo.size.height, alignment: .center" in scaffold_code
        for scaffold_symbol in (
            "public struct SprintStageToolbar",
            "public struct SprintCenteredStageCanvas",
            "public struct SprintStateStage",
            "public struct SprintActionRow",
        ):
            assert scaffold_symbol in scaffold_code, f"Shared/SprintStageScaffold missing {scaffold_symbol}"

        for sprint_label, src_code in (("ReviewVerificationSprintView", sprint_code), ("ClipConsolidationSprintView", clips_sprint_code)):
            assert "SprintStageToolbar(" in src_code, f"{sprint_label} must reuse SprintStageToolbar"
            assert "SprintCenteredStageCanvas(" in src_code, f"{sprint_label} must reuse SprintCenteredStageCanvas"
            assert "SprintStateStage(" in src_code, f"{sprint_label} must reuse SprintStateStage"
        assert "unifiedStateStage" not in clips_sprint_code
        assert "func stateStage(" not in sprint_code
        assert "DS.Layout.proseMaxWidth" in sprint_code

        assert "DS.TextMark.deleted" in cloze_code
        assert "DS.TextMark.deleted" in spoken_code or ".textMark(.deleted)" in spoken_code
        assert "Reicon(.microphone2" in spoken_code
        reicon_paths = (VIEWS_DIR / "DesignSystem" / "ReiconPaths.generated.swift").read_text(encoding="utf-8")
        assert "case microphone2" in reicon_paths
        assert "ReviewVerificationSprintView(" in review_raw
        assert "fetchReviewDrillProgressMap(forSkill:" in review_raw
        for code_src in (sprint_code, components_code, cloze_code, spoken_code, scaffold_code, inline_cloze_code):
            assert not re.search(r"\bColor\s*\(\s*red\s*:|\bFont\.system\s*\(", code_src), (
                "Verification & shared views must exclusively use DS design system color/font tokens"
            )

        # 6. Zero domain redlines (background CLI / external paid LLM APIs)
        redline_pat = re.compile(r"(?:agy\s+-p|openai\.com|anthropic\.com|generativelanguage\.googleapis\.com)")
        for raw_src in (sprint_raw, components_raw, cloze_raw, spoken_raw, session_raw, audio_raw, scaffold_raw, inline_cloze_raw):
            assert not redline_pat.search(raw_src)

        # 7. Standardized shared & verification component contracts:
        #    - Listening verification reuses Shared AudioPlayerBar (zero duplicated slice audio structs)
        #    - InlineClozeEditor lives in Shared/ with horizontally centered InlineBlankSlot
        #    - SprintActionRow & VerificationStageComponents reused cleanly across stages
        assert "AudioPlayerBar(" in cloze_code, "ClozeDrillStageView must reuse shared AudioPlayerBar for Listening"
        assert "secondaryControls: .persistent" in cloze_code
        assert "audioController.skip(by:" in cloze_code
        for dup_audio in ("ListeningDrillSliceAudioBar", "SliceProgressScrubber", "SliceRelativeTimeLeaf"):
            assert dup_audio not in cloze_code, f"Duplicate listening audio struct {dup_audio} must be removed from ClozeDrillStageView"
        assert re.search(r"\bfunc\s+skip\s*\(\s*by\s+delta\s*:\s*Double\s*\)", audio_code), (
            "DrillClipAudioController must define func skip(by delta: Double)"
        )

        for shared_cloze_symbol in (
            "public enum ClozeKeyboardRouting",
            "public enum InlineClozeTokenizer",
            "public struct InlineClozeFlowLayout",
            "public struct InlineClozeEditorView",
        ):
            assert shared_cloze_symbol in inline_cloze_code, f"Shared/InlineClozeEditor missing {shared_cloze_symbol}"

        inline_blank_match = re.search(r"\bstruct\s+InlineBlankSlot\b[^{]*\{", inline_cloze_code)
        assert inline_blank_match is not None
        inline_blank_body = extract_brace_block(inline_cloze_code, inline_blank_match.end() - 1)
        assert ".multilineTextAlignment(.center)" in inline_blank_body, (
            "InlineBlankSlot must horizontally center typed spelling with .multilineTextAlignment(.center)"
        )
        assert "alignment: .center" in inline_blank_body
        assert "alignment: .firstTextBaseline" in inline_blank_body

        for verification_symbol in (
            "struct VerificationRetryBadge",
            "struct VerificationEvaluationBanner",
            "struct VerificationLabeledSection",
        ):
            assert verification_symbol in components_code, f"VerificationStageComponents missing {verification_symbol}"

        assert "InlineClozeEditorView(" in cloze_code
        assert "SprintActionRow(" in cloze_code and "SprintActionRow(" in spoken_code and "SprintActionRow(" in clips_sprint_code
        assert "VerificationEvaluationBanner(" in cloze_code and "VerificationEvaluationBanner(" in spoken_code
        assert "VerificationRetryBadge(" in cloze_code and "VerificationRetryBadge(" in spoken_code
        assert "VerificationLabeledSection(" in cloze_code and "VerificationLabeledSection(" in spoken_code
        assert "DSInputField(" not in cloze_code and "DSInputField(" not in components_code and "DSInputField(" not in inline_cloze_code, (
            "Cloze stages must use inline-in-sentence blanks instead of stacked bottom DSInputField boxes"
        )

        for label, code_src in (
            ("components", components_code),
            ("inline_cloze", inline_cloze_code),
            ("cloze", cloze_code),
            ("spoken", spoken_code),
        ):
            assert "DS.Color.surface" not in code_src, f"Open editorial canvas forbids DS.Color.surface card boxes in {label}"
            assert "Divider(" not in code_src, f"Horizontal/vertical Divider() is forbidden in {label}"
            assert "DS.TextMark.guessed" not in code_src, f"Empty blanks must not apply dashed DS.TextMark.guessed underline in {label}"

        assert "DS.Color.hairline" not in components_code and "DS.Color.hairline" not in inline_cloze_code and "DS.Color.hairline" not in spoken_code
        assert "DS.Color.fillHover" not in eval_feedback_body, "sourceMistakeRef must be unboxed on open canvas"
        assert "(\\(idx))" not in cloze_raw and "(\\(index))" not in inline_cloze_raw and "(\\(blankIndex))" not in inline_cloze_raw
        assert "(\\(result.index))" not in cloze_raw

        cues_body = extract_method_body(inline_cloze_code, r"\bvar\s+cuesSection\b[^{]*\{")
        assert "DSChip" not in cues_body, "blank.cue must render as plain text without gray DSChip pill fill"
        assert "DS.Color.inkSecondary" in cues_body

        for forbidden_cloze_hint in (
            "shortcutHint",
            "Tab 切空",
            "Enter 提交",
            "⌘R 重播",
            "提交判分 Enter",
            "重播切片 R",
            "继续 Enter",
        ):
            assert forbidden_cloze_hint not in cloze_raw and forbidden_cloze_hint not in inline_cloze_raw and forbidden_cloze_hint not in components_raw, (
                f"Shortcut caption/key tooltip leaked in cloze UI: {forbidden_cloze_hint}"
            )

        for forbidden_spoken_hint in (
            "按住 Space",
            "松开 Space",
            "取消本次录音 Esc",
            "重播考官问题 R",
            "继续 Enter",
        ):
            assert forbidden_spoken_hint not in spoken_raw, f"Shortcut caption/key tooltip leaked in SpokenDrillStageView: {forbidden_spoken_hint}"

        assert "按住 Space" not in session_raw, "Hardcoded Space shortcut text must not remain in ReviewVerificationSessionModel"
        assert ".onSubmit(" not in inline_cloze_code and ".onSubmit(" not in components_code, (
            "InlineBlankSlot must not wire TextField.onSubmit directly; VerificationKeyEventMonitor owns customizable confirmOrAdvance"
        )
        assert "ClozeKeyboardRouting.resolveConfirm(" in sprint_code, (
            "ReviewVerificationSprintView must route Cloze keyboard confirm through ClozeKeyboardRouting.resolveConfirm"
        )
        assert "proposedWidth.isFinite" in inline_cloze_code, (
            "InlineClozeFlowLayout.sizeThatFits must guard against non-finite (.infinity) width proposals"
        )

        # 8. Runtime unit probe of InlineClozeTokenizer, ClozeKeyboardRouting & DrillClipAudioController.skip(by:)
        probe_wav = _write_test_wav(tmp_path / "drill_slice_30s.wav", duration_sec=30.0, sample_rate=8_000, seed=3)
        tokenizer_probe = f"""
import Foundation
import IELTSData
@testable import IELTSViews

@main
struct InlineClozeTokenizerProbe {{
    @MainActor
    static func main() throws {{
        func summarize(_ template: String) -> [[String: Any]] {{
            let p = ClozeDrillPayload(
                template: template,
                blanks: [
                    ClozeBlank(index: 1, answer: "a"),
                    ClozeBlank(index: 2, answer: "b"),
                    ClozeBlank(index: 3, answer: "c"),
                ],
                stimulus: ClozeStimulus(kind: .transferPrompt)
            )
            return InlineClozeTokenizer.tokenize(p.templateSegments()).map {{ tok in
                switch tok {{
                case .word(_, let text, let glued):
                    return ["kind": "word", "text": text, "glued": glued]
                case .blank(_, let index, let leading, let trailing, let glued):
                    return ["kind": "blank", "index": index, "leading": leading, "trailing": trailing, "glued": glued]
                case .lineBreak:
                    return ["kind": "break"]
                }}
            }}
        }}

        func routeLabel(_ blanks: [Int], _ inputs: [Int: String], _ focused: Int?) -> String {{
            switch ClozeKeyboardRouting.resolveConfirm(blankIndices: blanks, inputs: inputs, focusedBlankIndex: focused) {{
            case .focusBlank(let idx): return "focus:\\(idx)"
            case .submit: return "submit"
            case nil: return "nil"
            }}
        }}

        // Runtime DrillClipAudioController.skip(by:) slice-clamped probe
        let wavURL = URL(fileURLWithPath: {json.dumps(str(probe_wav))})
        let audio = DrillClipAudioController()
        let stimulus = ClozeStimulus(kind: .audioClip, part: 2, audioStartSec: 10.0, audioEndSec: 22.0)
        audio.configureSlice(trackKey: "listening-drill:77", url: wavURL, stimulus: stimulus, drillId: 77, autoPlay: false)
        let deadline = Date(timeIntervalSinceNow: 5.0)
        while !audio.isReady && Date() < deadline {{
            RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.02))
        }}
        let ready = audio.isReady
        let clipDuration = audio.clipDurationSec
        audio.skip(by: 5.0)
        let afterFwd1 = audio.currentRelativeTime
        let secAfterFwd1 = audio.relativeWholeSecondState.displayedSecond
        audio.skip(by: 5.0)
        let afterFwd2 = audio.currentRelativeTime
        audio.skip(by: 50.0)
        let afterOvershoot = audio.currentRelativeTime
        audio.skip(by: -5.0)
        let afterBack1 = audio.currentRelativeTime
        audio.skip(by: -100.0)
        let afterUndershoot = audio.currentRelativeTime
        audio.skip(by: .nan)
        let afterNaN = audio.currentRelativeTime
        let pausedAfterSkips = !audio.isPlaying
        audio.cleanup()

        let out: [String: Any] = [
            "trailing_dot": summarize("Learn how to {{{{1}}}} model {{{{2}}}}."),
            "leading_blank": summarize("{{{{1}}}} compelling factor."),
            "quotes_and_possessive": summarize("He called “{{{{1}}}}”, and {{{{2}}}}’s work."),
            "adjacent_dash": summarize("Costs rose {{{{1}}}}% in {{{{2}}}}–{{{{3}}}}."),
            "newline": summarize("Line one {{{{1}}}}.\\nLine two {{{{2}}}}."),
            "route_b1_filled_b2_empty": routeLabel([1, 2], [1: "repair", 2: "   "], 1),
            "route_b1_empty_b2_filled": routeLabel([1, 2], [1: "", 2: "planes"], 2),
            "route_three_blanks_advance_forward": routeLabel([1, 2, 3], [1: "", 2: "mid", 3: ""], 2),
            "route_both_empty_stays_on_focused": routeLabel([1, 2], [:], 1),
            "route_both_empty_unfocused": routeLabel([1, 2], [:], nil),
            "route_all_filled_submits": routeLabel([1, 2], [1: "repair", 2: "planes"], 2),
            "route_single_empty": routeLabel([1], [1: "  "], 1),
            "route_single_filled": routeLabel([1], [1: "Another"], 1),
            "skip_ready": ready,
            "skip_clip_duration": clipDuration,
            "skip_after_fwd1": afterFwd1,
            "skip_sec_after_fwd1": secAfterFwd1,
            "skip_after_fwd2": afterFwd2,
            "skip_after_overshoot": afterOvershoot,
            "skip_after_back1": afterBack1,
            "skip_after_undershoot": afterUndershoot,
            "skip_after_nan": afterNaN,
            "skip_paused_preserved": pausedAfterSkips,
        ]
        print(String(data: try JSONSerialization.data(withJSONObject: out), encoding: .utf8)!)
    }}
}}
"""
        tok_out = compile_and_run_swift(
            tmp_path,
            "inline_cloze_tokenizer_probe",
            tokenizer_probe,
            modules=("IELTSViews", "IELTSWeb", "IELTSData"),
            frameworks=("WebKit", "AppKit", "AVFoundation", "Speech", "CoreText", "SwiftUI"),
            parse_as_library=True,
            symlink_views_bundle=True,
            compile_timeout=60.0,
            run_timeout=30.0,
        )
        tok = json.loads(tok_out)
        b2_dot = [x for x in tok["trailing_dot"] if x["kind"] == "blank" and x["index"] == 2][0]
        assert b2_dot["trailing"] == "." and tok["trailing_dot"][-1]["kind"] == "blank"
        assert tok["leading_blank"][0] == {"kind": "blank", "index": 1, "leading": "", "trailing": "", "glued": False}
        q_blanks = [x for x in tok["quotes_and_possessive"] if x["kind"] == "blank"]
        assert q_blanks[0]["leading"] == "“" and q_blanks[0]["trailing"] == "”,"
        assert q_blanks[1]["trailing"] == "’s"
        adj_blanks = [x for x in tok["adjacent_dash"] if x["kind"] == "blank"]
        assert adj_blanks[0]["trailing"] == "%"
        assert adj_blanks[1]["trailing"] == "–" and adj_blanks[2]["glued"] is True and adj_blanks[2]["trailing"] == "."
        assert any(x["kind"] == "break" for x in tok["newline"])
        assert tok["route_b1_filled_b2_empty"] == "focus:2"
        assert tok["route_b1_empty_b2_filled"] == "focus:1"
        assert tok["route_three_blanks_advance_forward"] == "focus:3"
        assert tok["route_both_empty_stays_on_focused"] == "focus:1"
        assert tok["route_both_empty_unfocused"] == "focus:1"
        assert tok["route_all_filled_submits"] == "submit"
        assert tok["route_single_empty"] == "focus:1"
        assert tok["route_single_filled"] == "submit"
        assert tok["skip_ready"] is True
        assert tok["skip_clip_duration"] == pytest.approx(17.5, abs=0.05)
        assert tok["skip_after_fwd1"] == pytest.approx(5.0, abs=0.05)
        assert tok["skip_sec_after_fwd1"] == 5
        assert tok["skip_after_fwd2"] == pytest.approx(10.0, abs=0.05)
        assert tok["skip_after_overshoot"] == pytest.approx(17.5, abs=0.05)
        assert tok["skip_after_back1"] == pytest.approx(12.5, abs=0.05)
        assert tok["skip_after_undershoot"] == pytest.approx(0.0, abs=0.05)
        assert tok["skip_after_nan"] == pytest.approx(0.0, abs=0.05)
        assert tok["skip_paused_preserved"] is True
