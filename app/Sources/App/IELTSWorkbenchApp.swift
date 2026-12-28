import AppKit
import IELTSData
import IELTSViews
import MetricKit
import os
import SwiftUI

public final class WorkbenchMetricKitSubscriber: NSObject, MXMetricManagerSubscriber, @unchecked Sendable {
    public static let maxPendingDrafts = 64
    public static let maxPendingErrors = 32
    private static let maxCallStackBytes = 8192

    public struct PendingError: Equatable, Sendable {
        public let source: String
        public let code: String?
        public let message: String
        public let ts: String

        public init(source: String, code: String?, message: String, ts: String) {
            self.source = source
            self.code = code
            self.message = message
            self.ts = ts
        }
    }

    public struct HistogramBucketSample: Equatable, Sendable {
        public let startMs: Double
        public let endMs: Double
        public let count: Int

        public init(startMs: Double, endMs: Double, count: Int) {
            self.startMs = startMs
            self.endMs = endMs
            self.count = count
        }
    }

    public struct HistogramSummary: Equatable, Sendable {
        public let p50Ms: Double
        public let p95Ms: Double
        public let weightedMeanMs: Double
        public let maxMs: Double
        public let totalCount: Int

        public init(p50Ms: Double, p95Ms: Double, weightedMeanMs: Double, maxMs: Double, totalCount: Int) {
            self.p50Ms = p50Ms
            self.p95Ms = p95Ms
            self.weightedMeanMs = weightedMeanMs
            self.maxMs = maxMs
            self.totalCount = totalCount
        }
    }

    private struct State: Sendable {
        weak var recorder: ObservabilityRecorder?
        var pendingDrafts: [ObsPerfSampleDraft] = []
        var pendingErrors: [PendingError] = []
        var evictedPendingDraftCount = 0
        var evictedPendingErrorCount = 0
    }

    private let state = OSAllocatedUnfairLock<State>(initialState: State())

    public override init() {
        super.init()
    }

