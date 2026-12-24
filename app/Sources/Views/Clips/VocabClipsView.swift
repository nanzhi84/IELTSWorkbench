import AppKit
import IELTSData
import SwiftUI

public struct VocabClipsView: View {
    private static let clipsSprintNotification = Notification.Name("IELTSCaptureSetClipsSprint")
    private static let clipsHoverNotification = Notification.Name("IELTSCaptureClipsHover")
    private static let searchCoalesceThreshold = 200
    private static let searchCoalesceDelayNs: UInt64 = 45_000_000
    private static let searchObsDebounceDelayNs: UInt64 = 600_000_000
    private static let priorityEmptyTitles: [ClipPriorityFilter: String] = [
        .high: "暂无高频词句", .medium: "暂无中频词句", .low: "暂无低频词句", .unrated: "暂无待标词句",
    ]

    private struct PendingDeleteClipRequest {
        let clip: StudyClip
        let trigger: String
    }

    private struct BrowseDataSnapshot: Sendable {
        var totalCount = 0, scopeAllStatusCount = 0, libraryTotalCount = 0, readyDueCount = 0, coolingDownCount = 0
        var earliestNextReadyDays: Int?
        var skillSourceGroups: [ClipSkillSourceGroup] = []
        var rowModels: [CompactClipRowModel] = []
        var rowIndexById: [Int64: Int] = [:]
        var scopeMenuPlan: ClipsScopeMenuPlan = .empty
        var priorityCounts: ClipsPriorityMenuBuilder.PriorityCounts = .zero
        var hasConsolidatableClips = false
    }

    private typealias ConsolidationSummarySnapshot = (hasConsolidatable: Bool, readyDue: Int, coolingDown: Int, earliestDays: Int?)
    private typealias ScopedMutationContext = (
        sequence: UInt64, startedNs: UInt64, mastered: ClipMasteredFilter, navFilter: ClipNavigationFilter,
        data: BrowseDataSnapshot, selectedId: Int64?
    )
    private struct BrowseInlineError { let code: String; let message: String; let retryAction: (() -> Void)? }

    private struct ClipsLeftPaneVersion: Hashable {
        let clipsEpoch, filteredRevision, listScrollToken: UInt64
        let selectedClipId, listScrollTargetId: Int64?
        let searchQuery: String
        let masteredFilter: ClipMasteredFilter
        let navigationFilter: ClipNavigationFilter
        let priorityFilter: ClipPriorityFilter
        let isSearchBarVisible, isSearchFieldFocused, captureForceHoverReveal, isActive: Bool
    }

    private struct ClipsRightPaneVersion: Hashable {
        let selectedClip: StudyClip?
        let isActive, captureForceHoverReveal, isSearchEmptyInSplit: Bool
        let searchQuery: String
        let masteredFilter: ClipMasteredFilter
        let navigationFilter: ClipNavigationFilter
        let priorityFilter: ClipPriorityFilter
        let totalCount: Int
    }

    private let databaseManager: DatabaseManager
    private let refreshToken: Int
    private let isActive: Bool
    private let observabilityRecorder: ObservabilityRecorder?
    private let onClipsMutated: (_ affectsDashboard: Bool) -> Void
    private let onShowNotice: ((_ message: String, _ kind: DSStatusPill.Kind) -> Void)?

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var masteredFilter: ClipMasteredFilter = .unmastered
    @State private var navigationFilter: ClipNavigationFilter = .all
    @State private var priorityFilter: ClipPriorityFilter = .all
    @State private var sortOrder: ClipSortOrder = .priorityFirst
    @State private var data = BrowseDataSnapshot()
    @State private var filteredRowModels: [CompactClipRowModel] = []
    @State private var filteredRowIds: Set<Int64>?
    @State private var clipsEpoch: UInt64 = 0
    @State private var filteredRowsRevision: UInt64 = 0
    @State private var selectedClipId: Int64?
    @State private var listScrollToken: UInt64 = 0
    @State private var listScrollTargetId: Int64?
    @State private var listScrollAnchor: UnitPoint? = .center
    @State private var isConsolidating = false
    @State private var captureAutoRevealSprint = false
    @State private var captureForceHoverReveal = false
    @State private var searchQuery = ""
    @State private var appliedSearchQuery = ""
    @State private var isSearchExpanded = false
    @FocusState private var isSearchFieldFocused: Bool
    @State private var pendingDeleteRequest: PendingDeleteClipRequest?
    @State private var loadGeneration: UInt64 = 0
    @State private var mutationSequence: UInt64 = 0
    @State private var loadTask: Task<Void, Never>?
    @State private var searchCoalesceTask: Task<Void, Never>?
    @State private var hasLoadedInitialClips = false
    @State private var isLoadingInitialClips = true
    @State private var loadErrorMessage: String?
    @State private var inlineErrorBanner: BrowseInlineError?
    @State private var needsReloadWhenBrowseVisible = false
    @State private var ignoreNextNavigationFilterChange: ClipNavigationFilter?
    @State private var priorityMutationGenerations: [Int64: UInt64] = [:]
    @State private var priorityInFlightBaseline: [Int64: StudyClipPriority] = [:]
    @StateObject private var detailCommandHolder = UnobservedBox(ClipsDetailCommandBox())
    @State private var searchRevealBox = UnobservedBox(ClipsSearchRevealState())
    @State private var callbackBoxHolder = UnobservedBox(ClipsBrowseCallbackBox())
    @State private var obsBoxHolder = UnobservedBox(ClipsBrowseObsBox())
    @State private var noteFlusher = ClipNoteFlushCoordinator()
    @State private var speechHolder = UnobservedBox(ClipSpeechPlayer())

    private var speechPlayer: ClipSpeechPlayer { speechHolder.value }
    private var detailCommandBox: ClipsDetailCommandBox { detailCommandHolder.value }
    private var callbacks: ClipsBrowseCallbackBox { callbackBoxHolder.value }
    private var obsBox: ClipsBrowseObsBox { obsBoxHolder.value }
    private var isSearchBarVisible: Bool { isSearchExpanded || !searchQuery.isEmpty }
    private var hasExtraFilterActive: Bool { navigationFilter != .all || priorityFilter != .all || masteredFilter != .all }
    private var hasNarrowingFilterActive: Bool { !appliedSearchQuery.isEmpty || priorityFilter != .all || navigationFilter != .all }

    public init(
        databaseManager: DatabaseManager, refreshToken: Int, isActive: Bool = true,
        observabilityRecorder: ObservabilityRecorder? = nil,
        onClipsMutated: @escaping (_ affectsDashboard: Bool) -> Void = { _ in },
        onShowNotice: ((_ message: String, _ kind: DSStatusPill.Kind) -> Void)? = nil
    ) {
        self.databaseManager = databaseManager
        self.refreshToken = refreshToken
        self.isActive = isActive
        self.observabilityRecorder = observabilityRecorder
        self.onClipsMutated = onClipsMutated
        self.onShowNotice = onShowNotice
        let sprint = ClipsHelpers.parseSprintMode(ProcessInfo.processInfo.environment["IELTS_INITIAL_CLIPS_SPRINT"] ?? "")
        self._isConsolidating = State(initialValue: sprint.enter)
        self._captureAutoRevealSprint = State(initialValue: sprint.autoReveal)
    }

    private func syncCallbacks() {
        let box = callbacks
        box.onSelectClip = { selectClip($0, trigger: "row") }
        box.onUpdatePriority = { updateClipPriorityAsync($0, priority: $1, trigger: $2) }
        box.onMarkMastered = { mutateClipMasteryAsync($0, markMastered: true, trigger: $1) }
        box.onResetProgress = { mutateClipMasteryAsync($0, markMastered: false, trigger: $1) }
        box.onRequestDelete = { requestDeleteClip($0, trigger: $1) }
        box.onSelectNavigationFilter = { selectNavigationFilter($0, trigger: "toolbar") }
        box.onSelectMasteredFilter = { selectMasteredFilter($0, trigger: "toolbar") }
        box.onSelectPriorityFilter = { selectPriorityFilter($0, trigger: "toolbar") }
        box.onSelectSortOrder = { selectSortOrder($0) }
        box.onToggleSearch = {
            if isSearchBarVisible && searchQuery.isEmpty {
                clearAndCloseSearch(trigger: "toggle_close")
            } else {
                openSearch(seedText: nil)
            }
        }
        box.onClearSearch = { clearAndCloseSearch(trigger: "clear_button") }
        box.onSubmitSearch = { submitSearchQuery() }
        box.onResetActiveFilters = { resetFilters(includeMastered: false, trigger: "list_reset") }
        box.onStartConsolidation = { enterConsolidationSprint(trigger: "toolbar_button") }
    }

    private func rowModel(for clipId: Int64) -> CompactClipRowModel? {
        guard let idx = data.rowIndexById[clipId], data.rowModels.indices.contains(idx) else { return nil }
        return data.rowModels[idx]
    }

    private var selectedClip: StudyClip? {
        if let selectedClipId, (filteredRowIds?.contains(selectedClipId) ?? true), let matched = rowModel(for: selectedClipId) {
            return matched.clip
        }
        return filteredRowModels.first?.clip
    }

    private var currentScopeDisplayName: String {
        switch navigationFilter {
        case .all: "全部词句"
        case .skill(let skill): skill.displayName
        case .source(_, let sourceTest): StudyClipSourceOrganizer.formatDisplayName(for: sourceTest)
        case .unclassified(let skill): "\(skill.displayName) \(StudyClipSourceOrganizer.unclassifiedDisplayName)"
        }
    }

    private var consolidateButtonTooltip: String {
        if !data.hasConsolidatableClips {
            return data.scopeAllStatusCount == 0
                ? "当前范围暂无词句，请在复盘或刷题中划词收录"
                : "当前范围词句已全部掌握，满 \(StudyClipConsolidationEngine.longTermSpotCheckDays) 天后将自动进入远期抽查"
        }
        if data.readyDueCount > 0 { return "开始巩固当前范围（\(data.readyDueCount) 项待巩固）" }
        if data.coolingDownCount > 0 {
            return "当前范围有 \(data.coolingDownCount) 项冷却中（最快 \(data.earliestNextReadyDays ?? 1) 天后复验），点击可提前加练"
        }
        return "开始巩固当前范围"
    }

