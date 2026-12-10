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

/// Non-blocking observability recorder with `os_unfair_lock` staging and zero-idle coalesced flush timer.
public actor ObservabilityRecorder {
    public nonisolated let sessionId: String
    private let flushBatchSize: Int
    private let maxBufferedItems: Int
    private let flushIntervalSeconds: TimeInterval
    private let database: DatabaseManager

    private final class StagingBox: @unchecked Sendable {
        var batch = ObsBatch()
        var droppedOverflowCount = 0
        var droppedShortAudioSpanCount = 0
        var schedulePending = false
        var immediateFlushPending = false
    }

    private let stagingLock = UnfairLock()
    private let staging = StagingBox()
    private var delayedFlushTask: Task<Void, Never>?
    private var delayedFlushGeneration: UInt64 = 0
    private var totalFlushedCount = 0
    private var flushCount = 0
    private var failedFlushCount = 0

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

    // MARK: - Non-Blocking Fire-and-Forget Entry Points

    public nonisolated func recordUIEvent(
        type: ObsUIEventType, entityType: String? = nil, entityId: String? = nil,
        durationMs: Int? = nil, meta: [String: String]? = nil, metaJSON: String? = nil, ts: String? = nil
    ) {
        recordUIEvent(ObsUIEventDraft(
            sessionId: sessionId, ts: ts ?? "", rawEventType: type.rawValue,
            entityType: entityType, entityId: entityId, durationMs: durationMs,
            metaJSON: metaJSON ?? ObsCompactJSON.encodeDictionary(meta)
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
        enqueueStamped(draft) { $0.batch.uiEvents.append($1) }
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
        enqueueStamped(draft, extra: {
            if $0.runId.isEmpty { $0.runId = UUID().uuidString.lowercased() }
        }) { $0.batch.captureRuns.append($1) }
    }

    public nonisolated func recordPerfSample(
        kind: ObsPerfSampleKind, metricName: String, value: Double, unit: String,
        meta: [String: String]? = nil, metaJSON: String? = nil, ts: String? = nil
    ) {
        recordPerfSample(ObsPerfSampleDraft(
            sessionId: sessionId, ts: ts ?? "", sampleKind: kind,
            metricName: metricName, value: value, unit: unit,
            metaJSON: metaJSON ?? ObsCompactJSON.encodeDictionary(meta)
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

    // MARK: - Explicit Flush & Lifecycle

    @discardableResult
    public func flushNow() async -> Int {
        cancelDelayedFlushTask()
        return performFlush()
    }

    @discardableResult
    public nonisolated func flushSynchronouslyForTermination() -> Int {
        let batch = drainStagingBatch()
        guard !batch.isEmpty else { return 0 }
        do { return try database.insertObservabilityBatch(batch) }
        catch {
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

    // MARK: - Internal Scheduling & Buffer Management

    private enum EnqueueAction { case none, scheduleTimer, flushImmediately }

    private nonisolated func stampSessionAndTS<T: ObsTimestampedDraft>(_ item: inout T, now: String? = nil) {
        if item.sessionId.isEmpty { item.sessionId = sessionId }
        if item.ts.isEmpty { item.ts = now ?? ObsTimestamp.nowISO8601() }
    }

    private nonisolated func enqueue(_ mutate: (StagingBox) -> Void) {
        let action: EnqueueAction = stagingLock.withLock {
            mutate(staging)
            enforceBufferCapLocked()
            let count = staging.batch.totalCount
            if count >= flushBatchSize {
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
            if action == .flushImmediately { _ = await self?.flushNow() }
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

    private nonisolated func requeueOnFailure(_ failed: ObsBatch) {
        func prepend<T>(_ dst: inout [T], _ src: [T]) { if !src.isEmpty { dst.insert(contentsOf: src, at: 0) } }
        stagingLock.withLock {
            prepend(&staging.batch.uiEvents, failed.uiEvents)
            prepend(&staging.batch.audioSpans, failed.audioSpans)
            prepend(&staging.batch.captureRuns, failed.captureRuns)
            prepend(&staging.batch.perfSamples, failed.perfSamples)
            enforceBufferCapLocked()
        }
    }

    private func armCoalescedTimerIfNeeded() {
        guard stagingLock.withLock({ !staging.batch.isEmpty }) else {
            cancelDelayedFlushTask()
            return
        }
        guard delayedFlushTask == nil else { return }
        delayedFlushGeneration &+= 1
        let gen = delayedFlushGeneration
        let delayNs = UInt64(max(50_000_000.0, flushIntervalSeconds * 1_000_000_000.0))
        delayedFlushTask = Task.detached(priority: .utility) { [weak self] in
            guard (try? await Task.sleep(nanoseconds: delayNs)) != nil else { return }
            await self?.handleDelayedTimerFired(generation: gen)
        }
    }

    private func handleDelayedTimerFired(generation: UInt64) {
        guard generation == delayedFlushGeneration else { return }
        delayedFlushTask = nil
        _ = performFlush()
    }

    private func cancelDelayedFlushTask() {
        delayedFlushGeneration &+= 1
        delayedFlushTask?.cancel()
        delayedFlushTask = nil
    }

    private func performFlush() -> Int {
        var totalWritten = 0
        while true {
            let batch = drainStagingBatch()
            guard !batch.isEmpty else { return totalWritten }
            do {
                let written = try database.insertObservabilityBatch(batch)
                totalWritten += written
                totalFlushedCount += written
                flushCount += 1
                let remaining = stagingLock.withLock { staging.batch.totalCount }
                if remaining >= flushBatchSize { continue }
                if remaining > 0 { armCoalescedTimerIfNeeded() }
                return totalWritten
            } catch {
                failedFlushCount += 1
                requeueOnFailure(batch)
                return totalWritten
            }
        }
    }
}
