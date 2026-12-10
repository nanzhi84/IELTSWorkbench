import Combine
import IELTSData
import IELTSWeb
import OSLog
import SwiftUI

/// Page 2: Practice Studio (`刷题`, §4.3).
public struct PracticeStudioView: View {
    private struct InlineNotice: Equatable {
        let message: String
        let kind: DSStatusPill.Kind
        let dismissible: Bool
    }

    private let controller: KoolearnWebController
    private let databaseManager: DatabaseManager
    private let observabilityRecorder: ObservabilityRecorder?
    @Binding private var presentedDraft: CaptureDraft?
    private let isActive: Bool
    @Binding private var pendingAutoCaptureCount: Int
    private let onCaptureSaved: (_ skill: Skill, _ fingerprint: String?) -> Void
    private let onClipSaved: () -> Void
    private let onShowNotice: ((_ message: String, _ kind: DSStatusPill.Kind) -> Void)?

    @StateObject private var autoCapture = PracticeAutoCaptureCoordinator()
    @State private var presentedSheetItem: PresentedCaptureDraft?
    @State private var isCapturing = false
    @State private var isSavingDiagnosticSnapshot = false
    @State private var captureRecoveryEvent: AutoCaptureFailureEvent?
    @State private var inlineNotice: InlineNotice?
    @State private var inlineNoticeTask: Task<Void, Never>?
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    public init(
        controller: KoolearnWebController, databaseManager: DatabaseManager,
        observabilityRecorder: ObservabilityRecorder? = nil, presentedDraft: Binding<CaptureDraft?>,
        isActive: Bool = true, pendingAutoCaptureCount: Binding<Int> = .constant(0),
        onCaptureSaved: @escaping (_ skill: Skill, _ fingerprint: String?) -> Void,
        onClipSaved: @escaping () -> Void = {},
        onShowNotice: ((_ message: String, _ kind: DSStatusPill.Kind) -> Void)? = nil
    ) {
        self.controller = controller
        self.databaseManager = databaseManager
        self.observabilityRecorder = observabilityRecorder
        self._presentedDraft = presentedDraft
        self.isActive = isActive
        self._pendingAutoCaptureCount = pendingAutoCaptureCount
        self.onCaptureSaved = onCaptureSaved
        self.onClipSaved = onClipSaved
        self.onShowNotice = onShowNotice
    }

    private var resolvedObservabilityRecorder: ObservabilityRecorder? { observabilityRecorder ?? controller.observabilityRecorder }

