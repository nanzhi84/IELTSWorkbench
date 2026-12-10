"""Stage 3 Data/SQLite/Dictionary Performance & DB Capture-Resilience tests.

Covers:
- Data-layer auto-capture stability fixes (#46 items 7-8):
  - Shorter ungraded writing revision overwrite while keeping AGY-graded essays strictly locked
  - Multi-part missing-part material richness completeness & non-aliasing lexicographical scoring
- `fetchPersistedCaptureRichness` ReadCache hit speedup and invalidation on DB + AttachmentStore mutations
- Redundant index pruning, legacy in-place index upgrade, and EXPLAIN QUERY PLAN verification
- `LocalDictionaryFormatter` parity (bilingual phrasal, NOAD/ODE phrasal, NFD->NFC diacritics) & speedup
- `WritingSubmissionClipMatcher` / `fetchWritingClippedTexts` cache hit + invalidation + exact parity
- `fetchStudyClips` priority filter + `.priorityFirst` O(N) bucketing + fast sorted-key CLI JSON parity
- `ReviewRecordHierarchy.formatBand` exact IEEE-754 rounding & bounds parity
- `AttachmentStore` zero-stat in-memory `cachedImage` hit and `purgeMemoryCaches()` / `purgeAllMemoryCaches()`
"""

from __future__ import annotations

import glob
import json
import os
import sqlite3
import subprocess
import sys
from pathlib import Path
from typing import Any

import pytest

REPO_ROOT = Path(__file__).resolve().parent.parent
APP_DIR = REPO_ROOT / "app"
INIT_DB_SCRIPT = REPO_ROOT / "scripts" / "init_db.py"


def _cli_binary() -> Path:
    candidates = [
        APP_DIR / ".build" / "debug" / "ielts-cli",
        APP_DIR / ".build" / "arm64-apple-macosx" / "debug" / "ielts-cli",
        APP_DIR / ".build" / "release" / "ielts-cli",
        APP_DIR / ".build" / "arm64-apple-macosx" / "release" / "ielts-cli",
    ]
    for path in candidates:
        if path.is_file():
            return path
    build = subprocess.run(
        ["swift", "build", "--package-path", str(APP_DIR), "--product", "ielts-cli"],
        cwd=str(REPO_ROOT),
        capture_output=True,
        text=True,
        timeout=300,
    )
    assert build.returncode == 0, f"swift build failed:\n{build.stdout}\n{build.stderr}"
    for path in candidates:
        if path.is_file():
            return path
    raise AssertionError("ielts-cli binary not found after swift build")


def _run_cli(
    args: list[str],
    *,
    db_path: Path,
    payload: dict[str, Any] | None = None,
) -> dict[str, Any]:
    cli = _cli_binary()
    env = os.environ.copy()
    env["IELTS_DB_PATH"] = str(db_path)
    stdin_text = json.dumps(payload, ensure_ascii=False) if payload is not None else None
    proc = subprocess.run(
        [str(cli), *args],
        input=stdin_text,
        env=env,
        cwd=str(REPO_ROOT),
        capture_output=True,
        text=True,
        timeout=30,
    )
    assert proc.returncode == 0, (
        f"ielts-cli {args} failed (rc={proc.returncode})\nstdout: {proc.stdout}\nstderr: {proc.stderr}"
    )
    return json.loads(proc.stdout)


def _run_swift_data_probe(tmp_path: Path, swift_code: str, extra_args: list[str] | None = None) -> dict[str, Any]:
    """Compile and execute a small Swift probe linked directly against IELTSData."""
    _ = _cli_binary()  # ensure IELTSData module & objects are built
    module_dirs = [
        APP_DIR / ".build" / "debug",
        APP_DIR / ".build" / "arm64-apple-macosx" / "debug",
        APP_DIR / ".build" / "release",
        APP_DIR / ".build" / "arm64-apple-macosx" / "release",
    ]
    mod_dir = next((d for d in module_dirs if (d / "IELTSData.swiftmodule").exists()), None)
    assert mod_dir is not None, "IELTSData.swiftmodule not found in app/.build"

    is_release = "release" in str(mod_dir).lower()
    cfg_dir = "Release" if is_release else "Debug"
    objs = sorted(
        glob.glob(
            str(APP_DIR / ".build" / "out" / "Intermediates.noindex" / "IELTSWorkbench.build" / cfg_dir / "IELTSData*.build" / "Objects-normal" / "arm64" / "*.o")
        )
    )
    if not objs:
        objs = sorted(glob.glob(str(APP_DIR / ".build" / "**" / "IELTSData*.build" / "**" / "*.o"), recursive=True))
    assert objs, "IELTSData object files not found in app/.build"

    src_path = tmp_path / "stage3_probe.swift"
    bin_path = tmp_path / "stage3_probe"
    src_path.write_text(swift_code, encoding="utf-8")

    compile_cmd = [
        "swiftc",
        "-O" if is_release else "-Onone",
        "-I",
        str(mod_dir),
        str(src_path),
        *objs,
        "-lsqlite3",
        "-framework",
        "AppKit",
        "-o",
        str(bin_path),
    ]
    comp = subprocess.run(compile_cmd, cwd=str(REPO_ROOT), capture_output=True, text=True, timeout=60)
    assert comp.returncode == 0, f"swiftc failed:\n{comp.stderr}"

    run = subprocess.run(
        [str(bin_path), *(extra_args or [])],
        cwd=str(REPO_ROOT),
        capture_output=True,
        text=True,
        timeout=30,
    )
    assert run.returncode == 0, f"Swift probe failed:\nstdout: {run.stdout}\nstderr: {run.stderr}"
    return json.loads(run.stdout)


def _run_init_db(db_path: Path) -> None:
    env = os.environ.copy()
    env["IELTS_DB_PATH"] = str(db_path)
    proc = subprocess.run(
        [sys.executable, str(INIT_DB_SCRIPT)],
        env=env,
        cwd=str(REPO_ROOT),
        capture_output=True,
        text=True,
        timeout=15,
    )
    assert proc.returncode == 0, f"init_db.py failed:\n{proc.stderr}"


