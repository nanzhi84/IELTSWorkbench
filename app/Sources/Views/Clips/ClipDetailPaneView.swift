import AppKit
import IELTSData
import SwiftUI

/// Value-only note flush coordinator (zero SwiftUI struct captures) for off-MainActor `study_clips` note saves.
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
        activeClipId = clipId
        draftNote = draft
        lastPersistedNote = lastPersisted
        lastEnqueuedNote = ClipsHelpers.trimmed(lastPersisted)
        lastSaveError = error
        suppressNextFlush = false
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
        if activeClipId == clipId { lastEnqueuedNote = ClipsHelpers.trimmed(note) }
    }

    func markPersisted(_ note: String, for clipId: Int64) {
        failedDraftsByClipId.removeValue(forKey: clipId)
        guard activeClipId == clipId else { return }
        lastPersistedNote = note
        lastEnqueuedNote = ClipsHelpers.trimmed(note)
        lastSaveError = nil
    }

    func recordSaveFailure(_ errorMessage: String, for clipId: Int64, draftOverride: String? = nil) {
        let kept = draftOverride ?? (activeClipId == clipId ? draftNote : "")
        failedDraftsByClipId[clipId] = (kept, errorMessage)
        if activeClipId == clipId {
            draftNote = kept
            lastEnqueuedNote = ClipsHelpers.trimmed(lastPersistedNote)
            lastSaveError = errorMessage
        }
    }

    func clearFailedDraft(for clipId: Int64?) {
        guard let clipId else { return }
        failedDraftsByClipId.removeValue(forKey: clipId)
        if activeClipId == clipId { lastSaveError = nil }
    }

    func pendingSaveIfNeeded() -> (clipId: Int64, note: String)? {
        guard !suppressNextFlush, let clipId = activeClipId else { return nil }
        let trimmed = ClipsHelpers.trimmed(draftNote)
        return trimmed != lastEnqueuedNote ? (clipId, trimmed) : nil
    }

    func clear(ifMatching clipId: Int64?, discardFailedDraft: Bool = true) {
        if discardFailedDraft {
            if let clipId { failedDraftsByClipId.removeValue(forKey: clipId) } else { failedDraftsByClipId.removeAll() }
        }
        if clipId == nil || activeClipId == clipId { syncActive(clipId: nil, draft: "", lastPersisted: "") }
    }
}

/// Bounded cache of `PreparedClipConsolidationMetadata` registered with `ViewsMemoryCacheRegistry`.
private final class ClipPreparedMetadataCache: @unchecked Sendable {
    private struct Key: Hashable {
        let id: Int64
        let sel: String
        let ctx: String
        let s: Int
        let e: Int
    }
    static let shared = ClipPreparedMetadataCache()
    private let cache = BoundedClipCache<Key, PreparedClipConsolidationMetadata>(maxEntries: 64, registerPurge: false)
    private init() { ViewsMemoryCacheRegistry.shared.registerPurgeHandler { [weak self] in self?.cache.clear() } }

    func metadata(for clip: StudyClip) -> PreparedClipConsolidationMetadata {
        let key = Key(id: clip.id, sel: clip.selectedText, ctx: clip.contextSentence, s: clip.highlightStart, e: clip.highlightEnd)
        if let cached = cache.get(key) { return cached }
        let built = StudyClipConsolidationEngine.prepareMetadata(for: clip)
        cache.set(built, for: key)
        return built
    }
}

