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
    case dashboard, practice, review, clips, settings
    public static let primaryTabs: [SidebarTab] = [.dashboard, .practice, .review, .clips]
    public var id: String { rawValue }
    var title: String {
        switch self {
        case .dashboard: "总览"
        case .practice: "刷题"
        case .review: "复盘"
        case .clips: "词句"
        case .settings: "设置"
        }
    }
    var icon: ReiconName {
        switch self {
        case .dashboard: .category
        case .practice: .edit
        case .review: .clock2
        case .clips: .frame5
        case .settings: .setting2
        }
    }
    var funnelStage: ObsFunnelStage {
        switch self {
        case .dashboard: .dashboard
        case .practice: .practice
        case .review: .review
        case .clips: .clips
        case .settings: .settings
        }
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
    var actionTitle: String? = nil
    var onAction: (@MainActor @Sendable () -> Void)? = nil

    static func == (lhs: WorkbenchToast, rhs: WorkbenchToast) -> Bool {
        lhs.id == rhs.id && lhs.message == rhs.message && lhs.kind == rhs.kind && lhs.actionTitle == rhs.actionTitle
    }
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

    func showNotice(
        _ message: String, kind: DSStatusPill.Kind,
        actionTitle: String? = nil, onAction: (@MainActor @Sendable () -> Void)? = nil
    ) {
        let trimmed = message.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        dismissTask?.cancel()
        let toast = WorkbenchToast(message: trimmed, kind: kind, actionTitle: actionTitle, onAction: onAction)
        activeToast = toast
        let delayNs: UInt64 = (kind == .error || actionTitle != nil) ? 7_000_000_000 : 4_500_000_000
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
    private(set) var isLoadingInitial: Bool

    var snapshot: DashboardSnapshot { published.snapshot }
    var preparedModel: DashboardPreparedModel { published.prepared }

    init(snapshot: DashboardSnapshot, isLoadingInitial: Bool = false) {
        let pair = (snapshot, DashboardPreparedModel(snapshot: snapshot))
        self.published = pair
        self.latest = pair
        self.isLoadingInitial = isLoadingInitial
    }

    func apply(snapshot next: DashboardSnapshot, preparedModel nextPrepared: DashboardPreparedModel? = nil, publishImmediately: Bool) {
        let resolvedPrepared = nextPrepared ?? latest.prepared
        let changed = latest != (next, resolvedPrepared)
        if changed { latest = (next, resolvedPrepared) }
        if publishImmediately { flushIfNeeded(clearInitialLoading: true) }
        else if isLoadingInitial {
            objectWillChange.send()
            isLoadingInitial = false
        }
    }

    func markInitialLoadComplete() {
        guard isLoadingInitial else { return }
        objectWillChange.send()
        isLoadingInitial = false
    }

    func flushIfNeeded(clearInitialLoading: Bool = false) {
        let shouldClear = clearInitialLoading && isLoadingInitial
        guard published != latest || shouldClear else { return }
        objectWillChange.send()
        published = latest
        if shouldClear { isLoadingInitial = false }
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
public final class WorkbenchClipsStore: ObservableObject {
    public var refreshVersion: Int { refresh.published }
    private var refresh = DeferredRefreshCounter()
    func bump(publishImmediately: Bool) { refresh.bump(publishImmediately: publishImmediately) { objectWillChange.send() } }
    func flushIfNeeded() { refresh.flushIfNeeded { objectWillChange.send() } }
}

@MainActor
public final class WorkbenchController: ObservableObject {
    private enum TaskSlot: Hashable { case dbInit, refresh, foreground, dashboard, tokenSync, rawPrune }

    private struct RefreshFetchOutcome: Sendable {
        let token: String
        var payload: (snapshot: DashboardSnapshot, prepared: DashboardPreparedModel)? = nil
        var preparedBuildMs: Double = 0
        var readError: String? = nil
    }

    private final class LockedBox<Value>: @unchecked Sendable {
        private let lock = NSLock()
        private var value: Value
        init(_ initial: Value) { self.value = initial }
        func withLock<R>(_ body: (inout Value) -> R) -> R { lock.withLock { body(&value) } }
        func load() -> Value { lock.withLock { value } }
        func store(_ next: Value) { lock.withLock { value = next } }
    }

    private struct TerminationSnapshot: @unchecked Sendable {
        let recorder: ObservabilityRecorder?
        let db: DatabaseManager?
        let dbPath: String
        let isBatch: Bool
        let endState: LockedBox<Bool>
    }

    private struct EnvReader {
        let env: [String: String]
        func text(_ key: String, lowercased: Bool = true) -> String? {
            guard let raw = env[key]?.trimmingCharacters(in: .whitespacesAndNewlines), !raw.isEmpty else { return nil }
            return lowercased ? raw.lowercased() : raw
        }
        func flag(_ key: String) -> Bool { text(key).map { $0 == "1" || $0 == "true" || $0 == "yes" } ?? false }
    }

    public private(set) var databaseManager: DatabaseManager?
    public private(set) var dbInitError: String?
    public private(set) var isDatabaseLoading = false
    private var _selectedTab: SidebarTab

    public var selectedTab: SidebarTab {
        get { _selectedTab }
        set { selectTab(newValue, trigger: "sidebar_switch") }
    }

    public func selectTab(_ newValue: SidebarTab, trigger: String = "sidebar_switch") {
        let transition = pendingFunnelTransition
        pendingFunnelTransition = nil
        let resolvedTrigger = transition?.trigger ?? (trigger.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? "sidebar_switch" : trigger)
        let isChanged = (_selectedTab != newValue)
        if resolvedTrigger == "menu_shortcut" {
            recordClick(
                controlId: "menu.nav.\(newValue.rawValue)",
                surface: "app_menu",
                eventType: .menuAction,
                entityType: "tab",
                entityId: newValue.rawValue,
                meta: ["target_tab": newValue.rawValue, "changed": isChanged ? "1" : "0", "trigger": resolvedTrigger]
            )
        }
        guard isChanged else { return }
        let previousTab = _selectedTab
        let navStartNs = RuntimePerfSampler.monotonicUptimeNanoseconds()
        let now = ProcessInfo.processInfo.systemUptime
        let elapsedSec = activeTabAccumulatedSec + (activeTabResumedUptime.map { max(0, now - $0) } ?? 0)
        let prevDurationMs = Int(max(0, elapsedSec * 1000.0).rounded())
        activeTabAccumulatedSec = 0
        activeTabResumedUptime = (NSApp?.isActive ?? true) ? now : nil

        flushDeferredStore(for: newValue)
        webController.isPracticeSurfaceVisible = (newValue == .practice)
        objectWillChange.send()
        _selectedTab = newValue
        hangContextBox.withLock { $0.tab = newValue.rawValue }

        let fromTab = previousTab.rawValue
        let toTab = newValue.rawValue
        let prevSegment = previousTab == .review ? reviewStore.selectedSegment.rawValue : nil
        let fromStage = previousTab.funnelStage
        let targetStage = transition?.target ?? newValue.funnelStage
        let funnelTrigger = resolvedTrigger
        let funnelEntityId = transition?.entityId
        let funnelExtra = transition?.extra
        let shouldRecordFunnel = transition != nil || (previousTab != .settings && newValue != .settings)
        let switchSurface = resolvedTrigger == "menu_shortcut" ? "app_menu" : "sidebar"
        let recorder = observabilityRecorder
        let isBatch = isCaptureBatchMode
        DispatchQueue.main.async { [weak self] in
            let navMs = Double(RuntimePerfSampler.monotonicUptimeNanoseconds() &- navStartNs) / 1_000_000.0
            if !isBatch, let recorder {
                Task.detached(priority: .utility) {
                    recorder.recordUIEvent(
                        type: .tabSwitch, entityType: "tab", entityId: toTab, durationMs: prevDurationMs,
                        meta: ["from": fromTab, "to": toTab, "trigger": resolvedTrigger],
                        source: "native", surface: switchSurface, controlId: "tab.\(toTab)"
                    )
                    recorder.recordScreenImpression(
                        screen: fromTab, tab: fromTab, segment: prevSegment,
                        dwellMs: prevDurationMs, extra: ["to": toTab]
                    )
                    if shouldRecordFunnel {
                        recorder.recordFunnelTransition(
                            from: fromStage, to: targetStage,
                            trigger: funnelTrigger, entityId: funnelEntityId, extra: funnelExtra
                        )
                    }
                    recorder.recordNavigationLatency(from: fromTab, to: toTab, durationMs: navMs)
                }
            }
            self?.recordRuntimePerfCheckpoint("tab_switch", bypassCooldown: false)
        }
    }

    public private(set) var observabilityRecorder: ObservabilityRecorder?
    var onObservabilityRecorderReady: ((ObservabilityRecorder) -> Void)?

    let toastStore = WorkbenchToastStore()
    let refreshingStore = WorkbenchValueStore<Bool>(false)
    let captureBadgeStore = WorkbenchValueStore<Int>(0)
    let diagnosticsSheetStore = WorkbenchValueStore<Bool>(false)
    let dashboardStore: WorkbenchDashboardStore
    let reviewStore: WorkbenchReviewStore
    public let clipsStore = WorkbenchClipsStore()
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
            hangContextBox.withLock { $0.segment = newValue.rawValue }
        }
    }

    func updateHangReviewSegment(_ segment: ReviewSegment) {
        hangContextBox.withLock { $0.segment = segment.rawValue }
    }

    nonisolated func currentHangContextMeta() -> [String: String] {
        let s = hangContextBox.load()
        return ["tab": s.tab, "segment": s.segment]
    }

    private let forcedDashboardSkill: Skill?
    private var lastKnownChangeToken = ""
    private var refreshGeneration: UInt64 = 0
    private var dashboardRefreshGeneration: UInt64 = 0
    private var needsDashboardRefreshOnActivation = false
    private var isStrongRefreshInFlight = false
    private var lastForegroundCheckUptime: TimeInterval?
    private var tasks: [TaskSlot: Task<Void, Never>] = [:]
    private var memoryPressureSource: DispatchSourceMemoryPressure?
    private let hangContextBox: LockedBox<(tab: String, segment: String)>
    private let sessionEndState = LockedBox<Bool>(false)
    private let terminationSnapshotBox = LockedBox<TerminationSnapshot?>(nil)

    private let launchSignposter = ObsSignposter(category: "Launch")
    private var capturedLaunchMetrics: [String: Double] = [:]
    private var recordedLaunchMetricNames: Set<String> = []
    private var hasFirstFrameRendered = false
    private var hasInitialQueryCompleted = false
    private var hasRecordedColdLaunchTTI = false
    private var hasScheduledRawCapturePrune = false
    private var hasScheduledObsSmokeExit = false
    private var hasPreparedForTermination = false
    private var hasCompletedTerminationShutdown = false
    private var pendingFunnelTransition: (target: ObsFunnelStage?, trigger: String, entityId: String?, extra: [String: String]?)?
    private var pendingEarlyUIEvents: [ObsUIEventDraft] = []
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
        let rawCaptureDir = env.text("IELTS_CAPTURE_DIR", lowercased: false)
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
        self.hangContextBox = LockedBox((tab: resolvedInitialTab.rawValue, segment: resolvedInitialSegment.rawValue))
        resolvedWeb.isPracticeSurfaceVisible = (resolvedInitialTab == .practice)

        self.dashboardStore = WorkbenchDashboardStore(
            snapshot: Self.applyingDashboardSkillOverride(parsedDashboardSkill, to: Self.emptySnapshot()),
            isLoadingInitial: databaseManager == nil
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
        if let db = databaseManager {
            db.purgeMemoryCaches(includeStaticCaches: true)
        } else {
            DatabaseManager.purgeSharedMemoryCaches()
        }
        let store = databaseManager?.attachmentStore ?? AttachmentStore(databasePath: databasePath)
        Task.detached(priority: .utility) {
            _ = store.sweepStaleTempFiles()
        }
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
        let recorder = observabilityRecorder
        let db = databaseManager
        let walPath = databasePath + "-wal"
        if recorder != nil {
            recordRuntimePerfCheckpoint("app_resign_active", bypassCooldown: false)
        }
        Task.detached(priority: .utility) { [weak recorder] in
            if let recorder { _ = await recorder.flushNow() }
            guard let db else { return }
            var st = Darwin.stat()
            if stat(walPath, &st) == 0, st.st_size > 2_097_152 {
                let t0 = RuntimePerfSampler.monotonicUptimeNanoseconds()
                if let r = try? db.checkpointWALPassive() {
                    let ms = Double(RuntimePerfSampler.monotonicUptimeNanoseconds() &- t0) / 1_000_000.0
                    recorder?.recordWALCheckpoint(result: r, durationMs: ms)
                    ObsLog.database.info("Resign-active WAL passive checkpoint completed: frames=\(r.checkpointed_frames)/\(r.log_frames), wal_bytes=\(r.wal_bytes_before)->\(r.wal_bytes_after)")
                }
            }
        }
    }

    public func handleAppDidResignActive() {
        handleAppWillResignActive()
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

    private func makeTerminationSnapshot() -> TerminationSnapshot {
        TerminationSnapshot(
            recorder: observabilityRecorder, db: databaseManager, dbPath: databasePath,
            isBatch: isCaptureBatchMode, endState: sessionEndState
        )
    }

    private nonisolated static func claimAndRecordSessionEnd(
        db: DatabaseManager, sessionId: String, endState: LockedBox<Bool>, label: String
    ) {
        let claimed = endState.withLock { ended -> Bool in
            guard !ended else { return false }
            ended = true
            return true
        }
        guard claimed else { return }
        do {
            try db.recordSessionEnd(sessionId: sessionId)
        } catch {
            let detail = ObsSanitizer.sanitizeText(error.localizedDescription, maxLength: 256)
            ObsLog.lifecycle.error("\(label, privacy: .public): \(detail, privacy: .public)")
        }
    }

    public func prepareForTerminationOnMainActor() {
        guard !hasPreparedForTermination else { return }
        hasPreparedForTermination = true
        pauseActiveTabTimer(now: ProcessInfo.processInfo.systemUptime)
        let lastDwellMs = Int(max(0, activeTabAccumulatedSec * 1000.0).rounded())
        activeTabAccumulatedSec = 0
        recordUI(
            .tabSwitch, entityType: "tab", entityId: _selectedTab.rawValue, durationMs: lastDwellMs,
            meta: ["from": _selectedTab.rawValue, "to": "app_terminate", "reason": "app_terminate"]
        )
        observabilityRecorder?.recordScreenImpression(
            screen: _selectedTab.rawValue, tab: _selectedTab.rawValue,
            segment: _selectedTab == .review ? reviewStore.selectedSegment.rawValue : nil,
            dwellMs: lastDwellMs, extra: ["reason": "app_terminate"]
        )
        ObservabilityLifecycleBridge.shared.notifyWillTerminate()
        terminationSnapshotBox.store(makeTerminationSnapshot())
    }

    public nonisolated func collectTerminationPerfSamplesAndFlush() async {
        let state: TerminationSnapshot
        if let snap = terminationSnapshotBox.load() { state = snap }
        else { state = await MainActor.run { self.makeTerminationSnapshot() } }
        guard !state.isBatch, let recorder = state.recorder else { return }
        await recorder.recordSelfHealthIfNeeded()
        recorder.recordPerfSamples(
            Self.collectRuntimePerfDrafts(checkpoint: "app_terminate", sessionId: recorder.sessionId, databasePath: state.dbPath)
        )
        _ = await recorder.flushNow()
        if let db = state.db {
            Self.claimAndRecordSessionEnd(db: db, sessionId: recorder.sessionId, endState: state.endState, label: "Failed to record obs_sessions end")
        }
    }

    public func recordSessionEndSynchronouslyIfNeeded() {
        guard !isCaptureBatchMode, let recorder = observabilityRecorder, let db = databaseManager else { return }
        Self.claimAndRecordSessionEnd(db: db, sessionId: recorder.sessionId, endState: sessionEndState, label: "Synchronous obs_sessions end failed")
    }

    public func shutdownForTermination() {
        guard !hasCompletedTerminationShutdown else { return }
        hasCompletedTerminationShutdown = true
        prepareForTerminationOnMainActor()
        memoryPressureSource?.cancel()
        memoryPressureSource = nil
        tasks.values.forEach { $0.cancel() }
        tasks.removeAll()
        webController.tearDown()
        if !isCaptureBatchMode {
            _ = observabilityRecorder?.flushSynchronouslyForTermination(includeSQLiteCacheHitRates: true)
            recordSessionEndSynchronouslyIfNeeded()
        }
    }

    static func appBuildMetadata() -> (appVersion: String?, buildVersion: String?, gitSha: String?, osVersion: String) {
        let info = Bundle.main.infoDictionary
        func infoText(_ key: String) -> String? {
            let trimmed = (info?[key] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            return trimmed.isEmpty ? nil : trimmed
        }
        return (
            appVersion: infoText("CFBundleShortVersionString"),
            buildVersion: infoText("CFBundleVersion"),
            gitSha: infoText("IELTSGitSHA"),
            osVersion: ProcessInfo.processInfo.operatingSystemVersionString
        )
    }

    public func recentDiagnosticErrors(limit: Int = 20) -> [ObsRecentErrorEvent] {
        let raw = observabilityRecorder?.recentErrorEvents(limit: min(30, limit * 2)) ?? Array(fallbackRecentErrors.suffix(limit).reversed())
        var deduped: [ObsRecentErrorEvent] = []
        deduped.reserveCapacity(min(limit, raw.count))
        for item in raw {
            if let prev = deduped.last, prev.source == item.source, prev.message == item.message, prev.code == item.code {
                continue
            }
            deduped.append(item)
            if deduped.count >= limit { break }
        }
        return deduped
    }

    private static func appendBounded<T>(_ value: T, to array: inout [T], limit: Int) {
        array.append(value)
        if array.count > limit { array.removeFirst(array.count - limit) }
    }

    private static func makeRecentError(source: String, code: String?, message: String, ts: String) -> ObsRecentErrorEvent {
        ObsRecentErrorEvent(
            ts: ts,
            source: ObsSanitizer.sanitizeText(source, maxLength: 64),
            code: ObsSanitizer.sanitizeOptionalText(code, maxLength: 64),
            message: ObsSanitizer.sanitizeText(message, maxLength: 256)
        )
    }

    private func recordFallbackError(source: String, code: String?, message: String, ts: String) {
        Self.appendBounded(Self.makeRecentError(source: source, code: code, message: message, ts: ts), to: &fallbackRecentErrors, limit: 20)
    }

    public func recordClick(
        controlId: String,
        surface: String,
        eventType: ObsUIEventType = .uiClick,
        entityType: String? = nil,
        entityId: String? = nil,
        durationMs: Int? = nil,
        trace: ObsTraceContext? = nil,
        meta: [String: String]? = nil
    ) {
        guard !isCaptureBatchMode else { return }
        if let recorder = observabilityRecorder {
            recorder.recordClick(
                controlId: controlId, surface: surface, source: "native", eventType: eventType,
                entityType: entityType, entityId: entityId, durationMs: durationMs, trace: trace, meta: meta
            )
            return
        }
        let merged = ObsCompactJSON.mergingMeta(meta, trace: trace)
        let draft = ObsUIEventDraft(
            ts: ObsTimestamp.nowISO8601(), rawEventType: eventType.rawValue,
            entityType: entityType ?? (surface.isEmpty ? nil : surface),
            entityId: entityId ?? (controlId.isEmpty ? nil : controlId),
            durationMs: durationMs,
            metaJSON: ObsCompactJSON.encodeDictionary(ObsSanitizer.sanitizeMetaDictionary(merged)),
            source: "native", surface: surface, controlId: controlId, traceId: trace?.traceId
        )
        Self.appendBounded(draft, to: &pendingEarlyUIEvents, limit: 64)
    }

    public func recordInput(
        surface: String,
        fieldName: String,
        action: String = "submit",
        contentText: String,
        previousText: String? = nil,
        source: String = "native",
        entityType: String = "",
        entityId: String = "",
        trigger: String = "",
        outcome: String = "",
        trace: ObsTraceContext? = nil,
        meta: [String: String]? = nil
    ) {
        guard !isCaptureBatchMode else { return }
        observabilityRecorder?.recordInputEvent(
            surface: surface, fieldName: fieldName, action: action,
            contentText: contentText, previousText: previousText, source: source,
            entityType: entityType, entityId: entityId, trigger: trigger,
            outcome: outcome, trace: trace, meta: meta
        )
    }

    public func recordAudioEvent(
        action: ObsAudioEventAction,
        playSessionId: String = "",
        source: String = "native",
        skill: String = "",
        barSurface: String = "",
        entityType: String = "",
        entityId: Int64 = 0,
        speakingTurnId: Int64? = nil,
        reviewDrillId: Int64? = nil,
        trackKind: String = "",
        audioTakeId: Int64? = nil,
        audioLocalPath: String = "",
        fromSec: Double? = nil,
        toSec: Double? = nil,
        deltaSec: Double? = nil,
        trackDurationSec: Double? = nil,
        fromRate: Double? = nil,
        toRate: Double? = nil,
        wasPlaying: Bool? = nil,
        trigger: String = "",
        endReason: String = "",
        trace: ObsTraceContext? = nil,
        meta: [String: String]? = nil
    ) {
        guard !isCaptureBatchMode else { return }
        observabilityRecorder?.recordAudioEvent(
            action: action, playSessionId: playSessionId, source: source, skill: skill,
            barSurface: barSurface, entityType: entityType, entityId: entityId,
            speakingTurnId: speakingTurnId, reviewDrillId: reviewDrillId,
            trackKind: trackKind, audioTakeId: audioTakeId, audioLocalPath: audioLocalPath,
            fromSec: fromSec, toSec: toSec, deltaSec: deltaSec, trackDurationSec: trackDurationSec,
            fromRate: fromRate, toRate: toRate, wasPlaying: wasPlaying,
            trigger: trigger, endReason: endReason, trace: trace, meta: meta
        )
    }

    private func recordUI(
        _ type: ObsUIEventType, entityType: String, entityId: String, durationMs: Int? = nil, meta: [String: String],
        surface: String = "", controlId: String = ""
    ) {
        if let recorder = observabilityRecorder {
            return recorder.recordUIEvent(
                type: type, entityType: entityType, entityId: entityId, durationMs: durationMs,
                meta: meta, source: "native", surface: surface, controlId: controlId
            )
        }
        guard !isCaptureBatchMode else { return }
        let nowTS = ObsTimestamp.nowISO8601()
        let draft = ObsUIEventDraft(
            ts: nowTS, rawEventType: type.rawValue, entityType: entityType, entityId: entityId,
            durationMs: durationMs, metaJSON: ObsCompactJSON.encodeDictionary(ObsSanitizer.sanitizeMetaDictionary(meta)),
            source: "native", surface: surface, controlId: controlId
        )
        if type == .uiError {
            let source = meta["source_module"] ?? meta["source"] ?? entityType
            let recent = Self.makeRecentError(source: source, code: meta["code"] ?? entityId, message: meta["message"] ?? entityId, ts: nowTS)
            Self.appendBounded((draft, recent), to: &pendingEarlyErrorEvents, limit: 20)
            Self.appendBounded(recent, to: &fallbackRecentErrors, limit: 20)
        } else {
            Self.appendBounded(draft, to: &pendingEarlyUIEvents, limit: 64)
        }
    }

    private func captureLaunchMetric(_ name: String, _ value: Double?) {
        if let value, capturedLaunchMetrics[name] == nil { capturedLaunchMetrics[name] = value }
        flushPendingLaunchMetricsIfReady()
    }

    private func configureObservabilityIfNeeded(for db: DatabaseManager) {
        guard !isCaptureBatchMode else {
            db.attachObservabilityRecorder(nil)
            observabilityRecorder = nil
            webController.observabilityRecorder = nil
            LocalDictionaryPopoverPresenter.shared.observabilityRecorder = nil
            pendingEarlyUIEvents.removeAll(keepingCapacity: false)
            pendingEarlyErrorEvents.removeAll(keepingCapacity: false)
            return
        }
        webController.configureDatabaseManager(db)
        if let existing = observabilityRecorder {
            db.attachObservabilityRecorder(existing)
            webController.observabilityRecorder = existing
            return
        }
        let recorder = ObservabilityRecorder(database: db)
        db.attachObservabilityRecorder(recorder)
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

        if !pendingEarlyUIEvents.isEmpty {
            let buffered = pendingEarlyUIEvents
            pendingEarlyUIEvents.removeAll(keepingCapacity: false)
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
        let recorder = observabilityRecorder
        replaceTask(.rawPrune, with: Task.detached(priority: .utility) {
            func runStep(_ label: String, onSuccess: (String) -> Void, onError: (String) -> Void, _ work: () throws -> String) {
                do { onSuccess("\(label) completed: \(try work())") }
                catch { onError("\(label) failed: \(ObsSanitizer.sanitizeText(error.localizedDescription, maxLength: 256))") }
            }
            runStep("Startup raw capture prune", onSuccess: { ObsLog.database.info("\($0, privacy: .public)") }, onError: { ObsLog.database.error("\($0, privacy: .public)") }) {
                let r = try db.pruneOldCleanRawCaptures(olderThanDays: 14, keepLatestClean: 20)
                return "pruned=\(r.pruned_count), reclaimed_bytes=\(r.reclaimed_bytes), preserved=\(r.preserved_anomalous_count), kept_clean=\(r.kept_latest_clean_count)"
            }
            guard !Task.isCancelled else { return }
            runStep("Startup stale temp attachment sweep", onSuccess: { ObsLog.attachments.info("\($0, privacy: .public)") }, onError: { ObsLog.attachments.error("\($0, privacy: .public)") }) {
                let removed = db.attachmentStore.sweepStaleTempFiles()
                return "removed=\(removed)"
            }
            guard !Task.isCancelled else { return }
            runStep("Startup WAL passive checkpoint", onSuccess: { ObsLog.database.info("\($0, privacy: .public)") }, onError: { ObsLog.database.error("\($0, privacy: .public)") }) {
                let t0 = RuntimePerfSampler.monotonicUptimeNanoseconds()
                let r = try db.checkpointWALPassive()
                let ms = Double(RuntimePerfSampler.monotonicUptimeNanoseconds() &- t0) / 1_000_000.0
                recorder?.recordWALCheckpoint(result: r, durationMs: ms)
                return "busy=\(r.busy), frames=\(r.checkpointed_frames)/\(r.log_frames), wal_bytes=\(r.wal_bytes_before)->\(r.wal_bytes_after)"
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
        let (_, storageDrafts) = RuntimePerfSampler.shared.sampleDatabaseStorage(
            databasePath: databasePath, sessionId: sessionId
        )
        drafts.append(contentsOf: storageDrafts)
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
        case .practice, .settings: break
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
        recorder.recordViewRender(view: component, durationMs: elapsedMs, minThresholdMs: 50.0, extra: extra)
    }

    private func applyLoadedPayload(_ payload: (snapshot: DashboardSnapshot, prepared: DashboardPreparedModel)) {
        needsDashboardRefreshOnActivation = false
        dashboardStore.apply(
            snapshot: payload.snapshot,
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
        else if fetchedDashboard { dashboardStore.markInitialLoadComplete() }
        else {
            if _selectedTab == .dashboard { refreshDashboardSnapshotOnly(using: db) } else { needsDashboardRefreshOnActivation = true }
        }
        bumpReviewAndClips(bumpClips: bumpClips)
        if let err = outcome.readError {
            showRetryableRefreshError(errorPrefix, error: err, sourceModule: "database_refresh")
        }
    }

    private static func errorCategory(forSourceModule sourceModule: String) -> ObsErrorCategory {
        let lower = sourceModule.lowercased()
        if lower.contains("database") || lower.contains("db") || lower.contains("clip") || lower.contains("drill") {
            return .database
        }
        if lower.contains("capture") || lower.contains("parser") { return .capture }
        if lower.contains("audio") { return .audio }
        if lower.contains("media") || lower.contains("image") { return .media }
        if lower.contains("auth") || lower.contains("login") { return .auth }
        if lower.contains("web") || lower.contains("network") { return .network }
        return .unknown
    }

    private func showRetryableRefreshError(_ prefix: String, error: String, sourceModule: String) {
        observabilityRecorder?.recordError(
            category: .database, source: sourceModule, operation: "refresh_database", code: "refresh_failed", message: error
        )
        showNotice("\(prefix)：\(error)", kind: .error, sourceModule: sourceModule, actionTitle: "重试") { [weak self] in
            self?.observabilityRecorder?.recordRecovery(
                category: .database, source: sourceModule, action: .retry, operation: "refresh_database",
                code: "refresh_failed", message: error
            )
            self?.refreshActiveSurface()
        }
    }

    private func bumpReviewAndClips(bumpClips: Bool = true) {
        reviewStore.applyRefresh(publishImmediately: _selectedTab == .review)
        if bumpClips { clipsStore.bump(publishImmediately: _selectedTab == .clips) }
    }

    public func retryDatabaseInitialization() {
        guard !isDatabaseLoading else { return }
        if let err = dbInitError {
            observabilityRecorder?.recordRecovery(
                category: .database, source: "database_init", action: .retry, operation: "db_open",
                code: "db_open_failed", message: err
            )
        }
        setDatabaseLifecycle(manager: databaseManager, error: nil, isLoading: true)
        startInitialDatabaseLoad(existingDB: databaseManager)
    }

    func revealDataDirectoryInFinder() {
        if let err = dbInitError {
            observabilityRecorder?.recordRecovery(
                category: .database, source: "database_init", action: .manualInspect, operation: "db_open",
                code: "db_open_failed", message: err
            )
        }
        let dbURL = URL(fileURLWithPath: databasePath)
        let dataDir = dbURL.deletingLastPathComponent()
        if FileManager.default.fileExists(atPath: dbURL.path) { NSWorkspace.shared.activateFileViewerSelecting([dbURL]) }
        else { NSWorkspace.shared.open(FileManager.default.fileExists(atPath: dataDir.path) ? dataDir : dataDir.deletingLastPathComponent()) }
    }

    func copyDatabasePathToPasteboard() {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(databasePath, forType: .string)
        showNotice("已复制数据库路径", kind: .info, sourceModule: "database_init")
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
                            self.observabilityRecorder?.recordError(
                                category: .database, source: "database_init", operation: "db_open",
                                code: "db_open_failed", error: error, message: sanitized
                            )
                            self.observabilityRecorder?.recordEdgeState(
                                kind: .emptyDB, screen: "database_init_error", detail: "db_open_failed"
                            )
                            self.dashboardStore.markInitialLoadComplete()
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

    public func showNotice(
        _ message: String, kind: DSStatusPill.Kind = .info, sourceModule: String = "workbench",
        actionTitle: String? = nil, onAction: (@MainActor @Sendable () -> Void)? = nil
    ) {
        let trimmed = message.trimmingCharacters(in: .whitespacesAndNewlines)
        if kind == .error, !trimmed.isEmpty {
            let sanitized = ObsSanitizer.sanitizeText(trimmed, maxLength: 256)
            let category = Self.errorCategory(forSourceModule: sourceModule)
            if let recorder = observabilityRecorder {
                recorder.recordError(
                    category: category, source: sourceModule, operation: "show_notice",
                    code: "notice_error", message: sanitized, extra: ["source_module": sourceModule]
                )
            } else {
                category.logger.error("[\(sourceModule, privacy: .public)] \(sanitized, privacy: .public)")
                recordUI(
                    .uiError, entityType: sourceModule, entityId: "notice_error",
                    meta: [
                        "category": category.rawValue, "operation": "show_notice",
                        "source_module": sourceModule, "source": sourceModule,
                        "code": "notice_error", "message": sanitized,
                    ]
                )
            }
        }
        toastStore.showNotice(message, kind: kind, actionTitle: actionTitle, onAction: onAction)
    }
    func dismissNotice() { toastStore.dismissNotice() }

    public func refreshFromDatabase(force: Bool, warmResume: (startUptime: TimeInterval, awaySec: Double)? = nil) {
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
            guard let outcome: (changed: Bool, fetch: RefreshFetchOutcome) = try? await db.performAsync(qos: .userInitiated, { db in
                let token = db.databaseChangeToken()
                guard DatabaseManager.hasExternalChange(from: previousToken, to: token) else {
                    return (false, RefreshFetchOutcome(token: token))
                }
                let fetch = shouldFetchDashboardNow ? Self.fetchDashboardBundle(from: db, forcedSkill: forcedSkill) : RefreshFetchOutcome(token: token)
                return (true, fetch)
            }), let self, !Task.isCancelled else { return }

            guard outcome.changed, self.refreshGeneration == expectedGen else {
                if self.refreshGeneration == expectedGen {
                    self.adoptLocalWriteChangeToken(outcome.fetch.token)
                }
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
        refreshingStore.set(true)
        if fetchDashboardNow { needsDashboardRefreshOnActivation = false }
        replaceTask(.foreground, with: nil)
        replaceTask(.tokenSync, with: nil)

        let startNs = RuntimePerfSampler.monotonicUptimeNanoseconds()
        let traceSpan = observabilityRecorder?.startTrace(
            name: "workbench_refresh", kind: .dbQuery,
            attributes: ["mode": "strong", "fetched_dashboard": fetchDashboardNow ? "1" : "0"],
            persistPerfSample: true, minPersistMs: 25.0
        )
        replaceTask(.refresh, with: Task { @MainActor [weak self] in
            var ended = false
            defer {
                if !ended { _ = traceSpan?.end(status: .cancelled) }
                if let self, self.refreshGeneration == generation {
                    self.isStrongRefreshInFlight = false
                    self.refreshingStore.set(false)
                }
            }
            guard let outcome = try? await db.performAsync(qos: .userInitiated, { db in
                let dbSpan = traceSpan?.child(
                    name: fetchDashboardNow ? "fetch_dashboard_bundle" : "fetch_change_token",
                    kind: .dbQuery, metricName: ObsPerfMetricName.dbQueryMs,
                    persistPerfSample: true, minPersistMs: 25.0
                )
                let res = fetchDashboardNow
                    ? Self.fetchDashboardBundle(from: db, forcedSkill: forcedSkill)
                    : RefreshFetchOutcome(token: db.databaseChangeToken())
                _ = dbSpan?.end(status: res.readError == nil ? .ok : .error)
                return res
            }), let self, !Task.isCancelled, self.refreshGeneration == generation else { return }

            let elapsedMs = Double(RuntimePerfSampler.monotonicUptimeNanoseconds() &- startNs) / 1_000_000.0
            ended = true
            _ = traceSpan?.end(status: outcome.readError == nil ? .ok : .error)
            self.recordSlowRenderIfNeeded(
                component: "dashboard_refresh", elapsedMs: elapsedMs,
                extra: ["mode": "strong", "fetched_dashboard": fetchDashboardNow ? "1" : "0"]
            )
            self.isStrongRefreshInFlight = false
            self.refreshingStore.set(false)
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
        needsDashboardRefreshOnActivation = true
        clipsStore.bump(publishImmediately: _selectedTab == .clips)
        observabilityRecorder?.recordFunnelTransition(from: _selectedTab.funnelStage, to: .clips, trigger: "external_clip_saved")
        if let db = databaseManager { syncChangeTokenSilently(using: db) }
    }

    func notifyExternalClipRemoved() {
        needsDashboardRefreshOnActivation = true
        clipsStore.bump(publishImmediately: _selectedTab == .clips)
        if let db = databaseManager { syncChangeTokenSilently(using: db) }
    }

    func notifyCaptureSaved(skill: Skill, fingerprint: String?) {
        observabilityRecorder?.recordFunnelTransition(
            from: .practice, to: .capture, trigger: "capture_saved",
            entityId: fingerprint?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false ? fingerprint : skill.rawValue,
            extra: ["skill": skill.rawValue]
        )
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
        let traceSpan = observabilityRecorder?.startTrace(
            name: "dashboard_snapshot_refresh", kind: .dbQuery,
            attributes: ["mode": "snapshot_only"], persistPerfSample: true, minPersistMs: 25.0
        )
        replaceTask(.dashboard, with: Task { @MainActor [weak self] in
            var ended = false
            defer { if !ended { _ = traceSpan?.end(status: .cancelled) } }
            guard let outcome = try? await db.performAsync(qos: qos, { Self.fetchDashboardBundle(from: $0, forcedSkill: forcedSkill) }),
                  let self, !Task.isCancelled, self.dashboardRefreshGeneration == gen, self.refreshGeneration == expectedRefreshGen
            else { return }
            let elapsedMs = Double(RuntimePerfSampler.monotonicUptimeNanoseconds() &- startNs) / 1_000_000.0
            ended = true
            _ = traceSpan?.end(status: outcome.readError == nil ? .ok : .error)
            self.recordSlowRenderIfNeeded(component: "dashboard_prepared_model", elapsedMs: outcome.preparedBuildMs)
            self.recordSlowRenderIfNeeded(component: "dashboard_refresh", elapsedMs: elapsedMs, extra: ["mode": "snapshot_only"])
            self.adoptLocalWriteChangeToken(outcome.token)
            if let payload = outcome.payload { self.applyLoadedPayload(payload) }
            else {
                self.dashboardStore.markInitialLoadComplete()
                if let err = outcome.readError {
                    self.showRetryableRefreshError("刷新总览数据失败", error: err, sourceModule: "dashboard")
                }
            }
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

    public func openPracticeFromDashboard(skill: Skill) {
        recordUI(
            .dashboardAction, entityType: "dashboard_practice", entityId: skill.rawValue,
            meta: ["action": "open_practice", "skill": skill.rawValue]
        )
        webController.openCambridgePractice(skill: skill)
        pendingFunnelTransition = (.practice, "dashboard_skill", skill.rawValue, ["skill": skill.rawValue])
        selectedTab = .practice
    }

    public func openPracticePendingCaptures() {
        recordUI(
            .dashboardAction, entityType: "dashboard_practice", entityId: "pending_captures",
            meta: ["action": "open_pending_captures"]
        )
        pendingFunnelTransition = (.capture, "pending_capture_notice", "pending_captures", nil)
        selectedTab = .practice
    }

    public func openPendingReviewItem(_ item: DashboardPendingReviewItem) {
        var meta: [String: String] = [
            "action": "open_pending_review",
            "skill": item.skill.rawValue,
            "kind": item.kind.rawValue,
            "record_id": "\(item.targetRecordId)",
        ]
        if let part = item.targetPreferredPart { meta["preferred_part"] = "\(part)" }
        recordUI(.dashboardAction, entityType: "dashboard_pending_review", entityId: item.id, meta: meta)
        applyReviewTargetNavigation(skill: item.skill, recordId: item.targetRecordId, part: item.targetPreferredPart)
        pendingFunnelTransition = (.review, "pending_review_\(item.kind.rawValue)", "\(item.targetRecordId)", ["skill": item.skill.rawValue])
        selectedTab = .review
    }

    public func openClipsFromDashboard() {
        recordUI(.dashboardAction, entityType: "dashboard_clip_loop", entityId: "clips", meta: ["action": "open_clips"])
        pendingFunnelTransition = (.clips, "clip_loop_row", "clips", nil)
        selectedTab = .clips
        refreshFromDatabase(force: false)
    }

    private func applyReviewTargetNavigation(skill: Skill, recordId: Int64, part: Int?) {
        let segment = ReviewSegment(rawValue: skill.rawValue) ?? .listening
        hangContextBox.withLock { $0.segment = segment.rawValue }
        reviewStore.updateNavigation(
            segment: segment,
            listeningErrorFilter: skill == .listening ? .some(nil) : nil,
            readingErrorFilter: skill == .reading ? .some(nil) : nil,
            targetRecordId: recordId, preferredPart: part, hasExplicitTarget: true, emitNavigationRequest: true
        )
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
            trendPoints: []
        )
    }
}

private extension DashboardSnapshot {
    nonisolated func replacing(diagnostics: DashboardDiagnostics? = nil) -> DashboardSnapshot {
        DashboardSnapshot(
            config: config, countdownDays: countdownDays, overallResult: overallResult, trendPoints: trendPoints,
            diagnostics: diagnostics ?? self.diagnostics, closedLoop: closedLoop
        )
    }
}
