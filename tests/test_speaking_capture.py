from __future__ import annotations

import json
import re
import subprocess
from pathlib import Path
from typing import Any

from conftest import (
    FIXTURES_DIR,
    PURIFIER_SWIFT,
    REPO_ROOT,
    compile_and_run_swift,
    create_attachment,
    init_db,
    open_conn,
    run_bridge_harness,
    strip_css_comments,
)

API_BASE = "https://liuxue.koolearn.com/chuguoapi/ielts"
REC_BASE = "https://example.invalid/speaking/recordings"
PROMPT_BASE = "https://example.invalid/speaking/prompts"


def run_speaking_timeline(config: dict[str, Any]) -> dict[str, Any]:
    out = run_bridge_harness({"enableMediaHandler": True, "enableMutationObserver": False, **config}, timeout=15.0)
    out["autoCaptures"] = out["autoCaptureMessages"]
    out["mediaDiscovered"] = out["mediaDiscoveredMessages"]
    return out


def _reported_urls(result: dict[str, Any]) -> set[str]:
    return {u["url"] for batch in result["mediaDiscovered"] for u in batch["message"]["urls"]}


def _fetch(url: str, body: Any, *, method: str = "GET", req: Any = None) -> dict[str, Any]:
    step: dict[str, Any] = {"type": "fetch", "url": url, "responseBody": body}
    if method != "GET":
        step["method"] = method
    if req is not None:
        step["requestBody"] = req
    return step


def _student_list_step(parent: str, child: str, rec_url: str, create_ms: int, rec_time: int = 30020, rec_id: int = 70011) -> dict[str, Any]:
    return _fetch(
        f"{API_BASE}/recordingWall/studentList?labelId=1081&parentQuestionCode={parent}&childQuestionCode={child}&pageSize=20&pageNo=1",
        {"status": 0, "data": {"totalCount": 1, "resultList": [
            {"id": rec_id, "recordingUrl": rec_url, "recordingTime": rec_time, "createTimeNum": create_ms, "userType": 0}
        ]}},
    )


def _get_answer_step(result_id: int, child: str, rec_url: str) -> dict[str, Any]:
    return _fetch(
        f"{API_BASE}/recordingWall/getAnswerByResultId?resultId={result_id}",
        {"status": 0, "data": [{"childQuestionCode": child, "recordingUrl": rec_url}]},
    )


def _submit_oral_step(child: str, rec_url: str, *, status: int = 0, data: Any = 998877, **extra_req: Any) -> dict[str, Any]:
    resp = {"status": status, "data": data} if status == 0 else {"status": status, "message": "error"}
    return _fetch(
        f"{API_BASE}/study/submitOralAnswer",
        resp,
        method="POST",
        req={"childQuestionCode": child, "recordingUrl": rec_url, **extra_req},
    )


def _cam16_part1_question_data() -> dict[str, Any]:
    return json.loads((FIXTURES_DIR / "koolearn_speaking_cam16_part1_answer.json").read_text("utf-8"))["pinned_cache"][0]["body"]


def _cam16_part1_next_data(tab: str = "highScore") -> dict[str, Any]:
    fixture = json.loads((FIXTURES_DIR / "koolearn_speaking_cam16_part1_my_records.json").read_text("utf-8"))
    return {
        "page": "/ielts/speak/[id]",
        "query": {"id": "4179.html", "tab": tab},
        "props": {"pageProps": {
            "questionName": "Work or study", "type": "part1", "questionTreeType": 1,
            "questionInfoList": [
                {
                    "questionInfo": {
                        **{k: item[k] for k in (
                            "id", "labelId", "type", "parentQuestionCode", "serialNumber", "ieltsName", "questionName",
                            "questionType", "questionIndex"
                        )},
                        "question": {
                            "stem": item["question"]["stem"], "listenUrl": item["question"]["listenUrl"],
                            "listen_text": item["question"]["listen_text"],
                            "model_answer_url": f"https://example.invalid/chuguo/ielts/sample_{idx}.mp3",
                            "recording_time": item["question"]["recording_time"],
                        },
                    },
                    "freeQuestion": True,
                }
                for idx, item in enumerate(fixture["dom"]["next_data_speaking_list"], start=1)
            ],
        }},
    }


