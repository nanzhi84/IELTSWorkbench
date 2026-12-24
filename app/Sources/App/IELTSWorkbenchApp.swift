import AppKit
import IELTSData
import IELTSViews
import MetricKit
import SwiftUI

final class WorkbenchMetricKitSubscriber: NSObject, MXMetricManagerSubscriber, @unchecked Sendable {
    private static let maxPendingDrafts = 64
    private static let maxCallStackBytes = 8192
    private let lock = NSLock()
    private weak var recorder: ObservabilityRecorder?
    private var pendingDrafts: [ObsPerfSampleDraft] = []

    func attachRecorder(_ recorder: ObservabilityRecorder?) {
        let flushed: [ObsPerfSampleDraft] = lock.withLock {
            self.recorder = recorder
            guard recorder != nil, !pendingDrafts.isEmpty else { return [] }
            defer { pendingDrafts.removeAll(keepingCapacity: false) }
            return pendingDrafts
        }
        if let recorder, !flushed.isEmpty { recorder.recordPerfSamples(flushed) }
    }

    private func makeSample(
        _ ts: String, _ kind: ObsPerfSampleKind, _ name: String, _ value: Double, _ unit: String, _ meta: String?
    ) -> ObsPerfSampleDraft {
        ObsPerfSampleDraft(ts: ts, sampleKind: kind, metricName: name, value: value, unit: unit, metaJSON: meta)
    }

    private func truncatedCallStack(_ tree: MXCallStackTree) -> String? {
        let data = tree.jsonRepresentation()
        guard !data.isEmpty else { return nil }
        let slice = data.count > Self.maxCallStackBytes ? data.prefix(Self.maxCallStackBytes) : data[...]
        let raw = String(decoding: slice, as: UTF8.self)
        let suffix = data.count > Self.maxCallStackBytes ? "…[truncated:\(data.count)B]" : ""
        return ObsSanitizer.sanitizeText(raw + suffix, maxLength: Self.maxCallStackBytes + 64)
    }

    func didReceive(_ payloads: [MXMetricPayload]) {
        guard !payloads.isEmpty else { return }
        var drafts: [ObsPerfSampleDraft] = []
        for payload in payloads {
            let end = ObsTimestamp.formatISO8601(payload.timeStampEnd)
            let before = drafts.count
            let meta = makeMeta("metric", payload.timeStampBegin, end)
            let samples: [(ObsPerfSampleKind, String, Double?, String)] = [
                (.memory, ObsPerfMetricName.metrickitPeakFootprintBytes,
                 payload.memoryMetrics?.peakMemoryUsage.converted(to: .bytes).value, "bytes"),
                (.cpu, "metrickit_cumulative_cpu_s", payload.cpuMetrics?.cumulativeCPUTime.converted(to: .seconds).value, "s"),
                (.disk, ObsPerfMetricName.metrickitDiskWritesBytes,
                 payload.diskIOMetrics?.cumulativeLogicalWrites.converted(to: .bytes).value, "bytes"),
            ]
            for (k, n, v, u) in samples { if let v { drafts.append(makeSample(end, k, n, v, u, meta)) } }
            if let fg = payload.applicationExitMetrics?.foregroundExitData {
                let abnormal = fg.cumulativeAbnormalExitCount + fg.cumulativeBadAccessExitCount + fg.cumulativeAppWatchdogExitCount
                let exitMeta = makeMeta("metric", payload.timeStampBegin, end, [
                    "normal_exits": "\(fg.cumulativeNormalAppExitCount)", "abnormal_exits": "\(fg.cumulativeAbnormalExitCount)",
                    "bad_access_exits": "\(fg.cumulativeBadAccessExitCount)", "watchdog_exits": "\(fg.cumulativeAppWatchdogExitCount)",
                ])
                drafts.append(makeSample(end, .stability, ObsPerfMetricName.abnormalExitCount, Double(abnormal), "count", exitMeta))
            }
            if drafts.count == before {
                drafts.append(makeSample(end, .stability, "metrickit_metric_payload_count", 1, "count", meta))
            }
        }
        enqueueOrDeliver(drafts)
    }