    public func attachRecorder(_ recorder: ObservabilityRecorder?) {
        let flushed: (drafts: [ObsPerfSampleDraft], errors: [PendingError], droppedDrafts: Int, droppedErrors: Int) = state.withLock { state in
            state.recorder = recorder
            guard recorder != nil else { return ([], [], 0, 0) }
            let drafts = state.pendingDrafts
            let errors = state.pendingErrors
            let droppedDrafts = state.evictedPendingDraftCount
            let droppedErrors = state.evictedPendingErrorCount
            state.pendingDrafts.removeAll(keepingCapacity: false)
            state.pendingErrors.removeAll(keepingCapacity: false)
            state.evictedPendingDraftCount = 0
            state.evictedPendingErrorCount = 0
            return (drafts, errors, droppedDrafts, droppedErrors)
        }
        guard let recorder else { return }
        var toDeliver = flushed.drafts
        if flushed.droppedDrafts > 0 {
            var dropMeta: [String: String] = [
                "source": "metrickit",
                "payload_type": "subscriber_queue",
                "dropped_drafts": "\(flushed.droppedDrafts)",
            ]
            if flushed.droppedErrors > 0 {
                dropMeta["dropped_errors"] = "\(flushed.droppedErrors)"
            }
            toDeliver.append(makeSample(
                ObsTimestamp.nowISO8601(),
                .stability,
                ObsPerfMetricName.metrickitPendingDraftsDropped,
                Double(flushed.droppedDrafts),
                "count",
                ObsCompactJSON.encodeDictionary(dropMeta)
            ))
        }
        if !toDeliver.isEmpty { recorder.recordPerfSamples(toDeliver) }
        for err in flushed.errors {
            recorder.recordRecentError(source: err.source, code: err.code, message: err.message, ts: err.ts)
        }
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

    #if compiler(>=6.2)
    // MacOSX 15.5 SDK (Xcode 16.4 / Swift 6.1.2) marks MXMetricPayload and its launch/exit
    // metrics API_UNAVAILABLE(macos); MacOSX 26+ SDK (Swift 6.2+) retroactively enables them.
    private static func extractHistogramBuckets(_ histogram: MXHistogram<UnitDuration>) -> [HistogramBucketSample] {
        var out: [HistogramBucketSample] = []
        let enumerator = histogram.bucketEnumerator
        while let bucket = enumerator.nextObject() as? MXHistogramBucket<UnitDuration> {
            let count = bucket.bucketCount
            guard count > 0 else { continue }
            let startMs = bucket.bucketStart.converted(to: .milliseconds).value
            let endMs = bucket.bucketEnd.converted(to: .milliseconds).value
            guard startMs.isFinite, endMs.isFinite else { continue }
            out.append(HistogramBucketSample(startMs: max(0, startMs), endMs: max(0, endMs), count: count))
        }
        return out
    }
    #endif

    public static func summarizeHistogramBuckets(_ buckets: [HistogramBucketSample]) -> HistogramSummary? {
        let valid = buckets
            .filter { $0.count > 0 && $0.startMs.isFinite && $0.endMs.isFinite }
            .sorted { ($0.startMs, $0.endMs) < ($1.startMs, $1.endMs) }
        guard !valid.isEmpty else { return nil }
        var totalCount = 0
        var weightedSum = 0.0
        var maxMs = 0.0
        for bucket in valid {
            let lo = max(0, bucket.startMs)
            let hi = max(lo, bucket.endMs)
            let mid = (lo + hi) * 0.5
            totalCount += bucket.count
            weightedSum += mid * Double(bucket.count)
            if hi > maxMs { maxMs = hi }
        }
        guard totalCount > 0 else { return nil }

        func percentile(_ p: Double) -> Double {
            let target = max(1, Int(ceil(Double(totalCount) * p)))
            var cumulative = 0
            for bucket in valid {
                cumulative += bucket.count
                if cumulative >= target {
                    let lo = max(0, bucket.startMs)
                    let hi = max(lo, bucket.endMs)
                    return (lo + hi) * 0.5
                }
            }
            return maxMs
        }

        func roundMs(_ value: Double) -> Double { (value * 1000.0).rounded() / 1000.0 }
        return HistogramSummary(
            p50Ms: roundMs(percentile(0.50)),
            p95Ms: roundMs(percentile(0.95)),
            weightedMeanMs: roundMs(weightedSum / Double(totalCount)),
            maxMs: roundMs(maxMs),
            totalCount: totalCount
        )
    }

    public func buildLaunchAndResponsivenessDrafts(
        beginDate: Date,
        endDate: Date,
        timeToFirstDraw: [HistogramBucketSample] = [],
        resumeTime: [HistogramBucketSample] = [],
        extendedLaunch: [HistogramBucketSample] = [],
        hangTime: [HistogramBucketSample] = []
    ) -> [ObsPerfSampleDraft] {
        let end = ObsTimestamp.formatISO8601(endDate)
        var drafts: [ObsPerfSampleDraft] = []
        let specs: [(ObsPerfSampleKind, String, String, [HistogramBucketSample])] = [
            (.launch, ObsPerfMetricName.metrickitLaunchFirstDrawMs, "time_to_first_draw", timeToFirstDraw),
            (.launch, ObsPerfMetricName.metrickitLaunchResumeMs, "application_resume_time", resumeTime),
            (.launch, ObsPerfMetricName.metrickitExtendedLaunchMs, "extended_launch", extendedLaunch),
            (.fluidity, ObsPerfMetricName.metrickitHangTimeMs, "application_hang_time", hangTime),
        ]
        for (kind, metricName, histogramName, buckets) in specs {
            guard let summary = Self.summarizeHistogramBuckets(buckets) else { continue }
            let histMeta = makeMeta("metric", beginDate, end, [
                "histogram_metric": histogramName,
                "p50_ms": String(format: "%.3f", summary.p50Ms),
                "p95_ms": String(format: "%.3f", summary.p95Ms),
                "mean_ms": String(format: "%.3f", summary.weightedMeanMs),
                "max_ms": String(format: "%.3f", summary.maxMs),
                "sample_count": "\(summary.totalCount)",
            ])
            drafts.append(makeSample(end, kind, metricName, summary.p50Ms, "ms", histMeta))
        }
        return drafts
    }

    #if compiler(>=6.2)
    // MacOSX 15.5 SDK (Xcode 16.4 / Swift 6.1.2) marks MXMetricPayload, histogrammedExtendedLaunch,
    // and applicationExitMetrics API_UNAVAILABLE(macos), whereas MXDiagnosticPayload remains available.
    public func didReceive(_ payloads: [MXMetricPayload]) {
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
            let launchMetrics = payload.applicationLaunchMetrics
            let responsivenessMetrics = payload.applicationResponsivenessMetrics
            let histogramDrafts = buildLaunchAndResponsivenessDrafts(
                beginDate: payload.timeStampBegin,
                endDate: payload.timeStampEnd,
                timeToFirstDraw: launchMetrics.map { Self.extractHistogramBuckets($0.histogrammedTimeToFirstDraw) } ?? [],
                resumeTime: launchMetrics.map { Self.extractHistogramBuckets($0.histogrammedApplicationResumeTime) } ?? [],
                extendedLaunch: launchMetrics.map { Self.extractHistogramBuckets($0.histogrammedExtendedLaunch) } ?? [],
                hangTime: responsivenessMetrics.map { Self.extractHistogramBuckets($0.histogrammedApplicationHangTime) } ?? []
            )
            drafts.append(contentsOf: histogramDrafts)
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
    #endif

    public func didReceive(_ payloads: [MXDiagnosticPayload]) {
        guard !payloads.isEmpty else { return }
        var drafts: [ObsPerfSampleDraft] = []
        var errors: [PendingError] = []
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
                errors.append(PendingError(
                    source: "metrickit_crash",
                    code: recorded["signal"] ?? recorded["exception_type"],
                    message: msg,
                    ts: end
                ))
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
        enqueueOrDeliver(drafts, errors: errors)
    }

    private func makeMeta(_ type: String, _ beginDate: Date, _ end: String, _ extra: [String: String] = [:]) -> String? {
        ObsCompactJSON.encodeDictionary([
            "source": "metrickit", "payload_type": type, "begin_ts": ObsTimestamp.formatISO8601(beginDate), "end_ts": end,
        ].merging(extra) { _, new in new })
    }

    public func enqueueOrDeliver(_ drafts: [ObsPerfSampleDraft], errors: [PendingError] = []) {
        guard !drafts.isEmpty || !errors.isEmpty else { return }
        let outcome: (active: ObservabilityRecorder?, evictedDrafts: Int, totalEvictedDrafts: Int, evictedErrors: Int, totalEvictedErrors: Int) = state.withLock { state in
            if let recorder = state.recorder { return (recorder, 0, 0, 0, 0) }
            var droppedDrafts = 0
            if !drafts.isEmpty {
                state.pendingDrafts.append(contentsOf: drafts)
                if state.pendingDrafts.count > Self.maxPendingDrafts {
                    droppedDrafts = state.pendingDrafts.count - Self.maxPendingDrafts
                    state.pendingDrafts.removeFirst(droppedDrafts)
                    state.evictedPendingDraftCount += droppedDrafts
                }
            }
            var droppedErrors = 0
            if !errors.isEmpty {
                state.pendingErrors.append(contentsOf: errors)
                if state.pendingErrors.count > Self.maxPendingErrors {
                    droppedErrors = state.pendingErrors.count - Self.maxPendingErrors
                    state.pendingErrors.removeFirst(droppedErrors)
                    state.evictedPendingErrorCount += droppedErrors
                }
            }
            return (nil, droppedDrafts, state.evictedPendingDraftCount, droppedErrors, state.evictedPendingErrorCount)
        }
        if let active = outcome.active {
            if !drafts.isEmpty { active.recordPerfSamples(drafts) }
            for err in errors {
                active.recordRecentError(source: err.source, code: err.code, message: err.message, ts: err.ts)
            }
        } else {
            if outcome.evictedDrafts > 0 {
                ObsLog.performance.warning(
                    "MetricKit pending draft queue evicted \(outcome.evictedDrafts, privacy: .public) drafts (total_evicted=\(outcome.totalEvictedDrafts, privacy: .public), cap=\(Self.maxPendingDrafts, privacy: .public))"
                )
            }
            if outcome.evictedErrors > 0 {
                ObsLog.performance.warning(
                    "MetricKit pending error queue evicted \(outcome.evictedErrors, privacy: .public) errors (total_evicted=\(outcome.totalEvictedErrors, privacy: .public), cap=\(Self.maxPendingErrors, privacy: .public))"
                )
            }
        }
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
        DispatchQueue.main.asyncAfter(deadline: .now() + .milliseconds(500)) {
            MainActor.assumeIsolated { completeTermination() }
        }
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
                try? await Task.sleep(for: .milliseconds(500), clock: .suspending)
                guard !Task.isCancelled else { return }
                if controller.initialClipsSprint { self.post(Self.clipsSprintNotification, true) }
                if controller.initialMenuDebug { await self.openDebugMenu(controller: controller, window: window) }
            }
        }
    }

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
            try? await Task.sleep(for: .milliseconds(40), clock: .suspending)
        }
    }

    private func runBatchCapture(window: NSWindow, controller: WorkbenchController, outputDir: String, scenes: [String]) async {
        let outURL = URL(filePath: outputDir, directoryHint: .isDirectory)
        try? FileManager.default.createDirectory(at: outURL, withIntermediateDirectories: true)
        applyExactWindowSize(controller.captureWindowSize, to: window)
        window.orderFrontRegardless()
        window.makeKeyAndOrderFront(nil)
        await waitForDatabaseReady(controller: controller)
        try? await Task.sleep(for: .milliseconds(350), clock: .suspending)

        for scene in scenes where !Task.isCancelled {
            DesktopMenuDebugBridge.shared.closeActiveMenu()
            guard await prepareScene(scene, controller: controller, window: window) else { continue }
            applyExactWindowSize(controller.captureWindowSize, to: window)
            window.contentView?.layoutSubtreeIfNeeded()
            window.displayIfNeeded()
            try? await Task.sleep(for: .milliseconds(80), clock: .suspending)
            captureCompositedWindowPNG(window: window, to: outURL.appending(component: "\(scene).png", directoryHint: .notDirectory))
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
            try? await Task.sleep(for: .milliseconds(400), clock: .suspending)
        case "settings":
            controller.selectedTab = .settings
            try? await Task.sleep(for: .milliseconds(350), clock: .suspending)
        case "review-listening", "review-listening-cards", "review-reading", "review-reading-cards":
            controller.selectedReviewSegment = scene.hasPrefix("review-listening") ? .listening : .reading
            controller.selectedTab = .review
            if scene.hasSuffix("-cards") {
                try? await Task.sleep(for: .milliseconds(500), clock: .suspending)
                post(Self.reviewScrollToCardsNotification, true)
                try? await Task.sleep(for: .milliseconds(400), clock: .suspending)
            } else {
                post(Self.reviewScrollToCardsNotification, false)
                try? await Task.sleep(for: .milliseconds(500), clock: .suspending)
            }
        case "review-writing", "review-speaking":
            controller.selectedReviewSegment = (scene == "review-writing") ? .writing : .speaking
            controller.selectedTab = .review
            try? await Task.sleep(for: .milliseconds(500), clock: .suspending)
        case "clips", "clips-hover":
            resetClipsTab(controller)
            try? await Task.sleep(for: .milliseconds(scene == "clips" ? 500 : 450), clock: .suspending)
            if scene == "clips-hover" {
                post(Self.clipsHoverNotification, true)
                try? await Task.sleep(for: .milliseconds(300), clock: .suspending)
            }
        case "clips-sprint", "clips-sprint-revealed":
            let revealed = scene == "clips-sprint-revealed"
            controller.selectedTab = .clips
            post(Self.clipsHoverNotification, false)
            try? await Task.sleep(for: .milliseconds(250), clock: .suspending)
            post(Self.clipsSprintNotification, revealed ? "revealed" : true)
            try? await Task.sleep(for: .milliseconds(revealed ? 500 : 450), clock: .suspending)
        case "menu-debug":
            await openDebugMenu(controller: controller, window: window)
        case "menu-clips-scope":
            _ = await openMenuScene("clips-scope-menu", depth: 2, settleDelay: .milliseconds(500), window: window) { self.resetClipsTab(controller) }
        case "menu-practice-more":
            _ = await openMenuScene("practice.more", depth: 1, settleDelay: .milliseconds(600), window: window) { controller.selectedTab = .practice }
        default:
            return false
        }
        return true
    }

    private func openMenuScene(_ debugId: String, depth: Int = 1, settleDelay: Duration, window: NSWindow, setup: () -> Void) async -> Bool {
        DesktopMenuDebugBridge.shared.debugOverlayOverride = true
        setup()
        try? await Task.sleep(for: settleDelay, clock: .suspending)
        window.contentView?.layoutSubtreeIfNeeded()
        let opened = openMenu(debugId, depth: depth)
        if opened { try? await Task.sleep(for: .milliseconds(250), clock: .suspending) }
        return opened
    }

    private func openDebugMenu(controller: WorkbenchController, window: NSWindow) async {
        var opened = await openMenuScene("review-record-menu", settleDelay: .milliseconds(500), window: window) {
            controller.selectedReviewSegment = .listening
            controller.selectedTab = .review
        }
        if !opened {
            opened = await openMenuScene("clips-scope-menu", settleDelay: .milliseconds(450), window: window) {
                controller.selectedTab = .clips
                self.post(Self.clipsSprintNotification, false)
            }
        }
        if !opened, let firstId = DesktopMenuDebugBridge.shared.registeredDebugIds.first {
            _ = openMenu(firstId)
            try? await Task.sleep(for: .milliseconds(250), clock: .suspending)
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
