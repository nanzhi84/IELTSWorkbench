import Darwin
import Foundation
import SQLite3

public struct ObsCaptureAuditReport: Codable, Hashable, Sendable {
    public let total_runs_scanned, issue_count, parse_error_count, media_failed_count, incomplete_count, anomalous_count, regression_count: Int
    public let outcome_counts: [String: Int]
    public let issues: [ObsCaptureRunRecord]
    public let duplicate_active_canonical_count: Int

    public init(
        total_runs_scanned: Int, issue_count: Int, parse_error_count: Int, media_failed_count: Int,
        incomplete_count: Int, anomalous_count: Int, regression_count: Int,
        outcome_counts: [String: Int], issues: [ObsCaptureRunRecord],
        duplicate_active_canonical_count: Int = 0
    ) {
        self.total_runs_scanned = total_runs_scanned; self.issue_count = issue_count
        self.parse_error_count = parse_error_count; self.media_failed_count = media_failed_count
        self.incomplete_count = incomplete_count; self.anomalous_count = anomalous_count
        self.regression_count = regression_count; self.outcome_counts = outcome_counts
        self.issues = issues; self.duplicate_active_canonical_count = duplicate_active_canonical_count
    }

    private enum CodingKeys: String, CodingKey {
        case total_runs_scanned, issue_count, parse_error_count, media_failed_count
        case incomplete_count, anomalous_count, regression_count, outcome_counts, issues
        case duplicate_active_canonical_count
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.init(
            total_runs_scanned: try c.def(.total_runs_scanned, 0), issue_count: try c.def(.issue_count, 0),
            parse_error_count: try c.def(.parse_error_count, 0), media_failed_count: try c.def(.media_failed_count, 0),
            incomplete_count: try c.def(.incomplete_count, 0), anomalous_count: try c.def(.anomalous_count, 0),
            regression_count: try c.def(.regression_count, 0), outcome_counts: try c.def(.outcome_counts, [:]),
            issues: try c.def(.issues, []),
            duplicate_active_canonical_count: try c.def(.duplicate_active_canonical_count, 0)
        )
    }
}

public struct ObsEntityCount: Codable, Hashable, Sendable {
    public let entity_type, entity_id: String
    public let count: Int
    public let total_duration_ms: Int64
}

public struct ObsSessionSummary: Codable, Hashable, Sendable {
    public let session_id, first_ts, last_ts: String
    public let event_count: Int
}

public struct ObsUIEventsSummary: Codable, Hashable, Sendable {
    public let total_events, session_count: Int
    public let by_event_type: [String: Int]
    public let top_tests, top_questions, top_clips: [ObsEntityCount]
    public let recent_sessions: [ObsSessionSummary]
}

public struct ObsAudioLogPartStat: Codable, Hashable, Sendable {
    public let log_id: Int64
    public let part_index, span_count: Int
    public let total_played_sec, avg_playback_rate: Double
    public let triggers: [String: Int]
}

public struct ObsTranscriptBlockHeat: Codable, Hashable, Sendable {
    public let log_id: Int64
    public let part_index, hit_count: Int
    public let block_id, label, text_preview: String
    public let start_sec, end_sec, total_overlap_sec: Double
}

public struct ObsAudioPlaySummary: Codable, Hashable, Sendable {
    public let total_spans: Int
    public let total_played_sec: Double
    public let per_log_part: [ObsAudioLogPartStat]
    public let transcript_block_heat: [ObsTranscriptBlockHeat]
}

public struct ObsCaptureRunsSummary: Codable, Hashable, Sendable {
    public let total_runs, success_count, skipped_duplicate_count, failure_count, cancelled_count, user_dismissed_count: Int
    public let snapshot_fallback_count, dom_fallback_count, attempt_group_count: Int
    public let overall_success_rate, effective_success_rate: Double
    public let avg_parse_ms, p50_parse_ms, p95_parse_ms, p99_parse_ms: Double
    public let avg_media_ms, p50_media_ms, p95_media_ms, p99_media_ms: Double
    public let avg_db_ms, p50_db_ms, p95_db_ms, p99_db_ms: Double
    public let dedup_hit_rate: Double
    public let upgrade_count: Int
    public let by_parse_source, by_outcome: [String: Int]

    public init(
        total_runs: Int, success_count: Int, skipped_duplicate_count: Int, failure_count: Int,
        cancelled_count: Int, user_dismissed_count: Int, snapshot_fallback_count: Int, dom_fallback_count: Int,
        attempt_group_count: Int, overall_success_rate: Double, effective_success_rate: Double,
        avg_parse_ms: Double, p50_parse_ms: Double, p95_parse_ms: Double, p99_parse_ms: Double = 0,
        avg_media_ms: Double, p50_media_ms: Double, p95_media_ms: Double, p99_media_ms: Double = 0,
        avg_db_ms: Double, p50_db_ms: Double, p95_db_ms: Double, p99_db_ms: Double = 0,
        dedup_hit_rate: Double = 0, upgrade_count: Int = 0, by_parse_source: [String: Int] = [:],
        by_outcome: [String: Int]
    ) {
        (self.total_runs, self.success_count, self.skipped_duplicate_count, self.failure_count) =
            (total_runs, success_count, skipped_duplicate_count, failure_count)
        (self.cancelled_count, self.user_dismissed_count, self.snapshot_fallback_count, self.dom_fallback_count) =
            (cancelled_count, user_dismissed_count, snapshot_fallback_count, dom_fallback_count)
        (self.attempt_group_count, self.overall_success_rate, self.effective_success_rate) =
            (attempt_group_count, overall_success_rate, effective_success_rate)
        (self.avg_parse_ms, self.p50_parse_ms, self.p95_parse_ms, self.p99_parse_ms) =
            (avg_parse_ms, p50_parse_ms, p95_parse_ms, p99_parse_ms)
        (self.avg_media_ms, self.p50_media_ms, self.p95_media_ms, self.p99_media_ms) =
            (avg_media_ms, p50_media_ms, p95_media_ms, p99_media_ms)
        (self.avg_db_ms, self.p50_db_ms, self.p95_db_ms, self.p99_db_ms) =
            (avg_db_ms, p50_db_ms, p95_db_ms, p99_db_ms)
        (self.dedup_hit_rate, self.upgrade_count, self.by_parse_source, self.by_outcome) =
            (dedup_hit_rate, upgrade_count, by_parse_source, by_outcome)
    }
}

public struct ObsScreenDwellStat: Codable, Hashable, Sendable {
    public let screen: String
    public let impressions: Int
    public let total_dwell_ms: Int64
    public let avg_dwell_ms: Double
}

public struct ObsUXTelemetrySummary: Codable, Hashable, Sendable {
    public let screen_impressions: [ObsScreenDwellStat]
    public let funnel_transitions: [String: Int]
    public let optimistic_total, optimistic_committed, optimistic_rolled_back: Int
    public let optimistic_rollback_rate: Double
    public let edge_state_counts, error_by_category, recovery_by_action, capture_dedup_by_outcome: [String: Int]
    public let settings_change_count: Int
}

public struct ObsReviewDrillSkillStat: Codable, Hashable, Sendable {
    public let skill: String
    public let attempt_count, passed_count, failed_count, submitted_count: Int
    public let pass_rate: Double
}

public struct ObsReviewDrillsSummary: Codable, Hashable, Sendable {
    public let session_total, session_passed_count, session_submitted_count, session_abandoned_count: Int
    public let session_by_outcome: [String: Int]
    public let attempt_total, attempt_passed_count, attempt_failed_count, attempt_submitted_count: Int
    public let attempt_pass_rate: Double
    public let attempt_by_skill: [ObsReviewDrillSkillStat]
    public let attempt_fail_reasons: [String: Int]
    public let recording_total, recording_success_count, recording_failed_count, recording_mic_denied_count, recording_too_short_count: Int
    public let recording_by_outcome: [String: Int]
    public let sync_count, grade_batch_count, grade_passed_count, grade_retry_count: Int
}

public struct ObsSummaryReport: Codable, Hashable, Sendable {
    public let ui_events: ObsUIEventsSummary
    public let audio_play_spans: ObsAudioPlaySummary
    public let capture_runs: ObsCaptureRunsSummary
    public let review_drills_summary: ObsReviewDrillsSummary?
    public let ux_telemetry: ObsUXTelemetrySummary?
    public let input_events_count: Int
    public let audio_events_count: Int
    public let speaking_audio_takes_count: Int

    public init(
        ui_events: ObsUIEventsSummary, audio_play_spans: ObsAudioPlaySummary, capture_runs: ObsCaptureRunsSummary,
        review_drills_summary: ObsReviewDrillsSummary? = nil, ux_telemetry: ObsUXTelemetrySummary? = nil,
        input_events_count: Int = 0, audio_events_count: Int = 0, speaking_audio_takes_count: Int = 0
    ) {
        (self.ui_events, self.audio_play_spans, self.capture_runs, self.review_drills_summary, self.ux_telemetry) =
            (ui_events, audio_play_spans, capture_runs, review_drills_summary, ux_telemetry)
        self.input_events_count = input_events_count
        self.audio_events_count = audio_events_count
        self.speaking_audio_takes_count = speaking_audio_takes_count
    }

    private enum CodingKeys: String, CodingKey {
        case ui_events, audio_play_spans, capture_runs, review_drills_summary, ux_telemetry
        case input_events_count, audio_events_count, speaking_audio_takes_count
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.init(
            ui_events: try c.decode(ObsUIEventsSummary.self, forKey: .ui_events),
            audio_play_spans: try c.decode(ObsAudioPlaySummary.self, forKey: .audio_play_spans),
            capture_runs: try c.decode(ObsCaptureRunsSummary.self, forKey: .capture_runs),
            review_drills_summary: try c.decodeIfPresent(ObsReviewDrillsSummary.self, forKey: .review_drills_summary),
            ux_telemetry: try c.decodeIfPresent(ObsUXTelemetrySummary.self, forKey: .ux_telemetry),
            input_events_count: try c.def(.input_events_count, 0),
            audio_events_count: try c.def(.audio_events_count, 0),
            speaking_audio_takes_count: try c.def(.speaking_audio_takes_count, 0)
        )
    }
}

public struct ObsPerfMetricAggregate: Codable, Hashable, Sendable {
    public let sample_kind, metric_name, unit, latest_ts: String
    public let count: Int
    public let min, max, avg, p50, p95, p99, latest, sum: Double

    private enum CodingKeys: String, CodingKey {
        case sample_kind, metric_name, unit, latest_ts, count, min, max, avg, p50, p95, p99, latest, sum
    }

    public init(
        sample_kind: String, metric_name: String, unit: String, latest_ts: String, count: Int,
        min: Double, max: Double, avg: Double, p50: Double, p95: Double, p99: Double? = nil, latest: Double,
        sum: Double? = nil
    ) {
        (self.sample_kind, self.metric_name, self.unit, self.latest_ts, self.count) =
            (sample_kind, metric_name, unit, latest_ts, count)
        (self.min, self.max, self.avg, self.p50, self.p95, self.p99, self.latest) =
            (min, max, avg, p50, p95, p99 ?? p95, latest)
        self.sum = sum ?? (avg * Double(count))
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let sampleKind = try c.decode(String.self, forKey: .sample_kind)
        let metricName = try c.decode(String.self, forKey: .metric_name)
        let unit = try c.decode(String.self, forKey: .unit)
        let latestTs = try c.decode(String.self, forKey: .latest_ts)
        let count = try c.decode(Int.self, forKey: .count)
        let min = try c.decode(Double.self, forKey: .min)
        let max = try c.decode(Double.self, forKey: .max)
        let avg = try c.decode(Double.self, forKey: .avg)
        let p50 = try c.decode(Double.self, forKey: .p50)
        let p95 = try c.decode(Double.self, forKey: .p95)
        let p99 = try c.decodeIfPresent(Double.self, forKey: .p99)
        let latest = try c.decode(Double.self, forKey: .latest)
        let sum = try c.decodeIfPresent(Double.self, forKey: .sum)
        self.init(
            sample_kind: sampleKind, metric_name: metricName, unit: unit, latest_ts: latestTs, count: count,
            min: min, max: max, avg: avg, p50: p50, p95: p95, p99: p99, latest: latest, sum: sum
        )
    }
}

public struct ObsPerfReport: Codable, Hashable, Sendable {
    public let total_samples: Int
    public let by_category: [String: [ObsPerfMetricAggregate]]
    public let live_sample: RuntimePerfSnapshot?

    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(total_samples, forKey: .total_samples)
        try c.encode(by_category, forKey: .by_category)
        try c.encOrNil(live_sample, forKey: .live_sample)
    }
}

public enum ObsSLOStatus: String, Codable, CaseIterable, Hashable, Sendable {
    case healthy, warning, critical
    case noData = "no_data"
}

public struct ObsSLOCheckResult: Codable, Hashable, Sendable {
    public let id, title: String
    public let status: ObsSLOStatus
    public let observed_summary, target_summary: String
    public let sample_count: Int
    public let metric_value: Double?
}

public struct ObsSLOReport: Codable, Hashable, Sendable {
    public let evaluated_at: String
    public let overall_status: ObsSLOStatus
    public let healthy_count, warning_count, critical_count, no_data_count: Int
    public let checks: [ObsSLOCheckResult]
    public let latency_highlights: [ObsPerfMetricAggregate]
    public let capture_dedup_rate, capture_effective_success_rate, error_rate, optimistic_rollback_rate: Double
    public let cache_hit_rates: [String: Double]
    public let dropped_overflow_total, failed_flush_total: Int
    public let wal_file_bytes: Int64
    public let obs_row_ratio: Double
    public let obs_bytes_ratio: Double?
}

public struct ObsTraceEntry: Codable, Hashable, Sendable {
    public let source, ts, session_id: String
    public let span_id, parent_span_id: String?
    public let name: String
    public let kind, status: String?
    public let duration_ms: Double?
    public let entity_type, entity_id, meta_json: String?
}

public struct ObsTraceTimeline: Codable, Hashable, Sendable {
    public let trace_id: String
    public let entry_count: Int
    public let started_at, ended_at: String?
    public let span_count, error_count: Int
    public let entries: [ObsTraceEntry]
}

public struct ObsDiagnosticsBundle: Codable, Hashable, Sendable {
    public let health: DatabaseHealthReport
    public let summary: ObsSummaryReport
    public let perf: ObsPerfReport
    public let audit: ObsCaptureAuditReport
    public let slo: ObsSLOReport
}

extension DatabaseManager {
    public static let defaultDiagnosticsWindowDays: Int = 30

    public static func recentWindowSinceISO(days: Int = defaultDiagnosticsWindowDays, now: Date = Date()) -> String {
        ObsTimestamp.formatISO8601(now.addingTimeInterval(-Double(max(1, days)) * 86_400.0))
    }

    private static let prunedRawPayloadTombstone = #"{"pruned":true}"#

    private static let obsRegressionPredicateSQL = """
    (richness_before IS NOT NULL AND richness_after IS NOT NULL AND richness_after < richness_before
     AND outcome NOT IN ('skipped_duplicate', 'cancelled_superseded'))
    """

    private static let obsAnomalousPredicateSQL = """
    (anomalies_json IS NOT NULL AND TRIM(anomalies_json) NOT IN ('', '[]', 'null'))
    """

    private static let obsIssuePredicateSQL = """
    (outcome IN ('parse_error', 'media_failed', 'incomplete')
     OR (error_code IS NOT NULL AND TRIM(error_code) != '')
     OR \(obsAnomalousPredicateSQL)
     OR \(obsRegressionPredicateSQL))
    """

