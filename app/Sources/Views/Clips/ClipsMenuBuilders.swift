import Foundation
import IELTSData
import SwiftUI

// MARK: - M5 Scope Menu Builder

struct ClipsScopeMenuPlan: Equatable, Sendable {
    struct LeafEntry: Equatable, Sendable {
        let id: String
        let title: String
        let countText: String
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
    private static let cambridgeBookRegex = try? NSRegularExpression(
        pattern: #"^(?:剑(?:桥)?(?:雅(?:思)?)?\s*(\d+)|[Cc](\d+))(?:\s+(.*))?$"#
    )
    private static let namedSeriesRegex = try? NSRegularExpression(pattern: #"^(雅思真经|真经|雅思模考|模考)(?:\s+(.*))?$"#)

    private struct PlanCacheKey: Hashable {
        let totalCount: Int
        let skillGroups: [ClipSkillSourceGroup]
        let forceBookHierarchy: Bool
    }

    private static let planCache = BoundedClipCache<PlanCacheKey, ClipsScopeMenuPlan>(maxEntries: 16)

    static func preparePlan(
        totalCount: Int, skillGroups: [ClipSkillSourceGroup], forceBookHierarchy: Bool = false
    ) -> ClipsScopeMenuPlan {
        let key = PlanCacheKey(totalCount: totalCount, skillGroups: skillGroups, forceBookHierarchy: forceBookHierarchy)
        if let cached = planCache.get(key) { return cached }
        let plan = ClipsScopeMenuPlan(
            totalCountText: "\(totalCount)",
            skillSections: skillGroups.map {
                .init(
                    skill: $0.skill, countText: "\($0.totalCount)",
                    sources: buildSourceItems(for: $0.skill, buckets: $0.sources, forceBookHierarchy: forceBookHierarchy)
                )
            }
        )
        planCache.set(plan, for: key)
        return plan
    }

    static func accentMenuGroup(
        prefix: String, currentAccent: ClipSpeechAccent, onSelectAccent: @escaping (ClipSpeechAccent) -> Void
    ) -> DesktopMenuNode {
        .group(id: "\(prefix):accent-group", items: [
            .submenu(
                id: "\(prefix):accent", title: "口音", trailingText: currentAccent.displayName,
                children: ClipSpeechAccent.allCases.map { accent in
                    .item(id: "\(prefix):accent:\(accent.rawValue)", title: accent.displayName, isSelected: currentAccent == accent) {
                        onSelectAccent(accent)
                    }
                }
            ),
        ])
    }

    static func buildNodes(
        from plan: ClipsScopeMenuPlan, selectedFilter: ClipNavigationFilter, currentAccent: ClipSpeechAccent,
        onSelectFilter: @escaping (ClipNavigationFilter) -> Void, onSelectAccent: @escaping (ClipSpeechAccent) -> Void
    ) -> [DesktopMenuNode] {
        func leafNode(_ entry: ClipsScopeMenuPlan.LeafEntry) -> DesktopMenuNode {
            .item(id: entry.id, title: entry.title, trailingText: entry.countText, isSelected: selectedFilter == entry.filter) {
                onSelectFilter(entry.filter)
            }
        }
        var groups: [DesktopMenuNode] = [
            .group(id: "m5:all-group", items: [
                .item(id: "m5:all", title: "全部词句", trailingText: plan.totalCountText, isSelected: selectedFilter == .all) {
                    onSelectFilter(.all)
                },
            ]),
        ]
        if !plan.skillSections.isEmpty {
            groups.append(.group(id: "m5:skills-group", items: plan.skillSections.map { section in
                let skill = section.skill
                guard !section.sources.isEmpty else {
                    return .item(
                        id: "m5:skill:\(skill.rawValue)", title: skill.displayName,
                        trailingText: section.countText, isSelected: selectedFilter == .skill(skill)
                    ) { onSelectFilter(.skill(skill)) }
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
                            .item(
                                id: "m5:skill:all:\(skill.rawValue)", title: "全部\(skill.displayName)",
                                trailingText: section.countText, isSelected: selectedFilter == .skill(skill)
                            ) { onSelectFilter(.skill(skill)) },
                        ]),
                        .group(id: "m5:skill:sources-group:\(skill.rawValue)", items: sourceNodes),
                    ]
                )
            }))
        }
        groups.append(accentMenuGroup(prefix: "m5", currentAccent: currentAccent, onSelectAccent: onSelectAccent))
        return groups
    }

    private static func buildSourceItems(
        for skill: Skill, buckets: [ClipSourceBucket], forceBookHierarchy: Bool
    ) -> [ClipsScopeMenuPlan.SourceItem] {
        func leaf(_ bucket: ClipSourceBucket, _ title: String) -> ClipsScopeMenuPlan.LeafEntry {
            .init(id: "m5:source:\(bucket.id)", title: title, countText: "\(bucket.count)", filter: bucket.navigationFilter)
        }
        guard forceBookHierarchy || buckets.count >= bookHierarchyThreshold else {
            return buckets.map { .leaf(leaf($0, $0.displayName)) }
        }
        var orderedKeys: [String] = []
        var entriesByKey: [String: [(bucket: ClipSourceBucket, leafTitle: String)]] = [:]
        for bucket in buckets {
            let (key, title): (String, String) = bucket.isUnclassified
                ? (StudyClipSourceOrganizer.unclassifiedDisplayName, bucket.displayName)
                : (extractBookTitle(from: bucket.displayName) ?? ("其他来源", bucket.displayName))
            if entriesByKey[key] == nil { orderedKeys.append(key) }
            entriesByKey[key, default: []].append((bucket, title))
        }
        let bookGroups = orderedKeys.compactMap { key in entriesByKey[key].map { (title: key, entries: $0) } }
        let hasMulti = bookGroups.contains { $0.entries.count >= 2 }
        guard forceBookHierarchy ? hasMulti : (bookGroups.count >= 2 && hasMulti) else {
            return buckets.map { .leaf(leaf($0, $0.displayName)) }
        }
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

    private static func extractBookTitle(from displayName: String) -> (String, String)? {
        let trimmed = ClipsHelpers.trimmed(displayName)
        guard !trimmed.isEmpty else { return nil }
        let fullRange = NSRange(trimmed.startIndex..., in: trimmed)
        func leafTitle(_ match: NSTextCheckingResult, group: Int) -> String {
            let r = match.range(at: group)
            guard r.location != NSNotFound, let sr = Range(r, in: trimmed) else { return trimmed }
            let leaf = ClipsHelpers.trimmed(String(trimmed[sr]))
            return leaf.isEmpty ? trimmed : leaf
        }
        if let m = cambridgeBookRegex?.firstMatch(in: trimmed, range: fullRange) {
            let nr = m.range(at: 1).location != NSNotFound ? m.range(at: 1) : m.range(at: 2)
            if let sr = Range(nr, in: trimmed) { return ("剑\(trimmed[sr])", leafTitle(m, group: 3)) }
        }
        if let m = namedSeriesRegex?.firstMatch(in: trimmed, range: fullRange), let sr = Range(m.range(at: 1), in: trimmed) {
            return (trimmed[sr].contains("真经") ? "雅思真经" : "雅思模考", leafTitle(m, group: 2))
        }
        return nil
    }
}

