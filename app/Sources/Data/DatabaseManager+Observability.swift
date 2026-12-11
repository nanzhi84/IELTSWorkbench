import Darwin
import Foundation
import SQLite3

public struct ObsCaptureAuditReport: Codable, Hashable, Sendable {
    public let total_runs_scanned: Int
    public let issue_count: Int
    public let parse_error_count: Int
    public let media_failed_count: Int
    public let incomplete_count: Int
    public let anomalous_count: Int
    public let regression_count: Int
    public let outcome_counts: [String: Int]
    public let issues: [ObsCaptureRunRecord]
}

public struct ObsEntityCount: Codable, Hashable, Sendable {
    public let entity_type: String
    public let entity_id: String
    public let count: Int
    public let total_duration_ms: Int64
}

public struct ObsSessionSummary: Codable, Hashable, Sendable {
    public let session_id: String
    public let first_ts: String
    public let last_ts: String
    public let event_count: Int
}

public struct ObsUIEventsSummary: Codable, Hashable, Sendable {
    public let total_events: Int
    public let session_count: Int
    public let by_event_type: [String: Int]
    public let top_tests: [ObsEntityCount]
    public let top_questions: [ObsEntityCount]
    public let top_clips: [ObsEntityCount]
    public let recent_sessions: [ObsSessionSummary]
}

public struct ObsAudioLogPartStat: Codable, Hashable, Sendable {
    public let log_id: Int64
    public let part_index: Int
    public let span_count: Int
    public let total_played_sec: Double
    public let avg_playback_rate: Double
    public let triggers: [String: Int]
}

public struct ObsTranscriptBlockHeat: Codable, Hashable, Sendable {
    public let log_id: Int64
    public let part_index: Int
    public let hit_count: Int
    public let block_id: String
    public let label: String
    public let text_preview: String
    public let start_sec: Double
    public let end_sec: Double
    public let total_overlap_sec: Double
}

public struct ObsAudioPlaySummary: Codable, Hashable, Sendable {
    public let total_spans: Int
    public let total_played_sec: Double
    public let per_log_part: [ObsAudioLogPartStat]
    public let transcript_block_heat: [ObsTranscriptBlockHeat]
}

public struct ObsCaptureRunsSummary: Codable, Hashable, Sendable {
    public let total_runs: Int
    public let success_count: Int
    public let skipped_duplicate_count: Int
    public let failure_count: Int
    public let cancelled_count: Int
    public let user_dismissed_count: Int
    public let snapshot_fallback_count: Int
    public let dom_fallback_count: Int
    public let attempt_group_count: Int
    public let overall_success_rate: Double
    public let effective_success_rate: Double
    public let avg_parse_ms: Double
    public let p50_parse_ms: Double
    public let p95_parse_ms: Double
    public let avg_media_ms: Double
    public let p50_media_ms: Double
    public let p95_media_ms: Double
    public let avg_db_ms: Double
    public let p50_db_ms: Double
    public let p95_db_ms: Double
    public let by_outcome: [String: Int]
}

public struct ObsReviewDrillSkillStat: Codable, Hashable, Sendable {
    public let skill: String
    public let attempt_count: Int
    public let passed_count: Int
    public let failed_count: Int
    public let submitted_count: Int
    public let pass_rate: Double
}

public struct ObsReviewDrillsSummary: Codable, Hashable, Sendable {
    public let session_total: Int
    public let session_passed_count: Int
    public let session_submitted_count: Int
    public let session_abandoned_count: Int
    public let session_by_outcome: [String: Int]
    public let attempt_total: Int
    public let attempt_passed_count: Int
    public let attempt_failed_count: Int
    public let attempt_submitted_count: Int
    public let attempt_pass_rate: Double
    public let attempt_by_skill: [ObsReviewDrillSkillStat]
    public let attempt_fail_reasons: [String: Int]
    public let recording_total: Int
    public let recording_success_count: Int
    public let recording_failed_count: Int
    public let recording_mic_denied_count: Int
    public let recording_too_short_count: Int
    public let recording_by_outcome: [String: Int]
    public let sync_count: Int
    public let grade_batch_count: Int
    public let grade_passed_count: Int
    public let grade_retry_count: Int
}

public struct ObsSummaryReport: Codable, Hashable, Sendable {
    public let ui_events: ObsUIEventsSummary
    public let audio_play_spans: ObsAudioPlaySummary
    public let capture_runs: ObsCaptureRunsSummary
    public let review_drills_summary: ObsReviewDrillsSummary?

    public var reviewDrillsSummary: ObsReviewDrillsSummary? { review_drills_summary }

    public init(
        ui_events: ObsUIEventsSummary,
        audio_play_spans: ObsAudioPlaySummary,
        capture_runs: ObsCaptureRunsSummary,
        review_drills_summary: ObsReviewDrillsSummary? = nil
    ) {
        self.ui_events = ui_events
        self.audio_play_spans = audio_play_spans
        self.capture_runs = capture_runs
        self.review_drills_summary = review_drills_summary
    }
}

