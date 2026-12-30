from __future__ import annotations

import json
import statistics
import time
from pathlib import Path
from typing import Any

import pytest

from conftest import (
    compile_and_run_swift,
    create_attachment,
    init_db,
    open_conn,
    run_cli_json,
)

def _run_swift_data_probe(tmp_path: Path, name: str, swift_code: str, extra_args: list[str] | None = None) -> dict[str, Any]:
    stdout = compile_and_run_swift(
        tmp_path,
        name,
        swift_code,
        modules=("IELTSData",),
        frameworks=("AppKit",),
        run_args=extra_args,
        compile_timeout=60.0,
        run_timeout=30.0,
    )
    return json.loads(stdout)

@pytest.mark.requires_macos
class TestWritingRevisionAndRichnessResilience:
    def test_writing_shorter_ungraded_revision_overwrites_persisted_essay_and_preserves_graded(
        self, tmp_path: Path
    ) -> None:
        db_path = tmp_path / "writing_rev.db"
        init_db(db_path, timeout=15.0)
        fp = "koolearn-writing-rev-fp-001"
        essay_280 = " ".join(f"originalword{i}" for i in range(1, 281))
        essay_240 = " ".join(f"tightenedword{i}" for i in range(1, 241))
        essay_tamper = " ".join(f"tampered{i}" for i in range(1, 310))

        probe_phase1 = r"""
import Foundation
import IELTSData
let args = CommandLine.arguments
let db = try DatabaseManager(path: args[1])
func mk(_ essay: String, _ words: Int, _ dur: Int) -> CapturedWritingDraft {
    CapturedWritingDraft(taskType: .task2, testName: "剑18 Test 1 Task 2",
                         promptText: "Some people think governments should invest more in public transit.",
                         essayText: essay, wordCount: words, durationSec: dur,
                         captureFingerprint: args[2], sourceUrl: "https://ielts.koolearn.com/writing/1001")
}
let out: [String: Any] = [
    "sub_id_1": try db.saveCaptureDraft(.writing(mk(args[3], 280, 1800))),
    "sub_id_2": try db.saveCaptureDraft(.writing(mk(args[4], 240, 2100))),
    "sub_id_3": try db.saveCaptureDraft(.writing(mk("oops", 1, 10))),
]
print(String(data: try JSONSerialization.data(withJSONObject: out), encoding: .utf8)!)
"""
        r1 = _run_swift_data_probe(tmp_path, "writing_phase1", probe_phase1, [str(db_path), fp, essay_280, essay_240])
        sub_id = r1["sub_id_1"]
        assert sub_id > 0
        assert r1["sub_id_2"] == sub_id
        assert r1["sub_id_3"] == sub_id

        with open_conn(db_path) as conn:
            row = conn.execute(
                "SELECT essay_text, word_count, status, COUNT(*) FROM writing_submissions WHERE capture_fingerprint = ?;",
                (fp,),
            ).fetchone()
            assert row == (essay_240, 240, "submitted", 1)

        rich_writing = run_cli_json(["capture-richness"], db_path=db_path, payload={"fingerprint": fp})["richness"]
        assert set(rich_writing.keys()) == {"tier", "detail_score", "essay_normalized_text", "has_uncached_media"}
        assert "tightenedword1" in (rich_writing["essay_normalized_text"] or "")

        review_payload = json.dumps({"schema_version": 1, "overall_verdict": "Strong cohesion."})
        with open_conn(db_path) as conn:
            conn.execute(
                """UPDATE writing_submissions SET status = 'graded', tr_score = 7,
                   cc_score = 7, lr_score = 7, gra_score = 7, review_json = ? WHERE id = ?;""",
                (review_payload, sub_id),
            )
            conn.commit()

        probe_phase2 = r"""
import Foundation
import IELTSData
let args = CommandLine.arguments
let db = try DatabaseManager(path: args[1])
let d = CapturedWritingDraft(taskType: .task2, testName: "剑18 Test 1 Task 2",
                             promptText: "Some people think governments should invest more in public transit.",
                             essayText: args[3], wordCount: 309, durationSec: 2400,
                             captureFingerprint: args[2], sourceUrl: "https://ielts.koolearn.com/writing/1001")
print(String(data: try JSONSerialization.data(withJSONObject: ["sub_id_after": try db.saveCaptureDraft(.writing(d))]), encoding: .utf8)!)
"""
        assert _run_swift_data_probe(tmp_path, "writing_phase2", probe_phase2, [str(db_path), fp, essay_tamper])["sub_id_after"] == sub_id

        with open_conn(db_path) as conn:
            locked = conn.execute(
                "SELECT essay_text, word_count, status, band_overall, review_json FROM writing_submissions WHERE id = ?;",
                (sub_id,),
            ).fetchone()
            assert locked[:4] == (essay_240, 240, "graded", 7.0)
            assert locked[4] == review_payload

    def test_multipart_missing_part_material_marks_richness_incomplete_and_avoids_aliasing(self, tmp_path: Path) -> None:
        db_path = tmp_path / "richness_multipart.db"
        init_db(db_path, timeout=15.0)
        fp = "koolearn-listening-2part-fp-001"
        create_attachment(db_path, "audio/part1.mp3", b"ID3" + b"\x00" * 64)
        create_attachment(db_path, "audio/part2.mp3", b"ID3" + b"\x00" * 64)

        seed_probe = r"""
import Foundation
import IELTSData
let db = try DatabaseManager(path: CommandLine.arguments[1])
let items = (1...20).map { q in
    CapturedQuestionDraft(
        qNum: q,
        part: q <= 10 ? 1 : 2,
        questionType: "gap_fill",
        questionText: "Question \(q)",
        userAnswer: "ans",
        correctAnswer: "ans",
        isCorrect: true
    )
}
let draft = CapturedObjectiveTestDraft(
    skill: .listening,
    testName: "剑19 Test 2",
    rawScore: 20,
    bandScore: nil,
    totalQuestions: 20,
    partBreakdown: ["1": 10, "2": 10],
    items: items,
    captureFingerprint: CommandLine.arguments[2],
    materials: [
        PracticeMaterialDraft(
            part: 1,
            title: "Part 1",
            contentBlocks: [ContentBlock(id: "b1", label: "A", text: "Part 1 transcript")],
            audioUrl: "https://cdn.koolearn.com/p1.mp3",
            audioLocalPath: "attachments/audio/part1.mp3"
        )
    ]
)
let logId = try db.saveCaptureDraft(.objectiveTest(draft))
let outData = try JSONSerialization.data(withJSONObject: ["log_id": logId])
print(String(data: outData, encoding: .utf8)!)
"""
        assert _run_swift_data_probe(tmp_path, "seed_richness", seed_probe, [str(db_path), fp])["log_id"] > 0

        rich_before = run_cli_json(["capture-richness"], db_path=db_path, payload={"fingerprint": fp})["richness"]
        assert set(rich_before.keys()) == {"tier", "detail_score", "essay_normalized_text", "has_uncached_media"}
        assert rich_before["has_uncached_media"] is True and rich_before["tier"] <= 2

        probe_code = r"""
import Foundation
import IELTSData
func measureUs(_ runs: Int, setup: () -> Void = {}, _ body: () throws -> Void) rethrows -> Double {
    var total: UInt64 = 0
    for _ in 0..<runs {
        setup()
        let t0 = DispatchTime.now().uptimeNanoseconds
        try body()
        total &+= (DispatchTime.now().uptimeNanoseconds - t0)
    }
    return Double(total) / Double(runs) / 1000.0
}
let db = try DatabaseManager(path: CommandLine.arguments[1])
let fp = CommandLine.arguments[2]
let rIncomplete = try db.fetchPersistedCaptureRichness(forFingerprint: fp)!
let coldUs = try measureUs(20, setup: { db.invalidateReadCache() }) {
    _ = try db.fetchPersistedCaptureRichness(forFingerprint: fp)
}
_ = try db.fetchPersistedCaptureRichness(forFingerprint: fp)
let hotUs = try measureUs(500) {
    _ = try db.fetchPersistedCaptureRichness(forFingerprint: fp)
}

let p1Mat = PracticeMaterialDraft(
    part: 1,
    title: "Part 1",
    contentBlocks: [ContentBlock(id: "b1", label: "A", text: "Part 1 transcript")],
    audioUrl: "https://cdn.koolearn.com/p1.mp3",
    audioLocalPath: "attachments/audio/part1.mp3"
)
let p2Mat = PracticeMaterialDraft(
    part: 2,
    title: "Part 2",
    contentBlocks: [ContentBlock(id: "b2", label: "A", text: "Part 2 transcript")],
    audioUrl: "https://cdn.koolearn.com/p2.mp3",
    audioLocalPath: "attachments/audio/part2.mp3"
)
let twoPartItems = (1...20).map { q in
    CapturedQuestionDraft(
        qNum: q,
        part: q <= 10 ? 1 : 2,
        questionText: "Q\(q)",
        userAnswer: "a",
        correctAnswer: "a",
        isCorrect: true
    )
}
let onePartItems = (1...10).map { q in
    CapturedQuestionDraft(
        qNum: q,
        part: 1,
        questionText: "Q\(q)",
        userAnswer: "a",
        correctAnswer: "a",
        isCorrect: true
    )
}
let onePartAudioDraft = CaptureDraft.objectiveTest(
    CapturedObjectiveTestDraft(
        skill: .listening,
        testName: "剑19 Test 2",
        rawScore: 10,
        bandScore: nil,
        totalQuestions: 10,
        partBreakdown: ["1": 10],
        items: onePartItems,
        materials: [
            PracticeMaterialDraft(
                part: 1,
                title: "Part 1",
                contentBlocks: [
                    ContentBlock(id: "b1", label: "A", text: "Audio script"),
                    ContentBlock(id: "b2", label: "B", text: "More script"),
                ],
                audioUrl: "https://cdn.koolearn.com/p1.mp3",
                audioLocalPath: "attachments/audio/part1.mp3"
            )
        ]
    )
)
let twoPartDraft = CaptureDraft.objectiveTest(
    CapturedObjectiveTestDraft(
        skill: .listening,
        testName: "剑19 Test 2",
        rawScore: 20,
        bandScore: nil,
        totalQuestions: 20,
        partBreakdown: ["1": 10, "2": 10],
        items: twoPartItems,
        materials: []
    )
)
let twoPartScore = CaptureRichnessScore.evaluate(twoPartDraft, attachmentStore: db.attachmentStore)
let onePartAudioScore = CaptureRichnessScore.evaluate(onePartAudioDraft, attachmentStore: db.attachmentStore)
let twoPartBeatsOnePartAudio = twoPartScore > onePartAudioScore

let completeDraft = CaptureDraft.objectiveTest(
    CapturedObjectiveTestDraft(
        skill: .listening,
        testName: "剑19 Test 2",
        rawScore: 20,
        bandScore: nil,
        totalQuestions: 20,
        partBreakdown: ["1": 10, "2": 10],
        items: twoPartItems,
        captureFingerprint: fp,
        materials: [p1Mat, p2Mat]
    )
)
let completeScore = CaptureRichnessScore.evaluate(completeDraft, attachmentStore: db.attachmentStore)
let completeBeatsIncomplete = completeScore > rIncomplete.richnessScore
_ = try db.saveCaptureDraft(completeDraft)
let rComplete = try db.fetchPersistedCaptureRichness(forFingerprint: fp)!

try FileManager.default.removeItem(
    at: db.attachmentStore.existingFileURL(forRelativePath: "attachments/audio/part2.mp3")!
)
AttachmentStore.purgeAllMemoryCaches()
let rAfterDelete = try db.fetchPersistedCaptureRichness(forFingerprint: fp)!

let out: [String: Any] = [
    "incomplete_flag": rIncomplete.hasIncompletePartMaterials,
    "incomplete_is_incomplete": rIncomplete.isIncomplete,
    "incomplete_part_count": rIncomplete.partCount,
    "incomplete_tier": rIncomplete.tier,
    "complete_incomplete_flag": rComplete.hasIncompletePartMaterials,
    "complete_has_uncached_media": rComplete.hasUncachedMedia,
    "complete_tier": rComplete.tier,
    "after_delete_has_uncached_media": rAfterDelete.hasUncachedMedia,
    "complete_beats_incomplete": completeBeatsIncomplete,
    "two_part_beats_one_part_audio": twoPartBeatsOnePartAudio,
    "cold_us": coldUs,
    "hot_us": hotUs,
    "speedup_x": coldUs / max(hotUs, 0.001),
]
print(String(data: try JSONSerialization.data(withJSONObject: out), encoding: .utf8)!)
"""
        res = _run_swift_data_probe(tmp_path, "richness_probe", probe_code, [str(db_path), fp])
        assert res["incomplete_flag"] is True
        assert res["incomplete_is_incomplete"] is True
        assert res["incomplete_part_count"] == 2
        assert res["incomplete_tier"] <= 2
        assert res["complete_beats_incomplete"] is True and res["two_part_beats_one_part_audio"] is True
        assert res["complete_incomplete_flag"] is False
        assert res["complete_has_uncached_media"] is False
        assert res["complete_tier"] == 3
        assert res["after_delete_has_uncached_media"] is True
        assert res["speedup_x"] >= 10.0, f"Expected >=10x ReadCache speedup, got {res['speedup_x']:.2f}x"

