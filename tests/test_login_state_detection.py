"""Comprehensive unit tests for Koolearn Practice login-state detection."""

from __future__ import annotations

import json
import re
from typing import Any

from conftest import APP_SOURCES, VIEWS_DIR, WEBVIEW_SWIFT, run_bridge_harness
from test_design_system_lint import strip_swift_comments_and_strings

PRACTICE_VIEW_SWIFT = VIEWS_DIR / "Practice" / "PracticeStudioView.swift"
REVIEW_VIEW_SWIFT = VIEWS_DIR / "Review" / "ReviewView.swift"
LISTENING_REVIEW_SWIFT = VIEWS_DIR / "Review" / "ListeningReviewView.swift"
READING_REVIEW_SWIFT = VIEWS_DIR / "Review" / "ReadingReviewView.swift"
QUESTION_GROUP_SECTION_SWIFT = VIEWS_DIR / "Review" / "Components" / "QuestionGroupSection.swift"
REVIEW_HELPERS_SWIFT = VIEWS_DIR / "Review" / "ReviewHelpers.swift"
MAIN_WINDOW_SWIFT = APP_SOURCES / "App" / "MainWindowView.swift"
WORKBENCH_CONTROLLER_SWIFT = APP_SOURCES / "App" / "WorkbenchController.swift"
LISTEN_PRACTICE_URL = "https://liuxue.koolearn.com/ielts/practice/listen/"


def _run_login_harness(
    *,
    page_url: str = LISTEN_PRACTICE_URL,
    html: str,
    actions: list[dict[str, Any]] | None = None,
    pure_mode: bool = True,
    visibility_state: str = "visible",
    computed_hidden_selector: str | None = None,
) -> dict[str, Any]:
    payload: dict[str, Any] = {
        "pageUrl": page_url,
        "html": html,
        "actions": actions or [],
        "pureMode": pure_mode,
        "visibilityState": visibility_state,
        "enableLoginHandler": True,
        "enableAutoCaptureHandler": False,
        "enableMediaHandler": False,
        "enableMutationObserver": True,
        "emulatePurifierHidden": True,
        "startMs": 1000,
    }
    if computed_hidden_selector:
        payload["computedHiddenSelector"] = computed_hidden_selector
    out = run_bridge_harness(payload, timeout=15.0)
    out["timeoutDelays"] = [d["delay"] for d in out["timeoutDelays"]]
    out["intervalDelays"] = [d["delay"] for d in out["intervalDelays"]]
    return out


def _cp(name: str) -> dict[str, Any]:
    return {"type": "checkpoint", "name": name}


def _fetch(url: str, body: Any, **kw: Any) -> dict[str, Any]:
    return {"type": "fetch", "url": url, "body": body, **kw}


def _xhr(url: str, body: Any, **kw: Any) -> dict[str, Any]:
    return {"type": "xhr", "url": url, "body": body, **kw}


def _mut(html: str, added_class: str, **kw: Any) -> dict[str, Any]:
    return {"type": "mutateHtml", "html": html, "addedClass": added_class, **kw}


SSR_PRACTICE_HTML = (
    '<div class="style_header-wrap__Wdsd5"><div class="style_login-box__wP3Bh"><div class="style_placeholder__8Yeij"></div></div></div>'
    '<div class="style_home-wrapper-right__abc12"><div class="style_user-panel__ZBg3n style_user-panel-logout__asTUS">'
    '<div class="style_user-login__nUThr"><button class="ant-btn user-login-btn">立即登录</button></div></div></div>'
)
HYDRATED_PRACTICE_LOGGED_IN_HTML = (
    '<div class="style_header-wrap__Wdsd5"><div class="style_login-box__wP3Bh"><div class="style_personal-center__k91Az">'
    '<div class="style_personal-info__p22Bc"><a href="/ielts/account/userinfo/">个人中心</a><a>退出登录</a></div></div></div></div>'
    '<div class="style_home-wrapper-right__abc12"><div class="style_user-panel__ZBg3n style_user-panel-login__Xy901">'
    '<div class="style_user-header-name__ooNjo"><span>Alice</span></div></div></div>'
)
HYDRATED_PRACTICE_LOGGED_OUT_HTML = (
    '<div class="style_header-wrap__Wdsd5"><div class="style_login-box__wP3Bh"><button class="ant-btn style_button-ieltsLogin__q77Zx">登录</button></div></div>'
    '<div class="style_home-wrapper-right__abc12"><div class="style_user-panel__ZBg3n style_user-panel-logout__asTUS">'
    '<button class="ant-btn user-login-btn">立即登录</button></div></div>'
)


