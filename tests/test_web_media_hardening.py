from __future__ import annotations

import json
import os
import shutil
import subprocess
from pathlib import Path
from typing import Any

import pytest

from conftest import (
    APP_SOURCES,
    BRIDGE_JS,
    REPO_ROOT,
    WEBVIEW_SWIFT,
    compile_and_run_swift,
    init_db,
    open_conn,
    run_bridge_harness,
)

ADBLOCK_SWIFT = APP_SOURCES / "Web" / "AdBlockRules.swift"
WEB_FRAMEWORKS = ("WebKit", "AppKit", "AVFoundation", "SwiftUI")


def _run_node_bridge_probe(js_snippet: str) -> dict[str, Any]:
    node_bin = shutil.which("node")
    assert node_bin is not None, "node executable not found on PATH"
    res = subprocess.run(
        [node_bin, "-e", js_snippet],
        env={**os.environ, "BRIDGE_JS_PATH": str(BRIDGE_JS)},
        cwd=str(REPO_ROOT),
        capture_output=True,
        text=True,
        timeout=20.0,
    )
    assert res.returncode == 0, f"Node probe failed:\nstdout={res.stdout}\nstderr={res.stderr}"
    return json.loads(res.stdout)


class TestP1WebSecurityAndAdBlockHardening:
    @pytest.mark.requires_macos
    def test_adblock_rules_content_hash_no_force_try_and_adr0002_compliant(self, tmp_path: Path) -> None:
        src = ADBLOCK_SWIFT.read_text(encoding="utf-8")
        assert "try!" not in src, "AdBlockRules.swift must not contain unguarded try!"
        assert '".v3"' not in src and "adblock.v3" not in src
        for forbidden_koolearn_block in ("userWordBook", "userwordbook", "wordbook", "/dict/"):
            assert forbidden_koolearn_block not in src, (
                f"ADR-0002 forbids network-blocking Koolearn wordbook/dict endpoint ({forbidden_koolearn_block})"
            )

        swift_code = """
import Foundation
import IELTSWeb

let id1 = AdBlockRules.identifier
let json = AdBlockRules.rulesJSON
precondition(json != nil && !(json!.isEmpty), "Expected valid encoded AdBlock rules JSON")
precondition(id1.hasPrefix("com.ieltsworkbench.koolearn.adblock."), "Unexpected identifier prefix: \\(id1)")
precondition(!id1.hasSuffix(".v3"), "Identifier must be content-hashed, not static .v3")
precondition(id1 == AdBlockRules.contentIdentifier(forRulesJSON: json!), "Identifier must match deterministic SHA-256 of rulesJSON")
let altered = AdBlockRules.contentIdentifier(forRulesJSON: json! + " ")
precondition(altered != id1, "Identifier must change when rulesJSON content changes")
print("OK")
"""
        out = compile_and_run_swift(
            tmp_path,
            "test_adblock_hardening",
            swift_code,
            modules=("IELTSWeb", "IELTSData"),
            frameworks=WEB_FRAMEWORKS,
        )
        assert out.strip() == "OK"

    @pytest.mark.requires_macos
    def test_webview_ipc_trust_boundary_navigation_policy_recovery_and_lifecycle(self, tmp_path: Path) -> None:
        webview_src = WEBVIEW_SWIFT.read_text(encoding="utf-8")
        assert "pauseAllMediaPlayback" in webview_src
        assert "frameInfo.securityOrigin" in webview_src

        db_path = tmp_path / "web_security.db"
        init_db(db_path)

        swift_code = f"""
import Foundation
import IELTSData
import IELTSWeb

@main
struct Runner {{
    static func main() async {{
        // 1. IPC origin/frame allowlist checks
        let koolearnMain = WebScriptMessageOrigin(isMainFrame: true, scheme: "https", host: "liuxue.koolearn.com", url: URL(string: "https://liuxue.koolearn.com/ielts/listen/result/?test=1"))
        let ieltsMain = WebScriptMessageOrigin(isMainFrame: true, scheme: "https", host: "ielts.koolearn.com.")
        let authMain = WebScriptMessageOrigin(isMainFrame: true, scheme: "https", host: "login.koolearn.com")
        let iAuthMain = WebScriptMessageOrigin(isMainFrame: true, scheme: "https", host: "i.koolearn.com")
        let koolearnSubframe = WebScriptMessageOrigin(isMainFrame: false, scheme: "https", host: "liuxue.koolearn.com")
        let koolearnHttp = WebScriptMessageOrigin(isMainFrame: true, scheme: "http", host: "liuxue.koolearn.com")
        let evilMain = WebScriptMessageOrigin(isMainFrame: true, scheme: "https", host: "evil.example.com")
        let spoofMain = WebScriptMessageOrigin(isMainFrame: true, scheme: "https", host: "liuxue.koolearn.com.evil.com")

        for ch in ["ieltsWorkbenchAutoCapture", "ieltsWorkbenchSelection", "ieltsWorkbenchQuickSaveSelection", "ieltsWorkbenchQuickHighlight", "ieltsWorkbenchMediaDiscovered", "ieltsWorkbenchLoginState"] {{
            precondition(KoolearnWebController.isAllowedScriptMessage(name: ch, origin: koolearnMain), "Expected allowed: \\(ch)")
            precondition(KoolearnWebController.isAllowedScriptMessage(name: ch, origin: ieltsMain), "Expected allowed on ielts host: \\(ch)")
            precondition(!KoolearnWebController.isAllowedScriptMessage(name: ch, origin: koolearnSubframe), "Subframe must be rejected: \\(ch)")
            precondition(!KoolearnWebController.isAllowedScriptMessage(name: ch, origin: koolearnHttp), "HTTP must be rejected: \\(ch)")
            precondition(!KoolearnWebController.isAllowedScriptMessage(name: ch, origin: evilMain), "Foreign host must be rejected: \\(ch)")
            precondition(!KoolearnWebController.isAllowedScriptMessage(name: ch, origin: spoofMain), "Spoofed host must be rejected: \\(ch)")
        }}
        precondition(KoolearnWebController.isAllowedScriptMessage(name: "ieltsWorkbenchLoginState", origin: authMain))
        precondition(KoolearnWebController.isAllowedScriptMessage(name: "ieltsWorkbenchLoginState", origin: iAuthMain))
        precondition(!KoolearnWebController.isAllowedScriptMessage(name: "ieltsWorkbenchAutoCapture", origin: authMain), "Auth host must not post autoCapture")
        precondition(!KoolearnWebController.isAllowedScriptMessage(name: "ieltsWorkbenchMediaDiscovered", origin: iAuthMain), "Auth host must not post mediaDiscovered")
        precondition(!KoolearnWebController.isAllowedScriptMessage(name: "unknownChannel", origin: koolearnMain))

        // 2. Navigation policy decisions
        precondition(KoolearnWebController.navigationDecision(for: URL(string: "https://liuxue.koolearn.com/ielts/practice/listen/"), isMainFrame: true, isUserInitiatedLink: false) == .allow)
        precondition(KoolearnWebController.navigationDecision(for: URL(string: "https://passport.xdf.cn/login"), isMainFrame: true, isUserInitiatedLink: false) == .allow)
        precondition(KoolearnWebController.navigationDecision(for: URL(string: "https://open.weixin.qq.com/connect/qrconnect"), isMainFrame: false, isUserInitiatedLink: false) == .allow)
        precondition(KoolearnWebController.navigationDecision(for: URL(string: "https://api.geetest.com/get.php"), isMainFrame: false, isUserInitiatedLink: false) == .allow)
        precondition(KoolearnWebController.navigationDecision(for: URL(string: "about:blank"), isMainFrame: true, isUserInitiatedLink: false) == .allow)
        precondition(KoolearnWebController.navigationDecision(for: URL(string: "data:text/html,hi"), isMainFrame: false, isUserInitiatedLink: false) == .allow)
        precondition(KoolearnWebController.navigationDecision(for: URL(string: "data:text/html,hi"), isMainFrame: false, isUserInitiatedLink: true) == .allow)
        precondition(KoolearnWebController.navigationDecision(for: URL(string: "data:text/html,phish"), isMainFrame: true, isUserInitiatedLink: true) == .cancel)
        precondition(KoolearnWebController.navigationDecision(for: URL(string: "data:text/html,MARKER_MAINFRAME_DATA"), isMainFrame: true, isUserInitiatedLink: false) == .cancel)
        precondition(KoolearnWebController.navigationDecision(for: URL(string: "blob:https://liuxue.koolearn.com/00000000-0000-0000-0000-000000000000"), isMainFrame: false, isUserInitiatedLink: false) == .allow)
        precondition(KoolearnWebController.navigationDecision(for: URL(string: "blob:https://liuxue.koolearn.com/00000000-0000-0000-0000-000000000000"), isMainFrame: false, isUserInitiatedLink: true) == .allow)
        precondition(KoolearnWebController.navigationDecision(for: URL(string: "blob:https://liuxue.koolearn.com/00000000-0000-0000-0000-000000000000"), isMainFrame: true, isUserInitiatedLink: false) == .cancel)
        precondition(KoolearnWebController.navigationDecision(for: URL(string: "blob:https://liuxue.koolearn.com/00000000-0000-0000-0000-000000000000"), isMainFrame: true, isUserInitiatedLink: true) == .cancel)
        precondition(KoolearnWebController.navigationDecision(for: URL(string: "https://example.com/article"), isMainFrame: true, isUserInitiatedLink: true) == .openExternally)
        precondition(KoolearnWebController.navigationDecision(for: URL(string: "https://example.com/redirect"), isMainFrame: true, isUserInitiatedLink: false) == .cancel)
        precondition(KoolearnWebController.navigationDecision(for: URL(string: "http://example.com/insecure"), isMainFrame: true, isUserInitiatedLink: true) == .cancel)
        precondition(KoolearnWebController.navigationDecision(for: URL(string: "file:///etc/passwd"), isMainFrame: true, isUserInitiatedLink: true) == .cancel)
        precondition(KoolearnWebController.navigationDecision(for: URL(string: "javascript:alert(1)"), isMainFrame: true, isUserInitiatedLink: true) == .cancel)
        precondition(KoolearnWebController.navigationDecision(for: URL(string: "tel:123456"), isMainFrame: true, isUserInitiatedLink: true) == .cancel)

        // 3. Runtime controller checks: rejected IPC logging, triggerLogin cancel, late_bridge recovery, lastNavigationError, idempotent tearDown
        let db = try! DatabaseManager(path: {json.dumps(str(db_path))})
        let recorder = ObservabilityRecorder(database: db)
        let ctrl = await MainActor.run {{ () -> KoolearnWebController in
            let c = KoolearnWebController()
            c.observabilityRecorder = recorder
            c.configureDatabaseManager(db)
            c.configureAttachmentStore(db.attachmentStore)
            return c
        }}

        let rejectedAccepted = await MainActor.run {{
            ctrl.handleScriptMessage(name: "ieltsWorkbenchAutoCapture", body: "{{}}", origin: evilMain)
        }}
        precondition(!rejectedAccepted, "Foreign origin IPC must return false")

        let acceptedLogin = await MainActor.run {{
            ctrl.handleScriptMessage(
                name: "ieltsWorkbenchLoginState",
                body: ["logged_in": true, "confidence": "authoritative", "source": "api_auth_info", "reason": "api_auth_info"],
                origin: iAuthMain
            )
        }}
        precondition(acceptedLogin, "Auth signal host loginState must be accepted")
        let loggedInAfterAuth = await MainActor.run {{ ctrl.isLoggedIn }}
        precondition(loggedInAfterAuth, "Controller should reflect logged_in=true from trusted auth host")

        // triggerLogin failure cancels awaiting state instead of staying stuck 120s
        await MainActor.run {{
            ctrl.handleTriggerLoginEvaluation(triggered: false, errorDetail: nil)
            precondition(!ctrl.isAwaitingLogin, "isAwaitingLogin must be cleared on failed triggerLogin")
        }}

        // late_bridge_* injection failure -> onAutoCaptureFailed("bridge_not_loaded") on result/practice routes, ignored on catalog
        var receivedFailures: [AutoCaptureFailureEvent] = []
        await MainActor.run {{
            ctrl.onAutoCaptureFailed = {{ receivedFailures.append($0) }}
            let catalogTriggered = ctrl.reportLateBridgeInjectionFailure(url: URL(string: "https://liuxue.koolearn.com/ielts/practice/listen/")!, detail: "inject_err")
            precondition(!catalogTriggered, "Catalog route must not emit bridge_not_loaded failure")
            let resultTriggered = ctrl.reportLateBridgeInjectionFailure(url: URL(string: "https://liuxue.koolearn.com/ielts/listen/result/?test=901")!, detail: "inject_err")
            precondition(resultTriggered, "Result route must emit bridge_not_loaded failure")
        }}
        precondition(receivedFailures.count == 1 && receivedFailures[0].reason == "bridge_not_loaded")

        // Idempotent tearDown
        await MainActor.run {{
            ctrl.tearDown()
            ctrl.tearDown()
            precondition(ctrl.lastNavigationError == nil)
        }}

        _ = await recorder.flushNow()
        print("OK")
    }}
}}
"""
        out = compile_and_run_swift(
            tmp_path,
            "test_webview_security_runtime",
            swift_code,
            modules=("IELTSWeb", "IELTSData"),
            frameworks=WEB_FRAMEWORKS,
            parse_as_library=True,
        )
        assert out.strip() == "OK"
        with open_conn(db_path) as conn:
            events = [(r[0], r[1]) for r in conn.execute("SELECT entity_type, entity_id FROM obs_ui_events;").fetchall()]
        assert ("ipc_security", "rejected_script_message") in events, f"Missing rejected_script_message: {events}"
        assert ("auth", "trigger_login_failed") in events, f"Missing trigger_login_failed: {events}"

    def test_bridge_js_host_and_subframe_gating_never_patches_foreign_or_subframe_globals(self) -> None:
        probe = r"""
const fs = require("fs");
const vm = require("vm");
const bridgeSrc = fs.readFileSync(process.env.BRIDGE_JS_PATH, "utf8");

function runInEnv({ href, isSubframe }) {
  const origFetch = async function origFetch(url) {
    return {
      url, status: 200,
      headers: { get: () => "application/json" },
      clone() { return { text: async () => JSON.stringify({ status: 0, data: { userId: 777 } }) }; },
    };
  };
  function OrigXHR() {}
  OrigXHR.prototype.open = function open() {};
  OrigXHR.prototype.send = function send() {};
  function OrigAudio() {}
  function OrigMedia() {}
  OrigMedia.prototype.play = function play() {};
  const origPush = function pushState() {};
  const loginMessages = [];

  const win = {
    location: { href },
    fetch: origFetch,
    XMLHttpRequest: OrigXHR,
    Audio: OrigAudio,
    HTMLMediaElement: OrigMedia,
    history: { pushState: origPush, replaceState: function replaceState() {} },
    webkit: { messageHandlers: { ieltsWorkbenchLoginState: { postMessage: (m) => loginMessages.push(m) } } },
    addEventListener() {},
    removeEventListener() {},
    document: { URL: href, readyState: "complete", title: "", querySelectorAll: () => [], querySelector: () => null, addEventListener() {} },
  };
  win.self = win;
  win.top = isSubframe ? {} : win;
  const ctx = vm.createContext({
    window: win,
    document: win.document,
    HTMLMediaElement: OrigMedia,
    URL, URLSearchParams, TextDecoder, structuredClone,
    setTimeout, clearTimeout, console,
  });
  vm.runInContext(bridgeSrc, ctx);
  return {
    installed: Boolean(win.__ieltsWorkbenchBridge?.__installed),
    mode: win.__ieltsWorkbenchBridge?.__mode || null,
    fetchPatched: win.fetch !== origFetch,
    xhrPatched: OrigXHR.prototype.open !== win.XMLHttpRequest.prototype.open || Boolean(win.XMLHttpRequest.prototype.open.__ieltsWbWrapped),
    audioPatched: win.Audio !== OrigAudio,
    mediaPatched: Boolean(OrigMedia.prototype.play.__ieltsWbWrapped),
    historyPatched: win.history.pushState !== origPush,
    hasDomObserver: Boolean(win.__ieltsWorkbenchDomObserver),
  };
}

const out = {
  foreign: runInEnv({ href: "https://example.com/page", isSubframe: false }),
  subframe: runInEnv({ href: "https://liuxue.koolearn.com/ielts/listen/result/?test=1", isSubframe: true }),
  authOnly: runInEnv({ href: "https://login.koolearn.com/sso/toLogin.do", isSubframe: false }),
  koolearn: runInEnv({ href: "https://liuxue.koolearn.com/ielts/practice/listen/", isSubframe: false }),
};
process.stdout.write(JSON.stringify(out));
"""
        res = _run_node_bridge_probe(probe)
        assert res["foreign"]["mode"] == "disabled"
        assert not res["foreign"]["fetchPatched"]
        assert not res["foreign"]["xhrPatched"]
        assert not res["foreign"]["audioPatched"]
        assert not res["foreign"]["mediaPatched"]
        assert not res["foreign"]["historyPatched"]
        assert not res["foreign"]["hasDomObserver"]

        assert not res["subframe"]["installed"]
        assert not res["subframe"]["fetchPatched"]
        assert not res["subframe"]["xhrPatched"]
        assert not res["subframe"]["audioPatched"]
        assert not res["subframe"]["mediaPatched"]

        assert res["authOnly"]["mode"] == "auth_only"
        assert res["authOnly"]["fetchPatched"]
        assert res["authOnly"]["xhrPatched"]
        assert not res["authOnly"]["audioPatched"]
        assert not res["authOnly"]["mediaPatched"]
        assert not res["authOnly"]["historyPatched"]
        assert not res["authOnly"]["hasDomObserver"]

        assert res["koolearn"]["mode"] == "full"
        assert res["koolearn"]["fetchPatched"]
        assert res["koolearn"]["xhrPatched"]
        assert res["koolearn"]["audioPatched"]
        assert res["koolearn"]["historyPatched"]