// MARK: - Priority Filter, Sort & Picker DesktopMenu Builders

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

// MARK: - M6 Clip Action Menu Builder

enum ClipActionMenuBuilder {
    static func buildNodes(
        for clip: StudyClip, isFullSentence: Bool, hasContextSentence: Bool,
        onPlayTerm: @escaping () -> Void, onPlaySentence: @escaping () -> Void,
        onUpdatePriority: ((StudyClipPriority) -> Void)? = nil,
        onMarkMastered: @escaping () -> Void, onResetProgress: @escaping () -> Void, onRequestDelete: @escaping () -> Void
    ) -> [DesktopMenuNode] {
        let speakItem: DesktopMenuNode = (!isFullSentence && hasContextSentence)
            ? .submenu(id: "m6:speak", title: "朗读", children: [
                .item(id: "m6:speak:term", title: "词句", action: onPlayTerm),
                .item(id: "m6:speak:sentence", title: "原句", action: onPlaySentence),
            ])
            : .item(id: "m6:speak:single", title: "朗读", action: onPlayTerm)
        let canReset = clip.isMastered || clip.recallStreak > 0 || clip.lastRecalledAt != nil
        return [
            .group(id: "m6:speak-group", items: [speakItem]),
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
    static func contextMenuContent(for nodes: [DesktopMenuNode]) -> some View { ClipContextMenuContent(nodes: nodes) }
}

private struct ClipContextMenuContent: View {
    let nodes: [DesktopMenuNode]

    var body: some View {
        ForEach(Array(nodes.enumerated()), id: \.element.id) { index, node in
            if index > 0, case .group = node { Divider() }
            switch node {
            case .group(_, let items):
                ClipContextMenuContent(nodes: items)
            case .submenu(_, let title, let trailingText, _, _, let children):
                Menu(trailingText.map { "\(title)（\($0)）" } ?? title) { ClipContextMenuContent(nodes: children) }
            case .item(let id, let title, _, let isSelected, let isDisabled, let action):
                Button(isSelected ? "✓ \(title)" : title, role: id == "m6:delete" ? .destructive : nil, action: action)
                    .disabled(isDisabled)
            case .toggle(_, let title, let isOn, _, let isDisabled, let action):
                Button(isOn ? "✓ \(title)" : title, action: action).disabled(isDisabled)
            }
        }
    }
}