    public var body: some View {
        let isBrowseVisible = !isConsolidating
        let isBrowseActive = isActive && isBrowseVisible
        let isSprintActive = isActive && isConsolidating
        let _ = syncCallbacks()

        ZStack {
            browseWorkspace
                .opacity(isBrowseVisible ? 1 : 0).allowsHitTesting(isBrowseVisible)
                .accessibilityHidden(!isBrowseVisible).intentRevealActive(isBrowseActive).zIndex(0)

            ZStack {
                if isConsolidating {
                    ClipConsolidationSprintView(
                        databaseManager: databaseManager, navigationFilter: navigationFilter,
                        isActive: isSprintActive, captureAutoReveal: captureAutoRevealSprint,
                        observabilityRecorder: observabilityRecorder, speechPlayer: speechPlayer,
                        onSyncMutations: {
                            onClipsMutated(true)
                            if !isConsolidating { reloadClipsAsync(preserveSelection: true) } else { needsReloadWhenBrowseVisible = true }
                        },
                        onShowNotice: onShowNotice, onExit: exitConsolidationSprint
                    )
                    .intentRevealActive(isSprintActive).transition(.opacity)
                }
            }
            .allowsHitTesting(isConsolidating)
            .animation(reduceMotion ? nil : .easeOut(duration: 0.20), value: isConsolidating)
            .zIndex(1)
        }
        .background(DS.Color.canvas)
        .confirmationDialog(
            "删除词句？",
            isPresented: Binding(
                get: { pendingDeleteRequest != nil },
                set: { presented in
                    if !presented, let dismissed = pendingDeleteRequest {
                        pendingDeleteRequest = nil
                        observabilityRecorder?.recordClick(
                            controlId: "clips_delete_cancel",
                            surface: "clips.browse",
                            entityType: "study_clip",
                            entityId: "\(dismissed.clip.id)",
                            meta: [
                                "trigger": dismissed.trigger,
                                "dismiss_method": "dialog_dismiss",
                                "selected_text": dismissed.clip.selectedText,
                            ]
                        )
                    }
                }
            ),
            titleVisibility: .visible, presenting: pendingDeleteRequest
        ) { req in
            Button("删除", role: .destructive) {
                pendingDeleteRequest = nil
                observabilityRecorder?.recordClick(
                    controlId: "clips_delete_confirm",
                    surface: "clips.browse",
                    entityType: "study_clip",
                    entityId: "\(req.clip.id)",
                    meta: ["trigger": req.trigger, "selected_text": req.clip.selectedText]
                )
                deleteClipAsync(req.clip, trigger: req.trigger)
            }
            Button("取消", role: .cancel) {
                pendingDeleteRequest = nil
                observabilityRecorder?.recordClick(
                    controlId: "clips_delete_cancel",
                    surface: "clips.browse",
                    entityType: "study_clip",
                    entityId: "\(req.clip.id)",
                    meta: [
                        "trigger": req.trigger,
                        "dismiss_method": "cancel_button",
                        "selected_text": req.clip.selectedText,
                    ]
                )
            }
        } message: { req in
            let label = ClipsHelpers.truncatedLabel(
                req.clip.resolvedDisplaySelection.selectedText.dsNonEmpty ?? req.clip.contextSentence
            )
            Text("将永久删除「\(label)」及其备注与巩固记录，此操作无法撤销。")
        }
        .onReceive(NotificationCenter.default.publisher(for: Self.clipsSprintNotification)) { handleSprintNotification($0.object) }
        .onReceive(NotificationCenter.default.publisher(for: Self.clipsHoverNotification)) {
            captureForceHoverReveal = ($0.object as? Bool) ?? false
        }
        .onAppear {
            speechPlayer.onUnavailable = { message in
                observabilityRecorder?.recordEdgeState(
                    kind: .mediaFallback, screen: isConsolidating ? "clips_sprint" : "clips_browse",
                    detail: "speech_voice_unavailable", extra: ["accent": speechPlayer.accent.rawValue]
                )
                onShowNotice?(message, .info)
            }
            if isActive && !isConsolidating {
                obsBox.enterBrowse(recorder: observabilityRecorder, scope: ClipsHelpers.scopeLabel(for: navigationFilter))
            }
            loadBrowseIfNeeded()
        }
        .onDisappear {
            obsBox.cancelSearchLogTask()
            obsBox.leaveBrowse(recorder: observabilityRecorder, reason: "disappear")
            loadTask?.cancel(); loadTask = nil
            cancelSearchCoalesce()
            enqueuePendingNoteFlushIfNeeded(isDetached: true, trigger: .clipSwitch)
            ClipsOverlayHelpers.dismissTransientOverlays()
            speechPlayer.onUnavailable = nil
            speechPlayer.teardown()
        }
        .onChange(of: isActive) { _, active in
            if active {
                if !isConsolidating {
                    obsBox.enterBrowse(recorder: observabilityRecorder, scope: ClipsHelpers.scopeLabel(for: navigationFilter))
                }
                loadBrowseIfNeeded()
            } else {
                obsBox.leaveBrowse(recorder: observabilityRecorder, reason: "tab_inactive")
                suspendBrowseInteractions()
            }
        }
        .onChange(of: refreshToken) { _, _ in
            if isActive && !isConsolidating { reloadClipsAsync(preserveSelection: true) } else { needsReloadWhenBrowseVisible = true }
        }
        .onChange(of: masteredFilter) { _, _ in reloadAfterFilterChange() }
        .onChange(of: navigationFilter) { _, newFilter in
            if newFilter == ignoreNextNavigationFilterChange { ignoreNextNavigationFilterChange = nil } else { reloadAfterFilterChange() }
        }
        .onChange(of: searchQuery) { _, _ in scheduleSearchFilterUpdate() }
        .onChange(of: isSearchFieldFocused) { was, now in
            guard was && !now else { return }
            if searchQuery.isEmpty {
                isSearchExpanded = false
                if !obsBox.lastLoggedSearchQuery.isEmpty {
                    obsBox.cancelSearchLogTask()
                    let previous = obsBox.lastLoggedSearchQuery
                    obsBox.lastLoggedSearchQuery = ""
                    observabilityRecorder?.recordInputEvent(
                        surface: "clips.browse",
                        fieldName: "search_query",
                        action: "clear",
                        contentText: "",
                        previousText: previous,
                        entityType: "clips_view",
                        entityId: ClipsHelpers.scopeLabel(for: navigationFilter),
                        trigger: "blur",
                        meta: ["result_count": "\(filteredRowModels.count)"]
                    )
                }
            } else if !WindowKeyDownMonitor.hasMarkedText(in: NSApp.keyWindow) {
                let current = searchQuery.dsTrimmed
                if !current.isEmpty && current != obsBox.lastLoggedSearchQuery {
                    obsBox.cancelSearchLogTask()
                    let previous = obsBox.lastLoggedSearchQuery
                    obsBox.lastLoggedSearchQuery = current
                    observabilityRecorder?.recordInputEvent(
                        surface: "clips.browse",
                        fieldName: "search_query",
                        action: "commit",
                        contentText: current,
                        previousText: previous.isEmpty ? nil : previous,
                        entityType: "clips_view",
                        entityId: ClipsHelpers.scopeLabel(for: navigationFilter),
                        trigger: "blur",
                        meta: ["result_count": "\(filteredRowModels.count)"]
                    )
                }
            }
        }
    }

    private func loadBrowseIfNeeded() {
        guard isActive else { return }
        if !hasLoadedInitialClips || (needsReloadWhenBrowseVisible && !isConsolidating) {
            (hasLoadedInitialClips, needsReloadWhenBrowseVisible) = (true, false)
            reloadClipsAsync(preserveSelection: true)
        } else if !isConsolidating && searchQuery.dsTrimmed != appliedSearchQuery {
            recomputeFilteredRows()
        }
    }

    private func handleSprintNotification(_ object: Any?) {
        let sprint: (enter: Bool, autoReveal: Bool)
        if let enter = object as? Bool { sprint = (enter, false) }
        else if let raw = object as? String { sprint = ClipsHelpers.parseSprintMode(raw) }
        else { return }
        if sprint.enter { enterConsolidationSprint(autoReveal: sprint.autoReveal, clearHover: true) } else { exitConsolidationSprint() }
    }

    private var browseEntityContext: [String: String] {
        var ctx: [String: String] = ["scope": ClipsHelpers.scopeLabel(for: navigationFilter)]
        if let clip = selectedClip {
            ctx["clip_id"] = "\(clip.id)"
            ctx["skill"] = clip.skill.rawValue
        }
        return ctx
    }

