from __future__ import annotations

import json
import os
import re
import shutil
import sqlite3
import subprocess
import sys
from pathlib import Path

import pytest

REPO_ROOT = Path(__file__).resolve().parent.parent
APP_SOURCES = REPO_ROOT / "app" / "Sources"
BRIDGE_JS = APP_SOURCES / "Web" / "KoolearnCaptureBridge.js"
PARSER_SWIFT = APP_SOURCES / "Web" / "KoolearnCaptureParser.swift"
DOWNLOADER_SWIFT = APP_SOURCES / "Web" / "KoolearnMediaDownloader.swift"
WEBVIEW_SWIFT = APP_SOURCES / "Web" / "KoolearnWebView.swift"
PRACTICE_VIEW_SWIFT = APP_SOURCES / "Views" / "Practice" / "PracticeStudioView.swift"
CAPTURE_SHEET_SWIFT = APP_SOURCES / "Views" / "Practice" / "CaptureSheetView.swift"
INIT_DB_SCRIPT = REPO_ROOT / "scripts" / "init_db.py"
BUILD_DIR = REPO_ROOT / "app" / ".build" / "debug"
CLI_BIN = BUILD_DIR / "ielts-cli"


def _run_init_db(db_path: Path) -> None:
    env = os.environ.copy()
    env["IELTS_DB_PATH"] = str(db_path)
    res = subprocess.run(
        [sys.executable, str(INIT_DB_SCRIPT)],
        env=env,
        cwd=str(REPO_ROOT),
        capture_output=True,
        text=True,
        timeout=15,
    )
    assert res.returncode == 0, f"init_db.py failed:\nstdout={res.stdout}\nstderr={res.stderr}"


def _open_conn(db_path: Path) -> sqlite3.Connection:
    conn = sqlite3.connect(str(db_path), timeout=5.0)
    conn.row_factory = sqlite3.Row
    conn.execute("PRAGMA foreign_keys = ON;")
    conn.execute("PRAGMA busy_timeout = 5000;")
    return conn


def _run_cli(args: list[str], db_path: Path, timeout: int = 20) -> dict:
    assert CLI_BIN.exists(), f"Missing ielts-cli binary at {CLI_BIN}; build app first."
    env = os.environ.copy()
    env["IELTS_DB_PATH"] = str(db_path)
    res = subprocess.run(
        [str(CLI_BIN), *args],
        env=env,
        cwd=str(REPO_ROOT),
        capture_output=True,
        text=True,
        timeout=timeout,
    )
    assert res.returncode == 0, (
        f"ielts-cli {' '.join(args)} failed (rc={res.returncode})\n"
        f"stdout={res.stdout}\nstderr={res.stderr}"
    )
    return json.loads(res.stdout)


def _create_attachment(db_path: Path, subdir: str, filename: str, payload: bytes) -> str:
    attachments_dir = db_path.parent / "attachments" / subdir
    attachments_dir.mkdir(parents=True, exist_ok=True)
    target = attachments_dir / filename
    target.write_bytes(payload)
    return f"attachments/{subdir}/{filename}"


def _compile_and_run_swift(
    tmp_path: Path,
    name: str,
    source: str,
    link_views: bool = False,
) -> str:
    assert (BUILD_DIR / "IELTSData.swiftmodule").exists(), f"IELTSData.swiftmodule missing in {BUILD_DIR}"
    assert (BUILD_DIR / "IELTSWeb.swiftmodule").exists(), f"IELTSWeb.swiftmodule missing in {BUILD_DIR}"
    if link_views:
        assert (BUILD_DIR / "IELTSViews.swiftmodule").exists(), f"IELTSViews.swiftmodule missing in {BUILD_DIR}"

    swift_src = tmp_path / f"{name}.swift"
    exe = tmp_path / name
    swift_src.write_text(source, encoding="utf-8")

    cmd = [
        "swiftc",
        "-parse-as-library",
        "-I",
        str(BUILD_DIR),
        "-L",
        str(BUILD_DIR),
    ]
    if link_views:
        cmd.extend(["-lIELTSViews"])
    cmd.extend(
        [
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
        ]
    )

    compile_res = subprocess.run(
        cmd,
        cwd=str(REPO_ROOT),
        capture_output=True,
        text=True,
        timeout=60,
    )
    assert compile_res.returncode == 0, (
        f"swiftc failed for {name}:\nstdout={compile_res.stdout}\nstderr={compile_res.stderr}"
    )

    run_res = subprocess.run(
        [str(exe)],
        cwd=str(REPO_ROOT),
        capture_output=True,
        text=True,
        timeout=30,
    )
    assert run_res.returncode == 0, (
        f"Swift test binary {name} failed (rc={run_res.returncode}):\n"
        f"stdout={run_res.stdout}\nstderr={run_res.stderr}"
    )
    return run_res.stdout


JS_TELEMETRY_HARNESS = r"""
const fs = require("fs");
const vm = require("vm");

const config = JSON.parse(fs.readFileSync(0, "utf8"));
const bridgeCode = fs.readFileSync(config.bridgePath, "utf8");

let nowMs = 0;
let nextTimerId = 1;
const timers = new Map();

function fakeSetTimeout(fn, delay) {
  const id = nextTimerId++;
  timers.set(id, { id, fn, due: nowMs + Math.max(0, Number(delay || 0)) });
  return id;
}

function fakeClearTimeout(id) {
  timers.delete(id);
}

function runDueTimers(limitMs) {
  const target = nowMs + limitMs;
  while (true) {
    let earliest = null;
    for (const t of timers.values()) {
      if (t.due <= target && (!earliest || t.due < earliest.due)) {
        earliest = t;
      }
    }
    if (!earliest) break;
    nowMs = earliest.due;
    timers.delete(earliest.id);
    earliest.fn();
  }
  nowMs = target;
}

const postedAutoMessages = [];

const bodyEl = {
  nodeType: 1,
  tagName: "BODY",
  className: "",
  id: "",
  innerText: config.bodyText || "Cambridge 18 Test 2 Listening Result",
  textContent: config.bodyText || "Cambridge 18 Test 2 Listening Result",
  querySelector: () => null,
  querySelectorAll: () => [],
};

const documentObj = {
  readyState: "complete",
  visibilityState: "visible",
  title: config.pageTitle || "剑桥雅思18 Test 2 Listening Part 1",
  body: bodyEl,
  documentElement: bodyEl,
  head: { appendChild: () => {} },
  querySelector: () => null,
  querySelectorAll: () => [],
  addEventListener: () => {},
  createElement: () => ({ style: {}, setAttribute: () => {}, appendChild: () => {} }),
};

const locationObj = new URL(config.pageUrl);
const windowObj = {
  location: locationObj,
  document: documentObj,
  history: {
    pushState(_state, _title, url) {
      if (url) {
        const next = new URL(String(url), locationObj.href);
        windowObj.location = next;
      }
    },
    replaceState(_state, _title, url) {
      if (url) {
        const next = new URL(String(url), locationObj.href);
        windowObj.location = next;
      }
    },
  },
  performance: {
    now: () => nowMs,
    getEntriesByType: () => [],
  },
  addEventListener: () => {},
  setTimeout: fakeSetTimeout,
  clearTimeout: fakeClearTimeout,
  webkit: {
    messageHandlers: {
      ieltsWorkbenchAutoCapture: {
        postMessage(msg) {
          postedAutoMessages.push(msg);
        },
      },
    },
  },
  fetch(url) {
    const u = String(url);
    const body = config.fetchResponses[u] || { code: 0, data: {} };
    const text = JSON.stringify(body);
    const resp = {
      url: u,
      status: 200,
      headers: { get: (k) => (String(k).toLowerCase() === "content-type" ? "application/json" : "") },
      clone() {
        return { text: () => Promise.resolve(text) };
      },
      text: () => Promise.resolve(text),
      json: () => Promise.resolve(body),
    };
    return Promise.resolve(resp);
  },
};

const sandbox = {
  window: windowObj,
  document: documentObj,
  location: locationObj,
  history: windowObj.history,
  performance: windowObj.performance,
  URL,
  URLSearchParams,
  setTimeout: fakeSetTimeout,
  clearTimeout: fakeClearTimeout,
  console,
  Promise,
};
sandbox.globalThis = sandbox;
sandbox.self = windowObj;

vm.createContext(sandbox);
vm.runInContext(bridgeCode, sandbox);

(async () => {
  const bridge = windowObj.__ieltsWorkbenchBridge;

  for (const step of config.steps || []) {
    if (step.type === "fetch") {
      await windowObj.fetch(step.url);
      await new Promise((r) => setImmediate(r));
    } else if (step.type === "advance") {
      runDueTimers(step.ms);
    } else if (step.type === "nack") {
      bridge.notifyAutoCaptureResult(step.fingerprint, step.status);
    } else if (step.type === "retry") {
      bridge.retryAutoCapture();
    } else if (step.type === "setBodyText") {
      bodyEl.innerText = step.text;
      bodyEl.textContent = step.text;
    }
  }

  const manualCapture = bridge.capture();
  process.stdout.write(
    JSON.stringify({
      postedRaw: postedAutoMessages,
      manualCapture,
    })
  );
})();
"""


