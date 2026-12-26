import AppKit
import IELTSData
import SwiftUI

public enum ReviewSegment: String, CaseIterable, Identifiable, Sendable {
    case listening, reading, writing, speaking
    public var id: String { rawValue }
    public var title: String {
        switch self {
        case .listening: "听力"
        case .reading: "阅读"
        case .writing: "写作"
        case .speaking: "口语"
        }
    }
}

public struct ReviewNavigationRequest: Equatable, Sendable {
    public let nonce: UInt64
    public let segment: ReviewSegment
    public let targetRecordId: Int64?
    public let preferredPart: Int?
    public let hasExplicitTarget: Bool

    public init(
        nonce: UInt64, segment: ReviewSegment, targetRecordId: Int64?,
        preferredPart: Int? = nil, hasExplicitTarget: Bool
    ) {
        self.nonce = nonce
        self.segment = segment
        self.targetRecordId = targetRecordId
        self.preferredPart = preferredPart
        self.hasExplicitTarget = hasExplicitTarget
    }
}

struct ReviewPartFocusRequest: Equatable, Sendable {
    let nonce: UInt64
    let logId: Int64
    let part: Int
}

private struct ActiveReviewRecord: Equatable {
    let segment: ReviewSegment
    let recordId: Int64

    var entityType: String {
        switch segment {
        case .listening, .reading: "practice_log"
        case .writing: "writing_submission"
        case .speaking: "speaking_session"
        }
    }

    var entityId: String { "\(segment.rawValue):\(recordId)" }
}

private struct SegmentRecordStore<Record: Identifiable> where Record.ID == Int64 {
    var records: [Record] = []
    var byId: [Int64: Record] = [:]
    var selectedId: Int64?

    var selected: Record? { selectedId.flatMap { byId[$0] } ?? records.first }
    func contains(_ id: Int64) -> Bool { byId[id] != nil }

    mutating func replace(with fetched: [Record]) {
        records = fetched
        byId = Dictionary(uniqueKeysWithValues: fetched.map { ($0.id, $0) })
    }
}

@MainActor
private final class ReviewDwellTracker {
    private weak var recorder: ObservabilityRecorder?
    private var currentRecord: ActiveReviewRecord?
    private var currentSegment: ReviewSegment?
    private var recordClock = ActiveUptimeClock()
    private var segmentClock = ActiveUptimeClock()
    private var reportedEmptySegments: Set<ReviewSegment> = []
    private let foregroundObserver = ForegroundDwellObserver()

    func attach(recorder: ObservabilityRecorder?) {
        self.recorder = recorder
        foregroundObserver.attach(
            onForegroundChanged: { [weak self] in self?.syncClock() },
            onTerminate: { [weak self] in
                self?.closeCurrentSegment(reason: "app_terminate")
                self?.closeCurrent(reason: "app_terminate")
            }
        )
    }

    func detach() {
        closeCurrentSegment(reason: "view_disappear")
        closeCurrent(reason: "view_disappear")
        reportedEmptySegments.removeAll(keepingCapacity: false)
        foregroundObserver.detach()
    }

    func sync(
        recorder: ObservabilityRecorder?, isTabActive: Bool,
        segment: ReviewSegment, record: ActiveReviewRecord?, reason: String
    ) {
        self.recorder = recorder
        syncSegment(isTabActive: isTabActive, segment: segment, reason: reason)
        let effective = isTabActive ? record : nil
        if effective == currentRecord {
            syncClock()
            return
        }
        closeCurrent(reason: reason)
        guard let next = effective else { return }
        currentRecord = next
        recordClock.reset(isCounting: foregroundObserver.isForegroundActive)
        recorder?.recordUIEvent(
            type: .testOpen, entityType: next.entityType, entityId: next.entityId,
            meta: ["skill": next.segment.rawValue, "reason": reason]
        )
    }

    private func syncSegment(isTabActive: Bool, segment: ReviewSegment, reason: String) {
        let effective: ReviewSegment? = isTabActive ? segment : nil
        if effective == currentSegment {
            syncClock()
            return
        }
        closeCurrentSegment(reason: reason)
        guard let next = effective else { return }
        currentSegment = next
        segmentClock.reset(isCounting: foregroundObserver.isForegroundActive)
        recorder?.recordScreenImpression(
            screen: "review.\(next.rawValue)", tab: "review", segment: next.rawValue,
            extra: ["phase": "enter", "reason": reason]
        )
    }

    func recordEmptySegmentIfNeeded(_ segment: ReviewSegment, isEmpty: Bool, recorder: ObservabilityRecorder?) {
        if !isEmpty {
            reportedEmptySegments.remove(segment)
            return
        }
        guard reportedEmptySegments.insert(segment).inserted else { return }
        recorder?.recordEdgeState(
            kind: .untestedSkill, screen: "review.\(segment.rawValue)", detail: "empty_skill_history",
            extra: ["skill": segment.rawValue]
        )
    }

    private func syncClock() {
        let now = ProcessInfo.processInfo.systemUptime
        let isForegroundCounting = foregroundObserver.isForegroundActive
        recordClock.sync(isCounting: currentRecord != nil && isForegroundCounting, now: now)
        segmentClock.sync(isCounting: currentSegment != nil && isForegroundCounting, now: now)
    }

    private func closeCurrentSegment(reason: String) {
        guard let active = currentSegment else { return }
        let durationMs = segmentClock.finishDurationMs()
        currentSegment = nil
        recorder?.recordScreenImpression(
            screen: "review.\(active.rawValue)", tab: "review", segment: active.rawValue,
            dwellMs: durationMs, extra: ["phase": "leave", "reason": reason]
        )
    }

    func closeCurrent(reason: String) {
        guard let active = currentRecord else { return }
        let durationMs = recordClock.finishDurationMs()
        currentRecord = nil
        recorder?.recordUIEvent(
            type: .testLeave, entityType: active.entityType, entityId: active.entityId, durationMs: durationMs,
            meta: ["skill": active.segment.rawValue, "reason": reason]
        )
    }
}

public struct ReviewView: View {
    private let databaseManager: DatabaseManager
    @Binding private var selectedSegment: ReviewSegment
    @Binding private var listeningErrorFilter: String?
    @Binding private var readingErrorFilter: String?
    private let refreshToken: Int
    private let isActive: Bool
    private let navigationRequest: ReviewNavigationRequest?
    private let observabilityRecorder: ObservabilityRecorder?
    private let onDataMutated: () -> Void
    private let onClipSaved: (() -> Void)?
    private let onClipRemoved: (() -> Void)?
    private let onShowNotice: ((_ message: String, _ kind: DSStatusPill.Kind) -> Void)?

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Namespace private var segmentTabNamespace

    @State private var listeningOnlyWrong = true
    @State private var readingOnlyWrong = true

    @State private var listeningStore = SegmentRecordStore<PracticeLog>()
    @State private var readingStore = SegmentRecordStore<PracticeLog>()
    @State private var writingStore = SegmentRecordStore<WritingSubmissionSummary>()
    @State private var speakingStore = SegmentRecordStore<SpeakingSessionSummary>()
    @State private var loadedWritingSubmission: WritingSubmission?
    @State private var loadedSpeakingSession: SpeakingSession?
    @State private var writingDetailCache = ReviewDetailCache<WritingSubmission>(capacity: 12)
    @State private var speakingDetailCache = ReviewDetailCache<SpeakingSession>(capacity: 12)
    @State private var writingDetailFailedId: Int64?
    @State private var speakingDetailFailedId: Int64?
    @State private var cachedMenuNodesBySegment: [ReviewSegment: [ReviewRecordMenuNode]] = [:]
    @State private var drillProgressBySegment: [ReviewSegment: [Int64: ReviewDrillProgressSummary]] = [:]
    @State private var activeVerification: ReviewVerificationRequest?

    @StateObject private var writingRightTabBox = UnobservedBox(SubjectiveReviewRightTabStore())
    @StateObject private var speakingRightTabBox = UnobservedBox(SubjectiveReviewRightTabStore())
    @StateObject private var memoryEvictionBox = UnobservedBox<ViewsMemoryEvictionToken?>(nil)