    func didReceive(_ payloads: [MXDiagnosticPayload]) {
        guard !payloads.isEmpty else { return }
        var drafts: [ObsPerfSampleDraft] = []
        let activeRecorder = lock.withLock { recorder }
        for payload in payloads {
            let end = ObsTimestamp.formatISO8601(payload.timeStampEnd)
            let crashes = payload.crashDiagnostics ?? []
            let hangs = payload.hangDiagnostics ?? []
            let cpuExcs = payload.cpuExceptionDiagnostics ?? []
            let diskExcs = payload.diskWriteExceptionDiagnostics ?? []
            let summaryMeta = makeMeta("diagnostic", payload.timeStampBegin, end, [
                "crashes": "\(crashes.count)", "hangs": "\(hangs.count)",
                "cpu_exceptions": "\(cpuExcs.count)", "disk_exceptions": "\(diskExcs.count)",
            ])
            for (name, count) in [
                (ObsPerfMetricName.crashCount, crashes.count), (ObsPerfMetricName.hangCount, hangs.count),
                ("metrickit_cpu_exception_count", cpuExcs.count), ("metrickit_disk_exception_count", diskExcs.count),
            ] where count > 0 {
                drafts.append(makeSample(end, .stability, name, Double(count), "count", summaryMeta))
            }

            func appendDiagnostic(
                _ kind: String, _ name: String, _ sampleKind: ObsPerfSampleKind, _ value: Double, _ unit: String,
                _ stackTree: MXCallStackTree, _ extraFields: [String: String] = [:]
            ) -> [String: String] {
                var extra = extraFields
                extra["diagnostic_kind"] = kind
                if let stack = truncatedCallStack(stackTree) { extra["call_stack_tree"] = stack }
                drafts.append(makeSample(end, sampleKind, name, value, unit, makeMeta("diagnostic", payload.timeStampBegin, end, extra)))
                return extra
            }

            for crash in crashes {
                var extra: [String: String] = [:]
                if let excType = crash.exceptionType { extra["exception_type"] = excType.stringValue }
                if let excCode = crash.exceptionCode { extra["exception_code"] = excCode.stringValue }
                if let sig = crash.signal { extra["signal"] = sig.stringValue }
                if let reason = crash.terminationReason, !reason.isEmpty {
                    extra["termination_reason"] = ObsSanitizer.sanitizeText(reason, maxLength: 512)
                }
                let recorded = appendDiagnostic("crash", "metrickit_crash_diagnostic", .stability, 1, "count", crash.callStackTree, extra)
                let msg = recorded["termination_reason"] ?? "MetricKit crash (signal=\(recorded["signal"] ?? "?"), exc=\(recorded["exception_type"] ?? "?"))"
                ObsLog.performance.error("MetricKit crash diagnostic received: \(msg, privacy: .public)")
                activeRecorder?.recordRecentError(source: "metrickit_crash", code: recorded["signal"] ?? recorded["exception_type"], message: msg, ts: end)
            }
            for hang in hangs {
                let ms = hang.hangDuration.converted(to: .milliseconds).value
                _ = appendDiagnostic("hang", ObsPerfMetricName.hangMs, .fluidity, ms, "ms", hang.callStackTree)
                ObsLog.performance.warning("MetricKit hang diagnostic received: \(String(format: "%.1f", ms), privacy: .public)ms")
            }
            for cpuExc in cpuExcs {
                _ = appendDiagnostic("cpu_exception", "metrickit_cpu_exception_s", .stability, cpuExc.totalCPUTime.converted(to: .seconds).value, "s", cpuExc.callStackTree)
            }
            for diskExc in diskExcs {
                _ = appendDiagnostic("disk_write_exception", "metrickit_disk_exception_bytes", .stability, diskExc.totalWritesCaused.converted(to: .bytes).value, "bytes", diskExc.callStackTree)
            }
        }
        enqueueOrDeliver(drafts)
    }

    private func makeMeta(_ type: String, _ beginDate: Date, _ end: String, _ extra: [String: String] = [:]) -> String? {
        ObsCompactJSON.encodeDictionary([
            "source": "metrickit", "payload_type": type, "begin_ts": ObsTimestamp.formatISO8601(beginDate), "end_ts": end,
        ].merging(extra) { _, new in new })
    }

    private func enqueueOrDeliver(_ drafts: [ObsPerfSampleDraft]) {
        guard !drafts.isEmpty else { return }
        let active: ObservabilityRecorder? = lock.withLock {
            if let recorder { return recorder }
            pendingDrafts.append(contentsOf: drafts)
            if pendingDrafts.count > Self.maxPendingDrafts { pendingDrafts.removeFirst(pendingDrafts.count - Self.maxPendingDrafts) }
            return nil
        }
        active?.recordPerfSamples(drafts)
    }
}

