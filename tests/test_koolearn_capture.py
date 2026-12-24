from __future__ import annotations

import base64
import json
import re
import sqlite3
from pathlib import Path
from typing import Any

from conftest import (
    FIXTURES_DIR,
    compile_and_run_swift,
    create_attachment,
    init_db,
    open_conn,
    run_bridge_harness,
    run_cli_json,
)

LISTENING_REPORT_URL = "https://ielts.koolearn.com/practice/report/listening/cambridge-18-test-1"
DIAG_FRAMEWORKS = ("WebKit", "AppKit", "AVFoundation", "SwiftUI")


def _load_text(name: str) -> str:
    return (FIXTURES_DIR / name).read_text(encoding="utf-8")


def _load_json(name: str) -> dict[str, Any]:
    return json.loads(_load_text(name))


def _run_bridge_scenario(
    *,
    page_url: str,
    html: str,
    requests: list[dict[str, Any]],
    page_title: str | None = None,
    next_data: dict[str, Any] | None = None,
    performance_resources: list[dict[str, Any]] | None = None,
    enable_media: bool = False,
) -> dict[str, Any]:
    cfg: dict[str, Any] = {
        "pageUrl": page_url,
        "html": html,
        "requests": requests,
        "enableAutoCaptureHandler": False,
        "enableMediaHandler": enable_media,
        "enableMutationObserver": False,
        "perfNow": 1000,
    }
    if page_title is not None:
        cfg["pageTitle"] = page_title
    if next_data is not None:
        cfg["nextData"] = next_data
    if performance_resources is not None:
        cfg["performanceResources"] = performance_resources
    return run_bridge_harness(cfg, timeout=15.0)


def _cli(subcommand: str, payload: dict[str, Any], *, env: dict[str, str] | None = None) -> dict[str, Any]:
    return run_cli_json(subcommand, payload=payload, extra_env=env, timeout=15.0)


def _parse_capture(payload: dict[str, Any]) -> dict[str, Any]:
    return _cli("parse-capture", payload)


def _q_child(
    serial: str,
    qtype: str,
    stem: str,
    valid_values: list[str],
    *,
    options: list[dict[str, Any]] | None = None,
    analysis: str | None = None,
    item_analysis: list[str] | None = None,
    extra_qinfo: dict[str, Any] | None = None,
    extra_wrapper: dict[str, Any] | None = None,
) -> dict[str, Any]:
    q_body: dict[str, Any] = {"stem": stem, "validation": {"valid_response": {"value": valid_values}}}
    if options is not None:
        q_body["options"] = options
    if analysis is not None:
        q_body["analysis"] = analysis
    if item_analysis is not None:
        q_body["itemAnalysis"] = item_analysis
    qinfo: dict[str, Any] = {"serialNumber": serial, "questionType": qtype, "question": q_body}
    if extra_qinfo:
        qinfo.update(extra_qinfo)
    wrapper: dict[str, Any] = {"questionInfo": qinfo}
    if extra_wrapper:
        wrapper.update(extra_wrapper)
    return wrapper


def _next_data(page: str, query: dict[str, Any], question: dict[str, Any]) -> dict[str, Any]:
    return {"page": page, "query": query, "props": {"pageProps": {"question": question}}}


def _result_req(
    test_id: str | int,
    vos: list[dict[str, Any]],
    *,
    transport: str = "xhr",
    extra_data: dict[str, Any] | None = None,
) -> dict[str, Any]:
    data: dict[str, Any] = {"testResultProcessVos": vos}
    if extra_data:
        data.update(extra_data)
    return {
        "transport": transport,
        "url": f"/chuguoapi/ielts/study/getTestResultInfoByResultId?testResultId={test_id}",
        "body": {"code": 0, "data": data},
    }


def _envelope(
    source_url: str,
    title: str,
    skill: str,
    network_cache: list[dict[str, Any]],
    *,
    fingerprint: str | None = None,
    dom_extra: dict[str, Any] | None = None,
) -> dict[str, Any]:
    dom: dict[str, Any] = {
        "title": title,
        "headings": [title],
        "breadcrumbs": [],
        "score_summary": "",
        "text_excerpt": "",
        "question_rows": [],
        "transcripts": [],
        "observed_audio_urls": [],
    }
    if dom_extra:
        dom.update(dom_extra)
    out: dict[str, Any] = {
        "source_url": source_url,
        "page_title": title,
        "skill_hint": skill,
        "dom": dom,
        "pinned_cache": [],
        "network_cache": network_cache,
    }
    if fingerprint is not None:
        out["source_fingerprint"] = fingerprint
    return out


def _run_diag_probe(tmp_path: Path, name: str, payload: dict[str, Any], body_swift: str) -> None:
    payload_file = tmp_path / f"{name}.json"
    payload_file.write_text(json.dumps(payload, ensure_ascii=False), encoding="utf-8")
    swift_src = f"""
import Foundation
import IELTSData
import IELTSWeb

@main
struct Probe {{
    static func main() throws {{
        let data = try Data(contentsOf: URL(fileURLWithPath: {json.dumps(str(payload_file))}))
        let res = KoolearnCaptureParser.parseWithDiagnostics(payloadData: data)
{body_swift}
        print("OK")
    }}
}}
"""
    stdout = compile_and_run_swift(
        tmp_path,
        name,
        swift_src,
        modules=("IELTSWeb", "IELTSData"),
        frameworks=DIAG_FRAMEWORKS,
        parse_as_library=True,
        run_timeout=20.0,
    )
    assert stdout.strip() == "OK", f"Probe {name} unexpected output: {stdout!r}"


class TestCaptureBridgeNetworkBuffer:
    def test_bridge_loads_and_captures_without_initiating_extra_requests(self) -> None:
        outcome = _run_bridge_scenario(
            page_url=LISTENING_REPORT_URL,
            html=_load_text("koolearn_listening_dom_sample.html"),
            requests=[],
        )
        assert outcome["statsAfterLoad"] == {"fetchCalls": 0, "xhrCalls": 0}
        assert outcome["statsAfterCapture"] == {"fetchCalls": 0, "xhrCalls": 0}

        captured = outcome["captured"]
        assert captured["source_url"] == LISTENING_REPORT_URL
        assert "剑桥雅思18" in captured["page_title"]
        assert captured["skill_hint"] == "listening"
        assert isinstance(captured["dom"], dict)
        assert "Cambridge 18 Test 1" in json.dumps(captured["dom"], ensure_ascii=False)
        assert captured["network_cache"] == []

    def test_bridge_caches_same_origin_relevant_fetch_and_xhr_responses_passively(self) -> None:
        requests = [
            {
                "transport": "fetch",
                "url": "/api/exam/report/detail?id=101",
                "body": {"code": 0, "data": {"paperName": "Cambridge 18 Test 1", "correctCount": 25}},
            },
            {
                "transport": "xhr",
                "url": "https://ielts.koolearn.com/api/paper/analysis?id=101",
                "body": {"code": 0, "data": {"questionList": [{"q_num": 1, "answer": "45"}]}},
            },
        ]
        outcome = _run_bridge_scenario(
            page_url=LISTENING_REPORT_URL,
            html=_load_text("koolearn_listening_dom_sample.html"),
            requests=requests,
        )
        assert outcome["statsAfterLoad"] == {"fetchCalls": 0, "xhrCalls": 0}
        assert outcome["statsBeforeCapture"] == {"fetchCalls": 1, "xhrCalls": 1}
        assert outcome["statsAfterCapture"] == {"fetchCalls": 1, "xhrCalls": 1}
        assert all(obs["status"] == 200 and obs["textLength"] > 10 for obs in outcome["callerObservations"])

        cached_urls = [entry["url"] for entry in outcome["captured"]["network_cache"]]
        assert len(cached_urls) == 2
        assert any("/api/exam/report/detail" in u for u in cached_urls)
        assert any("/api/paper/analysis" in u for u in cached_urls)

    def test_bridge_enforces_fifteen_entry_ring_buffer_limit(self) -> None:
        requests = [
            {
                "transport": "fetch" if i % 2 == 0 else "xhr",
                "url": f"/api/question/item/{i}",
                "body": {"code": 0, "seq": i, "question": f"Prompt {i}"},
            }
            for i in range(1, 21)
        ]
        outcome = _run_bridge_scenario(
            page_url=LISTENING_REPORT_URL,
            html=_load_text("koolearn_listening_dom_sample.html"),
            requests=requests,
        )
        cache = outcome["captured"]["network_cache"]
        assert len(cache) == 15
        assert [entry["body"]["seq"] for entry in cache] == list(range(6, 21))

    def test_bridge_ignores_irrelevant_non_json_and_cross_origin_responses(self) -> None:
        requests = [
            {"transport": "fetch", "url": "/api/marketing/banner", "body": {"promo": "Buy IELTS VIP Course"}},
            {"transport": "xhr", "url": "/api/telemetry/heartbeat", "body": {"ok": True, "ts": 12345}},
            {
                "transport": "fetch",
                "url": "/api/exam/report/html-view",
                "contentType": "text/html",
                "body": "<html><body>Not JSON</body></html>",
            },
            {
                "transport": "fetch",
                "url": "https://tracker.thirdparty.example/api/exam/report",
                "body": {"question": "cross-origin must not be cached"},
            },
            {"transport": "fetch", "url": "/api/practice/report/summary", "body": {"code": 0, "report": {"score": 25}}},
        ]
        outcome = _run_bridge_scenario(
            page_url=LISTENING_REPORT_URL,
            html=_load_text("koolearn_listening_dom_sample.html"),
            requests=requests,
        )
        cache = outcome["captured"]["network_cache"]
        assert len(cache) == 1
        assert "/api/practice/report/summary" in cache[0]["url"]

    def test_bridge_handles_minimal_unknown_page_without_throwing(self) -> None:
        outcome = _run_bridge_scenario(
            page_url="https://ielts.koolearn.com/unrecognized/empty-shell",
            html="<html><head></head><body></body></html>",
            requests=[],
            page_title="",
        )
        captured = outcome["captured"]
        assert {"source_url", "page_title", "skill_hint", "dom", "network_cache"}.issubset(captured.keys())
        assert captured["source_url"] == "https://ielts.koolearn.com/unrecognized/empty-shell"
        assert captured["network_cache"] == []