    @State private var mountedSegments: Set<ReviewSegment>
    @State private var loadedSegments: Set<ReviewSegment> = []
    @State private var dirtySegments: Set<ReviewSegment> = []
    @State private var failedSegments: Set<ReviewSegment> = []
    @State private var pendingRefreshWhenActive = false
    @State private var childRefreshToken = 0
    @State private var taskGates: [String: ReviewTaskGate] = [:]
    @State private var lastAppliedNavigationNonce: UInt64 = 0
    @State private var pendingNavigationRequest: ReviewNavigationRequest?
    @State private var partFocusRequests: [Skill: ReviewPartFocusRequest] = [:]
    @State private var dwellTracker = ReviewDwellTracker()
    @State private var telemetryCoordinator = ReviewTelemetryCoordinator()

    public init(
        databaseManager: DatabaseManager, selectedSegment: Binding<ReviewSegment>,
        listeningErrorFilter: Binding<String?>, readingErrorFilter: Binding<String?>,
        refreshToken: Int, isActive: Bool = true, navigationRequest: ReviewNavigationRequest? = nil,
        observabilityRecorder: ObservabilityRecorder? = nil, onDataMutated: @escaping () -> Void,
        onClipSaved: (() -> Void)? = nil, onClipRemoved: (() -> Void)? = nil,
        onShowNotice: ((_ message: String, _ kind: DSStatusPill.Kind) -> Void)? = nil
    ) {
        self.databaseManager = databaseManager
        _selectedSegment = selectedSegment
        _listeningErrorFilter = listeningErrorFilter
        _readingErrorFilter = readingErrorFilter
        self.refreshToken = refreshToken
        self.isActive = isActive
        self.navigationRequest = navigationRequest
        self.observabilityRecorder = observabilityRecorder
        self.onDataMutated = onDataMutated
        self.onClipSaved = onClipSaved
        self.onClipRemoved = onClipRemoved
        self.onShowNotice = onShowNotice
        _mountedSegments = State(initialValue: [selectedSegment.wrappedValue])
    }

    private var activeRecordKey: ActiveReviewRecord? {
        switch selectedSegment {
        case .listening: listeningStore.selected.map { .init(segment: .listening, recordId: $0.id) }
        case .reading: readingStore.selected.map { .init(segment: .reading, recordId: $0.id) }
        case .writing: writingStore.selected.map { .init(segment: .writing, recordId: $0.id) }
        case .speaking: speakingStore.selected.map { .init(segment: .speaking, recordId: $0.id) }
        }
    }

    private var activeRecordEntityContext: [String: String] {
        var ctx: [String: String] = ["skill": selectedSegment.rawValue]
        if let active = activeRecordKey {
            switch active.segment {
            case .listening, .reading: ctx["log_id"] = "\(active.recordId)"
            case .writing: ctx["submission_id"] = "\(active.recordId)"
            case .speaking: ctx["speaking_session_id"] = "\(active.recordId)"
            }
        }
        return ctx
    }

    private var isBrowseVisible: Bool { activeVerification == nil }
    private var isBrowseActive: Bool { isActive && isBrowseVisible }

    private var currentDrillProgress: ReviewDrillProgressSummary? {
        guard let key = activeRecordKey else { return nil }
        return drillProgressBySegment[key.segment]?[key.recordId]
    }

    private var hasActiveVerificationControl: Bool {
        (currentDrillProgress?.totalCount ?? 0) > 0
    }

    private func skillForSegment(_ segment: ReviewSegment) -> Skill {
        switch segment {
        case .listening: .listening
        case .reading: .reading
        case .writing: .writing
        case .speaking: .speaking
        }
    }

    private func needsSegmentReload(_ s: ReviewSegment) -> Bool { !loadedSegments.contains(s) || dirtySegments.contains(s) }

    private func syncActiveRecordDwell(reason: String) {
        dwellTracker.sync(
            recorder: observabilityRecorder, isTabActive: isBrowseActive,
            segment: selectedSegment, record: activeRecordKey, reason: reason
        )
    }

    private func dismissTransientOverlays() {
        DesktopMenuManager.shared.closeActiveMenu(animated: false)
        LocalDictionaryPopoverPresenter.shared.dismiss()
    }

    private func selectRecord(
        _ id: Int64, in segment: ReviewSegment, partFocus: ReviewPartFocusRequest? = nil, cancelObjectiveFocusGate: Bool = false
    ) {
        if cancelObjectiveFocusGate { taskGates["focus-\(segment.rawValue)"]?.cancel() }
        switch segment {
        case .listening:
            listeningStore.selectedId = id
            partFocusRequests[.listening] = partFocus
        case .reading:
            readingStore.selectedId = id
            partFocusRequests[.reading] = partFocus
        case .writing:
            let previousSelectedId = writingStore.selected?.id
            writingStore.selectedId = id
            writingDetailFailedId = nil
            if selectedSegment == .writing, let previousSelectedId, previousSelectedId != id {
                telemetryCoordinator.beginRecordNavigation(segment: .writing, fromRecordId: previousSelectedId, toRecordId: id)
            }
            if writingStore.contains(id) {
                if loadedWritingSubmission?.id == id {
                    taskGates["detail-writing"]?.cancel()
                    scheduleDeferredPendingNavigationCompletion(segment: .writing, recordId: id)
                } else {
                    loadWritingDetailAsync(for: id)
                }
            }
        case .speaking:
            let previousSelectedId = speakingStore.selected?.id
            speakingStore.selectedId = id
            speakingDetailFailedId = nil
            if selectedSegment == .speaking, let previousSelectedId, previousSelectedId != id {
                telemetryCoordinator.beginRecordNavigation(segment: .speaking, fromRecordId: previousSelectedId, toRecordId: id)
            }
            if speakingStore.contains(id) {
                if loadedSpeakingSession?.id == id {
                    taskGates["detail-speaking"]?.cancel()
                    scheduleDeferredPendingNavigationCompletion(segment: .speaking, recordId: id)
                } else {
                    loadSpeakingDetailAsync(for: id)
                }
            }
        }
        rebuildCachedMenuNodes(for: segment)
    }

    public var body: some View {
        applyFilterObservers(
            to: applyNavigationObservers(
                to: applyLifecycleObservers(to: reviewRootStack)
            )
        )
    }

    private var reviewRootStack: some View {
        ZStack {
            browseLayer
            verificationOverlayLayer
        }
        .background(DS.Color.canvas)
        .environment(\.observabilityRecorder, observabilityRecorder)
    }

