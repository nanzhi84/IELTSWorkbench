import Foundation

public enum ReviewRecordMenuNode: Equatable, Hashable, Encodable, Sendable {
    case group(id: String, items: [ReviewRecordMenuNode])
    case submenu(
        id: String, title: String, trailingText: String? = nil,
        isSelected: Bool = false, preservesSingleChild: Bool = false, children: [ReviewRecordMenuNode]
    )
    case item(id: String, title: String, trailingText: String? = nil, isSelected: Bool = false, recordId: Int64)

    public var id: String {
        switch self {
        case .group(let id, _), .submenu(let id, _, _, _, _, _), .item(let id, _, _, _, _): return id
        }
    }

    private enum CodingKeys: String, CodingKey {
        case kind, id, title, items, children
        case trailingText = "trailing_text"
        case isSelected = "is_selected"
        case preservesSingleChild = "preserves_single_child"
        case recordId = "record_id"
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        func encodeCommon(_ kind: String, _ id: String, _ title: String, _ trailing: String?, _ selected: Bool) throws {
            try c.encode(kind, forKey: .kind)
            try c.encode(id, forKey: .id)
            try c.encode(title, forKey: .title)
            try c.encodeIfPresent(trailing, forKey: .trailingText)
            try c.encode(selected, forKey: .isSelected)
        }
        switch self {
        case .group(let id, let items):
            try c.encode("group", forKey: .kind)
            try c.encode(id, forKey: .id)
            try c.encode(items, forKey: .items)
        case .submenu(let id, let title, let trailing, let selected, let preserve, let children):
            try encodeCommon("submenu", id, title, trailing, selected)
            try c.encode(preserve, forKey: .preservesSingleChild)
            try c.encode(children, forKey: .children)
        case .item(let id, let title, let trailing, let selected, let recordId):
            try encodeCommon("item", id, title, trailing, selected)
            try c.encode(recordId, forKey: .recordId)
        }
    }
}

public enum ReviewRecordHierarchy {
    public struct ParsedTestIdentity: Equatable, Hashable, Sendable {
        public internal(set) var bookNumber: Int? = nil
        public internal(set) var bookLabel: String? = nil
        public internal(set) var testNumber: Int? = nil
        public internal(set) var customTestPrefix: String? = nil
        public internal(set) var mockNumber: Int? = nil
        public internal(set) var inlineTaskType: WritingTaskType? = nil
        public internal(set) var canonicalTestKey: String = ""
        public internal(set) var subtitle: String? = nil

        public var hasTestLevel: Bool { testNumber != nil || mockNumber != nil }

        public var canonicalTestTitle: String? {
            if let book = bookNumber {
                if let test = testNumber { return "剑\(book) Test \(test)" }
                if let mock = mockNumber { return "剑\(book) 模考 \(mock)" }
                return nil
            }
            if let test = testNumber {
                if let prefix = customTestPrefix, !prefix.isEmpty { return "\(prefix) Test \(test)" }
                return nil
            }
            if let mock = mockNumber, let prefix = customTestPrefix, !prefix.isEmpty {
                return "\(prefix) \(mock)"
            }
            return nil
        }

        public var canonicalBookOrSeriesTitle: String? {
            if let book = bookNumber { return "剑\(book)" }
            return (bookLabel?.isEmpty == false) ? bookLabel : nil
        }
    }

    private struct GroupKey: Hashable {
        let id: String
        let title: String
        let bookSortOrder: Int
        let testNumber: Int
    }

    private struct HierarchyEntry {
        let recordId: Int64
        let groupKey: GroupKey?
        let unitLabel: String
        let unitSortOrder: Int
        let fallbackTitle: String
        let trailingText: String
        let primaryDate: String
        let monthDay: String
        let canonicalDedupKey: String
        let richnessRank: Int
    }

    private static let genericWritingTitles: Set<String> = [
        "", "ielts writing", "ielts writing practice", "writing", "writing practice",
        "作文练习", "写作练习", "雅思写作", "雅思写作练习", "未命名", "未命名作文",
    ]

    // MARK: - Defensive Canonical Projection + Menu Builder

    private static func deduplicateEntries(_ entries: [HierarchyEntry]) -> [HierarchyEntry] {
        guard entries.count > 1 else { return entries }
        var winnerByKey: [String: HierarchyEntry] = [:]
        var unkeyed: [HierarchyEntry] = []
        var keyOrder: [String] = []
        winnerByKey.reserveCapacity(entries.count)
        keyOrder.reserveCapacity(entries.count)

        @inline(__always)
        func isBetter(_ candidate: HierarchyEntry, than existing: HierarchyEntry) -> Bool {
            if candidate.richnessRank != existing.richnessRank { return candidate.richnessRank > existing.richnessRank }
            if candidate.primaryDate != existing.primaryDate { return candidate.primaryDate > existing.primaryDate }
            return candidate.recordId > existing.recordId
        }

        for entry in entries {
            guard !entry.canonicalDedupKey.isEmpty else {
                unkeyed.append(entry)
                continue
            }
            if let current = winnerByKey[entry.canonicalDedupKey] {
                if isBetter(entry, than: current) { winnerByKey[entry.canonicalDedupKey] = entry }
            } else {
                winnerByKey[entry.canonicalDedupKey] = entry
                keyOrder.append(entry.canonicalDedupKey)
            }
        }
        var out: [HierarchyEntry] = []
        out.reserveCapacity(keyOrder.count + unkeyed.count)
        for k in keyOrder { if let w = winnerByKey[k] { out.append(w) } }
        out.append(contentsOf: unkeyed)
        return out
    }

