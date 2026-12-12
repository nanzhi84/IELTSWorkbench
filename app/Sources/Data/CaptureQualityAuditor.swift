import Foundation

public struct CaptureCanonicalIdentity: Equatable, Hashable, Sendable {
    public let canonicalFingerprint, canonicalTestKey, contentDigest, canonicalSourceURL: String
    public let authoritativeRecordKey: String?
    public let canonicalUnitKey: String
    public let sourceEntityId: String
    public var hasAuthoritativeId: Bool { authoritativeRecordKey != nil }
    public var canonicalCompositeKey: String {
        guard !canonicalTestKey.isEmpty else { return "" }
        return canonicalUnitKey.isEmpty ? canonicalTestKey : "\(canonicalTestKey)|\(canonicalUnitKey)"
    }

    public init(
        canonicalFingerprint: String, authoritativeRecordKey: String?,
        canonicalTestKey: String, contentDigest: String, canonicalSourceURL: String,
        canonicalUnitKey: String = "", sourceEntityId: String = ""
    ) {
        self.canonicalFingerprint = canonicalFingerprint; self.authoritativeRecordKey = authoritativeRecordKey
        self.canonicalTestKey = canonicalTestKey; self.contentDigest = contentDigest; self.canonicalSourceURL = canonicalSourceURL
        self.canonicalUnitKey = canonicalUnitKey; self.sourceEntityId = sourceEntityId
    }

    private static let authoritativeIdKinds: Set<String> = ["result", "report", "note", "record", "exam", "attempt"]
    private static let genericAttemptTokens: Set<String> = [
        "latest", "index", "list", "answer", "result", "report", "analysis", "detail",
        "practice", "test", "mock", "newmock", "paper", "practical", "end", "lyric",
        "part1", "part2", "part3", "part23", "task1", "task2", "null", "undefined",
    ]
    private static let strongAuthoritativeQueryKeys: [String] = [
        "testResultId", "test_result_id", "resultId", "result_id",
        "reportId", "report_id", "recordId", "record_id",
        "examId", "exam_id", "attemptId", "attempt_id",
        "writingNoteId", "writing_note_id",
    ]
    private static let authoritativeTestQueryRouteTokens: [String] = [
        "/result", "/report", "/answer", "/analysis", "/detail",
    ]
    private static let authoritativePathSegments: Set<String> = ["report", "result", "analysis", "detail"]
    private static let volatileQueryParams: Set<String> = [
        "spm", "from", "source", "_t", "ts", "timestamp", "nonce", "ref", "share", "channel", "anchor",
        "rnd", "_", "fbclid", "gclid", "mc_cid", "mc_eid",
    ]
    private static let timingPrefixRegex = DataDomainUtil.rx(
        #"^\s*you\s+should\s+spend\s+about\s+\d+\s+minutes?\s+on\s+this\s+task\.?\s*"#,
        [.caseInsensitive]
    )

    public static func fnv1a64Hex(_ input: String) -> String { DataDomainUtil.fnv1a64Hex(input) }

    public static func stripTimingPrefix(_ prompt: String) -> String {
        let collapsed = DataDomainUtil.collapseWhitespace(prompt)
        guard !collapsed.isEmpty else { return "" }
        return DataDomainUtil.collapseWhitespace(DataDomainUtil.replaceMatches(timingPrefixRegex, in: collapsed, with: ""))
    }

    public static func normalizeAnswerToken(_ raw: String) -> String {
        let trimmed = raw.trimmed
        guard !trimmed.isEmpty else { return "" }
        var out = ""
        out.reserveCapacity(trimmed.count)
        var pendingSpace = false
        for scalar in trimmed.unicodeScalars {
            let v = scalar.value
            if v == 0x20 || v == 0x09 || v == 0x0A || v == 0x0D || v == 0x00A0 || v == 0x3000 {
                if !out.isEmpty { pendingSpace = true }
                continue
            }
            if pendingSpace {
                out.append(" ")
                pendingSpace = false
            }
            switch v {
            case 0x2018, 0x2019: out.append("'")
            case 0x201C, 0x201D: out.append("\"")
            case 0x2013, 0x2014: out.append("-")
            case 0x41...0x5A: out.append(Character(UnicodeScalar(v + 32)!))
            default:
                if v < 0x80 { out.append(Character(scalar)) }
                else { out.append(String(scalar).lowercased()) }
            }
        }
        return out
    }

    internal static func cleanIdSegment(_ raw: String) -> String {
        var s = raw.trimmed.lowercased()
        while s.hasSuffix("/") { s.removeLast() }
        for suffix in [".html.json", ".html", ".json"] where s.hasSuffix(suffix) {
            s.removeLast(suffix.count)
            break
        }
        return s.trimmed
    }

    internal static func normalizeLookupFingerprint(_ raw: String) -> String {
        let trimmed = raw.trimmed
        guard !trimmed.isEmpty else { return "" }
        let parts = trimmed.split(separator: ":", omittingEmptySubsequences: false)
        return parts.count >= 4 ? normalizeFingerprint(trimmed) : cleanIdSegment(trimmed)
    }

    private static func validAttemptToken(_ raw: String?) -> String? {
        let norm = cleanIdSegment(raw ?? "")
        guard !norm.isEmpty, !genericAttemptTokens.contains(norm) else { return nil }
        return norm
    }

    private static func isValidTestResultQueryToken(_ raw: String?) -> String? {
        guard let tok = validAttemptToken(raw), tok.utf8.count >= 5,
              tok.utf8.allSatisfy({ DataDomainUtil.isASCIIDigit($0) })
        else { return nil }
        return tok
    }

    private static func skillFromToken(_ token: Substring) -> Skill? {
        switch token {
        case "listening", "listen": return .listening
        case "reading", "read": return .reading
        case "writing", "write": return .writing
        case "speaking", "speak": return .speaking
        default: return nil
        }
    }

    private static func skillMatches(_ token: Substring, expected: Skill) -> Bool {
        skillFromToken(token) == expected
    }

    public static func authoritativeIdFromFingerprint(_ fingerprint: String, expectedSkill: Skill?) -> String? {
        let norm = normalizeLookupFingerprint(fingerprint)
        guard !norm.isEmpty else { return nil }
        let parts = norm.split(separator: ":", omittingEmptySubsequences: false)
        guard parts.count >= 4, authoritativeIdKinds.contains(String(parts[2])) else { return nil }
        if let expectedSkill, !skillMatches(parts[1], expected: expectedSkill) { return nil }
        return validAttemptToken(String(parts[3]))
    }

