from __future__ import annotations

import json
import re
import shutil
import sqlite3
import subprocess
from pathlib import Path
from typing import Any

import pytest

from conftest import (
    APP_SOURCES,
    BRIDGE_JS,
    PURIFIER_SWIFT,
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
        controller.configureAttachmentStore(db.attachmentStore)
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
        try await Task.sleep(for: .milliseconds(500), clock: .suspending)

        controller.receiveAutoCaptureMessage(validStr.replacingOccurrences(of: "66001", with: "66099"))
        controller.reload()
        controller.selectTab(.mock)
        controller.selectTab(.zhenjing)
        try await Task.sleep(for: .milliseconds(250), clock: .suspending)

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
            rawScore: 2,
            bandScore: nil,
            totalQuestions: 2,
            partBreakdown: ["p1": 2],
            items: [
                CapturedQuestionDraft(
                    qNum: 1, part: 1, questionText: "Name of hotel",
                    userAnswer: "Grand", correctAnswer: "Grand", isCorrect: true,
                    officialExplanation: "The Grand Hotel."
                ),
                CapturedQuestionDraft(
                    qNum: 2, part: 1, questionText: "Room rate",
                    userAnswer: "85", correctAnswer: "85", isCorrect: true,
                    officialExplanation: "Eighty five pounds."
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
        try await Task.sleep(for: .milliseconds(200), clock: .suspending)
        controller.notifyAutoCaptureResult(fingerprint: "koolearn:listening:result:66008", status: "accepted")
        controller.receiveAutoCaptureMessage(failEvent(fp: "koolearn:listening:result:66008", id: 66008, retries: 2))
        try await Task.sleep(for: .milliseconds(250), clock: .suspending)

        let staleMem = try markerJSON(
            fp: "koolearn:listening:result:66009",
            id: 66009,
            title: "Memory Pressure Marker",
            sentinel: "STALE_MEM_PRESSURE_SENTINEL"
        )
        controller.receiveAutoCaptureMessage(staleMem)
        try await Task.sleep(for: .milliseconds(200), clock: .suspending)
        controller.handleMemoryPressure()
        controller.receiveAutoCaptureMessage(failEvent(fp: "koolearn:listening:result:66009", id: 66009, retries: 1))
        try await Task.sleep(for: .milliseconds(250), clock: .suspending)

        let silent = KoolearnWebController()
        silent.configureDatabaseManager(db)
        silent.configureAttachmentStore(db.attachmentStore)
        silent.observabilityRecorder = nil
        silent.receiveAutoCaptureMessage("{{broken while nil recorder")
        silent.selectTab(.mock)
        try await Task.sleep(for: .milliseconds(150), clock: .suspending)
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

    def test_save_raw_snapshot_honors_status_and_cache_isolation(self, tmp_path: Path) -> None:
        db_path = tmp_path / "raw_snapshot_status.db"
        init_db(db_path, timeout=15.0)
        with open_conn(db_path) as conn:
            conn.execute(
                "INSERT INTO practice_logs (practiced_date, skill, test_name, raw_score, band_score) "
                "VALUES ('2026-12-07', 'listening', 'Cambridge 19 Test 2', 31, 7.0);"
            )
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
                status: .parsed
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
        precondition(byId[failedId]?.status == .failed)
        precondition(byId[parsedId]?.status == .parsed)
        precondition(byId[pendingId]?.status == .pending)
        print("OK")
    }}
}}
"""
        assert _run_swift(tmp_path, "raw_snapshot_status_harness", swift_code).strip() == "OK"
        with open_conn(db_path, row_factory=sqlite3.Row) as conn:
            rows = [(
                r["page_title"],
                r["status"],
            ) for r in conn.execute("SELECT page_title, status FROM raw_captures ORDER BY id ASC;").fetchall()]
            assert rows == [
                ("Failed Auto Capture", "failed"),
                ("Parsed Snapshot", "parsed"),
                ("User Recovery Snapshot", "pending"),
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
        end = src.find("private struct PracticeLoadingProgressBar", idx)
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
            try? await Task.sleep(for: .milliseconds(10), clock: .suspending)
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
            dismissalWatchdogNanoseconds: 250_000_000,
            postDismissDrainDelayNanoseconds: 15_000_000,
            onPresentDraft: {{ presented.append(($0, $1, $2)) }},
            onPendingCountChanged: {{ pendingCounts.append($0) }}
        )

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
        await mustWait {{ coord.pendingQueueCount == 1 }}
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
        try await Task.sleep(for: .milliseconds(40), clock: .suspending)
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

        coord.handleAutoCaptureDetected(
            draft: .objectiveTest(p2),
            fingerprint: p2.captureFingerprint,
            runContext: mkCtx("run-c16-p2-suppressed", p2.sourceUrl, "reading", p2.captureFingerprint)
        )
        try await Task.sleep(for: .milliseconds(80), clock: .suspending)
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

        try await Task.sleep(for: .milliseconds(150), clock: .suspending)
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
        assert p2s["quality_json"] is None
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


class TestCaptureObservabilityV81Telemetry:
    def test_js_attempt_group_id_reuse_route_reset_stage_timings_and_eviction_counts(self) -> None:
        result_url = "https://liuxue.koolearn.com/chuguoapi/ielts/study/getTestResultInfoByResultId?testResultId=88101"
        question_url = "https://liuxue.koolearn.com/chuguoapi/ielts/question/getQuestionData?id=12345"
        noisy = {
            f"https://liuxue.koolearn.com/chuguoapi/ielts/study/getTestResultInfoByResultId?testResultId={90000 + i}": {
                "code": 0,
                "data": {"testResultId": 90000 + i, "userResultList": [{"childQuestionCode": "Q1", "userAnswer": ["a"]}]},
            }
            for i in range(26)
        }
        fetch_responses = {
            result_url: {
                "code": 0,
                "data": {
                    "testResultId": 88101,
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
        fp = "koolearn:listening:result:88101"
        steps = [
            {"type": "fetch", "url": result_url},
            {"type": "fetch", "url": question_url},
            {"type": "advance", "ms": 1000},
            {"type": "nack", "fingerprint": fp, "status": "incomplete"},
            {"type": "advance", "ms": 1500},
            *[{"type": "fetch", "url": u} for u in noisy],
            {"type": "pruneMemoryCaches"},
            {"type": "retry"},
            {"type": "advance", "ms": 200},
            {"type": "manualCapture", "name": "cap_route_1"},
            {"type": "pushState", "url": "https://liuxue.koolearn.com/ielts/listen/result/?id=99999&testResultId=88202"},
            {"type": "advance", "ms": 50},
            {"type": "manualCapture", "name": "cap_route_2"},
        ]
        out = run_bridge_harness(
            {
                "pageUrl": "https://liuxue.koolearn.com/ielts/listen/result/?id=12345&testResultId=88101",
                "pageTitle": "剑桥雅思18 Test 2 Listening Part 1",
                "bodyText": "Cambridge 18 Test 2 Listening Result",
                "fetchResponses": fetch_responses,
                "steps": steps,
                "enableMediaHandler": False,
                "enableMutationObserver": False,
            },
            timeout=20.0,
        )
        captures = [m["message"] for m in out["autoCaptureCaptures"]]
        assert len(captures) >= 3
        ag_pat = re.compile(r"^ag_[0-9a-z]+_\d+_[0-9a-z]+$")

        t0 = captures[0]["bridge_telemetry"]
        t1 = captures[1]["bridge_telemetry"]
        t_retry = captures[-1]["bridge_telemetry"]
        t_manual_r1 = out["captures"]["cap_route_1"]["bridge_telemetry"]
        t_manual_r2 = out["captures"]["cap_route_2"]["bridge_telemetry"]

        ag1 = t0["attempt_group_id"]
        assert ag_pat.match(ag1), f"Invalid attempt_group_id format: {ag1!r}"
        assert t1["attempt_group_id"] == ag1
        assert t_retry["attempt_group_id"] == ag1
        assert t_manual_r1["attempt_group_id"] == ag1

        assert t0["route_to_dispatch_ms"] >= 0 and t1["route_to_dispatch_ms"] >= t0["route_to_dispatch_ms"]
        assert t0["js_capture_ms"] >= 0 and t_manual_r1["js_capture_ms"] >= 0
        assert t_manual_r1["diagnostics"]["evicted_result_api"] >= 1
        assert t_manual_r1["diagnostics"]["total_evicted_result_api"] >= t_manual_r1["diagnostics"]["evicted_result_api"]

        ag2 = t_manual_r2["attempt_group_id"]
        assert ag_pat.match(ag2) and ag2 != ag1, f"Expected new attempt_group_id after route change: {ag1} vs {ag2}"
        assert t_manual_r2["diagnostics"]["evicted_result_api"] == 0
        assert t_manual_r2["diagnostics"]["total_evicted_result_api"] >= 1

        fail_result_url = "https://liuxue.koolearn.com/chuguoapi/ielts/study/getTestResultInfoByResultId?testResultId=99102"
        fail_fp = "koolearn:listening:result:99102"
        fail_steps = [{"type": "fetch", "url": fail_result_url}] + [
            step for ms in (1000, 1200, 2200, 4200) for step in (
                {"type": "advance", "ms": ms},
                {"type": "nack", "fingerprint": fail_fp, "status": "incomplete"},
            )
        ]
        fail_out = run_bridge_harness(
            {
                "pageUrl": "https://liuxue.koolearn.com/ielts/listen/result/?id=99102&testResultId=99102",
                "pageTitle": "剑桥雅思18 Test 3 Listening Part 1",
                "fetchResponses": {fail_result_url: {"code": 0, "data": {"testResultId": 99102, "userResultList": []}}},
                "steps": fail_steps,
                "enableMediaHandler": False,
                "enableMutationObserver": False,
            },
            timeout=20.0,
        )
        assert len(fail_out["autoCaptureFailures"]) == 1 and len(fail_out["autoCaptureCaptures"]) >= 1
        first_ag = fail_out["autoCaptureCaptures"][0]["message"]["bridge_telemetry"]["attempt_group_id"]
        fail_msg = fail_out["autoCaptureFailures"][0]["message"]
        assert fail_msg["attempt_group_id"] == first_ag
        assert isinstance(fail_msg["route_to_dispatch_ms"], (int, float)) and fail_msg["route_to_dispatch_ms"] >= 0
        assert isinstance(fail_msg["recent_errors"], list)

    def test_js_recent_errors_5_item_ring_buffer_and_credential_redaction(self) -> None:
        node_bin = shutil.which("node")
        assert node_bin is not None, "node executable not found"
        probe_js = r"""
