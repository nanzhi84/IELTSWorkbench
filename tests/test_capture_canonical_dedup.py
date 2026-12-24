from __future__ import annotations

import hashlib
import json
import os
import sqlite3
from pathlib import Path

import pytest

from conftest import (
    FIXTURES_DIR,
    REPO_ROOT,
    compile_and_run_swift,
    init_db,
    open_conn,
    run_bridge_harness,
    run_cli_json,
)
from test_capture_regressions import _ensure_swift_layer2_binary, _run_layer2_batch

UI_FRAMEWORKS = ("WebKit", "AppKit", "AVFoundation", "SwiftUI")
PROD_DB = REPO_ROOT / "data" / "ielts.db"


def _sha256(path: Path) -> str:
    return hashlib.sha256(path.read_bytes()).hexdigest()


class TestCanonicalTestIdentityAndNonCambridge:
    def test_cross_variant_cambridge_subtitles_non_cambridge_and_cefr_anti_collision(self, tmp_path: Path) -> None:
        swift_code = r"""
import Foundation
import IELTSData

@main
struct CanonicalIdentityProbe {
    static func main() {
        let cam16Variants = [
            "剑16 Test 1 Passage 1",
            "剑桥16 Test 1 Passage 1",
            "剑桥雅思16 Test 1 Passage 1",
            "C16 Test 1 Passage 1",
            "Cambridge 16 Test 1 Passage 1",
            "C16-T1-P1",
            "剑16 T1 Passage 1",
        ]
        for raw in cam16Variants {
            let r = CanonicalTestIdentity.resolveObjective(testName: raw, skill: .reading, totalQuestions: 13)
            precondition(r.canonicalTestKey == "cambridge:16:test:1", "Variant failed testKey: \(raw) -> \(r.canonicalTestKey)")
            precondition(r.canonicalUnitKey == "passage1", "Variant failed unitKey: \(raw) -> \(r.canonicalUnitKey)")
            precondition(r.canonicalTestTitle == "剑16 Test 1", "Variant failed title: \(raw) -> \(String(describing: r.canonicalTestTitle))")
        }

        // Trailing subtitles parsed into `subtitle` (and unitKey fallback) while Part 1 display label stays clean `"Part 1"`
        let spSub1 = CanonicalTestIdentity.resolveSpeaking(
            topicTitle: "剑16 Test 1 Part 1 一起工作/学习的人", partScope: "part1", sourceEntityId: "4179"
        )
        precondition(spSub1.canonicalTestKey == "cambridge:16:test:1")
        precondition(spSub1.canonicalUnitKey == "part1:entity:4179")
        precondition(spSub1.subtitle == "一起工作/学习的人", "Got subtitle: \(String(describing: spSub1.subtitle))")
        precondition(spSub1.unitDisplayLabel == "Part 1", "Got: \(spSub1.unitDisplayLabel)")

        let spSub2 = CanonicalTestIdentity.resolveSpeaking(
            topicTitle: "C21-T1-P1 发型", partScope: "part1", sourceEntityId: "9201"
        )
        precondition(spSub2.canonicalTestKey == "cambridge:21:test:1")
        precondition(spSub2.canonicalUnitKey == "part1:entity:9201")
        precondition(spSub2.subtitle == "发型", "Got subtitle: \(String(describing: spSub2.subtitle))")
        precondition(spSub2.unitDisplayLabel == "Part 1", "Got: \(spSub2.unitDisplayLabel)")

        // Non-Cambridge series get distinct, non-colliding canonical keys
        let zj = CanonicalTestIdentity.resolveObjective(testName: "雅思真经 Test 1 Part 2", skill: .listening, totalQuestions: 10)
        precondition(zj.canonicalTestKey == "custom:真经:test:1" && zj.canonicalUnitKey == "part2")
        let nm = CanonicalTestIdentity.resolveObjective(testName: "新东方模考 1", skill: .listening, totalQuestions: 40)
        precondition(nm.canonicalTestKey == "mock:新东方模考:1" && nm.canonicalUnitKey == "mock")

        // Bare generic titles and CEFR C1/C2 must NEVER falsely collide or map to Cambridge 1/2
        for bare in ["Test 1", "模考 1", "剑16", "C1 Advanced Reading", "C2 Proficiency Listening"] {
            let obj = CanonicalTestIdentity.resolveObjective(testName: bare, skill: .reading, totalQuestions: 13)
            precondition(obj.canonicalTestKey.isEmpty, "Bare/CEFR title must not get canonicalTestKey: \(bare) -> \(obj.canonicalTestKey)")
            precondition(obj.bookNumber == nil || bare == "剑16", "CEFR/bare wrongly got bookNumber: \(bare) -> \(String(describing: obj.bookNumber))")
        }
        print("OK")
    }
}
"""
        out = compile_and_run_swift(
            tmp_path, "canonical_identity_probe", swift_code, modules=("IELTSData",), parse_as_library=True
        )
        assert out.strip() == "OK"


class TestSameSlotDedupRetakeArchiveAndRevisitGuard:
    def test_same_slot_enrichment_retake_archiving_and_new4_archived_revisit_guard(self, tmp_path: Path) -> None:
        db_path = tmp_path / "slot_dedup_archive.db"
        init_db(db_path)

        swift_code = f"""
import Foundation
import IELTSData
import IELTSWeb
import IELTSViews

@main
struct SlotDedupAndArchiveProbe {{
    static func makeItems(prefix: String, guessedFirst: Bool = false) -> [CapturedQuestionDraft] {{
        (1...10).map {{ q in
            CapturedQuestionDraft(
                qNum: q, part: 1, questionType: "gap_fill",
                questionText: "Q\\(q) stem text",
                userAnswer: "\\(prefix)_\\(q)",
                correctAnswer: "ans_\\(q)",
                isCorrect: (q % 2 == 0),
                isGuessed: (q == 2 && guessedFirst)
            )
        }}
    }}

    @MainActor
    static func main() async throws {{
        PracticeAutoCaptureSession.shared.clearAllDismissed()
        let db = try DatabaseManager(path: {json.dumps(str(db_path))})
        let recorder = ObservabilityRecorder(database: db, sessionId: "sess-archive", flushBatchSize: 50, flushIntervalSeconds: 60.0)

        // 1. First Listening Part 1 capture with is_guessed=true on Q2
        let d1 = CapturedObjectiveTestDraft(
            skill: .listening, testName: "剑16 Test 1 Part 1", practicedDate: "2026-12-08",
            rawScore: 5, bandScore: nil, totalQuestions: 10, partBreakdown: ["p1": 5],
            items: makeItems(prefix: "attempt1", guessedFirst: true),
            captureFingerprint: "koolearn:listening:result:11001",
            sourceUrl: "https://liuxue.koolearn.com/ielts/listen/result/?test=11001"
        )
        let id1 = try db.saveCaptureDraft(.objectiveTest(d1))

        // 2. Same answers arriving via a drifted hash / different resultId enriches in-place (0 duplicate rows, is_guessed preserved)
        let d1Drifted = CapturedObjectiveTestDraft(
            skill: .listening, testName: "Cambridge 16 Test 1 Section 1", practicedDate: "2026-12-08",
            rawScore: 5, bandScore: nil, totalQuestions: 10, partBreakdown: ["p1": 5],
            items: makeItems(prefix: "attempt1", guessedFirst: false),
            captureFingerprint: "koolearn:listening:result:11002",
            sourceUrl: "https://ielts.koolearn.com/ielts/listen/analysis/?testResultId=11002",
            materials: [PracticeMaterialDraft(part: 1, title: "Part 1", contentBlocks: [ContentBlock(id: "b1", label: "1", text: "Transcript line")])]
        )
        let id1Enriched = try db.saveCaptureDraft(.objectiveTest(d1Drifted))
        precondition(id1Enriched == id1, "Same-attempt via different resultId must enrich in-place: \\(id1Enriched) vs \\(id1)")
        let itemsAfterEnrich = try db.fetchQuestionItems(logId: id1)
        precondition(itemsAfterEnrich.first(where: {{ $0.qNum == 2 }})?.isGuessed == true, "is_guessed must be preserved during in-place enrichment")

        // 3. Genuine retake with materially different answers + new resultId archives id1 and inserts 1 new active row
        let dRetake = CapturedObjectiveTestDraft(
            skill: .listening, testName: "C16-T1-P1", practicedDate: "2026-12-10",
            rawScore: 8, bandScore: nil, totalQuestions: 10, partBreakdown: ["p1": 8],
            items: (1...10).map {{ q in
                CapturedQuestionDraft(
                    qNum: q, part: 1, questionType: "gap_fill", questionText: "Q\\(q) stem text",
                    userAnswer: "retake_\\(q)", correctAnswer: "ans_\\(q)", isCorrect: (q <= 8), isGuessed: false
                )
            }},
            captureFingerprint: "koolearn:listening:result:11099",
            sourceUrl: "https://liuxue.koolearn.com/ielts/listen/result/?test=11099"
        )
        let id2 = try db.saveCaptureDraft(.objectiveTest(dRetake))
        precondition(id2 != id1, "Genuine retake must create a new active row")

        let activeLogs = try db.fetchPracticeLogs(skill: .listening)
        let allLogs = try db.fetchPracticeLogs(skill: .listening, includeArchived: true)
        precondition(activeLogs.count == 1 && activeLogs[0].id == id2, "Review/active must show strictly 1 active row")
        precondition(allLogs.count == 2 && allLogs.first(where: {{ $0.id == id1 }})?.attemptStatus == .archived, "Prior attempt must be archived")
        let archivedItems = try db.fetchQuestionItems(logId: id1)
        precondition(archivedItems.count == 10 && archivedItems.first(where: {{ $0.qNum == 2 }})?.isGuessed == true, "Archived row must preserve 100% raw answers & is_guessed")
        precondition(archivedItems.first(where: {{ $0.qNum == 1 }})?.userAnswer == "attempt1_1")

        // Review switcher exposes strictly 1 active child under 剑16 Test 1
        let menu = ReviewRecordHierarchy.buildObjectiveMenu(logs: allLogs, skill: .listening, selectedId: id2)
        guard menu.count == 1, case .group(_, let groupItems) = menu[0], groupItems.count == 1,
              case .submenu(_, _, _, _, _, let children) = groupItems[0]
        else {{ preconditionFailure("Unexpected objective switcher hierarchy: \\(menu)") }}
        precondition(children.count == 1)
        if case .item(_, let cTitle, _, _, let cId) = children[0] {{
            precondition(cId == id2 && cTitle == "Part 1")
        }} else {{ preconditionFailure("Expected leaf item") }}

        // 4. NEW-4 Archived-revisit guard: revisiting old archived resultId=11001 returns archived match, zero resurrection, zero duplicate
        let archivedRichness = try db.fetchPersistedCaptureRichness(
            forFingerprint: d1.captureFingerprint, fallbackDraft: .objectiveTest(d1)
        )
        precondition(archivedRichness?.dedupMatchKind == .archivedAttempt && archivedRichness?.isArchivedMatch == true)
        precondition(!PracticeStudioView.shouldPresentAgainstPersisted(archivedRichness, draft: .objectiveTest(d1), attachmentStore: db.attachmentStore))
        let revisitSavedId = try db.saveCaptureDraft(.objectiveTest(d1))
        precondition(revisitSavedId == id1, "Archived revisit save must return archived id without inserting duplicate")
        let afterRevisitActive = try db.fetchPracticeLogs(skill: .listening)
        let afterRevisitAll = try db.fetchPracticeLogs(skill: .listening, includeArchived: true)
        precondition(afterRevisitActive.count == 1)
        precondition(afterRevisitAll.first(where: {{ $0.id == id1 }})?.attemptStatus == .archived)

        // Coordinator suppresses archived revisit with skip_reason=already_persisted_archived
        var presentedCount = 0
        let coord = PracticeAutoCaptureCoordinator()
        coord.configure(
            webController: nil, databaseManager: db, observabilityRecorder: recorder,
            isActive: true, isPresentingSheet: false,
            onPresentDraft: {{ _, _, _ in presentedCount += 1 }}
        )
        coord.handleAutoCaptureDetected(
            draft: .objectiveTest(d1), fingerprint: d1.captureFingerprint,
            runContext: CaptureRunContext(
                runId: "run-archived-revisit", sourceUrl: d1.sourceUrl, pageKind: "listening",
                captureFingerprint: d1.captureFingerprint, triggerSource: "network:objective_result", completenessTier: 3
            )
        )
        try await Task.sleep(nanoseconds: 250_000_000)
        _ = await recorder.flushNow()
        precondition(presentedCount == 0, "Archived revisit must never present capture sheet")
        print("OK:\\(id1):\\(id2)")
    }}
}}
"""
        out = compile_and_run_swift(
            tmp_path,
            "slot_dedup_archive_probe",
            swift_code,
            modules=("IELTSViews", "IELTSWeb", "IELTSData"),
            frameworks=UI_FRAMEWORKS,
            parse_as_library=True,
        ).strip()
        assert out.startswith("OK:"), out
        _, id1_s, id2_s = out.split(":")

        # CoreCLI active-only default vs --include-archived parity
        cli_active = run_cli_json(["practice-logs", "--skill", "listening"], db_path=db_path)
        assert [r["id"] for r in cli_active["logs"]] == [int(id2_s)]
        assert cli_active["logs"][0]["attempt_status"] == "active"
        cli_all = run_cli_json(["practice-logs", "--skill", "listening", "--include-archived"], db_path=db_path)
        assert {r["id"]: r["attempt_status"] for r in cli_all["logs"]} == {int(id1_s): "archived", int(id2_s): "active"}

        with open_conn(db_path) as conn:
            row = conn.execute(
                "SELECT outcome, meta_json FROM obs_capture_runs WHERE run_id = 'run-archived-revisit';"
            ).fetchone()
            assert row is not None and row[0] == "skipped_duplicate"
            assert json.loads(row[1])["skip_reason"] == "already_persisted_archived"