class TestSpeakingBridgeCapture:
    def test_recording_wall_blocklist_unblocks_studentlist_and_getanswer_only(self) -> None:
        base_ms = 1796700000000
        rec_url = f"{REC_BASE}/ieltsRecord_1796700000000.mp3"
        result = run_speaking_timeline({
            "pageUrl": "https://liuxue.koolearn.com/ielts/speak/4179.html?tab=my",
            "startMs": base_ms,
            "nextData": _cam16_part1_next_data("my"),
            "steps": [
                _fetch(f"{API_BASE}/recordingWall/list?childQuestionCode=ielts--c16_ky_t1_p1__1",
                       {
                           "status": 0,
                           "data": {"resultList": [{
                               "recordingUrl": "https://example.invalid/recording-wall/stranger_1.mp3",
                               "userType": 0,
                           }]},
                       }),
                *(_fetch(f"{API_BASE}/recordingWall/{ep}?id=1", {"status": 0}) for ep in ("play", "support", "report", "upperWall")),
                _student_list_step("ielts--c16_ky_t1_p1", "ielts--c16_ky_t1_p1__1", rec_url, base_ms),
                _get_answer_step(998877, "ielts--c16_ky_t1_p1__1", rec_url),
                {"type": "advance", "ms": 1000},
            ],
        })

        cached = [u.lower() for u in result["cachedUrls"]]
        assert any("recordingwall/studentlist" in u for u in cached)
        assert any("recordingwall/getanswerbyresultid" in u for u in cached)
        for blocked in (
            "recordingwall/list", "recordingwall/play", "recordingwall/support", "recordingwall/report",
            "recordingwall/upperwall"
        ):
            assert not any(blocked in u for u in cached), f"{blocked} must remain ignored"

    def test_incremental_q1_to_q4_and_rerecord_with_query_only_replacestate(self) -> None:
        base_ms = 1796700000000
        expected_fp = "koolearn:speaking:q:4179"

        def submit_step(q_idx: int, rec_url: str, test_result_id: int | None = None) -> dict[str, Any]:
            extra: dict[str, Any] = {
                "labelId": 1081, "timeConsuming": 30000, "parentQuestionCode": "ielts--c16_ky_t1_p1",
                "recordingTimeConsuming": 28000, "from": "oral_answer",
            }
            if test_result_id is not None:
                extra["testResultId"] = test_result_id
            return _submit_oral_step(f"ielts--c16_ky_t1_p1__{q_idx}", rec_url, **extra)

        result = run_speaking_timeline({
            "pageUrl": "https://liuxue.koolearn.com/ielts/speak/answer?id=4179",
            "startMs": base_ms,
            "pageTitle": "剑16 Test 1 Part 1",
            "steps": [
                _fetch(f"{API_BASE}/question/getQuestionData?id=4179", _cam16_part1_question_data(), method="POST"),
                {"type": "advance", "ms": 1200},
                _submit_oral_step("ielts--c16_ky_t1_p1__1", "blob:https://liuxue.koolearn.com/local-1"),
                _submit_oral_step("ielts--c16_ky_t1_p1__1", f"{REC_BASE}/ieltsRecord_failed.mp3", status=1),
                {"type": "advance", "ms": 1200},
                submit_step(1, f"{REC_BASE}/ieltsRecord_1796700000000.mp3"),
                {"type": "replaceState", "url": "/ielts/speak/answer?id=4179&test=998877"},
                {"type": "advance", "ms": 1000},
                {"type": "replaceState", "url": "/ielts/speak/answer?id=4179&test=998877&questionNo=2"},
                submit_step(2, f"{REC_BASE}/ieltsRecord_1796700050000.mp3", 998877),
                {"type": "advance", "ms": 1000},
                {"type": "replaceState", "url": "/ielts/speak/answer?id=4179&test=998877&questionNo=3"},
                submit_step(3, f"{REC_BASE}/ieltsRecord_1796700105000.mp3", 998877),
                {"type": "advance", "ms": 1000},
                {"type": "replaceState", "url": "/ielts/speak/answer?id=4179&test=998877&questionNo=4"},
                submit_step(4, f"{REC_BASE}/ieltsRecord_1796700180000.mp3", 998877),
                {"type": "advance", "ms": 1000},
                {"type": "replaceState", "url": "/ielts/speak/answer?id=4179&test=998877&questionNo=1"},
                submit_step(1, f"{REC_BASE}/ieltsRecord_1796700255000.mp3", 998877),
                {"type": "advance", "ms": 1000},
            ],
        })

        assert len(result["autoCaptures"]) == 5
        for idx, item in enumerate(result["autoCaptures"]):
            msg = item["message"]
            assert msg["source_fingerprint"] == expected_fp, f"dispatch {idx} fingerprint mismatch"
            assert msg["bridge_telemetry"]["trigger_source"] == "network:speaking_submit"

        assert "test=998877" in result["autoCaptures"][0]["message"]["payload"]["source_url"]

        final_payload = result["autoCaptures"][-1]["message"]["payload"]
        submitted_by_code = {
            e["request_body"]["childQuestionCode"]: e["request_body"]["recordingUrl"]
            for e in final_payload["pinned_cache"] + final_payload["network_cache"]
            if "submitoralanswer" in e["url"].lower()
            and e.get("body", {}).get("status") == 0
            and (e.get("request_body") or {}).get("recordingUrl", "").startswith("https://")
        }
        assert set(submitted_by_code.keys()) == {f"ielts--c16_ky_t1_p1__{i}" for i in range(1, 5)}
        assert submitted_by_code["ielts--c16_ky_t1_p1__1"].endswith("ieltsRecord_1796700255000.mp3")

    def test_unified_fingerprint_across_answer_my_tab_and_revisit_days_later(self) -> None:
        rec_ms = 1796700000000
        expected_fp = "koolearn:speaking:q:4179"
        three_days_later_ms = rec_ms + 3 * 86400 * 1000

        # Passive ?tab=my revisit with studentList must NOT auto-save ghost rows; manual capture remains full & uses the same stable FP.
        my_tab_res = run_speaking_timeline({
            "pageUrl": "https://liuxue.koolearn.com/ielts/speak/4179.html",
            "startMs": three_days_later_ms,
            "nextData": _cam16_part1_next_data("highScore"),
            "steps": [
                {"type": "replaceState", "url": "/ielts/speak/4179.html?tab=my"},
                _student_list_step("ielts--c16_ky_t1_p1", "ielts--c16_ky_t1_p1__1", f"{REC_BASE}/ieltsRecord_1796700000000.mp3", rec_ms),
                {"type": "advance", "ms": 1000},
                {"type": "capture", "name": "my_tab_manual"},
            ],
        })
        assert len(my_tab_res["autoCaptures"]) == 0
        cap = my_tab_res["captures"]["my_tab_manual"]
        assert cap["source_fingerprint"] == expected_fp
        speaking_list = cap["dom"]["next_data_speaking_list"]
        assert isinstance(speaking_list, list) and len(speaking_list) == 4
        assert speaking_list[0]["question"]["listenUrl"] == [f"{PROMPT_BASE}/p1_q1.mp3"]

        new_day_res = run_speaking_timeline({
            "pageUrl": "https://liuxue.koolearn.com/ielts/speak/answer?id=4179",
            "startMs": three_days_later_ms,
            "steps": [
                _submit_oral_step("ielts--c16_ky_t1_p1__1", f"{REC_BASE}/ieltsRecord_1796959200000.mp3", data=999999),
                {"type": "advance", "ms": 1000},
            ],
        })
        assert len(new_day_res["autoCaptures"]) == 1
        assert new_day_res["autoCaptures"][0]["message"]["source_fingerprint"] == expected_fp

    def test_part2_serial_number_null_fallback_and_array_listen_url(self) -> None:
        base_ms = 1796700400000
        p2_next_data = {
            "page": "/ielts/speak/[id]", "query": {"id": "4180.html", "type": "part2", "tab": "my"},
            "props": {"pageProps": {
                "questionName": "旅游景点", "type": "part2",
                "questionInfoList": [{
                    "questionInfo": {
                        "id": 4180, "labelId": 1081, "type": "part2",
                        "parentQuestionCode": "ielts--c16_ky_t1_p2", "serialNumber": None,
                        "ieltsName": "剑16 Test 1 Part 2", "questionName": "旅游景点", "questionType": "oral",
                        "question": {
                            "stem": "<strong>Describe a tourist attraction you enjoyed visiting.</strong> <br> "
                            "<br>You should say: <br>what this tourist attraction is",
                            "listenUrl": [f"{PROMPT_BASE}/p2_cue.mp3"],
                            "model_answer_url": "https://example.invalid/chuguo/ielts/sample_p2.mp3",
                            "recording_time": {"time": "120", "type": 1},
                        },
                    },
                    "freeQuestion": True,
                }],
            }},
        }
        result = run_speaking_timeline({
            "pageUrl": "https://liuxue.koolearn.com/ielts/speak/4180.html?type=part2&tab=my",
            "startMs": base_ms,
            "nextData": p2_next_data,
            "steps": [
                _student_list_step(
                    "ielts--c16_ky_t1_p2", "ielts--c16_ky_t1_p2", f"{REC_BASE}/ieltsRecord_1796700400000.mp3", base_ms, 108400,
                    70022
                ),
                {"type": "advance", "ms": 1000},
                {"type": "capture", "name": "p2_manual"},
            ],
        })
        assert len(result["autoCaptures"]) == 0
        cap = result["captures"]["p2_manual"]
        assert cap["source_fingerprint"] == "koolearn:speaking:q:4180"
        sl = cap["dom"]["next_data_speaking_list"]
        assert len(sl) == 1
        assert sl[0]["serialNumber"] == "ielts--c16_ky_t1_p2"
        assert sl[0]["parentQuestionCode"] == "ielts--c16_ky_t1_p2"
        assert sl[0]["question"]["listenUrl"] == [f"{PROMPT_BASE}/p2_cue.mp3"]
        reported = _reported_urls(result)
        assert f"{PROMPT_BASE}/p2_cue.mp3" in reported
        assert f"{REC_BASE}/ieltsRecord_1796700400000.mp3" in reported
        assert "https://example.invalid/chuguo/ielts/sample_p2.mp3" not in reported

    def test_seasonal_part23_preserves_two_question_datas_and_dual_result_ids(self) -> None:
        base_ms = 1796700700000
        expected_fp = "koolearn:speaking:part23:1353"
        fixture = json.loads((FIXTURES_DIR / "koolearn_speaking_seasonal_part23.json").read_text("utf-8"))

        result = run_speaking_timeline({
            "pageUrl": "https://liuxue.koolearn.com/ielts/speak/answer?id=1353&type=part23",
            "startMs": base_ms,
            "steps": [
                _fetch(f"{API_BASE}/label/orderQuestionList?parentLabelId=1353", fixture["pinned_cache"][0]["body"]),
                _fetch(f"{API_BASE}/question/getQuestionData?id=8001", fixture["pinned_cache"][1]["body"], method="POST"),
                _fetch(f"{API_BASE}/question/getQuestionData?id=8002", fixture["pinned_cache"][2]["body"], method="POST"),
                _fetch(
                    f"{API_BASE}/study/submitOralAnswer",
                    {"status": 0, "data": 88101},
                    method="POST",
                    req=fixture["network_cache"][0]["request_body"],
                ),
                {"type": "replaceState", "url": "/ielts/speak/answer?id=1353&type=part23&test=88101"},
                {"type": "advance", "ms": 1000},
                {"type": "replaceState", "url": "/ielts/speak/answer?id=1353&type=part23&questionNo=2&test=88101"},
                _fetch(
                    f"{API_BASE}/study/submitOralAnswer",
                    {"status": 0, "data": 88102},
                    method="POST",
                    req=fixture["network_cache"][2]["request_body"],
                ),
                {"type": "replaceState", "url": "/ielts/speak/answer?id=1353&type=part23&questionNo=2&test=88101&test2=88102"},
                {"type": "advance", "ms": 1000},
            ],
        })

        assert [c["message"]["source_fingerprint"] for c in result["autoCaptures"]] == [expected_fp, expected_fp]
        final_payload = result["autoCaptures"][-1]["message"]["payload"]
        all_urls = [e["url"] for e in final_payload["pinned_cache"] + final_payload["network_cache"]]
        for expected in ("orderQuestionList?parentLabelId=1353", "getQuestionData?id=8001", "getQuestionData?id=8002"):
            assert any(expected in u for u in all_urls)

        reported = _reported_urls(result)
        assert {
            f"{PROMPT_BASE}/season_a_p2.mp3", f"{PROMPT_BASE}/season_a_p3_q1.mp3",
            f"{REC_BASE}/ieltsRecord_1796700700000.mp3", f"{REC_BASE}/ieltsRecord_1796700750000.mp3",
        }.issubset(reported)

    def test_speaking_media_filter_blocks_stranger_and_teacher_recording_wall_leaks(self) -> None:
        high_score_html = f"""
        <html><head><title>剑16 Test 1 Part 1</title></head><body>
          <div class="style_question-header__abc"><audio class="prompt-audio" src="{PROMPT_BASE}/p1_q1.mp3"></audio></div>
          <div class="style_recorded__def">
            <audio class="blob-audio" src="blob:https://liuxue.koolearn.com/local-blob-id"></audio>
            <audio class="user-https-audio" src="{REC_BASE}/ieltsRecord_1796700000000.mp3"></audio>
          </div>
          <div class="style_record-list__xyz">
            <audio class="teacher-audio" src="https://example.invalid/yd/imfile/teacher/teacher_demo_1.mp3"></audio>
            <audio class="stranger-audio" src="https://example.invalid/recording-wall/stranger_wall_1.mp3"></audio>
          </div>
        </body></html>
        """
        result = run_speaking_timeline({
            "pageUrl": "https://liuxue.koolearn.com/ielts/speak/4179.html?tab=highScore",
            "startMs": 1796700000000,
            "html": high_score_html,
            "nextData": _cam16_part1_next_data("highScore"),
            "resourceEntries": [
                {"name": "https://example.invalid/recording-wall/stranger_resource_timing.mp3", "initiatorType": "audio", "startTime": 100},
                {
                    "name": "https://example.invalid/yd/imfile/teacher/teacher_resource_timing.mp3",
                    "initiatorType": "audio",
                    "startTime": 120,
                },
            ],
            "steps": [
                {"type": "playAudioSelector", "selector": ".teacher-audio"},
                {"type": "playAudioSelector", "selector": ".stranger-audio"},
                {"type": "newAudio", "url": "https://example.invalid/recording-wall/stranger_new_audio.mp3", "play": True},
                {"type": "advance", "ms": 800},
                {"type": "capture", "name": "high_score"},
            ],
        })

        combined = _reported_urls(result) | set(result["captures"]["high_score"]["dom"]["observed_audio_urls"])
        assert f"{PROMPT_BASE}/p1_q1.mp3" in combined
        assert f"{REC_BASE}/ieltsRecord_1796700000000.mp3" in combined
        for leaked in ("yd/imfile/teacher/", "stranger_wall_1.mp3", "stranger_resource_timing.mp3",
                       "stranger_new_audio.mp3", "blob:", "/chuguo/ielts/sample_"):
            assert not any(leaked in u for u in combined), f"Leaked forbidden audio: {leaked} in {combined}"
        assert result["autoCaptures"] == []

    def test_get_answer_by_result_id_triggers_speaking_result_with_unified_fingerprint(self) -> None:
        rec_ms = 1796700000000
        result = run_speaking_timeline({
            "pageUrl": "https://liuxue.koolearn.com/ielts/speak/answer?id=4179&test=998877",
            "startMs": rec_ms + 2 * 86400 * 1000,
            "steps": [
                _fetch(f"{API_BASE}/question/getQuestionData?id=4179", _cam16_part1_question_data(), method="POST"),
                _get_answer_step(998877, "ielts--c16_ky_t1_p1__1", f"{REC_BASE}/ieltsRecord_1796700000000.mp3"),
                {"type": "advance", "ms": 1000},
            ],
        })
        assert len(result["autoCaptures"]) == 1
        msg = result["autoCaptures"][0]["message"]
        assert msg["source_fingerprint"] == "koolearn:speaking:q:4179"
        assert msg["bridge_telemetry"]["trigger_source"] == "network:speaking_result"

    def test_speaking_fixtures_are_sanitized_and_well_formed(self) -> None:
        for name in (
            "koolearn_speaking_cam16_part1_answer.json", "koolearn_speaking_cam16_part1_my_records.json",
            "koolearn_speaking_cam16_part2.json", "koolearn_speaking_seasonal_part23.json",
        ):
            raw = (FIXTURES_DIR / name).read_text("utf-8")
            assert "cookie" not in raw.lower() and "authorization" not in raw.lower()
            data = json.loads(raw)
            assert data["skill_hint"] == "speaking"
            assert data["source_fingerprint"].startswith("koolearn:speaking:")
            assert data["source_url"].startswith("https://liuxue.koolearn.com/ielts/speak/")

    def test_part1_to_part23_transition_isolates_previous_topic_recordings_and_questions(self) -> None:
        day1_ms = 1796700000000
        day2_ms = day1_ms + 2 * 86400 * 1000
        p23_fixture = json.loads((FIXTURES_DIR / "koolearn_speaking_seasonal_part23.json").read_text("utf-8"))

        result = run_speaking_timeline({
            "pageUrl": "https://liuxue.koolearn.com/ielts/speak/answer?id=4179",
            "startMs": day1_ms,
            "steps": [
                _fetch(f"{API_BASE}/question/getQuestionData?id=4179", _cam16_part1_question_data(), method="POST"),
                _submit_oral_step("ielts--c16_ky_t1_p1__1", f"{REC_BASE}/ieltsRecord_1796700000000.mp3",
                                  labelId=1081, parentQuestionCode="ielts--c16_ky_t1_p1", recordingTimeConsuming=30020,
                                  **{"from": "oral_answer"}),
                {"type": "replaceState", "url": "/ielts/speak/answer?id=4179&test=998877"},
                {"type": "advance", "ms": 1000},
                {"type": "setClock", "ms": day2_ms},
                {"type": "pushState", "url": "/ielts/speak/answer?id=1353&type=part23"},
                _fetch(f"{API_BASE}/label/orderQuestionList?parentLabelId=1353", p23_fixture["pinned_cache"][0]["body"]),
                _fetch(f"{API_BASE}/question/getQuestionData?id=8001", p23_fixture["pinned_cache"][1]["body"], method="POST"),
                _fetch(f"{API_BASE}/question/getQuestionData?id=8002", p23_fixture["pinned_cache"][2]["body"], method="POST"),
                {"type": "advance", "ms": 1200},
                {"type": "capture", "name": "topic_b_browse_only"},
            ],
        })

        assert len(result["autoCaptures"]) == 1
        assert result["autoCaptures"][0]["message"]["source_fingerprint"] == "koolearn:speaking:q:4179"
        cap_b = result["captures"]["topic_b_browse_only"]
        assert cap_b["source_fingerprint"] == "koolearn:speaking:part23:1353"
        assert cap_b["bridge_telemetry"]["completeness_tier"] == 0
        req_keys = {e["url"]: e.get("request_passage_key") for e in cap_b["network_cache"]}
        # Topic B network_cache is strictly isolated from Topic A's submitOralAnswer!
        assert f"{API_BASE}/study/submitOralAnswer" not in req_keys
        assert req_keys.get(f"{API_BASE}/question/getQuestionData?id=8001") == "speak:1353"

    def test_older_getanswer_never_overwrites_newer_rerecord_signature(self) -> None:
        result = run_speaking_timeline({
            "pageUrl": "https://liuxue.koolearn.com/ielts/speak/answer?id=4179",
            "startMs": 1796700000000,
            "steps": [
                _fetch(f"{API_BASE}/question/getQuestionData?id=4179", _cam16_part1_question_data(), method="POST"),
                _submit_oral_step("ielts--c16_ky_t1_p1__1", f"{REC_BASE}/ieltsRecord_1796700200000.mp3",
                                  parentQuestionCode="ielts--c16_ky_t1_p1", recordingTimeConsuming=29000, **{"from": "oral_answer"}),
                {"type": "advance", "ms": 1000},
                _get_answer_step(998877, "ielts--c16_ky_t1_p1__1", f"{REC_BASE}/ieltsRecord_1796700000000.mp3"),
                {"type": "advance", "ms": 1000},
            ],
        })
        assert len(result["autoCaptures"]) == 1

    def test_student_list_picks_newest_by_url_timestamp_when_create_time_missing(self) -> None:
        older_ms = 1796700000000
        newer_ms = older_ms + 86400 * 1000
        older_url = f"{REC_BASE}/ieltsRecord_{older_ms}.mp3"
        newer_url = f"{REC_BASE}/ieltsRecord_{newer_ms}.mp3"
        result = run_speaking_timeline({
            "pageUrl": "https://liuxue.koolearn.com/ielts/speak/4179.html?tab=my",
            "startMs": newer_ms + 3600 * 1000,
            "nextData": _cam16_part1_next_data("my"),
            "steps": [
                _fetch(
                    f"{API_BASE}/recordingWall/studentList?labelId=1081&parentQuestionCode=ielts--c16_ky_t1_p1"
                    "&childQuestionCode=ielts--c16_ky_t1_p1__1&pageSize=20&pageNo=1",
                    {"status": 0, "data": {"totalCount": 2, "resultList": [
                        {"id": 70011, "recordingUrl": older_url, "recordingTime": 30000, "userType": 0},
                        {"id": 70012, "recordingUrl": newer_url, "recordingTime": 29500, "userType": 0},
                    ]}},
                ),
                {"type": "advance", "ms": 1000},
                {"type": "capture", "name": "student_list_manual"},
            ],
        })
        # Passive ?tab=my studentList stays silent for auto-capture; manual capture extracts stable FP and caches newest recording.
        assert len(result["autoCaptures"]) == 0
        cap = result["captures"]["student_list_manual"]
        assert cap["source_fingerprint"] == "koolearn:speaking:q:4179"
        assert any(newer_url in json.dumps(e) for e in cap["network_cache"])


