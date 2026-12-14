import AppKit
import IELTSData
import SwiftUI

struct ReviewVerificationSprintView: View {
    private static let smartSpaceHoldThresholdSec: TimeInterval = 0.35

    let isActive: Bool
    let onExit: () -> Void

    @StateObject private var session: ReviewVerificationSessionModel
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @FocusState private var focusedBlankIndex: Int?
    @State private var focusTask: Task<Void, Never>?
    @State private var holdIndicatorTask: Task<Void, Never>?
    @State private var isHoldingSpace = false
    @State private var heldSpeakKeyCode: UInt16?
    @State private var speakKeyDownUptime: TimeInterval?
    @State private var speakKeyStartedRecording = false

    init(
        databaseManager: DatabaseManager,
        request: ReviewVerificationRequest,
        isActive: Bool,
        observabilityRecorder: ObservabilityRecorder? = nil,
        onProgressChanged: @escaping () -> Void,
        onShowNotice: ((_ message: String, _ kind: DSStatusPill.Kind) -> Void)? = nil,
        onExit: @escaping () -> Void
    ) {
        self.isActive = isActive
        self.onExit = onExit
        _session = StateObject(
            wrappedValue: ReviewVerificationSessionModel(
                databaseManager: databaseManager,
                request: request,
                isActive: isActive,
                observabilityRecorder: observabilityRecorder,
                onProgressChanged: onProgressChanged,
                onShowNotice: onShowNotice
            )
        )
    }

    private var verificationEntityContext: [String: String] {
        var ctx: [String: String] = [
            "skill": session.request.skill.rawValue,
            "target_type": session.request.target.targetType,
            "target_id": "\(session.request.target.recordId)",
        ]
        switch session.request.target {
        case .practiceLog(let id):
            ctx["log_id"] = "\(id)"
        case .speakingSession(let id):
            ctx["speaking_session_id"] = "\(id)"
        case .writingSubmission(let id):
            ctx["writing_submission_id"] = "\(id)"
        }
        if let drill = session.currentDrill {
            ctx["drill_id"] = "\(drill.id)"
            if let tid = drill.record.speakingTurnId {
                ctx["turn_id"] = "\(tid)"
                ctx["speaking_turn_id"] = "\(tid)"
            }
        }
        return ctx
    }

    var body: some View {
        VStack(spacing: 0) {
            verificationToolbar

            if let persistenceError = session.persistenceErrorMessage, !persistenceError.isEmpty {
                DSInlineBanner(persistenceError, icon: .warning, style: .bar) {
                    if session.pendingSpokenDraft != nil && !session.isSavingSpokenDraft {
                        DSTextButton("重试保存") { session.savePendingSpokenDraftAndAdvance(isRetry: true, trigger: "button") }
                            .obsControlId("verification.error_banner.retry_save")
                    }
                    DSTextButton("关闭", muted: true) { session.dismissPersistenceError() }
                        .obsControlId("verification.error_banner.dismiss")
                }
            }

            ZStack {
                phaseContent
            }
            .animation(reduceMotion ? nil : .easeOut(duration: 0.16), value: session.phase)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .background(DS.Color.canvas)
        }
        .obsScreen("review.verification")
        .obsEntityContext(verificationEntityContext)
        .background(DS.Color.canvas)
        .background(
            VerificationKeyEventMonitor(
                isActive: isActive,
                onKeyDown: { event in
                    MainActor.assumeIsolated { handleKeyDown(event) }
                },
                onKeyUp: { event in
                    MainActor.assumeIsolated { handleKeyUp(event) }
                }
            )
            .frame(width: 0, height: 0)
        )
        .onAppear {
            session.attachAndStart()
        }
        .onDisappear {
            focusTask?.cancel()
            focusTask = nil
            clearHoldToSpeakState()
            session.teardown(exitReason: "view_disappear")
        }
        .onChange(of: isActive) { _, active in
            session.setTabActive(active)
            if !active {
                clearHoldToSpeakState()
                clearBlankFocus()
            } else {
                syncClozeFocusIfNeeded()
            }
        }
        .onChange(of: session.phase) { _, _ in
            clearHoldToSpeakState()
            syncClozeFocusIfNeeded()
        }
        .onChange(of: session.currentEntry?.id) { _, _ in
            clearHoldToSpeakState()
            syncClozeFocusIfNeeded()
        }
        .onChange(of: session.pendingSpokenDraft?.id) { _, _ in
            clearHoldToSpeakState()
        }
        .onChange(of: session.stepEvaluation) { _, nextEval in
            if nextEval != nil {
                clearHoldToSpeakState()
                clearBlankFocus()
            } else {
                syncClozeFocusIfNeeded()
            }
        }
    }

