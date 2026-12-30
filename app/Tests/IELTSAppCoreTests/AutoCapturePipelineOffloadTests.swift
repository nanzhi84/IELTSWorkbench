import Foundation
import os
import XCTest
import IELTSData
import IELTSViews
import IELTSWeb

final class AutoCapturePipelineOffloadTests: XCTestCase {
    private final class RichnessEventBox: Sendable {
        private let storage = OSAllocatedUnfairLock<[PracticeAutoCaptureCoordinator.RichnessEvaluationEvent]>(initialState: [])

        func append(_ event: PracticeAutoCaptureCoordinator.RichnessEvaluationEvent) {
            storage.withLock { $0.append(event) }
        }

        func snapshot() -> [PracticeAutoCaptureCoordinator.RichnessEvaluationEvent] {
            storage.withLock { $0 }
        }

        func reset() {
            storage.withLock { $0.removeAll() }
        }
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

        let stringReady = await IELTSTestSupport.waitUntil { stringDraft != nil && stringMetrics != nil }
        XCTAssertTrue(stringReady, "String auto-capture should complete asynchronously")

        let dictController = KoolearnWebController()
        var dictDraft: CaptureDraft?
        var dictMetrics: KoolearnWebController.AutoCaptureWorkerThreadMetrics?
        dictController.onAutoCaptureWorkerMetricsForTesting = { dictMetrics = $0 }
        dictController.onAutoCaptureDetectedWithContext = { draft, _, _ in dictDraft = draft }
        dictController.receiveAutoCaptureMessage(envelope)

        let dictReady = await IELTSTestSupport.waitUntil { dictDraft != nil && dictMetrics != nil }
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
        let snapDone = await IELTSTestSupport.waitUntil { metrics != nil }
        XCTAssertTrue(snapDone)
        XCTAssertEqual(metrics?.encodedOffMainThread, true)
        XCTAssertEqual(metrics?.auditedOffMainThread, true)
        XCTAssertEqual(metrics?.usedPrecomputedAudit, true)

        // Invalid fallback dictionaries must be rejected off @MainActor without overwriting failure cache
        // or cancelling an in-flight parse for the same source_fingerprint.
        let tempDir = try makeTempDirectory(prefix: "auto-capture-invalid-dict")
        let db = try DatabaseManager(path: tempDir.appending(component: "test.db", directoryHint: .notDirectory).path)
        let recorder = ObservabilityRecorder(
            database: db, sessionId: "sess-invalid-dict", flushBatchSize: 100, flushIntervalSeconds: 60.0
        )
        controller.observabilityRecorder = recorder

        let validEnvelope = sampleObjectiveEnvelope(resultId: 88403)
        var completedDraft: CaptureDraft?
        var observedMetrics: [KoolearnWebController.AutoCaptureWorkerThreadMetrics] = []
        controller.onAutoCaptureWorkerMetricsForTesting = { observedMetrics.append($0) }
        controller.onAutoCaptureDetectedWithContext = { draft, _, _ in completedDraft = draft }
        controller.receiveAutoCaptureMessage(validEnvelope)
        controller.receiveAutoCaptureMessage(["source_fingerprint": "koolearn:listening:result:88403", "bad": Date()])
        let bothCompleted = await IELTSTestSupport.waitUntil {
            completedDraft != nil
                && observedMetrics.count >= 2
                && recorder.recentErrorEvents(limit: 10).contains { $0.code == "ipc_invalid_json_object" }
        }
        XCTAssertTrue(bothCompleted, "Invalid fallback dict must be rejected off @MainActor without cancelling in-flight parse")
        XCTAssertTrue(
            observedMetrics.contains { $0.encodedOffMainThread && !$0.auditedOffMainThread },
            "Invalid fallback dict must be validated and rejected off @MainActor"
        )
        XCTAssertTrue(
            observedMetrics.contains { $0.encodedOffMainThread && $0.auditedOffMainThread && $0.usedPrecomputedAudit },
            "Valid in-flight dict must still complete encoding and auditing off @MainActor"
        )
    }

