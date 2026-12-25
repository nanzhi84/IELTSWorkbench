from __future__ import annotations

import json
from typing import Any

from conftest import FIXTURES_DIR, run_bridge_harness

SEO_TITLE = "出国留学英语考试培训_托福网课_雅思辅导_GRE_GMAT_SAT_ACT_新东方在线出国留学"


def _run_timeline(
    *,
    page_url: str,
    actions: list[dict[str, Any]],
    html: str = "<html><head><title>新东方在线雅思</title></head><body></body></html>",
    page_title: str | None = None,
    next_data: dict[str, Any] | None = None,
    enable_selection_handlers: bool = False,
    pure_mode: bool = False,
) -> dict[str, Any]:
    config: dict[str, Any] = {
        "pageUrl": page_url, "html": html, "actions": actions,
        "enableMediaHandler": False, "enableMutationObserver": False,
        "enableSelectionHandlers": enable_selection_handlers, "pureMode": pure_mode,
    }
    if page_title is not None:
        config["pageTitle"] = page_title
    if next_data is not None:
        config["nextData"] = next_data
    return run_bridge_harness(config, timeout=15.0)


def _html(title: str, body: str = "") -> str:
    return f"<html><head><title>{title}</title></head><body>{body}</body></html>"


def _req(kind: str, url: str, body: Any, **extra: Any) -> dict[str, Any]:
    return {"type": kind, "url": url, "responseBody": body, **extra}


def _sel_dom(selected_text: str, block_text: str, name: str, rect: dict[str, int] | None = None) -> list[dict[str, Any]]:
    step: dict[str, Any] = {"type": "setSelection", "selectedText": selected_text, "blockText": block_text}
    if rect is not None:
        step["rect"] = rect
    return [step, {"type": "extractSelectionFromDOM", "name": name}]


def _tree_xhr(query: str, name: str = "剑16") -> dict[str, Any]:
    return _req("xhr", f"/chuguoapi/ielts/label/getIeltsTreeName?{query}", {"code": 0, "data": {"ieltsTreeName": name}})


def _next_q_body(
    qid: str | None = None, *, ielts: str | None = None, qname: str | None = None, cat: str | None = None,
    serial: str | None = None
) -> dict[str, Any]:
    q: dict[str, Any] = {}
    for k, v in (("id", qid), ("ieltsName", ielts), ("questionName", qname), ("category", cat), ("serialNumber", serial)):
        if v is not None:
            q[k] = v
    return {"pageProps": {"question": q}}


def _extract_auto_capture_parts(entry: dict[str, Any]) -> tuple[str, dict[str, Any]]:
    msg = entry["message"]
    assert isinstance(msg, dict), f"Expected object message from auto-capture handler, got {msg!r}"
    fp = msg.get("source_fingerprint")
    assert isinstance(fp, str) and fp.strip(), f"Auto-capture message missing source_fingerprint: {msg!r}"
    payload = msg.get("payload") if isinstance(msg.get("payload"), dict) else msg
    for required_key in ("source_url", "page_title", "skill_hint", "dom", "network_cache"):
        assert required_key in payload, f"Auto-capture payload missing {required_key!r}: {payload!r}"
    return fp, payload


def _sample_listening_question_response(paper_id: int = 181) -> dict[str, Any]:
    return {
        "code": 0,
        "data": {"paperId": paper_id, "paperName": "剑18 Test 1",
                 "questionList": [{"q_num": 1, "part": 1, "correct_answer": "45"}, {"q_num": 2, "part": 1, "correct_answer": "Kemp"}]},
    }


def _sample_listening_result_response(result_id: int = 9981) -> dict[str, Any]:
    return {
        "code": 0,
        "data": {"testResultId": result_id, "paperName": "剑18 Test 1", "skill": "listening", "totalCount": 40, "correctCount": 26,
                 "userAnswers": [
                     {"q_num": 1, "user_answer": "45", "is_correct": True},
                     {"q_num": 2, "user_answer": "Kemp", "is_correct": True},
                 ]},
    }


