import AppKit
import IELTSData
import SwiftUI

public enum SelectionClipPresentationMode: Equatable, Sendable { case hover, pinned }

@MainActor
public final class SelectionClipMutationChain {
    private var lastTask: Task<Void, Never>?
    public init() {}

    public func enqueue(_ operation: @escaping @MainActor () async -> Void) {
        let previous = lastTask
        lastTask = Task { @MainActor in
            await previous?.value
            await operation()
        }
    }
}

public struct SelectionClipOptimisticHooks {
    public let confirm: () -> Void
    public let rollback: () -> Void

    public init(confirm: @escaping () -> Void = {}, rollback: @escaping () -> Void = {}) {
        self.confirm = confirm
        self.rollback = rollback
    }
}

@MainActor
public final class SelectionClipHostBox: ObservableObject {
    public let controller = SelectionClipHostController()
    public init() {}
}

@MainActor
public final class SelectionClipHostController: ObservableObject {
    private static let hoverOpenDelayNs: UInt64 = 120_000_000
    private static let hoverTargetExitGraceNs: UInt64 = 200_000_000
    private static let hoverPopoverExitGraceNs: UInt64 = 180_000_000
    private static weak var activeHoverController: SelectionClipHostController?

    @Published public var activeDraft: SelectionClipDraft?
    @Published public var note = ""
    @Published public private(set) var presentationMode: SelectionClipPresentationMode = .pinned
    @Published public private(set) var isActiveDraftClipped = false
    @Published public private(set) var statusMessage: String?
    @Published public private(set) var isStatusError = false
    public private(set) var lastSavedSelectedText: String?
    public private(set) var lastRemovedSelectedText: String?
    public weak var observabilityRecorder: ObservabilityRecorder?
    public var pendingSaveTrigger: String?
    public var mutationChain = SelectionClipMutationChain()
    public var isDraftClipped: ((SelectionClipDraft) -> Bool)?

    private var statusDismissTask: Task<Void, Never>?
    private var hoverOpenTask: Task<Void, Never>?
    private var hoverCloseTask: Task<Void, Never>?
    private var isPointerOverHoverTarget = false
    private var isPointerInsidePopover = false
    private weak var hoverSourceTextView: ReviewSelectableNSTextView?
    private weak var pendingHoverOpenTextView: ReviewSelectableNSTextView?
    private var hoverSourceRange: NSRange?
    private var hoverObservers: [NSObjectProtocol] = []
    private var sessionSavedKeys: Set<String> = []

    deinit {
        statusDismissTask?.cancel()
        hoverOpenTask?.cancel()
        hoverCloseTask?.cancel()
        hoverObservers.forEach(NotificationCenter.default.removeObserver)
    }

    public func present(_ draft: SelectionClipDraft?, saveTrigger: String? = nil) {
        guard let draft else { return dismiss() }
        dismissOtherPaneHover()
        clearHover(clearSource: true, resetDraft: false)
        pendingSaveTrigger = saveTrigger
        if activeDraft?.selectedText != draft.selectedText || activeDraft?.contextSentence != draft.contextSentence,
           note != draft.note { note = draft.note }
        setPublished(draft: draft, mode: .pinned, clipped: resolvedIsClipped(draft))
    }

    public func clearSessionSaved(for draft: SelectionClipDraft) {
        let key = Self.clipKey(draft)
        let resolved = Self.resolvedSelectedText(for: draft)
        let resolvedKey = Self.clipKey(selectedText: resolved, contextSentence: draft.contextSentence)
        sessionSavedKeys.remove(key)
        sessionSavedKeys.remove(resolvedKey)
        if lastSavedSelectedText == draft.selectedText || lastSavedSelectedText == resolved {
            lastSavedSelectedText = nil
        }
    }

    public static func resolvedSelectedText(for draft: SelectionClipDraft) -> String {
        let rawSelected = draft.selectedText.dsTrimmed
        let cleanContext = draft.contextSentence.dsTrimmed
        guard !rawSelected.isEmpty, !cleanContext.isEmpty else { return rawSelected }
        let resolved = StudyClip.resolveDisplaySelection(
            selectedText: rawSelected, contextSentence: cleanContext,
            start: draft.highlightStart, end: draft.highlightEnd
        )
        return resolved.selectedText.dsNonEmpty ?? rawSelected
    }

    public func dismiss() {
        pendingSaveTrigger = nil
        clearHover(clearSource: true, resetDraft: true)
    }

    public func pinActiveDraft() {
        detachHoverPresentation()
        if presentationMode != .pinned { presentationMode = .pinned }
    }

