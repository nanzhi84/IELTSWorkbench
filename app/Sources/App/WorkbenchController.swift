import AppKit
import Combine
import Darwin
import Foundation
import IELTSData
import IELTSViews
import IELTSWeb
import SwiftUI

/// Process-lifetime monotonic launch clock populated at `IELTSWorkbenchApp.init()` and `applicationDidFinishLaunching`.
@MainActor
enum WorkbenchLaunchClock {
    private(set) static var mainEntryUptime: TimeInterval?
    private(set) static var preMainMs: Double?
    private(set) static var didFinishLaunchingMs: Double?

    static func markMainEntryIfNeeded() {
        guard mainEntryUptime == nil else { return }
        mainEntryUptime = ProcessInfo.processInfo.systemUptime
        preMainMs = RuntimePerfSampler.elapsedSinceProcessStartMs()
    }

    static func markDidFinishLaunchingIfNeeded() {
        markMainEntryIfNeeded()
        guard didFinishLaunchingMs == nil, let entry = mainEntryUptime else { return }
        didFinishLaunchingMs = max(0, (ProcessInfo.processInfo.systemUptime - entry) * 1000.0)
    }
}

public enum SidebarTab: String, CaseIterable, Identifiable, Hashable, Sendable {
    case dashboard, practice, review, clips
    public var id: String { rawValue }
    var title: String {
        switch self { case .dashboard: "总览" case .practice: "刷题" case .review: "复盘" case .clips: "词句" }
    }
    var icon: ReiconName {
        switch self { case .dashboard: .category case .practice: .edit case .review: .clock2 case .clips: .frame5 }
    }
}

enum AppAppearancePreference: String, Sendable {
    case light, dark
    var colorScheme: ColorScheme { self == .light ? .light : .dark }
    var nsAppearanceName: NSAppearance.Name { self == .light ? .aqua : .darkAqua }
}

struct WorkbenchToast: Identifiable, Equatable, Sendable {
    var id = UUID()
    let message: String
    var kind: DSStatusPill.Kind = .info
}

// MARK: - Fine-Grained Leaf Observable Stores (Zero Monolithic Broadcast Storms)

@MainActor
final class WorkbenchValueStore<Value: Equatable>: ObservableObject {
    private(set) var value: Value
    init(_ initial: Value) { self.value = initial }
    var binding: Binding<Value> { Binding(get: { self.value }, set: { self.set($0) }) }

    func set(_ next: Value) {
        guard value != next else { return }
        objectWillChange.send()
        value = next
    }
}

@MainActor
final class WorkbenchToastStore: ObservableObject {
    @Published private(set) var activeToast: WorkbenchToast?
    private var dismissTask: Task<Void, Never>?
    deinit { dismissTask?.cancel() }

    func showNotice(_ message: String, kind: DSStatusPill.Kind) {
        let trimmed = message.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        dismissTask?.cancel()
        let toast = WorkbenchToast(message: trimmed, kind: kind)
        activeToast = toast
        let delayNs: UInt64 = (kind == .error) ? 7_000_000_000 : 4_500_000_000
        dismissTask = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: delayNs)
            guard !Task.isCancelled, let self, self.activeToast?.id == toast.id else { return }
            self.activeToast = nil
        }
    }

    func dismissNotice() {
        dismissTask?.cancel()
        dismissTask = nil
        if activeToast != nil { activeToast = nil }
    }
}

@MainActor
final class WorkbenchDashboardStore: ObservableObject {
    private typealias StatePair = (snapshot: DashboardSnapshot, prepared: DashboardPreparedModel)
    private var published: StatePair
    private var latest: StatePair
    private var hasPendingPublish = false

    var snapshot: DashboardSnapshot { published.snapshot }
    var preparedModel: DashboardPreparedModel { published.prepared }
    var latestSnapshot: DashboardSnapshot { latest.snapshot }

    init(snapshot: DashboardSnapshot) {
        let pair = (snapshot, DashboardPreparedModel(snapshot: snapshot))
        self.published = pair
        self.latest = pair
    }

    func apply(snapshot next: DashboardSnapshot, preparedModel nextPrepared: DashboardPreparedModel? = nil, publishImmediately: Bool) {
        let resolvedPrepared = nextPrepared ?? latest.prepared
        guard latest != (next, resolvedPrepared) else { return }
        latest = (next, resolvedPrepared)
        if publishImmediately { publishLatestAtomically() } else { hasPendingPublish = true }
    }

    func flushIfNeeded() { if hasPendingPublish { publishLatestAtomically() } }

    private func publishLatestAtomically() {
        hasPendingPublish = false
        guard published != latest else { return }
        objectWillChange.send()
        published = latest
    }
}

private struct DeferredRefreshCounter {
    private(set) var published = 0
    private(set) var latest = 0
    private var hasPending = false

    mutating func bump(publishImmediately: Bool, notify: () -> Void) {
        latest &+= 1
        if publishImmediately { flush(notify: notify) } else { hasPending = true }
    }

    mutating func flushIfNeeded(notify: () -> Void) { if hasPending { flush(notify: notify) } }
    mutating func consumeLatest() -> Int {
        hasPending = false
        published = latest
        return published
    }

    private mutating func flush(notify: () -> Void) {
        hasPending = false
        guard published != latest else { return }
        notify()
        published = latest
    }
}

@MainActor
final class WorkbenchReviewStore: ObservableObject {
    private(set) var selectedSegment: ReviewSegment
    private(set) var listeningErrorFilter: String?
    private(set) var readingErrorFilter: String?
    private(set) var navigationRequest: ReviewNavigationRequest?
    var refreshVersion: Int { refresh.published }

    private var refresh = DeferredRefreshCounter()
    private var nextNavigationNonce: UInt64 = 0

    init(selectedSegment: ReviewSegment) { self.selectedSegment = selectedSegment }

    private func update<T: Equatable>(_ storage: inout T, to next: T) {
        guard storage != next else { return }
        objectWillChange.send()
        storage = next
    }

    func setSelectedSegment(_ next: ReviewSegment) { update(&selectedSegment, to: next) }
    func setListeningErrorFilter(_ next: String?) { update(&listeningErrorFilter, to: next) }
    func setReadingErrorFilter(_ next: String?) { update(&readingErrorFilter, to: next) }
    func applyRefresh(publishImmediately: Bool) { refresh.bump(publishImmediately: publishImmediately) { objectWillChange.send() } }
    func flushIfNeeded() { refresh.flushIfNeeded { objectWillChange.send() } }

