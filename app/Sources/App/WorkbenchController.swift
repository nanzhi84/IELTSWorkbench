import AppKit
import Combine
import Darwin
import Foundation
import IELTSData
import IELTSViews
import IELTSWeb
import SwiftUI

@MainActor
enum WorkbenchLaunchClock {
    private(set) static var mainEntryUptimeNs: UInt64?
    private(set) static var preMainMs: Double?
    private(set) static var didFinishLaunchingMs: Double?

    static func markMainEntryIfNeeded() {
        guard mainEntryUptimeNs == nil else { return }
        mainEntryUptimeNs = ObsLaunchClock.markMainEntryIfNeeded()
        preMainMs = ObsLaunchClock.processAgeAtMainMs ?? RuntimePerfSampler.elapsedSinceProcessStartMs()
    }

    static func markDidFinishLaunchingIfNeeded() {
        markMainEntryIfNeeded()
        guard didFinishLaunchingMs == nil else { return }
        didFinishLaunchingMs = ObsLaunchClock.elapsedSinceMainEntryMs()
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
        if publishImmediately { flushIfNeeded() }
    }

    func flushIfNeeded() {
        guard published != latest else { return }
        objectWillChange.send()
        published = latest
    }
}

private struct DeferredRefreshCounter {
    private(set) var published = 0
    private(set) var latest = 0

    mutating func bump(publishImmediately: Bool, notify: () -> Void) {
        latest &+= 1
        if publishImmediately { flushIfNeeded(notify: notify) }
    }

    mutating func flushIfNeeded(notify: () -> Void) {
        guard published != latest else { return }
        notify()
        published = latest
    }

    mutating func consumeLatest() { published = latest }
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
        guard emitNavigationRequest || selectedSegment != segment || listeningErrorFilter != resolvedListening
            || readingErrorFilter != resolvedReading || refresh.published != refresh.latest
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
        refresh.consumeLatest()
    }
}

@MainActor
final class WorkbenchClipsStore: ObservableObject {
    var refreshVersion: Int { refresh.published }
    private var refresh = DeferredRefreshCounter()
    func bump(publishImmediately: Bool) { refresh.bump(publishImmediately: publishImmediately) { objectWillChange.send() } }
    func flushIfNeeded() { refresh.flushIfNeeded { objectWillChange.send() } }
}

@MainActor
public final class WorkbenchController: ObservableObject {
    private enum TaskSlot: Hashable { case dbInit, refresh, foreground, dashboard, tokenSync, planNav, rawPrune }

    private struct RefreshFetchOutcome: Sendable {
        let token: String
        let payload: (snapshot: DashboardSnapshot, prepared: DashboardPreparedModel)?
        let preparedBuildMs: Double
        let readError: String?

        init(
            token: String,
            payload: (DashboardSnapshot, DashboardPreparedModel)? = nil,
            preparedBuildMs: Double = 0,
            readError: String? = nil
        ) {
            self.token = token
            self.payload = payload
            self.preparedBuildMs = preparedBuildMs
            self.readError = readError
        }
    }

    private final class HangContextBox: @unchecked Sendable {
        private let lock = NSLock()
        private var tab: String
        private var segment: String

        init(tab: String, segment: String) {
            self.tab = tab
            self.segment = segment
        }

        func update(tab: String? = nil, segment: String? = nil) {
            lock.withLock {
                if let tab { self.tab = tab }
                if let segment { self.segment = segment }
            }
        }

        func snapshot() -> [String: String] {
            lock.withLock {
                ["tab": tab, "segment": segment]
            }
        }
    }

    private final class TerminationSnapshotBox: @unchecked Sendable {
        struct Snapshot {
            let recorder: ObservabilityRecorder?
            let db: DatabaseManager?
            let dbPath: String
            let isBatch: Bool
            let endState: SessionEndStateBox
        }

        private let lock = NSLock()
        private var stored: Snapshot?

        func store(_ snapshot: Snapshot) {
            lock.withLock { stored = snapshot }
        }

        func load() -> Snapshot? {
            lock.withLock { stored }
        }
    }

    private final class SessionEndStateBox: @unchecked Sendable {
        private let lock = NSLock()
        private var hasEnded = false

        func claimOnce() -> Bool {
            lock.withLock {
                guard !hasEnded else { return false }
                hasEnded = true
                return true
            }
        }
    }

    private struct EnvReader {
        let env: [String: String]
        func text(_ key: String, lowercased: Bool = true) -> String? {
            guard let raw = env[key]?.trimmingCharacters(in: .whitespacesAndNewlines), !raw.isEmpty else { return nil }
            return lowercased ? raw.lowercased() : raw
        }
        func flag(_ key: String) -> Bool { text(key).map { $0 == "1" || $0 == "true" || $0 == "yes" } ?? false }
    }

    private(set) var databaseManager: DatabaseManager?
    private(set) var dbInitError: String?
    private(set) var isDatabaseLoading = false
    private var _selectedTab: SidebarTab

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
            hangContextBox.update(tab: newValue.rawValue)