    public var body: some View {
        VStack(spacing: 0) {
            PracticeToolbarView(controller: controller, isActive: isActive, isCapturing: isCapturing) { Task { await triggerCapture() } }
            PracticeWebProcessRecoveryBar(controller: controller)
            if let failureEvent = captureRecoveryEvent {
                PracticeCaptureRecoveryBar(
                    event: failureEvent, isSavingSnapshot: isSavingDiagnosticSnapshot,
                    onRetry: { handleRetryFailedAutoCapture(failureEvent) },
                    onSaveDiagnosticSnapshot: { Task { await saveDiagnosticSnapshotFromRecoveryBar() } },
                    onDismiss: { captureRecoveryEvent = nil }
                )
            }
            ZStack(alignment: .topLeading) {
                KoolearnWebView(controller: controller).frame(maxWidth: .infinity, maxHeight: .infinity)
                PracticeLoadingProgressBar(loadProgress: controller.loadProgress).zIndex(2)
                PracticeSelectionClipHost(
                    controller: controller, selectionState: controller.selectionState, databaseManager: databaseManager,
                    isCaptureSheetPresented: presentedSheetItem != nil || presentedDraft != nil,
                    onClipSaved: onClipSaved, onError: emitErrorNotice
                )
                .zIndex(1)
            }
            .overlay(alignment: .top) {
                if let notice = inlineNotice {
                    DSStatusPill(
                        message: notice.message, kind: notice.kind,
                        onDismiss: notice.dismissible ? { dismissInlineNotice() } : nil
                    )
                    .padding(.top, DS.Space.s3)
                    .allowsHitTesting(notice.dismissible)
                    .transition(.move(edge: .top).combined(with: .opacity))
                }
            }
            .animation(reduceMotion ? nil : .easeOut(duration: 0.18), value: inlineNotice)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .background(DS.Color.canvas)
        .environment(\.isIntentRevealActive, isActive)
        .onAppear { handleAppear() }
        .onChange(of: isActive) { oldActive, newActive in
            autoCapture.isActive = newActive
            if newActive {
                autoCapture.reconcileSheetPresentationState(hasPresentedSheet: presentedSheetItem != nil || presentedDraft != nil)
                autoCapture.drainNextQueuedIfReady(delayNanoseconds: 0)
            } else {
                LocalDictionaryPopoverPresenter.shared.dismiss()
                if oldActive { controller.trimTransientMemoryOnLeave() }
            }
        }
        .onReceive(controller.$currentURL.dropFirst().removeDuplicates()) { newURL in
            guard let activeFailure = captureRecoveryEvent else { return }
            let failureKey = Self.normalizedRouteKey(URL(string: activeFailure.url))
            if failureKey.isEmpty || Self.normalizedRouteKey(newURL) != failureKey { captureRecoveryEvent = nil }
        }
        .onChange(of: presentedDraft) { _, newDraft in
            syncPresentedSheetFromExternalDraft(newDraft)
            if presentedSheetItem != nil || newDraft != nil { autoCapture.isPresentingSheet = true }
            else if !autoCapture.isAwaitingSheetDismissal { autoCapture.finalizeExternalClear() }
        }
        .onDisappear {
            controller.onAutoCaptureDetected = nil
            controller.onAutoCaptureDetectedWithContext = nil
            controller.onAutoCaptureFailed = nil
            controller.onExplicitReload = nil
            controller.onPresentLocalDictionaryLookup = nil
            LocalDictionaryPopoverPresenter.shared.dismiss()
            dismissInlineNotice()
            autoCapture.cancelPendingWork()
        }
        .sheet(
            item: $presentedSheetItem,
            onDismiss: {
                guard presentedSheetItem == nil else { return }
                autoCapture.handleSheetDidFinishDismissing(trigger: "sheet_dismiss")
                presentedDraft = nil
            }
        ) { item in captureSheet(for: item) }
    }

    // MARK: - Sheet Adapter, Auto-Capture Wiring & Manual Recovery

    private func handleAppear() {
        controller.configureDatabaseManager(databaseManager)
        if let observabilityRecorder, controller.observabilityRecorder == nil { controller.observabilityRecorder = observabilityRecorder }
        let webController = controller
        Task.detached(priority: .utility) {
            let b64 = GeistFontRegistry.variableFontBase64
            await MainActor.run { webController.configureGeistWebFont(base64: b64) }
        }
        controller.onPresentLocalDictionaryLookup = { LocalDictionaryPopoverPresenter.shared.present(term: $0, relativeTo: $1, of: $2) }
        configureAutoCaptureCoordinator()
        syncPresentedSheetFromExternalDraft(presentedDraft)
    }

    private func captureSheet(for item: PresentedCaptureDraft) -> some View {
        let webController = controller
        let store = databaseManager.attachmentStore
        let dismissIfCurrent: () -> Bool = {
            guard presentedSheetItem?.id == item.id else { return false }
            presentedSheetItem = nil
            presentedDraft = nil
            return true
        }
        return CaptureSheetView(
            draft: item.draft, databaseManager: databaseManager,
            observabilityRecorder: resolvedObservabilityRecorder, runContext: item.runContext,
            prepareDraftForSaveWithOutcome: { await webController.cacheRemoteMediaWithDiagnostics($0, attachmentStore: store) },
            onMediaWarning: { onShowNotice?($0, .info) },
            onSaveFailed: { autoCapture.markActiveSheetSaveFailed(sheetId: item.id) },
            onSaved: {
                let meta = PracticeDraftHelpers.draftMetadata(of: item.draft)
                autoCapture.handleSheetSaved(
                    sheetId: item.id, draft: item.draft, fingerprint: meta.fp, expectDismissCallback: dismissIfCurrent()
                )
                onCaptureSaved(meta.skill, meta.fp)
            },
            onCancel: {
                autoCapture.handleSheetCancelled(sheetId: item.id, trigger: "cancel_button", expectDismissCallback: dismissIfCurrent())
            }
        )
    }

    private func presentManualDraft(_ draft: CaptureDraft, runContext: CaptureRunContext) {
        let sheetId = UUID()
        controller.clearWebSelection()
        autoCapture.beginManualSheetPresentation(sheetId: sheetId, draft: draft, runContext: runContext)
        presentedSheetItem = PresentedCaptureDraft(id: sheetId, draft: draft, runContext: runContext)
        presentedDraft = draft
    }

    private func syncPresentedSheetFromExternalDraft(_ newDraft: CaptureDraft?) {
        guard let newDraft else {
            presentedSheetItem = nil
            return
        }
        guard presentedSheetItem?.draft != newDraft else { return }
        let item = PresentedCaptureDraft(draft: newDraft)
        presentedSheetItem = item
        autoCapture.activateExternalSheet(sheetId: item.id, draft: newDraft)
    }

    private func configureAutoCaptureCoordinator() {
        autoCapture.configure(
            webController: controller, databaseManager: databaseManager,
            observabilityRecorder: resolvedObservabilityRecorder,
            isActive: isActive, isPresentingSheet: presentedSheetItem != nil || presentedDraft != nil,
            onPresentDraft: { sheetId, draft, runContext in
                presentedSheetItem = PresentedCaptureDraft(id: sheetId, draft: draft, runContext: runContext)
                presentedDraft = draft
            },
            onSpeakingAutoSaved: { topicTitle, recorded, total, savedFp, mediaWarning in
                let title = PracticeDraftHelpers.nonEmpty(topicTitle) ?? "口语练习"
                let suffix = total > 0 ? "（已录 \(recorded)/\(total) 题）" : ""
                showInlineNotice("已自动保存口语录音：\(title)\(suffix)", kind: .success, dismissible: false, durationNs: 3_200_000_000)
                if let warning = PracticeDraftHelpers.nonEmpty(mediaWarning) { onShowNotice?(warning, .info) }
                onCaptureSaved(.speaking, savedFp)
            },
            onSpeakingAutoSaveFailed: { onShowNotice?($0, .error) },
            onPendingCountChanged: { pendingAutoCaptureCount = $0 }
        )

        let coordinator = autoCapture
        let onDetected: (CaptureDraft, String, CaptureRunContext?) -> Void = { draft, fp, ctx in
            captureRecoveryEvent = nil
            coordinator.handleAutoCaptureDetected(draft: draft, fingerprint: fp, runContext: ctx)
        }
        controller.onAutoCaptureDetectedWithContext = onDetected
        controller.onAutoCaptureDetected = { onDetected($0, $1, nil) }
        controller.onAutoCaptureFailed = { captureRecoveryEvent = $0 }
        controller.onExplicitReload = {
            captureRecoveryEvent = nil
            PracticeAutoCaptureSession.shared.clearAllDismissed()
        }
    }

    @MainActor
    private func triggerCapture() async {
        guard !isCapturing && !isSavingDiagnosticSnapshot else { return }
        isCapturing = true
        defer { isCapturing = false }
        do {
            let captured = try await controller.captureCurrentPageWithContext()
            captureRecoveryEvent = nil
            presentManualDraft(captured.draft, runContext: captured.context)
        } catch {
            emitErrorNotice("抓取失败：\(error.localizedDescription)")
        }
    }

    @MainActor
    private func handleRetryFailedAutoCapture(_ event: AutoCaptureFailureEvent) {
        captureRecoveryEvent = nil
        let fp = PracticeDraftHelpers.trimmed(event.fingerprint)
        if fp.isEmpty { PracticeAutoCaptureSession.shared.clearAllDismissed() }
        else { PracticeAutoCaptureSession.shared.clearDismissed(fingerprint: fp) }
        controller.retryAutoCapture()
    }

    @MainActor
    private func saveDiagnosticSnapshotFromRecoveryBar() async {
        guard !isCapturing && !isSavingDiagnosticSnapshot else { return }
        isSavingDiagnosticSnapshot = true
        defer { isSavingDiagnosticSnapshot = false }
        do {
            let captured = try await controller.captureCurrentPageWithContext()
            captureRecoveryEvent = nil
            guard case .snapshot(let snapshot) = captured.draft else {
                presentManualDraft(captured.draft, runContext: captured.context)
                return
            }
            let db = databaseManager
            let ctx = captured.context
            let recorder = resolvedObservabilityRecorder
            try await Task.detached(priority: .userInitiated) {
                let t0 = RuntimePerfSampler.monotonicUptimeNanoseconds()
                let id = try db.saveRawSnapshot(snapshot)
                let dbMs = Double(RuntimePerfSampler.monotonicUptimeNanoseconds() &- t0) / 1_000_000.0
                if let recorder {
                    let audit = CaptureQualityAuditor.auditSnapshot(snapshot, richnessBefore: nil)
                    recorder.recordCaptureRun(PracticeDraftHelpers.makeCaptureRunDraft(
                        fingerprint: ctx.captureFingerprint, runContext: ctx, outcome: .incomplete,
                        sourceUrlOverride: snapshot.sourceUrl.isEmpty ? ctx.sourceUrl : snapshot.sourceUrl,
                        pageKindOverride: ctx.pageKind, dbMs: dbMs, errorCode: "recovery_diagnostic_snapshot",
                        errorDetail: ctx.parseErrorDetail ?? "Diagnostic snapshot saved from recovery bar.",
                        rawCaptureId: id, qualityJSON: audit.qualityJSON,
                        anomaliesJSON: KoolearnCaptureParser.mergeAnomaliesJSON(audit: audit, parseDiagnostics: ctx.parseDiagnostics),
                        richnessAfter: audit.richnessScore, metaExtra: ["recovery_bar": "true"]
                    ))
                }
            }.value
            onCaptureSaved(.listening, nil)
            onShowNotice?("已保存诊断快照，可在 Antigravity 中排查", .info)
        } catch {
            emitErrorNotice("保存诊断快照失败：\(error.localizedDescription)")
        }
    }

    @MainActor
    private func dismissInlineNotice() {
        inlineNoticeTask?.cancel()
        inlineNoticeTask = nil
        inlineNotice = nil
    }

    @MainActor
    private func emitErrorNotice(_ message: String) {
        guard let trimmed = PracticeDraftHelpers.nonEmpty(message) else { return }
        if let onShowNotice { onShowNotice(trimmed, .error) }
        else { showInlineNotice(trimmed, kind: .error, dismissible: true, durationNs: 6_000_000_000) }
    }

    @MainActor
    private func showInlineNotice(_ message: String, kind: DSStatusPill.Kind, dismissible: Bool, durationNs: UInt64) {
        guard let trimmed = PracticeDraftHelpers.nonEmpty(message) else { return }
        inlineNoticeTask?.cancel()
        inlineNotice = InlineNotice(message: trimmed, kind: kind, dismissible: dismissible)
        inlineNoticeTask = Task { @MainActor in
            try? await Task.sleep(nanoseconds: durationNs)
            guard !Task.isCancelled else { return }
            inlineNotice = nil
            inlineNoticeTask = nil
        }
    }

    private static func normalizedRouteKey(_ url: URL?) -> String {
        guard let url else { return "" }
        guard var comps = URLComponents(url: url, resolvingAgainstBaseURL: false) else {
            return PracticeDraftHelpers.trimmed(url.absoluteString)
        }
        comps.fragment = nil
        return PracticeDraftHelpers.trimmed(comps.string ?? url.absoluteString)
    }

    nonisolated public static func shouldPresentAgainstPersisted(
        _ persisted: PersistedCaptureRichness?, draft: CaptureDraft,
        incomingRichness: CaptureRichnessScore? = nil, attachmentStore: AttachmentStore? = nil
    ) -> Bool {
        guard let persisted else { return true }
        if persisted.hasIncompletePartMaterials || persisted.hasUncachedMedia || persisted.isIncomplete
            || persisted.shouldUpgrade(for: draft, attachmentStore: attachmentStore) { return true }
        let incoming = incomingRichness ?? CaptureRichnessScore.evaluate(draft, attachmentStore: attachmentStore)
        let saved = persisted.richnessScore
        let sameShapeRicher = incoming.partCount == saved.partCount && incoming.tier == saved.tier
            && incoming.itemCount == saved.itemCount && incoming.detailScore > saved.detailScore
        return incoming > saved || sameShapeRicher
            || PracticeDraftHelpers.hasDifferentWritingEssay(draft, than: persisted.essayNormalizedText ?? "")
    }
}

// MARK: - Draft Richness & Event-Driven Auto-Capture Queue Coordinator

public typealias DraftRichness = CaptureRichnessScore

@MainActor
public final class PracticeAutoCaptureCoordinator: ObservableObject {
    nonisolated private static let logger = Logger(subsystem: "com.ielts.workbench", category: "PracticeAutoCaptureCoordinator")

