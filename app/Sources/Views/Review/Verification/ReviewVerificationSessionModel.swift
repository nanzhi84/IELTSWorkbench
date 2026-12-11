import AppKit
import Foundation
import IELTSData
import SwiftUI

enum ReviewVerificationScope: Equatable, Hashable, Sendable {
    case actionableOnly
    case unpassedOnly
    case allDrills
}

struct ReviewVerificationRequest: Identifiable, Equatable, Hashable, Sendable {
    let id: UUID
    let segment: ReviewSegment
    let target: ReviewDrillTarget
    let recordTitle: String
    let isRetest: Bool
    let scope: ReviewVerificationScope

    init(
        id: UUID = UUID(),
        segment: ReviewSegment,
        target: ReviewDrillTarget,
        recordTitle: String,
        isRetest: Bool,
        scope: ReviewVerificationScope? = nil
    ) {
        self.id = id
        self.segment = segment
        self.target = target
        self.recordTitle = recordTitle
        self.isRetest = isRetest
        self.scope = scope ?? (isRetest ? .allDrills : .actionableOnly)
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
    let spokenPayload: SpokenRetellPayload?
    let listeningAudioURL: URL?
    let readingPassageBlocks: [ReviewVerificationPassageBlock]
    let speakingTurnPart: Int
    let examinerQuestion: String
    let questionAudioURL: URL?
    let previousUserAudioURL: URL?

    var speakingCueCardLines: [String] {
        guard speakingTurnPart == 2 else { return [] }
        return examinerQuestion
            .components(separatedBy: .newlines)
            .compactMap { $0.trimmingCharacters(in: .whitespaces).dsNonEmpty }
    }
}

struct SpokenRecordingDraft: Identifiable, Equatable, Hashable, Sendable {
    let id: UUID
    let drillId: Int64
    let tempFileURL: URL
    let durationSec: Double
    let fileBytes: Int64?
    let runId: String

    init(
        id: UUID = UUID(),
        drillId: Int64,
        tempFileURL: URL,
        durationSec: Double,
        fileBytes: Int64? = nil,
        runId: String = ""
    ) {
        self.id = id
        self.drillId = drillId
        self.tempFileURL = tempFileURL
        self.durationSec = (durationSec.isFinite && durationSec >= 0) ? durationSec : 0
        self.fileBytes = fileBytes
        self.runId = runId
    }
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
    case awaitingAgyReview(totalCount: Int, passedCount: Int, submittedCount: Int)
    case active
    case summary
}

enum ReviewDrillStepEvaluation: Equatable {
    case cloze(ClozeDrillEvaluation)