class TestEventDrivenAutoCapture:
    def test_objective_result_responses_trigger_debounced_auto_capture_with_stable_fingerprint(self) -> None:
        html = (FIXTURES_DIR / "koolearn_listening_dom_sample.html").read_text(encoding="utf-8")
        run_a = _run_timeline(
            page_url="https://liuxue.koolearn.com/ielts/listen/result/?test=9981", html=html,
            actions=[
                {"type": "advance", "ms": 100},
                _req("fetch", "/chuguoapi/ielts/question/getQuestionData?paperId=181", _sample_listening_question_response(181)),
                {"type": "advance", "ms": 200},
                _req(
                    "fetch",
                    "/chuguoapi/ielts/study/getTestResultInfoByResultId?testResultId=9981",
                    _sample_listening_result_response(9981),
                ),
                {"type": "advance", "ms": 400}, {"type": "checkpoint", "name": "before_debounce"},
                {"type": "advance", "ms": 600}, {"type": "checkpoint", "name": "after_debounce"},
            ],
        )
        assert run_a["checkpoints"]["before_debounce"]["messageCount"] == 0
        assert run_a["checkpoints"]["after_debounce"]["messageCount"] == 1
        assert len(run_a["autoCaptureMessages"]) == 1 and run_a["autoCaptureMessages"][0]["atMs"] >= 1050
        fp_a, payload_a = _extract_auto_capture_parts(run_a["autoCaptureMessages"][0])
        assert "9981" in fp_a
        assert payload_a["skill_hint"] == "listening"
        assert "/ielts/listen/result/" in payload_a["source_url"]
        urls = [e["url"] for e in payload_a["network_cache"]]
        assert any("getQuestionData" in u for u in urls)
        assert any("getTestResultInfoByResultId" in u for u in urls)
        assert run_a["transportStats"] == {"fetchCalls": 2, "xhrCalls": 0}

        def run_single(rid: int) -> str:
            out = _run_timeline(
                page_url=f"https://liuxue.koolearn.com/ielts/listen/result/?test={rid}", html=html,
                actions=[
                    _req(
                        "fetch",
                        f"/chuguoapi/ielts/study/getTestResultInfoByResultId?testResultId={rid}",
                        _sample_listening_result_response(rid),
                    ),
                    {"type": "advance", "ms": 1200},
                ],
            )
            return _extract_auto_capture_parts(out["autoCaptureMessages"][0])[0]

        assert run_single(9981) == fp_a and run_single(9982) != fp_a

    def test_reading_result_responses_trigger_auto_capture_with_reading_skill_hint(self) -> None:
        outcome = _run_timeline(
            page_url="https://liuxue.koolearn.com/ielts/read/result/?testResultId=7742",
            html=_html("剑18 Test 1 阅读解析", "<h1>剑18 Test 1</h1>"),
            actions=[
                _req(
                    "xhr",
                    "/chuguoapi/ielts/question/getQuestionData?paperId=281",
                    {"code": 0, "data": {"paperId": 281, "paperName": "剑18 Test 1"}},
                ),
                _req(
                    "xhr",
                    "/chuguoapi/ielts/study/getTestResultInfoByResultId?testResultId=7742",
                    {"code": 0, "data": {"testResultId": 7742, "paperName": "剑18 Test 1", "correctCount": 31}},
                ),
                {"type": "advance", "ms": 1200},
            ],
        )
        assert len(outcome["autoCaptureMessages"]) == 1
        fp, payload = _extract_auto_capture_parts(outcome["autoCaptureMessages"][0])
        assert "7742" in fp
        assert payload["skill_hint"] == "reading"
        assert len(payload["network_cache"]) == 2

    def test_writing_final_submission_triggers_auto_capture_while_draft_autosave_stays_silent(self) -> None:
        outcome = _run_timeline(
            page_url="https://liuxue.koolearn.com/ielts/write/answer/?id=12452",
            html=_html(
                "雅思写作真经 Task 2",
                "<h1>2026/11/30 写作 Task 2</h1><textarea>Final submitted essay text covering urban public transit.</textarea>",
            ),
            actions=[
                _req("fetch", "/chuguoapi/ielts/writeModelEssay/saveUserNote", {"code": 0, "data": {"writingNoteId": 55601, "status": 0}},
                     method="POST", requestBody={"questionId": 12452, "content": "Draft paragraph 1...", "status": 0}),
                {"type": "advance", "ms": 5000}, {"type": "checkpoint", "name": "after_status_zero_draft"},
                _req("xhr", "/chuguoapi/ielts/writeModelEssay/saveUserNote", {"code": 0, "data": {"writingNoteId": 55601}},
                     method="POST", requestBody={"questionId": 12452, "content": "Draft paragraph 2..."}),
                {"type": "advance", "ms": 5000}, {"type": "checkpoint", "name": "after_omitted_status_draft"},
                _req("fetch", "/chuguoapi/ielts/writeModelEssay/saveUserNote", {"code": 0, "data": {"writingNoteId": 55601, "status": 1}},
                     method="POST", requestBody={
                         "questionId": 12452,
                         "content": "Final submitted essay text covering urban public transit.",
                         "status": 1,
                     }),
                {"type": "advance", "ms": 400}, {"type": "checkpoint", "name": "before_submit_debounce"},
                {"type": "advance", "ms": 800}, {"type": "checkpoint", "name": "after_submit_debounce"},
            ],
        )
        cp = outcome["checkpoints"]
        assert [cp[k]["messageCount"] for k in (
            "after_status_zero_draft",
            "after_omitted_status_draft",
            "before_submit_debounce",
            "after_submit_debounce",
        )] == [0, 0, 0, 1]
        assert len(outcome["autoCaptureMessages"]) == 1
        fp, payload = _extract_auto_capture_parts(outcome["autoCaptureMessages"][0])
        assert fp
        assert payload["skill_hint"] == "writing"
        assert any("saveUserNote" in e["url"] for e in payload["network_cache"])

    def test_catalog_pages_run_zero_idle_polling_and_emit_no_auto_capture(self) -> None:
        outcome = _run_timeline(
            page_url="https://liuxue.koolearn.com/ielts/practice/listen/",
            html=_html("雅思听力真题列表", "<h1>雅思听力真题</h1>"),
            actions=[
                {"type": "advance", "ms": 30000}, {"type": "checkpoint", "name": "listen_catalog"},
                {"type": "pushState", "url": "/ielts/practice/read/"}, {"type": "advance", "ms": 30000},
                {"type": "pushState", "url": "/ielts/practice/practical/write/"}, {"type": "advance", "ms": 30000},
                {"type": "checkpoint", "name": "zhenjing_catalog"},
            ],
        )
        assert outcome["autoCaptureMessages"] == []
        assert outcome["intervalDelays"] == []
        assert outcome["activeTimers"] == 0
        assert outcome["transportStats"] == {"fetchCalls": 0, "xhrCalls": 0}
        assert outcome["checkpoints"]["listen_catalog"]["activeTimers"] == 0
        assert outcome["checkpoints"]["zhenjing_catalog"]["activeTimers"] == 0

    def test_spa_result_route_uses_bounded_three_attempt_backoff_and_stops_cleanly(self) -> None:
        outcome = _run_timeline(
            page_url="https://liuxue.koolearn.com/ielts/practice/listen/",
            html=_html("雅思真题列表", "<h1>题库列表</h1>"),
            actions=[
                {"type": "pushState", "url": "/ielts/listen/result/?test=9981", "html": _html("加载中", "<div>Loading...</div>")},
                {"type": "advance", "ms": 20000}, {"type": "checkpoint", "name": "after_backoff_exhausted"},
            ],
        )
        delays = [e["delay"] for e in outcome["timeoutDelays"]]
        assert {1000, 2000, 4000, 10000}.issubset(set(delays))
        idx_1s = delays.index(1000)
        idx_2s = delays.index(2000, idx_1s + 1)
        idx_4s = delays.index(4000, idx_2s + 1)
        assert idx_1s < idx_2s < idx_4s and len(delays) <= 5
        assert outcome["intervalDelays"] == []
        assert outcome["checkpoints"]["after_backoff_exhausted"]["activeTimers"] == 0
        capture_msgs = [
            m
            for m in outcome["autoCaptureMessages"]
            if not (isinstance(m.get("message"), dict) and m["message"].get("event") == "autoCaptureFailed")
        ]
        failure_msgs = [
            m["message"]
            for m in outcome["autoCaptureMessages"]
            if isinstance(m.get("message"), dict) and m["message"].get("event") == "autoCaptureFailed"
        ]
        assert capture_msgs == [] and len(failure_msgs) == 1
        assert failure_msgs[0]["reason"] == "readiness_timeout"
        assert failure_msgs[0]["pageKind"] == "listening_result"

    def test_late_arriving_result_data_during_backoff_window_completes_auto_capture_once(self) -> None:
        result_html = (FIXTURES_DIR / "koolearn_listening_dom_sample.html").read_text(encoding="utf-8")
        outcome = _run_timeline(
            page_url="https://liuxue.koolearn.com/ielts/practice/listen/",
            html=_html("雅思真题列表", "<h1>题库列表</h1>"),
            actions=[
                {"type": "pushState", "url": "/ielts/listen/result/?test=9981", "html": _html("加载中", "<div>Loading...</div>")},
                {"type": "advance", "ms": 1200}, {"type": "checkpoint", "name": "before_late_data"},
                {"type": "setHtml", "html": result_html},
                _req("fetch", "/chuguoapi/ielts/question/getQuestionData?paperId=181", _sample_listening_question_response(181)),
                _req(
                    "fetch",
                    "/chuguoapi/ielts/study/getTestResultInfoByResultId?testResultId=9981",
                    _sample_listening_result_response(9981),
                ),
                {"type": "advance", "ms": 15000}, {"type": "checkpoint", "name": "after_late_capture"},
            ],
        )
        assert outcome["checkpoints"]["before_late_data"]["messageCount"] == 0
        assert len(outcome["autoCaptureMessages"]) == 1
        assert outcome["checkpoints"]["after_late_capture"]["activeTimers"] == 0
        fp, payload = _extract_auto_capture_parts(outcome["autoCaptureMessages"][0])
        assert "9981" in fp
        assert payload["skill_hint"] == "listening"
        assert len(payload["network_cache"]) == 2

    def test_leaving_result_route_cancels_pending_backoff_retries_immediately(self) -> None:
        outcome = _run_timeline(
            page_url="https://liuxue.koolearn.com/ielts/practice/listen/",
            html=_html("雅思真题列表", "<h1>题库列表</h1>"),
            actions=[
                {"type": "pushState", "url": "/ielts/listen/result/?test=9982", "html": _html("加载中", "<div>Loading...</div>")},
                {"type": "advance", "ms": 900}, {"type": "checkpoint", "name": "while_retrying"},
                {"type": "pushState", "url": "/ielts/practice/listen/", "html": _html("雅思真题列表", "<h1>题库列表</h1>")},
                {"type": "checkpoint", "name": "right_after_leaving"}, {"type": "advance", "ms": 15000},
            ],
        )
        assert outcome["checkpoints"]["while_retrying"]["activeTimers"] >= 1
        assert outcome["checkpoints"]["right_after_leaving"]["activeTimers"] == 0
        assert outcome["activeTimers"] == 0
        assert outcome["autoCaptureMessages"] == []

    def test_duplicate_fingerprint_suppresses_repeat_auto_capture_while_manual_capture_remains_available(self) -> None:
        html = (FIXTURES_DIR / "koolearn_listening_dom_sample.html").read_text(encoding="utf-8")
        outcome = _run_timeline(
            page_url="https://liuxue.koolearn.com/ielts/listen/result/?test=9981", html=html,
            actions=[
                _req("fetch", "/chuguoapi/ielts/question/getQuestionData?paperId=181", _sample_listening_question_response(181)),
                _req(
                    "fetch",
                    "/chuguoapi/ielts/study/getTestResultInfoByResultId?testResultId=9981",
                    _sample_listening_result_response(9981),
                ),
                {"type": "advance", "ms": 1500}, {"type": "checkpoint", "name": "after_first_visit"},
                {"type": "pushState", "url": "/ielts/practice/listen/"}, {"type": "advance", "ms": 200},
                {"type": "pushState", "url": "/ielts/listen/result/?test=9981", "html": html},
                _req(
                    "fetch",
                    "/chuguoapi/ielts/study/getTestResultInfoByResultId?testResultId=9981",
                    _sample_listening_result_response(9981),
                ),
                {"type": "advance", "ms": 10000}, {"type": "checkpoint", "name": "after_revisit_same_result"},
                {"type": "manualCapture", "name": "manual_on_revisit"},
                {"type": "pushState", "url": "/ielts/listen/result/?test=9982", "html": html},
                _req(
                    "fetch",
                    "/chuguoapi/ielts/study/getTestResultInfoByResultId?testResultId=9982",
                    _sample_listening_result_response(9982),
                ),
                {"type": "advance", "ms": 1500}, {"type": "checkpoint", "name": "after_new_result"},
            ],
        )
        cp = outcome["checkpoints"]
        assert cp["after_first_visit"]["messageCount"] == 1
        assert cp["after_revisit_same_result"]["messageCount"] == 1
        assert cp["after_new_result"]["messageCount"] == 2
        fp0 = _extract_auto_capture_parts(outcome["autoCaptureMessages"][0])[0]
        fp1 = _extract_auto_capture_parts(outcome["autoCaptureMessages"][1])[0]
        assert fp0 != fp1
        manual = outcome["captures"]["manual_on_revisit"]
        assert "/ielts/listen/result/?test=9981" in manual["source_url"]
        assert manual["skill_hint"] == "listening"
        assert len(manual["network_cache"]) >= 1

    def test_speaking_practice_and_zhenjing_routes_infer_speaking_skill_hint(self) -> None:
        for url in (
            "https://liuxue.koolearn.com/ielts/speak/5491.html",
            "https://liuxue.koolearn.com/ielts/speak/answer/?id=1353",
            "https://liuxue.koolearn.com/ielts/practice/practical/speak/",
            "https://liuxue.koolearn.com/ielts/practice/practical/speak-2-0-0/",
        ):
            out = _run_timeline(page_url=url, html=_html("雅思口语当季题库", "<h1>口语题</h1>"), actions=[{"type": "manualCapture", "name": "cap"}])
            assert out["captures"]["cap"]["skill_hint"] == "speaking", url

    def test_mock_writing_task1_and_task2_produce_distinct_fingerprints_while_single_task_stays_compatible(self) -> None:
        task1_html = _html(
            "剑18 模考1 写作解析",
            '<h1>Writing Task 1</h1>'
            '<div class="writing-prompt">You should spend about 20 minutes on this task. Write at least 150 '
            'words.</div><div class="my-answer-warp"><div class="text-box">'
            '<p>The chart illustrates steady growth.</p></div></div>',
        )
        task2_html = _html(
            "剑18 模考1 写作解析",
            '<h1>Writing Task 2</h1>'
            '<div class="writing-prompt">You should spend about 40 minutes on this task. Write at least 250 '
            'words.</div><div class="my-answer-warp"><div class="text-box">'
            '<p>Public investment in education pays off.</p></div></div>',
        )
        mock_out = _run_timeline(
            page_url="https://liuxue.koolearn.com/ielts/newmock/analysis/write/?test=55001", html=task1_html,
            actions=[
                {"type": "manualCapture", "name": "task1_cap"},
                {"type": "setHtml", "html": task2_html},
                {"type": "manualCapture", "name": "task2_cap"},
            ],
        )
        assert mock_out["captures"]["task1_cap"]["source_fingerprint"] == "koolearn:writing:result:55001:mock:task1"
        assert mock_out["captures"]["task2_cap"]["source_fingerprint"] == "koolearn:writing:result:55001:mock:task2"

        qid_out = _run_timeline(
            page_url="https://liuxue.koolearn.com/ielts/newmock/write/answer/?test=55002",
            html=_html("雅思模考写作", "<textarea>Essay text for mock submission.</textarea>"),
            actions=[
                _req("fetch", "/chuguoapi/ielts/writeModelEssay/saveUserNote", {"code": 0, "data": {"writingNoteId": 66101, "status": 1}},
                     method="POST", requestBody={"questionId": 9001, "content": "Mock Task 1 essay.", "status": 1}),
                {"type": "advance", "ms": 1200},
                _req("fetch", "/chuguoapi/ielts/writeModelEssay/saveUserNote", {"code": 0, "data": {"writingNoteId": 66102, "status": 1}},
                     method="POST", requestBody={"questionId": 9002, "content": "Mock Task 2 essay.", "status": 1}),
                {"type": "advance", "ms": 1200},
            ],
        )
        assert len(qid_out["autoCaptureMessages"]) == 2
        assert [_extract_auto_capture_parts(m)[0] for m in qid_out["autoCaptureMessages"]] == [
            "koolearn:writing:result:55002:mock:q:9001", "koolearn:writing:result:55002:mock:q:9002"
        ]

        single_out = _run_timeline(
            page_url="https://liuxue.koolearn.com/ielts/write/result/?id=4191&test=55601",
            html=task1_html,
            actions=[{"type": "manualCapture", "name": "single_cap"}],
        )
        assert single_out["captures"]["single_cap"]["source_fingerprint"] == "koolearn:writing:result:55601:task1"

    def test_writing_revision_re_dispatches_on_save_user_note_status_one_with_reused_note_id(self) -> None:
        v1 = "Urban public transport helps reduce daily traffic."
        v2 = "Urban public transit eases severe city congestion!"
        assert len(v1) == len(v2)
        w_html = lambda text: _html(
            "剑16 Test 1 Task 2",
            f'<div class="writing-prompt">Discuss urban public transport funding.</div><textarea>{text}</textarea>',
        )
        save = lambda text, st: _req("fetch", "/chuguoapi/ielts/writeModelEssay/saveUserNote", {
            "code": 0,
            "data": {"writingNoteId": 55601, "status": st},
        },
                                     method="POST", requestBody={"questionId": 12452, "content": text, "status": st})
        outcome = _run_timeline(
            page_url="https://liuxue.koolearn.com/ielts/write/answer/?id=12452", html=w_html(v1),
            actions=[
                save(v1, 1), {"type": "advance", "ms": 1200}, {"type": "checkpoint", "name": "after_v1_submit"},
                save(v1, 1), {"type": "advance", "ms": 1200}, {"type": "checkpoint", "name": "after_duplicate_v1"},
                {"type": "setHtml", "html": w_html(v2)}, save(v2, 0), {"type": "advance", "ms": 2000}, {
                    "type": "checkpoint",
                    "name": "after_revised_draft",
                },
                save(v2, 1), {"type": "advance", "ms": 1200}, {"type": "checkpoint", "name": "after_v2_submit"},
            ],
        )
        cp = outcome["checkpoints"]
        assert [cp[k]["messageCount"] for k in (
            "after_v1_submit",
            "after_duplicate_v1",
            "after_revised_draft",
            "after_v2_submit",
        )] == [1, 1, 1, 2]
        fp1, p1 = _extract_auto_capture_parts(outcome["autoCaptureMessages"][0])
        fp2, p2 = _extract_auto_capture_parts(outcome["autoCaptureMessages"][1])
        assert fp1 == "koolearn:writing:note:55601:task2"
        assert fp2 == "koolearn:writing:note:55601:task2"
        assert p1["dom"]["writing"]["essay_text"] == v1
        assert p2["dom"]["writing"]["essay_text"] == v2

    def test_writing_answer_page_leave_to_result_deduplicates_preserves_paragraphs_and_full_title(self) -> None:
        p1 = "In some countries, more and more people are becoming interested in finding out about the history of the house they live in."
        p2 = "So how can people research their house history? First, they can visit the local museum or ask older relatives."
        p3 = "In conclusion, researching a building's history is rewarding and accessible."
        textarea_essay, clean_essay = f"{p1} \n\n{p2} \n\n{p3}", f"{p1}\n\n{p2}\n\n{p3}"
        stem = (
            '<div class="style_stem-question__a">'
            '<p>In some countries, more and more people are becoming interested in finding out about the history of '
            'the house or building they live in.</p><p>What are the reasons for this?</p></div>'
        )
        stem_with_40 = stem.replace('">', '"><p>You should spend about 40 minutes on this task.</p>', 1)

        outcome = _run_timeline(
            page_url="https://liuxue.koolearn.com/ielts/write/4192.html?tab=my",
            html=_html("Task 2 C16-T1-T2答案及解析_雅思写作练习「新东方雅思官方网校」", stem_with_40),
            next_data={"page": "/ielts/write/[questionCode]", "query": {"questionCode": "4192.html"},
                       "props": {"pageProps": {"question": {"id": 4192, "question": {}, "questionName": "剑16", "type": "analysis"}}}},
            actions=[
                _req("fetch", "/chuguoapi/ielts/writeModelEssay/getTeacherModelEssay?questionCode=ielts--c16_xz_t1_t2",
                     {
                         "status": 0,
                         "message": "SUCCESS",
                         "data": {
                             "id": 386,
                             "questionCode": "ielts--c16_xz_t1_t2",
                             "teacherAnswer": "Model essay paragraph 1.<br/><br/>Model essay paragraph 2.",
                         },
                     }, method="GET"),
                _req("fetch", "/chuguoapi/ielts/writeModelEssay/getUserNoteList?questionCode=ielts--c16_xz_t1_t2",
                     {"status": 0, "message": "SUCCESS", "data": {"count": 0, "list": []}}, method="GET"),
                {"type": "advance", "ms": 2000}, {"type": "checkpoint", "name": "after_empty_tab_my"},
                _req("fetch", "/chuguoapi/ielts/writeModelEssay/getUserNoteList?questionCode=ielts--c16_xz_t1_t2",
                     {
                         "status": 0,
                         "message": "SUCCESS",
                         "data": {"count": 1, "list": [{"id": 1001, "status": 0, "content": "Draft note"}]},
                     }, method="GET"),
                {"type": "advance", "ms": 1500}, {"type": "checkpoint", "name": "after_draft_only_tab_my"},
                {"type": "pushState", "url": "/ielts/write/answer/?id=4192",
                 "html": _html(
                     "剑16 C16-T1-T2_雅思写作练习「新东方雅思官方网校」",
                     f'{stem}<div class="user-answer-card"><textarea>{textarea_essay}</textarea></div>',
                 )},
                _req("fetch", "/chuguoapi/ielts/writeModelEssay/saveUserNote", {"status": 0, "message": "SUCCESS", "data": True},
                     method="POST", requestBody={"questionId": 4192, "content": textarea_essay, "status": 1}),
                {"type": "advance", "ms": 80},
                {"type": "pushState", "url": "/ielts/write/result/?id=4192",
                 "html": _html(
                     "雅思写作练习_新东方雅思官方网校",
                     f'<h1>剑16</h1>{stem_with_40}'
                     '<div class="style_my-answer-warp__x">'
                     f'<div class="style_text-box__y"><p>{clean_essay}</p></div></div>',
                 )},
                {"type": "checkpoint", "name": "after_leave_flush"},
                _req("fetch", "/chuguoapi/ielts/writeModelEssay/getUserNoteList?questionCode=ielts--c16_xz_t1_t2",
                     {"status": 0, "message": "SUCCESS", "data": {"count": 1, "list": [
                         {
                             "id": 98765, "questionCode": "ielts--c16_xz_t1_t2", "content": clean_essay, "status": 1,
                             "useTime": 1395, "wordCount": 52
                         }
                     ]}}, method="GET"),
                {"type": "advance", "ms": 2500}, {"type": "checkpoint", "name": "after_result_page"},
                {"type": "manualCapture", "name": "result_manual"},
            ],
        )
        cp = outcome["checkpoints"]
        assert [cp[k]["messageCount"] for k in (
            "after_empty_tab_my",
            "after_draft_only_tab_my",
            "after_leave_flush",
            "after_result_page",
        )] == [0, 0, 0, 1]
        assert len(outcome["autoCaptureMessages"]) == 1
        answer_fp, answer_payload = _extract_auto_capture_parts(outcome["autoCaptureMessages"][0])
        rm = outcome["captures"]["result_manual"]
        assert answer_fp.startswith("koolearn:writing:hash:") and rm["source_fingerprint"] == answer_fp
        assert (answer_payload["dom"]["title"], rm["dom"]["title"]) == ("剑16 Test 1 Task 2", "剑16 Test 1 Task 2")
        assert answer_payload["dom"]["writing"]["essay_text"] == clean_essay
        assert rm["dom"]["writing"]["essay_text"] == clean_essay
        assert "\n\n" in rm["dom"]["writing"]["prompt_text"]

    def test_writing_result_cold_load_preserves_paragraphs_across_dom_shapes_and_matches_answer_fingerprint(self) -> None:
        p1 = "Paragraph one introduces the growing interest in residential building history."
        p2 = "Paragraph two outlines museum archives, elderly relatives, and online tools."
        p3 = "Paragraph three concludes that exploring house history is practical and engaging."
        expected = f"{p1}\n\n{p2}\n\n{p3}"

        ans_fp = _run_timeline(
            page_url="https://liuxue.koolearn.com/ielts/write/answer/?id=4192",
            html=_html(
                "剑16 Test 1 Task 2",
                '<div class="writing-prompt"><p>In some countries, people research their house history.</p></div>'
                f"<textarea>{p1} \n\n{p2} \n\n{p3}</textarea>",
            ),
            actions=[{"type": "manualCapture", "name": "ans"}],
        )["captures"]["ans"]["source_fingerprint"]
        assert ans_fp.startswith("koolearn:writing:hash:")

        inner_shapes = (f"<p>{p1}\n\n{p2}\n\n{p3}</p>", f"<p>{p1}<br/><br/>{p2}<br/><br/>{p3}</p>",
                        f"<p>{p1}</p><p>{p2}</p><p>{p3}</p>", f"<div>{p1}</div><div>{p2}</div><div>{p3}</div>")
        for idx, inner in enumerate(inner_shapes):
            res_out = _run_timeline(
                page_url="https://liuxue.koolearn.com/ielts/write/result/?id=4192",
                html=_html(
                    "雅思写作练习_新东方雅思官方网校",
                    '<h1>剑16</h1><div class="writing-prompt">'
                    "<p>You should spend about 40 minutes on this task.</p>"
                    "<p>In some countries, people research their house history.</p></div>"
                    '<div class="style_my-answer-warp__1">'
                    f'<div class="style_text-box__1">{inner}</div></div>',
                ),
                next_data={
                    "page": "/ielts/write/result",
                    "query": {"id": "4192"},
                    "props": {"pageProps": {"question": {"id": 4192, "questionName": "剑16"}}},
                },
                actions=[
                    _req("fetch", "/chuguoapi/ielts/writeModelEssay/getUserNoteList?questionCode=ielts--c16_xz_t1_t2",
                         {"status": 0, "data": {"count": 1, "list": [{"id": 700 + idx, "content": expected, "status": 1}]}}, method="GET"),
                    {"type": "manualCapture", "name": "res"},
                ],
            )
            cap = res_out["captures"]["res"]
            assert cap["dom"]["title"] == "剑16 Test 1 Task 2", f"variant {idx}"
            assert cap["dom"]["writing"]["essay_text"] == expected, f"variant {idx}"
            assert cap["source_fingerprint"] == ans_fp, f"variant {idx}"
            assert cap["bridge_telemetry"]["completeness_tier"] == 3, f"variant {idx}"

    def test_writing_cross_task_isolation_overflow_hidden_and_empty_p_fallback(self) -> None:
        t1_html = _html(
            "雅思写作练习_新东方雅思官方网校",
            '<div class="writing-prompt">You should spend about 20 minutes on this task. The bar chart shows '
            'sales.</div><div class="style_my-answer-warp__1"><div class="style_text-box__1">'
            '<p>TASK ONE ESSAY ABOUT BAR CHART</p></div></div>',
        )
        t2_html = _html(
            "雅思写作练习_新东方雅思官方网校",
            '<h1>剑16</h1><div class="writing-prompt">You should spend about 40 minutes on this task. Discuss history '
            'of buildings.</div>'
            '<textarea>Task two original essay paragraph one.\n\nTask two original essay paragraph two.</textarea>',
        )
        iso_out = _run_timeline(
            page_url="https://liuxue.koolearn.com/ielts/write/result/?id=4191", html=t1_html,
            actions=[
                _req("fetch", "/chuguoapi/ielts/writeModelEssay/getUserNoteList?questionCode=ielts--c16_xz_t1_t1",
                     {
                         "status": 0,
                         "data": {
                             "count": 1,
                             "list": [
                                 {
                                     "id": 419101,
                                     "questionCode": "ielts--c16_xz_t1_t1",
                                     "content": "TASK ONE ESSAY ABOUT BAR CHART",
                                     "status": 1,
                                 }
                             ],
                         },
                     }, method="GET"),
                {"type": "advance", "ms": 1200}, {"type": "manualCapture", "name": "t1_cap"},
                {"type": "pushState", "url": "/ielts/write/answer/?id=4192", "html": t2_html},
                {"type": "manualCapture", "name": "t2_before_submit"},
            ],
        )
        t1_cap, t2_cap = iso_out["captures"]["t1_cap"], iso_out["captures"]["t2_before_submit"]
        assert t1_cap["dom"]["title"] == "剑16 Test 1 Task 1" and t2_cap["dom"]["title"] != "剑16 Test 1 Task 1"
        assert t2_cap["source_fingerprint"] != t1_cap["source_fingerprint"]
        assert len(iso_out["autoCaptureMessages"]) == 1
        assert t2_cap["dom"]["writing"]["essay_text"] == "Task two original essay paragraph one.\n\nTask two original essay paragraph two."

        def cap_box(inner: str) -> dict[str, Any]:
            return _run_timeline(
                page_url="https://liuxue.koolearn.com/ielts/write/result/?id=4192",
                html=_html(
                    "剑16 Test 1 Task 2",
                    '<div class="writing-prompt">Discuss building history.</div>'
                    '<div class="style_my-answer-warp__1">'
                    f'<div class="style_text-box__1">{inner}</div></div>',
                ),
                actions=[{"type": "manualCapture", "name": "c"}],
            )["captures"]["c"]["dom"]["writing"]

        hidden_box = (
            '<div class="style_wrap__a overflow-hidden"><span hidden>Hidden noise</span>'
            '<p>Paragraph one.</p><div aria-hidden="true"><div>Aria noise</div></div>'
            '<p style="overflow: hidden;">Paragraph two.</p></div>'
        )
        assert cap_box(hidden_box)["essay_text"] == "Paragraph one.\n\nParagraph two."
        assert cap_box('<p style="overflow: hidden;">The entire essay text.</p>')["essay_text"] == "The entire essay text."
        empty_p_box = "<p></p><div>Essay paragraph one.</div><div>Essay paragraph two.</div>"
        assert cap_box(empty_p_box)["essay_text"] == "Essay paragraph one.\n\nEssay paragraph two."

        for idx, (inner, exp) in enumerate([
            ('<img src="a.png" aria-hidden="true"><div>Essay after hidden img.</div>', "Essay after hidden img."),
            ('<input type="text" hidden><div>Essay after hidden input.</div>', "Essay after hidden input."),
            ('<span hidden/><div>Essay after self-closing span.</div>', "Essay after self-closing span."),
            ('<svg aria-hidden="true" /><div>Essay after self-closing svg.</div>', "Essay after self-closing svg."),
        ]):
            w = _run_timeline(
                page_url="https://liuxue.koolearn.com/ielts/write/result/?id=4192",
                html=_html(
                    "剑16 Test 1 Task 2",
                    f'<div class="writing-prompt">{inner.replace("div>", "p>")}</div>'
                    '<div class="style_my-answer-warp__1">'
                    f'<div class="style_text-box__1">{inner}</div></div>',
                ),
                actions=[{"type": "manualCapture", "name": "v"}],
            )["captures"]["v"]["dom"]["writing"]
            assert (w["prompt_text"], w["essay_text"]) == (exp, exp), f"void case {idx}"