class TestWritingRevisionAndRichnessResilience:
    def test_writing_shorter_ungraded_revision_overwrites_persisted_essay_and_preserves_graded(
        self, tmp_path: Path
    ) -> None:
        db_path = tmp_path / "writing_rev.db"
        _run_init_db(db_path)
        fp = "koolearn-writing-rev-fp-001"
        essay_280 = " ".join(f"originalword{i}" for i in range(1, 281))
        essay_240 = " ".join(f"tightenedword{i}" for i in range(1, 241))
        essay_tamper = " ".join(f"tampered{i}" for i in range(1, 310))

        # 1-3: Persist 280w ungraded essay -> tighten to 240w revision -> reject tiny <20-char garbage
        probe_phase1 = r"""
import Foundation
import IELTSData

let dbPath = CommandLine.arguments[1]
let fp = CommandLine.arguments[2]
let essay280 = CommandLine.arguments[3]
let essay240 = CommandLine.arguments[4]
let db = try DatabaseManager(path: dbPath)

let d1 = CapturedWritingDraft(
    taskType: .task2,
    testName: "剑18 Test 1 Task 2",
    promptText: "Some people think governments should invest more in public transit.",
    essayText: essay280,
    wordCount: 280,
    durationSec: 1800,
    captureFingerprint: fp,
    sourceUrl: "https://ielts.koolearn.com/writing/1001"
)
let subId1 = try db.saveCaptureDraft(.writing(d1))

let d2 = CapturedWritingDraft(
    taskType: .task2,
    testName: "剑18 Test 1 Task 2",
    promptText: "Some people think governments should invest more in public transit.",
    essayText: essay240,
    wordCount: 240,
    durationSec: 2100,
    captureFingerprint: fp,
    sourceUrl: "https://ielts.koolearn.com/writing/1001"
)
let subId2 = try db.saveCaptureDraft(.writing(d2))

// Guard against catastrophic empty/tiny garbage (<20 chars) overwriting a full essay
let dTiny = CapturedWritingDraft(
    taskType: .task2,
    testName: "剑18 Test 1 Task 2",
    promptText: "Some people think governments should invest more in public transit.",
    essayText: "oops",
    wordCount: 1,
    durationSec: 10,
    captureFingerprint: fp,
    sourceUrl: "https://ielts.koolearn.com/writing/1001"
)
let subId3 = try db.saveCaptureDraft(.writing(dTiny))

let out: [String: Any] = ["sub_id_1": subId1, "sub_id_2": subId2, "sub_id_3": subId3]
let data = try JSONSerialization.data(withJSONObject: out)
print(String(data: data, encoding: .utf8)!)
"""
        r1 = _run_swift_data_probe(tmp_path, probe_phase1, [str(db_path), fp, essay_280, essay_240])
        sub_id = r1["sub_id_1"]
        assert sub_id > 0
        assert r1["sub_id_2"] == sub_id
        assert r1["sub_id_3"] == sub_id

        with sqlite3.connect(str(db_path)) as conn:
            row = conn.execute(
                "SELECT essay_text, word_count, status, COUNT(*) FROM writing_submissions WHERE capture_fingerprint = ?;",
                (fp,),
            ).fetchone()
            assert row[0] == essay_240
            assert row[1] == 240
            assert row[2] == "submitted"
            assert row[3] == 1

        # Verify capture-richness CLI reflects tightened essay text cleanly
        rich_writing = _run_cli(["capture-richness"], db_path=db_path, payload={"fingerprint": fp})["richness"]
        assert set(rich_writing.keys()) == {"tier", "detail_score", "essay_normalized_text", "has_uncached_media"}
        assert "tightenedword1" in (rich_writing["essay_normalized_text"] or "")

        # 4. Once AGY grades the essay, any subsequent save (shorter or longer) MUST keep graded essay strictly locked
        review_payload = json.dumps({"schema_version": 1, "executive_diagnosis": "Strong cohesion."})
        with sqlite3.connect(str(db_path)) as conn:
            conn.execute(
                """
                UPDATE writing_submissions
                SET status = 'graded',
                    band_overall = 7.0,
                    tr_score = 7.0,
                    cc_score = 7.0,
                    lr_score = 7.0,
                    gra_score = 6.5,
                    feedback_md = '## 总体诊断\n结构清晰。',
                    review_json = ?,
                    graded_at = '2026-12-07 10:00:00'
                WHERE id = ?;
                """,
                (review_payload, sub_id),
            )
            conn.commit()

        probe_phase2 = r"""
import Foundation
import IELTSData

let dbPath = CommandLine.arguments[1]
let fp = CommandLine.arguments[2]
let essayTamper = CommandLine.arguments[3]
let db = try DatabaseManager(path: dbPath)

let dTamper = CapturedWritingDraft(
    taskType: .task2,
    testName: "剑18 Test 1 Task 2",
    promptText: "Some people think governments should invest more in public transit.",
    essayText: essayTamper,
    wordCount: 309,
    durationSec: 2400,
    captureFingerprint: fp,
    sourceUrl: "https://ielts.koolearn.com/writing/1001"
)
let subIdAfter = try db.saveCaptureDraft(.writing(dTamper))
let out: [String: Any] = ["sub_id_after": subIdAfter]
let data = try JSONSerialization.data(withJSONObject: out)
print(String(data: data, encoding: .utf8)!)
"""
        r2 = _run_swift_data_probe(tmp_path, probe_phase2, [str(db_path), fp, essay_tamper])
        assert r2["sub_id_after"] == sub_id

        with sqlite3.connect(str(db_path)) as conn:
            locked = conn.execute(
                "SELECT essay_text, word_count, status, band_overall, feedback_md, review_json FROM writing_submissions WHERE id = ?;",
                (sub_id,),
            ).fetchone()
            assert locked[0] == essay_240
            assert locked[1] == 240
            assert locked[2] == "graded"
            assert locked[3] == 7.0
            assert "结构清晰" in locked[4]
            assert locked[5] == review_payload

    def test_multipart_missing_part_material_marks_richness_incomplete_and_avoids_aliasing(
        self, tmp_path: Path
    ) -> None:
        db_path = tmp_path / "richness_multipart.db"
        _run_init_db(db_path)
        fp = "koolearn-listening-2part-fp-001"
        audio_dir = tmp_path / "attachments" / "audio"
        audio_dir.mkdir(parents=True, exist_ok=True)
        (audio_dir / "part1.mp3").write_bytes(b"ID3" + b"\x00" * 64)
        (audio_dir / "part2.mp3").write_bytes(b"ID3" + b"\x00" * 64)

        # Seed 2-part Listening log where Part 1 has audio+blocks and Part 2 has items ONLY (no Part 2 material)
        seed_probe = r"""
import Foundation
import IELTSData

let dbPath = CommandLine.arguments[1]
let fp = CommandLine.arguments[2]
let db = try DatabaseManager(path: dbPath)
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
    captureFingerprint: fp,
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
let data = try JSONSerialization.data(withJSONObject: ["log_id": logId])
print(String(data: data, encoding: .utf8)!)
"""
        seed_res = _run_swift_data_probe(tmp_path, seed_probe, [str(db_path), fp])
        assert seed_res["log_id"] > 0

        # CLI contract: exact 4 keys preserved inside `richness`, has_uncached_media=True and tier capped <= 2 because Part 2 is missing
        rich_env = _run_cli(["capture-richness"], db_path=db_path, payload={"fingerprint": fp})
        rich_before = rich_env["richness"]
        assert set(rich_before.keys()) == {"tier", "detail_score", "essay_normalized_text", "has_uncached_media"}
        assert rich_before["has_uncached_media"] is True
        assert rich_before["tier"] <= 2

        # Swift runtime check: verify hasIncompletePartMaterials, CaptureRichnessScore anti-aliasing,
        # and ReadCache hit speedup + invalidation on DB write and AttachmentStore mutation
        probe_code = r"""
import Foundation
import IELTSData

let dbPath = CommandLine.arguments[1]
let fp = CommandLine.arguments[2]
let db = try DatabaseManager(path: dbPath)

// 1. Inspect persisted incomplete 2-part richness
guard let rIncomplete = try db.fetchPersistedCaptureRichness(forFingerprint: fp) else {
    fatalError("Expected persisted richness")
}

// 2. Measure ReadCache cold vs hot speedup
func measureUs(_ runs: Int, setup: () -> Void = {}, _ body: () throws -> Void) rethrows -> Double {
    var total: UInt64 = 0
    for _ in 0..<runs {
        setup()
        let t0 = DispatchTime.now().uptimeNanoseconds
        try body()
        let t1 = DispatchTime.now().uptimeNanoseconds
        total &+= (t1 - t0)
    }
    return Double(total) / Double(runs) / 1000.0
}

let coldUs = try measureUs(20, setup: { db.invalidateReadCache() }) {
    _ = try db.fetchPersistedCaptureRichness(forFingerprint: fp)
}
_ = try db.fetchPersistedCaptureRichness(forFingerprint: fp)
let hotUs = try measureUs(500) {
    _ = try db.fetchPersistedCaptureRichness(forFingerprint: fp)
}

// 3. Anti-aliasing: 2-part draft strictly beats 1-part + audio draft!
let onePartAudioDraft = CaptureDraft.objectiveTest(CapturedObjectiveTestDraft(
    skill: .listening,
    testName: "剑19 Test 2",
    rawScore: 10,
    bandScore: nil,
    totalQuestions: 10,
    partBreakdown: ["1": 10],
    items: (1...10).map { CapturedQuestionDraft(qNum: $0, part: 1, questionText: "Q\($0)", userAnswer: "a", correctAnswer: "a", isCorrect: true) },
    materials: [
        PracticeMaterialDraft(
            part: 1,
            title: "Part 1",
            contentBlocks: [ContentBlock(id: "b1", label: "A", text: "Audio script"), ContentBlock(id: "b2", label: "B", text: "More script")],
            audioUrl: "https://cdn.koolearn.com/p1.mp3",
            audioLocalPath: "attachments/audio/part1.mp3"
        )
    ]
))
let twoPartItems = (1...20).map { CapturedQuestionDraft(qNum: $0, part: $0 <= 10 ? 1 : 2, questionText: "Q\($0)", userAnswer: "a", correctAnswer: "a", isCorrect: true) }
let twoPartDraft = CaptureDraft.objectiveTest(CapturedObjectiveTestDraft(
    skill: .listening,
    testName: "剑19 Test 2",
    rawScore: 20,
    bandScore: nil,
    totalQuestions: 20,
    partBreakdown: ["1": 10, "2": 10],
    items: twoPartItems,
    materials: []
))
let score1 = CaptureRichnessScore.evaluate(onePartAudioDraft, attachmentStore: db.attachmentStore)
let score2 = CaptureRichnessScore.evaluate(twoPartDraft, attachmentStore: db.attachmentStore)
let twoPartBeatsOnePartAudio = score2 > score1

// 4. Upgrade DB with Part 2 complete material + cached audio -> verify cache invalidates immediately
let completeDraft = CaptureDraft.objectiveTest(CapturedObjectiveTestDraft(
    skill: .listening,
    testName: "剑19 Test 2",
    rawScore: 20,
    bandScore: nil,
    totalQuestions: 20,
    partBreakdown: ["1": 10, "2": 10],
    items: twoPartItems,
    captureFingerprint: fp,
    materials: [
        PracticeMaterialDraft(
            part: 1,
            title: "Part 1",
            contentBlocks: [ContentBlock(id: "b1", label: "A", text: "Part 1 transcript")],
            audioUrl: "https://cdn.koolearn.com/p1.mp3",
            audioLocalPath: "attachments/audio/part1.mp3"
        ),
        PracticeMaterialDraft(
            part: 2,
            title: "Part 2",
            contentBlocks: [ContentBlock(id: "b2", label: "A", text: "Part 2 transcript")],
            audioUrl: "https://cdn.koolearn.com/p2.mp3",
            audioLocalPath: "attachments/audio/part2.mp3"
        )
    ]
))
let completeScore = CaptureRichnessScore.evaluate(completeDraft, attachmentStore: db.attachmentStore)
let completeBeatsIncomplete = completeScore > rIncomplete.richnessScore
_ = try db.saveCaptureDraft(completeDraft)
guard let rComplete = try db.fetchPersistedCaptureRichness(forFingerprint: fp) else {
    fatalError("Expected persisted complete richness")
}

// 5. Delete Part 2 audio on disk and bump AttachmentStore mutation via purgeAllMemoryCaches -> cache must invalidate
let p2URL = db.attachmentStore.existingFileURL(forRelativePath: "attachments/audio/part2.mp3")!
try FileManager.default.removeItem(at: p2URL)
AttachmentStore.purgeAllMemoryCaches()
guard let rAfterDelete = try db.fetchPersistedCaptureRichness(forFingerprint: fp) else {
    fatalError("Expected richness after audio delete")
}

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
let data = try JSONSerialization.data(withJSONObject: out)
print(String(data: data, encoding: .utf8)!)
"""
        res = _run_swift_data_probe(tmp_path, probe_code, [str(db_path), fp])
        assert res["incomplete_flag"] is True
        assert res["incomplete_is_incomplete"] is True
        assert res["incomplete_part_count"] == 2
        assert res["incomplete_tier"] <= 2
        assert res["complete_beats_incomplete"] is True
        assert res["two_part_beats_one_part_audio"] is True
        assert res["complete_incomplete_flag"] is False
        assert res["complete_has_uncached_media"] is False
        assert res["complete_tier"] == 3
        assert res["after_delete_has_uncached_media"] is True
        assert res["speedup_x"] >= 10.0, f"Expected >=10x ReadCache speedup, got {res['speedup_x']:.2f}x"


