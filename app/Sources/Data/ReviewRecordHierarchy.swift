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

        public var hasTestLevel: Bool { testNumber != nil || mockNumber != nil }

        public var canonicalTestTitle: String? {
            if let book = bookNumber, let test = testNumber { return "剑\(book) Test \(test)" }
            if let test = testNumber {
                if let prefix = customTestPrefix, !prefix.isEmpty { return "\(prefix) Test \(test)" }
                if let bookLabel, !bookLabel.isEmpty { return "\(bookLabel) Test \(test)" }
                return "Test \(test)"
            }
            return mockNumber.map { "模考 \($0)" }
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
        let secondaryDate: String
        let monthDay: String
        let timestamp: String
    }

    private static let compactCambridgeCodeRegex = DataDomainUtil.rx(
        #"(?:剑(?:桥)?(?:雅(?:思)?)?\s*\d+\s+)?\bC0*(\d{1,2})[-_\s]*T0*(\d{1,2})"#
            + #"(?:[-_\s]*(?:(?:Task\s*|T)([12])|(?:Part\s*|P)([1-4])))?(?![A-Za-z0-9])"#,
        [.caseInsensitive]
    )
    private static let cambridgeBookRegex = DataDomainUtil.rx(
        #"(?:(?:剑桥(?:雅思)?|剑雅|剑|Cambridge(?:\s+IELTS)?)\s*0*(\d{1,2})(?!\d)|(?<![A-Za-z])C0*(\d{1,2})(?=\b|[-_\s]))"#,
        [.caseInsensitive]
    )
    private static let testNumberRegex = DataDomainUtil.rx(#"(?i)\bTest\s*0*(\d{1,2})\b"#)
    private static let mockNumberRegex = DataDomainUtil.rx(#"模考\s*0*(\d{1,2})(?!\d)"#)
    private static let listeningPartRegex = DataDomainUtil.rx(#"(?i)\b(?:Part|Section)\s*0*([1-4])\b|\b[PS]([1-4])\b"#)
    private static let readingPassageRegex = DataDomainUtil.rx(#"(?i)\bPassage\s*0*([1-3])\b|\bP([1-3])\b"#)
    private static let speakingMultiPartRules: [(NSRegularExpression?, String, Int)] = {
        let (p, e, o) = (#"(?<![A-Za-z0-9])(?:Part|P)"#, #"(?![A-Za-z0-9])"#, #"(?:(?:Part|P)\s*)?"#)
        func pair(_ a: Int, _ b: Int, _ sep: String, _ lbl: String, _ ord: Int) -> (NSRegularExpression?, String, Int) {
            (DataDomainUtil.rx("(?i)(?:\(p)\\s*\(a)\\s*(?:\(sep))\\s*\(o)\(b)\(e)|\(p)\(a)\(b)\(e))"), lbl, ord)
        }
        let fullPat = "(?i)(?:\(p)\\s*1\\s*(?:[-–—~至]\\s*\(o)3|[,\\s&/]+\(o)2[,\\s&/]+\(o)3)\(e)|\(p)1(?:_2_3|23)\(e)|全套)"
        return [
            (DataDomainUtil.rx(fullPat), "全套", 0),
            pair(2, 3, "&|and|\\/|_|[-–—]", "Part 2 & 3", 23),
            pair(1, 2, "&|and|\\/|_|[-–—]", "Part 1 & 2", 12),
            pair(1, 3, "&|and|\\/|_", "Part 1 & 3", 13),
        ]
    }()
    private static let speakingSinglePartRegex = DataDomainUtil.rx(#"(?i)(?<![A-Za-z0-9])(?:Part\s*0*([1-3])|P0*([1-3]))(?![A-Za-z0-9])"#)
    private static let writingTaskTokenRegex = DataDomainUtil.rx(#"(?i)(?:\bTask\s*([12])\b|\bT([12])\b|(小作文)|(大作文))"#)
    private static let leadingOrTrailingTaskStripRegex = DataDomainUtil.rx(
        #"(?i)(?:^(?:Writing\s+)?(?:Task\s*[12]|小作文|大作文)[\s\-_/·|:—–]*|[\s\-_/·|:—–]*(?:Writing\s+)?(?:Task\s*[12]|小作文|大作文)$)"#
    )
    private static let leadingOrTrailingWritingWordRegex = DataDomainUtil.rx(
        #"(?i)(?:^(?:IELTS\s+)?(?:Writing|写作)[\s\-_/·|:—–]*|[\s\-_/·|:—–]*(?:IELTS\s+)?(?:Writing|写作)$)"#
    )
    private static let separatorTrimSet = CharacterSet(charactersIn: "-_/·|:—– ")
    private static let genericWritingTitles: Set<String> = [
        "", "ielts writing", "ielts writing practice", "writing", "writing practice",
        "作文练习", "写作练习", "雅思写作", "雅思写作练习", "未命名", "未命名作文",
    ]
    private static let speakingScopeMap: [String: (String, Int)] = {
        let groups: [(String, Int, String)] = [
            ("全套", 0,
                "full all 全套 part1_2_3 part1-3 part1–3 part1—3 part1~3 part1-part3 part1–part3 part123"
                + " p1_2_3 p1-3 p1–3 p1—3 p1~3 p123"),
            ("Part 1", 10, "part1 p1"),
            ("Part 1 & 2", 12, "part1_2 part1-2 part1–2 part1&2 part1/2 part1&part2 part12 p1_2 p1-2 p1–2 p1&2 p1/2 p1&p2 p12"),
            ("Part 1 & 3", 13, "part1_3 part1&3 part1/3 part1&part3 part13 p1_3 p1&3 p1/3 p1&p3 p13"),
            ("Part 2", 20, "part2 p2"),
            ("Part 2 & 3", 23, "part2_3 part2-3 part2–3 part2&3 part2/3 part2&part3 part23 p2_3 p2-3 p2–3 p2&3 p2/3 p2&p3 p23"),
            ("Part 3", 30, "part3 p3"),
        ]
        var map: [String: (String, Int)] = [:]
        for (label, order, keys) in groups {
            for k in keys.split(separator: " ") { map[String(k)] = (label, order) }
        }
        return map
    }()

    private static func buildHierarchyMenu(
        entries: [HierarchyEntry], selectedId: Int64?, submenuIdPrefix: String, leafIdPrefix: String
    ) -> [ReviewRecordMenuNode] {
        guard !entries.isEmpty else { return [] }
        var buckets: [GroupKey: [HierarchyEntry]] = [:]
        var fallback: [HierarchyEntry] = []
        for entry in entries {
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
                if $0.secondaryDate != $1.secondaryDate { return $0.secondaryDate > $1.secondaryDate }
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
        return entries.map { e in
            let base = e[keyPath: baseTitle]
            let suffix = (counts[base] ?? 0) > 1
                ? ((dayCounts["\(base)|\(e.monthDay)"] ?? 0) > 1 ? e.timestamp : e.monthDay) : ""
            return .item(
                id: "\(leafIdPrefix)\(e.recordId)", title: suffix.isEmpty ? base : "\(base) \(suffix)",
                trailingText: e.trailingText, isSelected: e.recordId == selectedId, recordId: e.recordId
            )
        }
    }

    private static func makeGroupKey(identity: ParsedTestIdentity, allowBookSeries: Bool) -> GroupKey? {
        if let testTitle = identity.canonicalTestTitle {
            let id = identity.bookNumber.flatMap { b in identity.testNumber.map { "cambridge:\(b):test:\($0)" } }
                ?? identity.mockNumber.map { "mock:\($0)" } ?? "custom:\(testTitle.lowercased())"
            return GroupKey(
                id: id, title: testTitle, bookSortOrder: sortOrder(for: identity),
                testNumber: identity.testNumber ?? identity.mockNumber ?? Int.max
            )
        }
        if allowBookSeries, let seriesTitle = identity.canonicalBookOrSeriesTitle {
            return GroupKey(
                id: "series:\(seriesTitle.lowercased())", title: seriesTitle,
                bookSortOrder: sortOrder(for: identity), testNumber: Int.max
            )
        }
        return nil
    }

    public static func buildObjectiveMenu(logs: [PracticeLog], skill: Skill, selectedId: Int64?) -> [ReviewRecordMenuNode] {
        let compactLabel = (skill == .reading) ? "Passage" : "Part"
        let unitRegex = (skill == .reading) ? readingPassageRegex : listeningPartRegex
        let entries: [HierarchyEntry] = logs.map { log in
            let collapsed = DataDomainUtil.collapseWhitespace(log.testName)
            let normalized = normalizeCompactCambridgeCode(collapsed, compactPartLabel: compactLabel)
            let identity = parseTestIdentity(from: normalized, allowWritingTaskStrip: false)
            let unit = fastExtractObjectiveUnit(from: normalized, skill: skill)
                ?? DataDomainUtil.firstIntCapture(unitRegex, in: normalized).map { ("\(compactLabel) \($0)", $0) }
            let unitLabel = unit?.label ?? ""
            let hasTest = identity.canonicalTestTitle != nil
            return HierarchyEntry(
                recordId: log.id, groupKey: makeGroupKey(identity: identity, allowBookSeries: !unitLabel.isEmpty),
                unitLabel: hasTest && unitLabel.isEmpty ? "全套" : unitLabel,
                unitSortOrder: hasTest && unitLabel.isEmpty ? 0 : (unit?.number ?? Int.max),
                fallbackTitle: collapsed.isEmpty ? "未命名练习" : collapsed,
                trailingText: objectiveMenuScoreText(for: log),
                primaryDate: log.practicedDate, secondaryDate: log.createdAt,
                monthDay: shortMonthDay(log.practicedDate),
                timestamp: shortTimestamp(log.createdAt, fallbackDate: log.practicedDate)
            )
        }
        return buildHierarchyMenu(entries: entries, selectedId: selectedId, submenuIdPrefix: "hier-test-", leafIdPrefix: "hier-log-")
    }

    public static func buildWritingMenu(submissions: [WritingSubmission], selectedId: Int64?) -> [ReviewRecordMenuNode] {
        let entries: [HierarchyEntry] = submissions.map { sub in
            let normalized = normalizeCompactCambridgeCode(DataDomainUtil.collapseWhitespace(sub.testName))
            let groupKey = makeGroupKey(identity: parseTestIdentity(from: normalized, allowWritingTaskStrip: true), allowBookSeries: true)
            return HierarchyEntry(
                recordId: sub.id, groupKey: groupKey,
                unitLabel: sub.taskType.displayName, unitSortOrder: sub.taskType == .task1 ? 1 : 2,
                fallbackTitle: groupKey == nil ? writingDisplayTitle(for: sub) : "",
                trailingText: (sub.status == .graded ? sub.bandOverall.map(formatBand) : nil) ?? "待批改",
                primaryDate: sub.createdAt, secondaryDate: sub.createdAt,
                monthDay: shortMonthDay(sub.createdAt), timestamp: shortTimestamp(sub.createdAt)
            )
        }
        return buildHierarchyMenu(entries: entries, selectedId: selectedId, submenuIdPrefix: "hier-w-test-", leafIdPrefix: "hier-w-")
    }

    public static func writingDisplayTitle(for submission: WritingSubmission) -> String {
        writingDisplayTitle(testName: submission.testName, taskType: submission.taskType, promptText: submission.promptText)
    }

    public static func writingDisplayTitle(testName: String, taskType: WritingTaskType, promptText: String = "") -> String {
        let normalized = normalizeCompactCambridgeCode(DataDomainUtil.collapseWhitespace(testName))
        let identity = parseTestIdentity(from: normalized, allowWritingTaskStrip: true)
        return resolveWritingDisplayTitle(normalized: normalized, identity: identity, taskType: taskType, promptText: promptText).title
    }

    private static func resolveWritingDisplayTitle(
        normalized: String, identity: ParsedTestIdentity, taskType: WritingTaskType, promptText: String
    ) -> (title: String, customBase: String?) {
        let taskLabel = taskType.displayName
        if let testTitle = identity.canonicalTestTitle { return ("\(testTitle) \(taskLabel)", nil) }
        if let seriesTitle = identity.canonicalBookOrSeriesTitle { return ("\(seriesTitle) \(taskLabel)", nil) }

        let strippedCustom = stripTaskAndWritingLabels(from: normalized)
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

        let (subNorm, logNorm) = (normalizeCompactCambridgeCode(subTrim), normalizeCompactCambridgeCode(logTrim))
        let subId = parseTestIdentity(from: subNorm, allowWritingTaskStrip: true)
        let logId = parseTestIdentity(from: logNorm, allowWritingTaskStrip: true)
        if subId.hasTestLevel { return subTrim }
        if let logTask = logId.inlineTaskType, logTask != taskType { return subTrim }
        if let subBook = subId.bookNumber, let logBook = logId.bookNumber, subBook != logBook { return subTrim }
        if logId.hasTestLevel { return logTrim }

        let isGeneric: (String, String) -> Bool = { trim, norm in
            trim.isEmpty || genericWritingTitles.contains(trim.lowercased())
                || genericWritingTitles.contains(stripTaskAndWritingLabels(from: norm).lowercased())
        }
        return (isGeneric(subTrim, subNorm) && !isGeneric(logTrim, logNorm)) ? logTrim : subTrim
    }

    public struct WritingSubmissionClipMatcher: Sendable {
        public let taskType: WritingTaskType
        private let subCanonical: String
        private let subTestTrim: String
        private let subRawTrim: String
        private let subId: ParsedTestIdentity
        private let rawId: ParsedTestIdentity
        private let subSeriesTitle: String?
        private let subCustomBase: String?

        public init(submission: WritingSubmission) {
            typealias H = ReviewRecordHierarchy
            self.taskType = submission.taskType
            let testTrim = DataDomainUtil.collapseWhitespace(submission.testName)
            let rawTrim = DataDomainUtil.collapseWhitespace(submission.rawStoredTestName)
            let testNorm = H.normalizeCompactCambridgeCode(testTrim)
            let parsedSubId = H.parseTestIdentity(from: testNorm, allowWritingTaskStrip: true)
            let parsedRawId = (rawTrim == testTrim) ? parsedSubId
                : H.parseTestIdentity(from: H.normalizeCompactCambridgeCode(rawTrim), allowWritingTaskStrip: true)
            self.subTestTrim = testTrim
            self.subRawTrim = rawTrim
            self.subId = parsedSubId
            self.rawId = parsedRawId
            self.subSeriesTitle = parsedRawId.canonicalBookOrSeriesTitle ?? parsedSubId.canonicalBookOrSeriesTitle
            let resolved = H.resolveWritingDisplayTitle(
                normalized: testNorm, identity: parsedSubId, taskType: submission.taskType, promptText: submission.promptText
            )
            self.subCanonical = resolved.title
            self.subCustomBase = resolved.customBase
        }

        public func matches(clipSourceTest: String) -> Bool {
            typealias H = ReviewRecordHierarchy
            let clipRaw = DataDomainUtil.collapseWhitespace(clipSourceTest)
            guard !clipRaw.isEmpty else { return false }
            if clipRaw == subCanonical || (!subTestTrim.isEmpty && clipRaw == subTestTrim)
                || (!subRawTrim.isEmpty && clipRaw == subRawTrim)
            { return true }
            let clipFormatted = H.normalizeCompactCambridgeCode(StudyClipSourceOrganizer.formatDisplayName(for: clipRaw))
            if H.fastCaseInsensitiveEquals(clipFormatted, subCanonical)
                || (!subTestTrim.isEmpty && H.fastCaseInsensitiveEquals(clipRaw, subTestTrim))
                || (!subRawTrim.isEmpty && H.fastCaseInsensitiveEquals(clipRaw, subRawTrim))
            { return true }
            let clipId = H.parseTestIdentity(from: clipFormatted, allowWritingTaskStrip: true)
            if let clipTask = clipId.inlineTaskType, clipTask != taskType { return false }
            if let clipTest = clipId.canonicalTestTitle, let subTest = subId.canonicalTestTitle {
                return H.fastCaseInsensitiveEquals(clipTest, subTest)
            }
            if !clipId.hasTestLevel, !rawId.hasTestLevel,
               let cs = clipId.canonicalBookOrSeriesTitle, let ss = subSeriesTitle, H.fastCaseInsensitiveEquals(cs, ss)
            { return true }
            if !clipId.hasTestLevel && !subId.hasTestLevel
                && clipId.canonicalBookOrSeriesTitle == nil && subId.canonicalBookOrSeriesTitle == nil,
               let subBase = subCustomBase, !subBase.isEmpty
            {
                let clipBase = H.stripTaskAndWritingLabels(from: clipFormatted)
                return !clipBase.isEmpty && !H.genericWritingTitles.contains(clipBase.lowercased())
                    && H.fastCaseInsensitiveEquals(clipBase, subBase)
            }
            return false
        }
    }

    public static func buildSpeakingMenu(sessions: [SpeakingSession], selectedId: Int64?) -> [ReviewRecordMenuNode] {
        let entries: [HierarchyEntry] = sessions.map { session in
            let normalized = normalizeCompactCambridgeCode(DataDomainUtil.collapseWhitespace(session.topicTitle))
            let identity = parseTestIdentity(from: normalized, allowWritingTaskStrip: false)
            let partUnit = parseSpeakingPartUnit(partScope: session.partScope, normalizedTitle: normalized)
            let groupKey = makeGroupKey(identity: identity, allowBookSeries: partUnit != nil)
            let practicedDay = shortMonthDay(session.practicedDate)
            return HierarchyEntry(
                recordId: session.id, groupKey: groupKey,
                unitLabel: partUnit?.label ?? "全套", unitSortOrder: partUnit?.sortOrder ?? 0,
                fallbackTitle: groupKey == nil ? speakingDisplayTitle(for: session) : "",
                trailingText: (session.status == .graded ? session.bandOverall.map(formatBand) : nil) ?? "待批改",
                primaryDate: session.practicedDate, secondaryDate: session.createdAt,
                monthDay: practicedDay.isEmpty ? shortMonthDay(session.createdAt) : practicedDay,
                timestamp: shortTimestamp(session.createdAt, fallbackDate: session.practicedDate)
            )
        }
        return buildHierarchyMenu(entries: entries, selectedId: selectedId, submenuIdPrefix: "hier-s-test-", leafIdPrefix: "hier-s-")
    }

    public static func speakingDisplayTitle(for session: SpeakingSession) -> String {
        speakingDisplayTitle(topicTitle: session.topicTitle, partScope: session.partScope)
    }

    public static func speakingDisplayTitle(topicTitle: String, partScope: String = "") -> String {
        let collapsed = DataDomainUtil.collapseWhitespace(topicTitle)
        let normalized = normalizeCompactCambridgeCode(collapsed)
        let identity = parseTestIdentity(from: normalized, allowWritingTaskStrip: false)
        let partUnit = parseSpeakingPartUnit(partScope: partScope, normalizedTitle: normalized)
        if let testTitle = identity.canonicalTestTitle { return "\(testTitle) \(partUnit?.label ?? "全套")" }
        if let seriesTitle = identity.canonicalBookOrSeriesTitle, let partUnit { return "\(seriesTitle) \(partUnit.label)" }
        if !collapsed.isEmpty { return collapsed }
        return partUnit.map { "口语模考 \($0.label)" } ?? "口语模考"
    }

    public static func speakingClipSourceTest(for session: SpeakingSession) -> String {
        speakingDisplayTitle(for: session)
    }

    public struct ParsedSpeakingIdentity: Equatable, Hashable, Sendable {
        public let canonicalTestTitle: String?
        public let partSlots: Set<Int>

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

    public static func objectiveTestGroupInfo(testName: String, skill: Skill) -> TestGroupInfo {
        let collapsed = DataDomainUtil.collapseWhitespace(testName)
        let compactLabel = (skill == .reading) ? "Passage" : "Part"
        let unitRegex = (skill == .reading) ? readingPassageRegex : listeningPartRegex
        let normalized = normalizeCompactCambridgeCode(collapsed, compactPartLabel: compactLabel)
        let identity = parseTestIdentity(from: normalized, allowWritingTaskStrip: false)
        let unit = fastExtractObjectiveUnit(from: normalized, skill: skill)
            ?? DataDomainUtil.firstIntCapture(unitRegex, in: normalized).map { ("\(compactLabel) \($0)", $0) }
        let sectionPart = unit?.number ?? ObjectiveSetAssembler.parseTestName(collapsed, skill: skill).sectionPart
        let groupKey = makeGroupKey(identity: identity, allowBookSeries: false)
        let hasTest = groupKey != nil
        return TestGroupInfo(
            groupId: groupKey?.id,
            groupTitle: groupKey?.title,
            unitSortOrder: hasTest && sectionPart == nil ? 0 : (sectionPart ?? Int.max),
            sectionPart: sectionPart,
            fallbackTitle: collapsed.isEmpty ? "未命名练习" : collapsed
        )
    }

    public static func writingTestGroupInfo(
        reconciledTestName: String, taskType: WritingTaskType, promptText: String = ""
    ) -> TestGroupInfo {
        let normalized = normalizeCompactCambridgeCode(DataDomainUtil.collapseWhitespace(reconciledTestName))
        let identity = parseTestIdentity(from: normalized, allowWritingTaskStrip: true)
        let groupKey = makeGroupKey(identity: identity, allowBookSeries: false)
        let fallbackTitle = resolveWritingDisplayTitle(
            normalized: normalized, identity: identity, taskType: taskType, promptText: promptText
        ).title
        return TestGroupInfo(
            groupId: groupKey?.id,
            groupTitle: groupKey?.title,
            unitSortOrder: taskType == .task1 ? 1 : 2,
            sectionPart: nil,
            fallbackTitle: fallbackTitle
        )
    }

    public static func speakingTestGroupInfo(
        topicTitle: String, partScope: String = ""
    ) -> (group: TestGroupInfo, partSlots: Set<Int>) {
        let collapsed = DataDomainUtil.collapseWhitespace(topicTitle)
        let normalized = normalizeCompactCambridgeCode(collapsed)
        let identity = parseTestIdentity(from: normalized, allowWritingTaskStrip: false)
        let unit = parseSpeakingPartUnit(partScope: partScope, normalizedTitle: normalized)
        let groupKey = makeGroupKey(identity: identity, allowBookSeries: false)
        let slots: Set<Int>
        switch unit?.sortOrder {
        case 10: slots = [1]
        case 12: slots = [1, 2]
        case 13: slots = [1, 3]
        case 20: slots = [2]
        case 23: slots = [2, 3]
        case 30: slots = [3]
        default: slots = [1, 2, 3]
        }
        let fallback: String
        if let testTitle = identity.canonicalTestTitle {
            fallback = "\(testTitle) \(unit?.label ?? "全套")"
        } else if let seriesTitle = identity.canonicalBookOrSeriesTitle, let unit {
            fallback = "\(seriesTitle) \(unit.label)"
        } else if !collapsed.isEmpty {
            fallback = collapsed
        } else {
            fallback = unit.map { "口语模考 \($0.label)" } ?? "口语模考"
        }
        return (
            TestGroupInfo(
                groupId: groupKey?.id,
                groupTitle: groupKey?.title,
                unitSortOrder: unit?.sortOrder ?? 0,
                sectionPart: nil,
                fallbackTitle: fallback
            ),
            slots
        )
    }

    public static func parseSpeakingIdentity(topicTitle: String, partScope: String = "") -> ParsedSpeakingIdentity {
        let collapsed = DataDomainUtil.collapseWhitespace(topicTitle)
        let normalized = normalizeCompactCambridgeCode(collapsed)
        let identity = parseTestIdentity(from: normalized, allowWritingTaskStrip: false)
        let unit = parseSpeakingPartUnit(partScope: partScope, normalizedTitle: normalized)
        let slots: Set<Int>
        switch unit?.sortOrder {
        case 10: slots = [1]
        case 12: slots = [1, 2]
        case 13: slots = [1, 3]
        case 20: slots = [2]
        case 23: slots = [2, 3]
        case 30: slots = [3]
        default: slots = [1, 2, 3]
        }
        return ParsedSpeakingIdentity(canonicalTestTitle: identity.canonicalTestTitle, partSlots: slots)
    }

    private static func parseSpeakingPartUnit(partScope: String, normalizedTitle: String) -> (label: String, sortOrder: Int)? {
        let trimmedScope = partScope.trimmed
        if !trimmedScope.isEmpty {
            let compactScope = trimmedScope.lowercased().replacingOccurrences(of: " ", with: "")
            if let hit = speakingScopeMap[compactScope] { return hit }
            if let hit = matchSpeakingPart(in: trimmedScope) { return hit }
        }
        guard !normalizedTitle.isEmpty else { return nil }
        return matchSpeakingPart(in: normalizedTitle)
    }

    private static func matchSpeakingPart(in text: String) -> (label: String, sortOrder: Int)? {
        let hasP = text.utf8.contains { $0 == 0x50 || $0 == 0x70 }
        let hasFull = text.contains("全套")
        guard hasP || hasFull else { return nil }
        for (regex, label, order) in speakingMultiPartRules where DataDomainUtil.firstMatch(regex, in: text) != nil {
            return (label, order)
        }
        if hasP, let num = DataDomainUtil.firstIntCapture(speakingSinglePartRegex, in: text), (1...3).contains(num) {
            return ("Part \(num)", num * 10)
        }
        return nil
    }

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

    private static func shortTimestamp(_ raw: String, fallbackDate: String = "") -> String {
        var copy = raw
        if let fast: String = copy.withUTF8({ buf in
            let (s, e) = DataDomainUtil.trimASCIIBounds(buf)
            guard e - s >= 16, buf[s + 10] == 0x20 || buf[s + 10] == 0x54, buf[s + 13] == 0x3A, isDatePrefix(buf, s),
                  DataDomainUtil.isASCIIDigit(buf[s + 11]), DataDomainUtil.isASCIIDigit(buf[s + 12]),
                  DataDomainUtil.isASCIIDigit(buf[s + 14]), DataDomainUtil.isASCIIDigit(buf[s + 15])
            else { return nil }
            return String(decoding: [
                buf[s + 5], buf[s + 6], 0x2D, buf[s + 8], buf[s + 9], 0x20,
                buf[s + 11], buf[s + 12], 0x3A, buf[s + 14], buf[s + 15],
            ], as: UTF8.self)
        }) { return fast }
        let comps = raw.trimmed.replacingOccurrences(of: "T", with: " ").split(separator: " ")
        guard let datePart = comps.first else { return shortMonthDay(fallbackDate) }
        let mmdd = shortMonthDay(String(datePart))
        if comps.count >= 2 {
            let tt = comps[1].split(separator: ":")
            if tt.count >= 2 { return "\(mmdd) \(tt[0]):\(tt[1])" }
        }
        return mmdd.isEmpty ? shortMonthDay(fallbackDate) : mmdd
    }

    private static func normalizeCompactCambridgeCode(_ raw: String, compactPartLabel: String = "Part") -> String {
        let cleaned = DataDomainUtil.collapseWhitespace(raw)
        guard !cleaned.isEmpty, DataDomainUtil.hasDigitAfterC(cleaned) else { return cleaned }
        if let fast = fastNormalizeCompactCambridgeCode(cleaned, compactPartLabel: compactPartLabel) { return fast }

        let matches = DataDomainUtil.matches(compactCambridgeCodeRegex, in: cleaned)
        guard !matches.isEmpty else { return cleaned }
        var result = cleaned
        for m in matches.reversed() {
            guard let wholeR = Range(m.range(at: 0), in: result),
                  let bookNum = DataDomainUtil.capture(m, 1, in: result).flatMap(Int.init),
                  let testNum = DataDomainUtil.capture(m, 2, in: result).flatMap(Int.init)
            else { continue }
            var repl = "剑\(bookNum) Test \(testNum)"
            if let t = DataDomainUtil.capture(m, 3, in: result) { repl += " Task \(t)" }
            else if let p = DataDomainUtil.capture(m, 4, in: result) { repl += " \(compactPartLabel) \(p)" }
            result.replaceSubrange(wholeR, with: repl)
        }
        return DataDomainUtil.collapseWhitespace(result)
    }

    private static let utf8ZuoWen = Array("作文".utf8)
    private static let utf8Jian = Array("剑".utf8)
    private static let utf8ZhenJing = Array("真经".utf8)
    private static let utf8MoKao = Array("模考".utf8)
    private static let utf8MoNi = Array("模拟".utf8)

    public static func parseTestIdentity(from raw: String, allowWritingTaskStrip: Bool) -> ParsedTestIdentity {
        let trimmed = DataDomainUtil.collapseWhitespace(raw)
        guard !trimmed.isEmpty else { return ParsedTestIdentity() }
        if let fast = fastParseCambridgeTestIdentity(trimmed) { return fast }

        let cleaned = normalizeCompactCambridgeCode(trimmed)
        var copy = cleaned
        let flags: (
            mayTask: Bool, mayBook: Bool, mayTest: Bool, hasDigit: Bool,
            hasZuoWen: Bool, hasJian: Bool, hasZhenJing: Bool, hasMoKao: Bool, hasMoNi: Bool
        ) = copy.withUTF8 { buf in
            let n = buf.count
            var mayTask = false, mayBook = false, mayTest = false, hasDigit = false, hasNonASCII = false
            var i = 0
            while i < n {
                let b = buf[i]
                if b >= 0x80 {
                    hasNonASCII = true
                } else if b >= 0x30 && b <= 0x39 {
                    hasDigit = true
                } else if b == 0x54 || b == 0x74 {
                    if i + 1 < n {
                        let nb = buf[i + 1]
                        if nb == 0x31 || nb == 0x32 { mayTask = true }
                        else if (nb | 0x20) == 0x61 && DataDomainUtil.matchASCIIWord(buf, at: i, lower: "task") { mayTask = true }
                        else if (nb | 0x20) == 0x65 && DataDomainUtil.matchASCIIWord(buf, at: i, lower: "test") { mayTest = true }
                    }
                } else if b == 0x43 || b == 0x63 {
                    if i + 1 < n {
                        let nb = buf[i + 1]
                        if DataDomainUtil.isASCIIDigit(nb)
                            || ((nb | 0x20) == 0x61 && DataDomainUtil.matchASCIIWord(buf, at: i, lower: "cambridge"))
                        { mayBook = true }
                    }
                }
                i += 1
            }
            if !hasNonASCII { return (mayTask, mayBook, mayTest, hasDigit, false, false, false, false, false) }
            return (
                mayTask, mayBook, mayTest, hasDigit,
                DataDomainUtil.containsUTF8Bytes(buf, utf8ZuoWen),
                DataDomainUtil.containsUTF8Bytes(buf, utf8Jian),
                DataDomainUtil.containsUTF8Bytes(buf, utf8ZhenJing),
                DataDomainUtil.containsUTF8Bytes(buf, utf8MoKao),
                DataDomainUtil.containsUTF8Bytes(buf, utf8MoNi)
            )
        }
        var inlineTask: WritingTaskType?
        if flags.mayTask || flags.hasZuoWen,
           let m = DataDomainUtil.firstMatch(writingTaskTokenRegex, in: cleaned)
        {
            if let num = DataDomainUtil.capture(m, 1, in: cleaned) ?? DataDomainUtil.capture(m, 2, in: cleaned) {
                inlineTask = num == "1" ? .task1 : .task2
            } else if m.range(at: 3).location != NSNotFound { inlineTask = .task1 }
            else if m.range(at: 4).location != NSNotFound { inlineTask = .task2 }
        }
        let bookNum: Int? = (flags.hasDigit && (flags.mayBook || flags.hasJian))
            ? DataDomainUtil.firstIntCapture(cambridgeBookRegex, in: cleaned) : nil
        let bookLabel: String? = bookNum.map { "剑\($0)" }
            ?? (flags.hasZhenJing ? "真经" : (flags.hasMoKao || flags.hasMoNi ? "模考" : nil))

        var testNum: Int?
        var customTestPrefix: String?
        if flags.mayTest && flags.hasDigit,
           let m = DataDomainUtil.firstMatch(testNumberRegex, in: cleaned),
           let parsedTest = DataDomainUtil.capture(m, 1, in: cleaned).flatMap(Int.init)
        {
            testNum = parsedTest
            if bookNum == nil, let testStart = Range(m.range(at: 0), in: cleaned)?.lowerBound {
                var prefix = DataDomainUtil.collapseWhitespace(String(cleaned[..<testStart]))
                if allowWritingTaskStrip { prefix = stripTaskAndWritingLabels(from: prefix) }
                prefix = prefix.trimmingCharacters(in: separatorTrimSet)
                if !prefix.isEmpty { customTestPrefix = prefix }
            }
        }
        let mockNum = (testNum == nil && bookNum == nil && flags.hasDigit && flags.hasMoKao)
            ? DataDomainUtil.firstIntCapture(mockNumberRegex, in: cleaned) : nil
        return ParsedTestIdentity(
            bookNumber: bookNum, bookLabel: bookLabel, testNumber: testNum,
            customTestPrefix: customTestPrefix, mockNumber: mockNum, inlineTaskType: inlineTask
        )
    }

    private static func fastNormalizeCompactCambridgeCode(_ cleaned: String, compactPartLabel: String = "Part") -> String? {
        var copy = cleaned
        return copy.withUTF8 { buf -> String? in
            guard let start = DataDomainUtil.skipLeadingJianBookPrefix(buf),
                  let parsed = DataDomainUtil.parseCompactCT(buf, from: start)
            else { return nil }
            if let task = parsed.task { return "剑\(parsed.book) Test \(parsed.test) Task \(task == .task1 ? "1" : "2")" }
            if let part = parsed.part { return "剑\(parsed.book) Test \(parsed.test) \(compactPartLabel) \(part)" }
            return "剑\(parsed.book) Test \(parsed.test)"
        }
    }

    private static func fastParseCambridgeTestIdentity(_ cleaned: String) -> ParsedTestIdentity? {
        var copy = cleaned
        return copy.withUTF8 { buf -> ParsedTestIdentity? in
            let n = buf.count
            guard n >= 4 else { return nil }
            var i = 0
            @inline(__always) func skipSpaces() { while i < n && buf[i] == 0x20 { i += 1 } }
            @inline(__always) func compactIdentity(from pos: Int) -> ParsedTestIdentity? {
                guard let ct = DataDomainUtil.parseCompactCT(buf, from: pos), ct.part == nil else { return nil }
                return ParsedTestIdentity(bookNumber: ct.book, bookLabel: "剑\(ct.book)", testNumber: ct.test, inlineTaskType: ct.task)
            }
            let isJian = buf[0] == 0xE5 && buf[1] == 0x89 && buf[2] == 0x91
            if isJian {
                i = (n >= 7 && buf[3] == 0xE9 && buf[4] == 0x9B && buf[5] == 0x85) ? 6 : 3
                skipSpaces()
            } else if DataDomainUtil.matchASCIIWord(buf, at: 0, lower: "cambridge") {
                guard n > 10 && buf[9] == 0x20 else { return nil }
                i = 10
            } else if buf[0] == 0x43 || buf[0] == 0x63 {
                return compactIdentity(from: 0)
            } else { return nil }

            guard let resolvedBook = DataDomainUtil.parse1To2Digits(buf, index: &i) else { return nil }
            @inline(__always) func makeId(_ test: Int? = nil, task: WritingTaskType? = nil) -> ParsedTestIdentity {
                ParsedTestIdentity(bookNumber: resolvedBook, bookLabel: "剑\(resolvedBook)", testNumber: test, inlineTaskType: task)
            }
            if i == n { return makeId() }
            guard buf[i] == 0x20 else { return nil }
            i += 1
            if isJian && i < n && (buf[i] == 0x43 || buf[i] == 0x63) { return compactIdentity(from: i) }

            var testNum: Int?
            if DataDomainUtil.matchASCIIWord(buf, at: i, lower: "test") {
                let after = i + 4
                guard after < n && (buf[after] == 0x20 || DataDomainUtil.isASCIIDigit(buf[after])) else { return nil }
                i = after
                skipSpaces()
                guard let t = DataDomainUtil.parse1To2Digits(buf, index: &i) else { return nil }
                testNum = t
                if i == n { return makeId(t) }
                guard buf[i] == 0x20 else { return nil }
                i += 1
            }

            if DataDomainUtil.matchASCIIWord(buf, at: i, lower: "task") {
                i += 4
                skipSpaces()
                guard i + 1 == n && (buf[i] == 0x31 || buf[i] == 0x32) else { return nil }
                return makeId(testNum, task: buf[i] == 0x31 ? .task1 : .task2)
            }
            if testNum != nil {
                let unitSpec: (Int, UInt8)? =
                    DataDomainUtil.matchASCIIWord(buf, at: i, lower: "part") ? (4, 0x34)
                    : DataDomainUtil.matchASCIIWord(buf, at: i, lower: "passage") ? (7, 0x33)
                    : DataDomainUtil.matchASCIIWord(buf, at: i, lower: "section") ? (7, 0x34) : nil
                if let (len, maxDigit) = unitSpec {
                    i += len
                    skipSpaces()
                    guard i + 1 == n && buf[i] >= 0x31 && buf[i] <= maxDigit else { return nil }
                    return makeId(testNum)
                }
            }
            return nil
        }
    }

    private static func fastExtractObjectiveUnit(from normalized: String, skill: Skill) -> (label: String, number: Int)? {
        var copy = normalized
        return copy.withUTF8 { buf -> (label: String, number: Int)? in
            let n = buf.count
            guard n >= 2 else { return nil }
            let last = buf[n - 1]
            guard last >= 0x31 && last <= (skill == .reading ? 0x33 : 0x34) else { return nil }
            var j = n - 2
            while j >= 0 && buf[j] == 0x30 { j -= 1 }
            while j >= 0 && buf[j] == 0x20 { j -= 1 }
            let wordEnd = j + 1
            guard wordEnd > 0 else { return nil }

            @inline(__always) func matchesTrailing(_ word: StaticString) -> Bool {
                let len = word.utf8CodeUnitCount
                return wordEnd >= len && DataDomainUtil.matchASCIIWord(buf, at: wordEnd - len, lower: word)
                    && (wordEnd == len || buf[wordEnd - len - 1] == 0x20)
            }

            let num = Int(last - 0x30)
            if skill == .reading { return matchesTrailing("passage") ? ("Passage \(num)", num) : nil }
            return (matchesTrailing("part") || matchesTrailing("section")) ? ("Part \(num)", num) : nil
        }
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

    private static func sortOrder(for identity: ParsedTestIdentity) -> Int {
        if let book = identity.bookNumber { return 1000 - book }
        if identity.bookLabel == "真经" { return 2000 }
        if identity.bookLabel == "模考" || identity.mockNumber != nil { return 3000 }
        return identity.customTestPrefix != nil ? 4000 : 4500
    }

    private static func stripTaskAndWritingLabels(from raw: String) -> String {
        var working = DataDomainUtil.collapseWhitespace(raw)
        for _ in 0..<3 {
            let before = working
            for rx in [leadingOrTrailingTaskStripRegex, leadingOrTrailingWritingWordRegex] {
                working = DataDomainUtil.collapseWhitespace(DataDomainUtil.replaceMatches(rx, in: working, with: ""))
            }
            working = working.trimmingCharacters(in: separatorTrimSet)
            if working == before { break }
        }
        return working
    }
}