    @discardableResult
    public func insertObservabilityBatch(_ batch: ObsBatch, alreadyNormalized: Bool = false) throws -> Int {
        guard !batch.isEmpty else { return 0 }
        return try performObservabilityWrite { conn in
            try inTransaction(on: conn) {
                var written = 0
                func writeBatch<T>(_ items: [T], sql: String, bind: (OpaquePointer, T) -> Void) throws {
                    guard !items.isEmpty else { return }
                    try conn.execBatch(sql, items: items, bind: bind)
                    written += items.count
                }

                try writeBatch(
                    batch.uiEvents,
                    sql: """
                    INSERT INTO obs_ui_events (
                        session_id, ts, event_type, entity_type, entity_id, duration_ms, meta_json,
                        source, surface, control_id, trace_id
                    ) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?);
                    """
                ) {
                    let normalizedMeta = alreadyNormalized
                        ? $1.metaJSON
                        : ObsCompactJSON.normalizeUIEventMetaJSON($1.metaJSON, eventType: $1.eventType)
                    let resolvedTrace = alreadyNormalized
                        ? $1.traceId
                        : (DataDomainUtil.nonEmpty($1.traceId) ?? ObsMetaDict(normalizedMeta)?.str("trace_id"))
                    bindParams(
                        $0, $1.sessionId, $1.ts, $1.eventType, $1.entityType,
                        $1.entityId, $1.durationMs.map(Int64.init), normalizedMeta,
                        $1.source, $1.surface, $1.controlId, resolvedTrace
                    )
                }

                try writeBatch(
                    batch.inputEvents,
                    sql: """
                    INSERT INTO obs_input_events (
                        session_id, ts, source, surface, field_name, action, entity_type, entity_id,
                        trigger, content_text, previous_text, content_hash, outcome, meta_json
                    ) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?);
                    """
                ) {
                    let cappedContent = alreadyNormalized
                        ? $1.contentText
                        : ObsSanitizer.capLearningContent($1.contentText, maxLength: ObsSanitizer.maxInputContentLength)
                    let cappedPrev = alreadyNormalized
                        ? $1.previousText
                        : $1.previousText.map { ObsSanitizer.capLearningContent($0, maxLength: ObsSanitizer.maxInputContentLength) }
                    let hash = alreadyNormalized
                        ? $1.contentHash
                        : (DataDomainUtil.nonEmpty($1.contentHash) ?? ObsSanitizer.sha256Hex(cappedContent))
                    let normalizedMeta = alreadyNormalized ? $1.metaJSON : ObsCompactJSON.normalizeOptionalMetaJSON($1.metaJSON)
                    bindParams(
                        $0, $1.sessionId, $1.ts, $1.source, $1.surface, $1.fieldName, $1.action,
                        $1.entityType, $1.entityId, $1.trigger, cappedContent, cappedPrev, hash,
                        $1.outcome, normalizedMeta
                    )
                }

                try writeBatch(
                    alreadyNormalized ? batch.audioSpans : batch.audioSpans.filter(\.isPersistable),
                    sql: """
                    INSERT INTO obs_audio_play_spans (
                        session_id, ts, log_id, part_index, start_sec, end_sec, playback_rate, trigger,
                        skill, entity_type, entity_id, speaking_turn_id, review_drill_id,
                        bar_surface, track_kind, audio_take_id, audio_local_path, play_session_id,
                        track_duration_sec, wall_listened_ms, end_reason, coverage_ratio, coord_space
                    ) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?);
                    """
                ) {
                    bindParams(
                        $0, $1.sessionId, $1.ts, $1.logId, $1.partIndex,
                        $1.startSec, $1.endSec, $1.playbackRate, $1.trigger,
                        $1.skill, $1.entityType, $1.entityId, $1.speakingTurnId, $1.reviewDrillId,
                        $1.barSurface, $1.trackKind, $1.audioTakeId, $1.audioLocalPath, $1.playSessionId,
                        $1.trackDurationSec, $1.wallListenedMs.map(Int64.init), $1.endReason, $1.coverageRatio,
                        $1.coordSpace
                    )
                }

                try writeBatch(
                    alreadyNormalized ? batch.audioEvents : batch.audioEvents.filter { !DataDomainUtil.trimWS($0.action).isEmpty },
                    sql: """
                    INSERT INTO obs_audio_events (
                        session_id, ts, play_session_id, source, skill, bar_surface, entity_type, entity_id,
                        speaking_turn_id, review_drill_id, track_kind, audio_take_id, audio_local_path,
                        action, from_sec, to_sec, delta_sec, track_duration_sec, from_rate, to_rate,
                        was_playing, trigger, end_reason, meta_json
                    ) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?);
                    """
                ) {
                    let normalizedMeta = alreadyNormalized ? $1.metaJSON : ObsCompactJSON.normalizeOptionalMetaJSON($1.metaJSON)
                    bindParams(
                        $0, $1.sessionId, $1.ts, $1.playSessionId, $1.source, $1.skill, $1.barSurface,
                        $1.entityType, $1.entityId, $1.speakingTurnId, $1.reviewDrillId,
                        $1.trackKind, $1.audioTakeId, $1.audioLocalPath, $1.action,
                        $1.fromSec, $1.toSec, $1.deltaSec, $1.trackDurationSec, $1.fromRate, $1.toRate,
                        $1.wasPlaying.map { Int64($0 ? 1 : 0) }, $1.trigger, $1.endReason,
                        normalizedMeta
                    )
                }

                try writeBatch(
                    batch.captureRuns,
                    sql: """
                    INSERT INTO obs_capture_runs (
                        run_id, session_id, ts, source_url, page_kind, capture_fingerprint, outcome,
                        parse_ms, media_ms, db_ms, payload_bytes, error_code, error_detail, raw_capture_id,
                        quality_json, anomalies_json, richness_before, richness_after, meta_json,
                        saved_log_id, target_table, attempt_group_id, parse_source
                    ) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
                    ON CONFLICT(run_id) DO UPDATE SET
                        ts = excluded.ts,
                        capture_fingerprint = COALESCE(excluded.capture_fingerprint, obs_capture_runs.capture_fingerprint),
                        outcome = excluded.outcome,
                        parse_ms = excluded.parse_ms, media_ms = excluded.media_ms, db_ms = excluded.db_ms,
                        payload_bytes = excluded.payload_bytes, error_code = excluded.error_code, error_detail = excluded.error_detail,
                        raw_capture_id = COALESCE(excluded.raw_capture_id, obs_capture_runs.raw_capture_id),
                        quality_json = COALESCE(excluded.quality_json, obs_capture_runs.quality_json),
                        anomalies_json = COALESCE(excluded.anomalies_json, obs_capture_runs.anomalies_json),
                        richness_before = COALESCE(excluded.richness_before, obs_capture_runs.richness_before),
                        richness_after = COALESCE(excluded.richness_after, obs_capture_runs.richness_after),
                        meta_json = COALESCE(excluded.meta_json, obs_capture_runs.meta_json),
                        saved_log_id = COALESCE(excluded.saved_log_id, obs_capture_runs.saved_log_id),
                        target_table = COALESCE(excluded.target_table, obs_capture_runs.target_table),
                        attempt_group_id = COALESCE(excluded.attempt_group_id, obs_capture_runs.attempt_group_id),
                        parse_source = COALESCE(excluded.parse_source, obs_capture_runs.parse_source);
                    """
                ) { stmt, r in
                    let cleanURL = alreadyNormalized ? r.sourceUrl : ObsSanitizer.sanitizeURL(r.sourceUrl)
                    let cleanDetail = alreadyNormalized ? r.errorDetail : ObsSanitizer.sanitizeOptionalText(r.errorDetail, maxLength: 512)
                    let normalizedMeta = alreadyNormalized ? r.metaJSON : ObsCompactJSON.normalizeOptionalMetaJSON(r.metaJSON)
                    bindParams(
                        stmt, r.runId, r.sessionId, r.ts, cleanURL, r.pageKind, r.captureFingerprint,
                        r.outcome, r.parseMs.isFinite ? r.parseMs : 0, r.mediaMs.isFinite ? r.mediaMs : 0,
                        r.dbMs.isFinite ? r.dbMs : 0, r.payloadBytes, r.errorCode, cleanDetail,
                        r.rawCaptureId, r.qualityJSON, r.anomaliesJSON, r.richnessBefore, r.richnessAfter,
                        normalizedMeta,
                        r.savedLogID, r.targetTable, r.attemptGroupID, r.parseSource
                    )
                }

                try writeBatch(
                    alreadyNormalized ? batch.perfSamples : batch.perfSamples.filter(\.value.isFinite),
                    sql: """
                    INSERT INTO obs_perf_samples (session_id, ts, sample_kind, metric_name, value, unit, meta_json)
                    VALUES (?, ?, ?, ?, ?, ?, ?);
                    """
                ) {
                    let normalizedMeta = alreadyNormalized ? $1.metaJSON : ObsCompactJSON.normalizeOptionalMetaJSON($1.metaJSON)
                    bindParams(
                        $0, $1.sessionId, $1.ts, $1.sampleKind, $1.metricName,
                        $1.value, $1.unit, normalizedMeta
                    )
                }
                return written
            }
        }
    }

    public func recordSessionStart(
        sessionId: String,
        startedAt: String = ObsTimestamp.nowISO8601(),
        appVersion: String? = nil,
        buildVersion: String? = nil,
        gitSha: String? = nil,
        osVersion: String? = nil,
        schemaVersion: String? = nil
    ) throws {
        guard let trimmedId = DataDomainUtil.nonEmpty(sessionId) else {
            throw DatabaseError.invalidData("session_id must not be empty.")
        }
        let resolvedSchema = schemaVersion ?? Self.currentSchemaVersionString
        let resolvedOS = osVersion ?? ProcessInfo.processInfo.operatingSystemVersionString
        try performObservabilityWrite { conn in
            try inTransaction(on: conn) {
                let sql = """
                INSERT INTO obs_sessions (
                    session_id, started_at, app_version, build_version, git_sha, os_version, schema_version
                ) VALUES (?, ?, ?, ?, ?, ?, ?)
                ON CONFLICT(session_id) DO UPDATE SET
                    started_at = COALESCE(obs_sessions.started_at, excluded.started_at),
                    app_version = COALESCE(excluded.app_version, obs_sessions.app_version),
                    build_version = COALESCE(excluded.build_version, obs_sessions.build_version),
                    git_sha = COALESCE(excluded.git_sha, obs_sessions.git_sha),
                    os_version = COALESCE(excluded.os_version, obs_sessions.os_version),
                    schema_version = COALESCE(excluded.schema_version, obs_sessions.schema_version);
                """
                try conn.exec(
                    sql, trimmedId, startedAt, appVersion, buildVersion, gitSha, resolvedOS, resolvedSchema
                )
            }
        }
    }

    public func recordSessionEnd(sessionId: String, endedAt: String = ObsTimestamp.nowISO8601()) throws {
        guard let trimmedId = DataDomainUtil.nonEmpty(sessionId) else { return }
        try performObservabilityWrite { conn in
            try inTransaction(on: conn) {
                try conn.exec("UPDATE obs_sessions SET ended_at = ? WHERE session_id = ?;", endedAt, trimmedId)
            }
        }
    }

    public func fetchObservabilitySessions(limit: Int = 50) throws -> [ObsSessionRecord] {
        let clampedLimit = max(1, min(limit, 1000))
        return try performRead { conn in
            let sql = """
            SELECT session_id, started_at, ended_at, app_version, build_version, git_sha, os_version, schema_version
            FROM obs_sessions ORDER BY started_at DESC LIMIT ?;
            """
            return try conn.queryRows(sql, clampedLimit) { r in
                ObsSessionRecord(
                    session_id: r.str(0), started_at: r.str(1), ended_at: r.optStr(2),
                    app_version: r.optStr(3), build_version: r.optStr(4), git_sha: r.optStr(5),
                    os_version: r.optStr(6), schema_version: r.optStr(7)
                )
            }
        }
    }

    public func pruneOldCleanRawCaptures(olderThanDays: Int = 14, keepLatestClean: Int = 20) throws -> RawCapturePruneResult {
        if isReadOnly { throw DatabaseError.readOnlyDatabase }

        let clampedDays = max(0, olderThanDays)
        let clampedKeep = max(0, keepLatestClean)
        let tombstone = Self.prunedRawPayloadTombstone
        let tombstoneBytes = tombstone.utf8.count
        let protectedSQL = """
        SELECT DISTINCT raw_capture_id FROM obs_capture_runs WHERE raw_capture_id IS NOT NULL AND \(Self.obsIssuePredicateSQL);
        """

        let discovery = try performReadTx { conn -> (toPrune: [Int64], preserved: Int, keptClean: Int) in
            var protectedIds = Set<Int64>()
            try conn.forEachRow(protectedSQL) { protectedIds.insert($0.i64(0)) }

            var preserved = Int(try conn.queryInt64("SELECT COUNT(*) FROM raw_captures WHERE status = 'failed';") ?? 0)
            if !protectedIds.isEmpty {
                try conn.forEachRow("SELECT id FROM raw_captures WHERE status = 'pending';") { r in
                    if protectedIds.contains(r.i64(0)) { preserved += 1 }
                }
            }

            let isOldExpr = clampedDays > 0
                ? "CASE WHEN datetime(created_at) < datetime('now', 'localtime', ?) THEN 1 ELSE 0 END" : "1"
            let parsedMetaSQL = """
            SELECT id, \(isOldExpr)
            FROM raw_captures
            WHERE status = 'parsed' AND payload_json != '\(tombstone)'
            ORDER BY created_at DESC, id DESC;
            """

            var keptClean = 0
            var cleanSeen = 0
            var toPrune: [Int64] = []
            try conn.forEachRow(parsedMetaSQL, optBind(clampedDays > 0 ? "-\(clampedDays) days" : nil)) { r in
                let id = r.i64(0)
                if protectedIds.contains(id) {
                    preserved += 1
                } else {
                    cleanSeen += 1
                    if cleanSeen <= clampedKeep {
                        keptClean += 1
                    } else if r.bool(1) {
                        toPrune.append(id)
                    }
                }
            }
            return (toPrune, preserved, keptClean)
        }

        if discovery.toPrune.isEmpty {
            return RawCapturePruneResult(
                pruned_count: 0,
                reclaimed_bytes: 0,
                preserved_anomalous_count: discovery.preserved,
                kept_latest_clean_count: discovery.keptClean
            )
        }

        return try performRawCaptureRetentionWrite { conn in
            try inTransaction(on: conn) {
                var writeProtectedIds = Set<Int64>()
                try conn.forEachRow(protectedSQL) { writeProtectedIds.insert($0.i64(0)) }

                var eligibleIds: [Int64] = []
                eligibleIds.reserveCapacity(discovery.toPrune.count)
                var newlyProtected = 0
                for id in discovery.toPrune {
                    if writeProtectedIds.contains(id) {
                        newlyProtected += 1
                    } else {
                        eligibleIds.append(id)
                    }
                }

                var confirmedToPrune: [(id: Int64, bytes: Int)] = []
                if !eligibleIds.isEmpty {
                    confirmedToPrune.reserveCapacity(eligibleIds.count)
                    for offset in stride(from: 0, to: eligibleIds.count, by: 500) {
                        let chunk = Array(eligibleIds[offset..<min(offset + 500, eligibleIds.count)])
                        let ph = Array(repeating: "?", count: chunk.count).joined(separator: ", ")
                        let batchInspectSQL = """
                        SELECT id, LENGTH(CAST(payload_json AS BLOB))
                        FROM raw_captures
                        WHERE id IN (\(ph)) AND status = 'parsed' AND payload_json != ?;
                        """
                        try conn.forEachRow(batchInspectSQL, chunk, tombstone, cacheable: false) { r in
                            confirmedToPrune.append((id: r.i64(0), bytes: r.i(1)))
                        }
                    }
                }

                var reclaimed = 0
                if !confirmedToPrune.isEmpty {
                    try conn.execBatch(
                        "UPDATE raw_captures SET payload_json = ? WHERE id = ? AND status = 'parsed' AND payload_json != ?;",
                        items: confirmedToPrune
                    ) { stmt, item in
                        bindParams(stmt, tombstone, item.id, tombstone)
                        reclaimed += max(0, item.bytes - tombstoneBytes)
                    }
                }
                return (RawCapturePruneResult(
                    pruned_count: confirmedToPrune.count,
                    reclaimed_bytes: reclaimed,
                    preserved_anomalous_count: discovery.preserved + newlyProtected,
                    kept_latest_clean_count: discovery.keptClean
                ), !confirmedToPrune.isEmpty)
            }
        }
    }