    public func setPointerInsidePopover(_ isInside: Bool) {
        guard isPointerInsidePopover != isInside else { return }
        isPointerInsidePopover = isInside
        if isInside { cancelHoverClose() }
        else if presentationMode == .hover, activeDraft != nil, !isPointerOverHoverTarget {
            scheduleHoverClose(delayNs: Self.hoverPopoverExitGraceNs)
        }
    }

    internal static func encodeClipInputContent(
        selectedText: String,
        contextSentence: String,
        note: String,
        meaning: String,
        sourceTest: String
    ) -> String {
        let payload: [String: String] = [
            "selected_text": selectedText,
            "context_sentence": contextSentence,
            "note": note,
            "meaning": meaning,
            "source_test": sourceTest,
        ]
        guard let data = try? JSONSerialization.data(withJSONObject: payload, options: [.sortedKeys]),
              let json = String(data: data, encoding: .utf8) else {
            return selectedText
        }
        return json
    }

    @discardableResult
    public func save(
        _ draft: SelectionClipDraft, note overrideNote: String? = nil, databaseManager: DatabaseManager,
        trigger: String? = nil,
        onSaved: (() -> Void)? = nil, onError: ((String) -> Void)? = nil,
        onOptimisticSave: ((String) -> Void)? = nil, onSaveRollback: ((String) -> Void)? = nil
    ) -> Bool {
        let key = Self.clipKey(draft)
        let matchesActive = activeDraft.map { Self.clipKey($0) == key } ?? false
        let resolvedNote = overrideNote ?? (matchesActive ? note : draft.note)
        let resolvedMeaning = draft.meaning.dsNonEmpty ?? (matchesActive ? (activeDraft?.meaning.dsTrimmed ?? "") : "")
        guard draft.selectedText.dsNonEmpty != nil else { return false }

        let effectiveSelected = Self.resolvedSelectedText(for: draft)
        let resolvedKey = Self.clipKey(selectedText: effectiveSelected, contextSentence: draft.contextSentence)
        let effectiveTrigger = trigger ?? pendingSaveTrigger ?? (presentationMode == .hover ? "hover_popover" : "popover")
        let recorder = observabilityRecorder ?? ObservabilityLifecycleBridge.shared.recorder
        let startNs = RuntimePerfSampler.monotonicUptimeNanoseconds()
        let hasNote = !resolvedNote.dsTrimmed.isEmpty
        let wasSaved = sessionSavedKeys.contains(key) || sessionSavedKeys.contains(resolvedKey)
        let selectedText = draft.selectedText
        if sessionSavedKeys.count >= 256 { sessionSavedKeys.removeAll(keepingCapacity: true) }
        sessionSavedKeys.insert(key)
        sessionSavedKeys.insert(resolvedKey)
        lastSavedSelectedText = effectiveSelected
        dismiss()
        showStatus("已收入")
        onOptimisticSave?(effectiveSelected)

        let traceSpan = recorder?.startTrace(
            name: "selection_clip_save", kind: .userAction,
            attributes: ["skill": draft.skill.rawValue, "trigger": effectiveTrigger]
        )
        let activeTrace = traceSpan?.context
        ObsTraceScope.withTrace(activeTrace) {
            mutationChain.enqueue { [weak self] in
                let saveResult = await Task.detached(priority: .userInitiated) {
                    ObsTraceScope.withTrace(activeTrace) {
                        Result {
                            let res = try databaseManager.upsertStudyClip(
                                selectedText: selectedText, contextSentence: draft.contextSentence,
                                highlightStart: draft.highlightStart, highlightEnd: draft.highlightEnd,
                                note: resolvedNote,
                                meaning: resolvedMeaning,
                                skill: draft.skill, sourceTest: draft.sourceTest, sourceURL: draft.sourceURL
                            )
                            return (id: res.id, inserted: res.inserted)
                        }
                    }
                }.value

                let elapsedMs = Double(RuntimePerfSampler.monotonicUptimeNanoseconds() &- startNs) / 1_000_000.0
                ObsTraceScope.withTrace(activeTrace) {
                    switch saveResult {
                    case .success(let saved):
                        _ = traceSpan?.end(status: .ok)
                        self?.lastSavedSelectedText = effectiveSelected
                        recorder?.recordOptimisticUpdate(
                            action: "clip_save", entityType: "study_clip", entityId: "\(saved.id)",
                            outcome: .committed, durationMs: elapsedMs,
                            extra: [
                                "skill": draft.skill.rawValue,
                                "inserted": saved.inserted ? "1" : "0",
                                "trigger": effectiveTrigger,
                            ]
                        )
                        recorder?.recordUIEvent(
                            type: .clipSave, entityType: "study_clip", entityId: "\(saved.id)",
                            meta: [
                                "skill": draft.skill.rawValue,
                                "inserted": saved.inserted ? "1" : "0",
                                "has_note": hasNote ? "1" : "0",
                                "trigger": effectiveTrigger,
                            ]
                        )
                        recorder?.recordInputEvent(
                            surface: "selection_clip",
                            fieldName: "clip_save",
                            action: saved.inserted ? "save" : "update",
                            contentText: Self.encodeClipInputContent(
                                selectedText: effectiveSelected,
                                contextSentence: draft.contextSentence,
                                note: resolvedNote,
                                meaning: resolvedMeaning,
                                sourceTest: draft.sourceTest
                            ),
                            previousText: nil,
                            entityType: "study_clip",
                            entityId: "\(saved.id)",
                            trigger: effectiveTrigger,
                            outcome: saved.inserted ? "inserted" : "updated",
                            meta: [
                                "skill": draft.skill.rawValue,
                                "has_note": hasNote ? "1" : "0",
                                "source_test": draft.sourceTest,
                            ]
                        )
                        onSaved?()
                        if !saved.inserted { self?.showStatus("已更新") }
                    case .failure(let error):
                        _ = traceSpan?.end(status: .error, attributes: ["error": error.localizedDescription])
                        let detail = ObsSanitizer.sanitizeText(error.localizedDescription, maxLength: 256)
                        ObsLog.ui.error(
                            "[SelectionClipHost] clip save failed (skill=\(draft.skill.rawValue, privacy: .public), trigger=\(effectiveTrigger, privacy: .public)): \(detail, privacy: .public)"
                        )
                        recorder?.recordOptimisticUpdate(
                            action: "clip_save", entityType: "study_clip", entityId: "clip_save_failed",
                            outcome: .rolledBack, durationMs: elapsedMs,
                            errorCategory: .database, errorMessage: detail,
                            extra: ["skill": draft.skill.rawValue, "trigger": effectiveTrigger]
                        )
                        recorder?.recordUIEvent(
                            type: .uiError, entityType: "selection_clip", entityId: "clip_save_failed",
                            meta: [
                                "source_module": "selection_clip", "source": "selection_clip",
                                "code": "clip_save_failed", "skill": draft.skill.rawValue,
                                "trigger": effectiveTrigger, "message": detail,
                            ]
                        )
                        if !wasSaved {
                            self?.sessionSavedKeys.remove(key)
                            self?.sessionSavedKeys.remove(resolvedKey)
                            if self?.lastSavedSelectedText == effectiveSelected { self?.lastSavedSelectedText = nil }
                        }
                        onSaveRollback?(effectiveSelected)
                        if let onError {
                            self?.clearStatus()
                            onError(error.localizedDescription)
                        } else {
                            self?.showErrorInternal("保存词句失败：\(error.localizedDescription)", recordTelemetry: false)
                        }
                    }
                }
            }
        }
        return true
    }