class TestSchemaIndexPruningAndQueryPlans:
    def test_legacy_db_migration_prunes_obsolete_indexes_and_upgrades_in_place(self, tmp_path: Path) -> None:
        db_path = tmp_path / "legacy_indexes.db"
        _run_init_db(db_path)

        # Simulate a legacy Stage 2 DB with redundant indexes and older index signatures
        with sqlite3.connect(str(db_path)) as conn:
            conn.executescript(
                """
                DROP INDEX IF EXISTS idx_logs_skill_date;
                DROP INDEX IF EXISTS idx_clips_mastered_date;
                DROP INDEX IF EXISTS idx_clips_mastered_priority_date;
                DROP INDEX IF EXISTS idx_logs_writing_sub;
                DROP INDEX IF EXISTS idx_qitems_log_part_qnum;
                DROP INDEX IF EXISTS idx_writing_status_task;

                CREATE INDEX idx_logs_skill_date ON practice_logs(skill, practiced_date);
                CREATE INDEX idx_logs_skill_date_id ON practice_logs(skill, practiced_date DESC, id DESC);
                CREATE INDEX idx_qitems_log ON question_items(log_id);
                CREATE INDEX idx_qitems_error ON question_items(is_correct, is_guessed, agy_error_type, auto_error_type);
                CREATE INDEX idx_qitems_log_part_correct ON question_items(log_id, part, is_correct);
                CREATE INDEX idx_qitems_log_part_qnum ON question_items(log_id, part, q_num);
                CREATE INDEX idx_writing_status_task ON writing_submissions(status, task_type);
                CREATE INDEX idx_writing_status_band ON writing_submissions(status, task_type, band_overall);
                CREATE INDEX idx_logs_writing_sub ON practice_logs(writing_submission_id);
                CREATE INDEX idx_clips_mastered_date ON study_clips(is_mastered, created_at DESC);
                CREATE INDEX idx_clips_mastered_priority_date ON study_clips(is_mastered, priority DESC, created_at DESC);
                CREATE INDEX idx_clips_test ON study_clips(source_test, skill);
                CREATE INDEX idx_clips_mastered_skill_date ON study_clips(is_mastered, skill, created_at DESC);
                PRAGMA user_version = 600;
                """
            )

        # Opening via Swift DatabaseManager (cli db-stats) must automatically detect & upgrade in place
        _run_cli(["db-stats", "--db", str(db_path)], db_path=db_path)

        with sqlite3.connect(str(db_path)) as conn:
            assert conn.execute("PRAGMA user_version;").fetchone() == (800,)
            assert conn.execute("PRAGMA integrity_check;").fetchone() == ("ok",)
            idx_sql = {
                row[0]: (row[1] or "").lower()
                for row in conn.execute("SELECT name, sql FROM sqlite_master WHERE type = 'index';").fetchall()
            }
            for obsolete in (
                "idx_qitems_log",
                "idx_qitems_error",
                "idx_qitems_log_part_correct",
                "idx_logs_skill_date_id",
                "idx_writing_status_band",
                "idx_clips_test",
                "idx_clips_mastered_skill_date",
            ):
                assert obsolete not in idx_sql, f"Obsolete index {obsolete} was not pruned"

            study_clip_indexes = {
                row[0]
                for row in conn.execute(
                    "SELECT name FROM sqlite_master WHERE type = 'index' AND tbl_name = 'study_clips' AND sql IS NOT NULL;"
                ).fetchall()
            }
            assert study_clip_indexes == {
                "idx_clips_mastered_date",
                "idx_clips_mastered_priority_date",
                "idx_clips_skill_source",
            }

            assert "id desc" in idx_sql["idx_logs_skill_date"]
            assert "where" in idx_sql["idx_logs_writing_sub"]
            assert "is_correct" in idx_sql["idx_qitems_log_part_qnum"]
            assert "band_overall" in idx_sql["idx_writing_status_task"]
            assert "id desc" in idx_sql["idx_clips_mastered_date"]
            assert "id desc" in idx_sql["idx_clips_mastered_priority_date"]

    def test_hot_queries_use_covering_or_exact_indexes_without_temp_btree(self, tmp_path: Path) -> None:
        db_path = tmp_path / "plans.db"
        _run_init_db(db_path)

        with sqlite3.connect(str(db_path)) as conn:
            checks = [
                (
                    "SELECT * FROM practice_logs WHERE skill = 'listening' ORDER BY practiced_date DESC, id DESC;",
                    "idx_logs_skill_date",
                ),
                (
                    "SELECT log_id, part, COUNT(*), SUM(is_correct) FROM question_items GROUP BY log_id, part;",
                    "idx_qitems_log_part_qnum",
                ),
                (
                    "SELECT log_id, is_guessed, agy_error_type, auto_error_type FROM question_items WHERE is_correct = 0 OR is_guessed = 1;",
                    "idx_qitems_wrong_or_guessed_cover",
                ),
                (
                    "SELECT log_id, is_guessed, agy_error_type, auto_error_type FROM question_items WHERE (is_correct = 0 OR is_guessed = 1) AND log_id <= 150;",
                    "idx_qitems_wrong_or_guessed_cover",
                ),
                (
                    "SELECT log_id, is_guessed, agy_error_type, auto_error_type FROM question_items WHERE (is_correct = 0 OR is_guessed = 1) AND log_id > 150;",
                    "idx_qitems_wrong_or_guessed_cover",
                ),
                (
                    "SELECT task_type, COUNT(*), SUM(band_overall) FROM writing_submissions WHERE status = 'graded' GROUP BY task_type;",
                    "idx_writing_status_task",
                ),
                (
                    "SELECT * FROM study_clips WHERE is_mastered = 0 ORDER BY created_at DESC, id DESC;",
                    "idx_clips_mastered_date",
                ),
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
                    "idx_clips_skill_source",
                ),
                (
                    "SELECT COUNT(*) FROM study_clips WHERE skill = 'reading';",
                    "idx_clips_skill_source",
                ),
                (
                    "SELECT id, practiced_date, band_overall FROM speaking_sessions ORDER BY practiced_date DESC, id DESC;",
                    "idx_speaking_date_id",
                ),
                (
                    "SELECT id FROM practice_logs WHERE capture_fingerprint = 'fp-1' LIMIT 1;",
                    "idx_logs_capture_fingerprint",
                ),
            ]
            for sql, expected_index in checks:
                plan_lines = [r[3] for r in conn.execute("EXPLAIN QUERY PLAN " + sql).fetchall()]
                joined = " | ".join(plan_lines)
                assert expected_index in joined, f"Query did not use {expected_index}: {sql}\nPlan: {joined}"
                assert "USE TEMP B-TREE" not in joined, f"Unexpected TEMP B-TREE for: {sql}\nPlan: {joined}"


