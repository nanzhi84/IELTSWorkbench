import AppKit
import IELTSData
import SwiftUI

@MainActor
private final class SprintSessionTracker {
    private weak var recorder: ObservabilityRecorder?
    private var activeSprintId: String?
    private var scopeLabel = "all"
    private var initialCount = 0, totalJudgments = 0, passedJudgments = 0, settledCount = 0, promotedCount = 0
    private var includeEarlyCooldown = false, isAppActive = true, isWindowVisible = true, isTabActive = true
    private var accumulatedActiveSec: TimeInterval = 0
    private var activeResumeUptime: TimeInterval?
    private let tokenBox = UncheckedSendableBox<UInt64?>(nil)

    private var isCounting: Bool { activeSprintId != nil && isAppActive && isWindowVisible && isTabActive }

    deinit {
        let box = tokenBox
        dsRunOnMain { MainActor.assumeIsolated { Self.unregister(box) } }
    }

    private static func unregister(_ box: UncheckedSendableBox<UInt64?>) {
        guard let token = box.value else { return }
        box.value = nil
        ObservabilityLifecycleBridge.shared.unregister(token)
    }

    func attach(recorder: ObservabilityRecorder?, isTabActive: Bool) {
        (self.recorder, self.isTabActive) = (recorder, isTabActive)
        isAppActive = NSApp?.isActive ?? true
        let activeWindow = NSApp?.keyWindow ?? NSApp?.mainWindow ?? NSApp?.windows.first { $0.canBecomeMain }
        isWindowVisible = ObservabilityLifecycleBridge.shared.isWindowVisible
            && !(NSApp?.isHidden ?? false) && !(activeWindow?.isMiniaturized ?? false)
        syncClock()
        guard tokenBox.value == nil else { return }
        tokenBox.value = ObservabilityLifecycleBridge.shared.register(
            onResignActive: { [weak self] in self?.setForeground(appActive: false) },
            onBecomeActive: { [weak self] in self?.setForeground(appActive: true) },
            onVisibilityChanged: { [weak self] in self?.setForeground(windowVisible: $0) },
            onTerminate: { [weak self] in self?.end(reason: "app_terminate") }
        )
    }

    func detach(reason: String) {
        end(reason: reason)
        Self.unregister(tokenBox)
    }

    func setTabActive(_ active: Bool) { setForeground(tabActive: active) }

    func start(
        recorder: ObservabilityRecorder?, scope: String, initialCount: Int,
        includeEarlyCooldown: Bool, isTabActive: Bool
    ) {
        (self.recorder, self.isTabActive) = (recorder, isTabActive)
        if activeSprintId != nil { end(reason: "restart") }
        let sprintId = UUID().uuidString.lowercased()
        (activeSprintId, scopeLabel, self.initialCount, self.includeEarlyCooldown) = (sprintId, scope, initialCount, includeEarlyCooldown)
        (totalJudgments, passedJudgments, settledCount, promotedCount, accumulatedActiveSec) = (0, 0, 0, 0, 0)
        activeResumeUptime = isCounting ? ProcessInfo.processInfo.systemUptime : nil
        recorder?.recordScreenImpression(
            screen: "clips_sprint", tab: "clips", segment: "sprint",
            extra: ["scope": scope, "initial_count": "\(initialCount)"]
        )
        recorder?.recordUIEvent(
            type: .sprintSession, entityType: "sprint", entityId: sprintId,
            meta: [
                "phase": "start", "scope": scope, "initial_count": "\(initialCount)",
                "early_cooldown": includeEarlyCooldown ? "1" : "0",
            ]
        )
    }

    func recordJudgment(passed: Bool, settledCount: Int, promotedCount: Int) {
        guard activeSprintId != nil else { return }
        totalJudgments += 1
        if passed { passedJudgments += 1 }
        (self.settledCount, self.promotedCount) = (settledCount, promotedCount)
    }

    func end(reason: String) {
        guard let sprintId = activeSprintId else { return }
        flushActiveClock()
        let durationMs = Int(max(0, accumulatedActiveSec * 1000.0).rounded())
        let passRate = totalJudgments > 0 ? Double(passedJudgments) / Double(totalJudgments) : 0.0
        (activeSprintId, accumulatedActiveSec) = (nil, 0)
        recorder?.recordScreenImpression(
            screen: "clips_sprint", tab: "clips", segment: "sprint", dwellMs: durationMs,
            extra: ["reason": reason, "scope": scopeLabel]
        )
        recorder?.recordUIEvent(
            type: .sprintSession, entityType: "sprint", entityId: sprintId, durationMs: durationMs,
            meta: [
                "phase": "end", "reason": reason, "scope": scopeLabel,
                "initial_count": "\(initialCount)", "settled": "\(settledCount)",
                "total_judgments": "\(totalJudgments)", "passed_judgments": "\(passedJudgments)",
                "pass_rate": String(format: "%.3f", passRate), "promoted": "\(promotedCount)",
                "early_cooldown": includeEarlyCooldown ? "1" : "0",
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
            if activeResumeUptime == nil { activeResumeUptime = ProcessInfo.processInfo.systemUptime }
        } else {
            flushActiveClock()
        }
    }
}

struct ClipConsolidationSprintView: View {
    let databaseManager: DatabaseManager
    let navigationFilter: ClipNavigationFilter
    let isActive: Bool
    var captureAutoReveal: Bool = false
    var observabilityRecorder: ObservabilityRecorder? = nil
    @ObservedObject var speechPlayer: ClipSpeechPlayer
    let onSyncMutations: () -> Void
    let onShowNotice: ((_ message: String, _ kind: DSStatusPill.Kind) -> Void)?
    let onExit: () -> Void

    private enum SprintPhase: Equatable {
        case loading, loadError(String), emptyNoClips, emptyAllMastered, emptyCooldownOnly, active, summary
    }

    private struct SprintSessionStats {
        struct ClipFlags: OptionSet {
            let rawValue: UInt8
            static let settled = Self(rawValue: 1 << 0), settledHigh = Self(rawValue: 1 << 1)
            static let missed = Self(rawValue: 1 << 2), promoted = Self(rawValue: 1 << 3)
            static let coolingDown = Self(rawValue: 1 << 4), spotPassed = Self(rawValue: 1 << 5)
            static let spotDemoted = Self(rawValue: 1 << 6)
            static let passMask: Self = [.settled, .settledHigh, .promoted, .coolingDown, .spotPassed]
        }

        private var flagsByClipId: [Int64: ClipFlags] = [:]

        func contains(_ clipId: Int64, flag: ClipFlags) -> Bool { flagsByClipId[clipId]?.contains(flag) ?? false }
        func count(_ flag: ClipFlags) -> Int { flagsByClipId.values.reduce(0) { $0 + ($1.contains(flag) ? 1 : 0) } }

        mutating func applyJudgment(
            item: SprintQueueItem, transition: RecallTransitionResult,
            optimisticClip: StudyClip, passed: Bool, isOverrideFromPass: Bool
        ) {
            var flags = flagsByClipId[item.clip.id] ?? []
            if isOverrideFromPass { flags.subtract(.passMask) }
            if passed {
                flags.insert(item.clip.priority == .high ? [.settled, .settledHigh] : .settled)
                if transition.newlyPromotedToMastered {
                    flags.remove(.coolingDown)
                    flags.insert(.promoted)
                } else if item.isLongTermSpotCheck {
                    flags.insert(.spotPassed)
                } else if !transition.keptCooldownUnchanged && optimisticClip.recallStreak >= 1 {
                    flags.insert(.coolingDown)
                }
            } else {
                flags.insert(.missed)
                if item.isLongTermSpotCheck && transition.demotedFromMastered {
                    flags.remove(.spotPassed)
                    flags.insert(.spotDemoted)
                }
            }
            flagsByClipId[item.clip.id] = flags
        }

        mutating func restoreMembership(for clipId: Int64, from snapshot: Self) {
            flagsByClipId[clipId] = snapshot.flagsByClipId[clipId]
        }
    }

    private struct CardState {
        var typedInput = "", quickNoteDraft = ""
        var hintLevel = 0
        var isRevealed = false, hasJudged = false, passed = false
        var isEditingQuickNote = false, isQuickNoteRowHovered = false
        var quickNoteError: String?
        var typedEvaluation: TypedAnswerEvaluation?
        var lastTransition: RecallTransitionResult?
        var updatedClip: StudyClip?
    }

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.colorScheme) private var colorScheme
    @ObservedObject private var preferences = WorkbenchPreferencesStore.shared

    @State private var phase: SprintPhase = .loading
    @State private var queueInfo = ConsolidationSprintQueue(items: [], coolingDownCount: 0, earliestNextReadyDays: nil)
    @State private var scopeClipCount = 0
    @State private var queueItems: [SprintQueueItem] = []
    @State private var currentIndex = 0
    @State private var presentationStepId = 0
    @State private var initialUniqueCount = 0
    @State private var loadGeneration: UInt64 = 0
    @State private var sprintSessionGeneration: UInt64 = 0
    @State private var answerFocusGeneration: UInt64 = 0
    @State private var loadTask: Task<Void, Never>?
    @State private var focusTask: Task<Void, Never>?
    @State private var isTornDown = false
    @State private var lastIncludeEarlyCooldown = false
    @State private var hasUnsyncedMutations = false
    @State private var sprintInlineError: String?
    @State private var cardRenderCache: SprintCardRenderCache?
    @State private var phonetic = ClipResolvedPhonetic()
    @State private var stats = SprintSessionStats()
    @State private var card = CardState()
    @State private var dictionaryLookupToken = 0
    @State private var isAudioPromptHovered = false
    @FocusState private var isAnswerFieldFocused: Bool
    @State private var isQuickNoteFocused = false
    @State private var sprintTracker = SprintSessionTracker()