    @discardableResult
    public func remove(
        _ draft: SelectionClipDraft, databaseManager: DatabaseManager,
        scope: StudyClipMatchScope = .exactContext, trigger: String? = nil,
        onRemoved: (() -> Void)? = nil, onError: ((String) -> Void)? = nil,
        onOptimisticRemove: ((String) -> Void)? = nil, onRemoveRollback: ((String) -> Void)? = nil
    ) -> Bool {
        guard draft.selectedText.dsNonEmpty != nil else { return false }
        let effectiveSelected = Self.resolvedSelectedText(for: draft)
        let key = Self.clipKey(draft)
        let resolvedKey = Self.clipKey(selectedText: effectiveSelected, contextSentence: draft.contextSentence)
        let effectiveTrigger = trigger ?? pendingSaveTrigger ?? (presentationMode == .hover ? "hover_popover" : "popover")
        let recorder = observabilityRecorder ?? ObservabilityLifecycleBridge.shared.recorder
        let startNs = RuntimePerfSampler.monotonicUptimeNanoseconds()
        let wasSaved = sessionSavedKeys.contains(key) || sessionSavedKeys.contains(resolvedKey)
        sessionSavedKeys.remove(key)
        sessionSavedKeys.remove(resolvedKey)
        if lastSavedSelectedText == draft.selectedText || lastSavedSelectedText == effectiveSelected {
            lastSavedSelectedText = nil
        }
        lastRemovedSelectedText = effectiveSelected
        dismiss()
        showStatus("已取消收录")
        onOptimisticRemove?(effectiveSelected)

        let traceSpan = recorder?.startTrace(
            name: "selection_clip_remove", kind: .userAction,
            attributes: ["skill": draft.skill.rawValue, "trigger": effectiveTrigger]
        )
        let activeTrace = traceSpan?.context
        ObsTraceScope.withTrace(activeTrace) {
            mutationChain.enqueue { [weak self] in
                let removeResult = await Task.detached(priority: .userInitiated) {
                    ObsTraceScope.withTrace(activeTrace) {
                        Result {
                            try databaseManager.deleteStudyClip(
                                selectedText: draft.selectedText, contextSentence: draft.contextSentence,
                                highlightStart: draft.highlightStart, highlightEnd: draft.highlightEnd, scope: scope
                            )
                        }
                    }
                }.value

                let elapsedMs = Double(RuntimePerfSampler.monotonicUptimeNanoseconds() &- startNs) / 1_000_000.0
                ObsTraceScope.withTrace(activeTrace) {
                    switch removeResult {
                    case .success(let deletedIds):
                        _ = traceSpan?.end(status: .ok)
                        self?.lastRemovedSelectedText = effectiveSelected
                        let entityId = deletedIds.first.map(String.init) ?? "none"
                        recorder?.recordOptimisticUpdate(
                            action: "clip_remove", entityType: "study_clip", entityId: entityId,
                            outcome: .committed, durationMs: elapsedMs,
                            extra: [
                                "skill": draft.skill.rawValue,
                                "deleted_count": "\(deletedIds.count)",
                                "trigger": effectiveTrigger,
                            ]
                        )
                        recorder?.recordUIEvent(
                            type: .clipAction, entityType: "study_clip", entityId: entityId,
                            meta: [
                                "action": "unclip",
                                "skill": draft.skill.rawValue,
                                "deleted_count": "\(deletedIds.count)",
                                "trigger": effectiveTrigger,
                            ]
                        )
                        recorder?.recordInputEvent(
                            surface: "selection_clip",
                            fieldName: "clip_unclip",
                            action: "unclip",
                            contentText: Self.encodeClipInputContent(
                                selectedText: effectiveSelected,
                                contextSentence: draft.contextSentence,
                                note: draft.note,
                                meaning: draft.meaning,
                                sourceTest: draft.sourceTest
                            ),
                            previousText: nil,
                            entityType: "study_clip",
                            entityId: entityId,
                            trigger: effectiveTrigger,
                            outcome: "deleted",
                            meta: [
                                "skill": draft.skill.rawValue,
                                "deleted_count": "\(deletedIds.count)",
                                "source_test": draft.sourceTest,
                            ]
                        )
                        onRemoved?()
                    case .failure(let error):
                        _ = traceSpan?.end(status: .error, attributes: ["error": error.localizedDescription])
                        let detail = ObsSanitizer.sanitizeText(error.localizedDescription, maxLength: 256)
                        ObsLog.ui.error(
                            "[SelectionClipHost] clip remove failed (skill=\(draft.skill.rawValue, privacy: .public), trigger=\(effectiveTrigger, privacy: .public)): \(detail, privacy: .public)"
                        )
                        recorder?.recordOptimisticUpdate(
                            action: "clip_remove", entityType: "study_clip", entityId: "clip_remove_failed",
                            outcome: .rolledBack, durationMs: elapsedMs,
                            errorCategory: .database, errorMessage: detail,
                            extra: ["skill": draft.skill.rawValue, "trigger": effectiveTrigger]
                        )
                        recorder?.recordUIEvent(
                            type: .uiError, entityType: "selection_clip", entityId: "clip_remove_failed",
                            meta: [
                                "source_module": "selection_clip", "source": "selection_clip",
                                "code": "clip_remove_failed", "skill": draft.skill.rawValue,
                                "trigger": effectiveTrigger, "message": detail,
                            ]
                        )
                        if wasSaved {
                            self?.sessionSavedKeys.insert(key)
                            self?.sessionSavedKeys.insert(resolvedKey)
                        }
                        onRemoveRollback?(effectiveSelected)
                        if let onError {
                            self?.clearStatus()
                            onError(error.localizedDescription)
                        } else {
                            self?.showErrorInternal("取消收录失败：\(error.localizedDescription)", recordTelemetry: false)
                        }
                    }
                }
            }
        }
        return true
    }