const fs = require("fs");
const vm = require("vm");
const bridgeSource = fs.readFileSync(process.argv[1], "utf8");
const loc = {
  href: "https://liuxue.koolearn.com/ielts/read/result/?id=3001&testResultId=3001",
  origin: "https://liuxue.koolearn.com",
  protocol: "https:",
  host: "liuxue.koolearn.com",
  hostname: "liuxue.koolearn.com",
  pathname: "/ielts/read/result/",
  search: "?id=3001&testResultId=3001",
  hash: "",
  toString() { return this.href; },
};
let errIdx = 0;
const messages = [
  "err0 Authorization: Bearer secret_jwt_token_99999 failed",
  "err1 Cookie: xdf_sid=secret_cookie_val; foo=bar",
  "err2 url https://liuxue.koolearn.com/a?token=tok_secret_111&ticket=tkt_secret_222",
  "err3 contact alice.secret@example.com phone 13812345678",
  "err4 password=my_super_secret_pwd Cookie: xdf_sid=secret_cookie_xyz",
  "err5 trailing marker five Bearer another_secret_token_555",
  "err6 latest marker six email=bob.hidden@example.org",
];
let throwTitleOnce = false;
const docEl = { classList: { contains: () => false, add() {}, remove() {}, toggle() {} }, innerText: "", textContent: "" };
const bodyEl = { nodeType: 1, tagName: "BODY", innerText: "", textContent: "", children: [], querySelector: () => null, querySelectorAll: () => [] };
const doc = {
  URL: loc.href,
  readyState: "complete",
  visibilityState: "visible",
  documentElement: docEl,
  body: bodyEl,
  get title() {
    if (throwTitleOnce) {
      throwTitleOnce = false;
      const m = messages[errIdx++] || "extra error";
      throw new TypeError(m);
    }
    return "Safe Title";
  },
  querySelector: () => null,
  querySelectorAll: () => [],
  getElementById: () => null,
  addEventListener() {},
  removeEventListener() {},
};
const winListeners = new Map();
const historyObj = {
  pushState(_s, _t, url) {
    const parsed = new URL(url, loc.href);
    Object.assign(loc, { href: parsed.href, pathname: parsed.pathname, search: parsed.search, hash: parsed.hash });
    doc.URL = parsed.href;
  },
  replaceState() {},
};
const sandbox = {
  URL, URLSearchParams, console, Math, Date, JSON, Promise, Set, Map, WeakSet, WeakMap,
  setTimeout: () => 1, clearTimeout() {}, setInterval: () => 1, clearInterval() {},
  location: loc, document: doc, history: historyObj, History: { prototype: historyObj },
  fetch: () => Promise.resolve(new Response("{}", { status: 200 })),
  XMLHttpRequest: function() {},
  webkit: { messageHandlers: {} },
  performance: { now: () => 100, getEntriesByType: () => [] },
  addEventListener(type, fn) { (winListeners.get(type) || winListeners.set(type, []).get(type)).push(fn); },
  removeEventListener() {},
  dispatchEvent(evt) { for (const fn of winListeners.get(evt.type) || []) fn(evt); },
};
sandbox.window = sandbox;
sandbox.self = sandbox;
sandbox.globalThis = sandbox;
vm.createContext(sandbox);
vm.runInContext(bridgeSource, sandbox, { filename: "KoolearnCaptureBridge.js" });

