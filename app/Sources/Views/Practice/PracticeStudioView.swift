import Combine
import IELTSData
import IELTSWeb
import SwiftUI

public struct PracticeStudioView: View {
    private struct InlineNotice: Equatable {
        let message: String
        let kind: DSStatusPill.Kind
        let dismissible: Bool
        var actionTitle: String? = nil
        var onAction: (() -> Void)? = nil

        static func == (lhs: InlineNotice, rhs: InlineNotice) -> Bool {
            lhs.message == rhs.message && lhs.kind == rhs.kind && lhs.dismissible == rhs.dismissible && lhs.actionTitle == rhs.actionTitle
        }
    }

    private let controller: KoolearnWebController
    private let databaseManager: DatabaseManager
    private let observabilityRecorder: ObservabilityRecorder?
    @Binding private var presentedDraft: CaptureDraft?
    private let isActive: Bool
    @Binding private var pendingAutoCaptureCount: Int
    private let onCaptureSaved: (_ skill: Skill, _ fingerprint: String?) -> Void
    private let onClipSaved: () -> Void
    private let onClipRemoved: () -> Void
    private let onShowNotice: ((_ message: String, _ kind: DSStatusPill.Kind) -> Void)?

    @StateObject private var autoCapture = PracticeAutoCaptureCoordinator()
    @State private var presentedSheetItem: PresentedCaptureDraft?
    @State private var isCapturing = false
    @State private var isSavingDiagnosticSnapshot = false
    @State private var captureRecoveryEvent: AutoCaptureFailureEvent?
    @State private var hasDismissedLoginBanner = false
    @State private var inlineNotice: InlineNotice?
    @State private var inlineNoticeTask: Task<Void, Never>?
    @State private var lifecycleToken: UInt64?
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    public init(
        controller: KoolearnWebController, databaseManager: DatabaseManager,
        observabilityRecorder: ObservabilityRecorder? = nil, presentedDraft: Binding<CaptureDraft?>,
        isActive: Bool = true, pendingAutoCaptureCount: Binding<Int> = .constant(0),
        onCaptureSaved: @escaping (_ skill: Skill, _ fingerprint: String?) -> Void,
        onClipSaved: @escaping () -> Void = {},
        onClipRemoved: @escaping () -> Void = {},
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
        self.onClipRemoved = onClipRemoved
        self.onShowNotice = onShowNotice
    }

    private var resolvedObservabilityRecorder: ObservabilityRecorder? { observabilityRecorder ?? controller.observabilityRecorder }
    private var hasPresentedSheet: Bool { presentedSheetItem != nil || presentedDraft != nil }

