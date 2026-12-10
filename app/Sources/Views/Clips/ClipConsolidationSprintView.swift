import AppKit
import IELTSData
import SwiftUI

/// Distraction-free Focus Consolidation Sprint (§4.5) implementing the A+C 3-tier cooldown + 21-day spot-check cadence.
struct ClipConsolidationSprintView: View {
    let databaseManager: DatabaseManager
    let navigationFilter: ClipNavigationFilter
    let scopeDisplayName: String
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
            static let settled = Self(rawValue: 1 << 0)
            static let settledHigh = Self(rawValue: 1 << 1)
            static let missed = Self(rawValue: 1 << 2)
            static let promoted = Self(rawValue: 1 << 3)
            static let cooldown1 = Self(rawValue: 1 << 4)
            static let cooldown2 = Self(rawValue: 1 << 5)
            static let spotPassed = Self(rawValue: 1 << 6)
            static let spotDemoted = Self(rawValue: 1 << 7)
            static let passMask: Self = [.settled, .settledHigh, .promoted, .cooldown1, .cooldown2, .spotPassed]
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
                    flags.subtract([.cooldown1, .cooldown2])
                    flags.insert(.promoted)
                } else if item.isLongTermSpotCheck {
                    flags.insert(.spotPassed)
                } else if !transition.keptCooldownUnchanged && optimisticClip.recallStreak >= 1 {
                    flags.subtract([.cooldown1, .cooldown2])
                    flags.insert(optimisticClip.recallStreak >= 2 ? .cooldown2 : .cooldown1)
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
        var typedInput = ""
        var hintLevel = 0
        var isRevealed = false
        var hasJudged = false
        var passed = false
        var typedEvaluation: TypedAnswerEvaluation?
        var updatedClip: StudyClip?
        var isEditingQuickNote = false
        var quickNoteDraft = ""
        var isQuickNoteRowHovered = false
    }

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.colorScheme) private var colorScheme
    @AppStorage("ielts.workbench.clips.sprintModePreference") private var modePreferenceRaw = ConsolidationModePreference.smart.rawValue
    @AppStorage("ielts.workbench.clips.sprintMuted") private var isMuted = false

    @State private var phase: SprintPhase = .loading
    @State private var queueInfo = ConsolidationSprintQueue(items: [], coolingDownCount: 0, earliestNextReadyDays: nil)
    @State private var scopeClipCount = 0
    @State private var queueItems: [SprintQueueItem] = []
    @State private var currentIndex = 0
    @State private var presentationStepId = 0
    @State private var initialUniqueCount = 0
    @State private var loadGeneration: UInt64 = 0
    @State private var sprintSessionGeneration: UInt64 = 0
    @State private var loadTask: Task<Void, Never>?
    @State private var focusTask: Task<Void, Never>?
    @State private var isTornDown = false
    @State private var lastIncludeEarlyCooldown = false
    @State private var hasUnsyncedMutations = false
    @State private var cardRenderCache: SprintCardRenderCache?
    @State private var resolvedPhonetic: PhoneticFormatter.ParsedPronunciation?
    @State private var resolvedPhoneticKey = ""
    @State private var stats = SprintSessionStats()
    @State private var card = CardState()
    @State private var dictionaryLookupToken = 0
    @State private var isSettingsMenuOpen = false
    @State private var isAudioPromptHovered = false
    @FocusState private var isAnswerFieldFocused: Bool
    @State private var answerFocusGeneration: UInt64 = 0
    @State private var isQuickNoteFocused = false

    private var modePreference: ConsolidationModePreference { ConsolidationModePreference(rawValue: modePreferenceRaw) ?? .smart }
    private var currentItem: SprintQueueItem? {
        (phase == .active && queueItems.indices.contains(currentIndex)) ? queueItems[currentIndex] : nil
    }
    private var displayedClip: StudyClip? { card.updatedClip ?? currentItem?.clip }
    private var activeMode: ConsolidationMode {
        currentItem.map { StudyClipConsolidationEngine.resolveMode(for: $0.clip, preference: modePreference, isMuted: isMuted) }
            ?? .sentenceRecall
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

    var body: some View {
        VStack(spacing: 0) {
            sprintToolbar
            ZStack { phaseContent }
                .animation(reduceMotion ? nil : .easeOut(duration: 0.16), value: phase)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .background(DS.Color.canvas)
        }
        .background(DS.Color.canvas)
        .background(
            WindowKeyDownMonitor(isActive: isActive) { event in
                MainActor.assumeIsolated { handleSprintKeyDown(event, WindowKeyDownMonitor.isTextInputFocused(in: event.window)) }
            }
            .frame(width: 0, height: 0)
        )
        .task(id: currentPhoneticLookupKey) {
            guard !currentPhoneticLookupKey.isEmpty, let clip = displayedClip else {
                resolvedPhonetic = nil
                resolvedPhoneticKey = ""
                return
            }
            let fetched = await LocalDictionaryPhonetics.shared.resolvePronunciation(
                for: renderCache(for: clip).targetText, preferredAccent: speechPlayer.accent
            )
            guard !Task.isCancelled else { return }
            resolvedPhonetic = fetched
            resolvedPhoneticKey = currentPhoneticLookupKey
        }
        .onChange(of: colorScheme) { _, next in if let clip = displayedClip { cardRenderCache = .build(from: clip, colorScheme: next) } }
        .onAppear {
            isTornDown = false
            startSprint(includeEarlyCooldown: false)
        }
        .onDisappear { teardownSprint() }
        .onChange(of: isActive) { _, active in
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
        .onChange(of: isMuted) { _, muted in
            if muted { speechPlayer.stop() }
            if phase == .active && !card.isRevealed { syncFocusForCurrentMode() }
        }
        .onChange(of: modePreferenceRaw) { _, _ in if phase == .active && !card.isRevealed { beginActiveCard() } }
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

    @ViewBuilder
    private var phaseContent: some View {
        switch phase {
        case .loading:
            DSLoadingState().transition(.opacity)
        case .loadError(let message):
            let trimmed = ClipsHelpers.trimmed(message)
            unifiedStateStage(
                title: "加载失败", subtitle: trimmed.isEmpty ? nil : trimmed, metrics: [],
                secondary: ("词句", exitSprint), primary: ("重试", { startSprint(includeEarlyCooldown: lastIncludeEarlyCooldown) })
            )
        case .emptyNoClips:
            unifiedStateStage(title: "暂无词句", metrics: [], secondary: ("词句", exitSprint))
        case .emptyAllMastered:
            unifiedStateStage(
                title: "已全部掌握",
                metrics: [
                    stageMetric("待巩固", "0"), stageMetric("已掌握", "\(scopeClipCount)", accented: true),
                    stageMetric("远期抽查", "\(StudyClipConsolidationEngine.longTermSpotCheckDays) 天"),
                ],
                primary: ("词句", exitSprint)
            )
        case .emptyCooldownOnly:
            unifiedStateStage(
                title: "冷却中",
                metrics: [
                    stageMetric("待巩固", "0"), stageMetric("冷却中", "\(queueInfo.coolingDownCount)"),
                    stageMetric("下次复验", "\(queueInfo.earliestNextReadyDays ?? 1) 天", accented: true),
                ],
                secondary: ("词句", exitSprint), primary: ("提前加练", { startSprint(includeEarlyCooldown: true) })
            )
        case .active:
            activeStageCanvas.transition(.opacity)
        case .summary:
            summaryStage
        }
    }

    // MARK: - 56pt Toolbar & Active Stage

    private var sprintToolbar: some View {
        let queueCue = queueInfo.highPriorityCount > 0 ? "高频优先 \(queueInfo.highPriorityCount) 题" : "按权重优先"
        return IntentRevealContainer(isSelectedOrActive: isSettingsMenuOpen) { isToolbarRevealed in
            DSPageToolbar(progress: (phase == .active || phase == .summary) ? .determinate(progressFraction) : .none) {
                DSTextButton("词句", icon: .arrowLeft5, flushRail: .leading, tooltip: "返回词句 Esc", action: exitSprint)
            } center: {
                if (phase == .active || phase == .summary) && initialUniqueCount > 0 {
                    Text("\(phase == .summary ? initialUniqueCount : progressStepNumber) / \(initialUniqueCount)")
                        .font(DS.Font.bodyStrongTabular)
                        .foregroundStyle(DS.Color.ink)
                }
            } trailing: {
                HStack(alignment: .center, spacing: DS.Space.s3) {
                    DesktopMenuIconButton(
                        .more, label: "冲刺设置", layout: .flushSlot, iconSize: .body,
                        debugId: "clips-sprint-settings-menu", alignment: .trailing, tooltip: "设置",
                        onOpenChanged: { isSettingsMenuOpen = $0 }
                    ) {
                        [
                            .group(id: "m7:mode-group", items: [
                                .submenu(
                                    id: "m7:mode", title: "模式", trailingText: modePreference.displayName,
                                    children: ConsolidationModePreference.allCases.map { pref in
                                        .item(id: "m7:mode:\(pref.rawValue)", title: pref.displayName, isSelected: modePreference == pref) {
                                            modePreferenceRaw = pref.rawValue
                                        }
                                    }
                                ),
                            ]),
                            ClipsScopeMenuBuilder.accentMenuGroup(prefix: "m7", currentAccent: speechPlayer.accent) {
                                speechPlayer.accent = $0
                            },
                            .group(id: "m7:mute-group", items: [.toggle(id: "m7:mute", title: "静音", isOn: isMuted) { isMuted.toggle() }]),
                        ]
                    }
                    .intentReveal(isVisible: isToolbarRevealed)
                    if phase == .active && initialUniqueCount > 0 {
                        Text(queueCue).font(DS.Font.bodyTabular).foregroundStyle(DS.Color.inkSecondary)
                            .lineLimit(1).fixedSize().accessibilityLabel(queueCue)
                    }
                }
            }
        }
    }

    private var activeStageCanvas: some View {
        GeometryReader { geo in
            ScrollView(.vertical) {
                VStack(alignment: .leading, spacing: 0) {
                    if currentItem != nil, let clip = displayedClip {
                        let cache = renderCache(for: clip)
                        Group {
                            if card.isRevealed { revealedStageBody(clip: clip, cache: cache).transition(.opacity) }
                            else { promptingStageBody(clip: clip, cache: cache).transition(.opacity) }
                        }
                        .id(presentationStepId)
                    }
                }
                .frame(maxWidth: DS.Layout.sprintStageMaxWidth, alignment: .leading)
                .padding(.horizontal, DS.Space.s9)
                .padding(.vertical, DS.Space.s12)
                .frame(maxWidth: .infinity, minHeight: geo.size.height, alignment: .center)
            }
        }
    }

    private func priorityChip(for clip: StudyClip) -> some View {
        DSChip(clip.priority.displayName, tone: ClipsHelpers.chipTone(for: clip.priority))
            .accessibilityElement(children: .ignore)
            .accessibilityLabel("当前词句权重 \(clip.priority.displayName)")
    }

    private func proseText(
        _ text: String, font: Font = DS.Font.body, color: Color = DS.Color.inkSecondary,
        lineSpacing: CGFloat = DS.Font.lineSpacingBodyMultiline
    ) -> some View {
        Text(text).font(font).foregroundStyle(color).lineSpacing(lineSpacing)
            .fixedSize(horizontal: false, vertical: true).frame(maxWidth: .infinity, alignment: .leading)
    }

    // MARK: - Phase A: Prompting Body

    private func promptingStageBody(clip: StudyClip, cache: SprintCardRenderCache) -> some View {
        let isPlaying = speechPlayer.isPlaying(key: "sprint-prompt:\(clip.id)")
        let hasCues = !cache.maskedMeaning.isEmpty || !cache.maskedNote.isEmpty

        return IntentRevealContainer(isSelectedOrActive: isAnswerFieldFocused || isPlaying) { isStageRevealed in
            VStack(alignment: .leading, spacing: DS.Space.s6) {
                priorityChip(for: clip)
                switch activeMode {
                case .audioDictation:
                    circularAudioPromptButton(isPlaying: isPlaying)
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
                    if hasCues { cueLinesView(cache: cache, emphasizePrimary: true) }
                    else { circularAudioPromptButton(isPlaying: isPlaying) }
                    if card.hintLevel >= 1 { progressiveHintView(cache: cache) }
                }
                if activeMode.requiresTyping {
                    DSInputField(
                        text: $card.typedInput, placeholder: "输入拼写", size: .large,
                        showsFocusRing: true, onSubmit: submitTypedAnswerIfNonEmpty
                    )
                    .focused($isAnswerFieldFocused)
                }
                promptingActionRow(isPlaying: isPlaying, isRevealed: isStageRevealed)
            }
        }
    }

    @ViewBuilder
    private func secondaryIPAHint(for targetText: String) -> some View {
        if card.hintLevel >= 2, let ipa = cachedOrResolvedIPA(for: targetText)?.ipa {
            Text(ipa).font(DS.Font.body).foregroundStyle(DS.Color.inkSecondary)
        }
    }

    private func circularAudioPromptButton(isPlaying: Bool) -> some View {
        let shape = RoundedRectangle(cornerRadius: DS.Radius.r24, style: .continuous)
        return DSPressableButton(scalesOnPress: true, action: { playCurrentAudio(sentence: false) }) { isPressed in
            let baseFill: Color = (!isMuted && (isAudioPromptHovered || isPressed)) ? DS.Color.fillPressed : DS.Color.fillSelected
            let pressFill: Color = (!isMuted && isPressed) ? DS.Color.fillHover : .clear
            Reicon(.volumeHigh, color: isPlaying ? DS.Color.accent : DS.Color.ink)
                .frame(width: 48, height: 48)
                .background(shape.fill(baseFill).overlay(shape.fill(pressFill)))
                .contentShape(shape)
                .dsHoverOpacity(isDisabled: isMuted, isHovered: isAudioPromptHovered, reduceMotion: reduceMotion)
        }
        .disabled(isMuted)
        .dsTrackHover($isAudioPromptHovered)
        .help(activeMode.requiresTyping ? "重播 ⌘R" : "重播 R")
        .accessibilityLabel(isPlaying ? "正在播放发音" : "播放发音")
    }

    private func clozeSentencePrompt(cache: SprintCardRenderCache) -> some View {
        Text(cache.clozeAttributed(forHintLevel: card.hintLevel))
            .lineSpacing(DS.Font.lineSpacingReading)
            .fixedSize(horizontal: false, vertical: true)
            .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func cueLinesView(cache: SprintCardRenderCache, emphasizePrimary: Bool) -> some View {
        let primary = !cache.maskedMeaning.isEmpty ? cache.maskedMeaning : cache.maskedNote
        let secondary = (!cache.maskedMeaning.isEmpty && !cache.maskedNote.isEmpty) ? cache.maskedNote : ""
        return VStack(alignment: .leading, spacing: DS.Space.s2) {
            if !primary.isEmpty {
                proseText(
                    primary, font: emphasizePrimary ? DS.Font.reading : DS.Font.body,
                    color: emphasizePrimary ? DS.Color.ink : DS.Color.inkSecondary,
                    lineSpacing: emphasizePrimary ? DS.Font.lineSpacingReading : DS.Font.lineSpacingBodyMultiline
                )
            }
            if !secondary.isEmpty { proseText(secondary) }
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

    private func promptingActionRow(isPlaying: Bool, isRevealed: Bool) -> some View {
        let hasTyped = !ClipsHelpers.trimmed(card.typedInput).isEmpty
        return HStack(alignment: .center, spacing: DS.Space.s2) {
            HStack(alignment: .center, spacing: DS.Space.iconSlotClusterSpacing) {
                DSIconButton(
                    .lampOn, label: "提示", tooltip: activeMode.requiresTyping ? "提示 Tab" : "提示 H",
                    layout: .compactSlot, iconSize: .body, action: advanceHint
                )
                DSIconButton(
                    .volumeHigh, label: "朗读", tooltip: activeMode.requiresTyping ? "朗读 ⌘R" : "朗读 R",
                    layout: .compactSlot, iconSize: .body, isAccented: isPlaying, isDisabled: isMuted
                ) { playCurrentAudio(sentence: false) }
            }
            .intentReveal(isVisible: isRevealed)
            Spacer(minLength: DS.Space.s4)
            DSPrimaryButton(
                "揭晓", tooltip: activeMode.requiresTyping ? (hasTyped ? "校验 Enter" : "揭晓 ⌥Space") : "揭晓 Space"
            ) {
                if activeMode.requiresTyping {
                    if hasTyped { submitTypedAnswerIfNonEmpty() } else { skipTypingAndReveal() }
                } else if phase == .active && !card.isRevealed {
                    revealCard()
                }
            }
        }
    }

    // MARK: - Phase B: Revealed Stage Body

    private func revealedStageBody(clip: StudyClip, cache: SprintCardRenderCache) -> some View {
        let isFull = cache.metadata.isFullSentence
        let trimmedNote = ClipsHelpers.trimmed(clip.note)
        let isPlayingPrompt = speechPlayer.isPlaying(key: "sprint-prompt:\(clip.id)")
        let isPlayingSentence = speechPlayer.isPlaying(key: "sprint-sentence:\(clip.id)")
        return IntentRevealContainer(
            isSelectedOrActive: isPlayingPrompt || isPlayingSentence || card.isEditingQuickNote
        ) { isStageRevealed in
            VStack(alignment: .leading, spacing: 0) {
                priorityChip(for: clip).padding(.bottom, DS.Space.s4)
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
                        headword: cache.targetText, phoneticIPA: cachedOrResolvedIPA(for: cache.targetText)?.ipa,
                        dictionaryLookupToken: $dictionaryLookupToken, isPlayingAudio: isPlayingPrompt,
                        isAudioDisabled: isMuted, audioLabel: "朗读", audioTooltip: "朗读 R", lookupTooltip: "查词",
                        isControlsRevealed: isStageRevealed, actionsPlacement: .trailing,
                        onPlayAudio: { playCurrentAudio(sentence: false) },
                        extraActions: { EmptyView() }, trailing: { EmptyView() }
                    )
                }
                if isFull || cache.metadata.hasDistinctContextSentence {
                    ClipContextSentenceRow(
                        isFullSentence: isFull,
                        plainSentence: cache.trimmedContextSentence.isEmpty ? cache.targetText : clip.contextSentence,
                        highlightedSentence: cache.highlightedSentence,
                        showsAudioButton: isFull ? !cache.speakablePrimaryText.isEmpty : cache.metadata.hasDistinctContextSentence,
                        isPlayingAudio: isPlayingSentence, isAudioDisabled: isMuted,
                        isAudioRevealed: isStageRevealed, onPlayAudio: { playCurrentAudio(sentence: true) }
                    )
                    .padding(.top, isFull ? 0 : DS.Space.s6)
                }
                if !cache.trimmedMeaning.isEmpty {
                    proseText(cache.trimmedMeaning).textSelection(.enabled).padding(.top, DS.Space.s6)
                }
                if card.isEditingQuickNote || !trimmedNote.isEmpty {
                    revealedNoteArea(clip: clip, trimmedNote: trimmedNote).padding(.top, DS.Space.s6)
                }
                revealedActionRow(hasExistingNote: !trimmedNote.isEmpty, isStageRevealed: isStageRevealed).padding(.top, DS.Space.s9)
            }
        }
    }

    @ViewBuilder
    private func revealedNoteArea(clip: StudyClip, trimmedNote: String) -> some View {
        if card.isEditingQuickNote {
            VStack(alignment: .leading, spacing: DS.Space.s2) {
                ClipsMultilineNoteEditor(
                    text: $card.quickNoteDraft, placeholder: "备注", lineSpacing: DS.Font.lineSpacingBodyMultiline,
                    minHeight: 48, maxHeight: 120, isFocused: $isQuickNoteFocused, isInteractionEnabled: isActive,
                    onCommitShortcut: { _ = commitQuickNoteEdit() },
                    onCancelShortcut: { closeQuickNoteEditor(restoreDraft: true) }
                )
                HStack(spacing: DS.Space.s2) {
                    Spacer(minLength: DS.Space.s2)
                    DSTextButton("取消", muted: true, slotHeight: DS.Font.lh20, tooltip: "取消 Esc") {
                        closeQuickNoteEditor(restoreDraft: true)
                    }
                    DSTextButton("保存", flushRail: .trailing, slotHeight: DS.Font.lh20, tooltip: "保存 ⌘↩") {
                        _ = commitQuickNoteEdit()
                    }
                }
            }
        } else {
            DSPressableButton { beginQuickNoteEdit(initial: clip.note) } label: { isPressed in
                let hovered = card.isQuickNoteRowHovered
                let fill = dsInteractiveFill(isDisabled: false, isPressed: isPressed, isActive: false, isHovered: hovered)
                HStack(alignment: .top, spacing: DS.Space.s2) {
                    proseText(trimmedNote, color: (hovered || isPressed) ? DS.Color.ink : DS.Color.inkSecondary)
                    Reicon(.edit2, size: .body, color: DS.Color.inkSecondary)
                        .frame(width: DS.Space.iconFlushSlotWidth, height: DS.Font.lh20, alignment: .center)
                        .intentReveal(isVisible: hovered || isPressed)
                }
                .dsFlushRailPill(fill: fill, leadingOutset: DS.Space.s2, trailingOutset: DS.Space.s2, verticalOutset: DS.Space.s2)
                .animation(DS.Motion.hoverAnimation(reduceMotion: reduceMotion), value: hovered)
            }
            .dsTrackHover($card.isQuickNoteRowHovered)
            .help("编辑备注")
            .accessibilityLabel("编辑备注：\(trimmedNote)")
        }
    }

    private func revealedActionRow(hasExistingNote: Bool, isStageRevealed: Bool) -> some View {
        HStack(alignment: .center, spacing: DS.Space.s3) {
            if !card.isEditingQuickNote && !hasExistingNote {
                DSIconButton(.edit2, label: "备注", tooltip: "备注", layout: .flushSlot, iconSize: .body) {
                    beginQuickNoteEdit(initial: "")
                }
                .intentReveal(isVisible: isStageRevealed)
            }
            Spacer(minLength: DS.Space.s4)
            if !card.hasJudged {
                DSSecondaryButton("没想起", tooltip: "没想起 1") { judgeAndAdvance(passed: false, isOverride: false) }
                DSPrimaryButton("记住了", tooltip: "记住了 2") { judgeAndAdvance(passed: true, isOverride: false) }
            } else {
                if card.passed {
                    DSSecondaryButton("没想起", tooltip: "本轮重练 1") { judgeAndAdvance(passed: false, isOverride: true) }
                }
                DSPrimaryButton(currentIndex >= queueItems.count - 1 ? "完成" : "下一题", tooltip: "下一题 Enter", action: advanceToNextCard)
            }
        }
    }

    // MARK: - Unified Centered Non-Active & Summary Stages

    private func stageMetric(_ label: String, _ value: String, accented: Bool = false) -> DSMetricColumn {
        DSMetricColumn(label: label, value: value, valueTone: accented ? DS.Color.accent : DS.Color.ink, alignment: .center)
    }

    private func unifiedStateStage(
        title: String, subtitle: String? = nil, metrics: [DSMetricColumn],
        secondary: (String, () -> Void)? = nil, primary: (String, () -> Void)? = nil
    ) -> some View {
        VStack(alignment: .center, spacing: DS.Space.s9) {
            VStack(alignment: .center, spacing: DS.Space.s2) {
                Text(title).font(DS.Font.title).foregroundStyle(DS.Color.ink)
                if let subtitle, !subtitle.isEmpty {
                    Text(subtitle).font(DS.Font.body).foregroundStyle(DS.Color.inkSecondary)
                        .multilineTextAlignment(.center).lineLimit(2).truncationMode(.tail)
                }
            }
            if !metrics.isEmpty {
                HStack(spacing: DS.Space.s12) { ForEach(Array(metrics.enumerated()), id: \.offset) { _, m in m } }
            }
            HStack(spacing: DS.Space.s3) {
                if let secondary { DSSecondaryButton(secondary.0, action: secondary.1) }
                if let primary { DSPrimaryButton(primary.0, action: primary.1) }
            }
        }
        .frame(maxWidth: DS.Layout.sprintStageMaxWidth)
        .padding(DS.Space.s12)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .center)
        .transition(.opacity)
    }

    private var summaryStage: some View {
        let spotPassed = stats.count(.spotPassed)
        let spotTotal = spotPassed + stats.count(.spotDemoted)
        let highCount = stats.count(.settledHigh)
        return unifiedStateStage(
            title: "本轮完成", subtitle: highCount > 0 ? "已优先巩固 \(highCount) 项高频词句" : nil,
            metrics: [
                stageMetric("完成", "\(stats.count(.settled))", accented: true),
                stageMetric("已掌握", "\(stats.count(.promoted))"),
                spotTotal > 0
                    ? stageMetric("抽查通过", "\(spotPassed)/\(spotTotal)")
                    : stageMetric("待冷却", "\(stats.count(.cooldown1) + stats.count(.cooldown2))"),
            ],
            secondary: ("词句", exitSprint), primary: ("再来一轮", { startSprint(includeEarlyCooldown: false) })
        )
    }

    // MARK: - Sprint Lifecycle & State Transitions

    private func animate(_ duration: Double = 0.14, _ body: () -> Void) {
        if reduceMotion { body() } else { withAnimation(.easeOut(duration: duration), body) }
    }

    private func cancelPendingTasks(load: Bool = true) {
        if load {
            loadTask?.cancel()
            loadTask = nil
        }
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
        lastIncludeEarlyCooldown = includeEarlyCooldown
        loadGeneration &+= 1
        sprintSessionGeneration &+= 1
        let generation = loadGeneration
        cancelPendingTasks()
        phase = .loading

        let db = databaseManager
        let filter = navigationFilter
        let now = Date()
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
                queueInfo = built
                scopeClipCount = payload.scopeClipCount
                queueItems = built.items
                currentIndex = 0
                initialUniqueCount = built.items.count
                stats = SprintSessionStats()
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
                if !built.items.isEmpty {
                    if captureAutoReveal {
                        resignAnswerFocus()
                        card.isRevealed = true
                    } else {
                        beginActiveCard()
                    }
                }
            } catch {
                guard !Task.isCancelled, !isTornDown, generation == loadGeneration else { return }
                cardRenderCache = nil
                phase = .loadError(error.localizedDescription)
                onShowNotice?("巩固队列加载失败：\(error.localizedDescription)", .error)
            }
        }
    }

    private func resetCurrentCardState() {
        presentationStepId &+= 1
        card = CardState(quickNoteDraft: currentItem?.clip.note ?? "")
        cardRenderCache = currentItem.map { .build(from: $0.clip, colorScheme: colorScheme) }
    }

    private func renderCache(for clip: StudyClip) -> SprintCardRenderCache {
        if let existing = cardRenderCache, existing.clipId == clip.id, existing.isDarkMode == (colorScheme == .dark) { return existing }
        return .build(from: clip, colorScheme: colorScheme)
    }

    private func syncFocusForCurrentMode() {
        answerFocusGeneration &+= 1
        focusTask?.cancel()
        focusTask = nil
        let expectedGen = answerFocusGeneration
        if activeMode.requiresTyping && !card.isRevealed && phase == .active {
            focusTask = Task { @MainActor in
                await Task.yield()
                guard !Task.isCancelled, !isTornDown, answerFocusGeneration == expectedGen,
                      phase == .active, !card.isRevealed, activeMode.requiresTyping, isActive
                else { return }
                isAnswerFieldFocused = true
            }
        } else {
            isAnswerFieldFocused = false
            if !isQuickNoteFocused { ClipsOverlayHelpers.clearFirstResponder() }
        }
    }

    private func autoPlayIfAppropriate() {
        guard !isMuted, isActive, let clip = currentItem?.clip else { return }
        let isCueLessSentence = activeMode == .sentenceRecall
            && ClipsHelpers.trimmed(clip.meaning).isEmpty && ClipsHelpers.trimmed(clip.note).isEmpty
        if activeMode == .audioDictation || isCueLessSentence { playCurrentAudio(sentence: false) }
    }

    private func playCurrentAudio(sentence: Bool) {
        guard !isMuted, let clip = displayedClip else { return }
        let cache = renderCache(for: clip)
        if sentence {
            let text = cache.trimmedContextSentence.isEmpty ? cache.speakablePrimaryText : cache.trimmedContextSentence
            if !text.isEmpty { speechPlayer.play(key: "sprint-sentence:\(clip.id)", text: text, isSentence: true) }
        } else {
            speechPlayer.play(
                key: "sprint-prompt:\(clip.id)", text: cache.speakablePrimaryText, isSentence: cache.metadata.isFullSentence
            )
        }
    }

    private func advanceHint() {
        guard phase == .active && !card.isRevealed else { return }
        let next = min(2, card.hintLevel + 1)
        if next != card.hintLevel { animate { card.hintLevel = next } }
    }

    private func revealCard(evaluation: TypedAnswerEvaluation? = nil) {
        resignAnswerFocus()
        animate {
            card.typedEvaluation = evaluation
            card.isRevealed = true
        }
    }

    private func submitTypedAnswerIfNonEmpty() {
        guard phase == .active, !card.isRevealed, activeMode.requiresTyping, let item = currentItem,
              !ClipsHelpers.trimmed(card.typedInput).isEmpty
        else { return }
        let eval = StudyClipConsolidationEngine.evaluateTypedAnswer(
            input: card.typedInput, expected: renderCache(for: item.clip).targetText
        )
        if commitJudgment(for: item, passed: eval.isCorrect, isOverrideFromPass: false) { revealCard(evaluation: eval) }
    }

    private func skipTypingAndReveal() {
        guard phase == .active, !card.isRevealed, let item = currentItem else { return }
        if commitJudgment(for: item, passed: false, isOverrideFromPass: false) { revealCard() }
    }

    private func judgeAndAdvance(passed: Bool, isOverride: Bool) {
        guard phase == .active, card.isRevealed, let item = currentItem else { return }
        let eligible = isOverride ? (card.hasJudged && card.passed) : !card.hasJudged
        guard eligible, commitJudgment(for: item, passed: passed, isOverrideFromPass: isOverride) else { return }
        advanceToNextCard()
    }

    /// Applies recall transition optimistically on `MainActor` and persists FIFO on `ClipAsyncWriteQueue`.
    @discardableResult
    private func commitJudgment(for item: SprintQueueItem, passed: Bool, isOverrideFromPass: Bool) -> Bool {
        let clipId = item.clip.id
        let hadMissedEarlier = stats.contains(clipId, flag: .missed)
        let now = Date()
        let sessionGen = sprintSessionGeneration
        let rollback = (
            stepId: presentationStepId, stats: stats, queueItems: queueItems,
            updatedClip: card.updatedClip, hasJudged: card.hasJudged, passed: card.passed
        )
        let transition = StudyClipConsolidationEngine.computeRecallTransition(
            clip: item.clip, passed: passed, hadMissedEarlierInSprint: hadMissedEarlier,
            isEarlyCooldownPractice: item.isEarlyCooldownPractice, now: now
        )
        let optimisticClip = ClipsHelpers.updating(
            item.clip, isMastered: transition.isMastered, masteredAt: .some(transition.masteredAt),
            recallStreak: transition.recallStreak, lastRecalledAt: .some(transition.lastRecalledAt)
        )

        hasUnsyncedMutations = true
        card.updatedClip = optimisticClip
        card.hasJudged = true
        card.passed = passed
        stats.applyJudgment(
            item: item, transition: transition, optimisticClip: optimisticClip,
            passed: passed, isOverrideFromPass: isOverrideFromPass
        )
        if !passed && transition.shouldRequeueInSprint {
            queueItems.insert(
                SprintQueueItem(clip: optimisticClip, isLongTermSpotCheck: false, isEarlyCooldownPractice: false),
                at: min(currentIndex + 4, queueItems.count)
            )
        }

        let db = databaseManager
        let modeRaw = activeMode.rawValue
        let currentHintLevel = card.hintLevel
        ClipAsyncWriteQueue.shared.enqueueDetached({
            try db.recordStudyClipRecall(
                id: clipId, passed: passed, hadMissedEarlierInSprint: hadMissedEarlier,
                isEarlyCooldownPractice: item.isEarlyCooldownPractice, now: now
            )
        }, onComplete: { result in
            if case .success(let persisted) = result {
                observabilityRecorder?.recordUIEvent(
                    type: .clipRecall, entityType: "clip", entityId: "\(persisted.clip.id)",
                    meta: [
                        "clip_id": "\(persisted.clip.id)", "passed": passed ? "1" : "0",
                        "mode": modeRaw, "hint_level": "\(currentHintLevel)",
                        "is_override": isOverrideFromPass ? "1" : "0",
                        "is_spot_check": item.isLongTermSpotCheck ? "1" : "0",
                        "is_early_cooldown": item.isEarlyCooldownPractice ? "1" : "0",
                        "promoted": persisted.transition.newlyPromotedToMastered ? "1" : "0",
                        "demoted": persisted.transition.demotedFromMastered ? "1" : "0",
                    ]
                )
            }
            guard !isTornDown, sprintSessionGeneration == sessionGen else { return }
            switch result {
            case .success(let persisted):
                if presentationStepId == rollback.stepId, card.updatedClip?.id == persisted.clip.id {
                    card.updatedClip = persisted.clip
                }
            case .failure(let error):
                stats.restoreMembership(for: clipId, from: rollback.stats)
                if phase == .active && presentationStepId == rollback.stepId {
                    queueItems = rollback.queueItems
                    card.updatedClip = rollback.updatedClip
                    card.hasJudged = rollback.hasJudged
                    card.passed = rollback.passed
                    onShowNotice?("进度保存失败：\(error.localizedDescription)", .error)
                } else {
                    if currentIndex + 1 < queueItems.count {
                        let suffix = queueItems[(currentIndex + 1)...].filter { $0.clip.id != clipId }
                        queueItems.replaceSubrange((currentIndex + 1)..., with: suffix)
                    }
                    let reinsertIdx = min(currentIndex + 1, queueItems.count)
                    queueItems.insert(item, at: reinsertIdx)
                    if phase == .summary {
                        currentIndex = reinsertIdx
                        phase = .active
                        resetCurrentCardState()
                        beginActiveCard()
                    }
                    onShowNotice?("进度保存失败，已放回本轮重练", .error)
                }
            }
        })
        return true
    }

    private func advanceToNextCard() {
        guard phase == .active else { return }
        if card.isEditingQuickNote { guard commitQuickNoteEdit() else { return } }
        ClipsOverlayHelpers.dismissTransientOverlays(speechPlayer: speechPlayer)
        let next = currentIndex + 1
        if next < queueItems.count {
            animate(0.16) {
                currentIndex = next
                resetCurrentCardState()
            }
            beginActiveCard()
        } else {
            syncPendingMutationsIfNeeded()
            animate(0.16) { phase = .summary }
        }
    }

    private func exitSprint() {
        if card.isEditingQuickNote { _ = commitQuickNoteEdit() }
        teardownSprint()
        syncPendingMutationsIfNeeded()
        onExit()
    }

    private func syncPendingMutationsIfNeeded() {
        guard hasUnsyncedMutations else { return }
        hasUnsyncedMutations = false
        onSyncMutations()
    }

    // MARK: - Inline Quick Note & Pronunciation Helpers

    private func beginQuickNoteEdit(initial: String) {
        card.isQuickNoteRowHovered = false
        card.quickNoteDraft = initial
        animate { card.isEditingQuickNote = true }
        isQuickNoteFocused = true
    }

    private func closeQuickNoteEditor(restoreDraft: Bool = false) {
        if restoreDraft { card.quickNoteDraft = displayedClip?.note ?? "" }
        isQuickNoteFocused = false
        ClipsOverlayHelpers.clearFirstResponder()
        animate { card.isEditingQuickNote = false }
    }

    @discardableResult
    private func commitQuickNoteEdit() -> Bool {
        let trimmed = ClipsHelpers.trimmed(card.quickNoteDraft)
        guard let clip = displayedClip, trimmed != ClipsHelpers.trimmed(clip.note) else {
            closeQuickNoteEditor()
            return true
        }
        let previousClip = clip
        applyClipUpdateInSprint(ClipsHelpers.updating(clip, note: trimmed))
        hasUnsyncedMutations = true
        closeQuickNoteEditor()

        let db = databaseManager
        let clipId = clip.id
        let sessionGen = sprintSessionGeneration
        let activeScheme = colorScheme
        ClipAsyncWriteQueue.shared.enqueueDetached({
            try db.updateStudyClipNote(id: clipId, note: trimmed)
        }, onComplete: { result in
            guard !isTornDown, sprintSessionGeneration == sessionGen else { return }
            switch result {
            case .success(let saved):
                applyClipUpdateInSprint(saved, colorSchemeOverride: activeScheme)
            case .failure(let error):
                applyClipUpdateInSprint(previousClip, colorSchemeOverride: activeScheme)
                if displayedClip?.id == clipId {
                    card.quickNoteDraft = trimmed
                    card.isEditingQuickNote = true
                }
                onShowNotice?("备注保存失败：\(error.localizedDescription)", .error)
            }
        })
        return true
    }

    private func applyClipUpdateInSprint(_ updated: StudyClip, colorSchemeOverride: ColorScheme? = nil) {
        if card.updatedClip?.id == updated.id || currentItem?.clip.id == updated.id {
            card.updatedClip = updated
            cardRenderCache = .build(from: updated, colorScheme: colorSchemeOverride ?? colorScheme)
        }
        for idx in queueItems.indices where queueItems[idx].clip.id == updated.id {
            let existing = queueItems[idx]
            queueItems[idx] = SprintQueueItem(
                clip: updated, isLongTermSpotCheck: existing.isLongTermSpotCheck,
                isEarlyCooldownPractice: existing.isEarlyCooldownPractice
            )
        }
    }

    private func cachedOrResolvedIPA(for term: String) -> PhoneticFormatter.ParsedPronunciation? {
        LocalDictionaryPhonetics.shared.cachedOrResolved(
            for: term, accent: speechPlayer.accent, resolvedKey: resolvedPhoneticKey, resolved: resolvedPhonetic
        )
    }

    // MARK: - Strict Keyboard Shortcut Separation

    @MainActor
    private func handleSprintKeyDown(_ event: NSEvent, _ isTextInputFocused: Bool) -> Bool {
        guard DesktopMenuManager.shared.activePanelWindows.isEmpty else { return false }
        let mods = event.modifierFlags.intersection([.command, .option, .control, .shift])
        let key = event.charactersIgnoringModifiers?.lowercased() ?? ""
        let isReturn = (event.keyCode == 36 || event.keyCode == 76)
        let isEsc = (event.keyCode == 53 && mods.isEmpty)
        func consume(_ action: () -> Void) -> Bool {
            action()
            return true
        }

        if card.isEditingQuickNote {
            if isQuickNoteFocused && WindowKeyDownMonitor.hasMarkedText(in: event.window) { return false }
            if isEsc { return consume { closeQuickNoteEditor(restoreDraft: true) } }
            return (isReturn && mods == .command) ? consume { _ = commitQuickNoteEdit() } : false
        }
        if phase != .active { return isEsc ? consume(exitSprint) : false }
        let isTypingPrompt = !card.isRevealed && activeMode.requiresTyping
        if isTypingPrompt && isTextInputFocused && WindowKeyDownMonitor.hasMarkedText(in: event.window) { return false }
        if isEsc { return consume(exitSprint) }
        if mods == .command && key == "r" { return consume { playCurrentAudio(sentence: false) } }

        if isTypingPrompt {
            if event.keyCode == 48 && mods.isEmpty { return consume(advanceHint) }
            if event.keyCode == 49 && mods == .option { return consume(skipTypingAndReveal) }
            if !(isAnswerFieldFocused || isTextInputFocused), isReturn && mods.isEmpty {
                return consume {
                    if !ClipsHelpers.trimmed(card.typedInput).isEmpty { submitTypedAnswerIfNonEmpty() }
                    else { isAnswerFieldFocused = true }
                }
            }
            return false
        }

        guard mods.isEmpty else { return false }
        if key == "r" { return consume { playCurrentAudio(sentence: false) } }
        if !card.isRevealed {
            if event.keyCode == 49 { return consume { revealCard() } }
            return key == "h" ? consume(advanceHint) : false
        }
        if !card.hasJudged {
            return (key == "1" || key == "2") ? consume { judgeAndAdvance(passed: key == "2", isOverride: false) } : false
        }
        if event.keyCode == 49 || isReturn { return consume(advanceToNextCard) }
        return (key == "1" && card.passed) ? consume { judgeAndAdvance(passed: false, isOverride: true) } : false
    }
}

