import Darwin
import Foundation
import IELTSData

internal extension String {
    var webTrimmed: String { trimmingCharacters(in: .whitespacesAndNewlines) }
    var webLowerTrimmed: String { webTrimmed.lowercased() }
}

internal enum WebSharedJSON {
    static let decoder = JSONDecoder()
    static let defaultKoolearnOriginURL = URL(string: "https://liuxue.koolearn.com/")!

    static func isKoolearnHost(_ rawHost: String?) -> Bool {
        guard let host = rawHost?.lowercased(), !host.isEmpty else { return false }
        return host == "koolearn.com" || host.hasSuffix(".koolearn.com")
    }

    static func canonicalPracticeHost(_ rawHost: String) -> String {
        let h = rawHost.lowercased()
        return h == "ielts.koolearn.com" ? "liuxue.koolearn.com" : h
    }

    static func isHTTPURL(_ url: URL) -> Bool { ["https", "http"].contains(url.scheme?.lowercased() ?? "") }
    static func isURLCancelledError(_ error: Error) -> Bool {
        let ns = error as NSError
        return ns.domain == NSURLErrorDomain && ns.code == NSURLErrorCancelled
    }

    static func jsStringLiteral(_ value: String) -> String {
        guard let data = try? JSONSerialization.data(withJSONObject: [value]),
              let arr = String(data: data, encoding: .utf8), arr.count >= 2 else { return "\"\"" }
        return String(arr.dropFirst().dropLast())
    }

    static func decodeDict(from raw: Any) -> [String: Any]? {
        if let dict = raw as? [String: Any] { return dict }
        return (raw as? String)?.data(using: .utf8).flatMap { (try? JSONSerialization.jsonObject(with: $0)) as? [String: Any] }
    }

    static func stringValue(_ raw: Any?) -> String? {
        if let str = raw as? String { return str }
        if let num = raw as? NSNumber, CFGetTypeID(num) != CFBooleanGetTypeID() { return num.stringValue }
        return nil
    }

    private static func numericDouble(_ raw: Any?) -> Double? {
        if let d = raw as? Double { return d.isFinite ? d : nil }
        if let num = raw as? NSNumber, CFGetTypeID(num) != CFBooleanGetTypeID() { return num.doubleValue.isFinite ? num.doubleValue : nil }
        return nil
    }

    static func intValue(_ raw: Any?) -> Int? {
        if let v = raw as? Int { return v }
        if let d = numericDouble(raw), d >= Double(Int.min), d <= Double(Int.max) { return Int(d) }
        return (raw as? String).flatMap { Int($0.webTrimmed) }
    }

    static func doubleValue(_ raw: Any?) -> Double? {
        numericDouble(raw) ?? (raw as? String).flatMap { Double($0.webTrimmed) }.flatMap { $0.isFinite ? $0 : nil }
    }

    static func boolValue(_ raw: Any?) -> Bool? {
        if let b = raw as? Bool { return b }
        if let num = raw as? NSNumber { return CFGetTypeID(num) == CFBooleanGetTypeID() ? num.boolValue : (num.intValue != 0) }
        guard let str = raw as? String else { return nil }
        let l = str.webLowerTrimmed
        return ["1", "true", "yes"].contains(l) ? true : (["0", "false", "no"].contains(l) ? false : nil)
    }

    static func stringArray(_ raw: Any?) -> [String] { (raw as? [String]) ?? (raw as? [Any])?.compactMap(stringValue) ?? [] }

    static func resolvedKoolearnOriginURL(from sourceUrl: String?) -> URL {
        guard let raw = sourceUrl?.webTrimmed, !raw.isEmpty, let parsed = URL(string: raw),
              isHTTPURL(parsed), isKoolearnHost(parsed.host),
              let host = parsed.host?.lowercased() else { return defaultKoolearnOriginURL }
        return URL(string: "https://\(host)\(parsed.port.map { ":\($0)" } ?? "")/") ?? defaultKoolearnOriginURL
    }

    static func resolveCandidateURLString(_ trimmed: String, sourceUrl: String?) -> String? {
        if trimmed.hasPrefix("//") { return "https:\(trimmed)" }
        if trimmed.hasPrefix("/") {
            return URL(string: trimmed, relativeTo: resolvedKoolearnOriginURL(from: sourceUrl))?.absoluteURL.absoluteString
        }
        return trimmed
    }
}

private extension Sequence {
    @inline(__always)
    func firstMapped<R>(_ transform: (Element) -> R?) -> R? {
        for item in self { if let value = transform(item) { return value } }
        return nil
    }
}

private extension Dictionary where Key == String, Value == Any {
    func dict(_ key: String) -> [String: Any]? { self[key] as? [String: Any] }
    func dictArray(_ key: String) -> [[String: Any]]? { self[key] as? [[String: Any]] }
    func str(_ key: String) -> String? { WebSharedJSON.stringValue(self[key]) }
    func int(_ key: String) -> Int? { WebSharedJSON.intValue(self[key]) }
    func trimmed(_ key: String) -> String { str(key)?.webTrimmed ?? "" }
    func nonEmpty(_ key: String) -> String? {
        let t = trimmed(key)
        return t.isEmpty ? nil : t
    }
    func lower(_ key: String) -> String { trimmed(key).lowercased() }
    func strArr(_ key: String) -> [String] { WebSharedJSON.stringArray(self[key]) }
    @inline(__always) func firstStr(_ keys: [String]) -> String? { keys.firstMapped(str) }
    @inline(__always) func firstNonEmpty(_ keys: [String]) -> String? { keys.firstMapped(nonEmpty) }
    @inline(__always) func firstInt(_ keys: [String]) -> Int? { keys.firstMapped(int) }
    @inline(__always) func firstVal(_ keys: [String]) -> Any? { keys.firstMapped { self[$0] } }
    @inline(__always) func firstDictArray(_ keys: [String]) -> [[String: Any]]? { keys.firstMapped(dictArray) }
}

public struct CaptureParseDiagnostic: Codable, Equatable, Hashable, Sendable {
    public let code, severity, message: String
    public var details: [String: String]? = nil
}

public struct CaptureBridgeRecentError: Codable, Equatable, Hashable, Sendable {
    public let stage, name, msg: String
    public init(stage: String, name: String, msg: String) { self.stage = stage; self.name = name; self.msg = msg }
}

public struct CaptureBridgeTelemetry: Codable, Equatable, Hashable, Sendable {
    public let triggerSource: String
    public let completenessTier, payloadBytes, jsErrors, trimmedExcerptCount, evictedResultApiCount: Int
    public var attemptGroupID: String? = nil
    public var routeToDispatchMs: Double? = nil, jsCaptureMs: Double? = nil
    public var recentErrors: [CaptureBridgeRecentError] = []
    public var totalJsErrors: Int = 0, totalTrimmedExcerptCount: Int = 0, totalEvictedResultApiCount: Int = 0

    public init(
        triggerSource: String, completenessTier: Int, payloadBytes: Int,
        jsErrors: Int, trimmedExcerptCount: Int, evictedResultApiCount: Int,
        attemptGroupID: String? = nil, routeToDispatchMs: Double? = nil, jsCaptureMs: Double? = nil,
        recentErrors: [CaptureBridgeRecentError] = [],
        totalJsErrors: Int = 0, totalTrimmedExcerptCount: Int = 0, totalEvictedResultApiCount: Int = 0
    ) {
        self.triggerSource = triggerSource; self.completenessTier = completenessTier; self.payloadBytes = payloadBytes
        self.jsErrors = jsErrors; self.trimmedExcerptCount = trimmedExcerptCount; self.evictedResultApiCount = evictedResultApiCount
        self.attemptGroupID = attemptGroupID; self.routeToDispatchMs = routeToDispatchMs; self.jsCaptureMs = jsCaptureMs
        self.recentErrors = recentErrors; self.totalJsErrors = totalJsErrors
        self.totalTrimmedExcerptCount = totalTrimmedExcerptCount; self.totalEvictedResultApiCount = totalEvictedResultApiCount
    }

    internal var diagnosticsMap: [String: Int] {
        ["js_errors": jsErrors, "trimmed_excerpt": trimmedExcerptCount, "evicted_result_api": evictedResultApiCount].filter { $0.value > 0 }
    }
    internal var totalDiagnosticsMap: [String: Int] {
        ["total_js_errors": totalJsErrors, "total_trimmed_excerpt": totalTrimmedExcerptCount, "total_evicted_result_api": totalEvictedResultApiCount].filter { $0.value > 0 }
    }
}

public struct CaptureParseResult: Sendable {
    public let draft: CaptureDraft
    public let sourceUrl, pageKind, outerFingerprint: String
    public var errorCode: String? = nil, errorDetail: String? = nil
    public var diagnostics: [CaptureParseDiagnostic] = []
    public var bridgeTelemetry: CaptureBridgeTelemetry? = nil
    public var parseMs: Double = 0
    public var parseSource: String? = nil
    public var parseMeta: [String: String] = [:]
    public var canonicalIdentity: CaptureCanonicalIdentity? = nil
}

public enum KoolearnCaptureParser {
    private static let logger = ObsLog.logger(category: "KoolearnCaptureParser")

    private final class ParseDiagnosticCollector {
        private(set) var items: [CaptureParseDiagnostic] = []
        func add(code: String, severity: String, message: String, details: [String: String]? = nil) {
            guard items.count < 64 else { return }
            items.append(CaptureParseDiagnostic(code: code, severity: severity, message: message, details: details))
        }
    }

    private final class BranchRejectReasons { var writing = "not_attempted", objective = "not_attempted", speaking = "not_attempted" }

    private struct CacheEntry {
        let url, lowerURL, method, timestamp, passageKey, requestPassageKey, entityId, resultId: String
        let bodyDict, requestBody: [String: Any]?
        let queryParams: [String: String]
        func query(_ keys: [String]) -> String? { keys.firstMapped { queryParams[$0.lowercased()] } }
    }

    private struct IdentityHints {
        let skill, canonicalUrl, hostNormalized, entityId, resultId, resultId2, writingNoteId: String
        let isMock: Bool
        let taskType, serialNumber: String
        let partKeys, titleCandidates: [String]

        static let empty = IdentityHints(
            skill: "", canonicalUrl: "", hostNormalized: "", entityId: "", resultId: "", resultId2: "",
            writingNoteId: "", isMock: false, taskType: "", serialNumber: "", partKeys: [], titleCandidates: []
        )
    }

    private struct Envelope {
        let sourceUrl, pageTitle, skillHint, sourceFingerprint: String
        let routePassageKey, routeEntityId, routeResultId, routeResultId2, routeSerialNumber: String
        let identityHints: IdentityHints
        let dom: [String: Any]
        let networkCache, orderedCache: [CacheEntry]
        let diagnostics: ParseDiagnosticCollector
        let rejectReasons: BranchRejectReasons
    }

    private static let knownSpeakers: Set<String> = [
        "man", "woman", "narrator", "announcer", "tutor", "student", "professor", "lecturer",
        "interviewer", "interviewee", "receptionist", "guide", "presenter", "host", "guest",
        "agent", "customer", "officer", "librarian", "speaker 1", "speaker 2", "speaker a", "speaker b",
    ]
    private static let sharedPoolTypes: Set<String> = ["heading", "matching", "summary_word_bank", "multi_mcq", "map"]
    private static let sensitiveJSONExactKeys: Set<String> = [
        "cookie", "set-cookie", "authorization", "proxy-authorization",
        "token", "accesstoken", "access_token", "refreshtoken", "refresh_token", "idtoken", "id_token",
        "ticket", "secret", "password", "passwd", "pwd", "session", "sessionid", "session_id", "jsessionid", "sid",
        "phone", "mobile", "telephone", "tel", "email", "mail", "useremail", "user_email", "userphone", "user_phone",
        "account", "accountid", "account_id", "sign", "signature", "apikey", "api_key", "accesskey", "access_key",
    ]
    private static let sensitiveJSONKeySubstrings: [String] = [
        "cookie", "authorization", "token", "ticket", "secret", "password", "passwd",
        "session", "phone", "mobile", "email", "signature", "apikey", "api_key", "access_key",
    ]
    private static let rawJSONQuotedSecretRegex = rx(
        #""([^"\\]{0,48}?(?:cookie|authorization|token|ticket|secret|password|passwd|session|phone|mobile|email|signature|api[_-]?key|access[_-]?key)[^"\\]{0,24})"\s*:\s*"[^"]*""#,
        .caseInsensitive
    )
    private static let rawRelativeQuerySecretRegex = rx(
        #"([?&#][^=&#\s"'<>]*?(?:token|ticket|cookie|auth|sign|signature|key|secret|password|passwd|session|sid|phone|mobile|email|user|account)[^=&#\s"'<>]*)=([^&#\s"'<>]*)"#,
        .caseInsensitive
    )
    private static let objectiveImageHTMLKeys = ["stem", "content", "description", "describe", "questionStem", "materialStem", "prompt"]
    private static let objectiveDirectImageURLKeys = [
        "imageUrl", "image_url", "picUrl", "pic_url", "imgUrl", "img_url", "chartUrl", "chart_url",
        "pictureUrl", "picture_url", "diagramUrl", "diagram_url",
    ]
    private static let objectiveImageArrayKeys = ["imageUrls", "image_urls"]
    private static let bodyResultIdKeys = [
        "testResultId", "test_result_id", "resultId", "result_id", "reportId", "report_id",
        "recordId", "record_id", "examId", "exam_id", "attemptId", "attempt_id",
    ]
    private static let resultIdQueryKeys = ["test"] + bodyResultIdKeys
    private static let audioUrlKeys = [
        "audioUrl", "audio_url", "audio", "audioSrc", "audio_src", "mp3Url", "mp3_url", "mp3",
        "mediaUrl", "voiceUrl", "voice_url", "listenUrl", "listen_url",
    ]
    private static let nonEntityRouteSlugs: Set<String> = [
        "answer", "result", "end", "lyric", "index", "list", "practice", "report",
        "analysis", "detail", "test", "mock", "newmock", "paper", "practical",
    ]
    private static let durationSecKeys = ["useTime", "use_time", "durationSec", "duration_sec"]
    private static let wordCountKeys = ["wordCount", "word_count"]
    private static let urlSkillTokens: [(String, [String])] = [
        ("listening", ["section=listening", "/listen", "listening"]), ("reading", ["section=reading", "/read", "reading"]),
        ("writing", ["section=writing", "/write", "writing"]), ("speaking", ["section=speaking", "/speak", "speaking"]),
    ]
    private static let textSkillTokens: [(String, [String])] = [
        ("listening", ["listening", "听力"]), ("reading", ["reading", "阅读"]),
        ("writing", ["writing", "写作", "作文"]), ("speaking", ["speaking", "口语"]),
    ]
    private static let tfngNeedles = [
        "true if the statement agrees", "yes if the statement agrees",
        "yes if the statements agree", "do the following statements agree",
    ]
    private static let headingNeedles = [
        "list of headings", "choose the correct heading",
        "correct heading for each paragraph", "correct heading for each section",
    ]
    private static let multiMcqNeedles = [
        "choose two letters", "choose three letters", "choose two of the following",
        "which two of the following", "which three of the following",
    ]
    private static let summaryBoxNeedles = ["list of words", "from the box"]
    private static let mapNeedles = ["label the map", "label the plan", "label the diagram"]
    private static let matchingNeedles = [
        "match each ", "list of people", "list of researchers", "list of findings", "answers from the box",
        "which paragraph contains the following information", "which section contains the following information",
        "complete each sentence with the correct ending",
    ]
    private static let matchingBoxFollowupNeedles = ["next to questions", "write the correct letter"]
    private static let gapFillNeedles = [
        "complete the notes", "complete the table", "complete the sentences", "complete the flow-chart",
        "complete the summary", "one word only", "no more than",
    ]

    private static func rx(_ p: String, _ o: NSRegularExpression.Options = []) -> NSRegularExpression? {
        try? NSRegularExpression(pattern: p, options: o)
    }