    private static func buildHierarchyMenu(
        entries: [HierarchyEntry], selectedId: Int64?, submenuIdPrefix: String, leafIdPrefix: String
    ) -> [ReviewRecordMenuNode] {
        let deduped = deduplicateEntries(entries)
        guard !deduped.isEmpty else { return [] }
        var buckets: [GroupKey: [HierarchyEntry]] = [:]
        var fallback: [HierarchyEntry] = []
        for entry in deduped {
            if let key = entry.groupKey { buckets[key, default: []].append(entry) } else { fallback.append(entry) }
        }

        let sortedKeys = buckets.keys.sorted {
            if $0.bookSortOrder != $1.bookSortOrder { return $0.bookSortOrder < $1.bookSortOrder }
            if $0.testNumber != $1.testNumber { return $0.testNumber < $1.testNumber }
            return $0.title.localizedStandardCompare($1.title) == .orderedAscending
        }

        let testSubmenus: [ReviewRecordMenuNode] = sortedKeys.compactMap { key in
            guard let groupEntries = buckets[key], !groupEntries.isEmpty else { return nil }
            let sorted = groupEntries.count <= 1 ? groupEntries : groupEntries.sorted {
                if $0.unitSortOrder != $1.unitSortOrder { return $0.unitSortOrder < $1.unitSortOrder }
                if $0.unitLabel != $1.unitLabel { return $0.unitLabel < $1.unitLabel }
                if $0.primaryDate != $1.primaryDate { return $0.primaryDate > $1.primaryDate }
                return $0.recordId > $1.recordId
            }
            return .submenu(
                id: "\(submenuIdPrefix)\(key.id)", title: key.title, trailingText: nil,
                isSelected: groupEntries.contains { $0.recordId == selectedId },
                preservesSingleChild: true,
                children: buildDisambiguatedLeaves(
                    entries: sorted, baseTitle: \.unitLabel, leafIdPrefix: leafIdPrefix, selectedId: selectedId
                )
            )
        }

        let fallbackItems = buildDisambiguatedLeaves(
            entries: fallback, baseTitle: \.fallbackTitle, leafIdPrefix: leafIdPrefix, selectedId: selectedId
        )
        var groups: [ReviewRecordMenuNode] = []
        if !testSubmenus.isEmpty { groups.append(.group(id: "tests", items: testSubmenus)) }
        if !fallbackItems.isEmpty { groups.append(.group(id: "fallback", items: fallbackItems)) }
        return groups
    }

    private static func buildDisambiguatedLeaves(
        entries: [HierarchyEntry], baseTitle: KeyPath<HierarchyEntry, String>, leafIdPrefix: String, selectedId: Int64?
    ) -> [ReviewRecordMenuNode] {
        guard !entries.isEmpty else { return [] }
        if entries.count == 1, let only = entries.first {
            return [.item(
                id: "\(leafIdPrefix)\(only.recordId)", title: only[keyPath: baseTitle],
                trailingText: only.trailingText, isSelected: only.recordId == selectedId, recordId: only.recordId
            )]
        }
        var counts = [String: Int](minimumCapacity: entries.count)
        for e in entries { counts[e[keyPath: baseTitle], default: 0] += 1 }
        var dayCounts: [String: Int] = [:]
        for e in entries where (counts[e[keyPath: baseTitle]] ?? 0) > 1 {
            dayCounts["\(e[keyPath: baseTitle])|\(e.monthDay)", default: 0] += 1
        }
        var seenDayCounts: [String: Int] = [:]
        return entries.map { e in
            let base = e[keyPath: baseTitle]
            let suffix: String
            if (counts[base] ?? 0) > 1 {
                let dayKey = "\(base)|\(e.monthDay)"
                let totalOnDay = dayCounts[dayKey] ?? 0
                if totalOnDay > 1 {
                    let seen = seenDayCounts[dayKey, default: 0]
                    seenDayCounts[dayKey] = seen + 1
                    let ordinal = totalOnDay - seen
                    suffix = e.monthDay.isEmpty ? "#\(ordinal)" : "\(e.monthDay) #\(ordinal)"
                } else {
                    suffix = e.monthDay
                }
            } else {
                suffix = ""
            }
            return .item(
                id: "\(leafIdPrefix)\(e.recordId)", title: suffix.isEmpty ? base : "\(base) \(suffix)",
                trailingText: e.trailingText, isSelected: e.recordId == selectedId, recordId: e.recordId
            )
        }
    }

    private static func makeGroupKey(from resolved: CanonicalTestIdentityResult) -> GroupKey? {
        guard let testTitle = resolved.canonicalTestTitle, !resolved.canonicalTestKey.isEmpty else { return nil }
        return GroupKey(
            id: resolved.canonicalTestKey,
            title: testTitle,
            bookSortOrder: resolved.bookSortOrder,
            testNumber: resolved.testNumber ?? resolved.mockNumber ?? Int.max
        )
    }

