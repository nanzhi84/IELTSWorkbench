import Foundation

public enum CanonicalTestSeries: String, Codable, Hashable, Sendable {
    case cambridge
    case zhenjing
    case mock
    case custom
    case seasonal
    case entity
}

public struct CanonicalTestIdentityResult: Equatable, Hashable, Sendable {
    public let skill: Skill?
    public let series: CanonicalTestSeries?
    public let bookNumber: Int?
    public let bookLabel: String?
    public let testNumber: Int?
    public let customTestPrefix: String?
    public let mockNumber: Int?
    public let isMock: Bool
    public let inlineTaskType: WritingTaskType?
    public let sectionPart: Int?
    public let coveredParts: Set<Int>
    public let subtitle: String?
    public let sourceEntityId: String

    public let canonicalTestKey: String
    public let canonicalUnitKey: String
    public let canonicalTestTitle: String?
    public let canonicalBookOrSeriesTitle: String?
    public let unitDisplayLabel: String
    public let unitSortOrder: Int
    public let bookSortOrder: Int

    public var hasTestLevel: Bool { testNumber != nil || mockNumber != nil }

    public var canonicalCompositeKey: String {
        guard !canonicalTestKey.isEmpty else { return "" }
        return canonicalUnitKey.isEmpty ? canonicalTestKey : "\(canonicalTestKey)|\(canonicalUnitKey)"
    }
}

public enum CanonicalTestIdentity {
    public static let mockDisplayLabel = "模考"

    private static let cnNumeralMap: [String: Int] = ["一": 1, "二": 2, "三": 3, "四": 4]
    private static let separatorTrimSet = CharacterSet(charactersIn: " \t\n\r-_/·|:：—–,，;；()（）[]【】")
    private static let edgeSepTrimSet = CharacterSet(charactersIn: " \t\n\r-_/·|:：—–")

    private static let genericObjectiveNames: Set<String> = [
        "", "ielts reading practice", "ielts listening practice", "ielts reading", "ielts listening",
        "阅读套题", "听力套题", "阅读练习", "听力练习", "未命名", "未命名练习",
    ]
    private static let genericWritingNames: Set<String> = [
        "", "ielts writing", "ielts writing practice", "writing", "writing practice",
        "作文练习", "写作练习", "雅思写作", "雅思写作练习", "未命名", "未命名作文",
    ]
    private static let genericSpeakingNames: Set<String> = [
        "", "ielts speaking", "ielts speaking practice", "speaking", "speaking practice",
        "口语练习", "雅思口语", "口语模考", "未命名", "未命名口语",
    ]
    private static let nonEntityTokens: Set<String> = [
        "answer", "result", "end", "lyric", "index", "list", "practice",
        "report", "analysis", "detail", "test", "mock", "newmock", "paper", "practical",
        "part1", "part2", "part3", "part23", "task1", "task2", "null", "undefined", "latest",
    ]