class TestSelectionContextExtraction:
    @staticmethod
    def _run_fixture_cases(key: str, page_url: str) -> dict[str, Any]:
        cases = json.loads((FIXTURES_DIR / "selection_context_cases.json").read_text(encoding="utf-8"))[key]
        out = _run_timeline(
            page_url=page_url,
            actions=[{
                "type": "extractSelectionClip",
                "name": c["label"],
                "selectedText": c["selected_text"],
                "blockText": c["block_text"],
            } for c in cases],
        )
        for c in cases:
            ext = out["selectionResults"][c["label"]]
            assert ext is not None, f"Case {c['label']} returned null"
            assert ext["selected_text"] == c["selected_text"], c["label"]
            assert ext["context_sentence"] == c["expected_sentence"], c["label"]
            assert ext["highlight_start"] == c["expected_start"], c["label"]
            assert ext["highlight_end"] == c["expected_end"], c["label"]
            assert ext["context_sentence"][ext["highlight_start"] : ext["highlight_end"]] == c["selected_text"]
        return out["selectionResults"]

    def test_single_word_selection_extracts_full_sentence_and_exact_highlight_range(self) -> None:
        self._run_fixture_cases("single_word_cases", "https://liuxue.koolearn.com/ielts/read/answer/?id=181")

    def test_phrase_clause_and_full_sentence_selections_preserve_exact_highlight_slices(self) -> None:
        results = self._run_fixture_cases("multi_granularity_cases", "https://liuxue.koolearn.com/ielts/read/answer/?id=182")
        fs = results["full_sentence_exact"]
        assert (fs["highlight_start"], fs["highlight_end"]) == (0, len(fs["context_sentence"]))

    def test_common_abbreviations_do_not_prematurely_split_context_sentences(self) -> None:
        self._run_fixture_cases("abbreviation_cases", "https://liuxue.koolearn.com/ielts/read/answer/?id=183")

    def test_page_selection_extraction_returns_context_metadata_and_viewport_bounds(self) -> None:
        block = (
            "Early environmental sensors were bulky and expensive to deploy. "
            "Smartphone sensors have become ubiquitous in modern urban infrastructure monitoring. "
            "Cities now collect real-time noise data at minimal cost."
        )
        out = _run_timeline(
            page_url="https://liuxue.koolearn.com/ielts/read/answer/?id=18101",
            html=_html("剑18 Test 1 阅读真题 - 新东方在线雅思", f"<h1>剑18 Test 1</h1><p>{block}</p>"),
            actions=_sel_dom("ubiquitous", block, "active_selection", {"x": 210, "y": 320, "width": 84, "height": 18}),
        )
        ext = out["selectionResults"]["active_selection"]
        assert ext is not None
        assert ext["selected_text"] == "ubiquitous"
        assert ext["context_sentence"] == "Smartphone sensors have become ubiquitous in modern urban infrastructure monitoring."
        assert ext["highlight_start"] == 31
        assert ext["highlight_end"] == 41
        assert ext["skill"] == "reading"
        assert ext["context_sentence"][31:41] == "ubiquitous"
        assert "剑18 Test 1" in ext["source_test"]
        assert "/ielts/read/answer" in ext["source_url"]
        assert ext["rect"]["width"] > 0
        assert ext["rect"]["height"] > 0
        assert ext["rect"]["x"] == 210
        assert ext["rect"]["y"] == 320

    def test_mid_word_drag_slips_snap_cleanly_to_word_boundaries(self) -> None:
        inst = "Alternative explorations – where experimentation and human instinct lead to progress and new ideas – are effectively discouraged."
        det_s1 = "Meanwhile, staff are deterred from experimenting and using their own 33, and are therefore prevented from achieving innovation."
        det = det_s1 + " Next sentence starts here."
        quot = "'One way of learning about a job is \"legitimate peripheral participation\" – a novice stands next to experts and learns by observation."
        hyph = "The study demonstrates that bears are capable of agile and thought-out behaviours."

        cases = [
            ("trailing_one_letter", "instinct l", inst, "instinct", inst),
            ("trailing_two_letters", "instinct le", inst, "instinct", inst),
            ("leading_one_letter", "n instinct", inst, "instinct", inst),
            ("leading_two_letters", "an instinct", inst, "instinct", inst),
            ("both_sides_overshoot", "n instinct l", inst, "instinct", inst),
            ("single_word_tail_undershoot", "instinc", inst, "instinct", inst),
            ("single_word_head_undershoot", "nstinct", inst, "instinct", inst),
            ("phrase_tail_undershoot", "deterred fro", det, "deterred from", det_s1),
            ("phrase_head_undershoot", "uman instinct", inst, "human instinct", inst),
            ("hyphen_compound_undershoot", "thought-o", hyph, "thought-out", hyph),
            ("overshoot_across_period", "innovation. N", det, "innovation", det_s1),
            ("single_word_trailing_period", "innovation.", det, "innovation", det_s1),
            ("unbalanced_leading_quote", '"legitimate peripheral', quot, "legitimate peripheral", quot),
            ("unbalanced_trailing_quote", 'participation"', quot, "participation", quot),
            ("balanced_quotes_preserved", '"legitimate peripheral participation"', quot, '"legitimate peripheral participation"', quot),
            ("clean_phrase_untouched", "deterred from", det, "deterred from", det_s1),
        ]
        out = _run_timeline(
            page_url="https://liuxue.koolearn.com/ielts/read/answer/?id=4217",
            actions=[{"type": "extractSelectionClip", "name": n, "selectedText": s, "blockText": b} for n, s, b, _, _ in cases],
        )
        for name, _, _, exp_sel, exp_sent in cases:
            ext = out["selectionResults"][name]
            assert ext is not None, name
            assert ext["selected_text"] == exp_sel, name
            assert ext["context_sentence"] == exp_sent, name
            assert ext["context_sentence"][ext["highlight_start"] : ext["highlight_end"]] == exp_sel, name

    def test_empty_or_collapsed_page_selection_returns_null_cleanly(self) -> None:
        out = _run_timeline(
            page_url="https://liuxue.koolearn.com/ielts/read/answer/?id=18101",
            html=_html("剑18 Test 1", "<p>Sample passage.</p>"),
            actions=[{"type": "setSelection", "collapsed": True}, {"type": "extractSelectionFromDOM", "name": "empty_selection"}],
        )
        assert out["selectionResults"]["empty_selection"] is None

    def test_sticky_source_test_survives_many_answer_saves_and_cleans_seo_titles(self) -> None:
        block = "The study demonstrates that bears are capable of agile and thought-out behaviours."
        actions: list[dict[str, Any]] = [
            _req("xhr", "/chuguoapi/ielts/question/getQuestionData?id=4217&labelId=1097",
                 {"code": 0, "data": {"questionInfo": {"questionName": "Test 1 Passage 1", "serialNumber": "ielts--app_c16_yd_t1_p1"}}}),
            _tree_xhr("questionCode=ielts--app_c16_yd_t1_p1"),
            *(_req(
                "xhr",
                f"/chuguoapi/ielts/study/submitSingleUserAnswer?seq={i}",
                {"code": 0, "data": {"ok": True}},
                method="POST",
            ) for i in range(1, 21)),
            *_sel_dom("agile", block, "after_many_answers", {"x": 160, "y": 240, "width": 44, "height": 18}),
            {
                "type": "pushState",
                "url": "/ielts/read/4217.html",
                "html": _html("剑16  Test 1 Passage 1答案及解析_雅思阅读练习「新东方雅思官方网校」", f"<p>{block}</p>"),
            },
            {"type": "extractSelectionFromDOM", "name": "on_detail_page"},
        ]
        out = _run_timeline(
            page_url="https://liuxue.koolearn.com/ielts/read/answer/?id=4217&label=1097&source=order",
            html=_html(SEO_TITLE, f"<p>{block}</p>"),
            actions=actions,
        )
        assert out["selectionResults"]["after_many_answers"]["source_test"] == "剑16 Test 1 Passage 1"
        assert out["selectionResults"]["on_detail_page"]["source_test"] == "剑16 Test 1 Passage 1"

    def test_end_summary_route_does_not_misfire_before_result_route(self) -> None:
        r_body = {"code": 0, "data": {"correctCount": 12, "subQuestionCount": 13}}
        out = _run_timeline(
            page_url="https://liuxue.koolearn.com/ielts/read/end/?label=1097&id=4217&source=order&test=88991",
            html=_html("出国留学英语考试培训", "<div>答题结果</div>"),
            actions=[
                _req("xhr", "/chuguoapi/ielts/study/getTestResultInfoByResultId?testResultId=88991", r_body),
                {"type": "advance", "ms": 5000}, {"type": "checkpoint", "name": "after_end_page"},
                {
                    "type": "pushState",
                    "url": "/ielts/read/result/?id=4217&test=88991&source=order",
                    "html": _html("剑16 Test 1 Passage 1", "<div>Result</div>"),
                },
                _req("xhr", "/chuguoapi/ielts/study/getTestResultInfoByResultId?testResultId=88991", r_body),
                {"type": "advance", "ms": 1500}, {"type": "checkpoint", "name": "after_result_page"},
            ],
        )
        assert out["checkpoints"]["after_end_page"]["messageCount"] == 0
        assert out["checkpoints"]["after_result_page"]["messageCount"] == 1
        assert "88991" in _extract_auto_capture_parts(out["autoCaptureMessages"][0])[0]

    def test_local_passage_highlights_share_canonical_key_across_answer_result_and_detail(self) -> None:
        block = "One reason for this is that they have up to 11 centimetres of fat underneath their skin."
        out = _run_timeline(
            page_url="https://liuxue.koolearn.com/ielts/read/answer/?id=4217&label=1097&source=order",
            html=_html("剑16 Test 1 Passage 1", f"<p>{block}</p>"),
            actions=[
                {"type": "setSelection", "selectedText": "up to 11 centimetres of fat", "blockText": block},
                {"type": "highlightSelection", "name": "hl_added"},
                {
                    "type": "pushState",
                    "url": "/ielts/read/result/?id=4217&test=88991&source=order",
                }, {"type": "getHighlightState", "name": "on_result"},
                {"type": "pushState", "url": "/ielts/read/4217.html"}, {"type": "getHighlightState", "name": "on_detail"},
                {"type": "clearHighlights", "name": "cleared"}, {"type": "getHighlightState", "name": "after_clear"},
            ],
        )
        sr = out["selectionResults"]
        assert sr["hl_added"]["ok"] is True and sr["cleared"]["ok"] is True
        assert sr["hl_added"]["count"] == 1
        assert sr["on_result"]["count"] == 1
        assert sr["on_detail"]["count"] == 1
        assert sr["after_clear"]["count"] == 0

    def test_spa_passage_transition_retains_pre_pushstate_next_data_and_combines_tree_name(self) -> None:
        p1_b = "The study demonstrates that bears are capable of agile and thought-out behaviours."
        p2_b = "A The pyramids are the most famous monuments of ancient Egypt and still hold enormous interest for people in the present day."
        out = _run_timeline(
            page_url="https://liuxue.koolearn.com/ielts/read/answer/?id=4217&label=1097&source=order",
            html=_html(SEO_TITLE, f"<p>{p1_b}</p>"),
            next_data={"page": "/ielts/read/answer", "query": {"id": "4217", "label": "1097", "source": "order"},
                       "props": _next_q_body(
                           "4217", ielts="剑16  Test 1 Passage 1", qname="Test 1 Passage 1", cat="read",
                           serial="ielts--app_c16_yd_t1_p1"
                       )},
            actions=[
                _req("xhr", "/chuguoapi/ielts/question/getQuestionData?id=4217&labelId=1097",
                     {
                         "code": 0,
                         "data": {"questionInfo": {
                             "id": "4217",
                             "questionName": "Test 1 Passage 1",
                             "serialNumber": "ielts--app_c16_yd_t1_p1",
                         }},
                     }),
                _tree_xhr("questionCode=ielts--app_c16_yd_t1_p1"),
                *_sel_dom("agile", p1_b, "passage1_before_nav"),
                _req("fetch", "/_next/data/build2026/ielts/read/answer.json?id=4218&label=1097&source=order",
                     _next_q_body("4218", qname="Test 1 Passage 2", cat="read", serial="ielts--app_c16_yd_t1_p2")),
                {
                    "type": "pushState",
                    "url": "/ielts/read/answer/?id=4218&label=1097&source=order",
                    "html": _html(SEO_TITLE, f"<p>{p2_b}</p>"),
                },
                _tree_xhr("questionCode=ielts--app_c16_yd_t1_p2"),
                *_sel_dom("monuments", p2_b, "passage2_after_nav"),
                {
                    "type": "popstate",
                    "url": "/ielts/read/answer/?id=4217&label=1097&source=order",
                    "html": _html(SEO_TITLE, f"<p>{p1_b}</p>"),
                },
                *_sel_dom("agile", p1_b, "passage1_after_back"),
            ],
        )
        sr = out["selectionResults"]
        assert sr["passage1_before_nav"]["source_test"] == "剑16 Test 1 Passage 1"
        assert sr["passage2_after_nav"]["source_test"] == "剑16 Test 1 Passage 2"
        assert sr["passage1_after_back"]["source_test"] == "剑16 Test 1 Passage 1"

    def test_spa_catalog_to_passage_with_pre_pushstate_next_data_resolves_full_passage_name(self) -> None:
        p2_b = "These grand, impressive tributes to the memory of the Egyptian kings have become linked with the country."
        l_b = "The local heritage centre opens every Tuesday morning at nine."
        out = _run_timeline(
            page_url="https://liuxue.koolearn.com/ielts/practice/read/",
            html=_html("雅思阅读真题列表", "<h1>雅思阅读真题</h1>"),
            next_data={"page": "/ielts/practice/read", "query": {}, "props": {"pageProps": {}}},
            actions=[
                _req("fetch", "/_next/data/build2026/ielts/read/answer.json?id=4218&label=1097&source=order",
                     _next_q_body(
                         "4218", ielts="剑16  Test 1 Passage 2", qname="Test 1 Passage 2", cat="read",
                         serial="ielts--app_c16_yd_t1_p2"
                     )),
                {
                    "type": "pushState",
                    "url": "/ielts/read/answer/?id=4218&label=1097&source=order",
                    "html": _html(SEO_TITLE, f"<p>{p2_b}</p>"),
                },
                _tree_xhr("labelId=1097"), *_sel_dom("tributes", p2_b, "catalog_to_answer"),
                {"type": "manualCapture", "name": "answer_capture"},
                _req("fetch", "/_next/data/build2026/ielts/listen/lyric.json?id=3100",
                     _next_q_body(
                         "3100", ielts="剑16 Test 1 Part 2", qname="Test 1 Part 2", cat="listen",
                         serial="ielts--app_c16_tl_t1_p2"
                     )),
                {"type": "pushState", "url": "/ielts/listen/lyric/?id=3100", "html": _html(SEO_TITLE, f"<p>{l_b}</p>")},
                *_sel_dom("heritage centre", l_b, "listening_lyric"),
                _req(
                    "fetch",
                    "/_next/data/build2026/ielts/read/4219.json",
                    _next_q_body("4219", ielts="剑16  Test 1 Passage 3", qname="Test 1 Passage 3", cat="read"),
                ),
                {"type": "pushState", "url": "/ielts/read/4219.html", "html": _html(SEO_TITLE, f"<p>{p2_b}</p>")},
                *_sel_dom("tributes", p2_b, "detail_json_route"),
            ],
        )
        sr = out["selectionResults"]
        assert sr["catalog_to_answer"]["source_test"] == "剑16 Test 1 Passage 2"
        assert out["captures"]["answer_capture"]["dom"]["title"] == "剑16 Test 1 Passage 2"
        assert sr["listening_lyric"]["source_test"] == "剑16 Test 1 Part 2"
        assert sr["listening_lyric"]["skill"] == "listening"
        assert sr["detail_json_route"]["source_test"] == "剑16 Test 1 Passage 3"

    def test_partial_sticky_tree_name_combines_with_dom_title_instead_of_short_circuiting(self) -> None:
        p2_b = "A The pyramids are the most famous monuments of ancient Egypt."
        for body, expected in [
            (
                '<div class="style_content-area__X1y2Z">'
                '<div class="style_title__A3b4C">'
                '<span class="style_text1__D5e6F">Test 1 Passage 2</span></div></div>'
                f"<h1>The Step Pyramid of Djoser</h1><p>{p2_b}</p>",
                "剑16 Test 1 Passage 2",
            ),
            (f'<div class="style_header-left__Q9w8E">Test 1 Passage 2</div><p>{p2_b}</p>', "剑16 Test 1 Passage 2"),
            (f"<h1>The Step Pyramid of Djoser</h1><p>{p2_b}</p>", "剑16"),
        ]:
            out = _run_timeline(
                page_url="https://liuxue.koolearn.com/ielts/read/answer/?id=4218&label=1097&source=order",
                html=_html(SEO_TITLE, body),
                actions=[_tree_xhr("labelId=1097"), *_sel_dom("monuments", p2_b, "res")],
            )
            assert out["selectionResults"]["res"]["source_test"] == expected

    def test_cross_passage_isolation_prevents_stale_passage1_metadata_leaking_into_passage2(self) -> None:
        p1_b = "One reason for this is that they have up to 11 centimetres of fat underneath their skin."
        p2_b = "A The pyramids are the most famous monuments of ancient Egypt."
        p1_next = _next_q_body(
            "4217", ielts="剑16  Test 1 Passage 1", qname="Test 1 Passage 1", cat="read", serial="ielts--app_c16_yd_t1_p1"
        )
        out = _run_timeline(
            page_url="https://liuxue.koolearn.com/ielts/read/answer/?id=4217&label=1097&source=order",
            html=_html(SEO_TITLE, f"<p>{p1_b}</p>"),
            next_data={"page": "/ielts/read/[questionCode]", "query": {"id": "4217"}, "props": p1_next},
            actions=[
                _req("fetch", "/_next/data/build2026/ielts/read/answer.json?id=4217&label=1097&source=order", p1_next),
                _req("xhr", "/chuguoapi/ielts/question/getQuestionData?id=4217&labelId=1097",
                     {
                         "code": 0,
                         "data": {"questionInfo": {
                             "id": "4217",
                             "questionName": "Test 1 Passage 1",
                             "serialNumber": "ielts--app_c16_yd_t1_p1",
                         }},
                     }),
                _tree_xhr("questionCode=ielts--app_c16_yd_t1_p1"),
                {
                    "type": "pushState",
                    "url": "/ielts/read/answer/?id=4218&label=1097&source=order",
                    "html": _html(SEO_TITLE, f"<p>{p2_b}</p>"),
                },
                _tree_xhr("questionCode=ielts--app_c16_yd_t1_p1"),
                _req("xhr", "/chuguoapi/ielts/question/getQuestionData?id=4217&labelId=1097",
                     {
                         "code": 0,
                         "data": {"questionInfo": {
                             "id": "4217",
                             "ieltsName": "剑16 Test 1 Passage 1",
                             "questionName": "Test 1 Passage 1",
                             "serialNumber": "ielts--app_c16_yd_t1_p1",
                         }},
                     }),
                *_sel_dom("monuments", p2_b, "passage2_without_p2_data"),
                {"type": "pushState", "url": "/ielts/read/4218.html", "html": _html(SEO_TITLE, f"<p>{p2_b}</p>")},
                *_sel_dom("monuments", p2_b, "detail_4218_without_p2_data"),
            ],
        )
        assert out["selectionResults"]["passage2_without_p2_data"]["source_test"] == ""
        assert out["selectionResults"]["detail_4218_without_p2_data"]["source_test"] == ""

    def test_next_data_html_json_build_id_report_index_and_case_normalization(self) -> None:
        blk = "A The pyramids are the most famous monuments of ancient Egypt."
        page_html = _html(SEO_TITLE, f"<p>{blk}</p>")
        out = _run_timeline(
            page_url="https://liuxue.koolearn.com/ielts/practice/read/", html=page_html,
            actions=[
                _req("fetch", "/_next/data/build2026/ielts/read/4219.html.json?questionCode=4219.html",
                     _next_q_body("4219", ielts="剑16  Test 1 Passage 3", qname="Test 1 Passage 3", cat="read")),
                {"type": "pushState", "url": "/ielts/read/4219.html", "html": page_html}, *_sel_dom("monuments", blk, "html_json_route"),
                _req("fetch", "/_next/data/read-2026/ielts/listen/answer.json?id=3100",
                     _next_q_body("3100", ielts="剑16 Test 1 Part 2", qname="Test 1 Part 2", cat="listen")),
                {
                    "type": "pushState",
                    "url": "/ielts/listen/answer/?id=3100",
                    "html": page_html,
                }, *_sel_dom("monuments", blk, "build_id_with_read"),
                _req("fetch", "/_next/data/build2026/ielts/write/report/index.json?reportId=55",
                     _next_q_body(ielts="剑16 Test 1 Task 2", qname="Test 1 Task 2", cat="write")),
                {
                    "type": "pushState",
                    "url": "/ielts/write/report/?reportId=55",
                    "html": page_html,
                }, *_sel_dom("monuments", blk, "write_report_index"),
                _req("fetch", "/_next/data/build2026/ielts/read/ABC123.json",
                     {"pageProps": {"data": {"question": {
                         "id": "ABC123",
                         "ieltsName": "剑17 Test 2 Passage 1",
                         "questionName": "Test 2 Passage 1",
                         "category": "read",
                     }}}}),
                {
                    "type": "pushState",
                    "url": "/ielts/read/answer/?id=ABC123",
                    "html": page_html,
                }, *_sel_dom("monuments", blk, "case_normalized_pp_data"),
            ],
        )
        sr = out["selectionResults"]
        assert sr["html_json_route"]["source_test"] == "剑16 Test 1 Passage 3"
        assert sr["build_id_with_read"]["source_test"] == "剑16 Test 1 Part 2"
        assert sr["write_report_index"]["source_test"] == "剑16 Test 1 Task 2"
        assert sr["case_normalized_pp_data"]["source_test"] == "剑17 Test 2 Passage 1"

        ssr_out = _run_timeline(
            page_url="https://liuxue.koolearn.com/ielts/read/4219.html", html=page_html,
            next_data={"page": "/ielts/read/[questionCode]", "query": {"questionCode": "4219.html"},
                       "props": _next_q_body("4219", ielts="剑16 Test 1 Passage 3", qname="Test 1 Passage 3")},
            actions=_sel_dom("monuments", blk, "ssr_html_question_code"),
        )
        assert ssr_out["selectionResults"]["ssr_html_question_code"]["source_test"] == "剑16 Test 1 Passage 3"

    def test_result_id_takes_priority_over_shared_label_id_and_catalog_routes_never_collide(self) -> None:
        blk = "A The pyramids are the most famous monuments of ancient Egypt."
        page_html = _html(SEO_TITLE, f"<p>{blk}</p>")
        out = _run_timeline(
            page_url="https://liuxue.koolearn.com/ielts/read/result/?labelId=1097&test=88991", html=page_html,
            actions=[
                _req("xhr", "/chuguoapi/ielts/question/getQuestionData?testResultId=88991&labelId=1097",
                     {
                         "code": 0,
                         "data": {"questionInfo": {
                             "ieltsName": "剑16 Test 1 Passage 1",
                             "questionName": "Test 1 Passage 1",
                             "category": "read",
                         }},
                     }),
                *_sel_dom("monuments", blk, "result_88991"),
                {"type": "pushState", "url": "/ielts/read/result/?labelId=1097&test=88992", "html": page_html},
                *_sel_dom("monuments", blk, "result_88992_before_data"),
                _req("xhr", "/chuguoapi/ielts/question/getQuestionData?testResultId=88992&labelId=1097",
                     {
                         "code": 0,
                         "data": {"questionInfo": {
                             "ieltsName": "剑16 Test 1 Passage 2",
                             "questionName": "Test 1 Passage 2",
                             "category": "read",
                         }},
                     }),
                *_sel_dom("monuments", blk, "result_88992_after_data"),
            ],
        )
        sr = out["selectionResults"]
        assert sr["result_88991"]["source_test"] == "剑16 Test 1 Passage 1"
        assert sr["result_88992_before_data"]["source_test"] == ""
        assert sr["result_88992_after_data"]["source_test"] == "剑16 Test 1 Passage 2"

    def test_get_question_by_code_resolves_full_passage_name_on_numeric_id_route(self) -> None:
        blk = "A The pyramids are the most famous monuments of ancient Egypt."
        out = _run_timeline(
            page_url="https://liuxue.koolearn.com/ielts/read/answer/?id=4218&label=1097&source=order",
            html=_html(SEO_TITLE, f"<p>{blk}</p>"),
            actions=[
                _tree_xhr("labelId=1097"),
                _req("xhr", "/chuguoapi/ielts/mockTest/question/getQuestionByCode?questionCode=ielts--app_c16_yd_t1_p2",
                     {
                         "code": 0,
                         "data": {"questionInfo": {
                             "questionName": "Test 1 Passage 2",
                             "serialNumber": "ielts--app_c16_yd_t1_p2",
                             "category": "read",
                         }},
                     }),
                *_sel_dom("monuments", blk, "after_get_question_by_code"),
            ],
        )
        assert out["selectionResults"]["after_get_question_by_code"]["source_test"] == "剑16 Test 1 Passage 2"

    def test_strict_isolation_for_ssr_result_dynamic_serial_label_skill_async_fetch_and_lru(self) -> None:
        blk = "A The pyramids are the most famous monuments of ancient Egypt."
        page_html = _html(SEO_TITLE, f"<p>{blk}</p>")

        for url, nd in [
            ("https://liuxue.koolearn.com/ielts/read/result/?test=88991",
             {
                 "page": "/ielts/read/result",
                 "query": {"test": "88991"},
                 "props": _next_q_body(ielts="剑16 Test 1 Passage 1", qname="Test 1 Passage 1"),
             }),
            ("https://liuxue.koolearn.com/ielts/read/4217.html",
             {
                 "page": "/ielts/read/[questionCode]",
                 "query": {"questionCode": "4217.html"},
                 "props": _next_q_body("4217", ielts="剑16 Test 1 Passage 1"),
             }),
        ]:
            res = _run_timeline(
                page_url=url, html=page_html, next_data=nd,
                actions=[
                    {"type": "pushState", "url": "/ielts/read/result/?test=88992", "html": page_html},
                    *_sel_dom("monuments", blk, "r"),
                ],
            )
            assert res["selectionResults"]["r"]["source_test"] == ""

        iso = _run_timeline(
            page_url="https://liuxue.koolearn.com/ielts/read/answer/?id=4218&label=1097&source=order", html=page_html,
            actions=[
                _req("fetch", "/_next/data/build2026/ielts/read/answer.json?id=4218&label=1097&source=order",
                     _next_q_body("4218", qname="Test 1 Passage 2", cat="read", serial="ielts--app_c16_yd_t1_p2")),
                _tree_xhr("questionCode=ielts--app_c16_yd_t1_p2"),
                _tree_xhr("questionCode=ielts--app_c15_yd_t1_p1", "剑15"),
                _req("xhr", "/chuguoapi/ielts/question/getQuestionData?id=4218&labelId=1097",
                     {
                         "code": 0,
                         "data": {"questionInfo": {"id": "4218", "questionName": "Passage 2", "serialNumber": "ielts--app_c16_yd_t1_p2"}},
                     }),
                *(_req("fetch", f"/_next/data/build2026/ielts/read/answer.json?id={pid}&label=1999",
                       _next_q_body(str(pid), ielts=f"剑19 Test 1 Passage {pid}", cat="read")) for pid in range(9001, 9031)),
                *_sel_dom("monuments", blk, "p2_after_conflict_and_lru"),
                _req("fetch", "/chuguoapi/ielts/label/getIeltsTreeName", {"code": 0, "data": {"ieltsTreeName": "剑16"}}, deferBody=True),
                {"type": "pushState", "url": "/ielts/read/answer/?id=5100&label=1200&source=order", "html": page_html},
                {"type": "resolveDeferredFetches"},
                _tree_xhr("labelId=1097"),
                *_sel_dom("monuments", blk, "book17_isolated"),
                {"type": "pushState", "url": "/ielts/listen/result/?test=9981", "html": page_html},
                _req("xhr", "/chuguoapi/ielts/question/getQuestionData?id=4217&labelId=1097",
                     {
                         "code": 0,
                         "data": {"questionInfo": {
                             "id": "4217",
                             "ieltsName": "剑16 Test 1 Passage 1",
                             "category": "read",
                             "serialNumber": "ielts--app_c16_yd_t1_p1",
                         }},
                     }),
                *_sel_dom("monuments", blk, "listening_isolated_from_reading"),
            ],
        )
        sr = iso["selectionResults"]
        assert sr["p2_after_conflict_and_lru"]["source_test"] == "剑16 Test 1 Passage 2"
        assert sr["book17_isolated"]["source_test"] == ""
        assert sr["listening_isolated_from_reading"]["source_test"] == ""

    def test_prose_h1_and_question_headers_do_not_override_clean_page_title(self) -> None:
        blk = "A The pyramids are the most famous monuments of ancient Egypt."
        out = _run_timeline(
            page_url="https://liuxue.koolearn.com/ielts/read/4218.html",
            html=_html("剑16 Test 1 Passage 2答案及解析_雅思阅读练习「新东方」", f"<h1>The Step Pyramid of Djoser</h1><h2>Questions 1-7</h2><p>{blk}</p>"),
            actions=_sel_dom("monuments", blk, "clean_page_title_wins"),
        )
        assert out["selectionResults"]["clean_page_title_wins"]["source_test"] == "剑16 Test 1 Passage 2"

    def test_cmd_s_quick_save_preserves_active_selection_popover_before_posting_clip(self) -> None:
        blk = "Happiness could be achieved by leading a virtuous life."
        out = _run_timeline(
            page_url="https://liuxue.koolearn.com/ielts/listen/answer/?id=4203",
            html=_html("剑16 Test 1 Part 4", f"<p>{blk}</p>"), page_title="剑16 Test 1 Part 4",
            enable_selection_handlers=True, pure_mode=True,
            actions=[
                {"type": "setSelection", "selectedText": "virtuous", "blockText": blk},
                {"type": "dispatchDocEvent", "event": {"type": "mouseup", "button": 0}},
                {"type": "advance", "ms": 200},
                {"type": "dispatchDocEvent", "event": {"type": "keydown", "key": "s", "metaKey": True, "ctrlKey": False, "altKey": False}},
            ],
        )
        events = out["selectionEvents"]
        assert len(events) == 2
        assert (events[0]["handler"], events[0]["message"]["selected_text"]) == ("selection", "virtuous")
        assert (events[1]["handler"], events[1]["message"]["selected_text"]) == ("quickSave", "virtuous")
        assert not any(ev["handler"] == "selection" and ev["message"] is None for ev in events)

    def test_writing_source_code_normalizes_c16_t1_t1_on_capture(self) -> None:
        blk = "The charts below show the changes in ownership of electrical appliances in households."
        out = _run_timeline(
            page_url="https://liuxue.koolearn.com/ielts/write/answer/?id=4191",
            html=_html("剑16 C16-T1-T1答案及解析_雅思写作练习「新东方」", f"<p>{blk}</p>"),
            next_data={"props": {"pageProps": {"questionInfo": {"id": "4191", "ieltsTreeName": "剑16", "questionName": "C16-T1-T1"}}}},
            actions=_sel_dom("households", blk, "writing_task1"),
        )
        clip = out["selectionResults"]["writing_task1"]
        assert (clip["skill"], clip["source_test"]) == ("writing", "剑16 Test 1 Task 1")

    def test_end_to_result_reuses_exact_result_id_cache_without_second_xhr_and_isolates_passages(self) -> None:
        mk_q = lambda qid, name, txt: {
            "code": 0,
            "data": {"questionInfo": {"id": qid, "ieltsName": name, "questionType": "read", "stem": f"<p>{txt * 10}</p>"}},
        }
        mk_r = lambda rid, code, ans: {
            "code": 0,
            "data": {"testResultId": rid, "testResultProcessVos": [{"childQuestionCode": code, "userAnswer": [ans], "userResults": ["1"]}]},
        }

        out = _run_timeline(
            page_url="https://liuxue.koolearn.com/ielts/read/answer/?id=4220&source=order",
            html=_html("剑16 Test 2 Passage 1", "<div>Answering P1</div>"),
            actions=[
                _req(
                    "xhr",
                    "/chuguoapi/ielts/question/getQuestionData?id=4220",
                    mk_q(4220, "剑16 Test 2 Passage 1", "The Timber Beacons of Northport synthetic passage text. "),
                ),
                {
                    "type": "pushState",
                    "url": "/ielts/read/end/?id=4220&test=90001011&source=order",
                    "html": _html("答题结果", "<div>End P1</div>"),
                },
                {
                    "type": "pushState",
                    "url": "/ielts/read/result/?id=4220&test=90001011&source=order",
                    "html": _html("剑16 Test 2 Passage 1", "<div>Result P1</div>"),
                },
                _req(
                    "xhr",
                    "/chuguoapi/ielts/study/getTestResultInfoByResultId?testResultId=90001011",
                    mk_r(90001011, "c16_t2_p1_q1", "TRUE"),
                ),
                {"type": "advance", "ms": 1200}, {"type": "checkpoint", "name": "after_p1_result"},
                {
                    "type": "pushState",
                    "url": "/ielts/read/answer/?id=4221&source=order",
                    "html": _html("剑16 Test 2 Passage 2", "<div>Answering P2</div>"),
                },
                _req(
                    "xhr",
                    "/chuguoapi/ielts/question/getQuestionData?id=4221",
                    mk_q(4221, "剑16 Test 2 Passage 2", "Networks Beneath the Canopy synthetic passage text. "),
                ),
                {
                    "type": "pushState",
                    "url": "/ielts/read/end/?id=4221&test=90001012&source=order",
                    "html": _html("答题结果", "<div>End P2</div>"),
                },
                _req(
                    "xhr",
                    "/chuguoapi/ielts/study/getTestResultInfoByResultId?testResultId=90001012",
                    mk_r(90001012, "c16_t2_p2_q14", "D"),
                ),
                {"type": "advance", "ms": 3000}, {"type": "checkpoint", "name": "after_p2_end"},
                {
                    "type": "pushState",
                    "url": "/ielts/read/result/?id=4221&test=90001012&source=order",
                    "html": _html("答题结果", "<div>Result P2</div>"),
                },
                {"type": "advance", "ms": 1200}, {"type": "checkpoint", "name": "after_p2_result_cached_reuse"},
                {
                    "type": "pushState",
                    "url": "/ielts/read/result/?id=4222&test=90001003&source=order",
                    "html": _html("加载中", "<div>Loading P3</div>"),
                },
                {"type": "advance", "ms": 1500}, {"type": "checkpoint", "name": "p3_before_own_result"},
            ],
        )
        cp = out["checkpoints"]
        assert [cp[k]["messageCount"] for k in (
            "after_p1_result",
            "after_p2_end",
            "after_p2_result_cached_reuse",
            "p3_before_own_result",
        )] == [1, 1, 2, 2]
        p1_fp, _ = _extract_auto_capture_parts(out["autoCaptureMessages"][0])
        p2_fp, p2_payload = _extract_auto_capture_parts(out["autoCaptureMessages"][1])
        assert p1_fp == "koolearn:reading:result:90001011"
        assert p2_fp == "koolearn:reading:result:90001012"
        assert p2_payload["dom"]["title"] == "剑16 Test 2 Passage 2"
        p2_urls = [e["url"] for e in p2_payload["network_cache"] + p2_payload["pinned_cache"]]
        assert any("getTestResultInfoByResultId?testResultId=90001012" in u for u in p2_urls)
        assert any("getQuestionData?id=4221" in u for u in p2_urls)

        mock_out = _run_timeline(
            page_url="https://liuxue.koolearn.com/ielts/newmock/result/?test=55099", html=_html("模考总报告", "<div>Summary Hub</div>"),
            actions=[
                _req(
                    "fetch",
                    "/chuguoapi/ielts/mock/getMockReport?testResultId=55099",
                    {"code": 0, "data": {"testResultId": 55099, "labelName": "剑16 模考2"}},
                ),
                {"type": "advance", "ms": 2500}, {"type": "checkpoint", "name": "on_hub"},
                {
                    "type": "pushState",
                    "url": "/ielts/newmock/analysis/read/?test=55099",
                    "html": _html("剑16 模考2 阅读解析", "<div>Mock Read</div>"),
                },
                {"type": "advance", "ms": 1200}, {"type": "checkpoint", "name": "on_analysis_reused"},
            ],
        )
        assert mock_out["checkpoints"]["on_hub"]["messageCount"] == 0
        assert mock_out["checkpoints"]["on_analysis_reused"]["messageCount"] == 1
        assert "55099" in _extract_auto_capture_parts(mock_out["autoCaptureMessages"][0])[0]

    def test_host_kvo_sync_route_from_host_recovers_bypassed_pushstate_and_is_idempotent(self) -> None:
        target_url = "https://liuxue.koolearn.com/ielts/read/result/?id=4222&test=90001003&source=order"
        out = _run_timeline(
            page_url="https://liuxue.koolearn.com/ielts/read/answer/?id=4222&source=order",
            html=_html("剑16 Test 2 Passage 3", "<div>Answering P3</div>"),
            actions=[
                _req(
                    "xhr",
                    "/chuguoapi/ielts/question/getQuestionData?id=4222",
                    {
                        "code": 0,
                        "data": {
                            "questionInfo": {
                                "id": 4222,
                                "ieltsName": "剑16 Test 2 Passage 3",
                                "questionType": "read",
                                "stem": (
                                    "<p>"
                                    + ("Designing Resilient Civic Plazas synthetic passage text. " * 10)
                                    + "</p>"
                                ),
                            }
                        },
                    },
                ),
                {
                    "type": "pushState",
                    "url": "/ielts/read/end/?id=4222&test=90001003&source=order",
                    "html": _html("答题结果", "<div>End P3</div>"),
                },
                _req("xhr", "/chuguoapi/ielts/study/getTestResultInfoByResultId?testResultId=90001003",
                     {
                         "code": 0,
                         "data": {
                             "testResultId": 90001003,
                             "testResultProcessVos": [{"childQuestionCode": "c16_t2_p3_q27", "userAnswer": ["B"], "userResults": ["1"]}],
                         },
                     }),
                {"type": "syncRouteFromHost", "url": target_url, "name": "pre_commit_guard"},
                {"type": "advance", "ms": 1500}, {"type": "checkpoint", "name": "still_on_end"},
                {"type": "bypassPushState", "url": target_url, "html": _html("答题结果", "<div>Result P3</div>")},
                {"type": "syncRouteFromHost", "url": target_url, "name": "kvo_sync"},
                {"type": "syncRouteFromHost", "url": target_url, "name": "did_finish_idempotent"},
                {"type": "advance", "ms": 1200}, {"type": "checkpoint", "name": "after_host_sync_capture"},
                {"type": "syncRouteFromHost", "url": target_url, "name": "post_dispatch_idempotent"},
                {"type": "advance", "ms": 12000}, {"type": "checkpoint", "name": "after_long_dwell"},
            ],
        )
        sr, cp = out["syncResults"], out["checkpoints"]
        assert sr["pre_commit_guard"] is False
        assert sr["kvo_sync"] is True
        assert sr["did_finish_idempotent"] is False
        assert sr["post_dispatch_idempotent"] is False
        assert cp["still_on_end"]["messageCount"] == 0
        assert cp["after_host_sync_capture"]["messageCount"] == 1
        assert cp["after_long_dwell"]["messageCount"] == 1
        msg = out["autoCaptureMessages"][0]["message"]
        fp, payload = _extract_auto_capture_parts(out["autoCaptureMessages"][0])
        assert fp == "koolearn:reading:result:90001003"
        assert msg["bridge_telemetry"]["trigger_source"] == "host_route_sync"
        assert payload["dom"]["title"] == "剑16 Test 2 Passage 3"

        proto_out = _run_timeline(
            page_url="https://liuxue.koolearn.com/ielts/read/end/?id=4222&test=90001014&source=order",
            html=_html("答题结果", "<div>End</div>"),
            actions=[
                _req("xhr", "/chuguoapi/ielts/study/getTestResultInfoByResultId?testResultId=90001014",
                     {"code": 0, "data": [{"childQuestionCode": "q27", "userAnswer": ["A"], "userResults": ["1"]}]}),
                {
                    "type": "protoPushState",
                    "url": "/ielts/read/result/?id=4222&test=90001014&source=order",
                    "html": _html("剑16 Test 2 Passage 3", "<div>Result</div>"),
                },
                {"type": "advance", "ms": 1200},
            ],
        )
        assert len(proto_out["autoCaptureMessages"]) == 1
        assert _extract_auto_capture_parts(proto_out["autoCaptureMessages"][0])[0] == "koolearn:reading:result:90001014"