class TestBridgeLoginStateDetection:
    def test_ssr_initial_login_button_with_placeholder_hydrates_to_logged_in_without_false_logout(self) -> None:
        outcome = _run_login_harness(
            html=SSR_PRACTICE_HTML,
            actions=[
                _cp("t0_ssr"),
                _fetch("/chuguoapi/base/user/getInfo", {"status": 0, "message": "success", "data": {"userId": 10086, "username": "alice_secret_user"}}),
                _cp("after_get_info"),
                _mut(HYDRATED_PRACTICE_LOGGED_IN_HTML, "style_personal-center__"),
                {"type": "advance", "ms": 300},
                _cp("after_dom_hydration"),
            ],
        )
        t0 = outcome["checkpoints"]["t0_ssr"]
        assert (t0["detect"]["logged_in"], t0["detect"]["state"], t0["messageCount"]) == (None, "loading", 0)

        api = outcome["checkpoints"]["after_get_info"]
        assert (api["messageCount"], api["lastMessage"]["logged_in"], api["lastMessage"]["confidence"], api["cachedNetworkCount"]) == (1, True, "authoritative", 0)
        serialized = json.dumps(outcome["loginMessages"])
        assert "10086" not in serialized and "alice_secret_user" not in serialized

        dom = outcome["checkpoints"]["after_dom_hydration"]
        assert (dom["detect"]["logged_in"], dom["detect"]["confidence"], dom["messageCount"], outcome["activeTimers"]) == (True, "dom_positive", 1, 0)

    def test_headerless_ssr_sidebar_button_hydrates_via_mutation_observer(self) -> None:
        outcome = _run_login_harness(
            page_url="https://liuxue.koolearn.com/ielts/practice/read/",
            html='<div class="panel"><button class="user-login-btn">立即登录</button></div>',
            actions=[
                _cp("t0_ssr"),
                _mut('<div class="panel"><div class="style_user-header-name__abc">Alice</div></div>', "style_user-header-name__"),
                {"type": "advance", "ms": 250},
                _cp("hydrated"),
            ],
        )
        assert (outcome["checkpoints"]["t0_ssr"]["detect"]["logged_in"], outcome["checkpoints"]["t0_ssr"]["detect"]["confidence"]) == (False, "dom_sidebar_logout")
        h = outcome["checkpoints"]["hydrated"]
        assert (h["detect"]["logged_in"], h["detect"]["confidence"], h["lastMessage"]["logged_in"], h["lastMessage"]["confidence"]) == (True, "dom_positive", True, "dom_positive")

    def test_newmock_unauth_userinfo_name_never_false_positives_and_hydrates_when_logged_in(self) -> None:
        unauth = (
            '<div class="style_header-wrap__Wdsd5"><div class="style_login-box__wP3Bh"><button class="style_button-ieltsLogin__abc">登录</button></div></div>'
            '<div class="List_sider__99a"><div class="UserInfo_wrapper__PZ1mt"><div class="UserInfo_avator__yD07C"></div>'
            '<a class="UserInfo_login__cRIDV">立即登录</a><p class="UserInfo_name__qBXGM">累计考试</p></div></div>'
        )
        auth = (
            '<div class="List_sider__99a"><div class="UserInfo_wrapper__PZ1mt"><div class="UserInfo_avator__yD07C UserInfo_isLogin__k12Ab"></div>'
            '<div class="UserInfo_user-name__z88Pq">Alice</div><p class="UserInfo_name__qBXGM">累计考试</p></div></div>'
        )
        cps = _run_login_harness(
            page_url="https://liuxue.koolearn.com/ielts/newmock/",
            html=unauth,
            actions=[_cp("out"), _mut(auth, "UserInfo_isLogin__"), {"type": "advance", "ms": 250}, _cp("in")],
        )["checkpoints"]
        assert (cps["out"]["detect"]["logged_in"], cps["out"]["detect"]["confidence"]) == (False, "dom_header_logout")
        assert (cps["in"]["detect"]["logged_in"], cps["in"]["detect"]["confidence"]) == (True, "dom_positive")

    def test_logged_out_api_7206_and_edge_payloads_have_zero_false_positives(self) -> None:
        cps = _run_login_harness(
            html=SSR_PRACTICE_HTML,
            actions=[
                _fetch("https://i.koolearn.com/logininfo", {"status": 403, "message": "Forbidden!"}),
                _fetch("/chuguoapi/base/user/getInfo", {"status": 601, "message": "sign error"}),
                _fetch("/chuguoapi/base/user/getInfo", {"status": 0, "data": {"userId": 0, "nickName": ""}}),
                _cp("ambig"),
                _fetch("/chuguoapi/base/user/getInfo", {"status": 7206, "message": "user not login"}),
                _cp("after_7206"),
                _fetch("/chuguoapi/base/user/getInfo", {"status": 0, "data": {}}),
                _cp("empty"),
            ],
        )["checkpoints"]
        assert (cps["ambig"]["messageCount"], cps["ambig"]["detect"]["logged_in"]) == (0, None)
        a = cps["after_7206"]
        assert (a["messageCount"], a["lastMessage"]["logged_in"], a["lastMessage"]["confidence"], a["detect"]["logged_in"]) == (1, False, "authoritative", False)
        assert cps["empty"]["messageCount"] == 1

    def test_spa_modal_login_without_reload_via_dxlogin_api_and_dom_only(self) -> None:
        api = _run_login_harness(
            html=HYDRATED_PRACTICE_LOGGED_OUT_HTML,
            actions=[
                _fetch("/chuguoapi/base/user/getInfo", {"status": 7206, "message": "user not login"}),
                _cp("init"),
                {"type": "mountDxLogin"},
                _xhr("https://i.koolearn.com/logininfo", {"status": 0, "data": {"userId": 98765, "userName": "koo_tester"}}),
                {"type": "unmountDxLogin"},
                {"type": "advance", "ms": 300},
                _cp("after"),
            ],
        )["checkpoints"]
        assert api["init"]["lastMessage"]["logged_in"] is False
        assert (api["after"]["lastMessage"]["logged_in"], api["after"]["lastMessage"]["confidence"]) == (True, "authoritative")

        dom = _run_login_harness(
            html=HYDRATED_PRACTICE_LOGGED_OUT_HTML,
            actions=[
                _fetch("/chuguoapi/base/user/getInfo", {"status": 7206, "message": "user not login"}),
                _cp("init"),
                {"type": "mountDxLogin"},
                _mut(HYDRATED_PRACTICE_LOGGED_IN_HTML, "style_personal-center__"),
                {"type": "unmountDxLogin"},
                {"type": "advance", "ms": 300},
                _cp("after"),
            ],
        )["checkpoints"]
        assert dom["init"]["lastMessage"]["logged_in"] is False
        ad = dom["after"]
        assert (ad["detect"]["logged_in"], ad["detect"]["confidence"], ad["lastMessage"]["logged_in"], ad["lastMessage"]["confidence"]) == (True, "dom_positive", True, "dom_positive")

    def test_logout_transitions_cover_session_expiry_7206_401_logout_url_and_spa_dom(self) -> None:
        exp = _run_login_harness(
            page_url="https://liuxue.koolearn.com/ielts/listen/result/?test=9901",
            html=HYDRATED_PRACTICE_LOGGED_IN_HTML,
            actions=[_cp("in"), _fetch("/chuguoapi/ielts/study/getTestResultInfoByResultId?testResultId=9901", {"status": 7206, "message": "user not login"}), _cp("exp")],
        )["checkpoints"]
        assert exp["in"]["lastMessage"]["logged_in"] is True
        ae = exp["exp"]
        assert (ae["lastMessage"]["logged_in"], ae["lastMessage"]["confidence"], ae["detect"]["logged_in"], ae["detect"]["confidence"]) == (False, "authoritative", False, "authoritative")

        c401 = _run_login_harness(
            html=HYDRATED_PRACTICE_LOGGED_IN_HTML,
            actions=[_fetch("/chuguoapi/ielts/userInfo/cardInfo", {"message": "unauthorized"}, status=401), _cp("after")],
        )["checkpoints"]["after"]
        assert (c401["lastMessage"]["logged_in"], c401["lastMessage"]["confidence"]) == (False, "authoritative")

        clo = _run_login_harness(
            html=HYDRATED_PRACTICE_LOGGED_IN_HTML,
            actions=[_fetch("https://login.koolearn.com/sso/logout.do", "ok", status=200, contentType="text/html"), _cp("after")],
        )["checkpoints"]["after"]
        assert clo["lastMessage"]["logged_in"] is False

        spa = _run_login_harness(
            html='<div class="style_user-panel__ZBg3n style_user-panel-login__abc"><div class="style_user-header-name__abc">Alice</div></div>',
            actions=[
                _fetch("/chuguoapi/base/user/getInfo", {"status": 0, "data": {"userId": 10086}}),
                _cp("in"),
                _mut('<div class="style_user-panel__ZBg3n style_user-panel-logout__abc"><button class="user-login-btn">立即登录</button></div>', "user-login-btn", targetSelector=".style_user-panel__ZBg3n"),
                {"type": "advance", "ms": 250},
                _cp("out"),
            ],
        )["checkpoints"]
        assert spa["in"]["lastMessage"]["logged_in"] is True
        assert (spa["out"]["lastMessage"]["logged_in"], spa["out"]["lastMessage"]["confidence"]) == (False, "dom_logout_transition")

    def test_absent_navbar_exam_page_preserves_unknown_without_emitting_false_logout(self) -> None:
        cps = _run_login_harness(
            html=HYDRATED_PRACTICE_LOGGED_IN_HTML,
            actions=[
                _cp("cat"),
                {"type": "pushState", "url": "/ielts/listen/answer?id=181", "html": '<main class="exam-room"><h1>Part 1</h1><div>Question 1</div></main>'},
                {"type": "advance", "ms": 500},
                _cp("exam"),
            ],
        )["checkpoints"]
        assert cps["cat"]["lastMessage"]["logged_in"] is True
        ex = cps["exam"]
        assert (ex["detect"]["logged_in"], ex["detect"]["state"], ex["messageCount"], ex["lastMessage"]["logged_in"]) == (None, "unknown", 1, True)

    def test_hidden_login_button_while_logged_in_is_ignored_while_purifier_hidden_sidebar_still_works(self) -> None:
        both = _run_login_harness(html='<div class="style_personal-center__abc">User</div><button class="user-login-btn">立即登录</button>')
        assert (both["finalDetect"]["logged_in"], both["finalDetect"]["confidence"]) == (True, "dom_positive")

        for snippet in (
            '<button class="user-login-btn" style="display: none;">立即登录</button>',
            '<button class="user-login-btn" style="visibility: hidden;">立即登录</button>',
            '<button class="user-login-btn" hidden>立即登录</button>',
            '<button class="user-login-btn" aria-hidden="true">立即登录</button>',
            '<div class="hidden"><button class="user-login-btn">立即登录</button></div>',
        ):
            res = _run_login_harness(html=snippet)
            assert res["finalDetect"]["logged_in"] is None and res["loginMessages"] == [], f"Failed for {snippet}"

        css_hidden = _run_login_harness(
            html='<div class="style_home-wrapper-right__abc"><button class="user-login-btn">立即登录</button></div>',
            computed_hidden_selector=".user-login-btn",
        )
        assert css_hidden["finalDetect"]["logged_in"] is None and css_hidden["loginMessages"] == []

        purifier = _run_login_harness(
            html='<div class="style_home-wrapper-right__abc"><button class="user-login-btn">立即登录</button></div>',
            pure_mode=True,
        )
        assert (purifier["finalDetect"]["logged_in"], purifier["finalDetect"]["confidence"]) == (False, "dom_sidebar_logout")

    def test_visibility_guard_zero_idle_timers_and_non_koolearn_isolation(self) -> None:
        h = _run_login_harness(
            html=SSR_PRACTICE_HTML,
            visibility_state="hidden",
            actions=[
                _mut(HYDRATED_PRACTICE_LOGGED_IN_HTML, "style_personal-center__"),
                _cp("wh"), {"type": "advance", "ms": 2000}, _cp("sh"),
                {"type": "setVisibility", "state": "visible"}, _cp("vis"),
                {"type": "pagehide"}, _cp("ph"),
            ],
        )
        cps = h["checkpoints"]
        assert (cps["wh"]["activeTimers"], cps["sh"]["messageCount"], cps["vis"]["lastMessage"]["logged_in"], cps["ph"]["activeObserverCount"]) == (0, 0, True, 0)
        assert (h["intervalDelays"], h["fetchCallCount"], h["xhrCallCount"]) == ([], 0, 0)

        nk = _run_login_harness(page_url="https://example.com/ielts/practice/listen/", html=HYDRATED_PRACTICE_LOGGED_IN_HTML)
        assert (nk["finalDetect"]["logged_in"], nk["finalDetect"]["source"], nk["loginMessages"]) == (None, "non_koolearn", [])

    def test_spa_pushstate_before_dom_commit_never_emits_false_dom_logout_transition(self) -> None:
        o = _run_login_harness(
            html=HYDRATED_PRACTICE_LOGGED_IN_HTML,
            actions=[
                _cp("init"),
                {"type": "pushState", "url": "/ielts/practice/read/"}, {"type": "advance", "ms": 20},
                _mut('<div class="panel"><button class="user-login-btn">立即登录</button></div>', "user-login-btn"),
                {"type": "advance", "ms": 220}, _cp("unhyd"),
                _mut('<div class="panel"><div class="style_user-header-name__abc">Alice</div></div>', "style_user-header-name__"),
                {"type": "advance", "ms": 220}, _cp("hyd"),
            ],
        )
        assert o["checkpoints"]["init"]["lastMessage"]["logged_in"] is True
        assert o["checkpoints"]["unhyd"]["detect"]["confidence"] == "dom_sidebar_logout"
        assert "dom_logout_transition" not in [e["message"]["confidence"] for e in o["loginMessages"]]
        hyd = o["checkpoints"]["hyd"]
        assert (hyd["detect"]["logged_in"], hyd["detect"]["confidence"], hyd["lastMessage"]["logged_in"], o["activeTimers"]) == (True, "dom_positive", True, 0)

        hp = _run_login_harness(
            html=HYDRATED_PRACTICE_LOGGED_IN_HTML,
            actions=[
                {"type": "setVisibility", "state": "hidden"},
                {"type": "pushState", "url": "/ielts/practice/read/"}, _cp("hap"),
                _mut(HYDRATED_PRACTICE_LOGGED_OUT_HTML, "style_button-ieltsLogin__"),
                {"type": "advance", "ms": 500}, _cp("sh"),
                {"type": "setVisibility", "state": "visible"}, _cp("res"),
            ],
        )["checkpoints"]
        assert (hp["hap"]["activeTimers"], hp["sh"]["activeTimers"], hp["res"]["lastMessage"]["logged_in"]) == (0, 0, False)

    def test_settled_cold_load_skips_body_subtree_hydration_observer_and_arms_on_dxlogin(self) -> None:
        cold = _run_login_harness(html=HYDRATED_PRACTICE_LOGGED_IN_HTML, actions=[_cp("c")])["checkpoints"]["c"]
        assert cold["bodySubtreeObserverCount"] == 0 and cold["activeObserverCount"] == 1 and cold["activeObservedTargetCount"] >= 2

        so = _run_login_harness(
            html=HYDRATED_PRACTICE_LOGGED_OUT_HTML,
            actions=[_fetch("/chuguoapi/base/user/getInfo", {"status": 7206, "message": "user not login"}), _cp("co"), {"type": "armLoginWatch"}, _cp("arm")],
        )["checkpoints"]
        assert so["co"]["bodySubtreeObserverCount"] == 0
        assert (so["arm"]["bodySubtreeObserverCount"], so["arm"]["detect"]["confidence"]) == (1, "dom_header_logout")

        us = _run_login_harness(
            html=SSR_PRACTICE_HTML,
            actions=[_cp("load"), _fetch("/chuguoapi/base/user/getInfo", {"status": 0, "data": {"userId": 10086}}), _cp("set")],
        )["checkpoints"]
        assert (us["load"]["bodySubtreeObserverCount"], us["set"]["bodySubtreeObserverCount"]) == (1, 0)

    def test_spa_pushstate_and_200ok_chuguo_api_7206_sync_login_state_and_disconnect_observers(self) -> None:
        ht = _run_login_harness(html=SSR_PRACTICE_HTML, actions=[_cp("armed"), {"type": "advance", "ms": 12500}, _cp("to")])["checkpoints"]
        assert (ht["armed"]["bodySubtreeObserverCount"], ht["to"]["bodySubtreeObserverCount"], ht["to"]["activeTimers"]) == (1, 0, 0)

        routes = ["/ielts/practice/read/", "/ielts/practice/write/", "/ielts/practice/listen/", "/ielts/practice/read/?book=19", "/ielts/practice/write/?book=19"]
        spa_actions = [_cp("init")] + [a for i, r in enumerate(routes, 1) for a in ({"type": "pushState", "url": r, "html": HYDRATED_PRACTICE_LOGGED_IN_HTML}, _cp(f"hop_{i}"))]
        spa = _run_login_harness(html=HYDRATED_PRACTICE_LOGGED_IN_HTML, actions=spa_actions)["checkpoints"]
        init_t = spa["init"]["activeObservedTargetCount"]
        assert spa["init"]["activeObserverCount"] == 1 and init_t >= 2
        for i in range(1, 6):
            cp = spa[f"hop_{i}"]
            assert (cp["activeObserverCount"], cp["bodySubtreeObserverCount"], cp["activeObservedTargetCount"]) == (1, 0, init_t)

        for transport, action_fn in (("fetch", _fetch), ("xhr", _xhr)):
            res = _run_login_harness(
                html=HYDRATED_PRACTICE_LOGGED_IN_HTML,
                actions=[_cp("before"), action_fn("/chuguoapi/ielts/study/startexam", {"code": 7206, "message": "not logged in"}, status=200), _cp("after")],
            )["checkpoints"]
            if transport == "fetch":
                assert res["before"]["lastMessage"]["logged_in"] is True
            af = res["after"]
            assert (af["lastMessage"]["logged_in"], af["lastMessage"]["confidence"], af["cachedNetworkCount"]) == (False, "authoritative", 0)


