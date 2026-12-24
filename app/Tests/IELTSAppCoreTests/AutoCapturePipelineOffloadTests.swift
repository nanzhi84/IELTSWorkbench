import Foundation
import XCTest
import IELTSData
import IELTSWeb

final class AutoCapturePipelineOffloadTests: XCTestCase {
    @MainActor
    private func waitUntil(
        timeout: TimeInterval = 5.0,
        pollNs: UInt64 = 15_000_000,
        _ predicate: @MainActor () -> Bool
    ) async -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if predicate() { return true }
            try? await Task.sleep(nanoseconds: pollNs)
        }
        return predicate()
    }

    private func sampleObjectiveEnvelope(resultId: Int = 88401) -> [String: Any] {
        [
            "source_fingerprint": "koolearn:listening:result:\(resultId)",
            "bridge_telemetry": [
                "attempt_group_id": "ag_test_offload_\(resultId)",
                "js_retries": 0,
                "trigger_source": "network:objective_result",
                "completeness_tier": 3,
                "js_capture_ms": 12.5,
                "payload_bytes": 1024,
            ],
            "payload": [
                "source_url": "https://liuxue.koolearn.com/ielts/listen/result/?test=\(resultId)",
                "page_title": "剑18 Test 1 听力解析",
                "skill_hint": "listening",
                "source_fingerprint": "koolearn:listening:result:\(resultId)",
                "dom": [
                    "title": "剑18 Test 1",
                    "score_summary": "26/40",
                    "question_rows": [
                        ["q_num": 1, "part": 1, "user_answer": "45", "correct_answer": "45", "is_correct": true],
                        ["q_num": 2, "part": 1, "user_answer": "Kemp", "correct_answer": "Kemp", "is_correct": true],
                    ],
                ],
                "network_cache": [
                    [
                        "url": "https://liuxue.koolearn.com/chuguoapi/ielts/direct/result?testResultId=\(resultId)",
                        "method": "GET",
                        "status": 200,
                        "timestamp": "2026-12-24T00:00:00Z",
                        "body": [
                            "paperName": "剑18 Test 1",
                            "questions": [
                                [
                                    "q_num": 1,
                                    "part": 1,
                                    "question_type": "gap_fill",
                                    "question_text": "Write ONE NUMBER for Question 1.",
                                    "user_answer": "45",
                                    "correct_answer": "45",
                                ],
                                [
                                    "q_num": 2,
                                    "part": 1,
                                    "question_type": "gap_fill",
                                    "question_text": "Write ONE WORD for Question 2.",
                                    "user_answer": "Kemp",
                                    "correct_answer": "Kemp",
                                ],
                            ],
                        ],
                    ]
                ],
                "pinned_cache": [],
            ],
        ]
    }

    @MainActor
    func testStringAndDictionaryBodiesProduceIdenticalIdentityAndAuditOffMainActor() async throws {
        let envelope = sampleObjectiveEnvelope(resultId: 88401)
        let jsonData = try JSONSerialization.data(withJSONObject: envelope, options: [.sortedKeys])
        let jsonString = try XCTUnwrap(String(data: jsonData, encoding: .utf8))

        let stringController = KoolearnWebController()
        var stringDraft: CaptureDraft?
        var stringMetrics: KoolearnWebController.AutoCaptureWorkerThreadMetrics?
        stringController.onAutoCaptureWorkerMetricsForTesting = { stringMetrics = $0 }
        stringController.onAutoCaptureDetectedWithContext = { draft, _, _ in stringDraft = draft }
        stringController.receiveAutoCaptureMessage(jsonString)

        let stringReady = await waitUntil { stringDraft != nil && stringMetrics != nil }
        XCTAssertTrue(stringReady, "String auto-capture should complete asynchronously")

        let dictController = KoolearnWebController()
        var dictDraft: CaptureDraft?
        var dictMetrics: KoolearnWebController.AutoCaptureWorkerThreadMetrics?
        dictController.onAutoCaptureWorkerMetricsForTesting = { dictMetrics = $0 }
        dictController.onAutoCaptureDetectedWithContext = { draft, _, _ in dictDraft = draft }
        dictController.receiveAutoCaptureMessage(envelope)

        let dictReady = await waitUntil { dictDraft != nil && dictMetrics != nil }
        XCTAssertTrue(dictReady, "Dictionary auto-capture should complete asynchronously")

        let unwrappedStringDraft = try XCTUnwrap(stringDraft)
        let unwrappedDictDraft = try XCTUnwrap(dictDraft)

        let expectedIdentity = CaptureCanonicalIdentity.compute(for: unwrappedStringDraft)
        let dictIdentity = CaptureCanonicalIdentity.compute(for: unwrappedDictDraft)
        XCTAssertEqual(expectedIdentity, dictIdentity)

        let expectedAudit = CaptureQualityAuditor.audit(draft: unwrappedStringDraft, richnessBefore: nil)
        let dictAudit = CaptureQualityAuditor.audit(draft: unwrappedDictDraft, richnessBefore: nil)
        XCTAssertEqual(expectedAudit, dictAudit)

        let directParse = KoolearnCaptureParser.parseWithDiagnostics(payloadData: jsonData)
        XCTAssertEqual(directParse.canonicalIdentity, expectedIdentity)
        XCTAssertEqual(directParse.qualityAudit, expectedAudit)

        XCTAssertEqual(
            stringMetrics,
            KoolearnWebController.AutoCaptureWorkerThreadMetrics(
                encodedOffMainThread: true,
                auditedOffMainThread: true,
                usedPrecomputedIdentity: true,
                usedPrecomputedAudit: true
            )
        )
        XCTAssertEqual(
            dictMetrics,
            KoolearnWebController.AutoCaptureWorkerThreadMetrics(
                encodedOffMainThread: true,
                auditedOffMainThread: true,
                usedPrecomputedIdentity: true,
                usedPrecomputedAudit: true
            )
        )
    }

    @MainActor
    func testSnapshotFallbackAndInvalidDictionaryOffloadOffMainActor() async throws {
        let snapshotEnvelope: [String: Any] = [
            "source_fingerprint": "koolearn:listening:result:88402",
            "payload": [
                "source_url": "https://liuxue.koolearn.com/ielts/listen/result/?test=88402",
                "page_title": "Empty Page",
                "skill_hint": "listening",
                "dom": [:],
                "network_cache": [],
            ],
        ]
        let snapData = try JSONSerialization.data(withJSONObject: snapshotEnvelope)
        let snapParse = KoolearnCaptureParser.parseWithDiagnostics(payloadData: snapData)
        guard case .snapshot(let snapshot) = snapParse.draft else {
            return XCTFail("Expected snapshot fallback draft")
        }
        XCTAssertEqual(snapParse.qualityAudit, CaptureQualityAuditor.auditSnapshot(snapshot, richnessBefore: nil))

        let controller = KoolearnWebController()
        var metrics: KoolearnWebController.AutoCaptureWorkerThreadMetrics?
        controller.onAutoCaptureWorkerMetricsForTesting = { metrics = $0 }
        controller.receiveAutoCaptureMessage(String(decoding: snapData, as: UTF8.self))
        let snapDone = await waitUntil { metrics != nil }
        XCTAssertTrue(snapDone)
        XCTAssertEqual(metrics?.encodedOffMainThread, true)
        XCTAssertEqual(metrics?.auditedOffMainThread, true)
        XCTAssertEqual(metrics?.usedPrecomputedAudit, true)

        // Invalid fallback dictionaries must be rejected synchronously before overwriting failure cache
        // or cancelling an in-flight parse for the same source_fingerprint.
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("auto-capture-invalid-dict-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }
        let db = try DatabaseManager(path: tempDir.appendingPathComponent("test.db").path)
        let recorder = ObservabilityRecorder(
            database: db, sessionId: "sess-invalid-dict", flushBatchSize: 100, flushIntervalSeconds: 60.0
        )
        controller.observabilityRecorder = recorder

        let validEnvelope = sampleObjectiveEnvelope(resultId: 88403)
        var completedDraft: CaptureDraft?
        var completedMetrics: KoolearnWebController.AutoCaptureWorkerThreadMetrics?
        controller.onAutoCaptureWorkerMetricsForTesting = { completedMetrics = $0 }
        controller.onAutoCaptureDetectedWithContext = { draft, _, _ in completedDraft = draft }
        controller.receiveAutoCaptureMessage(validEnvelope)
        controller.receiveAutoCaptureMessage(["source_fingerprint": "koolearn:listening:result:88403", "bad": Date()])
        let validStillCompleted = await waitUntil { completedDraft != nil && completedMetrics != nil }
        XCTAssertTrue(validStillCompleted, "Invalid fallback dict must not cancel in-flight parse of the same taskKey")
        XCTAssertTrue(
            recorder.recentErrorEvents(limit: 10).contains { $0.code == "ipc_invalid_json_object" },
            "Invalid fallback dict must synchronously record ipc_invalid_json_object failure"
        )
        XCTAssertEqual(completedMetrics?.encodedOffMainThread, true)
        XCTAssertEqual(completedMetrics?.auditedOffMainThread, true)
        XCTAssertEqual(completedMetrics?.usedPrecomputedAudit, true)
    }
}
