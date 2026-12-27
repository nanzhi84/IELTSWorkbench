import CryptoKit
import Darwin
import Foundation
import os

public enum ObsLog {
    public static let subsystem = "io.github.nanzhi84.IELTSWorkbench"
    public static let database = logger(category: "Database"), observability = logger(category: "Observability")
    public static let attachments = logger(category: "Attachments"), performance = logger(category: "Performance")
    public static let capture = logger(category: "Capture"), ui = logger(category: "UI")
    public static let web = logger(category: "Web"), lifecycle = logger(category: "Lifecycle")
    public static let drills = logger(category: "ReviewDrills"), audioRecorder = logger(category: "LocalAudioRecorder")
    public static let trace = logger(category: "Trace"), cache = logger(category: "Cache")
    public static let cli = logger(category: "CLI")

    public static func logger(category: String) -> Logger { Logger(subsystem: subsystem, category: category) }
    public static func debug(_ message: String, category: String = "General") { logger(category: category).debug("\(message, privacy: .public)") }
    public static func info(_ message: String, category: String = "General") { logger(category: category).info("\(message, privacy: .public)") }
    public static func warning(_ message: String, category: String = "General") { logger(category: category).warning("\(message, privacy: .public)") }
    public static func error(_ message: String, category: String = "General") { logger(category: category).error("\(message, privacy: .public)") }
}

public enum ObsSanitizer {
    private static let redactedPlaceholder = "REDACTED"

    public static let maxInputContentLength = 32_768

    private static let sensitiveExactTokens: Set<String> = [
        "password", "passwd", "pwd", "token", "ticket", "cookie", "authorization",
        "secret", "sms_code", "verify_code", "captcha", "credit_card", "cvv",
        "api_key", "access_key", "private_key", "auth_token", "refresh_token",
        "session_token", "session_cookie", "sid", "jsessionid",
    ]

    private static let sensitiveSubstrings: [String] = [
        "password", "passwd", "token", "ticket", "cookie", "authorization",
        "secret", "sms_code", "verify_code", "captcha", "credit_card", "cvv",
        "api_key", "access_key", "private_key", "auth_token", "refresh_token",
        "session_token", "session_cookie",
    ]

    private static let fallbackQuerySecretRegex = DataDomainUtil.rx(
        #"([?&#][^=&#]*?(?:password|passwd|pwd|token|ticket|cookie|authorization|secret|sms_code|verify_code|captcha|credit_card|cvv|api_key|access_key|private_key|auth_token|refresh_token|session_token|session_cookie|sid|jsessionid)[^=&#]*)=([^&#]*)"#,
        [.caseInsensitive]
    )

    private static let urlInTextRegex = DataDomainUtil.rx(
        #"https?://[^\s"'<>)\]}]+"#,
        [.caseInsensitive]
    )

    private static let relativeURLInTextRegex = DataDomainUtil.rx(
        #"(?:^|(?<=[\s"'(\[{=]))(?:/[^\s"'<>)\]}?#]*|[A-Za-z0-9._~/-]*)[?#][^\s"'<>)\]}]+"#
    )

    private static let bearerTokenRegex = DataDomainUtil.rx(
        #"\b(Bearer)\s+[A-Za-z0-9._~+/=-]{6,}"#,
        [.caseInsensitive]
    )

    private static let kvSecretRegex = DataDomainUtil.rx(
        #"(?i)\b((?:[a-z0-9_.-]*?(?:password|passwd|token|ticket|cookie|authorization|secret|sms_code|verify_code|captcha|credit_card|cvv|api[_-]?key|access[_-]?key|private[_-]?key|auth[_-]?token|refresh[_-]?token|session[_-]?token|session[_-]?cookie))|(?:pwd|sid|jsessionid))\s*([:=])\s*("[^"]*"|'[^']*'|[^\s,;}\]&#"']+)"#
    )

    private static let emailRegex = DataDomainUtil.rx(
        #"\b[A-Za-z0-9._%+-]+@[A-Za-z0-9.-]+\.[A-Za-z]{2,}\b"#
    )

    private static let cnPhoneRegex = DataDomainUtil.rx(
        #"(?<![0-9])1[3-9]\d{9}(?![0-9])"#
    )

    public static func isSensitiveParameterName(_ rawName: String) -> Bool {
        let lower = rawName.lowercased()
        guard !lower.isEmpty else { return false }
        if sensitiveExactTokens.contains(lower) { return true }
        for sub in sensitiveSubstrings where lower.contains(sub) { return true }
        let tokens = splitIdentifierTokens(rawName)
        return tokens.contains { sensitiveExactTokens.contains($0) }
    }

    private static func splitIdentifierTokens(_ name: String) -> [String] {
        var tokens: [String] = []
        var current = ""
        var prevWasLowerOrDigit = false
        for scalar in name.unicodeScalars {
            let v = scalar.value
            if v == 0x5F || v == 0x2D || v == 0x2E || v == 0x20 || v == 0x5B || v == 0x5D {
                if !current.isEmpty {
                    tokens.append(current.lowercased())
                    current.removeAll(keepingCapacity: true)
                }
                prevWasLowerOrDigit = false
                continue
            }
            let isUpper = (v >= 0x41 && v <= 0x5A)
            if isUpper && prevWasLowerOrDigit && !current.isEmpty {
                tokens.append(current.lowercased())
                current.removeAll(keepingCapacity: true)
            }
            current.unicodeScalars.append(scalar)
            prevWasLowerOrDigit = (v >= 0x61 && v <= 0x7A) || (v >= 0x30 && v <= 0x39)
        }
        if !current.isEmpty { tokens.append(current.lowercased()) }
        return tokens
    }

    private static func sanitizeQueryFragment(_ fragment: String) -> String {
        guard fragment.contains("=") else { return fragment }
        let parts = fragment.split(separator: "&", omittingEmptySubsequences: false)
        var changed = false
        let sanitized = parts.map { part -> String in
            guard let eqIdx = part.firstIndex(of: "=") else { return String(part) }
            let key = String(part[..<eqIdx])
            let decodedKey = key.removingPercentEncoding ?? key
            guard isSensitiveParameterName(decodedKey) else { return String(part) }
            changed = true
            return "\(key)=\(redactedPlaceholder)"
        }
        return changed ? sanitized.joined(separator: "&") : fragment
    }

    public static func sanitizeURL(_ rawURL: String) -> String {
        let trimmed = DataDomainUtil.trimWS(rawURL)
        guard !trimmed.isEmpty else { return rawURL }
        if !trimmed.contains("?") && !trimmed.contains("#") && !trimmed.contains("@") {
            return rawURL
        }
        if var comps = URLComponents(string: trimmed) {
            var changed = false
            if let user = comps.user, user != redactedPlaceholder {
                comps.user = redactedPlaceholder
                changed = true
            }
            if let password = comps.password, password != redactedPlaceholder {
                comps.password = redactedPlaceholder
                changed = true
            }
            if var items = comps.queryItems, !items.isEmpty {
                for idx in items.indices {
                    if isSensitiveParameterName(items[idx].name), items[idx].value != redactedPlaceholder {
                        items[idx].value = redactedPlaceholder
                        changed = true
                    }
                }
                if changed { comps.queryItems = items }
            }
            if let fragment = comps.fragment, !fragment.isEmpty {
                let sanitizedFrag = sanitizeQueryFragment(fragment)
                if sanitizedFrag != fragment {
                    comps.fragment = sanitizedFrag
                    changed = true
                }
            }
            if !changed { return rawURL }
            if let rebuilt = comps.string, !rebuilt.isEmpty { return rebuilt }
        }
        guard let rx = fallbackQuerySecretRegex else { return rawURL }
        return DataDomainUtil.replaceMatches(rx, in: trimmed, with: "$1=\(redactedPlaceholder)")
    }

    private static func sanitizeURLMatches(using regex: NSRegularExpression?, in text: String) -> String {
        guard let regex else { return text }
        let matches = DataDomainUtil.matches(regex, in: text)
        guard !matches.isEmpty else { return text }
        var mutable = text as NSString
        var changed = false
        for match in matches.reversed() {
            let rawURL = mutable.substring(with: match.range)
            let cleanURL = sanitizeURL(rawURL)
            if cleanURL != rawURL {
                mutable = mutable.replacingCharacters(in: match.range, with: cleanURL) as NSString
                changed = true
            }
        }
        return changed ? (mutable as String) : text
    }

