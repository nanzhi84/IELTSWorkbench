import IELTSData
import SwiftUI

struct ClipsScopeMenuPlan: Equatable, Sendable {
    struct LeafEntry: Equatable, Sendable {
        let id, title, countText: String
        let filter: ClipNavigationFilter
    }

    enum SourceItem: Equatable, Sendable {
        case leaf(LeafEntry)
        case book(id: String, title: String, countText: String, filters: Set<ClipNavigationFilter>, children: [LeafEntry])
    }

    struct SkillSection: Equatable, Sendable {
        let skill: Skill
        let countText: String
        let sources: [SourceItem]
    }

    let totalCountText: String
    let skillSections: [SkillSection]
    static let empty = ClipsScopeMenuPlan(totalCountText: "0", skillSections: [])
}

enum ClipsScopeMenuBuilder {
    static let bookHierarchyThreshold = 12

    private struct PlanCacheKey: Hashable {
        let totalCount: Int
        let skillGroups: [ClipSkillSourceGroup]
        let forceBookHierarchy: Bool
    }

    private static let planCache = BoundedValueCache<PlanCacheKey, ClipsScopeMenuPlan>(countLimit: 16)

    static func preparePlan(
        totalCount: Int, skillGroups: [ClipSkillSourceGroup], forceBookHierarchy: Bool = false
    ) -> ClipsScopeMenuPlan {
        let key = PlanCacheKey(totalCount: totalCount, skillGroups: skillGroups, forceBookHierarchy: forceBookHierarchy)
        return planCache.getOrInsert(key) {
            ClipsScopeMenuPlan(
                totalCountText: "\(totalCount)",
                skillSections: skillGroups.map {
                    .init(
                        skill: $0.skill, countText: "\($0.totalCount)",
                        sources: buildSourceItems(for: $0.skill, buckets: $0.sources, forceBookHierarchy: forceBookHierarchy)
                    )
                }
            )
        }
    }

    static func buildNodes(
        from plan: ClipsScopeMenuPlan, selectedFilter: ClipNavigationFilter,
        onSelectFilter: @escaping (ClipNavigationFilter) -> Void
    ) -> [DesktopMenuNode] {
        func filterItem(_ id: String, _ title: String, _ count: String, _ filter: ClipNavigationFilter) -> DesktopMenuNode {
            .item(id: id, title: title, trailingText: count, isSelected: selectedFilter == filter) { onSelectFilter(filter) }
        }
        func leafNode(_ e: ClipsScopeMenuPlan.LeafEntry) -> DesktopMenuNode { filterItem(e.id, e.title, e.countText, e.filter) }
        var groups: [DesktopMenuNode] = [.group(id: "m5:all-group", items: [filterItem("m5:all", "全部词句", plan.totalCountText, .all)])]
        if !plan.skillSections.isEmpty {
            groups.append(.group(id: "m5:skills-group", items: plan.skillSections.map { section in
                let skill = section.skill
                guard !section.sources.isEmpty else {
                    return filterItem("m5:skill:\(skill.rawValue)", skill.displayName, section.countText, .skill(skill))
                }
                let sourceNodes: [DesktopMenuNode] = section.sources.map { item in
                    switch item {
                    case .leaf(let entry): leafNode(entry)
                    case .book(let id, let title, let countText, let filters, let children):
                        .submenu(
                            id: id, title: title, trailingText: countText,
                            isSelected: filters.contains(selectedFilter), children: children.map(leafNode)
                        )
                    }
                }
                return .submenu(
                    id: "m5:skill:\(skill.rawValue)", title: skill.displayName,
                    trailingText: section.countText, isSelected: selectedFilter.skill == skill,
                    children: [
                        .group(id: "m5:skill:all-group:\(skill.rawValue)", items: [
                            filterItem("m5:skill:all:\(skill.rawValue)", "全部\(skill.displayName)", section.countText, .skill(skill)),
                        ]),
                        .group(id: "m5:skill:sources-group:\(skill.rawValue)", items: sourceNodes),
                    ]
                )
            }))
        }
        return groups
    }

