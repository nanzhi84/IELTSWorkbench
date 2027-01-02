from __future__ import annotations

import hashlib
import json
import plistlib
import re
import sqlite3
import stat
from pathlib import Path
from typing import Any

import pytest

from conftest import (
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
    write_test_wav,
)
from test_design_system_lint import strip_swift_comments_and_strings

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
                "INSERT INTO practice_logs (practiced_date, skill, test_name, raw_score, band_score) "
                "VALUES ('2026-12-10', 'listening', '剑18 Test 1 Listening', 32, 7.5);"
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
                "INSERT INTO practice_logs (practiced_date, skill, test_name, raw_score, band_score) "
                "VALUES ('2026-12-10', 'reading', '剑18 Test 1 Reading', 31, 7.0);"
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
                "practiced_date, task_type, test_name, prompt_text, essay_text, word_count, duration_sec, status, "
                "band_overall, tr_score, cc_score, lr_score, gra_score, review_json"
                ") VALUES ('2026-12-10', 'task2', '剑18 Test 2 Task 2', 'Should public transport be free?', ?, ?, 1800, ?, "
                "6.0, 6.0, 6.0, 6.0, 6.0, ?);",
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
                    "highlights": [{"phrase": "expanded rapidly", "meaning_hint": "迅速扩张"}],
                    "text": s1_rw + " Nevertheless, municipal authorities must still balance capital upkeep.",
                }
            ],
        },
        "next_rules": [{"title": "替换口语程度副词", "detail": "避免 very fast，改用 markedly / rapidly。"}],
    }

def _seed_speaking_session(
    db_path: Path, *, status: str = "recorded", model_answer_text: str = ""
) -> tuple[int, int, str]:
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
                "INSERT INTO speaking_turns ("
                "session_id, part, turn_order, source_question_key, examiner_question, user_transcript, model_answer_text"
                ") VALUES (?, 1, 1, ?, 'Do you prefer studying alone or in a group?', "
                "'I very like study alone because I can focus better.', ?);",
                (sid, qkey, model_answer_text),
            ).lastrowid
        )
        conn.commit()
    return sid, tid, qkey

def _seed_speaking_turn(
    db_path: Path,
    *,
    session_id: int,
    part: int = 2,
    turn_order: int = 2,
    qkey: str = "ielts--c18_sp_t1_p2__1",
    examiner_question: str = "Describe a quiet place you like to visit.",
    user_transcript: str = "I often go to the university library.",
    model_answer_text: str = "One peaceful spot I regularly visit is the top floor of my university library.",
) -> int:
    with open_conn(db_path) as conn:
        tid = int(
            conn.execute(
                "INSERT INTO speaking_turns ("
                "session_id, part, turn_order, source_question_key, examiner_question, user_transcript, model_answer_text"
                ") VALUES (?, ?, ?, ?, ?, ?, ?);",
                (session_id, part, turn_order, qkey, examiner_question, user_transcript, model_answer_text),
            ).lastrowid
        )
        conn.commit()
    return tid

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

def _valid_speaking_drill(
    turn_id: int | None = None,
    sort_order: int = 0,
    semantic_points_zh: list[str] | None = None,
) -> dict[str, Any]:
    points = (
        semantic_points_zh
        if semantic_points_zh is not None
        else [
            "直接表明自己更偏好独自学习",
            "解释独处能减少分心并更高效地推进任务",
        ]
    )
    d: dict[str, Any] = {
        "sort_order": sort_order,
        "payload": {
            "schema_version": 1,
            "semantic_points_zh": points,
        },
        "explanation": "",
    }
    if turn_id is not None:
        d["speaking_turn_id"] = turn_id
    return d