    // MARK: - Objective (Listening / Reading)

    public static func buildObjectiveMenu(logs: [PracticeLog], skill: Skill, selectedId: Int64?) -> [ReviewRecordMenuNode] {
        let activeLogs = logs.filter { $0.attemptStatus == .active }
        let entries: [HierarchyEntry] = activeLogs.map { log in
            let collapsed = DataDomainUtil.collapseWhitespace(log.testName)
            let resolved = CanonicalTestIdentity.resolveObjective(
                testName: collapsed, skill: skill, totalQuestions: log.totalQuestions,
                coveredParts: Set(log.coveredParts), bandScore: log.bandScore,
                sourceEntityId: log.sourceEntityId, sourceUrl: log.sourceUrl,
                captureFingerprint: log.captureFingerprint
            )
            let groupKey = makeGroupKey(from: resolved)
            let canonTestKey = !log.canonicalTestKey.isEmpty ? log.canonicalTestKey : resolved.canonicalTestKey
            let canonUnitKey = !log.canonicalUnitKey.isEmpty ? log.canonicalUnitKey : resolved.canonicalUnitKey
            let dedupKey = (!canonTestKey.isEmpty && !canonUnitKey.isEmpty)
                ? "\(skill.rawValue)|\(canonTestKey)|\(canonUnitKey)" : ""
            let effectiveUnitLabel: String
            if !resolved.unitDisplayLabel.isEmpty {
                effectiveUnitLabel = resolved.unitDisplayLabel
            } else if groupKey != nil && !log.isSingleSectionDrill {
                effectiveUnitLabel = CanonicalTestIdentity.mockDisplayLabel
            } else {
                effectiveUnitLabel = collapsed.isEmpty ? "未命名练习" : collapsed
            }
            let effectiveSortOrder = (effectiveUnitLabel == CanonicalTestIdentity.mockDisplayLabel) ? 0 : resolved.unitSortOrder
            let richnessRank = (log.officialBandScore != nil ? 10_000 : 0) + log.totalQuestions * 10 + (log.rawScore ?? 0)
            return HierarchyEntry(
                recordId: log.id,
                groupKey: (groupKey != nil && !resolved.unitDisplayLabel.isEmpty) ? groupKey : (groupKey != nil && !log.isSingleSectionDrill ? groupKey : nil),
                unitLabel: effectiveUnitLabel,
                unitSortOrder: effectiveSortOrder,
                fallbackTitle: collapsed.isEmpty ? "未命名练习" : collapsed,
                trailingText: objectiveMenuScoreText(for: log),
                primaryDate: log.practicedDate,
                monthDay: shortMonthDay(log.practicedDate),
                canonicalDedupKey: dedupKey,
                richnessRank: richnessRank
            )
        }
        return buildHierarchyMenu(entries: entries, selectedId: selectedId, submenuIdPrefix: "hier-test-", leafIdPrefix: "hier-log-")
    }

    public static func objectiveDisplayTitle(for log: PracticeLog) -> String {
        let collapsed = DataDomainUtil.collapseWhitespace(log.testName)
        let resolved = CanonicalTestIdentity.resolveObjective(
            testName: collapsed, skill: log.skill, totalQuestions: log.totalQuestions,
            coveredParts: Set(log.coveredParts), bandScore: log.bandScore,
            sourceEntityId: log.sourceEntityId, sourceUrl: log.sourceUrl,
            captureFingerprint: log.captureFingerprint
        )
        if let testTitle = resolved.canonicalTestTitle {
            if !resolved.unitDisplayLabel.isEmpty { return "\(testTitle) \(resolved.unitDisplayLabel)" }
            return testTitle
        }
        return collapsed.isEmpty ? "未命名练习" : collapsed
    }

    // MARK: - Writing

    public static func buildWritingMenu(submissions: [WritingSubmission], selectedId: Int64?) -> [ReviewRecordMenuNode] {
        let activeSubs = submissions.filter { $0.attemptStatus == .active }
        let entries: [HierarchyEntry] = activeSubs.map { sub in
            let resolved = CanonicalTestIdentity.resolveWriting(
                testName: sub.testName, taskType: sub.taskType, isMockHint: sub.isMock,
                sourceEntityId: sub.sourceEntityId, sourceUrl: sub.sourceUrl,
                captureFingerprint: sub.captureFingerprint
            )
            let groupKey = makeGroupKey(from: resolved)
            let canonTestKey = !sub.canonicalTestKey.isEmpty ? sub.canonicalTestKey : resolved.canonicalTestKey
            let canonUnitKey = !sub.canonicalUnitKey.isEmpty ? sub.canonicalUnitKey : resolved.canonicalUnitKey
            let dedupKey = (!canonTestKey.isEmpty && !canonUnitKey.isEmpty)
                ? "writing|\(sub.taskType.rawValue)|\(canonTestKey)|\(canonUnitKey)" : ""
            let hasReview = sub.reviewJSON.trimmed != "" && sub.reviewJSON.trimmed != "{}"
            let richnessRank = (sub.status == .graded ? 100_000 : 0) + (hasReview ? 10_000 : 0) + sub.wordCount
            return HierarchyEntry(
                recordId: sub.id,
                groupKey: groupKey,
                unitLabel: resolved.unitDisplayLabel,
                unitSortOrder: resolved.unitSortOrder,
                fallbackTitle: groupKey == nil ? writingDisplayTitle(for: sub) : "",
                trailingText: (sub.status == .graded ? sub.bandOverall.map(formatBand) : nil) ?? "待批改",
                primaryDate: sub.practicedDate,
                monthDay: shortMonthDay(sub.practicedDate),
                canonicalDedupKey: dedupKey,
                richnessRank: richnessRank
            )
        }
        return buildHierarchyMenu(entries: entries, selectedId: selectedId, submenuIdPrefix: "hier-w-test-", leafIdPrefix: "hier-w-")
    }

