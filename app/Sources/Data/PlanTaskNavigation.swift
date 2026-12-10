import Foundation

// MARK: - Plan Task Navigation Models & Pure Parser (Site-Agnostic Domain Layer)

public enum PlanTaskPracticeEntry: String, Codable, CaseIterable, Hashable, Sendable {
    case cambridge, mock, zhenjing
}

public struct PlanTaskReviewTarget: Codable, Equatable, Hashable, Sendable {
    public var skill: Skill
    public var logId: Int64? = nil
    public var submissionId: Int64? = nil
    public var sessionId: Int64? = nil
    public var testName: String? = nil
    public var part: Int? = nil
    public var taskType: WritingTaskType? = nil
    public var topic: String? = nil
    public var errorCode: String? = nil

    public var clearsErrorFilter: Bool { errorCode == nil }
    public var hasExplicitSelector: Bool {
        logId != nil || submissionId != nil || sessionId != nil || taskType != nil
            || (testName?.isEmpty == false) || (topic?.isEmpty == false) || (errorCode?.isEmpty == false)
    }
}

public struct PlanTaskPracticeTarget: Codable, Equatable, Hashable, Sendable {
    public var skill: Skill? = nil
    public var entry: PlanTaskPracticeEntry = .cambridge
    public var book: Int? = nil
    public var test: Int? = nil
    public var task: Int? = nil
    public var explicitPath: String? = nil
}

public enum PlanTaskTarget: Equatable, Hashable, Sendable {
    case none
    case review(PlanTaskReviewTarget)
    case practice(PlanTaskPracticeTarget)
    case clips

    public var isJumpable: Bool { self != .none }

    private static func hasScheme(_ lower: String, _ name: String) -> Bool {
        lower == name || lower.hasPrefix("\(name):") || lower.hasPrefix("\(name)?")
    }

    public static func parse(_ rawPath: String, allowedExternalHostCheck: ((String) -> Bool)? = nil) -> PlanTaskTarget {
        guard let trimmed = DataDomainUtil.nonEmpty(rawPath) else { return .none }
        let lower = trimmed.lowercased()
        if lower == "none" || hasScheme(lower, "agy") { return .none }
        if hasScheme(lower, "clips") { return .clips }
        if lower.hasPrefix("review:") { return parseReview(remainder: String(trimmed.dropFirst(7))) }
        if lower.hasPrefix("practice:") {
            return parsePractice(remainder: String(trimmed.dropFirst(9)), allowedExternalHostCheck: allowedExternalHostCheck)
        }
        let resolvedPath: String? =
            (lower.hasPrefix("/ielts/") || lower == "/ielts") ? lower
            : ((lower.hasPrefix("https://") || lower.hasPrefix("http://"))
                && isAllowedPracticeDestination(trimmed, allowedExternalHostCheck: allowedExternalHostCheck)
                ? URL(string: trimmed)?.path.lowercased() : nil)
        guard let path = resolvedPath else { return .none }
        let inferred = inferEntryAndSkill(fromPath: path)
        return .practice(PlanTaskPracticeTarget(skill: inferred.skill, entry: inferred.entry, explicitPath: trimmed))
    }

    private static func parseReview(remainder: String) -> PlanTaskTarget {
        let (rawHead, params) = splitPathAndQuery(remainder)
        guard let skill = parseSkillAlias(rawHead) else { return .none }
        let testName = DataDomainUtil.nonEmpty(params["test"])
        let topic = DataDomainUtil.nonEmpty(params["topic"])
        let maxPart = skill == .listening ? 4 : (skill == .reading ? 3 : 0)
        let validPart: Int? = maxPart > 0 ? parsePositive(params["part"]).flatMap { (1...maxPart).contains($0) ? $0 : nil } : nil
        return .review(PlanTaskReviewTarget(
            skill: skill, logId: parsePositive(params["log_id"]),
            submissionId: parsePositive(params["submission_id"]), sessionId: parsePositive(params["session_id"]),
            testName: testName, part: validPart,
            taskType: skill == .writing ? parseWritingTaskType(params["task"]) : nil,
            topic: skill == .speaking ? (topic ?? testName) : topic,
            errorCode: maxPart > 0 ? DataDomainUtil.nonEmpty(params["error"]) : nil
        ))
    }