    public func showStatus(_ message: String) { showFeedback(message, isError: false, durationNs: 1_400_000_000) }

    public func showError(_ message: String) { showErrorInternal(message, recordTelemetry: true) }

    private func showErrorInternal(_ message: String, recordTelemetry: Bool) {
        if recordTelemetry, let trimmed = message.dsNonEmpty {
            let detail = ObsSanitizer.sanitizeText(trimmed, maxLength: 256)
            ObsLog.ui.error("[SelectionClipHost] \(detail, privacy: .public)")
            observabilityRecorder?.recordUIEvent(
                type: .uiError, entityType: "selection_clip", entityId: "clip_host_error",
                meta: [
                    "source_module": "selection_clip", "source": "selection_clip",
                    "code": "clip_host_error", "message": detail,
                ]
            )
        }
        showFeedback(message, isError: true, durationNs: 4_000_000_000)
    }

    private func clearStatus() {
        statusDismissTask?.cancel()
        statusDismissTask = nil
        if statusMessage != nil { statusMessage = nil }
        if isStatusError { isStatusError = false }
    }

    private func showFeedback(_ message: String, isError: Bool, durationNs: UInt64) {
        guard let trimmed = message.dsNonEmpty else { return }
        statusDismissTask?.cancel()
        if isStatusError != isError { isStatusError = isError }
        if statusMessage != trimmed { statusMessage = trimmed }
        statusDismissTask = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: durationNs)
            guard !Task.isCancelled else { return }
            self?.clearStatus()
        }
    }

    private func setPublished(draft: SelectionClipDraft?, mode: SelectionClipPresentationMode, clipped: Bool) {
        if presentationMode != mode { presentationMode = mode }
        if isActiveDraftClipped != clipped { isActiveDraftClipped = clipped }
        if activeDraft != draft { activeDraft = draft }
    }

    private func cancelHoverOpen() {
        hoverOpenTask?.cancel()
        hoverOpenTask = nil
        pendingHoverOpenTextView = nil
    }

    private func cancelHoverClose() {
        hoverCloseTask?.cancel()
        hoverCloseTask = nil
    }

    private func clearHoverSource() {
        hoverSourceTextView?.setActiveCardClippableRange(nil)
        hoverSourceTextView = nil
        hoverSourceRange = nil
    }

    private func detachHoverPresentation() {
        cancelHoverOpen()
        cancelHoverClose()
        if !hoverObservers.isEmpty {
            hoverObservers.forEach(NotificationCenter.default.removeObserver)
            hoverObservers.removeAll(keepingCapacity: false)
        }
        if Self.activeHoverController === self { Self.activeHoverController = nil }
    }

    private func clearHover(clearSource: Bool, resetDraft: Bool) {
        detachHoverPresentation()
        isPointerOverHoverTarget = false
        isPointerInsidePopover = false
        if clearSource { clearHoverSource() }
        if resetDraft {
            if !note.isEmpty { note = "" }
            setPublished(draft: nil, mode: .pinned, clipped: false)
        }
    }

    private func setHoverSource(_ textView: ReviewSelectableNSTextView, range: NSRange) {
        if hoverSourceTextView !== textView { hoverSourceTextView?.setActiveCardClippableRange(nil) }
        hoverSourceTextView = textView
        hoverSourceRange = range
        textView.setActiveCardClippableRange(range)
    }

    private func dismissOtherPaneHover() {
        if let other = Self.activeHoverController, other !== self {
            other.dismissHoverPreviewIfNeeded(reason: .otherPaneActive)
        }
    }

    private func applyHoverDraft(
        _ draft: SelectionClipDraft, sourceTextView: ReviewSelectableNSTextView, targetRange: NSRange, isClipped: Bool
    ) {
        dismissOtherPaneHover()
        setHoverSource(sourceTextView, range: targetRange)
        Self.activeHoverController = self
        if hoverObservers.isEmpty {
            let specs: [(Notification.Name, ReviewHoverDismissReason)] = [
                (NSWindow.didResignKeyNotification, .windowResigned),
                (NSApplication.didResignActiveNotification, .windowResigned),
                (NSScrollView.willStartLiveScrollNotification, .scroll),
            ]
            hoverObservers = specs.map { name, reason in
                NotificationCenter.default.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                    Task { @MainActor in self?.dismissHoverPreviewIfNeeded(reason: reason) }
                }
            }
        }
        if !note.isEmpty { note = "" }
        setPublished(draft: draft, mode: .hover, clipped: isClipped)
    }

    private func scheduleHoverClose(delayNs: UInt64) {
        hoverCloseTask?.cancel()
        hoverCloseTask = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: delayNs)
            guard !Task.isCancelled, let self,
                  self.presentationMode == .hover, !self.isPointerInsidePopover, !self.isPointerOverHoverTarget else { return }
            self.clearHover(clearSource: true, resetDraft: true)
        }
    }

    private func resolvedIsClipped(_ draft: SelectionClipDraft, fallback: Bool = false) -> Bool {
        if let isDraftClipped { return isDraftClipped(draft) }
        let resolved = Self.resolvedSelectedText(for: draft)
        return fallback
            || sessionSavedKeys.contains(Self.clipKey(draft))
            || sessionSavedKeys.contains(Self.clipKey(selectedText: resolved, contextSentence: draft.contextSentence))
    }

    private static func clipKey(_ draft: SelectionClipDraft) -> String {
        clipKey(selectedText: draft.selectedText, contextSentence: draft.contextSentence)
    }

    private static func clipKey(selectedText: String, contextSentence: String) -> String {
        "\(selectedText.dsTrimmed.lowercased())\u{0}\(contextSentence.dsTrimmed.lowercased())"
    }
}