    private var verificationToolbar: some View {
        let showProgress = (session.phase == .active || session.phase == .summary) && session.initialUniqueCount > 0
        return SprintStageToolbar(
            backTitle: "复盘",
            backTooltip: "返回复盘",
            currentStep: showProgress ? session.progressDisplayStep : nil,
            totalSteps: session.initialUniqueCount,
            progress: showProgress ? session.progressFraction : nil,
            onBack: exitVerification
        )
    }

    @ViewBuilder
    private var phaseContent: some View {
        switch session.phase {
        case .loading:
            DSLoadingState().transition(.opacity)

        case .loadError(let message):
            SprintStateStage(
                icon: .warning,
                iconColor: DS.Color.ink,
                title: "加载失败",
                subtitle: message,
                secondary: SprintStateAction("返回复盘", action: exitVerification),
                primary: SprintStateAction("重试") { session.retryLoad() }
            )

        case .emptyNoDrills:
            SprintStateStage(
                icon: .infoCircle3,
                iconColor: DS.Color.inkSecondary,
                title: "暂无验收题",
                subtitle: session.request.recordTitle,
                primary: SprintStateAction("返回复盘", action: exitVerification)
            )

        case .alreadyAllPassed(let totalCount):
            SprintStateStage(
                icon: .tickCircle,
                iconColor: DS.Color.accent,
                title: "已全部通过",
                subtitle: session.request.recordTitle,
                metrics: [
                    DSMetricColumn(label: "已通过", value: "\(totalCount) / \(totalCount)", valueTone: DS.Color.accent, alignment: .center),
                ],
                secondary: SprintStateAction("重测") { session.startRetest() },
                primary: SprintStateAction("返回复盘", action: exitVerification)
            )
            .obsEntityContext(verificationEntityContext.merging(["stage": "already_all_passed"]) { _, new in new })

        case .awaitingAgyReview(let totalCount, let passedCount, let submittedCount):
            SprintStateStage(
                icon: .clock2,
                iconColor: DS.Color.inkSecondary,
                title: "等待 AGY 验收",
                subtitle: "打开 Antigravity 输入「验收我刚录的口语」，由 AGY 听原音评判",
                metrics: [
                    DSMetricColumn(
                        label: "已通过",
                        value: "\(passedCount) / \(totalCount)",
                        valueTone: passedCount > 0 ? DS.Color.accent : DS.Color.ink,
                        alignment: .center
                    ),
                    DSMetricColumn(
                        label: "待评判",
                        value: "\(submittedCount) 题",
                        valueTone: DS.Color.ink,
                        alignment: .center
                    ),
                ],
                secondary: SprintStateAction("重录待评题") { session.startRerecordUnpassed() },
                primary: SprintStateAction("返回复盘", action: exitVerification)
            )
            .obsEntityContext(verificationEntityContext.merging(["stage": "awaiting_agy_review"]) { _, new in new })

        case .active:
            activeStageCanvas.transition(.opacity)

        case .summary:
            summaryStage.transition(.opacity)
        }
    }