    public static func authoritativeIdFromURL(_ sourceUrl: String) -> String? {
        guard let trimmed = DataDomainUtil.nonEmpty(sourceUrl), let comps = URLComponents(string: trimmed) else { return nil }
        let lowerPath = comps.path.lowercased()
        if let items = comps.queryItems {
            for key in strongAuthoritativeQueryKeys {
                if let val = items.first(where: { $0.name.caseInsensitiveCompare(key) == .orderedSame })?.value,
                   let tok = validAttemptToken(val)
                {
                    return tok
                }
            }
            if authoritativeTestQueryRouteTokens.contains(where: lowerPath.contains),
               let val = items.first(where: { $0.name.caseInsensitiveCompare("test") == .orderedSame })?.value,
               let tok = isValidTestResultQueryToken(val)
            {
                return tok
            }
        }
        let segs = lowerPath.split(separator: "/").map(String.init)
        if segs.count >= 2 {
            for idx in 0..<(segs.count - 1) where authoritativePathSegments.contains(segs[idx]) {
                if let tok = validAttemptToken(segs[idx + 1]) { return tok }
            }
        }
        return nil
    }

    public static func authoritativeId(fingerprint: String, sourceUrl: String, skill: Skill) -> String? {
        authoritativeIdFromFingerprint(fingerprint, expectedSkill: skill) ?? authoritativeIdFromURL(sourceUrl)
    }

    public static func authoritativeRecordKey(
        fingerprint: String, sourceUrl: String, skill: Skill, taskType: WritingTaskType? = nil
    ) -> String? {
        guard let id = authoritativeId(fingerprint: fingerprint, sourceUrl: sourceUrl, skill: skill) else { return nil }
        if skill == .writing {
            if let task = taskType { return "writing:rec:\(id):\(task.rawValue)" }
            let norm = normalizeLookupFingerprint(fingerprint)
            let parts = norm.split(separator: ":", omittingEmptySubsequences: false)
            if parts.count > 4 {
                for seg in parts[4...] {
                    if seg == "task1" || seg == "task2" { return "writing:rec:\(id):\(seg)" }
                }
            }
        }
        return "\(skill.rawValue):rec:\(id)"
    }

    public static func isAuthoritativeFingerprint(_ fingerprint: String, skill: Skill) -> Bool {
        authoritativeIdFromFingerprint(fingerprint, expectedSkill: skill) != nil
    }

    public static func normalizeFingerprint(_ raw: String) -> String {
        let trimmed = raw.trimmed
        guard !trimmed.isEmpty else { return "" }
        let parts = trimmed.split(separator: ":", omittingEmptySubsequences: false).map(String.init)
        guard parts.count >= 4 else { return trimmed }
        let provider = parts[0].trimmed.lowercased()
        let skill = parts[1].trimmed.lowercased()
        let kind = parts[2].trimmed.lowercased()
        guard !provider.isEmpty, !skill.isEmpty, !kind.isEmpty else { return trimmed }
        var normParts = [provider, skill, kind, cleanIdSegment(parts[3])]
        if parts.count > 4 {
            normParts.append(contentsOf: parts[4...].map { cleanIdSegment($0) })
        }
        return normParts.joined(separator: ":")
    }

    public static func canonicalRecordAliasKey(
        fromFingerprint raw: String, sourceUrl: String = "", skillHint: Skill? = nil, taskType: WritingTaskType? = nil
    ) -> String? {
        let norm = normalizeLookupFingerprint(raw)
        let resolvedSkill: Skill?
        if let skillHint {
            resolvedSkill = skillHint
        } else {
            let parts = norm.split(separator: ":", omittingEmptySubsequences: false)
            resolvedSkill = parts.count >= 2 ? skillFromToken(parts[1]) : nil
        }
        guard let skill = resolvedSkill else { return nil }
        return authoritativeRecordKey(fingerprint: norm, sourceUrl: sourceUrl, skill: skill, taskType: taskType)
    }

    public static func canonicalSourceURL(_ raw: String, normalizeHost: ((String) -> String)? = nil) -> String {
        let trimmed = raw.trimmed
        guard !trimmed.isEmpty else { return "" }
        guard var comps = URLComponents(string: trimmed) else { return trimmed.lowercased() }
        comps.fragment = nil
        if let scheme = comps.scheme?.lowercased() {
            comps.scheme = scheme
            if (scheme == "https" && comps.port == 443) || (scheme == "http" && comps.port == 80) { comps.port = nil }
        }
        if let rawHost = comps.host?.lowercased(), !rawHost.isEmpty {
            comps.host = normalizeHost?(rawHost) ?? rawHost
        }
        var path = comps.path.lowercased()
        while path.contains("//") { path = path.replacingOccurrences(of: "//", with: "/") }
        while path.count > 1 && path.hasSuffix("/") { path.removeLast() }
        comps.path = path
        if let items = comps.queryItems, !items.isEmpty {
            let kept: [URLQueryItem] = items.compactMap { item in
                let key = item.name.trimmed.lowercased()
                guard !key.isEmpty, !key.hasPrefix("utm_"), !volatileQueryParams.contains(key) else { return nil }
                return URLQueryItem(name: key, value: item.value?.trimmed)
            }.sorted { lhs, rhs in
                lhs.name != rhs.name ? lhs.name < rhs.name : (lhs.value ?? "") < (rhs.value ?? "")
            }
            comps.queryItems = kept.isEmpty ? nil : kept
        }
        return comps.string ?? trimmed.lowercased()
    }

    public static func canonicalMediaIdentity(_ raw: String) -> String {
        let trimmed = raw.trimmed
        guard !trimmed.isEmpty else { return "" }
        if DataDomainUtil.isRemoteURL(trimmed), let comps = URLComponents(string: trimmed) {
            let path = comps.path.trimmed.lowercased()
            if !path.isEmpty { return path }
        }
        return trimmed.lowercased()
    }

    public static func objectiveContentDigest(
        skill: Skill, items: [(qNum: Int, userAnswer: String, correctAnswer: String)]
    ) -> String {
        guard !items.isEmpty else { return fnv1a64Hex("obj|\(skill.rawValue)|empty") }
        let sorted = items.sorted { $0.qNum < $1.qNum }
        var seen = Set<Int>(minimumCapacity: sorted.count)
        var buf = "obj|\(skill.rawValue)"
        buf.reserveCapacity(sorted.count * 24)
        for item in sorted where item.qNum > 0 && seen.insert(item.qNum).inserted {
            buf += "|\(item.qNum):\(normalizeAnswerToken(item.userAnswer))=\(normalizeAnswerToken(item.correctAnswer))"
        }
        return fnv1a64Hex(buf)
    }

    public static func objectiveContentDigest(skill: Skill, items: [CapturedQuestionDraft]) -> String {
        objectiveContentDigest(skill: skill, items: items.map { ($0.qNum, $0.userAnswer, $0.correctAnswer) })
    }

