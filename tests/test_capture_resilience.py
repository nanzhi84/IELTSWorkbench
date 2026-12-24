from __future__ import annotations

import base64
import json
import subprocess
from pathlib import Path
from typing import Any

from conftest import (
    BUILD_DIR,
    FIXTURES_DIR,
    PURIFIER_SWIFT,
    REPO_ROOT,
    compile_and_run_swift,
    init_db,
    run_bridge_harness,
    run_cli_json,
)

WEB_FRAMEWORKS = ("WebKit", "AppKit", "AVFoundation", "SwiftUI")


def _run_bridge(
    *,
    page_url: str,
    actions: list[dict[str, Any]],
    html: str = "<html><head><title>新东方在线雅思</title></head><body></body></html>",
    page_title: str | None = None,
    next_data: dict[str, Any] | None = None,
    initial_ready_state: str = "complete",
    initial_body_null: bool = False,
    enable_media_handler: bool = False,
    enable_mutation_observer: bool = False,
) -> dict[str, Any]:
    payload: dict[str, Any] = {
        "pageUrl": page_url,
        "html": html,
        "actions": actions,
        "initialReadyState": initial_ready_state,
        "initialBodyNull": initial_body_null,
        "enableMediaHandler": enable_media_handler,
        "enableMutationObserver": enable_mutation_observer,
    }
    if page_title is not None:
        payload["pageTitle"] = page_title
    if next_data is not None:
        payload["nextData"] = next_data
    return run_bridge_harness(payload, timeout=15.0)


def _invoke_cli(subcommand: str, payload: Any, env: dict[str, str] | None = None) -> Any:
    return run_cli_json(subcommand, payload=payload, extra_env=env, timeout=15.0)


def _fetch(url: str, body: Any, **extra: Any) -> dict[str, Any]:
    return {"type": "fetch", "url": url, "responseBody": body, **extra}


def _result_fetch(
    tid: int,
    data: Any = None,
    *,
    base: str = "/chuguoapi/ielts/study/getTestResultInfoByResultId?testResultId=",
) -> dict[str, Any]:
    return _fetch(f"{base}{tid}", {"code": 0, "data": data if data is not None else [{"userAnswer": ["A"]}]})


def _nack(fp: str, status: str = "incomplete") -> dict[str, Any]:
    return {"type": "notifyAutoCaptureResult", "fingerprint": fp, "status": status}


def _exhaust_nacks(fp: str) -> list[dict[str, Any]]:
    return [
        _nack(fp),
        {"type": "advance", "ms": 1100},
        _nack(fp),
        {"type": "advance", "ms": 2100},
        _nack(fp),
        {"type": "advance", "ms": 4100},
        _nack(fp),
    ]


def _captures(res: dict[str, Any]) -> list[dict[str, Any]]:
    return [
        m["message"]
        for m in res["autoCaptureMessages"]
        if isinstance(m.get("message"), dict) and m["message"].get("event") != "autoCaptureFailed"
    ]


def _media_urls(outcome: dict[str, Any], *, kind: str | None = None, sl: slice | None = None) -> list[str]:
    msgs = outcome["mediaDiscoveredMessages"][sl] if sl is not None else outcome["mediaDiscoveredMessages"]
    return [item["url"] for entry in msgs for item in entry["message"]["urls"] if kind is None or item["kind"] == kind]


def _load_fixture(name: str) -> dict[str, Any]:
    return json.loads((FIXTURES_DIR / name).read_text(encoding="utf-8"))


PURIFIER_SWIPER_PROBE_JS = r"""
const vm = require("vm");
let currentHref = "https://liuxue.koolearn.com/ielts/practice/listen/";
let stopCalls = 0;
const subscribers = new Map();
const swipers = [
  {
    nodeType: 1,
    tagName: "DIV",
    className: "swiper-container",
    isConnected: true,
    swiper: {
      autoplay: {
        stop() {
          stopCalls += 1;
        },
      },
    },
    attributes: {},
    setAttribute(k, v) {
      this.attributes[k] = v;
    },
    removeAttribute(k) {
      delete this.attributes[k];
    },
    getAttribute(k) {
      return this.attributes[k] || null;
    },
    closest() {
      return null;
    },
    querySelectorAll() {
      return [];
    },
    matches() {
      return false;
    },
  },
];
const bodyNode = {
  nodeType: 1,
  tagName: "BODY",
  isConnected: true,
  querySelectorAll(sel) {
    return String(sel).includes("swiper") ? swipers.filter((s) => s.isConnected) : [];
  },
  querySelector() {
    return null;
  },
};
const sandbox = {
  URL,
  console,
  setTimeout(fn) {
    fn();
    return 1;
  },
  clearTimeout() {},
  requestAnimationFrame(fn) {
    fn();
    return 1;
  },
  cancelAnimationFrame() {},
  location: {
    get href() {
      return currentHref;
    },
    hostname: "liuxue.koolearn.com",
    get pathname() {
      return new URL(currentHref).pathname;
    },
  },
  history: {
    pushState(_s, _t, u) {
      currentHref = new URL(u, currentHref).href;
    },
    replaceState(_s, _t, u) {
      currentHref = new URL(u, currentHref).href;
    },
  },
  document: {
    readyState: "complete",
    body: bodyNode,
    querySelectorAll: (s) => bodyNode.querySelectorAll(s),
    querySelector: () => null,
    addEventListener() {},
    documentElement: {
      classList: {
        _s: new Set(["ielts-wb-pure"]),
        contains(c) {
          return this._s.has(c);
        },
        add(c) {
          this._s.add(c);
        },
        remove(c) {
          this._s.delete(c);
        },
        toggle(c, f) {
          const shouldAdd = f === undefined ? !this._s.has(c) : f;
          if (shouldAdd) this._s.add(c);
          else this._s.delete(c);
        },
      },
    },
  },
  __ieltsWorkbenchDomObserver: {
    subscribeBodySubtree(id, cb) {
      subscribers.set(id, cb);
    },
    unsubscribeBodySubtree(id) {
      subscribers.delete(id);
    },
  },
  addEventListener() {},
};
sandbox.window = sandbox;
sandbox.globalThis = sandbox;
vm.createContext(sandbox);
vm.runInContext(process.argv[1], sandbox);
const beforeDetach = sandbox.__ieltsWbPurifierStats.pausedSwipersCount;
swipers[0].isConnected = false;
sandbox.__ieltsWorkbenchPrunePurifierCaches();
process.stdout.write(
  JSON.stringify({
    stopCalls,
    beforeDetach,
    afterPrune: sandbox.__ieltsWbPurifierStats.pausedSwipersCount,
    subscribedPurifier: subscribers.has("purifier"),
  })
);
"""