    private typealias AutoCaptureItem = (
        draft: CaptureDraft, fingerprint: String, richness: DraftRichness, runContext: CaptureRunContext?
    )
    private typealias RichnessLookupOutcome = (persisted: PersistedCaptureRichness?, error: String?, shouldPresent: Bool)

    private struct ActiveSheetMeta {
        let id: UUID
        let draft: CaptureDraft
        let runContext: CaptureRunContext?
        let richness: DraftRichness
        let autoFingerprint: String?
        let autoEssayText: String?
        let mode: String
        var hasTerminalFailure: Bool
    }

    public var isActive = true
    public var isPresentingSheet = false
    public var activeSheetId: UUID? { activeSheet?.id }
    public private(set) var awaitingSheetDismissalId: UUID?
    public var isAwaitingSheetDismissal: Bool { awaitingSheetDismissalId != nil }
    public var pendingQueueCount: Int { queue.count }

    private weak var webController: KoolearnWebController?
    private var databaseManager: DatabaseManager?
    private var observabilityRecorder: ObservabilityRecorder?
    private var onPresentDraft: ((UUID, CaptureDraft, CaptureRunContext?) -> Void)?
    private var onSpeakingAutoSaved: (
        (_ topicTitle: String, _ recordedCount: Int, _ totalCount: Int, _ fingerprint: String, _ mediaWarning: String?) -> Void
    )?
    private var onSpeakingAutoSaveFailed: ((String) -> Void)?
    private var onPendingCountChanged: ((Int) -> Void)?

    private var queue: [AutoCaptureItem] = []
    private var lastSavedRichnessByFingerprint: [String: DraftRichness] = [:]
    private var activeSheet: ActiveSheetMeta?
    private var nextLookupGeneration: UInt64 = 0
    private var inFlightLookupsByFingerprint: [String: (generation: UInt64, item: AutoCaptureItem, task: Task<Void, Never>)] = [:]
    private var speakingQueueByFingerprint: [String: [AutoCaptureItem]] = [:]
    private var speakingTasksByFingerprint: [String: Task<Void, Never>] = [:]
    private var checkingQueuedCandidate: AutoCaptureItem?
    private var queueCheckTask: Task<Void, Never>?
    private var drainTask: Task<Void, Never>?
    private var dismissalWatchdogTask: Task<Void, Never>?
    private var dismissalWatchdogNanoseconds: UInt64 = 600_000_000
    private var postDismissDrainDelayNanoseconds: UInt64 = 60_000_000

    private var resolvedRecorder: ObservabilityRecorder? { observabilityRecorder ?? webController?.observabilityRecorder }

    public init() {}

    deinit {
        drainTask?.cancel()
        queueCheckTask?.cancel()
        dismissalWatchdogTask?.cancel()
        inFlightLookupsByFingerprint.values.forEach { $0.task.cancel() }
        speakingTasksByFingerprint.values.forEach { $0.cancel() }
    }

    public func configure(
        webController: KoolearnWebController? = nil, databaseManager: DatabaseManager,
        observabilityRecorder: ObservabilityRecorder?, isActive: Bool, isPresentingSheet: Bool,
        dismissalWatchdogNanoseconds: UInt64 = 600_000_000, postDismissDrainDelayNanoseconds: UInt64 = 60_000_000,
        onPresentDraft: @escaping (UUID, CaptureDraft, CaptureRunContext?) -> Void,
        onSpeakingAutoSaved: @escaping (
            _ topicTitle: String, _ recordedCount: Int, _ totalCount: Int, _ fingerprint: String, _ mediaWarning: String?
        ) -> Void = { _, _, _, _, _ in },
        onSpeakingAutoSaveFailed: @escaping (String) -> Void = { _ in },
        onPendingCountChanged: @escaping (Int) -> Void = { _ in }
    ) {
        self.webController = webController
        self.databaseManager = databaseManager
        self.observabilityRecorder = observabilityRecorder
        self.isActive = isActive
        self.isPresentingSheet = isPresentingSheet
        self.dismissalWatchdogNanoseconds = dismissalWatchdogNanoseconds
        self.postDismissDrainDelayNanoseconds = postDismissDrainDelayNanoseconds
        if !isPresentingSheet { clearDismissalWatchdog() }
        self.onPresentDraft = onPresentDraft
        self.onSpeakingAutoSaved = onSpeakingAutoSaved
        self.onSpeakingAutoSaveFailed = onSpeakingAutoSaveFailed
        self.onPendingCountChanged = onPendingCountChanged
        onPendingCountChanged(queue.count)
        if isActive && !isPresentingSheet && !queue.isEmpty { drainNextQueuedIfReady(delayNanoseconds: 0) }
    }

    public func cancelPendingWork() {
        drainTask?.cancel()
        drainTask = nil
        let hadAwaiting = (awaitingSheetDismissalId != nil)
        clearDismissalWatchdog()
        if hadAwaiting { isPresentingSheet = (activeSheet != nil) }
        queueCheckTask?.cancel()
        queueCheckTask = nil
        if let candidate = checkingQueuedCandidate {
            checkingQueuedCandidate = nil
            requeueAtFront(candidate)
        }
        inFlightLookupsByFingerprint.values.forEach { $0.task.cancel() }
        speakingTasksByFingerprint.values.forEach { $0.cancel() }
        let cancelled = inFlightLookupsByFingerprint.map { ($0.key, $0.value.item.runContext) }
            + speakingQueueByFingerprint.flatMap { fp, items in items.map { (fp, $0.runContext) } }
        cancelled.forEach { recordCancelledRun(fingerprint: $0.0, runContext: $0.1, reason: "coordinator_cancelled") }
        inFlightLookupsByFingerprint.removeAll()
        speakingTasksByFingerprint.removeAll()
        speakingQueueByFingerprint.removeAll()
    }