class TestAutoCapturePassMemoizationAndBoundedSerialization:
    def test_auto_capture_pass_memoizes_coverage_and_tier_and_preserves_capture_shape(self) -> None:
        html = (FIXTURES_DIR / "koolearn_listening_dom_sample.html").read_text(encoding="utf-8")
        out = run_bridge_harness(
            {
                "pageUrl": "https://liuxue.koolearn.com/ielts/listen/result/?test=9981",
                "html": html,
                "enableMediaHandler": False,
                "enableMutationObserver": False,
                "instrumentCaptureMetrics": True,
                "actions": [
                    _req(
                        "fetch",
                        "/chuguoapi/ielts/question/getQuestionData?paperId=181",
                        _sample_listening_question_response(181),
                    ),
                    _req(
                        "fetch",
                        "/chuguoapi/ielts/study/getTestResultInfoByResultId?testResultId=9981",
                        _sample_listening_result_response(9981),
                    ),
                    {"type": "advance", "ms": 1200},
                    {"type": "checkpoint", "name": "after_single_pass"},
                    {"type": "capture", "name": "manual_capture"},
                ],
            },
            timeout=20.0,
        )
        assert len(out["autoCaptureMessages"]) == 1
        counts = out["checkpoints"]["after_single_pass"]["captureMetricCounts"]
        assert counts == {
            "computeLoadedQuestionCoverage": 1,
            "computeCompletenessTier": 1,
        }, f"Expected coverage and tier to run once per pass, got {counts}"

        manual_payload = out["captures"]["manual_capture"]
        assert set(manual_payload.keys()) == {
            "source_url",
            "page_title",
            "skill_hint",
            "source_fingerprint",
            "route_context",
            "dom",
            "network_cache",
            "pinned_cache",
            "identity_hints",
            "bridge_telemetry",
        }
        fp, auto_payload = _extract_auto_capture_parts(out["autoCaptureMessages"][0])
        assert fp == manual_payload["source_fingerprint"]
        assert auto_payload["source_fingerprint"] == manual_payload["source_fingerprint"]

    def test_oversized_payload_serializes_caches_once_and_trims_excerpt(self) -> None:
        long_excerpt_html = _html(
            "剑18 Test 1 听力解析",
            "<h1>剑18 Test 1</h1><article>" + ("Listening transcript excerpt sentence. " * 400) + "</article>",
        )
        big_blob = "A" * (1024 * 1024)
        actions: list[dict[str, Any]] = [
            # Pin a question response early, then push enough filler requests to evict it from network_cache into pinned_cache.
            _req(
                "fetch",
                "/chuguoapi/ielts/question/getQuestionData?paperId=181&pinned=1",
                {
                    "code": 0,
                    "data": {
                        "paperId": 181,
                        "paperName": "剑18 Test 1",
                        "blob": big_blob,
                        "questionList": [{"q_num": 1, "part": 1, "correct_answer": "45"}],
                    },
                },
            ),
        ]
        for idx in range(16):
            actions.append(
                _req(
                    "fetch",
                    f"/chuguoapi/ielts/study/getQuestionDetail?filler={idx}",
                    {"code": 0, "data": {"filler": idx}},
                )
            )
        actions.extend(
            [
                _req(
                    "fetch",
                    "/chuguoapi/ielts/question/getQuestionData?paperId=182",
                    {"code": 0, "data": {"paperId": 182, "paperName": "剑18 Test 1", "blob": big_blob}},
                ),
                _req(
                    "fetch",
                    "/chuguoapi/ielts/question/getQuestionData?paperId=183",
                    {"code": 0, "data": {"paperId": 183, "paperName": "剑18 Test 1", "blob": big_blob}},
                ),
                _req(
                    "fetch",
                    "/chuguoapi/ielts/study/getTestResultInfoByResultId?testResultId=9981",
                    {
                        "code": 0,
                        "data": {
                            "testResultId": 9981,
                            "paperName": "剑18 Test 1",
                            "skill": "listening",
                            "blob": big_blob,
                            "totalCount": 40,
                            "correctCount": 26,
                            "userAnswers": [{"q_num": 1, "user_answer": "45", "is_correct": True}],
                        },
                    },
                ),
                {"type": "advance", "ms": 1200},
                {"type": "checkpoint", "name": "after_oversized_pass"},
            ]
        )
        out = run_bridge_harness(
            {
                "pageUrl": "https://liuxue.koolearn.com/ielts/listen/result/?test=9981",
                "html": long_excerpt_html,
                "enableMediaHandler": False,
                "enableMutationObserver": False,
                "instrumentJsonStringify": True,
                "useRealPerfNow": True,
                "actions": actions,
            },
            timeout=30.0,
        )
        assert len(out["autoCaptureMessages"]) == 1
        msg = out["autoCaptureMessages"][0]["message"]
        fp, payload = _extract_auto_capture_parts(out["autoCaptureMessages"][0])
        assert "9981" in fp
        assert len(payload["network_cache"]) >= 1
        assert len(payload["pinned_cache"]) >= 1

        stats = out["checkpoints"]["after_oversized_pass"]["jsonStringifyStats"]
        assert stats["networkCacheSerializations"] == 1, f"Expected network_cache serialized once, got {stats}"
        assert stats["pinnedCacheSerializations"] == 1, f"Expected pinned_cache serialized once, got {stats}"
        assert stats["domSerializations"] == 2, f"Expected dom serialized twice (initial + trimmed), got {stats}"
        assert stats["fullPayloadSerializations"] == 0, f"Expected no full-payload re-stringify, got {stats}"

        telemetry = msg["bridge_telemetry"]
        assert telemetry["diagnostics"]["trimmed_excerpt"] == 1
        assert len(payload["dom"]["text_excerpt"]) == 8000
        assert telemetry["payload_bytes"] == len(json.dumps(payload, separators=(",", ":"), ensure_ascii=False))
        assert isinstance(telemetry["js_capture_ms"], (int, float)) and telemetry["js_capture_ms"] >= 0

    def test_post_auto_capture_dictionary_fallback_when_json_stringify_throws(self) -> None:
        html = (FIXTURES_DIR / "koolearn_listening_dom_sample.html").read_text(encoding="utf-8")
        out = run_bridge_harness(
            {
                "pageUrl": "https://liuxue.koolearn.com/ielts/listen/result/?test=9981",
                "html": html,
                "enableMediaHandler": False,
                "enableMutationObserver": False,
                "throwOnPayloadStringify": True,
                "actions": [
                    _req(
                        "fetch",
                        "/chuguoapi/ielts/study/getTestResultInfoByResultId?testResultId=9981",
                        _sample_listening_result_response(9981),
                    ),
                    {"type": "advance", "ms": 1200},
                ],
            },
            timeout=20.0,
        )
        assert len(out["autoCaptureMessages"]) == 1
        assert out["rawAutoCaptureMessages"][0]["raw"] is None
        msg = out["autoCaptureMessages"][0]["message"]
        fp, payload = _extract_auto_capture_parts(out["autoCaptureMessages"][0])
        assert "9981" in fp
        assert msg["bridge_telemetry"]["payload_bytes"] == 0
        assert msg["bridge_telemetry"]["diagnostics"]["js_errors"] >= 1
        assert payload["skill_hint"] == "listening"


