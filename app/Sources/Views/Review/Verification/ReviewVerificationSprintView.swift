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

    var body: some View {
        VStack(spacing: 0) {
            verificationToolbar

            if let persistenceError = session.persistenceErrorMessage, !persistenceError.isEmpty {
                DSInlineBanner(persistenceError, icon: .warning, style: .bar) {
                    if session.pendingSpokenDraft != nil && !session.isSavingSpokenDraft {
                        DSTextButton("重试保存") { session.savePendingSpokenDraftAndAdvance() }
                    }
                    DSTextButton("关闭", muted: true) { session.dismissPersistenceError() }
                }
            }

            ZStack {
                phaseContent
            }
            .animation(reduceMotion ? nil : .easeOut(duration: 0.16), value: session.phase)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .background(DS.Color.canvas)
        }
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
                            inputs: $session.clozeInputs,
                            evaluation: clozeEvaluation,
                            isRequeueRetry: entry.isRequeueRetry,
                            isLastQueueItem: session.isLastQueueItem,
                            canSubmit: session.canSubmitCloze,
                            audioController: session.audioController,
                            focusedBlankIndex: $focusedBlankIndex,
                            onSubmit: submitCloze,
                            onAdvance: { session.advanceToNext() },
                            onReplayAudio: { session.replayListeningSlice() }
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
                            onToggleQuestionAudio: { session.toggleSpeakingQuestionAudio() },
                            onTogglePreviousUserAudio: { session.toggleSpeakingPreviousUserAudio() },
                            onToggleDraftAudio: { session.toggleSpeakingDraftAudio() },
                            onToggleRecordingClick: handleSpokenRecordButtonClick,
                            onCancelRecording: {
                                clearHoldToSpeakState()
                                session.cancelSpokenRecording()
                            },
                            onRerecordDraft: {
                                clearHoldToSpeakState()
                                session.rerecordSpokenDraft()
                            },
                            onSaveDraft: {
                                clearHoldToSpeakState()
                                session.savePendingSpokenDraftAndAdvance()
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
        }
    }

    private var clozeEvaluation: ClozeDrillEvaluation? {
        if case .cloze(let eval) = session.stepEvaluation { return eval }
        return nil
    }

    private func submitCloze() {
        guard session.canSubmitCloze else { return }
        clearBlankFocus()
        session.submitCloze()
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
            session.finishSpokenRecording()
        } else if recorder.state.canStartRecording {
            session.beginSpokenRecording(autoStartAfterPermission: true)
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
              let firstBlankIndex = session.currentDrill?.clozePayload?.blanks.map(\.index).min() else {
            return
        }
        focusTask = Task { @MainActor in
            await Task.yield()
            guard !Task.isCancelled, isActive, session.phase == .active, session.stepEvaluation == nil else { return }
            focusedBlankIndex = firstBlankIndex
        }
    }

    private func cycleClozeBlankFocus(backward: Bool) {
        guard let payload = session.currentDrill?.clozePayload else { return }
        let ordered = payload.blanks.map(\.index).sorted()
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

    private func handleClozeConfirmShortcut(for payload: ClozeDrillPayload) {
        switch ClozeKeyboardRouting.resolveConfirm(
            blankIndices: payload.blanks.map(\.index),
            inputs: session.clozeInputs,
            focusedBlankIndex: focusedBlankIndex
        ) {
        case .focusBlank(let targetIndex):
            focusedBlankIndex = targetIndex
        case .submit:
            if session.canSubmitCloze {
                submitCloze()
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
                clearHoldToSpeakState()
                session.cancelSpokenRecording()
                return true
            }
            exitVerification()
            return true
        }

        if case .summary = session.phase {
            if prefs.matchesConfirmOrAdvance(event, isTextInputFocused: isTextFocused) {
                if !event.isARepeat { exitVerification() }
                return true
            }
            return false
        }

        if case .awaitingAgyReview = session.phase {
            if prefs.matchesConfirmOrAdvance(event, isTextInputFocused: isTextFocused) {
                if !event.isARepeat { exitVerification() }
                return true
            }
            return false
        }

        guard session.phase == .active, let entry = session.currentEntry else { return false }

        if let cloze = entry.drill.clozePayload {
            if cloze.stimulus.kind == .audioClip
                && prefs.matchesReplayAudio(event, isTextInputFocused: isTextFocused)
            {
                session.replayListeningSlice()
                return true
            }

            if session.stepEvaluation == nil {
                let blankSwitch = prefs.matchesBlankSwitch(event, isTextInputFocused: isTextFocused)
                if blankSwitch.matched && cloze.blanks.count > 1 {
                    cycleClozeBlankFocus(backward: blankSwitch.backward)
                    return true
                }
                if prefs.matchesConfirmOrAdvance(event, isTextInputFocused: isTextFocused) {
                    if !event.isARepeat {
                        handleClozeConfirmShortcut(for: cloze)
                    }
                    return true
                }
                return false
            }

            if prefs.matchesConfirmOrAdvance(event, isTextInputFocused: false)
                || prefs.matchesSecondarySpaceAdvance(event, in: .verificationCloze)
            {
                if !event.isARepeat { session.advanceToNext() }
                return true
            }
            return false
        }

        if entry.drill.spokenPayload != nil {
            guard !isTextFocused, !session.isSavingSpokenDraft else { return false }
            if entry.drill.questionAudioURL != nil
                && prefs.matchesReplayAudio(event, isTextInputFocused: false)
            {
                if !event.isARepeat { session.toggleSpeakingQuestionAudio() }
                return true
            }

            if session.pendingSpokenDraft != nil {
                if prefs.matchesConfirmOrAdvance(event, isTextInputFocused: false) {
                    if !event.isARepeat { session.savePendingSpokenDraftAndAdvance() }
                    return true
                }
                return false
            }

            if prefs.matches(.holdToSpeak, event: event) {
                if event.isARepeat { return true }
                guard let recorder = session.audioRecorder else { return true }
                if recorder.isRecording {
                    clearHoldToSpeakState()
                    session.finishSpokenRecording()
                } else if recorder.state.canStartRecording {
                    let code = WorkbenchPreferencesStore.normalizedKeyCode(from: event)
                    clearHoldToSpeakState()
                    heldSpeakKeyCode = code
                    speakKeyDownUptime = ProcessInfo.processInfo.systemUptime
                    speakKeyStartedRecording = true
                    session.beginSpokenRecording(autoStartAfterPermission: false)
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
            session.finishSpokenRecording()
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
