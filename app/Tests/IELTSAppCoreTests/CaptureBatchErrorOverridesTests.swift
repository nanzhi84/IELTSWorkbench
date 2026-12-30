import Foundation
import IELTSData
import IELTSViews
import XCTest

final class CaptureBatchErrorOverridesTests: XCTestCase {
    private var tempDir: URL!

    override func setUpWithError() throws {
        try super.setUpWithError()
        tempDir = try makeTempDirectory(prefix: "ielts-batch-error-overrides")
    }

    private func makeObjectiveDraft(
        skill: Skill = .listening,
        testName: String,
        practicedDate: String = "2026-12-20",
        questionCount: Int = 10,
        answerPrefix: String = "ans",
        correctLimit: Int = 6,
        captureFingerprint: String,
        sourceUrl: String
    ) -> CapturedObjectiveTestDraft {
        let items: [CapturedQuestionDraft] = (1...questionCount).map { q in
            let part = min(4, ((q - 1) / 10) + 1)
            let isCorrect = q <= correctLimit
            return CapturedQuestionDraft(
                qNum: q,
                part: part,
                questionType: "gap_fill",
                questionText: "Question \(q) stem text",
                userAnswer: isCorrect ? "correct_\(q)" : "\(answerPrefix)_\(q)",
                correctAnswer: "correct_\(q)",
                isCorrect: isCorrect,
                isGuessed: false
            )
        }
        return CapturedObjectiveTestDraft(
            skill: skill,
            testName: testName,
            practicedDate: practicedDate,
            rawScore: min(correctLimit, questionCount),
            bandScore: questionCount >= BandCalculator.fullTestMinimumQuestions ? 6.5 : nil,
            totalQuestions: questionCount,
            partBreakdown: ["p1": min(correctLimit, questionCount)],
            items: items,
            captureFingerprint: captureFingerprint,
            sourceUrl: sourceUrl
        )
    }

    func testSaveCaptureDraftBatchesMultipleManualErrorOverridesInSingleTransaction() throws {
        let dbURL = tempDir.appending(component: "batch_new_save.db", directoryHint: .notDirectory)
        let db = try DatabaseManager(path: dbURL.path(percentEncoded: false))
        defer { db.close() }

        let draft = makeObjectiveDraft(
            skill: .listening,
            testName: "C18 Test 1 Part 1",
            questionCount: 5,
            correctLimit: 2,
            captureFingerprint: "koolearn:listening:result:51001",
            sourceUrl: "https://liuxue.koolearn.com/ielts/listen/result/?test=51001"
        )
        let overrides: [Int: String] = [
            3: "  distractor_trap  ",
            4: "spelling_form",
            5: "   ",
            999: "vocab_blocker",
        ]

        let mutationBefore = db.currentMutationEpoch
        let logId = try db.saveCaptureDraft(.objectiveTest(draft), manualErrorOverrides: overrides)
        XCTAssertEqual(
            db.currentMutationEpoch, mutationBefore + 1,
            "saveCaptureDraft with manualErrorOverrides must execute as a single serialized write transaction"
        )

        let itemsByQNum = Dictionary(uniqueKeysWithValues: try db.fetchQuestionItems(logId: logId).map { ($0.qNum, $0) })
        XCTAssertEqual(itemsByQNum.count, 5)
        XCTAssertEqual(itemsByQNum[1]?.agyErrorType, "")
        XCTAssertEqual(itemsByQNum[3]?.agyErrorType, "distractor_trap")
        XCTAssertEqual(itemsByQNum[4]?.agyErrorType, "spelling_form")
        XCTAssertEqual(itemsByQNum[5]?.agyErrorType, "")
    }

    func testPersistAndAuditDraftAppliesManualErrorOverridesInSingleWriteTransaction() async throws {
        let dbURL = tempDir.appending(component: "persist_and_audit_batch.db", directoryHint: .notDirectory)
        let db = try DatabaseManager(path: dbURL.path(percentEncoded: false))
        defer { db.close() }

        let draft = makeObjectiveDraft(
            skill: .reading,
            testName: "C18 Test 2 Passage 1",
            questionCount: 6,
            correctLimit: 2,
            captureFingerprint: "koolearn:reading:result:52001",
            sourceUrl: "https://liuxue.koolearn.com/ielts/read/result/?test=52001"
        )
        let overrides: [Int: String] = [
            3: "tfng_logic",
            4: "  paraphrase_miss ",
            5: "detail_trap",
            6: "locator_miss",
        ]

        let mutationBefore = db.currentMutationEpoch
        let result = await CaptureSheetView.persistAndAuditDraft(
            .objectiveTest(draft),
            databaseManager: db,
            manualErrorOverrides: overrides
        )
        let savedLogId = try result.get()

        XCTAssertEqual(
            db.currentMutationEpoch, mutationBefore + 1,
            "persistAndAuditDraft must batch all manual overrides inside saveCaptureDraft without follow-up writes"
        )

        let itemsByQNum = Dictionary(uniqueKeysWithValues: try db.fetchQuestionItems(logId: savedLogId).map { ($0.qNum, $0) })
        XCTAssertEqual(itemsByQNum[3]?.agyErrorType, "tfng_logic")
        XCTAssertEqual(itemsByQNum[4]?.agyErrorType, "paraphrase_miss")
        XCTAssertEqual(itemsByQNum[5]?.agyErrorType, "detail_trap")
        XCTAssertEqual(itemsByQNum[6]?.agyErrorType, "locator_miss")
    }