    public func pruneObservabilityTables(
        uiRetentionDays: Int? = nil, perfRetentionDays: Int? = nil,
        audioRetentionDays: Int? = nil, captureRetentionDays: Int? = nil,
        inputRetentionDays: Int? = nil, audioEventsRetentionDays: Int? = nil,
        maxUIEventsRows: Int? = nil, maxPerfSamplesRows: Int? = nil,
        maxAudioSpansRows: Int? = nil, maxCaptureRunsRows: Int? = nil,
        maxInputEventsRows: Int? = nil, maxAudioEventsRows: Int? = nil,
        sessionRetentionDays: Int? = nil, incrementalVacuumPages: Int = 64,
        now: Date = Date()
    ) throws -> ObsPruneResult {
        func cutoffISO(for days: Int?) -> String? {
            guard let days, days > 0 else { return nil }
            return ObsTimestamp.formatISO8601(now.addingTimeInterval(-Double(days) * 86_400.0))
        }
        let uiCut = cutoffISO(for: uiRetentionDays)
        let perfCut = cutoffISO(for: perfRetentionDays)
        let audioCut = cutoffISO(for: audioRetentionDays)
        let inputCut = cutoffISO(for: inputRetentionDays)
        let audioEvCut = cutoffISO(for: audioEventsRetentionDays)
        let capCleanCut = cutoffISO(for: captureRetentionDays)
        let capAnomCut: String? = {
            guard let days = captureRetentionDays, days > 0 else { return nil }
            return cutoffISO(for: max(days * 2, 365))
        }()
        let explicitPositiveDays = [
            uiRetentionDays, perfRetentionDays, audioRetentionDays, captureRetentionDays,
            inputRetentionDays, audioEventsRetentionDays,
        ].compactMap { ($0 ?? 0) > 0 ? $0 : nil }
        let effectiveSessionDays: Int? = {
            if let s = sessionRetentionDays { return s > 0 ? s : nil }
            return explicitPositiveDays.max()
        }()
        let sessionCut = cutoffISO(for: effectiveSessionDays)

        return try performObservabilityWrite { conn in
            let counts: (ui: Int, perf: Int, audio: Int, cap: Int, inputs: Int, audioEv: Int, sessions: Int) = try inTransaction(on: conn) {
                func pruneSimple(_ table: String, cutoff: String?, maxRows: Int?) throws -> Int {
                    var deleted = 0
                    if let cutoff {
                        try conn.exec("DELETE FROM \(table) WHERE ts < ?;", cutoff, cacheable: false)
                        deleted += Int(sqlite3_changes(conn.handle))
                    }
                    if let maxRows, maxRows > 0 {
                        let total = Int(try conn.queryInt64("SELECT COUNT(*) FROM \(table);", cacheable: false) ?? 0)
                        let excess = total - maxRows
                        if excess > 0 {
                            try conn.exec("DELETE FROM \(table) WHERE id IN (SELECT id FROM \(table) ORDER BY ts ASC, id ASC LIMIT ?);", excess, cacheable: false)
                            deleted += Int(sqlite3_changes(conn.handle))
                        }
                    }
                    return deleted
                }

                let uiDeleted = try pruneSimple("obs_ui_events", cutoff: uiCut, maxRows: maxUIEventsRows)
                let perfDeleted = try pruneSimple("obs_perf_samples", cutoff: perfCut, maxRows: maxPerfSamplesRows)
                let audioDeleted = try pruneSimple("obs_audio_play_spans", cutoff: audioCut, maxRows: maxAudioSpansRows)
                let inputDeleted = try pruneSimple("obs_input_events", cutoff: inputCut, maxRows: maxInputEventsRows)
                let audioEvDeleted = try pruneSimple("obs_audio_events", cutoff: audioEvCut, maxRows: maxAudioEventsRows)

                let cleanCond = """
                outcome IN ('saved', 'skipped_duplicate') AND (error_code IS NULL OR TRIM(error_code) = '')
                AND NOT \(Self.obsAnomalousPredicateSQL) AND NOT \(Self.obsRegressionPredicateSQL)
                """
                var capDeleted = 0
                if let capCleanCut {
                    try conn.exec("DELETE FROM obs_capture_runs WHERE ts < ? AND \(cleanCond);", capCleanCut, cacheable: false)
                    capDeleted += Int(sqlite3_changes(conn.handle))
                }
                if let capAnomCut {
                    try conn.exec("DELETE FROM obs_capture_runs WHERE ts < ? AND NOT (\(cleanCond));", capAnomCut, cacheable: false)
                    capDeleted += Int(sqlite3_changes(conn.handle))
                }
                if let maxCap = maxCaptureRunsRows, maxCap > 0 {
                    let excessRuns = Int(try conn.queryInt64("SELECT COUNT(*) FROM obs_capture_runs;", cacheable: false) ?? 0) - maxCap
                    if excessRuns > 0 {
                        try conn.exec(
                            "DELETE FROM obs_capture_runs WHERE id IN (SELECT id FROM obs_capture_runs ORDER BY CASE WHEN \(cleanCond) THEN 0 ELSE 1 END ASC, ts ASC, id ASC LIMIT ?);",
                            excessRuns, cacheable: false
                        )
                        capDeleted += Int(sqlite3_changes(conn.handle))
                    }
                }

                var sessionsDeleted = 0
                if let sessionCut {
                    try conn.exec(
                        """
                        DELETE FROM obs_sessions
                        WHERE started_at < ?
                          AND NOT EXISTS (SELECT 1 FROM obs_ui_events e WHERE e.session_id = obs_sessions.session_id)
                          AND NOT EXISTS (SELECT 1 FROM obs_input_events ie WHERE ie.session_id = obs_sessions.session_id)
                          AND NOT EXISTS (SELECT 1 FROM obs_perf_samples p WHERE p.session_id = obs_sessions.session_id)
                          AND NOT EXISTS (SELECT 1 FROM obs_audio_play_spans a WHERE a.session_id = obs_sessions.session_id)
                          AND NOT EXISTS (SELECT 1 FROM obs_audio_events ae WHERE ae.session_id = obs_sessions.session_id)
                          AND NOT EXISTS (SELECT 1 FROM obs_capture_runs c WHERE c.session_id = obs_sessions.session_id);
                        """,
                        sessionCut, cacheable: false
                    )
                    sessionsDeleted = Int(sqlite3_changes(conn.handle))
                }
                return (uiDeleted, perfDeleted, audioDeleted, capDeleted, inputDeleted, audioEvDeleted, sessionsDeleted)
            }
            let totalDeleted = counts.ui + counts.perf + counts.audio + counts.cap + counts.inputs + counts.audioEv + counts.sessions
            var didIncrementalVacuum = false
            if incrementalVacuumPages > 0 {
                let autoVacuum: Int64
                do {
                    autoVacuum = try conn.queryInt64("PRAGMA auto_vacuum;", cacheable: false) ?? 0
                } catch {
                    autoVacuum = 0
                    recordNonFatalDatabaseError(
                        code: "obs_prune_auto_vacuum_probe_failed",
                        context: "Observability prune PRAGMA auto_vacuum probe failed",
                        error: error
                    )
                }
                if autoVacuum == 2 {
                    let freelist: Int64
                    do {
                        freelist = try conn.queryInt64("PRAGMA freelist_count;", cacheable: false) ?? 0
                    } catch {
                        freelist = 0
                        recordNonFatalDatabaseError(
                            code: "obs_prune_freelist_probe_failed",
                            context: "Observability prune PRAGMA freelist_count probe failed",
                            error: error
                        )
                    }
                    if totalDeleted > 0 || freelist > 0 {
                        try executeRaw("PRAGMA incremental_vacuum(\(incrementalVacuumPages));", on: conn)
                        didIncrementalVacuum = true
                    }
                }
            }
            return ObsPruneResult(
                ui_events_deleted: counts.ui, perf_samples_deleted: counts.perf,
                audio_spans_deleted: counts.audio, capture_runs_deleted: counts.cap,
                input_events_deleted: counts.inputs, audio_events_deleted: counts.audioEv,
                sessions_deleted: counts.sessions, total_deleted: totalDeleted,
                incremental_vacuum_ran: didIncrementalVacuum
            )
        }
    }

    public func checkpointWALPassive() throws -> WALCheckpointResult {
        if isReadOnly { throw DatabaseError.readOnlyDatabase }
        let walPath = databasePath + "-wal"
        let beforeBytes = Self.statFileBytes(atPath: walPath)
        return try performObservabilityWrite { conn in
            let row = try conn.queryOne("PRAGMA wal_checkpoint(PASSIVE);", cacheable: false) { r in
                (r.i(0), r.i(1), r.i(2))
            } ?? (0, 0, 0)
            let afterBytes = Self.statFileBytes(atPath: walPath)
            return WALCheckpointResult(
                busy: row.0, log_frames: row.1, checkpointed_frames: row.2,
                wal_bytes_before: beforeBytes, wal_bytes_after: afterBytes
            )
        }
    }

    private static let captureRunSelectColumnsSQL = """
    id, run_id, session_id, ts, source_url, page_kind, capture_fingerprint, outcome,
    parse_ms, media_ms, db_ms, payload_bytes, error_code, error_detail, raw_capture_id,
    quality_json, anomalies_json, richness_before, richness_after, meta_json,
    saved_log_id, target_table, attempt_group_id, parse_source
    """

    private struct ObsSQLFilters {
        let clauses: [String]
        let values: [String]

        init(since: String? = nil, until: String? = nil, sessionID: String? = nil, extra: [(String, String?)] = []) {
            var pairs: [(String, String)] = []
            if let v = DataDomainUtil.nonEmpty(since) { pairs.append(("ts >= ?", v)) }
            if let v = DataDomainUtil.nonEmpty(until) { pairs.append(("ts <= ?", v)) }
            if let v = DataDomainUtil.nonEmpty(sessionID) { pairs.append(("session_id = ?", v)) }
            for (clause, raw) in extra {
                if let v = DataDomainUtil.nonEmpty(raw) { pairs.append((clause, v)) }
            }
            clauses = pairs.map(\.0)
            values = pairs.map(\.1)
        }

        var whereClause: String { clauses.isEmpty ? "" : "WHERE " + clauses.joined(separator: " AND ") }
        var andPrefix: String { clauses.isEmpty ? "WHERE " : "WHERE " + clauses.joined(separator: " AND ") + " AND " }
    }

    private struct ObsMetaDict {
        let raw: [String: Any]

        init?(_ text: String?) {
            guard let t = DataDomainUtil.nonEmpty(text), t.first == "{",
                  let data = t.data(using: .utf8),
                  let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  !obj.isEmpty
            else { return nil }
            raw = obj
        }

        func str(_ keys: String...) -> String? {
            for key in keys {
                guard let val = raw[key] else { continue }
                if let s = val as? String, let ne = DataDomainUtil.nonEmpty(s) { return ne }
                if let n = val as? NSNumber, let ne = DataDomainUtil.nonEmpty(n.stringValue) { return ne }
            }
            return nil
        }

        func int(_ keys: String...) -> Int? {
            for key in keys {
                guard let val = raw[key] else { continue }
                if let n = val as? NSNumber, CFGetTypeID(n) != CFBooleanGetTypeID() { return n.intValue }
                if let s = val as? String, let v = Int(s.trimmed) { return v }
            }
            return nil
        }

        func bool(_ key: String) -> Bool? {
            guard let val = raw[key] else { return nil }
            if let b = val as? Bool { return b }
            if let n = val as? NSNumber { return n.intValue != 0 }
            if let s = val as? String {
                switch s.trimmed.lowercased() {
                case "1", "true", "yes", "passed", "pass": return true
                case "0", "false", "no", "failed", "fail": return false
                default: return nil
                }
            }
            return nil
        }
    }

    private static func readCaptureRunRow(_ r: SQLiteRow) -> ObsCaptureRunRecord {
        ObsCaptureRunRecord(
            id: r.i64(0), run_id: r.str(1), session_id: r.str(2), ts: r.str(3), source_url: r.str(4),
            page_kind: r.str(5), capture_fingerprint: r.optStr(6), outcome: r.str(7),
            parse_ms: r.dbl(8), media_ms: r.dbl(9), db_ms: r.dbl(10), payload_bytes: r.i(11),
            error_code: r.optStr(12), error_detail: r.optStr(13), raw_capture_id: r.optI64(14),
            quality_json: r.optStr(15), anomalies_json: r.optStr(16),
            richness_before: r.optInt(17), richness_after: r.optInt(18), meta_json: r.optStr(19),
            saved_log_id: r.optI64(20), target_table: DataDomainUtil.nonEmpty(r.optStr(21)),
            attempt_group_id: DataDomainUtil.nonEmpty(r.optStr(22)), parse_source: DataDomainUtil.nonEmpty(r.optStr(23))
        )
    }

    public func fetchCaptureAuditReport(
        limit: Int = 100, sinceTS: String? = nil, untilTS: String? = nil, sessionID: String? = nil
    ) throws -> ObsCaptureAuditReport {
        try performRead { conn in
            try fetchCaptureAuditReportUnlocked(limit: limit, sinceTS: sinceTS, untilTS: untilTS, sessionID: sessionID, on: conn)
        }
    }

    internal func fetchCaptureAuditReportUnlocked(
        limit: Int = 100, sinceTS: String? = nil, untilTS: String? = nil, sessionID: String? = nil,
        on conn: SQLiteConnection
    ) throws -> ObsCaptureAuditReport {
        let clampedLimit = max(1, min(limit, 5000))
        let f = ObsSQLFilters(since: sinceTS, until: untilTS, sessionID: sessionID)
        let statsSQL = """
            SELECT outcome, COUNT(*),
                   SUM(CASE WHEN \(Self.obsAnomalousPredicateSQL) THEN 1 ELSE 0 END),
                   SUM(CASE WHEN \(Self.obsRegressionPredicateSQL) THEN 1 ELSE 0 END),
                   SUM(CASE WHEN \(Self.obsIssuePredicateSQL) THEN 1 ELSE 0 END)
            FROM obs_capture_runs \(f.whereClause) GROUP BY outcome;
            """
        var totalScanned = 0, totalIssues = 0, anomalous = 0, regressions = 0, counts: [String: Int] = [:]
        try conn.forEachRow(statsSQL, f.values, cacheable: false) { r in
            let cnt = r.i(1)
            counts[r.str(0)] = cnt
            totalScanned += cnt
            anomalous += r.i(2)
            regressions += r.i(3)
            totalIssues += r.i(4)
        }
        let issuesSQL = """
            SELECT \(Self.captureRunSelectColumnsSQL)
            FROM obs_capture_runs \(f.andPrefix)\(Self.obsIssuePredicateSQL)
            ORDER BY ts DESC, id DESC LIMIT ?;
            """
        let issues = try conn.queryRows(issuesSQL, f.values, clampedLimit, cacheable: false, map: Self.readCaptureRunRow)
        let dupActiveCanonicalSQL = """
            SELECT (
                (SELECT COUNT(*) FROM (
                    SELECT 1 FROM practice_logs
                    WHERE canonical_test_key != '' AND attempt_status = 'active'
                    GROUP BY skill, canonical_test_key, canonical_unit_key HAVING COUNT(*) > 1
                ))
                + (SELECT COUNT(*) FROM (
                    SELECT 1 FROM writing_submissions
                    WHERE canonical_test_key != '' AND attempt_status = 'active'
                    GROUP BY task_type, canonical_test_key, canonical_unit_key HAVING COUNT(*) > 1
                ))
                + (SELECT COUNT(*) FROM (
                    SELECT 1 FROM speaking_sessions
                    WHERE canonical_test_key != '' AND attempt_status = 'active'
                    GROUP BY canonical_test_key, canonical_unit_key HAVING COUNT(*) > 1
                ))
            );
            """
        let duplicateActiveCanonical: Int
        do {
            duplicateActiveCanonical = Int(try conn.queryInt64(dupActiveCanonicalSQL, cacheable: false) ?? 0)
        } catch {
            duplicateActiveCanonical = 0
            recordNonFatalDatabaseError(
                code: "obs_audit_canonical_count_failed",
                context: "Capture audit duplicate active canonical count query failed",
                error: error
            )
        }
        return ObsCaptureAuditReport(
            total_runs_scanned: totalScanned, issue_count: totalIssues,
            parse_error_count: counts[ObsCaptureOutcome.parseError.rawValue, default: 0],
            media_failed_count: counts[ObsCaptureOutcome.mediaFailed.rawValue, default: 0],
            incomplete_count: counts[ObsCaptureOutcome.incomplete.rawValue, default: 0],
            anomalous_count: anomalous, regression_count: regressions, outcome_counts: counts, issues: issues,
            duplicate_active_canonical_count: duplicateActiveCanonical
        )
    }

    public func fetchObservabilitySummary(
        sinceTS: String? = nil, untilTS: String? = nil, sessionID: String? = nil, topLimit: Int = 10
    ) throws -> ObsSummaryReport {
        try performRead { conn in
            try fetchObservabilitySummaryUnlocked(sinceTS: sinceTS, untilTS: untilTS, sessionID: sessionID, topLimit: topLimit, on: conn)
        }
    }