class TestFourSkillCanonicalSlotsAndDashboardNonDoubleCount:
    def test_listening_and_reading_coexistence_non_double_count_and_anti_frankenstein(self, tmp_path: Path) -> None:
        db_path = tmp_path / "objective_coexistence.db"
        init_db(db_path)

        def _insert_log(
            conn: sqlite3.Connection,
            skill: str,
            test_name: str,
            practiced_date: str,
            part_specs: list[tuple[int, int, int]],
            band: float | None,
            canon_test: str,
            canon_unit: str,
        ) -> int:
            raw_sum = sum(r for _, r, _ in part_specs)
            cur = conn.execute(
                """
                INSERT INTO practice_logs (
                    practiced_date, skill, test_name, raw_score, band_score,
                    canonical_test_key, canonical_unit_key, attempt_status
                ) VALUES (?, ?, ?, ?, ?, ?, ?, 'active');
                """,
                (practiced_date, skill, test_name, raw_sum, band, canon_test, canon_unit),
            )
            log_id = int(cur.lastrowid)
            q_num = 1
            for part, correct, total in part_specs:
                for i in range(total):
                    conn.execute(
                        "INSERT INTO question_items (log_id, q_num, part, user_answer, correct_answer, is_correct) "
                        "VALUES (?, ?, ?, 'A', 'A', ?);",
                        (log_id, q_num, part, 1 if i < correct else 0),
                    )
                    q_num += 1
            return log_id

        with open_conn(db_path) as conn:
            # Listening C16 T1: Parts 1-3 BEFORE full mock, full mock on 12-05 (7.5), Part 4 AFTER full mock (12-08) ->
            # anti-Frankenstein MUST keep the full mock (7.5) and NEVER double-count or assemble mixed dates!
            _insert_log(
                conn,
                "listening",
                "剑16 Test 1 Part 1",
                "2026-12-01",
                [(1, 10, 10)],
                None,
                "cambridge:16:test:1",
                "part1",
            )
            _insert_log(
                conn,
                "listening",
                "剑16 Test 1 Part 2",
                "2026-12-02",
                [(2, 10, 10)],
                None,
                "cambridge:16:test:1",
                "part2",
            )
            _insert_log(
                conn,
                "listening",
                "剑16 Test 1 Part 3",
                "2026-12-03",
                [(3, 10, 10)],
                None,
                "cambridge:16:test:1",
                "part3",
            )
            l_full = _insert_log(
                conn,
                "listening",
                "剑16 Test 1",
                "2026-12-05",
                [(1, 8, 10), (2, 8, 10), (3, 8, 10), (4, 8, 10)],
                7.5,
                "cambridge:16:test:1",
                "mock",
            )
            _insert_log(
                conn,
                "listening",
                "剑16 Test 1 Part 4",
                "2026-12-08",
                [(4, 10, 10)],
                None,
                "cambridge:16:test:1",
                "part4",
            )

            # Reading C16 T2: 3 Passages (12-01..12-03) + newer Full Mock (12-06, 8.0) -> strictly 1 official record!
            _insert_log(
                conn,
                "reading",
                "剑16 Test 2 Passage 1",
                "2026-12-01",
                [(1, 10, 13)],
                None,
                "cambridge:16:test:2",
                "passage1",
            )
            _insert_log(
                conn,
                "reading",
                "剑16 Test 2 Passage 2",
                "2026-12-02",
                [(2, 10, 13)],
                None,
                "cambridge:16:test:2",
                "passage2",
            )
            _insert_log(
                conn,
                "reading",
                "剑16 Test 2 Passage 3",
                "2026-12-03",
                [(3, 10, 14)],
                None,
                "cambridge:16:test:2",
                "passage3",
            )
            r_full = _insert_log(
                conn,
                "reading",
                "剑16 Test 2",
                "2026-12-06",
                [(1, 12, 13), (2, 11, 13), (3, 12, 14)],
                8.0,
                "cambridge:16:test:2",
                "mock",
            )
            conn.commit()

        snap = run_cli_json(["dashboard-snapshot"], db_path=db_path)
        assert snap["skills"]["listening"] == pytest.approx(7.5, abs=1e-6)
        assert snap["skills"]["reading"] == pytest.approx(8.0, abs=1e-6)
        assert [(p["skill"], p["log_id"], p["band_score"], p["test_name"]) for p in snap["trend_points"]] == [
            ("listening", l_full, 7.5, "剑16 Test 1"),
            ("reading", r_full, 8.0, "剑16 Test 2"),
        ]

        # Review switcher shows 模考 + Part 1..4 for Listening and 模考 + Passage 1..3 for Reading (strictly unique slots)
        l_sw = run_cli_json(
            ["review-switcher-inspect", "--segment", "listening", "--selected-id", str(l_full)], db_path=db_path
        )
        assert [c["title"] for c in l_sw["nodes"][0]["items"][0]["children"]] == [
            "模考",
            "Part 1",
            "Part 2",
            "Part 3",
            "Part 4",
        ]
        r_sw = run_cli_json(
            ["review-switcher-inspect", "--segment", "reading", "--selected-id", str(r_full)], db_path=db_path
        )
        assert [c["title"] for c in r_sw["nodes"][0]["items"][0]["children"]] == [
            "模考",
            "Passage 1",
            "Passage 2",
            "Passage 3",
        ]

    def test_writing_four_slots_double_fire_quote_drift_degraded_guard_and_graded_lock(self, tmp_path: Path) -> None:
        db_path = tmp_path / "writing_e2e.db"
        init_db(db_path)

        # 1. Real JS Bridge: /write/answer -> fast pushState /write/result with smart quote & em-dash & case drift -> strictly 1 capture & 1 DB row
        essay_answer = (
            "In today's cities -- public transit reduces congestion.\n\n"
            "First, reliable trains encourage commuters to leave private cars at home and cut daily emissions across urban areas.\n\n"
            "In conclusion, sustained investment in affordable transit improves air quality and social mobility."
        )
        essay_result_drifted = (
            "In today’s cities — public transit reduces congestion.\n\n"
            "First, reliable trains encourage commuters to leave private cars at home and cut daily emissions across urban areas.\n\n"
            "In conclusion, sustained investment in affordable transit improves air quality and social mobility."
        )
        js_out = run_bridge_harness(
            {
                "pageUrl": "https://liuxue.koolearn.com/ielts/write/answer/?id=4192",
                "html": (
                    "<html><head><title>剑16 Test 1 Task 2</title></head><body>"
                    "<div class='style_stem-question__a'><p>You should spend about 40 minutes on this task.</p>"
                    "<p>Public transit vs private cars.</p></div>"
                    f"<div class='user-answer-card'><textarea>{essay_answer}</textarea></div></body></html>"
                ),
                "actions": [
                    {
                        "type": "fetch",
                        "method": "POST",
                        "url": "/chuguoapi/ielts/writeModelEssay/saveUserNote",
                        "requestBody": {"questionId": 4192, "content": essay_answer, "status": 1},
                        "responseBody": {"status": 0, "data": True},
                    },
                    {"type": "advance", "ms": 80},
                    {
                        "type": "pushState",
                        "url": "/ielts/write/result/?id=4192",
                        "html": (
                            "<html><head><title>剑16 Test 1 Task 2</title></head><body>"
                            "<div class='style_stem-question__a'><p>You should spend about 40 minutes on this task.</p>"
                            "<p>Public transit vs private cars.</p></div>"
                            f"<div class='style_my-answer-warp__x'><div class='style_text-box__y'><p>{essay_result_drifted}</p></div></div></body></html>"
                        ),
                    },
                    {"type": "checkpoint", "name": "after_push"},
                    {
                        "type": "fetch",
                        "url": "/chuguoapi/ielts/writeModelEssay/getUserNoteList?questionCode=ielts--c16_xz_t1_t2",
                        "responseBody": {
                            "status": 0,
                            "data": {
                                "count": 1,
                                "list": [
                                    {
                                        "id": 77111,
                                        "questionCode": "ielts--c16_xz_t1_t2",
                                        "content": essay_result_drifted,
                                        "status": 1,
                                        "useTime": 1500,
                                        "wordCount": 42,
                                    }
                                ],
                            },
                        },
                    },
                    {"type": "advance", "ms": 2000},
                    {"type": "manualCapture", "name": "result_manual"},
                ],
            }
        )
        assert js_out["checkpoints"]["after_push"]["captureCount"] == 0
        assert len(js_out["autoCaptureCaptures"]) == 1
        auto_msg = js_out["autoCaptureCaptures"][0]["message"]
        manual_payload = js_out["captures"]["result_manual"]
        assert auto_msg["source_fingerprint"].endswith(":task2")
        assert manual_payload["source_fingerprint"] == auto_msg["source_fingerprint"]

        saved_auto = run_cli_json(["save-capture"], payload=auto_msg, db_path=db_path)
        saved_manual = run_cli_json(["save-capture"], payload=manual_payload, db_path=db_path)
        assert saved_auto["id"] == saved_manual["id"]

        # 2. Swift E2E: 4 unique slots (模考·Task 1, 模考·Task 2, Task 1, Task 2), degraded 20-char rejection, graded lock, Dashboard non-double-count
        swift_code = f"""
import Foundation
import IELTSData
import IELTSViews

@main
struct WritingFourSlotsProbe {{
    static func main() throws {{
        let db = try DatabaseManager(path: {json.dumps(str(db_path))})
        let existingT2Id: Int64 = {int(saved_auto["id"])}

        // Degraded 20-char capture MUST NOT overwrite full ungraded essay (nor pass shouldPresentAgainstPersisted)
        let degraded = CapturedWritingDraft(
            taskType: .task2, testName: "剑16 Test 1 Task 2",
            promptText: "Public transit vs private cars.",
            essayText: "Short degraded draft", wordCount: 3, durationSec: 120,
            captureFingerprint: {json.dumps(auto_msg["source_fingerprint"])},
            sourceUrl: "https://liuxue.koolearn.com/ielts/write/result/?id=4192"
        )
        let richBeforeDegraded = try db.fetchPersistedCaptureRichness(
            forFingerprint: degraded.captureFingerprint, fallbackDraft: .writing(degraded)
        )
        precondition(!PracticeStudioView.shouldPresentAgainstPersisted(richBeforeDegraded, draft: .writing(degraded), attachmentStore: db.attachmentStore))
        let degradedId = try db.saveCaptureDraft(.writing(degraded))
        precondition(degradedId == existingT2Id)
        let afterDegraded = try db.fetchWritingSubmission(id: existingT2Id)!
        precondition(afterDegraded.essayText.contains("social mobility"), "Degraded 20-char capture overwrote full essay!")

        // Save standalone Task 1 + Mock Task 1 + Mock Task 2 sharing the same mock testResultId 88001!
        let practiceT1 = CapturedWritingDraft(
            taskType: .task1, testName: "剑16 Test 1 Task 1",
            promptText: "Chart prompt", essayText: "Standalone Task 1 full essay body with sufficient analysis of trends from 1990 to 2020 across regions.",
            wordCount: 165, durationSec: 1100, captureFingerprint: "koolearn:writing:result:71001:task1",
            sourceUrl: "https://liuxue.koolearn.com/ielts/write/result/?id=4191&test=71001"
        )
        let mockT1 = CapturedWritingDraft(
            taskType: .task1, testName: "剑16 Test 1",
            promptText: "Mock chart prompt", essayText: "Mock Task 1 full essay describing comparative energy usage across industrial sectors over three decades.",
            wordCount: 170, durationSec: 1200, captureFingerprint: "koolearn:writing:result:88001:mock:task1",
            sourceUrl: "https://liuxue.koolearn.com/ielts/newmock/analysis/write/?test=88001", isMock: true
        )
        let mockT2 = CapturedWritingDraft(
            taskType: .task2, testName: "剑16 Test 1",
            promptText: "Mock essay prompt", essayText: "Mock Task 2 full essay evaluating government subsidies for renewable infrastructure and public transport networks.",
            wordCount: 265, durationSec: 2300, captureFingerprint: "koolearn:writing:result:88001:mock:task2",
            sourceUrl: "https://liuxue.koolearn.com/ielts/newmock/analysis/write/?test=88001", isMock: true
        )
        let pT1Id = try db.saveCaptureDraft(.writing(practiceT1))
        let mT1Id = try db.saveCaptureDraft(.writing(mockT1))
        let mT2Id = try db.saveCaptureDraft(.writing(mockT2))
        precondition(Set([existingT2Id, pT1Id, mT1Id, mT2Id]).count == 4, "All 4 writing slots must remain distinct active rows!")
        let mT1Row = try db.fetchWritingSubmission(id: mT1Id)!
        precondition(mT1Row.essayText.contains("Mock Task 1"), "Mock Task 2 overwrote Mock Task 1!")

        let allActive = try db.fetchWritingSubmissions()
        precondition(allActive.count == 4)
        let menu = ReviewRecordHierarchy.buildWritingMenu(submissions: allActive, selectedId: mT1Id)
        guard case .group(_, let wGroupItems) = menu[0],
              case .submenu(_, _, _, _, _, let wChildren) = wGroupItems[0]
        else {{ preconditionFailure("Unexpected writing switcher hierarchy") }}
        let childTitles = wChildren.compactMap {{ node -> String? in
            if case .item(_, let title, _, _, _) = node {{ return title }}
            return nil
        }}
        precondition(childTitles == ["模考 · Task 1", "模考 · Task 2", "Task 1", "Task 2"], "Unexpected 4-slot titles: \\(childTitles)")
        print("OK:\\(pT1Id):\\(mT1Id):\\(mT2Id)")
    }}
}}
"""
        out = compile_and_run_swift(
            tmp_path,
            "writing_four_slots_probe",
            swift_code,
            modules=("IELTSViews", "IELTSData"),
            frameworks=UI_FRAMEWORKS,
            parse_as_library=True,
        ).strip()
        assert out.startswith("OK:"), out
        _, pt1_s, mt1_s, mt2_s = out.split(":")
        pt2_id = int(saved_auto["id"])

        # Grade all 4 writing slots -> verify Dashboard counts cambridge:16:test:1 ONCE (no double-counting!) and re-capture preserves grades
        with open_conn(db_path) as conn:
            for sid, band in ((int(pt1_s), 6.0), (pt2_id, 6.0), (int(mt1_s), 7.5), (int(mt2_s), 7.5)):
                conn.execute(
                    "UPDATE writing_submissions SET status='graded', band_overall=?, tr_score=?, cc_score=?, lr_score=?, gra_score=?, "
                    'review_json=\'{"schema_version":1,"overall_verdict":"kept"}\' WHERE id=?;',
                    (band, band, band, band, band, sid),
                )
            conn.commit()

        snap = run_cli_json(["dashboard-snapshot"], db_path=db_path)
        assert len(snap["trend_points"]) == 1, (
            f"Expected 1 deduplicated writing trend point, got {snap['trend_points']}"
        )
        assert snap["trend_points"][0]["test_name"] == "剑16 Test 1"
        assert snap["skills"]["writing"] == pytest.approx(7.5, abs=1e-6)

        # Re-capturing graded Task 2 never wipes band_overall or review_json
        run_cli_json(["save-capture"], payload=auto_msg, db_path=db_path)
        with open_conn(db_path) as conn:
            row = conn.execute(
                "SELECT status, band_overall, review_json FROM writing_submissions WHERE id = ?;", (pt2_id,)
            ).fetchone()
            assert row == ("graded", 6.0, '{"schema_version":1,"overall_verdict":"kept"}')

    def test_speaking_cross_midnight_passive_my_tab_graded_guard_and_seasonal_gating(self, tmp_path: Path) -> None:
        db_path = tmp_path / "speaking_e2e.db"
        init_db(db_path)

        # 1. Real JS Bridge: cross-midnight 23:58 -> 00:02 on same entity 4179 produces ONE identical date-free FP & merges into 1 DB session!
        q_data = {
            "status": 0,
            "data": {
                "questionInfo": {
                    "id": 4179,
                    "labelId": 1081,
                    "serialNumber": "ielts--c16_ky_t1_p1",
                    "ieltsName": "剑16 Test 1 Part 1",
                    "questionName": "一起工作/学习的人",
                    "questionType": "oral",
                    "question": {
                        "children": [
                            {
                                "questionInfo": {
                                    "serialNumber": "ielts--c16_ky_t1_p1__1",
                                    "question": {
                                        "stem": "<p>Q1?</p>",
                                        "listenUrl": ["https://example.invalid/p1_q1.mp3"],
                                    },
                                }
                            },
                            {
                                "questionInfo": {
                                    "serialNumber": "ielts--c16_ky_t1_p1__2",
                                    "question": {
                                        "stem": "<p>Q2?</p>",
                                        "listenUrl": ["https://example.invalid/p1_q2.mp3"],
                                    },
                                }
                            },
                        ]
                    },
                }
            },
        }
        # 23:58:00 local-ish -> advance +4 minutes across midnight (240_000 ms) to 00:02:00 next calendar day
        t_2358 = 1796716680000
        t_0002 = t_2358 + 240_000
        js_mid = run_bridge_harness(
            {
                "pageUrl": "https://liuxue.koolearn.com/ielts/speak/answer?id=4179",
                "html": "<html><head><title>剑16 Test 1 Part 1</title></head><body><h1>剑16 Test 1 Part 1</h1></body></html>",
                "startMs": t_2358,
                "actions": [
                    {
                        "type": "fetch",
                        "method": "POST",
                        "url": "/chuguoapi/ielts/question/getQuestionData?id=4179",
                        "responseBody": q_data,
                    },
                    {
                        "type": "fetch",
                        "method": "POST",
                        "url": "/chuguoapi/ielts/study/submitOralAnswer",
                        "requestBody": {
                            "parentQuestionCode": "ielts--c16_ky_t1_p1",
                            "childQuestionCode": "ielts--c16_ky_t1_p1__1",
                            "recordingUrl": f"https://example.invalid/speaking/ieltsRecord_{t_2358}.mp3",
                            "recordingTimeConsuming": 25000,
                        },
                        "responseBody": {"status": 0, "data": 90101},
                    },
                    {"type": "advance", "ms": 1000},
                    {"type": "setClock", "ms": t_0002},
                    {
                        "type": "fetch",
                        "method": "POST",
                        "url": "/chuguoapi/ielts/study/submitOralAnswer",
                        "requestBody": {
                            "parentQuestionCode": "ielts--c16_ky_t1_p1",
                            "childQuestionCode": "ielts--c16_ky_t1_p1__2",
                            "recordingUrl": f"https://example.invalid/speaking/ieltsRecord_{t_0002}.mp3",
                            "recordingTimeConsuming": 26000,
                        },
                        "responseBody": {"status": 0, "data": 90101},
                    },
                    {"type": "advance", "ms": 1000},
                ],
            }
        )
        caps = js_mid["autoCaptureCaptures"]
        assert len(caps) == 2
        assert caps[0]["message"]["source_fingerprint"] == "koolearn:speaking:q:4179"
        assert caps[1]["message"]["source_fingerprint"] == "koolearn:speaking:q:4179"

        s1 = run_cli_json(["save-capture"], payload=caps[0]["message"], db_path=db_path)
        s2 = run_cli_json(["save-capture"], payload=caps[1]["message"], db_path=db_path)
        assert s1["id"] == s2["id"], "Cross-midnight 23:58 -> 00:02 of same entity must merge into 1 session!"

        # Passive ?tab=my studentList MUST NOT auto-save ghost rows
        js_passive = run_bridge_harness(
            {
                "pageUrl": "https://liuxue.koolearn.com/ielts/speak/4179.html?tab=my",
                "html": "<html><head><title>剑16 Test 1 Part 1</title></head><body><h1>剑16 Test 1 Part 1</h1></body></html>",
                "startMs": t_0002 + 86_400_000,
                "actions": [
                    {
                        "type": "fetch",
                        "url": "/chuguoapi/ielts/recordingWall/studentList?parentQuestionCode=ielts--c16_ky_t1_p1&childQuestionCode=ielts--c16_ky_t1_p1__1",
                        "responseBody": {
                            "status": 0,
                            "data": {
                                "totalCount": 1,
                                "resultList": [
                                    {
                                        "id": 1,
                                        "recordingUrl": f"https://example.invalid/speaking/ieltsRecord_{t_2358}.mp3",
                                        "recordingTime": 25000,
                                        "userType": 0,
                                    }
                                ],
                            },
                        },
                    },
                    {"type": "advance", "ms": 1200},
                ],
            }
        )
        assert len(js_passive["autoCaptureCaptures"]) == 0, (
            "Passive ?tab=my studentList must never auto-save ghost rows!"
        )

        # Grade Part 1 + turns, verify re-capture never wipes grades, and verify partial seasonal Speaking is gated out of official band
        with open_conn(db_path) as conn:
            conn.execute(
                "UPDATE speaking_sessions SET status='graded', band_overall=7.0, fc_score=7.0, lr_score=7.0, gra_score=7.0, p_score=7.0 WHERE id=?;",
                (s1["id"],),
            )
            conn.execute(
                "UPDATE speaking_turns SET user_transcript='graded transcript', analysis_json='{\"summary\":\"keep\"}' WHERE session_id=?;",
                (s1["id"],),
            )
            # Partial seasonal Part 2&3 graded 8.0 -> must be gated out of full official Speaking band!
            conn.execute(
                """
                INSERT INTO speaking_sessions (
                    practiced_date, topic_title, part_scope, status, band_overall, fc_score, lr_score, gra_score, p_score,
                    canonical_test_key, canonical_unit_key, source_entity_id, attempt_status
                ) VALUES ('2026-12-09', '当季口语 Part 2&3 Describe a helpful person', 'part2_3', 'graded', 8.0, 8.0, 8.0, 8.0, 8.0,
                          'koolearn:speaking:entity:1353', 'part2_3', '1353', 'active');
                """
            )
            # Distinct Part 1 entity under same 剑16 Test 1 coexists cleanly (distinct source_entity_id!)
            conn.execute(
                """
                INSERT INTO speaking_sessions (
                    practiced_date, topic_title, part_scope, status, band_overall, fc_score, lr_score, gra_score, p_score,
                    canonical_test_key, canonical_unit_key, source_entity_id, attempt_status
                ) VALUES ('2026-12-09', '剑16 Test 1 Part 1 家乡与住所', 'part1', 'recorded', NULL, NULL, NULL, NULL, NULL,
                          'cambridge:16:test:1', 'part1:entity:4188', '4188', 'active');
                """
            )
            conn.commit()

        # Re-saving caps[0] never wipes graded turns
        run_cli_json(["save-capture"], payload=caps[0]["message"], db_path=db_path)
        with open_conn(db_path) as conn:
            turns = conn.execute(
                "SELECT user_transcript, analysis_json FROM speaking_turns WHERE session_id = ?;", (s1["id"],)
            ).fetchall()
            assert len(turns) == 2 and all(t == ("graded transcript", '{"summary":"keep"}') for t in turns)

        snap_partial = run_cli_json(["dashboard-snapshot"], db_path=db_path)
        assert snap_partial["skills"]["speaking"] is None, (
            "Partial seasonal Speaking & Part 1 alone must be gated from official band!"
        )

        # Add Cambridge 剑16 Test 1 Part 2 + Part 3 -> now assembles cleanly into official band!
        with open_conn(db_path) as conn:
            for part, band in ((2, 6.5), (3, 7.5)):
                conn.execute(
                    """
                    INSERT INTO speaking_sessions (
                        practiced_date, topic_title, part_scope, status, band_overall, fc_score, lr_score, gra_score, p_score,
                        canonical_test_key, canonical_unit_key, attempt_status
                    ) VALUES ('2026-12-10', ?, ?, 'graded', ?, ?, ?, ?, ?, 'cambridge:16:test:1', ?, 'active');
                    """,
                    (f"剑16 Test 1 Part {part}", f"part{part}", band, band, band, band, band, f"part{part}"),
                )
            conn.commit()

        snap_full = run_cli_json(["dashboard-snapshot"], db_path=db_path)
        assert snap_full["skills"]["speaking"] == pytest.approx(7.0, abs=1e-6)
        assert [(p["test_name"], p["band_score"]) for p in snap_full["trend_points"]] == [("剑16 Test 1", 7.0)]


