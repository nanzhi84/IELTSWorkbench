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
                {"type": "dispatchMediaEvent", "selector": "#listenAudio", "event": "seeking", "currentTime": 45.0, "playbackRate": 1.25},
                {"type": "dispatchMediaEvent", "selector": "#listenAudio", "event": "seeked", "currentTime": 45.0, "playbackRate": 1.25},
                {"type": "dispatchMediaEvent", "selector": "#listenAudio", "event": "pause", "currentTime": 68.5, "playbackRate": 1.25},
                # Detached new window.Audio() instance
                {"type": "newAudio", "name": "promptAudio", "url": "https://chuguo-cos.koocdn.com/ielts/q1.mp3", "duration": 18.0},
                {"type": "dispatchMediaEvent", "audioName": "promptAudio", "event": "play", "currentTime": 0},
                {"type": "dispatchMediaEvent", "audioName": "promptAudio", "event": "ended", "currentTime": 18.0},
                {"type": "advance", "ms": 2000},
            ],
        )
        audio_events = _events_of_kind(out, "web_audio")
        assert [e["payload"]["action"] for e in audio_events] == ["play", "ratechange", "seeking", "seeked", "pause", "play", "ended"]
        # Pause span reflects post-seek play start (45.0) -> pause (68.5)
        assert audio_events[4]["payload"]["start_sec"] == 45.0
        assert audio_events[4]["payload"]["end_sec"] == 68.5
        assert audio_events[4]["payload"]["duration_sec"] == 320
        assert audio_events[4]["payload"]["playback_rate"] == 1.25
        assert len(audio_events[4]["payload"]["src_hash"]) == 16
        # Detached audio ended span 0 -> 18
        assert audio_events[6]["target"]["tag"] == "audio"
        assert audio_events[6]["payload"]["start_sec"] == 0
        assert audio_events[6]["payload"]["end_sec"] == 18.0
        assert "SIGNED_SECRET" not in json.dumps(audio_events)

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