    internal static func objectiveContentDigest(
        skill: Skill, normalizedItemsByQNum items: [Int: (user: String, correct: String)]
    ) -> String {
        guard !items.isEmpty else { return fnv1a64Hex("obj|\(skill.rawValue)|empty") }
        var buf = "obj|\(skill.rawValue)"
        buf.reserveCapacity(items.count * 24)
        for qNum in items.keys.sorted() where qNum > 0 {
            let pair = items[qNum]!
            buf += "|\(qNum):\(pair.user)=\(pair.correct)"
        }
        return fnv1a64Hex(buf)
    }

    internal static func areObjectiveTitlesCompatible(
        incoming: String, existing: String, overlapCount: Int, hasNonEmptyUserAnswer: Bool,
        isGenericName: (String) -> Bool, skill: Skill? = nil
    ) -> Bool {
        if isGenericName(incoming) || isGenericName(existing) { return true }
        let inId = CanonicalTestIdentity.parseTestHeader(from: incoming, skill: skill, allowWritingTaskStrip: false)
        let exId = CanonicalTestIdentity.parseTestHeader(from: existing, skill: skill, allowWritingTaskStrip: false)
        if !inId.canonicalTestKey.isEmpty && !exId.canonicalTestKey.isEmpty {
            if inId.canonicalTestKey != exId.canonicalTestKey { return false }
            if let ip = inId.sectionPart, let ep = exId.sectionPart, ip != ep { return false }
            return true
        }
        if let iser = inId.series, let eser = exId.series, iser != eser { return false }
        if let ib = inId.bookNumber, let eb = exId.bookNumber, ib != eb { return false }
        if let it = inId.testNumber, let et = exId.testNumber, it != et { return false }
        if let im = inId.mockNumber, let em = exId.mockNumber, im != em { return false }
        if let il = inId.bookLabel, let el = exId.bookLabel, il.lowercased() != el.lowercased() { return false }
        if inId.hasTestLevel != exId.hasTestLevel {
            // One is a specifically identified test (e.g. "剑16 Test 1") and the other is an unrelated ungrouped title
            if (inId.bookNumber != nil && exId.bookNumber == nil && exId.bookLabel != nil)
                || (exId.bookNumber != nil && inId.bookNumber == nil && inId.bookLabel != nil)
            { return false }
        }
        if let ip = inId.sectionPart, let ep = exId.sectionPart, ip != ep { return false }
        let inNorm = DataDomainUtil.collapseWhitespace(incoming).lowercased()
        let exNorm = DataDomainUtil.collapseWhitespace(existing).lowercased()
        if inNorm == exNorm || inNorm.contains(exNorm) || exNorm.contains(inNorm) { return true }
        return !inId.hasTestLevel && !exId.hasTestLevel && hasNonEmptyUserAnswer && overlapCount >= 5
    }

    public static func isObjectiveAnswerSubsetCompatible(
        smaller: [(qNum: Int, userAnswer: String, correctAnswer: String)],
        larger: [(qNum: Int, userAnswer: String, correctAnswer: String)]
    ) -> Bool {
        guard !smaller.isEmpty, smaller.count <= larger.count else { return false }
        var largerByQ = [Int: (String, String)](minimumCapacity: larger.count)
        for row in larger where row.qNum > 0 && largerByQ[row.qNum] == nil {
            largerByQ[row.qNum] = (normalizeAnswerToken(row.userAnswer), normalizeAnswerToken(row.correctAnswer))
        }
        var anyNonEmpty = false
        for row in smaller where row.qNum > 0 {
            guard let target = largerByQ[row.qNum] else { return false }
            let u = normalizeAnswerToken(row.userAnswer)
            let c = normalizeAnswerToken(row.correctAnswer)
            guard target.0 == u && target.1 == c else { return false }
            if !u.isEmpty || !c.isEmpty { anyNonEmpty = true }
        }
        return anyNonEmpty
    }

    public static func writingContentDigest(taskType: WritingTaskType, promptText: String, essayText: String) -> String {
        let normPrompt = String(stripTimingPrefix(promptText).lowercased().prefix(240))
        let normEssay = normalizeAnswerToken(essayText)
        return fnv1a64Hex("wrt|\(taskType.rawValue)|\(normPrompt)|\(normEssay)")
    }

    public static func speakingContentDigest(questions: [CapturedSpeakingQuestionDraft]) -> String {
        let recorded = questions.filter(\.hasUserAudio)
        let pool = recorded.isEmpty ? questions : recorded
        let tokens = pool.map { q in
            let audio = !q.userAudioUrl.trimmed.isEmpty ? q.userAudioUrl : q.userAudioLocalPath
            return "\(q.part):\(q.sourceQuestionKey.trimmed.lowercased()):\(canonicalMediaIdentity(audio))"
        }.sorted()
        return fnv1a64Hex("spk|" + tokens.joined(separator: "|"))
    }