    private func makeListeningDraft(
        resultId: Int,
        questionCount: Int = 2,
        audioLocalPath: String = "",
        sourceUrl: String? = nil
    ) -> CapturedObjectiveTestDraft {
        let items = (1...questionCount).map { q in
            CapturedQuestionDraft(
                qNum: q, part: 1, questionType: "gap_fill",
                questionText: "Question \(q)", userAnswer: "ans\(q)", correctAnswer: "ans\(q)", isCorrect: true
            )
        }
        return CapturedObjectiveTestDraft(
            skill: .listening,
            testName: "剑18 Test \(resultId)",
            practicedDate: "2026-12-24",
            rawScore: questionCount,
            bandScore: nil,
            totalQuestions: questionCount,
            partBreakdown: ["p1": questionCount],
            items: items,
            captureFingerprint: "koolearn:listening:result:\(resultId)",
            sourceUrl: sourceUrl ?? "https://liuxue.koolearn.com/ielts/listen/result/?test=\(resultId)",
            materials: [
                PracticeMaterialDraft(
                    part: 1,
                    title: "Section 1",
                    contentBlocks: [ContentBlock(id: "p1-b1", label: "A", text: "Listening transcript")],
                    audioUrl: "https://daxue-oss.koocdn.com/audio_\(resultId).mp3",
                    audioLocalPath: audioLocalPath
                )
            ]
        )
    }

    @MainActor
    func testCoordinatorOffloadsRichnessEvaluationInDetectionAndActivateSheet() async throws {
        PracticeAutoCaptureSession.shared.clearAllDismissed()
        defer { PracticeAutoCaptureSession.shared.clearAllDismissed() }

        let tempDir = try makeTempDirectory(prefix: "coord-richness-offload")

        let db = try DatabaseManager(path: tempDir.appending(component: "test.db", directoryHint: .notDirectory).path)
        let audioRel = try db.attachmentStore.saveAttachment(
            data: Data("ID3\u{03}\u{00}\u{00}audio".utf8), kind: .audio, preferredExtension: "mp3"
        )
        let cachedDraft = makeListeningDraft(resultId: 9101, questionCount: 2, audioLocalPath: audioRel)
        let expectedCachedScore = CaptureRichnessScore.evaluate(.objectiveTest(cachedDraft), attachmentStore: db.attachmentStore)
        XCTAssertEqual(expectedCachedScore.cachedMediaCount, 1)

        let eventBox = RichnessEventBox()
        var presented: [(UUID, CaptureDraft, CaptureRunContext?)] = []
        let coord = PracticeAutoCaptureCoordinator()
        coord.onRichnessEvaluatedForTesting = { eventBox.append($0) }
        coord.configure(
            webController: nil, databaseManager: db, observabilityRecorder: nil,
            isActive: true, isPresentingSheet: false,
            dismissalWatchdogNanoseconds: 100_000_000, postDismissDrainDelayNanoseconds: 10_000_000,
            onPresentDraft: { presented.append(($0, $1, $2)) }
        )

        // 1. handleAutoCaptureDetected evaluates richness off MainActor before presenting
        coord.handleAutoCaptureDetected(draft: .objectiveTest(cachedDraft), fingerprint: cachedDraft.captureFingerprint)
        let didPresent = await IELTSTestSupport.waitUntil { presented.count == 1 }
        XCTAssertTrue(didPresent, "Auto-capture draft should present after off-main richness evaluation")

        let detectEvents = eventBox.snapshot().filter { $0.source == .autoCaptureDetected }
        XCTAssertEqual(detectEvents.count, 1)
        XCTAssertEqual(detectEvents.first?.evaluatedOffMainThread, true)
        XCTAssertEqual(detectEvents.first?.score, expectedCachedScore)

        coord.handleSheetCancelled(sheetId: presented[0].0, trigger: "cancel_button", expectDismissCallback: false)
        PracticeAutoCaptureSession.shared.clearAllDismissed()
        eventBox.reset()

        // 2. activateSheet (via beginManualSheetPresentation) initializes with zero-I/O baseline
        //    and refines activeSheet.richness off MainActor.
        let missingAudioDraft = makeListeningDraft(
            resultId: 9102, questionCount: 2, audioLocalPath: "attachments/audio/missing_9102.mp3"
        )
        let resolvedCachedDraft = makeListeningDraft(
            resultId: 9102, questionCount: 2, audioLocalPath: audioRel
        )
        let manualSheetId = UUID()
        coord.beginManualSheetPresentation(sheetId: manualSheetId, draft: .objectiveTest(missingAudioDraft), runContext: nil)
        XCTAssertTrue(coord.isPresentingSheet)

        let sheetEvalDone = await IELTSTestSupport.waitUntil {
            eventBox.snapshot().contains { $0.source == .activateSheet }
        }
        XCTAssertTrue(sheetEvalDone, "activateSheet should evaluate richness off MainActor")
        let sheetEvent = try XCTUnwrap(eventBox.snapshot().first { $0.source == .activateSheet })
        XCTAssertTrue(sheetEvent.evaluatedOffMainThread)
        XCTAssertEqual(sheetEvent.score.cachedMediaCount, 0)

        // Because activeSheet.richness was updated to cachedMediaCount == 0,
        // a same-identity draft with cachedMediaCount == 1 is strictly richer and gets enqueued rather than skipped.
        coord.handleAutoCaptureDetected(
            draft: .objectiveTest(resolvedCachedDraft), fingerprint: resolvedCachedDraft.captureFingerprint
        )
        let enqueuedRicher = await IELTSTestSupport.waitUntil { coord.pendingQueueCount == 1 }
        XCTAssertTrue(enqueuedRicher, "Richer draft with cached audio should enqueue after activeSheet richness update")
        coord.cancelPendingWork()
    }