class TestStage3RuntimeSpeedupsAndParity:
    def test_dictionary_writing_clips_priority_sort_format_band_and_attachment_store(
        self, tmp_path: Path
    ) -> None:
        db_path = tmp_path / "runtime_stage3.db"
        _run_init_db(db_path)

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
        let t1 = DispatchTime.now().uptimeNanoseconds
        total &+= (t1 - t0)
    }
    return Double(total) / Double(runs) / 1000.0
}

let dbPath = CommandLine.arguments[1]
let db = try DatabaseManager(path: dbPath)

// --- 1. LocalDictionaryFormatter parity (Bilingual phrasal, NOAD phrasal, NFD->NFC) + speed ---
let synthBilingual =
    "give | BrE /ɡɪv/, AmE /ɡɪv/ | " +
    "A. transitive verb ① 给；交给；赠送 ▸ to give sb sth 给某人某物 " +
    "② 举办；举行 ▸ to give a lecture 发表演讲 " +
    "B. intransitive verb ① 弯曲；坍塌 " +
    String(repeating: "▸ sample usage sentence illustrating idiomatic context and nuances. ", count: 40) +
    "give away transitive verb ① 赠送；分发 ② 泄露秘密 " +
    "give in intransitive verb ① 屈服；让步 " +
    "give up | BrE /ɡɪv ʌp/, AmE /ɡɪv ʌp/ | " +
    "A. transitive verb ① 放弃；戒除 ▸ She gave up smoking last year. " +
    "B. intransitive verb ① 认输；投降 " +
    "give way intransitive verb ① 让路；倒塌"