    public static func compute(
        for draft: CaptureDraft, normalizeHost: ((String) -> String)? = nil
    ) -> CaptureCanonicalIdentity {
        func make(
            fp: String, skill: Skill, taskType: WritingTaskType? = nil,
            testKey: String, unitKey: String, entityId: String, digest: String, url: String
        ) -> CaptureCanonicalIdentity {
            let normFp = normalizeFingerprint(fp)
            return CaptureCanonicalIdentity(
                canonicalFingerprint: normFp,
                authoritativeRecordKey: authoritativeRecordKey(fingerprint: normFp, sourceUrl: url, skill: skill, taskType: taskType),
                canonicalTestKey: testKey, contentDigest: digest,
                canonicalSourceURL: canonicalSourceURL(url, normalizeHost: normalizeHost),
                canonicalUnitKey: unitKey, sourceEntityId: entityId
            )
        }
        switch draft {
        case .objectiveTest(let o):
            let covered = Set(o.items.map(\.part).filter { $0 > 0 })
            let resolved = CanonicalTestIdentity.resolveObjective(
                testName: o.testName, skill: o.skill, totalQuestions: o.resolvedTotalQuestions,
                coveredParts: covered, bandScore: o.bandScore, isMockHint: o.isMock,
                sourceEntityId: o.sourceEntityId, sourceUrl: o.sourceUrl, captureFingerprint: o.captureFingerprint
            )
            let baseTest = !resolved.canonicalTestKey.isEmpty ? resolved.canonicalTestKey : normalizeAnswerToken(o.testName)
            let unitSuffix = resolved.canonicalUnitKey.isEmpty ? "" : "|\(resolved.canonicalUnitKey)"
            return make(
                fp: o.captureFingerprint, skill: o.skill,
                testKey: "\(o.skill.rawValue)|\(baseTest)\(unitSuffix)",
                unitKey: resolved.canonicalUnitKey, entityId: resolved.sourceEntityId,
                digest: objectiveContentDigest(skill: o.skill, items: o.items), url: o.sourceUrl
            )
        case .writing(let w):
            let resolved = CanonicalTestIdentity.resolveWriting(
                testName: w.testName, taskType: w.taskType, isMockHint: w.isMock,
                sourceEntityId: w.sourceEntityId, sourceUrl: w.sourceUrl, captureFingerprint: w.captureFingerprint
            )
            let baseTest = !resolved.canonicalTestKey.isEmpty ? resolved.canonicalTestKey : normalizeAnswerToken(w.testName)
            return make(
                fp: w.captureFingerprint, skill: .writing, taskType: w.taskType,
                testKey: "writing|\(baseTest)|\(resolved.canonicalUnitKey)",
                unitKey: resolved.canonicalUnitKey, entityId: resolved.sourceEntityId,
                digest: writingContentDigest(taskType: w.taskType, promptText: w.promptText, essayText: w.essayText), url: w.sourceUrl
            )
        case .speaking(let s):
            let covered = Set(s.questions.map(\.part).filter { (1...3).contains($0) })
            let resolved = CanonicalTestIdentity.resolveSpeaking(
                topicTitle: s.topicTitle, partScope: s.partScope, coveredParts: covered, isMockHint: s.isMock,
                sourceEntityId: s.sourceEntityId, sourceUrl: s.sourceUrl, captureFingerprint: s.captureFingerprint
            )
            let baseTest = !resolved.canonicalTestKey.isEmpty ? resolved.canonicalTestKey : normalizeAnswerToken(s.topicTitle)
            let unitSuffix = resolved.canonicalUnitKey.isEmpty ? "" : "|\(resolved.canonicalUnitKey)"
            return make(
                fp: s.captureFingerprint, skill: .speaking,
                testKey: "speaking|\(baseTest)\(unitSuffix)",
                unitKey: resolved.canonicalUnitKey, entityId: resolved.sourceEntityId,
                digest: speakingContentDigest(questions: s.questions), url: s.sourceUrl
            )
        case .snapshot(let snap):
            let url = canonicalSourceURL(snap.sourceUrl, normalizeHost: normalizeHost)
            return CaptureCanonicalIdentity(
                canonicalFingerprint: "", authoritativeRecordKey: nil, canonicalTestKey: "snapshot|\(snap.skillHint.trimmed.lowercased())",
                contentDigest: fnv1a64Hex("snap|\(url)|\(String(snap.payloadJson.prefix(4096)))"), canonicalSourceURL: url
            )
        }
    }
}

public struct CaptureQualityAnomaly: Codable, Equatable, Hashable, Sendable {
    public let code: String
    public let severity: String
    public let message: String
    public let details: [String: String]?

    public init(code: String, severity: String, message: String, details: [String: String]? = nil) {
        self.code = code
        self.severity = severity
        self.message = message
        self.details = details
    }
}

public struct CaptureQualityMetrics: Codable, Equatable, Hashable, Sendable {
    public var kind: String
    public var isFullTest: Bool = false
    public var expectedQuestions: Int? = nil
    public var questionCount: Int = 0
    public var partCount: Int = 0
    public var distinctParts: [Int] = []
    public var missingQuestionNumbers: [Int] = []
    public var duplicateQuestionNumbers: [Int] = []
    public var missingCorrectAnswerCount: Int = 0
    public var missingQuestionTextCount: Int = 0
    public var missingOfficialExplanationCount: Int = 0
    public var materialCount: Int = 0
    public var contentBlockCount: Int = 0
    public var questionGroupCount: Int = 0
    public var expectedAudioParts: Int = 0
    public var audioUrlCount: Int = 0
    public var audioLocalCachedCount: Int = 0
    public var failedMediaDownloads: Int = 0
    public var expectedImageCount: Int = 0
    public var imageLocalCachedCount: Int = 0
    public var wordCount: Int? = nil
    public var hasPromptText: Bool? = nil
    public var hasEssayText: Bool? = nil
    public var richnessTier: Int
    public var richnessScore: Int
    public var richnessBefore: Int?
    public var richnessAfter: Int

    private enum CodingKeys: String, CodingKey {
        case kind
        case isFullTest = "is_full_test", expectedQuestions = "expected_questions"
        case questionCount = "question_count", partCount = "part_count", distinctParts = "distinct_parts"
        case missingQuestionNumbers = "missing_question_numbers", duplicateQuestionNumbers = "duplicate_question_numbers"
        case missingCorrectAnswerCount = "missing_correct_answer_count", missingQuestionTextCount = "missing_question_text_count"
        case missingOfficialExplanationCount = "missing_official_explanation_count"
        case materialCount = "material_count", contentBlockCount = "content_block_count", questionGroupCount = "question_group_count"
        case expectedAudioParts = "expected_audio_parts", audioUrlCount = "audio_url_count", audioLocalCachedCount = "audio_local_cached_count"
        case failedMediaDownloads = "failed_media_downloads", expectedImageCount = "expected_image_count", imageLocalCachedCount = "image_local_cached_count"
        case wordCount = "word_count", hasPromptText = "has_prompt_text", hasEssayText = "has_essay_text"
        case richnessTier = "richness_tier", richnessScore = "richness_score", richnessBefore = "richness_before", richnessAfter = "richness_after"
    }

