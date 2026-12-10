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


def _checkpoint(name: str) -> dict[str, Any]:
    return {"type": "checkpoint", "name": name}


def _fetch(url: str, body: Any, **kw: Any) -> dict[str, Any]:
    return {"type": "fetch", "url": url, "body": body, **kw}


def _xhr(url: str, body: Any, **kw: Any) -> dict[str, Any]:
    return {"type": "xhr", "url": url, "body": body, **kw}


def _mutate_html(html: str, added_class: str, **kw: Any) -> dict[str, Any]:
    return {"type": "mutateHtml", "html": html, "addedClass": added_class, **kw}


SSR_PRACTICE_HTML = (
    '<div class="style_header-wrap__Wdsd5"><div class="style_login-box__wP3Bh">'
    '<div class="style_placeholder__8Yeij"></div></div></div>'
    '<div class="style_home-wrapper-right__abc12">'
    '<div class="style_user-panel__ZBg3n style_user-panel-logout__asTUS">'
    '<div class="style_user-login__nUThr">'
    '<button class="ant-btn user-login-btn">立即登录</button></div></div></div>'
)
HYDRATED_PRACTICE_LOGGED_IN_HTML = (
    '<div class="style_header-wrap__Wdsd5"><div class="style_login-box__wP3Bh">'
    '<div class="style_personal-center__k91Az"><div class="style_personal-info__p22Bc">'
    '<a href="/ielts/account/userinfo/">个人中心</a><a>退出登录</a></div></div></div></div>'
    '<div class="style_home-wrapper-right__abc12">'
    '<div class="style_user-panel__ZBg3n style_user-panel-login__Xy901">'
    '<div class="style_user-header-name__ooNjo"><span>Alice</span></div></div></div>'
)
HYDRATED_PRACTICE_LOGGED_OUT_HTML = (
    '<div class="style_header-wrap__Wdsd5"><div class="style_login-box__wP3Bh">'
    '<button class="ant-btn style_button-ieltsLogin__q77Zx">登录</button></div></div>'
    '<div class="style_home-wrapper-right__abc12">'
    '<div class="style_user-panel__ZBg3n style_user-panel-logout__asTUS">'
    '<button class="ant-btn user-login-btn">立即登录</button></div></div>'
)