    internal func fetchObservabilitySummaryUnlocked(
        sinceTS: String? = nil, untilTS: String? = nil, sessionID: String? = nil, topLimit: Int = 10,
        on conn: SQLiteConnection
    ) throws -> ObsSummaryReport {
        let clampedTop = max(1, min(topLimit, 200))
        let f = ObsSQLFilters(since: sinceTS, until: untilTS, sessionID: sessionID)
        let excludeCLISessions = DataDomainUtil.nonEmpty(sessionID) == nil

        var totalUI = 0
        var byEventType: [String: Int] = [:]
        var sessionAgg: [String: (firstTs: String, lastTs: String, count: Int)] = [:]
        var testAgg: [String: EntityAgg] = [:]
        var questionAgg: [String: EntityAgg] = [:]
        var clipAgg: [String: EntityAgg] = [:]
        var drillsAcc = ReviewDrillsAccumulator()
        var uxAcc = UXTelemetryAccumulator()

        try conn.forEachRow(
            """
            SELECT session_id, ts, event_type, entity_type, entity_id, duration_ms, meta_json
            FROM obs_ui_events \(f.whereClause);
            """,
            f.values, cacheable: false
        ) { r in
            let sid = r.str(0)
            let ts = r.str(1)
            let eventType = r.str(2)
            let entityType = r.optStr(3)
            let entityId = r.optStr(4)
            let durationMs = r.optI64(5)

            totalUI += 1
            byEventType[eventType, default: 0] += 1

            if !excludeCLISessions || !Self.isCLISessionID(sid) {
                if var st = sessionAgg[sid] {
                    if ts < st.firstTs { st.firstTs = ts }
                    if ts > st.lastTs { st.lastTs = ts }
                    st.count += 1
                    sessionAgg[sid] = st
                } else {
                    sessionAgg[sid] = (ts, ts, 1)
                }
            }

            switch eventType {
            case "test_open":
                if let eid = entityId, !eid.isEmpty {
                    Self.accumulateEntity(&testAgg, entityId: eid, entityType: entityType, durationMs: durationMs, isOpen: true)
                }
            case "test_leave":
                if let eid = entityId, !eid.isEmpty {
                    Self.accumulateEntity(&testAgg, entityId: eid, entityType: entityType, durationMs: durationMs, isOpen: false)
                }
            case "question_click":
                if let eid = entityId, !eid.isEmpty {
                    Self.accumulateEntity(&questionAgg, entityId: eid, entityType: entityType, durationMs: durationMs, isOpen: false)
                }
            case "clip_open", "clip_recall":
                if let eid = entityId, !eid.isEmpty {
                    Self.accumulateEntity(&clipAgg, entityId: eid, entityType: entityType, durationMs: durationMs, isOpen: false)
                }
            case ObsUIEventType.drillSession.rawValue,
                 ObsUIEventType.drillAttempt.rawValue,
                 ObsUIEventType.audioRecording.rawValue,
                 ObsUIEventType.drillSync.rawValue,
                 ObsUIEventType.drillGrade.rawValue:
                drillsAcc.ingest(eventType: eventType, entityType: entityType, metaJSON: r.optStr(6))
            case ObsUIEventType.screenImpression.rawValue,
                 ObsUIEventType.funnelTransition.rawValue,
                 ObsUIEventType.optimisticUpdate.rawValue,
                 ObsUIEventType.edgeState.rawValue,
                 ObsUIEventType.errorRecovery.rawValue,
                 ObsUIEventType.captureDedup.rawValue,
                 ObsUIEventType.settingsChange.rawValue,
                 ObsUIEventType.uiError.rawValue:
                uxAcc.ingest(eventType: eventType, entityType: entityType, entityId: entityId, durationMs: durationMs, metaJSON: r.optStr(6))
            default:
                break
            }
        }

        let sessionCount = sessionAgg.count
        let recentSessions = Array(sessionAgg.map { sid, st in
            ObsSessionSummary(session_id: sid, first_ts: st.firstTs, last_ts: st.lastTs, event_count: st.count)
        }.sorted {
            if $0.last_ts != $1.last_ts { return $0.last_ts > $1.last_ts }
            return $0.session_id < $1.session_id
        }.prefix(clampedTop))

        let topTests = Self.finalizeTopEntities(testAgg, defaultType: "test", preferOpenCount: true, limit: clampedTop)
        let topQuestions = Self.finalizeTopEntities(questionAgg, defaultType: "question", preferOpenCount: false, limit: clampedTop)
        let topClips = Self.finalizeTopEntities(clipAgg, defaultType: "clip", preferOpenCount: false, limit: clampedTop)

        var totalSpans = 0, totalPlayed = 0.0
        let audioSpanCols = try tableColumnNamesUnlocked(table: "obs_audio_play_spans", on: conn)
        let hasCoordSpace = audioSpanCols.contains("coord_space")
        let hasV14AudioCols = audioSpanCols.contains("skill")
            && audioSpanCols.contains("track_kind")
            && audioSpanCols.contains("entity_type")
        let hasBarSurface = audioSpanCols.contains("bar_surface")
        let listeningAudioFilter = ObsSQLFilters(
            since: sinceTS, until: untilTS, sessionID: sessionID,
            extra: hasV14AudioCols
                ? [("skill = ?", "listening"), ("track_kind != ?", "web_audio")]
                : []
        )
        let coordSpaceExpr: String
        let audioScopeFilter: String
        if hasV14AudioCols {
            audioScopeFilter = "entity_type IN ('practice_log', 'review_drill') AND log_id > 0 AND part_index > 0"
            if hasCoordSpace {
                coordSpaceExpr = "coord_space"
            } else {
                let barClause = hasBarSurface ? " OR bar_surface = 'listening_cloze_bar'" : ""
                coordSpaceExpr = "CASE WHEN track_kind = 'listening_slice' OR entity_type = 'review_drill'\(barClause) THEN '\(ObsAudioPlaySpanDraft.coordSpaceSliceRelative)' ELSE '\(ObsAudioPlaySpanDraft.coordSpaceAbsolute)' END"
            }
        } else {
            audioScopeFilter = "log_id > 0 AND part_index > 0 AND trigger NOT LIKE 'speaking:%'"
            coordSpaceExpr = "'\(ObsAudioPlaySpanDraft.coordSpaceAbsolute)'"
        }
        var audioAgg: [PairKey<Int64, Int>: AudioLogPartAgg] = [:]
        var heatLogIds = Set<Int64>()
        try conn.forEachRow(
            """
            SELECT log_id, part_index, start_sec, end_sec, playback_rate, trigger, \(coordSpaceExpr)
            FROM obs_audio_play_spans \(listeningAudioFilter.andPrefix)\(audioScopeFilter);
            """,
            listeningAudioFilter.values, cacheable: false
        ) { r in
            let logId = r.i64(0), part = r.i(1)
            let startSec = r.dbl(2), endSec = r.dbl(3)
            let rate = r.dbl(4), trigger = r.str(5)
            let coordSpace = r.str(6)
            let played = endSec > startSec ? (endSec - startSec) : 0.0
            let key = PairKey(a: logId, b: part)
            totalSpans += 1
            totalPlayed += played
            var entry = audioAgg[key] ?? AudioLogPartAgg()
            entry.count += 1
            entry.playedSec += played
            entry.rateSum += rate
            entry.triggers[trigger, default: 0] += 1
            if coordSpace == ObsAudioPlaySpanDraft.coordSpaceAbsolute {
                entry.ranges.append((startSec, endSec))
                heatLogIds.insert(logId)
            }
            audioAgg[key] = entry
        }

        let perLogPart: [ObsAudioLogPartStat] = audioAgg.sorted { lhs, rhs in
            if lhs.value.count != rhs.value.count { return lhs.value.count > rhs.value.count }
            if lhs.value.playedSec != rhs.value.playedSec { return lhs.value.playedSec > rhs.value.playedSec }
            if lhs.key.a != rhs.key.a { return lhs.key.a < rhs.key.a }
            return lhs.key.b < rhs.key.b
        }.map { key, agg in
            ObsAudioLogPartStat(
                log_id: key.a, part_index: key.b, span_count: agg.count,
                total_played_sec: Self.roundScale(agg.playedSec),
                avg_playback_rate: Self.roundScale(agg.count > 0 ? (agg.rateSum / Double(agg.count)) : 1.0),
                triggers: agg.triggers
            )
        }

        var blockHeats: [ObsTranscriptBlockHeat] = []
        if !heatLogIds.isEmpty {
            var blocksByLogPart: [PairKey<Int64, Int>: [ContentBlock]] = [:]
            let sortedIds = heatLogIds.sorted()
            for offset in stride(from: 0, to: sortedIds.count, by: 500) {
                let chunk = Array(sortedIds[offset..<min(offset + 500, sortedIds.count)])
                let ph = Array(repeating: "?", count: chunk.count).joined(separator: ", ")
                let matSQL = """
                SELECT log_id, part, content_blocks_json FROM practice_materials
                WHERE log_id IN (\(ph)) AND content_blocks_json IS NOT NULL AND content_blocks_json NOT IN ('', '[]');
                """
                try conn.forEachRow(matSQL, chunk, cacheable: false) { r in
                    let decoded = PracticeMaterial.decodeContentBlocks(from: r.str(2))
                    if !decoded.isEmpty { blocksByLogPart[PairKey(a: r.i64(0), b: r.i(1))] = decoded }
                }
            }
            if !blocksByLogPart.isEmpty {
                for (key, blocks) in blocksByLogPart {
                    guard let ranges = audioAgg[key]?.ranges, !ranges.isEmpty else { continue }
                    for block in blocks {
                        guard let bStart = block.startSec, let bEnd = block.endSec, bEnd > bStart else { continue }
                        var hitCount = 0, overlapSum = 0.0
                        for (rs, re) in ranges {
                            let ov = min(re, bEnd) - max(rs, bStart)
                            if ov > 0 { hitCount += 1; overlapSum += ov }
                        }
                        guard hitCount > 0 else { continue }
                        let t = block.text.trimmed
                        blockHeats.append(ObsTranscriptBlockHeat(
                            log_id: key.a, part_index: key.b, hit_count: hitCount, block_id: block.id, label: block.label,
                            text_preview: t.count > 120 ? String(t.prefix(120)) + "..." : t,
                            start_sec: bStart, end_sec: bEnd, total_overlap_sec: Self.roundScale(overlapSum)
                        ))
                    }
                }
            }
        }
        let topHeat = Array(blockHeats.sorted {
            ($0.hit_count, $0.total_overlap_sec, $1.log_id, $1.part_index, $1.start_sec)
                > ($1.hit_count, $1.total_overlap_sec, $0.log_id, $0.part_index, $0.start_sec)
        }.prefix(clampedTop))

        let runsSQL = """
        SELECT run_id, outcome, parse_ms, media_ms, db_ms, error_code, anomalies_json,
               attempt_group_id, parse_source
        FROM obs_capture_runs \(f.whereClause);
        """
        var totalRuns = 0, byOutcome: [String: Int] = [:], byParseSource: [String: Int] = [:]
        var snapshotFallbackCount = 0, domFallbackCount = 0
        var parseVals: [Double] = [], mediaVals: [Double] = [], dbVals: [Double] = []
        var effectiveAcc = CaptureEffectiveAttemptAccumulator()

        try conn.forEachRow(runsSQL, f.values, cacheable: false) { r in
            totalRuns += 1
            let runId = r.str(0), outcomeStr = r.str(1)
            let parseMs = r.dbl(2), mediaMs = r.dbl(3), dbMs = r.dbl(4)
            let attemptGroup = DataDomainUtil.nonEmpty(r.optStr(7)) ?? runId
            let parseSource = DataDomainUtil.nonEmpty(r.optStr(8))

            byOutcome[outcomeStr, default: 0] += 1
            if let parseSource { byParseSource[parseSource, default: 0] += 1 }
            if (r.optStr(5) ?? "") == "snapshot_fallback" || (r.optStr(6) ?? "").contains("\"snapshot_fallback\"") {
                snapshotFallbackCount += 1
            }
            if parseSource == "dom_fallback" { domFallbackCount += 1 }
            if parseMs > 0 && parseMs.isFinite { parseVals.append(parseMs) }
            if mediaMs > 0 && mediaMs.isFinite { mediaVals.append(mediaMs) }
            if dbMs > 0 && dbMs.isFinite { dbVals.append(dbMs) }
            if let parsedOutcome = ObsCaptureOutcome(rawValue: outcomeStr) {
                effectiveAcc.record(attemptGroup: attemptGroup, outcome: parsedOutcome)
            }
        }

        func oc(_ o: ObsCaptureOutcome) -> Int { byOutcome[o.rawValue, default: 0] }
        let ok = oc(.saved) + oc(.upgraded), dup = oc(.skippedDuplicate), fail = oc(.incomplete) + oc(.parseError) + oc(.mediaFailed)

        func timingStats(_ values: [Double]) -> (avg: Double, p50: Double, p95: Double, p99: Double) {
            guard !values.isEmpty else { return (0, 0, 0, 0) }
            let s = values.sorted()
            return (
                Self.roundScale(s.reduce(0.0, +) / Double(s.count)),
                Self.roundScale(Self.percentile(s, p: 0.50)),
                Self.roundScale(Self.percentile(s, p: 0.95)),
                Self.roundScale(Self.percentile(s, p: 0.99))
            )
        }
        let pStat = timingStats(parseVals), mStat = timingStats(mediaVals), dStat = timingStats(dbVals)
        let reviewDrillsSummary = drillsAcc.build()
        let uxTelemetry = uxAcc.build(topLimit: clampedTop)
        let inputEventsCount: Int
        do {
            inputEventsCount = Int(try conn.queryInt64(
                "SELECT COUNT(*) FROM obs_input_events \(f.whereClause);", f.values, cacheable: false
            ) ?? 0)
        } catch {
            inputEventsCount = 0
            recordNonFatalDatabaseError(
                code: "obs_summary_input_events_count_failed",
                context: "Observability summary obs_input_events count query failed",
                error: error
            )
        }
        let audioEventsCount: Int
        do {
            audioEventsCount = Int(try conn.queryInt64(
                "SELECT COUNT(*) FROM obs_audio_events \(f.whereClause);", f.values, cacheable: false
            ) ?? 0)
        } catch {
            audioEventsCount = 0
            recordNonFatalDatabaseError(
                code: "obs_summary_audio_events_count_failed",
                context: "Observability summary obs_audio_events count query failed",
                error: error
            )
        }
        let speakingTakesCount: Int
        do {
            var takeClauses: [String] = []
            var takeValues: [String] = []
            if let v = DataDomainUtil.nonEmpty(sinceTS) {
                takeClauses.append("created_at >= ?")
                takeValues.append(ObsTimestamp.sqliteLocalTimeString(fromISO8601: v))
            }
            if let v = DataDomainUtil.nonEmpty(untilTS) {
                takeClauses.append("created_at <= ?")
                takeValues.append(ObsTimestamp.sqliteLocalTimeString(fromISO8601: v))
            }
            if let v = DataDomainUtil.nonEmpty(sessionID) {
                takeClauses.append("obs_session_id = ?")
                takeValues.append(v)
            }
            let takeWhere = takeClauses.isEmpty ? "" : "WHERE " + takeClauses.joined(separator: " AND ")
            speakingTakesCount = Int(try conn.queryInt64(
                "SELECT COUNT(*) FROM speaking_audio_takes \(takeWhere);", takeValues, cacheable: false
            ) ?? 0)
        } catch {
            speakingTakesCount = 0
            recordNonFatalDatabaseError(
                code: "obs_summary_speaking_takes_count_failed",
                context: "Observability summary speaking_audio_takes count query failed",
                error: error
            )
        }

        return ObsSummaryReport(
            ui_events: ObsUIEventsSummary(
                total_events: totalUI, session_count: sessionCount, by_event_type: byEventType,
                top_tests: topTests, top_questions: topQuestions, top_clips: topClips, recent_sessions: recentSessions
            ),
            audio_play_spans: ObsAudioPlaySummary(
                total_spans: totalSpans, total_played_sec: Self.roundScale(totalPlayed),
                per_log_part: perLogPart, transcript_block_heat: topHeat
            ),
            capture_runs: ObsCaptureRunsSummary(
                total_runs: totalRuns, success_count: ok, skipped_duplicate_count: dup, failure_count: fail,
                cancelled_count: oc(.cancelledSuperseded), user_dismissed_count: oc(.userDismissed),
                snapshot_fallback_count: snapshotFallbackCount, dom_fallback_count: domFallbackCount,
                attempt_group_count: effectiveAcc.attemptGroupCount,
                overall_success_rate: totalRuns > 0 ? Self.roundScale(Double(ok + dup) / Double(totalRuns), scale: 10_000) : 0,
                effective_success_rate: effectiveAcc.effectiveSuccessRate(),
                avg_parse_ms: pStat.avg, p50_parse_ms: pStat.p50, p95_parse_ms: pStat.p95, p99_parse_ms: pStat.p99,
                avg_media_ms: mStat.avg, p50_media_ms: mStat.p50, p95_media_ms: mStat.p95, p99_media_ms: mStat.p99,
                avg_db_ms: dStat.avg, p50_db_ms: dStat.p50, p95_db_ms: dStat.p95, p99_db_ms: dStat.p99,
                dedup_hit_rate: totalRuns > 0 ? Self.roundScale(Double(dup) / Double(totalRuns), scale: 10_000) : 0,
                upgrade_count: oc(.upgraded), by_parse_source: byParseSource, by_outcome: byOutcome
            ),
            review_drills_summary: reviewDrillsSummary, ux_telemetry: uxTelemetry,
            input_events_count: inputEventsCount, audio_events_count: audioEventsCount,
            speaking_audio_takes_count: speakingTakesCount
        )
    }

    private struct EntityAgg {
        var minEntityType: String?
        var totalCount: Int = 0
        var openCount: Int = 0
        var totalDurationMs: Int64 = 0
    }

    private struct CaptureEffectiveAttemptAccumulator {
        private var groupStates: [String: (hasSuccess: Bool, hasFailure: Bool)] = [:]

        var attemptGroupCount: Int { groupStates.count }

        mutating func record(attemptGroup: String, outcome: ObsCaptureOutcome) {
            var st = groupStates[attemptGroup] ?? (false, false)
            if outcome == .saved || outcome == .upgraded {
                st.hasSuccess = true
            } else if outcome.isFailure {
                st.hasFailure = true
            }
            groupStates[attemptGroup] = st
        }