class TestP1BridgeReliabilityHardening:
    def test_xhr_deep_clone_isolation_binary_request_body_and_wordbook_exclusion(self) -> None:
        probe = r"""
const fs = require("fs");
const vm = require("vm");
const bridgeSrc = fs.readFileSync(process.env.BRIDGE_JS_PATH, "utf8");

function MockXHR() { this._listeners = {}; }
MockXHR.prototype.open = function(m, u) { this._m = m; this._u = u; };
MockXHR.prototype.send = function(b) { this._sent = b; };
MockXHR.prototype.addEventListener = function(ev, fn) { (this._listeners[ev] ||= []).push(fn); };
MockXHR.prototype.getResponseHeader = function() { return "application/json"; };
MockXHR.prototype._emitLoad = function() { (this._listeners.load || []).forEach((fn) => fn.call(this)); };

const href = "https://liuxue.koolearn.com/ielts/write/answer/?id=4192";
const autoMessages = [];
const mediaMessages = [];
const win = {
  location: { href },
  fetch: async (url, init) => ({
    url, status: 200,
    headers: { get: () => "application/json" },
    clone() { return { text: async () => JSON.stringify({ status: 0, data: true }) }; },
  }),
  XMLHttpRequest: MockXHR,
  history: { pushState() {}, replaceState() {} },
  webkit: {
    messageHandlers: {
      ieltsWorkbenchAutoCapture: { postMessage: (m) => autoMessages.push(m) },
      ieltsWorkbenchMediaDiscovered: { postMessage: (m) => mediaMessages.push(m) },
    },
  },
  addEventListener() {},
  removeEventListener() {},
  document: {
    URL: href, readyState: "complete", title: "Writing Task 2",
    querySelectorAll: () => [], querySelector: () => null, addEventListener() {},
  },
};
win.self = win;
win.top = win;
const ctx = vm.createContext({
  window: win, document: win.document,
  URL, URLSearchParams, TextDecoder, TextEncoder, structuredClone,
  Uint8Array, ArrayBuffer, setTimeout, clearTimeout, console,
});
vm.runInContext(bridgeSrc, ctx);

// 1. XHR json response deep-clone prevents SPA nested in-place mutation
const xhr1 = new win.XMLHttpRequest();
xhr1.open("GET", "/chuguoapi/ielts/study/getTestResultInfoByResultId?testResultId=7788");
xhr1.responseType = "json";
const mutableResp = { status: 0, data: { questionList: [{ qNum: 1, userAnswer: "ORIGINAL_ANS" }] } };
xhr1.response = mutableResp;
xhr1.status = 200;
xhr1.responseURL = "https://liuxue.koolearn.com/chuguoapi/ielts/study/getTestResultInfoByResultId?testResultId=7788";
xhr1.send(null);
xhr1._emitLoad();
mutableResp.data.questionList[0].userAnswer = "MUTATED_BY_SPA";

// 2. XHR json response with cyclic ref + function falls back to bounded deep clone without throwing
const xhrCycle = new win.XMLHttpRequest();
xhrCycle.open("GET", "/chuguoapi/ielts/study/getQuestionByCode?questionCode=c16_t1_p1");
xhrCycle.responseType = "json";
const cyclic = { status: 0, data: { stem: "Passage text", fn: () => {} } };
cyclic.data.self = cyclic.data;
xhrCycle.response = cyclic;
xhrCycle.status = 200;
xhrCycle.responseURL = "https://liuxue.koolearn.com/chuguoapi/ielts/study/getQuestionByCode?questionCode=c16_t1_p1";
xhrCycle.send(null);
xhrCycle._emitLoad();

// 3. userWordBook & dictionary endpoints are NEVER cached in ring buffer
for (const noisyUrl of [
  "https://liuxue.koolearn.com/chuguoapi/ielts/userWordBook/getQuestionWordList?questionId=4192",
  "https://liuxue.koolearn.com/chuguoapi/base/dict/query?word=ubiquitous&question=1",
  "https://liuxue.koolearn.com/api/dictionary/lookup?word=resilient&result=1",
]) {
  const x = new win.XMLHttpRequest();
  x.open("GET", noisyUrl);
  x.responseType = "json";
  x.response = { status: 0, data: { word: "ubiquitous" } };
  x.status = 200;
  x.responseURL = noisyUrl;
  x.send(null);
  x._emitLoad();
}

// 4. Uint8Array & ArrayBuffer request bodies (including multibyte UTF-8) are decoded in XHR send
const enc = new TextEncoder();
const binPayload = enc.encode(JSON.stringify({ questionId: 4192, status: 1, content: "This is a full binary-encoded formal essay submission." }));
const xhrBin = new win.XMLHttpRequest();
xhrBin.open("POST", "/chuguoapi/ielts/writeModelEssay/saveUserNote");
xhrBin.responseType = "json";
xhrBin.response = { status: 0, data: true };
xhrBin.status = 200;
xhrBin.responseURL = "https://liuxue.koolearn.com/chuguoapi/ielts/writeModelEssay/saveUserNote";
xhrBin.send(binPayload);
xhrBin._emitLoad();

const abBytes = enc.encode(JSON.stringify({ questionId: 4193, status: 1, content: "雅思写作正式提交 — café 🌍" }));
const abPayload = abBytes.buffer.slice(abBytes.byteOffset, abBytes.byteOffset + abBytes.byteLength);
const xhrAb = new win.XMLHttpRequest();
xhrAb.open("POST", "/chuguoapi/ielts/writeModelEssay/saveUserNote?fmt=ab");
xhrAb.responseType = "json";
xhrAb.response = { status: 0, data: true };
xhrAb.status = 200;
xhrAb.responseURL = "https://liuxue.koolearn.com/chuguoapi/ielts/writeModelEssay/saveUserNote?fmt=ab";
xhrAb.send(abPayload);
xhrAb._emitLoad();

const cached = win.__ieltsWorkbenchBridge.getCachedResponses();
const resEntry = cached.find((e) => e.url.includes("getTestResultInfoByResultId"));
const binEntry = cached.find((e) => e.url.endsWith("saveUserNote"));
const abEntry = cached.find((e) => e.url.includes("saveUserNote?fmt=ab"));
const cycEntry = cached.find((e) => e.url.includes("getQuestionByCode"));
const wordbookCached = cached.filter((e) => /userwordbook|\/dict\/|\/dictionary\//i.test(e.url));

process.stdout.write(JSON.stringify({
  preservedAnswer: resEntry?.body?.data?.questionList?.[0]?.userAnswer || null,
  cyclicStem: cycEntry?.body?.data?.stem || null,
  wordbookCachedCount: wordbookCached.length,
  binReqStatus: binEntry?.request_body?.status ?? null,
  binReqContent: binEntry?.request_body?.content ?? null,
  abReqStatus: abEntry?.request_body?.status ?? null,
  abReqContent: abEntry?.request_body?.content ?? null,
}));
"""
        res = _run_node_bridge_probe(probe)
        assert res["preservedAnswer"] == "ORIGINAL_ANS", f"Nested mutation leaked into cache: {res}"
        assert res["cyclicStem"] == "Passage text"
        assert res["wordbookCachedCount"] == 0, "userWordBook / dict endpoints must not enter ring buffer"
        assert res["binReqStatus"] == 1
        assert "binary-encoded formal essay" in (res["binReqContent"] or "")
        assert res["abReqStatus"] == 1
        assert res["abReqContent"] == "雅思写作正式提交 — café 🌍"

    def test_writing_tab_my_blank_html_and_speaking_my_record_burst_dedup_and_spa_auth_reemit(self) -> None:
        # 1. Writing ?tab=my with blank HTML content ("<p><br></p>") or null list must NOT trigger writing_result
        writing_blank = run_bridge_harness({
            "pageUrl": "https://liuxue.koolearn.com/ielts/write/result/?id=4192&tab=my",
            "html": "<html><head><title>Writing Result</title></head><body><div>Empty</div></body></html>",
            "enableAutoCaptureHandler": True,
            "enableMutationObserver": False,
            "actions": [
                {
                    "type": "fetch",
                    "url": "/chuguoapi/ielts/writeModelEssay/getUserNoteList?questionId=4192",
                    "body": {"status": 0, "data": {"count": 1, "list": [{"id": 1, "status": 1, "content": "<p><br></p><p>&nbsp;</p>"}]}},
                },
                {"type": "advance", "ms": 2000},
                {
                    "type": "fetch",
                    "url": "/chuguoapi/ielts/writeModelEssay/getUserNoteList?questionId=4192",
                    "body": {"status": 0, "data": {"count": 0, "list": None, "content": "wrapper noise"}},
                },
                {"type": "advance", "ms": 2000},
            ],
        })
        assert len(writing_blank["autoCaptureMessages"]) == 0, "Blank HTML / null note list must never trigger writing_result"

        # 2. speaking_my_record deduplicates identical bursts on ?tab=my and fires again only when turn recordings change
        spk_url = "https://liuxue.koolearn.com/ielts/speak/result/?id=4179&tab=my"
        rec1 = "https://daxue-cos.koocdn.com/chuguo/website/2026/12/08/ieltsRecord_1796713700001.mp3"
        rec2 = "https://daxue-cos.koocdn.com/chuguo/website/2026/12/08/ieltsRecord_1796713700002.mp3"
        spk_out = run_bridge_harness({
            "pageUrl": spk_url,
            "html": "<html><head><title>Speaking Result</title></head><body><h1>Part 1 Hometown</h1></body></html>",
            "enableAutoCaptureHandler": True,
            "enableMutationObserver": False,
            "actions": [
                {
                    "type": "fetch",
                    "url": "/chuguoapi/ielts/recordingWall/studentList?childQuestionCode=q1",
                    "body": {"status": 0, "data": {"resultList": [{"recordingUrl": rec1, "createTimeNum": 1796713700001}]}},
                },
                {"type": "advance", "ms": 1000},
                {"type": "checkpoint", "name": "after_first"},
                # Identical burst repeated 3x
                {
                    "type": "fetch",
                    "url": "/chuguoapi/ielts/recordingWall/studentList?childQuestionCode=q1",
                    "body": {"status": 0, "data": {"resultList": [{"recordingUrl": rec1, "createTimeNum": 1796713700001}]}},
                },
                {
                    "type": "fetch",
                    "url": "/chuguoapi/ielts/recordingWall/studentList?childQuestionCode=q1",
                    "body": {"status": 0, "data": {"resultList": [{"recordingUrl": rec1, "createTimeNum": 1796713700001}]}},
                },
                {"type": "advance", "ms": 1000},
                {"type": "checkpoint", "name": "after_duplicate_burst"},
                # New turn q2 arrives -> signature changes -> dispatches upgrade
                {
                    "type": "fetch",
                    "url": "/chuguoapi/ielts/recordingWall/studentList?childQuestionCode=q2",
                    "body": {"status": 0, "data": {"resultList": [{"recordingUrl": rec2, "createTimeNum": 1796713700002}]}},
                },
                {"type": "advance", "ms": 1000},
                {"type": "checkpoint", "name": "after_new_turn"},
            ],
        })
        assert spk_out["checkpoints"]["after_first"]["messageCount"] == 1
        assert spk_out["checkpoints"]["after_duplicate_burst"]["messageCount"] == 1
        assert spk_out["checkpoints"]["after_new_turn"]["messageCount"] == 2

        # 3. Authoritative login state re-emits ONCE per SPA route change
        spa_auth = run_bridge_harness({
            "pageUrl": "https://liuxue.koolearn.com/ielts/practice/listen/",
            "html": '<div class="style_header-wrap__a"><div class="style_login-box__b"><div class="style_placeholder__c"></div></div></div>',
            "enableLoginHandler": True,
            "enableAutoCaptureHandler": False,
            "enableMutationObserver": True,
            "actions": [
                {"type": "fetch", "url": "/chuguoapi/base/user/getInfo", "body": {"status": 0, "data": {"userId": 42}}},
                {"type": "checkpoint", "name": "route1"},
                {"type": "pushState", "url": "/ielts/listen/answer?id=181", "html": "<main>Exam</main>"},
                {"type": "advance", "ms": 300},
                {"type": "checkpoint", "name": "route2"},
            ],
        })
        assert spa_auth["checkpoints"]["route1"]["messageCount"] == 1
        assert spa_auth["checkpoints"]["route2"]["messageCount"] == 2
        assert spa_auth["checkpoints"]["route2"]["lastMessage"]["logged_in"] is True
        assert spa_auth["checkpoints"]["route2"]["lastMessage"]["confidence"] == "authoritative"

        # 4. Excluded teacher audio is never emitted by recordObservedAudioUrl / media discovery
        teacher_out = run_bridge_harness({
            "pageUrl": "https://liuxue.koolearn.com/ielts/listen/answer/?id=200",
            "html": "<html><body></body></html>",
            "enableMediaHandler": True,
            "enableAutoCaptureHandler": False,
            "actions": [
                {"type": "newAudio", "url": "https://chuguo-cos.koocdn.com/yd/imfile/teacher/model_demo.mp3"},
                {"type": "newAudio", "url": "https://chuguo-cos.koocdn.com/ielts/real_listening_part1.mp3"},
                {"type": "advance", "ms": 700},
            ],
        })
        all_urls = [
            item["url"]
            for entry in teacher_out["mediaDiscoveredMessages"]
            for item in entry.get("message", {}).get("urls", [])
        ]
        assert all("/yd/imfile/teacher/" not in u for u in all_urls), f"Teacher audio leaked: {all_urls}"
        assert any("real_listening_part1.mp3" in u for u in all_urls)