class TestBridgeLoginStateDetection:
    def test_ssr_initial_login_button_with_placeholder_hydrates_to_logged_in_without_false_logout(
        self,
    ) -> None:
        outcome = _run_login_harness(
            html=SSR_PRACTICE_HTML,
            actions=[
                _checkpoint("t0_ssr"),
                _fetch(
                    "/chuguoapi/base/user/getInfo",
                    {"status": 0, "message": "success", "data": {"userId": 10086, "username": "alice_secret_user"}},
                ),
                _checkpoint("after_get_info"),
                _mutate_html(HYDRATED_PRACTICE_LOGGED_IN_HTML, "style_personal-center__"),
                {"type": "advance", "ms": 300},
                _checkpoint("after_dom_hydration"),
            ],
        )
        t0 = outcome["checkpoints"]["t0_ssr"]
        assert t0["detect"]["logged_in"] is None
        assert t0["detect"]["state"] == "loading"
        assert t0["messageCount"] == 0

        after_api = outcome["checkpoints"]["after_get_info"]
        assert after_api["messageCount"] == 1
        assert after_api["lastMessage"]["logged_in"] is True
        assert after_api["lastMessage"]["confidence"] == "authoritative"
        assert after_api["cachedNetworkCount"] == 0
        serialized = json.dumps(outcome["loginMessages"])
        assert "10086" not in serialized
        assert "alice_secret_user" not in serialized

        after_dom = outcome["checkpoints"]["after_dom_hydration"]
        assert after_dom["detect"]["logged_in"] is True
        assert after_dom["detect"]["confidence"] == "dom_positive"
        assert after_dom["messageCount"] == 1
        assert outcome["activeTimers"] == 0

    def test_headerless_ssr_sidebar_button_hydrates_via_mutation_observer(self) -> None:
        outcome = _run_login_harness(
            page_url="https://liuxue.koolearn.com/ielts/practice/read/",
            html='<div class="panel"><button class="user-login-btn">立即登录</button></div>',
            actions=[
                _checkpoint("t0_ssr"),
                _mutate_html(
                    '<div class="panel"><div class="style_user-header-name__abc">Alice</div></div>',
                    "style_user-header-name__",
                ),
                {"type": "advance", "ms": 250},
                _checkpoint("hydrated"),
            ],
        )
        t0 = outcome["checkpoints"]["t0_ssr"]
        assert t0["detect"]["logged_in"] is False
        assert t0["detect"]["confidence"] == "dom_sidebar_logout"

        hydrated = outcome["checkpoints"]["hydrated"]
        assert hydrated["detect"]["logged_in"] is True
        assert hydrated["detect"]["confidence"] == "dom_positive"
        assert hydrated["lastMessage"]["logged_in"] is True
        assert hydrated["lastMessage"]["confidence"] == "dom_positive"

    def test_newmock_unauth_userinfo_name_never_false_positives_and_hydrates_when_logged_in(self) -> None:
        unauth_newmock_html = (
            '<div class="style_header-wrap__Wdsd5"><div class="style_login-box__wP3Bh">'
            '<button class="style_button-ieltsLogin__abc">登录</button></div></div>'
            '<div class="List_sider__99a"><div class="UserInfo_wrapper__PZ1mt">'
            '<div class="UserInfo_avator__yD07C"></div>'
            '<a class="UserInfo_login__cRIDV">立即登录</a>'
            '<p class="UserInfo_name__qBXGM">累计考试</p></div></div>'
        )
        auth_newmock_html = (
            '<div class="List_sider__99a"><div class="UserInfo_wrapper__PZ1mt">'
            '<div class="UserInfo_avator__yD07C UserInfo_isLogin__k12Ab"></div>'
            '<div class="UserInfo_user-name__z88Pq">Alice</div>'
            '<p class="UserInfo_name__qBXGM">累计考试</p></div></div>'
        )
        checkpoints = _run_login_harness(
            page_url="https://liuxue.koolearn.com/ielts/newmock/",
            html=unauth_newmock_html,
            actions=[
                _checkpoint("logged_out"),
                _mutate_html(auth_newmock_html, "UserInfo_isLogin__"),
                {"type": "advance", "ms": 250},
                _checkpoint("logged_in"),
            ],
        )["checkpoints"]
        assert checkpoints["logged_out"]["detect"]["logged_in"] is False
        assert checkpoints["logged_out"]["detect"]["confidence"] == "dom_header_logout"
        assert checkpoints["logged_in"]["detect"]["logged_in"] is True
        assert checkpoints["logged_in"]["detect"]["confidence"] == "dom_positive"

    def test_logged_out_api_7206_and_edge_payloads_have_zero_false_positives(self) -> None:
        checkpoints = _run_login_harness(
            html=SSR_PRACTICE_HTML,
            actions=[
                _fetch("https://i.koolearn.com/logininfo", {"status": 403, "message": "Forbidden!"}),
                _fetch("/chuguoapi/base/user/getInfo", {"status": 601, "message": "sign error"}),
                _fetch("/chuguoapi/base/user/getInfo", {"status": 0, "data": {"userId": 0, "nickName": ""}}),
                _checkpoint("after_ambiguous"),
                _fetch("/chuguoapi/base/user/getInfo", {"status": 7206, "message": "user not login"}),
                _checkpoint("after_7206"),
                _fetch("/chuguoapi/base/user/getInfo", {"status": 0, "data": {}}),
                _checkpoint("after_empty_data"),
            ],
        )["checkpoints"]
        assert checkpoints["after_ambiguous"]["messageCount"] == 0
        assert checkpoints["after_ambiguous"]["detect"]["logged_in"] is None

        after_7206 = checkpoints["after_7206"]
        assert after_7206["messageCount"] == 1
        assert after_7206["lastMessage"]["logged_in"] is False
        assert after_7206["lastMessage"]["confidence"] == "authoritative"
        assert after_7206["detect"]["logged_in"] is False
        assert checkpoints["after_empty_data"]["messageCount"] == 1

    def test_spa_modal_login_without_reload_via_dxlogin_api_and_dom_only(self) -> None:
        api_cps = _run_login_harness(
            html=HYDRATED_PRACTICE_LOGGED_OUT_HTML,
            actions=[
                _fetch("/chuguoapi/base/user/getInfo", {"status": 7206, "message": "user not login"}),
                _checkpoint("initial_out"),
                {"type": "mountDxLogin"},
                _xhr(
                    "https://i.koolearn.com/logininfo",
                    {"status": 0, "data": {"userId": 98765, "userName": "koo_tester"}},
                ),
                {"type": "unmountDxLogin"},
                {"type": "advance", "ms": 300},
                _checkpoint("after_modal_xhr"),
            ],
        )["checkpoints"]
        assert api_cps["initial_out"]["lastMessage"]["logged_in"] is False
        assert api_cps["after_modal_xhr"]["lastMessage"]["logged_in"] is True
        assert api_cps["after_modal_xhr"]["lastMessage"]["confidence"] == "authoritative"

        dom_cps = _run_login_harness(
            html=HYDRATED_PRACTICE_LOGGED_OUT_HTML,
            actions=[
                _fetch("/chuguoapi/base/user/getInfo", {"status": 7206, "message": "user not login"}),
                _checkpoint("initial_out"),
                {"type": "mountDxLogin"},
                _mutate_html(HYDRATED_PRACTICE_LOGGED_IN_HTML, "style_personal-center__"),
                {"type": "unmountDxLogin"},
                {"type": "advance", "ms": 300},
                _checkpoint("after_modal_dom"),
            ],
        )["checkpoints"]
        assert dom_cps["initial_out"]["lastMessage"]["logged_in"] is False
        after_dom = dom_cps["after_modal_dom"]
        assert after_dom["detect"]["logged_in"] is True
        assert after_dom["detect"]["confidence"] == "dom_positive"
        assert after_dom["lastMessage"]["logged_in"] is True
        assert after_dom["lastMessage"]["confidence"] == "dom_positive"

    def test_logout_transitions_cover_session_expiry_7206_401_logout_url_and_spa_dom(self) -> None:
        expiry_cps = _run_login_harness(
            page_url="https://liuxue.koolearn.com/ielts/listen/result/?test=9901",
            html=HYDRATED_PRACTICE_LOGGED_IN_HTML,
            actions=[
                _checkpoint("signed_in"),
                _fetch(
                    "/chuguoapi/ielts/study/getTestResultInfoByResultId?testResultId=9901",
                    {"status": 7206, "message": "user not login"},
                ),
                _checkpoint("after_expiry"),
            ],
        )["checkpoints"]
        assert expiry_cps["signed_in"]["lastMessage"]["logged_in"] is True
        after_exp = expiry_cps["after_expiry"]
        assert after_exp["lastMessage"]["logged_in"] is False
        assert after_exp["lastMessage"]["confidence"] == "authoritative"
        assert after_exp["detect"]["logged_in"] is False
        assert after_exp["detect"]["confidence"] == "authoritative"

        after_401 = _run_login_harness(
            html=HYDRATED_PRACTICE_LOGGED_IN_HTML,
            actions=[
                _fetch("/chuguoapi/ielts/userInfo/cardInfo", {"message": "unauthorized"}, status=401),
                _checkpoint("after_401"),
            ],
        )["checkpoints"]["after_401"]
        assert after_401["lastMessage"]["logged_in"] is False
        assert after_401["lastMessage"]["confidence"] == "authoritative"

        after_logout_ep = _run_login_harness(
            html=HYDRATED_PRACTICE_LOGGED_IN_HTML,
            actions=[
                _fetch("https://login.koolearn.com/sso/logout.do", "ok", status=200, contentType="text/html"),
                _checkpoint("after_logout_ep"),
            ],
        )["checkpoints"]["after_logout_ep"]
        assert after_logout_ep["lastMessage"]["logged_in"] is False

        spa_cps = _run_login_harness(
            html=(
                '<div class="style_user-panel__ZBg3n style_user-panel-login__abc">'
                '<div class="style_user-header-name__abc">Alice</div></div>'
            ),
            actions=[
                _fetch("/chuguoapi/base/user/getInfo", {"status": 0, "data": {"userId": 10086}}),
                _checkpoint("logged_in"),
                _mutate_html(
                    '<div class="style_user-panel__ZBg3n style_user-panel-logout__abc">'
                    '<button class="user-login-btn">立即登录</button></div>',
                    "user-login-btn",
                    targetSelector=".style_user-panel__ZBg3n",
                ),
                {"type": "advance", "ms": 250},
                _checkpoint("after_spa_logout"),
            ],
        )["checkpoints"]
        assert spa_cps["logged_in"]["lastMessage"]["logged_in"] is True
        assert spa_cps["after_spa_logout"]["lastMessage"]["logged_in"] is False
        assert spa_cps["after_spa_logout"]["lastMessage"]["confidence"] == "dom_logout_transition"

    def test_absent_navbar_exam_page_preserves_unknown_without_emitting_false_logout(self) -> None:
        checkpoints = _run_login_harness(
            html=HYDRATED_PRACTICE_LOGGED_IN_HTML,
            actions=[
                _checkpoint("catalog_logged_in"),
                {
                    "type": "pushState",
                    "url": "/ielts/listen/answer?id=181",
                    "html": '<main class="exam-room"><h1>Part 1</h1><div>Question 1</div></main>',
                },
                {"type": "advance", "ms": 500},
                _checkpoint("exam_page"),
            ],
        )["checkpoints"]
        assert checkpoints["catalog_logged_in"]["lastMessage"]["logged_in"] is True
        exam = checkpoints["exam_page"]
        assert exam["detect"]["logged_in"] is None
        assert exam["detect"]["state"] == "unknown"
        assert exam["messageCount"] == 1
        assert exam["lastMessage"]["logged_in"] is True

    def test_hidden_login_button_while_logged_in_is_ignored_while_purifier_hidden_sidebar_still_works(
        self,
    ) -> None:
        both = _run_login_harness(
            html='<div class="style_personal-center__abc">User</div><button class="user-login-btn">立即登录</button>'
        )
        assert both["finalDetect"]["logged_in"] is True
        assert both["finalDetect"]["confidence"] == "dom_positive"

        for snippet in (
            '<button class="user-login-btn" style="display: none;">立即登录</button>',
            '<button class="user-login-btn" style="visibility: hidden;">立即登录</button>',
            '<button class="user-login-btn" hidden>立即登录</button>',
            '<button class="user-login-btn" aria-hidden="true">立即登录</button>',
            '<div class="hidden"><button class="user-login-btn">立即登录</button></div>',
        ):
            res = _run_login_harness(html=snippet)
            assert res["finalDetect"]["logged_in"] is None, f"Failed for {snippet}"
            assert res["loginMessages"] == [], f"Failed for {snippet}"

        css_hidden = _run_login_harness(
            html='<div class="style_home-wrapper-right__abc"><button class="user-login-btn">立即登录</button></div>',
            computed_hidden_selector=".user-login-btn",
        )
        assert css_hidden["finalDetect"]["logged_in"] is None
        assert css_hidden["loginMessages"] == []

        purifier_only = _run_login_harness(
            html='<div class="style_home-wrapper-right__abc"><button class="user-login-btn">立即登录</button></div>',
            pure_mode=True,
        )
        assert purifier_only["finalDetect"]["logged_in"] is False
        assert purifier_only["finalDetect"]["confidence"] == "dom_sidebar_logout"

    def test_visibility_guard_zero_idle_timers_and_non_koolearn_isolation(self) -> None:
        hidden_outcome = _run_login_harness(
            html=SSR_PRACTICE_HTML,
            visibility_state="hidden",
            actions=[
                _mutate_html(HYDRATED_PRACTICE_LOGGED_IN_HTML, "style_personal-center__"),
                _checkpoint("while_hidden"),
                {"type": "advance", "ms": 2000},
                _checkpoint("still_hidden"),
                {"type": "setVisibility", "state": "visible"},
                _checkpoint("after_visible"),
                {"type": "pagehide"},
                _checkpoint("after_pagehide"),
            ],
        )
        cps = hidden_outcome["checkpoints"]
        assert cps["while_hidden"]["activeTimers"] == 0
        assert cps["still_hidden"]["messageCount"] == 0
        assert cps["after_visible"]["lastMessage"]["logged_in"] is True
        assert cps["after_pagehide"]["activeObserverCount"] == 0
        assert hidden_outcome["intervalDelays"] == []
        assert hidden_outcome["fetchCallCount"] == 0
        assert hidden_outcome["xhrCallCount"] == 0

        non_koolearn = _run_login_harness(
            page_url="https://example.com/ielts/practice/listen/",
            html=HYDRATED_PRACTICE_LOGGED_IN_HTML,
        )
        assert non_koolearn["finalDetect"]["logged_in"] is None
        assert non_koolearn["finalDetect"]["source"] == "non_koolearn"
        assert non_koolearn["loginMessages"] == []

    def test_spa_pushstate_before_dom_commit_never_emits_false_dom_logout_transition(self) -> None:
        outcome = _run_login_harness(
            html=HYDRATED_PRACTICE_LOGGED_IN_HTML,
            actions=[
                _checkpoint("initial_logged_in"),
                {"type": "pushState", "url": "/ielts/practice/read/"},
                {"type": "advance", "ms": 20},
                _mutate_html(
                    '<div class="panel"><button class="user-login-btn">立即登录</button></div>',
                    "user-login-btn",
                ),
                {"type": "advance", "ms": 220},
                _checkpoint("unhydrated_new_route"),
                _mutate_html(
                    '<div class="panel"><div class="style_user-header-name__abc">Alice</div></div>',
                    "style_user-header-name__",
                ),
                {"type": "advance", "ms": 220},
                _checkpoint("hydrated_new_route"),
            ],
        )
        assert outcome["checkpoints"]["initial_logged_in"]["lastMessage"]["logged_in"] is True
        assert outcome["checkpoints"]["unhydrated_new_route"]["detect"]["confidence"] == "dom_sidebar_logout"
        confidences = [entry["message"]["confidence"] for entry in outcome["loginMessages"]]
        assert "dom_logout_transition" not in confidences

        hydrated = outcome["checkpoints"]["hydrated_new_route"]
        assert hydrated["detect"]["logged_in"] is True
        assert hydrated["detect"]["confidence"] == "dom_positive"
        assert hydrated["lastMessage"]["logged_in"] is True
        assert outcome["activeTimers"] == 0

        hidden_push = _run_login_harness(
            html=HYDRATED_PRACTICE_LOGGED_IN_HTML,
            actions=[
                {"type": "setVisibility", "state": "hidden"},
                {"type": "pushState", "url": "/ielts/practice/read/"},
                _checkpoint("hidden_after_push"),
                _mutate_html(HYDRATED_PRACTICE_LOGGED_OUT_HTML, "style_button-ieltsLogin__"),
                {"type": "advance", "ms": 500},
                _checkpoint("still_hidden"),
                {"type": "setVisibility", "state": "visible"},
                _checkpoint("after_resume"),
            ],
        )["checkpoints"]
        assert hidden_push["hidden_after_push"]["activeTimers"] == 0
        assert hidden_push["still_hidden"]["activeTimers"] == 0
        assert hidden_push["after_resume"]["lastMessage"]["logged_in"] is False

    def test_settled_cold_load_skips_body_subtree_hydration_observer_and_arms_on_dxlogin(self) -> None:
        cold = _run_login_harness(
            html=HYDRATED_PRACTICE_LOGGED_IN_HTML,
            actions=[_checkpoint("cold")],
        )["checkpoints"]["cold"]
        assert cold["bodySubtreeObserverCount"] == 0
        assert cold["activeObserverCount"] == 1
        assert cold["activeObservedTargetCount"] >= 2

        settled_out = _run_login_harness(
            html=HYDRATED_PRACTICE_LOGGED_OUT_HTML,
            actions=[
                _fetch("/chuguoapi/base/user/getInfo", {"status": 7206, "message": "user not login"}),
                _checkpoint("cold_out"),
                {"type": "armLoginWatch"},
                _checkpoint("after_arm"),
            ],
        )["checkpoints"]
        assert settled_out["cold_out"]["bodySubtreeObserverCount"] == 0
        assert settled_out["after_arm"]["bodySubtreeObserverCount"] == 1
        assert settled_out["after_arm"]["detect"]["confidence"] == "dom_header_logout"

        unsettled_ssr = _run_login_harness(
            html=SSR_PRACTICE_HTML,
            actions=[
                _checkpoint("ssr_loading"),
                _fetch("/chuguoapi/base/user/getInfo", {"status": 0, "data": {"userId": 10086}}),
                _checkpoint("after_api_settled"),
            ],
        )["checkpoints"]
        assert unsettled_ssr["ssr_loading"]["bodySubtreeObserverCount"] == 1
        assert unsettled_ssr["after_api_settled"]["bodySubtreeObserverCount"] == 0

    def test_spa_pushstate_and_200ok_chuguo_api_7206_sync_login_state_and_disconnect_observers(self) -> None:
        timeout_cps = _run_login_harness(
            html=SSR_PRACTICE_HTML,
            actions=[
                _checkpoint("armed"),
                {"type": "advance", "ms": 12500},
                _checkpoint("after_timeout"),
            ],
        )["checkpoints"]
        assert timeout_cps["armed"]["bodySubtreeObserverCount"] == 1
        assert timeout_cps["after_timeout"]["bodySubtreeObserverCount"] == 0
        assert timeout_cps["after_timeout"]["activeTimers"] == 0

        routes = [
            "/ielts/practice/read/",
            "/ielts/practice/write/",
            "/ielts/practice/listen/",
            "/ielts/practice/read/?book=19",
            "/ielts/practice/write/?book=19",
        ]
        spa_actions: list[dict[str, Any]] = [_checkpoint("initial")]
        for idx, route in enumerate(routes, start=1):
            spa_actions.append({"type": "pushState", "url": route, "html": HYDRATED_PRACTICE_LOGGED_IN_HTML})
            spa_actions.append(_checkpoint(f"hop_{idx}"))

        spa_cps = _run_login_harness(html=HYDRATED_PRACTICE_LOGGED_IN_HTML, actions=spa_actions)["checkpoints"]
        initial_targets = spa_cps["initial"]["activeObservedTargetCount"]
        assert spa_cps["initial"]["activeObserverCount"] == 1
        assert initial_targets >= 2
        for idx in range(1, 6):
            cp = spa_cps[f"hop_{idx}"]
            assert cp["activeObserverCount"] == 1
            assert cp["bodySubtreeObserverCount"] == 0
            assert cp["activeObservedTargetCount"] == initial_targets

        for transport, action_fn, after_cp in (
            ("fetch", _fetch, "after_7206"),
            ("xhr", _xhr, "after_7206_xhr"),
        ):
            cps = _run_login_harness(
                html=HYDRATED_PRACTICE_LOGGED_IN_HTML,
                actions=[
                    _checkpoint("before"),
                    action_fn(
                        "/chuguoapi/ielts/study/startexam",
                        {"code": 7206, "message": "not logged in"},
                        status=200,
                    ),
                    _checkpoint(after_cp),
                ],
            )["checkpoints"]
            if transport == "fetch":
                assert cps["before"]["lastMessage"]["logged_in"] is True
            after = cps[after_cp]
            assert after["lastMessage"]["logged_in"] is False
            assert after["lastMessage"]["confidence"] == "authoritative"
            assert after["cachedNetworkCount"] == 0


