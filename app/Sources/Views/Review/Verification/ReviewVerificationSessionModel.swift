import AppKit
import Foundation
import IELTSData
import SwiftUI

struct ReviewVerificationRequest: Identifiable, Equatable, Hashable, Sendable {
    let id: UUID
    let segment: ReviewSegment
    let target: ReviewDrillTarget
    let recordTitle: String
    let isRetest: Bool

    init(
        id: UUID = UUID(),
        segment: ReviewSegment,
        target: ReviewDrillTarget,
        recordTitle: String,
        isRetest: Bool
    ) {
        self.id = id
        self.segment = segment
        self.target = target
        self.recordTitle = recordTitle
        self.isRetest = isRetest
    }

    var skill: ReviewDrillSkill {
        switch segment {
        case .listening: return .listening
        case .reading: return .reading
        case .writing: return .writing
        case .speaking: return .speaking
        }
    }
}

struct ReviewVerificationPassageBlock: Identifiable, Hashable, Sendable {
    let id: String
    let label: String
    let text: String
}

struct PreparedReviewDrill: Identifiable, Hashable, Sendable {
    var id: Int64 { record.id }
    let record: ReviewDrillRecord
    let clozePayload: ClozeDrillPayload?
    let spokenPayload: SpokenShortAnswerPayload?
    let listeningAudioURL: URL?
    let readingPassageBlocks: [ReviewVerificationPassageBlock]
    let speakingTurnPart: Int
    let examinerQuestion: String
    let questionAudioURL: URL?
    let modelAnswerAudioURL: URL?
}

struct ReviewDrillQueueEntry: Identifiable, Equatable {
    let id: UUID
    let drill: PreparedReviewDrill
    let isRequeueRetry: Bool

    init(drill: PreparedReviewDrill, isRequeueRetry: Bool = false) {
        self.id = UUID()
        self.drill = drill
        self.isRequeueRetry = isRequeueRetry
    }
}

enum ReviewVerificationPhase: Equatable {
    case loading
    case loadError(String)
    case emptyNoDrills
    case alreadyAllPassed(totalCount: Int)
    case active
    case summary
}

enum ReviewDrillStepEvaluation: Equatable {
    case cloze(ClozeDrillEvaluation)
    case spoken(SpokenShortAnswerEvaluation)

    var passed: Bool {
        switch self {
        case .cloze(let eval): return eval.passed
        case .spoken(let eval): return eval.passed
        }
    }
}

@MainActor
private final class ReviewVerificationSessionTracker {
    private weak var recorder: ObservabilityRecorder?
    private var activeSessionId: String?
    private var activeSkill: ReviewDrillSkill = .listening
    private var activeTarget: ReviewDrillTarget = .practiceLog(0)
    private var totalCount = 0
    private var passedCount = 0
    private var attempts = 0
    private var isRetest = false
    private var accumulatedActiveSec: TimeInterval = 0
    private var activeResumeUptime: TimeInterval?
    private var isAppActive = true
    private var isWindowVisible = true
    private var isTabActive = true
    private var onBackgrounded: (() -> Void)?
    private var onTerminateCallback: (() -> Void)?
    private let tokenBox = UncheckedSendableBox<UInt64?>(nil)

    private var isCounting: Bool { activeSessionId != nil && isAppActive && isWindowVisible && isTabActive }

    deinit {
        let box = tokenBox
        dsRunOnMain { MainActor.assumeIsolated { Self.unregister(box) } }
    }

    private static func unregister(_ box: UncheckedSendableBox<UInt64?>) {
        guard let token = box.value else { return }
        box.value = nil
        ObservabilityLifecycleBridge.shared.unregister(token)
    }

    func attach(
        recorder: ObservabilityRecorder?,
        isTabActive: Bool,
        onBackgrounded: @escaping () -> Void,
        onTerminate: @escaping () -> Void
    ) {
        self.recorder = recorder
        self.isTabActive = isTabActive
        self.onBackgrounded = onBackgrounded
        self.onTerminateCallback = onTerminate
        isAppActive = NSApp?.isActive ?? true
        let activeWindow = NSApp?.keyWindow ?? NSApp?.mainWindow ?? NSApp?.windows.first(where: { $0.canBecomeMain })
        let liveVisible = !(NSApp?.isHidden ?? false) && !(activeWindow?.isMiniaturized ?? false)
        isWindowVisible = ObservabilityLifecycleBridge.shared.isWindowVisible && liveVisible
        syncClock()
        guard tokenBox.value == nil else { return }
        tokenBox.value = ObservabilityLifecycleBridge.shared.register(
            onResignActive: { [weak self] in
                self?.setForeground(appActive: false)
                self?.onBackgrounded?()
            },
            onBecomeActive: { [weak self] in
                self?.setForeground(appActive: true)
            },
            onVisibilityChanged: { [weak self] visible in
                self?.setForeground(windowVisible: visible)
                if !visible { self?.onBackgrounded?() }
            },
            onTerminate: { [weak self] in
                self?.onTerminateCallback?()
                _ = self?.end(allPassed: false, exitReason: "app_terminate")
            }
        )
    }

