import Foundation

public struct ObservabilityRecorderStats: Codable, Equatable, Hashable, Sendable {
    public let buffered_count, total_flushed_count, flush_count, dropped_overflow_count: Int
    public let dropped_short_audio_span_count, failed_flush_count: Int
    public let is_timer_scheduled: Bool
    public let total_enqueued_count, backpressure_events_count, peak_buffered_count: Int
    public let last_flush_duration_ms, max_flush_duration_ms: Double
    public let recent_spans_count: Int
    public let dead_letter_dropped_count: Int

    public init(
        buffered_count: Int, total_flushed_count: Int, flush_count: Int, dropped_overflow_count: Int,
        dropped_short_audio_span_count: Int, failed_flush_count: Int, is_timer_scheduled: Bool,
        total_enqueued_count: Int = 0, backpressure_events_count: Int = 0, peak_buffered_count: Int = 0,
        last_flush_duration_ms: Double = 0, max_flush_duration_ms: Double = 0, recent_spans_count: Int = 0,
        dead_letter_dropped_count: Int = 0
    ) {
        (self.buffered_count, self.total_flushed_count, self.flush_count, self.dropped_overflow_count) =
            (buffered_count, total_flushed_count, flush_count, dropped_overflow_count)
        (self.dropped_short_audio_span_count, self.failed_flush_count, self.is_timer_scheduled) =
            (dropped_short_audio_span_count, failed_flush_count, is_timer_scheduled)
        (self.total_enqueued_count, self.backpressure_events_count, self.peak_buffered_count) =
            (total_enqueued_count, backpressure_events_count, peak_buffered_count)
        (self.last_flush_duration_ms, self.max_flush_duration_ms, self.recent_spans_count) =
            (last_flush_duration_ms, max_flush_duration_ms, recent_spans_count)
        self.dead_letter_dropped_count = dead_letter_dropped_count
    }
}