    public static func buildWritingMenu(summaries: [WritingSubmissionSummary], selectedId: Int64?) -> [ReviewRecordMenuNode] {
        let activeSubs = summaries.filter { $0.attemptStatus == .active }
        let entries: [HierarchyEntry] = activeSubs.map { sub in
            let resolved = CanonicalTestIdentity.resolveWriting(
                testName: sub.testName, taskType: sub.taskType, isMockHint: sub.isMock,
                sourceEntityId: sub.sourceEntityId, sourceUrl: sub.sourceUrl,
                captureFingerprint: sub.captureFingerprint
            )
            let groupKey = makeGroupKey(from: resolved)
            let canonTestKey = !sub.canonicalTestKey.isEmpty ? sub.canonicalTestKey : resolved.canonicalTestKey
            let canonUnitKey = !sub.canonicalUnitKey.isEmpty ? sub.canonicalUnitKey : resolved.canonicalUnitKey
            let dedupKey = (!canonTestKey.isEmpty && !canonUnitKey.isEmpty)
                ? "writing|\(sub.taskType.rawValue)|\(canonTestKey)|\(canonUnitKey)" : ""
            let richnessRank = (sub.status == .graded ? 100_000 : 0) + (sub.hasReview ? 10_000 : 0) + sub.wordCount
            return HierarchyEntry(
                recordId: sub.id,
                groupKey: groupKey,
                unitLabel: resolved.unitDisplayLabel,
                unitSortOrder: resolved.unitSortOrder,
                fallbackTitle: groupKey == nil ? writingDisplayTitle(for: sub) : "",
                trailingText: (sub.status == .graded ? sub.bandOverall.map(formatBand) : nil) ?? "待批改",
                primaryDate: sub.practicedDate,
                monthDay: shortMonthDay(sub.practicedDate),
                canonicalDedupKey: dedupKey,
                richnessRank: richnessRank
            )
        }
        return buildHierarchyMenu(entries: entries, selectedId: selectedId, submenuIdPrefix: "hier-w-test-", leafIdPrefix: "hier-w-")
    }

    public static func writingDisplayTitle(for summary: WritingSubmissionSummary) -> String {
        writingDisplayTitle(
            testName: summary.testName, taskType: summary.taskType,
            promptText: summary.promptSnippet, isMock: summary.isMock
        )
    }

    public static func writingDisplayTitle(for submission: WritingSubmission) -> String {
        writingDisplayTitle(
            testName: submission.testName, taskType: submission.taskType,
            promptText: submission.promptText, isMock: submission.isMock
        )
    }

    public static func writingDisplayTitle(
        testName: String, taskType: WritingTaskType, promptText: String = "", isMock: Bool = false
    ) -> String {
        let resolved = CanonicalTestIdentity.resolveWriting(testName: testName, taskType: taskType, isMockHint: isMock)
        return resolveWritingDisplayTitle(
            rawName: DataDomainUtil.collapseWhitespace(testName),
            resolved: resolved, taskType: taskType, promptText: promptText
        ).title
    }

    private static func resolveWritingDisplayTitle(
        rawName: String, resolved: CanonicalTestIdentityResult, taskType: WritingTaskType, promptText: String
    ) -> (title: String, customBase: String?) {
        let taskLabel = resolved.unitDisplayLabel
        if let testTitle = resolved.canonicalTestTitle { return ("\(testTitle) \(taskLabel)", nil) }
        if let seriesTitle = resolved.canonicalBookOrSeriesTitle { return ("\(seriesTitle) \(taskLabel)", nil) }

        let strippedCustom = CanonicalTestIdentity.stripWritingTaskAndLabels(rawName)
        if !strippedCustom.isEmpty && !genericWritingTitles.contains(strippedCustom.lowercased()) {
            return ("\(strippedCustom) \(taskLabel)", strippedCustom)
        }
        let cleanedPrompt = DataDomainUtil.collapseWhitespace(promptText)
        if !cleanedPrompt.isEmpty {
            let snippet = cleanedPrompt.count <= 20 ? cleanedPrompt : String(cleanedPrompt.prefix(20)) + "…"
            return ("\(snippet) \(taskLabel)", nil)
        }
        return ("未命名 \(taskLabel)", nil)
    }