def _extract_purifier_css_and_observer_js() -> tuple[str, str]:
    src = PURIFIER_SWIFT.read_text(encoding="utf-8")
    css_m = 'public static let focusCSS: String = #"""\n'
    cs = src.index(css_m) + len(css_m)
    focus_css = src[cs : src.index('\n"""#', cs)]
    obs_fn = src.index("public static func makeObserverUserScript(initiallyEnabled: Bool) -> WKUserScript {")
    os_ = src.index('#"""\n', obs_fn) + len('#"""\n')
    observer_js = src[os_ : src.index('\n        """#', os_)].replace("__INITIAL_ENABLED__", "true")
    return focus_css, observer_js


PURIFIER_OBSERVER_PROBE_JS = r"""
const vm = require("vm");
const observerSource = process.argv[1];

function makeEl(tagName, { id = "", className = "", text = "", attrs = {} } = {}) {
  return {
    nodeType: 1,
    tagName: tagName.toUpperCase(),
    id,
    className,
    _text: text,
    children: [],
    parentElement: null,
    isConnected: true,
    attributes: { ...attrs },
    get childElementCount() {
      return this.children.length;
    },
    get textContent() {
      if (this.children.length === 0) return this._text;
      return this._text + this.children.map((c) => c.textContent).join("");
    },
    getAttribute(k) {
      if (k === "class") return this.className;
      if (k === "id") return this.id;
      return k in this.attributes ? this.attributes[k] : null;
    },
    setAttribute(k, v) {
      this.attributes[k] = String(v);
    },
    removeAttribute(k) {
      delete this.attributes[k];
    },
    hasAttribute(k) {
      return k in this.attributes;
    },
    appendChild(child) {
      child.parentElement = this;
      this.children.push(child);
      return child;
    },
    matches(sel) {
      return matchesSelectorList(this, sel);
    },
    closest(sel) {
      for (let cur = this; cur; cur = cur.parentElement) {
        if (matchesSelectorList(cur, sel)) return cur;
      }
      return null;
    },
    querySelectorAll(sel) {
      const out = [];
      (function walk(node) {
        for (const ch of node.children) {
          if (matchesSelectorList(ch, sel)) out.push(ch);
          walk(ch);
        }
      })(this);
      return out;
    },
    querySelector(sel) {
      return this.querySelectorAll(sel)[0] || null;
    },
  };
}

function matchCompound(el, compound) {
  let rest = compound.trim();
  if (!rest || !el || el.nodeType !== 1) return false;
  const tag = rest.match(/^([a-zA-Z0-9]+)/);
  if (tag) {
    if (el.tagName !== tag[1].toUpperCase()) return false;
    rest = rest.slice(tag[0].length);
  }
  while (rest.length > 0) {
    let m;
    if ((m = rest.match(/^#([a-zA-Z0-9_-]+)/))) {
      if (el.id !== m[1]) return false;
    } else if ((m = rest.match(/^\.([a-zA-Z0-9_-]+)/))) {
      if (!(el.className || "").split(/\s+/).includes(m[1])) return false;
    } else if ((m = rest.match(/^\[([a-zA-Z0-9_-]+)\*=["']([^"']*)["']\]/))) {
      if (!String(el.getAttribute(m[1]) || "").includes(m[2])) return false;
    } else if ((m = rest.match(/^\[([a-zA-Z0-9_-]+)\^=["']([^"']*)["']\]/))) {
      if (!String(el.getAttribute(m[1]) || "").startsWith(m[2])) return false;
    } else if ((m = rest.match(/^\[([a-zA-Z0-9_-]+)=["']([^"']*)["']\]/))) {
      if (String(el.getAttribute(m[1]) || "") !== m[2]) return false;
    } else if ((m = rest.match(/^:not\(([^)]+)\)/))) {
      if (matchCompound(el, m[1])) return false;
    } else {
      return false;
    }
    rest = rest.slice(m[0].length);
  }
  return true;
}

function tokenizeComplex(sel) {
  const tokens = [];
  const s = sel.trim();
  let i = 0;
  while (i < s.length) {
    if (/\s/.test(s[i])) {
      while (i < s.length && /\s/.test(s[i])) i += 1;
      if (i < s.length && ">~+".includes(s[i])) {
        tokens.push(s[i++]);
        while (i < s.length && /\s/.test(s[i])) i += 1;
      } else if (tokens.length > 0) {
        tokens.push(" ");
      }
      continue;
    }
    if (">~+".includes(s[i])) {
      tokens.push(s[i++]);
      while (i < s.length && /\s/.test(s[i])) i += 1;
      continue;
    }
    const start = i;
    let br = 0;
    let pa = 0;
    while (i < s.length) {
      const ch = s[i];
      if (ch === "[") {
        br++;
      } else if (ch === "]") {
        br = Math.max(0, br - 1);
      } else if (ch === "(") {
        pa++;
      } else if (ch === ")") {
        pa = Math.max(0, pa - 1);
      } else if (br === 0 && pa === 0 && (/\s/.test(ch) || ">~+".includes(ch))) {
        break;
      }
      i++;
    }
    tokens.push(s.slice(start, i));
  }
  return tokens;
}

function matchComplex(el, sel) {
  const tokens = tokenizeComplex(sel);
  if (!tokens.length) return false;
  function matchAt(node, idx) {
    if (!node || !matchCompound(node, tokens[idx])) return false;
    if (idx === 0) return true;
    const comb = tokens[idx - 1];
    if (comb === ">") return matchAt(node.parentElement, idx - 2);
    if (comb === " ") {
      for (let c = node.parentElement; c; c = c.parentElement) {
        if (matchAt(c, idx - 2)) return true;
      }
      return false;
    }
    if (comb === "~") {
      const p = node.parentElement;
      if (!p) return false;
      for (let k = p.children.indexOf(node) - 1; k >= 0; k--) {
        if (matchAt(p.children[k], idx - 2)) return true;
      }
    }
    return false;
  }
  return matchAt(el, tokens.length - 1);
}

function matchesSelectorList(el, list) {
  return String(list)
    .split(",")
    .map((s) => s.trim())
    .filter(Boolean)
    .some((s) => matchComplex(el, s));
}

const body = makeEl("body");
const nextRoot = body.appendChild(makeEl("div", { id: "__next" }));
const header = nextRoot.appendChild(
  makeEl("div", { className: "style_header-wrap__Wdsd5 practice-home-header" })
);
const courseNavLi = header
  .appendChild(makeEl("div", { className: "style_nav-menu-wrap__IrPGm" }))
  .appendChild(makeEl("ul"))
  .appendChild(makeEl("li"));
courseNavLi.appendChild(makeEl("a", { className: "style_nav-label__pUm6N", text: "课程" }));
const contentWrap = nextRoot.appendChild(makeEl("div", { className: "style_content-wrap__wEcq9" }));
const speakWrap = contentWrap
  .appendChild(makeEl("div", { className: "style_speak__M4_rb" }))
  .appendChild(makeEl("div", { className: "style_speak-wrap__Ss8oo" }));
speakWrap
  .appendChild(makeEl("div", { className: "style_speak-main__K_P52" }))
  .appendChild(makeEl("div", { className: "style_speak-main-top__XS4VS", text: "C16-T1-P3 旅游景点" }));
const vipUpsellBtn = speakWrap
  .appendChild(makeEl("div", { className: "style_speak-sider___PPFv" }))
  .appendChild(makeEl("a", { className: "style_vip-btn__abc", text: "开通VIP" }));
const speakFooter = contentWrap.appendChild(makeEl("div", { className: "style_footer__uSAkM" }));
const speakFooterWrap = speakFooter.appendChild(
  makeEl("div", { className: "style_footer-warp__EbCPD" })
);
const pagerUl = speakFooterWrap.appendChild(makeEl("ul"));
const pagerButtons = Array.from({ length: 6 }, (_, i) =>
  pagerUl.appendChild(
    makeEl("li", { className: i === 0 ? "style_active__Ovuuj" : "", text: String(i + 1) })
  )
);
const protectedFooterProbeBtn = speakFooterWrap.appendChild(makeEl("button", { text: "立即领取" }));
const globalFooterUpsell = nextRoot
  .appendChild(makeEl("div", { id: "footer", className: "style_footer-warp__F2XBv" }))
  .appendChild(makeEl("a", { text: "新东方雅思Pro" }));
const docEl = {
  classList: {
    _set: new Set(["ielts-wb-pure"]),
    toggle(c, f) {
      if (f) this._set.add(c);
      else this._set.delete(c);
    },
    contains(c) {
      return this._set.has(c);
    },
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
  location: {
    href: "https://liuxue.koolearn.com/ielts/speak/4181.html",
    hostname: "liuxue.koolearn.com",
    pathname: "/ielts/speak/4181.html",
  },
  document: {
    readyState: "complete",
    visibilityState: "visible",
    documentElement: docEl,
    body,
    querySelectorAll: (s) => body.querySelectorAll(s),
    querySelector: (s) => body.querySelector(s),
    addEventListener: () => {},
  },
  __ieltsWorkbenchDomObserver: {
    subscribeBodySubtree: () => {},
    unsubscribeBodySubtree: () => {},
  },
  addEventListener: () => {},
};
sandbox.window = sandbox;
sandbox.globalThis = sandbox;
vm.createContext(sandbox);
vm.runInContext(observerSource, sandbox);
const attr = (el) => el.getAttribute("data-ielts-wb-clutter");
const pureOnState = {
  pureClassOn: docEl.classList.contains("ielts-wb-pure"),
  speakFooterClutter: attr(speakFooter),
  speakFooterWrapClutter: attr(speakFooterWrap),
  pagerUlClutter: attr(pagerUl),
  pagerBtnClutters: pagerButtons.map(attr),
  protectedFooterProbeClutter: attr(protectedFooterProbeBtn),
  courseNavClutter: attr(courseNavLi),
  vipUpsellClutter: attr(vipUpsellBtn),
  globalFooterUpsellClutter: attr(globalFooterUpsell),
};
sandbox.__ieltsWorkbenchSetPureMode(false);
process.stdout.write(
  JSON.stringify({ pureOnState, pureOffClass: docEl.classList.contains("ielts-wb-pure") })
);
"""