class TestAutoCaptureResilience:
    def test_completeness_tier_upgrade_re_dispatches_when_question_data_arrives_late(self) -> None:
        r_data = [{"childQuestionCode": "q1", "userAnswer": ["A"], "userResults": ["1"]}]
        outcome = _run_bridge(
            page_url="https://liuxue.koolearn.com/ielts/listen/result/?id=4202&test=9981",
            html="<html><head><title>加载中</title></head><body><div>Loading...</div></body></html>",
            actions=[
                _result_fetch(9981, r_data),
                {"type": "advance", "ms": 1000},
                {"type": "checkpoint", "name": "after_tier1"},
                _fetch(
                    "/chuguoapi/ielts/question/getQuestionData?id=4202",
                    {
                        "code": 0,
                        "data": {
                            "questionInfo": {
                                "id": 4202,
                                "ieltsName": "剑16 Test 1 Part 2",
                                "audioUrl": "https://chuguo-cos.koocdn.com/ielts/p2.mp3",
                                "stem": "<p>" + ("listening passage context " * 15) + "</p>",
                            }
                        },
                    },
                ),
                {"type": "advance", "ms": 1000},
                {"type": "checkpoint", "name": "after_tier_upgrade"},
                _result_fetch(9981, r_data),
                {"type": "advance", "ms": 1500},
                {"type": "checkpoint", "name": "after_duplicate_same_tier"},
            ],
        )
        cp = outcome["checkpoints"]
        assert cp["after_tier1"]["messageCount"] == 1
        assert cp["after_tier_upgrade"]["messageCount"] == 2
        assert cp["after_duplicate_same_tier"]["messageCount"] == 2
        assert any(
            "getQuestionData" in e["url"]
            for e in outcome["autoCaptureMessages"][1]["message"]["payload"]["network_cache"]
        )

    def test_nack_and_reset_fingerprint_unlock_retry_and_guided_backfill(self) -> None:
        fp = "koolearn:listening:result:9981"
        outcome = _run_bridge(
            page_url="https://liuxue.koolearn.com/ielts/listen/result/?id=4202&test=9981",
            html="<html><head><title>剑16 Test 1 Part 2</title></head><body><h1>剑16 Test 1 Part 2</h1></body></html>",
            actions=[
                _result_fetch(9981),
                {"type": "advance", "ms": 1000},
                {"type": "checkpoint", "name": "initial_dispatch"},
                _nack(fp),
                {"type": "advance", "ms": 1200},
                {"type": "checkpoint", "name": "after_nack_retry"},
                {"type": "resetFingerprint", "fingerprint": fp},
                {"type": "pushState", "url": "/ielts/practice/listen/"},
                {"type": "pushState", "url": "/ielts/listen/result/?id=4202&test=9981"},
                _result_fetch(9981),
                {"type": "advance", "ms": 1000},
                {"type": "checkpoint", "name": "after_backfill_reset"},
            ],
        )
        cp = outcome["checkpoints"]
        assert cp["initial_dispatch"]["messageCount"] == 1
        assert cp["after_nack_retry"]["messageCount"] == 2
        assert cp["after_backfill_reset"]["messageCount"] == 3

    def test_deferred_status_arms_zero_timers_and_incomplete_retry_cap_stops_after_three_retries(self) -> None:
        deferred = _run_bridge(
            page_url="https://liuxue.koolearn.com/ielts/listen/result/?id=4202&test=9982",
            html="<html><head><title>剑16 Test 1 Part 2</title></head><body><h1>剑16 Test 1 Part 2</h1></body></html>",
            actions=[
                _result_fetch(9982),
                {"type": "advance", "ms": 1000},
                {"type": "checkpoint", "name": "initial"},
                _nack("koolearn:listening:result:9982", "deferred"),
                {"type": "checkpoint", "name": "right_after_deferred"},
                {"type": "advance", "ms": 10000},
                {"type": "checkpoint", "name": "after_10s_deferred"},
                _fetch(
                    "/chuguoapi/ielts/question/getQuestionData?id=4202",
                    {
                        "code": 0,
                        "data": {
                            "questionInfo": {
                                "id": 4202,
                                "ieltsName": "剑16 Test 1 Part 2",
                                "audioUrl": "https://chuguo-cos.koocdn.com/ielts/p2.mp3",
                                "stem": "<p>" + ("listening context " * 20) + "</p>",
                            }
                        },
                    },
                ),
                {"type": "advance", "ms": 1000},
                {"type": "checkpoint", "name": "after_tier_upgrade"},
            ],
        )
        dcp = deferred["checkpoints"]
        assert dcp["initial"]["messageCount"] == 1
        assert dcp["right_after_deferred"]["activeTimers"] == 0
        assert dcp["after_10s_deferred"]["messageCount"] == 1
        assert dcp["after_tier_upgrade"]["messageCount"] == 2

        fp = "koolearn:listening:result:9983"
        incomplete = _run_bridge(
            page_url="https://liuxue.koolearn.com/ielts/listen/result/?id=4202&test=9983",
            html="<html><head><title>加载中</title></head><body><div>Loading...</div></body></html>",
            actions=[
                _result_fetch(9983),
                {"type": "advance", "ms": 1000},
                {"type": "checkpoint", "name": "initial"},
                _nack(fp),
                {"type": "advance", "ms": 1100},
                {"type": "checkpoint", "name": "after_retry1"},
                _nack(fp),
                {"type": "advance", "ms": 2100},
                {"type": "checkpoint", "name": "after_retry2"},
                _nack(fp),
                {"type": "advance", "ms": 4100},
                {"type": "checkpoint", "name": "after_retry3"},
                _nack(fp),
                {"type": "checkpoint", "name": "after_cap_exhausted"},
                {"type": "advance", "ms": 30000},
                {"type": "checkpoint", "name": "after_30s_idle"},
                _fetch(
                    "/chuguoapi/ielts/question/getQuestionData?id=4202",
                    {
                        "code": 0,
                        "data": {
                            "questionInfo": {
                                "id": 4202,
                                "ieltsName": "剑16 Test 1 Part 2",
                                "stem": "<p>Full stem hydrated late.</p>",
                            }
                        },
                    },
                ),
                {"type": "advance", "ms": 1000},
                {"type": "checkpoint", "name": "after_new_network_reset"},
            ],
        )
        icp = incomplete["checkpoints"]
        assert [
            icp[k]["captureCount"]
            for k in (
                "initial",
                "after_retry1",
                "after_retry2",
                "after_retry3",
                "after_30s_idle",
                "after_new_network_reset",
            )
        ] == [1, 2, 3, 4, 4, 5]
        assert icp["after_cap_exhausted"]["activeTimers"] == 0
        assert icp["after_cap_exhausted"]["failureCount"] == 1
        assert icp["after_30s_idle"]["failureCount"] == 1

        failure = incomplete["autoCaptureFailureMessages"][0]["message"]
        assert failure["event"] == "autoCaptureFailed"
        assert failure["reason"] == "incomplete_exhausted"
        assert failure["fingerprint"] == fp
        assert failure["pageKind"] == "listening_result"
        assert failure["retries"] == 3
        assert "/ielts/listen/result/" in failure["url"]

    def test_auto_capture_failed_dedup_and_retry_auto_capture_recovery(self) -> None:
        fp = "koolearn:listening:result:9984"
        outcome = _run_bridge(
            page_url="https://liuxue.koolearn.com/ielts/listen/result/?id=4202&test=9984",
            html="<html><head><title>剑16 Test 1 Part 2</title></head><body><h1>剑16 Test 1 Part 2</h1></body></html>",
            actions=[
                _result_fetch(9984),
                {"type": "advance", "ms": 1000},
                *_exhaust_nacks(fp),
                _nack(fp),
                {"type": "checkpoint", "name": "after_exhausted"},
                {"type": "retryAutoCapture"},
                {"type": "checkpoint", "name": "right_after_retry"},
                _nack(fp, "accepted"),
                {"type": "advance", "ms": 12000},
                {"type": "checkpoint", "name": "after_recovery_accepted"},
            ],
        )
        cp = outcome["checkpoints"]
        assert cp["after_exhausted"]["captureCount"] == 4
        assert cp["after_exhausted"]["failureCount"] == 1
        assert cp["right_after_retry"]["captureCount"] == 5
        assert cp["after_recovery_accepted"]["captureCount"] == 5
        assert cp["after_recovery_accepted"]["failureCount"] == 1

        wfp = "koolearn:writing:note:77801"
        write_out = _run_bridge(
            page_url="https://liuxue.koolearn.com/ielts/write/answer/?id=12452",
            html="<html><head><title>剑16 Test 1 Task 2</title></head><body><textarea>Essay body.</textarea></body></html>",
            actions=[
                _fetch(
                    "/chuguoapi/ielts/writeModelEssay/saveUserNote",
                    {"code": 0, "data": {"writingNoteId": 77801, "status": 1}},
                    method="POST",
                    requestBody={"questionId": 12452, "content": "Essay body.", "status": 1},
                ),
                {"type": "advance", "ms": 1000},
                *_exhaust_nacks(wfp),
                {"type": "checkpoint", "name": "after_writing_exhausted"},
                {"type": "retryAutoCapture"},
                {"type": "checkpoint", "name": "after_writing_retry"},
            ],
        )
        wcp = write_out["checkpoints"]
        assert wcp["after_writing_exhausted"]["captureCount"] == 4
        assert wcp["after_writing_exhausted"]["failureCount"] == 1
        assert wcp["after_writing_retry"]["captureCount"] == 5
        wf = write_out["autoCaptureFailureMessages"][0]["message"]
        assert wf["event"] == "autoCaptureFailed"
        assert wf["reason"] == "incomplete_exhausted"
        assert wf["pageKind"] == "writing_submit"
        assert wf["fingerprint"] == wfp
        assert wf["retries"] == 3

    def test_dom_observer_timeout_emits_only_on_result_routes_and_skips_when_accepted_or_non_result(self) -> None:
        timeout_out = _run_bridge(
            page_url="https://liuxue.koolearn.com/ielts/read/result/?test=88101",
            html="<html><head><title>加载中</title></head><body><div>Loading...</div></body></html>",
            enable_mutation_observer=True,
            actions=[
                {"type": "advance", "ms": 9500},
                {"type": "checkpoint", "name": "before_10s"},
                {"type": "advance", "ms": 1000},
                {"type": "checkpoint", "name": "after_10s"},
                {"type": "advance", "ms": 15000},
                {"type": "checkpoint", "name": "after_25s"},
                _result_fetch(88101, [{"userAnswer": ["TRUE"]}]),
                {"type": "retryAutoCapture"},
                {"type": "checkpoint", "name": "after_manual_retry"},
            ],
        )
        tcp = timeout_out["checkpoints"]
        assert tcp["before_10s"]["failureCount"] == 0
        assert tcp["after_10s"]["failureCount"] == 1
        assert tcp["after_25s"]["failureCount"] == 1
        assert tcp["after_manual_retry"]["captureCount"] == 1
        tev = timeout_out["autoCaptureFailureMessages"][0]["message"]
        assert tev["event"] == "autoCaptureFailed"
        assert tev["reason"] == "dom_observer_timeout"
        assert tev["pageKind"] == "reading_result"
        assert "/ielts/read/result/" in tev["url"]

        accepted_out = _run_bridge(
            page_url="https://liuxue.koolearn.com/ielts/listen/result/?test=88102",
            html="<html><head><title>剑16 Test 1 Part 1</title></head><body><h1>剑16 Test 1 Part 1</h1></body></html>",
            enable_mutation_observer=True,
            actions=[
                _result_fetch(88102),
                {"type": "advance", "ms": 1000},
                _nack("koolearn:listening:result:88102", "accepted"),
                {"type": "advance", "ms": 15000},
            ],
        )
        assert accepted_out["autoCaptureFailureMessages"] == []

        for url in (
            "https://liuxue.koolearn.com/ielts/practice/listen/",
            "https://login.koolearn.com/sso/login",
            "https://liuxue.koolearn.com/ielts/listen/end/?test=88103",
            "https://liuxue.koolearn.com/ielts/listen/answer/?id=4202",
            "https://liuxue.koolearn.com/ielts/write/answer/?id=12452",
            "https://liuxue.koolearn.com/ielts/newmock/result/?test=55001",
        ):
            non_res = _run_bridge(
                page_url=url,
                html="<html><body><div>Page</div></body></html>",
                enable_mutation_observer=True,
                actions=[{"type": "advance", "ms": 15000}, *([_nack("koolearn:listening:result:999")] * 4)],
            )
            assert non_res["autoCaptureFailureMessages"] == [], f"Non-result route {url} emitted failure"

    def test_multipart_mock_lazy_tabs_upgrade_past_tier3_when_parts_2_to_4_load(self) -> None:
        def make_part(part_num: int, skill: str, q_start: int, q_end: int) -> dict[str, Any]:
            is_l = skill == "listen"
            prefix = "tl" if is_l else "yd"
            label = f"Part {part_num}" if is_l else f"Passage {part_num}"
            info: dict[str, Any] = {
                "id": (9100 if is_l else 9200) + part_num,
                "category": skill,
                "ieltsName": f"剑18 模考1 {label}",
                "questionName": label,
                "serialNumber": f"ielts--mock1_{prefix}_p{part_num}",
                "stem": "<p>" + (f"{label} context " * 15) + "</p>",
                "questionIndex": [{"displayName": str(q)} for q in range(q_start, q_end + 1)],
                "question": {
                    "children": [
                        {
                            "serialNumber": f"mock1_{prefix}_p{part_num}_q{q}",
                            "questionType": "listening_gap_filling" if is_l else "reading_gap_filling",
                            "question": {
                                "stem": f"<p>{q} Blank {{{{response}}}}.</p>",
                                "validation": {"valid_response": {"value": [f"{'ans' if is_l else 'r'}{q}"]}},
                            },
                        }
                        for q in range(q_start, q_end + 1)
                    ]
                },
            }
            if is_l:
                info["audioUrl"] = f"https://chuguo-cos.koocdn.com/ielts/mock1_p{part_num}.mp3"
                info["lyric"] = [
                    {"sortNum": 1, "startTime": 0, "endTime": 5000, "entext": f"Part {part_num} audio script."}
                ]
            return {"code": 0, "data": {"questionInfo": info}}

        listen_actions: list[dict[str, Any]] = [
            _result_fetch(
                55010,
                [
                    {"childQuestionCode": f"mock1_tl_p{p}_q{q}", "userAnswer": [f"ans{q}"], "userResults": ["1"]}
                    for p in range(1, 5)
                    for q in range((p - 1) * 10 + 1, p * 10 + 1)
                ],
            ),
        ]
        for p in range(1, 5):
            listen_actions.extend(
                [
                    _fetch(
                        f"/chuguoapi/ielts/mockTest/question/getQuestionByCode?questionCode=ielts--mock1_tl_p{p}",
                        make_part(p, "listen", (p - 1) * 10 + 1, p * 10),
                    ),
                    {"type": "advance", "ms": 1000},
                    {"type": "checkpoint", "name": f"after_part{p}"},
                ]
            )
        listen_actions.extend(
            [
                _fetch(
                    "/chuguoapi/ielts/mockTest/question/getQuestionByCode?questionCode=ielts--mock1_tl_p1",
                    make_part(1, "listen", 1, 10),
                ),
                {"type": "advance", "ms": 1500},
                {"type": "checkpoint", "name": "after_reclick_part1"},
            ]
        )
        outcome = _run_bridge(
            page_url="https://liuxue.koolearn.com/ielts/newmock/analysis/listen/?test=55010",
            html="<html><head><title>剑18 模考1 听力解析</title></head><body><h1>剑18 模考1</h1></body></html>",
            actions=listen_actions,
        )
        lcp = outcome["checkpoints"]
        assert [
            lcp[k]["captureCount"]
            for k in ("after_part1", "after_part2", "after_part3", "after_part4", "after_reclick_part1")
        ] == [1, 2, 3, 4, 4]
        final_payload = outcome["autoCaptureMessages"][3]["message"]["payload"]
        all_urls = [e["url"] for e in final_payload["network_cache"] + final_payload["pinned_cache"]]
        for p in range(1, 5):
            assert any(f"ielts--mock1_tl_p{p}" in u for u in all_urls), f"Part {p} missing"

        read_actions: list[dict[str, Any]] = [
            _result_fetch(55011, [{"childQuestionCode": "mock1_yd_p1_q1", "userAnswer": ["r1"], "userResults": ["1"]}]),
        ]
        for p, qs, qe in ((1, 1, 13), (2, 14, 26), (3, 27, 40)):
            read_actions.extend(
                [
                    _fetch(
                        f"/chuguoapi/ielts/mockTest/question/getQuestionByCode?questionCode=ielts--mock1_yd_p{p}",
                        make_part(p, "read", qs, qe),
                    ),
                    {"type": "advance", "ms": 1000},
                    {"type": "checkpoint", "name": f"read_p{p}"},
                ]
            )
        read_out = _run_bridge(
            page_url="https://liuxue.koolearn.com/ielts/newmock/analysis/read/?test=55011",
            html="<html><head><title>剑18 模考1 阅读解析</title></head><body><h1>剑18 模考1</h1></body></html>",
            actions=read_actions,
        )
        assert [read_out["checkpoints"][f"read_p{p}"]["captureCount"] for p in (1, 2, 3)] == [1, 2, 3]

    def test_cold_load_ssr_result_and_writing_report_auto_capture_without_pushstate(self) -> None:
        rows_html = "".join(
            f'<div class="question-item" data-qnum="{i}" data-part="1"><span class="q-num">{i}</span>'
            f'<span class="user-answer">TRUE</span><span class="correct-answer">TRUE</span></div>'
            for i in range(1, 14)
        )
        read_ssr = _run_bridge(
            page_url="https://liuxue.koolearn.com/ielts/read/result/?test=7742",
            html=f"<html><head><title>剑16 Test 1 Passage 1</title></head><body><h1>剑16 Test 1 Passage 1</h1>{rows_html}</body></html>",
            initial_ready_state="loading",
            actions=[{"type": "domContentLoaded"}, {"type": "advance", "ms": 1200}],
        )
        assert len(read_ssr["autoCaptureMessages"]) == 1
        assert "7742" in read_ssr["autoCaptureMessages"][0]["message"]["source_fingerprint"]

        write_ssr = _run_bridge(
            page_url="https://liuxue.koolearn.com/ielts/write/report/8812",
            html=(
                "<html><head><title>剑16 Test 1 Task 2</title></head><body>"
                '<div class="writing-prompt">Some people believe public transport should be free.</div>'
                '<div class="my-answer-warp"><div class="text-box"><p>Free public transit eases congestion.</p>'
                "</div></div></body></html>"
            ),
            initial_ready_state="loading",
            actions=[{"type": "domContentLoaded"}, {"type": "advance", "ms": 1200}],
        )
        assert len(write_ssr["autoCaptureMessages"]) == 1
        assert "8812" in write_ssr["autoCaptureMessages"][0]["message"]["source_fingerprint"]

    def test_fast_post_submit_redirect_flushes_pending_auto_capture_before_leave(self) -> None:
        outcome = _run_bridge(
            page_url="https://liuxue.koolearn.com/ielts/write/answer/?id=12452",
            html=(
                "<html><head><title>剑16 Test 1 Task 2</title></head><body>"
                '<div class="writing-prompt">Discuss both views on remote work.</div>'
                "<textarea>Remote work improves flexibility while requiring strong communication.</textarea></body>"
                "</html>"
            ),
            actions=[
                _fetch(
                    "/chuguoapi/ielts/writeModelEssay/saveUserNote",
                    {"code": 0, "data": {"writingNoteId": 77100, "status": 1}},
                    method="POST",
                    requestBody={"questionId": 12452, "content": "Remote work...", "status": 1},
                ),
                {"type": "advance", "ms": 80},
                {"type": "pushState", "url": "/ielts/practice/write/"},
                {"type": "advance", "ms": 2000},
            ],
        )
        assert len(outcome["autoCaptureMessages"]) == 1
        msg = outcome["autoCaptureMessages"][0]["message"]
        assert "77100" in msg["source_fingerprint"] and "/ielts/write/answer/" in msg["payload"]["source_url"]

    def test_fetch_request_object_with_string_status_one_triggers_writing_auto_capture(self) -> None:
        outcome = _run_bridge(
            page_url="https://liuxue.koolearn.com/ielts/write/answer/?id=12452",
            html=(
                "<html><head><title>剑16 Test 1 Task 2</title></head><body>"
                '<div class="writing-prompt">Discuss renewable energy investments.</div>'
                "<textarea>Renewable energy reduces long-term carbon emissions.</textarea></body></html>"
            ),
            actions=[
                _fetch(
                    "/chuguoapi/ielts/writeModelEssay/saveUserNote",
                    {"code": 0, "data": {"writingNoteId": 88200, "status": "0"}},
                    useRequestObject=True,
                    method="POST",
                    requestBody={"questionId": 12452, "content": "Draft...", "status": "0"},
                ),
                {"type": "advance", "ms": 1500},
                {"type": "checkpoint", "name": "after_draft_request"},
                _fetch(
                    "/chuguoapi/ielts/writeModelEssay/saveUserNote",
                    {"code": 0, "data": {"writingNoteId": 88201, "status": "1"}},
                    useRequestObject=True,
                    method="POST",
                    requestBody={"questionId": 12452, "content": "Final essay...", "status": "1"},
                ),
                {"type": "advance", "ms": 1200},
                {"type": "checkpoint", "name": "after_submit_request"},
            ],
        )
        assert outcome["checkpoints"]["after_draft_request"]["messageCount"] == 0
        assert outcome["checkpoints"]["after_submit_request"]["messageCount"] == 1
        assert "88201" in outcome["autoCaptureMessages"][0]["message"]["source_fingerprint"]

    def test_mock_summary_hub_suppresses_premature_popup_while_analysis_subpage_captures(self) -> None:
        outcome = _run_bridge(
            page_url="https://liuxue.koolearn.com/ielts/newmock/result/?test=55001",
            html="<html><head><title>模考总报告</title></head><body><h1>模考总报告</h1></body></html>",
            actions=[
                _fetch(
                    "/chuguoapi/ielts/mock/getMockReport?testResultId=55001",
                    {"code": 0, "data": {"testResultId": 55001, "labelName": "剑18 模考1"}},
                ),
                {"type": "advance", "ms": 2000},
                {"type": "checkpoint", "name": "on_summary_hub"},
                {"type": "pushState", "url": "/ielts/newmock/analysis/listen/?test=55001"},
                _result_fetch(55001, [{"userAnswer": ["A"], "userResults": ["1"]}]),
                {"type": "advance", "ms": 1200},
                {"type": "checkpoint", "name": "on_analysis_listen"},
            ],
        )
        assert outcome["checkpoints"]["on_summary_hub"]["messageCount"] == 0
        assert outcome["checkpoints"]["on_analysis_listen"]["messageCount"] == 1

    def test_pinned_cache_rescues_question_data_after_twenty_noisy_calls_and_ignores_prefetch_header(self) -> None:
        actions: list[dict[str, Any]] = [
            _fetch(
                "/chuguoapi/ielts/question/getQuestionData?id=4202",
                {"code": 0, "data": {"questionInfo": {"id": 4202, "questionName": "Test 1 Part 2"}}},
            ),
            _fetch(
                "/_next/data/build2026/ielts/listen/answer.json?id=9999",
                {"pageProps": {"question": {"id": "9999", "ieltsName": "剑19 Test 4 Part 4"}}},
                headers={"x-nextjs-prefetch": "1"},
            ),
            *(_fetch(f"/api/question/item/{i}", {"seq": i}) for i in range(1, 21)),
            {"type": "manualCapture", "name": "after_rotation"},
        ]
        outcome = _run_bridge(
            page_url="https://liuxue.koolearn.com/ielts/listen/result/?id=4202&test=90003001", actions=actions
        )
        cap = outcome["captures"]["after_rotation"]
        assert len(cap["network_cache"]) == 15
        assert not any("9999" in e["url"] for e in cap["network_cache"])
        assert any("getQuestionData" in e["url"] for e in cap["pinned_cache"])