    private var activeStageCanvas: some View {
        SprintCenteredStageCanvas(maxWidth: DS.Layout.proseMaxWidth) {
            if let entry = session.currentEntry {
                Group {
                    if let clozePayload = entry.drill.clozePayload {
                        ClozeDrillStageView(
                            drill: entry.drill,
                            payload: clozePayload,
                            clozeInputStore: session.clozeInputStore,
                            evaluation: clozeEvaluation,
                            isRequeueRetry: entry.isRequeueRetry,
                            isLastQueueItem: session.isLastQueueItem,
                            audioController: session.audioController,
                            focusedBlankIndex: $focusedBlankIndex,
                            onSubmit: { submitCloze(trigger: "button") },
                            onAdvance: { session.advanceToNext() },
                            onReplayAudio: { session.replayListeningSlice(trigger: "retry_button") }
                        )
                    } else if let spokenPayload = entry.drill.spokenPayload,
                              let recorder = session.audioRecorder {
                        SpokenDrillStageView(
                            drill: entry.drill,
                            payload: spokenPayload,
                            pendingDraft: session.pendingSpokenDraft,
                            isSavingDraft: session.isSavingSpokenDraft,
                            isRequeueRetry: entry.isRequeueRetry,
                            isLastQueueItem: session.isLastQueueItem,
                            isHoldingSpace: isHoldingSpace,
                            tooShortMessage: session.spokenTooShortMessage,
                            recorder: recorder,
                            audioController: session.audioController,
                            onToggleQuestionAudio: { session.toggleSpeakingQuestionAudio(trigger: "play_button") },
                            onTogglePreviousUserAudio: { session.toggleSpeakingPreviousUserAudio(trigger: "play_button") },
                            onToggleDraftAudio: { session.toggleSpeakingDraftAudio(trigger: "play_button") },
                            onToggleRecordingClick: handleSpokenRecordButtonClick,
                            onCancelRecording: {
                                clearHoldToSpeakState()
                                session.cancelSpokenRecording(trigger: "button")
                            },
                            onRerecordDraft: {
                                clearHoldToSpeakState()
                                session.rerecordSpokenDraft()
                            },
                            onSaveDraft: {
                                clearHoldToSpeakState()
                                session.savePendingSpokenDraftAndAdvance(trigger: "button")
                            }
                        )
                    }
                }
                .id(entry.id)
            }
        }
    }

    @ViewBuilder
    private var summaryStage: some View {
        if session.request.skill == .speaking {
            SprintStateStage(
                icon: .clock2,
                iconColor: DS.Color.accent,
                title: "录音已保存，待 AGY 验收",
                subtitle: "打开 Antigravity 输入「验收我刚录的口语」，由 AGY 听原音评判",
                metrics: [
                    DSMetricColumn(
                        label: "本轮录制",
                        value: "\(session.initialUniqueCount) 题",
                        valueTone: DS.Color.accent,
                        alignment: .center
                    ),
                    DSMetricColumn(
                        label: "有效耗时",
                        value: ReviewVerificationSessionModel.formatDurationLabel(milliseconds: session.finalDurationMs),
                        valueTone: DS.Color.ink,
                        alignment: .center
                    ),
                ],
                secondary: SprintStateAction("重新录制") {
                    if session.request.isRetest {
                        session.startRetest()
                    } else {
                        session.startRerecordUnpassed()
                    }
                },
                primary: SprintStateAction("返回复盘", action: exitVerification)
            )
            .obsEntityContext(verificationEntityContext.merging(["stage": "summary_speaking"]) { _, new in new })
        } else {
            SprintStateStage(
                icon: .tickCircle,
                iconColor: DS.Color.accent,
                title: "本轮全部通过",
                subtitle: session.request.recordTitle,
                metrics: [
                    DSMetricColumn(
                        label: "通关题数",
                        value: "\(session.initialUniqueCount) / \(session.initialUniqueCount)",
                        valueTone: DS.Color.accent,
                        alignment: .center
                    ),
                    DSMetricColumn(
                        label: "本轮尝试",
                        value: "\(session.totalAttempts)",
                        valueTone: DS.Color.ink,
                        alignment: .center
                    ),
                    DSMetricColumn(
                        label: "有效耗时",
                        value: ReviewVerificationSessionModel.formatDurationLabel(milliseconds: session.finalDurationMs),
                        valueTone: DS.Color.ink,
                        alignment: .center
                    ),
                ],
                secondary: SprintStateAction("重测") { session.startRetest() },
                primary: SprintStateAction("返回复盘", action: exitVerification)
            )
            .obsEntityContext(verificationEntityContext.merging(["stage": "summary_cloze"]) { _, new in new })
        }
    }

    private var clozeEvaluation: ClozeDrillEvaluation? {
        if case .cloze(let eval) = session.stepEvaluation { return eval }
        return nil
    }

    private func submitCloze(trigger: String = "button") {
        guard session.canSubmitCloze else { return }
        clearBlankFocus()
        session.submitCloze(trigger: trigger)
    }