    public func beginManualSheetPresentation(sheetId: UUID, draft: CaptureDraft, runContext: CaptureRunContext?) {
        activateSheet(id: sheetId, draft: draft, autoFingerprint: nil, runContext: runContext, mode: "manual")
    }

    func activateExternalSheet(sheetId: UUID, draft: CaptureDraft) {
        activateSheet(id: sheetId, draft: draft, autoFingerprint: nil, runContext: nil, mode: "external")
    }

    func finalizeExternalClear() {
        finalizeActiveSheetDismissal(trigger: "external_clear")
        isPresentingSheet = false
        drainNextQueuedIfReady(delayNanoseconds: 180_000_000)
    }

    public func markActiveSheetSaveFailed(sheetId: UUID) {
        if activeSheet?.id == sheetId { activeSheet?.hasTerminalFailure = true }
    }

    public func handleSheetSaved(sheetId: UUID, draft: CaptureDraft, fingerprint: String, expectDismissCallback: Bool = true) {
        let isMatching = (activeSheet == nil || activeSheet?.id == sheetId)
        if isMatching, let fp = activeSheet?.autoFingerprint { PracticeAutoCaptureSession.shared.clearDismissed(fingerprint: fp) }
        let normalized = PracticeDraftHelpers.trimmed(fingerprint)
        if !normalized.isEmpty {
            PracticeAutoCaptureSession.shared.clearDismissed(fingerprint: normalized)
            recordSavedDraft(draft, fingerprint: normalized)
        }
        guard isMatching else { return }
        activeSheet = nil
        finishSheetTransition(sheetId: sheetId, expectDismissCallback: expectDismissCallback)
    }

    public func handleSheetCancelled(sheetId: UUID, trigger: String = "cancel_button", expectDismissCallback: Bool = true) {
        let isMatching = (activeSheet?.id == sheetId)
        if isMatching { finalizeActiveSheetDismissal(trigger: trigger) }
        guard isMatching || activeSheet == nil else { return }
        finishSheetTransition(sheetId: sheetId, expectDismissCallback: expectDismissCallback)
    }

    public func handleSheetDidFinishDismissing(trigger: String = "sheet_dismiss") {
        clearDismissalWatchdog()
        finalizeActiveSheetDismissal(trigger: trigger)
        isPresentingSheet = false
        drainNextQueuedIfReady(delayNanoseconds: postDismissDrainDelayNanoseconds)
    }

    public func reconcileSheetPresentationState(hasPresentedSheet: Bool) {
        if hasPresentedSheet {
            isPresentingSheet = true
        } else if !isAwaitingSheetDismissal && (isPresentingSheet || activeSheet != nil) {
            finalizeActiveSheetDismissal(trigger: "desync_recovery")
            isPresentingSheet = false
        }
    }

    public func recordSavedDraft(_ draft: CaptureDraft, fingerprint: String) {
        let fp = PracticeDraftHelpers.trimmed(fingerprint)
        guard !fp.isEmpty else { return }
        let evaluated = CaptureRichnessScore.evaluate(draft)
        if lastSavedRichnessByFingerprint[fp].map({ evaluated > $0 }) ?? true { lastSavedRichnessByFingerprint[fp] = evaluated }
    }

    public func handleAutoCaptureDetected(draft: CaptureDraft, fingerprint: String, runContext: CaptureRunContext? = nil) {
        let fp = PracticeDraftHelpers.trimmed(fingerprint)
        guard !fp.isEmpty else {
            recordCaptureRun(
                draft: draft, fingerprint: "", runContext: runContext, outcome: .incomplete,
                errorCode: "empty_fingerprint", errorDetail: "Auto-capture draft reached coordinator with an empty fingerprint."
            )
            return
        }
        let item: AutoCaptureItem = (draft, fp, CaptureRichnessScore.evaluate(draft), runContext)
        if case .speaking = draft { return enqueueOrStartSilentSpeakingSave(item) }
        if isSuppressed(item) {
            cancelInFlightLookup(for: fp, reason: "suppressed_by_session_dismiss")
            return skipAndAck(item, richnessBefore: nil, skipReason: "session_dismissed")
        }
        if isDuplicateOfActiveSheet(item) {
            return skipAndAck(item, richnessBefore: activeSheet?.richness.detailScore, skipReason: "active_sheet_duplicate")
        }
        if let existing = inFlightLookupsByFingerprint[fp] {
            if item.richness < existing.item.richness && !Self.isDifferentWritingEssay(incoming: draft, existing: existing.item.draft) {
                return skipAndAck(item, richnessBefore: existing.item.richness.detailScore, skipReason: "lower_richness_in_flight")
            }
            cancelInFlightLookup(for: fp, reason: "superseded_by_richer_lookup")
        }
        if isStrictlyRicherThanSessionSave(item) { return deliverOrEnqueue(item) }
        guard let db = databaseManager else {
            return reportUnconfigured(item, detail: "DatabaseManager was nil when auto-capture draft arrived.")
        }

        nextLookupGeneration &+= 1
        let gen = nextLookupGeneration
        let task = runPersistedLookup(db: db, item: item, logPrefix: "Auto-capture") { coord, lookup in
            guard let cur = coord.inFlightLookupsByFingerprint[fp], cur.generation == gen else { return }
            coord.inFlightLookupsByFingerprint.removeValue(forKey: fp)
            if !coord.skipIfIneligibleAfterLookup(item, lookup: lookup) { coord.deliverOrEnqueue(item) }
        }
        inFlightLookupsByFingerprint[fp] = (gen, item, task)
    }

    public func drainNextQueuedIfReady(delayNanoseconds: UInt64) {
        guard isActive, !isPresentingSheet, checkingQueuedCandidate == nil, !queue.isEmpty else { return }
        drainTask?.cancel()
        drainTask = Task { @MainActor [weak self] in
            if delayNanoseconds > 0 { try? await Task.sleep(nanoseconds: delayNanoseconds) }
            guard !Task.isCancelled, let self else { return }
            self.presentNextFromQueue()
        }
    }

    // MARK: - Shared Lookup, Queue & Sheet Lifecycle Helpers

    private func cancelInFlightLookup(for fp: String, reason: String) {
        guard let existing = inFlightLookupsByFingerprint.removeValue(forKey: fp) else { return }
        existing.task.cancel()
        recordCancelledRun(fingerprint: fp, runContext: existing.item.runContext, reason: reason)
    }

    private func runPersistedLookup(
        db: DatabaseManager, item: AutoCaptureItem, logPrefix: String,
        onComplete: @escaping @MainActor (PracticeAutoCaptureCoordinator, RichnessLookupOutcome) -> Void
    ) -> Task<Void, Never> {
        Task.detached(priority: .userInitiated) { [weak self] in
            let lookup = Self.lookupPersistedRichness(db: db, item: item, logPrefix: logPrefix)
            await MainActor.run { [weak self] in
                guard let self, !Task.isCancelled else { return }
                onComplete(self, lookup)
            }
        }
    }

    private func reportUnconfigured(_ item: AutoCaptureItem, detail: String) {
        recordCaptureRun(
            draft: item.draft, fingerprint: item.fingerprint, runContext: item.runContext,
            outcome: .incomplete, errorCode: "coordinator_unconfigured", errorDetail: detail
        )
        webController?.notifyAutoCaptureResult(fingerprint: item.fingerprint, status: "incomplete")
    }