class TestCapturePayloadParser:
    def test_listening_capture_parses_structured_forty_questions_and_band(self) -> None:
        parsed = _parse_capture(_load_json("koolearn_listening_capture.json"))
        assert parsed["mode"] == "structured"
        assert parsed["skill"] == "listening"
        assert parsed["test_name"] == "Cambridge 18 Test 1"
        assert parsed["raw_score"] == 25
        assert parsed["band_score"] == 6.0
        assert parsed["part_breakdown"] == {"p1": 8, "p2": 6, "p3": 5, "p4": 6}

        items = parsed["items"]
        assert len(items) == 40
        by_num = {item["q_num"]: item for item in items}
        assert set(by_num.keys()) == set(range(1, 41))

        required_keys = {
            "q_num",
            "part",
            "question_type",
            "question_text",
            "user_answer",
            "correct_answer",
            "is_correct",
            "official_explanation",
        }
        assert all(required_keys.issubset(item.keys()) for item in items)
        assert all("transcript_excerpt" not in item for item in items)
        assert by_num[1]["is_correct"] is True
        assert by_num[4]["user_answer"] == ""
        assert by_num[4]["correct_answer"] == "suitcases"
        assert by_num[4]["is_correct"] is False
        assert (by_num[16]["user_answer"], by_num[16]["correct_answer"]) == ("Monday", "Friday")

    def test_reading_capture_parses_structured_academic_reading_and_band(self) -> None:
        parsed = _parse_capture(_load_json("koolearn_reading_capture.json"))
        assert parsed["mode"] == "structured"
        assert parsed["skill"] == "reading"
        assert parsed["test_name"] == "Cambridge 18 Test 1"
        assert parsed["raw_score"] == 32
        assert parsed["band_score"] == 7.0
        assert parsed["part_breakdown"] == {"p1": 12, "p2": 10, "p3": 10}

        items = parsed["items"]
        assert len(items) == 40
        assert {item["part"] for item in items} == {1, 2, 3}
        q9 = {item["q_num"]: item for item in items}[9]
        assert q9["question_type"] == "tfng"
        assert q9["user_answer"] == "FALSE"
        assert q9["correct_answer"] == "NOT GIVEN"
        assert q9["is_correct"] is False

    def test_writing_task2_capture_parses_structured_essay_payload(self) -> None:
        parsed = _parse_capture(_load_json("koolearn_writing_capture.json"))
        assert parsed["mode"] == "structured"
        assert parsed["skill"] == "writing"
        assert parsed["task_type"] == "task2"
        assert parsed["test_name"] == "Cambridge 18 Test 2 Writing Task 2"
        assert "public transport" in parsed["prompt_text"]
        assert "Traffic congestion" in parsed["essay_text"]
        assert parsed["word_count"] == 250
        assert parsed["duration_sec"] == 2280
        assert parsed["image_url"] == ""

    def test_writing_task1_capture_parses_structured_essay_with_chart_image(self) -> None:
        parsed = _parse_capture(_load_json("koolearn_writing_task1_capture.json"))
        assert parsed["mode"] == "structured"
        assert parsed["skill"] == "writing"
        assert parsed["task_type"] == "task1"
        assert parsed["test_name"] == "Cambridge 18 Test 1 Writing Task 1"
        assert "households with internet access" in parsed["prompt_text"]
        assert "The line graph compares" in parsed["essay_text"]
        assert (parsed["word_count"], parsed["duration_sec"]) == (152, 1140)
        assert parsed["image_url"] == "https://cdn.koolearn.com/ielts/charts/c18-t1-task1.png"

    def test_unrecognized_page_falls_back_to_pending_snapshot_without_data_loss(self) -> None:
        payload = _load_json("koolearn_unknown_page_capture.json")
        parsed = _parse_capture(payload)
        assert parsed["mode"] == "snapshot"
        assert parsed["status"] == "pending"
        assert parsed["skill_hint"] == "listening"
        assert parsed["source_url"] == payload["source_url"]
        assert parsed["page_title"] == payload["page_title"]
        serialized = json.dumps(json.loads(parsed["payload_json"]), ensure_ascii=False)
        assert "99.0-beta" in serialized and "新版页面结构已变更" in serialized

    def test_bridge_output_flows_into_structured_capture_parser(self) -> None:
        fixture = _load_json("koolearn_listening_capture.json")
        api_entry = fixture["network_cache"][0]
        outcome = _run_bridge_scenario(
            page_url=fixture["source_url"],
            html=_load_text("koolearn_listening_dom_sample.html"),
            requests=[{"transport": "fetch", "url": api_entry["url"], "body": api_entry["body"]}],
        )
        parsed = _parse_capture(outcome["captured"])
        assert parsed["mode"] == "structured"
        assert parsed["skill"] == "listening"
        assert parsed["test_name"] == "Cambridge 18 Test 1"
        assert parsed["raw_score"] == 25
        assert parsed["band_score"] == 6.0
        assert len(parsed["items"]) == 40

    def test_ssr_next_data_reading_result_with_test_result_process_vos_parses_single_passage(self) -> None:
        tfng_opts = [
            {"label": "TRUE", "value": "A"},
            {"label": "FALSE", "value": "B"},
            {"label": "NOT GIVEN", "value": "C"},
        ]
        tfng_ans = ["B", "B", "C", "A", "A", "B", "A"]
        gap_ans = ["violent", "tool", "meat", "photographer", "game", "frustration"]
        children = [
            _q_child(
                f"ielts--app_c16_yd_t1_p1__{i}",
                "reading_single_choice",
                f"<p>{i} Sample polar bear statement {i}.</p>",
                [val],
                options=tfng_opts,
                analysis=f"定位词：keyword {i}<br>文中对应点：Paragraph {i}",
                item_analysis=[],
            )
            for i, val in enumerate(tfng_ans, start=1)
        ] + [
            _q_child(
                "ielts--app_c16_yd_t1_p1__8",
                "reading_gap_filling",
                "<p>Complete the notes {{response}}.</p>",
                gap_ans,
                options=[],
                analysis="",
                item_analysis=[f"定位词：gap {i}" for i in range(8, 14)],
            )
        ]
        nd = _next_data(
            "/ielts/read/result",
            {"id": "4217", "test": "88991", "source": "order"},
            {
                "id": "4217",
                "type": "result",
                "ieltsName": "剑16  Test 1 Passage 1",
                "category": "read",
                "questionName": "Test 1 Passage 1",
                "serialNumber": "ielts--app_c16_yd_t1_p1",
                "questionType": "reading",
                "questionIndex": [
                    {"displayName": str(i), "serialNumber": f"ielts--app_c16_yd_t1_p1__{i}", "index": i - 1}
                    for i in range(1, 14)
                ],
                "question": {"children": children},
                "lyric": [{"sortNum": 1, "entext": "Why we need to protect polar bears"}],
            },
        )
        vos = [
            {
                "childQuestionCode": f"ielts--app_c16_yd_t1_p1__{i}",
                "userAnswer": ["A" if i == 3 else v],
                "userResults": ["0" if i == 3 else "1"],
            }
            for i, v in enumerate(tfng_ans, start=1)
        ] + [{"childQuestionCode": "ielts--app_c16_yd_t1_p1__8", "userAnswer": gap_ans, "userResults": ["1"] * 6}]

        url = "https://liuxue.koolearn.com/ielts/read/result/?id=4217&test=88991&source=order"
        outcome = _run_bridge_scenario(
            page_url=url,
            html="<html><head><title>出国留学英语考试培训_托福网课_雅思辅导_GRE_GMAT_SAT_ACT_新东方在线出国留学</title></head><body></body></html>",
            next_data=nd,
            requests=[_result_req(88991, vos, extra_data={"correctCount": 12, "subQuestionCount": 13, "useTime": 840})],
        )
        parsed = _parse_capture(outcome["captured"])
        assert parsed["mode"] == "structured"
        assert parsed["skill"] == "reading"
        assert parsed["test_name"] == "剑16 Test 1 Passage 1"
        assert parsed["raw_score"] == 12
        assert parsed["band_score"] is None
        assert parsed["total_questions"] == 13
        assert parsed["part_breakdown"] == {"p1": 12}
        assert len(parsed["items"]) == 13
        assert parsed["source_url"] == url

        by_num = {item["q_num"]: item for item in parsed["items"]}
        assert by_num[1]["question_type"] == "tfng"
        assert by_num[1]["correct_answer"] == "FALSE"
        assert by_num[1]["user_answer"] == "FALSE"
        assert by_num[1]["is_correct"] is True
        assert by_num[3]["user_answer"] == "TRUE"
        assert by_num[3]["correct_answer"] == "NOT GIVEN"
        assert by_num[3]["is_correct"] is False
        assert "定位词：keyword 3" in by_num[3]["official_explanation"] and "transcript_excerpt" not in by_num[3]
        assert by_num[8]["correct_answer"] == "violent"
        assert "定位词：gap 8" in by_num[8]["official_explanation"] and "transcript_excerpt" not in by_num[8]

    def test_single_passage_two_reading_result_infers_part_two(self) -> None:
        nd = _next_data(
            "/ielts/read/result",
            {"id": "4218", "test": "88992"},
            {
                "id": "4218",
                "type": "result",
                "ieltsName": "剑16  Test 1 Passage 2",
                "category": "read",
                "questionName": "Test 1 Passage 2",
                "serialNumber": "ielts--app_c16_yd_t1_p2",
                "questionType": "reading",
                "questionIndex": [{"displayName": str(i)} for i in range(1, 14)],
                "question": {
                    "children": [
                        _q_child(
                            "ielts--app_c16_yd_t1_p2__1",
                            "reading_gap_filling",
                            "<p>Gap fill</p>",
                            [f"w{i}" for i in range(1, 14)],
                        )
                    ]
                },
            },
        )
        vos = [
            {
                "childQuestionCode": "ielts--app_c16_yd_t1_p2__1",
                "userAnswer": [f"w{i}" if i <= 10 else "wrong" for i in range(1, 14)],
                "userResults": ["1" if i <= 10 else "0" for i in range(1, 14)],
            }
        ]
        outcome = _run_bridge_scenario(
            page_url="https://liuxue.koolearn.com/ielts/read/result/?id=4218&test=88992",
            html="<html><head><title>出国留学英语考试培训_托福网课_雅思辅导_GRE_GMAT_SAT_ACT</title></head><body></body></html>",
            next_data=nd,
            requests=[_result_req(88992, vos, extra_data={"correctCount": 10, "subQuestionCount": 13})],
        )
        parsed = _parse_capture(outcome["captured"])
        assert parsed["mode"] == "structured"
        assert parsed["test_name"] == "剑16 Test 1 Passage 2"
        assert parsed["raw_score"] == 10
        assert parsed["band_score"] is None
        assert parsed["total_questions"] == 13
        assert parsed["part_breakdown"] == {"p2": 10}
        assert all(item["part"] == 2 for item in parsed["items"])