    private func clearHoldToSpeakState() {
        holdIndicatorTask?.cancel()
        holdIndicatorTask = nil
        isHoldingSpace = false
        heldSpeakKeyCode = nil
        speakKeyDownUptime = nil
        speakKeyStartedRecording = false
    }

    private func handleSpokenRecordButtonClick() {
        guard let recorder = session.audioRecorder, !session.isSavingSpokenDraft else { return }
        clearHoldToSpeakState()
        if recorder.isRecording {
            session.finishSpokenRecording(trigger: "button")
        } else if recorder.state.canStartRecording {
            session.beginSpokenRecording(autoStartAfterPermission: true, trigger: "button")
        }
    }

    private func exitVerification() {
        clearBlankFocus()
        clearHoldToSpeakState()
        session.teardown(exitReason: "user_exit")
        onExit()
    }

    private func clearBlankFocus() {
        focusTask?.cancel()
        focusTask = nil
        focusedBlankIndex = nil
        if let window = NSApp.keyWindow, window.firstResponder is NSView {
            window.makeFirstResponder(nil)
        }
    }

    private func syncClozeFocusIfNeeded() {
        focusTask?.cancel()
        focusTask = nil
        guard isActive, session.phase == .active, session.stepEvaluation == nil,
              let firstBlankIndex = session.currentDrill?.orderedClozeBlanks.first?.index else {
            return
        }
        focusTask = Task { @MainActor in
            await Task.yield()
            guard !Task.isCancelled, isActive, session.phase == .active, session.stepEvaluation == nil else { return }
            focusedBlankIndex = firstBlankIndex
        }
    }

    private func cycleClozeBlankFocus(backward: Bool) {
        guard let drill = session.currentDrill, !drill.orderedClozeBlanks.isEmpty else { return }
        let ordered = drill.orderedClozeBlanks.map(\.index)
        guard ordered.count > 1 else {
            focusedBlankIndex = ordered.first
            return
        }
        if let current = focusedBlankIndex, let pos = ordered.firstIndex(of: current) {
            let nextPos = backward ? (pos - 1 + ordered.count) % ordered.count : (pos + 1) % ordered.count
            focusedBlankIndex = ordered[nextPos]
        } else {
            focusedBlankIndex = backward ? ordered.last : ordered.first
        }
    }

    private func handleClozeConfirmShortcut(for payload: ClozeDrillPayload, event: NSEvent) {
        switch ClozeKeyboardRouting.resolveConfirm(
            blankIndices: payload.blanks.map(\.index),
            inputs: session.clozeInputs,
            focusedBlankIndex: focusedBlankIndex
        ) {
        case .focusBlank(let targetIndex):
            focusedBlankIndex = targetIndex
            WindowKeyDownMonitor.recordHandledShortcut(
                actionId: "verification.cloze_focus_next_blank",
                surface: "review.verification",
                event: event,
                meta: verificationEntityContext
            )
        case .submit:
            if session.canSubmitCloze {
                WindowKeyDownMonitor.recordHandledShortcut(
                    actionId: "verification.cloze_submit",
                    surface: "review.verification",
                    event: event,
                    meta: verificationEntityContext
                )
                submitCloze(trigger: "hotkey")
            }
        case nil:
            break
        }
    }