    nonisolated private static func lookupPersistedRichness(
        db: DatabaseManager, item: AutoCaptureItem, logPrefix: String
    ) -> RichnessLookupOutcome {
        var persisted: PersistedCaptureRichness?
        var err: String?
        do { persisted = try db.fetchPersistedCaptureRichness(forFingerprint: item.fingerprint, fallbackDraft: item.draft) }
        catch {
            err = error.localizedDescription
            logger.notice("\(logPrefix, privacy: .public) richness lookup failed: \(error.localizedDescription, privacy: .public)")
        }
        let shouldPresent = PracticeStudioView.shouldPresentAgainstPersisted(
            persisted, draft: item.draft, incomingRichness: item.richness, attachmentStore: db.attachmentStore
        )
        return (persisted, err, shouldPresent)
    }

    private func isSuppressed(_ item: AutoCaptureItem) -> Bool {
        PracticeAutoCaptureSession.shared.shouldSuppress(fingerprint: item.fingerprint, incomingRichness: item.richness, draft: item.draft)
    }

    private func requeueAtFront(_ item: AutoCaptureItem) {
        queue.insert(item, at: 0)
        onPendingCountChanged?(queue.count)
    }

    private func skipIfIneligibleAfterLookup(_ item: AutoCaptureItem, lookup: RichnessLookupOutcome) -> Bool {
        let reason: String? = isSuppressed(item) ? "session_dismissed"
            : isDuplicateOfActiveSheet(item) ? "active_sheet_duplicate"
            : (!lookup.shouldPresent && !isStrictlyRicherThanSessionSave(item)) ? "already_persisted" : nil
        guard let reason else { return false }
        skipAndAck(item, richnessBefore: lookup.persisted?.detailScore, skipReason: reason, dbLookupError: lookup.error)
        return true
    }

    private func skipAndAck(
        _ item: AutoCaptureItem, richnessBefore: Int?, skipReason: String, dbLookupError: String? = nil
    ) {
        recordSkippedDuplicateRun(item, richnessBefore: richnessBefore, skipReason: skipReason, dbLookupError: dbLookupError)
        webController?.notifyAutoCaptureResult(fingerprint: item.fingerprint, status: "accepted")
    }

    private func deliverOrEnqueue(_ item: AutoCaptureItem) {
        if case .speaking = item.draft { return enqueueOrStartSilentSpeakingSave(item) }
        if isDuplicateOfActiveSheet(item) {
            return skipAndAck(item, richnessBefore: activeSheet?.richness.detailScore, skipReason: "active_sheet_duplicate")
        }
        if isActive && !isPresentingSheet && checkingQueuedCandidate == nil {
            presentNow(item)
        } else {
            enqueue(item)
            webController?.notifyAutoCaptureResult(fingerprint: item.fingerprint, status: "accepted")
        }
    }

    private func enqueue(_ item: AutoCaptureItem) {
        if let idx = queue.firstIndex(where: { $0.fingerprint == item.fingerprint }) {
            let existing = queue[idx]
            if item.richness >= existing.richness || Self.isDifferentWritingEssay(incoming: item.draft, existing: existing.draft) {
                recordCancelledRun(fingerprint: item.fingerprint, runContext: existing.runContext, reason: "superseded_in_queue")
                queue[idx] = item
                recordCaptureQueuedEvent(item, replacedExisting: true)
            } else {
                recordSkippedDuplicateRun(item, richnessBefore: existing.richness.detailScore, skipReason: "lower_richness_in_queue")
            }
        } else {
            queue.append(item)
            recordCaptureQueuedEvent(item, replacedExisting: false)
        }
        onPendingCountChanged?(queue.count)
    }

    private func presentNextFromQueue() {
        guard isActive, !isPresentingSheet, checkingQueuedCandidate == nil, !queue.isEmpty else { return }
        let candidate = queue.removeFirst()
        onPendingCountChanged?(queue.count)
        if isSuppressed(candidate) {
            skipAndAck(candidate, richnessBefore: nil, skipReason: "session_dismissed")
            presentNextFromQueue()
            return
        }
        guard !isStrictlyRicherThanSessionSave(candidate), let db = databaseManager else {
            presentNow(candidate)
            return
        }
        checkingQueuedCandidate = candidate
        queueCheckTask?.cancel()
        queueCheckTask = runPersistedLookup(db: db, item: candidate, logPrefix: "Queued auto-capture") { coord, lookup in
            coord.checkingQueuedCandidate = nil
            coord.queueCheckTask = nil
            if coord.skipIfIneligibleAfterLookup(candidate, lookup: lookup) {
                coord.presentNextFromQueue()
            } else if coord.isActive && !coord.isPresentingSheet {
                coord.presentNow(candidate)
            } else {
                coord.requeueAtFront(candidate)
            }
        }
    }

    private func activateSheet(
        id: UUID, draft: CaptureDraft, autoFingerprint: String?,
        richness: DraftRichness? = nil, runContext: CaptureRunContext?, mode: String
    ) {
        clearDismissalWatchdog()
        let score = richness ?? CaptureRichnessScore.evaluate(draft)
        let essayText: String? = (autoFingerprint != nil) ? {
            if case .writing(let w) = draft { return PracticeDraftHelpers.nonEmpty(w.essayText) }
            return nil
        }() : nil
        activeSheet = ActiveSheetMeta(
            id: id, draft: draft, runContext: runContext, richness: score,
            autoFingerprint: autoFingerprint, autoEssayText: essayText,
            mode: mode, hasTerminalFailure: PracticeDraftHelpers.isTerminalParseFailure(runContext)
        )
        isPresentingSheet = true
        let fp = autoFingerprint
            ?? PracticeDraftHelpers.nonEmpty(PracticeDraftHelpers.draftMetadata(of: draft).fp)
            ?? (runContext?.captureFingerprint ?? "")
        resolvedRecorder?.recordUIEvent(
            type: .captureSheetOpen, entityType: "capture", entityId: PracticeDraftHelpers.nonEmpty(fp),
            meta: baseCaptureUIMeta(draft: draft, runContext: runContext, extra: ["mode": mode])
        )
    }

    private func presentNow(_ item: AutoCaptureItem) {
        let sheetId = UUID()
        webController?.clearWebSelection()
        activateSheet(
            id: sheetId, draft: item.draft, autoFingerprint: item.fingerprint,
            richness: item.richness, runContext: item.runContext, mode: "auto"
        )
        onPresentDraft?(sheetId, item.draft, item.runContext)
        webController?.notifyAutoCaptureResult(fingerprint: item.fingerprint, status: "accepted")
    }

    private func clearDismissalWatchdog() {
        dismissalWatchdogTask?.cancel()
        dismissalWatchdogTask = nil
        awaitingSheetDismissalId = nil
    }

    private func finishSheetTransition(sheetId: UUID, expectDismissCallback: Bool) {
        clearDismissalWatchdog()
        guard expectDismissCallback else {
            isPresentingSheet = false
            drainNextQueuedIfReady(delayNanoseconds: postDismissDrainDelayNanoseconds)
            return
        }
        awaitingSheetDismissalId = sheetId
        isPresentingSheet = true
        let watchdogNs = dismissalWatchdogNanoseconds
        dismissalWatchdogTask = Task { @MainActor [weak self] in
            if watchdogNs > 0 { try? await Task.sleep(nanoseconds: watchdogNs) }
            guard !Task.isCancelled, let self, self.awaitingSheetDismissalId == sheetId else { return }
            self.clearDismissalWatchdog()
            self.isPresentingSheet = (self.activeSheet != nil)
            self.drainNextQueuedIfReady(delayNanoseconds: 0)
        }
    }