    func detach(exitReason: String) {
        _ = end(allPassed: false, exitReason: exitReason)
        onBackgrounded = nil
        onTerminateCallback = nil
        Self.unregister(tokenBox)
    }

    func setTabActive(_ active: Bool) {
        setForeground(tabActive: active)
    }

    func start(
        recorder: ObservabilityRecorder?,
        skill: ReviewDrillSkill,
        target: ReviewDrillTarget,
        totalCount: Int,
        isRetest: Bool,
        isTabActive: Bool
    ) {
        self.recorder = recorder
        self.isTabActive = isTabActive
        if activeSessionId != nil {
            _ = end(allPassed: false, exitReason: "restart")
        }
        let sessionId = UUID().uuidString.lowercased()
        activeSessionId = sessionId
        activeSkill = skill
        activeTarget = target
        self.totalCount = max(0, totalCount)
        self.passedCount = 0
        self.attempts = 0
        self.isRetest = isRetest
        self.accumulatedActiveSec = 0
        self.activeResumeUptime = isCounting ? ProcessInfo.processInfo.systemUptime : nil

        recorder?.recordUIEvent(
            type: .drillSession,
            entityType: target.targetType,
            entityId: "\(target.recordId)",
            meta: [
                "outcome": "started",
                "drill_session_id": sessionId,
                "skill": skill.rawValue,
                "target_table": target.targetType,
                "target_id": "\(target.recordId)",
                "total_count": "\(self.totalCount)",
                "passed_count": "0",
                "attempts": "0",
                "duration_ms": "0",
                "all_passed": "0",
                "is_retest": isRetest ? "1" : "0",
                "exit_reason": "",
            ]
        )
    }

    func updateProgress(passedCount: Int, attempts: Int) {
        guard activeSessionId != nil else { return }
        self.passedCount = max(0, passedCount)
        self.attempts = max(0, attempts)
    }

    @discardableResult
    func end(allPassed: Bool, exitReason: String) -> Int? {
        guard let sessionId = activeSessionId else { return nil }
        flushActiveClock()
        let durationMs = Int(max(0, accumulatedActiveSec * 1000.0).rounded())
        activeSessionId = nil
        accumulatedActiveSec = 0
        let outcome = allPassed ? "passed" : "abandoned"

        recorder?.recordUIEvent(
            type: .drillSession,
            entityType: activeTarget.targetType,
            entityId: "\(activeTarget.recordId)",
            durationMs: durationMs,
            meta: [
                "outcome": outcome,
                "drill_session_id": sessionId,
                "skill": activeSkill.rawValue,
                "target_table": activeTarget.targetType,
                "target_id": "\(activeTarget.recordId)",
                "total_count": "\(totalCount)",
                "passed_count": "\(passedCount)",
                "attempts": "\(attempts)",
                "duration_ms": "\(durationMs)",
                "all_passed": allPassed ? "1" : "0",
                "is_retest": isRetest ? "1" : "0",
                "exit_reason": exitReason,
            ]
        )
        return durationMs
    }

    private func setForeground(appActive: Bool? = nil, windowVisible: Bool? = nil, tabActive: Bool? = nil) {
        if let appActive { isAppActive = appActive }
        if let windowVisible { isWindowVisible = windowVisible }
        if let tabActive { isTabActive = tabActive }
        syncClock()
    }

    private func flushActiveClock() {
        guard let started = activeResumeUptime else { return }
        accumulatedActiveSec += max(0, ProcessInfo.processInfo.systemUptime - started)
        activeResumeUptime = nil
    }

    private func syncClock() {
        if isCounting {
            if activeResumeUptime == nil {
                activeResumeUptime = ProcessInfo.processInfo.systemUptime
            }
        } else {
            flushActiveClock()
        }
    }
}

@MainActor
final class ReviewVerificationSessionModel: ObservableObject {
    private let databaseManager: DatabaseManager
    private weak var observabilityRecorder: ObservabilityRecorder?
    private let onProgressChanged: () -> Void
    private let onShowNotice: ((_ message: String, _ kind: DSStatusPill.Kind) -> Void)?

    let audioController = DrillClipAudioController()
    let speechRecognizer: LocalOfflineSpeechRecognizer?