class TestPreDomGatingTreeWalkerAndStyleMemoization:
    def test_tier3_auto_capture_short_circuits_before_extract_dom_on_redundant_retries_and_resumes_on_new_data(self) -> None:
        html = _html(
            "剑18 Test 1 阅读解析",
            "<h1>剑18 Test 1 Passage 1</h1><div class=\"lyric-wrap-read\"><p>" + ("Passage text sentence. " * 20) + "</p></div>",
        )
        rich_question_resp = {
            "code": 0,
            "data": {
                "paperId": 281,
                "paperName": "剑18 Test 1",
                "serialNumber": "ielts_c18_t1_p1",
                "stem": "Reading passage stem content " * 15,
                "questionList": [
                    {"q_num": 1, "part": 1, "correct_answer": "TRUE"},
                    {"q_num": 2, "part": 1, "correct_answer": "FALSE"},
                ],
            },
        }
        result_resp = {
            "code": 0,
            "data": {
                "testResultId": 7742,
                "paperName": "剑18 Test 1",
                "skill": "reading",
                "totalCount": 13,
                "correctCount": 11,
                "userAnswers": [
                    {"q_num": 1, "user_answer": "TRUE", "is_correct": True},
                    {"q_num": 2, "user_answer": "FALSE", "is_correct": True},
                ],
            },
        }
        new_part_question_resp = {
            "code": 0,
            "data": {
                "paperId": 282,
                "paperName": "剑18 Test 1",
                "serialNumber": "ielts_c18_t1_p2",
                "stem": "Reading passage 2 stem content " * 15,
                "questionList": [
                    {"q_num": 14, "part": 2, "correct_answer": "YES"},
                ],
            },
        }
        out = run_bridge_harness(
            {
                "pageUrl": "https://liuxue.koolearn.com/ielts/read/result/?testResultId=7742",
                "html": html,
                "enableMediaHandler": False,
                "enableMutationObserver": True,
                "instrumentExtractDom": True,
                "actions": [
                    _req("fetch", "/chuguoapi/ielts/question/getQuestionData?paperId=281", rich_question_resp),
                    _req("fetch", "/chuguoapi/ielts/study/getTestResultInfoByResultId?testResultId=7742", result_resp),
                    {"type": "advance", "ms": 1200},
                    {"type": "checkpoint", "name": "after_tier3_dispatch"},
                    # Redundant retries: DOM mutation, visibility resume, host sync on same route, unrelated network response
                    {"type": "mutateBody", "addedClass": "redundant-banner"},
                    {"type": "advance", "ms": 2000},
                    {"type": "setVisibility", "hidden": True},
                    {"type": "setVisibility", "hidden": False},
                    {"type": "advance", "ms": 2000},
                    {"type": "syncRouteFromHost", "url": "https://liuxue.koolearn.com/ielts/read/result/?testResultId=7742"},
                    {"type": "advance", "ms": 2000},
                    _req("fetch", "/chuguoapi/ielts/user/getUserProfile", {"code": 0, "data": {"nickname": "learner"}}),
                    {"type": "advance", "ms": 2000},
                    {"type": "checkpoint", "name": "after_redundant_retries"},
                    # New compatible network response (new part key & sequence) MUST run extractDom and re-dispatch
                    _req("fetch", "/chuguoapi/ielts/question/getQuestionData?paperId=282", new_part_question_resp),
                    {"type": "advance", "ms": 1200},
                    {"type": "checkpoint", "name": "after_new_part_network"},
                    # Explicit manual_retry MUST run extractDom
                    {"type": "retryAutoCapture"},
                    {"type": "advance", "ms": 1200},
                    {"type": "checkpoint", "name": "after_manual_retry"},
                    # Direct bridge.capture() MUST run extractDom
                    {"type": "capture", "name": "direct_capture"},
                    {"type": "checkpoint", "name": "after_direct_capture"},
                ],
            },
            timeout=20.0,
        )
        cp = out["checkpoints"]
        assert cp["after_tier3_dispatch"]["messageCount"] == 1
        assert out["autoCaptureMessages"][0]["message"]["bridge_telemetry"]["completeness_tier"] == 3
        first_dom_calls = cp["after_tier3_dispatch"]["extractDomStats"]["extractDomCalls"]
        assert first_dom_calls == 1, f"Expected exactly 1 extractDom call for initial tier-3 dispatch, got {first_dom_calls}"

        # Redundant retries after tier-3 dispatch must perform ZERO additional extractDom scans
        assert cp["after_redundant_retries"]["messageCount"] == 1
        assert cp["after_redundant_retries"]["extractDomStats"]["extractDomCalls"] == first_dom_calls, (
            f"Expected zero extractDom calls on redundant tier-3 retries, got {cp['after_redundant_retries']['extractDomStats']}"
        )

        # New part key / compatible network response must run extractDom and dispatch updated coverage
        assert cp["after_new_part_network"]["messageCount"] == 2
        assert cp["after_new_part_network"]["extractDomStats"]["extractDomCalls"] == first_dom_calls + 1

        # Explicit manual_retry must run extractDom
        assert cp["after_manual_retry"]["messageCount"] == 3
        assert cp["after_manual_retry"]["extractDomStats"]["extractDomCalls"] == first_dom_calls + 2

        # Direct window.__ieltsWorkbenchBridge.capture() must run extractDom
        assert cp["after_direct_capture"]["extractDomStats"]["extractDomCalls"] == first_dom_calls + 3
        assert out["captures"]["direct_capture"]["dom"]["transcripts"]

    def test_tree_walker_passage_extraction_parity_zero_clones_and_benchmark(self) -> None:
        import subprocess
        from conftest import BRIDGE_JS

        node_script = r"""
const fs = require("fs");
const vm = require("vm");
const bridgePath = process.argv[1];
const bridgeSource = fs.readFileSync(bridgePath, "utf8");

class MockNode {
  constructor(nodeType, nodeValue = null) {
    this.nodeType = nodeType;
    this.nodeValue = nodeValue;
    this.parentNode = null;
    this.parentElement = null;
    this.childNodes = [];
    this.isConnected = true;
  }
  appendChild(child) {
    child.parentNode = this;
    child.parentElement = this.nodeType === 1 ? this : null;
    child.isConnected = this.isConnected;
    this.childNodes.push(child);
    return child;
  }
}

let cloneNodeCalls = 0;
let passageInnerHtmlReads = 0;

class MockElement extends MockNode {
  constructor(tagName, attrs = {}) {
    super(1, null);
    this.tagName = tagName.toUpperCase();
    this.attrs = {};
    let attrCount = 0;
    for (const [k, v] of Object.entries(attrs)) { this.attrs[k.toLowerCase()] = String(v); attrCount += 1; }
    this._hasAttrs = attrCount > 0;
    this.className = this.attrs["class"] || "";
    this.id = this.attrs["id"] || "";
    this.hidden = "hidden" in this.attrs && this.attrs["hidden"] !== "false";
    this.style = {};
    this._trapInnerHtml = false;
    this._rawInnerHtml = "";
  }
  hasAttributes() { return this._hasAttrs; }
  get children() { return this.childNodes.filter((n) => n.nodeType === 1); }
  get childElementCount() {
    let c = 0;
    for (const n of this.childNodes) if (n.nodeType === 1) c += 1;
    return c;
  }
  get textContent() {
    let out = "";
    for (const ch of this.childNodes) out += ch.nodeType === 3 ? (ch.nodeValue || "") : ch.textContent;
    return out;
  }
  get innerHTML() {
    if (this._trapInnerHtml) passageInnerHtmlReads += 1;
    return this._rawInnerHtml;
  }
  getAttribute(name) {
    const k = String(name).toLowerCase();
    return k in this.attrs ? this.attrs[k] : null;
  }
  cloneNode() {
    cloneNodeCalls += 1;
    throw new Error("cloneNode must not be called on live DOM passage elements");
  }
  querySelectorAll() { return []; }
  querySelector() { return null; }
}

const NodeFilterObj = {
  SHOW_ELEMENT: 1,
  SHOW_TEXT: 4,
  FILTER_ACCEPT: 1,
  FILTER_REJECT: 2,
  FILTER_SKIP: 3,
};

function createTreeWalker(root, whatToShow, filter) {
  const acceptFn = typeof filter === "function" ? filter : filter && filter.acceptNode;
  let current = root;
  const matches = (n) => {
    const mask = n.nodeType === 1 ? 1 : n.nodeType === 3 ? 4 : 0;
    return Boolean(whatToShow & mask);
  };
  const nextSibOf = (n) => {
    const p = n.parentNode;
    if (!p) return null;
    const idx = p.childNodes.indexOf(n);
    return idx >= 0 && idx + 1 < p.childNodes.length ? p.childNodes[idx + 1] : null;
  };
  return {
    get currentNode() { return current; },
    parentNode() {
      let cur = current;
      while (cur && cur !== root) {
        cur = cur.parentNode;
        if (!cur || cur === root) { current = root; return null; }
        if (matches(cur) && (!acceptFn || acceptFn(cur) === 1)) { current = cur; return cur; }
      }
      return null;
    },
    nextSibling() {
      let cur = current;
      if (!cur || cur === root) return null;
      let sib = nextSibOf(cur);
      while (sib) {
        if (matches(sib) && (!acceptFn || acceptFn(sib) === 1)) { current = sib; return sib; }
        sib = nextSibOf(sib);
      }
      return null;
    },
    nextNode() {
      let cur = current;
      while (cur) {
        let next = cur.childNodes && cur.childNodes.length > 0 ? cur.childNodes[0] : null;
        if (!next) {
          let up = cur;
          while (up && up !== root) {
            const sib = nextSibOf(up);
            if (sib) { next = sib; break; }
            up = up.parentNode;
          }
        }
        if (!next) return null;
        cur = next;
        if (!matches(cur)) continue;
        const res = acceptFn ? acceptFn(cur) : 1;
        if (res === 1) { current = cur; return cur; }
        if (res === 2) {
          let up = cur;
          let after = null;
          while (up && up !== root) {
            const sib = nextSibOf(up);
            if (sib) { after = sib; break; }
            up = up.parentNode;
          }
          if (!after) return null;
          cur = after;
          if (matches(cur) && (!acceptFn || acceptFn(cur) === 1)) { current = cur; return cur; }
        }
      }
      return null;
    },
  };
}

function buildPassage(passageIdx) {
  const root = new MockElement("div", { class: "lyric-wrap-read" });
  const htmlParts = [];
  // Build ~34.2 KB HTML per passage with realistic formatting, entities, and clutter nodes
  for (let p = 0; p < 34; p += 1) {
    const pEl = new MockElement("p");
    const t1 = `Passage ${passageIdx + 1} paragraph ${p + 1}: Researchers observed `;
    const strongText = `unprecedented\u00a0shifts`;
    const t2 = ` in coastal sedimentation \u2014 a finding that challenges earlier models of estuarine dynamics`;
    const emText = ` across the northern basin`;
    const t3 = ` & confirms long-term tidal stability. `;
    const spanText = `Archival core records from 1890\u20132024 demonstrate consistent mineral layering across twelve monitoring stations.`;
    const t4 = `Additional line detail after break for reading verification.`;

    pEl.appendChild(new MockNode(3, t1));
    const strongEl = new MockElement("strong");
    strongEl.appendChild(new MockNode(3, strongText));
    pEl.appendChild(strongEl);
    pEl.appendChild(new MockNode(3, t2));
    const emEl = new MockElement("em");
    emEl.appendChild(new MockNode(3, emText));
    pEl.appendChild(emEl);
    pEl.appendChild(new MockNode(3, t3));
    const spanEl = new MockElement("span", { class: "sentence-hl" });
    spanEl.appendChild(new MockNode(3, spanText));
    pEl.appendChild(spanEl);
    pEl.appendChild(new MockElement("br"));
    pEl.appendChild(new MockNode(3, t4));

    // Inject clutter nodes that must be rejected cleanly
    const btn = new MockElement("button", { class: "copy-btn" });
    btn.appendChild(new MockNode(3, "Collect"));
    pEl.appendChild(btn);

    const op = new MockElement("span", { class: "style_operate__xyz" });
    op.appendChild(new MockNode(3, "VIP Notes"));
    pEl.appendChild(op);

    const zh = new MockElement("span", { class: "translate-box" });
    zh.appendChild(new MockNode(3, "中文翻译噪声"));
    pEl.appendChild(zh);

    const clutter = new MockElement("span", { "data-ielts-wb-clutter": "1" });
    clutter.appendChild(new MockNode(3, "Clutter"));
    pEl.appendChild(clutter);

    const ariaH = new MockElement("span", { "aria-hidden": "true" });
    ariaH.appendChild(new MockNode(3, "SR-Hidden"));
    pEl.appendChild(ariaH);

    const hiddenEl = new MockElement("div", { hidden: "" });
    hiddenEl.appendChild(new MockNode(3, "Hidden Block"));
    pEl.appendChild(hiddenEl);

    const scriptEl = new MockElement("script");
    scriptEl.appendChild(new MockNode(3, "window.__noise = 1;"));
    pEl.appendChild(scriptEl);

    root.appendChild(pEl);
    // Clean HTML matching post-stripHiddenAndClutterFromClone output
    htmlParts.push(
      `<p>${t1}<strong>unprecedented&nbsp;shifts</strong> in coastal sedimentation &mdash; a finding that challenges earlier models of estuarine dynamics<em>${emText}</em> &amp; confirms long-term tidal stability. <span class="sentence-hl">Archival core records from 1890&ndash;2024 demonstrate consistent mineral layering across twelve monitoring stations.</span><br/>${t4}<span data-ielts-wb-clutter="1">Clutter</span><span aria-hidden="true">SR-Hidden</span><div hidden>Hidden Block</div><script>window.__noise = 1;</script></p>`
    );
  }
  root._rawInnerHtml = htmlParts.join("");
  root._trapInnerHtml = true;
  return { root, rawHtml: htmlParts.join("") };
}

const passages = [buildPassage(0), buildPassage(1), buildPassage(2)];
const body = new MockElement("body");
const h1 = new MockElement("h1");
h1.appendChild(new MockNode(3, "剑18 Test 1 阅读解析"));
body.appendChild(h1);
for (const p of passages) body.appendChild(p.root);

const docObj = {
  title: "剑18 Test 1 阅读解析",
  readyState: "complete",
  visibilityState: "visible",
  hidden: false,
  body,
  documentElement: new MockElement("html"),
  createTreeWalker,
  getElementById: () => null,
  getElementsByTagName: () => [],
  querySelector(sel) {
    if (sel === "main") return null;
    if (sel.includes("lyric-wrap")) return passages[0].root;
    return null;
  },
  querySelectorAll(sel) {
    if (sel === "h1, h2, h3") return [h1];
    if (sel.includes("lyric-wrap")) return passages.map((p) => p.root);
    return [];
  },
  addEventListener: () => {},
  removeEventListener: () => {},
};

Object.assign(globalThis, {
  Element: MockElement,
  NodeFilter: NodeFilterObj,
  document: docObj,
  location: { href: "https://liuxue.koolearn.com/ielts/read/result/?testResultId=7742", origin: "https://liuxue.koolearn.com", hostname: "liuxue.koolearn.com", pathname: "/ielts/read/result/", search: "?testResultId=7742" },
  performance: { now: () => Number(process.hrtime.bigint()) / 1e6, getEntriesByType: () => [] },
  getComputedStyle: () => ({ display: "block", visibility: "visible", opacity: "1" }),
  addEventListener: () => {},
  removeEventListener: () => {},
  webkit: { messageHandlers: {} },
});
globalThis.window = globalThis;
globalThis.self = globalThis;
globalThis.top = globalThis;

// Expose internal extractRichBlockText + htmlToNormalizedText for direct parity + benchmark
const instrumented = bridgeSource.replace(
  "window.__ieltsWorkbenchBridge = {",
  "window.__ieltsBenchExports = { extractRichBlockText, htmlToNormalizedText }; window.__ieltsWorkbenchBridge = {"
);
vm.runInThisContext(instrumented, { filename: bridgePath });

const { extractRichBlockText, htmlToNormalizedText } = globalThis.__ieltsBenchExports;

// 1. Parity check for both paragraphMode=false (reading passages) and paragraphMode=true (writing)
for (const paragraphMode of [false, true]) {
  for (let i = 0; i < passages.length; i += 1) {
    const walkerText = extractRichBlockText(passages[i].root, paragraphMode);
    const legacyText = htmlToNormalizedText(passages[i].rawHtml, paragraphMode);
    if (walkerText !== legacyText) {
      throw new Error(`Parity mismatch (paragraphMode=${paragraphMode}, passage=${i}): walker len=${walkerText.length}, legacy len=${legacyText.length}`);
    }
  }
}

// 2. Warmup + Benchmark 12 passes of 3 passages: legacy htmlToNormalizedText vs TreeWalker
for (let w = 0; w < 2; w += 1) {
  for (const p of passages) {
    htmlToNormalizedText(p.rawHtml, false);
    extractRichBlockText(p.root, false);
  }
}
const PASSES = 12;
const tLegacyStart = process.hrtime.bigint();
let legacyChars = 0;
for (let pass = 0; pass < PASSES; pass += 1) {
  for (const p of passages) legacyChars = htmlToNormalizedText(p.rawHtml, false).length;
}
const legacyMs = Number(process.hrtime.bigint() - tLegacyStart) / 1e6;

const tWalkerStart = process.hrtime.bigint();
let walkerChars = 0;
for (let pass = 0; pass < PASSES; pass += 1) {
  for (const p of passages) walkerChars = extractRichBlockText(p.root, false).length;
}
const walkerMs = Number(process.hrtime.bigint() - tWalkerStart) / 1e6;

// 3. Full bridge.capture() also produces identical transcripts without cloneNode or innerHTML reads
const captured = globalThis.__ieltsWorkbenchBridge.capture();
const capturedTranscripts = captured.dom.transcripts;

process.stdout.write(JSON.stringify({
  cloneNodeCalls,
  passageInnerHtmlReads,
  passageHtmlBytes: passages[0].rawHtml.length,
  legacyChars,
  walkerChars,
  legacyMs: Number(legacyMs.toFixed(2)),
  walkerMs: Number(walkerMs.toFixed(2)),
  speedup: Number((legacyMs / Math.max(0.01, walkerMs)).toFixed(2)),
  capturedTranscriptCount: capturedTranscripts.length,
  capturedMatchesLegacy: capturedTranscripts.every((t, i) => t === htmlToNormalizedText(passages[i].rawHtml, false)),
}));
"""
        proc = subprocess.run(
            ["node", "-e", node_script, str(BRIDGE_JS)],
            capture_output=True,
            text=True,
            timeout=20.0,
            check=False,
        )
        assert proc.returncode == 0, f"Node TreeWalker benchmark failed:\nstdout={proc.stdout}\nstderr={proc.stderr}"
        res = json.loads(proc.stdout)
        assert res["cloneNodeCalls"] == 0, f"Expected zero cloneNode calls, got {res}"
        assert res["passageInnerHtmlReads"] == 0, f"Expected zero innerHTML reads on live passages, got {res}"
        assert res["legacyChars"] == res["walkerChars"] and res["walkerChars"] > 10000
        assert res["capturedTranscriptCount"] == 3
        assert res["capturedMatchesLegacy"] is True
        assert res["walkerMs"] < res["legacyMs"], f"Expected TreeWalker to be faster than htmlToNormalizedText: {res}"

    def test_extract_dom_forty_question_page_minimizes_get_computed_style_calls(self) -> None:
        import subprocess
        from conftest import BRIDGE_JS

        node_script = r"""
const fs = require("fs");
const vm = require("vm");
const bridgePath = process.argv[1];
const bridgeSource = fs.readFileSync(bridgePath, "utf8");

class MockNode {
  constructor(nodeType, nodeValue = null) {
    this.nodeType = nodeType;
    this.nodeValue = nodeValue;
    this.parentNode = null;
    this.parentElement = null;
    this.childNodes = [];
    this.isConnected = true;
  }
  appendChild(child) {
    child.parentNode = this;
    child.parentElement = this.nodeType === 1 ? this : null;
    child.isConnected = this.isConnected;
    this.childNodes.push(child);
    return child;
  }
}

class MockElement extends MockNode {
  constructor(tagName, attrs = {}, text = "") {
    super(1, null);
    this.tagName = tagName.toUpperCase();
    this.attrs = {};
    for (const [k, v] of Object.entries(attrs)) this.attrs[k.toLowerCase()] = String(v);
    this.className = this.attrs["class"] || "";
    this.id = this.attrs["id"] || "";
    this.hidden = "hidden" in this.attrs && this.attrs["hidden"] !== "false";
    this.dataset = {};
    for (const [k, v] of Object.entries(this.attrs)) {
      if (k.startsWith("data-")) this.dataset[k.slice(5)] = v;
    }
    this.style = {};
    if (this.attrs["style"] && /display\s*:\s*none/i.test(this.attrs["style"])) this.style.display = "none";
    if (text) this.appendChild(new MockNode(3, text));
  }
  get children() { return this.childNodes.filter((n) => n.nodeType === 1); }
  get childElementCount() { return this.children.length; }
  get textContent() {
    let out = "";
    for (const ch of this.childNodes) out += ch.nodeType === 3 ? (ch.nodeValue || "") : ch.textContent;
    return out;
  }
  getAttribute(name) {
    const k = String(name).toLowerCase();
    return k in this.attrs ? this.attrs[k] : null;
  }
  querySelector(sel) {
    const cls = sel.startsWith(".") ? sel.slice(1) : "";
    for (const ch of this.children) {
      if (cls && ch.className.split(/\s+/).includes(cls)) return ch;
    }
    return null;
  }
  querySelectorAll() { return []; }
}

const body = new MockElement("body");
const h1 = body.appendChild(new MockElement("h1", { class: "paper-title" }, "剑18 Test 1 阅读解析"));
const breadcrumb = body.appendChild(new MockElement("div", { class: "breadcrumb" }, "雅思阅读 > 剑18"));
const scoreSummary = body.appendChild(new MockElement("div", { class: "score-summary" }, "Score: 34/40"));
const passageEl = body.appendChild(new MockElement("div", { class: "lyric-wrap-read" }));
passageEl.appendChild(new MockElement("p", {}, "Passage paragraph one with detailed academic context."));

const questionItems = [];
const childFields = new Set();
for (let q = 1; q <= 40; q += 1) {
  const row = body.appendChild(new MockElement("div", { class: "question-item", "data-qnum": String(q), "data-part": String(Math.ceil(q / 13)) }));
  for (const [cls, txt] of [
    ["q-num", String(q)],
    ["question-text", `Question ${q} stem`],
    ["user-answer", q % 2 === 0 ? "TRUE" : "FALSE"],
    ["correct-answer", "TRUE"],
    ["transcript-excerpt", `Excerpt ${q}`],
  ]) {
    const f = row.appendChild(new MockElement("span", { class: cls }, txt));
    childFields.add(f);
  }
  questionItems.push(row);
}

// Inline-hidden question item should skip getComputedStyle via cheap rule
const hiddenInlineRow = body.appendChild(new MockElement("div", { class: "question-item", "data-qnum": "99", style: "display: none" }));
hiddenInlineRow.appendChild(new MockElement("span", { class: "user-answer" }, "IGNORED"));
questionItems.push(hiddenInlineRow);

// Detached node should skip getComputedStyle
const detachedHeading = new MockElement("h2", {}, "Detached heading");
detachedHeading.isConnected = false;

const styleCallCountByEl = new Map();
let totalStyleCalls = 0;
let childFieldStyleCalls = 0;
let detachedStyleCalls = 0;
let inlineHiddenStyleCalls = 0;

const docObj = {
  title: "剑18 Test 1 阅读解析",
  readyState: "complete",
  visibilityState: "visible",
  hidden: false,
  body,
  documentElement: new MockElement("html"),
  getElementById: () => null,
  getElementsByTagName: () => [],
  querySelector(sel) {
    if (sel === ".paper-title") return h1;
    if (sel === ".score-summary") return scoreSummary;
    if (sel === "main") return null;
    return null;
  },
  querySelectorAll(sel) {
    if (sel === "h1, h2, h3") return [h1, detachedHeading];
    if (sel === ".question-item") return questionItems;
    if (sel.includes("lyric-wrap")) return [passageEl];
    if (sel.includes("breadcrumb")) return [breadcrumb];
    return [];
  },
  addEventListener: () => {},
  removeEventListener: () => {},
};

const sandbox = {
  console,
  URL,
  Element: MockElement,
  document: docObj,
  location: { href: "https://liuxue.koolearn.com/ielts/read/result/?testResultId=7742", origin: "https://liuxue.koolearn.com", hostname: "liuxue.koolearn.com", pathname: "/ielts/read/result/", search: "?testResultId=7742" },
  performance: { now: () => 0, getEntriesByType: () => [] },
  getComputedStyle(el) {
    totalStyleCalls += 1;
    styleCallCountByEl.set(el, (styleCallCountByEl.get(el) || 0) + 1);
    if (childFields.has(el)) childFieldStyleCalls += 1;
    if (el === detachedHeading || el.isConnected === false) detachedStyleCalls += 1;
    if (el === hiddenInlineRow) inlineHiddenStyleCalls += 1;
    return { display: "block", visibility: "visible", opacity: "1" };
  },
  addEventListener: () => {},
  removeEventListener: () => {},
  setTimeout,
  clearTimeout,
  webkit: { messageHandlers: {} },
};
sandbox.window = sandbox;
sandbox.self = sandbox;
sandbox.top = sandbox;
sandbox.globalThis = sandbox;

vm.runInNewContext(bridgeSource, sandbox, { filename: bridgePath });
const payload = sandbox.__ieltsWorkbenchBridge.capture();

let maxCallsPerEl = 0;
for (const c of styleCallCountByEl.values()) if (c > maxCallsPerEl) maxCallsPerEl = c;

process.stdout.write(JSON.stringify({
  questionRowCount: payload.dom.question_rows.length,
  transcriptCount: payload.dom.transcripts.length,
  totalStyleCalls,
  uniqueElementsStyled: styleCallCountByEl.size,
  maxCallsPerEl,
  childFieldStyleCalls,
  detachedStyleCalls,
  inlineHiddenStyleCalls,
}));
"""
        proc = subprocess.run(
            ["node", "-e", node_script, str(BRIDGE_JS)],
            capture_output=True,
            text=True,
            timeout=20.0,
            check=False,
        )
        assert proc.returncode == 0, f"Node getComputedStyle test failed:\nstdout={proc.stdout}\nstderr={proc.stderr}"
        res = json.loads(proc.stdout)
        assert res["questionRowCount"] == 40
        assert res["transcriptCount"] == 1
        assert res["maxCallsPerEl"] <= 1, f"Expected at most 1 getComputedStyle call per unique element, got {res}"
        assert res["childFieldStyleCalls"] == 0, f"Expected 0 getComputedStyle calls on .question-item child fields, got {res}"
        assert res["detachedStyleCalls"] == 0, f"Expected 0 getComputedStyle calls on detached nodes, got {res}"
        assert res["inlineHiddenStyleCalls"] == 0, f"Expected 0 getComputedStyle calls on inline-hidden nodes, got {res}"