    public init(
        kind: String, isFullTest: Bool = false, expectedQuestions: Int? = nil,
        questionCount: Int = 0, partCount: Int = 0, distinctParts: [Int] = [],
        missingQuestionNumbers: [Int] = [], duplicateQuestionNumbers: [Int] = [],
        missingCorrectAnswerCount: Int = 0, missingQuestionTextCount: Int = 0,
        missingOfficialExplanationCount: Int = 0, materialCount: Int = 0,
        contentBlockCount: Int = 0, questionGroupCount: Int = 0, expectedAudioParts: Int = 0,
        audioUrlCount: Int = 0, audioLocalCachedCount: Int = 0, failedMediaDownloads: Int = 0,
        expectedImageCount: Int = 0, imageLocalCachedCount: Int = 0,
        wordCount: Int? = nil, hasPromptText: Bool? = nil, hasEssayText: Bool? = nil,
        richnessTier: Int, richnessScore: Int, richnessBefore: Int? = nil, richnessAfter: Int
    ) {
        self.kind = kind; self.isFullTest = isFullTest; self.expectedQuestions = expectedQuestions
        self.questionCount = questionCount; self.partCount = partCount; self.distinctParts = distinctParts
        self.missingQuestionNumbers = missingQuestionNumbers; self.duplicateQuestionNumbers = duplicateQuestionNumbers
        self.missingCorrectAnswerCount = missingCorrectAnswerCount; self.missingQuestionTextCount = missingQuestionTextCount
        self.missingOfficialExplanationCount = missingOfficialExplanationCount; self.materialCount = materialCount
        self.contentBlockCount = contentBlockCount; self.questionGroupCount = questionGroupCount
        self.expectedAudioParts = expectedAudioParts; self.audioUrlCount = audioUrlCount; self.audioLocalCachedCount = audioLocalCachedCount
        self.failedMediaDownloads = failedMediaDownloads; self.expectedImageCount = expectedImageCount; self.imageLocalCachedCount = imageLocalCachedCount
        self.wordCount = wordCount; self.hasPromptText = hasPromptText; self.hasEssayText = hasEssayText
        self.richnessTier = richnessTier; self.richnessScore = richnessScore
        self.richnessBefore = richnessBefore; self.richnessAfter = richnessAfter
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let score = try c.def(.richnessScore, 0)
        self.init(
            kind: try c.def(.kind, ""), isFullTest: try c.def(.isFullTest, false), expectedQuestions: try c.opt(.expectedQuestions),
            questionCount: try c.def(.questionCount, 0), partCount: try c.def(.partCount, 0), distinctParts: try c.def(.distinctParts, []),
            missingQuestionNumbers: try c.def(.missingQuestionNumbers, []), duplicateQuestionNumbers: try c.def(.duplicateQuestionNumbers, []),
            missingCorrectAnswerCount: try c.def(.missingCorrectAnswerCount, 0), missingQuestionTextCount: try c.def(.missingQuestionTextCount, 0),
            missingOfficialExplanationCount: try c.def(.missingOfficialExplanationCount, 0), materialCount: try c.def(.materialCount, 0),
            contentBlockCount: try c.def(.contentBlockCount, 0), questionGroupCount: try c.def(.questionGroupCount, 0),
            expectedAudioParts: try c.def(.expectedAudioParts, 0), audioUrlCount: try c.def(.audioUrlCount, 0),
            audioLocalCachedCount: try c.def(.audioLocalCachedCount, 0), failedMediaDownloads: try c.def(.failedMediaDownloads, 0),
            expectedImageCount: try c.def(.expectedImageCount, 0), imageLocalCachedCount: try c.def(.imageLocalCachedCount, 0),
            wordCount: try c.opt(.wordCount), hasPromptText: try c.opt(.hasPromptText), hasEssayText: try c.opt(.hasEssayText),
            richnessTier: try c.def(.richnessTier, 0), richnessScore: score,
            richnessBefore: try c.opt(.richnessBefore), richnessAfter: try c.def(.richnessAfter, score)
        )
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        func encPos(_ v: Int, _ k: CodingKeys) throws { if v > 0 { try c.encode(v, forKey: k) } }
        func encArr(_ v: [Int], _ k: CodingKeys) throws { if !v.isEmpty { try c.encode(v, forKey: k) } }
        try c.encode(kind, forKey: .kind)
        if isFullTest { try c.encode(true, forKey: .isFullTest) }
        try c.encodeIfPresent(expectedQuestions, forKey: .expectedQuestions)
        try encPos(questionCount, .questionCount); try encPos(partCount, .partCount)
        try encArr(distinctParts, .distinctParts); try encArr(missingQuestionNumbers, .missingQuestionNumbers)
        try encArr(duplicateQuestionNumbers, .duplicateQuestionNumbers)
        try encPos(missingCorrectAnswerCount, .missingCorrectAnswerCount); try encPos(missingQuestionTextCount, .missingQuestionTextCount)
        try encPos(missingOfficialExplanationCount, .missingOfficialExplanationCount)
        try encPos(materialCount, .materialCount); try encPos(contentBlockCount, .contentBlockCount); try encPos(questionGroupCount, .questionGroupCount)
        try encPos(expectedAudioParts, .expectedAudioParts); try encPos(audioUrlCount, .audioUrlCount); try encPos(audioLocalCachedCount, .audioLocalCachedCount)
        try encPos(failedMediaDownloads, .failedMediaDownloads); try encPos(expectedImageCount, .expectedImageCount); try encPos(imageLocalCachedCount, .imageLocalCachedCount)
        try c.encodeIfPresent(wordCount, forKey: .wordCount)
        try c.encodeIfPresent(hasPromptText, forKey: .hasPromptText)
        try c.encodeIfPresent(hasEssayText, forKey: .hasEssayText)
        try c.encode(richnessTier, forKey: .richnessTier)
        try c.encode(richnessScore, forKey: .richnessScore)
    }
}

public struct CaptureQualityAuditResult: Codable, Equatable, Hashable, Sendable {
    public let metrics: CaptureQualityMetrics
    public let anomalies: [CaptureQualityAnomaly]
    public let richnessScore: Int
    public let richnessTier: Int
    public let qualityJSON: String
    public let anomaliesJSON: String
    public let hasRegression: Bool

    private enum CodingKeys: String, CodingKey {
        case metrics, anomalies
        case richnessScore = "richness_score", richnessTier = "richness_tier"
        case qualityJSON = "quality_json", anomaliesJSON = "anomalies_json", hasRegression = "has_regression"
    }
}

public enum CaptureQualityAuditor {
    private struct AuditCollector {
        let richnessBefore: Int?
        let failedMediaDownloads: Int
        let attachmentStore: AttachmentStore?
        let checkLocalMediaCache: Bool
        var anomalies: [CaptureQualityAnomaly] = []
        var emptyMediaPaths: [String] = []
        var seenEmptyMediaPaths = Set<String>()

        func isCached(_ path: String) -> Bool { DataDomainUtil.isLocalCachedPath(path, in: attachmentStore) }

        mutating func inspectLocalFile(_ path: String) {
            guard checkLocalMediaCache, let store = attachmentStore,
                  let trimmed = DataDomainUtil.nonEmpty(path), !DataDomainUtil.isRemoteURL(trimmed),
                  store.fileSizeBytes(forRelativePath: trimmed) == 0,
                  seenEmptyMediaPaths.insert(trimmed).inserted else { return }
            emptyMediaPaths.append(trimmed)
        }

        mutating func add(_ code: String, _ severity: String, _ message: String, _ details: [String: String]? = nil) {
            anomalies.append(CaptureQualityAnomaly(code: code, severity: severity, message: message, details: details))
        }

        mutating func addCount(_ n: Int, _ code: String, _ sev: String, _ msg: @autoclosure () -> String) {
            if n > 0 { add(code, sev, msg(), ["count": "\(n)"]) }
        }