    private func finalizeActiveSheetDismissal(trigger: String) {
        guard let meta = activeSheet else { return }
        activeSheet = nil
        if let pendingFp = meta.autoFingerprint, !pendingFp.isEmpty, !meta.hasTerminalFailure {
            PracticeAutoCaptureSession.shared.recordDismissed(
                fingerprint: pendingFp, richness: meta.richness, essayText: meta.autoEssayText
            )
        }
        guard !meta.hasTerminalFailure && !PracticeDraftHelpers.isTerminalParseFailure(meta.runContext),
              let recorder = resolvedRecorder
        else { return }
        let resolvedFp = PracticeDraftHelpers.nonEmpty(PracticeDraftHelpers.draftMetadata(of: meta.draft).fp)
            ?? PracticeDraftHelpers.nonEmpty(meta.autoFingerprint) ?? (meta.runContext?.captureFingerprint ?? "")
        recorder.recordCaptureRun(PracticeDraftHelpers.makeCaptureRunDraft(
            draft: meta.draft, fingerprint: resolvedFp, runContext: meta.runContext,
            outcome: .userDismissed, anomaliesJSON: "[]", metaExtra: [
                "dismiss_trigger": trigger, "capture_mode": meta.mode,
                "dismissed_tier": "\(meta.richness.tier)", "dismissed_items": "\(meta.richness.itemCount)",
            ]
        ))
    }

    // MARK: - Unified Observability Helpers

    private func baseCaptureUIMeta(draft: CaptureDraft, runContext: CaptureRunContext?, extra: [String: String]) -> [String: String] {
        var meta = extra
        meta["page_kind"] = KoolearnCaptureParser.canonicalPageKind(for: draft, fallback: runContext?.pageKind ?? "unknown")
        meta["queue_depth"] = "\(queue.count)"
        if let runId = runContext?.runId, !runId.isEmpty { meta["run_id"] = runId }
        if let src = runContext?.triggerSource, !src.isEmpty, src != "unknown" { meta["trigger_source"] = src }
        if let tier = runContext?.completenessTier, tier > 0 { meta["completeness_tier"] = "\(tier)" }
        return meta
    }

    private func recordCaptureQueuedEvent(_ item: AutoCaptureItem, replacedExisting: Bool) {
        guard let recorder = resolvedRecorder else { return }
        let reasons = [
            !isActive ? "tab_inactive" : nil,
            isAwaitingSheetDismissal ? "sheet_dismissing" : (isPresentingSheet ? "sheet_presenting" : nil),
            checkingQueuedCandidate != nil ? "checking_queue" : nil,
        ].compactMap { $0 }
        var extra = ["queue_reason": reasons.isEmpty ? "queued" : reasons.joined(separator: ",")]
        if replacedExisting { extra["replaced_existing"] = "true" }
        recorder.recordUIEvent(
            type: .captureQueued, entityType: "capture", entityId: item.fingerprint.isEmpty ? nil : item.fingerprint,
            meta: baseCaptureUIMeta(draft: item.draft, runContext: item.runContext, extra: extra)
        )
    }

    private func recordCaptureRun(
        draft: CaptureDraft?, fingerprint: String, runContext: CaptureRunContext?,
        outcome: ObsCaptureOutcome, errorCode: String? = nil, errorDetail: String? = nil, metaExtra: [String: String]? = nil
    ) {
        resolvedRecorder?.recordCaptureRun(PracticeDraftHelpers.makeCaptureRunDraft(
            draft: draft, fingerprint: fingerprint, runContext: runContext,
            outcome: outcome, errorCode: errorCode, errorDetail: errorDetail, metaExtra: metaExtra
        ))
    }

    private func recordCancelledRun(fingerprint: String, runContext: CaptureRunContext?, reason: String) {
        recordCaptureRun(
            draft: nil, fingerprint: fingerprint, runContext: runContext, outcome: .cancelledSuperseded,
            errorCode: reason, errorDetail: "Auto-capture run cancelled (\(reason)).", metaExtra: ["cancel_reason": reason]
        )
    }

    private func recordSkippedDuplicateRun(
        _ item: AutoCaptureItem, richnessBefore: Int?, skipReason: String, dbLookupError: String? = nil
    ) {
        guard let recorder = resolvedRecorder else { return }
        let store = databaseManager?.attachmentStore
        Task.detached(priority: .utility) {
            let audit = CaptureQualityAuditor.audit(
                draft: item.draft, richnessBefore: richnessBefore, failedMediaDownloads: 0,
                attachmentStore: store, checkLocalMediaCache: false
            )
            let extra = dbLookupError.map {
                [CaptureQualityAnomaly(
                    code: "db_richness_lookup_failed", severity: "warning", message: "Persisted richness lookup failed: \($0)"
                )]
            } ?? []
            recorder.recordCaptureRun(PracticeDraftHelpers.makeCaptureRunDraft(
                draft: item.draft, fingerprint: item.fingerprint, runContext: item.runContext,
                outcome: .skippedDuplicate, sourceUrlOverride: item.runContext?.sourceUrl ?? "",
                qualityJSON: audit.qualityJSON,
                anomaliesJSON: KoolearnCaptureParser.mergeAnomaliesJSON(
                    audit: audit, parseDiagnostics: item.runContext?.parseDiagnostics ?? [], extraAnomalies: extra
                ),
                richnessBefore: richnessBefore,
                richnessAfter: (skipReason == "session_dismissed" && richnessBefore == nil) ? nil : audit.richnessScore,
                metaExtra: ["skip_reason": skipReason]
            ))
        }
    }

    private func isDuplicateOfActiveSheet(_ item: AutoCaptureItem) -> Bool {
        guard isPresentingSheet, let sheet = activeSheet, sheet.autoFingerprint == item.fingerprint else { return false }
        let differentEssay = sheet.autoEssayText.map { PracticeDraftHelpers.hasDifferentWritingEssay(item.draft, than: $0) } ?? false
        return !differentEssay && item.richness <= sheet.richness
    }

    private static func isDifferentWritingEssay(incoming: CaptureDraft, existing: CaptureDraft) -> Bool {
        if case .writing(let rhs) = existing { return PracticeDraftHelpers.hasDifferentWritingEssay(incoming, than: rhs.essayText) }
        return false
    }

    private func isStrictlyRicherThanSessionSave(_ item: AutoCaptureItem) -> Bool {
        lastSavedRichnessByFingerprint[item.fingerprint].map { item.richness > $0 } ?? false
    }

    // MARK: - Silent Non-Blocking Speaking Auto-Capture Pipeline (Per-Fingerprint FIFO)

    private func enqueueOrStartSilentSpeakingSave(_ item: AutoCaptureItem) {
        guard databaseManager != nil else {
            reportUnconfigured(item, detail: "DatabaseManager was nil when speaking auto-capture arrived.")
            return
        }
        webController?.notifyAutoCaptureResult(fingerprint: item.fingerprint, status: "accepted")
        var fifo = speakingQueueByFingerprint[item.fingerprint] ?? []
        if !fifo.isEmpty {
            if fifo.count > 1, let last = fifo.last, last.draft == item.draft {
                recordSkippedDuplicateRun(item, richnessBefore: last.richness.detailScore, skipReason: "duplicate_in_speaking_queue")
                return
            }
            fifo.append(item)
            speakingQueueByFingerprint[item.fingerprint] = fifo
            return
        }
        speakingQueueByFingerprint[item.fingerprint] = [item]
        startSilentSpeakingSave(item)
    }

    private func advanceSpeakingSaveQueue(for fingerprint: String) {
        speakingTasksByFingerprint.removeValue(forKey: fingerprint)
        var fifo = speakingQueueByFingerprint[fingerprint] ?? []
        if !fifo.isEmpty { fifo.removeFirst() }
        guard let next = fifo.first else {
            speakingQueueByFingerprint.removeValue(forKey: fingerprint)
            return
        }
        speakingQueueByFingerprint[fingerprint] = fifo
        startSilentSpeakingSave(next)
    }