class TestSwiftLoginStateContracts:
    def test_webview_registers_weak_login_message_handler_and_cookie_observer_with_zero_cookie_reads(self) -> None:
        source = WEBVIEW_SWIFT.read_text(encoding="utf-8")
        code = strip_swift_comments_and_strings(source)
        assert re.search(r"class\s+WeakCookieStoreObserver\s*:\s*NSObject\s*,\s*WKHTTPCookieStoreObserver", code)
        for token in ("httpCookieStore.add(", "httpCookieStore.remove(", "KoolearnLoginSignalConfidence", "applyLoginStateSignal", "isKoolearnLogoutURL", "hasResolvedLoginState", "shouldShowLoginButton"):
            assert token in code
        assert "getAllCookies" not in code
        assert "HTTPCookie" not in source.replace("WKHTTPCookieStore", "")
        assert "document.cookie" not in source
        for token in (
            'static let loginState = "ieltsWorkbenchLoginState"', "case ScriptMessageName.loginState:",
            "self.scheduleLoginStateChecks(in: wv, awaitingLogin: true)", "if loginAuthConfirmedValue == false {",
            "if awaitingLogin {", "self.loginAuthConfirmedValue == true", "if awaitingLogin && !isFinalCheck {",
        ):
            assert token in source

    def test_practice_toolbar_removes_primary_capture_cta_and_keeps_persistent_controls_and_overflow_fallback(self) -> None:
        source = PRACTICE_VIEW_SWIFT.read_text(encoding="utf-8")
        toolbar_source = source[source.index("private struct PracticeToolbarView: View {") : source.index("private struct PracticeSelectionClipHost: View {")]
        toolbar_code = strip_swift_comments_and_strings(toolbar_source)

        assert "private struct PracticeSelectionOverlayView" not in source
        for token in ("SelectionClipHostOverlay(", "DSProgressHairline(", "DSInlineBanner("):
            assert token in source
        assert "DSPageToolbar" in toolbar_code and "DSPrimaryButton(" not in toolbar_code
        for token in (".rotateRight,", 'debugId: "practice.more"', "if controller.shouldShowLoginButton {", 'DSTextButton("登录", flushRail: .trailing, tooltip: "登录新东方")'):
            assert token in toolbar_source
        for forbidden in ("IntentRevealContainer", ".intentReveal(", 'isCapturing ? "抓取中" : "抓取"'):
            assert forbidden not in toolbar_source

        menu_source = toolbar_source[toolbar_source.index("private func buildMoreMenuNodes() -> [DesktopMenuNode] {") :]
        for token in ('"重新抓取当前页"', "isDisabled: isCapturing", "onTriggerCapture()"):
            assert token in menu_source

    def test_practice_auto_capture_recovery_bar_dismissal_richness_and_webview_isolation_contracts(self) -> None:
        practice_src = PRACTICE_VIEW_SWIFT.read_text(encoding="utf-8")
        practice_code = strip_swift_comments_and_strings(practice_src)
        webview_src = WEBVIEW_SWIFT.read_text(encoding="utf-8")

        for token in (
            "private struct PracticeCaptureRecoveryBar: View {", '"重试"', '"保存诊断快照"',
            "controller.onAutoCaptureFailed =", "controller.retryAutoCapture()", "controller.$currentURL",
            "controller.onExplicitReload =", "var dismissedRichnessByFingerprint: [String: DraftRichness] = [:]",
            "clearAllDismissed()", "db.fetchPersistedCaptureRichness(forFingerprint:",
            "persisted.hasUncachedMedia", "persisted.essayNormalizedText",
        ):
            assert token in practice_src
        assert "db.saveRawSnapshot(" in practice_code and "db.captureFingerprintExists(" not in practice_code
        for forbidden in ("dismissedFingerprints", "matchesExpectedBackfill", "isBackfillActive"):
            assert forbidden not in practice_src

        for token in (
            "public struct AutoCaptureFailureEvent: Equatable, Sendable {",
            "public var onAutoCaptureFailed: ((AutoCaptureFailureEvent) -> Void)?",
            "public func retryAutoCapture()", "window.__ieltsWorkbenchBridge.retryAutoCapture", '"autoCaptureFailed"',
            "private var activeAutoCaptureParseTasks: [String: Task<Void, Never>] = [:]",
            "Boolean(window.__ieltsWorkbenchBridge && window.__ieltsWorkbenchBridge.__installed)",
            "ensureCaptureBridgeInstalledIfNeeded(in: webView)",
        ):
            assert token in webview_src
        assert "private var activeAutoCaptureParseTask:" not in webview_src

    def test_zero_user_facing_backfill_or_missing_diagram_hint_ui_while_preserving_diagram_rendering(self) -> None:
        files = {
            "ReviewView.swift": REVIEW_VIEW_SWIFT.read_text(encoding="utf-8"),
            "PracticeStudioView.swift": PRACTICE_VIEW_SWIFT.read_text(encoding="utf-8"),
            "QuestionGroupSection.swift": QUESTION_GROUP_SECTION_SWIFT.read_text(encoding="utf-8"),
            "ListeningReviewView.swift": LISTENING_REVIEW_SWIFT.read_text(encoding="utf-8"),
            "ReadingReviewView.swift": READING_REVIEW_SWIFT.read_text(encoding="utf-8"),
            "MainWindowView.swift": MAIN_WINDOW_SWIFT.read_text(encoding="utf-8"),
            "WorkbenchController.swift": WORKBENCH_CONTROLLER_SWIFT.read_text(encoding="utf-8"),
        }
        helpers_src = REVIEW_HELPERS_SWIFT.read_text(encoding="utf-8")

        for label, src in files.items():
            for forbidden in ("补抓", "ReviewBackfillTriggerLabel", "PracticeBackfillStatusBar", "题目配图未缓存", "isMissingDiagram", "missingDiagramHintView"):
                assert forbidden not in src, f"{label} must not contain {forbidden}"

        for forbidden in ("backfillMenuTrigger", "buildBackfillMenuNodes", "legacyBackfillCount", "onRequestBackfillSource", "onRequestBackfillAllLegacy"):
            assert forbidden not in files["ReviewView.swift"]
        for forbidden in ("matchesExpectedBackfill", "isBackfillActive", "activeBackfillTitle"):
            assert forbidden not in files["PracticeStudioView.swift"]
        for forbidden in ("backfillQueue", "handleRequestBackfillSource", "handleRequestBackfillAllLegacy"):
            assert forbidden not in files["WorkbenchController.swift"]
        for forbidden in ("isVisualDiagramGroup", "isGroupMissingDiagram", "hasMissingGroupDiagrams"):
            assert forbidden not in helpers_src

        assert "groupDiagramImagesSection" in files["QuestionGroupSection.swift"]
        assert "resolveGroupImagePaths" in helpers_src and "cachedRelativePath(forRemoteURL:" in helpers_src
        assert "resolveGroupImagePaths" in files["ListeningReviewView.swift"] and "resolveGroupImagePaths" in files["ReadingReviewView.swift"]
