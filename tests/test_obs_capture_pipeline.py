from __future__ import annotations

import json
import re
import sqlite3
from pathlib import Path
from typing import Any

import pytest

from conftest import (
    APP_SOURCES,
    WEBVIEW_SWIFT,
    compile_and_run_swift,
    create_attachment,
    init_db,
    open_conn,
    run_bridge_harness,
    run_cli_json,
)

PRACTICE_VIEW_SWIFT = APP_SOURCES / "Views" / "Practice" / "PracticeStudioView.swift"
CAPTURE_SHEET_SWIFT = APP_SOURCES / "Views" / "Practice" / "CaptureSheetView.swift"


def _run_swift(tmp_path: Path, name: str, source: str, link_views: bool = False) -> str:
    return compile_and_run_swift(
        tmp_path, name, source,
        modules=("IELTSViews", "IELTSWeb", "IELTSData") if link_views else ("IELTSWeb", "IELTSData"),
        frameworks=("WebKit", "AppKit", "AVFoundation", "SwiftUI"),
        parse_as_library=True, run_timeout=30.0,
    )


def _run_telemetry(
    page_url: str,
    page_title: str,
    fetch_responses: dict[str, Any],
    steps: list[dict[str, Any]],
) -> tuple[list[Any], dict[str, Any]]:
    out = run_bridge_harness(
        {
            "pageUrl": page_url, "pageTitle": page_title, "bodyText": "Cambridge 18 Test 2 Listening Result",
            "fetchResponses": fetch_responses, "steps": steps, "enableMediaHandler": False, "enableMutationObserver": False,
        },
        timeout=20.0,
    )
    posted_raw = [r["raw"] if r["raw"] is not None else m["message"] for r, m in zip(
        out["rawAutoCaptureMessages"],
        out["autoCaptureMessages"],
    )]
    return posted_raw, out["manualCapture"]


class TestBridgeTelemetryMetadata:
    def test_auto_capture_envelope_retries_trigger_source_and_diagnostics(self) -> None:
        result_url = "https://liuxue.koolearn.com/chuguoapi/ielts/study/getTestResultInfoByResultId?testResultId=88001"
        question_url = "https://liuxue.koolearn.com/chuguoapi/ielts/question/getQuestionData?id=12345"
        noisy = {f"https://liuxue.koolearn.com/chuguoapi/ielts/question/paper?idx={i}": {"code": 0, "data": {"idx": i}} for i in range(18)}
        fetch_responses = {
            result_url: {
                "code": 0,
                "data": {
                    "testResultId": 88001,
                    "userResultList": [{"childQuestionCode": "Q1", "userAnswer": ["library"], "userResults": ["1"]}],
                },
            },
            question_url: {
                "code": 0,
                "data": {"questionInfo": {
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
                }},
            },
            **noisy,
        }
        fp = "koolearn:listening:result:88001"
        steps = [
            {"type": "fetch", "url": result_url}, {"type": "fetch", "url": question_url}, {"type": "advance", "ms": 1000},
            {"type": "nack", "fingerprint": fp, "status": "incomplete"}, {"type": "advance", "ms": 1500},
            *[{"type": "fetch", "url": u} for u in noisy], {"type": "retry"}, {"type": "advance", "ms": 200},
        ]
        posted_raw, manual_cap = _run_telemetry(
            "https://liuxue.koolearn.com/ielts/listen/result/?id=12345&testResultId=88001",
            "剑桥雅思18 Test 2 Listening Part 1",
            fetch_responses,
            steps,
        )
        assert len(posted_raw) >= 3
        assert isinstance(posted_raw[0], str)
        assert posted_raw[0].startswith('{"source_fingerprint":')
        t0 = json.loads(posted_raw[0])["bridge_telemetry"]
        assert t0["js_retries"] == 0
        assert t0["trigger_source"] in ("network:question_data", "network:objective_result")
        assert t0["completeness_tier"] >= 2 and t0["payload_bytes"] > 100

        t1 = json.loads(posted_raw[1])["bridge_telemetry"]
        assert (t1["js_retries"], t1["trigger_source"]) == (1, "incomplete_retry")

        t_last = json.loads(posted_raw[-1])["bridge_telemetry"]
        assert t_last["trigger_source"] == "manual_retry" and t_last["diagnostics"]["evicted_result_api"] >= 1
        assert manual_cap["bridge_telemetry"]["completeness_tier"] >= 1
        assert manual_cap["bridge_telemetry"]["diagnostics"]["evicted_result_api"] >= 1

    def test_auto_capture_failed_event_carries_trigger_source_and_diagnostics(self) -> None:
        result_url = "https://liuxue.koolearn.com/chuguoapi/ielts/study/getTestResultInfoByResultId?testResultId=99002"
        fp = "koolearn:listening:result:99002"
        steps = [{"type": "fetch", "url": result_url}] + [
            step for ms in (1000, 1200, 2200, 4200) for step in (
                {"type": "advance", "ms": ms},
                {"type": "nack", "fingerprint": fp, "status": "incomplete"},
            )
        ]
        posted_raw, _ = _run_telemetry(
            "https://liuxue.koolearn.com/ielts/listen/result/?id=99002&testResultId=99002", "剑桥雅思18 Test 3 Listening Part 1",
            {result_url: {"code": 0, "data": {"testResultId": 99002, "userResultList": []}}}, steps,
        )
        failures = [m for m in posted_raw if isinstance(m, dict) and m.get("event") == "autoCaptureFailed"]
        assert len(failures) == 1
        fail = failures[0]
        assert fail["reason"] == "incomplete_exhausted"
        assert fail["retries"] == 3
        assert fail["trigger_source"] == "incomplete_retry"
        assert {"js_errors", "trimmed_excerpt", "evicted_result_api"}.issubset(fail["diagnostics"].keys())