    @MainActor
    func testHandleSheetSavedEvaluatesOnceOffMainWhenNilAndZeroTimesWhenPrecomputed() async throws {
        PracticeAutoCaptureSession.shared.clearAllDismissed()
        defer { PracticeAutoCaptureSession.shared.clearAllDismissed() }

        let tempDir = try makeTempDirectory(prefix: "coord-save-single-eval")

        let db = try DatabaseManager(path: tempDir.appending(component: "test.db", directoryHint: .notDirectory).path)
        let audioRel = try db.attachmentStore.saveAttachment(
            data: Data("ID3\u{03}\u{00}\u{00}audio".utf8), kind: .audio, preferredExtension: "mp3"
        )

        let eventBox = RichnessEventBox()
        let coord = PracticeAutoCaptureCoordinator()
        coord.onRichnessEvaluatedForTesting = { eventBox.append($0) }
        coord.configure(
            webController: nil, databaseManager: db, observabilityRecorder: nil,
            isActive: true, isPresentingSheet: false,
            dismissalWatchdogNanoseconds: 250_000_000, postDismissDrainDelayNanoseconds: 100_000_000,
            onPresentDraft: { _, _, _ in }
        )

        // Case A: handleSheetSaved with richness == nil evaluates once off MainActor and prunes queue.
        let lowerA = makeListeningDraft(resultId: 9201, questionCount: 1, audioLocalPath: "")
        let richerA = makeListeningDraft(resultId: 9201, questionCount: 2, audioLocalPath: audioRel)
        let sheetA = UUID()
        coord.beginManualSheetPresentation(sheetId: sheetA, draft: .objectiveTest(lowerA), runContext: nil)
        let activateADone = await IELTSTestSupport.waitUntil { eventBox.snapshot().contains { $0.source == .activateSheet } }
        XCTAssertTrue(activateADone)

        coord.handleAutoCaptureDetected(draft: .objectiveTest(richerA), fingerprint: richerA.captureFingerprint)
        let queuedA = await IELTSTestSupport.waitUntil { coord.pendingQueueCount == 1 }
        XCTAssertTrue(queuedA)
        eventBox.reset()

        coord.handleSheetSaved(
            sheetId: sheetA, draft: .objectiveTest(richerA), fingerprint: richerA.captureFingerprint,
            richness: nil, expectDismissCallback: true
        )
        let prunedA = await IELTSTestSupport.waitUntil { coord.pendingQueueCount == 0 && !eventBox.snapshot().isEmpty }
        XCTAssertTrue(prunedA, "Direct handleSheetSaved(richness: nil) should prune queue after off-main evaluation")
        let saveEventsA = eventBox.snapshot()
        XCTAssertEqual(saveEventsA.count, 1, "handleSheetSaved(richness: nil) must evaluate richness exactly once")
        XCTAssertEqual(saveEventsA.first?.source, .handleSheetSaved)
        XCTAssertEqual(saveEventsA.first?.evaluatedOffMainThread, true)
        XCTAssertEqual(saveEventsA.first?.score.cachedMediaCount, 1)

        coord.handleSheetDidFinishDismissing(trigger: "sheet_dismiss")
        eventBox.reset()

        // Case B: handleSheetSaved with precomputed richness performs 0 evaluations and prunes synchronously.
        let lowerB = makeListeningDraft(resultId: 9202, questionCount: 1, audioLocalPath: "")
        let richerB = makeListeningDraft(resultId: 9202, questionCount: 2, audioLocalPath: audioRel)
        let sheetB = UUID()
        coord.beginManualSheetPresentation(sheetId: sheetB, draft: .objectiveTest(lowerB), runContext: nil)
        let activateBDone = await IELTSTestSupport.waitUntil { eventBox.snapshot().contains { $0.source == .activateSheet } }
        XCTAssertTrue(activateBDone)

        coord.handleAutoCaptureDetected(draft: .objectiveTest(richerB), fingerprint: richerB.captureFingerprint)
        let queuedB = await IELTSTestSupport.waitUntil { coord.pendingQueueCount == 1 }
        XCTAssertTrue(queuedB)

        let precomputed = CaptureRichnessScore.evaluate(.objectiveTest(richerB), attachmentStore: db.attachmentStore)
        eventBox.reset()

        coord.handleSheetSaved(
            sheetId: sheetB, draft: .objectiveTest(richerB), fingerprint: richerB.captureFingerprint,
            richness: precomputed, expectDismissCallback: true
        )
        XCTAssertEqual(coord.pendingQueueCount, 0, "Precomputed richness should prune queue synchronously")
        XCTAssertTrue(eventBox.snapshot().isEmpty, "Precomputed richness must trigger 0 evaluations in coordinator")
        coord.cancelPendingWork()
    }