        func effectiveSuccessRate() -> Double {
            var effectiveOk = 0, effectiveFail = 0
            for st in groupStates.values {
                if st.hasSuccess { effectiveOk += 1 } else if st.hasFailure { effectiveFail += 1 }
            }
            let effectiveDenom = effectiveOk + effectiveFail
            return effectiveDenom > 0
                ? DatabaseManager.roundScale(Double(effectiveOk) / Double(effectiveDenom), scale: 10_000)
                : 0
        }
    }

    private struct AudioLogPartAgg {
        var count: Int = 0
        var playedSec: Double = 0.0
        var rateSum: Double = 0.0
        var triggers: [String: Int] = [:]
        var ranges: [(Double, Double)] = []
    }

    private static func isCLISessionID(_ sessionID: String) -> Bool {
        let bytes = sessionID.utf8
        guard bytes.count >= 4 else { return false }
        var it = bytes.makeIterator()
        guard let b0 = it.next(), let b1 = it.next(), let b2 = it.next(), let b3 = it.next() else { return false }
        return (b0 == 0x63 || b0 == 0x43) && (b1 == 0x6C || b1 == 0x4C)
            && (b2 == 0x69 || b2 == 0x49) && b3 == 0x2D
    }

    private static func accumulateEntity(
        _ map: inout [String: EntityAgg], entityId: String, entityType: String?, durationMs: Int64?, isOpen: Bool
    ) {
        var agg = map[entityId] ?? EntityAgg()
        if let et = entityType, !et.isEmpty {
            if let cur = agg.minEntityType {
                if et < cur { agg.minEntityType = et }
            } else {
                agg.minEntityType = et
            }
        }
        agg.totalCount += 1
        if isOpen { agg.openCount += 1 }
        if let d = durationMs, d > 0 { agg.totalDurationMs += d }
        map[entityId] = agg
    }

    private static func finalizeTopEntities(
        _ map: [String: EntityAgg], defaultType: String, preferOpenCount: Bool, limit: Int
    ) -> [ObsEntityCount] {
        Array(map.map { entityId, agg in
            let cnt = (preferOpenCount && agg.openCount > 0) ? agg.openCount : agg.totalCount
            return ObsEntityCount(
                entity_type: agg.minEntityType ?? defaultType,
                entity_id: entityId,
                count: cnt,
                total_duration_ms: agg.totalDurationMs
            )
        }.sorted {
            if $0.count != $1.count { return $0.count > $1.count }
            if $0.total_duration_ms != $1.total_duration_ms { return $0.total_duration_ms > $1.total_duration_ms }
            return $0.entity_id < $1.entity_id
        }.prefix(limit))
    }

    private static func classifyAudioRecordingOutcome(_ outcome: String) -> AudioRecordingOutcomeKind {
        switch outcome {
        case "recorded", "submitted", "success", "ok", "recognized", "finalized": return .success
        case "mic_denied", "micdenied", "permission_denied", "denied", "restricted", "not_authorized", "unauthorized", "speech_denied": return .micDenied
        case "too_short", "tooshort", "no_speech", "empty", "silence", "no_audio", "empty_transcript": return .tooShort
        case "cancelled", "canceled", "auth_request", "authrequest", "recording_start", "recordingstart": return .ignored
        default: return .failed
        }
    }

    private enum AudioRecordingOutcomeKind {
        case success, micDenied, tooShort, ignored, failed
    }

    private struct ReviewDrillsAccumulator {
        private static let validSkills: Set<String> = ["listening", "reading", "writing", "speaking"]
        private var hasEvents = false
        private var sessionRawRows = 0, sessionTerminalTotal = 0, sessionPassed = 0, sessionSubmitted = 0, sessionAbandoned = 0
        private var sessionByOutcome: [String: Int] = [:]
        private var attemptTotal = 0, attemptPassed = 0, attemptFailed = 0, attemptSubmitted = 0
        private var attemptBySkillRaw: [String: (passed: Int, failed: Int, submitted: Int)] = [:]
        private var attemptFailReasons: [String: Int] = [:]
        private var recTotal = 0, recSuccess = 0, recFailed = 0, recMicDenied = 0, recTooShort = 0
        private var recByOutcome: [String: Int] = [:]
        private var syncCount = 0, gradeBatchCount = 0, gradePassedCount = 0, gradeRetryCount = 0

        mutating func ingest(eventType: String, entityType: String?, metaJSON: String?) {
            hasEvents = true
            switch eventType {
            case ObsUIEventType.drillSession.rawValue:
                let meta = ObsMetaDict(metaJSON)
                sessionRawRows += 1
                let outcome = (meta?.str("outcome", "status", "action") ?? "unknown").lowercased()
                sessionByOutcome[outcome, default: 0] += 1
                switch outcome {
                case "passed", "completed", "cleared": sessionPassed += 1; sessionTerminalTotal += 1
                case "submitted", "awaiting_agy_review": sessionSubmitted += 1; sessionTerminalTotal += 1
                case "abandoned", "cancelled", "canceled", "exited", "quit": sessionAbandoned += 1; sessionTerminalTotal += 1
                case "started": break
                default: sessionTerminalTotal += 1
                }
            case ObsUIEventType.drillAttempt.rawValue:
                let meta = ObsMetaDict(metaJSON)
                let normalizedEntityType = (entityType ?? "").trimmed.lowercased()
                attemptTotal += 1
                let explicit = meta?.bool("passed"), outcome = (meta?.str("outcome", "result") ?? "").lowercased()
                let isSubmitted = explicit == nil && (outcome == "submitted" || outcome == "awaiting_agy_review")
                let passed = explicit ?? (outcome == "passed" || outcome == "pass" || outcome == "correct")
                let rawSkill = (meta?.str("skill") ?? "").lowercased()
                let resolvedSkill = Self.validSkills.contains(rawSkill) ? rawSkill : (Self.validSkills.contains(normalizedEntityType) ? normalizedEntityType : (rawSkill.isEmpty ? "unknown" : rawSkill))
                var bucket = attemptBySkillRaw[resolvedSkill] ?? (0, 0, 0)
                if isSubmitted { attemptSubmitted += 1; bucket.submitted += 1 }
                else if passed { attemptPassed += 1; bucket.passed += 1 }
                else {
                    attemptFailed += 1; bucket.failed += 1
                    if let reason = meta?.str("fail_reason", "reason", "error_code") { attemptFailReasons[reason, default: 0] += 1 }
                }
                attemptBySkillRaw[resolvedSkill] = bucket
            case ObsUIEventType.audioRecording.rawValue:
                let meta = ObsMetaDict(metaJSON)
                recTotal += 1
                let outcome = (meta?.str("outcome", "stage", "status", "error_code") ?? "unknown").lowercased()
                recByOutcome[outcome, default: 0] += 1
                switch DatabaseManager.classifyAudioRecordingOutcome(outcome) {
                case .success: recSuccess += 1
                case .micDenied: recMicDenied += 1
                case .tooShort: recTooShort += 1
                case .ignored: break
                case .failed: recFailed += 1
                }
            case ObsUIEventType.drillSync.rawValue:
                syncCount += 1
            case ObsUIEventType.drillGrade.rawValue:
                let meta = ObsMetaDict(metaJSON)
                gradeBatchCount += 1
                if let p = meta?.int("passed_count", "passed") { gradePassedCount += max(0, p) }
                else if meta?.bool("passed") == true { gradePassedCount += 1 }
                if let retry = meta?.int("retry_count", "failed_count", "retry") { gradeRetryCount += max(0, retry) }
                else if meta?.bool("passed") == false { gradeRetryCount += 1 }
            default:
                break
            }
        }

        func build() -> ObsReviewDrillsSummary? {
            guard hasEvents else { return nil }
            let skillOrder = ["listening": 0, "reading": 1, "writing": 2, "speaking": 3]
            let bySkill = attemptBySkillRaw.map { skill, c -> ObsReviewDrillSkillStat in
                let graded = c.passed + c.failed
                return ObsReviewDrillSkillStat(
                    skill: skill, attempt_count: graded + c.submitted, passed_count: c.passed, failed_count: c.failed,
                    submitted_count: c.submitted, pass_rate: graded > 0 ? DatabaseManager.roundScale(Double(c.passed) / Double(graded), scale: 10_000) : 0
                )
            }.sorted { (skillOrder[$0.skill] ?? 99, $0.skill) < (skillOrder[$1.skill] ?? 99, $1.skill) }
            let attemptGraded = attemptPassed + attemptFailed
            return ObsReviewDrillsSummary(
                session_total: sessionTerminalTotal > 0 ? sessionTerminalTotal : sessionRawRows,
                session_passed_count: sessionPassed, session_submitted_count: sessionSubmitted,
                session_abandoned_count: sessionAbandoned, session_by_outcome: sessionByOutcome,
                attempt_total: attemptTotal, attempt_passed_count: attemptPassed, attempt_failed_count: attemptFailed,
                attempt_submitted_count: attemptSubmitted,
                attempt_pass_rate: attemptGraded > 0 ? DatabaseManager.roundScale(Double(attemptPassed) / Double(attemptGraded), scale: 10_000) : 0,
                attempt_by_skill: bySkill, attempt_fail_reasons: attemptFailReasons,
                recording_total: recTotal, recording_success_count: recSuccess, recording_failed_count: recFailed,
                recording_mic_denied_count: recMicDenied, recording_too_short_count: recTooShort, recording_by_outcome: recByOutcome,
                sync_count: syncCount, grade_batch_count: gradeBatchCount, grade_passed_count: gradePassedCount, grade_retry_count: gradeRetryCount
            )
        }
    }

    private struct UXTelemetryAccumulator {
        private struct ScreenAgg {
            var totalCount: Int = 0
            var dwellCount: Int = 0
            var dwellMs: Int64 = 0
        }

        private var hasEvents = false
        private var screenStats: [String: ScreenAgg] = [:]
        private var funnelTransitions: [String: Int] = [:], edgeStates: [String: Int] = [:]
        private var errorByCategory: [String: Int] = [:], recoveryByAction: [String: Int] = [:], captureDedupByOutcome: [String: Int] = [:]
        private var optimisticTotal = 0, optimisticCommitted = 0, optimisticRolledBack = 0, settingsChangeCount = 0

        mutating func ingest(eventType: String, entityType: String?, entityId: String?, durationMs: Int64?, metaJSON: String?) {
            hasEvents = true
            let resolvedEntityId = DataDomainUtil.nonEmpty(entityId) ?? "unknown"
            switch eventType {
            case ObsUIEventType.screenImpression.rawValue:
                var cur = screenStats[resolvedEntityId] ?? ScreenAgg()
                cur.totalCount += 1
                if let d = durationMs, d >= 0 {
                    let phase = ObsMetaDict(metaJSON)?.str("phase")?.lowercased()
                    if phase != "enter" {
                        cur.dwellCount += 1
                        cur.dwellMs += d
                    }
                }
                screenStats[resolvedEntityId] = cur
            case ObsUIEventType.funnelTransition.rawValue:
                let meta = ObsMetaDict(metaJSON)
                let key = meta?.str("from").flatMap { f in meta?.str("to").map { "\(f)->\($0)" } } ?? resolvedEntityId
                funnelTransitions[key, default: 0] += 1
            case ObsUIEventType.optimisticUpdate.rawValue:
                let meta = ObsMetaDict(metaJSON)
                optimisticTotal += 1
                let outcome = (meta?.str("outcome") ?? "committed").lowercased()
                if outcome == ObsOptimisticOutcome.rolledBack.rawValue { optimisticRolledBack += 1 }
                else if outcome == ObsOptimisticOutcome.committed.rawValue { optimisticCommitted += 1 }
            case ObsUIEventType.edgeState.rawValue:
                let meta = ObsMetaDict(metaJSON)
                edgeStates[meta?.str("kind") ?? resolvedEntityId, default: 0] += 1
            case ObsUIEventType.errorRecovery.rawValue:
                let meta = ObsMetaDict(metaJSON)
                errorByCategory[meta?.str("category") ?? "unknown", default: 0] += 1
                if let action = meta?.str("recovery") { recoveryByAction[action, default: 0] += 1 }
            case ObsUIEventType.uiError.rawValue:
                let meta = ObsMetaDict(metaJSON)
                errorByCategory[meta?.str("category") ?? DataDomainUtil.nonEmpty(entityType) ?? "unknown", default: 0] += 1
            case ObsUIEventType.captureDedup.rawValue:
                let meta = ObsMetaDict(metaJSON)
                captureDedupByOutcome[meta?.str("outcome") ?? resolvedEntityId, default: 0] += 1
            case ObsUIEventType.settingsChange.rawValue:
                settingsChangeCount += 1
            default:
                break
            }
        }

        func build(topLimit: Int) -> ObsUXTelemetrySummary? {
            guard hasEvents else { return nil }
            let topScreens = screenStats.map { s, st -> ObsScreenDwellStat in
                if st.dwellCount > 0 {
                    return ObsScreenDwellStat(
                        screen: s,
                        impressions: st.dwellCount,
                        total_dwell_ms: st.dwellMs,
                        avg_dwell_ms: DatabaseManager.roundScale(Double(st.dwellMs) / Double(st.dwellCount))
                    )
                }
                return ObsScreenDwellStat(
                    screen: s,
                    impressions: st.totalCount,
                    total_dwell_ms: 0,
                    avg_dwell_ms: 0
                )
            }.sorted { ($0.impressions, $0.total_dwell_ms, $1.screen) > ($1.impressions, $1.total_dwell_ms, $0.screen) }.prefix(topLimit)
            let rollbackRate = optimisticTotal > 0 ? DatabaseManager.roundScale(Double(optimisticRolledBack) / Double(optimisticTotal), scale: 10_000) : 0
            return ObsUXTelemetrySummary(
                screen_impressions: Array(topScreens), funnel_transitions: funnelTransitions,
                optimistic_total: optimisticTotal, optimistic_committed: optimisticCommitted,
                optimistic_rolled_back: optimisticRolledBack, optimistic_rollback_rate: rollbackRate,
                edge_state_counts: edgeStates, error_by_category: errorByCategory,
                recovery_by_action: recoveryByAction, capture_dedup_by_outcome: captureDedupByOutcome,
                settings_change_count: settingsChangeCount
            )
        }
    }

    public func fetchPerfReport(
        sinceTS: String? = nil, untilTS: String? = nil, sessionID: String? = nil,
        sampleKind: String? = nil, metricName: String? = nil, liveSample: RuntimePerfSnapshot? = nil
    ) throws -> ObsPerfReport {
        try performRead { conn in
            try fetchPerfReportUnlocked(
                sinceTS: sinceTS, untilTS: untilTS, sessionID: sessionID,
                sampleKind: sampleKind, metricName: metricName, liveSample: liveSample, on: conn
            )
        }
    }

    internal func fetchPerfReportUnlocked(
        sinceTS: String? = nil, untilTS: String? = nil, sessionID: String? = nil,
        sampleKind: String? = nil, metricName: String? = nil, liveSample: RuntimePerfSnapshot? = nil,
        on conn: SQLiteConnection
    ) throws -> ObsPerfReport {
        let validatedKind: String? = try DataDomainUtil.nonEmpty(sampleKind).map { raw in
            guard let parsed = ObsPerfSampleKind(rawValue: raw.lowercased()) else {
                throw DatabaseError.invalidData("Invalid sample_kind '\(raw)'. Allowed values: \(ObsPerfSampleKind.allCases.map(\.rawValue).joined(separator: ", ")).")
            }
            return parsed.rawValue
        }
        let f = ObsSQLFilters(since: sinceTS, until: untilTS, sessionID: sessionID, extra: [("sample_kind = ?", validatedKind), ("metric_name = ?", metricName)])
        let sql = "SELECT sample_kind, metric_name, value, unit, ts FROM obs_perf_samples \(f.whereClause) ORDER BY ts ASC, id ASC;"
        var totalSamples = 0
        var buckets: [PairKey<String, String>: (unit: String, values: [Double], latest: Double, latestTs: String)] = [:]
        try conn.forEachRow(sql, f.values, cacheable: false) { r in
            let val = r.dbl(2), unit = r.str(3), ts = r.str(4), key = PairKey(a: r.str(0), b: r.str(1))
            totalSamples += 1
            var b = buckets[key] ?? (unit, [], val, ts)
            b.values.append(val); b.latest = val; b.latestTs = ts
            if !unit.isEmpty { b.unit = unit }
            buckets[key] = b
        }
        var byCategory: [String: [ObsPerfMetricAggregate]] = [:]
        for (key, b) in buckets {
            let s = b.values.sorted(), n = s.count
            let exactSum = s.reduce(0.0, +)
            byCategory[key.a, default: []].append(ObsPerfMetricAggregate(
                sample_kind: key.a, metric_name: key.b, unit: b.unit, latest_ts: b.latestTs, count: n,
                min: Self.roundScale(s.first ?? 0), max: Self.roundScale(s.last ?? 0),
                avg: Self.roundScale(n > 0 ? exactSum / Double(n) : 0),
                p50: Self.roundScale(Self.percentile(s, p: 0.50)), p95: Self.roundScale(Self.percentile(s, p: 0.95)),
                p99: Self.roundScale(Self.percentile(s, p: 0.99)), latest: Self.roundScale(b.latest),
                sum: exactSum
            ))
        }
        for kind in byCategory.keys { byCategory[kind]?.sort { $0.metric_name < $1.metric_name } }
        return ObsPerfReport(total_samples: totalSamples, by_category: byCategory, live_sample: liveSample)
    }