class TestDomNoiseEliminationAndProactiveMediaDiscovery:
    def test_hidden_clutter_filtered_and_nested_lyric_wrap_deduplicated_and_multi_chart_extracted(self) -> None:
        html = (
            "<html><head><title>剑16 Test 1 Task 1</title></head><body>"
            '<h1 data-ielts-wb-clutter="1">VIP尊享课程广告</h1><h2 style="display:none">Hidden Promo Heading</h2>'
            "<h1>Real Passage Heading</h1>"
            '<div class="stem-question"><p>Compare the two charts below.</p>'
            '<img src="https://uploadimg.koolearn.com/ielts/chart1.png" alt="Chart 1" />'
            '<img src="https://uploadimg.koolearn.com/ielts/chart2.png" alt="Chart 2" />'
            '<img src="https://img.koocdn.com/vip-04-banner.png" alt="VIP" /></div>'
            "<textarea>Overall, both figures increased sharply over the period.</textarea>"
            '<div class="style_outer_lyric-wrap__abc"><div class="style_inner_lyric-wrap__def">'
            "<p>Speaker: Good morning everyone.</p></div></div>"
            "</body></html>"
        )
        dom = _run_bridge(
            page_url="https://liuxue.koolearn.com/ielts/write/answer/?id=4191",
            html=html,
            actions=[{"type": "manualCapture", "name": "cap"}],
        )["captures"]["cap"]["dom"]
        assert dom["headings"] == ["Real Passage Heading"]
        assert dom["writing"]["image_urls"] == [
            "https://uploadimg.koolearn.com/ielts/chart1.png",
            "https://uploadimg.koolearn.com/ielts/chart2.png",
        ]
        assert len(dom["transcripts"]) == 1 and "Good morning everyone." in dom["transcripts"][0]

    def test_proactive_media_discovery_clones_on_practice_pages_only_and_deduplicates_with_zero_extra_fetches(
        self,
    ) -> None:
        catalog = _run_bridge(
            page_url="https://liuxue.koolearn.com/ielts/practice/listen/",
            html='<html><body><audio src="https://chuguo-cos.koocdn.com/ielts/catalog_preview.mp3"></audio></body></html>',
            enable_media_handler=True,
            actions=[{"type": "advance", "ms": 5000}],
        )
        assert catalog["mediaDiscoveredMessages"] == []
        assert catalog["activeTimers"] == 0
        assert catalog["transportStats"] == {"fetchCalls": 0, "xhrCalls": 0}

        practice = _run_bridge(
            page_url="https://liuxue.koolearn.com/ielts/listen/answer/?id=4202",
            html=(
                "<html><body><div class='stem-question'><img src='https://uploadimg.koolearn.com/ielts/map1.png' />"
                "<img src='https://img.koocdn.com/vip-04.png' alt='VIP' /></div></body></html>"
            ),
            enable_media_handler=True,
            actions=[
                _fetch(
                    "/chuguoapi/ielts/question/getQuestionData?id=4202",
                    {
                        "code": 0,
                        "data": {
                            "questionInfo": {
                                "audioUrl": "https://chuguo-cos.koocdn.com/ielts/cam16_t1_p2.mp3",
                                "stem": '<img src="https://uploadimg.koolearn.com/ielts/map1.png" />',
                            }
                        },
                    },
                ),
                {"type": "newAudio", "url": "https://chuguo-cos.koocdn.com/ielts/cam16_t1_p2.mp3"},
                {"type": "newAudio", "url": "https://chuguo-cos.koocdn.com/ielts/cam16_t1_p3.mp3"},
                {"type": "manualCapture", "name": "cap"},
            ],
        )
        assert practice["transportStats"] == {"fetchCalls": 1, "xhrCalls": 0}
        discovered_pairs = [
            (item["kind"], item["url"])
            for entry in practice["mediaDiscoveredMessages"]
            if entry["message"]["type"] == "media_discovered"
            for item in entry["message"]["urls"]
        ]
        assert len(discovered_pairs) == len(set(discovered_pairs))
        assert {
            ("image", "https://uploadimg.koolearn.com/ielts/map1.png"),
            ("audio", "https://chuguo-cos.koocdn.com/ielts/cam16_t1_p2.mp3"),
            ("audio", "https://chuguo-cos.koocdn.com/ielts/cam16_t1_p3.mp3"),
        }.issubset(set(discovered_pairs))
        assert not any("vip-04" in u for _, u in discovered_pairs)
        obs_audio = practice["captures"]["cap"]["dom"]["observed_audio_urls"]
        assert "https://chuguo-cos.koocdn.com/ielts/cam16_t1_p2.mp3" in obs_audio
        assert "https://chuguo-cos.koocdn.com/ielts/cam16_t1_p3.mp3" in obs_audio

    def test_proactive_audio_discovery_walks_data_pageprops_and_deep_children_audio_info(self) -> None:
        outcome = _run_bridge(
            page_url="https://liuxue.koolearn.com/ielts/listen/answer/?id=4202",
            html="<html><body><div>Listening Practice</div></body></html>",
            enable_media_handler=True,
            actions=[
                _fetch(
                    "/chuguoapi/ielts/question/getQuestionData?id=4202",
                    {
                        "code": 0,
                        "data": {
                            "questionInfo": {
                                "id": 4202,
                                "question": {
                                    "children": [
                                        {
                                            "questionInfo": {
                                                "audioInfo": {
                                                    "url": "https://chuguo-cos.koocdn.com/ielts/deep_child_p1.mp3"
                                                }
                                            }
                                        }
                                    ],
                                    "listeningInfos": [{"url": "https://chuguo-cos.koocdn.com/ielts/list_info_p2.mp3"}],
                                },
                            }
                        },
                    },
                ),
                _fetch(
                    "/_next/data/build2026/ielts/listen/answer.json?id=4202",
                    {"pageProps": {"question": {"id": 4202, "audioUrl": "/upload/ielts/ssr_part3.mp3"}}},
                ),
            ],
        )
        assert {
            "https://chuguo-cos.koocdn.com/ielts/deep_child_p1.mp3",
            "https://chuguo-cos.koocdn.com/ielts/list_info_p2.mp3",
            "https://liuxue.koolearn.com/upload/ielts/ssr_part3.mp3",
        }.issubset(set(_media_urls(outcome, kind="audio")))

    def test_spa_navigation_discovers_pre_pushstate_next_data_and_post_hydration_dom_media(self) -> None:
        outcome = _run_bridge(
            page_url="https://liuxue.koolearn.com/ielts/practice/write/",
            html="<html><body><div>Writing Catalog</div></body></html>",
            enable_media_handler=True,
            actions=[
                _fetch(
                    "/_next/data/build2026/ielts/write/answer.json?id=4191",
                    {
                        "pageProps": {
                            "question": {
                                "id": 4191,
                                "stem": '<p>Chart</p><img src="https://uploadimg.koolearn.com/ielts/spa_chart1.png" />',
                            }
                        }
                    },
                ),
                {"type": "checkpoint", "name": "still_on_catalog"},
                {
                    "type": "pushState",
                    "url": "/ielts/write/answer/?id=4191",
                    "html": "<html><body><div>Hydrating...</div></body></html>",
                },
                {"type": "checkpoint", "name": "right_after_pushstate"},
                {"type": "advance", "ms": 250},
                {
                    "type": "setHtml",
                    "html": "<html><body><div class='stem-question'><img src='/upload/ielts/hydrated_chart2.png' /></div></body></html>",
                },
                {"type": "advance", "ms": 500},
                {"type": "checkpoint", "name": "after_hydration_scan"},
                {
                    "type": "pushState",
                    "url": "/ielts/practice/write/",
                    "html": "<html><body><div>Writing Catalog</div></body></html>",
                },
                {"type": "checkpoint", "name": "back_on_catalog"},
            ],
        )
        cp = outcome["checkpoints"]
        assert cp["still_on_catalog"]["mediaCount"] == 0
        assert cp["right_after_pushstate"]["mediaCount"] >= 1
        assert cp["back_on_catalog"]["activeTimers"] == 0
        assert {
            "https://uploadimg.koolearn.com/ielts/spa_chart1.png",
            "https://liuxue.koolearn.com/upload/ielts/hydrated_chart2.png",
        }.issubset(set(_media_urls(outcome, kind="image")))

    def test_zero_arg_new_audio_preserves_empty_arguments_without_undefined_src(self) -> None:
        outcome = _run_bridge(
            page_url="https://liuxue.koolearn.com/ielts/listen/answer/?id=4202",
            html="<html><body><div>Listening</div></body></html>",
            enable_media_handler=True,
            actions=[
                {"type": "newAudioNoArg"},
                {"type": "newAudio", "url": "https://chuguo-cos.koocdn.com/ielts/p4.mp3"},
            ],
        )
        calls = outcome["audioCtorCalls"]
        assert len(calls) == 2
        assert calls[0]["argCount"] == 0
        assert calls[0]["hadUndefinedArg"] is False
        assert calls[0]["src"] == ""
        assert (calls[1]["argCount"], calls[1]["src"]) == (1, "https://chuguo-cos.koocdn.com/ielts/p4.mp3")
        assert _media_urls(outcome, kind="audio") == ["https://chuguo-cos.koocdn.com/ielts/p4.mp3"]

    def test_cross_passage_hover_prefetch_never_emits_media_for_unopened_passage(self) -> None:
        outcome = _run_bridge(
            page_url="https://liuxue.koolearn.com/ielts/listen/answer/?id=4202",
            html="<html><body><div>Active Listening 4202</div></body></html>",
            enable_media_handler=True,
            actions=[
                _fetch(
                    "/chuguoapi/ielts/question/getQuestionData?id=4202",
                    {
                        "code": 0,
                        "data": {
                            "questionInfo": {
                                "id": 4202,
                                "audioUrl": "https://chuguo-cos.koocdn.com/ielts/active_4202.mp3",
                            }
                        },
                    },
                ),
                _fetch(
                    "/_next/data/build2026/ielts/listen/answer.json?id=4203",
                    {
                        "pageProps": {
                            "question": {
                                "id": 4203,
                                "audioUrl": "https://chuguo-cos.koocdn.com/ielts/hovered_4203.mp3",
                                "stem": '<img src="https://uploadimg.koolearn.com/ielts/hovered_4203_map.png" />',
                            }
                        }
                    },
                ),
                _fetch(
                    "/chuguoapi/ielts/question/getQuestionData?id=4204",
                    {
                        "code": 0,
                        "data": {
                            "questionInfo": {
                                "id": 4204,
                                "audioUrl": "https://chuguo-cos.koocdn.com/ielts/other_4204.mp3",
                            }
                        },
                    },
                ),
                {"type": "checkpoint", "name": "still_on_4202"},
                {
                    "type": "pushState",
                    "url": "/ielts/listen/answer/?id=4203",
                    "html": "<html><body><div>Active Listening 4203</div></body></html>",
                },
                {"type": "checkpoint", "name": "after_navigating_to_4203"},
                {
                    "type": "pushState",
                    "url": "/ielts/listen/answer/?id=4202",
                    "html": "<html><body><div>Active Listening 4202</div></body></html>",
                },
                {"type": "checkpoint", "name": "after_returning_to_4202"},
            ],
        )
        c1 = outcome["checkpoints"]["still_on_4202"]["mediaCount"]
        c2 = outcome["checkpoints"]["after_navigating_to_4203"]["mediaCount"]
        c3 = outcome["checkpoints"]["after_returning_to_4202"]["mediaCount"]
        assert c1 == 1
        assert c2 > c1
        assert c3 > c2
        assert set(_media_urls(outcome, sl=slice(0, c1))) == {"https://chuguo-cos.koocdn.com/ielts/active_4202.mp3"}
        urls_4203 = set(_media_urls(outcome, sl=slice(c1, c2)))
        assert {
            "https://chuguo-cos.koocdn.com/ielts/hovered_4203.mp3",
            "https://uploadimg.koolearn.com/ielts/hovered_4203_map.png",
        }.issubset(urls_4203)
        assert "https://chuguo-cos.koocdn.com/ielts/other_4204.mp3" not in urls_4203
        assert "https://chuguo-cos.koocdn.com/ielts/active_4202.mp3" in set(_media_urls(outcome, sl=slice(c2, c3)))