    @MainActor
    func testPendingRichnessEvaluationCancelsOnCancelPendingWorkAndExplicitReload() async throws {
        PracticeAutoCaptureSession.shared.clearAllDismissed()
        defer { PracticeAutoCaptureSession.shared.clearAllDismissed() }

        let tempDir = try makeTempDirectory(prefix: "coord-richness-cancel")

        let db = try DatabaseManager(path: tempDir.appending(component: "test.db", directoryHint: .notDirectory).path)
        var presented: [(UUID, CaptureDraft, CaptureRunContext?)] = []
        let coord = PracticeAutoCaptureCoordinator()
        coord.configure(
            webController: nil, databaseManager: db, observabilityRecorder: nil,
            isActive: true, isPresentingSheet: false,
            onPresentDraft: { presented.append(($0, $1, $2)) }
        )

        // 1. cancelPendingWork cancels in-flight richness evaluation before presentation.
        let draftCancel = makeListeningDraft(resultId: 9301)
        coord.handleAutoCaptureDetected(draft: .objectiveTest(draftCancel), fingerprint: draftCancel.captureFingerprint)
        coord.cancelPendingWork()
        try? await Task.sleep(for: .milliseconds(80), clock: .suspending)
        XCTAssertTrue(presented.isEmpty, "Cancelled richness evaluation must not present a sheet")
        XCTAssertEqual(coord.pendingQueueCount, 0)

        // 2. handleExplicitReload cancels only matching route's in-flight richness evaluation.
        let urlA = "https://liuxue.koolearn.com/ielts/listen/result/?test=9302"
        let urlB = "https://liuxue.koolearn.com/ielts/listen/result/?test=9303"
        let draftA = makeListeningDraft(resultId: 9302, sourceUrl: urlA)
        let draftB = makeListeningDraft(resultId: 9303, sourceUrl: urlB)

        coord.handleAutoCaptureDetected(draft: .objectiveTest(draftA), fingerprint: draftA.captureFingerprint)
        coord.handleAutoCaptureDetected(draft: .objectiveTest(draftB), fingerprint: draftB.captureFingerprint)
        coord.handleExplicitReload(routeURL: URL(string: urlA))

        let presentedB = await IELTSTestSupport.waitUntil { presented.count == 1 }
        XCTAssertTrue(presentedB, "Unrelated route B must still complete and present")
        try? await Task.sleep(for: .milliseconds(80), clock: .suspending)
        XCTAssertEqual(presented.count, 1, "Reloaded route A must stay cancelled and never present")
        XCTAssertEqual(coord.pendingQueueCount, 0)
        if case .objectiveTest(let obj) = presented[0].1 {
            XCTAssertEqual(obj.captureFingerprint, draftB.captureFingerprint)
        } else {
            XCTFail("Expected objectiveTest draft for route B")
        }
        coord.cancelPendingWork()
    }