    public static func writingClipSourceTest(for submission: WritingSubmission) -> String {
        writingDisplayTitle(for: submission)
    }

    public static func reconcileWritingTestName(
        submissionTestName: String, linkedLogTestName: String?, taskType: WritingTaskType
    ) -> String {
        let subTrim = DataDomainUtil.collapseWhitespace(submissionTestName)
        guard let rawLog = linkedLogTestName, rawLog != submissionTestName else { return subTrim }
        let logTrim = DataDomainUtil.collapseWhitespace(rawLog)
        guard !logTrim.isEmpty, logTrim != subTrim else { return subTrim }

        let subId = parseTestIdentity(from: subTrim, allowWritingTaskStrip: true)
        let logId = parseTestIdentity(from: logTrim, allowWritingTaskStrip: true)
        if subId.hasTestLevel { return subTrim }
        if let logTask = logId.inlineTaskType, logTask != taskType { return subTrim }
        if let subBook = subId.bookNumber, let logBook = logId.bookNumber, subBook != logBook { return subTrim }
        if logId.hasTestLevel { return logTrim }

        let isGeneric: (String) -> Bool = { trim in
            trim.isEmpty || genericWritingTitles.contains(trim.lowercased())
                || genericWritingTitles.contains(CanonicalTestIdentity.stripWritingTaskAndLabels(trim).lowercased())
        }
        return (isGeneric(subTrim) && !isGeneric(logTrim)) ? logTrim : subTrim
    }

    public struct WritingSubmissionClipMatcher: Sendable {
        public let taskType: WritingTaskType
        private let subCanonical: String
        private let subTestTrim: String
        private let subResolved: CanonicalTestIdentityResult
        private let subCustomBase: String?

        public init(submission: WritingSubmission) {
            typealias H = ReviewRecordHierarchy
            self.taskType = submission.taskType
            let testTrim = DataDomainUtil.collapseWhitespace(submission.testName)
            let resolved = CanonicalTestIdentity.resolveWriting(
                testName: testTrim, taskType: submission.taskType, isMockHint: submission.isMock,
                sourceEntityId: submission.sourceEntityId, sourceUrl: submission.sourceUrl,
                captureFingerprint: submission.captureFingerprint
            )
            self.subTestTrim = testTrim
            self.subResolved = resolved
            let disp = H.resolveWritingDisplayTitle(
                rawName: testTrim, resolved: resolved, taskType: submission.taskType, promptText: submission.promptText
            )
            self.subCanonical = disp.title
            self.subCustomBase = disp.customBase
        }

        public func matches(clipSourceTest: String) -> Bool {
            typealias H = ReviewRecordHierarchy
            let clipRaw = DataDomainUtil.collapseWhitespace(clipSourceTest)
            guard !clipRaw.isEmpty else { return false }
            if clipRaw == subCanonical || (!subTestTrim.isEmpty && clipRaw == subTestTrim) { return true }
            let clipFormatted = StudyClipSourceOrganizer.formatDisplayName(for: clipRaw)
            if H.fastCaseInsensitiveEquals(clipFormatted, subCanonical)
                || (!subTestTrim.isEmpty && H.fastCaseInsensitiveEquals(clipRaw, subTestTrim))
            { return true }
            let clipResolved = CanonicalTestIdentity.resolveWriting(testName: clipFormatted, taskType: taskType)
            if let clipTask = clipResolved.inlineTaskType, clipTask != taskType { return false }
            if !clipResolved.canonicalTestKey.isEmpty && !subResolved.canonicalTestKey.isEmpty {
                return clipResolved.canonicalTestKey == subResolved.canonicalTestKey
            }
            if !clipResolved.hasTestLevel, !subResolved.hasTestLevel,
               let cs = clipResolved.canonicalBookOrSeriesTitle, let ss = subResolved.canonicalBookOrSeriesTitle,
               H.fastCaseInsensitiveEquals(cs, ss)
            { return true }
            if !clipResolved.hasTestLevel && !subResolved.hasTestLevel
                && clipResolved.canonicalBookOrSeriesTitle == nil && subResolved.canonicalBookOrSeriesTitle == nil,
               let subBase = subCustomBase, !subBase.isEmpty
            {
                let clipBase = CanonicalTestIdentity.stripWritingTaskAndLabels(clipFormatted)
                return !clipBase.isEmpty && !H.genericWritingTitles.contains(clipBase.lowercased())
                    && H.fastCaseInsensitiveEquals(clipBase, subBase)
            }
            return false
        }
    }

    // MARK: - Speaking

