import AppKit
import IELTSData
import SwiftUI

@MainActor
final class ClipNoteFlushCoordinator {
    private(set) var activeClipId: Int64?
    private(set) var draftNote = "", lastPersistedNote = "", lastEnqueuedNote = ""
    private(set) var lastSaveError: String?
    private var failedDraftsByClipId: [Int64: (draft: String, error: String)] = [:]
    var suppressNextFlush = false

    func syncActive(clipId: Int64?, draft: String, lastPersisted: String, error: String? = nil) {
        (activeClipId, draftNote, lastPersistedNote) = (clipId, draft, lastPersisted)
        (lastEnqueuedNote, lastSaveError, suppressNextFlush) = (lastPersisted.dsTrimmed, error, false)
    }

    func load(clip: StudyClip) -> (draft: String, error: String?) {
        let failed = failedDraftsByClipId[clip.id]
        let draft = failed?.draft ?? clip.note
        syncActive(clipId: clip.id, draft: draft, lastPersisted: clip.note, error: failed?.error)
        return (draft, failed?.error)
    }

    func updateDraft(_ note: String, for clipId: Int64?) {
        guard let clipId, activeClipId == clipId else { return }
        draftNote = note
        if let existing = failedDraftsByClipId[clipId] { failedDraftsByClipId[clipId] = (note, existing.error) }
    }

    func markEnqueued(_ note: String, for clipId: Int64) {
        if activeClipId == clipId { lastEnqueuedNote = note.dsTrimmed }
    }

    func markPersisted(_ note: String, for clipId: Int64) {
        failedDraftsByClipId.removeValue(forKey: clipId)
        guard activeClipId == clipId else { return }
        (lastPersistedNote, lastEnqueuedNote, lastSaveError) = (note, note.dsTrimmed, nil)
    }

    func recordSaveFailure(_ errorMessage: String, for clipId: Int64, draftOverride: String? = nil) {
        let kept = draftOverride ?? (activeClipId == clipId ? draftNote : "")
        failedDraftsByClipId[clipId] = (kept, errorMessage)
        if activeClipId == clipId { (draftNote, lastEnqueuedNote, lastSaveError) = (kept, lastPersistedNote.dsTrimmed, errorMessage) }
    }

    func clearFailedDraft(for clipId: Int64?) {
        guard let clipId else { return }
        failedDraftsByClipId.removeValue(forKey: clipId)
        if activeClipId == clipId { lastSaveError = nil }
    }

    func pendingSaveIfNeeded(markEnqueued shouldMark: Bool = false) -> (clipId: Int64, note: String)? {
        guard !suppressNextFlush, let clipId = activeClipId else { return nil }
        let trimmed = draftNote.dsTrimmed
        guard trimmed != lastEnqueuedNote else { return nil }
        if shouldMark { lastEnqueuedNote = trimmed }
        return (clipId, trimmed)
    }

    func resolveFlush(draft: String, for clipId: Int64?, force: Bool) -> (note: String?, clearError: Bool) {
        guard let clipId, !suppressNextFlush else { return (nil, false) }
        let trimmedNew = draft.dsTrimmed, trimmedPersisted = lastPersistedNote.dsTrimmed
        guard trimmedNew != (force ? trimmedPersisted : lastEnqueuedNote) else {
            if trimmedNew == trimmedPersisted { clearFailedDraft(for: clipId) }
            return (nil, !force)
        }
        markEnqueued(trimmedNew, for: clipId)
        return (trimmedNew, true)
    }

    func clear(ifMatching clipId: Int64?, discardFailedDraft: Bool = true) {
        if discardFailedDraft {
            if let clipId { failedDraftsByClipId.removeValue(forKey: clipId) } else { failedDraftsByClipId.removeAll() }
        }
        if clipId == nil || activeClipId == clipId { syncActive(clipId: nil, draft: "", lastPersisted: "") }
    }
}

final class ClipPreparedMetadataCache: @unchecked Sendable {
    static let shared = ClipPreparedMetadataCache()
    private let cache = BoundedValueCache<ClipTextKey, PreparedClipConsolidationMetadata>(countLimit: 64, registerMemoryPurge: false)
    private init() { ViewsMemoryCacheRegistry.shared.registerPurgeHandler { [weak self] in self?.cache.removeAll() } }