    public static func sanitizeText(_ text: String, maxLength: Int = 512) -> String {
        guard !text.isEmpty else { return "" }
        var out = text
        if out.contains("://") {
            out = sanitizeURLMatches(using: urlInTextRegex, in: out)
        }
        if out.contains("?") || out.contains("#") {
            out = sanitizeURLMatches(using: relativeURLInTextRegex, in: out)
        }
        out = DataDomainUtil.replaceMatches(bearerTokenRegex, in: out, with: "$1 \(redactedPlaceholder)")
        out = DataDomainUtil.replaceMatches(kvSecretRegex, in: out, with: "$1$2\(redactedPlaceholder)")
        out = DataDomainUtil.replaceMatches(emailRegex, in: out, with: "[REDACTED_EMAIL]")
        out = DataDomainUtil.replaceMatches(cnPhoneRegex, in: out, with: "[REDACTED_PHONE]")
        if maxLength > 0 && out.count > maxLength {
            if maxLength <= 3 {
                return String(out.prefix(maxLength))
            }
            return String(out.prefix(maxLength - 1)) + "…"
        }
        return out
    }

    public static func sanitizeOptionalText(_ text: String?, maxLength: Int = 512) -> String? {
        text.map { sanitizeText($0, maxLength: maxLength) }
    }

    public static func capLearningContent(_ text: String, maxLength: Int = maxInputContentLength) -> String {
        guard maxLength > 0, text.count > maxLength else { return text }
        return String(text.prefix(maxLength))
    }

    public static func sha256Hex(_ text: String) -> String {
        let digest = SHA256.hash(data: Data(text.utf8))
        return digest.map { String(format: "%02x", $0) }.joined()
    }

    private static let callStackMaxLength = 8192
    private static let structuredJSONArrayMetaKeys: Set<String> = [
        "media_failures",
        "recent_bridge_errors",
    ]
    private static let structuredJSONArrayMaxItems = 10
    private static let structuredJSONArrayMaxLength = 4096

    private static let fastPathSensitiveMarkers: [String] = [
        "pass", "pwd", "token", "ticket", "cookie", "auth", "secret",
        "sms_code", "verify_code", "captcha", "credit_card", "cvv",
        "api_key", "api-key", "apikey",
        "access_key", "access-key", "accesskey",
        "private_key", "private-key", "privatekey",
        "sid", "jsessionid", "bearer",
    ]

    private static func maxTextLength(forMetaKeyLower lowerKey: String) -> Int {
        lowerKey == "call_stack_tree" ? callStackMaxLength : 512
    }

    private static func canUseCleanMetaJSONFastPath(_ trimmed: String) -> Bool {
        let utf8 = trimmed.utf8
        guard utf8.count <= 512, utf8.first == 0x7B, utf8.last == 0x7D else { return false }
        var consecutiveDigits = 0
        for b in utf8 {
            if b == 0x40 || b == 0x3F || b == 0x23 || b == 0x5C || b == 0x0A || b == 0x0D {
                return false
            }
            if b >= 0x30 && b <= 0x39 {
                consecutiveDigits += 1
                if consecutiveDigits >= 11 { return false }
            } else {
                consecutiveDigits = 0
            }
        }
        let lower = trimmed.lowercased()
        for marker in fastPathSensitiveMarkers where lower.contains(marker) {
            return false
        }
        return true
    }

    public static func sanitizeMetaDictionary(_ meta: [String: String]?) -> [String: String]? {
        guard let meta, !meta.isEmpty else { return meta }
        var out: [String: String]?
        for (k, v) in meta {
            let lower = k.lowercased()
            let replacement: String
            if isURLMetaKey(lower) { replacement = sanitizeURL(v) }
            else if isSensitiveParameterName(k) { replacement = redactedPlaceholder }
            else if isStructuredJSONArrayMetaKey(lower) { replacement = sanitizeStructuredJSONArrayString(v, keyLower: lower) }
            else { replacement = sanitizeText(v, maxLength: maxTextLength(forMetaKeyLower: lower)) }
            if replacement != v {
                if out == nil { out = meta }
                out?[k] = replacement
            }
        }
        return out ?? meta
    }

    private static func isURLMetaKey(_ lowerKey: String) -> Bool {
        lowerKey == "url" || lowerKey == "source_url" || lowerKey.hasSuffix("_url")
    }

    private static func isStructuredJSONArrayMetaKey(_ lowerKey: String) -> Bool {
        structuredJSONArrayMetaKeys.contains(lowerKey)
    }

    private static func encodeCompactJSONArray(_ array: [Any]) -> (data: Data, string: String)? {
        guard JSONSerialization.isValidJSONObject(array),
              let data = try? JSONSerialization.data(
                  withJSONObject: array, options: [.sortedKeys, .withoutEscapingSlashes]
              ),
              let encoded = String(data: data, encoding: .utf8)
        else { return nil }
        return (data, encoded)
    }

    private static func sanitizeStructuredJSONArrayString(_ raw: String, keyLower: String) -> String {
        let trimmed = DataDomainUtil.trimWS(raw)
        guard trimmed.first == "[", trimmed.last == "]",
              let data = trimmed.data(using: .utf8),
              let parsed = try? JSONSerialization.jsonObject(with: data),
              let rawArray = parsed as? [Any]
        else {
            return sanitizeText(raw, maxLength: 512)
        }
        let boundedRaw = rawArray.count > structuredJSONArrayMaxItems
            ? Array(rawArray.prefix(structuredJSONArrayMaxItems))
            : rawArray
        var sanitized = sanitizeJSONArray(boundedRaw, keyLower: keyLower, allowStructuredArrayStrings: false)
        if let encoded = encodeCompactJSONArray(sanitized), encoded.data.count <= structuredJSONArrayMaxLength {
            return encoded.string
        }
        while !sanitized.isEmpty {
            sanitized.removeLast()
            if let encoded = encodeCompactJSONArray(sanitized), encoded.data.count <= structuredJSONArrayMaxLength {
                return encoded.string
            }
        }
        return "[]"
    }

    private static func sanitizeJSONDictionary(
        _ dict: [String: Any], allowStructuredArrayStrings: Bool = true
    ) -> [String: Any] {
        var out = dict
        for (k, v) in dict {
            let lower = k.lowercased()
            if isURLMetaKey(lower), let str = v as? String {
                let replacement = sanitizeURL(str)
                if replacement != str {
                    out[k] = replacement
                }
            } else if isSensitiveParameterName(k) {
                if (v as? String) != redactedPlaceholder {
                    out[k] = redactedPlaceholder
                }
            } else if let str = v as? String {
                let replacement: String
                if allowStructuredArrayStrings && isStructuredJSONArrayMetaKey(lower) {
                    replacement = sanitizeStructuredJSONArrayString(str, keyLower: lower)
                } else {
                    replacement = sanitizeText(str, maxLength: maxTextLength(forMetaKeyLower: lower))
                }
                if replacement != str {
                    out[k] = replacement
                }
            } else if let nestedDict = v as? [String: Any] {
                out[k] = sanitizeJSONDictionary(nestedDict, allowStructuredArrayStrings: allowStructuredArrayStrings)
            } else if let nestedArray = v as? [Any] {
                out[k] = sanitizeJSONArray(nestedArray, keyLower: lower, allowStructuredArrayStrings: allowStructuredArrayStrings)
            }
        }
        return out
    }

    private static func sanitizeJSONArray(
        _ array: [Any], keyLower: String, allowStructuredArrayStrings: Bool = true
    ) -> [Any] {
        let treatAsURL = isURLMetaKey(keyLower) || keyLower == "urls" || keyLower.hasSuffix("_urls")
        return array.map { elem in
            if let str = elem as? String {
                return treatAsURL ? sanitizeURL(str) : sanitizeText(str, maxLength: 512)
            } else if let nestedDict = elem as? [String: Any] {
                return sanitizeJSONDictionary(nestedDict, allowStructuredArrayStrings: allowStructuredArrayStrings)
            } else if let nestedArray = elem as? [Any] {
                return sanitizeJSONArray(nestedArray, keyLower: keyLower, allowStructuredArrayStrings: allowStructuredArrayStrings)
            }
            return elem
        }
    }

    public static func sanitizeMetaJSON(_ raw: String?) -> String? {
        guard let raw else { return nil }
        let trimmed = DataDomainUtil.trimWS(raw)
        guard !trimmed.isEmpty, trimmed != "{}" else { return nil }
        if trimmed.first == "{", trimmed.last == "}",
           DataDomainUtil.trimWS(String(trimmed.dropFirst().dropLast())).isEmpty
        {
            return nil
        }
        if canUseCleanMetaJSONFastPath(trimmed) {
            return trimmed
        }
        if let data = trimmed.data(using: .utf8),
           let parsed = try? JSONSerialization.jsonObject(with: data)
        {
            if let dict = parsed as? [String: Any] {
                guard !dict.isEmpty else { return nil }
                let sanitized = sanitizeJSONDictionary(dict)
                if JSONSerialization.isValidJSONObject(sanitized),
                   let compact = try? JSONSerialization.data(
                       withJSONObject: sanitized, options: [.sortedKeys, .withoutEscapingSlashes]
                   ),
                   let encoded = String(data: compact, encoding: .utf8)
                {
                    return encoded
                }
            } else if let array = parsed as? [Any] {
                let sanitized = sanitizeJSONArray(array, keyLower: "")
                if JSONSerialization.isValidJSONObject(sanitized),
                   let compact = try? JSONSerialization.data(
                       withJSONObject: sanitized, options: [.sortedKeys, .withoutEscapingSlashes]
                   ),
                   let encoded = String(data: compact, encoding: .utf8)
                {
                    return encoded
                }
            }
        }
        let fallback = sanitizeText(trimmed, maxLength: 512)
        return fallback.isEmpty ? nil : fallback
    }
}

