import AppKit
import IELTSData
import SwiftUI

struct ReviewVerificationSprintView: View {
    let isActive: Bool
    let onExit: () -> Void

    @StateObject private var session: ReviewVerificationSessionModel
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @FocusState private var focusedBlankIndex: Int?
    @State private var focusTask: Task<Void, Never>?
    @State private var isHoldingSpace = false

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
                DSInlineBanner(persistenceError, icon: .warning, style: .bar)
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
            isHoldingSpace = false
            session.teardown(exitReason: "view_disappear")
        }
        .onChange(of: isActive) { _, active in
            session.setTabActive(active)
            if !active {
                isHoldingSpace = false
                clearBlankFocus()
            } else {
                syncClozeFocusIfNeeded()
            }
        }
        .onChange(of: session.phase) { _, _ in
            isHoldingSpace = false
            syncClozeFocusIfNeeded()
        }
        .onChange(of: session.currentEntry?.id) { _, _ in
            isHoldingSpace = false
            syncClozeFocusIfNeeded()
        }
        .onChange(of: session.stepEvaluation) { _, nextEval in
            if nextEval != nil {
                isHoldingSpace = false
                clearBlankFocus()
            } else {
                syncClozeFocusIfNeeded()
            }
        }
    }

    private var verificationToolbar: some View {
        let showProgress = (session.phase == .active || session.phase == .summary) && session.initialUniqueCount > 0
        let focusLabel = session.phase == .active ? (session.currentDrill?.record.focusLabel.dsNonEmpty ?? "") : ""

        return DSPageToolbar(progress: showProgress ? session.progressFraction : nil) {
            DSTextButton("复盘", icon: .arrowLeft5, flushRail: .leading, tooltip: "返回复盘 Esc", action: exitVerification)
        } center: {
            if showProgress {
                Text("\(session.progressDisplayStep) / \(session.initialUniqueCount)")
                    .font(DS.Font.bodyStrongTabular)
                    .foregroundStyle(DS.Color.ink)
            }
        } trailing: {
            if !focusLabel.isEmpty {
                Text(focusLabel)
                    .font(DS.Font.body)
                    .foregroundStyle(DS.Color.inkSecondary)
                    .lineLimit(1)
                    .truncationMode(.tail)
                    .frame(maxWidth: 240, alignment: .trailing)
                    .help(focusLabel)
            }
        }
    }

    @ViewBuilder
    private var phaseContent: some View {
        switch session.phase {
        case .loading:
            DSLoadingState().transition(.opacity)

        case .loadError(let message):
            stateStage(
                icon: .warning,
                iconColor: DS.Color.ink,
                title: "加载失败",
                subtitle: message,
                metrics: [],
                secondary: ("返回复盘", exitVerification),
                primary: ("重试", { session.retryLoad() })
            )

        case .emptyNoDrills:
            stateStage(
                icon: .infoCircle3,
                iconColor: DS.Color.inkSecondary,
                title: "暂无验收题",
                subtitle: session.request.recordTitle,
                metrics: [],
                secondary: nil,
                primary: ("返回复盘", exitVerification)
            )

        case .alreadyAllPassed(let totalCount):
            stateStage(
                icon: .tickCircle,
                iconColor: DS.Color.accent,
                title: "已全部通过",
                subtitle: session.request.recordTitle,
                metrics: [
                    DSMetricColumn(label: "已通过", value: "\(totalCount) / \(totalCount)", valueTone: DS.Color.accent, alignment: .center),
                ],
                secondary: ("重测", { session.startRetest() }),
                primary: ("返回复盘", exitVerification)
            )

        case .active:
            activeStageCanvas.transition(.opacity)

        case .summary:
            summaryStage.transition(.opacity)
        }
    }

    private var activeStageCanvas: some View {
        GeometryReader { geo in
            ScrollView(.vertical) {
                VStack(alignment: .leading, spacing: 0) {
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
                                      let recognizer = session.speechRecognizer {
                                SpokenDrillStageView(
                                    drill: entry.drill,
                                    payload: spokenPayload,
                                    evaluation: spokenEvaluation,
                                    isRequeueRetry: entry.isRequeueRetry,
                                    isLastQueueItem: session.isLastQueueItem,
                                    isHoldingSpace: isHoldingSpace,
                                    noSpeechMessage: session.spokenNoSpeechMessage,
                                    recognizer: recognizer,
                                    audioController: session.audioController,
                                    onToggleQuestionAudio: { session.toggleSpeakingQuestionAudio() },
                                    onToggleModelAudio: { session.toggleSpeakingModelAudio() },
                                    onToggleRecordingClick: handleSpokenRecordButtonClick,
                                    onCancelRecording: {
                                        isHoldingSpace = false
                                        session.cancelSpokenRecording()
                                    },
                                    onAdvance: { session.advanceToNext() }
                                )
                            }
                        }
                        .id(entry.id)
                    }
                }
                .frame(maxWidth: DS.Layout.proseMaxWidth, alignment: .leading)
                .padding(.horizontal, DS.Space.s9)
                .padding(.vertical, DS.Space.s12)
                .frame(maxWidth: .infinity, minHeight: geo.size.height, alignment: .center)
            }
        }
    }

    private var summaryStage: some View {
        stateStage(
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
            secondary: ("重测", { session.startRetest() }),
            primary: ("返回复盘", exitVerification)
        )
    }

    private func stateStage(
        icon: ReiconName,
        iconColor: Color,
        title: String,
        subtitle: String?,
        metrics: [DSMetricColumn],
        secondary: (String, () -> Void)?,
        primary: (String, () -> Void)?
    ) -> some View {
        VStack(alignment: .center, spacing: DS.Space.s9) {
            VStack(alignment: .center, spacing: DS.Space.s2) {
                Reicon(icon, size: .standard, color: iconColor)
                Text(title)
                    .font(DS.Font.title)
                    .foregroundStyle(DS.Color.ink)
                if let subtitle, !subtitle.isEmpty {
                    Text(subtitle)
                        .font(DS.Font.body)
                        .foregroundStyle(DS.Color.inkSecondary)
                        .multilineTextAlignment(.center)
                        .lineLimit(2)
                        .truncationMode(.tail)
                }
            }

            if !metrics.isEmpty {
                HStack(spacing: DS.Space.s12) {
                    ForEach(Array(metrics.enumerated()), id: \.offset) { _, metric in
                        metric
                    }
                }
            }

            HStack(spacing: DS.Space.s3) {
                if let secondary {
                    DSSecondaryButton(secondary.0, action: secondary.1)
                }
                if let primary {
                    DSPrimaryButton(primary.0, action: primary.1)
                }
            }
        }
        .frame(maxWidth: DS.Layout.sprintStageMaxWidth)
        .padding(DS.Space.s12)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .center)
    }

    private var clozeEvaluation: ClozeDrillEvaluation? {
        if case .cloze(let eval) = session.stepEvaluation { return eval }
        return nil
    }

    private var spokenEvaluation: SpokenShortAnswerEvaluation? {
        if case .spoken(let eval) = session.stepEvaluation { return eval }
        return nil
    }

    private func submitCloze() {
        guard session.canSubmitCloze else { return }
        clearBlankFocus()
        session.submitCloze()
    }

    private func handleSpokenRecordButtonClick() {
        guard let recognizer = session.speechRecognizer else { return }
        isHoldingSpace = false
        if recognizer.isRecording {
            session.finishSpokenRecording()
        } else if recognizer.state.canStartRecording {
            session.beginSpokenRecording(autoStartAfterPermission: true)
        }
    }

    private func exitVerification() {
        clearBlankFocus()
        isHoldingSpace = false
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

    private func handleKeyDown(_ event: NSEvent) -> Bool {
        guard DesktopMenuManager.shared.activePanelWindows.isEmpty else { return false }
        if WindowKeyDownMonitor.hasMarkedText(in: event.window) { return false }

        let mods = event.modifierFlags.intersection([.command, .option, .control, .shift])
        let key = event.charactersIgnoringModifiers?.lowercased() ?? ""
        let isReturn = (event.keyCode == 36 || event.keyCode == 76)
        let isEsc = (event.keyCode == 53 && mods.isEmpty)
        let isSpace = (event.keyCode == 49 && mods.isEmpty)
        let isTextFocused = WindowKeyDownMonitor.isTextInputFocused(in: event.window)

        if isEsc {
            if session.speechRecognizer?.isRecording == true {
                isHoldingSpace = false
                session.cancelSpokenRecording()
                return true
            }
            exitVerification()
            return true
        }

        if session.phase == .summary {
            if isReturn && mods.isEmpty {
                exitVerification()
                return true
            }
            return false
        }

        guard session.phase == .active, let entry = session.currentEntry else { return false }

        if let cloze = entry.drill.clozePayload {
            if mods == .command && key == "r" && cloze.stimulus.kind == .audioClip {
                session.replayListeningSlice()
                return true
            }

            if session.stepEvaluation == nil {
                let isTab = (event.keyCode == 48 && (mods.isEmpty || mods == .shift))
                let isBackTab = (event.keyCode == 25 && (mods.isEmpty || mods == .shift))
                if (isTab || isBackTab) && cloze.blanks.count > 1 {
                    cycleClozeBlankFocus(backward: isBackTab || mods == .shift)
                    return true
                }
                if isReturn && mods.isEmpty {
                    if session.canSubmitCloze {
                        submitCloze()
                    } else if focusedBlankIndex == nil {
                        focusedBlankIndex = cloze.blanks.map(\.index).min()
                    }
                    return true
                }
                if mods.isEmpty && key == "r" && !isTextFocused && cloze.stimulus.kind == .audioClip {
                    session.replayListeningSlice()
                    return true
                }
                return false
            }

            guard mods.isEmpty else { return false }
            if isReturn || isSpace {
                if !event.isARepeat { session.advanceToNext() }
                return true
            }
            if key == "r" && cloze.stimulus.kind == .audioClip {
                session.replayListeningSlice()
                return true
            }
            return false
        }

        if entry.drill.spokenPayload != nil {
            guard !isTextFocused, mods.isEmpty else { return false }
            if key == "r" && entry.drill.questionAudioURL != nil {
                if !event.isARepeat { session.toggleSpeakingQuestionAudio() }
                return true
            }
            if session.stepEvaluation == nil {
                if isSpace {
                    if event.isARepeat { return true }
                    if session.speechRecognizer?.state.canStartRecording == true {
                        isHoldingSpace = true
                        session.beginSpokenRecording(autoStartAfterPermission: false)
                    }
                    return true
                }
                return false
            }
            if isReturn || isSpace {
                if !event.isARepeat { session.advanceToNext() }
                return true
            }
        }
        return false
    }

    private func handleKeyUp(_ event: NSEvent) -> Bool {
        guard isHoldingSpace, event.keyCode == 49 else { return false }
        isHoldingSpace = false
        if session.speechRecognizer?.isRecording == true {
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