const bridge = sandbox.__ieltsWorkbenchBridge;
sandbox.dispatchEvent({ type: "error", filename: "https://cdn.example.com/thirdparty.js", message: "thirdparty noise" });
let capAfter7 = null;
for (let i = 0; i < 7; i++) {
  throwTitleOnce = true;
  capAfter7 = bridge.capture();
}
sandbox.history.pushState({}, "", "https://liuxue.koolearn.com/ielts/read/result/?id=3002&testResultId=3002");
const capAfterRoute = bridge.capture();
process.stdout.write(JSON.stringify({
  beforeReset: capAfter7.bridge_telemetry,
  afterReset: capAfterRoute.bridge_telemetry,
}));
"""
        res = subprocess.run(
            [node_bin, "-e", probe_js, str(BRIDGE_JS)],
            capture_output=True, text=True, timeout=15.0,
        )
        assert res.returncode == 0, f"Node recent_errors probe failed:\n{res.stderr}"
        data = json.loads(res.stdout)
        before = data["beforeReset"]
        recent = before["recent_errors"]
        assert len(recent) == 5, f"Expected 5-item ring buffer, got {len(recent)}: {recent}"
        assert before["diagnostics"]["js_errors"] == 7
        assert before["diagnostics"]["total_js_errors"] == 7
        assert [e["stage"] for e in recent] == ["capture_page_title"] * 5
        assert all(e["name"] == "TypeError" and len(e["msg"]) <= 160 for e in recent)
        assert recent[0]["msg"].startswith("err2") and recent[-1]["msg"].startswith("err6")

        joined_msgs = "\n".join(e["msg"] for e in recent)
        assert "[redacted]" in joined_msgs
        for secret in (
            "tok_secret_111", "tkt_secret_222", "alice.secret@example.com", "13812345678",
            "my_super_secret_pwd", "secret_cookie_xyz", "another_secret_token_555", "bob.hidden@example.org",
            "thirdparty noise",
        ):
            assert secret not in joined_msgs, f"Raw credential leaked into recent_errors: {secret!r}"

        after = data["afterReset"]
        assert after["recent_errors"] == []
        assert after["diagnostics"]["js_errors"] == 0
        assert after["diagnostics"]["total_js_errors"] == 7

    def test_js_login_state_diagnostic_reasons(self) -> None:
        logged_in_html = (
            '<div class="style_header-wrap__Wdsd5"><div class="style_login-box__wP3Bh">'
            '<div class="style_personal-center__k91Az"><div class="style_personal-info__p22Bc">'
            '<a href="/ielts/account/userinfo/">个人中心</a><a>退出登录</a></div></div></div></div>'
        )
        ssr_html = (
            '<div class="style_header-wrap__Wdsd5"><div class="style_login-box__wP3Bh">'
            '<div class="style_placeholder__8Yeij"></div></div></div>'
        )

        out_401 = run_bridge_harness(
            {
                "pageUrl": "https://liuxue.koolearn.com/ielts/practice/listen/",
                "html": ssr_html,
                "enableLoginHandler": True,
                "enableAutoCaptureHandler": False,
                "enableMediaHandler": False,
                "actions": [
                    {"type": "fetch", "url": "/chuguoapi/base/user/getInfo", "status": 401, "body": {"code": 401}},
                    {"type": "checkpoint", "name": "after_401"},
                ],
            },
            timeout=15.0,
        )
        assert out_401["checkpoints"]["after_401"]["lastMessage"]["logged_in"] is False
        assert out_401["checkpoints"]["after_401"]["lastMessage"]["reason"] == "api_401"

        out_7206 = run_bridge_harness(
            {
                "pageUrl": "https://liuxue.koolearn.com/ielts/practice/listen/",
                "html": ssr_html,
                "enableLoginHandler": True,
                "enableAutoCaptureHandler": False,
                "enableMediaHandler": False,
                "actions": [
                    {"type": "fetch", "url": "/chuguoapi/base/user/getInfo", "status": 200, "body": {"code": 7206, "message": "not login"}},
                    {"type": "checkpoint", "name": "after_7206"},
                ],
            },
            timeout=15.0,
        )
        assert out_7206["checkpoints"]["after_7206"]["lastMessage"]["logged_in"] is False
        assert out_7206["checkpoints"]["after_7206"]["lastMessage"]["reason"] == "api_7206"

        out_conflict = run_bridge_harness(
            {
                "pageUrl": "https://liuxue.koolearn.com/ielts/practice/listen/",
                "html": logged_in_html,
                "enableLoginHandler": True,
                "enableAutoCaptureHandler": False,
                "enableMediaHandler": False,
                "actions": [
                    {"type": "checkpoint", "name": "dom_in"},
                    {"type": "fetch", "url": "/chuguoapi/base/user/getInfo", "status": 200, "body": {"code": 0, "data": None}},
                    {"type": "checkpoint", "name": "after_conflict"},
                ],
            },
            timeout=15.0,
        )
        assert out_conflict["checkpoints"]["dom_in"]["detect"]["reason"] == "dom_logged_in"
        assert out_conflict["checkpoints"]["after_conflict"]["lastMessage"]["reason"] == "dom_api_conflict"
        assert out_conflict["checkpoints"]["after_conflict"]["detect"]["reason"] == "dom_api_conflict"

    def test_parser_dom_fallback_snapshot_rejects_non_json_redaction_and_media_outcome(
        self, tmp_path: Path
    ) -> None:
        db_path = tmp_path / "parser_v81_obs.db"
        init_db(db_path, timeout=15.0)

        swift_code = f"""