public enum ObsTimestamp {
    public static func nowISO8601() -> String {
        var tv = timeval()
        gettimeofday(&tv, nil)
        return formatEpoch(seconds: tv.tv_sec, milliseconds: Int(tv.tv_usec / 1000))
    }

    public static func formatISO8601(_ date: Date) -> String {
        let interval = date.timeIntervalSince1970
        let wholeSec = floor(interval)
        let ms = max(0, min(999, Int(((interval - wholeSec) * 1000.0).rounded())))
        return formatEpoch(seconds: time_t(wholeSec), milliseconds: ms)
    }

    public static func parseISO8601(_ raw: String) -> Date? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        let withFractional = ISO8601DateFormatter()
        withFractional.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        if let date = withFractional.date(from: trimmed) {
            return date
        }
        let basic = ISO8601DateFormatter()
        basic.formatOptions = [.withInternetDateTime]
        return basic.date(from: trimmed)
    }

    public static func formatSQLiteLocalTime(_ date: Date) -> String {
        var sec = time_t(floor(date.timeIntervalSince1970))
        var t = tm()
        localtime_r(&sec, &t)
        let y = Int(t.tm_year) + 1900
        let mo = Int(t.tm_mon) + 1
        let d = Int(t.tm_mday)
        @inline(__always) func dig(_ v: Int) -> UInt8 { UInt8(48 + max(0, v) % 10) }
        return String(decoding: [
            dig(y / 1000), dig(y / 100), dig(y / 10), dig(y), 45,
            dig(mo / 10), dig(mo), 45, dig(d / 10), dig(d), 32,
            dig(Int(t.tm_hour) / 10), dig(Int(t.tm_hour)), 58,
            dig(Int(t.tm_min) / 10), dig(Int(t.tm_min)), 58,
            dig(Int(t.tm_sec) / 10), dig(Int(t.tm_sec)),
        ], as: UTF8.self)
    }

    public static func sqliteLocalTimeString(fromISO8601 raw: String) -> String {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let date = parseISO8601(trimmed) else { return trimmed }
        return formatSQLiteLocalTime(date)
    }

    private static func formatEpoch(seconds: time_t, milliseconds: Int) -> String {
        var sec = seconds
        var t = tm()
        gmtime_r(&sec, &t)
        let y = Int(t.tm_year) + 1900
        let mo = Int(t.tm_mon) + 1
        let d = Int(t.tm_mday)
        let ms = max(0, min(999, milliseconds))
        @inline(__always) func dig(_ v: Int) -> UInt8 { UInt8(48 + v % 10) }
        return String(decoding: [
            dig(y / 1000), dig(y / 100), dig(y / 10), dig(y), 45,
            dig(mo / 10), dig(mo), 45, dig(d / 10), dig(d), 84,
            dig(Int(t.tm_hour) / 10), dig(Int(t.tm_hour)), 58,
            dig(Int(t.tm_min) / 10), dig(Int(t.tm_min)), 58,
            dig(Int(t.tm_sec) / 10), dig(Int(t.tm_sec)), 46,
            dig(ms / 100), dig(ms / 10), dig(ms), 90,
        ], as: UTF8.self)
    }
}

public enum ObsCompactJSON {
    private static let threadEncoderKey = "io.github.nanzhi84.IELTSWorkbench.ObsCompactJSON.encoder"

    private static func threadLocalEncoder() -> JSONEncoder {
        let dict = Thread.current.threadDictionary
        if let existing = dict[threadEncoderKey] as? JSONEncoder {
            return existing
        }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        dict[threadEncoderKey] = encoder
        return encoder
    }

    public static func encode<T: Encodable>(_ value: T) -> String? {
        (try? threadLocalEncoder().encode(value)).flatMap { String(data: $0, encoding: .utf8) }
    }

    public static func encodeDictionary(_ dict: [String: String]?) -> String? {
        guard let dict, !dict.isEmpty else { return nil }
        return encode(dict)
    }

    public static func mergingMeta(
        _ base: [String: String]?, trace: ObsTraceContext? = nil, extra: [String: String]? = nil
    ) -> [String: String]? {
        let hasExtra = extra?.isEmpty == false
        if !hasExtra && trace == nil { return base?.isEmpty == true ? nil : base }
        if base?.isEmpty != false && !hasExtra { return trace?.metaFields() }
        var merged = base ?? [:]
        if let extra { for (k, v) in extra { merged[k] = v } }
        if let trace { for (k, v) in trace.metaFields() { merged[k] = v } }
        return merged.isEmpty ? nil : merged
    }

    public static func normalizeOptionalMetaJSON(_ raw: String?) -> String? {
        ObsSanitizer.sanitizeMetaJSON(raw)
    }

    public static func redundantUIEventMetaKeys(for eventType: String) -> Set<String> {
        switch eventType {
        case ObsUIEventType.tabSwitch.rawValue: ["prev_duration_ms", "dwell_ms", "last_tab"]
        case ObsUIEventType.clipRecall.rawValue: ["clip_id"]
        case ObsUIEventType.dictLookup.rawValue: ["lookup_ms"]
        case ObsUIEventType.testOpen.rawValue, ObsUIEventType.testLeave.rawValue: ["record_id"]
        default: []
        }
    }

    public static func sanitizeUIEventMetaDictionary(_ dict: [String: String]?, eventType: String) -> [String: String]? {
        guard var dict, !dict.isEmpty else { return nil }
        for key in redundantUIEventMetaKeys(for: eventType) { dict.removeValue(forKey: key) }
        return dict.isEmpty ? nil : dict
    }

    public static func normalizeUIEventMetaJSON(_ raw: String?, eventType: String) -> String? {
        guard let normalized = normalizeOptionalMetaJSON(raw) else { return nil }
        let redundant = redundantUIEventMetaKeys(for: eventType)
        guard !redundant.isEmpty, let data = normalized.data(using: .utf8),
              var obj = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
        else { return normalized }
        var removedAny = false
        for key in redundant where obj.removeValue(forKey: key) != nil { removedAny = true }
        guard removedAny else { return normalized }
        if obj.isEmpty { return nil }
        guard JSONSerialization.isValidJSONObject(obj),
              let compact = try? JSONSerialization.data(withJSONObject: obj, options: [.sortedKeys, .withoutEscapingSlashes]),
              let encoded = String(data: compact, encoding: .utf8)
        else { return normalized }
        return encoded
    }
}

public enum ObsUIEventType: String, Codable, CaseIterable, Hashable, Sendable {
    case tabSwitch = "tab_switch", testOpen = "test_open", testLeave = "test_leave", partSwitch = "part_switch"
    case questionClick = "question_click", transcriptBlockClick = "transcript_block_click"
    case clipOpen = "clip_open", clipRecall = "clip_recall", dictLookup = "dict_lookup"
    case practiceNav = "practice_nav", windowFocus = "window_focus"
    case captureSheetOpen = "capture_sheet_open", captureQueued = "capture_queued"
    case clipSave = "clip_save", clipAction = "clip_action", sprintSession = "sprint_session"
    case reviewAction = "review_action", dashboardAction = "dashboard_action", uiError = "ui_error"
    case webHealth = "web_health", authState = "auth_state", mediaGate = "media_gate"
    case memoryPurge = "memory_purge", hotkeyAction = "hotkey_action"
    case drillSession = "drill_session", drillAttempt = "drill_attempt", audioRecording = "audio_recording"
    case drillSync = "drill_sync", drillGrade = "drill_grade"
    case screenImpression = "screen_impression", funnelTransition = "funnel_transition"
    case optimisticUpdate = "optimistic_update", edgeState = "edge_state", errorRecovery = "error_recovery"
    case captureDedup = "capture_dedup", settingsChange = "settings_change"
    case uiClick = "ui_click", menuAction = "menu_action"
    case webClick = "web_click", webRoute = "web_route", webSubmit = "web_submit"
}

public enum ObsAudioEventAction: String, Codable, CaseIterable, Hashable, Sendable {
    case play, resume, pause, stop, complete, seek, retry
    case replayFromEnd = "replay_from_end"
    case skipBackward = "skip_backward", skipForward = "skip_forward"
    case scrubStart = "scrub_start", scrubCommit = "scrub_commit", scrubCancel = "scrub_cancel"
    case markerClick = "marker_click", rateChange = "rate_change"
    case loadError = "load_error", trackSwitch = "track_switch"
}