    private var currentItem: SprintQueueItem? {
        (phase == .active && queueItems.indices.contains(currentIndex)) ? queueItems[currentIndex] : nil
    }
    private var displayedClip: StudyClip? { card.updatedClip ?? currentItem?.clip }
    private var activeMode: ConsolidationMode {
        currentItem.map { StudyClipConsolidationEngine.resolveMode(for: $0.clip) } ?? .sentenceRecall
    }
    private var currentPhoneticLookupKey: String {
        guard phase == .active, let clip = displayedClip else { return "" }
        let cache = renderCache(for: clip)
        return cache.metadata.isFullSentence ? "" : LocalDictionaryPhonetics.lookupKey(for: cache.targetText, accent: speechPlayer.accent)
    }
    private var progressStepNumber: Int {
        guard initialUniqueCount > 0 else { return 0 }
        let activeOffset = (phase == .active && !(card.hasJudged && card.passed)) ? 1 : 0
        return min(initialUniqueCount, stats.count(.settled) + activeOffset)
    }
    private var progressFraction: Double {
        guard initialUniqueCount > 0 else { return 0 }
        return phase == .summary ? 1.0 : min(1.0, max(0, Double(progressStepNumber) / Double(initialUniqueCount)))
    }

    private var sprintEntityContext: [String: String] {
        var ctx: [String: String] = ["scope": ClipsHelpers.scopeLabel(for: navigationFilter)]
        if let clip = displayedClip {
            ctx["clip_id"] = "\(clip.id)"
            ctx["skill"] = clip.skill.rawValue
            ctx["mode"] = activeMode.rawValue
        }
        return ctx
    }

    var body: some View {
        VStack(spacing: 0) {
            sprintToolbar
            ZStack { phaseContent }
                .animation(reduceMotion ? nil : .easeOut(duration: 0.16), value: phase)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .background(DS.Color.canvas)
        }
        .background(DS.Color.canvas)
        .obsScreen("clips.sprint")
        .obsEntityContext(sprintEntityContext)
        .background(
            WindowKeyDownMonitor(isActive: isActive) { event in
                MainActor.assumeIsolated { handleSprintKeyDown(event, WindowKeyDownMonitor.isTextInputFocused(in: event.window)) }
            }
            .frame(width: 0, height: 0)
        )
        .task(id: currentPhoneticLookupKey) {
            let term = displayedClip.map { renderCache(for: $0).targetText }
            if let next = await ClipResolvedPhonetic.load(term: term, key: currentPhoneticLookupKey, accent: speechPlayer.accent) {
                phonetic = next
            }
        }
        .onChange(of: colorScheme) { _, next in if let clip = displayedClip { cardRenderCache = .build(from: clip, colorScheme: next) } }
        .onAppear {
            isTornDown = false
            sprintTracker.attach(recorder: observabilityRecorder, isTabActive: isActive)
            startSprint(includeEarlyCooldown: false)
        }
        .onDisappear { teardownSprint() }
        .onChange(of: isActive) { _, active in
            sprintTracker.setTabActive(active)
            if !active {
                cancelPendingTasks(load: false)
                isQuickNoteFocused = false
                resignAnswerFocus()
                ClipsOverlayHelpers.dismissTransientOverlays(speechPlayer: speechPlayer)
                syncPendingMutationsIfNeeded()
            } else if phase == .active && !card.isRevealed && !card.isEditingQuickNote {
                syncFocusForCurrentMode()
            }
        }
        .onChange(of: captureAutoReveal) { _, autoReveal in
            guard phase == .active else { return }
            if autoReveal && !card.isRevealed {
                resignAnswerFocus()
                card.isRevealed = true
            } else if !autoReveal && card.isRevealed && !card.hasJudged {
                card.isRevealed = false
                syncFocusForCurrentMode()
            }
        }
    }

    private func stageMetric(_ label: String, _ value: String, accented: Bool = false) -> DSMetricColumn {
        DSMetricColumn(label: label, value: value, valueTone: accented ? DS.Color.accent : DS.Color.ink, alignment: .center)
    }

    private func stateStage(
        icon: ReiconName, iconColor: Color = DS.Color.inkSecondary, title: String, subtitle: String?,
        metrics: [DSMetricColumn] = [],
        secondary: SprintStateAction? = nil, secondaryControlId: String? = nil,
        primary: SprintStateAction, primaryControlId: String
    ) -> some View {
        let wrappedSecondary = secondary.map { act in
            SprintStateAction(act.title) {
                observabilityRecorder?.recordClick(
                    controlId: secondaryControlId ?? act.title,
                    surface: "clips.sprint",
                    meta: sprintEntityContext
                )
                act.action()
            }
        }
        let wrappedPrimary = SprintStateAction(primary.title) {
            observabilityRecorder?.recordClick(
                controlId: primaryControlId,
                surface: "clips.sprint",
                meta: sprintEntityContext
            )
            primary.action()
        }
        return SprintStateStage(
            icon: icon, iconColor: iconColor, title: title, subtitle: subtitle,
            metrics: metrics, secondary: wrappedSecondary, primary: wrappedPrimary
        )
        .obsSkipAutoClick(true)
        .transition(.opacity)
    }

    @ViewBuilder
    private var phaseContent: some View {
        let spotDays = StudyClipConsolidationEngine.longTermSpotCheckDays
        let backAction = SprintStateAction("返回词句", action: exitSprint)
        switch phase {
        case .loading:
            DSLoadingState().transition(.opacity)
        case .loadError(let message):
            stateStage(
                icon: .warning, title: "巩固队列加载失败", subtitle: message.dsNonEmpty,
                secondary: backAction, secondaryControlId: "clips_sprint_back",
                primary: SprintStateAction("重试") {
                    observabilityRecorder?.recordErrorAndRecovery(
                        category: .database, source: "clips_sprint", code: "sprint_load_failed",
                        message: message, recovery: .retry
                    )
                    startSprint(includeEarlyCooldown: lastIncludeEarlyCooldown)
                },
                primaryControlId: "clips_sprint_load_retry"
            )
        case .emptyNoClips:
            stateStage(
                icon: .frame5, title: "当前范围暂无词句",
                subtitle: "返回「词句」切换其他范围，或在复盘、刷题页面划选收录新词句。",
                primary: backAction, primaryControlId: "clips_sprint_back"
            )
        case .emptyAllMastered:
            stateStage(
                icon: .tickCircle, iconColor: DS.Color.accent, title: "已全部掌握",
                subtitle: "本范围词句均已通过巩固，满 \(spotDays) 天后会自动纳入远期抽查。",
                metrics: [stageMetric("待巩固", "0"), stageMetric("已掌握", "\(scopeClipCount)", accented: true), stageMetric("远期抽查", "\(spotDays) 天")],
                primary: backAction, primaryControlId: "clips_sprint_back"
            )
        case .emptyCooldownOnly:
            stateStage(
                icon: .clock2, title: "本范围词句冷却中",
                subtitle: "间隔复验有助于巩固长期记忆；若想现在热身，也可提前加练（不改变原有冷却进度）。",
                metrics: [
                    stageMetric("待巩固", "0"), stageMetric("冷却中", "\(queueInfo.coolingDownCount)"),
                    stageMetric("下次复验", "\(queueInfo.earliestNextReadyDays ?? 1) 天", accented: true),
                ],
                secondary: backAction, secondaryControlId: "clips_sprint_back",
                primary: SprintStateAction("提前加练") { startSprint(includeEarlyCooldown: true) },
                primaryControlId: "clips_sprint_early_practice"
            )
        case .active:
            activeStageCanvas.transition(.opacity)
        case .summary:
            summaryStage
        }
    }

    private var sprintToolbar: some View {
        let showProgress = (phase == .active || phase == .summary)
        return SprintStageToolbar(
            backTitle: "词句",
            backTooltip: ClipsShortcutText.withKey("返回词句", ClipsShortcutText.key(for: .cancelOrBack)),
            currentStep: (showProgress && initialUniqueCount > 0) ? (phase == .summary ? initialUniqueCount : progressStepNumber) : nil,
            totalSteps: initialUniqueCount,
            progress: showProgress ? progressFraction : nil,
            onBack: exitSprint
        )
        .obsControlId("clips_sprint_toolbar_back")
    }

    private var activeStageCanvas: some View {
        SprintCenteredStageCanvas(maxWidth: DS.Layout.sprintStageMaxWidth) {
            if let item = currentItem, let clip = displayedClip {
                let cache = renderCache(for: clip)
                VStack(alignment: .leading, spacing: DS.Space.s4) {
                    if let errorMessage = sprintInlineError {
                        ClipsHelpers.instrumentedErrorBanner(
                            errorMessage,
                            dismissControlId: "clips_sprint_error_dismiss"
                        ) {
                            observabilityRecorder?.recordErrorAndRecovery(
                                category: .optimisticRollback, source: "clips_sprint", code: "sprint_judgment",
                                message: errorMessage, recovery: .dismiss
                            )
                            sprintInlineError = nil
                        }
                        .transition(.opacity)
                    }
                    Group {
                        if card.isRevealed { revealedStageBody(item: item, clip: clip, cache: cache).transition(.opacity) }
                        else { promptingStageBody(item: item, clip: clip, cache: cache).transition(.opacity) }
                    }
                    .id(presentationStepId)
                }
                .frame(maxWidth: .infinity, minHeight: 340, alignment: .topLeading)
            }
        }
    }

    private func priorityChip(for clip: StudyClip) -> some View {
        DSChip(clip.priority.displayName, tone: ClipsHelpers.chipTone(for: clip.priority))
            .accessibilityElement(children: .ignore).accessibilityLabel("当前词句权重 \(clip.priority.displayName)")
    }

    @ViewBuilder
    private func sprintContextChips(for item: SprintQueueItem) -> some View {
        if item.isLongTermSpotCheck {
            DSChip("远期抽查", tone: .neutral)
                .help("满 \(StudyClipConsolidationEngine.longTermSpotCheckDays) 天远期抽查，未通过将退回待巩固")
        } else if item.isEarlyCooldownPractice {
            DSChip("提前加练", tone: .muted).help("冷却期内提前热身，通过时保持原冷却进度不变")
        } else if stats.contains(item.clip.id, flag: .missed) {
            DSChip("本轮重练", tone: .muted).help("本轮此前未通过的词句，再次强化记忆")
        }
    }

    private func shortcutLegend(_ parts: [String]) -> some View {
        Text(parts.joined(separator: " · "))
            .font(DS.Font.body).foregroundStyle(DS.Color.inkSecondary)
            .lineLimit(1).truncationMode(.tail)
            .frame(maxWidth: .infinity, minHeight: DS.Font.lh20, alignment: .leading)
    }