// MARK: - Precomputed Sprint Card Display Cache

private struct SprintCardRenderCache {
    let clipId: Int64
    let isDarkMode: Bool
    let metadata: PreparedClipConsolidationMetadata
    let targetText: String
    let trimmedContextSentence: String
    let trimmedMeaning: String
    let maskedMeaning: String
    let maskedNote: String
    let clozeByLevel: [AttributedString]
    let progressiveHints: [String]
    let highlightedSentence: AttributedString
    let speakablePrimaryText: String

    func clozeAttributed(forHintLevel level: Int) -> AttributedString {
        clozeByLevel[min(max(level, 0), clozeByLevel.count - 1)]
    }

    func progressiveHint(forLevel level: Int) -> String { progressiveHints[level >= 2 ? 1 : 0] }

    static func build(from clip: StudyClip, colorScheme: ColorScheme = .light) -> SprintCardRenderCache {
        let metadata = StudyClipConsolidationEngine.prepareMetadata(for: clip)
        let trimmedContext = ClipsHelpers.trimmed(clip.contextSentence)
        let targetText = ClipsHelpers.headword(for: clip, metadata: metadata)
        let trimmedMeaning = ClipsHelpers.trimmed(clip.meaning)
        let hints = [1, 2].map { StudyClipConsolidationEngine.progressiveHint(for: targetText, level: $0) }
        let blank0 = String(repeating: "_", count: min(max(metadata.cloze.blankLength, 4), 12))
        let highlighted: AttributedString = metadata.isFullSentence
            ? AttributedString(trimmedContext.isEmpty ? targetText : clip.contextSentence)
            : (metadata.hasDistinctContextSentence
                ? ClipContextHighlighter.highlightedSentence(for: clip, colorScheme: colorScheme, metadata: metadata)
                : AttributedString())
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
            trimmedContextSentence: trimmedContext, trimmedMeaning: trimmedMeaning,
            maskedMeaning: StudyClipConsolidationEngine.maskSpoiler(in: trimmedMeaning, target: targetText),
            maskedNote: StudyClipConsolidationEngine.maskSpoiler(in: ClipsHelpers.trimmed(clip.note), target: targetText),
            clozeByLevel: clozeByLevel, progressiveHints: hints, highlightedSentence: highlighted,
            speakablePrimaryText: ClipsHelpers.speakablePrimaryText(for: clip, metadata: metadata)
        )
    }
}
