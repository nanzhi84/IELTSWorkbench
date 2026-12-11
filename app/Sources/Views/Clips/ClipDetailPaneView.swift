import IELTSData
import SwiftUI

@MainActor
final class ClipNoteFlushCoordinator {
    private(set) var activeClipId: Int64?
    private(set) var draftNote = ""
    private(set) var lastPersistedNote = ""
    private(set) var lastEnqueuedNote = ""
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
        lastPersistedNote = note
        lastEnqueuedNote = note.dsTrimmed
        lastSaveError = nil
    }

    func recordSaveFailure(_ errorMessage: String, for clipId: Int64, draftOverride: String? = nil) {
        let kept = draftOverride ?? (activeClipId == clipId ? draftNote : "")
        failedDraftsByClipId[clipId] = (kept, errorMessage)
        if activeClipId == clipId {
            draftNote = kept
            lastEnqueuedNote = lastPersistedNote.dsTrimmed
            lastSaveError = errorMessage
        }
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
        let trimmedNew = draft.dsTrimmed
        let trimmedPersisted = lastPersistedNote.dsTrimmed
        let baseline = force ? trimmedPersisted : lastEnqueuedNote
        guard trimmedNew != baseline else {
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
    private enum NoteSaveStatus: Equatable {
        case idle, unsaved, saving, saved
    }

    let clip: StudyClip
    let speechAccent: ClipSpeechAccent
    let isActive: Bool
    let isPlayingTerm: Bool
    let isPlayingSentence: Bool
    let isVoiceAvailable: Bool
    let forceHeaderReveal: Bool
    @ObservedObject var detailCommands: ClipsDetailCommandBox
    let noteFlusher: ClipNoteFlushCoordinator
    let onPlayTerm: (String, Bool) -> Void
    let onPlaySentence: (String) -> Void
    let onSaveNote: (_ clipId: Int64, _ note: String, _ isDetached: Bool) -> Void
    let actions: ClipItemActions

    static func == (lhs: ClipDetailPaneView, rhs: ClipDetailPaneView) -> Bool {
        lhs.clip == rhs.clip && lhs.speechAccent == rhs.speechAccent && lhs.isActive == rhs.isActive
            && lhs.isPlayingTerm == rhs.isPlayingTerm && lhs.isPlayingSentence == rhs.isPlayingSentence
            && lhs.isVoiceAvailable == rhs.isVoiceAvailable
            && lhs.forceHeaderReveal == rhs.forceHeaderReveal
            && lhs.detailCommands === rhs.detailCommands && lhs.noteFlusher === rhs.noteFlusher
    }

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.colorScheme) private var colorScheme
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

    var body: some View {
        let metadata = ClipPreparedMetadataCache.shared.metadata(for: clip)
        let selectedTerm = ClipsHelpers.headword(for: clip, metadata: metadata)
        let currentPhoneticKey = metadata.isFullSentence
            ? "" : LocalDictionaryPhonetics.lookupKey(for: selectedTerm, accent: speechAccent)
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
                            meaningSection(isFullSentence: metadata.isFullSentence, showsContext: showsContext)
                            personalNoteSection.padding(.top, DS.Space.s6)
                            lifecycleFooter
                        }
                        .frame(maxWidth: DS.Layout.proseMaxWidth, alignment: .leading)
                        .padding(inset)
                        .frame(maxWidth: .infinity, alignment: .center)
                    }
                }
                .background(DS.Color.canvas)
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
                    let isDirty = newValue.dsTrimmed != noteFlusher.lastPersistedNote.dsTrimmed
                    if isDirty {
                        savedClearTask?.cancel()
                        savedClearTask = nil
                        if noteSaveStatus != .unsaved { noteSaveStatus = .unsaved }
                    } else if noteSaveStatus == .unsaved {
                        noteSaveStatus = .idle
                    }
                    scheduleDebouncedNoteSave(for: id)
                }
                .onChange(of: clip.note) { _, newNote in
                    guard loadedClipId == clip.id && noteSaveError == nil,
                          !isNoteFocused && noteFlusher.pendingSaveIfNeeded() == nil
                    else { return }
                    draftNote = newNote
                    noteFlusher.syncActive(clipId: clip.id, draft: newNote, lastPersisted: newNote)
                }
                .onChange(of: isNoteFocused) { wasFocused, nowFocused in
                    if nowFocused {
                        suppressNextBlurSave = false
                    } else if wasFocused {
                        cancelNoteDebounce()
                        if suppressNextBlurSave { suppressNextBlurSave = false } else { flushPendingNoteIfNeeded(for: loadedClipId) }
                    }
                }
                .onChange(of: detailCommands.focusNoteToken) { _, _ in if isActive { isNoteFocused = true } }
                .onChange(of: detailCommands.dictionaryLookupTriggerToken) { _, _ in if isActive { dictionaryLookupToken &+= 1 } }
                .onChange(of: detailCommands.noteSaveFailureToken) { _, _ in
                    if noteFlusher.activeClipId == loadedClipId, let failure = noteFlusher.lastSaveError {
                        noteSaveError = failure
                        noteSaveStatus = .unsaved
                    }
                }
                .onChange(of: detailCommands.noteSaveSuccessToken) { _, _ in
                    guard detailCommands.lastSavedClipId == loadedClipId else { return }
                    if draftNote.dsTrimmed == noteFlusher.lastPersistedNote.dsTrimmed {
                        noteSaveError = nil
                        showTransientSavedStatus()
                    }
                }
            }
        }
    }

    private var progressLabel: some View {
        let state = readiness
        let tone = state.isAccented ? DS.Color.accent : DS.Color.inkSecondary
        return HStack(alignment: .center, spacing: DS.Space.s1) {
            if state.isMastered {
                Reicon(.tickCircle, size: .inline, color: tone)
            }
            Text(state.compactLabel)
                .font(DS.Font.bodyTabular)
                .foregroundStyle(tone)
        }
        .fixedSize()
        .help(state.detailTooltip)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("巩固状态 \(state.compactLabel)")
    }

    private func updatePriorityIfChanged(_ next: StudyClipPriority) {
        if next != clip.priority { actions.onUpdatePriority(clip, next) }
    }

    private func flushNoteThen(_ action: (StudyClip) -> Void) {
        cancelNoteDebounce()
        flushPendingNoteIfNeeded(for: loadedClipId)
        action(clip)
    }

    private var masteryToggleButton: some View {
        let mastered = clip.isMastered
        return DSIconButton(
            mastered ? .rotateRight : .tickCircle,
            label: mastered ? "重置巩固进度" : "标记已掌握",
            tooltip: mastered ? "重置巩固进度" : "标记已掌握",
            layout: .compactSlot,
            iconSize: .body
        ) {
            flushNoteThen(mastered ? actions.onResetProgress : actions.onMarkMastered)
        }
    }

    private func moreActionsButton(isFullSentence: Bool, hasDistinctContextSentence: Bool, primarySpeakable: String) -> some View {
        DesktopMenuIconButton(
            .more, label: "更多操作", layout: .compactSlot, iconSize: .body,
            alignment: .trailing, tooltip: "更多操作", onOpenChanged: { isMoreMenuOpen = $0 }
        ) {
            ClipActionMenuBuilder.buildNodes(
                for: clip, isFullSentence: isFullSentence, hasContextSentence: hasDistinctContextSentence,
                onPlayTerm: { onPlayTerm(primarySpeakable, isFullSentence) },
                onPlaySentence: { onPlaySentence(trimmedContextSentence) },
                onUpdatePriority: updatePriorityIfChanged,
                onMarkMastered: { flushNoteThen(actions.onMarkMastered) },
                onResetProgress: { flushNoteThen(actions.onResetProgress) },
                onRequestDelete: { actions.onRequestDelete(clip) }
            )
        }
    }

    private var termAudioLabel: String { isPlayingTerm ? "停止朗读" : "朗读" }
    private func termAudioTooltip(canSpeak: Bool) -> String {
        if !canSpeak { return "无可朗读英文文本" }
        if !isVoiceAvailable { return "系统英文语音暂不可用，点击重试" }
        let key = ClipsShortcutText.key(for: .replayAudio, requireCommandForBareKey: true)
        return ClipsShortcutText.withKey(isPlayingTerm ? "停止朗读" : "\(speechAccent.displayName)朗读", key)
    }

    private var lookupTooltip: String {
        ClipsShortcutText.withKey("本地词典查词", ClipsShortcutText.key(for: .lookupDictionary))
    }

    private var phoneticTooltip: String {
        ClipsShortcutText.withKey("\(speechAccent.displayName)音标 · 点击查词", ClipsShortcutText.key(for: .lookupDictionary))
    }

    private var isHeaderActive: Bool { isPlayingTerm || isMoreMenuOpen || forceHeaderReveal }

    private func headerRow(metadata: PreparedClipConsolidationMetadata, selectedTerm: String) -> some View {
        let primarySpeakable = ClipsHelpers.speakablePrimaryText(for: clip, metadata: metadata)
        let canSpeak = !primarySpeakable.isEmpty
        let phoneticState = phonetic.state(for: selectedTerm, accent: speechAccent, isFullSentence: false)
        return IntentRevealContainer(isSelectedOrActive: isHeaderActive) { isRevealed in
            ClipHeadwordBlock(
                headword: selectedTerm,
                phoneticState: phoneticState,
                dictionaryLookupToken: $dictionaryLookupToken,
                isPlayingAudio: isPlayingTerm,
                isAudioDisabled: !canSpeak,
                isAudioUnavailable: canSpeak && !isVoiceAvailable,
                audioLabel: termAudioLabel,
                audioTooltip: termAudioTooltip(canSpeak: canSpeak),
                lookupTooltip: lookupTooltip,
                phoneticTooltip: phoneticTooltip,
                isControlsRevealed: isRevealed,
                actionsPlacement: .trailing,
                onPlayAudio: { onPlayTerm(primarySpeakable, false) },
                extraActions: {
                    masteryToggleButton
                    moreActionsButton(
                        isFullSentence: false, hasDistinctContextSentence: metadata.hasDistinctContextSentence,
                        primarySpeakable: primarySpeakable
                    )
                },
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
                    Text(originText)
                        .font(DS.Font.body)
                        .foregroundStyle(DS.Color.inkSecondary)
                        .lineLimit(1)
                        .truncationMode(.tail)
                        .help("来源：\(originText)")
                    Spacer(minLength: DS.Space.s3)
                    HStack(alignment: .center, spacing: DS.Space.s4) {
                        HStack(alignment: .center, spacing: DS.Space.iconSlotClusterSpacing) {
                            DSIconButton(
                                (canSpeak && !isVoiceAvailable) ? .volumeSlash : .volumeHigh,
                                label: termAudioLabel,
                                tooltip: termAudioTooltip(canSpeak: canSpeak),
                                layout: .compactSlot,
                                iconSize: .body,
                                isAccented: isPlayingTerm,
                                isDisabled: !canSpeak
                            ) { onPlayTerm(primarySpeakable, true) }
                            masteryToggleButton
                            moreActionsButton(isFullSentence: true, hasDistinctContextSentence: false, primarySpeakable: primarySpeakable)
                        }
                        .fixedSize()
                        .intentReveal(isVisible: isRevealed)
                        progressLabel
                    }
                    .fixedSize()
                }
                ClipContextSentenceRow(
                    isFullSentence: true, plainSentence: trimmedContextSentence.isEmpty ? selectedTerm : clip.contextSentence
                )
                .background(SystemDictionaryLookupAnchor(term: selectedTerm, triggerToken: $dictionaryLookupToken).allowsHitTesting(false))
                .padding(.top, DS.Space.s4)
            }
        }
    }

    private var metadataRow: some View {
        HStack(alignment: .center, spacing: DS.Space.s3) {
            priorityRow
            Text(originText)
                .font(DS.Font.body)
                .foregroundStyle(DS.Color.inkSecondary)
                .lineLimit(1)
                .truncationMode(.tail)
                .help("来源：\(originText)")
            Spacer(minLength: DS.Space.s3)
            progressLabel
        }
    }

    private var priorityRow: some View {
        DesktopMenuChipTrigger(
            title: clip.priority.displayName, tone: ClipsHelpers.chipTone(for: clip.priority),
            debugId: "clips-detail-priority-menu", alignment: .leading,
            tooltip: "修改权重（\(clip.priority.descriptionText)）"
        ) {
            ClipsPriorityMenuBuilder.buildPriorityPickerNodes(currentPriority: clip.priority, onSelectPriority: updatePriorityIfChanged)
        }
        .fixedSize()
        .accessibilityLabel("权重 \(clip.priority.displayName)，点击修改")
    }

    private func contextSentenceSection(metadata: PreparedClipConsolidationMetadata) -> some View {
        let highlighted = ClipContextHighlighter.highlightedSentence(for: clip, colorScheme: colorScheme, metadata: metadata)
        let canSpeak = ClipsHelpers.hasSpeakableContent(trimmedContextSentence)
        let sentenceTooltip: String = {
            if !canSpeak { return "无可朗读原句" }
            if !isVoiceAvailable { return "系统英文语音暂不可用，点击重试" }
            return ClipsShortcutText.withKey(isPlayingSentence ? "停止朗读" : "朗读原句", ClipsShortcutText.replaySentenceKey)
        }()
        return IntentRevealContainer(isSelectedOrActive: isPlayingSentence || forceHeaderReveal) { isRevealed in
            ClipContextSentenceRow(
                isFullSentence: false,
                plainSentence: trimmedContextSentence.isEmpty ? metadata.display.selectedText : clip.contextSentence,
                highlightedSentence: highlighted,
                showsAudioButton: !trimmedContextSentence.isEmpty,
                isPlayingAudio: isPlayingSentence,
                isAudioDisabled: !canSpeak,
                isAudioUnavailable: canSpeak && !isVoiceAvailable,
                audioLabel: isPlayingSentence ? "停止朗读原句" : "朗读原句",
                audioTooltip: sentenceTooltip,
                isAudioRevealed: isRevealed,
                onPlayAudio: { onPlaySentence(trimmedContextSentence) }
            )
        }
    }

    @ViewBuilder
    private func meaningSection(isFullSentence: Bool, showsContext: Bool) -> some View {
        let topPad = showsContext ? DS.Space.s9 : DS.Space.s6
        if !trimmedMeaning.isEmpty {
            VStack(alignment: .leading, spacing: DS.Space.s2) {
                Text("词义与搭配")
                    .font(DS.Font.body)
                    .foregroundStyle(DS.Color.inkSecondary)
                ClipsHelpers.proseText(trimmedMeaning, color: DS.Color.ink)
                    .textSelection(.enabled)
            }
            .padding(.top, topPad)
        } else if !isFullSentence {
            HStack(alignment: .center, spacing: DS.Space.s2) {
                Text("暂无释义")
                    .font(DS.Font.body)
                    .foregroundStyle(DS.Color.inkSecondary)
                DSTextButton(
                    "查本地词典", icon: .book2, muted: true, flushRail: .horizontal,
                    slotHeight: DS.Font.lh20, tooltip: lookupTooltip
                ) {
                    dictionaryLookupToken &+= 1
                }
            }
            .padding(.top, DS.Space.s6)
        }
    }

    private var personalNoteSection: some View {
        let cancelKey = ClipsShortcutText.key(for: .cancelOrBack)
        return VStack(alignment: .leading, spacing: DS.Space.s2) {
            HStack(alignment: .center, spacing: DS.Space.s2) {
                Text("个人备注")
                    .font(DS.Font.body)
                    .foregroundStyle(DS.Color.inkSecondary)
                Spacer(minLength: DS.Space.s2)
                noteStatusTrailingView(cancelKey: cancelKey)
            }
            .frame(minHeight: DS.Font.lh20)

            ClipsMultilineNoteEditor(
                text: $draftNote,
                placeholder: "记下易混词、同义替换或错因提醒…",
                lineSpacing: DS.Font.lineSpacingBodyMultiline,
                minHeight: 48, maxHeight: 200,
                isFocused: $isNoteFocused,
                isInteractionEnabled: isActive,
                onCommitShortcut: { finishNoteShortcut(restorePersisted: false) },
                onCancelShortcut: { finishNoteShortcut(restorePersisted: true) }
            )

            if let errorMessage = noteSaveError {
                DSInlineBanner(errorMessage, icon: .warning, style: .compact) {
                    DSTextButton("重试", flushRail: .horizontal, slotHeight: DS.Font.lh20) {
                        cancelNoteDebounce()
                        flushPendingNoteIfNeeded(for: loadedClipId, force: true)
                    }
                    DSIconButton(.xmark, label: "关闭错误提示", tooltip: "关闭", layout: .compactSlot, iconSize: .inline) {
                        noteSaveError = nil
                        noteFlusher.clearFailedDraft(for: loadedClipId)
                    }
                }
                .transition(.opacity)
            }
        }
        .animation(DS.Motion.hoverAnimation(reduceMotion: reduceMotion), value: noteSaveError != nil)
    }

    @ViewBuilder
    private func noteStatusTrailingView(cancelKey: String) -> some View {
        switch noteSaveStatus {
        case .saving:
            Text("保存中…")
                .font(DS.Font.body)
                .foregroundStyle(DS.Color.inkSecondary)
        case .saved:
            HStack(spacing: DS.Space.s1) {
                Reicon(.check, size: .inline, color: DS.Color.inkSecondary)
                Text("已保存")
                    .font(DS.Font.body)
                    .foregroundStyle(DS.Color.inkSecondary)
            }
        case .unsaved:
            Text(isNoteFocused ? "⌘↩ 完成 · \(cancelKey) 取消" : "待保存")
                .font(DS.Font.body)
                .foregroundStyle(DS.Color.inkSecondary)
        case .idle:
            if isNoteFocused {
                Text("⌘↩ 完成 · \(cancelKey) 取消")
                    .font(DS.Font.body)
                    .foregroundStyle(DS.Color.inkSecondary)
            }
        }
    }

    @ViewBuilder
    private var lifecycleFooter: some View {
        let parts: [String] = [
            ClipsHelpers.shortDateLabel(from: clip.createdAt).map { "收录于 \($0)" },
            ClipsHelpers.shortDateLabel(from: clip.lastRecalledAt).map { "上次复验 \($0)" },
            (clip.isMastered ? ClipsHelpers.shortDateLabel(from: clip.masteredAt) : nil).map { "掌握于 \($0)" },
        ].compactMap { $0 }
        if !parts.isEmpty {
            Text(parts.joined(separator: " · "))
                .font(DS.Font.bodyTabular)
                .foregroundStyle(DS.Color.inkSecondary)
                .fixedSize(horizontal: false, vertical: true)
                .padding(.top, DS.Space.s6)
        }
    }

    private func showTransientSavedStatus() {
        savedClearTask?.cancel()
        noteSaveStatus = .saved
        savedClearTask = Task { @MainActor in
            try? await Task.sleep(nanoseconds: 1_600_000_000)
            guard !Task.isCancelled else { return }
            if noteSaveStatus == .saved { noteSaveStatus = .idle }
        }
    }

    private func handleDisappear() {
        cancelNoteDebounce()
        savedClearTask?.cancel()
        savedClearTask = nil
        if let pending = noteFlusher.pendingSaveIfNeeded(markEnqueued: true) { onSaveNote(pending.clipId, pending.note, true) }
        noteFlusher.clear(ifMatching: loadedClipId, discardFailedDraft: false)
    }

    private func handleDeactivate() {
        cancelNoteDebounce()
        if isNoteFocused {
            suppressNextBlurSave = true
            isNoteFocused = false
        }
        ClipsOverlayHelpers.clearFirstResponder()
        flushPendingNoteIfNeeded(for: loadedClipId)
    }

    private func handleClipSwitch(scrollProxy: ScrollViewProxy) {
        cancelNoteDebounce()
        savedClearTask?.cancel()
        savedClearTask = nil
        if let prevId = loadedClipId, prevId != clip.id { flushPendingNoteIfNeeded(for: prevId) }
        let wasFocused = isNoteFocused
        if wasFocused {
            isNoteFocused = false
            ClipsOverlayHelpers.clearFirstResponder()
        }
        loadClipState(clip)
        if wasFocused { suppressNextBlurSave = true }
        reviewWithoutAnimation { scrollProxy.scrollTo(Self.topScrollAnchorId, anchor: .top) }
    }

    private func finishNoteShortcut(restorePersisted: Bool) {
        cancelNoteDebounce()
        suppressNextBlurSave = isNoteFocused
        if restorePersisted {
            let persisted = noteFlusher.lastPersistedNote
            draftNote = persisted
            noteFlusher.updateDraft(persisted, for: loadedClipId)
            noteFlusher.clearFailedDraft(for: loadedClipId)
            noteSaveError = nil
            noteSaveStatus = .idle
        } else {
            flushPendingNoteIfNeeded(for: loadedClipId)
        }
        isNoteFocused = false
    }

    private func cancelNoteDebounce() {
        noteDebounceTask?.cancel()
        noteDebounceTask = nil
    }

    private func loadClipState(_ target: StudyClip) {
        cancelNoteDebounce()
        savedClearTask?.cancel()
        savedClearTask = nil
        (loadedClipId, suppressNextBlurSave) = (target.id, false)
        (draftNote, noteSaveError) = noteFlusher.load(clip: target)
        noteSaveStatus = (draftNote.dsTrimmed != noteFlusher.lastPersistedNote.dsTrimmed || noteSaveError != nil) ? .unsaved : .idle
    }

    private func scheduleDebouncedNoteSave(for clipId: Int64) {
        cancelNoteDebounce()
        noteDebounceTask = Task { @MainActor in
            try? await Task.sleep(nanoseconds: 300_000_000)
            guard !Task.isCancelled, loadedClipId == clipId else { return }
            flushPendingNoteIfNeeded(for: clipId)
        }
    }

    private func flushPendingNoteIfNeeded(for clipId: Int64?, force: Bool = false) {
        let decision = noteFlusher.resolveFlush(draft: draftNote, for: clipId, force: force)
        if decision.clearError && loadedClipId == clipId { noteSaveError = nil }
        if let note = decision.note, let clipId {
            if loadedClipId == clipId { noteSaveStatus = .saving }
            onSaveNote(clipId, note, false)
        } else if loadedClipId == clipId && draftNote.dsTrimmed == noteFlusher.lastPersistedNote.dsTrimmed {
            noteSaveStatus = .idle
        }
    }
}
