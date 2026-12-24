import AppKit
import CryptoKit
import Foundation
import IELTSData
import SwiftUI

public enum ReviewVerificationScope: Equatable, Hashable, Sendable { case actionableOnly, unpassedOnly, allDrills }

public struct ReviewVerificationRequest: Identifiable, Equatable, Hashable, Sendable {
    public let id: UUID
    public let segment: ReviewSegment
    public let target: ReviewDrillTarget
    public let recordTitle: String
    public let isRetest: Bool
    public let scope: ReviewVerificationScope

    public init(
        id: UUID = UUID(), segment: ReviewSegment, target: ReviewDrillTarget,
        recordTitle: String, isRetest: Bool, scope: ReviewVerificationScope? = nil
    ) {
        (self.id, self.segment, self.target, self.recordTitle, self.isRetest) = (id, segment, target, recordTitle, isRetest)
        self.scope = scope ?? (isRetest ? .allDrills : .actionableOnly)
    }

    var skill: ReviewDrillSkill {
        switch segment {
        case .listening: .listening
        case .reading: .reading
        case .writing: .writing
        case .speaking: .speaking
        }
    }
}

struct ReviewVerificationPassageBlock: Identifiable, Hashable, Sendable {
    let id, label, text: String
}

struct PreparedReviewDrill: Identifiable, Hashable, Sendable {
    var id: Int64 { record.id }
    let record: ReviewDrillRecord
    let clozePayload: ClozeDrillPayload?
    let orderedClozeBlanks: [ClozeBlank]
    let pretokenizedClozeTokens: [InlineClozeToken]
    let spokenPayload: SpokenRetellPayload?
    let listeningAudioURL: URL?
    let readingPassageBlocks: [ReviewVerificationPassageBlock]
    let speakingTurnPart: Int
    let examinerQuestion: String
    let questionAudioURL, previousUserAudioURL: URL?
    let listeningAudioLocalPath: String
    let questionAudioLocalPath: String
    let previousUserAudioTakeId: Int64?

    init(
        record: ReviewDrillRecord, clozePayload: ClozeDrillPayload? = nil, spokenPayload: SpokenRetellPayload? = nil,
        listeningAudioURL: URL? = nil, readingPassageBlocks: [ReviewVerificationPassageBlock] = [],
        speakingTurnPart: Int = 1, examinerQuestion: String = "",
        questionAudioURL: URL? = nil, previousUserAudioURL: URL? = nil,
        listeningAudioLocalPath: String = "", questionAudioLocalPath: String = "",
        previousUserAudioTakeId: Int64? = nil
    ) {
        self.record = record
        self.clozePayload = clozePayload
        self.orderedClozeBlanks = clozePayload.map { $0.blanks.sortedByKeyIfNeeded(\.index) } ?? []
        self.pretokenizedClozeTokens = clozePayload.map { InlineClozeTokenizer.tokenize($0.templateSegments()) } ?? []
        self.spokenPayload = spokenPayload
        self.listeningAudioURL = listeningAudioURL
        self.readingPassageBlocks = readingPassageBlocks
        self.speakingTurnPart = speakingTurnPart
        self.examinerQuestion = examinerQuestion
        self.questionAudioURL = questionAudioURL
        self.previousUserAudioURL = previousUserAudioURL
        self.listeningAudioLocalPath = listeningAudioLocalPath
        self.questionAudioLocalPath = questionAudioLocalPath
        self.previousUserAudioTakeId = previousUserAudioTakeId
    }

    var speakingCueCardLines: [String] { speakingTurnPart == 2 ? examinerQuestion.speakingCueCardLines : [] }
}

@MainActor
final class ClozeDraftInputStore: ObservableObject {
    @Published var inputs: [Int: String] = [:]

    func reset() { if !inputs.isEmpty { inputs = [:] } }

    func hasAnyInput(for blanks: [ClozeBlank]) -> Bool {
        blanks.contains { !(inputs[$0.index]?.dsTrimmed.isEmpty ?? true) }
    }
}

struct SpokenRecordingDraft: Identifiable, Equatable, Hashable, Sendable {
    let id: UUID
    let drillId: Int64
    let tempFileURL: URL
    let durationSec: Double
    let fileBytes: Int64?
    let runId: String
    let sampleRate: Int?
    let channelCount: Int?

    init(
        id: UUID = UUID(), drillId: Int64, tempFileURL: URL,
        durationSec: Double, fileBytes: Int64? = nil, runId: String = "",
        sampleRate: Int? = nil, channelCount: Int? = nil
    ) {
        (self.id, self.drillId, self.tempFileURL, self.fileBytes, self.runId) = (id, drillId, tempFileURL, fileBytes, runId)
        self.durationSec = (durationSec.isFinite && durationSec >= 0) ? durationSec : 0
        self.sampleRate = sampleRate
        self.channelCount = channelCount
    }
}

private struct ClozeBlankInputTelemetryItem: Encodable {
    let index: Int
    let expected: String
    let submitted: String
    let matched: Bool
}

private struct SavedSpokenTakePayload: Sendable {
    let updated: ReviewDrillRecord
    let relPath: String
    let audioTakeId: Int64?
    let audioSHA256: String
    let audioBytes: Int64?
}

struct ReviewDrillQueueEntry: Identifiable, Equatable {
    let id = UUID()
    let drill: PreparedReviewDrill
    let isRequeueRetry: Bool

    init(drill: PreparedReviewDrill, isRequeueRetry: Bool = false) {
        (self.drill, self.isRequeueRetry) = (drill, isRequeueRetry)
    }
}