import Foundation
import IELTSData
import IELTSWeb

@main
struct ParserV81ObsHarness {{
    static func main() async throws {{
        let domRows: [[String: Any]] = (1...10).map {{ q in
            [
                "q_num": q,
                "part": 1,
                "question_text": "DOM Question \\(q)",
                "user_answer": "TRUE",
                "correct_answer": "TRUE",
                "is_correct": true,
            ]
        }}
        let domObj: [String: Any] = [
            "source_fingerprint": "koolearn:reading:dom:701",
            "payload": [
                "source_url": "https://liuxue.koolearn.com/ielts/read/result/?id=701",
                "page_title": "Cambridge 18 Test 1 Passage 1",
                "skill_hint": "reading",
                "dom": ["title": "Cambridge 18 Test 1 Passage 1", "question_rows": domRows],
                "network_cache": [],
            ],
        ]
        let domRes = KoolearnCaptureParser.parseWithDiagnostics(payloadData: try JSONSerialization.data(withJSONObject: domObj))
        precondition(domRes.parseSource == "dom_fallback", "Expected dom_fallback, got \\(String(describing: domRes.parseSource))")
        precondition(domRes.diagnostics.contains {{ $0.code == "dom_fallback" && $0.details?["parse_source"] == "dom_fallback" }})
        if case .objectiveTest(let parsedDom) = domRes.draft {{
            precondition(parsedDom.items.count == 10)
        }} else {{
            preconditionFailure("Expected objectiveTest draft for DOM fallback")
        }}

        let snapObj: [String: Any] = [
            "source_fingerprint": "koolearn:listening:unknown:702",
            "payload": [
                "source_url": "https://liuxue.koolearn.com/ielts/listen/result/?id=702&token=url_secret_702",
                "page_title": "Unknown Result Page",
                "skill_hint": "listening",
                "dom": ["title": "Unknown Result Page"],
                "network_cache": [
                    [
                        "url": "https://liuxue.koolearn.com/chuguoapi/ielts/unknown/ping?token=cache_secret_99&id=702",
                        "method": "GET",
                        "status": 200,
                        "body": ["code": 0, "data": ["hello": "world"]],
                    ]
                ],
            ],
        ]
        let snapRes = KoolearnCaptureParser.parseWithDiagnostics(payloadData: try JSONSerialization.data(withJSONObject: snapObj))
        precondition(snapRes.parseSource == "snapshot_fallback")
        precondition(snapRes.parseMeta["parse_source"] == nil)
        precondition(!(snapRes.parseMeta["writing_reject"] ?? "").isEmpty)
        precondition(!(snapRes.parseMeta["objective_reject"] ?? "").isEmpty)
        precondition(!(snapRes.parseMeta["speaking_reject"] ?? "").isEmpty)
        let endpoints = snapRes.parseMeta["cached_endpoints"] ?? ""
        precondition(endpoints.contains("/chuguoapi/ielts/unknown/ping") && !endpoints.contains("cache_secret_99"))
        precondition(snapRes.diagnostics.contains {{ $0.code == "snapshot_fallback" }})

        let rawNonJSON = "<html><body>Error trace Authorization: Bearer super_secret_bearer_888 "
            + "Cookie: xdf_sid=cookie_secret_444 "
            + "https://liuxue.koolearn.com/chuguoapi/test?id=42&token=query_secret_555&ticket=tkt_secret_666 "
            + "email=tester.secret@example.com phone=13912345678</body></html>"
        let sanNonJSON = KoolearnCaptureParser.sanitizeDiagnosticPayloadJSON(from: Data(rawNonJSON.utf8), maxBytes: 2 * 1024 * 1024)
        precondition(!sanNonJSON.contains(#""truncated":true"#), "Small <=2MB non-JSON should not be wrapped as truncated")
        precondition(sanNonJSON.contains("https://liuxue.koolearn.com/chuguoapi/test?id=42"), "Safe URL prefix and param should be preserved")
        for leaked in ["super_secret_bearer_888", "cookie_secret_444", "query_secret_555", "tkt_secret_666", "tester.secret@example.com", "13912345678"] {{
            precondition(!sanNonJSON.contains(leaked), "Raw secret leaked in non-JSON <=2MB output: \\(leaked)")
        }}
        precondition(sanNonJSON.contains("REDACTED") || sanNonJSON.contains("[redacted]"))

        let db = try DatabaseManager(path: {json.dumps(str(db_path))})
        let cachedURL = "https://chuguo-cos.koocdn.com/ielts/v81_cached_hit_p1.mp3"
        let audioBytes = Data([0x49, 0x44, 0x33, 0x03, 0x00, 0x00, 0x00, 0x00, 0x00, 0x01])
        _ = try db.attachmentStore.saveAndRecordCachedMedia(
            data: audioBytes, kind: .audio, preferredExtension: "mp3", remoteURL: cachedURL
        )
        let mediaDraft = CapturedObjectiveTestDraft(
            skill: .listening,
            testName: "Media Cache Hit & Reject Test",
            practicedDate: "2026-12-10",
            rawScore: 1,
            bandScore: nil,
            totalQuestions: 1,
            partBreakdown: ["p1": 1],
            items: [
                CapturedQuestionDraft(qNum: 1, part: 1, questionText: "Q1", userAnswer: "a", correctAnswer: "a", isCorrect: true)
            ],
            captureFingerprint: "koolearn:listening:media-v81",
            sourceUrl: "https://liuxue.koolearn.com/ielts/listen/result/?id=703",
            materials: [
                PracticeMaterialDraft(
                    part: 1, title: "Part 1",
                    contentBlocks: [ContentBlock(id: "b1", label: "1", text: "Transcript")],
                    audioUrl: cachedURL, audioLocalPath: ""
                ),
                PracticeMaterialDraft(
                    part: 2, title: "Part 2",
                    contentBlocks: [ContentBlock(id: "b2", label: "2", text: "Transcript 2")],
                    audioUrl: "https://evil.example.com/p2.mp3?token=media_secret_tok", audioLocalPath: ""
                ),
            ]
        )
        let outcome = await KoolearnMediaDownloader.cacheMediaIfNeeded(
            for: .objectiveTest(mediaDraft), attachmentStore: db.attachmentStore
        )
        precondition(outcome.cacheHitCount == 1, "Expected cacheHitCount == 1, got \\(outcome.cacheHitCount)")
        precondition(outcome.downloadedCount == 0, "Expected downloadedCount == 0, got \\(outcome.downloadedCount)")
        precondition(outcome.cachedCount == outcome.cacheHitCount + outcome.downloadedCount)
        precondition(outcome.rejectedHostCount == 1 && outcome.failedCount == 0)
        precondition(outcome.failures.count == 1)
        precondition(outcome.failures[0].errorCode == "host_not_allowed" && outcome.failures[0].host == "evil.example.com")
        guard let fJSON = outcome.failuresJSON() else {{ preconditionFailure("Expected non-nil failuresJSON") }}
        precondition(fJSON.contains("host_not_allowed") && fJSON.contains("evil.example.com") && !fJSON.contains("media_secret_tok"))
        let sMeta = outcome.summaryMeta()
        precondition(sMeta["media_cache_hit_count"] == "1" && sMeta["media_downloaded_count"] == "0" && sMeta["media_failures"] != nil)

        let synthOutcome = KoolearnMediaDownloader.MediaCacheOutcome(
            draft: .objectiveTest(mediaDraft), cachedCount: 0, failedCount: 0, diagnosticMessage: nil,
            cacheHitCount: 2, downloadedCount: 3
        )
        precondition(synthOutcome.cachedCount == 5 && synthOutcome.cacheHitCount == 2 && synthOutcome.downloadedCount == 3)
        print("OK")
    }}
}}
"""
        assert _run_swift(tmp_path, "parser_v81_obs_harness", swift_code).strip() == "OK"

    def test_purifier_stats_errors_captures_swiper_and_dom_exceptions(self) -> None:
        node_bin = shutil.which("node")
        assert node_bin is not None, "node executable not found"
        src = PURIFIER_SWIFT.read_text(encoding="utf-8")
        obs_fn = src.index("public static func makeObserverUserScript(initiallyEnabled: Bool) -> WKUserScript {")
        os_ = src.index('#"""\n', obs_fn) + len('#"""\n')
        observer_js = src[os_ : src.index('\n        """#', os_)].replace("__INITIAL_ENABLED__", "true")