class TestSchemaIndexPruningAndQueryPlans:
    @pytest.mark.requires_macos
    def test_hot_queries_use_covering_or_exact_indexes_without_temp_btree(self, tmp_path: Path) -> None:
        db_path = tmp_path / "plans.db"
        init_db(db_path, timeout=15.0)
        checks = [
            ("SELECT * FROM practice_logs WHERE skill = 'listening' ORDER BY practiced_date DESC, id DESC;", "idx_logs_skill_date"),
            ("SELECT log_id, part, COUNT(*), SUM(is_correct) FROM question_items GROUP BY log_id, part;", "idx_qitems_log_part_qnum"),
            (
                "SELECT log_id, is_guessed, agy_error_type, auto_error_type FROM question_items WHERE is_correct = 0 OR is_guessed = 1;",
                "idx_qitems_wrong_or_guessed_cover",
            ),
            (
                "SELECT log_id, is_guessed, agy_error_type, auto_error_type FROM question_items "
                "WHERE (is_correct = 0 OR is_guessed = 1) AND log_id <= 150;",
                "idx_qitems_wrong_or_guessed_cover",
            ),
            (
                "SELECT log_id, is_guessed, agy_error_type, auto_error_type FROM question_items "
                "WHERE (is_correct = 0 OR is_guessed = 1) AND log_id > 150;",
                "idx_qitems_wrong_or_guessed_cover",
            ),
            (
                "SELECT task_type, COUNT(*), SUM(band_overall) FROM writing_submissions WHERE status = 'graded' GROUP BY task_type;",
                "idx_writing_status_task",
            ),
            ("SELECT * FROM study_clips WHERE is_mastered = 0 ORDER BY created_at DESC, id DESC;", "idx_clips_mastered_date"),
            (
                "SELECT * FROM study_clips WHERE is_mastered = 0 AND skill = 'reading' ORDER BY created_at DESC, id DESC;",
                "idx_clips_mastered_date",
            ),
            (
                "SELECT * FROM study_clips WHERE is_mastered = 0 AND priority = 3 ORDER BY created_at DESC, id DESC;",
                "idx_clips_mastered_priority_date",
            ),
            (
                "SELECT source_test, selected_text, created_at, id FROM study_clips WHERE skill = 'writing' AND source_test != '';",
                "idx_clips_skill_source_loop_cover",
            ),
            ("SELECT COUNT(*) FROM study_clips WHERE skill = 'reading';", "COVERING INDEX idx_clips_skill_source_date"),
            (
                "SELECT id, practiced_date, band_overall FROM speaking_sessions ORDER BY practiced_date DESC, id DESC;",
                "idx_speaking_date_id",
            ),
            (
                "SELECT id, practiced_date, band_overall, topic_title, part_scope, fc_score, lr_score, gra_score, p_score "
                "FROM speaking_sessions WHERE status = 'graded' AND band_overall IS NOT NULL ORDER BY practiced_date DESC, id DESC;",
                "idx_speaking_status_date_id",
            ),
            (
                "SELECT id, practiced_date, task_type, test_name FROM writing_submissions ORDER BY practiced_date DESC, id DESC;",
                "idx_writing_date_id",
            ),
            ("SELECT id FROM practice_logs WHERE capture_fingerprint = 'fp-1' LIMIT 1;", "idx_logs_capture_fingerprint"),
            (
                "SELECT session_id, part, "
                "MAX(CASE WHEN TRIM(analysis_json) != '' AND TRIM(analysis_json) != '{}' THEN 1 ELSE 0 END) "
                "FROM speaking_turns GROUP BY session_id, part;",
                "COVERING INDEX idx_sturns_closed_loop_cover",
            ),
        ]
        with open_conn(db_path) as conn:
            for sql, expected_index in checks:
                joined = " | ".join(r[3] for r in conn.execute("EXPLAIN QUERY PLAN " + sql).fetchall())
                assert expected_index in joined, f"Query did not use {expected_index}: {sql}\nPlan: {joined}"
                assert "USE TEMP B-TREE" not in joined, f"Unexpected TEMP B-TREE for: {sql}\nPlan: {joined}"

    @pytest.mark.requires_macos
    def test_v81_observability_and_raw_capture_indexes_hit_explain_query_plan(self, tmp_path: Path) -> None:
        db_path = tmp_path / "v81_obs_plans.db"
        init_db(db_path, timeout=15.0)
        run_cli_json("practice-logs", raw_input="", db_path=db_path)

        v81_checks = [
            (
                "SELECT id, ts, metric_name, value FROM obs_perf_samples WHERE ts >= '2026-12-01T00:00:00.000Z' ORDER BY ts ASC;",
                "idx_obs_perf_samples_ts",
            ),
            (
                "SELECT id, ts, entity_id, duration_ms FROM obs_ui_events "
                "WHERE event_type = 'question_click' AND ts >= '2026-12-01T00:00:00.000Z' ORDER BY ts ASC;",
                "idx_obs_ui_events_type_ts",
            ),
            (
                "SELECT id, run_id, outcome FROM obs_capture_runs WHERE session_id = 'sess-1' ORDER BY ts DESC;",
                "idx_obs_capture_runs_session",
            ),
            (
                "SELECT id, run_id, outcome FROM obs_capture_runs WHERE attempt_group_id = 'ag_1';",
                "idx_obs_capture_runs_group",
            ),
            (
                "SELECT id, log_id, start_sec, end_sec FROM obs_audio_play_spans WHERE session_id = 'sess-1' ORDER BY ts ASC;",
                "idx_obs_audio_spans_session",
            ),
            (
                "SELECT log_id, part_index, start_sec, end_sec, playback_rate, trigger "
                "FROM obs_audio_play_spans WHERE ts >= '2026-12-01T00:00:00.000Z' AND skill = 'listening';",
                "idx_obs_audio_spans_skill_ts",
            ),
            (
                "SELECT id, status, created_at FROM raw_captures WHERE status = 'pending' ORDER BY created_at DESC, id DESC;",
                "idx_raw_captures_status_created",
            ),
        ]
        with open_conn(db_path) as conn:
            existing_indexes = {
                r[0]
                for r in conn.execute(
                    "SELECT name FROM sqlite_master WHERE type = 'index' AND name NOT LIKE 'sqlite_%';"
                ).fetchall()
            }
            for removed_idx in (
                "idx_materials_log", "idx_raw_captures_status",
                "idx_plans_active_id", "idx_plan_tasks_plan_sort",
                "idx_obs_ui_events_entity", "idx_obs_perf_samples_session",
            ):
                assert removed_idx not in existing_indexes, f"Pruned obsolete index still present: {removed_idx}"
            for sql, expected_index in v81_checks:
                assert expected_index in existing_indexes, f"Missing index: {expected_index}"
                joined = " | ".join(r[3] for r in conn.execute("EXPLAIN QUERY PLAN " + sql).fetchall())
                assert expected_index in joined, f"Query did not use {expected_index}: {sql}\nPlan: {joined}"
                assert "USE TEMP B-TREE" not in joined, f"Unexpected TEMP B-TREE for: {sql}\nPlan: {joined}"

            for agg_sql in (
                "SELECT entity_id, COUNT(*) FROM obs_ui_events "
                "WHERE event_type IN ('test_open', 'test_leave') AND entity_id IS NOT NULL AND entity_id != '' GROUP BY entity_id;",
                "SELECT entity_id, COUNT(*) FROM obs_ui_events "
                "WHERE event_type = 'question_click' AND entity_id IS NOT NULL AND entity_id != '' GROUP BY entity_id;",
                "SELECT entity_id, COUNT(*) FROM obs_ui_events "
                "WHERE event_type IN ('clip_open', 'clip_recall') AND entity_id IS NOT NULL AND entity_id != '' GROUP BY entity_id;",
            ):
                plan = " | ".join(r[3] for r in conn.execute("EXPLAIN QUERY PLAN " + agg_sql).fetchall())
                assert "idx_obs_ui_events_type_ts" in plan, f"obs_ui_events summary did not hit idx_obs_ui_events_type_ts:\n{plan}"

    def test_audio_spans_skill_ts_composite_index_hits_explain_query_plan(self, tmp_path: Path) -> None:
        db_path = tmp_path / "audio_skill_ts_plan.db"
        init_db(db_path, timeout=15.0)
        with open_conn(db_path) as conn:
            indexes = {
                r[0]
                for r in conn.execute(
                    "SELECT name FROM sqlite_master WHERE type = 'index' AND name NOT LIKE 'sqlite_%';"
                ).fetchall()
            }
            for idx_name in (
                "idx_obs_audio_spans_log_part",
                "idx_obs_audio_spans_ts",
                "idx_obs_audio_spans_session",
                "idx_obs_audio_spans_skill_ts",
            ):
                assert idx_name in indexes, f"Missing audio span index: {idx_name}"

            for sql in (
                "SELECT log_id, part_index, start_sec, end_sec, playback_rate, trigger "
                "FROM obs_audio_play_spans WHERE ts >= '2026-12-01T00:00:00.000Z' AND skill = 'listening';",
                "SELECT log_id, part_index, start_sec, end_sec, playback_rate, trigger "
                "FROM obs_audio_play_spans WHERE ts >= '2026-12-01T00:00:00.000Z' AND ts <= '2026-12-31T23:59:59.999Z' AND skill = 'listening';",
            ):
                plan = " | ".join(r[3] for r in conn.execute("EXPLAIN QUERY PLAN " + sql).fetchall())
                assert "idx_obs_audio_spans_skill_ts" in plan, f"Query did not use idx_obs_audio_spans_skill_ts:\n{sql}\nPlan: {plan}"
                assert "USE TEMP B-TREE" not in plan, f"Unexpected TEMP B-TREE for:\n{sql}\nPlan: {plan}"

    @pytest.mark.requires_macos
    def test_v90_review_drills_partial_indexes_hit_explain_query_plan(self, tmp_path: Path) -> None:
        db_path = tmp_path / "v90_review_drills_plans.db"
        init_db(db_path, timeout=15.0)
        run_cli_json("practice-logs", raw_input="", db_path=db_path)

        v90_checks = [
            (
                "SELECT id, sort_order, review_status FROM review_drills "
                "WHERE log_id = 1 ORDER BY sort_order ASC, id ASC;",
                "idx_review_drills_log",
                False,
            ),
            (
                "SELECT log_id, COUNT(*), COALESCE(SUM(CASE WHEN review_status = 'passed' THEN 1 ELSE 0 END), 0) "
                "FROM review_drills WHERE log_id IS NOT NULL AND skill = 'listening' GROUP BY log_id;",
                "idx_review_drills_counts_cover",
                True,
            ),
            (
                "SELECT id, sort_order, review_status FROM review_drills "
                "WHERE writing_submission_id = 1 ORDER BY sort_order ASC, id ASC;",
                "idx_review_drills_writing_cover",
                True,
            ),
            (
                "SELECT writing_submission_id, COUNT(*), "
                "COALESCE(SUM(CASE WHEN review_status = 'passed' THEN 1 ELSE 0 END), 0), "
                "COALESCE(SUM(CASE WHEN review_status = 'submitted' THEN 1 ELSE 0 END), 0) "
                "FROM review_drills WHERE writing_submission_id IS NOT NULL GROUP BY writing_submission_id;",
                "idx_review_drills_writing_cover",
                True,
            ),
            (
                "SELECT id, sort_order, review_status FROM review_drills "
                "WHERE speaking_session_id = 1 ORDER BY sort_order ASC, id ASC;",
                "idx_review_drills_speaking_cover",
                True,
            ),
            (
                "SELECT speaking_session_id, COUNT(*), "
                "COALESCE(SUM(CASE WHEN review_status = 'passed' THEN 1 ELSE 0 END), 0), "
                "COALESCE(SUM(CASE WHEN review_status = 'submitted' THEN 1 ELSE 0 END), 0) "
                "FROM review_drills WHERE speaking_session_id IS NOT NULL GROUP BY speaking_session_id;",
                "idx_review_drills_speaking_cover",
                True,
            ),
            (
                "SELECT id FROM review_drills WHERE question_item_id = 10;",
                "idx_review_drills_qitem",
                False,
            ),
            (
                "SELECT id FROM review_drills WHERE speaking_turn_id = 20;",
                "idx_review_drills_sturn",
                False,
            ),
        ]
        with open_conn(db_path) as conn:
            existing_indexes = {
                r[0]
                for r in conn.execute(
                    "SELECT name FROM sqlite_master WHERE type = 'index' AND name NOT LIKE 'sqlite_%';"
                ).fetchall()
            }
            assert "idx_review_drills_writing" not in existing_indexes
            assert "idx_review_drills_speaking" not in existing_indexes
            for sql, expected_index, require_covering in v90_checks:
                assert expected_index in existing_indexes, f"Missing v9.0 index: {expected_index}"
                joined = " | ".join(r[3] for r in conn.execute("EXPLAIN QUERY PLAN " + sql).fetchall())
                assert expected_index in joined, f"Query did not use {expected_index}: {sql}\nPlan: {joined}"
                if require_covering:
                    assert f"COVERING INDEX {expected_index}" in joined, (
                        f"Query did not use covering index {expected_index}: {sql}\nPlan: {joined}"
                    )
                assert "USE TEMP B-TREE" not in joined, f"Unexpected TEMP B-TREE for: {sql}\nPlan: {joined}"

    @staticmethod
    def _seed_v14_legacy_review_drill_indexes_db(db_path: Path, drills_per_skill: int) -> None:
        init_db(db_path, timeout=15.0)
        statuses = ("pending", "submitted", "passed", "retry")
        payload_blob = json.dumps({"prompt": "Rewrite the paragraph with cohesive devices. " * 24})
        explanation_blob = "Detailed model rewrite explanation and lexical notes. " * 16
        with open_conn(db_path) as conn:
            conn.execute("DROP INDEX IF EXISTS idx_review_drills_writing_cover;")
            conn.execute("DROP INDEX IF EXISTS idx_review_drills_speaking_cover;")
            conn.execute(
                "CREATE INDEX idx_review_drills_writing "
                "ON review_drills(writing_submission_id, sort_order, id) WHERE writing_submission_id IS NOT NULL;"
            )
            conn.execute(
                "CREATE INDEX idx_review_drills_speaking "
                "ON review_drills(speaking_session_id, sort_order, id) WHERE speaking_session_id IS NOT NULL;"
            )
            parent_count = max(1, min(40, drills_per_skill))
            writing_ids = [
                int(conn.execute(
                    "INSERT INTO writing_submissions (practiced_date, task_type, prompt_text, essay_text, word_count) "
                    "VALUES ('2026-12-01', 'task2', 'Prompt', 'Essay text', 260);"
                ).lastrowid)
                for _ in range(parent_count)
            ]
            speaking_ids = [
                int(conn.execute(
                    "INSERT INTO speaking_sessions (practiced_date, topic_title) VALUES ('2026-12-01', 'Topic');"
                ).lastrowid)
                for _ in range(parent_count)
            ]
            conn.executemany(
                "INSERT INTO review_drills "
                "(skill, writing_submission_id, sort_order, payload_json, explanation, review_status) "
                "VALUES ('writing', ?, ?, ?, ?, ?);",
                [
                    (writing_ids[i % parent_count], i, payload_blob, explanation_blob, statuses[i % len(statuses)])
                    for i in range(drills_per_skill)
                ],
            )
            conn.executemany(
                "INSERT INTO review_drills "
                "(skill, speaking_session_id, sort_order, payload_json, explanation, review_status) "
                "VALUES ('speaking', ?, ?, ?, ?, ?);",
                [
                    (speaking_ids[i % parent_count], i, payload_blob, explanation_blob, statuses[i % len(statuses)])
                    for i in range(drills_per_skill)
                ],
            )
            conn.commit()

    def test_v14_upgrade_replaces_legacy_review_drill_indexes_via_python_and_improves_latency(
        self, tmp_path: Path
    ) -> None:
        db_path = tmp_path / "v14_legacy_review_drills_py.db"
        self._seed_v14_legacy_review_drill_indexes_db(db_path, drills_per_skill=4000)

        writing_sql = (
            "SELECT writing_submission_id, COUNT(*), "
            "COALESCE(SUM(CASE WHEN review_status = 'passed' THEN 1 ELSE 0 END), 0), "
            "COALESCE(SUM(CASE WHEN review_status = 'submitted' THEN 1 ELSE 0 END), 0) "
            "FROM review_drills WHERE writing_submission_id IS NOT NULL GROUP BY writing_submission_id;"
        )
        speaking_sql = (
            "SELECT speaking_session_id, COUNT(*), "
            "COALESCE(SUM(CASE WHEN review_status = 'passed' THEN 1 ELSE 0 END), 0), "
            "COALESCE(SUM(CASE WHEN review_status = 'submitted' THEN 1 ELSE 0 END), 0) "
            "FROM review_drills WHERE speaking_session_id IS NOT NULL GROUP BY speaking_session_id;"
        )

        def measure_ms(conn: Any, sql: str, runs: int = 7) -> tuple[float, list[tuple[Any, ...]]]:
            rows = conn.execute(sql).fetchall()
            samples: list[float] = []
            for _ in range(runs):
                t0 = time.perf_counter()
                rows = conn.execute(sql).fetchall()
                samples.append((time.perf_counter() - t0) * 1000.0)
            return statistics.median(samples), rows

        with open_conn(db_path) as conn:
            before_indexes = {
                r[0]
                for r in conn.execute(
                    "SELECT name FROM sqlite_master WHERE type = 'index' AND name NOT LIKE 'sqlite_%';"
                ).fetchall()
            }
            assert "idx_review_drills_writing" in before_indexes
            assert "idx_review_drills_speaking" in before_indexes
            assert "idx_review_drills_writing_cover" not in before_indexes
            assert "idx_review_drills_speaking_cover" not in before_indexes

            before_writing_plan = " | ".join(r[3] for r in conn.execute("EXPLAIN QUERY PLAN " + writing_sql).fetchall())
            before_speaking_plan = " | ".join(r[3] for r in conn.execute("EXPLAIN QUERY PLAN " + speaking_sql).fetchall())
            assert "idx_review_drills_writing" in before_writing_plan
            assert "COVERING INDEX" not in before_writing_plan
            assert "idx_review_drills_speaking" in before_speaking_plan
            assert "COVERING INDEX" not in before_speaking_plan

            before_writing_ms, before_writing_rows = measure_ms(conn, writing_sql)
            before_speaking_ms, before_speaking_rows = measure_ms(conn, speaking_sql)

        init_db(db_path, timeout=15.0)

        with open_conn(db_path) as conn:
            assert conn.execute("PRAGMA user_version;").fetchone() == (1500,)
            assert conn.execute("SELECT value FROM settings WHERE key = 'schema_version';").fetchone() == ("15.0",)
            after_indexes = {
                r[0]
                for r in conn.execute(
                    "SELECT name FROM sqlite_master WHERE type = 'index' AND name NOT LIKE 'sqlite_%';"
                ).fetchall()
            }
            assert len(after_indexes) == 69
            assert "idx_review_drills_writing" not in after_indexes
            assert "idx_review_drills_speaking" not in after_indexes
            assert "idx_review_drills_writing_cover" in after_indexes
            assert "idx_review_drills_speaking_cover" in after_indexes

            after_writing_plan = " | ".join(r[3] for r in conn.execute("EXPLAIN QUERY PLAN " + writing_sql).fetchall())
            after_speaking_plan = " | ".join(r[3] for r in conn.execute("EXPLAIN QUERY PLAN " + speaking_sql).fetchall())
            assert "COVERING INDEX idx_review_drills_writing_cover" in after_writing_plan, after_writing_plan
            assert "USE TEMP B-TREE" not in after_writing_plan, after_writing_plan
            assert "COVERING INDEX idx_review_drills_speaking_cover" in after_speaking_plan, after_speaking_plan
            assert "USE TEMP B-TREE" not in after_speaking_plan, after_speaking_plan

            after_writing_ms, after_writing_rows = measure_ms(conn, writing_sql)
            after_speaking_ms, after_speaking_rows = measure_ms(conn, speaking_sql)

        assert after_writing_rows == before_writing_rows
        assert after_speaking_rows == before_speaking_rows
        assert after_writing_ms < before_writing_ms, (
            f"Expected covering index speedup for writing progress query: before={before_writing_ms:.3f}ms, after={after_writing_ms:.3f}ms"
        )
        assert after_speaking_ms < before_speaking_ms, (
            f"Expected covering index speedup for speaking progress query: before={before_speaking_ms:.3f}ms, after={after_speaking_ms:.3f}ms"
        )

    @pytest.mark.requires_macos
    def test_v14_upgrade_replaces_legacy_review_drill_indexes_via_swift_database_manager(
        self, tmp_path: Path
    ) -> None:
        db_path = tmp_path / "v14_legacy_review_drills_swift.db"
        self._seed_v14_legacy_review_drill_indexes_db(db_path, drills_per_skill=80)

        probe_code = r"""
import Foundation
import IELTSData

let db = try DatabaseManager(path: CommandLine.arguments[1])
let writingMap = try db.fetchReviewDrillProgressMap(skill: .writing)
let speakingMap = try db.fetchReviewDrillProgressMap(skill: .speaking)
let payload: [String: Int] = [
    "writingTotal": writingMap.values.reduce(0) { $0 + $1.totalCount },
    "writingPassed": writingMap.values.reduce(0) { $0 + $1.passedCount },
    "writingSubmitted": writingMap.values.reduce(0) { $0 + $1.submittedCount },
    "speakingTotal": speakingMap.values.reduce(0) { $0 + $1.totalCount },
    "speakingPassed": speakingMap.values.reduce(0) { $0 + $1.passedCount },
    "speakingSubmitted": speakingMap.values.reduce(0) { $0 + $1.submittedCount },
]
let data = try JSONSerialization.data(withJSONObject: payload, options: [.sortedKeys])
print(String(data: data, encoding: .utf8)!)
"""
        result = _run_swift_data_probe(tmp_path, "v14_drill_cover_upgrade", probe_code, extra_args=[str(db_path)])
        assert result == {
            "speakingPassed": 20,
            "speakingSubmitted": 20,
            "speakingTotal": 80,
            "writingPassed": 20,
            "writingSubmitted": 20,
            "writingTotal": 80,
        }

        with open_conn(db_path) as conn:
            assert conn.execute("PRAGMA user_version;").fetchone() == (1500,)
            indexes = {
                r[0]
                for r in conn.execute(
                    "SELECT name FROM sqlite_master WHERE type = 'index' AND name NOT LIKE 'sqlite_%';"
                ).fetchall()
            }
            assert len(indexes) == 69
            assert "idx_review_drills_writing" not in indexes
            assert "idx_review_drills_speaking" not in indexes
            assert "idx_review_drills_writing_cover" in indexes
            assert "idx_review_drills_speaking_cover" in indexes
            for col, idx_name in (
                ("writing_submission_id", "idx_review_drills_writing_cover"),
                ("speaking_session_id", "idx_review_drills_speaking_cover"),
            ):
                plan = " | ".join(
                    r[3]
                    for r in conn.execute(
                        f"EXPLAIN QUERY PLAN SELECT {col}, COUNT(*), "
                        "COALESCE(SUM(CASE WHEN review_status = 'passed' THEN 1 ELSE 0 END), 0), "
                        "COALESCE(SUM(CASE WHEN review_status = 'submitted' THEN 1 ELSE 0 END), 0) "
                        f"FROM review_drills WHERE {col} IS NOT NULL GROUP BY {col};"
                    ).fetchall()
                )
                assert f"COVERING INDEX {idx_name}" in plan, plan
                assert "USE TEMP B-TREE" not in plan, plan