public enum ReviewVerificationPhase: Equatable {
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
        recorder: ObservabilityRecorder?, skill: ReviewDrillSkill, target: ReviewDrillTarget,
        totalCount: Int, isRetest: Bool, isTabActive: Bool
    ) {
        self.recorder = recorder
        self.isTabActive = isTabActive
        if activeSessionId != nil { _ = end(outcome: .abandoned, exitReason: "restart") }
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
        emitSessionEvent(outcome: "started", sessionId: sessionId, durationMs: nil, allPassed: false, exitReason: "")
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
        emitSessionEvent(
            outcome: outcome.rawValue, sessionId: sessionId, durationMs: durationMs,
            allPassed: outcome == .passed, exitReason: exitReason
        )
        return durationMs
    }

    private func emitSessionEvent(
        outcome: String, sessionId: String, durationMs: Int?, allPassed: Bool, exitReason: String
    ) {
        recorder?.recordUIEvent(
            type: .drillSession, entityType: activeTarget.targetType, entityId: "\(activeTarget.recordId)",
            durationMs: durationMs,
            meta: [
                "outcome": outcome, "drill_session_id": sessionId, "skill": activeSkill.rawValue,
                "target_table": activeTarget.targetType, "target_id": "\(activeTarget.recordId)",
                "total_count": "\(totalCount)", "passed_count": "\(passedCount)", "attempts": "\(attempts)",
                "duration_ms": "\(durationMs ?? 0)", "all_passed": allPassed ? "1" : "0",
                "is_retest": isRetest ? "1" : "0", "exit_reason": exitReason,
            ]
        )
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
public final class ReviewVerificationSessionModel: ObservableObject {
    private let databaseManager: DatabaseManager
    private weak var observabilityRecorder: ObservabilityRecorder?
    private let onProgressChanged: () -> Void
    private let onShowNotice: ((_ message: String, _ kind: DSStatusPill.Kind) -> Void)?

    let audioController = DrillClipAudioController()
    public let audioRecorder: LocalAudioRecorder?
    let clozeInputStore = ClozeDraftInputStore()

    @Published private(set) var request: ReviewVerificationRequest
    @Published public private(set) var phase: ReviewVerificationPhase = .loading
    @Published private(set) var queue: [ReviewDrillQueueEntry] = []
    @Published private(set) var currentIndex = 0
    @Published private(set) var initialUniqueCount = 0
    @Published private(set) var settledDrillIds: Set<Int64> = []
    @Published private(set) var totalAttempts = 0
    @Published private(set) var finalDurationMs = 0
    @Published private(set) var stepEvaluation: ReviewDrillStepEvaluation?
    @Published private(set) var pendingSpokenDraft: SpokenRecordingDraft?
    @Published private(set) var isSavingSpokenDraft = false
    @Published private(set) var spokenTooShortMessage: String?
    @Published private(set) var persistenceErrorMessage: String?

    var clozeInputs: [Int: String] {
        get { clozeInputStore.inputs }
        set { clozeInputStore.inputs = newValue }
    }

    private let sessionTracker = ReviewVerificationSessionTracker()
    private let draftFileTracker = UncheckedSendableBox<URL?>(nil)
    private var sessionTraceSpan: ObsActiveSpan?
    private var activeLoadSpan: ObsActiveSpan?
    private var activeRecordingSpan: ObsActiveSpan?
    private var activeRecordingTrigger = "button"
    private var activeRecordingStopTrigger = "button"
    private var inFlightSaveURL: URL?
    private var attemptCountByDrillId: [Int64: Int] = [:]
    private var loadTask: Task<Void, Never>?
    private var persistenceTailTask: Task<Void, Never>?
    private var loadGeneration: UInt64 = 0
    private var sessionGeneration: UInt64 = 0
    private var isTornDown = false
    private var isTabActive = true
    private var hasMutatedProgress = false

    public init(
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
        guard phase == .active, stepEvaluation == nil, let drill = currentDrill, drill.clozePayload != nil else { return false }
        return clozeInputStore.hasAnyInput(for: drill.orderedClozeBlanks)
    }

    public func attachAndStart() {
        isTornDown = false
        sessionTracker.attach(
            recorder: observabilityRecorder,
            isTabActive: isTabActive,
            onBackgrounded: { [weak self] in
                self?.audioController.stop(endReason: "lifecycle_background")
                self?.activeRecordingStopTrigger = "lifecycle"
                self?.audioRecorder?.cancelRecording(reason: "lifecycle_background")
            },
            onTerminate: { [weak self] in
                self?.recordAbandonedClozeDraftIfNeeded(exitReason: "app_terminate")
                self?.audioController.cleanup(endReason: "app_terminate")
                self?.activeRecordingStopTrigger = "lifecycle"
                self?.audioRecorder?.cancelRecording(reason: "app_terminate")
                self?.discardPendingSpokenDraft(stopAudio: false, discardReason: "app_terminate")
            }
        )
        loadSession(scope: request.scope, isRetest: request.isRetest)
    }

    func setTabActive(_ active: Bool) {
        isTabActive = active
        sessionTracker.setTabActive(active)
        if !active {
            audioController.stop(endReason: "tab_inactive")
            activeRecordingStopTrigger = "lifecycle"
            audioRecorder?.cancelRecording(reason: "tab_inactive")
        }
    }

    private func reloadWithScope(_ scope: ReviewVerificationScope, isRetest: Bool) {
        request = ReviewVerificationRequest(
            segment: request.segment, target: request.target, recordTitle: request.recordTitle,
            isRetest: isRetest, scope: scope
        )
        loadSession(scope: scope, isRetest: isRetest)
    }

    func startRetest() {
        observabilityRecorder?.recordUIEvent(
            type: .reviewAction, entityType: request.target.targetType, entityId: "\(request.target.recordId)",
            meta: ["skill": request.skill.rawValue, "action": "verification_retest", "trigger": "button"],
            surface: "review.verification", controlId: "verification.retest"
        )
        reloadWithScope(.allDrills, isRetest: true)
    }

    func startRerecordUnpassed() {
        observabilityRecorder?.recordUIEvent(
            type: .reviewAction, entityType: request.target.targetType, entityId: "\(request.target.recordId)",
            meta: ["skill": request.skill.rawValue, "action": "verification_rerecord_unpassed", "trigger": "button"],
            surface: "review.verification", controlId: "verification.rerecord_unpassed"
        )
        reloadWithScope(.unpassedOnly, isRetest: false)
    }
    func retryLoad() {
        if case .loadError(let prevMsg) = phase {
            observabilityRecorder?.recordErrorAndRecovery(
                category: .database, source: "review_drills", code: "load_failed",
                message: prevMsg, recovery: .retry, extra: ["skill": request.skill.rawValue]
            )
        }
        loadSession(scope: request.scope, isRetest: request.isRetest)
    }

    func dismissPersistenceError() {
        if let prev = persistenceErrorMessage {
            observabilityRecorder?.recordErrorAndRecovery(
                category: .storage, source: "review_drills", code: "persistence_error",
                message: prev, recovery: .dismiss, trace: sessionTraceSpan?.context,
                extra: ["skill": request.skill.rawValue]
            )
        }
        persistenceErrorMessage = nil
    }

    private func finishActiveSpans(status: ObsSpanStatus, reason: String) {
        activeLoadSpan?.end(status: status, attributes: ["reason": reason])
        activeLoadSpan = nil
        activeRecordingSpan?.end(status: status, attributes: ["reason": reason])
        activeRecordingSpan = nil
        sessionTraceSpan?.end(status: status, attributes: ["reason": reason])
        sessionTraceSpan = nil
    }

    public func teardown(exitReason: String) {
        guard !isTornDown else { return }
        recordAbandonedClozeDraftIfNeeded(exitReason: exitReason)
        isTornDown = true
        sessionGeneration &+= 1
        loadTask?.cancel()
        loadTask = nil
        finishActiveSpans(status: .cancelled, reason: exitReason)
        audioRecorder?.onRecordingFinished = nil
        audioRecorder?.onRecordingTooShort = nil
        activeRecordingStopTrigger = "abandon"
        audioRecorder?.cancelRecording(reason: exitReason)
        audioRecorder?.onTelemetryEvent = nil
        discardPendingSpokenDraft(stopAudio: false, discardReason: exitReason)
        audioController.cleanup(endReason: exitReason)
        sessionTracker.detach(exitReason: exitReason)
        if hasMutatedProgress {
            hasMutatedProgress = false
            onProgressChanged()
        }
    }

    func loadSession(scope: ReviewVerificationScope, isRetest: Bool) {
        recordAbandonedClozeDraftIfNeeded(exitReason: "reload")
        loadTask?.cancel()
        loadGeneration &+= 1
        sessionGeneration &+= 1
        let expectedLoadGen = loadGeneration

        finishActiveSpans(status: .cancelled, reason: "reload")
        audioController.cleanup(endReason: "reload")
        activeRecordingStopTrigger = "reload"
        audioRecorder?.cancelRecording(reason: "reload")
        discardPendingSpokenDraft(stopAudio: false, discardReason: "reload")
        isSavingSpokenDraft = false
        phase = .loading
        queue = []
        currentIndex = 0
        initialUniqueCount = 0
        settledDrillIds = []
        attemptCountByDrillId = [:]
        totalAttempts = 0
        finalDurationMs = 0
        clozeInputStore.reset()
        stepEvaluation = nil
        spokenTooShortMessage = nil
        persistenceErrorMessage = nil

        let db = databaseManager
        let target = request.target
        let skill = request.skill
        let recorder = observabilityRecorder
        let loadSpan = recorder?.startTrace(
            name: "review_verification_load", kind: .drill,
            attributes: ["skill": skill.rawValue, "target": "\(target.targetType)#\(target.recordId)"],
            persistPerfSample: true, minPersistMs: 25.0
        )
        activeLoadSpan = loadSpan

        loadTask = Task { @MainActor [weak self] in
            let loaded: Result<PreparedLoadPayload, Error> = await Task.detached(priority: .userInitiated) {
                do {
                    return .success(try Self.fetchAndPrepareSession(db: db, target: target, skill: skill, observabilityRecorder: recorder))
                } catch {
                    return .failure(error)
                }
            }.value

            guard let self, !Task.isCancelled, !self.isTornDown, self.loadGeneration == expectedLoadGen else {
                loadSpan?.end(status: .cancelled, attributes: ["reason": "superseded"])
                return
            }
            self.activeLoadSpan = nil

            switch loaded {
            case .failure(let error):
                let detail = ObsSanitizer.sanitizeText(error.localizedDescription, maxLength: 256)
                loadSpan?.end(status: .error, attributes: ["error": detail])
                ObsLog.drills.error(
                    "Failed to load review drills (skill=\(skill.rawValue, privacy: .public), target=\(target.targetType, privacy: .public)#\(target.recordId)): \(detail, privacy: .public)"
                )
                Self.recordDrillUIError(
                    recorder: self.observabilityRecorder, code: "load_failed", skill: skill.rawValue, detail: detail,
                    extra: ["target_table": target.targetType, "target_id": "\(target.recordId)"]
                )
                self.phase = .loadError(detail)
                self.onShowNotice?("加载验收题失败：\(detail)", .error)

            case .success(let payload):
                for invalid in payload.invalidDrillErrors {
                    ObsLog.drills.error("Invalid review drill payload: \(invalid, privacy: .public)")
                    Self.recordDrillUIError(
                        recorder: self.observabilityRecorder, code: "invalid_payload", skill: skill.rawValue, detail: invalid,
                        extra: ["target_table": target.targetType, "target_id": "\(target.recordId)"]
                    )
                }

                if payload.totalRawCount == 0 {
                    loadSpan?.end(status: .ok, attributes: ["outcome": "empty"])
                    self.observabilityRecorder?.recordEdgeState(
                        kind: .emptyFilter, screen: "review.verification", detail: "no_drills",
                        trace: loadSpan?.context, extra: ["skill": skill.rawValue]
                    )
                    self.phase = .emptyNoDrills
                    return
                }
                if payload.preparedDrills.isEmpty {
                    let msg = "验收题数据格式异常，请重新同步验收题。"
                    loadSpan?.end(status: .error, attributes: ["outcome": "invalid_payload"])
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
                        loadSpan?.end(status: .ok, attributes: ["outcome": "awaiting_agy_review"])
                        self.observabilityRecorder?.recordEdgeState(
                            kind: .ungradedWaiting, screen: "review.verification", detail: "awaiting_agy_review",
                            trace: loadSpan?.context, extra: ["skill": skill.rawValue, "submitted_count": "\(submittedCount)"]
                        )
                        self.phase = .awaitingAgyReview(
                            totalCount: totalCount,
                            passedCount: passedCount,
                            submittedCount: submittedCount
                        )
                    } else {
                        loadSpan?.end(status: .ok, attributes: ["outcome": "already_all_passed"])
                        self.observabilityRecorder?.recordEdgeState(
                            kind: .zeroPendingReview, screen: "review.verification", detail: "all_drills_passed",
                            trace: loadSpan?.context, extra: ["skill": skill.rawValue, "total_count": "\(totalCount)"]
                        )
                        self.phase = .alreadyAllPassed(totalCount: totalCount)
                    }
                    return
                }

                loadSpan?.end(status: .ok, attributes: ["selected_count": "\(selectedDrills.count)"])
                self.sessionTraceSpan = self.observabilityRecorder?.startTrace(
                    name: "review_verification_session", kind: .drill,
                    attributes: [
                        "skill": skill.rawValue, "target": "\(target.targetType)#\(target.recordId)",
                        "total_count": "\(selectedDrills.count)", "is_retest": isRetest ? "1" : "0",
                    ],
                    persistPerfSample: true, minPersistMs: 0
                )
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
        clozeInputStore.reset()
        stepEvaluation = nil
        spokenTooShortMessage = nil
        persistenceErrorMessage = nil
        activeRecordingSpan?.end(status: .cancelled, attributes: ["reason": "drill_switch"])
        activeRecordingSpan = nil
        audioController.cleanup(endReason: "drill_switch")
        activeRecordingStopTrigger = "drill_switch"
        audioRecorder?.cancelRecording(reason: "drill_switch")
        discardPendingSpokenDraft(stopAudio: false, discardReason: "drill_switch")

        guard let drill = currentDrill else { return }
        if drill.record.skill == .listening, let cloze = drill.clozePayload {
            audioController.configureSlice(
                trackKey: "listening-drill:\(drill.id)",
                url: drill.listeningAudioURL,
                stimulus: cloze.stimulus,
                drillId: drill.id,
                autoPlay: autoPlayListening && isTabActive,
                logId: drill.record.logId ?? request.target.recordId,
                partIndex: cloze.stimulus.part ?? 1,
                audioLocalPath: drill.listeningAudioLocalPath,
                trigger: "autoplay"
            )
        }
    }

    func submitCloze(trigger: String = "button") {
        guard phase == .active, stepEvaluation == nil, let entry = currentEntry, let payload = entry.drill.clozePayload else { return }
        let eval = ReviewVerificationEngine.evaluateCloze(payload, answersByBlankIndex: clozeInputs)
        recordAndApplyClozeEvaluation(
            entry: entry,
            eval: eval,
            evalMs: eval.evalMs,
            failReason: eval.failReason,
            trigger: trigger,
            extraAttemptMeta: [
                "blank_count": "\(eval.totalBlanks)",
                "correct_blanks": "\(eval.correctBlanks)",
            ]
        )
    }

    func replayListeningSlice(trigger: String = ObsAudioTrigger.replay.rawValue) {
        guard phase == .active, let drill = currentDrill, drill.record.skill == .listening, let cloze = drill.clozePayload else { return }
        let key = "listening-drill:\(drill.id)"
        if let prevError = audioController.loadErrorMessage, !prevError.isEmpty {
            audioController.recordRetry(previousError: prevError, trigger: trigger)
            observabilityRecorder?.recordErrorAndRecovery(
                category: .audio, source: "drill_audio", code: "audio_retry",
                message: prevError, recovery: .retry, trace: sessionTraceSpan?.context,
                extra: ["skill": "listening", "drill_id": "\(drill.id)"]
            )
        }
        if audioController.activeTrackKey == key && audioController.isReady {
            audioController.replayFromStart(trigger: trigger)
        } else {
            audioController.configureSlice(
                trackKey: key,
                url: drill.listeningAudioURL,
                stimulus: cloze.stimulus,
                drillId: drill.id,
                autoPlay: true,
                logId: drill.record.logId ?? request.target.recordId,
                partIndex: cloze.stimulus.part ?? 1,
                audioLocalPath: drill.listeningAudioLocalPath,
                trigger: trigger
            )
        }
    }

    private func toggleSpeakingTrack(
        trackKey: String,
        url: URL,
        drill: PreparedReviewDrill,
        trackKind: String,
        barSurface: String,
        audioTakeId: Int64?,
        audioLocalPath: String,
        knownDurationSec: Double?,
        trigger: String,
        cancelRecorder: Bool
    ) {
        if cancelRecorder {
            activeRecordingStopTrigger = "audio_playback"
            audioRecorder?.cancelRecording(reason: "audio_playback")
        }
        audioController.toggleShortTrack(
            trackKey: trackKey,
            url: url,
            drillId: drill.id,
            trackKind: trackKind,
            speakingSessionId: drill.record.speakingSessionId ?? request.target.recordId,
            speakingTurnId: drill.record.speakingTurnId,
            partIndex: drill.speakingTurnPart,
            barSurface: barSurface,
            audioTakeId: audioTakeId,
            audioLocalPath: audioLocalPath,
            knownDurationSec: knownDurationSec,
            trigger: trigger
        )
    }

    func toggleSpeakingQuestionAudio(trigger: String = ObsAudioTrigger.playButton.rawValue) {
        guard phase == .active, !isSavingSpokenDraft, let drill = currentDrill, let url = drill.questionAudioURL else { return }
        toggleSpeakingTrack(
            trackKey: "speaking-question:\(drill.id)",
            url: url,
            drill: drill,
            trackKind: "question",
            barSurface: "spoken_drill_question",
            audioTakeId: nil,
            audioLocalPath: drill.questionAudioLocalPath,
            knownDurationSec: nil,
            trigger: trigger,
            cancelRecorder: true
        )
    }

    func toggleSpeakingPreviousUserAudio(trigger: String = ObsAudioTrigger.playButton.rawValue) {
        guard phase == .active, !isSavingSpokenDraft, let drill = currentDrill, let url = drill.previousUserAudioURL else { return }
        toggleSpeakingTrack(
            trackKey: "speaking-previous:\(drill.id)",
            url: url,
            drill: drill,
            trackKind: "drill_previous",
            barSurface: "spoken_drill_previous",
            audioTakeId: drill.previousUserAudioTakeId,
            audioLocalPath: drill.record.userAudioLocalPath,
            knownDurationSec: drill.record.userAudioDurationSec,
            trigger: trigger,
            cancelRecorder: true
        )
    }

    func toggleSpeakingDraftAudio(trigger: String = ObsAudioTrigger.playButton.rawValue) {
        guard phase == .active, !isSavingSpokenDraft, let draft = pendingSpokenDraft, let drill = currentDrill else { return }
        toggleSpeakingTrack(
            trackKey: "speaking-draft:\(draft.id.uuidString)",
            url: draft.tempFileURL,
            drill: drill,
            trackKind: "drill_draft",
            barSurface: "spoken_drill_draft",
            audioTakeId: nil,
            audioLocalPath: draft.tempFileURL.lastPathComponent,
            knownDurationSec: draft.durationSec,
            trigger: trigger,
            cancelRecorder: false
        )
    }

    func beginSpokenRecording(autoStartAfterPermission: Bool, trigger: String = "button") {
        guard phase == .active, !isSavingSpokenDraft, let recorder = audioRecorder else { return }
        spokenTooShortMessage = nil
        persistenceErrorMessage = nil
        activeRecordingTrigger = trigger
        discardPendingSpokenDraft(stopAudio: true, discardReason: "restart_recording")
        audioController.stop(endReason: "recording_start")
        activeRecordingSpan?.end(status: .cancelled, attributes: ["reason": "restarted"])
        activeRecordingSpan = observabilityRecorder?.startSpan(
            name: "spoken_drill_recording", kind: .audio, parent: sessionTraceSpan?.context,
            attributes: ["skill": "speaking", "drill_id": "\(currentEntry?.drill.id ?? 0)", "trigger": trigger],
            persistPerfSample: true, minPersistMs: 0
        )
        recorder.startRecording(autoStartAfterPermission: autoStartAfterPermission)
    }

    func finishSpokenRecording(trigger: String = "button") {
        activeRecordingStopTrigger = trigger
        audioRecorder?.finishRecording()
    }

    func cancelSpokenRecording(trigger: String = "button") {
        activeRecordingStopTrigger = trigger
        audioRecorder?.cancelRecording(reason: "user_cancelled")
    }

    func rerecordSpokenDraft() {
        guard phase == .active, !isSavingSpokenDraft else { return }
        spokenTooShortMessage = nil
        persistenceErrorMessage = nil
        if let draft = pendingSpokenDraft {
            var meta: [String: String] = [
                "run_id": draft.runId,
                "audio_duration_ms": "\(max(0, Int((draft.durationSec * 1000.0).rounded())))",
                "discard_reason": "rerecord",
            ]
            if let bytes = draft.fileBytes { meta["file_bytes"] = "\(max(0, bytes))" }
            if let sr = draft.sampleRate { meta["sample_rate"] = "\(sr)" }
            if let ch = draft.channelCount { meta["channel_count"] = "\(ch)" }
            recordSpokenAudioEvent(
                rawAction: "record_rerecord_discard",
                drill: currentDrill,
                playSessionId: draft.runId,
                audioLocalPath: draft.tempFileURL.lastPathComponent,
                toSec: draft.durationSec,
                trackDurationSec: draft.durationSec,
                trigger: "button",
                endReason: "rerecord",
                meta: meta
            )
        }
        discardPendingSpokenDraft(stopAudio: true, discardReason: nil)
    }

    func savePendingSpokenDraftAndAdvance(isRetry: Bool = false, trigger: String = "button") {
        guard phase == .active,
              !isSavingSpokenDraft,
              let entry = currentEntry,
              let draft = pendingSpokenDraft,
              draft.drillId == entry.drill.id
        else { return }

        let draftTrackKey = "speaking-draft:\(draft.id.uuidString)"
        if audioController.activeTrackKey == draftTrackKey {
            audioController.cleanup(endReason: "draft_save")
        } else {
            audioController.stop(endReason: "draft_save")
        }

        let prevPersistenceError = persistenceErrorMessage
        isSavingSpokenDraft = true
        persistenceErrorMessage = nil
        inFlightSaveURL = draft.tempFileURL
        draftFileTracker.value = nil

        let drill = entry.drill
        let drillId = drill.id
        let speakingSessionId = drill.record.speakingSessionId ?? request.target.recordId
        let turnId = drill.record.speakingTurnId ?? 0
        let tempURL = draft.tempFileURL
        let durationSec = draft.durationSec
        let audioDurationMs = max(0, Int((durationSec * 1000.0).rounded()))
        let attemptNumber = (attemptCountByDrillId[drillId] ?? 0) + 1
        let expectedSessionGen = sessionGeneration
        let priorTask = persistenceTailTask
        let db = databaseManager
        let recorder = observabilityRecorder
        let obsSessionId = recorder?.sessionId ?? ""
        let runId = draft.runId
        let draftBytes = draft.fileBytes
        let sampleRate = draft.sampleRate
        let channelCount = draft.channelCount
        let startNs = RuntimePerfSampler.monotonicUptimeNanoseconds()
        let saveSpan = recorder?.startSpan(
            name: "spoken_drill_save", kind: .drill, parent: sessionTraceSpan?.context,
            attributes: ["skill": "speaking", "drill_id": "\(drillId)", "speaking_turn_id": "\(turnId)"],
            persistPerfSample: true, minPersistMs: 0
        )
        if isRetry {
            recorder?.recordErrorAndRecovery(
                category: .storage, source: "review_drills", code: "submit_spoken_failed",
                message: prevPersistenceError ?? "retry_save", recovery: .retry,
                trace: saveSpan?.context, extra: ["drill_id": "\(drillId)", "speaking_turn_id": "\(turnId)"]
            )
        }
        let notifyProgressChanged = onProgressChanged
        let notifyNotice = onShowNotice

        persistenceTailTask = Task { @MainActor [weak self] in
            await priorTask?.value
            let result: Result<SavedSpokenTakePayload, Error> = await Task.detached(priority: .userInitiated) {
                do {
                    let fileData = Self.readAudioDataForHash(
                        at: tempURL,
                        drillId: drillId,
                        turnId: turnId,
                        speakingSessionId: speakingSessionId,
                        runId: runId,
                        recorder: recorder
                    )
                    let audioSHA256: String = fileData.map { data in
                        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
                    } ?? ""
                    let resolvedBytes: Int64? = draftBytes ?? fileData.map { Int64($0.count) }
                    let relPath = try db.attachmentStore.saveAttachment(
                        fromFileURL: tempURL,
                        kind: .audio,
                        preferredExtension: "m4a"
                    )
                    let updated = try db.submitSpokenReviewDrillRecording(
                        drillID: drillId,
                        audioLocalPath: relPath,
                        audioDurationSec: durationSec,
                        obsSessionId: obsSessionId,
                        runId: runId,
                        audioSHA256: audioSHA256,
                        audioBytes: resolvedBytes,
                        sampleRate: sampleRate,
                        channelCount: channelCount
                    )
                    let audioTakeId = Self.lookupLatestAudioTakeId(
                        db: db,
                        turnId: turnId,
                        drillId: drillId,
                        recorder: recorder
                    )
                    do {
                        try FileManager.default.removeItem(at: tempURL)
                    } catch let nsError as NSError
                        where nsError.domain == NSCocoaErrorDomain && nsError.code == CocoaError.fileNoSuchFile.rawValue
                    {
                        // Already removed; no action needed.
                    } catch {
                        let detail = ObsSanitizer.sanitizeText(error.localizedDescription, maxLength: 256)
                        ObsLog.audioRecorder.warning("Failed removing temporary drill recording \(ObsSanitizer.sanitizeText(tempURL.path, maxLength: 256), privacy: .public): \(detail, privacy: .public)")
                    }
                    return .success(SavedSpokenTakePayload(
                        updated: updated,
                        relPath: relPath,
                        audioTakeId: audioTakeId,
                        audioSHA256: audioSHA256,
                        audioBytes: resolvedBytes
                    ))
                } catch {
                    return .failure(error)
                }
            }.value

            let elapsedMs = Double(RuntimePerfSampler.monotonicUptimeNanoseconds() &- startNs) / 1_000_000.0
            switch result {
            case .success(let saved):
                saveSpan?.end(status: .ok, attributes: ["audio_duration_ms": "\(audioDurationMs)"])
                recorder?.recordOptimisticUpdate(
                    action: "drill_spoken_submit", entityType: "review_drill", entityId: "\(drillId)",
                    outcome: .committed, durationMs: elapsedMs, trace: saveSpan?.context,
                    extra: ["skill": "speaking", "speaking_turn_id": "\(turnId)"]
                )
                var saveEventMeta: [String: String] = [
                    "speaking_session_id": "\(speakingSessionId)",
                    "speaking_turn_id": "\(turnId)",
                    "review_drill_id": "\(drillId)",
                    "attempt_number": "\(attemptNumber)",
                    "audio_duration_ms": "\(audioDurationMs)",
                    "is_retry": isRetry ? "1" : "0",
                ]
                if !runId.isEmpty { saveEventMeta["run_id"] = runId }
                if !saved.audioSHA256.isEmpty { saveEventMeta["audio_sha256"] = saved.audioSHA256 }
                if let b = saved.audioBytes { saveEventMeta["audio_bytes"] = "\(max(0, b))" }
                if let sr = sampleRate { saveEventMeta["sample_rate"] = "\(sr)" }
                if let ch = channelCount { saveEventMeta["channel_count"] = "\(ch)" }
                let saveMetaJSON = ObsCompactJSON.encodeDictionary(ObsSanitizer.sanitizeMetaDictionary(saveEventMeta))
                recorder?.recordAudioEvent(ObsAudioEventDraft(
                    playSessionId: runId,
                    source: "native",
                    skill: "speaking",
                    barSurface: "spoken_drill_recorder",
                    entityType: "speaking_session",
                    entityId: speakingSessionId,
                    speakingTurnId: turnId > 0 ? turnId : nil,
                    reviewDrillId: drillId,
                    trackKind: "drill_submitted",
                    audioTakeId: saved.audioTakeId,
                    audioLocalPath: saved.relPath,
                    rawAction: "record_save",
                    fromSec: 0,
                    toSec: durationSec,
                    deltaSec: durationSec,
                    trackDurationSec: durationSec,
                    wasPlaying: false,
                    trigger: isRetry ? "retry" : trigger,
                    endReason: "saved",
                    metaJSON: saveMetaJSON
                ))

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
                    "speaking_session_id": "\(speakingSessionId)",
                    "speaking_turn_id": "\(turnId)",
                    "audio_local_path": saved.relPath,
                    "attempt_number": "\(attemptNumber)",
                    "outcome": "submitted",
                    "audio_duration_ms": "\(audioDurationMs)",
                    "is_requeue_retry": entry.isRequeueRetry ? "1" : "0",
                ]
                if let takeId = saved.audioTakeId {
                    attemptMeta["audio_take_id"] = "\(takeId)"
                }
                if let fileBytes = saved.audioBytes {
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
                    trace: saveSpan?.context,
                    meta: attemptMeta
                )

                self.advanceAfterSpokenSubmission()

            case .failure(let error):
                let detail = ObsSanitizer.sanitizeText(error.localizedDescription, maxLength: 256)
                saveSpan?.end(status: .error, attributes: ["error": detail])
                recorder?.recordOptimisticUpdate(
                    action: "drill_spoken_submit", entityType: "review_drill", entityId: "\(drillId)",
                    outcome: .rolledBack, durationMs: elapsedMs,
                    errorCategory: .storage, errorMessage: detail, trace: saveSpan?.context,
                    extra: ["skill": "speaking", "speaking_turn_id": "\(turnId)"]
                )
                ObsLog.drills.error(
                    "submitSpokenReviewDrillRecording failed (drill_id=\(drillId), turn_id=\(turnId)): \(detail, privacy: .public)"
                )
                Self.recordDrillUIError(
                    recorder: recorder, code: "submit_spoken_failed", skill: "speaking", detail: detail,
                    extra: ["drill_id": "\(drillId)", "speaking_turn_id": "\(turnId)"]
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
        advanceQueueOrComplete(outcome: .passed)
    }

    private func advanceAfterSpokenSubmission() {
        advanceQueueOrComplete(outcome: .submitted)
    }

    private func advanceQueueOrComplete(outcome: ReviewVerificationSessionTracker.EndOutcome) {
        audioController.cleanup(endReason: "advance")
        activeRecordingStopTrigger = "advance"
        audioRecorder?.cancelRecording(reason: "advance")

        let next = currentIndex + 1
        if next < queue.count {
            currentIndex = next
            prepareCurrentDrillPresentation(autoPlayListening: true)
        } else {
            finalDurationMs = sessionTracker.end(outcome: outcome, exitReason: "completed") ?? 0
            sessionTraceSpan?.end(
                status: .ok,
                attributes: [
                    "outcome": outcome.rawValue, "attempts": "\(totalAttempts)",
                    "settled_count": "\(settledDrillIds.count)",
                ]
            )
            sessionTraceSpan = nil
            phase = .summary
            if hasMutatedProgress {
                hasMutatedProgress = false
                onProgressChanged()
            }
        }
    }

    private func discardPendingSpokenDraft(stopAudio: Bool, discardReason: String? = nil) {
        guard let draft = pendingSpokenDraft else { return }
        if let discardReason, !discardReason.isEmpty {
            var meta: [String: String] = [
                "run_id": draft.runId,
                "audio_duration_ms": "\(max(0, Int((draft.durationSec * 1000.0).rounded())))",
                "discard_reason": discardReason,
            ]
            if let bytes = draft.fileBytes { meta["file_bytes"] = "\(max(0, bytes))" }
            recordSpokenAudioEvent(
                rawAction: "record_cancel",
                drill: currentDrill,
                playSessionId: draft.runId,
                audioLocalPath: draft.tempFileURL.lastPathComponent,
                toSec: draft.durationSec,
                trackDurationSec: draft.durationSec,
                trigger: "abandon",
                endReason: discardReason,
                meta: meta
            )
        }
        if stopAudio {
            let trackKey = "speaking-draft:\(draft.id.uuidString)"
            if audioController.activeTrackKey == trackKey {
                audioController.cleanup(endReason: "draft_discard")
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
            activeRecordingSpan?.end(status: .cancelled, attributes: ["reason": "inactive"])
            activeRecordingSpan = nil
            audioRecorder?.discardTempFile(url)
            return
        }
        activeRecordingSpan?.end(
            status: .ok,
            attributes: [
                "duration_ms": "\(Int(max(0, durationSec * 1000.0).rounded()))",
                "run_id": metrics.runId,
            ]
        )
        activeRecordingSpan = nil
        discardPendingSpokenDraft(stopAudio: true, discardReason: nil)
        spokenTooShortMessage = nil
        persistenceErrorMessage = nil
        let draft = SpokenRecordingDraft(
            drillId: entry.drill.id,
            tempFileURL: url,
            durationSec: durationSec,
            fileBytes: metrics.fileBytes,
            runId: metrics.runId,
            sampleRate: metrics.sampleRate.map { Int($0.rounded()) },
            channelCount: metrics.channelCount
        )
        pendingSpokenDraft = draft
        draftFileTracker.value = url
    }

    private func handleSpokenRecordingTooShort(
        durationSec: Double,
        metrics: LocalAudioRecordingMetrics
    ) {
        guard phase == .active, let entry = currentEntry, entry.drill.spokenPayload != nil else { return }
        let minSec = audioRecorder?.minValidDurationSec ?? LocalAudioRecorder.defaultMinValidDurationSec
        let isEmptySignal = durationSec >= minSec && (metrics.fileBytes ?? 0) <= 0
        let recordingTrace = activeRecordingSpan?.context ?? sessionTraceSpan?.context
        activeRecordingSpan?.end(status: .cancelled, attributes: ["reason": isEmptySignal ? "empty_signal" : "too_short"])
        activeRecordingSpan = nil
        if isEmptySignal {
            spokenTooShortMessage = "未检测到有效录音信号，请检查麦克风输入设备后重试。"
            observabilityRecorder?.recordEdgeState(
                kind: .mediaMissing, screen: "review.verification.spoken", detail: "empty_mic_signal",
                trace: recordingTrace, extra: ["drill_id": "\(entry.drill.id)"]
            )
        } else {
            spokenTooShortMessage = "录音时间过短，请完整复述语义要点后再结束录音。"
            observabilityRecorder?.recordEdgeState(
                kind: .recordingTooShort, screen: "review.verification.spoken", detail: "duration_below_min",
                trace: recordingTrace,
                extra: [
                    "drill_id": "\(entry.drill.id)",
                    "duration_ms": "\(Int(max(0, durationSec * 1000.0).rounded()))",
                ]
            )
        }
    }

    private func recordAndApplyClozeEvaluation(
        entry: ReviewDrillQueueEntry,
        eval: ClozeDrillEvaluation,
        evalMs: Double,
        failReason: String?,
        trigger: String,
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

        let byIndex = Dictionary(uniqueKeysWithValues: eval.blankResults.map { ($0.index, $0) })
        let blankItems: [ClozeBlankInputTelemetryItem] = drill.orderedClozeBlanks.map { blank in
            let result = byIndex[blank.index]
            return ClozeBlankInputTelemetryItem(
                index: blank.index,
                expected: result?.expectedAnswer ?? blank.answer,
                submitted: result?.userInput ?? (clozeInputs[blank.index] ?? ""),
                matched: result?.isCorrect ?? false
            )
        }
        let blanksJSON = ObsCompactJSON.encode(blankItems) ?? "[]"
        var inputMeta: [String: String] = [
            "skill": drill.record.skill.rawValue,
            "attempt_index": "\(attemptNumber)",
            "blank_count": "\(eval.totalBlanks)",
            "correct_blanks": "\(eval.correctBlanks)",
        ]
        if let failReason, !failReason.isEmpty {
            inputMeta["fail_reason"] = failReason
        }
        observabilityRecorder?.recordInputEvent(
            surface: "review.cloze_drill",
            fieldName: "cloze_blanks",
            action: "submit",
            contentText: blanksJSON,
            source: "native",
            entityType: "review_drill",
            entityId: "\(drillId)",
            trigger: trigger,
            outcome: passed ? "passed" : "failed",
            trace: sessionTraceSpan?.context,
            meta: inputMeta
        )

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

    private func recordAbandonedClozeDraftIfNeeded(exitReason: String) {
        guard phase == .active,
              stepEvaluation == nil,
              let entry = currentEntry,
              entry.drill.clozePayload != nil,
              clozeInputStore.hasAnyInput(for: entry.drill.orderedClozeBlanks)
        else { return }
        let drill = entry.drill
        let blankItems: [ClozeBlankInputTelemetryItem] = drill.orderedClozeBlanks.map { blank in
            ClozeBlankInputTelemetryItem(
                index: blank.index,
                expected: blank.answer,
                submitted: clozeInputs[blank.index] ?? "",
                matched: false
            )
        }
        let blanksJSON = ObsCompactJSON.encode(blankItems) ?? "[]"
        let nextAttemptIndex = (attemptCountByDrillId[drill.id] ?? 0) + 1
        observabilityRecorder?.recordInputEvent(
            surface: "review.cloze_drill",
            fieldName: "cloze_blanks",
            action: "cancel",
            contentText: blanksJSON,
            source: "native",
            entityType: "review_drill",
            entityId: "\(drill.id)",
            trigger: "abandon",
            outcome: "abandoned",
            trace: sessionTraceSpan?.context,
            meta: [
                "skill": drill.record.skill.rawValue,
                "attempt_index": "\(nextAttemptIndex)",
                "blank_count": "\(drill.orderedClozeBlanks.count)",
                "exit_reason": exitReason,
            ]
        )
        clozeInputStore.reset()
    }

    private func enqueueAttemptPersistence(entry: ReviewDrillQueueEntry, passed: Bool) {
        let db = databaseManager
        let drillId = entry.drill.id
        let skillRaw = entry.drill.record.skill.rawValue
        let expectedSessionGen = sessionGeneration
        let priorTask = persistenceTailTask
        let recorder = observabilityRecorder
        let startNs = RuntimePerfSampler.monotonicUptimeNanoseconds()
        let submitSpan = recorder?.startSpan(
            name: "cloze_drill_submit", kind: .drill, parent: sessionTraceSpan?.context,
            attributes: ["skill": skillRaw, "drill_id": "\(drillId)", "passed": passed ? "1" : "0"],
            persistPerfSample: true, minPersistMs: 25.0
        )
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

            let elapsedMs = Double(RuntimePerfSampler.monotonicUptimeNanoseconds() &- startNs) / 1_000_000.0
            switch result {
            case .success:
                submitSpan?.end(status: .ok)
                recorder?.recordOptimisticUpdate(
                    action: "drill_cloze_submit", entityType: "review_drill", entityId: "\(drillId)",
                    outcome: .committed, durationMs: elapsedMs, trace: submitSpan?.context,
                    extra: ["skill": skillRaw, "passed": passed ? "1" : "0"]
                )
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
                submitSpan?.end(status: .rolledBack, attributes: ["error": detail])
                recorder?.recordOptimisticUpdate(
                    action: "drill_cloze_submit", entityType: "review_drill", entityId: "\(drillId)",
                    outcome: .rolledBack, durationMs: elapsedMs,
                    errorCategory: .database, errorMessage: detail, trace: submitSpan?.context,
                    extra: ["skill": skillRaw, "passed": passed ? "1" : "0"]
                )
                ObsLog.drills.error(
                    "recordReviewDrillAttempt failed (skill=\(skillRaw, privacy: .public), drill_id=\(drillId), passed=\(passed ? 1 : 0)): \(detail, privacy: .public)"
                )
                Self.recordDrillUIError(
                    recorder: recorder, code: "record_attempt_failed", skill: skillRaw, detail: detail,
                    extra: ["drill_id": "\(drillId)", "passed": passed ? "1" : "0"]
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

    private nonisolated static func recordDrillUIError(
        recorder: ObservabilityRecorder?, code: String, skill: String, detail: String, extra: [String: String]
    ) {
        var meta = extra
        meta["source"] = "review_drills"
        meta["code"] = code
        meta["skill"] = skill
        meta["message"] = detail
        recorder?.recordUIEvent(type: .uiError, entityType: "review_drills", entityId: code, meta: meta)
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

    private func recordRecordingPerfIfFinite(metricName: String, ms: Double?, meta: [String: String]) {
        guard let ms, ms.isFinite else { return }
        observabilityRecorder?.recordPerfSample(
            kind: .fluidity, metricName: metricName,
            value: (max(0, ms) * 1000.0).rounded() / 1000.0, unit: "ms", meta: meta
        )
    }

    private func recordSpokenAudioEvent(
        rawAction: String,
        drill: PreparedReviewDrill?,
        playSessionId: String = "",
        audioTakeId: Int64? = nil,
        audioLocalPath: String = "",
        toSec: Double? = nil,
        trackDurationSec: Double? = nil,
        wasPlaying: Bool? = nil,
        trigger: String = "",
        endReason: String = "",
        meta: [String: String]? = nil
    ) {
        let resolvedSessionId = drill?.record.speakingSessionId ?? request.target.recordId
        let resolvedTurnId = drill?.record.speakingTurnId
        let resolvedDrillId = drill?.id
        let sanitizedMeta = ObsSanitizer.sanitizeMetaDictionary(meta)
        let metaJSON = ObsCompactJSON.encodeDictionary(sanitizedMeta)
        observabilityRecorder?.recordAudioEvent(ObsAudioEventDraft(
            playSessionId: playSessionId,
            source: "native",
            skill: "speaking",
            barSurface: "spoken_drill_recorder",
            entityType: "speaking_session",
            entityId: resolvedSessionId,
            speakingTurnId: resolvedTurnId,
            reviewDrillId: resolvedDrillId,
            trackKind: "drill_recording",
            audioTakeId: audioTakeId,
            audioLocalPath: audioLocalPath,
            rawAction: rawAction,
            fromSec: 0,
            toSec: toSec,
            deltaSec: toSec,
            trackDurationSec: trackDurationSec,
            wasPlaying: wasPlaying,
            trigger: trigger,
            endReason: endReason,
            metaJSON: metaJSON
        ))
    }

    private func handleAudioRecordingTelemetry(_ event: LocalAudioRecordingTelemetryEvent) {
        let drill = currentEntry?.drill
        let drillId = drill?.id ?? 0
        let turnId = drill?.record.speakingTurnId ?? 0
        let speakingSessionId = drill?.record.speakingSessionId ?? request.target.recordId
        let baseMeta: [String: String] = [
            "skill": "speaking",
            "drill_kind": ReviewDrillKind.spokenRetell.rawValue,
            "speaking_session_id": "\(speakingSessionId)",
            "drill_id": "\(drillId)",
            "speaking_turn_id": "\(turnId)",
            "run_id": event.runId,
        ]
        let enrichedMeta = event.toObservabilityMeta(extra: baseMeta)
        let durationSec = event.audioDurationMs.map { max(0, $0 / 1000.0) }
        let recordAudioEvent = {
            self.observabilityRecorder?.recordUIEvent(
                type: .audioRecording, entityType: "review_drill", entityId: "\(drillId)",
                durationMs: event.durationMs, meta: enrichedMeta
            )
        }

        switch event.stage {
        case .recordingStart:
            recordRecordingPerfIfFinite(metricName: ObsPerfMetricName.recordingStartMs, ms: event.startMs, meta: baseMeta)
            recordSpokenAudioEvent(
                rawAction: "record_start",
                drill: drill,
                playSessionId: event.runId,
                toSec: 0,
                trigger: activeRecordingTrigger,
                endReason: "",
                meta: enrichedMeta
            )
        case .recorded:
            recordRecordingPerfIfFinite(metricName: ObsPerfMetricName.recordingStopMs, ms: event.stopMs, meta: baseMeta)
            recordAudioEvent()
            recordSpokenAudioEvent(
                rawAction: "record_stop",
                drill: drill,
                playSessionId: event.runId,
                toSec: durationSec,
                trackDurationSec: durationSec,
                trigger: activeRecordingStopTrigger,
                endReason: "recorded",
                meta: enrichedMeta
            )
        case .tooShort:
            recordRecordingPerfIfFinite(metricName: ObsPerfMetricName.recordingStopMs, ms: event.stopMs, meta: baseMeta)
            recordAudioEvent()
            recordSpokenAudioEvent(
                rawAction: "record_too_short",
                drill: drill,
                playSessionId: event.runId,
                toSec: durationSec,
                trackDurationSec: durationSec,
                trigger: activeRecordingStopTrigger,
                endReason: event.reason ?? "too_short",
                meta: enrichedMeta
            )
        case .cancelled:
            let recordingTrace = activeRecordingSpan?.context ?? sessionTraceSpan?.context
            activeRecordingSpan?.end(status: .cancelled, attributes: ["reason": event.reason ?? "cancelled"])
            activeRecordingSpan = nil
            recordAudioEvent()
            recordSpokenAudioEvent(
                rawAction: "record_cancel",
                drill: drill,
                playSessionId: event.runId,
                toSec: durationSec,
                trackDurationSec: durationSec,
                trigger: activeRecordingStopTrigger,
                endReason: event.reason ?? "user_cancelled",
                meta: enrichedMeta
            )
            if phase == .active && currentEntry?.drill.spokenPayload != nil && pendingSpokenDraft == nil {
                if event.reason == "audio_configuration_changed" {
                    spokenTooShortMessage = "音频输入设备发生变化，本次录音已中断，请重新录制。"
                    observabilityRecorder?.recordEdgeState(
                        kind: .mediaFallback, screen: "review.verification.spoken",
                        detail: "recording_interrupted_audio_configuration_changed",
                        trace: recordingTrace, extra: ["drill_id": "\(drillId)"]
                    )
                } else if event.reason == "lifecycle_background" {
                    spokenTooShortMessage = "应用切换至后台，本次录音已中断，请重新录制。"
                    observabilityRecorder?.recordEdgeState(
                        kind: .mediaFallback, screen: "review.verification.spoken",
                        detail: "recording_interrupted_lifecycle_background",
                        trace: recordingTrace, extra: ["drill_id": "\(drillId)"]
                    )
                }
            }
        case .micDenied, .error:
            let recordingTrace = activeRecordingSpan?.context ?? sessionTraceSpan?.context
            recordRecordingPerfIfFinite(metricName: ObsPerfMetricName.recordingStopMs, ms: event.stopMs, meta: baseMeta)
            recordAudioEvent()
            let errCode = event.errorCode.map(String.init) ?? event.stage.rawValue
            let errDetail = event.errorMessage ?? event.reason ?? event.stage.rawValue
            recordSpokenAudioEvent(
                rawAction: event.stage == .micDenied ? "record_auth" : "record_error",
                drill: drill,
                playSessionId: event.runId,
                toSec: durationSec,
                trigger: activeRecordingTrigger,
                endReason: event.stage == .micDenied ? (event.reason ?? "mic_denied") : errCode,
                meta: enrichedMeta
            )
            activeRecordingSpan?.end(status: .error, attributes: ["stage": event.stage.rawValue, "code": errCode])
            activeRecordingSpan = nil
            if event.stage == .micDenied {
                observabilityRecorder?.recordEdgeState(
                    kind: .permissionDenied, screen: "review.verification.spoken",
                    detail: "microphone_permission_denied", trace: recordingTrace,
                    extra: ["drill_id": "\(drillId)"]
                )
            } else {
                observabilityRecorder?.recordEdgeState(
                    kind: .mediaMissing, screen: "review.verification.spoken",
                    detail: "recording_error_\(errCode)", trace: recordingTrace,
                    extra: ["drill_id": "\(drillId)"]
                )
            }
            ObsLog.audioRecorder.error(
                "Local audio recording telemetry error (stage=\(event.stage.rawValue, privacy: .public), drill_id=\(drillId), turn_id=\(turnId), code=\(errCode, privacy: .public)): \(errDetail, privacy: .public)"
            )
            observabilityRecorder?.recordRecentError(
                source: "local_audio_recorder", code: errCode, message: "drill#\(drillId) \(event.stage.rawValue): \(errDetail)"
            )
        case .authRequest:
            ObsLog.audioRecorder.info(
                "Local audio recorder auth request (drill_id=\(drillId), turn_id=\(turnId), reason=\(event.reason ?? "", privacy: .public))"
            )
            recordSpokenAudioEvent(
                rawAction: "record_auth",
                drill: drill,
                playSessionId: event.runId,
                trigger: activeRecordingTrigger,
                endReason: event.reason ?? "microphone",
                meta: enrichedMeta
            )
        }
    }

    private struct PreparedLoadPayload: Sendable {
        let totalRawCount: Int
        let preparedDrills: [PreparedReviewDrill]
        let invalidDrillErrors: [String]
    }

    public nonisolated static func readAudioDataForHash(
        at url: URL,
        drillId: Int64,
        turnId: Int64,
        speakingSessionId: Int64,
        runId: String,
        recorder: ObservabilityRecorder?
    ) -> Data? {
        do {
            return try Data(contentsOf: url, options: .mappedIfSafe)
        } catch {
            let detail = ObsSanitizer.sanitizeText(error.localizedDescription, maxLength: 256)
            ObsLog.audioRecorder.error(
                "Failed reading spoken drill audio for SHA-256 (drill_id=\(drillId), turn_id=\(turnId)): \(detail, privacy: .public)"
            )
            recorder?.recordAudioEvent(
                action: .loadError,
                playSessionId: runId,
                source: "native",
                skill: "speaking",
                barSurface: "spoken_drill_recorder",
                entityType: "speaking_session",
                entityId: speakingSessionId,
                speakingTurnId: turnId > 0 ? turnId : nil,
                reviewDrillId: drillId,
                trackKind: "drill_submitted",
                audioLocalPath: ObsSanitizer.sanitizeText(url.lastPathComponent, maxLength: 128),
                wasPlaying: false,
                trigger: "hash_read",
                endReason: "audio_hash_read_failed",
                meta: [
                    "error_code": "audio_hash_read_failed",
                    "message": detail,
                ]
            )
            recordDrillUIError(
                recorder: recorder,
                code: "audio_hash_read_failed",
                skill: "speaking",
                detail: detail,
                extra: [
                    "review_drill_id": "\(drillId)",
                    "speaking_turn_id": "\(turnId)",
                    "speaking_session_id": "\(speakingSessionId)",
                ]
            )
            return nil
        }
    }

    public nonisolated static func lookupLatestAudioTakeId(
        db: DatabaseManager,
        turnId: Int64,
        drillId: Int64,
        recorder: ObservabilityRecorder?
    ) -> Int64? {
        do {
            return try db.fetchLatestSpeakingAudioTakeId(
                speakingTurnId: turnId > 0 ? turnId : nil,
                reviewDrillId: drillId,
                sourceKind: "drill_submitted"
            )
        } catch {
            let detail = ObsSanitizer.sanitizeText(error.localizedDescription, maxLength: 256)
            ObsLog.drills.error(
                "Failed fetching latest speaking audio take id (drill_id=\(drillId), turn_id=\(turnId)): \(detail, privacy: .public)"
            )
            recordDrillUIError(
                recorder: recorder,
                code: "audio_take_id_lookup_failed",
                skill: "speaking",
                detail: detail,
                extra: [
                    "review_drill_id": "\(drillId)",
                    "speaking_turn_id": "\(turnId)",
                ]
            )
            return nil
        }
    }

    public nonisolated static func loadActiveDrillSpeakingAudioTakes(
        db: DatabaseManager,
        sessionId: Int64,
        skill: String = "speaking",
        recorder: ObservabilityRecorder?
    ) -> [SpeakingAudioTakeRecord] {
        do {
            return try db.fetchSpeakingAudioTakes(
                speakingSessionID: sessionId, sourceKind: "drill_submitted", activeOnly: true, limit: 200
            )
        } catch {
            let detail = ObsSanitizer.sanitizeText(error.localizedDescription, maxLength: 256)
            ObsLog.drills.error(
                "Failed fetching speaking audio takes for drills (session_id=\(sessionId)): \(detail, privacy: .public)"
            )
            recordDrillUIError(
                recorder: recorder,
                code: "speaking_audio_takes_load_failed",
                skill: skill,
                detail: detail,
                extra: ["speaking_session_id": "\(sessionId)"]
            )
            return []
        }
    }

    private nonisolated static func fetchAndPrepareSession(
        db: DatabaseManager,
        target: ReviewDrillTarget,
        skill: ReviewDrillSkill,
        observabilityRecorder: ObservabilityRecorder? = nil
    ) throws -> PreparedLoadPayload {
        let records = try db.fetchReviewDrills(target: target)
        guard !records.isEmpty else {
            return PreparedLoadPayload(totalRawCount: 0, preparedDrills: [], invalidDrillErrors: [])
        }

        let store = db.attachmentStore
        var audioURLByPart: [Int: URL] = [:]
        var audioPathByPart: [Int: String] = [:]
        var fallbackListeningAudioURL: URL?
        var fallbackListeningAudioPath = ""
        var blocksByPart: [Int: [ContentBlock]] = [:]
        var allBlocksById: [String: ContentBlock] = [:]
        var speakingTurnById: [Int64: SpeakingTurn] = [:]
        var activeTakeIdByDrillId: [Int64: Int64] = [:]

        switch skill {
        case .listening:
            let materials = try db.fetchPracticeMaterials(logId: target.recordId).sortedByKeyIfNeeded(\.part)
            for material in materials {
                if let rel = material.audioLocalPath.dsNonEmpty,
                   let url = store.existingFileURL(forRelativePath: rel) {
                    audioURLByPart[material.part] = url
                    audioPathByPart[material.part] = rel
                    if fallbackListeningAudioURL == nil {
                        fallbackListeningAudioURL = url
                        fallbackListeningAudioPath = rel
                    }
                }
            }

        case .reading:
            let materials = try db.fetchPracticeMaterials(logId: target.recordId).sortedByKeyIfNeeded(\.part)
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
            let takes = loadActiveDrillSpeakingAudioTakes(
                db: db,
                sessionId: target.recordId,
                skill: skill.rawValue,
                recorder: observabilityRecorder
            )
            for take in takes {
                if let did = take.review_drill_id, activeTakeIdByDrillId[did] == nil {
                    activeTakeIdByDrillId[did] = take.id
                }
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
                let audioPath: String
                let passageBlocks: [ReviewVerificationPassageBlock]
                if record.skill == .listening {
                    audioURL = payload.stimulus.part.flatMap { audioURLByPart[$0] } ?? fallbackListeningAudioURL
                    audioPath = payload.stimulus.part.flatMap { audioPathByPart[$0] } ?? fallbackListeningAudioPath
                    passageBlocks = []
                } else if record.skill == .reading {
                    audioURL = nil
                    audioPath = ""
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
                    audioPath = ""
                    passageBlocks = []
                }
                prepared.append(PreparedReviewDrill(
                    record: record, clozePayload: payload, listeningAudioURL: audioURL,
                    readingPassageBlocks: passageBlocks, listeningAudioLocalPath: audioPath
                ))

            case .spokenRetell:
                guard let payload = record.decodedSpokenPayload else {
                    invalidErrors.append("drill#\(record.id) failed to decode SpokenRetellPayload")
                    continue
                }
                let turn = record.speakingTurnId.flatMap { speakingTurnById[$0] }
                let qPath = turn?.questionAudioLocalPath.dsTrimmed ?? ""
                let qURL = qPath.dsNonEmpty.flatMap(store.existingFileURL(forRelativePath:))
                let prevUserURL = record.userAudioLocalPath.dsNonEmpty.flatMap(store.existingFileURL(forRelativePath:))
                prepared.append(PreparedReviewDrill(
                    record: record, spokenPayload: payload,
                    speakingTurnPart: turn?.part ?? 1, examinerQuestion: turn?.examinerQuestion.dsTrimmed ?? "",
                    questionAudioURL: qURL, previousUserAudioURL: prevUserURL,
                    questionAudioLocalPath: qPath, previousUserAudioTakeId: activeTakeIdByDrillId[record.id]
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