    public static func buildSpeakingMenu(sessions: [SpeakingSession], selectedId: Int64?) -> [ReviewRecordMenuNode] {
        let activeSessions = sessions.filter { $0.attemptStatus == .active }
        let entries: [HierarchyEntry] = activeSessions.map { session in
            let resolved = CanonicalTestIdentity.resolveSpeaking(
                topicTitle: session.topicTitle, partScope: session.partScope,
                coveredParts: Set(session.coveredParts),
                sourceEntityId: session.sourceEntityId, sourceUrl: session.sourceUrl,
                captureFingerprint: session.captureFingerprint
            )
            let groupKey = makeGroupKey(from: resolved)
            let canonTestKey = !session.canonicalTestKey.isEmpty ? session.canonicalTestKey : resolved.canonicalTestKey
            let canonUnitKey = !session.canonicalUnitKey.isEmpty ? session.canonicalUnitKey : resolved.canonicalUnitKey
            let dedupKey = (!canonTestKey.isEmpty && !canonUnitKey.isEmpty)
                ? "speaking|\(canonTestKey)|\(canonUnitKey)" : ""
            let unitLabel: String
            let unitSortOrder: Int
            if !resolved.unitDisplayLabel.isEmpty {
                unitLabel = resolved.unitDisplayLabel
                unitSortOrder = resolved.unitSortOrder
            } else if groupKey != nil {
                unitLabel = CanonicalTestIdentity.mockDisplayLabel
                unitSortOrder = 0
            } else {
                unitLabel = ""
                unitSortOrder = Int.max
            }
            let hasReview = session.reviewJSON.trimmed != "" && session.reviewJSON.trimmed != "{}"
            let richnessRank = (session.status == .graded ? 100_000 : 0) + (hasReview ? 10_000 : 0) + session.coveredParts.count * 100
            return HierarchyEntry(
                recordId: session.id,
                groupKey: groupKey,
                unitLabel: unitLabel,
                unitSortOrder: unitSortOrder,
                fallbackTitle: groupKey == nil ? speakingDisplayTitle(for: session) : "",
                trailingText: (session.status == .graded ? session.bandOverall.map(formatBand) : nil) ?? "待批改",
                primaryDate: session.practicedDate,
                monthDay: shortMonthDay(session.practicedDate),
                canonicalDedupKey: dedupKey,
                richnessRank: richnessRank
            )
        }
        return buildHierarchyMenu(entries: entries, selectedId: selectedId, submenuIdPrefix: "hier-s-test-", leafIdPrefix: "hier-s-")
    }

    public static func buildSpeakingMenu(summaries: [SpeakingSessionSummary], selectedId: Int64?) -> [ReviewRecordMenuNode] {
        let activeSessions = summaries.filter { $0.attemptStatus == .active }
        let entries: [HierarchyEntry] = activeSessions.map { session in
            let resolved = CanonicalTestIdentity.resolveSpeaking(
                topicTitle: session.topicTitle, partScope: session.partScope,
                coveredParts: Set(session.coveredParts),
                sourceEntityId: session.sourceEntityId, sourceUrl: session.sourceUrl,
                captureFingerprint: session.captureFingerprint
            )
            let groupKey = makeGroupKey(from: resolved)
            let canonTestKey = !session.canonicalTestKey.isEmpty ? session.canonicalTestKey : resolved.canonicalTestKey
            let canonUnitKey = !session.canonicalUnitKey.isEmpty ? session.canonicalUnitKey : resolved.canonicalUnitKey
            let dedupKey = (!canonTestKey.isEmpty && !canonUnitKey.isEmpty)
                ? "speaking|\(canonTestKey)|\(canonUnitKey)" : ""
            let unitLabel: String
            let unitSortOrder: Int
            if !resolved.unitDisplayLabel.isEmpty {
                unitLabel = resolved.unitDisplayLabel
                unitSortOrder = resolved.unitSortOrder
            } else if groupKey != nil {
                unitLabel = CanonicalTestIdentity.mockDisplayLabel
                unitSortOrder = 0
            } else {
                unitLabel = ""
                unitSortOrder = Int.max
            }
            let richnessRank = (session.status == .graded ? 100_000 : 0) + (session.hasReview ? 10_000 : 0) + session.coveredParts.count * 100
            return HierarchyEntry(
                recordId: session.id,
                groupKey: groupKey,
                unitLabel: unitLabel,
                unitSortOrder: unitSortOrder,
                fallbackTitle: groupKey == nil ? speakingDisplayTitle(for: session) : "",
                trailingText: (session.status == .graded ? session.bandOverall.map(formatBand) : nil) ?? "待批改",
                primaryDate: session.practicedDate,
                monthDay: shortMonthDay(session.practicedDate),
                canonicalDedupKey: dedupKey,
                richnessRank: richnessRank
            )
        }
        return buildHierarchyMenu(entries: entries, selectedId: selectedId, submenuIdPrefix: "hier-s-test-", leafIdPrefix: "hier-s-")
    }

    public static func speakingDisplayTitle(for summary: SpeakingSessionSummary) -> String {
        speakingDisplayTitle(
            topicTitle: summary.topicTitle, partScope: summary.partScope,
            coveredParts: Set(summary.coveredParts)
        )
    }

    public static func speakingDisplayTitle(for session: SpeakingSession) -> String {
        speakingDisplayTitle(
            topicTitle: session.topicTitle, partScope: session.partScope,
            coveredParts: Set(session.coveredParts)
        )
    }