    public var body: some View {
        VStack(spacing: 0) {
            PracticeToolbarView(
                controller: controller,
                observabilityRecorder: resolvedObservabilityRecorder,
                isActive: isActive,
                isCapturing: isCapturing,
                onTabSelected: { captureRecoveryEvent = nil },
                onTogglePureMode: handlePureModeToggle,
                onTriggerCapture: {
                    resolvedObservabilityRecorder?.recordClick(
                        controlId: "practice_recapture",
                        surface: "practice",
                        entityType: "practice_capture",
                        entityId: "manual_recapture",
                        meta: ["trigger": "more_menu"]
                    )
                    Task { await triggerCapture() }
                }
            )
            PracticeWebProcessRecoveryBar(controller: controller)
            PracticeLoginNoticeBar(
                controller: controller,
                isDismissed: $hasDismissedLoginBanner
            )
            if let failureEvent = captureRecoveryEvent {
                PracticeCaptureRecoveryBar(
                    event: failureEvent, isSavingSnapshot: isSavingDiagnosticSnapshot,
                    onRetry: { handleRetryFailedAutoCapture(failureEvent) },
                    onSaveDiagnosticSnapshot: { Task { await saveDiagnosticSnapshotFromRecoveryBar(for: failureEvent) } },
                    onDismiss: {
                        resolvedObservabilityRecorder?.recordClick(
                            controlId: "capture_recovery_dismiss",
                            surface: "practice",
                            entityType: "capture_recovery",
                            entityId: failureEvent.reason
                        )
                        resolvedObservabilityRecorder?.recordErrorAndRecovery(
                            category: .capture, source: "practice_auto_capture", code: failureEvent.reason,
                            message: failureEvent.detail.dsNonEmpty ?? failureEvent.reason, recovery: .dismiss
                        )
                        captureRecoveryEvent = nil
                    }
                )
            }
            ZStack(alignment: .topLeading) {
                KoolearnWebView(controller: controller).frame(maxWidth: .infinity, maxHeight: .infinity)
                PracticeOfflineFallbackHost(
                    controller: controller,
                    loadProgress: controller.loadProgress,
                    isActive: isActive
                )
                .zIndex(1)
                PracticeLoadingProgressBar(loadProgress: controller.loadProgress, isCapturing: isCapturing).zIndex(2)
                PracticeSelectionClipHost(
                    controller: controller, selectionState: controller.selectionState, databaseManager: databaseManager,
                    observabilityRecorder: resolvedObservabilityRecorder,
                    isCaptureSheetPresented: hasPresentedSheet,
                    onClipSaved: onClipSaved, onClipRemoved: onClipRemoved, onError: emitErrorNotice
                )
                .zIndex(1)
            }
            .overlay(alignment: .top) {
                if let notice = inlineNotice {
                    DSStatusPill(
                        message: notice.message, kind: notice.kind,
                        actionTitle: notice.actionTitle,
                        onAction: notice.onAction.map { handler in
                            {
                                resolvedObservabilityRecorder?.recordClick(
                                    controlId: "inline_notice_action",
                                    surface: "practice",
                                    entityType: "inline_notice",
                                    entityId: notice.actionTitle ?? "action",
                                    meta: ["kind": Self.inlineNoticeKindLabel(notice.kind)]
                                )
                                dismissInlineNotice()
                                handler()
                            }
                        },
                        onDismiss: notice.dismissible ? {
                            resolvedObservabilityRecorder?.recordClick(
                                controlId: "inline_notice_dismiss",
                                surface: "practice",
                                entityType: "inline_notice",
                                entityId: "dismiss",
                                meta: ["kind": Self.inlineNoticeKindLabel(notice.kind)]
                            )
                            dismissInlineNotice()
                        } : nil
                    )
                    .obsSkipAutoClick(true)
                    .padding(.top, DS.Space.s3)
                    .allowsHitTesting(notice.dismissible || notice.onAction != nil)
                    .transition(.move(edge: .top).combined(with: .opacity))
                }
            }
            .animation(reduceMotion ? nil : .easeOut(duration: 0.18), value: inlineNotice)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .background(DS.Color.canvas)
        .obsScreen("practice")
        .environment(\.isIntentRevealActive, isActive)
        .onAppear { handleAppear() }
        .onChange(of: isActive) { oldActive, newActive in
            autoCapture.isActive = newActive
            if newActive {
                autoCapture.reconcileSheetPresentationState(hasPresentedSheet: hasPresentedSheet)
                autoCapture.drainNextQueuedIfReady(delayNanoseconds: 0)
            } else {
                LocalDictionaryPopoverPresenter.shared.dismiss()
                if oldActive {
                    controller.flushPracticeActivityInWebView()
                    controller.trimTransientMemoryOnLeave()
                }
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
            controller.flushPracticeActivityInWebView()
            if let token = lifecycleToken {
                ObservabilityLifecycleBridge.shared.unregister(token)
                lifecycleToken = nil
            }
            controller.onAutoCaptureDetectedWithContext = nil
            controller.onAutoCaptureFailed = nil
            controller.onExplicitReload = nil
            controller.onExplicitReloadRoute = nil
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

    private func handleAppear() {
        controller.configureDatabaseManager(databaseManager)
        if let observabilityRecorder, controller.observabilityRecorder == nil { controller.observabilityRecorder = observabilityRecorder }
        if let recorder = resolvedObservabilityRecorder { KoolearnMediaDownloader.configureObservabilityRecorder(recorder) }
        let webController = controller
        Task.detached(priority: .utility) {
            let fontData = GeistFontRegistry.variableFontData()
            await MainActor.run { webController.configureGeistWebFont(data: fontData) }
        }
        controller.onPresentLocalDictionaryLookup = { LocalDictionaryPopoverPresenter.shared.present(term: $0, relativeTo: $1, of: $2) }
        if let existingToken = lifecycleToken {
            ObservabilityLifecycleBridge.shared.unregister(existingToken)
        }
        lifecycleToken = ObservabilityLifecycleBridge.shared.register(
            onResignActive: { [weak webController] in webController?.flushPracticeActivityInWebView() },
            onVisibilityChanged: { [weak webController] visible in
                if !visible { webController?.flushPracticeActivityInWebView() }
            },
            onTerminate: { [weak webController] in webController?.flushPracticeActivityInWebView() }
        )
        configureAutoCaptureCoordinator()
        syncPresentedSheetFromExternalDraft(presentedDraft)
    }

    private func captureSheet(for item: PresentedCaptureDraft) -> some View {
        let webController = controller
        let store = databaseManager.attachmentStore
        let recorder = resolvedObservabilityRecorder
        let dismissIfCurrent: () -> Bool = {
            guard presentedSheetItem?.id == item.id else { return false }
            presentedSheetItem = nil
            presentedDraft = nil
            return true
        }
        return CaptureSheetView(
            draft: item.draft, databaseManager: databaseManager,
            observabilityRecorder: recorder, runContext: item.runContext,
            prepareDraftForSaveWithOutcome: {
                if let recorder { KoolearnMediaDownloader.configureObservabilityRecorder(recorder) }
                return await webController.cacheRemoteMediaWithDiagnostics($0, attachmentStore: store)
            },
            onMediaWarning: { onShowNotice?($0, .info) },
            onSaveFailed: { autoCapture.markActiveSheetSaveFailed(sheetId: item.id) },
            onSaved: { savedDraft, savedRichness in
                let meta = PracticeDraftHelpers.draftMetadata(of: savedDraft)
                autoCapture.handleSheetSaved(
                    sheetId: item.id, draft: savedDraft, fingerprint: meta.fp,
                    richness: savedRichness, expectDismissCallback: dismissIfCurrent()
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
            isActive: isActive, isPresentingSheet: hasPresentedSheet,
            onPresentDraft: { sheetId, draft, runContext in
                presentedSheetItem = PresentedCaptureDraft(id: sheetId, draft: draft, runContext: runContext)
                presentedDraft = draft
            },
            onSpeakingAutoSaved: { topicTitle, recorded, total, savedFp, mediaWarning in
                let title = topicTitle.dsNonEmpty ?? "口语练习"
                let suffix = total > 0 ? "（已录 \(recorded)/\(total) 题）" : ""
                showInlineNotice("已自动保存口语录音：\(title)\(suffix)", kind: .success, dismissible: false, duration: .milliseconds(3200))
                if let warning = mediaWarning?.dsNonEmpty { onShowNotice?(warning, .info) }
                onCaptureSaved(.speaking, savedFp)
            },
            onSpeakingAutoSaveFailed: { onShowNotice?($0, .error) },
            onPendingCountChanged: { pendingAutoCaptureCount = $0 }
        )

        let coordinator = autoCapture
        controller.onAutoCaptureDetectedWithContext = { draft, fp, ctx in
            captureRecoveryEvent = nil
            coordinator.handleAutoCaptureDetected(draft: draft, fingerprint: fp, runContext: ctx)
        }
        controller.onAutoCaptureFailed = { event in
            captureRecoveryEvent = event
            resolvedObservabilityRecorder?.recordEdgeState(
                kind: .capturePartial, screen: "practice", detail: event.reason
            )
            if controller.observabilityRecorder == nil, let recorder = resolvedObservabilityRecorder {
                recorder.recordCaptureRun(Self.makeAutoCaptureFailureRunDraft(event))
            }
        }
        let webCtrl = controller
        controller.onExplicitReload = nil
        controller.onExplicitReloadRoute = { routeURL, routeKey in
            captureRecoveryEvent = nil
            coordinator.handleExplicitReload(routeURL: routeURL ?? webCtrl.currentURL, routeKey: routeKey)
        }
    }

    @MainActor
    private func runManualCapture(
        setBusy: (Bool) -> Void, errorPrefix: String,
        onCaptured: (CaptureDraft, CaptureRunContext) async throws -> Void
    ) async {
        guard !isCapturing && !isSavingDiagnosticSnapshot else { return }
        setBusy(true)
        defer { setBusy(false) }
        do {
            let captured = try await controller.captureCurrentPageWithContext()
            captureRecoveryEvent = nil
            try await onCaptured(captured.draft, captured.context)
        } catch {
            emitErrorNotice("\(errorPrefix)：\(error.localizedDescription)")
        }
    }

    @MainActor
    private func handlePureModeToggle(_ nextEnabled: Bool) {
        let t0 = RuntimePerfSampler.monotonicUptimeNanoseconds()
        let previous = controller.isPureModeEnabled
        controller.setPureMode(nextEnabled)
        let ms = Double(RuntimePerfSampler.monotonicUptimeNanoseconds() &- t0) / 1_000_000.0
        resolvedObservabilityRecorder?.recordOptimisticUpdate(
            action: "pure_mode_toggle", entityType: "practice_pure_mode",
            entityId: nextEnabled ? "on" : "off", outcome: .committed, durationMs: ms
        )
        let msg = nextEnabled
            ? "已开启纯净模式，划选词句可快捷收藏"
            : "已关闭纯净模式，恢复原始页面视图"
        showInlineNotice(
            msg,
            kind: .info,
            dismissible: true,
            duration: .milliseconds(3500),
            actionTitle: "撤销",
            onAction: {
                let undoStart = RuntimePerfSampler.monotonicUptimeNanoseconds()
                controller.setPureMode(previous)
                let undoMs = Double(RuntimePerfSampler.monotonicUptimeNanoseconds() &- undoStart) / 1_000_000.0
                resolvedObservabilityRecorder?.recordOptimisticUpdate(
                    action: "pure_mode_undo", entityType: "practice_pure_mode",
                    entityId: previous ? "on" : "off", outcome: .committed, durationMs: undoMs
                )
            }
        )
    }

    @MainActor
    private func triggerCapture() async {
        showInlineNotice("正在识别当前页面练习结果…", kind: .info, dismissible: false, duration: .seconds(10))
        await runManualCapture(setBusy: { isCapturing = $0 }, errorPrefix: "抓取失败") {
            dismissInlineNotice()
            presentManualDraft($0, runContext: $1)
        }
        if inlineNotice?.message == "正在识别当前页面练习结果…" { dismissInlineNotice() }
    }

    @MainActor
    private func handleRetryFailedAutoCapture(_ event: AutoCaptureFailureEvent) {
        resolvedObservabilityRecorder?.recordErrorAndRecovery(
            category: .capture, source: "practice_auto_capture", code: event.reason,
            message: event.detail.dsNonEmpty ?? event.reason, recovery: .retry
        )
        captureRecoveryEvent = nil
        let retryRouteKey = PracticeAutoCaptureSession.normalizedRouteKey(from: event.url)
        if let fp = event.fingerprint.dsNonEmpty {
            PracticeAutoCaptureSession.shared.clearDismissed(fingerprint: fp)
        }
        if !retryRouteKey.isEmpty {
            PracticeAutoCaptureSession.shared.clearDismissed(forRouteKey: retryRouteKey)
        } else if event.fingerprint.dsNonEmpty == nil {
            PracticeAutoCaptureSession.shared.clearAllDismissed()
        }
        controller.retryAutoCapture()
    }

    @MainActor
    private func saveDiagnosticSnapshotFromRecoveryBar(for failureEvent: AutoCaptureFailureEvent) async {
        resolvedObservabilityRecorder?.recordErrorAndRecovery(
            category: .capture, source: "practice_auto_capture", code: failureEvent.reason,
            message: failureEvent.detail.dsNonEmpty ?? failureEvent.reason, recovery: .fallback
        )
        await runManualCapture(setBusy: { isSavingDiagnosticSnapshot = $0 }, errorPrefix: "保存诊断快照失败") { draft, ctx in
            guard case .snapshot(let snapshot) = draft else { return presentManualDraft(draft, runContext: ctx) }
            let db = databaseManager
            let recorder = resolvedObservabilityRecorder
            try await Task.detached(priority: .userInitiated) {
                let t0 = RuntimePerfSampler.monotonicUptimeNanoseconds()
                let id = try db.saveRawSnapshot(snapshot)
                let dbMs = Double(RuntimePerfSampler.monotonicUptimeNanoseconds() &- t0) / 1_000_000.0
                if let recorder {
                    recorder.recordCaptureRun(Self.makeRecoverySnapshotRunDraft(
                        snapshot: snapshot, rawCaptureId: id, dbMs: dbMs, runContext: ctx, failureEvent: failureEvent
                    ))
                }
            }.value
            onCaptureSaved(.listening, nil)
            onShowNotice?("已保存诊断快照，可在 Antigravity 中排查", .info)
        }
    }

    nonisolated private static func mergedRecentBridgeErrors(
        primary: [CaptureBridgeRecentError], fallback: [CaptureBridgeRecentError]
    ) -> [CaptureBridgeRecentError] {
        if fallback.isEmpty { return primary }
        if primary.isEmpty { return fallback }
        var seen = Set(primary)
        var merged = primary
        for item in fallback where seen.insert(item).inserted { merged.append(item) }
        return Array(merged.prefix(8))
    }

    nonisolated private static func appendFailureEventMeta(
        _ event: AutoCaptureFailureEvent, into meta: inout [String: String], runContext: CaptureRunContext?
    ) {
        let prefix = runContext != nil ? "recovery_" : ""
        meta["\(prefix)failure_reason"] = event.reason
        if let routeMs = event.routeToDispatchMs, routeMs.isFinite {
            let routeKey = (runContext?.routeToDispatchMs == nil) ? "route_to_dispatch_ms" : "recovery_route_to_dispatch_ms"
            meta[routeKey] = String(format: "%.2f", max(0, routeMs))
        }
        if let trigger = event.triggerSource.dsNonEmpty { meta["\(prefix)trigger_source"] = trigger }
        if let detail = event.detail.dsNonEmpty {
            meta[runContext != nil ? "recovery_failure_detail" : "error_detail"] = ObsSanitizer.sanitizeText(detail, maxLength: 160)
        }
        let errors = runContext.map { mergedRecentBridgeErrors(primary: $0.recentBridgeErrors, fallback: event.recentErrors) } ?? event.recentErrors
        if !errors.isEmpty, let encoded = ObsCompactJSON.encode(errors) { meta["recent_bridge_errors"] = encoded }
        for (k, v) in event.bridgeDiagnostics where v > 0 && (runContext?.bridgeDiagnostics[k, default: 0] ?? 0) == 0 {
            meta["bridge_\(k)"] = "\(v)"
        }
    }

    nonisolated public static func makeAutoCaptureFailureRunDraft(
        _ event: AutoCaptureFailureEvent, rawCaptureId: Int64? = nil
    ) -> ObsCaptureRunDraft {
        let pageKind = event.pageKind.dsNonEmpty ?? "unknown"
        let trimmedDetail = event.detail.dsTrimmed
        let anomaly = CaptureQualityAnomaly(
            code: event.reason, severity: "error",
            message: "Auto-capture failed on route (\(event.reason), retries=\(event.retries))\(trimmedDetail.isEmpty ? "" : ": \(trimmedDetail)")."
        )
        var meta: [String: String] = [:]
        appendFailureEventMeta(event, into: &meta, runContext: nil)
        return PracticeDraftHelpers.makeCaptureRunDraft(
            draft: nil, fingerprint: event.fingerprint.dsTrimmed, runContext: nil, outcome: .incomplete,
            sourceUrlOverride: event.url, pageKindOverride: pageKind,
            errorCode: event.reason, errorDetail: anomaly.message, rawCaptureId: rawCaptureId,
            anomaliesJSON: ObsCompactJSON.encode([anomaly]), metaExtra: meta,
            attemptGroupIDOverride: event.attemptGroupID
        )
    }

    nonisolated public static func makeRecoverySnapshotRunDraft(
        snapshot: RawSnapshotDraft, rawCaptureId: Int64, dbMs: Double,
        runContext: CaptureRunContext, failureEvent: AutoCaptureFailureEvent?
    ) -> ObsCaptureRunDraft {
        let audit = CaptureQualityAuditor.auditSnapshot(snapshot, richnessBefore: nil, persistedStatus: snapshot.status)
        let isTerminalParse = PracticeDraftHelpers.isTerminalParseFailure(runContext)
        let outcome: ObsCaptureOutcome = isTerminalParse ? .parseError : .incomplete
        let errorCode = isTerminalParse ? (runContext.parseErrorCode ?? "invalid_json") : "recovery_diagnostic_snapshot"
        var metaExtra: [String: String] = ["recovery_bar": "true"]
        if let failureEvent { appendFailureEventMeta(failureEvent, into: &metaExtra, runContext: runContext) }
        return PracticeDraftHelpers.makeCaptureRunDraft(
            draft: .snapshot(snapshot),
            fingerprint: runContext.captureFingerprint.dsNonEmpty ?? (failureEvent?.fingerprint.dsTrimmed ?? ""),
            runContext: runContext, outcome: outcome,
            sourceUrlOverride: snapshot.sourceUrl.dsNonEmpty ?? runContext.sourceUrl.dsNonEmpty ?? (failureEvent?.url ?? ""),
            pageKindOverride: runContext.pageKind.dsNonEmpty ?? failureEvent?.pageKind.dsNonEmpty ?? "unknown",
            dbMs: dbMs, errorCode: errorCode,
            errorDetail: runContext.parseErrorDetail ?? "Diagnostic snapshot saved from recovery bar.",
            rawCaptureId: rawCaptureId, qualityJSON: audit.qualityJSON,
            anomaliesJSON: KoolearnCaptureParser.mergeAnomaliesJSON(audit: audit, parseDiagnostics: runContext.parseDiagnostics),
            richnessAfter: audit.richnessScore, metaExtra: metaExtra,
            savedLogID: nil, targetTable: "raw_captures",
            attemptGroupIDOverride: runContext.attemptGroupID ?? failureEvent?.attemptGroupID
        )
    }

    private static func inlineNoticeKindLabel(_ kind: DSStatusPill.Kind) -> String {
        switch kind {
        case .info: "info"
        case .success: "success"
        case .error: "error"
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
        guard let trimmed = message.dsNonEmpty else { return }
        let sanitized = ObsSanitizer.sanitizeText(trimmed, maxLength: 256)
        ObsLog.ui.error("[PracticeStudio] \(sanitized, privacy: .public)")
        if let onShowNotice {
            onShowNotice(trimmed, .error)
        } else {
            resolvedObservabilityRecorder?.recordUIEvent(
                type: .uiError, entityType: "practice_studio", entityId: "inline_error",
                meta: [
                    "source_module": "practice_studio", "source": "practice_studio",
                    "code": "inline_error", "message": sanitized,
                ]
            )
            showInlineNotice(trimmed, kind: .error, dismissible: true, duration: .seconds(6))
        }
    }

    @MainActor
    private func showInlineNotice(
        _ message: String, kind: DSStatusPill.Kind, dismissible: Bool, duration: Duration,
        actionTitle: String? = nil, onAction: (() -> Void)? = nil
    ) {
        guard let trimmed = message.dsNonEmpty else { return }
        inlineNoticeTask?.cancel()
        inlineNotice = InlineNotice(
            message: trimmed, kind: kind, dismissible: dismissible, actionTitle: actionTitle, onAction: onAction
        )
        inlineNoticeTask = Task { @MainActor in
            try? await Task.sleep(for: duration, clock: .suspending)
            guard !Task.isCancelled else { return }
            inlineNotice = nil
            inlineNoticeTask = nil
        }
    }

    private static func normalizedRouteKey(_ url: URL?) -> String {
        guard let url else { return "" }
        guard var comps = URLComponents(url: url, resolvingAgainstBaseURL: false) else { return url.absoluteString.dsTrimmed }
        comps.fragment = nil
        return (comps.string ?? url.absoluteString).dsTrimmed
    }

    nonisolated public static func isRichnessStrictlyRicher(
        _ incoming: CaptureRichnessScore, than baseline: CaptureRichnessScore
    ) -> Bool {
        let sameShapeRicher = incoming.partCount == baseline.partCount && incoming.tier == baseline.tier
            && incoming.itemCount == baseline.itemCount && incoming.detailScore > baseline.detailScore
        return incoming > baseline || sameShapeRicher
    }

    nonisolated private static func hasDownloadableRemoteURL(_ rawURL: String, sourceUrl: String) -> Bool {
        guard let trimmed = rawURL.dsNonEmpty,
              let resolved = KoolearnMediaDownloader.normalizedDownloadURL(from: trimmed, sourceUrl: sourceUrl)
        else { return false }
        return KoolearnMediaDownloader.isAllowedMediaURL(resolved)
    }

    nonisolated private static func isLocallyCachedOrDownloadable(
        localPath: String, remoteURL: String, sourceUrl: String, attachmentStore: AttachmentStore?
    ) -> Bool {
        if let local = localPath.dsNonEmpty {
            let lower = local.lowercased()
            let isRemote = lower.hasPrefix("http://") || lower.hasPrefix("https://") || lower.hasPrefix("//")
            if !isRemote {
                if let store = attachmentStore, store.existingFileURL(forRelativePath: local) != nil { return true }
            }
        }
        return hasDownloadableRemoteURL(remoteURL, sourceUrl: sourceUrl)
    }

    nonisolated public static func shouldPresentAgainstPersisted(
        _ persisted: PersistedCaptureRichness?, draft: CaptureDraft,
        incomingRichness: CaptureRichnessScore? = nil, attachmentStore: AttachmentStore? = nil
    ) -> Bool {
        guard let persisted else { return true }
        if persisted.isArchivedMatch || persisted.attemptStatus == .archived { return false }

        let incoming = incomingRichness ?? CaptureRichnessScore.evaluate(draft, attachmentStore: attachmentStore)
        let saved = persisted.richnessScore

        switch draft {
        case .objectiveTest(let o):
            if isRichnessStrictlyRicher(incoming, than: saved) { return true }
            if persisted.dedupMatchKind == .canonicalKey {
                let inAuth = CaptureCanonicalIdentity.authoritativeRecordKey(
                    fingerprint: o.captureFingerprint, sourceUrl: o.sourceUrl, skill: o.skill
                )
                let exAuth = CaptureCanonicalIdentity.authoritativeRecordKey(
                    fingerprint: persisted.matchedFingerprint ?? "", sourceUrl: "", skill: o.skill
                )
                if let inAuth, let exAuth, inAuth != exAuth { return true }
            }
            let validRange = (o.skill == .reading) ? 1...3 : 1...4
            let inParts = Set(o.items.map(\.part).filter { validRange.contains($0) })
                .union(o.materials.map(\.part).filter { validRange.contains($0) })
            if !inParts.isEmpty && !persisted.coveredParts.isEmpty && !inParts.isSubset(of: persisted.coveredParts) {
                return true
            }
            if persisted.hasIncompletePartMaterials {
                let expectedParts = Set(o.items.map(\.part).filter { validRange.contains($0) })
                    .union(persisted.coveredParts.filter { validRange.contains($0) })
                if expectedParts.count > 1 {
                    let completeIncomingParts = Set(o.materials.compactMap { m -> Int? in
                        guard validRange.contains(m.part), !m.contentBlocks.isEmpty else { return nil }
                        if o.skill == .listening {
                            guard isLocallyCachedOrDownloadable(
                                localPath: m.audioLocalPath, remoteURL: m.audioUrl,
                                sourceUrl: o.sourceUrl, attachmentStore: attachmentStore
                            ) else { return nil }
                        }
                        return m.part
                    })
                    if expectedParts.isSubset(of: completeIncomingParts) { return true }
                }
            }
            if persisted.hasUncachedMedia {
                var resolvableAudioParts = Set<Int>()
                var resolvableExtraMedia = 0
                for m in o.materials {
                    if isLocallyCachedOrDownloadable(
                        localPath: m.audioLocalPath, remoteURL: m.audioUrl,
                        sourceUrl: o.sourceUrl, attachmentStore: attachmentStore
                    ) {
                        if o.skill == .listening && validRange.contains(m.part) {
                            resolvableAudioParts.insert(m.part)
                        } else {
                            resolvableExtraMedia += 1
                        }
                    }
                    for g in m.questionGroups {
                        let urls = g.imageUrls ?? []
                        let locals = g.imageLocalPaths ?? []
                        let pairCount = max(urls.count, locals.count)
                        for idx in 0..<pairCount {
                            let remote = idx < urls.count ? urls[idx] : ""
                            let local = idx < locals.count ? locals[idx] : ""
                            if isLocallyCachedOrDownloadable(
                                localPath: local, remoteURL: remote,
                                sourceUrl: o.sourceUrl, attachmentStore: attachmentStore
                            ) {
                                resolvableExtraMedia += 1
                            }
                        }
                    }
                }
                if resolvableAudioParts.count + resolvableExtraMedia > saved.cachedMediaCount { return true }
            }
            return false

        case .writing(let w):
            if isRichnessStrictlyRicher(incoming, than: saved) { return true }
            let incomingEssay = DatabaseManager.canonicalWritingComparisonText(w.essayText)
            let existingEssay = DatabaseManager.canonicalWritingComparisonText(persisted.essayNormalizedText ?? "")
            if !incomingEssay.isEmpty && incomingEssay != existingEssay {
                let isTruncatedSnippet = !existingEssay.isEmpty
                    && existingEssay.contains(incomingEssay) && incomingEssay.count < existingEssay.count
                let incomingWords = w.wordCount > 0
                    ? w.wordCount
                    : w.essayText.split(whereSeparator: { $0.isWhitespace || $0.isNewline }).count
                let isMeaningfulRevision = !isTruncatedSnippet && (
                    existingEssay.isEmpty
                    || incomingEssay.count >= existingEssay.count
                    || (incomingWords >= 25 && incomingEssay.count >= 120
                        && (existingEssay.count < 200 || incomingEssay.count * 2 >= existingEssay.count))
                )
                if isMeaningfulRevision { return true }
            }
            if persisted.hasUncachedMedia {
                var resolvableImages = 0
                var seenKeys = Set<String>()
                func countImage(local: String, remote: String) {
                    guard isLocallyCachedOrDownloadable(
                        localPath: local, remoteURL: remote,
                        sourceUrl: w.sourceUrl, attachmentStore: attachmentStore
                    ) else { return }
                    let key = !remote.dsTrimmed.isEmpty
                        ? (AttachmentStore.canonicalRemoteURLKey(remote) ?? remote.dsTrimmed.lowercased())
                        : local.dsTrimmed.lowercased()
                    if !key.isEmpty && seenKeys.insert(key).inserted { resolvableImages += 1 }
                }
                countImage(local: w.imagePath, remote: w.imageUrl)
                let extraCount = max(w.extraImagePaths.count, w.extraImageUrls.count)
                for idx in 0..<extraCount {
                    countImage(
                        local: idx < w.extraImagePaths.count ? w.extraImagePaths[idx] : "",
                        remote: idx < w.extraImageUrls.count ? w.extraImageUrls[idx] : ""
                    )
                }
                if resolvableImages > saved.cachedMediaCount { return true }
            }
            return false

        case .speaking(let s):
            if persisted.dedupMatchKind == .speakingAudioFallback {
                guard persisted.shouldUpgrade(for: draft, attachmentStore: attachmentStore) else { return false }
                return s.questions.contains { q in
                    isLocallyCachedOrDownloadable(
                        localPath: q.userAudioLocalPath, remoteURL: q.userAudioUrl,
                        sourceUrl: s.sourceUrl, attachmentStore: attachmentStore
                    )
                }
            }
            if isRichnessStrictlyRicher(incoming, than: saved) { return true }
            if let persistedMap = persisted.speakingTurnStamps {
                for q in s.questions {
                    guard let stamp = persistedMap[q.normalizedMergeKey] else { return true }
                    let userChanged = stamp.hasUserAudioChanged(comparedTo: q.audioStamp)
                    let userMissingLocal = stamp.userAudioLocalPath.dsTrimmed.isEmpty && q.hasUserAudio
                    if (userChanged || userMissingLocal) && isLocallyCachedOrDownloadable(
                        localPath: q.userAudioLocalPath, remoteURL: q.userAudioUrl,
                        sourceUrl: s.sourceUrl, attachmentStore: attachmentStore
                    ) {
                        return true
                    }
                    let qMissingLocal = stamp.questionAudioLocalPath.dsTrimmed.isEmpty && q.hasQuestionAudio
                    let qUrlDiff = !q.questionAudioUrl.dsTrimmed.isEmpty
                        && CaptureCanonicalIdentity.canonicalMediaIdentity(q.questionAudioUrl)
                            != CaptureCanonicalIdentity.canonicalMediaIdentity(stamp.questionAudioUrl)
                    if (qMissingLocal || (stamp.questionAudioLocalPath.dsTrimmed.isEmpty && qUrlDiff))
                        && isLocallyCachedOrDownloadable(
                            localPath: q.questionAudioLocalPath, remoteURL: q.questionAudioUrl,
                            sourceUrl: s.sourceUrl, attachmentStore: attachmentStore
                        )
                    {
                        return true
                    }
                }
                return false
            }
            if persisted.hasUncachedMedia {
                var resolvableAudio = 0
                for q in s.questions {
                    if isLocallyCachedOrDownloadable(
                        localPath: q.userAudioLocalPath, remoteURL: q.userAudioUrl,
                        sourceUrl: s.sourceUrl, attachmentStore: attachmentStore
                    ) { resolvableAudio += 1 }
                    if isLocallyCachedOrDownloadable(
                        localPath: q.questionAudioLocalPath, remoteURL: q.questionAudioUrl,
                        sourceUrl: s.sourceUrl, attachmentStore: attachmentStore
                    ) { resolvableAudio += 1 }
                }
                return resolvableAudio > saved.cachedMediaCount
            }
            return false

        case .snapshot:
            return false
        }
    }
}

@MainActor
public final class PracticeAutoCaptureCoordinator: ObservableObject {
    nonisolated private static let logger = ObsLog.logger(category: "PracticeAutoCaptureCoordinator")

    public enum RichnessEvaluationSource: String, Equatable, Sendable {
        case autoCaptureDetected
        case activateSheet
        case handleSheetSaved
        case silentSpeakingSave
        case recordSavedDraft
    }

    public struct RichnessEvaluationEvent: Equatable, Sendable {
        public let source: RichnessEvaluationSource
        public let evaluatedOffMainThread: Bool
        public let score: CaptureRichnessScore
    }

    public var onRichnessEvaluatedForTesting: (@Sendable (RichnessEvaluationEvent) -> Void)?

    private struct PendingRichnessEvaluation {
        let fingerprint: String
        let outerFingerprint: String?
        let routeKey: String
        let runContext: CaptureRunContext?
        let task: Task<Void, Never>
    }

    private struct AutoCaptureItem {
        let draft: CaptureDraft
        let fingerprint: String
        let outerFingerprint: String?
        let canonicalKey: String
        let routeKey: String
        let richness: CaptureRichnessScore
        let runContext: CaptureRunContext?
        var lookupMs: Double?
    }

    private typealias RichnessLookupOutcome = (
        persisted: PersistedCaptureRichness?, error: String?, shouldPresent: Bool, lookupMs: Double
    )

    private struct ActiveSheetMeta {
        let id: UUID
        let draft: CaptureDraft
        let runContext: CaptureRunContext?
        var richness: CaptureRichnessScore
        let canonicalKey: String
        let routeKey: String
        let resolvedFingerprint: String
        let outerFingerprint: String?
        let autoFingerprint: String?
        let essayText: String?
        let mode: String
        let richnessLookupMs: Double?
        var hasTerminalFailure: Bool
    }

    public var isActive = true
    public var isPresentingSheet = false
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
    private var lastSavedRichnessByKey: [String: CaptureRichnessScore] = [:]
    private var activeSheet: ActiveSheetMeta?
    private var nextLookupGeneration: UInt64 = 0
    private var inFlightLookupsByKey: [String: (generation: UInt64, item: AutoCaptureItem, task: Task<Void, Never>)] = [:]
    private var nextRichnessEvalId: UInt64 = 0
    private var pendingRichnessEvaluationsById: [UInt64: PendingRichnessEvaluation] = [:]
    private var latestCompletedRichnessEvalByKey: [String: (evalId: UInt64, richness: CaptureRichnessScore)] = [:]
    private var nextSavedEvalId: UInt64 = 0
    private var pendingSavedRichnessTasksById: [UInt64: Task<Void, Never>] = [:]
    private var activeSheetRichnessTask: Task<Void, Never>?
    private var speakingQueueByKey: [String: [AutoCaptureItem]] = [:]
    private var speakingTasksByKey: [String: Task<Void, Never>] = [:]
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
        activeSheetRichnessTask?.cancel()
        pendingRichnessEvaluationsById.values.forEach { $0.task.cancel() }
        pendingSavedRichnessTasksById.values.forEach { $0.cancel() }
        inFlightLookupsByKey.values.forEach { $0.task.cancel() }
        speakingTasksByKey.values.forEach { $0.cancel() }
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
        if let recorder = resolvedRecorder { KoolearnMediaDownloader.configureObservabilityRecorder(recorder) }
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
        activeSheetRichnessTask?.cancel()
        activeSheetRichnessTask = nil
        pendingRichnessEvaluationsById.values.forEach { $0.task.cancel() }
        pendingSavedRichnessTasksById.values.forEach { $0.cancel() }
        inFlightLookupsByKey.values.forEach { $0.task.cancel() }
        speakingTasksByKey.values.forEach { $0.cancel() }
        let cancelled = pendingRichnessEvaluationsById.values.map { ($0.fingerprint, $0.runContext) }
            + inFlightLookupsByKey.values.map { ($0.item.fingerprint, $0.item.runContext) }
            + speakingQueueByKey.values.flatMap { items in items.map { ($0.fingerprint, $0.runContext) } }
        cancelled.forEach { recordCancelledRun(fingerprint: $0.0, runContext: $0.1, reason: "coordinator_cancelled") }
        pendingRichnessEvaluationsById.removeAll()
        latestCompletedRichnessEvalByKey.removeAll()
        pendingSavedRichnessTasksById.removeAll()
        inFlightLookupsByKey.removeAll()
        speakingTasksByKey.removeAll()
        speakingQueueByKey.removeAll()
    }

    public func handleExplicitReload(routeURL: URL?, routeKey explicitRouteKey: String? = nil) {
        let rawURL = (routeURL ?? webController?.currentURL)?.absoluteString ?? ""
        let normalizedFromURL = PracticeAutoCaptureSession.normalizedRouteKey(from: rawURL)
        let routeKey = !normalizedFromURL.isEmpty
            ? normalizedFromURL
            : PracticeAutoCaptureSession.normalizedRouteKey(from: explicitRouteKey ?? "")
        guard !routeKey.isEmpty else {
            PracticeAutoCaptureSession.shared.clearAllDismissed()
            return
        }
        PracticeAutoCaptureSession.shared.clearDismissed(forRouteKey: routeKey)

        let staleEvalIds = pendingRichnessEvaluationsById.compactMap { id, entry in
            PracticeAutoCaptureSession.routeKeysMatch(entry.routeKey, routeKey) ? id : nil
        }
        for id in staleEvalIds {
            if let entry = pendingRichnessEvaluationsById.removeValue(forKey: id) {
                entry.task.cancel()
                recordCancelledRun(fingerprint: entry.fingerprint, runContext: entry.runContext, reason: "route_explicit_reload")
                ack(fingerprint: entry.fingerprint, outerFingerprint: entry.outerFingerprint, status: "incomplete")
            }
        }

        let staleLookupKeys = inFlightLookupsByKey.compactMap { key, entry in
            PracticeAutoCaptureSession.routeKeysMatch(entry.item.routeKey, routeKey) ? key : nil
        }
        for key in staleLookupKeys {
            if let entry = inFlightLookupsByKey.removeValue(forKey: key) {
                entry.task.cancel()
                recordCancelledRun(fingerprint: entry.item.fingerprint, runContext: entry.item.runContext, reason: "route_explicit_reload")
                ackItem(entry.item, status: "incomplete")
            }
        }

        if let candidate = checkingQueuedCandidate,
           PracticeAutoCaptureSession.routeKeysMatch(candidate.routeKey, routeKey)
        {
            queueCheckTask?.cancel()
            queueCheckTask = nil
            checkingQueuedCandidate = nil
            recordCancelledRun(fingerprint: candidate.fingerprint, runContext: candidate.runContext, reason: "route_explicit_reload")
            ackItem(candidate, status: "incomplete")
        }

        if !queue.isEmpty {
            var remaining: [AutoCaptureItem] = []
            remaining.reserveCapacity(queue.count)
            for item in queue {
                if PracticeAutoCaptureSession.routeKeysMatch(item.routeKey, routeKey) {
                    recordCancelledRun(fingerprint: item.fingerprint, runContext: item.runContext, reason: "route_explicit_reload")
                    ackItem(item, status: "incomplete")
                } else {
                    remaining.append(item)
                }
            }
            if remaining.count != queue.count {
                queue = remaining
                onPendingCountChanged?(queue.count)
            }
        }
    }

    public func beginManualSheetPresentation(sheetId: UUID, draft: CaptureDraft, runContext: CaptureRunContext?) {
        activateSheet(id: sheetId, draft: draft, autoFingerprint: nil, runContext: runContext, mode: "manual")
    }

    func activateExternalSheet(sheetId: UUID, draft: CaptureDraft) {
        activateSheet(id: sheetId, draft: draft, autoFingerprint: nil, runContext: nil, mode: "external")
    }

    func finalizeExternalClear() { completeSheetDismissal(trigger: "external_clear", drainDelayNs: 180_000_000) }

    public func markActiveSheetSaveFailed(sheetId: UUID) {
        if activeSheet?.id == sheetId { activeSheet?.hasTerminalFailure = true }
    }

    public func handleSheetSaved(
        sheetId: UUID, draft: CaptureDraft, fingerprint: String,
        richness: CaptureRichnessScore? = nil, expectDismissCallback: Bool = true
    ) {
        let isMatching = (activeSheet == nil || activeSheet?.id == sheetId)
        let matchingMeta = isMatching ? activeSheet : nil
        let effectiveFp = fingerprint.dsNonEmpty
            ?? PracticeDraftHelpers.resolvedFingerprint(draft: draft, fallback: matchingMeta?.resolvedFingerprint, runContext: matchingMeta?.runContext)
        let savedKey = Self.resolvedCanonicalKey(for: draft, fingerprint: effectiveFp)
        let fallbackKey = matchingMeta?.canonicalKey ?? ""

        if let meta = matchingMeta {
            if let fp = meta.autoFingerprint {
                PracticeAutoCaptureSession.shared.clearDismissed(fingerprint: fp, draft: meta.draft)
            }
            if !meta.canonicalKey.isEmpty {
                PracticeAutoCaptureSession.shared.clearDismissed(canonicalKey: meta.canonicalKey)
            }
        }
        if !effectiveFp.isEmpty {
            PracticeAutoCaptureSession.shared.clearDismissed(fingerprint: effectiveFp, draft: draft)
        }
        if !savedKey.isEmpty {
            PracticeAutoCaptureSession.shared.clearDismissed(canonicalKey: savedKey)
        }

        if let meta = matchingMeta {
            ack(fingerprint: meta.resolvedFingerprint, outerFingerprint: meta.outerFingerprint, status: "accepted")
            if !effectiveFp.isEmpty && effectiveFp != meta.resolvedFingerprint && effectiveFp != meta.outerFingerprint {
                ack(fingerprint: effectiveFp, status: "accepted")
            }
        } else if !effectiveFp.isEmpty {
            ack(fingerprint: effectiveFp, status: "accepted")
        }

        if let precomputed = richness {
            recordSavedDraft(draft, fingerprint: effectiveFp, richness: precomputed)
            pruneQueueAfterSave(canonicalKey: savedKey, fallbackKey: fallbackKey, savedDraft: draft, savedRichness: precomputed)
        } else {
            let store = databaseManager?.attachmentStore
            let evalHook = onRichnessEvaluatedForTesting
            nextSavedEvalId &+= 1
            let evalId = nextSavedEvalId
            let task = Task.detached(priority: .userInitiated) { [weak self] in
                let evaluated = Self.evaluateRichness(draft, attachmentStore: store, source: .handleSheetSaved, hook: evalHook)
                await MainActor.run { [weak self] in
                    guard let self, !Task.isCancelled else { return }
                    guard self.pendingSavedRichnessTasksById.removeValue(forKey: evalId) != nil else { return }
                    self.recordSavedDraft(draft, fingerprint: effectiveFp, richness: evaluated)
                    self.pruneQueueAfterSave(canonicalKey: savedKey, fallbackKey: fallbackKey, savedDraft: draft, savedRichness: evaluated)
                    if self.pendingSavedRichnessTasksById.isEmpty {
                        self.drainNextQueuedIfReady(delayNanoseconds: 0)
                    }
                }
            }
            pendingSavedRichnessTasksById[evalId] = task
        }

        guard isMatching else { return }
        activeSheetRichnessTask?.cancel()
        activeSheetRichnessTask = nil
        activeSheet = nil
        finishSheetTransition(sheetId: sheetId, expectDismissCallback: expectDismissCallback)
    }

    private func pruneQueueAfterSave(
        canonicalKey: String, fallbackKey: String, savedDraft: CaptureDraft, savedRichness: CaptureRichnessScore
    ) {
        guard !queue.isEmpty else { return }
        let keys = Set([canonicalKey, fallbackKey].filter { !$0.isEmpty })
        guard !keys.isEmpty else { return }
        var remaining: [AutoCaptureItem] = []
        remaining.reserveCapacity(queue.count)
        for item in queue {
            if keys.contains(item.canonicalKey),
               !PracticeStudioView.isRichnessStrictlyRicher(item.richness, than: savedRichness),
               !Self.isDifferentWritingEssay(incoming: item.draft, existing: savedDraft)
            {
                skipAndAck(item, richnessBefore: savedRichness.detailScore, skipReason: "already_persisted")
            } else {
                remaining.append(item)
            }
        }
        if remaining.count != queue.count {
            queue = remaining
            onPendingCountChanged?(queue.count)
        }
    }

    public func handleSheetCancelled(sheetId: UUID, trigger: String = "cancel_button", expectDismissCallback: Bool = true) {
        let isMatching = (activeSheet?.id == sheetId)
        if isMatching { finalizeActiveSheetDismissal(trigger: trigger) }
        guard isMatching || activeSheet == nil else { return }
        finishSheetTransition(sheetId: sheetId, expectDismissCallback: expectDismissCallback)
    }

    public func handleSheetDidFinishDismissing(trigger: String = "sheet_dismiss") {
        completeSheetDismissal(trigger: trigger, drainDelayNs: postDismissDrainDelayNanoseconds)
    }

    private func completeSheetDismissal(trigger: String, drainDelayNs: UInt64) {
        clearDismissalWatchdog()
        finalizeActiveSheetDismissal(trigger: trigger)
        isPresentingSheet = false
        drainNextQueuedIfReady(delayNanoseconds: drainDelayNs)
    }

    public func reconcileSheetPresentationState(hasPresentedSheet: Bool) {
        if hasPresentedSheet {
            isPresentingSheet = true
        } else if !isAwaitingSheetDismissal && (isPresentingSheet || activeSheet != nil) {
            finalizeActiveSheetDismissal(trigger: "desync_recovery")
            isPresentingSheet = false
        }
    }

    public func recordSavedDraft(_ draft: CaptureDraft, fingerprint: String, richness: CaptureRichnessScore? = nil) {
        let key = Self.resolvedCanonicalKey(for: draft, fingerprint: fingerprint)
        guard !key.isEmpty else { return }
        let evaluated = richness ?? Self.evaluateRichness(
            draft, attachmentStore: databaseManager?.attachmentStore,
            source: .recordSavedDraft, hook: onRichnessEvaluatedForTesting
        )
        if lastSavedRichnessByKey[key].map({ PracticeStudioView.isRichnessStrictlyRicher(evaluated, than: $0) }) ?? true {
            lastSavedRichnessByKey[key] = evaluated
        }
    }

    nonisolated private static func evaluateRichness(
        _ draft: CaptureDraft,
        attachmentStore: AttachmentStore?,
        source: RichnessEvaluationSource,
        hook: (@Sendable (RichnessEvaluationEvent) -> Void)?
    ) -> CaptureRichnessScore {
        let score = CaptureRichnessScore.evaluate(draft, attachmentStore: attachmentStore)
        hook?(RichnessEvaluationEvent(
            source: source,
            evaluatedOffMainThread: !Thread.isMainThread,
            score: score
        ))
        return score
    }

    private static func resolvedCanonicalKey(for draft: CaptureDraft, fingerprint: String) -> String {
        let key = PracticeDraftHelpers.canonicalTrackingKey(for: draft, fingerprint: fingerprint)
        if !key.isEmpty { return key }
        return fingerprint.dsTrimmed
    }

    private static func resolvedRouteKey(for draft: CaptureDraft, runContext: CaptureRunContext?) -> String {
        let url = runContext?.sourceUrl.dsNonEmpty ?? PracticeDraftHelpers.draftMetadata(of: draft).url
        return PracticeAutoCaptureSession.normalizedRouteKey(from: url)
    }

    public func handleAutoCaptureDetected(draft: CaptureDraft, fingerprint: String, runContext: CaptureRunContext? = nil) {
        guard let fp = fingerprint.dsNonEmpty else {
            recordCaptureRun(
                draft: draft, fingerprint: "", runContext: runContext, outcome: .incomplete,
                errorCode: "empty_fingerprint", errorDetail: "Auto-capture draft reached coordinator with an empty fingerprint."
            )
            return
        }
        let outerFp = PracticeDraftHelpers.resolvedOuterFingerprint(runContext: runContext)
        let key = Self.resolvedCanonicalKey(for: draft, fingerprint: fp)
        let routeKey = Self.resolvedRouteKey(for: draft, runContext: runContext)
        let store = databaseManager?.attachmentStore
        let evalHook = onRichnessEvaluatedForTesting
        nextRichnessEvalId &+= 1
        let evalId = nextRichnessEvalId
        let evalTask = Task.detached(priority: .userInitiated) { [weak self] in
            let score = Self.evaluateRichness(draft, attachmentStore: store, source: .autoCaptureDetected, hook: evalHook)
            await MainActor.run { [weak self] in
                guard let self, !Task.isCancelled else { return }
                guard self.pendingRichnessEvaluationsById.removeValue(forKey: evalId) != nil else { return }
                if let latest = self.latestCompletedRichnessEvalByKey[key],
                   evalId < latest.evalId,
                   !PracticeStudioView.isRichnessStrictlyRicher(score, than: latest.richness)
                {
                    self.recordCancelledRun(fingerprint: fp, runContext: runContext, reason: "superseded_out_of_order_richness")
                    self.ack(fingerprint: fp, outerFingerprint: outerFp, status: "accepted")
                    return
                }
                if let latest = self.latestCompletedRichnessEvalByKey[key] {
                    if evalId > latest.evalId {
                        self.latestCompletedRichnessEvalByKey[key] = (evalId, score)
                    }
                } else {
                    self.latestCompletedRichnessEvalByKey[key] = (evalId, score)
                }
                self.continueAutoCaptureDetected(
                    draft: draft, fingerprint: fp, outerFingerprint: outerFp,
                    canonicalKey: key, routeKey: routeKey, richness: score, runContext: runContext
                )
            }
        }
        pendingRichnessEvaluationsById[evalId] = PendingRichnessEvaluation(
            fingerprint: fp, outerFingerprint: outerFp,
            routeKey: routeKey, runContext: runContext, task: evalTask
        )
    }

    private func continueAutoCaptureDetected(
        draft: CaptureDraft, fingerprint fp: String, outerFingerprint outerFp: String?,
        canonicalKey key: String, routeKey: String, richness score: CaptureRichnessScore,
        runContext: CaptureRunContext?
    ) {
        let item = AutoCaptureItem(
            draft: draft, fingerprint: fp, outerFingerprint: outerFp,
            canonicalKey: key, routeKey: routeKey, richness: score,
            runContext: runContext, lookupMs: nil
        )
        if case .speaking = draft { return enqueueOrStartSilentSpeakingSave(item) }
        if isSuppressed(item) {
            cancelInFlightLookup(forKey: key, reason: "suppressed_by_session_dismiss")
            return skipAndAck(item, richnessBefore: nil, skipReason: "session_dismissed")
        }
        if isDuplicateOfActiveSheet(item) {
            return skipAndAck(item, richnessBefore: activeSheet?.richness.detailScore, skipReason: "active_sheet_duplicate")
        }
        if let checking = checkingQueuedCandidate, checking.canonicalKey == key {
            if PracticeStudioView.isRichnessStrictlyRicher(checking.richness, than: item.richness)
                || (checking.richness == item.richness && !Self.isDifferentWritingEssay(incoming: draft, existing: checking.draft))
            {
                return skipAndAck(item, richnessBefore: checking.richness.detailScore, skipReason: "lower_richness_in_flight")
            }
        }
        if let existing = inFlightLookupsByKey[key] {
            if PracticeStudioView.isRichnessStrictlyRicher(existing.item.richness, than: item.richness)
                && !Self.isDifferentWritingEssay(incoming: draft, existing: existing.item.draft)
            {
                return skipAndAck(item, richnessBefore: existing.item.richness.detailScore, skipReason: "lower_richness_in_flight")
            }
            cancelInFlightLookup(forKey: key, reason: "superseded_by_richer_lookup")
        }
        guard let db = databaseManager else {
            return reportUnconfigured(item, detail: "DatabaseManager was nil when auto-capture draft arrived.")
        }

        nextLookupGeneration &+= 1
        let gen = nextLookupGeneration
        let task = runPersistedLookup(db: db, item: item, logPrefix: "Auto-capture") { coord, lookup in
            guard let cur = coord.inFlightLookupsByKey[key], cur.generation == gen else { return }
            coord.inFlightLookupsByKey.removeValue(forKey: key)
            if !coord.skipIfIneligibleAfterLookup(item, lookup: lookup) {
                var enriched = item
                enriched.lookupMs = lookup.lookupMs
                coord.deliverOrEnqueue(enriched)
            }
        }
        inFlightLookupsByKey[key] = (gen, item, task)
    }

    public func drainNextQueuedIfReady(delayNanoseconds: UInt64) {
        guard isActive, !isPresentingSheet, checkingQueuedCandidate == nil, pendingSavedRichnessTasksById.isEmpty, !queue.isEmpty else { return }
        drainTask?.cancel()
        drainTask = Task { @MainActor [weak self] in
            if delayNanoseconds > 0 { try? await Task.sleep(for: .nanoseconds(Int64(clamping: delayNanoseconds)), clock: .suspending) }
            guard !Task.isCancelled, let self else { return }
            self.presentNextFromQueue()
        }
    }

    private func cancelInFlightLookup(forKey key: String, reason: String) {
        guard let existing = inFlightLookupsByKey.removeValue(forKey: key) else { return }
        existing.task.cancel()
        recordCancelledRun(fingerprint: existing.item.fingerprint, runContext: existing.item.runContext, reason: reason)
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

    private func ack(fingerprint: String, outerFingerprint: String? = nil, status: String = "accepted") {
        let primary = fingerprint.dsTrimmed
        if !primary.isEmpty {
            webController?.notifyAutoCaptureResult(fingerprint: primary, status: status)
        }
        if let outer = outerFingerprint?.dsNonEmpty, outer != primary {
            webController?.notifyAutoCaptureResult(fingerprint: outer, status: status)
        }
    }

    private func ackItem(_ item: AutoCaptureItem, status: String = "accepted") {
        ack(fingerprint: item.fingerprint, outerFingerprint: item.outerFingerprint, status: status)
    }

    private func reportUnconfigured(_ item: AutoCaptureItem, detail: String) {
        recordCaptureRun(
            draft: item.draft, fingerprint: item.fingerprint, runContext: item.runContext,
            outcome: .incomplete, errorCode: "coordinator_unconfigured", errorDetail: detail
        )
        ackItem(item, status: "incomplete")
    }

    nonisolated private static func lookupPersistedRichness(
        db: DatabaseManager, item: AutoCaptureItem, logPrefix: String
    ) -> RichnessLookupOutcome {
        let t0 = RuntimePerfSampler.monotonicUptimeNanoseconds()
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
        let lookupMs = Double(RuntimePerfSampler.monotonicUptimeNanoseconds() &- t0) / 1_000_000.0
        return (persisted, err, shouldPresent, lookupMs)
    }

    private func isSuppressed(_ item: AutoCaptureItem) -> Bool {
        PracticeAutoCaptureSession.shared.shouldSuppress(fingerprint: item.fingerprint, incomingRichness: item.richness, draft: item.draft)
    }

    private func requeueAtFront(_ item: AutoCaptureItem) {
        queue.insert(item, at: 0)
        onPendingCountChanged?(queue.count)
    }

    private func skipIfIneligibleAfterLookup(_ item: AutoCaptureItem, lookup: RichnessLookupOutcome) -> Bool {
        if let persisted = lookup.persisted, persisted.isArchivedMatch || persisted.attemptStatus == .archived {
            skipAndAck(
                item, richnessBefore: persisted.detailScore, skipReason: "already_persisted_archived",
                dbLookupError: lookup.error, richnessLookupMs: lookup.lookupMs
            )
            return true
        }
        let reason: String? = isSuppressed(item) ? "session_dismissed"
            : isDuplicateOfActiveSheet(item) ? "active_sheet_duplicate"
            : (!lookup.shouldPresent && !isStrictlyRicherThanSessionSave(item)) ? "already_persisted" : nil
        guard let reason else { return false }
        skipAndAck(
            item, richnessBefore: lookup.persisted?.detailScore, skipReason: reason,
            dbLookupError: lookup.error, richnessLookupMs: lookup.lookupMs
        )
        return true
    }

    private func skipAndAck(
        _ item: AutoCaptureItem, richnessBefore: Int?, skipReason: String,
        dbLookupError: String? = nil, richnessLookupMs: Double? = nil
    ) {
        recordSkippedDuplicateRun(
            item, richnessBefore: richnessBefore, skipReason: skipReason,
            dbLookupError: dbLookupError, richnessLookupMs: richnessLookupMs
        )
        ackItem(item, status: "accepted")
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
        }
    }

    private func enqueue(_ item: AutoCaptureItem) {
        if let idx = queue.firstIndex(where: { $0.canonicalKey == item.canonicalKey }) {
            let existing = queue[idx]
            let isEqualOrRicher = PracticeStudioView.isRichnessStrictlyRicher(item.richness, than: existing.richness)
                || item.richness == existing.richness
                || Self.isDifferentWritingEssay(incoming: item.draft, existing: existing.draft)
            if isEqualOrRicher {
                recordCancelledRun(fingerprint: existing.fingerprint, runContext: existing.runContext, reason: "superseded_in_queue")
                queue[idx] = item
                recordCaptureQueuedEvent(item, replacedExisting: true)
            } else {
                skipAndAck(item, richnessBefore: existing.richness.detailScore, skipReason: "lower_richness_in_queue")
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
        guard let db = databaseManager else {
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
            } else {
                var enriched = candidate
                enriched.lookupMs = lookup.lookupMs
                if coord.isActive && !coord.isPresentingSheet {
                    coord.presentNow(enriched)
                } else {
                    coord.requeueAtFront(enriched)
                }
            }
        }
    }

    private func activateSheet(
        id: UUID, draft: CaptureDraft, autoFingerprint: String?,
        outerFingerprint: String? = nil,
        richness: CaptureRichnessScore? = nil, runContext: CaptureRunContext?, mode: String,
        richnessLookupMs: Double? = nil
    ) {
        clearDismissalWatchdog()
        activeSheetRichnessTask?.cancel()
        activeSheetRichnessTask = nil
        let score = richness ?? CaptureRichnessScore.evaluate(draft, attachmentStore: nil)
        let essayText: String? = {
            if case .writing(let w) = draft { return w.essayText.dsNonEmpty }
            return nil
        }()
        let resolvedFp = autoFingerprint?.dsNonEmpty ?? PracticeDraftHelpers.resolvedFingerprint(draft: draft, runContext: runContext)
        let resolvedOuter = outerFingerprint?.dsNonEmpty ?? PracticeDraftHelpers.resolvedOuterFingerprint(runContext: runContext)
        let canonicalKey = Self.resolvedCanonicalKey(for: draft, fingerprint: resolvedFp)
        let routeKey = Self.resolvedRouteKey(for: draft, runContext: runContext)
        activeSheet = ActiveSheetMeta(
            id: id, draft: draft, runContext: runContext, richness: score,
            canonicalKey: canonicalKey, routeKey: routeKey,
            resolvedFingerprint: resolvedFp, outerFingerprint: resolvedOuter,
            autoFingerprint: autoFingerprint, essayText: essayText,
            mode: mode, richnessLookupMs: richnessLookupMs,
            hasTerminalFailure: PracticeDraftHelpers.isTerminalParseFailure(runContext)
        )
        isPresentingSheet = true
        if richness == nil, let store = databaseManager?.attachmentStore {
            let evalHook = onRichnessEvaluatedForTesting
            activeSheetRichnessTask = Task.detached(priority: .userInitiated) { [weak self] in
                let evaluated = Self.evaluateRichness(draft, attachmentStore: store, source: .activateSheet, hook: evalHook)
                await MainActor.run { [weak self] in
                    guard let self, !Task.isCancelled else { return }
                    guard self.activeSheet?.id == id else { return }
                    self.activeSheet?.richness = evaluated
                    self.activeSheetRichnessTask = nil
                }
            }
        }
        resolvedRecorder?.recordUIEvent(
            type: .captureSheetOpen, entityType: "capture", entityId: resolvedFp.dsNonEmpty,
            meta: baseCaptureUIMeta(draft: draft, runContext: runContext, extra: ["mode": mode])
        )
    }

    private func presentNow(_ item: AutoCaptureItem) {
        let sheetId = UUID()
        webController?.clearWebSelection()
        activateSheet(
            id: sheetId, draft: item.draft, autoFingerprint: item.fingerprint,
            outerFingerprint: item.outerFingerprint,
            richness: item.richness, runContext: item.runContext, mode: "auto",
            richnessLookupMs: item.lookupMs
        )
        onPresentDraft?(sheetId, item.draft, item.runContext)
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
            if watchdogNs > 0 { try? await Task.sleep(for: .nanoseconds(Int64(clamping: watchdogNs)), clock: .suspending) }
            guard !Task.isCancelled, let self, self.awaitingSheetDismissalId == sheetId else { return }
            self.clearDismissalWatchdog()
            self.isPresentingSheet = (self.activeSheet != nil)
            self.drainNextQueuedIfReady(delayNanoseconds: 0)
        }
    }

    private func finalizeActiveSheetDismissal(trigger: String) {
        guard let meta = activeSheet else { return }
        activeSheetRichnessTask?.cancel()
        activeSheetRichnessTask = nil
        activeSheet = nil
        let isTerminal = meta.hasTerminalFailure || PracticeDraftHelpers.isTerminalParseFailure(meta.runContext)
        if let pendingFp = meta.autoFingerprint, !pendingFp.isEmpty {
            if !isTerminal {
                PracticeAutoCaptureSession.shared.recordDismissed(
                    fingerprint: pendingFp, richness: meta.richness, essayText: meta.essayText,
                    draft: meta.draft, routeURL: meta.routeKey
                )
                ack(fingerprint: meta.resolvedFingerprint, outerFingerprint: meta.outerFingerprint, status: "accepted")
            } else {
                ack(fingerprint: meta.resolvedFingerprint, outerFingerprint: meta.outerFingerprint, status: "incomplete")
            }
        }
        guard !isTerminal, let recorder = resolvedRecorder else { return }
        let resolvedFp = PracticeDraftHelpers.resolvedFingerprint(
            draft: meta.draft, fallback: meta.autoFingerprint, runContext: meta.runContext
        )
        var metaExtra: [String: String] = [
            "dismiss_trigger": trigger, "capture_mode": meta.mode,
            "dismissed_tier": "\(meta.richness.tier)", "dismissed_items": "\(meta.richness.itemCount)",
        ]
        if let lookupMs = meta.richnessLookupMs, lookupMs.isFinite {
            metaExtra["richness_lookup_ms"] = String(format: "%.2f", max(0, lookupMs))
        }
        recorder.recordCaptureRun(PracticeDraftHelpers.makeCaptureRunDraft(
            draft: meta.draft, fingerprint: resolvedFp, runContext: meta.runContext,
            outcome: .userDismissed, anomaliesJSON: "[]", metaExtra: metaExtra
        ))
    }

    private func baseCaptureUIMeta(draft: CaptureDraft, runContext: CaptureRunContext?, extra: [String: String]) -> [String: String] {
        var meta = extra
        meta["page_kind"] = KoolearnCaptureParser.canonicalPageKind(for: draft, fallback: runContext?.pageKind ?? "unknown")
        meta["queue_depth"] = "\(queue.count)"
        if let runId = runContext?.runId, !runId.isEmpty { meta["run_id"] = runId }
        if let src = runContext?.triggerSource, !src.isEmpty, src != "unknown" { meta["trigger_source"] = src }
        if let tier = runContext?.completenessTier, tier > 0 { meta["completeness_tier"] = "\(tier)" }
        if let groupID = runContext?.attemptGroupID, !groupID.isEmpty { meta["attempt_group_id"] = groupID }
        if let parseSource = runContext?.parseSource, !parseSource.isEmpty { meta["parse_source"] = parseSource }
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
        _ item: AutoCaptureItem, richnessBefore: Int?, skipReason: String,
        dbLookupError: String? = nil, richnessLookupMs: Double? = nil,
        extraMeta: [String: String] = [:]
    ) {
        guard let recorder = resolvedRecorder else { return }
        let store = databaseManager?.attachmentStore
        let resolvedLookupMs = richnessLookupMs ?? item.lookupMs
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
            var metaExtra = extraMeta
            metaExtra["skip_reason"] = skipReason
            if let resolvedLookupMs, resolvedLookupMs.isFinite {
                metaExtra["richness_lookup_ms"] = String(format: "%.2f", max(0, resolvedLookupMs))
            }
            let mergedAnomaliesJSON = KoolearnCaptureParser.mergeAnomaliesJSON(
                audit: audit, parseDiagnostics: item.runContext?.parseDiagnostics ?? [], extraAnomalies: extra
            )
            let isCleanDuplicate = (mergedAnomaliesJSON == "[]" && dbLookupError == nil && !audit.hasRegression)
            let pageKind = KoolearnCaptureParser.canonicalPageKind(for: item.draft, fallback: item.runContext?.pageKind ?? "unknown")
            let dedupOutcome: ObsDedupOutcome = skipReason.hasPrefix("lower_richness") ? .rejectedLowerQuality : .skippedDuplicate
            recorder.recordCaptureDedup(
                outcome: dedupOutcome, pageKind: pageKind, fingerprint: item.fingerprint,
                checkMs: resolvedLookupMs, extra: ["skip_reason": skipReason]
            )
            recorder.recordCaptureRun(PracticeDraftHelpers.makeCaptureRunDraft(
                draft: item.draft, fingerprint: item.fingerprint, runContext: item.runContext,
                outcome: .skippedDuplicate,
                sourceUrlOverride: item.runContext?.sourceUrl.dsNonEmpty ?? PracticeDraftHelpers.draftMetadata(of: item.draft).url,
                qualityJSON: isCleanDuplicate ? nil : audit.qualityJSON,
                anomaliesJSON: mergedAnomaliesJSON,
                richnessBefore: richnessBefore,
                richnessAfter: (skipReason == "session_dismissed" && richnessBefore == nil) ? nil : audit.richnessScore,
                metaExtra: metaExtra
            ))
        }
    }

    private func isDuplicateOfActiveSheet(_ item: AutoCaptureItem) -> Bool {
        guard isPresentingSheet, let sheet = activeSheet else { return false }
        let sameIdentity = (!sheet.canonicalKey.isEmpty && sheet.canonicalKey == item.canonicalKey)
            || (!sheet.resolvedFingerprint.isEmpty && sheet.resolvedFingerprint == item.fingerprint)
            || (sheet.autoFingerprint == item.fingerprint)
        guard sameIdentity else { return false }
        let differentEssay = sheet.essayText.map { PracticeDraftHelpers.hasDifferentWritingEssay(item.draft, than: $0) } ?? false
        return !differentEssay && !PracticeStudioView.isRichnessStrictlyRicher(item.richness, than: sheet.richness)
    }

    private static func isDifferentWritingEssay(incoming: CaptureDraft, existing: CaptureDraft) -> Bool {
        if case .writing(let rhs) = existing { return PracticeDraftHelpers.hasDifferentWritingEssay(incoming, than: rhs.essayText) }
        return false
    }

    private func isStrictlyRicherThanSessionSave(_ item: AutoCaptureItem) -> Bool {
        lastSavedRichnessByKey[item.canonicalKey].map {
            PracticeStudioView.isRichnessStrictlyRicher(item.richness, than: $0)
        } ?? false
    }

    private static func isEquivalentSpeakingDraft(_ lhs: CaptureDraft, _ rhs: CaptureDraft) -> Bool {
        if lhs == rhs { return true }
        guard case .speaking(let a) = lhs, case .speaking(let b) = rhs else { return false }
        return a.questions.count == b.questions.count
            && CaptureCanonicalIdentity.speakingContentDigest(questions: a.questions)
                == CaptureCanonicalIdentity.speakingContentDigest(questions: b.questions)
    }

    private func enqueueOrStartSilentSpeakingSave(_ item: AutoCaptureItem) {
        guard databaseManager != nil else {
            return reportUnconfigured(item, detail: "DatabaseManager was nil when speaking auto-capture arrived.")
        }
        let key = item.canonicalKey
        var fifo = speakingQueueByKey[key] ?? []
        if !fifo.isEmpty {
            if let last = fifo.last {
                if Self.isEquivalentSpeakingDraft(last.draft, item.draft)
                    && !PracticeStudioView.isRichnessStrictlyRicher(item.richness, than: last.richness)
                {
                    return skipAndAck(item, richnessBefore: last.richness.detailScore, skipReason: "duplicate_in_speaking_queue")
                }
                if fifo.count > 1 {
                    if PracticeStudioView.isRichnessStrictlyRicher(item.richness, than: last.richness) || item.richness == last.richness {
                        recordCancelledRun(fingerprint: last.fingerprint, runContext: last.runContext, reason: "superseded_in_speaking_queue")
                        fifo[fifo.count - 1] = item
                        speakingQueueByKey[key] = fifo
                        return
                    }
                    return skipAndAck(item, richnessBefore: last.richness.detailScore, skipReason: "lower_richness_in_speaking_queue")
                }
            }
            speakingQueueByKey[key] = fifo + [item]
            return
        }
        speakingQueueByKey[key] = [item]
        startSilentSpeakingSave(item)
    }

    private func advanceSpeakingSaveQueue(forKey key: String) {
        speakingTasksByKey.removeValue(forKey: key)
        var fifo = speakingQueueByKey[key] ?? []
        if !fifo.isEmpty { fifo.removeFirst() }
        guard let next = fifo.first else {
            speakingQueueByKey.removeValue(forKey: key)
            return
        }
        speakingQueueByKey[key] = fifo
        startSilentSpeakingSave(next)
    }

    private func startSilentSpeakingSave(_ item: AutoCaptureItem) {
        let key = item.canonicalKey
        guard case .speaking(let initialSpeaking) = item.draft, let db = databaseManager else {
            if databaseManager == nil { reportUnconfigured(item, detail: "DatabaseManager was nil when speaking auto-capture started.") }
            advanceSpeakingSaveQueue(forKey: key)
            return
        }
        let fp = item.fingerprint
        let webCtrl = webController
        let recorder = resolvedRecorder
        speakingTasksByKey[key] = Task { @MainActor [weak self] in
            let lookup = await Task.detached(priority: .userInitiated) {
                Self.lookupPersistedRichness(db: db, item: item, logPrefix: "Speaking auto-capture")
            }.value
            guard !Task.isCancelled, let self else { return }
            if let persisted = lookup.persisted, persisted.isArchivedMatch || persisted.attemptStatus == .archived {
                self.recordSkippedDuplicateRun(
                    item, richnessBefore: persisted.detailScore,
                    skipReason: "already_persisted_archived",
                    dbLookupError: lookup.error, richnessLookupMs: lookup.lookupMs
                )
                self.ackItem(item, status: "accepted")
                self.advanceSpeakingSaveQueue(forKey: key)
                return
            }
            if !lookup.shouldPresent {
                let isAudioMatch = lookup.persisted?.dedupMatchKind == .speakingAudioFallback
                var dedupMeta: [String: String] = [:]
                if isAudioMatch, let persisted = lookup.persisted {
                    dedupMeta["dedup_match_kind"] = persisted.dedupMatchKind.rawValue
                    if let matchedId = persisted.matchedRecordId { dedupMeta["matched_session_id"] = "\(matchedId)" }
                    if let matchedFp = persisted.matchedFingerprint?.dsNonEmpty { dedupMeta["matched_fingerprint"] = matchedFp }
                }
                self.recordSkippedDuplicateRun(
                    item, richnessBefore: lookup.persisted?.detailScore,
                    skipReason: isAudioMatch ? "already_persisted_audio_match" : "already_persisted",
                    dbLookupError: lookup.error, richnessLookupMs: lookup.lookupMs,
                    extraMeta: dedupMeta
                )
                self.ackItem(item, status: "accepted")
                self.advanceSpeakingSaveQueue(forKey: key)
                return
            }
            if let recorder { KoolearnMediaDownloader.configureObservabilityRecorder(recorder) }
            let media = await webCtrl?.cacheRemoteMediaWithDiagnostics(item.draft, attachmentStore: db.attachmentStore)
            let prepared = media?.draft ?? item.draft
            guard !Task.isCancelled else { return }

            let saveResult = await CaptureSheetView.persistAndAuditDraft(
                prepared, databaseManager: db, allowClearGuessed: false, manualErrorOverrides: [:],
                wasUpdatingExisting: lookup.persisted != nil && lookup.persisted?.isArchivedMatch != true,
                mediaMs: media?.durationMs ?? 0, mediaCachedCount: media?.cachedCount ?? 0,
                mediaFailedCount: media?.failedCount ?? 0, mediaRejectedHostCount: media?.rejectedHostCount ?? 0,
                mediaWarningMessage: media?.diagnosticMessage, mediaOutcome: media,
                richnessLookupMs: lookup.lookupMs,
                runContext: item.runContext, observabilityRecorder: recorder
            )
            guard !Task.isCancelled else { return }
            switch saveResult {
            case .success(let sessionId):
                let fallback: CapturedSpeakingDraft
                if case .speaking(let s) = prepared { fallback = s } else { fallback = initialSpeaking }
                let evalHook = self.onRichnessEvaluatedForTesting
                let postSave: (title: String, recorded: Int, total: Int, richness: CaptureRichnessScore) = await Task.detached(priority: .userInitiated) {
                    let richness = Self.evaluateRichness(
                        prepared, attachmentStore: db.attachmentStore,
                        source: .silentSpeakingSave, hook: evalHook
                    )
                    let title = (try? db.fetchSpeakingSession(id: sessionId))?.topicTitle ?? fallback.topicTitle
                    if let turns = try? db.fetchSpeakingTurns(sessionId: sessionId), !turns.isEmpty {
                        return (title, turns.filter(\.hasUserAudio).count, turns.count, richness)
                    }
                    return (title, fallback.recordedQuestionCount, fallback.questions.count, richness)
                }.value
                guard !Task.isCancelled else { return }
                self.recordSavedDraft(prepared, fingerprint: fp, richness: postSave.richness)
                self.ackItem(item, status: "accepted")
                self.onSpeakingAutoSaved?(postSave.title, postSave.recorded, postSave.total, fp, media?.diagnosticMessage)
            case .failure(let error):
                Self.logger.error("Silent speaking auto-save failed: \(error.localizedDescription, privacy: .public)")
                self.ackItem(item, status: "incomplete")
                self.onSpeakingAutoSaveFailed?("自动保存口语录音失败：\(error.localizedDescription)")
            }
            self.advanceSpeakingSaveQueue(forKey: key)
        }
    }
}

private struct PracticeLoadingProgressBar: View {
    @ObservedObject var loadProgress: KoolearnLoadProgressState
    let isCapturing: Bool
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        let clamped = loadProgress.estimatedProgress.isFinite ? min(max(loadProgress.estimatedProgress, 0), 1) : 0
        let isLoadingVisible = loadProgress.isLoading || (clamped > 0.001 && clamped < 0.999)
        ZStack(alignment: .top) {
            DSProgressHairline(progress: isLoadingVisible ? max(0.06, clamped) : 1.0)
                .opacity(isLoadingVisible ? 1 : 0)
                .animation(reduceMotion ? nil : .easeOut(duration: 0.24), value: isLoadingVisible)
            if !isLoadingVisible {
                DSIndeterminateHairline(isActive: isCapturing)
            }
        }
    }
}

private struct PracticeLoginNoticeBar: View {
    let controller: KoolearnWebController
    @Binding var isDismissed: Bool
    @State private var shouldShowLogin: Bool
    @Environment(\.observabilityRecorder) private var observabilityRecorder

    init(controller: KoolearnWebController, isDismissed: Binding<Bool>) {
        self.controller = controller
        self._isDismissed = isDismissed
        self._shouldShowLogin = State(initialValue: controller.shouldShowLoginButton)
    }

    var body: some View {
        Group {
            if shouldShowLogin && !isDismissed {
                DSInlineBanner("未登录新东方账号，登录后即可做题并自动收录练习记录", icon: .infoCircle3) {
                    DSTextButton("去登录", tooltip: "打开新东方登录页") {
                        observabilityRecorder?.recordErrorAndRecovery(
                            category: .auth, source: "practice_auth", code: "auth_required",
                            message: "Koolearn login required", recovery: .reauth
                        )
                        controller.triggerLogin()
                    }
                    .obsControlId("practice_login_notice_cta")
                    DSIconButton(.xmark, label: "暂时隐藏登录提示", tooltip: "隐藏", layout: .flushSlot) {
                        observabilityRecorder?.recordErrorAndRecovery(
                            category: .auth, source: "practice_auth", code: "auth_required",
                            message: "Koolearn login notice dismissed", recovery: .dismiss
                        )
                        isDismissed = true
                    }
                    .obsControlId("practice_login_notice_dismiss")
                }
            }
        }
        .onAppear {
            let next = controller.hasResolvedLoginState && !controller.isLoggedIn
            if shouldShowLogin != next { shouldShowLogin = next }
            if controller.isLoggedIn && isDismissed { isDismissed = false }
        }
        .onReceive(controller.$isLoggedIn.combineLatest(controller.$hasResolvedLoginState).dropFirst().removeDuplicates(by: ==)) { loggedIn, resolved in
            let next = resolved && !loggedIn
            if shouldShowLogin != next {
                shouldShowLogin = next
                if next {
                    observabilityRecorder?.recordEdgeState(
                        kind: .authRequired, screen: "practice", detail: "koolearn_logged_out"
                    )
                }
            }
            if loggedIn && isDismissed { isDismissed = false }
        }
    }
}

private struct PracticeOfflineFallbackHost: View {
    let controller: KoolearnWebController
    let loadProgress: KoolearnLoadProgressState
    let isActive: Bool
    @State private var hasObservedLoadStart: Bool
    @State private var isLoading: Bool
    @State private var hasURL: Bool
    @State private var needsManualReload: Bool
    @Environment(\.observabilityRecorder) private var observabilityRecorder

    init(controller: KoolearnWebController, loadProgress: KoolearnLoadProgressState, isActive: Bool) {
        self.controller = controller
        self.loadProgress = loadProgress
        self.isActive = isActive
        let initialLoading = loadProgress.isLoading
        let initialHasURL = controller.currentURL != nil
        self._hasObservedLoadStart = State(initialValue: initialLoading && !initialHasURL)
        self._isLoading = State(initialValue: initialLoading)
        self._hasURL = State(initialValue: initialHasURL)
        self._needsManualReload = State(initialValue: controller.webProcessTerminatedNeedsManualReload)
    }

    private var showsOfflineFallback: Bool {
        isActive && hasObservedLoadStart && !isLoading && !hasURL && !needsManualReload
    }

    var body: some View {
        Group {
            if showsOfflineFallback {
                DSEmptyState(
                    "无法连接新东方雅思题库",
                    detail: "请检查网络连接或系统代理设置，恢复后点击重新加载即可继续刷题。",
                    icon: .warning,
                    actionTitle: "重新加载"
                ) {
                    observabilityRecorder?.recordErrorAndRecovery(
                        category: .network, source: "practice_web", code: "koolearn_unreachable",
                        message: "Koolearn unreachable", recovery: .reloadWeb
                    )
                    controller.reload()
                }
                .background(DS.Color.canvas)
            }
        }
        .onAppear {
            let loading = loadProgress.isLoading
            let present = controller.currentURL != nil
            let reloadNeeded = controller.webProcessTerminatedNeedsManualReload
            if isLoading != loading { isLoading = loading }
            if hasURL != present { hasURL = present }
            if needsManualReload != reloadNeeded { needsManualReload = reloadNeeded }
            if loading && !present && !hasObservedLoadStart {
                hasObservedLoadStart = true
            } else if present && hasObservedLoadStart {
                hasObservedLoadStart = false
            }
        }
        .onChange(of: showsOfflineFallback) { _, shown in
            if shown {
                observabilityRecorder?.recordEdgeState(
                    kind: .offlineOrNetwork, screen: "practice", detail: "koolearn_unreachable"
                )
            }
        }
        .onReceive(loadProgress.$isLoading.dropFirst().removeDuplicates()) { loading in
            if isLoading != loading {
                isLoading = loading
                if loading && !hasURL && !hasObservedLoadStart { hasObservedLoadStart = true }
            }
        }
        .onReceive(controller.$currentURL.map { $0 != nil }.dropFirst().removeDuplicates()) { present in
            if hasURL != present {
                hasURL = present
                if present && hasObservedLoadStart { hasObservedLoadStart = false }
            }
        }
        .onReceive(controller.$webProcessTerminatedNeedsManualReload.dropFirst().removeDuplicates()) { needed in
            if needsManualReload != needed { needsManualReload = needed }
        }
    }
}

private struct PracticeCaptureRecoveryBar: View {
    let event: AutoCaptureFailureEvent
    let isSavingSnapshot: Bool
    let onRetry: () -> Void
    let onSaveDiagnosticSnapshot: () -> Void
    let onDismiss: () -> Void

    private var message: String {
        switch event.reason {
        case "dom_observer_timeout", "readiness_timeout":
            return "自动收录超时：页面结果加载较慢，可重试识别或保存诊断快照"
        case "bridge_not_loaded", "bridge_unavailable":
            return "自动收录未就绪：页面脚本尚未连接，可重试或保存诊断快照"
        default:
            return "自动收录未完成：未能自动识别本页结果，可重试或保存诊断快照"
        }
    }

    var body: some View {
        DSInlineBanner(message, icon: .warning) {
            DSTextButton("重试", isDisabled: isSavingSnapshot, tooltip: "重新识别当前页面的作答结果", action: onRetry)
                .obsControlId("capture_recovery_retry")
            DSTextButton(
                isSavingSnapshot ? "保存中" : "保存诊断快照",
                muted: true,
                isDisabled: isSavingSnapshot,
                tooltip: "将本页结构保存至本地以便排查，不会上传云端",
                action: onSaveDiagnosticSnapshot
            )
            .obsControlId("capture_recovery_snapshot")
            DSIconButton(.xmark, label: "关闭提示", tooltip: "关闭", layout: .flushSlot, action: onDismiss)
                .obsSkipAutoClick(true)
        }
    }
}

private struct PracticeWebProcessRecoveryBar: View {
    let controller: KoolearnWebController
    @State private var needsManualReload: Bool
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.observabilityRecorder) private var observabilityRecorder

    init(controller: KoolearnWebController) {
        self.controller = controller
        self._needsManualReload = State(initialValue: controller.webProcessTerminatedNeedsManualReload)
    }

    var body: some View {
        Group {
            if needsManualReload {
                DSInlineBanner("页面进程已重置：网页渲染进程多次中断，点击重新加载即可恢复当前练习页", icon: .warning) {
                    DSTextButton("重新加载", flushRail: .trailing) {
                        observabilityRecorder?.recordErrorAndRecovery(
                            category: .network, source: "practice_web", code: "web_process_terminated",
                            message: "Web process terminated", recovery: .reloadWeb
                        )
                        controller.recoverFromWebProcessTermination()
                    }
                }
                .transition(.move(edge: .top).combined(with: .opacity))
            }
        }
        .animation(reduceMotion ? nil : .snappy(duration: 0.20), value: needsManualReload)
        .onAppear {
            let needed = controller.webProcessTerminatedNeedsManualReload
            if needsManualReload != needed { needsManualReload = needed }
        }
        .onReceive(controller.$webProcessTerminatedNeedsManualReload.dropFirst().removeDuplicates()) {
            if needsManualReload != $0 {
                needsManualReload = $0
                if $0 {
                    observabilityRecorder?.recordEdgeState(
                        kind: .offlineOrNetwork, screen: "practice", detail: "web_process_terminated"
                    )
                }
            }
        }
    }
}

private struct PracticeToolbarView: View {
    @ObservedObject var controller: KoolearnWebController
    let observabilityRecorder: ObservabilityRecorder?
    let isActive: Bool
    let isCapturing: Bool
    let onTabSelected: () -> Void
    let onTogglePureMode: (Bool) -> Void
    let onTriggerCapture: () -> Void

    private var safeZoom: Double { controller.pageZoom.isFinite ? controller.pageZoom : 1.0 }
    private var canZoomOut: Bool { safeZoom > KoolearnWebController.minZoom + 0.001 }
    private var canZoomIn: Bool { safeZoom < KoolearnWebController.maxZoom - 0.001 }
    private var zoomPercentValue: Int { Int(min(max(safeZoom * 100.0, 50.0), 300.0).rounded()) }

    private static func tabTooltip(for tab: KoolearnPracticeTab) -> String {
        switch tab {
        case .cambridge: "剑桥雅思官方真题库（听 / 读 / 写 / 说）"
        case .mock: "新东方全真机考模拟套题"
        case .zhenjing: "雅思真经专项与写作题库"
        }
    }

    var body: some View {
        DSPageToolbar {
            HStack(spacing: DS.Space.s4) {
                DSIconButton(.arrowLeft5, label: "后退", tooltip: "后退", layout: .flushSlot, isDisabled: !controller.canGoBack) {
                    controller.goBack()
                }
                .obsControlId("practice_back")
                DSIconButton(.arrowRight5, label: "前进", tooltip: "前进", layout: .flushSlot, isDisabled: !controller.canGoForward) {
                    controller.goForward()
                }
                .obsControlId("practice_forward")
                DSIconButton(.rotateRight, label: "刷新", tooltip: "刷新 ⌘R", layout: .flushSlot) { controller.reload() }
                    .obsControlId("practice_reload")
            }
            .fixedSize()
        } center: {
            FlatTabs(
                items: KoolearnPracticeTab.allCases,
                selection: Binding(
                    get: { controller.activeTab },
                    set: {
                        onTabSelected()
                        controller.selectTab($0)
                    }
                ),
                tooltip: Self.tabTooltip,
                title: \.title
            )
            .fixedSize()
        } trailing: {
            HStack(spacing: DS.Space.s3) {
                DesktopMenuIconButton(
                    .more, label: "更多选项", layout: .flushSlot, debugId: "practice.more",
                    alignment: .trailing, tooltip: "缩放、纯净模式与手动抓取", nodes: buildMoreMenuNodes
                )
                if controller.shouldShowLoginButton {
                    DSTextButton("登录", flushRail: .trailing, tooltip: "登录新东方") {
                        (observabilityRecorder ?? controller.observabilityRecorder)?.recordClick(
                            controlId: "practice_login",
                            surface: "practice",
                            entityType: "practice_toolbar",
                            entityId: "login"
                        )
                        controller.triggerLogin()
                    }
                    .obsSkipAutoClick(true)
                    .transition(.opacity)
                }
            }
            .fixedSize()
        }
        .background {
            if isActive {
                ZStack {
                    Button("") { if canZoomOut { controller.performZoomOut(trigger: "shortcut", keyCombo: "cmd+-") } }
                        .keyboardShortcut("-", modifiers: .command)
                    Button("") { if canZoomIn { controller.performZoomIn(trigger: "shortcut", keyCombo: "cmd++") } }
                        .keyboardShortcut("+", modifiers: .command)
                    Button("") { if canZoomIn { controller.performZoomIn(trigger: "shortcut", keyCombo: "cmd+=") } }
                        .keyboardShortcut("=", modifiers: .command)
                    Button("") { controller.performResetZoom(trigger: "shortcut", keyCombo: "cmd+0") }
                        .keyboardShortcut("0", modifiers: .command)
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
                        isSelected: safeZoom < 0.99, isDisabled: !canZoomOut,
                        action: { controller.performZoomOut(trigger: "more_menu") }
                    ),
                    .item(
                        id: "practice.zoom.in", title: "放大", trailingText: "⌘+",
                        isSelected: safeZoom > 1.01, isDisabled: !canZoomIn,
                        action: { controller.performZoomIn(trigger: "more_menu") }
                    ),
                    .toggle(
                        id: "practice.zoom.reset", title: "实际大小",
                        isOn: abs(safeZoom - 1.0) <= 0.01, trailingText: "⌘0",
                        action: { controller.performResetZoom(trigger: "more_menu") }
                    ),
                ]),
            ]),
            .group(id: "practice.pureGroup", items: [
                .toggle(
                    id: "practice.pureMode",
                    title: "纯净模式",
                    isOn: controller.isPureModeEnabled,
                    trailingText: controller.isPureModeEnabled ? "划词可用" : nil
                ) {
                    onTogglePureMode(!controller.isPureModeEnabled)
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
    let observabilityRecorder: ObservabilityRecorder?
    let isCaptureSheetPresented: Bool
    let onClipSaved: () -> Void
    let onClipRemoved: () -> Void
    let onError: (String) -> Void

    @StateObject private var clipHostController = SelectionClipHostController()
    @State private var previewSelectionClip: SelectionClipDraft? = Self.makePreviewSelectionClip()

    private static func makePreviewSelectionClip() -> SelectionClipDraft? {
        let raw = (ProcessInfo.processInfo.environment["IELTS_PREVIEW_CLIP_POPOVER"] ?? "").dsTrimmed.lowercased()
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
        let reportRemoveError: (String) -> Void = { onError("取消收录失败：\($0)") }
        SelectionClipHostOverlay(
            controller: clipHostController, databaseManager: databaseManager,
            observabilityRecorder: observabilityRecorder,
            isSuppressed: !selectionState.isPureModeEnabled || isCaptureSheetPresented,
            deleteScope: .exactContext,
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
            onClipSaved: onClipSaved, onClipRemoved: onClipRemoved, onError: reportClipError, onRemoveError: reportRemoveError
        )
        .onAppear {
            clipHostController.observabilityRecorder = observabilityRecorder
            clipHostController.present(displayedSelectionClip)
            controller.onQuickSaveSelection = { draft in
                previewSelectionClip = nil
                clipHostController.observabilityRecorder = observabilityRecorder
                if clipHostController.save(
                    draft, databaseManager: databaseManager, trigger: "quick", onSaved: onClipSaved, onError: reportClipError
                ) {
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

@MainActor
public final class PracticeAutoCaptureSession {
    public static let shared = PracticeAutoCaptureSession()

    private struct DismissedEntry {
        var richness: CaptureRichnessScore
        var essayText: String?
        var routeKey: String
        var rawFingerprints: Set<String>
    }

    public var dismissedRichnessByFingerprint: [String: CaptureRichnessScore] = [:]
    private var dismissedByKey: [String: DismissedEntry] = [:]
    private var keyByFingerprint: [String: String] = [:]

    nonisolated public static func normalizedRouteKey(from rawURL: String) -> String {
        CaptureCanonicalIdentity.canonicalSourceURL(rawURL)
    }

    nonisolated public static func routeKeysMatch(_ lhs: String, _ rhs: String) -> Bool {
        let a = lhs.dsTrimmed
        let b = rhs.dsTrimmed
        guard !a.isEmpty, !b.isEmpty else { return false }
        if a == b { return true }
        guard let ca = URLComponents(string: a), let cb = URLComponents(string: b) else { return false }
        let pathA = ca.path.lowercased()
        let pathB = cb.path.lowercased()
        guard pathA == pathB, !pathA.isEmpty else { return false }
        let qa = Dictionary((ca.queryItems ?? []).map { ($0.name.lowercased(), $0.value ?? "") }, uniquingKeysWith: { f, _ in f })
        let qb = Dictionary((cb.queryItems ?? []).map { ($0.name.lowercased(), $0.value ?? "") }, uniquingKeysWith: { f, _ in f })
        let idKeys = ["id", "questionid", "paperid", "testresultid", "resultid", "reportid"]
        for k in idKeys {
            if let va = qa[k], !va.isEmpty, let vb = qb[k], !vb.isEmpty {
                return va.lowercased() == vb.lowercased()
            }
        }
        return qa.isEmpty || qb.isEmpty
    }

    private func resolvedKey(fingerprint: String, draft: CaptureDraft?) -> String {
        if let draft {
            let k = PracticeDraftHelpers.canonicalTrackingKey(for: draft, fingerprint: fingerprint)
            if !k.isEmpty { return k }
        }
        let fp = fingerprint.dsTrimmed
        guard !fp.isEmpty else { return "" }
        if let mapped = keyByFingerprint[fp] { return mapped }
        return CaptureCanonicalIdentity.canonicalRecordAliasKey(fromFingerprint: fp)
            ?? CaptureCanonicalIdentity.normalizeFingerprint(fp)
    }

    public func recordDismissed(
        fingerprint: String, richness: CaptureRichnessScore, essayText: String? = nil,
        draft: CaptureDraft? = nil, routeURL: String? = nil
    ) {
        let fp = fingerprint.dsTrimmed
        let key = resolvedKey(fingerprint: fp, draft: draft)
        guard !key.isEmpty || !fp.isEmpty else { return }
        let effectiveKey = key.isEmpty ? fp : key
        let resolvedRoute = Self.normalizedRouteKey(
            from: routeURL?.dsNonEmpty ?? draft.map { PracticeDraftHelpers.draftMetadata(of: $0).url } ?? ""
        )
        var entry = dismissedByKey[effectiveKey] ?? DismissedEntry(
            richness: richness, essayText: nil, routeKey: resolvedRoute, rawFingerprints: []
        )
        if PracticeStudioView.isRichnessStrictlyRicher(richness, than: entry.richness) {
            entry.richness = richness
        }
        if let text = essayText?.dsNonEmpty { entry.essayText = text }
        if !resolvedRoute.isEmpty { entry.routeKey = resolvedRoute }
        if !fp.isEmpty {
            entry.rawFingerprints.insert(fp)
            keyByFingerprint[fp] = effectiveKey
            if dismissedRichnessByFingerprint[fp].map({ PracticeStudioView.isRichnessStrictlyRicher(richness, than: $0) }) ?? true {
                dismissedRichnessByFingerprint[fp] = richness
            }
        }
        dismissedByKey[effectiveKey] = entry
    }

    public func shouldSuppress(fingerprint: String, incomingRichness: CaptureRichnessScore, draft: CaptureDraft? = nil) -> Bool {
        if case .speaking = draft { return false }
        let fp = fingerprint.dsTrimmed
        let primaryKey = resolvedKey(fingerprint: fp, draft: draft)
        let entry: DismissedEntry? = (!primaryKey.isEmpty ? dismissedByKey[primaryKey] : nil)
            ?? (!fp.isEmpty ? keyByFingerprint[fp].flatMap { dismissedByKey[$0] } : nil)
            ?? (!fp.isEmpty ? dismissedByKey[fp] : nil)
        if let entry {
            let diffEssay = entry.essayText.flatMap { essay in
                draft.map { PracticeDraftHelpers.hasDifferentWritingEssay($0, than: essay) }
            } ?? false
            return !diffEssay && !PracticeStudioView.isRichnessStrictlyRicher(incomingRichness, than: entry.richness)
        }
        guard !fp.isEmpty, let legacyDismissed = dismissedRichnessByFingerprint[fp] else { return false }
        return !PracticeStudioView.isRichnessStrictlyRicher(incomingRichness, than: legacyDismissed)
    }

    public func clearDismissed(fingerprint: String, draft: CaptureDraft? = nil) {
        let fp = fingerprint.dsTrimmed
        let key = resolvedKey(fingerprint: fp, draft: draft)
        if !key.isEmpty { clearDismissed(canonicalKey: key) }
        if !fp.isEmpty {
            if let mapped = keyByFingerprint.removeValue(forKey: fp) { clearDismissed(canonicalKey: mapped) }
            dismissedRichnessByFingerprint.removeValue(forKey: fp)
            dismissedByKey.removeValue(forKey: fp)
        }
    }

    public func clearDismissed(canonicalKey: String) {
        let key = canonicalKey.dsTrimmed
        guard !key.isEmpty else { return }
        if let removed = dismissedByKey.removeValue(forKey: key) {
            for rawFp in removed.rawFingerprints {
                dismissedRichnessByFingerprint.removeValue(forKey: rawFp)
                if keyByFingerprint[rawFp] == key { keyByFingerprint.removeValue(forKey: rawFp) }
            }
        }
    }

    public func clearDismissed(forRouteKey routeKey: String) {
        let target = Self.normalizedRouteKey(from: routeKey)
        guard !target.isEmpty else { return }
        clearDismissed { _, entryRoute in
            !entryRoute.isEmpty && Self.routeKeysMatch(entryRoute, target)
        }
    }

    public func clearDismissed(matching predicate: (_ key: String, _ routeKey: String) -> Bool) {
        let keysToRemove = dismissedByKey.compactMap { key, entry in
            predicate(key, entry.routeKey) ? key : nil
        }
        for key in keysToRemove {
            clearDismissed(canonicalKey: key)
        }
    }

    public func clearAllDismissed() {
        dismissedRichnessByFingerprint.removeAll()
        dismissedByKey.removeAll()
        keyByFingerprint.removeAll()
    }
}

private struct PresentedCaptureDraft: Identifiable {
    var id = UUID()
    let draft: CaptureDraft
    var runContext: CaptureRunContext? = nil
}