    func updateNavigation(
        segment: ReviewSegment, listeningErrorFilter nextListening: String?? = nil, readingErrorFilter nextReading: String?? = nil,
        targetRecordId: Int64? = nil, preferredPart: Int? = nil, hasExplicitTarget: Bool = false, emitNavigationRequest: Bool = false
    ) {
        let resolvedListening = nextListening ?? listeningErrorFilter
        let resolvedReading = nextReading ?? readingErrorFilter
        let prevVersion = refresh.published
        let resolvedVersion = refresh.latest
        guard emitNavigationRequest || selectedSegment != segment || listeningErrorFilter != resolvedListening
            || readingErrorFilter != resolvedReading || prevVersion != resolvedVersion
        else { return }
        objectWillChange.send()
        selectedSegment = segment
        listeningErrorFilter = resolvedListening
        readingErrorFilter = resolvedReading
        if emitNavigationRequest {
            nextNavigationNonce &+= 1
            navigationRequest = ReviewNavigationRequest(
                nonce: nextNavigationNonce, segment: segment, targetRecordId: targetRecordId,
                preferredPart: preferredPart, hasExplicitTarget: hasExplicitTarget
            )
        }
        _ = refresh.consumeLatest()
    }
}

@MainActor
final class WorkbenchClipsStore: ObservableObject {
    var refreshVersion: Int { refresh.published }
    private var refresh = DeferredRefreshCounter()
    func bump(publishImmediately: Bool) { refresh.bump(publishImmediately: publishImmediately) { objectWillChange.send() } }
    func flushIfNeeded() { refresh.flushIfNeeded { objectWillChange.send() } }
}

// MARK: - Root Shell Coordinator (Only Publishes Shell Routing & Database Lifecycle)

@MainActor
public final class WorkbenchController: ObservableObject {
    private enum TaskSlot: Hashable { case dbInit, refresh, foreground, dashboard, tokenSync, planNav, rawPrune }

    private typealias RefreshFetchOutcome = (
        token: String, snapshot: DashboardSnapshot?, prepared: DashboardPreparedModel?, readError: String?
    )

    private struct EnvReader {
        let env: [String: String]
        func text(_ key: String, lowercased: Bool = true) -> String? {
            guard let raw = env[key]?.trimmingCharacters(in: .whitespacesAndNewlines), !raw.isEmpty else { return nil }
            return lowercased ? raw.lowercased() : raw
        }
        func flag(_ key: String) -> Bool { text(key).map { $0 == "1" || $0 == "true" || $0 == "yes" } ?? false }
    }

    private var _databaseManager: DatabaseManager?
    private var _dbInitError: String?
    private var _isDatabaseLoading = false
    private var _selectedTab: SidebarTab

    var databaseManager: DatabaseManager? { _databaseManager }
    var dbInitError: String? { _dbInitError }
    var isDatabaseLoading: Bool { _isDatabaseLoading }

    public var selectedTab: SidebarTab {
        get { _selectedTab }
        set {
            guard _selectedTab != newValue else { return }
            let previousTab = _selectedTab
            let now = ProcessInfo.processInfo.systemUptime
            let elapsedSec = activeTabAccumulatedSec + (activeTabResumedUptime.map { max(0, now - $0) } ?? 0)
            let prevDurationMs = Int(max(0, elapsedSec * 1000.0).rounded())
            activeTabAccumulatedSec = 0
            activeTabResumedUptime = (NSApp?.isActive ?? true) ? now : nil

            flushDeferredStore(for: newValue)
            webController.isPracticeSurfaceVisible = (newValue == .practice)
            objectWillChange.send()
            _selectedTab = newValue

            observabilityRecorder?.recordUIEvent(
                type: .tabSwitch, entityType: "tab", entityId: newValue.rawValue, durationMs: prevDurationMs,
                meta: ["from": previousTab.rawValue, "to": newValue.rawValue, "prev_duration_ms": "\(prevDurationMs)"]
            )
            recordRuntimePerfCheckpoint("tab_switch", bypassCooldown: false)
        }
    }

    /// Plain non-`@Published` observability recorder (strictly `nil` in capture batch mode).
    public private(set) var observabilityRecorder: ObservabilityRecorder?
    var onObservabilityRecorderReady: ((ObservabilityRecorder) -> Void)?

    let toastStore = WorkbenchToastStore()
    let captureBadgeStore = WorkbenchValueStore<Int>(0)
    let dashboardStore: WorkbenchDashboardStore
    let reviewStore: WorkbenchReviewStore
    let clipsStore = WorkbenchClipsStore()
    let practiceStore: WorkbenchValueStore<CaptureDraft?>

    let databasePath: String
    let webController: KoolearnWebController
    let forcedAppearance: AppAppearancePreference?
    let captureWindowSize: CGSize?
    let captureOutputDir: String?
    let captureScenes: [String]
    let initialClipsSprint: Bool
    let initialMenuDebug: Bool

    var isCaptureBatchMode: Bool { captureOutputDir != nil }
    var selectedReviewSegment: ReviewSegment {
        get { reviewStore.selectedSegment }
        set { reviewStore.setSelectedSegment(newValue) }
    }

    private let forcedDashboardSkill: Skill?
    private var lastKnownChangeToken = ""
    private var refreshGeneration: UInt64 = 0
    private var dashboardRefreshGeneration: UInt64 = 0
    private var planNavigationGeneration: UInt64 = 0
    private var needsDashboardRefreshOnActivation = false
    private var isStrongRefreshInFlight = false
    private var lastForegroundCheckUptime: TimeInterval = 0
    private var planTaskToggleTasks: [Int64: Task<Void, Never>] = [:]
    private var planTaskDesiredDone: [Int64: Bool] = [:]
    private var planTaskCommittedDone: [Int64: Bool] = [:]
    private var tasks: [TaskSlot: Task<Void, Never>] = [:]
    private var memoryPressureSource: DispatchSourceMemoryPressure?

    private let launchSignposter = ObsSignposter(category: "Launch")
    private let launchMainEntryUptime: TimeInterval
    private var capturedLaunchMetrics: [String: Double] = [:]
    private var recordedLaunchMetricNames: Set<String> = []
    private var hasRecordedColdLaunchTTI = false
    private var hasScheduledRawCapturePrune = false
    private var hasPreparedForTermination = false
    private var activeTabAccumulatedSec: TimeInterval = 0
    private var activeTabResumedUptime: TimeInterval?
    private var lastResignActiveUptime: TimeInterval?
    private var lastPerfSampleUptime: TimeInterval = -1000
    private let perfSampleCooldownSeconds: TimeInterval = 30.0

