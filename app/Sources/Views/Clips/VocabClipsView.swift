import AppKit
import IELTSData
import SwiftUI

public struct VocabClipsView: View {
    private static let clipsSprintNotification = Notification.Name("IELTSCaptureSetClipsSprint")
    private static let clipsHoverNotification = Notification.Name("IELTSCaptureClipsHover")

    private struct BrowseDataSnapshot: Sendable {
        var totalCount = 0
        var scopeAllStatusCount = 0
        var libraryTotalCount = 0
        var readyDueCount = 0
        var coolingDownCount = 0
        var earliestNextReadyDays: Int?
        var skillSourceGroups: [ClipSkillSourceGroup] = []
        var rowModels: [CompactClipRowModel] = []
        var rowIndexById: [Int64: Int] = [:]
        var scopeMenuPlan: ClipsScopeMenuPlan = .empty
        var priorityCounts: ClipsPriorityMenuBuilder.PriorityCounts = .zero
        var hasConsolidatableClips = false
    }

    private typealias ScopedMutationContext = (
        sequence: UInt64, mastered: ClipMasteredFilter, navFilter: ClipNavigationFilter, data: BrowseDataSnapshot, selectedId: Int64?
    )

    private struct BrowseInlineError {
        let message: String
        let retryAction: (() -> Void)?
    }

    private static let priorityEmptyTitles: [ClipPriorityFilter: String] = [
        .high: "暂无高频词句", .medium: "暂无中频词句", .low: "暂无低频词句", .unrated: "暂无待标词句",
    ]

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
    @State private var isSearchExpanded = false
    @FocusState private var isSearchFieldFocused: Bool
    @State private var pendingDeleteClip: StudyClip?
    @State private var loadGeneration: UInt64 = 0
    @State private var mutationSequence: UInt64 = 0
    @State private var loadTask: Task<Void, Never>?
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
    @State private var noteFlusher = ClipNoteFlushCoordinator()
    @State private var speechHolder = UnobservedBox(ClipSpeechPlayer())

    private var speechPlayer: ClipSpeechPlayer { speechHolder.value }
    private var detailCommandBox: ClipsDetailCommandBox { detailCommandHolder.value }
    private var isSearchBarVisible: Bool { isSearchExpanded || !searchQuery.isEmpty }

    public init(
        databaseManager: DatabaseManager,
        refreshToken: Int,
        isActive: Bool = true,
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

    private var itemActions: ClipItemActions {
        ClipItemActions(
            onUpdatePriority: { updateClipPriorityAsync($0, priority: $1) },
            onMarkMastered: { mutateClipMasteryAsync($0, markMastered: true) },
            onResetProgress: { mutateClipMasteryAsync($0, markMastered: false) },
            onRequestDelete: { pendingDeleteClip = $0 }
        )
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

    public var body: some View {
        let isBrowseVisible = !isConsolidating
        let isBrowseActive = isActive && isBrowseVisible
        let isSprintActive = isActive && isConsolidating

        ZStack {
            browseWorkspace
                .opacity(isBrowseVisible ? 1 : 0)
                .allowsHitTesting(isBrowseVisible)
                .accessibilityHidden(!isBrowseVisible)
                .intentRevealActive(isBrowseActive)
                .zIndex(0)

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
                    .intentRevealActive(isSprintActive)
                    .transition(.opacity)
                }
            }
            .allowsHitTesting(isConsolidating)
            .animation(reduceMotion ? nil : .easeOut(duration: 0.20), value: isConsolidating)
            .zIndex(1)
        }
        .background(DS.Color.canvas)
        .confirmationDialog(
            "删除词句？",
            isPresented: Binding(get: { pendingDeleteClip != nil }, set: { if !$0 { pendingDeleteClip = nil } }),
            titleVisibility: .visible, presenting: pendingDeleteClip
        ) { clipToDelete in
            Button("删除", role: .destructive) {
                pendingDeleteClip = nil
                deleteClipAsync(clipToDelete)
            }
            Button("取消", role: .cancel) { pendingDeleteClip = nil }
        } message: { clipToDelete in
            let label = ClipsHelpers.truncatedLabel(
                clipToDelete.resolvedDisplaySelection.selectedText.dsNonEmpty ?? clipToDelete.contextSentence
            )
            Text("将永久删除「\(label)」及其备注与巩固记录，此操作无法撤销。")
        }
        .onReceive(NotificationCenter.default.publisher(for: Self.clipsSprintNotification)) { handleSprintNotification($0.object) }
        .onReceive(NotificationCenter.default.publisher(for: Self.clipsHoverNotification)) {
            captureForceHoverReveal = ($0.object as? Bool) ?? false
        }
        .onAppear {
            speechPlayer.onUnavailable = { message in onShowNotice?(message, .info) }
            loadBrowseIfNeeded()
        }
        .onDisappear {
            loadTask?.cancel()
            loadTask = nil
            enqueuePendingNoteFlushIfNeeded(isDetached: true)
            ClipsOverlayHelpers.dismissTransientOverlays()
            speechPlayer.onUnavailable = nil
            speechPlayer.teardown()
        }
        .onChange(of: isActive) { _, active in
            if active { loadBrowseIfNeeded() } else { suspendBrowseInteractions() }
        }
        .onChange(of: refreshToken) { _, _ in
            if isActive && !isConsolidating { reloadClipsAsync(preserveSelection: true) } else { needsReloadWhenBrowseVisible = true }
        }
        .onChange(of: masteredFilter) { _, _ in reloadAfterFilterChange() }
        .onChange(of: navigationFilter) { _, newFilter in
            if newFilter == ignoreNextNavigationFilterChange { ignoreNextNavigationFilterChange = nil } else { reloadAfterFilterChange() }
        }
        .onChange(of: searchQuery) { _, _ in recomputeFilteredRows() }
        .onChange(of: isSearchFieldFocused) { was, now in if was && !now && searchQuery.isEmpty { isSearchExpanded = false } }
    }

    private func loadBrowseIfNeeded() {
        guard isActive, !hasLoadedInitialClips || (needsReloadWhenBrowseVisible && !isConsolidating) else { return }
        hasLoadedInitialClips = true
        needsReloadWhenBrowseVisible = false
        reloadClipsAsync(preserveSelection: true)
    }

    private func handleSprintNotification(_ object: Any?) {
        let sprint: (enter: Bool, autoReveal: Bool)
        if let enter = object as? Bool { sprint = (enter, false) }
        else if let raw = object as? String { sprint = ClipsHelpers.parseSprintMode(raw) }
        else { return }
        if sprint.enter { enterConsolidationSprint(autoReveal: sprint.autoReveal, clearHover: true) }
        else { exitConsolidationSprint() }
    }

