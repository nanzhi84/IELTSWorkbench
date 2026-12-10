import Darwin
import Foundation

// MARK: - Timestamp & Compact JSON Utilities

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
}

// MARK: - Canonical Event / Outcome / Metric Enums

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
}

public enum ObsAudioTrigger: String, Codable, CaseIterable, Hashable, Sendable {
    case playButton = "play_button"
    case blockClick = "block_click"
    case seek = "seek"
    case questionJump = "question_jump"
    case replay = "replay"
    case autoContinue = "auto_continue"
    case manual = "manual"
}

public enum ObsCaptureOutcome: String, Codable, CaseIterable, Hashable, Sendable {
    case saved = "saved"
    case upgraded = "upgraded"
    case skippedDuplicate = "skipped_duplicate"
    case incomplete = "incomplete"
    case parseError = "parse_error"
    case mediaFailed = "media_failed"
    case cancelledSuperseded = "cancelled_superseded"
    case userDismissed = "user_dismissed"

    public var isFailure: Bool { self == .incomplete || self == .parseError || self == .mediaFailed }
}

public enum ObsPerfSampleKind: String, Codable, CaseIterable, Hashable, Sendable {
    case launch, fluidity, memory, cpu, energy, disk, stability
}

public enum ObsPerfMetricName {
    public static let preMainMs = "pre_main_ms"
    public static let firstFrameMs = "first_frame_ms"
    public static let ttiMs = "tti_ms"
    public static let warmResumeMs = "warm_resume_ms"
    public static let hangMs = "hang_ms"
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
}

// MARK: - Write Drafts

public struct ObsUIEventDraft: Hashable, Sendable {
    public var sessionId: String
    public var ts: String
    public let eventType: String
    public let entityType: String?
    public let entityId: String?
    public let durationMs: Int?
    public let metaJSON: String?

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

public struct ObsAudioPlaySpanDraft: Hashable, Sendable {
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

public struct ObsCaptureRunDraft: Hashable, Sendable {
    public var runId: String
    public var sessionId: String
    public var ts: String
    public let sourceUrl: String
    public let pageKind: String
    public let captureFingerprint: String?
    public let outcome: String
    public let jsRetries: Int
    public let parseMs: Double
    public let mediaMs: Double
    public let dbMs: Double
    public let payloadBytes: Int
    public let errorCode: String?
    public let errorDetail: String?
    public let rawCaptureId: Int64?
    public let qualityJSON: String?
    public let anomaliesJSON: String?
    public let richnessBefore: Int?
    public let richnessAfter: Int?
    public let metaJSON: String?

    public init(
        runId: String = "", sessionId: String = "", ts: String = "",
        sourceUrl: String, pageKind: String, captureFingerprint: String? = nil,
        outcome: ObsCaptureOutcome, jsRetries: Int = 0, parseMs: Double = 0, mediaMs: Double = 0, dbMs: Double = 0,
        payloadBytes: Int = 0, errorCode: String? = nil, errorDetail: String? = nil, rawCaptureId: Int64? = nil,
        qualityJSON: String? = nil, anomaliesJSON: String? = nil,
        richnessBefore: Int? = nil, richnessAfter: Int? = nil, metaJSON: String? = nil
    ) {
        self.init(
            runId: runId, sessionId: sessionId, ts: ts, sourceUrl: sourceUrl, pageKind: pageKind,
            captureFingerprint: captureFingerprint, rawOutcome: outcome.rawValue, jsRetries: jsRetries,
            parseMs: parseMs, mediaMs: mediaMs, dbMs: dbMs, payloadBytes: payloadBytes,
            errorCode: errorCode, errorDetail: errorDetail, rawCaptureId: rawCaptureId,
            qualityJSON: qualityJSON, anomaliesJSON: anomaliesJSON,
            richnessBefore: richnessBefore, richnessAfter: richnessAfter, metaJSON: metaJSON
        )
    }

    public init(
        runId: String = "", sessionId: String = "", ts: String = "",
        sourceUrl: String, pageKind: String, captureFingerprint: String? = nil,
        rawOutcome: String, jsRetries: Int = 0, parseMs: Double = 0, mediaMs: Double = 0, dbMs: Double = 0,
        payloadBytes: Int = 0, errorCode: String? = nil, errorDetail: String? = nil, rawCaptureId: Int64? = nil,
        qualityJSON: String? = nil, anomaliesJSON: String? = nil,
        richnessBefore: Int? = nil, richnessAfter: Int? = nil, metaJSON: String? = nil
    ) {
        self.runId = runId
        self.sessionId = sessionId
        self.ts = ts
        self.sourceUrl = sourceUrl
        self.pageKind = pageKind
        self.captureFingerprint = captureFingerprint
        self.outcome = rawOutcome
        self.jsRetries = jsRetries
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
    }
}

public struct ObsPerfSampleDraft: Hashable, Sendable {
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
        self.init(
            sessionId: sessionId, ts: ts, rawSampleKind: sampleKind.rawValue,
            metricName: metricName, value: value, unit: unit, metaJSON: metaJSON
        )
    }

    public init(
        sessionId: String = "", ts: String = "", rawSampleKind: String,
        metricName: String, value: Double, unit: String, metaJSON: String? = nil
    ) {
        self.sessionId = sessionId
        self.ts = ts
        self.sampleKind = rawSampleKind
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

// MARK: - Persisted Records & Query Models (Wire Schema)

public struct ObsCaptureRunRecord: Codable, Identifiable, Hashable, Sendable {
    public let id: Int64
    public let run_id: String
    public let session_id: String
    public let ts: String
    public let source_url: String
    public let page_kind: String
    public let capture_fingerprint: String?
    public let outcome: String
    public let js_retries: Int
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

    public var isRegression: Bool {
        richness_before.flatMap { b in richness_after.map { $0 < b } } ?? false
    }

    public var hasNonEmptyAnomalies: Bool {
        DataDomainUtil.nonEmpty(anomalies_json).map { $0 != "[]" && $0 != "null" } ?? false
    }

    public var hasIssue: Bool {
        (ObsCaptureOutcome(rawValue: outcome)?.isFailure ?? false)
            || hasNonEmptyAnomalies || isRegression || DataDomainUtil.nonEmpty(error_code) != nil
    }
}

public struct RawCapturePruneResult: Codable, Equatable, Hashable, Sendable {
    public let pruned_count: Int
    public let reclaimed_bytes: Int
    public let preserved_anomalous_count: Int
    public let kept_latest_clean_count: Int
}