class TestBridgeTelemetryMetadata:
    def test_auto_capture_envelope_retries_trigger_source_and_diagnostics(self) -> None:
        node_bin = shutil.which("node")
        assert node_bin is not None, "node is required to execute KoolearnCaptureBridge.js telemetry tests"

        result_url = "https://liuxue.koolearn.com/chuguoapi/ielts/study/getTestResultInfoByResultId?testResultId=88001"
        question_url = "https://liuxue.koolearn.com/chuguoapi/ielts/question/getQuestionData?id=12345"
        noisy_responses = {
            f"https://liuxue.koolearn.com/chuguoapi/ielts/question/paper?idx={idx}": {"code": 0, "data": {"idx": idx}}
            for idx in range(18)
        }
        fetch_responses = {
            result_url: {
                "code": 0,
                "data": {
                    "testResultId": 88001,
                    "userResultList": [
                        {"childQuestionCode": "Q1", "userAnswer": ["library"], "userResults": ["1"]}
                    ],
                },
            },
            question_url: {
                "code": 0,
                "data": {
                    "questionInfo": {
                        "questionName": "Cambridge 18 Test 2 Listening Part 1",
                        "questionType": "listen",
                        "children": [
                            {
                                "childQuestionCode": "Q1",
                                "question": {
                                    "stem": "<p>Where does the tour start?</p>",
                                    "validation": {"valid_response": {"value": ["library"]}},
                                },
                            }
                        ],
                    }
                },
            },
            **noisy_responses,
        }

        fp = "koolearn:listening:result:88001"
        steps = [
            {"type": "fetch", "url": result_url},
            {"type": "fetch", "url": question_url},
            {"type": "advance", "ms": 1000},
            # Simulate Swift NACKing incomplete once -> triggers retry #1 with trigger_source == "incomplete_retry"
            {"type": "nack", "fingerprint": fp, "status": "incomplete"},
            {"type": "advance", "ms": 1500},
            # Evict the initial result API out of the 15-entry ring buffer to increment evicted_result_api
            *[{"type": "fetch", "url": url} for url in noisy_responses.keys()],
            # Trigger manual retry with a huge body excerpt > 3.5MB? Keep text modest here and verify eviction + retry
            {"type": "retry"},
            {"type": "advance", "ms": 200},
        ]

        res = subprocess.run(
            [node_bin, "-e", JS_TELEMETRY_HARNESS],
            input=json.dumps(
                {
                    "bridgePath": str(BRIDGE_JS),
                    "pageUrl": "https://liuxue.koolearn.com/ielts/listen/result/?id=12345&testResultId=88001",
                    "pageTitle": "剑桥雅思18 Test 2 Listening Part 1",
                    "fetchResponses": fetch_responses,
                    "steps": steps,
                }
            ),
            cwd=str(REPO_ROOT),
            capture_output=True,
            text=True,
            timeout=20,
        )
        assert res.returncode == 0, f"Node telemetry harness failed:\nstdout={res.stdout}\nstderr={res.stderr}"
        out = json.loads(res.stdout)
        posted_raw = out["postedRaw"]
        assert len(posted_raw) >= 3, f"Expected >= 3 auto-capture dispatches, got {len(posted_raw)}"

        # 1. Verify `"source_fingerprint"` remains the very first key so fast prefix scan works
        first_raw = posted_raw[0]
        assert isinstance(first_raw, str)
        assert first_raw.startswith('{"source_fingerprint":'), (
            f"Envelope must start with source_fingerprint for fast prefix scan, got: {first_raw[:80]}"
        )
        first_env = json.loads(first_raw)
        first_tel = first_env["bridge_telemetry"]
        assert first_tel["js_retries"] == 0
        assert first_tel["trigger_source"] in ("network:question_data", "network:objective_result")
        assert first_tel["completeness_tier"] >= 2
        assert first_tel["payload_bytes"] > 100

        # 2. Verify incomplete NACK retry increments js_retries and reports trigger_source == "incomplete_retry"
        retry_env = json.loads(posted_raw[1])
        retry_tel = retry_env["bridge_telemetry"]
        assert retry_tel["js_retries"] == 1
        assert retry_tel["trigger_source"] == "incomplete_retry"

        # 3. Verify manual retry after ring eviction reports trigger_source == "manual_retry" and evicted_result_api >= 1
        manual_retry_env = json.loads(posted_raw[-1])
        manual_retry_tel = manual_retry_env["bridge_telemetry"]
        assert manual_retry_tel["trigger_source"] == "manual_retry"
        assert manual_retry_tel["diagnostics"]["evicted_result_api"] >= 1

        # 4. Verify direct capture() includes lightweight bridge_telemetry
        manual_cap = out["manualCapture"]
        assert "bridge_telemetry" in manual_cap
        assert manual_cap["bridge_telemetry"]["completeness_tier"] >= 1
        assert manual_cap["bridge_telemetry"]["diagnostics"]["evicted_result_api"] >= 1

    def test_auto_capture_failed_event_carries_trigger_source_and_diagnostics(self) -> None:
        node_bin = shutil.which("node")
        assert node_bin is not None

        result_url = "https://liuxue.koolearn.com/chuguoapi/ielts/study/getTestResultInfoByResultId?testResultId=99002"
        fp = "koolearn:listening:result:99002"
        steps = [
            {"type": "fetch", "url": result_url},
            {"type": "advance", "ms": 1000},
            {"type": "nack", "fingerprint": fp, "status": "incomplete"},
            {"type": "advance", "ms": 1200},
            {"type": "nack", "fingerprint": fp, "status": "incomplete"},
            {"type": "advance", "ms": 2200},
            {"type": "nack", "fingerprint": fp, "status": "incomplete"},
            {"type": "advance", "ms": 4200},
            {"type": "nack", "fingerprint": fp, "status": "incomplete"},
        ]

        res = subprocess.run(
            [node_bin, "-e", JS_TELEMETRY_HARNESS],
            input=json.dumps(
                {
                    "bridgePath": str(BRIDGE_JS),
                    "pageUrl": "https://liuxue.koolearn.com/ielts/listen/result/?id=99002&testResultId=99002",
                    "pageTitle": "剑桥雅思18 Test 3 Listening Part 1",
                    "fetchResponses": {result_url: {"code": 0, "data": {"testResultId": 99002, "userResultList": []}}},
                    "steps": steps,
                }
            ),
            cwd=str(REPO_ROOT),
            capture_output=True,
            text=True,
            timeout=20,
        )
        assert res.returncode == 0, res.stderr
        out = json.loads(res.stdout)
        failures = [
            m for m in out["postedRaw"] if isinstance(m, dict) and m.get("event") == "autoCaptureFailed"
        ]
        assert len(failures) == 1, f"Expected 1 autoCaptureFailed event, got {failures}"
        fail = failures[0]
        assert fail["reason"] == "incomplete_exhausted"
        assert fail["retries"] == 3
        assert fail["trigger_source"] == "incomplete_retry"
        assert isinstance(fail["diagnostics"], dict)
        assert set(["js_errors", "trimmed_excerpt", "evicted_result_api"]).issubset(fail["diagnostics"].keys())