@pytest.mark.requires_macos
class TestStage3RuntimeSpeedupsAndParity:
    def test_dictionary_writing_clips_priority_sort_format_band_and_attachment_store(self, tmp_path: Path) -> None:
        db_path = tmp_path / "runtime_stage3.db"
        init_db(db_path, timeout=15.0)
        probe_code = r"""
import Foundation
import AppKit
import IELTSData
func measureUs(_ runs: Int, setup: () -> Void = {}, _ body: () throws -> Void) rethrows -> Double {
    var total: UInt64 = 0
    for _ in 0..<runs {
        setup()
        let t0 = DispatchTime.now().uptimeNanoseconds
        try body()
        total &+= (DispatchTime.now().uptimeNanoseconds - t0)
    }
    return Double(total) / Double(runs) / 1000.0
}
let db = try DatabaseManager(path: CommandLine.arguments[1])

let synthBilingual = "give | BrE /ɡɪv/, AmE /ɡɪv/ | A. transitive verb ① 给；交给；赠送 ▸ to give sb sth 给某人某物 "
    + "② 举办；举行 ▸ to give a lecture 发表演讲 B. intransitive verb ① 弯曲；坍塌 "
    + String(repeating: "▸ sample usage sentence illustrating idiomatic context and nuances. ", count: 40)
    + "give away transitive verb ① 赠送；分发 ② 泄露秘密 give in intransitive verb ① 屈服；让步 "
    + "give up | BrE /ɡɪv ʌp/, AmE /ɡɪv ʌp/ | A. transitive verb ① 放弃；戒除 ▸ She gave up smoking last year. "
    + "B. intransitive verb ① 认输；投降 give way intransitive verb ① 让路；倒塌"
let parsedPhrasal = LocalDictionaryFormatter.parse(
    definition: synthBilingual,
    queriedTerm: "give up",
    preferredAccent: .british
)
let phrasalOk = parsedPhrasal?.headword.lowercased() == "give up"
    && parsedPhrasal?.format == "oxford_bilingual"
    && parsedPhrasal?.sections.count == 2
    && parsedPhrasal?.sections.first?.isPromotedMatch == true
    && parsedPhrasal?.sections.first?.senses.first?.definition.contains("放弃") == true
    && !(parsedPhrasal?.sections.last?.senses.last?.definition.contains("让路") ?? true)

let parsedNFD = LocalDictionaryFormatter.parse(
    definition: "cafe\u{0301} | BrE /ˈkæfeɪ/, AmE /kæˈfeɪ/ | noun ① 咖啡馆 ▸ a sidewalk cafe\u{0301}",
    queriedTerm: "café"
)
let nfdOk = parsedNFD?.headword == "café" && parsedNFD?.rawText.contains("café") == true

let noadDef = "give verb 1 freely transfer the possession of. PHRASAL VERBS give in cease fighting or arguing: "
    + "he reluctantly gave in to the pressure. give up cease making an effort; resign oneself to failure: "
    + "she gave up after three attempts."
let parsedNOAD = LocalDictionaryFormatter.parse(definition: noadDef, queriedTerm: "give up")
let noadOk = parsedNOAD?.headword.lowercased() == "give up"
    && parsedNOAD?.sections.first?.isPromotedMatch == true
let dictUs = measureUs(100) {
    _ = LocalDictionaryFormatter.parse(
        definition: synthBilingual,
        queriedTerm: "give up",
        preferredAccent: .british
    )
}

let sub1 = WritingSubmission(
    id: 1,
    practicedDate: "2026-12-07",
    taskType: .task1,
    testName: "剑16 Test 1 Task 1",
    promptText: "Chart prompt",
    imagePaths: [],
    essayText: "Essay one",
    wordCount: 160,
    durationSec: 900,
    status: .submitted,
    bandOverall: nil,
    trScore: nil,
    ccScore: nil,
    lrScore: nil,
    graScore: nil
)
let writingClipFixtures = [
    ("sharp surge", "There was a sharp surge.", "剑16 Test 1 Task 1"),
    ("legacy match", "A legacy match phrase.", "C16-T1-T1"),
    ("wrong task leak", "Task 2 clip.", "剑16 Test 1 Task 2"),
    ("wrong test leak", "Test 2 clip.", "剑16 Test 2 Task 1"),
]
for (t, ctx, src) in writingClipFixtures {
    _ = try db.upsertStudyClip(selectedText: t, contextSentence: ctx, skill: .writing, sourceTest: src)
}
let wTexts1 = try db.fetchWritingClippedTexts(for: sub1)
let wCold = try measureUs(20, setup: { db.invalidateReadCache() }) {
    _ = try db.fetchWritingClippedTexts(for: sub1)
}
_ = try db.fetchWritingClippedTexts(for: sub1)
let wHot = try measureUs(500) {
    _ = try db.fetchWritingClippedTexts(for: sub1)
}
_ = try db.upsertStudyClip(
    selectedText: "steady plateau",
    contextSentence: "A steady plateau followed.",
    skill: .writing,
    sourceTest: "剑16 Test 1 Task 1"
)
let wTexts2 = try db.fetchWritingClippedTexts(for: sub1)
let writingClipsOk = Set(wTexts1) == Set(["sharp surge", "legacy match"])
    && Set(wTexts2) == Set(["sharp surge", "legacy match", "steady plateau"])

_ = try db.upsertStudyClip(
    selectedText: "p_low", contextSentence: "p_low clip.", priority: .low,
    skill: .reading, sourceTest: "剑18 Test 1 Passage 1"
)
_ = try db.upsertStudyClip(
    selectedText: "p_unrated", contextSentence: "p_unrated clip.", priority: .unrated,
    skill: .reading, sourceTest: "剑18 Test 1 Passage 1"
)
_ = try db.upsertStudyClip(
    selectedText: "p_med", contextSentence: "p_med clip.", priority: .medium,
    skill: .reading, sourceTest: "剑18 Test 1 Passage 1"
)
_ = try db.upsertStudyClip(
    selectedText: "p_high", contextSentence: "p_high clip.", priority: .high,
    skill: .reading, sourceTest: "剑18 Test 1 Passage 1"
)
let prioAll = try db.fetchStudyClips(
    mastered: .unmastered, filter: .all, priorityFilter: .all, sortOrder: .priorityFirst
)
let prioSortExact = prioAll.clips.map(\.id) == prioAll.clips
    .sorted(by: ClipSortOrder.priorityFirst.areInIncreasingOrder)
    .map(\.id)
let prioHigh = try db.fetchStudyClips(
    mastered: .unmastered, filter: .all, priorityFilter: .high, sortOrder: .priorityFirst
)
let prioHighOk = prioHigh.clips.allSatisfy { $0.priority == .high }
    && prioHigh.clips.contains { $0.selectedText == "p_high" }
    && prioHigh.totalCount == prioAll.totalCount
    && !prioHigh.skillSourceGroups.isEmpty

var bandMismatches = 0
let bandSamples = (-500...1000).map { Double($0) / 100.0 }
    + [5.25, 6.25, 6.75, 7.25, 8.25, -0.0, -0.04, 0.04, 1e14, 1e18]
for v in bandSamples {
    if ReviewRecordHierarchy.formatBand(v) != String(format: "%.1f", v) { bandMismatches += 1 }
}
if ReviewRecordHierarchy.formatBand(.nan) != "—" || ReviewRecordHierarchy.formatBand(.infinity) != "—" {
    bandMismatches += 1
}

let store = db.attachmentStore
let pngData = Data(base64Encoded: "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mP8/x8AAwMCAO+a8L8AAAAASUVORK5CYII=")!
let relPath = try store.saveAttachment(data: pngData, kind: .image, preferredExtension: "png")
let absURL = store.existingFileURL(forRelativePath: relPath)!
let loadedImg = store.loadImage(forRelativePath: relPath)
let hitBefore = store.cachedImage(forRelativePath: relPath) != nil && store.cachedImage(at: absURL) != nil
try FileManager.default.removeItem(at: absURL)
let hitNoStat = store.cachedImage(forRelativePath: relPath) != nil && store.cachedImage(at: absURL) != nil
let epochBefore = AttachmentStore.currentMutationEpoch
store.purgeMemoryCaches()
let missAfter = store.cachedImage(forRelativePath: relPath) == nil && store.cachedImage(at: absURL) == nil
let epochBumped = AttachmentStore.currentMutationEpoch != epochBefore
let relPath2 = try store.saveAttachment(data: pngData, kind: .image, preferredExtension: "png")
_ = store.loadImage(forRelativePath: relPath2)
let hit2Before = store.cachedImage(forRelativePath: relPath2) != nil
AttachmentStore.purgeAllMemoryCaches()
let miss2After = store.cachedImage(forRelativePath: relPath2) == nil

let out: [String: Any] = [
    "phrasal_ok": phrasalOk, "nfd_ok": nfdOk, "noad_ok": noadOk, "dict_us": dictUs,
    "writing_clips_ok": writingClipsOk, "writing_clips_speedup_x": wCold / max(wHot, 0.001),
    "prio_sort_exact": prioSortExact, "prio_high_ok": prioHighOk, "band_mismatches": bandMismatches,
    "loaded_img": loadedImg != nil, "hit_before_delete": hitBefore, "hit_without_stat": hitNoStat,
    "miss_after_purge": missAfter, "epoch_bumped_on_purge": epochBumped, "purge_all_ok": hit2Before && miss2After,
]
print(String(data: try JSONSerialization.data(withJSONObject: out), encoding: .utf8)!)
"""
        res = _run_swift_data_probe(tmp_path, "runtime_stage3_probe", probe_code, [str(db_path)])
        for k in (
            "phrasal_ok", "nfd_ok", "noad_ok", "writing_clips_ok", "prio_sort_exact", "prio_high_ok",
            "loaded_img", "hit_before_delete", "hit_without_stat", "miss_after_purge", "epoch_bumped_on_purge", "purge_all_ok",
        ):
            assert res[k] is True, f"Stage 3 runtime check failed: {k}={res[k]}"
        assert res["dict_us"] < 500.0, f"Expected fast LocalDictionaryFormatter parse (<500 us), got {res['dict_us']:.1f} us"
        assert res["writing_clips_speedup_x"] >= 5.0
        assert res["band_mismatches"] == 0

    def test_cli_clip_list_fast_json_serializer_handles_special_chars_and_sorted_keys(self, tmp_path: Path) -> None:
        db_path = tmp_path / "clip_json_parity.db"
        init_db(db_path, timeout=15.0)
        run_cli_json(
            ["clip-upsert"],
            db_path=db_path,
            payload={
                "selected_text": 'quote "A" / slash \\ back',
                "context_sentence": 'Line 1 "quoted"\nLine 2\twith \\slash/ and 中文.',
                "note": "note\r\nwith\tcontrols",
                "meaning": "释义/说明",
                "priority": "high",
                "skill": "reading",
                "source_test": "剑18 Test 2 Passage 1",
                "source_url": "https://ielts.koolearn.com/read/123?a=1&b=2",
            },
        )
        parsed = run_cli_json(
            ["clip-list", "--db", str(db_path), "--mastered", "unmastered", "--priority", "high", "--sort", "priority_first"],
            db_path=db_path,
            timeout=15.0,
        )
        assert list(parsed.keys()) == ["clips", "skill_source_groups", "total_count"]
        assert parsed["total_count"] == 1 and len(parsed["clips"]) == 1
        clip = parsed["clips"][0]
        assert list(clip.keys()) == sorted(clip.keys())
        assert clip["selected_text"] == 'quote "A" / slash \\ back'
        assert clip["context_sentence"] == 'Line 1 "quoted"\nLine 2\twith \\slash/ and 中文.'
        assert clip["note"] == "note\r\nwith\tcontrols"
        assert clip["meaning"] == "释义/说明"
        assert clip["priority"] == 3
        assert clip["source_url"] == "https://ielts.koolearn.com/read/123?a=1&b=2"
        assert clip["mastered_at"] is None and clip["last_recalled_at"] is None

    def test_wave2_diff_date_and_clip_dedup_cache_parity(self, tmp_path: Path) -> None:
        db_path = tmp_path / "wave2_parity.db"
        init_db(db_path, timeout=15.0)
        probe_code = r"""
import Foundation
import SQLite3
import IELTSData
let dbPath = CommandLine.arguments[1]
let db = try DatabaseManager(path: dbPath)

WritingInlineDiffEngine.clearCache()
let pairs: [(String, String)] = [
    ("In modern societies, many peoples believe that governement funding should increase.",
     "In contemporary societies, many citizens argue that government investment should expand."),
    ("Same sentence with no change.", "Same sentence with no change."),
    ("", "Added only sentence."), ("Removed only sentence.", ""), ("   ", "   "),
    ("Café résumé naïve words", "Café summary experienced words"),
]
var pairParityOk = true
for (orig, rev) in pairs {
    WritingInlineDiffEngine.clearCache()
    let directAttr = WritingInlineDiffEngine.attributedSentence(original: orig, revised: rev)
    WritingInlineDiffEngine.clearCache()
    let segs = WritingInlineDiffEngine.diffSentence(original: orig, revised: rev)
    let cachedAttr = WritingInlineDiffEngine.attributedSentence(original: orig, revised: rev)
    if directAttr != cachedAttr || (orig == rev && !orig.isEmpty && segs.count != 1) {
        pairParityOk = false
    }
}
let fixOrig = "In modern societies, many peoples believe that governement funding for public transports should increase."
let fixes = [
    WritingInlineFix(originalSlice: "peoples", replacement: "citizens", category: .grammar),
    WritingInlineFix(originalSlice: "governement", replacement: "government", category: .spelling),
    WritingInlineFix(originalSlice: "public transports", replacement: "public transit", category: .lexical),
]
WritingInlineDiffEngine.clearCache()
let directFixAttr = WritingInlineDiffEngine.attributedSentence(original: fixOrig, fixes: fixes)
WritingInlineDiffEngine.clearCache()
_ = WritingInlineDiffEngine.diffSegments(original: fixOrig, fixes: fixes)
let fixParityOk = directFixAttr == WritingInlineDiffEngine.attributedSentence(original: fixOrig, fixes: fixes)

let cal = Calendar.current
var dateMismatches = 0
for mo in 1...12 {
    for da in 1...28 {
        var c = DateComponents()
        c.calendar = cal
        c.timeZone = cal.timeZone
        c.year = 2026
        c.month = mo
        c.day = da
        let parsed = DateFormatting.parseISODate(String(format: "2026-%02d-%02d", mo, da), calendar: cal)
        if parsed != cal.date(from: c) { dateMismatches += 1 }
    }
}
var utcCal = Calendar(identifier: .gregorian)
utcCal.timeZone = TimeZone(secondsFromGMT: 0)!
var uc = DateComponents()
uc.calendar = utcCal
uc.timeZone = utcCal.timeZone
uc.year = 2026
uc.month = 7
uc.day = 15
let utcOk = DateFormatting.parseISODate("2026-07-15", calendar: utcCal) == utcCal.date(from: uc)
let cfg = TargetConfig(returnDate: "2027-03-01")
let refNow = Date(timeIntervalSince1970: 1796601600)
let countdownOk = cfg.countdownDays(from: refNow, calendar: cal) == cfg.countdownDays(from: refNow, calendar: utcCal)
    || cfg.countdownDays(from: refNow, calendar: cal) != nil

let u1 = try db.upsertStudyClip(
    selectedText: "Ubiquitous", contextSentence: "Sensors are Ubiquitous today.",
    note: "n1", skill: .reading, sourceTest: "剑18 Test 1"
)
let u2 = try db.upsertStudyClip(
    selectedText: "ubiquitous", contextSentence: "sensors are ubiquitous today.",
    note: "n2", skill: .reading, sourceTest: "剑18 Test 1"
)
let dedupSameId = u1.inserted && !u2.inserted && u1.id == u2.id && u2.clip.note == "n2"
let deleted = try db.deleteStudyClip(id: u1.id)
let u3 = try db.upsertStudyClip(
    selectedText: "Ubiquitous", contextSentence: "Sensors are Ubiquitous today.",
    note: "n3", skill: .reading, sourceTest: "剑18 Test 1"
)
let reinsertAfterDeleteOk = deleted && u3.inserted && u3.id != u1.id

func runExternalSQL(_ sql: String) -> Int32 {
    var h: OpaquePointer?
    sqlite3_open_v2(dbPath, &h, SQLITE_OPEN_READWRITE, nil)
    let rc = sqlite3_exec(h!, "PRAGMA busy_timeout=5000; " + sql, nil, nil, nil)
    sqlite3_close_v2(h!)
    return rc
}
let rc1 = runExternalSQL(
    "INSERT INTO study_clips (selected_text, context_sentence, note, skill, source_test) "
        + "VALUES ('  ExternalTerm  ', '  External sentence context.  ', 'from_ext', 'listening', 'Ext');"
)
let uExt = try db.upsertStudyClip(
    selectedText: "externalterm", contextSentence: "external sentence context.",
    note: "merged_note", skill: .listening, sourceTest: "Ext"
)
let externalDedupOk = rc1 == SQLITE_OK && !uExt.inserted && uExt.clip.note == "merged_note"

let rc2 = runExternalSQL(
    "INSERT INTO study_clips (selected_text, context_sentence, note, skill, source_test) "
        + "VALUES ('InterveningSettingTerm', 'Intervening setting test sentence.', 'ext_s', 'reading', 'Ext');"
)
try db.updateSetting(key: "intervening_probe_key", value: "v1")
let uExtSet = try db.upsertStudyClip(
    selectedText: "interveningsettingterm", contextSentence: "intervening setting test sentence.",
    note: "merged_after_setting", skill: .reading, sourceTest: "Ext"
)
let externalDedupAfterSettingOk = rc2 == SQLITE_OK
    && !uExtSet.inserted
    && uExtSet.clip.note == "merged_after_setting"

let rc3 = runExternalSQL(
    "INSERT INTO study_clips (selected_text, context_sentence, note, skill, source_test) "
        + "VALUES ('InterveningObsTerm', 'Intervening obs test sentence.', 'ext_o', 'reading', 'Ext');"
)
let obsSample = ObsPerfSampleDraft(
    sessionId: "wave2-test",
    ts: "2026-12-07 13:30:00",
    sampleKind: .stability,
    metricName: "dedup_probe",
    value: 1.0,
    unit: "count"
)
_ = try db.insertObservabilityBatch(ObsBatch(perfSamples: [obsSample]))
let uExtObs = try db.upsertStudyClip(
    selectedText: "interveningobsterm", contextSentence: "intervening obs test sentence.",
    note: "merged_after_obs", skill: .reading, sourceTest: "Ext"
)
let externalDedupAfterObsOk = rc3 == SQLITE_OK && !uExtObs.inserted && uExtObs.clip.note == "merged_after_obs"

_ = try db.fetchDashboardSnapshot()
try db.updateSetting(key: "custom_probe_key", value: "v1")
let nonDashSettingOk = try db.fetchSettings()["custom_probe_key"] == "v1"
try db.updateSetting(key: "stage1_overall", value: "7.0")
let dashSettingInvalidatedOk = try db.fetchDashboardSnapshot().config.stage1Overall == 7.0

let out: [String: Any] = [
    "pair_parity_ok": pairParityOk, "fix_parity_ok": fixParityOk, "date_mismatches": dateMismatches,
    "utc_ok": utcOk, "countdown_ok": countdownOk, "dedup_same_id": dedupSameId,
    "reinsert_after_delete_ok": reinsertAfterDeleteOk, "external_dedup_ok": externalDedupOk,
    "external_dedup_after_setting_ok": externalDedupAfterSettingOk, "external_dedup_after_obs_ok": externalDedupAfterObsOk,
    "non_dash_setting_ok": nonDashSettingOk, "dash_setting_invalidated_ok": dashSettingInvalidatedOk,
]
print(String(data: try JSONSerialization.data(withJSONObject: out), encoding: .utf8)!)
"""
        res = _run_swift_data_probe(tmp_path, "wave2_parity_probe", probe_code, [str(db_path)])
        assert res["date_mismatches"] == 0
        for k in (
            "pair_parity_ok", "fix_parity_ok", "utc_ok", "countdown_ok", "dedup_same_id",
            "reinsert_after_delete_ok", "external_dedup_ok", "external_dedup_after_setting_ok",
            "external_dedup_after_obs_ok", "non_dash_setting_ok", "dash_setting_invalidated_ok",
        ):
            assert res[k] is True, f"Wave2 parity failed: {k}={res[k]}"

    def test_stage3_covering_index_split_dashboard_core_and_fstat_checkpoint_invalidation(
        self, tmp_path: Path
    ) -> None:
        db_path = tmp_path / "stage3_core_fstat.db"
        init_db(db_path, timeout=15.0)
        with open_conn(db_path) as conn:
            conn.executescript(
                """
                INSERT INTO practice_logs (id, practiced_date, skill, test_name, raw_score, band_score)
                VALUES (1, '2026-12-10', 'reading', '剑18 Test 1 Reading', 30, 7.0);
                INSERT INTO question_items (log_id, q_num, part, user_answer, correct_answer, is_correct, is_guessed, auto_error_type, agy_diagnosis)
                VALUES
                    (1, 1, 1, 'FALSE', 'TRUE', 0, 0, 'detail_miss', 'Detailed diagnosis'),
                    (1, 2, 1, 'TRUE', 'TRUE', 1, 1, 'guessed_lucky', '');
                INSERT INTO study_clips (selected_text, context_sentence, note, skill, source_test)
                VALUES ('mitigate', 'Policies mitigate urban flooding.', '缓解', 'reading', '剑18 Test 1 Reading');
                """
            )
            conn.commit()
            plan = " | ".join(
                r[3]
                for r in conn.execute(
                    "EXPLAIN QUERY PLAN "
                    "SELECT log_id, is_correct, is_guessed, agy_error_type, auto_error_type, "
                    "(CASE WHEN TRIM(agy_diagnosis) != '' OR (TRIM(evidence_anchor_json) != '' AND TRIM(evidence_anchor_json) != '{}') THEN 1 ELSE 0 END) "
                    "FROM question_items WHERE is_correct = 0 OR is_guessed = 1;"
                ).fetchall()
            )
            assert "COVERING INDEX idx_qitems_wrong_or_guessed_cover" in plan, f"Missing covering index: {plan}"

        probe_code = """
import Foundation
import IELTSData
import SQLite3

let dbPath = CommandLine.arguments[1]
let db = try DatabaseManager(path: dbPath)
let snap1 = try db.fetchDashboardSnapshot()
let initialTotal = snap1.closedLoop.clipLoop.totalCount

_ = try db.upsertStudyClip(
    selectedText: "resilient", contextSentence: "Coastal cities build resilient wetlands.",
    note: "有韧性的", skill: .reading, sourceTest: "剑18 Test 1 Reading"
)
let snap2 = try db.fetchDashboardSnapshot()
let clipDeltaOk = snap2.closedLoop.clipLoop.totalCount == initialTotal + 1
    && snap2.overallResult.skills.reading == snap1.overallResult.skills.reading

func runExternalSQL(_ sql: String) -> Int32 {
    var ext: OpaquePointer?
    guard sqlite3_open_v2(dbPath, &ext, SQLITE_OPEN_READWRITE, nil) == SQLITE_OK, let h = ext else { return -1 }
    defer { sqlite3_close(h) }
    sqlite3_busy_timeout(h, 5000)
    return sqlite3_exec(h, sql, nil, nil, nil)
}

let rc1 = runExternalSQL("UPDATE settings SET value = '7.5' WHERE key = 'stage1_overall';")
let snap3 = try db.fetchDashboardSnapshot()
let extWalChangeOk = rc1 == SQLITE_OK && snap3.config.stage1Overall == 7.5

let rc2 = runExternalSQL("PRAGMA wal_checkpoint(TRUNCATE); UPDATE settings SET value = '8.0' WHERE key = 'stage1_overall'; PRAGMA wal_checkpoint(TRUNCATE);")
let snap4 = try db.fetchDashboardSnapshot()
let extPostTruncateOk = rc2 == SQLITE_OK && snap4.config.stage1Overall == 8.0

let tokenBefore = db.databaseChangeToken()
let rc3 = runExternalSQL("INSERT INTO study_clips (selected_text, context_sentence, note, skill, source_test) VALUES ('unprecedented', 'Unprecedented urban growth.', '空前的', 'reading', 'Ext');")
let tokenAfter = db.databaseChangeToken()
let tokenChangedOk = rc3 == SQLITE_OK && tokenAfter != tokenBefore

let out: [String: Any] = [
    "clip_delta_ok": clipDeltaOk,
    "ext_wal_change_ok": extWalChangeOk,
    "ext_post_truncate_ok": extPostTruncateOk,
    "token_changed_ok": tokenChangedOk,
]
print(String(data: try JSONSerialization.data(withJSONObject: out), encoding: .utf8)!)
"""
        res = _run_swift_data_probe(tmp_path, "stage3_core_fstat_probe", probe_code, [str(db_path)])
        for k in ("clip_delta_ok", "ext_wal_change_ok", "ext_post_truncate_ok", "token_changed_ok"):
            assert res[k] is True, f"Stage3 core/fstat probe failed: {k}={res[k]}"

    def test_stage3_fast_hash_bounds_dst_rollover_and_external_write_stamp_order(
        self, tmp_path: Path
    ) -> None:
        repo_root = Path(__file__).resolve().parents[1]
        util_src = (repo_root / "app" / "Sources" / "Data" / "DataDomainUtilities.swift").read_text(encoding="utf-8")
        assert "fromByteOffset: (n - 8) >> 1" in util_src
        assert "fromByteOffset: n >> 1" not in util_src

        pool_src = (repo_root / "app" / "Sources" / "Data" / "DatabaseManager+ConnectionPool.swift").read_text(encoding="utf-8")
        esw_start = pool_src.index("private func executeSerializedWrite<T>(")
        esw_end = pool_src.index("internal func ensureVersionProbeLocked()", esw_start)
        esw_body = pool_src[esw_start:esw_end]
        p_stamp = esw_body.index("let stampBefore = probeExternalFileStampLocked()")
        p_probe = esw_body.index("try probeConn.queryDataVersion()")
        p_writer = esw_body.index("writerDV = try conn.queryDataVersion()")
        assert p_stamp < p_probe < p_writer

        ref_start = pool_src.index("internal func refreshExternalDataVersionIfNeeded(")
        ref_end = pool_src.index("public func databaseChangeToken() -> String", ref_start)
        ref_body = pool_src[ref_start:ref_end]
        assert ref_body.index("let stampBefore = probeExternalFileStampLocked()") < ref_body.index("currentDV = try probeConn.queryDataVersion()")

        tok_start = pool_src.index("public func databaseChangeToken() -> String")
        tok_end = pool_src.index("public static func hasExternalChange(", tok_start)
        tok_body = pool_src[tok_start:tok_end]
        assert tok_body.index("let stampBefore = probeExternalFileStampLocked()") < tok_body.index("guard let dv = try probeConn.queryDataVersion()")

        probe_code = """
import Darwin
import Foundation
import IELTSData

var hashParityOk = true
WritingInlineDiffEngine.clearCache()
for len in 8...14 {
    let base = String(repeating: "a", count: len - 2) + "bc"
    let s1 = String((base + "XXXXXXXX").prefix(len))
    let s2 = String((base + "YYYYYYYY").prefix(len))
    let r1 = String((base + "11111111").prefix(len))
    let r2 = String((base + "99999999").prefix(len))
    let d1 = WritingInlineDiffEngine.attributedSentence(original: s1, revised: r1)
    let d2 = WritingInlineDiffEngine.attributedSentence(original: s2, revised: r2)
    let f1 = LocalDictionaryFormatter.parse(definition: s1, queriedTerm: s1)
    let f2 = LocalDictionaryFormatter.parse(definition: s2, queriedTerm: s2)
    if d1 != d2 || f1 != f2 { hashParityOk = false }
}

setenv("TZ", "America/Los_Angeles", 1)
tzset()
var cal = Calendar(identifier: .gregorian)
cal.timeZone = TimeZone(identifier: "America/Los_Angeles")!
let dstProbeEpochs: [(Int64, String)] = [
    (1772989200, "2026-03-08"),
    (1772955000, "2026-03-07"),
    (1772962200, "2026-03-08"),
    (1772965800, "2026-03-08"),
    (1773039599, "2026-03-08"),
    (1773039600, "2026-03-09"),
    (1793518200, "2026-11-01"),
    (1793514600, "2026-10-31"),
    (1793556000, "2026-11-01"),
    (1793606399, "2026-11-01"),
    (1793606400, "2026-11-02"),
]
var dstMismatches: [String] = []
for (epoch, expected) in dstProbeEpochs {
    let dt = Date(timeIntervalSince1970: Double(epoch))
    let got = DateFormatting.todayISODate(date: dt)
    let comps = cal.dateComponents([.year, .month, .day], from: dt)
    let calYMD = String(format: "%04d-%02d-%02d", comps.year ?? 0, comps.month ?? 0, comps.day ?? 0)
    if got != expected || got != calYMD {
        dstMismatches.append("\\(epoch): got=\\(got) expected=\\(expected) cal=\\(calYMD)")
    }
}

let out: [String: Any] = [
    "hash_parity_ok": hashParityOk,
    "dst_mismatches": dstMismatches,
]
print(String(data: try JSONSerialization.data(withJSONObject: out), encoding: .utf8)!)
"""
        res = _run_swift_data_probe(tmp_path, "stage3_hash_dst_probe", probe_code, [])
        assert res["hash_parity_ok"] is True
        assert res["dst_mismatches"] == [], f"DST localYMD mismatches: {res['dst_mismatches']}"

    def test_stage2_db_observability_wiring_and_unified_canonical_identity(
        self, tmp_path: Path
    ) -> None:
        repo_root = Path(__file__).resolve().parents[1]
        db_src = "\n".join(
            p.read_text(encoding="utf-8")
            for p in sorted((repo_root / "app" / "Sources" / "Data").glob("DatabaseManager*.swift"))
        )
        auditor_src = (repo_root / "app" / "Sources" / "Data" / "CaptureQualityAuditor.swift").read_text(encoding="utf-8")
        assert "CaptureDedupIdentity" not in db_src
        assert "CaptureCanonicalIdentity." in db_src
        assert "public struct CaptureCanonicalIdentity" in auditor_src
        assert "ObsQueryRuntimeTracker.shared.recordPreparedStatement" in db_src
        assert "ObsQueryRuntimeTracker.shared.recordReadCache" in db_src
        assert "ObsQueryRuntimeTracker.shared.recordQuery" in db_src
        assert "ObsQueryRuntimeTracker.shared.recordTransaction" in db_src

        db_path = tmp_path / "stage2_obs_wiring.db"
        init_db(db_path, timeout=15.0)

        probe_code = """
import Foundation
import IELTSData

let dbPath = CommandLine.arguments[1]
let db = try DatabaseManager(path: dbPath)
ObsQueryRuntimeTracker.shared.reset()

_ = try db.fetchDashboardSnapshot()
_ = try db.fetchDashboardSnapshot()
_ = try db.fetchStudyClips(mastered: .all, filter: .all)
_ = try db.fetchStudyClips(mastered: .all, filter: .all)
_ = try db.upsertStudyClip(
    selectedText: "coherent", contextSentence: "A coherent argument persuades the reader.",
    note: "连贯的", skill: .writing, sourceTest: "剑18 Test 1 Writing"
)
_ = try db.fetchStudyClips(mastered: .all, filter: .all)
_ = try db.fetchStudyClips(mastered: .all, filter: .all)

let snap = ObsQueryRuntimeTracker.shared.snapshot()
let cacheByName = Dictionary(uniqueKeysWithValues: snap.caches.map { ($0.cache_name, $0) })
let stmt = cacheByName["prepared_statement"]
let read = cacheByName["read_cache"]

let out: [String: Any] = [
    "total_queries": snap.total_queries,
    "total_transactions": snap.total_transactions,
    "stmt_hits": stmt?.hits ?? 0,
    "stmt_misses": stmt?.misses ?? 0,
    "read_hits": read?.hits ?? 0,
    "read_misses": read?.misses ?? 0,
]
print(String(data: try JSONSerialization.data(withJSONObject: out), encoding: .utf8)!)
"""
        res = _run_swift_data_probe(tmp_path, "stage2_db_obs_probe", probe_code, [str(db_path)])
        assert res["total_queries"] > 0
        assert res["total_transactions"] >= 1
        assert res["stmt_hits"] > 0 and res["stmt_misses"] > 0
        assert res["read_hits"] >= 3 and res["read_misses"] >= 3