    private func startSilentSpeakingSave(_ item: AutoCaptureItem) {
        guard case .speaking(let initialSpeaking) = item.draft, let db = databaseManager else {
            if databaseManager == nil { reportUnconfigured(item, detail: "DatabaseManager was nil when speaking auto-capture started.") }
            advanceSpeakingSaveQueue(for: item.fingerprint)
            return
        }
        let fp = item.fingerprint
        let webCtrl = webController
        let recorder = resolvedRecorder
        speakingTasksByFingerprint[fp] = Task { @MainActor [weak self] in
            let lookup = await Task.detached(priority: .userInitiated) {
                Self.lookupPersistedRichness(db: db, item: item, logPrefix: "Speaking auto-capture")
            }.value
            guard !Task.isCancelled, let self else { return }
            if !lookup.shouldPresent {
                self.recordSkippedDuplicateRun(
                    item, richnessBefore: lookup.persisted?.detailScore,
                    skipReason: "already_persisted", dbLookupError: lookup.error
                )
                self.advanceSpeakingSaveQueue(for: fp)
                return
            }
            let media = await webCtrl?.cacheRemoteMediaWithDiagnostics(item.draft, attachmentStore: db.attachmentStore)
            let prepared = media?.draft ?? item.draft
            guard !Task.isCancelled else { return }

            let saveResult = await CaptureSheetView.persistAndAuditDraft(
                prepared, databaseManager: db, allowClearGuessed: false, manualErrorOverrides: [:],
                wasUpdatingExisting: lookup.persisted != nil,
                mediaMs: media?.durationMs ?? 0, mediaCachedCount: media?.cachedCount ?? 0,
                mediaFailedCount: media?.failedCount ?? 0, mediaRejectedHostCount: media?.rejectedHostCount ?? 0,
                mediaWarningMessage: media?.diagnosticMessage, runContext: item.runContext, observabilityRecorder: recorder
            )
            guard !Task.isCancelled else { return }
            switch saveResult {
            case .success(let sessionId):
                let fallback: CapturedSpeakingDraft
                if case .speaking(let s) = prepared { fallback = s } else { fallback = initialSpeaking }
                let counts: (title: String, recorded: Int, total: Int) = await Task.detached(priority: .userInitiated) {
                    let title = (try? db.fetchSpeakingSession(id: sessionId))?.topicTitle ?? fallback.topicTitle
                    if let turns = try? db.fetchSpeakingTurns(sessionId: sessionId), !turns.isEmpty {
                        return (title, turns.filter(\.hasUserAudio).count, turns.count)
                    }
                    return (title, fallback.recordedQuestionCount, fallback.questions.count)
                }.value
                guard !Task.isCancelled else { return }
                self.recordSavedDraft(prepared, fingerprint: fp)
                self.onSpeakingAutoSaved?(counts.title, counts.recorded, counts.total, fp, media?.diagnosticMessage)
            case .failure(let error):
                Self.logger.error("Silent speaking auto-save failed: \(error.localizedDescription, privacy: .public)")
                self.onSpeakingAutoSaveFailed?("自动保存口语录音失败：\(error.localizedDescription)")
            }
            self.advanceSpeakingSaveQueue(for: fp)
        }
    }
}

// MARK: - Safari-Style 2pt Top Loading Progress Hairline & Recovery Bar

private struct PracticeLoadingProgressBar: View {
    @ObservedObject var loadProgress: KoolearnLoadProgressState
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        let clamped = loadProgress.estimatedProgress.isFinite ? min(max(loadProgress.estimatedProgress, 0), 1) : 0
        let isVisible = loadProgress.isLoading || (clamped > 0.001 && clamped < 0.999)
        DSProgressHairline(progress: isVisible ? max(0.06, clamped) : 1.0)
            .opacity(isVisible ? 1 : 0)
            .animation(reduceMotion ? nil : .easeOut(duration: 0.24), value: isVisible)
    }
}

private struct PracticeCaptureRecoveryBar: View {
    let event: AutoCaptureFailureEvent
    let isSavingSnapshot: Bool
    let onRetry: () -> Void
    let onSaveDiagnosticSnapshot: () -> Void
    let onDismiss: () -> Void

    var body: some View {
        let msg = (event.reason == "dom_observer_timeout" || event.reason == "readiness_timeout")
            ? "自动收录未完成：页面结果加载超时，可重试或保存诊断快照"
            : "自动收录未完成：未能自动识别本页结果，可重试或保存诊断快照"
        DSInlineBanner(msg, icon: .warning) {
            DSTextButton("重试", isDisabled: isSavingSnapshot, action: onRetry)
            DSTextButton(isSavingSnapshot ? "保存中" : "保存诊断快照", muted: true, isDisabled: isSavingSnapshot, action: onSaveDiagnosticSnapshot)
            DSIconButton(.xmark, label: "关闭提示", tooltip: "关闭", layout: .flushSlot, action: onDismiss)
        }
    }
}

private struct PracticeWebProcessRecoveryBar: View {
    let controller: KoolearnWebController
    @State private var needsManualReload: Bool
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    init(controller: KoolearnWebController) {
        self.controller = controller
        self._needsManualReload = State(initialValue: controller.webProcessTerminatedNeedsManualReload)
    }

    var body: some View {
        Group {
            if needsManualReload {
                DSInlineBanner("页面进程已重置：网页渲染进程多次中断，点击重新加载即可恢复当前练习页", icon: .warning) {
                    DSTextButton("重新加载", flushRail: .trailing) { controller.recoverFromWebProcessTermination() }
                }
                .transition(.move(edge: .top).combined(with: .opacity))
            }
        }
        .animation(reduceMotion ? nil : .snappy(duration: 0.20), value: needsManualReload)
        .onReceive(controller.$webProcessTerminatedNeedsManualReload.removeDuplicates()) {
            if needsManualReload != $0 { needsManualReload = $0 }
        }
    }
}

// MARK: - Isolated Practice Toolbar & Selection Clip Host

private struct PracticeToolbarView: View {
    @ObservedObject var controller: KoolearnWebController
    let isActive: Bool
    let isCapturing: Bool
    let onTriggerCapture: () -> Void

    private var safeZoom: Double { controller.pageZoom.isFinite ? controller.pageZoom : 1.0 }
    private var canZoomOut: Bool { safeZoom > KoolearnWebController.minZoom + 0.001 }
    private var canZoomIn: Bool { safeZoom < KoolearnWebController.maxZoom - 0.001 }
    private var zoomPercentValue: Int { Int(min(max(safeZoom * 100.0, 50.0), 300.0).rounded()) }

    var body: some View {
        DSPageToolbar {
            HStack(spacing: DS.Space.s4) {
                DSIconButton(.arrowLeft5, label: "后退", tooltip: "后退", layout: .flushSlot, isDisabled: !controller.canGoBack) {
                    controller.goBack()
                }
                DSIconButton(.arrowRight5, label: "前进", tooltip: "前进", layout: .flushSlot, isDisabled: !controller.canGoForward) {
                    controller.goForward()
                }
                DSIconButton(.rotateRight, label: "刷新", tooltip: "刷新 ⌘R", layout: .flushSlot) { controller.reload() }
            }
            .fixedSize()
        } center: {
            FlatTabs(
                items: KoolearnPracticeTab.allCases,
                selection: Binding(get: { controller.activeTab }, set: { controller.selectTab($0) }), title: \.title
            )
            .fixedSize()
        } trailing: {
            HStack(spacing: DS.Space.s3) {
                DesktopMenuIconButton(
                    .more, label: "更多选项", layout: .flushSlot, debugId: "practice.more",
                    alignment: .trailing, tooltip: "更多", nodes: buildMoreMenuNodes
                )
                if controller.shouldShowLoginButton {
                    DSTextButton("登录", flushRail: .trailing, tooltip: "登录新东方") { controller.triggerLogin() }.transition(.opacity)
                }
            }
            .fixedSize()
        }
        .background {
            if isActive {
                ZStack {
                    Button("") { if canZoomOut { controller.zoomOut() } }.keyboardShortcut("-", modifiers: .command)
                    Button("") { if canZoomIn { controller.zoomIn() } }.keyboardShortcut("+", modifiers: .command)
                    Button("") { if canZoomIn { controller.zoomIn() } }.keyboardShortcut("=", modifiers: .command)
                    Button("") { controller.resetZoom() }.keyboardShortcut("0", modifiers: .command)
                }
                .frame(width: 0, height: 0).opacity(0).accessibilityHidden(true)
            }
        }
    }