class TestCapturePipelineObservabilitySwiftRuntime:
    def test_parser_diagnostics_and_sanitization_and_media_telemetry(self, tmp_path: Path) -> None:
        db_path = tmp_path / "parser_media.db"
        init_db(db_path, timeout=15.0)
        create_attachment(db_path, "audio/cached_p1.mp3", b"ID3\x03\x00\x00\x00\x00\x00\x01")

        swift_code = f"""
import Foundation
import IELTSData
import IELTSWeb

@main
struct ParserAndMediaHarness {{
    static func main() async throws {{
        let inv = KoolearnCaptureParser.parseWithDiagnostics(payloadData: "{{not valid json".data(using: .utf8)!)
        precondition(inv.errorCode == "invalid_json" && !(inv.errorDetail ?? "").isEmpty && inv.parseMs >= 0)
        precondition(inv.diagnostics.contains {{ $0.code == "invalid_json" }})
        if case .snapshot = inv.draft {{ }} else {{ preconditionFailure("Expected .snapshot fallback") }}

        let badRoot = KoolearnCaptureParser.parseWithDiagnostics(payloadData: "[1, 2, 3]".data(using: .utf8)!)
        precondition(badRoot.errorCode == "invalid_json_root")

        let splitObj: [String: Any] = [
            "source_fingerprint": "koolearn:listening:result:77001",
            "bridge_telemetry": [
                "js_retries": 2,
                "trigger_source": "incomplete_retry",
                "completeness_tier": 3,
                "payload_bytes": 4096,
                "diagnostics": ["js_errors": 1, "trimmed_excerpt": 1, "evicted_result_api": 0],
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
                                "testResultProcessVos": [[
                                    "childQuestionCode": "G1",
                                    "userAnswer": "[malformed_json_array]",
                                    "userResults": ["1"],
                                ]]
                            ],
                        ],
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
                                                "validation": ["valid_response": ["value": ["library"]]],
                                            ],
                                        ],
                                        [
                                            "childQuestionCode": "G_UNMATCHED",
                                            "question": [
                                                "stem": "<p>Q2 stem</p>",
                                                "validation": ["valid_response": ["value": ["museum"]]],
                                            ],
                                        ],
                                    ],
                                ]
                            ],
                        ],
                    ],
                ],
            ],
        ]
        let splitData = try JSONSerialization.data(withJSONObject: splitObj)
        let splitRes = KoolearnCaptureParser.parseWithDiagnostics(payloadData: splitData)
        precondition(
            splitRes.errorCode == nil
                && splitRes.bridgeTelemetry?.jsRetries == 2
                && splitRes.bridgeTelemetry?.triggerSource == "incomplete_retry"
        )
        precondition(
            splitRes.bridgeTelemetry?.completenessTier == 3
                && splitRes.bridgeTelemetry?.jsErrors == 1
                && splitRes.bridgeTelemetry?.trimmedExcerptCount == 1
        )
        let diagCodes = Set(splitRes.diagnostics.map(\\.code))
        precondition(diagCodes.contains("dropped_result_group") && diagCodes.contains("malformed_answer_array_json"))

        let sensData = try JSONSerialization.data(withJSONObject: [
            "headers": ["Cookie": "secret_session=abc", "Authorization": "Bearer topsecret"],
            "dom": ["text_excerpt": String(repeating: "A", count: 25_000)],
            "network_cache": [["url": "https://liuxue.koolearn.com/api/keep"]],
        ])
        let san = KoolearnCaptureParser.sanitizeDiagnosticPayloadJSON(from: sensData, maxBytes: 8192)
        precondition(!san.contains("secret_session") && !san.contains("topsecret") && san.contains("[redacted]"))
        precondition(san.utf8.count <= 8192 && san.contains("https://liuxue.koolearn.com/api/keep"))

        let db = try DatabaseManager(path: {json.dumps(str(db_path))})
        let draft = CapturedObjectiveTestDraft(
            skill: .listening,
            testName: "Media Telemetry Test",
            practicedDate: "2026-12-07",
            durationMin: 10,
            rawScore: 1,
            bandScore: nil,
            totalQuestions: 1,
            partBreakdown: ["p1": 1],
            items: [
                CapturedQuestionDraft(
                    qNum: 1, part: 1, questionText: "Q1", userAnswer: "a", correctAnswer: "a", isCorrect: true
                )
            ],
            captureFingerprint: "koolearn:listening:media-tel-1",
            sourceUrl: "https://liuxue.koolearn.com/ielts/listen/result/?id=1",
            materials: [
                PracticeMaterialDraft(
                    part: 1,
                    title: "Part 1",
                    contentBlocks: [ContentBlock(id: "b1", label: "1", text: "Transcript")],
                    audioUrl: "https://chuguo-cos.koocdn.com/cached_p1.mp3",
                    audioLocalPath: "attachments/audio/cached_p1.mp3"
                ),
                PracticeMaterialDraft(
                    part: 2,
                    title: "Part 2",
                    contentBlocks: [ContentBlock(id: "b2", label: "2", text: "Transcript 2")],
                    questionGroups: [
                        QuestionGroup(
                            groupIndex: 0, qStart: 11, qEnd: 15, questionType: "map",
                            imageUrls: ["https://evil.example.com/map.png"]
                        )
                    ],
                    audioUrl: "https://evil.example.com/p2.mp3",
                    audioLocalPath: ""
                ),
            ]
        )
        let outcome = await KoolearnMediaDownloader.cacheMediaIfNeeded(
            for: .objectiveTest(draft), attachmentStore: db.attachmentStore
        )
        precondition(outcome.durationMs >= 0 && outcome.rejectedHostCount == 2 && outcome.failedCount == 0)
        print("OK")
    }}
}}
"""
        assert _run_swift(tmp_path, "parser_media_harness", swift_code).strip() == "OK"

    def test_webview_controller_auto_capture_errors_nav_and_sheet_audit_persistence(self, tmp_path: Path) -> None:
        db_path = tmp_path / "pipeline_e2e.db"
        init_db(db_path, timeout=15.0)
        create_attachment(db_path, "audio/p1_ok.mp3", b"ID3\x03\x00\x00\x00\x00\x00\x01")

        swift_code = f"""
import Foundation
import IELTSData
import IELTSWeb
import IELTSViews

@main
struct PipelineE2EHarness {{
    static func failEvent(fp: String, id: Int, retries: Int, extra: [String: Any] = [:]) -> [String: Any] {{
        var d: [String: Any] = ["event": "autoCaptureFailed", "reason": "dom_observer_timeout",
                                "url": "https://liuxue.koolearn.com/ielts/listen/result/?id=\\(id)",
                                "pageKind": "listening_result", "fingerprint": fp, "retries": retries]
        for (k, v) in extra {{ d[k] = v }}
        return d
    }}
    static func markerJSON(fp: String, id: Int, title: String, sentinel: String) throws -> String {{
        let d = try JSONSerialization.data(withJSONObject: [
            "source_fingerprint": fp,
            "payload": ["source_url": "https://liuxue.koolearn.com/ielts/listen/result/?id=\\(id)", "page_title": title,
                        "skill_hint": "listening", "dom": ["title": sentinel], "network_cache": []]
        ])
        return String(data: d, encoding: .utf8)!
    }}

    @MainActor
    static func main() async throws {{
        let db = try DatabaseManager(path: {json.dumps(str(db_path))})
        let recorder = ObservabilityRecorder(
            database: db, sessionId: "sess-e2e-web", flushBatchSize: 50, flushIntervalSeconds: 60.0
        )
        let controller = KoolearnWebController()
        controller.configureDatabaseManager(db)
        controller.observabilityRecorder = recorder

        var detectedContext: CaptureRunContext? = nil
        var detectedDraft: CaptureDraft? = nil
        controller.onAutoCaptureDetectedWithContext = {{ d, _, c in
            detectedDraft = d
            detectedContext = c
        }}

        controller.receiveAutoCaptureMessage("{{broken json payload")
        controller.receiveAutoCaptureMessage(12345)
        let snapData = try JSONSerialization.data(withJSONObject: [
            "source_fingerprint": "koolearn:listening:result:55501",
            "bridge_telemetry": [
                "js_retries": 1,
                "trigger_source": "incomplete_retry",
                "completeness_tier": 1,
                "payload_bytes": 128,
            ],
            "payload": [
                "source_url": "https://liuxue.koolearn.com/ielts/listen/result/?id=55501",
                "page_title": "Empty Page",
                "skill_hint": "listening",
                "dom": [:],
                "network_cache": [],
            ],
        ])
        controller.receiveAutoCaptureMessage(String(data: snapData, encoding: .utf8)!)
        controller.receiveAutoCaptureMessage(
            failEvent(
                fp: "koolearn:listening:result:55502",
                id: 55502,
                retries: 3,
                extra: ["trigger_source": "route_change", "diagnostics": ["js_errors": 2]]
            )
        )

        let validData = try JSONSerialization.data(withJSONObject: [
            "source_fingerprint": "koolearn:listening:result:66001",
            "bridge_telemetry": [
                "js_retries": 0,
                "trigger_source": "network:objective_result",
                "completeness_tier": 3,
                "payload_bytes": 2048,
                "diagnostics": ["js_errors": 0, "trimmed_excerpt": 0, "evicted_result_api": 0],
            ],
            "payload": [
                "source_url": "https://liuxue.koolearn.com/ielts/listen/result/?id=66001&testResultId=66001",
                "page_title": "Cambridge 18 Test 4 Listening Part 1",
                "skill_hint": "listening",
                "dom": ["title": "Cambridge 18 Test 4 Listening Part 1"],
                "network_cache": [[
                    "url": "https://liuxue.koolearn.com/chuguoapi/ielts/report/mock",
                    "method": "GET",
                    "status": 200,
                    "body": [
                        "skill": "listening",
                        "test_name": "Cambridge 18 Test 4 Listening Part 1",
                        "questions": [
                            [
                                "q_num": 1, "part": 1, "question_text": "Q1",
                                "user_answer": "north", "correct_answer": "north",
                            ],
                            [
                                "q_num": 2, "part": 1, "question_text": "Q2",
                                "user_answer": "south", "correct_answer": "east",
                            ],
                        ],
                        "materials": [[
                            "part": 1,
                            "title": "Part 1",
                            "audio_url": "https://chuguo-cos.koocdn.com/p1_ok.mp3",
                            "content_blocks": [[
                                "id": "b1",
                                "label": "1",
                                "text": "Good morning, welcome to the library orientation session.",
                            ]],
                        ]],
                    ],
                ]],
            ],
        ])
        let validStr = String(data: validData, encoding: .utf8)!
        controller.receiveAutoCaptureMessage(validStr)
        try await Task.sleep(nanoseconds: 500_000_000)

        controller.receiveAutoCaptureMessage(validStr.replacingOccurrences(of: "66001", with: "66099"))
        controller.reload()
        controller.selectTab(.mock)
        controller.selectTab(.zhenjing)
        try await Task.sleep(nanoseconds: 250_000_000)

        guard detectedDraft != nil, let ctx = detectedContext else {{
            preconditionFailure("Expected valid structured draft callback")
        }}
        precondition(
            !ctx.runId.isEmpty
                && ctx.triggerSource == "network:objective_result"
                && ctx.completenessTier == 3
                && ctx.payloadBytes == validData.count
        )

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
                CapturedQuestionDraft(
                    qNum: 1, part: 1, questionText: "Name of hotel",
                    userAnswer: "Grand", correctAnswer: "Grand", isCorrect: true,
                    transcriptExcerpt: "The Grand Hotel."
                ),
                CapturedQuestionDraft(
                    qNum: 2, part: 1, questionText: "Room rate",
                    userAnswer: "85", correctAnswer: "85", isCorrect: true,
                    transcriptExcerpt: "Eighty five pounds."
                ),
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
                    audioUrl: "https://chuguo-cos.koocdn.com/p1_ok.mp3",
                    audioLocalPath: "attachments/audio/p1_ok.mp3"
                )
            ]
        )
        let cleanRawData = try JSONSerialization.data(withJSONObject: ["headers": ["Cookie": "sid=secret"], "ok": true])
        let r1 = await CaptureSheetView.persistAndAuditDraft(
            .objectiveTest(cleanDraft),
            databaseManager: db,
            mediaMs: 1.2,
            mediaCachedCount: 1,
            mediaFailedCount: 0,
            runContext: CaptureRunContext(
                runId: "run-clean-save",
                sourceUrl: cleanDraft.sourceUrl,
                pageKind: "listening",
                captureFingerprint: cleanFp,
                triggerSource: "network:objective_result",
                jsRetries: 0,
                completenessTier: 3,
                parseMs: 4.5,
                payloadBytes: 1024,
                rawPayloadData: cleanRawData
            ),
            observabilityRecorder: recorder
        )
        if case .failure(let err) = r1 {{ preconditionFailure("Clean save failed: \\(err)") }}

        var upgraded = cleanDraft
        upgraded.materials[0].contentBlocks.append(
            ContentBlock(id: "b2", label: "B", text: "Breakfast is served from seven to ten.")
        )
        upgraded.materials[0].questionGroups = [
            QuestionGroup(
                groupIndex: 0, qStart: 1, qEnd: 2, questionType: "fill", instruction: "ONE WORD AND/OR A NUMBER"
            )
        ]
        let r2 = await CaptureSheetView.persistAndAuditDraft(
            .objectiveTest(upgraded),
            databaseManager: db,
            wasUpdatingExisting: true,
            mediaMs: 0.4,
            mediaCachedCount: 1,
            mediaFailedCount: 0,
            runContext: CaptureRunContext(
                runId: "run-upgrade-save",
                sourceUrl: cleanDraft.sourceUrl,
                pageKind: "listening",
                captureFingerprint: cleanFp,
                triggerSource: "network:question_data",
                jsRetries: 0,
                completenessTier: 3,
                parseMs: 3.1,
                payloadBytes: 2048
            ),
            observabilityRecorder: recorder
        )
        if case .failure(let err) = r2 {{ preconditionFailure("Upgrade save failed: \\(err)") }}

        var regressed = cleanDraft
        regressed.materials = []
        let regRawData = try JSONSerialization.data(
            withJSONObject: ["headers": ["Authorization": "Bearer secret-token"], "regressed": true]
        )
        let r3 = await CaptureSheetView.persistAndAuditDraft(
            .objectiveTest(regressed),
            databaseManager: db,
            wasUpdatingExisting: true,
            mediaMs: 0.1,
            mediaFailedCount: 0,
            runContext: CaptureRunContext(
                runId: "run-regression-save",
                sourceUrl: cleanDraft.sourceUrl,
                pageKind: "listening",
                captureFingerprint: cleanFp,
                triggerSource: "manual_capture",
                jsRetries: 0,
                completenessTier: 1,
                parseMs: 2.0,
                payloadBytes: 512,
                rawPayloadData: regRawData
            ),
            observabilityRecorder: recorder
        )
        if case .failure(let err) = r3 {{ preconditionFailure("Regression save failed: \\(err)") }}

        var mediaFailDraft = cleanDraft
        mediaFailDraft.captureFingerprint = "koolearn:listening:result:70009"
        let mfRawData = try JSONSerialization.data(withJSONObject: ["media_fail": true])
        let r4 = await CaptureSheetView.persistAndAuditDraft(
            .objectiveTest(mediaFailDraft),
            databaseManager: db,
            mediaMs: 420.5,
            mediaCachedCount: 0,
            mediaFailedCount: 1,
            mediaRejectedHostCount: 1,
            mediaWarningMessage: "部分听力音频未能本地缓存",
            runContext: CaptureRunContext(
                runId: "run-media-fail",
                sourceUrl: cleanDraft.sourceUrl,
                pageKind: "listening",
                captureFingerprint: "koolearn:listening:result:70009",
                triggerSource: "network:objective_result",
                jsRetries: 1,
                completenessTier: 3,
                parseMs: 5.0,
                payloadBytes: 1500,
                rawPayloadData: mfRawData
            ),
            observabilityRecorder: recorder
        )
        if case .failure(let err) = r4 {{ preconditionFailure("Media fail save failed: \\(err)") }}

        recorder.recordCaptureRun(
            ObsCaptureRunDraft(
                runId: "run-manual-invalid-json-snap",
                sourceUrl: "https://liuxue.koolearn.com/ielts/listen/result/?id=80001",
                pageKind: "snapshot",
                outcome: .parseError,
                errorCode: "invalid_json",
                errorDetail: "Invalid capture JSON"
            )
        )
        let invSnap = await CaptureSheetView.persistAndAuditDraft(
            .snapshot(
                RawSnapshotDraft(
                    sourceUrl: "https://liuxue.koolearn.com/ielts/listen/result/?id=80001",
                    pageTitle: "Broken JSON",
                    skillHint: "unknown",
                    payloadJson: "{{broken",
                    status: .pending
                )
            ),
            databaseManager: db,
            runContext: CaptureRunContext(
                runId: "run-manual-invalid-json-snap",
                sourceUrl: "https://liuxue.koolearn.com/ielts/listen/result/?id=80001",
                pageKind: "snapshot",
                triggerSource: "manual_capture",
                parseMs: 1.0,
                payloadBytes: 16,
                parseErrorCode: "invalid_json",
                parseErrorDetail: "Invalid capture JSON"
            ),
            observabilityRecorder: recorder
        )
        guard case .success(let invId) = invSnap, invId > 0 else {{
            preconditionFailure("Invalid JSON snapshot save failed")
        }}

        let fbSnap = await CaptureSheetView.persistAndAuditDraft(
            .snapshot(
                RawSnapshotDraft(
                    sourceUrl: "https://liuxue.koolearn.com/ielts/read/result/?id=80002",
                    pageTitle: "Unrecognized Reading Page",
                    skillHint: "reading",
                    payloadJson: #"{{ "unrecognized": true }}"#,
                    status: .pending
                )
            ),
            databaseManager: db,
            runContext: CaptureRunContext(
                runId: "run-manual-fallback-snap",
                sourceUrl: "https://liuxue.koolearn.com/ielts/read/result/?id=80002",
                pageKind: "reading",
                triggerSource: "manual_capture",
                parseMs: 2.0,
                payloadBytes: 64,
                parseErrorCode: "snapshot_fallback",
                parseErrorDetail: "No structured capture matched."
            ),
            observabilityRecorder: recorder
        )
        if case .failure(let err) = fbSnap {{ preconditionFailure("Fallback snapshot save failed: \\(err)") }}

        let staleAccepted = try markerJSON(
            fp: "koolearn:listening:result:66008",
            id: 66008,
            title: "Accepted Stale Marker",
            sentinel: "STALE_ACCEPTED_SENTINEL_MARKER"
        )
        controller.receiveAutoCaptureMessage(staleAccepted)
        try await Task.sleep(nanoseconds: 200_000_000)
        controller.notifyAutoCaptureResult(fingerprint: "koolearn:listening:result:66008", status: "accepted")
        controller.receiveAutoCaptureMessage(failEvent(fp: "koolearn:listening:result:66008", id: 66008, retries: 2))
        try await Task.sleep(nanoseconds: 250_000_000)

        let staleMem = try markerJSON(
            fp: "koolearn:listening:result:66009",
            id: 66009,
            title: "Memory Pressure Marker",
            sentinel: "STALE_MEM_PRESSURE_SENTINEL"
        )
        controller.receiveAutoCaptureMessage(staleMem)
        try await Task.sleep(nanoseconds: 200_000_000)
        controller.handleMemoryPressure()
        controller.receiveAutoCaptureMessage(failEvent(fp: "koolearn:listening:result:66009", id: 66009, retries: 1))
        try await Task.sleep(nanoseconds: 250_000_000)

        let silent = KoolearnWebController()
        silent.configureDatabaseManager(db)
        silent.observabilityRecorder = nil
        silent.receiveAutoCaptureMessage("{{broken while nil recorder")
        silent.selectTab(.mock)
        try await Task.sleep(nanoseconds: 150_000_000)
        _ = await recorder.flushNow()
        print("OK")
    }}
}}
"""
        assert _run_swift(tmp_path, "pipeline_e2e_harness", swift_code, link_views=True).strip() == "OK"

        with open_conn(db_path, row_factory=sqlite3.Row) as conn:
            runs = [dict(r) for r in conn.execute("SELECT * FROM obs_capture_runs ORDER BY id ASC;").fetchall()]
            ui_events = [dict(r) for r in conn.execute("SELECT * FROM obs_ui_events ORDER BY id ASC;").fetchall()]
            raw_rows = {r["id"]: dict(r) for r in conn.execute("SELECT * FROM raw_captures ORDER BY id ASC;").fetchall()}

        runs_by_id = {r["run_id"]: r for r in runs}
        outcomes = [r["outcome"] for r in runs]
        error_codes = {r["error_code"] for r in runs if r["error_code"]}
        assert "parse_error" in outcomes and "cancelled_superseded" in outcomes
        assert {"invalid_json", "ipc_unsupported_body_type", "snapshot_fallback", "dom_observer_timeout"}.issubset(error_codes)

        for code in ("invalid_json", "snapshot_fallback", "dom_observer_timeout"):
            matching = [r for r in runs if r["error_code"] == code]
            assert matching and all(m["raw_capture_id"] in raw_rows for m in matching)

        inv_snap, fb_snap = runs_by_id["run-manual-invalid-json-snap"], runs_by_id["run-manual-fallback-snap"]
        assert inv_snap["outcome"] == "parse_error"
        assert inv_snap["error_code"] == "invalid_json"
        assert raw_rows[inv_snap["raw_capture_id"]]["status"] == "pending"
        assert fb_snap["outcome"] == "incomplete"
        assert fb_snap["error_code"] == "snapshot_fallback"
        assert raw_rows[fb_snap["raw_capture_id"]]["status"] == "pending"

        auto_diag_ids = set(raw_rows.keys()) - {inv_snap["raw_capture_id"], fb_snap["raw_capture_id"]}
        assert len(auto_diag_ids) >= 5 and all(raw_rows[rid]["status"] == "failed" for rid in auto_diag_ids)

        for fp_key, sentinel in (
            ("koolearn:listening:result:66008", "STALE_ACCEPTED_SENTINEL_MARKER"),
            ("koolearn:listening:result:66009", "STALE_MEM_PRESSURE_SENTINEL"),
        ):
            fail_runs = [r for r in runs if r["capture_fingerprint"] == fp_key and r["error_code"] == "dom_observer_timeout"]
            assert len(fail_runs) == 1 and fail_runs[0]["raw_capture_id"] in raw_rows
            assert sentinel not in raw_rows[fail_runs[0]["raw_capture_id"]]["payload_json"]

        clean = runs_by_id["run-clean-save"]
        upg = runs_by_id["run-upgrade-save"]
        reg = runs_by_id["run-regression-save"]
        mf = runs_by_id["run-media-fail"]
        assert clean["outcome"] == "saved"
        assert clean["richness_before"] is None
        assert clean["anomalies_json"] == "[]"
        assert clean["raw_capture_id"] is None
        assert clean["richness_after"] > 0
        assert clean["parse_ms"] == pytest.approx(4.5)
        assert clean["media_ms"] == pytest.approx(1.2)
        assert clean["db_ms"] >= 0
        assert upg["outcome"] == "upgraded"
        assert upg["richness_before"] == clean["richness_after"]
        assert upg["anomalies_json"] == "[]"
        assert upg["raw_capture_id"] is None
        assert upg["richness_after"] > upg["richness_before"]

        assert reg["richness_before"] == upg["richness_after"]
        assert reg["richness_after"] < reg["richness_before"]
        assert "regression" in {a["code"] for a in json.loads(reg["anomalies_json"])}
        assert reg["raw_capture_id"] is not None
        reg_raw = raw_rows[reg["raw_capture_id"]]["payload_json"]
        assert "secret-token" not in reg_raw and "[redacted]" in reg_raw

        assert mf["outcome"] == "media_failed"
        assert mf["media_ms"] == pytest.approx(420.5)
        assert mf["raw_capture_id"] is not None
        assert {"media_download_failed", "media_host_rejected"}.issubset({a["code"] for a in json.loads(mf["anomalies_json"])})

        nav_actions = [json.loads(e["meta_json"])["action"] for e in ui_events if e["event_type"] == "practice_nav"]
        assert nav_actions.count("select_tab") == 2 and nav_actions.count("reload") == 1
        assert len([r for r in runs if r["error_code"] == "invalid_json"]) == 2

        audit = run_cli_json(["obs-audit", "--db", str(db_path)], db_path=db_path)
        assert audit["parse_error_count"] >= 2
        assert audit["media_failed_count"] >= 1
        assert audit["incomplete_count"] >= 2
        assert audit["regression_count"] >= 1 and audit["issue_count"] >= 6

    def test_save_raw_snapshot_honors_status_linked_log_and_cache_isolation(self, tmp_path: Path) -> None:
        db_path = tmp_path / "raw_snapshot_status.db"
        init_db(db_path, timeout=15.0)
        with open_conn(db_path) as conn:
            seeded_log_id = int(conn.execute(
                "INSERT INTO practice_logs (practiced_date, skill, test_name, raw_score, band_score, "
                "total_questions) VALUES ('2026-12-07', 'listening', 'Cambridge 19 Test 2', 31, 7.0, 40);"
            ).lastrowid)
            conn.commit()

        swift_code = f"""
import Foundation
import IELTSData

@main
struct RawSnapshotStatusHarness {{
    static func main() throws {{
        let db = try DatabaseManager(path: {json.dumps(str(db_path))})
        let p0 = try db.countPendingRawCaptures()
        let d0 = (try db.fetchDashboardSnapshot()).pendingCaptureCount
        precondition(p0 == 0 && d0 == 0)
        let epochBefore = db.currentMutationEpoch

        let failedId = try db.saveRawSnapshot(
            RawSnapshotDraft(
                sourceUrl: "https://liuxue.koolearn.com/ielts/listen/result/?id=91001",
                pageTitle: "Failed Auto Capture",
                skillHint: "listening",
                payloadJson: #"{{ "diagnostic": "failed" }}"#,
                status: .failed
            )
        )
        let p1 = try db.countPendingRawCaptures()
        let d1 = (try db.fetchDashboardSnapshot()).pendingCaptureCount
        precondition(failedId > 0 && db.currentMutationEpoch == epochBefore && p1 == 0 && d1 == 0)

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
        let p2 = try db.countPendingRawCaptures()
        let d2 = (try db.fetchDashboardSnapshot()).pendingCaptureCount
        precondition(parsedId > failedId && db.currentMutationEpoch == epochBefore && p2 == 0 && d2 == 0)

        let pendingId = try db.saveRawSnapshot(
            RawSnapshotDraft(
                sourceUrl: "https://liuxue.koolearn.com/ielts/read/result/?id=91003",
                pageTitle: "User Recovery Snapshot",
                skillHint: "reading",
                payloadJson: #"{{ "recovery": true }}"#,
                status: .pending
            )
        )
        let p3 = try db.countPendingRawCaptures()
        let d3 = (try db.fetchDashboardSnapshot()).pendingCaptureCount
        precondition(pendingId > parsedId && db.currentMutationEpoch > epochBefore && p3 == 1 && d3 == 1)

        let byId = Dictionary(uniqueKeysWithValues: (try db.fetchRawCaptures()).map {{ ($0.id, $0) }})
        precondition(byId[failedId]?.status == .failed && byId[failedId]?.linkedLogId == nil)
        precondition(byId[parsedId]?.status == .parsed && byId[parsedId]?.linkedLogId == {seeded_log_id})
        precondition(byId[pendingId]?.status == .pending && byId[pendingId]?.linkedLogId == nil)
        print("OK")
    }}
}}
"""
        assert _run_swift(tmp_path, "raw_snapshot_status_harness", swift_code).strip() == "OK"
        with open_conn(db_path, row_factory=sqlite3.Row) as conn:
            rows = [(
                r["page_title"],
                r["status"],
                r["linked_log_id"],
            ) for r in conn.execute("SELECT page_title, status, linked_log_id FROM raw_captures ORDER BY id ASC;").fetchall()]
            assert rows == [
                ("Failed Auto Capture", "failed", None),
                ("Parsed Snapshot", "parsed", seeded_log_id),
                ("User Recovery Snapshot", "pending", None),
            ]
            assert conn.execute("SELECT COUNT(*) FROM raw_captures WHERE status = 'pending';").fetchone()[0] == 1