    // Compact code: optional leading 剑N, optional ielts--, C<book>, optional _tl_/_yd_/_xz_/_ky_, T<test>, optional unit (Task/T 1-2 or Part/Passage/Section/P/S 1-4)
    private static let compactCambridgeRegex = DataDomainUtil.rx(
        #"(?i)(?:剑(?:桥)?(?:雅思)?(?:官方)?(?:真题集?)?\s*0*\d{1,2}\s+)?(?:ielts[-_]+)?(?<![A-Za-z0-9])C0*(\d{1,2})(?:[-_\s]*(?:tl|yd|xz|ky))?[-_\s]*T0*(\d{1,2})(?:[-_\s]*(?:(?:Task\s*|T)([12])|(?:Passage|Part|Section|Sec\.?|[PS])\s*0*([1-4])))?(?![A-Za-z0-9])"#
    )
    // Cambridge book prefix with synonyms; CEFR C1/C2 guarded separately
    private static let cambridgeBookLongRegex = DataDomainUtil.rx(
        #"(?i)(?:剑桥雅思官方真题集|剑桥雅思官方真题|剑桥雅思真题集|剑桥雅思真题|剑桥雅思|剑桥真题|剑桥|剑雅|剑|Cambridge(?:\s+IELTS(?:\s+Academic|\s+General)?)?)\s*0*(\d{1,2})(?!\d)"#
    )
    private static let cambridgeShortCBookRegex = DataDomainUtil.rx(
        #"(?i)(?<![A-Za-z0-9])C\s*0*(\d{1,2})(?=(?:[-_\s]*(?:test|t\d|part|passage|section|set|paper|task|模考|模拟|第\s*\d+\s*套|套题|tl|yd|xz|ky))|(?:\s*$))"#
    )
    // Test / ordinal patterns
    private static let explicitTestRegex = DataDomainUtil.rx(
        #"(?i)(?:(?<![A-Za-z0-9])(?:Test|Set|Paper|Exam)\s*0*(\d{1,2})(?!\d)|第\s*0*(\d{1,2})\s*套|套题\s*0*(\d{1,2})(?!\d))"#
    )
    // Cambridge-specific short `T<n>` right after book (e.g. `剑16 T1`, `剑16-T2`)
    private static let cambridgeShortTestTRegex = DataDomainUtil.rx(
        #"(?i)^[\s\-_/·|:：—–]*T0*(\d{1,2})(?![A-Za-z0-9])"#
    )
    private static let mockOrSimNumberRegex = DataDomainUtil.rx(
        #"(?i)(?:模考|模拟|Mock)\s*0*(\d{1,2})(?!\d)"#
    )
    // Part range (must check before single-part extraction!)
    private static let objectivePartRangeRegex = DataDomainUtil.rx(
        #"(?i)(?<![A-Za-z0-9])(?:(?:Part|Section|Passage|Sec\.?|[PS])\s*0*([1-4])\s*(?:[-–—~至到&/,]+)\s*(?:(?:Part|Section|Passage|Sec\.?|[PS])\s*)?0*([1-4]))(?![A-Za-z0-9])"#
    )
    private static let listeningSinglePartRegex = DataDomainUtil.rx(
        #"(?i)(?:[\(（]\s*(?:(?:Part|Section|Sec\.?|[PS])\s*0*([1-4])|第\s*([1-4一二三四])\s*(?:部分|节))\s*[\)）]|(?<![A-Za-z0-9])(?:Part|Section|Sec\.?)\s*0*([1-4])(?![A-Za-z0-9\-–—~至&/])|(?<=[\s\-_/·|:：—–\d])([PS])\s*0*([1-4])(?![A-Za-z0-9\-–—~至&/])|第\s*([1-4一二三四])\s*(?:部分|节))"#
    )
    private static let readingSinglePassageRegex = DataDomainUtil.rx(
        #"(?i)(?:[\(（]\s*(?:(?:Passage|Part|Section|Sec\.?|[PS])\s*0*([1-3])|第\s*([1-3一二三])\s*(?:篇|部分|节))\s*[\)）]|(?<![A-Za-z0-9])(?:Passage|Part|Section|Sec\.?)\s*0*([1-3])(?![A-Za-z0-9\-–—~至&/])|(?<=[\s\-_/·|:：—–\d])([PS])\s*0*([1-3])(?![A-Za-z0-9\-–—~至&/])|第\s*([1-3一二三])\s*(?:篇|部分|节))"#
    )
    private static let anyObjectiveSinglePartRegex = DataDomainUtil.rx(
        #"(?i)(?:[\(（]\s*(?:(?:Passage|Part|Section|Sec\.?|[PS])\s*0*([1-4])|第\s*([1-4一二三四])\s*(?:篇|部分|节))\s*[\)）]|(?<![A-Za-z0-9])(?:Passage|Part|Section|Sec\.?)\s*0*([1-4])(?![A-Za-z0-9\-–—~至&/])|(?<=[\s\-_/·|:：—–\d])([PS])\s*0*([1-4])(?![A-Za-z0-9\-–—~至&/])|第\s*([1-4一二三四])\s*(?:篇|部分|节))"#
    )
    private static let writingTaskTokenRegex = DataDomainUtil.rx(
        #"(?i)(?:(?<![A-Za-z0-9])Task\s*([12])(?![A-Za-z0-9])|(?<![A-Za-z0-9])T([12])(?![A-Za-z0-9])|(小作文)|(大作文))"#
    )
    private static let speakingMultiPartRules: [(NSRegularExpression?, Set<Int>)] = {
        let (p, e, o) = (#"(?<![A-Za-z0-9])(?:Part|P)"#, #"(?![A-Za-z0-9])"#, #"(?:(?:Part|P)\s*)?"#)
        func pair(_ a: Int, _ b: Int, _ sep: String) -> (NSRegularExpression?, Set<Int>) {
            (DataDomainUtil.rx("(?i)(?:\(p)\\s*\(a)\\s*(?:\(sep))\\s*\(o)\(b)\(e)|\(p)\(a)\(b)\(e))"), [a, b])
        }
        let fullPat = "(?i)(?:\(p)\\s*1\\s*(?:[-–—~至]\\s*\(o)3|[,\\s&/]+\(o)2[,\\s&/]+\(o)3)\(e)|\(p)1(?:_2_3|23)\(e)|全套|完整模考|整套模考|口语模考)"
        return [
            (DataDomainUtil.rx(fullPat), [1, 2, 3]),
            pair(2, 3, "&|and|\\/|_|[-–—]"),
            pair(1, 2, "&|and|\\/|_|[-–—]"),
            pair(1, 3, "&|and|\\/|_|[-–—]"),
        ]
    }()
    private static let speakingSinglePartRegex = DataDomainUtil.rx(
        #"(?i)(?<![A-Za-z0-9])(?:Part\s*0*([1-3])|P0*([1-3]))(?![A-Za-z0-9])"#
    )
    private static let speakingScopeSlotsMap: [String: Set<Int>] = {
        let groups: [(Set<Int>, String)] = [
            ([1, 2, 3], "full all 全套 模考 mock part1_2_3 part1-3 part1–3 part1—3 part1~3 part1-part3 part1–part3 part123 p1_2_3 p1-3 p1–3 p1—3 p1~3 p123"),
            ([1], "part1 p1"),
            ([1, 2], "part1_2 part1-2 part1–2 part1&2 part1/2 part1&part2 part12 p1_2 p1-2 p1–2 p1&2 p1/2 p1&p2 p12"),
            ([1, 3], "part1_3 part1&3 part1/3 part1&part3 part13 p1_3 p1&3 p1/3 p1&p3 p13"),
            ([2], "part2 p2"),
            ([2, 3], "part2_3 part2-3 part2–3 part2&3 part2/3 part2&part3 part23 p2_3 p2-3 p2–3 p2&3 p2/3 p2&p3 p23"),
            ([3], "part3 p3"),
        ]
        var map: [String: Set<Int>] = [:]
        for (slots, keys) in groups {
            for k in keys.split(separator: " ") { map[String(k)] = slots }
        }
        return map
    }()

    private static let trailingSkillAndMockTagRegex = DataDomainUtil.rx(
        #"(?i)(?:[\(（]\s*(?:整套模考|完整模考|全套模考|模考|全套|听力|阅读|写作|口语|Listening|Reading|Writing|Speaking)\s*[\)）]|(?:^|[\s\-_/·|:：—–]+)(?:整套模考|完整模考|全套模考|听力解析|阅读解析|写作解析|口语解析|Listening|Reading|Writing|Speaking|IELTS|雅思)(?=$|[\s\-_/·|:：—–]))"#
    )
    private static let leadingOrTrailingWritingLabelsRegex = DataDomainUtil.rx(
        #"(?i)(?:^(?:IELTS\s+)?(?:Writing|写作|模考\s*·?\s*)?(?:Task\s*[12]|小作文|大作文)[\s\-_/·|:：—–]*|[\s\-_/·|:：—–]*(?:模考\s*·?\s*)?(?:Writing\s+)?(?:Task\s*[12]|小作文|大作文)$)"#
    )
    private static let leadingOrTrailingWritingWordRegex = DataDomainUtil.rx(
        #"(?i)(?:^(?:IELTS\s+)?(?:Writing|写作|雅思写作)[\s\-_/·|:：—–]*|[\s\-_/·|:：—–]*(?:IELTS\s+)?(?:Writing|写作|雅思写作)$)"#
    )
    private static let mockWritingUrlRegex = DataDomainUtil.rx(
        #"(?i)(?:/ielts/(?:mock|newmock|paper)/|/analysis/write/|/mock/write|getmockreport)"#
    )
    private static let entityHtmlPathRegex = DataDomainUtil.rx(
        #"(?i)/ielts/(?:listen|read|write|writing|speak)/([^/?#]+?)(?:\.(?:html\.json|html|json))$"#
    )
    private static let speakingFpEntityRegex = DataDomainUtil.rx(
        #"(?i)^[^:]+:speaking:(?:q|part23|entity):([^:]+)(?::\d{4}-\d{2}-\d{2})?$"#
    )
    private static let genericFpEntityRegex = DataDomainUtil.rx(
        #"(?i)^[^:]+:(?:listening|reading|writing|speaking):(?:q|entity):([^:]+)"#
    )
    private static let writingFpQQualRegex = DataDomainUtil.rx(
        #"(?i):q:([^:]+)"#
    )
    private static let hashEntityFallbackRegex = DataDomainUtil.rx(#"(?i)^h[0-9a-f]{16}$"#)
    private static let zhenjingPrefixRegex = DataDomainUtil.rx(#"(?i)^(?:雅思)?(?:阅读|听力|写作|口语)?真经(?:雅思)?$"#)

    // MARK: - Public Entry Points

    public static func isMockWriting(
        isMockHint: Bool = false, sourceUrl: String = "", captureFingerprint: String = ""
    ) -> Bool {
        if isMockHint { return true }
        let fpLower = captureFingerprint.trimmed.lowercased()
        if fpLower.contains(":mock:") { return true }
        let urlTrim = sourceUrl.trimmed
        if !urlTrim.isEmpty, DataDomainUtil.firstMatch(mockWritingUrlRegex, in: urlTrim) != nil { return true }
        return false
    }

    public static func extractSourceEntityId(
        skill: Skill, explicitEntityId: String = "", fingerprint: String = "", sourceUrl: String = ""
    ) -> String {
        if let clean = validEntityToken(explicitEntityId) { return clean }
        let fpTrim = fingerprint.trimmed
        if skill == .speaking, let hit = DataDomainUtil.firstCapture(speakingFpEntityRegex, in: fpTrim),
           let clean = validEntityToken(hit)
        { return clean }
        if !fpTrim.isEmpty {
            if let hit = DataDomainUtil.firstCapture(genericFpEntityRegex, in: fpTrim), let clean = validEntityToken(hit) {
                return clean
            }
            if skill == .writing, let hit = DataDomainUtil.firstCapture(writingFpQQualRegex, in: fpTrim),
               let clean = validEntityToken(hit)
            { return clean }
        }
        guard let trimmedUrl = DataDomainUtil.nonEmpty(sourceUrl), let comps = URLComponents(string: trimmedUrl) else {
            return ""
        }
        let lowerPath = comps.path.lowercased()
        let queryKeys: [String]
        switch skill {
        case .speaking:
            queryKeys = ["id", "questionId", "question_id", "parentLabelId", "parent_label_id", "topicId", "topic_id"]
        case .writing:
            queryKeys = ["id", "questionId", "question_id", "paperId", "paper_id"]
        case .listening, .reading:
            queryKeys = ["id", "questionId", "question_id", "paperId", "paper_id", "labelId", "label_id"]
        }
        if let items = comps.queryItems {
            for key in queryKeys {
                if let val = items.first(where: { $0.name.caseInsensitiveCompare(key) == .orderedSame })?.value,
                   let clean = validEntityToken(val)
                { return clean }
            }
        }
        if let hit = DataDomainUtil.firstCapture(entityHtmlPathRegex, in: lowerPath), let clean = validEntityToken(hit) {
            return clean
        }
        return ""
    }

    public static func resolveObjective(
        testName: String,
        skill: Skill,
        totalQuestions: Int = 0,
        coveredParts: Set<Int> = [],
        bandScore: Double? = nil,
        isMockHint: Bool = false,
        sourceEntityId: String = "",
        sourceUrl: String = "",
        captureFingerprint: String = ""
    ) -> CanonicalTestIdentityResult {
        let validRange = (skill == .reading) ? 1...3 : 1...4
        let requiredCount = (skill == .reading) ? 3 : 4
        let unitWord = (skill == .reading) ? "Passage" : "Part"
        let unitKeyPrefix = (skill == .reading) ? "passage" : "part"

        let normalizedInput = normalizeWidthAndWhitespace(testName)
        let entityId = extractSourceEntityId(
            skill: skill, explicitEntityId: sourceEntityId, fingerprint: captureFingerprint, sourceUrl: sourceUrl
        )
        let parsed = parseCoreTestHeader(
            normalizedInput, skill: skill, allowWritingTaskStrip: false, compactPartLabel: unitWord
        )

        let structParts = coveredParts.filter { validRange.contains($0) }
        let parsedValidParts = parsed.parsedParts.filter { validRange.contains($0) }
        var effectiveParts = structParts
        if effectiveParts.isEmpty {
            effectiveParts = parsedValidParts
        } else if effectiveParts == [1], parsedValidParts.count == 1, parsedValidParts != [1],
                  totalQuestions < BandCalculator.fullTestMinimumQuestions
        {
            // Legacy/relative single-part rows often store SQLite default part=1 even when testName explicitly names Passage 2/3 or Part 2/3/4.
            effectiveParts = parsedValidParts
        }

        let explicitFullMock = totalQuestions >= BandCalculator.fullTestMinimumQuestions
            || structParts.count >= requiredCount
            || (totalQuestions == 0 && (parsed.hasExplicitFullRange || isMockHint || (parsed.hasTestLevel && effectiveParts.isEmpty && bandScore != nil)))
            || (totalQuestions == 0 && parsed.hasTestLevel && effectiveParts.isEmpty && parsed.sectionPart == nil && parsed.hasMockMarker)

        let isFullMock: Bool
        if totalQuestions > 0 && totalQuestions < BandCalculator.fullTestMinimumQuestions {
            isFullMock = false
        } else if explicitFullMock {
            isFullMock = true
        } else if totalQuestions == 0 && parsed.hasTestLevel && effectiveParts.isEmpty && parsed.sectionPart == nil {
            isFullMock = true
        } else {
            isFullMock = false
        }

        let resolvedSectionPart: Int?
        let canonicalUnitKey: String
        let unitDisplayLabel: String
        let unitSortOrder: Int

        if isFullMock {
            resolvedSectionPart = nil
            canonicalUnitKey = "mock"
            unitDisplayLabel = mockDisplayLabel
            unitSortOrder = 0
        } else if effectiveParts.count == 1, let single = effectiveParts.first {
            resolvedSectionPart = single
            canonicalUnitKey = "\(unitKeyPrefix)\(single)"
            unitDisplayLabel = "\(unitWord) \(single)"
            unitSortOrder = single
        } else if effectiveParts.count > 1 {
            let sorted = effectiveParts.sorted()
            resolvedSectionPart = nil
            canonicalUnitKey = "\(unitKeyPrefix)" + sorted.map(String.init).joined(separator: "_")
            unitDisplayLabel = "\(unitWord) " + sorted.map(String.init).joined(separator: " & ")
            unitSortOrder = sorted.first.map { $0 * 10 + (sorted.last ?? 0) } ?? Int.max
        } else if let p = parsed.sectionPart, validRange.contains(p) {
            resolvedSectionPart = p
            canonicalUnitKey = "\(unitKeyPrefix)\(p)"
            unitDisplayLabel = "\(unitWord) \(p)"
            unitSortOrder = p
        } else {
            resolvedSectionPart = nil
            canonicalUnitKey = entityId.isEmpty ? "" : "entity:\(entityId)"
            unitDisplayLabel = ""
            unitSortOrder = Int.max
        }

        let finalTestKey: String
        if !parsed.canonicalTestKey.isEmpty {
            finalTestKey = parsed.canonicalTestKey
        } else if !entityId.isEmpty {
            finalTestKey = "koolearn:\(skill.rawValue):entity:\(entityId)"
        } else {
            finalTestKey = ""
        }

        return CanonicalTestIdentityResult(
            skill: skill,
            series: parsed.series ?? (!entityId.isEmpty ? .entity : nil),
            bookNumber: parsed.bookNumber,
            bookLabel: parsed.bookLabel,
            testNumber: parsed.testNumber,
            customTestPrefix: parsed.customTestPrefix,
            mockNumber: parsed.mockNumber,
            isMock: isFullMock,
            inlineTaskType: nil,
            sectionPart: resolvedSectionPart,
            coveredParts: isFullMock ? Set(validRange) : effectiveParts,
            subtitle: parsed.subtitle,
            sourceEntityId: entityId,
            canonicalTestKey: finalTestKey,
            canonicalUnitKey: canonicalUnitKey,
            canonicalTestTitle: parsed.canonicalTestTitle,
            canonicalBookOrSeriesTitle: parsed.canonicalBookOrSeriesTitle,
            unitDisplayLabel: unitDisplayLabel,
            unitSortOrder: unitSortOrder,
            bookSortOrder: parsed.bookSortOrder
        )
    }

    public static func resolveWriting(
        testName: String,
        taskType: WritingTaskType,
        isMockHint: Bool = false,
        sourceEntityId: String = "",
        sourceUrl: String = "",
        captureFingerprint: String = ""
    ) -> CanonicalTestIdentityResult {
        let normalizedInput = normalizeWidthAndWhitespace(testName)
        let entityId = extractSourceEntityId(
            skill: .writing, explicitEntityId: sourceEntityId, fingerprint: captureFingerprint, sourceUrl: sourceUrl
        )
        let parsed = parseCoreTestHeader(
            normalizedInput, skill: .writing, allowWritingTaskStrip: true, compactPartLabel: "Part"
        )
        let isMock = isMockWriting(isMockHint: isMockHint, sourceUrl: sourceUrl, captureFingerprint: captureFingerprint)
        let effectiveTask = taskType
        let canonicalUnitKey = isMock ? "mock:\(effectiveTask.rawValue)" : effectiveTask.rawValue
        let unitDisplayLabel = isMock ? "\(mockDisplayLabel) · \(effectiveTask.displayName)" : effectiveTask.displayName
        let unitSortOrder: Int = isMock
            ? (effectiveTask == .task1 ? 0 : 1)
            : (effectiveTask == .task1 ? 10 : 11)

        let finalTestKey: String
        if !parsed.canonicalTestKey.isEmpty {
            finalTestKey = parsed.canonicalTestKey
        } else if !entityId.isEmpty {
            finalTestKey = "koolearn:writing:entity:\(entityId)"
        } else {
            finalTestKey = ""
        }

        return CanonicalTestIdentityResult(
            skill: .writing,
            series: parsed.series ?? (!entityId.isEmpty ? .entity : nil),
            bookNumber: parsed.bookNumber,
            bookLabel: parsed.bookLabel,
            testNumber: parsed.testNumber,
            customTestPrefix: parsed.customTestPrefix,
            mockNumber: parsed.mockNumber,
            isMock: isMock,
            inlineTaskType: parsed.inlineTaskType,
            sectionPart: nil,
            coveredParts: [],
            subtitle: parsed.subtitle,
            sourceEntityId: entityId,
            canonicalTestKey: finalTestKey,
            canonicalUnitKey: canonicalUnitKey,
            canonicalTestTitle: parsed.canonicalTestTitle,
            canonicalBookOrSeriesTitle: parsed.canonicalBookOrSeriesTitle,
            unitDisplayLabel: unitDisplayLabel,
            unitSortOrder: unitSortOrder,
            bookSortOrder: parsed.bookSortOrder
        )
    }

    public static func resolveSpeaking(
        topicTitle: String,
        partScope: String = "",
        coveredParts: Set<Int> = [],
        isMockHint: Bool = false,
        sourceEntityId: String = "",
        sourceUrl: String = "",
        captureFingerprint: String = ""
    ) -> CanonicalTestIdentityResult {
        let normalizedInput = normalizeWidthAndWhitespace(topicTitle)
        let entityId = extractSourceEntityId(
            skill: .speaking, explicitEntityId: sourceEntityId, fingerprint: captureFingerprint, sourceUrl: sourceUrl
        )
        let parsed = parseCoreTestHeader(
            normalizedInput, skill: .speaking, allowWritingTaskStrip: false, compactPartLabel: "Part"
        )

        let structParts = coveredParts.filter { (1...3).contains($0) }
        let scopeParts = parseSpeakingScopeSlots(partScope: partScope)
        let titleParts = parseSpeakingTitleSlots(normalizedTitle: parsed.expandedTitle)

        let resolvedParts: Set<Int>
        if !structParts.isEmpty {
            // Structural turns are ground truth; preserve Koolearn's native part2_3 combined scope when turns are within Part 2/3.
            if scopeParts == [2, 3], structParts.isSubset(of: [2, 3]) {
                resolvedParts = [2, 3]
            } else {
                resolvedParts = structParts
            }
        } else if let sp = scopeParts, !sp.isEmpty {
            resolvedParts = sp
        } else if let tp = titleParts, !tp.isEmpty {
            resolvedParts = tp
        } else if isMockHint {
            resolvedParts = [1, 2, 3]
        } else {
            resolvedParts = []
        }

        let isFullMock = resolvedParts == [1, 2, 3]
        let (canonicalUnitKey, unitDisplayLabel, unitSortOrder): (String, String, Int) = {
            if isFullMock {
                return ("mock", mockDisplayLabel, 0)
            }
            switch resolvedParts.sorted() {
            case [1]:
                let unitKey: String
                if !entityId.isEmpty {
                    unitKey = "part1:entity:\(entityId)"
                } else if let sub = parsed.subtitle, !sub.isEmpty {
                    unitKey = "part1:topic:\(normalizedTopicSlug(sub))"
                } else if parsed.canonicalTestTitle == nil, !normalizedInput.isEmpty,
                          !genericSpeakingNames.contains(normalizedInput.lowercased())
                {
                    unitKey = "part1:topic:\(normalizedTopicSlug(normalizedInput))"
                } else {
                    unitKey = "part1"
                }
                return (unitKey, "Part 1", 10)
            case [1, 2]:
                return ("part1_2", "Part 1 & 2", 12)
            case [1, 3]:
                return ("part1_3", "Part 1 & 3", 13)
            case [2]:
                return ("part2", "Part 2", 20)
            case [2, 3]:
                return ("part2_3", "Part 2 & 3", 23)
            case [3]:
                return ("part3", "Part 3", 30)
            default:
                return (entityId.isEmpty ? "" : "entity:\(entityId)", "", Int.max)
            }
        }()

        let finalTestKey: String
        let finalSeries: CanonicalTestSeries?
        if !parsed.canonicalTestKey.isEmpty {
            finalTestKey = parsed.canonicalTestKey
            finalSeries = parsed.series
        } else if !entityId.isEmpty {
            finalTestKey = "koolearn:speaking:entity:\(entityId)"
            finalSeries = .seasonal
        } else {
            let cleanTopic = stripSpeakingScopeTokens(normalizedInput)
            if !cleanTopic.isEmpty && !genericSpeakingNames.contains(cleanTopic.lowercased()) {
                finalTestKey = "seasonal:speaking:\(normalizedTopicSlug(cleanTopic))"
                finalSeries = .seasonal
            } else {
                finalTestKey = ""
                finalSeries = nil
            }
        }

        return CanonicalTestIdentityResult(
            skill: .speaking,
            series: finalSeries,
            bookNumber: parsed.bookNumber,
            bookLabel: parsed.bookLabel,
            testNumber: parsed.testNumber,
            customTestPrefix: parsed.customTestPrefix,
            mockNumber: parsed.mockNumber,
            isMock: isFullMock,
            inlineTaskType: nil,
            sectionPart: resolvedParts.count == 1 ? resolvedParts.first : nil,
            coveredParts: resolvedParts,
            subtitle: parsed.subtitle,
            sourceEntityId: entityId,
            canonicalTestKey: finalTestKey,
            canonicalUnitKey: canonicalUnitKey,
            canonicalTestTitle: parsed.canonicalTestTitle,
            canonicalBookOrSeriesTitle: parsed.canonicalBookOrSeriesTitle,
            unitDisplayLabel: unitDisplayLabel,
            unitSortOrder: unitSortOrder,
            bookSortOrder: parsed.bookSortOrder
        )
    }

    public static func parseTestHeader(
        from raw: String, skill: Skill? = nil, allowWritingTaskStrip: Bool = false
    ) -> CanonicalTestIdentityResult {
        switch skill {
        case .listening?: return resolveObjective(testName: raw, skill: .listening)
        case .reading?: return resolveObjective(testName: raw, skill: .reading)
        case .writing?: return resolveWriting(testName: raw, taskType: .task2)
        case .speaking?: return resolveSpeaking(topicTitle: raw)
        case nil:
            let norm = normalizeWidthAndWhitespace(raw)
            let p = parseCoreTestHeader(norm, skill: nil, allowWritingTaskStrip: allowWritingTaskStrip, compactPartLabel: "Part")
            return CanonicalTestIdentityResult(
                skill: nil, series: p.series, bookNumber: p.bookNumber, bookLabel: p.bookLabel,
                testNumber: p.testNumber, customTestPrefix: p.customTestPrefix, mockNumber: p.mockNumber,
                isMock: p.hasMockMarker || p.hasExplicitFullRange, inlineTaskType: p.inlineTaskType,
                sectionPart: p.sectionPart, coveredParts: p.parsedParts, subtitle: p.subtitle, sourceEntityId: "",
                canonicalTestKey: p.canonicalTestKey, canonicalUnitKey: "",
                canonicalTestTitle: p.canonicalTestTitle, canonicalBookOrSeriesTitle: p.canonicalBookOrSeriesTitle,
                unitDisplayLabel: "", unitSortOrder: Int.max, bookSortOrder: p.bookSortOrder
            )
        }
    }

    public static func normalizedCrossSkillTestKey(_ rawKey: String) -> String? {
        let key = rawKey.trimmed.lowercased()
        guard !key.isEmpty else { return nil }
        guard let parsed = parseCrossSkillTestKeySortOrder(key) else { return nil }
        return parsed.normalizedKey
    }

    public static func isCrossSkillTestKey(_ rawKey: String) -> Bool {
        normalizedCrossSkillTestKey(rawKey) != nil
    }

    public static func areCrossSkillTestKeysOrdered(_ lhs: String, _ rhs: String) -> Bool {
        let lKey = lhs.trimmed.lowercased()
        let rKey = rhs.trimmed.lowercased()
        guard lKey != rKey else { return false }
        let l = parseCrossSkillTestKeySortOrder(lKey)
        let r = parseCrossSkillTestKeySortOrder(rKey)
        switch (l, r) {
        case let (lv?, rv?):
            if lv.seriesRank != rv.seriesRank { return lv.seriesRank < rv.seriesRank }
            if lv.seriesName != rv.seriesName { return lv.seriesName < rv.seriesName }
            if lv.primaryNumber != rv.primaryNumber { return lv.primaryNumber < rv.primaryNumber }
            if lv.subKindRank != rv.subKindRank { return lv.subKindRank < rv.subKindRank }
            if lv.secondaryNumber != rv.secondaryNumber { return lv.secondaryNumber < rv.secondaryNumber }
            return lv.normalizedKey < rv.normalizedKey
        case (_?, nil):
            return true
        case (nil, _?):
            return false
        case (nil, nil):
            return lKey < rKey
        }
    }

    private struct CrossSkillTestKeySortOrder {
        let seriesRank: Int
        let seriesName: String
        let primaryNumber: Int
        let subKindRank: Int
        let secondaryNumber: Int
        let normalizedKey: String
    }

    private static func parseNonNegativeASCIIInt(_ slice: Substring) -> Int? {
        guard !slice.isEmpty, slice.allSatisfy({ $0.isASCII && $0.isNumber }) else { return nil }
        return Int(slice)
    }

    private static func parseCrossSkillTestKeySortOrder(_ key: String) -> CrossSkillTestKeySortOrder? {
        guard !key.isEmpty else { return nil }
        let parts = key.split(separator: ":", omittingEmptySubsequences: false)
        if key.hasPrefix("cambridge:") {
            guard parts.count == 4,
                  let book = parseNonNegativeASCIIInt(parts[1]), book > 0,
                  let number = parseNonNegativeASCIIInt(parts[3])
            else { return nil }
            let subKindRank: Int
            if parts[2] == "test" { subKindRank = 0 }
            else if parts[2] == "mock" { subKindRank = 1 }
            else { return nil }
            return CrossSkillTestKeySortOrder(
                seriesRank: 0, seriesName: "cambridge", primaryNumber: book,
                subKindRank: subKindRank, secondaryNumber: number, normalizedKey: key
            )
        }
        if key.hasPrefix("custom:") {
            guard parts.count >= 4,
                  parts[parts.count - 2] == "test",
                  let number = parseNonNegativeASCIIInt(parts[parts.count - 1])
            else { return nil }
            let series = parts[1..<(parts.count - 2)].joined(separator: ":").trimmed
            guard !series.isEmpty else { return nil }
            return CrossSkillTestKeySortOrder(
                seriesRank: 1, seriesName: series, primaryNumber: 0,
                subKindRank: 0, secondaryNumber: number, normalizedKey: key
            )
        }
        if key.hasPrefix("mock:") {
            guard parts.count >= 3,
                  let number = parseNonNegativeASCIIInt(parts[parts.count - 1])
            else { return nil }
            let series = parts[1..<(parts.count - 1)].joined(separator: ":").trimmed
            guard !series.isEmpty else { return nil }
            return CrossSkillTestKeySortOrder(
                seriesRank: 2, seriesName: series, primaryNumber: 0,
                subKindRank: 1, secondaryNumber: number, normalizedKey: key
            )
        }
        return nil
    }

    public static func normalizedTopicSlug(_ raw: String) -> String {
        let collapsed = normalizeWidthAndWhitespace(raw).lowercased()
        guard !collapsed.isEmpty else { return "" }
        var out = ""
        out.reserveCapacity(min(collapsed.count, 48))
        var prevDash = false
        for scalar in collapsed.unicodeScalars {
            let v = scalar.value
            let isKeep = (v >= 0x30 && v <= 0x39)
                || (v >= 0x61 && v <= 0x7A)
                || (v >= 0x4E00 && v <= 0x9FFF)
            if isKeep {
                out.append(Character(scalar))
                prevDash = false
            } else if !out.isEmpty && !prevDash {
                out.append("-")
                prevDash = true
            }
        }
        while out.hasSuffix("-") { out.removeLast() }
        if out.isEmpty { return DataDomainUtil.fnv1a64Hex(collapsed) }
        if out.count > 40 {
            let prefix = String(out.prefix(24))
            let hash = String(DataDomainUtil.fnv1a64Hex(collapsed).prefix(10))
            return "\(prefix)-\(hash)"
        }
        return out
    }

    public static func speakingPartLabel(for partScope: String, coveredParts: Set<Int> = []) -> String? {
        let resolved = !coveredParts.isEmpty ? coveredParts.filter { (1...3).contains($0) } : (parseSpeakingScopeSlots(partScope: partScope) ?? [])
        switch resolved.sorted() {
        case [1, 2, 3]: return mockDisplayLabel
        case [1]: return "Part 1"
        case [1, 2]: return "Part 1 & 2"
        case [1, 3]: return "Part 1 & 3"
        case [2]: return "Part 2"
        case [2, 3]: return "Part 2 & 3"
        case [3]: return "Part 3"
        default: return nil
        }
    }

    public static func stripWritingTaskAndLabels(_ raw: String) -> String {
        var working = normalizeWidthAndWhitespace(raw)
        for _ in 0..<3 {
            let before = working
            for rx in [leadingOrTrailingWritingLabelsRegex, leadingOrTrailingWritingWordRegex] {
                working = DataDomainUtil.collapseWhitespace(DataDomainUtil.replaceMatches(rx, in: working, with: ""))
            }
            working = working.trimmingCharacters(in: edgeSepTrimSet)
            if working == before { break }
        }
        return working
    }

    // MARK: - Core Parser Internals

    private struct CoreParsedHeader {
        var expandedTitle: String = ""
        var series: CanonicalTestSeries? = nil
        var bookNumber: Int? = nil
        var bookLabel: String? = nil
        var testNumber: Int? = nil
        var customTestPrefix: String? = nil
        var mockNumber: Int? = nil
        var inlineTaskType: WritingTaskType? = nil
        var sectionPart: Int? = nil
        var parsedParts: Set<Int> = []
        var hasExplicitFullRange: Bool = false
        var hasMockMarker: Bool = false
        var subtitle: String? = nil
        var canonicalTestKey: String = ""
        var canonicalTestTitle: String? = nil
        var canonicalBookOrSeriesTitle: String? = nil
        var bookSortOrder: Int = 4500
        var hasTestLevel: Bool { testNumber != nil || mockNumber != nil }
    }

    private static func normalizeWidthAndWhitespace(_ raw: String) -> String {
        var normalized = ""
        var needsWidthMap = false
        for scalar in raw.unicodeScalars {
            let v = scalar.value
            if (v >= 0xFF10 && v <= 0xFF19) || (v >= 0xFF21 && v <= 0xFF3A) || (v >= 0xFF41 && v <= 0xFF5A) || v == 0x3000 {
                needsWidthMap = true
                break
            }
        }
        if needsWidthMap {
            normalized.reserveCapacity(raw.count)
            for scalar in raw.unicodeScalars {
                let v = scalar.value
                if v == 0x3000 {
                    normalized.append(" ")
                } else if (v >= 0xFF10 && v <= 0xFF19) || (v >= 0xFF21 && v <= 0xFF3A) || (v >= 0xFF41 && v <= 0xFF5A) {
                    normalized.append(Character(UnicodeScalar(v - 0xFEE0)!))
                } else {
                    normalized.append(Character(scalar))
                }
            }
        } else {
            normalized = raw
        }
        return DataDomainUtil.collapseWhitespace(normalized)
    }

    private static func expandCompactCambridgeCodes(_ text: String, compactPartLabel: String, skill: Skill?) -> (expanded: String, inlineTask: WritingTaskType?, part: Int?) {
        guard DataDomainUtil.hasDigitAfterC(text) else { return (text, nil, nil) }
        let matches = DataDomainUtil.matches(compactCambridgeRegex, in: text)
        guard !matches.isEmpty else { return (text, nil, nil) }
        var result = text
        var foundTask: WritingTaskType? = nil
        var foundPart: Int? = nil
        for m in matches.reversed() {
            guard let wholeR = Range(m.range(at: 0), in: result),
                  let bookNum = DataDomainUtil.capture(m, 1, in: result).flatMap(Int.init),
                  let testNum = DataDomainUtil.capture(m, 2, in: result).flatMap(Int.init),
                  (1...99).contains(bookNum), (1...99).contains(testNum)
            else { continue }
            var repl = "剑\(bookNum) Test \(testNum)"
            if let t = DataDomainUtil.capture(m, 3, in: result) {
                repl += " Task \(t)"
                foundTask = (t == "1") ? .task1 : .task2
            } else if let p = DataDomainUtil.capture(m, 4, in: result), let pInt = Int(p) {
                let validMax = (skill == .reading || skill == .speaking) ? 3 : 4
                if (1...validMax).contains(pInt) {
                    repl += " \(compactPartLabel) \(pInt)"
                    foundPart = pInt
                }
            }
            result.replaceSubrange(wholeR, with: repl)
        }
        return (DataDomainUtil.collapseWhitespace(result), foundTask, foundPart)
    }

    private static func parseCoreTestHeader(
        _ normalized: String, skill: Skill?, allowWritingTaskStrip: Bool, compactPartLabel: String
    ) -> CoreParsedHeader {
        var out = CoreParsedHeader()
        guard !normalized.isEmpty else { return out }

        let expanded = expandCompactCambridgeCodes(normalized, compactPartLabel: compactPartLabel, skill: skill)
        let working = expanded.expanded
        out.expandedTitle = working
        out.inlineTaskType = expanded.inlineTask
        if let p = expanded.part { out.sectionPart = p; out.parsedParts.insert(p) }

        var spanEndAfterIdentity: String.Index? = nil

        // 1. Extract Cambridge book number (long synonyms first, then guarded short C\d)
        var bookStartIndex: String.Index? = nil
        var bookEndIndex: String.Index? = nil
        if let m = DataDomainUtil.firstMatch(cambridgeBookLongRegex, in: working),
           let numStr = DataDomainUtil.capture(m, 1, in: working), let b = Int(numStr), (1...99).contains(b),
           let r = Range(m.range(at: 0), in: working)
        {
            out.bookNumber = b
            out.bookLabel = "剑\(b)"
            out.series = .cambridge
            bookStartIndex = r.lowerBound
            bookEndIndex = r.upperBound
            spanEndAfterIdentity = r.upperBound
        } else if let m = DataDomainUtil.firstMatch(cambridgeShortCBookRegex, in: working),
                  let numStr = DataDomainUtil.capture(m, 1, in: working), let b = Int(numStr), (1...99).contains(b),
                  let r = Range(m.range(at: 0), in: working)
        {
            // Guard CEFR C1/C2: only accept book 1 or 2 via bare 'C' if followed by a clear test/section token
            let suffix = String(working[r.upperBound...])
            let hasPairedTestOrPart = DataDomainUtil.firstMatch(
                DataDomainUtil.cachedRegex(#"(?i)^[\s\-_]*(?:test|t\d|part|passage|section|set|paper|模考|模拟|第\s*\d+\s*套|套题)"#),
                in: suffix
            ) != nil
            if b >= 3 || hasPairedTestOrPart {
                out.bookNumber = b
                out.bookLabel = "剑\(b)"
                out.series = .cambridge
                bookStartIndex = r.lowerBound
                bookEndIndex = r.upperBound
                spanEndAfterIdentity = r.upperBound
            }
        }

        // 2. Check Cambridge short `剑16 T1` immediately following book (before writing task regex grabs T1!)
        var testMatchedRange: Range<String.Index>? = nil
        if let bEnd = bookEndIndex {
            let afterBook = String(working[bEnd...])
            if let m = DataDomainUtil.firstMatch(explicitTestRegex, in: afterBook),
               let tNum = (1...3).compactMap({ DataDomainUtil.capture(m, $0, in: afterBook).flatMap(Int.init) }).first,
               let r = Range(m.range(at: 0), in: afterBook)
            {
                out.testNumber = tNum
                let startOff = afterBook.distance(from: afterBook.startIndex, to: r.lowerBound)
                let endOff = afterBook.distance(from: afterBook.startIndex, to: r.upperBound)
                let ws = working.index(bEnd, offsetBy: startOff)
                let we = working.index(bEnd, offsetBy: endOff)
                testMatchedRange = ws..<we
                spanEndAfterIdentity = we
            } else if let m = DataDomainUtil.firstMatch(cambridgeShortTestTRegex, in: afterBook),
                      let tNum = DataDomainUtil.capture(m, 1, in: afterBook).flatMap(Int.init),
                      let r = Range(m.range(at: 0), in: afterBook)
            {
                // `剑16 T1` means Test 1 (never Writing Task 1!)
                out.testNumber = tNum
                let endOff = afterBook.distance(from: afterBook.startIndex, to: r.upperBound)
                let we = working.index(bEnd, offsetBy: endOff)
                testMatchedRange = bEnd..<we
                spanEndAfterIdentity = we
            } else if let m = DataDomainUtil.firstMatch(mockOrSimNumberRegex, in: afterBook),
                      let mNum = DataDomainUtil.capture(m, 1, in: afterBook).flatMap(Int.init),
                      let r = Range(m.range(at: 0), in: afterBook)
            {
                // e.g. `剑18 模考1` -> cambridge:18:mock:1
                out.mockNumber = mNum
                out.hasMockMarker = true
                let endOff = afterBook.distance(from: afterBook.startIndex, to: r.upperBound)
                let we = working.index(bEnd, offsetBy: endOff)
                testMatchedRange = bEnd..<we
                spanEndAfterIdentity = we
            }
        } else {
            // Non-Cambridge: look for explicit Test/Set/Paper/Exam/第N套/套题N or series-qualified 模考N/模拟N
            if let m = DataDomainUtil.firstMatch(explicitTestRegex, in: working),
               let tNum = (1...3).compactMap({ DataDomainUtil.capture(m, $0, in: working).flatMap(Int.init) }).first,
               let r = Range(m.range(at: 0), in: working)
            {
                let rawPrefix = String(working[..<r.lowerBound])
                let cleanPrefix = normalizeCustomSeriesPrefix(rawPrefix, allowWritingTaskStrip: allowWritingTaskStrip)
                if !cleanPrefix.isEmpty {
                    out.testNumber = tNum
                    out.customTestPrefix = cleanPrefix
                    out.series = (cleanPrefix == "真经") ? .zhenjing : .custom
                    out.bookLabel = cleanPrefix
                    testMatchedRange = r
                    spanEndAfterIdentity = r.upperBound
                }
            } else if let m = DataDomainUtil.firstMatch(mockOrSimNumberRegex, in: working),
                      let mNum = DataDomainUtil.capture(m, 1, in: working).flatMap(Int.init),
                      let r = Range(m.range(at: 0), in: working)
            {
                // Require a NON-EMPTY series qualifier before 模考 N / 模拟 N / Mock N
                let rawPrefix = String(working[..<r.lowerBound])
                let cleanQualifier = normalizeCustomSeriesPrefix(rawPrefix, allowWritingTaskStrip: allowWritingTaskStrip)
                if !cleanQualifier.isEmpty {
                    out.mockNumber = mNum
                    out.hasMockMarker = true
                    let mockSeriesDisplay = cleanQualifier.hasSuffix("模考") ? cleanQualifier : "\(cleanQualifier)模考"
                    out.customTestPrefix = mockSeriesDisplay
                    out.series = (cleanQualifier == "真经") ? .zhenjing : .mock
                    out.bookLabel = mockSeriesDisplay
                    testMatchedRange = r
                    spanEndAfterIdentity = r.upperBound
                }
            } else if working.contains("真经") {
                out.bookLabel = "真经"
                out.series = .zhenjing
            }
        }

        // Check generic mock tags anywhere in title (e.g. `整套模考`, `完整模考`, `全套`)
        if working.contains("整套模考") || working.contains("完整模考") || working.contains("全套") {
            out.hasMockMarker = true
        }

        // 3. Extract inline writing task (after test/book span first, then leading prefix before Cambridge book e.g. `Task 2 剑16`)
        if out.inlineTaskType == nil {
            func extractTask(in slice: String) -> WritingTaskType? {
                guard !slice.isEmpty, let m = DataDomainUtil.firstMatch(writingTaskTokenRegex, in: slice) else { return nil }
                if let n = DataDomainUtil.capture(m, 1, in: slice) ?? DataDomainUtil.capture(m, 2, in: slice) {
                    return (n == "1") ? .task1 : .task2
                }
                if m.range(at: 3).location != NSNotFound { return .task1 }
                if m.range(at: 4).location != NSNotFound { return .task2 }
                return nil
            }
            let taskSearchStart = testMatchedRange?.upperBound ?? bookEndIndex ?? working.startIndex
            out.inlineTaskType = extractTask(in: String(working[taskSearchStart...]))
            if out.inlineTaskType == nil, let bStart = bookStartIndex, bStart > working.startIndex {
                out.inlineTaskType = extractTask(in: String(working[..<bStart]))
            }
            if out.inlineTaskType == nil, out.bookNumber == nil {
                out.inlineTaskType = extractTask(in: working)
            }
        }

        // 4. Extract objective part range or single part + trailing subtitle
        var spanEndAfterUnit = spanEndAfterIdentity
        let partSearchStart = spanEndAfterIdentity ?? working.startIndex
        let tail = String(working[partSearchStart...])
        if skill == .listening || skill == .reading || skill == nil {
            let validMax = (skill == .reading) ? 3 : 4
            if let rm = DataDomainUtil.firstMatch(objectivePartRangeRegex, in: tail),
               let a = DataDomainUtil.capture(rm, 1, in: tail).flatMap(Int.init),
               let b = DataDomainUtil.capture(rm, 2, in: tail).flatMap(Int.init),
               a >= 1, b >= a, b <= validMax,
               let r = Range(rm.range(at: 0), in: tail)
            {
                for p in a...b { out.parsedParts.insert(p) }
                if (a == 1 && b == validMax) { out.hasExplicitFullRange = true }
                out.sectionPart = nil
                let off = tail.distance(from: tail.startIndex, to: r.upperBound)
                spanEndAfterUnit = working.index(partSearchStart, offsetBy: off)
            } else if out.sectionPart == nil {
                let singleRx: NSRegularExpression? = switch skill {
                case .reading?: readingSinglePassageRegex
                case .listening?: listeningSinglePartRegex
                default: anyObjectiveSinglePartRegex
                }
                if let sm = DataDomainUtil.firstMatch(singleRx, in: tail),
                   let p = extractPartInt(from: sm, in: tail, validRange: 1...validMax),
                   let r = Range(sm.range(at: 0), in: tail)
                {
                    out.sectionPart = p
                    out.parsedParts.insert(p)
                    let off = tail.distance(from: tail.startIndex, to: r.upperBound)
                    spanEndAfterUnit = working.index(partSearchStart, offsetBy: off)
                }
            } else if let p = out.sectionPart {
                // Compact code expanded e.g. `剑16 Test 1 Part 1 ...` — advance span past unit label
                let unitRx: NSRegularExpression? = switch skill {
                case .reading?: readingSinglePassageRegex
                case .listening?: listeningSinglePartRegex
                default: anyObjectiveSinglePartRegex
                }
                if let sm = DataDomainUtil.firstMatch(unitRx, in: tail), let r = Range(sm.range(at: 0), in: tail) {
                    let off = tail.distance(from: tail.startIndex, to: r.upperBound)
                    spanEndAfterUnit = working.index(partSearchStart, offsetBy: off)
                }
                out.parsedParts.insert(p)
            }
        } else if skill == .speaking {
            // Advance spanEndAfterUnit past speaking part token so trailing subtitle is captured cleanly!
            var matchedUnitEnd: String.Index? = nil
            for (rx, slots) in speakingMultiPartRules {
                if let m = DataDomainUtil.firstMatch(rx, in: tail), let r = Range(m.range(at: 0), in: tail) {
                    out.parsedParts = slots
                    let off = tail.distance(from: tail.startIndex, to: r.upperBound)
                    matchedUnitEnd = working.index(partSearchStart, offsetBy: off)
                    break
                }
            }
            if matchedUnitEnd == nil,
               let m = DataDomainUtil.firstMatch(speakingSinglePartRegex, in: tail),
               let p = (1...2).compactMap({ DataDomainUtil.capture(m, $0, in: tail).flatMap(Int.init) }).first,
               (1...3).contains(p),
               let r = Range(m.range(at: 0), in: tail)
            {
                out.sectionPart = p
                out.parsedParts = [p]
                let off = tail.distance(from: tail.startIndex, to: r.upperBound)
                matchedUnitEnd = working.index(partSearchStart, offsetBy: off)
            }
            if let endIdx = matchedUnitEnd { spanEndAfterUnit = endIdx }
        }

        // 5. Extract preserved trailing subtitle (e.g. `一起工作/学习的人`, `发型`, passage title)
        if let subStart = spanEndAfterUnit, subStart < working.endIndex {
            let rawSub = String(working[subStart...])
            let cleanedSub = cleanTrailingSubtitle(rawSub)
            if !cleanedSub.isEmpty { out.subtitle = cleanedSub }
        }

        // 6. Build canonicalTestKey, canonicalTestTitle, canonicalBookOrSeriesTitle, bookSortOrder
        if let b = out.bookNumber {
            out.bookSortOrder = 1000 - b
            out.canonicalBookOrSeriesTitle = "剑\(b)"
            if let t = out.testNumber {
                out.canonicalTestKey = "cambridge:\(b):test:\(t)"
                out.canonicalTestTitle = "剑\(b) Test \(t)"
            } else if let m = out.mockNumber {
                out.canonicalTestKey = "cambridge:\(b):mock:\(m)"
                out.canonicalTestTitle = "剑\(b) 模考 \(m)"
            }
        } else if let prefix = out.customTestPrefix, !prefix.isEmpty {
            let normPrefixKey = prefix.lowercased()
            if let t = out.testNumber {
                out.canonicalTestKey = "custom:\(normPrefixKey):test:\(t)"
                out.canonicalTestTitle = "\(prefix) Test \(t)"
                out.canonicalBookOrSeriesTitle = prefix
                out.bookSortOrder = (prefix == "真经") ? 2000 : 4000
            } else if let m = out.mockNumber {
                out.canonicalTestKey = "mock:\(normPrefixKey):\(m)"
                out.canonicalTestTitle = "\(prefix) \(m)"
                out.canonicalBookOrSeriesTitle = prefix
                out.bookSortOrder = (prefix == "真经" || prefix == "真经模考") ? 2000 : 3000
            }
        } else if let label = out.bookLabel, !label.isEmpty {
            out.canonicalBookOrSeriesTitle = label
            out.bookSortOrder = (label == "真经") ? 2000 : 4500
        }

        return out
    }

    private static func normalizeCustomSeriesPrefix(_ raw: String, allowWritingTaskStrip: Bool) -> String {
        var s = normalizeWidthAndWhitespace(raw)
        if allowWritingTaskStrip { s = stripWritingTaskAndLabels(s) }
        s = DataDomainUtil.replaceMatches(trailingSkillAndMockTagRegex, in: s, with: " ")
        s = DataDomainUtil.collapseWhitespace(s).trimmingCharacters(in: separatorTrimSet)
        guard !s.isEmpty else { return "" }
        // Reject generic-only prefixes that carry no series identity
        let lower = s.lowercased()
        let bareGeneric: Set<String> = [
            "ielts", "雅思", "阅读", "听力", "写作", "口语",
            "reading", "listening", "writing", "speaking",
            "practice", "练习", "套题", "真题", "模考", "模拟", "mock", "test", "exam", "paper", "set",
        ]
        if bareGeneric.contains(lower) { return "" }
        if DataDomainUtil.firstMatch(zhenjingPrefixRegex, in: s) != nil { return "真经" }
        guard s.unicodeScalars.contains(where: {
            CharacterSet.alphanumerics.contains($0) || (0x4E00...0x9FFF).contains($0.value)
        }) else { return "" }
        return s
    }

    private static func cleanTrailingSubtitle(_ raw: String) -> String {
        var s = DataDomainUtil.collapseWhitespace(raw)
        s = DataDomainUtil.replaceMatches(trailingSkillAndMockTagRegex, in: s, with: " ")
        s = DataDomainUtil.collapseWhitespace(s).trimmingCharacters(in: edgeSepTrimSet)
        if s.hasPrefix("·") { s = String(s.dropFirst()).trimmed }
        let lower = s.lowercased()
        let ignoreSubs: Set<String> = [
            "", "全套", "模考", "整套模考", "完整模考", "听力", "阅读", "写作", "口语",
            "listening", "reading", "writing", "speaking", "task 1", "task 2", "小作文", "大作文",
        ]
        return ignoreSubs.contains(lower) ? "" : s
    }

    private static func extractPartInt(
        from match: NSTextCheckingResult, in text: String, validRange: ClosedRange<Int>
    ) -> Int? {
        for idx in 1..<match.numberOfRanges {
            guard let tok = DataDomainUtil.capture(match, idx, in: text, trimmed: true), !tok.isEmpty else { continue }
            if let num = cnNumeralMap[tok] ?? Int(tok), validRange.contains(num) { return num }
        }
        return nil
    }

    private static func parseSpeakingScopeSlots(partScope: String) -> Set<Int>? {
        let trimmed = partScope.trimmed
        guard !trimmed.isEmpty else { return nil }
        let compact = trimmed.lowercased().replacingOccurrences(of: " ", with: "")
        if let hit = speakingScopeSlotsMap[compact] { return hit }
        return parseSpeakingTitleSlots(normalizedTitle: trimmed)
    }

    private static func parseSpeakingTitleSlots(normalizedTitle: String) -> Set<Int>? {
        guard !normalizedTitle.isEmpty else { return nil }
        for (rx, slots) in speakingMultiPartRules where DataDomainUtil.firstMatch(rx, in: normalizedTitle) != nil {
            return slots
        }
        if let m = DataDomainUtil.firstMatch(speakingSinglePartRegex, in: normalizedTitle),
           let p = (1...2).compactMap({ DataDomainUtil.capture(m, $0, in: normalizedTitle).flatMap(Int.init) }).first,
           (1...3).contains(p)
        { return [p] }
        return nil
    }

    private static func stripSpeakingScopeTokens(_ text: String) -> String {
        var working = text
        for (rx, _) in speakingMultiPartRules {
            working = DataDomainUtil.replaceMatches(rx, in: working, with: " ")
        }
        working = DataDomainUtil.replaceMatches(speakingSinglePartRegex, in: working, with: " ")
        working = DataDomainUtil.replaceMatches(trailingSkillAndMockTagRegex, in: working, with: " ")
        return DataDomainUtil.collapseWhitespace(working).trimmingCharacters(in: edgeSepTrimSet)
    }

    private static func validEntityToken(_ raw: String?) -> String? {
        guard let raw else { return nil }
        var s = raw.trimmed.lowercased()
        while s.hasSuffix("/") { s.removeLast() }
        for suffix in [".html.json", ".html", ".json"] where s.hasSuffix(suffix) {
            s.removeLast(suffix.count)
            break
        }
        s = s.trimmed
        guard !s.isEmpty, !nonEntityTokens.contains(s) else { return nil }
        if DataDomainUtil.firstMatch(hashEntityFallbackRegex, in: s) != nil { return nil }
        return s
    }
}