    private var browseLayer: some View {
        let browseVisible = isBrowseVisible
        let browseActive = isBrowseActive
        return VStack(spacing: 0) {
            toolbar
                .obsScreen("review.shell")
                .obsEntityContext(activeRecordEntityContext)
            contentArea.frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .background(DS.Color.canvas)
        .obsScreen("review.shell")
        .opacity(browseVisible ? 1 : 0)
        .allowsHitTesting(browseVisible)
        .accessibilityHidden(!browseVisible)
        .environment(\.isIntentRevealActive, browseActive)
        .zIndex(0)
    }

    private var verificationOverlayLayer: some View {
        let verificationActive = isActive && activeVerification != nil
        return ZStack {
            if let request = activeVerification {
                ReviewVerificationSprintView(
                    databaseManager: databaseManager,
                    request: request,
                    isActive: verificationActive,
                    observabilityRecorder: observabilityRecorder,
                    onProgressChanged: { handleVerificationProgressChanged(for: request.segment) },
                    onShowNotice: onShowNotice,
                    onExit: exitVerification
                )
                .id(request.id)
                .environment(\.isIntentRevealActive, verificationActive)
                .transition(.opacity)
            }
        }
        .allowsHitTesting(activeVerification != nil)
        .animation(reduceMotion ? nil : .easeOut(duration: 0.20), value: activeVerification != nil)
        .zIndex(1)
    }

    private func applyLifecycleObservers<Content: View>(to content: Content) -> some View {
        content
            .onAppear(perform: handleAppear)
            .onDisappear(perform: handleDisappear)
            .onChange(of: navigationRequest) { _, next in applyNavigationRequestIfNeeded(next) }
            .onChange(of: isActive) { _, active in handleActiveChange(active) }
            .onChange(of: refreshToken) { _, _ in handleRefreshTokenChange() }
    }

    private func applyNavigationObservers<Content: View>(to content: Content) -> some View {
        content
            .onChange(of: selectedSegment) { oldSegment, newSegment in
                handleSegmentChange(from: oldSegment, to: newSegment)
            }
            .onChange(of: activeRecordKey) { oldKey, newKey in
                handleActiveRecordKeyChange(from: oldKey, to: newKey)
            }
            .onChange(of: activeVerification) { _, next in
                syncActiveRecordDwell(reason: next == nil ? "verification_exit" : "verification_enter")
            }
            .onChange(of: writingStore.selectedId) { _, _ in writingRightTabBox.value.reset() }
            .onChange(of: speakingStore.selectedId) { _, _ in speakingRightTabBox.value.reset() }
    }

    private func applyFilterObservers<Content: View>(to content: Content) -> some View {
        content
            .onChange(of: listeningErrorFilter) { _, _ in handleFilterFocus(.listening, reloadIfUnloaded: true) }
            .onChange(of: listeningOnlyWrong) { _, _ in handleFilterFocus(.listening, reloadIfUnloaded: false) }
            .onChange(of: readingErrorFilter) { _, _ in handleFilterFocus(.reading, reloadIfUnloaded: true) }
            .onChange(of: readingOnlyWrong) { _, _ in handleFilterFocus(.reading, reloadIfUnloaded: false) }
    }

    private func handleAppear() {
        mountedSegments.insert(selectedSegment)
        if memoryEvictionBox.value == nil {
            memoryEvictionBox.value = ViewsMemoryCacheRegistry.shared.registerMainActorEvictionHandler {
                if mountedSegments.count > 1 || mountedSegments != [selectedSegment] { mountedSegments = [selectedSegment] }
                writingDetailCache.removeAll()
                speakingDetailCache.removeAll()
                if selectedSegment != .writing {
                    loadedWritingSubmission = nil
                    writingDetailFailedId = nil
                }
                if selectedSegment != .speaking {
                    loadedSpeakingSession = nil
                    speakingDetailFailedId = nil
                }
            }
        }
        dwellTracker.attach(recorder: observabilityRecorder)
        applyNavigationRequestIfNeeded(navigationRequest)
        if isActive {
            if needsSegmentReload(selectedSegment) { reloadSegmentDataAsync(selectedSegment, autoFocusErrorFilter: true) }
        } else {
            pendingRefreshWhenActive = true
            dirtySegments.insert(selectedSegment)
        }
        syncActiveRecordDwell(reason: "appear")
    }

    private func handleDisappear() {
        memoryEvictionBox.value?.cancel()
        memoryEvictionBox.value = nil
        dwellTracker.detach()
        telemetryCoordinator.cancelPendingNavigation()
        taskGates.values.forEach { $0.cancel() }
        taskGates.removeAll()
    }

    private func handleActiveChange(_ active: Bool) {
        syncActiveRecordDwell(reason: active ? "tab_active" : "tab_inactive")
        guard active else {
            dismissTransientOverlays()
            return
        }
        mountedSegments.insert(selectedSegment)
        applyNavigationRequestIfNeeded(navigationRequest)
        activateSegmentIfNeeded(selectedSegment, consumePendingRefresh: true)
    }

    private func handleRefreshTokenChange() {
        writingDetailCache.removeAll()
        speakingDetailCache.removeAll()
        markInactiveLoadedSegmentsDirty(except: selectedSegment)
        pendingRefreshWhenActive = !isActive
        if isActive {
            childRefreshToken &+= 1
            reloadSegmentDataAsync(selectedSegment, autoFocusErrorFilter: false)
        } else { dirtySegments.insert(selectedSegment) }
    }

    private func handleSegmentChange(from oldSegment: ReviewSegment, to newSegment: ReviewSegment) {
        telemetryCoordinator.beginSegmentNavigation(from: oldSegment, to: newSegment)
        mountedSegments.insert(newSegment)
        dismissTransientOverlays()
        if let window = NSApp.keyWindow, window.firstResponder is NSView { window.makeFirstResponder(nil) }
        syncActiveRecordDwell(reason: "segment_switch")
        guard isActive else {
            telemetryCoordinator.cancelPendingNavigation()
            pendingRefreshWhenActive = true
            return
        }
        activateSegmentIfNeeded(newSegment, consumePendingRefresh: false)
    }

    private func handleActiveRecordKeyChange(from oldKey: ActiveReviewRecord?, to newKey: ActiveReviewRecord?) {
        if let oldKey, let newKey, oldKey.segment == newKey.segment, oldKey.recordId != newKey.recordId,
           newKey.segment == .listening || newKey.segment == .reading {
            telemetryCoordinator.beginRecordNavigation(
                segment: newKey.segment, fromRecordId: oldKey.recordId, toRecordId: newKey.recordId
            )
            scheduleDeferredPendingNavigationCompletion(segment: newKey.segment, recordId: newKey.recordId)
        }
        syncActiveRecordDwell(reason: "record_switch")
    }

    private func activateSegmentIfNeeded(_ segment: ReviewSegment, consumePendingRefresh: Bool) {
        let shouldReload = (consumePendingRefresh && pendingRefreshWhenActive)
            || needsSegmentReload(segment)
            || (pendingNavigationRequest?.segment == segment && needsReloadForPendingNavigation())
        if shouldReload {
            if consumePendingRefresh && pendingRefreshWhenActive {
                pendingRefreshWhenActive = false
                childRefreshToken &+= 1
                markInactiveLoadedSegmentsDirty(except: segment)
            }
            reloadSegmentDataAsync(segment, autoFocusErrorFilter: !isExplicitNavigationActive(for: segment))
        } else {
            switch segment {
            case .listening, .reading:
                scheduleDeferredPendingNavigationCompletion(segment: segment)
            case .writing:
                if let id = writingStore.selected?.id {
                    if loadedWritingSubmission?.id != id {
                        loadWritingDetailAsync(for: id)
                    } else {
                        scheduleDeferredPendingNavigationCompletion(segment: .writing, recordId: id)
                    }
                } else {
                    scheduleDeferredPendingNavigationCompletion(segment: .writing)
                }
            case .speaking:
                if let id = speakingStore.selected?.id {
                    if loadedSpeakingSession?.id != id {
                        loadSpeakingDetailAsync(for: id)
                    } else {
                        scheduleDeferredPendingNavigationCompletion(segment: .speaking, recordId: id)
                    }
                } else {
                    scheduleDeferredPendingNavigationCompletion(segment: .speaking)
                }
            }
            if let pending = pendingNavigationRequest, pending.segment == segment {
                scheduleDeferredPendingNavigationClear(nonce: pending.nonce, segment: pending.segment)
            }
        }
    }

    private func scheduleDeferredPendingNavigationCompletion(
        segment: ReviewSegment,
        recordId: Int64? = nil
    ) {
        guard let pending = telemetryCoordinator.pendingNavigation,
              pending.segment == segment,
              let token = telemetryCoordinator.pendingNavigationToken else { return }
        if let recordId, let awaiting = pending.awaitingRecordId, awaiting != recordId {
            return
        }
        let coordinator = telemetryCoordinator
        let recorder = observabilityRecorder
        DispatchQueue.main.async {
            coordinator.completePendingNavigation(token: token, recorder: recorder)
        }
    }

    private func handleFilterFocus(_ skill: Skill, reloadIfUnloaded: Bool) {
        let segment: ReviewSegment = skill == .reading ? .reading : .listening
        let code = skill == .reading ? readingErrorFilter : listeningErrorFilter
        guard let code, !code.isEmpty else { return }
        if reloadIfUnloaded && isExplicitNavigationActive(for: segment) { return }
        guard isActive else {
            pendingRefreshWhenActive = true
            return
        }
        if reloadIfUnloaded && needsSegmentReload(segment) {
            reloadSegmentDataAsync(segment, autoFocusErrorFilter: true)
        } else {
            focusFirstLogMatchingAsync(skill: skill, errorCode: code)
        }
    }

    private var toolbar: some View {
        let hasRight = selectedSegment == .listening || selectedSegment == .reading || activeRecordKey != nil
        return ReviewToolbarLayout(gap: DS.Space.s3, maxLeadingWidth: 280) {
            ZStack(alignment: .leading) { recordMenuControl }
            FlatTabs(
                items: ReviewSegment.allCases, selection: $selectedSegment,
                namespace: segmentTabNamespace, indicatorID: "review-segment-pill", title: \.title
            )
            .obsControlId("review_segment_tabs")
            .fixedSize()
            ZStack(alignment: .trailing) {
                if hasRight { rightToolbarControls.transition(.opacity) } else { Color.clear.frame(width: 0, height: 1) }
            }
            .animation(reduceMotion ? nil : .easeOut(duration: DS.Motion.select), value: hasRight)
        }
        .padding(.horizontal, DS.Space.splitInset)
        .frame(maxWidth: .infinity)
        .frame(height: DS.Space.toolbarHeight)
        .background(DS.Color.canvas)
    }

    @ViewBuilder
    private var recordMenuControl: some View {
        if activeRecordKey != nil {
            DesktopMenuButton(
                title: currentRecordButtonTitle, chevron: .persistent, flushRail: .leading, maxWidth: nil,
                debugId: "review-record-menu", alignment: .leading, tooltip: currentRecordButtonTitle,
                nodes: buildRecordMenuNodes
            )
        } else if loadedSegments.contains(selectedSegment) {
            Text("暂无记录").font(DS.Font.body).foregroundStyle(DS.Color.inkSecondary).lineLimit(1).frame(height: DS.Space.buttonHeight)
        } else {
            Color.clear.frame(width: 1, height: DS.Space.buttonHeight)
        }
    }

    private var currentRecordButtonTitle: String {
        switch selectedSegment {
        case .listening: listeningStore.selected.map(ReviewRecordHierarchy.objectiveDisplayTitle(for:)) ?? "暂无记录"
        case .reading: readingStore.selected.map(ReviewRecordHierarchy.objectiveDisplayTitle(for:)) ?? "暂无记录"
        case .writing: writingStore.selected.map { ReviewRecordHierarchy.writingDisplayTitle(for: $0) } ?? "暂无记录"
        case .speaking: speakingStore.selected.map { ReviewRecordHierarchy.speakingDisplayTitle(for: $0) } ?? "暂无记录"
        }
    }

    private func computeRecordMenuNodes(for segment: ReviewSegment) -> [ReviewRecordMenuNode] {
        switch segment {
        case .listening:
            return ReviewRecordHierarchy.buildObjectiveMenu(
                logs: listeningStore.records, skill: .listening, selectedId: listeningStore.selected?.id
            )
        case .reading:
            return ReviewRecordHierarchy.buildObjectiveMenu(
                logs: readingStore.records, skill: .reading, selectedId: readingStore.selected?.id
            )
        case .writing:
            return ReviewRecordHierarchy.buildWritingMenu(
                summaries: writingStore.records, selectedId: writingStore.selected?.id
            )
        case .speaking:
            return ReviewRecordHierarchy.buildSpeakingMenu(
                summaries: speakingStore.records, selectedId: speakingStore.selected?.id
            )
        }
    }

    private func rebuildCachedMenuNodes(for segment: ReviewSegment) {
        cachedMenuNodesBySegment[segment] = computeRecordMenuNodes(for: segment)
    }

    private func buildRecordMenuNodes() -> [DesktopMenuNode] {
        let seg = selectedSegment
        let rawNodes = cachedMenuNodesBySegment[seg] ?? computeRecordMenuNodes(for: seg)
        let progressMap = drillProgressBySegment[seg] ?? [:]
        return Self.mapToDesktopMenuNodes(rawNodes, progressMap: progressMap) { id in
            pendingNavigationRequest = nil
            selectRecord(id, in: seg)
        }
    }

    private static func mapToDesktopMenuNodes(
        _ nodes: [ReviewRecordMenuNode],
        progressMap: [Int64: ReviewDrillProgressSummary],
        onSelect: @escaping (Int64) -> Void
    ) -> [DesktopMenuNode] {
        nodes.map { node in
            switch node {
            case .group(let id, let items):
                return .group(id: id, items: mapToDesktopMenuNodes(items, progressMap: progressMap, onSelect: onSelect))
            case .submenu(let id, let title, let trailingText, let isSelected, let preservesSingleChild, let children):
                return .submenu(
                    id: id, title: title, trailingText: trailingText, isSelected: isSelected,
                    preservesSingleChild: preservesSingleChild,
                    children: mapToDesktopMenuNodes(children, progressMap: progressMap, onSelect: onSelect)
                )
            case .item(let id, let title, let trailingText, let isSelected, let recordId):
                let decoratedTrailing: String? = {
                    if progressMap[recordId]?.isRecordPassed == true {
                        if let base = trailingText?.dsNonEmpty { return "\(base) · 已过" }
                        return "已过"
                    }
                    if progressMap[recordId]?.isAwaitingAgyReview == true {
                        if let base = trailingText?.dsNonEmpty { return "\(base) · 待评" }
                        return "待评"
                    }
                    return trailingText
                }()
                return .item(id: id, title: title, trailingText: decoratedTrailing, isSelected: isSelected) { onSelect(recordId) }
            }
        }
    }

    @ViewBuilder
    private var rightToolbarControls: some View {
        switch selectedSegment {
        case .listening, .reading:
            HStack(alignment: .center, spacing: DS.Space.s3) {
                DesktopMenuButton(
                    title: currentFilterButtonTitle, chevron: .persistent,
                    flushRail: hasActiveVerificationControl ? .none : .trailing,
                    debugId: "review-filter-menu", alignment: .trailing, tooltip: "筛选题目", nodes: buildFilterMenuNodes
                )
                verificationToolbarControl
            }
        case .writing:
            if let sub = writingStore.selected {
                HStack(alignment: .center, spacing: DS.Space.s3) {
                    ReviewSubjectiveScoreStripLeaf(
                        isGraded: sub.status == .graded, overall: sub.bandOverall,
                        criteria: [
                            (sub.taskType.primaryCriterionCode, sub.trScore),
                            ("CC", sub.ccScore), ("LR", sub.lrScore), ("GRA", sub.graScore),
                        ],
                        ungradedTitle: "待批改",
                        canToggleDiagnosis: sub.hasReview,
                        rightTabStore: writingRightTabBox.value
                    )
                    verificationToolbarControl
                }
            }
        case .speaking:
            if let session = speakingStore.selected {
                HStack(alignment: .center, spacing: DS.Space.s3) {
                    ReviewSubjectiveScoreStripLeaf(
                        isGraded: session.status == .graded, overall: session.bandOverall,
                        criteria: [("FC", session.fcScore), ("LR", session.lrScore), ("GRA", session.graScore), ("P", session.pScore)],
                        ungradedTitle: "待复盘",
                        canToggleDiagnosis: session.hasReview,
                        rightTabStore: speakingRightTabBox.value
                    )
                    verificationToolbarControl
                }
            }
        }
    }

    @ViewBuilder
    private var verificationToolbarControl: some View {
        if let summary = currentDrillProgress, summary.totalCount > 0 {
            if summary.isRecordPassed {
                HStack(alignment: .center, spacing: DS.Space.s2) {
                    HStack(alignment: .center, spacing: DS.Space.s1) {
                        Reicon(.tickCircle, size: .inline, color: DS.Color.inkSecondary)
                        Text("已通过")
                            .font(DS.Font.body)
                            .foregroundStyle(DS.Color.inkSecondary)
                            .lineLimit(1)
                    }
                    .accessibilityElement(children: .combine)
                    .accessibilityLabel("复盘验收已通过（\(summary.passedCount)/\(summary.totalCount)）")

                    DSTextButton("重测", muted: true, flushRail: .trailing, tooltip: "重新完整验收（保留已有通关记录）") {
                        enterVerification(isRetest: true)
                    }
                    .obsControlId("review_verification_retest")
                }
                .fixedSize()
            } else if summary.isAwaitingAgyReview {
                HStack(alignment: .center, spacing: DS.Space.s2) {
                    HStack(alignment: .center, spacing: DS.Space.s1) {
                        Reicon(.clock2, size: .inline, color: DS.Color.inkSecondary)
                        Text("待 AGY 验收")
                            .font(DS.Font.body)
                            .foregroundStyle(DS.Color.inkSecondary)
                            .lineLimit(1)
                    }
                    .accessibilityElement(children: .combine)
                    .accessibilityLabel("复盘验收待 AGY 评判（已通过 \(summary.passedCount)，待评判 \(summary.submittedCount)，共 \(summary.totalCount) 题）")

                    DSTextButton("重录", muted: true, flushRail: .trailing, tooltip: "重新录制待评判题目") {
                        enterVerification(isRetest: false, scope: .unpassedOnly)
                    }
                    .obsControlId("review_verification_rerecord")
                }
                .fixedSize()
            } else {
                let completedCount = summary.passedCount + summary.submittedCount
                let buttonTitle: String = {
                    if selectedSegment == .speaking && summary.submittedCount > 0 {
                        return "继续录制 \(completedCount)/\(summary.totalCount)"
                    }
                    if summary.passedCount > 0 {
                        return "继续验收 \(summary.passedCount)/\(summary.totalCount)"
                    }
                    return "开始验收"
                }()
                let tooltipText = summary.submittedCount > 0
                    ? "复盘验收：已通过 \(summary.passedCount) 题，待 AGY 评判 \(summary.submittedCount) 题（共 \(summary.totalCount) 题）"
                    : "复盘验收：已通过 \(summary.passedCount) / \(summary.totalCount) 题"
                DSPrimaryButton(
                    buttonTitle,
                    compact: true,
                    tooltip: tooltipText
                ) {
                    enterVerification(isRetest: false)
                }
                .obsControlId("review_verification_start")
                .fixedSize()
            }
        }
    }

    private var objectiveFilterSpec: (skill: Skill, onlyWrong: Binding<Bool>, errorFilter: Binding<String?>)? {
        switch selectedSegment {
        case .listening: (.listening, $listeningOnlyWrong, $listeningErrorFilter)
        case .reading: (.reading, $readingOnlyWrong, $readingErrorFilter)
        case .writing, .speaking: nil
        }
    }

    private var currentFilterButtonTitle: String {
        guard let spec = objectiveFilterSpec else { return "筛选" }
        let base = spec.onlyWrong.wrappedValue ? "仅错题" : "全部"
        guard let code = spec.errorFilter.wrappedValue, !code.isEmpty else { return base }
        let errName = ErrorTypeMenuBuilder.shortLabel(skill: spec.skill, code: code)
        return spec.onlyWrong.wrappedValue ? "\(base) \(errName)" : errName
    }

    private func buildFilterMenuNodes() -> [DesktopMenuNode] {
        guard let spec = objectiveFilterSpec else { return [] }
        let currentCode = spec.errorFilter.wrappedValue
        let currentErrorLabel = currentCode.flatMap { $0.isEmpty ? nil : ErrorTypeMenuBuilder.shortLabel(skill: spec.skill, code: $0) }
        let recordFilter: (String, String, String) -> Void = { action, previousValue, value in
            observabilityRecorder?.recordUIEvent(
                type: .reviewAction, entityType: "review_filter", entityId: "\(spec.skill.rawValue):\(action)",
                meta: [
                    "skill": spec.skill.rawValue, "action": action,
                    "previous_value": previousValue, "value": value,
                ],
                surface: "review.shell", controlId: "review-filter-menu"
            )
            observabilityRecorder?.recordInputEvent(
                surface: "review.\(spec.skill.rawValue)", fieldName: action, action: "change",
                contentText: value, previousText: previousValue,
                entityType: "review_filter", entityId: spec.skill.rawValue,
                trigger: "filter_menu", outcome: "committed"
            )
        }
        return [
            .group(id: "scope", items: [
                .item(id: "scope-only-wrong", title: "仅错题", isSelected: spec.onlyWrong.wrappedValue) {
                    if !spec.onlyWrong.wrappedValue { recordFilter("filter_only_wrong", "0", "1") }
                    spec.onlyWrong.wrappedValue = true
                },
                .item(id: "scope-all", title: "全部", isSelected: !spec.onlyWrong.wrappedValue) {
                    if spec.onlyWrong.wrappedValue { recordFilter("filter_only_wrong", "1", "0") }
                    spec.onlyWrong.wrappedValue = false
                },
            ]),
            .group(id: "error-type", items: [
                .submenu(
                    id: "error-type-submenu", title: "错因", trailingText: currentErrorLabel,
                    children: ErrorTypeMenuBuilder.filterNodes(skill: spec.skill, current: currentCode) { nextCode in
                        if spec.errorFilter.wrappedValue != nextCode {
                            recordFilter("filter_error_type", spec.errorFilter.wrappedValue ?? "all", nextCode ?? "all")
                        }
                        spec.errorFilter.wrappedValue = nextCode
                    }
                ),
            ]),
        ]
    }

    @ViewBuilder
    private func mountedSegment<Content: View>(
        _ segment: ReviewSegment, in mounted: Set<ReviewSegment>, @ViewBuilder content: (Bool) -> Content
    ) -> some View {
        if mounted.contains(segment) {
            let segActive = isBrowseActive && selectedSegment == segment
            segmentSurface(for: segment, isSegmentActive: segActive) { content(segActive) }
        }
    }

    private var contentArea: some View {
        let mounted = mountedSegments.union([selectedSegment])
        return ZStack {
            mountedSegment(.listening, in: mounted) { segActive in
                ListeningReviewView(
                    log: listeningStore.selected, databaseManager: databaseManager,
                    onlyWrong: $listeningOnlyWrong, selectedErrorType: $listeningErrorFilter,
                    refreshToken: childRefreshToken, isActive: segActive,
                    partFocusRequest: partFocusRequests[.listening], observabilityRecorder: observabilityRecorder,
                    onDataMutated: onDataMutated, onClipSaved: handleClipSaved, onClipRemoved: handleClipRemoved, onShowNotice: onShowNotice
                )
            }
            mountedSegment(.reading, in: mounted) { segActive in
                ReadingReviewView(
                    log: readingStore.selected, databaseManager: databaseManager,
                    onlyWrong: $readingOnlyWrong, selectedErrorType: $readingErrorFilter,
                    refreshToken: childRefreshToken, isActive: segActive,
                    partFocusRequest: partFocusRequests[.reading], observabilityRecorder: observabilityRecorder,
                    onDataMutated: onDataMutated, onClipSaved: handleClipSaved, onClipRemoved: handleClipRemoved, onShowNotice: onShowNotice
                )
            }
            mountedSegment(.writing, in: mounted) { segActive in
                if let selectedSummary = writingStore.selected {
                    if writingDetailFailedId == selectedSummary.id {
                        DSEmptyState("加载作文详情失败", actionTitle: "重试") {
                            telemetryCoordinator.recordDetailLoadRetry(
                                segment: .writing, recordId: selectedSummary.id, recorder: observabilityRecorder
                            )
                            loadWritingDetailAsync(for: selectedSummary.id, forceReload: true)
                        }
                    } else if let submission = writingDetailCache[selectedSummary.id] ?? loadedWritingSubmission {
                        WritingReviewView(
                            submission: submission, databaseManager: databaseManager,
                            refreshToken: childRefreshToken, isActive: segActive, rightTabStore: writingRightTabBox.value,
                            observabilityRecorder: observabilityRecorder,
                            onDataChanged: handleWritingDataMutated, onClipSaved: handleClipSaved, onClipRemoved: handleClipRemoved, onShowNotice: onShowNotice
                        )
                    } else {
                        DSLoadingState().frame(maxWidth: .infinity, maxHeight: .infinity)
                    }
                } else {
                    WritingReviewView(
                        submission: nil, databaseManager: databaseManager,
                        refreshToken: childRefreshToken, isActive: segActive, rightTabStore: writingRightTabBox.value,
                        observabilityRecorder: observabilityRecorder,
                        onDataChanged: handleWritingDataMutated, onClipSaved: handleClipSaved, onClipRemoved: handleClipRemoved, onShowNotice: onShowNotice
                    )
                }
            }
            mountedSegment(.speaking, in: mounted) { segActive in
                if let selectedSummary = speakingStore.selected {
                    if speakingDetailFailedId == selectedSummary.id {
                        DSEmptyState("加载口语详情失败", actionTitle: "重试") {
                            telemetryCoordinator.recordDetailLoadRetry(
                                segment: .speaking, recordId: selectedSummary.id, recorder: observabilityRecorder
                            )
                            loadSpeakingDetailAsync(for: selectedSummary.id, forceReload: true)
                        }
                    } else if let session = speakingDetailCache[selectedSummary.id] ?? loadedSpeakingSession {
                        SpeakingReviewView(
                            session: session, databaseManager: databaseManager,
                            refreshToken: childRefreshToken, isActive: segActive, rightTabStore: speakingRightTabBox.value,
                            observabilityRecorder: observabilityRecorder,
                            onDataChanged: handleSpeakingDataMutated, onClipSaved: handleClipSaved, onClipRemoved: handleClipRemoved, onShowNotice: onShowNotice
                        )
                    } else {
                        DSLoadingState().frame(maxWidth: .infinity, maxHeight: .infinity)
                    }
                } else {
                    SpeakingReviewView(
                        session: nil, databaseManager: databaseManager,
                        refreshToken: childRefreshToken, isActive: segActive, rightTabStore: speakingRightTabBox.value,
                        observabilityRecorder: observabilityRecorder,
                        onDataChanged: handleSpeakingDataMutated, onClipSaved: handleClipSaved, onClipRemoved: handleClipRemoved, onShowNotice: onShowNotice
                    )
                }
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    @ViewBuilder
    private func segmentSurface<Content: View>(
        for segment: ReviewSegment, isSegmentActive: Bool, @ViewBuilder content: () -> Content
    ) -> some View {
        let isVisible = selectedSegment == segment
        Group {
            if loadedSegments.contains(segment) {
                content()
            } else if failedSegments.contains(segment) {
                DSEmptyState("加载\(segment.title)记录列表失败", actionTitle: "重试") {
                    telemetryCoordinator.recordSegmentLoadRetry(segment: segment, recorder: observabilityRecorder)
                    reloadSegmentDataAsync(segment, autoFocusErrorFilter: true)
                }
            } else {
                DSLoadingState().frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .opacity(isVisible ? 1 : 0)
        .allowsHitTesting(isVisible)
        .accessibilityHidden(!isVisible)
        .zIndex(isVisible ? 1 : 0)
        .environment(\.isIntentRevealActive, isSegmentActive)
    }

    private func markInactiveLoadedSegmentsDirty(except activeSegment: ReviewSegment) {
        for segment in ReviewSegment.allCases where segment != activeSegment && loadedSegments.contains(segment) {
            dirtySegments.insert(segment)
        }
    }

    private func isExplicitNavigationActive(for segment: ReviewSegment) -> Bool {
        [pendingNavigationRequest, navigationRequest?.nonce != lastAppliedNavigationNonce ? navigationRequest : nil]
            .contains { $0?.segment == segment && $0?.hasExplicitTarget == true }
    }

    private func containsRecord(_ id: Int64, in segment: ReviewSegment) -> Bool {
        switch segment {
        case .listening: listeningStore.contains(id)
        case .reading: readingStore.contains(id)
        case .writing: writingStore.contains(id)
        case .speaking: speakingStore.contains(id)
        }
    }

    private func selectedRecordId(in segment: ReviewSegment) -> Int64? {
        switch segment {
        case .listening: listeningStore.selectedId
        case .reading: readingStore.selectedId
        case .writing: writingStore.selectedId
        case .speaking: speakingStore.selectedId
        }
    }

    private func needsReloadForPendingNavigation() -> Bool {
        guard let p = pendingNavigationRequest, p.segment == selectedSegment, p.hasExplicitTarget,
              let id = p.targetRecordId else { return false }
        return !containsRecord(id, in: p.segment)
    }

    private func scheduleDeferredPendingNavigationClear(nonce: UInt64, segment: ReviewSegment) {
        Task { @MainActor in
            if pendingNavigationRequest?.nonce == nonce, !(taskGates["seg-\(segment.rawValue)"]?.isRunning ?? false) {
                pendingNavigationRequest = nil
            }
        }
    }

    private func applyNavigationRequestIfNeeded(_ request: ReviewNavigationRequest?) {
        guard let req = request, req.nonce != lastAppliedNavigationNonce else { return }
        lastAppliedNavigationNonce = req.nonce
        pendingNavigationRequest = req
        if activeVerification != nil { activeVerification = nil }
        guard req.hasExplicitTarget, let targetId = req.targetRecordId else {
            if isActive { scheduleDeferredPendingNavigationClear(nonce: req.nonce, segment: req.segment) }
            return
        }
        let partReq = req.preferredPart.map { ReviewPartFocusRequest(nonce: req.nonce, logId: targetId, part: $0) }
        selectRecord(targetId, in: req.segment, partFocus: partReq, cancelObjectiveFocusGate: true)
        guard isActive else { return }
        if !containsRecord(targetId, in: req.segment) { reloadSegmentDataAsync(req.segment, autoFocusErrorFilter: false) }
        else { scheduleDeferredPendingNavigationClear(nonce: req.nonce, segment: req.segment) }
    }

    private func reloadSegmentDataAsync(_ segment: ReviewSegment, autoFocusErrorFilter: Bool) {
        let db = databaseManager
        reloadDrillProgressAsync(for: segment)
        switch segment {
        case .listening, .reading:
            let skill: Skill = segment == .listening ? .listening : .reading
            let filterCode = segment == .listening ? listeningErrorFilter : readingErrorFilter
            startSegmentLoad(segment, fetch: { try db.fetchPracticeLogs(skill: skill) }) { fetched, nextPendingId in
                let autoFocus: (Skill, String?)? = autoFocusErrorFilter ? (skill, filterCode) : nil
                let setFocus: (ReviewPartFocusRequest) -> Void = { partFocusRequests[skill] = $0 }
                if segment == .listening {
                    applyLoadedRecords(
                        fetched, to: &listeningStore, segment: .listening, nextPendingId: nextPendingId,
                        onPartFocus: setFocus, autoFocus: autoFocus
                    )
                    rebuildCachedMenuNodes(for: .listening)
                } else {
                    applyLoadedRecords(
                        fetched, to: &readingStore, segment: .reading, nextPendingId: nextPendingId,
                        onPartFocus: setFocus, autoFocus: autoFocus
                    )
                    rebuildCachedMenuNodes(for: .reading)
                }
                telemetryCoordinator.completeSegmentNavigationIfReady(
                    for: segment, selectedRecordId: nil, detailReady: true, recorder: observabilityRecorder
                )
            }
        case .writing:
            startSegmentLoad(.writing, fetch: { try db.fetchWritingSubmissionSummaries() }) {
                applyLoadedRecords($0, to: &writingStore, segment: .writing, nextPendingId: $1)
                rebuildCachedMenuNodes(for: .writing)
                writingDetailCache.removeAll()
                if let selectedId = writingStore.selected?.id {
                    telemetryCoordinator.expectDetailLoad(segment: .writing, recordId: selectedId)
                    loadWritingDetailAsync(for: selectedId, forceReload: true)
                } else {
                    taskGates["detail-writing"]?.cancel()
                    loadedWritingSubmission = nil
                    writingDetailFailedId = nil
                    telemetryCoordinator.completeSegmentNavigationIfReady(
                        for: .writing, selectedRecordId: nil, detailReady: true, recorder: observabilityRecorder
                    )
                }
            }
        case .speaking:
            startSegmentLoad(.speaking, fetch: { try db.fetchSpeakingSessionSummaries() }) {
                applyLoadedRecords($0, to: &speakingStore, segment: .speaking, nextPendingId: $1)
                rebuildCachedMenuNodes(for: .speaking)
                speakingDetailCache.removeAll()
                if let selectedId = speakingStore.selected?.id {
                    telemetryCoordinator.expectDetailLoad(segment: .speaking, recordId: selectedId)
                    loadSpeakingDetailAsync(for: selectedId, forceReload: true)
                } else {
                    taskGates["detail-speaking"]?.cancel()
                    loadedSpeakingSession = nil
                    speakingDetailFailedId = nil
                    telemetryCoordinator.completeSegmentNavigationIfReady(
                        for: .speaking, selectedRecordId: nil, detailReady: true, recorder: observabilityRecorder
                    )
                }
            }
        }
    }

    private func handleWritingDataMutated() {
        writingDetailCache.removeAll()
        onDataMutated()
    }

    private func handleSpeakingDataMutated() {
        speakingDetailCache.removeAll()
        onDataMutated()
    }

    private func loadWritingDetailAsync(for targetId: Int64, forceReload: Bool = false) {
        if !forceReload, let cached = writingDetailCache.getAndPromote(targetId) {
            taskGates["detail-writing"]?.cancel()
            writingDetailFailedId = nil
            loadedWritingSubmission = cached
            telemetryCoordinator.recordDetailCacheHit(
                segment: .writing,
                recordId: targetId,
                cacheHits: writingDetailCache.hits,
                cacheMisses: writingDetailCache.misses,
                cacheEvictions: writingDetailCache.evictions,
                recorder: observabilityRecorder,
                completeNavigation: false
            )
            scheduleDeferredPendingNavigationCompletion(segment: .writing, recordId: targetId)
            return
        }
        let cacheOutcome: ReviewDetailCacheOutcome = forceReload ? .forceReload : .miss
        telemetryCoordinator.expectDetailLoad(segment: .writing, recordId: targetId)
        let startNs = RuntimePerfSampler.monotonicUptimeNanoseconds()
        let db = databaseManager
        writingDetailFailedId = nil
        gate("detail-writing").run(work: {
            try db.fetchWritingSubmission(id: targetId)
        }) { result in
            guard writingStore.selected?.id == targetId else { return }
            let elapsedMs = Double(RuntimePerfSampler.monotonicUptimeNanoseconds() &- startNs) / 1_000_000.0
            switch result {
            case .success(let submission):
                if let submission {
                    writingDetailFailedId = nil
                    writingDetailCache.insert(submission)
                    loadedWritingSubmission = submission
                    telemetryCoordinator.recordDetailLoadSuccess(
                        segment: .writing,
                        recordId: targetId,
                        durationMs: elapsedMs,
                        cacheOutcome: cacheOutcome,
                        cacheHits: writingDetailCache.hits,
                        cacheMisses: writingDetailCache.misses,
                        cacheEvictions: writingDetailCache.evictions,
                        recorder: observabilityRecorder
                    )
                } else {
                    writingDetailCache.remove(id: targetId)
                    if loadedWritingSubmission?.id == targetId { loadedWritingSubmission = nil }
                    writingDetailFailedId = targetId
                    telemetryCoordinator.recordDetailMissing(
                        segment: .writing,
                        recordId: targetId,
                        durationMs: elapsedMs,
                        cacheOutcome: cacheOutcome,
                        cacheHits: writingDetailCache.hits,
                        cacheMisses: writingDetailCache.misses,
                        cacheEvictions: writingDetailCache.evictions,
                        recorder: observabilityRecorder
                    )
                }
            case .failure(let error):
                writingDetailFailedId = targetId
                telemetryCoordinator.recordDetailLoadFailure(
                    segment: .writing,
                    recordId: targetId,
                    durationMs: elapsedMs,
                    cacheOutcome: cacheOutcome,
                    errorMessage: error.localizedDescription,
                    cacheHits: writingDetailCache.hits,
                    cacheMisses: writingDetailCache.misses,
                    cacheEvictions: writingDetailCache.evictions,
                    recorder: observabilityRecorder
                )
                onShowNotice?("加载作文详情失败：\(error.localizedDescription)", .error)
            }
        }
    }

    private func loadSpeakingDetailAsync(for targetId: Int64, forceReload: Bool = false) {
        if !forceReload, let cached = speakingDetailCache.getAndPromote(targetId) {
            taskGates["detail-speaking"]?.cancel()
            speakingDetailFailedId = nil
            loadedSpeakingSession = cached
            telemetryCoordinator.recordDetailCacheHit(
                segment: .speaking,
                recordId: targetId,
                cacheHits: speakingDetailCache.hits,
                cacheMisses: speakingDetailCache.misses,
                cacheEvictions: speakingDetailCache.evictions,
                recorder: observabilityRecorder,
                completeNavigation: false
            )
            scheduleDeferredPendingNavigationCompletion(segment: .speaking, recordId: targetId)
            return
        }
        let cacheOutcome: ReviewDetailCacheOutcome = forceReload ? .forceReload : .miss
        telemetryCoordinator.expectDetailLoad(segment: .speaking, recordId: targetId)
        let startNs = RuntimePerfSampler.monotonicUptimeNanoseconds()
        let db = databaseManager
        speakingDetailFailedId = nil
        gate("detail-speaking").run(work: {
            try db.fetchSpeakingSession(id: targetId)
        }) { result in
            guard speakingStore.selected?.id == targetId else { return }
            let elapsedMs = Double(RuntimePerfSampler.monotonicUptimeNanoseconds() &- startNs) / 1_000_000.0
            switch result {
            case .success(let session):
                if let session {
                    speakingDetailFailedId = nil
                    speakingDetailCache.insert(session)
                    loadedSpeakingSession = session
                    telemetryCoordinator.recordDetailLoadSuccess(
                        segment: .speaking,
                        recordId: targetId,
                        durationMs: elapsedMs,
                        cacheOutcome: cacheOutcome,
                        cacheHits: speakingDetailCache.hits,
                        cacheMisses: speakingDetailCache.misses,
                        cacheEvictions: speakingDetailCache.evictions,
                        recorder: observabilityRecorder
                    )
                } else {
                    speakingDetailCache.remove(id: targetId)
                    if loadedSpeakingSession?.id == targetId { loadedSpeakingSession = nil }
                    speakingDetailFailedId = targetId
                    telemetryCoordinator.recordDetailMissing(
                        segment: .speaking,
                        recordId: targetId,
                        durationMs: elapsedMs,
                        cacheOutcome: cacheOutcome,
                        cacheHits: speakingDetailCache.hits,
                        cacheMisses: speakingDetailCache.misses,
                        cacheEvictions: speakingDetailCache.evictions,
                        recorder: observabilityRecorder
                    )
                }
            case .failure(let error):
                speakingDetailFailedId = targetId
                telemetryCoordinator.recordDetailLoadFailure(
                    segment: .speaking,
                    recordId: targetId,
                    durationMs: elapsedMs,
                    cacheOutcome: cacheOutcome,
                    errorMessage: error.localizedDescription,
                    cacheHits: speakingDetailCache.hits,
                    cacheMisses: speakingDetailCache.misses,
                    cacheEvictions: speakingDetailCache.evictions,
                    recorder: observabilityRecorder
                )
                onShowNotice?("加载口语详情失败：\(error.localizedDescription)", .error)
            }
        }
    }

    private func gate(_ key: String) -> ReviewTaskGate {
        if let existing = taskGates[key] { return existing }
        let created = ReviewTaskGate()
        taskGates[key] = created
        return created
    }

    private func startSegmentLoad<Record: Identifiable & Sendable>(
        _ segment: ReviewSegment,
        fetch: @escaping @Sendable () throws -> [Record],
        apply: @escaping (_ fetched: [Record], _ nextPendingId: Int64?) -> Void
    ) where Record.ID == Int64 {
        let label = segment == .writing ? "作文" : segment.title
        let db = databaseManager
        let skill = skillForSegment(segment)
        let selectedId = selectedRecordId(in: segment)
        failedSegments.remove(segment)
        gate("seg-\(segment.rawValue)").run(work: {
            let fetched = try fetch()
            let keepsSelection = fetched.contains { $0.id == selectedId }
            // A failed lookup must not block the list; the newest record opens instead.
            let nextPendingId = keepsSelection ? nil : (try? db.fetchNextPendingReviewRecordId(skill: skill))
            return (fetched, nextPendingId)
        }) { result in
            switch result {
            case .success(let (fetched, nextPendingId)):
                dirtySegments.remove(segment)
                failedSegments.remove(segment)
                loadedSegments.insert(segment)
                apply(fetched, nextPendingId)
                dwellTracker.recordEmptySegmentIfNeeded(segment, isEmpty: fetched.isEmpty, recorder: observabilityRecorder)
            case .failure(let error):
                if !loadedSegments.contains(segment) { failedSegments.insert(segment) }
                telemetryCoordinator.recordSegmentLoadFailure(
                    segment: segment, errorMessage: error.localizedDescription, recorder: observabilityRecorder
                )
                onShowNotice?("加载\(label)记录列表失败：\(error.localizedDescription)", .error)
            }
        }
    }

    private func applyLoadedRecords<Record: Identifiable>(
        _ fetched: [Record], to store: inout SegmentRecordStore<Record>, segment: ReviewSegment, nextPendingId: Int64?,
        onPartFocus: ((ReviewPartFocusRequest) -> Void)? = nil, autoFocus: (Skill, String?)? = nil
    ) where Record.ID == Int64 {
        store.replace(with: fetched)
        if let req = pendingNavigationRequest, req.segment == segment {
            pendingNavigationRequest = nil
            if req.hasExplicitTarget, let targetId = req.targetRecordId, store.contains(targetId) {
                store.selectedId = targetId
                if let part = req.preferredPart { onPartFocus?(ReviewPartFocusRequest(nonce: req.nonce, logId: targetId, part: part)) }
                return
            }
        }
        if store.selectedId.map({ !store.contains($0) }) ?? true {
            store.selectedId = nextPendingId.flatMap { store.contains($0) ? $0 : nil } ?? fetched.first?.id
        }
        if let (skill, code) = autoFocus, let code, !code.isEmpty { focusFirstLogMatchingAsync(skill: skill, errorCode: code) }
    }

    private func focusFirstLogMatchingAsync(skill: Skill, errorCode: String) {
        guard let trimmed = errorCode.dsNonEmpty else { return }
        let onlyWrong = skill == .reading ? readingOnlyWrong : listeningOnlyWrong
        let preferredId = skill == .reading ? readingStore.selectedId : listeningStore.selectedId
        let db = databaseManager
        gate("focus-\(skill.rawValue)").run(work: {
            try db.fetchFirstLogIdMatching(skill: skill, onlyWrong: onlyWrong, errorCode: trimmed, preferredLogId: preferredId)
        }) { result in
            switch result {
            case .success(let matchedId):
                guard let matchedId else { return }
                if skill == .reading {
                    readingStore.selectedId = matchedId
                    rebuildCachedMenuNodes(for: .reading)
                } else {
                    listeningStore.selectedId = matchedId
                    rebuildCachedMenuNodes(for: .listening)
                }
            case .failure(let error):
                onShowNotice?("定位错因记录失败：\(error.localizedDescription)", .error)
            }
        }
    }

    private func reloadDrillProgressAsync(for segment: ReviewSegment) {
        let db = databaseManager
        let skill = skillForSegment(segment)
        let recorder = observabilityRecorder
        gate("drills-\(segment.rawValue)").run(work: {
            try db.fetchReviewDrillProgressMap(forSkill: skill)
        }) { result in
            switch result {
            case .success(let map):
                drillProgressBySegment[segment] = map
            case .failure(let error):
                let detail = ObsSanitizer.sanitizeText(error.localizedDescription, maxLength: 256)
                ObsLog.drills.error(
                    "Failed to load review drill progress map (skill=\(skill.rawValue, privacy: .public)): \(detail, privacy: .public)"
                )
                recorder?.recordUIEvent(
                    type: .uiError,
                    entityType: "review_drills",
                    entityId: "progress_map_load_failed",
                    meta: [
                        "source": "review_drills",
                        "skill": skill.rawValue,
                        "message": detail,
                    ]
                )
                onShowNotice?("加载\(segment.title)验收进度失败：\(detail)", .error)
            }
        }
    }

    private func enterVerification(isRetest: Bool, scope: ReviewVerificationScope? = nil) {
        guard let active = activeRecordKey else { return }
        let skill = ReviewDrillSkill(skillForSegment(active.segment))
        let target = ReviewDrillTarget.forSkill(skill, recordId: active.recordId)
        let request = ReviewVerificationRequest(
            segment: active.segment,
            target: target,
            recordTitle: currentRecordButtonTitle,
            isRetest: isRetest,
            scope: scope
        )
        observabilityRecorder?.recordFunnelTransition(
            from: .review, to: .drill,
            trigger: isRetest ? "retest" : (scope == .unpassedOnly ? "rerecord" : "start_verification"),
            entityId: active.entityId,
            extra: ["skill": active.segment.rawValue, "is_retest": isRetest ? "1" : "0"]
        )
        dismissTransientOverlays()
        if let window = NSApp.keyWindow, window.firstResponder is NSView { window.makeFirstResponder(nil) }
        dsWithMotion(reduceMotion: reduceMotion, duration: 0.20) {
            activeVerification = request
        }
    }

    private func exitVerification() {
        let segment = activeVerification?.segment ?? selectedSegment
        let exitEntity = activeVerification.map { "\($0.segment.rawValue):\($0.target.recordId)" }
        observabilityRecorder?.recordFunnelTransition(
            from: .drill, to: .review, trigger: "exit_verification",
            entityId: exitEntity, extra: ["skill": segment.rawValue]
        )
        dismissTransientOverlays()
        dsWithMotion(reduceMotion: reduceMotion, duration: 0.20) {
            activeVerification = nil
        }
        reloadDrillProgressAsync(for: segment)
    }

    private func handleVerificationProgressChanged(for segment: ReviewSegment) {
        reloadDrillProgressAsync(for: segment)
        onDataMutated()
    }

    private func handleClipSaved() {
        observabilityRecorder?.recordFunnelTransition(
            from: .review, to: .clips, trigger: "clip_save",
            entityId: activeRecordKey?.entityId, extra: ["skill": selectedSegment.rawValue]
        )
        if let onClipSaved { onClipSaved() } else { onDataMutated() }
    }

    private func handleClipRemoved() {
        if let onClipRemoved { onClipRemoved() }
        else if let onClipSaved { onClipSaved() }
        else { onDataMutated() }
    }
}

/// Keeps the skill tabs centred whatever the sides hold: each side gets half of what is left and shrinks to fit it.
private struct ReviewToolbarLayout: Layout {
    let gap: CGFloat
    let maxLeadingWidth: CGFloat

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        CGSize(width: proposal.width ?? 800, height: proposal.height ?? DS.Space.toolbarHeight)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        guard subviews.count == 3, bounds.width > 0 else { return }
        let tabs = subviews[1].sizeThatFits(.unspecified)
        let sideWidth = max(0, (bounds.width - tabs.width) / 2 - gap)
        func place(_ idx: Int, x: CGFloat, anchor: UnitPoint, width: CGFloat) {
            subviews[idx].place(
                at: CGPoint(x: x, y: bounds.midY), anchor: anchor, proposal: .init(width: width, height: bounds.height)
            )
        }
        place(0, x: bounds.minX, anchor: .leading, width: min(maxLeadingWidth, sideWidth))
        place(1, x: bounds.midX, anchor: .center, width: tabs.width)
        place(2, x: bounds.maxX, anchor: .trailing, width: sideWidth)
    }
}

private struct ReviewSubjectiveScoreStripLeaf: View {
    let isGraded: Bool
    let overall: Double?
    let criteria: [(String, Double?)]
    let ungradedTitle: String
    let canToggleDiagnosis: Bool
    @ObservedObject var rightTabStore: SubjectiveReviewRightTabStore

    var body: some View {
        let canTap = isGraded && canToggleDiagnosis
        ReviewScoreStrip(
            overall: isGraded ? overall : nil, criteria: criteria, ungradedTitle: ungradedTitle,
            isDiagnosisActive: canTap && rightTabStore.selectedTab == .diagnosis,
            onTap: canTap ? { rightTabStore.toggle() } : nil
        )
    }
}