    public func fetchObservabilityEvents(
        since: String? = nil, until: String? = nil, sessionID: String? = nil,
        eventType: String? = nil, traceID: String? = nil,
        source: String? = nil, surface: String? = nil, controlID: String? = nil, limit: Int = 200
    ) throws -> [ObsUIEventRecord] {
        let clampedLimit = max(1, min(limit, 5000)), trimmedTrace = DataDomainUtil.nonEmpty(traceID)
        let f = ObsSQLFilters(since: since, until: until, sessionID: sessionID, extra: [
            ("event_type = ?", eventType),
            ("trace_id = ?", trimmedTrace),
            ("source = ?", source),
            ("surface = ?", surface),
            ("control_id = ?", controlID),
        ])
        return try performRead { conn in
            let sql = """
            SELECT id, session_id, ts, event_type, entity_type, entity_id, duration_ms, meta_json,
                   source, surface, control_id, trace_id
            FROM obs_ui_events \(f.whereClause) ORDER BY ts DESC, id DESC LIMIT ?;
            """
            return try conn.queryRows(sql, f.values, clampedLimit, cacheable: false) { r in
                ObsUIEventRecord(
                    id: r.i64(0), session_id: r.str(1), ts: r.str(2), event_type: r.str(3),
                    entity_type: r.optStr(4), entity_id: r.optStr(5), duration_ms: r.optInt(6), meta_json: r.optStr(7),
                    source: r.str(8), surface: r.str(9), control_id: r.str(10), trace_id: r.optStr(11)
                )
            }
        }
    }

    public func fetchObservabilityInputEvents(
        since: String? = nil, until: String? = nil, sessionID: String? = nil,
        source: String? = nil, surface: String? = nil, fieldName: String? = nil,
        action: String? = nil, entityType: String? = nil, entityID: String? = nil,
        limit: Int = 200
    ) throws -> [ObsInputEventRecord] {
        let clampedLimit = max(1, min(limit, 5000))
        let f = ObsSQLFilters(since: since, until: until, sessionID: sessionID, extra: [
            ("source = ?", source), ("surface = ?", surface), ("field_name = ?", fieldName),
            ("action = ?", action), ("entity_type = ?", entityType), ("entity_id = ?", entityID),
        ])
        return try performRead { conn in
            let sql = """
            SELECT id, session_id, ts, source, surface, field_name, action, entity_type, entity_id,
                   trigger, content_text, previous_text, content_hash, outcome, meta_json
            FROM obs_input_events \(f.whereClause) ORDER BY ts DESC, id DESC LIMIT ?;
            """
            return try conn.queryRows(sql, f.values, clampedLimit, cacheable: false) { r in
                ObsInputEventRecord(
                    id: r.i64(0), session_id: r.str(1), ts: r.str(2), source: r.str(3), surface: r.str(4),
                    field_name: r.str(5), action: r.str(6), entity_type: r.str(7), entity_id: r.str(8),
                    trigger: r.str(9), content_text: r.str(10), previous_text: r.optStr(11),
                    content_hash: r.str(12), outcome: r.str(13), meta_json: r.optStr(14)
                )
            }
        }
    }

    public func fetchObservabilityAudioEvents(
        since: String? = nil, until: String? = nil, sessionID: String? = nil,
        playSessionID: String? = nil, skill: String? = nil, barSurface: String? = nil,
        entityType: String? = nil, entityID: Int64? = nil,
        speakingTurnID: Int64? = nil, reviewDrillID: Int64? = nil,
        action: String? = nil, limit: Int = 200
    ) throws -> [ObsAudioEventRecord] {
        let clampedLimit = max(1, min(limit, 5000))
        var clauses: [String] = []
        var strVals: [String] = []
        if let v = DataDomainUtil.nonEmpty(since) { clauses.append("ts >= ?"); strVals.append(v) }
        if let v = DataDomainUtil.nonEmpty(until) { clauses.append("ts <= ?"); strVals.append(v) }
        if let v = DataDomainUtil.nonEmpty(sessionID) { clauses.append("session_id = ?"); strVals.append(v) }
        if let v = DataDomainUtil.nonEmpty(playSessionID) { clauses.append("play_session_id = ?"); strVals.append(v) }
        if let v = DataDomainUtil.nonEmpty(skill) { clauses.append("skill = ?"); strVals.append(v) }
        if let v = DataDomainUtil.nonEmpty(barSurface) { clauses.append("bar_surface = ?"); strVals.append(v) }
        if let v = DataDomainUtil.nonEmpty(entityType) { clauses.append("entity_type = ?"); strVals.append(v) }
        if let v = DataDomainUtil.nonEmpty(action) { clauses.append("action = ?"); strVals.append(v) }
        var intVals: [Int64] = []
        if let id = entityID { clauses.append("entity_id = ?"); intVals.append(id) }
        if let tid = speakingTurnID { clauses.append("speaking_turn_id = ?"); intVals.append(tid) }
        if let did = reviewDrillID { clauses.append("review_drill_id = ?"); intVals.append(did) }
        let whereSQL = clauses.isEmpty ? "" : "WHERE " + clauses.joined(separator: " AND ")
        return try performRead { conn in
            let sql = """
            SELECT id, session_id, ts, play_session_id, source, skill, bar_surface, entity_type, entity_id,
                   speaking_turn_id, review_drill_id, track_kind, audio_take_id, audio_local_path,
                   action, from_sec, to_sec, delta_sec, track_duration_sec, from_rate, to_rate,
                   was_playing, trigger, end_reason, meta_json
            FROM obs_audio_events \(whereSQL) ORDER BY ts DESC, id DESC LIMIT ?;
            """
            return try conn.queryRows(sql, strVals, intVals, clampedLimit, cacheable: false) { r in
                ObsAudioEventRecord(
                    id: r.i64(0), session_id: r.str(1), ts: r.str(2), play_session_id: r.str(3),
                    source: r.str(4), skill: r.str(5), bar_surface: r.str(6), entity_type: r.str(7),
                    entity_id: r.i64(8), speaking_turn_id: r.optI64(9), review_drill_id: r.optI64(10),
                    track_kind: r.str(11), audio_take_id: r.optI64(12), audio_local_path: r.str(13),
                    action: r.str(14), from_sec: r.optDbl(15), to_sec: r.optDbl(16), delta_sec: r.optDbl(17),
                    track_duration_sec: r.optDbl(18), from_rate: r.optDbl(19), to_rate: r.optDbl(20),
                    was_playing: r.optInt(21).map { $0 != 0 }, trigger: r.str(22), end_reason: r.str(23),
                    meta_json: r.optStr(24)
                )
            }
        }
    }

    public func fetchSpeakingAudioTakes(
        speakingSessionID: Int64? = nil, speakingTurnID: Int64? = nil, reviewDrillID: Int64? = nil,
        sourceKind: String? = nil, activeOnly: Bool = false, limit: Int = 200
    ) throws -> [SpeakingAudioTakeRecord] {
        let clampedLimit = max(1, min(limit, 5000))
        var clauses: [String] = []
        var intVals: [Int64] = []
        var strVals: [String] = []
        if let sid = speakingSessionID { clauses.append("speaking_session_id = ?"); intVals.append(sid) }
        if let tid = speakingTurnID { clauses.append("speaking_turn_id = ?"); intVals.append(tid) }
        if let did = reviewDrillID { clauses.append("review_drill_id = ?"); intVals.append(did) }
        if let sk = DataDomainUtil.nonEmpty(sourceKind) { clauses.append("source_kind = ?"); strVals.append(sk) }
        if activeOnly { clauses.append("is_active = 1") }
        let whereSQL = clauses.isEmpty ? "" : "WHERE " + clauses.joined(separator: " AND ")
        return try performRead { conn in
            let sql = """
            SELECT id, created_at, obs_session_id, speaking_session_id, speaking_turn_id, review_drill_id,
                   source_kind, take_index, run_id, is_active, superseded_by_take_id,
                   audio_local_path, audio_url, audio_sha256, audio_bytes, duration_sec,
                   sample_rate, channel_count, transcript, agy_feedback, review_status
            FROM speaking_audio_takes \(whereSQL)
            ORDER BY speaking_session_id DESC, speaking_turn_id ASC, take_index ASC, id ASC LIMIT ?;
            """
            return try conn.queryRows(sql, intVals, strVals, clampedLimit, cacheable: false) { r in
                SpeakingAudioTakeRecord(
                    id: r.i64(0), created_at: r.str(1), obs_session_id: r.str(2),
                    speaking_session_id: r.i64(3), speaking_turn_id: r.i64(4), review_drill_id: r.optI64(5),
                    source_kind: r.str(6), take_index: r.i(7), run_id: r.str(8),
                    is_active: r.bool(9), superseded_by_take_id: r.optI64(10),
                    audio_local_path: r.str(11), audio_url: r.str(12), audio_sha256: r.str(13),
                    audio_bytes: r.optI64(14), duration_sec: r.optDbl(15),
                    sample_rate: r.optInt(16), channel_count: r.optInt(17),
                    transcript: r.str(18), agy_feedback: r.str(19), review_status: r.str(20)
                )
            }
        }
    }

    public func fetchTraceTimeline(traceID: String, limit: Int = 200) throws -> ObsTraceTimeline {
        guard let trimmedTrace = DataDomainUtil.nonEmpty(traceID) else {
            throw DatabaseError.invalidData("trace_id must not be empty.")
        }
        let clampedLimit = max(1, min(limit, 2000))
        return try performRead { conn in
            var entries: [ObsTraceEntry] = []
            try conn.forEachRow(
                "SELECT session_id, ts, event_type, entity_type, entity_id, duration_ms, meta_json FROM obs_ui_events WHERE trace_id = ? ORDER BY ts ASC, id ASC LIMIT ?;",
                trimmedTrace, clampedLimit, cacheable: false
            ) { r in
                let metaRaw = r.optStr(6)
                let meta = ObsMetaDict(metaRaw)
                let evType = r.str(2)
                entries.append(ObsTraceEntry(
                    source: "ui_event", ts: r.str(1), session_id: r.str(0), span_id: meta?.str("span_id"),
                    parent_span_id: meta?.str("parent_span_id"), name: evType, kind: r.optStr(3),
                    status: meta?.str("outcome") ?? (evType == ObsUIEventType.uiError.rawValue ? "error" : "ok"),
                    duration_ms: r.optInt(5).map(Double.init), entity_type: r.optStr(3), entity_id: r.optStr(4), meta_json: metaRaw
                ))
            }
            try conn.forEachRow(
                "SELECT session_id, ts, sample_kind, metric_name, value, unit, meta_json FROM obs_perf_samples WHERE json_valid(meta_json) AND json_extract(meta_json, '$.trace_id') = ? ORDER BY ts ASC, id ASC LIMIT ?;",
                trimmedTrace, clampedLimit, cacheable: false
            ) { r in
                let metaRaw = r.optStr(6)
                guard let meta = ObsMetaDict(metaRaw), meta.str("trace_id") == trimmedTrace else { return }
                entries.append(ObsTraceEntry(
                    source: "perf_sample", ts: r.str(1), session_id: r.str(0), span_id: meta.str("span_id"),
                    parent_span_id: meta.str("parent_span_id"), name: meta.str("span_name") ?? r.str(3),
                    kind: meta.str("span_kind") ?? r.str(2), status: meta.str("status") ?? "ok",
                    duration_ms: r.str(5) == "ms" ? Self.roundScale(r.dbl(4)) : nil,
                    entity_type: r.str(2), entity_id: r.str(3), meta_json: metaRaw
                ))
            }
            try conn.forEachRow(
                "SELECT session_id, ts, run_id, page_kind, outcome, parse_ms, media_ms, db_ms, meta_json FROM obs_capture_runs WHERE json_valid(meta_json) AND json_extract(meta_json, '$.trace_id') = ? ORDER BY ts ASC, id ASC LIMIT ?;",
                trimmedTrace, clampedLimit, cacheable: false
            ) { r in
                let metaRaw = r.optStr(8)
                guard let meta = ObsMetaDict(metaRaw), meta.str("trace_id") == trimmedTrace else { return }
                entries.append(ObsTraceEntry(
                    source: "capture_run", ts: r.str(1), session_id: r.str(0), span_id: meta.str("span_id") ?? r.str(2),
                    parent_span_id: meta.str("parent_span_id"), name: "capture:\(r.str(3))", kind: ObsSpanKind.captureStage.rawValue,
                    status: r.str(4), duration_ms: Self.roundScale(r.dbl(5) + r.dbl(6) + r.dbl(7)),
                    entity_type: r.str(3), entity_id: r.str(2), meta_json: metaRaw
                ))
            }
            entries.sort { ($0.ts, $0.source, $0.name) < ($1.ts, $1.source, $1.name) }
            let limited = Array(entries.prefix(clampedLimit))
            let errStatuses: Set<String> = ["error", "rolled_back", "parse_error", "media_failed", "incomplete"]
            return ObsTraceTimeline(
                trace_id: trimmedTrace, entry_count: limited.count, started_at: limited.first?.ts, ended_at: limited.last?.ts,
                span_count: limited.filter { $0.span_id != nil }.count,
                error_count: limited.filter { errStatuses.contains(($0.status ?? "").lowercased()) }.count, entries: limited
            )
        }
    }

    public func fetchDiagnosticsBundle(
        topLimit: Int = 10, sinceTS: String? = DatabaseManager.recentWindowSinceISO(), untilTS: String? = nil,
        sessionID: String? = nil, auditLimit: Int = 20, liveSample: RuntimePerfSnapshot? = nil,
        forceRefreshDeepHealth: Bool = false
    ) throws -> ObsDiagnosticsBundle {
        try performRead { conn in
            let health = try fetchDatabaseHealthUnlocked(
                on: conn, includeDeepChecks: true, allowCachedDeepChecks: !forceRefreshDeepHealth
            )
            let summary = try fetchObservabilitySummaryUnlocked(
                sinceTS: sinceTS, untilTS: untilTS, sessionID: sessionID, topLimit: topLimit, on: conn
            )
            let perf = try fetchPerfReportUnlocked(
                sinceTS: sinceTS, untilTS: untilTS, sessionID: sessionID,
                sampleKind: nil, metricName: nil, liveSample: liveSample, on: conn
            )
            let audit = try fetchCaptureAuditReportUnlocked(
                limit: auditLimit, sinceTS: sinceTS, untilTS: untilTS, sessionID: sessionID, on: conn
            )
            let includeLiveOverlays = shouldIncludeLiveOverlays(untilTS: untilTS, sessionID: sessionID)
            let slo = Self.evaluateSLOReport(
                perf: perf, summary: summary, audit: audit, health: health,
                includeLiveOverlays: includeLiveOverlays
            )
            return ObsDiagnosticsBundle(health: health, summary: summary, perf: perf, audit: audit, slo: slo)
        }
    }

    public func fetchSLOReport(
        sinceTS: String? = DatabaseManager.recentWindowSinceISO(), untilTS: String? = nil, sessionID: String? = nil
    ) throws -> ObsSLOReport {
        try performRead { conn in
            let health = try fetchDatabaseHealthUnlocked(on: conn, includeDeepChecks: true, allowCachedDeepChecks: true)
            let perf = try fetchPerfReportUnlocked(
                sinceTS: sinceTS, untilTS: untilTS, sessionID: sessionID,
                sampleKind: nil, metricName: nil, liveSample: nil, on: conn
            )
            let audit = try fetchCaptureAuditReportUnlocked(
                limit: 20, sinceTS: sinceTS, untilTS: untilTS, sessionID: sessionID, on: conn
            )
            let summary = try fetchSLOSummaryInputsUnlocked(
                sinceTS: sinceTS, untilTS: untilTS, sessionID: sessionID, on: conn
            )
            let includeLiveOverlays = shouldIncludeLiveOverlays(untilTS: untilTS, sessionID: sessionID)
            return Self.evaluateSLOReport(
                perf: perf, summary: summary, audit: audit, health: health,
                includeLiveOverlays: includeLiveOverlays
            )
        }
    }

    private func shouldIncludeLiveOverlays(untilTS: String?, sessionID: String?) -> Bool {
        guard !isReadOnly else { return false }
        guard DataDomainUtil.nonEmpty(untilTS) == nil else { return false }
        if let requestedSessionID = DataDomainUtil.nonEmpty(sessionID) {
            return attachedObservabilitySessionID == requestedSessionID
        }
        return true
    }