    @Published private(set) var request: ReviewVerificationRequest
    @Published private(set) var phase: ReviewVerificationPhase = .loading
    @Published private(set) var queue: [ReviewDrillQueueEntry] = []
    @Published private(set) var currentIndex = 0
    @Published private(set) var initialUniqueCount = 0
    @Published private(set) var settledDrillIds: Set<Int64> = []
    @Published private(set) var totalAttempts = 0
    @Published private(set) var finalDurationMs = 0
    @Published var clozeInputs: [Int: String] = [:]
    @Published private(set) var stepEvaluation: ReviewDrillStepEvaluation?
    @Published private(set) var spokenNoSpeechMessage: String?
    @Published private(set) var persistenceErrorMessage: String?

    private let sessionTracker = ReviewVerificationSessionTracker()
    private var attemptCountByDrillId: [Int64: Int] = [:]
    private var loadTask: Task<Void, Never>?
    private var persistenceTailTask: Task<Void, Never>?
    private var loadGeneration: UInt64 = 0
    private var sessionGeneration: UInt64 = 0
    private var isTornDown = false
    private var isTabActive = true
    private var hasMutatedProgress = false

    init(
        databaseManager: DatabaseManager,
        request: ReviewVerificationRequest,
        isActive: Bool,
        observabilityRecorder: ObservabilityRecorder?,
        onProgressChanged: @escaping () -> Void,
        onShowNotice: ((_ message: String, _ kind: DSStatusPill.Kind) -> Void)?
    ) {
        self.databaseManager = databaseManager
        self.request = request
        self.isTabActive = isActive
        self.observabilityRecorder = observabilityRecorder
        self.onProgressChanged = onProgressChanged
        self.onShowNotice = onShowNotice
        self.speechRecognizer = request.skill == .speaking ? LocalOfflineSpeechRecognizer() : nil

        audioController.configureObservability(recorder: observabilityRecorder, skill: request.skill)
        wireSpeechRecognizerIfNeeded()
    }

    deinit {
        loadTask?.cancel()
    }

    var currentEntry: ReviewDrillQueueEntry? {
        guard phase == .active, queue.indices.contains(currentIndex) else { return nil }
        return queue[currentIndex]
    }

    var currentDrill: PreparedReviewDrill? { currentEntry?.drill }

    var isLastQueueItem: Bool {
        guard phase == .active else { return false }
        return currentIndex >= queue.count - 1
    }

    var progressDisplayStep: Int {
        guard initialUniqueCount > 0 else { return 0 }
        if phase == .summary { return initialUniqueCount }
        let activeOffset = (phase == .active && !(stepEvaluation?.passed ?? false)) ? 1 : 0
        return min(initialUniqueCount, settledDrillIds.count + activeOffset)
    }

    var progressFraction: Double {
        guard initialUniqueCount > 0 else { return 0 }
        if phase == .summary { return 1.0 }
        return min(1.0, max(0.0, Double(settledDrillIds.count) / Double(initialUniqueCount)))
    }

    var canSubmitCloze: Bool {
        guard phase == .active, stepEvaluation == nil, let payload = currentDrill?.clozePayload else { return false }
        return payload.blanks.contains { !(clozeInputs[$0.index]?.dsTrimmed.isEmpty ?? true) }
    }

    func attachAndStart() {
        isTornDown = false
        sessionTracker.attach(
            recorder: observabilityRecorder,
            isTabActive: isTabActive,
            onBackgrounded: { [weak self] in
                self?.audioController.stop()
                self?.speechRecognizer?.cancelRecording(reason: "lifecycle_background")
            },
            onTerminate: { [weak self] in
                self?.audioController.cleanup()
                self?.speechRecognizer?.cancelRecording(reason: "app_terminate")
            }
        )
        loadSession(isRetest: request.isRetest)
    }

    func setTabActive(_ active: Bool) {
        isTabActive = active
        sessionTracker.setTabActive(active)
        if !active {
            audioController.stop()
            speechRecognizer?.cancelRecording(reason: "tab_inactive")
        }
    }

    func startRetest() {
        request = ReviewVerificationRequest(
            segment: request.segment,
            target: request.target,
            recordTitle: request.recordTitle,
            isRetest: true
        )
        loadSession(isRetest: true)
    }

    func retryLoad() {
        loadSession(isRetest: request.isRetest)
    }

    func teardown(exitReason: String) {
        guard !isTornDown else { return }
        isTornDown = true
        sessionGeneration &+= 1
        loadTask?.cancel()
        loadTask = nil
        speechRecognizer?.onFinalTranscript = nil
        speechRecognizer?.onTelemetryEvent = nil
        speechRecognizer?.cancelRecording(reason: exitReason)
        audioController.cleanup()
        sessionTracker.detach(exitReason: exitReason)
        if hasMutatedProgress {
            hasMutatedProgress = false
            onProgressChanged()
        }
    }