class TestSpeakingAudioTakesWriteOptimization:
    def test_speaking_audio_takes_active_indexes_eliminate_temp_btree_and_reduce_write_lock_latency(
        self, tmp_path: Path
    ) -> None:
        db_path = tmp_path / "speaking_audio_takes_perf.db"
        init_db(db_path, timeout=15.0)

        audio_dir = tmp_path / "attachments" / "audio"
        audio_dir.mkdir(parents=True, exist_ok=True)
        sample_audio = audio_dir / "bench_take.m4a"
        sample_audio.write_bytes(b"M" * 4096)
        expected_size = sample_audio.stat().st_size

        turn_active_sql = (
            "SELECT id, audio_local_path FROM speaking_audio_takes "
            "WHERE speaking_turn_id = ? AND review_drill_id IS NULL AND source_kind = ? AND is_active = 1 "
            "ORDER BY id DESC LIMIT 1;"
        )
        drill_active_sql = (
            "SELECT id, audio_local_path FROM speaking_audio_takes "
            "WHERE review_drill_id = ? AND source_kind = ? AND is_active = 1 "
            "ORDER BY id DESC LIMIT 1;"
        )
        turn_max_sql = (
            "SELECT COALESCE(MAX(take_index), 0) FROM speaking_audio_takes "
            "WHERE speaking_turn_id = ? AND review_drill_id IS NULL AND source_kind = ?;"
        )
        drill_max_sql = (
            "SELECT COALESCE(MAX(take_index), 0) FROM speaking_audio_takes "
            "WHERE review_drill_id = ? AND source_kind = ?;"
        )
        insert_sql = (
            "INSERT INTO speaking_audio_takes ("
            "created_at, obs_session_id, speaking_session_id, speaking_turn_id, review_drill_id, "
            "source_kind, take_index, run_id, is_active, superseded_by_take_id, "
            "audio_local_path, audio_url, audio_sha256, audio_bytes, duration_sec, "
            "sample_rate, channel_count, transcript, agy_feedback, review_status"
            ") VALUES ("
            "datetime('now', 'localtime'), '', ?, ?, ?, ?, ?, '', 1, NULL, "
            "?, '', '', ?, 12.5, NULL, NULL, '', '', ''"
            ");"
        )
        turn_deactivate_sql = (
            "UPDATE speaking_audio_takes SET is_active = 0, superseded_by_take_id = ? "
            "WHERE speaking_turn_id = ? AND review_drill_id IS NULL AND source_kind = ? AND is_active = 1 AND id != ?;"
        )
        drill_deactivate_sql = (
            "UPDATE speaking_audio_takes SET is_active = 0, superseded_by_take_id = ? "
            "WHERE review_drill_id = ? AND source_kind = ? AND is_active = 1 AND id != ?;"
        )

        # Seed a realistic history of speaking_audio_takes so SQLite must sort/scan without the active indexes
        with open_conn(db_path) as conn:
            sid = int(conn.execute(
                "INSERT INTO speaking_sessions (practiced_date, topic_title, part_scope, status) "
                "VALUES ('2026-12-01', 'Perf Topic', 'full', 'recorded');"
            ).lastrowid)
            turn_ids = [
                int(conn.execute(
                    "INSERT INTO speaking_turns (session_id, part, turn_order, source_question_key, examiner_question) "
                    "VALUES (?, 1, ?, ?, ?);",
                    (sid, i + 1, f"q_{i + 1}", f"Question {i + 1}"),
                ).lastrowid)
                for i in range(20)
            ]
            drill_ids = [
                int(conn.execute(
                    "INSERT INTO review_drills (skill, speaking_session_id, speaking_turn_id, sort_order, payload_json, explanation, review_status) "
                    "VALUES ('speaking', ?, ?, ?, '{}', '', 'pending');",
                    (sid, turn_ids[i], i + 1),
                ).lastrowid)
                for i in range(20)
            ]
            rows_to_insert = []
            for idx in range(20):
                tid = turn_ids[idx]
                did = drill_ids[idx]
                for take_no in range(1, 301):
                    is_active = 1 if take_no == 300 else 0
                    rows_to_insert.append((
                        sid, tid, None, "koolearn_capture", take_no, is_active,
                        f"attachments/audio/t{idx}_{take_no}.m4a", expected_size,
                    ))
                    rows_to_insert.append((
                        sid, tid, did, "drill_submitted", take_no, is_active,
                        f"attachments/audio/d{idx}_{take_no}.m4a", expected_size,
                    ))
            conn.executemany(
                "INSERT INTO speaking_audio_takes ("
                "created_at, obs_session_id, speaking_session_id, speaking_turn_id, review_drill_id, "
                "source_kind, take_index, run_id, is_active, superseded_by_take_id, "
                "audio_local_path, audio_url, audio_sha256, audio_bytes, duration_sec, "
                "sample_rate, channel_count, transcript, agy_feedback, review_status"
                ") VALUES ("
                "datetime('now', 'localtime'), '', ?, ?, ?, ?, ?, '', ?, NULL, "
                "?, '', '', ?, 10.0, NULL, NULL, '', '', ''"
                ");",
                rows_to_insert,
            )
            conn.commit()

        def run_write_tx_batch(conn: sqlite3.Connection, tag: str) -> float:
            t0 = time.perf_counter()
            conn.execute("BEGIN IMMEDIATE;")
            try:
                for idx in range(20):
                    tid = turn_ids[idx]
                    did = drill_ids[idx]
                    conn.execute(turn_active_sql, (tid, "koolearn_capture")).fetchone()
                    max_t = int(conn.execute(turn_max_sql, (tid, "koolearn_capture")).fetchone()[0])
                    new_tid = int(conn.execute(
                        insert_sql, (sid, tid, None, "koolearn_capture", max_t + 1, f"attachments/audio/{tag}_t{idx}.m4a", expected_size)
                    ).lastrowid)
                    conn.execute(turn_deactivate_sql, (new_tid, tid, "koolearn_capture", new_tid))

                    conn.execute(drill_active_sql, (did, "drill_submitted")).fetchone()
                    max_d = int(conn.execute(drill_max_sql, (did, "drill_submitted")).fetchone()[0])
                    new_did = int(conn.execute(
                        insert_sql, (sid, tid, did, "drill_submitted", max_d + 1, f"attachments/audio/{tag}_d{idx}.m4a", expected_size)
                    ).lastrowid)
                    conn.execute(drill_deactivate_sql, (new_did, did, "drill_submitted", new_did))
                conn.execute("COMMIT;")
            except Exception:
                conn.execute("ROLLBACK;")
                raise
            return (time.perf_counter() - t0) * 1000.0

        # Measure BEFORE: drop the two new active-take indexes
        with open_conn(db_path) as conn:
            conn.execute("DROP INDEX IF EXISTS idx_speaking_audio_takes_turn_active;")
            conn.execute("DROP INDEX IF EXISTS idx_speaking_audio_takes_drill_active;")
            conn.commit()

            before_turn_plan = " | ".join(
                r[3] for r in conn.execute("EXPLAIN QUERY PLAN " + turn_active_sql, (turn_ids[0], "koolearn_capture")).fetchall()
            )
            before_drill_plan = " | ".join(
                r[3] for r in conn.execute("EXPLAIN QUERY PLAN " + drill_active_sql, (drill_ids[0], "drill_submitted")).fetchall()
            )
            assert "USE TEMP B-TREE FOR ORDER BY" in before_turn_plan, before_turn_plan
            assert "USE TEMP B-TREE FOR ORDER BY" in before_drill_plan, before_drill_plan

            before_samples = [run_write_tx_batch(conn, f"before_{run}") for run in range(5)]
            before_median_ms = statistics.median(before_samples)

        # Re-run init_db to automatically create the two new indexes without version bump
        init_db(db_path, timeout=15.0)

        with open_conn(db_path) as conn:
            assert conn.execute("PRAGMA user_version;").fetchone() == (1500,)
            indexes = {
                r[0]
                for r in conn.execute(
                    "SELECT name FROM sqlite_master WHERE type = 'index' AND name NOT LIKE 'sqlite_%';"
                ).fetchall()
            }
            assert "idx_speaking_audio_takes_turn_active" in indexes
            assert "idx_speaking_audio_takes_drill_active" in indexes
            assert "idx_speaking_audio_takes_turn" in indexes
            assert "idx_speaking_audio_takes_drill" in indexes

            after_turn_plan = " | ".join(
                r[3] for r in conn.execute("EXPLAIN QUERY PLAN " + turn_active_sql, (turn_ids[0], "koolearn_capture")).fetchall()
            )
            after_drill_plan = " | ".join(
                r[3] for r in conn.execute("EXPLAIN QUERY PLAN " + drill_active_sql, (drill_ids[0], "drill_submitted")).fetchall()
            )
            assert "idx_speaking_audio_takes_turn_active" in after_turn_plan, after_turn_plan
            assert "USE TEMP B-TREE FOR ORDER BY" not in after_turn_plan, after_turn_plan
            assert "idx_speaking_audio_takes_drill_active" in after_drill_plan, after_drill_plan
            assert "USE TEMP B-TREE FOR ORDER BY" not in after_drill_plan, after_drill_plan

            after_samples = [run_write_tx_batch(conn, f"after_{run}") for run in range(5)]
            after_median_ms = statistics.median(after_samples)

            # Verify active take invariants and audio_bytes match on-disk size
            active_turns = conn.execute(
                "SELECT speaking_turn_id, COUNT(*), MAX(take_index), MAX(audio_bytes) "
                "FROM speaking_audio_takes WHERE review_drill_id IS NULL AND is_active = 1 GROUP BY speaking_turn_id;"
            ).fetchall()
            assert len(active_turns) == 20
            assert all(cnt == 1 and max_idx == 310 and audio_b == expected_size for _, cnt, max_idx, audio_b in active_turns)

            active_drills = conn.execute(
                "SELECT review_drill_id, COUNT(*), MAX(take_index), MAX(audio_bytes) "
                "FROM speaking_audio_takes WHERE review_drill_id IS NOT NULL AND is_active = 1 GROUP BY review_drill_id;"
            ).fetchall()
            assert len(active_drills) == 20
            assert all(cnt == 1 and max_idx == 310 and audio_b == expected_size for _, cnt, max_idx, audio_b in active_drills)

        assert after_median_ms < before_median_ms, (
            f"Expected active-take indexes to reduce write-lock latency: "
            f"before={before_median_ms:.3f}ms, after={after_median_ms:.3f}ms"
        )

    @pytest.mark.requires_macos
    def test_speaking_audio_takes_precomputed_sizes_and_statement_caching_via_swift(
        self, tmp_path: Path
    ) -> None:
        db_path = tmp_path / "speaking_audio_takes_swift.db"
        audio_dir = tmp_path / "attachments" / "audio"
        audio_dir.mkdir(parents=True, exist_ok=True)
        capture_file = audio_dir / "capture_u1.m4a"
        review_user_file = audio_dir / "review_u1.m4a"
        model_file = audio_dir / "model_m1.m4a"
        drill_file = audio_dir / "drill_d1.m4a"
        capture_file.write_bytes(b"A" * 1234)
        review_user_file.write_bytes(b"B" * 2345)
        model_file.write_bytes(b"C" * 3456)
        drill_file.write_bytes(b"D" * 4567)

        probe_code = r'''
import Foundation
import IELTSData

let dbPath = CommandLine.arguments[1]
let db = try DatabaseManager(path: dbPath)
ObsQueryRuntimeTracker.shared.reset()

// 1. saveSpeakingCapture with existing file, duplicated file path across turns, and missing file
let draft = CapturedSpeakingDraft(
    topicTitle: "Audio Take Perf",
    partScope: "part1",
    practicedDate: "2026-12-01",
    questions: [
        CapturedSpeakingQuestionDraft(
            part: 1, turnOrder: 1, sourceQuestionKey: "q1", examinerQuestion: "Q1?",
            userAudioLocalPath: "attachments/audio/capture_u1.m4a", userAudioDurationSec: 12.0, userTranscript: ""
        ),
        CapturedSpeakingQuestionDraft(
            part: 1, turnOrder: 2, sourceQuestionKey: "q2", examinerQuestion: "Q2?",
            userAudioLocalPath: "attachments/audio/capture_u1.m4a", userAudioDurationSec: 12.0, userTranscript: ""
        ),
        CapturedSpeakingQuestionDraft(
            part: 1, turnOrder: 3, sourceQuestionKey: "q3", examinerQuestion: "Q3?",
            userAudioLocalPath: "attachments/audio/missing_audio.m4a", userAudioDurationSec: 8.0, userTranscript: ""
        ),
    ],
    captureFingerprint: "koolearn:speaking:record:991001",
    sourceUrl: "https://ielts.koolearn.com/speak/991001"
)
let sessionId = try db.saveSpeakingCapture(draft)
let turns = try db.fetchSpeakingTurns(sessionId: sessionId)
precondition(turns.count == 3, "Expected 3 turns")

// 2. updateSpeakingReviewWithDrills: update turn 1 with new user audio + model audio, backfill transcript on turn 2, create spoken drill
let reviewUpdateJSON = """
{
  "turns": [
    {
      "turn_id": \(turns[0].id),
      "user_audio_local_path": "attachments/audio/review_u1.m4a",
      "user_audio_duration_sec": 15.0,
      "user_transcript": "Updated transcript 1",
      "model_answer_text": "Model answer 1",
      "model_answer_audio_local_path": "attachments/audio/model_m1.m4a",
      "model_answer_audio_duration_sec": 18.0
    },
    {
      "turn_id": \(turns[1].id),
      "user_transcript": "Backfilled transcript 2"
    }
  ]
}
"""
let reviewUpdate = try JSONDecoder().decode(SpeakingSessionReviewUpdate.self, from: Data(reviewUpdateJSON.utf8))
let drillDraft = ReviewDrillDraft(
    speakingTurnId: turns[0].id,
    sortOrder: 1,
    spokenPayload: SpokenRetellPayload(semanticPointsZh: ["复述要点一"]),
    explanation: "Practice retelling"
)
let (_, syncRes) = try db.updateSpeakingReviewWithDrills(
    sessionId: sessionId,
    update: reviewUpdate,
    drills: [drillDraft],
    strictDrills: false
)
guard let drillId = syncRes?.drills.first?.id else {
    fatalError("Expected synced speaking drill")
}

// 3. submitSpokenReviewDrillRecording (audioBytes: nil -> precomputed before write tx) & gradeReviewDrills
_ = try db.submitSpokenReviewDrillRecording(
    drillID: drillId,
    audioLocalPath: "attachments/audio/drill_d1.m4a",
    audioDurationSec: 11.5
)
_ = try db.gradeReviewDrills(grades: [
    ReviewDrillGradeInput(
        drillId: drillId,
        passed: true,
        userTranscript: "Drill transcript",
        agyFeedback: "Good fluency"
    )
])

let snap = ObsQueryRuntimeTracker.shared.snapshot()
let cacheByName = Dictionary(uniqueKeysWithValues: snap.caches.map { ($0.cache_name, $0) })
let stmt = cacheByName["prepared_statement"]
let out: [String: Any] = [
    "session_id": sessionId,
    "drill_id": drillId,
    "stmt_hits": stmt?.hits ?? 0,
]
print(String(data: try JSONSerialization.data(withJSONObject: out), encoding: .utf8)!)
'''
        res = _run_swift_data_probe(tmp_path, "speaking_audio_takes_swift_probe", probe_code, [str(db_path)])
        assert res["stmt_hits"] > 0

        with open_conn(db_path) as conn:
            # Verify EXPLAIN QUERY PLAN on Swift-initialized DB
            turn_plan = " | ".join(
                r[3] for r in conn.execute(
                    "EXPLAIN QUERY PLAN SELECT id, audio_local_path FROM speaking_audio_takes "
                    "WHERE speaking_turn_id = 1 AND review_drill_id IS NULL AND source_kind = 'koolearn_capture' "
                    "AND is_active = 1 ORDER BY id DESC LIMIT 1;"
                ).fetchall()
            )
            drill_plan = " | ".join(
                r[3] for r in conn.execute(
                    "EXPLAIN QUERY PLAN SELECT id, audio_local_path FROM speaking_audio_takes "
                    "WHERE review_drill_id = 1 AND source_kind = 'drill_submitted' "
                    "AND is_active = 1 ORDER BY id DESC LIMIT 1;"
                ).fetchall()
            )
            assert "idx_speaking_audio_takes_turn_active" in turn_plan, turn_plan
            assert "USE TEMP B-TREE FOR ORDER BY" not in turn_plan, turn_plan
            assert "idx_speaking_audio_takes_drill_active" in drill_plan, drill_plan
            assert "USE TEMP B-TREE FOR ORDER BY" not in drill_plan, drill_plan

            rows = conn.execute(
                "SELECT source_kind, audio_local_path, audio_bytes, is_active, transcript, agy_feedback, review_status "
                "FROM speaking_audio_takes ORDER BY id ASC;"
            ).fetchall()
            by_path = {(r[0], r[1]): r for r in rows}
            assert by_path[("koolearn_capture", "attachments/audio/capture_u1.m4a")][2] == 1234
            assert by_path[("koolearn_capture", "attachments/audio/missing_audio.m4a")][2] is None
            assert by_path[("cli_review_update", "attachments/audio/review_u1.m4a")][2] == 2345
            assert by_path[("model_answer_audio", "attachments/audio/model_m1.m4a")][2] == 3456
            drill_row = by_path[("drill_submitted", "attachments/audio/drill_d1.m4a")]
            assert drill_row[2] == 4567
            assert drill_row[3] == 1
            assert drill_row[4] == "Drill transcript"
            assert drill_row[5] == "Good fluency"
            assert drill_row[6] == "passed"
            # Transcript backfill on turn 2's capture take
            turn2_takes = [r for r in rows if r[0] == "koolearn_capture" and r[1] == "attachments/audio/capture_u1.m4a"]
            assert any(r[4] == "Backfilled transcript 2" for r in turn2_takes)

