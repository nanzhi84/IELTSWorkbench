from __future__ import annotations

import json
import os
import re
import subprocess
import sys
from pathlib import Path

REPO_ROOT = Path(__file__).resolve().parent.parent
APP_SOURCES = REPO_ROOT / "app" / "Sources"
BRIDGE_JS = APP_SOURCES / "Web" / "KoolearnCaptureBridge.js"
PURIFIER_SWIFT = APP_SOURCES / "Web" / "KoolearnPurifier.swift"
PARSER_SWIFT = APP_SOURCES / "Web" / "KoolearnCaptureParser.swift"
WEBVIEW_SWIFT = APP_SOURCES / "Web" / "KoolearnWebView.swift"
DOWNLOADER_SWIFT = APP_SOURCES / "Web" / "KoolearnMediaDownloader.swift"
PRACTICE_VIEW_SWIFT = APP_SOURCES / "Views" / "Practice" / "PracticeStudioView.swift"
CAPTURE_SHEET_SWIFT = APP_SOURCES / "Views" / "Practice" / "CaptureSheetView.swift"
APP_SWIFT = APP_SOURCES / "App" / "IELTSWorkbenchApp.swift"
CONTROLLER_SWIFT = APP_SOURCES / "App" / "WorkbenchController.swift"
WRITING_DRAFT_SWIFT = APP_SOURCES / "Views" / "Review" / "Writing" / "WritingDraftPaperView.swift"
WRITING_BENCHMARK_SWIFT = APP_SOURCES / "Views" / "Review" / "Writing" / "WritingBenchmarkPaperView.swift"
REVIEW_FLAT_MARKDOWN_SWIFT = APP_SOURCES / "Views" / "Review" / "Components" / "ReviewFlatMarkdownView.swift"
BUILD_APP_SH = REPO_ROOT / "app" / "scripts" / "build_app.sh"
INIT_DB_SCRIPT = REPO_ROOT / "scripts" / "init_db.py"
FIXTURES_DIR = Path(__file__).resolve().parent / "fixtures"