        probe_js = r"""
const vm = require("vm");
const observerSource = process.argv[1];
const throwingSwiper = {
  nodeType: 1,
  tagName: "DIV",
  isConnected: true,
  className: "swiper style_advert-carousel__abc",
  childElementCount: 0,
  children: [],
  parentElement: null,
  swiper: { autoplay: { running: true, stop() { throw new Error("swiper_stop_boom"); } } },
  getAttribute: () => null,
  setAttribute() {},
  removeAttribute() {},
  matches: () => false,
  closest: () => null,
  querySelector: () => null,
  querySelectorAll: () => [],
};
const body = {
  nodeType: 1,
  tagName: "BODY",
  isConnected: true,
  className: "",
  childElementCount: 1,
  children: [throwingSwiper],
  parentElement: null,
  getAttribute: () => null,
  setAttribute() {},
  removeAttribute() {},
  matches: () => false,
  closest: () => null,
  querySelector: () => null,
  querySelectorAll(sel) {
    if (sel.includes("style_advert-carousel__")) return [throwingSwiper];
    if (sel.includes("style_course-desc__")) throw new TypeError("corrupt_selector_boom");
    return [];
  },
};
throwingSwiper.parentElement = body;
const docEl = { classList: { _s: new Set(["ielts-wb-pure"]), toggle(c, f) { f ? this._s.add(c) : this._s.delete(c); }, contains(c) { return this._s.has(c); } } };
const sandbox = {
  URL, console, performance: { now: () => 10 },
  setTimeout: (fn) => { fn(); return 1; }, clearTimeout() {},
  location: { href: "https://liuxue.koolearn.com/ielts/practice/", hostname: "liuxue.koolearn.com", pathname: "/ielts/practice/" },
  document: { readyState: "complete", visibilityState: "visible", documentElement: docEl, body, addEventListener() {} },
  __ieltsWorkbenchDomObserver: { subscribeBodySubtree() {}, unsubscribeBodySubtree() {} },
  addEventListener() {},
};
sandbox.window = sandbox;
sandbox.globalThis = sandbox;
vm.createContext(sandbox);
vm.runInContext(observerSource, sandbox);
process.stdout.write(JSON.stringify({
  live: sandbox.__ieltsWbPurifierStats,
  getter: sandbox.__ieltsWorkbenchGetPurifierStats(),
}));
"""
        res = subprocess.run(
            [node_bin, "-e", probe_js, observer_js],
            capture_output=True, text=True, timeout=15.0,
        )
        assert res.returncode == 0, f"Node purifier stats.errors probe failed:\n{res.stderr}"
        out = json.loads(res.stdout)
        live = out["live"]
        getter = out["getter"]
        assert live["errors"] >= 2, f"Expected >=2 purifier errors (swiper + collect_matches), got {live}"
        assert getter["errors"] == live["errors"]
        assert "corrupt_selector_boom" in live["lastError"] or "swiper_stop_boom" in live["lastError"]
        assert ":" in live["lastError"]
        for counter_key in ("clutterMarked", "aiCorrectMarked", "modalsHidden", "tabsAutoSwitched"):
            assert live[counter_key] == 0
            assert getter[counter_key] == 0

    def test_purifier_stats_action_counters_increment_once_without_double_counting(self) -> None:
        node_bin = shutil.which("node")
        assert node_bin is not None, "node executable not found"
        src = PURIFIER_SWIFT.read_text(encoding="utf-8")
        obs_fn = src.index("public static func makeObserverUserScript(initiallyEnabled: Bool) -> WKUserScript {")
        os_ = src.index('#"""\n', obs_fn) + len('#"""\n')
        observer_js = src[os_ : src.index('\n        """#', os_)].replace("__INITIAL_ENABLED__", "true")

