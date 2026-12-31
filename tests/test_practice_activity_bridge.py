from __future__ import annotations

import json
import shutil
import subprocess
from typing import Any

from conftest import BRIDGE_JS, run_bridge_harness


def _run_activity(
    *,
    page_url: str = "https://liuxue.koolearn.com/ielts/read/answer/?id=4220&source=order",
    html: str = "<html><head><title>剑16 Test 2 Passage 1</title></head><body></body></html>",
    actions: list[dict[str, Any]] | None = None,
    enable_activity: bool = True,
    enable_auto_capture: bool = False,
    enable_media: bool = False,
    enable_mutation_observer: bool = False,
    start_ms: int = 1796700000000,
) -> dict[str, Any]:
    return run_bridge_harness(
        {
            "pageUrl": page_url,
            "html": html,
            "actions": actions or [],
            "startMs": start_ms,
            "enablePracticeActivityHandler": enable_activity,
            "enableAutoCaptureHandler": enable_auto_capture,
            "enableMediaHandler": enable_media,
            "enableMutationObserver": enable_mutation_observer,
        },
        timeout=20.0,
    )


def _all_events(out: dict[str, Any]) -> list[dict[str, Any]]:
    events: list[dict[str, Any]] = []
    for rec in out.get("practiceActivityMessages") or []:
        msg = rec.get("message") or {}
        assert msg.get("schema_version") == 1, f"Unexpected envelope: {msg!r}"
        assert isinstance(msg.get("events"), list)
        events.extend(msg["events"])
    return events


def _events_of_kind(out: dict[str, Any], kind: str) -> list[dict[str, Any]]:
    return [ev for ev in _all_events(out) if ev.get("kind") == kind]


class TestActivityEnvelopeAndGating:
    def test_envelope_contract_and_graceful_noop_when_handler_absent(self) -> None:
        html = (
            "<html><head><title>剑16 Test 2 Passage 1</title></head><body>"
            '<div class="style_wrap__1aB2c" data-qnum="9">'
            '<input id="titleNum9" class="style_gap-filing-title__9xYz" type="text" />'
            '<button id="btnNext" class="style_next-btn__k9P1" type="button">Next Question</button>'
            "</div></body></html>"
        )
        # Handler disabled: zero IPC messages, zero activity timers, zero uncaught errors.
        disabled = _run_activity(
            html=html,
            enable_activity=False,
            actions=[
                {"type": "click", "selector": "#btnNext"},
                {"type": "setInputValue", "selector": "#titleNum9", "value": "violent", "events": ["input", "blur"]},
                {"type": "advance", "ms": 5000},
            ],
        )
        assert disabled["practiceActivityMessages"] == []
        assert disabled["uncaughtErrors"] == []
        assert disabled["activeTimers"] == 0
        assert disabled["intervalDelays"] == []

        # Handler enabled: verify full envelope contract.
        enabled = _run_activity(
            html=html,
            enable_activity=True,
            actions=[
                {"type": "click", "selector": "#titleNum9"},
                {"type": "setInputValue", "selector": "#titleNum9", "value": "violent", "events": ["input", "blur"]},
                {"type": "advance", "ms": 2000},
            ],
        )
        assert enabled["uncaughtErrors"] == []
        assert enabled["intervalDelays"] == []
        assert enabled["activeTimers"] == 0

        events = _all_events(enabled)
        assert [ev["kind"] for ev in events] == ["web_click", "web_input_commit"]
        click_ev = events[0]
        assert isinstance(click_ev["ts_ms"], int) and click_ev["ts_ms"] >= 1796700000000
        assert click_ev["route_url"] == "https://liuxue.koolearn.com/ielts/read/answer/?id=4220&source=order"
        assert click_ev["passage_key"] == "read:4220"
        assert click_ev["skill"] == "reading"
        assert click_ev["entity_id"] == "4220"
        assert click_ev["result_id"] == ""
        assert click_ev["is_trusted"] is True
        assert click_ev["target"] == {
            "tag": "input",
            "role": "",
            "id": "titleNum9",
            "q_num": 9,
            "class_prefix": "style_gap-filing-title",
            "label": "",
        }

    def test_subframe_foreign_and_auth_only_origins_never_emit_activity(self) -> None:
        node_bin = shutil.which("node")
        assert node_bin is not None
        probe = r"""
const fs = require("fs");
const vm = require("vm");
const bridgeSrc = fs.readFileSync(process.argv[1], "utf8");

function runEnv({ href, isSubframe }) {
  const activityPosts = [];
  const winListeners = new Map();
  const btn = {
    nodeType: 1, tagName: "BUTTON", id: "go", className: "style_btn__abc",
    textContent: "Start", isConnected: true, parentElement: null,
    getAttribute: () => null, closest: () => btn,
  };
  const win = {
    location: { href },
    fetch: async () => ({ url: href, status: 200, headers: { get: () => "application/json" }, clone: () => ({ text: async () => "{}" }) }),
    XMLHttpRequest: function XHR() {},
    history: { pushState() {}, replaceState() {} },
    webkit: { messageHandlers: { ieltsWorkbenchPracticeActivity: { postMessage: (m) => activityPosts.push(m) } } },
    addEventListener(type, fn) { (winListeners.get(type) || winListeners.set(type, []).get(type)).push(fn); },
    removeEventListener() {},
    dispatchEvent(evt) { for (const fn of winListeners.get(evt.type) || []) fn(evt); },
    document: { URL: href, readyState: "complete", title: "", querySelectorAll: () => [], querySelector: () => null, addEventListener() {} },
  };
  win.XMLHttpRequest.prototype.open = function() {};
  win.XMLHttpRequest.prototype.send = function() {};
  win.self = win;
  win.top = isSubframe ? {} : win;
  const ctx = vm.createContext({
    window: win, document: win.document, URL, URLSearchParams, TextEncoder, setTimeout, clearTimeout, console,
  });
  vm.runInContext(bridgeSrc, ctx);
  win.dispatchEvent({ type: "click", target: btn, isTrusted: true });
  win.dispatchEvent({ type: "pagehide" });
  return { mode: win.__ieltsWorkbenchBridge?.__mode || null, posts: activityPosts.length };
}

process.stdout.write(JSON.stringify({
  subframe: runEnv({ href: "https://liuxue.koolearn.com/ielts/read/answer/?id=4220", isSubframe: true }),
  foreign: runEnv({ href: "https://example.com/ielts/read/answer/?id=4220", isSubframe: false }),
  authOnly: runEnv({ href: "https://login.koolearn.com/sso/toLogin.do", isSubframe: false }),
  iKoolearn: runEnv({ href: "https://i.koolearn.com/account/info", isSubframe: false }),
}));
"""
        res = subprocess.run([node_bin, "-e", probe, str(BRIDGE_JS)], capture_output=True, text=True, timeout=15.0)
        assert res.returncode == 0, res.stderr
        out = json.loads(res.stdout)
        assert out["subframe"] == {"mode": None, "posts": 0}
        assert out["foreign"] == {"mode": "disabled", "posts": 0}
        assert out["authOnly"] == {"mode": "auth_only", "posts": 0}
        assert out["iKoolearn"] == {"mode": "auth_only", "posts": 0}