    var passed: Bool {
        switch self {
        case .cloze(let eval): return eval.passed
        }
    }
}

@MainActor
private final class ReviewVerificationSessionTracker {
    enum EndOutcome: String {
        case passed
        case submitted
        case abandoned
    }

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
                _ = self?.end(outcome: .abandoned, exitReason: "app_terminate")
            }
        )
    }

    func detach(exitReason: String) {
        _ = end(outcome: .abandoned, exitReason: exitReason)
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
            _ = end(outcome: .abandoned, exitReason: "restart")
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
    func end(outcome: EndOutcome, exitReason: String) -> Int? {
        guard let sessionId = activeSessionId else { return nil }
        flushActiveClock()
        let durationMs = Int(max(0, accumulatedActiveSec * 1000.0).rounded())
        activeSessionId = nil
        accumulatedActiveSec = 0
        let allPassed = outcome == .passed

        recorder?.recordUIEvent(
            type: .drillSession,
            entityType: activeTarget.targetType,
            entityId: "\(activeTarget.recordId)",
            durationMs: durationMs,
            meta: [
                "outcome": outcome.rawValue,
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
    let audioRecorder: LocalAudioRecorder?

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
    @Published private(set) var pendingSpokenDraft: SpokenRecordingDraft?
    @Published private(set) var isSavingSpokenDraft = false
    @Published private(set) var spokenTooShortMessage: String?
    @Published private(set) var persistenceErrorMessage: String?

    private let sessionTracker = ReviewVerificationSessionTracker()
    private let draftFileTracker = UncheckedSendableBox<URL?>(nil)
    private var inFlightSaveURL: URL?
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
        self.audioRecorder = request.skill == .speaking ? LocalAudioRecorder() : nil

        audioController.configureObservability(recorder: observabilityRecorder, skill: request.skill)
        wireAudioRecorderIfNeeded()
    }

    deinit {
        loadTask?.cancel()
        let leftoverURL = draftFileTracker.value
        draftFileTracker.value = nil
        if let leftoverURL, leftoverURL.isFileURL {
            try? FileManager.default.removeItem(at: leftoverURL)
        }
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
                self?.audioRecorder?.cancelRecording(reason: "lifecycle_background")
            },
            onTerminate: { [weak self] in
                self?.audioController.cleanup()
                self?.audioRecorder?.cancelRecording(reason: "app_terminate")
                self?.discardPendingSpokenDraft(stopAudio: false)
            }
        )
        loadSession(scope: request.scope, isRetest: request.isRetest)
    }

    func setTabActive(_ active: Bool) {
        isTabActive = active
        sessionTracker.setTabActive(active)
        if !active {
            audioController.stop()
            audioRecorder?.cancelRecording(reason: "tab_inactive")
        }
    }

    func startRetest() {
        request = ReviewVerificationRequest(
            segment: request.segment,
            target: request.target,
            recordTitle: request.recordTitle,
            isRetest: true,
            scope: .allDrills
        )
        loadSession(scope: .allDrills, isRetest: true)
    }

    func startRerecordUnpassed() {
        request = ReviewVerificationRequest(
            segment: request.segment,
            target: request.target,
            recordTitle: request.recordTitle,
            isRetest: false,
            scope: .unpassedOnly
        )
        loadSession(scope: .unpassedOnly, isRetest: false)
    }

    func retryLoad() {
        loadSession(scope: request.scope, isRetest: request.isRetest)
    }

    func dismissPersistenceError() {
        persistenceErrorMessage = nil
    }

    func teardown(exitReason: String) {
        guard !isTornDown else { return }
        isTornDown = true
        sessionGeneration &+= 1
        loadTask?.cancel()
        loadTask = nil
        audioRecorder?.onRecordingFinished = nil
        audioRecorder?.onRecordingTooShort = nil
        audioRecorder?.cancelRecording(reason: exitReason)
        audioRecorder?.onTelemetryEvent = nil
        discardPendingSpokenDraft(stopAudio: false)
        audioController.cleanup()
        sessionTracker.detach(exitReason: exitReason)
        if hasMutatedProgress {
            hasMutatedProgress = false
            onProgressChanged()
        }
    }

    func loadSession(scope: ReviewVerificationScope, isRetest: Bool) {
        loadTask?.cancel()
        loadGeneration &+= 1
        sessionGeneration &+= 1
        let expectedLoadGen = loadGeneration

        audioController.cleanup()
        audioRecorder?.cancelRecording(reason: "reload")
        discardPendingSpokenDraft(stopAudio: false)
        isSavingSpokenDraft = false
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
        spokenTooShortMessage = nil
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
                        "code": "load_failed",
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
                            "code": "invalid_payload",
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
                if !payload.invalidDrillErrors.isEmpty {
                    self.onShowNotice?("已跳过 \(payload.invalidDrillErrors.count) 道格式异常的验收题", .info)
                }

                let selectedDrills: [PreparedReviewDrill]
                switch scope {
                case .allDrills:
                    selectedDrills = payload.preparedDrills
                case .unpassedOnly:
                    selectedDrills = payload.preparedDrills.filter { !$0.record.isPassed }
                case .actionableOnly:
                    if skill == .speaking {
                        selectedDrills = payload.preparedDrills.filter {
                            !$0.record.isPassed && $0.record.reviewStatus != .submitted
                        }
                    } else {
                        selectedDrills = payload.preparedDrills.filter { !$0.record.isPassed }
                    }
                }

                if selectedDrills.isEmpty {
                    let totalCount = payload.preparedDrills.count
                    let passedCount = payload.preparedDrills.filter(\.record.isPassed).count
                    let submittedCount = payload.preparedDrills.filter {
                        !$0.record.isPassed && $0.record.reviewStatus == .submitted
                    }.count
                    if skill == .speaking && submittedCount > 0 {
                        self.phase = .awaitingAgyReview(
                            totalCount: totalCount,
                            passedCount: passedCount,
                            submittedCount: submittedCount
                        )
                    } else {
                        self.phase = .alreadyAllPassed(totalCount: totalCount)
                    }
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
        spokenTooShortMessage = nil
        persistenceErrorMessage = nil
        audioController.cleanup()
        audioRecorder?.cancelRecording(reason: "drill_switch")
        discardPendingSpokenDraft(stopAudio: false)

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
        recordAndApplyClozeEvaluation(
            entry: entry,
            eval: eval,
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
        guard phase == .active, !isSavingSpokenDraft, let drill = currentDrill, let url = drill.questionAudioURL else { return }
        audioRecorder?.cancelRecording(reason: "audio_playback")
        audioController.toggleShortTrack(
            trackKey: "speaking-question:\(drill.id)",
            url: url,
            drillId: drill.id,
            trackKind: "question"
        )
    }

    func toggleSpeakingPreviousUserAudio() {
        guard phase == .active, !isSavingSpokenDraft, let drill = currentDrill, let url = drill.previousUserAudioURL else { return }
        audioRecorder?.cancelRecording(reason: "audio_playback")
        audioController.toggleShortTrack(
            trackKey: "speaking-previous:\(drill.id)",
            url: url,
            drillId: drill.id,
            trackKind: "previous_user_audio"
        )
    }

    func toggleSpeakingDraftAudio() {
        guard phase == .active, !isSavingSpokenDraft, let draft = pendingSpokenDraft, let drill = currentDrill else { return }
        audioController.toggleShortTrack(
            trackKey: "speaking-draft:\(draft.id.uuidString)",
            url: draft.tempFileURL,
            drillId: drill.id,
            trackKind: "draft_preview"
        )
    }

    func beginSpokenRecording(autoStartAfterPermission: Bool) {
        guard phase == .active, !isSavingSpokenDraft, let recorder = audioRecorder else { return }
        spokenTooShortMessage = nil
        persistenceErrorMessage = nil
        discardPendingSpokenDraft(stopAudio: true)
        audioController.stop()
        recorder.startRecording(autoStartAfterPermission: autoStartAfterPermission)
    }

    func finishSpokenRecording() {
        audioRecorder?.finishRecording()
    }

    func cancelSpokenRecording() {
        audioRecorder?.cancelRecording(reason: "user_cancelled")
    }

    func rerecordSpokenDraft() {
        guard phase == .active, !isSavingSpokenDraft else { return }
        spokenTooShortMessage = nil
        persistenceErrorMessage = nil
        discardPendingSpokenDraft(stopAudio: true)
    }

    func savePendingSpokenDraftAndAdvance() {
        guard phase == .active,
              !isSavingSpokenDraft,
              let entry = currentEntry,
              let draft = pendingSpokenDraft,
              draft.drillId == entry.drill.id
        else { return }

        let draftTrackKey = "speaking-draft:\(draft.id.uuidString)"
        if audioController.activeTrackKey == draftTrackKey {
            audioController.cleanup()
        } else {
            audioController.stop()
        }

        isSavingSpokenDraft = true
        persistenceErrorMessage = nil
        inFlightSaveURL = draft.tempFileURL
        draftFileTracker.value = nil

        let drill = entry.drill
        let drillId = drill.id
        let turnId = drill.record.speakingTurnId ?? 0
        let tempURL = draft.tempFileURL
        let durationSec = draft.durationSec
        let audioDurationMs = max(0, Int((durationSec * 1000.0).rounded()))
        let attemptNumber = (attemptCountByDrillId[drillId] ?? 0) + 1
        let expectedSessionGen = sessionGeneration
        let priorTask = persistenceTailTask
        let db = databaseManager
        let recorder = observabilityRecorder
        let notifyProgressChanged = onProgressChanged
        let notifyNotice = onShowNotice

        persistenceTailTask = Task { @MainActor [weak self] in
            await priorTask?.value
            let result: Result<ReviewDrillRecord, Error> = await Task.detached(priority: .userInitiated) {
                do {
                    let relPath = try db.attachmentStore.saveAttachment(
                        fromFileURL: tempURL,
                        kind: .audio,
                        preferredExtension: "m4a"
                    )
                    let updated = try db.submitSpokenReviewDrillRecording(
                        drillID: drillId,
                        audioLocalPath: relPath,
                        audioDurationSec: durationSec
                    )
                    try? FileManager.default.removeItem(at: tempURL)
                    return .success(updated)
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
                if self.inFlightSaveURL == tempURL {
                    self.inFlightSaveURL = nil
                }
                self.hasMutatedProgress = true
                guard !self.isTornDown, self.sessionGeneration == expectedSessionGen else {
                    self.hasMutatedProgress = false
                    notifyProgressChanged()
                    return
                }

                self.pendingSpokenDraft = nil
                self.isSavingSpokenDraft = false
                self.attemptCountByDrillId[drillId] = attemptNumber
                self.totalAttempts += 1
                self.settledDrillIds.insert(drillId)
                self.sessionTracker.updateProgress(passedCount: self.settledDrillIds.count, attempts: self.totalAttempts)

                var attemptMeta: [String: String] = [
                    "skill": drill.record.skill.rawValue,
                    "drill_kind": drill.record.drillKind.rawValue,
                    "drill_id": "\(drillId)",
                    "speaking_turn_id": "\(turnId)",
                    "attempt_number": "\(attemptNumber)",
                    "outcome": "submitted",
                    "audio_duration_ms": "\(audioDurationMs)",
                    "is_requeue_retry": entry.isRequeueRetry ? "1" : "0",
                ]
                if let fileBytes = draft.fileBytes {
                    attemptMeta["file_bytes"] = "\(max(0, fileBytes))"
                }
                if !draft.runId.isEmpty {
                    attemptMeta["run_id"] = draft.runId
                }
                recorder?.recordUIEvent(
                    type: .drillAttempt,
                    entityType: "review_drill",
                    entityId: "\(drillId)",
                    durationMs: audioDurationMs,
                    meta: attemptMeta
                )

                self.advanceAfterSpokenSubmission()

            case .failure(let error):
                let detail = ObsSanitizer.sanitizeText(error.localizedDescription, maxLength: 256)
                ObsLog.drills.error(
                    "submitSpokenReviewDrillRecording failed (drill_id=\(drillId), turn_id=\(turnId)): \(detail, privacy: .public)"
                )
                recorder?.recordUIEvent(
                    type: .uiError,
                    entityType: "review_drills",
                    entityId: "submit_spoken_failed",
                    meta: [
                        "source": "review_drills",
                        "code": "submit_spoken_failed",
                        "skill": "speaking",
                        "drill_id": "\(drillId)",
                        "speaking_turn_id": "\(turnId)",
                        "message": detail,
                    ]
                )
                notifyNotice?("保存口语录音失败：\(detail)", .error)

                guard let self, !self.isTornDown, self.sessionGeneration == expectedSessionGen else {
                    try? FileManager.default.removeItem(at: tempURL)
                    return
                }
                if self.inFlightSaveURL == tempURL {
                    self.inFlightSaveURL = nil
                }
                self.draftFileTracker.value = tempURL
                self.isSavingSpokenDraft = false
                self.persistenceErrorMessage = "保存口语录音失败：\(detail)"
            }
        }
    }

    func advanceToNext() {
        guard phase == .active, stepEvaluation != nil else { return }
        audioController.cleanup()
        audioRecorder?.cancelRecording(reason: "advance")

        let next = currentIndex + 1
        if next < queue.count {
            currentIndex = next
            prepareCurrentDrillPresentation(autoPlayListening: true)
        } else {
            let durationMs = sessionTracker.end(outcome: .passed, exitReason: "completed") ?? 0
            finalDurationMs = durationMs
            phase = .summary
            if hasMutatedProgress {
                hasMutatedProgress = false
                onProgressChanged()
            }
        }
    }

    private func advanceAfterSpokenSubmission() {
        audioController.cleanup()
        audioRecorder?.cancelRecording(reason: "advance")

        let next = currentIndex + 1
        if next < queue.count {
            currentIndex = next
            prepareCurrentDrillPresentation(autoPlayListening: true)
        } else {
            let durationMs = sessionTracker.end(outcome: .submitted, exitReason: "completed") ?? 0
            finalDurationMs = durationMs
            phase = .summary
            if hasMutatedProgress {
                hasMutatedProgress = false
                onProgressChanged()
            }
        }
    }

    private func discardPendingSpokenDraft(stopAudio: Bool) {
        guard let draft = pendingSpokenDraft else { return }
        if stopAudio {
            let trackKey = "speaking-draft:\(draft.id.uuidString)"
            if audioController.activeTrackKey == trackKey {
                audioController.cleanup()
            }
        }
        pendingSpokenDraft = nil
        if draftFileTracker.value == draft.tempFileURL {
            draftFileTracker.value = nil
        }
        if inFlightSaveURL != draft.tempFileURL {
            if let recorder = audioRecorder {
                recorder.discardTempFile(draft.tempFileURL)
            } else {
                try? FileManager.default.removeItem(at: draft.tempFileURL)
            }
        }
    }

    private func handleSpokenRecordingFinished(
        url: URL,
        durationSec: Double,
        metrics: LocalAudioRecordingMetrics
    ) {
        guard phase == .active,
              !isSavingSpokenDraft,
              let entry = currentEntry,
              entry.drill.spokenPayload != nil
        else {
            audioRecorder?.discardTempFile(url)
            return
        }
        discardPendingSpokenDraft(stopAudio: true)
        spokenTooShortMessage = nil
        persistenceErrorMessage = nil
        let draft = SpokenRecordingDraft(
            drillId: entry.drill.id,
            tempFileURL: url,
            durationSec: durationSec,
            fileBytes: metrics.fileBytes,
            runId: metrics.runId
        )
        pendingSpokenDraft = draft
        draftFileTracker.value = url
    }

    private func handleSpokenRecordingTooShort(
        durationSec: Double,
        metrics: LocalAudioRecordingMetrics
    ) {
        guard phase == .active, currentEntry?.drill.spokenPayload != nil else { return }
        let minSec = audioRecorder?.minValidDurationSec ?? LocalAudioRecorder.defaultMinValidDurationSec
        if durationSec >= minSec && (metrics.fileBytes ?? 0) <= 0 {
            spokenTooShortMessage = "未检测到有效录音信号，请检查麦克风输入设备后重试。"
        } else {
            spokenTooShortMessage = "录音时间过短，请完整复述语义要点后再结束录音。"
        }
    }

    private func recordAndApplyClozeEvaluation(
        entry: ReviewDrillQueueEntry,
        eval: ClozeDrillEvaluation,
        evalMs: Double,
        failReason: String?,
        extraAttemptMeta: [String: String]
    ) {
        let drill = entry.drill
        let drillId = drill.id
        let passed = eval.passed
        let attemptNumber = (attemptCountByDrillId[drillId] ?? 0) + 1
        attemptCountByDrillId[drillId] = attemptNumber
        totalAttempts += 1

        stepEvaluation = .cloze(eval)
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
                        "code": "record_attempt_failed",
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

    private func wireAudioRecorderIfNeeded() {
        guard let recorder = audioRecorder else { return }
        recorder.onTelemetryEvent = { [weak self] event in
            self?.handleAudioRecordingTelemetry(event)
        }
        recorder.onRecordingFinished = { [weak self] url, durationSec, metrics in
            self?.handleSpokenRecordingFinished(url: url, durationSec: durationSec, metrics: metrics)
        }
        recorder.onRecordingTooShort = { [weak self] durationSec, metrics in
            self?.handleSpokenRecordingTooShort(durationSec: durationSec, metrics: metrics)
        }
    }

    private func handleAudioRecordingTelemetry(_ event: LocalAudioRecordingTelemetryEvent) {
        let drillId = currentEntry?.drill.id ?? 0
        let turnId = currentEntry?.drill.record.speakingTurnId ?? 0
        let baseMeta: [String: String] = [
            "skill": "speaking",
            "drill_kind": ReviewDrillKind.spokenRetell.rawValue,
            "drill_id": "\(drillId)",
            "speaking_turn_id": "\(turnId)",
            "run_id": event.runId,
        ]

        switch event.stage {
        case .recordingStart:
            if let ms = event.startMs, ms.isFinite {
                observabilityRecorder?.recordPerfSample(
                    kind: .fluidity,
                    metricName: ObsPerfMetricName.recordingStartMs,
                    value: (max(0, ms) * 1000.0).rounded() / 1000.0,
                    unit: "ms",
                    meta: baseMeta
                )
            }

        case .recorded:
            if let ms = event.stopMs, ms.isFinite {
                observabilityRecorder?.recordPerfSample(
                    kind: .fluidity,
                    metricName: ObsPerfMetricName.recordingStopMs,
                    value: (max(0, ms) * 1000.0).rounded() / 1000.0,
                    unit: "ms",
                    meta: baseMeta
                )
            }
            observabilityRecorder?.recordUIEvent(
                type: .audioRecording,
                entityType: "review_drill",
                entityId: "\(drillId)",
                durationMs: event.durationMs,
                meta: event.toObservabilityMeta(extra: baseMeta)
            )

        case .tooShort:
            if let ms = event.stopMs, ms.isFinite {
                observabilityRecorder?.recordPerfSample(
                    kind: .fluidity,
                    metricName: ObsPerfMetricName.recordingStopMs,
                    value: (max(0, ms) * 1000.0).rounded() / 1000.0,
                    unit: "ms",
                    meta: baseMeta
                )
            }
            observabilityRecorder?.recordUIEvent(
                type: .audioRecording,
                entityType: "review_drill",
                entityId: "\(drillId)",
                durationMs: event.durationMs,
                meta: event.toObservabilityMeta(extra: baseMeta)
            )

        case .cancelled:
            observabilityRecorder?.recordUIEvent(
                type: .audioRecording,
                entityType: "review_drill",
                entityId: "\(drillId)",
                durationMs: event.durationMs,
                meta: event.toObservabilityMeta(extra: baseMeta)
            )
            if phase == .active && currentEntry?.drill.spokenPayload != nil && pendingSpokenDraft == nil {
                if event.reason == "audio_configuration_changed" {
                    spokenTooShortMessage = "音频输入设备发生变化，本次录音已中断，请重新录制。"
                } else if event.reason == "lifecycle_background" {
                    spokenTooShortMessage = "应用切换至后台，本次录音已中断，请重新录制。"
                }
            }

        case .micDenied, .error:
            if let ms = event.stopMs, ms.isFinite {
                observabilityRecorder?.recordPerfSample(
                    kind: .fluidity,
                    metricName: ObsPerfMetricName.recordingStopMs,
                    value: (max(0, ms) * 1000.0).rounded() / 1000.0,
                    unit: "ms",
                    meta: baseMeta
                )
            }
            observabilityRecorder?.recordUIEvent(
                type: .audioRecording,
                entityType: "review_drill",
                entityId: "\(drillId)",
                durationMs: event.durationMs,
                meta: event.toObservabilityMeta(extra: baseMeta)
            )
            let errCode = event.errorCode.map(String.init) ?? event.stage.rawValue
            let errDetail = event.errorMessage ?? event.reason ?? event.stage.rawValue
            ObsLog.audioRecorder.error(
                "Local audio recording telemetry error (stage=\(event.stage.rawValue, privacy: .public), drill_id=\(drillId), turn_id=\(turnId), code=\(errCode, privacy: .public)): \(errDetail, privacy: .public)"
            )
            observabilityRecorder?.recordRecentError(
                source: "local_audio_recorder",
                code: errCode,
                message: "drill#\(drillId) \(event.stage.rawValue): \(errDetail)"
            )

        case .authRequest:
            ObsLog.audioRecorder.info(
                "Local audio recorder auth request (drill_id=\(drillId), turn_id=\(turnId), reason=\(event.reason ?? "", privacy: .public))"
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
                    previousUserAudioURL: nil
                ))

            case .spokenRetell:
                guard let payload = record.decodedSpokenPayload else {
                    invalidErrors.append("drill#\(record.id) failed to decode SpokenRetellPayload")
                    continue
                }
                let turn = record.speakingTurnId.flatMap { speakingTurnById[$0] }
                let qURL = turn?.questionAudioLocalPath.dsNonEmpty.flatMap(store.existingFileURL(forRelativePath:))
                let prevUserURL = record.userAudioLocalPath.dsNonEmpty.flatMap(store.existingFileURL(forRelativePath:))
                prepared.append(PreparedReviewDrill(
                    record: record,
                    clozePayload: nil,
                    spokenPayload: payload,
                    listeningAudioURL: nil,
                    readingPassageBlocks: [],
                    speakingTurnPart: turn?.part ?? 1,
                    examinerQuestion: turn?.examinerQuestion.dsTrimmed ?? "",
                    questionAudioURL: qURL,
                    previousUserAudioURL: prevUserURL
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