    func testSaveCaptureDraftIgnoresManualErrorOverridesForNonObjectiveDrafts() throws {
        let dbURL = tempDir.appending(component: "non_objective_overrides.db", directoryHint: .notDirectory)
        let db = try DatabaseManager(path: dbURL.path(percentEncoded: false))
        defer { db.close() }

        let writingDraft = CapturedWritingDraft(
            taskType: .task2,
            testName: "C18 Test 1 Writing Task 2",
            promptText: "Some people believe technology isolates individuals.",
            essayText: "Technology connects communities across borders while introducing new challenges.",
            wordCount: 10,
            captureFingerprint: "koolearn:writing:result:53001",
            sourceUrl: "https://liuxue.koolearn.com/ielts/write/result/?test=53001"
        )
        let writingId = try db.saveCaptureDraft(
            .writing(writingDraft),
            manualErrorOverrides: [1: "missed_blank", 2: "detail_trap"]
        )
        XCTAssertGreaterThan(writingId, 0)

        let snapshotDraft = RawSnapshotDraft(
            sourceUrl: "https://liuxue.koolearn.com/ielts/raw/?id=53002",
            pageTitle: "Snapshot",
            skillHint: "listening",
            payloadJson: "{\"ok\":true}",
            status: .pending
        )
        let snapshotId = try db.saveCaptureDraft(
            .snapshot(snapshotDraft),
            manualErrorOverrides: [1: "missed_blank"]
        )
        XCTAssertGreaterThan(snapshotId, 0)
    }

    func testSaveCaptureDraftMergeAppliesManualErrorOverridesInSingleTransaction() throws {
        let dbURL = tempDir.appending(component: "batch_merge_active.db", directoryHint: .notDirectory)
        let db = try DatabaseManager(path: dbURL.path(percentEncoded: false))
        defer { db.close() }

        let initialDraft = makeObjectiveDraft(
            skill: .listening,
            testName: "C18 Test 3 Part 1",
            questionCount: 5,
            answerPrefix: "same",
            correctLimit: 1,
            captureFingerprint: "koolearn:listening:result:54001",
            sourceUrl: "https://liuxue.koolearn.com/ielts/listen/result/?test=54001"
        )
        let initialId = try db.saveCaptureDraft(
            .objectiveTest(initialDraft),
            manualErrorOverrides: [2: "missed_blank", 3: "vocab_blocker"]
        )

        var enrichedDraft = initialDraft
        enrichedDraft.materials = [
            PracticeMaterialDraft(
                part: 1,
                title: "Part 1",
                contentBlocks: [ContentBlock(id: "b1", label: "1", text: "Transcript line")]
            ),
        ]

        let mutationBeforeMerge = db.currentMutationEpoch
        let mergedId = try db.saveCaptureDraft(
            .objectiveTest(enrichedDraft),
            manualErrorOverrides: [
                2: "  paraphrase_miss  ",
                3: "   ",
                4: "spelling_form",
                99: "ignored_qnum",
            ]
        )

        XCTAssertEqual(mergedId, initialId, "Re-saving the same active attempt must merge in place")
        XCTAssertEqual(
            db.currentMutationEpoch, mutationBeforeMerge + 1,
            "Merging with manualErrorOverrides must execute in a single write transaction"
        )

        let itemsByQNum = Dictionary(uniqueKeysWithValues: try db.fetchQuestionItems(logId: initialId).map { ($0.qNum, $0) })
        XCTAssertEqual(itemsByQNum[2]?.agyErrorType, "paraphrase_miss")
        XCTAssertEqual(itemsByQNum[3]?.agyErrorType, "", "Whitespace-only override must clear agy_error_type")
        XCTAssertEqual(itemsByQNum[4]?.agyErrorType, "spelling_form")
        XCTAssertEqual(itemsByQNum[5]?.agyErrorType, "")
    }

