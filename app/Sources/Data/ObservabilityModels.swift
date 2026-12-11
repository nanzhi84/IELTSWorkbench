import Darwin
import Foundation
import os

public enum ObsLog {
    public static let subsystem = "io.github.nanzhi84.IELTSWorkbench"

    public static let database = logger(category: "Database")
    public static let observability = logger(category: "Observability")
    public static let attachments = logger(category: "Attachments")
    public static let performance = logger(category: "Performance")
    public static let capture = logger(category: "Capture")
    public static let ui = logger(category: "UI")
    public static let web = logger(category: "Web")
    public static let lifecycle = logger(category: "Lifecycle")
    public static let drills = logger(category: "ReviewDrills")
    public static let audioRecorder = logger(category: "LocalAudioRecorder")
    public static let trace = logger(category: "Trace")
    public static let cache = logger(category: "Cache")

    public static func logger(category: String) -> Logger {
        Logger(subsystem: subsystem, category: category)
    }

    public static func debug(_ message: String, category: String = "General") {
        logger(category: category).debug("\(message, privacy: .public)")
    }

    public static func info(_ message: String, category: String = "General") {
        logger(category: category).info("\(message, privacy: .public)")
    }

    public static func warning(_ message: String, category: String = "General") {
        logger(category: category).warning("\(message, privacy: .public)")
    }

    public static func error(_ message: String, category: String = "General") {
        logger(category: category).error("\(message, privacy: .public)")
    }
}

public enum ObsSanitizer {
    private static let redactedPlaceholder = "REDACTED"

    private static let sensitiveExactTokens: Set<String> = [
        "token", "ticket", "cookie", "auth", "authorization",
        "sign", "signature", "key", "secret", "password", "passwd", "pwd",
        "session", "sid", "jsessionid", "phone", "mobile", "email", "mail",
        "user", "username", "userid", "account", "accountid",
    ]

    private static let sensitiveSubstrings: [String] = [
        "token", "ticket", "cookie", "auth", "signature",
        "secret", "password", "passwd", "session",
        "phone", "mobile", "email", "account",
    ]

    private static let fallbackQuerySecretRegex = DataDomainUtil.rx(
        #"([?&#][^=&#]*?(?:token|ticket|cookie|auth|sign|signature|key|secret|password|passwd|session|sid|phone|mobile|email|user|account)[^=&#]*)=([^&#]*)"#,
        [.caseInsensitive]
    )

    private static let urlInTextRegex = DataDomainUtil.rx(
        #"https?://[^\s"'<>)\]}]+"#,
        [.caseInsensitive]
    )

    private static let bearerTokenRegex = DataDomainUtil.rx(
        #"\b(Bearer)\s+[A-Za-z0-9._~+/=-]{6,}"#,
        [.caseInsensitive]
    )

    private static let kvSecretRegex = DataDomainUtil.rx(
        #"(?i)\b((?:[a-z0-9_.-]*?(?:token|ticket|cookie|authorization|auth|signature|secret|password|passwd|session|phone|mobile|email|account))|(?:api[_-]?key|access[_-]?key|app[_-]?key|sign|sid|user|userid|username))\s*([:=])\s*("[^"]*"|'[^']*'|[^\s,;}\]]+)"#
    )

    private static let emailRegex = DataDomainUtil.rx(
        #"\b[A-Za-z0-9._%+-]+@[A-Za-z0-9.-]+\.[A-Za-z]{2,}\b"#
    )

    private static let cnPhoneRegex = DataDomainUtil.rx(
        #"(?<![0-9])1[3-9]\d{9}(?![0-9])"#
    )