class TestActivitySecurityDenyList:
    def test_blocked_pathnames_hard_disable_all_activity_capture(self) -> None:
        blocked_urls = [
            "https://liuxue.koolearn.com/ielts/login/",
            "https://liuxue.koolearn.com/sso/toLogin.do",
            "https://liuxue.koolearn.com/signin",
            "https://liuxue.koolearn.com/auth/callback?code=999",
            "https://liuxue.koolearn.com/register",
            "https://liuxue.koolearn.com/logout",
            "https://liuxue.koolearn.com/ielts/account/profile",
            "https://liuxue.koolearn.com/ielts/user/settings",
            "https://liuxue.koolearn.com/pay/checkout",
            "https://liuxue.koolearn.com/ielts/vip/center",
            "https://liuxue.koolearn.com/ielts/order/list",
        ]
        html = (
            "<html><body>"
            '<form id="f1"><input id="q1" type="text" /><textarea id="t1"></textarea>'
            '<button id="b1" type="submit">Continue</button></form>'
            "</body></html>"
        )
        for url in blocked_urls:
            out = _run_activity(
                page_url=url,
                html=html,
                actions=[
                    {"type": "click", "selector": "#b1"},
                    {"type": "setInputValue", "selector": "#q1", "value": "TOP_SECRET_CRED", "events": ["input", "change", "blur"]},
                    {"type": "setInputValue", "selector": "#t1", "value": "Secret text long enough to snapshot easily.", "events": ["input", "blur"]},
                    {"type": "submitForm", "selector": "#f1"},
                    {
                        "type": "fetch",
                        "method": "POST",
                        "url": "/chuguoapi/ielts/study/submitSingleUserAnswer",
                        "requestBody": {"childQuestionCode": "q1", "userAnswer": ["A"]},
                        "responseBody": {"status": 0},
                    },
                    {"type": "pagehide"},
                ],
            )
            assert _all_events(out) == [], f"Blocked URL {url} leaked events: {_all_events(out)}"

    def test_dxlogin_overlay_hard_disables_all_capture_until_unmounted(self) -> None:
        html = (
            "<html><body>"
            '<input id="titleNum1" type="text" />'
            '<button id="nextBtn" class="style_btn__x1">Next</button>'
            "</body></html>"
        )
        out = _run_activity(
            page_url="https://liuxue.koolearn.com/ielts/read/answer/?id=4220&source=order",
            html=html,
            enable_mutation_observer=True,
            actions=[
                {"type": "mountDxLogin"},
                {"type": "click", "selector": "#nextBtn"},
                {"type": "setInputValue", "selector": "#titleNum1", "value": "NEVER_RECORD_DURING_LOGIN", "events": ["input", "change", "blur"]},
                {"type": "advance", "ms": 2000},
                {"type": "checkpoint", "name": "while_dxlogin_open"},
                {"type": "unmountDxLogin"},
                {"type": "click", "selector": "#nextBtn"},
                {"type": "setInputValue", "selector": "#titleNum1", "value": "polar", "events": ["input", "blur"]},
                {"type": "advance", "ms": 2000},
            ],
        )
        assert out["checkpoints"]["while_dxlogin_open"]["practiceActivityEventCount"] == 0
        raw_dump = json.dumps(out["practiceActivityMessages"], ensure_ascii=False)
        assert "NEVER_RECORD_DURING_LOGIN" not in raw_dump
        events = _all_events(out)
        assert [ev["kind"] for ev in events] == ["web_click", "web_input_commit"]
        assert events[1]["payload"]["value"] == "polar"

    def test_dxlogin_overlay_cache_eliminates_per_event_qsa_scans_and_handles_css_hide_and_ttl(self) -> None:
        node_bin = shutil.which("node")
        assert node_bin is not None
        probe = r"""
const fs = require("fs");
const vm = require("vm");
const bridgeSrc = fs.readFileSync(process.argv[1], "utf8");

function runScenario({ withMutationObserver }) {
  const href = "https://liuxue.koolearn.com/ielts/write/answer/?id=7001&taskType=2";
  let nowMs = 1796700000000;
  class FakeDate extends Date {
    constructor(...args) { super(...(args.length === 0 ? [nowMs] : args)); }
    static now() { return nowMs; }
  }
  const winListeners = new Map();
  const docListeners = new Map();
  const activityPosts = [];
  const dxloginQsaCalls = [];
  let mountedDxNodes = [];
  const observerInstances = [];

  const bodyEl = {
    nodeType: 1, tagName: "BODY", isConnected: true, children: [], parentElement: null,
    getAttribute: () => null,
  };
  const textareaEl = {
    nodeType: 1, tagName: "TEXTAREA", id: "essayEditor", className: "style_editor__a1",
    value: "Initial essay sentence for writing practice.", isConnected: true, parentElement: bodyEl,
    getAttribute: (k) => (k === "id" ? "essayEditor" : k === "class" ? "style_editor__a1" : null),
  };
  const inputEl = {
    nodeType: 1, tagName: "INPUT", type: "text", id: "titleNum1", className: "style_input__a1",
    value: "glacier", isConnected: true, parentElement: bodyEl,
    getAttribute: (k) => (k === "type" ? "text" : k === "id" ? "titleNum1" : k === "class" ? "style_input__a1" : null),
  };
  const btnEl = {
    nodeType: 1, tagName: "BUTTON", id: "nextBtn", className: "style_btn__a1",
    textContent: "Next", isConnected: true, parentElement: bodyEl,
    getAttribute: (k) => (k === "id" ? "nextBtn" : k === "class" ? "style_btn__a1" : null),
  };

  const doc = {
    URL: href, readyState: "complete", title: "IELTS Writing Task 2",
    body: bodyEl, documentElement: { nodeType: 1, tagName: "HTML", isConnected: true },
    querySelectorAll(sel) {
      if (String(sel || "").includes("dxlogin")) {
        dxloginQsaCalls.push(sel);
        return mountedDxNodes.slice();
      }
      return [];
    },
    querySelector: () => null,
    addEventListener(type, fn) { (docListeners.get(type) || docListeners.set(type, []).get(type)).push(fn); },
    removeEventListener() {},
  };

  class MockMutationObserver {
    constructor(cb) { this.cb = cb; this.targets = []; observerInstances.push(this); }
    observe(target, opts) { this.targets.push({ target, opts }); }
    disconnect() { this.targets = []; }
  }

  const win = {
    location: { href },
    fetch: async () => ({ url: href, status: 200, headers: { get: () => "application/json" }, clone: () => ({ text: async () => "{}" }) }),
    XMLHttpRequest: function XHR() {},
    history: { pushState() {}, replaceState() {} },
    webkit: { messageHandlers: { ieltsWorkbenchPracticeActivity: { postMessage: (m) => activityPosts.push(m) } } },
    addEventListener(type, fn) { (winListeners.get(type) || winListeners.set(type, []).get(type)).push(fn); },
    removeEventListener() {},
    dispatchEvent(evt) { for (const fn of winListeners.get(evt.type) || []) fn(evt); },
    getComputedStyle(el) { return { display: el?.style?.display || "block", visibility: el?.style?.visibility || "visible", opacity: "1" }; },
    document: doc,
  };
  win.XMLHttpRequest.prototype.open = function() {};
  win.XMLHttpRequest.prototype.send = function() {};
  win.self = win; win.top = win;

  const ctxObj = {
    window: win, document: doc, Date: FakeDate, URL, URLSearchParams, TextEncoder,
    setTimeout: () => 1, clearTimeout: () => {}, console,
  };
  if (withMutationObserver) {
    ctxObj.MutationObserver = MockMutationObserver;
    win.MutationObserver = MockMutationObserver;
  }
  const ctx = vm.createContext(ctxObj);
  vm.runInContext(bridgeSrc, ctx);

  const countEvents = () => {
    win.__ieltsWorkbenchBridge?.flushPracticeActivity?.();
    return activityPosts.reduce((acc, m) => {
      const decoded = typeof m === "string" ? JSON.parse(m) : m;
      return acc + (decoded?.events?.length || 0);
    }, 0);
  };

  const installScans = dxloginQsaCalls.length;
  dxloginQsaCalls.length = 0;

  // 10 repeated keystrokes across textarea + input (200ms total, within 500ms TTL -> 0 QSA scans)
  // followed by 5 clicks spaced 200ms apart (1200ms total -> at most 2 bounded TTL refreshes).
  for (let i = 0; i < 10; i += 1) {
    nowMs += 20;
    textareaEl.value = `Essay text iteration ${i} with enough words.`;
    win.dispatchEvent({ type: "input", target: textareaEl, isTrusted: true, isComposing: false });
    inputEl.value = `word_${i}`;
    win.dispatchEvent({ type: "input", target: inputEl, isTrusted: true, isComposing: false });
  }
  win.dispatchEvent({ type: "change", target: inputEl, isTrusted: true });
  win.dispatchEvent({ type: "blur", target: textareaEl, isTrusted: true });
  const burstHotpathScans = dxloginQsaCalls.length;
  for (let i = 0; i < 5; i += 1) {
    nowMs += 200;
    win.dispatchEvent({ type: "click", target: btnEl, isTrusted: true, composedPath: () => [btnEl] });
  }
  const hotpathScans = dxloginQsaCalls.length;
  const eventsBeforeOverlay = countEvents();

  // Mount .dxlogin-root as direct body child
  const dxNode = {
    nodeType: 1, tagName: "DIV", isConnected: true, className: "dxlogin-root", id: "",
    parentElement: bodyEl, style: { display: "block" }, hidden: false,
    getAttribute: (k) => (k === "class" ? "dxlogin-root" : null),
  };
  mountedDxNodes = [dxNode];
  if (withMutationObserver) {
    for (const obs of observerInstances) {
      if (obs.targets.some((t) => t.target === bodyEl)) {
        obs.cb([{ type: "childList", target: bodyEl, addedNodes: [dxNode], removedNodes: [] }]);
      }
    }
  } else {
    nowMs += 600;
  }

  dxloginQsaCalls.length = 0;
  nowMs += 200;
  win.dispatchEvent({ type: "click", target: btnEl, isTrusted: true, composedPath: () => [btnEl] });
  win.dispatchEvent({ type: "click", target: btnEl, isTrusted: true, composedPath: () => [btnEl] });
  const scansWhileOverlayMounted = dxloginQsaCalls.length;
  const eventsDuringOverlay = countEvents() - eventsBeforeOverlay;

  // Hide .dxlogin-root via CSS only (no DOM mutation) -> must unblock immediately with 0 QSA scans.
  dxNode.style.display = "none";
  dxloginQsaCalls.length = 0;
  nowMs += 200;
  win.dispatchEvent({ type: "click", target: btnEl, isTrusted: true, composedPath: () => [btnEl] });
  const scansOnCssHide = dxloginQsaCalls.length;
  const eventsAfterCssHide = countEvents() - eventsBeforeOverlay - eventsDuringOverlay;

  // Unmount .dxlogin-root
  dxNode.isConnected = false;
  mountedDxNodes = [];
  if (withMutationObserver) {
    for (const obs of observerInstances) {
      if (obs.targets.some((t) => t.target === bodyEl)) {
        obs.cb([{ type: "childList", target: bodyEl, addedNodes: [], removedNodes: [dxNode] }]);
      }
    }
  } else {
    nowMs += 600;
  }
  dxloginQsaCalls.length = 0;
  nowMs += 200;
  win.dispatchEvent({ type: "click", target: btnEl, isTrusted: true, composedPath: () => [btnEl] });
  const firstPostUnmountScans = dxloginQsaCalls.length;
  dxloginQsaCalls.length = 0;
  nowMs += 200;
  win.dispatchEvent({ type: "input", target: textareaEl, isTrusted: true, isComposing: false });
  win.dispatchEvent({ type: "click", target: btnEl, isTrusted: true, composedPath: () => [btnEl] });
  const steadyPostUnmountScans = dxloginQsaCalls.length;
  const eventsBeforeNested = countEvents();

  // Nested .dxlogin mount inside #__next (no direct document.body childList mutation):
  // bounded 500ms TTL must expire and refresh even when bodyPortalSubscribers is active.
  const nextRoot = {
    nodeType: 1, tagName: "DIV", isConnected: true, id: "__next", className: "",
    parentElement: bodyEl, getAttribute: (k) => (k === "id" ? "__next" : null),
  };
  const nestedDxNode = {
    nodeType: 1, tagName: "DIV", isConnected: true, className: "dxlogin-root", id: "",
    parentElement: nextRoot, style: { display: "block" }, hidden: false,
    getAttribute: (k) => (k === "class" ? nestedDxNode.className : null),
  };
  mountedDxNodes = [nestedDxNode];
  nowMs += 600;
  win.dispatchEvent({ type: "click", target: btnEl, isTrusted: true, composedPath: () => [btnEl] });
  win.dispatchEvent({ type: "input", target: inputEl, isTrusted: true, isComposing: false });
  const eventsDuringNestedOverlay = countEvents() - eventsBeforeNested;

  // Unmount nested overlay and verify capture resumes after TTL.
  nestedDxNode.isConnected = false;
  mountedDxNodes = [];
  nowMs += 600;
  win.dispatchEvent({ type: "click", target: btnEl, isTrusted: true, composedPath: () => [btnEl] });
  const eventsAfterNestedUnmount = countEvents() - eventsBeforeNested - eventsDuringNestedOverlay;

  // Class attribute toggle on an existing element (no body childList mutation):
  // adding dxlogin class must block after TTL, and removing it must unblock immediately.
  const toggleModal = {
    nodeType: 1, tagName: "DIV", isConnected: true, className: "modal-shell", id: "appModal",
    parentElement: nextRoot, style: { display: "block" }, hidden: false,
    getAttribute: (k) => (k === "class" ? toggleModal.className : k === "id" ? "appModal" : null),
  };
  const eventsBeforeClassToggle = countEvents();
  toggleModal.className = "modal-shell dxlogin-modal";
  mountedDxNodes = [toggleModal];
  nowMs += 600;
  win.dispatchEvent({ type: "click", target: btnEl, isTrusted: true, composedPath: () => [btnEl] });
  const eventsDuringClassToggle = countEvents() - eventsBeforeClassToggle;

  toggleModal.className = "modal-shell";
  mountedDxNodes = [];
  nowMs += 200;
  win.dispatchEvent({ type: "click", target: btnEl, isTrusted: true, composedPath: () => [btnEl] });
  const eventsAfterClassUntoggle = countEvents() - eventsBeforeClassToggle - eventsDuringClassToggle;

  const stats = win.__ieltsWorkbenchDomObserver?.getStats?.() || null;
  return {
    installScans,
    burstHotpathScans,
    hotpathScans,
    eventsBeforeOverlay,
    scansWhileOverlayMounted,
    eventsDuringOverlay,
    scansOnCssHide,
    eventsAfterCssHide,
    firstPostUnmountScans,
    steadyPostUnmountScans,
    eventsDuringNestedOverlay,
    eventsAfterNestedUnmount,
    eventsDuringClassToggle,
    eventsAfterClassUntoggle,
    stats,
  };
}

process.stdout.write(JSON.stringify({
  withObserver: runScenario({ withMutationObserver: true }),
  withoutObserver: runScenario({ withMutationObserver: false }),
}));
"""
        res = subprocess.run([node_bin, "-e", probe, str(BRIDGE_JS)], capture_output=True, text=True, timeout=15.0)
        assert res.returncode == 0, res.stderr
        out = json.loads(res.stdout)

        with_obs = out["withObserver"]
        assert with_obs["installScans"] == 1
        assert with_obs["burstHotpathScans"] == 0, f"Per-event .dxlogin QSA scan regressed within TTL: {with_obs}"
        # 10*20ms + 5*200ms = 1200ms spans at most 2 bounded TTL refreshes (500ms each), far below 27 events.
        assert with_obs["hotpathScans"] <= 3, f"Bounded TTL scan count unexpectedly high: {with_obs}"
        assert with_obs["eventsBeforeOverlay"] >= 6
        assert with_obs["scansWhileOverlayMounted"] == 1
        assert with_obs["eventsDuringOverlay"] == 0
        assert with_obs["scansOnCssHide"] == 0
        assert with_obs["eventsAfterCssHide"] == 1
        assert with_obs["firstPostUnmountScans"] == 1
        assert with_obs["steadyPostUnmountScans"] == 0
        assert with_obs["eventsDuringNestedOverlay"] == 0, f"Nested #__next .dxlogin overlay failed to block: {with_obs}"
        assert with_obs["eventsAfterNestedUnmount"] == 1
        assert with_obs["eventsDuringClassToggle"] == 0, f"Class-toggled .dxlogin overlay failed to block: {with_obs}"
        assert with_obs["eventsAfterClassUntoggle"] == 1, f"Untoggled .dxlogin class stayed stuck blocking: {with_obs}"
        assert with_obs["stats"]["bodySubtreeSubscribers"] == 0
        assert with_obs["stats"]["bodyPortalSubscribers"] == 1

        without_obs = out["withoutObserver"]
        assert without_obs["installScans"] == 1
        assert without_obs["burstHotpathScans"] == 0
        # Without MutationObserver, 10*20ms + 5*200ms = 1200ms spans at most 2 TTL refreshes (500ms each), far below 27 events.
        assert without_obs["hotpathScans"] <= 3
        assert without_obs["scansWhileOverlayMounted"] == 1
        assert without_obs["eventsDuringOverlay"] == 0
        assert without_obs["scansOnCssHide"] == 0
        assert without_obs["eventsAfterCssHide"] == 1
        assert without_obs["steadyPostUnmountScans"] == 0
        assert without_obs["eventsDuringNestedOverlay"] == 0
        assert without_obs["eventsAfterNestedUnmount"] == 1
        assert without_obs["eventsDuringClassToggle"] == 0
        assert without_obs["eventsAfterClassUntoggle"] == 1

    def test_sensitive_ancestors_types_attributes_and_getter_trap_never_read_secrets(self) -> None:
        html = (
            "<html><body>"
            '<div class="dxlogin-root"><input id="dx_in" type="text" /><button id="dx_btn">登录</button></div>'
            '<div class="geetest_widget"><button id="gt_btn">Slide</button></div>'
            '<div id="xdf-slide-box"><button id="slide_btn">Verify</button></div>'
            '<div class="uverify-panel"><input id="uv_in" type="text" /></div>'
            '<div class="style_login-modal__a1"><input id="lm_in" type="text" /></div>'
            '<div class="style_auth-box__a1"><input id="ab_in" type="text" /></div>'
            '<div class="style_captcha-row__a1"><input id="cp_in" type="text" /></div>'
            '<div class="style_pay-sheet__a1"><button id="pay_btn">Pay 99</button></div>'
            '<div class="style_vip-banner__a1"><button id="vip_btn">Buy VIP</button></div>'
            '<form id="loginForm">'
            '  <input id="f_pwd" type="password" />'
            '  <input id="f_tel" type="tel" />'
            '  <input id="f_email" type="email" />'
            '  <input id="f_hidden" type="hidden" />'
            '  <input id="f_sms" type="text" name="smsCode" />'
            '  <input id="f_otp" type="text" autocomplete="one-time-code" />'
            '  <input id="f_cn_code" type="text" placeholder="请输入验证码" />'
            '  <input id="f_cn_phone" type="text" aria-label="手机号" />'
            '  <input id="f_card" type="text" name="cardNumber" />'
            '  <input id="f_cvv" type="text" placeholder="CVV" />'
            '  <input id="f_token" type="text" id="auth_token_field" />'
            "</form>"
            '<input id="titleNum3" type="text" />'
            "</body></html>"
        )
        # Note: dxlogin-root is in HTML above so let's test ancestor/field deny-list WITHOUT a visible dxlogin-root blocking the whole page.
        html_no_global_dx = html.replace('<div class="dxlogin-root"><input id="dx_in" type="text" /><button id="dx_btn">登录</button></div>', "")
        sensitive_inputs = [
            "#uv_in", "#lm_in", "#ab_in", "#cp_in",
            "#f_pwd", "#f_tel", "#f_email", "#f_hidden",
            "#f_sms", "#f_otp", "#f_cn_code", "#f_cn_phone", "#f_card", "#f_cvv",
        ]
        sensitive_clicks = ["#gt_btn", "#slide_btn", "#pay_btn", "#vip_btn", "#f_pwd"]
        actions: list[dict[str, Any]] = []
        for sel in sensitive_clicks:
            actions.append({"type": "click", "selector": sel})
        for idx, sel in enumerate(sensitive_inputs):
            actions.append({
                "type": "setInputValue",
                "selector": sel,
                "value": f"SUPER_SECRET_{idx}",
                "events": ["input", "change", "blur"],
            })
        actions.append({"type": "submitForm", "selector": "#loginForm"})
        actions.append({"type": "setInputValue", "selector": "#titleNum3", "value": "glacier", "events": ["input", "blur"]})
        actions.append({"type": "advance", "ms": 2000})

        out = _run_activity(html=html_no_global_dx, actions=actions)
        raw_dump = json.dumps(out["practiceActivityMessages"], ensure_ascii=False)
        assert "SUPER_SECRET_" not in raw_dump
        assert "Pay 99" not in raw_dump
        assert "Buy VIP" not in raw_dump
        events = _all_events(out)
        assert len(events) == 1
        assert events[0]["kind"] == "web_input_commit"
        assert events[0]["payload"]["value"] == "glacier"

        # Explicitly verify .value / .textContent getters are NEVER even accessed on sensitive inputs.
        node_bin = shutil.which("node")
        assert node_bin is not None
        getter_probe = r"""
const fs = require("fs");
const vm = require("vm");
const bridgeSrc = fs.readFileSync(process.argv[1], "utf8");
let valueReads = 0;
let textReads = 0;
const posts = [];
const winListeners = new Map();
const pwdInput = {
  nodeType: 1, tagName: "INPUT", type: "password", id: "my_pwd", className: "field",
  isConnected: true, parentElement: null,
  getAttribute: (k) => (k === "type" ? "password" : k === "id" ? "my_pwd" : null),
  get value() { valueReads += 1; return "hunter2"; },
  get textContent() { textReads += 1; return "hunter2"; },
};
const href = "https://liuxue.koolearn.com/ielts/read/answer/?id=4220";
const win = {
  location: { href },
  fetch: async () => ({ url: href, status: 200, headers: { get: () => "application/json" }, clone: () => ({ text: async () => "{}" }) }),
  XMLHttpRequest: function() {},
  history: { pushState() {}, replaceState() {} },
  webkit: { messageHandlers: { ieltsWorkbenchPracticeActivity: { postMessage: (m) => posts.push(m) } } },
  addEventListener(type, fn) { (winListeners.get(type) || winListeners.set(type, []).get(type)).push(fn); },
  removeEventListener() {},
  dispatchEvent(evt) { for (const fn of winListeners.get(evt.type) || []) fn(evt); },
  document: { URL: href, readyState: "complete", title: "", querySelectorAll: () => [], querySelector: () => null, addEventListener() {} },
};
win.XMLHttpRequest.prototype.open = function() {};
win.XMLHttpRequest.prototype.send = function() {};
win.self = win; win.top = win;
const ctx = vm.createContext({
  window: win, document: win.document, URL, URLSearchParams, TextEncoder, setTimeout, clearTimeout, console,
});
vm.runInContext(bridgeSrc, ctx);
for (const type of ["click", "input", "change", "blur"]) {
  win.dispatchEvent({ type, target: pwdInput, isTrusted: true, composedPath: () => [pwdInput] });
}
win.dispatchEvent({ type: "pagehide" });
process.stdout.write(JSON.stringify({ valueReads, textReads, posts: posts.length }));
"""
        res = subprocess.run([node_bin, "-e", getter_probe, str(BRIDGE_JS)], capture_output=True, text=True, timeout=15.0)
        assert res.returncode == 0, res.stderr
        assert json.loads(res.stdout) == {"valueReads": 0, "textReads": 0, "posts": 0}