public enum ObsAudioTrigger: String, Codable, CaseIterable, Hashable, Sendable {
    case playButton = "play_button", seek, replay, questionReplay = "question_replay"
    case markerTick = "marker_tick", blockClick = "block_click", rateChange = "rate_change"
}

public enum ObsCaptureOutcome: String, Codable, CaseIterable, Hashable, Sendable {
    case saved, upgraded, incomplete, skippedDuplicate = "skipped_duplicate"
    case parseError = "parse_error", mediaFailed = "media_failed"
    case cancelledSuperseded = "cancelled_superseded", userDismissed = "user_dismissed"
    public var isFailure: Bool { self == .incomplete || self == .parseError || self == .mediaFailed }
}

public enum ObsPerfSampleKind: String, Codable, CaseIterable, Hashable, Sendable {
    case launch, fluidity, memory, cpu, energy, disk, stability, database, capture, cache, trace
}

public enum ObsPerfMetricName {
    public static let preMainMs = "pre_main_ms", didFinishLaunchingMs = "did_finish_launching_ms"
    public static let dbOpenMs = "db_open_ms", initialQueryMs = "initial_query_ms"
    public static let firstFrameMs = "first_frame_ms", ttiMs = "tti_ms", warmResumeMs = "warm_resume_ms"
    public static let hangMs = "hang_ms", hitchMs = "hitch_ms", hitchCount = "hitch_count"
    public static let navSwitchMs = "nav_switch_ms", viewRenderMs = "view_render_ms", scrollHitchMs = "scroll_hitch_ms"
    public static let optimisticCommitMs = "optimistic_commit_ms", optimisticRollbackMs = "optimistic_rollback_ms"
    public static let optimisticRollbackCount = "optimistic_rollback_count"
    public static let physFootprintBytes = "phys_footprint_bytes", compressedBytes = "compressed_bytes"
    public static let peakFootprintBytes = "peak_footprint_bytes", activeCpuPct = "active_cpu_pct"
    public static let threadCount = "thread_count", idleWakeupsPerS = "idle_wakeups_per_s"
    public static let thermalState = "thermal_state", diskWritesBytes = "disk_writes_bytes"
    public static let crashCount = "crash_count", hangCount = "hang_count", abnormalExitCount = "abnormal_exit_count"
    public static let metrickitPeakFootprintBytes = "metrickit_peak_footprint_bytes"
    public static let metrickitDiskWritesBytes = "metrickit_disk_writes_bytes"
    public static let metrickitPendingDraftsDropped = "metrickit_pending_drafts_dropped"
    public static let metrickitLaunchFirstDrawMs = "metrickit_launch_first_draw_ms"
    public static let metrickitLaunchResumeMs = "metrickit_launch_resume_ms"
    public static let metrickitExtendedLaunchMs = "metrickit_extended_launch_ms"
    public static let metrickitHangTimeMs = "metrickit_hang_time_ms"
    public static let diskWritesDeltaBytes = "disk_writes_delta_bytes", webkitPhysFootprintBytes = "webkit_phys_footprint_bytes"
    public static let slowQueryMs = "slow_query_ms", dbBusyRetries = "db_busy_retries"
    public static let dbQueryMs = "db_query_ms", dbTransactionMs = "db_transaction_ms", dbCheckpointMs = "db_checkpoint_ms"
    public static let dbWalGrowthBytes = "db_wal_growth_bytes", dbFileGrowthBytes = "db_file_growth_bytes"
    public static let preparedStmtHitRate = "prepared_stmt_hit_rate", readCacheHitRate = "read_cache_hit_rate"
    public static let mediaCacheHitRate = "media_cache_hit_rate"
    public static let bridgeExtractMs = "bridge_extract_ms", parseMs = "parse_ms", mediaDownloadMs = "media_download_ms"
    public static let dedupCheckMs = "dedup_check_ms", dbCommitMs = "db_commit_ms", captureTotalMs = "capture_total_ms"
    public static let captureDupSuppressedCount = "capture_dup_suppressed_count", captureUpgradeCount = "capture_upgrade_count"
    public static let obsDroppedOverflow = "obs_dropped_overflow", obsFailedFlush = "obs_failed_flush"
    public static let obsFlushMs = "obs_flush_ms", obsBackpressureCount = "obs_backpressure_count"
    public static let spanDurationMs = "span_duration_ms", renderMs = "render_ms"
    public static let audioLoadMs = "audio_load_ms", imageLoadMs = "image_load_ms", purgeReclaimedBytes = "purge_reclaimed_bytes"
    public static let drillEvalMs = "drill_eval_ms", recordingStartMs = "recording_start_ms", recordingStopMs = "recording_stop_ms"

    public static func cacheHitRateMetricName(for cacheName: String) -> String {
        switch cacheName {
        case "prepared_statement", preparedStmtHitRate, "prepared_statement_hit_rate":
            return preparedStmtHitRate
        case "read_cache", readCacheHitRate:
            return readCacheHitRate
        case "media_cache", mediaCacheHitRate:
            return mediaCacheHitRate
        default:
            return cacheName.hasSuffix("_hit_rate") ? cacheName : "\(cacheName)_hit_rate"
        }
    }
}

public enum ObsTraceID {
    private static let hexChars: [UInt8] = Array("0123456789abcdef".utf8)

    public static func newTraceId() -> String {
        "tr_" + randomHex(bytes: 8)
    }

    public static func newSpanId() -> String {
        "sp_" + randomHex(bytes: 6)
    }

    private static func randomHex(bytes count: Int) -> String {
        var value = UInt64.random(in: 0...UInt64.max)
        var out = [UInt8]()
        out.reserveCapacity(count * 2)
        for _ in 0..<count {
            let b = UInt8(value & 0xFF)
            out.append(hexChars[Int(b >> 4)])
            out.append(hexChars[Int(b & 0x0F)])
            value >>= 8
        }
        return String(decoding: out, as: UTF8.self)
    }
}

public struct ObsTraceContext: Codable, Equatable, Hashable, Sendable {
    public let traceId: String
    public let spanId: String
    public let parentSpanId: String?

    public init(traceId: String = ObsTraceID.newTraceId(), spanId: String = ObsTraceID.newSpanId(), parentSpanId: String? = nil) {
        self.traceId = DataDomainUtil.nonEmpty(traceId) ?? ObsTraceID.newTraceId()
        self.spanId = DataDomainUtil.nonEmpty(spanId) ?? ObsTraceID.newSpanId()
        self.parentSpanId = DataDomainUtil.nonEmpty(parentSpanId)
    }

    public static func root() -> ObsTraceContext {
        ObsTraceContext(traceId: ObsTraceID.newTraceId(), spanId: ObsTraceID.newSpanId(), parentSpanId: nil)
    }

    public func child() -> ObsTraceContext {
        ObsTraceContext(traceId: traceId, spanId: ObsTraceID.newSpanId(), parentSpanId: spanId)
    }

    public func metaFields() -> [String: String] {
        var out: [String: String] = ["trace_id": traceId, "span_id": spanId]
        if let parentSpanId, !parentSpanId.isEmpty { out["parent_span_id"] = parentSpanId }
        return out
    }
}

public enum ObsSpanKind: String, Codable, CaseIterable, Hashable, Sendable {
    case uiAction = "ui_action"
    case navigation
    case viewRender = "view_render"
    case dbQuery = "db_query"
    case captureStage = "capture_stage"
    case media, audio, drill
    case optimisticUpdate = "optimistic_update"
    case cache, custom

    public var defaultPerfSampleKind: ObsPerfSampleKind {
        switch self {
        case .uiAction, .navigation, .viewRender, .audio, .optimisticUpdate:
            return .fluidity
        case .dbQuery:
            return .database
        case .captureStage, .media:
            return .capture
        case .cache:
            return .cache
        case .drill, .custom:
            return .trace
        }
    }
}

public enum ObsSpanStatus: String, Codable, CaseIterable, Hashable, Sendable {
    case ok, error, cancelled
    case rolledBack = "rolled_back"
    case skippedDuplicate = "skipped_duplicate"
}

public struct ObsCompletedSpan: Codable, Equatable, Hashable, Sendable {
    public let trace_id, span_id: String
    public let parent_span_id: String?
    public let name, kind, status, started_at: String
    public let duration_ms: Double
    public let attributes: [String: String]?

    public init(
        trace_id: String, span_id: String, parent_span_id: String? = nil, name: String, kind: String,
        status: String = ObsSpanStatus.ok.rawValue, started_at: String = ObsTimestamp.nowISO8601(),
        duration_ms: Double, attributes: [String: String]? = nil
    ) {
        (self.trace_id, self.span_id, self.parent_span_id, self.name, self.kind, self.status, self.started_at, self.attributes) =
            (trace_id, span_id, parent_span_id, name, kind, status, started_at, attributes)
        self.duration_ms = duration_ms.isFinite ? max(0, (duration_ms * 1000.0).rounded() / 1000.0) : 0
    }
}