@MainActor
final class WorkbenchAppDelegate: NSObject, NSApplicationDelegate {
    weak var controller: WorkbenchController?
    private let metricKitSubscriber = WorkbenchMetricKitSubscriber()
    private var hangObserver: MainThreadHangObserver?
    private var isMetricKitRegistered = false
    private var isTerminatingWithReply = false
    private var hasRepliedToTermination = false
    private var terminationTimeoutWorkItem: DispatchWorkItem?

    func attachController(_ controller: WorkbenchController) {
        self.controller = controller
        if let recorder = controller.observabilityRecorder {
            metricKitSubscriber.attachRecorder(recorder)
            startHangObserverIfNeeded(recorder: recorder, controller: controller)
        }
        controller.onObservabilityRecorderReady = { [weak self, weak controller] recorder in
            guard let self else { return }
            self.metricKitSubscriber.attachRecorder(recorder)
            if let controller { self.startHangObserverIfNeeded(recorder: recorder, controller: controller) }
        }
        if WorkbenchLaunchClock.didFinishLaunchingMs != nil { controller.notifyDidFinishLaunching() }
    }

    private func startHangObserverIfNeeded(recorder: ObservabilityRecorder, controller: WorkbenchController) {
        guard !controller.isCaptureBatchMode, hangObserver == nil else { return }
        let observer = MainThreadHangObserver(
            hitchThresholdMs: 32.0, hangThresholdMs: 250.0, hitchCooldownSeconds: 1.0, recorder: recorder
        ) { [weak controller] in
            controller?.currentHangContextMeta() ?? [:]
        }
        observer.start()
        hangObserver = observer
    }

    private func stopHangObserverIfNeeded() {
        hangObserver?.stop()
        hangObserver = nil
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        WorkbenchLaunchClock.markDidFinishLaunchingIfNeeded()
        GeistFontRegistry.registerIfNeeded()
        NSApp.setActivationPolicy(.regular)

        let env = ProcessInfo.processInfo.environment
        if let raw = env["IELTS_APPEARANCE"]?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(),
           let pref = AppAppearancePreference(rawValue: raw)
        {
            NSApp.appearance = NSAppearance(named: pref.nsAppearanceName)
        }
        let captureDir = (env["IELTS_CAPTURE_DIR"] ?? "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let isCaptureBatch = !captureDir.isEmpty
        if !isCaptureBatch && !isMetricKitRegistered {
            DispatchQueue.main.async { [weak self] in
                MainActor.assumeIsolated {
                    guard let self, !self.isMetricKitRegistered, !self.isTerminatingWithReply else { return }
                    MXMetricManager.shared.add(self.metricKitSubscriber)
                    self.isMetricKitRegistered = true
                }
            }
        }
        controller?.notifyDidFinishLaunching()
        NSApp.activate(ignoringOtherApps: true)
    }

    func applicationWillResignActive(_ notification: Notification) { controller?.handleAppWillResignActive() }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        if isTerminatingWithReply { return .terminateLater }
        stopHangObserverIfNeeded()
        unregisterMetricKitIfNeeded()
        guard let controller, !controller.isCaptureBatchMode else { return .terminateNow }
        controller.prepareForTerminationOnMainActor()
        guard controller.observabilityRecorder != nil else { return .terminateNow }

        isTerminatingWithReply = true
        hasRepliedToTermination = false
        let completeTermination: @MainActor () -> Void = { [weak self] in
            guard let self, !self.hasRepliedToTermination else { return }
            self.hasRepliedToTermination = true
            self.terminationTimeoutWorkItem?.cancel()
            self.terminationTimeoutWorkItem = nil
            sender.reply(toApplicationShouldTerminate: true)
        }
        let deliverCompletionOnRunLoop: @Sendable () -> Void = {
            let mainRL = CFRunLoopGetMain()
            CFRunLoopPerformBlock(mainRL, CFRunLoopMode.commonModes.rawValue) {
                MainActor.assumeIsolated { completeTermination() }
            }
            CFRunLoopWakeUp(mainRL)
        }
        Task.detached(priority: .userInitiated) { [weak controller] in
            if let controller { await controller.collectTerminationPerfSamplesAndFlush() }
            deliverCompletionOnRunLoop()
        }
        let timeoutItem = DispatchWorkItem { [weak self] in
            MainActor.assumeIsolated {
                guard let self, !self.hasRepliedToTermination else { return }
                ObsLog.observability.error("Async termination flush exceeded 500ms budget; handing off to synchronous shutdownForTermination().")
                completeTermination()
            }
        }
        terminationTimeoutWorkItem?.cancel()
        terminationTimeoutWorkItem = timeoutItem
        DispatchQueue.main.asyncAfter(deadline: .now() + .milliseconds(500), execute: timeoutItem)
        return .terminateLater
    }