class TestBridgeTraceCorrelationAndErrorTelemetry:
    def test_route_scoped_trace_id_shared_across_activity_and_auto_capture_and_rotates(self) -> None:
        import re

        trace_re = re.compile(r"^tr_[0-9a-f]{16}$")
        html = (
            "<html><head><title>剑18 Test 1 阅读解析</title></head><body>"
            '<h1>剑18 Test 1</h1><button id="qBtn" class="style_btn__1a">Review Q1</button>'
            "</body></html>"
        )
        out = _run_activity(
            page_url="https://liuxue.koolearn.com/ielts/read/result/?testResultId=7742",
            html=html,
            enable_activity=True,
            enable_auto_capture=True,
            actions=[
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
                {
                    "type": "pushState",
                    "url": "https://liuxue.koolearn.com/ielts/read/result/?testResultId=7743",
                },
                {"type": "click", "selector": "#qBtn"},
                {"type": "advance", "ms": 2000},
            ],
        )
        assert out["uncaughtErrors"] == []
        assert len(out["autoCaptureCaptures"]) >= 1
        cap_trace = out["autoCaptureCaptures"][0]["message"]["bridge_telemetry"].get("trace_id", "")
        assert trace_re.match(cap_trace), f"Invalid capture trace_id: {cap_trace!r}"

        clicks = _events_of_kind(out, "web_click")
        assert len(clicks) == 2
        assert clicks[0]["trace_id"] == cap_trace
        assert trace_re.match(clicks[1]["trace_id"]), f"Invalid rotated trace_id: {clicks[1]['trace_id']!r}"
        assert clicks[1]["trace_id"] != cap_trace

    def test_bridge_error_flushes_before_route_reset_with_redaction_and_old_trace_id(self) -> None:
        node_bin = shutil.which("node")
        assert node_bin is not None
        probe = r"""
const fs = require("fs");
const vm = require("vm");
const bridgeSrc = fs.readFileSync(process.argv[1], "utf8");

const posts = [];
const winListeners = new Map();
let curHref = "https://liuxue.koolearn.com/ielts/read/answer/?id=4220";
const win = {
  location: { get href() { return curHref; }, set href(v) { curHref = v; } },
  fetch: async () => ({ url: curHref, status: 200, headers: { get: () => "application/json" }, clone: () => ({ text: async () => "{}" }) }),
  XMLHttpRequest: function XHR() {},
  history: {
    pushState(_s, _t, u) { curHref = new URL(u, curHref).href; },
    replaceState(_s, _t, u) { curHref = new URL(u, curHref).href; },
  },
  webkit: { messageHandlers: { ieltsWorkbenchPracticeActivity: { postMessage: (m) => posts.push(JSON.parse(JSON.stringify(m))) } } },
  addEventListener(type, fn) { (winListeners.get(type) || winListeners.set(type, []).get(type)).push(fn); },
  removeEventListener() {},
  dispatchEvent(evt) { for (const fn of winListeners.get(evt.type) || []) fn(evt); },
  document: { URL: curHref, readyState: "complete", title: "", querySelectorAll: () => [], querySelector: () => null, addEventListener() {} },
};
win.XMLHttpRequest.prototype.open = function() {};
win.XMLHttpRequest.prototype.send = function() {};
win.self = win;
win.top = win;
const ctx = vm.createContext({
  window: win, document: win.document, URL, URLSearchParams, TextEncoder, setTimeout, clearTimeout, console,
});
vm.runInContext(bridgeSrc, ctx);

const traceBefore = win.__ieltsWorkbenchBridge.capture().bridge_telemetry.trace_id;
// Trigger a bridge-related global error carrying a secret token.
win.dispatchEvent({
  type: "error",
  filename: "KoolearnCaptureBridge.js",
  message: "wrappedFetch failed token=SECRET_BRIDGE_TOK_99",
  error: new Error("wrappedFetch failed token=SECRET_BRIDGE_TOK_99"),
});
// Transition route: must flush pending errors before resetRouteBridgeDiagnostics clears them.
win.history.pushState({}, "", "/ielts/read/answer/?id=4221");
const capAfter = win.__ieltsWorkbenchBridge.capture();
process.stdout.write(JSON.stringify({
  traceBefore,
  traceAfter: capAfter.bridge_telemetry.trace_id,
  recentAfter: capAfter.bridge_telemetry.recent_errors,
  posts,
}));
"""
        res = subprocess.run([node_bin, "-e", probe, str(BRIDGE_JS)], capture_output=True, text=True, timeout=15.0)
        assert res.returncode == 0, res.stderr
        out = json.loads(res.stdout)
        assert out["traceBefore"].startswith("tr_") and len(out["traceBefore"]) == 19
        assert out["traceAfter"].startswith("tr_") and len(out["traceAfter"]) == 19
        assert out["traceBefore"] != out["traceAfter"]
        assert out["recentAfter"] == []

        all_evs = [ev for p in out["posts"] for ev in p.get("events", [])]
        bridge_errs = [ev for ev in all_evs if ev.get("kind") == "bridge_error"]
        assert len(bridge_errs) >= 1
        assert bridge_errs[0]["trace_id"] == out["traceBefore"]
        assert "SECRET_BRIDGE_TOK_99" not in json.dumps(bridge_errs)

    def test_postmessage_retry_cap_queue_overflow_and_missing_handler_drop_counters(self) -> None:
        node_bin = shutil.which("node")
        assert node_bin is not None
        probe = r"""
const fs = require("fs");
const vm = require("vm");
const bridgeSrc = fs.readFileSync(process.argv[1], "utf8");

function makeEnv(postMessageImpl) {
  const timers = new Map();
  let nextTid = 1;
  let nowMs = 1796700000000;
  const winListeners = new Map();
  let curHref = "https://liuxue.koolearn.com/ielts/read/answer/?id=4220";
  const makeBtn = (id) => ({
    nodeType: 1, tagName: "BUTTON", id, className: "style_btn__abc",
    textContent: id, isConnected: true, parentElement: null,
    getAttribute: () => null, closest: function() { return this; },
  });
  const win = {
    location: { get href() { return curHref; } },
    fetch: async () => ({ url: curHref, status: 200, headers: { get: () => "application/json" }, clone: () => ({ text: async () => "{}" }) }),
    XMLHttpRequest: function XHR() {},
    history: { pushState() {}, replaceState() {} },
    webkit: { messageHandlers: { ieltsWorkbenchPracticeActivity: { postMessage: postMessageImpl } } },
    addEventListener(type, fn) { (winListeners.get(type) || winListeners.set(type, []).get(type)).push(fn); },
    removeEventListener() {},
    dispatchEvent(evt) { for (const fn of winListeners.get(evt.type) || []) fn(evt); },
    document: { URL: curHref, readyState: "complete", title: "", querySelectorAll: () => [], querySelector: () => null, addEventListener() {} },
  };
  win.XMLHttpRequest.prototype.open = function() {};
  win.XMLHttpRequest.prototype.send = function() {};
  win.self = win;
  win.top = win;
  const FakeDate = class extends Date { static now() { return nowMs; } };
  const ctx = vm.createContext({
    window: win, document: win.document, URL, URLSearchParams, TextEncoder, Date: FakeDate, console,
    setTimeout(fn, delay) { const id = nextTid++; timers.set(id, { fn, due: nowMs + (delay || 0) }); return id; },
    clearTimeout(id) { timers.delete(id); },
  });
  vm.runInContext(bridgeSrc, ctx);
  const click = (id) => { nowMs += 200; win.dispatchEvent({ type: "click", target: makeBtn(id), isTrusted: true }); };
  const advance = (ms) => {
    const target = nowMs + ms;
    for (let guard = 0; guard < 100; guard += 1) {
      let earliest = null;
      for (const [id, t] of timers.entries()) {
        if (t.due <= target && (!earliest || t.due < earliest.due)) earliest = { id, ...t };
      }
      if (!earliest) break;
      timers.delete(earliest.id);
      nowMs = earliest.due;
      earliest.fn();
    }
    nowMs = target;
  };
  return { win, click, advance, activeTimerCount: () => timers.size };
}

// Case A: transient failure twice, then succeeds on retry #2 -> chunk delivered + drop stats reported.
let attemptsA = 0;
const deliveredA = [];
const envA = makeEnv((msg) => {
  attemptsA += 1;
  if (attemptsA <= 2) throw new Error("transient_ipc_err");
  deliveredA.push(JSON.parse(JSON.stringify(msg)));
});
envA.click("btn_a1");
envA.advance(1600); // attempt 1 fails -> requeued (retry 1)
envA.advance(1600); // attempt 2 fails -> requeued (retry 2)
envA.advance(1600); // attempt 3 succeeds!

// Case B: permanent failure -> stops after ACTIVITY_MAX_CHUNK_RETRIES (2 retries = 3 attempts), no infinite loop.
let attemptsB = 0;
const envB = makeEnv(() => { attemptsB += 1; throw new Error("permanent_ipc_err"); });
envB.click("btn_b1");
envB.advance(1600); // attempt 1
envB.advance(1600); // attempt 2
envB.advance(1600); // attempt 3 -> retry_exhausted!
envB.advance(10000); // should NOT trigger any further attempts!
const diagB = envB.win.__ieltsWorkbenchBridge.capture().bridge_telemetry.diagnostics;

// Case C: overflow past 128 events while flush is in flight and postMessage fails, then recover -> dropped_overflow > 0 reported.
let failC = true;
let injectedBurstC = false;
const deliveredC = [];
let envC;
envC = makeEnv((msg) => {
  if (failC) {
    if (!injectedBurstC) {
      injectedBurstC = true;
      for (let i = 0; i < 135; i += 1) envC.click(`btn_c_${i}`);
    }
    throw new Error("ipc_down");
  }
  deliveredC.push(JSON.parse(JSON.stringify(msg)));
});
envC.click("btn_c_seed");
envC.advance(1600);
const diagCOverflow = envC.win.__ieltsWorkbenchBridge.capture().bridge_telemetry.diagnostics;
failC = false;
envC.win.__ieltsWorkbenchBridge.flushPracticeActivity();

// Case D: missing handler retains handler_missing drop counter.
const envD = makeEnv(() => {});
envD.click("btn_d1");
envD.click("btn_d2");
delete envD.win.webkit.messageHandlers.ieltsWorkbenchPracticeActivity;
envD.win.__ieltsWorkbenchBridge.flushPracticeActivity();
const diagD = envD.win.__ieltsWorkbenchBridge.capture().bridge_telemetry.diagnostics;

process.stdout.write(JSON.stringify({
  attemptsA,
  deliveredA,
  attemptsB,
  activeTimersB: envB.activeTimerCount(),
  diagB,
  diagCOverflow,
  deliveredC,
  diagD,
}));
"""
        res = subprocess.run([node_bin, "-e", probe, str(BRIDGE_JS)], capture_output=True, text=True, timeout=15.0)
        assert res.returncode == 0, res.stderr
        out = json.loads(res.stdout)

        # Case A assertions
        assert out["attemptsA"] == 3
        evs_a = [ev for m in out["deliveredA"] for ev in m["events"]]
        assert any(ev["kind"] == "web_click" and ev["target"]["id"] == "btn_a1" for ev in evs_a)
        err_a = [ev for ev in evs_a if ev["kind"] == "bridge_error"]
        assert len(err_a) >= 1
        assert err_a[0]["payload"]["post_failures"] >= 2
        assert err_a[0]["payload"]["requeued_chunks"] >= 2

        # Case B assertions (bounded retry, zero infinite loop)
        assert out["attemptsB"] == 3
        assert out["activeTimersB"] == 0
        assert out["diagB"]["dropped_retry_exhausted"] >= 1
        assert out["diagB"]["post_failures"] == 3

        # Case C assertions (overflow past 128 bounded & reported)
        assert out["diagCOverflow"]["dropped_overflow"] > 0
        evs_c = [ev for m in out["deliveredC"] for ev in m["events"]]
        err_c = [ev for ev in evs_c if ev["kind"] == "bridge_error"]
        assert any(ev["payload"]["dropped_overflow"] > 0 for ev in err_c)

        # Case D assertions (missing handler retains drop count)
        assert out["diagD"]["dropped_handler_missing"] >= 2