class TestNonDestructiveGuardsDBLocksLayer2RunnerAndMigration:
    def test_content_blocks_freeze_score_recompute_snapshot_null_log_id_and_db_unique_locks(
        self, tmp_path: Path
    ) -> None:
        db_path = tmp_path / "guards_and_locks.db"
        init_db(db_path)

        # 1. SQLite partial UNIQUE locks directly reject duplicate active inserts on all 3 tables + speaking_turns
        with open_conn(db_path) as conn:
            conn.execute(
                "INSERT INTO practice_logs (practiced_date, skill, test_name, canonical_test_key, canonical_unit_key, attempt_status) "
                "VALUES ('2026-12-08', 'reading', '剑16 Test 1 Passage 1', 'cambridge:16:test:1', 'passage1', 'active');"
            )
            with pytest.raises(sqlite3.IntegrityError):
                conn.execute(
                    "INSERT INTO practice_logs (practiced_date, skill, test_name, canonical_test_key, canonical_unit_key, attempt_status) "
                    "VALUES ('2026-12-09', 'reading', '剑16 Test 1 Passage 1', 'cambridge:16:test:1', 'passage1', 'active');"
                )
            # Archived historical row on same canonical slot IS allowed!
            conn.execute(
                "INSERT INTO practice_logs (practiced_date, skill, test_name, canonical_test_key, canonical_unit_key, attempt_status) "
                "VALUES ('2026-12-07', 'reading', '剑16 Test 1 Passage 1', 'cambridge:16:test:1', 'passage1', 'archived');"
            )

            conn.execute(
                "INSERT INTO writing_submissions (practiced_date, task_type, test_name, prompt_text, essay_text, word_count, duration_sec, canonical_test_key, canonical_unit_key, attempt_status) "
                "VALUES ('2026-12-08', 'task2', '剑16 Test 1 Task 2', 'P', 'E', 100, 1200, 'cambridge:16:test:1', 'task2', 'active');"
            )
            with pytest.raises(sqlite3.IntegrityError):
                conn.execute(
                    "INSERT INTO writing_submissions (practiced_date, task_type, test_name, prompt_text, essay_text, word_count, duration_sec, canonical_test_key, canonical_unit_key, attempt_status) "
                    "VALUES ('2026-12-09', 'task2', '剑16 Test 1 Task 2', 'P', 'E2', 100, 1200, 'cambridge:16:test:1', 'task2', 'active');"
                )

            sid = int(
                conn.execute(
                    "INSERT INTO speaking_sessions (practiced_date, topic_title, part_scope, canonical_test_key, canonical_unit_key, attempt_status) "
                    "VALUES ('2026-12-08', '剑16 Test 1 Part 1', 'part1', 'cambridge:16:test:1', 'part1:entity:4179', 'active');"
                ).lastrowid
            )
            with pytest.raises(sqlite3.IntegrityError):
                conn.execute(
                    "INSERT INTO speaking_sessions (practiced_date, topic_title, part_scope, canonical_test_key, canonical_unit_key, attempt_status) "
                    "VALUES ('2026-12-09', '剑16 Test 1 Part 1', 'part1', 'cambridge:16:test:1', 'part1:entity:4179', 'active');"
                )

            conn.execute(
                "INSERT INTO speaking_turns (session_id, part, turn_order, source_question_key, examiner_question) "
                "VALUES (?, 1, 1, 'ielts--c16_ky_t1_p1__1', 'Q1?');",
                (sid,),
            )
            with pytest.raises(sqlite3.IntegrityError):
                conn.execute(
                    "INSERT INTO speaking_turns (session_id, part, turn_order, source_question_key, examiner_question) "
                    "VALUES (?, 1, 2, 'IELTS--C16_KY_T1_P1__1', 'Q1 dup case?');",
                    (sid,),
                )
            conn.rollback()

        # 2. Swift: NEW-2 content_blocks_json freeze, D7 raw_score/band_score recompute, D12 .snapshot saved_log_id == nil
        swift_code = f"""
import Foundation
import IELTSData
import IELTSWeb
import IELTSViews
import SQLite3

@main
struct GuardsProbe {{
    static func execSQL(_ dbPath: String, _ sql: String) {{
        var conn: OpaquePointer?
        precondition(sqlite3_open(dbPath, &conn) == SQLITE_OK)
        defer {{ sqlite3_close(conn) }}
        precondition(sqlite3_exec(conn, sql, nil, nil, nil) == SQLITE_OK, "SQL failed: \\(sql)")
    }}

    @MainActor
    static func main() async throws {{
        let dbPath = {json.dumps(str(db_path))}
        let db = try DatabaseManager(path: dbPath)
        let recorder = ObservabilityRecorder(database: db, sessionId: "sess-guards", flushBatchSize: 50, flushIntervalSeconds: 60.0)

        // NEW-2a: content_blocks_json frozen when evidence_anchor_json exists
        let origBlocks = [ContentBlock(id: "p1-a", label: "A", text: "Anchored original paragraph text.")]
        let r1 = CapturedObjectiveTestDraft(
            skill: .reading, testName: "剑17 Test 1 Passage 1", practicedDate: "2026-12-08",
            rawScore: 1, bandScore: nil, totalQuestions: 1, partBreakdown: ["p1": 1],
            items: [CapturedQuestionDraft(qNum: 1, part: 1, questionText: "Q1", userAnswer: "TRUE", correctAnswer: "TRUE", isCorrect: true)],
            captureFingerprint: "koolearn:reading:result:31001",
            sourceUrl: "https://liuxue.koolearn.com/ielts/read/result/?test=31001",
            materials: [PracticeMaterialDraft(part: 1, title: "Anchored Title", contentBlocks: origBlocks)]
        )
        let r1Id = try db.saveCaptureDraft(.objectiveTest(r1))
        execSQL(dbPath, "UPDATE question_items SET evidence_anchor_json = '{{\\"block_id\\":\\"p1-a\\"}}' WHERE log_id = \\(r1Id);")

        let richerBlocks = [
            ContentBlock(id: "p1-new-1", label: "A", text: "Rewritten longer paragraph one that would break evidence anchors if applied."),
            ContentBlock(id: "p1-new-2", label: "B", text: "Extra paragraph two."),
        ]
        let r1Update = CapturedObjectiveTestDraft(
            skill: .reading, testName: "剑17 Test 1 Passage 1", practicedDate: "2026-12-08",
            rawScore: 1, bandScore: nil, totalQuestions: 1, partBreakdown: ["p1": 1],
            items: r1.items, captureFingerprint: r1.captureFingerprint, sourceUrl: r1.sourceUrl,
            materials: [PracticeMaterialDraft(part: 1, title: "Anchored Title", contentBlocks: richerBlocks)]
        )
        _ = try db.saveCaptureDraft(.objectiveTest(r1Update))
        let matsAfter = try db.fetchPracticeMaterials(logId: r1Id)
        precondition(matsAfter.count == 1 && matsAfter[0].contentBlocks.map(\\.id) == ["p1-a"], "NEW-2 violated: content_blocks_json mutated despite evidence_anchor_json!")

        // NEW-2b: content_blocks_json also frozen when review_drills exist
        let rDrill = CapturedObjectiveTestDraft(
            skill: .reading, testName: "剑17 Test 1 Passage 2", practicedDate: "2026-12-08",
            rawScore: 1, bandScore: nil, totalQuestions: 1, partBreakdown: ["p2": 1],
            items: [CapturedQuestionDraft(qNum: 14, part: 2, questionText: "Q14", userAnswer: "TRUE", correctAnswer: "TRUE", isCorrect: true)],
            captureFingerprint: "koolearn:reading:result:31002",
            sourceUrl: "https://liuxue.koolearn.com/ielts/read/result/?test=31002",
            materials: [PracticeMaterialDraft(part: 2, title: "Drill Title", contentBlocks: [ContentBlock(id: "p2-orig", label: "A", text: "Original drill paragraph.")])]
        )
        let rDrillId = try db.saveCaptureDraft(.objectiveTest(rDrill))
        execSQL(dbPath, "INSERT INTO review_drills (skill, log_id, sort_order, payload_json, explanation, review_status) VALUES ('reading', \\(rDrillId), 1, '{{}}', 'Drill', 'pending');")
        let rDrillUpdate = CapturedObjectiveTestDraft(
            skill: .reading, testName: "剑17 Test 1 Passage 2", practicedDate: "2026-12-08",
            rawScore: 1, bandScore: nil, totalQuestions: 1, partBreakdown: ["p2": 1],
            items: rDrill.items, captureFingerprint: rDrill.captureFingerprint, sourceUrl: rDrill.sourceUrl,
            materials: [PracticeMaterialDraft(part: 2, title: "Drill Title", contentBlocks: richerBlocks)]
        )
        _ = try db.saveCaptureDraft(.objectiveTest(rDrillUpdate))
        let drillMatsAfter = try db.fetchPracticeMaterials(logId: rDrillId)
        precondition(drillMatsAfter.count == 1 && drillMatsAfter[0].contentBlocks.map(\\.id) == ["p2-orig"], "NEW-2 violated: content_blocks_json mutated despite review_drills!")

        // D7: raw_score & band_score recomputed from question_items when Part 1 merges with Parts 2..4 -> 40q mock
        let p1Items = (1...10).map {{ q in CapturedQuestionDraft(qNum: q, part: 1, questionText: "Q\\(q)", userAnswer: "a", correctAnswer: "a", isCorrect: q <= 8) }}
        let lPart1 = CapturedObjectiveTestDraft(
            skill: .listening, testName: "剑17 Test 2", practicedDate: "2026-12-08",
            rawScore: 8, bandScore: nil, totalQuestions: 10, partBreakdown: ["p1": 8],
            items: p1Items, captureFingerprint: "koolearn:listening:result:32001",
            sourceUrl: "https://liuxue.koolearn.com/ielts/listen/result/?test=32001"
        )
        let lId = try db.saveCaptureDraft(.objectiveTest(lPart1))
        let p234Items = (11...40).map {{ q in
            let p = ((q - 1) / 10) + 1
            return CapturedQuestionDraft(qNum: q, part: p, questionText: "Q\\(q)", userAnswer: "a", correctAnswer: "a", isCorrect: ((q - 11) % 10) < 8)
        }}
        let lRest = CapturedObjectiveTestDraft(
            skill: .listening, testName: "剑17 Test 2", practicedDate: "2026-12-08",
            rawScore: 0, bandScore: nil, totalQuestions: 30, partBreakdown: [:],
            items: p234Items, captureFingerprint: "koolearn:listening:result:32001",
            sourceUrl: "https://liuxue.koolearn.com/ielts/listen/result/?test=32001"
        )
        let lIdMerged = try db.saveCaptureDraft(.objectiveTest(lRest))
        precondition(lIdMerged == lId)
        let mergedLog = try db.fetchPracticeLogs(skill: .listening).first(where: {{ $0.id == lId }})!
        // 8 + 8 + 8 + 8 = 32/40 Listening -> official band 7.5!
        precondition(mergedLog.totalQuestions == 40 && mergedLog.rawScore == 32 && mergedLog.bandScore == 7.5,
                     "D7 recompute failed: total=\\(mergedLog.totalQuestions) raw=\\(String(describing: mergedLog.rawScore)) band=\\(String(describing: mergedLog.bandScore))")

        // D12: .snapshot never leaks raw_captures.id into obs_capture_runs.saved_log_id
        let snapRes = await CaptureSheetView.persistAndAuditDraft(
            .snapshot(RawSnapshotDraft(sourceUrl: "https://liuxue.koolearn.com/ielts/read/9999.html", pageTitle: "Broken", skillHint: "reading", payloadJson: "{{\\"broken\\":true}}")),
            databaseManager: db,
            runContext: CaptureRunContext(
                runId: "run-snap-d12", sourceUrl: "https://liuxue.koolearn.com/ielts/read/9999.html",
                pageKind: "snapshot", captureFingerprint: "", triggerSource: "manual_capture", completenessTier: 1
            ),
            observabilityRecorder: recorder
        )
        if case .failure(let e) = snapRes {{ preconditionFailure("Snapshot failed: \\(e)") }}
        _ = await recorder.flushNow()
        print("OK")
    }}
}}
"""
        out = compile_and_run_swift(
            tmp_path,
            "guards_probe",
            swift_code,
            modules=("IELTSViews", "IELTSWeb", "IELTSData"),
            frameworks=UI_FRAMEWORKS,
            parse_as_library=True,
        )
        assert out.strip() == "OK"

        with open_conn(db_path) as conn:
            row = conn.execute(
                "SELECT raw_capture_id, saved_log_id, target_table FROM obs_capture_runs WHERE run_id = 'run-snap-d12';"
            ).fetchone()
            assert row is not None and row[0] is not None and row[0] > 0
            assert row[1] is None, f"D12 violated: raw_captures.id leaked into saved_log_id={row[1]!r}"
            assert row[2] == "raw_captures"

    def test_swift_layer2_runner_returns_non_empty_rows_across_all_three_tables(self, tmp_path: Path) -> None:
        swift_bin = _ensure_swift_layer2_binary()
        db_dir = tmp_path / "l2_dbs"
        db_dir.mkdir()
        db_file = db_dir / "combined.db"
        init_db(db_file)

        obj_payload = {
            "source_url": "https://liuxue.koolearn.com/ielts/read/result/?test=61001",
            "page_title": "剑18 Test 1 Passage 1",
            "skill_hint": "reading",
            "source_fingerprint": "koolearn:reading:result:61001",
            "dom": {
                "title": "剑18 Test 1 Passage 1",
                "question_rows": [
                    {"q_num": i, "part": 1, "user_answer": "TRUE", "correct_answer": "TRUE", "is_correct": True}
                    for i in range(1, 14)
                ],
            },
        }
        wr_payload = {
            "source_url": "https://liuxue.koolearn.com/ielts/write/result/?id=4192&test=62001",
            "page_title": "剑18 Test 1 Task 2",
            "skill_hint": "writing",
            "source_fingerprint": "koolearn:writing:result:62001:task2",
            "dom": {
                "title": "剑18 Test 1 Task 2",
                "writing": {
                    "task_type": "task2",
                    "prompt_text": "Discuss public transport.",
                    "essay_text": "Public transport plays a vital role in modern metropolitan planning and sustainability.",
                    "word_count": 13,
                    "duration_sec": 1200,
                },
            },
        }
        sp_payload = (FIXTURES_DIR / "koolearn_speaking_cam16_part1_answer.json").read_text(encoding="utf-8")

        results = _run_layer2_batch(
            swift_bin,
            db_dir,
            [
                {
                    "task_id": "t_obj",
                    "db_name": "combined.db",
                    "payload_json": json.dumps(obj_payload, ensure_ascii=False),
                    "persist": True,
                },
                {
                    "task_id": "t_wr",
                    "db_name": "combined.db",
                    "payload_json": json.dumps(wr_payload, ensure_ascii=False),
                    "persist": True,
                },
                {"task_id": "t_sp", "db_name": "combined.db", "payload_json": sp_payload, "persist": True},
            ],
        )
        final_db = results["t_sp"]["db_summary"]
        assert final_db["integrity_ok"] is True and final_db["foreign_keys_ok"] is True
        assert len(final_db["practice_logs"]) == 1
        pl = final_db["practice_logs"][0]
        assert pl["total_questions"] == 13
        assert pl["canonical_test_key"] == "cambridge:18:test:1"
        assert pl["canonical_unit_key"] == "passage1"
        assert pl["attempt_status"] == "active"

        assert len(final_db["writing_submissions"]) == 1
        ws = final_db["writing_submissions"][0]
        assert ws["canonical_test_key"] == "cambridge:18:test:1"
        assert ws["canonical_unit_key"] == "task2"
        assert ws["attempt_status"] == "active"

        assert len(final_db["speaking_sessions"]) == 1
        ss = final_db["speaking_sessions"][0]
        assert ss["canonical_test_key"] == "cambridge:16:test:1"
        assert ss["canonical_unit_key"] == "part1:entity:4179"
        assert ss["attempt_status"] == "active"
        assert ss["turn_count"] == 4

    def test_v12_to_v13_migration_auto_archives_legacy_duplicates_and_migrates_live_copy_safely(
        self, tmp_path: Path
    ) -> None:
        # Build a synthetic v12 DB (with legacy duplicates across all 3 tables) and verify clean v12->v13 upgrade!
        v12_db = tmp_path / "legacy_v12_dups.db"
        init_db(v12_db)
        with open_conn(v12_db) as conn:
            # Downgrade schema back to authentic v12 structure (no canonical_* / attempt_status columns or v13 indexes)
            conn.execute("PRAGMA foreign_keys = OFF;")
            for idx in (
                "idx_logs_status_skill_date",
                "idx_logs_active_canonical",
                "idx_writing_status_active_date",
                "idx_writing_active_canonical",
                "idx_speaking_status_active_date",
                "idx_speaking_active_canonical",
                "idx_sturns_session_qkey_uniq",
            ):
                conn.execute(f"DROP INDEX IF EXISTS {idx};")
            conn.executescript("""
                DROP TABLE practice_logs;
                CREATE TABLE practice_logs (
                    id INTEGER PRIMARY KEY AUTOINCREMENT,
                    practiced_date TEXT NOT NULL,
                    skill TEXT NOT NULL CHECK (skill IN ('listening','reading')),
                    test_name TEXT NOT NULL,
                    raw_score INTEGER,
                    band_score REAL,
                    capture_fingerprint TEXT NOT NULL DEFAULT '',
                    source_url TEXT NOT NULL DEFAULT ''
                );
                DROP TABLE writing_submissions;
                CREATE TABLE writing_submissions (
                    id INTEGER PRIMARY KEY AUTOINCREMENT,
                    practiced_date TEXT NOT NULL,
                    task_type TEXT NOT NULL CHECK (task_type IN ('task1','task2')),
                    test_name TEXT NOT NULL DEFAULT '',
                    prompt_text TEXT NOT NULL DEFAULT '',
                    image_paths_json TEXT NOT NULL DEFAULT '[]',
                    essay_text TEXT NOT NULL DEFAULT '',
                    word_count INTEGER NOT NULL DEFAULT 0,
                    duration_sec INTEGER NOT NULL DEFAULT 0,
                    status TEXT NOT NULL DEFAULT 'submitted' CHECK (status IN ('submitted','graded')),
                    band_overall REAL, tr_score REAL, cc_score REAL, lr_score REAL, gra_score REAL,
                    review_json TEXT NOT NULL DEFAULT '{}',
                    capture_fingerprint TEXT NOT NULL DEFAULT '',
                    source_url TEXT NOT NULL DEFAULT ''
                );
                DROP TABLE speaking_sessions;
                CREATE TABLE speaking_sessions (
                    id INTEGER PRIMARY KEY AUTOINCREMENT,
                    practiced_date TEXT NOT NULL,
                    topic_title TEXT NOT NULL DEFAULT '',
                    part_scope TEXT NOT NULL DEFAULT '',
                    status TEXT NOT NULL DEFAULT 'recorded' CHECK (status IN ('recorded','graded')),
                    band_overall REAL, fc_score REAL, lr_score REAL, gra_score REAL, p_score REAL,
                    review_json TEXT NOT NULL DEFAULT '{}',
                    capture_fingerprint TEXT NOT NULL DEFAULT '',
                    source_url TEXT NOT NULL DEFAULT ''
                );
                UPDATE settings SET value = '12.0' WHERE key = 'schema_version';
                PRAGMA user_version = 1200;
            """)
            # Seed intentional v12 duplicates:
            # 1) Objective: 2 rows for 剑16 Test 1 Passage 1 (id=1 reviewed via agy_diagnosis, id=2 unreviewed) -> id=1 stays active, id=2 archived!
            conn.execute(
                "INSERT INTO practice_logs (id, practiced_date, skill, test_name, raw_score, capture_fingerprint) "
                "VALUES (1, '2026-12-05', 'reading', '剑16 Test 1 Passage 1', 10, 'koolearn:reading:result:101'), "
                "       (2, '2026-12-06', 'reading', 'Cambridge 16 Test 1 Passage 1', 11, 'koolearn:reading:result:102');"
            )
            conn.execute(
                "INSERT INTO question_items (log_id, q_num, part, user_answer, correct_answer, is_correct, agy_diagnosis) "
                "VALUES (1, 1, 1, 'TRUE', 'TRUE', 1, 'Reviewed insight'), (2, 1, 1, 'TRUE', 'TRUE', 1, '');"
            )
            # 2) Writing: 2 rows for 剑16 Test 1 Task 2 (id=1 graded, id=2 duplicate hash ungraded) -> id=1 stays active, id=2 archived!
            conn.execute(
                "INSERT INTO writing_submissions (id, practiced_date, task_type, test_name, essay_text, word_count, status, band_overall, capture_fingerprint) "
                "VALUES (1, '2026-12-08', 'task2', '剑16 Test 1 Task 2', 'Graded essay body', 250, 'graded', 7.0, 'koolearn:writing:hash:aaa'), "
                "       (2, '2026-12-08', 'task2', '剑16 Test 1 Task 2', 'Duplicate essay body', 250, 'submitted', NULL, 'koolearn:writing:hash:bbb');"
            )
            # 3) Speaking: cross-day split on entity 4179 (id=1 graded, id=2 ungraded) -> id=1 stays active, id=2 archived!
            conn.execute(
                "INSERT INTO speaking_sessions (id, practiced_date, topic_title, part_scope, status, band_overall, capture_fingerprint, source_url) "
                "VALUES (1, '2026-12-07', '剑16 Test 1 Part 1 一起工作/学习的人', 'part1', 'graded', 6.5, 'koolearn:speaking:q:4179:2026-12-07', 'https://liuxue.koolearn.com/ielts/speak/4179.html'), "
                "       (2, '2026-12-08', '剑16 Test 1 Part 1 一起工作/学习的人', 'part1', 'recorded', NULL, 'koolearn:speaking:q:4179:2026-12-08', 'https://liuxue.koolearn.com/ielts/speak/4179.html');"
            )
            conn.commit()

        # Trigger Swift v12->v13 migration via read-write CLI, then inspect via read-only practice-logs
        run_cli_json(["obs-prune"], db_path=v12_db)
        logs_res = run_cli_json(["practice-logs", "--include-archived"], db_path=v12_db)
        assert {r["id"]: r["attempt_status"] for r in logs_res["logs"]} == {1: "active", 2: "archived"}

        health = run_cli_json(["db-health"], db_path=v12_db)
        assert health["user_version"] == 1400 and health["schema_version"] == "14.0"
        assert health["quick_check_ok"] is True and health["foreign_key_violations"] == 0

        audit = run_cli_json(["obs-audit"], db_path=v12_db)
        assert audit["duplicate_active_canonical_count"] == 0

        with open_conn(v12_db) as conn:
            # Zero rows deleted across all 3 tables; graded/reviewed rows stayed active!
            assert conn.execute("SELECT id, attempt_status FROM writing_submissions ORDER BY id;").fetchall() == [
                (1, "active"),
                (2, "archived"),
            ]
            assert conn.execute("SELECT id, attempt_status FROM speaking_sessions ORDER BY id;").fetchall() == [
                (1, "active"),
                (2, "archived"),
            ]

        # Verify WAL-safe read-only SQLite backup + read-write migration trigger before read-only db-health!
        # (Explicitly tested on a live-WAL v12 copy even when gitignored data/ielts.db is absent in worktrees.)
        wal_v12_src = tmp_path / "wal_v12_source.db"
        init_db(wal_v12_src)
        with open_conn(wal_v12_src) as wconn:
            wconn.execute("PRAGMA journal_mode = WAL;")
            wconn.execute("PRAGMA wal_autocheckpoint = 0;")
            wconn.execute("UPDATE settings SET value = '12.0' WHERE key = 'schema_version';")
            wconn.execute("PRAGMA user_version = 1200;")
            wconn.execute(
                "INSERT INTO practice_logs (practiced_date, skill, test_name, raw_score, capture_fingerprint) "
                "VALUES ('2026-12-08', 'listening', '剑16 Test 1 Part 1', 9, 'koolearn:listening:result:501');"
            )
            wconn.commit()
        tmp_wal_copy = tmp_path / "wal_v12_backup.db"
        with (
            sqlite3.connect(f"file:{wal_v12_src}?mode=ro", uri=True) as src_c,
            sqlite3.connect(str(tmp_wal_copy)) as dst_c,
        ):
            src_c.backup(dst_c)
        # Read-only db-health before read-write migration must still see v1200 without mutating
        pre_health = run_cli_json(["db-health"], db_path=tmp_wal_copy)
        assert pre_health["user_version"] == 1200
        # Trigger read-write migration via obs-prune, then verify practice-logs, db-health & obs-audit
        run_cli_json(["obs-prune"], db_path=tmp_wal_copy)
        wal_logs = run_cli_json(["practice-logs", "--include-archived"], db_path=tmp_wal_copy)
        assert len(wal_logs["logs"]) == 1
        post_health = run_cli_json(["db-health"], db_path=tmp_wal_copy)
        assert post_health["user_version"] == 1400 and post_health["schema_version"] == "14.0"
        assert post_health["quick_check_ok"] is True and post_health["foreign_key_violations"] == 0
        post_audit = run_cli_json(["obs-audit"], db_path=tmp_wal_copy)
        assert post_audit["duplicate_active_canonical_count"] == 0

        # Opt-in live DB copy check (gated so pytest stays deterministic regardless of local personal DB state)
        if os.environ.get("IELTS_TEST_LIVE_DB_COPY") == "1" and PROD_DB.exists():
            prod_sha_before = _sha256(PROD_DB)
            tmp_live = tmp_path / "live_copy.db"
            with (
                sqlite3.connect(f"file:{PROD_DB}?mode=ro", uri=True) as src_conn,
                sqlite3.connect(str(tmp_live)) as dst_conn,
            ):
                src_conn.backup(dst_conn)
            # Trigger read-write v12 -> v13 migration on tmp_live before read-only db-health / obs-audit
            run_cli_json(["obs-prune"], db_path=tmp_live)
            run_cli_json(["practice-logs", "--include-archived"], db_path=tmp_live)
            live_health = run_cli_json(["db-health"], db_path=tmp_live)
            assert live_health["user_version"] == 1400 and live_health["schema_version"] == "14.0"
            assert live_health["quick_check_ok"] is True and live_health["foreign_key_violations"] == 0
            live_audit = run_cli_json(["obs-audit"], db_path=tmp_live)
            assert live_audit["duplicate_active_canonical_count"] == 0
            assert _sha256(PROD_DB) == prod_sha_before, "data/ielts.db must NEVER be mutated!"

    def test_graded_writing_and_speaking_retakes_archive_cleanly_while_degraded_snippets_never_archive(
        self, tmp_path: Path
    ) -> None:
        db_path = tmp_path / "graded_retake_safety.db"
        init_db(db_path)

        swift_code = f"""
import Foundation
import IELTSData
import IELTSWeb
import IELTSViews
import SQLite3

@main
struct GradedRetakeSafetyProbe {{
    static func execSQL(_ dbPath: String, _ sql: String) {{
        var conn: OpaquePointer?
        precondition(sqlite3_open(dbPath, &conn) == SQLITE_OK)
        defer {{ sqlite3_close(conn) }}
        precondition(sqlite3_exec(conn, sql, nil, nil, nil) == SQLITE_OK, "SQL failed: \\(sql)")
    }}

    @MainActor
    static func main() async throws {{
        let dbPath = {json.dumps(str(db_path))}
        let db = try DatabaseManager(path: dbPath)
        let noteFp = "koolearn:writing:note:55601:task2"
        let essayOriginal = String(repeating: "Original well-structured paragraph discussing public transit investment and urban density. ", count: 22)
        let essayRetake = String(repeating: "Completely rewritten retake essay analyzing municipal rail networks, cycling corridors, and air quality. ", count: 20)

        // 1. Save Writing Task 2 under Koolearn's reused mutable :note: FP, then grade it
        let wOrig = CapturedWritingDraft(
            taskType: .task2, testName: "剑16 Test 2 Task 2",
            promptText: "Discuss public transit investment.", essayText: essayOriginal,
            wordCount: 242, durationSec: 2100, captureFingerprint: noteFp,
            sourceUrl: "https://liuxue.koolearn.com/ielts/write/answer/?id=4193"
        )
        let wOrigId = try db.saveCaptureDraft(.writing(wOrig))
        execSQL(dbPath, "UPDATE writing_submissions SET status='graded', band_overall=7.0, tr_score=7.0, cc_score=7.0, lr_score=7.0, gra_score=7.0, review_json='{{\\"verdict\\":\\"keep_orig\\"}}' WHERE id=\\(wOrigId);")

        // (2a) Degraded 20-char / 3-word non-substring DOM noise arriving via drifted hash OR distinct note ID MUST NEVER archive graded essay!
        for (badFp, badUrl) in [
            ("koolearn:writing:hash:deadbeef00001111:task2", "https://liuxue.koolearn.com/ielts/write/result/?id=4193"),
            ("koolearn:writing:note:99999:task2", "https://liuxue.koolearn.com/ielts/write/result/?id=4193&writingNoteId=99999"),
        ] {{
            let degraded = CapturedWritingDraft(
                taskType: .task2, testName: "剑16 Test 2 Task 2",
                promptText: "Discuss public transit investment.", essayText: "Broken DOM noise!",
                wordCount: 3, durationSec: 60, captureFingerprint: badFp, sourceUrl: badUrl
            )
            let savedBadId = try db.saveCaptureDraft(.writing(degraded))
            precondition(savedBadId == wOrigId, "Degraded snippet must NOT archive graded essay (got \\(savedBadId) vs \\(wOrigId))")
            let stillActive = try db.fetchWritingSubmissions()
            precondition(stillActive.count == 1 && stillActive[0].id == wOrigId && stillActive[0].status == .graded && stillActive[0].bandOverall == 7.0)
        }}

        // (2b) Reused Koolearn :note: ID retake on graded Writing with a substantive new essay archives graded row & activates new row!
        let wRetake = CapturedWritingDraft(
            taskType: .task2, testName: "剑16 Test 2 Task 2",
            promptText: "Discuss public transit investment.", essayText: essayRetake,
            wordCount: 240, durationSec: 2200, captureFingerprint: noteFp,
            sourceUrl: "https://liuxue.koolearn.com/ielts/write/answer/?id=4193"
        )
        let richBeforeWRetake = try db.fetchPersistedCaptureRichness(forFingerprint: noteFp, fallbackDraft: .writing(wRetake))
        precondition(PracticeStudioView.shouldPresentAgainstPersisted(richBeforeWRetake, draft: .writing(wRetake), attachmentStore: db.attachmentStore))
        let wRetakeId = try db.saveCaptureDraft(.writing(wRetake))
        precondition(wRetakeId != wOrigId, "Substantive retake under reused :note: FP on graded row must archive old row and insert new active row")
        let activeWriting = try db.fetchWritingSubmissions()
        let allWriting = try db.fetchWritingSubmissions(includeArchived: true)
        precondition(activeWriting.count == 1 && activeWriting[0].id == wRetakeId && activeWriting[0].essayText == essayRetake)
        let archivedOrig = allWriting.first(where: {{ $0.id == wOrigId }})!
        precondition(archivedOrig.attemptStatus == .archived && archivedOrig.status == .graded && archivedOrig.bandOverall == 7.0 && archivedOrig.essayText == essayOriginal)

        // Subsequent revisit with the new active retake's essay suppresses cleanly (active-first ordering!)
        let richAfterWRetake = try db.fetchPersistedCaptureRichness(forFingerprint: noteFp, fallbackDraft: .writing(wRetake))
        precondition(richAfterWRetake?.matchedRecordId == wRetakeId && richAfterWRetake?.isArchivedMatch == false)
        precondition(!PracticeStudioView.shouldPresentAgainstPersisted(richAfterWRetake, draft: .writing(wRetake), attachmentStore: db.attachmentStore))

        // (3) Graded Speaking practice retake on deterministic entity FP `koolearn:speaking:q:4179`
        let spFp = "koolearn:speaking:q:4179"
        let oldAudioRel = "attachments/audio/sp_orig_q1.mp3"
        let newAudioRel = "attachments/audio/sp_retake_q1.mp3"
        let baseDir = URL(fileURLWithPath: dbPath).deletingLastPathComponent()
        for rel in [oldAudioRel, newAudioRel] {{
            let full = baseDir.appendingPathComponent(rel)
            try FileManager.default.createDirectory(at: full.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data("ID3\\u{{03}}\\u{{00}}".utf8).write(to: full)
        }}

        let spOrig = CapturedSpeakingDraft(
            topicTitle: "剑16 Test 1 Part 1 · Work or study", partScope: "part1", practicedDate: "2026-12-08",
            questions: [
                CapturedSpeakingQuestionDraft(
                    part: 1, turnOrder: 1, sourceQuestionKey: "ielts--c16_ky_t1_p1__1",
                    examinerQuestion: "Who do you spend most of your time studying with?",
                    questionAudioUrl: "https://daxue-oss.koocdn.com/q1.mp3", questionAudioLocalPath: oldAudioRel,
                    userAudioUrl: "https://daxue-cos.koocdn.com/chuguo/website/2026/12/08/ieltsRecord_1796700000001.mp3",
                    userAudioLocalPath: oldAudioRel, userAudioDurationSec: 28.0
                ),
            ],
            captureFingerprint: spFp, sourceUrl: "https://liuxue.koolearn.com/ielts/speak/answer?id=4179"
        )
        let spOrigId = try db.saveCaptureDraft(.speaking(spOrig))
        execSQL(dbPath, "UPDATE speaking_sessions SET status='graded', band_overall=6.5, fc_score=6.5, lr_score=6.5, gra_score=6.5, p_score=6.5, review_json='{{\\"verdict\\":\\"keep_sp\\"}}' WHERE id=\\(spOrigId);")
        execSQL(dbPath, "UPDATE speaking_turns SET user_transcript='Original graded transcript', analysis_json='{{\\"summary\\":\\"Q1 graded\\"}}' WHERE session_id=\\(spOrigId);")

        // Same-audio revisit on graded `koolearn:speaking:q:4179` must NOT archive or wipe graded turns
        let spSameId = try db.saveCaptureDraft(.speaking(spOrig))
        precondition(spSameId == spOrigId, "Same-audio revisit on graded speaking session must keep spOrigId")
        let turnsAfterSame = try db.fetchSpeakingTurns(sessionId: spOrigId)
        precondition(turnsAfterSame.count == 1 && turnsAfterSame[0].userTranscript == "Original graded transcript")

        // Brand-new recording on same entity FP `koolearn:speaking:q:4179` MUST archive graded session and save new active retake!
        let spRetake = CapturedSpeakingDraft(
            topicTitle: "剑16 Test 1 Part 1 · Work or study", partScope: "part1", practicedDate: "2026-12-12",
            questions: [
                CapturedSpeakingQuestionDraft(
                    part: 1, turnOrder: 1, sourceQuestionKey: "ielts--c16_ky_t1_p1__1",
                    examinerQuestion: "Who do you spend most of your time studying with?",
                    questionAudioUrl: "https://daxue-oss.koocdn.com/q1.mp3", questionAudioLocalPath: newAudioRel,
                    userAudioUrl: "https://daxue-cos.koocdn.com/chuguo/website/2026/12/12/ieltsRecord_1797100000999.mp3",
                    userAudioLocalPath: newAudioRel, userAudioDurationSec: 31.0
                ),
            ],
            captureFingerprint: spFp, sourceUrl: "https://liuxue.koolearn.com/ielts/speak/answer?id=4179"
        )
        let richBeforeSpRetake = try db.fetchPersistedCaptureRichness(forFingerprint: spFp, fallbackDraft: .speaking(spRetake))
        precondition(PracticeStudioView.shouldPresentAgainstPersisted(richBeforeSpRetake, draft: .speaking(spRetake), attachmentStore: db.attachmentStore))
        let spRetakeId = try db.saveCaptureDraft(.speaking(spRetake))
        precondition(spRetakeId != spOrigId, "Genuine retake with new audio on graded koolearn:speaking:q:4179 must archive old session and create new active session!")

        let activeSp = try db.fetchSpeakingSessions()
        let allSp = try db.fetchSpeakingSessions(includeArchived: true)
        precondition(activeSp.count == 1 && activeSp[0].id == spRetakeId, "Strictly 1 active speaking session expected")
        let archivedSp = allSp.first(where: {{ $0.id == spOrigId }})!
        precondition(archivedSp.attemptStatus == .archived && archivedSp.status == .graded && archivedSp.bandOverall == 6.5)
        let archivedTurns = try db.fetchSpeakingTurns(sessionId: spOrigId)
        precondition(archivedTurns.count == 1 && archivedTurns[0].userTranscript == "Original graded transcript", "Archived graded speaking turns must remain 100% intact")
        let activeTurns = try db.fetchSpeakingTurns(sessionId: spRetakeId)
        precondition(activeTurns.count == 1 && activeTurns[0].userAudioUrl.contains("1797100000999"), "Active retake must persist the new recording!")

        // Revisit after retake save must suppress cleanly (no infinite toast loop!)
        let richAfterSpRetake = try db.fetchPersistedCaptureRichness(forFingerprint: spFp, fallbackDraft: .speaking(spRetake))
        precondition(richAfterSpRetake?.matchedRecordId == spRetakeId && richAfterSpRetake?.isArchivedMatch == false)
        precondition(!PracticeStudioView.shouldPresentAgainstPersisted(richAfterSpRetake, draft: .speaking(spRetake), attachmentStore: db.attachmentStore))

        // NEW-4: Archived immutable Speaking :result: attempt still suppresses with .archivedAttempt
        let spImmOld = CapturedSpeakingDraft(
            topicTitle: "剑17 Test 1 Part 2", partScope: "part2", practicedDate: "2026-12-08",
            questions: [CapturedSpeakingQuestionDraft(
                part: 2, turnOrder: 1, sourceQuestionKey: "ielts--c17_ky_t1_p2",
                examinerQuestion: "Describe a park.",
                userAudioUrl: "https://daxue-cos.koocdn.com/chuguo/website/2026/12/08/ieltsRecord_1796700000501.mp3",
                userAudioLocalPath: oldAudioRel
            )],
            captureFingerprint: "koolearn:speaking:result:88501", sourceUrl: "https://liuxue.koolearn.com/ielts/speak/result?test=88501"
        )
        let spImmOldId = try db.saveCaptureDraft(.speaking(spImmOld))
        execSQL(dbPath, "UPDATE speaking_sessions SET status='graded', band_overall=7.0 WHERE id=\\(spImmOldId);")
        let spImmNew = CapturedSpeakingDraft(
            topicTitle: "剑17 Test 1 Part 2", partScope: "part2", practicedDate: "2026-12-10",
            questions: [CapturedSpeakingQuestionDraft(
                part: 2, turnOrder: 1, sourceQuestionKey: "ielts--c17_ky_t1_p2",
                examinerQuestion: "Describe a park.",
                userAudioUrl: "https://daxue-cos.koocdn.com/chuguo/website/2026/12/10/ieltsRecord_1796900000502.mp3",
                userAudioLocalPath: newAudioRel
            )],
            captureFingerprint: "koolearn:speaking:result:88502", sourceUrl: "https://liuxue.koolearn.com/ielts/speak/result?test=88502"
        )
        let spImmNewId = try db.saveCaptureDraft(.speaking(spImmNew))
        precondition(spImmNewId != spImmOldId)
        let archivedImmRich = try db.fetchPersistedCaptureRichness(forFingerprint: spImmOld.captureFingerprint, fallbackDraft: .speaking(spImmOld))
        precondition(archivedImmRich?.dedupMatchKind == .archivedAttempt && archivedImmRich?.isArchivedMatch == true)
        precondition(!PracticeStudioView.shouldPresentAgainstPersisted(archivedImmRich, draft: .speaking(spImmOld), attachmentStore: db.attachmentStore))
        let revisitImmId = try db.saveCaptureDraft(.speaking(spImmOld))
        precondition(revisitImmId == spImmOldId, "Archived immutable speaking result must never resurrect")
        print("OK")
    }}
}}
"""
        out = compile_and_run_swift(
            tmp_path,
            "graded_retake_safety_probe",
            swift_code,
            modules=("IELTSViews", "IELTSWeb", "IELTSData"),
            frameworks=UI_FRAMEWORKS,
            parse_as_library=True,
        )
        assert out.strip() == "OK"