    internal static func isSensitiveParameterName(_ rawName: String) -> Bool {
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
            if comps.user != nil {
                comps.user = redactedPlaceholder
                changed = true
            }
            if comps.password != nil {
                comps.password = redactedPlaceholder
                changed = true
            }
            if var items = comps.queryItems, !items.isEmpty {
                for idx in items.indices {
                    if isSensitiveParameterName(items[idx].name) {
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

    public static func sanitizeText(_ text: String, maxLength: Int = 512) -> String {
        guard !text.isEmpty else { return "" }
        var out = text
        if let urlRx = urlInTextRegex {
            let matches = DataDomainUtil.matches(urlRx, in: out)
            if !matches.isEmpty {
                var mutable = out as NSString
                for match in matches.reversed() {
                    let rawURL = mutable.substring(with: match.range)
                    let cleanURL = sanitizeURL(rawURL)
                    if cleanURL != rawURL {
                        mutable = mutable.replacingCharacters(in: match.range, with: cleanURL) as NSString
                    }
                }
                out = mutable as String
            }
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
        guard let text else { return nil }
        return sanitizeText(text, maxLength: maxLength)
    }

    internal static func sanitizeMetaDictionary(_ meta: [String: String]?) -> [String: String]? {
        guard let meta, !meta.isEmpty else { return meta }
        var out = meta
        for (k, v) in meta {
            let lower = k.lowercased()
            if lower == "url" || lower == "source_url" || lower.hasSuffix("_url") {
                out[k] = sanitizeURL(v)
            } else if isSensitiveParameterName(k) {
                out[k] = redactedPlaceholder
            } else if lower.contains("error") || lower.contains("detail") || lower.contains("message") {
                out[k] = sanitizeText(v, maxLength: 512)
            }
        }
        return out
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
    private static let lock = UnfairLock()
    private static let compactEncoder: JSONEncoder = {
        let e = JSONEncoder()
        e.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        return e
    }()

    public static func encode<T: Encodable>(_ value: T) -> String? {
        lock.withLock { try? compactEncoder.encode(value) }.flatMap { String(data: $0, encoding: .utf8) }
    }

    public static func encodeDictionary(_ dict: [String: String]?) -> String? {
        guard let dict, !dict.isEmpty else { return nil }
        return encode(dict)
    }

    public static func mergingMeta(
        _ base: [String: String]?,
        trace: ObsTraceContext? = nil,
        extra: [String: String]? = nil
    ) -> [String: String]? {
        var merged = base ?? [:]
        if let extra {
            for (k, v) in extra { merged[k] = v }
        }
        if let trace {
            for (k, v) in trace.metaFields() { merged[k] = v }
        }
        return merged.isEmpty ? nil : merged
    }

    public static func normalizeOptionalMetaJSON(_ raw: String?) -> String? {
        guard let raw else { return nil }
        let trimmed = DataDomainUtil.trimWS(raw)
        guard !trimmed.isEmpty, trimmed != "{}" else { return nil }
        if trimmed.first == "{", trimmed.last == "}" {
            let inner = DataDomainUtil.trimWS(String(trimmed.dropFirst().dropLast()))
            if inner.isEmpty { return nil }
        }
        return trimmed
    }

    public static func redundantUIEventMetaKeys(for eventType: String) -> Set<String> {
        switch eventType {
        case ObsUIEventType.tabSwitch.rawValue:
            return ["prev_duration_ms", "dwell_ms", "last_tab"]
        case ObsUIEventType.clipRecall.rawValue:
            return ["clip_id"]
        case ObsUIEventType.dictLookup.rawValue:
            return ["lookup_ms"]
        case ObsUIEventType.testOpen.rawValue, ObsUIEventType.testLeave.rawValue:
            return ["record_id"]
        default:
            return []
        }
    }

    public static func sanitizeUIEventMetaDictionary(_ dict: [String: String]?, eventType: String) -> [String: String]? {
        guard var dict, !dict.isEmpty else { return nil }
        let redundant = redundantUIEventMetaKeys(for: eventType)
        if !redundant.isEmpty {
            for key in redundant { dict.removeValue(forKey: key) }
        }
        return dict.isEmpty ? nil : dict
    }

    public static func normalizeUIEventMetaJSON(_ raw: String?, eventType: String) -> String? {
        guard let normalized = normalizeOptionalMetaJSON(raw) else { return nil }
        let redundant = redundantUIEventMetaKeys(for: eventType)
        guard !redundant.isEmpty,
              let data = normalized.data(using: .utf8),
              var obj = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
        else { return normalized }
        var removedAny = false
        for key in redundant where obj.removeValue(forKey: key) != nil {
            removedAny = true
        }
        guard removedAny else { return normalized }
        if obj.isEmpty { return nil }
        guard JSONSerialization.isValidJSONObject(obj),
              let compact = try? JSONSerialization.data(
                  withJSONObject: obj, options: [.sortedKeys, .withoutEscapingSlashes]
              ),
              let encoded = String(data: compact, encoding: .utf8)
        else { return normalized }
        return encoded
    }
}

public enum ObsUIEventType: String, Codable, CaseIterable, Hashable, Sendable {
    case tabSwitch = "tab_switch"
    case testOpen = "test_open"
    case testLeave = "test_leave"
    case partSwitch = "part_switch"
    case questionClick = "question_click"
    case transcriptBlockClick = "transcript_block_click"
    case clipOpen = "clip_open"
    case clipRecall = "clip_recall"
    case dictLookup = "dict_lookup"
    case planTaskClick = "plan_task_click"
    case practiceNav = "practice_nav"
    case windowFocus = "window_focus"
    case captureSheetOpen = "capture_sheet_open"
    case captureQueued = "capture_queued"
    case clipSave = "clip_save"
    case clipAction = "clip_action"
    case sprintSession = "sprint_session"
    case reviewAction = "review_action"
    case dashboardAction = "dashboard_action"
    case uiError = "ui_error"
    case webHealth = "web_health"
    case authState = "auth_state"
    case mediaGate = "media_gate"
    case memoryPurge = "memory_purge"
    case hotkeyAction = "hotkey_action"
    case drillSession = "drill_session"
    case drillAttempt = "drill_attempt"
    case audioRecording = "audio_recording"
    case drillSync = "drill_sync"
    case drillGrade = "drill_grade"
    case screenImpression = "screen_impression"
    case funnelTransition = "funnel_transition"
    case optimisticUpdate = "optimistic_update"
    case edgeState = "edge_state"
    case errorRecovery = "error_recovery"
    case captureDedup = "capture_dedup"
    case spanEvent = "span_event"
    case settingsChange = "settings_change"
}

public enum ObsAudioTrigger: String, Codable, CaseIterable, Hashable, Sendable {
    case playButton = "play_button"
    case seek, replay
    case questionReplay = "question_replay"
    case markerTick = "marker_tick"
    case blockClick = "block_click"
    case rateChange = "rate_change"
}

public enum ObsCaptureOutcome: String, Codable, CaseIterable, Hashable, Sendable {
    case saved, upgraded, incomplete
    case skippedDuplicate = "skipped_duplicate"
    case parseError = "parse_error"
    case mediaFailed = "media_failed"
    case cancelledSuperseded = "cancelled_superseded"
    case userDismissed = "user_dismissed"

    public var isFailure: Bool { self == .incomplete || self == .parseError || self == .mediaFailed }
}

public enum ObsPerfSampleKind: String, Codable, CaseIterable, Hashable, Sendable {
    case launch, fluidity, memory, cpu, energy, disk, stability
    case database, capture, cache, trace
}

public enum ObsPerfMetricName {
    public static let preMainMs = "pre_main_ms"
    public static let didFinishLaunchingMs = "did_finish_launching_ms"
    public static let dbOpenMs = "db_open_ms"
    public static let initialQueryMs = "initial_query_ms"
    public static let firstFrameMs = "first_frame_ms"
    public static let ttiMs = "tti_ms"
    public static let warmResumeMs = "warm_resume_ms"
    public static let hangMs = "hang_ms"
    public static let hitchMs = "hitch_ms"
    public static let hitchCount = "hitch_count"
    public static let navSwitchMs = "nav_switch_ms"
    public static let viewRenderMs = "view_render_ms"
    public static let scrollHitchMs = "scroll_hitch_ms"
    public static let optimisticCommitMs = "optimistic_commit_ms"
    public static let optimisticRollbackMs = "optimistic_rollback_ms"
    public static let optimisticRollbackCount = "optimistic_rollback_count"
    public static let physFootprintBytes = "phys_footprint_bytes"
    public static let compressedBytes = "compressed_bytes"
    public static let peakFootprintBytes = "peak_footprint_bytes"
    public static let activeCpuPct = "active_cpu_pct"
    public static let threadCount = "thread_count"
    public static let idleWakeupsPerS = "idle_wakeups_per_s"
    public static let thermalState = "thermal_state"
    public static let diskWritesBytes = "disk_writes_bytes"
    public static let crashCount = "crash_count"
    public static let hangCount = "hang_count"
    public static let abnormalExitCount = "abnormal_exit_count"
    public static let metrickitPeakFootprintBytes = "metrickit_peak_footprint_bytes"
    public static let metrickitDiskWritesBytes = "metrickit_disk_writes_bytes"
    public static let diskWritesDeltaBytes = "disk_writes_delta_bytes"
    public static let webkitPhysFootprintBytes = "webkit_phys_footprint_bytes"
    public static let slowQueryMs = "slow_query_ms"
    public static let dbBusyRetries = "db_busy_retries"
    public static let dbQueryMs = "db_query_ms"
    public static let dbTransactionMs = "db_transaction_ms"
    public static let dbCheckpointMs = "db_checkpoint_ms"
    public static let dbWalGrowthBytes = "db_wal_growth_bytes"
    public static let dbFileGrowthBytes = "db_file_growth_bytes"
    public static let preparedStmtHitRate = "prepared_stmt_hit_rate"
    public static let readCacheHitRate = "read_cache_hit_rate"
    public static let mediaCacheHitRate = "media_cache_hit_rate"
    public static let bridgeExtractMs = "bridge_extract_ms"
    public static let parseMs = "parse_ms"
    public static let mediaDownloadMs = "media_download_ms"
    public static let dedupCheckMs = "dedup_check_ms"
    public static let dbCommitMs = "db_commit_ms"
    public static let captureTotalMs = "capture_total_ms"
    public static let captureDupSuppressedCount = "capture_dup_suppressed_count"
    public static let captureUpgradeCount = "capture_upgrade_count"
    public static let obsDroppedOverflow = "obs_dropped_overflow"
    public static let obsFailedFlush = "obs_failed_flush"
    public static let obsFlushMs = "obs_flush_ms"
    public static let obsQueueDepth = "obs_queue_depth"
    public static let obsBackpressureCount = "obs_backpressure_count"
    public static let spanDurationMs = "span_duration_ms"
    public static let renderMs = "render_ms"
    public static let audioLoadMs = "audio_load_ms"
    public static let imageLoadMs = "image_load_ms"
    public static let purgeReclaimedBytes = "purge_reclaimed_bytes"
    public static let drillEvalMs = "drill_eval_ms"
    public static let recordingStartMs = "recording_start_ms"
    public static let recordingStopMs = "recording_stop_ms"

    public static let reviewDrillMetrics: [String] = [
        drillEvalMs, recordingStartMs, recordingStopMs,
    ]
    public static let navigationMetrics: [String] = [
        navSwitchMs, viewRenderMs, scrollHitchMs, hitchMs, optimisticCommitMs, optimisticRollbackMs,
    ]
    public static let captureStageMetrics: [String] = [
        bridgeExtractMs, parseMs, dedupCheckMs, mediaDownloadMs, dbCommitMs, captureTotalMs,
    ]
    public static let databasePerfMetrics: [String] = [
        dbQueryMs, dbTransactionMs, dbCheckpointMs, slowQueryMs,
    ]
    public static let cacheRateMetrics: [String] = [
        preparedStmtHitRate, readCacheHitRate, mediaCacheHitRate,
    ]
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
    case dbTransaction = "db_transaction"
    case captureStage = "capture_stage"
    case media, audio, drill
    case optimisticUpdate = "optimistic_update"
    case cache, custom

    public var defaultPerfSampleKind: ObsPerfSampleKind {
        switch self {
        case .uiAction, .navigation, .viewRender, .audio, .drill, .optimisticUpdate:
            return .fluidity
        case .dbQuery, .dbTransaction:
            return .database
        case .captureStage, .media:
            return .capture
        case .cache:
            return .cache
        case .custom:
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
    public let trace_id: String
    public let span_id: String
    public let parent_span_id: String?
    public let name: String
    public let kind: String
    public let status: String
    public let started_at: String
    public let duration_ms: Double
    public let attributes: [String: String]?

    public init(
        trace_id: String, span_id: String, parent_span_id: String? = nil,
        name: String, kind: String, status: String = ObsSpanStatus.ok.rawValue,
        started_at: String = ObsTimestamp.nowISO8601(), duration_ms: Double,
        attributes: [String: String]? = nil
    ) {
        self.trace_id = trace_id
        self.span_id = span_id
        self.parent_span_id = parent_span_id
        self.name = name
        self.kind = kind
        self.status = status
        self.started_at = started_at
        self.duration_ms = duration_ms.isFinite ? max(0, (duration_ms * 1000.0).rounded() / 1000.0) : 0
        self.attributes = attributes
    }
}

public enum ObsFunnelStage: String, Codable, CaseIterable, Hashable, Sendable {
    case dashboard, practice, capture, review, drill, clips, settings
    case clipSprint = "clip_sprint"
}

public enum ObsEdgeStateKind: String, Codable, CaseIterable, Hashable, Sendable {
    case emptyDB = "empty_db"
    case emptyFilter = "empty_filter"
    case untestedSkill = "untested_skill"
    case zeroPendingReview = "zero_pending_review"
    case allGoalsMet = "all_goals_met"
    case ungradedWaiting = "ungraded_waiting"
    case offlineOrNetwork = "offline_or_network"
    case authRequired = "auth_required"
    case permissionDenied = "permission_denied"
    case mediaMissing = "media_missing"
    case mediaFallback = "media_fallback"
    case capturePartial = "capture_partial"
    case captureDuplicate = "capture_duplicate"
    case recordingTooShort = "recording_too_short"
}

public enum ObsErrorCategory: String, Codable, CaseIterable, Hashable, Sendable {
    case database, capture, network, auth, media, audio, permission, validation, render, storage, unknown
    case optimisticRollback = "optimistic_rollback"
}

public enum ObsRecoveryAction: String, Codable, CaseIterable, Hashable, Sendable {
    case retry, dismiss, rollback, reauth, fallback
    case reloadWeb = "reload_web"
    case openSettings = "open_settings"
    case resetFilter = "reset_filter"
    case manualInspect = "manual_inspect"
}

public enum ObsOptimisticOutcome: String, Codable, CaseIterable, Hashable, Sendable {
    case committed, superseded
    case rolledBack = "rolled_back"
}

public enum ObsCaptureStage: String, Codable, CaseIterable, Hashable, Sendable {
    case bridgeExtract = "bridge_extract"
    case parse
    case dedupCheck = "dedup_check"
    case mediaDownload = "media_download"
    case dbCommit = "db_commit"
    case total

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
    case newRecord = "new_record"
    case skippedDuplicate = "skipped_duplicate"
    case upgradedInPlace = "upgraded_in_place"
    case rejectedLowerQuality = "rejected_lower_quality"
    case retakeDistinct = "retake_distinct"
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
    public let hits: Int64
    public let misses: Int64
    public let evictions: Int64
    public let hit_rate: Double

    public init(cache_name: String, hits: Int64, misses: Int64, evictions: Int64 = 0) {
        self.cache_name = cache_name
        self.hits = max(0, hits)
        self.misses = max(0, misses)
        self.evictions = max(0, evictions)
        let total = self.hits + self.misses
        self.hit_rate = total > 0 ? ((Double(self.hits) / Double(total)) * 10_000.0).rounded() / 10_000.0 : 0
    }
}

public struct ObsQueryAndCacheSnapshot: Codable, Equatable, Hashable, Sendable {
    public let total_queries: Int64
    public let slow_query_count: Int64
    public let max_query_ms: Double
    public let avg_query_ms: Double
    public let total_transactions: Int64
    public let slow_transaction_count: Int64
    public let max_transaction_ms: Double
    public let caches: [ObsCacheTelemetrySnapshot]
    public let recent_slow_queries: [ObsSlowQueryRecord]
}

public final class ObsQueryRuntimeTracker: @unchecked Sendable {
    public static let shared = ObsQueryRuntimeTracker()

    private struct CacheCounter {
        var hits: Int64 = 0
        var misses: Int64 = 0
        var evictions: Int64 = 0
    }

    private let lock = UnfairLock()
    private let maxSlowQueries: Int
    private var totalQueries: Int64 = 0
    private var totalQueryMs: Double = 0
    private var slowQueryCount: Int64 = 0
    private var maxQueryMs: Double = 0
    private var totalTransactions: Int64 = 0
    private var slowTransactionCount: Int64 = 0
    private var maxTransactionMs: Double = 0
    private var caches: [String: CacheCounter] = [:]
    private var slowQueries: [ObsSlowQueryRecord] = []

    public init(maxSlowQueries: Int = 32) {
        self.maxSlowQueries = max(4, min(maxSlowQueries, 256))
    }

    public func recordQuery(
        durationMs: Double, sql: String, slowThresholdMs: Double = 100.0, traceId: String? = nil
    ) {
        guard durationMs.isFinite, durationMs >= 0 else { return }
        let isSlow = durationMs >= slowThresholdMs
        let record = isSlow ? ObsSlowQueryRecord(duration_ms: durationMs, sql_preview: sql, is_transaction: false, trace_id: traceId) : nil
        lock.withLock {
            totalQueries += 1
            totalQueryMs += durationMs
            if durationMs > maxQueryMs { maxQueryMs = durationMs }
            if let record {
                slowQueryCount += 1
                slowQueries.append(record)
                if slowQueries.count > maxSlowQueries {
                    slowQueries.removeFirst(slowQueries.count - maxSlowQueries)
                }
            }
        }
    }

    public func recordTransaction(
        durationMs: Double, label: String, slowThresholdMs: Double = 100.0, traceId: String? = nil
    ) {
        guard durationMs.isFinite, durationMs >= 0 else { return }
        let isSlow = durationMs >= slowThresholdMs
        let record = isSlow ? ObsSlowQueryRecord(duration_ms: durationMs, sql_preview: label, is_transaction: true, trace_id: traceId) : nil
        lock.withLock {
            totalTransactions += 1
            if durationMs > maxTransactionMs { maxTransactionMs = durationMs }
            if let record {
                slowTransactionCount += 1
                slowQueries.append(record)
                if slowQueries.count > maxSlowQueries {
                    slowQueries.removeFirst(slowQueries.count - maxSlowQueries)
                }
            }
        }
    }

    public func recordCache(name: String, hit: Bool, eviction: Bool = false) {
        lock.withLock {
            var entry = caches[name] ?? CacheCounter()
            if hit { entry.hits += 1 } else { entry.misses += 1 }
            if eviction { entry.evictions += 1 }
            caches[name] = entry
        }
    }

    public func recordPreparedStatement(hit: Bool, eviction: Bool = false) {
        recordCache(name: "prepared_statement", hit: hit, eviction: eviction)
    }

    public func recordReadCache(hit: Bool, eviction: Bool = false) {
        recordCache(name: "read_cache", hit: hit, eviction: eviction)
    }

    public func recordMediaCache(hit: Bool, eviction: Bool = false) {
        recordCache(name: "media_cache", hit: hit, eviction: eviction)
    }

    public func snapshot() -> ObsQueryAndCacheSnapshot {
        lock.withLock {
            let avgMs = totalQueries > 0 ? ((totalQueryMs / Double(totalQueries)) * 1000.0).rounded() / 1000.0 : 0
            let cacheSnaps = caches.keys.sorted().map { name -> ObsCacheTelemetrySnapshot in
                let c = caches[name] ?? CacheCounter()
                return ObsCacheTelemetrySnapshot(cache_name: name, hits: c.hits, misses: c.misses, evictions: c.evictions)
            }
            return ObsQueryAndCacheSnapshot(
                total_queries: totalQueries,
                slow_query_count: slowQueryCount,
                max_query_ms: (maxQueryMs * 1000.0).rounded() / 1000.0,
                avg_query_ms: avgMs,
                total_transactions: totalTransactions,
                slow_transaction_count: slowTransactionCount,
                max_transaction_ms: (maxTransactionMs * 1000.0).rounded() / 1000.0,
                caches: cacheSnaps,
                recent_slow_queries: Array(slowQueries.reversed())
            )
        }
    }

    public func reset() {
        lock.withLock {
            totalQueries = 0
            totalQueryMs = 0
            slowQueryCount = 0
            maxQueryMs = 0
            totalTransactions = 0
            slowTransactionCount = 0
            maxTransactionMs = 0
            caches.removeAll(keepingCapacity: false)
            slowQueries.removeAll(keepingCapacity: false)
        }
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

    static func beginDrillsInterval(_ name: StaticString) -> ObsSignpostHandle {
        beginInterval(category: "ReviewDrills", name: name)
    }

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
    public var sessionId: String
    public var ts: String
    public let eventType: String
    public let entityType: String?
    public let entityId: String?
    public let durationMs: Int?
    public var metaJSON: String?

    public init(
        sessionId: String = "", ts: String = "", rawEventType: String,
        entityType: String? = nil, entityId: String? = nil, durationMs: Int? = nil, metaJSON: String? = nil
    ) {
        self.sessionId = sessionId
        self.ts = ts
        self.eventType = rawEventType
        self.entityType = entityType
        self.entityId = entityId
        self.durationMs = durationMs
        self.metaJSON = metaJSON
    }
}

public struct ObsAudioPlaySpanDraft: Hashable, Sendable, ObsTimestampedDraft {
    public static let minimumPersistedDurationSec: Double = 0.5
    public var sessionId: String
    public var ts: String
    public let logId: Int64
    public let partIndex: Int
    public let startSec: Double
    public let endSec: Double
    public let playbackRate: Double
    public let trigger: String

    public init(
        sessionId: String = "", ts: String = "", logId: Int64, partIndex: Int,
        startSec: Double, endSec: Double, playbackRate: Double = 1.0, trigger: String
    ) {
        self.sessionId = sessionId
        self.ts = ts
        self.logId = logId
        self.partIndex = partIndex
        self.startSec = startSec
        self.endSec = endSec
        self.playbackRate = playbackRate
        self.trigger = trigger
    }

    public var isPersistable: Bool {
        startSec.isFinite && endSec.isFinite && playbackRate.isFinite
            && playbackRate > 0 && startSec >= 0 && (endSec - startSec) >= Self.minimumPersistedDurationSec
    }
}

public struct ObsCaptureRunDraft: Hashable, Sendable, ObsTimestampedDraft {
    public var runId: String
    public var sessionId: String
    public var ts: String
    public var sourceUrl: String
    public let pageKind: String
    public let captureFingerprint: String?
    public let outcome: String
    public let parseMs: Double
    public let mediaMs: Double
    public let dbMs: Double
    public let payloadBytes: Int
    public let errorCode: String?
    public var errorDetail: String?
    public let rawCaptureId: Int64?
    public let qualityJSON: String?
    public let anomaliesJSON: String?
    public let richnessBefore: Int?
    public let richnessAfter: Int?
    public let metaJSON: String?
    public let savedLogID: Int64?
    public let targetTable: String?
    public let attemptGroupID: String?
    public let parseSource: String?

    public init(
        runId: String = "", sessionId: String = "", ts: String = "",
        sourceUrl: String, pageKind: String, captureFingerprint: String? = nil,
        outcome: ObsCaptureOutcome, parseMs: Double = 0, mediaMs: Double = 0, dbMs: Double = 0,
        payloadBytes: Int = 0, errorCode: String? = nil, errorDetail: String? = nil, rawCaptureId: Int64? = nil,
        qualityJSON: String? = nil, anomaliesJSON: String? = nil,
        richnessBefore: Int? = nil, richnessAfter: Int? = nil, metaJSON: String? = nil,
        savedLogID: Int64? = nil, targetTable: String? = nil, attemptGroupID: String? = nil, parseSource: String? = nil
    ) {
        self.runId = runId
        self.sessionId = sessionId
        self.ts = ts
        self.sourceUrl = sourceUrl
        self.pageKind = pageKind
        self.captureFingerprint = captureFingerprint
        self.outcome = outcome.rawValue
        self.parseMs = parseMs
        self.mediaMs = mediaMs
        self.dbMs = dbMs
        self.payloadBytes = payloadBytes
        self.errorCode = errorCode
        self.errorDetail = errorDetail
        self.rawCaptureId = rawCaptureId
        self.qualityJSON = qualityJSON
        self.anomaliesJSON = anomaliesJSON
        self.richnessBefore = richnessBefore
        self.richnessAfter = richnessAfter
        self.metaJSON = metaJSON
        self.savedLogID = savedLogID
        self.targetTable = targetTable
        self.attemptGroupID = attemptGroupID
        self.parseSource = parseSource
    }
}

public struct ObsPerfSampleDraft: Hashable, Sendable, ObsTimestampedDraft {
    public var sessionId: String
    public var ts: String
    public let sampleKind: String
    public let metricName: String
    public let value: Double
    public let unit: String
    public let metaJSON: String?

    public init(
        sessionId: String = "", ts: String = "", sampleKind: ObsPerfSampleKind,
        metricName: String, value: Double, unit: String, metaJSON: String? = nil
    ) {
        self.sessionId = sessionId
        self.ts = ts
        self.sampleKind = sampleKind.rawValue
        self.metricName = metricName
        self.value = value
        self.unit = unit
        self.metaJSON = metaJSON
    }
}

public struct ObsBatch: Sendable {
    public var uiEvents: [ObsUIEventDraft] = []
    public var audioSpans: [ObsAudioPlaySpanDraft] = []
    public var captureRuns: [ObsCaptureRunDraft] = []
    public var perfSamples: [ObsPerfSampleDraft] = []

    public init(
        uiEvents: [ObsUIEventDraft] = [], audioSpans: [ObsAudioPlaySpanDraft] = [],
        captureRuns: [ObsCaptureRunDraft] = [], perfSamples: [ObsPerfSampleDraft] = []
    ) {
        self.uiEvents = uiEvents
        self.audioSpans = audioSpans
        self.captureRuns = captureRuns
        self.perfSamples = perfSamples
    }

    public var totalCount: Int { uiEvents.count + audioSpans.count + captureRuns.count + perfSamples.count }
    public var isEmpty: Bool { totalCount == 0 }
}

public struct ObsCaptureRunRecord: Codable, Identifiable, Hashable, Sendable {
    public let id: Int64
    public let run_id: String
    public let session_id: String
    public let ts: String
    public let source_url: String
    public let page_kind: String
    public let capture_fingerprint: String?
    public let outcome: String
    public let parse_ms: Double
    public let media_ms: Double
    public let db_ms: Double
    public let payload_bytes: Int
    public let error_code: String?
    public let error_detail: String?
    public let raw_capture_id: Int64?
    public let quality_json: String?
    public let anomalies_json: String?
    public let richness_before: Int?
    public let richness_after: Int?
    public let meta_json: String?
    public let saved_log_id: Int64?
    public let target_table: String?
    public let attempt_group_id: String?
    public let parse_source: String?

    public init(
        id: Int64, run_id: String, session_id: String, ts: String, source_url: String, page_kind: String,
        capture_fingerprint: String?, outcome: String, parse_ms: Double, media_ms: Double,
        db_ms: Double, payload_bytes: Int, error_code: String?, error_detail: String?, raw_capture_id: Int64?,
        quality_json: String?, anomalies_json: String?, richness_before: Int?, richness_after: Int?, meta_json: String?,
        saved_log_id: Int64? = nil, target_table: String? = nil, attempt_group_id: String? = nil, parse_source: String? = nil
    ) {
        self.id = id
        self.run_id = run_id
        self.session_id = session_id
        self.ts = ts
        self.source_url = source_url
        self.page_kind = page_kind
        self.capture_fingerprint = capture_fingerprint
        self.outcome = outcome
        self.parse_ms = parse_ms
        self.media_ms = media_ms
        self.db_ms = db_ms
        self.payload_bytes = payload_bytes
        self.error_code = error_code
        self.error_detail = error_detail
        self.raw_capture_id = raw_capture_id
        self.quality_json = quality_json
        self.anomalies_json = anomalies_json
        self.richness_before = richness_before
        self.richness_after = richness_after
        self.meta_json = meta_json
        self.saved_log_id = saved_log_id
        self.target_table = target_table
        self.attempt_group_id = attempt_group_id
        self.parse_source = parse_source
    }
}

public struct ObsUIEventRecord: Codable, Identifiable, Hashable, Sendable {
    public let id: Int64
    public let session_id: String
    public let ts: String
    public let event_type: String
    public let entity_type: String?
    public let entity_id: String?
    public let duration_ms: Int?
    public let meta_json: String?
}

public struct ObsSessionRecord: Codable, Identifiable, Hashable, Sendable {
    public var id: String { session_id }
    public let session_id: String
    public let started_at: String
    public let ended_at: String?
    public let app_version: String?
    public let build_version: String?
    public let git_sha: String?
    public let os_version: String?
    public let schema_version: String?
}

public struct ObsRecentErrorEvent: Codable, Equatable, Hashable, Sendable {
    public let ts: String
    public let source: String
    public let code: String?
    public let message: String

    public init(ts: String = ObsTimestamp.nowISO8601(), source: String, code: String? = nil, message: String) {
        self.ts = ts
        self.source = source
        self.code = code
        self.message = message
    }
}

public struct RawCapturePruneResult: Codable, Equatable, Hashable, Sendable {
    public let pruned_count: Int
    public let reclaimed_bytes: Int
    public let preserved_anomalous_count: Int
    public let kept_latest_clean_count: Int
}

public struct ObsPruneResult: Codable, Equatable, Hashable, Sendable {
    public let ui_events_deleted: Int
    public let perf_samples_deleted: Int
    public let audio_spans_deleted: Int
    public let capture_runs_deleted: Int
    public let total_deleted: Int
}

public struct WALCheckpointResult: Codable, Equatable, Hashable, Sendable {
    public let busy: Int
    public let log_frames: Int
    public let checkpointed_frames: Int
    public let wal_bytes_before: Int64
    public let wal_bytes_after: Int64
}

public struct RawCaptureDetail: Codable, Identifiable, Hashable, Sendable {
    public let id: Int64
    public let source_url: String
    public let page_title: String
    public let skill_hint: String
    public let payload_json: String
    public let payload_bytes: Int
    public let status: String
    public let linked_log_id: Int64?
    public let created_at: String
    public let related_run_ids: [String]
}

public struct DatabaseHealthTableStat: Codable, Hashable, Sendable {
    public let name: String
    public let row_count: Int64
    public let approx_bytes: Int64?
}

public struct DatabaseRuntimeMetrics: Codable, Equatable, Hashable, Sendable {
    public let busy_retry_count: Int64
    public let slow_query_count: Int64
    public let max_query_ms: Double
}

public struct DatabaseHealthReport: Codable, Hashable, Sendable {
    public let database_path: String
    public let is_read_only: Bool
    public let journal_mode: String
    public let user_version: Int64
    public let schema_version: String?
    public let page_size: Int64
    public let page_count: Int64
    public let freelist_count: Int64
    public let db_file_bytes: Int64
    public let wal_file_bytes: Int64
    public let shm_file_bytes: Int64
    public let quick_check_ok: Bool
    public let quick_check_messages: [String]
    public let foreign_key_violations: Int
    public let tables: [DatabaseHealthTableStat]
    public let raw_captures_by_status: [String: Int]
    public let db_busy_retries: Int64
    public let slow_query_count: Int64
}