    @MainActor
    func testThirtyTurnSpeakingDraftEvaluatesSixtyLocalAttachmentsOffMainThread() async throws {
        PracticeAutoCaptureSession.shared.clearAllDismissed()
        defer { PracticeAutoCaptureSession.shared.clearAllDismissed() }

        let tempDir = try makeTempDirectory(prefix: "coord-speaking-30turns")

        let db = try DatabaseManager(path: tempDir.appending(component: "test.db", directoryHint: .notDirectory).path)
        var questions: [CapturedSpeakingQuestionDraft] = []
        questions.reserveCapacity(30)
        for i in 1...30 {
            let qAudio = try db.attachmentStore.saveAttachment(
                data: Data("ID3q\(i)-payload".utf8), kind: .audio, preferredExtension: "mp3"
            )
            let uAudio = try db.attachmentStore.saveAttachment(
                data: Data("ID3u\(i)-payload".utf8), kind: .audio, preferredExtension: "mp3"
            )
            let part = i <= 10 ? 1 : (i <= 20 ? 2 : 3)
            questions.append(
                CapturedSpeakingQuestionDraft(
                    part: part,
                    turnOrder: i,
                    sourceQuestionKey: "ielts--c18_ky_t1__\(i)",
                    examinerQuestion: "Speaking question \(i)?",
                    questionAudioUrl: "https://daxue-oss.koocdn.com/q_\(i).mp3",
                    questionAudioLocalPath: qAudio,
                    userAudioUrl: "https://daxue-oss.koocdn.com/u_\(i).mp3",
                    userAudioLocalPath: uAudio
                )
            )
        }

        let speakingDraft = CapturedSpeakingDraft(
            topicTitle: "剑18 Test 1 Speaking Full Mock",
            partScope: "full",
            practicedDate: "2026-12-24",
            questions: questions,
            captureFingerprint: "koolearn:speaking:result:9401",
            sourceUrl: "https://liuxue.koolearn.com/ielts/speak/result/?test=9401"
        )
        let expectedScore = CaptureRichnessScore.evaluate(.speaking(speakingDraft), attachmentStore: db.attachmentStore)
        XCTAssertEqual(expectedScore.itemCount, 30)
        XCTAssertEqual(expectedScore.tier, 3)
        XCTAssertEqual(expectedScore.cachedMediaCount, 60)

        let eventBox = RichnessEventBox()
        var savedCount = 0
        let coord = PracticeAutoCaptureCoordinator()
        coord.onRichnessEvaluatedForTesting = { eventBox.append($0) }
        coord.configure(
            webController: nil, databaseManager: db, observabilityRecorder: nil,
            isActive: true, isPresentingSheet: false,
            onPresentDraft: { _, _, _ in },
            onSpeakingAutoSaved: { _, _, _, _, _ in savedCount += 1 }
        )

        coord.handleAutoCaptureDetected(draft: .speaking(speakingDraft), fingerprint: speakingDraft.captureFingerprint)
        let saved = await IELTSTestSupport.waitUntil(timeout: 8.0) { savedCount == 1 }
        XCTAssertTrue(saved, "30-turn speaking draft should complete silent auto-save")

        let events = eventBox.snapshot()
        XCTAssertEqual(events.map(\.source), [.autoCaptureDetected, .silentSpeakingSave])
        XCTAssertTrue(events.allSatisfy(\.evaluatedOffMainThread), "All speaking richness evaluations must run off MainActor")
        XCTAssertTrue(events.allSatisfy { $0.score == expectedScore })
        coord.cancelPendingWork()
    }