    func applicationWillTerminate(_ notification: Notification) {
        stopHangObserverIfNeeded()
        unregisterMetricKitIfNeeded()
        controller?.shutdownForTermination()
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { true }

    private func unregisterMetricKitIfNeeded() {
        guard isMetricKitRegistered else { return }
        MXMetricManager.shared.remove(metricKitSubscriber)
        isMetricKitRegistered = false
    }
}

public struct IELTSWorkbenchApp: App {
    @NSApplicationDelegateAdaptor(WorkbenchAppDelegate.self) private var appDelegate
    @StateObject private var controller: WorkbenchController

    public init() {
        WorkbenchLaunchClock.markMainEntryIfNeeded()
        GeistFontRegistry.registerIfNeeded()
        self._controller = StateObject(wrappedValue: WorkbenchController())
    }

    public var body: some Scene {
        let initialSize = controller.captureWindowSize ?? CGSize(width: 1280, height: 820)
        Window("IELTS Workbench", id: "main") {
            let main = MainWindowView(controller: controller).onAppear { appDelegate.attachController(controller) }
            if let forced = controller.forcedAppearance { main.preferredColorScheme(forced.colorScheme) } else { main }
        }
        .windowStyle(.hiddenTitleBar)
        .defaultSize(width: initialSize.width, height: initialSize.height)
        .commands {
            CommandGroup(replacing: .appSettings) {
                Button("设置…") { controller.selectTab(.settings, trigger: "menu_shortcut") }
                    .keyboardShortcut(",", modifiers: .command)
            }
            CommandMenu("导航") {
                ForEach(Array(SidebarTab.primaryTabs.enumerated()), id: \.element) { idx, tab in
                    Button(tab.title) { controller.selectTab(tab, trigger: "menu_shortcut") }
                        .keyboardShortcut(KeyEquivalent(Character("\(idx + 1)")), modifiers: .command)
                }
                Divider()
                Button("刷新") { controller.refreshActiveSurface() }.keyboardShortcut("r", modifiers: .command)
            }
            CommandGroup(after: .windowArrangement) {
                Divider()
                Button("诊断信息…") {
                    controller.recordClick(
                        controlId: "diagnostics_open", surface: "app_menu", eventType: .menuAction,
                        entityType: "sheet", entityId: "diagnostics", meta: ["shortcut": "cmd+opt+d"]
                    )
                    controller.diagnosticsSheetStore.set(true)
                }
                    .keyboardShortcut("d", modifiers: [.command, .option])
            }
        }
    }
}

@MainActor
final class WorkbenchCaptureCoordinator {
    static let clipsSprintNotification = Notification.Name("IELTSCaptureSetClipsSprint")
    static let reviewScrollToCardsNotification = Notification.Name("IELTSCaptureReviewScrollToCards")
    static let clipsHoverNotification = Notification.Name("IELTSCaptureClipsHover")

    private var hasStartedBatch = false
    private var hasTriggeredLiveHooks = false
    private var appliedAppearanceWindowNumber: Int?
    private var captureTask: Task<Void, Never>?
    deinit { captureTask?.cancel() }