class TestCaptureObservabilityStaticContracts:
    def test_recorder_injection_never_uses_published_or_observed_object(self) -> None:
        web_src = WEBVIEW_SWIFT.read_text(encoding="utf-8")
        assert re.search(r"public\s+var\s+observabilityRecorder:\s*ObservabilityRecorder\?", web_src)
        assert not re.search(r"@Published[^\n]*observabilityRecorder", web_src)
        for path in (PRACTICE_VIEW_SWIFT, CAPTURE_SHEET_SWIFT):
            src = path.read_text(encoding="utf-8")
            assert re.search(r"observabilityRecorder:\s*ObservabilityRecorder\?\s*=\s*nil", src)
            assert not re.search(r"@(?:Published|ObservedObject|StateObject)[^\n]*observabilityRecorder", src)

    def test_no_silent_try_parse_swallow_in_koolearn_webview(self) -> None:
        web_src = WEBVIEW_SWIFT.read_text(encoding="utf-8")
        assert "try? KoolearnCaptureParser.parse(" not in web_src
        assert "KoolearnCaptureParser.parseWithDiagnostics(" in web_src

    def test_practice_studio_sheet_dismiss_and_queue_observability_contracts(self) -> None:
        src = PRACTICE_VIEW_SWIFT.read_text(encoding="utf-8")
        for token in ("outcome: .userDismissed", "type: .captureSheetOpen", "type: .captureQueued",
                      "guard presentedSheetItem == nil else { return }", "reconcileSheetPresentationState(", "markActiveSheetSaveFailed("):
            assert token in src
        idx = src.find("public final class PracticeAutoCaptureCoordinator")
        end = src.find("// MARK: - Safari-Style", idx)
        assert idx != -1
        assert end != -1
        assert "@Published" not in src[idx:end]