@pytest.mark.requires_macos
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

        valid_payload = {
            "log_id": log_id,
            "review_drills": [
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
                    "review_drills": [{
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
                    "log_id": log_id,
                    "review_drills": [{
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
                    "review_drills": [{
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
                    "review_drills": [{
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
                    "review_drills": [{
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

        ok = run_cli_json(
            ["review-drills-sync", "--db", str(db_path), "--strict"],
            db_path=db_path,
            payload={"writing_submission_id": sub_id, "review_drills": [_valid_writing_drill()]},
        )
        assert ok["total_count"] == 1 and ok["alignment_errors"] == []

        near_copy = {
            "writing_submission_id": sub_id,
            "review_drills": [{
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
            "请填入 expanded 动词",
        ]
        for cue in bad_cues:
            bad_cue_payload = {
                "writing_submission_id": sub_id,
                "review_drills": [{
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

        for bad_fk in ({"question_item_id": 1}, {"speaking_turn_id": 1}):
            drill = _valid_writing_drill()
            drill.update(bad_fk)
            res_fk = run_cli_raw(
                ["review-drills-sync", "--db", str(db_path), "--strict"],
                db_path=db_path,
                payload={"writing_submission_id": sub_id, "review_drills": [drill]},
            )
            assert res_fk.returncode == 1

    def test_spoken_retell_payload_strict_validation_chinese_purity_and_unique_turn_ownership(self, tmp_path: Path) -> None:
        db_path = tmp_path / "speaking_retell_validation.db"
        init_db(db_path)
        sid1, tid1, _ = _seed_speaking_session(db_path, status="graded")
        tid1_b = _seed_speaking_turn(db_path, session_id=sid1, part=2, turn_order=2, qkey="ielts--c18_sp_t1_p2__1")
        sid2, tid2, _ = _seed_speaking_session(db_path, status="graded")
        assert sid1 != sid2 and tid1 != tid1_b and tid1 != tid2

        boundary_drills = [
            {
                "speaking_turn_id": tid1,
                "sort_order": 0,
                "payload": {
                    "schema_version": 1,
                    "semantic_points_zh": ["说明 2024 年起用 AI 工具辅助独自学习更专注"],
                },
            },
            {
                "speaking_turn_id": tid1_b,
                "sort_order": 1,
                "payload": {
                    "schema_version": 1,
                    "semantic_points_zh": [
                        "点出这个安静的去处是学校图书馆顶层阅览室",
                        "说明自己常在备考冲刺阶段独自前往",
                        "描述靠窗采光充足且周围氛围沉静的环境细节",
                        "举例自己如何在此整理笔记并拆解长难句",
                        "对比嘈杂咖啡馆说明这里不易打断思路",
                        "总结这段安静时光如何缓解压力并提升效率",
                    ],
                },
            },
        ]
        ok = run_cli_json(
            ["review-drills-sync", "--db", str(db_path), "--strict"],
            db_path=db_path,
            payload={"speaking_session_id": sid1, "review_drills": boundary_drills},
        )
        assert ok["total_count"] == 2 and ok["alignment_errors"] == []
        assert all(d["drill_kind"] == "spoken_retell" and d["review_status"] == "pending" for d in ok["drills"])

        def _base_retell(**overrides: Any) -> dict[str, Any]:
            drill: dict[str, Any] = {
                "speaking_turn_id": tid1,
                "sort_order": 0,
                "payload": {
                    "schema_version": 1,
                    "semantic_points_zh": ["直接表明自己偏好独自学习并解释原因"],
                },
            }
            if "payload_overrides" in overrides:
                drill["payload"].update(overrides.pop("payload_overrides"))
            drill.update(overrides)
            return {"speaking_session_id": sid1, "review_drills": [drill]}

        negative_cases: list[tuple[str, dict[str, Any], str]] = [
            ("schema_version_2", _base_retell(payload_overrides={"schema_version": 2}), "schema_version must be 1"),
            ("semantic_points_0", _base_retell(payload_overrides={"semantic_points_zh": []}), "1...6"),
            (
                "semantic_points_7",
                _base_retell(payload_overrides={"semantic_points_zh": [f"要点第{i}条" for i in range(1, 8)]}),
                "1...6",
            ),
            (
                "blank_cue_entry",
                _base_retell(payload_overrides={"semantic_points_zh": ["偏好独自学习", "   "]}),
                "must not be empty",
            ),
            (
                "missing_cjk_characters",
                _base_retell(payload_overrides={"semantic_points_zh": ["2024 — 2025!!!"]}),
                "at least one Chinese character",
            ),
            (
                "english_leak_multi_word_phrase",
                _base_retell(payload_overrides={"semantic_points_zh": ["说明我习惯 by myself 去复习"]}),
                "multi-word English phrase",
            ),
            (
                "english_leak_two_short_words_phrase",
                _base_retell(payload_overrides={"semantic_points_zh": ["谈谈 my job 的日常节奏"]}),
                "multi-word English phrase",
            ),
            (
                "english_leak_4plus_letter_word",
                _base_retell(payload_overrides={"semantic_points_zh": ["介绍位于 London 市中心的观景台"]}),
                "English word of 4+ letters",
            ),
            (
                "english_leak_ielts_word",
                _base_retell(payload_overrides={"semantic_points_zh": ["围绕 IELTS 口语展开细节"]}),
                "English word of 4+ letters",
            ),
            (
                "missing_speaking_turn_id",
                {
                    "speaking_session_id": sid1,
                    "review_drills": [{
                        "sort_order": 0,
                        "payload": {"schema_version": 1, "semantic_points_zh": ["直接表明自己更喜欢独自学习"]},
                    }],
                },
                "speaking_turn_id is required",
            ),
            (
                "foreign_speaking_turn_id",
                _base_retell(speaking_turn_id=tid2),
                "does not belong to target speaking_session",
            ),
            (
                "duplicate_speaking_turn_id",
                {
                    "speaking_session_id": sid1,
                    "review_drills": [
                        _valid_speaking_drill(turn_id=tid1, sort_order=0),
                        _valid_speaking_drill(turn_id=tid1, sort_order=1, semantic_points_zh=["补充另一个理由"]),
                    ],
                },
                "duplicate speaking_turn_id",
            ),
            (
                "question_item_id_on_speaking",
                _base_retell(question_item_id=1),
                "must not set question_item_id",
            ),
        ]

        for label, payload, expected_fragment in negative_cases:
            res = run_cli_raw(["review-drills-sync", "--db", str(db_path), "--strict"], db_path=db_path, payload=payload)
            assert res.returncode == 1, f"Case {label} unexpectedly succeeded: stdout={res.stdout}"
            err = json.loads(res.stderr)
            joined = " | ".join(err.get("alignment_errors", [])) + " | " + str(err.get("error", ""))
            assert expected_fragment in joined, f"Case {label} expected {expected_fragment!r} in {err}"

        legacy_kind_payload = {
            "speaking_session_id": sid1,
            "review_drills": [{
                "drill_kind": "spoken_short_answer",
                "speaking_turn_id": tid1,
                "sort_order": 0,
                "payload": {"schema_version": 1, "semantic_points_zh": ["说明偏好独自学习"]},
            }],
        }
        res_legacy = run_cli_raw(
            ["review-drills-sync", "--db", str(db_path), "--strict"], db_path=db_path, payload=legacy_kind_payload
        )
        assert res_legacy.returncode == 1, f"Legacy spoken_short_answer drill_kind unexpectedly succeeded: {res_legacy.stdout}"

        swift_probe = r"""
import Foundation
import IELTSData

@main
struct SpokenRetellValidationProbe {
    static func main() throws {
        let validCtx = ReviewDrillAlignmentContext(validSpeakingTurnIds: [10, 11], speakingTurnId: 10)
        let ok = SpokenRetellPayload(semanticPointsZh: ["点题说明位置", "展开个人体验"]).validateAlignment(context: validCtx)
        let missingTurn = SpokenRetellPayload(semanticPointsZh: ["纯中文要点"]).validateAlignment(context: .empty)
        let phraseLeak = SpokenRetellPayload(semanticPointsZh: ["提到 at home 的状态"]).validateAlignment(context: validCtx)
        let wordLeak = SpokenRetellPayload(semanticPointsZh: ["描述 cafe 环境"]).validateAlignment(context: validCtx)
        let noCJK = SpokenRetellPayload(semanticPointsZh: ["12345"]).validateAlignment(context: validCtx)
        let out: [String: Any] = [
            "ok_empty": ok.isEmpty,
            "missing_turn": missingTurn,
            "phrase_leak": phraseLeak,
            "word_leak": wordLeak,
            "no_cjk": noCJK,
        ]
        print(String(data: try JSONSerialization.data(withJSONObject: out), encoding: .utf8)!)
    }
}
"""
        probe_res = _run_swift_data_json(tmp_path, "spoken_retell_validation_probe", swift_probe)
        assert probe_res["ok_empty"] is True
        assert any("speaking_turn_id is required" in e for e in probe_res["missing_turn"])
        assert any("multi-word English phrase" in e for e in probe_res["phrase_leak"])
        assert any("4+ letters" in e for e in probe_res["word_leak"])
        assert any("Chinese character" in e for e in probe_res["no_cjk"])

@pytest.mark.requires_macos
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

        let passEval = ReviewVerificationEngine.evaluateCloze(
            payload,
            answers: [
                "  (CENTER!) ",
                "“Organization.”",
                "analyzed,",
                "well—known;",
            ]
        )

        let smartQuoteEval = ReviewVerificationEngine.evaluateCloze(
            payload,
            answersByBlankIndex: [
                1: "centre",
                2: "organisation",
                3: "analysed",
                4: "it’s   true.",
            ]
        )

        let flourPayload = ClozeDrillPayload(
            template: "Add {{1}} and {{2}}.",
            blanks: [
                ClozeBlank(index: 1, answer: "flour", acceptedAnswers: ["flour"]),
                ClozeBlank(index: 2, answer: "paediatric", acceptedAnswers: ["paediatric"]),
            ],
            stimulus: ClozeStimulus(kind: .transferPrompt)
        )
        let flourEval = ReviewVerificationEngine.evaluateCloze(flourPayload, answers: ["flor", "pediatric"])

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
        assert res["pass_spelling_flags"] == [True, True, True, False]

        assert res["smart_quote_passed"] is True
        assert res["smart_quote_matched_4"] == "it's true"
        assert res["smart_quote_via_spelling_4"] is False

        assert res["flour_b1_correct"] is False
        assert res["flour_b2_correct"] is True and res["flour_b2_via_spelling"] is True

        assert res["mismatch_passed"] is False
        assert res["mismatch_fail_reason"] == "mismatch"
        assert res["mismatch_b1_expected"] == "viable"
        assert res["mismatch_b1_dist"] == 1
        assert "matched" in res["mismatch_b1_diff_kinds"] and "missing" in res["mismatch_b1_diff_kinds"]
        assert "matched" in res["mismatch_b2_diff_kinds"] and "extra" in res["mismatch_b2_diff_kinds"]
        assert res["empty_fail_reason"] == "empty_input"
        assert res["mixed_fail_reason"] == "incomplete_and_mismatch"

    def test_spoken_retell_submission_orphan_protection_retest_inspect_submitted_and_atomic_grading(
        self, tmp_path: Path
    ) -> None:
        db_path = tmp_path / "spoken_retell_lifecycle.db"
        init_db(db_path)
        l_log_id, l_qitem_id = _seed_listening_log(db_path)
        sid, tid1, _ = _seed_speaking_session(
            db_path,
            status="graded",
            model_answer_text="Honestly, I prefer studying on my own because it keeps me completely focused.",
        )
        tid2 = _seed_speaking_turn(
            db_path,
            session_id=sid,
            part=2,
            turn_order=2,
            qkey="ielts--c18_sp_t1_p2__1",
            examiner_question="Describe a quiet place you like to visit.\n- Where it is\n- When you go there",
            user_transcript="I like going to the top floor of the library.",
            model_answer_text="One peaceful spot I regularly visit is the top floor of our university library.",
        )
        tid3 = _seed_speaking_turn(
            db_path,
            session_id=sid,
            part=3,
            turn_order=3,
            qkey="ielts--c18_sp_t1_p3__1",
            examiner_question="Why do people need quiet spaces in cities?",
            user_transcript="Cities are too noisy so quiet spaces help people relax.",
            model_answer_text="Modern cities are overstimulating, so quiet retreats are essential for mental recovery.",
        )

        l_sync = run_cli_json(
            ["review-drills-sync", "--db", str(db_path), "--strict"],
            db_path=db_path,
            payload={"log_id": l_log_id, "review_drills": [_valid_listening_drill(qitem_id=l_qitem_id)]},
        )
        cloze_drill_id = int(l_sync["drills"][0]["id"])

        s_drills_payload = [
            _valid_speaking_drill(turn_id=tid1, sort_order=0, semantic_points_zh=["表明自己偏好独自学习", "解释能减少分心更高效"]),
            _valid_speaking_drill(
                turn_id=tid2,
                sort_order=1,
                semantic_points_zh=["点出地点是学校图书馆顶层", "说明常在考前冲刺时前往", "总结安静氛围带来的专注感"],
            ),
            _valid_speaking_drill(turn_id=tid3, sort_order=2, semantic_points_zh=["指出城市喧嚣带来过度刺激", "强调安静空间有助于恢复精力"]),
        ]
        s_sync = run_cli_json(
            ["review-drills-sync", "--db", str(db_path), "--strict"],
            db_path=db_path,
            payload={"speaking_session_id": sid, "review_drills": s_drills_payload},
        )
        assert s_sync["total_count"] == 3 and s_sync["alignment_errors"] == []
        d1_id = int(s_sync["drills"][0]["id"])
        d2_id = int(s_sync["drills"][1]["id"])
        d3_id = int(s_sync["drills"][2]["id"])

        rec1_src = tmp_path / "retell_turn1.m4a"
        rec2_src = tmp_path / "retell_turn2.m4a"
        rec1_retest_src = tmp_path / "retell_turn1_retest.m4a"
        orphan_src = tmp_path / "orphan_unreferenced.m4a"
        rec1_src.write_bytes(b"FAKE-M4A-TURN1-PAYLOAD-0001")
        rec2_src.write_bytes(b"FAKE-M4A-TURN2-PAYLOAD-0002")
        rec1_retest_src.write_bytes(b"FAKE-M4A-TURN1-RETEST-0003")
        orphan_src.write_bytes(b"FAKE-M4A-ORPHAN-PAYLOAD-9999")

        submit_probe = f"""
import Foundation
import IELTSData

@main
struct SpokenSubmitProbe {{
    static func main() throws {{
        let dbPath = {json.dumps(str(db_path))}
        let db = try DatabaseManager(path: dbPath)
        let d1Id: Int64 = {d1_id}
        let d2Id: Int64 = {d2_id}
        let clozeId: Int64 = {cloze_drill_id}

        let rel1 = try db.attachmentStore.saveAttachment(
            fromFileURL: URL(fileURLWithPath: {json.dumps(str(rec1_src))}),
            kind: .audio,
            preferredExtension: "m4a"
        )
        let rel2 = try db.attachmentStore.saveAttachment(
            fromFileURL: URL(fileURLWithPath: {json.dumps(str(rec2_src))}),
            kind: .audio,
            preferredExtension: "m4a"
        )
        let orphanRel = try db.attachmentStore.saveAttachment(
            fromFileURL: URL(fileURLWithPath: {json.dumps(str(orphan_src))}),
            kind: .audio,
            preferredExtension: "m4a"
        )

        let sub1 = try db.submitSpokenReviewDrillRecording(drillID: d1Id, audioLocalPath: rel1, audioDurationSec: 18.4)
        let sub2 = try db.submitSpokenReviewDrillRecording(drillID: d2Id, audioLocalPath: rel2, audioDurationSec: 46.2)

        let prunedCount = try db.pruneOrphanAttachments(minimumAgeSeconds: 0)
        let rel1Exists = db.attachmentStore.existingFileURL(forRelativePath: rel1) != nil
        let rel2Exists = db.attachmentStore.existingFileURL(forRelativePath: rel2) != nil
        let orphanExists = db.attachmentStore.existingFileURL(forRelativePath: orphanRel) != nil

        var emptyPathRejected = false
        do {{ _ = try db.submitSpokenReviewDrillRecording(drillID: d1Id, audioLocalPath: "   ") }}
        catch DatabaseError.invalidData {{ emptyPathRejected = true }}

        var clozeRejected = false
        do {{ _ = try db.submitSpokenReviewDrillRecording(drillID: clozeId, audioLocalPath: rel1) }}
        catch DatabaseError.invalidData {{ clozeRejected = true }}

        let roDB = try DatabaseManager(path: dbPath, readOnly: true)
        var roSubmitRejected = false
        do {{ _ = try roDB.submitSpokenReviewDrillRecording(drillID: d1Id, audioLocalPath: rel1) }}
        catch DatabaseError.readOnlyDatabase {{ roSubmitRejected = true }}

        var roGradeRejected = false
        do {{
            _ = try roDB.gradeReviewDrills(grades: [
                ReviewDrillGradeInput(drillId: d1Id, passed: true, userTranscript: "hi", agyFeedback: "ok")
            ])
        }} catch DatabaseError.readOnlyDatabase {{ roGradeRejected = true }}

        let prog = try db.fetchReviewDrillProgressMap(forSkill: .speaking)[{sid}]!
        let out: [String: Any] = [
            "rel1": rel1,
            "rel2": rel2,
            "sub1_status": sub1.reviewStatus.rawValue,
            "sub1_is_passed": sub1.isPassed,
            "sub1_duration": sub1.userAudioDurationSec ?? -1,
            "sub2_status": sub2.reviewStatus.rawValue,
            "pruned_count": prunedCount,
            "rel1_exists": rel1Exists,
            "rel2_exists": rel2Exists,
            "orphan_exists": orphanExists,
            "empty_path_rejected": emptyPathRejected,
            "cloze_rejected": clozeRejected,
            "ro_submit_rejected": roSubmitRejected,
            "ro_grade_rejected": roGradeRejected,
            "prog_total": prog.totalCount,
            "prog_passed": prog.passedCount,
            "prog_submitted": prog.submittedCount,
            "prog_awaiting_agy": prog.isAwaitingAgyReview,
        ]
        print(String(data: try JSONSerialization.data(withJSONObject: out), encoding: .utf8)!)
    }}
}}
"""
        sub_res = _run_swift_data_json(tmp_path, "spoken_submit_probe", submit_probe)
        assert sub_res["sub1_status"] == "submitted" and sub_res["sub1_is_passed"] is False
        assert sub_res["sub1_duration"] == pytest.approx(18.4, abs=1e-3)
        assert sub_res["sub2_status"] == "submitted"
        assert sub_res["pruned_count"] == 1
        assert sub_res["rel1_exists"] is True and sub_res["rel2_exists"] is True
        assert sub_res["orphan_exists"] is False
        assert sub_res["empty_path_rejected"] is True and sub_res["cloze_rejected"] is True
        assert sub_res["ro_submit_rejected"] is True and sub_res["ro_grade_rejected"] is True
        assert sub_res["prog_total"] == 3 and sub_res["prog_passed"] == 0 and sub_res["prog_submitted"] == 2
        assert sub_res["prog_awaiting_agy"] is False

        insp_sub = run_cli_json(
            ["review-drills-inspect", "--db", str(db_path), "--skill", "speaking", "--submitted"],
            db_path=db_path,
        )
        assert insp_sub["submitted_only"] is True
        assert insp_sub["submitted_count"] == 2 and "total_submitted_drill_count" not in insp_sub
        assert len(insp_sub["items"]) == 1
        sess_item = insp_sub["items"][0]
        assert sess_item["total_count"] == 3 and sess_item["submitted_count"] == 2 and sess_item["is_awaiting_agy_review"] is False
        assert [d["id"] for d in sess_item["drills"]] == [d1_id, d2_id]
        ctx1 = sess_item["drills"][0]["speaking_turn_context"]
        assert ctx1["speaking_turn_part"] == 1
        assert ctx1["examiner_question"] == "Do you prefer studying alone or in a group?"
        assert "prefer studying on my own" in ctx1["model_answer_text"]
        assert "I very like study alone" in ctx1["original_user_transcript"]
        assert ctx1["user_audio_exists"] is True and Path(ctx1["user_audio_abs_path"]).is_file()
        ctx2 = sess_item["drills"][1]["speaking_turn_context"]
        assert ctx2["speaking_turn_part"] == 2 and "Describe a quiet place" in ctx2["examiner_question"]
        assert ctx2["user_audio_exists"] is True

        abs_audio_2 = Path(ctx2["user_audio_abs_path"])
        backup_audio_2 = abs_audio_2.read_bytes()
        abs_audio_2.unlink()
        try:
            insp_missing = run_cli_json(
                ["review-drills-inspect", "--db", str(db_path), "--speaking-id", str(sid), "--submitted"],
                db_path=db_path,
            )
            assert insp_missing["items"][0]["drills"][1]["speaking_turn_context"]["user_audio_exists"] is False
        finally:
            abs_audio_2.write_bytes(backup_audio_2)

        rollback_batches = [
            [
                {"drill_id": d1_id, "passed": True, "user_transcript": "I prefer studying solo.", "agy_feedback": "Good!"},
                {"drill_id": d3_id, "passed": True, "user_transcript": "Cities are noisy.", "agy_feedback": "Good!"},
            ],
            [
                {"drill_id": d1_id, "passed": True, "user_transcript": "I prefer studying solo.", "agy_feedback": "Good!"},
                {"drill_id": 999999, "passed": True, "user_transcript": "Missing.", "agy_feedback": "Missing."},
            ],
            [
                {"drill_id": d1_id, "passed": True, "user_transcript": "I prefer studying solo.", "agy_feedback": "Good!"},
                {"drill_id": cloze_drill_id, "passed": True, "user_transcript": "Cloze.", "agy_feedback": "Cloze."},
            ],
            [
                {"drill_id": d1_id, "passed": True, "user_transcript": "First.", "agy_feedback": "Good!"},
                {"drill_id": d1_id, "passed": False, "user_transcript": "Second.", "agy_feedback": "Retry!"},
            ],
            [
                {"drill_id": d1_id, "passed": True, "user_transcript": "Valid.", "agy_feedback": "Good!"},
                {"drill_id": d2_id, "passed": False, "user_transcript": "   ", "agy_feedback": "Need more detail."},
            ],
            [
                {"drill_id": d1_id, "passed": True, "user_transcript": "Valid.", "agy_feedback": "Good!"},
                {"drill_id": d2_id, "passed": False, "user_transcript": "I go to library.", "agy_feedback": ""},
            ],
        ]
        for idx, bad_batch in enumerate(rollback_batches):
            res_bad = run_cli_raw(
                ["review-drills-grade", "--db", str(db_path)],
                db_path=db_path,
                payload={"grades": bad_batch},
            )
            assert res_bad.returncode == 1, f"Rollback case #{idx} unexpectedly succeeded: {res_bad.stdout}"
            assert "error" in json.loads(res_bad.stderr)
            with open_conn(db_path) as conn:
                d1_state = conn.execute(
                    "SELECT review_status, user_transcript, agy_feedback FROM review_drills WHERE id = ?;",
                    (d1_id,),
                ).fetchone()
                assert d1_state == ("submitted", "", ""), f"Rollback case #{idx} leaked partial write: {d1_state}"

        grade_file = tmp_path / "grades_batch.json"
        grade_file.write_text(
            json.dumps(
                {
                    "grades": [
                        {
                            "drill_id": d1_id,
                            "passed": True,
                            "user_transcript": "Personally I prefer studying on my own because I avoid distractions and work faster.",
                            "agy_feedback": "语义完整自然，成功避开旧错 very like，流利度达标。",
                        },
                        {
                            "drill_id": d2_id,
                            "passed": False,
                            "user_transcript": "I like the university library because it is quiet.",
                            "agy_feedback": "漏掉了常在考前冲刺阶段前往与氛围细节，请补充完整后再录一次。",
                        },
                    ]
                },
                ensure_ascii=False,
            ),
            encoding="utf-8",
        )
        grade_res = run_cli_json(
            ["review-drills-grade", "--db", str(db_path), "--input-file", str(grade_file)],
            db_path=db_path,
        )
        assert grade_res["graded_count"] == 2
        assert grade_res["passed_count"] == 1
        assert grade_res["retry_count"] == 1
        assert grade_res["drills"][0]["review_status"] == "passed"
        assert grade_res["drills"][0]["is_passed"] is True
        assert "passed_at" not in grade_res["drills"][0]
        assert grade_res["drills"][1]["review_status"] == "retry"
        assert grade_res["drills"][1]["is_passed"] is False
        assert "漏掉了" in grade_res["drills"][1]["agy_feedback"]
        assert grade_res["session_progress"][0]["passed_count"] == 1
        assert grade_res["session_progress"][0]["submitted_count"] == 0

        grade_evs = run_cli_json(
            ["obs-events", "--db", str(db_path), "--event-type", "drill_grade"],
            db_path=db_path,
        )
        assert grade_evs["count"] == 1
        g_meta = json.loads(grade_evs["events"][0]["meta_json"])
        assert g_meta["graded_count"] == 2 and g_meta["passed_count"] == 1 and g_meta["retry_count"] == 1
        assert g_meta["drill_ids"] == [d1_id, d2_id] and g_meta["session_ids"] == [sid]
        assert g_meta["source"] == "review-drills-grade"

        resync = run_cli_json(
            ["review-drills-sync", "--db", str(db_path), "--strict"],
            db_path=db_path,
            payload={"speaking_session_id": sid, "review_drills": s_drills_payload},
        )
        assert resync["preserved_passed_count"] == 1
        assert resync["inserted_count"] == 0 and resync["deleted_count"] == 0
        assert resync["drills"][0]["id"] == d1_id and resync["drills"][0]["review_status"] == "passed"
        assert resync["drills"][0]["user_audio_local_path"] == sub_res["rel1"]
        assert resync["drills"][1]["id"] == d2_id and resync["drills"][1]["review_status"] == "retry"
        assert "漏掉了" in resync["drills"][1]["agy_feedback"]

        retest_probe = f"""
import Foundation
import IELTSData

@main
struct SpokenRetestProbe {{
    static func main() throws {{
        let db = try DatabaseManager(path: {json.dumps(str(db_path))})
        let d1Id: Int64 = {d1_id}
        let d2Id: Int64 = {d2_id}
        let d3Id: Int64 = {d3_id}

        let retestRel = try db.attachmentStore.saveAttachment(
            fromFileURL: URL(fileURLWithPath: {json.dumps(str(rec1_retest_src))}),
            kind: .audio,
            preferredExtension: "m4a"
        )
        let afterResubmit = try db.submitSpokenReviewDrillRecording(drillID: d1Id, audioLocalPath: retestRel, audioDurationSec: 21.0)
        _ = try db.submitSpokenReviewDrillRecording(drillID: d2Id, audioLocalPath: {json.dumps(sub_res["rel2"])}, audioDurationSec: 39.0)
        _ = try db.submitSpokenReviewDrillRecording(drillID: d3Id, audioLocalPath: retestRel, audioDurationSec: 17.5)
        let awaitingProg = try db.fetchReviewDrillProgressMap(forSkill: .speaking)[{sid}]!

        let retestGrade = try db.gradeReviewDrills(grades: [
            ReviewDrillGradeInput(
                drillId: d1Id,
                passed: false,
                userTranscript: "I study alone.",
                agyFeedback: "重测版本过于简短，请补充细节后重新提交。"
            )
        ])
        let d1AfterFail = retestGrade.drills[0]

        let out: [String: Any] = [
            "resubmit_status": afterResubmit.reviewStatus.rawValue,
            "resubmit_is_passed": afterResubmit.isPassed,
            "awaiting_total": awaitingProg.totalCount,
            "awaiting_passed": awaitingProg.passedCount,
            "awaiting_submitted": awaitingProg.submittedCount,
            "awaiting_flag": awaitingProg.isAwaitingAgyReview,
            "retest_fail_status": d1AfterFail.reviewStatus.rawValue,
            "retest_fail_is_passed": d1AfterFail.isPassed,
        ]
        print(String(data: try JSONSerialization.data(withJSONObject: out), encoding: .utf8)!)
    }}
}}
"""
        rt = _run_swift_data_json(tmp_path, "spoken_retest_probe", retest_probe)
        assert rt["resubmit_status"] == "submitted"
        assert rt["resubmit_is_passed"] is False
        assert rt["awaiting_total"] == 3 and rt["awaiting_passed"] == 0 and rt["awaiting_submitted"] == 3
        assert rt["awaiting_flag"] is True
        assert rt["retest_fail_status"] == "retry"
        assert rt["retest_fail_is_passed"] is False

@pytest.mark.requires_macos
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
        input_file.write_text(json.dumps({"log_id": log_id, "review_drills": [d0, d1]}, ensure_ascii=False), encoding="utf-8")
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
            "d1_status": afterFailD1.reviewStatus.rawValue,
            "d1_passed": afterFailD1.isPassed,
            "d0_status_after_pass": afterPassD0.reviewStatus.rawValue,
            "d0_passed_after_pass": afterPassD0.isPassed,
            "d0_still_passed_after_retest_fail": afterRetestFailD0.isPassed,
            "d0_status_after_retest_fail": afterRetestFailD0.reviewStatus.rawValue,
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
        assert attempt_res["d1_status"] == "retry" and attempt_res["d1_passed"] is False
        assert attempt_res["d0_status_after_pass"] == "passed" and attempt_res["d0_passed_after_pass"] is True
        assert attempt_res["d0_still_passed_after_retest_fail"] is True and attempt_res["d0_status_after_retest_fail"] == "passed"
        assert attempt_res["prog_total"] == 2 and attempt_res["prog_passed"] == 1 and attempt_res["prog_pending"] == 1
        assert attempt_res["prog_is_record_passed"] is False
        assert attempt_res["ro_blocked_attempt"] is True and attempt_res["ro_blocked_sync"] is True

        bad_sync = run_cli_raw(
            ["review-drills-sync", "--db", str(db_path), "--strict"],
            db_path=db_path,
            payload={
                "log_id": log_id,
                "review_drills": [{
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
            rows = conn.execute("SELECT id, review_status FROM review_drills ORDER BY sort_order;").fetchall()
            assert rows == [(drill0_id, "passed"), (drill1_id, "retry")]

        d0_meta_updated = json.loads(json.dumps(d0))
        d0_meta_updated["focus_label"] = "已下线字段应被静默忽略"
        d0_meta_updated["explanation"] = "更新后的解析不影响已通关状态。"
        sync2 = run_cli_json(
            ["review-drills-sync", "--db", str(db_path), "--strict"],
            db_path=db_path,
            payload={"log_id": log_id, "review_drills": [d0_meta_updated, d1]},
        )
        assert sync2["preserved_passed_count"] == 1
        assert sync2["updated_count"] == 1
        assert sync2["inserted_count"] == 0 and sync2["deleted_count"] == 0
        assert sync2["drills"][0]["id"] == drill0_id
        assert sync2["drills"][0]["is_passed"] is True
        assert sync2["drills"][0]["review_status"] == "passed"
        assert all("focus_label" not in drill for drill in sync2["drills"])

        d1_changed = json.loads(json.dumps(d1))
        d1_changed["payload"]["blanks"][0]["answer"] = "sixteen"
        d1_changed["payload"]["blanks"][0]["accepted_answers"] = ["sixteen", "16"]
        sync_partial_change = run_cli_json(
            ["review-drills-sync", "--db", str(db_path), "--strict"],
            db_path=db_path,
            payload={"log_id": log_id, "review_drills": [d0_meta_updated, d1_changed]},
        )
        assert sync_partial_change["preserved_passed_count"] == 1
        assert sync_partial_change["inserted_count"] == 1 and sync_partial_change["deleted_count"] == 1
        assert sync_partial_change["drills"][0]["id"] == drill0_id and sync_partial_change["drills"][0]["is_passed"] is True
        assert sync_partial_change["drills"][1]["id"] != drill1_id and sync_partial_change["drills"][1]["is_passed"] is False

        sync_reset = run_cli_json(
            ["review-drills-sync", "--db", str(db_path), "--strict", "--reset-progress"],
            db_path=db_path,
            payload={"log_id": log_id, "review_drills": [d0_meta_updated, d1]},
        )
        assert sync_reset["reset_progress"] is True
        assert sync_reset["preserved_passed_count"] == 0
        assert sync_reset["progress"]["passed_count"] == 0
        assert all(d["review_status"] == "pending" and d["is_passed"] is False for d in sync_reset["drills"])

    def test_writing_review_update_atomic_drills_sync_strip_and_rollback(self, tmp_path: Path) -> None:
        db_path = tmp_path / "writing_atomic.db"
        init_db(db_path)
        sub_id = _seed_writing_submission(db_path, review_json='{"sentinel":"original"}')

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
        model_wav = write_test_wav(tmp_path / "model_ans.wav", 0.5, seed=7)

        base_update = {
            "status": "graded",
            "fc_score": 7,
            "lr_score": 6,
            "gra_score": 7,
            "p_score": 6,
            "turns": [{
                "source_question_key": qkey,
                "user_transcript": "I very like study alone because I can focus better.",
                "model_answer_text": "Honestly, I prefer working solo because it keeps me completely focused.",
                "model_answer_audio_source_file": str(model_wav),
            }],
        }

        bad_update = {
            **base_update,
            "review_drills": [{
                "speaking_turn_id": tid,
                "sort_order": 0,
                "payload": {
                    "schema_version": 1,
                    "semantic_points_zh": ["表明偏好 working solo 保持专注"],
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
        assert any("pure-Chinese rule" in e for e in err_bad["alignment_errors"])
        attachments_dir = db_path.parent / "attachments"
        ingested_after_fail = list(attachments_dir.rglob("*.wav")) if attachments_dir.exists() else []
        assert ingested_after_fail == [], f"Orphan audio leaked after rollback: {ingested_after_fail}"
        with open_conn(db_path) as conn:
            assert conn.execute("SELECT status, band_overall FROM speaking_sessions WHERE id = ?;", (sid,)).fetchone() == (
                "recorded", None
            )
            assert conn.execute("SELECT COUNT(*) FROM review_drills;").fetchone()[0] == 0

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

        l_log_id, l_qitem_id = _seed_listening_log(db_path)
        r_log_id, _ = _seed_reading_log(db_path)
        w_sub_id = _seed_writing_submission(db_path)
        s_sess_id, s_turn_id, _ = _seed_speaking_session(db_path, status="graded")

        l_sync = run_cli_json(
            ["review-drills-sync", "--db", str(db_path), "--strict"],
            db_path=db_path,
            payload={"log_id": l_log_id, "review_drills": [_valid_listening_drill(qitem_id=l_qitem_id)]},
        )
        l_drill_id = l_sync["drills"][0]["id"]
        with open_conn(db_path) as conn:
            conn.execute(
                "UPDATE review_drills SET review_status = 'passed' WHERE id = ?;",
                (l_drill_id,),
            )
            conn.commit()

        run_cli_json(
            ["review-drills-sync", "--db", str(db_path), "--strict"],
            db_path=db_path,
            payload={"writing_submission_id": w_sub_id, "review_drills": [_valid_writing_drill()]},
        )
        s_sync = run_cli_json(
            ["review-drills-sync", "--db", str(db_path)],
            db_path=db_path,
            payload={
                "speaking_session_id": s_sess_id,
                "review_drills": [{
                    "speaking_turn_id": s_turn_id,
                    "sort_order": 0,
                    "payload": {
                        "schema_version": 1,
                        "semantic_points_zh": ["说明偏好 working solo 专注学习"],
                    },
                }],
            },
        )
        s_drill_id = int(s_sync["drills"][0]["id"])
        submitted_audio = db_path.parent / "attachments" / "audio" / "ro_submitted_retell.m4a"
        submitted_audio.parent.mkdir(parents=True, exist_ok=True)
        submitted_audio.write_bytes(b"FAKE-M4A-READONLY-WAL")
        with open_conn(db_path) as conn:
            conn.execute(
                "UPDATE review_drills SET review_status = 'submitted', "
                "user_audio_local_path = 'attachments/audio/ro_submitted_retell.m4a', "
                "user_audio_duration_sec = 12.5 WHERE id = ?;",
                (s_drill_id,),
            )
            conn.commit()

        full = run_cli_json(["review-drills-inspect", "--db", str(db_path)], db_path=db_path)
        assert full["scanned_record_count"] == 4
        assert full["total_records_with_drills"] == 3
        assert full["passed_record_count"] == 1
        assert full["pending_record_count"] == 2
        assert full["missing_drills_record_count"] == 1
        assert full["alignment_error_count"] >= 1
        assert [m["record_id"] for m in full["missing_drills_records"]] == [r_log_id]

        pending = run_cli_json(["review-drills-inspect", "--db", str(db_path), "--pending"], db_path=db_path)
        assert pending["pending_only"] is True
        pending_keys = {(it["target_type"], it["record_id"]) for it in pending["items"]}
        assert ("practice_log", l_log_id) not in pending_keys
        assert ("practice_log", r_log_id) in pending_keys
        assert ("writing_submission", w_sub_id) in pending_keys
        assert ("speaking_session", s_sess_id) in pending_keys

        single_l = run_cli_json(["review-drills-inspect", "--db", str(db_path), "--log-id", str(l_log_id)], db_path=db_path)
        assert single_l["is_record_passed"] is True and single_l["total_count"] == 1 and single_l["passed_count"] == 1

        wal_path = Path(str(db_path) + "-wal")
        shm_path = Path(str(db_path) + "-shm")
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
            entries_before = sorted(p.name for p in ro_dir.iterdir())

            db_path.chmod(0o444)
            wal_path.chmod(0o444)
            shm_path.chmod(0o444)
            ro_dir.chmod(0o555)
            try:
                ro_active = run_cli_json(["review-drills-inspect", "--db", str(db_path), "--pending"], db_path=db_path)
                assert ro_active["scanned_record_count"] == 4
                assert ro_active["missing_drills_record_count"] == 1
                ro_writing = run_cli_json(
                    ["review-drills-inspect", "--db", str(db_path), "--writing-id", str(w_sub_id)], db_path=db_path
                )
                assert ro_writing["total_count"] == 1 and ro_writing["pending_count"] == 1
                ro_submitted = run_cli_json(
                    ["review-drills-inspect", "--db", str(db_path), "--skill", "speaking", "--submitted"],
                    db_path=db_path,
                )
                assert ro_submitted["submitted_only"] is True and ro_submitted["submitted_count"] == 1
                assert len(ro_submitted["items"]) == 1 and ro_submitted["items"][0]["is_awaiting_agy_review"] is True
                ro_ctx = ro_submitted["items"][0]["drills"][0]["speaking_turn_context"]
                assert ro_ctx["user_audio_exists"] is True and ro_ctx["speaking_turn_part"] == 1
                assert sorted(p.name for p in ro_dir.iterdir()) == entries_before
                assert hashlib.sha256(db_path.read_bytes()).hexdigest() == db_sha_before
                assert hashlib.sha256(wal_path.read_bytes()).hexdigest() == wal_sha_before
            finally:
                ro_dir.chmod(stat.S_IRWXU | stat.S_IRGRP | stat.S_IXGRP | stat.S_IROTH | stat.S_IXOTH)
                for p in (db_path, wal_path, shm_path):
                    if p.exists():
                        p.chmod(stat.S_IRUSR | stat.S_IWUSR | stat.S_IRGRP | stat.S_IROTH)
        finally:
            live_conn.close()

        with open_conn(db_path) as conn:
            conn.execute("PRAGMA wal_checkpoint(TRUNCATE);")
            conn.commit()
        for sidecar in (wal_path, shm_path):
            if sidecar.exists():
                sidecar.unlink()
        sealed_sha = hashlib.sha256(db_path.read_bytes()).hexdigest()
        sealed_entries = sorted(p.name for p in ro_dir.iterdir())
        db_path.chmod(0o444)
        ro_dir.chmod(0o555)
        try:
            ro_sealed = run_cli_json(["review-drills-inspect", "--db", str(db_path), "--skill", "writing"], db_path=db_path)
            assert ro_sealed["total_count"] == 1 and ro_sealed["pending_count"] == 1
            assert sorted(p.name for p in ro_dir.iterdir()) == sealed_entries
            assert hashlib.sha256(db_path.read_bytes()).hexdigest() == sealed_sha
        finally:
            ro_dir.chmod(stat.S_IRWXU | stat.S_IRGRP | stat.S_IXGRP | stat.S_IROTH | stat.S_IXOTH)
            db_path.chmod(stat.S_IRUSR | stat.S_IWUSR | stat.S_IRGRP | stat.S_IROTH)

        missing_db = tmp_path / "missing_inspect_target.db"
        res_missing = run_cli_raw(["review-drills-inspect", "--db", str(missing_db)], db_path=missing_db)
        assert res_missing.returncode != 0
        assert not missing_db.exists()
        assert not Path(str(missing_db) + "-wal").exists()
        assert not Path(str(missing_db) + "-shm").exists()

    def test_inspect_review_drills_lazy_projection_edge_cases_and_enrichment(self, tmp_path: Path) -> None:
        db_path = tmp_path / "inspect_lazy_edges.db"
        init_db(db_path)

        w_ws_empty = _seed_writing_submission(db_path, review_json=" \n\t {} \r ", status="submitted")
        w_rev_only = _seed_writing_submission(
            db_path, review_json=json.dumps(_build_valid_writing_review(), ensure_ascii=False), status="submitted"
        )
        w_with_drill = _seed_writing_submission(
            db_path, review_json=json.dumps(_build_valid_writing_review(), ensure_ascii=False), status="graded"
        )
        s_ws_empty, s_ws_turn, _ = _seed_speaking_session(db_path, status="recorded")
        s_analyzed_only, s_analyzed_turn, _ = _seed_speaking_session(db_path, status="recorded")
        s_with_drills, s_drill_turn1, _ = _seed_speaking_session(
            db_path,
            status="graded",
            model_answer_text="I generally prefer studying on my own so I can stay focused.",
        )
        s_drill_turn2 = _seed_speaking_turn(db_path, session_id=s_with_drills)

        with open_conn(db_path) as conn:
            conn.execute("UPDATE speaking_sessions SET review_json = ' \n\t {} \r ' WHERE id = ?;", (s_ws_empty,))
            conn.execute("UPDATE speaking_turns SET analysis_json = '   {}   ' WHERE id = ?;", (s_ws_turn,))
            conn.execute("UPDATE speaking_sessions SET review_json = '{}' WHERE id = ?;", (s_analyzed_only,))
            conn.execute(
                "UPDATE speaking_turns SET analysis_json = '{\"fluency\":\"steady\"}' WHERE id = ?;",
                (s_analyzed_turn,),
            )
            conn.commit()

        # Empty-drill database: both submittedOnly=False and submittedOnly=True must succeed cleanly
        empty_all = run_cli_json(["review-drills-inspect", "--db", str(db_path)], db_path=db_path)
        assert empty_all["scanned_record_count"] == 6
        assert empty_all["total_records_with_drills"] == 0
        by_key = {(it["target_type"], it["record_id"]): it for it in empty_all["items"]}
        assert by_key[("writing_submission", w_ws_empty)]["is_graded"] is False
        assert by_key[("writing_submission", w_ws_empty)]["is_missing_drills"] is False
        assert by_key[("writing_submission", w_rev_only)]["is_graded"] is True
        assert by_key[("writing_submission", w_rev_only)]["is_missing_drills"] is True
        assert by_key[("speaking_session", s_ws_empty)]["is_graded"] is False
        assert by_key[("speaking_session", s_ws_empty)]["is_missing_drills"] is False
        assert by_key[("speaking_session", s_analyzed_only)]["is_graded"] is True
        assert by_key[("speaking_session", s_analyzed_only)]["is_missing_drills"] is True

        empty_sub = run_cli_json(["review-drills-inspect", "--db", str(db_path), "--submitted"], db_path=db_path)
        assert empty_sub["submitted_only"] is True
        assert empty_sub["scanned_record_count"] == 6
        assert empty_sub["items"] == []

        # Sync drills on writing + speaking
        run_cli_json(
            ["review-drills-sync", "--db", str(db_path), "--strict"],
            db_path=db_path,
            payload={"writing_submission_id": w_with_drill, "review_drills": [_valid_writing_drill()]},
        )
        sp_sync = run_cli_json(
            ["review-drills-sync", "--db", str(db_path), "--strict"],
            db_path=db_path,
            payload={
                "speaking_session_id": s_with_drills,
                "review_drills": [
                    {
                        "speaking_turn_id": s_drill_turn1,
                        "sort_order": 0,
                        "payload": {"schema_version": 1, "semantic_points_zh": ["说明偏好独自学习"]},
                    },
                    {
                        "speaking_turn_id": s_drill_turn2,
                        "sort_order": 1,
                        "payload": {"schema_version": 1, "semantic_points_zh": ["描述安静的图书馆空间"]},
                    },
                ],
            },
        )
        sp_drill1_id = int(sp_sync["drills"][0]["id"])

        # submittedOnly=True when drills exist but none are submitted
        no_sub_yet = run_cli_json(
            ["review-drills-inspect", "--db", str(db_path), "--skill", "speaking", "--submitted"], db_path=db_path
        )
        assert no_sub_yet["total_records_with_drills"] == 1
        assert no_sub_yet["submitted_count"] == 0
        assert no_sub_yet["items"] == []

        # Submit one speaking drill and verify enrichment on --submitted vs omission without --submitted
        audio_rel = "attachments/audio/lazy_submitted_turn1.m4a"
        audio_abs = db_path.parent / audio_rel
        audio_abs.parent.mkdir(parents=True, exist_ok=True)
        audio_abs.write_bytes(b"FAKE-M4A-LAZY-ENRICH")
        with open_conn(db_path) as conn:
            conn.execute(
                "UPDATE review_drills SET review_status = 'submitted', user_audio_local_path = ?, "
                "user_audio_duration_sec = 11.2 WHERE id = ?;",
                (audio_rel, sp_drill1_id),
            )
            conn.commit()

        all_after = run_cli_json(["review-drills-inspect", "--db", str(db_path)], db_path=db_path)
        assert all_after["total_records_with_drills"] == 2
        assert all_after["alignment_error_count"] == 0
        after_by_key = {(it["target_type"], it["record_id"]): it for it in all_after["items"]}
        assert after_by_key[("writing_submission", w_with_drill)]["drills"] == []
        assert after_by_key[("speaking_session", s_with_drills)]["drills"] == []
        assert after_by_key[("speaking_session", s_with_drills)]["submitted_count"] == 1

        sub_after = run_cli_json(
            ["review-drills-inspect", "--db", str(db_path), "--skill", "speaking", "--submitted"], db_path=db_path
        )
        assert sub_after["submitted_only"] is True
        assert sub_after["submitted_count"] == 1
        assert len(sub_after["items"]) == 1
        sp_item = sub_after["items"][0]
        assert sp_item["record_id"] == s_with_drills
        assert [d["id"] for d in sp_item["drills"]] == [sp_drill1_id]
        ctx = sp_item["drills"][0]["speaking_turn_context"]
        assert ctx["speaking_turn_part"] == 1
        assert ctx["examiner_question"] == "Do you prefer studying alone or in a group?"
        assert "prefer studying on my own" in ctx["model_answer_text"]
        assert "I very like study alone" in ctx["original_user_transcript"]
        assert ctx["user_audio_exists"] is True and Path(ctx["user_audio_abs_path"]).is_file()

class TestReviewVerificationObservabilitySpeechAndUI:
    @pytest.mark.requires_macos
    def test_drill_telemetry_obs_summary_omission_aggregation_events_and_perf_metrics(self, tmp_path: Path) -> None:
        db_path = tmp_path / "drill_obs.db"
        init_db(db_path)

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

        sub_id = _seed_writing_submission(db_path)
        run_cli_json(
            ["review-drills-sync", "--db", str(db_path), "--strict"],
            db_path=db_path,
            payload={"writing_submission_id": sub_id, "review_drills": [_valid_writing_drill()]},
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
                        "ts": "2026-12-10T02:01:30.000Z", "event_type": "drill_session",
                        "entity_type": "speaking_session", "entity_id": "8", "duration_ms": 42000,
                        "meta_json": json.dumps({"outcome": "submitted", "skill": "speaking", "all_passed": "0"}),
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
                        "meta_json": json.dumps({"skill": "speaking", "drill_kind": "spoken_retell", "outcome": "submitted"}),
                    },
                    {
                        "ts": "2026-12-10T02:00:40.500Z", "event_type": "drill_attempt",
                        "entity_type": "review_drill", "entity_id": "5",
                        "meta_json": json.dumps({"skill": "speaking", "drill_kind": "spoken_retell", "outcome": "awaiting_agy_review"}),
                    },
                    {
                        "ts": "2026-12-10T02:00:41.000Z", "event_type": "audio_recording",
                        "entity_type": "review_drill", "entity_id": "4", "duration_ms": 18200,
                        "meta_json": json.dumps({"outcome": "recorded", "stage": "recorded", "file_bytes": "144000"}),
                    },
                    {
                        "ts": "2026-12-10T02:00:42.000Z", "event_type": "audio_recording",
                        "entity_type": "review_drill", "entity_id": "4",
                        "meta_json": json.dumps({"outcome": "mic_denied", "stage": "mic_denied"}),
                    },
                    {
                        "ts": "2026-12-10T02:00:43.000Z", "event_type": "audio_recording",
                        "entity_type": "review_drill", "entity_id": "4", "duration_ms": 300,
                        "meta_json": json.dumps({"outcome": "too_short", "stage": "too_short"}),
                    },
                    {
                        "ts": "2026-12-10T02:00:44.000Z", "event_type": "audio_recording",
                        "entity_type": "review_drill", "entity_id": "4",
                        "meta_json": json.dumps({"outcome": "error", "stage": "error"}),
                    },
                    {
                        "ts": "2026-12-10T02:00:45.000Z", "event_type": "audio_recording",
                        "entity_type": "review_drill", "entity_id": "4",
                        "meta_json": json.dumps({"outcome": "cancelled", "stage": "cancelled"}),
                    },
                    {
                        "ts": "2026-12-10T02:05:00.000Z", "event_type": "drill_grade",
                        "entity_type": "speaking_sessions", "entity_id": "8", "duration_ms": 14,
                        "meta_json": json.dumps({"graded_count": 3, "passed_count": 2, "retry_count": 1, "source": "review-drills-grade"}),
                    },
                    {
                        "ts": "2026-12-10T02:06:00.000Z", "event_type": "drill_grade",
                        "entity_type": "speaking_sessions", "entity_id": "9", "duration_ms": 9,
                        "meta_json": json.dumps({"graded_count": 2, "passed_count": 1, "retry_count": 1, "source": "review-drills-grade"}),
                    },
                ],
                "perf_samples": [
                    {"ts": "2026-12-10T02:00:10.000Z", "sample_kind": "fluidity", "metric_name": "drill_eval_ms", "value": 0.42, "unit": "ms"},
                    {"ts": "2026-12-10T02:00:11.000Z", "sample_kind": "fluidity", "metric_name": "drill_eval_ms", "value": 0.88, "unit": "ms"},
                    {"ts": "2026-12-10T02:00:12.000Z", "sample_kind": "fluidity", "metric_name": "recording_start_ms", "value": 38.5, "unit": "ms"},
                    {"ts": "2026-12-10T02:00:13.000Z", "sample_kind": "fluidity", "metric_name": "recording_stop_ms", "value": 16.2, "unit": "ms"},
                ],
            },
        )

        summary = run_cli_json(["obs-summary", "--db", str(db_path)], db_path=db_path)
        rds = summary["review_drills_summary"]
        assert rds["session_total"] == 3
        assert rds["session_passed_count"] == 1
        assert rds["session_submitted_count"] == 1
        assert rds["session_abandoned_count"] == 1
        assert rds["session_by_outcome"] == {"started": 1, "passed": 1, "submitted": 1, "abandoned": 1}
        assert rds["attempt_total"] == 5
        assert rds["attempt_passed_count"] == 2
        assert rds["attempt_failed_count"] == 1
        assert rds["attempt_submitted_count"] == 2
        assert rds["attempt_pass_rate"] == pytest.approx(2.0 / 3.0, abs=1e-4)
        assert [s["skill"] for s in rds["attempt_by_skill"]] == ["listening", "reading", "writing", "speaking"]
        by_skill = {s["skill"]: s for s in rds["attempt_by_skill"]}
        assert by_skill["listening"] == {
            "skill": "listening", "attempt_count": 1, "passed_count": 1, "failed_count": 0, "submitted_count": 0, "pass_rate": 1.0,
        }
        assert by_skill["reading"] == {
            "skill": "reading", "attempt_count": 1, "passed_count": 0, "failed_count": 1, "submitted_count": 0, "pass_rate": 0.0,
        }
        assert by_skill["writing"] == {
            "skill": "writing", "attempt_count": 1, "passed_count": 1, "failed_count": 0, "submitted_count": 0, "pass_rate": 1.0,
        }
        assert by_skill["speaking"] == {
            "skill": "speaking", "attempt_count": 2, "passed_count": 0, "failed_count": 0, "submitted_count": 2, "pass_rate": 0.0,
        }
        assert rds["attempt_fail_reasons"] == {"mismatch": 1}
        assert rds["recording_total"] == 5
        assert rds["recording_success_count"] == 1
        assert rds["recording_mic_denied_count"] == 1
        assert rds["recording_too_short_count"] == 1
        assert rds["recording_failed_count"] == 1
        assert rds["recording_by_outcome"] == {
            "recorded": 1, "mic_denied": 1, "too_short": 1, "error": 1, "cancelled": 1,
        }
        assert rds["sync_count"] == 1
        assert rds["grade_batch_count"] == 2
        assert rds["grade_passed_count"] == 3
        assert rds["grade_retry_count"] == 2
        for removed_key in ("speech_total", "speech_success_count", "speech_permission_denied_count", "speech_no_speech_count", "speech_failed_count"):
            assert removed_key not in rds

        expected_counts = {
            "drill_session": 4,
            "drill_attempt": 5,
            "audio_recording": 5,
            "drill_sync": 1,
            "drill_grade": 2,
        }
        for ev_type, exp_count in expected_counts.items():
            ev_res = run_cli_json(
                ["obs-events", "--db", str(db_path), "--event-type", ev_type],
                db_path=db_path,
            )
            assert ev_res["count"] == exp_count
            assert all(e["event_type"] == ev_type for e in ev_res["events"])

        run_cli_json(
            ["obs-record-batch", "--db", str(db_path)],
            db_path=db_path,
            payload={
                "session_id": "sess-speaking-only",
                "ui_events": [
                    {
                        "ts": "2026-12-10T03:00:00.000Z", "event_type": "drill_attempt",
                        "entity_type": "review_drill", "entity_id": "99",
                        "meta_json": json.dumps({"skill": "speaking", "drill_kind": "spoken_retell", "outcome": "submitted"}),
                    },
                ],
            },
        )
        sp_summary = run_cli_json(
            ["obs-summary", "--db", str(db_path), "--session-id", "sess-speaking-only"],
            db_path=db_path,
        )["review_drills_summary"]
        assert sp_summary["attempt_total"] == 1
        assert sp_summary["attempt_passed_count"] == 0
        assert sp_summary["attempt_failed_count"] == 0
        assert sp_summary["attempt_submitted_count"] == 1
        assert sp_summary["attempt_pass_rate"] == pytest.approx(0.0)
        assert sp_summary["attempt_by_skill"] == [
            {"skill": "speaking", "attempt_count": 1, "passed_count": 0, "failed_count": 0, "submitted_count": 1, "pass_rate": 0.0}
        ]

        for metric, exp_n in (
            ("drill_eval_ms", 2),
            ("recording_start_ms", 1),
            ("recording_stop_ms", 1),
        ):
            perf_res = run_cli_json(
                ["obs-perf", "--db", str(db_path), "--kind", "fluidity", "--metric", metric],
                db_path=db_path,
            )
            assert perf_res["total_samples"] == exp_n
            fluidity = perf_res["by_category"]["fluidity"]
            assert len(fluidity) == 1 and fluidity[0]["metric_name"] == metric and fluidity[0]["count"] == exp_n

    @pytest.mark.requires_macos
    def test_local_audio_recorder_m4a_encoding_and_packaging_contracts(self, tmp_path: Path) -> None:
        assert not (VIEWS_DIR / "Shared" / "LocalOfflineSpeechRecognizer.swift").exists(), (
            "Legacy LocalOfflineSpeechRecognizer.swift must be deleted"
        )

        recorder_path = VIEWS_DIR / "Shared" / "LocalAudioRecorder.swift"
        assert recorder_path.is_file()
        raw = recorder_path.read_text(encoding="utf-8")
        code = strip_swift_comments_and_strings(raw)

        assert not re.search(r"\bimport\s+Speech\b", raw), "LocalAudioRecorder must NOT import Speech"
        assert "SFSpeech" not in raw, "LocalAudioRecorder must NOT reference SFSpeech APIs"
        assert "kAudioFormatMPEG4AAC" in code

        forbidden_timers = re.compile(
            r"\b(?:Timer\.scheduledTimer|Timer\.publish|DispatchSource\.makeTimerSource|CADisplayLink)\b"
        )
        assert not forbidden_timers.search(code), "LocalAudioRecorder must not use polling timers"

        assert "ObservabilityLifecycleBridge.shared.register(" in code
        assert "ObsLog.audioRecorder" in code
        assert "ObsSignposter.audioRecorder" in code
        assert "ObsSignposter.beginAudioRecorderInterval(" in code

        build_sh = (REPO_ROOT / "app" / "scripts" / "build_app.sh").read_text(encoding="utf-8")
        plist_match = re.search(r"cat > \"\$CONTENTS_DIR/Info\.plist\" <<EOF\n(.*?)\nEOF", build_sh, re.DOTALL)
        assert plist_match is not None, "Could not locate Info.plist heredoc in build_app.sh"
        plist_xml = re.sub(r"\$\{[A-Z_]+\}", "TEST_VAL", plist_match.group(1))
        parsed_plist = plistlib.loads(plist_xml.encode("utf-8"))
        mic_desc = parsed_plist.get("NSMicrophoneUsageDescription", "")
        assert isinstance(mic_desc, str) and len(mic_desc.strip()) > 0
        assert "NSSpeechRecognitionUsageDescription" not in parsed_plist, (
            "Info.plist must NOT declare NSSpeechRecognitionUsageDescription after removing offline ASR"
        )

        out_dir = tmp_path / "m4a_probe_outputs"
        out_dir.mkdir()
        swift_recorder_probe = f"""
import AVFoundation
import Foundation
import IELTSData
import IELTSViews

@main
struct LocalAudioRecorderProbe {{
    @MainActor
    static func main() throws {{
        let outDir = URL(fileURLWithPath: {json.dumps(str(out_dir))}, isDirectory: true)

        func makeSineBuffer(format: AVAudioFormat, frames: AVAudioFrameCount, amplitude: Float) -> AVAudioPCMBuffer {{
            let buf = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: frames)!
            buf.frameLength = frames
            let ch = Int(format.channelCount)
            let n = Int(frames)
            let omega = 2.0 * Double.pi * 440.0 / format.sampleRate
            if let fData = buf.floatChannelData {{
                if format.isInterleaved {{
                    let dst = fData[0]
                    for i in 0..<n {{
                        let s = Float(sin(omega * Double(i))) * amplitude
                        for c in 0..<ch {{ dst[i * ch + c] = s }}
                    }}
                }} else {{
                    for c in 0..<ch {{
                        let dst = fData[c]
                        for i in 0..<n {{ dst[i] = Float(sin(omega * Double(i))) * amplitude }}
                    }}
                }}
            }} else if let i16Data = buf.int16ChannelData {{
                let scale = Float(32767.0)
                if format.isInterleaved {{
                    let dst = i16Data[0]
                    for i in 0..<n {{
                        let s = Int16(max(-32767, min(32767, Int(Float(sin(omega * Double(i))) * amplitude * scale))))
                        for c in 0..<ch {{ dst[i * ch + c] = s }}
                    }}
                }} else {{
                    for c in 0..<ch {{
                        let dst = i16Data[c]
                        for i in 0..<n {{
                            dst[i] = Int16(max(-32767, min(32767, Int(Float(sin(omega * Double(i))) * amplitude * scale))))
                        }}
                    }}
                }}
            }}
            return buf
        }}

        let quadLayout = AVAudioChannelLayout(layoutTag: kAudioChannelLayoutTag_Quadraphonic)!
        let formats: [(String, AVAudioFormat)] = [
            ("48k_1ch_f32", AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 48_000, channels: 1, interleaved: false)!),
            ("44k1_2ch_i16_interleaved", AVAudioFormat(commonFormat: .pcmFormatInt16, sampleRate: 44_100, channels: 2, interleaved: true)!),
            ("96k_4ch_f32_multi", AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 96_000, interleaved: false, channelLayout: quadLayout)),
        ]

        var formatResults: [[String: Any]] = []
        for (label, fmt) in formats {{
            let fileURL = outDir.appendingPathComponent("\\(label).m4a")
            let writer = try LocalAudioFileWriter(outputURL: fileURL, inputFormat: fmt)
            let chunkFrames = AVAudioFrameCount(fmt.sampleRate * 0.25)
            for _ in 0..<4 {{
                let buf = makeSineBuffer(format: fmt, frames: chunkFrames, amplitude: 0.4)
                let res = writer.append(buf)
                precondition(res.newError == nil, "Write failed for \\(label): \\(String(describing: res.newError))")
            }}
            let summary = writer.close()
            let attrs = try FileManager.default.attributesOfItem(atPath: fileURL.path)
            let fileBytes = (attrs[.size] as? NSNumber)?.int64Value ?? 0
            let readFile = try AVAudioFile(forReading: fileURL)
            let readDuration = Double(readFile.length) / readFile.processingFormat.sampleRate
            formatResults.append([
                "label": label,
                "file_bytes": fileBytes,
                "written_duration": summary.audioDurationSec,
                "read_duration": readDuration,
                "out_rate": summary.encodedSampleRate,
                "out_channels": summary.encodedChannelCount,
                "error_nil": summary.writeErrorMessage == nil,
            ])
        }}

        let rmsFmt = formats[0].1
        let silentBuf = makeSineBuffer(format: rmsFmt, frames: 1024, amplitude: 0.0)
        let loudBuf = makeSineBuffer(format: rmsFmt, frames: 1024, amplitude: 0.5)
        let silentRMS = LocalAudioRecorder.normalizedRMSLevel(from: silentBuf)
        let loudRMS = LocalAudioRecorder.normalizedRMSLevel(from: loudBuf)

        let okEv = LocalAudioRecordingTelemetryEvent(
            runId: "rec-run-1",
            stage: .recorded,
            startMs: 32.4,
            stopMs: 14.8,
            audioDurationMs: 18500.0,
            fileBytes: 152320,
            sampleRate: 48000,
            channelCount: 1
        )
        let okMeta = okEv.toObservabilityMeta(extra: ["drill_id": "12"])
        let errEv = LocalAudioRecordingTelemetryEvent(
            runId: "rec-run-2",
            stage: .error,
            errorDomain: "LocalAudioRecorder",
            errorCode: -2,
            errorMessage: "Failed with Bearer secret_token_xyz123 and email test@example.com"
        )
        let errMeta = errEv.toObservabilityMeta()

        let recorder = LocalAudioRecorder(autoCancelOnLifecycleLoss: false)
        let disposable = outDir.appendingPathComponent("disposable.m4a")
        try Data("tmp".utf8).write(to: disposable)
        let existedBeforeDiscard = FileManager.default.fileExists(atPath: disposable.path)
        recorder.discardTempFile(disposable)
        let existsAfterDiscard = FileManager.default.fileExists(atPath: disposable.path)

        let out: [String: Any] = [
            "formats": formatResults,
            "silent_rms": silentRMS,
            "loud_rms": loudRMS,
            "ok_is_error": okEv.isError,
            "ok_duration_ms": okEv.durationMs ?? -1,
            "ok_meta_stage": okMeta["stage"] ?? "",
            "ok_meta_outcome": okMeta["outcome"] ?? "",
            "ok_meta_file_bytes": okMeta["file_bytes"] ?? "",
            "ok_meta_drill_id": okMeta["drill_id"] ?? "",
            "err_is_error": errEv.isError,
            "err_meta_message": errMeta["error_message"] ?? "",
            "existed_before_discard": existedBeforeDiscard,
            "exists_after_discard": existsAfterDiscard,
        ]
        print(String(data: try JSONSerialization.data(withJSONObject: out), encoding: .utf8)!)
    }}
}}
"""
        stdout = compile_and_run_swift(
            tmp_path,
            "local_audio_recorder_probe",
            swift_recorder_probe,
            modules=("IELTSViews", "IELTSWeb", "IELTSData"),
            frameworks=("WebKit", "AppKit", "AVFoundation", "CoreText", "SwiftUI"),
            parse_as_library=True,
            symlink_views_bundle=True,
            compile_timeout=60.0,
            run_timeout=30.0,
        )
        probe = json.loads(stdout)
        assert len(probe["formats"]) == 3
        for item in probe["formats"]:
            assert item["error_nil"] is True, item
            assert item["file_bytes"] > 1000, item
            assert item["written_duration"] == pytest.approx(1.0, abs=0.1), item
            assert item["read_duration"] == pytest.approx(1.0, abs=0.15), item
        assert probe["formats"][2]["out_rate"] == pytest.approx(48_000.0)
        assert probe["formats"][2]["out_channels"] == 1
        assert probe["silent_rms"] == pytest.approx(0.0)
        assert probe["loud_rms"] > 0.5
        assert probe["ok_is_error"] is False and probe["ok_duration_ms"] == 15
        assert probe["ok_meta_stage"] == "recorded" and probe["ok_meta_outcome"] == "recorded"
        assert probe["ok_meta_file_bytes"] == "152320" and probe["ok_meta_drill_id"] == "12"
        assert probe["err_is_error"] is True
        assert "secret_token_xyz123" not in probe["err_meta_message"]
        assert "test@example.com" not in probe["err_meta_message"]
        assert "REDACTED" in probe["err_meta_message"]
        assert probe["existed_before_discard"] is True and probe["exists_after_discard"] is False

    @pytest.mark.requires_macos
    def test_session_model_teardown_while_recording_emits_cancelled_telemetry(self, tmp_path: Path) -> None:
        db_path = tmp_path / "teardown_recording_obs.db"
        init_db(db_path)
        sid, tid, _ = _seed_speaking_session(db_path, status="graded")
        synced = run_cli_json(
            ["review-drills-sync", "--db", str(db_path), "--strict"],
            db_path=db_path,
            payload={"speaking_session_id": sid, "review_drills": [_valid_speaking_drill(turn_id=tid)]},
        )
        drill_id = int(synced["drills"][0]["id"])
        temp_rec = tmp_path / "in_progress_spoken.m4a"
        temp_rec.write_bytes(b"fake-m4a-in-progress")

        swift_probe = f"""
import Foundation
import IELTSData
import IELTSViews

@main
struct TeardownRecordingTelemetryProbe {{
    @MainActor
    static func main() throws {{
        let db = try DatabaseManager(path: {json.dumps(str(db_path))})
        let sessionId = "sess-teardown-recording"
        let recorder = ObservabilityRecorder(
            database: db,
            sessionId: sessionId,
            flushBatchSize: 100,
            flushIntervalSeconds: 60.0
        )
        let req = ReviewVerificationRequest(
            segment: .speaking,
            target: .speakingSession({sid}),
            recordTitle: "C18-T1-P1 Daily Routine",
            isRetest: false
        )
        let model = ReviewVerificationSessionModel(
            databaseManager: db,
            request: req,
            isActive: true,
            observabilityRecorder: recorder,
            onProgressChanged: {{}},
            onShowNotice: nil
        )
        model.attachAndStart()

        let deadline = Date(timeIntervalSinceNow: 5.0)
        while model.phase == .loading && Date() < deadline {{
            RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.02))
        }}
        precondition(model.phase == .active, "Expected .active phase, got \\(model.phase)")
        let audioRec = model.audioRecorder!
        let tempURL = URL(fileURLWithPath: {json.dumps(str(temp_rec))})
        audioRec.activateSimulatedRecordingForTesting(runId: "rec-teardown-run-1", tempFileURL: tempURL)
        let wasRecordingBeforeTeardown = audioRec.isRecording

        model.teardown(exitReason: "user_back")
        _ = recorder.flushSynchronouslyForTermination()

        let recEvents = try db.fetchObservabilityEvents(sessionID: sessionId, eventType: "audio_recording")
        let sessEvents = try db.fetchObservabilityEvents(sessionID: sessionId, eventType: "drill_session")
        let summary = try db.fetchObservabilitySummary(sessionID: sessionId)
        let rds = summary.review_drills_summary

        var firstMeta: [String: Any] = [:]
        if let raw = recEvents.first?.meta_json,
           let data = raw.data(using: .utf8),
           let obj = try JSONSerialization.jsonObject(with: data) as? [String: Any] {{
            firstMeta = obj
        }}

        let out: [String: Any] = [
            "was_recording_before": wasRecordingBeforeTeardown,
            "is_recording_after": audioRec.isRecording,
            "on_telemetry_cleared": audioRec.onTelemetryEvent == nil,
            "on_finished_cleared": audioRec.onRecordingFinished == nil,
            "on_too_short_cleared": audioRec.onRecordingTooShort == nil,
            "temp_exists_after": FileManager.default.fileExists(atPath: tempURL.path),
            "rec_event_count": recEvents.count,
            "rec_entity_type": recEvents.first?.entity_type ?? "",
            "rec_entity_id": recEvents.first?.entity_id ?? "",
            "rec_meta": firstMeta,
            "sess_event_count": sessEvents.count,
            "summary_recording_total": rds?.recording_total ?? -1,
            "summary_recording_failed": rds?.recording_failed_count ?? -1,
            "summary_recording_by_outcome": rds?.recording_by_outcome ?? [:],
            "summary_session_abandoned": rds?.session_abandoned_count ?? -1,
        ]
        print(String(data: try JSONSerialization.data(withJSONObject: out), encoding: .utf8)!)
    }}
}}
"""
        stdout = compile_and_run_swift(
            tmp_path,
            "teardown_recording_telemetry_probe",
            swift_probe,
            modules=("IELTSViews", "IELTSWeb", "IELTSData"),
            frameworks=("WebKit", "AppKit", "AVFoundation", "CoreText", "SwiftUI"),
            parse_as_library=True,
            symlink_views_bundle=True,
            compile_timeout=60.0,
            run_timeout=30.0,
        )
        res = json.loads(stdout)
        assert res["was_recording_before"] is True
        assert res["is_recording_after"] is False
        assert res["on_telemetry_cleared"] is True
        assert res["on_finished_cleared"] is True
        assert res["on_too_short_cleared"] is True
        assert res["temp_exists_after"] is False
        assert res["rec_event_count"] == 1
        assert res["rec_entity_type"] == "review_drill"
        assert res["rec_entity_id"] == str(drill_id)
        meta = res["rec_meta"]
        assert meta["stage"] == "cancelled"
        assert meta["outcome"] == "cancelled"
        assert meta["reason"] == "user_back"
        assert meta["run_id"] == "rec-teardown-run-1"
        assert meta["skill"] == "speaking"
        assert meta["drill_kind"] == "spoken_retell"
        assert meta["drill_id"] == str(drill_id)
        assert meta["speaking_turn_id"] == str(tid)
        assert res["sess_event_count"] == 2
        assert res["summary_recording_total"] == 1
        assert res["summary_recording_failed"] == 0
        assert res["summary_recording_by_outcome"] == {"cancelled": 1}
        assert res["summary_session_abandoned"] == 1

    @pytest.mark.requires_macos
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

        for forbidden_spoken_token in (
            "必用表达",
            "避开旧错",
            "referenceAnswer",
            "reference_answer",
            "modelAnswerText",
            "model_answer",
            "requiredGroups",
            "forbiddenPatterns",
            "LocalOfflineSpeechRecognizer",
            "SpokenShortAnswer",
        ):
            assert forbidden_spoken_token not in spoken_raw, (
                f"Forbidden legacy/hint token {forbidden_spoken_token!r} found in SpokenDrillStageView.swift"
            )
        assert '"复述语义"' in spoken_raw
        assert '"上轮 AGY 反馈"' in spoken_raw
        trimmed_feedback_body = extract_method_body(spoken_code, r"\bvar\s+trimmedAgyFeedback\b[^{]*\{")
        assert "drill.record.reviewStatus == .retry" in trimmed_feedback_body
        assert "retryFeedbackSection(" in spoken_code
        assert "SpokenInputLevelMeter(" in spoken_code
        assert "LocalAudioRecorder" in spoken_code
        for phase_token in (
            "case awaitingAgyReview(totalCount: Int, passedCount: Int, submittedCount: Int)",
            "ReviewVerificationScope",
            "SpokenRecordingDraft",
        ):
            assert phase_token in session_code, f"ReviewVerificationSessionModel missing {phase_token}"
        assert "case .awaitingAgyReview(" in sprint_code
        assert '"等待 AGY 验收"' in sprint_raw and '"重录待评题"' in sprint_raw
        assert '"录音已保存，待 AGY 验收"' in sprint_raw
        assert '"待 AGY 验收"' in review_raw and '"继续录制' in review_raw and '"重录"' in review_raw
        assert "summary.isRecordPassed && summary.submittedCount > 0" not in review_raw

        recorder_path = shared_dir / "LocalAudioRecorder.swift"
        recorder_code = strip_swift_comments_and_strings(recorder_path.read_text(encoding="utf-8"))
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
            (recorder_path, recorder_code),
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

        for token in (
            ".drillSession",
            ".drillAttempt",
            ".audioRecording",
            "ObsPerfMetricName.drillEvalMs",
            "ObsPerfMetricName.recordingStartMs",
            "ObsPerfMetricName.recordingStopMs",
            "ObsLog.drills",
            "ObsLog.audioRecorder",
            "recordRecentError(",
            "recordReviewDrillAttempt(",
            "submitSpokenReviewDrillRecording(",
        ):
            assert token in session_code, f"ReviewVerificationSessionModel missing {token}"
        for removed_session_token in (".speechRecognition", "speechStartMs", "speechFirstPartialMs", "speechFinalizeMs", "ObsLog.speech"):
            assert removed_session_token not in session_code, f"Removed ASR token still in SessionModel: {removed_session_token}"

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
        assert "Reicon(.microphone2" in spoken_code
        reicon_paths = (VIEWS_DIR / "DesignSystem" / "ReiconPaths.generated.swift").read_text(encoding="utf-8")
        assert "case microphone2" in reicon_paths
        assert "ReviewVerificationSprintView(" in review_raw
        assert "fetchReviewDrillProgressMap(forSkill:" in review_raw
        for code_src in (sprint_code, components_code, cloze_code, spoken_code, scaffold_code, inline_cloze_code):
            assert not re.search(r"\bColor\s*\(\s*red\s*:|\bFont\.system\s*\(", code_src), (
                "Verification & shared views must exclusively use DS design system color/font tokens"
            )

        redline_pat = re.compile(r"(?:agy\s+-p|openai\.com|anthropic\.com|generativelanguage\.googleapis\.com)")
        for raw_src in (sprint_raw, components_raw, cloze_raw, spoken_raw, session_raw, audio_raw, scaffold_raw, inline_cloze_raw):
            assert not redline_pat.search(raw_src)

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
        assert "VerificationEvaluationBanner(" in cloze_code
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
            "InlineBlankSlot must not wire TextField.onSubmit directly; VerificationKeyEventMonitor owns confirmOrAdvance"
        )
        assert "ClozeKeyboardRouting.resolveConfirm(" in sprint_code, (
            "ReviewVerificationSprintView must route Cloze keyboard confirm through ClozeKeyboardRouting.resolveConfirm"
        )
        assert "proposedWidth.isFinite" in inline_cloze_code, (
            "InlineClozeFlowLayout.sizeThatFits must guard against non-finite (.infinity) width proposals"
        )

        probe_wav = write_test_wav(tmp_path / "drill_slice_30s.wav", duration_sec=30.0, sample_rate=8_000, seed=3)
        tokenizer_probe = f"""
import Foundation
import IELTSData
import IELTSViews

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
            frameworks=("WebKit", "AppKit", "AVFoundation", "CoreText", "SwiftUI"),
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

    @pytest.mark.requires_macos
    def test_inline_cloze_editor_empty_caret_centering_regression(self, tmp_path: Path) -> None:
        inline_cloze_path = VIEWS_DIR / "Shared" / "InlineClozeEditor.swift"
        raw = inline_cloze_path.read_text(encoding="utf-8")
        code = strip_swift_comments_and_strings(raw)

        for required_symbol in (
            "private final class ClozeSlotNSTextField: NSTextField",
            "private struct InlineBlankTextField: NSViewRepresentable",
            "func syncFieldEditorGeometry()",
            "func scheduleDeferredGeometrySync()",
            "override func becomeFirstResponder() -> Bool",
            "override func layout()",
            "override func setFrameSize(_ newSize: NSSize)",
            "func controlTextDidBeginEditing(",
            "func controlTextDidChange(",
            "tf.usesSingleLineMode = false",
            "tf.cell?.isScrollable = true",
            "tf.cell?.wraps = false",
            "editor.insertionPointColor = DS.Color.nsAccent",
            "hasMarkedText()",
        ):
            assert required_symbol in code, f"InlineClozeEditor.swift missing required caret-fix contract: {required_symbol}"

        caret_probe = r"""
import AppKit
import Foundation
import IELTSData
import SwiftUI
import IELTSViews

struct CaretProbeHarnessView: View {
    let payload: ClozeDrillPayload
    @Binding var inputs: [Int: String]
    @FocusState private var focusedBlank: Int?

    var body: some View {
        InlineClozeEditorView(
            payload: payload,
            inputs: $inputs,
            evaluation: nil,
            focusedBlankIndex: $focusedBlank
        )
        .padding(24)
        .frame(width: 680, alignment: .leading)
    }
}

@main
struct ClozeCaretCenteringProbe {
    @MainActor
    static func main() throws {
        let app = NSApplication.shared
        app.setActivationPolicy(.prohibited)

        var inputs: [Int: String] = [1: "accommodation", 2: ""]
        let inputsBinding = Binding<[Int: String]>(
            get: { inputs },
            set: { inputs = $0 }
        )
        let payload = ClozeDrillPayload(
            template: "The {{1}} near the {{2}} opened early.",
            blanks: [
                ClozeBlank(index: 1, answer: "accommodation"),
                ClozeBlank(index: 2, answer: "harbor"),
            ],
            stimulus: ClozeStimulus(kind: .transferPrompt)
        )

        let window = NSWindow(
            contentRect: NSRect(x: -2000, y: -2000, width: 760, height: 320),
            styleMask: [.titled, .closable],
            backing: .buffered,
            defer: false
        )
        let root = NSView(frame: NSRect(x: 0, y: 0, width: 760, height: 320))
        let wideLeftField = NSTextField(frame: NSRect(x: 20, y: 260, width: 360, height: 28))
        wideLeftField.alignment = .left
        wideLeftField.stringValue = "wide left aligned sibling field content"
        root.addSubview(wideLeftField)

        let hosting = NSHostingView(rootView: CaretProbeHarnessView(payload: payload, inputs: inputsBinding))
        hosting.frame = NSRect(x: 0, y: 40, width: 720, height: 200)
        root.addSubview(hosting)
        window.contentView = root
        window.layoutIfNeeded()

        func pump(_ seconds: TimeInterval = 0.08) {
            RunLoop.main.run(until: Date(timeIntervalSinceNow: seconds))
            window.layoutIfNeeded()
        }
        pump(0.12)

        func collectClozeTextFields(in view: NSView) -> [NSTextField] {
            var out: [NSTextField] = []
            if let tf = view as? NSTextField, tf !== wideLeftField {
                out.append(tf)
            }
            for sub in view.subviews {
                out.append(contentsOf: collectClozeTextFields(in: sub))
            }
            return out
        }

        let fields = collectClozeTextFields(in: hosting).sorted {
            $0.convert($0.bounds, to: root).minX < $1.convert($1.bounds, to: root).minX
        }
        precondition(fields.count == 2, "Expected 2 ClozeSlotNSTextField views, found \(fields.count)")
        let blank1 = fields[0]
        let blank2 = fields[1]

        func measureEmptyCaret(on tf: NSTextField, label: String) -> [String: Any] {
            pump(0.10)
            guard let editor = tf.currentEditor() as? NSTextView,
                  let cell = tf.cell as? NSTextFieldCell,
                  let lm = editor.layoutManager,
                  let tc = editor.textContainer else {
                fatalError("Missing field editor on \(label)")
            }
            lm.ensureLayout(for: tc)
            let drawRect = cell.drawingRect(forBounds: tf.bounds)
            let extraRect = lm.extraLineFragmentRect
            let origin = editor.textContainerOrigin
            let caretXInEditor: CGFloat
            if editor.string.isEmpty {
                let caretRect = lm.boundingRect(forGlyphRange: NSRange(location: 0, length: 0), in: tc)
                caretXInEditor = (caretRect.width == 0 && extraRect.width > 0)
                    ? (origin.x + extraRect.minX + extraRect.width / 2.0)
                    : (origin.x + caretRect.minX)
            } else {
                caretXInEditor = origin.x
            }
            let caretPtInField = tf.convert(NSPoint(x: caretXInEditor, y: editor.bounds.midY), from: editor)
            let clipOriginDelta: CGFloat
            if let clip = editor.superview as? NSClipView {
                let desired = clip.frame.origin.x - drawRect.origin.x
                clipOriginDelta = abs(clip.bounds.origin.x - desired)
            } else {
                clipOriginDelta = 0
            }
            return [
                "label": label,
                "alignment_is_center": editor.alignment == .center,
                "draw_width": Double(drawRect.width),
                "editor_width": Double(editor.frame.width),
                "width_delta": Double(abs(editor.frame.width - drawRect.width)),
                "clip_origin_delta": Double(clipOriginDelta),
                "draw_mid_x": Double(drawRect.midX),
                "caret_x_in_field": Double(caretPtInField.x),
                "caret_center_delta": Double(abs(caretPtInField.x - drawRect.midX)),
            ]
        }

        _ = window.makeFirstResponder(wideLeftField)
        pump(0.06)
        _ = window.makeFirstResponder(blank2)
        let t1 = measureEmptyCaret(on: blank2, label: "left_field_to_empty_blank2")

        _ = window.makeFirstResponder(blank1)
        pump(0.06)
        _ = window.makeFirstResponder(blank2)
        let t2 = measureEmptyCaret(on: blank2, label: "wide_blank1_to_empty_blank2")

        if let ed = blank2.currentEditor() as? NSTextView {
            ed.string = "accommodation"
            ed.didChangeText()
            inputs[2] = "accommodation"
            hosting.rootView = CaretProbeHarnessView(payload: payload, inputs: inputsBinding)
            pump(0.08)
            ed.string = ""
            ed.didChangeText()
            inputs[2] = ""
            hosting.rootView = CaretProbeHarnessView(payload: payload, inputs: inputsBinding)
            pump(0.10)
        }
        let t3 = measureEmptyCaret(on: blank2, label: "type_and_delete_shrink_blank2")

        let out: [String: Any] = ["transitions": [t1, t2, t3]]
        print(String(data: try JSONSerialization.data(withJSONObject: out), encoding: .utf8)!)
    }
}
"""
        caret_out = compile_and_run_swift(
            tmp_path,
            "cloze_caret_centering_probe",
            caret_probe,
            modules=("IELTSViews", "IELTSWeb", "IELTSData"),
            frameworks=("WebKit", "AppKit", "AVFoundation", "CoreText", "SwiftUI"),
            parse_as_library=True,
            symlink_views_bundle=True,
            compile_timeout=60.0,
            run_timeout=30.0,
        )
        caret_res = json.loads(caret_out)
        assert len(caret_res["transitions"]) == 3
        for tr in caret_res["transitions"]:
            assert tr["alignment_is_center"] is True, tr
            assert tr["width_delta"] <= 0.5, f"Stale field editor width in {tr['label']}: {tr}"
            assert tr["clip_origin_delta"] <= 0.5, f"Stale clipView scroll offset in {tr['label']}: {tr}"
            assert tr["caret_center_delta"] <= 1.0, f"Empty caret shifted off-center in {tr['label']}: {tr}"

    def test_spoken_and_cloze_verification_edge_state_recovery_contracts(self) -> None:
        ver_dir = REPO_ROOT / "app" / "Sources" / "Views" / "Review" / "Verification"
        session_src = (ver_dir / "ReviewVerificationSessionModel.swift").read_text(encoding="utf-8")
        sprint_src = (ver_dir / "ReviewVerificationSprintView.swift").read_text(encoding="utf-8")
        spoken_src = (ver_dir / "SpokenDrillStageView.swift").read_text(encoding="utf-8")
        cloze_src = (ver_dir / "ClozeDrillStageView.swift").read_text(encoding="utf-8")

        for tok in (
            "func dismissPersistenceError()",
            "未检测到有效录音信号",
            "audio_configuration_changed",
            "lifecycle_background",
            "道格式异常的验收题",
        ):
            assert tok in session_src
        assert "重试保存" in sprint_src and "dismissPersistenceError()" in sprint_src
        assert "SpokenDraftPlaybackButton" in spoken_src
        assert "重新检测" in spoken_src
        assert "accessibilityReduceMotion" in spoken_src
        assert "onRetry: onReplayAudio" in cloze_src
        assert "accessibilityReduceMotion" in cloze_src

    def test_verification_sprint_shortcut_telemetry_uses_single_helper(self) -> None:
        sprint_path = VIEWS_DIR / "Review" / "Verification" / "ReviewVerificationSprintView.swift"
        sprint_raw = sprint_path.read_text(encoding="utf-8")
        sprint_code = strip_swift_comments_and_strings(sprint_raw)

        assert sprint_code.count("WindowKeyDownMonitor.recordHandledShortcut(") == 1, (
            "ReviewVerificationSprintView.swift must consolidate all shortcut telemetry through a single "
            "WindowKeyDownMonitor.recordHandledShortcut( call site"
        )
        helper_body = extract_method_body(
            sprint_code,
            r"\bprivate\s+func\s+recordShortcut\s*\(\s*_\s+actionId\s*:\s*String\s*,\s*event\s*:\s*NSEvent\s*\)\s*\{",
        )
        assert "WindowKeyDownMonitor.recordHandledShortcut(" in helper_body
        assert "meta: verificationEntityContext" in helper_body
        assert 'surface: "review.verification"' in sprint_raw
        assert sprint_code.count("recordShortcut(") == 14, (
            "Expected 1 recordShortcut definition + 13 call sites in ReviewVerificationSprintView.swift"
        )
        for action_id in (
            "verification.cloze_focus_next_blank",
            "verification.cloze_submit",
            "verification.cancel_recording",
            "verification.exit",
            "verification.summary_exit",
            "verification.cloze_replay_audio",
            "verification.cloze_prev_blank",
            "verification.cloze_next_blank",
            "verification.cloze_advance",
            "verification.spoken_replay_question",
            "verification.spoken_save_draft",
            "verification.spoken_stop_recording",
            "verification.spoken_start_recording",
            "verification.spoken_release_stop_recording",
        ):
            assert f'"{action_id}"' in sprint_raw, f"Missing shortcut actionId {action_id!r} in ReviewVerificationSprintView.swift"

    def test_spoken_drill_stage_view_has_no_unused_preview_recording_override(self) -> None:
        spoken_path = VIEWS_DIR / "Review" / "Verification" / "SpokenDrillStageView.swift"
        spoken_raw = spoken_path.read_text(encoding="utf-8")
        spoken_code = strip_swift_comments_and_strings(spoken_raw)

        for dead_token in (
            "PreviewRecordingOverride",
            "previewRecordingOverride",
            "effectiveRecorderState",
            "previewOverride",
        ):
            assert dead_token not in spoken_raw, (
                f"Unused preview recording override token {dead_token!r} found in SpokenDrillStageView.swift"
            )

        assert "SpokenLiveRecordingMeterLeaf(meterState: recorder.meterState)" in spoken_code
        assert "SpokenInputLevelMeter(level: meterState.inputLevel)" in spoken_code
        assert "SpokenDrillStageView.formatRecordingClock(meterState.elapsedSeconds)" in spoken_code

    def test_listening_cloze_drill_replaces_explanation_with_post_grade_synced_subtitles(self) -> None:
        ver_dir = VIEWS_DIR / "Review" / "Verification"
        cloze_raw = (ver_dir / "ClozeDrillStageView.swift").read_text(encoding="utf-8")
        cloze_code = strip_swift_comments_and_strings(cloze_raw)
        session_code = strip_swift_comments_and_strings((ver_dir / "ReviewVerificationSessionModel.swift").read_text(encoding="utf-8"))
        audio_code = strip_swift_comments_and_strings((ver_dir / "DrillClipAudioController.swift").read_text(encoding="utf-8"))

        # Listening drills suppress verbose explanation prose while reading/writing keep it.
        eval_feedback_body = extract_method_body(cloze_code, r"\bfunc\s+evaluationFeedbackSection\b[^{]*\{")
        assert "payload.stimulus.kind != .audioClip" in eval_feedback_body
        assert "drill.record.explanation.dsNonEmpty" in eval_feedback_body

        # Audio subtitles sit inside ClozeAudioStimulusView right below AudioPlayerBar and ONLY reveal post-grading.
        stimulus_section_body = extract_method_body(cloze_code, r"\bvar\s+stimulusSection\b[^{]*\{")
        assert "showTranscript: evaluation != nil" in stimulus_section_body
        assert "transcriptCues: drill.listeningTranscriptCues" in stimulus_section_body

        audio_stimulus_body = extract_brace_block(
            cloze_code, re.search(r"\bstruct\s+ClozeAudioStimulusView\b[^{]*\{", cloze_code).end() - 1
        )
        assert audio_stimulus_body.index("AudioPlayerBar(") < audio_stimulus_body.index("ClozeListeningSubtitleLeaf(")
        assert "if showTranscript && !transcriptCues.isEmpty" in audio_stimulus_body
        assert "relativeTimeState.currentTime" not in audio_stimulus_body, (
            "ClozeAudioStimulusView must isolate high-frequency playback time reads inside ClozeListeningSubtitleLeaf"
        )

        # Subtitle leaf tracks playback time and supports clicking cues to seek/play the slice.
        subtitle_leaf_body = extract_brace_block(
            cloze_code, re.search(r"\bstruct\s+ClozeListeningSubtitleLeaf\b[^{]*\{", cloze_code).end() - 1
        )
        assert "audioController.relativeTimeState.currentTime" in subtitle_leaf_body
        assert "activeTranscriptCueId(" in subtitle_leaf_body
        assert "onSeekAudio(cue.startSec)" in subtitle_leaf_body
        assert "ClozeListeningSubtitleList(" in subtitle_leaf_body
        assert ".equatable()" in subtitle_leaf_body
        assert "ForEach(" not in subtitle_leaf_body
        assert "AudioPlayerFormatting.formatTime(" not in subtitle_leaf_body
        assert '"音频字幕"' in cloze_raw and '"隐藏字幕"' in cloze_raw and '"显示字幕"' in cloze_raw

        # Precomputed display row model + Equatable list/row isolation prevent per-tick allocations.
        assert "private struct ClozeListeningSubtitleDisplayRow: Identifiable, Equatable" in cloze_code
        display_row_body = extract_brace_block(
            cloze_code, re.search(r"\bstruct\s+ClozeListeningSubtitleDisplayRow\b[^{]*\{", cloze_code).end() - 1
        )
        for field in ("timestampText", "formattedCueText", "helpText", "accessibilityLabel"):
            assert field in display_row_body

        assert "private struct ClozeListeningSubtitleList: View, Equatable" in cloze_code
        subtitle_list_body = extract_brace_block(
            cloze_code, re.search(r"\bstruct\s+ClozeListeningSubtitleList\b[^{]*\{", cloze_code).end() - 1
        )
        assert "ClozeListeningSubtitleRowCache()" in subtitle_list_body
        assert "lhs.cues == rhs.cues" in subtitle_list_body
        assert "lhs.windowStartSec == rhs.windowStartSec" in subtitle_list_body
        assert "lhs.activeCueId == rhs.activeCueId" in subtitle_list_body
        assert "ClozeListeningSubtitleRow(" in subtitle_list_body
        assert ".equatable()" in subtitle_list_body

        assert "private struct ClozeListeningSubtitleRow: View, Equatable" in cloze_code
        subtitle_row_body = extract_brace_block(
            cloze_code, re.search(r"\bstruct\s+ClozeListeningSubtitleRow\b[^{]*\{", cloze_code).end() - 1
        )
        assert "let row: ClozeListeningSubtitleDisplayRow" in subtitle_row_body
        assert "lhs.row == rhs.row && lhs.isCurrentCue == rhs.isCurrentCue" in subtitle_row_body
        assert "AttributedString(" not in subtitle_row_body
        assert "AudioPlayerFormatting.formatTime(" not in subtitle_row_body

        assert "func extractListeningTranscriptCues(" in session_code
        assert "func activeTranscriptCueId(" in session_code
        active_cue_body = extract_method_body(session_code, r"\bfunc\s+activeTranscriptCueId\b[^{]*\{")
        assert "partitionPoint" in active_cue_body
        assert "cues.last" in active_cue_body
        assert "func seekListeningSlice(" in session_code
        assert "func seekToSliceTime(" in audio_code