    private var browseWorkspace: some View {
        VStack(spacing: 0) {
            ClipsBrowseToolbarView(
                scopeTitle: currentScopeDisplayName, masteredFilter: masteredFilter, navigationFilter: navigationFilter,
                priorityFilter: priorityFilter, sortOrder: sortOrder, totalCount: data.totalCount,
                skillSourceGroups: data.skillSourceGroups, scopeMenuPlan: data.scopeMenuPlan,
                priorityCounts: data.priorityCounts, hasConsolidatableClips: data.hasConsolidatableClips,
                isSearchBarVisible: isSearchBarVisible, captureForceHoverReveal: captureForceHoverReveal,
                consolidateTooltip: consolidateButtonTooltip,
                searchTooltip: ClipsShortcutText.withKey("搜索词句", ClipsShortcutText.key(for: .searchClips)),
                searchRevealState: searchRevealBox.value, callbacks: callbacks
            )
            .equatable()

            if let banner = inlineErrorBanner {
                ClipsHelpers.instrumentedErrorBanner(
                    banner.message, isBar: true,
                    retryControlId: "clips_browse_error_retry",
                    dismissControlId: "clips_browse_error_dismiss",
                    onRetry: banner.retryAction.map { retry in
                        {
                            observabilityRecorder?.recordErrorAndRecovery(
                                category: .database, source: "clips_browse", code: banner.code,
                                message: banner.message, recovery: .retry
                            )
                            inlineErrorBanner = nil
                            retry()
                        }
                    },
                    onDismiss: {
                        observabilityRecorder?.recordErrorAndRecovery(
                            category: .database, source: "clips_browse", code: banner.code,
                            message: banner.message, recovery: .dismiss
                        )
                        inlineErrorBanner = nil
                    }
                )
                .transition(.opacity)
            }
            browseContentArea.frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .background(DS.Color.canvas)
        .obsScreen("clips.browse")
        .obsEntityContext(browseEntityContext)
        .animation(DS.Motion.hoverAnimation(reduceMotion: reduceMotion), value: inlineErrorBanner != nil)
        .background(
            WindowKeyDownMonitor(isActive: isActive && !isConsolidating && pendingDeleteRequest == nil) { event in
                MainActor.assumeIsolated {
                    handleBrowseKeyDown(event, isTextInputFocused: WindowKeyDownMonitor.isTextInputFocused(in: event.window))
                }
            }
            .frame(width: 0, height: 0)
        )
    }

    private func cancelSearchCoalesce() {
        searchCoalesceTask?.cancel()
        searchCoalesceTask = nil
    }

    private func resetFilters(includeMastered: Bool, trigger: String = "list_reset") {
        cancelSearchCoalesce()
        obsBox.cancelSearchLogTask()
        enqueuePendingNoteFlushIfNeeded()
        ClipsOverlayHelpers.dismissTransientOverlays(speechPlayer: speechPlayer)
        let prevQuery = searchQuery.dsTrimmed.isEmpty ? obsBox.lastLoggedSearchQuery : searchQuery.dsTrimmed
        let prevPriority = priorityFilter
        let prevScope = ClipsHelpers.scopeLabel(for: navigationFilter)
        let prevMastered = masteredFilter
        (searchQuery, appliedSearchQuery, isSearchExpanded, isSearchFieldFocused, priorityFilter) = ("", "", false, false, .all)
        obsBox.lastLoggedSearchQuery = ""
        ClipsOverlayHelpers.clearFirstResponder()
        let willReload = navigationFilter != .all || (includeMastered && masteredFilter != .all)
        if navigationFilter != .all { navigationFilter = .all }
        if includeMastered && masteredFilter != .all { masteredFilter = .all }
        if !willReload {
            recomputeFilteredRows()
            requestListScroll(to: selectedClip?.id, anchor: .center)
        }
        recordClipAction(
            "reset_filters",
            meta: [
                "include_mastered": includeMastered ? "1" : "0",
                "from_scope": prevScope,
                "from_priority": prevPriority.rawValue,
                "from_mastered": prevMastered.rawValue,
                "had_query": prevQuery.isEmpty ? "0" : "1",
                "trigger": trigger,
            ]
        )
        if !prevQuery.isEmpty {
            observabilityRecorder?.recordInputEvent(
                surface: "clips.browse", fieldName: "search_query", action: "clear",
                contentText: "", previousText: prevQuery,
                entityType: "clips_view", entityId: ClipsHelpers.scopeLabel(for: navigationFilter),
                trigger: trigger, meta: ["result_count": "\(filteredRowModels.count)"]
            )
        }
        if prevPriority != .all {
            observabilityRecorder?.recordInputEvent(
                surface: "clips.browse", fieldName: "filter_priority", action: "change",
                contentText: ClipPriorityFilter.all.rawValue, previousText: prevPriority.rawValue,
                entityType: "clips_view", entityId: ClipPriorityFilter.all.rawValue, trigger: trigger
            )
        }
        if prevScope != ClipsHelpers.scopeLabel(for: .all) {
            observabilityRecorder?.recordInputEvent(
                surface: "clips.browse", fieldName: "filter_scope", action: "change",
                contentText: ClipsHelpers.scopeLabel(for: .all), previousText: prevScope,
                entityType: "clips_view", entityId: ClipsHelpers.scopeLabel(for: .all), trigger: trigger
            )
        }
        if includeMastered && prevMastered != .all {
            observabilityRecorder?.recordInputEvent(
                surface: "clips.browse", fieldName: "filter_mastered", action: "change",
                contentText: ClipMasteredFilter.all.rawValue, previousText: prevMastered.rawValue,
                entityType: "clips_view", entityId: ClipMasteredFilter.all.rawValue, trigger: trigger
            )
        }
    }

    @ViewBuilder
    private func emptyClipsView(layout: DSEmptyState.Layout) -> some View {
        let trimmedQuery = appliedSearchQuery
        if let loadErr = loadErrorMessage, data.rowModels.isEmpty {
            ClipsEmptyStateView(
                icon: .warning, title: "词句读取失败", subtitle: loadErr, layout: layout,
                primaryTitle: "重新加载", primaryControlId: "clips_empty_load_retry"
            ) {
                observabilityRecorder?.recordErrorAndRecovery(
                    category: .database, source: "clips_browse", code: "load_failed",
                    message: loadErr, recovery: .retry
                )
                reloadClipsAsync(preserveSelection: true)
            }
        } else if !trimmedQuery.isEmpty {
            let clipped = ClipsHelpers.truncatedLabel(trimmedQuery, maxChars: 24)
            ClipsEmptyStateView(
                icon: .searchNormal, title: "未找到匹配词句",
                subtitle: "在「\(currentScopeDisplayName)」下没有包含「\(clipped)」的记录。", layout: layout,
                secondaryTitle: hasExtraFilterActive ? "重置全部筛选" : nil,
                secondaryControlId: hasExtraFilterActive ? "clips_empty_reset_all_filters" : nil,
                secondaryAction: hasExtraFilterActive ? { resetFilters(includeMastered: true, trigger: "empty_state") } : nil,
                primaryTitle: "清除搜索", primaryControlId: "clips_empty_clear_search",
                primaryAction: { clearAndCloseSearch(trigger: "empty_state_clear") }
            )
        } else if priorityFilter != .all {
            ClipsEmptyStateView(
                icon: .frame5, title: Self.priorityEmptyTitles[priorityFilter] ?? "暂无词句",
                subtitle: "当前范围内共有 \(data.totalCount) 条词句，切换权重即可浏览全部。",
                layout: layout, primaryTitle: "显示全部权重", primaryControlId: "clips_empty_show_all_priority"
            ) { selectPriorityFilter(.all, trigger: "empty_state") }
        } else if navigationFilter != .all {
            let suffix = masteredFilter == .all ? "" : masteredFilter.displayName
            ClipsEmptyStateView(
                icon: .frame5, title: "「\(currentScopeDisplayName)」暂无\(suffix)词句",
                subtitle: masteredFilter == .unmastered
                    ? "该来源下的词句可能已掌握，或可切回全部范围浏览。"
                    : "可切回全部词句范围，或切换掌握状态查看。",
                layout: layout,
                secondaryTitle: masteredFilter != .all ? "查看全部状态" : nil,
                secondaryControlId: masteredFilter != .all ? "clips_empty_show_all_mastered" : nil,
                secondaryAction: masteredFilter != .all ? { selectMasteredFilter(.all, trigger: "empty_state") } : nil,
                primaryTitle: "查看全部词句", primaryControlId: "clips_empty_show_all_scope"
            ) { selectNavigationFilter(.all, trigger: "empty_state") }
        } else if masteredFilter == .unmastered && data.scopeAllStatusCount > 0 {
            ClipsEmptyStateView(
                icon: .tickCircle, title: "词句已全部掌握",
                subtitle: "共 \(data.scopeAllStatusCount) 条词句已掌握，满 \(StudyClipConsolidationEngine.longTermSpotCheckDays) 天后会自动进入巩固远期抽查。",
                layout: layout, primaryTitle: "查看已掌握", primaryControlId: "clips_empty_show_mastered"
            ) { selectMasteredFilter(.mastered, trigger: "empty_state") }
        } else if masteredFilter == .mastered && data.scopeAllStatusCount > 0 {
            ClipsEmptyStateView(
                icon: .clock2, title: "暂无已掌握词句",
                subtitle: "连续 \(StudyClipConsolidationEngine.masteryTargetStreak) 次间隔复验通过后，词句会自动归入已掌握。",
                layout: layout,
                secondaryTitle: data.hasConsolidatableClips ? "开始巩固" : nil,
                secondaryControlId: data.hasConsolidatableClips ? "clips_empty_start_consolidation" : nil,
                secondaryAction: data.hasConsolidatableClips ? { enterConsolidationSprint(trigger: "empty_state") } : nil,
                primaryTitle: "查看未掌握", primaryControlId: "clips_empty_show_unmastered"
            ) { selectMasteredFilter(.unmastered, trigger: "empty_state") }
        } else {
            ClipsEmptyStateView(
                icon: .frame5, title: "词句本还是空的",
                subtitle: "在「复盘」阅读原文、听力脚本、作文范文，或在「刷题」页面划选生词、短语或整句，即可收入此处并开启间隔巩固。",
                layout: layout
            )
        }
    }

    private var browseContentArea: some View {
        let showSingleEmpty = !isLoadingInitialClips && filteredRowModels.isEmpty && !isSearchBarVisible
        let showSplit = !isLoadingInitialClips && !showSingleEmpty
        return ZStack {
            if isLoadingInitialClips {
                DSLoadingState().background(DS.Color.canvas).zIndex(2)
            } else if showSingleEmpty {
                emptyClipsView(layout: .full).background(DS.Color.canvas).zIndex(1)
            }
            if !isLoadingInitialClips {
                masterDetailSplitPane(isSplitVisible: showSplit)
                    .opacity(showSplit ? 1 : 0).allowsHitTesting(showSplit).accessibilityHidden(!showSplit).zIndex(0)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private func reloadAfterFilterChange() {
        cancelSearchCoalesce()
        enqueuePendingNoteFlushIfNeeded()
        ClipsOverlayHelpers.dismissTransientOverlays(speechPlayer: speechPlayer)
        reloadClipsAsync(preserveSelection: true, scrollToSelectionOnComplete: true)
    }

    private func suspendBrowseInteractions() {
        cancelSearchCoalesce()
        obsBox.cancelSearchLogTask()
        enqueuePendingNoteFlushIfNeeded(trigger: .clipSwitch)
        isSearchFieldFocused = false
        ClipsOverlayHelpers.clearFirstResponder()
        ClipsOverlayHelpers.dismissTransientOverlays(speechPlayer: speechPlayer)
    }

    private func enterConsolidationSprint(autoReveal: Bool? = nil, clearHover: Bool = false, trigger: String = "toolbar_button") {
        if clearHover { captureForceHoverReveal = false }
        obsBox.leaveBrowse(recorder: observabilityRecorder, reason: "enter_sprint")
        observabilityRecorder?.recordFunnelTransition(
            from: .clips, to: .clipSprint, trigger: clearHover ? "capture_hook" : trigger,
            entityId: ClipsHelpers.scopeLabel(for: navigationFilter)
        )
        suspendBrowseInteractions()
        if let autoReveal { captureAutoRevealSprint = autoReveal }
        isConsolidating = true
    }

    private func exitConsolidationSprint() {
        captureAutoRevealSprint = false
        ClipsOverlayHelpers.dismissTransientOverlays()
        isConsolidating = false
        if isActive {
            obsBox.enterBrowse(recorder: observabilityRecorder, scope: ClipsHelpers.scopeLabel(for: navigationFilter))
        }
        if needsReloadWhenBrowseVisible {
            needsReloadWhenBrowseVisible = false
            reloadClipsAsync(preserveSelection: true)
        } else if searchQuery.dsTrimmed != appliedSearchQuery {
            recomputeFilteredRows()
        }
    }

    private func masterDetailSplitPane(isSplitVisible: Bool) -> some View {
        let isSplitActive = isActive && !isConsolidating && isSplitVisible
        let activeSelectedClip = selectedClip
        let isSearchEmptyInSplit = isSearchBarVisible && filteredRowModels.isEmpty
        let leftVersion = ClipsLeftPaneVersion(
            clipsEpoch: clipsEpoch, filteredRevision: filteredRowsRevision, listScrollToken: listScrollToken,
            selectedClipId: activeSelectedClip?.id, listScrollTargetId: listScrollTargetId, searchQuery: searchQuery,
            masteredFilter: masteredFilter, navigationFilter: navigationFilter, priorityFilter: priorityFilter,
            isSearchBarVisible: isSearchBarVisible, isSearchFieldFocused: isSearchFieldFocused,
            captureForceHoverReveal: captureForceHoverReveal, isActive: isSplitActive
        )
        let rightVersion = ClipsRightPaneVersion(
            selectedClip: activeSelectedClip, isActive: isSplitActive, captureForceHoverReveal: captureForceHoverReveal,
            isSearchEmptyInSplit: isSearchEmptyInSplit, searchQuery: isSearchEmptyInSplit ? appliedSearchQuery : "",
            masteredFilter: masteredFilter, navigationFilter: navigationFilter, priorityFilter: priorityFilter, totalCount: data.totalCount
        )
        let forcedHoverRowId = captureForceHoverReveal
            ? (filteredRowModels.first { $0.id != activeSelectedClip?.id }?.id ?? activeSelectedClip?.id) : nil

        return ReviewSplitContainer(
            minLeftWidth: 280, minRightWidth: 420, defaultRatio: 0.32, ratioStorageKey: "ielts.clips.splitRatio.twoPane",
            isActive: isSplitActive, leftVersion: leftVersion, rightVersion: rightVersion
        ) {
            ClipsListPaneView(
                visibleModels: filteredRowModels, activeSelectedId: activeSelectedClip?.id, forcedHoverRowId: forcedHoverRowId,
                totalCount: data.totalCount, isSearchBarVisible: isSearchBarVisible,
                hasNarrowingFilterActive: hasNarrowingFilterActive, priorityFilter: priorityFilter,
                appliedSearchQuery: appliedSearchQuery,
                listScrollToken: listScrollToken, listScrollTargetId: listScrollTargetId, listScrollAnchor: listScrollAnchor,
                searchQuery: $searchQuery, isSearchFieldFocused: $isSearchFieldFocused,
                searchClearTooltip: ClipsShortcutText.withKey("清除搜索", ClipsShortcutText.key(for: .cancelOrBack)),
                searchRevealState: searchRevealBox.value, callbacks: callbacks,
                emptyContent: { emptyClipsView(layout: .compact) }
            )
        } right: {
            if let clip = activeSelectedClip {
                ClipDetailPlaybackHost(
                    clip: clip, speechPlayer: speechPlayer, isActive: isSplitActive,
                    forceHeaderReveal: captureForceHoverReveal, detailCommands: detailCommandBox,
                    noteFlusher: noteFlusher, onSaveNote: persistNoteAsync,
                    onCancelNote: recordNoteCancel,
                    onRecordTTSAudio: recordBrowseTTSAudio,
                    onNoteErrorRecovery: { recovery, message in
                        observabilityRecorder?.recordErrorAndRecovery(
                            category: .database, source: "clips_detail_note", code: "note_save",
                            message: message, recovery: recovery
                        )
                    },
                    callbacks: callbacks
                )
            } else if isSearchEmptyInSplit {
                emptyClipsView(layout: .full).background(DS.Color.canvas)
            } else {
                DS.Color.canvas
            }
        }
    }

    private func recordClipAction(
        _ action: String, entityType: String = "clips_view", entityId: String? = nil, meta: [String: String] = [:]
    ) {
        var resolved = meta
        resolved["action"] = action
        observabilityRecorder?.recordUIEvent(
            type: .clipAction, entityType: entityType, entityId: entityId ?? action, meta: resolved
        )
    }

    private func openSearch(seedText: String?) {
        let wasVisible = isSearchBarVisible
        if let seedText, !seedText.isEmpty { searchQuery.append(seedText) }
        isSearchExpanded = true
        if !wasVisible { recordClipAction("search_open", meta: ["seeded": (seedText?.isEmpty == false) ? "1" : "0"]) }
        Task { @MainActor in await Task.yield(); isSearchFieldFocused = true }
    }

    private func submitSearchQuery() {
        obsBox.cancelSearchLogTask()
        recomputeFilteredRows()
        isSearchFieldFocused = false
        let q = searchQuery.dsTrimmed
        if !q.isEmpty {
            let previous = obsBox.lastLoggedSearchQuery
            obsBox.lastLoggedSearchQuery = q
            recordClipAction("search_query", meta: ["query_len": "\(q.count)", "result_count": "\(filteredRowModels.count)"])
            observabilityRecorder?.recordInputEvent(
                surface: "clips.browse",
                fieldName: "search_query",
                action: "submit",
                contentText: q,
                previousText: (previous.isEmpty || previous == q) ? nil : previous,
                entityType: "clips_view",
                entityId: ClipsHelpers.scopeLabel(for: navigationFilter),
                trigger: "enter",
                meta: ["result_count": "\(filteredRowModels.count)"]
            )
        }
    }

    private func clearAndCloseSearch(trigger: String = "clear_button") {
        obsBox.cancelSearchLogTask()
        let previous = searchQuery.dsTrimmed.isEmpty ? obsBox.lastLoggedSearchQuery : searchQuery.dsTrimmed
        let hadQuery = !searchQuery.dsTrimmed.isEmpty
        let wasExpanded = isSearchExpanded
        (searchQuery, isSearchExpanded, isSearchFieldFocused) = ("", false, false)
        obsBox.lastLoggedSearchQuery = ""
        ClipsOverlayHelpers.clearFirstResponder()
        recomputeFilteredRows()
        requestListScroll(to: selectedClip?.id, anchor: .center)
        if hadQuery || !previous.isEmpty || wasExpanded {
            recordClipAction("search_clear", meta: ["had_query": hadQuery ? "1" : "0", "trigger": trigger])
            observabilityRecorder?.recordInputEvent(
                surface: "clips.browse",
                fieldName: "search_query",
                action: "clear",
                contentText: "",
                previousText: previous.isEmpty ? nil : previous,
                entityType: "clips_view",
                entityId: ClipsHelpers.scopeLabel(for: navigationFilter),
                trigger: trigger,
                meta: ["result_count": "\(filteredRowModels.count)"]
            )
        }
    }

    private func scheduleSearchFilterUpdate() {
        cancelSearchCoalesce()
        guard isActive && !isConsolidating else { return }
        scheduleSearchInputLogDebounce()
        if searchQuery.dsTrimmed.isEmpty || data.rowModels.count < Self.searchCoalesceThreshold {
            recomputeFilteredRows()
            return
        }
        searchCoalesceTask = Task { @MainActor in
            try? await Task.sleep(nanoseconds: Self.searchCoalesceDelayNs)
            guard !Task.isCancelled else { return }
            searchCoalesceTask = nil
            recomputeFilteredRows()
        }
    }

    private func scheduleSearchInputLogDebounce() {
        obsBox.cancelSearchLogTask()
        guard isActive && !isConsolidating else { return }
        let targetQuery = searchQuery.dsTrimmed
        if targetQuery.isEmpty && obsBox.lastLoggedSearchQuery.isEmpty { return }
        obsBox.searchInputLogTask = Task { @MainActor in
            try? await Task.sleep(nanoseconds: Self.searchObsDebounceDelayNs)
            guard !Task.isCancelled, isActive, !isConsolidating else { return }
            guard !WindowKeyDownMonitor.hasMarkedText(in: NSApp.keyWindow) else { return }
            obsBox.searchInputLogTask = nil
            let settled = searchQuery.dsTrimmed
            guard settled != obsBox.lastLoggedSearchQuery else { return }
            let previous = obsBox.lastLoggedSearchQuery
            obsBox.lastLoggedSearchQuery = settled
            observabilityRecorder?.recordInputEvent(
                surface: "clips.browse",
                fieldName: "search_query",
                action: settled.isEmpty ? "clear" : "commit",
                contentText: settled,
                previousText: previous.isEmpty ? nil : previous,
                entityType: "clips_view",
                entityId: ClipsHelpers.scopeLabel(for: navigationFilter),
                trigger: "debounce",
                meta: ["result_count": "\(filteredRowModels.count)"]
            )
        }
    }

    private func requestListScroll(to clipId: Int64?, anchor: UnitPoint? = .center) {
        guard let clipId else { return }
        (listScrollTargetId, listScrollAnchor) = (clipId, anchor)
        listScrollToken &+= 1
    }

    private func fallbackSelectionId(preferredIndex: Int?) -> Int64? {
        guard !filteredRowModels.isEmpty else { return nil }
        return preferredIndex.map { filteredRowModels[min(max(0, $0), filteredRowModels.count - 1)].id } ?? filteredRowModels.first?.id
    }

    private func applyDataSnapshot(_ next: BrowseDataSnapshot) {
        data = next
        clipsEpoch &+= 1
        recomputeFilteredRows()
    }

    private func recomputeFilteredRows(bumpRevision: Bool = true) {
        cancelSearchCoalesce()
        let trimmed = searchQuery.dsTrimmed
        appliedSearchQuery = trimmed
        let lowerQuery = trimmed.lowercased()
        if lowerQuery.isEmpty && priorityFilter == .all {
            (filteredRowModels, filteredRowIds) = (data.rowModels, nil)
        } else {
            let startNs = observabilityRecorder != nil ? RuntimePerfSampler.monotonicUptimeNanoseconds() : 0
            let matched = data.rowModels.filter {
                priorityFilter.matches($0.clip.priority) && (lowerQuery.isEmpty || $0.matchesSearch(lowerQuery))
            }
            (filteredRowModels, filteredRowIds) = (matched, Set(matched.map(\.id)))
            if startNs > 0 {
                observabilityRecorder?.recordViewRender(
                    view: "VocabClipsView.filter", durationMs: ClipsHelpers.elapsedMs(since: startNs),
                    minThresholdMs: 16.0, extra: ["total": "\(data.rowModels.count)", "matched": "\(matched.count)"]
                )
            }
        }
        if bumpRevision { filteredRowsRevision &+= 1 }
        recordBrowseEdgeStateIfNeeded()
    }

    private func recordBrowseEdgeStateIfNeeded() {
        guard !isLoadingInitialClips, loadErrorMessage == nil else { return }
        if !filteredRowModels.isEmpty {
            obsBox.lastEdgeKey = nil
            return
        }
        let edge: (key: String, kind: ObsEdgeStateKind, detail: String)
        if !appliedSearchQuery.isEmpty {
            edge = ("empty_filter:search", .emptyFilter, "search_no_match")
        } else if priorityFilter != .all {
            edge = ("empty_filter:priority:\(priorityFilter.rawValue)", .emptyFilter, "priority_empty")
        } else if navigationFilter != .all {
            edge = ("empty_filter:scope:\(ClipsHelpers.scopeLabel(for: navigationFilter))", .emptyFilter, "scope_empty")
        } else if masteredFilter == .unmastered && data.scopeAllStatusCount > 0 {
            edge = ("all_goals_met:mastered", .allGoalsMet, "all_clips_mastered")
        } else if data.libraryTotalCount == 0 && data.rowModels.isEmpty {
            edge = ("empty_db:library", .emptyDB, "empty_library")
        } else {
            return
        }
        guard obsBox.lastEdgeKey != edge.key else { return }
        obsBox.lastEdgeKey = edge.key
        observabilityRecorder?.recordEdgeState(kind: edge.kind, screen: "clips_browse", detail: edge.detail)
    }

    private nonisolated static func buildRowIndex(for models: [CompactClipRowModel]) -> [Int64: Int] {
        Dictionary(uniqueKeysWithValues: models.enumerated().map { ($1.id, $0) })
    }

    private func selectedClipShortcutMeta(extra: [String: String] = [:]) -> [String: String]? {
        var meta = extra
        if let clip = selectedClip {
            meta["clip_id"] = "\(clip.id)"
            meta["skill"] = clip.skill.rawValue
        }
        return meta.isEmpty ? nil : meta
    }

    @MainActor
    private func handleBrowseKeyDown(_ event: NSEvent, isTextInputFocused: Bool) -> Bool {
        guard DesktopMenuManager.shared.activePanelWindows.isEmpty else { return false }
        let prefs = WorkbenchPreferencesStore.shared
        let mods = event.modifierFlags.intersection([.command, .option, .control, .shift])

        if (!isTextInputFocused || prefs.binding(for: .searchClips).isSafeWhileTyping), prefs.matches(.searchClips, event: event) {
            return ClipsHelpers.consume {
                WindowKeyDownMonitor.recordHandledShortcut(
                    actionId: "search_clips", surface: "clips.browse", event: event,
                    meta: ["text_input_focused": isTextInputFocused ? "1" : "0"]
                )
                openSearch(seedText: nil)
            }
        }
        if isSearchFieldFocused && prefs.matchesCancel(event, isTextInputFocused: isTextInputFocused || isSearchFieldFocused) {
            return WindowKeyDownMonitor.hasMarkedText(in: event.window) ? false : ClipsHelpers.consume {
                WindowKeyDownMonitor.recordHandledShortcut(
                    actionId: "search_cancel", surface: "clips.browse", event: event,
                    meta: ["text_input_focused": "1"]
                )
                clearAndCloseSearch(trigger: "escape")
            }
        }
        guard !isTextInputFocused else { return false }
        if prefs.matchesCancel(event, isTextInputFocused: false) && isSearchBarVisible {
            return ClipsHelpers.consume {
                WindowKeyDownMonitor.recordHandledShortcut(
                    actionId: "search_cancel", surface: "clips.browse", event: event,
                    meta: ["text_input_focused": "0"]
                )
                clearAndCloseSearch(trigger: "escape")
            }
        }
        if prefs.matchesReplaySentence(event) {
            guard playSelected(sentence: true, trigger: "hotkey") else { return false }
            WindowKeyDownMonitor.recordHandledShortcut(
                actionId: "replay_sentence", surface: "clips.browse", event: event,
                meta: selectedClipShortcutMeta()
            )
            return true
        }
        if prefs.matchesReplayAudio(event, isTextInputFocused: false, requireCommandForBareKey: true) {
            guard playSelected(sentence: false, trigger: "hotkey") else { return false }
            WindowKeyDownMonitor.recordHandledShortcut(
                actionId: "replay_audio", surface: "clips.browse", event: event,
                meta: selectedClipShortcutMeta()
            )
            return true
        }
        if let clip = selectedClip, prefs.matches(.lookupDictionary, event: event) {
            return ClipsHelpers.consume {
                let term = rowModel(for: clip.id)?.headword ?? clip.selectedText
                WindowKeyDownMonitor.recordHandledShortcut(
                    actionId: "lookup_dictionary", surface: "clips.browse", event: event,
                    meta: selectedClipShortcutMeta(extra: ["trigger": "hotkey_d", "term": term])
                )
                detailCommandBox.dictionaryLookupTriggerToken &+= 1
            }
        }
        if selectedClip != nil && prefs.matches(.editNote, event: event) {
            return ClipsHelpers.consume {
                WindowKeyDownMonitor.recordHandledShortcut(
                    actionId: "edit_note", surface: "clips.browse", event: event,
                    meta: selectedClipShortcutMeta()
                )
                detailCommandBox.focusNoteToken &+= 1
            }
        }
        if prefs.matches(.nextItem, event: event) {
            guard stepSelection(by: 1) else { return false }
            WindowKeyDownMonitor.recordHandledShortcut(
                actionId: "next_item", surface: "clips.browse", event: event,
                meta: selectedClipShortcutMeta()
            )
            return true
        }
        if prefs.matches(.previousItem, event: event) {
            guard stepSelection(by: -1) else { return false }
            WindowKeyDownMonitor.recordHandledShortcut(
                actionId: "previous_item", surface: "clips.browse", event: event,
                meta: selectedClipShortcutMeta()
            )
            return true
        }
        guard mods.intersection([.command, .option, .control]).isEmpty else { return false }
        if let chars = event.characters, !chars.isEmpty, chars.unicodeScalars.allSatisfy({
            !CharacterSet.controlCharacters.contains($0) && !CharacterSet.whitespacesAndNewlines.contains($0)
                && !($0.value >= 0xF700 && $0.value <= 0xF8FF)
        }) {
            return ClipsHelpers.consume {
                WindowKeyDownMonitor.recordHandledShortcut(
                    actionId: "type_to_search", surface: "clips.browse", event: event,
                    meta: ["seed": chars]
                )
                openSearch(seedText: chars)
            }
        }
        return false
    }

    private func recordBrowseTTSAudio(clip: StudyClip, text: String, sentence: Bool, wasPlaying: Bool, trigger: String) {
        let trimmed = text.dsTrimmed
        guard !trimmed.isEmpty, ClipsHelpers.hasSpeakableContent(trimmed) else { return }
        observabilityRecorder?.recordAudioEvent(
            action: wasPlaying ? .stop : .play,
            source: "native",
            skill: "clips_tts",
            barSurface: sentence ? "clips_sentence_tts" : "clips_headword_tts",
            entityType: "study_clip",
            entityId: clip.id,
            trackKind: sentence ? "sentence" : "headword",
            wasPlaying: wasPlaying,
            trigger: trigger,
            meta: [
                "text": trimmed,
                "accent": speechPlayer.accent.rawValue,
                "surface": trigger == "hotkey" ? "clips.browse" : "clips.detail",
            ]
        )
    }

    private func playSelected(sentence: Bool, trigger: String) -> Bool {
        guard let clip = selectedClip else { return false }
        let model = rowModel(for: clip.id) ?? CompactClipRowModel.build(from: clip)
        if sentence && (model.isFullSentence || model.hasDistinctContextSentence) {
            guard !model.trimmedContextSentence.isEmpty else { return false }
            let wasPlaying = speechPlayer.isPlaying(key: "sentence:\(clip.id)")
            recordBrowseTTSAudio(clip: clip, text: model.trimmedContextSentence, sentence: true, wasPlaying: wasPlaying, trigger: trigger)
            speechPlayer.playBrowseSentence(clipId: clip.id, text: model.trimmedContextSentence)
        } else {
            let wasPlaying = speechPlayer.isPlaying(key: "term:\(clip.id)")
            recordBrowseTTSAudio(clip: clip, text: model.speakableTermText, sentence: false, wasPlaying: wasPlaying, trigger: trigger)
            speechPlayer.playBrowseTerm(clipId: clip.id, text: model.speakableTermText, isFullSentence: model.isFullSentence)
        }
        return true
    }

    private func stepSelection(by delta: Int) -> Bool {
        let visible = filteredRowModels
        guard !visible.isEmpty else { return false }
        let idx = selectedClip.flatMap { cur in visible.firstIndex { $0.id == cur.id } }
            .map { min(max($0 + delta, 0), visible.count - 1) } ?? 0
        selectClip(visible[idx].id, trigger: "keyboard")
        return true
    }

    private func selectClip(_ targetClipId: Int64, trigger: String = "row") {
        guard selectedClip?.id != targetClipId else { return }
        let clip = rowModel(for: targetClipId)?.clip
        observabilityRecorder?.recordUIEvent(
            type: .clipOpen, entityType: "clip", entityId: "\(targetClipId)",
            meta: [
                "trigger": trigger, "skill": clip?.skill.rawValue ?? "",
                "priority": clip.map { "\($0.priority.rawValue)" } ?? "",
                "is_mastered": (clip?.isMastered ?? false) ? "1" : "0",
                "selected_text": clip?.selectedText ?? "",
            ]
        )
        enqueuePendingNoteFlushIfNeeded(trigger: .clipSwitch)
        ClipsOverlayHelpers.dismissTransientOverlays(speechPlayer: speechPlayer)
        selectedClipId = targetClipId
        if trigger != "row" { requestListScroll(to: targetClipId, anchor: trigger == "keyboard" ? nil : .center) }
    }

    private func selectMasteredFilter(_ next: ClipMasteredFilter, trigger: String = "toolbar") {
        guard masteredFilter != next else { return }
        let previous = masteredFilter
        enqueuePendingNoteFlushIfNeeded(trigger: .clipSwitch)
        masteredFilter = next
        recordClipAction(
            "filter_mastered", entityId: next.rawValue,
            meta: ["from": previous.rawValue, "to": next.rawValue, "trigger": trigger]
        )
        observabilityRecorder?.recordInputEvent(
            surface: "clips.browse", fieldName: "filter_mastered", action: "change",
            contentText: next.rawValue, previousText: previous.rawValue,
            entityType: "clips_view", entityId: next.rawValue, trigger: trigger
        )
    }

    private func selectNavigationFilter(_ filter: ClipNavigationFilter, trigger: String = "toolbar") {
        guard navigationFilter != filter else { return }
        let previousLabel = ClipsHelpers.scopeLabel(for: navigationFilter)
        enqueuePendingNoteFlushIfNeeded(trigger: .clipSwitch)
        navigationFilter = filter
        let label = ClipsHelpers.scopeLabel(for: filter)
        recordClipAction(
            "filter_scope", entityId: label,
            meta: ["from": previousLabel, "to": label, "scope": label, "trigger": trigger]
        )
        observabilityRecorder?.recordInputEvent(
            surface: "clips.browse", fieldName: "filter_scope", action: "change",
            contentText: label, previousText: previousLabel,
            entityType: "clips_view", entityId: label, trigger: trigger
        )
    }

    private func selectPriorityFilter(_ filter: ClipPriorityFilter, trigger: String = "toolbar") {
        guard priorityFilter != filter else { return }
        let previous = priorityFilter
        enqueuePendingNoteFlushIfNeeded(trigger: .clipSwitch)
        ClipsOverlayHelpers.dismissTransientOverlays(speechPlayer: speechPlayer)
        priorityFilter = filter
        recomputeFilteredRows()
        if selectedClipId.map({ !(filteredRowIds?.contains($0) ?? true) }) ?? true { selectedClipId = filteredRowModels.first?.id }
        requestListScroll(to: selectedClip?.id)
        recordClipAction(
            "filter_priority", entityId: filter.rawValue,
            meta: ["from": previous.rawValue, "to": filter.rawValue, "result_count": "\(filteredRowModels.count)", "trigger": trigger]
        )
        observabilityRecorder?.recordInputEvent(
            surface: "clips.browse", fieldName: "filter_priority", action: "change",
            contentText: filter.rawValue, previousText: previous.rawValue,
            entityType: "clips_view", entityId: filter.rawValue, trigger: trigger,
            meta: ["result_count": "\(filteredRowModels.count)"]
        )
    }

    private func selectSortOrder(_ order: ClipSortOrder) {
        guard sortOrder != order else { return }
        let previous = sortOrder
        enqueuePendingNoteFlushIfNeeded()
        sortOrder = order
        resortLoadedModels(using: order)
        recordClipAction("sort_order", entityId: order.rawValue, meta: ["from": previous.rawValue, "to": order.rawValue])
    }

    private static func isRowListSorted(_ rows: [CompactClipRowModel], by order: ClipSortOrder) -> Bool {
        rows.count <= 1 || !(1..<rows.count).contains { order.areInIncreasingOrder(rows[$0].clip, rows[$0 - 1].clip) }
    }

    private func resortLoadedModels(using order: ClipSortOrder) {
        guard !Self.isRowListSorted(data.rowModels, by: order) else { return }
        let sortedRows = data.rowModels.sorted { order.areInIncreasingOrder($0.clip, $1.clip) }
        (data.rowModels, data.rowIndexById) = (sortedRows, Self.buildRowIndex(for: sortedRows))
        clipsEpoch &+= 1
        recomputeFilteredRows()
    }

    private nonisolated static func consolidationSummary(for clips: [StudyClip], now: Date = Date()) -> ConsolidationSummarySnapshot {
        let queue = StudyClipConsolidationEngine.buildSprintQueue(
            clips: clips, maxCount: max(1, clips.count), now: now, includeEarlyCooldown: false
        )
        let readyDue = queue.readyUnmasteredCount + queue.eligibleSpotCheckCount
        return (readyDue > 0 || queue.coolingDownCount > 0, readyDue, queue.coolingDownCount, queue.earliestNextReadyDays)
    }

    private nonisolated static func isClipConsolidatable(_ clip: StudyClip, now: Date) -> Bool {
        !clip.isMastered || (StudyClipConsolidationEngine.daysSinceLastVerification(for: clip, now: now) ?? -1)
            >= StudyClipConsolidationEngine.longTermSpotCheckDays
    }

    private static func removingClipFromSkillSourceGroups(_ clip: StudyClip, groups: [ClipSkillSourceGroup]) -> [ClipSkillSourceGroup] {
        let src = clip.sourceTest.dsTrimmed
        return groups.compactMap { group in
            guard group.skill == clip.skill else { return group }
            var dec = false
            let sources: [ClipSourceBucket] = group.sources.compactMap { b in
                guard !dec && (src.isEmpty ? b.isUnclassified : (!b.isUnclassified && b.sourceTest == src)) else { return b }
                dec = true
                return b.count > 1 ? .init(
                    skill: b.skill, sourceTest: b.sourceTest, displayName: b.displayName,
                    count: b.count - 1, isUnclassified: b.isUnclassified, latestCreatedAt: b.latestCreatedAt
                ) : nil
            }
            let nextTotal = dec ? max(0, group.totalCount - 1) : group.totalCount
            return nextTotal > 0 ? .init(skill: group.skill, totalCount: nextTotal, sources: sources) : nil
        }
    }

    private func reloadClipsAsync(
        preserveSelection: Bool, preferredFallbackIndex: Int? = nil, scrollToSelectionOnComplete: Bool = false
    ) {
        loadGeneration &+= 1
        let generation = loadGeneration
        loadTask?.cancel()
        let (db, mastered, requestedFilter, currentSortOrder) = (databaseManager, masteredFilter, navigationFilter, sortOrder)
        let forceBook = DesktopMenuDebugBridge.shared.isDebugOverlayEnabled

        loadTask = Task { @MainActor in
            do {
                let payload = try await ClipAsyncWriteQueue.shared.enqueue {
                    let fetch: (ClipNavigationFilter) throws -> _ = {
                        try db.fetchStudyClips(mastered: mastered, filter: $0, priorityFilter: .all, sortOrder: currentSortOrder)
                    }
                    var fetched = try fetch(requestedFilter)
                    let resolved = Self.validateNavigationFilter(requestedFilter, against: fetched.skillSourceGroups)
                    if resolved != requestedFilter { fetched = try fetch(resolved) }
                    let scopeClips = mastered == .all ? fetched.clips : try db.fetchClipsForConsolidation(filter: resolved)
                    let summary = Self.consolidationSummary(for: scopeClips)
                    let libraryCount = (scopeClips.isEmpty && resolved != .all)
                        ? try db.fetchClipsForConsolidation(filter: .all).count
                        : max(scopeClips.count, fetched.totalCount)
                    let models = fetched.clips.map(CompactClipRowModel.build(from:))
                    let snap = BrowseDataSnapshot(
                        totalCount: fetched.totalCount, scopeAllStatusCount: scopeClips.count, libraryTotalCount: libraryCount,
                        readyDueCount: summary.readyDue, coolingDownCount: summary.coolingDown, earliestNextReadyDays: summary.earliestDays,
                        skillSourceGroups: fetched.skillSourceGroups, rowModels: models, rowIndexById: Self.buildRowIndex(for: models),
                        scopeMenuPlan: ClipsScopeMenuBuilder.preparePlan(
                            totalCount: fetched.totalCount, skillGroups: fetched.skillSourceGroups, forceBookHierarchy: forceBook
                        ),
                        priorityCounts: ClipsPriorityMenuBuilder.PriorityCounts.compute(from: fetched.clips),
                        hasConsolidatableClips: summary.hasConsolidatable
                    )
                    return (data: snap, resolvedFilter: resolved)
                }
                guard !Task.isCancelled, generation == loadGeneration else { return }
                (isLoadingInitialClips, loadErrorMessage, inlineErrorBanner) = (false, nil, nil)
                if payload.resolvedFilter != navigationFilter {
                    (ignoreNextNavigationFilterChange, navigationFilter) = (payload.resolvedFilter, payload.resolvedFilter)
                }
                applyDataSnapshot(payload.data)
                let keepCurrent = preserveSelection && (selectedClipId.map {
                    payload.data.rowIndexById[$0] != nil && (filteredRowIds?.contains($0) ?? true)
                } ?? false)
                if !keepCurrent { selectedClipId = fallbackSelectionId(preferredIndex: preferredFallbackIndex) }
                if scrollToSelectionOnComplete { requestListScroll(to: selectedClip?.id, anchor: .center) }
            } catch {
                guard !Task.isCancelled, generation == loadGeneration else { return }
                (isLoadingInitialClips, loadErrorMessage) = (false, error.localizedDescription)
                let errMsg = "词句读取失败：\(error.localizedDescription)"
                observabilityRecorder?.recordErrorAndRecovery(
                    category: .database, source: "clips_browse", code: "load_failed", message: error.localizedDescription
                )
                if !data.rowModels.isEmpty {
                    inlineErrorBanner = BrowseInlineError(code: "load_failed", message: errMsg) { reloadClipsAsync(preserveSelection: true) }
                }
                onShowNotice?(errMsg, .error)
            }
        }
    }

    private nonisolated static func validateNavigationFilter(
        _ filter: ClipNavigationFilter, against groups: [ClipSkillSourceGroup]
    ) -> ClipNavigationFilter {
        switch filter {
        case .all: .all
        case .skill(let skill): groups.contains { $0.skill == skill } ? filter : .all
        case .source(let skill, _), .unclassified(let skill):
            groups.first { $0.skill == skill }
                .map { g in g.sources.contains { $0.navigationFilter == filter } ? filter : .skill(skill) } ?? .all
        }
    }

    private func enqueuePendingNoteFlushIfNeeded(isDetached: Bool = false, trigger: ClipNoteActionTrigger = .flush) {
        if let pending = noteFlusher.pendingSaveIfNeeded(markEnqueued: true) {
            persistNoteAsync(clipId: pending.clipId, note: pending.note, isDetached: isDetached, trigger: trigger)
        }
    }

    private func updateOptimisticConsolidatableFlag(capturedMastered: ClipMasteredFilter) -> Bool {
        let now = Date()
        if capturedMastered == .all {
            applyCheckedConsolidatable(Self.consolidationSummary(for: data.rowModels.map(\.clip), now: now))
            return false
        }
        if data.rowModels.contains(where: { Self.isClipConsolidatable($0.clip, now: now) }) {
            data.hasConsolidatableClips = true
            return true
        }
        if capturedMastered == .unmastered {
            applyCheckedConsolidatable((false, 0, 0, nil))
            return true
        }
        return data.hasConsolidatableClips
    }

    private func recordNoteCancel(
        clipId: Int64, draftText: String, persistedNote: String, trigger: ClipNoteActionTrigger
    ) {
        let clip = rowModel(for: clipId)?.clip
        observabilityRecorder?.recordInputEvent(
            surface: "clips.detail",
            fieldName: "clip_note",
            action: "cancel",
            contentText: draftText,
            previousText: persistedNote,
            entityType: "study_clip",
            entityId: "\(clipId)",
            trigger: trigger.rawValue,
            meta: [
                "had_changes": draftText.dsTrimmed != persistedNote.dsTrimmed ? "1" : "0",
                "selected_text": clip?.selectedText ?? "",
            ]
        )
    }

    private func persistNoteAsync(
        clipId: Int64, note: String, isDetached: Bool, trigger: ClipNoteActionTrigger = .flush
    ) {
        let trimmed = note.dsTrimmed
        let startedNs = RuntimePerfSampler.monotonicUptimeNanoseconds()
        let previousClip = isDetached ? nil : rowModel(for: clipId)?.clip
        let previousNote = rowModel(for: clipId)?.clip.note
            ?? (noteFlusher.activeClipId == clipId ? noteFlusher.lastPersistedNote : "")
        let clipSelectedText = rowModel(for: clipId)?.clip.selectedText ?? ""
        if let previousClip {
            applyUpdatedClipInPlace(
                ClipsHelpers.updating(previousClip, note: trimmed),
                bumpEpoch: !searchQuery.dsTrimmed.isEmpty || previousClip.meaning.dsTrimmed.isEmpty
            )
        }
        let db = databaseManager
        let traceSpan = observabilityRecorder?.startTrace(
            name: "clip_note_save", kind: .userAction,
            attributes: ["clip_id": "\(clipId)", "trigger": trigger.rawValue]
        )
        ObsTraceScope.withTrace(traceSpan?.context) {
            ClipAsyncWriteQueue.shared.enqueueDetached({ try db.updateStudyClipNote(id: clipId, note: trimmed) }, onComplete: { result in
                let elapsedMs = ClipsHelpers.elapsedMs(since: startedNs)
                switch result {
                case .success(let saved):
                    _ = traceSpan?.end(status: .ok)
                    observabilityRecorder?.recordOptimisticUpdate(
                        action: "note_save", entityType: "clip", entityId: "\(clipId)", outcome: .committed,
                        durationMs: elapsedMs, extra: ["detached": isDetached ? "1" : "0", "trigger": trigger.rawValue]
                    )
                    recordClipAction(
                        "save_note", entityType: "clip", entityId: "\(clipId)",
                        meta: [
                            "has_note": saved.note.isEmpty ? "0" : "1",
                            "trigger": trigger.rawValue,
                            "selected_text": clipSelectedText.isEmpty ? saved.selectedText : clipSelectedText,
                        ]
                    )
                    observabilityRecorder?.recordInputEvent(
                        surface: "clips.detail",
                        fieldName: "clip_note",
                        action: "save",
                        contentText: saved.note,
                        previousText: previousNote,
                        entityType: "study_clip",
                        entityId: "\(clipId)",
                        trigger: trigger.rawValue,
                        outcome: "committed",
                        meta: [
                            "detached": isDetached ? "1" : "0",
                            "selected_text": clipSelectedText.isEmpty ? saved.selectedText : clipSelectedText,
                        ]
                    )
                    if isDetached { noteFlusher.markPersisted(saved.note, for: clipId); return }
                    let latestDraft = noteFlusher.activeClipId == clipId ? noteFlusher.draftNote.dsTrimmed : nil
                    if latestDraft == nil || latestDraft == saved.note {
                        noteFlusher.markPersisted(saved.note, for: clipId)
                        applyUpdatedClipInPlace(saved, bumpEpoch: false)
                        detailCommandBox.lastSavedClipId = clipId
                        detailCommandBox.noteSaveSuccessToken &+= 1
                    }
                    onClipsMutated(false)
                case .failure(let error):
                    _ = traceSpan?.end(status: .error, attributes: ["error": error.localizedDescription])
                    observabilityRecorder?.recordOptimisticUpdate(
                        action: "note_save", entityType: "clip", entityId: "\(clipId)", outcome: .rolledBack,
                        durationMs: elapsedMs, errorCategory: .database, errorMessage: error.localizedDescription
                    )
                    observabilityRecorder?.recordErrorAndRecovery(
                        category: .optimisticRollback, source: "clips_detail_note", code: "note_save",
                        message: error.localizedDescription, recovery: .rollback
                    )
                    observabilityRecorder?.recordInputEvent(
                        surface: "clips.detail",
                        fieldName: "clip_note",
                        action: "save",
                        contentText: trimmed,
                        previousText: previousNote,
                        entityType: "study_clip",
                        entityId: "\(clipId)",
                        trigger: trigger.rawValue,
                        outcome: "failed",
                        meta: [
                            "detached": isDetached ? "1" : "0",
                            "selected_text": clipSelectedText,
                        ]
                    )
                    noteFlusher.recordSaveFailure(error.localizedDescription, for: clipId, draftOverride: note)
                    if !isDetached {
                        if let previousClip, rowModel(for: clipId)?.clip.note == trimmed { applyUpdatedClipInPlace(previousClip) }
                        detailCommandBox.noteSaveFailureToken &+= 1
                    }
                    onShowNotice?("保存备注失败：\(error.localizedDescription)", .error)
                }
            })
        }
    }

    private func applyUpdatedClipInPlace(_ saved: StudyClip, resortIfNeeded: Bool = false, bumpEpoch: Bool = true) {
        guard let rowIdx = data.rowIndexById[saved.id], data.rowModels.indices.contains(rowIdx) else { return }
        var updatedRows = data.rowModels
        let previousPriority = updatedRows[rowIdx].clip.priority
        let updatedRow = CompactClipRowModel.build(from: saved)
        updatedRows[rowIdx] = updatedRow

        if resortIfNeeded && sortOrder == .priorityFirst && updatedRows.count > 1 {
            let beforeOK = (rowIdx == 0) || !sortOrder.areInIncreasingOrder(updatedRow.clip, updatedRows[rowIdx - 1].clip)
            let afterOK = (rowIdx == updatedRows.count - 1) || !sortOrder.areInIncreasingOrder(updatedRow.clip, updatedRows[rowIdx + 1].clip)
            if !(beforeOK && afterOK) {
                updatedRows.remove(at: rowIdx)
                let insertIdx = updatedRows.partitionPoint { sortOrder.areInIncreasingOrder(updatedRow.clip, $0.clip) }
                updatedRows.insert(updatedRow, at: insertIdx)
                data.rowIndexById = Self.buildRowIndex(for: updatedRows)
            }
        }
        data.rowModels = updatedRows
        if previousPriority != saved.priority {
            data.priorityCounts = data.priorityCounts.replacingPriority(from: previousPriority, to: saved.priority)
        }
        if bumpEpoch { clipsEpoch &+= 1 }
        recomputeFilteredRows(bumpRevision: bumpEpoch)
    }

    private func removeClipOptimistically(id clipId: Int64, decrementsScopeTotal: Bool = false) {
        let removedClip = rowModel(for: clipId)?.clip
        let previousVisibleIdx = filteredRowModels.firstIndex { $0.id == clipId }
        let wasSelected = (selectedClipId == clipId) || (selectedClipId == nil && previousVisibleIdx == 0)
        let updatedRows = data.rowModels.filter { $0.id != clipId }
        let updatedGroups = removedClip.map { Self.removingClipFromSkillSourceGroups($0, groups: data.skillSourceGroups) }
            ?? data.skillSourceGroups
        data.totalCount = max(0, data.totalCount - 1)
        if decrementsScopeTotal {
            data.scopeAllStatusCount = max(0, data.scopeAllStatusCount - 1)
            data.libraryTotalCount = max(0, data.libraryTotalCount - 1)
        }
        (data.skillSourceGroups, data.rowModels, data.rowIndexById) = (updatedGroups, updatedRows, Self.buildRowIndex(for: updatedRows))
        data.scopeMenuPlan = ClipsScopeMenuBuilder.preparePlan(
            totalCount: data.totalCount, skillGroups: updatedGroups,
            forceBookHierarchy: DesktopMenuDebugBridge.shared.isDebugOverlayEnabled
        )
        data.priorityCounts = removedClip.map { data.priorityCounts.removing(priority: $0.priority) }
            ?? ClipsPriorityMenuBuilder.PriorityCounts.compute(from: updatedRows.map(\.clip))
        clipsEpoch &+= 1
        recomputeFilteredRows()
        if wasSelected { selectedClipId = fallbackSelectionId(preferredIndex: previousVisibleIdx) }
    }

    private func updateClipPriorityAsync(_ clip: StudyClip, priority: StudyClipPriority, trigger: String = "unknown") {
        guard clip.priority != priority else { return }
        if noteFlusher.activeClipId == clip.id { enqueuePendingNoteFlushIfNeeded() }
        let previousSelectedId = selectedClipId, previousVisibleIdx = filteredRowModels.firstIndex { $0.id == clip.id }
        let nextGen = (priorityMutationGenerations[clip.id] ?? 0) &+ 1
        priorityMutationGenerations[clip.id] = nextGen
        if priorityInFlightBaseline[clip.id] == nil { priorityInFlightBaseline[clip.id] = clip.priority }

        applyUpdatedClipInPlace(clip.withPriority(priority), resortIfNeeded: true)
        let hiddenByPriorityFilter = (filteredRowIds != nil && !(filteredRowIds?.contains(clip.id) ?? true))
        if selectedClipId == clip.id, hiddenByPriorityFilter {
            selectedClipId = fallbackSelectionId(preferredIndex: previousVisibleIdx)
        } else if selectedClipId == clip.id && sortOrder == .priorityFirst {
            requestListScroll(to: clip.id, anchor: nil)
        }

        let startedNs = RuntimePerfSampler.monotonicUptimeNanoseconds()
        let db = databaseManager
        let traceSpan = observabilityRecorder?.startTrace(
            name: "clip_update_priority", kind: .userAction,
            attributes: ["clip_id": "\(clip.id)", "priority": "\(priority.rawValue)", "trigger": trigger]
        )
        ObsTraceScope.withTrace(traceSpan?.context) {
            ClipAsyncWriteQueue.shared.enqueueDetached({ try db.updateStudyClipPriority(id: clip.id, priority: priority) }, onComplete: { result in
                let isLatest = (priorityMutationGenerations[clip.id] == nextGen)
                let elapsedMs = ClipsHelpers.elapsedMs(since: startedNs)
                switch result {
                case .success(let saved):
                    _ = traceSpan?.end(status: .ok)
                    observabilityRecorder?.recordOptimisticUpdate(
                        action: "update_priority", entityType: "clip", entityId: "\(clip.id)",
                        outcome: isLatest ? .committed : .superseded, durationMs: elapsedMs
                    )
                    recordClipAction(
                        "update_priority", entityType: "clip", entityId: "\(clip.id)",
                        meta: [
                            "from": "\(clip.priority.rawValue)",
                            "to": "\(saved.priority.rawValue)",
                            "skill": clip.skill.rawValue,
                            "selected_text": clip.selectedText,
                            "trigger": trigger,
                        ]
                    )
                    observabilityRecorder?.recordInputEvent(
                        surface: trigger.hasPrefix("detail") ? "clips.detail" : "clips.browse",
                        fieldName: "clip_priority",
                        action: "change",
                        contentText: "\(saved.priority.rawValue)",
                        previousText: "\(clip.priority.rawValue)",
                        entityType: "study_clip",
                        entityId: "\(clip.id)",
                        trigger: trigger,
                        outcome: isLatest ? "committed" : "superseded",
                        meta: ["selected_text": clip.selectedText, "skill": clip.skill.rawValue]
                    )
                    if isLatest {
                        priorityInFlightBaseline.removeValue(forKey: clip.id)
                        applyUpdatedClipInPlace(saved, resortIfNeeded: true, bumpEpoch: false)
                        inlineErrorBanner = nil
                        if hiddenByPriorityFilter { onShowNotice?("已设为\(saved.priority.displayName)（已移出当前权重筛选）", .info) }
                    } else {
                        priorityInFlightBaseline[clip.id] = saved.priority
                    }
                    onClipsMutated(true)
                case .failure(let error):
                    _ = traceSpan?.end(status: .error, attributes: ["error": error.localizedDescription])
                    observabilityRecorder?.recordOptimisticUpdate(
                        action: "update_priority", entityType: "clip", entityId: "\(clip.id)",
                        outcome: isLatest ? .rolledBack : .superseded, durationMs: elapsedMs,
                        errorCategory: .database, errorMessage: error.localizedDescription
                    )
                    guard isLatest else { return }
                    observabilityRecorder?.recordErrorAndRecovery(
                        category: .optimisticRollback, source: "clips_browse", code: "update_priority",
                        message: error.localizedDescription, recovery: .rollback
                    )
                    let persisted = priorityInFlightBaseline.removeValue(forKey: clip.id) ?? clip.priority
                    if let current = rowModel(for: clip.id)?.clip {
                        applyUpdatedClipInPlace(current.withPriority(persisted), resortIfNeeded: true)
                        if previousSelectedId == clip.id, (filteredRowIds?.contains(clip.id) ?? true) { selectedClipId = clip.id }
                    }
                    let errMsg = "更新权重失败：\(error.localizedDescription)"
                    inlineErrorBanner = BrowseInlineError(code: "update_priority", message: errMsg) {
                        if let current = rowModel(for: clip.id)?.clip { updateClipPriorityAsync(current, priority: priority, trigger: "retry") }
                    }
                    onShowNotice?(errMsg, .error)
                }
            })
        }
    }

    private func beginScopedMutation(flushClipId: Int64? = nil) -> ScopedMutationContext {
        if let flushClipId, noteFlusher.activeClipId == flushClipId { enqueuePendingNoteFlushIfNeeded() }
        mutationSequence &+= 1
        return (
            mutationSequence, RuntimePerfSampler.monotonicUptimeNanoseconds(),
            masteredFilter, navigationFilter, data, selectedClipId
        )
    }

    private func finishScopedMutation<T>(
        _ result: Result<T, Error>, context: ScopedMutationContext, action: String, entityId: String,
        successNotice: String, errorPrefix: String, retryAction: (() -> Void)? = nil,
        onSuccessInScope: (T) -> Void = { _ in }, onSuccessAlways: (T) -> Void = { _ in }, onFailureAlways: () -> Void = {}
    ) {
        let sameScope = (masteredFilter == context.mastered && navigationFilter == context.navFilter)
        let elapsedMs = ClipsHelpers.elapsedMs(since: context.startedNs)
        switch result {
        case .success(let value):
            observabilityRecorder?.recordOptimisticUpdate(
                action: action, entityType: "clip", entityId: entityId, outcome: .committed, durationMs: elapsedMs
            )
            inlineErrorBanner = nil
            onSuccessAlways(value)
            if sameScope { onSuccessInScope(value) }
            onClipsMutated(true)
            onShowNotice?(successNotice, .success)
        case .failure(let error):
            observabilityRecorder?.recordOptimisticUpdate(
                action: action, entityType: "clip", entityId: entityId, outcome: .rolledBack,
                durationMs: elapsedMs, errorCategory: .database, errorMessage: error.localizedDescription
            )
            observabilityRecorder?.recordErrorAndRecovery(
                category: .optimisticRollback, source: "clips_browse", code: action,
                message: error.localizedDescription, recovery: .rollback
            )
            onFailureAlways()
            if sameScope {
                if mutationSequence == context.sequence {
                    applyDataSnapshot(context.data)
                    selectedClipId = context.selectedId
                } else {
                    reloadClipsAsync(preserveSelection: true)
                }
            }
            let message = "\(errorPrefix)：\(error.localizedDescription)"
            inlineErrorBanner = BrowseInlineError(code: action, message: message, retryAction: retryAction)
            onShowNotice?(message, .error)
        }
    }

    private nonisolated static func checkConsolidatableIfNeeded(
        db: DatabaseManager, filter: ClipNavigationFilter, needed: Bool
    ) throws -> ConsolidationSummarySnapshot? {
        needed ? consolidationSummary(for: try db.fetchClipsForConsolidation(filter: filter)) : nil
    }

    private func applyCheckedConsolidatable(_ checked: ConsolidationSummarySnapshot?) {
        guard let checked else { return }
        (data.hasConsolidatableClips, data.readyDueCount, data.coolingDownCount, data.earliestNextReadyDays) = checked
    }

    private func mutateClipMasteryAsync(_ clip: StudyClip, markMastered: Bool, trigger: String = "unknown") {
        let removeWhen: ClipMasteredFilter = markMastered ? .unmastered : .mastered
        let previousMastered = clip.isMastered ? "1" : "0"
        let nextMastered = markMastered ? "1" : "0"
        let nowStamp = ClipsHelpers.localTimestampString()
        let optimistic = markMastered
            ? ClipsHelpers.updating(
                clip, isMastered: true, masteredAt: .some(nowStamp),
                recallStreak: StudyClipConsolidationEngine.masteryTargetStreak, lastRecalledAt: .some(nowStamp)
            )
            : ClipsHelpers.updating(clip, isMastered: false, masteredAt: .some(nil), recallStreak: 0, lastRecalledAt: .some(nil))
        let ctx = beginScopedMutation(flushClipId: clip.id)
        if ctx.mastered == removeWhen { removeClipOptimistically(id: clip.id) } else { applyUpdatedClipInPlace(optimistic) }
        let needsCheck: Bool
        if markMastered || ctx.mastered == .all {
            needsCheck = updateOptimisticConsolidatableFlag(capturedMastered: ctx.mastered)
        } else {
            needsCheck = true
            data.hasConsolidatableClips = true
            if !ClipConsolidationReadiness.evaluate(for: clip).isAccented { data.readyDueCount += 1 }
        }
        let actionName = markMastered ? "mark_mastered" : "reset_progress"
        let db = databaseManager
        let traceSpan = observabilityRecorder?.startTrace(
            name: "clip_\(actionName)", kind: .userAction,
            attributes: ["clip_id": "\(clip.id)", "trigger": trigger]
        )
        ObsTraceScope.withTrace(traceSpan?.context) {
            ClipAsyncWriteQueue.shared.enqueueDetached({ () throws -> (saved: StudyClip, checked: ConsolidationSummarySnapshot?) in
                let saved = markMastered
                    ? try db.toggleStudyClipMastered(id: clip.id, isMastered: true)
                    : try db.resetStudyClipProgress(id: clip.id)
                return (saved, try Self.checkConsolidatableIfNeeded(db: db, filter: ctx.navFilter, needed: needsCheck))
            }, onComplete: { result in
                if case .success = result { _ = traceSpan?.end(status: .ok) }
                else if case .failure(let error) = result { _ = traceSpan?.end(status: .error, attributes: ["error": error.localizedDescription]) }
                finishScopedMutation(
                    result, context: ctx, action: actionName, entityId: "\(clip.id)",
                    successNotice: markMastered ? "已标记掌握" : "已重置进度",
                    errorPrefix: markMastered ? "标记已掌握失败" : "重置巩固进度失败",
                    retryAction: { mutateClipMasteryAsync(clip, markMastered: markMastered, trigger: "retry") },
                    onSuccessInScope: {
                        if ctx.mastered != removeWhen { applyUpdatedClipInPlace($0.saved, bumpEpoch: false) }
                        if let checked = $0.checked { applyCheckedConsolidatable(checked) }
                        else if !markMastered { data.hasConsolidatableClips = true }
                    },
                    onSuccessAlways: { _ in
                        recordClipAction(
                            actionName, entityType: "clip", entityId: "\(clip.id)",
                            meta: [
                                "from": previousMastered,
                                "to": nextMastered,
                                "previous_streak": "\(clip.recallStreak)",
                                "skill": clip.skill.rawValue,
                                "selected_text": clip.selectedText,
                                "trigger": trigger,
                            ]
                        )
                        observabilityRecorder?.recordInputEvent(
                            surface: trigger.hasPrefix("detail") ? "clips.detail" : "clips.browse",
                            fieldName: "clip_mastered",
                            action: actionName,
                            contentText: nextMastered,
                            previousText: previousMastered,
                            entityType: "study_clip",
                            entityId: "\(clip.id)",
                            trigger: trigger,
                            outcome: "committed",
                            meta: [
                                "previous_streak": "\(clip.recallStreak)",
                                "selected_text": clip.selectedText,
                                "skill": clip.skill.rawValue,
                            ]
                        )
                    }
                )
            })
        }
    }

    private func requestDeleteClip(_ clip: StudyClip, trigger: String) {
        observabilityRecorder?.recordClick(
            controlId: "clips_delete_request",
            surface: trigger.hasPrefix("detail") ? "clips.detail" : "clips.browse",
            entityType: "study_clip",
            entityId: "\(clip.id)",
            meta: ["trigger": trigger, "selected_text": clip.selectedText]
        )
        pendingDeleteRequest = PendingDeleteClipRequest(clip: clip, trigger: trigger)
    }

    private func deleteClipAsync(_ clip: StudyClip, trigger: String = "unknown") {
        let wasActiveInFlusher = (noteFlusher.activeClipId == clip.id)
        if wasActiveInFlusher {
            noteFlusher.suppressNextFlush = true
            ClipsOverlayHelpers.clearFirstResponder()
        }
        let ctx = beginScopedMutation()
        removeClipOptimistically(id: clip.id, decrementsScopeTotal: true)
        let needsCheck = updateOptimisticConsolidatableFlag(capturedMastered: ctx.mastered)
        let db = databaseManager
        let traceSpan = observabilityRecorder?.startTrace(
            name: "clip_delete", kind: .userAction,
            attributes: ["clip_id": "\(clip.id)", "trigger": trigger]
        )
        ObsTraceScope.withTrace(traceSpan?.context) {
            ClipAsyncWriteQueue.shared.enqueueDetached({ () throws -> ConsolidationSummarySnapshot? in
                _ = try db.deleteStudyClip(id: clip.id)
                return try Self.checkConsolidatableIfNeeded(db: db, filter: ctx.navFilter, needed: needsCheck)
            }, onComplete: { result in
                if case .success = result { _ = traceSpan?.end(status: .ok) }
                else if case .failure(let error) = result { _ = traceSpan?.end(status: .error, attributes: ["error": error.localizedDescription]) }
                finishScopedMutation(
                    result, context: ctx, action: "delete_clip", entityId: "\(clip.id)",
                    successNotice: "已删除词句", errorPrefix: "删除词句失败",
                    retryAction: { deleteClipAsync(clip, trigger: "retry") }, onSuccessInScope: applyCheckedConsolidatable,
                    onSuccessAlways: { _ in
                        recordClipAction(
                            "delete", entityType: "clip", entityId: "\(clip.id)",
                            meta: [
                                "skill": clip.skill.rawValue,
                                "selected_text": clip.selectedText,
                                "trigger": trigger,
                            ]
                        )
                        if wasActiveInFlusher { noteFlusher.clear(ifMatching: clip.id) }
                    },
                    onFailureAlways: { if wasActiveInFlusher { noteFlusher.suppressNextFlush = false } }
                )
            })
        }
    }
}

@MainActor
private final class ClipsBrowseObsBox {
    private var browseEnteredUptime: TimeInterval?
    var lastEdgeKey: String?
    var lastLoggedSearchQuery = ""
    var searchInputLogTask: Task<Void, Never>?

    func cancelSearchLogTask() {
        searchInputLogTask?.cancel()
        searchInputLogTask = nil
    }

    func enterBrowse(recorder: ObservabilityRecorder?, scope: String) {
        guard browseEnteredUptime == nil else { return }
        browseEnteredUptime = ProcessInfo.processInfo.systemUptime
        recorder?.recordScreenImpression(screen: "clips_browse", tab: "clips", segment: "browse", extra: ["scope": scope])
    }

    func leaveBrowse(recorder: ObservabilityRecorder?, reason: String) {
        guard let started = browseEnteredUptime else { return }
        browseEnteredUptime = nil
        let dwellMs = Int(max(0, (ProcessInfo.processInfo.systemUptime - started) * 1000.0).rounded())
        recorder?.recordScreenImpression(
            screen: "clips_browse", tab: "clips", segment: "browse", dwellMs: dwellMs, extra: ["reason": reason]
        )
    }
}

@MainActor
final class ClipsDetailCommandBox: ObservableObject {
    @Published var focusNoteToken = 0
    @Published var dictionaryLookupTriggerToken = 0
    @Published var noteSaveFailureToken = 0
    @Published var noteSaveSuccessToken = 0
    var lastSavedClipId: Int64?
}

@MainActor
private final class ClipsBrowseCallbackBox {
    var onSelectClip: (Int64) -> Void = { _ in }
    var onUpdatePriority: (StudyClip, StudyClipPriority, String) -> Void = { _, _, _ in }
    var onMarkMastered: (StudyClip, String) -> Void = { _, _ in }
    var onResetProgress: (StudyClip, String) -> Void = { _, _ in }
    var onRequestDelete: (StudyClip, String) -> Void = { _, _ in }
    var onSelectNavigationFilter: (ClipNavigationFilter) -> Void = { _ in }
    var onSelectMasteredFilter: (ClipMasteredFilter) -> Void = { _ in }
    var onSelectPriorityFilter: (ClipPriorityFilter) -> Void = { _ in }
    var onSelectSortOrder: (ClipSortOrder) -> Void = { _ in }
    var onToggleSearch: () -> Void = {}
    var onClearSearch: () -> Void = {}
    var onSubmitSearch: () -> Void = {}
    var onResetActiveFilters: () -> Void = {}
    var onStartConsolidation: () -> Void = {}

    lazy var itemActions: ClipItemActions = ClipItemActions(
        onUpdatePriority: { [weak self] in self?.onUpdatePriority($0, $1, "detail_more_menu") },
        onMarkMastered: { [weak self] in self?.onMarkMastered($0, "detail_more_menu") },
        onResetProgress: { [weak self] in self?.onResetProgress($0, "detail_more_menu") },
        onRequestDelete: { [weak self] in self?.onRequestDelete($0, "detail_more_menu") }
    )
}

@MainActor
private final class ClipsSearchRevealState: ObservableObject {
    @Published private(set) var isHovered = false
    private var hoveredSources: Set<Int> = []

    func setHovered(_ hovering: Bool, source: Int) {
        if hovering { hoveredSources.insert(source) } else { hoveredSources.remove(source) }
        let next = !hoveredSources.isEmpty
        if isHovered != next { isHovered = next }
    }
}

private struct ClipsBrowseToolbarView: View, Equatable {
    let scopeTitle: String
    let masteredFilter: ClipMasteredFilter
    let navigationFilter: ClipNavigationFilter
    let priorityFilter: ClipPriorityFilter
    let sortOrder: ClipSortOrder
    let totalCount: Int
    let skillSourceGroups: [ClipSkillSourceGroup]
    let scopeMenuPlan: ClipsScopeMenuPlan
    let priorityCounts: ClipsPriorityMenuBuilder.PriorityCounts
    let hasConsolidatableClips, isSearchBarVisible, captureForceHoverReveal: Bool
    let consolidateTooltip, searchTooltip: String
    let searchRevealState: ClipsSearchRevealState
    let callbacks: ClipsBrowseCallbackBox

    static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.scopeTitle == rhs.scopeTitle && lhs.masteredFilter == rhs.masteredFilter
            && lhs.navigationFilter == rhs.navigationFilter && lhs.priorityFilter == rhs.priorityFilter
            && lhs.sortOrder == rhs.sortOrder && lhs.totalCount == rhs.totalCount
            && lhs.scopeMenuPlan == rhs.scopeMenuPlan && lhs.priorityCounts == rhs.priorityCounts
            && lhs.hasConsolidatableClips == rhs.hasConsolidatableClips && lhs.consolidateTooltip == rhs.consolidateTooltip
            && lhs.isSearchBarVisible == rhs.isSearchBarVisible && lhs.captureForceHoverReveal == rhs.captureForceHoverReveal
            && lhs.searchTooltip == rhs.searchTooltip && lhs.searchRevealState === rhs.searchRevealState
            && lhs.callbacks === rhs.callbacks
    }

    private func masteredTabTooltip(for filter: ClipMasteredFilter) -> String {
        switch filter {
        case .unmastered: "待巩固与冷却中的词句"
        case .mastered: "连续 \(StudyClipConsolidationEngine.masteryTargetStreak) 次间隔复验通过的词句"
        case .all: "当前范围内的全部词句"
        }
    }

    var body: some View {
        DSPageToolbar {
            HStack(spacing: DS.Space.s2) {
                DesktopMenuButton(
                    title: scopeTitle, maxWidth: nil, debugId: "clips-scope-menu", alignment: .leading,
                    tooltip: "筛选范围：\(scopeTitle)"
                ) {
                    let plan = DesktopMenuDebugBridge.shared.isDebugOverlayEnabled
                        ? ClipsScopeMenuBuilder.preparePlan(
                            totalCount: totalCount, skillGroups: skillSourceGroups, forceBookHierarchy: true
                        ) : scopeMenuPlan
                    return ClipsScopeMenuBuilder.buildNodes(
                        from: plan, selectedFilter: navigationFilter, onSelectFilter: callbacks.onSelectNavigationFilter
                    )
                }
                ClipsToolbarSearchButtonLeaf(
                    revealState: searchRevealState, isSearchBarVisible: isSearchBarVisible,
                    captureForceHoverReveal: captureForceHoverReveal, tooltip: searchTooltip, onTap: callbacks.onToggleSearch
                )
            }
            .frame(maxWidth: 240, alignment: .leading)
        } center: {
            FlatTabs(
                items: ClipMasteredFilter.allCases,
                selection: Binding(get: { masteredFilter }, set: { callbacks.onSelectMasteredFilter($0) }),
                tooltip: masteredTabTooltip(for:), title: \.displayName
            )
            .fixedSize()
        } trailing: {
            HStack(spacing: DS.Space.s3) {
                DesktopMenuButton(
                    title: ClipsPriorityMenuBuilder.toolbarButtonTitle(priorityFilter: priorityFilter, sortOrder: sortOrder),
                    maxWidth: nil, debugId: "clips-priority-menu", alignment: .trailing,
                    tooltip: ClipsPriorityMenuBuilder.toolbarTooltip(priorityFilter: priorityFilter, sortOrder: sortOrder)
                ) {
                    ClipsPriorityMenuBuilder.buildFilterAndSortNodes(
                        priorityFilter: priorityFilter, sortOrder: sortOrder, counts: priorityCounts,
                        onSelectPriorityFilter: callbacks.onSelectPriorityFilter, onSelectSortOrder: callbacks.onSelectSortOrder
                    )
                }
                DSPrimaryButton(
                    "开始巩固", icon: .play3, compact: true, isDisabled: !hasConsolidatableClips,
                    tooltip: consolidateTooltip, action: callbacks.onStartConsolidation
                )
                .obsControlId("clips_start_consolidation")
            }
        }
        .onHover { searchRevealState.setHovered($0, source: 0) }
    }
}

private struct ClipsListPaneView<EmptyContent: View>: View {
    let visibleModels: [CompactClipRowModel]
    let activeSelectedId, forcedHoverRowId: Int64?
    let totalCount: Int
    let isSearchBarVisible, hasNarrowingFilterActive: Bool
    let priorityFilter: ClipPriorityFilter
    let appliedSearchQuery: String
    let listScrollToken: UInt64
    let listScrollTargetId: Int64?
    let listScrollAnchor: UnitPoint?
    @Binding var searchQuery: String
    var isSearchFieldFocused: FocusState<Bool>.Binding
    let searchClearTooltip: String
    let searchRevealState: ClipsSearchRevealState
    let callbacks: ClipsBrowseCallbackBox
    @ViewBuilder let emptyContent: () -> EmptyContent

    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    @ViewBuilder
    private func listFilterSummaryRow(visibleCount: Int) -> some View {
        if hasNarrowingFilterActive {
            let countLabel = !appliedSearchQuery.isEmpty
                ? "匹配 \(visibleCount) / \(totalCount) 条"
                : (priorityFilter != .all
                    ? "\(priorityFilter.priorityValue?.displayName ?? priorityFilter.displayName) · \(visibleCount) / \(totalCount) 条"
                    : "\(visibleCount) 条")
            HStack(alignment: .center, spacing: DS.Space.s2) {
                Text(countLabel).font(DS.Font.bodyTabular).foregroundStyle(DS.Color.inkSecondary)
                    .lineLimit(1).truncationMode(.tail)
                Spacer(minLength: DS.Space.s2)
                DSTextButton(
                    "重置", muted: true, flushRail: .trailing, slotHeight: DS.Font.lh20,
                    tooltip: "清除当前搜索与筛选", action: callbacks.onResetActiveFilters
                )
                .obsControlId("clips_filter_reset")
            }
            .padding(.horizontal, DS.Space.s6).padding(.vertical, DS.Space.s1)
        }
    }

    var body: some View {
        VStack(spacing: 0) {
            if isSearchBarVisible {
                DSInputField(
                    text: $searchQuery, placeholder: "搜索词句、原句、释义或备注", icon: .searchNormal, size: .regular,
                    showsClearButton: true, clearTooltip: searchClearTooltip,
                    onClear: callbacks.onClearSearch, onSubmit: callbacks.onSubmitSearch
                )
                .focused(isSearchFieldFocused)
                .padding(.horizontal, DS.Space.s6).padding(.vertical, DS.Space.s2)
                .transition(reduceMotion ? .opacity : .move(edge: .top).combined(with: .opacity))
            }
            listFilterSummaryRow(visibleCount: visibleModels.count)
            if visibleModels.isEmpty {
                VStack(spacing: 0) {
                    if !isSearchBarVisible { emptyContent() }
                    Spacer(minLength: 0)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                ScrollViewReader { scrollProxy in
                    ScrollView(.vertical) {
                        LazyVStack(spacing: DS.Space.s1) {
                            ForEach(visibleModels) { rowModel in
                                ClipCompactListRow(
                                    model: rowModel, isSelected: activeSelectedId == rowModel.id,
                                    forceHoverReveal: forcedHoverRowId == rowModel.id, callbacks: callbacks
                                )
                                .equatable().id(rowModel.id)
                            }
                        }
                        .padding(.horizontal, DS.Space.s6).padding(.vertical, DS.Space.s2)
                    }
                    .onChange(of: listScrollToken) { _, _ in
                        guard let targetId = listScrollTargetId else { return }
                        dsWithMotion(reduceMotion: reduceMotion) { scrollProxy.scrollTo(targetId, anchor: listScrollAnchor) }
                    }
                }
            }
        }
        .clipped().frame(maxWidth: .infinity, maxHeight: .infinity).background(DS.Color.canvas)
        .onHover { searchRevealState.setHovered($0, source: 1) }
        .animation(reduceMotion ? nil : .easeOut(duration: DS.Motion.select), value: isSearchBarVisible)
    }
}

private struct ClipsToolbarSearchButtonLeaf: View {
    @ObservedObject var revealState: ClipsSearchRevealState
    let isSearchBarVisible, captureForceHoverReveal: Bool
    let tooltip: String
    let onTap: () -> Void

    var body: some View {
        DSIconButton(
            .searchNormal, label: "搜索词句", tooltip: tooltip,
            layout: .inlineSlot, iconSize: .body, isActive: isSearchBarVisible, action: onTap
        )
        .obsControlId("clips_search_toggle")
        .fixedSize().layoutPriority(1)
        .intentReveal(isVisible: revealState.isHovered || isSearchBarVisible || captureForceHoverReveal)
    }
}

private struct ClipsEmptyStateView: View {
    let icon: ReiconName
    let title, subtitle: String
    var layout: DSEmptyState.Layout = .full
    var secondaryTitle: String? = nil
    var secondaryControlId: String? = nil
    var secondaryAction: (() -> Void)? = nil
    var primaryTitle: String? = nil
    var primaryControlId: String? = nil
    var primaryAction: (() -> Void)? = nil

    var body: some View {
        VStack(spacing: DS.Space.s4) {
            VStack(spacing: DS.Space.s2) {
                Reicon(icon, size: .standard, color: DS.Color.inkSecondary)
                Text(title).font(layout == .full ? DS.Font.title : DS.Font.bodyStrong)
                    .foregroundStyle(DS.Color.ink).multilineTextAlignment(.center)
                if !subtitle.isEmpty {
                    Text(subtitle).font(DS.Font.body).foregroundStyle(DS.Color.inkSecondary)
                        .lineSpacing(DS.Font.lineSpacingBodyMultiline).multilineTextAlignment(.center)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            if secondaryTitle != nil || primaryTitle != nil {
                HStack(spacing: DS.Space.s3) {
                    if let secondaryTitle, let secondaryAction {
                        DSTextButton(secondaryTitle, muted: true, action: secondaryAction)
                            .obsControlId(secondaryControlId)
                    }
                    if let primaryTitle, let primaryAction {
                        DSTextButton(primaryTitle, action: primaryAction)
                            .obsControlId(primaryControlId)
                    }
                }
            }
        }
        .frame(maxWidth: layout == .full ? 420 : 260)
        .padding(layout == .full ? DS.Space.s12 : DS.Space.s6)
        .frame(maxWidth: .infinity, maxHeight: layout == .full ? .infinity : nil, alignment: .center)
    }
}

private struct ClipDetailPlaybackHost: View {
    let clip: StudyClip
    @ObservedObject var speechPlayer: ClipSpeechPlayer
    let isActive, forceHeaderReveal: Bool
    let detailCommands: ClipsDetailCommandBox
    let noteFlusher: ClipNoteFlushCoordinator
    let onSaveNote: (Int64, String, Bool, ClipNoteActionTrigger) -> Void
    let onCancelNote: (Int64, String, String, ClipNoteActionTrigger) -> Void
    let onRecordTTSAudio: (StudyClip, String, Bool, Bool, String) -> Void
    let onNoteErrorRecovery: (ObsRecoveryAction, String) -> Void
    let callbacks: ClipsBrowseCallbackBox

    var body: some View {
        let isPlayingTerm = speechPlayer.isPlaying(key: "term:\(clip.id)")
        let isPlayingSentence = speechPlayer.isPlaying(key: "sentence:\(clip.id)")
        let detailActions = callbacks.itemActions
        ClipDetailPaneView(
            clip: clip, speechAccent: speechPlayer.accent, isActive: isActive,
            isPlayingTerm: isPlayingTerm,
            isPlayingSentence: isPlayingSentence,
            isVoiceAvailable: speechPlayer.isVoiceAvailable, forceHeaderReveal: forceHeaderReveal,
            detailCommands: detailCommands, noteFlusher: noteFlusher,
            onPlayTerm: { text, isFullSentence in
                onRecordTTSAudio(clip, text, false, isPlayingTerm, "button")
                speechPlayer.playBrowseTerm(clipId: clip.id, text: text, isFullSentence: isFullSentence)
            },
            onPlaySentence: { text in
                onRecordTTSAudio(clip, text, true, isPlayingSentence, "button")
                speechPlayer.playBrowseSentence(clipId: clip.id, text: text)
            },
            onSaveNote: onSaveNote,
            onCancelNote: onCancelNote,
            onNoteErrorRecovery: onNoteErrorRecovery,
            onUpdatePriority: { target, priority, trigger in
                if trigger == "detail_more_menu" {
                    detailActions.onUpdatePriority(target, priority)
                } else {
                    callbacks.onUpdatePriority(target, priority, trigger)
                }
            },
            onMarkMastered: { target, trigger in
                if trigger == "detail_more_menu" {
                    detailActions.onMarkMastered(target)
                } else {
                    callbacks.onMarkMastered(target, trigger)
                }
            },
            onResetProgress: { target, trigger in
                if trigger == "detail_more_menu" {
                    detailActions.onResetProgress(target)
                } else {
                    callbacks.onResetProgress(target, trigger)
                }
            },
            onRequestDelete: { target, trigger in
                if trigger == "detail_more_menu" {
                    detailActions.onRequestDelete(target)
                } else {
                    callbacks.onRequestDelete(target, trigger)
                }
            }
        )
        .equatable()
    }
}

private struct CompactClipRowModel: Identifiable, Equatable, Sendable {
    let clip: StudyClip
    let headword, previewLine, originDisplay, speakableTermText, trimmedContextSentence, searchBlob: String
    let readiness: ClipConsolidationReadiness
    let isFullSentence, hasDistinctContextSentence: Bool

    var id: Int64 { clip.id }
    func matchesSearch(_ lowercasedQuery: String) -> Bool { searchBlob.contains(lowercasedQuery) }

    static func build(from clip: StudyClip) -> CompactClipRowModel {
        let resolved = clip.resolvedDisplaySelection
        let selected = resolved.selectedText.dsTrimmed, trimmedContext = clip.contextSentence.dsTrimmed
        let headword = selected.isEmpty ? (trimmedContext.isEmpty ? "（空词句）" : trimmedContext) : selected
        let hasDistinct = StudyClipConsolidationEngine.hasDistinctContextSentence(clip, display: resolved)
        let isFull = StudyClipConsolidationEngine.isFullSentenceClip(clip, display: resolved)
        let originDisplay = ClipsHelpers.originDisplayText(for: clip)
        func firstLine(_ text: String) -> String? {
            text.split(whereSeparator: \.isNewline).lazy.compactMap { String($0).dsNonEmpty }.first
        }
        let cleaned = hasDistinct ? StudyClipConsolidationEngine.cleanedDisplayContext(for: clip).sentence.dsTrimmed : ""
        let preview = firstLine(clip.meaning) ?? firstLine(clip.note) ?? (cleaned.isEmpty ? originDisplay : cleaned)
        let speakableCandidate = isFull ? (trimmedContext.isEmpty ? headword : clip.contextSentence) : headword
        let speakable = ClipsHelpers.hasSpeakableContent(speakableCandidate) ? speakableCandidate : ""
        let blob = [headword, preview, originDisplay, trimmedContext, clip.meaning, clip.note]
            .filter { !$0.isEmpty }.joined(separator: "\n").lowercased()
        return CompactClipRowModel(
            clip: clip, headword: headword, previewLine: preview, originDisplay: originDisplay,
            speakableTermText: speakable, trimmedContextSentence: trimmedContext, searchBlob: blob,
            readiness: ClipConsolidationReadiness.evaluate(for: clip),
            isFullSentence: isFull, hasDistinctContextSentence: hasDistinct
        )
    }
}

private struct ClipCompactListRow: View, Equatable {
    let model: CompactClipRowModel
    let isSelected, forceHoverReveal: Bool
    let callbacks: ClipsBrowseCallbackBox

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var isHovered = false
    @State private var isMenuOpen = false

    static func == (lhs: ClipCompactListRow, rhs: ClipCompactListRow) -> Bool {
        lhs.model == rhs.model && lhs.isSelected == rhs.isSelected
            && lhs.forceHoverReveal == rhs.forceHoverReveal && lhs.callbacks === rhs.callbacks
    }

    private func buildActionNodes(trigger: String) -> [DesktopMenuNode] {
        let clip = model.clip
        return ClipActionMenuBuilder.buildNodes(
            for: clip,
            onUpdatePriority: { callbacks.onUpdatePriority(clip, $0, trigger) },
            onMarkMastered: { callbacks.onMarkMastered(clip, trigger) },
            onResetProgress: { callbacks.onResetProgress(clip, trigger) },
            onRequestDelete: { callbacks.onRequestDelete(clip, trigger) }
        )
    }

    private func rowLabel(_ text: String, font: Font, color: Color) -> some View {
        Text(text).font(font).foregroundStyle(color).lineLimit(1).truncationMode(.tail)
            .frame(maxWidth: .infinity, alignment: .leading).allowsHitTesting(false).accessibilityHidden(true)
    }

    var body: some View {
        let clip = model.clip, readiness = model.readiness
        let shape = RoundedRectangle(cornerRadius: DS.Radius.r8, style: .continuous)
        VStack(alignment: .leading, spacing: DS.Space.s1) {
            HStack(alignment: .center, spacing: DS.Space.s2) {
                rowLabel(model.headword, font: DS.Font.bodyStrong, color: DS.Color.ink)
                HStack(alignment: .center, spacing: DS.Space.s2) {
                    DesktopMenuIconButton(
                        .more, label: "更多操作", layout: .compactSlot, iconSize: .body,
                        alignment: .trailing, tooltip: "更多操作", onOpenChanged: { isMenuOpen = $0 },
                        nodes: { buildActionNodes(trigger: "row_menu") }
                    )
                    .obsControlId("clips_row_more_menu")
                    .intentReveal(isVisible: isSelected || isHovered || isMenuOpen || forceHoverReveal)
                    HStack(alignment: .center, spacing: DS.Space.s1) {
                        if clip.isMastered {
                            Reicon(.tickCircle, size: .inline, color: readiness.isAccented ? DS.Color.accent : DS.Color.inkSecondary)
                        } else if let progress = readiness.shortRowStatus {
                            Text(progress).font(DS.Font.bodyTabular)
                                .foregroundStyle(readiness.isAccented ? DS.Color.accent : DS.Color.inkSecondary)
                        }
                        DSChip(clip.priority.shortLabel, tone: ClipsHelpers.chipTone(for: clip.priority), size: .compact).fixedSize()
                    }
                    .allowsHitTesting(false).accessibilityHidden(true)
                }
                .fixedSize()
            }
            .frame(minHeight: DS.Font.lh20)
            rowLabel(model.previewLine, font: DS.Font.body, color: DS.Color.inkSecondary)
        }
        .padding(.vertical, DS.Space.s3).padding(.horizontal, DS.Space.s3)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background {
            DSPressableButton { callbacks.onSelectClip(model.id) } label: { isPressed in
                shape.fill(dsInteractiveFill(
                    isDisabled: false, isPressed: isPressed, isActive: isSelected,
                    isHovered: isHovered || isMenuOpen || forceHoverReveal
                )).contentShape(shape)
            }
            .obsControlId("clips_list_row")
            .accessibilityLabel("\(model.headword)，\(clip.priority.displayName)，\(readiness.compactLabel)，\(model.previewLine)")
            .accessibilityAddTraits(isSelected ? .isSelected : [])
        }
        .obsEntityContext(["clip_id": "\(model.id)", "skill": clip.skill.rawValue])
        .animation(DS.Motion.hoverAnimation(reduceMotion: reduceMotion), value: isHovered)
        .dsTrackHover($isHovered)
        .contextMenu {
            ClipActionMenuBuilder.contextMenuContent(
                for: buildActionNodes(trigger: "context_menu"),
                clipId: model.id,
                surface: "clips.browse"
            )
        }
    }
}

extension ClipsHelpers {
    static func instrumentedErrorBanner(
        _ message: String,
        isBar: Bool = false,
        retryControlId: String? = nil,
        dismissControlId: String,
        onRetry: (() -> Void)? = nil,
        onDismiss: @escaping () -> Void
    ) -> some View {
        DSInlineBanner(message, icon: .warning, style: isBar ? .bar : .compact) {
            if let onRetry {
                DSTextButton("重试", flushRail: .horizontal, slotHeight: DS.Font.lh20, action: onRetry)
                    .obsControlId(retryControlId)
            }
            DSIconButton(.xmark, label: "关闭错误提示", tooltip: "关闭", layout: .compactSlot, iconSize: .inline, action: onDismiss)
                .obsControlId(dismissControlId)
        }
    }
}