    func metadata(for clip: StudyClip) -> PreparedClipConsolidationMetadata {
        cache.getOrInsert(ClipTextKey(clip)) { StudyClipConsolidationEngine.prepareMetadata(for: clip) }
    }
}

struct ClipDetailPaneView: View, Equatable {
    private enum NoteSaveStatus: Equatable { case idle, unsaved, saving, saved }

    let clip: StudyClip
    let speechAccent: ClipSpeechAccent
    let isActive, isPlayingTerm, isPlayingSentence, isVoiceAvailable, forceHeaderReveal: Bool
    @ObservedObject var detailCommands: ClipsDetailCommandBox
    let noteFlusher: ClipNoteFlushCoordinator
    let onPlayTerm: (String, Bool) -> Void
    let onPlaySentence: (String) -> Void
    let onSaveNote: (_ clipId: Int64, _ note: String, _ isDetached: Bool, _ trigger: ClipNoteActionTrigger) -> Void
    var onCancelNote: ((_ clipId: Int64, _ draftText: String, _ persistedNote: String, _ trigger: ClipNoteActionTrigger) -> Void)? = nil
    var onNoteErrorRecovery: ((_ recovery: ObsRecoveryAction, _ message: String) -> Void)? = nil
    let onUpdatePriority: (_ clip: StudyClip, _ priority: StudyClipPriority, _ trigger: String) -> Void
    let onMarkMastered: (_ clip: StudyClip, _ trigger: String) -> Void
    let onResetProgress: (_ clip: StudyClip, _ trigger: String) -> Void
    let onRequestDelete: (_ clip: StudyClip, _ trigger: String) -> Void