public enum ObsFunnelStage: String, Codable, CaseIterable, Hashable, Sendable {
    case dashboard, practice, capture, review, drill, clips, settings, clipSprint = "clip_sprint"
}

public enum ObsEdgeStateKind: String, Codable, CaseIterable, Hashable, Sendable {
    case emptyDB = "empty_db", emptyFilter = "empty_filter", untestedSkill = "untested_skill"
    case zeroPendingReview = "zero_pending_review", allGoalsMet = "all_goals_met", ungradedWaiting = "ungraded_waiting"
    case offlineOrNetwork = "offline_or_network", authRequired = "auth_required", permissionDenied = "permission_denied"
    case mediaMissing = "media_missing", mediaFallback = "media_fallback", capturePartial = "capture_partial"
    case captureDuplicate = "capture_duplicate", recordingTooShort = "recording_too_short"
}

public enum ObsErrorCategory: String, Codable, CaseIterable, Hashable, Sendable {
    case database, capture, network, auth, media, audio, permission, validation, storage, unknown
    case optimisticRollback = "optimistic_rollback"
}

public enum ObsRecoveryAction: String, Codable, CaseIterable, Hashable, Sendable {
    case retry, dismiss, rollback, reauth, fallback, reloadWeb = "reload_web"
    case openSettings = "open_settings", resetFilter = "reset_filter", manualInspect = "manual_inspect"
}

public enum ObsOptimisticOutcome: String, Codable, CaseIterable, Hashable, Sendable {
    case committed, superseded, rolledBack = "rolled_back"
}

public enum ObsCaptureStage: String, Codable, CaseIterable, Hashable, Sendable {
    case bridgeExtract = "bridge_extract", parse, dedupCheck = "dedup_check"
    case mediaDownload = "media_download", dbCommit = "db_commit", total

    public var metricName: String {
        switch self {
        case .bridgeExtract: ObsPerfMetricName.bridgeExtractMs
        case .parse: ObsPerfMetricName.parseMs
        case .dedupCheck: ObsPerfMetricName.dedupCheckMs
        case .mediaDownload: ObsPerfMetricName.mediaDownloadMs
        case .dbCommit: ObsPerfMetricName.dbCommitMs
        case .total: ObsPerfMetricName.captureTotalMs
        }
    }
}

public enum ObsDedupOutcome: String, Codable, CaseIterable, Hashable, Sendable {
    case newRecord = "new_record", skippedDuplicate = "skipped_duplicate", upgradedInPlace = "upgraded_in_place"
    case rejectedLowerQuality = "rejected_lower_quality"
}

public struct ObsSlowQueryRecord: Codable, Equatable, Hashable, Sendable {
    public let ts: String
    public let duration_ms: Double
    public let sql_preview: String
    public let is_transaction: Bool
    public let trace_id: String?

    public init(
        ts: String = ObsTimestamp.nowISO8601(), duration_ms: Double,
        sql_preview: String, is_transaction: Bool = false, trace_id: String? = nil
    ) {
        self.ts = ts
        self.duration_ms = duration_ms.isFinite ? max(0, (duration_ms * 1000.0).rounded() / 1000.0) : 0
        self.sql_preview = ObsSanitizer.sanitizeText(DataDomainUtil.collapseWhitespace(sql_preview), maxLength: 160)
        self.is_transaction = is_transaction
        self.trace_id = trace_id
    }
}

public struct ObsCacheTelemetrySnapshot: Codable, Equatable, Hashable, Sendable {
    public let cache_name: String
    public let hits, misses, evictions: Int64
    public let hit_rate: Double

    public init(cache_name: String, hits: Int64, misses: Int64, evictions: Int64 = 0) {
        (self.cache_name, self.hits, self.misses, self.evictions) = (cache_name, max(0, hits), max(0, misses), max(0, evictions))
        let total = self.hits + self.misses
        self.hit_rate = total > 0 ? ((Double(self.hits) / Double(total)) * 10_000.0).rounded() / 10_000.0 : 0
    }
}

public struct ObsQueryAndCacheSnapshot: Codable, Equatable, Hashable, Sendable {
    public let total_queries, slow_query_count: Int64
    public let max_query_ms, avg_query_ms: Double
    public let total_transactions, slow_transaction_count: Int64
    public let max_transaction_ms: Double
    public let caches: [ObsCacheTelemetrySnapshot]
    public let recent_slow_queries: [ObsSlowQueryRecord]
}

public final class ObsQueryRuntimeTracker: @unchecked Sendable {
    public static let shared = ObsQueryRuntimeTracker()

    private static let shardCount = 8
    private static let shardMask = shardCount - 1

    private struct CacheCounter {
        var hits: Int64 = 0, misses: Int64 = 0, evictions: Int64 = 0
        var touched = false
        @inline(__always) mutating func record(hit: Bool, eviction: Bool) {
            touched = true
            if hit { hits += 1 } else { misses += 1 }
            if eviction { evictions += 1 }
        }
        @inline(__always) mutating func merge(_ other: CacheCounter) {
            guard other.touched else { return }
            touched = true
            hits += other.hits
            misses += other.misses
            evictions += other.evictions
        }
    }

    private struct ShardState {
        var totalQueries: Int64 = 0, totalQueryMs: Double = 0, slowQueryCount: Int64 = 0, maxQueryMs: Double = 0
        var totalTransactions: Int64 = 0, slowTransactionCount: Int64 = 0, maxTransactionMs: Double = 0
        var preparedStmtCache = CacheCounter(), readCache = CacheCounter(), mediaCache = CacheCounter()

        mutating func reset() {
            totalQueries = 0; totalQueryMs = 0; slowQueryCount = 0; maxQueryMs = 0
            totalTransactions = 0; slowTransactionCount = 0; maxTransactionMs = 0
            preparedStmtCache = CacheCounter(); readCache = CacheCounter(); mediaCache = CacheCounter()
        }
    }

    @inline(__always)
    private static func currentShardIndex() -> Int {
        var x = UInt64(UInt(bitPattern: pthread_self()))
        x ^= x >> 16
        x &*= 0x9E37_79B9_7F4A_7C15
        x ^= x >> 32
        return Int(x & UInt64(shardMask))
    }

    private let shards: [OSAllocatedUnfairLock<ShardState>]
    private let coldLock = OSAllocatedUnfairLock<[ObsSlowQueryRecord]>(initialState: [])
    private let maxSlowQueries: Int

    public init(maxSlowQueries: Int = 32) {
        self.shards = (0..<Self.shardCount).map { _ in OSAllocatedUnfairLock<ShardState>(initialState: ShardState()) }
        self.maxSlowQueries = max(4, min(maxSlowQueries, 256))
    }

    private func recordTimed(durationMs: Double, preview: String, isTransaction: Bool, slowThresholdMs: Double, traceId: String?) {
        guard durationMs.isFinite, durationMs >= 0 else { return }
        let isSlow = durationMs >= slowThresholdMs
        shards[Self.currentShardIndex()].withLock { shard in
            if isTransaction {
                shard.totalTransactions += 1
                if durationMs > shard.maxTransactionMs { shard.maxTransactionMs = durationMs }
                if isSlow { shard.slowTransactionCount += 1 }
            } else {
                shard.totalQueries += 1
                shard.totalQueryMs += durationMs
                if durationMs > shard.maxQueryMs { shard.maxQueryMs = durationMs }
                if isSlow { shard.slowQueryCount += 1 }
            }
        }
        if isSlow {
            let record = ObsSlowQueryRecord(duration_ms: durationMs, sql_preview: preview, is_transaction: isTransaction, trace_id: traceId)
            coldLock.withLock { slowQueries in
                slowQueries.append(record)
                if slowQueries.count > maxSlowQueries { slowQueries.removeFirst(slowQueries.count - maxSlowQueries) }
            }
        }
    }

    public func recordQuery(durationMs: Double, sql: String, slowThresholdMs: Double = 100.0, traceId: String? = nil) {
        recordTimed(durationMs: durationMs, preview: sql, isTransaction: false, slowThresholdMs: slowThresholdMs, traceId: traceId)
    }

    public func recordTransaction(durationMs: Double, label: String, slowThresholdMs: Double = 100.0, traceId: String? = nil) {
        recordTimed(durationMs: durationMs, preview: label, isTransaction: true, slowThresholdMs: slowThresholdMs, traceId: traceId)
    }

    public func recordPreparedStatement(hit: Bool, eviction: Bool = false) {
        shards[Self.currentShardIndex()].withLock { $0.preparedStmtCache.record(hit: hit, eviction: eviction) }
    }

    public func recordReadCache(hit: Bool, eviction: Bool = false) {
        shards[Self.currentShardIndex()].withLock { $0.readCache.record(hit: hit, eviction: eviction) }
    }