class TestSwiftLoginStateContracts:
    def test_webview_registers_weak_login_message_handler_and_cookie_observer_with_zero_cookie_reads(
        self,
    ) -> None:
        source = WEBVIEW_SWIFT.read_text(encoding="utf-8")
        code = strip_swift_comments_and_strings(source)
        assert re.search(r"class\s+WeakCookieStoreObserver\s*:\s*NSObject\s*,\s*WKHTTPCookieStoreObserver", code)
        for token in (
            "httpCookieStore.add(",
            "httpCookieStore.remove(",
            "KoolearnLoginSignalConfidence",
            "applyLoginStateSignal",
            "isKoolearnLogoutURL",
            "hasResolvedLoginState",
            "shouldShowLoginButton",
        ):
            assert token in code
        assert "getAllCookies" not in code
        assert "HTTPCookie" not in source.replace("WKHTTPCookieStore", "")
        assert "document.cookie" not in source
        for token in (
            'static let loginState = "ieltsWorkbenchLoginState"',
            "case ScriptMessageName.loginState:",
            "self.scheduleLoginStateChecks(in: wv, awaitingLogin: true)",
            "if loginAuthConfirmedValue == false {",
            "if awaitingLogin {",
            "self.loginAuthConfirmedValue == true",
            "if awaitingLogin && !isFinalCheck {",
        ):
            assert token in source

    def test_practice_toolbar_removes_primary_capture_cta_and_keeps_persistent_controls_and_overflow_fallback(
        self,
    ) -> None:
        source = PRACTICE_VIEW_SWIFT.read_text(encoding="utf-8")
        toolbar_start = source.index("private struct PracticeToolbarView: View {")
        toolbar_end = source.index("private struct PracticeSelectionClipHost: View {")
        toolbar_source = source[toolbar_start:toolbar_end]
        toolbar_code = strip_swift_comments_and_strings(toolbar_source)

        assert "private struct PracticeSelectionOverlayView" not in source
        for token in ("SelectionClipHostOverlay(", "DSProgressHairline(", "DSInlineBanner("):
            assert token in source
        assert "DSPageToolbar" in toolbar_code
        assert "DSPrimaryButton(" not in toolbar_code
        for token in (
            ".rotateRight,",
            'debugId: "practice.more"',
            "if controller.shouldShowLoginButton {",
            'DSTextButton("登录", flushRail: .trailing, tooltip: "登录新东方")',
        ):
            assert token in toolbar_source
        for forbidden in ("IntentRevealContainer", ".intentReveal(", 'isCapturing ? "抓取中" : "抓取"'):
            assert forbidden not in toolbar_source

        menu_source = toolbar_source[toolbar_source.index("private func buildMoreMenuNodes() -> [DesktopMenuNode] {") :]
        for token in ('"重新抓取当前页"', "isDisabled: isCapturing", "onTriggerCapture()"):
            assert token in menu_source

    def test_practice_auto_capture_recovery_bar_dismissal_richness_and_webview_isolation_contracts(
        self,
    ) -> None:
        practice_src = PRACTICE_VIEW_SWIFT.read_text(encoding="utf-8")
        practice_code = strip_swift_comments_and_strings(practice_src)
        webview_src = WEBVIEW_SWIFT.read_text(encoding="utf-8")

        for token in (
            "private struct PracticeCaptureRecoveryBar: View {",
            '"重试"',
            '"保存诊断快照"',
            "controller.onAutoCaptureFailed =",
            "controller.retryAutoCapture()",
            "controller.$currentURL",
            "controller.onExplicitReload =",
            "var dismissedRichnessByFingerprint: [String: DraftRichness] = [:]",
            "clearAllDismissed()",
            "db.fetchPersistedCaptureRichness(forFingerprint:",
            "persisted.hasUncachedMedia",
            "persisted.essayNormalizedText",
        ):
            assert token in practice_src
        assert "db.saveRawSnapshot(" in practice_code
        assert "db.captureFingerprintExists(" not in practice_code
        for forbidden in ("dismissedFingerprints", "matchesExpectedBackfill", "isBackfillActive"):
            assert forbidden not in practice_src

        for token in (
            "public struct AutoCaptureFailureEvent: Equatable, Sendable {",
            "public var onAutoCaptureFailed: ((AutoCaptureFailureEvent) -> Void)?",
            "public func retryAutoCapture()",
            "window.__ieltsWorkbenchBridge.retryAutoCapture",
            '"autoCaptureFailed"',
            "private var activeAutoCaptureParseTasks: [String: Task<Void, Never>] = [:]",
            "Boolean(window.__ieltsWorkbenchBridge && window.__ieltsWorkbenchBridge.__installed)",
            "ensureCaptureBridgeInstalledIfNeeded(in: webView)",
        ):
            assert token in webview_src
        assert "private var activeAutoCaptureParseTask:" not in webview_src

    def test_zero_user_facing_backfill_or_missing_diagram_hint_ui_while_preserving_diagram_rendering(
        self,
    ) -> None:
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
            for forbidden in (
                "补抓",
                "ReviewBackfillTriggerLabel",
                "PracticeBackfillStatusBar",
                "题目配图未缓存",
                "isMissingDiagram",
                "missingDiagramHintView",
            ):
                assert forbidden not in src, f"{label} must not contain {forbidden}"

        for forbidden in (
            "backfillMenuTrigger",
            "buildBackfillMenuNodes",
            "legacyBackfillCount",
            "onRequestBackfillSource",
            "onRequestBackfillAllLegacy",
        ):
            assert forbidden not in files["ReviewView.swift"]
        for forbidden in ("matchesExpectedBackfill", "isBackfillActive", "activeBackfillTitle"):
            assert forbidden not in files["PracticeStudioView.swift"]
        for forbidden in ("backfillQueue", "handleRequestBackfillSource", "handleRequestBackfillAllLegacy"):
            assert forbidden not in files["WorkbenchController.swift"]
        for forbidden in ("isVisualDiagramGroup", "isGroupMissingDiagram", "hasMissingGroupDiagrams"):
            assert forbidden not in helpers_src

        assert "groupDiagramImagesSection" in files["QuestionGroupSection.swift"]
        assert "resolveGroupImagePaths" in helpers_src
        assert "cachedRelativePath(forRemoteURL:" in helpers_src
        assert "resolveGroupImagePaths" in files["ListeningReviewView.swift"]
        assert "resolveGroupImagePaths" in files["ReadingReviewView.swift"]