    func attach(window: NSWindow, controller: WorkbenchController) {
        guard controller.captureWindowSize != nil || controller.forcedAppearance != nil
            || controller.captureOutputDir != nil || controller.initialClipsSprint || controller.initialMenuDebug
        else { return }
        applyExactWindowSize(controller.captureWindowSize, to: window)
        if let forced = controller.forcedAppearance, appliedAppearanceWindowNumber != window.windowNumber {
            appliedAppearanceWindowNumber = window.windowNumber
            window.appearance = NSAppearance(named: forced.nsAppearanceName)
        }
        if let outputDir = controller.captureOutputDir {
            guard !hasStartedBatch else { return }
            hasStartedBatch = true
            captureTask = Task { @MainActor [weak self, weak window] in
                guard let self, let window else { return }
                await self.runBatchCapture(window: window, controller: controller, outputDir: outputDir, scenes: controller.captureScenes)
            }
        } else if !hasTriggeredLiveHooks && (controller.initialClipsSprint || controller.initialMenuDebug) {
            hasTriggeredLiveHooks = true
            captureTask = Task { @MainActor [weak self, weak window] in
                guard let self, let window else { return }
                await self.waitForDatabaseReady(controller: controller)
                await self.sleepMs(500)
                guard !Task.isCancelled else { return }
                if controller.initialClipsSprint { self.post(Self.clipsSprintNotification, true) }
                if controller.initialMenuDebug { await self.openDebugMenu(controller: controller, window: window) }
            }
        }
    }

    private func sleepMs(_ ms: UInt64) async { try? await Task.sleep(nanoseconds: ms * 1_000_000) }
    private func post(_ name: Notification.Name, _ object: Any) { NotificationCenter.default.post(name: name, object: object) }

    private func openMenu(_ debugId: String, depth: Int = 1) -> Bool {
        DesktopMenuDebugBridge.shared.openMenu(debugId: debugId, expandFirstSubmenu: true, expandDepth: depth, showSampleSafeTriangle: true)
    }

    private func applyExactWindowSize(_ size: CGSize?, to window: NSWindow) {
        guard let size else { return }
        let cur = window.contentLayoutRect.size
        if abs(cur.width - size.width) > 0.5 || abs(cur.height - size.height) > 0.5 {
            window.setContentSize(NSSize(width: size.width, height: size.height))
        }
    }

    private func waitForDatabaseReady(controller: WorkbenchController) async {
        let deadline = Date().addingTimeInterval(8.0)
        while Date() < deadline {
            if (controller.databaseManager != nil && !controller.isDatabaseLoading) || controller.dbInitError != nil { break }
            await sleepMs(40)
        }
    }

    private func runBatchCapture(window: NSWindow, controller: WorkbenchController, outputDir: String, scenes: [String]) async {
        let outURL = URL(fileURLWithPath: outputDir, isDirectory: true)
        try? FileManager.default.createDirectory(at: outURL, withIntermediateDirectories: true)
        applyExactWindowSize(controller.captureWindowSize, to: window)
        window.orderFrontRegardless()
        window.makeKeyAndOrderFront(nil)
        await waitForDatabaseReady(controller: controller)
        await sleepMs(350)

        for scene in scenes where !Task.isCancelled {
            DesktopMenuDebugBridge.shared.closeActiveMenu()
            guard await prepareScene(scene, controller: controller, window: window) else { continue }
            applyExactWindowSize(controller.captureWindowSize, to: window)
            window.contentView?.layoutSubtreeIfNeeded()
            window.displayIfNeeded()
            await sleepMs(80)
            captureCompositedWindowPNG(window: window, to: outURL.appendingPathComponent("\(scene).png"))
            if scene.hasPrefix("menu-") { DesktopMenuDebugBridge.shared.closeActiveMenu() }
            if scene == "clips-hover" { post(Self.clipsHoverNotification, false) }
            if scene.hasSuffix("-cards") { post(Self.reviewScrollToCardsNotification, false) }
        }
        DesktopMenuDebugBridge.shared.closeActiveMenu()
        exit(0)
    }

    private func resetClipsTab(_ controller: WorkbenchController) {
        controller.selectedTab = .clips
        post(Self.clipsHoverNotification, false)
        post(Self.clipsSprintNotification, false)
    }

