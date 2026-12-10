import Foundation

public struct ObservabilityRecorderStats: Codable, Equatable, Hashable, Sendable {
    public let buffered_count: Int
    public let total_flushed_count: Int
    public let flush_count: Int
    public let dropped_overflow_count: Int
    public let dropped_short_audio_span_count: Int
    public let failed_flush_count: Int
    public let is_timer_scheduled: Bool
}

public actor ObservabilityRecorder {
    public nonisolated let sessionId: String
    private let flushBatchSize: Int
    private let maxBufferedItems: Int
    private let flushIntervalSeconds: TimeInterval
    private let database: DatabaseManager

    private static let maxRecentErrorEvents = 30
    private static let maxBackoffSeconds: TimeInterval = 60.0
    private static let baseBackoffSeconds: TimeInterval = 2.0

    private final class StagingBox: @unchecked Sendable {
        var batch = ObsBatch()
        var droppedOverflowCount = 0
        var droppedShortAudioSpanCount = 0
        var schedulePending = false
        var immediateFlushPending = false
        var nextRetryAllowedNs: UInt64 = 0
        var recentErrors: [ObsRecentErrorEvent] = []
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
    private var lastReportedDroppedOverflow = 0
    private var lastReportedFailedFlush = 0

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

    public func recordSelfHealthIfNeeded() {
        let currentOverflow = stagingLock.withLock { staging.droppedOverflowCount }
        let deltaOverflow = max(0, currentOverflow - lastReportedDroppedOverflow)
        let deltaFailed = max(0, failedFlushCount - lastReportedFailedFlush)
        guard deltaOverflow > 0 || deltaFailed > 0 else { return }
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
        let (buffered, overflow, shortSpans) = stagingLock.withLock {
            (staging.batch.totalCount, staging.droppedOverflowCount, staging.droppedShortAudioSpanCount)
        }
        return ObservabilityRecorderStats(
            buffered_count: buffered, total_flushed_count: totalFlushedCount, flush_count: flushCount,
            dropped_overflow_count: overflow, dropped_short_audio_span_count: shortSpans,
            failed_flush_count: failedFlushCount, is_timer_scheduled: delayedFlushTask != nil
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
            mutate(staging)
            enforceBufferCapLocked()
            let count = staging.batch.totalCount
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
                let written = try await db.performAsync(qos: .utility) { manager in
                    try manager.insertObservabilityBatch(batch)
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