    public func recordMediaCache(hit: Bool, eviction: Bool = false) {
        shards[Self.currentShardIndex()].withLock { $0.mediaCache.record(hit: hit, eviction: eviction) }
    }

    public func snapshot() -> ObsQueryAndCacheSnapshot {
        var totalQueries: Int64 = 0, totalQueryMs: Double = 0, slowQueryCount: Int64 = 0, maxQueryMs: Double = 0
        var totalTransactions: Int64 = 0, slowTransactionCount: Int64 = 0, maxTransactionMs: Double = 0
        var preparedStmtCache = CacheCounter(), readCache = CacheCounter(), mediaCache = CacheCounter()

        for shardLock in shards {
            let shard = shardLock.withLock { $0 }
            totalQueries += shard.totalQueries
            totalQueryMs += shard.totalQueryMs
            slowQueryCount += shard.slowQueryCount
            if shard.maxQueryMs > maxQueryMs { maxQueryMs = shard.maxQueryMs }
            totalTransactions += shard.totalTransactions
            slowTransactionCount += shard.slowTransactionCount
            if shard.maxTransactionMs > maxTransactionMs { maxTransactionMs = shard.maxTransactionMs }
            preparedStmtCache.merge(shard.preparedStmtCache)
            readCache.merge(shard.readCache)
            mediaCache.merge(shard.mediaCache)
        }
        let slowSnapshot = coldLock.withLock { $0 }

        var cacheSnaps: [ObsCacheTelemetrySnapshot] = []
        cacheSnaps.reserveCapacity(3)
        if mediaCache.touched {
            cacheSnaps.append(ObsCacheTelemetrySnapshot(cache_name: "media_cache", hits: mediaCache.hits, misses: mediaCache.misses, evictions: mediaCache.evictions))
        }
        if preparedStmtCache.touched {
            cacheSnaps.append(ObsCacheTelemetrySnapshot(cache_name: "prepared_statement", hits: preparedStmtCache.hits, misses: preparedStmtCache.misses, evictions: preparedStmtCache.evictions))
        }
        if readCache.touched {
            cacheSnaps.append(ObsCacheTelemetrySnapshot(cache_name: "read_cache", hits: readCache.hits, misses: readCache.misses, evictions: readCache.evictions))
        }

        let avgMs = totalQueries > 0 ? ((totalQueryMs / Double(totalQueries)) * 1000.0).rounded() / 1000.0 : 0
        return ObsQueryAndCacheSnapshot(
            total_queries: totalQueries, slow_query_count: slowQueryCount,
            max_query_ms: (maxQueryMs * 1000.0).rounded() / 1000.0, avg_query_ms: avgMs,
            total_transactions: totalTransactions, slow_transaction_count: slowTransactionCount,
            max_transaction_ms: (maxTransactionMs * 1000.0).rounded() / 1000.0,
            caches: cacheSnaps, recent_slow_queries: Array(slowSnapshot.reversed())
        )
    }

    public func reset() {
        for shardLock in shards {
            shardLock.withLock { $0.reset() }
        }
        coldLock.withLock { $0.removeAll(keepingCapacity: false) }
    }
}

public struct ObsSignpostHandle: @unchecked Sendable {
    internal let signposter: OSSignposter
    internal let name: StaticString
    internal let state: OSSignpostIntervalState
    public let startUptimeNs: UInt64

    @discardableResult
    public func end() -> Double {
        signposter.endInterval(name, state)
        let endNs = RuntimePerfSampler.monotonicUptimeNanoseconds()
        return Double(endNs >= startUptimeNs ? (endNs - startUptimeNs) : 0) / 1_000_000.0
    }
}

public extension ObsSignposter {
    static let drills = ObsSignposter(category: "ReviewDrills")
    static let audioRecorder = ObsSignposter(category: "LocalAudioRecorder")
    static let database = ObsSignposter(category: "Database")
    static let capture = ObsSignposter(category: "Capture")
    static let navigation = ObsSignposter(category: "Navigation")
    static let render = ObsSignposter(category: "Render")

    static func beginAudioRecorderInterval(_ name: StaticString) -> ObsSignpostHandle {
        beginInterval(category: "LocalAudioRecorder", name: name)
    }

    static func beginInterval(category: String, name: StaticString) -> ObsSignpostHandle {
        let sp = OSSignposter(subsystem: ObsLog.subsystem, category: category)
        let state = sp.beginInterval(name, id: sp.makeSignpostID())
        return ObsSignpostHandle(
            signposter: sp, name: name, state: state,
            startUptimeNs: RuntimePerfSampler.monotonicUptimeNanoseconds()
        )
    }
}

internal protocol ObsTimestampedDraft {
    var sessionId: String { get set }
    var ts: String { get set }
}

public struct ObsUIEventDraft: Hashable, Sendable, ObsTimestampedDraft {
    public var sessionId, ts: String
    public let eventType: String
    public let entityType, entityId: String?
    public let durationMs: Int?
    public var metaJSON: String?
    public let source, surface, controlId: String
    public var traceId: String?

    public init(
        sessionId: String = "", ts: String = "", rawEventType: String,
        entityType: String? = nil, entityId: String? = nil, durationMs: Int? = nil, metaJSON: String? = nil,
        source: String = "native", surface: String = "", controlId: String = "", traceId: String? = nil
    ) {
        (self.sessionId, self.ts, self.eventType, self.entityType, self.entityId, self.durationMs, self.metaJSON) =
            (sessionId, ts, rawEventType, entityType, entityId, durationMs, metaJSON)
        self.source = DataDomainUtil.nonEmpty(source) ?? "native"
        self.surface = surface
        self.controlId = controlId
        self.traceId = DataDomainUtil.nonEmpty(traceId)
    }
}

public struct ObsInputEventDraft: Hashable, Sendable, ObsTimestampedDraft {
    public var sessionId, ts: String
    public let source, surface, fieldName, action: String
    public let entityType, entityId, trigger: String
    public var contentText: String
    public var previousText: String?
    public var contentHash: String
    public let outcome: String
    public var metaJSON: String?

    public init(
        sessionId: String = "", ts: String = "",
        source: String = "native", surface: String = "", fieldName: String = "", action: String = "submit",
        entityType: String = "", entityId: String = "", trigger: String = "",
        contentText: String = "", previousText: String? = nil, contentHash: String = "",
        outcome: String = "", metaJSON: String? = nil
    ) {
        self.sessionId = sessionId
        self.ts = ts
        self.source = DataDomainUtil.nonEmpty(source) ?? "native"
        self.surface = surface
        self.fieldName = fieldName
        self.action = DataDomainUtil.nonEmpty(action) ?? "submit"
        self.entityType = entityType
        self.entityId = entityId
        self.trigger = trigger
        self.contentText = contentText
        self.previousText = previousText
        self.contentHash = contentHash
        self.outcome = outcome
        self.metaJSON = metaJSON
    }
}

public struct ObsAudioEventDraft: Hashable, Sendable, ObsTimestampedDraft {
    public var sessionId, ts: String
    public let playSessionId, source, skill, barSurface, entityType: String
    public let entityId: Int64
    public let speakingTurnId, reviewDrillId: Int64?
    public let trackKind: String
    public let audioTakeId: Int64?
    public let audioLocalPath, action: String
    public let fromSec, toSec, deltaSec, trackDurationSec, fromRate, toRate: Double?
    public let wasPlaying: Bool?
    public let trigger, endReason: String
    public var metaJSON: String?

    public init(
        sessionId: String = "", ts: String = "", playSessionId: String = "",
        source: String = "native", skill: String = "", barSurface: String = "",
        entityType: String = "", entityId: Int64 = 0,
        speakingTurnId: Int64? = nil, reviewDrillId: Int64? = nil,
        trackKind: String = "", audioTakeId: Int64? = nil, audioLocalPath: String = "",
        action: ObsAudioEventAction,
        fromSec: Double? = nil, toSec: Double? = nil, deltaSec: Double? = nil,
        trackDurationSec: Double? = nil, fromRate: Double? = nil, toRate: Double? = nil,
        wasPlaying: Bool? = nil, trigger: String = "", endReason: String = "", metaJSON: String? = nil
    ) {
        self.init(
            sessionId: sessionId, ts: ts, playSessionId: playSessionId,
            source: source, skill: skill, barSurface: barSurface,
            entityType: entityType, entityId: entityId,
            speakingTurnId: speakingTurnId, reviewDrillId: reviewDrillId,
            trackKind: trackKind, audioTakeId: audioTakeId, audioLocalPath: audioLocalPath,
            rawAction: action.rawValue,
            fromSec: fromSec, toSec: toSec, deltaSec: deltaSec,
            trackDurationSec: trackDurationSec, fromRate: fromRate, toRate: toRate,
            wasPlaying: wasPlaying, trigger: trigger, endReason: endReason, metaJSON: metaJSON
        )
    }