public actor ObservabilityRecorder {
    public nonisolated let sessionId: String
    private let flushBatchSize: Int, maxBufferedItems: Int, flushIntervalSeconds: TimeInterval, database: DatabaseManager
    private let maxConsecutiveFlushFailures: Int, baseBackoffSeconds: TimeInterval, maxBackoffSeconds: TimeInterval
    private let terminationInFlightWaitSeconds: TimeInterval
    private let customBatchWriter: (@Sendable (ObsBatch) throws -> ObsBatchInsertResult)?

    private static let maxRecentErrorEvents = 30, maxRecentSpans = 64, maxRecentSlowOperations = 32
    private static let slowOperationThresholdMs = 50.0, slowFlushThresholdMs = 25.0
    private static let eagerInputFlushBytesThreshold = 64_000
    private static let reservedStabilityQuota = 16
    private static let recorderSelfHealthCounterMetrics: Set<String> = [
        ObsPerfMetricName.obsDroppedOverflow,
        ObsPerfMetricName.obsFailedFlush,
        ObsPerfMetricName.obsBackpressureCount,
        ObsPerfMetricName.obsDeadLetterDropped,
    ]
    private static let recorderSelfHealthAllMetrics: Set<String> = [
        ObsPerfMetricName.obsDroppedOverflow,
        ObsPerfMetricName.obsFailedFlush,
        ObsPerfMetricName.obsBackpressureCount,
        ObsPerfMetricName.obsDeadLetterDropped,
        ObsPerfMetricName.obsFlushMs,
    ]

    private struct SelfHealthCommitSnapshot: Sendable {
        let droppedOverflow: Int
        let failedFlush: Int
        let backpressure: Int
        let deadLetter: Int
        let slowFlushMs: Double?
    }

    private final class InFlightFlushState: @unchecked Sendable {
        let id: UInt64
        let batch: ObsBatch
        let healthSnapshot: SelfHealthCommitSnapshot
        let doneSemaphore = DispatchSemaphore(value: 0)
        var writeStarted = false
        var completed = false
        var absorbedByTermination = false

        init(id: UInt64, batch: ObsBatch, healthSnapshot: SelfHealthCommitSnapshot) {
            self.id = id
            self.batch = batch
            self.healthSnapshot = healthSnapshot
        }
    }

    private enum AsyncFlushOutcome: Sendable {
        case absorbed
        case succeeded(written: Int, quarantined: Int)
        case failedRetry(attempt: Int, backoff: TimeInterval, errorDescription: String, batchCount: Int)
        case failedDeadLettered(attempt: Int, droppedCount: Int, errorDescription: String, batchCount: Int)
    }

    private final class StagingBox: @unchecked Sendable {
        var batch = ObsBatch()
        var stagedInputBytes = 0
        var totalEnqueuedCount = 0, droppedOverflowCount = 0, backpressureEventsCount = 0
        var peakBufferedCount = 0, droppedShortAudioSpanCount = 0
        var failedFlushCount = 0, deadLetterDroppedCount = 0, consecutiveFailures = 0
        var totalFlushedCount = 0, flushCount = 0
        var lastFlushDurationMs = 0.0, maxFlushDurationMs = 0.0, pendingSlowFlushMs: Double?
        var lastReportedDroppedOverflow = 0, lastReportedFailedFlush = 0
        var lastReportedBackpressure = 0, lastReportedDeadLetter = 0
        var schedulePending = false, immediateFlushPending = false
        var nextRetryAllowedNs: UInt64 = 0
        var nextInFlightId: UInt64 = 0
        var inFlightFlush: InFlightFlushState?
        var isTerminationFlushInProgress = false
        var recentErrors: [ObsRecentErrorEvent] = [], recentSpans: [ObsCompletedSpan] = [], recentSlowOperations: [ObsCompletedSpan] = []

        func recomputeStagedInputBytes() {
            stagedInputBytes = batch.inputEvents.reduce(0) { acc, item in
                acc + item.contentText.utf8.count + (item.previousText?.utf8.count ?? 0)
            }
        }
    }

    private let stagingLock = UnfairLock(), staging = StagingBox()
    private var delayedFlushTask: Task<Void, Never>?, delayedFlushGeneration: UInt64 = 0
    private var isFlushing = false, flushWaiters: [CheckedContinuation<Void, Never>] = []

    private static func roundMs(_ v: Double) -> Double { (v * 1000.0).rounded() / 1000.0 }
    private static func appendRing<T>(_ list: inout [T], _ item: T, cap: Int) {
        list.append(item)
        if list.count > cap { list.removeFirst(list.count - cap) }
    }
    private nonisolated func readRing<T>(_ kp: KeyPath<StagingBox, [T]>, limit: Int, cap: Int) -> [T] {
        let clamped = max(1, min(limit, cap))
        return stagingLock.withLock { Array(staging[keyPath: kp].suffix(clamped).reversed()) }
    }

    public init(
        database: DatabaseManager, sessionId: String = UUID().uuidString.lowercased(),
        flushBatchSize: Int = 20, flushIntervalSeconds: TimeInterval = 8.0, maxBufferedItems: Int = 4096,
        maxConsecutiveFlushFailures: Int = 5,
        baseBackoffSeconds: TimeInterval = 2.0,
        maxBackoffSeconds: TimeInterval = 60.0,
        terminationInFlightWaitSeconds: TimeInterval = 0.25,
        batchWriter: (@Sendable (ObsBatch) throws -> ObsBatchInsertResult)? = nil
    ) {
        self.database = database
        self.sessionId = DataDomainUtil.trimWS(sessionId).isEmpty ? UUID().uuidString.lowercased() : sessionId
        self.flushBatchSize = max(1, flushBatchSize)
        self.flushIntervalSeconds = max(0.05, flushIntervalSeconds)
        self.maxBufferedItems = max(self.flushBatchSize, maxBufferedItems)
        self.maxConsecutiveFlushFailures = max(1, maxConsecutiveFlushFailures)
        self.baseBackoffSeconds = max(0.01, baseBackoffSeconds)
        self.maxBackoffSeconds = max(self.baseBackoffSeconds, maxBackoffSeconds)
        self.terminationInFlightWaitSeconds = max(0.01, terminationInFlightWaitSeconds)
        self.customBatchWriter = batchWriter
        database.attachObservabilityRecorder(self)
    }

    deinit { delayedFlushTask?.cancel() }

    private static func extractTraceId(explicit: String?, meta: [String: String]?, metaJSON: String?) -> String? {
        if let explicit = DataDomainUtil.nonEmpty(explicit) { return explicit }
        if let fromMeta = DataDomainUtil.nonEmpty(meta?["trace_id"]) { return fromMeta }
        guard let raw = metaJSON, raw.contains("\"trace_id\""),
              let data = raw.data(using: .utf8),
              let obj = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
              let tid = obj["trace_id"] as? String
        else { return nil }
        return DataDomainUtil.nonEmpty(tid)
    }

    public nonisolated func recordUIEvent(
        type: ObsUIEventType, entityType: String? = nil, entityId: String? = nil,
        durationMs: Int? = nil, meta: [String: String]? = nil, metaJSON: String? = nil, ts: String? = nil,
        source: String = "native", surface: String = "", controlId: String = "", traceId: String? = nil
    ) {
        let sanitizedMeta = ObsCompactJSON.sanitizeUIEventMetaDictionary(
            ObsSanitizer.sanitizeMetaDictionary(meta), eventType: type.rawValue
        )
        let resolvedMetaJSON = ObsCompactJSON.normalizeUIEventMetaJSON(metaJSON, eventType: type.rawValue)
            ?? ObsCompactJSON.encodeDictionary(sanitizedMeta)
        let resolvedTraceId = Self.extractTraceId(explicit: traceId, meta: sanitizedMeta, metaJSON: resolvedMetaJSON)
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
        recordUIEventInternal(ObsUIEventDraft(
            sessionId: sessionId, ts: eventTS, rawEventType: type.rawValue,
            entityType: entityType, entityId: entityId, durationMs: durationMs,
            metaJSON: resolvedMetaJSON, source: source, surface: surface, controlId: controlId, traceId: resolvedTraceId
        ), recordError: false)
    }

    public nonisolated func recordClick(
        controlId: String,
        surface: String,
        source: String = "native",
        eventType: ObsUIEventType = .uiClick,
        entityType: String? = nil,
        entityId: String? = nil,
        durationMs: Int? = nil,
        trace: ObsTraceContext? = nil,
        meta: [String: String]? = nil,
        ts: String? = nil
    ) {
        recordUIEvent(
            type: eventType,
            entityType: entityType ?? (surface.isEmpty ? nil : surface),
            entityId: entityId ?? (controlId.isEmpty ? nil : controlId),
            durationMs: durationMs,
            meta: ObsCompactJSON.mergingMeta(meta, trace: trace),
            ts: ts,
            source: source,
            surface: surface,
            controlId: controlId,
            traceId: trace?.traceId
        )
    }

    public nonisolated func recordInputEvent(
        surface: String,
        fieldName: String,
        action: String = "submit",
        contentText: String,
        previousText: String? = nil,
        source: String = "native",
        entityType: String = "",
        entityId: String = "",
        trigger: String = "",
        outcome: String = "",
        trace: ObsTraceContext? = nil,
        meta: [String: String]? = nil,
        metaJSON: String? = nil,
        ts: String? = nil
    ) {
        let mergedMeta = ObsCompactJSON.mergingMeta(meta, trace: trace)
        let sanitizedMeta = ObsSanitizer.sanitizeMetaDictionary(mergedMeta)
        let resolvedMetaJSON = ObsCompactJSON.normalizeOptionalMetaJSON(metaJSON)
            ?? ObsCompactJSON.encodeDictionary(sanitizedMeta)
        recordInputEvent(ObsInputEventDraft(
            sessionId: sessionId, ts: ts ?? "",
            source: source, surface: surface, fieldName: fieldName, action: action,
            entityType: entityType, entityId: entityId, trigger: trigger,
            contentText: contentText, previousText: previousText,
            outcome: outcome, metaJSON: resolvedMetaJSON
        ))
    }

    public nonisolated func recordInputEvent(_ draft: ObsInputEventDraft) {
        let cappedContent = ObsSanitizer.capLearningContent(draft.contentText, maxLength: ObsSanitizer.maxInputContentLength)
        let cappedPrev = draft.previousText.map { ObsSanitizer.capLearningContent($0, maxLength: ObsSanitizer.maxInputContentLength) }
        let resolvedHash = DataDomainUtil.nonEmpty(draft.contentHash) ?? ObsSanitizer.sha256Hex(cappedContent)
        let normalizedMeta = ObsCompactJSON.normalizeOptionalMetaJSON(draft.metaJSON)
        let itemBytes = cappedContent.utf8.count + (cappedPrev?.utf8.count ?? 0)
        enqueueStamped(draft, extra: {
            $0.contentText = cappedContent
            $0.previousText = cappedPrev
            $0.contentHash = resolvedHash
            $0.metaJSON = normalizedMeta
        }) { box, item in
            box.batch.inputEvents.append(item)
            box.stagedInputBytes += itemBytes
        }
    }

    public nonisolated func recordAudioEvent(
        action: ObsAudioEventAction,
        playSessionId: String = "",
        source: String = "native",
        skill: String = "",
        barSurface: String = "",
        entityType: String = "",
        entityId: Int64 = 0,
        speakingTurnId: Int64? = nil,
        reviewDrillId: Int64? = nil,
        trackKind: String = "",
        audioTakeId: Int64? = nil,
        audioLocalPath: String = "",
        fromSec: Double? = nil,
        toSec: Double? = nil,
        deltaSec: Double? = nil,
        trackDurationSec: Double? = nil,
        fromRate: Double? = nil,
        toRate: Double? = nil,
        wasPlaying: Bool? = nil,
        trigger: String = "",
        endReason: String = "",
        trace: ObsTraceContext? = nil,
        meta: [String: String]? = nil,
        metaJSON: String? = nil,
        ts: String? = nil
    ) {
        let mergedMeta = ObsCompactJSON.mergingMeta(meta, trace: trace)
        let sanitizedMeta = ObsSanitizer.sanitizeMetaDictionary(mergedMeta)
        let resolvedMetaJSON = ObsCompactJSON.normalizeOptionalMetaJSON(metaJSON)
            ?? ObsCompactJSON.encodeDictionary(sanitizedMeta)
        recordAudioEvent(ObsAudioEventDraft(
            sessionId: sessionId, ts: ts ?? "", playSessionId: playSessionId,
            source: source, skill: skill, barSurface: barSurface,
            entityType: entityType, entityId: entityId,
            speakingTurnId: speakingTurnId, reviewDrillId: reviewDrillId,
            trackKind: trackKind, audioTakeId: audioTakeId, audioLocalPath: audioLocalPath,
            action: action,
            fromSec: fromSec, toSec: toSec, deltaSec: deltaSec,
            trackDurationSec: trackDurationSec, fromRate: fromRate, toRate: toRate,
            wasPlaying: wasPlaying, trigger: trigger, endReason: endReason, metaJSON: resolvedMetaJSON
        ))
    }

    public nonisolated func recordAudioEvent(_ draft: ObsAudioEventDraft) {
        guard !DataDomainUtil.trimWS(draft.action).isEmpty else { return }
        let normalizedMeta = ObsCompactJSON.normalizeOptionalMetaJSON(draft.metaJSON)
        enqueueStamped(draft, extra: { $0.metaJSON = normalizedMeta }) { $0.batch.audioEvents.append($1) }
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
        recordUIEventInternal(draft, recordError: true)
    }

    private nonisolated func recordUIEventInternal(_ draft: ObsUIEventDraft, recordError: Bool) {
        let normalizedMeta = ObsCompactJSON.normalizeUIEventMetaJSON(draft.metaJSON, eventType: draft.eventType)
        if recordError && draft.eventType == ObsUIEventType.uiError.rawValue {
            var source = draft.entityType ?? "ui"
            var code = draft.entityId
            var msg = draft.entityId ?? "UI error"
            if let raw = normalizedMeta {
                if raw.first == "{",
                   let data = raw.data(using: .utf8),
                   let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
                {
                    if let s = obj["source"] as? String, !s.isEmpty { source = s }
                    if let c = (obj["code"] as? String) ?? (obj["error_code"] as? String), !c.isEmpty { code = c }
                    if let m = (obj["message"] as? String) ?? (obj["error"] as? String) ?? (obj["detail"] as? String), !m.isEmpty {
                        msg = m
                    }
                } else {
                    msg = raw
                }
            }
            recordRecentError(
                source: source,
                code: code,
                message: msg,
                ts: draft.ts.isEmpty ? nil : draft.ts
            )
        }
        let resolvedTraceId = Self.extractTraceId(explicit: draft.traceId, meta: nil, metaJSON: normalizedMeta)
        enqueueStamped(draft, extra: {
            $0.metaJSON = normalizedMeta
            $0.traceId = resolvedTraceId
        }) { $0.batch.uiEvents.append($1) }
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

    public nonisolated func recordRecentError(source: String, code: String? = nil, message: String, ts: String? = nil) {
        let entry = ObsRecentErrorEvent(
            ts: DataDomainUtil.nonEmpty(ts) ?? ObsTimestamp.nowISO8601(),
            source: ObsSanitizer.sanitizeText(source, maxLength: 64),
            code: ObsSanitizer.sanitizeOptionalText(code, maxLength: 64),
            message: ObsSanitizer.sanitizeText(message, maxLength: 256)
        )
        stagingLock.withLock { Self.appendRing(&staging.recentErrors, entry, cap: Self.maxRecentErrorEvents) }
    }

    public nonisolated func recentErrorEvents(limit: Int = 20) -> [ObsRecentErrorEvent] { readRing(\.recentErrors, limit: limit, cap: Self.maxRecentErrorEvents) }
    public nonisolated func recentSpans(limit: Int = 30) -> [ObsCompletedSpan] { readRing(\.recentSpans, limit: limit, cap: Self.maxRecentSpans) }
    public nonisolated func recentSlowOperations(limit: Int = 20) -> [ObsCompletedSpan] { readRing(\.recentSlowOperations, limit: limit, cap: Self.maxRecentSlowOperations) }

    public nonisolated func startTrace(
        name: String, kind: ObsSpanKind = .uiAction, metricName: String? = nil,
        attributes: [String: String]? = nil, persistPerfSample: Bool = true, minPersistMs: Double = 0
    ) -> ObsActiveSpan {
        startSpan(name: name, kind: kind, parent: nil, metricName: metricName, attributes: attributes, persistPerfSample: persistPerfSample, minPersistMs: minPersistMs)
    }

    public nonisolated func startSpan(
        name: String, kind: ObsSpanKind, parent: ObsTraceContext? = nil, metricName: String? = nil,
        attributes: [String: String]? = nil, persistPerfSample: Bool = true, minPersistMs: Double = 0
    ) -> ObsActiveSpan {
        ObsActiveSpan(
            context: parent?.child() ?? ObsTraceContext.root(), name: name, kind: kind,
            metricName: metricName, attributes: attributes, persistPerfSample: persistPerfSample,
            minPersistMs: minPersistMs, recorder: self
        )
    }

    private static let humanScaleSessionSpanNames: Set<String> = [
        "review_verification_session",
    ]

    public nonisolated func recordSpan(
        _ span: ObsCompletedSpan, metricName: String? = nil, persistPerfSample: Bool = true, minPersistMs: Double = 0
    ) {
        let isHumanScaleSession = Self.humanScaleSessionSpanNames.contains(span.name)
        let isSlowOrFailed = (!isHumanScaleSession && span.duration_ms >= Self.slowOperationThresholdMs)
            || span.status != ObsSpanStatus.ok.rawValue
        stagingLock.withLock {
            Self.appendRing(&staging.recentSpans, span, cap: Self.maxRecentSpans)
            if isSlowOrFailed { Self.appendRing(&staging.recentSlowOperations, span, cap: Self.maxRecentSlowOperations) }
        }
        guard persistPerfSample, !isHumanScaleSession, span.duration_ms.isFinite, span.duration_ms >= max(0, minPersistMs) else { return }
        let kind = ObsSpanKind(rawValue: span.kind) ?? .custom
        var meta = span.attributes ?? [:]
        meta["trace_id"] = span.trace_id; meta["span_id"] = span.span_id
        if let parentId = span.parent_span_id, !parentId.isEmpty { meta["parent_span_id"] = parentId }
        meta["span_name"] = span.name; meta["span_kind"] = span.kind
        if span.status != ObsSpanStatus.ok.rawValue { meta["status"] = span.status }
        recordPerfSample(kind: kind.defaultPerfSampleKind, metricName: metricName ?? ObsPerfMetricName.spanDurationMs,
                         value: span.duration_ms, unit: "ms", meta: meta, ts: span.started_at)
    }

    public nonisolated func measureSpan<T>(
        _ name: String, kind: ObsSpanKind, metricName: String? = nil, parent: ObsTraceContext? = nil,
        attributes: [String: String]? = nil, persistPerfSample: Bool = true, minPersistMs: Double = 0, _ body: () throws -> T
    ) rethrows -> T {
        let span = startSpan(name: name, kind: kind, parent: parent, metricName: metricName, attributes: attributes, persistPerfSample: persistPerfSample, minPersistMs: minPersistMs)
        do { let res = try body(); _ = span.end(status: .ok); return res }
        catch { _ = span.end(status: .error, attributes: ["error": error.localizedDescription]); throw error }
    }

    public nonisolated func measureAsyncSpan<T>(
        _ name: String, kind: ObsSpanKind, metricName: String? = nil, parent: ObsTraceContext? = nil,
        attributes: [String: String]? = nil, persistPerfSample: Bool = true, minPersistMs: Double = 0, _ body: () async throws -> T
    ) async rethrows -> T {
        let span = startSpan(name: name, kind: kind, parent: parent, metricName: metricName, attributes: attributes, persistPerfSample: persistPerfSample, minPersistMs: minPersistMs)
        do { let res = try await body(); _ = span.end(status: .ok); return res }
        catch { _ = span.end(status: .error, attributes: ["error": error.localizedDescription]); throw error }
    }

    public nonisolated func recordUIEvent(
        type: ObsUIEventType, entityType: String? = nil, entityId: String? = nil,
        durationMs: Int? = nil, trace: ObsTraceContext?, meta: [String: String]? = nil, ts: String? = nil,
        source: String = "native", surface: String = "", controlId: String = ""
    ) {
        recordUIEvent(type: type, entityType: entityType, entityId: entityId, durationMs: durationMs,
                      meta: ObsCompactJSON.mergingMeta(meta, trace: trace), ts: ts,
                      source: source, surface: surface, controlId: controlId, traceId: trace?.traceId)
    }

    public nonisolated func recordScreenImpression(
        screen: String, tab: String? = nil, segment: String? = nil, dwellMs: Int? = nil,
        trace: ObsTraceContext? = nil, extra: [String: String]? = nil
    ) {
        var meta: [String: String] = [:]
        if let tab, !tab.isEmpty { meta["tab"] = tab }
        if let segment, !segment.isEmpty { meta["segment"] = segment }
        recordUIEvent(type: .screenImpression, entityType: "screen", entityId: screen, durationMs: dwellMs,
                      meta: ObsCompactJSON.mergingMeta(meta.isEmpty ? nil : meta, trace: trace, extra: extra))
    }

    public nonisolated func recordFunnelTransition(
        from: ObsFunnelStage, to: ObsFunnelStage, trigger: String, entityId: String? = nil,
        trace: ObsTraceContext? = nil, extra: [String: String]? = nil
    ) {
        recordUIEvent(
            type: .funnelTransition, entityType: "funnel", entityId: entityId ?? "\(from.rawValue)->\(to.rawValue)",
            meta: ObsCompactJSON.mergingMeta(["from": from.rawValue, "to": to.rawValue, "trigger": trigger], trace: trace, extra: extra)
        )
    }

    public nonisolated func recordOptimisticUpdate(
        action: String, entityType: String, entityId: String? = nil, outcome: ObsOptimisticOutcome,
        durationMs: Double? = nil, errorCategory: ObsErrorCategory? = nil, errorMessage: String? = nil,
        trace: ObsTraceContext? = nil, extra: [String: String]? = nil
    ) {
        var base: [String: String] = ["action": action, "outcome": outcome.rawValue]
        if let errorCategory { base["error_category"] = errorCategory.rawValue }
        if let errorMessage, !errorMessage.isEmpty { base["error"] = errorMessage }
        let merged = ObsCompactJSON.mergingMeta(base, trace: trace, extra: extra)
        recordUIEvent(type: .optimisticUpdate, entityType: entityType, entityId: entityId ?? action,
                      durationMs: durationMs.flatMap { $0.isFinite ? Int(max(0, $0).rounded()) : nil }, meta: merged)
        if let durationMs, durationMs.isFinite, durationMs >= 0 {
            let metric = outcome == .rolledBack ? ObsPerfMetricName.optimisticRollbackMs : ObsPerfMetricName.optimisticCommitMs
            recordPerfSample(kind: .fluidity, metricName: metric, value: Self.roundMs(durationMs), unit: "ms", meta: merged)
        }
        if outcome == .rolledBack {
            recordPerfSample(kind: .stability, metricName: ObsPerfMetricName.optimisticRollbackCount, value: 1, unit: "count",
                             meta: ObsCompactJSON.mergingMeta(["action": action, "entity_type": entityType], trace: trace))
            recordRecentError(source: "optimistic:\(entityType)", code: errorCategory?.rawValue ?? ObsErrorCategory.optimisticRollback.rawValue,
                              message: errorMessage ?? "Optimistic update rolled back for \(action)")
        }
    }

    public nonisolated func recordEdgeState(
        kind: ObsEdgeStateKind, screen: String, detail: String? = nil,
        trace: ObsTraceContext? = nil, extra: [String: String]? = nil
    ) {
        var base = ["kind": kind.rawValue, "screen": screen]
        if let detail, !detail.isEmpty { base["detail"] = detail }
        recordUIEvent(type: .edgeState, entityType: "edge_state", entityId: kind.rawValue,
                      meta: ObsCompactJSON.mergingMeta(base, trace: trace, extra: extra))
    }

    public nonisolated func recordErrorAndRecovery(
        category: ObsErrorCategory, source: String, code: String? = nil, message: String,
        recovery: ObsRecoveryAction? = nil, trace: ObsTraceContext? = nil, extra: [String: String]? = nil
    ) {
        var base = ["category": category.rawValue, "source": source, "message": message]
        if let code, !code.isEmpty { base["code"] = code }
        if let recovery { base["recovery"] = recovery.rawValue }
        recordUIEvent(type: recovery != nil ? .errorRecovery : .uiError, entityType: source, entityId: code ?? category.rawValue,
                      meta: ObsCompactJSON.mergingMeta(base, trace: trace, extra: extra))
        if recovery == nil {
            ObsLog.ui.error("[\(source, privacy: .public)] [\(category.rawValue, privacy: .public)] \(ObsSanitizer.sanitizeText(message, maxLength: 256), privacy: .public)")
        }
    }

    public nonisolated func recordNavigationLatency(from: String, to: String, durationMs: Double, trace: ObsTraceContext? = nil) {
        guard durationMs.isFinite, durationMs >= 0 else { return }
        recordPerfSample(kind: .fluidity, metricName: ObsPerfMetricName.navSwitchMs, value: Self.roundMs(durationMs),
                         unit: "ms", meta: ObsCompactJSON.mergingMeta(["from": from, "to": to], trace: trace))
    }

    public nonisolated func recordViewRender(
        view: String, durationMs: Double, minThresholdMs: Double = 16.0,
        trace: ObsTraceContext? = nil, extra: [String: String]? = nil
    ) {
        guard durationMs.isFinite, durationMs >= max(0, minThresholdMs) else { return }
        recordPerfSample(kind: .fluidity, metricName: ObsPerfMetricName.viewRenderMs, value: Self.roundMs(durationMs),
                         unit: "ms", meta: ObsCompactJSON.mergingMeta(["view": view], trace: trace, extra: extra))
    }

    public nonisolated func recordScrollHitch(view: String, durationMs: Double, trace: ObsTraceContext? = nil) {
        guard durationMs.isFinite, durationMs >= 16.0 else { return }
        recordPerfSample(kind: .fluidity, metricName: ObsPerfMetricName.scrollHitchMs, value: Self.roundMs(durationMs),
                         unit: "ms", meta: ObsCompactJSON.mergingMeta(["view": view], trace: trace))
    }

    public nonisolated func recordCaptureStage(
        stage: ObsCaptureStage, durationMs: Double, runId: String? = nil, pageKind: String? = nil,
        attemptGroupId: String? = nil, trace: ObsTraceContext? = nil, extra: [String: String]? = nil
    ) {
        guard durationMs.isFinite, durationMs >= 0 else { return }
        var base = ["stage": stage.rawValue]
        if let runId, !runId.isEmpty { base["run_id"] = runId }
        if let pageKind, !pageKind.isEmpty { base["page_kind"] = pageKind }
        if let attemptGroupId, !attemptGroupId.isEmpty { base["attempt_group_id"] = attemptGroupId }
        recordPerfSample(kind: .capture, metricName: stage.metricName, value: Self.roundMs(durationMs),
                         unit: "ms", meta: ObsCompactJSON.mergingMeta(base, trace: trace, extra: extra))
    }

    public nonisolated func recordCaptureDedup(
        outcome: ObsDedupOutcome, pageKind: String, fingerprint: String? = nil, matchKind: String? = nil,
        checkMs: Double? = nil, trace: ObsTraceContext? = nil, extra: [String: String]? = nil
    ) {
        var base = ["outcome": outcome.rawValue, "page_kind": pageKind]
        if let matchKind, !matchKind.isEmpty { base["match_kind"] = matchKind }
        let merged = ObsCompactJSON.mergingMeta(base, trace: trace, extra: extra)
        recordUIEvent(type: .captureDedup, entityType: pageKind, entityId: fingerprint ?? outcome.rawValue,
                      durationMs: checkMs.flatMap { $0.isFinite ? Int(max(0, $0).rounded()) : nil }, meta: merged)
        if let checkMs, checkMs.isFinite, checkMs >= 0 {
            recordCaptureStage(stage: .dedupCheck, durationMs: checkMs, pageKind: pageKind, trace: trace, extra: base)
        }
        if outcome == .skippedDuplicate || outcome == .rejectedLowerQuality {
            recordPerfSample(kind: .capture, metricName: ObsPerfMetricName.captureDupSuppressedCount, value: 1, unit: "count", meta: merged)
        } else if outcome == .upgradedInPlace {
            recordPerfSample(kind: .capture, metricName: ObsPerfMetricName.captureUpgradeCount, value: 1, unit: "count", meta: merged)
        }
    }

    public nonisolated func recordDatabaseQuery(
        operation: String, durationMs: Double, isTransaction: Bool = false,
        slowThresholdMs: Double = 100.0, trace: ObsTraceContext? = nil
    ) {
        guard durationMs.isFinite, durationMs >= 0 else { return }
        if isTransaction {
            ObsQueryRuntimeTracker.shared.recordTransaction(durationMs: durationMs, label: operation, slowThresholdMs: slowThresholdMs, traceId: trace?.traceId)
        } else {
            ObsQueryRuntimeTracker.shared.recordQuery(durationMs: durationMs, sql: operation, slowThresholdMs: slowThresholdMs, traceId: trace?.traceId)
        }
        let rounded = Self.roundMs(durationMs), meta = ObsCompactJSON.mergingMeta(["op": operation], trace: trace)
        recordPerfSample(kind: .database, metricName: isTransaction ? ObsPerfMetricName.dbTransactionMs : ObsPerfMetricName.dbQueryMs,
                         value: rounded, unit: "ms", meta: meta)
        if durationMs >= slowThresholdMs {
            recordPerfSample(kind: .cpu, metricName: ObsPerfMetricName.slowQueryMs, value: rounded, unit: "ms", meta: meta)
        }
    }

    public nonisolated func recordSlowQuerySample(
        operation: String, durationMs: Double, trace: ObsTraceContext? = nil
    ) {
        guard durationMs.isFinite, durationMs >= 0 else { return }
        let rounded = Self.roundMs(durationMs)
        let meta = ObsCompactJSON.mergingMeta(["op": ObsSanitizer.sanitizeText(operation, maxLength: 160)], trace: trace)
        recordPerfSample(kind: .cpu, metricName: ObsPerfMetricName.slowQueryMs, value: rounded, unit: "ms", meta: meta)
    }

    public nonisolated func recordBusyRetrySample(rc: Int32, attempt: Int, operation: String) {
        let meta: [String: String] = [
            "rc": "\(rc)",
            "attempt": "\(attempt)",
            "op": ObsSanitizer.sanitizeText(operation, maxLength: 160),
        ]
        recordPerfSample(kind: .database, metricName: ObsPerfMetricName.dbBusyRetries, value: 1, unit: "count", meta: meta)
    }

    public nonisolated func recordSQLiteCacheHitRatesSnapshot() {
        let snap = ObsQueryRuntimeTracker.shared.snapshot()
        for cache in snap.caches where cache.cache_name == "prepared_statement" || cache.cache_name == "read_cache" {
            recordCacheHitRate(cacheName: cache.cache_name, hits: cache.hits, misses: cache.misses, evictions: cache.evictions)
        }
    }

    public nonisolated func recordCacheHitRate(cacheName: String, hits: Int64, misses: Int64, evictions: Int64 = 0) {
        let clampedHits = max(0, hits), clampedMisses = max(0, misses), total = clampedHits + clampedMisses
        guard total > 0 else { return }
        let rate = ((Double(clampedHits) / Double(total)) * 10_000.0).rounded() / 10_000.0
        let metric: String = switch cacheName {
        case "prepared_statement": ObsPerfMetricName.preparedStmtHitRate
        case "read_cache": ObsPerfMetricName.readCacheHitRate
        case "media_cache": ObsPerfMetricName.mediaCacheHitRate
        default: "\(cacheName)_hit_rate"
        }
        var meta = ["hits": "\(clampedHits)", "misses": "\(clampedMisses)"]
        if evictions > 0 { meta["evictions"] = "\(evictions)" }
        recordPerfSample(kind: .cache, metricName: metric, value: rate, unit: "ratio", meta: meta)
    }

    public nonisolated func recordWALCheckpoint(result: WALCheckpointResult, durationMs: Double) {
        guard durationMs.isFinite, durationMs >= 0 else { return }
        recordPerfSample(
            kind: .database, metricName: ObsPerfMetricName.dbCheckpointMs, value: Self.roundMs(durationMs), unit: "ms",
            meta: ["busy": "\(result.busy)", "log_frames": "\(result.log_frames)", "checkpointed_frames": "\(result.checkpointed_frames)",
                   "wal_before": "\(result.wal_bytes_before)", "wal_after": "\(result.wal_bytes_after)"]
        )
        recordPerfSample(kind: .disk, metricName: "db_wal_bytes", value: Double(result.wal_bytes_after), unit: "bytes")
    }

    public nonisolated func recordSelfHealthIfNeeded() {
        stagingLock.withLock {
            _ = stageSelfHealthLocked()
        }
    }

    @discardableResult
    private nonisolated func stageSelfHealthLocked() -> SelfHealthCommitSnapshot {
        let curOverflow = staging.droppedOverflowCount
        let curFailed = staging.failedFlushCount
        let curBackpressure = staging.backpressureEventsCount
        let curDeadLetter = staging.deadLetterDroppedCount
        let dOver = max(0, curOverflow - staging.lastReportedDroppedOverflow)
        let dFail = max(0, curFailed - staging.lastReportedFailedFlush)
        let dBack = max(0, curBackpressure - staging.lastReportedBackpressure)
        let dDead = max(0, curDeadLetter - staging.lastReportedDeadLetter)
        let slowFlush = staging.pendingSlowFlushMs
        let snapshot = SelfHealthCommitSnapshot(
            droppedOverflow: curOverflow,
            failedFlush: curFailed,
            backpressure: curBackpressure,
            deadLetter: curDeadLetter,
            slowFlushMs: slowFlush
        )
        guard dOver > 0 || dFail > 0 || dBack > 0 || dDead > 0 || slowFlush != nil else {
            return snapshot
        }
        let now = ObsTimestamp.nowISO8601()
        func replaceStabilityMetric(_ metric: String, value: Double, unit: String, metaJSON: String? = nil) {
            staging.batch.perfSamples.removeAll {
                $0.sampleKind == ObsPerfSampleKind.stability.rawValue && $0.metricName == metric
            }
            staging.batch.perfSamples.append(ObsPerfSampleDraft(
                sessionId: sessionId, ts: now, sampleKind: .stability, metricName: metric,
                value: value, unit: unit, metaJSON: metaJSON
            ))
        }
        if dOver > 0 {
            replaceStabilityMetric(
                ObsPerfMetricName.obsDroppedOverflow, value: Double(dOver), unit: "count",
                metaJSON: ObsCompactJSON.encodeDictionary(["total_dropped": "\(curOverflow)"])
            )
        }
        if dFail > 0 {
            replaceStabilityMetric(
                ObsPerfMetricName.obsFailedFlush, value: Double(dFail), unit: "count",
                metaJSON: ObsCompactJSON.encodeDictionary(["total_failed": "\(curFailed)"])
            )
        }
        if dBack > 0 {
            replaceStabilityMetric(
                ObsPerfMetricName.obsBackpressureCount, value: Double(dBack), unit: "count",
                metaJSON: ObsCompactJSON.encodeDictionary(["total_backpressure": "\(curBackpressure)"])
            )
        }
        if dDead > 0 {
            replaceStabilityMetric(
                ObsPerfMetricName.obsDeadLetterDropped, value: Double(dDead), unit: "count",
                metaJSON: ObsCompactJSON.encodeDictionary(["total_dead_letter": "\(curDeadLetter)"])
            )
        }
        if let flushMs = slowFlush {
            replaceStabilityMetric(ObsPerfMetricName.obsFlushMs, value: flushMs, unit: "ms")
        }
        enforceBufferCapLocked()
        return snapshot
    }

    private nonisolated func acknowledgeSelfHealthLocked(_ snapshot: SelfHealthCommitSnapshot) {
        if snapshot.droppedOverflow > staging.lastReportedDroppedOverflow {
            staging.lastReportedDroppedOverflow = snapshot.droppedOverflow
        }
        if snapshot.failedFlush > staging.lastReportedFailedFlush {
            staging.lastReportedFailedFlush = snapshot.failedFlush
        }
        if snapshot.backpressure > staging.lastReportedBackpressure {
            staging.lastReportedBackpressure = snapshot.backpressure
        }
        if snapshot.deadLetter > staging.lastReportedDeadLetter {
            staging.lastReportedDeadLetter = snapshot.deadLetter
        }
        if let reportedSlow = snapshot.slowFlushMs,
           let currentPending = staging.pendingSlowFlushMs,
           currentPending <= reportedSlow
        {
            staging.pendingSlowFlushMs = nil
        }
    }

    @discardableResult
    public func flushNow() async -> Int {
        cancelDelayedFlushTask()
        return await performFlush(waitForInFlight: true)
    }

    @discardableResult
    public nonisolated func flushSynchronouslyForTermination(includeSQLiteCacheHitRates: Bool = true) -> Int {
        if includeSQLiteCacheHitRates {
            recordSQLiteCacheHitRatesSnapshot()
        }
        let activeInFlight: InFlightFlushState? = stagingLock.withLock {
            staging.isTerminationFlushInProgress = true
            return staging.inFlightFlush
        }
        defer {
            stagingLock.withLock { staging.isTerminationFlushInProgress = false }
        }

        if let activeInFlight {
            let waitResult = activeInFlight.doneSemaphore.wait(timeout: .now() + terminationInFlightWaitSeconds)
            if waitResult == .timedOut {
                let stillWritingCount: Int? = stagingLock.withLock {
                    if !activeInFlight.completed && !activeInFlight.writeStarted {
                        activeInFlight.absorbedByTermination = true
                        if staging.inFlightFlush === activeInFlight {
                            staging.inFlightFlush = nil
                        }
                        requeueLocked(activeInFlight.batch, backoffSeconds: nil, nowNs: 0)
                        return nil
                    }
                    return activeInFlight.completed ? nil : activeInFlight.batch.totalCount
                }
                if let stillWritingCount {
                    ObsLog.observability.error(
                        "Synchronous termination flush timed out waiting for active in-flight write (batch=\(stillWritingCount)); proceeding with remaining staged records."
                    )
                }
            }
        }

        let (batch, healthSnapshot): (ObsBatch, SelfHealthCommitSnapshot) = stagingLock.withLock {
            let snap = stageSelfHealthLocked()
            let drained = staging.batch
            staging.batch = ObsBatch()
            staging.stagedInputBytes = 0
            staging.schedulePending = false
            staging.immediateFlushPending = false
            return (drained, snap)
        }
        guard !batch.isEmpty else { return 0 }

        do {
            let result = try executeBatchWrite(batch)
            stagingLock.withLock {
                acknowledgeSelfHealthLocked(healthSnapshot)
                staging.totalFlushedCount += result.writtenCount
                staging.flushCount += 1
                staging.consecutiveFailures = 0
                staging.nextRetryAllowedNs = 0
                if result.quarantinedCount > 0 {
                    staging.deadLetterDroppedCount += result.quarantinedCount
                }
            }
            if result.quarantinedCount > 0 {
                recordQuarantineIfNeeded(result)
            }
            return result.writtenCount
        } catch {
            let errDesc = ObsSanitizer.sanitizeText(error.localizedDescription, maxLength: 256)
            stagingLock.withLock {
                staging.failedFlushCount += 1
                staging.consecutiveFailures += 1
            }
            ObsLog.observability.error(
                "Synchronous termination flush failed; dropping unpersisted batch (total=\(batch.totalCount), ui=\(batch.uiEvents.count), input=\(batch.inputEvents.count), audio_spans=\(batch.audioSpans.count), audio_events=\(batch.audioEvents.count), capture_runs=\(batch.captureRuns.count), perf=\(batch.perfSamples.count)): \(errDesc, privacy: .public)"
            )
            recordRecentError(source: "observability_recorder", code: "termination_flush_failed", message: errDesc)
            return 0
        }
    }

    public func stats() -> ObservabilityRecorderStats {
        let s = stagingLock.withLock {
            (buffered: staging.batch.totalCount, totalFlushed: staging.totalFlushedCount, flushes: staging.flushCount,
             overflow: staging.droppedOverflowCount, shortSpans: staging.droppedShortAudioSpanCount,
             failed: staging.failedFlushCount, enqueued: staging.totalEnqueuedCount,
             backpressure: staging.backpressureEventsCount, peak: staging.peakBufferedCount,
             lastMs: staging.lastFlushDurationMs, maxMs: staging.maxFlushDurationMs,
             spans: staging.recentSpans.count, deadLetter: staging.deadLetterDroppedCount)
        }
        return ObservabilityRecorderStats(
            buffered_count: s.buffered, total_flushed_count: s.totalFlushed, flush_count: s.flushes,
            dropped_overflow_count: s.overflow, dropped_short_audio_span_count: s.shortSpans,
            failed_flush_count: s.failed, is_timer_scheduled: delayedFlushTask != nil,
            total_enqueued_count: s.enqueued, backpressure_events_count: s.backpressure, peak_buffered_count: s.peak,
            last_flush_duration_ms: Self.roundMs(s.lastMs), max_flush_duration_ms: Self.roundMs(s.maxMs),
            recent_spans_count: s.spans, dead_letter_dropped_count: s.deadLetter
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
            let shouldFlushImmediately = (count >= flushBatchSize || staging.stagedInputBytes >= Self.eagerInputFlushBytesThreshold) && !inBackoff
            if shouldFlushImmediately {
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

    private nonisolated static func isStabilitySample(_ sample: ObsPerfSampleDraft) -> Bool {
        sample.sampleKind == ObsPerfSampleKind.stability.rawValue
    }

    private nonisolated static func nonSelfHealthRowCount(in batch: ObsBatch) -> Int {
        let nonSelfHealthPerf = batch.perfSamples.reduce(0) { acc, sample in
            let isSynthesizedSelfHealth = isStabilitySample(sample)
                && recorderSelfHealthAllMetrics.contains(sample.metricName)
            return acc + (isSynthesizedSelfHealth ? 0 : 1)
        }
        return batch.uiEvents.count
            + batch.inputEvents.count
            + batch.audioSpans.count
            + batch.audioEvents.count
            + batch.captureRuns.count
            + nonSelfHealthPerf
    }

    private nonisolated static func coalesceStabilitySamples(_ samples: [ObsPerfSampleDraft]) -> [ObsPerfSampleDraft] {
        guard samples.count > 1 else { return samples }
        var order: [String] = []
        var byMetric: [String: ObsPerfSampleDraft] = [:]
        order.reserveCapacity(samples.count)
        byMetric.reserveCapacity(samples.count)
        for sample in samples {
            if let existing = byMetric[sample.metricName] {
                let mergedValue: Double
                if recorderSelfHealthCounterMetrics.contains(sample.metricName) {
                    mergedValue = max(existing.value, sample.value)
                } else if sample.unit == "count" {
                    mergedValue = existing.value + sample.value
                } else {
                    mergedValue = max(existing.value, sample.value)
                }
                let useIncomingMeta = sample.ts >= existing.ts
                let latestTS = useIncomingMeta ? sample.ts : existing.ts
                let latestMeta = useIncomingMeta ? (sample.metaJSON ?? existing.metaJSON) : (existing.metaJSON ?? sample.metaJSON)
                byMetric[sample.metricName] = ObsPerfSampleDraft(
                    sessionId: sample.sessionId.isEmpty ? existing.sessionId : sample.sessionId,
                    ts: latestTS,
                    sampleKind: .stability,
                    metricName: sample.metricName,
                    value: mergedValue,
                    unit: sample.unit,
                    metaJSON: latestMeta
                )
            } else {
                order.append(sample.metricName)
                byMetric[sample.metricName] = sample
            }
        }
        return order.compactMap { byMetric[$0] }
    }

    private nonisolated func enforceBufferCapLocked() {
        guard staging.batch.totalCount > maxBufferedItems else { return }

        var regularPerf: [ObsPerfSampleDraft] = []
        var stabilityPerf: [ObsPerfSampleDraft] = []
        regularPerf.reserveCapacity(staging.batch.perfSamples.count)
        for sample in staging.batch.perfSamples {
            if Self.isStabilitySample(sample) {
                stabilityPerf.append(sample)
            } else {
                regularPerf.append(sample)
            }
        }
        var coalescedStability = Self.coalesceStabilitySamples(stabilityPerf)

        let nonPerfCount = staging.batch.uiEvents.count
            + staging.batch.inputEvents.count
            + staging.batch.audioSpans.count
            + staging.batch.audioEvents.count
            + staging.batch.captureRuns.count
        var overflow = (nonPerfCount + regularPerf.count + coalescedStability.count) - maxBufferedItems
        if overflow <= 0 {
            staging.batch.perfSamples = regularPerf + coalescedStability
            return
        }

        staging.droppedOverflowCount += overflow
        staging.backpressureEventsCount += 1

        func trim<T>(_ items: inout [T]) {
            guard overflow > 0, !items.isEmpty else { return }
            let drop = min(overflow, items.count)
            items.removeFirst(drop)
            overflow -= drop
        }

        // Trim regular telemetry arrays first so stability self-health samples survive overflow.
        trim(&regularPerf)
        trim(&staging.batch.uiEvents)
        trim(&staging.batch.audioSpans)
        trim(&staging.batch.audioEvents)
        let inputCountBefore = staging.batch.inputEvents.count
        trim(&staging.batch.inputEvents)
        if staging.batch.inputEvents.count != inputCountBefore {
            staging.recomputeStagedInputBytes()
        }
        trim(&staging.batch.captureRuns)

        // Only trim stability samples if they alone exceed maxBufferedItems, preserving
        // recorder self-health metrics inside the reserved stability quota last.
        if overflow > 0 && !coalescedStability.isEmpty {
            let quota = min(Self.reservedStabilityQuota, maxBufferedItems)
            var nonSelfHealth: [ObsPerfSampleDraft] = []
            var selfHealth: [ObsPerfSampleDraft] = []
            for sample in coalescedStability {
                if Self.recorderSelfHealthAllMetrics.contains(sample.metricName) {
                    selfHealth.append(sample)
                } else {
                    nonSelfHealth.append(sample)
                }
            }
            trim(&nonSelfHealth)
            if overflow > 0 {
                let maxSelfHealth = min(quota, maxBufferedItems)
                if selfHealth.count > maxSelfHealth {
                    let extraDrop = min(overflow, selfHealth.count - maxSelfHealth)
                    selfHealth.removeFirst(extraDrop)
                    overflow -= extraDrop
                }
                trim(&selfHealth)
            }
            coalescedStability = nonSelfHealth + selfHealth
        }

        staging.batch.perfSamples = regularPerf + coalescedStability
    }

    private nonisolated func requeueLocked(_ failed: ObsBatch, backoffSeconds: TimeInterval?, nowNs: UInt64) {
        func prepend<T>(_ dst: inout [T], _ src: [T]) { if !src.isEmpty { dst.insert(contentsOf: src, at: 0) } }
        prepend(&staging.batch.uiEvents, failed.uiEvents)
        prepend(&staging.batch.inputEvents, failed.inputEvents)
        prepend(&staging.batch.audioSpans, failed.audioSpans)
        prepend(&staging.batch.audioEvents, failed.audioEvents)
        prepend(&staging.batch.captureRuns, failed.captureRuns)
        prepend(&staging.batch.perfSamples, failed.perfSamples)
        staging.recomputeStagedInputBytes()
        enforceBufferCapLocked()
        if let backoffSeconds, backoffSeconds > 0 {
            let delayNs = UInt64(backoffSeconds * 1_000_000_000.0)
            staging.nextRetryAllowedNs = nowNs &+ delayNs
            staging.schedulePending = true
            staging.immediateFlushPending = false
        }
    }

    private nonisolated func executeBatchWrite(_ batch: ObsBatch) throws -> ObsBatchInsertResult {
        if let customBatchWriter {
            return try customBatchWriter(batch)
        }
        return try database.insertObservabilityBatchDetailed(batch)
    }

    private nonisolated func recordQuarantineIfNeeded(_ result: ObsBatchInsertResult) {
        guard result.quarantinedCount > 0 else { return }
        let tables = Array(Set(result.quarantinedRows.map(\.table))).sorted().joined(separator: ",")
        let firstReason = result.quarantinedRows.first?.reason ?? "constraint violation"
        let msg = ObsSanitizer.sanitizeText(
            "quarantined \(result.quarantinedCount) row(s) in [\(tables)]: \(firstReason)",
            maxLength: 256
        )
        recordRecentError(source: "observability_recorder", code: "row_quarantined", message: msg)
    }

    private nonisolated func nextBackoffDelaySeconds(consecutiveFailures: Int) -> TimeInterval {
        let exponent = Double(min(max(0, consecutiveFailures - 1), 5))
        return min(maxBackoffSeconds, baseBackoffSeconds * pow(2.0, exponent))
    }

    private nonisolated func runInFlightWrite(_ inFlight: InFlightFlushState) -> AsyncFlushOutcome {
        defer { inFlight.doneSemaphore.signal() }
        let canProceed: Bool = stagingLock.withLock {
            if inFlight.absorbedByTermination {
                inFlight.completed = true
                if staging.inFlightFlush === inFlight { staging.inFlightFlush = nil }
                return false
            }
            inFlight.writeStarted = true
            return true
        }
        guard canProceed else { return .absorbed }

        let flushStartNs = RuntimePerfSampler.monotonicUptimeNanoseconds()
        do {
            let result = try executeBatchWrite(inFlight.batch)
            let flushEndNs = RuntimePerfSampler.monotonicUptimeNanoseconds()
            let flushMs = Double(flushEndNs >= flushStartNs ? (flushEndNs - flushStartNs) : 0) / 1_000_000.0
            stagingLock.withLock {
                acknowledgeSelfHealthLocked(inFlight.healthSnapshot)
                staging.lastFlushDurationMs = flushMs
                if flushMs > staging.maxFlushDurationMs { staging.maxFlushDurationMs = flushMs }
                if flushMs >= Self.slowFlushThresholdMs {
                    let roundedMs = (flushMs * 1000.0).rounded() / 1000.0
                    staging.pendingSlowFlushMs = max(staging.pendingSlowFlushMs ?? 0, roundedMs)
                }
                staging.consecutiveFailures = 0
                staging.nextRetryAllowedNs = 0
                staging.totalFlushedCount += result.writtenCount
                staging.flushCount += 1
                if result.quarantinedCount > 0 {
                    staging.deadLetterDroppedCount += result.quarantinedCount
                }
                inFlight.completed = true
                if staging.inFlightFlush === inFlight { staging.inFlightFlush = nil }
            }
            if result.quarantinedCount > 0 {
                recordQuarantineIfNeeded(result)
            }
            return .succeeded(written: result.writtenCount, quarantined: result.quarantinedCount)
        } catch {
            let errDesc = ObsSanitizer.sanitizeText(error.localizedDescription, maxLength: 256)
            let nowNs = RuntimePerfSampler.monotonicUptimeNanoseconds()
            return stagingLock.withLock {
                staging.failedFlushCount += 1
                staging.consecutiveFailures += 1
                let attempt = staging.consecutiveFailures
                inFlight.completed = true
                if staging.inFlightFlush === inFlight { staging.inFlightFlush = nil }

                if attempt >= maxConsecutiveFlushFailures {
                    let droppedCount = Self.nonSelfHealthRowCount(in: inFlight.batch)
                    staging.deadLetterDroppedCount += droppedCount
                    staging.consecutiveFailures = 0
                    staging.nextRetryAllowedNs = 0
                    staging.schedulePending = false
                    staging.immediateFlushPending = false
                    return .failedDeadLettered(
                        attempt: attempt, droppedCount: droppedCount,
                        errorDescription: errDesc, batchCount: inFlight.batch.totalCount
                    )
                } else {
                    let backoff = nextBackoffDelaySeconds(consecutiveFailures: attempt)
                    requeueLocked(inFlight.batch, backoffSeconds: backoff, nowNs: nowNs)
                    return .failedRetry(
                        attempt: attempt, backoff: backoff,
                        errorDescription: errDesc, batchCount: inFlight.batch.totalCount
                    )
                }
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
            let inFlight: InFlightFlushState? = stagingLock.withLock {
                guard !staging.isTerminationFlushInProgress else { return nil }
                let healthSnapshot = stageSelfHealthLocked()
                let batch = staging.batch
                guard !batch.isEmpty else { return nil }
                staging.batch = ObsBatch()
                staging.stagedInputBytes = 0
                staging.schedulePending = false
                staging.immediateFlushPending = false
                staging.nextInFlightId &+= 1
                let state = InFlightFlushState(id: staging.nextInFlightId, batch: batch, healthSnapshot: healthSnapshot)
                staging.inFlightFlush = state
                return state
            }
            guard let inFlight else { return totalWritten }

            let db = self.database
            let outcome: AsyncFlushOutcome
            do {
                outcome = try await db.performAsync(qos: .utility) { _ in
                    self.runInFlightWrite(inFlight)
                }
            } catch {
                return totalWritten
            }

            switch outcome {
            case .absorbed:
                return totalWritten
            case .succeeded(let written, _):
                totalWritten += written
                let (terminating, remaining, remainingInputBytes) = stagingLock.withLock {
                    (staging.isTerminationFlushInProgress, staging.batch.totalCount, staging.stagedInputBytes)
                }
                if terminating { return totalWritten }
                if remaining >= flushBatchSize || remainingInputBytes >= Self.eagerInputFlushBytesThreshold { continue }
                if remaining > 0 { armCoalescedTimerIfNeeded() }
                return totalWritten
            case .failedRetry(let attempt, let backoff, let errDesc, let batchCount):
                ObsLog.observability.error(
                    "ObservabilityRecorder flush failed (attempt=\(attempt)/\(self.maxConsecutiveFlushFailures), backoff=\(Int(backoff))s, batch=\(batchCount)): \(errDesc, privacy: .public)"
                )
                recordRecentError(
                    source: "observability_recorder",
                    code: "flush_failed",
                    message: "attempt \(attempt)/\(maxConsecutiveFlushFailures), backoff \(Int(backoff))s: \(errDesc)"
                )
                if !stagingLock.withLock({ staging.isTerminationFlushInProgress }) {
                    armCoalescedTimerIfNeeded(delayOverrideSeconds: backoff)
                }
                return totalWritten
            case .failedDeadLettered(let attempt, let droppedCount, let errDesc, let batchCount):
                ObsLog.observability.error(
                    "ObservabilityRecorder dead-lettered stalled batch after \(attempt) consecutive failures (dropped=\(droppedCount), batch=\(batchCount)): \(errDesc, privacy: .public)"
                )
                recordRecentError(
                    source: "observability_recorder",
                    code: "flush_retry_limit_exceeded",
                    message: "dead-lettered \(droppedCount) item(s) after \(attempt) failures: \(errDesc)"
                )
                let (terminating, hasRemaining) = stagingLock.withLock {
                    (staging.isTerminationFlushInProgress, !staging.batch.isEmpty)
                }
                if !terminating && hasRemaining {
                    armCoalescedTimerIfNeeded()
                }
                return totalWritten
            }
        }
    }
}