    func loadSession(isRetest: Bool) {
        loadTask?.cancel()
        loadGeneration &+= 1
        sessionGeneration &+= 1
        let expectedLoadGen = loadGeneration

        audioController.cleanup()
        speechRecognizer?.cancelRecording(reason: "reload")
        speechRecognizer?.resetTranscript()
        phase = .loading
        queue = []
        currentIndex = 0
        initialUniqueCount = 0
        settledDrillIds = []
        attemptCountByDrillId = [:]
        totalAttempts = 0
        finalDurationMs = 0
        clozeInputs = [:]
        stepEvaluation = nil
        spokenNoSpeechMessage = nil
        persistenceErrorMessage = nil

        let db = databaseManager
        let target = request.target
        let skill = request.skill

        loadTask = Task { @MainActor [weak self] in
            let loaded: Result<PreparedLoadPayload, Error> = await Task.detached(priority: .userInitiated) {
                do {
                    return .success(try Self.fetchAndPrepareSession(db: db, target: target, skill: skill))
                } catch {
                    return .failure(error)
                }
            }.value

            guard let self, !Task.isCancelled, !self.isTornDown, self.loadGeneration == expectedLoadGen else { return }

            switch loaded {
            case .failure(let error):
                let detail = ObsSanitizer.sanitizeText(error.localizedDescription, maxLength: 256)
                ObsLog.drills.error(
                    "Failed to load review drills (skill=\(skill.rawValue, privacy: .public), target=\(target.targetType, privacy: .public)#\(target.recordId)): \(detail, privacy: .public)"
                )
                self.observabilityRecorder?.recordUIEvent(
                    type: .uiError,
                    entityType: "review_drills",
                    entityId: "load_failed",
                    meta: [
                        "source": "review_drills",
                        "skill": skill.rawValue,
                        "target_table": target.targetType,
                        "target_id": "\(target.recordId)",
                        "message": detail,
                    ]
                )
                self.phase = .loadError(detail)
                self.onShowNotice?("加载验收题失败：\(detail)", .error)

            case .success(let payload):
                for invalid in payload.invalidDrillErrors {
                    ObsLog.drills.error("Invalid review drill payload: \(invalid, privacy: .public)")
                    self.observabilityRecorder?.recordUIEvent(
                        type: .uiError,
                        entityType: "review_drills",
                        entityId: "invalid_payload",
                        meta: [
                            "source": "review_drills",
                            "skill": skill.rawValue,
                            "target_table": target.targetType,
                            "target_id": "\(target.recordId)",
                            "message": invalid,
                        ]
                    )
                }

                if payload.totalRawCount == 0 {
                    self.phase = .emptyNoDrills
                    return
                }
                if payload.preparedDrills.isEmpty {
                    let msg = "验收题数据格式异常，请重新同步验收题。"
                    self.phase = .loadError(msg)
                    self.onShowNotice?(msg, .error)
                    return
                }

                let selectedDrills = isRetest
                    ? payload.preparedDrills
                    : payload.preparedDrills.filter { !$0.record.isPassed }

                if selectedDrills.isEmpty {
                    self.phase = .alreadyAllPassed(totalCount: payload.preparedDrills.count)
                    return
                }

                self.queue = selectedDrills.map { ReviewDrillQueueEntry(drill: $0, isRequeueRetry: false) }
                self.initialUniqueCount = selectedDrills.count
                self.currentIndex = 0
                self.phase = .active
                self.sessionTracker.start(
                    recorder: self.observabilityRecorder,
                    skill: skill,
                    target: target,
                    totalCount: selectedDrills.count,
                    isRetest: isRetest,
                    isTabActive: self.isTabActive
                )
                self.prepareCurrentDrillPresentation(autoPlayListening: true)
            }
        }
    }

    func prepareCurrentDrillPresentation(autoPlayListening: Bool) {
        clozeInputs = [:]
        stepEvaluation = nil
        spokenNoSpeechMessage = nil
        persistenceErrorMessage = nil
        audioController.cleanup()
        speechRecognizer?.cancelRecording(reason: "drill_switch")
        speechRecognizer?.resetTranscript()

        guard let drill = currentDrill else { return }
        if drill.record.skill == .listening, let cloze = drill.clozePayload {
            audioController.configureSlice(
                trackKey: "listening-drill:\(drill.id)",
                url: drill.listeningAudioURL,
                stimulus: cloze.stimulus,
                drillId: drill.id,
                autoPlay: autoPlayListening && isTabActive
            )
        }
    }