    private func promptingStageBody(item: SprintQueueItem, clip: StudyClip, cache: SprintCardRenderCache) -> some View {
        let isPlaying = speechPlayer.isPlaying(key: "sprint-prompt:\(clip.id)")
        let hasCues = !cache.maskedMeaning.isEmpty || !cache.maskedNote.isEmpty
        let canSpeak = !cache.speakablePrimaryText.isEmpty
        let targetStreak = StudyClipConsolidationEngine.masteryTargetStreak
        let streakText = item.isLongTermSpotCheck ? "已掌握" : "\(min(targetStreak, max(0, clip.recallStreak)))/\(targetStreak)"

        return IntentRevealContainer(isSelectedOrActive: isAnswerFieldFocused || isPlaying) { isStageRevealed in
            VStack(alignment: .leading, spacing: DS.Space.s6) {
                HStack(alignment: .center, spacing: DS.Space.s2) {
                    priorityChip(for: clip)
                    if activeMode == .sentenceRecall {
                        DSChip(activeMode.displayName, tone: .muted)
                            .accessibilityElement(children: .ignore).accessibilityLabel("当前模式 \(activeMode.displayName)")
                    } else {
                        Text(activeMode.displayName).font(DS.Font.body).foregroundStyle(DS.Color.inkSecondary).lineLimit(1)
                    }
                    sprintContextChips(for: item)
                    Spacer(minLength: DS.Space.s2)
                    Text("\(clip.skill.displayName) · \(streakText)")
                        .font(DS.Font.bodyTabular).foregroundStyle(DS.Color.inkSecondary).lineLimit(1).fixedSize()
                }
                .frame(minHeight: DS.Space.s6)

                if activeMode == .audioDictation && (!speechPlayer.isVoiceAvailable || !canSpeak) {
                    DSInlineBanner("系统英文语音暂不可用，可借助提示或揭晓继续巩固", icon: .infoCircle3, style: .compact) {
                        if card.hintLevel < 2 {
                            DSTextButton("显示提示", flushRail: .horizontal, slotHeight: DS.Font.lh20) {
                                observabilityRecorder?.recordErrorAndRecovery(
                                    category: .audio, source: "clips_sprint", code: "speech_voice_unavailable",
                                    message: "系统英文语音暂不可用", recovery: .fallback
                                )
                                advanceHint()
                            }
                            .obsControlId("clips_sprint_show_hint")
                        }
                    }
                }

                switch activeMode {
                case .audioDictation:
                    circularAudioPromptButton(isPlaying: isPlaying, canSpeak: canSpeak)
                    progressiveHintView(cache: cache)
                    if card.hintLevel >= 2 && hasCues { cueLinesView(cache: cache, emphasizePrimary: false) }
                case .contextCloze:
                    clozeSentencePrompt(cache: cache)
                    if hasCues { cueLinesView(cache: cache, emphasizePrimary: false) }
                    secondaryIPAHint(for: cache.targetText)
                case .cueToExpression:
                    cueLinesView(cache: cache, emphasizePrimary: true)
                    if cache.metadata.hasUsableClozeContext {
                        clozeSentencePrompt(cache: cache)
                        secondaryIPAHint(for: cache.targetText)
                    } else {
                        progressiveHintView(cache: cache)
                    }
                case .sentenceRecall:
                    let showsClozeContext = !cache.metadata.isFullSentence && cache.metadata.hasUsableClozeContext
                    if hasCues { cueLinesView(cache: cache, emphasizePrimary: true) }
                    else if !showsClozeContext { circularAudioPromptButton(isPlaying: isPlaying, canSpeak: canSpeak) }
                    if showsClozeContext {
                        clozeSentencePrompt(cache: cache)
                        secondaryIPAHint(for: cache.targetText)
                    } else if card.hintLevel >= 1 {
                        progressiveHintView(cache: cache)
                    }
                }
                if activeMode.requiresTyping {
                    DSInputField(
                        text: $card.typedInput, placeholder: "输入拼写后按回车校验", size: .large,
                        showsFocusRing: true, onSubmit: { submitTypedAnswerIfNonEmpty(trigger: "enter") }
                    )
                    .focused($isAnswerFieldFocused)
                }
                VStack(alignment: .leading, spacing: DS.Space.s2) {
                    promptingActionRow(isPlaying: isPlaying, canSpeak: canSpeak, isRevealed: isStageRevealed)
                    promptingShortcutLegend
                }
            }
        }
    }

    @ViewBuilder
    private func secondaryIPAHint(for targetText: String) -> some View {
        if card.hintLevel >= 2, let ipa = phonetic.ipa(for: targetText, accent: speechPlayer.accent) {
            Text(ipa).font(DS.Font.body).foregroundStyle(DS.Color.inkSecondary)
        }
    }

    private func circularAudioPromptButton(isPlaying: Bool, canSpeak: Bool) -> some View {
        let shape = RoundedRectangle(cornerRadius: DS.Radius.r24, style: .continuous)
        let unavailable = !canSpeak || !speechPlayer.isVoiceAvailable
        let tip = !canSpeak ? "无可朗读英文文本"
            : (!speechPlayer.isVoiceAvailable ? "系统英文语音暂不可用，点击重试"
                : ClipsShortcutText.withKey("重播发音", ClipsShortcutText.key(for: .replayAudio, whileTyping: activeMode.requiresTyping)))
        return DSPressableButton(scalesOnPress: canSpeak, action: { playCurrentAudio(sentence: false, trigger: "button") }) { isPressed in
            let baseFill: Color = (isAudioPromptHovered || isPressed) ? DS.Color.fillPressed : DS.Color.fillSelected
            Reicon(unavailable ? .volumeSlash : .volumeHigh, color: isPlaying ? DS.Color.accent : DS.Color.ink)
                .frame(width: 48, height: 48)
                .background(shape.fill(baseFill).overlay(shape.fill(isPressed ? DS.Color.fillHover : .clear)))
                .contentShape(shape)
                .dsHoverOpacity(isDisabled: !canSpeak, isHovered: isAudioPromptHovered, reduceMotion: reduceMotion)
        }
        .obsControlId("clips_sprint_prompt_tts")
        .obsSkipAutoClick(true)
        .disabled(!canSpeak).dsTrackHover($isAudioPromptHovered).help(tip)
        .accessibilityLabel(isPlaying ? "正在播放发音" : "播放发音")
    }