    private func handleKeyDown(_ event: NSEvent) -> Bool {
        guard DesktopMenuManager.shared.activePanelWindows.isEmpty else { return false }
        if WindowKeyDownMonitor.hasMarkedText(in: event.window) { return false }

        let prefs = WorkbenchPreferencesStore.shared
        let isTextFocused = WindowKeyDownMonitor.isTextInputFocused(in: event.window)

        if prefs.matchesCancel(event, isTextInputFocused: isTextFocused) {
            if session.audioRecorder?.isRecording == true {
                WindowKeyDownMonitor.recordHandledShortcut(
                    actionId: "verification.cancel_recording",
                    surface: "review.verification",
                    event: event,
                    meta: verificationEntityContext
                )
                clearHoldToSpeakState()
                session.cancelSpokenRecording(trigger: "hotkey")
                return true
            }
            WindowKeyDownMonitor.recordHandledShortcut(
                actionId: "verification.exit",
                surface: "review.verification",
                event: event,
                meta: verificationEntityContext
            )
            exitVerification()
            return true
        }

        switch session.phase {
        case .summary, .awaitingAgyReview:
            if prefs.matchesConfirmOrAdvance(event, isTextInputFocused: isTextFocused) {
                if !event.isARepeat {
                    WindowKeyDownMonitor.recordHandledShortcut(
                        actionId: "verification.summary_exit",
                        surface: "review.verification",
                        event: event,
                        meta: verificationEntityContext
                    )
                    exitVerification()
                }
                return true
            }
            return false
        default:
            break
        }

        guard session.phase == .active, let entry = session.currentEntry else { return false }

        if let cloze = entry.drill.clozePayload {
            if cloze.stimulus.kind == .audioClip
                && prefs.matchesReplayAudio(event, isTextInputFocused: isTextFocused)
            {
                WindowKeyDownMonitor.recordHandledShortcut(
                    actionId: "verification.cloze_replay_audio",
                    surface: "review.verification",
                    event: event,
                    meta: verificationEntityContext
                )
                session.replayListeningSlice(trigger: "hotkey")
                return true
            }

            if session.stepEvaluation == nil {
                let blankSwitch = prefs.matchesBlankSwitch(event, isTextInputFocused: isTextFocused)
                if blankSwitch.matched && cloze.blanks.count > 1 {
                    WindowKeyDownMonitor.recordHandledShortcut(
                        actionId: blankSwitch.backward ? "verification.cloze_prev_blank" : "verification.cloze_next_blank",
                        surface: "review.verification",
                        event: event,
                        meta: verificationEntityContext
                    )
                    cycleClozeBlankFocus(backward: blankSwitch.backward)
                    return true
                }
                if prefs.matchesConfirmOrAdvance(event, isTextInputFocused: isTextFocused) {
                    if !event.isARepeat {
                        handleClozeConfirmShortcut(for: cloze, event: event)
                    }
                    return true
                }
                return false
            }

            if prefs.matchesConfirmOrAdvance(event, isTextInputFocused: false)
                || prefs.matchesSecondarySpaceAdvance(event, in: .verificationCloze)
            {
                if !event.isARepeat {
                    WindowKeyDownMonitor.recordHandledShortcut(
                        actionId: "verification.cloze_advance",
                        surface: "review.verification",
                        event: event,
                        meta: verificationEntityContext
                    )
                    session.advanceToNext()
                }
                return true
            }
            return false
        }

        if entry.drill.spokenPayload != nil {
            guard !isTextFocused, !session.isSavingSpokenDraft else { return false }
            if entry.drill.questionAudioURL != nil
                && prefs.matchesReplayAudio(event, isTextInputFocused: false)
            {
                if !event.isARepeat {
                    WindowKeyDownMonitor.recordHandledShortcut(
                        actionId: "verification.spoken_replay_question",
                        surface: "review.verification",
                        event: event,
                        meta: verificationEntityContext
                    )
                    session.toggleSpeakingQuestionAudio(trigger: "hotkey")
                }
                return true
            }

            if session.pendingSpokenDraft != nil {
                if prefs.matchesConfirmOrAdvance(event, isTextInputFocused: false) {
                    if !event.isARepeat {
                        WindowKeyDownMonitor.recordHandledShortcut(
                            actionId: "verification.spoken_save_draft",
                            surface: "review.verification",
                            event: event,
                            meta: verificationEntityContext
                        )
                        session.savePendingSpokenDraftAndAdvance(trigger: "hotkey")
                    }
                    return true
                }
                return false
            }

            if prefs.matches(.holdToSpeak, event: event) {
                if event.isARepeat { return true }
                guard let recorder = session.audioRecorder else { return true }
                if recorder.isRecording {
                    WindowKeyDownMonitor.recordHandledShortcut(
                        actionId: "verification.spoken_stop_recording",
                        surface: "review.verification",
                        event: event,
                        meta: verificationEntityContext
                    )
                    clearHoldToSpeakState()
                    session.finishSpokenRecording(trigger: "space_toggle")
                } else if recorder.state.canStartRecording {
                    WindowKeyDownMonitor.recordHandledShortcut(
                        actionId: "verification.spoken_start_recording",
                        surface: "review.verification",
                        event: event,
                        meta: verificationEntityContext
                    )
                    let code = WorkbenchPreferencesStore.normalizedKeyCode(from: event)
                    clearHoldToSpeakState()
                    heldSpeakKeyCode = code
                    speakKeyDownUptime = ProcessInfo.processInfo.systemUptime
                    speakKeyStartedRecording = true
                    session.beginSpokenRecording(autoStartAfterPermission: false, trigger: "space_hold")
                    let delayNs = UInt64(Self.smartSpaceHoldThresholdSec * 1_000_000_000)
                    holdIndicatorTask = Task { @MainActor in
                        try? await Task.sleep(nanoseconds: delayNs)
                        guard !Task.isCancelled,
                              heldSpeakKeyCode == code,
                              speakKeyStartedRecording,
                              session.audioRecorder?.isRecording == true
                        else { return }
                        isHoldingSpace = true
                    }
                }
                return true
            }
        }
        return false
    }