    func submitCloze() {
        guard phase == .active, stepEvaluation == nil, let entry = currentEntry, let payload = entry.drill.clozePayload else { return }
        let eval = ReviewVerificationEngine.evaluateCloze(payload, answersByBlankIndex: clozeInputs)
        recordAndApplyEvaluation(
            entry: entry,
            stepEval: .cloze(eval),
            evalMs: eval.evalMs,
            failReason: eval.failReason,
            extraAttemptMeta: [
                "blank_count": "\(eval.totalBlanks)",
                "correct_blanks": "\(eval.correctBlanks)",
            ]
        )
    }

    func replayListeningSlice() {
        guard phase == .active, let drill = currentDrill, drill.record.skill == .listening, let cloze = drill.clozePayload else { return }
        let key = "listening-drill:\(drill.id)"
        if audioController.activeTrackKey == key && audioController.isReady {
            audioController.replayFromStart()
        } else {
            audioController.configureSlice(
                trackKey: key,
                url: drill.listeningAudioURL,
                stimulus: cloze.stimulus,
                drillId: drill.id,
                autoPlay: true
            )
        }
    }

    func toggleSpeakingQuestionAudio() {
        guard phase == .active, let drill = currentDrill, let url = drill.questionAudioURL else { return }
        speechRecognizer?.cancelRecording(reason: "audio_playback")
        audioController.toggleShortTrack(
            trackKey: "speaking-question:\(drill.id)",
            url: url,
            drillId: drill.id,
            trackKind: "question"
        )
    }

    func toggleSpeakingModelAudio() {
        guard phase == .active, let eval = stepEvaluation, !eval.passed,
              let drill = currentDrill, let url = drill.modelAnswerAudioURL else { return }
        speechRecognizer?.cancelRecording(reason: "audio_playback")
        audioController.toggleShortTrack(
            trackKey: "speaking-model:\(drill.id)",
            url: url,
            drillId: drill.id,
            trackKind: "model_answer"
        )
    }

    func beginSpokenRecording(autoStartAfterPermission: Bool) {
        guard phase == .active, stepEvaluation == nil, let recognizer = speechRecognizer else { return }
        spokenNoSpeechMessage = nil
        audioController.stop()
        recognizer.startRecording(autoStartAfterPermission: autoStartAfterPermission)
    }

    func finishSpokenRecording() {
        speechRecognizer?.finishRecording()
    }

    func cancelSpokenRecording() {
        speechRecognizer?.cancelRecording(reason: "user_cancelled")
    }

    func advanceToNext() {
        guard phase == .active, stepEvaluation != nil else { return }
        audioController.cleanup()
        speechRecognizer?.cancelRecording(reason: "advance")

        let next = currentIndex + 1
        if next < queue.count {
            currentIndex = next
            prepareCurrentDrillPresentation(autoPlayListening: true)
        } else {
            let durationMs = sessionTracker.end(allPassed: true, exitReason: "completed") ?? 0
            finalDurationMs = durationMs
            phase = .summary
            if hasMutatedProgress {
                hasMutatedProgress = false
                onProgressChanged()
            }
        }
    }

    private func handleSpokenFinalTranscript(_ transcript: String, metrics: LocalSpeechRunMetrics) {
        guard phase == .active, stepEvaluation == nil, let entry = currentEntry,
              let payload = entry.drill.spokenPayload else { return }
        let trimmed = transcript.dsTrimmed
        if trimmed.isEmpty || metrics.noSpeechDetected {
            spokenNoSpeechMessage = "未检测到清晰英语语音，请按住 Space 或点击麦克风重新作答。"
            return
        }
        spokenNoSpeechMessage = nil
        let eval = ReviewVerificationEngine.evaluateSpokenShortAnswer(payload, transcript: trimmed)
        let matchedGroups = eval.groupResults.filter(\.isMatched).count
        recordAndApplyEvaluation(
            entry: entry,
            stepEval: .spoken(eval),
            evalMs: eval.evalMs,
            failReason: eval.failReason,
            extraAttemptMeta: [
                "word_count": "\(eval.wordCount)",
                "matched_groups": "\(matchedGroups)",
                "hit_forbidden_count": "\(eval.forbiddenHits.count)",
            ]
        )
    }

