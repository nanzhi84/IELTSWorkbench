import Foundation
import IELTSData
import XCTest

final class ObservabilitySLOAggregationTests: XCTestCase {
    private var tempDir: URL!

    override func setUpWithError() throws {
        try super.setUpWithError()
        tempDir = try makeTempDirectory(prefix: "ielts-obs-slo-agg-tests")
        ObsQueryRuntimeTracker.shared.reset()
    }

    override func tearDownWithError() throws {
        ObsQueryRuntimeTracker.shared.reset()
        try super.tearDownWithError()
    }

    func testSQLiteWALHealthUsesPersistedSlowQueriesAndBusyRetriesOnReadOnlyDB() throws {
        let dbURL = tempDir.appending(component: "persisted_sqlite_health.db", directoryHint: .notDirectory)
        let writer = try DatabaseManager(path: dbURL.path(percentEncoded: false))
        let ts = ObsTimestamp.nowISO8601()
        _ = try writer.insertObservabilityBatch(ObsBatch(perfSamples: [
            ObsPerfSampleDraft(
                sessionId: "sess-prev", ts: ts, sampleKind: .cpu,
                metricName: ObsPerfMetricName.slowQueryMs, value: 145.5, unit: "ms"
            ),
            ObsPerfSampleDraft(
                sessionId: "sess-prev", ts: ts, sampleKind: .cpu,
                metricName: ObsPerfMetricName.slowQueryMs, value: 210.0, unit: "ms"
            ),
            ObsPerfSampleDraft(
                sessionId: "sess-prev", ts: ts, sampleKind: .database,
                metricName: ObsPerfMetricName.dbBusyRetries, value: 1.0, unit: "count"
            ),
            ObsPerfSampleDraft(
                sessionId: "sess-prev", ts: ts, sampleKind: .database,
                metricName: ObsPerfMetricName.dbBusyRetries, value: 2.0, unit: "count"
            ),
        ]))

        let reader = try DatabaseManager(path: dbURL.path(percentEncoded: false), readOnly: true)
        let rt = reader.runtimeMetrics()
        XCTAssertEqual(rt.busy_retry_count, 0)
        XCTAssertEqual(rt.slow_query_count, 0)

        let slo = try reader.fetchSLOReport(sinceTS: nil)
        let walCheck = try XCTUnwrap(slo.checks.first { $0.id == "sqlite_wal_health" })
        XCTAssertEqual(walCheck.status, .warning)
        XCTAssertTrue(walCheck.observed_summary.contains("busy 重试 3 次"), walCheck.observed_summary)
        XCTAssertTrue(walCheck.observed_summary.contains("慢查询 2 次"), walCheck.observed_summary)
    }

    func testSQLiteWALHealthDetectsSlowQueryOnlyAndBusyRetryOnlyOnReadOnlyDB() throws {
        let slowOnlyURL = tempDir.appending(component: "slow_only.db", directoryHint: .notDirectory)
        let slowWriter = try DatabaseManager(path: slowOnlyURL.path(percentEncoded: false))
        let ts = ObsTimestamp.nowISO8601()
        _ = try slowWriter.insertObservabilityBatch(ObsBatch(perfSamples: [
            ObsPerfSampleDraft(
                sessionId: "sess-slow", ts: ts, sampleKind: .cpu,
                metricName: ObsPerfMetricName.slowQueryMs, value: 130.0, unit: "ms"
            ),
        ]))
        let slowReader = try DatabaseManager(path: slowOnlyURL.path(percentEncoded: false), readOnly: true)
        let slowSLO = try slowReader.fetchSLOReport(sinceTS: nil)
        let slowWal = try XCTUnwrap(slowSLO.checks.first { $0.id == "sqlite_wal_health" })
        XCTAssertEqual(slowWal.status, .warning)
        XCTAssertTrue(slowWal.observed_summary.contains("慢查询 1 次"), slowWal.observed_summary)
        XCTAssertFalse(slowWal.observed_summary.contains("busy 重试"), slowWal.observed_summary)

        let busyOnlyURL = tempDir.appending(component: "busy_only.db", directoryHint: .notDirectory)
        let busyWriter = try DatabaseManager(path: busyOnlyURL.path(percentEncoded: false))
        _ = try busyWriter.insertObservabilityBatch(ObsBatch(perfSamples: [
            ObsPerfSampleDraft(
                sessionId: "sess-busy", ts: ts, sampleKind: .database,
                metricName: ObsPerfMetricName.dbBusyRetries, value: 2.0, unit: "count"
            ),
        ]))
        let busyReader = try DatabaseManager(path: busyOnlyURL.path(percentEncoded: false), readOnly: true)
        let busySLO = try busyReader.fetchSLOReport(sinceTS: nil)
        let busyWal = try XCTUnwrap(busySLO.checks.first { $0.id == "sqlite_wal_health" })
        XCTAssertEqual(busyWal.status, .warning)
        XCTAssertTrue(busyWal.observed_summary.contains("busy 重试 2 次"), busyWal.observed_summary)
        XCTAssertFalse(busyWal.observed_summary.contains("慢查询"), busyWal.observed_summary)
    }