class TestCapturePipelineObservabilitySwiftRuntime:
    def test_parser_diagnostics_and_sanitization_and_media_telemetry(self, tmp_path: Path) -> None:
        db_path = tmp_path / "parser_media.db"
        _run_init_db(db_path)
        audio_p1 = _create_attachment(db_path, "audio", "cached_p1.mp3", b"ID3\x03\x00\x00\x00\x00\x00\x01")

        swift_code = f"""
import Foundation
import IELTSData
import IELTSWeb

@main
struct ParserAndMediaHarness {{
    static func main() async throws {{
        // 1. Invalid JSON surfaces structured errorCode & diagnostic without throwing
        let invalidData = "{{not valid json".data(using: .utf8)!
        let invalidRes = KoolearnCaptureParser.parseWithDiagnostics(payloadData: invalidData)
        precondition(invalidRes.errorCode == "invalid_json", "Expected invalid_json, got \\(String(describing: invalidRes.errorCode))")
        precondition(!(invalidRes.errorDetail ?? "").isEmpty, "Expected non-empty errorDetail")
        precondition(invalidRes.diagnostics.contains(where: {{ $0.code == "invalid_json" }}), "Expected invalid_json diagnostic")
        precondition(invalidRes.parseMs >= 0, "Expected non-negative parseMs")
        if case .snapshot = invalidRes.draft {{ }} else {{ preconditionFailure("Expected .snapshot fallback on invalid JSON") }}

        // 2. Non-object JSON root surfaces invalid_json_root
        let arrayData = "[1, 2, 3]".data(using: .utf8)!
        let arrayRes = KoolearnCaptureParser.parseWithDiagnostics(payloadData: arrayData)
        precondition(arrayRes.errorCode == "invalid_json_root", "Expected invalid_json_root")

        // 3. Split objective with unmatched result group + malformed JSON-array answer string emits diagnostics
        let splitObj: [String: Any] = [
            "source_fingerprint": "koolearn:listening:result:77001",
            "bridge_telemetry": [
                "js_retries": 2,
                "trigger_source": "incomplete_retry",
                "completeness_tier": 3,
                "payload_bytes": 4096,
                "diagnostics": ["js_errors": 1, "trimmed_excerpt": 1, "evicted_result_api": 0]
            ],
            "payload": [
                "source_url": "https://liuxue.koolearn.com/ielts/listen/result/?id=77001&testResultId=77001",
                "page_title": "Cambridge 18 Test 1 Listening Part 1",
                "skill_hint": "listening",
                "dom": ["title": "Cambridge 18 Test 1 Listening Part 1"],
                "network_cache": [
                    [
                        "url": "https://liuxue.koolearn.com/chuguoapi/ielts/study/getTestResultInfoByResultId?testResultId=77001",
                        "method": "GET",
                        "status": 200,
                        "body": [
                            "code": 0,
                            "data": [
                                "testResultProcessVos": [
                                    [
                                        "childQuestionCode": "G1",
                                        "userAnswer": "[malformed_json_array]",
                                        "userResults": ["1"]
                                    ]
                                ]
                            ]
                        ]
                    ],
                    [
                        "url": "https://liuxue.koolearn.com/chuguoapi/ielts/question/getQuestionData?id=77001",
                        "method": "GET",
                        "status": 200,
                        "body": [
                            "code": 0,
                            "data": [
                                "questionInfo": [
                                    "questionName": "Cambridge 18 Test 1 Listening Part 1",
                                    "questionType": "listen",
                                    "children": [
                                        [
                                            "childQuestionCode": "G1",
                                            "question": [
                                                "stem": "<p>Q1 stem</p>",
                                                "validation": ["valid_response": ["value": ["library"]]]
                                            ]
                                        ],
                                        [
                                            "childQuestionCode": "G_UNMATCHED",
                                            "question": [
                                                "stem": "<p>Q2 stem</p>",
                                                "validation": ["valid_response": ["value": ["museum"]]]
                                            ]
                                        ]
                                    ]
                                ]
                            ]
                        ]
                    ]
                ]
            ]
        ]
        let splitData = try JSONSerialization.data(withJSONObject: splitObj)
        let splitRes = KoolearnCaptureParser.parseWithDiagnostics(payloadData: splitData)
        precondition(splitRes.errorCode == nil, "Expected nil errorCode for valid split objective")
        precondition(splitRes.bridgeTelemetry?.jsRetries == 2, "Expected jsRetries == 2")
        precondition(splitRes.bridgeTelemetry?.triggerSource == "incomplete_retry", "Expected triggerSource == incomplete_retry")
        precondition(splitRes.bridgeTelemetry?.completenessTier == 3, "Expected completenessTier == 3")
        precondition(splitRes.bridgeTelemetry?.jsErrors == 1, "Expected jsErrors == 1")
        precondition(splitRes.bridgeTelemetry?.trimmedExcerptCount == 1, "Expected trimmedExcerptCount == 1")
        let diagCodes = Set(splitRes.diagnostics.map(\\.code))
        precondition(diagCodes.contains("dropped_result_group"), "Expected dropped_result_group diagnostic, got \\(diagCodes)")
        precondition(diagCodes.contains("malformed_answer_array_json"), "Expected malformed_answer_array_json diagnostic, got \\(diagCodes)")

        // 4. Diagnostic payload sanitizer redacts Cookie/Authorization and caps huge text_excerpt
        let bigExcerpt = String(repeating: "A", count: 25_000)
        let sensitivePayload: [String: Any] = [
            "headers": ["Cookie": "secret_session=abc", "Authorization": "Bearer topsecret"],
            "dom": ["text_excerpt": bigExcerpt],
            "network_cache": [["url": "https://liuxue.koolearn.com/api/keep"]]
        ]
        let sensData = try JSONSerialization.data(withJSONObject: sensitivePayload)
        let sanitized = KoolearnCaptureParser.sanitizeDiagnosticPayloadJSON(from: sensData, maxBytes: 8192)
        precondition(!sanitized.contains("secret_session"), "Cookie must be redacted")
        precondition(!sanitized.contains("topsecret"), "Authorization must be redacted")
        precondition(sanitized.contains("[redacted]"), "Expected [redacted] marker")
        precondition(sanitized.utf8.count <= 8192, "Sanitized payload must stay <= maxBytes, got \\(sanitized.utf8.count)")
        precondition(sanitized.contains("https://liuxue.koolearn.com/api/keep"), "network_cache should be preserved when trimming excerpt")

        // 5. Media downloader tracks durationMs and rejectedHostCount without mutating existing retry/concurrency behavior
        let db = try DatabaseManager(path: {json.dumps(str(db_path))})
        let store = db.attachmentStore
        let draftWithBadHost = CapturedObjectiveTestDraft(
            skill: .listening,
            testName: "Media Telemetry Test",
            practicedDate: "2026-12-07",
            durationMin: 10,
            rawScore: 1,
            bandScore: nil,
            totalQuestions: 1,
            partBreakdown: ["p1": 1],
            items: [
                CapturedQuestionDraft(qNum: 1, part: 1, questionText: "Q1", userAnswer: "a", correctAnswer: "a", isCorrect: true)
            ],
            captureFingerprint: "koolearn:listening:media-tel-1",
            sourceUrl: "https://liuxue.koolearn.com/ielts/listen/result/?id=1",
            materials: [
                PracticeMaterialDraft(
                    part: 1,
                    title: "Part 1",
                    contentBlocks: [ContentBlock(id: "b1", label: "1", text: "Transcript")],
                    questionGroups: [],
                    audioUrl: "https://chuguo-cos.koocdn.com/cached_p1.mp3",
                    audioLocalPath: {json.dumps(audio_p1)}
                ),
                PracticeMaterialDraft(
                    part: 2,
                    title: "Part 2",
                    contentBlocks: [ContentBlock(id: "b2", label: "2", text: "Transcript 2")],
                    questionGroups: [
                        QuestionGroup(
                            groupIndex: 0,
                            qStart: 11,
                            qEnd: 15,
                            questionType: "map",
                            imageUrls: ["https://evil.example.com/map.png"]
                        )
                    ],
                    audioUrl: "https://evil.example.com/p2.mp3",
                    audioLocalPath: ""
                )
            ]
        )
        let mediaOutcome = await KoolearnMediaDownloader.cacheMediaIfNeeded(
            for: .objectiveTest(draftWithBadHost),
            attachmentStore: store
        )
        precondition(mediaOutcome.durationMs >= 0, "Expected non-negative durationMs")
        precondition(mediaOutcome.rejectedHostCount == 2, "Expected 2 rejected host URLs, got \\(mediaOutcome.rejectedHostCount)")
        precondition(mediaOutcome.failedCount == 0, "Rejected hosts should not fabricate network failedCount")

        print("OK")
    }}
}}
"""
        out = _compile_and_run_swift(tmp_path, "parser_media_harness", swift_code, link_views=False)
        assert out.strip() == "OK"

    def test_webview_controller_auto_capture_errors_nav_and_sheet_audit_persistence(
        self, tmp_path: Path
    ) -> None:
        db_path = tmp_path / "pipeline_e2e.db"
        _run_init_db(db_path)
        audio_p1 = _create_attachment(db_path, "audio", "p1_ok.mp3", b"ID3\x03\x00\x00\x00\x00\x00\x01")

        swift_code = f"""
import Foundation
import IELTSData
import IELTSWeb
import IELTSViews

@main
struct PipelineE2EHarness {{
    @MainActor
    static func main() async throws {{
        let db = try DatabaseManager(path: {json.dumps(str(db_path))})
        let recorder = ObservabilityRecorder(
            database: db,
            sessionId: "sess-e2e-web",
            flushBatchSize: 50,
            flushIntervalSeconds: 60.0
        )

        let controller = KoolearnWebController()
        controller.configureDatabaseManager(db)
        controller.observabilityRecorder = recorder

        var detectedContext: CaptureRunContext? = nil
        var detectedDraft: CaptureDraft? = nil
        controller.onAutoCaptureDetectedWithContext = {{ draft, _, ctx in
            detectedDraft = draft
            detectedContext = ctx
        }}

        // 1. Invalid JSON auto-capture -> records parse_error + raw_capture_id
        controller.receiveAutoCaptureMessage("{{broken json payload")
        // 2. Unsupported body type -> records parse_error immediately
        controller.receiveAutoCaptureMessage(12345)
        // 3. Snapshot downgrade envelope -> records incomplete + raw_capture_id
        let snapshotEnvelope = #"{{{{"source_fingerprint":"koolearn:listening:result:55501","bridge_telemetry":{{"js_retries":1,"trigger_source":"incomplete_retry","completeness_tier":1,"payload_bytes":128}},"payload":{{"source_url":"https://liuxue.koolearn.com/ielts/listen/result/?id=55501","page_title":"Empty Page","skill_hint":"listening","dom":{{}},"network_cache":[]}}}}}}"#
            .replacingOccurrences(of: "{{{{", with: "{{")
            .replacingOccurrences(of: "}}}}", with: "}}")
        controller.receiveAutoCaptureMessage(snapshotEnvelope)

        // 4. autoCaptureFailed event -> records incomplete with reason dom_observer_timeout + raw_capture_id
        controller.receiveAutoCaptureMessage([
            "event": "autoCaptureFailed",
            "reason": "dom_observer_timeout",
            "url": "https://liuxue.koolearn.com/ielts/listen/result/?id=55502",
            "pageKind": "listening_result",
            "fingerprint": "koolearn:listening:result:55502",
            "retries": 3,
            "trigger_source": "route_change",
            "diagnostics": ["js_errors": 2]
        ] as [String: Any])

        // 5. Valid structured listening envelope -> triggers onAutoCaptureDetectedWithContext
        let validPayload: [String: Any] = [
            "source_fingerprint": "koolearn:listening:result:66001",
            "bridge_telemetry": [
                "js_retries": 0,
                "trigger_source": "network:objective_result",
                "completeness_tier": 3,
                "payload_bytes": 2048,
                "diagnostics": ["js_errors": 0, "trimmed_excerpt": 0, "evicted_result_api": 0]
            ],
            "payload": [
                "source_url": "https://liuxue.koolearn.com/ielts/listen/result/?id=66001&testResultId=66001",
                "page_title": "Cambridge 18 Test 4 Listening Part 1",
                "skill_hint": "listening",
                "dom": ["title": "Cambridge 18 Test 4 Listening Part 1"],
                "network_cache": [
                    [
                        "url": "https://liuxue.koolearn.com/chuguoapi/ielts/report/mock",
                        "method": "GET",
                        "status": 200,
                        "body": [
                            "skill": "listening",
                            "test_name": "Cambridge 18 Test 4 Listening Part 1",
                            "questions": [
                                ["q_num": 1, "part": 1, "question_text": "Q1", "user_answer": "north", "correct_answer": "north"],
                                ["q_num": 2, "part": 1, "question_text": "Q2", "user_answer": "south", "correct_answer": "east"]
                            ],
                            "materials": [
                                [
                                    "part": 1,
                                    "title": "Part 1",
                                    "audio_url": "https://chuguo-cos.koocdn.com/p1_ok.mp3",
                                    "content_blocks": [
                                        ["id": "b1", "label": "1", "text": "Good morning, welcome to the library orientation session."]
                                    ]
                                ]
                            ]
                        ]
                    ]
                ]
            ]
        ]
        let validData = try JSONSerialization.data(withJSONObject: validPayload)
        let validStr = String(data: validData, encoding: .utf8)!
        controller.receiveAutoCaptureMessage(validStr)

        // Allow detached parse & failure-raw tasks to complete BEFORE reload()
        try await Task.sleep(nanoseconds: 500_000_000)

        // 5b. Test cancelled_superseded when reload() interrupts an in-flight parse task
        let supersededStr = validStr.replacingOccurrences(of: "66001", with: "66099")
        controller.receiveAutoCaptureMessage(supersededStr)
        controller.reload()

        // 6. practice_nav UI events
        controller.selectTab(.mock)
        controller.selectTab(.zhenjing)

        try await Task.sleep(nanoseconds: 250_000_000)

        precondition(detectedDraft != nil && detectedContext != nil, "Expected valid structured draft callback with CaptureRunContext")
        let ctx = detectedContext!
        precondition(!ctx.runId.isEmpty, "Expected non-empty runId")
        precondition(ctx.triggerSource == "network:objective_result", "Expected triggerSource network:objective_result")
        precondition(ctx.completenessTier == 3, "Expected completenessTier == 3")
        precondition(ctx.payloadBytes == validData.count, "Expected exact payloadBytes")

        // 7. Save clean draft via CaptureSheetView.persistAndAuditDraft -> outcome == saved, richness_before == nil, raw_capture_id == nil
        let cleanFp = "koolearn:listening:result:70001"
        let cleanDraft = CapturedObjectiveTestDraft(
            skill: .listening,
            testName: "Cambridge 19 Test 1 Part 1",
            practicedDate: "2026-12-07",
            durationMin: 8,
            rawScore: 2,
            bandScore: nil,
            totalQuestions: 2,
            partBreakdown: ["p1": 2],
            items: [
                CapturedQuestionDraft(qNum: 1, part: 1, questionText: "Name of hotel", userAnswer: "Grand", correctAnswer: "Grand", isCorrect: true, transcriptExcerpt: "The Grand Hotel."),
                CapturedQuestionDraft(qNum: 2, part: 1, questionText: "Room rate", userAnswer: "85", correctAnswer: "85", isCorrect: true, transcriptExcerpt: "Eighty five pounds.")
            ],
            captureFingerprint: cleanFp,
            sourceUrl: "https://liuxue.koolearn.com/ielts/listen/result/?id=70001",
            materials: [
                PracticeMaterialDraft(
                    part: 1,
                    title: "Part 1",
                    contentBlocks: [
                        ContentBlock(id: "b1", label: "A", text: "Welcome to the Grand Hotel reception.")
                    ],
                    questionGroups: [],
                    audioUrl: "https://chuguo-cos.koocdn.com/p1_ok.mp3",
                    audioLocalPath: {json.dumps(audio_p1)}
                )
            ]
        )
        let cleanCtx = CaptureRunContext(
            runId: "run-clean-save",
            sourceUrl: cleanDraft.sourceUrl,
            pageKind: "listening",
            captureFingerprint: cleanFp,
            triggerSource: "network:objective_result",
            jsRetries: 0,
            completenessTier: 3,
            parseMs: 4.5,
            payloadBytes: 1024,
            rawPayloadData: #"{{ "headers": {{ "Cookie": "sid=secret" }}, "ok": true }}"#.replacingOccurrences(of: "{{", with: "{{").replacingOccurrences(of: "}}", with: "}}").data(using: .utf8)
        )
        let r1 = await CaptureSheetView.persistAndAuditDraft(
            .objectiveTest(cleanDraft),
            databaseManager: db,
            mediaMs: 1.2,
            mediaCachedCount: 1,
            mediaFailedCount: 0,
            runContext: cleanCtx,
            observabilityRecorder: recorder
        )
        if case .failure(let err) = r1 {{ preconditionFailure("Clean save failed: \\(err)") }}

        // 8. Richer upgrade save on same fingerprint -> outcome == upgraded, richness_after > richness_before
        var upgradedDraft = cleanDraft
        upgradedDraft.materials[0].contentBlocks.append(
            ContentBlock(id: "b2", label: "B", text: "Breakfast is served from seven to ten.")
        )
        upgradedDraft.materials[0].questionGroups = [
            QuestionGroup(groupIndex: 0, qStart: 1, qEnd: 2, questionType: "fill", instruction: "ONE WORD AND/OR A NUMBER")
        ]
        let upgradeCtx = CaptureRunContext(
            runId: "run-upgrade-save",
            sourceUrl: cleanDraft.sourceUrl,
            pageKind: "listening",
            captureFingerprint: cleanFp,
            triggerSource: "network:question_data",
            jsRetries: 0,
            completenessTier: 3,
            parseMs: 3.1,
            payloadBytes: 2048
        )
        let r2 = await CaptureSheetView.persistAndAuditDraft(
            .objectiveTest(upgradedDraft),
            databaseManager: db,
            wasUpdatingExisting: true,
            mediaMs: 0.4,
            mediaCachedCount: 1,
            mediaFailedCount: 0,
            runContext: upgradeCtx,
            observabilityRecorder: recorder
        )
        if case .failure(let err) = r2 {{ preconditionFailure("Upgrade save failed: \\(err)") }}

        // 9. Richness regression save (stripped materials & audio) -> records regression anomaly + raw_capture_id
        var regressedDraft = cleanDraft
        regressedDraft.materials = []
        let regCtx = CaptureRunContext(
            runId: "run-regression-save",
            sourceUrl: cleanDraft.sourceUrl,
            pageKind: "listening",
            captureFingerprint: cleanFp,
            triggerSource: "manual_capture",
            jsRetries: 0,
            completenessTier: 1,
            parseMs: 2.0,
            payloadBytes: 512,
            rawPayloadData: #"{{ "headers": {{ "Authorization": "Bearer secret-token" }}, "regressed": true }}"#.replacingOccurrences(of: "{{", with: "{{").replacingOccurrences(of: "}}", with: "}}").data(using: .utf8)
        )
        let r3 = await CaptureSheetView.persistAndAuditDraft(
            .objectiveTest(regressedDraft),
            databaseManager: db,
            wasUpdatingExisting: true,
            mediaMs: 0.1,
            mediaFailedCount: 0,
            runContext: regCtx,
            observabilityRecorder: recorder
        )
        if case .failure(let err) = r3 {{ preconditionFailure("Regression save failed: \\(err)") }}

        // 10. Media failure save -> outcome == media_failed + anomalies + raw_capture_id
        let mediaFailCtx = CaptureRunContext(
            runId: "run-media-fail",
            sourceUrl: cleanDraft.sourceUrl,
            pageKind: "listening",
            captureFingerprint: "koolearn:listening:result:70009",
            triggerSource: "network:objective_result",
            jsRetries: 1,
            completenessTier: 3,
            parseMs: 5.0,
            payloadBytes: 1500,
            rawPayloadData: #"{{ "media_fail": true }}"#.replacingOccurrences(of: "{{", with: "{{").replacingOccurrences(of: "}}", with: "}}").data(using: .utf8)
        )
        var mediaFailDraft = cleanDraft
        mediaFailDraft.captureFingerprint = "koolearn:listening:result:70009"
        let r4 = await CaptureSheetView.persistAndAuditDraft(
            .objectiveTest(mediaFailDraft),
            databaseManager: db,
            mediaMs: 420.5,
            mediaCachedCount: 0,
            mediaFailedCount: 1,
            mediaRejectedHostCount: 1,
            mediaWarningMessage: "部分听力音频未能本地缓存",
            runContext: mediaFailCtx,
            observabilityRecorder: recorder
        )
        if case .failure(let err) = r4 {{ preconditionFailure("Media fail save failed: \\(err)") }}

        // 10b. Manual invalid_json .snapshot save must preserve outcome == parse_error (never clobber to saved)
        let invalidSnapRunId = "run-manual-invalid-json-snap"
        recorder.recordCaptureRun(
            ObsCaptureRunDraft(
                runId: invalidSnapRunId,
                sourceUrl: "https://liuxue.koolearn.com/ielts/listen/result/?id=80001",
                pageKind: "snapshot",
                outcome: .parseError,
                errorCode: "invalid_json",
                errorDetail: "Invalid capture JSON"
            )
        )
        let invalidSnapCtx = CaptureRunContext(
            runId: invalidSnapRunId,
            sourceUrl: "https://liuxue.koolearn.com/ielts/listen/result/?id=80001",
            pageKind: "snapshot",
            triggerSource: "manual_capture",
            parseMs: 1.0,
            payloadBytes: 16,
            parseErrorCode: "invalid_json",
            parseErrorDetail: "Invalid capture JSON"
        )
        let invalidSnapRes = await CaptureSheetView.persistAndAuditDraft(
            .snapshot(RawSnapshotDraft(
                sourceUrl: "https://liuxue.koolearn.com/ielts/listen/result/?id=80001",
                pageTitle: "Broken JSON",
                skillHint: "unknown",
                payloadJson: "{{broken",
                status: .pending
            )),
            databaseManager: db,
            runContext: invalidSnapCtx,
            observabilityRecorder: recorder
        )
        let invalidSnapRawId: Int64
        switch invalidSnapRes {{
        case .success(let id): invalidSnapRawId = id
        case .failure(let err): preconditionFailure("Invalid JSON snapshot save failed: \\(err)")
        }}
        precondition(invalidSnapRawId > 0, "Expected positive raw_capture_id for invalid_json snapshot")

        // 10c. Regular manual .snapshot fallback save must record outcome == incomplete (never saved)
        let fallbackSnapCtx = CaptureRunContext(
            runId: "run-manual-fallback-snap",
            sourceUrl: "https://liuxue.koolearn.com/ielts/read/result/?id=80002",
            pageKind: "reading",
            triggerSource: "manual_capture",
            parseMs: 2.0,
            payloadBytes: 64,
            parseErrorCode: "snapshot_fallback",
            parseErrorDetail: "No structured capture matched."
        )
        let fallbackSnapRes = await CaptureSheetView.persistAndAuditDraft(
            .snapshot(RawSnapshotDraft(
                sourceUrl: "https://liuxue.koolearn.com/ielts/read/result/?id=80002",
                pageTitle: "Unrecognized Reading Page",
                skillHint: "reading",
                payloadJson: #"{{ "unrecognized": true }}"#.replacingOccurrences(of: "{{", with: "{{").replacingOccurrences(of: "}}", with: "}}"),
                status: .pending
            )),
            databaseManager: db,
            runContext: fallbackSnapCtx,
            observabilityRecorder: recorder
        )
        if case .failure(let err) = fallbackSnapRes {{ preconditionFailure("Fallback snapshot save failed: \\(err)") }}

        // 10d. Accepted auto-capture clears lastAutoCapturePayloadForFailure so later failure never attaches stale payload
        let acceptedMarkerPayload: [String: Any] = [
            "source_fingerprint": "koolearn:listening:result:66008",
            "payload": [
                "source_url": "https://liuxue.koolearn.com/ielts/listen/result/?id=66008",
                "page_title": "Accepted Stale Marker",
                "skill_hint": "listening",
                "dom": ["title": "STALE_ACCEPTED_SENTINEL_MARKER"],
                "network_cache": []
            ]
        ]
        let acceptedData = try JSONSerialization.data(withJSONObject: acceptedMarkerPayload)
        controller.receiveAutoCaptureMessage(String(data: acceptedData, encoding: .utf8)!)
        try await Task.sleep(nanoseconds: 200_000_000)
        controller.notifyAutoCaptureResult(fingerprint: "koolearn:listening:result:66008", status: "accepted")
        controller.receiveAutoCaptureMessage([
            "event": "autoCaptureFailed",
            "reason": "dom_observer_timeout",
            "url": "https://liuxue.koolearn.com/ielts/listen/result/?id=66008",
            "pageKind": "listening_result",
            "fingerprint": "koolearn:listening:result:66008",
            "retries": 2
        ] as [String: Any])
        try await Task.sleep(nanoseconds: 250_000_000)

        // 10e. handleMemoryPressure() also clears cached auto-capture payload
        let pressureMarkerPayload: [String: Any] = [
            "source_fingerprint": "koolearn:listening:result:66009",
            "payload": [
                "source_url": "https://liuxue.koolearn.com/ielts/listen/result/?id=66009",
                "page_title": "Memory Pressure Marker",
                "skill_hint": "listening",
                "dom": ["title": "STALE_MEM_PRESSURE_SENTINEL"],
                "network_cache": []
            ]
        ]
        let pressureData = try JSONSerialization.data(withJSONObject: pressureMarkerPayload)
        controller.receiveAutoCaptureMessage(String(data: pressureData, encoding: .utf8)!)
        try await Task.sleep(nanoseconds: 200_000_000)
        controller.handleMemoryPressure()
        controller.receiveAutoCaptureMessage([
            "event": "autoCaptureFailed",
            "reason": "dom_observer_timeout",
            "url": "https://liuxue.koolearn.com/ielts/listen/result/?id=66009",
            "pageKind": "listening_result",
            "fingerprint": "koolearn:listening:result:66009",
            "retries": 1
        ] as [String: Any])
        try await Task.sleep(nanoseconds: 250_000_000)

        // 11. Batch-mode nil recorder gating: zero writes when observabilityRecorder == nil
        let silentController = KoolearnWebController()
        silentController.configureDatabaseManager(db)
        silentController.observabilityRecorder = nil
        silentController.receiveAutoCaptureMessage("{{broken while nil recorder")
        silentController.selectTab(.mock)
        try await Task.sleep(nanoseconds: 150_000_000)

        _ = await recorder.flushNow()
        print("OK")
    }}
}}
"""
        out = _compile_and_run_swift(tmp_path, "pipeline_e2e_harness", swift_code, link_views=True)
        assert out.strip() == "OK"

        # Inspect persisted SQLite tables and CLI obs-audit output
        with _open_conn(db_path) as conn:
            runs = [dict(r) for r in conn.execute("SELECT * FROM obs_capture_runs ORDER BY id ASC;").fetchall()]
            ui_events = [dict(r) for r in conn.execute("SELECT * FROM obs_ui_events ORDER BY id ASC;").fetchall()]
            raw_rows = {
                r["id"]: dict(r)
                for r in conn.execute("SELECT * FROM raw_captures ORDER BY id ASC;").fetchall()
            }

        runs_by_id = {r["run_id"]: r for r in runs}
        outcomes = [r["outcome"] for r in runs]
        error_codes = {r["error_code"] for r in runs if r["error_code"]}

        # Auto-capture error paths recorded explicitly (zero silent drops)
        assert "parse_error" in outcomes
        assert "cancelled_superseded" in outcomes
        assert "invalid_json" in error_codes
        assert "ipc_unsupported_body_type" in error_codes
        assert "snapshot_fallback" in error_codes
        assert "dom_observer_timeout" in error_codes

        # Failed auto-capture runs preserved raw_captures and linked raw_capture_id
        for code in ("invalid_json", "snapshot_fallback", "dom_observer_timeout"):
            matching = [r for r in runs if r["error_code"] == code]
            assert len(matching) >= 1, f"Expected >= 1 run for {code}, got {matching}"
            for m in matching:
                raw_id = m["raw_capture_id"]
                assert raw_id is not None and raw_id in raw_rows, f"Expected linked raw_capture_id for {code}"

        # Manual invalid_json snapshot save must keep outcome == parse_error (never clobbered to saved)
        inv_snap = runs_by_id["run-manual-invalid-json-snap"]
        assert inv_snap["outcome"] == "parse_error"
        assert inv_snap["error_code"] == "invalid_json"
        assert inv_snap["raw_capture_id"] is not None
        assert raw_rows[inv_snap["raw_capture_id"]]["status"] == "pending"

        # Regular manual .snapshot fallback save must record outcome == incomplete (never saved)
        fb_snap = runs_by_id["run-manual-fallback-snap"]
        assert fb_snap["outcome"] == "incomplete"
        assert fb_snap["error_code"] == "snapshot_fallback"
        assert fb_snap["raw_capture_id"] is not None
        assert raw_rows[fb_snap["raw_capture_id"]]["status"] == "pending"

        # Background automatic diagnostic raw captures MUST persist with status='failed' (never inflating pending)
        manual_raw_ids = {inv_snap["raw_capture_id"], fb_snap["raw_capture_id"]}
        auto_diag_raw_ids = set(raw_rows.keys()) - manual_raw_ids
        assert len(auto_diag_raw_ids) >= 5
        for rid in auto_diag_raw_ids:
            assert raw_rows[rid]["status"] == "failed", (
                f"Automatic diagnostic raw_capture {rid} should have status='failed', got {raw_rows[rid]['status']!r}"
            )

        # Accepted status and handleMemoryPressure() must clear lastAutoCapturePayloadForFailure
        for fp_key, sentinel in (
            ("koolearn:listening:result:66008", "STALE_ACCEPTED_SENTINEL_MARKER"),
            ("koolearn:listening:result:66009", "STALE_MEM_PRESSURE_SENTINEL"),
        ):
            fail_runs = [
                r
                for r in runs
                if r["capture_fingerprint"] == fp_key and r["error_code"] == "dom_observer_timeout"
            ]
            assert len(fail_runs) == 1, f"Expected 1 dom_observer_timeout run for {fp_key}, got {fail_runs}"
            raw_id = fail_runs[0]["raw_capture_id"]
            assert raw_id is not None and raw_id in raw_rows
            assert sentinel not in raw_rows[raw_id]["payload_json"], (
                f"Stale payload ({sentinel}) leaked into later failure raw_capture for {fp_key}"
            )

        # Clean save: outcome == saved, richness_before == None, anomalies == "[]", no raw_capture_id bloat
        clean = runs_by_id["run-clean-save"]
        assert clean["outcome"] == "saved"
        assert clean["richness_before"] is None
        assert clean["richness_after"] > 0
        assert clean["parse_ms"] == pytest.approx(4.5)
        assert clean["media_ms"] == pytest.approx(1.2)
        assert clean["db_ms"] >= 0
        assert clean["anomalies_json"] == "[]"
        assert clean["raw_capture_id"] is None

        # Upgrade save: outcome == upgraded, richness_after > richness_before
        upg = runs_by_id["run-upgrade-save"]
        assert upg["outcome"] == "upgraded"
        assert upg["richness_before"] == clean["richness_after"]
        assert upg["richness_after"] > upg["richness_before"]
        assert upg["anomalies_json"] == "[]"
        assert upg["raw_capture_id"] is None

        # Regression save: richness_after < richness_before, regression anomaly, linked & redacted raw_capture
        reg = runs_by_id["run-regression-save"]
        assert reg["richness_before"] == upg["richness_after"]
        assert reg["richness_after"] < reg["richness_before"]
        reg_anomalies = {a["code"] for a in json.loads(reg["anomalies_json"])}
        assert "regression" in reg_anomalies
        assert reg["raw_capture_id"] is not None
        reg_raw_payload = raw_rows[reg["raw_capture_id"]]["payload_json"]
        assert "secret-token" not in reg_raw_payload
        assert "[redacted]" in reg_raw_payload

        # Media failure save: outcome == media_failed, media anomalies, linked raw_capture
        mf = runs_by_id["run-media-fail"]
        assert mf["outcome"] == "media_failed"
        assert mf["media_ms"] == pytest.approx(420.5)
        mf_anomalies = {a["code"] for a in json.loads(mf["anomalies_json"])}
        assert "media_download_failed" in mf_anomalies
        assert "media_host_rejected" in mf_anomalies
        assert mf["raw_capture_id"] is not None

        # practice_nav UI events recorded from selectTab / reload (and NOT from silentController)
        nav_events = [e for e in ui_events if e["event_type"] == "practice_nav"]
        actions = [json.loads(e["meta_json"])["action"] for e in nav_events]
        assert actions.count("select_tab") == 2
        assert actions.count("reload") == 1

        # Silent controller wrote ZERO extra raw_captures or invalid_json runs (1 auto + 1 manual invalid_json)
        invalid_json_runs = [r for r in runs if r["error_code"] == "invalid_json"]
        assert len(invalid_json_runs) == 2

        # Verify ielts-cli obs-audit surfaces failures, regressions, and anomalies accurately
        audit_report = _run_cli(["obs-audit", "--db", str(db_path)], db_path)
        assert audit_report["parse_error_count"] >= 2
        assert audit_report["media_failed_count"] >= 1
        assert audit_report["incomplete_count"] >= 2
        assert audit_report["regression_count"] >= 1
        assert audit_report["issue_count"] >= 6

    def test_save_raw_snapshot_honors_status_linked_log_and_cache_isolation(
        self, tmp_path: Path
    ) -> None:
        db_path = tmp_path / "raw_snapshot_status.db"
        _run_init_db(db_path)

        with _open_conn(db_path) as conn:
            cur = conn.execute(
                """
                INSERT INTO practice_logs (practiced_date, skill, test_name, raw_score, band_score, total_questions)
                VALUES ('2026-12-07', 'listening', 'Cambridge 19 Test 2', 31, 7.0, 40);
                """
            )
            seeded_log_id = int(cur.lastrowid)
            conn.commit()

        swift_code = f"""
import Foundation
import IELTSData

@main
struct RawSnapshotStatusHarness {{
    static func main() throws {{
        let db = try DatabaseManager(path: {json.dumps(str(db_path))})

        // Warm read caches & initialize PRAGMA data_version probe before testing isolation
        let initialPending = try db.countPendingRawCaptures()
        precondition(initialPending == 0, "Expected 0 initial pending captures")
        let initialDash = try db.fetchDashboardSnapshot()
        precondition(initialDash.pendingCaptureCount == 0, "Expected 0 initial dashboard pending captures")
        let epochBefore = db.currentMutationEpoch

        // 1. Background diagnostic `.failed` snapshot:
        //    persists status='failed', does NOT increment countPendingRawCaptures(), does NOT bump mutationEpoch.
        let failedId = try db.saveRawSnapshot(
            RawSnapshotDraft(
                sourceUrl: "https://liuxue.koolearn.com/ielts/listen/result/?id=91001",
                pageTitle: "Failed Auto Capture",
                skillHint: "listening",
                payloadJson: #"{{ "diagnostic": "failed" }}"#,
                status: .failed
            )
        )
        precondition(failedId > 0, "Expected positive id for failed raw snapshot")
        precondition(db.currentMutationEpoch == epochBefore, "Failed raw snapshot must NOT bump mutationEpoch")
        let pendingAfterFailed = try db.countPendingRawCaptures()
        precondition(pendingAfterFailed == 0, "Failed raw snapshot must NOT increment countPendingRawCaptures")
        let dashAfterFailed = try db.fetchDashboardSnapshot()
        precondition(dashAfterFailed.pendingCaptureCount == 0, "Dashboard pendingCaptureCount must remain 0")
        precondition(db.currentMutationEpoch == epochBefore, "Subsequent cached reads after .failed write must NOT bump mutationEpoch")

        // 2. `.parsed` snapshot with explicit linkedLogId:
        //    persists status='parsed' + linked_log_id, does NOT increment pending count or bump mutationEpoch.
        let parsedId = try db.saveRawSnapshot(
            RawSnapshotDraft(
                sourceUrl: "https://liuxue.koolearn.com/ielts/listen/result/?id=91002",
                pageTitle: "Parsed Snapshot",
                skillHint: "listening",
                payloadJson: #"{{ "diagnostic": "parsed" }}"#,
                status: .parsed,
                linkedLogId: {seeded_log_id}
            )
        )
        precondition(parsedId > failedId, "Expected increasing id for parsed raw snapshot")
        precondition(db.currentMutationEpoch == epochBefore, "Parsed raw snapshot must NOT bump mutationEpoch")
        let pendingAfterParsed = try db.countPendingRawCaptures()
        precondition(pendingAfterParsed == 0, "Parsed raw snapshot must NOT increment countPendingRawCaptures")
        let dashAfterParsed = try db.fetchDashboardSnapshot()
        precondition(dashAfterParsed.pendingCaptureCount == 0, "Dashboard pendingCaptureCount must remain 0 after .parsed")
        precondition(db.currentMutationEpoch == epochBefore, "Subsequent cached reads after .parsed write must NOT bump mutationEpoch")

        // 3. User-facing `.pending` recovery snapshot:
        //    persists status='pending', DOES bump mutationEpoch, invalidates [.rawCaptures, .dashboard],
        //    and increments both countPendingRawCaptures() and dashboard.pendingCaptureCount to 1.
        let pendingId = try db.saveRawSnapshot(
            RawSnapshotDraft(
                sourceUrl: "https://liuxue.koolearn.com/ielts/read/result/?id=91003",
                pageTitle: "User Recovery Snapshot",
                skillHint: "reading",
                payloadJson: #"{{ "recovery": true }}"#,
                status: .pending
            )
        )
        precondition(pendingId > parsedId, "Expected increasing id for pending raw snapshot")
        precondition(db.currentMutationEpoch > epochBefore, "Pending raw snapshot MUST bump mutationEpoch")
        let pendingAfterPending = try db.countPendingRawCaptures()
        precondition(pendingAfterPending == 1, "Pending raw snapshot MUST increment countPendingRawCaptures to 1")
        let dashAfterPending = try db.fetchDashboardSnapshot()
        precondition(dashAfterPending.pendingCaptureCount == 1, "Pending raw snapshot MUST refresh Dashboard pendingCaptureCount to 1")

        let fetched = try db.fetchRawCaptures()
        let byId = Dictionary(uniqueKeysWithValues: fetched.map {{ ($0.id, $0) }})
        precondition(byId[failedId]?.status == .failed && byId[failedId]?.linkedLogId == nil, "Fetched failed snapshot mismatch")
        precondition(byId[parsedId]?.status == .parsed && byId[parsedId]?.linkedLogId == {seeded_log_id}, "Fetched parsed snapshot mismatch")
        precondition(byId[pendingId]?.status == .pending && byId[pendingId]?.linkedLogId == nil, "Fetched pending snapshot mismatch")

        print("OK")
    }}
}}
"""
        out = _compile_and_run_swift(tmp_path, "raw_snapshot_status_harness", swift_code, link_views=False)
        assert out.strip() == "OK"

        with _open_conn(db_path) as conn:
            rows = [
                (r["page_title"], r["status"], r["linked_log_id"])
                for r in conn.execute(
                    "SELECT page_title, status, linked_log_id FROM raw_captures ORDER BY id ASC;"
                ).fetchall()
            ]
            assert rows == [
                ("Failed Auto Capture", "failed", None),
                ("Parsed Snapshot", "parsed", seeded_log_id),
                ("User Recovery Snapshot", "pending", None),
            ]
            pending_sql_count = conn.execute(
                "SELECT COUNT(*) FROM raw_captures WHERE status = 'pending';"
            ).fetchone()[0]
            assert pending_sql_count == 1