class TestWebClickAndOptionCollectors:
    def test_click_resolves_interactive_ancestor_coalesces_150ms_and_drops_untrusted(self) -> None:
        long_label = "Submit " + ("A" * 160)
        html = (
            "<html><body>"
            '<div id="emptyBg"><p id="plainPara">Background text</p></div>'
            f'<button id="submitBtn" class="style_submit-btn__a9B8c primary__xyz"><span>{long_label}</span></button>'
            '<a id="navTab" class="style_tab-item__3kL9" href="/ielts/read/answer/?id=4221&token=SECRET_TOK">Passage 2</a>'
            "</body></html>"
        )
        out = _run_activity(
            html=html,
            actions=[
                # Untrusted synthetic click (e.g. Purifier) -> ignored
                {"type": "click", "selector": "#submitBtn span", "isTrusted": False},
                # Non-interactive empty background click -> ignored
                {"type": "click", "selector": "#plainPara", "isTrusted": True},
                # Real click on nested <span> resolves to <button>
                {"type": "click", "selector": "#submitBtn span", "isTrusted": True},
                # Duplicate click within 150ms -> coalesced
                {"type": "advance", "ms": 80},
                {"type": "click", "selector": "#submitBtn span", "isTrusted": True},
                # Click after 150ms -> emitted
                {"type": "advance", "ms": 120},
                {"type": "click", "selector": "#submitBtn span", "isTrusted": True},
                # Link click strips sensitive token query param from href
                {"type": "click", "selector": "#navTab", "isTrusted": True},
                {"type": "advance", "ms": 2000},
            ],
        )
        clicks = _events_of_kind(out, "web_click")
        assert len(clicks) == 3
        assert clicks[0]["target"]["tag"] == "button"
        assert clicks[0]["target"]["id"] == "submitBtn"
        assert clicks[0]["target"]["class_prefix"] == "style_submit-btn primary"
        assert len(clicks[0]["target"]["label"]) == 120
        assert clicks[2]["target"]["tag"] == "a"
        assert clicks[2]["payload"]["href"] == "https://liuxue.koolearn.com/ielts/read/answer/?id=4221"
        assert "SECRET_TOK" not in json.dumps(clicks)

    def test_option_select_native_radio_checkbox_and_custom_koolearn_options(self) -> None:
        html = (
            "<html><body>"
            '<div class="style_single-wrap__x1" data-qnum="1">'
            '  <label class="style_single-radio__x1"><input id="r1a" type="radio" name="q1" value="A" /> A</label>'
            '  <input id="c2b" type="checkbox" name="q2" value="B" />'
            "</div>"
            '<div id="customSingle" class="style_single-option__9aZ" data-qnum="3" data-option="FALSE">B. FALSE</div>'
            '<div id="customMulti" class="style_checkbox-item__8kP style_checked__1a" data-qnum="4" data-option="D">D. Urban heat</div>'
            "</body></html>"
        )
        out = _run_activity(
            html=html,
            actions=[
                # Native radio inside label: click label should NOT double-emit web_option_select; change emits once.
                {"type": "click", "selector": ".style_single-radio__x1"},
                {"type": "setInputValue", "selector": "#r1a", "checked": True, "events": ["change"]},
                {"type": "setInputValue", "selector": "#c2b", "checked": True, "events": ["change"]},
                {"type": "setInputValue", "selector": "#c2b", "checked": False, "events": ["change"]},
                # Custom React option divs emit web_click + web_option_select
                {"type": "click", "selector": "#customSingle"},
                {"type": "click", "selector": "#customMulti"},
                {"type": "advance", "ms": 2000},
            ],
        )
        opts = _events_of_kind(out, "web_option_select")
        assert len(opts) == 5
        assert [(o["payload"]["field_key"], o["payload"]["value"], o["payload"]["checked"], o["payload"]["trigger"]) for o in opts] == [
            ("q1", "A", True, "change"),
            ("q2", "B", True, "change"),
            ("q2", "B", False, "change"),
            ("customSingle", "FALSE", True, "click"),
            ("customMulti", "D", False, "click"),
        ]
        assert opts[3]["target"]["q_num"] == 3
        assert opts[4]["target"]["q_num"] == 4


class TestWebInputCommitAndDraftSnapshots:
    def test_short_input_debounce_change_blur_ime_guard_and_cap(self) -> None:
        html = (
            "<html><body>"
            '<input id="titleNum8" class="style_gap-filing-title__abc" type="text" />'
            '<input id="titleNum9" class="style_gap-filing-title__abc" type="text" />'
            '<select id="q14"><option value="i">i</option><option value="iv">iv</option></select>'
            "</body></html>"
        )
        long_text = "x" * 700
        out = _run_activity(
            html=html,
            actions=[
                # Untouched empty blur -> ignored
                {"type": "setInputValue", "selector": "#titleNum8", "value": "", "events": ["blur"]},
                # Type -> 1500ms debounce commits
                {"type": "setInputValue", "selector": "#titleNum8", "value": "violent", "events": ["input"]},
                {"type": "advance", "ms": 1000},
                {"type": "checkpoint", "name": "before_debounce"},
                {"type": "advance", "ms": 600},
                {"type": "checkpoint", "name": "after_debounce"},
                # Unchanged blur -> skipped
                {"type": "setInputValue", "selector": "#titleNum8", "value": "violent", "events": ["blur"]},
                # Edit + blur -> commits with prev_value immediately (no second event after 2s)
                {"type": "setInputValue", "selector": "#titleNum8", "value": "tools", "events": ["input", "blur"]},
                {"type": "advance", "ms": 2000},
                # IME composition: must NOT commit while composing, commits on compositionend
                {"type": "setInputValue", "selector": "#titleNum9", "value": "zh", "events": ["compositionstart", "input"], "isComposing": True},
                {"type": "advance", "ms": 2000},
                {"type": "checkpoint", "name": "during_ime"},
                {"type": "setInputValue", "selector": "#titleNum9", "value": long_text, "events": ["compositionend"]},
                # Select change
                {"type": "setInputValue", "selector": "#q14", "value": "iv", "events": ["change"]},
                {"type": "advance", "ms": 2000},
            ],
        )
        assert out["checkpoints"]["before_debounce"]["practiceActivityEventCount"] == 0
        # At 1600ms, debounce ran at 1500ms and scheduled activityFlush at +1500ms (3000ms), so flush isn't forced yet unless 1500ms passes
        commits = _events_of_kind(out, "web_input_commit")
        assert len(commits) == 4
        assert commits[0]["payload"] == {"field_key": "titleNum8", "value": "violent", "prev_value": "", "trigger": "debounce"}
        assert commits[1]["payload"] == {"field_key": "titleNum8", "value": "tools", "prev_value": "violent", "trigger": "blur"}
        assert commits[2]["payload"]["field_key"] == "titleNum9"
        assert commits[2]["payload"]["trigger"] == "compositionend"
        assert len(commits[2]["payload"]["value"]) == 500
        assert commits[3]["payload"] == {"field_key": "q14", "value": "iv", "prev_value": "", "trigger": "change"}

    def test_writing_draft_snapshots_thresholds_dedup_contenteditable_and_caps(self) -> None:
        html = (
            "<html><head><title>剑18 Test 2 Writing Task 2</title></head><body>"
            '<textarea id="essayArea" class="style_editor__abc"></textarea>'
            '<div id="ceBox" contenteditable="true"></div>'
            "</body></html>"
        )
        draft_short = "Short intro."
        draft_v1 = "Urban public transport reduces traffic congestion and lowers carbon emissions across cities."
        draft_minor = draft_v1 + " Yes!"
        draft_v2 = draft_minor + " Governments should invest heavily in rail and bus networks."
        out = _run_activity(
            page_url="https://liuxue.koolearn.com/ielts/write/answer/?id=12452&taskType=2",
            html=html,
            actions=[
                # <20 chars on typing pause -> suppressed until >=20 chars or blur/leave
                {"type": "setInputValue", "selector": "#essayArea", "value": draft_short, "events": ["input"]},
                {"type": "advance", "ms": 6000},
                {"type": "checkpoint", "name": "after_short_pause"},
                # >=20 char delta -> captures after 4000ms pause
                {"type": "setInputValue", "selector": "#essayArea", "value": draft_v1, "events": ["input"]},
                {"type": "advance", "ms": 6000},
                {"type": "checkpoint", "name": "after_v1_pause"},
                # Duplicate blur with identical content -> skipped by content_hash dedup
                {"type": "setInputValue", "selector": "#essayArea", "value": draft_v1, "events": ["blur"]},
                {"type": "advance", "ms": 2000},
                {"type": "checkpoint", "name": "after_dup_blur"},
                # Minor edit (+5 chars) at <30s -> skipped on 4s pause
                {"type": "setInputValue", "selector": "#essayArea", "value": draft_minor, "events": ["input"]},
                {"type": "advance", "ms": 5000},
                {"type": "checkpoint", "name": "after_minor_early_pause"},
                # After >=30s elapsed, even minor edit captures on 4s pause
                {"type": "advance", "ms": 25000},
                {"type": "setInputValue", "selector": "#essayArea", "value": draft_minor, "events": ["input"]},
                {"type": "advance", "ms": 6000},
                {"type": "checkpoint", "name": "after_minor_30s_pause"},
                # Edit in contenteditable + pagehide flushes immediately without waiting 4s
                {"type": "setInputValue", "selector": "#ceBox", "value": f"<p>{draft_v2}</p>", "events": ["input"]},
                {"type": "pagehide"},
            ],
        )
        assert out["checkpoints"]["after_short_pause"]["practiceActivityEventCount"] == 0
        assert out["checkpoints"]["after_v1_pause"]["practiceActivityEventCount"] == 1
        assert out["checkpoints"]["after_dup_blur"]["practiceActivityEventCount"] == 1
        assert out["checkpoints"]["after_minor_early_pause"]["practiceActivityEventCount"] == 1
        assert out["checkpoints"]["after_minor_30s_pause"]["practiceActivityEventCount"] == 2

        snaps = _events_of_kind(out, "web_draft_snapshot")
        assert len(snaps) == 3
        assert snaps[0]["skill"] == "writing"
        assert snaps[0]["payload"]["task_type"] == "task2"
        assert snaps[0]["payload"]["trigger"] == "pause"
        assert snaps[0]["payload"]["char_count"] == len(draft_v1)
        assert snaps[0]["payload"]["char_delta"] == len(draft_v1)
        assert snaps[0]["payload"]["word_count"] == len(draft_v1.split())
        assert len(snaps[0]["payload"]["content_hash"]) == 16
        assert snaps[1]["payload"]["trigger"] == "pause"
        assert snaps[1]["payload"]["char_delta"] == len(draft_minor) - len(draft_v1)
        assert snaps[2]["payload"]["trigger"] == "pagehide"
        assert snaps[2]["payload"]["essay_text"] == draft_v2

        # Verify 32768-char cap and 64 KB UTF-8 IPC cap on huge essay
        huge_essay = ("word " * 9000).strip()
        out_huge = _run_activity(
            page_url="https://liuxue.koolearn.com/ielts/write/answer/?id=12453&taskType=2",
            html='<html><body><textarea id="ea"></textarea></body></html>',
            actions=[
                {"type": "setInputValue", "selector": "#ea", "value": huge_essay, "events": ["input", "blur"]},
                {"type": "pagehide"},
            ],
        )
        huge_snaps = _events_of_kind(out_huge, "web_draft_snapshot")
        assert len(huge_snaps) == 1
        assert len(huge_snaps[0]["payload"]["essay_text"]) <= 32768
        assert all(m["byteLength"] <= 64 * 1024 for m in out_huge["practiceActivityMessages"])