    func testCacheHitRatesDeduplicatesPreparedStmtKeyAndGatesLiveOverlays() async throws {
        XCTAssertEqual(ObsPerfMetricName.cacheHitRateMetricName(for: "prepared_statement"), ObsPerfMetricName.preparedStmtHitRate)
        XCTAssertEqual(ObsPerfMetricName.cacheHitRateMetricName(for: "prepared_statement_hit_rate"), ObsPerfMetricName.preparedStmtHitRate)
        XCTAssertEqual(ObsPerfMetricName.cacheHitRateMetricName(for: "prepared_stmt_hit_rate"), ObsPerfMetricName.preparedStmtHitRate)
        XCTAssertEqual(ObsPerfMetricName.cacheHitRateMetricName(for: "read_cache"), ObsPerfMetricName.readCacheHitRate)
        XCTAssertEqual(ObsPerfMetricName.cacheHitRateMetricName(for: "media_cache"), ObsPerfMetricName.mediaCacheHitRate)
        XCTAssertEqual(ObsPerfMetricName.cacheHitRateMetricName(for: "custom_cache"), "custom_cache_hit_rate")
        XCTAssertEqual(ObsPerfMetricName.cacheHitRateMetricName(for: "custom_cache_hit_rate"), "custom_cache_hit_rate")

        let (db, dbURL, recorder) = try IELTSTestSupport.makeTestDBAndRecorder(
            in: tempDir, name: "cache_dedup", sessionId: "sess-live"
        )
        recorder.recordCacheHitRate(cacheName: "prepared_statement", hits: 8, misses: 2)
        _ = await recorder.flushNow()

        // Populate process-global live tracker with prepared_statement and media_cache stats.
        ObsQueryRuntimeTracker.shared.recordPreparedStatement(hit: true)
        ObsQueryRuntimeTracker.shared.recordPreparedStatement(hit: false)
        ObsQueryRuntimeTracker.shared.recordMediaCache(hit: true)

        // 1. Live unbounded query overlays live stats using canonical keys without duplicating prepared_statement_hit_rate.
        let liveSLO = try db.fetchSLOReport(sinceTS: nil)
        XCTAssertNil(liveSLO.cache_hit_rates["prepared_statement_hit_rate"])
        XCTAssertEqual(liveSLO.cache_hit_rates[ObsPerfMetricName.preparedStmtHitRate] ?? -1, 0.8, accuracy: 0.0001)
        XCTAssertEqual(liveSLO.cache_hit_rates[ObsPerfMetricName.mediaCacheHitRate] ?? -1, 1.0, accuracy: 0.0001)

        // 2. Historical window (untilTS set) excludes live ObsQueryRuntimeTracker stats.
        let futureUntil = ObsTimestamp.formatISO8601(Date().addingTimeInterval(3600))
        let historicalSLO = try db.fetchSLOReport(sinceTS: nil, untilTS: futureUntil)
        XCTAssertNil(historicalSLO.cache_hit_rates["prepared_statement_hit_rate"])
        XCTAssertNil(historicalSLO.cache_hit_rates[ObsPerfMetricName.mediaCacheHitRate])
        XCTAssertEqual(historicalSLO.cache_hit_rates[ObsPerfMetricName.preparedStmtHitRate] ?? -1, 0.8, accuracy: 0.0001)

        // 3. Foreign/historical sessionID excludes live ObsQueryRuntimeTracker stats.
        let foreignSessionSLO = try db.fetchSLOReport(sinceTS: nil, sessionID: "sess-historical")
        XCTAssertTrue(foreignSessionSLO.cache_hit_rates.isEmpty, "Unexpected live leak: \(foreignSessionSLO.cache_hit_rates)")

        // 4. Read-only DB excludes live ObsQueryRuntimeTracker stats.
        let readOnlyDB = try DatabaseManager(path: dbURL.path(percentEncoded: false), readOnly: true)
        let readOnlySLO = try readOnlyDB.fetchSLOReport(sinceTS: nil)
        XCTAssertNil(readOnlySLO.cache_hit_rates["prepared_statement_hit_rate"])
        XCTAssertNil(readOnlySLO.cache_hit_rates[ObsPerfMetricName.mediaCacheHitRate])
        XCTAssertEqual(readOnlySLO.cache_hit_rates[ObsPerfMetricName.preparedStmtHitRate] ?? -1, 0.8, accuracy: 0.0001)
    }