    private func prepareScene(_ scene: String, controller: WorkbenchController, window: NSWindow) async -> Bool {
        switch scene {
        case "dashboard":
            controller.selectedTab = .dashboard
            await sleepMs(400)
        case "settings":
            controller.selectedTab = .settings
            await sleepMs(350)
        case "review-listening", "review-listening-cards", "review-reading", "review-reading-cards":
            controller.selectedReviewSegment = scene.hasPrefix("review-listening") ? .listening : .reading
            controller.selectedTab = .review
            if scene.hasSuffix("-cards") {
                await sleepMs(500)
                post(Self.reviewScrollToCardsNotification, true)
                await sleepMs(400)
            } else {
                post(Self.reviewScrollToCardsNotification, false)
                await sleepMs(500)
            }
        case "review-writing", "review-speaking":
            controller.selectedReviewSegment = (scene == "review-writing") ? .writing : .speaking
            controller.selectedTab = .review
            await sleepMs(500)
        case "clips", "clips-hover":
            resetClipsTab(controller)
            await sleepMs(scene == "clips" ? 500 : 450)
            if scene == "clips-hover" {
                post(Self.clipsHoverNotification, true)
                await sleepMs(300)
            }
        case "clips-sprint", "clips-sprint-revealed":
            let revealed = scene == "clips-sprint-revealed"
            controller.selectedTab = .clips
            post(Self.clipsHoverNotification, false)
            await sleepMs(250)
            post(Self.clipsSprintNotification, revealed ? "revealed" : true)
            await sleepMs(revealed ? 500 : 450)
        case "menu-debug":
            await openDebugMenu(controller: controller, window: window)
        case "menu-clips-scope":
            _ = await openMenuScene("clips-scope-menu", depth: 2, settleMs: 500, window: window) { self.resetClipsTab(controller) }
        case "menu-practice-more":
            _ = await openMenuScene("practice.more", depth: 1, settleMs: 600, window: window) { controller.selectedTab = .practice }
        default:
            return false
        }
        return true
    }

    private func openMenuScene(_ debugId: String, depth: Int = 1, settleMs: UInt64, window: NSWindow, setup: () -> Void) async -> Bool {
        DesktopMenuDebugBridge.shared.debugOverlayOverride = true
        setup()
        await sleepMs(settleMs)
        window.contentView?.layoutSubtreeIfNeeded()
        let opened = openMenu(debugId, depth: depth)
        if opened { await sleepMs(250) }
        return opened
    }

    private func openDebugMenu(controller: WorkbenchController, window: NSWindow) async {
        var opened = await openMenuScene("review-record-menu", settleMs: 500, window: window) {
            controller.selectedReviewSegment = .listening
            controller.selectedTab = .review
        }
        if !opened {
            opened = await openMenuScene("clips-scope-menu", settleMs: 450, window: window) {
                controller.selectedTab = .clips
                self.post(Self.clipsSprintNotification, false)
            }
        }
        if !opened, let firstId = DesktopMenuDebugBridge.shared.registeredDebugIds.first {
            _ = openMenu(firstId)
            await sleepMs(250)
        }
    }

    private func captureBitmap(of view: NSView) -> NSBitmapImageRep? {
        view.layoutSubtreeIfNeeded()
        view.displayIfNeeded()
        guard let rep = view.bitmapImageRepForCachingDisplay(in: view.bounds) else { return nil }
        view.cacheDisplay(in: view.bounds, to: rep)
        return rep
    }

    private func captureCompositedWindowPNG(window: NSWindow, to outputURL: URL) {
        autoreleasepool {
            guard let contentView = window.contentView, let baseRep = captureBitmap(of: contentView) else { return }
            let raw = DesktopMenuManager.shared.activePanelWindows
                + (window.childWindows ?? []) + (window.attachedSheet.map { [$0] } ?? [])
            let overlays = Dictionary(raw.map { (ObjectIdentifier($0), $0) }, uniquingKeysWith: { _, latest in latest }).values
                .filter { $0.isVisible && $0.alphaValue > 0.01 && $0.contentView != nil }
                .sorted { $0.level.rawValue < $1.level.rawValue }
            if !overlays.isEmpty, let ctx = NSGraphicsContext(bitmapImageRep: baseRep) {
                let hostRect = window.contentRect(forFrameRect: window.frame)
                NSGraphicsContext.saveGraphicsState()
                NSGraphicsContext.current = ctx
                ctx.imageInterpolation = .high
                for overlay in overlays {
                    autoreleasepool {
                        guard let childView = overlay.contentView, let childRep = captureBitmap(of: childView) else { return }
                        let cr = overlay.contentRect(forFrameRect: overlay.frame)
                        let rect = NSRect(x: cr.minX - hostRect.minX, y: cr.minY - hostRect.minY, width: cr.width, height: cr.height)
                        childRep.draw(
                            in: rect, from: .zero, operation: .sourceOver,
                            fraction: overlay.alphaValue, respectFlipped: false, hints: nil
                        )
                    }
                }
                NSGraphicsContext.restoreGraphicsState()
            }
            if let png = baseRep.representation(using: .png, properties: [:]) { try? png.write(to: outputURL, options: .atomic) }
        }
    }
}