class TestWebSubmitShadowTapAudioAndRoutes:
    def test_shadow_tap_captures_ignored_draft_and_failed_submits_without_polluting_network_cache(self) -> None:
        html = (
            "<html><head><title>剑18 Test 2 Task 2</title></head><body>"
            '<form id="practiceForm" method="post"><button type="submit">Go</button></form>'
            "</body></html>"
        )
        out = _run_activity(
            page_url="https://liuxue.koolearn.com/ielts/write/answer/?id=12452",
            html=html,
            enable_auto_capture=True,
            actions=[
                # Endpoints in IGNORED_PATH_PATTERNS: must be shadow-tapped, must NOT enter networkCache!
                {
                    "type": "fetch",
                    "method": "POST",
                    "url": "/chuguoapi/ielts/study/startExam",
                    "requestBody": {"paperId": 12452},
                    "responseBody": {"status": 0, "data": {"started": True}},
                },
                {
                    "type": "xhr",
                    "method": "POST",
                    "url": "/chuguoapi/ielts/study/continueTest",
                    "requestBody": {"paperId": 12452},
                    "responseBody": {"status": 0},
                },
                {
                    "type": "fetch",
                    "method": "POST",
                    "url": "/chuguoapi/ielts/study/submitSingleUserAnswer",
                    "requestBody": {"childQuestionCode": "c18_yd_p1_q4", "userAnswer": ["suitcases"], "useTime": 18},
                    "responseBody": {"code": 0, "data": True},
                },
                {
                    "type": "xhr",
                    "method": "POST",
                    "url": "/chuguoapi/ielts/study/insertOrUpdateNote",
                    "requestBody": {"questionId": 12452, "note": "Remember paraphrase in para C"},
                    "responseBody": {"status": 0},
                },
                # Writing draft autosave (status=0): shadow-tapped + web_draft_snapshot; auto-capture stays silent!
                {
                    "type": "fetch",
                    "method": "POST",
                    "url": "/chuguoapi/ielts/writeModelEssay/saveUserNote",
                    "requestBody": {"questionId": 12452, "content": "Draft autosave paragraph for IELTS writing.", "status": 0},
                    "responseBody": {"code": 0, "data": {"writingNoteId": 55601, "status": 0}},
                },
                {"type": "advance", "ms": 2000},
                {"type": "checkpoint", "name": "after_draft_autosave"},
                # Writing formal submit (status=1): shadow-tapped + web_draft_snapshot + auto-capture fires!
                {
                    "type": "fetch",
                    "method": "POST",
                    "url": "/chuguoapi/ielts/writeModelEssay/saveUserNote",
                    "requestBody": {
                        "questionId": 12452,
                        "content": "Final formal essay submission discussing urban public transport systems.",
                        "status": 1,
                        "useTime": 2100,
                    },
                    "responseBody": {"code": 0, "data": {"writingNoteId": 55601, "status": 1}},
                },
                {"type": "advance", "ms": 1200},
                # Native form submit
                {"type": "submitForm", "selector": "#practiceForm"},
            ],
        )
        # Auto-capture must NOT trigger on draft autosave, and MUST trigger once on status=1!
        assert out["checkpoints"]["after_draft_autosave"]["captureCount"] == 0
        assert len(out["autoCaptureCaptures"]) == 1

        # Ignored study endpoints must NEVER pollute networkCache!
        cached_urls = [u.lower() for u in out["cachedUrls"]]
        for ignored in ("startexam", "continuetest", "submitsingleuseranswer", "insertorupdatenote"):
            assert not any(ignored in u for u in cached_urls), f"{ignored} leaked into networkCache: {cached_urls}"

        submits = _events_of_kind(out, "web_submit")
        assert [s["payload"]["endpoint"] for s in submits] == [
            "startexam",
            "continuetest",
            "submitsingleuseranswer",
            "insertorupdatenote",
            "saveUserNote",
            "saveUserNote",
            "dom_form_submit",
        ]
        # Verify single answer payload
        single_ans = submits[2]["payload"]
        assert single_ans["question_code"] == "c18_yd_p1_q4"
        assert single_ans["submitted_answer"] == "suitcases"
        assert single_ans["duration_sec"] == 18
        assert single_ans["is_formal"] is False
        # Verify draft vs formal saveUserNote
        assert submits[4]["payload"]["is_formal"] is False
        assert "Draft autosave paragraph" in submits[4]["payload"]["essay_text"]
        assert submits[5]["payload"]["is_formal"] is True
        assert submits[5]["payload"]["duration_sec"] == 2100
        assert "Final formal essay submission" in submits[5]["payload"]["essay_text"]
        # Verify web_draft_snapshot emitted for BOTH status=0 and status=1
        snaps = _events_of_kind(out, "web_draft_snapshot")
        assert [s["payload"]["trigger"] for s in snaps] == ["save_user_note_draft", "save_user_note_submit"]

    def test_shared_parsed_json_across_fetch_and_xhr_consumers(self) -> None:
        node_bin = shutil.which("node")
        assert node_bin is not None
        probe = r"""
const fs = require("fs");
const vm = require("vm");
const bridgeSrc = fs.readFileSync(process.argv[1], "utf8");

async function main() {
  const activityPosts = [];
  const loginPosts = [];
  const winListeners = new Map();
  let jsonParseCount = 0;

  let nextFetchSpec = null;
  const win = {
    location: { href: "https://liuxue.koolearn.com/ielts/write/answer/?id=12452" },
    fetch: async (url) => {
      const spec = nextFetchSpec;
      const resp = {
        url: String(url),
        status: spec.status ?? 200,
        headers: {
          get: (k) => {
            const lk = String(k || "").toLowerCase();
            if (lk === "content-type") return spec.contentType ?? "application/json";
            if (lk === "content-length" && spec.contentLength != null) return String(spec.contentLength);
            return null;
          },
        },
        clone() {
          spec.cloneCount += 1;
          if (spec.cloneError) throw new Error(spec.cloneError);
          return {
            text() {
              spec.textCount += 1;
              if (spec.textError) return Promise.reject(new Error(spec.textError));
              return Promise.resolve(spec.bodyText);
            },
          };
        },
      };
      return resp;
    },
    XMLHttpRequest: function MockXHR() {
      this._listeners = {};
      this.responseType = "";
      this.status = 200;
      this.responseURL = "";
      this._respText = "";
      this._respTextReads = 0;
      this.response = null;
      Object.defineProperty(this, "responseText", {
        configurable: true,
        enumerable: true,
        get() {
          this._respTextReads += 1;
          return this._respText;
        },
        set(v) {
          this._respText = v;
        },
      });
    },
    history: { pushState() {}, replaceState() {} },
    webkit: {
      messageHandlers: {
        ieltsWorkbenchPracticeActivity: { postMessage: (m) => activityPosts.push(m) },
        ieltsWorkbenchLoginState: { postMessage: (m) => loginPosts.push(m) },
      },
    },
    addEventListener(type, fn) { (winListeners.get(type) || winListeners.set(type, []).get(type)).push(fn); },
    removeEventListener() {},
    document: {
      URL: "https://liuxue.koolearn.com/ielts/write/answer/?id=12452",
      readyState: "complete",
      title: "Bridge Parse Dedup Test",
      querySelectorAll: () => [],
      querySelector: () => null,
      addEventListener() {},
    },
  };
  win.XMLHttpRequest.prototype.open = function(method, url) { this.responseURL = url; };
  win.XMLHttpRequest.prototype.send = function() {};
  win.XMLHttpRequest.prototype.addEventListener = function(type, fn) {
    (this._listeners[type] ||= []).push(fn);
  };
  win.XMLHttpRequest.prototype.getResponseHeader = (k) =>
    String(k || "").toLowerCase() === "content-type" ? "application/json" : null;
  win.self = win;
  win.top = win;

  const ctx = vm.createContext({
    window: win,
    document: win.document,
    URL,
    URLSearchParams,
    TextEncoder,
    setTimeout,
    clearTimeout,
    console,
    __onJsonParse: () => { jsonParseCount += 1; },
  });
  vm.runInContext(`
    const __origParse = JSON.parse;
    JSON.parse = function(...args) {
      __onJsonParse();
      return __origParse.apply(this, args);
    };
  `, ctx);
  vm.runInContext(bridgeSrc, ctx);

  const flushMicrotasks = async () => {
    for (let i = 0; i < 6; i += 1) await new Promise((r) => setImmediate(r));
  };

  async function runFetchCase(method, url, bodyText, extra = {}) {
    const startParse = jsonParseCount;
    const spec = { bodyText, cloneCount: 0, textCount: 0, ...extra };
    nextFetchSpec = spec;
    await win.fetch(url, { method });
    await flushMicrotasks();
    return {
      cloneCount: spec.cloneCount,
      textCount: spec.textCount,
      parseCount: jsonParseCount - startParse,
    };
  }

  function runXhrCase(method, url, bodyText, extra = {}) {
    const startParse = jsonParseCount;
    const xhr = new win.XMLHttpRequest();
    xhr.open(method, url);
    xhr.send();
    xhr.status = extra.status ?? 200;
    xhr.responseType = extra.responseType ?? "";
    if (extra.responseObj !== undefined) xhr.response = extra.responseObj;
    else xhr.responseText = bodyText;
    for (const fn of xhr._listeners.load || []) fn.call(xhr);
    return {
      responseTextReads: xhr._respTextReads,
      parseCount: jsonParseCount - startParse,
      xhr,
    };
  }

  const overlapping = [
    {
      name: "saveUserNote",
      method: "POST",
      url: "https://liuxue.koolearn.com/chuguoapi/ielts/writeModelEssay/saveUserNote",
      body: JSON.stringify({ code: 0, data: { writingNoteId: 55601, status: 1 } }),
    },
    {
      name: "getTestResultInfoByResultId",
      method: "GET",
      url: "https://liuxue.koolearn.com/chuguoapi/ielts/study/getTestResultInfoByResultId?resultId=778899",
      body: JSON.stringify({ code: 0, data: { resultId: "778899", score: 7.5 } }),
    },
    {
      name: "getMockReport",
      method: "GET",
      url: "https://liuxue.koolearn.com/chuguoapi/ielts/mock/getMockReport?resultId=889900",
      body: JSON.stringify({ code: 0, data: { resultId: "889900", band: 8.0 } }),
    },
  ];

  const fetchMetrics = {};
  const xhrMetrics = {};
  for (const ep of overlapping) {
    fetchMetrics[ep.name] = await runFetchCase(ep.method, ep.url, ep.body);
    xhrMetrics[ep.name] = (() => {
      const r = runXhrCase(ep.method, ep.url, ep.body);
      return { responseTextReads: r.responseTextReads, parseCount: r.parseCount };
    })();
  }

  // Ignored chuguo_api submit endpoint: shadow-tap + auth sniff share one clone/parse and stay out of networkCache
  const ignoredFetch = await runFetchCase(
    "POST",
    "https://liuxue.koolearn.com/chuguoapi/ielts/study/startExam",
    JSON.stringify({ status: 7206, message: "not login" })
  );
  const ignoredXhr = (() => {
    const r = runXhrCase(
      "POST",
      "https://liuxue.koolearn.com/chuguoapi/ielts/study/startExam",
      JSON.stringify({ status: 0, data: { started: true } })
    );
    return { responseTextReads: r.responseTextReads, parseCount: r.parseCount };
  })();

  // Unmatched endpoint: lazy reader performs zero clones and zero parses
  const unmatchedFetch = await runFetchCase(
    "GET",
    "https://liuxue.koolearn.com/static/chunk.json",
    JSON.stringify({ ok: true })
  );

  // XHR responseType === "json": zero JSON.parse calls, deep-cloned into networkCache
  const rawXhrObj = { code: 0, data: { resultId: "334455", nested: { score: 7.0 } } };
  const xhrJsonRes = runXhrCase(
    "GET",
    "https://liuxue.koolearn.com/chuguoapi/ielts/study/getTestResultInfoByResultId?resultId=334455",
    "",
    { responseType: "json", responseObj: rawXhrObj }
  );
  rawXhrObj.data.nested.score = 1.0;

  // Malformed JSON on overlapping fetch and XHR: parses once and records net_parse_json
  const badJsonFetch = await runFetchCase(
    "POST",
    "https://liuxue.koolearn.com/chuguoapi/ielts/writeModelEssay/saveUserNote",
    "{malformed"
  );
  const badJsonXhr = (() => {
    const r = runXhrCase(
      "GET",
      "https://liuxue.koolearn.com/chuguoapi/ielts/mock/getMockReport?resultId=991122",
      "{malformed"
    );
    return { responseTextReads: r.responseTextReads, parseCount: r.parseCount };
  })();

  // Fetch clone() throw and text() rejection: shadow-tap still emits, onRelevant/onSniffAuth record errors
  const cloneThrowFetch = await runFetchCase(
    "POST",
    "https://liuxue.koolearn.com/chuguoapi/ielts/writeModelEssay/saveUserNote",
    "{}",
    { cloneError: "clone_boom" }
  );
  const textRejectRelevant = await runFetchCase(
    "POST",
    "https://liuxue.koolearn.com/chuguoapi/ielts/writeModelEssay/saveUserNote",
    "{}",
    { textError: "text_boom" }
  );
  const textRejectAuthSniff = await runFetchCase(
    "POST",
    "https://liuxue.koolearn.com/chuguoapi/ielts/study/startExam",
    "{}",
    { textError: "auth_text_boom" }
  );

  win.__ieltsWorkbenchBridge.flushPracticeActivity();
  const cached = win.__ieltsWorkbenchBridge.getCachedResponses();
  const jsonCachedEntry = cached.find((c) => String(c.url || "").includes("resultId=334455"));
  const captureDiag = win.__ieltsWorkbenchBridge.capture();
  const events = activityPosts.flatMap((m) => (typeof m === "string" ? JSON.parse(m) : m).events || []);

  process.stdout.write(JSON.stringify({
    fetchMetrics,
    xhrMetrics,
    ignoredFetch,
    ignoredXhr,
    unmatchedFetch,
    xhrJsonMetrics: { responseTextReads: xhrJsonRes.responseTextReads, parseCount: xhrJsonRes.parseCount },
    xhrJsonCachedScore: jsonCachedEntry?.body?.data?.nested?.score ?? null,
    badJsonFetch,
    badJsonXhr,
    cloneThrowFetch,
    textRejectRelevant,
    textRejectAuthSniff,
    cachedUrls: cached.map((c) => c.url),
    submitEndpoints: events.filter((e) => e.kind === "web_submit").map((e) => e.payload.endpoint),
    loginPosts,
    errorStages: (captureDiag.bridge_telemetry?.recent_errors || []).map((e) => e.stage),
  }));
}

main().catch((err) => {
  console.error(err);
  process.exit(1);
});
"""
        res = subprocess.run([node_bin, "-e", probe, str(BRIDGE_JS)], capture_output=True, text=True, timeout=20.0)
        assert res.returncode == 0, res.stderr
        out = json.loads(res.stdout)

        # Overlapping fetch and XHR endpoints clone/read/parse at most once per response
        for ep in ("saveUserNote", "getTestResultInfoByResultId", "getMockReport"):
            assert out["fetchMetrics"][ep] == {"cloneCount": 1, "textCount": 1, "parseCount": 1}, ep
            assert out["xhrMetrics"][ep] == {"responseTextReads": 1, "parseCount": 1}, ep

        # Ignored chuguo_api submit endpoint shares one parse across shadow-tap and auth sniff
        assert out["ignoredFetch"] == {"cloneCount": 1, "textCount": 1, "parseCount": 1}
        assert out["ignoredXhr"] == {"responseTextReads": 1, "parseCount": 1}
        assert any(p.get("logged_in") is False and p.get("reason") == "api_7206" for p in out["loginPosts"])

        # Unmatched endpoint performs zero clones and zero parses
        assert out["unmatchedFetch"] == {"cloneCount": 0, "textCount": 0, "parseCount": 0}

        # XHR responseType="json" skips JSON.parse and deep-clones cached entry
        assert out["xhrJsonMetrics"] == {"responseTextReads": 0, "parseCount": 0}
        assert out["xhrJsonCachedScore"] == 7.0

        # Malformed JSON parses once and still reports net_parse_json
        assert out["badJsonFetch"] == {"cloneCount": 1, "textCount": 1, "parseCount": 1}
        assert out["badJsonXhr"] == {"responseTextReads": 1, "parseCount": 1}

        # Fetch clone/text failures still trigger error reporting once without double cloning
        assert out["cloneThrowFetch"] == {"cloneCount": 1, "textCount": 0, "parseCount": 0}
        assert out["textRejectRelevant"] == {"cloneCount": 1, "textCount": 1, "parseCount": 0}
        assert out["textRejectAuthSniff"] == {"cloneCount": 1, "textCount": 1, "parseCount": 0}

        # Both web_submit events and networkCache entries are emitted; ignored startExam stays out of cache
        cached_urls = [u.lower() for u in out["cachedUrls"]]
        assert any("saveusernote" in u for u in cached_urls)
        assert any("gettestresultinfobyresultid" in u for u in cached_urls)
        assert any("getmockreport" in u for u in cached_urls)
        assert not any("startexam" in u for u in cached_urls)

        # Total 14 submit-matching calls (6 overlapping + 2 ignored + 1 xhr json + 2 bad json + 3 fetch errors)
        assert out["submitEndpoints"].count("saveUserNote") == 5
        assert out["submitEndpoints"].count("getTestResultInfoByResultId") == 3
        assert out["submitEndpoints"].count("getMockReport") == 3
        assert out["submitEndpoints"].count("startexam") == 3

        # Error telemetry stages match original behavior
        stages = out["errorStages"]
        assert stages.count("net_parse_json") == 2
        assert stages.count("fetch_read_body") == 2
        assert stages.count("fetch_auth_sniff") == 1

    def test_speaking_submit_oral_answer_captures_blob_failures_retries_and_network_errors(self) -> None:
        out = _run_activity(
            page_url="https://liuxue.koolearn.com/ielts/speak/answer?id=4179",
            html="<html><head><title>剑16 Test 1 Part 1</title></head><body><h1>Work or study</h1></body></html>",
            enable_auto_capture=True,
            actions=[
                # 1. blob: URL attempt
                {
                    "type": "fetch",
                    "method": "POST",
                    "url": "/chuguoapi/ielts/study/submitOralAnswer",
                    "requestBody": {"childQuestionCode": "ielts--c16_ky_t1_p1__1", "recordingUrl": "blob:https://liuxue.koolearn.com/temp-1"},
                    "responseBody": {"status": 0, "data": 998877},
                },
                # 2. biz failure status=1
                {
                    "type": "fetch",
                    "method": "POST",
                    "url": "/chuguoapi/ielts/study/submitOralAnswer",
                    "requestBody": {"childQuestionCode": "ielts--c16_ky_t1_p1__1", "recordingUrl": "https://cdn.koolearn.com/err.mp3"},
                    "responseBody": {"status": 1, "message": "failed"},
                },
                # 3. HTTP 500 error
                {
                    "type": "xhr",
                    "method": "POST",
                    "url": "/chuguoapi/ielts/study/submitOralAnswer",
                    "status": 500,
                    "contentType": "text/plain",
                    "requestBody": {"childQuestionCode": "ielts--c16_ky_t1_p1__1"},
                    "responseBody": "Internal Server Error",
                },
                # 4. Network error rejection
                {
                    "type": "fetch",
                    "method": "POST",
                    "url": "/chuguoapi/ielts/study/submitOralAnswer",
                    "requestBody": {"childQuestionCode": "ielts--c16_ky_t1_p1__1"},
                    "rejectNetwork": True,
                },
                {"type": "advance", "ms": 1000},
                {"type": "checkpoint", "name": "after_invalid_submits"},
                # 5. Valid recording submit
                {
                    "type": "fetch",
                    "method": "POST",
                    "url": "/chuguoapi/ielts/study/submitOralAnswer",
                    "requestBody": {
                        "childQuestionCode": "ielts--c16_ky_t1_p1__1",
                        "recordingUrl": "https://cdn.koolearn.com/ieltsRecord_1796700000000.mp3",
                        "recordingTimeConsuming": 26000,
                    },
                    "responseBody": {"status": 0, "data": 998877},
                },
                {"type": "advance", "ms": 1200},
            ],
        )
        # Auto-capture must STILL ignore all 4 invalid attempts and only fire on #5!
        assert out["checkpoints"]["after_invalid_submits"]["captureCount"] == 0
        assert len(out["autoCaptureCaptures"]) == 1

        submits = _events_of_kind(out, "web_submit")
        assert len(submits) == 5
        assert submits[0]["payload"]["submitted_answer"] == "blob:https://liuxue.koolearn.com/temp-1"
        assert submits[1]["payload"]["biz_status"] == 1
        assert submits[2]["payload"]["http_status"] == 500
        assert submits[3]["payload"]["http_status"] == 0
        assert submits[4]["payload"]["http_status"] == 200
        assert submits[4]["payload"]["biz_status"] == 0
        assert submits[4]["payload"]["duration_sec"] == 26
        assert submits[4]["result_id"] == "998877"
        assert out["uncaughtErrors"] == []

    def test_web_audio_captures_dom_audio_and_detached_audio_instances(self) -> None:
        html = (
            "<html><body>"
            '<audio id="listenAudio" src="https://chuguo-cos.koocdn.com/ielts/p1.mp3?token=SIGNED_SECRET" data-duration="320"></audio>'
            "</body></html>"
        )
        out = _run_activity(
            page_url="https://liuxue.koolearn.com/ielts/listen/answer/?id=9001",
            html=html,
            actions=[
                {"type": "dispatchMediaEvent", "selector": "#listenAudio", "event": "play", "currentTime": 0, "playbackRate": 1.0},
                {"type": "dispatchMediaEvent", "selector": "#listenAudio", "event": "ratechange", "currentTime": 12.5, "playbackRate": 1.25},
                {"type": "dispatchMediaEvent", "selector": "#listenAudio", "event": "timeupdate", "currentTime": 20.0, "playbackRate": 1.25},
                {"type": "dispatchMediaEvent", "selector": "#listenAudio", "event": "seeking", "currentTime": 45.0, "playbackRate": 1.25},
                {"type": "dispatchMediaEvent", "selector": "#listenAudio", "event": "seeked", "currentTime": 45.0, "playbackRate": 1.25},
                {"type": "dispatchMediaEvent", "selector": "#listenAudio", "event": "pause", "currentTime": 68.5, "playbackRate": 1.25},
                # Detached new window.Audio() instance
                {"type": "newAudio", "name": "promptAudio", "url": "https://chuguo-cos.koocdn.com/ielts/q1.mp3", "duration": 18.0},
                {"type": "dispatchMediaEvent", "audioName": "promptAudio", "event": "play", "currentTime": 0},
                {"type": "dispatchMediaEvent", "audioName": "promptAudio", "event": "timeupdate", "currentTime": 9.0},
                {"type": "dispatchMediaEvent", "audioName": "promptAudio", "event": "ended", "currentTime": 18.0},
                {"type": "advance", "ms": 2000},
            ],
        )
        audio_events = _events_of_kind(out, "web_audio")
        assert [e["payload"]["action"] for e in audio_events] == ["play", "ratechange", "seeked", "pause", "play", "ended"]
        # Ratechange closes prior span (0 -> 12.5) with prior rate 1.0 before switching to 1.25
        rate_payload = audio_events[1]["payload"]
        assert rate_payload["from_rate"] == 1.0
        assert rate_payload["playback_rate"] == 1.25
        assert rate_payload["was_playing"] is True
        assert rate_payload["span_start_sec"] == 0
        assert rate_payload["span_end_sec"] == 12.5
        assert rate_payload["span_rate"] == 1.0
        # Seeked emits one event (20.0 -> 45.0) with pre-seek played span (12.5 -> 20.0 at 1.25x)
        seek_payload = audio_events[2]["payload"]
        assert seek_payload["start_sec"] == 20.0
        assert seek_payload["end_sec"] == 45.0
        assert seek_payload["was_playing"] is True
        assert seek_payload["span_start_sec"] == 12.5
        assert seek_payload["span_end_sec"] == 20.0
        assert seek_payload["span_rate"] == 1.25
        # Pause span reflects post-seek play start (45.0) -> pause (68.5)
        assert audio_events[3]["payload"]["start_sec"] == 45.0
        assert audio_events[3]["payload"]["end_sec"] == 68.5
        assert audio_events[3]["payload"]["duration_sec"] == 320
        assert audio_events[3]["payload"]["playback_rate"] == 1.25
        assert audio_events[3]["payload"]["was_playing"] is True
        assert len(audio_events[3]["payload"]["src_hash"]) == 16
        # Detached audio ended span 0 -> 18
        assert audio_events[5]["target"]["tag"] == "audio"
        assert audio_events[5]["payload"]["start_sec"] == 0
        assert audio_events[5]["payload"]["end_sec"] == 18.0
        assert audio_events[5]["payload"]["was_playing"] is True
        assert "SIGNED_SECRET" not in json.dumps(audio_events)

    def test_web_audio_timeupdate_seeks_rapid_scrub_and_ratechange_attached_and_detached(self) -> None:
        html = (
            "<html><body>"
            '<audio id="domAudio" src="https://chuguo-cos.koocdn.com/ielts/dom.mp3" data-duration="240"></audio>'
            "</body></html>"
        )
        for mode in ("attached", "detached"):
            target_kwargs: dict[str, Any] = (
                {"selector": "#domAudio"} if mode == "attached" else {"audioName": "detachedAudio"}
            )
            setup_actions: list[dict[str, Any]] = (
                []
                if mode == "attached"
                else [{"type": "newAudio", "name": "detachedAudio", "url": "https://chuguo-cos.koocdn.com/ielts/det.mp3", "duration": 240.0}]
            )
            actions: list[dict[str, Any]] = [
                *setup_actions,
                # 1) timeupdate alone updates only in-memory state: zero IPC posts, zero queued events, zero timers
                {"type": "dispatchMediaEvent", **target_kwargs, "event": "timeupdate", "currentTime": 10.0, "playbackRate": 1.0},
                {"type": "advance", "ms": 2000},
                {"type": "checkpoint", "name": "after_timeupdate_only"},
                # 2) Forward seek while paused (10 -> 40): 1 seeked event, was_playing=False, no span_*
                {"type": "dispatchMediaEvent", **target_kwargs, "event": "seeking", "currentTime": 40.0, "playbackRate": 1.0},
                {"type": "dispatchMediaEvent", **target_kwargs, "event": "seeked", "currentTime": 40.0, "playbackRate": 1.0},
                # 3) Forward seek while playing (0 -> 10 played, jump 10 -> 40)
                {"type": "dispatchMediaEvent", **target_kwargs, "event": "play", "currentTime": 0.0, "playbackRate": 1.0},
                {"type": "dispatchMediaEvent", **target_kwargs, "event": "timeupdate", "currentTime": 10.0, "playbackRate": 1.0},
                {"type": "dispatchMediaEvent", **target_kwargs, "event": "seeking", "currentTime": 40.0, "playbackRate": 1.0},
                {"type": "dispatchMediaEvent", **target_kwargs, "event": "seeked", "currentTime": 40.0, "playbackRate": 1.0},
                {"type": "dispatchMediaEvent", **target_kwargs, "event": "pause", "currentTime": 55.0, "playbackRate": 1.0},
                # 4) Backward seek while playing (10 -> 25 played, jump 25 -> 12)
                {"type": "dispatchMediaEvent", **target_kwargs, "event": "play", "currentTime": 10.0, "playbackRate": 1.0},
                {"type": "dispatchMediaEvent", **target_kwargs, "event": "timeupdate", "currentTime": 25.0, "playbackRate": 1.0},
                {"type": "dispatchMediaEvent", **target_kwargs, "event": "seeking", "currentTime": 12.0, "playbackRate": 1.0},
                {"type": "dispatchMediaEvent", **target_kwargs, "event": "seeked", "currentTime": 12.0, "playbackRate": 1.0},
                {"type": "dispatchMediaEvent", **target_kwargs, "event": "pause", "currentTime": 20.0, "playbackRate": 1.0},
                # 5) Rapid scrub (multiple seeking + mid-scrub timeupdate -> 1 seeked using initial pre-scrub 8 -> 42)
                {"type": "dispatchMediaEvent", **target_kwargs, "event": "play", "currentTime": 0.0, "playbackRate": 1.0},
                {"type": "dispatchMediaEvent", **target_kwargs, "event": "timeupdate", "currentTime": 8.0, "playbackRate": 1.0},
                {"type": "dispatchMediaEvent", **target_kwargs, "event": "seeking", "currentTime": 15.0, "playbackRate": 1.0},
                {"type": "dispatchMediaEvent", **target_kwargs, "event": "timeupdate", "currentTime": 15.0, "playbackRate": 1.0},
                {"type": "dispatchMediaEvent", **target_kwargs, "event": "seeking", "currentTime": 28.0, "playbackRate": 1.0},
                {"type": "dispatchMediaEvent", **target_kwargs, "event": "seeking", "currentTime": 42.0, "playbackRate": 1.0},
                {"type": "dispatchMediaEvent", **target_kwargs, "event": "seeked", "currentTime": 42.0, "playbackRate": 1.0},
                # 6) Ratechange while playing (42 -> 50 at 1.0x, then 1.5x to 60) and while paused (1.5x -> 0.75x)
                {"type": "dispatchMediaEvent", **target_kwargs, "event": "timeupdate", "currentTime": 50.0, "playbackRate": 1.0},
                {"type": "dispatchMediaEvent", **target_kwargs, "event": "ratechange", "currentTime": 50.0, "playbackRate": 1.5},
                {"type": "dispatchMediaEvent", **target_kwargs, "event": "pause", "currentTime": 60.0, "playbackRate": 1.5},
                {"type": "dispatchMediaEvent", **target_kwargs, "event": "ratechange", "currentTime": 60.0, "playbackRate": 0.75},
                {"type": "advance", "ms": 2000},
            ]
            out = _run_activity(
                page_url="https://liuxue.koolearn.com/ielts/listen/answer/?id=9002",
                html=html,
                actions=actions,
            )
            assert out["uncaughtErrors"] == [], mode
            assert out["checkpoints"]["after_timeupdate_only"]["practiceActivityPostCount"] == 0, mode
            assert out["checkpoints"]["after_timeupdate_only"]["practiceActivityEventCount"] == 0, mode

            audio_events = _events_of_kind(out, "web_audio")
            actions_emitted = [e["payload"]["action"] for e in audio_events]
            assert "timeupdate" not in actions_emitted, mode
            assert "seeking" not in actions_emitted, mode
            assert actions_emitted == [
                "seeked",
                "play", "seeked", "pause",
                "play", "seeked", "pause",
                "play", "seeked",
                "ratechange", "pause", "ratechange",
            ], mode

            # Paused forward seek (10 -> 40)
            paused_seek = audio_events[0]["payload"]
            assert paused_seek["start_sec"] == 10.0 and paused_seek["end_sec"] == 40.0, mode
            assert paused_seek["was_playing"] is False, mode
            assert "span_start_sec" not in paused_seek and "span_end_sec" not in paused_seek and "span_rate" not in paused_seek, mode

            # Playing forward seek (0 -> 10 played, jump 10 -> 40), then pause 40 -> 55
            play_fwd_seek = audio_events[2]["payload"]
            assert play_fwd_seek["start_sec"] == 10.0 and play_fwd_seek["end_sec"] == 40.0, mode
            assert play_fwd_seek["was_playing"] is True, mode
            assert play_fwd_seek["span_start_sec"] == 0.0 and play_fwd_seek["span_end_sec"] == 10.0 and play_fwd_seek["span_rate"] == 1.0, mode
            assert audio_events[3]["payload"]["start_sec"] == 40.0 and audio_events[3]["payload"]["end_sec"] == 55.0, mode

            # Playing backward seek (10 -> 25 played, jump 25 -> 12), then pause 12 -> 20
            play_bwd_seek = audio_events[5]["payload"]
            assert play_bwd_seek["start_sec"] == 25.0 and play_bwd_seek["end_sec"] == 12.0, mode
            assert play_bwd_seek["was_playing"] is True, mode
            assert play_bwd_seek["span_start_sec"] == 10.0 and play_bwd_seek["span_end_sec"] == 25.0 and play_bwd_seek["span_rate"] == 1.0, mode
            assert audio_events[6]["payload"]["start_sec"] == 12.0 and audio_events[6]["payload"]["end_sec"] == 20.0, mode

            # Rapid scrub (0 -> 8 played, 3x seeking -> seeked at 42)
            rapid_seek = audio_events[8]["payload"]
            assert rapid_seek["start_sec"] == 8.0 and rapid_seek["end_sec"] == 42.0, mode
            assert rapid_seek["was_playing"] is True, mode
            assert rapid_seek["span_start_sec"] == 0.0 and rapid_seek["span_end_sec"] == 8.0 and rapid_seek["span_rate"] == 1.0, mode

            # Ratechange while playing (42 -> 50 at prior rate 1.0, switching to 1.5), then pause 50 -> 60 at 1.5
            rc_play = audio_events[9]["payload"]
            assert rc_play["from_rate"] == 1.0 and rc_play["playback_rate"] == 1.5, mode
            assert rc_play["was_playing"] is True, mode
            assert rc_play["span_start_sec"] == 42.0 and rc_play["span_end_sec"] == 50.0 and rc_play["span_rate"] == 1.0, mode
            assert audio_events[10]["payload"]["start_sec"] == 50.0 and audio_events[10]["payload"]["end_sec"] == 60.0, mode
            assert audio_events[10]["payload"]["playback_rate"] == 1.5, mode

            # Ratechange while paused (1.5 -> 0.75): no span_*
            rc_paused = audio_events[11]["payload"]
            assert rc_paused["from_rate"] == 1.5 and rc_paused["playback_rate"] == 0.75, mode
            assert rc_paused["was_playing"] is False, mode
            assert "span_start_sec" not in rc_paused and "span_end_sec" not in rc_paused and "span_rate" not in rc_paused, mode

    def test_web_audio_in_flight_seek_interleaved_pause_ended_play_and_ratechange(self) -> None:
        html = (
            "<html><body>"
            '<audio id="domAudio" src="https://chuguo-cos.koocdn.com/ielts/dom-seek.mp3" data-duration="240"></audio>'
            "</body></html>"
        )
        for mode in ("attached", "detached"):
            target_kwargs: dict[str, Any] = (
                {"selector": "#domAudio"} if mode == "attached" else {"audioName": "detachedAudio"}
            )
            setup_actions: list[dict[str, Any]] = (
                []
                if mode == "attached"
                else [{"type": "newAudio", "name": "detachedAudio", "url": "https://chuguo-cos.koocdn.com/ielts/det-seek.mp3", "duration": 240.0}]
            )
            actions: list[dict[str, Any]] = [
                *setup_actions,
                # 1) Forward seek + pause: play 0->20 @ 1.25x, seeking to 70, pause @ 70, seeked @ 70
                {"type": "dispatchMediaEvent", **target_kwargs, "event": "play", "currentTime": 0.0, "playbackRate": 1.25},
                {"type": "dispatchMediaEvent", **target_kwargs, "event": "timeupdate", "currentTime": 20.0, "playbackRate": 1.25},
                {"type": "dispatchMediaEvent", **target_kwargs, "event": "seeking", "currentTime": 70.0, "playbackRate": 1.25},
                {"type": "dispatchMediaEvent", **target_kwargs, "event": "pause", "currentTime": 70.0, "playbackRate": 1.25},
                {"type": "dispatchMediaEvent", **target_kwargs, "event": "seeked", "currentTime": 70.0, "playbackRate": 1.25},
                # 2) Backward seek + pause: play 5->20 @ 1.0x, seeking to 3, pause @ 3, seeked @ 3
                {"type": "dispatchMediaEvent", **target_kwargs, "event": "play", "currentTime": 5.0, "playbackRate": 1.0},
                {"type": "dispatchMediaEvent", **target_kwargs, "event": "timeupdate", "currentTime": 20.0, "playbackRate": 1.0},
                {"type": "dispatchMediaEvent", **target_kwargs, "event": "seeking", "currentTime": 3.0, "playbackRate": 1.0},
                {"type": "dispatchMediaEvent", **target_kwargs, "event": "pause", "currentTime": 3.0, "playbackRate": 1.0},
                {"type": "dispatchMediaEvent", **target_kwargs, "event": "seeked", "currentTime": 3.0, "playbackRate": 1.0},
                # 3) Seek + ended: play 0->20 @ 1.0x, seeking to 240, ended @ 240, seeked @ 240
                {"type": "dispatchMediaEvent", **target_kwargs, "event": "play", "currentTime": 0.0, "playbackRate": 1.0},
                {"type": "dispatchMediaEvent", **target_kwargs, "event": "timeupdate", "currentTime": 20.0, "playbackRate": 1.0},
                {"type": "dispatchMediaEvent", **target_kwargs, "event": "seeking", "currentTime": 240.0, "playbackRate": 1.0},
                {"type": "dispatchMediaEvent", **target_kwargs, "event": "ended", "currentTime": 240.0, "playbackRate": 1.0},
                {"type": "dispatchMediaEvent", **target_kwargs, "event": "seeked", "currentTime": 240.0, "playbackRate": 1.0},
                # 4) Paused seek + play: paused at 10, seeking to 40, play @ 40, seeked @ 40, pause @ 55
                {"type": "dispatchMediaEvent", **target_kwargs, "event": "timeupdate", "currentTime": 10.0, "playbackRate": 1.0},
                {"type": "dispatchMediaEvent", **target_kwargs, "event": "seeking", "currentTime": 40.0, "playbackRate": 1.0},
                {"type": "dispatchMediaEvent", **target_kwargs, "event": "play", "currentTime": 40.0, "playbackRate": 1.0},
                {"type": "dispatchMediaEvent", **target_kwargs, "event": "seeked", "currentTime": 40.0, "playbackRate": 1.0},
                {"type": "dispatchMediaEvent", **target_kwargs, "event": "pause", "currentTime": 55.0, "playbackRate": 1.0},
                # 5) Multiple ratechange during one pending seek: play 0->20 @ 1.0x, seeking to 60, ratechange 1.5x, ratechange 2.0x, seeked @ 60, pause @ 75
                {"type": "dispatchMediaEvent", **target_kwargs, "event": "play", "currentTime": 0.0, "playbackRate": 1.0},
                {"type": "dispatchMediaEvent", **target_kwargs, "event": "timeupdate", "currentTime": 20.0, "playbackRate": 1.0},
                {"type": "dispatchMediaEvent", **target_kwargs, "event": "seeking", "currentTime": 60.0, "playbackRate": 1.0},
                {"type": "dispatchMediaEvent", **target_kwargs, "event": "ratechange", "currentTime": 60.0, "playbackRate": 1.5},
                {"type": "dispatchMediaEvent", **target_kwargs, "event": "ratechange", "currentTime": 60.0, "playbackRate": 2.0},
                {"type": "dispatchMediaEvent", **target_kwargs, "event": "seeked", "currentTime": 60.0, "playbackRate": 2.0},
                {"type": "dispatchMediaEvent", **target_kwargs, "event": "pause", "currentTime": 75.0, "playbackRate": 2.0},
                {"type": "advance", "ms": 2000},
            ]
            out = _run_activity(
                page_url="https://liuxue.koolearn.com/ielts/listen/answer/?id=9003",
                html=html,
                actions=actions,
            )
            assert out["uncaughtErrors"] == [], mode
            audio_events = _events_of_kind(out, "web_audio")
            assert [e["payload"]["action"] for e in audio_events] == [
                "play", "pause", "seeked",
                "play", "pause", "seeked",
                "play", "ended", "seeked",
                "play", "seeked", "pause",
                "play", "ratechange", "ratechange", "seeked", "pause",
            ], mode

            # 1) Forward seek + pause: closes pre-seek span 0->20 @ 1.25x, seeked preserves 20->70 delta
            fwd_pause = audio_events[1]["payload"]
            assert fwd_pause["was_playing"] is True, mode
            assert fwd_pause["start_sec"] == 0.0 and fwd_pause["end_sec"] == 20.0, mode
            assert fwd_pause["span_start_sec"] == 0.0 and fwd_pause["span_end_sec"] == 20.0 and fwd_pause["span_rate"] == 1.25, mode
            fwd_seeked = audio_events[2]["payload"]
            assert fwd_seeked["start_sec"] == 20.0 and fwd_seeked["end_sec"] == 70.0, mode
            assert fwd_seeked["was_playing"] is False, mode
            assert "span_start_sec" not in fwd_seeked and "span_end_sec" not in fwd_seeked and "span_rate" not in fwd_seeked, mode

            # 2) Backward seek + pause: preserves pre-seek span 5->20, seeked preserves 20->3 delta
            bwd_pause = audio_events[4]["payload"]
            assert bwd_pause["was_playing"] is True, mode
            assert bwd_pause["start_sec"] == 5.0 and bwd_pause["end_sec"] == 20.0, mode
            assert bwd_pause["span_start_sec"] == 5.0 and bwd_pause["span_end_sec"] == 20.0 and bwd_pause["span_rate"] == 1.0, mode
            bwd_seeked = audio_events[5]["payload"]
            assert bwd_seeked["start_sec"] == 20.0 and bwd_seeked["end_sec"] == 3.0, mode
            assert bwd_seeked["was_playing"] is False, mode
            assert "span_start_sec" not in bwd_seeked and "span_end_sec" not in bwd_seeked and "span_rate" not in bwd_seeked, mode

            # 3) Seek + ended: closes pre-seek span 0->20 (not 0->240), seeked preserves 20->240 delta
            end_ev = audio_events[7]["payload"]
            assert end_ev["was_playing"] is True, mode
            assert end_ev["start_sec"] == 0.0 and end_ev["end_sec"] == 20.0, mode
            assert end_ev["span_start_sec"] == 0.0 and end_ev["span_end_sec"] == 20.0 and end_ev["span_rate"] == 1.0, mode
            end_seeked = audio_events[8]["payload"]
            assert end_seeked["start_sec"] == 20.0 and end_seeked["end_sec"] == 240.0, mode
            assert end_seeked["was_playing"] is False, mode
            assert "span_start_sec" not in end_seeked and "span_end_sec" not in end_seeked and "span_rate" not in end_seeked, mode

            # 4) Paused seek + play: play does not clobber seekFromSec, seeked preserves 10->40, pause closes 40->55
            play_during_seek = audio_events[9]["payload"]
            assert play_during_seek["start_sec"] == 40.0 and play_during_seek["end_sec"] == 40.0, mode
            assert play_during_seek["was_playing"] is False, mode
            paused_seeked = audio_events[10]["payload"]
            assert paused_seeked["start_sec"] == 10.0 and paused_seeked["end_sec"] == 40.0, mode
            assert paused_seeked["was_playing"] is False, mode
            assert "span_start_sec" not in paused_seeked and "span_end_sec" not in paused_seeked and "span_rate" not in paused_seeked, mode
            post_play_pause = audio_events[11]["payload"]
            assert post_play_pause["start_sec"] == 40.0 and post_play_pause["end_sec"] == 55.0, mode
            assert post_play_pause["was_playing"] is True, mode

            # 5) Multiple ratechange during one pending seek: only first ratechange emits pre-seek span 0->20 @ 1.0x
            rc1 = audio_events[13]["payload"]
            assert rc1["from_rate"] == 1.0 and rc1["playback_rate"] == 1.5, mode
            assert rc1["was_playing"] is True, mode
            assert rc1["start_sec"] == 0.0 and rc1["end_sec"] == 20.0, mode
            assert rc1["span_start_sec"] == 0.0 and rc1["span_end_sec"] == 20.0 and rc1["span_rate"] == 1.0, mode
            rc2 = audio_events[14]["payload"]
            assert rc2["from_rate"] == 1.5 and rc2["playback_rate"] == 2.0, mode
            assert rc2["was_playing"] is True, mode
            assert rc2["start_sec"] == 20.0 and rc2["end_sec"] == 20.0, mode
            assert "span_start_sec" not in rc2 and "span_end_sec" not in rc2 and "span_rate" not in rc2, mode
            rc_seeked = audio_events[15]["payload"]
            assert rc_seeked["start_sec"] == 20.0 and rc_seeked["end_sec"] == 60.0, mode
            assert rc_seeked["was_playing"] is True, mode
            assert "span_start_sec" not in rc_seeked and "span_end_sec" not in rc_seeked and "span_rate" not in rc_seeked, mode
            rc_pause = audio_events[16]["payload"]
            assert rc_pause["start_sec"] == 60.0 and rc_pause["end_sec"] == 75.0, mode
            assert rc_pause["playback_rate"] == 2.0 and rc_pause["was_playing"] is True, mode

    def test_web_audio_element_reuse_resets_state_on_src_switch_emptied_and_loadstart(self) -> None:
        track1 = "https://chuguo-cos.koocdn.com/ielts/track1.mp3"
        track2 = "https://chuguo-cos.koocdn.com/ielts/track2.mp3"
        track3 = "https://chuguo-cos.koocdn.com/ielts/track3.mp3"
        html = f'<html><body><audio id="domAudio" src="{track1}" data-duration="180"></audio></body></html>'
        for mode in ("attached", "detached"):
            target_kwargs: dict[str, Any] = (
                {"selector": "#domAudio"} if mode == "attached" else {"audioName": "detachedAudio"}
            )
            setup_actions: list[dict[str, Any]] = (
                []
                if mode == "attached"
                else [{"type": "newAudio", "name": "detachedAudio", "url": track1, "duration": 180.0}]
            )
            actions: list[dict[str, Any]] = [
                *setup_actions,
                # Play track 1 and leave an active seek in flight at 1.5x
                {"type": "dispatchMediaEvent", **target_kwargs, "event": "play", "currentTime": 0.0, "playbackRate": 1.5},
                {"type": "dispatchMediaEvent", **target_kwargs, "event": "timeupdate", "currentTime": 30.0, "playbackRate": 1.5},
                {"type": "dispatchMediaEvent", **target_kwargs, "event": "seeking", "currentTime": 80.0, "playbackRate": 1.5},
                {"type": "advance", "ms": 2000},
                {"type": "checkpoint", "name": "before_emptied_loadstart"},
                # Switch to track 2 via emptied + loadstart: must emit zero events and preserve playbackRate 1.5 as lastRate
                {"type": "dispatchMediaEvent", **target_kwargs, "event": "emptied", "src": "", "currentTime": 0.0, "playbackRate": 1.5},
                {"type": "dispatchMediaEvent", **target_kwargs, "event": "loadstart", "src": track2, "currentTime": 0.0, "playbackRate": 1.5},
                {"type": "advance", "ms": 2000},
                {"type": "checkpoint", "name": "after_emptied_loadstart"},
                # Ratechange on track 2 verifies lastRate=1.5 preserved and playing=False reset
                {"type": "dispatchMediaEvent", **target_kwargs, "event": "ratechange", "currentTime": 0.0, "playbackRate": 1.25},
                # Seek on track 2 starts from 0.0 (not track 1's 30.0/80.0)
                {"type": "dispatchMediaEvent", **target_kwargs, "event": "seeking", "currentTime": 15.0, "playbackRate": 1.25},
                {"type": "dispatchMediaEvent", **target_kwargs, "event": "seeked", "currentTime": 15.0, "playbackRate": 1.25},
                # Play track 2 and leave playing + pending seek in flight, then switch src directly to track 3 without emptied/loadstart
                {"type": "dispatchMediaEvent", **target_kwargs, "event": "play", "currentTime": 15.0, "playbackRate": 1.25},
                {"type": "dispatchMediaEvent", **target_kwargs, "event": "timeupdate", "currentTime": 35.0, "playbackRate": 1.25},
                {"type": "dispatchMediaEvent", **target_kwargs, "event": "seeking", "currentTime": 60.0, "playbackRate": 1.25},
                {"type": "dispatchMediaEvent", **target_kwargs, "event": "pause", "src": track3, "currentTime": 12.0, "playbackRate": 1.25},
                # Normal playback on track 3 after direct src switch
                {"type": "dispatchMediaEvent", **target_kwargs, "event": "play", "currentTime": 0.0, "playbackRate": 1.25},
                {"type": "dispatchMediaEvent", **target_kwargs, "event": "timeupdate", "currentTime": 10.0, "playbackRate": 1.25},
                {"type": "dispatchMediaEvent", **target_kwargs, "event": "pause", "currentTime": 10.0, "playbackRate": 1.25},
                {"type": "advance", "ms": 2000},
            ]
            out = _run_activity(
                page_url="https://liuxue.koolearn.com/ielts/listen/answer/?id=9004",
                html=html,
                actions=actions,
            )
            assert out["uncaughtErrors"] == [], mode
            assert (
                out["checkpoints"]["after_emptied_loadstart"]["practiceActivityEventCount"]
                == out["checkpoints"]["before_emptied_loadstart"]["practiceActivityEventCount"]
            ), mode

            audio_events = _events_of_kind(out, "web_audio")
            actions_emitted = [e["payload"]["action"] for e in audio_events]
            assert "emptied" not in actions_emitted and "loadstart" not in actions_emitted, mode
            assert actions_emitted == [
                "play",
                "ratechange", "seeked",
                "play",
                "pause",
                "play", "pause",
            ], mode

            t1_hash = audio_events[0]["payload"]["src_hash"]
            t2_rc = audio_events[1]["payload"]
            t2_seek = audio_events[2]["payload"]
            t3_pause = audio_events[4]["payload"]
            t3_final_pause = audio_events[6]["payload"]

            assert t2_rc["src_hash"] and t2_rc["src_hash"] != t1_hash, mode
            assert t2_rc["from_rate"] == 1.5 and t2_rc["playback_rate"] == 1.25, mode
            assert t2_rc["was_playing"] is False, mode
            assert "span_start_sec" not in t2_rc and "span_end_sec" not in t2_rc and "span_rate" not in t2_rc, mode

            assert t2_seek["start_sec"] == 0.0 and t2_seek["end_sec"] == 15.0, mode
            assert t2_seek["was_playing"] is False, mode
            assert "span_start_sec" not in t2_seek and "span_end_sec" not in t2_seek and "span_rate" not in t2_seek, mode

            assert t3_pause["src_hash"] and t3_pause["src_hash"] not in {t1_hash, t2_rc["src_hash"]}, mode
            assert t3_pause["was_playing"] is False, mode
            assert t3_pause["start_sec"] == 0.0 and t3_pause["end_sec"] == 12.0, mode
            assert "span_start_sec" not in t3_pause and "span_end_sec" not in t3_pause and "span_rate" not in t3_pause, mode

            assert t3_final_pause["was_playing"] is True, mode
            assert t3_final_pause["start_sec"] == 0.0 and t3_final_pause["end_sec"] == 10.0, mode

    def test_web_audio_timeupdate_and_seeking_skip_dom_scans_while_emitting_events_keep_guards(self) -> None:
        node_bin = shutil.which("node")
        assert node_bin is not None
        probe = r"""
const fs = require("fs");
const vm = require("vm");
const bridgeSrc = fs.readFileSync(process.argv[1], "utf8");

function runEnv({ href, withHiddenDxlogin = false, withVisibleDxlogin = false }) {
  let nowMs = 1796700000000;
  class FakeDate extends Date {
    constructor(...args) { super(...(args.length === 0 ? [nowMs] : args)); }
    static now() { return nowMs; }
  }
  const counts = { qsa: 0, computedStyle: 0, getAttribute: 0 };
  const activityPosts = [];
  const docListeners = new Map();

  class FakeElement {
    constructor(tagName, attrs = {}, parentElement = null) {
      this.nodeType = 1;
      this.tagName = tagName;
      this.id = attrs.id || "";
      this.className = attrs.class || "";
      this.style = attrs.style || {};
      this.isConnected = true;
      this.parentElement = parentElement;
      this._attrs = attrs;
    }
    getAttribute(k) {
      counts.getAttribute += 1;
      return Object.prototype.hasOwnProperty.call(this._attrs, k) ? this._attrs[k] : null;
    }
  }

  const htmlEl = new FakeElement("HTML", {});
  const bodyEl = new FakeElement("BODY", {}, htmlEl);
  const wrapEl = new FakeElement("DIV", { class: "style_listen_wrap__abc" }, bodyEl);
  const audioEl = new FakeElement("AUDIO", {
    id: "listenAudio",
    class: "style_audio__abc",
    src: "https://chuguo-cos.koocdn.com/ielts/p1.mp3",
  }, wrapEl);
  audioEl.currentTime = 0;
  audioEl.duration = 240;
  audioEl.playbackRate = 1.0;

  const videoEl = new FakeElement("VIDEO", {
    id: "promoVideo",
    class: "style_video__abc",
    src: "https://chuguo-cos.koocdn.com/ielts/promo.mp4",
  }, wrapEl);
  videoEl.currentTime = 0;
  videoEl.duration = 120;
  videoEl.playbackRate = 1.0;

  const sensitiveWrap = new FakeElement("DIV", { class: "auth-modal-shell" }, bodyEl);
  const sensitiveAudio = new FakeElement("AUDIO", {
    id: "authAudio",
    class: "style_audio__abc",
    src: "https://chuguo-cos.koocdn.com/ielts/auth.mp3",
  }, sensitiveWrap);
  sensitiveAudio.currentTime = 0;
  sensitiveAudio.duration = 60;
  sensitiveAudio.playbackRate = 1.0;

  const dxNodes = [];
  if (withHiddenDxlogin) {
    const hiddenDx = new FakeElement("DIV", { class: "dxlogin-root" }, bodyEl);
    hiddenDx.__computedDisplay = "none";
    dxNodes.push(hiddenDx);
  }
  if (withVisibleDxlogin) {
    const visibleDx = new FakeElement("DIV", { class: "dxlogin-root" }, bodyEl);
    visibleDx.__computedDisplay = "block";
    dxNodes.push(visibleDx);
  }

  const doc = {
    URL: href,
    readyState: "complete",
    title: "IELTS Listening",
    body: bodyEl,
    documentElement: htmlEl,
    querySelectorAll(sel) {
      counts.qsa += 1;
      if (String(sel || "").includes("dxlogin")) return dxNodes.slice();
      return [];
    },
    querySelector: () => null,
    addEventListener(type, fn) { (docListeners.get(type) || docListeners.set(type, []).get(type)).push(fn); },
    removeEventListener() {},
  };

  const win = {
    location: { href },
    fetch: async () => ({ url: href, status: 200, headers: { get: () => "application/json" }, clone: () => ({ text: async () => "{}" }) }),
    XMLHttpRequest: function XHR() {},
    history: { pushState() {}, replaceState() {} },
    webkit: { messageHandlers: { ieltsWorkbenchPracticeActivity: { postMessage: (m) => activityPosts.push(m) } } },
    addEventListener() {},
    removeEventListener() {},
    getComputedStyle(el) {
      counts.computedStyle += 1;
      return {
        display: el?.__computedDisplay || el?.style?.display || "block",
        visibility: el?.style?.visibility || "visible",
        opacity: "1",
      };
    },
    Element: FakeElement,
    document: doc,
  };
  win.XMLHttpRequest.prototype.open = function() {};
  win.XMLHttpRequest.prototype.send = function() {};
  win.self = win; win.top = win;

  const ctx = vm.createContext({
    window: win, document: doc, Date: FakeDate, URL, URLSearchParams, TextEncoder,
    Element: FakeElement, setTimeout: () => 1, clearTimeout: () => {}, console,
  });
  vm.runInContext(bridgeSrc, ctx);

  const resetCounts = () => { counts.qsa = 0; counts.computedStyle = 0; counts.getAttribute = 0; };
  const dispatchMedia = (target, type, currentTime, playbackRate = 1.0, stepMs = 250) => {
    nowMs += stepMs;
    target.currentTime = currentTime;
    target.playbackRate = playbackRate;
    for (const fn of docListeners.get(type) || []) {
      fn({ type, target, isTrusted: true });
    }
  };
  const drainEvents = () => {
    win.__ieltsWorkbenchBridge?.flushPracticeActivity?.();
    const out = [];
    for (const m of activityPosts.splice(0)) {
      const decoded = typeof m === "string" ? JSON.parse(m) : m;
      out.push(...(decoded?.events || []));
    }
    return out;
  };

  return { counts, resetCounts, dispatchMedia, drainEvents, audioEl, videoEl, sensitiveAudio };
}

const listenUrl = "https://liuxue.koolearn.com/ielts/listen/answer/?id=9003";
const scanResults = {};
for (const [label, withHiddenDxlogin] of [["no_dxlogin", false], ["hidden_dxlogin", true]]) {
  const env = runEnv({ href: listenUrl, withHiddenDxlogin });
  env.resetCounts();
  for (let i = 1; i <= 20; i += 1) {
    env.dispatchMedia(env.audioEl, "timeupdate", i * 0.25, 1.0, 250);
  }
  for (let i = 1; i <= 6; i += 1) {
    env.dispatchMedia(env.audioEl, "seeking", 10 + i * 2, 1.0, 250);
  }
  const countsAfterNonEmitting = { ...env.counts };
  const eventsAfterNonEmitting = env.drainEvents();

  // Emitting seeked right after seeking must still see the pre-seek position (5.0 -> 22.0)
  env.dispatchMedia(env.audioEl, "seeked", 22.0, 1.0, 250);
  const seekedEvents = env.drainEvents();
  scanResults[label] = {
    countsAfterNonEmitting,
    nonEmittingEventCount: eventsAfterNonEmitting.length,
    seekedActions: seekedEvents.map((e) => e.payload.action),
    seekedStartSec: seekedEvents[0]?.payload?.start_sec ?? null,
    seekedEndSec: seekedEvents[0]?.payload?.end_sec ?? null,
  };
}

const emitAllActions = (env, target) => {
  env.dispatchMedia(target, "timeupdate", 5.0, 1.0, 250);
  env.dispatchMedia(target, "play", 5.0, 1.0, 250);
  env.dispatchMedia(target, "timeupdate", 12.0, 1.0, 250);
  env.dispatchMedia(target, "seeking", 20.0, 1.0, 250);
  env.dispatchMedia(target, "seeked", 20.0, 1.0, 250);
  env.dispatchMedia(target, "ratechange", 25.0, 1.25, 250);
  env.dispatchMedia(target, "pause", 30.0, 1.25, 250);
  env.dispatchMedia(target, "ended", 60.0, 1.25, 250);
  return env.drainEvents().map((e) => e.payload.action);
};

const loginRouteEnv = runEnv({ href: "https://liuxue.koolearn.com/login" });
const visibleOverlayEnv = runEnv({ href: listenUrl, withVisibleDxlogin: true });
const normalEnv = runEnv({ href: listenUrl, withHiddenDxlogin: true });

process.stdout.write(JSON.stringify({
  scanResults,
  loginRouteActions: emitAllActions(loginRouteEnv, loginRouteEnv.audioEl),
  visibleOverlayActions: emitAllActions(visibleOverlayEnv, visibleOverlayEnv.audioEl),
  videoActions: emitAllActions(normalEnv, normalEnv.videoEl),
  sensitiveAudioActions: emitAllActions(normalEnv, normalEnv.sensitiveAudio),
  allowedAudioActions: emitAllActions(normalEnv, normalEnv.audioEl),
}));
"""
        res = subprocess.run([node_bin, "-e", probe, str(BRIDGE_JS)], capture_output=True, text=True, timeout=15.0)
        assert res.returncode == 0, res.stderr
        out = json.loads(res.stdout)
        for label in ("no_dxlogin", "hidden_dxlogin"):
            sc = out["scanResults"][label]
            assert sc["countsAfterNonEmitting"] == {"qsa": 0, "computedStyle": 0, "getAttribute": 0}, (label, sc)
            assert sc["nonEmittingEventCount"] == 0, (label, sc)
            assert sc["seekedActions"] == ["seeked"], (label, sc)
            assert sc["seekedStartSec"] == 5.0 and sc["seekedEndSec"] == 22.0, (label, sc)

        assert out["loginRouteActions"] == []
        assert out["visibleOverlayActions"] == []
        assert out["videoActions"] == []
        assert out["sensitiveAudioActions"] == []
        assert out["allowedAudioActions"] == ["play", "seeked", "ratechange", "pause", "ended"]

    def test_web_audio_play_loadstart_delayed_source_hot_path_url_cache_and_blocked_seeked_unwedge(self) -> None:
        node_bin = shutil.which("node")
        assert node_bin is not None
        probe = r"""
const fs = require("fs");
const vm = require("vm");
const bridgeSrc = fs.readFileSync(process.argv[1], "utf8");

let nowMs = 1796700000000;
class FakeDate extends Date {
  constructor(...args) { super(...(args.length === 0 ? [nowMs] : args)); }
  static now() { return nowMs; }
}
const counts = { qsa: 0, computedStyle: 0, getAttribute: 0, urlParse: 0 };
const activityPosts = [];
const docListeners = new Map();

class CountingURL extends URL {
  constructor(...args) {
    counts.urlParse += 1;
    super(...args);
  }
}

class FakeElement {
  constructor(tagName, attrs = {}, parentElement = null) {
    this.nodeType = 1;
    this.tagName = tagName;
    this.id = attrs.id || "";
    this.className = attrs.class || "";
    this.style = attrs.style || {};
    this.isConnected = true;
    this.parentElement = parentElement;
    this._attrs = attrs;
    this.currentTime = 0;
    this.duration = 240;
    this.playbackRate = 1.0;
    this.paused = true;
    this.src = attrs.src || "";
    this.currentSrc = attrs.currentSrc !== undefined ? attrs.currentSrc : (attrs.src || "");
  }
  getAttribute(k) {
    counts.getAttribute += 1;
    return Object.prototype.hasOwnProperty.call(this._attrs, k) ? this._attrs[k] : null;
  }
}

const href = "https://liuxue.koolearn.com/ielts/listen/answer/?id=9005";
const htmlEl = new FakeElement("HTML", {});
const bodyEl = new FakeElement("BODY", {}, htmlEl);
const dxEl = new FakeElement("DIV", { class: "dxlogin-root" }, bodyEl);
dxEl.__computedDisplay = "none";

const doc = {
  URL: href,
  readyState: "complete",
  title: "IELTS Listening",
  body: bodyEl,
  documentElement: htmlEl,
  querySelectorAll(sel) {
    counts.qsa += 1;
    if (String(sel || "").includes("dxlogin")) return [dxEl];
    return [];
  },
  querySelector: () => null,
  addEventListener(type, fn) { (docListeners.get(type) || docListeners.set(type, []).get(type)).push(fn); },
  removeEventListener() {},
};

const win = {
  location: { href },
  fetch: async () => ({ url: href, status: 200, headers: { get: () => "application/json" }, clone: () => ({ text: async () => "{}" }) }),
  XMLHttpRequest: function XHR() {},
  history: { pushState() {}, replaceState() {} },
  webkit: { messageHandlers: { ieltsWorkbenchPracticeActivity: { postMessage: (m) => activityPosts.push(m) } } },
  addEventListener() {},
  removeEventListener() {},
  getComputedStyle(el) {
    counts.computedStyle += 1;
    return {
      display: el?.__computedDisplay || el?.style?.display || "block",
      visibility: "visible",
      opacity: "1",
    };
  },
  Element: FakeElement,
  document: doc,
};
win.XMLHttpRequest.prototype.open = function() {};
win.XMLHttpRequest.prototype.send = function() {};
win.self = win; win.top = win;

const ctx = vm.createContext({
  window: win, document: doc, Date: FakeDate, URL: CountingURL, URLSearchParams, TextEncoder,
  Element: FakeElement, setTimeout: () => 1, clearTimeout: () => {}, console,
});
vm.runInContext(bridgeSrc, ctx);

const resetCounts = () => { counts.qsa = 0; counts.computedStyle = 0; counts.getAttribute = 0; counts.urlParse = 0; };
const dispatch = (target, type, opts = {}) => {
  nowMs += opts.stepMs ?? 250;
  if (opts.currentTime !== undefined) target.currentTime = opts.currentTime;
  if (opts.playbackRate !== undefined) target.playbackRate = opts.playbackRate;
  if (opts.paused !== undefined) target.paused = opts.paused;
  if (opts.src !== undefined) target.src = opts.src;
  if (opts.currentSrc !== undefined) target.currentSrc = opts.currentSrc;
  for (const fn of docListeners.get(type) || []) fn({ type, target, isTrusted: true });
};
const drain = () => {
  win.__ieltsWorkbenchBridge?.flushPracticeActivity?.();
  const out = [];
  for (const m of activityPosts.splice(0)) {
    const decoded = typeof m === "string" ? JSON.parse(m) : m;
    out.push(...(decoded?.events || []));
  }
  return out;
};

// 1) play -> loadstart (WHATWG/WebKit task order with paused=false) preserves active playback span;
//    subsequent paused loadstart (paused=true) and emptied still reset state cleanly.
const a1 = new FakeElement("AUDIO", { id: "a1", src: "https://chuguo-cos.koocdn.com/ielts/s1.mp3" }, bodyEl);
dispatch(a1, "play", { currentTime: 0, paused: false, playbackRate: 1.25 });
dispatch(a1, "loadstart", { currentTime: 0, paused: false, playbackRate: 1.25 });
dispatch(a1, "timeupdate", { currentTime: 18, paused: false, playbackRate: 1.25 });
dispatch(a1, "pause", { currentTime: 18, paused: true, playbackRate: 1.25 });
// Now reload same element while paused: loadstart with paused=true must reset prior position
dispatch(a1, "loadstart", { currentTime: 0, paused: true, playbackRate: 1.25 });
dispatch(a1, "seeking", { currentTime: 9, paused: true, playbackRate: 1.25 });
dispatch(a1, "seeked", { currentTime: 9, paused: true, playbackRate: 1.25 });
// Active playback interrupted by loadstart with a genuinely different src must reset
dispatch(a1, "play", { currentTime: 9, paused: false, playbackRate: 1.25 });
dispatch(a1, "loadstart", {
  currentTime: 0,
  paused: false,
  src: "https://chuguo-cos.koocdn.com/ielts/s2.mp3",
  currentSrc: "https://chuguo-cos.koocdn.com/ielts/s2.mp3",
});
dispatch(a1, "pause", { currentTime: 5, paused: true });
const s1Events = drain();

// 2) <audio><source> delayed currentSrc resolution ("" at play, resolved at timeupdate/pause)
const a2 = new FakeElement("AUDIO", { id: "a2" }, bodyEl);
a2.src = "";
a2.currentSrc = "";
dispatch(a2, "play", { currentTime: 0, paused: false, playbackRate: 1.0 });
dispatch(a2, "loadstart", { currentTime: 0, paused: false, playbackRate: 1.0 });
dispatch(a2, "timeupdate", {
  currentTime: 14,
  paused: false,
  currentSrc: "https://chuguo-cos.koocdn.com/ielts/child-source.mp3",
});
dispatch(a2, "pause", { currentTime: 22, paused: true });
const s2Events = drain();

// Also test delayed resolution arriving directly on pause without an intervening timeupdate
const a2b = new FakeElement("AUDIO", { id: "a2b" }, bodyEl);
a2b.src = "";
a2b.currentSrc = "";
dispatch(a2b, "play", { currentTime: 0, paused: false, playbackRate: 1.0 });
dispatch(a2b, "pause", {
  currentTime: 11,
  paused: true,
  currentSrc: "https://chuguo-cos.koocdn.com/ielts/child-source-direct.mp3",
});
const s2bEvents = drain();

// 3) Hot-path perf on populated currentSrc/src: zero getAttribute, zero DOM/style scans, zero URL parsing on steady-state timeupdate & seeking
const a3 = new FakeElement("AUDIO", { id: "a3", src: "https://chuguo-cos.koocdn.com/ielts/hot.mp3" }, bodyEl);
dispatch(a3, "play", { currentTime: 0, paused: false });
drain();
resetCounts();
for (let i = 1; i <= 20; i += 1) {
  dispatch(a3, "timeupdate", { currentTime: i * 0.25, paused: false });
}
for (let i = 1; i <= 5; i += 1) {
  dispatch(a3, "seeking", { currentTime: 20 + i, paused: false });
}
const hotCounts = { ...counts };
dispatch(a3, "seeked", { currentTime: 25, paused: false });
drain();

// 4) seeking + blocked seeked (while .dxlogin-root is visible) must NOT wedge subsequent timeupdate/playback once overlay closes
const a4 = new FakeElement("AUDIO", { id: "a4", src: "https://chuguo-cos.koocdn.com/ielts/wedge.mp3" }, bodyEl);
dispatch(a4, "play", { currentTime: 0, paused: false });
dispatch(a4, "timeupdate", { currentTime: 15, paused: false });
drain();
// Show dxlogin overlay and advance past dxlogin cache TTL so isActivityBlockedNow() sees it
dxEl.__computedDisplay = "block";
nowMs += 3000;
dispatch(a4, "seeking", { currentTime: 120, paused: false });
dispatch(a4, "seeked", { currentTime: 120, paused: false });
const blockedEvents = drain();
// Hide dxlogin overlay and advance past TTL
dxEl.__computedDisplay = "none";
nowMs += 3000;
dispatch(a4, "timeupdate", { currentTime: 125, paused: false });
dispatch(a4, "pause", { currentTime: 130, paused: true });
// Paused scrub after overlay close should start from 125/130 (proving timeupdate was NOT wedged at 15)
dispatch(a4, "timeupdate", { currentTime: 135, paused: true });
dispatch(a4, "seeking", { currentTime: 150, paused: true });
dispatch(a4, "seeked", { currentTime: 150, paused: true });
const postUnblockEvents = drain();

process.stdout.write(JSON.stringify({
  s1Events: s1Events.map((e) => e.payload),
  s2Events: s2Events.map((e) => e.payload),
  s2bEvents: s2bEvents.map((e) => e.payload),
  hotCounts,
  blockedEvents,
  postUnblockEvents: postUnblockEvents.map((e) => e.payload),
}));
"""
        res = subprocess.run([node_bin, "-e", probe, str(BRIDGE_JS)], capture_output=True, text=True, timeout=15.0)
        assert res.returncode == 0, res.stderr
        out = json.loads(res.stdout)

        # 1) play -> loadstart preserved active span; paused loadstart and src-change loadstart reset cleanly
        s1 = out["s1Events"]
        assert [p["action"] for p in s1] == ["play", "pause", "seeked", "play", "pause"]
        assert s1[1]["was_playing"] is True
        assert s1[1]["start_sec"] == 0 and s1[1]["end_sec"] == 18 and s1[1]["playback_rate"] == 1.25
        assert s1[2]["start_sec"] == 0 and s1[2]["end_sec"] == 9 and s1[2]["was_playing"] is False
        assert s1[4]["was_playing"] is False and s1[4]["start_sec"] == 0 and s1[4]["end_sec"] == 5
        assert s1[4]["src_hash"] and s1[4]["src_hash"] != s1[0]["src_hash"]

        # 2) <audio><source> delayed currentSrc resolution never drops the active span
        s2 = out["s2Events"]
        assert [p["action"] for p in s2] == ["play", "pause"]
        assert s2[0]["src_hash"] == ""
        assert s2[1]["was_playing"] is True
        assert s2[1]["start_sec"] == 0 and s2[1]["end_sec"] == 22
        assert s2[1]["src_hash"] != ""

        s2b = out["s2bEvents"]
        assert [p["action"] for p in s2b] == ["play", "pause"]
        assert s2b[1]["was_playing"] is True
        assert s2b[1]["start_sec"] == 0 and s2b[1]["end_sec"] == 11
        assert s2b[1]["src_hash"] != ""

        # 3) Zero DOM/style/getAttribute/URL-parse churn on steady-state timeupdate & seeking
        assert out["hotCounts"] == {"qsa": 0, "computedStyle": 0, "getAttribute": 0, "urlParse": 0}

        # 4) Blocked seeked emitted zero events and did not wedge timeupdate or fabricate pre-overlay spans
        assert out["blockedEvents"] == []
        post = out["postUnblockEvents"]
        assert [p["action"] for p in post] == ["pause", "seeked"]
        assert post[0]["was_playing"] is True
        assert post[0]["start_sec"] == 120 and post[0]["end_sec"] == 130
        assert post[1]["was_playing"] is False
        assert post[1]["start_sec"] == 135 and post[1]["end_sec"] == 150

    def test_web_route_preserves_query_params_strips_sensitive_and_flushes_pending_drafts(self) -> None:
        html = '<html><body><input id="titleNum1" type="text" /></body></html>'
        out = _run_activity(
            page_url="https://liuxue.koolearn.com/ielts/speak/answer?id=4179&questionNo=1",
            html=html,
            actions=[
                {"type": "setInputValue", "selector": "#titleNum1", "value": "pending_before_nav", "events": ["input"]},
                # Speaking query-only replaceState must still emit web_route with full query params!
                {"type": "replaceState", "url": "/ielts/speak/answer?id=4179&test=998877&questionNo=2&token=LEAK_ME"},
                {"type": "pushState", "url": "/ielts/read/answer/?id=4220&part=2&tab=passage&ticket=SECRET_T"},
                {"type": "hashchange", "hash": "#q14"},
                {"type": "popstate", "url": "/ielts/read/answer/?id=4220&part=1&tab=questions"},
            ],
        )
        raw_dump = json.dumps([m["message"] for m in out["practiceActivityMessages"]], ensure_ascii=False)
        assert "LEAK_ME" not in raw_dump
        assert "SECRET_T" not in raw_dump

        # Pending debounced input was flushed on route leave before URL changed
        commits = _events_of_kind(out, "web_input_commit")
        assert len(commits) == 1
        assert commits[0]["payload"]["value"] == "pending_before_nav"
        assert commits[0]["payload"]["trigger"] == "route_leave"
        assert "questionNo=1" in commits[0]["route_url"]

        routes = _events_of_kind(out, "web_route")
        assert len(routes) == 4
        assert [r["payload"]["trigger"] for r in routes] == ["replaceState", "pushState", "hashchange", "popstate"]
        assert "questionNo=2" in routes[0]["route_url"] and "test=998877" in routes[0]["route_url"]
        assert "part=2" in routes[1]["route_url"] and "tab=passage" in routes[1]["route_url"]
        assert routes[2]["route_url"].endswith("#q14")
        assert "part=1" in routes[3]["route_url"] and "tab=questions" in routes[3]["route_url"]