    private func buildMoreMenuNodes() -> [DesktopMenuNode] {
        [
            .group(id: "practice.zoomGroup", items: [
                .submenu(id: "practice.zoom", title: "网页缩放", trailingText: "\(zoomPercentValue)%", children: [
                    .item(
                        id: "practice.zoom.out", title: "缩小", trailingText: "⌘−",
                        isSelected: safeZoom < 0.99, isDisabled: !canZoomOut, action: controller.zoomOut
                    ),
                    .item(
                        id: "practice.zoom.in", title: "放大", trailingText: "⌘+",
                        isSelected: safeZoom > 1.01, isDisabled: !canZoomIn, action: controller.zoomIn
                    ),
                    .toggle(
                        id: "practice.zoom.reset", title: "实际大小",
                        isOn: abs(safeZoom - 1.0) <= 0.01, trailingText: "⌘0", action: controller.resetZoom
                    ),
                ]),
            ]),
            .group(id: "practice.pureGroup", items: [
                .toggle(id: "practice.pureMode", title: "纯净模式", isOn: controller.isPureModeEnabled) {
                    controller.setPureMode(!controller.isPureModeEnabled)
                },
            ]),
            .group(id: "practice.captureGroup", items: [
                .item(
                    id: "practice.recapture", title: "重新抓取当前页",
                    trailingText: isCapturing ? "抓取中" : nil, isDisabled: isCapturing, action: { onTriggerCapture() }
                ),
            ]),
        ]
    }
}

private struct PracticeSelectionClipHost: View {
    let controller: KoolearnWebController
    @ObservedObject var selectionState: KoolearnSelectionState
    let databaseManager: DatabaseManager
    let isCaptureSheetPresented: Bool
    let onClipSaved: () -> Void
    let onError: (String) -> Void

    @StateObject private var clipHostController = SelectionClipHostController()
    @State private var previewSelectionClip: SelectionClipDraft? = Self.makePreviewSelectionClip()

    private static func makePreviewSelectionClip() -> SelectionClipDraft? {
        let raw = PracticeDraftHelpers.trimmed(ProcessInfo.processInfo.environment["IELTS_PREVIEW_CLIP_POPOVER"] ?? "").lowercased()
        guard raw == "1" || raw == "true" || raw == "yes" else { return nil }
        return SelectionClipDraft(
            selectedText: "mitigate storm surges",
            contextSentence: "Coastal wetlands help mitigate storm surges during extreme tides and protect inland habitats "
                + "from erosion, yet urban expansion has steadily reduced their coverage in recent decades.",
            highlightStart: 22, highlightEnd: 43, note: "", skill: .reading, sourceTest: "剑18 Test 1", sourceURL: "",
            anchorX: 336, anchorY: 228, anchorWidth: 168, anchorHeight: 22
        )
    }

    private var displayedSelectionClip: SelectionClipDraft? {
        (selectionState.isPureModeEnabled && !isCaptureSheetPresented)
            ? (selectionState.activeSelectionClip ?? previewSelectionClip) : nil
    }

    var body: some View {
        let reportClipError: (String) -> Void = { onError("保存词句失败：\($0)") }
        SelectionClipHostOverlay(
            controller: clipHostController, databaseManager: databaseManager,
            isSuppressed: !selectionState.isPureModeEnabled || isCaptureSheetPresented,
            onLookUp: { controller.lookUpInSystemDictionary($0) },
            onToggleHighlight: { draft in
                previewSelectionClip = nil
                if draft.overlapsHighlight { controller.removeHighlightsInCurrentSelection(fallbackDraft: draft) }
                else { controller.highlightCurrentSelection(fallbackDraft: draft) }
            },
            onClearSelection: {
                previewSelectionClip = nil
                controller.clearWebSelection()
            },
            onClipSaved: onClipSaved, onError: reportClipError
        )
        .onAppear {
            clipHostController.present(displayedSelectionClip)
            controller.onQuickSaveSelection = { draft in
                previewSelectionClip = nil
                if clipHostController.save(draft, databaseManager: databaseManager, onSaved: onClipSaved, onError: reportClipError) {
                    controller.clearWebSelection()
                }
            }
            controller.onHighlightStatusChanged = { clipHostController.showStatus($0) }
            controller.onHighlightActionFailed = { clipHostController.showError($0) }
        }
        .onDisappear {
            controller.onQuickSaveSelection = nil
            controller.onHighlightStatusChanged = nil
            controller.onHighlightActionFailed = nil
        }
        .onChange(of: isCaptureSheetPresented) { _, presented in
            if presented {
                previewSelectionClip = nil
                clipHostController.dismiss()
            }
        }
        .onChange(of: displayedSelectionClip) { _, current in clipHostController.present(current) }
    }
}

// MARK: - Session Auto-Capture Dismissal Memory & Sheet Identifiable Adapter

@MainActor
public final class PracticeAutoCaptureSession {
    public static let shared = PracticeAutoCaptureSession()
    public var dismissedRichnessByFingerprint: [String: DraftRichness] = [:]
    private var dismissedEssayTextByFingerprint: [String: String] = [:]

    public func recordDismissed(fingerprint: String, richness: DraftRichness, essayText: String? = nil) {
        let fp = PracticeDraftHelpers.trimmed(fingerprint)
        guard !fp.isEmpty else { return }
        if dismissedRichnessByFingerprint[fp].map({ richness > $0 }) ?? true { dismissedRichnessByFingerprint[fp] = richness }
        if let text = PracticeDraftHelpers.nonEmpty(essayText) { dismissedEssayTextByFingerprint[fp] = text }
    }

    public func shouldSuppress(fingerprint: String, incomingRichness: DraftRichness, draft: CaptureDraft? = nil) -> Bool {
        if case .speaking = draft { return false }
        let fp = PracticeDraftHelpers.trimmed(fingerprint)
        guard let dismissed = dismissedRichnessByFingerprint[fp] else { return false }
        let diffEssay = dismissedEssayTextByFingerprint[fp].flatMap { essay in
            draft.map { PracticeDraftHelpers.hasDifferentWritingEssay($0, than: essay) }
        } ?? false
        return !diffEssay && incomingRichness <= dismissed
    }

    public func clearDismissed(fingerprint: String) {
        let fp = PracticeDraftHelpers.trimmed(fingerprint)
        guard !fp.isEmpty else { return }
        dismissedRichnessByFingerprint.removeValue(forKey: fp)
        dismissedEssayTextByFingerprint.removeValue(forKey: fp)
    }

    public func clearAllDismissed() {
        dismissedRichnessByFingerprint.removeAll()
        dismissedEssayTextByFingerprint.removeAll()
    }
}

private struct PresentedCaptureDraft: Identifiable {
    var id = UUID()
    let draft: CaptureDraft
    var runContext: CaptureRunContext? = nil
}