    public init(
        databaseManager: DatabaseManager? = nil,
        webController: KoolearnWebController? = nil,
        environment: [String: String] = ProcessInfo.processInfo.environment
    ) {
        WorkbenchLaunchClock.markMainEntryIfNeeded()
        let entryUptime = WorkbenchLaunchClock.mainEntryUptime ?? ProcessInfo.processInfo.systemUptime
        self.launchMainEntryUptime = entryUptime
        if let ms = WorkbenchLaunchClock.preMainMs { self.capturedLaunchMetrics[ObsPerfMetricName.preMainMs] = ms }
        if let ms = WorkbenchLaunchClock.didFinishLaunchingMs { self.capturedLaunchMetrics["did_finish_launching_ms"] = ms }
        self.activeTabResumedUptime = (NSApp?.isActive ?? true) ? entryUptime : nil

        let resolvedPath = databaseManager?.databasePath ?? DatabaseManager.resolveDatabasePath(environment: environment)
        self.databasePath = resolvedPath
        self._databaseManager = databaseManager

        let resolvedWeb = webController ?? KoolearnWebController()
        resolvedWeb.configureAttachmentStore(databaseManager?.attachmentStore ?? AttachmentStore(databasePath: resolvedPath))
        self.webController = resolvedWeb

        let env = EnvReader(env: environment)
        self.forcedAppearance = env.text("IELTS_APPEARANCE").flatMap(AppAppearancePreference.init)
        self.captureWindowSize = env.text("IELTS_CAPTURE_SIZE").flatMap { raw in
            let p = raw.split(separator: "x", maxSplits: 1)
            guard p.count == 2, let w = Double(p[0]), let h = Double(p[1]), w >= 640, h >= 480 else { return nil }
            return CGSize(width: w, height: h)
        }
        let rawCaptureDir = env.text("IELTS_CAPTURE_DIR", lowercased: false) ?? env.text("IELTS_CAPTURE_OUTPUT_DIR", lowercased: false)
        self.captureOutputDir = rawCaptureDir.map { ($0 as NSString).expandingTildeInPath }
        if self.captureOutputDir != nil { resolvedWeb.observabilityRecorder = nil }

        let parsedScenes = env.text("IELTS_CAPTURE_SCENES", lowercased: false)?.split(separator: ",")
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() }.filter { !$0.isEmpty } ?? []
        self.captureScenes = parsedScenes.isEmpty ? [
            "dashboard", "review-listening", "review-reading", "review-writing",
            "review-speaking", "clips", "clips-sprint", "menu-debug",
        ] : parsedScenes
        self.initialClipsSprint = env.flag("IELTS_INITIAL_CLIPS_SPRINT")
        self.initialMenuDebug = env.flag("IELTS_INITIAL_MENU_DEBUG")
        let parsedDashboardSkill = env.text("IELTS_DASHBOARD_SKILL").flatMap(Skill.init)
        self.forcedDashboardSkill = parsedDashboardSkill

        let previewDraft: CaptureDraft? = env.text("IELTS_PREVIEW_CAPTURE_FIXTURE", lowercased: false).flatMap { path in
            (try? Data(contentsOf: URL(fileURLWithPath: (path as NSString).expandingTildeInPath)))
                .flatMap { try? KoolearnCaptureParser.parse(payloadData: $0) }
        }
        let resolvedInitialTab: SidebarTab = if previewDraft != nil || env.flag("IELTS_PREVIEW_CLIP_POPOVER") { .practice }
            else if let rawTab = env.text("IELTS_INITIAL_TAB") { SidebarTab(rawValue: rawTab) ?? .dashboard }
            else { self.initialClipsSprint ? .clips : .dashboard }
        self._selectedTab = resolvedInitialTab
        resolvedWeb.isPracticeSurfaceVisible = (resolvedInitialTab == .practice)

        self.dashboardStore = WorkbenchDashboardStore(
            snapshot: Self.applyingDashboardSkillOverride(parsedDashboardSkill, to: Self.emptySnapshot())
        )
        self.reviewStore = WorkbenchReviewStore(selectedSegment: env.text("IELTS_INITIAL_REVIEW").flatMap(ReviewSegment.init) ?? .listening)
        self.practiceStore = WorkbenchValueStore<CaptureDraft?>(previewDraft)

        let pressureSource = DispatchSource.makeMemoryPressureSource(eventMask: [.warning, .critical], queue: .main)
        pressureSource.setEventHandler { [weak self] in self?.handleMemoryPressure() }
        pressureSource.resume()
        self.memoryPressureSource = pressureSource