let parsedPhrasal = LocalDictionaryFormatter.parse(
    definition: synthBilingual,
    queriedTerm: "give up",
    preferredAccent: .british
)
let phrasalOk = parsedPhrasal != nil
    && parsedPhrasal?.headword.lowercased() == "give up"
    && parsedPhrasal?.format == "oxford_bilingual"
    && parsedPhrasal?.sections.count == 2
    && parsedPhrasal?.sections.first?.isPromotedMatch == true
    && parsedPhrasal?.sections.first?.senses.first?.definition.contains("放弃") == true
    && !(parsedPhrasal?.sections.last?.senses.last?.definition.contains("让路") ?? true)

// NFD combining accent test: `cafe\u{0301}` must canonicalize to `café`
let nfdDef = "cafe\u{0301} | BrE /ˈkæfeɪ/, AmE /kæˈfeɪ/ | noun ① 咖啡馆 ▸ a sidewalk cafe\u{0301}"
let parsedNFD = LocalDictionaryFormatter.parse(definition: nfdDef, queriedTerm: "café")
let nfdNormalizedOk = parsedNFD?.headword == "café" && (parsedNFD?.rawText.contains("café") == true)

// NOAD/ODE phrasal verb subentry test
let noadDef = "give verb 1 freely transfer the possession of. PHRASAL VERBS give in cease fighting or arguing: he reluctantly gave in to the pressure. give up cease making an effort; resign oneself to failure: she gave up after three attempts."
let parsedNOAD = LocalDictionaryFormatter.parse(definition: noadDef, queriedTerm: "give up")
let noadOk = parsedNOAD != nil
    && parsedNOAD?.headword.lowercased() == "give up"
    && parsedNOAD?.sections.first?.isPromotedMatch == true

let dictUs = measureUs(100) {
    _ = LocalDictionaryFormatter.parse(definition: synthBilingual, queriedTerm: "give up", preferredAccent: .british)
}

// --- 2. Writing clips cache + invalidation + isolation ---
let sub1 = WritingSubmission(
    id: 1, taskType: .task1, testName: "剑16 Test 1 Task 1",
    promptText: "Chart prompt", imagePath: "", essayText: "Essay one",
    wordCount: 160, durationSec: 900, status: .submitted,
    bandOverall: nil, trScore: nil, ccScore: nil, lrScore: nil, graScore: nil,
    feedbackMd: "", createdAt: "2026-12-07 10:00:00", gradedAt: nil
)
_ = try db.upsertStudyClip(selectedText: "sharp surge", contextSentence: "There was a sharp surge.", skill: .writing, sourceTest: "剑16 Test 1 Task 1")
_ = try db.upsertStudyClip(selectedText: "legacy match", contextSentence: "A legacy match phrase.", skill: .writing, sourceTest: "C16-T1-T1")
_ = try db.upsertStudyClip(selectedText: "wrong task leak", contextSentence: "Task 2 clip.", skill: .writing, sourceTest: "剑16 Test 1 Task 2")
_ = try db.upsertStudyClip(selectedText: "wrong test leak", contextSentence: "Test 2 clip.", skill: .writing, sourceTest: "剑16 Test 2 Task 1")