class TestCaptureObservabilityStaticContracts:
    def test_recorder_injection_never_uses_published_or_observed_object(self) -> None:
        web_src = WEBVIEW_SWIFT.read_text(encoding="utf-8")
        assert re.search(
            r"public\s+var\s+observabilityRecorder:\s*ObservabilityRecorder\?", web_src
        ), "KoolearnWebController must expose plain public var observabilityRecorder: ObservabilityRecorder?"
        assert not re.search(
            r"@Published[^\n]*observabilityRecorder", web_src
        ), "observabilityRecorder MUST NOT be @Published on KoolearnWebController"

        for path in (PRACTICE_VIEW_SWIFT, CAPTURE_SHEET_SWIFT):
            src = path.read_text(encoding="utf-8")
            assert re.search(
                r"observabilityRecorder:\s*ObservabilityRecorder\?\s*=\s*nil", src
            ), f"{path.name}.init must accept observabilityRecorder: ObservabilityRecorder? = nil"
            assert not re.search(
                r"@(?:Published|ObservedObject|StateObject)[^\n]*observabilityRecorder", src
            ), f"{path.name} must not wrap observabilityRecorder in an invalidating property wrapper"

    def test_no_silent_try_parse_swallow_in_koolearn_webview(self) -> None:
        web_src = WEBVIEW_SWIFT.read_text(encoding="utf-8")
        assert "try? KoolearnCaptureParser.parse(" not in web_src, (
            "KoolearnWebView.swift must not silently swallow parser errors via try? KoolearnCaptureParser.parse"
        )
        assert "KoolearnCaptureParser.parseWithDiagnostics(" in web_src

    def test_practice_studio_sheet_dismiss_and_queue_observability_contracts(self) -> None:
        practice_src = PRACTICE_VIEW_SWIFT.read_text(encoding="utf-8")
        assert "outcome: .userDismissed" in practice_src
        assert "type: .captureSheetOpen" in practice_src
        assert "type: .captureQueued" in practice_src
        assert "guard presentedSheetItem == nil else { return }" in practice_src
        assert "reconcileSheetPresentationState(" in practice_src
        assert "markActiveSheetSaveFailed(" in practice_src

        # Ensure PracticeAutoCaptureCoordinator exposes zero @Published properties to avoid redraw storms
        coord_idx = practice_src.find("public final class PracticeAutoCaptureCoordinator")
        assert coord_idx != -1, "Expected public final class PracticeAutoCaptureCoordinator"
        next_mark = practice_src.find("// MARK: - Safari-Style", coord_idx)
        assert next_mark != -1
        coord_block = practice_src[coord_idx:next_mark]
        assert "@Published" not in coord_block, (
            "PracticeAutoCaptureCoordinator must NOT declare @Published properties"
        )