    private func clozeSentencePrompt(cache: SprintCardRenderCache) -> some View {
        Text(cache.clozeAttributed(forHintLevel: card.hintLevel))
            .lineSpacing(DS.Font.lineSpacingReading).fixedSize(horizontal: false, vertical: true)
            .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func cueLinesView(cache: SprintCardRenderCache, emphasizePrimary: Bool) -> some View {
        let primary = !cache.maskedMeaning.isEmpty ? cache.maskedMeaning : cache.maskedNote
        let secondary = (!cache.maskedMeaning.isEmpty && !cache.maskedNote.isEmpty) ? cache.maskedNote : ""
        return VStack(alignment: .leading, spacing: DS.Space.s2) {
            if !primary.isEmpty {
                ClipsHelpers.proseText(
                    primary, font: emphasizePrimary ? DS.Font.reading : DS.Font.body,
                    color: emphasizePrimary ? DS.Color.ink : DS.Color.inkSecondary,
                    lineSpacing: emphasizePrimary ? DS.Font.lineSpacingReading : DS.Font.lineSpacingBodyMultiline
                )
            }
            if !secondary.isEmpty { ClipsHelpers.proseText(secondary) }
        }
    }

    @ViewBuilder
    private func progressiveHintView(cache: SprintCardRenderCache) -> some View {
        if card.hintLevel >= 1 {
            HStack(alignment: .firstTextBaseline, spacing: DS.Space.s3) {
                Text(cache.progressiveHint(forLevel: card.hintLevel)).font(DS.Font.bodyStrong).foregroundStyle(DS.Color.accent)
                secondaryIPAHint(for: cache.targetText)
            }
        }
    }

    private func promptingActionRow(isPlaying: Bool, canSpeak: Bool, isRevealed: Bool) -> some View {
        let hasTyped = !card.typedInput.dsTrimmed.isEmpty
        let typing = activeMode.requiresTyping
        let hintExhausted = card.hintLevel >= 2
        let hintTooltip = hintExhausted
            ? "已显示全部提示"
            : ClipsShortcutText.withKey("第 \(card.hintLevel + 1) 级提示", ClipsShortcutText.key(for: .showHint, whileTyping: typing))
        let audioTooltip = !canSpeak ? "无可朗读英文文本"
            : (!speechPlayer.isVoiceAvailable ? "系统英文语音暂不可用"
                : ClipsShortcutText.withKey("朗读", ClipsShortcutText.key(for: .replayAudio, whileTyping: typing)))
        let primaryTitle = (typing && hasTyped) ? "校验" : "揭晓"
        let primaryTooltip = (typing && hasTyped)
            ? ClipsShortcutText.withKey("校验拼写", ClipsShortcutText.key(for: .confirmOrAdvance))
            : ClipsShortcutText.withKey("揭晓答案", ClipsShortcutText.key(for: .revealAnswer, whileTyping: typing))

        return SprintActionRow(spacing: DS.Space.s2) {
            HStack(alignment: .center, spacing: DS.Space.iconSlotClusterSpacing) {
                DSIconButton(
                    .lampOn, label: "提示", tooltip: hintTooltip, layout: .compactSlot, iconSize: .body,
                    isAccented: card.hintLevel > 0 && !hintExhausted, isDisabled: hintExhausted, action: advanceHint
                )
                .obsControlId("clips_sprint_hint")
                DSIconButton(
                    (canSpeak && !speechPlayer.isVoiceAvailable) ? .volumeSlash : .volumeHigh,
                    label: "朗读", tooltip: audioTooltip, layout: .compactSlot, iconSize: .body,
                    isAccented: isPlaying, isDisabled: !canSpeak
                ) { playCurrentAudio(sentence: false, trigger: "button") }
                .obsControlId("clips_sprint_prompt_tts_icon")
                .obsSkipAutoClick(true)
            }
            .intentReveal(isVisible: isRevealed)
        } trailing: {
            DSPrimaryButton(primaryTitle, tooltip: primaryTooltip) {
                if typing {
                    if hasTyped { submitTypedAnswerIfNonEmpty(trigger: "button") } else { skipTypingAndReveal(trigger: "reveal_button") }
                } else if phase == .active && !card.isRevealed {
                    revealCard()
                }
            }
            .obsControlId((typing && hasTyped) ? "clips_sprint_check_typing" : "clips_sprint_reveal")
        }
    }

    private var promptingShortcutLegend: some View {
        let typing = activeMode.requiresTyping
        let hintKey = ClipsShortcutText.key(for: .showHint, whileTyping: typing)
        let replayKey = ClipsShortcutText.key(for: .replayAudio, whileTyping: typing)
        let revealKey = ClipsShortcutText.key(for: .revealAnswer, whileTyping: typing)
        return shortcutLegend(typing
            ? ["\(ClipsShortcutText.key(for: .confirmOrAdvance)) 校验", "\(hintKey) 提示", "\(replayKey) 朗读", "\(revealKey) 揭晓"]
            : ["\(revealKey) 揭晓", "\(hintKey) 提示", "\(replayKey) 朗读"])
    }

    private func outcomeSummary(for item: SprintQueueItem, transition: RecallTransitionResult) -> (icon: ReiconName, text: String, accented: Bool) {
        if transition.newlyPromotedToMastered {
            return (.tickCircle, "已晋升为已掌握（连续 \(StudyClipConsolidationEngine.masteryTargetStreak) 次通过）", true)
        }
        if item.isLongTermSpotCheck && card.passed { return (.tickCircle, "远期抽查通过，保持已掌握状态", false) }
        if transition.demotedFromMastered { return (.rotateRight, "抽查未通过，已退回待巩固并加入本轮稍后重练", false) }
        if !card.passed { return (.rotateRight, "已加入本轮稍后重练", false) }
        if transition.keptCooldownUnchanged { return (.infoCircle3, "提前加练完成，原有冷却进度不变", false) }
        let nextDays = transition.recallStreak == 1 ? 2 : 7
        return (.check, "巩固进度 \(transition.recallStreak)/\(StudyClipConsolidationEngine.masteryTargetStreak) · \(nextDays) 天后复验", false)
    }

    private func revealedStageBody(item: SprintQueueItem, clip: StudyClip, cache: SprintCardRenderCache) -> some View {
        let isFull = cache.metadata.isFullSentence
        let trimmedNote = clip.note.dsTrimmed
        let isPlayingPrompt = speechPlayer.isPlaying(key: "sprint-prompt:\(clip.id)")
        let isPlayingSentence = speechPlayer.isPlaying(key: "sprint-sentence:\(clip.id)")
        let canSpeakPrimary = !cache.speakablePrimaryText.isEmpty
        let canSpeakSentence = ClipsHelpers.hasSpeakableContent(
            cache.trimmedContextSentence.isEmpty ? cache.speakablePrimaryText : cache.trimmedContextSentence
        )
        let lookupKey = ClipsShortcutText.key(for: .lookupDictionary)
        let originText = ClipsHelpers.originDisplayText(for: clip)

        return IntentRevealContainer(isSelectedOrActive: isPlayingPrompt || isPlayingSentence || card.isEditingQuickNote) { isStageRevealed in
            VStack(alignment: .leading, spacing: 0) {
                HStack(alignment: .center, spacing: DS.Space.s2) {
                    priorityChip(for: clip)
                    sprintContextChips(for: item)
                    Spacer(minLength: DS.Space.s2)
                    Text(originText).font(DS.Font.body).foregroundStyle(DS.Color.inkSecondary)
                        .lineLimit(1).truncationMode(.tail).help("来源：\(originText)")
                }
                .frame(minHeight: DS.Space.s6).padding(.bottom, DS.Space.s6)

                if let eval = card.typedEvaluation {
                    let ok = eval.isCorrect
                    HStack(alignment: .top, spacing: DS.Space.s2) {
                        Reicon(ok ? .check : .xmark, size: .inline, color: ok ? DS.Color.inkSecondary : DS.Color.ink)
                            .frame(width: DS.Space.iconFlushSlotWidth, height: DS.Font.lh20, alignment: .center).fixedSize()
                        AnswerDiffView(
                            userAnswer: card.typedInput,
                            correctAnswer: (ok && !eval.normalizedInput.isEmpty) ? eval.normalizedInput : cache.targetText,
                            state: ok ? .correct : .wrong, isExpanded: true
                        )
                        .frame(minWidth: 0, maxWidth: .infinity, alignment: .leading)
                    }
                    .padding(.bottom, DS.Space.s4)
                }
                if !isFull {
                    ClipHeadwordBlock(
                        headword: cache.targetText,
                        phoneticState: phonetic.state(for: cache.targetText, accent: speechPlayer.accent, isFullSentence: false),
                        dictionaryLookupToken: $dictionaryLookupToken, isPlayingAudio: isPlayingPrompt,
                        isAudioDisabled: !canSpeakPrimary, isAudioUnavailable: canSpeakPrimary && !speechPlayer.isVoiceAvailable,
                        audioLabel: "朗读",
                        audioTooltip: canSpeakPrimary
                            ? ClipsShortcutText.withKey("朗读", ClipsShortcutText.key(for: .replayAudio)) : "无可朗读英文文本",
                        lookupTooltip: ClipsShortcutText.withKey("本地词典查词", lookupKey),
                        phoneticTooltip: ClipsShortcutText.withKey("\(speechPlayer.accent.displayName)音标 · 点击查词", lookupKey),
                        isControlsRevealed: isStageRevealed, actionsPlacement: .trailing,
                        onPlayAudio: { playCurrentAudio(sentence: false, trigger: "button") },
                        onLookupDictionary: { trigger in
                            let controlId = trigger == "ipa_button" ? "clips_headword_ipa_dict" : "clips_headword_dict_icon"
                            observabilityRecorder?.recordClick(
                                controlId: controlId,
                                surface: "clips.sprint",
                                entityType: "study_clip",
                                entityId: "\(clip.id)",
                                meta: ["trigger": trigger, "term": cache.targetText, "skill": clip.skill.rawValue, "mode": activeMode.rawValue]
                            )
                            dictionaryLookupToken &+= 1
                        },
                        extraActions: { EmptyView() }, trailing: { EmptyView() }
                    )
                }
                if isFull || cache.metadata.hasDistinctContextSentence {
                    ClipContextSentenceRow(
                        isFullSentence: isFull,
                        plainSentence: cache.trimmedContextSentence.isEmpty ? cache.targetText : clip.contextSentence,
                        highlightedSentence: cache.highlightedSentence,
                        showsAudioButton: isFull ? canSpeakPrimary : cache.metadata.hasDistinctContextSentence,
                        isPlayingAudio: isPlayingSentence, isAudioDisabled: !canSpeakSentence,
                        isAudioUnavailable: canSpeakSentence && !speechPlayer.isVoiceAvailable,
                        audioTooltip: canSpeakSentence ? "朗读原句" : "无可朗读原句",
                        isAudioRevealed: isStageRevealed, onPlayAudio: { playCurrentAudio(sentence: true, trigger: "button") }
                    )
                    .padding(.top, isFull ? 0 : DS.Space.s6)
                }
                if !cache.trimmedMeaning.isEmpty {
                    ClipsHelpers.proseText(cache.trimmedMeaning, color: DS.Color.ink).textSelection(.enabled).padding(.top, DS.Space.s6)
                }
                if card.isEditingQuickNote || !trimmedNote.isEmpty {
                    revealedNoteArea(clip: clip, trimmedNote: trimmedNote).padding(.top, DS.Space.s6)
                }
                if card.hasJudged, let transition = card.lastTransition {
                    let outcome = outcomeSummary(for: item, transition: transition)
                    let tone = outcome.accented ? DS.Color.accent : DS.Color.inkSecondary
                    HStack(alignment: .center, spacing: DS.Space.s2) {
                        Reicon(outcome.icon, size: .inline, color: tone)
                        Text(outcome.text).font(DS.Font.body).foregroundStyle(tone)
                    }
                    .padding(.top, DS.Space.s6)
                }
                VStack(alignment: .leading, spacing: DS.Space.s2) {
                    revealedActionRow(hasExistingNote: !trimmedNote.isEmpty, isStageRevealed: isStageRevealed)
                    revealedShortcutLegend
                }
                .padding(.top, DS.Space.s6)
            }
        }
    }

    @ViewBuilder
    private func revealedNoteArea(clip: StudyClip, trimmedNote: String) -> some View {
        let cancelKey = ClipsShortcutText.key(for: .cancelOrBack)
        if card.isEditingQuickNote {
            VStack(alignment: .leading, spacing: DS.Space.s2) {
                Text("个人备注").font(DS.Font.body).foregroundStyle(DS.Color.inkSecondary)
                ClipsMultilineNoteEditor(
                    text: $card.quickNoteDraft, placeholder: "记下易混词、同义替换或错因提醒…",
                    lineSpacing: DS.Font.lineSpacingBodyMultiline, minHeight: 48, maxHeight: 120,
                    isFocused: $isQuickNoteFocused, isInteractionEnabled: isActive,
                    onCommitShortcut: { trigger in commitQuickNoteEdit(trigger: trigger.rawValue) },
                    onCancelShortcut: { trigger in closeQuickNoteEditor(restoreDraft: true, trigger: trigger.rawValue) }
                )
                if let noteErr = card.quickNoteError {
                    ClipsHelpers.instrumentedErrorBanner(
                        noteErr,
                        retryControlId: "clips_sprint_note_error_retry",
                        dismissControlId: "clips_sprint_note_error_dismiss",
                        onRetry: {
                            observabilityRecorder?.recordErrorAndRecovery(
                                category: .database, source: "clips_sprint_note", code: "sprint_quick_note",
                                message: noteErr, recovery: .retry
                            )
                            commitQuickNoteEdit(trigger: "retry")
                        },
                        onDismiss: {
                            observabilityRecorder?.recordErrorAndRecovery(
                                category: .database, source: "clips_sprint_note", code: "sprint_quick_note",
                                message: noteErr, recovery: .dismiss
                            )
                            card.quickNoteError = nil
                        }
                    )
                }
                HStack(spacing: DS.Space.s2) {
                    Spacer(minLength: DS.Space.s2)
                    DSTextButton("取消", muted: true, slotHeight: DS.Font.lh20, tooltip: ClipsShortcutText.withKey("取消编辑", cancelKey)) {
                        closeQuickNoteEditor(restoreDraft: true, trigger: "cancel_button")
                    }
                    .obsControlId("clips_sprint_quick_note_cancel")
                    DSTextButton("保存", flushRail: .trailing, slotHeight: DS.Font.lh20, tooltip: "保存备注（⌘↩）") {
                        commitQuickNoteEdit(trigger: "save_button")
                    }
                    .obsControlId("clips_sprint_quick_note_save")
                }
            }
        } else {
            DSPressableButton { beginQuickNoteEdit(initial: clip.note) } label: { isPressed in
                let hovered = card.isQuickNoteRowHovered
                let fill = dsInteractiveFill(isDisabled: false, isPressed: isPressed, isActive: false, isHovered: hovered)
                HStack(alignment: .top, spacing: DS.Space.s2) {
                    ClipsHelpers.proseText(trimmedNote, color: (hovered || isPressed) ? DS.Color.ink : DS.Color.inkSecondary)
                    Reicon(.edit2, size: .body, color: DS.Color.inkSecondary)
                        .frame(width: DS.Space.iconFlushSlotWidth, height: DS.Font.lh20, alignment: .center)
                        .intentReveal(isVisible: hovered || isPressed)
                }
                .dsFlushRailPill(fill: fill, leadingOutset: DS.Space.s2, trailingOutset: DS.Space.s2, verticalOutset: DS.Space.s2)
                .animation(DS.Motion.hoverAnimation(reduceMotion: reduceMotion), value: hovered)
            }
            .obsControlId("clips_sprint_quick_note_edit")
            .dsTrackHover($card.isQuickNoteRowHovered).help("点击编辑备注").accessibilityLabel("编辑备注：\(trimmedNote)")
        }
    }

    private func revealedActionRow(hasExistingNote: Bool, isStageRevealed: Bool) -> some View {
        let missedKey = ClipsShortcutText.key(for: .recallMissed)
        let isLast = currentIndex >= queueItems.count - 1
        return SprintActionRow {
            if !card.isEditingQuickNote && !hasExistingNote {
                DSIconButton(.edit2, label: "添加备注", tooltip: "添加个人备注", layout: .flushSlot, iconSize: .body) {
                    beginQuickNoteEdit(initial: "")
                }
                .obsControlId("clips_sprint_quick_note_add")
                .intentReveal(isVisible: isStageRevealed)
            }
        } trailing: {
            if !card.hasJudged {
                DSSecondaryButton("没想起", tooltip: ClipsShortcutText.withKey("没想起，本轮稍后重练", missedKey)) {
                    judgeAndAdvance(passed: false, isOverride: false, trigger: "button")
                }
                .obsControlId("clips_sprint_missed")
                DSPrimaryButton("记住了", tooltip: ClipsShortcutText.withKey("记住了，记录本次复验", ClipsShortcutText.key(for: .recallPassed))) {
                    judgeAndAdvance(passed: true, isOverride: false, trigger: "button")
                }
                .obsControlId("clips_sprint_passed")
            } else {
                if card.passed {
                    DSSecondaryButton("没想起", tooltip: ClipsShortcutText.withKey("改判为没想起并本轮重练", missedKey)) {
                        judgeAndAdvance(passed: false, isOverride: true, trigger: "override_button")
                    }
                    .obsControlId("clips_sprint_override_missed")
                }
                DSPrimaryButton(
                    isLast ? "完成" : "下一题",
                    tooltip: ClipsShortcutText.withKey(isLast ? "查看本轮总结" : "下一题", ClipsShortcutText.key(for: .confirmOrAdvance)),
                    action: advanceToNextCard
                )
                .obsControlId(isLast ? "clips_sprint_finish" : "clips_sprint_next")
            }
        }
    }

    private var revealedShortcutLegend: some View {
        let missedKey = ClipsShortcutText.key(for: .recallMissed)
        let replayKey = ClipsShortcutText.key(for: .replayAudio)
        let nextLabel = "\(ClipsShortcutText.key(for: .confirmOrAdvance)) \(currentIndex >= queueItems.count - 1 ? "完成" : "下一题")"
        if !card.hasJudged {
            return shortcutLegend(["\(missedKey) 没想起", "\(ClipsShortcutText.key(for: .recallPassed)) 记住了", "\(replayKey) 朗读"])
        }
        return shortcutLegend(card.passed ? [nextLabel, "\(missedKey) 改判重练", "\(replayKey) 朗读"] : [nextLabel, "\(replayKey) 朗读"])
    }

    private var summaryStage: some View {
        let spotPassed = stats.count(.spotPassed), spotTotal = spotPassed + stats.count(.spotDemoted)
        let highCount = stats.count(.settledHigh)
        let subtitle = lastIncludeEarlyCooldown
            ? "提前加练完成，已按间隔规则保留原冷却进度。"
            : (highCount > 0 ? "已优先巩固 \(highCount) 项高频词句。" : "本轮所有词句已完成复验，状态已同步回词句本。")
        return stateStage(
            icon: .tickCircle, iconColor: DS.Color.accent, title: "本轮巩固完成", subtitle: subtitle,
            metrics: [
                stageMetric("完成", "\(stats.count(.settled))", accented: true),
                stageMetric("已掌握", "\(stats.count(.promoted))"),
                spotTotal > 0 ? stageMetric("抽查通过", "\(spotPassed)/\(spotTotal)") : stageMetric("待冷却", "\(stats.count(.coolingDown))"),
            ],
            secondary: SprintStateAction("返回词句", action: exitSprint),
            secondaryControlId: "clips_sprint_back",
            primary: SprintStateAction("再来一轮") { startSprint(includeEarlyCooldown: false) },
            primaryControlId: "clips_sprint_restart"
        )
    }

    private func animate(_ duration: Double = 0.14, _ body: () -> Void) {
        dsWithMotion(reduceMotion: reduceMotion, duration: duration, body)
    }

    private func cancelPendingTasks(load: Bool = true) {
        if load { loadTask?.cancel(); loadTask = nil }
        focusTask?.cancel()
        focusTask = nil
    }

    private func beginActiveCard() {
        syncFocusForCurrentMode()
        autoPlayIfAppropriate()
    }

    private func teardownSprint() {
        isTornDown = true
        sprintSessionGeneration &+= 1
        sprintTracker.detach(reason: "view_disappear")
        cancelPendingTasks()
        ClipsOverlayHelpers.dismissTransientOverlays(speechPlayer: speechPlayer)
    }

    private func resignAnswerFocus() {
        answerFocusGeneration &+= 1
        isAnswerFieldFocused = false
        ClipsOverlayHelpers.clearFirstResponder()
    }

    private func startSprint(includeEarlyCooldown: Bool) {
        syncPendingMutationsIfNeeded()
        speechPlayer.stop()
        (lastIncludeEarlyCooldown, sprintInlineError, phase) = (includeEarlyCooldown, nil, .loading)
        loadGeneration &+= 1
        sprintSessionGeneration &+= 1
        let generation = loadGeneration
        cancelPendingTasks()

        let (db, filter, now) = (databaseManager, navigationFilter, Date())
        loadTask = Task { @MainActor in
            do {
                let payload = try await ClipAsyncWriteQueue.shared.enqueue {
                    let scopeClips = try db.fetchClipsForConsolidation(filter: filter)
                    let built = StudyClipConsolidationEngine.buildSprintQueue(
                        clips: scopeClips, maxCount: StudyClipConsolidationEngine.defaultSprintMaxCount,
                        now: now, includeEarlyCooldown: includeEarlyCooldown
                    )
                    return (queue: built, scopeClipCount: scopeClips.count)
                }
                guard !Task.isCancelled, !isTornDown, generation == loadGeneration else { return }
                let built = payload.queue
                (queueInfo, scopeClipCount, queueItems) = (built, payload.scopeClipCount, built.items)
                (currentIndex, initialUniqueCount, stats) = (0, built.items.count, SprintSessionStats())
                animate(0.16) {
                    if !built.items.isEmpty {
                        phase = .active
                        resetCurrentCardState()
                    } else {
                        cardRenderCache = nil
                        phase = built.coolingDownCount > 0
                            ? .emptyCooldownOnly : (payload.scopeClipCount > 0 ? .emptyAllMastered : .emptyNoClips)
                    }
                }
                let scopeLabel = ClipsHelpers.scopeLabel(for: filter)
                if !built.items.isEmpty {
                    sprintTracker.start(
                        recorder: observabilityRecorder, scope: scopeLabel,
                        initialCount: built.items.count, includeEarlyCooldown: includeEarlyCooldown, isTabActive: isActive
                    )
                    if captureAutoReveal { resignAnswerFocus(); card.isRevealed = true } else { beginActiveCard() }
                } else {
                    let edge: (kind: ObsEdgeStateKind, detail: String) = built.coolingDownCount > 0
                        ? (.zeroPendingReview, "sprint_cooldown_only")
                        : (payload.scopeClipCount > 0 ? (.allGoalsMet, "sprint_all_mastered") : (.emptyDB, "sprint_empty_scope"))
                    observabilityRecorder?.recordScreenImpression(
                        screen: "clips_sprint", tab: "clips", segment: "sprint",
                        extra: ["scope": scopeLabel, "empty": edge.detail]
                    )
                    observabilityRecorder?.recordEdgeState(
                        kind: edge.kind, screen: "clips_sprint", detail: edge.detail,
                        extra: ["scope": scopeLabel, "cooling_down": "\(built.coolingDownCount)"]
                    )
                }
            } catch {
                guard !Task.isCancelled, !isTornDown, generation == loadGeneration else { return }
                (cardRenderCache, phase) = (nil, .loadError(error.localizedDescription))
                observabilityRecorder?.recordErrorAndRecovery(
                    category: .database, source: "clips_sprint", code: "sprint_load_failed", message: error.localizedDescription
                )
                onShowNotice?("巩固队列加载失败：\(error.localizedDescription)", .error)
            }
        }
    }

    private func resetCurrentCardState() {
        presentationStepId &+= 1
        sprintInlineError = nil
        card = CardState(quickNoteDraft: currentItem?.clip.note ?? "")
        cardRenderCache = currentItem.map { .build(from: $0.clip, colorScheme: colorScheme) }
    }

    private func renderCache(for clip: StudyClip) -> SprintCardRenderCache {
        if let existing = cardRenderCache, existing.clipId == clip.id, existing.isDarkMode == (colorScheme == .dark) { return existing }
        return .build(from: clip, colorScheme: colorScheme)
    }

    private func syncFocusForCurrentMode() {
        answerFocusGeneration &+= 1
        cancelPendingTasks(load: false)
        let expectedGen = answerFocusGeneration
        if activeMode.requiresTyping && !card.isRevealed && phase == .active {
            focusTask = Task { @MainActor in
                await Task.yield()
                guard !Task.isCancelled, !isTornDown, answerFocusGeneration == expectedGen,
                      phase == .active, !card.isRevealed, activeMode.requiresTyping, isActive else { return }
                isAnswerFieldFocused = true
            }
        } else {
            isAnswerFieldFocused = false
            if !isQuickNoteFocused { ClipsOverlayHelpers.clearFirstResponder() }
        }
    }

    private func autoPlayIfAppropriate() {
        guard isActive, speechPlayer.isVoiceAvailable, let clip = currentItem?.clip else { return }
        let cache = renderCache(for: clip)
        let isCueLessSentence = activeMode == .sentenceRecall
            && cache.maskedMeaning.isEmpty && cache.maskedNote.isEmpty
            && (cache.metadata.isFullSentence || !cache.metadata.hasUsableClozeContext)
        if activeMode == .audioDictation || isCueLessSentence { playCurrentAudio(sentence: false, trigger: "auto") }
    }

    private func playCurrentAudio(sentence: Bool, trigger: String) {
        guard let clip = displayedClip else { return }
        let cache = renderCache(for: clip)
        if sentence {
            let text = cache.trimmedContextSentence.isEmpty ? cache.speakablePrimaryText : cache.trimmedContextSentence
            let trimmed = text.dsTrimmed
            guard !trimmed.isEmpty, ClipsHelpers.hasSpeakableContent(trimmed) else { return }
            let wasPlaying = speechPlayer.isPlaying(key: "sprint-sentence:\(clip.id)")
            observabilityRecorder?.recordAudioEvent(
                action: .play,
                source: "native",
                skill: "clips_tts",
                barSurface: "clips_sentence_tts",
                entityType: "study_clip",
                entityId: clip.id,
                trackKind: "sentence",
                wasPlaying: wasPlaying,
                trigger: trigger,
                meta: [
                    "text": trimmed,
                    "accent": speechPlayer.accent.rawValue,
                    "surface": "clips.sprint",
                    "mode": activeMode.rawValue,
                ]
            )
            speechPlayer.play(key: "sprint-sentence:\(clip.id)", text: text, isSentence: true)
        } else {
            let trimmed = cache.speakablePrimaryText.dsTrimmed
            if !trimmed.isEmpty, ClipsHelpers.hasSpeakableContent(trimmed) {
                let wasPlaying = speechPlayer.isPlaying(key: "sprint-prompt:\(clip.id)")
                observabilityRecorder?.recordAudioEvent(
                    action: .play,
                    source: "native",
                    skill: "clips_tts",
                    barSurface: "clips_headword_tts",
                    entityType: "study_clip",
                    entityId: clip.id,
                    trackKind: "headword",
                    wasPlaying: wasPlaying,
                    trigger: trigger,
                    meta: [
                        "text": trimmed,
                        "accent": speechPlayer.accent.rawValue,
                        "surface": "clips.sprint",
                        "mode": activeMode.rawValue,
                    ]
                )
            }
            speechPlayer.play(key: "sprint-prompt:\(clip.id)", text: cache.speakablePrimaryText, isSentence: cache.metadata.isFullSentence)
        }
    }

    private func advanceHint() {
        guard phase == .active && !card.isRevealed else { return }
        let next = min(2, card.hintLevel + 1)
        if next != card.hintLevel { animate { card.hintLevel = next } }
    }

    private func revealCard(evaluation: TypedAnswerEvaluation? = nil) {
        resignAnswerFocus()
        animate { (card.typedEvaluation, card.isRevealed) = (evaluation, true) }
    }

    private func submitTypedAnswerIfNonEmpty(trigger: String = "enter") {
        guard phase == .active, !card.isRevealed, activeMode.requiresTyping, let item = currentItem,
              !card.typedInput.dsTrimmed.isEmpty else { return }
        let eval = StudyClipConsolidationEngine.evaluateTypedAnswer(input: card.typedInput, expected: renderCache(for: item.clip).targetText)
        if commitJudgment(for: item, passed: eval.isCorrect, isOverrideFromPass: false, trigger: trigger) { revealCard(evaluation: eval) }
    }

    private func skipTypingAndReveal(trigger: String = "reveal_button") {
        guard phase == .active, !card.isRevealed, let item = currentItem else { return }
        if commitJudgment(for: item, passed: false, isOverrideFromPass: false, trigger: trigger) { revealCard() }
    }

    private func judgeAndAdvance(passed: Bool, isOverride: Bool, trigger: String = "button") {
        guard phase == .active, card.isRevealed, let item = currentItem else { return }
        let eligible = isOverride ? (card.hasJudged && card.passed) : !card.hasJudged
        guard eligible, commitJudgment(for: item, passed: passed, isOverrideFromPass: isOverride, trigger: trigger) else { return }
        advanceToNextCard()
    }

    @discardableResult
    private func commitJudgment(
        for item: SprintQueueItem, passed: Bool, isOverrideFromPass: Bool, trigger: String = "button"
    ) -> Bool {
        let clipId = item.clip.id, hadMissedEarlier = stats.contains(clipId, flag: .missed)
        let now = Date(), sessionGen = sprintSessionGeneration
        let rollback = (
            stepId: presentationStepId, stats: stats, queueItems: queueItems,
            updatedClip: card.updatedClip, hasJudged: card.hasJudged, passed: card.passed, lastTransition: card.lastTransition
        )
        let transition = StudyClipConsolidationEngine.computeRecallTransition(
            clip: item.clip, passed: passed, hadMissedEarlierInSprint: hadMissedEarlier,
            isEarlyCooldownPractice: item.isEarlyCooldownPractice, now: now
        )
        let optimisticClip = ClipsHelpers.updating(
            item.clip, isMastered: transition.isMastered, masteredAt: .some(transition.masteredAt),
            recallStreak: transition.recallStreak, lastRecalledAt: .some(transition.lastRecalledAt)
        )

        (hasUnsyncedMutations, sprintInlineError) = (true, nil)
        (card.updatedClip, card.hasJudged, card.passed, card.lastTransition) = (optimisticClip, true, passed, transition)
        stats.applyJudgment(item: item, transition: transition, optimisticClip: optimisticClip, passed: passed, isOverrideFromPass: isOverrideFromPass)
        if !passed && transition.shouldRequeueInSprint {
            queueItems.insert(
                SprintQueueItem(clip: optimisticClip, isLongTermSpotCheck: false, isEarlyCooldownPractice: false),
                at: min(currentIndex + 4, queueItems.count)
            )
        }

        let (db, modeRaw, currentHintLevel) = (databaseManager, activeMode.rawValue, card.hintLevel)
        let typedInput = card.typedInput
        let targetText = renderCache(for: item.clip).targetText
        if activeMode.requiresTyping || !typedInput.dsTrimmed.isEmpty {
            observabilityRecorder?.recordInputEvent(
                surface: "clips.sprint",
                fieldName: "typed_spelling",
                action: "submit",
                contentText: typedInput,
                previousText: nil,
                entityType: "study_clip",
                entityId: "\(clipId)",
                trigger: trigger,
                outcome: passed ? "passed" : "failed",
                meta: [
                    "target_text": targetText,
                    "mode": modeRaw,
                    "hint_level": "\(currentHintLevel)",
                    "is_override": isOverrideFromPass ? "1" : "0",
                    "streak": "\(transition.recallStreak)",
                ]
            )
        }
        let startedNs = RuntimePerfSampler.monotonicUptimeNanoseconds()
        let actionName = isOverrideFromPass ? "sprint_judgment_override" : "sprint_judgment"
        ClipAsyncWriteQueue.shared.enqueueDetached({
            try db.recordStudyClipRecall(
                id: clipId, passed: passed, hadMissedEarlierInSprint: hadMissedEarlier,
                isEarlyCooldownPractice: item.isEarlyCooldownPractice, now: now
            )
        }, onComplete: { result in
            let elapsedMs = ClipsHelpers.elapsedMs(since: startedNs)
            if case .success(let persisted) = result {
                sprintTracker.recordJudgment(passed: passed, settledCount: stats.count(.settled), promotedCount: stats.count(.promoted))
                observabilityRecorder?.recordOptimisticUpdate(
                    action: actionName, entityType: "clip", entityId: "\(persisted.clip.id)", outcome: .committed,
                    durationMs: elapsedMs, extra: ["passed": passed ? "1" : "0", "mode": modeRaw]
                )
                observabilityRecorder?.recordUIEvent(
                    type: .clipRecall, entityType: "clip", entityId: "\(persisted.clip.id)",
                    meta: [
                        "clip_id": "\(persisted.clip.id)", "passed": passed ? "1" : "0",
                        "mode": modeRaw, "hint_level": "\(currentHintLevel)",
                        "is_override": isOverrideFromPass ? "1" : "0", "is_spot_check": item.isLongTermSpotCheck ? "1" : "0",
                        "is_early_cooldown": item.isEarlyCooldownPractice ? "1" : "0",
                        "promoted": persisted.transition.newlyPromotedToMastered ? "1" : "0",
                        "demoted": persisted.transition.demotedFromMastered ? "1" : "0",
                    ]
                )
            } else if case .failure(let error) = result {
                observabilityRecorder?.recordOptimisticUpdate(
                    action: actionName, entityType: "clip", entityId: "\(clipId)", outcome: .rolledBack,
                    durationMs: elapsedMs, errorCategory: .database, errorMessage: error.localizedDescription
                )
                observabilityRecorder?.recordErrorAndRecovery(
                    category: .optimisticRollback, source: "clips_sprint", code: actionName,
                    message: error.localizedDescription, recovery: .rollback
                )
            }
            guard !isTornDown, sprintSessionGeneration == sessionGen else { return }
            switch result {
            case .success(let persisted):
                if presentationStepId == rollback.stepId, card.updatedClip?.id == persisted.clip.id {
                    (card.updatedClip, card.lastTransition) = (persisted.clip, persisted.transition)
                }
            case .failure(let error):
                stats.restoreMembership(for: clipId, from: rollback.stats)
                let msg: String
                if phase == .active && presentationStepId == rollback.stepId {
                    queueItems = rollback.queueItems
                    (card.updatedClip, card.hasJudged, card.passed, card.lastTransition) = (
                        rollback.updatedClip, rollback.hasJudged, rollback.passed, rollback.lastTransition
                    )
                    msg = "进度保存失败，已恢复本题状态：\(error.localizedDescription)"
                } else {
                    if currentIndex + 1 < queueItems.count {
                        let suffix = queueItems[(currentIndex + 1)...].filter { $0.clip.id != clipId }
                        queueItems.replaceSubrange((currentIndex + 1)..., with: suffix)
                    }
                    let reinsertIdx = min(currentIndex + 1, queueItems.count)
                    queueItems.insert(item, at: reinsertIdx)
                    if phase == .summary {
                        (currentIndex, phase) = (reinsertIdx, .active)
                        resetCurrentCardState()
                        beginActiveCard()
                    }
                    msg = "进度保存失败，已放回本轮重练"
                }
                sprintInlineError = msg
                onShowNotice?(msg, .error)
            }
        })
        return true
    }

    private func advanceToNextCard() {
        guard phase == .active else { return }
        if card.isEditingQuickNote { commitQuickNoteEdit(trigger: "advance") }
        ClipsOverlayHelpers.dismissTransientOverlays(speechPlayer: speechPlayer)
        let next = currentIndex + 1
        if next < queueItems.count {
            animate(0.16) { currentIndex = next; resetCurrentCardState() }
            beginActiveCard()
        } else {
            sprintTracker.end(reason: "completed")
            observabilityRecorder?.recordFunnelTransition(
                from: .clipSprint, to: .clipSprint, trigger: "sprint_completed",
                entityId: ClipsHelpers.scopeLabel(for: navigationFilter),
                extra: ["settled": "\(stats.count(.settled))", "promoted": "\(stats.count(.promoted))"]
            )
            syncPendingMutationsIfNeeded()
            animate(0.16) { phase = .summary }
        }
    }

    private func exitSprint() {
        if card.isEditingQuickNote { commitQuickNoteEdit(trigger: "exit") }
        observabilityRecorder?.recordFunnelTransition(
            from: .clipSprint, to: .clips, trigger: phase == .summary ? "completed_exit" : "user_exit",
            entityId: ClipsHelpers.scopeLabel(for: navigationFilter)
        )
        sprintTracker.end(reason: "user_exit")
        teardownSprint()
        syncPendingMutationsIfNeeded()
        onExit()
    }

    private func syncPendingMutationsIfNeeded() {
        guard hasUnsyncedMutations else { return }
        hasUnsyncedMutations = false
        onSyncMutations()
    }

    private func beginQuickNoteEdit(initial: String) {
        (card.isQuickNoteRowHovered, card.quickNoteDraft, card.quickNoteError) = (false, initial, nil)
        animate { card.isEditingQuickNote = true }
        isQuickNoteFocused = true
    }

    private func closeQuickNoteEditor(restoreDraft: Bool = false, trigger: String = "close") {
        if restoreDraft {
            let cancelledDraft = card.quickNoteDraft
            if let clip = displayedClip {
                let persisted = clip.note
                observabilityRecorder?.recordInputEvent(
                    surface: "clips.sprint",
                    fieldName: "clip_note",
                    action: "cancel",
                    contentText: cancelledDraft,
                    previousText: persisted,
                    entityType: "study_clip",
                    entityId: "\(clip.id)",
                    trigger: trigger,
                    meta: [
                        "had_changes": cancelledDraft.dsTrimmed != persisted.dsTrimmed ? "1" : "0",
                        "selected_text": clip.selectedText,
                    ]
                )
            }
            card.quickNoteDraft = displayedClip?.note ?? ""
        }
        (card.quickNoteError, isQuickNoteFocused) = (nil, false)
        ClipsOverlayHelpers.clearFirstResponder()
        animate { card.isEditingQuickNote = false }
    }

    private func commitQuickNoteEdit(trigger: String = "save_button") {
        let trimmed = card.quickNoteDraft.dsTrimmed
        guard let clip = displayedClip, trimmed != clip.note.dsTrimmed else { closeQuickNoteEditor(); return }
        let previousClip = clip
        let previousNote = clip.note
        applyClipUpdateInSprint(ClipsHelpers.updating(clip, note: trimmed))
        hasUnsyncedMutations = true
        closeQuickNoteEditor()

        let (db, clipId, sessionGen, activeScheme) = (databaseManager, clip.id, sprintSessionGeneration, colorScheme)
        let startedNs = RuntimePerfSampler.monotonicUptimeNanoseconds()
        ClipAsyncWriteQueue.shared.enqueueDetached({ try db.updateStudyClipNote(id: clipId, note: trimmed) }, onComplete: { result in
            let elapsedMs = ClipsHelpers.elapsedMs(since: startedNs)
            switch result {
            case .success(let saved):
                observabilityRecorder?.recordOptimisticUpdate(
                    action: "sprint_quick_note", entityType: "clip", entityId: "\(clipId)",
                    outcome: .committed, durationMs: elapsedMs, extra: ["trigger": trigger]
                )
                observabilityRecorder?.recordInputEvent(
                    surface: "clips.sprint",
                    fieldName: "clip_note",
                    action: "save",
                    contentText: saved.note,
                    previousText: previousNote,
                    entityType: "study_clip",
                    entityId: "\(clipId)",
                    trigger: trigger,
                    outcome: "committed",
                    meta: ["selected_text": saved.selectedText]
                )
                guard !isTornDown, sprintSessionGeneration == sessionGen else { return }
                applyClipUpdateInSprint(saved, colorSchemeOverride: activeScheme)
            case .failure(let error):
                observabilityRecorder?.recordOptimisticUpdate(
                    action: "sprint_quick_note", entityType: "clip", entityId: "\(clipId)", outcome: .rolledBack,
                    durationMs: elapsedMs, errorCategory: .database, errorMessage: error.localizedDescription
                )
                observabilityRecorder?.recordErrorAndRecovery(
                    category: .optimisticRollback, source: "clips_sprint_note", code: "sprint_quick_note",
                    message: error.localizedDescription, recovery: .rollback
                )
                observabilityRecorder?.recordInputEvent(
                    surface: "clips.sprint",
                    fieldName: "clip_note",
                    action: "save",
                    contentText: trimmed,
                    previousText: previousNote,
                    entityType: "study_clip",
                    entityId: "\(clipId)",
                    trigger: trigger,
                    outcome: "failed",
                    meta: ["selected_text": previousClip.selectedText]
                )
                guard !isTornDown, sprintSessionGeneration == sessionGen else { return }
                applyClipUpdateInSprint(previousClip, colorSchemeOverride: activeScheme)
                let msg = "备注保存失败：\(error.localizedDescription)"
                if displayedClip?.id == clipId {
                    (card.quickNoteDraft, card.quickNoteError, card.isEditingQuickNote) = (trimmed, msg, true)
                }
                onShowNotice?(msg, .error)
            }
        })
    }

    private func applyClipUpdateInSprint(_ updated: StudyClip, colorSchemeOverride: ColorScheme? = nil) {
        if card.updatedClip?.id == updated.id || currentItem?.clip.id == updated.id {
            card.updatedClip = updated
            cardRenderCache = .build(from: updated, colorScheme: colorSchemeOverride ?? colorScheme)
        }
        for idx in queueItems.indices where queueItems[idx].clip.id == updated.id {
            let ex = queueItems[idx]
            queueItems[idx] = SprintQueueItem(
                clip: updated, isLongTermSpotCheck: ex.isLongTermSpotCheck, isEarlyCooldownPractice: ex.isEarlyCooldownPractice
            )
        }
    }

    private func sprintShortcutMeta(extra: [String: String] = [:]) -> [String: String]? {
        var meta = extra
        if let clip = displayedClip {
            meta["clip_id"] = "\(clip.id)"
            meta["skill"] = clip.skill.rawValue
            meta["mode"] = activeMode.rawValue
        }
        return meta.isEmpty ? nil : meta
    }

    @MainActor
    private func handleSprintKeyDown(_ event: NSEvent, _ isTextInputFocused: Bool) -> Bool {
        guard DesktopMenuManager.shared.activePanelWindows.isEmpty else { return false }
        let prefs = WorkbenchPreferencesStore.shared
        let mods = event.modifierFlags.intersection([.command, .option, .control, .shift])
        let isReturn = (event.keyCode == 36 || event.keyCode == 76)

        if card.isEditingQuickNote {
            if isQuickNoteFocused && WindowKeyDownMonitor.hasMarkedText(in: event.window) { return false }
            if prefs.matchesCancel(event, isTextInputFocused: isQuickNoteFocused || isTextInputFocused) {
                return ClipsHelpers.consume {
                    WindowKeyDownMonitor.recordHandledShortcut(
                        actionId: "sprint_quick_note_cancel", surface: "clips.sprint", event: event,
                        meta: sprintShortcutMeta()
                    )
                    closeQuickNoteEditor(restoreDraft: true, trigger: "cancel")
                }
            }
            if isReturn && mods == .command {
                return ClipsHelpers.consume {
                    WindowKeyDownMonitor.recordHandledShortcut(
                        actionId: "sprint_quick_note_commit", surface: "clips.sprint", event: event,
                        meta: sprintShortcutMeta()
                    )
                    commitQuickNoteEdit(trigger: "cmd_return")
                }
            }
            return false
        }
        if phase != .active {
            guard prefs.matchesCancel(event, isTextInputFocused: isTextInputFocused) else { return false }
            return ClipsHelpers.consume {
                WindowKeyDownMonitor.recordHandledShortcut(
                    actionId: "sprint_exit", surface: "clips.sprint", event: event,
                    meta: ["scope": ClipsHelpers.scopeLabel(for: navigationFilter)]
                )
                exitSprint()
            }
        }
        let isTypingPrompt = !card.isRevealed && activeMode.requiresTyping
        if isTypingPrompt && isTextInputFocused && WindowKeyDownMonitor.hasMarkedText(in: event.window) { return false }
        if prefs.matchesCancel(event, isTextInputFocused: isTextInputFocused) {
            return ClipsHelpers.consume {
                WindowKeyDownMonitor.recordHandledShortcut(
                    actionId: "sprint_exit", surface: "clips.sprint", event: event,
                    meta: sprintShortcutMeta()
                )
                exitSprint()
            }
        }
        if prefs.matchesReplayAudio(event, isTextInputFocused: isTypingPrompt && isTextInputFocused) {
            return ClipsHelpers.consume {
                WindowKeyDownMonitor.recordHandledShortcut(
                    actionId: "sprint_replay_audio", surface: "clips.sprint", event: event,
                    meta: sprintShortcutMeta()
                )
                playCurrentAudio(sentence: false, trigger: "hotkey")
            }
        }
        if isTypingPrompt {
            if prefs.matchesShowHint(event, isTextInputFocused: isTextInputFocused) {
                return ClipsHelpers.consume {
                    WindowKeyDownMonitor.recordHandledShortcut(
                        actionId: "sprint_show_hint", surface: "clips.sprint", event: event,
                        meta: sprintShortcutMeta()
                    )
                    advanceHint()
                }
            }
            if prefs.matchesRevealAnswer(event, isTypingPrompt: true) {
                return ClipsHelpers.consume {
                    WindowKeyDownMonitor.recordHandledShortcut(
                        actionId: "sprint_skip_reveal", surface: "clips.sprint", event: event,
                        meta: sprintShortcutMeta()
                    )
                    skipTypingAndReveal(trigger: "reveal_hotkey")
                }
            }
            let isFocused = isAnswerFieldFocused || isTextInputFocused
            let usesDefaultReturn = prefs.binding(for: .confirmOrAdvance) == WorkbenchShortcutAction.confirmOrAdvance.defaultBinding
            if prefs.matchesConfirmOrAdvance(event, isTextInputFocused: isFocused), !isFocused || !usesDefaultReturn {
                return ClipsHelpers.consume {
                    let hasInput = !card.typedInput.dsTrimmed.isEmpty
                    WindowKeyDownMonitor.recordHandledShortcut(
                        actionId: hasInput ? "sprint_submit_typing" : "sprint_focus_typing",
                        surface: "clips.sprint", event: event, meta: sprintShortcutMeta()
                    )
                    if hasInput { submitTypedAnswerIfNonEmpty(trigger: "hotkey") } else { isAnswerFieldFocused = true }
                }
            }
            return false
        }
        if !card.isRevealed {
            if prefs.matchesRevealAnswer(event, isTypingPrompt: false) {
                return ClipsHelpers.consume {
                    WindowKeyDownMonitor.recordHandledShortcut(
                        actionId: "sprint_reveal", surface: "clips.sprint", event: event,
                        meta: sprintShortcutMeta()
                    )
                    revealCard()
                }
            }
            if prefs.matchesShowHint(event, isTextInputFocused: false) {
                return ClipsHelpers.consume {
                    WindowKeyDownMonitor.recordHandledShortcut(
                        actionId: "sprint_show_hint", surface: "clips.sprint", event: event,
                        meta: sprintShortcutMeta()
                    )
                    advanceHint()
                }
            }
            return false
        }
        if !isTextInputFocused, let clip = displayedClip {
            let cache = renderCache(for: clip)
            let meta = cache.metadata
            if prefs.matchesReplaySentence(event), meta.isFullSentence || meta.hasDistinctContextSentence {
                return ClipsHelpers.consume {
                    WindowKeyDownMonitor.recordHandledShortcut(
                        actionId: "sprint_replay_sentence", surface: "clips.sprint", event: event,
                        meta: sprintShortcutMeta()
                    )
                    playCurrentAudio(sentence: true, trigger: "hotkey")
                }
            }
            if prefs.matches(.lookupDictionary, event: event), !meta.isFullSentence {
                return ClipsHelpers.consume {
                    WindowKeyDownMonitor.recordHandledShortcut(
                        actionId: "lookup_dictionary", surface: "clips.sprint", event: event,
                        meta: sprintShortcutMeta(extra: ["trigger": "hotkey_d", "term": cache.targetText])
                    )
                    dictionaryLookupToken &+= 1
                }
            }
            if prefs.matches(.editNote, event: event) {
                return ClipsHelpers.consume {
                    WindowKeyDownMonitor.recordHandledShortcut(
                        actionId: "sprint_edit_note", surface: "clips.sprint", event: event,
                        meta: sprintShortcutMeta()
                    )
                    beginQuickNoteEdit(initial: clip.note)
                }
            }
        }
        if !card.hasJudged {
            if prefs.matches(.recallMissed, event: event) {
                return ClipsHelpers.consume {
                    WindowKeyDownMonitor.recordHandledShortcut(
                        actionId: "sprint_recall_missed", surface: "clips.sprint", event: event,
                        meta: sprintShortcutMeta()
                    )
                    judgeAndAdvance(passed: false, isOverride: false, trigger: "hotkey")
                }
            }
            if prefs.matches(.recallPassed, event: event) {
                return ClipsHelpers.consume {
                    WindowKeyDownMonitor.recordHandledShortcut(
                        actionId: "sprint_recall_passed", surface: "clips.sprint", event: event,
                        meta: sprintShortcutMeta()
                    )
                    judgeAndAdvance(passed: true, isOverride: false, trigger: "hotkey")
                }
            }
            return false
        }
        if prefs.matchesConfirmOrAdvance(event, isTextInputFocused: false) || prefs.matchesSecondarySpaceAdvance(event, in: .clipsSprint) {
            return ClipsHelpers.consume {
                WindowKeyDownMonitor.recordHandledShortcut(
                    actionId: "sprint_advance", surface: "clips.sprint", event: event,
                    meta: sprintShortcutMeta()
                )
                advanceToNextCard()
            }
        }
        if card.passed && prefs.matches(.recallMissed, event: event) {
            return ClipsHelpers.consume {
                WindowKeyDownMonitor.recordHandledShortcut(
                    actionId: "sprint_override_missed", surface: "clips.sprint", event: event,
                    meta: sprintShortcutMeta()
                )
                judgeAndAdvance(passed: false, isOverride: true, trigger: "override_hotkey")
            }
        }
        return false
    }
}

private struct SprintCardRenderCache {
    let clipId: Int64
    let isDarkMode: Bool
    let metadata: PreparedClipConsolidationMetadata
    let targetText, trimmedContextSentence, trimmedMeaning, maskedMeaning, maskedNote, speakablePrimaryText: String
    let clozeByLevel: [AttributedString]
    let progressiveHints: [String]
    let highlightedSentence: AttributedString

