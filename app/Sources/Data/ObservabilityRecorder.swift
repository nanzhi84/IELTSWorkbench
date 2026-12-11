import Foundation

public struct ObservabilityRecorderStats: Codable, Equatable, Hashable, Sendable {
    public let buffered_count: Int
    public let total_flushed_count: Int
    public let flush_count: Int
    public let dropped_overflow_count: Int
    public let dropped_short_audio_span_count: Int
    public let failed_flush_count: Int
    public let is_timer_scheduled: Bool
    public let total_enqueued_count: Int
    public let backpressure_events_count: Int
    public let peak_buffered_count: Int
    public let last_flush_duration_ms: Double
    public let max_flush_duration_ms: Double
    public let recent_spans_count: Int

    public init(
        buffered_count: Int,
        total_flushed_count: Int,
        flush_count: Int,
        dropped_overflow_count: Int,
        dropped_short_audio_span_count: Int,
        failed_flush_count: Int,
        is_timer_scheduled: Bool,
        total_enqueued_count: Int = 0,
        backpressure_events_count: Int = 0,
        peak_buffered_count: Int = 0,
        last_flush_duration_ms: Double = 0,
        max_flush_duration_ms: Double = 0,
        recent_spans_count: Int = 0
    ) {
        self.buffered_count = buffered_count
        self.total_flushed_count = total_flushed_count
        self.flush_count = flush_count
        self.dropped_overflow_count = dropped_overflow_count
        self.dropped_short_audio_span_count = dropped_short_audio_span_count
        self.failed_flush_count = failed_flush_count
        self.is_timer_scheduled = is_timer_scheduled
        self.total_enqueued_count = total_enqueued_count
        self.backpressure_events_count = backpressure_events_count
        self.peak_buffered_count = peak_buffered_count
        self.last_flush_duration_ms = last_flush_duration_ms
        self.max_flush_duration_ms = max_flush_duration_ms
        self.recent_spans_count = recent_spans_count
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.buffered_count = try c.decode(Int.self, forKey: .buffered_count)
        self.total_flushed_count = try c.decode(Int.self, forKey: .total_flushed_count)
        self.flush_count = try c.decode(Int.self, forKey: .flush_count)
        self.dropped_overflow_count = try c.decode(Int.self, forKey: .dropped_overflow_count)
        self.dropped_short_audio_span_count = try c.decode(Int.self, forKey: .dropped_short_audio_span_count)
        self.failed_flush_count = try c.decode(Int.self, forKey: .failed_flush_count)
        self.is_timer_scheduled = try c.decode(Bool.self, forKey: .is_timer_scheduled)
        self.total_enqueued_count = try c.decodeIfPresent(Int.self, forKey: .total_enqueued_count) ?? 0
        self.backpressure_events_count = try c.decodeIfPresent(Int.self, forKey: .backpressure_events_count) ?? 0
        self.peak_buffered_count = try c.decodeIfPresent(Int.self, forKey: .peak_buffered_count) ?? 0
        self.last_flush_duration_ms = try c.decodeIfPresent(Double.self, forKey: .last_flush_duration_ms) ?? 0
        self.max_flush_duration_ms = try c.decodeIfPresent(Double.self, forKey: .max_flush_duration_ms) ?? 0
        self.recent_spans_count = try c.decodeIfPresent(Int.self, forKey: .recent_spans_count) ?? 0
    }
}