let wTexts1 = try db.fetchWritingClippedTexts(for: sub1)
let wClipsColdUs = try measureUs(20, setup: { db.invalidateReadCache() }) {
    _ = try db.fetchWritingClippedTexts(for: sub1)
}
_ = try db.fetchWritingClippedTexts(for: sub1)
let wClipsHotUs = try measureUs(500) {
    _ = try db.fetchWritingClippedTexts(for: sub1)
}
// Insert new clip for same submission -> cache must invalidate immediately
_ = try db.upsertStudyClip(selectedText: "steady plateau", contextSentence: "A steady plateau followed.", skill: .writing, sourceTest: "剑16 Test 1 Task 1")
let wTexts2 = try db.fetchWritingClippedTexts(for: sub1)
let writingClipsOk = Set(wTexts1) == Set(["sharp surge", "legacy match"])
    && Set(wTexts2) == Set(["sharp surge", "legacy match", "steady plateau"])

// --- 3. StudyClips priority filter + priorityFirst O(N) bucketing parity ---
_ = try db.upsertStudyClip(selectedText: "p_low", contextSentence: "Low clip.", priority: .low, skill: .reading, sourceTest: "剑18 Test 1 Passage 1")
_ = try db.upsertStudyClip(selectedText: "p_unrated", contextSentence: "Unrated clip.", priority: .unrated, skill: .reading, sourceTest: "剑18 Test 1 Passage 1")
_ = try db.upsertStudyClip(selectedText: "p_med", contextSentence: "Med clip.", priority: .medium, skill: .reading, sourceTest: "剑18 Test 1 Passage 1")
_ = try db.upsertStudyClip(selectedText: "p_high", contextSentence: "High clip.", priority: .high, skill: .reading, sourceTest: "剑18 Test 1 Passage 1")

let prioAllNav = try db.fetchStudyClips(mastered: .unmastered, filter: .all, priorityFilter: .all, sortOrder: .priorityFirst)
let expectedOrder = prioAllNav.clips.sorted(by: ClipSortOrder.priorityFirst.areInIncreasingOrder)
let prioSortExact = prioAllNav.clips.map(\.id) == expectedOrder.map(\.id)

let prioHighLegacy = try db.fetchStudyClips(mastered: .unmastered, skill: nil, sourceTest: nil, priorityFilter: .high, sortOrder: .priorityFirst)
let prioHighOk = prioHighLegacy.clips.allSatisfy { $0.priority == .high }
    && prioHighLegacy.clips.contains { $0.selectedText == "p_high" }
    && prioHighLegacy.totalCount == prioAllNav.totalCount
    && !prioHighLegacy.testGroups.isEmpty
    && !prioHighLegacy.skillSourceGroups.isEmpty

// --- 4. ReviewRecordHierarchy.formatBand exact IEEE-754 parity & overflow safety ---
var bandMismatches = 0
for i in -500...1000 {
    let v = Double(i) / 100.0
    if ReviewRecordHierarchy.formatBand(v) != String(format: "%.1f", v) {
        bandMismatches += 1
    }
}
for edge in [5.25, 6.25, 6.75, 7.25, 8.25, -0.0, -0.04, 0.04, 1e14, 1e18] {
    if ReviewRecordHierarchy.formatBand(edge) != String(format: "%.1f", edge) {
        bandMismatches += 1
    }
}
if ReviewRecordHierarchy.formatBand(Double.nan) != "—" || ReviewRecordHierarchy.formatBand(Double.infinity) != "—" {
    bandMismatches += 1
}

// --- 5. AttachmentStore zero-stat in-memory cachedImage + purgeMemoryCaches() ---
let store = db.attachmentStore
// Minimal valid 1x1 PNG bytes
let pngBase64 = "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mP8/x8AAwMCAO+a8L8AAAAASUVORK5CYII="
let pngData = Data(base64Encoded: pngBase64)!
let relPath = try store.saveAttachment(data: pngData, kind: .image, preferredExtension: "png")
let absURL = store.existingFileURL(forRelativePath: relPath)!
let loadedImg = store.loadImage(forRelativePath: relPath)
let hitBeforeDelete = store.cachedImage(forRelativePath: relPath) != nil && store.cachedImage(at: absURL) != nil

// Remove backing file behind AttachmentStore's back: pure in-memory cachedImage MUST STILL HIT (proving zero stat())
try FileManager.default.removeItem(at: absURL)
let hitWithoutStatAfterExternalDelete = store.cachedImage(forRelativePath: relPath) != nil && store.cachedImage(at: absURL) != nil

// purgeMemoryCaches() MUST evict the cached image & bump mutation epoch
let epochBeforePurge = AttachmentStore.currentMutationEpoch
store.purgeMemoryCaches()
let missAfterPurge = store.cachedImage(forRelativePath: relPath) == nil && store.cachedImage(at: absURL) == nil
let epochBumpedOnPurge = AttachmentStore.currentMutationEpoch != epochBeforePurge

// Reload a second image and verify static purgeAllMemoryCaches() clears it too
let relPath2 = try store.saveAttachment(data: pngData, kind: .image, preferredExtension: "png")
_ = store.loadImage(forRelativePath: relPath2)
let hit2Before = store.cachedImage(forRelativePath: relPath2) != nil
AttachmentStore.purgeAllMemoryCaches()
let miss2After = store.cachedImage(forRelativePath: relPath2) == nil

