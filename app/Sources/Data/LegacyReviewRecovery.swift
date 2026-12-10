import Foundation

public struct OfficialExplanationSections: Hashable, Sendable {
    public internal(set) var fallbackParagraphLabel: String? = nil
}

public struct NoteStemLine: Codable, Hashable, Sendable {
    public enum Kind: String, Codable, Hashable, Sendable { case heading, bullet, paragraph }
    public let kind: Kind
    public let text: String
}

public struct RecoveredQuestionGroupBundle: Hashable, Sendable {
    public let groups: [QuestionGroup]
    public let groupIndexByQNum: [Int: Int]
    public let refinedTypeByQNum: [Int: String]
    public let cleanStemByQNum: [Int: String]
    public let optionsByQNum: [Int: [QuestionOption]]

    public init(
        groups: [QuestionGroup] = [], groupIndexByQNum: [Int: Int] = [:], refinedTypeByQNum: [Int: String] = [:],
        cleanStemByQNum: [Int: String] = [:], optionsByQNum: [Int: [QuestionOption]] = [:]
    ) {
        self.groups = groups
        self.groupIndexByQNum = groupIndexByQNum
        self.refinedTypeByQNum = refinedTypeByQNum
        self.cleanStemByQNum = cleanStemByQNum
        self.optionsByQNum = optionsByQNum
    }

    public func group(for qNum: Int) -> QuestionGroup? {
        guard let idx = groupIndexByQNum[qNum] else { return nil }
        if idx >= 0 && idx < groups.count && groups[idx].groupIndex == idx { return groups[idx] }
        return groups.first { $0.groupIndex == idx }
    }
}