    public static func speakingDisplayTitle(
        topicTitle: String, partScope: String = "", coveredParts: Set<Int> = []
    ) -> String {
        let collapsed = DataDomainUtil.collapseWhitespace(topicTitle)
        let resolved = CanonicalTestIdentity.resolveSpeaking(
            topicTitle: collapsed, partScope: partScope, coveredParts: coveredParts
        )
        if let testTitle = resolved.canonicalTestTitle {
            let unit = !resolved.unitDisplayLabel.isEmpty ? resolved.unitDisplayLabel : CanonicalTestIdentity.mockDisplayLabel
            return "\(testTitle) \(unit)"
        }
        if !collapsed.isEmpty { return collapsed }
        return !resolved.unitDisplayLabel.isEmpty ? "口语\(resolved.unitDisplayLabel)" : "口语模考"
    }

    public static func speakingClipSourceTest(for session: SpeakingSession) -> String {
        speakingDisplayTitle(for: session)
    }

    // MARK: - Group Info & Identity Queries

    public struct ParsedSpeakingIdentity: Equatable, Hashable, Sendable {
        public let canonicalTestTitle: String?
        public let partSlots: Set<Int>
        public let canonicalTestKey: String

        public init(canonicalTestTitle: String?, partSlots: Set<Int>, canonicalTestKey: String = "") {
            self.canonicalTestTitle = canonicalTestTitle
            self.partSlots = partSlots
            self.canonicalTestKey = canonicalTestKey
        }

        public var isPartialTest: Bool { canonicalTestTitle != nil && !partSlots.isEmpty && partSlots.count < 3 }
    }

    public struct TestGroupInfo: Equatable, Hashable, Sendable {
        public let groupId: String?
        public let groupTitle: String?
        public let unitSortOrder: Int
        public let sectionPart: Int?
        public let fallbackTitle: String

        public init(groupId: String?, groupTitle: String?, unitSortOrder: Int, sectionPart: Int?, fallbackTitle: String) {
            self.groupId = groupId
            self.groupTitle = groupTitle
            self.unitSortOrder = unitSortOrder
            self.sectionPart = sectionPart
            self.fallbackTitle = fallbackTitle
        }
    }

    public static func objectiveTestGroupInfo(
        testName: String, skill: Skill, totalQuestions: Int = 0, coveredParts: Set<Int> = [],
        sourceEntityId: String = "", sourceUrl: String = "", captureFingerprint: String = ""
    ) -> TestGroupInfo {
        let collapsed = DataDomainUtil.collapseWhitespace(testName)
        let resolved = CanonicalTestIdentity.resolveObjective(
            testName: collapsed, skill: skill, totalQuestions: totalQuestions, coveredParts: coveredParts,
            sourceEntityId: sourceEntityId, sourceUrl: sourceUrl, captureFingerprint: captureFingerprint
        )
        let groupKey = makeGroupKey(from: resolved)
        return TestGroupInfo(
            groupId: groupKey?.id,
            groupTitle: groupKey?.title,
            unitSortOrder: resolved.isMock ? 0 : resolved.unitSortOrder,
            sectionPart: resolved.sectionPart,
            fallbackTitle: collapsed.isEmpty ? "未命名练习" : collapsed
        )
    }

    public static func writingTestGroupInfo(
        reconciledTestName: String, taskType: WritingTaskType, promptText: String = "",
        isMock: Bool = false, sourceEntityId: String = "", sourceUrl: String = "", captureFingerprint: String = ""
    ) -> TestGroupInfo {
        let raw = DataDomainUtil.collapseWhitespace(reconciledTestName)
        let resolved = CanonicalTestIdentity.resolveWriting(
            testName: raw, taskType: taskType, isMockHint: isMock,
            sourceEntityId: sourceEntityId, sourceUrl: sourceUrl, captureFingerprint: captureFingerprint
        )
        let groupKey = makeGroupKey(from: resolved)
        let fallbackTitle = resolveWritingDisplayTitle(
            rawName: raw, resolved: resolved, taskType: taskType, promptText: promptText
        ).title
        return TestGroupInfo(
            groupId: groupKey?.id,
            groupTitle: groupKey?.title,
            unitSortOrder: resolved.unitSortOrder,
            sectionPart: nil,
            fallbackTitle: fallbackTitle
        )
    }

    public static func speakingTestGroupInfo(
        topicTitle: String, partScope: String = "", coveredParts: Set<Int> = [],
        sourceEntityId: String = "", sourceUrl: String = "", captureFingerprint: String = ""
    ) -> (group: TestGroupInfo, partSlots: Set<Int>) {
        let collapsed = DataDomainUtil.collapseWhitespace(topicTitle)
        let resolved = CanonicalTestIdentity.resolveSpeaking(
            topicTitle: collapsed, partScope: partScope, coveredParts: coveredParts,
            sourceEntityId: sourceEntityId, sourceUrl: sourceUrl, captureFingerprint: captureFingerprint
        )
        let groupKey = makeGroupKey(from: resolved)
        let fallback = speakingDisplayTitle(topicTitle: collapsed, partScope: partScope, coveredParts: coveredParts)
        return (
            TestGroupInfo(
                groupId: groupKey?.id,
                groupTitle: groupKey?.title,
                unitSortOrder: resolved.unitSortOrder == Int.max ? 0 : resolved.unitSortOrder,
                sectionPart: resolved.sectionPart,
                fallbackTitle: fallback
            ),
            resolved.coveredParts
        )
    }