    private static let partTokenInMediaURLRegex = rx(#"(?:^|[^a-z0-9])(?:part|section|passage|p|s)[_-]?0*([1-4])(?:[^0-9]|$)"#, .caseInsensitive)
    private static let domTranscriptPartHeadingRegex = rx(#"^\s*(?:listening\s+|reading\s+)?(?:part|section|passage)\s*0*([1-4])\b"#, .caseInsensitive)
    private static let siblingPartRegex = rx("^(.+?\\s+(?:Part|Passage)\\s+)(\\d+)$", .caseInsensitive)
    private static let trailingPartSuffixRegex = rx(#"\s*(?:Part|Passage|Section)\s*[1-4]\s*$"#, .caseInsensitive)
    private static let readingPartRegex = rx("(?:passage\\s*([1-3])|_p([1-3])\\b)", .caseInsensitive)
    private static let listeningPartRegex = rx("(?:(?:part|section)\\s*([1-4])|_[ps]([1-4])\\b)", .caseInsensitive)
    private static let headingTagRegex = rx(#"<h([1-3])\b[^>]*>([\s\S]*?)</h\1>"#, .caseInsensitive)
    private static let sectionLabelHeadingRegex = rx(#"^(?:reading\s+)?passage\s*\d+\s*[:.\-–—]?$"#, .caseInsensitive)
    private static let boldParagraphLabelRegex = rx(
        #"^\s*(?:<(?:strong|b|span|em)\b[^>]*>\s*)+(?:(?:Paragraph|Section)\s+)?([A-Z])(?:\s*[.\):–—])?\s*(?:</(?:strong|b|span|em)>\s*)+([\s\S]*)$"#
    )
    private static let standaloneParagraphLabelRegex = rx(#"^(?:(?:Paragraph|Section)\s+)?([A-Z])[.\):–—]?$"#)
    private static let inlineParagraphPatterns: [(regex: NSRegularExpression?, strong: Bool)] = [
        (rx(#"^(?:Paragraph|Section)\s+([A-Z])(?:[.\):–—]+|\s+)(.+)$"#), true),
        (rx(#"^([A-Z])[.\):–—]\s+(.+)$"#), true),
        (rx(#"^([A-Z])\s+([A-Za-z0-9"'“‘(].+)$"#), false),
    ]
    private static let speakerPrefixRegex = rx(#"^([A-Za-z][A-Za-z0-9 .'-]{1,22}):\s+(.+)$"#)
    private static let audioUrlExtRegex = rx(#"\.(mp3|m4a|aac|wav|ogg)(\?|#|$)"#, .caseInsensitive)
    private static let audioSrcTagRegex = rx(#"<(?:audio|source)\b[^>]*\bsrc\s*=\s*["']([^"']+)["']"#, .caseInsensitive)
    private static let imgTagFullRegex = rx(#"<img\b[^>]*>"#, .caseInsensitive)
    private static let imgDataSrcAttrRegex = rx(#"(?:[\s/"'])data-(?:src|original|lazy-src)\s*=\s*(?:"([^"]+)"|'([^']+)'|((?:[^\s"'<>`/]|/(?!>))+))"#, .caseInsensitive)
    private static let imgSrcAttrRegex = rx(#"(?:[\s/"'])src\s*=\s*(?:"([^"]+)"|'([^']+)'|((?:[^\s"'<>`/]|/(?!>))+))"#, .caseInsensitive)
    private static let imgAltJunkRegex = rx(#"\balt\s*=\s*["'][^"']*(?:vip|会员|二维码|扫码|icon|logo)[^"']*["']"#, .caseInsensitive)
    private static let junkImageUrlRegex = rx(
        #"(?:^|[/_.-])(?:vip[-_]?0?\d*|qrcode|qr[-_]?code|avatar|logo|icon|emoji|banner|advert|loading|spinner|placeholder|badge|arrow|close|btn|star|collect|kefu|meiqia|mini[-_]?program)(?:[/_.-]|$)"#,
        .caseInsensitive
    )
    private static let writeReportIdRegex = rx("/write/report/([a-zA-Z0-9_-]+)", .caseInsensitive)
    private static let objectivePathResultIdRegex = rx(#"/ielts/(?:listen|read)/(?:result|report|analysis|detail)/([a-zA-Z0-9_-]+)(?:\.(?:html|json))?(?:/|$)"#, .caseInsensitive)
    private static let trailingQuestionAnchorRegex = rx(#"\s+\d{1,2}\s+(?:Paragraph|Section|[A-Z])"#)
    private static let scriptStyleBlockRegex = rx(#"<(script|style|noscript|template)\b[\s\S]*?</\1>"#, .caseInsensitive)
    private static let tableCellSeparatorRegex = rx(#"</t[dh]>\s*<t[dh]\b[^>]*>"#, .caseInsensitive)
    private static let tableRowEndRegex = rx(#"</tr>"#, .caseInsensitive)
    private static let writingCodeNormalizeRegex = rx(
        #"(?:剑(?:桥)?(?:雅(?:思)?)?\s*\d+\s+)?(?:ielts[-_]+(?:app[-_]+)?)?(?<![A-Za-z0-9])C0*(\d{1,2})[-_\s]*(?:(?:xz|writ(?:e|ing))[-_\s]+)?T0*(\d{1,2})[-_\s]*(?:Task\s*|T)([12])(?![A-Za-z0-9])"#,
        .caseInsensitive
    )
    private static let duplicateLeadingWritingTaskRegex = rx(#"^Task\s*([12])\s+(剑\d+\s+Test\s+\d+\s+Task\s+\1)\b"#, .caseInsensitive)
    private static let writingPromptTimingPrefixRegex = rx(#"^\s*you\s+should\s+spend\s+about\s+\d+\s+minutes?\s+on\s+this\s+task\.?\s*"#, .caseInsensitive)
    private static let writingTestCodeOnlyRegex = rx(
        #"(?:剑(?:桥)?(?:雅(?:思)?)?\s*\d+\s+)?\bC0*(\d{1,2})[-_\s]+T0*(\d{1,2})\b(?!\s*(?:Task|Part|Passage|Section|[-_]))"#,
        .caseInsensitive
    )
    private static let specificSectionTokenRegex = rx(
        #"(?:\b(?:test|passage|part|section|task)\s*\d+|\b(?:t\d+\s*p\d+|p\d+|s\d+)\b|第\s*\d+\s*[套篇部分题]|[小大]作文|模考\s*\d+|\d{4}[/-]\d{1,2}[/-]\d{1,2})"#,
        .caseInsensitive
    )
    private static let coarseBookOnlyRegex = rx(
        #"^(?:(?:剑(?:桥)?(?:雅(?:思)?)?|cambridge(?:\s+ielts)?|c)\s*\d{1,2}|(?:雅思)?(?:真题|真经|模考|阅读|听力|写作|口语)(?:真题|练习|题库|真经)?)$"#,
        .caseInsensitive
    )
    private static let inlineHtmlBlockIndicatorRegex = rx(#"</?(?:p|div|br|span|strong|em|b|i|li|section|article|blockquote|pre)\b"#, .caseInsensitive)
    private static let speakingRecordTimestampRegex = rx(#"ieltsrecord_(\d{13})\b"#, .caseInsensitive)
    private static let speakingFingerprintDateRegex = rx(#":(\d{4}-\d{2}-\d{2})$"#)
    private static let speakingPartCodeRegex = rx(#"(?:^|[_-])(?:part|p)([1-3])(?:$|[_-]|__)"#, .caseInsensitive)

    private static let htmlEntityMap: [String: String] = [
        "nbsp": " ", "ensp": " ", "emsp": " ", "thinsp": " ", "amp": "&", "lt": "<", "gt": ">", "quot": "\"", "apos": "'",
        "rsquo": "’", "lsquo": "‘", "rdquo": "”", "ldquo": "“", "mdash": "—", "ndash": "–", "hellip": "...",
        "pound": "£", "euro": "€", "yen": "¥", "cent": "¢", "copy": "©", "reg": "®", "trade": "™", "deg": "°",
        "times": "×", "divide": "÷", "minus": "−", "plusmn": "±", "bull": "•", "middot": "·", "laquo": "«", "raquo": "»",
        "frac12": "½", "frac14": "¼", "frac34": "¾",
    ]
    private static let romanOptionKeys = ["i", "ii", "iii", "iv", "v", "vi", "vii", "viii", "ix", "x", "xi", "xii"]
    private static let letterOptionKeys = ["A", "B", "C", "D", "E", "F", "G", "H", "I", "J"]
    private static let romanOptionAnchorRegexes = buildOptionAnchorRegexes(romanOptionKeys, caseInsensitive: true)
    private static let letterOptionAnchorRegexes = buildOptionAnchorRegexes(letterOptionKeys, caseInsensitive: false)

    private static func buildOptionAnchorRegexes(_ keys: [String], caseInsensitive: Bool) -> [String: NSRegularExpression] {
        let opts: NSRegularExpression.Options = caseInsensitive ? [.caseInsensitive] : []
        return Dictionary(uniqueKeysWithValues: keys.compactMap { k in
            rx("(?:^|\\s)(\(k))[.):]\\s+(?=[A-Za-z0-9\"'“‘(])", opts).map { (k, $0) }
        })
    }

    private static func normalizeNewlines(_ s: String) -> String {
        s.replacingOccurrences(of: "\r\n", with: "\n").replacingOccurrences(of: "\r", with: "\n")
    }
    private static func parseClockSeconds(_ raw: String) -> Double? {
        let p = raw.webTrimmed.split(separator: ":").compactMap { Double($0) }
        guard p.allSatisfy({ $0 >= 0 }) else { return nil }
        return p.count == 2 ? (p[0] * 60.0 + p[1]) : (p.count == 3 ? (p[0] * 3600.0 + p[1] * 60.0 + p[2]) : nil)
    }
    private static func objectiveFallbackTitle(for skill: Skill) -> String {
        skill == .listening ? "IELTS Listening Practice" : "IELTS Reading Practice"
    }
    private static func dedupMapped<S: Sequence>(_ items: S, _ transform: (S.Element) -> String?) -> [String] {
        var seen = Set<String>()
        return items.compactMap(transform).filter { seen.insert($0).inserted }
    }
    private static func dedup(_ items: [String]) -> [String] { dedupMapped(items) { $0 } }

    public static func resolveObjectiveResultURL(
        skill: Skill, testName: String, sourceUrl: String, captureFingerprint: String,
        relatedClipSourceUrl: String?, siblingClipEntries: [(sourceTest: String, sourceUrl: String)] = []
    ) -> String? {
        let trimmedSource = sourceUrl.webTrimmed
        if !trimmedSource.isEmpty { return trimmedSource }
        guard skill == .reading || skill == .listening else { return nil }
        let prefix = "koolearn:\(skill.rawValue):result:"
        let path = skill == .reading ? "/ielts/read/result/" : "/ielts/listen/result/"
        let fp = captureFingerprint.webTrimmed
        guard fp.lowercased().hasPrefix(prefix) else { return nil }
        let testResultId = String(fp.dropFirst(prefix.count)).webTrimmed
        let isCleanToken: (String) -> Bool = { !$0.isEmpty && !$0.contains { $0.isWhitespace || $0 == "/" || $0 == "?" || $0 == "&" } }
        guard isCleanToken(testResultId) else { return nil }
        let clipRaw = relatedClipSourceUrl?.webTrimmed ?? ""
        let clipQid = clipRaw.isEmpty ? nil : queryValue(in: clipRaw, keys: ["id"]).flatMap { isCleanToken($0) ? $0 : nil }
        guard let questionId = clipQid ?? inferQuestionIdFromSiblingClips(testName: testName, siblingClipEntries: siblingClipEntries),
              !questionId.isEmpty else { return nil }
        return "https://liuxue.koolearn.com\(path)?id=\(questionId)&test=\(testResultId)&source=order"
    }

    private static func inferQuestionIdFromSiblingClips(
        testName: String, siblingClipEntries: [(sourceTest: String, sourceUrl: String)]
    ) -> String? {
        let trimmedName = testName.webTrimmed
        guard !siblingClipEntries.isEmpty, !trimmedName.isEmpty,
              let groups = regexGroups(siblingPartRegex, in: trimmedName), groups.count >= 2,
              let targetPart = Int(groups[1]), targetPart >= 1 else { return nil }
        let targetPrefix = groups[0]
        var idsByPart: [Int: Set<Int>] = [:]
        for entry in siblingClipEntries {
            let entryTest = entry.sourceTest.webTrimmed
            guard entryTest.hasPrefix(targetPrefix) else { continue }
            let rem = String(entryTest.dropFirst(targetPrefix.count))
            guard !rem.isEmpty, rem.allSatisfy({ $0.isASCII && $0.isNumber }),
                  let siblingPart = Int(rem), siblingPart >= 1, siblingPart != targetPart,
                  let idStr = queryValue(in: entry.sourceUrl.webTrimmed, keys: ["id"]),
                  idStr.allSatisfy({ $0.isASCII && $0.isNumber }), let numericId = Int(idStr), numericId > 0 else { continue }
            idsByPart[siblingPart, default: []].insert(numericId)
        }
        guard idsByPart.values.allSatisfy({ $0.count == 1 }) else { return nil }
        let sorted = idsByPart.compactMap { part, ids in ids.first.map { (part: part, id: $0) } }.sorted { $0.part < $1.part }
        guard sorted.count >= 2,
              sorted.dropFirst().allSatisfy({ ($0.id - sorted[0].id) == ($0.part - sorted[0].part) }) else { return nil }
        let inferredId = sorted[0].id + (targetPart - sorted[0].part)
        return inferredId > 0 ? String(inferredId) : nil
    }

    public static func parse(payloadData: Data) throws -> CaptureDraft { parseWithDiagnostics(payloadData: payloadData).draft }

    public static func parseWithDiagnostics(
        payloadData: Data,
        observabilityRecorder: ObservabilityRecorder? = nil,
        trace: ObsTraceContext? = nil,
        runId: String? = nil
    ) -> CaptureParseResult {
        let parseSpan = observabilityRecorder?.startSpan(
            name: "capture_parse", kind: .captureStage, parent: trace, persistPerfSample: false
        )
        let startNs = RuntimePerfSampler.monotonicUptimeNanoseconds()
        let collector = ParseDiagnosticCollector()
        let rejects = BranchRejectReasons()
        func elapsedMs() -> Double { Double(RuntimePerfSampler.monotonicUptimeNanoseconds() &- startNs) / 1_000_000.0 }
        func finish(_ result: CaptureParseResult, status: ObsSpanStatus) -> CaptureParseResult {
            if let recorder = observabilityRecorder {
                var attrs: [String: String] = ["page_kind": result.pageKind]
                if let src = result.parseSource, !src.isEmpty { attrs["parse_source"] = src }
                if let err = result.errorCode, !err.isEmpty { attrs["error_code"] = err }
                let spanTrace = parseSpan?.context ?? trace
                _ = parseSpan?.end(status: status, attributes: attrs)
                recorder.recordCaptureStage(
                    stage: .parse, durationMs: result.parseMs, runId: runId, pageKind: result.pageKind,
                    attemptGroupId: result.bridgeTelemetry?.attemptGroupID, trace: spanTrace, extra: attrs
                )
            }
            return result
        }
        func failSnapshot(
            code: String, detail: String, url: String = "", title: String = "", skill: String = "unknown",
            pageKind: String = "snapshot", fp: String = "", telemetry: CaptureBridgeTelemetry? = nil,
            parseMeta: [String: String] = [:]
        ) -> CaptureParseResult {
            CaptureParseResult(
                draft: .snapshot(RawSnapshotDraft(
                    sourceUrl: url, pageTitle: title, skillHint: skill,
                    payloadJson: String(data: payloadData, encoding: .utf8) ?? "{}", status: .pending
                )),
                sourceUrl: url, pageKind: pageKind, outerFingerprint: fp, errorCode: code, errorDetail: detail,
                diagnostics: collector.items, bridgeTelemetry: telemetry, parseMs: elapsedMs(),
                parseSource: "snapshot_fallback", parseMeta: parseMeta
            )
        }
        func failInvalidJSON(_ code: String, _ detail: String) -> CaptureParseResult {
            collector.add(code: code, severity: "error", message: detail)
            logger.warning("Capture parse failed (\(code, privacy: .public)): \(ObsSanitizer.sanitizeText(detail, maxLength: 200), privacy: .public)")
            return finish(failSnapshot(code: code, detail: detail), status: .error)
        }
        let decodedAny: Any
        do { decodedAny = try JSONSerialization.jsonObject(with: payloadData) } catch {
            return failInvalidJSON("invalid_json", "Invalid capture JSON: \(error.localizedDescription)")
        }
        guard let decodedRoot = decodedAny as? [String: Any] else {
            return failInvalidJSON("invalid_json_root", "Top-level capture JSON is not an object.")
        }
        let outerFp = decodedRoot.trimmed("source_fingerprint")
        let root = (decodedRoot["source_url"] == nil ? decodedRoot.dict("payload") : nil) ?? decodedRoot
        let bridgeTelemetry = extractBridgeTelemetry(envelopeRoot: decodedRoot, payloadRoot: root, payloadBytes: payloadData.count)
        let sourceUrl = root.str("source_url") ?? ""
        let pageTitle = root.str("page_title") ?? ""
        let sourceFingerprint = root.nonEmpty("source_fingerprint") ?? outerFp
        let dom = root.dict("dom") ?? [:]
        let networkCache = mergeCacheEntries(
            pinned: parseCacheEntries(root["pinned_cache"]), ring: parseCacheEntries(root["network_cache"])
        )
        let identityHints = extractIdentityHints(from: root, envelopeRoot: decodedRoot)
        let rawSkillHint = root.lower("skill_hint")
        let effectiveExplicitSkill = (rawSkillHint.isEmpty || rawSkillHint == "unknown") ? identityHints.skill : rawSkillHint
        let resolvedSkillHint = resolveSkillHint(explicit: effectiveExplicitSkill, sourceUrl: sourceUrl, pageTitle: pageTitle, dom: dom)
        let routeCtx = root.dict("route_context")
        let routeQuery = parseQueryParams(from: sourceUrl)
        func routeToken(_ ctxKey: String, _ queryKeys: [String] = [], fallback: String = "") -> String {
            let fb = queryKeys.isEmpty ? nil : queryKeys.firstMapped { routeQuery[$0.lowercased()] }
            let primary = (routeCtx?.str(ctxKey) ?? fb ?? "").webLowerTrimmed
            return primary.isEmpty ? fallback : primary
        }
        let routePassageKey = (routeCtx?.str("passage_key") ?? "").lowercased()
        let routeEntityId = routeToken("entity_id", ["id", "paperId", "questionId", "questionCode"], fallback: identityHints.entityId)
        let routeResultId = routeToken("result_id", resultIdQueryKeys, fallback: identityHints.resultId)
        let routeResultId2 = routeToken("result_id_2", ["test2", "resultId2", "testResultId2"], fallback: identityHints.resultId2)
        let routeSerialNumber = routeToken("serial_number", fallback: identityHints.serialNumber)
        let orderedCache = computeRouteOrderedCache(
            sourceUrl: sourceUrl, routePassageKey: routePassageKey,
            routeEntityId: routeEntityId, routeResultId: routeResultId, routeResultId2: routeResultId2,
            isMockHint: identityHints.isMock, networkCache: networkCache
        )
        let envelope = Envelope(
            sourceUrl: sourceUrl, pageTitle: pageTitle, skillHint: resolvedSkillHint, sourceFingerprint: sourceFingerprint,
            routePassageKey: routePassageKey, routeEntityId: routeEntityId, routeResultId: routeResultId,
            routeResultId2: routeResultId2, routeSerialNumber: routeSerialNumber, identityHints: identityHints,
            dom: dom, networkCache: networkCache,
            orderedCache: orderedCache, diagnostics: collector, rejectReasons: rejects
        )
        func successResult(_ draft: CaptureDraft, parseSource: String) -> CaptureParseResult {
            finish(
                CaptureParseResult(
                    draft: draft, sourceUrl: sourceUrl, pageKind: canonicalPageKind(for: draft, fallback: resolvedSkillHint),
                    outerFingerprint: sourceFingerprint, diagnostics: collector.items,
                    bridgeTelemetry: bridgeTelemetry, parseMs: elapsedMs(),
                    parseSource: parseSource, parseMeta: [:],
                    canonicalIdentity: CaptureCanonicalIdentity.compute(for: draft, normalizeHost: WebSharedJSON.canonicalPracticeHost)
                ),
                status: .ok
            )
        }
        if let writing = parseStructuredWriting(envelope: envelope) { return successResult(.writing(writing.draft), parseSource: writing.parseSource) }
        if let objective = parseStructuredObjective(envelope: envelope) { return successResult(.objectiveTest(objective.draft), parseSource: objective.parseSource) }
        if let speaking = parseStructuredSpeaking(envelope: envelope) { return successResult(.speaking(speaking.draft), parseSource: speaking.parseSource) }
        let endpointSummary = summarizeSanitizedCacheEndpoints(networkCache, limit: 12)
        let fallbackDetail = "No structured writing, objective, or speaking capture matched "
            + "(skill_hint=\(resolvedSkillHint), network_cache=\(networkCache.count), ordered_cache=\(orderedCache.count), "
            + "rejects=[writing:\(rejects.writing), objective:\(rejects.objective), speaking:\(rejects.speaking)])."
        var fallbackMeta: [String: String] = [
            "skill_hint": resolvedSkillHint, "network_cache_count": "\(networkCache.count)",
            "ordered_cache_count": "\(orderedCache.count)", "writing_reject": rejects.writing,
            "objective_reject": rejects.objective, "speaking_reject": rejects.speaking,
        ]
        if !endpointSummary.isEmpty { fallbackMeta["cached_endpoints"] = endpointSummary }
        collector.add(code: "snapshot_fallback", severity: "warning", message: fallbackDetail, details: fallbackMeta)
        logger.warning("Capture downgraded to snapshot_fallback (skill=\(resolvedSkillHint, privacy: .public), cache=\(networkCache.count), w=\(rejects.writing, privacy: .public), o=\(rejects.objective, privacy: .public), s=\(rejects.speaking, privacy: .public))")
        return finish(
            failSnapshot(
                code: "snapshot_fallback", detail: fallbackDetail, url: sourceUrl, title: pageTitle, skill: resolvedSkillHint,
                pageKind: resolvedSkillHint.isEmpty ? "snapshot" : resolvedSkillHint, fp: sourceFingerprint,
                telemetry: bridgeTelemetry, parseMeta: fallbackMeta
            ),
            status: .error
        )
    }

    private static func summarizeSanitizedCacheEndpoints(_ entries: [CacheEntry], limit: Int = 12) -> String {
        guard !entries.isEmpty else { return "" }
        var seen = Set<String>(), paths: [String] = []
        for entry in entries {
            let cleanURL = ObsSanitizer.sanitizeURL(entry.url)
            let rawPath = urlPathComponent(from: cleanURL)
            let path = ObsSanitizer.sanitizeText(rawPath.isEmpty ? cleanURL : rawPath, maxLength: 120)
            guard !path.isEmpty, seen.insert(path).inserted else { continue }
            paths.append(path)
            if paths.count >= limit { break }
        }
        return paths.joined(separator: ",")
    }

    public static func canonicalPageKind(for draft: CaptureDraft, fallback: String = "unknown") -> String {
        switch draft {
        case .objectiveTest(let o): return o.skill.rawValue
        case .writing(let w): return "writing_\(w.taskType.rawValue)"
        case .speaking: return "speaking"
        case .snapshot(let s):
            let hint = s.skillHint.webLowerTrimmed
            if !hint.isEmpty && hint != "unknown" { return hint }
            let fb = fallback.webLowerTrimmed
            return fb.isEmpty ? "snapshot" : fb
        }
    }

    public static func mergeAnomaliesJSON(
        audit: CaptureQualityAuditResult?, parseDiagnostics: [CaptureParseDiagnostic], extraAnomalies: [CaptureQualityAnomaly] = []
    ) -> String {
        var combined = audit?.anomalies ?? []
        var seen = Set(combined.map { "\($0.code)|\($0.message)" })
        let extra = parseDiagnostics.map {
            CaptureQualityAnomaly(code: $0.code, severity: $0.severity, message: $0.message, details: $0.details)
        } + extraAnomalies
        for anomaly in extra where seen.insert("\(anomaly.code)|\(anomaly.message)").inserted { combined.append(anomaly) }
        return combined.isEmpty ? "[]" : (ObsCompactJSON.encode(combined) ?? "[]")
    }

    public static func sanitizeDiagnosticPayloadJSON(from data: Data, maxBytes: Int = 2 * 1024 * 1024) -> String {
        let limit = max(1024, maxBytes)
        func encodeIfFits(_ obj: Any) -> String? {
            guard JSONSerialization.isValidJSONObject(obj),
                  let encoded = try? JSONSerialization.data(withJSONObject: obj, options: [.sortedKeys, .withoutEscapingSlashes]),
                  encoded.count <= limit else { return nil }
            return String(data: encoded, encoding: .utf8)
        }
        func makeTruncated(_ text: String) -> String {
            let previewBudget = min(max(256, limit - 256), 65_536)
            return encodeIfFits(["truncated": true, "original_bytes": data.count, "preview": String(text.prefix(previewBudget))]) ?? #"{"truncated":true}"#
        }
        if let rawObj = try? JSONSerialization.jsonObject(with: data) {
            let sanitized = redactSensitiveKeys(in: rawObj)
            let trimmed = trimDomTextExcerpt(in: sanitized, maxChars: 4000)
            if let text = encodeIfFits(sanitized) ?? encodeIfFits(trimmed) { return text }
            if JSONSerialization.isValidJSONObject(trimmed),
               let enc = try? JSONSerialization.data(withJSONObject: trimmed, options: [.sortedKeys, .withoutEscapingSlashes]),
               let text = String(data: enc, encoding: .utf8) { return makeTruncated(text) }
        }
        let rawString = String(data: data, encoding: .utf8) ?? ""
        guard !rawString.isEmpty else { return #"{"truncated":true,"original_bytes":0}"# }
        let maxSanitizeChars = max(limit * 2, 131_072)
        let wasPreCapped = rawString.count > maxSanitizeChars
        let sanitizedRaw = sanitizeRawDiagnosticText(wasPreCapped ? String(rawString.prefix(maxSanitizeChars)) : rawString)
        return (!wasPreCapped && sanitizedRaw.utf8.count <= limit) ? sanitizedRaw : makeTruncated(sanitizedRaw)
    }

    private static func isSensitiveDiagnosticKey(_ rawKey: String) -> Bool {
        let lower = rawKey.webLowerTrimmed
        return !lower.isEmpty && (sensitiveJSONExactKeys.contains(lower) || sensitiveJSONKeySubstrings.contains { lower.contains($0) })
    }

    private static func sanitizeDiagnosticStringValue(_ value: String, keyHint: String?) -> String {
        guard !value.isEmpty else { return value }
        let lk = keyHint?.webLowerTrimmed ?? "", t = value.webTrimmed
        let isURL = lk == "url" || lk.hasSuffix("url") || lk == "href" || lk == "referer" || lk == "referrer"
            || t.hasPrefix("http://") || t.hasPrefix("https://") || t.hasPrefix("//")
            || (t.hasPrefix("/") && (t.contains("?") || t.contains("#")))
        return ObsSanitizer.sanitizeText(isURL ? ObsSanitizer.sanitizeURL(value) : value, maxLength: 0)
    }

    private static func sanitizeRawDiagnosticText(_ raw: String) -> String {
        guard !raw.isEmpty else { return "" }
        let q = regexReplace(rawJSONQuotedSecretRegex, in: raw, with: "\"$1\":\"[redacted]\"")
        return regexReplace(rawRelativeQuerySecretRegex, in: ObsSanitizer.sanitizeText(q, maxLength: 0), with: "$1=REDACTED")
    }

    private static func redactSensitiveKeys(in value: Any, parentKey: String? = nil) -> Any {
        if let dict = value as? [String: Any] {
            return Dictionary(uniqueKeysWithValues: dict.map { ($0, isSensitiveDiagnosticKey($0) ? "[redacted]" : redactSensitiveKeys(in: $1, parentKey: $0)) })
        }
        if let arr = value as? [Any] { return arr.map { redactSensitiveKeys(in: $0, parentKey: parentKey) } }
        if let str = value as? String { return sanitizeDiagnosticStringValue(str, keyHint: parentKey) }
        return value
    }

    private static func trimDomTextExcerpt(in value: Any, maxChars: Int) -> Any {
        guard var dict = value as? [String: Any] else { return value }
        if var dom = dict.dict("dom"), let excerpt = dom["text_excerpt"] as? String, excerpt.count > maxChars {
            dom["text_excerpt"] = String(excerpt.prefix(maxChars)); dict["dom"] = dom
        }
        if let nested = dict["payload"] { dict["payload"] = trimDomTextExcerpt(in: nested, maxChars: maxChars) }
        return dict
    }

    internal static func parseBridgeRecentErrors(from raw: Any?, limit: Int = 5) -> [CaptureBridgeRecentError] {
        guard let list = raw as? [[String: Any]], !list.isEmpty else { return [] }
        return list.prefix(max(1, limit)).compactMap { item in
            let s = ObsSanitizer.sanitizeText(item.trimmed("stage"), maxLength: 48)
            let n = ObsSanitizer.sanitizeText(item.trimmed("name"), maxLength: 64)
            let m = ObsSanitizer.sanitizeText(item.trimmed("msg"), maxLength: 160)
            return (!s.isEmpty || !n.isEmpty || !m.isEmpty) ? CaptureBridgeRecentError(stage: s.isEmpty ? "unknown" : s, name: n.isEmpty ? "Error" : n, msg: m) : nil
        }
    }

    private static func extractBridgeTelemetry(envelopeRoot: [String: Any], payloadRoot: [String: Any], payloadBytes: Int) -> CaptureBridgeTelemetry? {
        guard let raw = envelopeRoot.dict("bridge_telemetry") ?? payloadRoot.dict("bridge_telemetry") else { return nil }
        let reported = max(0, raw.int("payload_bytes") ?? 0), diag = raw.dict("diagnostics"), trigger = raw.trimmed("trigger_source")
        let dInt: (String) -> Int = { max(0, diag?.int($0) ?? 0) }
        return CaptureBridgeTelemetry(
            triggerSource: trigger.isEmpty ? "unknown" : trigger,
            completenessTier: max(0, raw.int("completeness_tier") ?? 0), payloadBytes: reported > 0 ? reported : payloadBytes,
            jsErrors: dInt("js_errors"), trimmedExcerptCount: dInt("trimmed_excerpt"), evictedResultApiCount: dInt("evicted_result_api"),
            attemptGroupID: raw.nonEmpty("attempt_group_id").map { ObsSanitizer.sanitizeText($0, maxLength: 96) },
            routeToDispatchMs: WebSharedJSON.doubleValue(raw["route_to_dispatch_ms"]).map { max(0, $0) },
            jsCaptureMs: WebSharedJSON.doubleValue(raw["js_capture_ms"]).map { max(0, $0) },
            recentErrors: parseBridgeRecentErrors(from: raw["recent_errors"]),
            totalJsErrors: dInt("total_js_errors"), totalTrimmedExcerptCount: dInt("total_trimmed_excerpt"),
            totalEvictedResultApiCount: dInt("total_evicted_result_api")
        )
    }

    private static func extractIdentityHints(from payloadRoot: [String: Any], envelopeRoot: [String: Any]) -> IdentityHints {
        guard let raw = payloadRoot.dict("identity_hints") ?? envelopeRoot.dict("identity_hints") else { return .empty }
        let skill = raw.lower("skill")
        let taskRaw = raw.lower("task_type")
        let normalizedTask = (taskRaw == "task1" || taskRaw == "task2") ? taskRaw : ""
        return IdentityHints(
            skill: ["listening", "reading", "writing", "speaking"].contains(skill) ? skill : "",
            canonicalUrl: raw.trimmed("canonical_url"),
            hostNormalized: raw.lower("host_normalized"),
            entityId: raw.lower("entity_id"),
            resultId: raw.lower("result_id"),
            resultId2: raw.lower("result_id_2"),
            writingNoteId: raw.lower("writing_note_id"),
            isMock: WebSharedJSON.boolValue(raw["is_mock"]) ?? false,
            taskType: normalizedTask,
            serialNumber: raw.lower("serial_number"),
            partKeys: raw.strArr("part_keys").map(\.webLowerTrimmed).filter { !$0.isEmpty },
            titleCandidates: raw.strArr("title_candidates").map(\.webTrimmed).filter { !$0.isEmpty }
        )
    }

    private static func parseStructuredObjective(envelope: Envelope) -> (draft: CapturedObjectiveTestDraft, parseSource: String)? {
        let isMockMultiPart = isMockMultiPartURL(envelope.sourceUrl) || envelope.identityHints.isMock
        if let direct = envelope.orderedCache.firstMapped({ parseDirectObjectiveEntry(entry: $0, envelope: envelope) })
            ?? envelope.networkCache.reversed().firstMapped({ entry in
                isEntryCompatibleForObjective(entry, envelope: envelope, isMockMultiPart: isMockMultiPart)
                    ? parseDirectObjectiveEntry(entry: entry, envelope: envelope) : nil
            }) { return (direct, "api_direct") }
        var splitReject = "unknown", domReject = "unknown"
        if let split = parseKoolearnSplitObjective(envelope: envelope, rejectReason: &splitReject) { return split }
        if let domObj = parseDOMObjective(envelope: envelope, rejectReason: &domReject) { return (domObj, "dom_fallback") }
        envelope.rejectReasons.objective = "split:\(splitReject);dom:\(domReject)"
        return nil
    }

    private static func parseFlatObjectiveItems(
        from rows: [[String: Any]], skill: Skill, isDOM: Bool, sourceUrl: String
    ) -> (items: [CapturedQuestionDraft], imagesByQNum: [Int: [String]]) {
        var items: [CapturedQuestionDraft] = [], imagesByQNum: [Int: [String]] = [:], seenNums = Set<Int>()
        let qNumKeys = isDOM ? ["q_num"] : ["q_num", "qNum", "questionNum", "num", "index"]
        let ansKeys = isDOM ? ["correct_answer"] : ["correct_answer", "correctAnswer", "rightAnswer", "standardAnswer", "answer"]
        let userKeys = isDOM ? ["user_answer"] : ["user_answer", "userAnswer", "myAnswer"]
        let textKeys = isDOM ? ["question_text", "questionText", "stem"] : ["question_text", "questionText", "stem", "prompt"]
        let imgExtraKeys = ["question_text", "questionText", "question_html", "questionHtml"]
        for row in rows {
            guard let qNum = row.firstInt(qNumKeys), qNum > 0, !seenNums.contains(qNum),
                  let rawCorrect = row.firstStr(ansKeys) else { continue }
            let correctAnswer = cleanWhitespace(rawCorrect)
            guard !correctAnswer.isEmpty else { continue }
            let userAnswer = cleanWhitespace(row.firstStr(userKeys) ?? "")
            let part = resolvePart(explicit: row.firstInt(isDOM ? ["part"] : ["part", "section", "passage"]), qNum: qNum, skill: skill)
            let rawText = row.firstStr(textKeys) ?? ""
            let imgs = extractContentImageURLs(fromContainers: isDOM ? [row] : ([row] + (row.dict("material").map { [$0] } ?? [])), extraHTMLKeys: imgExtraKeys, baseURL: sourceUrl)
            if !imgs.isEmpty { imagesByQNum[qNum] = imgs }
            let questionText = (isDOM && !asciiContainsCaseInsensitive(rawText, lowerNeedle: "<img")) ? cleanWhitespace(rawText) : stripHTML(rawText)
            let opts = isDOM ? [] : extractQuestionOptions(from: row["options"])
            let qType = isDOM ? "" : inferRefinedQuestionTypeFast(rawType: normalizeQuestionType(row.firstStr(["question_type", "questionType", "type"]) ?? ""), questionText: questionText, options: opts, answerCount: 1)
            let isCorrect = (isDOM ? nil : WebSharedJSON.boolValue(row.firstVal(["is_correct", "isCorrect", "correct"]))) ?? ErrorClassifier.answersMatch(userAnswer: userAnswer, correctAnswer: correctAnswer)
            let directExp = isDOM ? "" : stripHTML(row.firstStr(["official_explanation", "officialExplanation", "analysis"]) ?? "")
            let fbExp = isDOM ? cleanWhitespace(row.str("transcript_excerpt") ?? "") : stripHTML(row.firstStr(["transcript_excerpt", "transcriptExcerpt", "transcript", "evidence"]) ?? "")
            seenNums.insert(qNum)
            items.append(CapturedQuestionDraft(
                qNum: qNum, part: part, questionType: qType, questionText: questionText, userAnswer: userAnswer,
                correctAnswer: correctAnswer, isCorrect: isCorrect,
                isGuessed: isDOM ? false : (WebSharedJSON.boolValue(row.firstVal(["is_guessed", "isGuessed"])) ?? false),
                groupIndex: isDOM ? nil : row.firstInt(["group_index", "groupIndex"]), options: opts,
                officialExplanation: !directExp.isEmpty ? directExp : fbExp
            ))
        }
        return (items.sorted { $0.qNum < $1.qNum }, imagesByQNum)
    }

    private static func parseDirectObjectiveEntry(entry: CacheEntry, envelope: Envelope) -> CapturedObjectiveTestDraft? {
        guard let bodyDict = entry.bodyDict else { return nil }
        let basePayload = unwrapDataObject(bodyDict)
        let nestedPayload = ["testResultInfo", "resultInfo", "result", "report"].firstMapped { basePayload.dict($0) }
        let payload = extractQuestionArray(from: basePayload) != nil ? basePayload : (nestedPayload ?? basePayload)
        guard let rawQuestions = extractQuestionArray(from: payload), !rawQuestions.isEmpty,
              let skill = resolveObjectiveSkill(
                  explicit: payload.firstStr(["skill", "subject"]) ?? bodyDict.str("skill"),
                  url: entry.url, envelope: envelope, rawQuestions: rawQuestions
              ) else { return nil }
        if (envelope.skillHint == "listening" || envelope.skillHint == "reading"),
           skill.rawValue != envelope.skillHint { return nil }
        let parsed = parseFlatObjectiveItems(from: rawQuestions, skill: skill, isDOM: false, sourceUrl: envelope.sourceUrl)
        guard !parsed.items.isEmpty else { return nil }
        let nameKeys = ["paperName", "paper_name", "testName", "test_name", "labelName", "questionName", "title"]
        let testName = resolveTestName(
            candidates: nameKeys.map { payload.str($0) }
                + [findTreeTestName(in: envelope.orderedCache), envelope.dom.str("title"), cleanPageTitle(envelope.pageTitle)]
                + envelope.identityHints.titleCandidates.map(Optional.some),
            fallback: objectiveFallbackTitle(for: skill)
        )
        let partSeeds = extractPartMaterialSeeds(
            from: payload, skill: skill, defaultPart: parsed.items.first?.part ?? 1,
            fallbackRoot: nil, baseURL: envelope.sourceUrl, diagnostics: envelope.diagnostics
        )
        let explicitEntityId = (payload.firstNonEmpty(["questionId", "question_id", "paperId", "paper_id", "labelId", "id"])
            ?? entry.entityId).webLowerTrimmed
        return buildObjectiveDraft(
            skill: skill, testName: testName,
            items: parsed.items, partSeeds: partSeeds, childImageUrlsByQNum: parsed.imagesByQNum,
            explicitEntityId: explicitEntityId, envelope: envelope
        )
    }

    private static func parseKoolearnSplitObjective(
        envelope: Envelope, rejectReason: inout String
    ) -> (draft: CapturedObjectiveTestDraft, parseSource: String)? {
        let orderedCache = envelope.orderedCache
        var selectedResult: (entry: CacheEntry, body: [String: Any])?, resultEntryCount = 0
        var resultList: [[String: Any]] = [], resultByKey: [String: Int] = [:], resultGroupPrimaryKey: [String] = []
        let resultGroupKeyFields = ["childQuestionCode", "serialNumber", "questionCode", "childQuestionId", "questionId", "groupId", "id"]
        func collectLowerKeys(from dicts: [[String: Any]], fields: [String]) -> [String] {
            dedupMapped(fields) { f in dicts.firstMapped { $0.nonEmpty(f)?.lowercased() } }
        }
        func addDiag(_ code: String, _ sev: String, _ msg: String, _ details: [String: String]) {
            envelope.diagnostics.add(code: code, severity: sev, message: msg, details: details)
        }
        for entry in orderedCache where entry.lowerURL.contains("gettestresultinfobyresultid") {
            guard let body = entry.bodyDict else { continue }
            let groups = extractResultGroupArray(from: body)
            guard !groups.isEmpty else { continue }
            if selectedResult == nil { selectedResult = (entry, body) }
            resultEntryCount += 1
            for group in groups {
                let keys = collectLowerKeys(from: [group], fields: resultGroupKeyFields)
                if !keys.isEmpty && keys.contains(where: { resultByKey[$0] != nil }) { continue }
                let idx = resultList.count
                resultList.append(group); resultGroupPrimaryKey.append(keys.first ?? ""); keys.forEach { resultByKey[$0] = idx }
            }
        }
        guard let selectedResult, !resultList.isEmpty else { rejectReason = "no_result_groups"; return nil }
        let resolvedQuestion = resolveKoolearnQuestionRoot(envelope: envelope, expectedResultKeys: Set(resultByKey.keys))
        guard let questionRoot = resolvedQuestion.root else { rejectReason = "no_question_root"; return nil }
        let childEntries = extractKoolearnChildrenWithParts(from: questionRoot)
        guard !childEntries.isEmpty else { rejectReason = "empty_question_children"; return nil }
        guard let skill = resolveObjectiveSkill(
            explicit: questionRoot.firstStr(["questionType", "category"]),
            url: resolvedQuestion.sourceUrl + " " + selectedResult.entry.url,
            envelope: envelope, rawQuestions: childEntries.map(\.child)
        ) else { rejectReason = "unresolved_objective_skill"; return nil }

        let displayNums = (questionRoot.dictArray("questionIndex") ?? []).compactMap { $0.str("displayName").flatMap(firstInt(in:)) }
        let explicitSectionPart = inferSingleSectionPart(from: questionRoot, skill: skill)
        let allowPositionalFallback = (resultEntryCount == 1) && (Set(childEntries.compactMap(\.partHint)).count <= 1)
        let childKeyFields = ["serialNumber", "childQuestionCode", "questionCode", "questionId", "childQuestionId", "groupId", "id"]
        var parsedItems: [CapturedQuestionDraft] = [], childOptionsByQNum: [Int: [QuestionOption]] = [:], childImageUrlsByQNum: [Int: [String]] = [:]
        parsedItems.reserveCapacity(max(10, displayNums.count))
        var pendingPreamble: (images: [String], partHint: Int?) = ([], nil), fallbackSeq = 1, scoredGroupIdx = 0
        var seenNums = Set<Int>(), matchedResultIndices = Set<Int>()

        for entry in childEntries {
            let child = entry.child, qInfo = child.dict("questionInfo") ?? child, questionObj = qInfo.dict("question") ?? qInfo
            let validValues = extractAnswerValues(questionObj.dict("validation")?.dict("valid_response")?["value"], diagnostics: envelope.diagnostics)
            let baseContainers = [questionObj, qInfo, child]
            let nodeImages = extractContentImageURLs(fromContainers: baseContainers + baseContainers.compactMap { $0.dict("material") }, baseURL: envelope.sourceUrl)
            let subCount = validValues.count
            guard subCount > 0 else {
                if let prev = pendingPreamble.partHint, let cur = entry.partHint, prev != cur { pendingPreamble = ([], nil) }
                pendingPreamble.images = dedup(pendingPreamble.images + nodeImages)
                if !nodeImages.isEmpty, entry.partHint != nil { pendingPreamble.partHint = entry.partHint }
                continue
            }
            let carryPreamble = pendingPreamble.partHint == nil || entry.partHint == nil || pendingPreamble.partHint == entry.partHint
            let stemImages = dedup((carryPreamble ? pendingPreamble.images : []) + nodeImages)
            pendingPreamble = ([], nil)

            let currentScoredIdx = scoredGroupIdx; scoredGroupIdx += 1
            let childKeys = collectLowerKeys(from: [qInfo, child], fields: childKeyFields)
            let matchedIdx: Int? = childKeys.firstMapped { resultByKey[$0] } ?? (
                (allowPositionalFallback && currentScoredIdx < resultList.count && !matchedResultIndices.contains(currentScoredIdx)
                    && (childKeys.isEmpty || resultGroupPrimaryKey[currentScoredIdx].isEmpty)) ? currentScoredIdx : nil
            )
            guard let matchedIdx else {
                var details = ["scored_group_idx": "\(currentScoredIdx)", "sub_count": "\(subCount)"]
                if let firstChildKey = childKeys.first { details["child_key"] = firstChildKey }
                addDiag("dropped_result_group", "error", "Skipped \(subCount) question(s) due to unmatched result group.", details)
                fallbackSeq += subCount; continue
            }
            matchedResultIndices.insert(matchedIdx)
            let resultGroup = resultList[matchedIdx]
            let optionLabelMap = extractOptionLabelMap(from: questionObj["options"]), isTFNGOptionSet = isTFNGOrYNNGOptionMap(optionLabelMap)
            let structuredOptions = isTFNGOptionSet ? [] : extractQuestionOptions(from: questionObj["options"])
            let rawStemHTML = questionObj.str("stem") ?? child.str("stem") ?? ""
            let stemText = asciiContainsCaseInsensitive(rawStemHTML, lowerNeedle: "<table") ? stripHTML(rawStemHTML, blockSeparator: "\n", preserveTables: true) : stripHTML(rawStemHTML)
            let groupAnalysis = stripHTML(questionObj.str("analysis") ?? ""), itemAnalyses = questionObj.strArr("itemAnalysis")
            let directTranscript = stripHTML(questionObj.firstStr(["transcript", "evidence"]) ?? "")
            let userAnswers = extractAnswerValues(resultGroup["userAnswer"], diagnostics: envelope.diagnostics)
            let userResults = extractResultFlagValues(resultGroup["userResults"], diagnostics: envelope.diagnostics)
            let refinedType = inferRefinedQuestionTypeFast(
                rawType: isTFNGOptionSet ? "tfng" : normalizeQuestionType(qInfo.str("questionType") ?? child.str("questionType") ?? ""),
                questionText: stemText, options: structuredOptions, answerCount: subCount
            )
            let alignedMultiMCQ = (refinedType == "multi_mcq" && subCount >= 2)
                ? alignUnorderedMultiMCQ(validValues: validValues, userAnswers: userAnswers, optionLabelMap: isTFNGOptionSet ? optionLabelMap : [:]) : nil

            var firstExplanation = ""
            for subIdx in 0..<subCount {
                let qNum = (fallbackSeq - 1 < displayNums.count) ? displayNums[fallbackSeq - 1] : fallbackSeq; fallbackSeq += 1
                let rawCorrect = cleanWhitespace(validValues[subIdx])
                guard !rawCorrect.isEmpty else { addDiag("empty_correct_answer_skipped", "warning", "Skipped question \(qNum) because valid_response was empty.", ["q_num": "\(qNum)"]); continue }
                guard seenNums.insert(qNum).inserted else { addDiag("duplicate_q_num_skipped", "warning", "Skipped duplicate question number \(qNum) during split objective parse.", ["q_num": "\(qNum)"]); continue }
                let ans: (user: String, correct: String, isCorrect: Bool) = {
                    if let aligned = alignedMultiMCQ, subIdx < aligned.count { return aligned[subIdx] }
                    let corr = isTFNGOptionSet ? mapOptionValueToLabel(rawCorrect, using: optionLabelMap) : rawCorrect
                    let rawUser = subIdx < userAnswers.count ? cleanWhitespace(userAnswers[subIdx]) : ""
                    let user = isTFNGOptionSet ? mapOptionValueToLabel(rawUser, using: optionLabelMap) : rawUser
                    let ok = subIdx < userResults.count ? ["1", "true"].contains(userResults[subIdx].webLowerTrimmed) : ErrorClassifier.answersMatch(userAnswer: user, correctAnswer: corr)
                    return (user, corr, ok)
                }()
                let strippedItem = subIdx < itemAnalyses.count ? stripHTML(itemAnalyses[subIdx]) : ""
                let rawExp = !strippedItem.isEmpty ? strippedItem : groupAnalysis
                let resolvedExp = !rawExp.isEmpty ? rawExp : directTranscript
                if subIdx == 0 { firstExplanation = resolvedExp }
                let dupMulti = subIdx > 0 && refinedType == "multi_mcq" && !resolvedExp.isEmpty && resolvedExp == firstExplanation
                if !structuredOptions.isEmpty { childOptionsByQNum[qNum] = structuredOptions }
                if !stemImages.isEmpty { childImageUrlsByQNum[qNum] = stemImages }
                parsedItems.append(CapturedQuestionDraft(
                    qNum: qNum, part: resolvePart(explicit: entry.partHint ?? explicitSectionPart, qNum: qNum, skill: skill),
                    questionType: refinedType, questionText: stemText, userAnswer: ans.user, correctAnswer: ans.correct,
                    isCorrect: ans.isCorrect, options: structuredOptions, officialExplanation: dupMulti ? "" : resolvedExp
                ))
            }
        }

        for idx in resultList.indices where !matchedResultIndices.contains(idx) {
            var details = ["result_group_idx": "\(idx)"]
            if !resultGroupPrimaryKey[idx].isEmpty { details["group_key"] = resultGroupPrimaryKey[idx] }
            addDiag("unmatched_result_group", "warning", "Result group did not match any question child during split objective parse.", details)
        }
        guard !parsedItems.isEmpty else { rejectReason = "no_matched_scored_items"; return nil }
        parsedItems.sort { $0.qNum < $1.qNum }

        let questionName = questionRoot.str("questionName")
        let testName = resolveTestName(
            candidates: [questionRoot.str("ieltsName"), findMockReportTestName(in: orderedCache), combineNameParts(findTreeTestName(in: orderedCache), questionName), questionName, envelope.dom.str("title"), cleanPageTitle(envelope.pageTitle)]
                + envelope.identityHints.titleCandidates.map(Optional.some),
            fallback: objectiveFallbackTitle(for: skill)
        )
        var partSeeds = extractPartMaterialSeeds(
            from: questionRoot, skill: skill, defaultPart: explicitSectionPart ?? parsedItems.first?.part ?? 1,
            fallbackRoot: envelope.dom.dict("next_data_question"), baseURL: envelope.sourceUrl, diagnostics: envelope.diagnostics
        )
        let parsedPartSet = Set(parsedItems.map(\.part).filter { (1...(skill == .reading ? 3 : 4)).contains($0) })
        mergeAdditionalCachedPartMaterials(
            into: &partSeeds, envelope: envelope, skill: skill,
            expectedTestName: testName, allowedParts: parsedPartSet
        )
        let rootEntityId = (questionRoot.firstNonEmpty(["id", "questionId", "paperId", "labelId"]) ?? "").webLowerTrimmed
        guard let draft = buildObjectiveDraft(
            skill: skill, testName: testName, items: parsedItems, partSeeds: partSeeds,
            childOptionsByQNum: childOptionsByQNum, childImageUrlsByQNum: childImageUrlsByQNum,
            explicitEntityId: rootEntityId, envelope: envelope
        ) else { rejectReason = "empty_final_items"; return nil }
        return (draft, resolvedQuestion.parseSource)
    }

    private static func alignUnorderedMultiMCQ(
        validValues: [String], userAnswers: [String], optionLabelMap: [String: String]
    ) -> [(user: String, correct: String, isCorrect: Bool)] {
        let mapLabel: (String) -> String = {
            let c = cleanWhitespace($0)
            return optionLabelMap.isEmpty ? c : mapOptionValueToLabel(c, using: optionLabelMap)
        }
        let keys = validValues.map(mapLabel)
        let expandedRaw: [String] = {
            if userAnswers.count == 1 && keys.count >= 2 {
                let single = cleanWhitespace(userAnswers[0])
                let split = single.replacingOccurrences(of: "、", with: ",")
                    .split(separator: ",").map { cleanWhitespace(String($0)) }.filter { !$0.isEmpty }
                return split.count >= 2 ? split : [single]
            }
            return userAnswers
        }()
        let nonEmptyUsers = expandedRaw.map(mapLabel).filter { !$0.isEmpty }
        var matchedForSlot = Array<String?>(repeating: nil, count: keys.count)
        var used = Set<Int>()
        for (slotIdx, key) in keys.enumerated() where !key.isEmpty {
            if let hit = nonEmptyUsers.enumerated().first(where: {
                !used.contains($0.offset) && ErrorClassifier.answersMatch(userAnswer: $0.element, correctAnswer: key)
            }) {
                matchedForSlot[slotIdx] = hit.element
                used.insert(hit.offset)
            }
        }
        var rem = nonEmptyUsers.enumerated().filter { !used.contains($0.offset) }.map(\.element).makeIterator()
        return keys.enumerated().map { slotIdx, key in
            if let hit = matchedForSlot[slotIdx] { return (hit, key, true) }
            return (rem.next() ?? "", key, false)
        }
    }

    private static func parseDOMObjective(envelope: Envelope, rejectReason: inout String) -> CapturedObjectiveTestDraft? {
        guard (envelope.skillHint == "listening" || envelope.skillHint == "reading"),
              let skill = Skill(rawValue: envelope.skillHint) else {
            rejectReason = "skill_mismatch(\(envelope.skillHint))"
            return nil
        }
        guard let rows = envelope.dom.dictArray("question_rows"), rows.count >= 10 else {
            rejectReason = "rows_insufficient(\(envelope.dom.dictArray("question_rows")?.count ?? 0))"
            return nil
        }
        let parsed = parseFlatObjectiveItems(from: rows, skill: skill, isDOM: true, sourceUrl: envelope.sourceUrl)
        guard parsed.items.count >= 10 else {
            rejectReason = "valid_items_insufficient(\(parsed.items.count))"
            return nil
        }
        let testName = resolveTestName(
            candidates: [envelope.dom.str("title"), cleanPageTitle(envelope.pageTitle)]
                + envelope.identityHints.titleCandidates.map(Optional.some),
            fallback: objectiveFallbackTitle(for: skill)
        )
        guard let draft = buildObjectiveDraft(
            skill: skill, testName: testName,
            items: parsed.items, partSeeds: [:], childImageUrlsByQNum: parsed.imagesByQNum, envelope: envelope
        ) else {
            rejectReason = "empty_final_items"
            return nil
        }
        envelope.diagnostics.add(
            code: "dom_fallback", severity: "warning",
            message: "Objective capture fell back to DOM question_rows because structured API data did not match.",
            details: ["parse_source": "dom_fallback", "skill": skill.rawValue, "question_count": "\(draft.totalQuestions)"]
        )
        return draft
    }

    private static func buildObjectiveDraft(
        skill: Skill, testName: String, items: [CapturedQuestionDraft],
        partSeeds: [Int: PartMaterialSeed], childOptionsByQNum: [Int: [QuestionOption]] = [:],
        childImageUrlsByQNum: [Int: [String]], explicitEntityId: String = "", envelope: Envelope
    ) -> CapturedObjectiveTestDraft? {
        let obsAudio = dedupMapped(envelope.dom.strArr("observed_audio_urls")) { normalizeAudioURL($0, baseURL: envelope.sourceUrl) }
        let attached = attachMaterialsAndGroups(
            skill: skill, items: items, partMaterialSeeds: partSeeds,
            observedAudioUrls: obsAudio, domTranscripts: envelope.dom.strArr("transcripts"),
            childOptionsByQNum: childOptionsByQNum, childImageUrlsByQNum: childImageUrlsByQNum, baseURL: envelope.sourceUrl
        )
        let finalItems = attached.items
        guard (skill == .listening || skill == .reading), !finalItems.isEmpty else { return nil }
        let rawScore = finalItems.reduce(0) { $0 + ($1.isCorrect ? 1 : 0) }
        func failBand(_ msg: String) {
            envelope.diagnostics.add(
                code: "band_calc_failed", severity: "warning", message: msg,
                details: ["skill": skill.rawValue, "raw_score": "\(rawScore)", "total_questions": "\(finalItems.count)"]
            )
        }
        var bandScore: Double?
        if finalItems.count > 40 || rawScore > 40 || rawScore > finalItems.count {
            failBand(
                "BandCalculator skipped: raw score \(rawScore) / total questions \(finalItems.count) "
                    + "outside valid IELTS 0...40 range."
            )
        } else if finalItems.count >= BandCalculator.fullTestMinimumQuestions {
            do { bandScore = try BandCalculator.fullTestBandScore(skill: skill, rawScore: rawScore, totalQuestions: finalItems.count) }
            catch { failBand("BandCalculator failed: \(error.localizedDescription)") }
        }
        let classified = skill == .listening ? ErrorClassifier.classifyDrafts(finalItems) : finalItems.map { item in
            var copy = item
            copy.autoErrorType = copy.isCorrect
                ? (copy.isGuessed ? ReadingErrorType.guessedLucky.rawValue : "") : ReadingErrorType.needsReview.rawValue
            return copy
        }
        let maxPart = skill == .listening ? 4 : 3
        var breakdown: [String: Int] = [:]
        for item in classified where (1...maxPart).contains(item.part) { breakdown["p\(item.part)", default: 0] += item.isCorrect ? 1 : 0 }
        let digest = CaptureCanonicalIdentity.objectiveContentDigest(skill: skill, items: classified)
        let normTitle = (cleanTestNameCandidate(testName) ?? cleanWhitespace(testName)).lowercased()
        let fp = resolveCaptureFingerprint(
            envelope: envelope, skillTag: skill.rawValue, fallbackSeed: "\(skill.rawValue)::\(normTitle)::\(digest)"
        )
        let explicitEntityCand = [
            envelope.routeEntityId, envelope.identityHints.entityId, explicitEntityId, envelope.routeSerialNumber,
        ].first(where: { !$0.isEmpty }) ?? ""
        let sourceEntityId = CanonicalTestIdentity.extractSourceEntityId(
            skill: skill, explicitEntityId: explicitEntityCand, fingerprint: fp, sourceUrl: envelope.sourceUrl
        )
        let coveredPartCount = Set(classified.map(\.part).filter { (1...maxPart).contains($0) }).count
        let isMock = envelope.identityHints.isMock
            || isMockMultiPartURL(envelope.sourceUrl)
            || classified.count >= BandCalculator.fullTestMinimumQuestions
            || coveredPartCount >= maxPart
        return CapturedObjectiveTestDraft(
            skill: skill, testName: testName, practicedDate: todayISODateFast(),
            rawScore: rawScore, bandScore: bandScore, totalQuestions: classified.count,
            partBreakdown: breakdown, items: classified, captureFingerprint: fp,
            sourceUrl: envelope.sourceUrl.webTrimmed, materials: attached.materials,
            sourceEntityId: sourceEntityId, isMock: isMock
        )
    }

    private typealias SpeakingUserRecording = (
        childCode: String, recordingUrl: String, durationSec: Double?, timestampMs: Int64?, priority: Int
    )
    private typealias SpeakingSeedMeta = (
        parentCode: String, typeParam: String, ieltsName: String, questionName: String, questionId: String
    )
    private typealias SpeakingQuestionSeed = (
        sourceQuestionKey: String, examinerQuestion: String, questionAudioUrl: String, part: Int, meta: SpeakingSeedMeta
    )

    private static func hasSpeakingPassageConflict(
        _ entry: CacheEntry, envelope: Envelope, checkEntryPassageKey: Bool = true
    ) -> Bool {
        passageKeysConflict(envelope.routePassageKey, entry.requestPassageKey)
            || (checkEntryPassageKey && passageKeysConflict(envelope.routePassageKey, entry.passageKey))
    }

    private static func parseStructuredSpeaking(envelope: Envelope) -> (draft: CapturedSpeakingDraft, parseSource: String)? {
        let orderedCache = envelope.orderedCache
        let speakingEndpoints = [
            "submitoralanswer", "recordingwall/getanswerbyresultid", "recordingwall/studentlist", "orderquestionlist",
        ]
        guard envelope.skillHint == "speaking"
            || envelope.dom.dictArray("next_data_speaking_list")?.isEmpty == false
            || orderedCache.contains(where: { e in speakingEndpoints.contains { e.lowerURL.contains($0) } }) else {
            envelope.rejectReasons.speaking = "no_speaking_signal(skill=\(envelope.skillHint))"
            return nil
        }

        let routeTypeParam = queryValue(in: envelope.sourceUrl, keys: ["type"])?.lowercased() ?? ""
        let fpTrimmed = envelope.sourceFingerprint.webTrimmed
        let fingerprintDateHint = fpTrimmed.lowercased().hasPrefix("koolearn:speaking:")
            ? firstCapturedGroup(from: speakingFingerprintDateRegex, in: fpTrimmed) : nil

        var recordingsByCode: [String: SpeakingUserRecording] = [:]
        var recordingOrderKeys: [String] = []
        let codeKeys = ["childQuestionCode", "child_question_code", "questionCode", "serialNumber", "parentQuestionCode"]

        func upsertRecording(
            childCode: String, url: String, durationSec: Double?, tsMs: Int64?, priority: Int
        ) {
            let norm = childCode.lowercased()
            let effTs = tsMs ?? extractSpeakingRecordingTimestampMs(from: url)
            let rec: SpeakingUserRecording = (childCode, url, durationSec, effTs, priority)
            if let existing = recordingsByCode[norm] {
                let newerOrSame = existing.timestampMs.map { old in rec.timestampMs.map { $0 >= old } ?? false } ?? true
                if rec.priority > existing.priority || (rec.priority == existing.priority && newerOrSame) { recordingsByCode[norm] = rec }
            } else {
                recordingsByCode[norm] = rec
                recordingOrderKeys.append(norm)
            }
        }
        @discardableResult
        func upsertFromDict(
            _ d: [String: Any], fallbackCode: String, durKeys: [String], tsMs: Int64?, priority: Int
        ) -> Bool {
            guard let rawUrl = d.firstNonEmpty(["recordingUrl", "recording_url"]),
                  let url = normalizeSpeakingAudioURL(rawUrl, baseURL: envelope.sourceUrl) else { return false }
            upsertRecording(
                childCode: cleanWhitespace(d.firstNonEmpty(codeKeys) ?? fallbackCode), url: url,
                durationSec: parseSpeakingDurationSeconds(d.firstVal(durKeys)), tsMs: tsMs, priority: priority
            )
            return true
        }
        func statusOK(_ body: [String: Any]) -> Bool { body["status"].map { WebSharedJSON.intValue($0) == 0 } ?? true }

        func diag(_ code: String, _ sev: String, _ msg: String, _ details: [String: String]) {
            envelope.diagnostics.add(code: code, severity: sev, message: msg, details: details)
        }
        var speakingConflictFiltered = 0, speakingStatusErrors = 0
        for entry in orderedCache.reversed() {
            let isStudent = entry.lowerURL.contains("recordingwall/studentlist")
            let isByRes = !isStudent && entry.lowerURL.contains("recordingwall/getanswerbyresultid")
            let isSubmit = !isStudent && !isByRes && entry.lowerURL.contains("submitoralanswer")
            let isRec = isStudent || isByRes || isSubmit
            if hasSpeakingPassageConflict(entry, envelope: envelope) { if isRec { speakingConflictFiltered += 1 }; continue }
            guard let bodyDict = entry.bodyDict else { continue }
            guard statusOK(bodyDict) else { if isRec { speakingStatusErrors += 1 }; continue }
            if isStudent {
                let qKeys = ["childQuestionCode", "questionCode", "parentQuestionCode"]
                let childCode = cleanWhitespace(entry.query(qKeys) ?? entry.requestBody?.firstNonEmpty(qKeys) ?? "")
                guard !childCode.isEmpty, let resultList = bodyDict.dict("data")?.dictArray("resultList"),
                      let sel = selectBestStudentListItem(from: resultList, preferredLocalDate: fingerprintDateHint, baseURL: envelope.sourceUrl) else { continue }
                upsertRecording(childCode: childCode, url: sel.url, durationSec: sel.durationSec, tsMs: sel.timestampMs, priority: 1)
            } else if isByRes {
                for (idx, item) in (bodyDict.dictArray("data") ?? []).enumerated() {
                    upsertFromDict(
                        item, fallbackCode: "q_\(idx + 1)", durKeys: ["recordingTime", "recordingTimeConsuming", "recording_time"],
                        tsMs: parseEpochMilliseconds(item.firstVal(["createTimeNum", "createTime", "updateTime"])), priority: 2
                    )
                }
            } else if isSubmit, let req = entry.requestBody {
                upsertFromDict(
                    req, fallbackCode: "default", durKeys: ["recordingTimeConsuming", "recordingTime", "recording_time_consuming"],
                    tsMs: parseISO8601EpochMilliseconds(entry.timestamp), priority: 3
                )
            }
        }
        if speakingConflictFiltered > 0 {
            diag("speaking_passage_conflict_filtered", "info", "Filtered \(speakingConflictFiltered) speaking recording cache entry(s) due to passage key conflict.", ["filtered_count": "\(speakingConflictFiltered)"])
        }
        if speakingStatusErrors > 0 {
            diag("speaking_api_status_error", "warning", "Skipped \(speakingStatusErrors) speaking API response(s) with non-zero status code.", ["error_count": "\(speakingStatusErrors)"])
        }

        let domRecordedAudioUrls: [String] = recordingsByCode.isEmpty
            ? dedupMapped(envelope.dom.dict("speaking")?.strArr("recorded_audio_urls") ?? []) { normalizeSpeakingAudioURL($0, baseURL: envelope.sourceUrl) } : []
        guard !recordingsByCode.isEmpty || !domRecordedAudioUrls.isEmpty else { envelope.rejectReasons.speaking = "no_user_recordings"; return nil }
        let recordingSource = recordingsByCode.isEmpty ? "dom_fallback" : "api_split"
        if recordingSource == "dom_fallback" {
            diag("speaking_dom_audio_fallback", "warning", "Speaking capture fell back to DOM recorded_audio_urls because no API recording matched.", ["parse_source": "dom_fallback", "dom_audio_count": "\(domRecordedAudioUrls.count)"])
        }

        var orderIds: [String] = [], orderCodes: [String] = [], orderLabelName: String?
        for entry in orderedCache where entry.lowerURL.contains("orderquestionlist") && !hasSpeakingPassageConflict(entry, envelope: envelope) {
            let parentLabelId = (entry.query(["parentLabelId", "labelId", "id"]) ?? entry.entityId).webLowerTrimmed
            guard (envelope.routeEntityId.isEmpty || parentLabelId.isEmpty || parentLabelId == envelope.routeEntityId),
                  let bodyDict = entry.bodyDict, statusOK(bodyDict), let dataArr = bodyDict.dictArray("data") else { continue }
            for group in dataArr {
                if orderLabelName == nil, let label = group.str("labelName").map(cleanWhitespace), !label.isEmpty { orderLabelName = label }
                for vo in group.dictArray("ieltsQuestionInfoVos") ?? [] {
                    if let qid = vo.nonEmpty("id") { orderIds.append(qid.lowercased()) }
                    if let code = vo.nonEmpty("questionCode") { orderCodes.append(code.lowercased()) }
                }
            }
            if !orderIds.isEmpty || !orderCodes.isEmpty { break }
        }
        let isPart23ForFingerprint = (routeTypeParam == "part23")
            || (envelope.dom.dict("next_data_hint")?.dict("query")?.lower("type") == "part23")
        let isPart23 = isPart23ForFingerprint || !orderIds.isEmpty

        var seeds: [SpeakingQuestionSeed] = [], seenSeedKeys = Set<String>()
        func addSeed(key: String, stem: String, audioUrl: String, recTimeSec: Int? = nil, itemIndex: Int, hasChildren: Bool, meta: SpeakingSeedMeta) {
            let part = inferSpeakingPart(
                routeTypeParam: meta.typeParam, sourceQuestionKey: key, parentQuestionCode: meta.parentCode,
                stemText: stem, recordingTimeSec: recTimeSec, isPart23: isPart23, itemIndex: itemIndex,
                hasChildrenInParent: hasChildren, titleHint: "\(meta.ieltsName) \(meta.questionName) \(envelope.pageTitle)"
            )
            let normKey = key.webLowerTrimmed
            guard seenSeedKeys.insert(normKey.isEmpty ? "idx_\(seeds.count)" : normKey).inserted else { return }
            seeds.append((key, stem, audioUrl, part, meta))
        }
        func addNodeSeed(qObj: [String: Any], info: [String: Any], key: String, itemIndex: Int, hasChildren: Bool, meta: SpeakingSeedMeta, requireContent: Bool = false) {
            let stem = cleanSpeakingStemText(firstNonEmptyString(in: [qObj, info], keys: ["stem", "listen_text", "title"]) ?? "")
            let audioUrl = extractFirstSpeakingListenURL(from: [qObj, info], baseURL: envelope.sourceUrl)
            if requireContent && stem.isEmpty && audioUrl.isEmpty { return }
            let rawRecTime = qObj.dict("recording_time")?["time"] ?? qObj["recording_time"] ?? qObj["recordingTime"]
            addSeed(key: key, stem: stem, audioUrl: audioUrl, recTimeSec: WebSharedJSON.intValue(rawRecTime).flatMap { $0 > 0 ? $0 : nil }, itemIndex: itemIndex, hasChildren: hasChildren, meta: meta)
        }

        let serialKeys = ["serialNumber", "parentQuestionCode", "questionCode"]
        typealias SpeakingRoot = (qInfo: [String: Any], dataDict: [String: Any], qId: String, parentCode: String, rank: Int, idx: Int)
        var rootsByKey: [String: SpeakingRoot] = [:]
        for (revIdx, entry) in orderedCache.reversed().enumerated() {
            guard isQuestionDataEndpoint(entry.lowerURL), let bodyDict = entry.bodyDict,
                  !hasSpeakingPassageConflict(entry, envelope: envelope, checkEntryPassageKey: false) else { continue }
            let dataDict = unwrapDataObject(bodyDict), qInfo = dataDict.dict("questionInfo") ?? dataDict, pair = [qInfo, dataDict]
            let qId = (firstNonEmptyString(in: pair, keys: ["id", "questionId"]) ?? entry.entityId).webLowerTrimmed
            let rawParent = cleanWhitespace(firstNonEmptyString(in: pair, keys: serialKeys) ?? ""), serial = rawParent.lowercased()
            let rootLabelId = (firstNonEmptyString(in: pair, keys: ["labelId", "parentLabelId"]) ?? "").webLowerTrimmed
            if isPart23 {
                let matchesReqKey = !envelope.routePassageKey.isEmpty && entry.requestPassageKey == envelope.routePassageKey
                if !orderIds.isEmpty || !orderCodes.isEmpty {
                    let inOrder = (!qId.isEmpty && orderIds.contains(qId)) || (!serial.isEmpty && orderCodes.contains(serial))
                    let matchesEntity = !envelope.routeEntityId.isEmpty && (qId == envelope.routeEntityId || rootLabelId == envelope.routeEntityId)
                    if !inOrder && !matchesEntity && !matchesReqKey { continue }
                } else if !envelope.routeEntityId.isEmpty && !rootLabelId.isEmpty && rootLabelId != envelope.routeEntityId && !matchesReqKey { continue }
            }
            let rootKey = !serial.isEmpty ? serial : (!qId.isEmpty ? "id:\(qId)" : "idx:\(revIdx)")
            let rank = min(!qId.isEmpty ? (orderIds.firstIndex(of: qId) ?? Int.max) : Int.max, !serial.isEmpty ? (orderCodes.firstIndex(of: serial) ?? Int.max) : Int.max)
            rootsByKey[rootKey] = (qInfo, dataDict, qId, rawParent, rank, revIdx)
        }
        for root in rootsByKey.values.sorted(by: { $0.rank != $1.rank ? $0.rank < $1.rank : $0.idx < $1.idx }) {
            let qObj = root.qInfo.dict("question") ?? root.qInfo, pair = [root.qInfo, root.dataDict]
            let meta: SpeakingSeedMeta = (
                root.parentCode, routeTypeParam,
                cleanWhitespace(firstNonEmptyString(in: pair, keys: ["ieltsName", "paperName", "paper_name"]) ?? ""),
                cleanWhitespace(firstNonEmptyString(in: pair, keys: ["questionName", "title"]) ?? ""), root.qId
            )
            if let children = qObj.dictArray("children"), !children.isEmpty {
                for (childIdx, child) in children.enumerated() {
                    let cInfo = child.dict("questionInfo") ?? child
                    let fbCode = root.parentCode.isEmpty ? "q_\(childIdx + 1)" : "\(root.parentCode)__\(childIdx + 1)"
                    let childCode = cleanWhitespace(firstNonEmptyString(in: [cInfo, child], keys: ["serialNumber", "childQuestionCode", "questionCode"]) ?? fbCode)
                    addNodeSeed(qObj: cInfo.dict("question") ?? cInfo, info: cInfo, key: childCode, itemIndex: seeds.count, hasChildren: true, meta: meta)
                }
            } else {
                let code = !root.parentCode.isEmpty ? root.parentCode : (!root.qId.isEmpty ? "q_\(root.qId)" : "q_\(seeds.count + 1)")
                addNodeSeed(qObj: qObj, info: root.qInfo, key: code, itemIndex: seeds.count, hasChildren: false, meta: meta, requireContent: true)
            }
        }

        var seedSource = seeds.isEmpty ? "none" : "api_split"
        if seeds.isEmpty {
            let speakingList: [[String: Any]] = envelope.dom.dictArray("next_data_speaking_list").flatMap({ $0.isEmpty ? nil : $0 })
                ?? orderedCache.firstMapped({ $0.lowerURL.contains("/_next/data/") ? $0.bodyDict?.dict("pageProps")?.dictArray("questionInfoList").flatMap({ $0.isEmpty ? nil : $0 }) : nil }) ?? []
            for (idx, rawItem) in speakingList.enumerated() {
                let qi = rawItem.dict("questionInfo") ?? rawItem
                let parentCode = cleanWhitespace(qi.firstNonEmpty(["parentQuestionCode", "parent_question_code"]) ?? "")
                let rawSerial = cleanWhitespace(qi.firstNonEmpty(["serialNumber", "questionCode"]) ?? "")
                let serial = !rawSerial.isEmpty ? rawSerial : (!parentCode.isEmpty ? parentCode : "q_\(idx + 1)")
                let meta: SpeakingSeedMeta = (parentCode, (qi.str("type") ?? routeTypeParam).lowercased(), cleanWhitespace(qi.str("ieltsName") ?? ""), cleanWhitespace(qi.str("questionName") ?? ""), qi.lower("id"))
                addNodeSeed(qObj: qi.dict("question") ?? qi, info: qi, key: serial, itemIndex: idx, hasChildren: speakingList.count > 1 && idx > 0, meta: meta)
            }
            if !seeds.isEmpty {
                seedSource = "ssr_next_data"
                diag("speaking_seeds_ssr_fallback", "info", "Speaking question seeds resolved from SSR next_data because API question endpoints were absent.", ["parse_source": "ssr_next_data", "seed_count": "\(seeds.count)"])
            }
        }

        if seeds.isEmpty, let domSpeaking = envelope.dom.dict("speaking") {
            let stems = domSpeaking.strArr("stems").map(cleanSpeakingStemText).filter { !$0.isEmpty }
            let promptAudios = domSpeaking.strArr("prompt_audio_urls").compactMap { normalizeSpeakingAudioURL($0, baseURL: envelope.sourceUrl) }
            let count = max(stems.count, max(promptAudios.count, domRecordedAudioUrls.count))
            let domMeta: SpeakingSeedMeta = (envelope.routeSerialNumber, routeTypeParam, "", "", envelope.routeEntityId)
            for idx in 0..<count {
                addSeed(key: envelope.routeSerialNumber.isEmpty ? "" : "\(envelope.routeSerialNumber)__\(idx + 1)", stem: idx < stems.count ? stems[idx] : "", audioUrl: idx < promptAudios.count ? promptAudios[idx] : "", itemIndex: idx, hasChildren: count > 1, meta: domMeta)
            }
            if !seeds.isEmpty {
                seedSource = "dom_fallback"
                diag("speaking_seeds_dom_fallback", "warning", "Speaking question seeds fell back to DOM extraction because API and SSR question seeds were empty.", ["parse_source": "dom_fallback", "seed_count": "\(seeds.count)"])
            }
        }

        var questions: [CapturedSpeakingQuestionDraft] = [], usedRecordingKeys = Set<String>()
        questions.reserveCapacity(max(seeds.count, recordingsByCode.count))
        var latestRecordingTimestampMs: Int64 = 0, placeholderStemCount = 0, unmatchedRecordingCount = 0
        func appendQ(part: Int, key: String, stem: String, qAudio: String = "", userUrl: String, dur: Double?, ts: Int64?) -> Int64 {
            let turn = questions.count + 1
            questions.append(CapturedSpeakingQuestionDraft(part: part, turnOrder: turn, sourceQuestionKey: key, examinerQuestion: stem.isEmpty ? "Speaking Question \(turn)" : stem, questionAudioUrl: qAudio, userAudioUrl: userUrl, userAudioDurationSec: dur))
            return ts ?? 0
        }
        for (idx, seed) in seeds.enumerated() {
            let normKey = seed.sourceQuestionKey.webLowerTrimmed, normParent = seed.meta.parentCode.webLowerTrimmed
            let matchedKey: String? = (!normKey.isEmpty && recordingsByCode[normKey] != nil) ? normKey
                : (seeds.count == 1 && !normParent.isEmpty && recordingsByCode[normParent] != nil) ? normParent
                : (seeds.count == 1 && recordingsByCode.count == 1) ? recordingsByCode.keys.first : nil
            let matched = matchedKey.flatMap { k -> SpeakingUserRecording? in guard let rec = recordingsByCode[k] else { return nil }; usedRecordingKeys.insert(k); return rec }
            let domUrl = (matched == nil && recordingsByCode.isEmpty && idx < domRecordedAudioUrls.count) ? domRecordedAudioUrls[idx] : ""
            if seed.examinerQuestion.isEmpty { placeholderStemCount += 1 }
            latestRecordingTimestampMs = max(latestRecordingTimestampMs, appendQ(
                part: seed.part, key: seed.sourceQuestionKey.isEmpty ? (matched?.childCode ?? "") : seed.sourceQuestionKey,
                stem: seed.examinerQuestion, qAudio: seed.questionAudioUrl, userUrl: matched?.recordingUrl ?? domUrl,
                dur: matched?.durationSec, ts: matched?.timestampMs ?? (domUrl.isEmpty ? nil : extractSpeakingRecordingTimestampMs(from: domUrl))
            ))
        }
        for normKey in recordingOrderKeys where !usedRecordingKeys.contains(normKey) {
            guard let rec = recordingsByCode[normKey] else { continue }
            unmatchedRecordingCount += 1; placeholderStemCount += 1
            let part = inferSpeakingPart(routeTypeParam: routeTypeParam, sourceQuestionKey: rec.childCode, parentQuestionCode: rec.childCode, stemText: "", recordingTimeSec: rec.durationSec.map { Int($0.rounded()) }, isPart23: isPart23, itemIndex: questions.count, hasChildrenInParent: false, titleHint: envelope.pageTitle)
            latestRecordingTimestampMs = max(latestRecordingTimestampMs, appendQ(part: part, key: rec.childCode, stem: "", userUrl: rec.recordingUrl, dur: rec.durationSec, ts: rec.timestampMs))
        }
        guard questions.contains(where: \.hasUserAudio) else { envelope.rejectReasons.speaking = "no_questions_with_user_audio"; return nil }
        if unmatchedRecordingCount > 0 { diag("speaking_unmatched_recording_appended", "warning", "Appended \(unmatchedRecordingCount) speaking recording(s) without matching question seed.", ["unmatched_count": "\(unmatchedRecordingCount)", "seed_count": "\(seeds.count)"]) }
        if placeholderStemCount > 0 { diag("speaking_missing_question_stem", "warning", "\(placeholderStemCount) speaking turn(s) used placeholder question stem.", ["placeholder_count": "\(placeholderStemCount)", "total_turns": "\(questions.count)"]) }

        let distinctParts = Array(Set(questions.map(\.part))).filter { (1...3).contains($0) }.sorted()
        let coveredPartSet = Set(distinctParts)
        let (partScope, partScopeDisplay) = formatSpeakingPartScope(parts: distinctParts)
        let treeName = findTreeTestName(in: orderedCache)
        let firstIeltsName = seeds.first(where: { !$0.meta.ieltsName.isEmpty })?.meta.ieltsName
        let firstQuestionName = seeds.first(where: { !$0.meta.questionName.isEmpty })?.meta.questionName
        let speakingTitleCandidates: [String?] = [
            combineNameParts(firstIeltsName ?? treeName, firstQuestionName ?? orderLabelName),
            firstIeltsName, combineNameParts(treeName, orderLabelName), orderLabelName, firstQuestionName,
            envelope.dom.str("title"), cleanPageTitle(envelope.pageTitle),
        ] + envelope.identityHints.titleCandidates.map(Optional.some)
        var rawTopicTitle = resolveTestName(
            candidates: speakingTitleCandidates,
            fallback: "IELTS Speaking \(partScopeDisplay)"
        )
        if distinctParts == [1] {
            let baseResolved = CanonicalTestIdentity.resolveSpeaking(
                topicTitle: rawTopicTitle, partScope: partScope, coveredParts: coveredPartSet
            )
            if baseResolved.canonicalTestTitle != nil, (baseResolved.subtitle ?? "").isEmpty, !baseResolved.canonicalTestKey.isEmpty {
                for cand in speakingTitleCandidates {
                    guard let cleaned = cleanTestNameCandidate(cand), !cleaned.isEmpty else { continue }
                    let candResolved = CanonicalTestIdentity.resolveSpeaking(
                        topicTitle: cleaned, partScope: partScope, coveredParts: coveredPartSet
                    )
                    if candResolved.canonicalTestKey == baseResolved.canonicalTestKey,
                       let sub = candResolved.subtitle, !sub.isEmpty
                    {
                        rawTopicTitle = cleaned
                        break
                    }
                }
            }
        }
        let recDate = latestRecordingTimestampMs > 0 ? formatEpochTM(seconds: time_t(latestRecordingTimestampMs / 1000), utc: false) : nil
        let practicedDate = recDate ?? (fingerprintDateHint?.isEmpty == false ? fingerprintDateHint : nil) ?? todayISODateFast()
        let normalizedExplicitSpeakingFp = normalizeSpeakingFingerprint(fpTrimmed)
        let explicitEntityCand = [
            envelope.routeEntityId,
            envelope.identityHints.entityId,
            seeds.first(where: { !$0.meta.questionId.isEmpty })?.meta.questionId ?? "",
            seeds.first(where: { !$0.meta.parentCode.isEmpty })?.meta.parentCode.lowercased() ?? "",
        ].first(where: { !$0.isEmpty }) ?? ""
        let sourceEntityId = CanonicalTestIdentity.extractSourceEntityId(
            skill: .speaking, explicitEntityId: explicitEntityCand,
            fingerprint: normalizedExplicitSpeakingFp ?? fpTrimmed, sourceUrl: envelope.sourceUrl
        )
        let entityIdForFp: String = {
            if !sourceEntityId.isEmpty { return sourceEntityId }
            if !explicitEntityCand.isEmpty { return explicitEntityCand }
            let fallbackUrl = !envelope.identityHints.canonicalUrl.isEmpty
                ? envelope.identityHints.canonicalUrl
                : canonicalSpeakingFallbackURL(envelope.sourceUrl)
            return "h\(CaptureCanonicalIdentity.fnv1a64Hex(fallbackUrl))"
        }()
        let captureFingerprint = normalizedExplicitSpeakingFp
            ?? "koolearn:speaking:\(isPart23ForFingerprint ? "part23" : "q"):\(entityIdForFp)"
        let isSpeakingMock = envelope.identityHints.isMock || distinctParts == [1, 2, 3] || isMockMultiPartURL(envelope.sourceUrl)
        let speakingParseSource = (recordingSource == "dom_fallback" || seedSource == "dom_fallback") ? "dom_fallback" : (seedSource == "ssr_next_data" ? "ssr_next_data" : "api_split")
        return (CapturedSpeakingDraft(
            topicTitle: ReviewRecordHierarchy.speakingDisplayTitle(
                topicTitle: rawTopicTitle, partScope: partScope, coveredParts: coveredPartSet
            ),
            partScope: partScope, practicedDate: practicedDate, questions: questions,
            captureFingerprint: captureFingerprint, sourceUrl: envelope.sourceUrl.webTrimmed,
            sourceEntityId: sourceEntityId, isMock: isSpeakingMock
        ), speakingParseSource)
    }

    private static func normalizeSpeakingFingerprint(_ raw: String) -> String? {
        let trimmed = raw.webTrimmed
        guard trimmed.lowercased().hasPrefix("koolearn:speaking:") else { return nil }
        let parts = trimmed.split(separator: ":", omittingEmptySubsequences: false).map(String.init)
        guard parts.count >= 4 else { return nil }
        let scope = parts[2].webLowerTrimmed
        guard scope == "part23" || scope == "q" || scope == "entity" else { return nil }
        let id = parts[3].webTrimmed
        guard !id.isEmpty else { return nil }
        if parts.count == 4 { return "koolearn:speaking:\(scope):\(id)" }
        if parts.count == 5, firstCapturedGroup(from: speakingFingerprintDateRegex, in: ":\(parts[4])") != nil {
            return "koolearn:speaking:\(scope):\(id)"
        }
        return nil
    }

    private static func canonicalSpeakingFallbackURL(_ rawUrl: String) -> String {
        let canon = CaptureCanonicalIdentity.canonicalSourceURL(rawUrl, normalizeHost: WebSharedJSON.canonicalPracticeHost)
        guard var comps = URLComponents(string: canon.isEmpty ? rawUrl : canon) else {
            return canon.isEmpty ? rawUrl : canon
        }
        comps.fragment = nil
        if let items = comps.queryItems {
            let volatile: Set<String> = ["questionno", "test", "test2", "tab", "part", "page"]
            let kept = items.filter { !volatile.contains($0.name.lowercased()) }
            comps.queryItems = kept.isEmpty ? nil : kept
        }
        return comps.string ?? canon
    }

    private static func normalizeSpeakingAudioURL(_ raw: String?, baseURL: String? = nil) -> String? {
        normalizeAudioURL(raw, baseURL: baseURL).flatMap { $0.lowercased().contains("/yd/imfile/teacher/") ? nil : $0 }
    }
    private static func extractSpeakingRecordingTimestampMs(from urlString: String) -> Int64? {
        firstCapturedGroup(from: speakingRecordTimestampRegex, in: urlString).flatMap(Int64.init).flatMap { $0 > 0 ? $0 : nil }
    }

    private static func extractFirstSpeakingListenURL(from dicts: [[String: Any]], baseURL: String? = nil) -> String {
        for dict in dicts {
            for key in ["listenUrl", "listen_url", "audioUrl", "audio_url"] {
                let cands = (dict[key] as? [Any])?.compactMap(WebSharedJSON.stringValue) ?? [dict.str(key)].compactMap { $0 }
                if let norm = cands.firstMapped({ normalizeSpeakingAudioURL($0, baseURL: baseURL) }) { return norm }
            }
        }
        return ""
    }

    private static func cleanSpeakingStemText(_ rawHTML: String) -> String {
        let t = rawHTML.webTrimmed
        guard !t.isEmpty else { return "" }
        let l = t.lowercased()
        let keep = l.contains("you should say") || l.contains("<br") || l.contains("\n")
        return keep ? stripHTML(t, blockSeparator: "\n", preserveTables: true) : stripHTML(t)
    }

    private static func inferSpeakingPart(
        routeTypeParam: String, sourceQuestionKey: String, parentQuestionCode: String, stemText: String,
        recordingTimeSec: Int?, isPart23: Bool, itemIndex: Int, hasChildrenInParent: Bool, titleHint: String
    ) -> Int {
        for code in [sourceQuestionKey, parentQuestionCode] where !code.isEmpty {
            let lower = code.lowercased()
            if !lower.contains("part23"),
               let partNum = firstCapturedGroup(from: speakingPartCodeRegex, in: lower).flatMap(Int.init),
               (1...3).contains(partNum) { return partNum }
        }
        let normType = routeTypeParam.webLowerTrimmed
        if normType == "part2" || normType == "2" { return 2 }
        if normType == "part3" || normType == "3" { return 3 }
        if stemText.lowercased().contains("you should say") || (recordingTimeSec ?? 0) >= 90 { return 2 }
        if isPart23 { return (!hasChildrenInParent && itemIndex == 0) ? 2 : 3 }
        let lt = titleHint.lowercased()
        let p1 = lt.contains("part 1") || lt.contains("part1")
        let p2 = (lt.contains("part 2") || lt.contains("part2")) && !lt.contains("part 2&3") && !lt.contains("part23")
        let p3 = lt.contains("part 3") || lt.contains("part3")
        return ((p1 ? 1 : 0) + (p2 ? 1 : 0) + (p3 ? 1 : 0) == 1) ? (p2 ? 2 : (p3 ? 3 : 1)) : 1
    }

    private static func formatSpeakingPartScope(parts: [Int]) -> (scope: String, display: String) {
        let map: [[Int]: (String, String)] = [
            [1]: ("part1", "Part 1"), [2]: ("part2", "Part 2"), [3]: ("part3", "Part 3"),
            [1, 2]: ("part1_2", "Part 1 & 2"), [2, 3]: ("part2_3", "Part 2 & 3"),
            [1, 3]: ("part1_3", "Part 1 & 3"), [1, 2, 3]: ("full", "Part 1–3"),
        ]
        return map[parts] ?? ("part1", "Part 1")
    }

    private static func parseSpeakingDurationSeconds(_ raw: Any?) -> Double? {
        guard let v = WebSharedJSON.doubleValue(raw), v > 0 else { return nil }
        let sec = v >= 1000 ? (v / 1000.0) : v
        return (sec > 0 && sec < 86_400) ? ((sec * 100).rounded() / 100) : nil
    }

    private static func parseEpochMilliseconds(_ raw: Any?) -> Int64? {
        guard let v = WebSharedJSON.doubleValue(raw), v > 0 else { return nil }
        let ms = v < 1_000_000_000_000 ? Int64((v * 1000).rounded()) : Int64(v.rounded())
        return ms > 0 ? ms : nil
    }

    private static func parseISO8601EpochMilliseconds(_ raw: String) -> Int64? {
        let b = Array(raw.webTrimmed.utf8), n = b.count
        guard n >= 19, b[4] == 0x2D, b[7] == 0x2D, (b[10] == 0x54 || b[10] == 0x74 || b[10] == 0x20),
              b[13] == 0x3A, b[16] == 0x3A else { return nil }
        @inline(__always) func d2(_ i: Int) -> Int? {
            let a = Int(b[i]) - 48, c = Int(b[i + 1]) - 48
            return (0...9).contains(a) && (0...9).contains(c) ? (a * 10 + c) : nil
        }
        guard let yHi = d2(0), let yLo = d2(2), let mo = d2(5), let day = d2(8),
              let hr = d2(11), let mn = d2(14), let sc = d2(17) else { return nil }
        let yr = yHi * 100 + yLo
        guard (1970...9999).contains(yr), (1...12).contains(mo), (1...31).contains(day),
              (0...23).contains(hr), (0...59).contains(mn), (0...60).contains(sc) else { return nil }
        var idx = 19, fracMs: Int64 = 0, tzOffsetSec: Int64 = 0
        if idx < n && (b[idx] == 0x2E || b[idx] == 0x2C) {
            idx += 1; var mul: Int64 = 100, sawDigit = false
            while idx < n && (0x30...0x39).contains(b[idx]) {
                sawDigit = true; if mul > 0 { fracMs += Int64(b[idx] - 48) * mul; mul /= 10 }; idx += 1
            }
            if !sawDigit { return nil }
        }
        if idx < n {
            if b[idx] == 0x5A || b[idx] == 0x7A { idx += 1 }
            else if b[idx] == 0x2B || b[idx] == 0x2D {
                let sign: Int64 = b[idx] == 0x2B ? 1 : -1; idx += 1
                guard idx + 2 <= n, let tzh = d2(idx) else { return nil }
                idx += 2; if idx < n && b[idx] == 0x3A { idx += 1 }
                let tzm = (idx + 2 <= n ? d2(idx) : nil).map { idx += 2; return $0 } ?? 0
                guard (0...23).contains(tzh), (0...59).contains(tzm) else { return nil }
                tzOffsetSec = sign * Int64(tzh * 3600 + tzm * 60)
            } else { return nil }
        }
        guard idx == n else { return nil }
        let y = Int64(yr) - (mo <= 2 ? 1 : 0), era = (y >= 0 ? y : y - 399) / 400, yoe = y - era * 400
        let doy = (153 * Int64(mo + (mo > 2 ? -3 : 9)) + 2) / 5 + Int64(day) - 1
        let days = era * 146_097 + yoe * 365 + yoe / 4 - yoe / 100 + doy - 719_468
        return (days * 86_400 + Int64(hr * 3600 + mn * 60 + min(sc, 59)) - tzOffsetSec) * 1000 + fracMs
    }

    private static func selectBestStudentListItem(
        from list: [[String: Any]], preferredLocalDate: String?, baseURL: String
    ) -> (url: String, durationSec: Double?, timestampMs: Int64?)? {
        let cands: [(url: String, durationSec: Double?, timestampMs: Int64?)] = list.compactMap { item in
            guard let rawUrl = item.firstNonEmpty(["recordingUrl", "recording_url"]),
                  let url = normalizeSpeakingAudioURL(rawUrl, baseURL: baseURL) else { return nil }
            let ts = parseEpochMilliseconds(item.firstVal(["createTimeNum", "createTime", "updateTime"]))
                ?? extractSpeakingRecordingTimestampMs(from: url)
            return (url, parseSpeakingDurationSeconds(item.firstVal(["recordingTime", "recording_time"])), ts)
        }
        guard !cands.isEmpty else { return nil }
        let matches = preferredLocalDate?.isEmpty == false ? cands.filter {
            $0.timestampMs.flatMap { $0 > 0 ? formatEpochTM(seconds: time_t($0 / 1000), utc: false) : nil } == preferredLocalDate
        } : []
        let pool = matches.isEmpty ? cands : matches
        return pool.max { ($0.timestampMs ?? 0) < ($1.timestampMs ?? 0) } ?? pool.first
    }

    private typealias WritingTitleFields = (ielts: String?, tree: String?, qName: String?)
    private typealias WritingCacheContext = (
        prompt: String?, promptImageUrls: [String], promptMeta: WritingTitleFields,
        titleMeta: WritingTitleFields, titleSerialNumber: String?
    )

    private static func isMockWritingContext(envelope: Envelope) -> Bool {
        if envelope.identityHints.isMock { return true }
        if CanonicalTestIdentity.isMockWriting(sourceUrl: envelope.sourceUrl, captureFingerprint: envelope.sourceFingerprint) {
            return true
        }
        return envelope.orderedCache.contains { $0.lowerURL.contains("getmockreport") }
    }

    private static func buildWritingDraft(
        promptText: String, promptHTML: String?, essayText: String, explicitImage: String? = nil,
        cacheCtx: WritingCacheContext, explicitNames: [String?], extraQuestionNames: [String?] = [],
        explicitTaskType: String? = nil, taskTypeURLContext: String, rawWordCount: Int, rawDurationSec: Int,
        explicitEntityId: String = "", envelope: Envelope
    ) -> CapturedWritingDraft {
        let domW = envelope.dom.dict("writing")
        let rawImages = [explicitImage].compactMap { $0 } + (promptHTML.map { extractContentImageURLs(from: $0, baseURL: envelope.sourceUrl) } ?? [])
            + cacheCtx.promptImageUrls + (domW?.strArr("image_urls") ?? []) + [domW?.str("image_url")].compactMap { $0 }
        let allImages = dedupMapped(rawImages) { normalizeContentImageURL($0, baseURL: envelope.sourceUrl) }, imageUrl = allImages.first ?? ""
        let routeSerial: String? = envelope.routeSerialNumber.isEmpty ? nil : envelope.routeSerialNumber
        let rawTestName = resolveWritingTestName(
            explicitNames: explicitNames + [cacheCtx.titleMeta.ielts],
            treeNames: [cacheCtx.promptMeta.tree, cacheCtx.titleMeta.tree, findTreeTestName(in: envelope.orderedCache)],
            questionNames: extraQuestionNames + [cacheCtx.promptMeta.qName, cacheCtx.titleMeta.qName, cacheCtx.titleSerialNumber, routeSerial],
            domTitle: envelope.dom.str("title"), pageTitle: cleanPageTitle(envelope.pageTitle),
            hintTitles: envelope.identityHints.titleCandidates
        )
        let taskType = inferWritingTaskType(
            explicit: explicitTaskType, testName: rawTestName, promptText: promptText,
            sourceUrl: taskTypeURLContext, imageUrl: imageUrl, identityHintTaskType: envelope.identityHints.taskType
        )
        let cleanedName = cleanWhitespace(rawTestName)
        let nameId = ReviewRecordHierarchy.parseTestIdentity(from: cleanedName, allowWritingTaskStrip: true)
        let testName = cleanedName.isEmpty ? "IELTS Writing Practice"
            : ((nameId.hasTestLevel && nameId.inlineTaskType == nil) ? "\(cleanedName) \(taskType.displayName)" : cleanedName)
        let isMock = CanonicalTestIdentity.isMockWriting(
            isMockHint: isMockWritingContext(envelope: envelope),
            sourceUrl: envelope.sourceUrl,
            captureFingerprint: envelope.sourceFingerprint
        )
        let fingerprint = resolveCaptureFingerprint(
            envelope: envelope, skillTag: Skill.writing.rawValue,
            fallbackSeed: writingFallbackFingerprintSeed(envelope: envelope, promptText: promptText, essayText: essayText, testName: testName),
            writingTaskType: taskType, isMockWriting: isMock
        )
        let entityCand = [
            envelope.identityHints.entityId, envelope.routeEntityId, explicitEntityId,
            cacheCtx.titleSerialNumber ?? "", envelope.routeSerialNumber,
        ].first(where: { !$0.isEmpty }) ?? ""
        let sourceEntityId = CanonicalTestIdentity.extractSourceEntityId(
            skill: .writing, explicitEntityId: entityCand, fingerprint: fingerprint, sourceUrl: envelope.sourceUrl
        )
        return CapturedWritingDraft(
            taskType: taskType, testName: testName, promptText: promptText, essayText: essayText,
            wordCount: rawWordCount > 0 ? rawWordCount : countWords(essayText), durationSec: max(0, rawDurationSec),
            imageUrl: imageUrl, captureFingerprint: fingerprint, sourceUrl: envelope.sourceUrl.webTrimmed,
            extraImageUrls: Array(allImages.dropFirst()),
            sourceEntityId: sourceEntityId, isMock: isMock
        )
    }

    private static func stripWritingHTML(_ raw: String?) -> String { stripHTML(raw ?? "", blockSeparator: "\n\n", preserveTables: false) }

    private static func parseStructuredWriting(envelope: Envelope) -> (draft: CapturedWritingDraft, parseSource: String)? {
        var cachedCtx: WritingCacheContext?
        func getCacheCtx() -> WritingCacheContext {
            if let cachedCtx { return cachedCtx }
            let ctx = extractWritingCacheContext(envelope: envelope)
            cachedCtx = ctx
            return ctx
        }
        if let direct = envelope.orderedCache.firstMapped({
            parseDirectWritingEntry(entry: $0, envelope: envelope, getCacheCtx: getCacheCtx)
        }) { return (direct, "api_direct") }
        var endpointReject = "no_writing_note_endpoint"
        if let draft = parseKoolearnWritingEndpoints(envelope: envelope, getCacheCtx: getCacheCtx, rejectReason: &endpointReject) {
            return (draft, "api_split")
        }
        guard envelope.skillHint == "writing" else {
            envelope.rejectReasons.writing = "skill_mismatch(\(envelope.skillHint));\(endpointReject)"
            return nil
        }
        guard let domWriting = envelope.dom.dict("writing") else {
            envelope.rejectReasons.writing = "\(endpointReject);missing_dom_writing"
            return nil
        }
        let domPromptText = stripWritingHTML(domWriting.str("prompt_text"))
        let essayText = normalizeWritingEssayText(domWriting.str("essay_text") ?? "")
        guard !domPromptText.isEmpty, !essayText.isEmpty else {
            envelope.rejectReasons.writing = "\(endpointReject);dom_writing_incomplete(prompt=\(!domPromptText.isEmpty),essay=\(!essayText.isEmpty))"
            return nil
        }
        let cacheCtx = getCacheCtx()
        envelope.diagnostics.add(
            code: "writing_dom_fallback", severity: "warning",
            message: "Writing capture fell back to DOM extraction because no writing API note matched.",
            details: ["parse_source": "dom_fallback", "endpoint_reject": endpointReject]
        )
        let draft = buildWritingDraft(
            promptText: pickBetterStructuredWritingText(
                primary: domPromptText, fallback: stripWritingHTML(cacheCtx.prompt), stripTimingPrefix: true
            ),
            promptHTML: domWriting.str("prompt_text"), essayText: essayText, cacheCtx: cacheCtx,
            explicitNames: [cacheCtx.promptMeta.ielts], taskTypeURLContext: envelope.sourceUrl,
            rawWordCount: domWriting.int("word_count") ?? 0, rawDurationSec: domWriting.int("duration_sec") ?? 0, envelope: envelope
        )
        return (draft, "dom_fallback")
    }

    private static func parseDirectWritingEntry(
        entry: CacheEntry, envelope: Envelope, getCacheCtx: () -> WritingCacheContext
    ) -> CapturedWritingDraft? {
        guard let bodyDict = entry.bodyDict else { return nil }
        let payload = unwrapDataObject(bodyDict)
        let essayText = normalizeWritingEssayText(payload.firstStr(["essayText", "essay_text", "essayContent", "essay_content"]) ?? "")
        guard !essayText.isEmpty else { return nil }
        let rawPrompt = payload.firstStr(["promptText", "prompt_text", "questionText", "question_text"])
        guard payload.str("skill")?.lowercased() == "writing" || envelope.skillHint == "writing"
                || entry.lowerURL.contains("writ") || rawPrompt != nil else { return nil }
        let cacheCtx = getCacheCtx()
        let promptSource = rawPrompt ?? envelope.dom.dict("writing")?.str("prompt_text") ?? cacheCtx.prompt ?? ""
        let promptText = stripWritingHTML(promptSource)
        guard !promptText.isEmpty else { return nil }
        let explicitEntity = (payload.firstNonEmpty(["questionId", "question_id", "questionCode", "serialNumber", "paperId", "paper_id"])
            ?? entry.entityId).webLowerTrimmed
        return buildWritingDraft(
            promptText: promptText, promptHTML: promptSource, essayText: essayText,
            explicitImage: payload.firstStr(["imageUrl", "image_url", "chartUrl", "chart_url"]), cacheCtx: cacheCtx,
            explicitNames: ["paperName", "paper_name", "testName", "test_name"].map { payload.str($0) } + [cacheCtx.promptMeta.ielts],
            extraQuestionNames: [payload.str("questionName")], explicitTaskType: payload.firstStr(["taskType", "task_type"]),
            taskTypeURLContext: envelope.sourceUrl + " " + entry.url,
            rawWordCount: payload.firstInt(wordCountKeys) ?? 0,
            rawDurationSec: payload.firstInt(durationSecKeys) ?? 0, explicitEntityId: explicitEntity, envelope: envelope
        )
    }

    private static func parseKoolearnWritingEndpoints(
        envelope: Envelope, getCacheCtx: () -> WritingCacheContext, rejectReason: inout String
    ) -> CapturedWritingDraft? {
        let domWriting = envelope.dom.dict("writing")
        var noteEndpointCount = 0, emptyEssayCount = 0, emptyPromptCount = 0
        for noteEntry in envelope.orderedCache where isWritingNoteEndpoint(noteEntry.lowerURL) {
            noteEndpointCount += 1
            guard let bodyDict = noteEntry.bodyDict else { continue }
            let record = extractWritingNoteRecords(from: bodyDict).map {
                $0.isEmpty ? [:] : selectBestWritingNoteRecord(from: $0, envelope: envelope)
            } ?? unwrapDataObject(bodyDict)
            let reqBody = noteEntry.requestBody
            let normalizedApiEssay = normalizeWritingEssayText(extractWritingRecordEssay(from: record) ?? extractWritingRecordEssay(from: reqBody) ?? "")
            let normalizedDomEssay = normalizeWritingEssayText(domWriting?.str("essay_text") ?? "")
            let essayText = pickBetterStructuredWritingText(primary: normalizedApiEssay, fallback: normalizedDomEssay)
            guard !essayText.isEmpty else { emptyEssayCount += 1; continue }
            let epPath: String = { let p = urlPathComponent(from: ObsSanitizer.sanitizeURL(noteEntry.url)); return p.isEmpty ? "unknown" : p }()
            if normalizedApiEssay.isEmpty && !normalizedDomEssay.isEmpty {
                envelope.diagnostics.add(code: "writing_dom_essay_fallback", severity: "info", message: "Writing note API essay was empty; used DOM essay fallback.", details: ["endpoint": epPath])
            }
            let cacheCtx = getCacheCtx(), cachedP = stripWritingHTML(cacheCtx.prompt), domP = stripWritingHTML(domWriting?.str("prompt_text")), recP = stripWritingHTML(record.str("stem"))
            let promptText = pickBetterStructuredWritingText(primary: !cachedP.isEmpty ? cachedP : (!domP.isEmpty ? domP : recP), fallback: !domP.isEmpty ? domP : recP, stripTimingPrefix: true)
            guard !promptText.isEmpty else {
                emptyPromptCount += 1
                envelope.diagnostics.add(code: "writing_note_missing_prompt", severity: "warning", message: "Skipped writing note endpoint because prompt text could not be resolved.", details: ["endpoint": epPath])
                continue
            }
            let explicitEntity = (record.firstNonEmpty(["questionId", "question_id", "questionCode", "serialNumber"])
                ?? reqBody?.firstNonEmpty(["questionId", "question_id", "questionCode", "serialNumber"])
                ?? noteEntry.entityId).webLowerTrimmed
            return buildWritingDraft(
                promptText: promptText, promptHTML: cacheCtx.prompt ?? domWriting?.str("prompt_text") ?? record.str("stem") ?? "",
                essayText: essayText, explicitImage: record.firstStr(["imageUrl", "image_url"]), cacheCtx: cacheCtx,
                explicitNames: [cacheCtx.promptMeta.ielts, record.str("ieltsName"), record.str("paperName")],
                extraQuestionNames: [record.str("questionName"), record.firstStr(["serialNumber", "questionCode"])],
                explicitTaskType: record.firstStr(["taskType", "task_type"]), taskTypeURLContext: envelope.sourceUrl + " " + noteEntry.url,
                rawWordCount: record.firstInt(wordCountKeys) ?? reqBody?.firstInt(wordCountKeys) ?? domWriting?.int("word_count") ?? 0,
                rawDurationSec: record.firstInt(durationSecKeys) ?? reqBody?.firstInt(durationSecKeys) ?? domWriting?.int("duration_sec") ?? 0,
                explicitEntityId: explicitEntity, envelope: envelope
            )
        }
        if noteEndpointCount > 0 {
            if emptyPromptCount > 0 { rejectReason = "writing_note_missing_prompt(endpoints=\(noteEndpointCount))" }
            else if emptyEssayCount > 0 {
                rejectReason = "writing_note_empty_essay(endpoints=\(noteEndpointCount))"
                envelope.diagnostics.add(code: "writing_note_empty_essay", severity: "warning", message: "Matched \(emptyEssayCount) writing note endpoint(s), all with empty essay content.", details: ["endpoints": "\(noteEndpointCount)", "empty_essay_count": "\(emptyEssayCount)"])
            } else { rejectReason = "writing_note_unusable_body(endpoints=\(noteEndpointCount))" }
        }
        return nil
    }

    private static func isQuestionDataEndpoint(_ lower: String) -> Bool {
        lower.contains("getquestiondata") || lower.contains("getquestionbycode") || lower.contains("getquestioninfosby")
    }

    private static func isWritingNoteEndpoint(_ lower: String) -> Bool {
        ["getlastusernote", "getusernotelist", "saveusernote", "mywriteanswer", "writing/report"].contains { lower.contains($0) }
    }

    private static func extractWritingNoteRecords(from bodyDict: [String: Any]) -> [[String: Any]]? {
        bodyDict.dictArray("data") ?? bodyDict.dict("data")?.firstDictArray(["list", "records", "items", "noteList", "rows"])
    }

    private static func extractWritingRecordEssay(from dict: [String: Any]?) -> String? {
        dict?.firstNonEmpty([
            "essayContent", "essay_content", "content", "essayText", "essay_text", "userAnswer", "user_answer", "essay", "answer",
        ])
    }

    private static func stripWritingPromptTimingPrefix(_ text: String) -> String {
        let cleaned = cleanWhitespace(text)
        return cleaned.isEmpty ? cleaned : cleanWhitespace(regexReplace(writingPromptTimingPrefixRegex, in: cleaned, with: ""))
    }

    private static func pickBetterStructuredWritingText(primary: String, fallback: String, stripTimingPrefix: Bool = false) -> String {
        if primary.isEmpty { return fallback }
        if fallback.isEmpty { return primary }
        let keyOf: (String) -> String = stripTimingPrefix ? { stripWritingPromptTimingPrefix($0).lowercased() } : cleanWhitespace
        let pKey = keyOf(primary)
        let linesOf: (String) -> Int = {
            $0.components(separatedBy: .newlines).filter { !$0.trimmingCharacters(in: .whitespaces).isEmpty }.count
        }
        return (!pKey.isEmpty && pKey == keyOf(fallback) && linesOf(fallback) > linesOf(primary)) ? fallback : primary
    }

    private static func writingFallbackFingerprintSeed(
        envelope: Envelope, promptText: String, essayText: String, testName: String
    ) -> String {
        let questionKey: String
        if !envelope.routeEntityId.isEmpty && !nonEntityRouteSlugs.contains(envelope.routeEntityId) {
            questionKey = "q:\(envelope.routeEntityId)"
        } else if !envelope.routeSerialNumber.isEmpty {
            questionKey = "code:\(envelope.routeSerialNumber)"
        } else {
            let corePrompt = CaptureCanonicalIdentity.normalizeAnswerToken(stripWritingPromptTimingPrefix(promptText))
            questionKey = !corePrompt.isEmpty
                ? "prompt:\(String(corePrompt.prefix(300)))"
                : CaptureCanonicalIdentity.normalizeAnswerToken(testName)
        }
        let normalizedEssay = CaptureCanonicalIdentity.normalizeAnswerToken(essayText)
        return "writing::\(questionKey)::\(String(normalizedEssay.prefix(2000)))"
    }

    private static func selectBestWritingNoteRecord(from list: [[String: Any]], envelope: Envelope) -> [String: Any] {
        let nonEmpty = list.filter { !normalizeWritingEssayText(extractWritingRecordEssay(from: $0) ?? "").isEmpty }
        let candidates = nonEmpty.isEmpty ? list : nonEmpty
        if candidates.count == 1 { return candidates[0] }
        let best = candidates.enumerated().map { idx, rec -> (score: Int, recency: Int64, index: Int, rec: [String: Any]) in
            var score = 0
            let recId = (rec.firstStr(["writingNoteId", "writing_note_id", "reportId", "id"]) ?? "").webLowerTrimmed
            let recQId = (rec.firstStr(["questionId", "questionCode", "serialNumber"]) ?? "").webLowerTrimmed
            if !envelope.routeResultId.isEmpty && recId == envelope.routeResultId { score += 100 }
            if !envelope.routeEntityId.isEmpty && recQId == envelope.routeEntityId { score += 50 }
            if !envelope.routeSerialNumber.isEmpty && recQId == envelope.routeSerialNumber { score += 50 }
            if rec.int("status") == 1 { score += 10 }
            let ts = int64Timestamp(rec.firstVal(["updateTime", "update_time", "submitTime", "createTime", "create_time"]))
                ?? int64Timestamp(rec.firstVal(["writingNoteId", "id"])) ?? 0
            return (score, ts, idx, rec)
        }.max { lhs, rhs in
            if lhs.score != rhs.score { return lhs.score < rhs.score }
            if lhs.recency != rhs.recency { return lhs.recency < rhs.recency }
            return lhs.index > rhs.index
        }
        return best?.rec ?? candidates[0]
    }

    private static func int64Timestamp(_ raw: Any?) -> Int64? {
        if let num = raw as? NSNumber, CFGetTypeID(num) != CFBooleanGetTypeID() { return num.int64Value }
        guard let str = (raw as? String)?.webTrimmed else { return nil }
        if let numeric = Int64(str) { return numeric }
        let digits = str.filter(\.isNumber)
        return digits.count >= 8 ? Int64(digits.prefix(14)) : nil
    }

    private static func normalizeWritingEssayText(_ raw: String) -> String {
        let trimmed = raw.webTrimmed
        guard !trimmed.isEmpty else { return "" }
        if trimmed.contains("<"), trimmed.contains(">"), regexMatches(inlineHtmlBlockIndicatorRegex, in: trimmed) {
            return stripWritingHTML(trimmed)
        }
        var working = normalizeNewlines(trimmed)
        if working.utf8.contains(0x26) { working = decodeHTMLEntities(working) }
        var outLines: [String] = []
        for cleaned in working.components(separatedBy: "\n").map(cleanWhitespace) {
            if !cleaned.isEmpty || (!outLines.isEmpty && outLines.last != "") { outLines.append(cleaned) }
        }
        while outLines.last == "" { outLines.removeLast() }
        return outLines.joined(separator: "\n")
    }

    private static func resolveWritingTestName(
        explicitNames: [String?], treeNames: [String?], questionNames: [String?], domTitle: String?, pageTitle: String?,
        hintTitles: [String] = []
    ) -> String {
        let parseId = { ReviewRecordHierarchy.parseTestIdentity(from: $0, allowWritingTaskStrip: true) }
        var candidates = explicitNames
        for tree in treeNames {
            for qName in questionNames {
                guard let cleanQ = cleanTestNameCandidate(qName) else { continue }
                if let cand = parseId(cleanQ).bookNumber != nil ? cleanQ : combineNameParts(tree, cleanQ) {
                    candidates.append(cand)
                }
            }
            if let cleanDom = cleanTestNameCandidate(domTitle), parseId(cleanDom).bookNumber == nil,
               let combinedDom = combineNameParts(tree, cleanDom) { candidates.append(combinedDom) }
        }
        candidates += questionNames + [domTitle, pageTitle] + hintTitles.map(Optional.some) + treeNames
        var tiers: [String?] = [nil, nil, nil, nil]
        for raw in candidates {
            guard let cleaned = cleanTestNameCandidate(raw), !cleaned.isEmpty else { continue }
            let slot: Int
            if isCoarseBookOnlyTitle(cleaned) { slot = 3 } else {
                let id = parseId(cleaned)
                slot = id.hasTestLevel ? (id.inlineTaskType != nil ? 0 : 1) : 2
            }
            if tiers[slot] == nil { tiers[slot] = cleaned }
        }
        return tiers.compactMap { $0 }.first ?? "IELTS Writing Practice"
    }

    private static func findTreeTestName(in cache: [CacheEntry]) -> String? {
        var coarseFallback: String?
        for entry in cache where entry.lowerURL.contains("getieltstreename") {
            guard let body = entry.bodyDict else { continue }
            let data = unwrapDataObject(body)
            if let combined = combineNameParts(data.str("ieltsTreeName"), data.str("questionName")), !combined.isEmpty {
                if !isCoarseBookOnlyTitle(combined) { return combined }
                if coarseFallback == nil { coarseFallback = combined }
            }
        }
        return coarseFallback
    }

    private static func findMockReportTestName(in cache: [CacheEntry]) -> String? {
        cache.firstMapped { entry in
            guard entry.lowerURL.contains("getmockreport"),
                  let name = entry.bodyDict.flatMap({ unwrapDataObject($0).str("labelName") }), !name.isEmpty else { return nil }
            return name
        }
    }

    private static func questionMetadataDicts(from root: [String: Any]) -> (qInfo: [String: Any], dicts: [[String: Any]]) {
        let qParent = root.dict("question")
        let qInfo = root.dict("questionInfo") ?? qParent?.dict("questionInfo") ?? qParent ?? root
        return (qInfo, [qInfo, qParent, root].compactMap { $0 })
    }

    private static func extractWritingCacheContext(envelope: Envelope) -> WritingCacheContext {
        var titleMeta: WritingTitleFields = (nil, nil, nil), titleSerialNumber: String?
        var foundPrompt: (stem: String, images: [String], meta: WritingTitleFields)?
        func titleFields(in dicts: [[String: Any]]) -> WritingTitleFields {
            (firstNonEmptyString(in: dicts, keys: ["ieltsName"]), firstNonEmptyString(in: dicts, keys: ["ieltsTreeName"]), firstNonEmptyString(in: dicts, keys: ["questionName"]))
        }
        func preferNonCoarse(_ current: inout String?, candidate: String?) {
            guard let candidate, !candidate.isEmpty else { return }
            if current.map({ isCoarseBookOnlyTitle($0) && !isCoarseBookOnlyTitle(candidate) }) ?? true { current = candidate }
        }
        func absorbTitle(_ root: [String: Any]) {
            let dicts = questionMetadataDicts(from: root).dicts, fields = titleFields(in: dicts)
            preferNonCoarse(&titleMeta.ielts, candidate: fields.ielts); titleMeta.tree = titleMeta.tree ?? fields.tree
            preferNonCoarse(&titleMeta.qName, candidate: fields.qName)
            titleSerialNumber = titleSerialNumber ?? firstNonEmptyString(in: dicts, keys: ["serialNumber", "questionCode"])
        }
        func tryExtractPrompt(_ root: [String: Any]) {
            guard foundPrompt == nil else { return }
            let (qInfo, dicts) = questionMetadataDicts(from: root)
            guard let stem = qInfo.str("stem") ?? qInfo.dict("question")?.str("stem"), !stem.webTrimmed.isEmpty else { return }
            foundPrompt = (stem, extractContentImageURLs(from: stem, baseURL: envelope.sourceUrl), titleFields(in: dicts))
        }
        func absorbAndExtract(_ root: [String: Any]) { absorbTitle(root); tryExtractPrompt(root) }

        let nextQ = envelope.dom.dict("next_data_question")
        for entry in envelope.orderedCache {
            let lower = entry.lowerURL, isQ = isQuestionDataEndpoint(lower)
            let isNote = isWritingNoteEndpoint(lower) || lower.contains("getteachermodelessay"), isNext = lower.contains("/_next/data/")
            guard isQ || isNote || isNext || lower.contains("getieltstreename") else { continue }
            if titleSerialNumber == nil {
                let entitySerial = (!entry.entityId.isEmpty && (entry.entityId.contains("ielts") || entry.entityId.contains("_"))) ? entry.entityId : nil
                titleSerialNumber = entry.query(["questionCode", "serialNumber"]) ?? entitySerial
            }
            guard let body = entry.bodyDict else { continue }
            if isQ { absorbAndExtract(unwrapDataObject(body)) }
            else if isNote {
                if let list = extractWritingNoteRecords(from: body), !list.isEmpty { absorbTitle(selectBestWritingNoteRecord(from: list, envelope: envelope)) }
                absorbTitle(unwrapDataObject(body))
            } else if isNext, let pageProps = body.dict("pageProps") { absorbAndExtract(pageProps) }
        }
        if let nextQ {
            absorbTitle(nextQ)
            tryExtractPrompt(nextQ)
        }
        return (foundPrompt?.stem, foundPrompt?.images ?? [], foundPrompt?.meta ?? (nil, nil, nil), titleMeta, titleSerialNumber)
    }

    private static func isMockMultiPartURL(_ url: String) -> Bool {
        ["/mock", "/newmock", "/paper", "/analysis/"].contains { url.lowercased().contains($0) }
    }

    private static func inferredEntrySkill(for dict: [String: Any], entryUrl: String) -> Skill? {
        let meta = ["questionType", "category", "serialNumber", "questionCode"]
            .compactMap { dict.str($0) }.joined(separator: " ").lowercased()
        let hasL = meta.contains("listen") || meta.contains("_tl_")
        let hasR = meta.contains("read") || meta.contains("_yd_")
        if hasL != hasR { return hasL ? .listening : .reading }
        let lowerUrl = entryUrl.lowercased()
        let urlL = lowerUrl.contains("_tl_") || lowerUrl.contains("/listen")
        let urlR = lowerUrl.contains("_yd_") || lowerUrl.contains("/read")
        return urlL != urlR ? (urlL ? .listening : .reading) : nil
    }

    private static func inferPartNumberForQuestionRoot(_ dict: [String: Any], entryUrl: String, skillHint: String) -> Int? {
        if let explicit = dict.firstInt(["part", "section", "passage"]), (1...4).contains(explicit) { return explicit }
        let meta = ["category", "questionType", "serialNumber"].compactMap { dict.str($0) }.joined(separator: " ").lowercased()
        let isReading = skillHint == "reading" || meta.contains("read") || meta.contains("_yd_")
        func inferFrom(_ d: [String: Any], allowClamp: Bool) -> Int? {
            if isReading {
                return inferSingleSectionPart(from: d, skill: .reading)
                    ?? (allowClamp ? inferSingleSectionPart(from: d, skill: .listening).flatMap { (1...3).contains($0) ? $0 : nil } : nil)
            }
            return inferSingleSectionPart(from: d, skill: .listening) ?? inferSingleSectionPart(from: d, skill: .reading)
        }
        if let p = inferFrom(dict, allowClamp: true) { return p }
        if let qCode = queryValue(in: entryUrl, keys: ["questionCode"])?.lowercased(),
           let p = inferFrom(["serialNumber": qCode], allowClamp: false) { return p }
        guard let firstNum = dict.dictArray("questionIndex")?.first.flatMap({ $0.str("displayName").flatMap(firstInt(in:)) }),
              firstNum > 0 else { return nil }
        if isReading { return resolvePart(explicit: nil, qNum: firstNum, skill: .reading) }
        return (skillHint == "listening" || meta.contains("listen")) ? resolvePart(explicit: nil, qNum: firstNum, skill: .listening) : nil
    }

    private static func questionRootPartKey(_ dict: [String: Any], entryUrl: String, partNum: Int?) -> String {
        if let partNum { return "part:\(partNum)" }
        let rawCode = dict.firstStr(["serialNumber", "questionCode"]) ?? queryValue(in: entryUrl, keys: ["questionCode"]) ?? ""
        let code = rawCode.webLowerTrimmed
        if !code.isEmpty { return "code:\(code)" }
        let idVal = (dict.firstStr(["id", "questionId"]) ?? "").webLowerTrimmed
        return idVal.isEmpty ? "url:\(entryUrl.lowercased())" : "id:\(idVal)"
    }

    private static func replacingDirectKoolearnChildren(in partDict: [String: Any], with children: [[String: Any]]) -> [String: Any] {
        var copy = partDict
        if var q = copy.dict("question"), q["children"] is [[String: Any]] {
            q["children"] = children
            copy["question"] = q
        } else if var qInfo = copy.dict("questionInfo"), var q = qInfo.dict("question"), q["children"] is [[String: Any]] {
            q["children"] = children
            qInfo["question"] = q
            copy["questionInfo"] = qInfo
        } else if var qInfo = copy.dict("questionInfo"), qInfo["children"] is [[String: Any]] {
            qInfo["children"] = children
            copy["questionInfo"] = qInfo
        } else {
            let key = (copy["children"] is [[String: Any]] || !(copy["questionList"] is [[String: Any]])) ? "children" : "questionList"
            copy[key] = children
        }
        return copy
    }

    private static func isCrossNamespaceEntityPair(_ a: String, _ b: String) -> Bool {
        guard !a.isEmpty, !b.isEmpty else { return false }
        return (a.allSatisfy(\.isNumber) != b.allSatisfy(\.isNumber))
            && (a.contains("ielts") || a.contains("_") || b.contains("ielts") || b.contains("_"))
    }

    private static func isEntryCompatibleForObjective(_ entry: CacheEntry, envelope: Envelope, isMockMultiPart: Bool) -> Bool {
        if passageKeysConflict(envelope.routePassageKey, entry.requestPassageKey, allowDifferentEntityWhenMock: isMockMultiPart) {
            return false
        }
        if passageKeysConflict(envelope.routePassageKey, entry.passageKey, allowDifferentEntityWhenMock: isMockMultiPart) {
            return false
        }
        let hasRouteResult = !envelope.routeResultId.isEmpty || !envelope.routeResultId2.isEmpty
        if hasRouteResult && !entry.resultId.isEmpty {
            let matches = (!envelope.routeResultId.isEmpty && entry.resultId == envelope.routeResultId)
                || (!envelope.routeResultId2.isEmpty && entry.resultId == envelope.routeResultId2)
            if !matches { return false }
        }
        let entryEntityMatchesResult = (!envelope.routeResultId.isEmpty && entry.entityId == envelope.routeResultId)
            || (!envelope.routeResultId2.isEmpty && entry.entityId == envelope.routeResultId2)
        if !isMockMultiPart && !envelope.routeEntityId.isEmpty && !entry.entityId.isEmpty
            && entry.entityId != envelope.routeEntityId
            && !entryEntityMatchesResult
            && !isCrossNamespaceEntityPair(envelope.routeEntityId, entry.entityId)
        {
            return false
        }
        return true
    }

    private static func extractObjectiveCanonicalTestKey(from dict: [String: Any], entryUrl: String, skill: Skill?) -> String {
        let dicts = [dict, dict.dict("questionInfo"), dict.dict("question")].compactMap { $0 }
        let ielts = firstNonEmptyString(in: dicts, keys: ["ieltsName", "paperName", "paper_name", "labelName"])
        let qName = firstNonEmptyString(in: dicts, keys: ["questionName", "title"])
        let serial = firstNonEmptyString(in: dicts, keys: ["serialNumber", "questionCode"]) ?? queryValue(in: entryUrl, keys: ["questionCode"])
        let candidates: [String?] = [combineNameParts(ielts, qName), ielts, qName, serial]
        for raw in candidates {
            guard let cleaned = cleanTestNameCandidate(raw), !cleaned.isEmpty else { continue }
            let key = CanonicalTestIdentity.parseTestHeader(from: cleaned, skill: skill).canonicalTestKey
            if !key.isEmpty { return key }
        }
        return ""
    }

    private static func resolveKoolearnQuestionRoot(
        envelope: Envelope, expectedResultKeys: Set<String> = []
    ) -> (root: [String: Any]?, sourceUrl: String, parseSource: String) {
        let ordered = envelope.orderedCache
        let isMockMultiPart = isMockMultiPartURL(envelope.sourceUrl) || envelope.identityHints.isMock
        let routeSkill = Skill(rawValue: envelope.skillHint)
        let expectedTestKeyHint: String = {
            let titles: [String?] = [
                findMockReportTestName(in: ordered), findTreeTestName(in: ordered),
                envelope.dom.str("title"), cleanPageTitle(envelope.pageTitle),
            ] + envelope.identityHints.titleCandidates.map(Optional.some)
            for raw in titles {
                guard let cleaned = cleanTestNameCandidate(raw), !cleaned.isEmpty else { continue }
                let key = CanonicalTestIdentity.parseTestHeader(from: cleaned, skill: routeSkill).canonicalTestKey
                if !key.isEmpty { return key }
            }
            return ""
        }()
        typealias Candidate = (
            dict: [String: Any], sourceUrl: String, partKey: String, partNum: Int?,
            entryIndex: Int, orderIndex: Int, childCount: Int,
            matchedResultKeyCount: Int, matchesRoute: Bool, canonicalTestKey: String
        )
        var collected: [Candidate] = []
        var singleEntryRoots: [Int: (root: [String: Any], sourceUrl: String)] = [:]
        var firstSingleMatch: (root: [String: Any], sourceUrl: String)?
        var conflictingSerialFiltered = 0, skillMismatchFiltered = 0, routeConflictFiltered = 0, testMismatchFiltered = 0
        func addDiag(_ code: String, _ msg: String, _ details: [String: String]) {
            envelope.diagnostics.add(code: code, severity: "info", message: msg, details: details)
        }
        let childMatchKeyFields = ["serialNumber", "childQuestionCode", "questionCode", "questionId", "childQuestionId", "groupId", "id"]
        func childKey(_ child: [String: Any]) -> String? {
            let qi = child.dict("questionInfo") ?? child
            return childMatchKeyFields.firstMapped { (qi.nonEmpty($0) ?? child.nonEmpty($0))?.lowercased() }
        }
        func countMatchedResultKeys(in children: [[String: Any]]) -> Int {
            guard !expectedResultKeys.isEmpty else { return 0 }
            var matched = 0
            for child in children {
                let qi = child.dict("questionInfo") ?? child
                let hits = childMatchKeyFields.contains { f in
                    if let k = (qi.nonEmpty(f) ?? child.nonEmpty(f))?.lowercased(), expectedResultKeys.contains(k) { return true }
                    return false
                }
                if hits { matched += 1 }
            }
            return matched
        }
        func entryMatchesRoute(_ entry: CacheEntry) -> Bool {
            (!envelope.routeResultId.isEmpty && (entry.resultId == envelope.routeResultId || entry.entityId == envelope.routeResultId))
                || (!envelope.routeResultId2.isEmpty && (entry.resultId == envelope.routeResultId2 || entry.entityId == envelope.routeResultId2))
                || (!envelope.routeEntityId.isEmpty && entry.entityId == envelope.routeEntityId)
                || (!envelope.routePassageKey.isEmpty && (entry.passageKey == envelope.routePassageKey || entry.requestPassageKey == envelope.routePassageKey))
        }
        func scoredSubCount(_ children: [[String: Any]]) -> Int {
            children.reduce(0) { sum, child in
                let qi = child.dict("questionInfo") ?? child
                return sum + extractAnswerValues((qi.dict("question") ?? qi).dict("validation")?.dict("valid_response")?["value"]).count
            }
        }
        func skillMismatches(_ dict: [String: Any], url: String) -> Bool {
            guard envelope.skillHint == "listening" || envelope.skillHint == "reading",
                  let entrySkill = inferredEntrySkill(for: dict, entryUrl: url) else { return false }
            return entrySkill.rawValue != envelope.skillHint
        }
        func appendParts(_ partObjs: [[String: Any]], entry: CacheEntry, entryIdx: Int, filterSkill: Bool) -> Bool {
            var anyValid = false
            let routeHit = entryMatchesRoute(entry)
            for (partIdx, partObj) in partObjs.enumerated() {
                let children = extractKoolearnChildren(from: partObj)
                guard !children.isEmpty else { continue }
                if filterSkill && skillMismatches(partObj, url: entry.url) { skillMismatchFiltered += 1; continue }
                let candTestKey = extractObjectiveCanonicalTestKey(from: partObj, entryUrl: entry.url, skill: routeSkill)
                if !expectedTestKeyHint.isEmpty && !candTestKey.isEmpty && candTestKey != expectedTestKeyHint {
                    testMismatchFiltered += 1
                    continue
                }
                anyValid = true
                let pNum = inferPartNumberForQuestionRoot(partObj, entryUrl: entry.url, skillHint: envelope.skillHint) ?? min(max(partIdx + 1, 1), 4)
                let matchedKeys = countMatchedResultKeys(in: children)
                collected.append((
                    partObj, entry.url, "part:\(pNum)", pNum, entryIdx, entryIdx * 100 + partIdx,
                    children.count, matchedKeys, routeHit, candTestKey
                ))
            }
            return anyValid
        }

        for (entryIdx, entry) in ordered.enumerated() {
            guard isQuestionDataEndpoint(entry.lowerURL), let body = entry.bodyDict else { continue }
            guard isEntryCompatibleForObjective(entry, envelope: envelope, isMockMultiPart: isMockMultiPart) else {
                routeConflictFiltered += 1
                continue
            }
            if !isMockMultiPart && !envelope.routeSerialNumber.isEmpty {
                let uCheck = unwrapDataObject(body), qCheck = uCheck.dict("questionInfo") ?? uCheck
                let entryCode = (qCheck.firstStr(["serialNumber", "questionCode"]) ?? entry.query(["questionCode"]) ?? "").webLowerTrimmed
                if !entryCode.isEmpty && entryCode != envelope.routeSerialNumber { conflictingSerialFiltered += 1; continue }
            }
            if let dataArr = body.dictArray("data"), !dataArr.isEmpty {
                let wrapped: [String: Any] = ["parts": dataArr]
                if !extractKoolearnChildrenWithParts(from: wrapped).isEmpty {
                    if appendParts(dataArr, entry: entry, entryIdx: entryIdx, filterSkill: true) {
                        singleEntryRoots[entryIdx] = (wrapped, entry.url)
                        if firstSingleMatch == nil { firstSingleMatch = (wrapped, entry.url) }
                    }
                }
                continue
            }
            let unwrapped = unwrapDataObject(body)
            let candidateRoot: [String: Any]? = unwrapped.dict("questionInfo").flatMap { extractKoolearnChildrenWithParts(from: $0).isEmpty ? nil : $0 }
                ?? (extractKoolearnChildrenWithParts(from: unwrapped).isEmpty ? nil : unwrapped)
            guard let rootDict = candidateRoot else { continue }
            if skillMismatches(rootDict, url: entry.url) { skillMismatchFiltered += 1; continue }
            let rootTestKey = extractObjectiveCanonicalTestKey(from: rootDict, entryUrl: entry.url, skill: routeSkill)
            if !expectedTestKeyHint.isEmpty && !rootTestKey.isEmpty && rootTestKey != expectedTestKeyHint {
                testMismatchFiltered += 1
                continue
            }
            singleEntryRoots[entryIdx] = (rootDict, entry.url)
            if firstSingleMatch == nil { firstSingleMatch = (rootDict, entry.url) }
            if ["parts", "sectionList", "materials"].contains(where: { key in
                rootDict.dictArray(key).map { $0.count >= 2 && appendParts($0, entry: entry, entryIdx: entryIdx, filterSkill: false) } ?? false
            }) { continue }
            let directChildren = extractKoolearnChildren(from: rootDict)
            let effectiveChildren = directChildren.isEmpty ? extractKoolearnChildrenWithParts(from: rootDict).map(\.child) : directChildren
            let pNum = inferPartNumberForQuestionRoot(rootDict, entryUrl: entry.url, skillHint: envelope.skillHint)
            let matchedKeys = countMatchedResultKeys(in: effectiveChildren)
            collected.append((
                rootDict, entry.url, questionRootPartKey(rootDict, entryUrl: entry.url, partNum: pNum),
                pNum, entryIdx, entryIdx * 100, effectiveChildren.count, matchedKeys, entryMatchesRoute(entry), rootTestKey
            ))
        }
        if conflictingSerialFiltered > 0 { addDiag("filtered_conflicting_serial_question", "Filtered \(conflictingSerialFiltered) question endpoint(s) with conflicting serial number.", ["filtered_count": "\(conflictingSerialFiltered)", "route_serial": envelope.routeSerialNumber]) }
        if skillMismatchFiltered > 0 { addDiag("filtered_skill_mismatch_question", "Filtered \(skillMismatchFiltered) question root/part(s) whose skill conflicted with route skill_hint.", ["filtered_count": "\(skillMismatchFiltered)", "skill_hint": envelope.skillHint]) }
        if routeConflictFiltered > 0 { addDiag("filtered_route_conflict_question", "Filtered \(routeConflictFiltered) question endpoint(s) whose route/entity/result conflicted with current route.", ["filtered_count": "\(routeConflictFiltered)"]) }
        if testMismatchFiltered > 0 { addDiag("filtered_test_mismatch_question", "Filtered \(testMismatchFiltered) question root/part(s) whose canonical test conflicted with current route.", ["filtered_count": "\(testMismatchFiltered)", "expected_test_key": expectedTestKeyHint]) }

        func isBetterCandidate(_ lhs: Candidate, than rhs: Candidate) -> Bool {
            if lhs.matchedResultKeyCount != rhs.matchedResultKeyCount { return lhs.matchedResultKeyCount > rhs.matchedResultKeyCount }
            if lhs.matchesRoute != rhs.matchesRoute { return lhs.matchesRoute }
            if lhs.childCount != rhs.childCount { return lhs.childCount > rhs.childCount }
            return lhs.entryIndex < rhs.entryIndex
        }

        var bestByPartKey: [String: Candidate] = [:]
        for cand in collected {
            if let prev = bestByPartKey[cand.partKey] {
                if isBetterCandidate(cand, than: prev) { bestByPartKey[cand.partKey] = cand }
            } else {
                bestByPartKey[cand.partKey] = cand
            }
        }

        if bestByPartKey.count > 1 {
            let hasMatchedKeys = !expectedResultKeys.isEmpty && bestByPartKey.values.contains(where: { $0.matchedResultKeyCount > 0 })
            if hasMatchedKeys {
                if !isMockMultiPart {
                    bestByPartKey = bestByPartKey.filter { $0.value.matchedResultKeyCount > 0 }
                } else {
                    let matchedSorted = bestByPartKey.values.filter { $0.matchedResultKeyCount > 0 }.sorted(by: isBetterCandidate)
                    let dominantKey = matchedSorted.first(where: { !$0.canonicalTestKey.isEmpty })?.canonicalTestKey ?? ""
                    bestByPartKey = bestByPartKey.filter { _, cand in
                        if !dominantKey.isEmpty && !cand.canonicalTestKey.isEmpty && cand.canonicalTestKey != dominantKey {
                            return false
                        }
                        if cand.matchedResultKeyCount == 0 && !cand.matchesRoute && (dominantKey.isEmpty || cand.canonicalTestKey != dominantKey) {
                            return false
                        }
                        return true
                    }
                }
            } else if let anchor = bestByPartKey.values.sorted(by: isBetterCandidate).first, !anchor.canonicalTestKey.isEmpty {
                bestByPartKey = bestByPartKey.filter { _, cand in
                    cand.canonicalTestKey.isEmpty || cand.canonicalTestKey == anchor.canonicalTestKey
                }
            }
        }

        if bestByPartKey.count > 1 && Set(bestByPartKey.values.map(\.entryIndex)).count > 1 {
            let sortedCandidates = bestByPartKey.values.sorted { lhs, rhs in
                if let a = lhs.partNum, let b = rhs.partNum { return a != b ? a < b : lhs.orderIndex > rhs.orderIndex }
                return (lhs.partNum != nil || rhs.partNum != nil) ? (lhs.partNum != nil) : (lhs.orderIndex > rhs.orderIndex)
            }
            var seenChildKeys = Set<String>(), mergedParts: [[String: Any]] = [], anyHasIndex = false, dedupedChildCount = 0
            var perPartIndices: [(partNum: Int?, subCount: Int, indices: [[String: Any]])] = []
            var mergedQT: String?, mergedCat: String?, mergedIeltsName: String?

            for cand in sortedCandidates {
                let rawChildren = extractKoolearnChildren(from: cand.dict)
                let uniqueChildren = rawChildren.filter { childKey($0).map { seenChildKeys.insert($0).inserted } ?? true }
                dedupedChildCount += (rawChildren.count - uniqueChildren.count)
                guard !uniqueChildren.isEmpty else { continue }
                var partCopy = replacingDirectKoolearnChildren(in: cand.dict, with: uniqueChildren)
                if let pNum = cand.partNum { partCopy["part"] = pNum }
                mergedParts.append(partCopy)
                mergedQT = mergedQT ?? cand.dict.str("questionType"); mergedCat = mergedCat ?? cand.dict.str("category")
                if mergedIeltsName == nil, let raw = cand.dict.str("ieltsName") {
                    let s = cleanWhitespace(regexReplace(trailingPartSuffixRegex, in: cleanWhitespace(raw), with: ""))
                    if !s.isEmpty { mergedIeltsName = s }
                }
                let keptSub = scoredSubCount(uniqueChildren), origSub = scoredSubCount(rawChildren), rawQIndex = cand.dict.dictArray("questionIndex") ?? []
                let keptIndices = (keptSub == origSub && rawQIndex.count >= keptSub && keptSub > 0) ? Array(rawQIndex.prefix(keptSub)) : []
                if !keptIndices.isEmpty { anyHasIndex = true }
                perPartIndices.append((cand.partNum, keptSub, keptIndices))
            }
            if dedupedChildCount > 0 { addDiag("deduped_multipart_children", "Filtered \(dedupedChildCount) duplicate child question(s) while merging multi-part question roots.", ["dropped_count": "\(dedupedChildCount)", "merged_parts": "\(mergedParts.count)"]) }
            if mergedParts.count >= 2 {
                var mergedRoot: [String: Any] = ["parts": mergedParts]
                mergedRoot["questionType"] = mergedQT; mergedRoot["category"] = mergedCat; mergedRoot["ieltsName"] = mergedIeltsName
                if anyHasIndex {
                    var combinedIndices: [[String: Any]] = [], nextFallbackNum = 1
                    let isReading = envelope.skillHint == "reading" || (mergedCat?.lowercased().contains("read") == true) || (mergedQT?.lowercased().contains("read") == true)
                    for item in perPartIndices {
                        if !item.indices.isEmpty {
                            combinedIndices.append(contentsOf: item.indices)
                            let lastNum = item.indices.last.flatMap { $0.str("displayName").flatMap(firstInt(in:)) }
                            nextFallbackNum = lastNum.map { max(nextFallbackNum, $0 + 1) } ?? (nextFallbackNum + item.subCount)
                        } else if item.subCount > 0 {
                            let partStart = item.partNum.map { max(nextFallbackNum, isReading ? ($0 == 1 ? 1 : ($0 == 2 ? 14 : 27)) : (($0 - 1) * 10 + 1)) } ?? nextFallbackNum
                            combinedIndices.append(contentsOf: (0..<item.subCount).map { ["displayName": "\(partStart + $0)"] })
                            nextFallbackNum = partStart + item.subCount
                        }
                    }
                    if !combinedIndices.isEmpty { mergedRoot["questionIndex"] = combinedIndices }
                }
                return (mergedRoot, sortedCandidates[0].sourceUrl, "api_split")
            }
        }
        if let bestSingle = bestByPartKey.values.sorted(by: isBetterCandidate).first {
            if let entryRoot = singleEntryRoots[bestSingle.entryIndex],
               Set(bestByPartKey.values.map(\.entryIndex)).count == 1
            {
                return (entryRoot.root, entryRoot.sourceUrl, "api_split")
            }
            return (bestSingle.dict, bestSingle.sourceUrl, "api_split")
        }
        if let firstSingleMatch { return (firstSingleMatch.root, firstSingleMatch.sourceUrl, "api_split") }
        for entry in ordered where entry.lowerURL.contains("/_next/data/") {
            guard let pp = entry.bodyDict?.dict("pageProps") else { continue }
            if let q = ["question", "questionInfo"].firstMapped({ pp.dict($0).flatMap { extractKoolearnChildrenWithParts(from: $0).isEmpty ? nil : $0 } }) {
                return (q, entry.url, "ssr_next_data")
            }
        }
        if let nextQ = envelope.dom.dict("next_data_question"), !extractKoolearnChildrenWithParts(from: nextQ).isEmpty {
            return (nextQ, envelope.sourceUrl, "ssr_next_data")
        }
        return (nil, "", "snapshot_fallback")
    }

    private static func extractQuestionOptions(from rawOptions: Any?) -> [QuestionOption] {
        guard let options = rawOptions as? [[String: Any]] else { return [] }
        var seen = Set<String>()
        return options.compactMap { opt in
            let rawKey = (opt.firstStr(["value", "key", "option"]) ?? "").webTrimmed
            let rawText = stripHTML(opt.firstStr(["label", "text", "content"]) ?? "")
            guard !rawKey.isEmpty, !rawText.isEmpty else { return nil }
            let key = (rawKey.count == 1 && rawKey.first?.isLetter == true) ? rawKey.uppercased() : rawKey
            guard seen.insert(key).inserted else { return nil }
            return QuestionOption(key: key, text: stripRedundantOptionKeyPrefix(rawText, key: key))
        }
    }

    private static func stripRedundantOptionKeyPrefix(_ text: String, key: String) -> String {
        guard text.lowercased().hasPrefix(key.lowercased()), text.count > key.count else { return text }
        let afterKey = text.index(text.startIndex, offsetBy: key.count)
        let first = text[afterKey]
        var restStart = afterKey
        if [".", ")", ":", "："].contains(first) { restStart = text.index(after: afterKey) }
        else if !first.isWhitespace { return text }
        while restStart < text.endIndex && text[restStart].isWhitespace { restStart = text.index(after: restStart) }
        guard restStart < text.endIndex else { return text }
        let remainder = cleanWhitespace(String(text[restStart...]))
        return remainder.isEmpty ? text : remainder
    }

    private static func extractOptionLabelMap(from rawOptions: Any?) -> [String: String] {
        guard let options = rawOptions as? [[String: Any]] else { return [:] }
        var map: [String: String] = [:]
        for opt in options {
            let val = opt.trimmed("value")
            let label = opt.trimmed("label")
            if !val.isEmpty, !label.isEmpty { map[val.uppercased()] = stripHTML(label) }
        }
        return map
    }

    private static func isTFNGOrYNNGOptionMap(_ map: [String: String]) -> Bool {
        guard map.count == 3 else { return false }
        let labels = Set(map.values.map { $0.webTrimmed.uppercased() })
        return labels == ["TRUE", "FALSE", "NOT GIVEN"] || labels == ["YES", "NO", "NOT GIVEN"]
    }

    private static func mapOptionValueToLabel(_ raw: String, using map: [String: String]) -> String {
        let t = raw.webTrimmed
        guard !t.isEmpty else { return "" }
        if let mapped = map[t.uppercased()], !mapped.isEmpty { return mapped }
        return t
    }

    private static func inferSingleSectionPart(from questionRoot: [String: Any], skill: Skill) -> Int? {
        let text = ["questionName", "ieltsName", "serialNumber"].compactMap { questionRoot.str($0) }.joined(separator: " ").lowercased()
        guard !text.isEmpty,
              let parsed = firstCapturedGroup(from: skill == .reading ? readingPartRegex : listeningPartRegex, in: text).flatMap(Int.init),
              (1...(skill == .reading ? 3 : 4)).contains(parsed) else { return nil }
        return parsed
    }

    private static func combineNameParts(_ first: String?, _ second: String?) -> String? {
        switch (cleanTestNameCandidate(first), cleanTestNameCandidate(second)) {
        case let (lhs?, rhs?):
            if lhs.lowercased().contains(rhs.lowercased()) { return lhs }
            if rhs.lowercased().contains(lhs.lowercased()) { return rhs }
            return cleanWhitespace("\(lhs) \(rhs)")
        case let (lhs?, nil): return lhs
        case let (nil, rhs?): return rhs
        case (nil, nil): return nil
        }
    }

    private static func cleanTestNameCandidate(_ raw: String?) -> String? {
        guard let raw else { return nil }
        var cleaned = cleanWhitespace(raw)
        let lower = cleaned.lowercased()
        guard !cleaned.isEmpty, !lower.contains("出国留学英语考试培训"), !lower.contains("gre_gmat_sat_act") else { return nil }
        for marker in ["「新东方", "答案及解析", "_雅思", "_新东方", "- 新东方", " - 新东方"] {
            if let range = cleaned.range(of: marker) { cleaned = String(cleaned[..<range.lowerBound]) }
        }
        cleaned = cleanWhitespace(cleaned)
        guard !cleaned.isEmpty else { return nil }
        cleaned = cleanWhitespace(regexReplace(writingCodeNormalizeRegex, in: cleaned, with: "剑$1 Test $2 Task $3"))
        cleaned = cleanWhitespace(regexReplace(writingTestCodeOnlyRegex, in: cleaned, with: "剑$1 Test $2"))
        cleaned = cleanWhitespace(regexReplace(duplicateLeadingWritingTaskRegex, in: cleaned, with: "$2"))
        return cleaned.isEmpty ? nil : cleaned
    }

    private static func isCoarseBookOnlyTitle(_ raw: String) -> Bool {
        let t = cleanWhitespace(raw)
        return t.isEmpty || (!regexMatches(specificSectionTokenRegex, in: t) && regexMatches(coarseBookOnlyRegex, in: t))
    }

    private static func extractResultGroupArray(from body: [String: Any]) -> [[String: Any]] {
        let keys = ["testResultProcessVos", "userResultList", "list", "results", "resultList", "childResults", "items"]
        if let arr = body.dictArray("data") { return arr }
        let data = body.dict("data")
        let containers = [
            data, data?.dict("testResultInfo"), data?.dict("resultInfo"), data?.dict("result"), data?.dict("report"), body,
        ].compactMap { $0 }
        return containers.firstMapped { $0.firstDictArray(keys) } ?? []
    }

    private static func extractKoolearnChildren(from root: [String: Any]) -> [[String: Any]] {
        root.dict("question")?.dictArray("children")
            ?? root.dict("questionInfo").flatMap { $0.dict("question")?.dictArray("children") ?? $0.dictArray("children") }
            ?? root.firstDictArray(["children", "questionList"]) ?? []
    }

    private static func extractKoolearnChildrenWithParts(from root: [String: Any]) -> [(child: [String: Any], partHint: Int?)] {
        typealias PartChild = (child: [String: Any], partHint: Int?)
        func flattenParts(_ containers: [[String: Any]], keepLeaves: Bool = false) -> [PartChild]? {
            var out: [PartChild] = []
            var sawNested = false
            for (idx, item) in containers.enumerated() {
                let inner = extractKoolearnChildren(from: item)
                if !inner.isEmpty {
                    sawNested = true
                    let pNum = resolvePartNumber(from: item, fallbackIndex: idx + 1)
                    out.append(contentsOf: inner.map { ($0, pNum) })
                } else if keepLeaves { out.append((item, nil)) }
            }
            return sawNested ? out : nil
        }
        if let nested = ["parts", "sectionList", "materials", "questionList"]
            .firstMapped({ root.dictArray($0).flatMap { $0.isEmpty ? nil : flattenParts($0) } }) { return nested }
        let direct = extractKoolearnChildren(from: root)
        return direct.isEmpty ? [] : (flattenParts(direct, keepLeaves: true) ?? direct.map { ($0, nil) })
    }

    private static func resolvePartNumber(from obj: [String: Any], fallbackIndex: Int) -> Int {
        if let explicit = obj.firstInt(["part", "section", "passage"]), (1...4).contains(explicit) { return explicit }
        return inferSingleSectionPart(from: obj, skill: .reading)
            ?? inferSingleSectionPart(from: obj, skill: .listening)
            ?? min(max(fallbackIndex, 1), 4)
    }

    private struct PartMaterialSeed {
        var title = ""
        var audioUrl = ""
        var contentBlocks: [ContentBlock] = []
        var explicitGroups: [QuestionGroup] = []
        var hasMaterial: Bool { !contentBlocks.isEmpty || !audioUrl.isEmpty || !title.isEmpty }

        mutating func mergeMissing(from other: PartMaterialSeed) {
            if title.isEmpty && !other.title.isEmpty { title = other.title }
            if contentBlocks.isEmpty && !other.contentBlocks.isEmpty { contentBlocks = other.contentBlocks }
            if audioUrl.isEmpty && !other.audioUrl.isEmpty { audioUrl = other.audioUrl }
            if explicitGroups.isEmpty && !other.explicitGroups.isEmpty { explicitGroups = other.explicitGroups }
        }
    }

    private static func upsertSeed(
        _ seed: PartMaterialSeed, for part: Int, into seeds: inout [Int: PartMaterialSeed], requireContent: Bool = false
    ) {
        if requireContent && !seed.hasMaterial { return }
        if seeds[part] != nil { seeds[part]?.mergeMissing(from: seed) } else { seeds[part] = seed }
    }

    private static func extractPartMaterialSeeds(
        from root: [String: Any], skill: Skill, defaultPart: Int, fallbackRoot: [String: Any]?,
        baseURL: String? = nil, diagnostics: ParseDiagnosticCollector? = nil
    ) -> [Int: PartMaterialSeed] {
        var seeds: [Int: PartMaterialSeed] = [:]
        func absorb(_ list: [[String: Any]]) {
            for (idx, item) in list.enumerated() {
                upsertSeed(buildPartMaterialSeed(from: item, skill: skill, baseURL: baseURL, diagnostics: diagnostics), for: resolvePartNumber(from: item, fallbackIndex: idx + 1), into: &seeds)
            }
        }
        if let rawMaterials = root.dictArray("materials"), !rawMaterials.isEmpty { absorb(rawMaterials) }
        for key in ["parts", "sectionList", "questionList"] {
            guard let partObjs = root.dictArray(key), !partObjs.isEmpty,
                  partObjs.contains(where: { o in o["lyric"] != nil || o["audioUrl"] != nil || o["audio_url"] != nil || o["audioInfo"] != nil || o["material"] != nil || o.dict("question")?["stem"] != nil || !extractKoolearnChildren(from: o).isEmpty }) else { continue }
            absorb(partObjs)
        }
        let clampedDefaultPart = min(max(defaultPart, 1), skill == .listening ? 4 : 3)
        if seeds.isEmpty {
            let rawLyricArr = extractRawLyricArray(from: root)
            let partitionedParts = Set(rawLyricArr.compactMap { $0.firstInt(["part", "section"]) }.filter { (1...4).contains($0) })
            if partitionedParts.count > 1 {
                for part in partitionedParts.sorted() {
                    let partLines = rawLyricArr.filter { $0.firstInt(["part", "section"]) == part }
                    var synthetic: [String: Any] = ["lyric": partLines]
                    if let firstAudio = partLines.compactMap({ $0.firstStr(["audioUrl", "audio_url"]) }).first { synthetic["audioUrl"] = firstAudio }
                    seeds[part] = buildPartMaterialSeed(from: synthetic, skill: skill, baseURL: baseURL, diagnostics: diagnostics)
                }
            } else { upsertSeed(buildPartMaterialSeed(from: root, skill: skill, baseURL: baseURL, diagnostics: diagnostics), for: clampedDefaultPart, into: &seeds, requireContent: true) }
        }
        if let fallbackRoot { upsertSeed(buildPartMaterialSeed(from: fallbackRoot, skill: skill, baseURL: baseURL, diagnostics: diagnostics), for: clampedDefaultPart, into: &seeds, requireContent: true) }
        return seeds
    }

    private static func mergeAdditionalCachedPartMaterials(
        into seeds: inout [Int: PartMaterialSeed], envelope: Envelope, skill: Skill,
        expectedTestName: String = "", allowedParts: Set<Int> = []
    ) {
        let isMockMultiPart = isMockMultiPartURL(envelope.sourceUrl) || envelope.identityHints.isMock || allowedParts.count > 1
        let expectedTestKey = expectedTestName.isEmpty
            ? ""
            : CanonicalTestIdentity.parseTestHeader(from: expectedTestName, skill: skill).canonicalTestKey
        func isPartCompatible(_ dict: [String: Any], entry: CacheEntry, targetPart: Int) -> Bool {
            if let inferred = inferredEntrySkill(for: dict, entryUrl: entry.url), inferred != skill { return false }
            if !allowedParts.isEmpty && !allowedParts.contains(targetPart) { return false }
            if !isMockMultiPart && !envelope.routeSerialNumber.isEmpty {
                let entryCode = (dict.firstStr(["serialNumber", "questionCode"]) ?? entry.query(["questionCode"]) ?? "").webLowerTrimmed
                if !entryCode.isEmpty && entryCode != envelope.routeSerialNumber { return false }
            }
            if !expectedTestKey.isEmpty {
                let candKey = extractObjectiveCanonicalTestKey(from: dict, entryUrl: entry.url, skill: skill)
                if !candKey.isEmpty && candKey != expectedTestKey { return false }
            }
            return true
        }
        func addSeed(_ dict: [String: Any], entry: CacheEntry, for part: Int) {
            guard isPartCompatible(dict, entry: entry, targetPart: part) else { return }
            upsertSeed(
                buildPartMaterialSeed(from: dict, skill: skill, baseURL: envelope.sourceUrl, diagnostics: envelope.diagnostics),
                for: part, into: &seeds, requireContent: true
            )
        }
        for entry in envelope.orderedCache.reversed() {
            guard isQuestionDataEndpoint(entry.lowerURL), let body = entry.bodyDict else { continue }
            guard isEntryCompatibleForObjective(entry, envelope: envelope, isMockMultiPart: isMockMultiPart) else { continue }
            if let dataArr = body.dictArray("data") {
                for (idx, partObj) in dataArr.enumerated() {
                    addSeed(partObj, entry: entry, for: resolvePartNumber(from: partObj, fallbackIndex: idx + 1))
                }
            } else {
                let unwrapped = unwrapDataObject(body)
                let cand = unwrapped.dict("questionInfo") ?? unwrapped
                if let inferredPart = inferSingleSectionPart(from: cand, skill: skill) {
                    addSeed(cand, entry: entry, for: inferredPart)
                }
            }
        }
    }

    private static func nestedMaterialContainers(from obj: [String: Any], includeAudioInfo: Bool = false) -> [[String: Any]] {
        var out: [[String: Any]] = [obj]
        func appendSub(_ dict: [String: Any]) {
            if let q = dict.dict("question") {
                out.append(q)
                if includeAudioInfo, let ai = q.dict("audioInfo") { out.append(ai) }
                if let m = q.dict("material") { out.append(m) }
            }
            if includeAudioInfo, let ai = dict.dict("audioInfo") { out.append(ai) }
            if let m = dict.dict("material") { out.append(m) }
        }
        if let qi = obj.dict("questionInfo") {
            out.append(qi)
            appendSub(qi)
        }
        appendSub(obj)
        return out
    }

    private static func materialSubDicts(
        from obj: [String: Any]
    ) -> (qInfo: [String: Any]?, qDict: [String: Any]?, mDict: [String: Any]?) {
        let qInfo = obj.dict("questionInfo")
        return (qInfo, obj.dict("question") ?? qInfo?.dict("question"), obj.dict("material") ?? qInfo?.dict("material"))
    }

    private static func buildPartMaterialSeed(
        from obj: [String: Any], skill: Skill, baseURL: String? = nil, diagnostics: ParseDiagnosticCollector? = nil
    ) -> PartMaterialSeed {
        var seed = PartMaterialSeed()
        let (qInfo, qDict, mDict) = materialSubDicts(from: obj)
        let owners = [obj, qInfo].compactMap { $0 }
        if let rawBlocks = owners.firstMapped({ $0.firstDictArray(["content_blocks", "contentBlocks"]) }), !rawBlocks.isEmpty {
            seed.contentBlocks = decodeExplicitContentBlocks(rawBlocks)
        }
        if let rawGroups = owners.firstMapped({ $0.firstDictArray(["question_groups", "questionGroups"]) }), !rawGroups.isEmpty {
            seed.explicitGroups = decodeExplicitQuestionGroups(rawGroups, diagnostics: diagnostics)
        }
        let metaDicts = [obj, qInfo, mDict, qDict].compactMap { $0 }
        let explicitTitle = cleanWhitespace(firstNonEmptyString(in: metaDicts, keys: ["title"]) ?? "")
        if skill == .reading {
            let reading = seed.contentBlocks.isEmpty
                ? extractReadingContentBlocks(from: obj) : (title: "", blocks: seed.contentBlocks)
            seed.contentBlocks = reading.blocks
            seed.title = explicitTitle.isEmpty ? reading.title : explicitTitle
        } else {
            let listeningBlocks = extractListeningContentBlocks(from: obj)
            if seed.contentBlocks.isEmpty { seed.contentBlocks = listeningBlocks }
            seed.title = explicitTitle
            seed.audioUrl = extractAudioUrl(from: obj, baseURL: baseURL)
        }
        return seed
    }

    private static func decodeExplicitContentBlocks(_ rawBlocks: [[String: Any]]) -> [ContentBlock] {
        rawBlocks.enumerated().compactMap { idx, item in
            let text = cleanWhitespace(item.firstStr(["text", "entext", "content"]) ?? "")
            guard !text.isEmpty else { return nil }
            let id = item.trimmed("id")
            let speaker = (item.firstStr(["speaker", "role"]) ?? "").webTrimmed
            return ContentBlock(
                id: id.isEmpty ? "p\(idx + 1)" : id, label: item.trimmed("label"), text: text,
                speaker: speaker.isEmpty ? nil : speaker,
                startSec: normalizeSingleTimestamp(item.firstVal(["start_sec", "startSec", "startTime"])),
                endSec: normalizeSingleTimestamp(item.firstVal(["end_sec", "endSec", "endTime"]))
            )
        }
    }

    private static func decodeExplicitQuestionGroups(
        _ rawGroups: [[String: Any]], diagnostics: ParseDiagnosticCollector? = nil
    ) -> [QuestionGroup] {
        guard !rawGroups.isEmpty else { return [] }
        func optStrArr(_ raw: Any?) -> [String]? {
            guard let raw, !(raw is NSNull) else { return nil }
            let arr = WebSharedJSON.stringArray(raw)
            return arr.isEmpty ? nil : arr
        }
        func decodeDirect() -> [QuestionGroup]? {
            var out: [QuestionGroup] = []
            out.reserveCapacity(rawGroups.count)
            for dict in rawGroups {
                guard let groupIndex = dict.firstInt(["group_index", "groupIndex"]),
                      let qStart = dict.firstInt(["q_start", "qStart"]),
                      let qEnd = dict.firstInt(["q_end", "qEnd"]),
                      let questionType = dict.firstStr(["question_type", "questionType"]) else { return nil }
                var options: [QuestionOption] = []
                for opt in dict.dictArray("options") ?? [] {
                    guard let k = opt.firstStr(["key", "value"]), let t = opt.firstStr(["text", "label"]) else { return nil }
                    options.append(QuestionOption(key: k, text: t))
                }
                out.append(QuestionGroup(
                    groupIndex: groupIndex, qStart: qStart, qEnd: qEnd, questionType: questionType,
                    instruction: dict.str("instruction") ?? "", sharedStem: dict.firstStr(["shared_stem", "sharedStem"]) ?? "",
                    options: options, allowReuse: WebSharedJSON.boolValue(dict.firstVal(["allow_reuse", "allowReuse"])) ?? false,
                    imageUrls: optStrArr(dict.firstVal(["image_urls", "imageUrls"])),
                    imageLocalPaths: optStrArr(dict.firstVal(["image_local_paths", "imageLocalPaths"]))
                ))
            }
            return out
        }
        if let direct = decodeDirect() { return direct }
        func warnDecode(_ msg: String) -> [QuestionGroup] {
            diagnostics?.add(
                code: "explicit_question_groups_decode_failed", severity: "warning",
                message: msg, details: ["group_count": "\(rawGroups.count)"]
            )
            return []
        }
        guard JSONSerialization.isValidJSONObject(rawGroups) else {
            return warnDecode("Explicit question_groups payload is not a valid JSON object.")
        }
        do { return try WebSharedJSON.decoder.decode([QuestionGroup].self, from: JSONSerialization.data(withJSONObject: rawGroups)) }
        catch { return warnDecode("Failed to decode explicit question_groups: \(error.localizedDescription)") }
    }

    private static func extractReadingContentBlocks(from obj: [String: Any]) -> (title: String, blocks: [ContentBlock]) {
        let (qInfo, qDict, mDict) = materialSubDicts(from: obj)
        let rawCandidates = [qDict?["stem"], mDict?["stem"], qInfo?["stem"], obj["stem"], obj["passage_html"], obj["passage"]]
            .compactMap(WebSharedJSON.stringValue)
        var seen = Set<String>()
        var best: (title: String, blocks: [ContentBlock], count: Int) = ("", [], 0)
        func consider(_ parsed: (title: String, blocks: [ContentBlock])) {
            let count = parsed.blocks.reduce(0) { $0 + $1.text.count }
            if count > best.count { best = (parsed.title, parsed.blocks, count) }
        }
        for html in rawCandidates where !html.webTrimmed.isEmpty && seen.insert(html).inserted {
            consider(parseReadingBlocks(fromHTML: html))
        }
        let lyricLines = extractOrderedLyricStrings(from: obj)
        if !lyricLines.isEmpty {
            let rawLines = lyricLines.map(cleanWhitespace).filter { !$0.isEmpty }.map { (explicitLabel: String?(nil), text: $0) }
            consider(assembleReadingBlocks(rawLines: rawLines, initialTitle: "", hasSkippedSubtitle: false))
        }
        return (best.title, best.blocks)
    }

    private static func extractRawLyricArray(from obj: [String: Any]) -> [[String: Any]] {
        for c in nestedMaterialContainers(from: obj) { if let arr = c.dictArray("lyric"), !arr.isEmpty { return arr } }
        return obj.dictArray("transcript_lines") ?? []
    }

    private static func sortByOptionalSortNum<T>(_ items: [(idx: Int, sort: Int?, value: T)]) -> [(idx: Int, sort: Int?, value: T)] {
        items.sorted { lhs, rhs in
            if let a = lhs.sort, let b = rhs.sort { return a != b ? a < b : lhs.idx < rhs.idx }
            return lhs.sort != nil ? true : (rhs.sort != nil ? false : lhs.idx < rhs.idx)
        }
    }

    private static func extractOrderedLyricStrings(from obj: [String: Any]) -> [String] {
        let formatLine: ((explicitLabel: String?, text: String)) -> String = { l in l.explicitLabel.map { "\($0) \(l.text)" } ?? l.text }
        let arr = extractRawLyricArray(from: obj)
        if !arr.isEmpty {
            let sorted = sortByOptionalSortNum(
                arr.enumerated().map { ($0.offset, $0.element.firstInt(lyricSortKeys), $0.element) }
            )
            return sorted.flatMap { entry -> [String] in
                let raw = entry.value.firstStr(lyricTextKeys) ?? ""
                if raw.contains("<p") || raw.contains("<br") || raw.contains("\n") {
                    return splitHTMLIntoPreservedLines(raw).map(formatLine)
                }
                let cleaned = stripHTML(raw)
                return cleaned.isEmpty ? [] : [cleaned]
            }
        }
        let rawString = firstNonEmptyString(in: nestedMaterialContainers(from: obj), keys: ["lyric"]) ?? ""
        return rawString.isEmpty ? [] : splitHTMLIntoPreservedLines(rawString).map(formatLine)
    }

    private static func parseReadingBlocks(fromHTML html: String) -> (title: String, blocks: [ContentBlock]) {
        var workingHTML = html.webTrimmed
        guard !workingHTML.isEmpty else { return ("", []) }
        var title = "", skippedSubtitle = false
        if let headingRegex = headingTagRegex {
            var removeRanges: [Range<String.Index>] = []
            for match in headingRegex.matches(in: workingHTML, range: NSRange(workingHTML.startIndex..., in: workingHTML)) {
                guard match.numberOfRanges >= 3, let fullRange = Range(match.range, in: workingHTML),
                      let contentRange = Range(match.range(at: 2), in: workingHTML) else { continue }
                let text = stripHTML(String(workingHTML[contentRange]))
                guard !text.isEmpty else { continue }
                if regexMatches(sectionLabelHeadingRegex, in: text) { removeRanges.append(fullRange) }
                else if extractStandaloneParagraphLabel(from: text) == nil {
                    if title.isEmpty { title = text; removeRanges.append(fullRange) }
                    else if !skippedSubtitle && text.count <= 140 { skippedSubtitle = true; removeRanges.append(fullRange) }
                }
            }
            for r in removeRanges.reversed() { workingHTML.replaceSubrange(r, with: "\n") }
        }
        return assembleReadingBlocks(rawLines: splitHTMLIntoPreservedLines(workingHTML), initialTitle: title, hasSkippedSubtitle: skippedSubtitle)
    }

    private static func replaceBlockTagsWithNewlines(_ html: String) -> String {
        html.utf8.contains(0x3C) ? processHTMLTags(html, stripTags: false, emitBlockNewlines: true) : html
    }

    private static func splitHTMLIntoPreservedLines(_ html: String) -> [(explicitLabel: String?, text: String)] {
        let normalized = replaceBlockTagsWithNewlines(normalizeNewlines(html))
        return normalized.components(separatedBy: "\n").compactMap { chunk in
            let trimmedChunk = chunk.webTrimmed
            guard !trimmedChunk.isEmpty else { return nil }
            if let groups = regexGroups(boldParagraphLabelRegex, in: trimmedChunk), groups.count >= 2 {
                return (groups[0], stripHTML(groups[1]))
            }
            let plain = stripHTML(trimmedChunk)
            guard !plain.isEmpty else { return nil }
            return extractStandaloneParagraphLabel(from: plain).map { ($0, "") } ?? (nil, plain)
        }
    }

    private static func extractStandaloneParagraphLabel(from text: String) -> String? {
        firstCapturedGroup(from: standaloneParagraphLabelRegex, in: cleanWhitespace(text))
    }

    private static func extractInlineParagraphLabel(from text: String) -> (label: String, body: String, strongSignal: Bool)? {
        let cleaned = cleanWhitespace(text)
        guard !cleaned.isEmpty else { return nil }
        for (regex, strong) in inlineParagraphPatterns {
            if let groups = regexGroups(regex, in: cleaned), groups.count >= 2 {
                let body = cleanWhitespace(groups[1])
                if !body.isEmpty { return (groups[0], body, strong) }
            }
        }
        return nil
    }

    private static func assembleReadingBlocks(
        rawLines: [(explicitLabel: String?, text: String)], initialTitle: String, hasSkippedSubtitle: Bool
    ) -> (title: String, blocks: [ContentBlock]) {
        var lines: [(explicitLabel: String?, text: String)] = []
        var pendingLabel: String?
        for line in rawLines {
            if line.text.isEmpty {
                if let lbl = line.explicitLabel { pendingLabel = lbl }
            } else {
                lines.append((pendingLabel ?? line.explicitLabel, line.text))
                pendingLabel = nil
            }
        }
        guard !lines.isEmpty else { return (initialTitle, []) }
        var title = initialTitle
        if title.isEmpty, lines.count >= 2, lines[0].explicitLabel == nil, lines[0].text.count <= 110,
           ![".", "?", "!"].contains(where: { lines[0].text.hasSuffix($0) }) {
            let secondIsA = lines[1].explicitLabel == "A" || extractInlineParagraphLabel(from: lines[1].text)?.label == "A"
            if secondIsA || lines[1].text.count > lines[0].text.count + 20 { title = lines.removeFirst().text }
        }
        let alphabet = Array("ABCDEFGHIJKLMNOPQRSTUVWXYZ").map(String.init)
        var seq: [(lineIndex: Int, letter: String, body: String)] = []
        for (idx, line) in lines.enumerated() where seq.count < alphabet.count {
            let expected = alphabet[seq.count]
            if line.explicitLabel == expected { seq.append((idx, expected, line.text)) }
            else if line.explicitLabel == nil, let inline = extractInlineParagraphLabel(from: line.text), inline.label == expected {
                seq.append((idx, expected, inline.body))
            }
        }
        guard seq.count >= 2 || (seq.count == 1 && lines.count == 1 && lines[0].explicitLabel == "A") else {
            return (title, lines.enumerated().map { idx, line in
                ContentBlock(id: "p\(idx + 1)", label: "\(idx + 1)", text: line.explicitLabel.map { "\($0) \(line.text)" } ?? line.text)
            })
        }
        var blocks: [ContentBlock] = []
        let firstIdx = seq[0].lineIndex
        if firstIdx > 0 {
            let pre = lines[0..<firstIdx]
            if !(pre.count == 1 && !hasSkippedSubtitle && pre[0].text.count <= 140) {
                let intro = pre.map(\.text).joined(separator: "\n\n")
                if !intro.isEmpty { blocks.append(ContentBlock(id: "p0", text: intro)) }
            }
        }
        let byIdx = Dictionary(uniqueKeysWithValues: seq.map { ($0.lineIndex, ($0.letter, $0.body)) })
        for idx in firstIdx..<lines.count {
            if let entry = byIdx[idx] { blocks.append(ContentBlock(id: entry.0, label: entry.0, text: entry.1)) }
            else if let prev = blocks.popLast() {
                blocks.append(ContentBlock(id: prev.id, label: prev.label, text: prev.text + "\n\n" + lines[idx].text))
            }
        }
        return (title, blocks)
    }

    private static let lyricTextKeys = ["entext", "text", "en", "content"]
    private static let lyricSpeakerKeys = ["speaker", "role", "speakerName"]
    private static let lyricSortKeys = ["sortNum", "sort_num", "index"]
    private static let lyricStartKeys = ["start_sec", "startSec", "startTime", "start_time", "beginTime", "begin_time", "start", "time"]
    private static let lyricEndKeys = ["end_sec", "endSec", "endTime", "end_time", "finishTime", "finish_time", "end"]

    private static func extractListeningContentBlocks(from obj: [String: Any]) -> [ContentBlock] {
        let rawArr = extractRawLyricArray(from: obj)
        if !rawArr.isEmpty {
            typealias TimedRow = (text: String, speaker: String, sRaw: Double?, eRaw: Double?, sClock: Bool, eClock: Bool)
            let parsed: [(idx: Int, sort: Int?, value: TimedRow)] = rawArr.enumerated().compactMap { idx, item in
                let rawText = stripHTML(item.firstStr(lyricTextKeys) ?? "")
                guard !rawText.isEmpty else { return nil }
                var speaker = cleanWhitespace(item.firstStr(lyricSpeakerKeys) ?? "")
                var finalText = rawText
                if speaker.isEmpty, let split = splitLeadingSpeakerPrefix(rawText) {
                    speaker = split.speaker
                    finalText = split.text
                }
                let sP = parseTimestampCandidate(item.firstVal(lyricStartKeys))
                let eP = parseTimestampCandidate(item.firstVal(lyricEndKeys))
                let row: TimedRow = (finalText, speaker, sP?.value, eP?.value, sP?.fromClockString ?? false, eP?.fromClockString ?? false)
                return (idx, item.firstInt(lyricSortKeys), row)
            }
            let sorted = sortByOptionalSortNum(parsed).map(\.value)
            let usesMs = sorted.contains { (!$0.sClock && ($0.sRaw ?? 0) > 3600) || (!$0.eClock && ($0.eRaw ?? 0) > 3600) }
            var blocks: [ContentBlock] = []
            blocks.reserveCapacity(sorted.count)
            for (idx, row) in sorted.enumerated() {
                let startSec = row.sRaw.map { roundToMilliseconds(max(0, (usesMs && !row.sClock) ? ($0 / 1000.0) : $0)) }
                let endSec = row.eRaw.map { roundToMilliseconds(max(0, (usesMs && !row.eClock) ? ($0 / 1000.0) : $0)) }
                blocks.append(ContentBlock(
                    id: "s\(idx + 1)", label: formatListeningBlockLabel(index: idx + 1, startSec: startSec, speaker: row.speaker),
                    text: row.text, speaker: row.speaker.isEmpty ? nil : row.speaker, startSec: startSec, endSec: endSec
                ))
            }
            return blocks
        }
        let rawString = firstNonEmptyString(in: nestedMaterialContainers(from: obj), keys: ["lyric"]) ?? obj.str("transcript") ?? ""
        return makePlainListeningBlocks(from: splitHTMLIntoPreservedLines(rawString).map(\.text))
    }

    private static func makePlainListeningBlocks(from lines: [String]) -> [ContentBlock] {
        lines.map(cleanWhitespace).filter { !$0.isEmpty }.enumerated().map { idx, line in
            let split = splitLeadingSpeakerPrefix(line)
            let spk = split?.speaker ?? ""
            return ContentBlock(
                id: "s\(idx + 1)", label: spk.isEmpty ? "\(idx + 1)" : spk,
                text: split?.text ?? line, speaker: spk.isEmpty ? nil : spk
            )
        }
    }

    private static func splitLeadingSpeakerPrefix(_ text: String) -> (speaker: String, text: String)? {
        guard text.contains(":"), let groups = regexGroups(speakerPrefixRegex, in: text), groups.count >= 2 else { return nil }
        let rawSpeaker = cleanWhitespace(groups[0])
        let body = cleanWhitespace(groups[1])
        guard !rawSpeaker.isEmpty, !body.isEmpty else { return nil }
        let isAllCapsShort = rawSpeaker == rawSpeaker.uppercased() && (2...18).contains(rawSpeaker.count)
            && rawSpeaker.rangeOfCharacter(from: .letters) != nil
        return (isAllCapsShort || knownSpeakers.contains(rawSpeaker.lowercased())) ? (rawSpeaker, body) : nil
    }

    private static func parseTimestampCandidate(_ raw: Any?) -> (value: Double, fromClockString: Bool)? {
        if let v = WebSharedJSON.doubleValue(raw), v >= 0 { return (v, false) }
        return (raw as? String).flatMap(parseClockSeconds).map { ($0, true) }
    }

    private static func normalizeSingleTimestamp(_ raw: Any?) -> Double? {
        parseTimestampCandidate(raw).map {
            roundToMilliseconds((!$0.fromClockString && $0.value > 3600.0) ? ($0.value / 1000.0) : $0.value)
        }
    }

    private static func roundToMilliseconds(_ value: Double) -> Double { (value * 1000.0).rounded() / 1000.0 }

    private static func formatListeningBlockLabel(index: Int, startSec: Double?, speaker: String) -> String {
        guard let startSec else { return speaker.isEmpty ? "\(index)" : speaker }
        let total = max(0, Int(startSec.rounded(.down)))
        let timeToken = String(format: "[%02d:%02d]", total / 60, total % 60)
        return speaker.isEmpty ? timeToken : "\(timeToken) \(speaker)"
    }

    private static func extractAudioUrl(from obj: [String: Any], baseURL: String? = nil) -> String {
        let containers = nestedMaterialContainers(from: obj, includeAudioInfo: true)
        var foundUrl = containers.firstMapped { c -> String? in
            if let hit = audioUrlKeys.firstMapped({ normalizeAudioURL(c.str($0), baseURL: baseURL) }) { return hit }
            if let cand = normalizeAudioURL(c.firstStr(["url", "src"]), baseURL: baseURL),
               regexMatches(audioUrlExtRegex, in: cand) { return cand }
            return nil
        } ?? ""
        if foundUrl.isEmpty {
            let roots = [obj, obj.dict("question"), obj.dict("material")].compactMap { $0 }
            foundUrl = roots.firstMapped {
                $0.dict("audioInfo").flatMap { normalizeAudioURL($0.firstStr(["url", "src", "audioUrl", "audio_url", "mp3Url", "mp3_url"]), baseURL: baseURL) }
            }
                ?? obj.strArr("audio_urls").firstMapped { normalizeAudioURL($0, baseURL: baseURL) }
                ?? roots.firstMapped {
                    $0.str("stem").flatMap { firstCapturedGroup(from: audioSrcTagRegex, in: $0) }
                        .flatMap { normalizeAudioURL($0, baseURL: baseURL) }
                } ?? ""
        }
        return foundUrl
    }

    private static func resolveValidatedHTTPMediaURL(_ raw: String?, baseURL: String?, rejectHash: Bool = false) -> URL? {
        guard let t = raw?.webTrimmed, !t.isEmpty else { return nil }
        let lower = t.lowercased()
        guard !lower.hasPrefix("data:"), !lower.hasPrefix("blob:"), !lower.hasPrefix("javascript:"),
              !(rejectHash && lower.hasPrefix("#")),
              let url = WebSharedJSON.resolveCandidateURLString(t, sourceUrl: baseURL).flatMap(URL.init(string:)),
              WebSharedJSON.isHTTPURL(url), let host = url.host, !host.isEmpty else { return nil }
        return url
    }

    private static func normalizeAudioURL(_ raw: String?, baseURL: String? = nil) -> String? {
        resolveValidatedHTTPMediaURL(raw, baseURL: baseURL)?.absoluteString
    }

    private static func attachMaterialsAndGroups(
        skill: Skill, items: [CapturedQuestionDraft], partMaterialSeeds: [Int: PartMaterialSeed],
        observedAudioUrls: [String], domTranscripts: [String],
        childOptionsByQNum: [Int: [QuestionOption]], childImageUrlsByQNum: [Int: [String]], baseURL: String? = nil
    ) -> (items: [CapturedQuestionDraft], materials: [PracticeMaterialDraft]) {
        let sortedItems = items.sorted { $0.qNum < $1.qNum }
        let itemsByPart = Dictionary(grouping: sortedItems, by: \.part)
        let parts = Array(Set(itemsByPart.keys).union(partMaterialSeeds.keys)).sorted()
        var updatedItemsByQNum: [Int: CapturedQuestionDraft] = [:], materials: [PracticeMaterialDraft] = []
        var usedAudioIdx = Set<Int>(), usedDomIdx = Set<Int>()

        func pickByPart(from items: [String], used: inout Set<Int>, part: Int, hintOf: (String) -> Int?, positionalFallback: () -> Int?) -> String? {
            if let idx = items.indices.first(where: { !used.contains($0) && hintOf(items[$0]) == part }) { used.insert(idx); return items[idx] }
            guard let idx = positionalFallback(), !used.contains(idx) else { return nil }
            used.insert(idx); return items[idx]
        }

        for (partOrderIdx, part) in parts.enumerated() {
            let partItems = itemsByPart[part] ?? []
            var seed = partMaterialSeeds[part] ?? PartMaterialSeed()
            if seed.contentBlocks.isEmpty && !domTranscripts.isEmpty {
                let matchedDom = parts.count == 1 ? domTranscripts.joined(separator: "\n") : pickByPart(
                    from: domTranscripts, used: &usedDomIdx, part: part,
                    hintOf: { firstCapturedGroup(from: domTranscriptPartHeadingRegex, in: String($0.prefix(120))).flatMap(Int.init) },
                    positionalFallback: { domTranscripts.count == parts.count ? partOrderIdx : nil }
                )
                if let joinedDom = matchedDom, !joinedDom.isEmpty {
                    let domLines = joinedDom.components(separatedBy: "\n")
                    if skill == .reading {
                        let rawLines = domLines.map(cleanWhitespace).filter { !$0.isEmpty }.map { (explicitLabel: String?(nil), text: $0) }
                        let domParsed = assembleReadingBlocks(rawLines: rawLines, initialTitle: "", hasSkippedSubtitle: false)
                        seed.contentBlocks = domParsed.blocks
                        if seed.title.isEmpty { seed.title = domParsed.title }
                    } else { seed.contentBlocks = makePlainListeningBlocks(from: domLines) }
                }
            }
            if skill == .listening && seed.audioUrl.isEmpty && !observedAudioUrls.isEmpty {
                let mediaHint: (String) -> Int? = { firstCapturedGroup(from: partTokenInMediaURLRegex, in: URL(string: $0)?.path ?? $0).flatMap(Int.init) }
                let picked = parts.count == 1 ? observedAudioUrls[0] : pickByPart(
                    from: observedAudioUrls, used: &usedAudioIdx, part: part, hintOf: mediaHint,
                    positionalFallback: {
                        guard let idx = partOrderIdx < observedAudioUrls.count ? partOrderIdx : (observedAudioUrls.count == 1 && partOrderIdx == 0 ? 0 : nil) else { return nil }
                        let hint = mediaHint(observedAudioUrls[idx])
                        return (hint == nil || hint == part) ? idx : nil
                    }
                )
                if let picked { seed.audioUrl = picked }
            }
            var partGroups: [QuestionGroup] = seed.explicitGroups
            if !partItems.isEmpty {
                let proxies = partItems.map { i in
                    QuestionItem(
                        id: Int64(i.qNum), logId: 0, qNum: i.qNum, part: i.part, questionType: i.questionType,
                        questionText: i.questionText, userAnswer: i.userAnswer, correctAnswer: i.correctAnswer,
                        isCorrect: i.isCorrect, isGuessed: i.isGuessed, autoErrorType: i.autoErrorType,
                        agyErrorType: "", agyDiagnosis: "", groupIndex: i.groupIndex,
                        optionsJson: i.optionsJSON, officialExplanation: i.officialExplanation
                    )
                }
                let existingMats = seed.explicitGroups.isEmpty ? [] : [PracticeMaterial(id: 0, logId: 0, part: part, questionGroups: seed.explicitGroups)]
                let recovered = ObjectiveMaterialNormalizer.recoverGroups(for: proxies, existingMaterials: existingMats)
                let membersByGroup = Dictionary(grouping: partItems, by: { recovered.groupIndexByQNum[$0.qNum] ?? -1 })
                partGroups = recovered.groups.map { group in
                    let members = membersByGroup[group.groupIndex] ?? []
                    var resolvedOptions = group.options
                    if resolvedOptions.isEmpty && sharedPoolTypes.contains(group.questionType) {
                        resolvedOptions = members.compactMap({ childOptionsByQNum[$0.qNum] }).first(where: { !$0.isEmpty })
                            ?? members.first.flatMap({ parsePunctuatedFallbackOptionPool(from: $0.questionText, groupType: group.questionType) }) ?? []
                    }
                    let mergedImgs = dedupMapped((group.imageUrls ?? []) + members.flatMap { childImageUrlsByQNum[$0.qNum] ?? [] }) { normalizeContentImageURL($0, baseURL: baseURL) }
                    guard resolvedOptions != group.options || mergedImgs != (group.imageUrls ?? []) else { return group }
                    return QuestionGroup(
                        groupIndex: group.groupIndex, qStart: group.qStart, qEnd: group.qEnd, questionType: group.questionType,
                        instruction: group.instruction, sharedStem: group.sharedStem, options: resolvedOptions,
                        allowReuse: group.allowReuse, imageUrls: mergedImgs.isEmpty ? nil : mergedImgs, imageLocalPaths: group.imageLocalPaths
                    )
                }
                for item in partItems {
                    let rt = recovered.refinedTypeByQNum[item.qNum] ?? item.questionType
                    let finalType = rt.isEmpty ? item.questionType : rt, finalGroup = recovered.groupIndexByQNum[item.qNum] ?? item.groupIndex
                    if finalType == item.questionType && finalGroup == item.groupIndex { continue }
                    updatedItemsByQNum[item.qNum] = CapturedQuestionDraft(
                        qNum: item.qNum, part: item.part, questionType: finalType, questionText: item.questionText,
                        userAnswer: item.userAnswer, correctAnswer: item.correctAnswer, isCorrect: item.isCorrect,
                        isGuessed: item.isGuessed, autoErrorType: item.autoErrorType, groupIndex: finalGroup,
                        options: item.options, officialExplanation: item.officialExplanation
                    )
                }
            }
            var finalTitle = seed.title, finalBlocks = seed.contentBlocks
            if skill == .reading {
                let norm = ObjectiveMaterialNormalizer.normalizeReadingMaterial(PracticeMaterial(id: 0, logId: 0, part: part, title: seed.title, contentBlocks: seed.contentBlocks, questionGroups: partGroups, audioUrl: seed.audioUrl))
                finalTitle = norm.title; finalBlocks = norm.contentBlocks
            }
            if !finalBlocks.isEmpty || !partGroups.isEmpty || !seed.audioUrl.isEmpty || !finalTitle.isEmpty {
                materials.append(PracticeMaterialDraft(part: part, title: finalTitle, contentBlocks: finalBlocks, questionGroups: partGroups, audioUrl: seed.audioUrl))
            }
        }
        return (sortedItems.map { updatedItemsByQNum[$0.qNum] ?? $0 }, materials)
    }

    private static func formatEpochTM(seconds: time_t, utc: Bool) -> String? {
        var sec = seconds
        var t = tm()
        guard (utc ? gmtime_r(&sec, &t) : localtime_r(&sec, &t)) != nil else { return nil }
        let y = Int(t.tm_year) + 1900
        let m = Int(t.tm_mon) + 1
        let d = Int(t.tm_mday)
        guard (1970...9999).contains(y), (1...12).contains(m), (1...31).contains(d) else { return nil }
        return utc
            ? String(format: "%04d-%02d-%02dT%02d:%02d:%02dZ", y, m, d, Int(t.tm_hour), Int(t.tm_min), Int(t.tm_sec))
            : String(format: "%04d-%02d-%02d", y, m, d)
    }
    private static func todayISODateFast() -> String {
        formatEpochTM(seconds: time(nil), utc: false) ?? DateFormatting.todayISODate()
    }

    private static func parsePunctuatedFallbackOptionPool(from leadText: String, groupType: String) -> [QuestionOption]? {
        let isHeading = (groupType == "heading")
        let utf8 = leadText.utf8
        guard utf8.contains(where: { $0 == 0x2E || $0 == 0x29 || $0 == 0x3A }),
              isHeading || (utf8.contains(0x41) && utf8.contains(0x42)) else { return nil }
        let regexMap = isHeading ? romanOptionAnchorRegexes : letterOptionAnchorRegexes
        let cleaned = cleanWhitespace(leadText)
        var anchors: [(key: String, range: Range<String.Index>)] = []
        var searchStart = cleaned.startIndex
        for key in (isHeading ? romanOptionKeys : letterOptionKeys) {
            guard let regex = regexMap[key],
                  let match = regex.firstMatch(in: cleaned, range: NSRange(searchStart..<cleaned.endIndex, in: cleaned)),
                  match.numberOfRanges >= 2, let fullRange = Range(match.range, in: cleaned),
                  let keyRange = Range(match.range(at: 1), in: cleaned),
                  String(cleaned[keyRange]) == (isHeading ? key.lowercased() : key) else { break }
            anchors.append((String(cleaned[keyRange]), fullRange))
            searchStart = fullRange.upperBound
        }
        guard anchors.count >= 2 else { return nil }
        let options: [QuestionOption] = anchors.indices.compactMap { idx in
            let valEnd = (idx + 1 < anchors.count) ? anchors[idx + 1].range.lowerBound : cleaned.endIndex
            var val = cleanWhitespace(String(cleaned[anchors[idx].range.upperBound..<valEnd]))
            if idx == anchors.count - 1, let qMatch = firstMatch(trailingQuestionAnchorRegex, in: val),
               let qRange = Range(qMatch.range, in: val) {
                val = cleanWhitespace(String(val[..<qRange.lowerBound]))
            }
            return val.isEmpty ? nil : QuestionOption(key: anchors[idx].key, text: val)
        }
        return options.count >= 2 ? options : nil
    }

    private static func parseCacheEntries(_ raw: Any?) -> [CacheEntry] {
        guard let list = raw as? [[String: Any]] else { return [] }
        return list.compactMap { item in
            guard item["body"] != nil else { return nil }
            let url = item.str("url") ?? ""
            let qParams = parseQueryParams(from: url)
            let entityId = (item.str("entity_id")
                ?? ["id", "paperid", "questionid"].firstMapped { qParams[$0] } ?? "").webLowerTrimmed
            let resultId = (item.str("result_id")
                ?? resultIdQueryKeys.firstMapped { qParams[$0.lowercased()] } ?? "").webLowerTrimmed
            return CacheEntry(
                url: url, lowerURL: url.lowercased(), method: (item.str("method") ?? "GET").uppercased(),
                timestamp: item.str("timestamp") ?? "", passageKey: item.lower("passage_key"),
                requestPassageKey: item.lower("request_passage_key"), entityId: entityId, resultId: resultId,
                bodyDict: item["body"] as? [String: Any], requestBody: item.dict("request_body"), queryParams: qParams
            )
        }
    }

    private static func mergeCacheEntries(pinned: [CacheEntry], ring: [CacheEntry]) -> [CacheEntry] {
        guard !pinned.isEmpty else { return ring }
        var seen = Set<String>()
        return (pinned + ring).filter { entry in
            guard !entry.timestamp.isEmpty else { return true }
            let subKey = (entry.requestBody?.firstStr(["childQuestionCode", "child_question_code"]) ?? "").webLowerTrimmed
            return seen.insert("\(entry.method)|\(entry.url)|\(entry.timestamp)|\(subKey)").inserted
        }
    }

    private static func parsePassageKey(_ key: String) -> (skill: String, kind: String, id: String)? {
        let parts = key.webLowerTrimmed.split(separator: ":", omittingEmptySubsequences: false).map(String.init)
        guard parts.count >= 2, ["listen", "read", "write", "speak", "mock", "newmock", "paper"].contains(parts[0]) else { return nil }
        return parts.count == 2 ? (parts[0], "entity", parts[1]) : (parts[0], parts[1], parts[2...].joined(separator: ":"))
    }

    private static func isMockPassageSkill(_ skill: String) -> Bool {
        skill == "mock" || skill == "newmock" || skill == "paper"
    }

    private static func passageSkillsCompatible(_ lhs: String, _ rhs: String) -> Bool {
        lhs == rhs || isMockPassageSkill(lhs) || isMockPassageSkill(rhs)
    }

    private static func passageKeysConflict(
        _ routeKey: String, _ entryKey: String, allowDifferentEntityWhenMock: Bool = false
    ) -> Bool {
        guard !routeKey.isEmpty, !entryKey.isEmpty, routeKey != entryKey,
              let r = parsePassageKey(routeKey), let e = parsePassageKey(entryKey) else { return false }
        if !passageSkillsCompatible(r.skill, e.skill) { return true }
        if r.kind == e.kind && !r.id.isEmpty && !e.id.isEmpty && r.id != e.id {
            if r.kind == "result" || r.kind == "report" { return true }
            if r.kind == "entity" {
                if allowDifferentEntityWhenMock && (isMockPassageSkill(r.skill) != isMockPassageSkill(e.skill)) {
                    return false
                }
                return true
            }
        }
        return false
    }

    private static func computeRouteOrderedCache(
        sourceUrl: String, routePassageKey: String, routeEntityId: String, routeResultId: String,
        routeResultId2: String = "", isMockHint: Bool = false, networkCache: [CacheEntry]
    ) -> [CacheEntry] {
        let isMockMultiPart = isMockMultiPartURL(sourceUrl) || isMockHint
        let isSpeakingPart23 = urlPathComponent(from: sourceUrl).lowercased().contains("/speak")
            && queryValue(in: sourceUrl, keys: ["type"])?.lowercased() == "part23"
        let isMultiEntity = isMockMultiPart || isSpeakingPart23
        let effectiveResultId2 = !routeResultId2.isEmpty
            ? routeResultId2
            : (queryValue(in: sourceUrl, keys: ["test2", "resultId2", "testResultId2"])?.webLowerTrimmed ?? "")
        var exactMatches: [CacheEntry] = []
        var compatibleMatches: [CacheEntry] = []

        for entry in networkCache.reversed() {
            let lowerUrl = entry.lowerURL
            if isSpeakingPart23 {
                if passageKeysConflict(routePassageKey, entry.requestPassageKey) { continue }
                let isRouteBound = lowerUrl.contains("submitoralanswer")
                    || lowerUrl.contains("recordingwall/") || lowerUrl.contains("orderquestionlist")
                if isRouteBound && passageKeysConflict(routePassageKey, entry.passageKey) { continue }
            } else {
                if passageKeysConflict(routePassageKey, entry.requestPassageKey, allowDifferentEntityWhenMock: isMockMultiPart) { continue }
                if passageKeysConflict(routePassageKey, entry.passageKey, allowDifferentEntityWhenMock: isMockMultiPart) { continue }
            }

            let matchesRouteResult = (!routeResultId.isEmpty && entry.resultId == routeResultId)
                || (!effectiveResultId2.isEmpty && entry.resultId == effectiveResultId2)
            let entryEntityMatchesResult = (!routeResultId.isEmpty && entry.entityId == routeResultId)
                || (!effectiveResultId2.isEmpty && entry.entityId == effectiveResultId2)
            if !isSpeakingPart23 && (!routeResultId.isEmpty || !effectiveResultId2.isEmpty)
                && !entry.resultId.isEmpty && !matchesRouteResult { continue }
            if !isMultiEntity && !routeEntityId.isEmpty && !entry.entityId.isEmpty
                && entry.entityId != routeEntityId && !entryEntityMatchesResult
            {
                if !isCrossNamespaceEntityPair(routeEntityId, entry.entityId) { continue }
            }
            if lowerUrl.contains("/_next/data/") && !routePassageKey.isEmpty
                && !entry.passageKey.isEmpty && entry.passageKey != routePassageKey { continue }
            if !isSpeakingPart23 && !routeResultId.isEmpty, let bodyDict = entry.bodyDict {
                let ridKeys = ["testResultId", "test_result_id", "resultId", "result_id"]
                if let bodyRid = firstNonEmptyString(in: [unwrapDataObject(bodyDict), bodyDict], keys: ridKeys)?.lowercased(),
                   bodyRid != routeResultId && (effectiveResultId2.isEmpty || bodyRid != effectiveResultId2) { continue }
            }
            let isExact = matchesRouteResult || entryEntityMatchesResult
                || (!routeEntityId.isEmpty && entry.entityId == routeEntityId)
                || (!routePassageKey.isEmpty && entry.passageKey == routePassageKey)
            if isExact { exactMatches.append(entry) } else { compatibleMatches.append(entry) }
        }
        return exactMatches + compatibleMatches
    }

    private static func qualifyWritingFingerprint(_ base: String, qualifier: String) -> String {
        guard !qualifier.isEmpty else { return base }
        let parts = base.split(separator: ":", omittingEmptySubsequences: false).map(String.init)
        guard parts.count >= 4, parts[0].lowercased() == "koolearn", parts[1].lowercased() == "writing" else {
            return base
        }
        return "\(parts[0]):\(parts[1]):\(parts[2]):\(parts[3])\(qualifier)"
    }

    private static func resolveCaptureFingerprint(
        envelope: Envelope, skillTag: String, fallbackSeed: String,
        writingTaskType: WritingTaskType? = nil, isMockWriting: Bool = false
    ) -> String {
        let explicit = envelope.sourceFingerprint.webTrimmed
        let lowerExplicit = explicit.lowercased()
        let isExplicitHash = lowerExplicit.contains(":hash:")
        let effectiveMockWriting = skillTag == "writing"
            && (isMockWriting || CanonicalTestIdentity.isMockWriting(isMockHint: envelope.identityHints.isMock, sourceUrl: envelope.sourceUrl, captureFingerprint: explicit))
        let writingQual: String = {
            guard skillTag == "writing" else { return "" }
            if let task = writingTaskType {
                return effectiveMockWriting ? ":mock:\(task.rawValue)" : ":\(task.rawValue)"
            }
            if !explicit.isEmpty {
                let parts = explicit.split(separator: ":", omittingEmptySubsequences: false).map(String.init)
                if parts.count >= 5 {
                    let tail = parts[4...].joined(separator: ":")
                    if tail == "mock:task1" || tail == "mock:task2" || tail.hasPrefix("mock:q:") || tail == "mock" {
                        return ":\(tail)"
                    }
                    if tail == "task1" || tail == "task2" || tail.hasPrefix("q:") {
                        return effectiveMockWriting ? ":mock:\(tail)" : ":\(tail)"
                    }
                }
            }
            return effectiveMockWriting ? ":mock" : ""
        }()
        if !explicit.isEmpty && !isExplicitHash {
            return skillTag == "writing" ? qualifyWritingFingerprint(explicit, qualifier: writingQual) : explicit
        }
        if let id = queryValue(in: envelope.sourceUrl, keys: resultIdQueryKeys),
           !nonEntityRouteSlugs.contains(id.lowercased()) {
            return "koolearn:\(skillTag):result:\(id)\(writingQual)"
        }
        let urlPath = urlPathComponent(from: envelope.sourceUrl)
        if let reportID = firstCapturedGroup(from: writeReportIdRegex, in: urlPath)?.webTrimmed,
           !reportID.isEmpty, !nonEntityRouteSlugs.contains(reportID.lowercased()) {
            return "koolearn:\(skillTag):report:\(reportID)\(writingQual)"
        }
        if (skillTag == "listening" || skillTag == "reading"),
           let pathID = firstCapturedGroup(from: objectivePathResultIdRegex, in: urlPath)?.webTrimmed,
           !pathID.isEmpty, !nonEntityRouteSlugs.contains(pathID.lowercased()) {
            return "koolearn:\(skillTag):result:\(pathID)"
        }
        for entry in envelope.orderedCache {
            if skillTag == "writing" {
                let u = entry.lowerURL
                if u.contains("gettestresultinfobyresultid") || u.contains("listtestresult") { continue }
                let allowed = effectiveMockWriting || isWritingNoteEndpoint(u) || u.contains("writemodelessay")
                    || u.contains("getmockreport") || u.contains("/write/") || u.contains("/writing/")
                if !allowed { continue }
            }
            if let bodyDict = entry.bodyDict {
                let dicts = [unwrapDataObject(bodyDict), bodyDict]
                if let id = firstNonEmptyString(in: dicts, keys: bodyResultIdKeys) {
                    return "koolearn:\(skillTag):result:\(id)\(writingQual)"
                }
                if let noteID = firstNonEmptyString(in: dicts, keys: ["writingNoteId", "writing_note_id"]) {
                    return "koolearn:\(skillTag):note:\(noteID)\(writingQual)"
                }
            }
            if let apiID = entry.query(bodyResultIdKeys) {
                return "koolearn:\(skillTag):result:\(apiID)\(writingQual)"
            }
        }
        if explicit.isEmpty {
            return "koolearn:\(skillTag):hash:\(CaptureCanonicalIdentity.fnv1a64Hex(fallbackSeed))\(writingQual)"
        }
        return skillTag == "writing" ? qualifyWritingFingerprint(explicit, qualifier: writingQual) : explicit
    }

    private static func urlPathComponent(from rawURL: String) -> String {
        guard let schemeEnd = rawURL.range(of: "://") else {
            return String(rawURL.split(whereSeparator: { $0 == "?" || $0 == "#" }).first ?? "")
        }
        let rest = rawURL[schemeEnd.upperBound...]
        guard let slash = rest.firstIndex(of: "/") else { return "" }
        let afterSlash = rest[slash...]
        let end = afterSlash.firstIndex(where: { $0 == "?" || $0 == "#" }) ?? afterSlash.endIndex
        return String(afterSlash[..<end])
    }

    private static func parseQueryParams(from urlString: String) -> [String: String] {
        guard let qIdx = urlString.firstIndex(of: "?") else { return [:] }
        let afterQ = urlString[urlString.index(after: qIdx)...]
        let querySlice = afterQ.firstIndex(of: "#").map { afterQ[..<$0] } ?? afterQ
        guard !querySlice.isEmpty else { return [:] }
        func decodePct(_ s: Substring) -> String {
            s.contains("%") || s.contains("+") ? (String(s).replacingOccurrences(of: "+", with: " ").removingPercentEncoding ?? String(s)) : String(s)
        }
        var out: [String: String] = [:]
        for pair in querySlice.split(separator: "&", omittingEmptySubsequences: true) {
            guard let eq = pair.firstIndex(of: "=") else { continue }
            let rawK = pair[..<eq], rawV = pair[pair.index(after: eq)...]
            guard !rawK.isEmpty, !rawV.isEmpty else { continue }
            let lk = decodePct(rawK).webLowerTrimmed
            guard !lk.isEmpty, out[lk] == nil else { continue }
            let tv = decodePct(rawV).webTrimmed
            if !tv.isEmpty { out[lk] = tv }
        }
        return out
    }

    private static func queryValue(in urlString: String, keys: [String]) -> String? {
        let params = parseQueryParams(from: urlString)
        return params.isEmpty ? nil : keys.firstMapped { params[$0.lowercased()] }
    }
    private static func firstNonEmptyString(in dicts: [[String: Any]], keys: [String]) -> String? {
        dicts.firstMapped { $0.firstNonEmpty(keys) }
    }
    private static func unwrapDataObject(_ dict: [String: Any]) -> [String: Any] { dict.dict("data") ?? dict }
    private static func extractQuestionArray(from dict: [String: Any]) -> [[String: Any]]? {
        let keys = ["questions", "questionList", "items"]
        if let direct = keys.firstMapped({ dict.dictArray($0).flatMap { $0.isEmpty ? nil : $0 } }) { return direct }
        return ["testResultInfo", "resultInfo", "result", "report"].firstMapped { nestKey in
            dict.dict(nestKey).flatMap { nested in keys.firstMapped { nested.dictArray($0).flatMap { $0.isEmpty ? nil : $0 } } }
        }
    }

    private static func resolveSkillHint(explicit: String, sourceUrl: String, pageTitle: String, dom: [String: Any]) -> String {
        if ["listening", "reading", "writing", "speaking"].contains(explicit) { return explicit }
        let lowerURL = sourceUrl.lowercased()
        for (skill, tokens) in urlSkillTokens where tokens.contains(where: { lowerURL.contains($0) }) { return skill }
        let text = "\(pageTitle) \((dom["headings"] as? [String])?.joined(separator: " ") ?? "")".lowercased()
        let hits = textSkillTokens.filter { $0.1.contains(where: { text.contains($0) }) }.map(\.0)
        return hits.count == 1 ? hits[0] : "unknown"
    }

    private static func resolveObjectiveSkill(
        explicit: String?, url: String, envelope: Envelope, rawQuestions: [[String: Any]]
    ) -> Skill? {
        let exp = explicit?.webLowerTrimmed ?? ""
        if exp == "listening" || exp == "listen" { return .listening }
        if exp == "reading" || exp == "read" { return .reading }
        if envelope.skillHint == "listening" { return .listening }
        if envelope.skillHint == "reading" { return .reading }
        let lowerURL = url.lowercased()
        if lowerURL.contains("listen") { return .listening }
        if lowerURL.contains("read") { return .reading }
        for q in rawQuestions {
            let info = q.dict("questionInfo") ?? q
            let qt = (info.str("questionType") ?? q.str("question_type") ?? "").lowercased()
            if qt.hasPrefix("listening") { return .listening }
            if qt.hasPrefix("reading") || qt == "tfng" || qt == "heading" { return .reading }
        }
        return nil
    }

    private static func resolvePart(explicit: Int?, qNum: Int, skill: Skill) -> Int {
        if let explicit, (1...(skill == .listening ? 4 : 3)).contains(explicit) { return explicit }
        if skill == .listening { return qNum <= 10 ? 1 : (qNum <= 20 ? 2 : (qNum <= 30 ? 3 : 4)) }
        return qNum <= 13 ? 1 : (qNum <= 26 ? 2 : 3)
    }

    private static func normalizeQuestionType(_ raw: String) -> String {
        let lowered = raw.webLowerTrimmed
        guard !lowered.isEmpty else { return "" }
        switch lowered {
        case "gap_fill", "gap_filling", "reading_gap_filling", "listening_gap_filling", "listening_table",
             "reading_table", "fill", "completion", "summary", "sentence_completion", "note_completion",
             "table_completion", "flowchart": return "gap_fill"
        case "multi_mcq", "multi_choice", "multiple_selection", "listening_multi_choice", "reading_multi_choice": return "multi_mcq"
        case "mcq", "single_choice", "multiple_choice", "listening_single_choice", "reading_single_choice": return "mcq"
        case "matching", "match", "choice_filling", "reading_choice_filling", "listening_choice_filling",
             "listening_matching", "feature_matching", "info_matching", "paragraph_matching": return "matching"
        case "summary_word_bank", "word_bank": return "summary_word_bank"
        case "tfng", "true_false_not_given", "ynng", "yes_no_not_given": return "tfng"
        case "heading", "headings", "list_of_headings": return "heading"
        case "map", "map_labeling", "listening_map", "diagram": return "map"
        case "short_answer": return "short_answer"
        default: return lowered
        }
    }

    private static func inferWritingTaskType(
        explicit: String?, testName: String, promptText: String, sourceUrl: String, imageUrl: String,
        identityHintTaskType: String = ""
    ) -> WritingTaskType {
        if let exp = explicit?.webLowerTrimmed {
            if ["task1", "task 1", "1"].contains(exp) { return .task1 }
            if ["task2", "task 2", "2"].contains(exp) { return .task2 }
        }
        let combined = "\(testName) \(sourceUrl)".lowercased()
        if combined.contains("task 1") || combined.contains("task1") || combined.contains("小作文") { return .task1 }
        if combined.contains("task 2") || combined.contains("task2") || combined.contains("大作文") { return .task2 }
        let hint = identityHintTaskType.webLowerTrimmed
        if hint == "task1" { return .task1 }
        if hint == "task2" { return .task2 }
        let lp = promptText.lowercased()
        return (lp.contains("20 minutes") || lp.contains("at least 150 words") || !imageUrl.isEmpty) ? .task1 : .task2
    }

    private static func resolveTestName(candidates: [String?], fallback: String) -> String {
        var coarse: String?
        for c in candidates {
            guard let cleaned = cleanTestNameCandidate(c), !cleaned.isEmpty else { continue }
            if !isCoarseBookOnlyTitle(cleaned) { return cleaned }
            if coarse == nil { coarse = cleaned }
        }
        return coarse ?? fallback
    }

    private static func cleanPageTitle(_ title: String) -> String {
        guard let cleaned = cleanTestNameCandidate(title) else { return "" }
        if let r = cleaned.range(of: " - ") {
            let prefix = String(cleaned[..<r.lowerBound]).webTrimmed
            return prefix.isEmpty ? cleaned : prefix
        }
        return cleaned
    }

    private static func decodeJSONArrayString(_ trimmed: String, fieldLabel: String, diagnostics: ParseDiagnosticCollector?) -> [String]? {
        guard trimmed.hasPrefix("["), trimmed.hasSuffix("]"), let data = trimmed.data(using: .utf8) else { return nil }
        do {
            if let decoded = try JSONSerialization.jsonObject(with: data) as? [Any] {
                return extractAnswerValues(decoded, diagnostics: diagnostics)
            }
        } catch {
            diagnostics?.add(
                code: "malformed_answer_array_json", severity: "warning",
                message: "Failed to parse JSON array \(fieldLabel) string: \(error.localizedDescription)"
            )
        }
        return nil
    }

    private static func extractAnswerValues(_ raw: Any?, diagnostics: ParseDiagnosticCollector? = nil) -> [String] {
        if let arr = raw as? [String] { return arr }
        if let arr = raw as? [Any] {
            return arr.map { elem in
                if let str = elem as? String { return str }
                if let num = elem as? NSNumber { return num.stringValue }
                return (elem as? [String])?.joined(separator: "/") ?? ""
            }
        }
        if let str = raw as? String {
            return decodeJSONArrayString(str.webTrimmed, fieldLabel: "answer", diagnostics: diagnostics) ?? [str]
        }
        return []
    }

    private static func extractResultFlagValues(_ raw: Any?, diagnostics: ParseDiagnosticCollector? = nil) -> [String] {
        if let str = raw as? String {
            let t = str.webTrimmed
            if let decoded = decodeJSONArrayString(t, fieldLabel: "userResults", diagnostics: diagnostics) { return decoded }
            if t.contains(",") { return t.split(separator: ",").map { String($0).webTrimmed } }
            return t.isEmpty ? [] : [t]
        }
        return extractAnswerValues(raw, diagnostics: diagnostics)
    }

    private static func firstInt(in text: String) -> Int? {
        var value = 0
        var saw = false
        for b in text.utf8 {
            if (0x30...0x39).contains(b) {
                saw = true
                let (mul, ov1) = value.multipliedReportingOverflow(by: 10)
                let (add, ov2) = mul.addingReportingOverflow(Int(b - 0x30))
                if ov1 || ov2 { return nil }
                value = add
            } else if saw { break }
        }
        return saw ? value : nil
    }

    private static func countWords(_ text: String) -> Int { text.split(whereSeparator: { $0.isWhitespace || $0.isNewline }).count }
    private static func firstMatch(_ r: NSRegularExpression?, in t: String) -> NSTextCheckingResult? {
        r?.firstMatch(in: t, range: NSRange(t.startIndex..., in: t))
    }
    private static func regexMatches(_ r: NSRegularExpression?, in t: String) -> Bool { firstMatch(r, in: t) != nil }
    private static func regexReplace(_ r: NSRegularExpression?, in t: String, with sub: String) -> String {
        r?.stringByReplacingMatches(in: t, options: [], range: NSRange(t.startIndex..., in: t), withTemplate: sub) ?? t
    }
    private static func regexGroups(_ regex: NSRegularExpression?, in text: String) -> [String]? {
        guard let m = firstMatch(regex, in: text) else { return nil }
        var out: [String] = []
        for idx in 1..<m.numberOfRanges {
            let r = m.range(at: idx)
            guard r.location != NSNotFound, let sr = Range(r, in: text) else { return nil }
            out.append(String(text[sr]))
        }
        return out
    }
    private static func firstCapturedGroup(from regex: NSRegularExpression?, in text: String) -> String? {
        guard let m = firstMatch(regex, in: text) else { return nil }
        for idx in 1..<m.numberOfRanges {
            let r = m.range(at: idx)
            if r.location != NSNotFound, let sr = Range(r, in: text), !text[sr].isEmpty { return String(text[sr]) }
        }
        return nil
    }

    @inline(__always) private static func isASCIIWhitespaceByte(_ b: UInt8) -> Bool { b == 0x20 || (b >= 0x09 && b <= 0x0D) }
    @inline(__always) private static func isASCIIWordByte(_ b: UInt8) -> Bool {
        (0x30...0x39).contains(b) || (0x41...0x5A).contains(b) || (0x61...0x7A).contains(b) || b == 0x5F
    }

    private static func asciiContainsCaseInsensitive(_ haystack: String, lowerNeedle: String) -> Bool {
        let h = haystack.utf8, n = lowerNeedle.utf8
        guard !n.isEmpty, h.count >= n.count else { return false }
        let matched: Bool? = h.withContiguousStorageIfAvailable { hb in
            n.withContiguousStorageIfAvailable { nb in
                let nLen = nb.count, f0 = nb[0], f1: UInt8 = (f0 >= 0x61 && f0 <= 0x7A) ? (f0 &- 32) : f0
                for i in 0...(hb.count - nLen) where hb[i] == f0 || hb[i] == f1 {
                    var ok = true
                    for j in 1..<nLen {
                        var c = hb[i + j]; if c >= 0x41 && c <= 0x5A { c &+= 32 }
                        if c != nb[j] { ok = false; break }
                    }
                    if ok { return true }
                }
                return false
            }
        } ?? nil
        return matched ?? haystack.lowercased().contains(lowerNeedle)
    }

    private static func cleanWhitespace(_ text: String) -> String {
        guard !text.isEmpty else { return "" }
        var isASCII = true, clean = true, prevSpace = true, sawNonSpace = false
        for b in text.utf8 {
            if b >= 0x80 { isASCII = false; break }
            if isASCIIWhitespaceByte(b) { if b != 0x20 || prevSpace { clean = false }; prevSpace = true }
            else { sawNonSpace = true; prevSpace = false }
        }
        if isASCII {
            if !sawNonSpace { return "" }
            if clean && !prevSpace { return text }
            var out: [UInt8] = [], pending = false
            out.reserveCapacity(text.utf8.count)
            for b in text.utf8 {
                if isASCIIWhitespaceByte(b) { if !out.isEmpty { pending = true } }
                else { if pending { out.append(0x20) }; pending = false; out.append(b) }
            }
            return String(decoding: out, as: UTF8.self)
        }
        var result = "", pending = false
        result.reserveCapacity(text.count)
        for ch in text {
            if ch == "\u{00A0}" || ch.isWhitespace || ch.isNewline { if !result.isEmpty { pending = true } }
            else { if pending { result.append(" ") }; pending = false; result.append(ch) }
        }
        return result
    }

    @inline(__always)
    private static func withUTF8Buffer<R>(_ text: String, _ body: (UnsafeBufferPointer<UInt8>) -> R) -> R {
        if let res = text.utf8.withContiguousStorageIfAvailable(body) { return res }
        let arr = Array(text.utf8)
        return arr.withUnsafeBufferPointer(body)
    }

    @inline(__always)
    private static func isBlockCoreTag(_ packed: UInt64) -> Bool {
        switch packed {
        case 0x70, 0x646976, 0x6C69, 0x7472, 0x6831, 0x6832, 0x6833, 0x6834, 0x6835, 0x6836: true
        default: false
        }
    }

    @inline(__always)
    private static func isInlineHTMLTag(_ packed: UInt64) -> Bool {
        switch packed {
        case 0x62, 0x69, 0x75, 0x61, 0x656D, 0x737562, 0x737570,
             0x7370616E, 0x6D61726B, 0x666F6E74, 0x736D616C6C, 0x6C6162656C, 0x7374726F6E67: true
        default: false
        }
    }

    private static func processHTMLTags(_ text: String, stripTags: Bool, emitBlockNewlines: Bool) -> String {
        withUTF8Buffer(text) { buf in
            let n = buf.count
            var out: [UInt8] = [], i = 0
            out.reserveCapacity(n)
            while i < n {
                guard buf[i] == 0x3C else { out.append(buf[i]); i += 1; continue }
                var close = i + 1
                while close < n && buf[close] != 0x3E { close += 1 }
                if close == n { out.append(contentsOf: buf[i..<n]); break }
                let inner = i + 1
                if stripTags && inner == close { out.append(0x3C); out.append(0x3E); i = close + 1; continue }
                let isClosing = inner < close && buf[inner] == 0x2F, nameStart = isClosing ? inner + 1 : inner
                var p = nameStart, packed: UInt64 = 0, len = 0
                while p < close {
                    let c = buf[p], isAlpha = (0x41...0x5A).contains(c) || (0x61...0x7A).contains(c)
                    if isAlpha || (len == 1 && (0x30...0x39).contains(c)) {
                        if len < 8 { packed = (packed << 8) | UInt64(isAlpha ? (c | 0x20) : c) }
                        len += 1; p += 1
                    } else { break }
                }
                let validTag = len > 0 && (p == close || !isASCIIWordByte(buf[p]))
                let isBlockquote = len == 10 && packed == 0x626C6F636B71756F
                    && (buf[nameStart + 8] | 0x20) == 0x74 && (buf[nameStart + 9] | 0x20) == 0x65
                let isBlockCore = len <= 3 && isBlockCoreTag(packed)
                if !stripTags {
                    let isBr = !isClosing && len == 2 && packed == 0x6272
                    let isSection = len <= 7 && (packed == 0x73656374696F6E || packed == 0x61727469636C65)
                    if validTag && (isBr || isBlockquote || isBlockCore || isSection) { out.append(0x0A) }
                    else { out.append(contentsOf: buf[i...close]) }
                } else if !validTag { out.append(0x20) }
                else if !(len <= 6 && isInlineHTMLTag(packed)) {
                    let isNewline = emitBlockNewlines && ((!isClosing && len == 2 && packed == 0x6272) || (isClosing && (isBlockquote || isBlockCore)))
                    out.append(isNewline ? 0x0A : 0x20)
                }
                i = close + 1
            }
            return String(decoding: out, as: UTF8.self)
        }
    }

    private static func stripHTMLTagsFast(_ text: String, emitBlockNewlines: Bool = false) -> String {
        processHTMLTags(text, stripTags: true, emitBlockNewlines: emitBlockNewlines)
    }

    @inline(__always)
    private static func scanHTMLByteMarkers(_ text: String) -> (lt: Bool, amp: Bool, cr: Bool, blank: Bool, brace: Bool) {
        var lt = false, amp = false, cr = false, blank = false, brace = false
        var uRun = 0, prevBrace = false
        for b in text.utf8 {
            if b == 0x5F {
                uRun += 1
                if uRun >= 3 { blank = true }
                prevBrace = false
            } else {
                uRun = 0
                if b == 0x7B {
                    if prevBrace { brace = true }
                    prevBrace = true
                } else {
                    prevBrace = false
                    if b == 0x3C { lt = true } else if b == 0x26 { amp = true } else if b == 0x0D { cr = true }
                }
            }
        }
        return (lt, amp, cr, blank, brace)
    }

    private static func inferRefinedQuestionTypeFast(
        rawType: String, questionText: String, options: [QuestionOption] = [], answerCount: Int = 1
    ) -> String {
        let normalizedRaw = normalizeQuestionType(rawType)
        if normalizedRaw == "tfng" { return "tfng" }
        let cleaned = cleanWhitespace(questionText)
        if cleaned.isEmpty {
            if normalizedRaw == "mcq" && answerCount >= 2 { return "multi_mcq" }
            return !normalizedRaw.isEmpty ? normalizedRaw : (options.isEmpty ? "" : (answerCount >= 2 ? "multi_mcq" : "mcq"))
        }
        let lower = cleaned.lowercased()
        @inline(__always) func has(_ needle: String) -> Bool { lower.contains(needle) }
        @inline(__always) func hasAny(_ needles: [String]) -> Bool { needles.contains(where: has) }
        if hasAny(tfngNeedles) { return "tfng" }
        if normalizedRaw == "heading" || hasAny(headingNeedles) { return "heading" }
        if normalizedRaw == "multi_mcq" || (normalizedRaw == "mcq" && answerCount >= 2) || hasAny(multiMcqNeedles) { return "multi_mcq" }
        if normalizedRaw == "summary_word_bank" || (has("summary") && hasAny(summaryBoxNeedles))
            || (has("complete the summary") && has("write the correct letter")) { return "summary_word_bank" }
        if normalizedRaw == "map" || hasAny(mapNeedles) { return "map" }
        if normalizedRaw == "matching" || hasAny(matchingNeedles)
            || (has("from the box") && hasAny(matchingBoxFollowupNeedles)) { return "matching" }
        if normalizedRaw == "mcq" || has("choose the correct letter") { return "mcq" }
        if normalizedRaw == "short_answer" || has("answer the questions below") { return "short_answer" }
        if normalizedRaw == "gap_fill" || hasAny(gapFillNeedles) { return "gap_fill" }
        if !normalizedRaw.isEmpty { return normalizedRaw }
        return options.isEmpty ? "" : (answerCount >= 2 ? "multi_mcq" : "mcq")
    }

    private static func separateDigitBeforeBlankFast(_ text: String) -> String {
        withUTF8Buffer(text) { buf -> String? in
            let n = buf.count
            guard n >= 4 else { return nil }
            var firstHit = -1
            for i in 0..<(n - 3) where (0x30...0x39).contains(buf[i]) && buf[i + 1] == 0x5F && buf[i + 2] == 0x5F && buf[i + 3] == 0x5F {
                firstHit = i; break
            }
            guard firstHit >= 0 else { return nil }
            var out: [UInt8] = []
            out.reserveCapacity(n + 8)
            out.append(contentsOf: buf[0...firstHit]); out.append(0x20)
            for i in (firstHit + 1)..<n {
                out.append(buf[i])
                if (0x30...0x39).contains(buf[i]) && i + 3 < n && buf[i + 1] == 0x5F && buf[i + 2] == 0x5F && buf[i + 3] == 0x5F { out.append(0x20) }
            }
            return String(decoding: out, as: UTF8.self)
        } ?? text
    }

    private static func stripHTML(_ text: String, blockSeparator: String? = nil, preserveTables: Bool = false) -> String {
        guard !text.isEmpty else { return "" }
        let m = scanHTMLByteMarkers(text)
        let handleBlanks = (blockSeparator == nil) || preserveTables
        let hasResp = handleBlanks && m.brace && text.contains("{{response}}")
        let hasBlank = hasResp || (handleBlanks && m.blank)
        if blockSeparator == nil && !m.lt && !hasBlank {
            return cleanWhitespace(m.amp ? decodeHTMLEntities(text) : text)
        }
        var working = (blockSeparator != nil && m.cr) ? normalizeNewlines(text) : text
        if hasResp { working = working.replacingOccurrences(of: "{{response}}", with: "___") }
        if m.lt {
            if ["<script", "<style", "<noscript", "<template"].contains(where: { asciiContainsCaseInsensitive(working, lowerNeedle: $0) }) {
                working = regexReplace(scriptStyleBlockRegex, in: working, with: "")
            }
            if blockSeparator != nil && preserveTables && working.utf8.contains(0x3C)
                && (asciiContainsCaseInsensitive(working, lowerNeedle: "<td") || asciiContainsCaseInsensitive(working, lowerNeedle: "<th")) {
                working = regexReplace(tableRowEndRegex, in: regexReplace(tableCellSeparatorRegex, in: working, with: " | "), with: "\n")
            }
            if working.utf8.contains(0x3C) { working = stripHTMLTagsFast(working, emitBlockNewlines: blockSeparator != nil) }
        }
        if hasBlank { working = separateDigitBeforeBlankFast(working) }
        let decoded = m.amp ? decodeHTMLEntities(working) : working
        guard let sep = blockSeparator else { return cleanWhitespace(decoded) }
        return decoded.components(separatedBy: "\n").map(cleanWhitespace).filter { !$0.isEmpty }.joined(separator: sep)
    }

    private static let packedEntityTable: [UInt64: String] = [
        0x6E627370: " ", 0x656E7370: " ", 0x656D7370: " ", 0x616D70: "&", 0x6C74: "<", 0x6774: ">",
        0x71756F74: "\"", 0x61706F73: "'", 0x727371756F: "’", 0x6C7371756F: "‘",
        0x726471756F: "”", 0x6C6471756F: "“", 0x6D64617368: "—", 0x6E64617368: "–", 0x68656C6C6970: "...",
    ]

    private static func decodeHTMLEntities(_ text: String) -> String {
        guard text.utf8.contains(0x26) else { return text }
        return withUTF8Buffer(text) { buf -> String? in
            let n = buf.count
            var out: [UInt8] = [], copiedUntil = 0, i = 0
            while i < n {
                if buf[i] == 0x26 {
                    let start = i + 1
                    var scan = start
                    while scan < n && (scan - start) < 12 && buf[scan] != 0x3B && buf[scan] != 0x26 && buf[scan] >= 0x23 && buf[scan] <= 0x7A { scan += 1 }
                    if scan < n && buf[scan] == 0x3B && (scan - start) >= 2, let rep = decodeEntitySlice(buf, start: start, end: scan) {
                        if out.isEmpty { out.reserveCapacity(n) }
                        if copiedUntil < i { out.append(contentsOf: buf[copiedUntil..<i]) }
                        out.append(contentsOf: rep.utf8)
                        copiedUntil = scan + 1; i = scan + 1; continue
                    }
                }
                i += 1
            }
            guard copiedUntil > 0 else { return nil }
            if copiedUntil < n { out.append(contentsOf: buf[copiedUntil..<n]) }
            return String(decoding: out, as: UTF8.self)
        } ?? text
    }

    private static func decodeEntitySlice(_ buf: UnsafeBufferPointer<UInt8>, start: Int, end: Int) -> String? {
        let len = end - start
        if buf[start] == 0x23 {
            guard len <= 8, start + 1 < end else { return nil }
            let isHex = (buf[start + 1] == 0x78 || buf[start + 1] == 0x58) && len >= 3
            let p0 = isHex ? start + 2 : start + 1
            guard p0 < end else { return nil }
            var val: UInt32 = 0
            for k in p0..<end {
                let c = buf[k]
                let d: UInt32 = (0x30...0x39).contains(c) ? UInt32(c - 0x30)
                    : (isHex && (0x41...0x46).contains(c)) ? UInt32(c - 0x41 + 10)
                    : (isHex && (0x61...0x66).contains(c)) ? UInt32(c - 0x61 + 10) : 99
                if d == 99 { return nil }
                val = val &* (isHex ? 16 : 10) &+ d
                if val > 0x10FFFF { return nil }
            }
            return UnicodeScalar(val).map(String.init)
        }
        guard (0x41...0x5A).contains(buf[start]) || (0x61...0x7A).contains(buf[start]) else { return nil }
        if len <= 6 {
            var packed: UInt64 = 0, allLetters = true
            for k in start..<end {
                let c = buf[k]
                if (0x41...0x5A).contains(c) || (0x61...0x7A).contains(c) { packed = (packed << 8) | UInt64(c | 0x20) }
                else { allLetters = false; break }
            }
            if allLetters, let hit = packedEntityTable[packed] { return hit }
        }
        return htmlEntityMap[String(decoding: buf[start..<end], as: UTF8.self).lowercased()]
    }

    private static func normalizeContentImageURL(_ raw: String?, baseURL: String? = nil) -> String? {
        guard let abs = resolveValidatedHTTPMediaURL(raw, baseURL: baseURL, rejectHash: true)?.absoluteString else { return nil }
        let lowerAbs = abs.lowercased()
        if [".svg", ".ico"].contains(where: { lowerAbs.hasSuffix($0) || lowerAbs.contains("\($0)?") }) { return nil }
        return regexMatches(junkImageUrlRegex, in: abs) ? nil : abs
    }

    private static func extractContentImageURLs(
        fromContainers containers: [[String: Any]], extraHTMLKeys: [String] = [], baseURL: String? = nil
    ) -> [String] {
        var raw: [String] = []
        let htmlKeys = extraHTMLKeys.isEmpty ? objectiveImageHTMLKeys : (objectiveImageHTMLKeys + extraHTMLKeys)
        for c in containers {
            for k in htmlKeys {
                if let html = c.str(k), !html.isEmpty { raw.append(contentsOf: extractContentImageURLs(from: html, baseURL: baseURL)) }
            }
            for k in objectiveDirectImageURLKeys { if let u = c.str(k), !u.isEmpty { raw.append(u) } }
            for k in objectiveImageArrayKeys { if c[k] != nil { raw.append(contentsOf: c.strArr(k)) } }
        }
        return raw.isEmpty ? [] : dedupMapped(raw) { normalizeContentImageURL($0, baseURL: baseURL) }
    }

    private static func extractContentImageURLs(from html: String, baseURL: String? = nil) -> [String] {
        guard asciiContainsCaseInsensitive(html, lowerNeedle: "<img"), let regex = imgTagFullRegex else { return [] }
        return dedupMapped(regex.matches(in: html, range: NSRange(html.startIndex..., in: html))) { match in
            guard let fullRange = Range(match.range, in: html) else { return nil }
            let tag = String(html[fullRange])
            guard !regexMatches(imgAltJunkRegex, in: tag) else { return nil }
            return [imgDataSrcAttrRegex, imgSrcAttrRegex].firstMapped { rx in
                firstCapturedGroup(from: rx, in: tag).flatMap { normalizeContentImageURL(decodeHTMLEntities($0), baseURL: baseURL) }
            }
        }
    }
}