        mutating func addParts(_ parts: [Int], _ code: String, _ sev: String, _ msg: @autoclosure () -> String) {
            if !parts.isEmpty { add(code, sev, msg(), ["parts": joinInts(parts)]) }
        }

        mutating func addMediaFailures(context: String) {
            if failedMediaDownloads > 0 {
                add(
                    "media_download_failed", "error",
                    "\(failedMediaDownloads) media download(s) failed during \(context).",
                    ["failed_count": "\(failedMediaDownloads)"]
                )
            }
        }

        mutating func finish(metrics: CaptureQualityMetrics, checkRegression: Bool = true) -> CaptureQualityAuditResult {
            if !emptyMediaPaths.isEmpty {
                add(
                    "empty_media_file", "error",
                    "\(emptyMediaPaths.count) cached media file(s) exist on disk with 0 bytes.",
                    ["count": "\(emptyMediaPaths.count)", "paths": emptyMediaPaths.prefix(6).joined(separator: ",")]
                )
            }
            var hasRegression = false
            if checkRegression, let before = metrics.richnessBefore, metrics.richnessAfter < before {
                add(
                    "regression", "error", "Capture richness regressed from \(before) to \(metrics.richnessAfter).",
                    ["richness_before": "\(before)", "richness_after": "\(metrics.richnessAfter)"]
                )
                hasRegression = true
            }
            return CaptureQualityAuditResult(
                metrics: metrics, anomalies: anomalies, richnessScore: metrics.richnessScore, richnessTier: metrics.richnessTier,
                qualityJSON: ObsCompactJSON.encode(metrics) ?? "{}",
                anomaliesJSON: anomalies.isEmpty ? "[]" : (ObsCompactJSON.encode(anomalies) ?? "[]"),
                hasRegression: hasRegression
            )
        }
    }

    public static func audit(
        draft: CaptureDraft, richnessBefore: Int? = nil, failedMediaDownloads: Int = 0,
        attachmentStore: AttachmentStore? = nil, checkLocalMediaCache: Bool = true
    ) -> CaptureQualityAuditResult {
        var col = AuditCollector(
            richnessBefore: richnessBefore, failedMediaDownloads: failedMediaDownloads,
            attachmentStore: attachmentStore, checkLocalMediaCache: checkLocalMediaCache
        )
        switch draft {
        case .objectiveTest(let o): return auditObjective(o, col: &col)
        case .writing(let w): return auditWriting(w, col: &col)
        case .speaking(let s): return auditSpeaking(s, col: &col)
        case .snapshot(let snap): return auditSnapshot(snap, richnessBefore: richnessBefore)
        }
    }

