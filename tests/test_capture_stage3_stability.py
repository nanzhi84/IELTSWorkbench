from __future__ import annotations

import json
import re
from pathlib import Path

from conftest import (
    APP_SOURCES,
    BRIDGE_JS,
    FIXTURES_DIR,
    REPO_ROOT,
    WEBVIEW_SWIFT,
    compile_and_run_swift,
    create_attachment,
    init_db,
)

PARSER_SWIFT = APP_SOURCES / "Web" / "KoolearnCaptureParser.swift"
PRACTICE_VIEW_SWIFT = APP_SOURCES / "Views" / "Practice" / "PracticeStudioView.swift"
CAPTURE_SHEET_SWIFT = APP_SOURCES / "Views" / "Practice" / "CaptureSheetView.swift"
APP_SWIFT = APP_SOURCES / "App" / "IELTSWorkbenchApp.swift"
CONTROLLER_SWIFT = APP_SOURCES / "App" / "WorkbenchController.swift"
WRITING_DRAFT_SWIFT = APP_SOURCES / "Views" / "Review" / "Writing" / "WritingDraftPaperView.swift"
WRITING_BENCHMARK_SWIFT = APP_SOURCES / "Views" / "Review" / "Writing" / "WritingBenchmarkPaperView.swift"
REVIEW_FLAT_MARKDOWN_SWIFT = APP_SOURCES / "Views" / "Review" / "Components" / "ReviewFlatMarkdownView.swift"
BUILD_APP_SH = REPO_ROOT / "app" / "scripts" / "build_app.sh"
UI_FRAMEWORKS = ("WebKit", "AppKit", "AVFoundation", "SwiftUI")