        probe_js = r"""
const vm = require("vm");
const observerSource = process.argv[1];

function makeNode({ tagName = "DIV", className = "", textContent = "", matchTokens = [], parent = null, children = [], queryMap = {}, onClick = null } = {}) {
  const attrs = Object.create(null);
  const node = {
    nodeType: 1,
    tagName,
    id: "",
    isConnected: true,
    className,
    textContent,
    childElementCount: children.length,
    children,
    parentElement: parent,
    getAttribute(k) { return Object.prototype.hasOwnProperty.call(attrs, k) ? attrs[k] : null; },
    setAttribute(k, v) { attrs[k] = String(v); },
    removeAttribute(k) { delete attrs[k]; },
    matches(sel) { return matchTokens.some((tok) => sel.includes(tok)); },
    closest() { return null; },
    querySelector(sel) {
      for (const [k, v] of Object.entries(queryMap)) {
        if (sel.includes(k)) return Array.isArray(v) ? (v[0] || null) : v;
      }
      return null;
    },
    querySelectorAll(sel) {
      for (const [k, v] of Object.entries(queryMap)) {
        if (sel.includes(k)) return Array.isArray(v) ? v : [v];
      }
      return [];
    },
    click() { if (onClick) onClick(); },
  };
  return node;
}

const aiBtn = makeNode({
  tagName: "BUTTON",
  className: "liuxue-button",
  textContent: "AI写作批改",
  matchTokens: ["liuxue-button"],
});
const answerSearchBar = makeNode({
  tagName: "DIV",
  className: "style_answer-search__abc",
  matchTokens: ["style_answer-search__"],
  queryMap: { "style_correct-status-btn__": makeNode({ tagName: "SPAN" }) },
});
const modalMask = makeNode({
  tagName: "DIV",
  className: "style_modal-mask__abc",
});
const modalPortal = makeNode({
  tagName: "DIV",
  className: "portal-host",
  queryMap: { "style_modal-mask__": modalMask },
});
const promoModal = makeNode({
  tagName: "DIV",
  className: "ant-modal-root",
  textContent: "立即开通VIP解锁高分范文",
  matchTokens: [".ant-modal-root"],
  parent: modalPortal,
  queryMap: { "VipQuickBuyModal_": makeNode({ tagName: "DIV" }) },
});
let myTabClicks = 0;
const vipTab = makeNode({
  tagName: "DIV",
  className: "style_answer-frame-nav__1 style_active__1",
  textContent: "高分范文",
});
const myTab = makeNode({
  tagName: "DIV",
  className: "style_answer-frame-nav__2",
  textContent: "我的作答",
  onClick() { myTabClicks += 1; },
});
const answerWarp = makeNode({
  tagName: "DIV",
  className: "style_answer-warp__abc",
  matchTokens: ["style_answer-warp__"],
  queryMap: { "style_answer-frame-nav__": [vipTab, myTab] },
});

const failingVipTab = makeNode({
  tagName: "DIV",
  className: "style_answer-frame-nav__3 style_active__2",
  textContent: "AI批改报告",
});
const failingMyTab = makeNode({
  tagName: "DIV",
  className: "style_answer-frame-nav__4",
  textContent: "我的作答",
  onClick() { throw new Error("tab_click_boom"); },
});
const failingAnswerWarp = makeNode({
  tagName: "DIV",
  className: "style_answer-warp__fail",
  matchTokens: ["style_answer-warp__"],
  queryMap: { "style_answer-frame-nav__": [failingVipTab, failingMyTab] },
});

const body = makeNode({
  tagName: "BODY",
  children: [aiBtn, answerSearchBar, modalPortal, answerWarp, failingAnswerWarp],
  queryMap: {
    "style_course-desc__": [aiBtn, answerSearchBar, promoModal],
    "style_answer-warp__": [answerWarp, failingAnswerWarp],
  },
});
modalPortal.parentElement = body;
aiBtn.parentElement = body;
answerSearchBar.parentElement = body;
answerWarp.parentElement = body;
failingAnswerWarp.parentElement = body;

const docEl = { classList: { _s: new Set(["ielts-wb-pure"]), toggle(c, f) { f ? this._s.add(c) : this._s.delete(c); }, contains(c) { return this._s.has(c); } } };
const sandbox = {
  URL, console, performance: { now: () => 10 },
  setTimeout: (fn) => { fn(); return 1; }, clearTimeout() {},
  location: { href: "https://liuxue.koolearn.com/ielts/write/result/?id=123", hostname: "liuxue.koolearn.com", pathname: "/ielts/write/result/" },
  document: { readyState: "complete", visibilityState: "visible", documentElement: docEl, body, addEventListener() {} },
  __ieltsWorkbenchDomObserver: { subscribeBodySubtree() {}, unsubscribeBodySubtree() {} },
  addEventListener() {},
};
sandbox.window = sandbox;
sandbox.globalThis = sandbox;
vm.createContext(sandbox);
vm.runInContext(observerSource, sandbox);
const firstStats = sandbox.__ieltsWorkbenchGetPurifierStats();

// Trigger a second full scan via path change to verify already-marked nodes are not double-counted.
sandbox.location.pathname = "/ielts/write/result/2";
sandbox.__ieltsWorkbenchSetPureMode(true);
const secondStats = sandbox.__ieltsWorkbenchGetPurifierStats();

process.stdout.write(JSON.stringify({ firstStats, secondStats, myTabClicks }));
"""
        res = subprocess.run(
            [node_bin, "-e", probe_js, observer_js],
            capture_output=True, text=True, timeout=15.0,
        )
        assert res.returncode == 0, f"Node purifier action counters probe failed:\n{res.stderr}"
        out = json.loads(res.stdout)
        first = out["firstStats"]
        second = out["secondStats"]

        # Marked nodes: aiBtn (1), answerSearchBar (1), promoModal (1), modalMask (1), vipTab (1), failingVipTab (1) = 6
        assert first["clutterMarked"] == 6, f"Unexpected clutterMarked: {first}"
        assert first["aiCorrectMarked"] == 2, f"Unexpected aiCorrectMarked: {first}"
        assert first["modalsHidden"] == 1, f"Unexpected modalsHidden: {first}"
        assert first["tabsAutoSwitched"] == 1, f"Unexpected tabsAutoSwitched: {first}"
        assert first["errors"] == 1, f"Expected 1 auto_switch_tab error, got {first}"
        assert "auto_switch_tab:tab_click_boom" in first["lastError"]
        assert out["myTabClicks"] == 1

        # Re-scanning already-marked nodes must not double-count any counter.
        assert second["fullScans"] == first["fullScans"] + 1
        assert second["clutterMarked"] == first["clutterMarked"]
        assert second["aiCorrectMarked"] == first["aiCorrectMarked"]
        assert second["modalsHidden"] == first["modalsHidden"]
        assert second["tabsAutoSwitched"] == first["tabsAutoSwitched"]


class TestCaptureStageTimingsAndDedupObservability:
    def test_capture_stage_timings_dedup_counters_and_p99_summary(self, tmp_path: Path) -> None:
        db_path = tmp_path / "capture_stage_dedup.db"
        init_db(db_path, timeout=15.0)

