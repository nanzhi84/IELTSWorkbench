import AppKit
import IELTSData
import SwiftUI

public enum SelectionClipPresentationMode: Equatable, Sendable { case hover, pinned }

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
    public weak var observabilityRecorder: ObservabilityRecorder?
    public var pendingSaveTrigger: String?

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
        setPublished(draft: draft, mode: .pinned, clipped: sessionSavedKeys.contains(Self.clipKey(draft)))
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

        let effectiveTrigger = trigger ?? pendingSaveTrigger ?? (presentationMode == .hover ? "hover_popover" : "popover")
        let recorder = observabilityRecorder
        let startNs = RuntimePerfSampler.monotonicUptimeNanoseconds()
        let hasNote = !resolvedNote.dsTrimmed.isEmpty
        let wasSaved = sessionSavedKeys.contains(key)
        let selectedText = draft.selectedText
        if sessionSavedKeys.count >= 256 { sessionSavedKeys.removeAll(keepingCapacity: true) }
        sessionSavedKeys.insert(key)
        lastSavedSelectedText = selectedText
        dismiss()
        showStatus("已收入")
        onOptimisticSave?(selectedText)

        Task { @MainActor [weak self] in
            let saveResult = await Task.detached(priority: .userInitiated) {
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
            }.value

            let elapsedMs = Double(RuntimePerfSampler.monotonicUptimeNanoseconds() &- startNs) / 1_000_000.0
            switch saveResult {
            case .success(let saved):
                self?.lastSavedSelectedText = selectedText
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
                onSaved?()
                if !saved.inserted { self?.showStatus("已更新") }
            case .failure(let error):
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
                    if self?.lastSavedSelectedText == selectedText { self?.lastSavedSelectedText = nil }
                }
                onSaveRollback?(selectedText)
                if let onError {
                    self?.clearStatus()
                    onError(error.localizedDescription)
                } else {
                    self?.showErrorInternal("保存词句失败：\(error.localizedDescription)", recordTelemetry: false)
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

    private static func clipKey(_ draft: SelectionClipDraft) -> String {
        "\(draft.selectedText.dsTrimmed.lowercased())\u{0}\(draft.contextSentence.dsTrimmed.lowercased())"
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
        let clipped = isAlreadyClipped || sessionSavedKeys.contains(Self.clipKey(draft))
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
        setPublished(draft: draft, mode: .pinned, clipped: isAlreadyClipped || sessionSavedKeys.contains(Self.clipKey(draft)))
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
    var onLookUp: (SelectionClipDraft) -> Void
    var onToggleHighlight: ((SelectionClipDraft) -> Void)? = nil
    var onClearSelection: () -> Void = {}
    var onClipSaved: () -> Void = {}
    var onError: ((String) -> Void)? = nil
    var onOptimisticSave: ((String) -> Void)? = nil
    var onSaveRollback: ((String) -> Void)? = nil

    @State private var viewportSize: CGSize = .zero
    @State private var popoverMeasuredHeight: CGFloat = SelectionPopoverPlacement.fallbackHeight
    @State private var measuredHeightKey = ""
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.isIntentRevealActive) private var isSurfaceActive
    @Environment(\.observabilityRecorder) private var envObservabilityRecorder

    private var resolvedRecorder: ObservabilityRecorder? { observabilityRecorder ?? envObservabilityRecorder }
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
        }
        .onChange(of: isSurfaceActive) { _, active in
            if active, let recorder = resolvedRecorder { controller.observabilityRecorder = recorder }
            if !active { controller.dismiss() }
        }
        .onChange(of: isSuppressed) { _, suppressed in
            if suppressed { controller.dismissHoverPreviewIfNeeded(reason: .otherPaneActive) }
        }
    }

    private func popoverView(draft: SelectionClipDraft, draftKey: String, placement: SelectionPopoverPlacement) -> some View {
        SelectionClipPopoverView(
            draft: draft, note: $controller.note, popoverWidth: placement.width,
            isAlreadyClipped: controller.isActiveDraftClipped, isHoverPreview: controller.presentationMode == .hover,
            onPinInteraction: controller.pinActiveDraft,
            onLookUp: {
                controller.pinActiveDraft()
                onLookUp(draft)
            },
            onToggleHighlight: onToggleHighlight.map { handler in
                {
                    if !controller.note.isEmpty { controller.note = "" }
                    handler(draft)
                }
            },
            onSave: {
                if let recorder = resolvedRecorder { controller.observabilityRecorder = recorder }
                if controller.save(
                    draft, note: controller.note, databaseManager: databaseManager, onSaved: onClipSaved,
                    onError: onError, onOptimisticSave: onOptimisticSave, onSaveRollback: onSaveRollback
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