    private static func auditObjective(_ draft: CapturedObjectiveTestDraft, col: inout AuditCollector) -> CaptureQualityAuditResult {
        let items = draft.items, materials = draft.materials
        var sharedStemCoveredQNums = Set<Int>()
        var blockCount = 0, groupCount = 0, expectedImageCount = 0, imageLocalCachedCount = 0
        var missingDiagramGroups = 0, uncachedImageGroups = 0
        var materialsByPart: [Int: [PracticeMaterialDraft]] = [:]
        var materialParts = Set<Int>()
        for m in materials {
            if m.part > 0 { materialParts.insert(m.part) }
            materialsByPart[m.part, default: []].append(m)
            blockCount += m.contentBlocks.count
            groupCount += m.questionGroups.count
            for g in m.questionGroups {
                if (!isBlank(g.sharedStem) || !isBlank(g.instruction)) && g.qStart > 0 && g.qEnd >= g.qStart {
                    sharedStemCoveredQNums.formUnion(g.qStart...g.qEnd)
                }
                let urls = (g.imageUrls ?? []).compactMap(DataDomainUtil.nonEmpty)
                let locals = (g.imageLocalPaths ?? []).compactMap(DataDomainUtil.nonEmpty)
                for local in locals { col.inspectLocalFile(local) }
                let cachedCount = locals.filter(col.isCached).count
                let total = max(urls.count, locals.count)
                expectedImageCount += total
                imageLocalCachedCount += cachedCount
                if DataDomainUtil.isVisualDiagramType(g.questionType) && total == 0 {
                    missingDiagramGroups += 1
                    expectedImageCount += 1
                } else if total > 0 && cachedCount < total {
                    uncachedImageGroups += 1
                }
            }
        }

        var seenCounts = [Int: Int](minimumCapacity: items.count)
        var partSet = Set<Int>()
        var partHasExplanation = Set<Int>()
        var correctCount = 0, missingCorrect = 0, missingQText = 0, missingUncoveredQText = 0
        var missingExplanation = 0, emptyUserAnswers = 0
        var minQ: Int?, maxQ: Int?
        for item in items {
            if item.part > 0 { partSet.insert(item.part) }
            seenCounts[item.qNum, default: 0] += 1
            if item.qNum > 0 {
                minQ = minQ.map { min($0, item.qNum) } ?? item.qNum
                maxQ = maxQ.map { max($0, item.qNum) } ?? item.qNum
            }
            if item.isCorrect { correctCount += 1 }
            if isBlank(item.correctAnswer) { missingCorrect += 1 }
            if isBlank(item.userAnswer) { emptyUserAnswers += 1 }
            if isBlank(item.questionText) {
                missingQText += 1
                if !sharedStemCoveredQNums.contains(item.qNum) { missingUncoveredQText += 1 }
            }
            if isBlank(item.officialExplanation) { missingExplanation += 1 }
            else if item.part > 0 { partHasExplanation.insert(item.part) }
        }
        let distinctParts = partSet.sorted()
        let duplicateQNums = seenCounts.compactMap { $0.value > 1 ? $0.key : nil }.sorted()
        let uniquePositiveCount = seenCounts.keys.reduce(0) { $0 + ($1 > 0 ? 1 : 0) }
        let isFullTest = draft.totalQuestions >= BandCalculator.fullTestMinimumQuestions
            || distinctParts.count >= (draft.skill == .listening ? 4 : 3)
            || (minQ == 1 && (maxQ ?? 0) >= BandCalculator.fullTestMinimumQuestions)
        let expectedRange: ClosedRange<Int>? = isFullTest ? 1...40 : minQ.flatMap { lo in maxQ.flatMap { $0 >= lo ? lo...$0 : nil } }
        let missingQNums = expectedRange.map { $0.filter { seenCounts[$0] == nil } } ?? []

        if items.isEmpty { col.add("empty_items", "error", "Objective capture produced zero question items.") }
        if !duplicateQNums.isEmpty {
            col.add("duplicate_question_numbers", "error", "Duplicate question numbers detected.", ["q_nums": joinInts(duplicateQNums)])
        }
        if !missingQNums.isEmpty {
            let nearFull = isFullTest && duplicateQNums.isEmpty && items.count >= BandCalculator.fullTestMinimumQuestions
                && uniquePositiveCount == items.count && minQ == 1 && maxQ == items.count
            col.add(
                isFullTest ? "incomplete_question_count" : "question_number_gap", nearFull ? "warning" : "error",
                isFullTest
                    ? "Full \(draft.skill.rawValue) test missing \(missingQNums.count) of 40 expected questions."
                    : "Question numbering has \(missingQNums.count) gap(s) within captured range.",
                ["missing_count": "\(missingQNums.count)", "missing_q_nums": joinInts(Array(missingQNums.prefix(12)))]
            )
        }
        if !items.isEmpty {
            let maxPossible = max(draft.totalQuestions, items.count)
            if draft.rawScore < 0 || draft.rawScore > maxPossible || draft.rawScore != correctCount {
                col.add(
                    "score_mismatch", "error",
                    "raw_score (\(draft.rawScore)) does not match item correctness count (\(correctCount)).",
                    ["raw_score": "\(draft.rawScore)", "correct_items": "\(correctCount)", "total_questions": "\(maxPossible)"]
                )
            }
        }
        col.addCount(missingCorrect, "missing_correct_answer", "error", "\(missingCorrect) question item(s) missing correct_answer.")
        if !items.isEmpty && emptyUserAnswers == items.count {
            col.addCount(emptyUserAnswers, "all_empty_user_answers", "warning", "All \(items.count) objective question item(s) have empty user_answer.")
        }
        if !items.isEmpty && missingUncoveredQText == items.count {
            col.addCount(missingUncoveredQText, "missing_question_text", "warning", "All \(items.count) question items lack question_text and shared group stems.")
        }

        if !distinctParts.isEmpty {
            let missingParts = distinctParts.filter { part in
                let hasBlocks = (materialsByPart[part] ?? []).contains { !$0.contentBlocks.isEmpty }
                return !hasBlocks && (draft.skill == .reading || !partHasExplanation.contains(part))
            }
            if draft.skill == .reading {
                col.addParts(missingParts, "missing_reading_passage", "error", "Reading part(s) missing passage content blocks.")
            } else if draft.skill == .listening {
                col.addParts(missingParts, "missing_listening_transcript", "warning", "Listening part(s) missing transcript content blocks and item excerpts.")
            }
        }

        var audioUrlCount = 0, audioLocalCachedCount = 0, expectedAudioParts = 0
        if draft.skill == .listening {
            let listeningParts = partSet.union(materialParts).sorted()
            expectedAudioParts = listeningParts.count
            var missingAudio: [Int] = [], uncachedAudio: [Int] = [], missingTimestampParts: [Int] = []
            for part in listeningParts {
                let mats = materialsByPart[part] ?? []
                var hasUrl = false, cachedLocal = false, anyLocal = false, totalBlocks = 0, hasTimestamp = false
                for m in mats {
                    col.inspectLocalFile(m.audioLocalPath)
                    if !isBlank(m.audioUrl) { hasUrl = true }
                    if col.isCached(m.audioLocalPath) { cachedLocal = true }
                    if !isBlank(m.audioLocalPath) { anyLocal = true }
                    totalBlocks += m.contentBlocks.count
                    if !hasTimestamp && m.contentBlocks.contains(where: { $0.startSec != nil || $0.endSec != nil }) { hasTimestamp = true }
                }
                if hasUrl { audioUrlCount += 1 }
                if cachedLocal { audioLocalCachedCount += 1 }
                if !hasUrl && !anyLocal { missingAudio.append(part) }
                else if col.checkLocalMediaCache && !cachedLocal { uncachedAudio.append(part) }
                if totalBlocks >= 3 && !hasTimestamp { missingTimestampParts.append(part) }
            }
            col.addParts(missingAudio, "missing_listening_audio", "error", "Listening part(s) missing audio URL and local file.")
            if col.checkLocalMediaCache {
                col.addParts(uncachedAudio, "uncached_listening_audio", "warning", "Listening part(s) have remote audio URL without cached local audio file.")
            }
            col.addParts(missingTimestampParts, "missing_listening_timestamps", "warning", "Listening part(s) have transcript content blocks without audio timestamps.")
        } else {
            for m in materials {
                col.inspectLocalFile(m.audioLocalPath)
                if !isBlank(m.audioUrl) { audioUrlCount += 1 }
                if col.isCached(m.audioLocalPath) { audioLocalCachedCount += 1 }
            }
        }

        col.addCount(missingDiagramGroups, "missing_diagram_image", "error", "\(missingDiagramGroups) map/diagram question group(s) missing chart images.")
        if col.checkLocalMediaCache {
            col.addCount(uncachedImageGroups, "uncached_group_image", "warning", "\(uncachedImageGroups) question group(s) have uncached remote images.")
        }
        col.addMediaFailures(context: "capture")

        let richness = CaptureRichnessScore.evaluate(.objectiveTest(draft), attachmentStore: col.attachmentStore)
        return col.finish(metrics: CaptureQualityMetrics(
            kind: draft.skill.rawValue, isFullTest: isFullTest, expectedQuestions: expectedRange?.count,
            questionCount: items.count, partCount: distinctParts.count, distinctParts: distinctParts,
            missingQuestionNumbers: missingQNums, duplicateQuestionNumbers: duplicateQNums,
            missingCorrectAnswerCount: missingCorrect, missingQuestionTextCount: missingQText,
            missingOfficialExplanationCount: missingExplanation,
            materialCount: materials.count, contentBlockCount: blockCount, questionGroupCount: groupCount,
            expectedAudioParts: expectedAudioParts, audioUrlCount: audioUrlCount, audioLocalCachedCount: audioLocalCachedCount,
            failedMediaDownloads: col.failedMediaDownloads, expectedImageCount: expectedImageCount,
            imageLocalCachedCount: imageLocalCachedCount,
            richnessTier: richness.tier, richnessScore: richness.detailScore,
            richnessBefore: col.richnessBefore, richnessAfter: richness.detailScore
        ))
    }

