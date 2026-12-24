import Foundation
import os

public struct ObservabilityRecorderStats: Codable, Equatable, Hashable, Sendable {
    public let buffered_count, total_flushed_count, flush_count, dropped_overflow_count: Int
    public let dropped_short_audio_span_count, failed_flush_count: Int
    public let is_timer_scheduled: Bool
    public let total_enqueued_count, backpressure_events_count, peak_buffered_count: Int
    public let last_flush_duration_ms, max_flush_duration_ms: Double
    public let recent_spans_count: Int

    public init(
        buffered_count: Int, total_flushed_count: Int, flush_count: Int, dropped_overflow_count: Int,
        dropped_short_audio_span_count: Int, failed_flush_count: Int, is_timer_scheduled: Bool,
        total_enqueued_count: Int = 0, backpressure_events_count: Int = 0, peak_buffered_count: Int = 0,
        last_flush_duration_ms: Double = 0, max_flush_duration_ms: Double = 0, recent_spans_count: Int = 0
    ) {
        (self.buffered_count, self.total_flushed_count, self.flush_count, self.dropped_overflow_count) =
            (buffered_count, total_flushed_count, flush_count, dropped_overflow_count)
        (self.dropped_short_audio_span_count, self.failed_flush_count, self.is_timer_scheduled) =
            (dropped_short_audio_span_count, failed_flush_count, is_timer_scheduled)
        (self.total_enqueued_count, self.backpressure_events_count, self.peak_buffered_count) =
            (total_enqueued_count, backpressure_events_count, peak_buffered_count)
        (self.last_flush_duration_ms, self.max_flush_duration_ms, self.recent_spans_count) =
            (last_flush_duration_ms, max_flush_duration_ms, recent_spans_count)
    }
}