class TestSpeakingPurifierSubQuestionSwitcher:
    def test_focus_css_docks_speaking_subquestion_switcher_bar_and_reserves_bottom_padding(self) -> None:
        focus_css, _ = _extract_purifier_css_and_observer_js()

        assert 'html.ielts-wb-pure #footer,\nhtml.ielts-wb-pure #footer[class*="style_footer-warp__"]' in focus_css
        assert not re.search(r'html\.ielts-wb-pure\s+\[class\*="style_footer-warp__"\]\s*\{[^}]*display\s*:\s*none', focus_css, re.DOTALL)

        dock_match = re.search(
            r'html\.ielts-wb-pure\s+\[class\*="style_speak__"\]\s*~\s*\[class\*="style_footer__"\][^{]*\{([^}]*)\}',
            focus_css,
            re.DOTALL,
        )
        assert dock_match is not None
        for prop in (r"position\s*:\s*fixed\s*!important", r"bottom\s*:\s*0\s*!important", r"left\s*:\s*0\s*!important",
                     r"right\s*:\s*0\s*!important", r"display\s*:\s*block\s*!important",
                     r"visibility\s*:\s*visible\s*!important", r"pointer-events\s*:\s*auto\s*!important"):
            assert re.search(prop, dock_match.group(1))

        speak_match = re.search(r'html\.ielts-wb-pure\s+\[class\*="style_speak__"\]\s*\{([^}]*)\}', focus_css, re.DOTALL)
        assert speak_match is not None
        pad = re.search(r"padding-bottom\s*:\s*(\d+)px\s*!important", speak_match.group(1))
        assert pad is not None and int(pad.group(1)) >= 80

        active_btn = re.search(
            r'\[class\*="style_footer-warp__"\]\s+ul\s+li\[class\*="style_active__"\][^{]*\{([^}]*)\}',
            focus_css,
            re.DOTALL,
        )
        assert active_btn is not None
        assert "var(--accent)" in active_btn.group(1)
        assert "#007aff" not in focus_css.lower()

        for sel in (
            '[class*="style_speak-sider__"]',
            '[class*="style_sider-app-qrcode__"]',
            '[class*="style_isTeacher-vip__"]',
            '[class*="style_advert__"]',
        ):
            assert sel in focus_css

    def test_observer_script_protects_speaking_subquestion_switcher_while_tagging_clutter(self) -> None:
        _, observer_js = _extract_purifier_css_and_observer_js()
        proc = subprocess.run(
            ["node", "-e", PURIFIER_OBSERVER_PROBE_JS, observer_js],
            cwd=str(REPO_ROOT), capture_output=True, text=True, timeout=15, check=True,
        )
        out = json.loads(proc.stdout)
        state = out["pureOnState"]
        assert state["pureClassOn"] is True and out["pureOffClass"] is False
        assert state["speakFooterClutter"] is None
        assert state["speakFooterWrapClutter"] is None
        assert state["pagerUlClutter"] is None
        assert state["pagerBtnClutters"] == [None] * 6 and state["protectedFooterProbeClutter"] is None
        assert state["courseNavClutter"] == "1"
        assert state["vipUpsellClutter"] == "1"
        assert state["globalFooterUpsellClutter"] == "1"