    func clozeAttributed(forHintLevel level: Int) -> AttributedString { clozeByLevel[min(max(level, 0), clozeByLevel.count - 1)] }
    func progressiveHint(forLevel level: Int) -> String { progressiveHints[level >= 2 ? 1 : 0] }

    static func build(from clip: StudyClip, colorScheme: ColorScheme = .light) -> SprintCardRenderCache {
        let metadata = ClipPreparedMetadataCache.shared.metadata(for: clip)
        let targetText = ClipsHelpers.headword(for: clip, metadata: metadata)
        let trimmedMeaning = clip.meaning.dsTrimmed
        let hints = [1, 2].map { StudyClipConsolidationEngine.progressiveHint(for: targetText, level: $0) }
        let blank0 = String(repeating: "_", count: min(max(metadata.cloze.blankLength, 4), 12))
        let highlighted = (!metadata.isFullSentence && metadata.hasDistinctContextSentence)
            ? ClipContextHighlighter.highlightedSentence(for: clip, colorScheme: colorScheme, metadata: metadata) : AttributedString()
        let baseAttrs = AttributeContainer([.font: DS.Font.reading, .foregroundColor: DS.Color.ink])
        let before = AttributedString(metadata.cloze.before, attributes: baseAttrs)
        let after = AttributedString(metadata.cloze.after, attributes: baseAttrs)
        let lead = (!metadata.cloze.before.isEmpty && !(metadata.cloze.before.last?.isWhitespace ?? false)) ? " " : ""
        let trail = (!metadata.cloze.after.isEmpty && !(metadata.cloze.after.first?.isWhitespace ?? false)) ? " " : ""
        let clozeByLevel = ([blank0] + hints).map { inner -> AttributedString in
            var blank = AttributedString("\(lead)\(inner)\(trail)")
            blank.font = DS.Font.readingStrong
            blank.foregroundColor = DS.Color.accent
            DS.TextMark.saved.apply(to: &blank)
            return before + blank + after
        }
        return SprintCardRenderCache(
            clipId: clip.id, isDarkMode: colorScheme == .dark, metadata: metadata, targetText: targetText,
            trimmedContextSentence: clip.contextSentence.dsTrimmed, trimmedMeaning: trimmedMeaning,
            maskedMeaning: StudyClipConsolidationEngine.maskSpoiler(in: trimmedMeaning, target: targetText),
            maskedNote: StudyClipConsolidationEngine.maskSpoiler(in: clip.note.dsTrimmed, target: targetText),
            speakablePrimaryText: ClipsHelpers.speakablePrimaryText(for: clip, metadata: metadata),
            clozeByLevel: clozeByLevel, progressiveHints: hints, highlightedSentence: highlighted
        )
    }
}