    private func fetchSLOSummaryInputsUnlocked(
        sinceTS: String?, untilTS: String?, sessionID: String?, on conn: SQLiteConnection
    ) throws -> ObsSummaryReport {
        let f = ObsSQLFilters(since: sinceTS, until: untilTS, sessionID: sessionID)
        let uiCounts = try conn.queryOne(
            """
            SELECT COUNT(*),
                   COALESCE(SUM(CASE WHEN event_type = 'ui_error' THEN 1 ELSE 0 END), 0),
                   COALESCE(SUM(CASE WHEN event_type IN ('drill_session', 'drill_attempt', 'audio_recording', 'drill_sync', 'drill_grade') THEN 1 ELSE 0 END), 0),
                   COALESCE(SUM(CASE WHEN event_type IN ('audio_recording', 'optimistic_update') THEN 1 ELSE 0 END), 0)
            FROM obs_ui_events \(f.whereClause);
            """,
            f.values, cacheable: false
        ) { ($0.i(0), $0.i(1), $0.i(2), $0.i(3)) } ?? (0, 0, 0, 0)

        let totalUI = uiCounts.0
        let uiErrorCount = uiCounts.1
        let hasReviewDrills = uiCounts.2 > 0
        let detailMetaCount = uiCounts.3

        var recTotal = 0, recFailed = 0
        var optimisticTotal = 0, optimisticCommitted = 0, optimisticRolledBack = 0
        if detailMetaCount > 0 {
            try conn.forEachRow(
                """
                SELECT event_type, meta_json FROM obs_ui_events
                \(f.andPrefix)event_type IN ('audio_recording', 'optimistic_update');
                """,
                f.values, cacheable: false
            ) { r in
                let eventType = r.str(0)
                let meta = ObsMetaDict(r.optStr(1))
                if eventType == ObsUIEventType.audioRecording.rawValue {
                    recTotal += 1
                    let outcome = (meta?.str("outcome", "stage", "status", "error_code") ?? "unknown").lowercased()
                    if Self.classifyAudioRecordingOutcome(outcome) == .failed {
                        recFailed += 1
                    }
                } else if eventType == ObsUIEventType.optimisticUpdate.rawValue {
                    optimisticTotal += 1
                    let outcome = (meta?.str("outcome") ?? "committed").lowercased()
                    if outcome == ObsOptimisticOutcome.rolledBack.rawValue { optimisticRolledBack += 1 }
                    else if outcome == ObsOptimisticOutcome.committed.rawValue { optimisticCommitted += 1 }
                }
            }
        }

        var totalRuns = 0, ok = 0, dup = 0, fail = 0
        var effectiveAcc = CaptureEffectiveAttemptAccumulator()
        try conn.forEachRow(
            "SELECT run_id, outcome, attempt_group_id FROM obs_capture_runs \(f.whereClause);",
            f.values, cacheable: false
        ) { r in
            totalRuns += 1
            let runId = r.str(0), outcomeStr = r.str(1)
            let attemptGroup = DataDomainUtil.nonEmpty(r.optStr(2)) ?? runId
            if let parsedOutcome = ObsCaptureOutcome(rawValue: outcomeStr) {
                switch parsedOutcome {
                case .saved, .upgraded: ok += 1
                case .skippedDuplicate: dup += 1
                case .incomplete, .parseError, .mediaFailed: fail += 1
                case .cancelledSuperseded, .userDismissed: break
                }
                effectiveAcc.record(attemptGroup: attemptGroup, outcome: parsedOutcome)
            }
        }

        let byEventType: [String: Int] = uiErrorCount > 0 ? [ObsUIEventType.uiError.rawValue: uiErrorCount] : [:]
        let reviewDrillsSummary: ObsReviewDrillsSummary? = hasReviewDrills
            ? ObsReviewDrillsSummary(
                session_total: 0, session_passed_count: 0, session_submitted_count: 0,
                session_abandoned_count: 0, session_by_outcome: [:],
                attempt_total: 0, attempt_passed_count: 0, attempt_failed_count: 0,
                attempt_submitted_count: 0, attempt_pass_rate: 0,
                attempt_by_skill: [], attempt_fail_reasons: [:],
                recording_total: recTotal, recording_success_count: 0, recording_failed_count: recFailed,
                recording_mic_denied_count: 0, recording_too_short_count: 0, recording_by_outcome: [:],
                sync_count: 0, grade_batch_count: 0, grade_passed_count: 0, grade_retry_count: 0
            )
            : nil
        let rollbackRate = optimisticTotal > 0 ? Self.roundScale(Double(optimisticRolledBack) / Double(optimisticTotal), scale: 10_000) : 0
        let uxTelemetry: ObsUXTelemetrySummary? = optimisticTotal > 0
            ? ObsUXTelemetrySummary(
                screen_impressions: [], funnel_transitions: [:],
                optimistic_total: optimisticTotal, optimistic_committed: optimisticCommitted,
                optimistic_rolled_back: optimisticRolledBack, optimistic_rollback_rate: rollbackRate,
                edge_state_counts: [:], error_by_category: [:],
                recovery_by_action: [:], capture_dedup_by_outcome: [:],
                settings_change_count: 0
            )
            : nil

        return ObsSummaryReport(
            ui_events: ObsUIEventsSummary(
                total_events: totalUI, session_count: 0, by_event_type: byEventType,
                top_tests: [], top_questions: [], top_clips: [], recent_sessions: []
            ),
            audio_play_spans: ObsAudioPlaySummary(
                total_spans: 0, total_played_sec: 0, per_log_part: [], transcript_block_heat: []
            ),
            capture_runs: ObsCaptureRunsSummary(
                total_runs: totalRuns, success_count: ok, skipped_duplicate_count: dup, failure_count: fail,
                cancelled_count: 0, user_dismissed_count: 0, snapshot_fallback_count: 0, dom_fallback_count: 0,
                attempt_group_count: effectiveAcc.attemptGroupCount,
                overall_success_rate: totalRuns > 0 ? Self.roundScale(Double(ok + dup) / Double(totalRuns), scale: 10_000) : 0,
                effective_success_rate: effectiveAcc.effectiveSuccessRate(),
                avg_parse_ms: 0, p50_parse_ms: 0, p95_parse_ms: 0,
                avg_media_ms: 0, p50_media_ms: 0, p95_media_ms: 0,
                avg_db_ms: 0, p50_db_ms: 0, p95_db_ms: 0,
                dedup_hit_rate: totalRuns > 0 ? Self.roundScale(Double(dup) / Double(totalRuns), scale: 10_000) : 0,
                upgrade_count: 0, by_parse_source: [:], by_outcome: [:]
            ),
            review_drills_summary: reviewDrillsSummary,
            ux_telemetry: uxTelemetry
        )
    }

    private static func evaluateSLOReport(
        perf: ObsPerfReport, summary: ObsSummaryReport, audit: ObsCaptureAuditReport, health: DatabaseHealthReport,
        includeLiveOverlays: Bool
    ) -> ObsSLOReport {

        var metricLookup: [String: ObsPerfMetricAggregate] = [:]
        for kind in perf.by_category.keys.sorted() {
            for item in perf.by_category[kind] ?? [] {
                metricLookup["\(item.sample_kind)/\(item.metric_name)"] = item
                if metricLookup[item.metric_name] == nil { metricLookup[item.metric_name] = item }
            }
        }
        func sumMetric(kind: String, name: String) -> Int {
            Int((metricLookup["\(kind)/\(name)"]?.sum ?? 0).rounded())
        }
        func fmtMs(_ v: Double) -> String { String(format: "%.1fms", v) }
        func fmtPct(_ ratio: Double) -> String { String(format: "%.1f%%", ratio * 100.0) }
        func fmtBytes(_ b: Int64) -> String {
            let c = max(0, b)
            if c >= 1_048_576 { return String(format: "%.2f MB", Double(c) / 1_048_576.0) }
            return c >= 1_024 ? String(format: "%.1f KB", Double(c) / 1_024.0) : "\(c) B"
        }

        var checks: [ObsSLOCheckResult] = []
        func addCheck(_ id: String, _ title: String, _ status: ObsSLOStatus, _ obs: String, _ target: String, samples: Int = 0, value: Double? = nil) {
            checks.append(ObsSLOCheckResult(id: id, title: title, status: status, observed_summary: obs, target_summary: target, sample_count: samples, metric_value: value))
        }
        func addLatencyCheck(_ id: String, _ title: String, key: String, emptyMsg: String, target: String, p50Warn: Double, p95Warn: Double, p95Crit: Double) {
            if let m = metricLookup[key] {
                let st: ObsSLOStatus = m.p95 > p95Crit ? .critical : ((m.p50 > p50Warn || m.p95 > p95Warn) ? .warning : .healthy)
                addCheck(id, title, st, "p50 \(fmtMs(m.p50)) · p95 \(fmtMs(m.p95)) · p99 \(fmtMs(m.p99))", target, samples: m.count, value: m.p95)
            } else {
                addCheck(id, title, .noData, emptyMsg, target)
            }
        }
        addLatencyCheck("cold_launch_tti", "冷启动 TTI", key: "launch/\(ObsPerfMetricName.ttiMs)", emptyMsg: "暂无启动样本", target: "p50 ≤ 350ms · p95 ≤ 600ms", p50Warn: 350, p95Warn: 600, p95Crit: 800)
        addLatencyCheck("warm_resume_cache", "前台热恢复", key: "launch/\(ObsPerfMetricName.warmResumeMs)", emptyMsg: "暂无热恢复样本", target: "p50 ≤ 15ms · p95 ≤ 40ms", p50Warn: 15, p95Warn: 40, p95Crit: 100)

        let hang = metricLookup["fluidity/\(ObsPerfMetricName.hangMs)"], hitch = metricLookup["fluidity/\(ObsPerfMetricName.hitchMs)"]
        if let hang {
            let st: ObsSLOStatus = (hang.max >= 500.0 || hang.count >= 3) ? .critical : .warning
            let hitchSuffix = hitch.map { " · 轻卡顿 \($0.count) 次" } ?? ""
            addCheck("main_thread_fluidity", "主线程流畅度", st, "卡顿 \(hang.count) 次 · 最长 \(fmtMs(hang.max))\(hitchSuffix)",
                     "≥250ms 卡顿 0 次 · 单次 < 500ms", samples: hang.count + (hitch?.count ?? 0), value: hang.max)
        } else if let hitch {
            addCheck("main_thread_fluidity", "主线程流畅度", hitch.p95 >= 120.0 ? .warning : .healthy,
                     "无 ≥250ms 卡顿 · 轻卡顿 \(hitch.count) 次 (p95 \(fmtMs(hitch.p95)))",
                     "≥250ms 卡顿 0 次 · 轻卡顿 p95 < 120ms", samples: hitch.count, value: hitch.p95)
        } else {
            addCheck("main_thread_fluidity", "主线程流畅度", .healthy, "0 次主线程卡顿", "≥250ms 卡顿 0 次", value: 0)
        }

        let totalRows = health.tables.reduce(Int64(0)) { $0 + $1.row_count }
        let obsTables = health.tables.filter { $0.name.hasPrefix("obs_") }
        let trajectoryTables = obsTables.filter { $0.name != "obs_perf_samples" }
        let perfTables = obsTables.filter { $0.name == "obs_perf_samples" }
        let obsRowRatio = totalRows > 0 ? Self.roundScale(Double(obsTables.reduce(Int64(0)) { $0 + $1.row_count }) / Double(totalRows), scale: 10_000) : 0
        let dbstatAvail = health.tables.contains { $0.approx_bytes != nil }
        let totalTableBytes = dbstatAvail ? health.tables.reduce(Int64(0)) { $0 + ($1.approx_bytes ?? 0) } : 0
        let obsTableBytes = dbstatAvail ? obsTables.reduce(Int64(0)) { $0 + ($1.approx_bytes ?? 0) } : 0
        let trajectoryBytes = dbstatAvail ? trajectoryTables.reduce(Int64(0)) { $0 + ($1.approx_bytes ?? 0) } : 0
        let perfBytes = dbstatAvail ? perfTables.reduce(Int64(0)) { $0 + ($1.approx_bytes ?? 0) } : 0
        let obsBytesRatio: Double? = (dbstatAvail && totalTableBytes > 0) ? Self.roundScale(Double(obsTableBytes) / Double(totalTableBytes), scale: 10_000) : nil
        let deepChecksSkipped = health.quick_check_messages == ["skipped"]
        let persistedBusyRetries = sumMetric(kind: ObsPerfSampleKind.database.rawValue, name: ObsPerfMetricName.dbBusyRetries)
        let persistedSlowQueries = metricLookup["\(ObsPerfSampleKind.cpu.rawValue)/\(ObsPerfMetricName.slowQueryMs)"]?.count ?? 0
        let liveBusyRetries = includeLiveOverlays ? Int(health.db_busy_retries) : 0
        let liveSlowQueries = includeLiveOverlays ? Int(health.slow_query_count) : 0
        let effectiveBusyRetries = max(persistedBusyRetries, liveBusyRetries)
        let effectiveSlowQueries = max(persistedSlowQueries, liveSlowQueries)
        let hasSQLiteWarning = health.wal_file_bytes > 2_097_152 || effectiveBusyRetries > 0 || effectiveSlowQueries > 0
        let walStatus: ObsSLOStatus
        if deepChecksSkipped {
            walStatus = health.wal_file_bytes > 4_194_304 ? .critical : (hasSQLiteWarning ? .warning : .noData)
        } else {
            walStatus = (!health.quick_check_ok || health.foreign_key_violations > 0 || health.wal_file_bytes > 4_194_304) ? .critical
                : (hasSQLiteWarning ? .warning : .healthy)
        }
        let obsFootprintText = dbstatAvail
            ? "轨迹 \(fmtBytes(trajectoryBytes)) · 性能 \(fmtBytes(perfBytes))"
            : "轨迹 \(trajectoryTables.reduce(Int64(0)) { $0 + $1.row_count }) 行 · 性能 \(perfTables.reduce(Int64(0)) { $0 + $1.row_count }) 行"
        let integritySummary = deepChecksSkipped
            ? "完整性 未执行（跳过深度校验）"
            : "完整性 \(health.quick_check_ok ? "OK" : "异常") · FK \(health.foreign_key_violations)"
        var walObsParts = [integritySummary, "WAL \(fmtBytes(health.wal_file_bytes))", obsFootprintText]
        if effectiveBusyRetries > 0 { walObsParts.append("busy 重试 \(effectiveBusyRetries) 次") }
        if effectiveSlowQueries > 0 { walObsParts.append("慢查询 \(effectiveSlowQueries) 次") }
        addCheck("sqlite_wal_health", "SQLite 与 WAL 健康", walStatus,
                 walObsParts.joined(separator: " · "),
                 "quick_check OK · FK 0 · WAL ≤ 2 MB（异常 > 4 MB）· 无 TTL 全量留存", samples: health.tables.count, value: Double(health.wal_file_bytes))

        let cap = summary.capture_runs
        if cap.total_runs > 0 {
            if cap.success_count + cap.failure_count > 0 {
                let capStatus: ObsSLOStatus = cap.effective_success_rate < 0.90 ? .critical : (cap.effective_success_rate < 0.98 ? .warning : .healthy)
                addCheck("capture_effective_success", "抓取有效成功率", capStatus,
                         "有效率 \(fmtPct(cap.effective_success_rate)) · 去重率 \(fmtPct(cap.dedup_hit_rate)) (\(cap.total_runs) 次)",
                         "按组有效成功率 ≥ 98%", samples: cap.total_runs, value: cap.effective_success_rate)
            } else {
                addCheck("capture_effective_success", "抓取有效成功率", .noData,
                         "暂无有效抓取尝试 · 去重率 \(fmtPct(cap.dedup_hit_rate)) (\(cap.total_runs) 次)",
                         "按组有效成功率 ≥ 98%")
            }
            addCheck("capture_regressions", "抓取质量无回归", audit.regression_count > 0 ? .critical : .healthy,
                     "回归 \(audit.regression_count) 次 · 异常 \(audit.anomalous_count) 次", "regression = 0",
                     samples: audit.total_runs_scanned, value: Double(audit.regression_count))
        } else {
            addCheck("capture_effective_success", "抓取有效成功率", .noData, "暂无抓取样本", "按组有效成功率 ≥ 98%")
            addCheck("capture_regressions", "抓取质量无回归", .noData, "暂无抓取审计样本", "regression = 0")
        }

        let drillEval = metricLookup["fluidity/\(ObsPerfMetricName.drillEvalMs)"]
        let recStart = metricLookup["fluidity/\(ObsPerfMetricName.recordingStartMs)"]
        let recStop = metricLookup["fluidity/\(ObsPerfMetricName.recordingStopMs)"]
        let recFailed = summary.review_drills_summary?.recording_failed_count ?? 0
        if drillEval != nil || recStart != nil || recStop != nil || summary.review_drills_summary != nil {
            let drillSlow = (drillEval?.p95 ?? 0) > 10.0 || (recStart?.p95 ?? 0) > 300.0 || (recStop?.p95 ?? 0) > 200.0
            let parts = [
                drillEval.map { "判分 p95 \(fmtMs($0.p95))" },
                recStart.map { "起录 p95 \(fmtMs($0.p95))" },
                recStop.map { "停录 p95 \(fmtMs($0.p95))" },
                "录音失败 \(recFailed)",
            ].compactMap { $0 }
            addCheck("review_drills_recording", "复盘验收与录音", recFailed > 0 ? .critical : (drillSlow ? .warning : .healthy),
                     parts.joined(separator: " · "), "判分 ≤ 10ms · 起录 ≤ 300ms · 停录 ≤ 200ms · 失败 0",
                     samples: (drillEval?.count ?? 0) + (recStart?.count ?? 0) + (recStop?.count ?? 0), value: Double(recFailed))
        } else {
            addCheck("review_drills_recording", "复盘验收与录音", .noData, "暂无验收与录音样本", "判分 ≤ 10ms · 起录 ≤ 300ms · 停录 ≤ 200ms")
        }

        let rollbackRate = summary.ux_telemetry?.optimistic_rollback_rate ?? 0
        if let ux = summary.ux_telemetry, ux.optimistic_total > 0 {
            addCheck("optimistic_reliability", "乐观更新可靠性", rollbackRate > 0.10 ? .critical : (rollbackRate > 0.02 ? .warning : .healthy),
                     "回滚率 \(fmtPct(rollbackRate)) (\(ux.optimistic_rolled_back)/\(ux.optimistic_total))", "回滚率 ≤ 2.0%",
                     samples: ux.optimistic_total, value: rollbackRate)
        } else {
            addCheck("optimistic_reliability", "乐观更新可靠性", .noData, "暂无乐观更新样本", "回滚率 ≤ 2.0%")
        }

        let droppedTotal = sumMetric(kind: ObsPerfSampleKind.stability.rawValue, name: ObsPerfMetricName.obsDroppedOverflow)
        let failedTotal = sumMetric(kind: ObsPerfSampleKind.stability.rawValue, name: ObsPerfMetricName.obsFailedFlush)
        let backpressureTotal = sumMetric(kind: ObsPerfSampleKind.stability.rawValue, name: ObsPerfMetricName.obsBackpressureCount)
        addCheck("recorder_self_health", "观测队列自健康",
                 (droppedTotal > 0 || failedTotal > 0) ? .critical : (backpressureTotal > 0 ? .warning : .healthy),
                 "溢出丢弃 \(droppedTotal) · 刷盘失败 \(failedTotal) · 背压 \(backpressureTotal)", "溢出 0 · 刷盘失败 0",
                 samples: (metricLookup["stability/\(ObsPerfMetricName.obsDroppedOverflow)"]?.count ?? 0)
                    + (metricLookup["stability/\(ObsPerfMetricName.obsFailedFlush)"]?.count ?? 0)
                    + (metricLookup["stability/\(ObsPerfMetricName.obsBackpressureCount)"]?.count ?? 0),
                 value: Double(droppedTotal + failedTotal))

        let priorityMetrics = [
            ObsPerfMetricName.ttiMs, ObsPerfMetricName.warmResumeMs, ObsPerfMetricName.navSwitchMs,
            ObsPerfMetricName.viewRenderMs, ObsPerfMetricName.renderMs, ObsPerfMetricName.hangMs,
            ObsPerfMetricName.hitchMs, ObsPerfMetricName.scrollHitchMs, ObsPerfMetricName.optimisticCommitMs,
            ObsPerfMetricName.dbQueryMs, ObsPerfMetricName.dbTransactionMs, ObsPerfMetricName.slowQueryMs,
            ObsPerfMetricName.bridgeExtractMs, ObsPerfMetricName.parseMs, ObsPerfMetricName.dedupCheckMs,
            ObsPerfMetricName.mediaDownloadMs, ObsPerfMetricName.dbCommitMs, ObsPerfMetricName.drillEvalMs,
            ObsPerfMetricName.recordingStartMs, ObsPerfMetricName.recordingStopMs, ObsPerfMetricName.obsFlushMs,
        ]
        var cacheHitRates: [String: Double] = [:]
        for agg in perf.by_category[ObsPerfSampleKind.cache.rawValue] ?? [] {
            let key = ObsPerfMetricName.cacheHitRateMetricName(for: agg.metric_name)
            cacheHitRates[key] = Self.roundScale(agg.latest, scale: 10_000)
        }
        if includeLiveOverlays {
            for liveCache in ObsQueryRuntimeTracker.shared.snapshot().caches where (liveCache.hits + liveCache.misses) > 0 {
                let key = ObsPerfMetricName.cacheHitRateMetricName(for: liveCache.cache_name)
                if cacheHitRates[key] == nil { cacheHitRates[key] = liveCache.hit_rate }
            }
        }
        let uiErrCount = summary.ui_events.by_event_type[ObsUIEventType.uiError.rawValue, default: 0]
        let errorRate = summary.ui_events.total_events > 0 ? Self.roundScale(Double(uiErrCount) / Double(summary.ui_events.total_events), scale: 10_000) : 0
        let healthy = checks.filter { $0.status == .healthy }.count, warning = checks.filter { $0.status == .warning }.count
        let critical = checks.filter { $0.status == .critical }.count, noData = checks.filter { $0.status == .noData }.count
        let overall: ObsSLOStatus = critical > 0 ? .critical : (warning > 0 ? .warning : (healthy > 0 ? .healthy : .noData))
        return ObsSLOReport(
            evaluated_at: ObsTimestamp.nowISO8601(), overall_status: overall,
            healthy_count: healthy, warning_count: warning, critical_count: critical, no_data_count: noData,
            checks: checks, latency_highlights: priorityMetrics.compactMap { metricLookup[$0] },
            capture_dedup_rate: cap.dedup_hit_rate, capture_effective_success_rate: cap.effective_success_rate,
            error_rate: errorRate, optimistic_rollback_rate: rollbackRate, cache_hit_rates: cacheHitRates,
            dropped_overflow_total: droppedTotal, failed_flush_total: failedTotal,
            wal_file_bytes: health.wal_file_bytes, obs_row_ratio: obsRowRatio, obs_bytes_ratio: obsBytesRatio
        )
    }