class TestPracticeAutoCaptureCoordinatorRuntime:
    def test_coordinator_state_machine_passages_dismiss_reload_tab_switch_and_recovery(self, tmp_path: Path) -> None:
        db_path = tmp_path / "coordinator_state_machine.db"
        init_db(db_path, timeout=15.0)
        swift_code = f"""
import Foundation
import IELTSData
import IELTSWeb
import IELTSViews

@main
struct CoordinatorStateMachineHarness {{
    static func makeReading(_ passage: Int, _ resultId: Int, _ qStart: Int, _ qCount: Int) -> CapturedObjectiveTestDraft {{
        let items = (0..<qCount).map {{ i in
            CapturedQuestionDraft(
                qNum: qStart + i,
                part: passage,
                questionText: "Passage \\(passage) Q\\(qStart + i)",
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
                        QuestionGroup(
                            groupIndex: 0, qStart: qStart, qEnd: qStart + qCount - 1, questionType: "tfng"
                        )
                    ]
                )
            ]
        )
    }}
    static func mkCtx(
        _ runId: String,
        _ url: String,
        _ pageKind: String,
        _ fp: String,
        trigger: String = "network:objective_result",
        err: String? = nil
    ) -> CaptureRunContext {{
        CaptureRunContext(
            runId: runId,
            sourceUrl: url,
            pageKind: pageKind,
            captureFingerprint: fp,
            triggerSource: trigger,
            jsRetries: 0,
            completenessTier: 3,
            parseMs: 4.2,
            payloadBytes: 2048,
            parseErrorCode: err
        )
    }}
    @MainActor static func mustWait(timeoutMs: Int = 2000, _ cond: @escaping @MainActor () -> Bool) async {{
        let deadline = Date().addingTimeInterval(Double(timeoutMs) / 1000.0)
        while Date() < deadline {{
            if cond() {{ return }}
            try? await Task.sleep(nanoseconds: 10_000_000)
        }}
        precondition(cond(), "waitUntil timed out")
    }}

    @MainActor
    static func main() async throws {{
        PracticeAutoCaptureSession.shared.clearAllDismissed()
        let db = try DatabaseManager(path: {json.dumps(str(db_path))})
        let recorder = ObservabilityRecorder(
            database: db, sessionId: "sess-coord-sm", flushBatchSize: 100, flushIntervalSeconds: 60.0
        )
        var presented: [(UUID, CaptureDraft, CaptureRunContext?)] = []
        var pendingCounts: [Int] = []
        let coord = PracticeAutoCaptureCoordinator()
        coord.configure(
            webController: nil,
            databaseManager: db,
            observabilityRecorder: recorder,
            isActive: true,
            isPresentingSheet: false,
            dismissalWatchdogNanoseconds: 120_000_000,
            postDismissDrainDelayNanoseconds: 15_000_000,
            onPresentDraft: {{ presented.append(($0, $1, $2)) }},
            onPendingCountChanged: {{ pendingCounts.append($0) }}
        )

        // Scenario 1: Rapid sequential C16 T2 Reading P1 -> P2 -> P3
        let p1 = makeReading(1, 4220, 1, 13)
        let p2 = makeReading(2, 4221, 14, 13)
        let p3 = makeReading(3, 4222, 27, 14)
        let ctxP1 = mkCtx("run-c16-p1", p1.sourceUrl, "reading", p1.captureFingerprint)
        let ctxP2 = mkCtx("run-c16-p2", p2.sourceUrl, "reading", p2.captureFingerprint)
        let ctxP3 = mkCtx("run-c16-p3", p3.sourceUrl, "reading", p3.captureFingerprint)

        coord.handleAutoCaptureDetected(draft: .objectiveTest(p1), fingerprint: p1.captureFingerprint, runContext: ctxP1)
        await mustWait {{ presented.count == 1 }}
        precondition(presented[0].2?.runId == "run-c16-p1" && coord.isPresentingSheet)

        coord.handleAutoCaptureDetected(draft: .objectiveTest(p2), fingerprint: p2.captureFingerprint, runContext: ctxP2)
        coord.handleAutoCaptureDetected(draft: .objectiveTest(p3), fingerprint: p3.captureFingerprint, runContext: ctxP3)
        await mustWait {{ coord.pendingQueueCount == 2 }}
        precondition(presented.count == 1)

        let saveP1 = await CaptureSheetView.persistAndAuditDraft(
            .objectiveTest(p1), databaseManager: db, runContext: ctxP1, observabilityRecorder: recorder
        )
        if case .failure(let e) = saveP1 {{ preconditionFailure("\\(e)") }}
        coord.handleSheetSaved(
            sheetId: presented[0].0, draft: .objectiveTest(p1),
            fingerprint: p1.captureFingerprint, expectDismissCallback: true
        )
        precondition(coord.isAwaitingSheetDismissal && coord.isPresentingSheet)
        try await Task.sleep(nanoseconds: 40_000_000)
        precondition(presented.count == 1)

        coord.handleSheetDidFinishDismissing(trigger: "sheet_dismiss")
        await mustWait {{ presented.count == 2 }}
        precondition(presented[1].2?.runId == "run-c16-p2" && coord.pendingQueueCount == 1)

        coord.handleSheetCancelled(sheetId: presented[1].0, trigger: "cancel_button", expectDismissCallback: true)
        precondition(coord.isAwaitingSheetDismissal)
        coord.handleSheetDidFinishDismissing(trigger: "sheet_dismiss")
        await mustWait {{ presented.count == 3 }}
        precondition(presented[2].2?.runId == "run-c16-p3" && coord.pendingQueueCount == 0)

        let saveP3 = await CaptureSheetView.persistAndAuditDraft(
            .objectiveTest(p3), databaseManager: db, runContext: ctxP3, observabilityRecorder: recorder
        )
        if case .failure(let e) = saveP3 {{ preconditionFailure("\\(e)") }}
        coord.handleSheetSaved(
            sheetId: presented[2].0, draft: .objectiveTest(p3),
            fingerprint: p3.captureFingerprint, expectDismissCallback: true
        )
        precondition(coord.isAwaitingSheetDismissal)
        await mustWait(timeoutMs: 1000) {{ !coord.isAwaitingSheetDismissal && !coord.isPresentingSheet }}

        // Scenario 2: Dismissed P2 suppressed -> Reload clears -> Clean first save
        coord.handleAutoCaptureDetected(
            draft: .objectiveTest(p2),
            fingerprint: p2.captureFingerprint,
            runContext: mkCtx("run-c16-p2-suppressed", p2.sourceUrl, "reading", p2.captureFingerprint)
        )
        try await Task.sleep(nanoseconds: 80_000_000)
        precondition(presented.count == 3)
        PracticeAutoCaptureSession.shared.clearAllDismissed()
        let ctxP2Retry = mkCtx(
            "run-c16-p2-retry", p2.sourceUrl, "reading", p2.captureFingerprint, trigger: "manual_retry"
        )
        coord.handleAutoCaptureDetected(
            draft: .objectiveTest(p2), fingerprint: p2.captureFingerprint, runContext: ctxP2Retry
        )
        await mustWait {{ presented.count == 4 }}
        let saveP2 = await CaptureSheetView.persistAndAuditDraft(
            .objectiveTest(p2), databaseManager: db, runContext: ctxP2Retry, observabilityRecorder: recorder
        )
        if case .failure(let e) = saveP2 {{ preconditionFailure("\\(e)") }}
        coord.handleSheetSaved(
            sheetId: presented[3].0, draft: .objectiveTest(p2),
            fingerprint: p2.captureFingerprint, expectDismissCallback: false
        )

        // Scenario 3: Tab-switch queue (!isActive) + desync recovery + Esc dismiss
        coord.isActive = false
        let tabDraft = makeReading(1, 51001, 1, 10)
        coord.handleAutoCaptureDetected(
            draft: .objectiveTest(tabDraft),
            fingerprint: tabDraft.captureFingerprint,
            runContext: mkCtx("run-tab-queued", tabDraft.sourceUrl, "reading", tabDraft.captureFingerprint)
        )
        await mustWait {{ coord.pendingQueueCount == 1 }}
        precondition(presented.count == 4)
        coord.isPresentingSheet = true
        coord.isActive = true
        coord.reconcileSheetPresentationState(hasPresentedSheet: false)
        precondition(!coord.isPresentingSheet)
        coord.drainNextQueuedIfReady(delayNanoseconds: 0)
        await mustWait {{ presented.count == 5 }}
        coord.handleSheetDidFinishDismissing(trigger: "sheet_dismiss")
        precondition(!coord.isPresentingSheet)

        // Scenario 4: Manual capture cancel + preserve terminal failures
        let manualDraft = makeReading(2, 52001, 14, 5)
        let mSheet1 = UUID()
        let manualCtx = mkCtx(
            "run-manual-cancel", manualDraft.sourceUrl, "reading",
            manualDraft.captureFingerprint, trigger: "manual_capture"
        )
        coord.beginManualSheetPresentation(sheetId: mSheet1, draft: .objectiveTest(manualDraft), runContext: manualCtx)
        coord.handleSheetCancelled(sheetId: mSheet1, trigger: "cancel_button", expectDismissCallback: false)
        let manualScore = CaptureRichnessScore.evaluate(.objectiveTest(manualDraft))
        precondition(
            !PracticeAutoCaptureSession.shared.shouldSuppress(
                fingerprint: manualDraft.captureFingerprint,
                incomingRichness: manualScore,
                draft: .objectiveTest(manualDraft)
            )
        )

        recorder.recordCaptureRun(
            ObsCaptureRunDraft(
                runId: "run-manual-invalid-preserve",
                sourceUrl: "https://liuxue.koolearn.com/ielts/read/result/?id=52002",
                pageKind: "snapshot",
                outcome: .parseError,
                errorCode: "invalid_json",
                errorDetail: "Malformed JSON payload"
            )
        )
        let invSheet = UUID()
        let invCtx = mkCtx(
            "run-manual-invalid-preserve",
            "https://liuxue.koolearn.com/ielts/read/result/?id=52002",
            "snapshot",
            "",
            trigger: "manual_capture",
            err: "invalid_json"
        )
        coord.beginManualSheetPresentation(
            sheetId: invSheet,
            draft: .snapshot(
                RawSnapshotDraft(sourceUrl: invCtx.sourceUrl, pageTitle: "Broken", skillHint: "reading", payloadJson: "{{")
            ),
            runContext: invCtx
        )
        coord.handleSheetCancelled(sheetId: invSheet, trigger: "cancel_button", expectDismissCallback: false)

        recorder.recordCaptureRun(
            ObsCaptureRunDraft(
                runId: "run-manual-dbfail-preserve",
                sourceUrl: "https://liuxue.koolearn.com/ielts/read/result/?id=52003",
                pageKind: "reading",
                captureFingerprint: "koolearn:reading:result:52003",
                outcome: .incomplete,
                errorCode: "db_save_failed",
                errorDetail: "Disk full"
            )
        )
        let dbFailSheet = UUID()
        let dbFailCtx = mkCtx(
            "run-manual-dbfail-preserve",
            "https://liuxue.koolearn.com/ielts/read/result/?id=52003",
            "reading",
            "koolearn:reading:result:52003",
            trigger: "manual_capture"
        )
        coord.beginManualSheetPresentation(
            sheetId: dbFailSheet, draft: .objectiveTest(manualDraft), runContext: dbFailCtx
        )
        coord.markActiveSheetSaveFailed(sheetId: dbFailSheet)
        coord.handleSheetCancelled(sheetId: dbFailSheet, trigger: "cancel_button", expectDismissCallback: false)

        // Scenario 5: Shorter revised writing essay while same-fingerprint sheet is open must queue
        let wFp = "koolearn:writing:task2:61001"
        let wUrl = "https://liuxue.koolearn.com/ielts/write/result/?id=61001"
        let w1 = CapturedWritingDraft(
            taskType: .task2,
            testName: "C16 T2 Task 2",
            promptText: "Some people think...",
            essayText: String(repeating: "Original essay sentence with many words. ", count: 35),
            wordCount: 280,
            durationSec: 2100,
            captureFingerprint: wFp,
            sourceUrl: wUrl
        )
        let w2 = CapturedWritingDraft(
            taskType: .task2,
            testName: "C16 T2 Task 2",
            promptText: "Some people think...",
            essayText: String(repeating: "Revised tighter essay paragraph here. ", count: 25),
            wordCount: 220,
            durationSec: 2200,
            captureFingerprint: wFp,
            sourceUrl: wUrl
        )
        coord.handleAutoCaptureDetected(
            draft: .writing(w1), fingerprint: wFp, runContext: mkCtx("run-writing-v1", wUrl, "writing_task2", wFp)
        )
        await mustWait {{ presented.count == 6 }}
        coord.handleAutoCaptureDetected(
            draft: .writing(w2), fingerprint: wFp, runContext: mkCtx("run-writing-v2", wUrl, "writing_task2", wFp)
        )
        await mustWait {{ coord.pendingQueueCount == 1 }}
        coord.handleSheetCancelled(sheetId: presented[5].0, trigger: "cancel_button", expectDismissCallback: false)
        await mustWait {{ presented.count == 7 }}
        coord.handleSheetDidFinishDismissing(trigger: "sheet_dismiss")

        try await Task.sleep(nanoseconds: 150_000_000)
        _ = await recorder.flushNow()
        print("OK")
    }}
}}
"""
        assert _run_swift(tmp_path, "coordinator_sm_harness", swift_code, link_views=True).strip() == "OK"

        with open_conn(db_path, row_factory=sqlite3.Row) as conn:
            runs = [dict(r) for r in conn.execute("SELECT * FROM obs_capture_runs ORDER BY id ASC;").fetchall()]
            ui_events = [dict(r) for r in conn.execute("SELECT * FROM obs_ui_events ORDER BY id ASC;").fetchall()]
            logs = [dict(r) for r in conn.execute("SELECT * FROM practice_logs ORDER BY id ASC;").fetchall()]

        assert len(logs) == 3
        assert {r["capture_fingerprint"] for r in logs} == {
            "koolearn:reading:result:4220",
            "koolearn:reading:result:4221",
            "koolearn:reading:result:4222",
        }
        by_id = {r["run_id"]: r for r in runs}
        assert (by_id["run-c16-p1"]["outcome"], by_id["run-c16-p3"]["outcome"]) == ("saved", "saved")

        p2d = by_id["run-c16-p2"]
        assert p2d["outcome"] == "user_dismissed"
        assert p2d["error_code"] is None
        assert p2d["richness_before"] is None
        assert p2d["richness_after"] is None
        assert p2d["anomalies_json"] == "[]"
        p2_meta = json.loads(p2d["meta_json"])
        assert (p2_meta["dismiss_trigger"], p2_meta["capture_mode"]) == ("cancel_button", "auto")

        p2s = by_id["run-c16-p2-suppressed"]
        assert p2s["outcome"] == "skipped_duplicate"
        assert p2s["richness_after"] is None
        assert json.loads(p2s["meta_json"])["skip_reason"] == "session_dismissed"
        assert by_id["run-c16-p2-retry"]["outcome"] == "saved"
        assert by_id["run-c16-p2-retry"]["richness_before"] is None
        assert by_id["run-c16-p2-retry"]["richness_after"] > 0

        assert by_id["run-tab-queued"]["outcome"] == "user_dismissed"
        assert json.loads(by_id["run-tab-queued"]["meta_json"])["dismiss_trigger"] == "sheet_dismiss"
        assert by_id["run-manual-cancel"]["outcome"] == "user_dismissed"
        assert json.loads(by_id["run-manual-cancel"]["meta_json"])["capture_mode"] == "manual"
        assert by_id["run-manual-invalid-preserve"]["outcome"] == "parse_error"
        assert by_id["run-manual-invalid-preserve"]["error_code"] == "invalid_json"
        assert by_id["run-manual-dbfail-preserve"]["outcome"] == "incomplete"
        assert by_id["run-manual-dbfail-preserve"]["error_code"] == "db_save_failed"
        assert by_id["run-writing-v1"]["outcome"] == "user_dismissed"
        assert by_id["run-writing-v2"]["outcome"] == "user_dismissed"

        open_run_ids = {json.loads(e["meta_json"]).get("run_id") for e in ui_events if e["event_type"] == "capture_sheet_open"}
        assert {
            "run-c16-p1", "run-c16-p2", "run-c16-p3", "run-c16-p2-retry", "run-tab-queued", "run-manual-cancel",
            "run-writing-v1", "run-writing-v2"
        }.issubset(open_run_ids)

        q_by_run = {
            meta["run_id"]: meta
            for e in ui_events
            if e["event_type"] == "capture_queued"
            for meta in (json.loads(e["meta_json"]),)
        }
        assert q_by_run["run-c16-p2"]["queue_reason"] == "sheet_presenting"
        assert q_by_run["run-c16-p3"]["queue_reason"] == "sheet_presenting"
        assert q_by_run["run-tab-queued"]["queue_reason"] == "tab_inactive"
        assert q_by_run["run-writing-v2"]["queue_reason"] == "sheet_presenting"

        audit = run_cli_json(["obs-audit", "--db", str(db_path)], db_path=db_path)
        assert audit["outcome_counts"]["user_dismissed"] == 5
        assert audit["outcome_counts"]["saved"] == 3
        assert audit["parse_error_count"] == 1
        assert audit["incomplete_count"] == 1
        assert audit["issue_count"] == 2
        assert {i["run_id"] for i in audit["issues"]} == {"run-manual-invalid-preserve", "run-manual-dbfail-preserve"}