class TestActivityBatchingFlushAndZeroRegression:
    def test_batching_threshold_10_timer_1500ms_and_immediate_lifecycle_flushes(self) -> None:
        buttons = "".join(f'<button id="b{i}" type="button">Btn {i}</button>' for i in range(12))
        html = f"<html><body>{buttons}</body></html>"

        # 9 clicks stay queued until 1500ms; 10th click flushes immediately!
        actions: list[dict[str, Any]] = []
        for i in range(9):
            actions.append({"type": "click", "selector": f"#b{i}"})
        actions.append({"type": "checkpoint", "name": "after_9_clicks"})
        actions.append({"type": "click", "selector": "#b9"})
        actions.append({"type": "checkpoint", "name": "after_10_clicks"})
        # 1 more click waits until 1500ms timer
        actions.append({"type": "click", "selector": "#b10"})
        actions.append({"type": "advance", "ms": 1000})
        actions.append({"type": "checkpoint", "name": "before_1500ms_timer"})
        actions.append({"type": "advance", "ms": 600})
        actions.append({"type": "checkpoint", "name": "after_1500ms_timer"})
        # Immediate flush on visibilitychange(hidden) and beforeunload
        actions.append({"type": "click", "selector": "#b11"})
        actions.append({"type": "setVisibility", "state": "hidden"})
        actions.append({"type": "checkpoint", "name": "after_hidden"})
        actions.append({"type": "setVisibility", "state": "visible"})
        actions.append({"type": "advance", "ms": 200})
        actions.append({"type": "click", "selector": "#b0"})
        actions.append({"type": "beforeunload"})
        actions.append({"type": "checkpoint", "name": "after_beforeunload"})

        out = _run_activity(html=html, actions=actions)
        cp = out["checkpoints"]
        assert cp["after_9_clicks"]["practiceActivityPostCount"] == 0
        assert cp["after_10_clicks"]["practiceActivityPostCount"] == 1
        assert cp["after_10_clicks"]["practiceActivityEventCount"] == 10
        assert cp["before_1500ms_timer"]["practiceActivityPostCount"] == 1
        assert cp["after_1500ms_timer"]["practiceActivityPostCount"] == 2
        assert cp["after_hidden"]["practiceActivityPostCount"] == 3
        assert cp["after_beforeunload"]["practiceActivityPostCount"] == 4
        assert out["activeTimers"] == 0
        assert out["intervalDelays"] == []

    def test_large_cjk_draft_and_mock_report_and_host_sync_route_respect_64kb_and_32_event_caps(self) -> None:
        # 25000 CJK chars is ~75 KB UTF-8 (> 64 KB IPC cap), so single-event budget fitting must cap <= 64 KB.
        cjk_essay = "这是一段用于测试字节大小上限的雅思写作草稿内容。" * 1200
        out = _run_activity(
            page_url="https://liuxue.koolearn.com/ielts/write/answer/?id=7001&taskType=2",
            html='<html><body><textarea id="ta"></textarea></body></html>',
            actions=[
                {"type": "setInputValue", "selector": "#ta", "value": cjk_essay, "events": ["input", "blur"]},
                {
                    "type": "fetch",
                    "url": "/chuguoapi/ielts/mockTest/getMockReport?resultId=55123",
                    "responseBody": {"code": 0, "data": {"reportId": 55123, "paperName": "剑18 模考1"}},
                },
                {
                    "type": "hostKvoNavigate",
                    "url": "https://liuxue.koolearn.com/ielts/write/answer/?id=7001&taskType=2&part=2&token=HIDDEN_TOK",
                },
                {"type": "pagehide"},
            ],
        )
        assert out["uncaughtErrors"] == []
        for post in out["practiceActivityMessages"]:
            assert post["byteLength"] <= 64 * 1024
            assert len(post["message"]["events"]) <= 32
        payload_dump = json.dumps([m["message"] for m in out["practiceActivityMessages"]], ensure_ascii=False)
        assert "HIDDEN_TOK" not in payload_dump
        submits = _events_of_kind(out, "web_submit")
        assert any(s["payload"]["endpoint"] == "getMockReport" and s["payload"]["is_formal"] is True for s in submits)
        routes = _events_of_kind(out, "web_route")
        assert any(r["payload"]["trigger"] == "host_sync" and "part=2" in r["route_url"] for r in routes)
        snaps = _events_of_kind(out, "web_draft_snapshot")
        assert len(snaps) == 1 and len(snaps[0]["payload"]["essay_text"]) >= 256

    def test_zero_regression_parity_between_activity_enabled_and_disabled_for_auto_capture(self) -> None:
        html = (
            "<html><head><title>剑18 Test 1 阅读解析</title></head><body>"
            '<h1>剑18 Test 1</h1><button id="qBtn" class="style_btn__1a">Review Q1</button>'
            "</body></html>"
        )
        shared_actions = [
            {"type": "click", "selector": "#qBtn"},
            {
                "type": "fetch",
                "url": "/chuguoapi/ielts/question/getQuestionData?paperId=281",
                "responseBody": {"code": 0, "data": {"paperId": 281, "paperName": "剑18 Test 1"}},
            },
            {
                "type": "xhr",
                "url": "/chuguoapi/ielts/study/getTestResultInfoByResultId?testResultId=7742",
                "responseBody": {"code": 0, "data": {"testResultId": 7742, "paperName": "剑18 Test 1", "correctCount": 31}},
            },
            {"type": "advance", "ms": 1200},
        ]
        without_activity = _run_activity(
            page_url="https://liuxue.koolearn.com/ielts/read/result/?testResultId=7742",
            html=html,
            actions=shared_actions,
            enable_activity=False,
            enable_auto_capture=True,
        )
        with_activity = _run_activity(
            page_url="https://liuxue.koolearn.com/ielts/read/result/?testResultId=7742",
            html=html,
            actions=shared_actions,
            enable_activity=True,
            enable_auto_capture=True,
        )
        assert len(without_activity["autoCaptureCaptures"]) == 1
        assert len(with_activity["autoCaptureCaptures"]) == 1
        assert (
            with_activity["autoCaptureCaptures"][0]["message"]["source_fingerprint"]
            == without_activity["autoCaptureCaptures"][0]["message"]["source_fingerprint"]
        )
        assert with_activity["cachedUrls"] == without_activity["cachedUrls"]
        assert with_activity["pinnedUrls"] == without_activity["pinnedUrls"]
        assert with_activity["uncaughtErrors"] == []
        # Activity captured both the click and the result fetch
        kinds = [e["kind"] for e in _all_events(with_activity)]
        assert "web_click" in kinds and "web_submit" in kinds

    def test_single_pass_flush_reuses_text_encoder_posts_json_strings_and_handles_post_errors(self) -> None:
        node_bin = shutil.which("node")
        assert node_bin is not None
        probe = r"""
const fs = require("fs");
const vm = require("vm");
const bridgeSrc = fs.readFileSync(process.argv[1], "utf8");

let textEncoderConstructs = 0;
let textEncoderEncodes = 0;
let stringifyCalls = 0;
let shouldThrowOnPost = false;
const rawPosts = [];
const winListeners = new Map();

class CountingTextEncoder extends TextEncoder {
  constructor(...args) {
    super(...args);
    textEncoderConstructs += 1;
  }
  encode(str) {
    textEncoderEncodes += 1;
    return super.encode(str);
  }
}

const href = "https://liuxue.koolearn.com/ielts/write/answer/?id=7001&taskType=2";
const bodyEl = { nodeType: 1, tagName: "BODY", isConnected: true, children: [], parentElement: null, getAttribute: () => null };
const btns = Array.from({ length: 5 }, (_, i) => ({
  nodeType: 1, tagName: "BUTTON", id: `b${i}`, className: "style_btn__a1",
  textContent: `Btn ${i}`, isConnected: true, parentElement: bodyEl,
  getAttribute: (k) => (k === "id" ? `b${i}` : k === "class" ? "style_btn__a1" : null),
}));
const textarea = {
  nodeType: 1, tagName: "TEXTAREA", id: "essayArea", className: "style_editor__a1",
  value: "Urban transport investment strengthens cities. ".repeat(700),
  isConnected: true, parentElement: bodyEl,
  getAttribute: (k) => (k === "id" ? "essayArea" : k === "class" ? "style_editor__a1" : null),
};
const doc = {
  URL: href, readyState: "complete", title: "Writing Task 2",
  body: bodyEl, documentElement: { nodeType: 1, tagName: "HTML", isConnected: true },
  querySelectorAll: () => [], querySelector: () => null, addEventListener() {}, removeEventListener() {},
};
const win = {
  location: { href },
  fetch: async () => ({ url: href, status: 200, headers: { get: () => "application/json" }, clone: () => ({ text: async () => "{}" }) }),
  XMLHttpRequest: function() {},
  history: { pushState() {}, replaceState() {} },
  webkit: {
    messageHandlers: {
      ieltsWorkbenchPracticeActivity: {
        postMessage(msg) {
          if (shouldThrowOnPost) throw new Error("post_boom");
          rawPosts.push(msg);
        },
      },
    },
  },
  addEventListener(type, fn) { (winListeners.get(type) || winListeners.set(type, []).get(type)).push(fn); },
  removeEventListener() {},
  dispatchEvent(evt) { for (const fn of winListeners.get(evt.type) || []) fn(evt); },
  document: doc,
};
win.XMLHttpRequest.prototype.open = function() {};
win.XMLHttpRequest.prototype.send = function() {};
win.self = win; win.top = win;

const ctx = vm.createContext({
  window: win, document: doc, URL, URLSearchParams, TextEncoder: CountingTextEncoder,
  setTimeout: () => 1, clearTimeout: () => {}, console,
  __onStringify: () => { stringifyCalls += 1; },
});
vm.runInContext(`
  const __origStringify = JSON.stringify;
  JSON.stringify = function(...args) {
    __onStringify();
    return __origStringify.apply(this, args);
  };
`, ctx);
vm.runInContext(bridgeSrc, ctx);

const initEncoders = textEncoderConstructs;
for (const btn of btns) {
  win.dispatchEvent({ type: "click", target: btn, isTrusted: true, composedPath: () => [btn] });
}
win.dispatchEvent({ type: "input", target: textarea, isTrusted: true, isComposing: false });
win.dispatchEvent({ type: "blur", target: textarea, isTrusted: true });

textEncoderConstructs = 0;
textEncoderEncodes = 0;
stringifyCalls = 0;
const sentCount = win.__ieltsWorkbenchBridge.flushPracticeActivity();
const flushEncoderConstructs = textEncoderConstructs;
const flushEncoderEncodes = textEncoderEncodes;
const flushStringifyCalls = stringifyCalls;

const firstPost = rawPosts[0];
const parsed = typeof firstPost === "string" ? JSON.parse(firstPost) : null;
const canonicalRoundTrip = parsed ? JSON.stringify(parsed) : null;

// Verify postMessage failure still records ipc_practice_activity bridge error
shouldThrowOnPost = true;
win.dispatchEvent({ type: "click", target: btns[0], isTrusted: true, composedPath: () => [btns[0]] });
win.__ieltsWorkbenchBridge.flushPracticeActivity();
const diag = win.__ieltsWorkbenchBridge.capture();

process.stdout.write(JSON.stringify({
  initEncoders,
  flushEncoderConstructs,
  flushEncoderEncodes,
  flushStringifyCalls,
  sentCount,
  postType: typeof firstPost,
  eventCount: parsed?.events?.length ?? 0,
  exactJsonMatch: firstPost === canonicalRoundTrip,
  errorStages: (diag.bridge_telemetry?.recent_errors || []).map((e) => e.stage),
}));
"""
        res = subprocess.run([node_bin, "-e", probe, str(BRIDGE_JS)], capture_output=True, text=True, timeout=15.0)
        assert res.returncode == 0, res.stderr
        out = json.loads(res.stdout)
        assert out["initEncoders"] == 1
        assert out["flushEncoderConstructs"] == 0
        assert out["sentCount"] == 1
        assert out["postType"] == "string"
        assert out["eventCount"] == 6
        assert out["flushStringifyCalls"] == 6
        assert out["flushEncoderEncodes"] == 6
        assert out["exactJsonMatch"] is True
        assert "ipc_practice_activity" in out["errorStages"]