    public init(
        sessionId: String = "", ts: String = "", playSessionId: String = "",
        source: String = "native", skill: String = "", barSurface: String = "",
        entityType: String = "", entityId: Int64 = 0,
        speakingTurnId: Int64? = nil, reviewDrillId: Int64? = nil,
        trackKind: String = "", audioTakeId: Int64? = nil, audioLocalPath: String = "",
        rawAction: String,
        fromSec: Double? = nil, toSec: Double? = nil, deltaSec: Double? = nil,
        trackDurationSec: Double? = nil, fromRate: Double? = nil, toRate: Double? = nil,
        wasPlaying: Bool? = nil, trigger: String = "", endReason: String = "", metaJSON: String? = nil
    ) {
        self.sessionId = sessionId
        self.ts = ts
        self.playSessionId = playSessionId
        self.source = DataDomainUtil.nonEmpty(source) ?? "native"
        self.skill = skill
        self.barSurface = barSurface
        self.entityType = entityType
        self.entityId = entityId
        self.speakingTurnId = speakingTurnId
        self.reviewDrillId = reviewDrillId
        self.trackKind = trackKind
        self.audioTakeId = audioTakeId
        self.audioLocalPath = audioLocalPath
        self.action = rawAction
        let cleanFrom = fromSec.flatMap { $0.isFinite ? $0 : nil }
        let cleanTo = toSec.flatMap { $0.isFinite ? $0 : nil }
        self.fromSec = cleanFrom
        self.toSec = cleanTo
        if let deltaSec, deltaSec.isFinite {
            self.deltaSec = deltaSec
        } else if let cleanFrom, let cleanTo {
            self.deltaSec = ((cleanTo - cleanFrom) * 1000.0).rounded() / 1000.0
        } else {
            self.deltaSec = nil
        }
        self.trackDurationSec = trackDurationSec.flatMap { ($0.isFinite && $0 >= 0) ? $0 : nil }
        self.fromRate = fromRate.flatMap { ($0.isFinite && $0 > 0) ? $0 : nil }
        self.toRate = toRate.flatMap { ($0.isFinite && $0 > 0) ? $0 : nil }
        self.wasPlaying = wasPlaying
        self.trigger = trigger
        self.endReason = endReason
        self.metaJSON = metaJSON
    }
}

public struct ObsAudioPlaySpanDraft: Hashable, Sendable, ObsTimestampedDraft {
    public static let minimumPersistedDurationSec: Double = 0.05
    public static let coordSpaceAbsolute = "absolute"
    public static let coordSpaceSliceRelative = "slice_relative"
    public var sessionId, ts: String
    public let logId: Int64
    public let partIndex: Int
    public let startSec, endSec, playbackRate: Double
    public let trigger: String
    public let skill, entityType: String
    public let entityId: Int64
    public let speakingTurnId, reviewDrillId: Int64?
    public let barSurface, trackKind: String
    public let audioTakeId: Int64?
    public let audioLocalPath, playSessionId: String
    public let trackDurationSec: Double?
    public let wallListenedMs: Int?
    public let endReason: String
    public let coverageRatio: Double?
    public let coordSpace: String

    public init(
        sessionId: String = "", ts: String = "", logId: Int64, partIndex: Int,
        startSec: Double, endSec: Double, playbackRate: Double = 1.0, trigger: String,
        skill: String? = nil, entityType: String? = nil, entityId: Int64? = nil,
        speakingTurnId: Int64? = nil, reviewDrillId: Int64? = nil,
        barSurface: String = "", trackKind: String = "", audioTakeId: Int64? = nil,
        audioLocalPath: String = "", playSessionId: String = "",
        trackDurationSec: Double? = nil, wallListenedMs: Int? = nil,
        endReason: String = "", coverageRatio: Double? = nil,
        coordSpace: String = ObsAudioPlaySpanDraft.coordSpaceAbsolute
    ) {
        (self.sessionId, self.ts, self.logId, self.partIndex, self.startSec, self.endSec, self.playbackRate, self.trigger) =
            (sessionId, ts, logId, partIndex, startSec, endSec, playbackRate, trigger)
        let resolvedSkill = DataDomainUtil.nonEmpty(skill) ?? (trigger.hasPrefix("speaking:") ? "speaking" : "listening")
        self.skill = resolvedSkill
        self.entityType = DataDomainUtil.nonEmpty(entityType) ?? (resolvedSkill == "speaking" ? "speaking_session" : "practice_log")
        self.entityId = entityId ?? logId
        self.speakingTurnId = speakingTurnId
        self.reviewDrillId = reviewDrillId
        self.barSurface = barSurface
        self.trackKind = trackKind
        self.audioTakeId = audioTakeId
        self.audioLocalPath = audioLocalPath
        self.playSessionId = playSessionId
        let cleanDur = trackDurationSec.flatMap { ($0.isFinite && $0 > 0) ? $0 : nil }
        self.trackDurationSec = cleanDur
        self.wallListenedMs = wallListenedMs.map { max(0, $0) }
        self.endReason = endReason
        if let coverageRatio, coverageRatio.isFinite {
            self.coverageRatio = min(1.0, max(0.0, coverageRatio))
        } else if let cleanDur, startSec.isFinite, endSec.isFinite, endSec > startSec {
            self.coverageRatio = min(1.0, max(0.0, ((endSec - startSec) / cleanDur * 10_000.0).rounded() / 10_000.0))
        } else {
            self.coverageRatio = nil
        }
        self.coordSpace = DataDomainUtil.nonEmpty(coordSpace) ?? Self.coordSpaceAbsolute
    }

    public var isPersistable: Bool {
        startSec.isFinite && endSec.isFinite && playbackRate.isFinite
            && playbackRate > 0 && startSec >= 0 && (endSec - startSec) >= Self.minimumPersistedDurationSec
    }
}

public struct ObsCaptureRunDraft: Hashable, Sendable, ObsTimestampedDraft {
    public var runId, sessionId, ts, sourceUrl: String
    public let pageKind: String
    public let captureFingerprint: String?
    public let outcome: String
    public let parseMs, mediaMs, dbMs: Double
    public let payloadBytes: Int
    public let errorCode: String?
    public var errorDetail: String?
    public let rawCaptureId: Int64?
    public let qualityJSON, anomaliesJSON: String?
    public let richnessBefore, richnessAfter: Int?
    public var metaJSON: String?
    public let savedLogID: Int64?
    public let targetTable, attemptGroupID, parseSource: String?

    public init(
        runId: String = "", sessionId: String = "", ts: String = "", sourceUrl: String, pageKind: String,
        captureFingerprint: String? = nil, outcome: ObsCaptureOutcome, parseMs: Double = 0, mediaMs: Double = 0,
        dbMs: Double = 0, payloadBytes: Int = 0, errorCode: String? = nil, errorDetail: String? = nil,
        rawCaptureId: Int64? = nil, qualityJSON: String? = nil, anomaliesJSON: String? = nil,
        richnessBefore: Int? = nil, richnessAfter: Int? = nil, metaJSON: String? = nil,
        savedLogID: Int64? = nil, targetTable: String? = nil, attemptGroupID: String? = nil, parseSource: String? = nil
    ) {
        (self.runId, self.sessionId, self.ts, self.sourceUrl, self.pageKind, self.captureFingerprint, self.outcome) =
            (runId, sessionId, ts, sourceUrl, pageKind, captureFingerprint, outcome.rawValue)
        (self.parseMs, self.mediaMs, self.dbMs, self.payloadBytes, self.errorCode, self.errorDetail, self.rawCaptureId) =
            (parseMs, mediaMs, dbMs, payloadBytes, errorCode, errorDetail, rawCaptureId)
        (self.qualityJSON, self.anomaliesJSON, self.richnessBefore, self.richnessAfter, self.metaJSON) =
            (qualityJSON, anomaliesJSON, richnessBefore, richnessAfter, metaJSON)
        (self.savedLogID, self.targetTable, self.attemptGroupID, self.parseSource) =
            (savedLogID, targetTable, attemptGroupID, parseSource)
    }
}

public struct ObsPerfSampleDraft: Hashable, Sendable, ObsTimestampedDraft {
    public var sessionId, ts: String
    public let sampleKind, metricName: String
    public let value: Double
    public let unit: String
    public var metaJSON: String?

    public init(
        sessionId: String = "", ts: String = "", sampleKind: ObsPerfSampleKind,
        metricName: String, value: Double, unit: String, metaJSON: String? = nil
    ) {
        (self.sessionId, self.ts, self.sampleKind, self.metricName, self.value, self.unit, self.metaJSON) =
            (sessionId, ts, sampleKind.rawValue, metricName, value, unit, metaJSON)
    }
}

public struct ObsBatch: Sendable {
    public var uiEvents: [ObsUIEventDraft] = []
    public var inputEvents: [ObsInputEventDraft] = []
    public var audioSpans: [ObsAudioPlaySpanDraft] = []
    public var audioEvents: [ObsAudioEventDraft] = []
    public var captureRuns: [ObsCaptureRunDraft] = []
    public var perfSamples: [ObsPerfSampleDraft] = []