extension SelectionClipHostController: ReviewClipHoverSink {
    public func handleClippableTargetHover(
        payload: ReviewClipSelectionPayload, sourceTextView: ReviewSelectableNSTextView,
        targetRange: NSRange, isAlreadyClipped: Bool, context: ReviewClipTargetContext
    ) {
        guard !sourceTextView.isHiddenOrHasHiddenAncestor, sourceTextView.window?.isKeyWindow == true else { return }
        cancelHoverClose()
        isPointerOverHoverTarget = true
        if presentationMode == .pinned && activeDraft != nil { return }

        let draft = payload.toSelectionClipDraft(skill: context.skill, sourceTest: context.sourceTest, sourceURL: context.sourceURL)
        let clipped = resolvedIsClipped(draft, fallback: isAlreadyClipped)
        if presentationMode == .hover && activeDraft != nil {
            cancelHoverOpen()
            if hoverSourceTextView === sourceTextView && hoverSourceRange == targetRange {
                if isActiveDraftClipped != clipped { isActiveDraftClipped = clipped }
                return
            }
            return applyHoverDraft(draft, sourceTextView: sourceTextView, targetRange: targetRange, isClipped: clipped)
        }

        hoverOpenTask?.cancel()
        pendingHoverOpenTextView = sourceTextView
        hoverOpenTask = Task { @MainActor [weak self, weak sourceTextView] in
            try? await Task.sleep(nanoseconds: Self.hoverOpenDelayNs)
            guard !Task.isCancelled, let self, let textView = sourceTextView,
                  self.pendingHoverOpenTextView === textView, self.isPointerOverHoverTarget, self.activeDraft == nil,
                  !textView.isHiddenOrHasHiddenAncestor, textView.window?.isKeyWindow == true,
                  textView.selectedRange().length == 0 else { return }
            self.pendingHoverOpenTextView = nil
            self.applyHoverDraft(draft, sourceTextView: textView, targetRange: targetRange, isClipped: clipped)
        }
    }