    public static func parseSpeakingIdentity(
        topicTitle: String, partScope: String = "", coveredParts: Set<Int> = []
    ) -> ParsedSpeakingIdentity {
        let resolved = CanonicalTestIdentity.resolveSpeaking(
            topicTitle: topicTitle, partScope: partScope, coveredParts: coveredParts
        )
        return ParsedSpeakingIdentity(
            canonicalTestTitle: resolved.canonicalTestTitle,
            partSlots: resolved.coveredParts,
            canonicalTestKey: resolved.canonicalTestKey
        )
    }

    public static func parseTestIdentity(from raw: String, allowWritingTaskStrip: Bool) -> ParsedTestIdentity {
        let resolved = CanonicalTestIdentity.parseTestHeader(
            from: raw, skill: allowWritingTaskStrip ? .writing : nil, allowWritingTaskStrip: allowWritingTaskStrip
        )
        return ParsedTestIdentity(
            bookNumber: resolved.bookNumber,
            bookLabel: resolved.bookLabel,
            testNumber: resolved.testNumber,
            customTestPrefix: resolved.customTestPrefix,
            mockNumber: resolved.mockNumber,
            inlineTaskType: resolved.inlineTaskType,
            canonicalTestKey: resolved.canonicalTestKey,
            subtitle: resolved.subtitle
        )
    }

    // MARK: - Formatting Helpers

    private static func objectiveMenuScoreText(for log: PracticeLog) -> String {
        let ratio = log.rawScore.flatMap { log.totalQuestions > 0 ? "\($0)/\(max(log.totalQuestions, $0))" : nil }
        if log.isSingleSectionDrill { return ratio ?? log.rawScoreSummary ?? log.rawScore.map { "\($0) 题" } ?? "—" }
        return log.officialBandScore.map(formatBand) ?? ratio ?? "—"
    }

    public static func formatBand(_ value: Double?) -> String {
        guard let value, value.isFinite else { return "—" }
        guard abs(value) < 1e14 else { return String(format: "%.1f", value) }
        let scaled = value * 10.0
        var rounded = scaled.rounded(.toNearestOrEven)
        let residual = (-scaled).addingProduct(value, 10.0)
        if residual != 0.0, abs(abs(scaled - scaled.rounded(.towardZero)) - 0.5) < 1e-12 {
            rounded = (scaled + (residual > 0 ? 1e-12 : -1e-12)).rounded(.toNearestOrEven)
        }
        let tenths = Int64(rounded)
        if tenths == 0 { return value.sign == .minus ? "-0.0" : "0.0" }
        let absTenths = tenths < 0 ? -tenths : tenths
        return "\(tenths < 0 ? "-" : "")\(absTenths / 10).\(absTenths % 10)"
    }

    @inline(__always)
    private static func isDatePrefix(_ buf: UnsafeBufferPointer<UInt8>, _ s: Int) -> Bool {
        buf[s + 4] == 0x2D && buf[s + 7] == 0x2D
            && DataDomainUtil.isASCIIDigit(buf[s + 5]) && DataDomainUtil.isASCIIDigit(buf[s + 6])
            && DataDomainUtil.isASCIIDigit(buf[s + 8]) && DataDomainUtil.isASCIIDigit(buf[s + 9])
    }

    private static func shortMonthDay(_ raw: String) -> String {
        var copy = raw
        if let fast: String = copy.withUTF8({ buf in
            let (s, e) = DataDomainUtil.trimASCIIBounds(buf)
            let len = e - s
            guard len >= 10, len == 10 || buf[s + 10] == 0x20 || buf[s + 10] == 0x54, isDatePrefix(buf, s) else { return nil }
            return String(decoding: UnsafeBufferPointer(rebasing: buf[(s + 5)..<(s + 10)]), as: UTF8.self)
        }) { return fast }
        let trimmed = raw.trimmed
        let dateToken = trimmed.replacingOccurrences(of: "T", with: " ").split(separator: " ").first.map(String.init) ?? trimmed
        let parts = dateToken.split(separator: "-")
        return parts.count >= 3 ? "\(parts[1])-\(parts[2].prefix(2))" : dateToken
    }

    @inline(__always)
    private static func fastCaseInsensitiveEquals(_ lhs: String, _ rhs: String) -> Bool {
        if lhs == rhs { return true }
        let (lUTF8, rUTF8) = (lhs.utf8, rhs.utf8)
        guard lUTF8.count == rUTF8.count else {
            return (!DataDomainUtil.isPureASCII(lhs) || !DataDomainUtil.isPureASCII(rhs))
                && lhs.caseInsensitiveCompare(rhs) == .orderedSame
        }
        var (lIdx, rIdx) = (lUTF8.startIndex, rUTF8.startIndex)
        while lIdx < lUTF8.endIndex {
            let (lb, rb) = (lUTF8[lIdx], rUTF8[rIdx])
            if lb != rb {
                if lb >= 0x80 || rb >= 0x80 { return lhs.caseInsensitiveCompare(rhs) == .orderedSame }
                if DataDomainUtil.lowerASCII(lb) != DataDomainUtil.lowerASCII(rb) { return false }
            }
            lUTF8.formIndex(after: &lIdx)
            rUTF8.formIndex(after: &rIdx)
        }
        return true
    }
}