    public func fetchObservabilityRuns(
        since: String? = nil, until: String? = nil, sessionID: String? = nil,
        runID: String? = nil, outcome: String? = nil, attemptGroupID: String? = nil, limit: Int = 200
    ) throws -> [ObsCaptureRunRecord] {
        let clampedLimit = max(1, min(limit, 5000))
        return try performRead { conn in
            let f = ObsSQLFilters(since: since, until: until, sessionID: sessionID, extra: [
                ("run_id = ?", runID), ("outcome = ?", outcome),
                ("attempt_group_id = ?", attemptGroupID),
            ])
            let sql = "SELECT \(Self.captureRunSelectColumnsSQL) FROM obs_capture_runs \(f.whereClause) ORDER BY ts DESC, id DESC LIMIT ?;"
            return try conn.queryRows(sql, f.values, clampedLimit, cacheable: false, map: Self.readCaptureRunRow)
        }
    }

    public func fetchRawCapture(id: Int64) throws -> RawCaptureDetail? {
        try performRead { conn in
            let sql = "SELECT id, source_url, page_title, skill_hint, payload_json, status, created_at FROM raw_captures WHERE id = ? LIMIT 1;"
            guard let row = try conn.queryOne(sql, id, cacheable: false, map: {
                ($0.i64(0), $0.str(1), $0.str(2), $0.str(3), $0.str(4), $0.str(5), $0.str(6))
            }) else { return nil }
            let relatedRuns = try conn.queryRows("SELECT run_id FROM obs_capture_runs WHERE raw_capture_id = ? ORDER BY ts DESC, id DESC;", id, cacheable: false) { $0.str(0) }
            return RawCaptureDetail(
                id: row.0, source_url: row.1, page_title: row.2, skill_hint: row.3, payload_json: row.4,
                payload_bytes: row.4.utf8.count, status: row.5, created_at: row.6, related_run_ids: relatedRuns
            )
        }
    }

    public func fetchDatabaseHealth() throws -> DatabaseHealthReport {
        try performRead { conn in
            try fetchDatabaseHealthUnlocked(on: conn, includeDeepChecks: true, allowCachedDeepChecks: false)
        }
    }

    internal func fetchDatabaseHealthUnlocked(
        on conn: SQLiteConnection,
        includeDeepChecks: Bool = true,
        allowCachedDeepChecks: Bool = false
    ) throws -> DatabaseHealthReport {
        let dbBytes = Self.statFileBytes(atPath: databasePath), walBytes = Self.statFileBytes(atPath: databasePath + "-wal")
        let shmBytes = Self.statFileBytes(atPath: databasePath + "-shm"), rt = runtimeMetrics()
        let journalMode = try conn.queryOne("PRAGMA journal_mode;", cacheable: false) { $0.str(0) } ?? ""
        let userVersion = try conn.queryInt64("PRAGMA user_version;", cacheable: false) ?? 0
        let pageSize = try conn.queryInt64("PRAGMA page_size;", cacheable: false) ?? 0
        let pageCount = try conn.queryInt64("PRAGMA page_count;", cacheable: false) ?? 0
        let freelistCount = try conn.queryInt64("PRAGMA freelist_count;", cacheable: false) ?? 0
        let schemaVersion: String?
        do {
            schemaVersion = try conn.queryOne("SELECT value FROM settings WHERE key = 'schema_version' LIMIT 1;", cacheable: false) { $0.str(0) }
        } catch {
            schemaVersion = nil
            recordNonFatalDatabaseError(
                code: "db_health_schema_version_failed",
                context: "Database health schema_version query failed",
                error: error
            )
        }

        let quickCheckOK: Bool
        let quickCheckMsgs: [String]
        let fkViolations: Int
        let tableStats: [DatabaseHealthTableStat]
        let rawByStatus: [String: Int]

        if !includeDeepChecks {
            quickCheckOK = true
            quickCheckMsgs = ["skipped"]
            fkViolations = 0
            tableStats = []
            rawByStatus = [:]
        } else {
            _ = refreshExternalDataVersionIfNeeded()
            let nowNs = RuntimePerfSampler.monotonicUptimeNanoseconds()
            let preRead: (
                hit: CachedDeepDatabaseHealth?,
                epochs: DeepHealthEpochSnapshot,
                canCache: Bool
            ) = cacheLock.withLock {
                let epochs = DeepHealthEpochSnapshot(
                    mutationEpoch: mutationEpoch,
                    externalChangeEpoch: externalChangeEpoch,
                    observabilityWriteEpoch: observabilityWriteEpoch
                )
                let writesInFlight = (inFlightWrites > 0 || inFlightObservabilityWrites > 0)
                if allowCachedDeepChecks,
                   !writesInFlight,
                   let cached = cachedDeepDatabaseHealth,
                   cached.mutationEpoch == epochs.mutationEpoch,
                   cached.externalChangeEpoch == epochs.externalChangeEpoch,
                   cached.observabilityWriteEpoch == epochs.observabilityWriteEpoch,
                   nowNs >= cached.cachedAtUptimeNs,
                   (nowNs - cached.cachedAtUptimeNs) < Self.deepHealthCacheTTLNs
                {
                    return (cached, epochs, false)
                }
                return (nil, epochs, !writesInFlight)
            }

            if let cachedHit = preRead.hit {
                quickCheckOK = cachedHit.quickCheckOK
                quickCheckMsgs = cachedHit.quickCheckMessages
                fkViolations = cachedHit.foreignKeyViolations
                tableStats = cachedHit.tables
                rawByStatus = cachedHit.rawCapturesByStatus
            } else {
                let freshQuickCheckMsgs = try conn.queryRows("PRAGMA quick_check;", cacheable: false) { $0.str(0) }
                let freshQuickCheckOK = freshQuickCheckMsgs.count == 1 && freshQuickCheckMsgs[0].lowercased() == "ok"
                var freshFkViolations = 0
                try conn.forEachRow("PRAGMA foreign_key_check;", cacheable: false) { _ in freshFkViolations += 1 }
                var approxBytes: [String: Int64] = [:]
                do {
                    try conn.forEachRow(
                        """
                        SELECT m.tbl_name, SUM(d.pgsize)
                        FROM dbstat d
                        JOIN sqlite_master m ON m.name = d.name AND m.type IN ('table', 'index')
                        WHERE m.tbl_name NOT LIKE 'sqlite_%'
                        GROUP BY m.tbl_name;
                        """,
                        cacheable: false
                    ) { approxBytes[$0.str(0)] = $0.i64(1) }
                } catch {
                    let lowerDesc = error.localizedDescription.lowercased()
                    if lowerDesc.contains("no such table: dbstat") || lowerDesc.contains("no such module: dbstat") {
                        ObsLog.database.info("SQLite dbstat virtual table unavailable; skipping per-table byte size breakdown.")
                    } else {
                        recordNonFatalDatabaseError(
                            code: "db_health_dbstat_failed",
                            context: "Database health dbstat query failed",
                            error: error
                        )
                    }
                }
                let tableNames = try conn.queryRows("SELECT name FROM sqlite_master WHERE type = 'table' AND name NOT LIKE 'sqlite_%' ORDER BY name ASC;", cacheable: false) { $0.str(0) }
                let freshTableStats = try tableNames.map { name -> DatabaseHealthTableStat in
                    let escaped = name.replacingOccurrences(of: "\"", with: "\"\"")
                    let count = try conn.queryInt64("SELECT COUNT(*) FROM \"\(escaped)\";", cacheable: false) ?? 0
                    return DatabaseHealthTableStat(name: name, row_count: count, approx_bytes: approxBytes[name])
                }
                var freshRawByStatus: [String: Int] = [:]
                if tableNames.contains("raw_captures") {
                    try conn.forEachRow("SELECT status, COUNT(*) FROM raw_captures GROUP BY status;", cacheable: false) { freshRawByStatus[$0.str(0)] = $0.i(1) }
                }

                quickCheckOK = freshQuickCheckOK
                quickCheckMsgs = freshQuickCheckMsgs
                fkViolations = freshFkViolations
                tableStats = freshTableStats
                rawByStatus = freshRawByStatus

                if preRead.canCache, !refreshExternalDataVersionIfNeeded() {
                    let entry = CachedDeepDatabaseHealth(
                        mutationEpoch: preRead.epochs.mutationEpoch,
                        externalChangeEpoch: preRead.epochs.externalChangeEpoch,
                        observabilityWriteEpoch: preRead.epochs.observabilityWriteEpoch,
                        cachedAtUptimeNs: RuntimePerfSampler.monotonicUptimeNanoseconds(),
                        quickCheckOK: freshQuickCheckOK,
                        quickCheckMessages: freshQuickCheckMsgs,
                        foreignKeyViolations: freshFkViolations,
                        tables: freshTableStats,
                        rawCapturesByStatus: freshRawByStatus
                    )
                    cacheLock.withLock {
                        guard inFlightWrites == 0,
                              inFlightObservabilityWrites == 0,
                              mutationEpoch == preRead.epochs.mutationEpoch,
                              externalChangeEpoch == preRead.epochs.externalChangeEpoch,
                              observabilityWriteEpoch == preRead.epochs.observabilityWriteEpoch
                        else { return }
                        cachedDeepDatabaseHealth = entry
                    }
                }
            }
        }

        return DatabaseHealthReport(
            database_path: databasePath, is_read_only: isReadOnly, journal_mode: journalMode,
            user_version: userVersion, schema_version: schemaVersion, page_size: pageSize,
            page_count: pageCount, freelist_count: freelistCount, db_file_bytes: dbBytes,
            wal_file_bytes: walBytes, shm_file_bytes: shmBytes, quick_check_ok: quickCheckOK,
            quick_check_messages: quickCheckMsgs, foreign_key_violations: fkViolations,
            tables: tableStats, raw_captures_by_status: rawByStatus,
            db_busy_retries: rt.busy_retry_count, slow_query_count: rt.slow_query_count
        )
    }

    private static func statFileBytes(atPath path: String) -> Int64 {
        var st = Darwin.stat()
        return stat(path, &st) == 0 ? Int64(st.st_size) : 0
    }

    private struct PairKey<A: Hashable, B: Hashable>: Hashable {
        let a: A
        let b: B
    }

    private static func percentile(_ sorted: [Double], p: Double) -> Double {
        guard !sorted.isEmpty else { return 0 }
        return sorted.count == 1 ? sorted[0] : sorted[max(0, min(sorted.count - 1, Int(ceil(Double(sorted.count) * p)) - 1))]
    }

    private static func roundScale(_ v: Double, scale: Double = 1000) -> Double { (v * scale).rounded() / scale }
}