class TestParserCompletenessAndPrecision:
    def test_cam16_listening_resilience_fixture_multi_mcq_map_image_table_entities_and_variants(self) -> None:
        parsed = _invoke_cli("parse-capture", _load_fixture("koolearn_cam16_listening_resilience_payload.json"))
        assert parsed["mode"] == "structured"
        assert parsed["skill"] == "listening"
        assert parsed["test_name"] == "剑16 Test 1 Part 2"
        assert parsed["total_questions"] == 6
        assert parsed["raw_score"] == 4
        assert "剑19" not in parsed["test_name"]

        by_q = {item["q_num"]: item for item in parsed["items"]}
        for q, corr, usr, ok in [
            (15, "H;h;", "h", True),
            (16, "G;g;", "F", False),
            (21, "C", "C", True),
            (22, "E", "B", False),
            (23, "practice;practise;", "practise", True),
            (24, "harbour;harbor;", "harbor", True),
        ]:
            assert by_q[q]["correct_answer"] == corr
            assert by_q[q]["user_answer"] == usr
            assert by_q[q]["is_correct"] == ok
        assert by_q[21]["question_type"] == "multi_mcq"
        assert "A-G." in by_q[15]["question_text"] and "A-G ." not in by_q[15]["question_text"]
        for tok in (" | ", "£50", "...", "Architect’s", "23 ___,"):
            assert tok in by_q[23]["question_text"]

        assert len(parsed["materials"]) >= 1
        imgs = [
            u for m in parsed["materials"] for g in m.get("question_groups", []) for u in (g.get("image_urls") or [])
        ]
        assert "https://uploadimg.koolearn.com/ielts/cam16_t1_p2_map.png" in imgs
        assert not any("vip-04" in u for u in imgs)

    def test_cam16_writing_two_charts_c16_t1_t1_title_and_html_paragraphs(self) -> None:
        parsed = _invoke_cli("parse-capture", _load_fixture("koolearn_writing_cam16_two_charts_payload.json"))
        assert parsed["mode"] == "structured"
        assert parsed["skill"] == "writing"
        assert parsed["task_type"] == "task1"
        assert parsed["test_name"] == "剑16 Test 1 Task 1"
        assert parsed["duration_sec"] == 1210
        assert parsed["image_url"] == "https://uploadimg.koolearn.com/ielts/c16_t1_t1_chart1.png"
        assert parsed["extra_image_urls"] == ["https://uploadimg.koolearn.com/ielts/c16_t1_t1_chart2.png"]
        assert parsed["source_url"] == "https://liuxue.koolearn.com/ielts/write/result/?id=4191&test=55601"
        assert "<p>" not in parsed["essay_text"]
        assert "\n\n" in parsed["essay_text"]
        assert "Old incomplete draft" not in parsed["essay_text"]

    def test_pinned_cache_rescues_structured_parse_when_ring_buffer_evicted_question_data(self) -> None:
        fixture = _load_fixture("koolearn_cam16_listening_resilience_payload.json")
        fixture["pinned_cache"] = [
            e for e in fixture["network_cache"] if "getQuestionData" in e["url"] or "getIeltsTreeName" in e["url"]
        ]
        fixture["network_cache"] = [e for e in fixture["network_cache"] if "getTestResultInfoByResultId" in e["url"]]
        parsed = _invoke_cli("parse-capture", fixture)
        assert parsed["mode"] == "structured"
        assert parsed["skill"] == "listening"
        assert parsed["test_name"] == "剑16 Test 1 Part 2"
        assert parsed["total_questions"] == 6
        assert parsed["raw_score"] == 4

    def test_root_relative_audio_and_image_urls_resolve_against_source_origin(self) -> None:
        listening = _load_fixture("koolearn_cam16_listening_resilience_payload.json")
        listening["source_url"] = "https://ielts.koolearn.com/ielts/listen/result/?id=4202&test=90003001"
        for entry in listening["network_cache"]:
            if "getQuestionData" in entry["url"]:
                qi = entry["body"]["data"]["questionInfo"]
                qi["audioUrl"] = "/upload/ielts/cam16_t1_p2_rel.mp3"
                qi["question"]["children"][1]["question"]["stem"] = qi["question"]["children"][1]["question"][
                    "stem"
                ].replace(
                    "https://uploadimg.koolearn.com/ielts/cam16_t1_p2_map.png", "/upload/ielts/cam16_t1_p2_map_rel.png"
                )
        listening["dom"]["observed_audio_urls"] = ["/upload/ielts/cam16_t1_p2_rel.mp3"]

        pl = _invoke_cli("parse-capture", listening)
        assert pl["mode"] == "structured"
        assert pl["materials"][0]["audio_url"] == "https://ielts.koolearn.com/upload/ielts/cam16_t1_p2_rel.mp3"
        assert "https://ielts.koolearn.com/upload/ielts/cam16_t1_p2_map_rel.png" in [
            u for m in pl["materials"] for g in m.get("question_groups", []) for u in (g.get("image_urls") or [])
        ]

        writing = _load_fixture("koolearn_writing_cam16_two_charts_payload.json")
        for entry in writing["network_cache"]:
            if "getQuestionData" in entry["url"]:
                entry["body"]["data"]["questionInfo"]["stem"] = (
                    '<p>Compare the two charts.</p><img src="/upload/ielts/c16_t1_t1_chart1_rel.png" />'
                    '<img src="/upload/ielts/c16_t1_t1_chart2_rel.png" />'
                )
        writing["dom"]["writing"] = {
            "image_url": "/upload/ielts/c16_t1_t1_chart1_rel.png",
            "image_urls": ["/upload/ielts/c16_t1_t1_chart1_rel.png", "/upload/ielts/c16_t1_t1_chart2_rel.png"],
        }
        pw = _invoke_cli("parse-capture", writing)
        assert pw["mode"] == "structured"
        assert pw["image_url"] == "https://liuxue.koolearn.com/upload/ielts/c16_t1_t1_chart1_rel.png"
        assert pw["extra_image_urls"] == ["https://liuxue.koolearn.com/upload/ielts/c16_t1_t1_chart2_rel.png"]