    private static func auditWriting(_ draft: CapturedWritingDraft, col: inout AuditCollector) -> CaptureQualityAuditResult {
        let hasPrompt = !isBlank(draft.promptText), hasEssay = !isBlank(draft.essayText), wordCount = max(0, draft.wordCount)
        if !hasPrompt { col.add("missing_writing_prompt", "error", "Writing capture missing prompt_text.") }
        if !hasEssay { col.add("missing_writing_essay", "error", "Writing capture missing essay_text.") }
        else if wordCount == 0 { col.add("zero_word_count", "warning", "Writing capture has non-empty essay_text but word_count == 0.") }

        let remoteUrls = LenientJSON.dedupTrimmedStrings([draft.imageUrl] + draft.extraImageUrls)
        let localPaths = LenientJSON.dedupTrimmedStrings([draft.imagePath] + draft.extraImagePaths)
        for local in localPaths { col.inspectLocalFile(local) }
        let cachedCount = localPaths.filter(col.isCached).count
        let imageCount = max(remoteUrls.count, localPaths.count)
        let expectedImageCount = draft.taskType == .task1 ? max(1, imageCount) : imageCount

        if draft.taskType == .task1 && imageCount == 0 {
            col.add("missing_task1_chart_image", "error", "Academic Writing Task 1 capture missing chart/diagram image.")
        } else if col.checkLocalMediaCache && imageCount > 0 && cachedCount < imageCount {
            col.add("uncached_writing_image", "warning", "Writing chart image(s) not cached locally.", ["expected": "\(imageCount)", "cached": "\(cachedCount)"])
        }
        col.addMediaFailures(context: "writing capture")

        let richness = CaptureRichnessScore.evaluate(.writing(draft), attachmentStore: col.attachmentStore)
        let score = richness.detailScore, before = col.richnessBefore ?? 0
        let checkReg = !hasPrompt || !hasEssay || wordCount == 0 || (draft.taskType == .task1 && imageCount == 0)
            || (before >= 60 && score < Int(Double(before) * 0.75))
        return col.finish(metrics: CaptureQualityMetrics(
            kind: "writing_\(draft.taskType.rawValue)", failedMediaDownloads: col.failedMediaDownloads,
            expectedImageCount: expectedImageCount, imageLocalCachedCount: cachedCount,
            wordCount: wordCount, hasPromptText: hasPrompt, hasEssayText: hasEssay,
            richnessTier: richness.tier, richnessScore: score, richnessBefore: col.richnessBefore, richnessAfter: score
        ), checkRegression: checkReg)
    }

    private static func auditSpeaking(_ draft: CapturedSpeakingDraft, col: inout AuditCollector) -> CaptureQualityAuditResult {
        let questions = draft.questions
        var distinctPartSet = Set<Int>()
        var missingQText = 0, recordedUserAudio = 0, uncachedUserAudio = 0, questionAudio = 0
        var uncachedQAudio = 0, audioUrlCount = 0, audioLocalCachedCount = 0
        func tallyAudio(_ url: String, _ local: String, present: inout Int, uncached: inout Int) {
            col.inspectLocalFile(local)
            let hasUrl = !isBlank(url)
            if hasUrl { audioUrlCount += 1 }
            if hasUrl || !isBlank(local) {
                present += 1
                if col.isCached(local) { audioLocalCachedCount += 1 }
                else if col.checkLocalMediaCache { uncached += 1 }
            }
        }
        for q in questions {
            if (1...3).contains(q.part) { distinctPartSet.insert(q.part) }
            if isBlank(q.examinerQuestion) { missingQText += 1 }
            tallyAudio(q.questionAudioUrl, q.questionAudioLocalPath, present: &questionAudio, uncached: &uncachedQAudio)
            tallyAudio(q.userAudioUrl, q.userAudioLocalPath, present: &recordedUserAudio, uncached: &uncachedUserAudio)
        }
        let distinctParts = distinctPartSet.sorted()
        if questions.isEmpty { col.add("empty_speaking_questions", "error", "Speaking capture produced zero questions.") }
        else if recordedUserAudio == 0 { col.add("missing_speaking_user_audio", "error", "Speaking capture contains zero recorded user answers.") }
        if !questions.isEmpty && missingQText == questions.count {
            col.addCount(missingQText, "missing_speaking_question_text", "warning", "All \(questions.count) speaking question(s) lack examiner_question text.")
        }
        if col.checkLocalMediaCache {
            col.addCount(uncachedUserAudio, "uncached_speaking_user_audio", "warning", "\(uncachedUserAudio) recorded speaking answer(s) lack cached local audio files.")
            col.addCount(uncachedQAudio, "uncached_speaking_question_audio", "warning", "\(uncachedQAudio) speaking question prompt(s) lack cached local audio files.")
        }
        col.addMediaFailures(context: "speaking capture")

        let richness = CaptureRichnessScore.evaluate(.speaking(draft), attachmentStore: col.attachmentStore)
        let score = richness.detailScore, before = col.richnessBefore ?? 0
        let checkReg = questions.isEmpty || recordedUserAudio == 0 || (before > 0 && score < Int(Double(before) * 0.85))
        let scope = draft.partScope.trimmed
        return col.finish(metrics: CaptureQualityMetrics(
            kind: scope.isEmpty ? "speaking" : "speaking_\(scope)",
            isFullTest: distinctParts.count == 3, questionCount: questions.count,
            partCount: distinctParts.count, distinctParts: distinctParts,
            missingQuestionTextCount: missingQText, expectedAudioParts: recordedUserAudio + questionAudio,
            audioUrlCount: audioUrlCount, audioLocalCachedCount: audioLocalCachedCount,
            failedMediaDownloads: col.failedMediaDownloads, hasPromptText: questions.count > missingQText,
            richnessTier: richness.tier, richnessScore: score, richnessBefore: col.richnessBefore, richnessAfter: score
        ), checkRegression: checkReg)
    }

    public static func auditSnapshot(
        _ draft: RawSnapshotDraft, richnessBefore: Int? = nil, persistedStatus: RawCaptureStatus? = nil
    ) -> CaptureQualityAuditResult {
        var col = AuditCollector(richnessBefore: richnessBefore, failedMediaDownloads: 0, attachmentStore: nil, checkLocalMediaCache: false)
        var details: [String: String] = ["skill_hint": draft.skillHint]
        let message: String
        if let persistedStatus {
            message = "Capture fell back to raw snapshot (status=\(persistedStatus.rawValue))."
            details["status"] = persistedStatus.rawValue
        } else {
            message = "Capture fell back to raw snapshot (skill=\(draft.skillHint))."
            details["draft_status"] = draft.status.rawValue
        }
        col.add("snapshot_fallback", "warning", message, details)
        let richness = CaptureRichnessScore.evaluate(.snapshot(draft), attachmentStore: nil)
        return col.finish(metrics: CaptureQualityMetrics(
            kind: "snapshot", richnessTier: richness.tier, richnessScore: richness.detailScore,
            richnessBefore: richnessBefore, richnessAfter: richness.detailScore
        ))
    }

    @inline(__always) private static func isBlank(_ value: String) -> Bool { DataDomainUtil.isBlank(value) }
    private static func joinInts(_ values: [Int]) -> String { values.map(String.init).joined(separator: ",") }
}