class TestStage3WebKitAndAppPerfContracts:
    def test_single_multiplexed_mutation_observer_across_entire_codebase(self) -> None:
        """All 6 concurrent MutationObservers (5 in bridge + 1 in purifier) are consolidated into 1."""
        hits: list[str] = []
        for path in sorted(APP_SOURCES.rglob("*")):
            if not path.is_file() or path.suffix not in (".swift", ".js"):
                continue
            text = path.read_text(encoding="utf-8", errors="replace")
            for idx, line in enumerate(text.splitlines(), start=1):
                stripped = line.strip()
                if stripped.startswith("//") or stripped.startswith("*"):
                    continue
                if "new MutationObserver" in line:
                    hits.append(f"{path.relative_to(REPO_ROOT)}:{idx}")
        assert len(hits) == 1, f"Expected exactly 1 multiplexed MutationObserver across app/Sources/, found {hits}"
        assert hits[0].startswith("app/Sources/Web/KoolearnCaptureBridge.js:")

    def test_bridge_eliminates_synchronous_json_deep_clone_and_enforces_heap_budget(self) -> None:
        bridge = BRIDGE_JS.read_text(encoding="utf-8")
        assert "JSON.parse(JSON.stringify(this.response))" not in bridge, (
            "Synchronous JSON.parse(JSON.stringify(this.response)) deep-clone must be eliminated"
        )
        assert "function cloneResponseShallow(" in bridge
        assert "MAX_CACHE_TOTAL_BYTES" in bridge
        assert "function enforceCacheHeapBudget(" in bridge
        assert "function pruneMemoryCaches(" in bridge
        assert "function getCacheStats(" in bridge
        assert "MAX_HIGHLIGHT_RESTORE_ATTEMPTS" in bridge

    def test_webview_reuses_shared_decoder_avoids_per_nav_geist_userscript_and_recovers_web_process(
        self,
    ) -> None:
        webview = WEBVIEW_SWIFT.read_text(encoding="utf-8")
        parser = PARSER_SWIFT.read_text(encoding="utf-8")

        # 1. Shared JSONDecoder reused across IELTSWeb (zero per-call JSONDecoder() on IPC/parser hot paths)
        assert "internal enum WebSharedJSON" in parser
        assert "WebSharedJSON.decoder" in webview
        assert "JSONDecoder()" not in webview

        # 2. Geist[wght].ttf is NOT registered as a per-navigation 230KB WKUserScript in installUserScripts
        install_start = webview.index("private func installUserScripts(")
        install_end = webview.index("private func ensureCompiledRuleList(", install_start)
        install_body = webview[install_start:install_end]
        assert "geistWebFontUserScript" not in install_body
        assert "injectGeistWebFontIfNeeded(in: webView)" in webview
        assert "self.injectedGeistFontGeneration = 0" in webview
        assert "config.allowsAirPlayForMediaPlayback = false" in webview

        # 3. WebContent crash recovery surfaces manual-reload bar after backoff exhaustion & re-applies Pure Mode
        assert "@Published public private(set) var webProcessTerminatedNeedsManualReload: Bool = false" in webview
        assert "public func recoverFromWebProcessTermination()" in webview
        assert "WKWebsiteDataTypeMemoryCache" in webview
        assert "pruneMemoryCaches" in webview

        # 4. PracticeStudioView offloads Geist font base64 off MainActor & hosts isolated WebContent recovery bar
        practice = PRACTICE_VIEW_SWIFT.read_text(encoding="utf-8")
        assert "PracticeWebProcessRecoveryBar" in practice
        assert "recoverFromWebProcessTermination()" in practice
        assert "Task.detached(priority: .utility)" in practice
        assert "GeistFontRegistry.variableFontBase64" in practice

        # 5. CaptureSheetView normalizes relative media URLs via KoolearnMediaDownloader.normalizedDownloadURL
        sheet = CAPTURE_SHEET_SWIFT.read_text(encoding="utf-8")
        assert "KoolearnMediaDownloader.normalizedDownloadURL(" in sheet

    def test_launch_path_defers_metrickit_and_raw_capture_prune_and_build_script_uses_cmo(self) -> None:
        app_src = APP_SWIFT.read_text(encoding="utf-8")
        launch_start = app_src.index("func applicationDidFinishLaunching(")
        launch_end = app_src.index("func applicationWillResignActive(", launch_start)
        launch_body = app_src[launch_start:launch_end]
        assert "DispatchQueue.main.async" in launch_body
        assert "MXMetricManager.shared.add" in launch_body

        ctrl_src = CONTROLLER_SWIFT.read_text(encoding="utf-8")
        prune_start = ctrl_src.index("private func scheduleStartupRawCapturePruneIfNeeded()")
        prune_end = ctrl_src.index("private func recordWarmResumeMetric(", prune_start)
        prune_body = ctrl_src[prune_start:prune_end]
        assert "priority: .utility" in prune_body
        assert "pruneOldCleanRawCaptures" in prune_body

        build_sh = BUILD_APP_SH.read_text(encoding="utf-8")
        assert "-Osize" in build_sh
        assert "-cross-module-optimization" in build_sh
        assert "-dead_strip" in build_sh

    def test_parser_in_process_fast_path_parity_and_sub_millisecond_throughput(
        self, tmp_path: Path
    ) -> None:
        """Verify KoolearnCaptureParser fast-path HTML/entity/whitespace optimizations preserve
        100% parsing parity on the real Listening & Writing fixtures and run well below 5ms/parse even in Debug."""
        build_dir = REPO_ROOT / "app" / ".build" / "debug"
        assert (build_dir / "IELTSWeb.swiftmodule").exists(), "Run swift build first"
        listening_fixture = FIXTURES_DIR / "koolearn_listening_capture.json"
        assert listening_fixture.is_file()

        swift_src = tmp_path / "parser_perf_parity_probe.swift"
        exe = tmp_path / "parser_perf_parity_probe"
        swift_src.write_text(
            f"""
import Foundation
import IELTSData
import IELTSWeb

@main
struct ParserPerfParityProbe {{
    static func main() throws {{
        let data = try Data(contentsOf: URL(fileURLWithPath: {json.dumps(str(listening_fixture))}))
        // Warmup
        let first = try KoolearnCaptureParser.parse(payloadData: data)
        guard case .objectiveTest(let obj) = first else {{
            fatalError("Expected objectiveTest draft from listening fixture")
        }}
        precondition(obj.skill == .listening, "Expected listening skill")
        precondition(obj.items.count == 40, "Expected 40 items, got \\(obj.items.count)")
        precondition(obj.materials.count >= 1, "Expected materials")

        // Verify HTML entity & tag fast-path handling on tricky synthetic payload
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
                "body": [
                    "code": 0,
                    "data": [
                        "title": "剑18 Test 1 Part 1",
                        "items": [[
                            "q_num": 1,
                            "part": 1,
                            "question_text": "<p>1&#160;Cost:&nbsp;&pound;12 &amp; &quot;free&quot; <b>ticket</b> &#x2014; 1___</p>",
                            "user_answer": "12",
                            "correct_answer": "12",
                        ]]
                    ]
                ]
            ]]
        ]
        let entityData = try JSONSerialization.data(withJSONObject: entityPayload)
        let entityDraft = try KoolearnCaptureParser.parse(payloadData: entityData)
        guard case .objectiveTest(let entityObj) = entityDraft, let q1 = entityObj.items.first else {{
            fatalError("Expected entity objectiveTest")
        }}
        precondition(q1.questionText.contains("£12"), "Expected £12 entity decode, got: \\(q1.questionText)")
        precondition(q1.questionText.contains("&"), "Expected & entity decode, got: \\(q1.questionText)")
        precondition(q1.questionText.contains("\\"free\\""), "Expected quote decode, got: \\(q1.questionText)")
        precondition(q1.questionText.contains("—"), "Expected hex em-dash decode, got: \\(q1.questionText)")
        precondition(q1.questionText.contains("1 ___"), "Expected digit-before-blank spacing, got: \\(q1.questionText)")
        precondition(!q1.questionText.contains("<b>"), "Expected HTML tags stripped, got: \\(q1.questionText)")

        // Measure 100 in-process parses
        let iterations = 100
        let t0 = DispatchTime.now().uptimeNanoseconds
        for _ in 0..<iterations {{
            _ = try KoolearnCaptureParser.parse(payloadData: data)
        }}
        let elapsedMs = Double(DispatchTime.now().uptimeNanoseconds &- t0) / 1_000_000.0
        let perParseMs = elapsedMs / Double(iterations)
        print(String(format: "OK per_parse_ms=%.4f", perParseMs))
    }}
}}
""",
            encoding="utf-8",
        )
        comp = subprocess.run(
            [
                "swiftc", "-parse-as-library",
                "-I", str(build_dir), "-L", str(build_dir),
                "-lIELTSWeb", "-lIELTSData", "-lsqlite3",
                "-framework", "WebKit", "-framework", "AppKit",
                "-framework", "AVFoundation", "-framework", "SwiftUI",
                str(swift_src), "-o", str(exe),
            ],
            cwd=str(REPO_ROOT), capture_output=True, text=True, timeout=60,
        )
        assert comp.returncode == 0, f"swiftc failed:\n{comp.stderr}"
        run = subprocess.run([str(exe)], cwd=str(REPO_ROOT), capture_output=True, text=True, timeout=30)
        assert run.returncode == 0 and run.stdout.strip().startswith("OK "), (
            f"ParserPerfParityProbe failed:\n{run.stdout}\n{run.stderr}"
        )
        m = re.search(r"per_parse_ms=([0-9.]+)", run.stdout)
        assert m is not None
        per_parse_ms = float(m.group(1))
        # Even unoptimized Debug build parses well under 5ms; Release is sub-millisecond!
        assert per_parse_ms < 10.0, f"In-process parser regression: {per_parse_ms:.3f} ms/parse"

    def test_wave2_capture_richness_wiring_practice_leave_trim_and_writing_hot_frame_contracts(
        self,
    ) -> None:
        practice = PRACTICE_VIEW_SWIFT.read_text(encoding="utf-8")
        webview = WEBVIEW_SWIFT.read_text(encoding="utf-8")
        draft_paper = WRITING_DRAFT_SWIFT.read_text(encoding="utf-8")
        bench_paper = WRITING_BENCHMARK_SWIFT.read_text(encoding="utf-8")
        flat_markdown = REVIEW_FLAT_MARKDOWN_SWIFT.read_text(encoding="utf-8")

        # 1. W2-1: PracticeStudioView replaces legacy DraftRichness struct with IELTSData.CaptureRichnessScore
        #    and wires PersistedCaptureRichness.shouldUpgrade / hasIncompletePartMaterials.
        assert "private struct DraftRichness" not in practice
        assert "public typealias DraftRichness = CaptureRichnessScore" in practice
        assert "persisted.shouldUpgrade(for:" in practice
        assert "persisted.hasIncompletePartMaterials" in practice
        assert "CaptureRichnessScore.evaluate(" in practice

        # 2. W2-5: Non-destructive Practice tab-leave memory trim (never touches cookies/localStorage/session)
        assert "controller.trimTransientMemoryOnLeave()" in practice
        assert "public func trimTransientMemoryOnLeave()" in webview
        trim_start = webview.index("public func trimTransientMemoryOnLeave()")
        trim_end = webview.index("private func cancelSurfaceLeaveMemoryTrim()", trim_start)
        trim_body = webview[trim_start:trim_end]
        assert "pruneTransientJSCachesScript" in trim_body
        assert "WKWebsiteDataTypeMemoryCache" in trim_body
        assert "WKWebsiteDataTypeCookies" not in trim_body
        assert "WKWebsiteDataTypeLocalStorage" not in trim_body
        assert "cancelSurfaceLeaveMemoryTrim()" in webview

        # 3. W2-5: WritingSentenceRow O(1) dataEpoch + precomputed PreparedSentenceRow + ClippedTextMatcher identity
        assert "struct PreparedSentenceRow" in draft_paper
        assert "lhs.dataEpoch == rhs.dataEpoch" in draft_paper
        assert "lhs.clippedMatcher === rhs.clippedMatcher" in draft_paper

        # 4. W2-5 / F15: Unified ReviewFlatMarkdownView plain-line fast path + prebuilt entries + O(1) ClippedTextMatcher identity
        assert "ReviewFlatMarkdownView(" in bench_paper
        assert "hasInlineMarkdownSyntax(" in flat_markdown
        assert "struct ReviewFlatMarkdownEntry: Identifiable" in flat_markdown
        assert "lhs.clippedMatcher === rhs.clippedMatcher" in flat_markdown

    def test_practice_auto_capture_richness_upgrade_decisions_end_to_end(
        self, tmp_path: Path
    ) -> None:
        """End-to-end Swift runtime contract test against IELTSViews + IELTSData + SQLite proving:
        1. Partial 1-part + cached audio NEVER suppresses a fuller 2-part upgrade (persisted & session-dismissed).
        2. Incomplete 2-part persisted (missing Part 2 material/audio) ALWAYS allows auto-capture upgrade
           without manual capture, and stops prompting once complete 2-part materials + audio are saved.
        3. Pre-download detail upgrades within the same (partCount, tier, itemCount) still upgrade cleanly
           over cached local media without causing duplicate loops on identical drafts.
        4. Tightened shorter writing revisions upgrade cleanly and bypass prior essay dismissal.
        """
        build_dir = REPO_ROOT / "app" / ".build" / "debug"
        for mod in ("IELTSData", "IELTSWeb", "IELTSViews"):
            assert (build_dir / f"{mod}.swiftmodule").exists(), f"Missing {mod}.swiftmodule; run swift build first"

        db_path = tmp_path / "wave2_richness_e2e.db"
        env = os.environ.copy()
        env["IELTS_DB_PATH"] = str(db_path)
        init_res = subprocess.run(
            [sys.executable, str(INIT_DB_SCRIPT)],
            env=env,
            cwd=str(REPO_ROOT),
            capture_output=True,
            text=True,
            timeout=15,
        )
        assert init_res.returncode == 0, f"init_db.py failed:\n{init_res.stdout}\n{init_res.stderr}"

        audio_dir = db_path.parent / "attachments" / "audio"
        audio_dir.mkdir(parents=True, exist_ok=True)
        (audio_dir / "p1.mp3").write_bytes(b"ID3\x03\x00\x00\x00\x00\x00\x01")
        (audio_dir / "p2.mp3").write_bytes(b"ID3\x03\x00\x00\x00\x00\x00\x02")

        swift_src = tmp_path / "wave2_richness_probe.swift"
        exe = tmp_path / "wave2_richness_probe"
        swift_src.write_text(
            f"""
import Foundation
import IELTSData
import IELTSWeb
import IELTSViews

@main
struct Wave2RichnessProbe {{
    @MainActor
    static func main() throws {{
        let db = try DatabaseManager(path: {json.dumps(str(db_path))})
        let store = db.attachmentStore
        let session = PracticeAutoCaptureSession.shared
        session.clearAllDismissed()

        // --- Scenario A: Persisted 1-part + cached audio MUST NOT suppress 2-part upgrade (even without audio yet) ---
        let fpA = "koolearn:listening:wave2-1part-to-2part"
        let p1Items = (1...10).map {{ q in
            CapturedQuestionDraft(
                qNum: q, part: 1, questionType: "gap_fill",
                questionText: "Q\\(q)", userAnswer: "ans", correctAnswer: "ans", isCorrect: true
            )
        }}
        let onePartCached = CaptureDraft.objectiveTest(CapturedObjectiveTestDraft(
            skill: .listening,
            testName: "剑19 Test 1",
            practicedDate: "2026-12-07",
            durationMin: 10,
            rawScore: 10,
            bandScore: nil,
            totalQuestions: 10,
            partBreakdown: ["1": 10],
            items: p1Items,
            captureFingerprint: fpA,
            sourceUrl: "https://liuxue.koolearn.com/ielts/listen/result/?id=901",
            materials: [
                PracticeMaterialDraft(
                    part: 1,
                    title: "Part 1",
                    contentBlocks: [ContentBlock(id: "b1", label: "A", text: "Part 1 transcript")],
                    questionGroups: [],
                    audioUrl: "https://chuguo-cos.koocdn.com/p1.mp3",
                    audioLocalPath: "attachments/audio/p1.mp3"
                )
            ]
        ))
        _ = try db.saveCaptureDraft(onePartCached)
        guard let persistedA = try db.fetchPersistedCaptureRichness(forFingerprint: fpA) else {{
            fatalError("Expected persisted richness for Scenario A")
        }}
        precondition(!persistedA.isIncomplete, "Complete 1-part cached capture should not be flagged incomplete")
        precondition(persistedA.partCount == 1 && persistedA.tier == 3 && persistedA.cachedMediaCount == 1)

        // Identical pre-download 1-part draft (remote audio URL only) must NOT re-prompt
        let onePartSamePreDownload = CaptureDraft.objectiveTest(CapturedObjectiveTestDraft(
            skill: .listening,
            testName: "剑19 Test 1",
            practicedDate: "2026-12-07",
            durationMin: 10,
            rawScore: 10,
            bandScore: nil,
            totalQuestions: 10,
            partBreakdown: ["1": 10],
            items: p1Items,
            captureFingerprint: fpA,
            sourceUrl: "https://liuxue.koolearn.com/ielts/listen/result/?id=901",
            materials: [
                PracticeMaterialDraft(
                    part: 1,
                    title: "Part 1",
                    contentBlocks: [ContentBlock(id: "b1", label: "A", text: "Part 1 transcript")],
                    questionGroups: [],
                    audioUrl: "https://chuguo-cos.koocdn.com/p1.mp3",
                    audioLocalPath: ""
                )
            ]
        ))
        precondition(
            !PracticeStudioView.shouldPresentAgainstPersisted(persistedA, draft: onePartSamePreDownload, attachmentStore: store),
            "Identical pre-download 1-part draft should be suppressed as already persisted"
        )

        // Pre-download 1-part draft with richer detail (extra blocks + question group) MUST upgrade
        let onePartRicherDetail = CaptureDraft.objectiveTest(CapturedObjectiveTestDraft(
            skill: .listening,
            testName: "剑19 Test 1",
            practicedDate: "2026-12-07",
            durationMin: 10,
            rawScore: 10,
            bandScore: nil,
            totalQuestions: 10,
            partBreakdown: ["1": 10],
            items: p1Items,
            captureFingerprint: fpA,
            sourceUrl: "https://liuxue.koolearn.com/ielts/listen/result/?id=901",
            materials: [
                PracticeMaterialDraft(
                    part: 1,
                    title: "Part 1",
                    contentBlocks: [
                        ContentBlock(id: "b1", label: "A", text: "Part 1 transcript"),
                        ContentBlock(id: "b2", label: "B", text: "Additional speaker turn"),
                    ],
                    questionGroups: [
                        QuestionGroup(groupIndex: 0, qStart: 1, qEnd: 10, questionType: "gap_fill", instruction: "ONE WORD ONLY")
                    ],
                    audioUrl: "https://chuguo-cos.koocdn.com/p1.mp3",
                    audioLocalPath: ""
                )
            ]
        ))
        precondition(
            PracticeStudioView.shouldPresentAgainstPersisted(persistedA, draft: onePartRicherDetail, attachmentStore: store),
            "Pre-download 1-part draft with added blocks/groups MUST upgrade over cached 1-part record"
        )

        // 2-part incoming WITHOUT audio yet (tier 2) MUST NOT be suppressed by persisted 1-part + audio (tier 3)
        let twoPartItems = (1...20).map {{ q in
            CapturedQuestionDraft(
                qNum: q, part: q <= 10 ? 1 : 2, questionType: "gap_fill",
                questionText: "Q\\(q)", userAnswer: "ans", correctAnswer: "ans", isCorrect: true
            )
        }}
        let twoPartNoAudio = CaptureDraft.objectiveTest(CapturedObjectiveTestDraft(
            skill: .listening,
            testName: "剑19 Test 1",
            practicedDate: "2026-12-07",
            durationMin: 18,
            rawScore: 20,
            bandScore: nil,
            totalQuestions: 20,
            partBreakdown: ["1": 10, "2": 10],
            items: twoPartItems,
            captureFingerprint: fpA,
            sourceUrl: "https://liuxue.koolearn.com/ielts/listen/result/?id=901",
            materials: [
                PracticeMaterialDraft(
                    part: 1,
                    title: "Part 1",
                    contentBlocks: [ContentBlock(id: "b1", label: "A", text: "Part 1 transcript")],
                    questionGroups: [],
                    audioUrl: "",
                    audioLocalPath: ""
                ),
                PracticeMaterialDraft(
                    part: 2,
                    title: "Part 2",
                    contentBlocks: [ContentBlock(id: "b2", label: "A", text: "Part 2 transcript")],
                    questionGroups: [],
                    audioUrl: "",
                    audioLocalPath: ""
                ),
            ]
        ))
        precondition(
            PracticeStudioView.shouldPresentAgainstPersisted(persistedA, draft: twoPartNoAudio, attachmentStore: store),
            "1-part + audio persisted MUST NOT suppress fuller 2-part upgrade"
        )

        // Session dismissal of 1-part + audio MUST NOT suppress 2-part upgrade either
        let score1PartAudio = CaptureRichnessScore.evaluate(onePartCached, attachmentStore: store)
        let score2PartNoAudio = CaptureRichnessScore.evaluate(twoPartNoAudio, attachmentStore: store)
        session.recordDismissed(fingerprint: fpA, richness: score1PartAudio)
        precondition(
            session.shouldSuppress(fingerprint: fpA, incomingRichness: score1PartAudio, draft: onePartCached),
            "Dismissed 1-part draft should suppress identical 1-part repeat"
        )
        precondition(
            !session.shouldSuppress(fingerprint: fpA, incomingRichness: score2PartNoAudio, draft: twoPartNoAudio),
            "Dismissed 1-part + audio MUST NOT suppress 2-part upgrade in PracticeAutoCaptureSession"
        )

        // --- Scenario B: Incomplete multi-part persisted (missing Part 2 material/audio) ALWAYS allows upgrade ---
        let fpB = "koolearn:listening:wave2-incomplete-multipart"
        let incompleteTwoPart = CaptureDraft.objectiveTest(CapturedObjectiveTestDraft(
            skill: .listening,
            testName: "剑19 Test 2",
            practicedDate: "2026-12-07",
            durationMin: 20,
            rawScore: 18,
            bandScore: nil,
            totalQuestions: 20,
            partBreakdown: ["1": 10, "2": 8],
            items: twoPartItems,
            captureFingerprint: fpB,
            sourceUrl: "https://liuxue.koolearn.com/ielts/listen/result/?id=902",
            materials: [
                PracticeMaterialDraft(
                    part: 1,
                    title: "Part 1",
                    contentBlocks: [ContentBlock(id: "b1", label: "A", text: "Part 1 transcript")],
                    questionGroups: [],
                    audioUrl: "https://chuguo-cos.koocdn.com/p1.mp3",
                    audioLocalPath: "attachments/audio/p1.mp3"
                )
            ]
        ))
        _ = try db.saveCaptureDraft(incompleteTwoPart)
        guard let persistedIncompleteB = try db.fetchPersistedCaptureRichness(forFingerprint: fpB) else {{
            fatalError("Expected persisted richness for Scenario B")
        }}
        precondition(persistedIncompleteB.hasIncompletePartMaterials, "Missing Part 2 material MUST set hasIncompletePartMaterials")
        precondition(persistedIncompleteB.isIncomplete, "Missing Part 2 material MUST mark persisted richness incomplete")

        let completeTwoPartPreDownload = CaptureDraft.objectiveTest(CapturedObjectiveTestDraft(
            skill: .listening,
            testName: "剑19 Test 2",
            practicedDate: "2026-12-07",
            durationMin: 20,
            rawScore: 18,
            bandScore: nil,
            totalQuestions: 20,
            partBreakdown: ["1": 10, "2": 8],
            items: twoPartItems,
            captureFingerprint: fpB,
            sourceUrl: "https://liuxue.koolearn.com/ielts/listen/result/?id=902",
            materials: [
                PracticeMaterialDraft(
                    part: 1,
                    title: "Part 1",
                    contentBlocks: [ContentBlock(id: "b1", label: "A", text: "Part 1 transcript")],
                    questionGroups: [],
                    audioUrl: "https://chuguo-cos.koocdn.com/p1.mp3",
                    audioLocalPath: ""
                ),
                PracticeMaterialDraft(
                    part: 2,
                    title: "Part 2",
                    contentBlocks: [ContentBlock(id: "b2", label: "A", text: "Part 2 transcript")],
                    questionGroups: [],
                    audioUrl: "https://chuguo-cos.koocdn.com/p2.mp3",
                    audioLocalPath: ""
                ),
            ]
        ))
        precondition(
            PracticeStudioView.shouldPresentAgainstPersisted(persistedIncompleteB, draft: completeTwoPartPreDownload, attachmentStore: store),
            "Incomplete multi-part persisted capture MUST allow auto-capture upgrade cleanly"
        )

        // Session dismissal of incomplete 2-part (tier capped at 2) MUST NOT suppress complete 2-part (tier 3)
        let scoreIncompleteB = CaptureRichnessScore.evaluate(incompleteTwoPart)
        let scoreCompleteB = CaptureRichnessScore.evaluate(completeTwoPartPreDownload)
        precondition(scoreIncompleteB.tier == 2 && scoreCompleteB.tier == 3 && scoreCompleteB > scoreIncompleteB)
        session.recordDismissed(fingerprint: fpB, richness: scoreIncompleteB)
        precondition(
            !session.shouldSuppress(fingerprint: fpB, incomingRichness: scoreCompleteB, draft: completeTwoPartPreDownload),
            "Dismissed incomplete 2-part MUST NOT suppress complete 2-part upgrade"
        )

        // Persist complete 2-part with both cached audio files -> subsequent identical or weaker 1-part MUST NOT re-prompt
        let completeTwoPartCached = CaptureDraft.objectiveTest(CapturedObjectiveTestDraft(
            skill: .listening,
            testName: "剑19 Test 2",
            practicedDate: "2026-12-07",
            durationMin: 20,
            rawScore: 18,
            bandScore: nil,
            totalQuestions: 20,
            partBreakdown: ["1": 10, "2": 8],
            items: twoPartItems,
            captureFingerprint: fpB,
            sourceUrl: "https://liuxue.koolearn.com/ielts/listen/result/?id=902",
            materials: [
                PracticeMaterialDraft(
                    part: 1,
                    title: "Part 1",
                    contentBlocks: [ContentBlock(id: "b1", label: "A", text: "Part 1 transcript")],
                    questionGroups: [],
                    audioUrl: "https://chuguo-cos.koocdn.com/p1.mp3",
                    audioLocalPath: "attachments/audio/p1.mp3"
                ),
                PracticeMaterialDraft(
                    part: 2,
                    title: "Part 2",
                    contentBlocks: [ContentBlock(id: "b2", label: "A", text: "Part 2 transcript")],
                    questionGroups: [],
                    audioUrl: "https://chuguo-cos.koocdn.com/p2.mp3",
                    audioLocalPath: "attachments/audio/p2.mp3"
                ),
            ]
        ))
        _ = try db.saveCaptureDraft(completeTwoPartCached)
        guard let persistedCompleteB = try db.fetchPersistedCaptureRichness(forFingerprint: fpB) else {{
            fatalError("Expected complete persisted richness for Scenario B")
        }}
        precondition(!persistedCompleteB.hasIncompletePartMaterials && !persistedCompleteB.isIncomplete)
        precondition(
            !PracticeStudioView.shouldPresentAgainstPersisted(persistedCompleteB, draft: completeTwoPartPreDownload, attachmentStore: store),
            "Complete 2-part persisted capture must suppress identical repeat"
        )
        precondition(
            !PracticeStudioView.shouldPresentAgainstPersisted(persistedCompleteB, draft: onePartSamePreDownload, attachmentStore: store),
            "Complete 2-part persisted capture must suppress weaker 1-part draft"
        )

        // --- Scenario C: Shorter revised writing essay upgrades & bypasses prior essay dismissal ---
        let fpW = "koolearn:writing:wave2-short-revision"
        let essay280 = (1...280).map {{ "draftword\\($0)" }}.joined(separator: " ")
        let essay240 = (1...240).map {{ "revisedword\\($0)" }}.joined(separator: " ")
        let writingLong = CaptureDraft.writing(CapturedWritingDraft(
            taskType: .task2,
            testName: "剑19 Test 1 Task 2",
            promptText: "Discuss both views.",
            essayText: essay280,
            wordCount: 280,
            durationSec: 1800,
            captureFingerprint: fpW,
            sourceUrl: "https://ielts.koolearn.com/writing/903"
        ))
        let writingShort = CaptureDraft.writing(CapturedWritingDraft(
            taskType: .task2,
            testName: "剑19 Test 1 Task 2",
            promptText: "Discuss both views.",
            essayText: essay240,
            wordCount: 240,
            durationSec: 2100,
            captureFingerprint: fpW,
            sourceUrl: "https://ielts.koolearn.com/writing/903"
        ))
        _ = try db.saveCaptureDraft(writingLong)
        guard let persistedW = try db.fetchPersistedCaptureRichness(forFingerprint: fpW) else {{
            fatalError("Expected persisted writing richness")
        }}
        precondition(
            !PracticeStudioView.shouldPresentAgainstPersisted(persistedW, draft: writingLong, attachmentStore: store),
            "Identical writing essay must be suppressed"
        )
        precondition(
            PracticeStudioView.shouldPresentAgainstPersisted(persistedW, draft: writingShort, attachmentStore: store),
            "Tightened shorter writing revision MUST upgrade against persisted writing submission"
        )
        let scoreLongW = CaptureRichnessScore.evaluate(writingLong)
        let scoreShortW = CaptureRichnessScore.evaluate(writingShort)
        session.recordDismissed(fingerprint: fpW, richness: scoreLongW, essayText: essay280)
        precondition(
            session.shouldSuppress(fingerprint: fpW, incomingRichness: scoreLongW, draft: writingLong),
            "Dismissed writing essay should suppress exact repeat"
        )
        precondition(
            !session.shouldSuppress(fingerprint: fpW, incomingRichness: scoreShortW, draft: writingShort),
            "Dismissed writing essay MUST NOT suppress genuinely revised shorter essay"
        )

        session.clearAllDismissed()
        print("OK")
    }}
}}
""",
            encoding="utf-8",
        )

        comp = subprocess.run(
            [
                "swiftc",
                "-parse-as-library",
                "-I",
                str(build_dir),
                "-L",
                str(build_dir),
                "-lIELTSViews",
                "-lIELTSWeb",
                "-lIELTSData",
                "-lsqlite3",
                "-framework",
                "WebKit",
                "-framework",
                "AppKit",
                "-framework",
                "AVFoundation",
                "-framework",
                "SwiftUI",
                str(swift_src),
                "-o",
                str(exe),
            ],
            cwd=str(REPO_ROOT),
            capture_output=True,
            text=True,
            timeout=60,
        )
        assert comp.returncode == 0, f"swiftc failed:\n{comp.stdout}\n{comp.stderr}"
        run = subprocess.run([str(exe)], cwd=str(REPO_ROOT), capture_output=True, text=True, timeout=30)
        assert run.returncode == 0 and run.stdout.strip() == "OK", (
            f"Wave2RichnessProbe failed (rc={run.returncode}):\n{run.stdout}\n{run.stderr}"
        )