public actor ObservabilityRecorder {
    public nonisolated let sessionId: String
    private let flushBatchSize: Int
    private let maxBufferedItems: Int
    private let flushIntervalSeconds: TimeInterval
    private let database: DatabaseManager

    private static let maxRecentErrorEvents = 30
    private static let maxRecentSpans = 64
    private static let maxRecentSlowOperations = 32
    private static let slowOperationThresholdMs: Double = 50.0
    private static let slowFlushThresholdMs: Double = 25.0
    private static let maxBackoffSeconds: TimeInterval = 60.0
    private static let baseBackoffSeconds: TimeInterval = 2.0

    private final class StagingBox: @unchecked Sendable {
        var batch = ObsBatch()
        var totalEnqueuedCount = 0
        var droppedOverflowCount = 0
        var backpressureEventsCount = 0
        var peakBufferedCount = 0
        var droppedShortAudioSpanCount = 0
        var schedulePending = false
        var immediateFlushPending = false
        var nextRetryAllowedNs: UInt64 = 0
        var recentErrors: [ObsRecentErrorEvent] = []
        var recentSpans: [ObsCompletedSpan] = []
        var recentSlowOperations: [ObsCompletedSpan] = []
    }

    private let stagingLock = UnfairLock()
    private let staging = StagingBox()
    private var delayedFlushTask: Task<Void, Never>?
    private var delayedFlushGeneration: UInt64 = 0
    private var isFlushing = false
    private var flushWaiters: [CheckedContinuation<Void, Never>] = []
    private var consecutiveFailures = 0
    private var totalFlushedCount = 0
    private var flushCount = 0
    private var failedFlushCount = 0
    private var lastFlushDurationMs: Double = 0
    private var maxFlushDurationMs: Double = 0
    private var pendingSlowFlushMs: Double?
    private var lastReportedDroppedOverflow = 0
    private var lastReportedFailedFlush = 0
    private var lastReportedBackpressure = 0

    public init(
        database: DatabaseManager,
        sessionId: String = UUID().uuidString.lowercased(),
        flushBatchSize: Int = 20,
        flushIntervalSeconds: TimeInterval = 8.0,
        maxBufferedItems: Int = 512
    ) {
        self.database = database
        self.sessionId = DataDomainUtil.trimWS(sessionId).isEmpty ? UUID().uuidString.lowercased() : sessionId
        self.flushBatchSize = max(1, flushBatchSize)
        self.flushIntervalSeconds = max(0.05, flushIntervalSeconds)
        self.maxBufferedItems = max(self.flushBatchSize, maxBufferedItems)
    }

    deinit { delayedFlushTask?.cancel() }

    public nonisolated func recordUIEvent(
        type: ObsUIEventType, entityType: String? = nil, entityId: String? = nil,
        durationMs: Int? = nil, meta: [String: String]? = nil, metaJSON: String? = nil, ts: String? = nil
    ) {
        let sanitizedMeta = ObsCompactJSON.sanitizeUIEventMetaDictionary(
            ObsSanitizer.sanitizeMetaDictionary(meta), eventType: type.rawValue
        )
        let resolvedMetaJSON = ObsCompactJSON.normalizeUIEventMetaJSON(metaJSON, eventType: type.rawValue)
            ?? ObsCompactJSON.encodeDictionary(sanitizedMeta)
        let eventTS = ts ?? ""
        if type == .uiError {
            let msg = sanitizedMeta?["message"] ?? sanitizedMeta?["error"] ?? sanitizedMeta?["detail"] ?? entityId ?? "UI error"
            recordRecentError(
                source: sanitizedMeta?["source"] ?? entityType ?? "ui",
                code: sanitizedMeta?["code"] ?? sanitizedMeta?["error_code"],
                message: msg,
                ts: eventTS.isEmpty ? nil : eventTS
            )
        }
        recordUIEvent(ObsUIEventDraft(
            sessionId: sessionId, ts: eventTS, rawEventType: type.rawValue,
            entityType: entityType, entityId: entityId, durationMs: durationMs,
            metaJSON: resolvedMetaJSON
        ))
    }

    private nonisolated func enqueueStamped<T: ObsTimestampedDraft>(
        _ draft: T, extra: ((inout T) -> Void)? = nil, append: (StagingBox, T) -> Void
    ) {
        var item = draft
        extra?(&item)
        stampSessionAndTS(&item)
        enqueue { append($0, item) }
    }

    public nonisolated func recordUIEvent(_ draft: ObsUIEventDraft) {
        let normalizedMeta = ObsCompactJSON.normalizeUIEventMetaJSON(draft.metaJSON, eventType: draft.eventType)
        if draft.eventType == ObsUIEventType.uiError.rawValue {
            recordRecentError(
                source: draft.entityType ?? "ui",
                code: draft.entityId,
                message: normalizedMeta ?? "UI error",
                ts: draft.ts.isEmpty ? nil : draft.ts
            )
        }
        enqueueStamped(draft, extra: { $0.metaJSON = normalizedMeta }) { $0.batch.uiEvents.append($1) }
    }

    @discardableResult
    public nonisolated func recordAudioSpan(_ draft: ObsAudioPlaySpanDraft) -> Bool {
        guard draft.isPersistable else {
            stagingLock.withLock { staging.droppedShortAudioSpanCount += 1 }
            return false
        }
        enqueueStamped(draft) { $0.batch.audioSpans.append($1) }
        return true
    }

    public nonisolated func recordCaptureRun(_ draft: ObsCaptureRunDraft) {
        var sanitized = draft
        sanitized.sourceUrl = ObsSanitizer.sanitizeURL(draft.sourceUrl)
        sanitized.errorDetail = ObsSanitizer.sanitizeOptionalText(draft.errorDetail, maxLength: 512)
        let isFailure = (ObsCaptureOutcome(rawValue: sanitized.outcome)?.isFailure ?? false)
            || DataDomainUtil.nonEmpty(sanitized.errorCode) != nil
        if isFailure {
            recordRecentError(
                source: "capture:\(sanitized.pageKind)",
                code: sanitized.errorCode ?? sanitized.outcome,
                message: sanitized.errorDetail ?? "Capture \(sanitized.outcome) on \(sanitized.sourceUrl)",
                ts: sanitized.ts.isEmpty ? nil : sanitized.ts
            )
        }
        enqueueStamped(sanitized, extra: {
            if $0.runId.isEmpty { $0.runId = UUID().uuidString.lowercased() }
        }) { $0.batch.captureRuns.append($1) }
    }

    public nonisolated func recordPerfSample(
        kind: ObsPerfSampleKind, metricName: String, value: Double, unit: String,
        meta: [String: String]? = nil, metaJSON: String? = nil, ts: String? = nil
    ) {
        let sanitizedMeta = ObsSanitizer.sanitizeMetaDictionary(meta)
        recordPerfSample(ObsPerfSampleDraft(
            sessionId: sessionId, ts: ts ?? "", sampleKind: kind,
            metricName: metricName, value: value, unit: unit,
            metaJSON: ObsCompactJSON.normalizeOptionalMetaJSON(metaJSON) ?? ObsCompactJSON.encodeDictionary(sanitizedMeta)
        ))
    }

    public nonisolated func recordPerfSample(_ draft: ObsPerfSampleDraft) {
        guard draft.value.isFinite else { return }
        enqueueStamped(draft) { $0.batch.perfSamples.append($1) }
    }

    public nonisolated func recordPerfSamples(_ drafts: [ObsPerfSampleDraft]) {
        let valid = drafts.filter(\.value.isFinite)
        guard !valid.isEmpty else { return }
        let now = ObsTimestamp.nowISO8601()
        enqueue {
            $0.batch.perfSamples.append(contentsOf: valid.map { draft in
                var item = draft
                self.stampSessionAndTS(&item, now: now)
                return item
            })
        }
    }

    public nonisolated func recordRecentError(
        source: String, code: String? = nil, message: String, ts: String? = nil
    ) {
        let entry = ObsRecentErrorEvent(
            ts: DataDomainUtil.nonEmpty(ts) ?? ObsTimestamp.nowISO8601(),
            source: ObsSanitizer.sanitizeText(source, maxLength: 64),
            code: ObsSanitizer.sanitizeOptionalText(code, maxLength: 64),
            message: ObsSanitizer.sanitizeText(message, maxLength: 256)
        )
        stagingLock.withLock {
            staging.recentErrors.append(entry)
            if staging.recentErrors.count > Self.maxRecentErrorEvents {
                staging.recentErrors.removeFirst(staging.recentErrors.count - Self.maxRecentErrorEvents)
            }
        }
    }

    public nonisolated func recentErrorEvents(limit: Int = 20) -> [ObsRecentErrorEvent] {
        let clamped = max(1, min(limit, Self.maxRecentErrorEvents))
        return stagingLock.withLock {
            Array(staging.recentErrors.suffix(clamped).reversed())
        }
    }

    public nonisolated func recentSpans(limit: Int = 30) -> [ObsCompletedSpan] {
        let clamped = max(1, min(limit, Self.maxRecentSpans))
        return stagingLock.withLock {
            Array(staging.recentSpans.suffix(clamped).reversed())
        }
    }

    public nonisolated func recentSlowOperations(limit: Int = 20) -> [ObsCompletedSpan] {
        let clamped = max(1, min(limit, Self.maxRecentSlowOperations))
        return stagingLock.withLock {
            Array(staging.recentSlowOperations.suffix(clamped).reversed())
        }
    }

    public nonisolated func startTrace(
        name: String,
        kind: ObsSpanKind = .uiAction,
        metricName: String? = nil,
        attributes: [String: String]? = nil,
        persistPerfSample: Bool = true,
        minPersistMs: Double = 0
    ) -> ObsActiveSpan {
        startSpan(
            name: name, kind: kind, parent: nil, metricName: metricName,
            attributes: attributes, persistPerfSample: persistPerfSample, minPersistMs: minPersistMs
        )
    }

    public nonisolated func startSpan(
        name: String,
        kind: ObsSpanKind,
        parent: ObsTraceContext? = nil,
        metricName: String? = nil,
        attributes: [String: String]? = nil,
        persistPerfSample: Bool = true,
        minPersistMs: Double = 0
    ) -> ObsActiveSpan {
        let ctx = parent?.child() ?? ObsTraceContext.root()
        return ObsActiveSpan(
            context: ctx,
            name: name,
            kind: kind,
            metricName: metricName,
            attributes: attributes,
            persistPerfSample: persistPerfSample,
            minPersistMs: minPersistMs,
            recorder: self
        )
    }

    public nonisolated func recordSpan(
        _ span: ObsCompletedSpan,
        metricName: String? = nil,
        persistPerfSample: Bool = true,
        minPersistMs: Double = 0
    ) {
        let isSlowOrFailed = span.duration_ms >= Self.slowOperationThresholdMs
            || span.status != ObsSpanStatus.ok.rawValue
        stagingLock.withLock {
            staging.recentSpans.append(span)
            if staging.recentSpans.count > Self.maxRecentSpans {
                staging.recentSpans.removeFirst(staging.recentSpans.count - Self.maxRecentSpans)
            }
            if isSlowOrFailed {
                staging.recentSlowOperations.append(span)
                if staging.recentSlowOperations.count > Self.maxRecentSlowOperations {
                    staging.recentSlowOperations.removeFirst(staging.recentSlowOperations.count - Self.maxRecentSlowOperations)
                }
            }
        }
        guard persistPerfSample, span.duration_ms.isFinite, span.duration_ms >= max(0, minPersistMs) else { return }
        let kind = ObsSpanKind(rawValue: span.kind) ?? .custom
        var meta = span.attributes ?? [:]
        meta["trace_id"] = span.trace_id
        meta["span_id"] = span.span_id
        if let parentId = span.parent_span_id, !parentId.isEmpty { meta["parent_span_id"] = parentId }
        meta["span_name"] = span.name
        meta["span_kind"] = span.kind
        if span.status != ObsSpanStatus.ok.rawValue { meta["status"] = span.status }
        recordPerfSample(
            kind: kind.defaultPerfSampleKind,
            metricName: metricName ?? ObsPerfMetricName.spanDurationMs,
            value: span.duration_ms,
            unit: "ms",
            meta: meta,
            ts: span.started_at
        )
    }

    public nonisolated func measureSpan<T>(
        _ name: String,
        kind: ObsSpanKind,
        metricName: String? = nil,
        parent: ObsTraceContext? = nil,
        attributes: [String: String]? = nil,
        persistPerfSample: Bool = true,
        minPersistMs: Double = 0,
        _ body: () throws -> T
    ) rethrows -> T {
        let span = startSpan(
            name: name, kind: kind, parent: parent, metricName: metricName,
            attributes: attributes, persistPerfSample: persistPerfSample, minPersistMs: minPersistMs
        )
        do {
            let result = try body()
            _ = span.end(status: .ok)
            return result
        } catch {
            _ = span.end(status: .error, attributes: ["error": error.localizedDescription])
            throw error
        }
    }

    public nonisolated func measureAsyncSpan<T>(
        _ name: String,
        kind: ObsSpanKind,
        metricName: String? = nil,
        parent: ObsTraceContext? = nil,
        attributes: [String: String]? = nil,
        persistPerfSample: Bool = true,
        minPersistMs: Double = 0,
        _ body: () async throws -> T
    ) async rethrows -> T {
        let span = startSpan(
            name: name, kind: kind, parent: parent, metricName: metricName,
            attributes: attributes, persistPerfSample: persistPerfSample, minPersistMs: minPersistMs
        )
        do {
            let result = try await body()
            _ = span.end(status: .ok)
            return result
        } catch {
            _ = span.end(status: .error, attributes: ["error": error.localizedDescription])
            throw error
        }
    }

    public nonisolated func recordUIEvent(
        type: ObsUIEventType,
        entityType: String? = nil,
        entityId: String? = nil,
        durationMs: Int? = nil,
        trace: ObsTraceContext?,
        meta: [String: String]? = nil,
        ts: String? = nil
    ) {
        recordUIEvent(
            type: type,
            entityType: entityType,
            entityId: entityId,
            durationMs: durationMs,
            meta: ObsCompactJSON.mergingMeta(meta, trace: trace),
            ts: ts
        )
    }

    public nonisolated func recordScreenImpression(
        screen: String,
        tab: String? = nil,
        segment: String? = nil,
        dwellMs: Int? = nil,
        trace: ObsTraceContext? = nil,
        extra: [String: String]? = nil
    ) {
        var meta: [String: String] = [:]
        if let tab, !tab.isEmpty { meta["tab"] = tab }
        if let segment, !segment.isEmpty { meta["segment"] = segment }
        recordUIEvent(
            type: .screenImpression,
            entityType: "screen",
            entityId: screen,
            durationMs: dwellMs,
            meta: ObsCompactJSON.mergingMeta(meta, trace: trace, extra: extra)
        )
    }

    public nonisolated func recordFunnelTransition(
        from: ObsFunnelStage,
        to: ObsFunnelStage,
        trigger: String,
        entityId: String? = nil,
        trace: ObsTraceContext? = nil,
        extra: [String: String]? = nil
    ) {
        let base: [String: String] = ["from": from.rawValue, "to": to.rawValue, "trigger": trigger]
        recordUIEvent(
            type: .funnelTransition,
            entityType: "funnel",
            entityId: entityId ?? "\(from.rawValue)->\(to.rawValue)",
            meta: ObsCompactJSON.mergingMeta(base, trace: trace, extra: extra)
        )
    }

    public nonisolated func recordOptimisticUpdate(
        action: String,
        entityType: String,
        entityId: String? = nil,
        outcome: ObsOptimisticOutcome,
        durationMs: Double? = nil,
        errorCategory: ObsErrorCategory? = nil,
        errorMessage: String? = nil,
        trace: ObsTraceContext? = nil,
        extra: [String: String]? = nil
    ) {
        var base: [String: String] = ["action": action, "outcome": outcome.rawValue]
        if let errorCategory { base["error_category"] = errorCategory.rawValue }
        if let errorMessage, !errorMessage.isEmpty { base["error"] = errorMessage }
        let merged = ObsCompactJSON.mergingMeta(base, trace: trace, extra: extra)
        recordUIEvent(
            type: .optimisticUpdate,
            entityType: entityType,
            entityId: entityId ?? action,
            durationMs: durationMs.flatMap { $0.isFinite ? Int(max(0, $0).rounded()) : nil },
            meta: merged
        )
        if let durationMs, durationMs.isFinite, durationMs >= 0 {
            let rounded = (durationMs * 1000.0).rounded() / 1000.0
            let metric = outcome == .rolledBack
                ? ObsPerfMetricName.optimisticRollbackMs
                : ObsPerfMetricName.optimisticCommitMs
            recordPerfSample(kind: .fluidity, metricName: metric, value: rounded, unit: "ms", meta: merged)
        }
        if outcome == .rolledBack {
            recordPerfSample(
                kind: .stability,
                metricName: ObsPerfMetricName.optimisticRollbackCount,
                value: 1,
                unit: "count",
                meta: ObsCompactJSON.mergingMeta(["action": action, "entity_type": entityType], trace: trace)
            )
            recordRecentError(
                source: "optimistic:\(entityType)",
                code: errorCategory?.rawValue ?? ObsErrorCategory.optimisticRollback.rawValue,
                message: errorMessage ?? "Optimistic update rolled back for \(action)"
            )
        }
    }

    public nonisolated func recordEdgeState(
        kind: ObsEdgeStateKind,
        screen: String,
        detail: String? = nil,
        trace: ObsTraceContext? = nil,
        extra: [String: String]? = nil
    ) {
        var base: [String: String] = ["kind": kind.rawValue, "screen": screen]
        if let detail, !detail.isEmpty { base["detail"] = detail }
        recordUIEvent(
            type: .edgeState,
            entityType: "edge_state",
            entityId: kind.rawValue,
            meta: ObsCompactJSON.mergingMeta(base, trace: trace, extra: extra)
        )
    }

    public nonisolated func recordErrorAndRecovery(
        category: ObsErrorCategory,
        source: String,
        code: String? = nil,
        message: String,
        recovery: ObsRecoveryAction? = nil,
        trace: ObsTraceContext? = nil,
        extra: [String: String]? = nil
    ) {
        var base: [String: String] = ["category": category.rawValue, "source": source, "message": message]
        if let code, !code.isEmpty { base["code"] = code }
        if let recovery { base["recovery"] = recovery.rawValue }
        let merged = ObsCompactJSON.mergingMeta(base, trace: trace, extra: extra)
        recordUIEvent(
            type: recovery != nil ? .errorRecovery : .uiError,
            entityType: source,
            entityId: code ?? category.rawValue,
            meta: merged
        )
        if recovery == nil {
            ObsLog.ui.error("[\(source, privacy: .public)] [\(category.rawValue, privacy: .public)] \(ObsSanitizer.sanitizeText(message, maxLength: 256), privacy: .public)")
        }
    }

    public nonisolated func recordNavigationLatency(
        from: String,
        to: String,
        durationMs: Double,
        trace: ObsTraceContext? = nil
    ) {
        guard durationMs.isFinite, durationMs >= 0 else { return }
        recordPerfSample(
            kind: .fluidity,
            metricName: ObsPerfMetricName.navSwitchMs,
            value: (durationMs * 1000.0).rounded() / 1000.0,
            unit: "ms",
            meta: ObsCompactJSON.mergingMeta(["from": from, "to": to], trace: trace)
        )
    }

    public nonisolated func recordViewRender(
        view: String,
        durationMs: Double,
        minThresholdMs: Double = 16.0,
        trace: ObsTraceContext? = nil,
        extra: [String: String]? = nil
    ) {
        guard durationMs.isFinite, durationMs >= max(0, minThresholdMs) else { return }
        recordPerfSample(
            kind: .fluidity,
            metricName: ObsPerfMetricName.viewRenderMs,
            value: (durationMs * 1000.0).rounded() / 1000.0,
            unit: "ms",
            meta: ObsCompactJSON.mergingMeta(["view": view], trace: trace, extra: extra)
        )
    }

    public nonisolated func recordScrollHitch(
        view: String,
        durationMs: Double,
        trace: ObsTraceContext? = nil
    ) {
        guard durationMs.isFinite, durationMs >= 16.0 else { return }
        recordPerfSample(
            kind: .fluidity,
            metricName: ObsPerfMetricName.scrollHitchMs,
            value: (durationMs * 1000.0).rounded() / 1000.0,
            unit: "ms",
            meta: ObsCompactJSON.mergingMeta(["view": view], trace: trace)
        )
    }

    public nonisolated func recordCaptureStage(
        stage: ObsCaptureStage,
        durationMs: Double,
        runId: String? = nil,
        pageKind: String? = nil,
        attemptGroupId: String? = nil,
        trace: ObsTraceContext? = nil,
        extra: [String: String]? = nil
    ) {
        guard durationMs.isFinite, durationMs >= 0 else { return }
        var base: [String: String] = ["stage": stage.rawValue]
        if let runId, !runId.isEmpty { base["run_id"] = runId }
        if let pageKind, !pageKind.isEmpty { base["page_kind"] = pageKind }
        if let attemptGroupId, !attemptGroupId.isEmpty { base["attempt_group_id"] = attemptGroupId }
        recordPerfSample(
            kind: .capture,
            metricName: stage.metricName,
            value: (durationMs * 1000.0).rounded() / 1000.0,
            unit: "ms",
            meta: ObsCompactJSON.mergingMeta(base, trace: trace, extra: extra)
        )
    }

    public nonisolated func recordCaptureDedup(
        outcome: ObsDedupOutcome,
        pageKind: String,
        fingerprint: String? = nil,
        matchKind: String? = nil,
        checkMs: Double? = nil,
        trace: ObsTraceContext? = nil,
        extra: [String: String]? = nil
    ) {
        var base: [String: String] = ["outcome": outcome.rawValue, "page_kind": pageKind]
        if let matchKind, !matchKind.isEmpty { base["match_kind"] = matchKind }
        let merged = ObsCompactJSON.mergingMeta(base, trace: trace, extra: extra)
        recordUIEvent(
            type: .captureDedup,
            entityType: pageKind,
            entityId: fingerprint ?? outcome.rawValue,
            durationMs: checkMs.flatMap { $0.isFinite ? Int(max(0, $0).rounded()) : nil },
            meta: merged
        )
        if let checkMs, checkMs.isFinite, checkMs >= 0 {
            recordCaptureStage(stage: .dedupCheck, durationMs: checkMs, pageKind: pageKind, trace: trace, extra: base)
        }
        if outcome == .skippedDuplicate || outcome == .rejectedLowerQuality {
            recordPerfSample(
                kind: .capture,
                metricName: ObsPerfMetricName.captureDupSuppressedCount,
                value: 1,
                unit: "count",
                meta: merged
            )
        } else if outcome == .upgradedInPlace {
            recordPerfSample(
                kind: .capture,
                metricName: ObsPerfMetricName.captureUpgradeCount,
                value: 1,
                unit: "count",
                meta: merged
            )
        }
    }

    public nonisolated func recordDatabaseQuery(
        operation: String,
        durationMs: Double,
        isTransaction: Bool = false,
        slowThresholdMs: Double = 100.0,
        trace: ObsTraceContext? = nil
    ) {
        guard durationMs.isFinite, durationMs >= 0 else { return }
        if isTransaction {
            ObsQueryRuntimeTracker.shared.recordTransaction(
                durationMs: durationMs, label: operation, slowThresholdMs: slowThresholdMs, traceId: trace?.traceId
            )
        } else {
            ObsQueryRuntimeTracker.shared.recordQuery(
                durationMs: durationMs, sql: operation, slowThresholdMs: slowThresholdMs, traceId: trace?.traceId
            )
        }
        let rounded = (durationMs * 1000.0).rounded() / 1000.0
        let meta = ObsCompactJSON.mergingMeta(["op": operation], trace: trace)
        recordPerfSample(
            kind: .database,
            metricName: isTransaction ? ObsPerfMetricName.dbTransactionMs : ObsPerfMetricName.dbQueryMs,
            value: rounded,
            unit: "ms",
            meta: meta
        )
        if durationMs >= slowThresholdMs {
            recordPerfSample(kind: .cpu, metricName: ObsPerfMetricName.slowQueryMs, value: rounded, unit: "ms", meta: meta)
        }
    }

    public nonisolated func recordCacheHitRate(
        cacheName: String,
        hits: Int64,
        misses: Int64,
        evictions: Int64 = 0
    ) {
        let total = max(0, hits) + max(0, misses)
        guard total > 0 else { return }
        let rate = ((Double(max(0, hits)) / Double(total)) * 10_000.0).rounded() / 10_000.0
        let metric: String = switch cacheName {
        case "prepared_statement": ObsPerfMetricName.preparedStmtHitRate
        case "read_cache": ObsPerfMetricName.readCacheHitRate
        case "media_cache": ObsPerfMetricName.mediaCacheHitRate
        default: "\(cacheName)_hit_rate"
        }
        var meta: [String: String] = ["hits": "\(max(0, hits))", "misses": "\(max(0, misses))"]
        if evictions > 0 { meta["evictions"] = "\(evictions)" }
        recordPerfSample(kind: .cache, metricName: metric, value: rate, unit: "ratio", meta: meta)
    }

    public nonisolated func recordWALCheckpoint(result: WALCheckpointResult, durationMs: Double) {
        guard durationMs.isFinite, durationMs >= 0 else { return }
        recordPerfSample(
            kind: .database,
            metricName: ObsPerfMetricName.dbCheckpointMs,
            value: (durationMs * 1000.0).rounded() / 1000.0,
            unit: "ms",
            meta: [
                "busy": "\(result.busy)",
                "log_frames": "\(result.log_frames)",
                "checkpointed_frames": "\(result.checkpointed_frames)",
                "wal_before": "\(result.wal_bytes_before)",
                "wal_after": "\(result.wal_bytes_after)",
            ]
        )
        recordPerfSample(kind: .disk, metricName: "db_wal_bytes", value: Double(result.wal_bytes_after), unit: "bytes")
    }

    public func recordSelfHealthIfNeeded() {
        let (currentOverflow, currentBackpressure) = stagingLock.withLock {
            (staging.droppedOverflowCount, staging.backpressureEventsCount)
        }
        let deltaOverflow = max(0, currentOverflow - lastReportedDroppedOverflow)
        let deltaFailed = max(0, failedFlushCount - lastReportedFailedFlush)
        let deltaBackpressure = max(0, currentBackpressure - lastReportedBackpressure)
        let slowFlush = pendingSlowFlushMs
        guard deltaOverflow > 0 || deltaFailed > 0 || deltaBackpressure > 0 || slowFlush != nil else { return }
        let now = ObsTimestamp.nowISO8601()
        stagingLock.withLock {
            func upsertSelfHealthSample(metric: String, delta: Int, metaKey: String, total: Int) {
                var combined = Double(delta)
                if let existingIdx = staging.batch.perfSamples.firstIndex(where: {
                    $0.sampleKind == ObsPerfSampleKind.stability.rawValue && $0.metricName == metric
                }) {
                    combined += staging.batch.perfSamples[existingIdx].value
                    staging.batch.perfSamples.remove(at: existingIdx)
                }
                staging.batch.perfSamples.append(ObsPerfSampleDraft(
                    sessionId: sessionId, ts: now, sampleKind: .stability,
                    metricName: metric, value: combined, unit: "count",
                    metaJSON: ObsCompactJSON.encodeDictionary([metaKey: "\(total)"])
                ))
            }
            if deltaOverflow > 0 {
                lastReportedDroppedOverflow = currentOverflow
                upsertSelfHealthSample(
                    metric: ObsPerfMetricName.obsDroppedOverflow, delta: deltaOverflow,
                    metaKey: "total_dropped", total: currentOverflow
                )
            }
            if deltaFailed > 0 {
                lastReportedFailedFlush = failedFlushCount
                upsertSelfHealthSample(
                    metric: ObsPerfMetricName.obsFailedFlush, delta: deltaFailed,
                    metaKey: "total_failed", total: failedFlushCount
                )
            }
            if deltaBackpressure > 0 {
                lastReportedBackpressure = currentBackpressure
                upsertSelfHealthSample(
                    metric: ObsPerfMetricName.obsBackpressureCount, delta: deltaBackpressure,
                    metaKey: "total_backpressure", total: currentBackpressure
                )
            }
            if let flushMs = slowFlush {
                pendingSlowFlushMs = nil
                staging.batch.perfSamples.append(ObsPerfSampleDraft(
                    sessionId: sessionId, ts: now, sampleKind: .stability,
                    metricName: ObsPerfMetricName.obsFlushMs, value: flushMs, unit: "ms"
                ))
            }
            enforceBufferCapLocked()
        }
    }

    @discardableResult
    public func flushNow() async -> Int {
        cancelDelayedFlushTask()
        return await performFlush(waitForInFlight: true)
    }

    @discardableResult
    public nonisolated func flushSynchronouslyForTermination() -> Int {
        let batch = drainStagingBatch()
        guard !batch.isEmpty else { return 0 }
        do { return try database.insertObservabilityBatch(batch) }
        catch {
            let errDesc = ObsSanitizer.sanitizeText(error.localizedDescription, maxLength: 256)
            ObsLog.observability.error("Synchronous termination flush failed (batch=\(batch.totalCount)): \(errDesc, privacy: .public)")
            recordRecentError(source: "observability_recorder", code: "termination_flush_failed", message: errDesc)
            requeueOnFailure(batch)
            return 0
        }
    }

    public func stats() -> ObservabilityRecorderStats {
        let snap = stagingLock.withLock {
            (
                buffered: staging.batch.totalCount,
                overflow: staging.droppedOverflowCount,
                shortSpans: staging.droppedShortAudioSpanCount,
                enqueued: staging.totalEnqueuedCount,
                backpressure: staging.backpressureEventsCount,
                peak: staging.peakBufferedCount,
                spans: staging.recentSpans.count
            )
        }
        return ObservabilityRecorderStats(
            buffered_count: snap.buffered,
            total_flushed_count: totalFlushedCount,
            flush_count: flushCount,
            dropped_overflow_count: snap.overflow,
            dropped_short_audio_span_count: snap.shortSpans,
            failed_flush_count: failedFlushCount,
            is_timer_scheduled: delayedFlushTask != nil,
            total_enqueued_count: snap.enqueued,
            backpressure_events_count: snap.backpressure,
            peak_buffered_count: snap.peak,
            last_flush_duration_ms: (lastFlushDurationMs * 1000.0).rounded() / 1000.0,
            max_flush_duration_ms: (maxFlushDurationMs * 1000.0).rounded() / 1000.0,
            recent_spans_count: snap.spans
        )
    }

    private enum EnqueueAction { case none, scheduleTimer, flushImmediately }

    private nonisolated func stampSessionAndTS<T: ObsTimestampedDraft>(_ item: inout T, now: String? = nil) {
        if item.sessionId.isEmpty { item.sessionId = sessionId }
        if item.ts.isEmpty { item.ts = now ?? ObsTimestamp.nowISO8601() }
    }

    private nonisolated func enqueue(_ mutate: (StagingBox) -> Void) {
        let nowNs = RuntimePerfSampler.monotonicUptimeNanoseconds()
        let action: EnqueueAction = stagingLock.withLock {
            let before = staging.batch.totalCount
            mutate(staging)
            let afterRaw = staging.batch.totalCount
            let added = max(0, afterRaw - before)
            staging.totalEnqueuedCount += added
            enforceBufferCapLocked()
            let count = staging.batch.totalCount
            if count > staging.peakBufferedCount { staging.peakBufferedCount = count }
            let inBackoff = staging.nextRetryAllowedNs > nowNs
            if count >= flushBatchSize && !inBackoff {
                guard !staging.immediateFlushPending else { return .none }
                staging.immediateFlushPending = true
                return .flushImmediately
            }
            if count > 0 && !staging.schedulePending && !staging.immediateFlushPending {
                staging.schedulePending = true
                return .scheduleTimer
            }
            return .none
        }
        guard action != .none else { return }
        Task.detached(priority: .utility) { [weak self] in
            if action == .flushImmediately { _ = await self?.performFlush(waitForInFlight: false) }
            else { await self?.armCoalescedTimerIfNeeded() }
        }
    }

    private nonisolated func enforceBufferCapLocked() {
        var overflow = staging.batch.totalCount - maxBufferedItems
        guard overflow > 0 else { return }
        staging.droppedOverflowCount += overflow
        staging.backpressureEventsCount += 1
        func trim<T>(_ items: inout [T]) {
            guard overflow > 0, !items.isEmpty else { return }
            let drop = min(overflow, items.count)
            items.removeFirst(drop)
            overflow -= drop
        }
        trim(&staging.batch.uiEvents)
        trim(&staging.batch.perfSamples)
        trim(&staging.batch.audioSpans)
        trim(&staging.batch.captureRuns)
    }

    private nonisolated func drainStagingBatch() -> ObsBatch {
        stagingLock.withLock {
            let drained = staging.batch
            staging.batch = ObsBatch()
            staging.schedulePending = false
            staging.immediateFlushPending = false
            return drained
        }
    }

    private nonisolated func requeueOnFailure(_ failed: ObsBatch, backoffSeconds: TimeInterval? = nil) {
        func prepend<T>(_ dst: inout [T], _ src: [T]) { if !src.isEmpty { dst.insert(contentsOf: src, at: 0) } }
        let nowNs = RuntimePerfSampler.monotonicUptimeNanoseconds()
        stagingLock.withLock {
            prepend(&staging.batch.uiEvents, failed.uiEvents)
            prepend(&staging.batch.audioSpans, failed.audioSpans)
            prepend(&staging.batch.captureRuns, failed.captureRuns)
            prepend(&staging.batch.perfSamples, failed.perfSamples)
            enforceBufferCapLocked()
            if let backoffSeconds, backoffSeconds > 0 {
                let delayNs = UInt64(backoffSeconds * 1_000_000_000.0)
                staging.nextRetryAllowedNs = nowNs &+ delayNs
                staging.schedulePending = true
                staging.immediateFlushPending = false
            }
        }
    }

    private func armCoalescedTimerIfNeeded(delayOverrideSeconds: TimeInterval? = nil) {
        guard stagingLock.withLock({ !staging.batch.isEmpty }) else {
            cancelDelayedFlushTask()
            return
        }
        if delayOverrideSeconds != nil {
            cancelDelayedFlushTask()
        } else if delayedFlushTask != nil {
            return
        }
        let targetDelay = max(0.05, delayOverrideSeconds ?? flushIntervalSeconds)
        delayedFlushGeneration &+= 1
        let gen = delayedFlushGeneration
        let delayNs = UInt64(max(50_000_000.0, targetDelay * 1_000_000_000.0))
        delayedFlushTask = Task.detached(priority: .utility) { [weak self] in
            guard (try? await Task.sleep(nanoseconds: delayNs)) != nil else { return }
            await self?.handleDelayedTimerFired(generation: gen)
        }
    }

    private func handleDelayedTimerFired(generation: UInt64) async {
        guard generation == delayedFlushGeneration else { return }
        delayedFlushTask = nil
        _ = await performFlush(waitForInFlight: false)
    }

    private func cancelDelayedFlushTask() {
        delayedFlushGeneration &+= 1
        delayedFlushTask?.cancel()
        delayedFlushTask = nil
    }

    private func nextBackoffDelaySeconds() -> TimeInterval {
        let exponent = Double(min(max(0, consecutiveFailures - 1), 5))
        return min(Self.maxBackoffSeconds, Self.baseBackoffSeconds * pow(2.0, exponent))
    }

    private func performFlush(waitForInFlight: Bool) async -> Int {
        while isFlushing {
            guard waitForInFlight else { return 0 }
            await withCheckedContinuation { continuation in
                flushWaiters.append(continuation)
            }
        }
        isFlushing = true
        defer {
            isFlushing = false
            let waiters = flushWaiters
            flushWaiters.removeAll(keepingCapacity: false)
            for waiter in waiters { waiter.resume() }
        }

        cancelDelayedFlushTask()
        var totalWritten = 0
        while true {
            recordSelfHealthIfNeeded()
            let batch = drainStagingBatch()
            guard !batch.isEmpty else { return totalWritten }
            do {
                let db = self.database
                let flushStartNs = RuntimePerfSampler.monotonicUptimeNanoseconds()
                let written = try await db.performAsync(qos: .utility) { manager in
                    try manager.insertObservabilityBatch(batch)
                }
                let flushEndNs = RuntimePerfSampler.monotonicUptimeNanoseconds()
                let flushMs = Double(flushEndNs >= flushStartNs ? (flushEndNs - flushStartNs) : 0) / 1_000_000.0
                lastFlushDurationMs = flushMs
                if flushMs > maxFlushDurationMs { maxFlushDurationMs = flushMs }
                if flushMs >= Self.slowFlushThresholdMs {
                    pendingSlowFlushMs = max(pendingSlowFlushMs ?? 0, (flushMs * 1000.0).rounded() / 1000.0)
                }
                consecutiveFailures = 0
                stagingLock.withLock { staging.nextRetryAllowedNs = 0 }
                totalWritten += written
                totalFlushedCount += written
                flushCount += 1
                let remaining = stagingLock.withLock { staging.batch.totalCount }
                if remaining >= flushBatchSize { continue }
                if remaining > 0 { armCoalescedTimerIfNeeded() }
                return totalWritten
            } catch {
                failedFlushCount += 1
                consecutiveFailures += 1
                let backoff = nextBackoffDelaySeconds()
                let errDesc = ObsSanitizer.sanitizeText(error.localizedDescription, maxLength: 256)
                ObsLog.observability.error(
                    "ObservabilityRecorder flush failed (attempt=\(self.consecutiveFailures), backoff=\(Int(backoff))s, batch=\(batch.totalCount)): \(errDesc, privacy: .public)"
                )
                recordRecentError(
                    source: "observability_recorder",
                    code: "flush_failed",
                    message: "attempt \(consecutiveFailures), backoff \(Int(backoff))s: \(errDesc)"
                )
                requeueOnFailure(batch, backoffSeconds: backoff)
                armCoalescedTimerIfNeeded(delayOverrideSeconds: backoff)
                return totalWritten
            }
        }
    }
}