public enum LegacyReviewRecovery {
    private static func makeKeyRegexes(_ keys: [String], ci: Bool) -> [(key: String, regex: NSRegularExpression?)] {
        let opts: NSRegularExpression.Options = ci ? [.caseInsensitive] : []
        return keys.map { key in
            let pat = "(?:^|\\s)(\(NSRegularExpression.escapedPattern(for: key)))\\s+(?=[A-Za-z0-9\"'“‘(])"
            return (key, DataDomainUtil.rx(pat, opts))
        }
    }
    private static let romanKeyRegexes = makeKeyRegexes(
        ["i", "ii", "iii", "iv", "v", "vi", "vii", "viii", "ix", "x", "xi", "xii", "xiii", "xiv", "xv"], ci: true
    )
    private static let letterKeyRegexes = makeKeyRegexes(
        ["A", "B", "C", "D", "E", "F", "G", "H", "I", "J", "K", "L", "M", "N"], ci: false
    )
    private static let questionRangeRegex = DataDomainUtil.rx(
        #"(?:^|\b)Questions?\s+(\d+)\s*(?:[-–—]|\band\b)\s*(\d+)\b"#, [.caseInsensitive]
    )
    private static let officialExplanationMarkerRegexes: [(key: String, regex: NSRegularExpression?)] = [
        ("keywords", DataDomainUtil.rx(#"定位词\s*[：:]"#)),
        ("location", DataDomainUtil.rx(#"文中对应点\s*[：:]"#)),
        ("reasoning", DataDomainUtil.rx(#"解题思路\s*[：:]"#)),
    ]
    private static let chineseLetterParaRegex = DataDomainUtil.rx(#"(?<![A-Za-z])([A-Z])\s*段"#)
    private static let englishLetterParaRegex = DataDomainUtil.rx(#"\b(?:Paragraph|Section)\s+([A-Z])\b"#, [.caseInsensitive])
    private static let chineseNumberParaRegex = DataDomainUtil.rx(#"第\s*([一二三四五六七八九十\d]+)\s*(?:自然)?段"#)
    private static let englishNumberParaRegex = DataDomainUtil.rx(#"\bParagraph\s+(\d{1,2})\b"#, [.caseInsensitive])
    private static let headingListBannerRegex = DataDomainUtil.rx(#"\bList\s+of\s+Headings\b(?:\s*[:：])?"#, [.caseInsensitive])
    private static let headingFollowedByRomanIRegex = DataDomainUtil.rx(#"^i\s+(?=[A-Za-z0-9"'“‘(])"#)
    private static let matchingListTitleRegex = DataDomainUtil.rx(#"List\s+of\s+[A-Za-z][A-Za-z\s]{1,28}?(?=\s+A\s+)"#, [.caseInsensitive])
    private static let rubricTerminatorRegexes: [NSRegularExpression] = [
        #"NOT\s+GIVEN\s+if\s+there\s+is\s+no\s+information\s+on\s+this"#,
        #"NOT\s+GIVEN\s+if\s+it\s+is\s+impossible\s+to\s+say[^.?!]*(?:\.|$)"#,
        #"NB\s+You\s+may\s+use\s+any\s+letter\s+more\s+than\s+once\.?"#,
        #"next\s+to\s+Questions?\s+\d+\s*(?:[-–—]|\band\b)\s*\d+\s*\.?"#,
        #"Choose\s+(?:TWO|THREE)\s+letters\s*,\s*[A-Z]\s*[-–—]\s*[A-Z]\s*\.?"#,
        #"on\s+your\s+answer\s+sheet\.?"#, #"for\s+each\s+answer\.?"#,
    ].compactMap { DataDomainUtil.rx($0, [.caseInsensitive]) }
    private static let trailingLetterPoolRegex = DataDomainUtil.rx(
        #"(?:^|[\.\?\!\s])(A\s+[A-Za-z][A-Za-z'\-]*(?:\s+[A-Za-z'\-]+){0,6}\s+B\s+[A-Za-z])"#
    )
    private static let letterAStartRegex = DataDomainUtil.rx(#"(?:^|\s)(A)\s+(?=[A-Za-z0-9"'“‘(])"#)
    private static let trailingBoxHeadingRegex = DataDomainUtil.rx(#"^(.*[a-z])\s+([A-Z][a-z]+(?:\s+[A-Za-z][a-z]+){0,2})$"#)
    private static let fallbackMCQOptionsRegex = DataDomainUtil.rx(
        #"选项\s*([A-E])\s*[：:]\s*([A-Za-z][^（\(\n。]*?)(?=\s*(?:[\.\．]\s*[（\(]|选项\s*[A-E]\s*[：:]|$))"#
    )
    private static let sentenceEndBoundaryRegex = DataDomainUtil.rx(#"([.!?])(["'”’)]?)\s+"#)
    private static let parenSplitHeadingRegex = DataDomainUtil.rx(#"\)\s+(?=[A-Z])"#)
    private static let flattenedNoteRowRegexes: [NSRegularExpression] = [
        #"([£￡$€]\s*\d+(?:[.,]\d+)?)\s+(?=[A-Z])"#,
        #"(\b\d{1,2}(?::\d{2})?\s*(?:[Aa]\.?[Mm]\.?|[Pp]\.?[Mm]\.?))\s+(?=[A-Z])"#,
    ].compactMap { DataDomainUtil.rx($0) }
    private static let trailingUnderscoresRegex = DataDomainUtil.rx(#"\s*_{2,}\s*$"#)
    private static let readingPassageSectionLabelRegex = DataDomainUtil.rx(
        #"^(?:reading\s+)?passage\s*\d+\s*[:.\-–—]?$"#, [.caseInsensitive]
    )
    private static let internalSentenceBreakRegex = DataDomainUtil.rx(#"[a-z]{2,}[.!?]["'”’)]?\s+[A-Z"'“‘]"#)
    private static let labelColonRegex = DataDomainUtil.rx(#"^[A-Z][A-Za-z0-9\s'\-–—()]{1,40}:\s+\S"#)
    private static let numberedBlankRegex = DataDomainUtil.rx(#"\b\d+\s*_{2,}"#)

    private static let knownBoxHeadings: Set<String> = DataDomainUtil.wordSet("""
        pictures paintings statements comments features items places buildings exhibits events topics projects courses stages activities
        facilities locations rooms sections characters films books people areas sites departments services workshops responsibilities tasks
        roles steps methods proposals suggestions decisions changes problems solutions reasons opinions aspects
        """).union(["research areas", "parts of the project", "list of items"])
    private static let boxHeadingPrepositions = DataDomainUtil.wordSet("in of at from by for with about near on to into around across")
    private static let optionEdgeTrimSet = CharacterSet(charactersIn: ".． ")
    private static let snippetEdgeTrimSet = CharacterSet(charactersIn: " ·•-–—:;")
    private static let closingQuoteTrimSet = CharacterSet(charactersIn: "\"'“”‘’)]")
    private static let openingQuoteBracketTrimSet = CharacterSet(charactersIn: "\"'“‘([")
    private static let openingQuoteParenTrimSet = CharacterSet(charactersIn: "\"'“‘(")
    private static let colonTrimSet = CharacterSet(charactersIn: ":")
    private static let trailingLeadInPhrases: Set<String> = ["for example:", "for instance:", "such as:", "including:", "e.g.:", "e.g."]
    private static let sentenceEndAbbreviationWords = DataDomainUtil.wordSet(
        "dr mr mrs ms prof st vs etc e.g i.e fig no vol approx a.m p.m u.s u.k"
    )
    private static let standaloneNoteSectionHeadings = DataDomainUtil.wordSet("""
        location activities activity cost costs price prices fee fees schedule timetable timing dates date time venue address contact
        background history origin origins overview introduction summary notes details features benefits advantages disadvantages problems
        solutions causes effects results findings conclusions conclusion recommendations equipment facilities requirements materials
        methods process design structure construction function purpose development impact influence relevance future criticism research
        evidence examples types uses applications challenges risks safety training staff funding budget transport accommodation programme
        program itinerary booking tickets rules tips advice aims objectives goals principles stages phases
        """)
    private static let noteTitleEndingNouns = DataDomainUtil.wordSet("""
        workshops workshop course courses club centre center museum programme program festival exhibition library project report notes
        summary plan guide tour trip visit conference survey study research school academy camp class classes sessions session scheme
        service services society association organisation organization
        """)
    private static let noteSentenceStarters = DataDomainUtil.wordSet("""
        the a an this these that those there it they we you he she in on at for by from with during before after since until when while
        although though however despite unlike because if many most some all both each every few several one two three first second
        finally people scientists researchers archaeologists experts workers students visitors patients children humans animals plants
        modern early ancient today recently originally initially eventually historically according plenty building creating using making
        taking staff managers guests members participants organisers organizers
        """)
    private static let noteHeadingNonEndingWords = DataDomainUtil.wordSet("""
        a an the of in on at to for by with from into onto about over under between among through without against during before after
        since until unless around across behind beside beneath beyond near upon within toward towards via and or but nor so yet as than
        that which who whom whose where when while if because although though whether is are was were be been being am do does did done
        has have had will would shall should can could may might must not no i me my mine you your yours he him his she her hers it its
        we us our ours they them their theirs this these those such both each every either neither many much more most some any few
        several all other another own same very visited observed studied founded built created made found used called named saw met told
        asked gave took sent showed described discovered invented wrote read bought sold owned kept held led ran won lost started began
        continued finished stopped tried wanted needed liked loved hated feared hoped expected believed thought knew understood remembered
        forgot learned taught helped allowed caused prevented enabled forced required included contained involved affected influenced
        changed improved increased reduced decreased produced provided offered developed designed organised organized managed controlled
        monitored compared examined investigated explored identified noticed recognised recognized considered regarded viewed treated
        referred pointed turned moved came went arrived returned remained stayed lived worked played spoke talked discussed argued
        claimed stated reported explained suggested proposed recommended warned advised encouraged persuaded convinced became visit observe
        study build create make find use call see meet tell ask give take send show describe discover write include contain involve affect
        influence produce provide offer develop design manage control monitor compare examine investigate ancient modern early late old
        new northern southern eastern western central upper lower greater inner outer royal national international public private local
        global famous popular original former current previous next first second third last final main major minor big small large great
        good bad best worst high low long short young special certain specific particular different similar various whole entire british
        french english egyptian roman greek chinese japanese american european asian african australian canadian german spanish italian
        scottish irish artist king queen prince princess emperor president minister professor doctor scientist researcher economist
        psychologist archaeologist egyptologist historian architect engineer designer writer author poet painter composer director founder
        leader manager expert specialist physiologist biologist chemist physicist philosopher inventor explorer photographer journalist
        reporter teacher student worker builder merchant trader farmer soldier general captain judge lawyer politician mayor governor duke
        lord lady sir saint colleague partner company firm city town village country nation state province region island river lake
        mountain ocean sea word term name concept theory
        """)

    @inline(__always) private static func trim(_ s: Substring) -> String { DataDomainUtil.trimWS(String(s)) }
    @inline(__always) private static func trim(_ s: String) -> String { DataDomainUtil.trimWS(s) }
    @inline(__always) private static func collapse(_ s: String) -> String { DataDomainUtil.collapseWhitespace(s) }
    @inline(__always) private static func trimSP(_ s: Substring) -> String { s.trimmingCharacters(in: .whitespaces) }

    private static func splitFirst(_ regex: NSRegularExpression?, in text: String, keepMatchRight: Bool = true) -> (String, String)? {
        guard let m = DataDomainUtil.firstMatch(regex, in: text), let r = Range(m.range, in: text) else { return nil }
        return (trim(text[..<r.lowerBound]), trim(text[(keepMatchRight ? r.lowerBound : r.upperBound)...]))
    }

    // MARK: - Public Entry Points

    public static func recoverGroups(
        for items: [QuestionItem], existingMaterials: [PracticeMaterial] = []
    ) -> RecoveredQuestionGroupBundle {
        guard !items.isEmpty else { return RecoveredQuestionGroupBundle() }
        let sortedItems = zip(items, items.dropFirst()).allSatisfy({ $0.qNum <= $1.qNum }) ? items : items.sorted { $0.qNum < $1.qNum }

        var storedGroupsByPart: [Int: [QuestionGroup]] = [:]
        for m in existingMaterials where !m.questionGroups.isEmpty {
            storedGroupsByPart[m.part] = m.questionGroups.sorted { $0.groupIndex < $1.groupIndex }
        }
        var itemsByPart: [Int: [QuestionItem]] = [:]
        for item in sortedItems { itemsByPart[item.part, default: []].append(item) }

        var state = RecoveryState(capacity: sortedItems.count)
        for part in itemsByPart.keys.sorted() {
            guard let partItems = itemsByPart[part], !partItems.isEmpty else { continue }
            guard let storedGroups = storedGroupsByPart[part], !storedGroups.isEmpty else {
                recoverPartItemsFromText(partItems, into: &state)
                continue
            }
            let storedIndices = Set(storedGroups.map(\.groupIndex))
            var assignedQNums = Set<Int>()
            for stored in storedGroups {
                let groupItems = partItems.filter { item in
                    guard !assignedQNums.contains(item.qNum) else { return false }
                    if let gIdx = item.groupIndex, storedIndices.contains(gIdx) { return gIdx == stored.groupIndex }
                    return stored.qStart > 0 && stored.qEnd >= stored.qStart && (stored.qStart...stored.qEnd).contains(item.qNum)
                }
                guard !groupItems.isEmpty else { continue }
                let sharesPrompt = sharesNormalizedPrompt(groupItems, lead: collapse(groupItems[0].questionText))
                let resolvedType = inferRefinedQuestionType(
                    rawType: stored.questionType.isEmpty ? groupItems[0].questionType : stored.questionType,
                    questionText: "\(stored.instruction) \(stored.sharedStem) \(groupItems[0].questionText)",
                    options: stored.options, answerCount: sharesPrompt ? groupItems.count : 1
                )
                state.recordGroup(
                    QuestionGroup(
                        groupIndex: state.nextGroupIndex,
                        qStart: stored.qStart > 0 ? stored.qStart : groupItems[0].qNum,
                        qEnd: stored.qEnd > 0 ? stored.qEnd : (groupItems.last?.qNum ?? 0),
                        questionType: resolvedType, instruction: stored.instruction, sharedStem: stored.sharedStem,
                        options: stored.options, allowReuse: stored.allowReuse,
                        imageUrls: stored.imageUrls, imageLocalPaths: stored.imageLocalPaths
                    ),
                    items: groupItems, specificStems: [:]
                )
                assignedQNums.formUnion(groupItems.map(\.qNum))
            }
            let remaining = partItems.filter { !assignedQNums.contains($0.qNum) }
            if !remaining.isEmpty { recoverPartItemsFromText(remaining, into: &state) }
        }
        return RecoveredQuestionGroupBundle(
            groups: state.groups, groupIndexByQNum: state.groupIndexByQNum,
            refinedTypeByQNum: state.refinedTypeByQNum, cleanStemByQNum: state.cleanStemByQNum,
            optionsByQNum: state.optionsByQNum
        )
    }

    private static func inferRefinedQuestionType(
        rawType: String, questionText: String, options: [QuestionOption] = [], answerCount: Int = 1
    ) -> String {
        let raw = canonicalizeBaseType(rawType)
        let low = collapse(questionText).lowercased()
        let keywordRules: [(String, [String])] = [
            ("tfng", [
                "true if the statement agrees", "yes if the statement agrees",
                "yes if the statements agree", "do the following statements agree",
            ]),
            ("heading", [
                "list of headings", "choose the correct heading",
                "correct heading for each paragraph", "correct heading for each section",
            ]),
            ("multi_mcq", [
                "choose two letters", "choose three letters", "choose two of the following",
                "which two of the following", "which three of the following",
            ]),
            ("map", ["label the map", "label the plan", "label the diagram"]),
            ("matching", [
                "match each ", "list of people", "list of researchers", "list of findings", "answers from the box",
                "which paragraph contains the following information", "which section contains the following information",
                "complete each sentence with the correct ending",
            ]),
            ("mcq", ["choose the correct letter"]),
            ("short_answer", ["answer the questions below"]),
            ("gap_fill", [
                "complete the notes", "complete the table", "complete the sentences",
                "complete the flow-chart", "complete the summary", "one word only", "no more than",
            ]),
        ]
        for (kind, phrases) in keywordRules {
            let special = (kind == "multi_mcq" && raw == "mcq" && answerCount >= 2)
                || (kind == "matching" && low.contains("from the box")
                    && (low.contains("next to questions") || low.contains("write the correct letter")))
            if raw == kind || special || phrases.contains(where: low.contains) { return kind }
            if kind == "multi_mcq" && (raw == "summary_word_bank"
                || (low.contains("summary") && (low.contains("list of words") || low.contains("from the box")))
                || (low.contains("complete the summary") && low.contains("write the correct letter")))
            { return "summary_word_bank" }
        }
        return !raw.isEmpty ? raw : (options.isEmpty ? "" : (answerCount >= 2 ? "multi_mcq" : "mcq"))
    }

    public static func parseOfficialExplanation(_ raw: String) -> OfficialExplanationSections {
        guard let trimmed = DataDomainUtil.nonEmpty(raw) else { return OfficialExplanationSections() }
        var hits: [(key: String, range: Range<String.Index>)] = []
        if trimmed.contains("定位词") || trimmed.contains("文中对应点") || trimmed.contains("解题思路") {
            for spec in officialExplanationMarkerRegexes {
                if let m = DataDomainUtil.firstMatch(spec.regex, in: trimmed), let r = Range(m.range, in: trimmed) {
                    hits.append((spec.key, r))
                }
            }
            hits.sort { $0.range.lowerBound < $1.range.lowerBound }
        }
        var loc = ""
        var rsn = hits.isEmpty ? trimmed : ""
        for (idx, hit) in hits.enumerated() {
            let end = (idx + 1 < hits.count) ? hits[idx + 1].range.lowerBound : trimmed.endIndex
            let val = trim(trimmed[hit.range.upperBound..<end])
            if hit.key == "location" { loc = val } else if hit.key == "reasoning" { rsn = val }
        }
        return OfficialExplanationSections(
            fallbackParagraphLabel: extractFallbackParagraphLabel(from: loc) ?? extractFallbackParagraphLabel(from: rsn)
        )
    }

    public static func extractFallbackParagraphLabel(from text: String) -> String? {
        guard let trimmed = DataDomainUtil.nonEmpty(text), trimmed != "无" else { return nil }
        let hasCN = trimmed.contains("段")
        let hasEN = trimmed.range(of: "paragraph", options: [.caseInsensitive, .literal]) != nil
            || trimmed.range(of: "section", options: [.caseInsensitive, .literal]) != nil
        guard hasCN || hasEN else { return nil }
        if hasCN, let c = DataDomainUtil.firstCapture(chineseLetterParaRegex, in: trimmed) { return c }
        if hasEN, let c = DataDomainUtil.firstCapture(englishLetterParaRegex, in: trimmed) { return c.uppercased() }
        if hasCN, let c = DataDomainUtil.firstCapture(chineseNumberParaRegex, in: trimmed),
           let n = parseChineseOrArabicParagraphNumber(c)
        { return String(n) }
        if hasEN, let c = DataDomainUtil.firstCapture(englishNumberParaRegex, in: trimmed),
           let n = Int(c), (1...30).contains(n)
        { return String(n) }
        return nil
    }

    public static func normalizeAnswerDisplay(_ raw: String) -> String {
        guard let trimmed = DataDomainUtil.nonEmpty(raw) else { return "" }
        if !trimmed.utf8.contains(0x3B) && !trimmed.contains("；") {
            let c = collapse(trimmed)
            return c.isEmpty ? trimmed : c
        }
        let parts = trimmed.split(whereSeparator: { $0 == ";" || $0 == "；" }).map { collapse(String($0)) }.filter { !$0.isEmpty }
        guard !parts.isEmpty else { return trimmed }

        var order: [String] = []
        var preferred: [String: String] = [:]
        for part in parts {
            let lower = part.lowercased()
            if let ex = preferred[lower] {
                let up = part.uppercased()
                let prefer = (part.count == 1 && part == up && ex != ex.uppercased())
                    || (["TRUE", "FALSE", "NOT GIVEN", "YES", "NO"].contains(up) && part == up && ex != up)
                if prefer { preferred[lower] = part }
            } else {
                order.append(lower)
                preferred[lower] = part
            }
        }
        return order.compactMap { preferred[$0] }.joined(separator: " / ")
    }

    public static func normalizeReadingMaterial(_ material: PracticeMaterial) -> PracticeMaterial {
        func clone(_ title: String, _ subtitle: String, _ blocks: [ContentBlock]) -> PracticeMaterial {
            PracticeMaterial(
                id: material.id, logId: material.logId, part: material.part, title: title, subtitle: subtitle,
                contentBlocks: blocks, questionGroups: material.questionGroups, audioUrl: material.audioUrl,
                audioLocalPath: material.audioLocalPath, audioDurationSec: material.audioDurationSec,
                createdAt: material.createdAt, updatedAt: material.updatedAt
            )
        }
        func rekey(_ b: ContentBlock, id: String, label: String, text: String? = nil) -> ContentBlock {
            ContentBlock(id: id, label: label, text: text ?? b.text, speaker: b.speaker, startSec: b.startSec, endSec: b.endSec)
        }
        func stripLabels(_ blocks: inout [ContentBlock]) {
            while let first = blocks.first, !isLetteredParagraphBlock(first) {
                let t = collapse(first.text)
                if t.isEmpty || isSectionLabel(t) { blocks.removeFirst() } else { break }
            }
        }

        var (title, subtitle) = (collapse(material.title), collapse(material.subtitle))
        if isSectionLabel(title) { title = "" }
        if isSectionLabel(subtitle) { subtitle = "" }
        if title.isEmpty && !subtitle.isEmpty {
            title = subtitle
            subtitle = ""
        }
        guard !material.contentBlocks.isEmpty else { return clone(title, subtitle, []) }

        func popLeadingCandidate(_ accept: (String, ContentBlock) -> Bool) -> String? {
            guard working.count >= 2, let first = working.first, !isLetteredParagraphBlock(first) else { return nil }
            let text = collapse(first.text)
            guard hasRealReadingBodyBlocks(Array(working.dropFirst()), comparedToLength: text.count),
                  accept(text, working[1])
            else { return nil }
            working.removeFirst()
            return text
        }

        var working: [ContentBlock] = []
        var inLeading = true
        for block in material.contentBlocks {
            if inLeading && !isLetteredParagraphBlock(block) {
                let rawLines = DataDomainUtil.normalizeLineEndings(block.text)
                    .components(separatedBy: "\n").map(collapse).filter { !$0.isEmpty }
                guard !rawLines.isEmpty else { continue }
                let firstIsHeader = isSectionLabel(rawLines[0]) || isReadingHeaderCandidate(rawLines[0], maxLen: 140, maxWords: 22)
                if rawLines.count >= 2 && firstIsHeader {
                    working.append(contentsOf: rawLines.map { rekey(block, id: "", label: "", text: $0) })
                    continue
                }
                if !firstIsHeader { inLeading = false }
            } else { inLeading = false }
            working.append(block)
        }

        stripLabels(&working)
        if !title.isEmpty {
            _ = popLeadingCandidate { text, _ in text.caseInsensitiveCompare(title) == .orderedSame }
        } else if let promoted = popLeadingCandidate({ text, _ in isReadingHeaderCandidate(text, maxLen: 140, maxWords: 22) }) {
            title = promoted
        }
        stripLabels(&working)
        if !title.isEmpty && subtitle.isEmpty,
           let sub = popLeadingCandidate({ text, next in
               isReadingHeaderCandidate(text, maxLen: 159, maxWords: 24, relaxedMaxWords: isLetteredParagraphBlock(next) ? 30 : nil)
           })
        { subtitle = sub }

        let finalBlocks: [ContentBlock] = working.contains(where: isLetteredParagraphBlock)
            ? working.map { b in
                let idL = isSingleUppercaseASCII(b.id) ? trim(b.id) : nil
                let lbL = isSingleUppercaseASCII(b.label) ? trim(b.label) : nil
                return (idL ?? lbL).map { rekey(b, id: $0, label: lbL ?? $0) } ?? b
            }
            : working.enumerated().map { rekey($1, id: "p\($0 + 1)", label: "\($0 + 1)") }
        return clone(title, subtitle, finalBlocks)
    }

    private static func appendHeadings(_ raw: String, into result: inout [NoteStemLine]) {
        for h in splitStackedNoteHeadings(raw) { result.append(.init(kind: .heading, text: h)) }
    }

    private static func appendTrailing(_ trailing: String, isParagraph: Bool, into result: inout [NoteStemLine]) {
        if isParagraph { result.append(.init(kind: .paragraph, text: trailing)) }
        else { appendHeadings(trailing, into: &result) }
    }

    public static func formatStructuredNotesStem(_ raw: String) -> [NoteStemLine] {
        let normalized = trim(DataDomainUtil.normalizeLineEndings(raw).replacingOccurrences(of: "\u{00A0}", with: " "))
        guard !normalized.isEmpty else { return [] }
        let physicalLines = normalized.components(separatedBy: "\n").map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
        guard !physicalLines.isEmpty else { return [] }

        let bulletChars: Set<Character> = ["·", "•", "▪", "◦"]
        if physicalLines.count == 1 {
            let single = collapse(physicalLines[0])
            if !single.contains(where: bulletChars.contains) && !hasNumberedBlank(single) && endsWithQMark(single) {
                return [NoteStemLine(kind: .paragraph, text: single)]
            }
        }

        var segments: [(isBullet: Bool, text: String)] = []
        for rawLine in physicalLines {
            var working = rawLine
            var startsWithBullet = false
            if let first = working.first, bulletChars.contains(first) {
                startsWithBullet = true
                working = trimSP(working.dropFirst())
            } else if working.hasPrefix("- ") || working.hasPrefix("– ") || working.hasPrefix("— ") {
                startsWithBullet = true
                working = trimSP(working.dropFirst(2))
            }
            for (idx, piece) in working.split(whereSeparator: bulletChars.contains).enumerated() {
                let cleaned = collapse(String(piece))
                if !cleaned.isEmpty { segments.append((startsWithBullet || idx > 0, cleaned)) }
            }
        }
        guard !segments.isEmpty else { return [NoteStemLine(kind: .paragraph, text: collapse(normalized))] }

        var result: [NoteStemLine] = []
        for (idx, seg) in segments.enumerated() {
            let nextIsBullet = (idx + 1 < segments.count) && segments[idx + 1].isBullet
            if seg.isBullet {
                if nextIsBullet, let split = splitTrailingBeforeBullet(seg.text, sourceIsBullet: true) {
                    result.append(.init(kind: .bullet, text: split.body))
                    appendTrailing(split.trailing, isParagraph: split.trailingIsParagraph, into: &result)
                } else if !nextIsBullet, let post = splitTrailingPostBulletNotes(seg.text) {
                    result.append(.init(kind: .bullet, text: post.bullet))
                    appendStructuredNonBulletSegment(post.tail, nextIsBullet: false, into: &result)
                } else {
                    result.append(.init(kind: .bullet, text: seg.text))
                }
            } else {
                appendStructuredNonBulletSegment(seg.text, nextIsBullet: nextIsBullet, into: &result)
            }
        }

        let blankTokens: (String) -> [String] = { s in
            DataDomainUtil.matches(numberedBlankRegex, in: s).compactMap {
                Range($0.range, in: s).map { collapse(String(s[$0])) }
            }
        }
        if result.isEmpty || blankTokens(normalized) != blankTokens(result.map(\.text).joined(separator: " ")) {
            return [NoteStemLine(kind: .paragraph, text: collapse(normalized))]
        }
        return result
    }

    // MARK: - Internal Group Recovery Pipeline

    private struct RecoveryState {
        var nextGroupIndex = 0
        var groups: [QuestionGroup] = []
        var groupIndexByQNum: [Int: Int] = [:]
        var refinedTypeByQNum: [Int: String] = [:]
        var cleanStemByQNum: [Int: String] = [:]
        var optionsByQNum: [Int: [QuestionOption]] = [:]

        init(capacity: Int) {
            groupIndexByQNum.reserveCapacity(capacity)
            refinedTypeByQNum.reserveCapacity(capacity)
            cleanStemByQNum.reserveCapacity(capacity)
        }

        mutating func recordGroup(_ group: QuestionGroup, items: [QuestionItem], specificStems: [Int: String]) {
            let gIdx = group.groupIndex
            nextGroupIndex = max(nextGroupIndex, gIdx + 1)
            groups.append(group)
            for item in items {
                groupIndexByQNum[item.qNum] = gIdx
                refinedTypeByQNum[item.qNum] = group.questionType
                let stem = specificStems[item.qNum]
                cleanStemByQNum[item.qNum] = (stem?.isEmpty == false)
                    ? (stem ?? "") : LegacyReviewRecovery.extractCleanStem(for: item, groupType: group.questionType)
                let decoded = item.decodedOptions
                if !decoded.isEmpty { optionsByQNum[item.qNum] = decoded }
                else if !group.options.isEmpty { optionsByQNum[item.qNum] = group.options }
            }
        }
    }

    private struct ParsedGroupComponents {
        var instruction: String = ""
        var sharedStem: String = ""
        var options: [QuestionOption] = []
        var stemByQNum: [Int: String] = [:]
    }

    private static func sharesNormalizedPrompt(_ items: [QuestionItem], lead: String) -> Bool {
        items.count >= 2 && !lead.isEmpty && items.allSatisfy { collapse($0.questionText) == lead }
    }

    private static func recoverPartItemsFromText(_ partItems: [QuestionItem], into state: inout RecoveryState) {
        var clusters: [[QuestionItem]] = []
        var activeRangeEnd: Int?
        var prevText = ""
        var prevBaseType = ""
        for item in partItems {
            let text = collapse(item.questionText)
            let range = extractQuestionRange(from: text)
            let baseType = canonicalizeBaseType(item.questionType)
            let join = !clusters.isEmpty && (
                (!text.isEmpty && text == prevText)
                    || (activeRangeEnd.map { item.qNum <= $0 && range == nil && baseType == prevBaseType } ?? false)
            )
            if join {
                clusters[clusters.count - 1].append(item)
                if let r = range { activeRangeEnd = max(activeRangeEnd ?? r.end, r.end) }
            } else {
                clusters.append([item])
                activeRangeEnd = range?.end
            }
            prevText = text
            prevBaseType = baseType
        }

        for cluster in clusters {
            guard let first = cluster.first, let last = cluster.last else { continue }
            let leadText = collapse(first.questionText)
            let normalizedShared = sharesNormalizedPrompt(cluster, lead: leadText)
            let parsedRange = extractQuestionRange(from: leadText)
            let existingOpts = cluster.compactMap { $0.decodedOptions.isEmpty ? nil : $0.decodedOptions }.first ?? []
            let refinedType = inferRefinedQuestionType(
                rawType: first.questionType, questionText: leadText,
                options: existingOpts, answerCount: normalizedShared ? cluster.count : 1
            )
            let parsed = parseGroupComponents(
                leadText: leadText, cluster: cluster, groupType: refinedType, isSharedStemCluster: normalizedShared
            )
            state.recordGroup(
                QuestionGroup(
                    groupIndex: state.nextGroupIndex,
                    qStart: min(parsedRange?.start ?? first.qNum, first.qNum),
                    qEnd: max(parsedRange?.end ?? last.qNum, last.qNum),
                    questionType: refinedType, instruction: parsed.instruction, sharedStem: parsed.sharedStem,
                    options: parsed.options, allowReuse: leadText.lowercased().contains("more than once")
                ),
                items: cluster, specificStems: parsed.stemByQNum
            )
        }
    }

    private static func mapStems(_ cluster: [QuestionItem], _ resolve: (QuestionItem) -> String?) -> [Int: String] {
        cluster.reduce(into: [:]) { acc, item in
            if let s = resolve(item), !s.isEmpty { acc[item.qNum] = s }
        }
    }

    private static func parseGroupComponents(
        leadText: String, cluster: [QuestionItem], groupType: String, isSharedStemCluster: Bool
    ) -> ParsedGroupComponents {
        guard !leadText.isEmpty else { return ParsedGroupComponents() }
        if groupType == "heading" { return parseHeadingGroup(leadText: leadText, cluster: cluster) }
        if groupType == "matching" { return parseMatchingGroup(leadText: leadText, cluster: cluster) }
        let firstQ = cluster.first?.qNum ?? 1
        let (instruction, body) = splitRubricAndBody(leadText, firstQNum: firstQ)
        let nonEmptyBody = body.isEmpty ? leadText : body
        switch groupType {
        case "summary_word_bank":
            var (summaryBody, optionsBlock) = (body, "")
            if let lastBlank = findBlankRange(for: cluster.last?.qNum ?? firstQ, in: body),
               let poolStart = findTrailingLetterPoolStart(in: body, searchingFrom: lastBlank.upperBound)
            {
                summaryBody = trim(body[..<poolStart])
                optionsBlock = trim(body[poolStart...])
            }
            return ParsedGroupComponents(
                instruction: instruction, sharedStem: cleanPunctuationSpacing(summaryBody),
                options: parseSequentialKeyedOptions(from: optionsBlock, keySpecs: letterKeyRegexes, caseSensitive: true),
                stemByQNum: mapStems(cluster) { extractBlankSentenceSnippet(for: $0.qNum, from: summaryBody) }
            )
        case "multi_mcq":
            let prompt = cleanPunctuationSpacing(nonEmptyBody)
            var opts = cluster.compactMap { $0.decodedOptions.isEmpty ? nil : $0.decodedOptions }.first ?? []
            if opts.isEmpty, let exp = cluster.first?.effectiveOfficialExplanation, !exp.isEmpty {
                opts = extractFallbackMCQOptionsFromExplanation(exp)
            }
            return ParsedGroupComponents(
                instruction: instruction, sharedStem: prompt, options: opts,
                stemByQNum: Dictionary(uniqueKeysWithValues: cluster.map { ($0.qNum, prompt) })
            )
        case "gap_fill":
            return ParsedGroupComponents(
                instruction: instruction, sharedStem: cleanPunctuationSpacing(body),
                stemByQNum: mapStems(cluster) { extractBlankSentenceSnippet(for: $0.qNum, from: nonEmptyBody) }
            )
        case "map":
            return ParsedGroupComponents(
                instruction: instruction,
                stemByQNum: extractClusterNumberedStatements(cluster: cluster, source: nonEmptyBody)
            )
        default:
            let stems = mapStems(cluster) { item in
                let src = (item.qNum == cluster.first?.qNum) ? body : collapse(item.questionText)
                return stripLeadingQuestionNumber(src, qNum: item.qNum)
            }
            return ParsedGroupComponents(
                instruction: instruction, sharedStem: isSharedStemCluster ? body : "", stemByQNum: stems
            )
        }
    }

    // MARK: - Group Type Specific Parsers

    private static func parseHeadingGroup(leadText: String, cluster: [QuestionItem]) -> ParsedGroupComponents {
        let firstQ = cluster.first?.qNum ?? 14
        var bannerRange: Range<String.Index>?
        for match in DataDomainUtil.matches(headingListBannerRegex, in: leadText) {
            guard let range = Range(match.range, in: leadText) else { continue }
            let beforeLower = trim(leadText[..<range.lowerBound]).lowercased()
            let afterTrimmed = trim(leadText[range.upperBound...])
            let afterLower = afterTrimmed.lowercased()
            if beforeLower.hasSuffix("the") || beforeLower.hasSuffix("a")
                || afterLower.hasPrefix("below") || afterLower.hasPrefix("above")
            { continue }
            bannerRange = range
            if DataDomainUtil.firstMatch(headingFollowedByRomanIRegex, in: afterTrimmed) != nil { break }
        }
        let (instruction, afterMarker) = bannerRange.map {
            (cleanPunctuationSpacing(String(leadText[..<$0.lowerBound])), trim(leadText[$0.upperBound...]))
        } ?? splitRubricAndBody(leadText, firstQNum: firstQ)
        let itemRx = DataDomainUtil.cachedRegex("(?:^|\\s)\(firstQ)\\s+(?:Paragraph|Section)\\s+[A-Z]", options: [.caseInsensitive])
        let (optionsBlock, itemsBlock) = splitFirst(itemRx, in: afterMarker) ?? (afterMarker, "")
        let src = itemsBlock.isEmpty ? leadText : itemsBlock
        return ParsedGroupComponents(
            instruction: instruction,
            options: parseSequentialKeyedOptions(from: optionsBlock, keySpecs: romanKeyRegexes, caseSensitive: false),
            stemByQNum: mapStems(cluster) { extractParagraphHeadingItemStem(qNum: $0.qNum, from: src) }
        )
    }

    private static func parseMatchingGroup(leadText: String, cluster: [QuestionItem]) -> ParsedGroupComponents {
        let firstQ = cluster.first?.qNum ?? 1
        let firstStmtRegex = DataDomainUtil.cachedRegex("(?:^|\\s)\(firstQ)\\s+(?=[A-Za-z\"'“‘(])")
        var (instruction, optionsBlock, statementsBlock) = ("", "", "")

        if let (rawInstr, afterList) = splitFirst(matchingListTitleRegex, in: leadText, keepMatchRight: false) {
            instruction = cleanPunctuationSpacing(rawInstr)
            (optionsBlock, statementsBlock) = splitFirst(firstStmtRegex, in: afterList) ?? (afterList, "")
        } else {
            let split = splitRubricAndBody(leadText, firstQNum: firstQ)
            instruction = split.instruction
            let body = split.body
            if let (beforeStmts, afterStmts) = splitFirst(firstStmtRegex, in: body),
               let poolStart = findBestLetterPoolStart(in: beforeStmts)
            {
                optionsBlock = trim(beforeStmts[poolStart...])
                statementsBlock = afterStmts
            } else {
                statementsBlock = body
                if let poolStart = findTrailingLetterPoolStart(in: statementsBlock, searchingFrom: statementsBlock.startIndex) {
                    optionsBlock = trim(statementsBlock[poolStart...])
                    statementsBlock = trim(statementsBlock[..<poolStart])
                }
            }
        }

        var options = parseSequentialKeyedOptions(from: optionsBlock, keySpecs: letterKeyRegexes, caseSensitive: true)
        if !options.isEmpty && !statementsBlock.isEmpty { options = trimTrailingItemListHeading(from: options) }
        return ParsedGroupComponents(
            instruction: instruction, options: options,
            stemByQNum: extractClusterNumberedStatements(cluster: cluster, source: statementsBlock.isEmpty ? leadText : statementsBlock)
        )
    }

    private static func extractClusterNumberedStatements(cluster: [QuestionItem], source: String) -> [Int: String] {
        mapStems(cluster) { item in
            guard let stmt = extractNumberedStatement(for: item.qNum, nextQNum: item.qNum + 1, from: source) else { return nil }
            let stripped = stmt.utf8.contains(0x5F) ? DataDomainUtil.replaceMatches(trailingUnderscoresRegex, in: stmt, with: "") : stmt
            return DataDomainUtil.nonEmpty(stripped).map(cleanPunctuationSpacing)
        }
    }

    // MARK: - Low-Level Parsing Utilities

    private static func canonicalizeBaseType(_ raw: String) -> String {
        let lowered = trim(raw).lowercased()
        switch lowered {
        case "": return ""
        case "tfng", "ynng", "true_false_not_given", "yes_no_not_given": return "tfng"
        case "heading", "headings", "list_of_headings": return "heading"
        case "summary_word_bank", "word_bank": return "summary_word_bank"
        case "matching", "match", "choice_filling", "reading_choice_filling",
             "feature_matching", "info_matching", "paragraph_matching": return "matching"
        case "multi_mcq", "multiple_selection", "reading_multi_choice", "listening_multi_choice", "multi_choice": return "multi_mcq"
        case "mcq", "single_choice", "multiple_choice", "reading_single_choice", "listening_single_choice": return "mcq"
        case "gap_fill", "gap_filling", "listening_gap_filling", "reading_gap_filling", "listening_table",
             "fill", "completion", "summary", "sentence_completion", "note_completion", "table_completion", "flowchart": return "gap_fill"
        case "map", "map_labeling", "diagram": return "map"
        case "short_answer": return "short_answer"
        default: return lowered
        }
    }

    private static func extractQuestionRange(from text: String) -> (start: Int, end: Int)? {
        guard text.range(of: "question", options: [.caseInsensitive, .literal]) != nil,
              let m = DataDomainUtil.firstMatch(questionRangeRegex, in: text),
              let start = DataDomainUtil.capture(m, 1, in: text).flatMap(Int.init),
              let end = DataDomainUtil.capture(m, 2, in: text).flatMap(Int.init), end >= start
        else { return nil }
        return (start, end)
    }

    private static func splitRubricAndBody(_ text: String, firstQNum: Int) -> (instruction: String, body: String) {
        let cleaned = collapse(text)
        guard !cleaned.isEmpty else { return ("", "") }
        var bestBoundary: String.Index?
        for regex in rubricTerminatorRegexes {
            if let m = DataDomainUtil.matches(regex, in: cleaned).last, let r = Range(m.range, in: cleaned),
               bestBoundary.map({ r.upperBound > $0 }) ?? true
            { bestBoundary = r.upperBound }
        }
        if let boundary = bestBoundary {
            return (cleanPunctuationSpacing(String(cleaned[..<boundary])), trim(cleaned[boundary...]))
        }
        if cleaned.lowercased().hasPrefix("questions "),
           let (instr, body) = splitFirst(DataDomainUtil.cachedRegex("\\s+\(firstQNum)\\s+(?=[A-Za-z\"'“‘(])"), in: cleaned)
        { return (cleanPunctuationSpacing(instr), body) }
        return ("", cleaned)
    }

    private static func parseSequentialKeyedOptions(
        from block: String, keySpecs: [(key: String, regex: NSRegularExpression?)], caseSensitive: Bool
    ) -> [QuestionOption] {
        let trimmed = collapse(block)
        guard !trimmed.isEmpty else { return [] }
        var anchors: [(key: String, tokenRange: Range<String.Index>)] = []
        var searchStart = trimmed.startIndex
        for spec in keySpecs {
            guard let regex = spec.regex,
                  let match = regex.firstMatch(in: trimmed, range: NSRange(searchStart..<trimmed.endIndex, in: trimmed)),
                  let fullR = Range(match.range, in: trimmed),
                  let matchedKey = DataDomainUtil.capture(match, 1, in: trimmed),
                  matchedKey == (caseSensitive ? spec.key : spec.key.lowercased())
            else { break }
            anchors.append((matchedKey, fullR))
            searchStart = fullR.upperBound
        }
        guard anchors.count >= 2 else { return [] }
        return anchors.indices.compactMap { idx in
            let end = (idx + 1 < anchors.count) ? anchors[idx + 1].tokenRange.lowerBound : trimmed.endIndex
            let value = cleanPunctuationSpacing(String(trimmed[anchors[idx].tokenRange.upperBound..<end]))
            return value.isEmpty ? nil : QuestionOption(key: anchors[idx].key, text: value)
        }
    }

    private static func findTrailingLetterPoolStart(in text: String, searchingFrom start: String.Index) -> String.Index? {
        guard start < text.endIndex, let regex = trailingLetterPoolRegex,
              let match = regex.matches(in: text, range: NSRange(start..<text.endIndex, in: text)).last,
              match.numberOfRanges >= 2, let r = Range(match.range(at: 1), in: text)
        else { return nil }
        return r.lowerBound
    }

    private static func findBestLetterPoolStart(in text: String) -> String.Index? {
        guard !text.isEmpty else { return nil }
        var bestStart: String.Index?
        var bestCount = 1
        for m in DataDomainUtil.matches(letterAStartRegex, in: text) {
            guard m.numberOfRanges >= 2, let r = Range(m.range(at: 1), in: text) else { continue }
            let count = parseSequentialKeyedOptions(
                from: String(text[r.lowerBound...]), keySpecs: letterKeyRegexes, caseSensitive: true
            ).count
            if count > bestCount {
                bestCount = count
                bestStart = r.lowerBound
            }
        }
        return bestStart
    }

    private static func trimTrailingItemListHeading(from options: [QuestionOption]) -> [QuestionOption] {
        guard options.count >= 2, let last = options.last else { return options }
        let text = trim(last.text)
        guard let m = DataDomainUtil.firstMatch(trailingBoxHeadingRegex, in: text),
              let prefix = DataDomainUtil.capture(m, 1, in: text, trimmed: true), !prefix.isEmpty,
              let suffix = DataDomainUtil.capture(m, 2, in: text, trimmed: true)
        else { return options }
        let isKnown = knownBoxHeadings.contains(suffix.lowercased())
        var isStructural = false
        if !isKnown && !suffix.contains(" ") && suffix.count >= 3 && prefix.first?.isLowercase == true {
            let earlierLower = options.dropLast().filter { $0.text.first?.isLowercase == true }.count
            let prevWord = prefix.split(separator: " ").last.map { $0.lowercased() } ?? ""
            isStructural = earlierLower * 2 >= options.dropLast().count && !boxHeadingPrepositions.contains(prevWord)
        }
        guard isKnown || isStructural else { return options }
        var updated = options
        updated[updated.count - 1] = QuestionOption(key: last.key, text: prefix)
        return updated
    }

    private static func extractFallbackMCQOptionsFromExplanation(_ explanation: String) -> [QuestionOption] {
        var seen = Set<String>()
        let options: [QuestionOption] = DataDomainUtil.matches(fallbackMCQOptionsRegex, in: explanation).compactMap { m in
            guard let key = DataDomainUtil.capture(m, 1, in: explanation)?.uppercased(),
                  let rawText = DataDomainUtil.capture(m, 2, in: explanation)
            else { return nil }
            let rawOpt = collapse(rawText).trimmingCharacters(in: optionEdgeTrimSet)
            return (rawOpt.count >= 4 && seen.insert(key).inserted) ? QuestionOption(key: key, text: rawOpt) : nil
        }
        return options.count >= 2 ? options : []
    }

    private static func extractParagraphHeadingItemStem(qNum: Int, from text: String) -> String? {
        let rx = DataDomainUtil.cachedRegex("(?:^|\\b)\(qNum)\\s+((?:Paragraph|Section)\\s+[A-Z])\\b", options: [.caseInsensitive])
        return DataDomainUtil.firstCapture(rx, in: text).map(collapse)
    }

    private static func findBlankRange(for qNum: Int, in text: String) -> Range<String.Index>? {
        DataDomainUtil.firstMatch(DataDomainUtil.cachedRegex("(?:^|\\b)\(qNum)\\s*_{2,}"), in: text).flatMap { Range($0.range, in: text) }
    }

    private static func extractBlankSentenceSnippet(for qNum: Int, from text: String) -> String? {
        guard let blankRange = findBlankRange(for: qNum, in: text) else { return nil }
        @inline(__always) func isBreak(_ c: Character) -> Bool { c == "·" || c == "•" || c == "\n" }
        @inline(__always) func isSent(_ c: Character) -> Bool { c == "." || c == "?" || c == "!" }
        var (startIdx, idx) = (text.startIndex, text.startIndex)
        while idx < blankRange.lowerBound {
            let next = text.index(after: idx)
            if isBreak(text[idx]) { startIdx = next }
            else if isSent(text[idx]) && next < blankRange.lowerBound && text[next] == " " { startIdx = text.index(after: next) }
            idx = next
        }
        var (endIdx, fIdx) = (text.endIndex, blankRange.upperBound)
        while fIdx < text.endIndex {
            let next = text.index(after: fIdx)
            if isBreak(text[fIdx]) {
                endIdx = fIdx
                break
            }
            if isSent(text[fIdx]) && (next == text.endIndex || text[next] == " ") {
                endIdx = next
                break
            }
            fIdx = next
        }
        let cleaned = cleanPunctuationSpacing(String(text[startIdx..<endIdx]).trimmingCharacters(in: snippetEdgeTrimSet))
        return cleaned.isEmpty ? nil : cleaned
    }

    private static func extractNumberedStatement(for qNum: Int, nextQNum: Int, from text: String) -> String? {
        let stmtRx = DataDomainUtil.cachedRegex("(?:^|\\s)\(qNum)\\s+(?=[A-Za-z0-9\"'“‘(])")
        guard let chosen = DataDomainUtil.matches(stmtRx, in: text).last, let matchR = Range(chosen.range, in: text) else { return nil }
        var rem = String(text[matchR.upperBound...])
        if let m = DataDomainUtil.firstMatch(DataDomainUtil.cachedRegex("\\s+\(nextQNum)\\s+(?=[A-Za-z0-9\"'“‘(])"), in: rem),
           let r = Range(m.range, in: rem)
        { rem = String(rem[..<r.lowerBound]) }
        let normalized = cleanPunctuationSpacing(rem)
        return normalized.count >= 3 ? normalized : nil
    }

    private static func stripLeadingQuestionNumber(_ text: String, qNum: Int) -> String {
        let trimmed = collapse(text)
        guard let m = DataDomainUtil.firstMatch(DataDomainUtil.cachedRegex("^\(qNum)\\s+"), in: trimmed),
              let r = Range(m.range, in: trimmed)
        else { return cleanPunctuationSpacing(trimmed) }
        return cleanPunctuationSpacing(String(trimmed[r.upperBound...]))
    }

    private static func extractCleanStem(for item: QuestionItem, groupType: String) -> String {
        let raw = collapse(item.questionText)
        guard !raw.isEmpty else { return "" }
        if groupType == "heading", let para = extractParagraphHeadingItemStem(qNum: item.qNum, from: raw) { return para }
        return extractBlankSentenceSnippet(for: item.qNum, from: raw)
            ?? extractNumberedStatement(for: item.qNum, nextQNum: item.qNum + 1, from: raw)
            ?? stripLeadingQuestionNumber(raw, qNum: item.qNum)
    }

    private static func parseChineseOrArabicParagraphNumber(_ token: String) -> Int? {
        let trimmed = trim(token)
        if let arabic = Int(trimmed), (1...30).contains(arabic) { return arabic }
        if trimmed == "十" { return 10 }
        let digits: [Character: Int] = ["一": 1, "二": 2, "两": 2, "三": 3, "四": 4, "五": 5, "六": 6, "七": 7, "八": 8, "九": 9]
        let chars = Array(trimmed)
        if chars.count == 1 { return digits[chars[0]] }
        if chars.count == 2 && chars[0] == "十" { return digits[chars[1]].map { 10 + $0 } }
        if chars.count == 2 && chars[1] == "十" { return digits[chars[0]].map { $0 * 10 } }
        if chars.count == 3 && chars[1] == "十", let t = digits[chars[0]], let o = digits[chars[2]] { return t * 10 + o }
        return nil
    }

    // MARK: - Reading Material & Structured Notes Helpers

    private static func isSectionLabel(_ text: String) -> Bool {
        let t = collapse(text)
        return !t.isEmpty && DataDomainUtil.firstMatch(readingPassageSectionLabelRegex, in: t) != nil
    }
    private static func isSingleUppercaseASCII(_ text: String) -> Bool {
        let t = trim(text)
        return t.count == 1 && (t.first.map { $0.isASCII && $0.isLetter && $0.isUppercase } ?? false)
    }
    private static func isLetteredParagraphBlock(_ block: ContentBlock) -> Bool {
        isSingleUppercaseASCII(block.id) || isSingleUppercaseASCII(block.label)
    }
    private static func trailingPunct(_ text: String) -> Character? {
        trim(text).trimmingCharacters(in: closingQuoteTrimSet).last
    }
    private static func endsWithPeriodOrBang(_ text: String) -> Bool {
        let p = trailingPunct(text)
        return p == "." || p == "!"
    }
    private static func endsWithQMark(_ text: String) -> Bool { trailingPunct(text) == "?" }
    private static func endsWithSentencePunct(_ text: String) -> Bool {
        let p = trailingPunct(text)
        return p == "." || p == "!" || p == "?"
    }
    private static func hasSentBreak(_ text: String) -> Bool { DataDomainUtil.firstMatch(internalSentenceBreakRegex, in: text) != nil }
    private static func hasNumberedBlank(_ text: String) -> Bool {
        text.utf8.contains(0x5F) && DataDomainUtil.firstMatch(numberedBlankRegex, in: text) != nil
    }
    private static func hasMidColon(_ text: String) -> Bool {
        text.firstIndex(of: ":").map { text.index(after: $0) < text.endIndex } ?? false
    }
    private static func isUpperStart(_ w: String) -> Bool { w.first.map { $0.isLetter && $0.isUppercase } ?? false }
    private static func isQuoteUpperStart(_ s: String) -> Bool { isUpperStart(s.trimmingCharacters(in: openingQuoteParenTrimSet)) }
    private static func isQuoteLowerStart(_ w: String) -> Bool {
        w.trimmingCharacters(in: openingQuoteParenTrimSet).first.map { $0.isLetter && $0.isLowercase } ?? false
    }
    private static func cleanAlphaLower(_ w: String) -> String { w.trimmingCharacters(in: .punctuationCharacters).lowercased() }

    private static func isReadingHeaderCandidate(_ text: String, maxLen: Int, maxWords: Int, relaxedMaxWords: Int? = nil) -> Bool {
        let t = collapse(text)
        guard (4...maxLen).contains(t.count), !isSectionLabel(t) else { return false }
        let wc = t.split(whereSeparator: \.isWhitespace).count
        guard wc > 0 else { return false }
        if let relaxed = relaxedMaxWords { return wc < relaxed }
        return wc < maxWords && !hasSentBreak(t) && !endsWithPeriodOrBang(t) && (!endsWithQMark(t) || wc <= 12)
    }

    private static func hasRealReadingBodyBlocks(_ blocks: [ContentBlock], comparedToLength headingLength: Int) -> Bool {
        !blocks.isEmpty && (blocks.contains(where: isLetteredParagraphBlock) || blocks.contains {
            let t = collapse($0.text)
            return t.count > max(headingLength, 60) || endsWithPeriodOrBang(t) || hasSentBreak(t)
        })
    }

    private static func appendStructuredNonBulletSegment(_ rawText: String, nextIsBullet: Bool, into result: inout [NoteStemLine]) {
        let text = collapse(rawText)
        guard !text.isEmpty else { return }
        if nextIsBullet, let split = splitTrailingBeforeBullet(text, sourceIsBullet: false) {
            appendStructuredNonBulletSegment(split.body, nextIsBullet: false, into: &result)
            appendTrailing(split.trailing, isParagraph: split.trailingIsParagraph, into: &result)
            return
        }
        if isPureNoteHeadingBlock(text) {
            appendHeadings(text, into: &result)
            return
        }
        let rows = flattenedNoteRowRegexes.reduce([text]) { acc, rx in
            splitOnRegexMatches(acc, regex: rx) { m, s in m.numberOfRanges >= 2 ? Range(m.range(at: 1), in: s)?.upperBound : nil }
        }
        for row in rows {
            if isPureNoteHeadingBlock(row) {
                appendHeadings(row, into: &result)
            } else if let lead = splitLeadingHeadingFromProse(row) {
                appendHeadings(lead.heading, into: &result)
                result.append(.init(kind: .paragraph, text: lead.body))
            } else {
                result.append(.init(kind: .paragraph, text: row))
            }
        }
    }

    private static func isPureNoteHeadingBlock(_ text: String) -> Bool {
        let t = collapse(text)
        return !t.isEmpty && t.count <= 120 && isQuoteUpperStart(t) && !hasNumberedBlank(t)
            && !endsWithSentencePunct(t) && !hasSentBreak(t)
            && !trailingLeadInPhrases.contains(t.lowercased()) && !hasMidColon(t)
    }

    private static func findSentenceEndBoundaries(in text: String) -> [Range<String.Index>] {
        DataDomainUtil.matches(sentenceEndBoundaryRegex, in: text).compactMap { m in
            guard let fullR = Range(m.range, in: text), let punctR = Range(m.range(at: 1), in: text) else { return nil }
            if text[punctR] == "." {
                let prevClean = (text[..<punctR.lowerBound].split(whereSeparator: \.isWhitespace).last.map(String.init) ?? "")
                    .trimmingCharacters(in: openingQuoteBracketTrimSet)
                if sentenceEndAbbreviationWords.contains(prevClean.lowercased()) { return nil }
                if prevClean.count == 1, let ch = prevClean.first, ch.isUppercase && ch.isLetter { return nil }
            }
            return fullR
        }
    }

    private static func splitTrailingBeforeBullet(
        _ text: String, sourceIsBullet: Bool
    ) -> (body: String, trailing: String, trailingIsParagraph: Bool)? {
        let boundaries = findSentenceEndBoundaries(in: text)
        guard let lastB = boundaries.last else { return nil }
        let (head, tail) = (trimSP(text[..<lastB.upperBound]), trimSP(text[lastB.upperBound...]))
        guard !head.isEmpty, !tail.isEmpty, !hasNumberedBlank(tail) else { return nil }
        if trailingLeadInPhrases.contains(tail.lowercased()) {
            guard sourceIsBullet, boundaries.count >= 2 else { return nil }
            let prevB = boundaries[boundaries.count - 2]
            let (earlier, combined) = (trimSP(text[..<prevB.upperBound]), trimSP(text[prevB.upperBound...]))
            guard !earlier.isEmpty, !hasNumberedBlank(combined), combined.count <= 110 else { return nil }
            return (earlier, combined, true)
        }
        guard tail.count <= 90, !endsWithSentencePunct(tail), isQuoteUpperStart(tail),
              (1...12).contains(tail.split(whereSeparator: \.isWhitespace).count), !hasMidColon(tail)
        else { return nil }
        return (head, tail, false)
    }

    private static func splitTrailingPostBulletNotes(_ text: String) -> (bullet: String, tail: String)? {
        for b in findSentenceEndBoundaries(in: text) {
            let (bullet, tail) = (trimSP(text[..<b.upperBound]), trimSP(text[b.upperBound...]))
            if !bullet.isEmpty, !tail.isEmpty, DataDomainUtil.firstMatch(labelColonRegex, in: tail) != nil { return (bullet, tail) }
        }
        return nil
    }

    private static func splitOnRegexMatches(
        _ rows: [String], regex: NSRegularExpression?, leftEnd: (NSTextCheckingResult, String) -> String.Index?
    ) -> [String] {
        guard let regex else { return rows }
        var out: [String] = []
        for row in rows {
            let matches = DataDomainUtil.matches(regex, in: row)
            guard !matches.isEmpty else {
                out.append(row)
                continue
            }
            var cursor = row.startIndex
            for m in matches {
                guard let fullR = Range(m.range, in: row), let end = leftEnd(m, row) else { continue }
                let left = trimSP(row[cursor..<end])
                if !left.isEmpty { out.append(left) }
                cursor = fullR.upperBound
            }
            let rest = trimSP(row[cursor...])
            if !rest.isEmpty { out.append(rest) }
        }
        return out
    }

    private static func splitStackedNoteHeadings(_ rawHeading: String) -> [String] {
        let trimmed = collapse(rawHeading)
        guard !trimmed.isEmpty else { return [] }
        let pieces = splitOnRegexMatches([trimmed], regex: parenSplitHeadingRegex) { m, s in
            Range(m.range, in: s).map { s.index(after: $0.lowerBound) }
        }
        var out: [String] = []
        for piece in pieces {
            let tokens = tokenizeWordsWithRanges(in: piece)
            if tokens.count >= 4,
               let k = (1..<(tokens.count - 1)).first(where: {
                   isUpperStart(tokens[$0].text) && noteTitleEndingNouns.contains(cleanAlphaLower(tokens[$0].text))
                       && isUpperStart(tokens[$0 + 1].text)
               }).map({ $0 + 1 })
            {
                let (left, right) = (trimSP(piece[..<tokens[k].range.lowerBound]), trimSP(piece[tokens[k].range.lowerBound...]))
                if !left.isEmpty && !right.isEmpty {
                    out.append(contentsOf: [left, right])
                    continue
                }
            }
            out.append(piece)
        }
        return out
    }

    private static func tokenizeWordsWithRanges(in text: String) -> [(text: String, range: Range<String.Index>)] {
        text.split(whereSeparator: \.isWhitespace).map { (String($0), $0.startIndex..<$0.endIndex) }
    }

    private static func splitLeadingHeadingFromProse(_ text: String) -> (heading: String, body: String)? {
        let tokens = tokenizeWordsWithRanges(in: text)
        guard tokens.count >= 3 else { return nil }
        var maxBoundary = text.endIndex
        if let m = DataDomainUtil.firstMatch(numberedBlankRegex, in: text), let r = Range(m.range, in: text) {
            maxBoundary = min(maxBoundary, r.lowerBound)
        }
        if let sent = findSentenceEndBoundaries(in: text).first { maxBoundary = min(maxBoundary, sent.lowerBound) }

        if tokens[1].range.lowerBound <= maxBoundary {
            let (w0, w1) = (tokens[0].text, tokens[1].text)
            let body = trimSP(text[tokens[1].range.lowerBound...])
            if !body.isEmpty && isUpperStart(w0) && isUpperStart(w1) {
                if standaloneNoteSectionHeadings.contains(w0.trimmingCharacters(in: colonTrimSet).lowercased()),
                   !endsWithSentencePunct(w0)
                { return (w0, body) }
                let w0c = cleanAlphaLower(w0)
                if w0c.count >= 3 && w0c == cleanAlphaLower(w1) { return (w0, body) }
            }
        }

        let maxK = min(12, tokens.count - 2)
        guard maxK >= 1 else { return nil }
        let forbidden: Set<Character> = [",", ";", ":", ".", "!", "?"]

        func candidateSplit(at k: Int, minHeadingLen: Int, minBodyWords: Int) -> (heading: String, body: String)? {
            guard tokens[k].range.lowerBound <= maxBoundary else { return nil }
            let heading = trimSP(text[..<tokens[k].range.lowerBound])
            guard (minHeadingLen...80).contains(heading.count), !heading.contains(where: forbidden.contains),
                  isUpperStart(tokens[k].text), !noteHeadingNonEndingWords.contains(cleanAlphaLower(tokens[k - 1].text))
            else { return nil }
            let body = trimSP(text[tokens[k].range.lowerBound...])
            return body.split(whereSeparator: \.isWhitespace).count >= minBodyWords ? (heading, body) : nil
        }

        for k in 1...maxK {
            let (prevLower, currLower) = (cleanAlphaLower(tokens[k - 1].text), cleanAlphaLower(tokens[k].text))
            if isQuoteLowerStart(tokens[k + 1].text), noteSentenceStarters.contains(currLower),
               !(k == 1 && noteSentenceStarters.contains(prevLower)),
               let split = candidateSplit(at: k, minHeadingLen: 4, minBodyWords: 3)
            { return split }
        }
        if maxK >= 2 {
            for k in 2...maxK where isQuoteLowerStart(tokens[k - 1].text) {
                if let split = candidateSplit(at: k, minHeadingLen: 8, minBodyWords: 4),
                   hasNumberedBlank(split.body) || endsWithPeriodOrBang(split.body) || split.body.hasSuffix(":")
                { return split }
            }
        }
        return nil
    }

    private static func cleanPunctuationSpacing(_ text: String) -> String {
        let collapsed = collapse(text)
        guard !collapsed.isEmpty else { return "" }
        var prevSpace = false
        let needsFix = collapsed.utf8.contains { b in
            let hit = prevSpace && (b == 0x2E || b == 0x2C || b == 0x3F || b == 0x3A || b == 0x3B)
            prevSpace = (b == 0x20)
            return hit
        }
        guard needsFix else { return collapsed }
        return trim(
            collapsed.replacingOccurrences(of: " .", with: ".").replacingOccurrences(of: " ,", with: ",")
                .replacingOccurrences(of: " ?", with: "?").replacingOccurrences(of: " :", with: ":")
                .replacingOccurrences(of: " ;", with: ";")
        )
    }
}