/// Right focused single-clip reading surface (§4.5).
struct ClipDetailPaneView: View, Equatable {
    let clip: StudyClip
    let speechAccent: ClipSpeechAccent
    let isActive: Bool
    let isPlayingTerm: Bool
    let isPlayingSentence: Bool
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
            && lhs.forceHeaderReveal == rhs.forceHeaderReveal
            && lhs.detailCommands === rhs.detailCommands && lhs.noteFlusher === rhs.noteFlusher
    }

    @Environment(\.colorScheme) private var colorScheme
    @State private var loadedClipId: Int64?
    @State private var draftNote = ""
    @State private var suppressNextBlurSave = false
    @State private var noteSaveError: String?
    @State private var noteDebounceTask: Task<Void, Never>?
    @State private var resolvedPhonetic: PhoneticFormatter.ParsedPronunciation?
    @State private var resolvedPhoneticKey = ""
    @State private var dictionaryLookupToken = 0
    @State private var isMoreMenuOpen = false
    @State private var isNoteFocused = false

    private static let topScrollAnchorId = "clips-detail-top-anchor"
    private var trimmedContextSentence: String { ClipsHelpers.trimmed(clip.contextSentence) }
    private var trimmedMeaning: String { ClipsHelpers.trimmed(clip.meaning) }
    private var displayedProgressLabel: String {
        let target = StudyClipConsolidationEngine.masteryTargetStreak
        return "\(clip.isMastered ? target : min(target, max(0, clip.recallStreak)))/\(target)"
    }

    var body: some View {
        let metadata = ClipPreparedMetadataCache.shared.metadata(for: clip)
        let selectedTerm = ClipsHelpers.headword(for: clip, metadata: metadata)
        let currentPhoneticKey = metadata.isFullSentence
            ? "" : LocalDictionaryPhonetics.lookupKey(for: selectedTerm, accent: speechAccent)
        let showsContext = metadata.isFullSentence || metadata.hasDistinctContextSentence

        ScrollViewReader { scrollProxy in
            ScrollView(.vertical) {
                VStack(spacing: 0) {
                    Color.clear.frame(height: 0).id(Self.topScrollAnchorId)
                    VStack(alignment: .leading, spacing: 0) {
                        if metadata.isFullSentence {
                            fullSentenceHeaderAndBody(metadata: metadata, selectedTerm: selectedTerm)
                        } else {
                            headerRow(metadata: metadata, selectedTerm: selectedTerm)
                            priorityRow.padding(.top, DS.Space.s3)
                            if metadata.hasDistinctContextSentence {
                                contextSentenceSection(metadata: metadata).padding(.top, DS.Space.s6)
                            }
                        }
                        if !trimmedMeaning.isEmpty {
                            Text(trimmedMeaning)
                                .font(DS.Font.body)
                                .foregroundStyle(DS.Color.ink)
                                .lineSpacing(DS.Font.lineSpacingBodyMultiline)
                                .fixedSize(horizontal: false, vertical: true)
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .textSelection(.enabled)
                                .padding(.top, showsContext ? DS.Space.s9 : DS.Space.s6)
                        }
                        personalNoteSection.padding(.top, (!trimmedMeaning.isEmpty || showsContext) ? DS.Space.s9 : DS.Space.s6)
                    }
                    .frame(maxWidth: DS.Layout.proseMaxWidth, alignment: .leading)
                    .padding(DS.Space.pageInset)
                    .frame(maxWidth: .infinity, alignment: .center)
                }
            }
            .background(DS.Color.canvas)
            .onAppear { loadClipState(clip) }
            .onDisappear { handleDisappear() }
            .task(id: currentPhoneticKey) { await resolvePhonetic(term: selectedTerm, key: currentPhoneticKey) }
            .onChange(of: isActive) { _, active in if !active { handleDeactivate() } }
            .onChange(of: clip.id) { _, _ in handleClipSwitch(scrollProxy: scrollProxy) }
            .onChange(of: draftNote) { _, newValue in
                guard let id = loadedClipId else { return }
                noteFlusher.updateDraft(newValue, for: id)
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
                if noteFlusher.activeClipId == loadedClipId, let failure = noteFlusher.lastSaveError { noteSaveError = failure }
            }
        }
    }

    // MARK: - Header & Body Sections

    private var progressLabel: some View {
        Text(displayedProgressLabel).font(DS.Font.bodyTabular).foregroundStyle(DS.Color.inkSecondary)
            .fixedSize().accessibilityLabel("巩固进度 \(displayedProgressLabel)")
    }

    private func updatePriorityIfChanged(_ next: StudyClipPriority) {
        if next != clip.priority { actions.onUpdatePriority(clip, next) }
    }

    private func flushNoteThen(_ action: (StudyClip) -> Void) {
        cancelNoteDebounce()
        flushPendingNoteIfNeeded(for: loadedClipId)
        action(clip)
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

    private func headerRow(metadata: PreparedClipConsolidationMetadata, selectedTerm: String) -> some View {
        let primarySpeakable = ClipsHelpers.speakablePrimaryText(for: clip, metadata: metadata)
        let ipa = LocalDictionaryPhonetics.shared.cachedOrResolved(
            for: selectedTerm, accent: speechAccent, resolvedKey: resolvedPhoneticKey, resolved: resolvedPhonetic
        )?.ipa
        return IntentRevealContainer(isSelectedOrActive: isPlayingTerm || isMoreMenuOpen || forceHeaderReveal) { isRevealed in
            ClipHeadwordBlock(
                headword: selectedTerm, phoneticIPA: ipa, dictionaryLookupToken: $dictionaryLookupToken,
                isPlayingAudio: isPlayingTerm, audioLabel: isPlayingTerm ? "停止朗读" : "朗读",
                audioTooltip: isPlayingTerm ? "停止朗读 ⌘R" : "朗读 ⌘R", lookupTooltip: "查词 ⌘D",
                isControlsRevealed: isRevealed, actionsPlacement: .inline,
                onPlayAudio: { onPlayTerm(primarySpeakable, false) },
                extraActions: {
                    moreActionsButton(
                        isFullSentence: false, hasDistinctContextSentence: metadata.hasDistinctContextSentence,
                        primarySpeakable: primarySpeakable
                    )
                },
                trailing: { progressLabel }
            )
        }
    }

    private func fullSentenceHeaderAndBody(metadata: PreparedClipConsolidationMetadata, selectedTerm: String) -> some View {
        let primarySpeakable = ClipsHelpers.speakablePrimaryText(for: clip, metadata: metadata)
        return IntentRevealContainer(isSelectedOrActive: isPlayingTerm || isMoreMenuOpen || forceHeaderReveal) { isRevealed in
            VStack(alignment: .leading, spacing: 0) {
                HStack(alignment: .center, spacing: DS.Space.s3) {
                    priorityRow
                    HStack(alignment: .center, spacing: DS.Space.iconSlotClusterSpacing) {
                        DSIconButton(
                            .volumeHigh, label: isPlayingTerm ? "停止朗读" : "朗读",
                            tooltip: isPlayingTerm ? "停止朗读 ⌘R" : "朗读 ⌘R",
                            layout: .compactSlot, iconSize: .body, isAccented: isPlayingTerm
                        ) { onPlayTerm(primarySpeakable, true) }
                        moreActionsButton(isFullSentence: true, hasDistinctContextSentence: false, primarySpeakable: primarySpeakable)
                    }
                    .fixedSize()
                    .intentReveal(isVisible: isRevealed)
                    Spacer(minLength: DS.Space.s4)
                    progressLabel
                }
                ClipContextSentenceRow(
                    isFullSentence: true, plainSentence: trimmedContextSentence.isEmpty ? selectedTerm : clip.contextSentence
                )
                .background(SystemDictionaryLookupAnchor(term: selectedTerm, triggerToken: $dictionaryLookupToken).allowsHitTesting(false))
                .padding(.top, DS.Space.s4)
            }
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
        .accessibilityLabel("权重 \(clip.priority.displayName)，点击修改")
    }

    private func contextSentenceSection(metadata: PreparedClipConsolidationMetadata) -> some View {
        let highlighted = ClipContextHighlighter.highlightedSentence(for: clip, colorScheme: colorScheme, metadata: metadata)
        return IntentRevealContainer(isSelectedOrActive: isPlayingSentence || forceHeaderReveal) { isRevealed in
            ClipContextSentenceRow(
                isFullSentence: false,
                plainSentence: trimmedContextSentence.isEmpty ? metadata.display.selectedText : clip.contextSentence,
                highlightedSentence: highlighted, showsAudioButton: !trimmedContextSentence.isEmpty,
                isPlayingAudio: isPlayingSentence,
                audioLabel: isPlayingSentence ? "停止朗读原句" : "朗读原句",
                audioTooltip: isPlayingSentence ? "停止朗读 ⇧⌘R" : "朗读原句 ⇧⌘R",
                isAudioRevealed: isRevealed, onPlayAudio: { onPlaySentence(trimmedContextSentence) }
            )
        }
    }

    private var personalNoteSection: some View {
        VStack(alignment: .leading, spacing: DS.Space.s2) {
            ClipsMultilineNoteEditor(
                text: $draftNote, placeholder: "备注", lineSpacing: DS.Font.lineSpacingBodyMultiline,
                minHeight: 48, maxHeight: 200, isFocused: $isNoteFocused, isInteractionEnabled: isActive,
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
                    }
                }
            }
        }
    }

    // MARK: - Lifecycle & Debounced Async Note Persistence Helpers

    private func handleDisappear() {
        cancelNoteDebounce()
        if let pending = noteFlusher.pendingSaveIfNeeded() {
            noteFlusher.markEnqueued(pending.note, for: pending.clipId)
            onSaveNote(pending.clipId, pending.note, true)
        }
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
        if let prevId = loadedClipId, prevId != clip.id { flushPendingNoteIfNeeded(for: prevId) }
        let wasFocused = isNoteFocused
        if wasFocused {
            isNoteFocused = false
            ClipsOverlayHelpers.clearFirstResponder()
        }
        loadClipState(clip)
        if wasFocused { suppressNextBlurSave = true }
        var tx = Transaction()
        tx.disablesAnimations = true
        withTransaction(tx) { scrollProxy.scrollTo(Self.topScrollAnchorId, anchor: .top) }
    }

    private func resolvePhonetic(term: String, key: String) async {
        guard !key.isEmpty else {
            resolvedPhonetic = nil
            resolvedPhoneticKey = ""
            return
        }
        let fetched = await LocalDictionaryPhonetics.shared.resolvePronunciation(for: term, preferredAccent: speechAccent)
        guard !Task.isCancelled else { return }
        resolvedPhonetic = fetched
        resolvedPhoneticKey = key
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
        loadedClipId = target.id
        suppressNextBlurSave = false
        let loaded = noteFlusher.load(clip: target)
        draftNote = loaded.draft
        noteSaveError = loaded.error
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
        guard let clipId, !noteFlusher.suppressNextFlush else { return }
        let trimmedNew = ClipsHelpers.trimmed(draftNote)
        let trimmedPersisted = ClipsHelpers.trimmed(noteFlusher.lastPersistedNote)
        let baseline = force ? trimmedPersisted : noteFlusher.lastEnqueuedNote
        guard trimmedNew != baseline else {
            if loadedClipId == clipId && !force { noteSaveError = nil }
            if trimmedNew == trimmedPersisted { noteFlusher.clearFailedDraft(for: clipId) }
            return
        }
        if loadedClipId == clipId { noteSaveError = nil }
        noteFlusher.markEnqueued(trimmedNew, for: clipId)
        onSaveNote(clipId, trimmedNew, false)
    }
}