class TestKoolearnPurifierAlignmentAndPalette:
    def test_focus_css_defines_apple_minimal_tokens_and_zero_off_palette_brand_hexes(self) -> None:
        uncommented = strip_css_comments(_extract_purifier_css_and_observer_js()[0])
        assert uncommented.count("{") == uncommented.count("}") and uncommented.count("{") > 50

        token_block = re.search(r"html\.ielts-wb-pure\s*\{([^}]*)\}", uncommented, re.DOTALL)
        assert token_block is not None
        for expected in (
            "color-scheme: light;", "--ink: #181818;", "--ink-2: #6A6A6A;", "--canvas: #FFFFFF;",
            "--surface: #F5F5F7;", "--hairline: #E8E8ED;", "--accent: #0071E3;",
            "--page-w-narrow: min(960px, calc(100% - 48px));", "--page-w-wide: min(1160px, calc(100% - 48px));",
        ):
            assert expected in token_block.group(1), f"Missing expected purifier token: {expected}"

        lowered = uncommented.lower()
        for bad_hex in ("#007aff", "#6766dd", "#5c5cc7", "#897ae3", "#e31837", "#347efa",
                        "#10b3b8", "#ff7415", "#9c5314", "#3c00bb", "#4c91ff", "#4c88ff"):
            assert bad_hex not in lowered, f"Off-palette brand color {bad_hex} leaked into focusCSS"

    def test_speaking_detail_flush_alignment_and_residual_purple_scrub(self) -> None:
        uncommented = strip_css_comments(_extract_purifier_css_and_observer_js()[0])
        for pat in (
            r'html\.ielts-wb-pure\s+\[class\*="style_speak__"\]\s*\{[^}]*width:\s*var\(--page-w-narrow\)\s*!important',
            r'\[class\*="style_speak-main__"\]\s+\[class\*="style_title__"\]\s*\{[^}]*padding:\s*16px 0\s*!important',
            r'\[class\*="style_speak-main__"\]\s+\[class\*="style_stem__"\]\s*\{[^}]*padding:\s*24px 0\s*!important',
            r'\[class\*="style_answer-frame__"\]\s+\[class\*="style_answer-frame-nav__"\]\s+a\s*\{[^}]*margin:\s*0\s*!important',
            r'\[class\*="style_speak-main__"\]\s+\[class\*="style_record-list__"\]\s+\[class\*="style_item__"\]\s*\{[^}]*margin:\s*0\s*!important',
            r'\[class\*="style_footer__"\]\s+\[class\*="style_footer-warp__"\]\s+ul\s*\{[^}]*width:\s*var\(--page-w-narrow\)\s*!important',
            r'html\.ielts-wb-pure\s+\[class\*="style_contral__"\]\s*\{[^}]*background:\s*var\(--accent\)\s*!important',
            r'\[class\*="style_progress__"\]\s+\[class\*="style_pass__"\]\s+a\s*\{[^}]*background:\s*var\(--accent\)\s*!important',
            r'\[class\*="style_operate__"\]\[class\*="style_isDown__"\]::after,\s*html\.ielts-wb-pure\s+\[class\*="style_speak-main__"\]\s+\[class\*="style_Operate__"\]::after\s*\{[^}]*transform:\s*rotate\(180deg\)\s*!important',
            r'\[class\*="style_Operate__"\]\[class\*="style_isDown__"\]::after\s*\{[^}]*transform:\s*rotate\(0deg\)\s*!important',
            r'\[class\*="style_record-list__"\]\s+\[class\*="style_audio__"\]\s+\[class\*="style_play__"\]:hover::after,\s*html\.ielts-wb-pure\s+\[class\*="style_speak-main__"\]\s+\[class\*="style_record-list__"\]\s+\[class\*="style_audio__"\]\s+\[class\*="style_pause__"\]::after\s*\{[^}]*filter:\s*brightness\(0\)\s+saturate\(100%\)',
            r'\[class\*="style_audio__"\]\[class\*="style_isPause__"\]\s+\[class\*="style_progress__"\]\s+a[^}]*background:\s*var\(--accent\)\s*!important',
            r'\[class\*="style_speak-main__"\]\s+\[class\*="style_star__"\]\s*\{[^}]*background:\s*var\(--surface\)\s*!important',
            r'\[class\*="style_question-header-bar__"\]\s+\[class\*="style_back-view__"\]:hover\s+\[class\*="style_back-icon__"\]',
        ):
            assert re.search(pat, uncommented, re.DOTALL), f"Missing CSS rule: {pat}"

        stem_card = re.search(
            r'\[class\*="style_speak-main__"\]\s+\[class\*="style_stem-content__"\]\s*\{([^}]*)\}',
            uncommented,
            re.DOTALL,
        )
        assert stem_card is not None
        for prop in ("width: 100% !important", "background: var(--surface) !important", "border-radius: 12px !important"):
            assert prop in stem_card.group(1)

        operate = re.search(
            r'\[class\*="style_speak-main__"\]\s+\[class\*="style_stem-audio__"\]\s+\[class\*="style_operate__"\],\s*html\.ielts-wb-pure\s+\[class\*="style_speak-main__"\]\s+\[class\*="style_Operate__"\]\s*\{([^}]*)\}',
            uncommented, re.DOTALL,
        )
        assert operate is not None
        assert "background-image: none !important" in operate.group(1)
        assert "color: var(--ink-2) !important" in operate.group(1)

    def test_cross_subpage_container_unification_and_collision_guards(self) -> None:
        uncommented = strip_css_comments(_extract_purifier_css_and_observer_js()[0])
        for sel in (
            'html.ielts-wb-pure [class*="style_home-wrapper__"]', 'html.ielts-wb-pure [class*="List_wrapper__"]',
            'html.ielts-wb-pure [class*="style_speak__"]', 'html.ielts-wb-pure [class*="style_footer__"] [class*="style_footer-warp__"] ul',
            'html.ielts-wb-pure [class*="style_write__"]', 'html.ielts-wb-pure [class*="style_content-area__"]',
            'html.ielts-wb-pure [class*="style_title-num__"] > [class*="style_title-num-list__"]',
            'html.ielts-wb-pure [class*="style_title-num__"] > [class*="style_title-num-con__"]',
            'html.ielts-wb-pure [class*="style_audio-warp-w__"]', 'html.ielts-wb-pure [class*="Result_wrap__"]',
            'html.ielts-wb-pure #__next > [class*="style_answer-warp__"]',
        ):
            assert sel in uncommented

        for pat in (
            r'\[class\*="style_search-table-head__"\]\s+\[class\*="style_head-wrap__"\]\s*\{[^}]*margin:\s*0\s*!important',
            r'\[data-ielts-wb-empty-left="1"\]\s*\+\s*\[class\*="style_result-stem__"\]\s*\{[^}]*max-width:\s*none\s*!important',
            r'\[class\*="style_answer-frame__"\]\s+\[class\*="style_answer-warp__"\]\s*\{[^}]*background:\s*var\(--canvas\)\s*!important',
            r'\[class\*="style_main-wrap__"\]\s+\[class\*="style_audio-warp__"\]\s+\[class\*="style_progress__"\]\s*\{[^}]*background:\s*transparent\s*!important',
        ):
            assert re.search(pat, uncommented, re.DOTALL)

    def test_purifier_css_never_hides_bridge_critical_dom_nodes(self) -> None:
        uncommented = strip_css_comments(_extract_purifier_css_and_observer_js()[0])
        protected_tokens = (
            "style_stem-question__", "style_stem-content__", "style_stem-audio__", "style_record-list__",
            "style_text-warp__", "style_my-answer-list__", "style_answer-con__", "style_result-stem__",
            "style_title-num-place__", "style_title-num__", "style_speak-main__", "style_write-main__",
            "dxlogin", "geetest",
        )
        for selector_block, body in re.findall(r"([^{}]+)\{([^{}]*)\}", uncommented):
            if not re.search(r"\b(?:display\s*:\s*none|visibility\s*:\s*hidden)\b", body):
                continue
            for sel in selector_block.split(","):
                sel_clean = sel.strip()
                if "::before" in sel_clean or "::after" in sel_clean:
                    continue
                sel_without_not = re.sub(r":not\([^)]*\)", "", sel_clean)
                for token in protected_tokens:
                    assert token not in sel_without_not, f"Bridge-critical selector `{token}` hidden by `{sel_clean}`"

    def test_purifier_blocks_all_koolearn_ai_correction_entries_without_hiding_practice_controls(self) -> None:
        focus_css, observer_js = _extract_purifier_css_and_observer_js()
        uncommented = strip_css_comments(focus_css)

        for required_hidden_sel in (
            '[class*="WriteScoreTextView_"]',
            '[class*="WriteScoreModal_"]',
            '[class*="UserCorrectTicketsModal_"]',
            '[class*="WritingButton_btn-start__"]',
            '[class*="WritingButton_btn-ai-correcting__"]',
            '[class*="WritingButton_btn-ai-failed__"]',
            '[class*="WritingButton_btn-teacher-correcting__"]',
            '[class*="WritingButton_btn-buy__"]',
            '[class*="WritingButton_count-badge__"]',
            '[class*="WritingButton_writing-analysis__"]',
            '[class*="Question_pigai-tips__"]',
            '[class*="style_writing-btn__"][class*="style_isAiCorrect__"]',
            '[class*="style_correct-btn-wrap__"]',
            '[class*="style_correctBtn__"]',
            '[class*="style_remaining__"]',
            '[class*="style_correct-fail__"]',
            '[class*="style_answer-search__"]:has([class*="style_correct-status-btn__"])',
            'a[href*="/ielts/write/score"]',
            'html.ielts-wb-pure [class*="style_write__"] [class*="style_title-action__"]',
            'html.ielts-wb-pure [class*="Result_wrap__"]:not([class*="Result_paper-wrap__"]) [class*="Result_writing-btn__"]:not([class*="Result_teacher__"]) [class*="Result_btn-left__"]',
        ):
            assert required_hidden_sel in uncommented, f"Missing AI-correction block selector in focusCSS: {required_hidden_sel}"

        assert "WriteScoreTextView_score-text__" not in uncommented

        probe_js = r"""
const vm = require("vm");
const observerSource = process.argv[1];

function makeEl(tagName, { id = "", className = "", text = "", attrs = {} } = {}) {
  return {
    nodeType: 1,
    tagName: tagName.toUpperCase(),
    id,
    className,
    _text: text,
    children: [],
    parentElement: null,
    isConnected: true,
    attributes: { ...attrs },
    get childElementCount() { return this.children.length; },
    get textContent() {
      if (this.children.length === 0) return this._text;
      return this._text + this.children.map((c) => c.textContent).join("");
    },
    getAttribute(k) {
      if (k === "class") return this.className;
      if (k === "id") return this.id;
      return k in this.attributes ? this.attributes[k] : null;
    },
    setAttribute(k, v) { this.attributes[k] = String(v); },
    removeAttribute(k) { delete this.attributes[k]; },
    hasAttribute(k) { return k in this.attributes; },
    appendChild(child) { child.parentElement = this; this.children.push(child); return child; },
    matches(sel) { return matchesSelectorList(this, sel); },
    closest(sel) {
      for (let cur = this; cur; cur = cur.parentElement) {
        if (matchesSelectorList(cur, sel)) return cur;
      }
      return null;
    },
    querySelectorAll(sel) {
      const out = [];
      (function walk(node) {
        for (const ch of node.children) {
          if (matchesSelectorList(ch, sel)) out.push(ch);
          walk(ch);
        }
      })(this);
      return out;
    },
    querySelector(sel) { return this.querySelectorAll(sel)[0] || null; },
  };
}

function matchCompound(el, compound) {
  let rest = compound.trim();
  if (!rest || !el || el.nodeType !== 1) return false;
  const tag = rest.match(/^([a-zA-Z0-9]+)/);
  if (tag) {
    if (el.tagName !== tag[1].toUpperCase()) return false;
    rest = rest.slice(tag[0].length);
  }
  while (rest.length > 0) {
    let m;
    if ((m = rest.match(/^#([a-zA-Z0-9_-]+)/))) {
      if (el.id !== m[1]) return false;
    } else if ((m = rest.match(/^\.([a-zA-Z0-9_-]+)/))) {
      if (!(el.className || "").split(/\s+/).includes(m[1])) return false;
    } else if ((m = rest.match(/^\[([a-zA-Z0-9_-]+)\*=["']([^"']*)["']\]/))) {
      if (!String(el.getAttribute(m[1]) || "").includes(m[2])) return false;
    } else if ((m = rest.match(/^\[([a-zA-Z0-9_-]+)\^=["']([^"']*)["']\]/))) {
      if (!String(el.getAttribute(m[1]) || "").startsWith(m[2])) return false;
    } else if ((m = rest.match(/^\[([a-zA-Z0-9_-]+)=["']([^"']*)["']\]/))) {
      if (String(el.getAttribute(m[1]) || "") !== m[2]) return false;
    } else if ((m = rest.match(/^:not\(([^)]+)\)/))) {
      if (matchCompound(el, m[1])) return false;
    } else {
      return false;
    }
    rest = rest.slice(m[0].length);
  }
  return true;
}

function tokenizeComplex(sel) {
  const tokens = [];
  const s = sel.trim();
  let i = 0;
  while (i < s.length) {
    if (/\s/.test(s[i])) {
      while (i < s.length && /\s/.test(s[i])) i += 1;
      if (i < s.length && ">~+".includes(s[i])) {
        tokens.push(s[i++]);
        while (i < s.length && /\s/.test(s[i])) i += 1;
      } else if (tokens.length > 0) {
        tokens.push(" ");
      }
      continue;
    }
    if (">~+".includes(s[i])) {
      tokens.push(s[i++]);
      while (i < s.length && /\s/.test(s[i])) i += 1;
      continue;
    }
    const start = i;
    let br = 0, pa = 0;
    while (i < s.length) {
      const ch = s[i];
      if (ch === "[") br++;
      else if (ch === "]") br = Math.max(0, br - 1);
      else if (ch === "(") pa++;
      else if (ch === ")") pa = Math.max(0, pa - 1);
      else if (br === 0 && pa === 0 && (/\s/.test(ch) || ">~+".includes(ch))) break;
      i++;
    }
    tokens.push(s.slice(start, i));
  }
  return tokens;
}

function matchComplex(el, sel) {
  const tokens = tokenizeComplex(sel);
  if (!tokens.length) return false;
  function matchAt(node, idx) {
    if (!node || !matchCompound(node, tokens[idx])) return false;
    if (idx === 0) return true;
    const comb = tokens[idx - 1];
    if (comb === ">") return matchAt(node.parentElement, idx - 2);
    if (comb === " ") {
      for (let c = node.parentElement; c; c = c.parentElement) {
        if (matchAt(c, idx - 2)) return true;
      }
      return false;
    }
    if (comb === "~") {
      const p = node.parentElement;
      if (!p) return false;
      for (let k = p.children.indexOf(node) - 1; k >= 0; k--) {
        if (matchAt(p.children[k], idx - 2)) return true;
      }
    }
    return false;
  }
  return matchAt(el, tokens.length - 1);
}

function matchesSelectorList(el, list) {
  return String(list).split(",").map((s) => s.trim()).filter(Boolean).some((s) => matchComplex(el, s));
}

const body = makeEl("body");
const nextRoot = body.appendChild(makeEl("div", { id: "__next" }));
const writeRoot = nextRoot.appendChild(makeEl("div", { className: "style_write__EyfCK" }));

// 1. Writing detail "我的作答" header (exact screenshot structure)
const myAnswerList = writeRoot.appendChild(makeEl("div", { className: "style_my-answer-list__nHX8f" }));
const myAnswerTitle = myAnswerList.appendChild(makeEl("div", { className: "style_my-answer-title__f3qCx" }));
const myAnswerLeft = myAnswerTitle.appendChild(makeEl("div", { className: "style_my-answer-title-left__vD3X2", text: "单词数：264 使用时长：00:40:35" }));
const writeScoreEntry = myAnswerTitle.appendChild(makeEl("div", { className: "WriteScoreTextView_score__SeUNC" }));
writeScoreEntry.appendChild(makeEl("span", { className: "WriteScoreTextView_score-text__KPwTY", text: "AI批改" }));
const genericRenamedAiEntry = myAnswerTitle.appendChild(makeEl("div", { className: "FutureWidget_entry__abc", text: "AI批改" }));
const essayBox = myAnswerList.appendChild(makeEl("div", { className: "style_answer__fzpIT" }))
  .appendChild(makeEl("div", { className: "style_text-box__bFgRO", text: "As we know, modern advertisements always emphasize creativity." }));

// 2. Mock result WritingButton (keep 查看高分范文, hide 立即批改 + badge)
const mockWritingBtnGroup = nextRoot.appendChild(makeEl("div", { className: "WritingButton_writing-btn__KJ78r" }));
const mockStartCorrectBtn = mockWritingBtnGroup.appendChild(makeEl("span", { className: "WritingButton_btn-start__b9vfn", text: "立即批改" }));
const mockCountBadge = mockStartCorrectBtn.appendChild(makeEl("i", { className: "WritingButton_count-badge__AG3mc", text: "你有批改次数可使用" }));
const mockViewEssayBtn = mockWritingBtnGroup.appendChild(makeEl("span", { text: "查看高分范文" }));

// 3. Mock result Result_writing-btn (keep 查看高分范文, hide 查看AI批改报告)
const resultWrap = nextRoot.appendChild(makeEl("div", { className: "Result_wrap__Tv5WE" }));
const resultWritingBtnGroup = resultWrap.appendChild(makeEl("p", { className: "Result_writing-btn__YGaDg" }));
const resultAiReportBtn = resultWritingBtnGroup.appendChild(makeEl("span", { className: "Result_btn-left__r1J7M", text: "查看AI批改报告" }));
const resultEssayBtn = resultWritingBtnGroup.appendChild(makeEl("span", { className: "Result_btn-right__q0Kv2", text: "查看高分范文" }));

// 4. Mock analysis/write title-action & isAiCorrect buttons
const titleAction = writeRoot.appendChild(makeEl("div", { className: "style_title-action__Z4nPh" }));
const analysisAiBtn = titleAction.appendChild(makeEl("div", { className: "WritingButton_writing-btn__KJ78r WritingButton_writing-analysis__edtl1" }));
analysisAiBtn.appendChild(makeEl("span", { className: "WritingButton_btn-ai-correcting__ncueO", text: "AI批改中" }));
const analysisReportBtns = writeRoot.appendChild(makeEl("p", { className: "style_writing-btn__TOk39 style_isAiCorrect__dw7JK" }));
analysisReportBtns.appendChild(makeEl("span", { text: "查看Task1 AI报告" }));

// 5. Old mock list pigai-tips badge
const mockWritingLi = nextRoot.appendChild(makeEl("li", { text: "Writing 已作答" }));
const pigaiTips = mockWritingLi.appendChild(makeEl("span", { className: "Question_pigai-tips__ZcrUU" }));

// 6. WriteRecord search bar + item button vs Sentence search bar
const writeRecordSearch = nextRoot.appendChild(makeEl("div", { className: "style_answer-search__QRIuc" }));
writeRecordSearch.appendChild(makeEl("div", { className: "style_correct-status-btn__ZZOeA", text: "批改成功" }));
const remainingBtn = writeRecordSearch.appendChild(makeEl("div", { className: "style_remaining__e1NKZ", text: "剩余评分0次" }));
const sentenceSearch = nextRoot.appendChild(makeEl("div", { className: "style_answer-search__QRIuc" }));
sentenceSearch.appendChild(makeEl("div", { className: "style_other-filter__abc", text: "全部来源" }));

const writeRecordItem = nextRoot.appendChild(makeEl("div", { className: "style_question-item__vu759" }));
const writeRecordAiWrap = writeRecordItem.appendChild(makeEl("div", { className: "style_correct-btn-wrap__R5pIA" }));
writeRecordAiWrap.appendChild(makeEl("div", { className: "style_liuxue-button__gwSPX style_correctBtn__znJQm", text: "AI批改" }));
const writeRecordMyAnswerBtn = writeRecordItem.appendChild(makeEl("div", { className: "style_liuxue-button__gwSPX", text: "我的作答" }));

// 7. Direct buy link, custom WriteScoreModal + mask backdrop, and protected stem text
const buyLink = nextRoot.appendChild(makeEl("a", { attrs: { href: "/ielts/write/score/buy" }, text: "立即体验" }));
const modalPortal = body.appendChild(makeEl("div"));
const modalMask = modalPortal.appendChild(makeEl("div", { className: "style_modal-mask__LYUsF" }));
const modalWrap = modalPortal.appendChild(makeEl("div", { className: "style_modal-wrap__2122E" }));
modalWrap.appendChild(makeEl("div", { className: "WriteScoreModal_score-modal__Zr5LY", text: "什么是AI批改" }));
const protectedStem = writeRoot.appendChild(makeEl("div", { className: "style_stem-question__MOsUV" }));
const protectedStemLink = protectedStem.appendChild(makeEl("a", { text: "AI批改" }));

const docEl = {
  classList: {
    _set: new Set(["ielts-wb-pure"]),
    toggle(c, f) { if (f) this._set.add(c); else this._set.delete(c); },
    contains(c) { return this._set.has(c); },
  },
};
const sandbox = {
  URL, console,
  setTimeout(fn) { fn(); return 1; }, clearTimeout() {},
  location: { href: "https://liuxue.koolearn.com/ielts/write/4194.html?tab=my", hostname: "liuxue.koolearn.com", pathname: "/ielts/write/4194.html" },
  document: {
    readyState: "complete", visibilityState: "visible", documentElement: docEl, body,
    querySelectorAll: (s) => body.querySelectorAll(s), querySelector: (s) => body.querySelector(s), addEventListener: () => {},
  },
  __ieltsWorkbenchDomObserver: { subscribeBodySubtree: () => {}, unsubscribeBodySubtree: () => {} },
  addEventListener: () => {},
};
sandbox.window = sandbox;
sandbox.globalThis = sandbox;
vm.createContext(sandbox);
vm.runInContext(observerSource, sandbox);

const attr = (el) => el.getAttribute("data-ielts-wb-clutter");
process.stdout.write(JSON.stringify({
  myAnswerTitle: attr(myAnswerTitle),
  myAnswerLeft: attr(myAnswerLeft),
  writeScoreEntry: attr(writeScoreEntry),
  genericRenamedAiEntry: attr(genericRenamedAiEntry),
  essayBox: attr(essayBox),
  mockWritingBtnGroup: attr(mockWritingBtnGroup),
  mockStartCorrectBtn: attr(mockStartCorrectBtn),
  mockCountBadge: attr(mockCountBadge),
  mockViewEssayBtn: attr(mockViewEssayBtn),
  resultWritingBtnGroup: attr(resultWritingBtnGroup),
  resultAiReportBtn: attr(resultAiReportBtn),
  resultEssayBtn: attr(resultEssayBtn),
  titleAction: attr(titleAction),
  analysisAiBtn: attr(analysisAiBtn),
  analysisReportBtns: attr(analysisReportBtns),
  mockWritingLi: attr(mockWritingLi),
  pigaiTips: attr(pigaiTips),
  writeRecordSearch: attr(writeRecordSearch),
  remainingBtn: attr(remainingBtn),
  sentenceSearch: attr(sentenceSearch),
  writeRecordItem: attr(writeRecordItem),
  writeRecordAiWrap: attr(writeRecordAiWrap),
  writeRecordMyAnswerBtn: attr(writeRecordMyAnswerBtn),
  buyLink: attr(buyLink),
  modalWrap: attr(modalWrap),
  modalMask: attr(modalMask),
  protectedStem: attr(protectedStem),
  protectedStemLink: attr(protectedStemLink),
}));
"""
        proc = subprocess.run(
            ["node", "-e", probe_js, observer_js],
            cwd=str(REPO_ROOT), capture_output=True, text=True, timeout=15, check=True,
        )
        res = json.loads(proc.stdout)

        for hidden_key in (
            "writeScoreEntry", "genericRenamedAiEntry",
            "mockStartCorrectBtn", "mockCountBadge", "resultAiReportBtn",
            "titleAction", "analysisAiBtn", "analysisReportBtns",
            "pigaiTips", "writeRecordSearch", "remainingBtn", "writeRecordAiWrap",
            "buyLink", "modalWrap", "modalMask",
        ):
            assert res[hidden_key] == "1", f"Expected `{hidden_key}` to be tagged as clutter, got {res[hidden_key]!r}"

        for preserved_key in (
            "myAnswerTitle", "myAnswerLeft", "essayBox",
            "mockWritingBtnGroup", "mockViewEssayBtn",
            "resultWritingBtnGroup", "resultEssayBtn",
            "mockWritingLi", "sentenceSearch",
            "writeRecordItem", "writeRecordMyAnswerBtn",
            "protectedStem", "protectedStemLink",
        ):
            assert res[preserved_key] is None, f"Expected `{preserved_key}` to stay visible, got {res[preserved_key]!r}"