    func testRecorderSelfHealthExactSumAtHighSampleCountAndBackpressureSampleCount() throws {
        // 1. 1500 samples per metric: 500x1.0 + 1000x2.0 = 2500.0 (avg = 1.6666..., rounded avg = 1.667; 1.667 * 1500 = 2500.5 -> 2501 if reconstructed).
        let highCountURL = tempDir.appending(component: "self_health_high_count.db", directoryHint: .notDirectory)
        let db = try DatabaseManager(path: highCountURL.path(percentEncoded: false))
        let ts = ObsTimestamp.nowISO8601()
        var samples: [ObsPerfSampleDraft] = []
        samples.reserveCapacity(4500)
        for metric in [
            ObsPerfMetricName.obsDroppedOverflow,
            ObsPerfMetricName.obsFailedFlush,
            ObsPerfMetricName.obsBackpressureCount,
        ] {
            for i in 0..<1500 {
                let value: Double = i < 500 ? 1.0 : 2.0
                samples.append(ObsPerfSampleDraft(
                    sessionId: "sess-high", ts: ts, sampleKind: .stability,
                    metricName: metric, value: value, unit: "count"
                ))
            }
        }
        _ = try db.insertObservabilityBatch(ObsBatch(perfSamples: samples))

        let slo = try db.fetchSLOReport(sinceTS: nil)
        XCTAssertEqual(slo.dropped_overflow_total, 2500)
        XCTAssertEqual(slo.failed_flush_total, 2500)
        let selfHealth = try XCTUnwrap(slo.checks.first { $0.id == "recorder_self_health" })
        XCTAssertEqual(selfHealth.status, .critical)
        XCTAssertEqual(selfHealth.sample_count, 4500)
        XCTAssertTrue(
            selfHealth.observed_summary.contains("溢出丢弃 2500 · 刷盘失败 2500 · 背压 2500"),
            selfHealth.observed_summary
        )

        // 2. Backpressure-only DB reports warning status and non-zero sample_count.
        let bpOnlyURL = tempDir.appending(component: "self_health_bp_only.db", directoryHint: .notDirectory)
        let bpDB = try DatabaseManager(path: bpOnlyURL.path(percentEncoded: false))
        _ = try bpDB.insertObservabilityBatch(ObsBatch(perfSamples: [
            ObsPerfSampleDraft(sessionId: "sess-bp", ts: ts, sampleKind: .stability, metricName: ObsPerfMetricName.obsBackpressureCount, value: 1.0, unit: "count"),
            ObsPerfSampleDraft(sessionId: "sess-bp", ts: ts, sampleKind: .stability, metricName: ObsPerfMetricName.obsBackpressureCount, value: 2.0, unit: "count"),
            ObsPerfSampleDraft(sessionId: "sess-bp", ts: ts, sampleKind: .stability, metricName: ObsPerfMetricName.obsBackpressureCount, value: 1.0, unit: "count"),
        ]))
        let bpSLO = try bpDB.fetchSLOReport(sinceTS: nil)
        let bpCheck = try XCTUnwrap(bpSLO.checks.first { $0.id == "recorder_self_health" })
        XCTAssertEqual(bpCheck.status, .warning)
        XCTAssertEqual(bpCheck.sample_count, 3)
        XCTAssertEqual(bpSLO.dropped_overflow_total, 0)
        XCTAssertEqual(bpSLO.failed_flush_total, 0)
        XCTAssertTrue(bpCheck.observed_summary.contains("背压 4"), bpCheck.observed_summary)

        // 3. Backward-compatible ObsPerfMetricAggregate decoding without sum/p99 keys.
        let legacyJSON = """
        {
          "sample_kind": "stability",
          "metric_name": "obs_dropped_overflow",
          "unit": "count",
          "latest_ts": "2026-12-26T00:00:00.000Z",
          "count": 4,
          "min": 1.0,
          "max": 3.0,
          "avg": 2.0,
          "p50": 2.0,
          "p95": 3.0,
          "latest": 3.0
        }
        """
        let decoded = try JSONDecoder().decode(ObsPerfMetricAggregate.self, from: Data(legacyJSON.utf8))
        XCTAssertEqual(decoded.sum, 8.0, accuracy: 0.0001)
        XCTAssertEqual(decoded.p99, 3.0, accuracy: 0.0001)
    }