    private static func buildSourceItems(
        for skill: Skill, buckets: [ClipSourceBucket], forceBookHierarchy: Bool
    ) -> [ClipsScopeMenuPlan.SourceItem] {
        func leaf(_ bucket: ClipSourceBucket, _ title: String) -> ClipsScopeMenuPlan.LeafEntry {
            .init(id: "m5:source:\(bucket.id)", title: title, countText: "\(bucket.count)", filter: bucket.navigationFilter)
        }
        func flatItems() -> [ClipsScopeMenuPlan.SourceItem] { buckets.map { .leaf(leaf($0, $0.displayName)) } }
        guard forceBookHierarchy || buckets.count >= bookHierarchyThreshold else { return flatItems() }

        var orderedKeys: [String] = []
        var entriesByKey: [String: [(bucket: ClipSourceBucket, leafTitle: String)]] = [:]
        for bucket in buckets {
            let (key, title): (String, String) = bucket.isUnclassified
                ? (StudyClipSourceOrganizer.unclassifiedDisplayName, bucket.displayName)
                : (extractBookTitle(from: bucket.displayName, skill: skill) ?? ("其他来源", bucket.displayName))
            if entriesByKey[key] == nil { orderedKeys.append(key) }
            entriesByKey[key, default: []].append((bucket, title))
        }
        let bookGroups = orderedKeys.compactMap { key in entriesByKey[key].map { (title: key, entries: $0) } }
        let hasMulti = bookGroups.contains { $0.entries.count >= 2 }
        guard forceBookHierarchy ? hasMulti : (bookGroups.count >= 2 && hasMulti) else { return flatItems() }
        return bookGroups.map { book in
            if book.entries.count == 1, let only = book.entries.first { return .leaf(leaf(only.bucket, only.bucket.displayName)) }
            return .book(
                id: "m5:book:\(skill.rawValue):\(book.title)", title: book.title,
                countText: "\(book.entries.reduce(0) { $0 + $1.bucket.count })",
                filters: Set(book.entries.map(\.bucket.navigationFilter)),
                children: book.entries.map { leaf($0.bucket, $0.leafTitle) }
            )
        }
    }

    private static func extractBookTitle(from displayName: String, skill: Skill) -> (String, String)? {
        let trimmed = displayName.dsTrimmed
        guard !trimmed.isEmpty else { return nil }
        let formatted = StudyClipSourceOrganizer.formatDisplayName(for: trimmed)
        let parsed = CanonicalTestIdentity.parseTestHeader(
            from: formatted, skill: skill, allowWritingTaskStrip: skill == .writing
        )
        guard let rawBook = parsed.canonicalBookOrSeriesTitle?.dsNonEmpty else { return nil }
        let groupTitle = (rawBook == "真经") ? "雅思真经" : rawBook
        let leafTitle = stripLeadingGroupTitle(rawBook: rawBook, displayGroupTitle: groupTitle, from: formatted)
            ?? stripLeadingGroupTitle(rawBook: rawBook, displayGroupTitle: groupTitle, from: trimmed)
            ?? formatted
        return (groupTitle, leafTitle)
    }

    private static func stripLeadingGroupTitle(rawBook: String, displayGroupTitle: String, from candidate: String) -> String? {
        let clean = candidate.dsTrimmed
        guard !clean.isEmpty else { return nil }
        var prefixes: [String] = [displayGroupTitle]
        if rawBook != displayGroupTitle { prefixes.append(rawBook) }
        if rawBook == "真经" { prefixes.append(contentsOf: ["雅思真经", "真经"]) }
        let separators = CharacterSet(charactersIn: " \t-_/·|:：—–")
        for prefix in prefixes where clean.range(of: prefix, options: [.anchored, .caseInsensitive]) != nil {
            let remainder = String(clean.dropFirst(prefix.count)).trimmingCharacters(in: separators)
            if !remainder.isEmpty { return remainder }
        }
        return nil
    }
}

enum ClipsPriorityMenuBuilder {
    struct PriorityCounts: Equatable, Sendable {
        let total: Int
        let byPriority: [StudyClipPriority: Int]
        static let zero = PriorityCounts(total: 0, byPriority: [:])

        func count(for filter: ClipPriorityFilter) -> Int { filter.priorityValue.map { byPriority[$0] ?? 0 } ?? total }

        static func compute(from clips: [StudyClip]) -> PriorityCounts {
            var counts: [StudyClipPriority: Int] = [:]
            for clip in clips { counts[clip.priority, default: 0] += 1 }
            return PriorityCounts(total: clips.count, byPriority: counts)
        }

        func replacingPriority(from old: StudyClipPriority, to new: StudyClipPriority) -> PriorityCounts {
            guard old != new else { return self }
            var next = byPriority
            next[old] = max(0, (next[old] ?? 0) - 1)
            next[new, default: 0] += 1
            return PriorityCounts(total: total, byPriority: next)
        }

        func removing(priority: StudyClipPriority) -> PriorityCounts {
            var next = byPriority
            next[priority] = max(0, (next[priority] ?? 0) - 1)
            return PriorityCounts(total: max(0, total - 1), byPriority: next)
        }
    }

    static func toolbarButtonTitle(priorityFilter: ClipPriorityFilter, sortOrder: ClipSortOrder) -> String {
        switch priorityFilter {
        case .all: sortOrder == .priorityFirst ? "权重" : "最新"
        case .high: "高权重"
        case .medium: "中权重"
        case .low: "低权重"
        case .unrated: "待标"
        }
    }

    static func toolbarTooltip(priorityFilter: ClipPriorityFilter, sortOrder: ClipSortOrder) -> String {
        "权重筛选与排序（\(priorityFilter.priorityValue?.displayName ?? priorityFilter.displayName)，\(sortOrder.displayName)）"
    }