class TestSpeakingCrossFingerprintDedup:
    def test_merged_graded_session_blocks_stale_my_record_ghost_and_logs_audio_dedup(self, tmp_path: Path) -> None:
        db_path = tmp_path / "speaking_cross_fp_dedup.db"
        init_db(db_path, timeout=15.0)

        audio_rel_paths = [
            "audio/q1_prompt.mp3", "audio/q2_prompt.mp3", "audio/q3_prompt.mp3", "audio/q4_prompt.mp3",
            "audio/u1_1207.mp3", "audio/u2_1208.mp3", "audio/u3_1208.mp3", "audio/u4_1208.mp3",
            "audio/p2_backfill.mp3", "audio/multi_a.mp3", "audio/multi_b.mp3",
        ]
        for rel in audio_rel_paths:
            create_attachment(db_path, rel, b"ID3\x03\x00\x00\x00\x00\x00\x0fDUMMYMP3DATA")

        swift_src = f"""
import Foundation
import IELTSData
import IELTSWeb
import IELTSViews

@main
struct SpeakingCrossFingerprintDedupHarness {{
    @MainActor
    static func waitUntil(timeoutMs: Int = 3000, _ predicate: () -> Bool) async {{
        let deadline = Date().addingTimeInterval(Double(timeoutMs) / 1000.0)
        while !predicate() && Date() < deadline {{
            try? await Task.sleep(nanoseconds: 15_000_000)
        }}
    }}

    @MainActor
    static func main() async throws {{
        let db = try DatabaseManager(path: {json.dumps(str(db_path))})
        let recorder = ObservabilityRecorder(
            database: db, sessionId: "sess-speaking-dedup", flushBatchSize: 100, flushIntervalSeconds: 60.0
        )

        let q1Url = "https://daxue-cos.koocdn.com/chuguo/website//2026/12/08/ieltsRecord_1796713700243.mp3"
        let q2Url = "https://daxue-cos.koocdn.com/chuguo/website//2026/12/09/ieltsRecord_1796780508433.mp3"
        let q3Url = "https://daxue-cos.koocdn.com/chuguo/website//2026/12/09/ieltsRecord_1796780587872.mp3"
        let q4Url = "https://daxue-cos.koocdn.com/chuguo/website//2026/12/09/ieltsRecord_1796780654004.mp3"

        let mergedSessionDraft = CapturedSpeakingDraft(
            topicTitle: "剑16 Test 1 Part 1 一起工作/学习的人",
            partScope: "part1",
            practicedDate: "2026-12-08",
            questions: [
                CapturedSpeakingQuestionDraft(
                    part: 1, turnOrder: 1, sourceQuestionKey: "ielts--c16_ky_t1_p1__1",
                    examinerQuestion: "Who do you spend most of your time studying with?",
                    questionAudioUrl: "https://daxue-oss.koocdn.com/q1.mp3",
                    questionAudioLocalPath: "attachments/audio/q1_prompt.mp3",
                    userAudioUrl: q1Url, userAudioLocalPath: "attachments/audio/u1_1207.mp3",
                    userAudioDurationSec: 30.02
                ),
                CapturedSpeakingQuestionDraft(
                    part: 1, turnOrder: 2, sourceQuestionKey: "ielts--c16_ky_t1_p1__2",
                    examinerQuestion: "What kinds of things do you study with other people?",
                    questionAudioUrl: "https://daxue-oss.koocdn.com/q2.mp3",
                    questionAudioLocalPath: "attachments/audio/q2_prompt.mp3",
                    userAudioUrl: q2Url, userAudioLocalPath: "attachments/audio/u2_1208.mp3",
                    userAudioDurationSec: 30.04
                ),
                CapturedSpeakingQuestionDraft(
                    part: 1, turnOrder: 3, sourceQuestionKey: "ielts--c16_ky_t1_p1__3",
                    examinerQuestion: "Are there times when you study better by yourself?",
                    questionAudioUrl: "https://daxue-oss.koocdn.com/q3.mp3",
                    questionAudioLocalPath: "attachments/audio/q3_prompt.mp3",
                    userAudioUrl: q3Url, userAudioLocalPath: "attachments/audio/u3_1208.mp3",
                    userAudioDurationSec: 29.44
                ),
                CapturedSpeakingQuestionDraft(
                    part: 1, turnOrder: 4, sourceQuestionKey: "ielts--c16_ky_t1_p1__4",
                    examinerQuestion: "Is it important to like the people you study with?",
                    questionAudioUrl: "https://daxue-oss.koocdn.com/q4.mp3",
                    questionAudioLocalPath: "attachments/audio/q4_prompt.mp3",
                    userAudioUrl: q4Url, userAudioLocalPath: "attachments/audio/u4_1208.mp3",
                    userAudioDurationSec: 30.04
                ),
            ],
            captureFingerprint: "koolearn:speaking:q:4179:2026-12-08",
            sourceUrl: "https://liuxue.koolearn.com/ielts/speak/4179.html?tab=my"
        )
        let session1Id = try db.saveSpeakingCapture(mergedSessionDraft)
        let reviewJSON = {json.dumps(json.dumps({
            "status": "graded",
            "band_overall": 5.0,
            "fc_score": 5,
            "lr_score": 5,
            "gra_score": 5,
            "p_score": 6,
            "review": {"schema_version": 1, "executive_diagnosis": "Graded summary"},
            "turns": [
                {
                    "source_question_key": "ielts--c16_ky_t1_p1__1",
                    "user_transcript": "I spend most of my time studying myself.",
                    "analysis": {"schema_version": 1, "summary": "Q1 graded feedback"},
                },
                {
                    "source_question_key": "ielts--c16_ky_t1_p1__2",
                    "user_transcript": "I study math with classmates.",
                    "analysis": {"schema_version": 1, "summary": "Q2 graded feedback"},
                },
            ],
        }))}
        let reviewUpdate = try JSONDecoder().decode(SpeakingSessionReviewUpdate.self, from: Data(reviewJSON.utf8))
        _ = try db.updateSpeakingReview(sessionId: session1Id, update: reviewUpdate)

        recorder.recordCaptureRun(ObsCaptureRunDraft(
            runId: "run-historical-1207",
            sourceUrl: "https://liuxue.koolearn.com/ielts/speak/4179.html?tab=my",
            pageKind: "speaking",
            captureFingerprint: "koolearn:speaking:q:4179:2026-12-07",
            outcome: .skippedDuplicate,
            richnessBefore: 180,
            richnessAfter: 180,
            metaJSON: "{{\\"skip_reason\\":\\"already_persisted\\"}}"
        ))
        _ = await recorder.flushNow()

        let staleMyRecordDraft = CapturedSpeakingDraft(
            topicTitle: "剑16 Test 1 Part 1",
            partScope: "part1",
            practicedDate: "2026-12-07",
            questions: [
                CapturedSpeakingQuestionDraft(
                    part: 1, turnOrder: 1, sourceQuestionKey: "ielts--c16_ky_t1_p1__1",
                    examinerQuestion: "Who do you spend most of your time studying with?",
                    questionAudioUrl: "https://daxue-oss.koocdn.com/q1.mp3",
                    userAudioUrl: q1Url, userAudioDurationSec: 30.04
                ),
                CapturedSpeakingQuestionDraft(
                    part: 1, turnOrder: 2, sourceQuestionKey: "ielts--c16_ky_t1_p1__2",
                    examinerQuestion: "What kinds of things do you study with other people?",
                    questionAudioUrl: "https://daxue-oss.koocdn.com/q2.mp3"
                ),
                CapturedSpeakingQuestionDraft(
                    part: 1, turnOrder: 3, sourceQuestionKey: "ielts--c16_ky_t1_p1__3",
                    examinerQuestion: "Are there times when you study better by yourself?",
                    questionAudioUrl: "https://daxue-oss.koocdn.com/q3.mp3"
                ),
                CapturedSpeakingQuestionDraft(
                    part: 1, turnOrder: 4, sourceQuestionKey: "ielts--c16_ky_t1_p1__4",
                    examinerQuestion: "Is it important to like the people you study with?",
                    questionAudioUrl: "https://daxue-oss.koocdn.com/q4.mp3"
                ),
            ],
            captureFingerprint: "koolearn:speaking:q:4179:2026-12-07",
            sourceUrl: "https://liuxue.koolearn.com/ielts/speak/4179.html?tab=my"
        )

        let staleRichness = try db.fetchPersistedCaptureRichness(
            forFingerprint: staleMyRecordDraft.captureFingerprint,
            fallbackDraft: .speaking(staleMyRecordDraft)
        )
        precondition(staleRichness != nil, "Expected persisted match for stale 12-07 draft")
        precondition(
            staleRichness?.dedupMatchKind == .canonicalKey
                || staleRichness?.dedupMatchKind == .exactFingerprint
                || staleRichness?.dedupMatchKind == .authoritativeAlias
                || staleRichness?.dedupMatchKind == .speakingAudioFallback,
            "Unexpected match kind: \\(String(describing: staleRichness?.dedupMatchKind))"
        )
        precondition(staleRichness?.matchedRecordId == session1Id,
                     "Expected matchedRecordId == \\(session1Id)")
        precondition(staleRichness?.matchedFingerprint == "koolearn:speaking:q:4179:2026-12-08",
                     "Expected matchedFingerprint to point to merged 12-08 session")
        precondition(staleRichness?.speakingFallbackNeedsCacheBackfill == false,
                     "Cached local user audio must not request backfill")
        precondition(
            PracticeStudioView.shouldPresentAgainstPersisted(
                staleRichness, draft: .speaking(staleMyRecordDraft), attachmentStore: db.attachmentStore
            ) == false,
            "Stale 12-07 my_record draft must NOT pass shouldPresentAgainstPersisted"
        )

        var savedToastCount = 0
        var lastSavedTitle = ""
        var saveFailCount = 0
        let coord = PracticeAutoCaptureCoordinator()
        coord.configure(
            webController: nil,
            databaseManager: db,
            observabilityRecorder: recorder,
            isActive: true,
            isPresentingSheet: false,
            onPresentDraft: {{ _, _, _ in }},
            onSpeakingAutoSaved: {{ title, _, _, _, _ in
                savedToastCount += 1
                lastSavedTitle = title
            }},
            onSpeakingAutoSaveFailed: {{ _ in saveFailCount += 1 }}
        )
        coord.handleAutoCaptureDetected(
            draft: .speaking(staleMyRecordDraft),
            fingerprint: staleMyRecordDraft.captureFingerprint,
            runContext: CaptureRunContext(
                runId: "run-stale-1207",
                sourceUrl: staleMyRecordDraft.sourceUrl,
                pageKind: "speaking",
                captureFingerprint: staleMyRecordDraft.captureFingerprint,
                triggerSource: "network:speaking_my_record",
                completenessTier: 3
            )
        )
        try? await Task.sleep(nanoseconds: 250_000_000)
        _ = await recorder.flushNow()

        precondition(savedToastCount == 0, "Stale my_record must NEVER fire onSpeakingAutoSaved toast, got \\(savedToastCount)")
        precondition(saveFailCount == 0, "Unexpected speaking auto-save failure")
        let countAfterStale = try db.fetchSpeakingSessions().count
        precondition(countAfterStale == 1, "Ghost 12-07 session must NOT be inserted")

        var urlDriftDraft = staleMyRecordDraft
        urlDriftDraft.questions[0].userAudioUrl =
            "http://daxue-cos.koocdn.com/chuguo/website/2026/12/08/ieltsRecord_1796713700243.mp3?sign=tmp&t=999"
        let driftRichness = try db.fetchPersistedCaptureRichness(
            forFingerprint: urlDriftDraft.captureFingerprint,
            fallbackDraft: .speaking(urlDriftDraft)
        )
        precondition(driftRichness?.matchedRecordId == session1Id, "URL drift must still match session 1")
        precondition(
            PracticeStudioView.shouldPresentAgainstPersisted(
                driftRichness, draft: .speaking(urlDriftDraft), attachmentStore: db.attachmentStore
            ) == false,
            "URL drift variant must NOT trigger auto-save"
        )
        let manualMergedId = try db.saveSpeakingCapture(urlDriftDraft)
        precondition(manualMergedId == session1Id, "Manual save of stale draft must merge onto \\(session1Id), got \\(manualMergedId)")
        let countAfterManual = try db.fetchSpeakingSessions().count
        precondition(countAfterManual == 1, "Manual save of stale draft must not create ghost session")
        let s1After = try db.fetchSpeakingSession(id: session1Id)!
        precondition(s1After.status == .graded && s1After.bandOverall == 5.0 && s1After.practicedDate == "2026-12-08",
                     "Graded session metadata must remain intact")
        let s1TurnsAfter = try db.fetchSpeakingTurns(sessionId: session1Id)
        precondition(s1TurnsAfter.count == 4 && s1TurnsAfter.filter(\\.hasUserAudio).count == 4,
                     "All 4 recorded turns must remain intact")
        precondition(s1TurnsAfter[0].decodedAnalysis?.summary == "Q1 graded feedback" && s1TurnsAfter[0].userTranscript.contains("studying myself"),
                     "URL drift merge must NOT wipe Q1 graded feedback/transcript")

        let newDayDraft = CapturedSpeakingDraft(
            topicTitle: "剑16 Test 1 Part 1",
            partScope: "part1",
            practicedDate: "2026-12-10",
            questions: [
                CapturedSpeakingQuestionDraft(
                    part: 1, turnOrder: 1, sourceQuestionKey: "ielts--c16_ky_t1_p1__1",
                    examinerQuestion: "Who do you spend most of your time studying with?",
                    questionAudioUrl: "https://daxue-oss.koocdn.com/q1.mp3",
                    userAudioUrl: "https://daxue-cos.koocdn.com/chuguo/website//2026/12/10/ieltsRecord_1796959200000.mp3",
                    userAudioDurationSec: 28.5
                ),
            ],
            captureFingerprint: "koolearn:speaking:q:4179:2026-12-10",
            sourceUrl: "https://liuxue.koolearn.com/ielts/speak/answer/?id=4179&test=999001"
        )
        let newDayRichness = try db.fetchPersistedCaptureRichness(
            forFingerprint: newDayDraft.captureFingerprint,
            fallbackDraft: .speaking(newDayDraft)
        )
        precondition(
            PracticeStudioView.shouldPresentAgainstPersisted(
                newDayRichness, draft: .speaking(newDayDraft), attachmentStore: db.attachmentStore
            ) == true,
            "Brand-new recording on graded entity 4179 must pass shouldPresentAgainstPersisted for retake"
        )
        coord.handleAutoCaptureDetected(
            draft: .speaking(newDayDraft),
            fingerprint: newDayDraft.captureFingerprint,
            runContext: CaptureRunContext(
                runId: "run-new-day-1210",
                sourceUrl: newDayDraft.sourceUrl,
                pageKind: "speaking",
                captureFingerprint: newDayDraft.captureFingerprint,
                triggerSource: "network:speaking_submit",
                completenessTier: 3
            )
        )
        await waitUntil {{ savedToastCount == 1 }}
        _ = await recorder.flushNow()
        precondition(savedToastCount == 1 && !lastSavedTitle.isEmpty, "Genuine new-day recording must save and emit toast")
        let activeAfterNewDay = try db.fetchSpeakingSessions()
        let allAfterNewDay = try db.fetchSpeakingSessions(includeArchived: true)
        precondition(activeAfterNewDay.count == 1, "Retake on same entity must keep strictly 1 active session, got \\(activeAfterNewDay.count)")
        precondition(allAfterNewDay.count == 2, "Prior graded session must be preserved as archived alongside new active session")
        precondition(allAfterNewDay.first(where: {{ $0.id == session1Id }})?.attemptStatus == .archived, "Graded session 1 must be archived")

        let mixedDraft = CapturedSpeakingDraft(
            topicTitle: "剑16 Test 1 Part 1",
            partScope: "part1",
            practicedDate: "2026-12-11",
            questions: [
                CapturedSpeakingQuestionDraft(
                    part: 1, turnOrder: 1, sourceQuestionKey: "ielts--c16_ky_t1_p1__1",
                    examinerQuestion: "Who do you spend most of your time studying with?",
                    userAudioUrl: q1Url, userAudioDurationSec: 30.02
                ),
                CapturedSpeakingQuestionDraft(
                    part: 1, turnOrder: 2, sourceQuestionKey: "ielts--c16_ky_t1_p1__2",
                    examinerQuestion: "What kinds of things do you study with other people?",
                    userAudioUrl: "https://daxue-cos.koocdn.com/chuguo/website//2026/12/11/ieltsRecord_1797045600000.mp3",
                    userAudioDurationSec: 27.0
                ),
            ],
            captureFingerprint: "koolearn:speaking:q:4179:2026-12-11",
            sourceUrl: "https://liuxue.koolearn.com/ielts/speak/answer/?id=4179&test=999002"
        )
        let mixedId = try db.saveSpeakingCapture(mixedDraft)
        precondition(mixedId != session1Id, "Mixed draft must not overwrite archived graded session 1")
        let s1TurnsAfterMixed = try db.fetchSpeakingTurns(sessionId: session1Id)
        precondition(s1TurnsAfterMixed[1].decodedAnalysis?.summary == "Q2 graded feedback", "Session 1 Q2 graded feedback must stay intact")

        let p2Url = "https://daxue-cos.koocdn.com/chuguo/website//2026/12/09/ieltsRecord_1796781172639.mp3"
        let uncachedP2 = CapturedSpeakingDraft(
            topicTitle: "剑16 Test 1 Part 2",
            partScope: "part2",
            practicedDate: "2026-12-08",
            questions: [
                CapturedSpeakingQuestionDraft(
                    part: 2, turnOrder: 1, sourceQuestionKey: "ielts--c16_ky_t1_p2",
                    examinerQuestion: "Describe a tourist attraction.",
                    userAudioUrl: p2Url, userAudioLocalPath: "", userAudioDurationSec: 120.0
                ),
            ],
            captureFingerprint: "koolearn:speaking:q:4180:2026-12-08",
            sourceUrl: "https://liuxue.koolearn.com/ielts/speak/4180.html?tab=my&type=part2"
        )
        let p2SessionId = try db.saveSpeakingCapture(uncachedP2)
        var staleP2Backfill = uncachedP2
        staleP2Backfill.practicedDate = "2026-12-07"
        staleP2Backfill.captureFingerprint = "koolearn:speaking:q:4180:2026-12-07"
        staleP2Backfill.questions[0].userAudioLocalPath = "attachments/audio/p2_backfill.mp3"

        let p2RichnessBefore = try db.fetchPersistedCaptureRichness(
            forFingerprint: staleP2Backfill.captureFingerprint,
            fallbackDraft: .speaking(staleP2Backfill)
        )
        precondition(p2RichnessBefore?.matchedRecordId == p2SessionId, "Uncached P2 must match p2SessionId")
        precondition(p2RichnessBefore?.hasUncachedMedia == true, "Missing local cache must report hasUncachedMedia")
        precondition(
            PracticeStudioView.shouldPresentAgainstPersisted(
                p2RichnessBefore, draft: .speaking(staleP2Backfill), attachmentStore: db.attachmentStore
            ) == true,
            "Uncached session must allow in-place cache backfill"
        )
        let p2MergedId = try db.saveSpeakingCapture(staleP2Backfill)
        precondition(p2MergedId == p2SessionId, "Backfill must merge in-place onto \\(p2SessionId), got \\(p2MergedId)")
        let p2RichnessAfter = try db.fetchPersistedCaptureRichness(
            forFingerprint: staleP2Backfill.captureFingerprint,
            fallbackDraft: .speaking(staleP2Backfill)
        )
        precondition(p2RichnessAfter?.hasUncachedMedia == false,
                     "After cache backfill, richness must report all media cached")
        precondition(
            PracticeStudioView.shouldPresentAgainstPersisted(
                p2RichnessAfter, draft: .speaking(staleP2Backfill), attachmentStore: db.attachmentStore
            ) == false,
            "After cache backfill, revisit must be suppressed"
        )

        let uMultiA = "https://daxue-cos.koocdn.com/chuguo/website//2026/12/01/ieltsRecord_1796100000001.mp3"
        let uMultiB = "https://daxue-cos.koocdn.com/chuguo/website//2026/12/02/ieltsRecord_1796186400002.mp3"
        let m1Id = try db.saveSpeakingCapture(CapturedSpeakingDraft(
            topicTitle: "Multi A", partScope: "part1", practicedDate: "2026-12-01",
            questions: [CapturedSpeakingQuestionDraft(
                part: 1, turnOrder: 1, sourceQuestionKey: "ielts--c17_ky_t1_p1__1",
                examinerQuestion: "Q1?", userAudioUrl: uMultiA, userAudioLocalPath: "attachments/audio/multi_a.mp3"
            )],
            captureFingerprint: "koolearn:speaking:q:5001:2026-12-01",
            sourceUrl: "https://liuxue.koolearn.com/ielts/speak/5001.html?tab=my"
        ))
        let m2Id = try db.saveSpeakingCapture(CapturedSpeakingDraft(
            topicTitle: "Multi B", partScope: "part1", practicedDate: "2026-12-02",
            questions: [CapturedSpeakingQuestionDraft(
                part: 1, turnOrder: 2, sourceQuestionKey: "ielts--c17_ky_t1_p1__2",
                examinerQuestion: "Q2?", userAudioUrl: uMultiB, userAudioLocalPath: "attachments/audio/multi_b.mp3"
            )],
            captureFingerprint: "koolearn:speaking:q:5001:2026-12-02",
            sourceUrl: "https://liuxue.koolearn.com/ielts/speak/5001.html?tab=my"
        ))
        precondition(m1Id == m2Id, "Cross-day turns on same entity 5001 must merge into 1 session")
        let combinedMulti = CapturedSpeakingDraft(
            topicTitle: "Multi Combined", partScope: "part1", practicedDate: "2026-12-05",
            questions: [
                CapturedSpeakingQuestionDraft(
                    part: 1, turnOrder: 1, sourceQuestionKey: "ielts--c17_ky_t1_p1__1",
                    examinerQuestion: "Q1?", userAudioUrl: uMultiA
                ),
                CapturedSpeakingQuestionDraft(
                    part: 1, turnOrder: 2, sourceQuestionKey: "ielts--c17_ky_t1_p1__2",
                    examinerQuestion: "Q2?", userAudioUrl: uMultiB
                ),
            ],
            captureFingerprint: "koolearn:speaking:q:5001:2026-12-05",
            sourceUrl: "https://liuxue.koolearn.com/ielts/speak/5001.html?tab=my"
        )
        let multiRichness = try db.fetchPersistedCaptureRichness(
            forFingerprint: combinedMulti.captureFingerprint,
            fallbackDraft: .speaking(combinedMulti)
        )
        precondition(multiRichness?.matchedRecordId == m1Id,
                     "Cross-day entity revisit must match unified session \\(m1Id)")
        precondition(
            PracticeStudioView.shouldPresentAgainstPersisted(
                multiRichness, draft: .speaking(combinedMulti), attachmentStore: db.attachmentStore
            ) == false,
            "Full cached entity coverage must suppress duplicate save"
        )

        recorder.recordCaptureRun(ObsCaptureRunDraft(
            runId: "run-orphan-history",
            sourceUrl: "https://liuxue.koolearn.com/ielts/speak/6001.html?tab=my",
            pageKind: "speaking",
            captureFingerprint: "koolearn:speaking:q:6001:2026-12-10",
            outcome: .saved,
            richnessBefore: nil,
            richnessAfter: 180
        ))
        _ = await recorder.flushNow()
        let freshAfterHistory = CapturedSpeakingDraft(
            topicTitle: "Fresh 6001", partScope: "part1", practicedDate: "2026-12-10",
            questions: [CapturedSpeakingQuestionDraft(
                part: 1, turnOrder: 1, sourceQuestionKey: "ielts--c18_ky_t1_p1__1",
                examinerQuestion: "Fresh Q1?",
                userAudioUrl: "https://daxue-cos.koocdn.com/chuguo/website//2026/12/10/ieltsRecord_1796959999999.mp3"
            )],
            captureFingerprint: "koolearn:speaking:q:6001:2026-12-10",
            sourceUrl: "https://liuxue.koolearn.com/ielts/speak/6001.html?tab=my"
        )
        let freshRes = await CaptureSheetView.persistAndAuditDraft(
            .speaking(freshAfterHistory),
            databaseManager: db,
            wasUpdatingExisting: false,
            runContext: CaptureRunContext(
                runId: "run-fresh-after-history",
                sourceUrl: freshAfterHistory.sourceUrl,
                pageKind: "speaking",
                captureFingerprint: freshAfterHistory.captureFingerprint,
                triggerSource: "network:speaking_submit",
                completenessTier: 2
            ),
            observabilityRecorder: recorder
        )
        if case .failure(let err) = freshRes {{ preconditionFailure("Fresh save failed: \\(err)") }}
        _ = await recorder.flushNow()
        print("OK:\\(session1Id)")
    }}
}}
"""
        out = compile_and_run_swift(
            tmp_path,
            "speaking_cross_fp_dedup",
            swift_src,
            modules=("IELTSViews", "IELTSWeb", "IELTSData"),
            frameworks=("WebKit", "AppKit", "AVFoundation", "SwiftUI"),
            parse_as_library=True,
            run_timeout=30.0,
        ).strip()
        assert out.startswith("OK:"), out

        conn = open_conn(db_path)
        try:
            rows = {
                row[0]: {
                    "outcome": row[1],
                    "richness_before": row[2],
                    "richness_after": row[3],
                    "meta": json.loads(row[4] or "{}"),
                }
                for row in conn.execute(
                    "SELECT run_id, outcome, richness_before, richness_after, meta_json FROM obs_capture_runs;"
                ).fetchall()
            }
        finally:
            conn.close()

        stale_run = rows["run-stale-1207"]
        assert stale_run["outcome"] == "skipped_duplicate"
        assert stale_run["richness_before"] == 300
        assert stale_run["meta"]["skip_reason"] in ("already_persisted", "already_persisted_audio_match")

        new_day_run = rows["run-new-day-1210"]
        assert new_day_run["outcome"] in ("saved", "upgraded")

        fresh_run = rows["run-fresh-after-history"]
        assert fresh_run["outcome"] == "saved"
        assert fresh_run["richness_before"] is None