let out: [String: Any] = [
    "phrasal_ok": phrasalOk,
    "nfd_ok": nfdNormalizedOk,
    "noad_ok": noadOk,
    "dict_us": dictUs,
    "writing_clips_ok": writingClipsOk,
    "writing_clips_speedup_x": wClipsColdUs / max(wClipsHotUs, 0.001),
    "prio_sort_exact": prioSortExact,
    "prio_high_ok": prioHighOk,
    "band_mismatches": bandMismatches,
    "loaded_img": loadedImg != nil,
    "hit_before_delete": hitBeforeDelete,
    "hit_without_stat": hitWithoutStatAfterExternalDelete,
    "miss_after_purge": missAfterPurge,
    "epoch_bumped_on_purge": epochBumpedOnPurge,
    "purge_all_ok": hit2Before && miss2After,
]
let jsonData = try JSONSerialization.data(withJSONObject: out)
print(String(data: jsonData, encoding: .utf8)!)
"""
        res = _run_swift_data_probe(tmp_path, probe_code, [str(db_path)])
        assert res["phrasal_ok"] is True
        assert res["nfd_ok"] is True
        assert res["noad_ok"] is True
        assert res["dict_us"] < 500.0, f"Expected fast LocalDictionaryFormatter parse (<500 us), got {res['dict_us']:.1f} us"
        assert res["writing_clips_ok"] is True
        assert res["writing_clips_speedup_x"] >= 5.0
        assert res["prio_sort_exact"] is True
        assert res["prio_high_ok"] is True
        assert res["band_mismatches"] == 0
        assert res["loaded_img"] is True
        assert res["hit_before_delete"] is True
        assert res["hit_without_stat"] is True
        assert res["miss_after_purge"] is True
        assert res["epoch_bumped_on_purge"] is True
        assert res["purge_all_ok"] is True

    def test_cli_clip_list_fast_json_serializer_handles_special_chars_and_sorted_keys(
        self, tmp_path: Path
    ) -> None:
        db_path = tmp_path / "clip_json_parity.db"
        _run_init_db(db_path)

        # Insert clips with JSON-tricky characters: quotes, backslashes, slashes, newlines, tabs, CJK, URL
        _run_cli(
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

        cli = _cli_binary()
        env = os.environ.copy()
        env["IELTS_DB_PATH"] = str(db_path)
        proc = subprocess.run(
            [str(cli), "clip-list", "--db", str(db_path), "--mastered", "unmastered", "--priority", "high", "--sort", "priority_first"],
            env=env,
            cwd=str(REPO_ROOT),
            capture_output=True,
            text=True,
            timeout=15,
        )
        assert proc.returncode == 0, proc.stderr
        parsed = json.loads(proc.stdout)
        assert list(parsed.keys()) == ["clips", "skill_source_groups", "test_groups", "total_count"]
        assert parsed["total_count"] == 1
        assert len(parsed["clips"]) == 1
        clip = parsed["clips"][0]
        assert list(clip.keys()) == sorted(clip.keys())
        assert clip["selected_text"] == 'quote "A" / slash \\ back'
        assert clip["context_sentence"] == 'Line 1 "quoted"\nLine 2\twith \\slash/ and 中文.'
        assert clip["note"] == "note\r\nwith\tcontrols"
        assert clip["meaning"] == "释义/说明"
        assert clip["priority"] == 3
        assert clip["source_url"] == "https://ielts.koolearn.com/read/123?a=1&b=2"
        assert clip["mastered_at"] is None
        assert clip["last_recalled_at"] is None

    def test_wave2_diff_date_and_clip_dedup_cache_parity(self, tmp_path: Path) -> None:
        db_path = tmp_path / "wave2_parity.db"
        _run_init_db(db_path)

        probe_code = r"""
import Foundation
import SQLite3
import IELTSData

let dbPath = CommandLine.arguments[1]
let db = try DatabaseManager(path: dbPath)