    func testSummarySpeakingAudioTakesCountRespectsTimeWindowAndSessionFilters() throws {
        let dbURL = tempDir.appending(component: "speaking_takes_filter.db", directoryHint: .notDirectory)
        let db = try DatabaseManager(path: dbURL.path(percentEncoded: false))

        let t1 = Date(timeIntervalSince1970: 1_770_000_000)
        let t2 = t1.addingTimeInterval(120)
        let t3 = t1.addingTimeInterval(240)

        let t1Local = ObsTimestamp.formatSQLiteLocalTime(t1)
        let t2Local = ObsTimestamp.formatSQLiteLocalTime(t2)
        let t3Local = ObsTimestamp.formatSQLiteLocalTime(t3)

        let t1ISO = ObsTimestamp.formatISO8601(t1)
        let t2ISO = ObsTimestamp.formatISO8601(t2)
        let t3ISO = ObsTimestamp.formatISO8601(t3)

        IELTSTestSupport.executeRawSQL(
            at: dbURL.path(percentEncoded: false),
            sql: """
            INSERT INTO speaking_audio_takes (
                created_at, obs_session_id, speaking_session_id, speaking_turn_id,
                source_kind, take_index, audio_local_path
            ) VALUES
                ('\(t1Local)', 'sess-a', 1, 1, 'user_recording', 1, 'audio/take1.wav'),
                ('\(t2Local)', 'sess-b', 1, 2, 'user_recording', 1, 'audio/take2.wav'),
                ('\(t3Local)', 'sess-a', 1, 3, 'user_recording', 1, 'audio/take3.wav');
            """
        )

        // All filters omitted -> returns all rows.
        XCTAssertEqual(try db.fetchObservabilitySummary().speaking_audio_takes_count, 3)

        // Time window filters (ISO 8601 UTC -> SQLite localtime).
        XCTAssertEqual(try db.fetchObservabilitySummary(sinceTS: t2ISO).speaking_audio_takes_count, 2)
        XCTAssertEqual(try db.fetchObservabilitySummary(untilTS: t2ISO).speaking_audio_takes_count, 2)
        XCTAssertEqual(try db.fetchObservabilitySummary(sinceTS: t2ISO, untilTS: t2ISO).speaking_audio_takes_count, 1)
        XCTAssertEqual(try db.fetchObservabilitySummary(sinceTS: t1ISO, untilTS: t3ISO).speaking_audio_takes_count, 3)

        // Session filters.
        XCTAssertEqual(try db.fetchObservabilitySummary(sessionID: "sess-a").speaking_audio_takes_count, 2)
        XCTAssertEqual(try db.fetchObservabilitySummary(sessionID: "sess-b").speaking_audio_takes_count, 1)
        XCTAssertEqual(try db.fetchObservabilitySummary(sessionID: "sess-none").speaking_audio_takes_count, 0)

        // Combined time window + session filter.
        XCTAssertEqual(
            try db.fetchObservabilitySummary(sinceTS: t2ISO, untilTS: t3ISO, sessionID: "sess-a").speaking_audio_takes_count,
            1
        )
    }
}