@pytest.mark.requires_macos
class TestP2MediaDownloaderAndAttachmentStoreHardening:
    def test_secure_cookies_priority_promotion_auth_refresh_teacher_exclusion_streaming_and_safe_prune(
        self, tmp_path: Path
    ) -> None:
        db_path = tmp_path / "media_store_hardening.db"
        init_db(db_path)

        swift_code = f"""
import CryptoKit
import Foundation
import IELTSData
import IELTSWeb

@main
struct Runner {{
    static func main() async throws {{
        // 1. Secure cookie check on HTTP vs HTTPS
        let secureCookie = HTTPCookie(properties: [
            .domain: ".koocdn.com", .path: "/", .name: "sec_sid", .value: "top_secret", .secure: "TRUE",
        ])!
        let plainCookie = HTTPCookie(properties: [
            .domain: ".koocdn.com", .path: "/", .name: "plain_sid", .value: "ok",
        ])!
        let httpMatches = KoolearnMediaDownloader.matchingCookies(
            for: URL(string: "http://chuguo-cos.koocdn.com/ielts/a.mp3")!,
            from: [secureCookie, plainCookie]
        )
        precondition(httpMatches.map(\\.name) == ["plain_sid"], "Secure cookie must never match HTTP URL: \\(httpMatches.map(\\.name))")
        let httpsMatches = KoolearnMediaDownloader.matchingCookies(
            for: URL(string: "https://chuguo-cos.koocdn.com/ielts/a.mp3")!,
            from: [secureCookie, plainCookie]
        )
        precondition(Set(httpsMatches.map(\\.name)) == ["sec_sid", "plain_sid"])

        // 2. Teacher audio exclusion
        precondition(KoolearnMediaDownloader.isExcludedSpeakingAudioURL("https://chuguo-cos.koocdn.com/yd/imfile/teacher/demo.mp3"))
        precondition(!KoolearnMediaDownloader.isExcludedSpeakingAudioURL("https://chuguo-cos.koocdn.com/ielts/part1.mp3"))

        // 3. Priority promotion prevents .userSave starvation when joining queued .proactivePrefetch
        let promo = await KoolearnMediaDownloader.verifySingleFlightPriorityPromotion()
        precondition(promo.promotedBeforeBlockerFinished, "Promoted userSave flight must run before blocker finishes")
        precondition(promo.userSaveResult == "attachments/audio/promoted_ok.mp3")
        precondition(promo.totalAttempts == 1)

        // 4. HTTP 401 cookie refresh retries once BEFORE tripping cooldown
        let authRefresh = await KoolearnMediaDownloader.verifyAuthRefreshBeforeCooldown()
        precondition(authRefresh.succeededAfterRefresh, "Expected download to succeed after cookie refresh")
        precondition(authRefresh.refreshCalls == 1, "Expected exactly 1 cookie refresh call")
        precondition(!authRefresh.gateInCooldownAfterSuccess, "Gate must NOT trip cooldown when refresh succeeds")

        // 5. AttachmentStore direct streaming to .tmp/ + incremental SHA-256 atomic commit + sweepStaleTempFiles
        let store = AttachmentStore(databasePath: {json.dumps(str(db_path))})
        let payload = Data("ID3".utf8) + Data(repeating: 0x42, count: 512)
        let tempURL = try store.prepareStreamingTempFileURL(prefix: "audio")
        precondition(tempURL.path.contains("/attachments/.tmp/"), "Streaming temp file must live in attachments/.tmp/")
        try payload.write(to: tempURL)
        let digest = SHA256.hash(data: payload)
        let t0 = Date(timeIntervalSince1970: 1_700_000_000)
        let streamedURL = "https://chuguo-cos.koocdn.com/ielts/streamed_p1.mp3"
        let streamedRel = try store.commitStreamedCachedMedia(
            tempFileURL: tempURL, sha256Digest: digest, byteCount: Int64(payload.count),
            kind: .audio, preferredExtension: "mp3", remoteURL: streamedURL, now: t0
        )
        precondition(!FileManager.default.fileExists(atPath: tempURL.path), "Temp file must be atomically moved, not left behind")
        precondition(store.existingFileURL(forRelativePath: streamedRel) != nil)
        precondition(store.cachedRelativePath(forRemoteURL: streamedURL, now: t0) == streamedRel)
        precondition(store.cachedMediaLastAccessedAt(forRemoteURL: streamedURL) == t0)

        // Stale temp file sweep
        let staleTmp = try store.prepareStreamingTempFileURL(prefix: "stale")
        try Data("stale".utf8).write(to: staleTmp)
        let oldDate = t0.addingTimeInterval(-7200)
        try FileManager.default.setAttributes([.modificationDate: oldDate], ofItemAtPath: staleTmp.path)
        let freshTmp = try store.prepareStreamingTempFileURL(prefix: "fresh")
        try Data("fresh".utf8).write(to: freshTmp)
        try FileManager.default.setAttributes([.modificationDate: t0], ofItemAtPath: freshTmp.path)
        let swept = store.sweepStaleTempFiles(olderThan: 3600, now: t0)
        precondition(swept == 1, "Expected exactly 1 stale temp swept, got \\(swept)")
        precondition(!FileManager.default.fileExists(atPath: staleTmp.path))
        precondition(FileManager.default.fileExists(atPath: freshTmp.path))
        try? FileManager.default.removeItem(at: freshTmp)

        // 6. ADR-0005 §2.2.5 & Red Line 4 SAFE orphan pruning with last_accessed_at + referencedRemoteURLs
        let imgReferencedByRemoteURL = "https://chuguo-cos.koocdn.com/ielts/chart_archived_only.png"
        let imgStaleUnreferencedURL = "https://chuguo-cos.koocdn.com/ielts/stale_prefetch_orphan.png"
        let imgFreshUnreferencedURL = "https://chuguo-cos.koocdn.com/ielts/fresh_prefetch.png"
        let pngHeader = Data([0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A])

        func commitImg(_ tag: UInt8, _ remote: String, at date: Date) throws -> String {{
            let bytes = pngHeader + Data(repeating: tag, count: 64)
            let tmp = try store.prepareStreamingTempFileURL(prefix: "image")
            try bytes.write(to: tmp)
            let rel = try store.commitStreamedCachedMedia(
                tempFileURL: tmp, sha256Digest: SHA256.hash(data: bytes), byteCount: Int64(bytes.count),
                kind: .image, preferredExtension: "png", remoteURL: remote, now: date
            )
            if let abs = store.existingFileURL(forRelativePath: rel) {{
                try FileManager.default.setAttributes([.modificationDate: date], ofItemAtPath: abs.path)
            }}
            return rel
        }}

        let tenDaysAgo = t0.addingTimeInterval(-10 * 86_400)
        let oneDayAgo = t0.addingTimeInterval(-1 * 86_400)
        let relRemoteOnly = try commitImg(0x11, imgReferencedByRemoteURL, at: tenDaysAgo)
        let relStaleOrphan = try commitImg(0x22, imgStaleUnreferencedURL, at: tenDaysAgo)
        let relFreshPrefetch = try commitImg(0x33, imgFreshUnreferencedURL, at: oneDayAgo)

        // Legacy call (referencedRemoteURLs == nil) must NOT evict indexed entries
        let legacyDeleted = store.pruneOrphanAttachments(referencedPaths: [streamedRel], minimumAgeSeconds: 0, now: t0)
        precondition(legacyDeleted == 0, "Legacy prune without referencedRemoteURLs must not evict index entries")

        // Safe prune with referencedRemoteURLs:
        // - streamedRel kept (in referencedPaths)
        // - relRemoteOnly kept (remote URL in referencedRemoteURLs even though > 10d old & not in referencedPaths!)
        // - relFreshPrefetch kept (last_accessed_at is 1d < 7d TTL!)
        // - relStaleOrphan EVICTED & DELETED (unreferenced path + unreferenced remote URL + 10d >= 7d TTL!)
        let safeDeleted = store.pruneOrphanAttachments(
            referencedPaths: [streamedRel],
            referencedRemoteURLs: [imgReferencedByRemoteURL],
            minimumAgeSeconds: 0,
            stalePrefetchTTL: 7 * 86_400,
            now: t0
        )
        precondition(safeDeleted == 1, "Expected exactly 1 stale unreferenced prefetch deleted, got \\(safeDeleted)")
        precondition(store.existingFileURL(forRelativePath: streamedRel) != nil)
        precondition(store.existingFileURL(forRelativePath: relRemoteOnly) != nil, "ADR-0005 remote-URL referenced image must be preserved!")
        precondition(store.cachedRelativePath(forRemoteURL: imgReferencedByRemoteURL, now: t0) == relRemoteOnly)
        precondition(store.existingFileURL(forRelativePath: relFreshPrefetch) != nil, "Fresh prefetch within TTL must be preserved!")
        precondition(store.existingFileURL(forRelativePath: relStaleOrphan) == nil, "Stale unreferenced prefetch must be deleted")
        precondition(store.cachedRelativePath(forRemoteURL: imgStaleUnreferencedURL, now: t0) == nil)

        // 7. Backward-compatibility: legacy string-only media_url_index.json decodes cleanly
        let legacyURL = "https://chuguo-cos.koocdn.com/ielts/legacy_string_entry.mp3"
        let indexPath = store.attachmentsDirectoryURL.appendingPathComponent("media_url_index.json")
        let legacyJSON = try JSONSerialization.data(withJSONObject: [legacyURL: streamedRel], options: [.sortedKeys])
        try legacyJSON.write(to: indexPath, options: [.atomic])
        AttachmentStore.purgeAllMemoryCaches()
        precondition(store.cachedRelativePath(forRemoteURL: legacyURL, now: t0) == streamedRel, "Legacy string-only index must decode cleanly")

        print("OK")
    }}
}}
"""
        out = compile_and_run_swift(
            tmp_path,
            "test_media_and_attachment_store_hardening",
            swift_code,
            modules=("IELTSWeb", "IELTSData"),
            frameworks=WEB_FRAMEWORKS,
            parse_as_library=True,
        )
        assert out.strip() == "OK"