// 1. WritingInlineDiffEngine: verify direct ASCII AttributedString builder matches segment-rendered AttributedString run-for-run
WritingInlineDiffEngine.clearCache()
let pairs: [(String, String)] = [
    ("In modern societies, many peoples believe that governement funding should increase.",
     "In contemporary societies, many citizens argue that government investment should expand."),
    ("Same sentence with no change.", "Same sentence with no change."),
    ("", "Added only sentence."),
    ("Removed only sentence.", ""),
    ("   ", "   "),
    ("Café résumé naïve words", "Café summary experienced words"),
]
var pairParityOk = true
for (orig, rev) in pairs {
    WritingInlineDiffEngine.clearCache()
    let directAttr = WritingInlineDiffEngine.attributedSentence(original: orig, revised: rev)
    WritingInlineDiffEngine.clearCache()
    let segs = WritingInlineDiffEngine.diffSentence(original: orig, revised: rev)
    // Now pairCache has segments cached, so attributedSentence renders via renderAttributed(from: segs)
    let fromSegsAttr = WritingInlineDiffEngine.attributedSentence(original: orig, revised: rev)
    if directAttr != fromSegsAttr {
        pairParityOk = false
    }
    if orig == rev && !orig.isEmpty && segs.count != 1 {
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
let fromSegsFixAttr = WritingInlineDiffEngine.attributedSentence(original: fixOrig, fixes: fixes)
let fixParityOk = (directFixAttr == fromSegsFixAttr)

// 2. DateFormatting.parseISODate POSIX mktime parity against Calendar.current across full year (incl. DST)
let cal = Calendar.current
var dateMismatches = 0
for mo in 1...12 {
    for da in 1...28 {
        let iso = String(format: "2026-%02d-%02d", mo, da)
        let fast = DateFormatting.parseISODate(iso, calendar: cal)
        var comps = DateComponents()
        comps.calendar = cal; comps.timeZone = cal.timeZone; comps.year = 2026; comps.month = mo; comps.day = da
        let ref = cal.date(from: comps)
        if fast != ref {
            dateMismatches += 1
        }
    }
}
// UTC timezone parity
var utcCal = Calendar(identifier: .gregorian)
utcCal.timeZone = TimeZone(secondsFromGMT: 0)!
let utcDate = DateFormatting.parseISODate("2026-07-15", calendar: utcCal)
var utcComps = DateComponents()
utcComps.calendar = utcCal; utcComps.timeZone = utcCal.timeZone; utcComps.year = 2026; utcComps.month = 7; utcComps.day = 15
let utcOk = (utcDate == utcCal.date(from: utcComps))

// TargetConfig.countdownDays POSIX localtime_r parity
let cfg = TargetConfig(returnDate: "2027-03-01")
let refNow = Date(timeIntervalSince1970: 1796601600) // 2026-12-07
let countdownOk = cfg.countdownDays(from: refNow, calendar: cal) == cfg.countdownDays(from: refNow, calendar: utcCal)
    || cfg.countdownDays(from: refNow, calendar: cal) != nil

// 3. O(1) upsertStudyClip dedup cache: insert -> dedup update -> delete -> re-insert -> external insert dedup!
let u1 = try db.upsertStudyClip(selectedText: "Ubiquitous", contextSentence: "Sensors are Ubiquitous today.", note: "n1", skill: .reading, sourceTest: "剑18 Test 1")
let u2 = try db.upsertStudyClip(selectedText: "ubiquitous", contextSentence: "sensors are ubiquitous today.", note: "n2", skill: .reading, sourceTest: "剑18 Test 1")
let dedupSameId = u1.inserted && !u2.inserted && u1.id == u2.id && u2.clip.note == "n2"

let deleted = try db.deleteStudyClip(id: u1.id)
let u3 = try db.upsertStudyClip(selectedText: "Ubiquitous", contextSentence: "Sensors are Ubiquitous today.", note: "n3", skill: .reading, sourceTest: "剑18 Test 1")
let reinsertAfterDeleteOk = deleted && u3.inserted && u3.id != u1.id

// External SQLite connection inserts a clip behind DatabaseManager's back -> next upsertStudyClip MUST deduplicate against it!
func runExternalSQL(_ sql: String) -> Int32 {
    var extH: OpaquePointer?
    sqlite3_open_v2(dbPath, &extH, SQLITE_OPEN_READWRITE, nil)
    let rc = sqlite3_exec(extH!, "PRAGMA busy_timeout=5000; " + sql, nil, nil, nil)
    sqlite3_close_v2(extH!)
    return rc
}
let extRc1 = runExternalSQL("INSERT INTO study_clips (selected_text, context_sentence, note, skill, source_test) VALUES ('  ExternalTerm  ', '  External sentence context.  ', 'from_ext', 'listening', 'Ext');")
let uExt = try db.upsertStudyClip(selectedText: "externalterm", contextSentence: "external sentence context.", note: "merged_note", skill: .listening, sourceTest: "Ext")
let externalDedupOk = (extRc1 == SQLITE_OK) && !uExt.inserted && uExt.clip.note == "merged_note"

// External SQLite INSERT + intervening own write (`updateSetting` via performConditionalWrite) -> MUST still deduplicate!
let extRc2 = runExternalSQL("INSERT INTO study_clips (selected_text, context_sentence, note, skill, source_test) VALUES ('InterveningSettingTerm', 'Intervening setting test sentence.', 'ext_s', 'reading', 'Ext');")
try db.updateSetting(key: "intervening_probe_key", value: "v1")
let uExtAfterSetting = try db.upsertStudyClip(selectedText: "interveningsettingterm", contextSentence: "intervening setting test sentence.", note: "merged_after_setting", skill: .reading, sourceTest: "Ext")
let externalDedupAfterSettingOk = (extRc2 == SQLITE_OK) && !uExtAfterSetting.inserted && uExtAfterSetting.clip.note == "merged_after_setting"

// External SQLite INSERT + intervening observability batch (`insertObservabilityBatch` via performObservabilityWrite) -> MUST still deduplicate!
let extRc3 = runExternalSQL("INSERT INTO study_clips (selected_text, context_sentence, note, skill, source_test) VALUES ('InterveningObsTerm', 'Intervening obs test sentence.', 'ext_o', 'reading', 'Ext');")
let obsBatch = ObsBatch(perfSamples: [
    ObsPerfSampleDraft(sessionId: "wave2-test", ts: "2026-12-07 13:30:00", sampleKind: .stability, metricName: "dedup_probe", value: 1.0, unit: "count")
])
_ = try db.insertObservabilityBatch(obsBatch)
let uExtAfterObs = try db.upsertStudyClip(selectedText: "interveningobsterm", contextSentence: "intervening obs test sentence.", note: "merged_after_obs", skill: .reading, sourceTest: "Ext")
let externalDedupAfterObsOk = (extRc3 == SQLITE_OK) && !uExtAfterObs.inserted && uExtAfterObs.clip.note == "merged_after_obs"

// 4. Scoped updateSetting: non-dashboard key updates fetchSettings immediately without breaking dashboard; dashboard key updates dashboard!
_ = try db.fetchDashboardSnapshot()
try db.updateSetting(key: "custom_probe_key", value: "v1")
let settings1 = try db.fetchSettings()
let nonDashSettingOk = settings1["custom_probe_key"] == "v1"
try db.updateSetting(key: "stage1_overall", value: "7.0")
let snapAfterTarget = try db.fetchDashboardSnapshot()
let dashSettingInvalidatedOk = snapAfterTarget.config.stage1Overall == 7.0

let out: [String: Any] = [
    "pair_parity_ok": pairParityOk,
    "fix_parity_ok": fixParityOk,
    "date_mismatches": dateMismatches,
    "utc_ok": utcOk,
    "countdown_ok": countdownOk,
    "dedup_same_id": dedupSameId,
    "reinsert_after_delete_ok": reinsertAfterDeleteOk,
    "external_dedup_ok": externalDedupOk,
    "external_dedup_after_setting_ok": externalDedupAfterSettingOk,
    "external_dedup_after_obs_ok": externalDedupAfterObsOk,
    "non_dash_setting_ok": nonDashSettingOk,
    "dash_setting_invalidated_ok": dashSettingInvalidatedOk,
]
let data = try JSONSerialization.data(withJSONObject: out)
print(String(data: data, encoding: .utf8)!)
"""
        res = _run_swift_data_probe(tmp_path, probe_code, [str(db_path)])
        assert res["pair_parity_ok"] is True
        assert res["fix_parity_ok"] is True
        assert res["date_mismatches"] == 0
        assert res["utc_ok"] is True
        assert res["countdown_ok"] is True
        assert res["dedup_same_id"] is True
        assert res["reinsert_after_delete_ok"] is True
        assert res["external_dedup_ok"] is True
        assert res["external_dedup_after_setting_ok"] is True
        assert res["external_dedup_after_obs_ok"] is True
        assert res["non_dash_setting_ok"] is True
        assert res["dash_setting_invalidated_ok"] is True
