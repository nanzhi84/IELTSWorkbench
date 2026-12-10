import Foundation
import SQLite3

// MARK: - Read-Only Observability Report DTOs (Wire Schema)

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
    public let overall_success_rate: Double
    public let effective_success_rate: Double
    public let avg_parse_ms: Double
    public let avg_media_ms: Double
    public let avg_db_ms: Double
    public let by_outcome: [String: Int]
}

public struct ObsSummaryReport: Codable, Hashable, Sendable {
    public let ui_events: ObsUIEventsSummary
    public let audio_play_spans: ObsAudioPlaySummary
    public let capture_runs: ObsCaptureRunsSummary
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
        if let live_sample { try c.encode(live_sample, forKey: .live_sample) } else { try c.encodeNil(forKey: .live_sample) }
    }
}

// MARK: - DatabaseManager Observability Extensions

extension DatabaseManager {
    public static let prunedRawPayloadTombstone = #"{"pruned":true}"#

    /// Persists an observability batch in one transaction without invalidating business caches
    /// or bumping `mutationEpoch`. Defensively enforces `end_sec - start_sec >= 0.5` on audio spans.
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
                        $1.entityId, $1.durationMs.map(Int64.init), $1.metaJSON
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
                        run_id, session_id, ts, source_url, page_kind, capture_fingerprint, outcome, js_retries,
                        parse_ms, media_ms, db_ms, payload_bytes, error_code, error_detail, raw_capture_id,
                        quality_json, anomalies_json, richness_before, richness_after, meta_json
                    ) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
                    ON CONFLICT(run_id) DO UPDATE SET
                        ts = excluded.ts,
                        capture_fingerprint = COALESCE(excluded.capture_fingerprint, obs_capture_runs.capture_fingerprint),
                        outcome = excluded.outcome, js_retries = excluded.js_retries,
                        parse_ms = excluded.parse_ms, media_ms = excluded.media_ms, db_ms = excluded.db_ms,
                        payload_bytes = excluded.payload_bytes, error_code = excluded.error_code, error_detail = excluded.error_detail,
                        raw_capture_id = COALESCE(excluded.raw_capture_id, obs_capture_runs.raw_capture_id),
                        quality_json = COALESCE(excluded.quality_json, obs_capture_runs.quality_json),
                        anomalies_json = COALESCE(excluded.anomalies_json, obs_capture_runs.anomalies_json),
                        richness_before = COALESCE(excluded.richness_before, obs_capture_runs.richness_before),
                        richness_after = COALESCE(excluded.richness_after, obs_capture_runs.richness_after),
                        meta_json = COALESCE(excluded.meta_json, obs_capture_runs.meta_json);
                    """
                ) { stmt, r in
                    bindParams(
                        stmt, r.runId, r.sessionId, r.ts, r.sourceUrl, r.pageKind, r.captureFingerprint,
                        r.outcome, r.jsRetries, r.parseMs.isFinite ? r.parseMs : 0, r.mediaMs.isFinite ? r.mediaMs : 0
                    )
                    bindParams(
                        stmt, startingAt: 11, r.dbMs.isFinite ? r.dbMs : 0, r.payloadBytes, r.errorCode, r.errorDetail,
                        r.rawCaptureId, r.qualityJSON, r.anomaliesJSON, r.richnessBefore, r.richnessAfter, r.metaJSON
                    )
                }

                try writeBatch(
                    batch.perfSamples.filter(\.value.isFinite),
                    sql: """
                    INSERT INTO obs_perf_samples (session_id, ts, sample_kind, metric_name, value, unit, meta_json)
                    VALUES (?, ?, ?, ?, ?, ?, ?);
                    """
                ) { bindParams($0, $1.sessionId, $1.ts, $1.sampleKind, $1.metricName, $1.value, $1.unit, $1.metaJSON) }
                return written
            }
        }
    }

    public func fetchLatestCaptureRichnessScore(forFingerprint fingerprint: String) throws -> Int? {
        guard let trimmed = DataDomainUtil.nonEmpty(fingerprint) else { return nil }
        if let persisted = try fetchPersistedCaptureRichness(forFingerprint: trimmed) { return persisted.detailScore }
        let sql = """
        SELECT richness_after FROM obs_capture_runs
        WHERE capture_fingerprint = ? AND richness_after IS NOT NULL ORDER BY ts DESC, id DESC LIMIT 1;
        """
        return try performRead { conn in
            try conn.queryOne(sql, bind: { bindParams($0, trimmed) }, map: { SQLiteRow(stmt: $0).optInt(0) }) ?? nil
        }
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
                SELECT DISTINCT raw_capture_id FROM obs_capture_runs WHERE raw_capture_id IS NOT NULL AND (
                    outcome IN ('parse_error', 'media_failed', 'incomplete')
                    OR (error_code IS NOT NULL AND TRIM(error_code) != '')
                    OR (anomalies_json IS NOT NULL AND TRIM(anomalies_json) NOT IN ('', '[]', 'null'))
                    OR (richness_before IS NOT NULL AND richness_after IS NOT NULL AND richness_after < richness_before)
                );
                """
                try conn.forEachRow(protectedSQL) { protectedIds.insert(sqlite3_column_int64($0, 0)) }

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
                try conn.forEachRow(scanSQL, bind: { stmt in
                    bindText(stmt, index: 1, value: tombstone)
                    if clampedDays > 0 { bindText(stmt, index: 2, value: "-\(clampedDays) days") }
                }) { stmt in
                    let r = SQLiteRow(stmt: stmt)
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

    public func fetchCaptureAuditReport(limit: Int = 100, sinceTS: String? = nil) throws -> ObsCaptureAuditReport {
        let clampedLimit = max(1, min(limit, 5000))
        let sinceParam = DataDomainUtil.nonEmpty(sinceTS)

        return try performRead { conn in
            let sql = """
            SELECT id, run_id, session_id, ts, source_url, page_kind, capture_fingerprint, outcome, js_retries,
                   parse_ms, media_ms, db_ms, payload_bytes, error_code, error_detail, raw_capture_id,
                   quality_json, anomalies_json, richness_before, richness_after, meta_json
            FROM obs_capture_runs \(sinceParam != nil ? "WHERE ts >= ?" : "") ORDER BY ts DESC, id DESC LIMIT ?;
            """
            let runs: [ObsCaptureRunRecord] = try conn.queryRows(sql, bind: { stmt in
                if let sinceParam { bindParams(stmt, sinceParam, clampedLimit) } else { bindParams(stmt, clampedLimit) }
            }) { stmt in
                let r = SQLiteRow(stmt: stmt)
                return ObsCaptureRunRecord(
                    id: r.i64(0), run_id: r.str(1), session_id: r.str(2), ts: r.str(3), source_url: r.str(4),
                    page_kind: r.str(5), capture_fingerprint: r.optStr(6), outcome: r.str(7), js_retries: r.i(8),
                    parse_ms: r.dbl(9), media_ms: r.dbl(10), db_ms: r.dbl(11), payload_bytes: r.i(12),
                    error_code: r.optStr(13), error_detail: r.optStr(14), raw_capture_id: r.optI64(15),
                    quality_json: r.optStr(16), anomalies_json: r.optStr(17),
                    richness_before: r.optInt(18), richness_after: r.optInt(19), meta_json: r.optStr(20)
                )
            }
            var counts: [String: Int] = [:]
            var anomalous = 0
            var regressions = 0
            let issues = runs.filter { run in
                counts[run.outcome, default: 0] += 1
                if run.hasNonEmptyAnomalies { anomalous += 1 }
                if run.isRegression { regressions += 1 }
                return run.hasIssue
            }
            return ObsCaptureAuditReport(
                total_runs_scanned: runs.count, issue_count: issues.count,
                parse_error_count: counts[ObsCaptureOutcome.parseError.rawValue, default: 0],
                media_failed_count: counts[ObsCaptureOutcome.mediaFailed.rawValue, default: 0],
                incomplete_count: counts[ObsCaptureOutcome.incomplete.rawValue, default: 0],
                anomalous_count: anomalous, regression_count: regressions, outcome_counts: counts, issues: issues
            )
        }
    }

    public func fetchObservabilitySummary(sinceTS: String? = nil, topLimit: Int = 10) throws -> ObsSummaryReport {
        let clampedTop = max(1, min(topLimit, 200))
        let sinceParam = DataDomainUtil.nonEmpty(sinceTS)
        let sinceClause = sinceParam != nil ? "WHERE ts >= ?" : ""
        let bindSince: ((OpaquePointer) -> Void)? = sinceParam.map { s in { bindParams($0, s) } }

        return try performRead { conn in
            typealias EntityAcc = (type: String, open: Int, fallback: Int, dur: Int64)
            var totalUI = 0
            var byEventType: [String: Int] = [:]
            var sessionsMap: [String: (count: Int, first: String, last: String)] = [:]
            var testAcc: [String: EntityAcc] = [:]
            var questionAcc: [String: EntityAcc] = [:]
            var clipAcc: [String: EntityAcc] = [:]

            func rec(_ map: inout [String: EntityAcc], id: String, type: String, def: String, open: Bool, dur: Int64) {
                var a = map[id] ?? (type.isEmpty ? def : type, 0, 0, 0)
                if open { a.open += 1 }
                a.fallback += 1
                a.dur += max(0, dur)
                map[id] = a
            }

            let uiSQL = """
            SELECT session_id, ts, event_type, entity_type, entity_id, duration_ms
            FROM obs_ui_events \(sinceClause) ORDER BY ts ASC, id ASC;
            """
            try conn.forEachRow(uiSQL, bind: bindSince) { stmt in
                let r = SQLiteRow(stmt: stmt)
                let sid = r.str(0)
                let ts = r.str(1)
                let ev = r.str(2)
                let eType = r.optStr(3) ?? ""
                let eId = r.optStr(4) ?? ""
                let dur = r.optI64(5) ?? 0
                totalUI += 1
                byEventType[ev, default: 0] += 1
                let s = sessionsMap[sid] ?? (0, ts, ts)
                sessionsMap[sid] = (s.count + 1, min(s.first, ts), max(s.last, ts))
                guard !eId.isEmpty else { return }
                if ev == ObsUIEventType.testOpen.rawValue || ev == ObsUIEventType.testLeave.rawValue
                    || eType == "test" || eType == "practice_log" {
                    rec(&testAcc, id: eId, type: eType, def: "test", open: ev == ObsUIEventType.testOpen.rawValue, dur: dur)
                } else if ev == ObsUIEventType.questionClick.rawValue || eType == "question" {
                    rec(&questionAcc, id: eId, type: eType, def: "question", open: true, dur: dur)
                } else if ev == ObsUIEventType.clipOpen.rawValue || ev == ObsUIEventType.clipRecall.rawValue || eType == "clip" {
                    rec(&clipAcc, id: eId, type: eType, def: "clip", open: true, dur: dur)
                }
            }

            func topEntities(_ map: [String: EntityAcc]) -> [ObsEntityCount] {
                Array(map.map { k, a in
                    ObsEntityCount(entity_type: a.type, entity_id: k, count: a.open > 0 ? a.open : a.fallback, total_duration_ms: a.dur)
                }.sorted {
                    ($0.count, $0.total_duration_ms, $1.entity_id) > ($1.count, $1.total_duration_ms, $0.entity_id)
                }.prefix(clampedTop))
            }
            let recentSessions = Array(sessionsMap.map {
                ObsSessionSummary(session_id: $0.key, first_ts: $0.value.first, last_ts: $0.value.last, event_count: $0.value.count)
            }.sorted { $0.last_ts != $1.last_ts ? $0.last_ts > $1.last_ts : $0.session_id < $1.session_id }.prefix(clampedTop))

            typealias AudioAcc = (count: Int, played: Double, rateSum: Double, triggers: [String: Int], ranges: [(Double, Double)])
            var totalSpans = 0
            var totalPlayed = 0.0
            var audioMap: [PairKey<Int64, Int>: AudioAcc] = [:]
            let audioSQL = "SELECT log_id, part_index, start_sec, end_sec, playback_rate, trigger FROM obs_audio_play_spans \(sinceClause);"
            try conn.forEachRow(audioSQL, bind: bindSince) { stmt in
                let r = SQLiteRow(stmt: stmt)
                let start = r.dbl(2)
                let end = r.dbl(3)
                let dur = max(0.0, end - start)
                totalSpans += 1
                totalPlayed += dur
                let key = PairKey(a: r.i64(0), b: r.i(1))
                var a = audioMap[key] ?? (0, 0, 0, [:], [])
                a.count += 1
                a.played += dur
                a.rateSum += r.dbl(4)
                a.triggers[r.str(5), default: 0] += 1
                a.ranges.append((start, end))
                audioMap[key] = a
            }
            let perLogPart = audioMap.map { k, a in
                ObsAudioLogPartStat(
                    log_id: k.a, part_index: k.b, span_count: a.count, total_played_sec: Self.round3(a.played),
                    avg_playback_rate: Self.round3(a.count > 0 ? a.rateSum / Double(a.count) : 1.0), triggers: a.triggers
                )
            }.sorted {
                ($0.span_count, $0.total_played_sec, $1.log_id, $1.part_index)
                    > ($1.span_count, $1.total_played_sec, $0.log_id, $0.part_index)
            }

            var blockHeats: [ObsTranscriptBlockHeat] = []
            for (key, acc) in audioMap {
                guard let blocksJSON = try conn.queryOne(
                    "SELECT content_blocks_json FROM practice_materials WHERE log_id = ? AND part = ? LIMIT 1;",
                    bind: { bindParams($0, key.a, key.b) }, map: { SQLiteRow(stmt: $0).str(0) }
                ), !blocksJSON.isEmpty else { continue }
                for block in PracticeMaterial.decodeContentBlocks(from: blocksJSON) {
                    guard let bStart = block.startSec, let bEnd = block.endSec, bEnd > bStart else { continue }
                    let overlaps = acc.ranges.map { min($0.1, bEnd) - max($0.0, bStart) }.filter { $0 > 0 }
                    guard !overlaps.isEmpty else { continue }
                    let t = DataDomainUtil.trimWS(block.text)
                    blockHeats.append(ObsTranscriptBlockHeat(
                        log_id: key.a, part_index: key.b, hit_count: overlaps.count, block_id: block.id, label: block.label,
                        text_preview: t.count > 120 ? String(t.prefix(120)) + "..." : t,
                        start_sec: bStart, end_sec: bEnd, total_overlap_sec: Self.round3(overlaps.reduce(0, +))
                    ))
                }
            }
            let topHeat = Array(blockHeats.sorted {
                ($0.hit_count, $0.total_overlap_sec, $1.log_id, $1.part_index, $1.start_sec)
                    > ($1.hit_count, $1.total_overlap_sec, $0.log_id, $0.part_index, $0.start_sec)
            }.prefix(clampedTop))

            var totalRuns = 0
            var byOutcome: [String: Int] = [:]
            var parseSum = 0.0
            var mediaSum = 0.0
            var dbSum = 0.0
            let runsSQL = "SELECT outcome, parse_ms, media_ms, db_ms FROM obs_capture_runs \(sinceClause);"
            try conn.forEachRow(runsSQL, bind: bindSince) { stmt in
                let r = SQLiteRow(stmt: stmt)
                totalRuns += 1
                byOutcome[r.str(0), default: 0] += 1
                parseSum += r.dbl(1)
                mediaSum += r.dbl(2)
                dbSum += r.dbl(3)
            }
            func oc(_ o: ObsCaptureOutcome) -> Int { byOutcome[o.rawValue, default: 0] }
            let ok = oc(.saved) + oc(.upgraded)
            let dup = oc(.skippedDuplicate)
            let fail = oc(.incomplete) + oc(.parseError) + oc(.mediaFailed)
            let totalD = Double(totalRuns)
            return ObsSummaryReport(
                ui_events: ObsUIEventsSummary(
                    total_events: totalUI, session_count: sessionsMap.count, by_event_type: byEventType,
                    top_tests: topEntities(testAcc), top_questions: topEntities(questionAcc),
                    top_clips: topEntities(clipAcc), recent_sessions: recentSessions
                ),
                audio_play_spans: ObsAudioPlaySummary(
                    total_spans: totalSpans, total_played_sec: Self.round3(totalPlayed),
                    per_log_part: perLogPart, transcript_block_heat: topHeat
                ),
                capture_runs: ObsCaptureRunsSummary(
                    total_runs: totalRuns, success_count: ok, skipped_duplicate_count: dup,
                    failure_count: fail, cancelled_count: oc(.cancelledSuperseded),
                    overall_success_rate: totalRuns > 0 ? Self.round4(Double(ok + dup) / totalD) : 0,
                    effective_success_rate: (ok + fail) > 0 ? Self.round4(Double(ok) / Double(ok + fail)) : 0,
                    avg_parse_ms: totalRuns > 0 ? Self.round3(parseSum / totalD) : 0,
                    avg_media_ms: totalRuns > 0 ? Self.round3(mediaSum / totalD) : 0,
                    avg_db_ms: totalRuns > 0 ? Self.round3(dbSum / totalD) : 0, by_outcome: byOutcome
                )
            )
        }
    }

    public func fetchPerfReport(
        sinceTS: String? = nil, sampleKind: String? = nil, liveSample: RuntimePerfSnapshot? = nil
    ) throws -> ObsPerfReport {
        let sinceParam = DataDomainUtil.nonEmpty(sinceTS)
        let kindParam = DataDomainUtil.nonEmpty(sampleKind)

        return try performRead { conn in
            var clauses: [String] = []
            var params: [String] = []
            if let sinceParam {
                clauses.append("ts >= ?")
                params.append(sinceParam)
            }
            if let kindParam {
                clauses.append("sample_kind = ?")
                params.append(kindParam)
            }
            let whereClause = clauses.isEmpty ? "" : "WHERE " + clauses.joined(separator: " AND ")
            let sql = "SELECT sample_kind, metric_name, value, unit, ts FROM obs_perf_samples \(whereClause) ORDER BY ts ASC, id ASC;"

            var totalSamples = 0
            var buckets: [PairKey<String, String>: (unit: String, values: [Double], latest: Double, latestTs: String)] = [:]
            try conn.forEachRow(sql, bind: { bindStrings($0, params) }) { stmt in
                let r = SQLiteRow(stmt: stmt)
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
                    min: Self.round3(sorted.first ?? 0), max: Self.round3(sorted.last ?? 0),
                    avg: Self.round3(n > 0 ? sorted.reduce(0.0, +) / Double(n) : 0),
                    p50: Self.round3(Self.percentile(sorted, p: 0.50)), p95: Self.round3(Self.percentile(sorted, p: 0.95)),
                    latest: Self.round3(b.latest)
                ))
            }
            for kind in byCategory.keys { byCategory[kind]?.sort { $0.metric_name < $1.metric_name } }
            return ObsPerfReport(total_samples: totalSamples, by_category: byCategory, live_sample: liveSample)
        }
    }

    private struct PairKey<A: Hashable, B: Hashable>: Hashable {
        let a: A
        let b: B
    }

    private static func percentile(_ sorted: [Double], p: Double) -> Double {
        guard !sorted.isEmpty else { return 0 }
        return sorted.count == 1 ? sorted[0] : sorted[max(0, min(sorted.count - 1, Int(ceil(Double(sorted.count) * p)) - 1))]
    }

    private static func round3(_ v: Double) -> Double { (v * 1000.0).rounded() / 1000.0 }
    private static func round4(_ v: Double) -> Double { (v * 10000.0).rounded() / 10000.0 }
}