public struct ObsPerfMetricAggregate: Codable, Hashable, Sendable {
    public let sample_kind: String
    public let metric_name: String
    public let unit: String
    public let latest_ts: String
    public let count: Int
    public let min: Double
    public let max: Double
    public let avg: Double
    public let p50: Double
    public let p95: Double
    public let latest: Double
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

extension DatabaseManager {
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
    public func insertObservabilityBatch(_ batch: ObsBatch) throws -> Int {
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
                    INSERT INTO obs_ui_events (session_id, ts, event_type, entity_type, entity_id, duration_ms, meta_json)
                    VALUES (?, ?, ?, ?, ?, ?, ?);
                    """
                ) {
                    bindParams(
                        $0, $1.sessionId, $1.ts, $1.eventType, $1.entityType,
                        $1.entityId, $1.durationMs.map(Int64.init),
                        ObsCompactJSON.normalizeUIEventMetaJSON($1.metaJSON, eventType: $1.eventType)
                    )
                }

                try writeBatch(
                    batch.audioSpans.filter(\.isPersistable),
                    sql: """
                    INSERT INTO obs_audio_play_spans
                        (session_id, ts, log_id, part_index, start_sec, end_sec, playback_rate, trigger)
                    VALUES (?, ?, ?, ?, ?, ?, ?, ?);
                    """
                ) {
                    bindParams(
                        $0, $1.sessionId, $1.ts, $1.logId, $1.partIndex,
                        $1.startSec, $1.endSec, $1.playbackRate, $1.trigger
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
                    let cleanURL = ObsSanitizer.sanitizeURL(r.sourceUrl)
                    let cleanDetail = ObsSanitizer.sanitizeOptionalText(r.errorDetail, maxLength: 512)
                    bindParams(
                        stmt, r.runId, r.sessionId, r.ts, cleanURL, r.pageKind, r.captureFingerprint,
                        r.outcome, r.parseMs.isFinite ? r.parseMs : 0, r.mediaMs.isFinite ? r.mediaMs : 0,
                        r.dbMs.isFinite ? r.dbMs : 0, r.payloadBytes, r.errorCode, cleanDetail,
                        r.rawCaptureId, r.qualityJSON, r.anomaliesJSON, r.richnessBefore, r.richnessAfter,
                        ObsCompactJSON.normalizeOptionalMetaJSON(r.metaJSON),
                        r.savedLogID, r.targetTable, r.attemptGroupID, r.parseSource
                    )
                }

                try writeBatch(
                    batch.perfSamples.filter(\.value.isFinite),
                    sql: """
                    INSERT INTO obs_perf_samples (session_id, ts, sample_kind, metric_name, value, unit, meta_json)
                    VALUES (?, ?, ?, ?, ?, ?, ?);
                    """
                ) {
                    bindParams(
                        $0, $1.sessionId, $1.ts, $1.sampleKind, $1.metricName,
                        $1.value, $1.unit, ObsCompactJSON.normalizeOptionalMetaJSON($1.metaJSON)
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
            guard try conn.exists(
                "SELECT 1 FROM sqlite_master WHERE type = 'table' AND name = 'obs_sessions' LIMIT 1;", cacheable: false
            ) else { return [] }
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

    public func fetchLatestCaptureRichnessScore(
        forFingerprint fingerprint: String, fallbackDraft draft: CaptureDraft? = nil
    ) throws -> Int? {
        guard let trimmed = DataDomainUtil.nonEmpty(fingerprint) else { return nil }
        if let persisted = try fetchPersistedCaptureRichness(forFingerprint: trimmed, fallbackDraft: draft) {
            return persisted.detailScore
        }
        let sql = """
        SELECT richness_after FROM obs_capture_runs
        WHERE capture_fingerprint = ? AND richness_after IS NOT NULL ORDER BY ts DESC, id DESC LIMIT 1;
        """
        return try performRead { conn in try conn.queryOne(sql, trimmed) { $0.optInt(0) } ?? nil }
    }

    public func pruneOldCleanRawCaptures(olderThanDays: Int = 14, keepLatestClean: Int = 20) throws -> RawCapturePruneResult {
        let clampedDays = max(0, olderThanDays)
        let clampedKeep = max(0, keepLatestClean)
        let tombstone = Self.prunedRawPayloadTombstone
        let tombstoneBytes = tombstone.utf8.count

        return try performRawCaptureRetentionWrite { conn in
            try inTransaction(on: conn) {
                var protectedIds = Set<Int64>()
                let protectedSQL = """
                SELECT DISTINCT raw_capture_id FROM obs_capture_runs WHERE raw_capture_id IS NOT NULL AND \(Self.obsIssuePredicateSQL);
                """
                try conn.forEachRow(protectedSQL) { protectedIds.insert($0.i64(0)) }

                let isOldExpr = clampedDays > 0
                    ? "CASE WHEN datetime(created_at) < datetime('now', 'localtime', ?) THEN 1 ELSE 0 END" : "1"
                let scanSQL = """
                SELECT id, status, LENGTH(CAST(payload_json AS BLOB)),
                       CASE WHEN payload_json = ? THEN 1 ELSE 0 END, \(isOldExpr)
                FROM raw_captures ORDER BY created_at DESC, id DESC;
                """
                var toPrune: [(id: Int64, bytes: Int)] = []
                var preserved = 0
                var keptClean = 0
                var cleanSeen = 0
                try conn.forEachRow(scanSQL, tombstone, optBind(clampedDays > 0 ? "-\(clampedDays) days" : nil)) { r in
                    let id = r.i64(0)
                    let status = r.str(1)
                    if status == "failed" || protectedIds.contains(id) {
                        preserved += 1
                    } else if status == "parsed" {
                        cleanSeen += 1
                        if cleanSeen <= clampedKeep { keptClean += 1 }
                        else if r.bool(4) && !r.bool(3) { toPrune.append((id, r.i(2))) }
                    }
                }

                var reclaimed = 0
                if !toPrune.isEmpty {
                    try conn.execBatch("UPDATE raw_captures SET payload_json = ? WHERE id = ?;", items: toPrune) { stmt, item in
                        bindParams(stmt, tombstone, item.id)
                        reclaimed += max(0, item.bytes - tombstoneBytes)
                    }
                }
                return (RawCapturePruneResult(
                    pruned_count: toPrune.count, reclaimed_bytes: reclaimed,
                    preserved_anomalous_count: preserved, kept_latest_clean_count: keptClean
                ), !toPrune.isEmpty)
            }
        }
    }

    public func pruneObservabilityTables(
        uiRetentionDays: Int = 90,
        perfRetentionDays: Int = 90,
        audioRetentionDays: Int = 180,
        captureRetentionDays: Int = 180,
        maxUIEventsRows: Int = 200_000,
        maxPerfSamplesRows: Int = 200_000,
        maxAudioSpansRows: Int = 100_000,
        maxCaptureRunsRows: Int = 50_000,
        now: Date = Date()
    ) throws -> ObsPruneResult {
        func cutoffISO(days: Int) -> String {
            ObsTimestamp.formatISO8601(now.addingTimeInterval(-Double(max(0, days)) * 86_400.0))
        }
        let uiCutoff = cutoffISO(days: uiRetentionDays)
        let perfCutoff = cutoffISO(days: perfRetentionDays)
        let audioCutoff = cutoffISO(days: audioRetentionDays)
        let captureCleanCutoff = cutoffISO(days: captureRetentionDays)
        let captureAnomalousCutoff = cutoffISO(days: max(captureRetentionDays * 2, captureRetentionDays > 0 ? 365 : 0))

        return try performObservabilityWrite { conn in
            try inTransaction(on: conn) {
                func pruneSimpleTable(_ table: String, cutoffTS: String, maxRows: Int) throws -> Int {
                    var deleted = 0
                    try conn.exec("DELETE FROM \(table) WHERE ts < ?;", cutoffTS, cacheable: false)
                    deleted += Int(sqlite3_changes(conn.handle))
                    let cap = max(0, maxRows)
                    let total = Int(try conn.queryInt64("SELECT COUNT(*) FROM \(table);", cacheable: false) ?? 0)
                    if total > cap {
                        let excess = total - cap
                        try conn.exec(
                            "DELETE FROM \(table) WHERE id IN (SELECT id FROM \(table) ORDER BY ts ASC, id ASC LIMIT ?);",
                            excess, cacheable: false
                        )
                        deleted += Int(sqlite3_changes(conn.handle))
                    }
                    return deleted
                }

                let uiDeleted = try pruneSimpleTable("obs_ui_events", cutoffTS: uiCutoff, maxRows: maxUIEventsRows)
                let perfDeleted = try pruneSimpleTable("obs_perf_samples", cutoffTS: perfCutoff, maxRows: maxPerfSamplesRows)
                let audioDeleted = try pruneSimpleTable("obs_audio_play_spans", cutoffTS: audioCutoff, maxRows: maxAudioSpansRows)

                var captureDeleted = 0
                let cleanCondition = """
                outcome IN ('saved', 'skipped_duplicate')
                AND (error_code IS NULL OR TRIM(error_code) = '')
                AND NOT \(Self.obsAnomalousPredicateSQL)
                AND NOT \(Self.obsRegressionPredicateSQL)
                """
                try conn.exec(
                    "DELETE FROM obs_capture_runs WHERE ts < ? AND \(cleanCondition);",
                    captureCleanCutoff, cacheable: false
                )
                captureDeleted += Int(sqlite3_changes(conn.handle))

                if captureRetentionDays > 0 {
                    try conn.exec(
                        "DELETE FROM obs_capture_runs WHERE ts < ? AND NOT (\(cleanCondition));",
                        captureAnomalousCutoff, cacheable: false
                    )
                    captureDeleted += Int(sqlite3_changes(conn.handle))
                }

                let capRuns = max(0, maxCaptureRunsRows)
                let totalRuns = Int(try conn.queryInt64("SELECT COUNT(*) FROM obs_capture_runs;", cacheable: false) ?? 0)
                if totalRuns > capRuns {
                    let excess = totalRuns - capRuns
                    try conn.exec(
                        """
                        DELETE FROM obs_capture_runs WHERE id IN (
                            SELECT id FROM obs_capture_runs
                            ORDER BY CASE WHEN \(cleanCondition) THEN 0 ELSE 1 END ASC, ts ASC, id ASC
                            LIMIT ?
                        );
                        """,
                        excess, cacheable: false
                    )
                    captureDeleted += Int(sqlite3_changes(conn.handle))
                }

                let total = uiDeleted + perfDeleted + audioDeleted + captureDeleted
                return ObsPruneResult(
                    ui_events_deleted: uiDeleted,
                    perf_samples_deleted: perfDeleted,
                    audio_spans_deleted: audioDeleted,
                    capture_runs_deleted: captureDeleted,
                    total_deleted: total
                )
            }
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

    private func hasV81CaptureRunColumnsUnlocked(on conn: SQLiteConnection) -> Bool {
        var cols = Set<String>()
        _ = try? conn.forEachRow("PRAGMA table_info(obs_capture_runs);", cacheable: false) { cols.insert($0.str(1)) }
        return cols.contains("saved_log_id") && cols.contains("target_table")
            && cols.contains("attempt_group_id") && cols.contains("parse_source")
    }

    private static func captureRunSelectColumnsSQL(hasV81: Bool) -> String {
        let tail = hasV81
            ? "saved_log_id, target_table, attempt_group_id, parse_source"
            : "NULL, NULL, NULL, NULL"
        return """
        id, run_id, session_id, ts, source_url, page_kind, capture_fingerprint, outcome,
        parse_ms, media_ms, db_ms, payload_bytes, error_code, error_detail, raw_capture_id,
        quality_json, anomalies_json, richness_before, richness_after, meta_json, \(tail)
        """
    }

    private static func decodeLegacyCaptureMeta(_ raw: String?) -> [String: Any]? {
        guard let text = DataDomainUtil.nonEmpty(raw),
              let data = text.data(using: .utf8),
              let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              !obj.isEmpty
        else { return nil }
        return obj
    }

    private static func legacyMetaString(_ meta: [String: Any]?, key: String) -> String? {
        guard let val = meta?[key] else { return nil }
        if let s = val as? String { return DataDomainUtil.nonEmpty(s) }
        if let n = val as? NSNumber { return DataDomainUtil.nonEmpty(n.stringValue) }
        return nil
    }

    private static func legacyMetaInt64(_ meta: [String: Any]?, key: String) -> Int64? {
        guard let val = meta?[key] else { return nil }
        if let n = val as? NSNumber { return n.int64Value }
        if let s = val as? String { return Int64(DataDomainUtil.trimWS(s)) }
        return nil
    }

    private static func readCaptureRunRow(_ r: SQLiteRow) -> ObsCaptureRunRecord {
        let metaJSON = r.optStr(19)
        var savedLogID = r.optI64(20)
        var targetTable = DataDomainUtil.nonEmpty(r.optStr(21))
        var attemptGroupID = DataDomainUtil.nonEmpty(r.optStr(22))
        var parseSource = DataDomainUtil.nonEmpty(r.optStr(23))
        if (savedLogID == nil || targetTable == nil || attemptGroupID == nil || parseSource == nil),
           let legacyMeta = decodeLegacyCaptureMeta(metaJSON)
        {
            if savedLogID == nil { savedLogID = legacyMetaInt64(legacyMeta, key: "saved_log_id") }
            if targetTable == nil { targetTable = legacyMetaString(legacyMeta, key: "target_table") }
            if attemptGroupID == nil { attemptGroupID = legacyMetaString(legacyMeta, key: "attempt_group_id") }
            if parseSource == nil { parseSource = legacyMetaString(legacyMeta, key: "parse_source") }
        }
        return ObsCaptureRunRecord(
            id: r.i64(0), run_id: r.str(1), session_id: r.str(2), ts: r.str(3), source_url: r.str(4),
            page_kind: r.str(5), capture_fingerprint: r.optStr(6), outcome: r.str(7),
            parse_ms: r.dbl(8), media_ms: r.dbl(9), db_ms: r.dbl(10), payload_bytes: r.i(11),
            error_code: r.optStr(12), error_detail: r.optStr(13), raw_capture_id: r.optI64(14),
            quality_json: r.optStr(15), anomalies_json: r.optStr(16),
            richness_before: r.optInt(17), richness_after: r.optInt(18), meta_json: metaJSON,
            saved_log_id: savedLogID, target_table: targetTable,
            attempt_group_id: attemptGroupID, parse_source: parseSource
        )
    }

    public func fetchCaptureAuditReport(
        limit: Int = 100, sinceTS: String? = nil, untilTS: String? = nil, sessionID: String? = nil
    ) throws -> ObsCaptureAuditReport {
        let clampedLimit = max(1, min(limit, 5000))
        let filters: [(String, String)] = [
            DataDomainUtil.nonEmpty(sinceTS).map { ("ts >= ?", $0) },
            DataDomainUtil.nonEmpty(untilTS).map { ("ts <= ?", $0) },
            DataDomainUtil.nonEmpty(sessionID).map { ("session_id = ?", $0) },
        ].compactMap { $0 }
        let baseWhere = filters.isEmpty ? "" : "WHERE " + filters.map(\.0).joined(separator: " AND ")
        let issueWhere = filters.isEmpty
            ? "WHERE \(Self.obsIssuePredicateSQL)"
            : "WHERE \(filters.map(\.0).joined(separator: " AND ")) AND \(Self.obsIssuePredicateSQL)"
        let filterVals = filters.map(\.1)

        return try performRead { conn in
            let hasV81 = hasV81CaptureRunColumnsUnlocked(on: conn)
            let statsSQL = """
            SELECT outcome,
                   COUNT(*),
                   SUM(CASE WHEN \(Self.obsAnomalousPredicateSQL) THEN 1 ELSE 0 END),
                   SUM(CASE WHEN \(Self.obsRegressionPredicateSQL) THEN 1 ELSE 0 END),
                   SUM(CASE WHEN \(Self.obsIssuePredicateSQL) THEN 1 ELSE 0 END)
            FROM obs_capture_runs \(baseWhere)
            GROUP BY outcome;
            """
            var totalScanned = 0
            var totalIssues = 0
            var anomalous = 0
            var regressions = 0
            var counts: [String: Int] = [:]
            try conn.forEachRow(statsSQL, filterVals, cacheable: false) { r in
                let outcome = r.str(0)
                let cnt = r.i(1)
                counts[outcome] = cnt
                totalScanned += cnt
                anomalous += r.i(2)
                regressions += r.i(3)
                totalIssues += r.i(4)
            }

            let issuesSQL = """
            SELECT \(Self.captureRunSelectColumnsSQL(hasV81: hasV81))
            FROM obs_capture_runs \(issueWhere)
            ORDER BY ts DESC, id DESC LIMIT ?;
            """
            let issues = try conn.queryRows(issuesSQL, filterVals, clampedLimit, cacheable: false, map: Self.readCaptureRunRow)
            return ObsCaptureAuditReport(
                total_runs_scanned: totalScanned, issue_count: totalIssues,
                parse_error_count: counts[ObsCaptureOutcome.parseError.rawValue, default: 0],
                media_failed_count: counts[ObsCaptureOutcome.mediaFailed.rawValue, default: 0],
                incomplete_count: counts[ObsCaptureOutcome.incomplete.rawValue, default: 0],
                anomalous_count: anomalous, regression_count: regressions, outcome_counts: counts, issues: issues
            )
        }
    }

    public func fetchObservabilitySummary(
        sinceTS: String? = nil, untilTS: String? = nil, sessionID: String? = nil, topLimit: Int = 10
    ) throws -> ObsSummaryReport {
        let clampedTop = max(1, min(topLimit, 200))
        let filters: [(String, String)] = [
            DataDomainUtil.nonEmpty(sinceTS).map { ("ts >= ?", $0) },
            DataDomainUtil.nonEmpty(untilTS).map { ("ts <= ?", $0) },
            DataDomainUtil.nonEmpty(sessionID).map { ("session_id = ?", $0) },
        ].compactMap { $0 }
        let whereClause = filters.isEmpty ? "" : "WHERE " + filters.map(\.0).joined(separator: " AND ")
        let andPrefix = filters.isEmpty ? "WHERE " : "WHERE " + filters.map(\.0).joined(separator: " AND ") + " AND "
        let filterVals = filters.map(\.1)

        return try performRead { conn in
            // 1. UI Events (SQL GROUP BY pushdown)
            var totalUI = 0
            var byEventType: [String: Int] = [:]
            try conn.forEachRow(
                "SELECT event_type, COUNT(*) FROM obs_ui_events \(whereClause) GROUP BY event_type;",
                filterVals, cacheable: false
            ) { r in
                let cnt = r.i(1)
                byEventType[r.str(0)] = cnt
                totalUI += cnt
            }

            let sessionCount = Int(try conn.queryInt64(
                "SELECT COUNT(DISTINCT session_id) FROM obs_ui_events \(whereClause);",
                filterVals, cacheable: false
            ) ?? 0)

            let recentSessions = try conn.queryRows(
                """
                SELECT session_id, MIN(ts), MAX(ts), COUNT(*)
                FROM obs_ui_events \(whereClause)
                GROUP BY session_id
                ORDER BY MAX(ts) DESC, session_id ASC
                LIMIT ?;
                """,
                filterVals, clampedTop, cacheable: false
            ) { r in
                ObsSessionSummary(session_id: r.str(0), first_ts: r.str(1), last_ts: r.str(2), event_count: r.i(3))
            }

            let topTests = try conn.queryRows(
                """
                SELECT entity_id,
                       COALESCE(NULLIF(MIN(NULLIF(entity_type, '')), ''), 'test') AS resolved_type,
                       SUM(CASE WHEN event_type = 'test_open' THEN 1 ELSE 0 END) AS open_cnt,
                       COUNT(*) AS fallback_cnt,
                       SUM(CASE WHEN duration_ms > 0 THEN duration_ms ELSE 0 END) AS total_dur
                FROM obs_ui_events
                \(andPrefix)event_type IN ('test_open', 'test_leave')
                  AND entity_id IS NOT NULL AND entity_id != ''
                GROUP BY entity_id
                ORDER BY (CASE WHEN open_cnt > 0 THEN open_cnt ELSE fallback_cnt END) DESC, total_dur DESC, entity_id ASC
                LIMIT ?;
                """,
                filterVals, clampedTop, cacheable: false
            ) { r in
                let openCnt = r.i(2)
                return ObsEntityCount(
                    entity_type: r.str(1), entity_id: r.str(0),
                    count: openCnt > 0 ? openCnt : r.i(3), total_duration_ms: r.i64(4)
                )
            }

            let topQuestions = try conn.queryRows(
                """
                SELECT entity_id,
                       COALESCE(NULLIF(MIN(NULLIF(entity_type, '')), ''), 'question') AS resolved_type,
                       COUNT(*) AS cnt,
                       SUM(CASE WHEN duration_ms > 0 THEN duration_ms ELSE 0 END) AS total_dur
                FROM obs_ui_events
                \(andPrefix)event_type = 'question_click'
                  AND entity_id IS NOT NULL AND entity_id != ''
                GROUP BY entity_id
                ORDER BY cnt DESC, total_dur DESC, entity_id ASC
                LIMIT ?;
                """,
                filterVals, clampedTop, cacheable: false
            ) { r in
                ObsEntityCount(entity_type: r.str(1), entity_id: r.str(0), count: r.i(2), total_duration_ms: r.i64(3))
            }

            let topClips = try conn.queryRows(
                """
                SELECT entity_id,
                       COALESCE(NULLIF(MIN(NULLIF(entity_type, '')), ''), 'clip') AS resolved_type,
                       COUNT(*) AS cnt,
                       SUM(CASE WHEN duration_ms > 0 THEN duration_ms ELSE 0 END) AS total_dur
                FROM obs_ui_events
                \(andPrefix)event_type IN ('clip_open', 'clip_recall')
                  AND entity_id IS NOT NULL AND entity_id != ''
                GROUP BY entity_id
                ORDER BY cnt DESC, total_dur DESC, entity_id ASC
                LIMIT ?;
                """,
                filterVals, clampedTop, cacheable: false
            ) { r in
                ObsEntityCount(entity_type: r.str(1), entity_id: r.str(0), count: r.i(2), total_duration_ms: r.i64(3))
            }

            // 2. Audio Play Spans (SQL GROUP BY + batched WHERE log_id IN (...) eliminating N+1)
            var totalSpans = 0
            var totalPlayed = 0.0
            var triggersByLogPart: [PairKey<Int64, Int>: [String: Int]] = [:]
            try conn.forEachRow(
                """
                SELECT log_id, part_index, trigger, COUNT(*)
                FROM obs_audio_play_spans \(whereClause)
                GROUP BY log_id, part_index, trigger;
                """,
                filterVals, cacheable: false
            ) { r in
                let key = PairKey(a: r.i64(0), b: r.i(1))
                triggersByLogPart[key, default: [:]][r.str(2)] = r.i(3)
            }

            var logIds = Set<Int64>()
            let perLogPart: [ObsAudioLogPartStat] = try conn.queryRows(
                """
                SELECT log_id, part_index, COUNT(*),
                       SUM(CASE WHEN end_sec > start_sec THEN (end_sec - start_sec) ELSE 0.0 END),
                       AVG(playback_rate)
                FROM obs_audio_play_spans \(whereClause)
                GROUP BY log_id, part_index
                ORDER BY COUNT(*) DESC,
                         SUM(CASE WHEN end_sec > start_sec THEN (end_sec - start_sec) ELSE 0.0 END) DESC,
                         log_id ASC, part_index ASC;
                """,
                filterVals, cacheable: false
            ) { r in
                let logId = r.i64(0)
                let part = r.i(1)
                let cnt = r.i(2)
                let played = r.dbl(3)
                let avgRate = r.dbl(4)
                totalSpans += cnt
                totalPlayed += played
                logIds.insert(logId)
                return ObsAudioLogPartStat(
                    log_id: logId, part_index: part, span_count: cnt,
                    total_played_sec: Self.roundScale(played),
                    avg_playback_rate: Self.roundScale(cnt > 0 ? avgRate : 1.0),
                    triggers: triggersByLogPart[PairKey(a: logId, b: part)] ?? [:]
                )
            }

            var blockHeats: [ObsTranscriptBlockHeat] = []
            if !logIds.isEmpty {
                var blocksByLogPart: [PairKey<Int64, Int>: [ContentBlock]] = [:]
                let sortedIds = logIds.sorted()
                var offset = 0
                while offset < sortedIds.count {
                    let chunk = Array(sortedIds[offset..<min(offset + 500, sortedIds.count)])
                    offset += chunk.count
                    let placeholders = Array(repeating: "?", count: chunk.count).joined(separator: ", ")
                    let matSQL = """
                    SELECT log_id, part, content_blocks_json
                    FROM practice_materials
                    WHERE log_id IN (\(placeholders))
                      AND content_blocks_json IS NOT NULL AND content_blocks_json NOT IN ('', '[]');
                    """
                    try conn.forEachRow(matSQL, chunk, cacheable: false) { r in
                        let decoded = PracticeMaterial.decodeContentBlocks(from: r.str(2))
                        if !decoded.isEmpty {
                            blocksByLogPart[PairKey(a: r.i64(0), b: r.i(1))] = decoded
                        }
                    }
                }
                if !blocksByLogPart.isEmpty {
                    var rangesByLogPart: [PairKey<Int64, Int>: [(Double, Double)]] = [:]
                    try conn.forEachRow(
                        "SELECT log_id, part_index, start_sec, end_sec FROM obs_audio_play_spans \(whereClause);",
                        filterVals, cacheable: false
                    ) { r in
                        let key = PairKey(a: r.i64(0), b: r.i(1))
                        guard blocksByLogPart[key] != nil else { return }
                        rangesByLogPart[key, default: []].append((r.dbl(2), r.dbl(3)))
                    }
                    for (key, ranges) in rangesByLogPart {
                        guard let blocks = blocksByLogPart[key] else { continue }
                        for block in blocks {
                            guard let bStart = block.startSec, let bEnd = block.endSec, bEnd > bStart else { continue }
                            let overlaps = ranges.map { min($0.1, bEnd) - max($0.0, bStart) }.filter { $0 > 0 }
                            guard !overlaps.isEmpty else { continue }
                            let t = block.text.trimmed
                            blockHeats.append(ObsTranscriptBlockHeat(
                                log_id: key.a, part_index: key.b, hit_count: overlaps.count, block_id: block.id, label: block.label,
                                text_preview: t.count > 120 ? String(t.prefix(120)) + "..." : t,
                                start_sec: bStart, end_sec: bEnd, total_overlap_sec: Self.roundScale(overlaps.reduce(0, +))
                            ))
                        }
                    }
                }
            }
            let topHeat = Array(blockHeats.sorted {
                ($0.hit_count, $0.total_overlap_sec, $1.log_id, $1.part_index, $1.start_sec)
                    > ($1.hit_count, $1.total_overlap_sec, $0.log_id, $0.part_index, $0.start_sec)
            }.prefix(clampedTop))

            // 3. Capture Runs (dedup by attempt_group_id, split dismissed/fallback, exclude 0ms for avg/p50/p95)
            let hasV81 = hasV81CaptureRunColumnsUnlocked(on: conn)
            let groupCol = hasV81 ? "attempt_group_id" : "NULL"
            let parseSrcCol = hasV81 ? "parse_source" : "NULL"
            let runsSQL = """
            SELECT run_id, outcome, parse_ms, media_ms, db_ms, error_code, anomalies_json, meta_json,
                   \(groupCol), \(parseSrcCol)
            FROM obs_capture_runs \(whereClause);
            """

            var totalRuns = 0
            var byOutcome: [String: Int] = [:]
            var snapshotFallbackCount = 0
            var domFallbackCount = 0
            var parseVals: [Double] = []
            var mediaVals: [Double] = []
            var dbVals: [Double] = []
            var groupStates: [String: (hasSuccess: Bool, hasFailure: Bool)] = [:]

            try conn.forEachRow(runsSQL, filterVals, cacheable: false) { r in
                totalRuns += 1
                let runId = r.str(0)
                let outcomeStr = r.str(1)
                let parseMs = r.dbl(2)
                let mediaMs = r.dbl(3)
                let dbMs = r.dbl(4)
                let errorCode = r.optStr(5) ?? ""
                let anomaliesJSON = r.optStr(6) ?? ""
                let metaJSON = r.optStr(7) ?? ""
                let colGroup = DataDomainUtil.nonEmpty(r.optStr(8))
                let colParseSource = DataDomainUtil.nonEmpty(r.optStr(9))
                let legacyMeta = (colGroup == nil || colParseSource == nil) ? Self.decodeLegacyCaptureMeta(metaJSON) : nil
                let attemptGroup = colGroup ?? Self.legacyMetaString(legacyMeta, key: "attempt_group_id") ?? runId
                let parseSource = colParseSource ?? Self.legacyMetaString(legacyMeta, key: "parse_source")

                byOutcome[outcomeStr, default: 0] += 1
                if errorCode == "snapshot_fallback" || anomaliesJSON.contains("\"snapshot_fallback\"") {
                    snapshotFallbackCount += 1
                }
                if parseSource == "dom_fallback" {
                    domFallbackCount += 1
                }
                if parseMs > 0 && parseMs.isFinite { parseVals.append(parseMs) }
                if mediaMs > 0 && mediaMs.isFinite { mediaVals.append(mediaMs) }
                if dbMs > 0 && dbMs.isFinite { dbVals.append(dbMs) }

                if let parsedOutcome = ObsCaptureOutcome(rawValue: outcomeStr) {
                    var st = groupStates[attemptGroup] ?? (false, false)
                    if parsedOutcome == .saved || parsedOutcome == .upgraded { st.hasSuccess = true }
                    else if parsedOutcome.isFailure { st.hasFailure = true }
                    groupStates[attemptGroup] = st
                }
            }

            func oc(_ o: ObsCaptureOutcome) -> Int { byOutcome[o.rawValue, default: 0] }
            let ok = oc(.saved) + oc(.upgraded)
            let dup = oc(.skippedDuplicate)
            let fail = oc(.incomplete) + oc(.parseError) + oc(.mediaFailed)
            let dismissed = oc(.userDismissed)
            let totalD = Double(totalRuns)

            var effectiveOkGroups = 0
            var effectiveFailGroups = 0
            for (_, st) in groupStates {
                if st.hasSuccess { effectiveOkGroups += 1 }
                else if st.hasFailure { effectiveFailGroups += 1 }
            }
            let effectiveDenom = effectiveOkGroups + effectiveFailGroups

            func timingStats(_ values: [Double]) -> (avg: Double, p50: Double, p95: Double) {
                guard !values.isEmpty else { return (0, 0, 0) }
                let sorted = values.sorted()
                let avg = sorted.reduce(0.0, +) / Double(sorted.count)
                return (
                    Self.roundScale(avg),
                    Self.roundScale(Self.percentile(sorted, p: 0.50)),
                    Self.roundScale(Self.percentile(sorted, p: 0.95))
                )
            }
            let pStat = timingStats(parseVals)
            let mStat = timingStats(mediaVals)
            let dStat = timingStats(dbVals)

            // 4. Review Drills, Audio Recording & AGY Grading Telemetry (only queried when drill/recording UI events exist)
            let reviewDrillsSummary: ObsReviewDrillsSummary?
            let hasDrillTelemetry = (byEventType[ObsUIEventType.drillSession.rawValue, default: 0]
                + byEventType[ObsUIEventType.drillAttempt.rawValue, default: 0]
                + byEventType[ObsUIEventType.audioRecording.rawValue, default: 0]
                + byEventType[Self.legacySpeechRecognitionEventType, default: 0]
                + byEventType[ObsUIEventType.drillSync.rawValue, default: 0]
                + byEventType[ObsUIEventType.drillGrade.rawValue, default: 0]) > 0
            if hasDrillTelemetry {
                reviewDrillsSummary = try Self.fetchReviewDrillsSummaryUnlocked(
                    andPrefix: andPrefix, filterVals: filterVals, on: conn
                )
            } else {
                reviewDrillsSummary = nil
            }

            return ObsSummaryReport(
                ui_events: ObsUIEventsSummary(
                    total_events: totalUI, session_count: sessionCount, by_event_type: byEventType,
                    top_tests: topTests, top_questions: topQuestions,
                    top_clips: topClips, recent_sessions: recentSessions
                ),
                audio_play_spans: ObsAudioPlaySummary(
                    total_spans: totalSpans, total_played_sec: Self.roundScale(totalPlayed),
                    per_log_part: perLogPart, transcript_block_heat: topHeat
                ),
                capture_runs: ObsCaptureRunsSummary(
                    total_runs: totalRuns, success_count: ok, skipped_duplicate_count: dup,
                    failure_count: fail, cancelled_count: oc(.cancelledSuperseded),
                    user_dismissed_count: dismissed, snapshot_fallback_count: snapshotFallbackCount,
                    dom_fallback_count: domFallbackCount, attempt_group_count: groupStates.count,
                    overall_success_rate: totalRuns > 0 ? Self.roundScale(Double(ok + dup) / totalD, scale: 10_000) : 0,
                    effective_success_rate: effectiveDenom > 0
                        ? Self.roundScale(Double(effectiveOkGroups) / Double(effectiveDenom), scale: 10_000) : 0,
                    avg_parse_ms: pStat.avg, p50_parse_ms: pStat.p50, p95_parse_ms: pStat.p95,
                    avg_media_ms: mStat.avg, p50_media_ms: mStat.p50, p95_media_ms: mStat.p95,
                    avg_db_ms: dStat.avg, p50_db_ms: dStat.p50, p95_db_ms: dStat.p95,
                    by_outcome: byOutcome
                ),
                review_drills_summary: reviewDrillsSummary
            )
        }
    }

    private static let legacySpeechRecognitionEventType = "speech_recognition"

    private static func fetchReviewDrillsSummaryUnlocked(
        andPrefix: String, filterVals: [String], on conn: SQLiteConnection
    ) throws -> ObsReviewDrillsSummary {
        var sessionRawRows = 0
        var sessionTerminalTotal = 0
        var sessionPassed = 0
        var sessionSubmitted = 0
        var sessionAbandoned = 0
        var sessionByOutcome: [String: Int] = [:]

        var attemptTotal = 0
        var attemptPassed = 0
        var attemptFailed = 0
        var attemptSubmitted = 0
        var attemptBySkillRaw: [String: (passed: Int, failed: Int, submitted: Int)] = [:]
        var attemptFailReasons: [String: Int] = [:]

        var recordingTotal = 0
        var recordingSuccess = 0
        var recordingFailed = 0
        var recordingMicDenied = 0
        var recordingTooShort = 0
        var recordingByOutcome: [String: Int] = [:]

        var syncCount = 0
        var gradeBatchCount = 0
        var gradePassedCount = 0
        var gradeRetryCount = 0

        func decodeMeta(_ raw: String?) -> [String: Any] {
            guard let text = DataDomainUtil.nonEmpty(raw),
                  let data = text.data(using: .utf8),
                  let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
            else { return [:] }
            return obj
        }

        func metaString(_ meta: [String: Any], keys: [String]) -> String? {
            for key in keys {
                if let s = meta[key] as? String, let nonEmpty = DataDomainUtil.nonEmpty(s) { return nonEmpty }
                if let n = meta[key] as? NSNumber { return n.stringValue }
            }
            return nil
        }

        func metaInt(_ meta: [String: Any], keys: [String]) -> Int? {
            for key in keys {
                if let n = meta[key] as? NSNumber, CFGetTypeID(n) != CFBooleanGetTypeID() { return n.intValue }
                if let s = meta[key] as? String, let v = Int(s.trimmed) { return v }
            }
            return nil
        }

        func metaBool(_ meta: [String: Any], key: String) -> Bool? {
            if let b = meta[key] as? Bool { return b }
            if let n = meta[key] as? NSNumber { return n.intValue != 0 }
            if let s = meta[key] as? String {
                switch s.trimmed.lowercased() {
                case "1", "true", "yes", "passed", "pass": return true
                case "0", "false", "no", "failed", "fail": return false
                default: return nil
                }
            }
            return nil
        }

        let validSkills: Set<String> = ["listening", "reading", "writing", "speaking"]
        let sql = """
        SELECT event_type, entity_type, meta_json
        FROM obs_ui_events
        \(andPrefix)event_type IN (
            'drill_session', 'drill_attempt', 'audio_recording', 'speech_recognition', 'drill_sync', 'drill_grade'
        );
        """
        try conn.forEachRow(sql, filterVals, cacheable: false) { r in
            let eventType = r.str(0)
            let entityType = (r.optStr(1) ?? "").trimmed.lowercased()
            let meta = decodeMeta(r.optStr(2))

            switch eventType {
            case ObsUIEventType.drillSession.rawValue:
                sessionRawRows += 1
                let outcome = (metaString(meta, keys: ["outcome", "status", "action"]) ?? "unknown").lowercased()
                sessionByOutcome[outcome, default: 0] += 1
                switch outcome {
                case "passed", "completed", "cleared":
                    sessionPassed += 1
                    sessionTerminalTotal += 1
                case "submitted", "awaiting_agy_review":
                    sessionSubmitted += 1
                    sessionTerminalTotal += 1
                case "abandoned", "cancelled", "canceled", "exited", "quit":
                    sessionAbandoned += 1
                    sessionTerminalTotal += 1
                case "started":
                    break
                default:
                    sessionTerminalTotal += 1
                }

            case ObsUIEventType.drillAttempt.rawValue:
                attemptTotal += 1
                let explicitPassed = metaBool(meta, key: "passed")
                let outcome = (metaString(meta, keys: ["outcome", "result"]) ?? "").lowercased()
                let isSubmitted = explicitPassed == nil
                    && (outcome == "submitted" || outcome == "awaiting_agy_review")
                let passed: Bool
                if let explicit = explicitPassed {
                    passed = explicit
                } else {
                    passed = (outcome == "passed" || outcome == "pass" || outcome == "correct")
                }
                let rawSkill = (metaString(meta, keys: ["skill"]) ?? "").lowercased()
                let resolvedSkill = validSkills.contains(rawSkill)
                    ? rawSkill : (validSkills.contains(entityType) ? entityType : (rawSkill.isEmpty ? "unknown" : rawSkill))
                var bucket = attemptBySkillRaw[resolvedSkill] ?? (0, 0, 0)
                if isSubmitted {
                    attemptSubmitted += 1
                    bucket.submitted += 1
                } else if passed {
                    attemptPassed += 1
                    bucket.passed += 1
                } else {
                    attemptFailed += 1
                    bucket.failed += 1
                    if let reason = metaString(meta, keys: ["fail_reason", "reason", "error_code"]) {
                        attemptFailReasons[reason, default: 0] += 1
                    }
                }
                attemptBySkillRaw[resolvedSkill] = bucket

            case ObsUIEventType.audioRecording.rawValue, Self.legacySpeechRecognitionEventType:
                recordingTotal += 1
                let outcome = (metaString(meta, keys: ["outcome", "stage", "status", "error_code"]) ?? "unknown").lowercased()
                recordingByOutcome[outcome, default: 0] += 1
                switch outcome {
                case "recorded", "submitted", "success", "ok", "recognized", "finalized":
                    recordingSuccess += 1
                case "mic_denied", "micdenied", "permission_denied", "denied", "restricted", "not_authorized", "unauthorized", "speech_denied":
                    recordingMicDenied += 1
                case "too_short", "tooshort", "no_speech", "empty", "silence", "no_audio", "empty_transcript":
                    recordingTooShort += 1
                case "cancelled", "canceled", "auth_request", "authrequest", "recording_start", "recordingstart":
                    break
                default:
                    recordingFailed += 1
                }

            case ObsUIEventType.drillSync.rawValue:
                syncCount += 1

            case ObsUIEventType.drillGrade.rawValue:
                gradeBatchCount += 1
                if let p = metaInt(meta, keys: ["passed_count", "passed"]) {
                    gradePassedCount += max(0, p)
                } else if metaBool(meta, key: "passed") == true {
                    gradePassedCount += 1
                }
                if let retry = metaInt(meta, keys: ["retry_count", "failed_count", "retry"]) {
                    gradeRetryCount += max(0, retry)
                } else if metaBool(meta, key: "passed") == false {
                    gradeRetryCount += 1
                }

            default:
                break
            }
        }

        let skillOrder: [String: Int] = ["listening": 0, "reading": 1, "writing": 2, "speaking": 3]
        let bySkill = attemptBySkillRaw.map { skill, counts -> ObsReviewDrillSkillStat in
            let total = counts.passed + counts.failed + counts.submitted
            let graded = counts.passed + counts.failed
            return ObsReviewDrillSkillStat(
                skill: skill,
                attempt_count: total,
                passed_count: counts.passed,
                failed_count: counts.failed,
                submitted_count: counts.submitted,
                pass_rate: graded > 0 ? Self.roundScale(Double(counts.passed) / Double(graded), scale: 10_000) : 0
            )
        }.sorted { lhs, rhs in
            let lr = skillOrder[lhs.skill] ?? 99
            let rr = skillOrder[rhs.skill] ?? 99
            return lr != rr ? lr < rr : lhs.skill < rhs.skill
        }

        let attemptGraded = attemptPassed + attemptFailed
        return ObsReviewDrillsSummary(
            session_total: sessionTerminalTotal > 0 ? sessionTerminalTotal : sessionRawRows,
            session_passed_count: sessionPassed,
            session_submitted_count: sessionSubmitted,
            session_abandoned_count: sessionAbandoned,
            session_by_outcome: sessionByOutcome,
            attempt_total: attemptTotal,
            attempt_passed_count: attemptPassed,
            attempt_failed_count: attemptFailed,
            attempt_submitted_count: attemptSubmitted,
            attempt_pass_rate: attemptGraded > 0 ? Self.roundScale(Double(attemptPassed) / Double(attemptGraded), scale: 10_000) : 0,
            attempt_by_skill: bySkill,
            attempt_fail_reasons: attemptFailReasons,
            recording_total: recordingTotal,
            recording_success_count: recordingSuccess,
            recording_failed_count: recordingFailed,
            recording_mic_denied_count: recordingMicDenied,
            recording_too_short_count: recordingTooShort,
            recording_by_outcome: recordingByOutcome,
            sync_count: syncCount,
            grade_batch_count: gradeBatchCount,
            grade_passed_count: gradePassedCount,
            grade_retry_count: gradeRetryCount
        )
    }

    public func fetchPerfReport(
        sinceTS: String? = nil,
        untilTS: String? = nil,
        sessionID: String? = nil,
        sampleKind: String? = nil,
        metricName: String? = nil,
        liveSample: RuntimePerfSnapshot? = nil
    ) throws -> ObsPerfReport {
        let validatedKind: String?
        if let rawKind = DataDomainUtil.nonEmpty(sampleKind) {
            guard let parsed = ObsPerfSampleKind(rawValue: rawKind.lowercased()) else {
                let allowed = ObsPerfSampleKind.allCases.map(\.rawValue).joined(separator: ", ")
                throw DatabaseError.invalidData("Invalid sample_kind '\(rawKind)'. Allowed values: \(allowed).")
            }
            validatedKind = parsed.rawValue
        } else {
            validatedKind = nil
        }

        let filters: [(String, String)] = [
            DataDomainUtil.nonEmpty(sinceTS).map { ("ts >= ?", $0) },
            DataDomainUtil.nonEmpty(untilTS).map { ("ts <= ?", $0) },
            DataDomainUtil.nonEmpty(sessionID).map { ("session_id = ?", $0) },
            validatedKind.map { ("sample_kind = ?", $0) },
            DataDomainUtil.nonEmpty(metricName).map { ("metric_name = ?", $0) },
        ].compactMap { $0 }

        return try performRead { conn in
            let whereClause = filters.isEmpty ? "" : "WHERE " + filters.map(\.0).joined(separator: " AND ")
            let sql = "SELECT sample_kind, metric_name, value, unit, ts FROM obs_perf_samples \(whereClause) ORDER BY ts ASC, id ASC;"

            var totalSamples = 0
            var buckets: [PairKey<String, String>: (unit: String, values: [Double], latest: Double, latestTs: String)] = [:]
            try conn.forEachRow(sql, filters.map(\.1), cacheable: false) { r in
                let val = r.dbl(2)
                let unit = r.str(3)
                let ts = r.str(4)
                totalSamples += 1
                let key = PairKey(a: r.str(0), b: r.str(1))
                var b = buckets[key] ?? (unit, [], val, ts)
                b.values.append(val)
                b.latest = val
                b.latestTs = ts
                if !unit.isEmpty { b.unit = unit }
                buckets[key] = b
            }

            var byCategory: [String: [ObsPerfMetricAggregate]] = [:]
            for (key, b) in buckets {
                let sorted = b.values.sorted()
                let n = sorted.count
                byCategory[key.a, default: []].append(ObsPerfMetricAggregate(
                    sample_kind: key.a, metric_name: key.b, unit: b.unit, latest_ts: b.latestTs, count: n,
                    min: Self.roundScale(sorted.first ?? 0), max: Self.roundScale(sorted.last ?? 0),
                    avg: Self.roundScale(n > 0 ? sorted.reduce(0.0, +) / Double(n) : 0),
                    p50: Self.roundScale(Self.percentile(sorted, p: 0.50)),
                    p95: Self.roundScale(Self.percentile(sorted, p: 0.95)),
                    latest: Self.roundScale(b.latest)
                ))
            }
            for kind in byCategory.keys { byCategory[kind]?.sort { $0.metric_name < $1.metric_name } }
            return ObsPerfReport(total_samples: totalSamples, by_category: byCategory, live_sample: liveSample)
        }
    }

    public func fetchObservabilityEvents(
        since: String? = nil,
        until: String? = nil,
        sessionID: String? = nil,
        eventType: String? = nil,
        limit: Int = 200
    ) throws -> [ObsUIEventRecord] {
        let clampedLimit = max(1, min(limit, 5000))
        let filters: [(String, String)] = [
            DataDomainUtil.nonEmpty(since).map { ("ts >= ?", $0) },
            DataDomainUtil.nonEmpty(until).map { ("ts <= ?", $0) },
            DataDomainUtil.nonEmpty(sessionID).map { ("session_id = ?", $0) },
            DataDomainUtil.nonEmpty(eventType).map { ("event_type = ?", $0) },
        ].compactMap { $0 }
        let whereClause = filters.isEmpty ? "" : "WHERE " + filters.map(\.0).joined(separator: " AND ")

        return try performRead { conn in
            let sql = """
            SELECT id, session_id, ts, event_type, entity_type, entity_id, duration_ms, meta_json
            FROM obs_ui_events \(whereClause)
            ORDER BY ts DESC, id DESC LIMIT ?;
            """
            return try conn.queryRows(sql, filters.map(\.1), clampedLimit, cacheable: false) { r in
                ObsUIEventRecord(
                    id: r.i64(0), session_id: r.str(1), ts: r.str(2), event_type: r.str(3),
                    entity_type: r.optStr(4), entity_id: r.optStr(5), duration_ms: r.optInt(6), meta_json: r.optStr(7)
                )
            }
        }
    }

    public func fetchObservabilityRuns(
        since: String? = nil,
        until: String? = nil,
        sessionID: String? = nil,
        runID: String? = nil,
        outcome: String? = nil,
        attemptGroupID: String? = nil,
        limit: Int = 200
    ) throws -> [ObsCaptureRunRecord] {
        let clampedLimit = max(1, min(limit, 5000))
        return try performRead { conn in
            let hasV81 = hasV81CaptureRunColumnsUnlocked(on: conn)
            if DataDomainUtil.nonEmpty(attemptGroupID) != nil && !hasV81 {
                return []
            }
            var filters: [(String, String)] = [
                DataDomainUtil.nonEmpty(since).map { ("ts >= ?", $0) },
                DataDomainUtil.nonEmpty(until).map { ("ts <= ?", $0) },
                DataDomainUtil.nonEmpty(sessionID).map { ("session_id = ?", $0) },
                DataDomainUtil.nonEmpty(runID).map { ("run_id = ?", $0) },
                DataDomainUtil.nonEmpty(outcome).map { ("outcome = ?", $0) },
            ].compactMap { $0 }
            if hasV81, let gid = DataDomainUtil.nonEmpty(attemptGroupID) {
                filters.append(("attempt_group_id = ?", gid))
            }
            let whereClause = filters.isEmpty ? "" : "WHERE " + filters.map(\.0).joined(separator: " AND ")
            let sql = """
            SELECT \(Self.captureRunSelectColumnsSQL(hasV81: hasV81))
            FROM obs_capture_runs \(whereClause)
            ORDER BY ts DESC, id DESC LIMIT ?;
            """
            return try conn.queryRows(sql, filters.map(\.1), clampedLimit, cacheable: false, map: Self.readCaptureRunRow)
        }
    }

    public func fetchRawCapture(id: Int64) throws -> RawCaptureDetail? {
        try performRead { conn in
            let sql = """
            SELECT id, source_url, page_title, skill_hint, payload_json, status, linked_log_id, created_at
            FROM raw_captures WHERE id = ? LIMIT 1;
            """
            guard let row = try conn.queryOne(sql, id, cacheable: false, map: { r in
                (r.i64(0), r.str(1), r.str(2), r.str(3), r.str(4), r.str(5), r.optI64(6), r.str(7))
            }) else { return nil }
            let relatedRuns: [String] = try conn.queryRows(
                "SELECT run_id FROM obs_capture_runs WHERE raw_capture_id = ? ORDER BY ts DESC, id DESC;",
                id, cacheable: false
            ) { $0.str(0) }
            return RawCaptureDetail(
                id: row.0, source_url: row.1, page_title: row.2, skill_hint: row.3,
                payload_json: row.4, payload_bytes: row.4.utf8.count, status: row.5,
                linked_log_id: row.6, created_at: row.7, related_run_ids: relatedRuns
            )
        }
    }

    public func fetchDatabaseHealth() throws -> DatabaseHealthReport {
        let dbBytes = Self.statFileBytes(atPath: databasePath)
        let walBytes = Self.statFileBytes(atPath: databasePath + "-wal")
        let shmBytes = Self.statFileBytes(atPath: databasePath + "-shm")
        let rt = runtimeMetrics()

        return try performRead { conn in
            let journalMode = try conn.queryOne("PRAGMA journal_mode;", cacheable: false) { $0.str(0) } ?? ""
            let userVersion = try conn.queryInt64("PRAGMA user_version;", cacheable: false) ?? 0
            let pageSize = try conn.queryInt64("PRAGMA page_size;", cacheable: false) ?? 0
            let pageCount = try conn.queryInt64("PRAGMA page_count;", cacheable: false) ?? 0
            let freelistCount = try conn.queryInt64("PRAGMA freelist_count;", cacheable: false) ?? 0

            let schemaVersion = try? conn.queryOne(
                "SELECT value FROM settings WHERE key = 'schema_version' LIMIT 1;", cacheable: false
            ) { $0.str(0) }

            let quickCheckMsgs: [String] = try conn.queryRows("PRAGMA quick_check;", cacheable: false) { $0.str(0) }
            let quickCheckOK = quickCheckMsgs.count == 1 && quickCheckMsgs[0].lowercased() == "ok"

            var fkViolations = 0
            try conn.forEachRow("PRAGMA foreign_key_check;", cacheable: false) { _ in fkViolations += 1 }

            var approxBytesByName: [String: Int64] = [:]
            _ = try? conn.forEachRow("SELECT name, SUM(pgsize) FROM dbstat GROUP BY name;", cacheable: false) { r in
                approxBytesByName[r.str(0)] = r.i64(1)
            }

            let tableNames: [String] = try conn.queryRows(
                """
                SELECT name FROM sqlite_master
                WHERE type = 'table' AND name NOT LIKE 'sqlite_%'
                ORDER BY name ASC;
                """,
                cacheable: false
            ) { $0.str(0) }

            var tableStats: [DatabaseHealthTableStat] = []
            tableStats.reserveCapacity(tableNames.count)
            for name in tableNames {
                let escaped = name.replacingOccurrences(of: "\"", with: "\"\"")
                let count = try conn.queryInt64("SELECT COUNT(*) FROM \"\(escaped)\";", cacheable: false) ?? 0
                tableStats.append(DatabaseHealthTableStat(
                    name: name, row_count: count, approx_bytes: approxBytesByName[name]
                ))
            }

            var rawByStatus: [String: Int] = [:]
            if tableNames.contains("raw_captures") {
                try conn.forEachRow(
                    "SELECT status, COUNT(*) FROM raw_captures GROUP BY status;", cacheable: false
                ) { r in
                    rawByStatus[r.str(0)] = r.i(1)
                }
            }

            return DatabaseHealthReport(
                database_path: databasePath,
                is_read_only: isReadOnly,
                journal_mode: journalMode,
                user_version: userVersion,
                schema_version: schemaVersion,
                page_size: pageSize,
                page_count: pageCount,
                freelist_count: freelistCount,
                db_file_bytes: dbBytes,
                wal_file_bytes: walBytes,
                shm_file_bytes: shmBytes,
                quick_check_ok: quickCheckOK,
                quick_check_messages: quickCheckMsgs,
                foreign_key_violations: fkViolations,
                tables: tableStats,
                raw_captures_by_status: rawByStatus,
                db_busy_retries: rt.busy_retry_count,
                slow_query_count: rt.slow_query_count
            )
        }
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