class TestProactiveMediaPersistenceContract:
    def test_proactively_indexed_media_survives_orphan_pruning_and_hits_cache_instantly(self, tmp_path: Path) -> None:
        db_path = tmp_path / "proactive_media.db"
        env = {"IELTS_DB_PATH": str(db_path)}
        init_db(db_path)

        remote_audio = "https://chuguo-cos.koocdn.com/ielts/cam16_t1_p2.mp3"
        fake_mp3 = base64.b64encode(b"ID3\x03\x00\x00\x00\x00\x00\x00\x00" + b"\x00" * 64).decode("ascii")
        rel_path = _invoke_cli(
            "attachment-index",
            {
                "action": "save",
                "kind": "audio",
                "base64": fake_mp3,
                "file_extension": "mp3",
                "remote_url": remote_audio,
            },
            env=env,
        )["relative_path"]
        assert rel_path.startswith("attachments/audio/")
        assert (
            _invoke_cli("attachment-index", {"action": "lookup", "remote_url": remote_audio}, env=env)["relative_path"]
            == rel_path
        )
        assert (
            _invoke_cli(
                "attachment-index",
                {"action": "lookup", "remote_url": remote_audio.replace("https://", "http://")},
                env=env,
            )["relative_path"]
            == rel_path
        )
        assert _invoke_cli("attachment-prune", {"minimum_age_seconds": 0}, env=env)["deleted"] == 0
        abs_file = tmp_path / rel_path
        assert abs_file.exists() and abs_file.stat().st_size > 0


