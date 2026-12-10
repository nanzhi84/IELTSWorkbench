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

    public static func parse(_ rawPath: String, allowedExternalHostCheck: ((String) -> Bool)? = nil) -> PlanTaskTarget {
        let trimmed = DataDomainUtil.trimWS(rawPath)
        guard !trimmed.isEmpty else { return .none }
        let lower = trimmed.lowercased()
        if lower == "none" || lower == "agy" || lower.hasPrefix("agy:") || lower.hasPrefix("agy?") { return .none }
        if lower == "clips" || lower.hasPrefix("clips:") || lower.hasPrefix("clips?") { return .clips }
        if lower.hasPrefix("review:") { return parseReview(remainder: String(trimmed.dropFirst(7))) }
        if lower.hasPrefix("practice:") {
            return parsePractice(remainder: String(trimmed.dropFirst(9)), allowedExternalHostCheck: allowedExternalHostCheck)
        }
        if lower.hasPrefix("/ielts/") || lower == "/ielts" {
            let inferred = inferEntryAndSkill(fromPath: lower)
            return .practice(PlanTaskPracticeTarget(skill: inferred.skill, entry: inferred.entry, explicitPath: trimmed))
        }
        if lower.hasPrefix("https://") || lower.hasPrefix("http://"),
           isAllowedPracticeDestination(trimmed, allowedExternalHostCheck: allowedExternalHostCheck),
           let url = URL(string: trimmed)
        {
            let inferred = inferEntryAndSkill(fromPath: url.path.lowercased())
            return .practice(PlanTaskPracticeTarget(skill: inferred.skill, entry: inferred.entry, explicitPath: trimmed))
        }
        return .none
    }

    private static func parseReview(remainder: String) -> PlanTaskTarget {
        let (rawHead, params) = splitPathAndQuery(remainder)
        guard let skill = parseSkillAlias(rawHead) else { return .none }
        let testName = DataDomainUtil.nonEmpty(params["test"])
        let topic = DataDomainUtil.nonEmpty(params["topic"])
        let rawPart: Int? = parsePositive(params["part"])
        let validPart: Int? = switch skill {
        case .listening: rawPart.flatMap { (1...4).contains($0) ? $0 : nil }
        case .reading: rawPart.flatMap { (1...3).contains($0) ? $0 : nil }
        case .writing, .speaking: nil
        }
        return .review(PlanTaskReviewTarget(
            skill: skill, logId: parsePositive(params["log_id"]),
            submissionId: parsePositive(params["submission_id"]), sessionId: parsePositive(params["session_id"]),
            testName: testName, part: validPart,
            taskType: skill == .writing ? parseWritingTaskType(params["task"]) : nil,
            topic: skill == .speaking ? (topic ?? testName) : topic,
            errorCode: (skill == .listening || skill == .reading) ? DataDomainUtil.nonEmpty(params["error"]) : nil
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
            ?? DataDomainUtil.nonEmpty(params["task"]).flatMap(Int.init).flatMap { ($0 == 1 || $0 == 2) ? $0 : nil }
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
            let key = DataDomainUtil.trimWS(String(kv[0])).lowercased()
            guard !key.isEmpty else { continue }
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

    internal static func parseWritingTaskType(_ raw: String?) -> WritingTaskType? {
        guard let trimmed = DataDomainUtil.nonEmpty(raw)?.lowercased() else { return nil }
        switch trimmed {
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
        guard let text = DataDomainUtil.nonEmpty(raw), let val = T(text), val > 0 else { return nil }
        return val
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
        if let m = DataDomainUtil.firstMatch(cambridgeInlineCodeRegex, in: collapsed), m.numberOfRanges >= 3,
           let br = Range(m.range(at: 1), in: collapsed), let tr = Range(m.range(at: 2), in: collapsed),
           let bookNum = Int(collapsed[br]), let testNum = Int(collapsed[tr])
        {
            let taskType: WritingTaskType? = (m.numberOfRanges >= 4 && m.range(at: 3).location != NSNotFound)
                ? Range(m.range(at: 3), in: collapsed).flatMap { PlanTaskTarget.parseWritingTaskType(String(collapsed[$0])) } : nil
            return ("cambridge\(bookNum) test \(testNum)", "cambridge\(bookNum)", taskType)
        }
        var working = collapsed
        var inlineTask: WritingTaskType?
        if let m = DataDomainUtil.firstMatch(writingTaskSuffixRegex, in: working), let r = Range(m.range, in: working) {
            let suffix = working[r].lowercased()
            if suffix.contains("1") || suffix.contains("小作文") { inlineTask = .task1 }
            else if suffix.contains("2") || suffix.contains("大作文") { inlineTask = .task2 }
            let prefix = DataDomainUtil.trimWS(String(working[..<r.lowerBound]))
            if !prefix.isEmpty { working = prefix }
        }
        if let parentKey = ObjectiveSetAssembler.parseTestName(working, skill: .reading).parentKey {
            let canonical = canonicalizeCambridgePrefix(parentKey)
            return (canonical, extractBookKey(from: canonical), inlineTask)
        }
        return (nil, extractBookKey(from: working), inlineTask)
    }

    private static func canonicalizeCambridgePrefix(_ key: String) -> String {
        let trimmed = DataDomainUtil.collapseWhitespace(key.lowercased())
        return DataDomainUtil.collapseWhitespace(DataDomainUtil.replaceMatches(cambridgePrefixRegex, in: trimmed, with: "cambridge$1"))
    }

    private static func extractBookKey(from text: String) -> String? {
        let trimmed = DataDomainUtil.collapseWhitespace(text.lowercased())
        return DataDomainUtil.firstCapture(cambridgePrefixRegex, in: trimmed).flatMap(Int.init).map { "cambridge\($0)" }
    }

    public static func normalizedPlainText(_ raw: String) -> String { DataDomainUtil.collapseWhitespace(raw).lowercased() }
}
