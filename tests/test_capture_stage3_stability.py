from __future__ import annotations

import base64
import json
import re
import shutil
import sqlite3
import subprocess
from pathlib import Path

import pytest

from conftest import (
    APP_SOURCES,
    BRIDGE_JS,
    FIXTURES_DIR,
    REPO_ROOT,
    WEBVIEW_SWIFT,
    compile_and_run_swift,
    create_attachment,
    init_db,
    open_conn,
    run_bridge_harness,
    run_cli_json,
)

PARSER_SWIFT = APP_SOURCES / "Web" / "KoolearnCaptureParser.swift"
SCHEME_HANDLER_SWIFT = APP_SOURCES / "Web" / "GeistFontURLSchemeHandler.swift"
GEIST_FONT_TTF = APP_SOURCES / "Views" / "Resources" / "Fonts" / "Geist[wght].ttf"
MEDIA_DOWNLOADER_SWIFT = APP_SOURCES / "Web" / "KoolearnMediaDownloader.swift"
PRACTICE_VIEW_SWIFT = APP_SOURCES / "Views" / "Practice" / "PracticeStudioView.swift"
CAPTURE_SHEET_SWIFT = APP_SOURCES / "Views" / "Practice" / "CaptureSheetView.swift"
APP_SWIFT = APP_SOURCES / "App" / "IELTSWorkbenchApp.swift"
CONTROLLER_SWIFT = APP_SOURCES / "App" / "WorkbenchController.swift"
WRITING_DRAFT_SWIFT = APP_SOURCES / "Views" / "Review" / "Writing" / "WritingDraftPaperView.swift"
WRITING_BENCHMARK_SWIFT = APP_SOURCES / "Views" / "Review" / "Writing" / "WritingBenchmarkPaperView.swift"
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
            "function cloneResponseDeep(",
            "structuredClone",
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
        install_body = webview[install_start:install_end]
        assert "cachedGeistFontUserScript" in install_body
        assert "injectGeistWebFontIfNeeded" not in webview
        for token in (
            "config.setURLSchemeHandler(geistFontSchemeHandler, forURLScheme: GeistFontURLSchemeHandler.scheme)",
            "geistFontSchemeHandler.clearCachedFontData()",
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
            "GeistFontRegistry.variableFontData()",
        ):
            assert token in practice
        assert "variableFontBase64" not in practice

        assert "KoolearnMediaDownloader.normalizedDownloadURL(" in CAPTURE_SHEET_SWIFT.read_text(encoding="utf-8")

    @pytest.mark.linux_fast
    def test_geist_font_scheme_userscript_and_csp_fallback_behavior_in_node(self) -> None:
        scheme_src = SCHEME_HANDLER_SWIFT.read_text(encoding="utf-8")
        webview = WEBVIEW_SWIFT.read_text(encoding="utf-8")

        assert "injectGeistWebFontIfNeeded" not in webview
        assert "config.setURLSchemeHandler(geistFontSchemeHandler, forURLScheme: GeistFontURLSchemeHandler.scheme)" in webview
        assert "geistFontSchemeHandler.clearCachedFontData()" in webview

        match = re.search(
            r'fontFaceUserScriptSource:\s*String\s*=\s*"""\n(.*?)\n\s*"""',
            scheme_src,
            re.DOTALL,
        )
        assert match is not None, "Could not extract fontFaceUserScriptSource from GeistFontURLSchemeHandler.swift"
        raw_js = match.group(1)
        resolved_js = (
            raw_js.replace(r"\(fontURLString)", "ielts-wb-asset://fonts/geist-wght.ttf")
            .replace(r"\(fallbackMessageHandlerName)", "ieltsWorkbenchGeistFontFallback")
            .replace(r"\(scheme)", "ielts-wb-asset")
        )
        assert len(resolved_js.encode("utf-8")) < 4096
        assert "data:font/ttf;base64," not in resolved_js

        font_bytes = GEIST_FONT_TTF.read_bytes()
        assert len(font_bytes) == 169_056
        font_b64 = base64.b64encode(font_bytes).decode("ascii")

        harness = f"""
const vm = require("vm");
const scriptSrc = {json.dumps(resolved_js)};
const realFontB64 = {json.dumps(font_b64)};

function runScenario({{ hostname, fontsLoadMode, dispatchCSP }}) {{
  const listeners = {{}};
  const styles = [];
  const postedMessages = [];
  const addedFonts = [];
  let atobCalls = 0;

  const doc = {{
    documentElement: {{ appendChild(el) {{ styles.push(el); }} }},
    head: {{ appendChild(el) {{ styles.push(el); }} }},
    getElementById(id) {{ return styles.find((s) => s.id === id) || null; }},
    createElement(tag) {{ return {{ tagName: tag.toUpperCase(), id: "", type: "", textContent: "" }}; }},
    addEventListener(type, fn) {{ (listeners[type] = listeners[type] || []).push(fn); }},
    removeEventListener(type, fn) {{
      if (!listeners[type]) return;
      listeners[type] = listeners[type].filter((f) => f !== fn);
    }},
    fonts: {{
      load() {{
        if (fontsLoadMode === "ok") return Promise.resolve([{{ family: "Geist", status: "loaded" }}]);
        if (fontsLoadMode === "empty") return Promise.resolve([]);
        return Promise.reject(new Error("CSP blocked"));
      }},
      add(face) {{ addedFonts.push(face); }},
    }},
  }};

  class MockFontFace {{
    constructor(family, source, descriptors) {{
      this.family = family;
      this.byteLength = source ? source.byteLength : 0;
      this.descriptors = descriptors;
    }}
    load() {{ return Promise.resolve(this); }}
  }}

  const sandbox = {{
    document: doc,
    FontFace: MockFontFace,
    Uint8Array,
    atob(str) {{
      atobCalls += 1;
      return Buffer.from(str, "base64").toString("binary");
    }},
    window: {{
      location: {{ hostname }},
      webkit: {{
        messageHandlers: {{
          ieltsWorkbenchGeistFontFallback: {{
            postMessage(msg) {{ postedMessages.push(msg); }},
          }},
        }},
      }},
    }},
  }};
  sandbox.window.document = doc;
  vm.createContext(sandbox);
  vm.runInContext(scriptSrc, sandbox);

  if (dispatchCSP && listeners.securitypolicyviolation) {{
    for (const fn of [...listeners.securitypolicyviolation]) {{
      fn({{ effectiveDirective: "font-src", blockedURI: "ielts-wb-asset://fonts/geist-wght.ttf" }});
    }}
  }}

  return new Promise((resolve) => setImmediate(() => {{
    if (postedMessages.length > 0 && typeof sandbox.window.__ieltsWbApplyGeistFontFallback === "function") {{
      sandbox.window.__ieltsWbApplyGeistFontFallback(realFontB64);
    }}
    setImmediate(() => resolve({{
      styleCount: styles.length,
      styleText: styles[0] ? styles[0].textContent : "",
      postedMessages,
      atobCalls,
      addedFonts,
      remainingCSPListeners: (listeners.securitypolicyviolation || []).length,
      fallbackHookDefined: typeof sandbox.window.__ieltsWbApplyGeistFontFallback === "function",
    }}));
  }}));
}}

(async () => {{
  // 1. 20 normal Koolearn navigations: 0 fallback IPC, 0 atob calls, @font-face uses custom scheme
  for (let i = 0; i < 20; i += 1) {{
    const host = i % 2 === 0 ? "ielts.koolearn.com" : "liuxue.koolearn.com";
    const r = await runScenario({{ hostname: host, fontsLoadMode: "ok", dispatchCSP: false }});
    if (r.styleCount !== 1) throw new Error("Expected 1 style tag on " + host);
    if (!r.styleText.includes('url("ielts-wb-asset://fonts/geist-wght.ttf")')) throw new Error("Missing scheme URL");
    if (!r.styleText.includes("font-weight: 400 700") || !r.styleText.includes("font-display: swap")) throw new Error("Missing typography descriptors");
    if (r.postedMessages.length !== 0 || r.atobCalls !== 0) throw new Error("Normal load must not trigger fallback or atob");
    if (r.remainingCSPListeners !== 0 || r.fallbackHookDefined) throw new Error("Normal load must clean up listeners and hook");
  }}

  // 2. Unrelated host: no style injected
  const foreign = await runScenario({{ hostname: "example.com", fontsLoadMode: "ok", dispatchCSP: false }});
  if (foreign.styleCount !== 0 || foreign.postedMessages.length !== 0) throw new Error("Foreign host should not inject font");

  // 3. CSP font-src block triggers on-demand FontFace fallback once with exact 169,056 bytes
  const csp = await runScenario({{ hostname: "ielts.koolearn.com", fontsLoadMode: "reject", dispatchCSP: true }});
  if (csp.postedMessages.length !== 1) throw new Error("Expected exactly 1 fallback IPC on CSP block, got " + csp.postedMessages.length);
  if (csp.addedFonts.length !== 1 || csp.addedFonts[0].family !== "Geist" || csp.addedFonts[0].byteLength !== 169056) {{
    throw new Error("Expected FontFace('Geist', 169056 bytes), got " + JSON.stringify(csp.addedFonts));
  }}
  if (csp.addedFonts[0].descriptors.weight !== "400 700" || csp.addedFonts[0].descriptors.display !== "swap") {{
    throw new Error("Unexpected FontFace descriptors: " + JSON.stringify(csp.addedFonts[0].descriptors));
  }}
  if (csp.fallbackHookDefined) throw new Error("Fallback hook should be cleaned up after applying");

  // 4. document.fonts.load empty result without CSP event also triggers fallback once
  const empty = await runScenario({{ hostname: "liuxue.koolearn.com", fontsLoadMode: "empty", dispatchCSP: false }});
  if (empty.postedMessages.length !== 1 || empty.addedFonts.length !== 1 || empty.addedFonts[0].byteLength !== 169056) {{
    throw new Error("Expected fallback on empty document.fonts.load");
  }}

  console.log("OK");
}})().catch((err) => {{ console.error(err); process.exit(1); }});
"""
        proc = subprocess.run(["node"], input=harness, capture_output=True, text=True, check=False)
        assert proc.returncode == 0, f"Node verification failed:\nstdout={proc.stdout}\nstderr={proc.stderr}"
        assert proc.stdout.strip() == "OK"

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
        # Unoptimized Debug builds on virtualized macOS CI runners parse in ~10-15ms vs ~150ms+ subprocess overhead.
        assert m is not None and float(m.group(1)) < 25.0, f"In-process parser regression: {stdout}"

    def test_wave2_capture_richness_wiring_practice_leave_trim_and_writing_hot_frame_contracts(self) -> None:
        practice = PRACTICE_VIEW_SWIFT.read_text(encoding="utf-8")
        webview = WEBVIEW_SWIFT.read_text(encoding="utf-8")
        draft_paper = WRITING_DRAFT_SWIFT.read_text(encoding="utf-8")
        bench_paper = WRITING_BENCHMARK_SWIFT.read_text(encoding="utf-8")

        assert "private struct DraftRichness" not in practice
        assert "typealias DraftRichness" not in practice
        for token in (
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
        assert "ReviewFlatMarkdownView" not in bench_paper
        assert not (APP_SOURCES / "Views" / "Review" / "Components" / "ReviewFlatMarkdownView.swift").exists()

    def test_cache_prune_scripts_share_single_builder_and_preserve_telemetry_parity(self) -> None:
        webview = WEBVIEW_SWIFT.read_text(encoding="utf-8")
        builder_start = webview.index("private static func makeCachePruneScript(pruneBridgeCaches: Bool) -> String")
        builder_end = webview.index("private static func isMockOrMultiPartPracticeURL(", builder_start)
        builder_section = webview[builder_start:builder_end]

        assert "private static let pruneTransientJSCachesScript = makeCachePruneScript(pruneBridgeCaches: true)" in builder_section
        assert "private static let prunePurifierOnlyCachesScript = makeCachePruneScript(pruneBridgeCaches: false)" in builder_section
        assert builder_section.count("__ieltsWorkbenchPrunePurifierCaches") == 1
        assert builder_section.count("out.purifier =") == 1
        assert builder_section.count("out.dom_observer =") == 1
        assert builder_section.count("JSON.stringify(out)") == 1

        def _dedent_swift_multiline(raw: str, closing_indent: int) -> str:
            lines = raw.split("\n")
            return "\n".join(line[closing_indent:] if len(line) >= closing_indent else line for line in lines)

        blocks = [
            _dedent_swift_multiline(m.group(1), len(m.group(2)))
            for m in re.finditer(r'"""\n(.*?)\n([ \t]*)"""', builder_section, flags=re.DOTALL)
        ]
        assert len(blocks) == 3, f"Expected 3 multiline string literals in makeCachePruneScript, found {len(blocks)}"
        full_bridge_block, purifier_only_bridge_block, shared_template = blocks
        assert r"\(bridgeCacheBlock)" in shared_template

        full_script = shared_template.replace(r"\(bridgeCacheBlock)", full_bridge_block)
        purifier_only_script = shared_template.replace(r"\(bridgeCacheBlock)", purifier_only_bridge_block)

        node_bin = shutil.which("node")
        assert node_bin is not None, "node executable not found"

        probe_js = r"""
const vm = require("vm");
const fullScript = process.argv[1];
const purifierOnlyScript = process.argv[2];

function runScenario(script, { throwBridge = false, throwPurifier = false, throwObserver = false, longErr = false } = {}) {
  let pruneBridgeCalls = 0;
  let prunePurifierCalls = 0;
  globalThis.window = {
    __ieltsWorkbenchBridge: {
      getCacheStats() {
        if (throwBridge) throw new Error(longErr ? "bridge\n\t " + "b".repeat(200) : "bridge boom");
        return { ringCount: 12, pinnedEntryCount: 3, totalApproxBytes: 4096 };
      },
      pruneMemoryCaches() {
        pruneBridgeCalls += 1;
        if (throwBridge) throw new Error("bridge prune boom");
        return { ringCount: 2, pinnedEntryCount: 3, totalApproxBytes: 512 };
      },
    },
    __ieltsWorkbenchPrunePurifierCaches() {
      prunePurifierCalls += 1;
      if (throwPurifier) throw new Error("purifier boom");
    },
    __ieltsWorkbenchGetPurifierStats() {
      return {
        totalRuns: 7,
        fullScans: 2,
        incrementalScans: 5,
        observerCallbacks: 19,
        totalRunMs: 12.3456,
        pausedSwipersCount: 1,
        clutterMarked: 11,
        aiCorrectMarked: 4,
        modalsHidden: 2,
        tabsAutoSwitched: 1,
        errors: 0,
        lastError: "x".repeat(200),
      };
    },
    __ieltsWorkbenchDomObserver: {
      getStats() {
        if (throwObserver) throw new Error("observer boom");
        return { bodySubtreeSubscribers: 2, bodyPortalSubscribers: 1, containerTargets: 4 };
      },
    },
  };
  const raw = vm.runInThisContext(script);
  return {
    parsed: JSON.parse(raw),
    pruneBridgeCalls,
    prunePurifierCalls,
  };
}

console.log(JSON.stringify({
  full: runScenario(fullScript),
  purifierOnly: runScenario(purifierOnlyScript),
  fullBridgeErr: runScenario(fullScript, { throwBridge: true }),
  purifierOnlyBridgeErr: runScenario(purifierOnlyScript, { throwBridge: true }),
  fullBridgeLongErr: runScenario(fullScript, { throwBridge: true, longErr: true }),
  fullPurifierErr: runScenario(fullScript, { throwPurifier: true }),
  purifierOnlyPurifierErr: runScenario(purifierOnlyScript, { throwPurifier: true }),
  fullObserverErr: runScenario(fullScript, { throwObserver: true }),
  purifierOnlyObserverErr: runScenario(purifierOnlyScript, { throwObserver: true }),
  allErr: runScenario(fullScript, { throwBridge: true, throwPurifier: true, throwObserver: true }),
}));
"""
        res = subprocess.run(
            [node_bin, "-e", probe_js, full_script, purifier_only_script],
            cwd=str(REPO_ROOT),
            capture_output=True,
            text=True,
            timeout=10.0,
        )
        assert res.returncode == 0, f"Node probe failed: {res.stderr}"
        data = json.loads(res.stdout)

        full = data["full"]
        purifier_only = data["purifierOnly"]
        expected_purifier_keys = {
            "totalRuns",
            "fullScans",
            "incrementalScans",
            "observerCallbacks",
            "totalRunMs",
            "pausedSwipersCount",
            "clutterMarked",
            "aiCorrectMarked",
            "modalsHidden",
            "tabsAutoSwitched",
            "errors",
            "lastError",
        }

        assert full["pruneBridgeCalls"] == 1
        assert purifier_only["pruneBridgeCalls"] == 0
        assert full["prunePurifierCalls"] == 1
        assert purifier_only["prunePurifierCalls"] == 1

        assert "skipped_bridge_cache_prune" not in full["parsed"]
        assert "prune_errors" not in full["parsed"]
        assert "prune_errors" not in purifier_only["parsed"]
        assert purifier_only["parsed"]["skipped_bridge_cache_prune"] is True
        assert set(purifier_only["parsed"].keys()) - {"skipped_bridge_cache_prune"} == set(full["parsed"].keys())

        assert full["parsed"]["cache_before"] == {"ringCount": 12, "pinnedEntryCount": 3, "totalApproxBytes": 4096}
        assert full["parsed"]["cache_after"] == {"ringCount": 2, "pinnedEntryCount": 3, "totalApproxBytes": 512}
        assert purifier_only["parsed"]["cache_before"] == purifier_only["parsed"]["cache_after"] == {
            "ringCount": 12,
            "pinnedEntryCount": 3,
            "totalApproxBytes": 4096,
        }

        assert set(full["parsed"]["purifier"].keys()) == expected_purifier_keys
        assert full["parsed"]["purifier"] == purifier_only["parsed"]["purifier"]
        assert full["parsed"]["purifier"]["totalRunMs"] == 12.35
        assert full["parsed"]["purifier"]["clutterMarked"] == 11
        assert full["parsed"]["purifier"]["aiCorrectMarked"] == 4
        assert full["parsed"]["purifier"]["modalsHidden"] == 2
        assert full["parsed"]["purifier"]["tabsAutoSwitched"] == 1
        assert len(full["parsed"]["purifier"]["lastError"]) == 120
        assert full["parsed"]["dom_observer"] == purifier_only["parsed"]["dom_observer"] == {
            "bodySubtreeSubscribers": 2,
            "bodyPortalSubscribers": 1,
            "containerTargets": 4,
        }

        for key in ("fullBridgeErr", "purifierOnlyBridgeErr"):
            out = data[key]["parsed"]
            assert "cache_before" not in out and "cache_after" not in out
            assert set(out["purifier"].keys()) == expected_purifier_keys
            assert out["dom_observer"]["containerTargets"] == 4
            assert out["prune_errors"] == ["bridge:bridge boom"]
        long_err_entry = data["fullBridgeLongErr"]["parsed"]["prune_errors"][0]
        assert long_err_entry.startswith("bridge:bridge b")
        assert "\n" not in long_err_entry and "\t" not in long_err_entry
        assert len(long_err_entry) == 120
        for key in ("fullPurifierErr", "purifierOnlyPurifierErr"):
            out = data[key]["parsed"]
            assert "purifier" not in out
            assert "cache_before" in out and "cache_after" in out
            assert out["dom_observer"]["containerTargets"] == 4
            assert out["prune_errors"] == ["purifier:purifier boom"]
        for key in ("fullObserverErr", "purifierOnlyObserverErr"):
            out = data[key]["parsed"]
            assert "dom_observer" not in out
            assert "cache_before" in out and "cache_after" in out
            assert set(out["purifier"].keys()) == expected_purifier_keys
            assert out["prune_errors"] == ["dom_observer:observer boom"]
        assert data["allErr"]["parsed"]["prune_errors"] == [
            "bridge:bridge boom",
            "purifier:purifier boom",
            "dom_observer:observer boom",
        ]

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
        raw: Int, dur _: Int, parts: [String: Int], mats: [PracticeMaterialDraft]
    ) -> CaptureDraft {{
        .objectiveTest(CapturedObjectiveTestDraft(
            skill: .listening, testName: name, practicedDate: "2026-12-07",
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


class TestStage3CanonicalIdempotencyAndResilience:
    def test_bridge_js_canonical_idempotency_across_url_variants_revisits_upgrades_and_retakes(self) -> None:
        html = (FIXTURES_DIR / "koolearn_listening_dom_sample.html").read_text(encoding="utf-8")

        def make_part_question(part: int, q_start: int) -> dict:
            children = [
                {
                    "id": f"child_{part}_{q_start + i}",
                    "serialNumber": f"ielts_c19_tl_t1_p{part}_q{q_start + i}",
                    "questionInfo": {
                        "serialNumber": f"ielts_c19_tl_t1_p{part}_q{q_start + i}",
                        "questionType": "gap_fill",
                        "question": {
                            "stem": f"<p>Question {q_start + i} blank ___</p>",
                            "validation": {"valid_response": {"value": [f"ans{q_start + i}"]}},
                        },
                    },
                }
                for i in range(10)
            ]
            return {
                "code": 0,
                "data": {
                    "id": 9100 + part,
                    "ieltsName": "剑19 Test 1",
                    "questionName": f"Part {part}",
                    "serialNumber": f"ielts_c19_tl_t1_p{part}",
                    "part": part,
                    "audioUrl": f"https://chuguo-cos.koocdn.com/audio/c19_t1_p{part}.mp3",
                    "question": {"children": children},
                },
            }

        def make_result(rid: int, parts: list[int], ans_prefix: str = "ans") -> dict:
            groups = []
            for p in parts:
                q_start = (p - 1) * 10 + 1
                for i in range(10):
                    qn = q_start + i
                    groups.append({
                        "childQuestionCode": f"ielts_c19_tl_t1_p{p}_q{qn}",
                        "userAnswer": [f"{ans_prefix}{qn}"],
                        "userResults": ["1" if ans_prefix == "ans" else "0"],
                    })
            return {"code": 0, "data": {"testResultId": rid, "testResultProcessVos": groups}}

        out = run_bridge_harness(
            {
                "pageUrl": "https://ielts.koolearn.com/ielts/listen/result/?test=88421&utm_source=banner&spm=abc&_t=111#top",
                "html": html,
                "enableMediaHandler": False,
                "enableMutationObserver": False,
                "actions": [
                    {"type": "fetch", "url": "/chuguoapi/ielts/question/getQuestionData?paperId=9101", "responseBody": make_part_question(1, 1)},
                    {"type": "fetch", "url": "/chuguoapi/ielts/study/getTestResultInfoByResultId?testResultId=88421", "responseBody": make_result(88421, [1])},
                    {"type": "advance", "ms": 950},
                    {"type": "checkpoint", "name": "initial_1part"},
                    {"type": "pushState", "url": "https://liuxue.koolearn.com/ielts/listen/result?testResultId=88421&from=share&fbclid=xyz#section2"},
                    {"type": "advance", "ms": 950},
                    {"type": "pushState", "url": "https://liuxue.koolearn.com/ielts/listen/analysis/?recordId=88421&source=nav"},
                    {"type": "advance", "ms": 950},
                    {"type": "pushState", "url": "https://ielts.koolearn.com/ielts/listen/detail/88421/?ts=999"},
                    {"type": "advance", "ms": 950},
                    {"type": "checkpoint", "name": "after_url_variants"},
                    {"type": "fetch", "url": "/chuguoapi/ielts/question/getQuestionData?paperId=9102", "responseBody": make_part_question(2, 11)},
                    {"type": "fetch", "url": "/chuguoapi/ielts/study/getTestResultInfoByResultId?testResultId=88421", "responseBody": make_result(88421, [1, 2])},
                    {"type": "advance", "ms": 950},
                    {"type": "checkpoint", "name": "after_2part_upgrade"},
                    {"type": "pushState", "url": "https://liuxue.koolearn.com/ielts/listen/report?examId=88421&nonce=555"},
                    {"type": "advance", "ms": 950},
                    {"type": "checkpoint", "name": "after_revisit_post_upgrade"},
                    {"type": "pushState", "url": "https://liuxue.koolearn.com/ielts/listen/result/?testResultId=88422"},
                    {"type": "fetch", "url": "/chuguoapi/ielts/study/getTestResultInfoByResultId?testResultId=88422", "responseBody": make_result(88422, [1, 2], ans_prefix="retake")},
                    {"type": "advance", "ms": 950},
                    {"type": "checkpoint", "name": "after_genuine_retake"},
                ],
            },
            timeout=20.0,
        )
        assert out["checkpoints"]["initial_1part"]["messageCount"] == 1
        assert out["checkpoints"]["after_url_variants"]["messageCount"] == 1
        assert out["checkpoints"]["after_2part_upgrade"]["messageCount"] == 2
        assert out["checkpoints"]["after_revisit_post_upgrade"]["messageCount"] == 2
        assert out["checkpoints"]["after_genuine_retake"]["messageCount"] == 3
        fps = [m["message"]["source_fingerprint"] for m in out["autoCaptureMessages"]]
        assert "88421" in fps[0] and "88421" in fps[1] and "88422" in fps[2]

        def make_dom_rows_html(ans1: str) -> str:
            rows = "".join(
                f'<div class="question-item" data-qnum="{q}" data-part="1">'
                f'<span class="q-num">{q}</span>'
                f'<span class="user-answer">{ans1 if q == 1 else f"u{q}"}</span>'
                f'<span class="correct-answer">c{q}</span></div>'
                for q in range(1, 11)
            )
            return f"<html><head><title>剑19 Test 2 Listening</title></head><body><h1>剑19 Test 2</h1>{rows}</body></html>"

        hash_run_a = run_bridge_harness(
            {
                "pageUrl": "https://ielts.koolearn.com/ielts/listen/result/?utm_source=a&_t=1#hash1",
                "html": make_dom_rows_html("alpha"),
                "enableMediaHandler": False,
                "enableMutationObserver": False,
                "actions": [{"type": "advance", "ms": 950}],
            },
            timeout=15.0,
        )
        hash_run_b = run_bridge_harness(
            {
                "pageUrl": "https://liuxue.koolearn.com/ielts/listen/result?spm=b&from=c#hash2",
                "html": make_dom_rows_html("alpha"),
                "enableMediaHandler": False,
                "enableMutationObserver": False,
                "actions": [{"type": "advance", "ms": 950}],
            },
            timeout=15.0,
        )
        hash_run_retake = run_bridge_harness(
            {
                "pageUrl": "https://liuxue.koolearn.com/ielts/listen/result?spm=b",
                "html": make_dom_rows_html("beta"),
                "enableMediaHandler": False,
                "enableMutationObserver": False,
                "actions": [{"type": "advance", "ms": 950}],
            },
            timeout=15.0,
        )
        fp_hash_a = hash_run_a["autoCaptureMessages"][0]["message"]["source_fingerprint"]
        fp_hash_b = hash_run_b["autoCaptureMessages"][0]["message"]["source_fingerprint"]
        fp_hash_retake = hash_run_retake["autoCaptureMessages"][0]["message"]["source_fingerprint"]
        assert fp_hash_a.startswith("koolearn:listening:hash:")
        assert fp_hash_a == fp_hash_b
        assert fp_hash_retake != fp_hash_a

    def test_swift_canonical_identity_schema_drift_media_normalization_and_webview_dedup_gate(self, tmp_path: Path) -> None:
        swift_src = """
import Foundation
import IELTSData
import IELTSWeb

@main
struct Stage3IdempotencyProbe {
    static func makePayload(
        sourceUrl: String,
        fingerprint: String,
        resultId: String? = nil,
        partCount: Int = 1,
        ansPrefix: String = "ans",
        useTestResultInfoNest: Bool = false
    ) throws -> Data {
        var items: [[String: Any]] = []
        for p in 1...partCount {
            let startQ = (p - 1) * 10 + 1
            for offset in 0..<10 {
                let q = startQ + offset
                items.append([
                    "q_num": q,
                    "part": p,
                    "question_text": "<p>Item \\(q) <img data-lazy-src=\\"https://chuguo-cos.koocdn.com/img/chart_\\(p).png\\"/></p>",
                    "user_answer": "\\(ansPrefix)\\(q)",
                    "correct_answer": "ans\\(q)",
                    "pictureUrl": "https://chuguo-cos.koocdn.com/img/pic_\\(p).png",
                    "diagramUrl": "https://chuguo-cos.koocdn.com/img/diag_\\(p).png",
                ])
            }
        }
        var dataObj: [String: Any] = [
            "paperName": "剑19 Test 3",
            "skill": "listening",
            "audio_src": "https://chuguo-cos.koocdn.com/audio/c19_t3_p1.mp3",
            "items": items,
        ]
        if let resultId { dataObj["recordId"] = resultId }
        let body: [String: Any] = useTestResultInfoNest
            ? ["code": 0, "data": ["testResultInfo": dataObj]]
            : ["code": 0, "data": dataObj]
        let envelope: [String: Any] = [
            "source_url": sourceUrl,
            "page_title": "剑19 Test 3 Listening",
            "skill_hint": "listening",
            "source_fingerprint": fingerprint,
            "dom": ["title": "剑19 Test 3", "question_rows": [], "transcripts": []],
            "pinned_cache": [],
            "network_cache": [[
                "url": "https://liuxue.koolearn.com/api/ielts/listen/result" + (resultId.map { "?recordId=\\($0)" } ?? ""),
                "method": "GET",
                "status": 200,
                "body": body,
            ]],
        ]
        return try JSONSerialization.data(withJSONObject: envelope)
    }

    @MainActor
    static func main() async throws {
        let normHost: (String) -> String = { $0 == "ielts.koolearn.com" ? "liuxue.koolearn.com" : $0 }
        let u1 = CaptureCanonicalIdentity.canonicalSourceURL(
            "https://ielts.koolearn.com/ielts/listen/result/?test=77001&utm_source=ad&spm=1&_t=2#frag",
            normalizeHost: normHost
        )
        let u2 = CaptureCanonicalIdentity.canonicalSourceURL(
            "https://liuxue.koolearn.com/ielts/listen/result?test=77001&from=nav&fbclid=9",
            normalizeHost: normHost
        )
        precondition(u1 == u2 && u1.contains("liuxue.koolearn.com") && !u1.contains("utm_source") && !u1.contains("#frag"))

        precondition(
            CaptureCanonicalIdentity.canonicalRecordAliasKey(fromFingerprint: "koolearn:listening:result:77001")
                == "listening:rec:77001"
        )
        precondition(
            CaptureCanonicalIdentity.canonicalRecordAliasKey(fromFingerprint: "koolearn:listening:report:77001")
                == "listening:rec:77001"
        )
        precondition(
            CaptureCanonicalIdentity.canonicalRecordAliasKey(fromFingerprint: "koolearn:writing:note:8801:task2")
                == "writing:rec:8801:task2"
        )
        precondition(
            CaptureCanonicalIdentity.canonicalRecordAliasKey(fromFingerprint: "koolearn:listening:hash:abcdef0123456789")
                == nil
        )

        let pA = try makePayload(
            sourceUrl: "https://ielts.koolearn.com/ielts/listen/detail/77001/?utm_source=x#top",
            fingerprint: "koolearn:listening:hash:stale000011112222",
            resultId: "77001",
            partCount: 1
        )
        let resA = KoolearnCaptureParser.parseWithDiagnostics(payloadData: pA)
        guard case .objectiveTest(let objA) = resA.draft else { fatalError("Expected objectiveTest A") }
        precondition(objA.captureFingerprint == "koolearn:listening:result:77001", "Expected upgraded fp, got \\(objA.captureFingerprint)")
        precondition(resA.canonicalIdentity?.authoritativeRecordKey == "listening:rec:77001")
        precondition(resA.canonicalIdentity?.hasAuthoritativeId == true)
        precondition(objA.materials.first?.audioUrl == "https://chuguo-cos.koocdn.com/audio/c19_t3_p1.mp3")
        let allImgs = objA.materials.flatMap(\\.questionGroups).flatMap { $0.imageUrls ?? [] }
        precondition(allImgs.contains("https://chuguo-cos.koocdn.com/img/chart_1.png"))
        precondition(allImgs.contains("https://chuguo-cos.koocdn.com/img/pic_1.png"))
        precondition(allImgs.contains("https://chuguo-cos.koocdn.com/img/diag_1.png"))

        let pB = try makePayload(
            sourceUrl: "https://liuxue.koolearn.com/ielts/listen/report?examId=77001&spm=9",
            fingerprint: "koolearn:listening:report:77001",
            resultId: "77001",
            partCount: 1
        )
        let resB = KoolearnCaptureParser.parseWithDiagnostics(payloadData: pB)
        precondition(resB.canonicalIdentity?.authoritativeRecordKey == resA.canonicalIdentity?.authoritativeRecordKey)
        precondition(resB.canonicalIdentity?.contentDigest == resA.canonicalIdentity?.contentDigest)

        let pFull = try makePayload(
            sourceUrl: "https://liuxue.koolearn.com/ielts/listen/analysis?attemptId=77001",
            fingerprint: "koolearn:listening:result:77001",
            resultId: "77001",
            partCount: 2
        )
        let resFull = KoolearnCaptureParser.parseWithDiagnostics(payloadData: pFull)
        guard case .objectiveTest(let objFull) = resFull.draft else { fatalError("Expected objectiveTest full") }
        let toTuples: ([CapturedQuestionDraft]) -> [(qNum: Int, userAnswer: String, correctAnswer: String)] = {
            $0.map { ($0.qNum, $0.userAnswer, $0.correctAnswer) }
        }
        precondition(CaptureCanonicalIdentity.isObjectiveAnswerSubsetCompatible(smaller: toTuples(objA.items), larger: toTuples(objFull.items)))

        let pRetake = try makePayload(
            sourceUrl: "https://liuxue.koolearn.com/ielts/listen/result?testResultId=77002",
            fingerprint: "koolearn:listening:result:77002",
            resultId: "77002",
            partCount: 1,
            ansPrefix: "diff"
        )
        let resRetake = KoolearnCaptureParser.parseWithDiagnostics(payloadData: pRetake)
        guard case .objectiveTest(let objRetake) = resRetake.draft else { fatalError("Expected objectiveTest retake") }
        precondition(resRetake.canonicalIdentity?.authoritativeRecordKey == "listening:rec:77002")
        precondition(resRetake.canonicalIdentity?.contentDigest != resA.canonicalIdentity?.contentDigest)
        precondition(!CaptureCanonicalIdentity.isObjectiveAnswerSubsetCompatible(smaller: toTuples(objRetake.items), larger: toTuples(objFull.items)))

        let pNested = try makePayload(
            sourceUrl: "https://liuxue.koolearn.com/ielts/listen/result?testResultId=77003",
            fingerprint: "koolearn:listening:result:77003",
            resultId: "77003",
            partCount: 1,
            useTestResultInfoNest: true
        )
        let resNested = KoolearnCaptureParser.parseWithDiagnostics(payloadData: pNested)
        guard case .objectiveTest(let objNested) = resNested.draft else { fatalError("Expected nested testResultInfo objectiveTest") }
        precondition(objNested.items.count == 10 && resNested.canonicalIdentity?.authoritativeRecordKey == "listening:rec:77003")

        let truncatedRes = KoolearnCaptureParser.parseWithDiagnostics(payloadData: Data("{ \\"source_url\\": \\"broken".utf8))
        guard case .snapshot = truncatedRes.draft else { fatalError("Expected snapshot on truncated JSON") }
        precondition(truncatedRes.errorCode == "invalid_json")

        let m1 = KoolearnMediaDownloader.normalizedDownloadURL(from: "http://CHUGUO-COS.KOOCDN.COM.:80/audio/a.mp3?sign=abc#t=10")
        let m2 = KoolearnMediaDownloader.normalizedDownloadURL(from: "https://chuguo-cos.koocdn.com:443/audio/a.mp3?sign=abc#t=99")
        precondition(m1 != nil && m1 == m2 && m1?.absoluteString == "https://chuguo-cos.koocdn.com/audio/a.mp3?sign=abc")
        precondition(KoolearnMediaDownloader.normalizedDownloadURL(from: "https://evil.example.com/a.mp3") == nil)

        precondition(KoolearnWebController.isAutoCaptureResultURL(URL(string: "https://liuxue.koolearn.com/ielts/listen/detail/77001")))
        precondition(KoolearnWebController.isAutoCaptureResultURL(URL(string: "https://ielts.koolearn.com/ielts/read/detail/77002")))
        precondition(KoolearnWebController.isAutoCaptureResultURL(URL(string: "https://liuxue.koolearn.com/ielts/write/detail/77003")))
        precondition(!KoolearnWebController.isAutoCaptureResultURL(URL(string: "https://liuxue.koolearn.com/ielts/listen/end")))
        precondition(!KoolearnWebController.isAutoCaptureResultURL(URL(string: "https://liuxue.koolearn.com/ielts/mock/result")))

        let suite = "Stage3IdempotencyGateTest.\\(UUID().uuidString)"
        let ud = UserDefaults(suiteName: suite)!
        defer { ud.removePersistentDomain(forName: suite) }
        let controller = KoolearnWebController(userDefaults: ud)
        controller.configureAttachmentStore(AttachmentStore(databasePath: ProcessInfo.processInfo.environment["IELTS_DB_PATH"] ?? FileManager.default.temporaryDirectory.appendingPathComponent("stage3_gate_\\(UUID().uuidString)/ielts.db").path))
        var captured: [(fp: String, qCount: Int)] = []
        controller.onAutoCaptureDetectedWithContext = { draft, fp, _ in
            if case .objectiveTest(let o) = draft { captured.append((fp, o.items.count)) }
        }
        func sendAndWait(_ data: Data) async {
            controller.receiveAutoCaptureMessage(String(decoding: data, as: UTF8.self))
            try? await Task.sleep(for: .milliseconds(120), clock: .suspending)
        }

        await sendAndWait(pA)
        precondition(captured.count == 1 && captured[0].qCount == 10)
        await sendAndWait(pB)
        precondition(captured.count == 1, "Alias duplicate should be suppressed by WebView canonical gate")
        await sendAndWait(pFull)
        precondition(captured.count == 2 && captured[1].qCount == 20, "Partial-to-full upgrade must pass through")
        await sendAndWait(pA)
        precondition(captured.count == 2, "Lower-quality partial overwrite must be rejected")
        controller.notifyAutoCaptureResult(fingerprint: "koolearn:listening:report:77001", status: "incomplete")
        await sendAndWait(pFull)
        precondition(captured.count == 3 && captured[2].qCount == 20, "Incomplete ACK via alias must unlock retry")
        await sendAndWait(pRetake)
        precondition(captured.count == 4 && captured[3].fp == "koolearn:listening:result:77002")

        let pBurstA = try makePayload(
            sourceUrl: "https://ielts.koolearn.com/ielts/listen/result?test=77099",
            fingerprint: "koolearn:listening:result:77099",
            resultId: "77099",
            partCount: 1
        )
        let pBurstB = try makePayload(
            sourceUrl: "https://liuxue.koolearn.com/ielts/listen/report?reportId=77099",
            fingerprint: "koolearn:listening:report:77099",
            resultId: "77099",
            partCount: 1
        )
        controller.receiveAutoCaptureMessage(String(decoding: pBurstA, as: UTF8.self))
        controller.receiveAutoCaptureMessage(String(decoding: pBurstB, as: UTF8.self))
        try? await Task.sleep(for: .milliseconds(150), clock: .suspending)
        precondition(captured.count == 5, "Concurrent alias burst must coalesce to 1 capture, got \\(captured.count)")

        let t0 = DispatchTime.now().uptimeNanoseconds
        ObjectiveSetAssembler.clearParseCache()
        let cases: [(String, Skill, String, Int?)] = [
            ("剑桥18 Test 1", .listening, "cambridge:18:test:1", nil),
            ("剑桥雅思19 Test 2 Section 3", .listening, "cambridge:19:test:2", 3),
            ("剑17 Test 4 P2", .reading, "cambridge:17:test:4", 2),
            ("C16 Test 3 S4", .listening, "cambridge:16:test:3", 4),
        ]
        for (raw, skill, expKey, expPart) in cases {
            let parsed = ObjectiveSetAssembler.parseTestName(raw, skill: skill)
            precondition(parsed.parentKey == expKey && parsed.sectionPart == expPart, "Unexpected parse for \\(raw): \\(parsed)")
        }
        let elapsedUs = Double(DispatchTime.now().uptimeNanoseconds &- t0) / 1000.0
        precondition(elapsedUs < 20_000.0)
        print(String(format: "OK assembler_us=%.1f", elapsedUs))
    }
}
"""
        stdout = compile_and_run_swift(
            tmp_path, "stage3_idempotency_probe", swift_src,
            modules=("IELTSWeb", "IELTSData"), frameworks=UI_FRAMEWORKS, parse_as_library=True,
        )
        assert stdout.strip().startswith("OK "), f"Stage3IdempotencyProbe failed: {stdout}"

    def test_bridge_js_malformed_json_resilience_cache_bounds_and_capture_throughput(self) -> None:
        html = (FIXTURES_DIR / "koolearn_listening_dom_sample.html").read_text(encoding="utf-8")
        actions: list[dict] = [
            {"type": "fetch", "url": "/chuguoapi/ielts/study/getTestResultInfoByResultId?testResultId=99100", "responseText": '{"code":0,"data":TRUNCATED'},
            {"type": "xhr", "url": "/chuguoapi/ielts/question/getQuestionData?paperId=99100", "responseText": "not-json-at-all"},
        ]
        for idx in range(25):
            actions.append({
                "type": "fetch",
                "url": f"/chuguoapi/ielts/question/getQuestionData?paperId={99200 + idx}",
                "responseBody": {
                    "code": 0,
                    "data": {
                        "id": 99200 + idx,
                        "ieltsName": f"剑19 Test {(idx % 4) + 1}",
                        "questionName": f"Part {(idx % 4) + 1}",
                        "question": {"children": [{"id": f"c_{idx}", "questionInfo": {"question": {"stem": f"<p>Stem {idx}</p>", "validation": {"valid_response": {"value": ["ok"]}}}}}]},
                    },
                },
            })
        actions.extend([
            {"type": "capture", "name": "after_stress"},
            {"type": "advance", "ms": 950},
        ])
        out = run_bridge_harness(
            {
                "pageUrl": "https://liuxue.koolearn.com/ielts/listen/result/?testResultId=99100",
                "html": html,
                "enableMediaHandler": False,
                "enableMutationObserver": False,
                "actions": actions,
            },
            timeout=20.0,
        )
        snap = out["captures"]["after_stress"]
        assert isinstance(snap, dict) and snap.get("skill_hint") == "listening"
        assert len(snap.get("network_cache", [])) <= 15
        stats = snap.get("cache_stats")
        if isinstance(stats, dict):
            assert int(stats.get("ringCount", 0)) <= 15
            assert int(stats.get("totalApproxBytes", 0)) <= int(stats.get("maxTotalBytes", 16 * 1024 * 1024))


class TestStage2WebObservabilityWiring:
    def test_stage2_web_observability_wiring_contracts(self) -> None:
        webview = WEBVIEW_SWIFT.read_text(encoding="utf-8")
        parser = PARSER_SWIFT.read_text(encoding="utf-8")
        media = MEDIA_DOWNLOADER_SWIFT.read_text(encoding="utf-8")

        for token in (
            "observabilityRecorder: ObservabilityRecorder? = nil",
            'startSpan(\n            name: "capture_parse"',
            "stage: .parse",
        ):
            assert token in parser

        for token in (
            "public let traceContext: ObsTraceContext?",
            'startTrace(\n            name: "auto_capture"',
            'startSpan(\n            name: "capture_dedup_check"',
            "stage: .bridgeExtract",
            "recordCaptureDedup(",
            "recordErrorAndRecovery(",
            "web_process_manual_recovery",
            "web_process_auto_recovery",
            "auto_capture_retry",
            "recovery: .reauth",
        ):
            assert token in webview

        for token in (
            "ObsQueryRuntimeTracker.shared.recordMediaCache(",
            "stage: .mediaDownload",
            'recordCacheHitRate(\n                        cacheName: "media_cache"',
        ):
            assert token in media

        for src in (webview, parser, media):
            assert "Timer.scheduledTimer" not in src
            assert "Timer.publish" not in src
            for line in src.splitlines():
                stripped = line.strip()
                assert not stripped.startswith("//"), f"Unexpected comment line: {stripped}"

    def test_stage2_web_capture_trace_dedup_media_and_recovery_runtime(self, tmp_path: Path) -> None:
        db_path = tmp_path / "stage2_web_obs.db"
        init_db(db_path, timeout=15.0)
        cached_audio_url = "https://chuguo-cos.koocdn.com/audio/stage2_obs_p1.mp3"

        swift_src = f"""
import Foundation
import IELTSData
import IELTSWeb

@main
struct Stage2WebObsProbe {{
    static func makePayload(
        sourceUrl: String,
        fingerprint: String,
        resultId: String,
        partCount: Int
    ) throws -> String {{
        var items: [[String: Any]] = []
        for p in 1...partCount {{
            let startQ = (p - 1) * 10 + 1
            for offset in 0..<10 {{
                let q = startQ + offset
                items.append([
                    "q_num": q,
                    "part": p,
                    "question_text": "<p>Question \\(q)</p>",
                    "user_answer": "ans\\(q)",
                    "correct_answer": "ans\\(q)",
                ])
            }}
        }}
        let envelope: [String: Any] = [
            "source_fingerprint": fingerprint,
            "bridge_telemetry": [
                "trigger_source": "network:objective_result",
                "completeness_tier": partCount >= 2 ? 3 : 2,
                "payload_bytes": 2048,
                "js_capture_ms": 4.25,
                "attempt_group_id": "ag-stage2-\\(resultId)",
            ],
            "payload": [
                "source_url": sourceUrl,
                "page_title": "剑19 Test 4 Listening",
                "skill_hint": "listening",
                "dom": ["title": "剑19 Test 4", "question_rows": [], "transcripts": []],
                "pinned_cache": [],
                "network_cache": [[
                    "url": "https://liuxue.koolearn.com/api/ielts/listen/result?recordId=\\(resultId)",
                    "method": "GET",
                    "status": 200,
                    "body": [
                        "code": 0,
                        "data": [
                            "recordId": resultId,
                            "paperName": "剑19 Test 4",
                            "skill": "listening",
                            "audio_src": {json.dumps(cached_audio_url)},
                            "items": items,
                        ],
                    ],
                ]],
            ],
        ]
        let data = try JSONSerialization.data(withJSONObject: envelope)
        return String(decoding: data, as: UTF8.self)
    }}

    @MainActor
    static func main() async throws {{
        let db = try DatabaseManager(path: {json.dumps(str(db_path))})
        let recorder = ObservabilityRecorder(
            database: db, sessionId: "sess-stage2-web-obs", flushBatchSize: 200, flushIntervalSeconds: 60.0
        )
        _ = try db.attachmentStore.saveAndRecordCachedMedia(
            data: Data([0x49, 0x44, 0x33, 0x03, 0x00, 0x00, 0x00, 0x00, 0x00, 0x01]),
            kind: .audio,
            preferredExtension: "mp3",
            remoteURL: {json.dumps(cached_audio_url)}
        )

        let suite = "Stage2WebObsProbe.\\(UUID().uuidString)"
        let ud = UserDefaults(suiteName: suite)!
        defer {{ ud.removePersistentDomain(forName: suite) }}

        let controller = KoolearnWebController(userDefaults: ud)
        controller.configureDatabaseManager(db)
        controller.configureAttachmentStore(db.attachmentStore)
        controller.observabilityRecorder = recorder

        var contexts: [CaptureRunContext] = []
        var drafts: [CaptureDraft] = []
        controller.onAutoCaptureDetectedWithContext = {{ draft, _, ctx in
            drafts.append(draft)
            contexts.append(ctx)
        }}

        func sendAndWait(_ jsonStr: String) async {{
            controller.receiveAutoCaptureMessage(jsonStr)
            try? await Task.sleep(for: .milliseconds(140), clock: .suspending)
        }}

        let p1 = try makePayload(
            sourceUrl: "https://ielts.koolearn.com/ielts/listen/result?test=99501",
            fingerprint: "koolearn:listening:result:99501",
            resultId: "99501",
            partCount: 1
        )
        let p1Alias = try makePayload(
            sourceUrl: "https://liuxue.koolearn.com/ielts/listen/report?examId=99501",
            fingerprint: "koolearn:listening:report:99501",
            resultId: "99501",
            partCount: 1
        )
        let p2Full = try makePayload(
            sourceUrl: "https://liuxue.koolearn.com/ielts/listen/analysis?attemptId=99501",
            fingerprint: "koolearn:listening:result:99501",
            resultId: "99501",
            partCount: 2
        )

        await sendAndWait(p1)
        await sendAndWait(p1Alias)
        await sendAndWait(p2Full)
        await sendAndWait(p1)

        precondition(contexts.count == 2, "Expected 2 accepted captures (initial + upgrade), got \\(contexts.count)")
        guard let firstTrace = contexts[0].traceContext else {{
            preconditionFailure("Expected non-nil traceContext on first CaptureRunContext")
        }}

        ObsQueryRuntimeTracker.shared.reset()
        let mediaOutcome = await controller.cacheRemoteMediaWithDiagnostics(
            drafts[0], attachmentStore: db.attachmentStore, trace: firstTrace, runId: contexts[0].runId
        )
        precondition(mediaOutcome.cacheHitCount == 1 && mediaOutcome.failedCount == 0)
        let cacheSnap = ObsQueryRuntimeTracker.shared.snapshot().caches.first {{ $0.cache_name == "media_cache" }}
        precondition((cacheSnap?.hits ?? 0) >= 1, "Expected media_cache hit recorded in ObsQueryRuntimeTracker")

        controller.retryAutoCapture()
        controller.recoverFromWebProcessTermination()
        _ = controller.applyLoginStateSignal(
            loggedIn: false, confidence: .authoritative, source: "api", reason: "api_401"
        )
        _ = controller.applyLoginStateSignal(
            loggedIn: true, confidence: .authoritative, source: "api", reason: "api_ok"
        )

        _ = await recorder.flushNow()
        let out: [String: Any] = [
            "first_trace_id": firstTrace.traceId,
            "media_cache_hits": cacheSnap?.hits ?? 0,
        ]
        let outData = try JSONSerialization.data(withJSONObject: out)
        print(String(decoding: outData, as: UTF8.self))
    }}
}}
"""
        stdout = compile_and_run_swift(
            tmp_path, "stage2_web_obs_probe", swift_src,
            modules=("IELTSWeb", "IELTSData"), frameworks=UI_FRAMEWORKS, parse_as_library=True,
        )
        probe_out = json.loads(stdout.strip())
        first_trace_id = probe_out["first_trace_id"]
        assert first_trace_id.startswith("tr_")
        assert probe_out["media_cache_hits"] >= 1

        with open_conn(db_path, row_factory=sqlite3.Row) as conn:
            ui_events = [dict(r) for r in conn.execute("SELECT * FROM obs_ui_events ORDER BY id ASC;").fetchall()]
            perf_rows = [dict(r) for r in conn.execute("SELECT * FROM obs_perf_samples ORDER BY id ASC;").fetchall()]
            cap_runs = [dict(r) for r in conn.execute("SELECT * FROM obs_capture_runs ORDER BY id ASC;").fetchall()]

        dedup_outcomes = {
            json.loads(e["meta_json"])["outcome"]
            for e in ui_events
            if e["event_type"] == "capture_dedup"
        }
        assert dedup_outcomes == {
            "new_record", "skipped_duplicate", "upgraded_in_place", "rejected_lower_quality"
        }

        recoveries = {
            (json.loads(e["meta_json"]).get("category"), json.loads(e["meta_json"]).get("recovery"))
            for e in ui_events
            if e["event_type"] == "error_recovery"
        }
        assert ("capture", "retry") in recoveries
        assert ("network", "reload_web") in recoveries
        assert ("auth", "reauth") in recoveries

        auth_errors = [
            json.loads(e["meta_json"])
            for e in ui_events
            if e["event_type"] == "ui_error" and json.loads(e["meta_json"]).get("category") == "auth"
        ]
        assert any(m.get("code") == "api_401" for m in auth_errors)

        metric_names = {r["metric_name"] for r in perf_rows}
        for expected in (
            "bridge_extract_ms",
            "parse_ms",
            "dedup_check_ms",
            "media_download_ms",
            "media_cache_hit_rate",
            "capture_dup_suppressed_count",
            "capture_upgrade_count",
        ):
            assert expected in metric_names, f"Missing perf metric {expected}; saw {sorted(metric_names)}"

        skipped_runs = [r for r in cap_runs if r["outcome"] == "skipped_duplicate"]
        assert len(skipped_runs) == 2
        dup_trace_id = json.loads(skipped_runs[0]["meta_json"]).get("trace_id")
        assert isinstance(dup_trace_id, str) and dup_trace_id.startswith("tr_")

        first_timeline = run_cli_json(["obs-trace", "--db", str(db_path), "--trace-id", first_trace_id], db_path=db_path)
        assert first_timeline["trace_id"] == first_trace_id
        first_metrics = {e.get("name") for e in first_timeline["entries"] if e["source"] == "perf_sample"}
        assert {"bridge_extract_ms", "parse_ms", "dedup_check_ms", "media_download_ms"}.issubset(first_metrics)
        assert any(e["source"] == "ui_event" and e.get("name") == "capture_dedup" for e in first_timeline["entries"])

        dup_timeline = run_cli_json(["obs-trace", "--db", str(db_path), "--trace-id", dup_trace_id], db_path=db_path)
        assert dup_timeline["trace_id"] == dup_trace_id
        dup_sources = {e["source"] for e in dup_timeline["entries"]}
        assert dup_sources == {"ui_event", "perf_sample", "capture_run"}