    func testIdentityHintsIgnoresRemovedExtraKeysAlongsideActiveHints() throws {
        let activeHints: [String: Any] = [
            "skill": "listening",
            "canonical_url": "https://liuxue.koolearn.com/ielts/listen/result/?test=88409",
            "entity_id": "entity_88409",
            "result_id": "88409",
            "result_id_2": "88410",
            "is_mock": false,
            "task_type": "",
            "serial_number": "sn_88409",
            "title_candidates": ["剑18 Test 1"],
        ]
        var hintsWithExtra = activeHints
        hintsWithExtra["host_normalized"] = "liuxue.koolearn.com"
        hintsWithExtra["writing_note_id"] = "note_88409"
        hintsWithExtra["part_keys"] = ["part:1", "part:2"]

        func makeEnvelope(hints: [String: Any]) -> [String: Any] {
            var envelope = sampleObjectiveEnvelope(resultId: 88409)
            if var payload = envelope["payload"] as? [String: Any] {
                payload["skill_hint"] = ""
                payload["identity_hints"] = hints
                envelope["payload"] = payload
            }
            return envelope
        }

        let baselineData = try JSONSerialization.data(
            withJSONObject: makeEnvelope(hints: activeHints),
            options: [.sortedKeys]
        )
        let extraKeysData = try JSONSerialization.data(
            withJSONObject: makeEnvelope(hints: hintsWithExtra),
            options: [.sortedKeys]
        )

        let baselineParse = KoolearnCaptureParser.parseWithDiagnostics(payloadData: baselineData)
        let extraKeysParse = KoolearnCaptureParser.parseWithDiagnostics(payloadData: extraKeysData)

        XCTAssertNil(extraKeysParse.errorCode)
        XCTAssertEqual(extraKeysParse.diagnostics, baselineParse.diagnostics)
        XCTAssertEqual(extraKeysParse.canonicalIdentity, baselineParse.canonicalIdentity)
        XCTAssertEqual(extraKeysParse.qualityAudit, baselineParse.qualityAudit)

        guard case .objectiveTest(let baselineDraft) = baselineParse.draft,
              case .objectiveTest(let extraKeysDraft) = extraKeysParse.draft else {
            return XCTFail("Expected objectiveTest drafts for both baseline and extra identity_hints payloads")
        }

        XCTAssertEqual(extraKeysDraft.skill, .listening)
        XCTAssertEqual(extraKeysDraft.skill, baselineDraft.skill)
        XCTAssertEqual(extraKeysDraft.testName, baselineDraft.testName)
        XCTAssertEqual(extraKeysDraft.items.count, baselineDraft.items.count)
        XCTAssertEqual(extraKeysDraft.captureFingerprint, baselineDraft.captureFingerprint)
        XCTAssertEqual(extraKeysDraft.sourceUrl, baselineDraft.sourceUrl)
    }
}