    static func buildFilterAndSortNodes(
        priorityFilter: ClipPriorityFilter, sortOrder: ClipSortOrder, counts: PriorityCounts,
        onSelectPriorityFilter: @escaping (ClipPriorityFilter) -> Void, onSelectSortOrder: @escaping (ClipSortOrder) -> Void
    ) -> [DesktopMenuNode] {
        [
            .group(id: "m5b:priority-filter-group", items: ClipPriorityFilter.allCases.map { f in
                .item(
                    id: "m5b:priority:\(f.rawValue)", title: f.priorityValue?.displayName ?? f.displayName,
                    trailingText: "\(counts.count(for: f))", isSelected: priorityFilter == f
                ) { onSelectPriorityFilter(f) }
            }),
            .group(id: "m5b:sort-order-group", items: ClipSortOrder.allCases.map { o in
                .item(id: "m5b:sort:\(o.rawValue)", title: o.displayName, isSelected: sortOrder == o) { onSelectSortOrder(o) }
            }),
        ]
    }

    static func buildPriorityPickerNodes(
        currentPriority: StudyClipPriority, onSelectPriority: @escaping (StudyClipPriority) -> Void
    ) -> [DesktopMenuNode] {
        func tierNode(_ tier: StudyClipPriority) -> DesktopMenuNode {
            .item(
                id: "priority-pick:\(tier.code)", title: tier.displayName,
                trailingText: tier.shortLabel, isSelected: currentPriority == tier
            ) { onSelectPriority(tier) }
        }
        return [
            .group(id: "priority-pick:rated-group", items: [StudyClipPriority.high, .medium, .low].map(tierNode)),
            .group(id: "priority-pick:unrated-group", items: [tierNode(.unrated)]),
        ]
    }
}

enum ClipActionMenuBuilder {
    static func buildNodes(
        for clip: StudyClip,
        onUpdatePriority: ((StudyClipPriority) -> Void)? = nil,
        onMarkMastered: @escaping () -> Void, onResetProgress: @escaping () -> Void, onRequestDelete: @escaping () -> Void
    ) -> [DesktopMenuNode] {
        let canReset = clip.isMastered || clip.recallStreak > 0 || clip.lastRecalledAt != nil
        return [
            onUpdatePriority.map { cb in
                .group(id: "m6:priority-group", items: [
                    .submenu(
                        id: "m6:priority", title: "权重", trailingText: clip.priority.shortLabel,
                        children: ClipsPriorityMenuBuilder.buildPriorityPickerNodes(currentPriority: clip.priority, onSelectPriority: cb)
                    ),
                ])
            },
            !clip.isMastered ? .group(id: "m6:master-group", items: [.item(id: "m6:master", title: "标记已掌握", action: onMarkMastered)]) : nil,
            canReset ? .group(id: "m6:reset-group", items: [.item(id: "m6:reset", title: "重置巩固进度", action: onResetProgress)]) : nil,
            .group(id: "m6:delete-group", items: [.item(id: "m6:delete", title: "删除", action: onRequestDelete)]),
        ].compactMap { $0 }
    }

    @ViewBuilder
    static func contextMenuContent(
        for nodes: [DesktopMenuNode],
        clipId: Int64? = nil,
        surface: String = "clips.browse"
    ) -> some View {
        ClipContextMenuContent(nodes: nodes, clipId: clipId, surface: surface)
    }
}

private struct ClipContextMenuContent: View {
    let nodes: [DesktopMenuNode]
    let clipId: Int64?
    let surface: String

    @Environment(\.observabilityRecorder) private var envRecorder

    private func recordContextMenuSelection(id: String, title: String, extra: [String: String] = [:]) {
        var meta: [String: String] = [
            "action": "select",
            "item_id": id,
            "item_title": title,
            "trigger": "context_menu",
        ]
        for (k, v) in extra { meta[k] = v }
        (envRecorder ?? ObservabilityLifecycleBridge.shared.recorder)?.recordClick(
            controlId: id,
            surface: surface,
            eventType: .menuAction,
            entityType: clipId != nil ? "study_clip" : "clips_menu",
            entityId: clipId.map { "\($0)" } ?? id,
            meta: meta
        )
    }

    var body: some View {
        ForEach(Array(nodes.enumerated()), id: \.element.id) { index, node in
            if index > 0, case .group = node { Divider() }
            switch node {
            case .group(_, let items):
                ClipContextMenuContent(nodes: items, clipId: clipId, surface: surface)
            case .submenu(_, let title, let trailingText, _, _, let children):
                Menu(trailingText.map { "\(title)（\($0)）" } ?? title) {
                    ClipContextMenuContent(nodes: children, clipId: clipId, surface: surface)
                }
            case .item(let id, let title, _, let isSelected, let isDisabled, let action):
                Button(isSelected ? "✓ \(title)" : title, role: id == "m6:delete" ? .destructive : nil) {
                    recordContextMenuSelection(id: id, title: title)
                    action()
                }
                .disabled(isDisabled)
            case .toggle(let id, let title, let isOn, _, let isDisabled, let action):
                Button(isOn ? "✓ \(title)" : title) {
                    recordContextMenuSelection(
                        id: id, title: title,
                        extra: ["is_on": isOn ? "1" : "0", "next_is_on": isOn ? "0" : "1"]
                    )
                    action()
                }
                .disabled(isDisabled)
            }
        }
    }
}