    private func recordAndApplyEvaluation(
        entry: ReviewDrillQueueEntry,
        stepEval: ReviewDrillStepEvaluation,
        evalMs: Double,
        failReason: String?,
        extraAttemptMeta: [String: String]
    ) {
        let drill = entry.drill
        let drillId = drill.id
        let passed = stepEval.passed
        let attemptNumber = (attemptCountByDrillId[drillId] ?? 0) + 1
        attemptCountByDrillId[drillId] = attemptNumber
        totalAttempts += 1

        stepEvaluation = stepEval
        if passed {
            settledDrillIds.insert(drillId)
        } else {
            queue.append(ReviewDrillQueueEntry(drill: drill, isRequeueRetry: true))
        }
        sessionTracker.updateProgress(passedCount: settledDrillIds.count, attempts: totalAttempts)

        let roundedEvalMs = (evalMs * 1000.0).rounded() / 1000.0
        var attemptMeta = extraAttemptMeta
        attemptMeta["skill"] = drill.record.skill.rawValue
        attemptMeta["drill_kind"] = drill.record.drillKind.rawValue
        attemptMeta["drill_id"] = "\(drillId)"
        attemptMeta["attempt_number"] = "\(attemptNumber)"
        attemptMeta["passed"] = passed ? "1" : "0"
        if let failReason, !failReason.isEmpty {
            attemptMeta["fail_reason"] = failReason
        }
        attemptMeta["eval_ms"] = String(format: "%.3f", max(0, roundedEvalMs))
        attemptMeta["is_requeue_retry"] = entry.isRequeueRetry ? "1" : "0"

        observabilityRecorder?.recordUIEvent(
            type: .drillAttempt,
            entityType: "review_drill",
            entityId: "\(drillId)",
            meta: attemptMeta
        )
        observabilityRecorder?.recordPerfSample(
            kind: .fluidity,
            metricName: ObsPerfMetricName.drillEvalMs,
            value: max(0, roundedEvalMs),
            unit: "ms",
            meta: [
                "skill": drill.record.skill.rawValue,
                "drill_kind": drill.record.drillKind.rawValue,
                "drill_id": "\(drillId)",
            ]
        )

        enqueueAttemptPersistence(entry: entry, passed: passed)
    }

    private func enqueueAttemptPersistence(entry: ReviewDrillQueueEntry, passed: Bool) {
        let db = databaseManager
        let drillId = entry.drill.id
        let skillRaw = entry.drill.record.skill.rawValue
        let expectedSessionGen = sessionGeneration
        let priorTask = persistenceTailTask
        let recorder = observabilityRecorder
        let notifyProgressChanged = onProgressChanged
        let notifyNotice = onShowNotice

        persistenceTailTask = Task { @MainActor [weak self] in
            await priorTask?.value
            let result: Result<ReviewDrillRecord, Error> = await Task.detached(priority: .userInitiated) {
                do {
                    return .success(try db.recordReviewDrillAttempt(drillID: drillId, passed: passed))
                } catch {
                    return .failure(error)
                }
            }.value

            switch result {
            case .success:
                guard let self else {
                    notifyProgressChanged()
                    return
                }
                self.hasMutatedProgress = true
                if self.isTornDown || self.phase == .summary {
                    self.hasMutatedProgress = false
                    notifyProgressChanged()
                }
            case .failure(let error):
                let detail = ObsSanitizer.sanitizeText(error.localizedDescription, maxLength: 256)
                ObsLog.drills.error(
                    "recordReviewDrillAttempt failed (skill=\(skillRaw, privacy: .public), drill_id=\(drillId), passed=\(passed ? 1 : 0)): \(detail, privacy: .public)"
                )
                recorder?.recordUIEvent(
                    type: .uiError,
                    entityType: "review_drills",
                    entityId: "record_attempt_failed",
                    meta: [
                        "source": "review_drills",
                        "skill": skillRaw,
                        "drill_id": "\(drillId)",
                        "passed": passed ? "1" : "0",
                        "message": detail,
                    ]
                )
                notifyNotice?("保存验收进度失败：\(detail)", .error)
                guard let self, !self.isTornDown, self.sessionGeneration == expectedSessionGen else { return }
                self.persistenceErrorMessage = "保存验收进度失败：\(detail)"
                if passed {
                    self.settledDrillIds.remove(drillId)
                    self.sessionTracker.updateProgress(passedCount: self.settledDrillIds.count, attempts: self.totalAttempts)
                    let alreadyPending = self.queue[(min(self.currentIndex + 1, self.queue.count))...].contains { $0.drill.id == drillId }
                    if !alreadyPending {
                        self.queue.append(ReviewDrillQueueEntry(drill: entry.drill, isRequeueRetry: true))
                    }
                    if self.phase == .summary {
                        self.currentIndex = max(0, self.queue.count - 1)
                        self.phase = .active
                        self.prepareCurrentDrillPresentation(autoPlayListening: false)
                    }
                }
            }
        }
    }