    public func handleClippableTargetHoverExit(sourceTextView: ReviewSelectableNSTextView) {
        if pendingHoverOpenTextView === sourceTextView { cancelHoverOpen() }
        if hoverSourceTextView === sourceTextView || (hoverSourceTextView == nil && pendingHoverOpenTextView == nil) {
            isPointerOverHoverTarget = false
        }
        guard presentationMode == .hover, activeDraft != nil,
              hoverSourceTextView === sourceTextView, !isPointerInsidePopover else { return }
        scheduleHoverClose(delayNs: Self.hoverTargetExitGraceNs)
    }

    public func handleClippableTargetClick(
        payload: ReviewClipSelectionPayload, sourceTextView: ReviewSelectableNSTextView,
        targetRange: NSRange, isAlreadyClipped: Bool, context: ReviewClipTargetContext
    ) {
        guard !sourceTextView.isHiddenOrHasHiddenAncestor else { return }
        detachHoverPresentation()
        isPointerOverHoverTarget = true
        if presentationMode == .pinned, activeDraft != nil,
           hoverSourceTextView === sourceTextView, hoverSourceRange == targetRange { return dismiss() }
        dismissOtherPaneHover()
        setHoverSource(sourceTextView, range: targetRange)
        let draft = payload.toSelectionClipDraft(skill: context.skill, sourceTest: context.sourceTest, sourceURL: context.sourceURL)
        if activeDraft?.selectedText != draft.selectedText || activeDraft?.contextSentence != draft.contextSentence,
           note != draft.note { note = draft.note }
        setPublished(draft: draft, mode: .pinned, clipped: resolvedIsClipped(draft, fallback: isAlreadyClipped))
    }