    private var browseWorkspace: some View {
        VStack(spacing: 0) {
            browseToolbar
            if let banner = inlineErrorBanner {
                DSInlineBanner(banner.message, icon: .warning, style: .bar) {
                    if let retry = banner.retryAction {
                        DSTextButton("重试", flushRail: .horizontal, slotHeight: DS.Font.lh20) {
                            inlineErrorBanner = nil
                            retry()
                        }
                    }
                    DSIconButton(.xmark, label: "关闭错误提示", tooltip: "关闭", layout: .compactSlot, iconSize: .inline) {
                        inlineErrorBanner = nil
                    }
                }
                .transition(.opacity)
            }
            browseContentArea.frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .background(DS.Color.canvas)
        .animation(DS.Motion.hoverAnimation(reduceMotion: reduceMotion), value: inlineErrorBanner != nil)
        .background(
            WindowKeyDownMonitor(isActive: isActive && !isConsolidating && pendingDeleteClip == nil) { event in
                MainActor.assumeIsolated {
                    handleBrowseKeyDown(event, isTextInputFocused: WindowKeyDownMonitor.isTextInputFocused(in: event.window))
                }
            }
            .frame(width: 0, height: 0)
        )
    }

    private var hasExtraFilterActive: Bool {
        navigationFilter != .all || priorityFilter != .all || masteredFilter != .all
    }

    private var hasNarrowingFilterActive: Bool {
        !searchQuery.dsTrimmed.isEmpty || priorityFilter != .all || navigationFilter != .all
    }

    private func resetFilters(includeMastered: Bool) {
        enqueuePendingNoteFlushIfNeeded()
        ClipsOverlayHelpers.dismissTransientOverlays(speechPlayer: speechPlayer)
        searchQuery = ""
        isSearchExpanded = false
        isSearchFieldFocused = false
        ClipsOverlayHelpers.clearFirstResponder()
        priorityFilter = .all
        let willReload = navigationFilter != .all || (includeMastered && masteredFilter != .all)
        if navigationFilter != .all { navigationFilter = .all }
        if includeMastered && masteredFilter != .all { masteredFilter = .all }
        if !willReload {
            recomputeFilteredRows()
            requestListScroll(to: selectedClip?.id, anchor: .center)
        }
    }

    private func resetAllFilters() { resetFilters(includeMastered: true) }
    private func resetActiveFilters() { resetFilters(includeMastered: false) }

    private var consolidateButtonTooltip: String {
        if !data.hasConsolidatableClips {
            if data.scopeAllStatusCount == 0 {
                return "当前范围暂无词句，请在复盘或刷题中划词收录"
            }
            return "当前范围词句已全部掌握，满 \(StudyClipConsolidationEngine.longTermSpotCheckDays) 天后将自动进入远期抽查"
        }
        if data.readyDueCount > 0 {
            return "开始巩固当前范围（\(data.readyDueCount) 项待巩固）"
        }
        if data.coolingDownCount > 0 {
            return "当前范围有 \(data.coolingDownCount) 项冷却中（最快 \(data.earliestNextReadyDays ?? 1) 天后复验），点击可提前加练"
        }
        return "开始巩固当前范围"
    }

    @ViewBuilder
    private func emptyClipsView(layout: DSEmptyState.Layout) -> some View {
        let trimmedQuery = searchQuery.dsTrimmed
        if let loadErr = loadErrorMessage, data.rowModels.isEmpty {
            ClipsEmptyStateView(
                icon: .warning,
                title: "词句读取失败",
                subtitle: loadErr,
                layout: layout,
                primaryTitle: "重新加载",
                primaryAction: { reloadClipsAsync(preserveSelection: true) }
            )
        } else if !trimmedQuery.isEmpty {
            let clipped = ClipsHelpers.truncatedLabel(trimmedQuery, maxChars: 24)
            ClipsEmptyStateView(
                icon: .searchNormal,
                title: "未找到匹配词句",
                subtitle: "在「\(currentScopeDisplayName)」下没有包含「\(clipped)」的记录。",
                layout: layout,
                secondaryTitle: hasExtraFilterActive ? "重置全部筛选" : nil,
                secondaryAction: hasExtraFilterActive ? resetAllFilters : nil,
                primaryTitle: "清除搜索",
                primaryAction: clearAndCloseSearch
            )
        } else if priorityFilter != .all {
            ClipsEmptyStateView(
                icon: .frame5,
                title: Self.priorityEmptyTitles[priorityFilter] ?? "暂无词句",
                subtitle: "当前范围内共有 \(data.totalCount) 条词句，切换权重即可浏览全部。",
                layout: layout,
                primaryTitle: "显示全部权重",
                primaryAction: { selectPriorityFilter(.all) }
            )
        } else if navigationFilter != .all {
            let statusSuffix = masteredFilter == .all ? "" : masteredFilter.displayName
            ClipsEmptyStateView(
                icon: .frame5,
                title: "「\(currentScopeDisplayName)」暂无\(statusSuffix)词句",
                subtitle: masteredFilter == .unmastered
                    ? "该来源下的词句可能已掌握，或可切回全部范围浏览。"
                    : "可切回全部词句范围，或切换掌握状态查看。",
                layout: layout,
                secondaryTitle: masteredFilter != .all ? "查看全部状态" : nil,
                secondaryAction: masteredFilter != .all ? { masteredFilter = .all } : nil,
                primaryTitle: "查看全部词句",
                primaryAction: { selectNavigationFilter(.all) }
            )
        } else if masteredFilter == .unmastered && data.scopeAllStatusCount > 0 {
            ClipsEmptyStateView(
                icon: .tickCircle,
                title: "词句已全部掌握",
                subtitle: "共 \(data.scopeAllStatusCount) 条词句已掌握，满 \(StudyClipConsolidationEngine.longTermSpotCheckDays) 天后会自动进入巩固远期抽查。",
                layout: layout,
                primaryTitle: "查看已掌握",
                primaryAction: { masteredFilter = .mastered }
            )
        } else if masteredFilter == .mastered && data.scopeAllStatusCount > 0 {
            ClipsEmptyStateView(
                icon: .clock2,
                title: "暂无已掌握词句",
                subtitle: "连续 \(StudyClipConsolidationEngine.masteryTargetStreak) 次间隔复验通过后，词句会自动归入已掌握。",
                layout: layout,
                secondaryTitle: data.hasConsolidatableClips ? "开始巩固" : nil,
                secondaryAction: data.hasConsolidatableClips ? { enterConsolidationSprint() } : nil,
                primaryTitle: "查看未掌握",
                primaryAction: { masteredFilter = .unmastered }
            )
        } else {
            ClipsEmptyStateView(
                icon: .frame5,
                title: "词句本还是空的",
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
                    .opacity(showSplit ? 1 : 0)
                    .allowsHitTesting(showSplit)
                    .accessibilityHidden(!showSplit)
                    .zIndex(0)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private func masteredTabTooltip(for filter: ClipMasteredFilter) -> String {
        switch filter {
        case .unmastered: return "待巩固与冷却中的词句"
        case .mastered: return "连续 \(StudyClipConsolidationEngine.masteryTargetStreak) 次间隔复验通过的词句"
        case .all: return "当前范围内的全部词句"
        }
    }

    private var browseToolbar: some View {
        DSPageToolbar {
            HStack(spacing: DS.Space.s2) {
                DesktopMenuButton(
                    title: currentScopeDisplayName, maxWidth: nil,
                    debugId: "clips-scope-menu", alignment: .leading,
                    tooltip: "筛选范围：\(currentScopeDisplayName)"
                ) {
                    let plan = DesktopMenuDebugBridge.shared.isDebugOverlayEnabled
                        ? ClipsScopeMenuBuilder.preparePlan(
                            totalCount: data.totalCount, skillGroups: data.skillSourceGroups, forceBookHierarchy: true
                        )
                        : data.scopeMenuPlan
                    return ClipsScopeMenuBuilder.buildNodes(
                        from: plan, selectedFilter: navigationFilter, onSelectFilter: selectNavigationFilter
                    )
                }
                ClipsToolbarSearchButtonLeaf(
                    revealState: searchRevealBox.value,
                    isSearchBarVisible: isSearchBarVisible,
                    captureForceHoverReveal: captureForceHoverReveal,
                    tooltip: ClipsShortcutText.withKey("搜索词句", ClipsShortcutText.key(for: .searchClips))
                ) {
                    if isSearchBarVisible && searchQuery.isEmpty { clearAndCloseSearch() } else { openSearch(seedText: nil) }
                }
            }
            .frame(maxWidth: 240, alignment: .leading)
        } center: {
            FlatTabs(
                items: ClipMasteredFilter.allCases,
                selection: Binding(get: { masteredFilter }, set: {
                    guard masteredFilter != $0 else { return }
                    let previous = masteredFilter
                    enqueuePendingNoteFlushIfNeeded()
                    masteredFilter = $0
                    recordClipAction("filter_mastered", entityId: $0.rawValue, meta: ["from": previous.rawValue, "to": $0.rawValue])
                }),
                tooltip: masteredTabTooltip(for:),
                title: \.displayName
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
                        priorityFilter: priorityFilter, sortOrder: sortOrder, counts: data.priorityCounts,
                        onSelectPriorityFilter: selectPriorityFilter, onSelectSortOrder: selectSortOrder
                    )
                }
                DSPrimaryButton(
                    "开始巩固", icon: .play3, compact: true,
                    isDisabled: !data.hasConsolidatableClips, tooltip: consolidateButtonTooltip
                ) { enterConsolidationSprint() }
            }
        }
        .onHover { searchRevealBox.value.setHovered($0, source: 0) }
    }

    private func reloadAfterFilterChange() {
        enqueuePendingNoteFlushIfNeeded()
        ClipsOverlayHelpers.dismissTransientOverlays(speechPlayer: speechPlayer)
        reloadClipsAsync(preserveSelection: true, scrollToSelectionOnComplete: true)
    }

    private func suspendBrowseInteractions() {
        enqueuePendingNoteFlushIfNeeded()
        isSearchFieldFocused = false
        ClipsOverlayHelpers.clearFirstResponder()
        ClipsOverlayHelpers.dismissTransientOverlays(speechPlayer: speechPlayer)
    }

    private func enterConsolidationSprint(autoReveal: Bool? = nil, clearHover: Bool = false) {
        if clearHover { captureForceHoverReveal = false }
        suspendBrowseInteractions()
        if let autoReveal { captureAutoRevealSprint = autoReveal }
        isConsolidating = true
    }

    private func exitConsolidationSprint() {
        captureAutoRevealSprint = false
        ClipsOverlayHelpers.dismissTransientOverlays()
        isConsolidating = false
        if needsReloadWhenBrowseVisible {
            needsReloadWhenBrowseVisible = false
            reloadClipsAsync(preserveSelection: true)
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
            isSearchEmptyInSplit: isSearchEmptyInSplit, searchQuery: searchQuery, masteredFilter: masteredFilter,
            navigationFilter: navigationFilter, priorityFilter: priorityFilter, totalCount: data.totalCount
        )
        return ReviewSplitContainer(
            minLeftWidth: 280, minRightWidth: 420, defaultRatio: 0.32, ratioStorageKey: "ielts.clips.splitRatio.twoPane",
            isActive: isSplitActive, leftVersion: leftVersion, rightVersion: rightVersion
        ) {
            clipListPane
        } right: {
            if let clip = activeSelectedClip {
                ClipDetailPlaybackHost(
                    clip: clip, speechPlayer: speechPlayer, isActive: isSplitActive,
                    forceHeaderReveal: captureForceHoverReveal, detailCommands: detailCommandBox,
                    noteFlusher: noteFlusher, onSaveNote: persistNoteAsync, actions: itemActions
                )
            } else if isSearchEmptyInSplit {
                emptyClipsView(layout: .full).background(DS.Color.canvas)
            } else {
                DS.Color.canvas
            }
        }
    }

    @ViewBuilder
    private func listFilterSummaryRow(visibleCount: Int) -> some View {
        if hasNarrowingFilterActive {
            let trimmed = searchQuery.dsTrimmed
            let countLabel: String = {
                if !trimmed.isEmpty {
                    return "匹配 \(visibleCount) / \(data.totalCount) 条"
                }
                if priorityFilter != .all {
                    let tier = priorityFilter.priorityValue?.displayName ?? priorityFilter.displayName
                    return "\(tier) · \(visibleCount) / \(data.totalCount) 条"
                }
                return "\(visibleCount) 条"
            }()
            HStack(alignment: .center, spacing: DS.Space.s2) {
                Text(countLabel)
                    .font(DS.Font.bodyTabular)
                    .foregroundStyle(DS.Color.inkSecondary)
                    .lineLimit(1)
                    .truncationMode(.tail)
                Spacer(minLength: DS.Space.s2)
                DSTextButton(
                    "重置", muted: true, flushRail: .trailing, slotHeight: DS.Font.lh20,
                    tooltip: "清除当前搜索与筛选", action: resetActiveFilters
                )
            }
            .padding(.horizontal, DS.Space.s6)
            .padding(.vertical, DS.Space.s1)
        }
    }

    private var clipListPane: some View {
        let visibleModels = filteredRowModels
        let activeSelectedId = selectedClip?.id
        let forcedHoverRowId = captureForceHoverReveal
            ? (visibleModels.first { $0.id != activeSelectedId }?.id ?? activeSelectedId) : nil
        let actions = itemActions

        return VStack(spacing: 0) {
            if isSearchBarVisible {
                DSInputField(
                    text: $searchQuery, placeholder: "搜索词句、原句、释义或备注", icon: .searchNormal, size: .regular,
                    showsClearButton: true,
                    clearTooltip: ClipsShortcutText.withKey("清除搜索", ClipsShortcutText.key(for: .cancelOrBack)),
                    onClear: clearAndCloseSearch, onSubmit: {
                        isSearchFieldFocused = false
                        let q = searchQuery.dsTrimmed
                        if !q.isEmpty {
                            recordClipAction("search_query", meta: ["query_len": "\(q.count)", "result_count": "\(filteredRowModels.count)"])
                        }
                    }
                )
                .focused($isSearchFieldFocused)
                .padding(.horizontal, DS.Space.s6)
                .padding(.vertical, DS.Space.s2)
                .transition(reduceMotion ? .opacity : .move(edge: .top).combined(with: .opacity))
            }
            listFilterSummaryRow(visibleCount: visibleModels.count)
            if visibleModels.isEmpty {
                VStack(spacing: 0) {
                    if !isSearchBarVisible {
                        emptyClipsView(layout: .compact)
                    }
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
                                    forceHoverReveal: forcedHoverRowId == rowModel.id,
                                    onSelect: { selectClip($0, trigger: "row") },
                                    onPlayTerm: {
                                        speechPlayer.playBrowseTerm(
                                            clipId: $0.id, text: $0.speakableTermText, isFullSentence: $0.isFullSentence
                                        )
                                    },
                                    onPlaySentence: { speechPlayer.playBrowseSentence(clipId: $0.id, text: $0.contextSentence) },
                                    actions: actions
                                )
                                .equatable()
                                .id(rowModel.id)
                            }
                        }
                        .padding(.horizontal, DS.Space.s6)
                        .padding(.vertical, DS.Space.s2)
                    }
                    .onChange(of: listScrollToken) { _, _ in
                        guard let targetId = listScrollTargetId else { return }
                        let anchor = listScrollAnchor
                        dsWithMotion(reduceMotion: reduceMotion) { scrollProxy.scrollTo(targetId, anchor: anchor) }
                    }
                }
            }
        }
        .clipped()
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(DS.Color.canvas)
        .onHover { searchRevealBox.value.setHovered($0, source: 1) }
        .animation(reduceMotion ? nil : .easeOut(duration: DS.Motion.select), value: isSearchBarVisible)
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

    private static func navigationFilterLabel(_ filter: ClipNavigationFilter) -> String {
        switch filter {
        case .all: "all"
        case .skill(let skill): "skill:\(skill.rawValue)"
        case .source(let skill, let source): "source:\(skill.rawValue):\(source)"
        case .unclassified(let skill): "unclassified:\(skill.rawValue)"
        }
    }

    private func openSearch(seedText: String?) {
        let wasVisible = isSearchBarVisible
        if let seedText, !seedText.isEmpty { searchQuery.append(seedText) }
        isSearchExpanded = true
        if !wasVisible {
            recordClipAction("search_open", meta: ["seeded": (seedText?.isEmpty == false) ? "1" : "0"])
        }
        Task { @MainActor in
            await Task.yield()
            isSearchFieldFocused = true
        }
    }

    private func clearAndCloseSearch() {
        let hadQuery = !searchQuery.dsTrimmed.isEmpty
        if hadQuery || isSearchExpanded {
            recordClipAction("search_clear", meta: ["had_query": hadQuery ? "1" : "0"])
        }
        searchQuery = ""
        isSearchExpanded = false
        isSearchFieldFocused = false
        ClipsOverlayHelpers.clearFirstResponder()
        recomputeFilteredRows()
        requestListScroll(to: selectedClip?.id, anchor: .center)
    }

    private func requestListScroll(to clipId: Int64?, anchor: UnitPoint? = .center) {
        guard let clipId else { return }
        listScrollTargetId = clipId
        listScrollAnchor = anchor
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
        let trimmed = searchQuery.dsTrimmed
        if trimmed.isEmpty && priorityFilter == .all {
            filteredRowModels = data.rowModels
            filteredRowIds = nil
        } else {
            let matched = data.rowModels.filter {
                priorityFilter.matches($0.clip.priority) && (trimmed.isEmpty || $0.matchesSearch(trimmed))
            }
            filteredRowModels = matched
            filteredRowIds = Set(matched.map(\.id))
        }
        if bumpRevision { filteredRowsRevision &+= 1 }
    }

    private nonisolated static func buildRowIndex(for models: [CompactClipRowModel]) -> [Int64: Int] {
        Dictionary(uniqueKeysWithValues: models.enumerated().map { ($1.id, $0) })
    }

    @MainActor
    private func handleBrowseKeyDown(_ event: NSEvent, isTextInputFocused: Bool) -> Bool {
        guard DesktopMenuManager.shared.activePanelWindows.isEmpty else { return false }
        let prefs = WorkbenchPreferencesStore.shared
        let mods = event.modifierFlags.intersection([.command, .option, .control, .shift])

        let searchBinding = prefs.binding(for: .searchClips)
        if (!isTextInputFocused || searchBinding.isSafeWhileTyping), prefs.matches(.searchClips, event: event) {
            return ClipsHelpers.consume { openSearch(seedText: nil) }
        }
        if isSearchFieldFocused && prefs.matchesCancel(event, isTextInputFocused: isTextInputFocused || isSearchFieldFocused) {
            return WindowKeyDownMonitor.hasMarkedText(in: event.window) ? false : ClipsHelpers.consume(clearAndCloseSearch)
        }
        guard !isTextInputFocused else { return false }
        if prefs.matchesCancel(event, isTextInputFocused: false) && isSearchBarVisible { return ClipsHelpers.consume(clearAndCloseSearch) }
        if prefs.matchesReplaySentence(event) { return playSelected(sentence: true) }
        if prefs.matchesReplayAudio(event, isTextInputFocused: false, requireCommandForBareKey: true) {
            return playSelected(sentence: false)
        }
        if selectedClip != nil && prefs.matches(.lookupDictionary, event: event) {
            return ClipsHelpers.consume { detailCommandBox.dictionaryLookupTriggerToken &+= 1 }
        }
        if selectedClip != nil && prefs.matches(.editNote, event: event) {
            return ClipsHelpers.consume { detailCommandBox.focusNoteToken &+= 1 }
        }
        if prefs.matches(.nextItem, event: event) { return stepSelection(by: 1) }
        if prefs.matches(.previousItem, event: event) { return stepSelection(by: -1) }
        guard mods.intersection([.command, .option, .control]).isEmpty else { return false }
        if let chars = event.characters, !chars.isEmpty, chars.unicodeScalars.allSatisfy({
            !CharacterSet.controlCharacters.contains($0) && !CharacterSet.whitespacesAndNewlines.contains($0)
                && !($0.value >= 0xF700 && $0.value <= 0xF8FF)
        }) {
            return ClipsHelpers.consume { openSearch(seedText: chars) }
        }
        return false
    }

    private func playSelected(sentence: Bool) -> Bool {
        guard let clip = selectedClip else { return false }
        let model = rowModel(for: clip.id) ?? CompactClipRowModel.build(from: clip)
        if sentence && (model.isFullSentence || model.hasDistinctContextSentence) {
            guard !model.trimmedContextSentence.isEmpty else { return false }
            speechPlayer.playBrowseSentence(clipId: clip.id, text: model.trimmedContextSentence)
        } else {
            speechPlayer.playBrowseTerm(clipId: clip.id, text: model.speakableTermText, isFullSentence: model.isFullSentence)
        }
        return true
    }

    private func stepSelection(by delta: Int) -> Bool {
        let visible = filteredRowModels
        guard !visible.isEmpty else { return false }
        let idx = selectedClip
            .flatMap { cur in visible.firstIndex { $0.id == cur.id } }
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
            ]
        )
        enqueuePendingNoteFlushIfNeeded()
        ClipsOverlayHelpers.dismissTransientOverlays(speechPlayer: speechPlayer)
        selectedClipId = targetClipId
        if trigger != "row" { requestListScroll(to: targetClipId, anchor: trigger == "keyboard" ? nil : .center) }
    }

    private func selectNavigationFilter(_ filter: ClipNavigationFilter) {
        guard navigationFilter != filter else { return }
        enqueuePendingNoteFlushIfNeeded()
        navigationFilter = filter
        recordClipAction("filter_scope", entityId: Self.navigationFilterLabel(filter), meta: ["scope": Self.navigationFilterLabel(filter)])
    }

    private func selectPriorityFilter(_ filter: ClipPriorityFilter) {
        guard priorityFilter != filter else { return }
        let previous = priorityFilter
        enqueuePendingNoteFlushIfNeeded()
        ClipsOverlayHelpers.dismissTransientOverlays(speechPlayer: speechPlayer)
        priorityFilter = filter
        recomputeFilteredRows()
        if selectedClipId.map({ !(filteredRowIds?.contains($0) ?? true) }) ?? true { selectedClipId = filteredRowModels.first?.id }
        requestListScroll(to: selectedClip?.id)
        recordClipAction(
            "filter_priority", entityId: filter.rawValue,
            meta: ["from": previous.rawValue, "to": filter.rawValue, "result_count": "\(filteredRowModels.count)"]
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
        data.rowModels = sortedRows
        data.rowIndexById = Self.buildRowIndex(for: sortedRows)
        clipsEpoch &+= 1
        recomputeFilteredRows()
    }

    private nonisolated static func consolidationSummary(
        for clips: [StudyClip], now: Date = Date()
    ) -> (hasConsolidatable: Bool, readyDue: Int, coolingDown: Int, earliestDays: Int?) {
        let queue = StudyClipConsolidationEngine.buildSprintQueue(
            clips: clips, maxCount: max(1, clips.count), now: now, includeEarlyCooldown: false
        )
        let readyDue = queue.readyUnmasteredCount + queue.eligibleSpotCheckCount
        let hasAny = readyDue > 0 || queue.coolingDownCount > 0
        return (hasAny, readyDue, queue.coolingDownCount, queue.earliestNextReadyDays)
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
        let db = databaseManager
        let mastered = masteredFilter
        let requestedFilter = navigationFilter
        let currentSortOrder = sortOrder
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
                    let now = Date()
                    let scopeClips = mastered == .all ? fetched.clips : try db.fetchClipsForConsolidation(filter: resolved)
                    let summary = Self.consolidationSummary(for: scopeClips, now: now)
                    let libraryCount: Int
                    if scopeClips.isEmpty && resolved != .all {
                        libraryCount = try db.fetchClipsForConsolidation(filter: .all).count
                    } else {
                        libraryCount = max(scopeClips.count, fetched.totalCount)
                    }
                    let models = fetched.clips.map(CompactClipRowModel.build(from:))
                    let snap = BrowseDataSnapshot(
                        totalCount: fetched.totalCount,
                        scopeAllStatusCount: scopeClips.count,
                        libraryTotalCount: libraryCount,
                        readyDueCount: summary.readyDue,
                        coolingDownCount: summary.coolingDown,
                        earliestNextReadyDays: summary.earliestDays,
                        skillSourceGroups: fetched.skillSourceGroups,
                        rowModels: models, rowIndexById: Self.buildRowIndex(for: models),
                        scopeMenuPlan: ClipsScopeMenuBuilder.preparePlan(
                            totalCount: fetched.totalCount, skillGroups: fetched.skillSourceGroups, forceBookHierarchy: forceBook
                        ),
                        priorityCounts: ClipsPriorityMenuBuilder.PriorityCounts.compute(from: fetched.clips),
                        hasConsolidatableClips: summary.hasConsolidatable
                    )
                    return (data: snap, resolvedFilter: resolved)
                }
                guard !Task.isCancelled, generation == loadGeneration else { return }
                isLoadingInitialClips = false
                loadErrorMessage = nil
                inlineErrorBanner = nil
                if payload.resolvedFilter != navigationFilter {
                    ignoreNextNavigationFilterChange = payload.resolvedFilter
                    navigationFilter = payload.resolvedFilter
                }
                applyDataSnapshot(payload.data)
                let keepCurrent = preserveSelection && (selectedClipId.map {
                    payload.data.rowIndexById[$0] != nil && (filteredRowIds?.contains($0) ?? true)
                } ?? false)
                if !keepCurrent { selectedClipId = fallbackSelectionId(preferredIndex: preferredFallbackIndex) }
                if scrollToSelectionOnComplete { requestListScroll(to: selectedClip?.id, anchor: .center) }
            } catch {
                guard !Task.isCancelled, generation == loadGeneration else { return }
                isLoadingInitialClips = false
                loadErrorMessage = error.localizedDescription
                if !data.rowModels.isEmpty {
                    inlineErrorBanner = BrowseInlineError(
                        message: "词句读取失败：\(error.localizedDescription)",
                        retryAction: { reloadClipsAsync(preserveSelection: true) }
                    )
                }
                onShowNotice?("词句读取失败：\(error.localizedDescription)", .error)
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

    private func enqueuePendingNoteFlushIfNeeded(isDetached: Bool = false) {
        if let pending = noteFlusher.pendingSaveIfNeeded(markEnqueued: true) {
            persistNoteAsync(clipId: pending.clipId, note: pending.note, isDetached: isDetached)
        }
    }

    private func updateOptimisticConsolidatableFlag(capturedMastered: ClipMasteredFilter) -> Bool {
        let now = Date()
        if capturedMastered == .all {
            let summary = Self.consolidationSummary(for: data.rowModels.map(\.clip), now: now)
            data.hasConsolidatableClips = summary.hasConsolidatable
            data.readyDueCount = summary.readyDue
            data.coolingDownCount = summary.coolingDown
            data.earliestNextReadyDays = summary.earliestDays
            return false
        }
        if data.rowModels.contains(where: { Self.isClipConsolidatable($0.clip, now: now) }) {
            data.hasConsolidatableClips = true
            return true
        }
        if capturedMastered == .unmastered {
            data.hasConsolidatableClips = false
            data.readyDueCount = 0
            data.coolingDownCount = 0
            data.earliestNextReadyDays = nil
            return true
        }
        return data.hasConsolidatableClips
    }

    private func persistNoteAsync(clipId: Int64, note: String, isDetached: Bool) {
        let trimmed = note.dsTrimmed
        let previousClip = isDetached ? nil : rowModel(for: clipId)?.clip
        if let previousClip {
            let needsRowBump = !searchQuery.dsTrimmed.isEmpty || previousClip.meaning.dsTrimmed.isEmpty
            applyUpdatedClipInPlace(ClipsHelpers.updating(previousClip, note: trimmed), bumpEpoch: needsRowBump)
        }
        let db = databaseManager
        ClipAsyncWriteQueue.shared.enqueueDetached({
            try db.updateStudyClipNote(id: clipId, note: trimmed)
        }, onComplete: { result in
            switch result {
            case .success(let saved):
                recordClipAction(
                    "save_note", entityType: "clip", entityId: "\(clipId)",
                    meta: ["has_note": saved.note.isEmpty ? "0" : "1"]
                )
                if isDetached {
                    noteFlusher.markPersisted(saved.note, for: clipId)
                    return
                }
                let latestDraft = noteFlusher.activeClipId == clipId ? noteFlusher.draftNote.dsTrimmed : nil
                if latestDraft == nil || latestDraft == saved.note {
                    noteFlusher.markPersisted(saved.note, for: clipId)
                    applyUpdatedClipInPlace(saved, bumpEpoch: false)
                    detailCommandBox.lastSavedClipId = clipId
                    detailCommandBox.noteSaveSuccessToken &+= 1
                }
                onClipsMutated(false)
            case .failure(let error):
                noteFlusher.recordSaveFailure(error.localizedDescription, for: clipId, draftOverride: note)
                if !isDetached {
                    if let previousClip, rowModel(for: clipId)?.clip.note == trimmed { applyUpdatedClipInPlace(previousClip) }
                    detailCommandBox.noteSaveFailureToken &+= 1
                }
                onShowNotice?("保存备注失败：\(error.localizedDescription)", .error)
            }
        })
    }

    private func applyUpdatedClipInPlace(_ saved: StudyClip, resortIfNeeded: Bool = false, bumpEpoch: Bool = true) {
        guard let rowIdx = data.rowIndexById[saved.id], data.rowModels.indices.contains(rowIdx) else { return }
        var updatedRows = data.rowModels
        let previousPriority = updatedRows[rowIdx].clip.priority
        let updatedRow = CompactClipRowModel.build(from: saved)
        updatedRows[rowIdx] = updatedRow

        if resortIfNeeded && sortOrder == .priorityFirst && updatedRows.count > 1 {
            let beforeOK = (rowIdx == 0) || !sortOrder.areInIncreasingOrder(updatedRow.clip, updatedRows[rowIdx - 1].clip)
            let afterOK = (rowIdx == updatedRows.count - 1)
                || !sortOrder.areInIncreasingOrder(updatedRow.clip, updatedRows[rowIdx + 1].clip)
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
        data.skillSourceGroups = updatedGroups
        data.rowModels = updatedRows
        data.rowIndexById = Self.buildRowIndex(for: updatedRows)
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

    private func updateClipPriorityAsync(_ clip: StudyClip, priority: StudyClipPriority) {
        guard clip.priority != priority else { return }
        if noteFlusher.activeClipId == clip.id { enqueuePendingNoteFlushIfNeeded() }
        let previousSelectedId = selectedClipId
        let previousVisibleIdx = filteredRowModels.firstIndex { $0.id == clip.id }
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

        let db = databaseManager
        ClipAsyncWriteQueue.shared.enqueueDetached({
            try db.updateStudyClipPriority(id: clip.id, priority: priority)
        }, onComplete: { result in
            let isLatest = (priorityMutationGenerations[clip.id] == nextGen)
            switch result {
            case .success(let saved):
                recordClipAction(
                    "update_priority", entityType: "clip", entityId: "\(clip.id)",
                    meta: ["from": "\(clip.priority.rawValue)", "to": "\(saved.priority.rawValue)", "skill": clip.skill.rawValue]
                )
                if isLatest {
                    priorityInFlightBaseline.removeValue(forKey: clip.id)
                    applyUpdatedClipInPlace(saved, resortIfNeeded: true, bumpEpoch: false)
                    inlineErrorBanner = nil
                    if hiddenByPriorityFilter {
                        onShowNotice?("已设为\(saved.priority.displayName)（已移出当前权重筛选）", .info)
                    }
                } else {
                    priorityInFlightBaseline[clip.id] = saved.priority
                }
                onClipsMutated(true)
            case .failure(let error):
                guard isLatest else { return }
                let persisted = priorityInFlightBaseline.removeValue(forKey: clip.id) ?? clip.priority
                if let current = rowModel(for: clip.id)?.clip {
                    applyUpdatedClipInPlace(current.withPriority(persisted), resortIfNeeded: true)
                    if previousSelectedId == clip.id, (filteredRowIds?.contains(clip.id) ?? true) { selectedClipId = clip.id }
                }
                let errMsg = "更新权重失败：\(error.localizedDescription)"
                inlineErrorBanner = BrowseInlineError(message: errMsg) {
                    if let current = rowModel(for: clip.id)?.clip { updateClipPriorityAsync(current, priority: priority) }
                }
                onShowNotice?(errMsg, .error)
            }
        })
    }

    private func beginScopedMutation(flushClipId: Int64? = nil) -> ScopedMutationContext {
        if let flushClipId, noteFlusher.activeClipId == flushClipId { enqueuePendingNoteFlushIfNeeded() }
        mutationSequence &+= 1
        return (mutationSequence, masteredFilter, navigationFilter, data, selectedClipId)
    }

    private func finishScopedMutation<T>(
        _ result: Result<T, Error>, context: ScopedMutationContext,
        successNotice: String, errorPrefix: String, retryAction: (() -> Void)? = nil,
        onSuccessInScope: (T) -> Void = { _ in }, onSuccessAlways: (T) -> Void = { _ in }, onFailureAlways: () -> Void = {}
    ) {
        let sameScope = (masteredFilter == context.mastered && navigationFilter == context.navFilter)
        switch result {
        case .success(let value):
            inlineErrorBanner = nil
            onSuccessAlways(value)
            if sameScope { onSuccessInScope(value) }
            onClipsMutated(true)
            onShowNotice?(successNotice, .success)
        case .failure(let error):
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
            inlineErrorBanner = BrowseInlineError(message: message, retryAction: retryAction)
            onShowNotice?(message, .error)
        }
    }

    private typealias ConsolidationSummarySnapshot = (hasConsolidatable: Bool, readyDue: Int, coolingDown: Int, earliestDays: Int?)

    private nonisolated static func checkConsolidatableIfNeeded(
        db: DatabaseManager, filter: ClipNavigationFilter, needed: Bool
    ) throws -> ConsolidationSummarySnapshot? {
        needed ? consolidationSummary(for: try db.fetchClipsForConsolidation(filter: filter)) : nil
    }

    private func applyCheckedConsolidatable(_ checked: ConsolidationSummarySnapshot?) {
        guard let checked else { return }
        data.hasConsolidatableClips = checked.hasConsolidatable
        data.readyDueCount = checked.readyDue
        data.coolingDownCount = checked.coolingDown
        data.earliestNextReadyDays = checked.earliestDays
    }

    private func mutateClipMasteryAsync(_ clip: StudyClip, markMastered: Bool) {
        let removeWhen: ClipMasteredFilter = markMastered ? .unmastered : .mastered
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
            if !ClipConsolidationReadiness.evaluate(for: clip).isAccented {
                data.readyDueCount += 1
            }
        }
        let db = databaseManager
        ClipAsyncWriteQueue.shared.enqueueDetached({ () throws -> (saved: StudyClip, checked: ConsolidationSummarySnapshot?) in
            let saved = markMastered
                ? try db.toggleStudyClipMastered(id: clip.id, isMastered: true)
                : try db.resetStudyClipProgress(id: clip.id)
            return (saved, try Self.checkConsolidatableIfNeeded(db: db, filter: ctx.navFilter, needed: needsCheck))
        }, onComplete: { result in
            finishScopedMutation(
                result, context: ctx,
                successNotice: markMastered ? "已标记掌握" : "已重置进度",
                errorPrefix: markMastered ? "标记已掌握失败" : "重置巩固进度失败",
                retryAction: { mutateClipMasteryAsync(clip, markMastered: markMastered) },
                onSuccessInScope: {
                    if ctx.mastered != removeWhen { applyUpdatedClipInPlace($0.saved, bumpEpoch: false) }
                    if let checked = $0.checked {
                        applyCheckedConsolidatable(checked)
                    } else if !markMastered {
                        data.hasConsolidatableClips = true
                    }
                },
                onSuccessAlways: { _ in
                    recordClipAction(
                        markMastered ? "mark_mastered" : "reset_progress",
                        entityType: "clip", entityId: "\(clip.id)",
                        meta: ["skill": clip.skill.rawValue]
                    )
                }
            )
        })
    }

    private func deleteClipAsync(_ clip: StudyClip) {
        let wasActiveInFlusher = (noteFlusher.activeClipId == clip.id)
        if wasActiveInFlusher {
            noteFlusher.suppressNextFlush = true
            ClipsOverlayHelpers.clearFirstResponder()
        }
        let ctx = beginScopedMutation()
        removeClipOptimistically(id: clip.id, decrementsScopeTotal: true)
        let needsCheck = updateOptimisticConsolidatableFlag(capturedMastered: ctx.mastered)
        let db = databaseManager
        ClipAsyncWriteQueue.shared.enqueueDetached({ () throws -> ConsolidationSummarySnapshot? in
            _ = try db.deleteStudyClip(id: clip.id)
            return try Self.checkConsolidatableIfNeeded(db: db, filter: ctx.navFilter, needed: needsCheck)
        }, onComplete: { result in
            finishScopedMutation(
                result, context: ctx, successNotice: "已删除词句", errorPrefix: "删除词句失败",
                retryAction: { deleteClipAsync(clip) },
                onSuccessInScope: applyCheckedConsolidatable,
                onSuccessAlways: { _ in
                    recordClipAction("delete", entityType: "clip", entityId: "\(clip.id)", meta: ["skill": clip.skill.rawValue])
                    if wasActiveInFlusher { noteFlusher.clear(ifMatching: clip.id) }
                },
                onFailureAlways: { if wasActiveInFlusher { noteFlusher.suppressNextFlush = false } }
            )
        })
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
private final class ClipsSearchRevealState: ObservableObject {
    @Published private(set) var isHovered = false
    private var hoveredSources: Set<Int> = []

    func setHovered(_ hovering: Bool, source: Int) {
        if hovering { hoveredSources.insert(source) } else { hoveredSources.remove(source) }
        let next = !hoveredSources.isEmpty
        if isHovered != next { isHovered = next }
    }
}

private struct ClipsToolbarSearchButtonLeaf: View {
    @ObservedObject var revealState: ClipsSearchRevealState
    let isSearchBarVisible: Bool
    let captureForceHoverReveal: Bool
    let tooltip: String
    let onTap: () -> Void

    var body: some View {
        DSIconButton(
            .searchNormal, label: "搜索词句", tooltip: tooltip,
            layout: .inlineSlot, iconSize: .body, isActive: isSearchBarVisible, action: onTap
        )
        .fixedSize()
        .layoutPriority(1)
        .intentReveal(isVisible: revealState.isHovered || isSearchBarVisible || captureForceHoverReveal)
    }
}

private struct ClipsEmptyStateView: View {
    let icon: ReiconName
    let title: String
    let subtitle: String
    var layout: DSEmptyState.Layout = .full
    var secondaryTitle: String? = nil
    var secondaryAction: (() -> Void)? = nil
    var primaryTitle: String? = nil
    var primaryAction: (() -> Void)? = nil

    var body: some View {
        VStack(spacing: DS.Space.s4) {
            VStack(spacing: DS.Space.s2) {
                Reicon(icon, size: .standard, color: DS.Color.inkSecondary)
                Text(title)
                    .font(layout == .full ? DS.Font.title : DS.Font.bodyStrong)
                    .foregroundStyle(DS.Color.ink)
                    .multilineTextAlignment(.center)
                if !subtitle.isEmpty {
                    Text(subtitle)
                        .font(DS.Font.body)
                        .foregroundStyle(DS.Color.inkSecondary)
                        .lineSpacing(DS.Font.lineSpacingBodyMultiline)
                        .multilineTextAlignment(.center)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            if secondaryTitle != nil || primaryTitle != nil {
                HStack(spacing: DS.Space.s3) {
                    if let secondaryTitle, let secondaryAction {
                        DSTextButton(secondaryTitle, muted: true, action: secondaryAction)
                    }
                    if let primaryTitle, let primaryAction {
                        DSTextButton(primaryTitle, action: primaryAction)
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
    let isActive: Bool
    let forceHeaderReveal: Bool
    let detailCommands: ClipsDetailCommandBox
    let noteFlusher: ClipNoteFlushCoordinator
    let onSaveNote: (Int64, String, Bool) -> Void
    let actions: ClipItemActions

    var body: some View {
        ClipDetailPaneView(
            clip: clip, speechAccent: speechPlayer.accent, isActive: isActive,
            isPlayingTerm: speechPlayer.isPlaying(key: "term:\(clip.id)"),
            isPlayingSentence: speechPlayer.isPlaying(key: "sentence:\(clip.id)"),
            isVoiceAvailable: speechPlayer.isVoiceAvailable,
            forceHeaderReveal: forceHeaderReveal, detailCommands: detailCommands, noteFlusher: noteFlusher,
            onPlayTerm: { speechPlayer.playBrowseTerm(clipId: clip.id, text: $0, isFullSentence: $1) },
            onPlaySentence: { speechPlayer.playBrowseSentence(clipId: clip.id, text: $0) },
            onSaveNote: onSaveNote, actions: actions
        )
        .equatable()
    }
}

private struct CompactClipRowModel: Identifiable, Equatable, Sendable {
    let clip: StudyClip
    let headword: String
    let previewLine: String
    let originDisplay: String
    let readiness: ClipConsolidationReadiness
    let isFullSentence: Bool
    let hasDistinctContextSentence: Bool
    let speakableTermText: String
    let trimmedContextSentence: String

    var id: Int64 { clip.id }

    func matchesSearch(_ query: String) -> Bool {
        [headword, previewLine, originDisplay, clip.contextSentence, clip.meaning, clip.note].contains {
            $0.range(of: query, options: [.caseInsensitive]) != nil
        }
    }

    static func build(from clip: StudyClip) -> CompactClipRowModel {
        let resolved = clip.resolvedDisplaySelection
        let selected = resolved.selectedText.dsTrimmed
        let trimmedContext = clip.contextSentence.dsTrimmed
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
        return CompactClipRowModel(
            clip: clip, headword: headword, previewLine: preview, originDisplay: originDisplay,
            readiness: ClipConsolidationReadiness.evaluate(for: clip),
            isFullSentence: isFull, hasDistinctContextSentence: hasDistinct,
            speakableTermText: speakable, trimmedContextSentence: trimmedContext
        )
    }
}

private struct ClipCompactListRow: View, Equatable {
    let model: CompactClipRowModel
    let isSelected: Bool
    let forceHoverReveal: Bool
    let onSelect: (Int64) -> Void
    let onPlayTerm: (CompactClipRowModel) -> Void
    let onPlaySentence: (StudyClip) -> Void
    let actions: ClipItemActions

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var isHovered = false
    @State private var isMenuOpen = false

    static func == (lhs: ClipCompactListRow, rhs: ClipCompactListRow) -> Bool {
        lhs.model == rhs.model && lhs.isSelected == rhs.isSelected && lhs.forceHoverReveal == rhs.forceHoverReveal
    }

    private func buildActionNodes() -> [DesktopMenuNode] {
        let clip = model.clip
        return ClipActionMenuBuilder.buildNodes(
            for: clip, isFullSentence: model.isFullSentence, hasContextSentence: model.hasDistinctContextSentence,
            onPlayTerm: { onPlayTerm(model) }, onPlaySentence: { onPlaySentence(clip) },
            onUpdatePriority: { actions.onUpdatePriority(clip, $0) }, onMarkMastered: { actions.onMarkMastered(clip) },
            onResetProgress: { actions.onResetProgress(clip) }, onRequestDelete: { actions.onRequestDelete(clip) }
        )
    }

    private func rowLabel(_ text: String, font: Font, color: Color) -> some View {
        Text(text).font(font).foregroundStyle(color).lineLimit(1).truncationMode(.tail)
            .frame(maxWidth: .infinity, alignment: .leading).allowsHitTesting(false).accessibilityHidden(true)
    }

    var body: some View {
        let clip = model.clip
        let readiness = model.readiness
        let shape = RoundedRectangle(cornerRadius: DS.Radius.r8, style: .continuous)
        VStack(alignment: .leading, spacing: DS.Space.s1) {
            HStack(alignment: .center, spacing: DS.Space.s2) {
                rowLabel(model.headword, font: DS.Font.bodyStrong, color: DS.Color.ink)
                HStack(alignment: .center, spacing: DS.Space.s2) {
                    DesktopMenuIconButton(
                        .more, label: "更多操作", layout: .compactSlot, iconSize: .body,
                        alignment: .trailing, tooltip: "更多操作", onOpenChanged: { isMenuOpen = $0 }, nodes: buildActionNodes
                    )
                    .intentReveal(isVisible: isSelected || isHovered || isMenuOpen || forceHoverReveal)
                    HStack(alignment: .center, spacing: DS.Space.s1) {
                        if clip.isMastered {
                            Reicon(.tickCircle, size: .inline, color: readiness.isAccented ? DS.Color.accent : DS.Color.inkSecondary)
                        } else if let progress = readiness.shortRowStatus {
                            Text(progress)
                                .font(DS.Font.bodyTabular)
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
            DSPressableButton { onSelect(model.id) } label: { isPressed in
                shape.fill(dsInteractiveFill(
                    isDisabled: false, isPressed: isPressed, isActive: isSelected,
                    isHovered: isHovered || isMenuOpen || forceHoverReveal
                )).contentShape(shape)
            }
            .accessibilityLabel("\(model.headword)，\(clip.priority.displayName)，\(readiness.compactLabel)，\(model.previewLine)")
            .accessibilityAddTraits(isSelected ? .isSelected : [])
        }
        .animation(DS.Motion.hoverAnimation(reduceMotion: reduceMotion), value: isHovered)
        .dsTrackHover($isHovered)
        .contextMenu { ClipActionMenuBuilder.contextMenuContent(for: buildActionNodes()) }
    }
}