    private func wireSpeechRecognizerIfNeeded() {
        guard let recognizer = speechRecognizer else { return }
        recognizer.onTelemetryEvent = { [weak self] event in
            self?.handleSpeechTelemetry(event)
        }
        recognizer.onFinalTranscript = { [weak self] transcript, metrics in
            self?.handleSpokenFinalTranscript(transcript, metrics: metrics)
        }
    }

    private func handleSpeechTelemetry(_ event: LocalSpeechTelemetryEvent) {
        let drillId = currentEntry?.drill.id ?? 0
        let turnId = currentEntry?.drill.record.speakingTurnId ?? 0
        let baseMeta: [String: String] = [
            "skill": "speaking",
            "drill_id": "\(drillId)",
            "speaking_turn_id": "\(turnId)",
            "run_id": event.runId,
        ]

        switch event.stage {
        case .engineStart:
            if let ms = event.startMs, ms.isFinite {
                observabilityRecorder?.recordPerfSample(
                    kind: .fluidity,
                    metricName: ObsPerfMetricName.speechStartMs,
                    value: (max(0, ms) * 1000.0).rounded() / 1000.0,
                    unit: "ms",
                    meta: baseMeta
                )
            }

        case .firstPartial:
            if let ms = event.firstPartialMs, ms.isFinite {
                observabilityRecorder?.recordPerfSample(
                    kind: .fluidity,
                    metricName: ObsPerfMetricName.speechFirstPartialMs,
                    value: (max(0, ms) * 1000.0).rounded() / 1000.0,
                    unit: "ms",
                    meta: baseMeta
                )
            }

        case .finalized:
            if let ms = event.finalizeMs, ms.isFinite {
                observabilityRecorder?.recordPerfSample(
                    kind: .fluidity,
                    metricName: ObsPerfMetricName.speechFinalizeMs,
                    value: (max(0, ms) * 1000.0).rounded() / 1000.0,
                    unit: "ms",
                    meta: baseMeta
                )
            }
            var extra = baseMeta
            extra["outcome"] = event.noSpeechDetected ? "no_speech" : "success"
            observabilityRecorder?.recordUIEvent(
                type: .speechRecognition,
                entityType: "review_drill",
                entityId: "\(drillId)",
                durationMs: event.durationMs,
                meta: event.toObservabilityMeta(extra: extra)
            )

        case .cancelled:
            var extra = baseMeta
            extra["outcome"] = "cancelled"
            observabilityRecorder?.recordUIEvent(
                type: .speechRecognition,
                entityType: "review_drill",
                entityId: "\(drillId)",
                durationMs: event.durationMs,
                meta: event.toObservabilityMeta(extra: extra)
            )

        case .authDenied, .micDenied, .onDeviceUnavailable, .error:
            let outcome: String = switch event.stage {
            case .authDenied: "speech_denied"
            case .micDenied: "mic_denied"
            case .onDeviceUnavailable: "on_device_unavailable"
            case .error: "error"
            default: event.stage.rawValue
            }
            var extra = baseMeta
            extra["outcome"] = outcome
            observabilityRecorder?.recordUIEvent(
                type: .speechRecognition,
                entityType: "review_drill",
                entityId: "\(drillId)",
                durationMs: event.durationMs,
                meta: event.toObservabilityMeta(extra: extra)
            )
            let errCode = event.errorCode.map(String.init) ?? outcome
            let errDetail = event.errorMessage ?? event.reason ?? outcome
            ObsLog.speech.error(
                "Offline speech telemetry error (stage=\(event.stage.rawValue, privacy: .public), drill_id=\(drillId), turn_id=\(turnId), code=\(errCode, privacy: .public)): \(errDetail, privacy: .public)"
            )
            observabilityRecorder?.recordRecentError(
                source: "offline_speech",
                code: errCode,
                message: "drill#\(drillId) \(event.stage.rawValue): \(errDetail)"
            )

        case .authRequest:
            ObsLog.speech.info(
                "Offline speech auth request (drill_id=\(drillId), turn_id=\(turnId), reason=\(event.reason ?? "", privacy: .public))"
            )
        }
    }

    private struct PreparedLoadPayload: Sendable {
        let totalRawCount: Int
        let preparedDrills: [PreparedReviewDrill]
        let invalidDrillErrors: [String]
    }