    static func == (lhs: ClipDetailPaneView, rhs: ClipDetailPaneView) -> Bool {
        lhs.clip == rhs.clip && lhs.speechAccent == rhs.speechAccent && lhs.isActive == rhs.isActive
            && lhs.isPlayingTerm == rhs.isPlayingTerm && lhs.isPlayingSentence == rhs.isPlayingSentence
            && lhs.isVoiceAvailable == rhs.isVoiceAvailable && lhs.forceHeaderReveal == rhs.forceHeaderReveal
            && lhs.detailCommands === rhs.detailCommands && lhs.noteFlusher === rhs.noteFlusher
    }

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.observabilityRecorder) private var envRecorder
    @State private var loadedClipId: Int64?
    @State private var draftNote = ""
    @State private var suppressNextBlurSave = false
    @State private var noteSaveError: String?
    @State private var noteSaveStatus: NoteSaveStatus = .idle
    @State private var noteDebounceTask: Task<Void, Never>?
    @State private var savedClearTask: Task<Void, Never>?
    @State private var phonetic = ClipResolvedPhonetic()
    @State private var dictionaryLookupToken = 0
    @State private var isMoreMenuOpen = false
    @State private var isNoteFocused = false

    private static let topScrollAnchorId = "clips-detail-top-anchor"
    private var trimmedContextSentence: String { clip.contextSentence.dsTrimmed }
    private var trimmedMeaning: String { clip.meaning.dsTrimmed }
    private var readiness: ClipConsolidationReadiness { ClipConsolidationReadiness.evaluate(for: clip) }
    private var originText: String { ClipsHelpers.originDisplayText(for: clip) }
    private var termAudioLabel: String { isPlayingTerm ? "停止朗读" : "朗读" }
    private var lookupTooltip: String { ClipsShortcutText.withKey("本地词典查词", ClipsShortcutText.key(for: .lookupDictionary)) }
    private var phoneticTooltip: String { ClipsShortcutText.withKey("\(speechAccent.displayName)音标 · 点击查词", ClipsShortcutText.key(for: .lookupDictionary)) }
    private var isHeaderActive: Bool { isPlayingTerm || isMoreMenuOpen || forceHeaderReveal }

    var body: some View {
        let metadata = ClipPreparedMetadataCache.shared.metadata(for: clip)
        let selectedTerm = ClipsHelpers.headword(for: clip, metadata: metadata)
        let currentPhoneticKey = metadata.isFullSentence ? "" : LocalDictionaryPhonetics.lookupKey(for: selectedTerm, accent: speechAccent)
        let showsContext = metadata.isFullSentence || metadata.hasDistinctContextSentence

        GeometryReader { geo in
            let inset = geo.size.width < 520 ? DS.Space.splitInset : DS.Space.pageInset
            ScrollViewReader { scrollProxy in
                ScrollView(.vertical) {
                    VStack(spacing: 0) {
                        Color.clear.frame(height: 0).id(Self.topScrollAnchorId)
                        VStack(alignment: .leading, spacing: 0) {
                            if metadata.isFullSentence {
                                fullSentenceHeaderAndBody(metadata: metadata, selectedTerm: selectedTerm)
                            } else {
                                headerRow(metadata: metadata, selectedTerm: selectedTerm)
                                metadataRow.padding(.top, DS.Space.s3)
                                if metadata.hasDistinctContextSentence {
                                    contextSentenceSection(metadata: metadata).padding(.top, DS.Space.s6)
                                }
                            }
                            meaningSection(isFullSentence: metadata.isFullSentence, showsContext: showsContext, selectedTerm: selectedTerm)
                            personalNoteSection.padding(.top, DS.Space.s6)
                        }
                        .frame(maxWidth: DS.Layout.proseMaxWidth, alignment: .leading)
                        .padding(inset)
                        .frame(maxWidth: .infinity, alignment: .center)
                    }
                }
                .background(DS.Color.canvas)
                .obsScreen("clips.detail")
                .obsEntityContext(["clip_id": "\(clip.id)", "skill": clip.skill.rawValue])
                .onAppear { loadClipState(clip) }
                .onDisappear(perform: handleDisappear)
                .task(id: currentPhoneticKey) {
                    if let next = await ClipResolvedPhonetic.load(term: selectedTerm, key: currentPhoneticKey, accent: speechAccent) {
                        phonetic = next
                    }
                }
                .onChange(of: isActive) { _, active in if !active { handleDeactivate() } }
                .onChange(of: clip.id) { _, _ in handleClipSwitch(scrollProxy: scrollProxy) }
                .onChange(of: draftNote) { _, newValue in
                    guard let id = loadedClipId else { return }
                    noteFlusher.updateDraft(newValue, for: id)
                    if newValue.dsTrimmed != noteFlusher.lastPersistedNote.dsTrimmed {
                        cancelSavedClear()
                        if noteSaveStatus != .unsaved { noteSaveStatus = .unsaved }
                    } else if noteSaveStatus == .unsaved {
                        noteSaveStatus = .idle
                    }
                    scheduleDebouncedNoteSave(for: id)
                }
                .onChange(of: clip.note) { _, newNote in
                    guard loadedClipId == clip.id && noteSaveError == nil,
                          !isNoteFocused && noteFlusher.pendingSaveIfNeeded() == nil else { return }
                    draftNote = newNote
                    noteFlusher.syncActive(clipId: clip.id, draft: newNote, lastPersisted: newNote)
                }
                .onChange(of: isNoteFocused) { wasFocused, nowFocused in
                    if nowFocused { suppressNextBlurSave = false }
                    else if wasFocused {
                        cancelNoteDebounce()
                        if suppressNextBlurSave { suppressNextBlurSave = false } else { flushPendingNoteIfNeeded(for: loadedClipId, trigger: .blur) }
                    }
                }
                .onChange(of: detailCommands.focusNoteToken) { _, _ in if isActive { isNoteFocused = true } }
                .onChange(of: detailCommands.dictionaryLookupTriggerToken) { _, _ in if isActive { dictionaryLookupToken &+= 1 } }
                .onChange(of: detailCommands.noteSaveFailureToken) { _, _ in
                    if noteFlusher.activeClipId == loadedClipId, let failure = noteFlusher.lastSaveError {
                        (noteSaveError, noteSaveStatus) = (failure, .unsaved)
                    }
                }
                .onChange(of: detailCommands.noteSaveSuccessToken) { _, _ in
                    guard detailCommands.lastSavedClipId == loadedClipId,
                          draftNote.dsTrimmed == noteFlusher.lastPersistedNote.dsTrimmed else { return }
                    noteSaveError = nil
                    showTransientSavedStatus()
                }
            }
        }
    }

    private var originLabel: some View {
        Text(originText).font(DS.Font.body).foregroundStyle(DS.Color.inkSecondary)
            .lineLimit(1).truncationMode(.tail).help("来源：\(originText)")
    }

    private var progressLabel: some View {
        let state = readiness
        let tone = state.isAccented ? DS.Color.accent : DS.Color.inkSecondary
        return HStack(alignment: .center, spacing: DS.Space.s1) {
            if state.isMastered { Reicon(.tickCircle, size: .inline, color: tone) }
            Text(state.compactLabel).font(DS.Font.bodyTabular).foregroundStyle(tone)
        }
        .fixedSize().help(state.detailTooltip)
        .accessibilityElement(children: .ignore).accessibilityLabel("巩固状态 \(state.compactLabel)")
    }

    private func updatePriorityIfChanged(_ next: StudyClipPriority, trigger: String) {
        if next != clip.priority { onUpdatePriority(clip, next, trigger) }
    }

    private func triggerDetailDictionaryLookup(term: String, trigger: String, controlId: String) {
        (envRecorder ?? ObservabilityLifecycleBridge.shared.recorder)?.recordClick(
            controlId: controlId,
            surface: "clips.detail",
            entityType: "study_clip",
            entityId: "\(clip.id)",
            meta: ["trigger": trigger, "term": term, "skill": clip.skill.rawValue]
        )
        dictionaryLookupToken &+= 1
    }

    private func flushNoteThen(_ action: (StudyClip) -> Void) {
        cancelNoteDebounce()
        flushPendingNoteIfNeeded(for: loadedClipId, trigger: .flush)
        action(clip)
    }

    private var moreActionsButton: some View {
        DesktopMenuIconButton(
            .more, label: "更多操作", layout: .compactSlot, iconSize: .body,
            debugId: "clips-detail-more-menu", alignment: .trailing, tooltip: "更多操作",
            onOpenChanged: { isMoreMenuOpen = $0 }
        ) {
            ClipActionMenuBuilder.buildNodes(
                for: clip,
                onUpdatePriority: { updatePriorityIfChanged($0, trigger: "detail_more_menu") },
                onMarkMastered: { flushNoteThen { onMarkMastered($0, "detail_more_menu") } },
                onResetProgress: { flushNoteThen { onResetProgress($0, "detail_more_menu") } },
                onRequestDelete: { onRequestDelete(clip, "detail_more_menu") }
            )
        }
    }

    private func termAudioTooltip(canSpeak: Bool) -> String {
        if !canSpeak { return "无可朗读英文文本" }
        if !isVoiceAvailable { return "系统英文语音暂不可用，点击重试" }
        return ClipsShortcutText.withKey(
            isPlayingTerm ? "停止朗读" : "\(speechAccent.displayName)朗读",
            ClipsShortcutText.key(for: .replayAudio, requireCommandForBareKey: true)
        )
    }

    private func headerRow(metadata: PreparedClipConsolidationMetadata, selectedTerm: String) -> some View {
        let primarySpeakable = ClipsHelpers.speakablePrimaryText(for: clip, metadata: metadata)
        let canSpeak = !primarySpeakable.isEmpty
        return IntentRevealContainer(isSelectedOrActive: isHeaderActive) { isRevealed in
            ClipHeadwordBlock(
                headword: selectedTerm, phoneticState: phonetic.state(for: selectedTerm, accent: speechAccent, isFullSentence: false),
                dictionaryLookupToken: $dictionaryLookupToken, isPlayingAudio: isPlayingTerm,
                isAudioDisabled: !canSpeak, isAudioUnavailable: canSpeak && !isVoiceAvailable,
                audioLabel: termAudioLabel, audioTooltip: termAudioTooltip(canSpeak: canSpeak),
                lookupTooltip: lookupTooltip, phoneticTooltip: phoneticTooltip, isControlsRevealed: isRevealed,
                actionsPlacement: .trailing, onPlayAudio: { onPlayTerm(primarySpeakable, false) },
                onLookupDictionary: { trigger in
                    let controlId = trigger == "ipa_button" ? "clips_headword_ipa_dict" : "clips_headword_dict_icon"
                    triggerDetailDictionaryLookup(term: selectedTerm, trigger: trigger, controlId: controlId)
                },
                extraActions: { moreActionsButton },
                trailing: { EmptyView() }
            )
        }
    }

    private func fullSentenceHeaderAndBody(metadata: PreparedClipConsolidationMetadata, selectedTerm: String) -> some View {
        let primarySpeakable = ClipsHelpers.speakablePrimaryText(for: clip, metadata: metadata)
        let canSpeak = !primarySpeakable.isEmpty
        return IntentRevealContainer(isSelectedOrActive: isHeaderActive) { isRevealed in
            VStack(alignment: .leading, spacing: 0) {
                HStack(alignment: .center, spacing: DS.Space.s3) {
                    priorityRow
                    originLabel
                    Spacer(minLength: DS.Space.s3)
                    HStack(alignment: .center, spacing: DS.Space.s4) {
                        HStack(alignment: .center, spacing: DS.Space.iconSlotClusterSpacing) {
                            DSIconButton(
                                (canSpeak && !isVoiceAvailable) ? .volumeSlash : .volumeHigh,
                                label: termAudioLabel, tooltip: termAudioTooltip(canSpeak: canSpeak),
                                layout: .compactSlot, iconSize: .body, isAccented: isPlayingTerm, isDisabled: !canSpeak
                            ) { onPlayTerm(primarySpeakable, true) }
                            .obsControlId("clips_headword_tts")
                            .obsSkipAutoClick(true)
                            moreActionsButton
                        }
                        .fixedSize().intentReveal(isVisible: isRevealed)
                        progressLabel
                    }
                    .fixedSize()
                }
                ClipContextSentenceRow(
                    isFullSentence: true, plainSentence: trimmedContextSentence.isEmpty ? selectedTerm : clip.contextSentence
                )
                .background { SystemDictionaryLookupAnchor(term: selectedTerm, triggerToken: $dictionaryLookupToken).allowsHitTesting(false) }
                .padding(.top, DS.Space.s4)
            }
        }
    }

    private var metadataRow: some View {
        HStack(alignment: .center, spacing: DS.Space.s3) {
            priorityRow
            originLabel
            Spacer(minLength: DS.Space.s3)
            progressLabel
        }
    }

    private var priorityRow: some View {
        DesktopMenuChipTrigger(
            title: clip.priority.displayName, tone: ClipsHelpers.chipTone(for: clip.priority),
            debugId: "clips-detail-priority-menu", alignment: .leading,
            tooltip: "修改权重（\(clip.priority.descriptionText)）"
        ) { ClipsPriorityMenuBuilder.buildPriorityPickerNodes(currentPriority: clip.priority) { updatePriorityIfChanged($0, trigger: "detail_priority_chip") } }
        .fixedSize().accessibilityLabel("权重 \(clip.priority.displayName)，点击修改")
    }

    private func contextSentenceSection(metadata: PreparedClipConsolidationMetadata) -> some View {
        let highlighted = ClipContextHighlighter.highlightedSentence(for: clip, colorScheme: colorScheme, metadata: metadata)
        let canSpeak = ClipsHelpers.hasSpeakableContent(trimmedContextSentence)
        let tip = !canSpeak ? "无可朗读原句"
            : (!isVoiceAvailable ? "系统英文语音暂不可用，点击重试"
                : ClipsShortcutText.withKey(isPlayingSentence ? "停止朗读" : "朗读原句", ClipsShortcutText.replaySentenceKey))
        return IntentRevealContainer(isSelectedOrActive: isPlayingSentence || forceHeaderReveal) { isRevealed in
            ClipContextSentenceRow(
                isFullSentence: false,
                plainSentence: trimmedContextSentence.isEmpty ? metadata.display.selectedText : clip.contextSentence,
                highlightedSentence: highlighted, showsAudioButton: !trimmedContextSentence.isEmpty,
                isPlayingAudio: isPlayingSentence, isAudioDisabled: !canSpeak, isAudioUnavailable: canSpeak && !isVoiceAvailable,
                audioLabel: isPlayingSentence ? "停止朗读原句" : "朗读原句", audioTooltip: tip,
                isAudioRevealed: isRevealed, onPlayAudio: { onPlaySentence(trimmedContextSentence) }
            )
        }
    }

    @ViewBuilder
    private func meaningSection(isFullSentence: Bool, showsContext: Bool, selectedTerm: String) -> some View {
        if !trimmedMeaning.isEmpty {
            VStack(alignment: .leading, spacing: DS.Space.s2) {
                Text("词义与搭配").font(DS.Font.body).foregroundStyle(DS.Color.inkSecondary)
                ClipsHelpers.proseText(trimmedMeaning, color: DS.Color.ink).textSelection(.enabled)
            }
            .padding(.top, showsContext ? DS.Space.s9 : DS.Space.s6)
        } else if !isFullSentence {
            HStack(alignment: .center, spacing: DS.Space.s2) {
                Text("暂无释义").font(DS.Font.body).foregroundStyle(DS.Color.inkSecondary)
                DSTextButton("查本地词典", icon: .book2, muted: true, flushRail: .horizontal, slotHeight: DS.Font.lh20, tooltip: lookupTooltip) {
                    triggerDetailDictionaryLookup(term: selectedTerm, trigger: "detail_lookup_button", controlId: "clips_detail_dict_button")
                }
                .obsControlId("clips_detail_dict_button")
                .obsSkipAutoClick(true)
            }
            .padding(.top, DS.Space.s6)
        }
    }

    private var personalNoteSection: some View {
        VStack(alignment: .leading, spacing: DS.Space.s2) {
            HStack(alignment: .center, spacing: DS.Space.s2) {
                Text("个人备注").font(DS.Font.body).foregroundStyle(DS.Color.inkSecondary)
                Spacer(minLength: DS.Space.s2)
                noteStatusTrailingView
            }
            .frame(minHeight: DS.Font.lh20)

            ClipsMultilineNoteEditor(
                text: $draftNote, placeholder: "记下易混词、同义替换或错因提醒…",
                lineSpacing: DS.Font.lineSpacingBodyMultiline, minHeight: 48, maxHeight: 200,
                isFocused: $isNoteFocused, isInteractionEnabled: isActive,
                onCommitShortcut: { trigger in finishNoteShortcut(restorePersisted: false, trigger: trigger) },
                onCancelShortcut: { trigger in finishNoteShortcut(restorePersisted: true, trigger: trigger) }
            )

            if let errorMessage = noteSaveError {
                ClipsHelpers.instrumentedErrorBanner(
                    errorMessage,
                    retryControlId: "clips_detail_note_error_retry",
                    dismissControlId: "clips_detail_note_error_dismiss",
                    onRetry: {
                        onNoteErrorRecovery?(.retry, errorMessage)
                        cancelNoteDebounce()
                        flushPendingNoteIfNeeded(for: loadedClipId, force: true, trigger: .retry)
                    },
                    onDismiss: {
                        onNoteErrorRecovery?(.dismiss, errorMessage)
                        noteSaveError = nil
                        noteFlusher.clearFailedDraft(for: loadedClipId)
                    }
                )
                .transition(.opacity)
            }
        }
        .animation(DS.Motion.hoverAnimation(reduceMotion: reduceMotion), value: noteSaveError != nil)
    }

    @ViewBuilder
    private var noteStatusTrailingView: some View {
        switch noteSaveStatus {
        case .saving:
            Text("保存中…").font(DS.Font.body).foregroundStyle(DS.Color.inkSecondary)
        case .saved:
            HStack(spacing: DS.Space.s1) {
                Reicon(.check, size: .inline, color: DS.Color.inkSecondary)
                Text("已保存").font(DS.Font.body).foregroundStyle(DS.Color.inkSecondary)
            }
        case .unsaved:
            Text("待保存").font(DS.Font.body).foregroundStyle(DS.Color.inkSecondary)
        case .idle:
            EmptyView()
        }
    }

    private func cancelSavedClear() {
        savedClearTask?.cancel()
        savedClearTask = nil
    }

    private func cancelNoteDebounce() {
        noteDebounceTask?.cancel()
        noteDebounceTask = nil
    }

    private func showTransientSavedStatus() {
        cancelSavedClear()
        noteSaveStatus = .saved
        savedClearTask = Task { @MainActor in
            try? await Task.sleep(for: .milliseconds(1600), clock: .suspending)
            guard !Task.isCancelled else { return }
            if noteSaveStatus == .saved { noteSaveStatus = .idle }
        }
    }

    private func handleDisappear() {
        cancelNoteDebounce()
        cancelSavedClear()
        if let pending = noteFlusher.pendingSaveIfNeeded(markEnqueued: true) {
            onSaveNote(pending.clipId, pending.note, true, .clipSwitch)
        }
        noteFlusher.clear(ifMatching: loadedClipId, discardFailedDraft: false)
    }

    private func handleDeactivate() {
        cancelNoteDebounce()
        if isNoteFocused { (suppressNextBlurSave, isNoteFocused) = (true, false) }
        ClipsOverlayHelpers.clearFirstResponder()
        flushPendingNoteIfNeeded(for: loadedClipId, trigger: .clipSwitch)
    }

    private func handleClipSwitch(scrollProxy: ScrollViewProxy) {
        cancelNoteDebounce()
        cancelSavedClear()
        if let prevId = loadedClipId, prevId != clip.id { flushPendingNoteIfNeeded(for: prevId, trigger: .clipSwitch) }
        let wasFocused = isNoteFocused
        if wasFocused {
            isNoteFocused = false
            ClipsOverlayHelpers.clearFirstResponder()
        }
        loadClipState(clip)
        if wasFocused { suppressNextBlurSave = true }
        reviewWithoutAnimation { scrollProxy.scrollTo(Self.topScrollAnchorId, anchor: .top) }
    }

    private func finishNoteShortcut(restorePersisted: Bool, trigger: ClipNoteActionTrigger) {
        cancelNoteDebounce()
        suppressNextBlurSave = isNoteFocused
        if restorePersisted {
            let cancelledDraft = draftNote
            let persisted = noteFlusher.lastPersistedNote
            let targetId = loadedClipId ?? clip.id
            onCancelNote?(targetId, cancelledDraft, persisted, trigger)
            draftNote = persisted
            noteFlusher.updateDraft(persisted, for: loadedClipId)
            noteFlusher.clearFailedDraft(for: loadedClipId)
            (noteSaveError, noteSaveStatus) = (nil, .idle)
        } else {
            flushPendingNoteIfNeeded(for: loadedClipId, trigger: trigger)
        }
        isNoteFocused = false
    }

    private func loadClipState(_ target: StudyClip) {
        cancelNoteDebounce()
        cancelSavedClear()
        (loadedClipId, suppressNextBlurSave) = (target.id, false)
        (draftNote, noteSaveError) = noteFlusher.load(clip: target)
        noteSaveStatus = (draftNote.dsTrimmed != noteFlusher.lastPersistedNote.dsTrimmed || noteSaveError != nil) ? .unsaved : .idle
    }

    private func scheduleDebouncedNoteSave(for clipId: Int64) {
        cancelNoteDebounce()
        noteDebounceTask = Task { @MainActor in
            try? await Task.sleep(for: .milliseconds(300), clock: .suspending)
            guard !Task.isCancelled, loadedClipId == clipId else { return }
            guard !WindowKeyDownMonitor.hasMarkedText(in: NSApp.keyWindow) else { return }
            flushPendingNoteIfNeeded(for: clipId, trigger: .debounce)
        }
    }

    private func flushPendingNoteIfNeeded(
        for clipId: Int64?,
        force: Bool = false,
        trigger: ClipNoteActionTrigger = .flush
    ) {
        let decision = noteFlusher.resolveFlush(draft: draftNote, for: clipId, force: force)
        if decision.clearError && loadedClipId == clipId { noteSaveError = nil }
        if let note = decision.note, let clipId {
            if loadedClipId == clipId { noteSaveStatus = .saving }
            onSaveNote(clipId, note, false, trigger)
        } else if loadedClipId == clipId && draftNote.dsTrimmed == noteFlusher.lastPersistedNote.dsTrimmed {
            noteSaveStatus = .idle
        }
    }
}