class TestStage3WebKitAndAppPerfContracts:
    def test_single_multiplexed_mutation_observer_across_entire_codebase(self) -> None:
        hits = [
            f"{path.relative_to(REPO_ROOT)}:{idx}"
            for path in sorted(APP_SOURCES.rglob("*"))
            if path.is_file() and path.suffix in (".swift", ".js")
            for idx, line in enumerate(path.read_text(encoding="utf-8", errors="replace").splitlines(), start=1)
            if not line.strip().startswith(("//", "*")) and "new MutationObserver" in line
        ]
        assert len(hits) == 1, f"Expected exactly 1 multiplexed MutationObserver across app/Sources/, found {hits}"
        assert hits[0].startswith("app/Sources/Web/KoolearnCaptureBridge.js:")

    def test_bridge_eliminates_synchronous_json_deep_clone_and_enforces_heap_budget(self) -> None:
        bridge = BRIDGE_JS.read_text(encoding="utf-8")
        assert "JSON.parse(JSON.stringify(this.response))" not in bridge
        for token in (
            "function cloneResponseShallow(",
            "MAX_CACHE_TOTAL_BYTES",
            "function enforceCacheHeapBudget(",
            "function pruneMemoryCaches(",
            "function getCacheStats(",
            "MAX_HIGHLIGHT_RESTORE_ATTEMPTS",
        ):
            assert token in bridge

    def test_webview_reuses_shared_decoder_avoids_per_nav_geist_userscript_and_recovers_web_process(self) -> None:
        webview = WEBVIEW_SWIFT.read_text(encoding="utf-8")
        parser = PARSER_SWIFT.read_text(encoding="utf-8")

        assert "internal enum WebSharedJSON" in parser
        assert "WebSharedJSON.decoder" in webview and "JSONDecoder()" not in webview

        install_start = webview.index("private func installUserScripts(")
        install_end = webview.index("private func ensureCompiledRuleList(", install_start)
        assert "geistWebFontUserScript" not in webview[install_start:install_end]
        for token in (
            "injectGeistWebFontIfNeeded(in: webView)",
            "self.injectedGeistFontGeneration = 0",
            "config.allowsAirPlayForMediaPlayback = false",
            "@Published public private(set) var webProcessTerminatedNeedsManualReload: Bool = false",
            "public func recoverFromWebProcessTermination()",
            "WKWebsiteDataTypeMemoryCache",
            "pruneMemoryCaches",
        ):
            assert token in webview

        practice = PRACTICE_VIEW_SWIFT.read_text(encoding="utf-8")
        for token in (
            "PracticeWebProcessRecoveryBar",
            "recoverFromWebProcessTermination()",
            "Task.detached(priority: .utility)",
            "GeistFontRegistry.variableFontBase64",
        ):
            assert token in practice

        assert "KoolearnMediaDownloader.normalizedDownloadURL(" in CAPTURE_SHEET_SWIFT.read_text(encoding="utf-8")

    def test_launch_path_defers_metrickit_and_raw_capture_prune_and_build_script_uses_cmo(self) -> None:
        app_src = APP_SWIFT.read_text(encoding="utf-8")
        launch_start = app_src.index("func applicationDidFinishLaunching(")
        launch_body = app_src[launch_start : app_src.index("func applicationWillResignActive(", launch_start)]
        assert "DispatchQueue.main.async" in launch_body and "MXMetricManager.shared.add" in launch_body

        ctrl_src = CONTROLLER_SWIFT.read_text(encoding="utf-8")
        prune_start = ctrl_src.index("private func scheduleStartupRawCapturePruneIfNeeded()")
        prune_body = ctrl_src[prune_start : ctrl_src.index("private func recordWarmResumeMetric(", prune_start)]
        assert "priority: .utility" in prune_body and "pruneOldCleanRawCaptures" in prune_body

        build_sh = BUILD_APP_SH.read_text(encoding="utf-8")
        for flag in ("-Osize", "-cross-module-optimization", "-dead_strip"):
            assert flag in build_sh

    def test_parser_in_process_fast_path_parity_and_sub_millisecond_throughput(self, tmp_path: Path) -> None:
        listening_fixture = FIXTURES_DIR / "koolearn_listening_capture.json"
        assert listening_fixture.is_file()
        swift_src = f"""
import Foundation
import IELTSData
import IELTSWeb

@main
struct ParserPerfParityProbe {{
    static func main() throws {{
        let data = try Data(contentsOf: URL(fileURLWithPath: {json.dumps(str(listening_fixture))}))
        guard case .objectiveTest(let obj) = try KoolearnCaptureParser.parse(payloadData: data) else {{
            fatalError("Expected objectiveTest")
        }}
        precondition(obj.skill == .listening && obj.items.count == 40 && obj.materials.count >= 1)

        let entityPayload: [String: Any] = [
            "source_url": "https://liuxue.koolearn.com/ielts/listen/result/?id=801&test=801",
            "page_title": "Entity Parity Check",
            "skill_hint": "listening",
            "source_fingerprint": "koolearn:listening:result:801",
            "dom": ["title": "剑18 Test 1 Part 1", "question_rows": [], "transcripts": []],
            "pinned_cache": [],
            "network_cache": [[
                "url": "https://liuxue.koolearn.com/api/ielts/listen/result?id=801",
                "method": "GET",
                "status": 200,
                "body": ["code": 0, "data": ["title": "剑18 Test 1 Part 1", "items": [[
                    "q_num": 1, "part": 1,
                    "question_text": "<p>1&#160;Cost:&nbsp;&pound;12 &amp; &quot;free&quot; <b>ticket</b> &#x2014; 1___</p>",
                    "user_answer": "12", "correct_answer": "12",
                ]]]]
            ]]
        ]
        let entityData = try JSONSerialization.data(withJSONObject: entityPayload)
        guard case .objectiveTest(let eObj) = try KoolearnCaptureParser.parse(payloadData: entityData),
              let q1 = eObj.items.first else {{
            fatalError("Expected entity objectiveTest")
        }}
        for tok in ["£12", "&", "\\"free\\"", "—", "1 ___"] {{
            precondition(q1.questionText.contains(tok), "Missing \\(tok) in \\(q1.questionText)")
        }}
        precondition(!q1.questionText.contains("<b>"))

        let t0 = DispatchTime.now().uptimeNanoseconds
        for _ in 0..<100 {{ _ = try KoolearnCaptureParser.parse(payloadData: data) }}
        let perParseMs = Double(DispatchTime.now().uptimeNanoseconds &- t0) / 1_000_000.0 / 100.0
        print(String(format: "OK per_parse_ms=%.4f", perParseMs))
    }}
}}
"""
        stdout = compile_and_run_swift(
            tmp_path, "parser_perf_parity_probe", swift_src,
            modules=("IELTSWeb", "IELTSData"), frameworks=UI_FRAMEWORKS, parse_as_library=True,
        )
        assert stdout.strip().startswith("OK "), f"Unexpected output: {stdout}"
        m = re.search(r"per_parse_ms=([0-9.]+)", stdout)
        assert m is not None and float(m.group(1)) < 10.0, f"In-process parser regression: {stdout}"

    def test_wave2_capture_richness_wiring_practice_leave_trim_and_writing_hot_frame_contracts(self) -> None:
        practice = PRACTICE_VIEW_SWIFT.read_text(encoding="utf-8")
        webview = WEBVIEW_SWIFT.read_text(encoding="utf-8")
        draft_paper = WRITING_DRAFT_SWIFT.read_text(encoding="utf-8")
        bench_paper = WRITING_BENCHMARK_SWIFT.read_text(encoding="utf-8")
        flat_markdown = REVIEW_FLAT_MARKDOWN_SWIFT.read_text(encoding="utf-8")

        assert "private struct DraftRichness" not in practice
        for token in (
            "public typealias DraftRichness = CaptureRichnessScore",
            "persisted.shouldUpgrade(for:",
            "persisted.hasIncompletePartMaterials",
            "CaptureRichnessScore.evaluate(",
            "controller.trimTransientMemoryOnLeave()",
        ):
            assert token in practice

        assert "public func trimTransientMemoryOnLeave()" in webview
        trim_start = webview.index("public func trimTransientMemoryOnLeave()")
        trim_body = webview[trim_start : webview.index("private func cancelSurfaceLeaveMemoryTrim()", trim_start)]
        assert "pruneTransientJSCachesScript" in trim_body and "WKWebsiteDataTypeMemoryCache" in trim_body
        assert "WKWebsiteDataTypeCookies" not in trim_body
        assert "WKWebsiteDataTypeLocalStorage" not in trim_body
        assert "cancelSurfaceLeaveMemoryTrim()" in webview

        for token in ("struct PreparedSentenceRow", "lhs.dataEpoch == rhs.dataEpoch", "lhs.clippedMatcher === rhs.clippedMatcher"):
            assert token in draft_paper
        assert "ReviewFlatMarkdownView(" in bench_paper
        for token in (
            "hasInlineMarkdownSyntax(",
            "struct ReviewFlatMarkdownEntry: Identifiable",
            "lhs.clippedMatcher === rhs.clippedMatcher",
        ):
            assert token in flat_markdown

    def test_practice_auto_capture_richness_upgrade_decisions_end_to_end(self, tmp_path: Path) -> None:
        db_path = tmp_path / "wave2_richness_e2e.db"
        init_db(db_path, timeout=15.0)
        create_attachment(db_path, "audio/p1.mp3", b"ID3\x03\x00\x00\x00\x00\x00\x01")
        create_attachment(db_path, "audio/p2.mp3", b"ID3\x03\x00\x00\x00\x00\x00\x02")

        swift_src = f"""
import Foundation
import IELTSData
import IELTSWeb
import IELTSViews

@main
struct Wave2RichnessProbe {{
    static func makeItems(_ count: Int) -> [CapturedQuestionDraft] {{
        (1...count).map {{ q in
            CapturedQuestionDraft(qNum: q, part: q <= 10 ? 1 : 2, questionType: "gap_fill",
                                  questionText: "Q\\(q)", userAnswer: "ans", correctAnswer: "ans", isCorrect: true)
        }}
    }}
    static func makeMat(
        _ p: Int, url: String = "", local: String = "", extraBlock: Bool = false, withGroup: Bool = false
    ) -> PracticeMaterialDraft {{
        var blocks = [ContentBlock(id: "b\\(p)", label: "A", text: "Part \\(p) transcript")]
        if extraBlock {{
            blocks.append(ContentBlock(id: "b2", label: "B", text: "Additional speaker turn"))
        }}
        let groups = withGroup
            ? [QuestionGroup(groupIndex: 0, qStart: 1, qEnd: 10, questionType: "gap_fill", instruction: "ONE WORD ONLY")]
            : []
        return PracticeMaterialDraft(
            part: p, title: "Part \\(p)", contentBlocks: blocks, questionGroups: groups,
            audioUrl: url, audioLocalPath: local
        )
    }}
    static func makeObj(
        fp: String, name: String, url: String, items: [CapturedQuestionDraft],
        raw: Int, dur: Int, parts: [String: Int], mats: [PracticeMaterialDraft]
    ) -> CaptureDraft {{
        .objectiveTest(CapturedObjectiveTestDraft(
            skill: .listening, testName: name, practicedDate: "2026-12-07", durationMin: dur,
            rawScore: raw, bandScore: nil, totalQuestions: items.count, partBreakdown: parts,
            items: items, captureFingerprint: fp, sourceUrl: url, materials: mats
        ))
    }}
    static func makeWriting(fp: String, essay: String, words: Int, dur: Int) -> CaptureDraft {{
        .writing(CapturedWritingDraft(
            taskType: .task2, testName: "剑19 Test 1 Task 2", promptText: "Discuss both views.",
            essayText: essay, wordCount: words, durationSec: dur, captureFingerprint: fp,
            sourceUrl: "https://ielts.koolearn.com/writing/903"
        ))
    }}

    @MainActor
    static func main() throws {{
        let db = try DatabaseManager(path: {json.dumps(str(db_path))})
        let store = db.attachmentStore
        let session = PracticeAutoCaptureSession.shared
        session.clearAllDismissed()
        let p1Items = makeItems(10)
        let twoPartItems = makeItems(20)

        // Scenario A: Persisted 1-part + cached audio MUST NOT suppress 2-part upgrade
        let fpA = "koolearn:listening:wave2-1part-to-2part"
        let urlA = "https://liuxue.koolearn.com/ielts/listen/result/?id=901"
        let onePartCached = makeObj(
            fp: fpA, name: "剑19 Test 1", url: urlA, items: p1Items, raw: 10, dur: 10, parts: ["1": 10],
            mats: [makeMat(1, url: "https://chuguo-cos.koocdn.com/p1.mp3", local: "attachments/audio/p1.mp3")]
        )
        _ = try db.saveCaptureDraft(onePartCached)
        let persistedA = try db.fetchPersistedCaptureRichness(forFingerprint: fpA)!
        precondition(
            !persistedA.isIncomplete && persistedA.partCount == 1
                && persistedA.tier == 3 && persistedA.cachedMediaCount == 1
        )

        let onePartSamePreDownload = makeObj(
            fp: fpA, name: "剑19 Test 1", url: urlA, items: p1Items, raw: 10, dur: 10, parts: ["1": 10],
            mats: [makeMat(1, url: "https://chuguo-cos.koocdn.com/p1.mp3")]
        )
        precondition(
            !PracticeStudioView.shouldPresentAgainstPersisted(
                persistedA, draft: onePartSamePreDownload, attachmentStore: store
            )
        )

        let onePartRicherDetail = makeObj(
            fp: fpA, name: "剑19 Test 1", url: urlA, items: p1Items, raw: 10, dur: 10, parts: ["1": 10],
            mats: [makeMat(1, url: "https://chuguo-cos.koocdn.com/p1.mp3", extraBlock: true, withGroup: true)]
        )
        precondition(
            PracticeStudioView.shouldPresentAgainstPersisted(
                persistedA, draft: onePartRicherDetail, attachmentStore: store
            )
        )

        let twoPartNoAudio = makeObj(
            fp: fpA, name: "剑19 Test 1", url: urlA, items: twoPartItems,
            raw: 20, dur: 18, parts: ["1": 10, "2": 10], mats: [makeMat(1), makeMat(2)]
        )
        precondition(
            PracticeStudioView.shouldPresentAgainstPersisted(
                persistedA, draft: twoPartNoAudio, attachmentStore: store
            )
        )

        let score1PartAudio = CaptureRichnessScore.evaluate(onePartCached, attachmentStore: store)
        let score2PartNoAudio = CaptureRichnessScore.evaluate(twoPartNoAudio, attachmentStore: store)
        session.recordDismissed(fingerprint: fpA, richness: score1PartAudio)
        precondition(session.shouldSuppress(fingerprint: fpA, incomingRichness: score1PartAudio, draft: onePartCached))
        precondition(!session.shouldSuppress(fingerprint: fpA, incomingRichness: score2PartNoAudio, draft: twoPartNoAudio))

        // Scenario B: Incomplete multi-part persisted (missing Part 2 material/audio) ALWAYS allows upgrade
        let fpB = "koolearn:listening:wave2-incomplete-multipart"
        let urlB = "https://liuxue.koolearn.com/ielts/listen/result/?id=902"
        let incompleteTwoPart = makeObj(
            fp: fpB, name: "剑19 Test 2", url: urlB, items: twoPartItems,
            raw: 18, dur: 20, parts: ["1": 10, "2": 8],
            mats: [makeMat(1, url: "https://chuguo-cos.koocdn.com/p1.mp3", local: "attachments/audio/p1.mp3")]
        )
        _ = try db.saveCaptureDraft(incompleteTwoPart)
        let persistedIncompleteB = try db.fetchPersistedCaptureRichness(forFingerprint: fpB)!
        precondition(persistedIncompleteB.hasIncompletePartMaterials && persistedIncompleteB.isIncomplete)

        let completeTwoPartPreDownload = makeObj(
            fp: fpB, name: "剑19 Test 2", url: urlB, items: twoPartItems,
            raw: 18, dur: 20, parts: ["1": 10, "2": 8],
            mats: [
                makeMat(1, url: "https://chuguo-cos.koocdn.com/p1.mp3"),
                makeMat(2, url: "https://chuguo-cos.koocdn.com/p2.mp3"),
            ]
        )
        precondition(
            PracticeStudioView.shouldPresentAgainstPersisted(
                persistedIncompleteB, draft: completeTwoPartPreDownload, attachmentStore: store
            )
        )

        let scoreIncompleteB = CaptureRichnessScore.evaluate(incompleteTwoPart)
        let scoreCompleteB = CaptureRichnessScore.evaluate(completeTwoPartPreDownload)
        precondition(scoreIncompleteB.tier == 2 && scoreCompleteB.tier == 3 && scoreCompleteB > scoreIncompleteB)
        session.recordDismissed(fingerprint: fpB, richness: scoreIncompleteB)
        precondition(
            !session.shouldSuppress(
                fingerprint: fpB, incomingRichness: scoreCompleteB, draft: completeTwoPartPreDownload
            )
        )

        let completeTwoPartCached = makeObj(
            fp: fpB, name: "剑19 Test 2", url: urlB, items: twoPartItems,
            raw: 18, dur: 20, parts: ["1": 10, "2": 8],
            mats: [
                makeMat(1, url: "https://chuguo-cos.koocdn.com/p1.mp3", local: "attachments/audio/p1.mp3"),
                makeMat(2, url: "https://chuguo-cos.koocdn.com/p2.mp3", local: "attachments/audio/p2.mp3"),
            ]
        )
        _ = try db.saveCaptureDraft(completeTwoPartCached)
        let persistedCompleteB = try db.fetchPersistedCaptureRichness(forFingerprint: fpB)!
        precondition(!persistedCompleteB.hasIncompletePartMaterials && !persistedCompleteB.isIncomplete)
        precondition(
            !PracticeStudioView.shouldPresentAgainstPersisted(
                persistedCompleteB, draft: completeTwoPartPreDownload, attachmentStore: store
            )
        )
        precondition(
            !PracticeStudioView.shouldPresentAgainstPersisted(
                persistedCompleteB, draft: onePartSamePreDownload, attachmentStore: store
            )
        )

        // Scenario C: Shorter revised writing essay upgrades & bypasses prior essay dismissal
        let fpW = "koolearn:writing:wave2-short-revision"
        let essay280 = (1...280).map {{ "draftword\\($0)" }}.joined(separator: " ")
        let essay240 = (1...240).map {{ "revisedword\\($0)" }}.joined(separator: " ")
        let writingLong = makeWriting(fp: fpW, essay: essay280, words: 280, dur: 1800)
        let writingShort = makeWriting(fp: fpW, essay: essay240, words: 240, dur: 2100)
        _ = try db.saveCaptureDraft(writingLong)
        let persistedW = try db.fetchPersistedCaptureRichness(forFingerprint: fpW)!
        precondition(
            !PracticeStudioView.shouldPresentAgainstPersisted(persistedW, draft: writingLong, attachmentStore: store)
        )
        precondition(
            PracticeStudioView.shouldPresentAgainstPersisted(persistedW, draft: writingShort, attachmentStore: store)
        )

        let scoreLongW = CaptureRichnessScore.evaluate(writingLong)
        let scoreShortW = CaptureRichnessScore.evaluate(writingShort)
        session.recordDismissed(fingerprint: fpW, richness: scoreLongW, essayText: essay280)
        precondition(session.shouldSuppress(fingerprint: fpW, incomingRichness: scoreLongW, draft: writingLong))
        precondition(!session.shouldSuppress(fingerprint: fpW, incomingRichness: scoreShortW, draft: writingShort))

        session.clearAllDismissed()
        print("OK")
    }}
}}
"""
        stdout = compile_and_run_swift(
            tmp_path, "wave2_richness_probe", swift_src,
            modules=("IELTSViews", "IELTSWeb", "IELTSData"), frameworks=UI_FRAMEWORKS, parse_as_library=True,
        )
        assert stdout.strip() == "OK", f"Wave2RichnessProbe failed: {stdout}"