class TestV5MaterialsGroupsListeningAndMerge:
    def _build_reading_p2_payload(self) -> dict[str, Any]:
        passage_html = (
            "<h2>The Step Pyramid of Djoser</h2>"
            "<p><strong>A</strong> The pyramids are the most famous monuments of ancient Egypt and still hold enormous interest.</p>"
            "<p><strong>B</strong> Before Djoser's reign, tombs were rectangular monuments made of dried clay brick.</p>"
            "<p><strong>C</strong> Djoser was the first king of the Third Dynasty of Egypt and the first to build in stone.</p>"
            "<p><strong>D</strong> The complex in which it was built was the size of a city in ancient Egypt.</p>"
            "<p><strong>E</strong> The burial chamber of the tomb, where the king's body was laid to rest, was dug beneath the base.</p>"
            "<p><strong>F</strong> Unfortunately, all of the precautions and intricate design could not prevent ancient robbers.</p>"
            "<p><strong>G</strong> Egyptologist Miroslav Verner writes that few monuments hold a place in human history as significant.</p>"
        )
        headings = [
            "i The areas and artefacts within the pyramid itself",
            "ii A difficult task for those involved",
            "iii A king who saved his people",
            "iv A single certainty among other less definite facts",
            "v An overview of the external buildings and areas",
            "vi A pyramid design that others copied",
            "vii An idea for changing the design of burial structures",
            "viii An incredible experience despite the few remains",
            "ix The answers to some unexpected questions",
        ]
        heading_stem = (
            "<p>Questions 14-20 Reading Passage 2 has seven paragraphs, A-G. "
            "Choose the correct heading for each paragraph from the list of headings below.</p><p>List of Headings</p>"
            + "".join(f"<p>{h}</p>" for h in headings)
            + "".join(f"<p>{14 + i} Paragraph {ch} {{{{response}}}}</p>" for i, ch in enumerate("ABCDEFG"))
        )
        notes_stem = (
            "<p>Questions 21-24 Complete the notes below. Choose ONE WORD ONLY from the passage for each answer.</p>"
            "<p>The Step Pyramid of Djoser</p>"
            "<p>The complex includes a palace and courtyards. 21 {{response}} were used to construct the walls.</p>"
            "<p>A trench surrounded the wall to keep out 22 {{response}}.</p>"
            "<p>Inside the pyramid there were 23 {{response}} carved from stone.</p>"
            "<p>Djoser's 24 {{response}} was never found by archaeologists.</p>"
        )
        multi_opts = [
            {"value": k, "label": f"<p>{k} {txt}</p>"}
            for k, txt in [
                ("A", "Initially he had to be persuaded to build in stone rather than clay."),
                ("B", "There is disagreement concerning the length of his reign."),
                ("C", "He failed to appreciate Imhotep's part in the design of the Step Pyramid."),
                ("D", "A few of his possessions were still in his tomb when archaeologists found it."),
                ("E", "He criticised the design and construction of other pyramids in Egypt."),
            ]
        ]
        shared_analysis = (
            "定位词：King Djoser<br>文中对应点：C段和F段<br>"
            "解题思路：选项A未提及被说服；选项B对应C段关于统治年限存在争议；选项D对应F段仍有少量陪葬品留存，故正确答案为B和D。"
        )
        children = [
            _q_child(
                "c16_p2_g1",
                "reading_gap_filling",
                heading_stem,
                ["iv", "vii", "ii", "v", "i", "viii", "vi"],
                options=[],
                analysis="",
                item_analysis=[
                    f"定位词：Paragraph {c}<br>文中对应点：{c}段<br>解题思路：概括{c}段核心主旨。" for c in "ABCDEFG"
                ],
            ),
            _q_child(
                "c16_p2_g2",
                "reading_gap_filling",
                notes_stem,
                ["stone", "robbers", "vessels", "body"],
                options=[],
                analysis="",
                item_analysis=[
                    "定位词：walls<br>文中对应点：D段第二句<br>解题思路：填原词stone。",
                    "定位词：trench<br>文中对应点：D段末尾<br>解题思路：填原词robbers。",
                    "定位词：carved<br>文中对应点：E段<br>解题思路：填原词vessels。",
                    "定位词：never found<br>文中对应点：F段<br>解题思路：填原词body。",
                ],
            ),
            _q_child(
                "c16_p2_g3",
                "reading_multi_choice",
                "<p>Questions 25-26 Choose TWO letters, A-E. Which TWO of the following points does the writer make about King Djoser?</p>",
                ["B", "D"],
                options=multi_opts,
                analysis=shared_analysis,
                item_analysis=[],
            ),
        ]
        nd = _next_data(
            "/ielts/read/result",
            {"id": "4218", "test": "90002002", "source": "order"},
            {
                "id": "4218",
                "type": "result",
                "ieltsName": "剑16 Test 1 Passage 2",
                "category": "read",
                "questionName": "Test 1 Passage 2",
                "serialNumber": "ielts--app_c16_yd_t1_p2",
                "questionType": "reading",
                "questionIndex": [{"displayName": str(q), "index": i} for i, q in enumerate(range(14, 27))],
                "question": {"stem": passage_html, "children": children},
            },
        )
        vos = [
            {
                "childQuestionCode": "c16_p2_g1",
                "userAnswer": ["vii", "ii", "iii", "v", "i", "viii", "vi"],
                "userResults": ["0", "0", "0", "1", "1", "1", "1"],
            },
            {
                "childQuestionCode": "c16_p2_g2",
                "userAnswer": ["stone", "intruders", "vessels", "body"],
                "userResults": ["1", "0", "1", "1"],
            },
            {"childQuestionCode": "c16_p2_g3", "userAnswer": ["A", "D"], "userResults": ["0", "1"]},
        ]
        outcome = _run_bridge_scenario(
            page_url="https://liuxue.koolearn.com/ielts/read/result/?id=4218&test=90002002&source=order",
            html="<html><head><title>剑16 Test 1 Passage 2</title></head><body></body></html>",
            next_data=nd,
            requests=[
                _result_req(90002002, vos, extra_data={"correctCount": 8, "subQuestionCount": 13, "useTime": 1140})
            ],
        )
        assert outcome["statsAfterCapture"] == {"fetchCalls": 0, "xhrCalls": 1}
        return outcome["captured"]

    def test_reading_lettered_paragraphs_heading_pool_multi_mcq_and_dedup(self) -> None:
        captured = self._build_reading_p2_payload()
        raw_stem = captured["dom"]["next_data_question"]["question"]["stem"]
        assert "<p><strong>A</strong>" in raw_stem and "<p><strong>G</strong>" in raw_stem

        parsed = _parse_capture(captured)
        assert (parsed["mode"], parsed["skill"]) == ("structured", "reading")
        assert (
            parsed["source_url"] == "https://liuxue.koolearn.com/ielts/read/result/?id=4218&test=90002002&source=order"
        )

        assert len(parsed["materials"]) == 1
        mat = parsed["materials"][0]
        assert (mat["part"], mat["title"]) == (2, "The Step Pyramid of Djoser")
        assert [b["id"] for b in mat["content_blocks"]] == list("ABCDEFG")
        assert mat["content_blocks"][0]["label"] == "A"
        assert mat["content_blocks"][0]["text"].startswith("The pyramids are the most famous monuments")

        groups = mat["question_groups"]
        assert len(groups) == 3
        hg, ng, mg = groups
        assert hg["group_index"] == 0
        assert hg["q_start"] == 14
        assert hg["q_end"] == 20
        assert hg["question_type"] == "heading"
        assert "allow_reuse" not in hg
        assert [o["key"] for o in hg["options"]] == ["i", "ii", "iii", "iv", "v", "vi", "vii", "viii", "ix"]
        assert (ng["group_index"], ng["question_type"]) == (1, "gap_fill")
        assert mg["group_index"] == 2
        assert mg["q_start"] == 25
        assert mg["q_end"] == 26
        assert mg["question_type"] == "multi_mcq"
        assert [o["key"] for o in mg["options"]] == list("ABCDE")

        by_num = {item["q_num"]: item for item in parsed["items"]}
        assert by_num[14]["question_type"] == "heading"
        assert by_num[14]["group_index"] == 0
        assert "transcript_excerpt" not in by_num[14]
        assert "定位词：Paragraph A" in by_num[14]["official_explanation"]

        for q in (25, 26):
            assert by_num[q]["question_type"] == "multi_mcq"
            assert [o["key"] for o in by_num[q]["options"]] == list("ABCDE")
            assert "transcript_excerpt" not in by_num[q]
        assert "定位词：King Djoser" in by_num[25]["official_explanation"]
        assert by_num[26]["official_explanation"] == ""

    def test_reading_unlettered_paragraphs_word_bank_matching_allow_reuse_and_mcq_options(self) -> None:
        passage_html = (
            "<h2>The future of work</h2>"
            "<p>A recent study reveals how artificial intelligence is reshaping skilled professions across Europe.</p>"
            "<p>Stella Pachidi from Cambridge Judge Business School argues that algorithmic management changes authority.</p>"
            "<p>Hamish Low and Ewan McGaughey emphasize social safety nets and labour law adaptation.</p>"
        )
        mcq_opts = [
            {"value": k, "label": f"{k} {txt}"}
            for k, txt in [
                ("A", "Technology replaces every manual role immediately."),
                ("B", "Workers adapt their expertise alongside algorithms."),
                ("C", "Managers refuse to adopt software tools."),
                ("D", "Universities have ended vocational training."),
            ]
        ]
        word_bank_stem = (
            "<p>Questions 31-34 Complete the summary using the list of words, A-G, below.</p>"
            "<p>The 'algorithmication' of jobs</p>"
            "<p>Stella Pachidi observed a telecommunications company facing 31 {{response}} to increase sales. "
            "Managers relied on 32 {{response}} rather than human intuition, creating 33 {{response}} among staff "
            "who feared losing 34 {{response}}.</p>"
            "<p>A pressure B information C confidence D autonomy E intuition F anxiety G revenue</p>"
        )
        matching_stem = (
            "<p>Questions 35-40 Look at the following statements and the list of people below. "
            "Match each statement with the correct person, A, B or C. NB You may use any letter more than once.</p>"
            "<p>List of people</p><p>A Stella Pachidi</p><p>B Hamish Low</p><p>C Ewan McGaughey</p>"
            "<p>35 Greater levels of automation will not result in lower employment. {{response}}</p>"
            "<p>36 There are several reasons why AI is appealing to businesses. {{response}}</p>"
            "<p>37 AI's potential to transform people's lives has parallels with major cultural shifts. {{response}}</p>"
            "<p>38 It is important to be aware of the range of problems that AI causes. {{response}}</p>"
            "<p>39 People are going to follow a less conventional career path than in the past. {{response}}</p>"
            "<p>40 Authorities should take measures to ensure no adequately paid work disappears. {{response}}</p>"
        )
        children = [
            _q_child(
                "p3_q27",
                "reading_single_choice",
                "<p>Questions 27-30 Choose the correct letter, A, B, C or D. 27 What is the writer's main point in "
                "the first paragraph?</p>",
                ["B"],
                options=mcq_opts,
                analysis="定位词：first paragraph<br>文中对应点：第一段<br>解题思路：选B。",
            ),
            _q_child(
                "p3_g2",
                "reading_gap_filling",
                word_bank_stem,
                ["A;a;", "B;b;", "F;f;", "D;d;"],
                options=[],
                item_analysis=[f"定位词：wb {i}" for i in range(31, 35)],
            ),
            _q_child(
                "p3_g3",
                "reading_gap_filling",
                matching_stem,
                ["B;b;", "A;a;", "C;c;", "A;a;", "B;b;", "C;c;"],
                options=[],
                item_analysis=[f"定位词：match {i}" for i in range(35, 41)],
            ),
        ]
        nd = _next_data(
            "/ielts/read/result",
            {"id": "4219", "test": "90002003"},
            {
                "id": "4219",
                "type": "result",
                "ieltsName": "剑16 Test 1 Passage 3",
                "category": "read",
                "questionName": "Test 1 Passage 3",
                "serialNumber": "ielts--app_c16_yd_t1_p3",
                "questionType": "reading",
                "questionIndex": [{"displayName": str(q)} for q in [27, *range(31, 41)]],
                "question": {"stem": passage_html, "children": children},
            },
        )
        vos = [
            {"childQuestionCode": "p3_q27", "userAnswer": ["B"], "userResults": ["1"]},
            {"childQuestionCode": "p3_g2", "userAnswer": ["A", "B", "C", "D"], "userResults": ["1", "1", "0", "1"]},
            {
                "childQuestionCode": "p3_g3",
                "userAnswer": ["B", "A", "C", "B", "B", "C"],
                "userResults": ["1", "1", "1", "0", "1", "1"],
            },
        ]
        outcome = _run_bridge_scenario(
            page_url="https://liuxue.koolearn.com/ielts/read/result/?id=4219&test=90002003",
            html="<html><head><title>剑16 Test 1 Passage 3</title></head><body></body></html>",
            next_data=nd,
            requests=[_result_req(90002003, vos)],
        )
        parsed = _parse_capture(outcome["captured"])
        assert parsed["mode"] == "structured"
        mat = parsed["materials"][0]
        assert (mat["part"], mat["title"]) == (3, "The future of work")
        assert [b["id"] for b in mat["content_blocks"]] == ["p1", "p2", "p3"]
        assert [b["label"] for b in mat["content_blocks"]] == ["1", "2", "3"]
        assert mat["content_blocks"][0]["text"].startswith("A recent study reveals")

        groups_by_type = {g["question_type"]: g for g in mat["question_groups"]}
        assert set(groups_by_type.keys()) == {"mcq", "summary_word_bank", "matching"}
        wb = groups_by_type["summary_word_bank"]
        assert [o["key"] for o in wb["options"]] == list("ABCDEFG")
        assert "algorithmication" in wb["shared_stem"]
        matching = groups_by_type["matching"]
        assert matching["allow_reuse"] is True
        assert [o["key"] for o in matching["options"]] == ["A", "B", "C"]
        assert matching["options"][0]["text"] == "Stella Pachidi"

        by_num = {item["q_num"]: item for item in parsed["items"]}
        assert by_num[27]["question_type"] == "mcq"
        assert [o["key"] for o in by_num[27]["options"]] == ["A", "B", "C", "D"]
        assert by_num[27]["options"][1]["text"] == "Workers adapt their expertise alongside algorithms."
        assert (by_num[31]["question_type"], by_num[35]["question_type"]) == ("summary_word_bank", "matching")

    def test_listening_timed_lyric_ms_conversion_large_cap_and_observed_audio_urls(self) -> None:
        lyric = [
            {
                "sortNum": idx,
                "entext": f"Listening line {idx} discussing booking details.",
                "beginTime": (idx - 1) * 2500,
                "finishTime": idx * 2500,
                "speaker": "Man" if idx % 2 == 1 else "Woman",
            }
            for idx in range(1, 121)
        ]
        lyric[0], lyric[1] = lyric[1], lyric[0]

        nd = _next_data(
            "/ielts/listen/result",
            {"id": "9001", "test": "77001"},
            {
                "id": "9001",
                "type": "result",
                "ieltsName": "剑17 Test 1 Part 1",
                "category": "listen",
                "questionName": "Test 1 Part 1",
                "serialNumber": "ielts--app_c17_tl_t1_p1",
                "questionType": "listening",
                "questionIndex": [{"displayName": str(i)} for i in range(1, 11)],
                "question": {
                    "children": [
                        _q_child(
                            "c17_tl_p1_g1",
                            "listening_gap_filling",
                            "<p>Questions 1-10 Complete the notes below.</p>",
                            [f"ans{i}" for i in range(1, 11)],
                            item_analysis=[f"定位词：l{i}" for i in range(1, 11)],
                        )
                    ]
                },
                "lyric": lyric,
            },
        )
        html = (
            "<html><head><title>剑17 Test 1 Part 1</title></head><body>"
            '<div data-audio-url="https://chuguo-cos.koocdn.com/ielts/c17_t1_p1_dom.mp3"></div></body></html>'
        )
        perf_resources = [
            {
                "name": "https://daxue-cos.koocdn.com/ielts/c17_t1_p1_perf.mp3?sign=abc",
                "initiatorType": "audio",
                "startTime": 120.5,
            },
            {"name": "https://daxueui-oss.koocdn.com/app.js", "initiatorType": "script", "startTime": 50.0},
        ]
        outcome = _run_bridge_scenario(
            page_url="https://liuxue.koolearn.com/ielts/listen/result/?id=9001&test=77001",
            html=html,
            next_data=nd,
            performance_resources=perf_resources,
            requests=[
                _result_req(
                    77001,
                    [
                        {
                            "childQuestionCode": "c17_tl_p1_g1",
                            "userAnswer": [f"ans{i}" for i in range(1, 11)],
                            "userResults": ["1"] * 10,
                        }
                    ],
                )
            ],
        )
        assert outcome["statsAfterCapture"] == {"fetchCalls": 0, "xhrCalls": 1}
        observed = outcome["captured"]["dom"]["observed_audio_urls"]
        assert "https://chuguo-cos.koocdn.com/ielts/c17_t1_p1_dom.mp3" in observed
        assert "https://daxue-cos.koocdn.com/ielts/c17_t1_p1_perf.mp3?sign=abc" in observed
        assert all("app.js" not in u for u in observed)

        parsed = _parse_capture(outcome["captured"])
        assert (parsed["mode"], parsed["skill"]) == ("structured", "listening")
        assert parsed["source_url"] == "https://liuxue.koolearn.com/ielts/listen/result/?id=9001&test=77001"
        assert all(item["question_type"] == "gap_fill" for item in parsed["items"])
        assert len(parsed["materials"]) == 1
        mat = parsed["materials"][0]
        assert mat["part"] == 1
        assert mat["audio_url"] == "https://chuguo-cos.koocdn.com/ielts/c17_t1_p1_dom.mp3"
        assert "audio_duration_sec" not in mat
        blocks = mat["content_blocks"]
        assert len(blocks) == 120
        assert blocks[0]["id"] == "s1"
        assert blocks[0]["speaker"] == "Man"
        assert blocks[0]["start_sec"] == 0.0
        assert blocks[0]["end_sec"] == 2.5
        assert blocks[1]["id"] == "s2"
        assert blocks[1]["speaker"] == "Woman"
        assert blocks[1]["start_sec"] == 2.5
        assert blocks[1]["end_sec"] == 5.0
        assert (blocks[119]["id"], blocks[119]["end_sec"]) == ("s120", 300.0)

    def test_listening_four_part_full_set_extracts_nested_audio_urls_and_materials(self) -> None:
        parts, vos = [], []
        audio_variants = [
            {"audioUrl": "https://chuguo-cos.koocdn.com/ielts/full_p1.mp3"},
            {"audioInfo": {"url": "https://daxue-cos.koocdn.com/ielts/full_p2.m4a", "duration": 240000}},
            {"material": {"audioUrl": "https://guonei-cos.koocdn.com/ielts/full_p3.mp3"}},
            {},
        ]
        for p in range(1, 5):
            q_start = (p - 1) * 10 + 1
            part_obj: dict[str, Any] = {
                "part": p,
                "title": f"Part {p}",
                "lyric": [
                    {
                        "sortNum": 1,
                        "entext": f"Part {p} opening transcript line.",
                        "startTime": 0,
                        "endTime": 6000,
                        "role": "Narrator",
                    }
                ],
                "question": {
                    "children": [
                        _q_child(
                            f"full_p{p}_g1",
                            "listening_gap_filling" if p == 1 else "listening_table",
                            f"<p>Questions {q_start}-{q_start + 9} Fill in the blanks.</p>",
                            [f"p{p}a{k}" for k in range(1, 11)],
                        )
                    ]
                },
                **audio_variants[p - 1],
            }
            if p == 4:
                part_obj["question"]["stem"] = (
                    '<audio src="https://bucket.cos.ap-beijing.myqcloud.com/ielts/full_p4.mp3"></audio>'
                )
            parts.append(part_obj)
            vos.append(
                {
                    "childQuestionCode": f"full_p{p}_g1",
                    "userAnswer": [f"p{p}a{k}" for k in range(1, 11)],
                    "userResults": ["1"] * 10,
                }
            )

        payload = {
            "source_url": "https://liuxue.koolearn.com/ielts/paper/analysis/listen/?testResultId=55001",
            "page_title": "剑18 Test 2 Listening",
            "skill_hint": "listening",
            "dom": {"title": "剑18 Test 2 Listening", "observed_audio_urls": []},
            "network_cache": [
                {
                    "url": "https://liuxue.koolearn.com/chuguoapi/ielts/paper/mockTest/question/getQuestionInfosByPaperId?paperId=1802",
                    "method": "GET",
                    "status": 200,
                    "body": {"code": 0, "data": parts},
                },
                {
                    "url": "https://liuxue.koolearn.com/chuguoapi/ielts/paper/mockTest/test/getTestResultInfoByResultId?testResultId=55001",
                    "method": "GET",
                    "status": 200,
                    "body": {"code": 0, "data": {"testResultProcessVos": vos}},
                },
            ],
        }
        parsed = _parse_capture(payload)
        assert parsed["mode"] == "structured"
        assert parsed["skill"] == "listening"
        assert parsed["total_questions"] == 40
        assert parsed["band_score"] == 9.0
        mats = parsed["materials"]
        assert [m["part"] for m in mats] == [1, 2, 3, 4]
        assert [m["audio_url"] for m in mats] == [
            "https://chuguo-cos.koocdn.com/ielts/full_p1.mp3",
            "https://daxue-cos.koocdn.com/ielts/full_p2.m4a",
            "https://guonei-cos.koocdn.com/ielts/full_p3.mp3",
            "https://bucket.cos.ap-beijing.myqcloud.com/ielts/full_p4.mp3",
        ]
        assert "audio_duration_sec" not in mats[1]
        assert all(item["question_type"] == "gap_fill" for item in parsed["items"])

    def test_writing_capture_persists_source_url(self) -> None:
        payload = _load_json("koolearn_writing_task1_capture.json")
        parsed = _parse_capture(payload)
        assert parsed["mode"] == "structured"
        assert parsed["skill"] == "writing"
        assert parsed["source_url"] == payload["source_url"]

    def test_resolve_reading_result_url_rules(self) -> None:
        cases = [
            (
                {
                    "source_url": "https://liuxue.koolearn.com/ielts/read/result/?id=9999&test=1111",
                    "capture_fingerprint": "koolearn:reading:result:90002002",
                    "related_clip_source_url": "https://liuxue.koolearn.com/ielts/read/answer/?id=4218&label=1097",
                },
                "https://liuxue.koolearn.com/ielts/read/result/?id=9999&test=1111",
            ),
            (
                {
                    "source_url": "",
                    "capture_fingerprint": "koolearn:reading:result:90002002",
                    "related_clip_source_url": "https://liuxue.koolearn.com/ielts/read/answer/?id=4218&label=1097&source=order",
                },
                "https://liuxue.koolearn.com/ielts/read/result/?id=4218&test=90002002&source=order",
            ),
            (
                {
                    "source_url": "",
                    "capture_fingerprint": "koolearn:listening:result:90002002",
                    "related_clip_source_url": "https://liuxue.koolearn.com/ielts/listen/answer/?id=4218",
                },
                None,
            ),
            (
                {
                    "source_url": "",
                    "capture_fingerprint": "koolearn:reading:result:90002002",
                    "related_clip_source_url": None,
                },
                None,
            ),
        ]
        for body, expected in cases:
            assert _cli("resolve-objective-result-url", {"skill": "reading", **body})["url"] == expected

    def test_media_downloader_host_allowlist_and_magic_byte_validation(self) -> None:
        for url, expected in [
            ("https://chuguo-cos.koocdn.com/ielts/p1.mp3", True),
            ("https://uploadimg.koolearn.com/chart.png", True),
            ("https://ielts-12500.cos.ap-beijing.myqcloud.com/a.m4a", True),
            ("http://chuguo-cos.koocdn.com/ielts/p1.mp3", False),
            ("https://evil-koocdn.com/ielts/p1.mp3", False),
            ("https://example.com/p1.mp3", False),
        ]:
            assert _cli("media-url-allowed", {"url": url})["allowed"] is expected, (
                f"Unexpected allowlist result for {url}"
            )

        html_403 = b"<!DOCTYPE html><html><body>403 Forbidden</body></html>"
        for kind, raw_bytes, expected_valid, expected_ext in [
            ("audio", b"ID3\x03\x00\x00\x00\x00\x00\x00\x00\x00", True, "mp3"),
            ("audio", b"\x00\x00\x00\x18ftypM4A \x00\x00\x00\x00", True, "m4a"),
            ("audio", b"RIFF\x24\x00\x00\x00WAVEfmt ", True, "wav"),
            ("audio", html_403, False, None),
            ("image", b"\x89PNG\r\n\x1a\n\x00\x00\x00\rIHDR", True, "png"),
            ("image", b"\xff\xd8\xff\xe0\x00\x10JFIF", True, "jpg"),
            ("image", b"RIFF\x20\x00\x00\x00WEBPVP8 ", True, "webp"),
            ("image", html_403, False, None),
        ]:
            res = _cli("validate-media-bytes", {"kind": kind, "base64": base64.b64encode(raw_bytes).decode("ascii")})
            assert (res["valid"], res["extension"]) == (expected_valid, expected_ext)

    def test_lossless_merge_backfills_materials_and_options_while_preserving_answers_guessed_and_agy(
        self, tmp_path: Path
    ) -> None:
        db_path = tmp_path / "merge_backfill.db"
        env = {"IELTS_DB_PATH": str(db_path)}
        init_db(db_path)

        with open_conn(db_path) as conn:
            log_id = conn.execute(
                """INSERT INTO practice_logs (
                    practiced_date, skill, test_name,
                    raw_score, band_score, capture_fingerprint, source_url
                ) VALUES ('2026-12-01', 'reading', '剑16 Test 1 Passage 2',
                          8, NULL, 'koolearn:reading:result:90002002', '')"""
            ).lastrowid
            anchor_json = json.dumps(
                {
                    "version": 1,
                    "block_id": "A",
                    "block_label": "Paragraph A",
                    "evidence_quote": "The pyramids are the most famous monuments of ancient Egypt",
                    "paraphrase_pairs": [],
                },
                ensure_ascii=False,
            )
            conn.executemany(
                """INSERT INTO question_items (
                    log_id, q_num, part, question_type, question_text, user_answer, correct_answer,
                    is_correct, is_guessed, auto_error_type, agy_error_type,
                    agy_diagnosis, options_json, official_explanation, evidence_anchor_json
                ) VALUES (?, ?, 2, ?, '', ?, ?, ?, ?, 'needs_review', ?, ?, '[]', '', ?)""",
                [
                    (
                        log_id,
                        14,
                        "gap_fill",
                        "LEGACY_USER_Q14",
                        "iv",
                        0,
                        0,
                        "paraphrase_miss",
                        "原有AGY诊断Q14",
                        anchor_json,
                    ),
                    (log_id, 17, "gap_fill", "v", "v", 1, 1, "guessed_lucky", "原有蒙对诊断Q17", "{}"),
                    (log_id, 25, "mcq", "LEGACY_USER_Q25", "B", 0, 0, "detail_trap", "原有AGY诊断Q25", "{}"),
                    (log_id, 26, "mcq", "D", "D", 1, 1, "guessed_lucky", "", "{}"),
                ],
            )
            conn.commit()

        save_res = _cli("save-capture", self._build_reading_p2_payload(), env=env)
        assert (save_res["mode"], save_res["id"]) == ("objective", log_id)

        with open_conn(db_path, row_factory=sqlite3.Row) as conn:
            logs = conn.execute("SELECT * FROM practice_logs").fetchall()
            assert len(logs) == 1 and logs[0]["id"] == log_id
            assert (
                logs[0]["source_url"]
                == "https://liuxue.koolearn.com/ielts/read/result/?id=4218&test=90002002&source=order"
            )

            mats = conn.execute("SELECT * FROM practice_materials WHERE log_id = ?", (log_id,)).fetchall()
            assert len(mats) == 1 and mats[0]["part"] == 2
            assert [b["id"] for b in json.loads(mats[0]["content_blocks_json"])] == list("ABCDEFG")
            groups = json.loads(mats[0]["question_groups_json"])
            assert groups[0]["question_type"] == "heading" and len(groups[0]["options"]) == 9

            items = {
                r["q_num"]: dict(r)
                for r in conn.execute("SELECT * FROM question_items WHERE log_id = ?", (log_id,)).fetchall()
            }
            assert items[14]["user_answer"] == "LEGACY_USER_Q14"
            assert items[14]["agy_error_type"] == "paraphrase_miss"
            assert items[14]["agy_diagnosis"] == "原有AGY诊断Q14"
            assert json.loads(items[14]["evidence_anchor_json"])["block_id"] == "A"
            assert (items[14]["question_type"], items[14]["group_index"]) == ("heading", 0)
            assert "定位词：Paragraph A" in items[14]["official_explanation"]

            assert items[17]["is_guessed"] == 1
            assert items[17]["agy_diagnosis"] == "原有蒙对诊断Q17"
            assert items[17]["question_type"] == "heading"

            assert items[25]["user_answer"] == "LEGACY_USER_Q25"
            assert items[25]["agy_error_type"] == "detail_trap"
            assert items[25]["agy_diagnosis"] == "原有AGY诊断Q25"
            assert items[25]["question_type"] == "multi_mcq"
            assert [o["key"] for o in json.loads(items[25]["options_json"])] == list("ABCDE")
            assert "定位词：King Djoser" in items[25]["official_explanation"]

            assert items[26]["is_guessed"] == 1
            assert items[26]["question_type"] == "multi_mcq"
            assert items[26]["official_explanation"] == ""
            assert [o["key"] for o in json.loads(items[26]["options_json"])] == list("ABCDE")

    def test_resolve_objective_result_url_reading_listening_and_sibling_stride(self) -> None:
        def sib(test: str, path: str, cid: int, extra: str = "&source=order") -> dict[str, str]:
            return {
                "source_test": test,
                "source_url": f"https://liuxue.koolearn.com/ielts/{path}/answer/?id={cid}{extra}",
            }

        c16_l_sibs = [sib(f"剑16 Test 1 Part {p}", "listen", 4199 + p, "&label=1092&source=order") for p in (2, 3, 4)]
        cases = [
            (
                {
                    "skill": "listening",
                    "test_name": "剑16 Test 1 Part 1",
                    "source_url": "https://liuxue.koolearn.com/ielts/listen/result/?id=9999&test=1234",
                    "capture_fingerprint": "koolearn:listening:result:90002004",
                    "related_clip_source_url": None,
                    "sibling_clip_entries": [],
                },
                "https://liuxue.koolearn.com/ielts/listen/result/?id=9999&test=1234",
            ),
            (
                {
                    "skill": "reading",
                    "test_name": "剑16 Test 1 Passage 2",
                    "source_url": "",
                    "capture_fingerprint": "koolearn:reading:result:90002002",
                    "related_clip_source_url": "https://liuxue.koolearn.com/ielts/read/answer/?id=4218&label=1097&source=order",
                },
                "https://liuxue.koolearn.com/ielts/read/result/?id=4218&test=90002002&source=order",
            ),
            (
                {
                    "skill": "listening",
                    "test_name": "剑16 Test 1 Part 2",
                    "source_url": "",
                    "capture_fingerprint": "koolearn:listening:result:90002005",
                    "related_clip_source_url": "https://liuxue.koolearn.com/ielts/listen/answer/?id=4201&label=1092&source=order",
                },
                "https://liuxue.koolearn.com/ielts/listen/result/?id=4201&test=90002005&source=order",
            ),
            (
                {
                    "skill": "listening",
                    "test_name": "剑16 Test 1 Part 1",
                    "source_url": "",
                    "capture_fingerprint": "koolearn:listening:result:90002004",
                    "related_clip_source_url": None,
                    "sibling_clip_entries": c16_l_sibs,
                },
                "https://liuxue.koolearn.com/ielts/listen/result/?id=4200&test=90002004&source=order",
            ),
            (
                {
                    "skill": "reading",
                    "test_name": "剑16 Test 1 Passage 1",
                    "source_url": "",
                    "capture_fingerprint": "koolearn:reading:result:90002001",
                    "related_clip_source_url": None,
                    "sibling_clip_entries": [
                        sib("剑16 Test 1 Passage 2", "read", 4218, "&label=1097&source=order"),
                        sib("剑16 Test 1 Passage 3", "read", 4219, "&label=1097&source=order"),
                    ],
                },
                "https://liuxue.koolearn.com/ielts/read/result/?id=4217&test=90002001&source=order",
            ),
            (
                {
                    "skill": "listening",
                    "test_name": "剑16 Test 1 Part 1",
                    "source_url": "",
                    "capture_fingerprint": "koolearn:listening:result:90002004",
                    "related_clip_source_url": None,
                    "sibling_clip_entries": [c16_l_sibs[0]],
                },
                None,
            ),
            (
                {
                    "skill": "listening",
                    "test_name": "剑16 Test 1 Part 1",
                    "source_url": "",
                    "capture_fingerprint": "koolearn:listening:result:90002004",
                    "related_clip_source_url": None,
                    "sibling_clip_entries": [
                        sib("剑16 Test 1 Part 2", "listen", 4201),
                        sib("剑16 Test 1 Part 3", "listen", 4205),
                    ],
                },
                None,
            ),
            (
                {
                    "skill": "listening",
                    "test_name": "剑16 Test 1 Part 1",
                    "source_url": "",
                    "capture_fingerprint": "koolearn:listening:result:90002004",
                    "related_clip_source_url": None,
                    "sibling_clip_entries": [
                        sib("剑16 Test 1 Part 2", "listen", 4201),
                        sib("剑16 Test 1 Part 3", "listen", 4202),
                        sib("剑16 Test 1 Part 4", "listen", 4210),
                    ],
                },
                None,
            ),
            (
                {
                    "skill": "listening",
                    "test_name": "剑16 Test 1 Part 1",
                    "source_url": "",
                    "capture_fingerprint": "koolearn:listening:result:90002004",
                    "related_clip_source_url": None,
                    "sibling_clip_entries": [
                        sib("剑16 Test 2 Part 2", "listen", 4301),
                        sib("剑16 Test 2 Part 3", "listen", 4302),
                    ],
                },
                None,
            ),
            (
                {
                    "skill": "listening",
                    "test_name": "剑16 Test 1 Part 2",
                    "source_url": "",
                    "capture_fingerprint": "koolearn:reading:result:90002005",
                    "related_clip_source_url": "https://liuxue.koolearn.com/ielts/listen/answer/?id=4201&source=order",
                },
                None,
            ),
        ]
        for body, expected in cases:
            assert _cli("resolve-objective-result-url", body)["url"] == expected

    def test_backfill_candidates_detects_missing_reading_and_listening_materials(self, tmp_path: Path) -> None:
        db_path = tmp_path / "backfill_candidates.db"
        env = {"IELTS_DB_PATH": str(db_path)}
        init_db(db_path)
        create_attachment(db_path, "audio/present_part4.mp3", b"ID3\x03\x00\x00\x00\x00\x00\x00")

        with open_conn(db_path) as conn:
            logs_to_insert = [
                ("listening", "剑16 Test 1 Part 1", "koolearn:listening:result:90002004"),
                ("listening", "剑16 Test 1 Part 2", "koolearn:listening:result:90002005"),
                ("listening", "剑16 Test 1 Part 3", "koolearn:listening:result:90002008"),
                ("listening", "剑16 Test 1 Part 4", "koolearn:listening:result:90002010"),
                ("reading", "剑16 Test 1 Passage 1", "koolearn:reading:result:90002001"),
                ("reading", "剑16 Test 1 Passage 2", "koolearn:reading:result:90002002"),
                ("reading", "剑16 Test 1 Passage 3", "koolearn:reading:result:90002003"),
            ]
            ids: dict[str, int] = {}
            for skill, name, fp in logs_to_insert:
                ids[name] = int(
                    conn.execute(
                        "INSERT INTO practice_logs (practiced_date, skill, test_name, raw_score, "
                        "capture_fingerprint, source_url) "
                        "VALUES ('2026-12-01', ?, ?, 8, ?, '')",
                        (skill, name, fp),
                    ).lastrowid
                )

            sample_blocks = json.dumps(
                [{"id": "A", "label": "A", "text": "Sample source content."}], ensure_ascii=False
            )
            conn.executemany(
                "INSERT INTO practice_materials (log_id, part, title, content_blocks_json, audio_local_path) VALUES (?, ?, ?, ?, ?)",
                [
                    (ids["剑16 Test 1 Part 2"], 2, "Part 2", sample_blocks, ""),
                    (ids["剑16 Test 1 Part 3"], 3, "Part 3", sample_blocks, "attachments/audio/missing_part3.mp3"),
                    (ids["剑16 Test 1 Part 4"], 4, "Part 4", sample_blocks, "attachments/audio/present_part4.mp3"),
                    (ids["剑16 Test 1 Passage 2"], 2, "Passage 2", "[]", ""),
                    (ids["剑16 Test 1 Passage 3"], 3, "Passage 3", sample_blocks, ""),
                ],
            )
            clips = [
                (
                    "reading",
                    "剑16 Test 1 Passage 1",
                    "https://liuxue.koolearn.com/ielts/read/answer/?id=4217&source=order",
                ),
                (
                    "reading",
                    "剑16 Test 1 Passage 2",
                    "https://liuxue.koolearn.com/ielts/read/answer/?id=4218&source=order",
                ),
                (
                    "listening",
                    "剑16 Test 1 Part 2",
                    "https://liuxue.koolearn.com/ielts/listen/answer/?id=4201&source=order",
                ),
                (
                    "listening",
                    "剑16 Test 1 Part 3",
                    "https://liuxue.koolearn.com/ielts/listen/answer/?id=4202&source=order",
                ),
                (
                    "listening",
                    "剑16 Test 1 Part 4",
                    "https://liuxue.koolearn.com/ielts/listen/answer/?id=4203&source=order",
                ),
            ]
            conn.executemany(
                "INSERT INTO study_clips (selected_text, context_sentence, highlight_start, highlight_end, skill, "
                "source_test, source_url) VALUES (?, ?, 0, 4, ?, ?, ?)",
                [
                    (f"term{i}", f"term{i} in context sentence.", sk, st, u)
                    for i, (sk, st, u) in enumerate(clips, start=1)
                ],
            )
            conn.commit()

        all_res = _cli("backfill-candidates", {}, env=env)
        assert all_res["count"] == 5
        assert [row["test_name"] for row in all_res["logs"]] == [
            "剑16 Test 1 Passage 1",
            "剑16 Test 1 Passage 2",
            "剑16 Test 1 Part 1",
            "剑16 Test 1 Part 2",
            "剑16 Test 1 Part 3",
        ]
        by_name = {row["test_name"]: row["resolved_url"] for row in all_res["logs"]}
        assert by_name == {
            "剑16 Test 1 Passage 1": "https://liuxue.koolearn.com/ielts/read/result/?id=4217&test=90002001&source=order",
            "剑16 Test 1 Passage 2": "https://liuxue.koolearn.com/ielts/read/result/?id=4218&test=90002002&source=order",
            "剑16 Test 1 Part 1": "https://liuxue.koolearn.com/ielts/listen/result/?id=4200&test=90002004&source=order",
            "剑16 Test 1 Part 2": "https://liuxue.koolearn.com/ielts/listen/result/?id=4201&test=90002005&source=order",
            "剑16 Test 1 Part 3": "https://liuxue.koolearn.com/ielts/listen/result/?id=4202&test=90002008&source=order",
        }

        reading_only = _cli("backfill-candidates", {"skill": "reading"}, env=env)
        assert reading_only["count"] == 2 and all(r["skill"] == "reading" for r in reading_only["logs"])
        listening_only = _cli("backfill-candidates", {"skill": "listening"}, env=env)
        assert listening_only["count"] == 3 and all(r["skill"] == "listening" for r in listening_only["logs"])

    def _run_swift_data_harness(self, tmp_path: Path, swift_code: str, stdin_payload: dict[str, Any]) -> dict[str, Any]:
        stdout = compile_and_run_swift(
            tmp_path,
            "harness",
            swift_code,
            modules=("IELTSData",),
            stdin_input=json.dumps(stdin_payload),
            compile_timeout=30.0,
            run_timeout=15.0,
        )
        return json.loads(stdout)

    def _parse_single_reading_passage_html(self, *, part: int, test_name: str, passage_html: str) -> dict[str, Any]:
        nd = _next_data(
            "/ielts/read/result",
            {"id": f"421{part}", "test": f"9900{part}"},
            {
                "id": f"421{part}",
                "type": "result",
                "ieltsName": test_name,
                "category": "read",
                "questionName": f"Test 1 Passage {part}",
                "serialNumber": f"ielts--app_c16_yd_t1_p{part}",
                "questionType": "reading",
                "questionIndex": [{"displayName": "1"}],
                "question": {
                    "stem": passage_html,
                    "children": [
                        _q_child(
                            f"p{part}_q1", "reading_gap_filling", "<p>1 Complete with {{response}}.</p>", ["answer"]
                        )
                    ],
                },
            },
        )
        outcome = _run_bridge_scenario(
            page_url=f"https://liuxue.koolearn.com/ielts/read/result/?id=421{part}&test=9900{part}",
            html=f"<html><head><title>{test_name}</title></head><body></body></html>",
            next_data=nd,
            requests=[
                _result_req(
                    f"9900{part}",
                    [{"childQuestionCode": f"p{part}_q1", "userAnswer": ["answer"], "userResults": ["1"]}],
                )
            ],
        )
        parsed = _parse_capture(outcome["captured"])
        assert parsed["mode"] == "structured"
        assert parsed["skill"] == "reading"
        assert len(parsed["materials"]) == 1
        return parsed["materials"][0]

    def test_reading_capture_strips_passage_headers_and_aligns_paragraphs(self) -> None:
        mat1 = self._parse_single_reading_passage_html(
            part=1,
            test_name="剑16 Test 1 Passage 1",
            passage_html=(
                "<h2>Passage1</h2><p>Why we need to protect polar bears</p>"
                "<p>Polar bears are being increasingly threatened by the effects of climate change, but their "
                "disappearance could have far-reaching consequences.</p>"
                "<p>A 2014 study by Shi Ping Liu and colleagues sheds light on this mystery.</p>"
                "<p>The genome of the polar bear may also provide the solution for osteoporosis.</p>"
                "<p>Physiologists Alanda Lennox and Allen Goodship found an explanation for this paradox in 2008.</p>"
                "<p>The medical benefits of the polar bear for humanity certainly have their importance.</p>"
                "<p>In other studies, such as one by Alison Ames in 2008, polar bears showed deliberate manipulation.</p>"
                "<p>As for emotions, many bears have been seen to hit out at ice and snow out of frustration.</p>"
                "<p>If climate change were to lead to their extinction, this would mean a major loss.</p>"
            ),
        )
        assert mat1["title"] == "Why we need to protect polar bears" and "subtitle" not in mat1
        assert [b["id"] for b in mat1["content_blocks"]] == [f"p{i}" for i in range(1, 9)]
        assert [b["label"] for b in mat1["content_blocks"]] == [str(i) for i in range(1, 9)]
        assert mat1["content_blocks"][0]["text"].startswith("Polar bears are being increasingly threatened")
        assert mat1["content_blocks"][1]["text"].startswith("A 2014 study by Shi Ping Liu")
        assert all("Passage1" not in b["text"] for b in mat1["content_blocks"])

        mat2 = self._parse_single_reading_passage_html(
            part=2,
            test_name="剑16 Test 1 Passage 2",
            passage_html=(
                "<p>Passage2</p><p>The Step Pyramid of Djoser</p>"
                "<p><strong>A</strong> The pyramids are the most famous monuments of ancient Egypt.</p>"
                "<p><strong>B</strong> Djoser was the first king of the Third Dynasty of Egypt.</p>"
                "<p><strong>C</strong> The Step Pyramid has been thoroughly examined over the last century.</p>"
                "<p><strong>D</strong> When finally completed, the Step Pyramid rose 62 meters high.</p>"
                "<p><strong>E</strong> The burial chamber of the tomb was dug beneath the base.</p>"
                "<p><strong>F</strong> Unfortunately, all of the precautions could not prevent ancient robbers.</p>"
                "<p><strong>G</strong> Egyptologist Miroslav Verner writes about its significance.</p>"
            ),
        )
        assert mat2["title"] == "The Step Pyramid of Djoser" and "subtitle" not in mat2
        assert [b["id"] for b in mat2["content_blocks"]] == list("ABCDEFG")
        assert [b["label"] for b in mat2["content_blocks"]] == list("ABCDEFG")
        assert mat2["content_blocks"][0]["text"].startswith("The pyramids are the most famous monuments")

        mat2_sub = self._parse_single_reading_passage_html(
            part=2,
            test_name="剑16 Test 1 Passage 2",
            passage_html=(
                "<p>READING PASSAGE 2</p><p>The Step Pyramid of Djoser</p>"
                "<p>How ancient builders created Egypt's first stone monument.</p>"
                "<p><strong>A</strong> The pyramids are the most famous monuments of ancient Egypt.</p>"
                "<p><strong>B</strong> Djoser was the first king of the Third Dynasty of Egypt.</p>"
            ),
        )
        assert mat2_sub["title"] == "The Step Pyramid of Djoser"
        assert "subtitle" not in mat2_sub
        assert [b["id"] for b in mat2_sub["content_blocks"]] == ["A", "B"]

        mat3 = self._parse_single_reading_passage_html(
            part=3,
            test_name="剑16 Test 1 Passage 3",
            passage_html=(
                "<p>Passage3</p><p>The future of work</p>"
                "<p>According to a leading business consultancy, 3-14% of the global workforce will need to switch occupations.</p>"
                "<p>Dr Stella Pachidi from Cambridge Judge Business School believes fundamental changes are happening.</p>"
                "<p>In many cases, they can outperform humans, says Pachidi.</p>"
                "<p>But these enhancements are not without consequences, says Pachidi.</p>"
                "<p>Another issue is the extent to which the technology controls the workforce.</p>"
            ),
        )
        assert mat3["title"] == "The future of work" and "subtitle" not in mat3
        assert [b["id"] for b in mat3["content_blocks"]] == [f"p{i}" for i in range(1, 6)]
        assert [b["label"] for b in mat3["content_blocks"]] == [str(i) for i in range(1, 6)]
        assert mat3["content_blocks"][0]["text"].startswith("According to a leading business consultancy")
        assert mat3["content_blocks"][1]["text"].startswith("Dr Stella Pachidi")
        assert mat3["content_blocks"][4]["text"].startswith("Another issue is the extent")

        mat_q = self._parse_single_reading_passage_html(
            part=1,
            test_name="Reading Question Title",
            passage_html=(
                "<p>Reading Passage 1</p><p>Why do we sleep?</p>"
                "<p>Sleep plays a vital role in memory consolidation and physical recovery across species.</p>"
                "<p>Recent laboratory experiments demonstrate how circadian rhythms regulate alertness.</p>"
            ),
        )
        assert mat_q["title"] == "Why do we sleep?"
        assert [b["id"] for b in mat_q["content_blocks"]] == ["p1", "p2"]
        assert mat_q["content_blocks"][0]["text"].startswith("Sleep plays a vital role")

    def test_legacy_normalize_reading_material_and_mcq_group_recovery(self, tmp_path: Path) -> None:
        swift_code = r"""
import Foundation
import IELTSData

struct LegacyMatInput: Decodable {
    let part: Int
    let title: String
    let blocks: [ContentBlock]
}
struct Input: Decodable {
    let materials: [LegacyMatInput]
}
struct NormalizedMatOut: Encodable {
    let part: Int
    let title: String
    let blockIds: [String]
    let blockLabels: [String]
    let firstText: String
    let idempotent: Bool
}
struct Output: Encodable {
    let normalized: [NormalizedMatOut]
    let singleMcqGroupType: String
    let multiMcqGroupType: String
}

let input = try JSONDecoder().decode(Input.self, from: FileHandle.standardInput.readDataToEndOfFile())
let normalizedOut = input.materials.map { m -> NormalizedMatOut in
    let rawMat = PracticeMaterial(id: 1, logId: 1, part: m.part, title: m.title, contentBlocks: m.blocks)
    let once = ObjectiveMaterialNormalizer.normalizeReadingMaterial(rawMat)
    let twice = ObjectiveMaterialNormalizer.normalizeReadingMaterial(once)
    return NormalizedMatOut(
        part: once.part,
        title: once.title,
        blockIds: once.contentBlocks.map(\.id),
        blockLabels: once.contentBlocks.map(\.label),
        firstText: once.contentBlocks.first?.text ?? "",
        idempotent: once == twice
    )
}
let singleMcqItems = (27...30).map { q in
    QuestionItem(
        id: Int64(q), logId: 4, qNum: q, part: 3, questionType: "mcq",
        questionText: "\(q) Distinct question stem number \(q)?", userAnswer: "A", correctAnswer: "B",
        isCorrect: false, isGuessed: false, autoErrorType: "", agyErrorType: "",
        agyDiagnosis: "", groupIndex: 0
    )
}
let singleBundle = ObjectiveMaterialNormalizer.recoverGroups(
    for: singleMcqItems,
    existingMaterials: [
        PracticeMaterial(
            id: 1,
            logId: 4,
            part: 3,
            questionGroups: [
                QuestionGroup(
                    groupIndex: 0,
                    qStart: 27,
                    qEnd: 30,
                    questionType: "mcq",
                    instruction: "Questions 27-30 Choose the correct letter, A, B, C or D."
                )
            ]
        )
    ]
)
let multiPrompt = "Questions 25-26 Choose TWO letters, A-E. Which TWO points does the writer make?"
let multiMcqItems = [25, 26].map { q in
    QuestionItem(
        id: Int64(q), logId: 3, qNum: q, part: 2, questionType: "mcq", questionText: multiPrompt,
        userAnswer: "A", correctAnswer: "B", isCorrect: false, isGuessed: false,
        autoErrorType: "", agyErrorType: "", agyDiagnosis: "", groupIndex: 0
    )
}
let multiBundle = ObjectiveMaterialNormalizer.recoverGroups(
    for: multiMcqItems,
    existingMaterials: [
        PracticeMaterial(
            id: 2,
            logId: 3,
            part: 2,
            questionGroups: [
                QuestionGroup(
                    groupIndex: 0,
                    qStart: 25,
                    qEnd: 26,
                    questionType: "mcq",
                    instruction: "Questions 25-26 Choose TWO letters, A-E.",
                    sharedStem: "Which TWO points does the writer make?"
                )
            ]
        )
    ]
)
let out = Output(
    normalized: normalizedOut,
    singleMcqGroupType: singleBundle.groups.first?.questionType ?? "",
    multiMcqGroupType: multiBundle.groups.first?.questionType ?? ""
)
FileHandle.standardOutput.write(try JSONEncoder().encode(out))
"""
        payload = {
            "materials": [
                {
                    "part": 1,
                    "title": "Passage1",
                    "subtitle": "",
                    "blocks": [
                        {"id": "p1", "label": "1", "text": "Why we need to protect polar bears"},
                        {
                            "id": "p2",
                            "label": "2",
                            "text": "Polar bears are being increasingly threatened by the effects of climate change.",
                        },
                        {
                            "id": "p3",
                            "label": "3",
                            "text": "A 2014 study by Shi Ping Liu and colleagues sheds light on this mystery.",
                        },
                    ],
                },
                {
                    "part": 2,
                    "title": "",
                    "subtitle": "",
                    "blocks": [
                        {"id": "p0", "label": "", "text": "Passage2\n\nThe Step Pyramid of Djoser"},
                        {
                            "id": "A",
                            "label": "A",
                            "text": "The pyramids are the most famous monuments of ancient Egypt.",
                        },
                        {"id": "B", "label": "B", "text": "Djoser was the first king of the Third Dynasty of Egypt."},
                        {
                            "id": "C",
                            "label": "C",
                            "text": "The Step Pyramid has been thoroughly examined over the last century.",
                        },
                    ],
                },
                {
                    "part": 3,
                    "title": "",
                    "subtitle": "",
                    "blocks": [
                        {"id": "p1", "label": "1", "text": "Passage3"},
                        {"id": "p2", "label": "2", "text": "The future of work"},
                        {
                            "id": "p3",
                            "label": "3",
                            "text": "According to a leading business consultancy, 3-14% of the global workforce will need to switch.",
                        },
                        {
                            "id": "p4",
                            "label": "4",
                            "text": "Dr Stella Pachidi from Cambridge Judge Business School believes fundamental changes are happening.",
                        },
                    ],
                },
            ]
        }
        res = self._run_swift_data_harness(tmp_path, swift_code, payload)
        mats = res["normalized"]
        assert all(m["idempotent"] is True for m in mats)
        expected = [
            (
                "Why we need to protect polar bears",
                ["p1", "p2"],
                ["1", "2"],
                "Polar bears are being increasingly threatened",
            ),
            (
                "The Step Pyramid of Djoser",
                ["A", "B", "C"],
                ["A", "B", "C"],
                "The pyramids are the most famous monuments",
            ),
            ("The future of work", ["p1", "p2"], ["1", "2"], "According to a leading business consultancy"),
        ]
        for mat, (title, ids, labels, prefix) in zip(mats, expected, strict=True):
            assert mat["title"] == title
            assert mat["blockIds"] == ids
            assert mat["blockLabels"] == labels
            assert mat["firstText"].startswith(prefix)
        assert (res["singleMcqGroupType"], res["multiMcqGroupType"]) == ("mcq", "multi_mcq")

    def test_format_structured_notes_stem_headings_bullets_and_lossless_blanks(self, tmp_path: Path) -> None:
        swift_code = r"""
import Foundation
import IELTSData
struct Input: Decodable { let stems: [String: String] }
struct Output: Encodable { let results: [String: [NoteStemLine]] }
let input = try JSONDecoder().decode(Input.self, from: FileHandle.standardInput.readDataToEndOfFile())
let results = input.stems.mapValues { ObjectiveMaterialNormalizer.formatStructuredNotesStem($0) }
FileHandle.standardOutput.write(try JSONEncoder().encode(Output(results: results)))
"""
        stems = {
            "polar_bears": (
                "Reasons why polar bears should be protected People think of bears as unintelligent and 8 ___. "
                "However, this may not be correct. For example: · In Tennoji Zoo, a bear has been seen using a "
                "branch as a 9 ___. This allowed him to knock down some 10 ___. · A wild polar bear worked out "
                "a method of reaching a platform where a 11 ___ was located. · Polar bears have displayed "
                "behaviour such as conscious manipulation of objects and activity similar to a 12 ___. "
                "Bears may also display emotions. For example: · They may make movements suggesting 13 ___ "
                "if disappointed when hunting. · They may form relationships with other species."
            ),
            "step_pyramid": (
                "The Step Pyramid of Djoser The complex that includes the Step Pyramid and its surroundings "
                "is considered to be as big as an Egyptian 21 ___ of the past. The area outside the pyramid "
                "included accommodation that was occupied by 22 ___, along with many other buildings. "
                "In addition, a long 23 ___ encircled the wall unless visitors knew the 24 ___ of the entrance."
            ),
            "engineering_workshops": (
                "Children's Engineering Workshops Tiny Engineers (ages 4–5) Activities · Create a cover for "
                "an 1 ___ so they can drop it from a height without breaking it. · Take part in a competition "
                "to build the tallest 2 ___. · Make a 3 ___ powered by a balloon. Junior Engineers (ages 6–8) "
                "Activities: · Build model cars, trucks and 4 ___ and learn how to program them so they can move. "
                "· Take part in a competition to build the longest 5 ___ using card and wood. · Create a short "
                "6 ___ with special software. · Build, 7 ___ and program a humanoid robot. Cost for a five-week "
                "block: ￡50 Held on 8 ___ from 10 am to 11 am Location Building 10A, 9 ___ Industrial Estate, "
                "Grasford Plenty of 10 ___ is available."
            ),
            "stoicism": (
                "Stoicism Stoicism is still relevant today because of its 31 ___ appeal. Ancient Stoics "
                "· Stoicism was founded over 2,000 years ago in Greece. · The Stoics' ideas are surprisingly "
                "well known, despite not being intended for 32 ___. Stoic principles · Happiness could be "
                "achieved by leading a virtuous life. · Epictetus said the 33 ___ people make in response "
                "can be controlled. · A Stoic has a different view on experiences others consider as 34 ___. "
                "The influence of Stoicism · George Washington organised a 35 ___ about Cato. · Adam Smith’s "
                "ideas on 36 ___ were influenced by Stoicism. · Cognitive Behaviour Therapy (CBT) - the "
                "treatment for 37 ___ is based on ideas from Stoicism - people learn to base their thinking "
                "on 38 ___. · In business, people benefit by identifying obstacles as 39 ___. Relevance of "
                "Stoicism · It requires a lot of 40 ___ but Stoicism can help people to lead a good life."
            ),
        }
        res = self._run_swift_data_harness(tmp_path, swift_code, {"stems": stems})["results"]
        for key, raw_stem in stems.items():
            lines = res[key]
            assert len(lines) >= 2, f"Expected structured lines for {key}"
            assert re.findall(r"\b\d+\s*_{2,}", " ".join(l["text"] for l in lines)) == re.findall(
                r"\b\d+\s*_{2,}", raw_stem
            )

        pb = res["polar_bears"]
        assert pb[0] == {"kind": "heading", "text": "Reasons why polar bears should be protected"}
        assert pb[1]["kind"] == "paragraph" and "8 ___" in pb[1]["text"]
        assert any(l["kind"] == "bullet" and "9 ___" in l["text"] and "10 ___" in l["text"] for l in pb)
        assert any(
            l["kind"] == "paragraph" and l["text"] == "Bears may also display emotions. For example:" for l in pb
        )
        assert any(l["kind"] == "bullet" and "13 ___" in l["text"] for l in pb)

        sp = res["step_pyramid"]
        assert sp[0] == {"kind": "heading", "text": "The Step Pyramid of Djoser"}
        assert sp[1]["kind"] == "paragraph" and "21 ___" in sp[1]["text"]

        ew = res["engineering_workshops"]
        ew_headings = [l["text"] for l in ew if l["kind"] == "heading"]
        for h in (
            "Children's Engineering Workshops",
            "Tiny Engineers (ages 4–5)",
            "Activities",
            "Junior Engineers (ages 6–8)",
            "Location",
        ):
            assert h in ew_headings
        assert any(l["kind"] == "paragraph" and l["text"] == "Held on 8 ___ from 10 am to 11 am" for l in ew)

        st = res["stoicism"]
        assert [l["text"] for l in st if l["kind"] == "heading"] == [
            "Stoicism",
            "Ancient Stoics",
            "Stoic principles",
            "The influence of Stoicism",
            "Relevance of Stoicism",
        ]
        assert sum(1 for l in st if l["kind"] == "bullet") == 10

    def test_resolve_koolearn_question_root_unions_multipart_get_question_by_code_without_duplicates(self) -> None:
        def make_listening_part_entry(
            part_num: int, ts: str, extra_child: dict[str, Any] | None = None
        ) -> dict[str, Any]:
            q_start = (part_num - 1) * 10 + 1
            children = ([extra_child] if extra_child else []) + [
                _q_child(
                    f"mock1_tl_p{part_num}_q{q}",
                    "listening_gap_filling",
                    f"<p>{q} Listening prompt {q} {{{{response}}}}.</p>",
                    [f"word{q}"],
                )
                for q in range(q_start, q_start + 10)
            ]
            return {
                "url": f"https://liuxue.koolearn.com/chuguoapi/ielts/mockTest/question/getQuestionByCode?questionCode=ielts--mock1_tl_p{part_num}",
                "method": "GET",
                "status": 200,
                "timestamp": ts,
                "body": {
                    "code": 0,
                    "data": {
                        "questionInfo": {
                            "id": 9100 + part_num,
                            "category": "listen",
                            "ieltsName": f"剑18 模考1 Part {part_num}",
                            "questionName": f"Part {part_num}",
                            "serialNumber": f"ielts--mock1_tl_p{part_num}",
                            "audioUrl": f"https://chuguo-cos.koocdn.com/ielts/mock1_p{part_num}.mp3",
                            "lyric": [
                                {
                                    "sortNum": 1,
                                    "startTime": 1000,
                                    "endTime": 5000,
                                    "entext": f"SPEAKER: Transcript line for part {part_num}.",
                                }
                            ],
                            "questionIndex": [{"displayName": str(q)} for q in range(q_start, q_start + 10)],
                            "question": {"children": children},
                        }
                    },
                },
            }

        overlap_q1 = _q_child(
            "mock1_tl_p1_q1", "listening_gap_filling", "<p>1 Duplicate Q1 {{response}}.</p>", ["word1"]
        )
        result_rows = [
            {
                "childQuestionCode": f"mock1_tl_p{p}_q{q}",
                "userAnswer": [f"word{q}" if i < 8 else "wrong"],
                "userResults": ["1" if i < 8 else "0"],
            }
            for p in range(1, 5)
            for i, q in enumerate(range((p - 1) * 10 + 1, p * 10 + 1))
        ]
        listening_payload = _envelope(
            "https://liuxue.koolearn.com/ielts/newmock/analysis/listen/?test=55010",
            "剑18 模考1 听力解析",
            "listening",
            [
                {
                    "url": "https://liuxue.koolearn.com/chuguoapi/ielts/study/getTestResultInfoByResultId?testResultId=55010",
                    "method": "GET",
                    "status": 200,
                    "timestamp": "2026-12-07T01:00:00Z",
                    "body": {"code": 0, "data": result_rows},
                },
                make_listening_part_entry(3, "2026-12-07T01:00:01Z"),
                make_listening_part_entry(1, "2026-12-07T01:00:02Z"),
                make_listening_part_entry(4, "2026-12-07T01:00:03Z"),
                make_listening_part_entry(2, "2026-12-07T01:00:04Z", extra_child=overlap_q1),
                make_listening_part_entry(1, "2026-12-07T01:00:05Z"),
            ],
            fingerprint="koolearn:listening:result:55010",
            dom_extra={"title": "剑18 模考1", "headings": ["剑18 模考1"]},
        )
        parsed = _parse_capture(listening_payload)
        assert parsed["mode"] == "structured"
        assert parsed["skill"] == "listening"
        assert parsed["test_name"] == "剑18 模考1"
        assert parsed["total_questions"] == 40
        assert parsed["raw_score"] == 32
        assert parsed["band_score"] == 7.5
        assert parsed["part_breakdown"] == {"p1": 8, "p2": 8, "p3": 8, "p4": 8}
        assert [i["q_num"] for i in parsed["items"]] == list(range(1, 41))
        assert [m["part"] for m in parsed["materials"]] == [1, 2, 3, 4]
        for p, mat in enumerate(parsed["materials"], start=1):
            assert mat["audio_url"] == f"https://chuguo-cos.koocdn.com/ielts/mock1_p{p}.mp3"
            assert len(mat["content_blocks"]) >= 1 and f"part {p}" in mat["content_blocks"][0]["text"]

        reading_ranges = [(1, 1, 13), (2, 14, 26), (3, 27, 40)]
        bridge_requests: list[dict[str, Any]] = [
            {
                "transport": "fetch",
                "url": "/chuguoapi/ielts/study/getTestResultInfoByResultId?testResultId=55011",
                "body": {
                    "code": 0,
                    "data": [
                        {"childQuestionCode": f"mock1_yd_p{p}_q{q}", "userAnswer": [f"read{q}"], "userResults": ["1"]}
                        for p, s, e in reading_ranges
                        for q in range(s, e + 1)
                    ],
                },
            }
        ] + [
            {
                "transport": "fetch",
                "url": f"/chuguoapi/ielts/mockTest/question/getQuestionByCode?questionCode=ielts--mock1_yd_p{p}",
                "body": {
                    "code": 0,
                    "data": {
                        "questionInfo": {
                            "id": 9200 + p,
                            "category": "read",
                            "ieltsName": f"剑18 模考1 Passage {p}",
                            "questionName": f"Passage {p}",
                            "serialNumber": f"ielts--mock1_yd_p{p}",
                            "questionIndex": [{"displayName": str(q)} for q in range(s, e + 1)],
                            "question": {
                                "stem": (
                                    f"<p>Passage{p}</p><p>Passage {p} Article Title</p>"
                                    f"<p>Opening paragraph for passage {p} discussing environmental history in detail.</p>"
                                    f"<p>Second paragraph for passage {p} expanding the empirical findings.</p>"
                                ),
                                "children": [
                                    _q_child(
                                        f"mock1_yd_p{p}_q{q}",
                                        "reading_gap_filling",
                                        f"<p>{q} Reading stem {{{{response}}}}.</p>",
                                        [f"read{q}"],
                                    )
                                    for q in range(s, e + 1)
                                ],
                            },
                        }
                    },
                },
            }
            for p, s, e in reading_ranges
        ]

        outcome = _run_bridge_scenario(
            page_url="https://liuxue.koolearn.com/ielts/newmock/analysis/read/?test=55011",
            html="<html><head><title>剑18 模考1 阅读解析</title></head><body><h1>剑18 模考1</h1></body></html>",
            requests=bridge_requests,
        )
        parsed_read = _parse_capture(outcome["captured"])
        assert parsed_read["mode"] == "structured"
        assert parsed_read["skill"] == "reading"
        assert parsed_read["total_questions"] == 40
        assert parsed_read["raw_score"] == 40
        assert parsed_read["band_score"] == 9.0
        assert parsed_read["part_breakdown"] == {"p1": 13, "p2": 13, "p3": 14}
        assert [m["part"] for m in parsed_read["materials"]] == [1, 2, 3]
        assert [m["title"] for m in parsed_read["materials"]] == [f"Passage {p} Article Title" for p in (1, 2, 3)]

    def test_listening_map_preamble_child_expanded_fields_and_hardened_img_attributes(self) -> None:
        split_payload = _envelope(
            "https://liuxue.koolearn.com/ielts/listen/result/?id=4201&test=90009001&source=order",
            "剑16 Test 1 Part 2 听力解析",
            "listening",
            [
                {
                    "url": "https://liuxue.koolearn.com/chuguoapi/ielts/study/getTestResultInfoByResultId?testResultId=90009001",
                    "method": "GET",
                    "status": 200,
                    "timestamp": "2026-12-07T02:00:00Z",
                    "body": {
                        "code": 0,
                        "data": [
                            {"childQuestionCode": "c16_t1_p2_map", "userAnswer": ["A", "B"], "userResults": ["1", "0"]}
                        ],
                    },
                },
                {
                    "url": "https://liuxue.koolearn.com/chuguoapi/ielts/question/getQuestionData?id=4201",
                    "method": "GET",
                    "status": 200,
                    "timestamp": "2026-12-07T02:00:01Z",
                    "body": {
                        "code": 0,
                        "data": {
                            "questionInfo": {
                                "id": 4201,
                                "category": "listen",
                                "ieltsName": "剑16 Test 1 Part 2",
                                "questionName": "Part 2",
                                "audioUrl": "https://daxue-oss.koocdn.com/upload/ti/sardine/sample-set/audio.mp3",
                                "lyric": [
                                    {
                                        "sortNum": 1,
                                        "startTime": 1000,
                                        "endTime": 6000,
                                        "entext": "SPEAKER: Welcome to Stevenson's site.",
                                    }
                                ],
                                "questionIndex": [{"displayName": "15"}, {"displayName": "16"}],
                                "question": {
                                    "children": [
                                        _q_child(
                                            "c16_t1_p2_preamble",
                                            "instruction",
                                            "<p>Questions 15-16 Label the map below.</p>"
                                            '<IMG SRC="https://daxue-oss.koocdn.com/static/placeholder.gif" '
                                            'DATA-SRC="https://daxue-oss.koocdn.com/upload/ti/sardine/plan_preamble.png" />'
                                            '<IMG SRC="https://daxue-oss.koocdn.com/static/vip-04.png" alt="VIP" />',
                                            [],
                                        ),
                                        _q_child(
                                            "c16_t1_p2_map",
                                            "listening_map",
                                            "<p>15 coffee room {{response}} 16 warehouse {{response}}</p>",
                                            ["A", "C"],
                                            extra_qinfo={
                                                "picUrl": "/upload/ti/sardine/plan_direct.png",
                                                "material": {
                                                    "stem": '<IMG src="https://daxue-oss.koocdn.com/upload/ti/sardine/plan_material.png">'
                                                },
                                            },
                                            extra_wrapper={
                                                "stem": (
                                                    "<p>Map supplement</p>"
                                                    "<img src=https://daxue-oss.koocdn.com/upload/ti/sardine/plan_child.png?v=1&amp;fmt=png/>"
                                                )
                                            },
                                        ),
                                    ]
                                },
                            }
                        },
                    },
                },
            ],
            fingerprint="koolearn:listening:result:90009001",
            dom_extra={"title": "剑16 Test 1 Part 2", "headings": ["剑16 Test 1 Part 2"]},
        )
        parsed = _parse_capture(split_payload)
        assert parsed["mode"] == "structured"
        assert parsed["skill"] == "listening"
        assert len(parsed["materials"]) == 1
        groups = parsed["materials"][0]["question_groups"]
        assert len(groups) == 1 and groups[0]["question_type"] == "map"
        assert groups[0]["image_urls"] == [
            "https://daxue-oss.koocdn.com/upload/ti/sardine/plan_preamble.png",
            "https://liuxue.koolearn.com/upload/ti/sardine/plan_direct.png",
            "https://daxue-oss.koocdn.com/upload/ti/sardine/plan_child.png?v=1&fmt=png",
            "https://daxue-oss.koocdn.com/upload/ti/sardine/plan_material.png",
        ]

        direct_payload = _envelope(
            "https://liuxue.koolearn.com/ielts/listen/result/?id=4209&test=90009002",
            "Direct Map Capture",
            "listening",
            [
                {
                    "url": "https://liuxue.koolearn.com/chuguoapi/ielts/direct/result",
                    "method": "GET",
                    "status": 200,
                    "timestamp": "2026-12-07T02:01:00Z",
                    "body": {
                        "paperName": "剑16 Test 2 Part 2",
                        "questions": [
                            {
                                "q_num": 15,
                                "part": 2,
                                "question_type": "map",
                                "user_answer": "B",
                                "correct_answer": "B",
                                "question_text": '<p>Label the map below.</p><img src="data:image/gif;base64,R0lGODlhAQABAIAAAP///wAAACH5BAEAAAAALAAAAAABAAEAAAICRAEAOw==" data-src="https://daxue-oss.koocdn.com/upload/ti/direct_map.png" /><p>15 Reception ___</p>',
                            },
                            {
                                "q_num": 16,
                                "part": 2,
                                "question_type": "map",
                                "question_text": "<p>16 Library ___</p>",
                                "user_answer": "C",
                                "correct_answer": "D",
                            },
                        ],
                    },
                }
            ],
            fingerprint="koolearn:listening:result:90009002",
        )
        parsed_direct = _parse_capture(direct_payload)
        assert parsed_direct["mode"] == "structured"
        assert [
            u
            for m in parsed_direct["materials"]
            for g in m.get("question_groups", [])
            for u in (g.get("image_urls") or [])
        ] == ["https://daxue-oss.koocdn.com/upload/ti/direct_map.png"]

        dom_payload = _envelope(
            "https://liuxue.koolearn.com/ielts/listen/result/?id=4210&test=90009003",
            "DOM Map Capture",
            "listening",
            [],
            fingerprint="koolearn:listening:result:90009003",
            dom_extra={
                "title": "剑16 Test 3 Part 2",
                "question_rows": [
                    {
                        "q_num": q,
                        "part": 2,
                        "user_answer": "A",
                        "correct_answer": "A",
                        "question_text": (
                            "<p>Label the map below.</p><IMG src=https://daxue-oss.koocdn.com/upload/ti/dom_map.png/>"
                            if q == 11
                            else f"{q} Location {q}"
                        ),
                    }
                    for q in range(11, 21)
                ],
            },
        )
        parsed_dom = _parse_capture(dom_payload)
        assert parsed_dom["mode"] == "structured"
        assert [
            u
            for m in parsed_dom["materials"]
            for g in m.get("question_groups", [])
            for u in (g.get("image_urls") or [])
        ] == ["https://daxue-oss.koocdn.com/upload/ti/dom_map.png"]

        bridge_res = _run_bridge_scenario(
            page_url="https://liuxue.koolearn.com/ielts/listen/answer/?id=4201",
            html="<html><head><title>剑16 Test 1 Part 2</title></head><body></body></html>",
            enable_media=True,
            requests=[
                {
                    "transport": "fetch",
                    "url": "/chuguoapi/ielts/question/getQuestionData?id=4201",
                    "body": {
                        "code": 0,
                        "data": {
                            "questionInfo": {
                                "question": {
                                    "children": [
                                        {
                                            "stem": (
                                                '<IMG SRC="https://daxue-oss.koocdn.com/static/placeholder.gif" '
                                                'DATA-SRC="https://daxue-oss.koocdn.com/upload/ti/bridge_upper_datasrc.png" />'
                                            ),
                                            "describe": "<IMG SRC=https://daxue-oss.koocdn.com/upload/ti/bridge_unquoted.png?a=1&amp;b=2/>",
                                        }
                                    ]
                                }
                            }
                        },
                    },
                }
            ],
        )
        discovered_imgs = [
            entry["url"]
            for rec in bridge_res["mediaDiscoveredMessages"]
            for entry in (rec.get("message") or {}).get("urls", [])
            if entry.get("kind") == "image"
        ]
        assert discovered_imgs == [
            "https://daxue-oss.koocdn.com/upload/ti/bridge_upper_datasrc.png",
            "https://daxue-oss.koocdn.com/upload/ti/bridge_unquoted.png?a=1&b=2",
        ]

    def test_multipart_mock_unions_separate_per_part_result_responses_without_answer_misalignment(
        self, tmp_path: Path
    ) -> None:
        p1_ans = [f"p1_ans_{i}" for i in range(1, 11)]
        p1_usr = [f"p1_ans_{i}" if i <= 8 else f"p1_wrong_{i}" for i in range(1, 11)]
        p2_ans = [f"p2_ans_{i}" for i in range(11, 21)]
        p2_usr = [f"p2_ans_{i}" if i <= 17 else f"p2_wrong_{i}" for i in range(11, 21)]
        p3_ans = [f"p3_ans_{i}" for i in range(21, 26)]

        payload = _envelope(
            "https://liuxue.koolearn.com/ielts/mock/analysis/listen/?id=9001&test=55001",
            "剑19 Test 3 Mock Listening",
            "listening",
            [
                {
                    "url": "https://liuxue.koolearn.com/chuguoapi/ielts/result/getTestResultInfoByResultId?resultId=55001&part=2",
                    "method": "GET",
                    "status": 200,
                    "body": {
                        "code": 0,
                        "data": {
                            "testResultId": 55001,
                            "testResultProcessVos": [
                                {
                                    "childQuestionCode": "G-P2",
                                    "userAnswer": json.dumps(p2_usr),
                                    "userResults": ["1" if i <= 17 else "0" for i in range(11, 21)],
                                },
                                {
                                    "childQuestionCode": "G-ORPHAN",
                                    "userAnswer": json.dumps(["orphan1"]),
                                    "userResults": ["1"],
                                },
                            ],
                        },
                    },
                },
                {
                    "url": "https://liuxue.koolearn.com/chuguoapi/ielts/result/getTestResultInfoByResultId?resultId=55001&part=1",
                    "method": "GET",
                    "status": 200,
                    "body": {
                        "code": 0,
                        "data": {
                            "testResultId": 55001,
                            "testResultProcessVos": [
                                {
                                    "childQuestionCode": "G-P1",
                                    "userAnswer": json.dumps(p1_usr),
                                    "userResults": ["1" if i <= 8 else "0" for i in range(1, 11)],
                                },
                            ],
                        },
                    },
                },
                {
                    "url": "https://liuxue.koolearn.com/chuguoapi/ielts/question/getQuestionData?id=9001",
                    "method": "GET",
                    "status": 200,
                    "body": {
                        "code": 0,
                        "data": {
                            "questionInfo": {
                                "questionName": "剑19 Test 3 Mock Listening",
                                "questionType": "listen",
                                "children": [
                                    {
                                        "childQuestionCode": "G-P1",
                                        "part": 1,
                                        "question": {
                                            "stem": "".join(f"<p>{i} Part1 Q{i} ___</p>" for i in range(1, 11)),
                                            "validation": {"valid_response": {"value": p1_ans}},
                                        },
                                    },
                                    {
                                        "childQuestionCode": "G-P2",
                                        "part": 2,
                                        "question": {
                                            "stem": "".join(f"<p>{i} Part2 Q{i} ___</p>" for i in range(11, 21)),
                                            "validation": {"valid_response": {"value": p2_ans}},
                                        },
                                    },
                                    {
                                        "childQuestionCode": "G-P3-UNMATCHED",
                                        "part": 3,
                                        "question": {
                                            "stem": "".join(f"<p>{i} Part3 Q{i} ___</p>" for i in range(21, 26)),
                                            "validation": {"valid_response": {"value": p3_ans}},
                                        },
                                    },
                                ],
                            }
                        },
                    },
                },
            ],
            fingerprint="koolearn:listening:result:55001",
        )
        parsed = _parse_capture(payload)
        assert parsed["mode"] == "structured" and len(parsed["items"]) == 20
        by_q = {item["q_num"]: item for item in parsed["items"]}
        for i in range(1, 11):
            assert by_q[i]["correct_answer"] == f"p1_ans_{i}"
            assert by_q[i]["user_answer"] == (f"p1_ans_{i}" if i <= 8 else f"p1_wrong_{i}")
            assert by_q[i]["is_correct"] is (i <= 8)
        for i in range(11, 21):
            assert by_q[i]["correct_answer"] == f"p2_ans_{i}"
            assert by_q[i]["user_answer"] == (f"p2_ans_{i}" if i <= 17 else f"p2_wrong_{i}")
            assert by_q[i]["is_correct"] is (i <= 17)

        _run_diag_probe(
            tmp_path,
            "multipart_diag_probe",
            payload,
            """
        guard case .objectiveTest(let obj) = res.draft else { fatalError("Expected objectiveTest draft") }
        precondition(obj.items.count == 20, "Expected 20 matched items, got \\(obj.items.count)")
        let codes = Set(res.diagnostics.map(\\.code))
        precondition(codes.contains("dropped_result_group"), "Missing dropped_result_group diagnostic: \\(codes)")
        precondition(codes.contains("unmatched_result_group"), "Missing unmatched_result_group diagnostic: \\(codes)")
            """,
        )

    def test_band_calculator_error_does_not_drop_structured_objective_draft_to_snapshot(self, tmp_path: Path) -> None:
        items_42 = [
            {
                "q_num": i,
                "part": min(4, ((i - 1) // 10) + 1),
                "question_text": f"Question {i} stem",
                "user_answer": "A" if i <= 35 else "B",
                "correct_answer": "A",
            }
            for i in range(1, 43)
        ]
        payload = _envelope(
            "https://liuxue.koolearn.com/ielts/listen/result/?id=9100&test=56001",
            "剑19 Test 4 Full Listening (42Q Anomaly)",
            "listening",
            [
                {
                    "url": "https://liuxue.koolearn.com/api/ielts/listen/result?id=56001",
                    "method": "GET",
                    "status": 200,
                    "body": {"code": 0, "data": {"title": "剑19 Test 4 Full Listening", "items": items_42}},
                }
            ],
            fingerprint="koolearn:listening:result:56001",
            dom_extra={"title": "剑19 Test 4 Full Listening"},
        )
        parsed = _parse_capture(payload)
        assert parsed["mode"] == "structured"
        assert parsed["skill"] == "listening"
        assert len(parsed["items"]) == 42
        assert parsed["raw_score"] == 35
        assert parsed.get("band_score") is None

        _run_diag_probe(
            tmp_path,
            "band_diag_probe",
            payload,
            """
        guard case .objectiveTest(let obj) = res.draft else { fatalError("BandCalculator error must NOT drop objectiveTest to snapshot") }
        precondition(obj.items.count == 42, "Expected all 42 items preserved, got \\(obj.items.count)")
        precondition(obj.bandScore == nil, "Expected nil bandScore on 42Q input, got \\(String(describing: obj.bandScore))")
        let codes = Set(res.diagnostics.map(\\.code))
        precondition(codes.contains("band_calc_failed"), "Expected band_calc_failed diagnostic, got \\(codes)")
            """,
        )