public actor ObservabilityRecorder {
    public nonisolated let sessionId: String
    private let flushBatchSize: Int, maxBufferedItems: Int, flushIntervalSeconds: TimeInterval, database: DatabaseManager
    private static let maxRecentErrorEvents = 30, maxRecentSpans = 64, maxRecentSlowOperations = 32
    private static let slowOperationThresholdMs = 50.0, slowFlushThresholdMs = 25.0
    private static let maxBackoffSeconds: TimeInterval = 60.0, baseBackoffSeconds: TimeInterval = 2.0
    private static let eagerInputFlushBytesThreshold = 64_000

    private final class StagingBox: @unchecked Sendable {
        var batch = ObsBatch()
        var stagedInputBytes = 0
        var totalEnqueuedCount = 0, droppedOverflowCount = 0, backpressureEventsCount = 0
        var peakBufferedCount = 0, droppedShortAudioSpanCount = 0
        var schedulePending = false, immediateFlushPending = false
        var nextRetryAllowedNs: UInt64 = 0
        var recentErrors: [ObsRecentErrorEvent] = [], recentSpans: [ObsCompletedSpan] = [], recentSlowOperations: [ObsCompletedSpan] = []

        func recomputeStagedInputBytes() {
            stagedInputBytes = batch.inputEvents.reduce(0) { acc, item in
                acc + item.contentText.utf8.count + (item.previousText?.utf8.count ?? 0)
            }
        }
    }

    private let stagingLock = OSAllocatedUnfairLock<StagingBox>(initialState: StagingBox())
    private var delayedFlushTask: Task<Void, Never>?, delayedFlushGeneration: UInt64 = 0
    private var isFlushing = false, flushWaiters: [CheckedContinuation<Void, Never>] = []
    private var consecutiveFailures = 0, totalFlushedCount = 0, flushCount = 0, failedFlushCount = 0
    private var lastFlushDurationMs = 0.0, maxFlushDurationMs = 0.0, pendingSlowFlushMs: Double?
    private var lastReportedDroppedOverflow = 0, lastReportedFailedFlush = 0, lastReportedBackpressure = 0

    private static func roundMs(_ v: Double) -> Double { (v * 1000.0).rounded() / 1000.0 }
    private static func appendRing<T>(_ list: inout [T], _ item: T, cap: Int) {
        list.append(item)
        if list.count > cap { list.removeFirst(list.count - cap) }
    }
    private nonisolated func readRing<T>(_ kp: KeyPath<StagingBox, [T]>, limit: Int, cap: Int) -> [T] {
        let clamped = max(1, min(limit, cap))
        return stagingLock.withLockUnchecked { Array($0[keyPath: kp].suffix(clamped).reversed()) }
    }

    public init(
        database: DatabaseManager, sessionId: String = UUID().uuidString.lowercased(),
        flushBatchSize: Int = 20, flushIntervalSeconds: TimeInterval = 8.0, maxBufferedItems: Int = 4096
    ) {
        self.database = database
        self.sessionId = DataDomainUtil.trimWS(sessionId).isEmpty ? UUID().uuidString.lowercased() : sessionId
        self.flushBatchSize = max(1, flushBatchSize)
        self.flushIntervalSeconds = max(0.05, flushIntervalSeconds)
        self.maxBufferedItems = max(self.flushBatchSize, maxBufferedItems)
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
        ), recordError: false, metaAlreadyNormalized: true)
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
        recordInputEventInternal(ObsInputEventDraft(
            sessionId: sessionId, ts: ts ?? "",
            source: source, surface: surface, fieldName: fieldName, action: action,
            entityType: entityType, entityId: entityId, trigger: trigger,
            contentText: contentText, previousText: previousText,
            outcome: outcome, metaJSON: resolvedMetaJSON
        ), metaAlreadyNormalized: true)
    }

    public nonisolated func recordInputEvent(_ draft: ObsInputEventDraft) {
        recordInputEventInternal(draft, metaAlreadyNormalized: false)
    }

    private nonisolated func recordInputEventInternal(_ draft: ObsInputEventDraft, metaAlreadyNormalized: Bool) {
        let cappedContent = ObsSanitizer.capLearningContent(draft.contentText, maxLength: ObsSanitizer.maxInputContentLength)
        let cappedPrev = draft.previousText.map { ObsSanitizer.capLearningContent($0, maxLength: ObsSanitizer.maxInputContentLength) }
        let resolvedHash = DataDomainUtil.nonEmpty(draft.contentHash) ?? ObsSanitizer.sha256Hex(cappedContent)
        let normalizedMeta = metaAlreadyNormalized ? draft.metaJSON : ObsCompactJSON.normalizeOptionalMetaJSON(draft.metaJSON)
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
        recordAudioEventInternal(ObsAudioEventDraft(
            sessionId: sessionId, ts: ts ?? "", playSessionId: playSessionId,
            source: source, skill: skill, barSurface: barSurface,
            entityType: entityType, entityId: entityId,
            speakingTurnId: speakingTurnId, reviewDrillId: reviewDrillId,
            trackKind: trackKind, audioTakeId: audioTakeId, audioLocalPath: audioLocalPath,
            action: action,
            fromSec: fromSec, toSec: toSec, deltaSec: deltaSec,
            trackDurationSec: trackDurationSec, fromRate: fromRate, toRate: toRate,
            wasPlaying: wasPlaying, trigger: trigger, endReason: endReason, metaJSON: resolvedMetaJSON
        ), metaAlreadyNormalized: true)
    }

    public nonisolated func recordAudioEvent(_ draft: ObsAudioEventDraft) {
        recordAudioEventInternal(draft, metaAlreadyNormalized: false)
    }

    private nonisolated func recordAudioEventInternal(_ draft: ObsAudioEventDraft, metaAlreadyNormalized: Bool) {
        guard !DataDomainUtil.trimWS(draft.action).isEmpty else { return }
        let normalizedMeta = metaAlreadyNormalized ? draft.metaJSON : ObsCompactJSON.normalizeOptionalMetaJSON(draft.metaJSON)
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
        recordUIEventInternal(draft, recordError: true, metaAlreadyNormalized: false)
    }

    private nonisolated func recordUIEventInternal(_ draft: ObsUIEventDraft, recordError: Bool, metaAlreadyNormalized: Bool) {
        let normalizedMeta = metaAlreadyNormalized
            ? draft.metaJSON
            : ObsCompactJSON.normalizeUIEventMetaJSON(draft.metaJSON, eventType: draft.eventType)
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
        let resolvedTraceId = metaAlreadyNormalized
            ? draft.traceId
            : Self.extractTraceId(explicit: draft.traceId, meta: nil, metaJSON: normalizedMeta)
        enqueueStamped(draft, extra: {
            $0.metaJSON = normalizedMeta
            $0.traceId = resolvedTraceId
        }) { $0.batch.uiEvents.append($1) }
    }

    @discardableResult
    public nonisolated func recordAudioSpan(_ draft: ObsAudioPlaySpanDraft) -> Bool {
        guard draft.isPersistable else {
            stagingLock.withLock { $0.droppedShortAudioSpanCount += 1 }
            return false
        }
        enqueueStamped(draft) { $0.batch.audioSpans.append($1) }
        return true
    }

    public nonisolated func recordCaptureRun(_ draft: ObsCaptureRunDraft) {
        var sanitized = draft
        sanitized.sourceUrl = ObsSanitizer.sanitizeURL(draft.sourceUrl)
        sanitized.errorDetail = ObsSanitizer.sanitizeOptionalText(draft.errorDetail, maxLength: 512)
        sanitized.metaJSON = ObsCompactJSON.normalizeOptionalMetaJSON(draft.metaJSON)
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
        recordPerfSampleInternal(ObsPerfSampleDraft(
            sessionId: sessionId, ts: ts ?? "", sampleKind: kind,
            metricName: metricName, value: value, unit: unit,
            metaJSON: ObsCompactJSON.normalizeOptionalMetaJSON(metaJSON) ?? ObsCompactJSON.encodeDictionary(sanitizedMeta)
        ), metaAlreadyNormalized: true)
    }

    public nonisolated func recordPerfSample(_ draft: ObsPerfSampleDraft) {
        recordPerfSampleInternal(draft, metaAlreadyNormalized: false)
    }

    private nonisolated func recordPerfSampleInternal(_ draft: ObsPerfSampleDraft, metaAlreadyNormalized: Bool) {
        guard draft.value.isFinite else { return }
        let normalizedMeta = metaAlreadyNormalized ? draft.metaJSON : ObsCompactJSON.normalizeOptionalMetaJSON(draft.metaJSON)
        enqueueStamped(draft, extra: { $0.metaJSON = normalizedMeta }) { $0.batch.perfSamples.append($1) }
    }

    public nonisolated func recordPerfSamples(_ drafts: [ObsPerfSampleDraft]) {
        let valid = drafts.filter(\.value.isFinite)
        guard !valid.isEmpty else { return }
        let now = ObsTimestamp.nowISO8601()
        let normalized = valid.map { draft -> ObsPerfSampleDraft in
            var item = draft
            item.metaJSON = ObsCompactJSON.normalizeOptionalMetaJSON(draft.metaJSON)
            self.stampSessionAndTS(&item, now: now)
            return item
        }
        enqueue { $0.batch.perfSamples.append(contentsOf: normalized) }
    }

    public nonisolated func recordRecentError(source: String, code: String? = nil, message: String, ts: String? = nil) {
        let entry = ObsRecentErrorEvent(
            ts: DataDomainUtil.nonEmpty(ts) ?? ObsTimestamp.nowISO8601(),
            source: ObsSanitizer.sanitizeText(source, maxLength: 64),
            code: ObsSanitizer.sanitizeOptionalText(code, maxLength: 64),
            message: ObsSanitizer.sanitizeText(message, maxLength: 256)
        )
        stagingLock.withLock { Self.appendRing(&$0.recentErrors, entry, cap: Self.maxRecentErrorEvents) }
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
        stagingLock.withLock { staging in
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

    public nonisolated func recordBackupSnapshot(
        result: DatabaseBackupSnapshotResult,
        durationMs: Double,
        busyRetries: Int = 0,
        busyWaitMs: Double = 0,
        skippedAttachments: Int = 0
    ) {
        guard durationMs.isFinite, durationMs >= 0 else { return }
        let safeBusyRetries = max(0, busyRetries)
        let safeBusyWaitMs = busyWaitMs.isFinite && busyWaitMs >= 0 ? Self.roundMs(busyWaitMs) : 0
        let safeSkipped = max(0, skippedAttachments)
        recordPerfSample(
            kind: .database,
            metricName: ObsPerfMetricName.dbBackupMs,
            value: Self.roundMs(durationMs),
            unit: "ms",
            meta: [
                "ok": "1",
                "backup_size_bytes": "\(max(0, result.backup_size_bytes))",
                "attachment_count": "\(max(0, result.attachment_count))",
                "attachment_total_bytes": "\(max(0, result.attachment_total_bytes))",
                "pruned_count": "\(result.pruned_old_backups.count)",
                "busy_retries": "\(safeBusyRetries)",
                "busy_wait_ms": String(format: "%.3f", safeBusyWaitMs),
                "skipped_attachments": "\(safeSkipped)",
            ]
        )
        recordPerfSample(
            kind: .disk,
            metricName: ObsPerfMetricName.dbBackupBytes,
            value: Double(max(0, result.backup_size_bytes)),
            unit: "bytes",
            meta: [
                "attachment_count": "\(max(0, result.attachment_count))",
                "attachment_total_bytes": "\(max(0, result.attachment_total_bytes))",
            ]
        )
    }

    public nonisolated func recordBackupSnapshotFailure(
        durationMs: Double,
        busyRetries: Int = 0,
        busyWaitMs: Double = 0,
        errorMessage: String
    ) {
        guard durationMs.isFinite, durationMs >= 0 else { return }
        let sanitized = ObsSanitizer.sanitizeText(errorMessage, maxLength: 256)
        let safeBusyRetries = max(0, busyRetries)
        let safeBusyWaitMs = busyWaitMs.isFinite && busyWaitMs >= 0 ? Self.roundMs(busyWaitMs) : 0
        recordPerfSample(
            kind: .database,
            metricName: ObsPerfMetricName.dbBackupMs,
            value: Self.roundMs(durationMs),
            unit: "ms",
            meta: [
                "ok": "0",
                "busy_retries": "\(safeBusyRetries)",
                "busy_wait_ms": String(format: "%.3f", safeBusyWaitMs),
                "error": sanitized,
            ]
        )
        recordRecentError(source: "database", code: "backup_failed", message: sanitized)
    }

    public nonisolated func recordBackupVerification(result: DatabaseBackupVerificationResult, durationMs: Double) {
        guard durationMs.isFinite, durationMs >= 0 else { return }
        var meta: [String: String] = [
            "ok": result.ok ? "1" : "0",
            "quick_check_ok": result.quick_check_ok ? "1" : "0",
            "fk_violations": "\(max(0, result.foreign_key_violations))",
            "user_version": "\(result.user_version)",
            "table_count": "\(max(0, result.table_count))",
            "missing_tables": "\(result.missing_tables.count)",
            "manifest_present": result.manifest_present ? "1" : "0",
            "manifest_valid": result.manifest_valid ? "1" : "0",
            "skipped_attachments": "\(max(0, result.skipped_attachment_count ?? 0))",
            "manifest_errors": "\(max(0, result.manifest_error_count ?? 0))",
            "error_count": "\(result.errors.count)",
        ]
        if !result.ok, let firstError = result.errors.first {
            let sanitized = ObsSanitizer.sanitizeText(firstError, maxLength: 256)
            meta["error"] = sanitized
            recordRecentError(source: "database", code: "backup_verify_failed", message: sanitized)
        }
        recordPerfSample(
            kind: .database,
            metricName: ObsPerfMetricName.dbBackupVerifyMs,
            value: Self.roundMs(durationMs),
            unit: "ms",
            meta: meta
        )
    }

    public nonisolated func recordBackupVerificationFailure(durationMs: Double, errorMessage: String) {
        guard durationMs.isFinite, durationMs >= 0 else { return }
        let sanitized = ObsSanitizer.sanitizeText(errorMessage, maxLength: 256)
        recordPerfSample(
            kind: .database,
            metricName: ObsPerfMetricName.dbBackupVerifyMs,
            value: Self.roundMs(durationMs),
            unit: "ms",
            meta: ["ok": "0", "error": sanitized]
        )
        recordRecentError(source: "database", code: "backup_verify_failed", message: sanitized)
    }

    public nonisolated func recordAgyLint(report: AgyLintReport, durationMs: Double) {
        guard durationMs.isFinite, durationMs >= 0 else { return }
        let totalRowsScanned = report.rows_scanned.values.reduce(0, +)
        var meta: [String: String] = [
            "ok": report.ok ? "1" : "0",
            "error_count": "\(max(0, report.error_count))",
            "warning_count": "\(max(0, report.warning_count))",
            "issue_count": "\(report.issues.count)",
            "tables_checked": "\(report.checked_tables.count)",
            "rows_scanned": "\(max(0, totalRowsScanned))",
        ]
        if !report.ok, let firstIssue = report.issues.first {
            let sanitized = ObsSanitizer.sanitizeText("\(firstIssue.table).\(firstIssue.field): \(firstIssue.message)", maxLength: 256)
            meta["error"] = sanitized
            recordRecentError(source: "database", code: "agy_lint_failed", message: sanitized)
        }
        recordPerfSample(
            kind: .database,
            metricName: ObsPerfMetricName.dbAgyLintMs,
            value: Self.roundMs(durationMs),
            unit: "ms",
            meta: meta
        )
        recordPerfSample(
            kind: .database,
            metricName: ObsPerfMetricName.dbAgyLintIssues,
            value: Double(report.issues.count),
            unit: "count",
            meta: [
                "ok": report.ok ? "1" : "0",
                "error_count": "\(max(0, report.error_count))",
                "warning_count": "\(max(0, report.warning_count))",
            ]
        )
    }

    public nonisolated func recordAgyLintFailure(durationMs: Double, errorMessage: String) {
        guard durationMs.isFinite, durationMs >= 0 else { return }
        let sanitized = ObsSanitizer.sanitizeText(errorMessage, maxLength: 256)
        recordPerfSample(
            kind: .database,
            metricName: ObsPerfMetricName.dbAgyLintMs,
            value: Self.roundMs(durationMs),
            unit: "ms",
            meta: ["ok": "0", "error": sanitized]
        )
        recordRecentError(source: "database", code: "agy_lint_failed", message: sanitized)
    }

    public nonisolated func recordSchemaMigration(_ summary: DatabaseSchemaMigrationSummary) {
        guard summary.duration_ms.isFinite, summary.duration_ms >= 0 else { return }
        var meta: [String: String] = [
            "from_version": "\(summary.from_version)",
            "to_version": "\(summary.to_version)",
            "ok": summary.ok ? "1" : "0",
            "pre_backup_created": summary.pre_backup_created ? "1" : "0",
            "v13_archived_practice_logs": "\(max(0, summary.v13_archived_practice_logs))",
            "v13_archived_writing_submissions": "\(max(0, summary.v13_archived_writing_submissions))",
            "v13_archived_speaking_sessions": "\(max(0, summary.v13_archived_speaking_sessions))",
            "v13_merged_speaking_turns": "\(max(0, summary.v13_merged_speaking_turns))",
            "v14_backfilled_audio_spans": "\(max(0, summary.v14_backfilled_audio_spans))",
            "v14_backfilled_ui_traces": "\(max(0, summary.v14_backfilled_ui_traces))",
            "v14_seeded_audio_takes": "\(max(0, summary.v14_seeded_audio_takes))",
        ]
        if let err = summary.error_message, !err.isEmpty {
            let sanitized = ObsSanitizer.sanitizeText(err, maxLength: 256)
            meta["error"] = sanitized
            recordRecentError(source: "database", code: "schema_migration_failed", message: sanitized)
        }
        recordPerfSample(
            kind: .database,
            metricName: ObsPerfMetricName.dbMigrationMs,
            value: Self.roundMs(summary.duration_ms),
            unit: "ms",
            meta: meta
        )
    }

    public nonisolated func recordRawCapturePrune(result: RawCapturePruneResult, durationMs: Double) {
        guard durationMs.isFinite, durationMs >= 0 else { return }
        recordPerfSample(
            kind: .database,
            metricName: ObsPerfMetricName.rawCapturePruneMs,
            value: Self.roundMs(durationMs),
            unit: "ms",
            meta: [
                "ok": "1",
                "pruned_count": "\(max(0, result.pruned_count))",
                "reclaimed_bytes": "\(max(0, result.reclaimed_bytes))",
                "preserved_anomalous_count": "\(max(0, result.preserved_anomalous_count))",
                "kept_latest_clean_count": "\(max(0, result.kept_latest_clean_count))",
            ]
        )
        recordPerfSample(
            kind: .disk,
            metricName: ObsPerfMetricName.rawCapturePruneReclaimedBytes,
            value: Double(max(0, result.reclaimed_bytes)),
            unit: "bytes",
            meta: ["pruned_count": "\(max(0, result.pruned_count))"]
        )
    }

    public nonisolated func recordRawCapturePruneFailure(durationMs: Double, errorMessage: String) {
        guard durationMs.isFinite, durationMs >= 0 else { return }
        let sanitized = ObsSanitizer.sanitizeText(errorMessage, maxLength: 256)
        recordPerfSample(
            kind: .database,
            metricName: ObsPerfMetricName.rawCapturePruneMs,
            value: Self.roundMs(durationMs),
            unit: "ms",
            meta: ["ok": "0", "error": sanitized]
        )
        recordRecentError(source: "database", code: "raw_capture_prune_failed", message: sanitized)
    }

    public nonisolated func recordStaleTempSweep(removedCount: Int, durationMs: Double) {
        guard durationMs.isFinite, durationMs >= 0 else { return }
        recordPerfSample(
            kind: .disk,
            metricName: ObsPerfMetricName.staleTempSweepMs,
            value: Self.roundMs(durationMs),
            unit: "ms",
            meta: ["ok": "1", "removed_count": "\(max(0, removedCount))"]
        )
    }

    public nonisolated func recordStaleTempSweepFailure(durationMs: Double, errorMessage: String) {
        guard durationMs.isFinite, durationMs >= 0 else { return }
        let sanitized = ObsSanitizer.sanitizeText(errorMessage, maxLength: 256)
        recordPerfSample(
            kind: .disk,
            metricName: ObsPerfMetricName.staleTempSweepMs,
            value: Self.roundMs(durationMs),
            unit: "ms",
            meta: ["ok": "0", "error": sanitized]
        )
        recordRecentError(source: "attachments", code: "stale_temp_sweep_failed", message: sanitized)
    }

    public nonisolated func recordMaintenanceEvent(_ event: DatabaseMaintenanceEvent) {
        switch event {
        case .backupSnapshot(let result, let durationMs, let busyRetries, let busyWaitMs, let skippedAttachments):
            recordBackupSnapshot(
                result: result,
                durationMs: durationMs,
                busyRetries: busyRetries,
                busyWaitMs: busyWaitMs,
                skippedAttachments: skippedAttachments
            )
        case .backupSnapshotFailure(let durationMs, let busyRetries, let busyWaitMs, let errorMessage):
            recordBackupSnapshotFailure(
                durationMs: durationMs,
                busyRetries: busyRetries,
                busyWaitMs: busyWaitMs,
                errorMessage: errorMessage
            )
        case .backupVerification(let result, let durationMs):
            recordBackupVerification(result: result, durationMs: durationMs)
        case .backupVerificationFailure(let durationMs, let errorMessage):
            recordBackupVerificationFailure(durationMs: durationMs, errorMessage: errorMessage)
        case .agyLint(let report, let durationMs):
            recordAgyLint(report: report, durationMs: durationMs)
        case .agyLintFailure(let durationMs, let errorMessage):
            recordAgyLintFailure(durationMs: durationMs, errorMessage: errorMessage)
        case .schemaMigration(let summary):
            recordSchemaMigration(summary)
        }
    }

    private static let selfHealthMetricNames: Set<String> = [
        ObsPerfMetricName.obsDroppedOverflow,
        ObsPerfMetricName.obsBackpressureCount,
        ObsPerfMetricName.obsFailedFlush,
        ObsPerfMetricName.obsFlushMs,
    ]

    private static func isSelfHealthSample(_ sample: ObsPerfSampleDraft) -> Bool {
        sample.sampleKind == ObsPerfSampleKind.stability.rawValue
            && selfHealthMetricNames.contains(sample.metricName)
    }

    private static func selfHealthSampleCount(in perfSamples: [ObsPerfSampleDraft]) -> Int {
        perfSamples.reduce(into: 0) { count, item in
            if isSelfHealthSample(item) { count += 1 }
        }
    }

    private func appendSelfHealthSamples(
        into perfSamples: inout [ObsPerfSampleDraft],
        curOverflow: Int,
        curBackpressure: Int
    ) {
        let curFailedFlush = failedFlushCount
        let dOver = max(0, curOverflow - lastReportedDroppedOverflow)
        let dFail = max(0, curFailedFlush - lastReportedFailedFlush)
        let dBack = max(0, curBackpressure - lastReportedBackpressure)
        let slowFlush = pendingSlowFlushMs
        guard dOver > 0 || dFail > 0 || dBack > 0 || slowFlush != nil else { return }
        if dOver > 0 { lastReportedDroppedOverflow = curOverflow }
        if dFail > 0 { lastReportedFailedFlush = curFailedFlush }
        if dBack > 0 { lastReportedBackpressure = curBackpressure }
        if slowFlush != nil { pendingSlowFlushMs = nil }
        let now = ObsTimestamp.nowISO8601()
        func upsert(_ metric: String, delta: Int, key: String, total: Int) {
            var combined = Double(delta)
            if let idx = perfSamples.firstIndex(where: { $0.sampleKind == ObsPerfSampleKind.stability.rawValue && $0.metricName == metric }) {
                combined += perfSamples[idx].value
                perfSamples.remove(at: idx)
            }
            perfSamples.append(ObsPerfSampleDraft(
                sessionId: sessionId, ts: now, sampleKind: .stability, metricName: metric,
                value: combined, unit: "count", metaJSON: ObsCompactJSON.encodeDictionary([key: "\(total)"])
            ))
        }
        if dOver > 0 { upsert(ObsPerfMetricName.obsDroppedOverflow, delta: dOver, key: "total_dropped", total: curOverflow) }
        if dFail > 0 { upsert(ObsPerfMetricName.obsFailedFlush, delta: dFail, key: "total_failed", total: curFailedFlush) }
        if dBack > 0 { upsert(ObsPerfMetricName.obsBackpressureCount, delta: dBack, key: "total_backpressure", total: curBackpressure) }
        if let flushMs = slowFlush {
            var maxFlushMs = flushMs
            if let idx = perfSamples.firstIndex(where: {
                $0.sampleKind == ObsPerfSampleKind.stability.rawValue && $0.metricName == ObsPerfMetricName.obsFlushMs
            }) {
                maxFlushMs = max(maxFlushMs, perfSamples[idx].value)
                perfSamples.remove(at: idx)
            }
            perfSamples.append(ObsPerfSampleDraft(
                sessionId: sessionId, ts: now, sampleKind: .stability,
                metricName: ObsPerfMetricName.obsFlushMs, value: maxFlushMs, unit: "ms"
            ))
        }
    }

    public func recordSelfHealthIfNeeded() {
        let (curOverflow, curBackpressure) = stagingLock.withLock { ($0.droppedOverflowCount, $0.backpressureEventsCount) }
        var synthesized: [ObsPerfSampleDraft] = []
        appendSelfHealthSamples(into: &synthesized, curOverflow: curOverflow, curBackpressure: curBackpressure)
        let samples = synthesized
        guard !samples.isEmpty else { return }
        stagingLock.withLock { staging in
            for sample in samples {
                if let idx = staging.batch.perfSamples.firstIndex(where: {
                    $0.sampleKind == sample.sampleKind && $0.metricName == sample.metricName
                }) {
                    var merged = sample
                    if sample.metricName == ObsPerfMetricName.obsFlushMs {
                        merged = ObsPerfSampleDraft(
                            sessionId: sample.sessionId, ts: sample.ts, sampleKind: .stability,
                            metricName: sample.metricName, value: max(sample.value, staging.batch.perfSamples[idx].value),
                            unit: sample.unit, metaJSON: sample.metaJSON
                        )
                    } else {
                        merged = ObsPerfSampleDraft(
                            sessionId: sample.sessionId, ts: sample.ts, sampleKind: .stability,
                            metricName: sample.metricName, value: sample.value + staging.batch.perfSamples[idx].value,
                            unit: sample.unit, metaJSON: sample.metaJSON
                        )
                    }
                    staging.batch.perfSamples[idx] = merged
                } else {
                    staging.batch.perfSamples.append(sample)
                }
            }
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
        let batch = drainStagingBatch()
        guard !batch.isEmpty else { return 0 }
        do { return try database.insertObservabilityBatch(batch, alreadyNormalized: true) }
        catch {
            let errDesc = ObsSanitizer.sanitizeText(error.localizedDescription, maxLength: 256)
            ObsLog.observability.error("Synchronous termination flush failed (batch=\(batch.totalCount)): \(errDesc, privacy: .public)")
            recordRecentError(source: "observability_recorder", code: "termination_flush_failed", message: errDesc)
            requeueOnFailure(batch)
            return 0
        }
    }

    public func stats() -> ObservabilityRecorderStats {
        let s = stagingLock.withLock { staging in
            (buffered: staging.batch.totalCount, overflow: staging.droppedOverflowCount,
             shortSpans: staging.droppedShortAudioSpanCount, enqueued: staging.totalEnqueuedCount,
             backpressure: staging.backpressureEventsCount, peak: staging.peakBufferedCount, spans: staging.recentSpans.count)
        }
        return ObservabilityRecorderStats(
            buffered_count: s.buffered, total_flushed_count: totalFlushedCount, flush_count: flushCount,
            dropped_overflow_count: s.overflow, dropped_short_audio_span_count: s.shortSpans,
            failed_flush_count: failedFlushCount, is_timer_scheduled: delayedFlushTask != nil,
            total_enqueued_count: s.enqueued, backpressure_events_count: s.backpressure, peak_buffered_count: s.peak,
            last_flush_duration_ms: Self.roundMs(lastFlushDurationMs), max_flush_duration_ms: Self.roundMs(maxFlushDurationMs),
            recent_spans_count: s.spans
        )
    }

    private enum EnqueueAction { case none, scheduleTimer, flushImmediately }

    private nonisolated func stampSessionAndTS<T: ObsTimestampedDraft>(_ item: inout T, now: String? = nil) {
        if item.sessionId.isEmpty { item.sessionId = sessionId }
        if item.ts.isEmpty { item.ts = now ?? ObsTimestamp.nowISO8601() }
    }

    private nonisolated func enqueue(_ mutate: (StagingBox) -> Void) {
        let nowNs = RuntimePerfSampler.monotonicUptimeNanoseconds()
        let action: EnqueueAction = stagingLock.withLockUnchecked { staging in
            let before = staging.batch.totalCount
            mutate(staging)
            let afterRaw = staging.batch.totalCount
            let added = max(0, afterRaw - before)
            staging.totalEnqueuedCount += added
            enforceBufferCapLocked(staging)
            let count = staging.batch.totalCount
            let userBufferedCount = count - Self.selfHealthSampleCount(in: staging.batch.perfSamples)
            if userBufferedCount > staging.peakBufferedCount { staging.peakBufferedCount = userBufferedCount }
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

    private nonisolated func enforceBufferCapLocked(_ staging: StagingBox) {
        let protectedSelfHealthCount = Self.selfHealthSampleCount(in: staging.batch.perfSamples)
        var overflow = (staging.batch.totalCount - protectedSelfHealthCount) - maxBufferedItems
        guard overflow > 0 else { return }
        staging.droppedOverflowCount += overflow
        staging.backpressureEventsCount += 1
        if !staging.batch.perfSamples.isEmpty {
            var kept: [ObsPerfSampleDraft] = []
            kept.reserveCapacity(staging.batch.perfSamples.count)
            for item in staging.batch.perfSamples {
                if overflow > 0 && !Self.isSelfHealthSample(item) {
                    overflow -= 1
                } else {
                    kept.append(item)
                }
            }
            staging.batch.perfSamples = kept
        }
        func trim<T>(_ items: inout [T]) {
            guard overflow > 0, !items.isEmpty else { return }
            let drop = min(overflow, items.count)
            items.removeFirst(drop)
            overflow -= drop
        }
        trim(&staging.batch.uiEvents)
        trim(&staging.batch.audioSpans)
        trim(&staging.batch.audioEvents)
        let inputCountBefore = staging.batch.inputEvents.count
        trim(&staging.batch.inputEvents)
        if staging.batch.inputEvents.count != inputCountBefore {
            staging.recomputeStagedInputBytes()
        }
        trim(&staging.batch.captureRuns)
    }

    private nonisolated func drainStagingBatch() -> ObsBatch {
        stagingLock.withLock { staging in
            let drained = staging.batch
            staging.batch = ObsBatch()
            staging.stagedInputBytes = 0
            staging.schedulePending = false
            staging.immediateFlushPending = false
            return drained
        }
    }

    private nonisolated func requeueOnFailure(_ failed: ObsBatch, backoffSeconds: TimeInterval? = nil) {
        let nowNs = RuntimePerfSampler.monotonicUptimeNanoseconds()
        stagingLock.withLock { staging in
            func prepend<T>(_ dst: inout [T], _ src: [T]) { if !src.isEmpty { dst.insert(contentsOf: src, at: 0) } }
            prepend(&staging.batch.uiEvents, failed.uiEvents)
            prepend(&staging.batch.inputEvents, failed.inputEvents)
            prepend(&staging.batch.audioSpans, failed.audioSpans)
            prepend(&staging.batch.audioEvents, failed.audioEvents)
            prepend(&staging.batch.captureRuns, failed.captureRuns)
            prepend(&staging.batch.perfSamples, failed.perfSamples)
            staging.recomputeStagedInputBytes()
            enforceBufferCapLocked(staging)
            if let backoffSeconds, backoffSeconds > 0 {
                let delayNs = UInt64(backoffSeconds * 1_000_000_000.0)
                staging.nextRetryAllowedNs = nowNs &+ delayNs
                staging.schedulePending = true
                staging.immediateFlushPending = false
            }
        }
    }

    private func armCoalescedTimerIfNeeded(delayOverrideSeconds: TimeInterval? = nil) {
        guard stagingLock.withLock({ !$0.batch.isEmpty }) else {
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

    private func drainStagingBatchWithSelfHealth() -> ObsBatch {
        let (rawDrained, curOverflow, curBackpressure) = stagingLock.withLock { staging -> (ObsBatch, Int, Int) in
            let batch = staging.batch
            staging.batch = ObsBatch()
            staging.stagedInputBytes = 0
            staging.schedulePending = false
            staging.immediateFlushPending = false
            return (batch, staging.droppedOverflowCount, staging.backpressureEventsCount)
        }
        var drained = rawDrained
        appendSelfHealthSamples(into: &drained.perfSamples, curOverflow: curOverflow, curBackpressure: curBackpressure)
        return drained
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
            let batch = drainStagingBatchWithSelfHealth()
            guard !batch.isEmpty else { return totalWritten }
            do {
                let db = self.database
                let flushStartNs = RuntimePerfSampler.monotonicUptimeNanoseconds()
                let written = try await db.performAsync(qos: .utility) { manager in
                    try manager.insertObservabilityBatch(batch, alreadyNormalized: true)
                }
                let flushEndNs = RuntimePerfSampler.monotonicUptimeNanoseconds()
                let flushMs = Double(flushEndNs >= flushStartNs ? (flushEndNs - flushStartNs) : 0) / 1_000_000.0
                lastFlushDurationMs = flushMs
                if flushMs > maxFlushDurationMs { maxFlushDurationMs = flushMs }
                if flushMs >= Self.slowFlushThresholdMs {
                    pendingSlowFlushMs = max(pendingSlowFlushMs ?? 0, (flushMs * 1000.0).rounded() / 1000.0)
                }
                consecutiveFailures = 0
                stagingLock.withLock { $0.nextRetryAllowedNs = 0 }
                totalWritten += written
                totalFlushedCount += written
                flushCount += 1
                let (remaining, remainingInputBytes) = stagingLock.withLock { ($0.batch.totalCount, $0.stagedInputBytes) }
                if remaining >= flushBatchSize || remainingInputBytes >= Self.eagerInputFlushBytesThreshold { continue }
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