    private static func parsePractice(remainder: String, allowedExternalHostCheck: ((String) -> Bool)?) -> PlanTaskTarget {
        let (rawHead, params) = splitPathAndQuery(remainder)
        let head = rawHead.lowercased()
        let skill = parseSkillAlias(head)
        guard let defaultEntry = skill != nil ? PlanTaskPracticeEntry.cambridge : PlanTaskPracticeEntry(rawValue: head) else {
            return .none
        }
        let resolvedEntry: PlanTaskPracticeEntry
        if let rawEntry = DataDomainUtil.nonEmpty(params["entry"])?.lowercased() {
            guard let parsedEntry = PlanTaskPracticeEntry(rawValue: rawEntry) else { return .none }
            resolvedEntry = parsedEntry
        } else {
            resolvedEntry = defaultEntry
        }
        let explicitURL = DataDomainUtil.nonEmpty(params["url"])
        if let explicitURL, !isAllowedPracticeDestination(explicitURL, allowedExternalHostCheck: allowedExternalHostCheck) {
            return .none
        }
        let task: Int? = parseWritingTaskType(params["task"]).map { $0 == .task1 ? 1 : 2 }
            ?? parsePositive(params["task"]).flatMap { ($0 == 1 || $0 == 2) ? $0 : nil }
        return .practice(PlanTaskPracticeTarget(
            skill: skill, entry: resolvedEntry, book: parsePositive(params["book"]),
            test: parsePositive(params["test"]), task: task, explicitPath: explicitURL
        ))
    }

    private static func splitPathAndQuery(_ input: String) -> (head: String, params: [String: String]) {
        let parts = input.split(separator: "?", maxSplits: 1, omittingEmptySubsequences: false)
        let head = DataDomainUtil.trimWS(String(parts[0]))
        guard parts.count == 2 else { return (head, [:]) }
        var params: [String: String] = [:]
        for pair in parts[1].split(separator: "&", omittingEmptySubsequences: true) {
            let kv = pair.split(separator: "=", maxSplits: 1, omittingEmptySubsequences: false)
            guard let key = DataDomainUtil.nonEmpty(String(kv[0]))?.lowercased() else { continue }
            let rawVal = kv.count == 2 ? String(kv[1]) : ""
            params[key] = DataDomainUtil.trimWS(rawVal.removingPercentEncoding ?? rawVal)
        }
        return (head, params)
    }

    private static func parseSkillAlias(_ raw: String) -> Skill? {
        switch DataDomainUtil.trimWS(raw).lowercased() {
        case "listening", "listen": return .listening
        case "reading", "read": return .reading
        case "writing", "write": return .writing
        case "speaking", "speak": return .speaking
        default: return nil
        }
    }

    fileprivate static func parseWritingTaskType(_ raw: String?) -> WritingTaskType? {
        switch DataDomainUtil.nonEmpty(raw)?.lowercased() {
        case "1", "task1", "task 1", "t1": return .task1
        case "2", "task2", "task 2", "t2": return .task2
        default: return nil
        }
    }

    private static func isAllowedPracticeDestination(_ raw: String, allowedExternalHostCheck: ((String) -> Bool)?) -> Bool {
        let trimmed = DataDomainUtil.trimWS(raw)
        let lower = trimmed.lowercased()
        if lower.hasPrefix("/ielts/") || lower == "/ielts" { return true }
        guard lower.hasPrefix("https://") || lower.hasPrefix("http://"),
              let host = URL(string: trimmed)?.host?.lowercased(), !host.isEmpty,
              let check = allowedExternalHostCheck
        else { return false }
        return check(host)
    }

    private static func inferEntryAndSkill(fromPath lowerPath: String) -> (entry: PlanTaskPracticeEntry, skill: Skill?) {
        let entry: PlanTaskPracticeEntry =
            lowerPath.contains("/ielts/practice/practical") ? .zhenjing
            : (lowerPath.contains("/newmock") || lowerPath.contains("/mock") || lowerPath.contains("/paper")) ? .mock
            : .cambridge
        let skill: Skill? =
            lowerPath.contains("/listen") ? .listening
            : lowerPath.contains("/read") ? .reading
            : lowerPath.contains("/write") ? .writing
            : lowerPath.contains("/speak") ? .speaking : nil
        return (entry, skill)
    }