    func testSaveCaptureDraftArchivedAttemptDoesNotMutateErrorOverrides() throws {
        let dbURL = tempDir.appending(component: "batch_archived_protection.db", directoryHint: .notDirectory)
        let db = try DatabaseManager(path: dbURL.path(percentEncoded: false))
        defer { db.close() }

        let attempt1 = makeObjectiveDraft(
            skill: .listening,
            testName: "剑16 Test 1 Part 1",
            practicedDate: "2026-12-08",
            questionCount: 10,
            answerPrefix: "attempt1",
            correctLimit: 5,
            captureFingerprint: "koolearn:listening:result:55001",
            sourceUrl: "https://liuxue.koolearn.com/ielts/listen/result/?test=55001"
        )
        let id1 = try db.saveCaptureDraft(
            .objectiveTest(attempt1),
            manualErrorOverrides: [6: "missed_blank"]
        )

        let retake = makeObjectiveDraft(
            skill: .listening,
            testName: "C16-T1-P1",
            practicedDate: "2026-12-10",
            questionCount: 10,
            answerPrefix: "retake2",
            correctLimit: 8,
            captureFingerprint: "koolearn:listening:result:55099",
            sourceUrl: "https://liuxue.koolearn.com/ielts/listen/result/?test=55099"
        )
        let id2 = try db.saveCaptureDraft(
            .objectiveTest(retake),
            manualErrorOverrides: [9: "distractor_trap"]
        )
        XCTAssertNotEqual(id2, id1, "Genuine retake must archive attempt 1 and insert a new active attempt")

        let allLogs = try db.fetchPracticeLogs(skill: .listening, includeArchived: true)
        XCTAssertEqual(allLogs.first(where: { $0.id == id1 })?.attemptStatus, .archived)

        let revisitId = try db.saveCaptureDraft(
            .objectiveTest(attempt1),
            manualErrorOverrides: [6: "vocab_blocker", 7: "lost_track"]
        )
        XCTAssertEqual(revisitId, id1, "Revisiting an archived attempt must return its archived id")

        let archivedItems = Dictionary(uniqueKeysWithValues: try db.fetchQuestionItems(logId: id1).map { ($0.qNum, $0) })
        XCTAssertEqual(archivedItems[6]?.agyErrorType, "missed_blank", "Archived attempt must not be mutated")
        XCTAssertEqual(archivedItems[7]?.agyErrorType, "", "Archived attempt must not receive new manual overrides")

        let activeItems = Dictionary(uniqueKeysWithValues: try db.fetchQuestionItems(logId: id2).map { ($0.qNum, $0) })
        XCTAssertEqual(activeItems[9]?.agyErrorType, "distractor_trap")
    }

    func testUpdateQuestionErrorTypeInvalidatesQuestionCacheWithoutBumpingAttachmentWriteEpoch() throws {
        let dbURL = tempDir.appending(component: "single_row_error_type_epoch.db", directoryHint: .notDirectory)
        let db = try DatabaseManager(path: dbURL.path(percentEncoded: false))
        defer { db.close() }

        let draft = makeObjectiveDraft(
            skill: .reading,
            testName: "C18 Test 4 Passage 1",
            questionCount: 4,
            correctLimit: 1,
            captureFingerprint: "koolearn:reading:result:56001",
            sourceUrl: "https://liuxue.koolearn.com/ielts/read/result/?test=56001"
        )
        let logId = try db.saveCaptureDraft(.objectiveTest(draft))

        // Warm questionItems and persistedCaptureRichness caches.
        let initialItems = try db.fetchQuestionItems(logId: logId)
        let q2 = try XCTUnwrap(initialItems.first(where: { $0.qNum == 2 }))
        _ = try db.fetchPersistedCaptureRichness(
            forFingerprint: draft.captureFingerprint,
            fallbackDraft: .objectiveTest(draft)
        )

        let mutationBefore = db.currentMutationEpoch
        let attachEpochBefore = db.currentAttachmentWriteEpoch

        try db.updateQuestionErrorType(questionId: q2.id, errorType: "  detail_trap  ")
        XCTAssertEqual(
            db.currentAttachmentWriteEpoch, attachEpochBefore,
            "updateQuestionErrorType must not bump attachmentWriteEpoch or abort orphan attachment pruning"
        )
        XCTAssertEqual(db.currentMutationEpoch, mutationBefore + 1)

        let updatedItems = try db.fetchQuestionItems(logId: logId)
        XCTAssertEqual(updatedItems.first(where: { $0.id == q2.id })?.agyErrorType, "detail_trap")

        // Clearing with whitespace trims to empty string without bumping attachmentWriteEpoch.
        try db.updateQuestionErrorType(questionId: q2.id, errorType: "   ")
        XCTAssertEqual(db.currentAttachmentWriteEpoch, attachEpochBefore)
        XCTAssertEqual(db.currentMutationEpoch, mutationBefore + 2)
        XCTAssertEqual(try db.fetchQuestionItems(logId: logId).first(where: { $0.id == q2.id })?.agyErrorType, "")

        // No-op update does not bump either epoch.
        let mutationAfterClear = db.currentMutationEpoch
        try db.updateQuestionErrorType(questionId: q2.id, errorType: "")
        XCTAssertEqual(db.currentMutationEpoch, mutationAfterClear)
        XCTAssertEqual(db.currentAttachmentWriteEpoch, attachEpochBefore)
    }