        swift_code = f"""
import Foundation
import IELTSData

@main
struct CaptureStageDedupHarness {{
    static func main() async throws {{
        let db = try DatabaseManager(path: {json.dumps(str(db_path))})
        let recorder = ObservabilityRecorder(
            database: db, sessionId: "sess-cap-stage", flushBatchSize: 100, flushIntervalSeconds: 60.0
        )
        let trace = ObsTraceContext.root()
        recorder.recordCaptureStage(stage: .bridgeExtract, durationMs: 12.4, runId: "r1", pageKind: "listening", attemptGroupId: "ag1", trace: trace)
        recorder.recordCaptureStage(stage: .parse, durationMs: 6.8, runId: "r1", pageKind: "listening", attemptGroupId: "ag1", trace: trace)
        recorder.recordCaptureStage(stage: .mediaDownload, durationMs: 88.5, runId: "r1", pageKind: "listening", attemptGroupId: "ag1", trace: trace)
        recorder.recordCaptureStage(stage: .dbCommit, durationMs: 3.2, runId: "r1", pageKind: "listening", attemptGroupId: "ag1", trace: trace)
        recorder.recordCaptureStage(stage: .total, durationMs: 110.9, runId: "r1", pageKind: "listening", attemptGroupId: "ag1", trace: trace)
        recorder.recordCaptureDedup(outcome: .skippedDuplicate, pageKind: "listening", fingerprint: "fp-1", matchKind: "exact_fingerprint", checkMs: 0.75, trace: trace)
        recorder.recordCaptureDedup(outcome: .upgradedInPlace, pageKind: "listening", fingerprint: "fp-2", matchKind: "exact_fingerprint", checkMs: 1.25, trace: trace)
        recorder.recordCaptureDedup(outcome: .rejectedLowerQuality, pageKind: "reading", fingerprint: "fp-3", matchKind: "content_digest", checkMs: 0.90, trace: trace)

        for i in 1...4 {{
            let outcome: ObsCaptureOutcome = i == 1 ? .saved : (i == 2 ? .upgraded : .skippedDuplicate)
            let src = i == 4 ? "dom_fallback" : "api_split"
            recorder.recordCaptureRun(ObsCaptureRunDraft(
                runId: "r-cap-\\(i)",
                sourceUrl: "https://liuxue.koolearn.com/ielts/listen/result/?id=\\(i)",
                pageKind: "listening",
                captureFingerprint: "fp-\\(i)",
                outcome: outcome,
                parseMs: Double(i) * 10.0,
                mediaMs: Double(i) * 25.0,
                dbMs: Double(i) * 2.0,
                metaJSON: ObsCompactJSON.encodeDictionary(trace.metaFields()),
                attemptGroupID: "ag-\\(i)",
                parseSource: src
            ))
        }}
        _ = await recorder.flushNow()
        print(trace.traceId)
    }}
}}
"""
        trace_id = _run_swift(tmp_path, "capture_stage_dedup_harness", swift_code).strip()
        assert trace_id.startswith("tr_")

        perf_cap = run_cli_json(["obs-perf", "--db", str(db_path), "--kind", "capture"], db_path=db_path)
        cap_metrics = {m["metric_name"]: m for m in perf_cap["by_category"]["capture"]}
        for expected in (
            "bridge_extract_ms", "parse_ms", "dedup_check_ms", "media_download_ms",
            "db_commit_ms", "capture_total_ms", "capture_dup_suppressed_count", "capture_upgrade_count",
        ):
            assert expected in cap_metrics, f"Missing capture metric {expected}: {sorted(cap_metrics)}"
        assert cap_metrics["capture_dup_suppressed_count"]["count"] == 2
        assert cap_metrics["capture_upgrade_count"]["count"] == 1
        assert cap_metrics["dedup_check_ms"]["p99"] >= cap_metrics["dedup_check_ms"]["p95"] >= cap_metrics["dedup_check_ms"]["p50"]

        summary = run_cli_json(["obs-summary", "--db", str(db_path)], db_path=db_path)
        cr = summary["capture_runs"]
        assert cr["total_runs"] == 4
        assert cr["upgrade_count"] == 1
        assert cr["skipped_duplicate_count"] == 2
        assert cr["dedup_hit_rate"] == pytest.approx(0.5, abs=1e-4)
        assert cr["p99_parse_ms"] == pytest.approx(40.0, abs=1e-3)
        assert cr["p99_media_ms"] == pytest.approx(100.0, abs=1e-3)
        assert cr["p99_db_ms"] == pytest.approx(8.0, abs=1e-3)
        assert cr["by_parse_source"] == {"api_split": 3, "dom_fallback": 1}

        ux = summary["ux_telemetry"]
        assert ux["capture_dedup_by_outcome"] == {
            "skipped_duplicate": 1, "upgraded_in_place": 1, "rejected_lower_quality": 1
        }

        timeline = run_cli_json(["obs-trace", "--db", str(db_path), "--trace-id", trace_id], db_path=db_path)
        assert timeline["trace_id"] == trace_id
        sources = {e["source"] for e in timeline["entries"]}
        assert sources == {"ui_event", "perf_sample", "capture_run"}
        assert timeline["entry_count"] >= 12

    def test_obs_sanitizer_structured_json_arrays_persist_valid_json_in_capture_and_perf(self, tmp_path: Path) -> None:
        db_path = tmp_path / "structured_json_meta.db"
        init_db(db_path, timeout=15.0)