class TestStage3ZeroManualCaptureStability:
    def test_writing_submit_after_listening_never_hijacks_stale_listening_fingerprint(self) -> None:
        writing_essay = (
            "Modern cities face rapid demographic shifts and mounting infrastructure demands. "
            "While public transit investment requires substantial initial capital, long-term economic "
            "and environmental benefits outweigh short-term budgetary concerns across urban regions."
        )
        writing_html = (
            "<html><head><title>剑19 Test 2 Writing Task 2</title></head><body>"
            '<div class="writing-prompt">Some people think governments should invest more in railways than roads.</div>'
            f'<textarea class="writing-editor">{writing_essay}</textarea></body></html>'
        )
        res = _run_bridge(
            page_url="https://liuxue.koolearn.com/ielts/listen/result/?id=12401&test=999111",
            html="<html><head><title>剑19 Test 1 Listening Part 1</title></head><body><h1>Listening Result</h1></body></html>",
            enable_mutation_observer=True,
            actions=[
                _fetch(
                    "/chuguoapi/ielts/result/getTestResultInfoByResultId?resultId=999111",
                    {
                        "code": 0,
                        "data": {
                            "testResultId": 999111,
                            "score": 8,
                            "testResultProcessVos": [
                                {
                                    "childQuestionCode": "G1",
                                    "userAnswer": json.dumps(["library"]),
                                    "userResults": ["1"],
                                }
                            ],
                        },
                    },
                ),
                {"type": "advance", "ms": 300},
                {
                    "type": "pushState",
                    "url": "https://liuxue.koolearn.com/ielts/write/answer/?id=12452",
                    "html": writing_html,
                    "pageTitle": "剑19 Test 2 Writing Task 2",
                },
                _fetch(
                    "/chuguoapi/ielts/write/saveUserNote",
                    {"code": 0, "data": {"saved": True}},
                    method="POST",
                    requestBody={"id": 12452, "status": 1, "content": writing_essay},
                ),
                {"type": "advance", "ms": 950},
                {"type": "manualCapture", "name": "writing_after_submit"},
            ],
        )
        writing_msgs = [
            c for c in _captures(res) if "/ielts/write/" in str((c.get("payload") or {}).get("source_url", ""))
        ]
        assert len(writing_msgs) >= 1
        fp = writing_msgs[-1]["source_fingerprint"]
        manual_fp = res["captures"]["writing_after_submit"]["source_fingerprint"]
        assert fp.startswith("koolearn:writing:hash:") and "999111" not in fp
        assert manual_fp.startswith("koolearn:writing:hash:") and "999111" not in manual_fp

    def test_pinned_result_survives_ring_eviction_and_still_triggers_late_question_data(self) -> None:
        actions: list[dict[str, Any]] = [
            _fetch(
                "/chuguoapi/ielts/result/getTestResultInfoByResultId?resultId=881122",
                {
                    "code": 0,
                    "data": {
                        "testResultId": 881122,
                        "testResultProcessVos": [
                            {
                                "childQuestionCode": "G-EVICT-1",
                                "userAnswer": json.dumps(["north", "harbour"]),
                                "userResults": ["1", "0"],
                            }
                        ],
                    },
                },
            ),
            {"type": "advance", "ms": 200},
            *(
                _fetch(f"/api/question/item/{i}", {"code": 0, "data": {"noise": i, "padding": "x" * 128}})
                for i in range(24)
            ),
            {"type": "checkpoint", "name": "before_late_qdata"},
            _fetch(
                "/chuguoapi/ielts/question/getQuestionData?id=12401",
                {
                    "code": 0,
                    "data": {
                        "questionInfo": {
                            "questionName": "剑18 Test 4 Listening Part 1",
                            "questionType": "listen",
                            "audioUrl": "https://chuguo-cos.koocdn.com/audio/c18_t4_p1.mp3",
                            "listeningText": "<p>Good morning, welcome to the north harbour desk.</p>",
                            "children": [
                                {
                                    "childQuestionCode": "G-EVICT-1",
                                    "question": {
                                        "stem": "<p>1 Direction: ___</p><p>2 Location: ___</p>",
                                        "validation": {"valid_response": {"value": ["north", "harbor"]}},
                                    },
                                }
                            ],
                        }
                    },
                },
            ),
            {"type": "advance", "ms": 1000},
            {"type": "checkpoint", "name": "after_late_qdata"},
        ]
        res = _run_bridge(
            page_url="https://liuxue.koolearn.com/ielts/listen/result/?id=12401&test=881122",
            html="<html><head><title>剑18 Test 4 Listening Part 1</title></head><body><h1>剑18 Test 4 Part 1</h1></body></html>",
            enable_mutation_observer=True,
            actions=actions,
        )
        tier3 = [c for c in _captures(res) if (c.get("bridge_telemetry") or {}).get("completeness_tier", 0) >= 3]
        assert len(tier3) >= 1
        payload = tier3[-1]["payload"]
        ring_urls = [e.get("url", "") for e in payload.get("network_cache", [])]
        pinned_urls = [e.get("url", "") for e in payload.get("pinned_cache", [])]
        assert not any("getTestResultInfoByResultId" in u for u in ring_urls)
        assert any("getTestResultInfoByResultId" in u for u in pinned_urls)
        assert any("getQuestionData" in u for u in ring_urls + pinned_urls)

    def test_tier2_single_part_keeps_dom_observer_active_until_tier3_title_and_transcript_arrive(self) -> None:
        hydrated_html = (
            "<html><head><title>剑19 Test 4 Listening Part 1</title></head><body><h1>剑19 Test 4 Listening Part 1</h1>"
            '<div class="style_lyric-wrap__abc"><p>Receptionist: Welcome to the city museum right next to the old stone bridge. '
            "Our guided tours run every hour on the hour from nine in the morning until five in the afternoon, "
            "covering both the maritime gallery and the archaeological wing.</p></div></body></html>"
        )
        res = _run_bridge(
            page_url="https://liuxue.koolearn.com/ielts/listen/result/?id=12409&test=772233",
            html='<html><head><title>新东方在线雅思</title></head><body><div class="loading"></div></body></html>',
            enable_mutation_observer=True,
            actions=[
                _fetch(
                    "/chuguoapi/ielts/result/getTestResultInfoByResultId?resultId=772233",
                    {
                        "code": 0,
                        "data": {
                            "testResultId": 772233,
                            "testResultProcessVos": [
                                {
                                    "childQuestionCode": "G-TIER2",
                                    "userAnswer": json.dumps(["museum", "bridge"]),
                                    "userResults": ["1", "1"],
                                }
                            ],
                        },
                    },
                ),
                _fetch(
                    "/chuguoapi/ielts/question/getQuestionData?id=12409",
                    {
                        "code": 0,
                        "data": {
                            "questionInfo": {
                                "questionType": "listen",
                                "children": [
                                    {
                                        "childQuestionCode": "G-TIER2",
                                        "question": {
                                            "stem": "<p>1 Place: ___</p><p>2 Structure: ___</p>",
                                            "validation": {"valid_response": {"value": ["museum", "bridge"]}},
                                        },
                                    }
                                ],
                            }
                        },
                    },
                ),
                {"type": "advance", "ms": 1000},
                {"type": "checkpoint", "name": "after_tier2"},
                {"type": "setHtml", "html": hydrated_html, "pageTitle": "剑19 Test 4 Listening Part 1"},
                {"type": "emitMutation"},
                {"type": "advance", "ms": 1500},
                {"type": "checkpoint", "name": "after_tier3"},
            ],
        )
        tiers = [(c.get("bridge_telemetry") or {}).get("completeness_tier", 0) for c in _captures(res)]
        assert 2 in tiers and 3 in tiers
        assert "result_dom" in (res["checkpoints"]["after_tier2"]["domObserverStats"] or {}).get(
            "bodySubtreeSubscriberIds", []
        )
        assert "result_dom" not in (res["checkpoints"]["after_tier3"]["domObserverStats"] or {}).get(
            "bodySubtreeSubscriberIds", []
        )

    def test_media_downloader_singleflight_user_save_retries_after_proactive_transient_failure_and_supports_ogg(
        self, tmp_path: Path
    ) -> None:
        db_path = tmp_path / "media_stage3.db"
        swift_src = f"""
import Foundation
import IELTSData
import IELTSWeb

@main
struct MediaStage3Probe {{
    static func main() async throws {{
        let oggHeader = Data([0x4F, 0x67, 0x67, 0x53, 0x00, 0x02, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00])
        let extWithHint = KoolearnMediaDownloader.detectValidatedExtension(
            data: oggHeader, kind: .audio, contentType: "audio/ogg",
            url: URL(string: "https://chuguo-cos.koocdn.com/audio/sample.ogg")
        )
        precondition(extWithHint == "ogg", "Expected ogg with hint, got \\(String(describing: extWithHint))")
        let extMagicOnly = KoolearnMediaDownloader.detectValidatedExtension(data: oggHeader, kind: .audio, contentType: nil, url: nil)
        precondition(extMagicOnly == "ogg", "Expected ogg from magic bytes alone, got \\(String(describing: extMagicOnly))")

        let sf = await KoolearnMediaDownloader.verifySingleFlightUserSaveCoalescedRetry()
        precondition(sf.proactiveFailed, "Expected proactivePrefetch to fail without retry")
        precondition(sf.userSaveSucceeded, "Expected coalesced userSave to perform transient retry and succeed")
        precondition(sf.totalAttempts == 2, "Expected 2 attempts, got \\(sf.totalAttempts)")

        let store = AttachmentStore(databasePath: {json.dumps(str(db_path))})
        let draft = CapturedObjectiveTestDraft(
            skill: .listening,
            testName: "Stage3 Media Host Check",
            practicedDate: "2026-12-07",
            rawScore: 1,
            bandScore: nil,
            totalQuestions: 1,
            partBreakdown: ["p1": 1],
            items: [
                CapturedQuestionDraft(
                    qNum: 1, part: 1, questionText: "Q1", userAnswer: "a", correctAnswer: "a", isCorrect: true
                )
            ],
            captureFingerprint: "koolearn:listening:stage3-host-check",
            sourceUrl: "https://liuxue.koolearn.com/ielts/listen/result/?id=1",
            materials: [
                PracticeMaterialDraft(
                    part: 1, title: "Part 1", contentBlocks: [], questionGroups: [],
                    audioUrl: "https://untrusted.example.org/evil.ogg"
                )
            ]
        )
        let outcome = await KoolearnMediaDownloader.cacheMediaIfNeeded(
            for: .objectiveTest(draft), attachmentStore: store
        )
        precondition(outcome.rejectedHostCount == 1 && outcome.failedCount == 0, "Unexpected outcome: \\(outcome)")
        print("OK")
    }}
}}
"""
        out = compile_and_run_swift(
            tmp_path,
            "media_stage3_probe",
            swift_src,
            modules=("IELTSWeb", "IELTSData"),
            frameworks=WEB_FRAMEWORKS,
            parse_as_library=True,
        )
        assert out.strip() == "OK"

    def test_bridge_heap_budget_evicts_old_passages_and_purifier_prunes_detached_swipers(self) -> None:
        big_blob = "A" * 800_000
        actions: list[dict[str, Any]] = []
        for idx in range(1, 16):
            actions.extend(
                [
                    {
                        "type": "pushState",
                        "url": f"https://liuxue.koolearn.com/ielts/listen/result/?id={50000 + idx}&test={70000 + idx}",
                        "html": f"<html><head><title>Passage {idx}</title></head><body><h1>Passage {idx}</h1></body></html>",
                        "pageTitle": f"Passage {idx}",
                    },
                    _fetch(
                        f"/chuguoapi/ielts/question/getQuestionData?id={50000 + idx}",
                        {
                            "code": 0,
                            "data": {"questionInfo": {"questionName": f"Passage {idx}", "listeningText": big_blob}},
                        },
                    ),
                ]
            )
        actions.extend(
            [
                {"type": "checkpoint", "name": "after_15_passages"},
                {"type": "pruneMemoryCaches"},
                {"type": "checkpoint", "name": "after_prune"},
            ]
        )

        res = _run_bridge(
            page_url="https://liuxue.koolearn.com/ielts/listen/result/?id=50000&test=70000",
            enable_mutation_observer=True,
            actions=actions,
        )
        stats = res["checkpoints"]["after_15_passages"]["cacheStats"]
        assert stats is not None
        assert stats["pinnedPassageCount"] <= stats["maxPinnedPassages"]
        assert stats["totalApproxBytes"] <= stats["maxTotalBytes"]
        assert res["checkpoints"]["after_prune"]["cacheStats"]["pinnedPassageCount"] <= 1

        purifier_swift = PURIFIER_SWIFT.read_text(encoding="utf-8")
        ms = purifier_swift.index("public static func makeObserverUserScript(initiallyEnabled: Bool) -> WKUserScript {")
        rs = purifier_swift.index('"""\n', ms) + 4
        observer_js = purifier_swift[rs : purifier_swift.index('\n        """', rs)].replace(
            "__INITIAL_ENABLED__", "true"
        )

        node_res = subprocess.run(
            ["node", "-e", PURIFIER_SWIPER_PROBE_JS, observer_js],
            cwd=str(REPO_ROOT),
            capture_output=True,
            text=True,
            timeout=15,
        )
        assert node_res.returncode == 0, node_res.stderr
        po = json.loads(node_res.stdout)
        assert po["subscribedPurifier"] is True
        assert po["stopCalls"] >= 1
        assert po["beforeDetach"] == 1
        assert po["afterPrune"] == 0

    def test_dom_only_ssr_readiness_hint_covers_option_wrappers_and_writing_report_selectors(self) -> None:
        option_rows_html = "".join(
            (
                f'<div class="style_question-wrap__abc" data-qnum="{i}">'
                '<span class="style_selected__1">A</span>'
                '<span class="style_right-answer__2">A</span></div>'
            )
            for i in range(1, 11)
        )
        obj_res = _run_bridge(
            page_url="https://liuxue.koolearn.com/ielts/read/result/?id=9901&test=990101",
            html=f"<html><head><title>剑19 Test 1 Passage 1</title></head><body>{option_rows_html}</body></html>",
            initial_ready_state="loading",
            enable_mutation_observer=True,
            actions=[{"type": "domContentLoaded"}, {"type": "advance", "ms": 1200}],
        )
        obj_caps = _captures(obj_res)
        assert len(obj_caps) == 1 and len(obj_caps[0]["payload"]["dom"]["question_rows"]) == 10

        write_res = _run_bridge(
            page_url="https://liuxue.koolearn.com/ielts/write/report/990202",
            html=(
                '<html><head><title>剑19 Test 1 Writing Task 2</title></head><body><div class="write-panel">'
                '<div class="stem-box">Discuss both views on urban public parks.</div></div>'
                '<div class="answer-panel"><div class="text-box">'
                "<p>Urban parks provide vital green space for residents.</p></div></div></body></html>"
            ),
            initial_ready_state="loading",
            enable_mutation_observer=True,
            actions=[{"type": "domContentLoaded"}, {"type": "advance", "ms": 1200}],
        )
        write_caps = _captures(write_res)
        assert len(write_caps) == 1 and "990202" in write_caps[0]["source_fingerprint"]

    def test_bridge_exception_in_attempt_auto_capture_and_post_message_emits_auto_capture_failed(self) -> None:
        dom_err = _run_bridge(
            page_url="https://liuxue.koolearn.com/ielts/read/result/?id=4222&test=99101",
            html="<html><head><title>剑16 Test 2 Passage 3</title></head><body><div>Result</div></body></html>",
            actions=[
                _result_fetch(99101, [{"childQuestionCode": "q27", "userAnswer": ["A"]}]),
                {"type": "injectHostileHeadingNode", "message": "hostile DOM node getter exploded"},
                {"type": "advance", "ms": 1200},
                {"type": "checkpoint", "name": "after_dom_exception"},
            ],
        )
        assert dom_err["checkpoints"]["after_dom_exception"]["failureCount"] == 1
        ev = dom_err["autoCaptureFailureMessages"][0]["message"]
        assert ev["event"] == "autoCaptureFailed"
        assert ev["reason"] == "bridge_exception"
        assert ev["pageKind"] == "reading_result"
        assert "hostile DOM node getter exploded" in ev.get("detail", "")
        assert (ev.get("diagnostics") or {}).get("js_errors", 0) >= 1

        ipc_err = _run_bridge(
            page_url="https://liuxue.koolearn.com/ielts/read/result/?id=4222&test=99102",
            html="<html><head><title>剑16 Test 2 Passage 3</title></head><body><h1>剑16 Test 2 Passage 3</h1></body></html>",
            actions=[
                {"type": "setFailCapturePostMessage", "enabled": True},
                _result_fetch(99102, [{"childQuestionCode": "q27", "userAnswer": ["A"]}]),
                {"type": "advance", "ms": 1200},
                {"type": "checkpoint", "name": "after_ipc_failure"},
                {"type": "setFailCapturePostMessage", "enabled": False},
                {"type": "retryAutoCapture"},
                {"type": "checkpoint", "name": "after_ipc_recovery"},
            ],
        )
        assert ipc_err["checkpoints"]["after_ipc_failure"]["captureCount"] == 0
        assert ipc_err["checkpoints"]["after_ipc_failure"]["failureCount"] == 1
        assert ipc_err["checkpoints"]["after_ipc_recovery"]["captureCount"] == 1
        ipc_ev = ipc_err["autoCaptureFailureMessages"][0]["message"]
        assert (ipc_ev["reason"], ipc_ev["detail"]) == ("bridge_exception", "postMessage_failed")

        route_err = _run_bridge(
            page_url="https://liuxue.koolearn.com/ielts/read/end/?id=4222&test=99103",
            html="<html><head><title>答题结果</title></head><body><div>End</div></body></html>",
            actions=[
                {"type": "failNextSetTimeout", "message": "route timer scheduler fault"},
                {
                    "type": "pushState",
                    "url": "/ielts/read/result/?id=4222&test=99103&source=order",
                    "html": "<html><head><title>剑16 Test 2 Passage 3</title></head><body><div>Result</div></body></html>",
                },
                {"type": "checkpoint", "name": "after_route_exception"},
            ],
        )
        assert route_err["checkpoints"]["after_route_exception"]["failureCount"] == 1
        rev = route_err["autoCaptureFailureMessages"][0]["message"]
        assert rev["reason"] == "bridge_exception"
        assert "route timer scheduler fault" in rev.get("detail", "")
        assert (rev.get("diagnostics") or {}).get("js_errors", 0) >= 1

    def test_result_route_watchdog_arms_when_body_missing_and_prune_preserves_end_result(self) -> None:
        no_body = _run_bridge(
            page_url="https://liuxue.koolearn.com/ielts/read/result/?id=4222&test=99201",
            html="<html><head><title>加载中</title></head><body></body></html>",
            initial_body_null=True,
            enable_mutation_observer=True,
            actions=[
                {"type": "advance", "ms": 9500},
                {"type": "checkpoint", "name": "before_10s"},
                {"type": "advance", "ms": 1000},
                {"type": "checkpoint", "name": "after_10s"},
            ],
        )
        assert no_body["checkpoints"]["before_10s"]["failureCount"] == 0
        assert no_body["checkpoints"]["after_10s"]["failureCount"] == 1
        assert no_body["autoCaptureFailureMessages"][0]["message"]["reason"] == "readiness_timeout"

        late_body = _run_bridge(
            page_url="https://liuxue.koolearn.com/ielts/read/result/?id=4222&test=99202",
            html="<html><head><title>加载中</title></head><body><div>Empty skeleton</div></body></html>",
            initial_ready_state="loading",
            initial_body_null=True,
            enable_mutation_observer=True,
            actions=[
                {"type": "domContentLoaded", "mountBody": True},
                {"type": "advance", "ms": 10500},
                {"type": "checkpoint", "name": "after_late_body_10s"},
            ],
        )
        assert late_body["checkpoints"]["after_late_body_10s"]["failureCount"] == 1
        assert late_body["autoCaptureFailureMessages"][0]["message"]["reason"] == "dom_observer_timeout"

        prune_res = _run_bridge(
            page_url="https://liuxue.koolearn.com/ielts/read/answer/?id=4220",
            html="<html><head><title>剑16 Test 2 Passage 1</title></head><body><div>P1</div></body></html>",
            actions=[
                _fetch(
                    "/chuguoapi/ielts/question/getQuestionData?id=4220",
                    {
                        "code": 0,
                        "data": {
                            "questionInfo": {"id": 4220, "ieltsName": "剑16 Test 2 Passage 1", "stem": "<p>P1</p>"}
                        },
                    },
                ),
                {
                    "type": "pushState",
                    "url": "/ielts/read/end/?test=90001012",
                    "html": "<html><head><title>答题结果</title></head><body><div>End</div></body></html>",
                },
                _result_fetch(90001012, [{"childQuestionCode": "q14", "userAnswer": ["D"]}]),
                {
                    "type": "pushState",
                    "url": "/ielts/read/result/?id=4221&test=90001012&source=order",
                    "html": "<html><head><title>剑16 Test 2 Passage 2</title></head><body><div>Result P2</div></body></html>",
                },
                {"type": "pruneMemoryCaches"},
                {"type": "advance", "ms": 1200},
                {"type": "checkpoint", "name": "after_prune_and_capture"},
            ],
        )
        assert prune_res["checkpoints"]["after_prune_and_capture"]["captureCount"] == 1
        payload = prune_res["autoCaptureMessages"][0]["message"]["payload"]
        all_urls = [e["url"] for e in payload["network_cache"] + payload["pinned_cache"]]
        assert any("testResultId=90001012" in u for u in all_urls)
        assert not any("getQuestionData?id=4220" in u for u in all_urls)

    def test_ssr_next_data_result_readiness_without_post_nav_xhr_and_swift_host_sync_contract(
        self, tmp_path: Path
    ) -> None:
        question = {
            "id": 4222,
            "category": "read",
            "ieltsName": "剑16 Test 2 Passage 3",
            "questionName": "Passage 3",
            "stem": "<p>" + ("Designing Resilient Civic Plazas synthetic passage content. " * 15) + "</p>",
            "questionIndex": [{"displayName": str(q)} for q in range(27, 41)],
            "question": {
                "children": [
                    {
                        "serialNumber": f"c16_t2_p3_q{q}",
                        "questionType": "reading_tfng",
                        "question": {
                            "stem": f"<p>{q} Statement about civic plazas.</p>",
                            "validation": {"valid_response": {"value": ["TRUE"]}},
                        },
                    }
                    for q in range(27, 41)
                ]
            },
        }
        ssr_next_data = {
            "page": "/ielts/read/result",
            "query": {"id": "4222", "test": "90001003"},
            "props": {
                "pageProps": {
                    "question": question,
                    "testResultInfo": {
                        "testResultId": 90001003,
                        "testResultProcessVos": [
                            {
                                "childQuestionCode": f"c16_t2_p3_q{q}",
                                "userAnswer": ["TRUE"],
                                "userResults": ["1"],
                            }
                            for q in range(27, 41)
                        ],
                    },
                }
            },
        }
        ssr_res = _run_bridge(
            page_url="https://liuxue.koolearn.com/ielts/read/result/?id=4222&test=90001003&source=order",
            html="<html><head><title>答题结果</title></head><body><div>SSR Shell</div></body></html>",
            next_data=ssr_next_data,
            initial_ready_state="loading",
            actions=[{"type": "domContentLoaded"}, {"type": "advance", "ms": 1200}],
        )
        captures = _captures(ssr_res)
        assert len(captures) == 1
        cap = captures[0]
        assert cap["source_fingerprint"] == "koolearn:reading:result:90001003"
        assert any("getTestResultInfoByResultId" in e["url"] for e in cap["payload"]["pinned_cache"])

        q_only_res = _run_bridge(
            page_url="https://liuxue.koolearn.com/ielts/read/result/?id=4222&test=90001019",
            html="<html><head><title>答题结果</title></head><body><div>Loading results...</div></body></html>",
            next_data={
                "page": "/ielts/read/result",
                "query": {"id": "4222", "test": "90001019"},
                "props": {"pageProps": {"question": question}},
            },
            actions=[{"type": "advance", "ms": 2500}],
        )
        assert _captures(q_only_res) == []

        if (BUILD_DIR / "IELTSWeb.swiftmodule").exists():
            payload_path = tmp_path / "ssr_payload.json"
            payload_path.write_text(json.dumps(cap["payload"], ensure_ascii=False), encoding="utf-8")
            swift_src = f"""
import Foundation
import IELTSData
import IELTSWeb

@main
struct SsrAndHostSyncProbe {{
    @MainActor
    static func main() throws {{
        let data = try Data(contentsOf: URL(fileURLWithPath: {json.dumps(str(payload_path))}))
        let draft = try KoolearnCaptureParser.parse(payloadData: data)
        guard case .objectiveTest(let obj) = draft else {{ fatalError("Expected structured objectiveTest") }}
        precondition(obj.skill == .reading && obj.items.count == 14 && obj.testName.contains("Passage 3"))

        for raw in [
            "https://liuxue.koolearn.com/ielts/read/result/?id=4222&test=90001003&source=order",
            "https://liuxue.koolearn.com/ielts/listen/result/?id=4202&test=9981",
            "https://liuxue.koolearn.com/ielts/write/report/8812",
            "https://liuxue.koolearn.com/ielts/newmock/analysis/read/?test=55011",
        ] {{
            precondition(KoolearnWebController.isAutoCaptureResultURL(URL(string: raw)), "Expected result URL: \\(raw)")
        }}
        for raw in [
            "https://liuxue.koolearn.com/ielts/read/end/?id=4222&test=90001003",
            "https://liuxue.koolearn.com/ielts/newmock/result/?test=55001",
            "https://liuxue.koolearn.com/ielts/read/answer/?id=4222",
            "https://liuxue.koolearn.com/ielts/practice/read/",
            "https://login.koolearn.com/sso/login",
        ] {{
            precondition(!KoolearnWebController.isAutoCaptureResultURL(URL(string: raw)), "Expected non-result URL: \\(raw)")
        }}

        let ctrl = KoolearnWebController()
        ctrl.configureAttachmentStore(AttachmentStore(databasePath: {json.dumps(str(tmp_path / "ssr_probe.db"))}))
        var received: AutoCaptureFailureEvent?
        ctrl.onAutoCaptureFailed = {{ received = $0 }}
        ctrl.receiveAutoCaptureMessage([
            "event": "autoCaptureFailed", "reason": "bridge_exception",
            "url": "https://liuxue.koolearn.com/ielts/read/result/?id=4222&test=90001003",
            "pageKind": "reading_result", "fingerprint": "", "retries": 0,
            "trigger_source": "host_route_sync", "detail": "hostile DOM node", "diagnostics": ["js_errors": 1],
        ])
        precondition(
            received?.reason == "bridge_exception"
                && received?.detail == "hostile DOM node"
                && received?.triggerSource == "host_route_sync"
        )
        print("OK")
    }}
}}
"""
            out = compile_and_run_swift(
                tmp_path,
                "ssr_and_host_sync_probe",
                swift_src,
                modules=("IELTSWeb", "IELTSData"),
                frameworks=WEB_FRAMEWORKS,
                parse_as_library=True,
            )
            assert out.strip() == "OK"