    private func handleKeyUp(_ event: NSEvent) -> Bool {
        guard let expectedCode = heldSpeakKeyCode,
              WorkbenchPreferencesStore.normalizedKeyCode(from: event) == expectedCode
        else { return false }
        let startedRecording = speakKeyStartedRecording
        let heldDuration = speakKeyDownUptime.map { ProcessInfo.processInfo.systemUptime - $0 } ?? 0
        clearHoldToSpeakState()
        if startedRecording,
           heldDuration >= Self.smartSpaceHoldThresholdSec,
           session.audioRecorder?.isRecording == true
        {
            WindowKeyDownMonitor.recordHandledShortcut(
                actionId: "verification.spoken_release_stop_recording",
                surface: "review.verification",
                event: event,
                meta: verificationEntityContext
            )
            session.finishSpokenRecording(trigger: "space_release")
        }
        return true
    }
}

private struct VerificationKeyEventMonitor: NSViewRepresentable {
    var isActive: Bool
    var onKeyDown: (NSEvent) -> Bool
    var onKeyUp: (NSEvent) -> Bool
    @Environment(\.isIntentRevealActive) private var isSurfaceActive

    @MainActor
    final class Coordinator {
        weak var hostView: NSView?
        var isActive = false
        var onKeyDown: ((NSEvent) -> Bool)?
        var onKeyUp: ((NSEvent) -> Bool)?
        private var monitor: Any?

        func syncMonitorState() {
            guard isActive else {
                uninstall()
                return
            }
            guard monitor == nil else { return }
            monitor = NSEvent.addLocalMonitorForEvents(matching: [.keyDown, .keyUp]) { [weak self] event in
                guard Thread.isMainThread else { return event }
                let handled = MainActor.assumeIsolated {
                    guard let self, self.isActive, let hostView = self.hostView, !hostView.isHiddenOrHasHiddenAncestor,
                          let hostWindow = hostView.window, let eventWindow = event.window,
                          hostWindow === eventWindow, hostWindow.isKeyWindow else { return false }
                    switch event.type {
                    case .keyDown:
                        return self.onKeyDown?(event) ?? false
                    case .keyUp:
                        return self.onKeyUp?(event) ?? false
                    default:
                        return false
                    }
                }
                return handled ? nil : event
            }
        }

        func uninstall() {
            guard let monitor else { return }
            self.monitor = nil
            NSEvent.removeMonitor(monitor)
        }

        deinit {
            guard let monitor else { return }
            let boxed = UncheckedSendableBox(monitor)
            dsRunOnMain { NSEvent.removeMonitor(boxed.value) }
        }
    }

    func makeCoordinator() -> Coordinator { Coordinator() }

    private func sync(_ coordinator: Coordinator, hostView: NSView, context: Context) {
        coordinator.hostView = hostView
        coordinator.isActive = isActive && isSurfaceActive && context.environment.isIntentRevealActive
        coordinator.onKeyDown = onKeyDown
        coordinator.onKeyUp = onKeyUp
        coordinator.syncMonitorState()
    }

    func makeNSView(context: Context) -> NSView {
        let view = DSPassiveNSView()
        sync(context.coordinator, hostView: view, context: context)
        return view
    }

    func updateNSView(_ nsView: NSView, context: Context) {
        sync(context.coordinator, hostView: nsView, context: context)
    }

    static func dismantleNSView(_ nsView: NSView, coordinator: Coordinator) {
        coordinator.isActive = false
        coordinator.onKeyDown = nil
        coordinator.onKeyUp = nil
        coordinator.hostView = nil
        coordinator.uninstall()
    }
}