            recordUI(
                .tabSwitch, entityType: "tab", entityId: newValue.rawValue, durationMs: prevDurationMs,
                meta: ["from": previousTab.rawValue, "to": newValue.rawValue, "prev_duration_ms": "\(prevDurationMs)"]
            )
            recordRuntimePerfCheckpoint("tab_switch", bypassCooldown: false)
        }
    }

    public private(set) var observabilityRecorder: ObservabilityRecorder?
    var onObservabilityRecorderReady: ((ObservabilityRecorder) -> Void)?

    let toastStore = WorkbenchToastStore()
    let captureBadgeStore = WorkbenchValueStore<Int>(0)
    let diagnosticsSheetStore = WorkbenchValueStore<Bool>(false)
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
    let isObsSmokeMode: Bool

    var isCaptureBatchMode: Bool { captureOutputDir != nil }
    var selectedReviewSegment: ReviewSegment {
        get { reviewStore.selectedSegment }
        set {
            reviewStore.setSelectedSegment(newValue)
            hangContextBox.update(segment: newValue.rawValue)
        }
    }

    func updateHangReviewSegment(_ segment: ReviewSegment) {
        hangContextBox.update(segment: segment.rawValue)
    }

    nonisolated func currentHangContextMeta() -> [String: String] {
        hangContextBox.snapshot()
    }

    private let forcedDashboardSkill: Skill?
    private var lastKnownChangeToken = ""
    private var refreshGeneration: UInt64 = 0
    private var dashboardRefreshGeneration: UInt64 = 0
    private var planNavigationGeneration: UInt64 = 0
    private var needsDashboardRefreshOnActivation = false
    private var isStrongRefreshInFlight = false
    private var lastForegroundCheckUptime: TimeInterval?
    private var planTaskToggleTasks: [Int64: Task<Void, Never>] = [:]
    private var planTaskDesiredDone: [Int64: Bool] = [:]
    private var planTaskCommittedDone: [Int64: Bool] = [:]
    private var tasks: [TaskSlot: Task<Void, Never>] = [:]
    private var memoryPressureSource: DispatchSourceMemoryPressure?
    private let hangContextBox: HangContextBox
    private let sessionEndState = SessionEndStateBox()
    private let terminationSnapshotBox = TerminationSnapshotBox()

    private let launchSignposter = ObsSignposter(category: "Launch")
    private var capturedLaunchMetrics: [String: Double] = [:]
    private var recordedLaunchMetricNames: Set<String> = []
    private var hasFirstFrameRendered = false
    private var hasInitialQueryCompleted = false
    private var hasRecordedColdLaunchTTI = false
    private var hasScheduledRawCapturePrune = false
    private var hasScheduledObsSmokeExit = false
    private var hasPreparedForTermination = false
    private var pendingEarlyWindowFocusEvents: [ObsUIEventDraft] = []
    private var pendingEarlyErrorEvents: [(draft: ObsUIEventDraft, recent: ObsRecentErrorEvent)] = []
    private var fallbackRecentErrors: [ObsRecentErrorEvent] = []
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
        let entryUptime = ProcessInfo.processInfo.systemUptime
        if let ms = WorkbenchLaunchClock.preMainMs { self.capturedLaunchMetrics[ObsPerfMetricName.preMainMs] = ms }
        if let ms = WorkbenchLaunchClock.didFinishLaunchingMs { self.capturedLaunchMetrics["did_finish_launching_ms"] = ms }
        self.activeTabResumedUptime = (NSApp?.isActive ?? true) ? entryUptime : nil

        let resolvedPath = databaseManager?.databasePath ?? DatabaseManager.resolveDatabasePath(environment: environment)
        self.databasePath = resolvedPath
        self.databaseManager = databaseManager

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
        self.isObsSmokeMode = env.flag("IELTS_OBS_SMOKE")
        let parsedDashboardSkill = env.text("IELTS_DASHBOARD_SKILL").flatMap(Skill.init)
        self.forcedDashboardSkill = parsedDashboardSkill

        let previewDraft: CaptureDraft? = env.text("IELTS_PREVIEW_CAPTURE_FIXTURE", lowercased: false).flatMap { path in
            (try? Data(contentsOf: URL(fileURLWithPath: (path as NSString).expandingTildeInPath)))
                .flatMap { try? KoolearnCaptureParser.parse(payloadData: $0) }
        }
        let resolvedInitialTab: SidebarTab = if previewDraft != nil || env.flag("IELTS_PREVIEW_CLIP_POPOVER") { .practice }
            else if let rawTab = env.text("IELTS_INITIAL_TAB") { SidebarTab(rawValue: rawTab) ?? .dashboard }
            else { self.initialClipsSprint ? .clips : .dashboard }
        let resolvedInitialSegment = env.text("IELTS_INITIAL_REVIEW").flatMap(ReviewSegment.init) ?? .listening
        self._selectedTab = resolvedInitialTab
        self.hangContextBox = HangContextBox(tab: resolvedInitialTab.rawValue, segment: resolvedInitialSegment.rawValue)
        resolvedWeb.isPracticeSurfaceVisible = (resolvedInitialTab == .practice)

        self.dashboardStore = WorkbenchDashboardStore(
            snapshot: Self.applyingDashboardSkillOverride(parsedDashboardSkill, to: Self.emptySnapshot())
        )
        self.reviewStore = WorkbenchReviewStore(selectedSegment: resolvedInitialSegment)
        self.practiceStore = WorkbenchValueStore<CaptureDraft?>(previewDraft)

        let pressureSource = DispatchSource.makeMemoryPressureSource(eventMask: [.warning, .critical], queue: .main)
        pressureSource.setEventHandler { [weak self] in self?.handleMemoryPressure() }
        pressureSource.resume()
        self.memoryPressureSource = pressureSource

        if let injectedDB = databaseManager { configureObservabilityIfNeeded(for: injectedDB) }
        else { self.isDatabaseLoading = true }
        startInitialDatabaseLoad(existingDB: databaseManager)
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

    private nonisolated static func currentPhysFootprintBytes() -> UInt64 {
        var vmInfo = task_vm_info_data_t()
        var vmCount = mach_msg_type_number_t(MemoryLayout<task_vm_info_data_t>.stride / MemoryLayout<integer_t>.stride)
        let ok = withUnsafeMutablePointer(to: &vmInfo) {
            $0.withMemoryRebound(to: integer_t.self, capacity: Int(vmCount)) {
                task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), $0, &vmCount)
            }
        } == KERN_SUCCESS
        return ok ? UInt64(vmInfo.phys_footprint) : 0
    }

    public func handleMemoryPressure() {
        let flags = memoryPressureSource?.data ?? []
        let severity: String = if flags.contains(.critical) { "critical" }
            else if flags.contains(.warning) { "warning" }
            else { "manual" }
        let beforeBytes = Self.currentPhysFootprintBytes()
        webController.handleMemoryPressure()
        AttachmentStore.purgeAllMemoryCaches()
        databaseManager?.invalidateReadCache()
        let purgeReport = ViewsMemoryCacheRegistry.shared.purgeAll()
        let afterBytes = Self.currentPhysFootprintBytes()
        let reclaimedBytes = beforeBytes >= afterBytes ? (beforeBytes - afterBytes) : 0
        let durationMsRounded = Int(purgeReport.durationMs.rounded())
        ObsLog.performance.warning(
            "Memory pressure (\(severity, privacy: .public)): purged \(purgeReport.handlerCount) caches + \(purgeReport.mainActorEvictionCount) evictions in \(String(format: "%.2f", purgeReport.durationMs), privacy: .public)ms, footprint \(beforeBytes)->\(afterBytes) (reclaimed \(reclaimedBytes)B)"
        )
        recordUI(
            .memoryPurge, entityType: "memory", entityId: severity, durationMs: durationMsRounded,
            meta: [
                "severity": severity,
                "handler_count": "\(purgeReport.handlerCount)",
                "eviction_count": "\(purgeReport.mainActorEvictionCount)",
                "duration_ms": String(format: "%.2f", purgeReport.durationMs),
                "before_bytes": "\(beforeBytes)",
                "after_bytes": "\(afterBytes)",
                "reclaimed_bytes": "\(reclaimedBytes)",
            ]
        )
        if !isCaptureBatchMode {
            observabilityRecorder?.recordPerfSample(
                kind: .memory, metricName: ObsPerfMetricName.purgeReclaimedBytes,
                value: Double(reclaimedBytes), unit: "bytes",
                meta: [
                    "severity": severity,
                    "handler_count": "\(purgeReport.handlerCount)",
                    "eviction_count": "\(purgeReport.mainActorEvictionCount)",
                    "duration_ms": String(format: "%.2f", purgeReport.durationMs),
                ]
            )
        }
        recordRuntimePerfCheckpoint("memory_pressure", bypassCooldown: true)
    }

    public func handleWindowVisibilityChanged(isVisible: Bool) {
        webController.setWindowVisibility(isVisible: isVisible)
        let now = ProcessInfo.processInfo.systemUptime
        if isVisible { if (NSApp?.isActive ?? true) && activeTabResumedUptime == nil { activeTabResumedUptime = now } }
        else { pauseActiveTabTimer(now: now) }
        ObservabilityLifecycleBridge.shared.notifyWindowVisibilityChanged(isVisible: isVisible)
        recordUI(.windowFocus, entityType: "window", entityId: "main", meta: ["state": isVisible ? "visible" : "hidden", "tab": _selectedTab.rawValue])
    }

    public func handleAppWillResignActive() {
        let now = ProcessInfo.processInfo.systemUptime
        lastResignActiveUptime = now
        pauseActiveTabTimer(now: now)
        ObservabilityLifecycleBridge.shared.notifyWillResignActive()
        guard !isCaptureBatchMode else { return }
        recordUI(.windowFocus, entityType: "window", entityId: "main", meta: ["state": "resign_active", "tab": _selectedTab.rawValue])
        guard let recorder = observabilityRecorder else { return }
        recordRuntimePerfCheckpoint("app_resign_active", bypassCooldown: false)
        Task.detached(priority: .utility) { [weak recorder] in _ = await recorder?.flushNow() }
    }

    private func elapsedMs(since startUptime: TimeInterval) -> Double {
        max(0, (ProcessInfo.processInfo.systemUptime - startUptime) * 1000.0)
    }

    public func notifyDidFinishLaunching() {
        WorkbenchLaunchClock.markDidFinishLaunchingIfNeeded()
        captureLaunchMetric("did_finish_launching_ms", WorkbenchLaunchClock.didFinishLaunchingMs)
    }

    public func notifyFirstFrameRendered() {
        hasFirstFrameRendered = true
        let monotonicMs = ObsLaunchClock.elapsedSinceMainEntryMs()
        let resolvedFirstFrameMs = max(monotonicMs, WorkbenchLaunchClock.didFinishLaunchingMs ?? 0)
        captureLaunchMetric(ObsPerfMetricName.firstFrameMs, resolvedFirstFrameMs)
        recordColdLaunchTTIIfNeeded()
    }

    public func prepareForTerminationOnMainActor() {
        guard !hasPreparedForTermination else { return }
        hasPreparedForTermination = true
        let now = ProcessInfo.processInfo.systemUptime
        pauseActiveTabTimer(now: now)
        let lastDwellMs = Int(max(0, activeTabAccumulatedSec * 1000.0).rounded())
        activeTabAccumulatedSec = 0
        recordUI(
            .tabSwitch, entityType: "tab", entityId: _selectedTab.rawValue, durationMs: lastDwellMs,
            meta: [
                "from": _selectedTab.rawValue,
                "to": "app_terminate",
                "last_tab": _selectedTab.rawValue,
                "dwell_ms": "\(lastDwellMs)",
                "prev_duration_ms": "\(lastDwellMs)",
                "reason": "app_terminate",
            ]
        )
        ObservabilityLifecycleBridge.shared.notifyWillTerminate()
        terminationSnapshotBox.store(TerminationSnapshotBox.Snapshot(
            recorder: observabilityRecorder,
            db: databaseManager,
            dbPath: databasePath,
            isBatch: isCaptureBatchMode,
            endState: sessionEndState
        ))
    }

    public nonisolated func collectTerminationPerfSamplesAndFlush() async {
        let state: TerminationSnapshotBox.Snapshot
        if let snap = terminationSnapshotBox.load() {
            state = snap
        } else {
            state = await MainActor.run {
                TerminationSnapshotBox.Snapshot(
                    recorder: self.observabilityRecorder,
                    db: self.databaseManager,
                    dbPath: self.databasePath,
                    isBatch: self.isCaptureBatchMode,
                    endState: self.sessionEndState
                )
            }
        }
        guard !state.isBatch, let recorder = state.recorder else { return }
        await recorder.recordSelfHealthIfNeeded()
        recorder.recordPerfSamples(
            Self.collectRuntimePerfDrafts(checkpoint: "app_terminate", sessionId: recorder.sessionId, databasePath: state.dbPath)
        )
        _ = await recorder.flushNow()
        if let db = state.db, state.endState.claimOnce() {
            do {
                try db.recordSessionEnd(sessionId: recorder.sessionId)
            } catch {
                let detail = ObsSanitizer.sanitizeText(error.localizedDescription, maxLength: 256)
                ObsLog.lifecycle.error("Failed to record obs_sessions end: \(detail, privacy: .public)")
            }
        }
    }

    public func recordSessionEndSynchronouslyIfNeeded() {
        guard !isCaptureBatchMode, let recorder = observabilityRecorder, let db = databaseManager else { return }
        guard sessionEndState.claimOnce() else { return }
        do {
            try db.recordSessionEnd(sessionId: recorder.sessionId)
        } catch {
            let detail = ObsSanitizer.sanitizeText(error.localizedDescription, maxLength: 256)
            ObsLog.lifecycle.error("Synchronous obs_sessions end failed: \(detail, privacy: .public)")
        }
    }

    static func appBuildMetadata() -> (appVersion: String?, buildVersion: String?, gitSha: String?, osVersion: String) {
        let info = Bundle.main.infoDictionary
        let appVersion = (info?["CFBundleShortVersionString"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
        let buildVersion = (info?["CFBundleVersion"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
        let gitSha = (info?["IELTSGitSHA"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
        return (
            appVersion: (appVersion?.isEmpty == false) ? appVersion : nil,
            buildVersion: (buildVersion?.isEmpty == false) ? buildVersion : nil,
            gitSha: (gitSha?.isEmpty == false) ? gitSha : nil,
            osVersion: ProcessInfo.processInfo.operatingSystemVersionString
        )
    }

    func recentDiagnosticErrors(limit: Int = 20) -> [ObsRecentErrorEvent] {
        let raw = observabilityRecorder?.recentErrorEvents(limit: min(30, limit * 2)) ?? Array(fallbackRecentErrors.suffix(limit).reversed())
        var deduped: [ObsRecentErrorEvent] = []
        deduped.reserveCapacity(min(limit, raw.count))
        for item in raw {
            // ObservabilityRecorder.recordUIEvent(.uiError) appends both a readable summary and a JSON-meta shadow entry.
            if item.message.hasPrefix("{"), let prev = deduped.last, prev.source == item.source {
                continue
            }
            if let prev = deduped.last, prev.source == item.source, prev.message == item.message, prev.code == item.code {
                continue
            }
            deduped.append(item)
            if deduped.count >= limit { break }
        }
        return deduped
    }

    private func recordFallbackError(source: String, code: String?, message: String, ts: String) {
        let entry = ObsRecentErrorEvent(
            ts: ts,
            source: ObsSanitizer.sanitizeText(source, maxLength: 64),
            code: ObsSanitizer.sanitizeOptionalText(code, maxLength: 64),
            message: ObsSanitizer.sanitizeText(message, maxLength: 256)
        )
        fallbackRecentErrors.append(entry)
        if fallbackRecentErrors.count > 20 {
            fallbackRecentErrors.removeFirst(fallbackRecentErrors.count - 20)
        }
    }

    private func recordUI(
        _ type: ObsUIEventType, entityType: String, entityId: String, durationMs: Int? = nil, meta: [String: String]
    ) {
        if let recorder = observabilityRecorder {
            recorder.recordUIEvent(
                type: type, entityType: entityType, entityId: entityId, durationMs: durationMs, meta: meta
            )
            return
        }
        guard !isCaptureBatchMode else { return }
        let nowTS = ObsTimestamp.nowISO8601()
        if type == .windowFocus {
            let draft = ObsUIEventDraft(
                ts: nowTS, rawEventType: type.rawValue, entityType: entityType, entityId: entityId,
                durationMs: durationMs, metaJSON: ObsCompactJSON.encodeDictionary(meta)
            )
            pendingEarlyWindowFocusEvents.append(draft)
            if pendingEarlyWindowFocusEvents.count > 16 {
                pendingEarlyWindowFocusEvents.removeFirst(pendingEarlyWindowFocusEvents.count - 16)
            }
        } else if type == .uiError {
            let message = meta["message"] ?? entityId
            let source = meta["source_module"] ?? meta["source"] ?? entityType
            let code = meta["code"] ?? entityId
            let recent = ObsRecentErrorEvent(
                ts: nowTS,
                source: ObsSanitizer.sanitizeText(source, maxLength: 64),
                code: ObsSanitizer.sanitizeOptionalText(code, maxLength: 64),
                message: ObsSanitizer.sanitizeText(message, maxLength: 256)
            )
            let draft = ObsUIEventDraft(
                ts: nowTS, rawEventType: type.rawValue, entityType: entityType, entityId: entityId,
                durationMs: durationMs, metaJSON: ObsCompactJSON.encodeDictionary(meta)
            )
            pendingEarlyErrorEvents.append((draft, recent))
            if pendingEarlyErrorEvents.count > 20 {
                pendingEarlyErrorEvents.removeFirst(pendingEarlyErrorEvents.count - 20)
            }
            recordFallbackError(source: source, code: code, message: message, ts: nowTS)
        }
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
            pendingEarlyWindowFocusEvents.removeAll(keepingCapacity: false)
            pendingEarlyErrorEvents.removeAll(keepingCapacity: false)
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

        let buildMeta = Self.appBuildMetadata()
        let sessionId = recorder.sessionId
        Task.detached(priority: .utility) {
            do {
                try db.recordSessionStart(
                    sessionId: sessionId,
                    appVersion: buildMeta.appVersion,
                    buildVersion: buildMeta.buildVersion,
                    gitSha: buildMeta.gitSha,
                    osVersion: buildMeta.osVersion
                )
            } catch {
                let detail = ObsSanitizer.sanitizeText(error.localizedDescription, maxLength: 256)
                ObsLog.observability.error("Failed to record obs_sessions start: \(detail, privacy: .public)")
            }
        }

        if !pendingEarlyWindowFocusEvents.isEmpty {
            let buffered = pendingEarlyWindowFocusEvents
            pendingEarlyWindowFocusEvents.removeAll(keepingCapacity: false)
            for draft in buffered { recorder.recordUIEvent(draft) }
        }
        if !pendingEarlyErrorEvents.isEmpty {
            let buffered = pendingEarlyErrorEvents
            pendingEarlyErrorEvents.removeAll(keepingCapacity: false)
            for item in buffered {
                recorder.recordRecentError(
                    source: item.recent.source, code: item.recent.code, message: item.recent.message, ts: item.recent.ts
                )
                recorder.recordUIEvent(item.draft)
            }
        }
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
            if key == ObsPerfMetricName.preMainMs {
                meta["clock_source"] = "wall_clock_proc_starttime"
            } else if key == "db_open_ms" || key == "initial_query_ms" {
                meta["clock_source"] = "monotonic_duration"
            } else {
                meta["clock_source"] = "monotonic_main_entry"
            }
            if key == ObsPerfMetricName.ttiMs {
                meta["initial_tab"] = _selectedTab.rawValue
                if let dbMs = capturedLaunchMetrics["db_open_ms"] { meta["db_open_ms"] = String(format: "%.2f", dbMs) }
                if let qMs = capturedLaunchMetrics["initial_query_ms"] { meta["initial_query_ms"] = String(format: "%.2f", qMs) }
                if let ffMs = capturedLaunchMetrics[ObsPerfMetricName.firstFrameMs] { meta["first_frame_ms"] = String(format: "%.2f", ffMs) }
            }
            recorder.recordPerfSample(kind: .launch, metricName: key, value: value, unit: "ms", meta: meta)
        }
    }

    private func recordColdLaunchTTIIfNeeded() {
        guard !hasRecordedColdLaunchTTI, hasFirstFrameRendered, hasInitialQueryCompleted else { return }
        hasRecordedColdLaunchTTI = true
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            let firstFrameMs = self.capturedLaunchMetrics[ObsPerfMetricName.firstFrameMs] ?? ObsLaunchClock.elapsedSinceMainEntryMs()
            let initialQueryMs = self.capturedLaunchMetrics["initial_query_ms"] ?? 0
            let ttiMs = ObsLaunchClock.computeMonotonicTTIMs(firstFrameMs: firstFrameMs, initialQueryMs: initialQueryMs)
            self.captureLaunchMetric(ObsPerfMetricName.ttiMs, ttiMs)
            self.recordRuntimePerfCheckpoint("launch_tti", bypassCooldown: true)
            self.scheduleStartupRawCapturePruneIfNeeded()
            self.scheduleObsSmokeExitIfNeeded()
        }
    }

    private func scheduleObsSmokeExitIfNeeded() {
        guard isObsSmokeMode, !hasScheduledObsSmokeExit else { return }
        hasScheduledObsSmokeExit = true
        Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: 1_000_000_000)
            guard let self else { return }
            if let recorder = self.observabilityRecorder {
                _ = await recorder.flushNow()
            }
            ObsLog.lifecycle.info("IELTS_OBS_SMOKE completed TTI + flush; terminating cleanly.")
            Self.requestCleanAppTerminationOnRunLoop()
        }
    }

    private static func requestCleanAppTerminationOnRunLoop() {
        let mainRL = CFRunLoopGetMain()
        CFRunLoopPerformBlock(mainRL, CFRunLoopMode.commonModes.rawValue) {
            MainActor.assumeIsolated { NSApp.terminate(nil) }
        }
        CFRunLoopWakeUp(mainRL)
    }

    private func scheduleStartupRawCapturePruneIfNeeded() {
        guard !isCaptureBatchMode, !hasScheduledRawCapturePrune, let db = databaseManager else { return }
        hasScheduledRawCapturePrune = true
        replaceTask(.rawPrune, with: Task.detached(priority: .utility) {
            do {
                let rawRes = try db.pruneOldCleanRawCaptures()
                ObsLog.database.info(
                    "Startup raw capture prune completed: pruned=\(rawRes.pruned_count), reclaimed_bytes=\(rawRes.reclaimed_bytes), preserved=\(rawRes.preserved_anomalous_count), kept_clean=\(rawRes.kept_latest_clean_count)"
                )
            } catch {
                let detail = ObsSanitizer.sanitizeText(error.localizedDescription, maxLength: 256)
                ObsLog.database.error("Startup raw capture prune failed: \(detail, privacy: .public)")
            }
            guard !Task.isCancelled else { return }
            do {
                let obsRes = try db.pruneObservabilityTables()
                ObsLog.observability.info(
                    "Startup observability prune completed: total_deleted=\(obsRes.total_deleted) (ui=\(obsRes.ui_events_deleted), perf=\(obsRes.perf_samples_deleted), audio=\(obsRes.audio_spans_deleted), runs=\(obsRes.capture_runs_deleted))"
                )
            } catch {
                let detail = ObsSanitizer.sanitizeText(error.localizedDescription, maxLength: 256)
                ObsLog.observability.error("Startup observability prune failed: \(detail, privacy: .public)")
            }
            guard !Task.isCancelled else { return }
            do {
                let walRes = try db.checkpointWALPassive()
                ObsLog.database.info(
                    "Startup WAL passive checkpoint completed: busy=\(walRes.busy), frames=\(walRes.checkpointed_frames)/\(walRes.log_frames), wal_bytes=\(walRes.wal_bytes_before)->\(walRes.wal_bytes_after)"
                )
            } catch {
                let detail = ObsSanitizer.sanitizeText(error.localizedDescription, maxLength: 256)
                ObsLog.database.error("Startup WAL passive checkpoint failed: \(detail, privacy: .public)")
            }
        })
    }

    private func recordWarmResumeMetric(startUptime: TimeInterval, awaySec: Double, dbChanged: Bool) {
        guard !isCaptureBatchMode, let recorder = observabilityRecorder else { return }
        recorder.recordPerfSample(
            kind: .launch, metricName: ObsPerfMetricName.warmResumeMs, value: elapsedMs(since: startUptime), unit: "ms",
            meta: ["away_sec": String(format: "%.1f", awaySec), "db_changed": dbChanged ? "1" : "0", "tab": _selectedTab.rawValue]
        )
    }

    private func emitWarmResume(_ wr: (startUptime: TimeInterval, awaySec: Double)?, dbChanged: Bool, async: Bool = true) {
        guard let wr else { return }
        let emit: @MainActor @Sendable () -> Void = { [weak self] in
            self?.recordWarmResumeMetric(startUptime: wr.startUptime, awaySec: wr.awaySec, dbChanged: dbChanged)
        }
        if async { DispatchQueue.main.async(execute: emit) } else { emit() }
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
        drafts += diskEntries.compactMap { name, bytes in
            bytes.map {
                ObsPerfSampleDraft(
                    sessionId: sessionId, ts: snapshot.timestamp, sampleKind: .disk,
                    metricName: name, value: Double($0), unit: "bytes", metaJSON: meta
                )
            }
        }
        return drafts
    }

    private func setDatabaseLifecycle(manager: DatabaseManager?, error: String?, isLoading: Bool) {
        guard databaseManager !== manager || dbInitError != error || isDatabaseLoading != isLoading else { return }
        objectWillChange.send()
        databaseManager = manager
        dbInitError = error
        isDatabaseLoading = isLoading
    }

    private func flushDeferredStore(for tab: SidebarTab) {
        switch tab {
        case .dashboard:
            dashboardStore.flushIfNeeded()
            if needsDashboardRefreshOnActivation, let db = databaseManager { refreshDashboardSnapshotOnly(using: db) }
        case .review: reviewStore.flushIfNeeded()
        case .clips: clipsStore.flushIfNeeded()
        case .practice: break
        }
    }

    private nonisolated static func fetchDashboardBundle(from db: DatabaseManager, forcedSkill: Skill?) -> RefreshFetchOutcome {
        do {
            let bundle = try db.fetchWorkbenchRefreshBundle()
            let adjusted = applyingDashboardSkillOverride(forcedSkill, to: bundle.snapshot)
            let t0 = RuntimePerfSampler.monotonicUptimeNanoseconds()
            let prepared = DashboardPreparedModel(snapshot: adjusted)
            let t1 = RuntimePerfSampler.monotonicUptimeNanoseconds()
            let preparedMs = Double(t1 >= t0 ? (t1 - t0) : 0) / 1_000_000.0
            return RefreshFetchOutcome(token: bundle.changeToken, payload: (adjusted, prepared), preparedBuildMs: preparedMs)
        } catch {
            return RefreshFetchOutcome(token: db.databaseChangeToken(), readError: error.localizedDescription)
        }
    }

    private func recordSlowRenderIfNeeded(component: String, elapsedMs: Double, extra: [String: String] = [:]) {
        guard !isCaptureBatchMode, elapsedMs > 50.0, elapsedMs.isFinite, let recorder = observabilityRecorder else { return }
        var meta = extra
        meta["component"] = component
        recorder.recordPerfSample(
            kind: .fluidity, metricName: ObsPerfMetricName.renderMs,
            value: (elapsedMs * 1000.0).rounded() / 1000.0, unit: "ms", meta: meta
        )
    }

    private func applyLoadedPayload(_ payload: (snapshot: DashboardSnapshot, prepared: DashboardPreparedModel)) {
        needsDashboardRefreshOnActivation = false
        dashboardStore.apply(
            snapshot: Self.applyingPlanTaskOverrides(planTaskDesiredDone, to: payload.snapshot),
            preparedModel: payload.prepared, publishImmediately: _selectedTab == .dashboard
        )
    }

    private func finishRefresh(
        _ outcome: RefreshFetchOutcome, fetchedDashboard: Bool, alwaysBumpClips: Bool, errorPrefix: String, db: DatabaseManager
    ) {
        let bumpClips = alwaysBumpClips || DatabaseManager.hasExternalChange(from: lastKnownChangeToken, to: outcome.token)
        lastKnownChangeToken = outcome.token
        recordSlowRenderIfNeeded(component: "dashboard_prepared_model", elapsedMs: outcome.preparedBuildMs)
        if let payload = outcome.payload { applyLoadedPayload(payload) }
        else if !fetchedDashboard {
            if _selectedTab == .dashboard { refreshDashboardSnapshotOnly(using: db) } else { needsDashboardRefreshOnActivation = true }
        }
        bumpReviewAndClips(bumpClips: bumpClips)
        if let err = outcome.readError { showNotice("\(errorPrefix)：\(err)", kind: .error, sourceModule: "database_refresh") }
    }

    private func bumpReviewAndClips(bumpClips: Bool = true) {
        reviewStore.applyRefresh(publishImmediately: _selectedTab == .review)
        if bumpClips { clipsStore.bump(publishImmediately: _selectedTab == .clips) }
    }

    func retryDatabaseInitialization() {
        guard !isDatabaseLoading else { return }
        setDatabaseLifecycle(manager: databaseManager, error: nil, isLoading: true)
        startInitialDatabaseLoad(existingDB: databaseManager)
    }

    func revealDataDirectoryInFinder() {
        let dbURL = URL(fileURLWithPath: databasePath)
        let dataDir = dbURL.deletingLastPathComponent()
        if FileManager.default.fileExists(atPath: dbURL.path) { NSWorkspace.shared.activateFileViewerSelecting([dbURL]) }
        else { NSWorkspace.shared.open(FileManager.default.fileExists(atPath: dataDir.path) ? dataDir : dataDir.deletingLastPathComponent()) }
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
                    let sanitized = ObsSanitizer.sanitizeText(msg, maxLength: 256)
                    ObsLog.database.error("Initial database open failed (path=\(path, privacy: .public)): \(sanitized, privacy: .public)")
                    await MainActor.run { [weak self] in
                        if let self, !Task.isCancelled {
                            self.recordFallbackError(source: "database_init", code: "db_open_failed", message: sanitized, ts: ObsTimestamp.nowISO8601())
                            self.setDatabaseLifecycle(manager: nil, error: msg, isLoading: false)
                            if self.isObsSmokeMode {
                                Task { @MainActor in
                                    try? await Task.sleep(nanoseconds: 500_000_000)
                                    Self.requestCleanAppTerminationOnRunLoop()
                                }
                            }
                        }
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
                self.configureObservabilityIfNeeded(for: db)
                self.captureLaunchMetric("db_open_ms", dbOpenMs)
                self.captureLaunchMetric("initial_query_ms", measured.elapsedMs)
                self.hasInitialQueryCompleted = true
                self.setDatabaseLifecycle(
                    manager: isFreshOpen ? db : self.databaseManager, error: isFreshOpen ? nil : self.dbInitError, isLoading: false
                )
                self.finishRefresh(
                    measured.result, fetchedDashboard: true, alwaysBumpClips: true, errorPrefix: "读取本地数据失败", db: db
                )
                self.recordColdLaunchTTIIfNeeded()
            }
        })
    }

    func showNotice(_ message: String, kind: DSStatusPill.Kind = .info, sourceModule: String = "workbench") {
        let trimmed = message.trimmingCharacters(in: .whitespacesAndNewlines)
        if kind == .error, !trimmed.isEmpty {
            let sanitized = ObsSanitizer.sanitizeText(trimmed, maxLength: 256)
            ObsLog.ui.error("[\(sourceModule, privacy: .public)] \(sanitized, privacy: .public)")
            recordUI(
                .uiError, entityType: sourceModule, entityId: "notice_error",
                meta: ["source_module": sourceModule, "source": sourceModule, "code": "notice_error", "message": sanitized]
            )
        }
        toastStore.showNotice(message, kind: kind)
    }
    func dismissNotice() { toastStore.dismissNotice() }

    func refreshFromDatabase(force: Bool, warmResume: (startUptime: TimeInterval, awaySec: Double)? = nil) {
        guard let db = databaseManager else {
            if force, dbInitError != nil { retryDatabaseInitialization() }
            return
        }
        guard !force else {
            return runStrongRefresh(db: db, fetchDashboardNow: true, alwaysBumpClips: true, errorPrefix: "同步本地数据失败")
        }
        guard !isStrongRefreshInFlight, tasks[.foreground] == nil else {
            return emitWarmResume(warmResume, dbChanged: false)
        }
        let expectedGen = refreshGeneration
        let previousToken = lastKnownChangeToken
        let forcedSkill = forcedDashboardSkill
        let shouldFetchDashboardNow = (_selectedTab == .dashboard)

        tasks[.foreground] = Task { @MainActor [weak self] in
            defer { self?.tasks[.foreground] = nil }
            guard let outcome: (changed: Bool, fetch: RefreshFetchOutcome) = try? await db.performAsync(qos: .utility, { db in
                let token = db.databaseChangeToken()
                guard token != previousToken else { return (false, RefreshFetchOutcome(token: token)) }
                let fetch = shouldFetchDashboardNow ? Self.fetchDashboardBundle(from: db, forcedSkill: forcedSkill) : RefreshFetchOutcome(token: token)
                return (true, fetch)
            }), let self, !Task.isCancelled else { return }

            guard outcome.changed, self.refreshGeneration == expectedGen else {
                return self.emitWarmResume(warmResume, dbChanged: false, async: false)
            }
            self.finishRefresh(
                outcome.fetch, fetchedDashboard: shouldFetchDashboardNow, alwaysBumpClips: true, errorPrefix: "同步本地数据失败", db: db
            )
            self.emitWarmResume(warmResume, dbChanged: true)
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

        let startNs = RuntimePerfSampler.monotonicUptimeNanoseconds()
        replaceTask(.refresh, with: Task { @MainActor [weak self] in
            defer { if let self, self.refreshGeneration == generation { self.isStrongRefreshInFlight = false } }
            guard let outcome = try? await db.performAsync(qos: .userInitiated, { db in
                fetchDashboardNow ? Self.fetchDashboardBundle(from: db, forcedSkill: forcedSkill) : RefreshFetchOutcome(token: db.databaseChangeToken())
            }), let self, !Task.isCancelled, self.refreshGeneration == generation else { return }

            let elapsedMs = Double(RuntimePerfSampler.monotonicUptimeNanoseconds() &- startNs) / 1_000_000.0
            self.recordSlowRenderIfNeeded(
                component: "dashboard_refresh", elapsedMs: elapsedMs,
                extra: ["mode": "strong", "fetched_dashboard": fetchDashboardNow ? "1" : "0"]
            )
            self.isStrongRefreshInFlight = false
            self.finishRefresh(
                outcome, fetchedDashboard: fetchDashboardNow, alwaysBumpClips: alwaysBumpClips, errorPrefix: errorPrefix, db: db
            )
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
        if let lastCheck = lastForegroundCheckUptime, (now - lastCheck) < 0.15 {
            return emitWarmResume(warmResume, dbChanged: false, async: false)
        }
        lastForegroundCheckUptime = now
        recordUI(.windowFocus, entityType: "window", entityId: "main", meta: ["state": "become_active", "tab": _selectedTab.rawValue])

        guard databaseManager != nil else {
            if dbInitError == nil && !isDatabaseLoading { retryDatabaseInitialization() }
            return
        }
        refreshFromDatabase(force: false, warmResume: warmResume)
    }

    func refreshActiveSurface() {
        recordUI(.hotkeyAction, entityType: "command", entityId: "refresh", meta: ["tab": _selectedTab.rawValue])
        if dbInitError != nil { retryDatabaseInitialization() }
        else if _selectedTab == .practice { webController.reload() }
        else { refreshFromDatabase(force: true) }
    }

    func notifyDomainMutated(affectsDashboard: Bool) {
        guard let db = databaseManager else { return }
        if affectsDashboard && _selectedTab == .dashboard {
            refreshDashboardSnapshotOnly(using: db)
        } else {
            if affectsDashboard { needsDashboardRefreshOnActivation = true }
            syncChangeTokenSilently(using: db)
        }
    }

    func notifyExternalClipSaved() {
        clipsStore.bump(publishImmediately: _selectedTab == .clips)
        if let db = databaseManager { syncChangeTokenSilently(using: db) }
    }

    func notifyCaptureSaved(skill: Skill, fingerprint: String?) {
        recordRuntimePerfCheckpoint("capture_complete", bypassCooldown: false)
        guard let db = databaseManager else { return }
        runStrongRefresh(db: db, fetchDashboardNow: _selectedTab == .dashboard, alwaysBumpClips: false, errorPrefix: "更新视图数据失败")
    }

    private func refreshDashboardSnapshotOnly(using db: DatabaseManager) {
        needsDashboardRefreshOnActivation = false
        dashboardRefreshGeneration &+= 1
        let gen = dashboardRefreshGeneration
        let expectedRefreshGen = refreshGeneration
        let forcedSkill = forcedDashboardSkill
        let qos: DispatchQoS.QoSClass = (_selectedTab == .dashboard) ? .userInitiated : .utility

        let startNs = RuntimePerfSampler.monotonicUptimeNanoseconds()
        replaceTask(.dashboard, with: Task { @MainActor [weak self] in
            guard let outcome = try? await db.performAsync(qos: qos, { Self.fetchDashboardBundle(from: $0, forcedSkill: forcedSkill) }),
                  let self, !Task.isCancelled, self.dashboardRefreshGeneration == gen, self.refreshGeneration == expectedRefreshGen
            else { return }
            let elapsedMs = Double(RuntimePerfSampler.monotonicUptimeNanoseconds() &- startNs) / 1_000_000.0
            self.recordSlowRenderIfNeeded(component: "dashboard_prepared_model", elapsedMs: outcome.preparedBuildMs)
            self.recordSlowRenderIfNeeded(component: "dashboard_refresh", elapsedMs: elapsedMs, extra: ["mode": "snapshot_only"])
            self.adoptLocalWriteChangeToken(outcome.token)
            if let payload = outcome.payload { self.applyLoadedPayload(payload) }
            else if let err = outcome.readError { self.showNotice("刷新总览数据失败：\(err)", kind: .error, sourceModule: "dashboard") }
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
        if lastKnownChangeToken.isEmpty || !DatabaseManager.hasExternalChange(from: lastKnownChangeToken, to: newToken) {
            lastKnownChangeToken = newToken
        }
    }

    private static func performResult<T: Sendable>(
        _ db: DatabaseManager, qos: DispatchQoS.QoSClass, _ body: @escaping @Sendable (DatabaseManager) throws -> T
    ) async -> Result<T, Error> {
        do { return .success(try await db.performAsync(qos: qos, body)) }
        catch { return .failure(error) }
    }

    public func handleTogglePlanTask(_ task: PlanTask) {
        guard let db = databaseManager else { return showNotice("本地数据库尚未就绪。", kind: .error) }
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
        let segment = ReviewSegment(rawValue: skill.rawValue) ?? .listening
        hangContextBox.update(segment: segment.rawValue)
        reviewStore.updateNavigation(
            segment: segment,
            listeningErrorFilter: skill == .listening ? .some(errorFilter) : nil,
            readingErrorFilter: skill == .reading ? .some(errorFilter) : nil,
            targetRecordId: recordId, preferredPart: part, hasExplicitTarget: explicit, emitNavigationRequest: emit
        )
    }

    public func handleNavigateTaskTarget(_ rawPath: String) {
        let parsed = KoolearnWebController.parsePlanTaskTarget(rawPath)
        if case .none = parsed { return }
        cancelPendingPlanNavigation()
        let recordNav: (String, String?, Bool) -> Void = { [weak self] kind, skill, found in
            guard let self else { return }
            var meta = ["action": "navigate", "target_path": rawPath, "target_kind": kind, "resolved_found": found ? "1" : "0"]
            if let skill { meta["skill"] = skill }
            self.recordUI(.planTaskClick, entityType: "plan_task", entityId: rawPath, meta: meta)
        }
        switch parsed {
        case .none: return
        case .clips:
            recordNav("clips", nil, true)
            selectedTab = .clips
            refreshFromDatabase(force: false)
        case .practice(let target):
            recordNav("practice", target.skill?.rawValue ?? "", true)
            selectedTab = .practice
            webController.loadPracticeTarget(target)
        case .review(let target):
            let failReview: (String) -> Void = { [weak self] message in
                guard let self else { return }
                recordNav("review", target.skill.rawValue, false)
                self.applyReviewTargetNavigation(skill: target.skill, errorFilter: target.errorCode, part: target.part, emit: true)
                self.showNotice(message, kind: .error)
            }
            guard let db = databaseManager else {
                failReview("本地数据库尚未就绪，已切至「复盘·\(target.skill.displayName)」。")
                selectedTab = .review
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
                    failReview("定位复盘记录失败：\(error.localizedDescription)")
                }
            })
        }
    }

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