        if let injectedDB = databaseManager {
            configureObservabilityIfNeeded(for: injectedDB)
            startInitialDatabaseLoad(existingDB: injectedDB)
        } else {
            self._isDatabaseLoading = true
            startInitialDatabaseLoad(existingDB: nil)
        }
    }

    deinit {
        memoryPressureSource?.cancel()
        tasks.values.forEach { $0.cancel() }
        planTaskToggleTasks.values.forEach { $0.cancel() }
    }

    private func replaceTask(_ slot: TaskSlot, with task: Task<Void, Never>?) {
        tasks[slot]?.cancel()
        tasks[slot] = task
    }

    private func pauseActiveTabTimer(now: TimeInterval) {
        if let resumed = activeTabResumedUptime {
            activeTabAccumulatedSec += max(0, now - resumed)
            activeTabResumedUptime = nil
        }
    }

    public func handleMemoryPressure() {
        webController.handleMemoryPressure()
        AttachmentStore.purgeAllMemoryCaches()
        _databaseManager?.invalidateReadCache()
        ViewsMemoryCacheRegistry.shared.purgeAll()
        recordRuntimePerfCheckpoint("memory_pressure", bypassCooldown: true)
    }

    public func handleWindowVisibilityChanged(isVisible: Bool) {
        webController.setWindowVisibility(isVisible: isVisible)
        let now = ProcessInfo.processInfo.systemUptime
        if isVisible { if (NSApp?.isActive ?? true) && activeTabResumedUptime == nil { activeTabResumedUptime = now } }
        else { pauseActiveTabTimer(now: now) }
        ObservabilityLifecycleBridge.shared.notifyWindowVisibilityChanged(isVisible: isVisible)
        let state = isVisible ? "visible" : "hidden"
        recordUI(.windowFocus, entityType: "window", entityId: "main", meta: ["state": state, "tab": _selectedTab.rawValue])
    }

    public func handleAppWillResignActive() {
        let now = ProcessInfo.processInfo.systemUptime
        lastResignActiveUptime = now
        pauseActiveTabTimer(now: now)
        ObservabilityLifecycleBridge.shared.notifyWillResignActive()
        guard !isCaptureBatchMode, let recorder = observabilityRecorder else { return }
        recordUI(.windowFocus, entityType: "window", entityId: "main", meta: ["state": "resign_active", "tab": _selectedTab.rawValue])
        recordRuntimePerfCheckpoint("app_resign_active", bypassCooldown: false)
        Task.detached(priority: .utility) { [weak recorder] in _ = await recorder?.flushNow() }
    }

    public func notifyDidFinishLaunching() {
        WorkbenchLaunchClock.markDidFinishLaunchingIfNeeded()
        captureLaunchMetric("did_finish_launching_ms", WorkbenchLaunchClock.didFinishLaunchingMs)
    }

    public func notifyFirstFrameRendered() {
        captureLaunchMetric(ObsPerfMetricName.firstFrameMs, max(0, (ProcessInfo.processInfo.systemUptime - launchMainEntryUptime) * 1000.0))
    }

    public func prepareForTerminationOnMainActor() {
        guard !hasPreparedForTermination else { return }
        hasPreparedForTermination = true
        ObservabilityLifecycleBridge.shared.notifyWillTerminate()
    }

    public nonisolated func collectTerminationPerfSamplesAndFlush() async {
        let state = await MainActor.run {
            (recorder: self.observabilityRecorder, dbPath: self.databasePath, isBatch: self.isCaptureBatchMode)
        }
        guard !state.isBatch, let recorder = state.recorder else { return }
        recorder.recordPerfSamples(
            Self.collectRuntimePerfDrafts(checkpoint: "app_terminate", sessionId: recorder.sessionId, databasePath: state.dbPath)
        )
        _ = await recorder.flushNow()
    }

    // MARK: - Observability Wiring, Launch Timing & Event-Driven Perf Sampling (Zero Idle Timers)

    private func recordUI(_ type: ObsUIEventType, entityType: String, entityId: String, meta: [String: String]) {
        observabilityRecorder?.recordUIEvent(type: type, entityType: entityType, entityId: entityId, meta: meta)
    }

    private func captureLaunchMetric(_ name: String, _ value: Double?) {
        if let value, capturedLaunchMetrics[name] == nil { capturedLaunchMetrics[name] = value }
        flushPendingLaunchMetricsIfReady()
    }

    private func configureObservabilityIfNeeded(for db: DatabaseManager) {
        guard !isCaptureBatchMode else {
            observabilityRecorder = nil
            webController.observabilityRecorder = nil
            LocalDictionaryPopoverPresenter.shared.observabilityRecorder = nil
            return
        }
        webController.configureDatabaseManager(db)
        if let existing = observabilityRecorder {
            webController.observabilityRecorder = existing
            return
        }
        let recorder = ObservabilityRecorder(database: db)
        observabilityRecorder = recorder
        webController.observabilityRecorder = recorder
        LocalDictionaryPopoverPresenter.shared.observabilityRecorder = recorder
        onObservabilityRecorderReady?(recorder)
        flushPendingLaunchMetricsIfReady()
    }

    private func flushPendingLaunchMetricsIfReady() {
        guard !isCaptureBatchMode, let recorder = observabilityRecorder else { return }
        if capturedLaunchMetrics["did_finish_launching_ms"] == nil, let ms = WorkbenchLaunchClock.didFinishLaunchingMs {
            capturedLaunchMetrics["did_finish_launching_ms"] = ms
        }
        let keys = [
            ObsPerfMetricName.preMainMs, "did_finish_launching_ms", ObsPerfMetricName.firstFrameMs,
            "db_open_ms", "initial_query_ms", ObsPerfMetricName.ttiMs,
        ]
        for key in keys {
            guard let value = capturedLaunchMetrics[key], value.isFinite, recordedLaunchMetricNames.insert(key).inserted else { continue }
            var meta = ["phase": "launch_cold"]
            if key == ObsPerfMetricName.ttiMs {
                meta["initial_tab"] = _selectedTab.rawValue
                if let dbMs = capturedLaunchMetrics["db_open_ms"] { meta["db_open_ms"] = String(format: "%.2f", dbMs) }
                if let qMs = capturedLaunchMetrics["initial_query_ms"] { meta["initial_query_ms"] = String(format: "%.2f", qMs) }
            }
            recorder.recordPerfSample(kind: .launch, metricName: key, value: value, unit: "ms", meta: meta)
        }
    }

    private func recordColdLaunchTTIIfNeeded() {
        guard !hasRecordedColdLaunchTTI else { return }
        hasRecordedColdLaunchTTI = true
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            self.captureLaunchMetric(
                ObsPerfMetricName.ttiMs, max(0, (ProcessInfo.processInfo.systemUptime - self.launchMainEntryUptime) * 1000.0)
            )
            self.recordRuntimePerfCheckpoint("launch_tti", bypassCooldown: true)
            self.scheduleStartupRawCapturePruneIfNeeded()
        }
    }

    private func scheduleStartupRawCapturePruneIfNeeded() {
        guard !isCaptureBatchMode, !hasScheduledRawCapturePrune, let db = _databaseManager else { return }
        hasScheduledRawCapturePrune = true
        replaceTask(.rawPrune, with: Task.detached(priority: .utility) { _ = try? db.pruneOldCleanRawCaptures() })
    }

    private func recordWarmResumeMetric(startUptime: TimeInterval, awaySec: Double, dbChanged: Bool) {
        guard !isCaptureBatchMode, let recorder = observabilityRecorder else { return }
        recorder.recordPerfSample(
            kind: .launch, metricName: ObsPerfMetricName.warmResumeMs,
            value: max(0, (ProcessInfo.processInfo.systemUptime - startUptime) * 1000.0), unit: "ms",
            meta: ["away_sec": String(format: "%.1f", awaySec), "db_changed": dbChanged ? "1" : "0", "tab": _selectedTab.rawValue]
        )
    }

    private func emitWarmResume(_ wr: (startUptime: TimeInterval, awaySec: Double)?, dbChanged: Bool, async: Bool = true) {
        guard let wr else { return }
        if async {
            DispatchQueue.main.async { [weak self] in
                self?.recordWarmResumeMetric(startUptime: wr.startUptime, awaySec: wr.awaySec, dbChanged: dbChanged)
            }
        } else {
            recordWarmResumeMetric(startUptime: wr.startUptime, awaySec: wr.awaySec, dbChanged: dbChanged)
        }
    }

    public func recordRuntimePerfCheckpoint(_ checkpoint: String, bypassCooldown: Bool = false) {
        guard !isCaptureBatchMode, let recorder = observabilityRecorder else { return }
        let now = ProcessInfo.processInfo.systemUptime
        guard bypassCooldown || (now - lastPerfSampleUptime) >= perfSampleCooldownSeconds else { return }
        lastPerfSampleUptime = now
        let dbPath = databasePath
        Task.detached(priority: .utility) {
            recorder.recordPerfSamples(
                Self.collectRuntimePerfDrafts(checkpoint: checkpoint, sessionId: recorder.sessionId, databasePath: dbPath)
            )
        }
    }

    private nonisolated static func collectRuntimePerfDrafts(
        checkpoint: String, sessionId: String, databasePath: String
    ) -> [ObsPerfSampleDraft] {
        let snapshot = RuntimePerfSampler.shared.sample(checkpoint: checkpoint)
        var drafts = snapshot.toPerfSampleDrafts(sessionId: sessionId)
        let meta = ObsCompactJSON.encodeDictionary(["checkpoint": checkpoint])
        func statFileSizeBytes(_ path: String) -> UInt64? {
            var st = stat()
            return (stat(path, &st) == 0 && st.st_size >= 0) ? UInt64(st.st_size) : nil
        }
        let diskEntries: [(String, UInt64?)] = [
            ("db_file_bytes", statFileSizeBytes(databasePath)),
            ("db_wal_bytes", statFileSizeBytes(databasePath + "-wal") ?? 0),
        ]
        for (name, bytes) in diskEntries {
            if let bytes {
                drafts.append(.init(
                    sessionId: sessionId, ts: snapshot.timestamp, sampleKind: .disk,
                    metricName: name, value: Double(bytes), unit: "bytes", metaJSON: meta
                ))
            }
        }
        return drafts
    }

    // MARK: - Atomic Shell Helpers & Unified Database Init / Sync

    private func setDatabaseLifecycle(manager: DatabaseManager?, error: String?, isLoading: Bool) {
        guard _databaseManager !== manager || _dbInitError != error || _isDatabaseLoading != isLoading else { return }
        objectWillChange.send()
        _databaseManager = manager
        _dbInitError = error
        _isDatabaseLoading = isLoading
    }

    private func flushDeferredStore(for tab: SidebarTab) {
        switch tab {
        case .dashboard:
            dashboardStore.flushIfNeeded()
            if needsDashboardRefreshOnActivation, let db = _databaseManager {
                needsDashboardRefreshOnActivation = false
                refreshDashboardSnapshotOnly(using: db)
            }
        case .review: reviewStore.flushIfNeeded()
        case .clips: clipsStore.flushIfNeeded()
        case .practice: break
        }
    }

    private nonisolated static func fetchDashboardBundle(from db: DatabaseManager, forcedSkill: Skill?) -> RefreshFetchOutcome {
        do {
            let bundle = try db.fetchWorkbenchRefreshBundle()
            let adjusted = applyingDashboardSkillOverride(forcedSkill, to: bundle.snapshot)
            return (bundle.changeToken, adjusted, DashboardPreparedModel(snapshot: adjusted), nil)
        } catch {
            return (db.databaseChangeToken(), nil, nil, error.localizedDescription)
        }
    }

    private func applyLoadedSnapshot(_ snapshot: DashboardSnapshot, prepared: DashboardPreparedModel) {
        needsDashboardRefreshOnActivation = false
        dashboardStore.apply(
            snapshot: Self.applyingPlanTaskOverrides(planTaskDesiredDone, to: snapshot),
            preparedModel: prepared, publishImmediately: _selectedTab == .dashboard
        )
    }

    private func applyDashboardOutcome(_ outcome: RefreshFetchOutcome, shouldFetchDashboardNow: Bool, db: DatabaseManager) {
        if let snapshot = outcome.snapshot, let prepared = outcome.prepared {
            applyLoadedSnapshot(snapshot, prepared: prepared)
        } else if !shouldFetchDashboardNow {
            if _selectedTab == .dashboard {
                needsDashboardRefreshOnActivation = false
                refreshDashboardSnapshotOnly(using: db)
            } else {
                needsDashboardRefreshOnActivation = true
            }
        }
    }

    private func bumpReviewAndClips(bumpClips: Bool = true) {
        reviewStore.applyRefresh(publishImmediately: _selectedTab == .review)
        if bumpClips { clipsStore.bump(publishImmediately: _selectedTab == .clips) }
    }

    func retryDatabaseInitialization() {
        guard !_isDatabaseLoading else { return }
        setDatabaseLifecycle(manager: _databaseManager, error: nil, isLoading: true)
        startInitialDatabaseLoad(existingDB: _databaseManager)
    }

    func revealDataDirectoryInFinder() {
        let dbURL = URL(fileURLWithPath: databasePath)
        let dataDir = dbURL.deletingLastPathComponent()
        if FileManager.default.fileExists(atPath: dbURL.path) { NSWorkspace.shared.activateFileViewerSelecting([dbURL]) }
        else if FileManager.default.fileExists(atPath: dataDir.path) { NSWorkspace.shared.open(dataDir) }
        else { NSWorkspace.shared.open(dataDir.deletingLastPathComponent()) }
    }

    private func startInitialDatabaseLoad(existingDB: DatabaseManager?) {
        let path = databasePath
        let forcedSkill = forcedDashboardSkill
        let signposter = launchSignposter
        replaceTask(.dbInit, with: Task.detached(priority: .userInitiated) { [weak self] in
            let db: DatabaseManager
            let dbOpenMs: Double?
            if let existingDB {
                db = existingDB
                dbOpenMs = nil
            } else {
                do {
                    let opened = try signposter.measure("db_open") { try DatabaseManager(path: path) }
                    db = opened.result
                    dbOpenMs = opened.elapsedMs
                } catch {
                    let msg = error.localizedDescription
                    await MainActor.run { [weak self] in
                        if let self, !Task.isCancelled { self.setDatabaseLifecycle(manager: nil, error: msg, isLoading: false) }
                    }
                    return
                }
            }
            let measured = signposter.measure("initial_query") { Self.fetchDashboardBundle(from: db, forcedSkill: forcedSkill) }
            let isFreshOpen = (existingDB == nil)
            await MainActor.run { [weak self] in
                guard let self, !Task.isCancelled else { return }
                if isFreshOpen {
                    self.webController.configureAttachmentStore(db.attachmentStore)
                    self.needsDashboardRefreshOnActivation = false
                }
                self.lastKnownChangeToken = measured.result.token
                self.configureObservabilityIfNeeded(for: db)
                self.captureLaunchMetric("db_open_ms", dbOpenMs)
                self.captureLaunchMetric("initial_query_ms", measured.elapsedMs)
                self.setDatabaseLifecycle(
                    manager: isFreshOpen ? db : self._databaseManager, error: isFreshOpen ? nil : self._dbInitError, isLoading: false
                )
                if let snapshot = measured.result.snapshot, let prepared = measured.result.prepared {
                    self.applyLoadedSnapshot(snapshot, prepared: prepared)
                }
                self.bumpReviewAndClips()
                self.recordColdLaunchTTIIfNeeded()
                if let err = measured.result.readError { self.showNotice("读取本地数据失败：\(err)", kind: .error) }
            }
        })
    }

    func showNotice(_ message: String, kind: DSStatusPill.Kind = .info) { toastStore.showNotice(message, kind: kind) }
    func dismissNotice() { toastStore.dismissNotice() }

    func refreshFromDatabase(force: Bool, warmResume: (startUptime: TimeInterval, awaySec: Double)? = nil) {
        guard let db = _databaseManager else {
            if force, _dbInitError != nil { retryDatabaseInitialization() }
            return
        }
        guard !force else {
            runStrongRefresh(db: db, fetchDashboardNow: true, alwaysBumpClips: true, errorPrefix: "同步本地数据失败")
            return
        }
        guard !isStrongRefreshInFlight, tasks[.foreground] == nil else {
            emitWarmResume(warmResume, dbChanged: false)
            return
        }
        let expectedGen = refreshGeneration
        let previousToken = lastKnownChangeToken
        let forcedSkill = forcedDashboardSkill
        let shouldFetchDashboardNow = (_selectedTab == .dashboard)

        tasks[.foreground] = Task { @MainActor [weak self] in
            defer { self?.tasks[.foreground] = nil }
            guard let outcome: (changed: Bool, fetch: RefreshFetchOutcome) = try? await db.performAsync(qos: .utility, { db in
                let token = db.databaseChangeToken()
                guard token != previousToken else { return (false, (token, nil, nil, nil)) }
                let fetch = shouldFetchDashboardNow ? Self.fetchDashboardBundle(from: db, forcedSkill: forcedSkill) : (token, nil, nil, nil)
                return (true, fetch)
            }), let self, !Task.isCancelled else { return }

            guard outcome.changed, self.refreshGeneration == expectedGen else {
                self.emitWarmResume(warmResume, dbChanged: false, async: false)
                return
            }
            self.lastKnownChangeToken = outcome.fetch.token
            self.applyDashboardOutcome(outcome.fetch, shouldFetchDashboardNow: shouldFetchDashboardNow, db: db)
            self.bumpReviewAndClips()
            self.emitWarmResume(warmResume, dbChanged: true)
            if let err = outcome.fetch.readError { self.showNotice("同步本地数据失败：\(err)", kind: .error) }
        }
    }

    private func runStrongRefresh(db: DatabaseManager, fetchDashboardNow: Bool, alwaysBumpClips: Bool, errorPrefix: String) {
        refreshGeneration &+= 1
        let generation = refreshGeneration
        let forcedSkill = forcedDashboardSkill
        isStrongRefreshInFlight = true
        if fetchDashboardNow { needsDashboardRefreshOnActivation = false }
        replaceTask(.foreground, with: nil)
        replaceTask(.tokenSync, with: nil)

        replaceTask(.refresh, with: Task { @MainActor [weak self] in
            defer { if let self, self.refreshGeneration == generation { self.isStrongRefreshInFlight = false } }
            guard let outcome = try? await db.performAsync(qos: .userInitiated, { db -> RefreshFetchOutcome in
                if fetchDashboardNow { return Self.fetchDashboardBundle(from: db, forcedSkill: forcedSkill) }
                return (db.databaseChangeToken(), nil, nil, nil)
            }), let self, !Task.isCancelled, self.refreshGeneration == generation else { return }

            self.isStrongRefreshInFlight = false
            let hadExternalBump = !alwaysBumpClips && Self.hasExternalDataVersionBump(from: self.lastKnownChangeToken, to: outcome.token)
            self.lastKnownChangeToken = outcome.token
            self.applyDashboardOutcome(outcome, shouldFetchDashboardNow: fetchDashboardNow, db: db)
            self.bumpReviewAndClips(bumpClips: alwaysBumpClips || hadExternalBump)
            if let err = outcome.readError { self.showNotice("\(errorPrefix)：\(err)", kind: .error) }
        })
    }

    public func handleAppDidBecomeActive() {
        let now = ProcessInfo.processInfo.systemUptime
        if activeTabResumedUptime == nil { activeTabResumedUptime = now }
        ObservabilityLifecycleBridge.shared.notifyDidBecomeActive()

        let warmResume: (startUptime: TimeInterval, awaySec: Double)? = lastResignActiveUptime.flatMap { awayStart in
            lastResignActiveUptime = nil
            let awaySec = now - awayStart
            return awaySec >= 2.0 ? (now, awaySec) : nil
        }
        recordUI(.windowFocus, entityType: "window", entityId: "main", meta: ["state": "become_active", "tab": _selectedTab.rawValue])

        guard _databaseManager != nil else {
            if _dbInitError == nil && !_isDatabaseLoading { retryDatabaseInitialization() }
            return
        }
        if (now - lastForegroundCheckUptime) < 0.15 {
            emitWarmResume(warmResume, dbChanged: false, async: false)
            return
        }
        lastForegroundCheckUptime = now
        refreshFromDatabase(force: false, warmResume: warmResume)
    }

    func refreshActiveSurface() {
        if _dbInitError != nil { retryDatabaseInitialization() }
        else if _selectedTab == .practice { webController.reload() }
        else { refreshFromDatabase(force: true) }
    }

    // MARK: - Scoped Domain Mutation Notifiers

    func notifyDomainMutated(affectsDashboard: Bool) {
        guard let db = _databaseManager else { return }
        if affectsDashboard && _selectedTab == .dashboard {
            refreshDashboardSnapshotOnly(using: db)
        } else {
            if affectsDashboard { needsDashboardRefreshOnActivation = true }
            syncChangeTokenSilently(using: db)
        }
    }

    func notifyExternalClipSaved() {
        clipsStore.bump(publishImmediately: _selectedTab == .clips)
        if let db = _databaseManager { syncChangeTokenSilently(using: db) }
    }

    func notifyCaptureSaved(skill: Skill, fingerprint: String?) {
        recordRuntimePerfCheckpoint("capture_complete", bypassCooldown: false)
        guard let db = _databaseManager else { return }
        runStrongRefresh(db: db, fetchDashboardNow: _selectedTab == .dashboard, alwaysBumpClips: false, errorPrefix: "更新视图数据失败")
    }

    private func refreshDashboardSnapshotOnly(using db: DatabaseManager) {
        needsDashboardRefreshOnActivation = false
        dashboardRefreshGeneration &+= 1
        let gen = dashboardRefreshGeneration
        let expectedRefreshGen = refreshGeneration
        let forcedSkill = forcedDashboardSkill
        let qos: DispatchQoS.QoSClass = (_selectedTab == .dashboard) ? .userInitiated : .utility

        replaceTask(.dashboard, with: Task { @MainActor [weak self] in
            guard let outcome = try? await db.performAsync(qos: qos, { Self.fetchDashboardBundle(from: $0, forcedSkill: forcedSkill) }),
                  let self, !Task.isCancelled, self.dashboardRefreshGeneration == gen, self.refreshGeneration == expectedRefreshGen
            else { return }
            self.adoptLocalWriteChangeToken(outcome.token)
            if let snapshot = outcome.snapshot, let prepared = outcome.prepared { self.applyLoadedSnapshot(snapshot, prepared: prepared) }
            else if let err = outcome.readError { self.showNotice("刷新总览数据失败：\(err)", kind: .error) }
        })
    }

    private func syncChangeTokenSilently(using db: DatabaseManager) {
        let expectedRefreshGen = refreshGeneration
        replaceTask(.tokenSync, with: Task { @MainActor [weak self] in
            guard let token = try? await db.performAsync(qos: .utility, { $0.databaseChangeToken() }),
                  let self, !Task.isCancelled, self.refreshGeneration == expectedRefreshGen
            else { return }
            self.adoptLocalWriteChangeToken(token)
        })
    }

    private func adoptLocalWriteChangeToken(_ newToken: String) {
        if lastKnownChangeToken.isEmpty || !Self.hasExternalDataVersionBump(from: lastKnownChangeToken, to: newToken) {
            lastKnownChangeToken = newToken
        }
    }

    private static func hasExternalDataVersionBump(from oldToken: String, to newToken: String) -> Bool {
        guard !oldToken.isEmpty else { return false }
        func prefix(_ t: String) -> String? {
            let v = t.split(separator: "|", maxSplits: 1, omittingEmptySubsequences: false).first.map(String.init)
            return v.flatMap { ($0.hasPrefix("dv:") && !$0.hasPrefix("dv:err:")) ? $0 : nil }
        }
        guard let oldDV = prefix(oldToken), let newDV = prefix(newToken) else { return true }
        return oldDV != newDV
    }

    // MARK: - Dashboard Wiring

    private static func performResult<T: Sendable>(
        _ db: DatabaseManager, qos: DispatchQoS.QoSClass, _ body: @escaping @Sendable (DatabaseManager) throws -> T
    ) async -> Result<T, Error> {
        do { return .success(try await db.performAsync(qos: qos, body)) }
        catch { return .failure(error) }
    }

    public func handleTogglePlanTask(_ task: PlanTask) {
        guard let db = _databaseManager else {
            showNotice("本地数据库尚未就绪。", kind: .error)
            return
        }
        let taskId = task.id
        let currentUIDone = dashboardStore.latestSnapshot.activePlan?.tasks.first(where: { $0.id == taskId })?.isDone ?? task.isDone
        if planTaskCommittedDone[taskId] == nil { planTaskCommittedDone[taskId] = currentUIDone }
        let nextDone = !currentUIDone
        planTaskDesiredDone[taskId] = nextDone
        applyPlanTaskDoneState(taskId: taskId, isDone: nextDone)
        guard planTaskToggleTasks[taskId] == nil else { return }

        planTaskToggleTasks[taskId] = Task { @MainActor [weak self] in
            guard let self else { return }
            defer {
                self.planTaskToggleTasks[taskId] = nil
                self.planTaskDesiredDone[taskId] = nil
                self.planTaskCommittedDone[taskId] = nil
            }
            while !Task.isCancelled {
                guard let targetDone = self.planTaskDesiredDone[taskId], self.planTaskCommittedDone[taskId] != targetDone else { break }
                let writeResult = await Self.performResult(db, qos: .userInitiated) { db in
                    try db.togglePlanTask(taskId: taskId, isDone: targetDone)
                    return db.databaseChangeToken()
                }
                guard !Task.isCancelled else { break }

                switch writeResult {
                case .success(let token):
                    self.planTaskCommittedDone[taskId] = targetDone
                    self.adoptLocalWriteChangeToken(token)
                    self.recordUI(
                        .planTaskClick, entityType: "plan_task", entityId: "\(taskId)",
                        meta: ["action": "toggle", "task_id": "\(taskId)", "skill": task.skill, "is_done": targetDone ? "1" : "0"]
                    )
                    if self.planTaskDesiredDone[taskId] == targetDone {
                        self.applyPlanTaskDoneState(taskId: taskId, isDone: targetDone)
                        return
                    }
                case .failure(let error):
                    self.applyPlanTaskDoneState(taskId: taskId, isDone: self.planTaskCommittedDone[taskId] ?? !targetDone)
                    self.showNotice("更新计划任务失败：\(error.localizedDescription)", kind: .error)
                    return
                }
            }
        }
    }

    private func applyPlanTaskDoneState(taskId: Int64, isDone: Bool) {
        dashboardStore.apply(
            snapshot: Self.applyingPlanTaskOverrides([taskId: isDone], to: dashboardStore.latestSnapshot),
            publishImmediately: _selectedTab == .dashboard
        )
    }

    private static func applyingPlanTaskOverrides(_ overrides: [Int64: Bool], to snapshot: DashboardSnapshot) -> DashboardSnapshot {
        guard !overrides.isEmpty, let plan = snapshot.activePlan else { return snapshot }
        var didChange = false
        let updatedTasks = plan.tasks.map { item -> PlanTask in
            guard let desired = overrides[item.id], item.isDone != desired else { return item }
            didChange = true
            return PlanTask(
                id: item.id, planId: item.planId, sortOrder: item.sortOrder, skill: item.skill, title: item.title,
                targetPath: item.targetPath, isDone: desired, doneAt: desired ? (item.doneAt ?? DateFormatting.todayISODate()) : nil
            )
        }
        guard didChange else { return snapshot }
        return snapshot.replacing(activePlan: .some(StudyPlan(
            id: plan.id, isActive: plan.isActive, speakingFocusJson: plan.speakingFocusJson,
            createdAt: plan.createdAt, tasks: updatedTasks
        )))
    }

    private func cancelPendingPlanNavigation() {
        planNavigationGeneration &+= 1
        replaceTask(.planNav, with: nil)
    }

    func openSkillReviewDrilldown(skill: Skill, errorCode: String?) {
        cancelPendingPlanNavigation()
        var meta = ["action": "drill_down", "skill": skill.rawValue]
        if let errorCode { meta["error_code"] = errorCode }
        recordUI(
            .planTaskClick, entityType: "dashboard_drilldown",
            entityId: errorCode.map { "\(skill.rawValue):\($0)" } ?? skill.rawValue, meta: meta
        )
        applyReviewTargetNavigation(skill: skill, errorFilter: errorCode)
        selectedTab = .review
    }

    private func applyReviewTargetNavigation(
        skill: Skill, errorFilter: String?, recordId: Int64? = nil, part: Int? = nil, explicit: Bool = false, emit: Bool = false
    ) {
        reviewStore.updateNavigation(
            segment: ReviewSegment(rawValue: skill.rawValue) ?? .listening,
            listeningErrorFilter: skill == .listening ? .some(errorFilter) : nil,
            readingErrorFilter: skill == .reading ? .some(errorFilter) : nil,
            targetRecordId: recordId, preferredPart: part, hasExplicitTarget: explicit, emitNavigationRequest: emit
        )
    }

    public func handleNavigateTaskTarget(_ rawPath: String) {
        let recordNav: (String, String?, Bool) -> Void = { [weak self] kind, skill, found in
            guard let self else { return }
            var meta = ["action": "navigate", "target_path": rawPath, "target_kind": kind, "resolved_found": found ? "1" : "0"]
            if let skill { meta["skill"] = skill }
            self.recordUI(.planTaskClick, entityType: "plan_task", entityId: rawPath, meta: meta)
        }
        switch KoolearnWebController.parsePlanTaskTarget(rawPath) {
        case .none: return
        case .clips:
            cancelPendingPlanNavigation()
            recordNav("clips", nil, true)
            selectedTab = .clips
            refreshFromDatabase(force: false)
        case .practice(let target):
            cancelPendingPlanNavigation()
            recordNav("practice", target.skill?.rawValue ?? "", true)
            selectedTab = .practice
            webController.loadPracticeTarget(target)
        case .review(let target):
            cancelPendingPlanNavigation()
            guard let db = _databaseManager else {
                recordNav("review", target.skill.rawValue, false)
                applyReviewTargetNavigation(skill: target.skill, errorFilter: target.errorCode, part: target.part, emit: true)
                selectedTab = .review
                showNotice("本地数据库尚未就绪，已切至「复盘·\(target.skill.displayName)」。", kind: .error)
                return
            }
            let gen = planNavigationGeneration
            applyReviewTargetNavigation(skill: target.skill, errorFilter: target.errorCode, part: target.part)
            selectedTab = .review

            replaceTask(.planNav, with: Task { @MainActor [weak self] in
                let result = await Self.performResult(db, qos: .userInitiated) { try $0.resolvePlanReviewTarget(target) }
                guard let self, !Task.isCancelled, self.planNavigationGeneration == gen, self.selectedTab == .review else { return }
                self.tasks[.planNav] = nil
                switch result {
                case .success(let resolved):
                    recordNav("review", target.skill.rawValue, resolved.found)
                    self.applyReviewTargetNavigation(
                        skill: target.skill, errorFilter: resolved.errorFilter, recordId: resolved.recordId,
                        part: resolved.preferredPart, explicit: resolved.found && resolved.recordId != nil, emit: true
                    )
                    if !resolved.found { self.showNotice("未找到对应复盘记录，已切至「复盘·\(target.skill.displayName)」。", kind: .info) }
                case .failure(let error):
                    recordNav("review", target.skill.rawValue, false)
                    self.applyReviewTargetNavigation(skill: target.skill, errorFilter: target.errorCode, part: target.part, emit: true)
                    self.showNotice("定位复盘记录失败：\(error.localizedDescription)", kind: .error)
                }
            })
        }
    }

    // MARK: - Snapshot Construction Helpers

    nonisolated private static func applyingDashboardSkillOverride(
        _ forcedSkill: Skill?, to snapshot: DashboardSnapshot
    ) -> DashboardSnapshot {
        guard let forcedSkill else { return snapshot }
        let d = snapshot.diagnostics
        return snapshot.replacing(diagnostics: DashboardDiagnostics(
            weakestSkill: forcedSkill, listeningErrors: d.listeningErrors, listeningParts: d.listeningParts,
            readingErrors: d.readingErrors, readingPassages: d.readingPassages,
            writingCriteria: d.writingCriteria, writingTasks: d.writingTasks,
            speakingCriteria: d.speakingCriteria, recentSpeaking: d.recentSpeaking
        ))
    }

    private static func emptySnapshot() -> DashboardSnapshot {
        let config = TargetConfig()
        return DashboardSnapshot(
            config: config, countdownDays: config.countdownDays(),
            overallResult: DashboardOverallResult(overall: nil, skills: .init(listening: nil, reading: nil, writing: nil, speaking: nil)),
            trendPoints: [], listeningErrorBreakdown: [],
            listeningPartAccuracies: (1...4).map { .init(part: $0, label: "P\($0)", correctCount: 0, totalCount: 0, accuracyPercent: 0) },
            activePlan: nil, pendingCaptureCount: 0
        )
    }
}

private extension DashboardSnapshot {
    nonisolated func replacing(activePlan: StudyPlan?? = nil, diagnostics: DashboardDiagnostics? = nil) -> DashboardSnapshot {
        DashboardSnapshot(
            config: config, countdownDays: countdownDays, overallResult: overallResult, trendPoints: trendPoints,
            listeningErrorBreakdown: listeningErrorBreakdown, listeningPartAccuracies: listeningPartAccuracies,
            activePlan: activePlan ?? self.activePlan, pendingCaptureCount: pendingCaptureCount,
            diagnostics: diagnostics ?? self.diagnostics
        )
    }
}