    private nonisolated static func fetchAndPrepareSession(
        db: DatabaseManager,
        target: ReviewDrillTarget,
        skill: ReviewDrillSkill
    ) throws -> PreparedLoadPayload {
        let records = try db.fetchReviewDrills(target: target)
        guard !records.isEmpty else {
            return PreparedLoadPayload(totalRawCount: 0, preparedDrills: [], invalidDrillErrors: [])
        }

        let store = db.attachmentStore
        var audioURLByPart: [Int: URL] = [:]
        var fallbackListeningAudioURL: URL?
        var blocksByPart: [Int: [ContentBlock]] = [:]
        var allBlocksById: [String: ContentBlock] = [:]
        var speakingTurnById: [Int64: SpeakingTurn] = [:]

        switch skill {
        case .listening:
            let materials = try db.fetchPracticeMaterials(logId: target.recordId).sorted { $0.part < $1.part }
            for material in materials {
                if let url = material.audioLocalPath.dsNonEmpty.flatMap(store.existingFileURL(forRelativePath:)) {
                    audioURLByPart[material.part] = url
                    if fallbackListeningAudioURL == nil { fallbackListeningAudioURL = url }
                }
            }

        case .reading:
            let materials = try db.fetchPracticeMaterials(logId: target.recordId).sorted { $0.part < $1.part }
            for material in materials {
                blocksByPart[material.part] = material.contentBlocks
                for block in material.contentBlocks where !block.id.isEmpty && allBlocksById[block.id] == nil {
                    allBlocksById[block.id] = block
                }
            }

        case .writing:
            break

        case .speaking:
            let turns = try db.fetchSpeakingTurns(sessionId: target.recordId)
            for turn in turns {
                speakingTurnById[turn.id] = turn
            }
        }

        var prepared: [PreparedReviewDrill] = []
        var invalidErrors: [String] = []
        prepared.reserveCapacity(records.count)

        for record in records {
            switch record.drillKind {
            case .cloze:
                guard let payload = record.decodedClozePayload else {
                    invalidErrors.append("drill#\(record.id) failed to decode ClozeDrillPayload")
                    continue
                }
                let audioURL: URL?
                let passageBlocks: [ReviewVerificationPassageBlock]
                if record.skill == .listening {
                    audioURL = payload.stimulus.part.flatMap { audioURLByPart[$0] } ?? fallbackListeningAudioURL
                    passageBlocks = []
                } else if record.skill == .reading {
                    audioURL = nil
                    let partBlocks = payload.stimulus.part.flatMap { blocksByPart[$0] } ?? []
                    let partBlockMap = Dictionary(uniqueKeysWithValues: partBlocks.map { ($0.id, $0) })
                    passageBlocks = payload.stimulus.blockIds.compactMap { rawId in
                        let bid = rawId.dsTrimmed
                        guard !bid.isEmpty, let block = partBlockMap[bid] ?? allBlocksById[bid] else { return nil }
                        return ReviewVerificationPassageBlock(
                            id: block.id,
                            label: block.label.dsTrimmed,
                            text: block.text.dsTrimmed
                        )
                    }
                } else {
                    audioURL = nil
                    passageBlocks = []
                }
                prepared.append(PreparedReviewDrill(
                    record: record,
                    clozePayload: payload,
                    spokenPayload: nil,
                    listeningAudioURL: audioURL,
                    readingPassageBlocks: passageBlocks,
                    speakingTurnPart: 1,
                    examinerQuestion: "",
                    questionAudioURL: nil,
                    modelAnswerAudioURL: nil
                ))

            case .spokenShortAnswer:
                guard let payload = record.decodedSpokenPayload else {
                    invalidErrors.append("drill#\(record.id) failed to decode SpokenShortAnswerPayload")
                    continue
                }
                let turn = record.speakingTurnId.flatMap { speakingTurnById[$0] }
                let qURL = turn?.questionAudioLocalPath.dsNonEmpty.flatMap(store.existingFileURL(forRelativePath:))
                let mURL = turn?.modelAnswerAudioLocalPath.dsNonEmpty.flatMap(store.existingFileURL(forRelativePath:))
                prepared.append(PreparedReviewDrill(
                    record: record,
                    clozePayload: nil,
                    spokenPayload: payload,
                    listeningAudioURL: nil,
                    readingPassageBlocks: [],
                    speakingTurnPart: turn?.part ?? 1,
                    examinerQuestion: turn?.examinerQuestion.dsTrimmed ?? "",
                    questionAudioURL: qURL,
                    modelAnswerAudioURL: mURL
                ))
            }
        }

        return PreparedLoadPayload(
            totalRawCount: records.count,
            preparedDrills: prepared,
            invalidDrillErrors: invalidErrors
        )
    }

    static func formatDurationLabel(milliseconds: Int) -> String {
        let totalSeconds = max(0, Int((Double(milliseconds) / 1000.0).rounded()))
        if totalSeconds < 60 {
            return "\(totalSeconds) 秒"
        }
        let minutes = totalSeconds / 60
        let seconds = totalSeconds % 60
        return seconds == 0 ? "\(minutes) 分" : "\(minutes) 分 \(seconds) 秒"
    }
}