    private static func parsePositive<T: FixedWidthInteger>(_ raw: String?) -> T? {
        DataDomainUtil.nonEmpty(raw).flatMap(T.init).flatMap { $0 > 0 ? $0 : nil }
    }
}

public struct ResolvedPlanReviewTarget: Codable, Equatable, Hashable, Sendable {
    public let skill: Skill
    public let recordId: Int64?
    public let preferredPart: Int?
    public let errorFilter: String?
    public let clearsErrorFilter: Bool
    public let matchedBy: String
    public let found: Bool
}

public enum PlanTaskTestNameMatcher {
    private static let cambridgePrefixRegex = DataDomainUtil.rx(
        #"^(?:剑桥(?:雅思)?|剑雅|剑|cambridge(?:\s+ielts)?|c)\s*0*(\d+)\b"#, [.caseInsensitive]
    )
    private static let cambridgeInlineCodeRegex = DataDomainUtil.rx(
        #"\bc0*(\d+)[-_\s]+t0*(\d+)(?:[-_\s]+(?:task\s*|t)([12]))?\b"#, [.caseInsensitive]
    )
    private static let writingTaskSuffixRegex = DataDomainUtil.rx(
        #"(?:[\s\-_/·|:—–]+(?:task\s*[12]|t[12]|小作文|大作文)|(?:小作文|大作文))$"#, [.caseInsensitive]
    )

    public static func canonicalObjectiveIdentity(_ raw: String, skill: Skill) -> (parentKey: String?, sectionPart: Int?) {
        let parsed = ObjectiveSetAssembler.parseTestName(raw, skill: skill)
        return (parsed.parentKey.map(canonicalizeCambridgePrefix), parsed.sectionPart)
    }

    public static func canonicalWritingIdentity(_ raw: String) -> (testKey: String?, bookKey: String?, inlineTask: WritingTaskType?) {
        let collapsed = DataDomainUtil.collapseWhitespace(raw)
        guard !collapsed.isEmpty else { return (nil, nil, nil) }
        if let m = DataDomainUtil.firstMatch(cambridgeInlineCodeRegex, in: collapsed),
           let bookNum = DataDomainUtil.capture(m, 1, in: collapsed).flatMap(Int.init),
           let testNum = DataDomainUtil.capture(m, 2, in: collapsed).flatMap(Int.init)
        {
            let taskType = PlanTaskTarget.parseWritingTaskType(DataDomainUtil.capture(m, 3, in: collapsed))
            return ("cambridge\(bookNum) test \(testNum)", "cambridge\(bookNum)", taskType)
        }
        var working = collapsed
        var inlineTask: WritingTaskType?
        if let m = DataDomainUtil.firstMatch(writingTaskSuffixRegex, in: working), let r = Range(m.range, in: working) {
            let suffix = working[r].lowercased()
            if suffix.contains("1") || suffix.contains("小作文") { inlineTask = .task1 }
            else if suffix.contains("2") || suffix.contains("大作文") { inlineTask = .task2 }
            if let prefix = DataDomainUtil.nonEmpty(String(working[..<r.lowerBound])) { working = prefix }
        }
        if let parentKey = ObjectiveSetAssembler.parseTestName(working, skill: .reading).parentKey {
            let canonical = canonicalizeCambridgePrefix(parentKey)
            return (canonical, extractBookKey(from: canonical), inlineTask)
        }
        return (nil, extractBookKey(from: working), inlineTask)
    }

    private static func canonicalizeCambridgePrefix(_ key: String) -> String {
        let replaced = DataDomainUtil.replaceMatches(cambridgePrefixRegex, in: normalizedPlainText(key), with: "cambridge$1")
        return DataDomainUtil.collapseWhitespace(replaced)
    }

    private static func extractBookKey(from text: String) -> String? {
        DataDomainUtil.firstCapture(cambridgePrefixRegex, in: normalizedPlainText(text)).flatMap(Int.init).map { "cambridge\($0)" }
    }

    public static func normalizedPlainText(_ raw: String) -> String { DataDomainUtil.collapseWhitespace(raw).lowercased() }
}