    public func dismissHoverPreviewIfNeeded(reason: ReviewHoverDismissReason) {
        cancelHoverOpen()
        cancelHoverClose()
        guard presentationMode == .hover && activeDraft != nil else {
            if reason == .dismantle { clearHoverSource() }
            return
        }
        clearHover(clearSource: true, resetDraft: true)
    }
}

public struct SelectionClipHostOverlay: View {
    @ObservedObject var controller: SelectionClipHostController
    var databaseManager: DatabaseManager
    var observabilityRecorder: ObservabilityRecorder? = nil
    var isSuppressed: Bool = false
    var deleteScope: StudyClipMatchScope = .exactContext
    var isDraftClipped: ((SelectionClipDraft) -> Bool)? = nil
    var onLookUp: (SelectionClipDraft) -> Void
    var onToggleHighlight: ((SelectionClipDraft) -> Void)? = nil
    var onClearSelection: () -> Void = {}
    var onClipSaved: () -> Void = {}
    var onClipRemoved: () -> Void = {}
    var onError: ((String) -> Void)? = nil
    var onRemoveError: ((String) -> Void)? = nil
    var onOptimisticSave: ((String) -> Void)? = nil
    var onSaveRollback: ((String) -> Void)? = nil
    var onBeginOptimisticSave: ((String) -> SelectionClipOptimisticHooks)? = nil
    var onBeginOptimisticRemove: ((String) -> SelectionClipOptimisticHooks)? = nil