    func testFortyQuestionSaveBenchmarkReducesTransactionsAndWriteLatency() throws {
        let errorCodes = [
            ListeningErrorType.missedBlank.rawValue,
            ListeningErrorType.distractorTrap.rawValue,
            ListeningErrorType.spellingForm.rawValue,
            ListeningErrorType.paraphraseMiss.rawValue,
            ListeningErrorType.vocabBlocker.rawValue,
        ]
        var overrides40: [Int: String] = [:]
        overrides40.reserveCapacity(40)
        for q in 1...40 {
            overrides40[q] = errorCodes[(q - 1) % errorCodes.count]
        }

        let trials = 5
        var batchedSamplesNs: [UInt64] = []
        var perRowSamplesNs: [UInt64] = []

        for trial in 0..<trials {
            let batchedURL = tempDir.appending(component: "bench_batched_\(trial).db", directoryHint: .notDirectory)
            let batchedDB = try DatabaseManager(path: batchedURL.path(percentEncoded: false))
            defer { batchedDB.close() }

            let perRowURL = tempDir.appending(component: "bench_per_row_\(trial).db", directoryHint: .notDirectory)
            let perRowDB = try DatabaseManager(path: perRowURL.path(percentEncoded: false))
            defer { perRowDB.close() }

            let draft = makeObjectiveDraft(
                skill: .listening,
                testName: "C19 Test \(trial + 1) Full",
                questionCount: 40,
                correctLimit: 0,
                captureFingerprint: "koolearn:listening:result:5700\(trial)",
                sourceUrl: "https://liuxue.koolearn.com/ielts/listen/result/?test=5700\(trial)"
            )

            let batchedMutationBefore = batchedDB.currentMutationEpoch
            let t0 = RuntimePerfSampler.monotonicUptimeNanoseconds()
            let batchedLogId = try batchedDB.saveCaptureDraft(.objectiveTest(draft), manualErrorOverrides: overrides40)
            let batchedElapsedNs = RuntimePerfSampler.monotonicUptimeNanoseconds() &- t0
            let batchedMutationDelta = batchedDB.currentMutationEpoch - batchedMutationBefore
            XCTAssertEqual(batchedMutationDelta, 1, "Batched 40-question save must take exactly 1 write transaction")

            let perRowMutationBefore = perRowDB.currentMutationEpoch
            let perRowAttachBefore = perRowDB.currentAttachmentWriteEpoch
            let t1 = RuntimePerfSampler.monotonicUptimeNanoseconds()
            let perRowLogId = try perRowDB.saveCaptureDraft(.objectiveTest(draft))
            for item in try perRowDB.fetchQuestionItems(logId: perRowLogId) {
                if let code = overrides40[item.qNum] {
                    try perRowDB.updateQuestionErrorType(questionId: item.id, errorType: code)
                }
            }
            let perRowElapsedNs = RuntimePerfSampler.monotonicUptimeNanoseconds() &- t1
            let perRowMutationDelta = perRowDB.currentMutationEpoch - perRowMutationBefore
            let perRowAttachDelta = perRowDB.currentAttachmentWriteEpoch - perRowAttachBefore
            XCTAssertEqual(perRowMutationDelta, 41, "Legacy per-row path executes 1 save + 40 per-row writes")
            XCTAssertEqual(perRowAttachDelta, 1, "Per-row updateQuestionErrorType calls must not bump attachmentWriteEpoch")

            let batchedTypes = Dictionary(uniqueKeysWithValues: try batchedDB.fetchQuestionItems(logId: batchedLogId).map { ($0.qNum, $0.agyErrorType) })
            let perRowTypes = Dictionary(uniqueKeysWithValues: try perRowDB.fetchQuestionItems(logId: perRowLogId).map { ($0.qNum, $0.agyErrorType) })
            XCTAssertEqual(batchedTypes, overrides40)
            XCTAssertEqual(perRowTypes, overrides40)

            batchedSamplesNs.append(batchedElapsedNs)
            perRowSamplesNs.append(perRowElapsedNs)
        }

        let sortedBatched = batchedSamplesNs.sorted()
        let sortedPerRow = perRowSamplesNs.sorted()
        let batchedMedianNs = sortedBatched[trials / 2]
        let perRowMedianNs = sortedPerRow[trials / 2]
        XCTAssertLessThan(
            batchedMedianNs, perRowMedianNs,
            "Batched 40-question save median (\(batchedMedianNs) ns) should be faster than per-row updates (\(perRowMedianNs) ns)"
        )
    }
}