class TestColdRestartE2EDedupAndRouteScopedReload:
    def test_cold_restart_all_four_skills_zero_duplicates_and_route_scoped_reload(self, tmp_path: Path) -> None:
        db_path = tmp_path / "cold_restart_e2e.db"
        init_db(db_path)

        # Build 4 realistic Koolearn payloads (Listening, Reading, Writing, Speaking)
        listening_payload = {
            "source_url": "https://liuxue.koolearn.com/ielts/listen/result/?test=71001",
            "page_title": "剑18 Test 2 Part 1",
            "skill_hint": "listening",
            "source_fingerprint": "koolearn:listening:result:71001",
            "dom": {
                "title": "剑18 Test 2 Part 1",
                "question_rows": [
                    {"q_num": i, "part": 1, "user_answer": f"ans{i}", "correct_answer": f"ans{i}", "is_correct": True}
                    for i in range(1, 11)
                ],
            },
        }
        reading_payload = {
            "source_url": "https://liuxue.koolearn.com/ielts/read/result/?test=72001",
            "page_title": "剑18 Test 2 Passage 1",
            "skill_hint": "reading",
            "source_fingerprint": "koolearn:reading:result:72001",
            "dom": {
                "title": "剑18 Test 2 Passage 1",
                "question_rows": [
                    {"q_num": i, "part": 1, "user_answer": "TRUE", "correct_answer": "TRUE", "is_correct": True}
                    for i in range(1, 14)
                ],
            },
        }
        writing_payload = {
            "source_url": "https://liuxue.koolearn.com/ielts/write/result/?id=4195&test=73001",
            "page_title": "剑18 Test 2 Task 2",
            "skill_hint": "writing",
            "source_fingerprint": "koolearn:writing:result:73001:task2",
            "dom": {
                "title": "剑18 Test 2 Task 2",
                "writing": {
                    "task_type": "task2",
                    "prompt_text": "Discuss remote work.",
                    "essay_text": "Remote work has reshaped modern employment by offering flexibility while introducing collaboration challenges.",
                    "word_count": 14,
                    "duration_sec": 1800,
                },
            },
        }
        speaking_payload = json.loads(
            (FIXTURES_DIR / "koolearn_speaking_cam16_part1_answer.json").read_text(encoding="utf-8")
        )

        # Warm the DB with all 4 skills first (simulating Session 1 before app quit)
        payload_paths: list[str] = []
        for idx, p in enumerate((listening_payload, reading_payload, writing_payload, speaking_payload)):
            run_cli_json(["save-capture"], payload=p, db_path=db_path)
            pf = tmp_path / f"cold_payload_{idx}.json"
            pf.write_text(json.dumps(p, ensure_ascii=False), encoding="utf-8")
            payload_paths.append(str(pf))

        # Pre-cache Speaking turn audio files so cold restart tests dedup against a fully cached warm DB
        with open_conn(db_path) as conn:
            turn_ids = [
                r[0] for r in conn.execute("SELECT id FROM speaking_turns WHERE TRIM(user_audio_url) != '';").fetchall()
            ]
            assert len(turn_ids) > 0
            for tid in turn_ids:
                rel = f"attachments/audio/cold_turn_{tid}.mp3"
                full = db_path.parent / rel
                full.parent.mkdir(parents=True, exist_ok=True)
                full.write_bytes(b"ID3\x03\x00\x00\x00\x00\x00\x01")
                conn.execute(
                    "UPDATE speaking_turns SET user_audio_local_path = ?, question_audio_local_path = ? WHERE id = ?;",
                    (rel, rel, tid),
                )
            conn.commit()

        # Simulate cold app restart: fresh KoolearnWebController (fresh UserDefaults), fresh Parser, fresh Coordinator, cleared Session!
        swift_code = f"""
import Foundation
import IELTSData
import IELTSWeb
import IELTSViews

@main
struct ColdRestartAndReloadProbe {{
    @MainActor
    static func main() async throws {{
        PracticeAutoCaptureSession.shared.clearAllDismissed()
        let db = try DatabaseManager(path: {json.dumps(str(db_path))})
        let recorder = ObservabilityRecorder(database: db, sessionId: "sess-cold-restart", flushBatchSize: 100, flushIntervalSeconds: 60.0)
        let suiteName = "cold.restart.probe.\\(UUID().uuidString)"
        let ud = UserDefaults(suiteName: suiteName)!
        defer {{ ud.removePersistentDomain(forName: suiteName) }}

        let webController = KoolearnWebController(userDefaults: ud)
        webController.configureDatabaseManager(db)
        webController.configureAttachmentStore(db.attachmentStore)
        let coord = PracticeAutoCaptureCoordinator()
        var presentedCount = 0
        var speakingSavedCount = 0
        coord.configure(
            webController: webController, databaseManager: db, observabilityRecorder: recorder,
            isActive: true, isPresentingSheet: false,
            onPresentDraft: {{ _, _, _ in presentedCount += 1 }},
            onSpeakingAutoSaved: {{ _, _, _, _, _ in speakingSavedCount += 1 }}
        )
        webController.onAutoCaptureDetectedWithContext = {{ draft, fp, ctx in
            coord.handleAutoCaptureDetected(draft: draft, fingerprint: fp, runContext: ctx)
        }}
        webController.onExplicitReloadRoute = {{ routeURL, routeKey in
            coord.handleExplicitReload(routeURL: routeURL ?? webController.currentURL, routeKey: routeKey)
        }}

        let payloadFiles: [String] = {json.dumps(payload_paths)}
        for path in payloadFiles {{
            let raw = try String(contentsOfFile: path, encoding: .utf8)
            webController.receiveAutoCaptureMessage(raw)
        }}
        try await Task.sleep(nanoseconds: 500_000_000)
        _ = await recorder.flushNow()

        precondition(presentedCount == 0, "Cold restart revisit must produce 0 phantom sheets, got \\(presentedCount)")
        precondition(speakingSavedCount == 0, "Cold restart revisit must produce 0 speaking toasts, got \\(speakingSavedCount)")
        let lCount = try db.fetchPracticeLogs(skill: .listening, includeArchived: true).count
        let rCount = try db.fetchPracticeLogs(skill: .reading, includeArchived: true).count
        let wCount = try db.fetchWritingSubmissions(includeArchived: true).count
        let sCount = try db.fetchSpeakingSessions(includeArchived: true).count
        precondition(lCount == 1 && rCount == 1 && wCount == 1 && sCount == 1, "Counts: \\(lCount)/\\(rCount)/\\(wCount)/\\(sCount)")

        // Verify route-scoped explicit reload clears ONLY the reloaded route's dismissal!
        let urlA = "https://liuxue.koolearn.com/ielts/read/result/?test=91001"
        let urlB = "https://liuxue.koolearn.com/ielts/read/result/?test=91002"
        let draftA = CapturedObjectiveTestDraft(
            skill: .reading, testName: "剑19 Test 1 Passage 1", practicedDate: "2026-12-10",
            rawScore: 10, bandScore: nil, totalQuestions: 13, partBreakdown: ["p1": 10],
            items: [CapturedQuestionDraft(qNum: 1, part: 1, questionText: "Q1", userAnswer: "T", correctAnswer: "T", isCorrect: true)],
            captureFingerprint: "koolearn:reading:result:91001", sourceUrl: urlA
        )
        let draftB = CapturedObjectiveTestDraft(
            skill: .reading, testName: "剑19 Test 1 Passage 2", practicedDate: "2026-12-10",
            rawScore: 10, bandScore: nil, totalQuestions: 13, partBreakdown: ["p2": 10],
            items: [CapturedQuestionDraft(qNum: 14, part: 2, questionText: "Q14", userAnswer: "T", correctAnswer: "T", isCorrect: true)],
            captureFingerprint: "koolearn:reading:result:91002", sourceUrl: urlB
        )
        let scoreA = CaptureRichnessScore.evaluate(.objectiveTest(draftA))
        let scoreB = CaptureRichnessScore.evaluate(.objectiveTest(draftB))
        PracticeAutoCaptureSession.shared.recordDismissed(fingerprint: draftA.captureFingerprint, richness: scoreA, draft: .objectiveTest(draftA), routeURL: urlA)
        PracticeAutoCaptureSession.shared.recordDismissed(fingerprint: draftB.captureFingerprint, richness: scoreB, draft: .objectiveTest(draftB), routeURL: urlB)
        precondition(PracticeAutoCaptureSession.shared.shouldSuppress(fingerprint: draftA.captureFingerprint, incomingRichness: scoreA, draft: .objectiveTest(draftA)))
        precondition(PracticeAutoCaptureSession.shared.shouldSuppress(fingerprint: draftB.captureFingerprint, incomingRichness: scoreB, draft: .objectiveTest(draftB)))

        // Trigger onExplicitReloadRoute for route A only
        webController.onExplicitReloadRoute?(URL(string: urlA), KoolearnWebController.canonicalRouteKey(for: URL(string: urlA)))
        precondition(!PracticeAutoCaptureSession.shared.shouldSuppress(fingerprint: draftA.captureFingerprint, incomingRichness: scoreA, draft: .objectiveTest(draftA)),
                     "Reloaded route A must have its dismissal cleared")
        precondition(PracticeAutoCaptureSession.shared.shouldSuppress(fingerprint: draftB.captureFingerprint, incomingRichness: scoreB, draft: .objectiveTest(draftB)),
                     "Unrelated route B must STAY dismissed after reloading route A")
        print("OK")
    }}
}}
"""
        out = compile_and_run_swift(
            tmp_path,
            "cold_restart_reload_probe",
            swift_code,
            modules=("IELTSViews", "IELTSWeb", "IELTSData"),
            frameworks=UI_FRAMEWORKS,
            parse_as_library=True,
        )
        assert out.strip() == "OK"