class TestPracticeAutoCaptureCoordinatorRuntime:
    def test_coordinator_state_machine_passages_dismiss_reload_tab_switch_and_recovery(
        self, tmp_path: Path
    ) -> None:
        db_path = tmp_path / "coordinator_state_machine.db"
        _run_init_db(db_path)

        swift_code = f"""
import Foundation
import IELTSData
import IELTSWeb
import IELTSViews

@main
struct CoordinatorStateMachineHarness {{
    static func makeReadingDraft(
        passage: Int,
        resultId: Int,
        qStart: Int,
        qCount: Int
    ) -> CapturedObjectiveTestDraft {{
        let items: [CapturedQuestionDraft] = (0..<qCount).map {{ idx in
            let qNum = qStart + idx
            return CapturedQuestionDraft(
                qNum: qNum,
                part: passage,
                questionText: "Passage \\(passage) Q\\(qNum)",
                userAnswer: "TRUE",
                correctAnswer: "TRUE",
                isCorrect: true
            )
        }}
        return CapturedObjectiveTestDraft(
            skill: .reading,
            testName: "剑16 Test 2 Passage \\(passage)",
            practicedDate: "2026-12-08",
            durationMin: 18,
            rawScore: qCount,
            bandScore: nil,
            totalQuestions: qCount,
            partBreakdown: ["p\\(passage)": qCount],
            items: items,
            captureFingerprint: "koolearn:reading:result:\\(resultId)",
            sourceUrl: "https://liuxue.koolearn.com/ielts/read/result/?id=\\(resultId)",
            materials: [
                PracticeMaterialDraft(
                    part: passage,
                    title: "Passage \\(passage)",
                    contentBlocks: [
                        ContentBlock(id: "p\\(passage)-b1", label: "A", text: "Passage \\(passage) body paragraph.")
                    ],
                    questionGroups: [
                        QuestionGroup(groupIndex: 0, qStart: qStart, qEnd: qStart + qCount - 1, questionType: "tfng")
                    ]
                )
            ]
        )
    }}

    static func makeRunContext(
        runId: String,
        url: String,
        pageKind: String,
        fingerprint: String,
        triggerSource: String = "network:objective_result",
        parseErrorCode: String? = nil
    ) -> CaptureRunContext {{
        CaptureRunContext(
            runId: runId,
            sourceUrl: url,
            pageKind: pageKind,
            captureFingerprint: fingerprint,
            triggerSource: triggerSource,
            jsRetries: 0,
            completenessTier: 3,
            parseMs: 4.2,
            payloadBytes: 2048,
            parseErrorCode: parseErrorCode
        )
    }}

    @MainActor
    static func waitUntil(
        timeoutMs: Int = 2000,
        _ condition: @escaping @MainActor () -> Bool
    ) async -> Bool {{
        let deadline = Date().addingTimeInterval(Double(timeoutMs) / 1000.0)
        while Date() < deadline {{
            if condition() {{
                return true
            }}
            try? await Task.sleep(nanoseconds: 10_000_000)
        }}
        return condition()
    }}

    @MainActor
    static func main() async throws {{
        PracticeAutoCaptureSession.shared.clearAllDismissed()
        let db = try DatabaseManager(path: {json.dumps(str(db_path))})
        let recorder = ObservabilityRecorder(
            database: db,
            sessionId: "sess-coord-sm",
            flushBatchSize: 100,
            flushIntervalSeconds: 60.0
        )

        struct PresentedEvent {{
            let sheetId: UUID
            let draft: CaptureDraft
            let runContext: CaptureRunContext?
        }}

        var presentedEvents: [PresentedEvent] = []
        var pendingCounts: [Int] = []

        let coordinator = PracticeAutoCaptureCoordinator()
        coordinator.configure(
            webController: nil,
            databaseManager: db,
            observabilityRecorder: recorder,
            isActive: true,
            isPresentingSheet: false,
            dismissalWatchdogNanoseconds: 120_000_000,
            postDismissDrainDelayNanoseconds: 15_000_000,
            onPresentDraft: {{ sheetId, draft, ctx in
                presentedEvents.append(PresentedEvent(sheetId: sheetId, draft: draft, runContext: ctx))
            }},
            onPendingCountChanged: {{ count in
                pendingCounts.append(count)
            }}
        )

        // ------------------------------------------------------------------
        // Scenario 1: Rapid sequential C16 T2 Reading P1 -> P2 -> P3
        // ------------------------------------------------------------------
        let p1 = makeReadingDraft(passage: 1, resultId: 4220, qStart: 1, qCount: 13)
        let p2 = makeReadingDraft(passage: 2, resultId: 4221, qStart: 14, qCount: 13)
        let p3 = makeReadingDraft(passage: 3, resultId: 4222, qStart: 27, qCount: 14)

        let ctxP1 = makeRunContext(runId: "run-c16-p1", url: p1.sourceUrl, pageKind: "reading", fingerprint: p1.captureFingerprint)
        let ctxP2 = makeRunContext(runId: "run-c16-p2", url: p2.sourceUrl, pageKind: "reading", fingerprint: p2.captureFingerprint)
        let ctxP3 = makeRunContext(runId: "run-c16-p3", url: p3.sourceUrl, pageKind: "reading", fingerprint: p3.captureFingerprint)

        coordinator.handleAutoCaptureDetected(draft: .objectiveTest(p1), fingerprint: p1.captureFingerprint, runContext: ctxP1)
        let p1Presented = await waitUntil {{ presentedEvents.count == 1 }}
        precondition(p1Presented, "P1 should present immediately")
        let sheet1 = presentedEvents[0]
        precondition(sheet1.runContext?.runId == "run-c16-p1", "Expected P1 sheet")
        precondition(coordinator.isPresentingSheet, "isPresentingSheet must be true while P1 is open")

        // Deliver P2 and P3 while P1 sheet is still open -> both must queue without silent drops
        coordinator.handleAutoCaptureDetected(draft: .objectiveTest(p2), fingerprint: p2.captureFingerprint, runContext: ctxP2)
        coordinator.handleAutoCaptureDetected(draft: .objectiveTest(p3), fingerprint: p3.captureFingerprint, runContext: ctxP3)
        let bothQueued = await waitUntil {{ coordinator.pendingQueueCount == 2 }}
        precondition(bothQueued, "P2 and P3 must both be queued while P1 sheet is open")
        precondition(presentedEvents.count == 1, "Queued drafts must not interrupt active P1 sheet")

        // Save P1 and mark awaiting dismissal -> P2 MUST NOT collide before AppKit dismissal finishes
        let saveP1 = await CaptureSheetView.persistAndAuditDraft(
            .objectiveTest(p1),
            databaseManager: db,
            runContext: ctxP1,
            observabilityRecorder: recorder
        )
        if case .failure(let err) = saveP1 {{ preconditionFailure("P1 save failed: \\(err)") }}
        coordinator.handleSheetSaved(
            sheetId: sheet1.sheetId,
            draft: .objectiveTest(p1),
            fingerprint: p1.captureFingerprint,
            expectDismissCallback: true
        )
        precondition(coordinator.isAwaitingSheetDismissal, "Coordinator must hold dismissal guard until onDismiss")
        precondition(coordinator.isPresentingSheet, "isPresentingSheet must stay true during sheet close animation")
        try await Task.sleep(nanoseconds: 40_000_000)
        precondition(presentedEvents.count == 1, "P2 must not open before P1 onDismiss finishes")

        // Now SwiftUI onDismiss fires for P1 -> P2 drains cleanly!
        coordinator.handleSheetDidFinishDismissing(trigger: "sheet_dismiss")
        let p2Presented = await waitUntil {{ presentedEvents.count == 2 }}
        precondition(p2Presented, "P2 must drain cleanly after P1 finishes dismissing")
        let sheet2 = presentedEvents[1]
        precondition(sheet2.runContext?.runId == "run-c16-p2", "Expected P2 sheet second")
        precondition(coordinator.pendingQueueCount == 1, "P3 should remain in queue")

        // User cancels P2 via Cancel button, then SwiftUI onDismiss fires (must record user_dismissed ONCE!)
        coordinator.handleSheetCancelled(sheetId: sheet2.sheetId, trigger: "cancel_button", expectDismissCallback: true)
        precondition(coordinator.isAwaitingSheetDismissal, "Expected awaiting dismissal after P2 cancel")
        coordinator.handleSheetDidFinishDismissing(trigger: "sheet_dismiss")

        let p3Presented = await waitUntil {{ presentedEvents.count == 3 }}
        precondition(p3Presented, "P3 must drain cleanly after P2 cancel + dismiss")
        let sheet3 = presentedEvents[2]
        precondition(sheet3.runContext?.runId == "run-c16-p3", "Expected P3 sheet third")
        precondition(coordinator.pendingQueueCount == 0, "Queue should now be empty")

        // Save P3 with expectDismissCallback=true, and simulate AppKit dropping onDismiss -> watchdog must recover!
        let saveP3 = await CaptureSheetView.persistAndAuditDraft(
            .objectiveTest(p3),
            databaseManager: db,
            runContext: ctxP3,
            observabilityRecorder: recorder
        )
        if case .failure(let err) = saveP3 {{ preconditionFailure("P3 save failed: \\(err)") }}
        coordinator.handleSheetSaved(
            sheetId: sheet3.sheetId,
            draft: .objectiveTest(p3),
            fingerprint: p3.captureFingerprint,
            expectDismissCallback: true
        )
        precondition(coordinator.isAwaitingSheetDismissal, "Expected awaiting dismissal for P3")
        let watchdogRecovered = await waitUntil(timeoutMs: 1000) {{
            !coordinator.isAwaitingSheetDismissal && !coordinator.isPresentingSheet
        }}
        precondition(watchdogRecovered, "Dismissal watchdog must recover isPresentingSheet if onDismiss never fires")

        // ------------------------------------------------------------------
        // Scenario 2: Dismissed P2 suppressed -> Reload clears -> Clean first save (.saved, NOT .upgraded!)
        // ------------------------------------------------------------------
        let ctxP2Suppressed = makeRunContext(runId: "run-c16-p2-suppressed", url: p2.sourceUrl, pageKind: "reading", fingerprint: p2.captureFingerprint)
        coordinator.handleAutoCaptureDetected(draft: .objectiveTest(p2), fingerprint: p2.captureFingerprint, runContext: ctxP2Suppressed)
        try await Task.sleep(nanoseconds: 80_000_000)
        precondition(presentedEvents.count == 3, "Suppressed P2 must not re-open before reload")

        // Explicit reload clears dismissed session memory
        PracticeAutoCaptureSession.shared.clearAllDismissed()
        let ctxP2Retry = makeRunContext(runId: "run-c16-p2-retry", url: p2.sourceUrl, pageKind: "reading", fingerprint: p2.captureFingerprint, triggerSource: "manual_retry")
        coordinator.handleAutoCaptureDetected(draft: .objectiveTest(p2), fingerprint: p2.captureFingerprint, runContext: ctxP2Retry)
        let p2Retried = await waitUntil {{ presentedEvents.count == 4 }}
        precondition(p2Retried, "P2 must re-open after reload clears session dismissal")
        let sheet2Retry = presentedEvents[3]
        let saveP2 = await CaptureSheetView.persistAndAuditDraft(
            .objectiveTest(p2),
            databaseManager: db,
            runContext: ctxP2Retry,
            observabilityRecorder: recorder
        )
        if case .failure(let err) = saveP2 {{ preconditionFailure("P2 retry save failed: \\(err)") }}
        coordinator.handleSheetSaved(
            sheetId: sheet2Retry.sheetId,
            draft: .objectiveTest(p2),
            fingerprint: p2.captureFingerprint,
            expectDismissCallback: false
        )

        // ------------------------------------------------------------------
        // Scenario 3: Tab-switch queue (!isActive) + isPresentingSheet desync recovery + Esc dismiss
        // ------------------------------------------------------------------
        coordinator.isActive = false
        let tabDraft = makeReadingDraft(passage: 1, resultId: 51001, qStart: 1, qCount: 10)
        let ctxTab = makeRunContext(runId: "run-tab-queued", url: tabDraft.sourceUrl, pageKind: "reading", fingerprint: tabDraft.captureFingerprint)
        coordinator.handleAutoCaptureDetected(draft: .objectiveTest(tabDraft), fingerprint: tabDraft.captureFingerprint, runContext: ctxTab)
        let tabQueued = await waitUntil {{ coordinator.pendingQueueCount == 1 }}
        precondition(tabQueued, "Draft arriving while tab inactive must queue")
        precondition(presentedEvents.count == 4, "Inactive tab must not present sheet")

        // Simulate stale isPresentingSheet = true desync before returning to Practice tab
        coordinator.isPresentingSheet = true
        coordinator.isActive = true
        coordinator.reconcileSheetPresentationState(hasPresentedSheet: false)
        precondition(!coordinator.isPresentingSheet, "reconcileSheetPresentationState must clear stuck isPresentingSheet")
        coordinator.drainNextQueuedIfReady(delayNanoseconds: 0)

        let tabDrained = await waitUntil {{ presentedEvents.count == 5 }}
        precondition(tabDrained, "Queued draft must drain immediately after tab switch & desync recovery")

        // Interactive Esc dismiss directly invokes handleSheetDidFinishDismissing without handleSheetCancelled
        coordinator.handleSheetDidFinishDismissing(trigger: "sheet_dismiss")
        precondition(!coordinator.isPresentingSheet, "isPresentingSheet must be false after Esc dismiss")

        // ------------------------------------------------------------------
        // Scenario 4: Manual capture cancel + preserve terminal failure rows (invalid_json / db_save_failed)
        // ------------------------------------------------------------------
        let manualDraft = makeReadingDraft(passage: 2, resultId: 52001, qStart: 14, qCount: 5)
        let ctxManualCancel = makeRunContext(
            runId: "run-manual-cancel",
            url: manualDraft.sourceUrl,
            pageKind: "reading",
            fingerprint: manualDraft.captureFingerprint,
            triggerSource: "manual_capture"
        )
        let manualSheet1 = UUID()
        coordinator.beginManualSheetPresentation(sheetId: manualSheet1, draft: .objectiveTest(manualDraft), runContext: ctxManualCancel)
        coordinator.handleSheetCancelled(sheetId: manualSheet1, trigger: "cancel_button", expectDismissCallback: false)
        precondition(
            !PracticeAutoCaptureSession.shared.shouldSuppress(
                fingerprint: manualDraft.captureFingerprint,
                incomingRichness: CaptureRichnessScore.evaluate(.objectiveTest(manualDraft)),
                draft: .objectiveTest(manualDraft)
            ),
            "Cancelling manual capture must NOT suppress future auto-capture"
        )

        // Pre-recorded invalid_json parse_error MUST NOT be clobbered by user_dismissed on cancel
        let invalidRunId = "run-manual-invalid-preserve"
        recorder.recordCaptureRun(
            ObsCaptureRunDraft(
                runId: invalidRunId,
                sourceUrl: "https://liuxue.koolearn.com/ielts/read/result/?id=52002",
                pageKind: "snapshot",
                outcome: .parseError,
                errorCode: "invalid_json",
                errorDetail: "Malformed JSON payload"
            )
        )
        let invalidCtx = makeRunContext(
            runId: invalidRunId,
            url: "https://liuxue.koolearn.com/ielts/read/result/?id=52002",
            pageKind: "snapshot",
            fingerprint: "",
            triggerSource: "manual_capture",
            parseErrorCode: "invalid_json"
        )
        let invalidSheet = UUID()
        coordinator.beginManualSheetPresentation(
            sheetId: invalidSheet,
            draft: .snapshot(RawSnapshotDraft(sourceUrl: invalidCtx.sourceUrl, pageTitle: "Broken", skillHint: "reading", payloadJson: "{{")),
            runContext: invalidCtx
        )
        coordinator.handleSheetCancelled(sheetId: invalidSheet, trigger: "cancel_button", expectDismissCallback: false)

        // Pre-recorded db_save_failed MUST NOT be clobbered by user_dismissed when user cancels after failure
        let dbFailRunId = "run-manual-dbfail-preserve"
        recorder.recordCaptureRun(
            ObsCaptureRunDraft(
                runId: dbFailRunId,
                sourceUrl: "https://liuxue.koolearn.com/ielts/read/result/?id=52003",
                pageKind: "reading",
                captureFingerprint: "koolearn:reading:result:52003",
                outcome: .incomplete,
                errorCode: "db_save_failed",
                errorDetail: "Disk full"
            )
        )
        let dbFailCtx = makeRunContext(
            runId: dbFailRunId,
            url: "https://liuxue.koolearn.com/ielts/read/result/?id=52003",
            pageKind: "reading",
            fingerprint: "koolearn:reading:result:52003",
            triggerSource: "manual_capture"
        )
        let dbFailSheet = UUID()
        coordinator.beginManualSheetPresentation(sheetId: dbFailSheet, draft: .objectiveTest(manualDraft), runContext: dbFailCtx)
        coordinator.markActiveSheetSaveFailed(sheetId: dbFailSheet)
        coordinator.handleSheetCancelled(sheetId: dbFailSheet, trigger: "cancel_button", expectDismissCallback: false)

        // ------------------------------------------------------------------
        // Scenario 5: Shorter revised writing essay while same-fingerprint sheet is open must queue (not drop!)
        // ------------------------------------------------------------------
        let wFp = "koolearn:writing:task2:61001"
        let w1 = CapturedWritingDraft(
            taskType: .task2,
            testName: "C16 T2 Task 2",
            promptText: "Some people think...",
            essayText: String(repeating: "Original essay sentence with many words. ", count: 35),
            wordCount: 280,
            durationSec: 2100,
            captureFingerprint: wFp,
            sourceUrl: "https://liuxue.koolearn.com/ielts/write/result/?id=61001"
        )
        let w2ShorterRevision = CapturedWritingDraft(
            taskType: .task2,
            testName: "C16 T2 Task 2",
            promptText: "Some people think...",
            essayText: String(repeating: "Revised tighter essay paragraph here. ", count: 25),
            wordCount: 220,
            durationSec: 2200,
            captureFingerprint: wFp,
            sourceUrl: "https://liuxue.koolearn.com/ielts/write/result/?id=61001"
        )
        let ctxW1 = makeRunContext(runId: "run-writing-v1", url: w1.sourceUrl, pageKind: "writing_task2", fingerprint: wFp)
        let ctxW2 = makeRunContext(runId: "run-writing-v2", url: w2ShorterRevision.sourceUrl, pageKind: "writing_task2", fingerprint: wFp)

        coordinator.handleAutoCaptureDetected(draft: .writing(w1), fingerprint: wFp, runContext: ctxW1)
        let w1Presented = await waitUntil {{ presentedEvents.count == 6 }}
        precondition(w1Presented, "Writing v1 should present immediately")
        let sheetW1 = presentedEvents[5]

        coordinator.handleAutoCaptureDetected(draft: .writing(w2ShorterRevision), fingerprint: wFp, runContext: ctxW2)
        let w2Queued = await waitUntil {{ coordinator.pendingQueueCount == 1 }}
        precondition(w2Queued, "Shorter revised writing draft must queue instead of dropping as active_sheet_duplicate")

        // Cancel W1 -> W2 drains cleanly
        coordinator.handleSheetCancelled(sheetId: sheetW1.sheetId, trigger: "cancel_button", expectDismissCallback: false)
        let w2Presented = await waitUntil {{ presentedEvents.count == 7 }}
        precondition(w2Presented, "Revised writing v2 must open after v1 closes")
        coordinator.handleSheetDidFinishDismissing(trigger: "sheet_dismiss")

        // Allow any detached skipped_duplicate audit tasks to finish before flushing
        try await Task.sleep(nanoseconds: 150_000_000)
        _ = await recorder.flushNow()
        print("OK")
    }}
}}
"""
        out = _compile_and_run_swift(tmp_path, "coordinator_sm_harness", swift_code, link_views=True)
        assert out.strip() == "OK"

        with _open_conn(db_path) as conn:
            runs = [dict(r) for r in conn.execute("SELECT * FROM obs_capture_runs ORDER BY id ASC;").fetchall()]
            ui_events = [dict(r) for r in conn.execute("SELECT * FROM obs_ui_events ORDER BY id ASC;").fetchall()]
            logs = [dict(r) for r in conn.execute("SELECT * FROM practice_logs ORDER BY id ASC;").fetchall()]

        # All 3 C16 T2 Reading passages persisted cleanly
        assert len(logs) == 3
        assert {row["capture_fingerprint"] for row in logs} == {
            "koolearn:reading:result:4220",
            "koolearn:reading:result:4221",
            "koolearn:reading:result:4222",
        }

        runs_by_id = {r["run_id"]: r for r in runs}

        # P1 & P3 saved cleanly; P2 first cancelled -> user_dismissed -> suppressed -> reload -> clean saved (NOT upgraded!)
        assert runs_by_id["run-c16-p1"]["outcome"] == "saved"
        assert runs_by_id["run-c16-p3"]["outcome"] == "saved"

        p2_dismissed = runs_by_id["run-c16-p2"]
        assert p2_dismissed["outcome"] == "user_dismissed"
        assert p2_dismissed["error_code"] is None
        assert p2_dismissed["richness_before"] is None
        assert p2_dismissed["richness_after"] is None
        assert p2_dismissed["anomalies_json"] == "[]"
        p2_meta = json.loads(p2_dismissed["meta_json"])
        assert p2_meta["dismiss_trigger"] == "cancel_button"
        assert p2_meta["capture_mode"] == "auto"

        p2_suppressed = runs_by_id["run-c16-p2-suppressed"]
        assert p2_suppressed["outcome"] == "skipped_duplicate"
        assert p2_suppressed["richness_after"] is None
        assert json.loads(p2_suppressed["meta_json"])["skip_reason"] == "session_dismissed"

        p2_retry = runs_by_id["run-c16-p2-retry"]
        assert p2_retry["outcome"] == "saved"
        assert p2_retry["richness_before"] is None
        assert p2_retry["richness_after"] > 0

        # Tab-switch queued draft later dismissed via Esc -> user_dismissed with trigger == sheet_dismiss
        tab_dismissed = runs_by_id["run-tab-queued"]
        assert tab_dismissed["outcome"] == "user_dismissed"
        assert json.loads(tab_dismissed["meta_json"])["dismiss_trigger"] == "sheet_dismiss"

        # Manual cancel recorded user_dismissed with capture_mode == manual
        manual_cancel = runs_by_id["run-manual-cancel"]
        assert manual_cancel["outcome"] == "user_dismissed"
        assert json.loads(manual_cancel["meta_json"])["capture_mode"] == "manual"

        # Terminal failures preserved (NOT overwritten by user_dismissed on cancel!)
        assert runs_by_id["run-manual-invalid-preserve"]["outcome"] == "parse_error"
        assert runs_by_id["run-manual-invalid-preserve"]["error_code"] == "invalid_json"
        assert runs_by_id["run-manual-dbfail-preserve"]["outcome"] == "incomplete"
        assert runs_by_id["run-manual-dbfail-preserve"]["error_code"] == "db_save_failed"

        # Writing v1 & v2 both recorded user_dismissed cleanly (zero silent drops)
        assert runs_by_id["run-writing-v1"]["outcome"] == "user_dismissed"
        assert runs_by_id["run-writing-v2"]["outcome"] == "user_dismissed"

        # UI breadcrumbs recorded for every sheet open & queued draft
        open_events = [e for e in ui_events if e["event_type"] == "capture_sheet_open"]
        queued_events = [e for e in ui_events if e["event_type"] == "capture_queued"]
        open_run_ids = {json.loads(e["meta_json"]).get("run_id") for e in open_events}
        assert {
            "run-c16-p1",
            "run-c16-p2",
            "run-c16-p3",
            "run-c16-p2-retry",
            "run-tab-queued",
            "run-manual-cancel",
            "run-writing-v1",
            "run-writing-v2",
        }.issubset(open_run_ids)

        queued_by_run = {json.loads(e["meta_json"])["run_id"]: json.loads(e["meta_json"]) for e in queued_events}
        assert queued_by_run["run-c16-p2"]["queue_reason"] == "sheet_presenting"
        assert queued_by_run["run-c16-p3"]["queue_reason"] == "sheet_presenting"
        assert queued_by_run["run-tab-queued"]["queue_reason"] == "tab_inactive"
        assert queued_by_run["run-writing-v2"]["queue_reason"] == "sheet_presenting"

        # obs-audit MUST count all 5 user_dismissed rows cleanly and ONLY flag the 2 real failure runs!
        audit = _run_cli(["obs-audit", "--db", str(db_path)], db_path)
        assert audit["outcome_counts"]["user_dismissed"] == 5
        assert audit["outcome_counts"]["saved"] == 3
        assert audit["parse_error_count"] == 1
        assert audit["incomplete_count"] == 1
        assert audit["issue_count"] == 2
        assert {i["run_id"] for i in audit["issues"]} == {
            "run-manual-invalid-preserve",
            "run-manual-dbfail-preserve",
        }