    @State private var viewportSize: CGSize = .zero
    @State private var popoverMeasuredHeight: CGFloat = SelectionPopoverPlacement.fallbackHeight
    @State private var measuredHeightKey = ""
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.isIntentRevealActive) private var isSurfaceActive
    @Environment(\.observabilityRecorder) private var envObservabilityRecorder

    private var resolvedRecorder: ObservabilityRecorder? {
        observabilityRecorder ?? envObservabilityRecorder ?? ObservabilityLifecycleBridge.shared.recorder
    }
    private var displayedDraft: SelectionClipDraft? { (!isSuppressed && isSurfaceActive) ? controller.activeDraft : nil }

    public var body: some View {
        ZStack(alignment: .topLeading) {
            Color.clear.allowsHitTesting(false).onSizeChange { size in
                guard size.width.isFinite, size.height.isFinite, size.width > 0, size.height > 0,
                      abs(viewportSize.width - size.width) >= 0.5 || abs(viewportSize.height - size.height) >= 0.5 else { return }
                viewportSize = size
            }
            if let draft = displayedDraft {
                let draftKey = "\(draft.selectedText)\u{0}\(draft.meaning)\u{0}\(draft.contextSentence)"
                let resolvedHeight = measuredHeightKey == draftKey
                    ? popoverMeasuredHeight : SelectionPopoverPlacement.estimatedHeight(for: draft)
                let placement = SelectionPopoverPlacement.compute(for: draft, in: viewportSize, popoverHeight: resolvedHeight)
                popoverView(draft: draft, draftKey: draftKey, placement: placement)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .overlay(alignment: .bottom) {
            if let message = controller.statusMessage {
                DSStatusPill(message: message, kind: controller.isStatusError ? .error : .success)
                    .padding(.bottom, DS.Space.s6).allowsHitTesting(false)
                    .transition(reduceMotion ? .opacity : .opacity.combined(with: .move(edge: .bottom)))
            }
        }
        .animation(reduceMotion ? nil : .easeOut(duration: DS.Motion.reveal), value: displayedDraft != nil)
        .animation(reduceMotion ? nil : .easeOut(duration: 0.18), value: controller.statusMessage)
        .onAppear {
            if let recorder = resolvedRecorder { controller.observabilityRecorder = recorder }
            controller.isDraftClipped = isDraftClipped
        }
        .onChange(of: isSurfaceActive) { _, active in
            if active, let recorder = resolvedRecorder { controller.observabilityRecorder = recorder }
            if active { controller.isDraftClipped = isDraftClipped }
            if !active { controller.dismiss() }
        }
        .onChange(of: isSuppressed) { _, suppressed in
            if suppressed { controller.dismissHoverPreviewIfNeeded(reason: .otherPaneActive) }
        }
    }

    private func popoverView(draft: SelectionClipDraft, draftKey: String, placement: SelectionPopoverPlacement) -> some View {
        let effectiveClipped = isDraftClipped?(draft) ?? controller.isActiveDraftClipped
        return SelectionClipPopoverView(
            draft: draft, note: $controller.note, popoverWidth: placement.width,
            isAlreadyClipped: effectiveClipped, isHoverPreview: controller.presentationMode == .hover,
            onPinInteraction: controller.pinActiveDraft,
            onLookUp: {
                controller.pinActiveDraft()
                onLookUp(draft)
            },
            onToggleHighlight: onToggleHighlight.map { handler in
                {
                    let noteSnapshot = controller.note
                    if !controller.note.isEmpty { controller.note = "" }
                    let action = draft.overlapsHighlight ? "unhighlight" : "highlight"
                    let effectiveSelected = SelectionClipHostController.resolvedSelectedText(for: draft)
                    resolvedRecorder?.recordInputEvent(
                        surface: "selection_clip",
                        fieldName: "web_highlight",
                        action: action,
                        contentText: SelectionClipHostController.encodeClipInputContent(
                            selectedText: effectiveSelected,
                            contextSentence: draft.contextSentence,
                            note: noteSnapshot,
                            meaning: draft.meaning,
                            sourceTest: draft.sourceTest
                        ),
                        previousText: nil,
                        entityType: "web_highlight",
                        entityId: draft.skill.rawValue,
                        trigger: "popover",
                        outcome: action,
                        meta: [
                            "skill": draft.skill.rawValue,
                            "overlaps_highlight": draft.overlapsHighlight ? "1" : "0",
                            "source_test": draft.sourceTest,
                        ]
                    )
                    handler(draft)
                }
            },
            onSave: {
                guard draft.selectedText.dsNonEmpty != nil else { return }
                if let recorder = resolvedRecorder { controller.observabilityRecorder = recorder }
                let effectiveSelected = SelectionClipHostController.resolvedSelectedText(for: draft)
                let hooks = onBeginOptimisticSave?(effectiveSelected)
                if controller.save(
                    draft, note: controller.note, databaseManager: databaseManager,
                    onSaved: {
                        if let hooks { hooks.confirm() } else { onClipSaved() }
                    },
                    onError: onError,
                    onOptimisticSave: hooks == nil ? onOptimisticSave : nil,
                    onSaveRollback: hooks != nil ? { _ in hooks?.rollback() } : onSaveRollback
                ) { onClearSelection() }
            },
            onRemove: {
                guard draft.selectedText.dsNonEmpty != nil else { return }
                if let recorder = resolvedRecorder { controller.observabilityRecorder = recorder }
                let effectiveSelected = SelectionClipHostController.resolvedSelectedText(for: draft)
                let hooks = onBeginOptimisticRemove?(effectiveSelected)
                if controller.remove(
                    draft, databaseManager: databaseManager, scope: deleteScope,
                    onRemoved: {
                        if let hooks { hooks.confirm() } else { onClipRemoved() }
                    },
                    onError: onRemoveError ?? onError,
                    onRemoveRollback: hooks != nil ? { _ in hooks?.rollback() } : nil
                ) { onClearSelection() }
            },
            onDismiss: {
                controller.dismiss()
                onClearSelection()
            }
        )
        .onHover { isInside in controller.setPointerInsidePopover(isInside) }
        .onSizeChange(key: draftKey) { size in
            guard size.height.isFinite, size.height > 40, size.height < 2000,
                  measuredHeightKey != draftKey || abs(popoverMeasuredHeight - size.height) >= 0.5 else { return }
            measuredHeightKey = draftKey
            popoverMeasuredHeight = size.height
        }
        .offset(x: placement.x, y: placement.y)
        .animation(reduceMotion ? nil : .easeOut(duration: DS.Motion.select), value: placement)
        .transition(
            reduceMotion
                ? .opacity
                : .opacity.combined(with: .scale(scale: 0.98, anchor: placement.arrowEdge == .top ? .top : .bottom))
                    .combined(with: .offset(y: placement.arrowEdge == .top ? -DS.Space.s1 : DS.Space.s1))
        )
    }
}

private extension View {
    func onSizeChange(key: String = "", _ handler: @escaping (CGSize) -> Void) -> some View {
        background(GeometryReader { proxy in
            Color.clear.allowsHitTesting(false)
                .onAppear { handler(proxy.size) }
                .onChange(of: proxy.size) { _, newSize in handler(newSize) }
                .onChange(of: key) { _, _ in handler(proxy.size) }
        })
    }
}