    public init(
        uiEvents: [ObsUIEventDraft] = [], inputEvents: [ObsInputEventDraft] = [],
        audioSpans: [ObsAudioPlaySpanDraft] = [], audioEvents: [ObsAudioEventDraft] = [],
        captureRuns: [ObsCaptureRunDraft] = [], perfSamples: [ObsPerfSampleDraft] = []
    ) {
        (self.uiEvents, self.inputEvents, self.audioSpans, self.audioEvents, self.captureRuns, self.perfSamples) =
            (uiEvents, inputEvents, audioSpans, audioEvents, captureRuns, perfSamples)
    }

    public var totalCount: Int {
        uiEvents.count + inputEvents.count + audioSpans.count + audioEvents.count + captureRuns.count + perfSamples.count
    }
    public var isEmpty: Bool { totalCount == 0 }
}

public struct ObsCaptureRunRecord: Codable, Identifiable, Hashable, Sendable {
    public let id: Int64
    public let run_id, session_id, ts, source_url, page_kind: String
    public let capture_fingerprint: String?
    public let outcome: String
    public let parse_ms, media_ms, db_ms: Double
    public let payload_bytes: Int
    public let error_code, error_detail: String?
    public let raw_capture_id: Int64?
    public let quality_json, anomalies_json: String?
    public let richness_before, richness_after: Int?
    public let meta_json: String?
    public let saved_log_id: Int64?
    public let target_table, attempt_group_id, parse_source: String?

    public init(
        id: Int64, run_id: String, session_id: String, ts: String, source_url: String, page_kind: String,
        capture_fingerprint: String?, outcome: String, parse_ms: Double, media_ms: Double,
        db_ms: Double, payload_bytes: Int, error_code: String?, error_detail: String?, raw_capture_id: Int64?,
        quality_json: String?, anomalies_json: String?, richness_before: Int?, richness_after: Int?, meta_json: String?,
        saved_log_id: Int64? = nil, target_table: String? = nil, attempt_group_id: String? = nil, parse_source: String? = nil
    ) {
        (self.id, self.run_id, self.session_id, self.ts, self.source_url, self.page_kind, self.capture_fingerprint, self.outcome) =
            (id, run_id, session_id, ts, source_url, page_kind, capture_fingerprint, outcome)
        (self.parse_ms, self.media_ms, self.db_ms, self.payload_bytes, self.error_code, self.error_detail, self.raw_capture_id) =
            (parse_ms, media_ms, db_ms, payload_bytes, error_code, error_detail, raw_capture_id)
        (self.quality_json, self.anomalies_json, self.richness_before, self.richness_after, self.meta_json) =
            (quality_json, anomalies_json, richness_before, richness_after, meta_json)
        (self.saved_log_id, self.target_table, self.attempt_group_id, self.parse_source) =
            (saved_log_id, target_table, attempt_group_id, parse_source)
    }
}

public struct ObsUIEventRecord: Codable, Identifiable, Hashable, Sendable {
    public let id: Int64
    public let session_id, ts, event_type: String
    public let entity_type, entity_id: String?
    public let duration_ms: Int?
    public let meta_json: String?
    public let source, surface, control_id: String
    public let trace_id: String?

    public init(
        id: Int64, session_id: String, ts: String, event_type: String,
        entity_type: String?, entity_id: String?, duration_ms: Int?, meta_json: String?,
        source: String = "native", surface: String = "", control_id: String = "", trace_id: String? = nil
    ) {
        self.id = id
        self.session_id = session_id
        self.ts = ts
        self.event_type = event_type
        self.entity_type = entity_type
        self.entity_id = entity_id
        self.duration_ms = duration_ms
        self.meta_json = meta_json
        self.source = source
        self.surface = surface
        self.control_id = control_id
        self.trace_id = trace_id
    }
}

public struct ObsInputEventRecord: Codable, Identifiable, Hashable, Sendable {
    public let id: Int64
    public let session_id, ts, source, surface, field_name, action: String
    public let entity_type, entity_id, trigger, content_text: String
    public let previous_text: String?
    public let content_hash, outcome: String
    public let meta_json: String?
}

public struct ObsAudioEventRecord: Codable, Identifiable, Hashable, Sendable {
    public let id: Int64
    public let session_id, ts, play_session_id, source, skill, bar_surface, entity_type: String
    public let entity_id: Int64
    public let speaking_turn_id, review_drill_id: Int64?
    public let track_kind: String
    public let audio_take_id: Int64?
    public let audio_local_path, action: String
    public let from_sec, to_sec, delta_sec, track_duration_sec, from_rate, to_rate: Double?
    public let was_playing: Bool?
    public let trigger, end_reason: String
    public let meta_json: String?
}

public struct SpeakingAudioTakeRecord: Codable, Identifiable, Hashable, Sendable {
    public let id: Int64
    public let created_at, obs_session_id: String
    public let speaking_session_id, speaking_turn_id: Int64
    public let review_drill_id: Int64?
    public let source_kind: String
    public let take_index: Int
    public let run_id: String
    public let is_active: Bool
    public let superseded_by_take_id: Int64?
    public let audio_local_path, audio_url, audio_sha256: String
    public let audio_bytes: Int64?
    public let duration_sec: Double?
    public let sample_rate, channel_count: Int?
    public let transcript, agy_feedback, review_status: String
}

public struct ObsSessionRecord: Codable, Identifiable, Hashable, Sendable {
    public var id: String { session_id }
    public let session_id, started_at: String
    public let ended_at, app_version, build_version, git_sha, os_version, schema_version: String?
}

public struct ObsRecentErrorEvent: Codable, Equatable, Hashable, Sendable {
    public let ts, source: String
    public let code: String?
    public let message: String

    public init(ts: String = ObsTimestamp.nowISO8601(), source: String, code: String? = nil, message: String) {
        (self.ts, self.source, self.code, self.message) = (ts, source, code, message)
    }
}

public struct RawCapturePruneResult: Codable, Equatable, Hashable, Sendable {
    public let pruned_count, reclaimed_bytes, preserved_anomalous_count, kept_latest_clean_count: Int
}

public struct ObsPruneResult: Codable, Equatable, Hashable, Sendable {
    public let ui_events_deleted, perf_samples_deleted, audio_spans_deleted, capture_runs_deleted: Int
    public let input_events_deleted, audio_events_deleted: Int
    public let sessions_deleted: Int
    public let total_deleted: Int
    public let incremental_vacuum_ran: Bool

    public init(
        ui_events_deleted: Int, perf_samples_deleted: Int, audio_spans_deleted: Int,
        capture_runs_deleted: Int, input_events_deleted: Int = 0, audio_events_deleted: Int = 0,
        sessions_deleted: Int = 0, total_deleted: Int,
        incremental_vacuum_ran: Bool = false
    ) {
        self.ui_events_deleted = ui_events_deleted
        self.perf_samples_deleted = perf_samples_deleted
        self.audio_spans_deleted = audio_spans_deleted
        self.capture_runs_deleted = capture_runs_deleted
        self.input_events_deleted = input_events_deleted
        self.audio_events_deleted = audio_events_deleted
        self.sessions_deleted = sessions_deleted
        self.total_deleted = total_deleted
        self.incremental_vacuum_ran = incremental_vacuum_ran
    }
}

public struct WALCheckpointResult: Codable, Equatable, Hashable, Sendable {
    public let busy, log_frames, checkpointed_frames: Int
    public let wal_bytes_before, wal_bytes_after: Int64
}

public struct RawCaptureDetail: Codable, Identifiable, Hashable, Sendable {
    public let id: Int64
    public let source_url, page_title, skill_hint, payload_json: String
    public let payload_bytes: Int
    public let status: String
    public let created_at: String
    public let related_run_ids: [String]
}

public struct DatabaseHealthTableStat: Codable, Hashable, Sendable {
    public let name: String
    public let row_count: Int64
    public let approx_bytes: Int64?
}

public struct DatabaseRuntimeMetrics: Codable, Equatable, Hashable, Sendable {
    public let busy_retry_count, slow_query_count: Int64
    public let max_query_ms: Double
}

public struct DatabaseHealthReport: Codable, Hashable, Sendable {
    public let database_path: String
    public let is_read_only: Bool
    public let journal_mode: String
    public let user_version: Int64
    public let schema_version: String?
    public let page_size, page_count, freelist_count, db_file_bytes, wal_file_bytes, shm_file_bytes: Int64
    public let quick_check_ok: Bool
    public let quick_check_messages: [String]
    public let foreign_key_violations: Int
    public let tables: [DatabaseHealthTableStat]
    public let raw_captures_by_status: [String: Int]
    public let db_busy_retries, slow_query_count: Int64
}