        swift_code = f"""
import Foundation
import IELTSData
import IELTSWeb

@main
struct Harness {{
    static func main() async throws {{
        let db = try DatabaseManager(path: {json.dumps(str(db_path))})
        let recorder = ObservabilityRecorder(
            database: db, sessionId: "sess-structured-py", flushBatchSize: 100, flushIntervalSeconds: 60.0
        )
        let mediaDraft = CapturedObjectiveTestDraft(
            skill: .listening,
            testName: "Structured Media Failures Test",
            practicedDate: "2026-12-24",
            rawScore: 1,
            bandScore: nil,
            totalQuestions: 1,
            partBreakdown: ["p1": 1],
            items: [
                CapturedQuestionDraft(qNum: 1, part: 1, questionText: "Q1", userAnswer: "a", correctAnswer: "a", isCorrect: true)
            ],
            captureFingerprint: "koolearn:listening:structured-json-1",
            sourceUrl: "https://liuxue.koolearn.com/ielts/listen/result/?id=9101",
            materials: []
        )
        let failures: [KoolearnMediaDownloader.MediaCacheFailureDetail] = (1...10).map {{ idx in
            KoolearnMediaDownloader.MediaCacheFailureDetail(
                kind: idx % 2 == 0 ? "image" : "audio",
                host: "chuguo-cos.koocdn.com",
                path: "/ielts/cambridge19/test4/part\\(idx)/asset_\\(idx).mp3",
                errorCode: idx % 3 == 0 ? "http_503" : "timeout",
                httpStatus: idx % 3 == 0 ? 503 : 504,
                retries: 2,
                detail: "failed https://chuguo-cos.koocdn.com/a\\(idx).mp3?token=PY_MEDIA_TOK_\\(idx)&id=\\(idx) api_key=PY_MEDIA_KEY_\\(idx) user\\(idx)@example.invalid"
            )
        }}
        let outcome = KoolearnMediaDownloader.MediaCacheOutcome(
            draft: .objectiveTest(mediaDraft),
            cachedCount: 0,
            failedCount: failures.count,
            diagnosticMessage: "multiple media failures",
            durationMs: 120.0,
            failures: failures
        )
        recorder.recordPerfSample(
            kind: .capture,
            metricName: "media_download_ms",
            value: 120.0,
            unit: "ms",
            meta: outcome.summaryMeta(maxFailures: 5)
        )

        let bridgeErrors: [CaptureBridgeRecentError] = (1...8).map {{ idx in
            CaptureBridgeRecentError(
                stage: "bridge_stage_\\(idx)",
                name: "BridgeError_\\(idx)",
                msg: "bridge failure token=PY_BRIDGE_TOK_\\(idx) Bearer PY_BRIDGE_BEARER_\\(idx) ops\\(idx)@example.invalid"
            )
        }}
        let captureMetaJSON = CaptureRunContext(
            sourceUrl: "https://liuxue.koolearn.com/ielts/listen/result/?id=9101",
            pageKind: "listening_result",
            recentBridgeErrors: bridgeErrors
        ).makeMetaJSON(extra: outcome.summaryMeta(maxFailures: 10))
        recorder.recordCaptureRun(ObsCaptureRunDraft(
            sessionId: "sess-structured-py",
            sourceUrl: "https://liuxue.koolearn.com/ielts/listen/result/?id=9101",
            pageKind: "listening_result",
            captureFingerprint: "koolearn:listening:structured-json-1",
            outcome: .mediaFailed,
            metaJSON: captureMetaJSON
        ))

        let oversizedFailures: [KoolearnMediaDownloader.MediaCacheFailureDetail] = (1...10).map {{ idx in
            KoolearnMediaDownloader.MediaCacheFailureDetail(
                kind: "audio",
                host: "chuguo-cos.koocdn.com",
                path: "/ielts/oversized/p\\(idx).mp3",
                errorCode: "http_503",
                httpStatus: 503,
                retries: 2,
                detail: "entry-\\(idx) " + String(repeating: "x", count: 480)
            )
        }}
        let oversizedOutcome = KoolearnMediaDownloader.MediaCacheOutcome(
            draft: .objectiveTest(mediaDraft),
            cachedCount: 0,
            failedCount: oversizedFailures.count,
            diagnosticMessage: "oversized failures",
            durationMs: 250.0,
            failures: oversizedFailures
        )
        recorder.recordPerfSample(
            kind: .capture,
            metricName: "media_download_oversized_ms",
            value: 250.0,
            unit: "ms",
            meta: oversizedOutcome.summaryMeta(maxFailures: 10)
        )

        let quoteSafe = ObsSanitizer.sanitizeText(#"{{"msg":"failed token=PY_TAIL_SECRET"}}"#, maxLength: 512)
        precondition(quoteSafe == #"{{"msg":"failed token=REDACTED"}}"#, "Quote not preserved: \\(quoteSafe)")

        _ = await recorder.flushNow()
        print("OK")
    }}
}}
"""
        assert _run_swift(tmp_path, "structured_json_meta_harness", swift_code).strip() == "OK"

        with open_conn(db_path) as conn:
            perf_rows = dict(
                conn.execute(
                    "SELECT metric_name, meta_json FROM obs_perf_samples WHERE session_id = ?",
                    ("sess-structured-py",),
                ).fetchall()
            )
            run_rows = conn.execute(
                "SELECT meta_json FROM obs_capture_runs WHERE session_id = ?",
                ("sess-structured-py",),
            ).fetchall()

        assert "media_download_ms" in perf_rows
        perf_meta = json.loads(perf_rows["media_download_ms"])
        perf_failures_raw = perf_meta["media_failures"]
        assert not perf_failures_raw.endswith("…")
        perf_failures = json.loads(perf_failures_raw)
        assert isinstance(perf_failures, list) and len(perf_failures) == 5
        for secret in ("PY_MEDIA_TOK_", "PY_MEDIA_KEY_", "example.invalid"):
            assert secret not in perf_failures_raw
        assert "token=REDACTED" in perf_failures_raw
        assert "api_key=REDACTED" in perf_failures_raw
        assert "[REDACTED_EMAIL]" in perf_failures_raw

        assert "media_download_oversized_ms" in perf_rows
        oversized_meta = json.loads(perf_rows["media_download_oversized_ms"])
        oversized_raw = oversized_meta["media_failures"]
        assert len(oversized_raw.encode("utf-8")) <= 4096
        assert not oversized_raw.endswith("…")
        oversized_items = json.loads(oversized_raw)
        assert isinstance(oversized_items, list) and 0 < len(oversized_items) < 10

        assert len(run_rows) == 1
        run_meta = json.loads(run_rows[0][0])
        run_failures_raw = run_meta["media_failures"]
        run_bridge_raw = run_meta["recent_bridge_errors"]
        assert not run_failures_raw.endswith("…")
        assert not run_bridge_raw.endswith("…")
        run_failures = json.loads(run_failures_raw)
        run_bridge = json.loads(run_bridge_raw)
        assert isinstance(run_failures, list) and len(run_failures) == 10
        assert isinstance(run_bridge, list) and len(run_bridge) == 8
        for secret in ("PY_MEDIA_TOK_", "PY_MEDIA_KEY_", "PY_BRIDGE_TOK_", "PY_BRIDGE_BEARER_", "example.invalid"):
            assert secret not in run_failures_raw
            assert secret not in run_bridge_raw
        assert "token=REDACTED" in run_bridge_raw
        assert "Bearer REDACTED" in run_bridge_raw
        assert "[REDACTED_EMAIL]" in run_bridge_raw

