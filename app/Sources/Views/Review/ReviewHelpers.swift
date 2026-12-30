import AppKit
import IELTSData
import os
import SwiftUI

extension String {
    var collapsedReviewWhitespace: String {
        replacingOccurrences(of: "\u{00A0}", with: " ")
            .split(whereSeparator: { $0.isWhitespace || $0.isNewline })
            .joined(separator: " ")
    }

    func truncatedReviewText(maxChars: Int) -> String {
        guard count > maxChars else { return self }
        return String(self[..<index(startIndex, offsetBy: max(1, maxChars - 1))]).dsTrimmed + "…"
    }

    var speakingCueCardLines: [String] {
        components(separatedBy: .newlines).compactMap { $0.trimmingCharacters(in: .whitespaces).dsNonEmpty }
    }

    var cleanedCueBulletLine: String {
        ["- ", "• ", "* ", "· "].first(where: hasPrefix)
            .map { String(dropFirst($0.count)).trimmingCharacters(in: .whitespaces) } ?? self
    }
}

func reviewWithoutAnimation(_ updates: () -> Void) {
    var tx = Transaction()
    tx.disablesAnimations = true
    withTransaction(tx, updates)
}

enum ReviewPerfLog {
    nonisolated static func recordRenderIfSlow(
        recorder: ObservabilityRecorder?, component: String, startNs: UInt64,
        minThresholdMs: Double = 50.0, trace: ObsTraceContext? = nil, meta: [String: String]
    ) {
        let elapsedMs = Double(RuntimePerfSampler.monotonicUptimeNanoseconds() &- startNs) / 1_000_000.0
        guard elapsedMs >= minThresholdMs else { return }
        recorder?.recordViewRender(
            view: component, durationMs: elapsedMs, minThresholdMs: minThresholdMs, trace: trace, extra: meta
        )
    }
}

extension Array {
    func partitionPoint(where belongsInSecondPartition: (Element) -> Bool) -> Int {
        var lo = 0
        var hi = count
        while lo < hi {
            let mid = lo + (hi - lo) / 2
            if belongsInSecondPartition(self[mid]) { hi = mid } else { lo = mid + 1 }
        }
        return lo
    }

    func sortedByKeyIfNeeded<K: Comparable>(_ key: (Element) -> K) -> [Element] {
        guard count > 1 else { return self }
        var prev = key(self[0])
        for idx in 1..<count {
            let cur = key(self[idx])
            if cur < prev { return sorted { key($0) < key($1) } }
            prev = cur
        }
        return self
    }
}

final class ReviewLockedLazy<Value>: @unchecked Sendable {
    private let lock = OSAllocatedUnfairLock<Value?>(uncheckedState: nil)

    func get(_ build: () -> Value) -> Value {
        if let hit = lock.withLockUnchecked({ $0 }) { return hit }
        let built = build()
        return lock.withLockUnchecked { cached in
            if let hit = cached { return hit }
            cached = built
            return built
        }
    }
}

@MainActor
final class ReviewTaskGate: ObservableObject {
    private var task: Task<Void, Never>?
    private var generation: UInt64 = 0
    var pendingReloadFlag: Bool?
    var isRunning: Bool { task != nil }
    deinit { task?.cancel() }

    func cancel() {
        generation &+= 1
        task?.cancel()
        task = nil
    }

    func handleActiveChange(isActive: Bool, onDeactivate: () -> Void, onFlushPending: (Bool) -> Void) {
        if isActive {
            guard let flag = pendingReloadFlag else { return }
            pendingReloadFlag = nil
            onFlushPending(flag)
            return
        }
        if isRunning {
            cancel()
            pendingReloadFlag = pendingReloadFlag ?? false
        }
        onDeactivate()
    }

    func deferIfInactive(_ isActive: Bool, flag: Bool) -> Bool {
        guard !isActive else { return false }
        pendingReloadFlag = (pendingReloadFlag ?? false) || flag
        return true
    }

    func deferOrRun(isActive: Bool, hasRecord: Bool, flag: Bool, onClearEmpty: () -> Void, onRun: (Bool) -> Void) {
        if isActive {
            pendingReloadFlag = nil
            onRun(flag)
        } else if !hasRecord {
            onClearEmpty()
            pendingReloadFlag = nil
        } else {
            pendingReloadFlag = (pendingReloadFlag ?? false) || flag
        }
    }

    func run<Value: Sendable>(
        work: @escaping @Sendable () async throws -> Value,
        onComplete: @escaping @MainActor (Result<Value, Error>) -> Void
    ) {
        cancel()
        generation &+= 1
        let expected = generation
        task = Task { [weak self] in
            let result: Result<Value, Error> = await Task.detached(priority: .userInitiated) {
                do { return .success(try await work()) } catch { return .failure(error) }
            }.value
            guard let self, !Task.isCancelled, self.generation == expected else { return }
            self.task = nil
            onComplete(result)
        }
    }
}

public struct ReviewDetailCache<Record: Identifiable & Sendable>: Sendable where Record.ID == Int64 {
    public let capacity: Int
    private var storage: [Int64: Record] = [:]
    private var lruOrder: [Int64] = []
    public private(set) var hits: Int64 = 0
    public private(set) var misses: Int64 = 0
    public private(set) var evictions: Int64 = 0

    public init(capacity: Int = 12) {
        self.capacity = max(1, capacity)
    }

    public var count: Int { storage.count }
    public var isEmpty: Bool { storage.isEmpty }
    public var hitRate: Double {
        let total = hits + misses
        return total > 0 ? Double(hits) / Double(total) : 0
    }

    public subscript(id: Int64) -> Record? {
        storage[id]
    }

    public mutating func getAndPromote(_ id: Int64) -> Record? {
        guard let record = storage[id] else {
            misses += 1
            return nil
        }
        hits += 1
        promote(id)
        return record
    }

    public mutating func insert(_ record: Record) {
        let id = record.id
        storage[id] = record
        promote(id)
        while lruOrder.count > capacity {
            let evicted = lruOrder.removeFirst()
            storage.removeValue(forKey: evicted)
            evictions += 1
        }
    }

    public mutating func remove(id: Int64) {
        storage.removeValue(forKey: id)
        lruOrder.removeAll { $0 == id }
    }

    public mutating func prune(keeping validIds: Set<Int64>) {
        storage = storage.filter { validIds.contains($0.key) }
        lruOrder.removeAll { !validIds.contains($0) }
    }

    public mutating func removeAll() {
        storage.removeAll(keepingCapacity: false)
        lruOrder.removeAll(keepingCapacity: false)
    }

    public mutating func resetCounters() {
        hits = 0
        misses = 0
        evictions = 0
    }

    private mutating func promote(_ id: Int64) {
        if let idx = lruOrder.firstIndex(of: id) {
            lruOrder.remove(at: idx)
        }
        lruOrder.append(id)
    }
}

public enum ReviewDetailCacheOutcome: String, Equatable, Sendable {
    case hit
    case miss
    case forceReload = "force_reload"
}

public enum ReviewDetailLoadStatus: String, Equatable, Sendable {
    case ok
    case missing
    case error
}

public struct ReviewPendingNavigation: Equatable, Sendable {
    public let from: String
    public let to: String
    public let segment: ReviewSegment
    public let awaitingRecordId: Int64?
    public let startNs: UInt64

    public init(
        from: String, to: String, segment: ReviewSegment,
        awaitingRecordId: Int64?, startNs: UInt64
    ) {
        self.from = from
        self.to = to
        self.segment = segment
        self.awaitingRecordId = awaitingRecordId
        self.startNs = startNs
    }
}

@MainActor
public final class ReviewTelemetryCoordinator {
    public static let detailLoadMetricName = "review_detail_load_ms"

    private let clockNs: () -> UInt64
    private var navigationGeneration: UInt64 = 0
    public private(set) var pendingNavigation: ReviewPendingNavigation?

    public var pendingNavigationToken: UInt64? {
        pendingNavigation == nil ? nil : navigationGeneration
    }

    public init(clockNs: @escaping () -> UInt64 = { RuntimePerfSampler.monotonicUptimeNanoseconds() }) {
        self.clockNs = clockNs
    }

    public static func detailCacheName(for segment: ReviewSegment) -> String {
        "review_detail_\(segment.rawValue)"
    }

    public func beginSegmentNavigation(from oldSegment: ReviewSegment, to newSegment: ReviewSegment) {
        guard oldSegment != newSegment else { return }
        navigationGeneration &+= 1
        pendingNavigation = ReviewPendingNavigation(
            from: "review.\(oldSegment.rawValue)",
            to: "review.\(newSegment.rawValue)",
            segment: newSegment,
            awaitingRecordId: nil,
            startNs: clockNs()
        )
    }

    public func beginRecordNavigation(segment: ReviewSegment, fromRecordId: Int64, toRecordId: Int64) {
        guard fromRecordId != toRecordId else { return }
        navigationGeneration &+= 1
        pendingNavigation = ReviewPendingNavigation(
            from: "review.\(segment.rawValue):\(fromRecordId)",
            to: "review.\(segment.rawValue):\(toRecordId)",
            segment: segment,
            awaitingRecordId: toRecordId,
            startNs: clockNs()
        )
    }

    public func expectDetailLoad(segment: ReviewSegment, recordId: Int64) {
        guard let pending = pendingNavigation,
              pending.segment == segment,
              pending.awaitingRecordId == nil else { return }
        pendingNavigation = ReviewPendingNavigation(
            from: pending.from,
            to: pending.to,
            segment: pending.segment,
            awaitingRecordId: recordId,
            startNs: pending.startNs
        )
    }

    public func completeSegmentNavigationIfReady(
        for segment: ReviewSegment,
        selectedRecordId: Int64?,
        detailReady: Bool,
        recorder: ObservabilityRecorder?
    ) {
        guard let pending = pendingNavigation, pending.segment == segment else { return }
        if segment == .listening || segment == .reading || selectedRecordId == nil {
            finishNavigation(pending, recorder: recorder)
            return
        }
        guard detailReady else {
            if let selectedRecordId {
                expectDetailLoad(segment: segment, recordId: selectedRecordId)
            }
            return
        }
        if pending.awaitingRecordId == nil || pending.awaitingRecordId == selectedRecordId {
            finishNavigation(pending, recorder: recorder)
        }
    }

    public func completeRecordNavigation(
        segment: ReviewSegment,
        recordId: Int64,
        recorder: ObservabilityRecorder?
    ) {
        guard let pending = pendingNavigation,
              pending.segment == segment,
              pending.awaitingRecordId == nil || pending.awaitingRecordId == recordId else { return }
        finishNavigation(pending, recorder: recorder)
    }

    public func completePendingNavigation(
        token: UInt64,
        recorder: ObservabilityRecorder?
    ) {
        guard navigationGeneration == token, let pending = pendingNavigation else { return }
        finishNavigation(pending, recorder: recorder)
    }

    public func cancelPendingNavigation() {
        guard pendingNavigation != nil else { return }
        navigationGeneration &+= 1
        pendingNavigation = nil
    }

    public func recordSegmentLoadFailure(
        segment: ReviewSegment,
        errorMessage: String,
        recorder: ObservabilityRecorder?
    ) {
        if pendingNavigation?.segment == segment {
            navigationGeneration &+= 1
            pendingNavigation = nil
        }
        recorder?.recordErrorAndRecovery(
            category: .database,
            source: "review_list",
            code: "segment_load_failed",
            message: ObsSanitizer.sanitizeText(errorMessage, maxLength: 256),
            recovery: nil,
            extra: ["skill": segment.rawValue]
        )
    }

    public func recordSegmentLoadRetry(
        segment: ReviewSegment,
        recorder: ObservabilityRecorder?
    ) {
        recorder?.recordErrorAndRecovery(
            category: .database,
            source: "review_list",
            code: "segment_load_failed",
            message: "retry_\(segment.rawValue)",
            recovery: .retry,
            extra: ["skill": segment.rawValue]
        )
    }

    public func recordDetailCacheHit(
        segment: ReviewSegment,
        recordId: Int64,
        cacheHits: Int64,
        cacheMisses: Int64,
        cacheEvictions: Int64,
        recorder: ObservabilityRecorder?,
        completeNavigation: Bool = true
    ) {
        recordDetailPerfSample(
            segment: segment,
            recordId: recordId,
            durationMs: 0,
            cacheOutcome: .hit,
            status: .ok,
            recorder: recorder
        )
        recordCacheMetricsIfNonEmpty(
            segment: segment,
            hits: cacheHits,
            misses: cacheMisses,
            evictions: cacheEvictions,
            recorder: recorder
        )
        if completeNavigation {
            completeRecordNavigation(segment: segment, recordId: recordId, recorder: recorder)
        }
    }

    public func recordDetailLoadSuccess(
        segment: ReviewSegment,
        recordId: Int64,
        durationMs: Double,
        cacheOutcome: ReviewDetailCacheOutcome,
        cacheHits: Int64,
        cacheMisses: Int64,
        cacheEvictions: Int64,
        recorder: ObservabilityRecorder?
    ) {
        recordDetailPerfSample(
            segment: segment,
            recordId: recordId,
            durationMs: durationMs,
            cacheOutcome: cacheOutcome,
            status: .ok,
            recorder: recorder
        )
        recordCacheMetricsIfNonEmpty(
            segment: segment,
            hits: cacheHits,
            misses: cacheMisses,
            evictions: cacheEvictions,
            recorder: recorder
        )
        completeRecordNavigation(segment: segment, recordId: recordId, recorder: recorder)
    }

    public func recordDetailMissing(
        segment: ReviewSegment,
        recordId: Int64,
        durationMs: Double,
        cacheOutcome: ReviewDetailCacheOutcome,
        cacheHits: Int64,
        cacheMisses: Int64,
        cacheEvictions: Int64,
        recorder: ObservabilityRecorder?
    ) {
        clearPendingNavigationIfMatching(segment: segment, recordId: recordId)
        recordDetailPerfSample(
            segment: segment,
            recordId: recordId,
            durationMs: durationMs,
            cacheOutcome: cacheOutcome,
            status: .missing,
            recorder: recorder
        )
        recordCacheMetricsIfNonEmpty(
            segment: segment,
            hits: cacheHits,
            misses: cacheMisses,
            evictions: cacheEvictions,
            recorder: recorder
        )
        recorder?.recordErrorAndRecovery(
            category: .database,
            source: "review_detail",
            code: "detail_record_missing",
            message: "missing_\(segment.rawValue)_detail_\(recordId)",
            recovery: nil,
            extra: ["skill": segment.rawValue, "record_id": "\(recordId)"]
        )
    }

    public func recordDetailLoadFailure(
        segment: ReviewSegment,
        recordId: Int64,
        durationMs: Double,
        cacheOutcome: ReviewDetailCacheOutcome,
        errorMessage: String,
        cacheHits: Int64,
        cacheMisses: Int64,
        cacheEvictions: Int64,
        recorder: ObservabilityRecorder?
    ) {
        clearPendingNavigationIfMatching(segment: segment, recordId: recordId)
        recordDetailPerfSample(
            segment: segment,
            recordId: recordId,
            durationMs: durationMs,
            cacheOutcome: cacheOutcome,
            status: .error,
            recorder: recorder
        )
        recordCacheMetricsIfNonEmpty(
            segment: segment,
            hits: cacheHits,
            misses: cacheMisses,
            evictions: cacheEvictions,
            recorder: recorder
        )
        recorder?.recordErrorAndRecovery(
            category: .database,
            source: "review_detail",
            code: "detail_load_failed",
            message: ObsSanitizer.sanitizeText(errorMessage, maxLength: 256),
            recovery: nil,
            extra: ["skill": segment.rawValue, "record_id": "\(recordId)"]
        )
    }

    public func recordDetailLoadRetry(
        segment: ReviewSegment,
        recordId: Int64,
        recorder: ObservabilityRecorder?
    ) {
        recorder?.recordErrorAndRecovery(
            category: .database,
            source: "review_detail",
            code: "detail_load_failed",
            message: "retry_\(segment.rawValue)_detail",
            recovery: .retry,
            extra: ["skill": segment.rawValue, "record_id": "\(recordId)"]
        )
    }

    private func finishNavigation(_ pending: ReviewPendingNavigation, recorder: ObservabilityRecorder?) {
        navigationGeneration &+= 1
        pendingNavigation = nil
        let nowNs = clockNs()
        let deltaNs = nowNs >= pending.startNs ? (nowNs - pending.startNs) : 0
        let elapsedMs = Double(deltaNs) / 1_000_000.0
        recorder?.recordNavigationLatency(from: pending.from, to: pending.to, durationMs: elapsedMs)
    }

    private func clearPendingNavigationIfMatching(segment: ReviewSegment, recordId: Int64) {
        guard let pending = pendingNavigation,
              pending.segment == segment,
              pending.awaitingRecordId == nil || pending.awaitingRecordId == recordId else { return }
        navigationGeneration &+= 1
        pendingNavigation = nil
    }

    private func recordDetailPerfSample(
        segment: ReviewSegment,
        recordId: Int64,
        durationMs: Double,
        cacheOutcome: ReviewDetailCacheOutcome,
        status: ReviewDetailLoadStatus,
        recorder: ObservabilityRecorder?
    ) {
        guard durationMs.isFinite, durationMs >= 0 else { return }
        let roundedMs = (durationMs * 1000.0).rounded() / 1000.0
        recorder?.recordPerfSample(
            kind: .database,
            metricName: Self.detailLoadMetricName,
            value: roundedMs,
            unit: "ms",
            meta: [
                "skill": segment.rawValue,
                "record_id": "\(recordId)",
                "cache_outcome": cacheOutcome.rawValue,
                "status": status.rawValue,
            ]
        )
    }

    private func recordCacheMetricsIfNonEmpty(
        segment: ReviewSegment,
        hits: Int64,
        misses: Int64,
        evictions: Int64,
        recorder: ObservabilityRecorder?
    ) {
        guard hits + misses > 0 else { return }
        recorder?.recordCacheHitRate(
            cacheName: Self.detailCacheName(for: segment),
            hits: hits,
            misses: misses,
            evictions: evictions
        )
    }
}

public struct ReviewClipMutationToken: Equatable, Sendable {
    public let scopeEpoch: UInt64
    public let generation: UInt64
}

public struct ReviewClipState {
    private var _texts: [String] = []
    private var exactIndex: ExactClipPhraseIndex = .empty
    public var texts: [String] {
        get { _texts }
        set {
            _texts = newValue
            exactIndex = ExactClipPhraseIndex(texts: newValue)
        }
    }
    public var version: UInt64 = 0
    private var optimisticTexts: [String: String] = [:]
    private var optimisticRemovedTexts: [String: String] = [:]
    private var mutationGenerations: [String: UInt64] = [:]
    private var nextGeneration: UInt64 = 0
    private var scopeEpoch: UInt64 = 0

    public init(texts: [String] = [], version: UInt64 = 0) {
        self._texts = texts
        self.exactIndex = ExactClipPhraseIndex(texts: texts)
        self.version = version
    }

    public func contains(_ candidate: String) -> Bool {
        exactIndex.contains(candidate)
    }

    public mutating func reset(clearTexts: Bool = false) {
        scopeEpoch &+= 1
        optimisticTexts.removeAll()
        optimisticRemovedTexts.removeAll()
        mutationGenerations.removeAll()
        if clearTexts {
            if !_texts.isEmpty { version &+= 1 }
            _texts = []
            exactIndex = .empty
        }
    }

    public mutating func replace(with loaded: [String], bumpVersion: Bool = false) {
        var merged = loaded.filter { optimisticRemovedTexts[$0.dsTrimmed.lowercased()] == nil }
        let mergedKeys = Set(merged.map { $0.dsTrimmed.lowercased() })
        for (key, value) in optimisticTexts where !mergedKeys.contains(key) {
            merged.append(value)
        }
        let changed = merged != _texts
        if changed {
            _texts = merged
            exactIndex = ExactClipPhraseIndex(texts: merged)
        }
        if bumpVersion || changed { version &+= 1 }
    }

    @discardableResult
    public mutating func applyOptimistic(_ selectedText: String) -> ReviewClipMutationToken {
        nextGeneration &+= 1
        let token = ReviewClipMutationToken(scopeEpoch: scopeEpoch, generation: nextGeneration)
        guard let trimmed = selectedText.dsNonEmpty else { return token }
        let key = trimmed.lowercased()
        mutationGenerations[key] = token.generation
        optimisticRemovedTexts.removeValue(forKey: key)
        if !contains(trimmed) {
            _texts.append(trimmed)
            exactIndex.insert(trimmed)
            optimisticTexts[key] = trimmed
            version &+= 1
        }
        return token
    }

    public mutating func rollback(_ selectedText: String, token: ReviewClipMutationToken? = nil) {
        guard let key = selectedText.dsNonEmpty?.lowercased() else { return }
        if let token, (token.scopeEpoch != scopeEpoch || mutationGenerations[key] != token.generation) { return }
        guard optimisticTexts.removeValue(forKey: key) != nil else { return }
        let prev = _texts.count
        _texts.removeAll { $0.dsTrimmed.lowercased() == key }
        if _texts.count != prev {
            exactIndex = ExactClipPhraseIndex(texts: _texts)
            version &+= 1
        }
    }

    public mutating func confirm(_ selectedText: String?, token: ReviewClipMutationToken? = nil) {
        guard let trimmed = selectedText?.dsNonEmpty else { return }
        let key = trimmed.lowercased()
        if let token, (token.scopeEpoch != scopeEpoch || mutationGenerations[key] != token.generation) { return }
        optimisticTexts.removeValue(forKey: key)
        guard !contains(trimmed) else { return }
        _texts.append(trimmed)
        exactIndex.insert(trimmed)
        version &+= 1
    }

    @discardableResult
    public mutating func applyOptimisticRemoval(_ selectedText: String) -> ReviewClipMutationToken {
        nextGeneration &+= 1
        let token = ReviewClipMutationToken(scopeEpoch: scopeEpoch, generation: nextGeneration)
        guard let trimmed = selectedText.dsNonEmpty else { return token }
        let key = trimmed.lowercased()
        mutationGenerations[key] = token.generation
        optimisticTexts.removeValue(forKey: key)
        if let existing = _texts.first(where: { $0.dsTrimmed.lowercased() == key }) {
            optimisticRemovedTexts[key] = existing
            _texts.removeAll { $0.dsTrimmed.lowercased() == key }
            exactIndex = ExactClipPhraseIndex(texts: _texts)
            version &+= 1
        }
        return token
    }

    public mutating func rollbackRemoval(_ selectedText: String, token: ReviewClipMutationToken? = nil) {
        guard let key = selectedText.dsNonEmpty?.lowercased() else { return }
        if let token, (token.scopeEpoch != scopeEpoch || mutationGenerations[key] != token.generation) { return }
        guard let restored = optimisticRemovedTexts.removeValue(forKey: key) else { return }
        guard !contains(restored) else { return }
        _texts.append(restored)
        exactIndex.insert(restored)
        version &+= 1
    }

    public mutating func confirmRemoval(_ selectedText: String?, token: ReviewClipMutationToken? = nil) {
        guard let key = selectedText?.dsNonEmpty?.lowercased() else { return }
        if let token, (token.scopeEpoch != scopeEpoch || mutationGenerations[key] != token.generation) { return }
        optimisticRemovedTexts.removeValue(forKey: key)
        let prevCount = _texts.count
        _texts.removeAll { $0.dsTrimmed.lowercased() == key }
        if _texts.count != prevCount {
            exactIndex = ExactClipPhraseIndex(texts: _texts)
            version &+= 1
        }
    }
}

public struct ReviewClipSaveContext {
    let databaseManager: DatabaseManager
    var observabilityRecorder: ObservabilityRecorder? = nil
    let deleteScope: StudyClipMatchScope
    let isClipped: (String) -> Bool
    let beginOptimisticSave: (String) -> SelectionClipOptimisticHooks
    let beginOptimisticRemove: (String) -> SelectionClipOptimisticHooks
    let onError: (String) -> Void
    let onRemoveError: (String) -> Void

    @MainActor
    public func isDraftClipped(_ draft: SelectionClipDraft) -> Bool {
        let resolved = SelectionClipHostController.resolvedSelectedText(for: draft)
        return isClipped(draft.selectedText) || (!resolved.isEmpty && resolved != draft.selectedText && isClipped(resolved))
    }

    @MainActor
    public static func standard(
        databaseManager: DatabaseManager,
        clipState: Binding<ReviewClipState>,
        deleteScope: StudyClipMatchScope = .exactContext,
        observabilityRecorder: ObservabilityRecorder? = nil,
        onClipSaved: (() -> Void)? = nil,
        onClipRemoved: (() -> Void)? = nil,
        onDataChanged: (() -> Void)? = nil,
        onShowNotice: ((String, DSStatusPill.Kind) -> Void)? = nil
    ) -> Self {
        Self(
            databaseManager: databaseManager,
            observabilityRecorder: observabilityRecorder,
            deleteScope: deleteScope,
            isClipped: { clipState.wrappedValue.contains($0) },
            beginOptimisticSave: { selectedText in
                let token = clipState.wrappedValue.applyOptimistic(selectedText)
                return SelectionClipOptimisticHooks(
                    confirm: {
                        clipState.wrappedValue.confirm(selectedText, token: token)
                        if let onClipSaved { onClipSaved() } else { onDataChanged?() }
                    },
                    rollback: {
                        clipState.wrappedValue.rollback(selectedText, token: token)
                    }
                )
            },
            beginOptimisticRemove: { selectedText in
                let token = clipState.wrappedValue.applyOptimisticRemoval(selectedText)
                return SelectionClipOptimisticHooks(
                    confirm: {
                        clipState.wrappedValue.confirmRemoval(selectedText, token: token)
                        if let onClipRemoved { onClipRemoved() }
                        else if let onClipSaved { onClipSaved() }
                        else { onDataChanged?() }
                    },
                    rollback: {
                        clipState.wrappedValue.rollbackRemoval(selectedText, token: token)
                    }
                )
            },
            onError: { onShowNotice?("保存词句失败：\($0)", .error) },
            onRemoveError: { onShowNotice?("取消收录失败：\($0)", .error) }
        )
    }
}

@MainActor
public final class ReviewMultiPaneClipCoordinator<Pane: Hashable>: ObservableObject {
    @MainActor
    struct Slot {
        let anchorRef = ReviewOverlayAnchorRef()
        let clipBox: SelectionClipHostBox
        let lookupBox = DictionaryLookupHostBox()
        var clipController: SelectionClipHostController { clipBox.controller }
        var lookupStore: DictionaryLookupStore { lookupBox.store }
    }

    let selectionCoordinator = ReviewTextSelectionCoordinator()
    private let mutationChain = SelectionClipMutationChain()
    private let slots: [Pane: Slot]
    private let orderedSlots: [Slot]

    public init(paneBoxes: [(Pane, SelectionClipHostBox)]) {
        let built = paneBoxes.map { ($0.0, Slot(clipBox: $0.1)) }
        slots = Dictionary(uniqueKeysWithValues: built)
        orderedSlots = built.map(\.1)
        orderedSlots.forEach { $0.clipController.mutationChain = mutationChain }
    }

    func slot(for pane: Pane) -> Slot { slots[pane] ?? orderedSlots[0] }
    func anchorRef(for pane: Pane) -> ReviewOverlayAnchorRef { slot(for: pane).anchorRef }
    public func clipController(for pane: Pane) -> SelectionClipHostController { slot(for: pane).clipController }
    func lookupStore(for pane: Pane) -> DictionaryLookupStore { slot(for: pane).lookupStore }
    var hasActiveDraft: Bool { orderedSlots.contains { $0.clipController.activeDraft != nil } }
    var hasPinnedDraft: Bool {
        orderedSlots.contains { $0.clipController.activeDraft != nil && $0.clipController.presentationMode == .pinned }
    }

    func dismissOthers(except pane: Pane) {
        let keep = clipController(for: pane)
        orderedSlots.forEach { if $0.clipController !== keep { $0.clipController.dismiss() } }
    }
    func dismissAllClips() { orderedSlots.forEach { $0.clipController.dismiss() } }
    func clearAllLookups() { orderedSlots.forEach { $0.lookupStore.clear() } }

    func dismissAll() {
        dismissAllClips()
        clearAllLookups()
        LocalDictionaryPopoverPresenter.shared.dismiss()
        selectionCoordinator.clearSelection()
    }

    func present(in pane: Pane, draft: SelectionClipDraft, saveTrigger: String? = nil) {
        dismissOthers(except: pane)
        clipController(for: pane).present(draft, saveTrigger: saveTrigger)
    }

    public func saveDraft(
        _ draft: SelectionClipDraft, in pane: Pane, save: ReviewClipSaveContext,
        trigger: String? = nil, clearSelection: (() -> Void)? = nil
    ) {
        guard draft.selectedText.dsNonEmpty != nil else { return }
        dismissOthers(except: pane)
        let host = clipController(for: pane)
        if let recorder = save.observabilityRecorder { host.observabilityRecorder = recorder }
        let effectiveSelected = SelectionClipHostController.resolvedSelectedText(for: draft)
        let hooks = save.beginOptimisticSave(effectiveSelected)
        if host.save(
            draft, databaseManager: save.databaseManager, trigger: trigger,
            onSaved: hooks.confirm, onError: save.onError,
            onSaveRollback: { _ in hooks.rollback() }
        ) {
            if let clearSelection { clearSelection() } else { selectionCoordinator.clearSelection() }
        }
    }

    public func removeDraft(
        _ draft: SelectionClipDraft, in pane: Pane, save: ReviewClipSaveContext,
        trigger: String? = nil, clearSelection: (() -> Void)? = nil
    ) {
        guard draft.selectedText.dsNonEmpty != nil else { return }
        dismissOthers(except: pane)
        orderedSlots.forEach { $0.clipController.clearSessionSaved(for: draft) }
        let host = clipController(for: pane)
        if let recorder = save.observabilityRecorder { host.observabilityRecorder = recorder }
        let effectiveSelected = SelectionClipHostController.resolvedSelectedText(for: draft)
        let hooks = save.beginOptimisticRemove(effectiveSelected)
        if host.remove(
            draft, databaseManager: save.databaseManager, scope: save.deleteScope, trigger: trigger,
            onRemoved: hooks.confirm, onError: save.onRemoveError,
            onRemoveRollback: { _ in hooks.rollback() }
        ) {
            if let clearSelection { clearSelection() } else { selectionCoordinator.clearSelection() }
        }
    }

    public func toggleDraft(
        _ draft: SelectionClipDraft, in pane: Pane, save: ReviewClipSaveContext,
        trigger: String? = nil, clearSelection: (() -> Void)? = nil
    ) {
        if save.isDraftClipped(draft) {
            removeDraft(draft, in: pane, save: save, trigger: trigger, clearSelection: clearSelection)
        } else {
            saveDraft(draft, in: pane, save: save, trigger: trigger, clearSelection: clearSelection)
        }
    }

    public func toggleDirectPhrase(
        in pane: Pane, phrase: String, contextSentence: String, noteHint: String,
        skill: Skill, sourceTest: String, sourceURL: String = "",
        save: ReviewClipSaveContext, trigger: String = "bookmark"
    ) {
        guard let cleanPhrase = phrase.dsNonEmpty else { return }
        let finalCtx = contextSentence.dsNonEmpty ?? cleanPhrase
        let r = StudyClip.resolveHighlightRange(selectedText: cleanPhrase, contextSentence: finalCtx, start: 0, end: cleanPhrase.count)
        let draft = SelectionClipDraft(
            selectedText: cleanPhrase, contextSentence: finalCtx, highlightStart: r.start, highlightEnd: r.end,
            note: "", meaning: noteHint.dsTrimmed, skill: skill, sourceTest: sourceTest.dsTrimmed,
            sourceURL: sourceURL, anchorX: 0, anchorY: 0, anchorWidth: 0, anchorHeight: 0,
            overlapsHighlight: false, pageHighlightCount: 0
        )
        toggleDraft(draft, in: pane, save: save, trigger: trigger)
    }

    func toggleDirectSelection(
        in pane: Pane, payload: ReviewClipSelectionPayload, skill: Skill, sourceTest: String,
        sourceURL: String = "", save: ReviewClipSaveContext, trigger: String = "bookmark",
        clearSelection: (() -> Void)? = nil
    ) {
        toggleDraft(
            payload.toSelectionClipDraft(skill: skill, sourceTest: sourceTest.dsTrimmed, sourceURL: sourceURL),
            in: pane, save: save, trigger: trigger, clearSelection: clearSelection
        )
    }

    func quickSaveSelection(
        in pane: Pane, payload: ReviewClipSelectionPayload, skill: Skill, sourceTest: String,
        sourceURL: String = "", save: ReviewClipSaveContext, clearSelection: (() -> Void)? = nil
    ) {
        saveDraft(
            payload.toSelectionClipDraft(skill: skill, sourceTest: sourceTest.dsTrimmed, sourceURL: sourceURL),
            in: pane, save: save, trigger: "quick", clearSelection: clearSelection
        )
    }
}

struct ReviewClipPaneHost<Pane: Hashable, Content: View>: View {
    let coordinator: ReviewMultiPaneClipCoordinator<Pane>
    let pane: Pane
    let clipTargetContext: ReviewClipTargetContext
    let save: ReviewClipSaveContext
    var isSuppressed = false
    var onLookUp: ((SelectionClipDraft) -> Bool)? = nil
    var onClearSelection: (() -> Void)? = nil
    @ViewBuilder let content: () -> Content

    var body: some View {
        let host = coordinator.clipController(for: pane)
        ClipHostContainer(
            anchorRef: coordinator.anchorRef(for: pane), host: host, databaseManager: save.databaseManager,
            lookupStore: coordinator.lookupStore(for: pane), observabilityRecorder: save.observabilityRecorder,
            isSuppressed: isSuppressed, deleteScope: save.deleteScope,
            isDraftClipped: { save.isDraftClipped($0) },
            selectionCoordinator: coordinator.selectionCoordinator, clipTargetContext: clipTargetContext,
            onLookUp: onLookUp, onClearSelection: onClearSelection,
            onError: save.onError, onRemoveError: save.onRemoveError,
            onBeginOptimisticSave: save.beginOptimisticSave,
            onBeginOptimisticRemove: { selectedText in
                coordinator.dismissOthers(except: pane)
                return save.beginOptimisticRemove(selectedText)
            },
            content: content
        )
    }
}

extension ReviewClipPaneHost {
    init(
        coordinator: ReviewMultiPaneClipCoordinator<Pane>, pane: Pane,
        clipTargetContext: ReviewClipTargetContext, clippedTexts: [String],
        save: ReviewClipSaveContext,
        beforePresent: (() -> Void)? = nil, onLookUp: ((SelectionClipDraft) -> Bool)? = nil,
        onClearSelection: (() -> Void)? = nil, onContextClearSelection: (() -> Void)? = nil,
        @ViewBuilder content: @escaping (ClippableTextContext) -> Content
    ) {
        let ctx = ClippableTextContext(
            clippedTexts: clippedTexts, overlayAnchorRef: coordinator.anchorRef(for: pane),
            selectionCoordinator: coordinator.selectionCoordinator,
            onClipSelection: { [weak coordinator] payload in
                beforePresent?()
                coordinator?.present(in: pane, draft: payload.toSelectionClipDraft(
                    skill: clipTargetContext.skill, sourceTest: clipTargetContext.sourceTest.dsTrimmed,
                    sourceURL: clipTargetContext.sourceURL
                ))
            },
            onQuickClip: { [weak coordinator] payload in
                beforePresent?()
                coordinator?.quickSaveSelection(
                    in: pane, payload: payload, skill: clipTargetContext.skill,
                    sourceTest: clipTargetContext.sourceTest, sourceURL: clipTargetContext.sourceURL, save: save
                )
            },
            onToggleDirectClip: { [weak coordinator] payload in
                beforePresent?()
                coordinator?.toggleDirectSelection(
                    in: pane, payload: payload, skill: clipTargetContext.skill,
                    sourceTest: clipTargetContext.sourceTest, sourceURL: clipTargetContext.sourceURL, save: save
                )
            },
            onClearSelection: onContextClearSelection ?? { coordinator.dismissAllClips() },
            onLookUp: { [weak coordinator] term, point in
                if let cleaned = term.dsNonEmpty { coordinator?.lookupStore(for: pane).trigger(term: cleaned, at: point) }
            }
        )
        self.init(
            coordinator: coordinator, pane: pane, clipTargetContext: clipTargetContext, save: save,
            onLookUp: onLookUp, onClearSelection: onClearSelection
        ) { content(ctx) }
    }
}

enum ReviewTextSpanSearch {
    static func isASCIIAlnum(_ ch: Character) -> Bool { ch.isASCII && (ch.isLetter || ch.isNumber) }

    static func isWordBoundarySafe(
        _ range: Range<String.Index>, in text: String,
        checkLeading: Bool, checkTrailing: Bool, allowUnderscore: Bool = false
    ) -> Bool {
        let isWord: (Character) -> Bool = { isASCIIAlnum($0) || (allowUnderscore && $0 == "_") }
        if checkLeading && range.lowerBound > text.startIndex && isWord(text[text.index(before: range.lowerBound)]) { return false }
        if checkTrailing && range.upperBound < text.endIndex && isWord(text[range.upperBound]) { return false }
        return true
    }

    static func enclosingSentence(for range: Range<String.Index>, in text: String, fallback: String? = nil) -> String {
        let extracted = ReviewSentenceExtractor.extract(selectedRange: NSRange(range, in: text), in: text).contextSentence
        return extracted.isEmpty ? (fallback ?? text.dsTrimmed) : extracted
    }

    static func findRange(
        of needle: String, in haystack: String, passes: [(String.CompareOptions, Bool)],
        occupied: [Range<String.Index>] = [], checkEndpoints: Bool = true, allowUnderscore: Bool = false
    ) -> Range<String.Index>? {
        guard !needle.isEmpty, !haystack.isEmpty else { return nil }
        let isWord: (Character) -> Bool = { isASCIIAlnum($0) || (allowUnderscore && $0 == "_") }
        let checkL = !checkEndpoints || (needle.first.map(isWord) ?? false)
        let checkR = !checkEndpoints || (needle.last.map(isWord) ?? false)
        for (options, requireBoundary) in passes {
            var start = haystack.startIndex
            while start < haystack.endIndex,
                  let found = haystack.range(of: needle, options: options, range: start..<haystack.endIndex) {
                if !occupied.contains(where: { $0.overlaps(found) })
                    && (!requireBoundary || isWordBoundarySafe(
                        found, in: haystack, checkLeading: checkL, checkTrailing: checkR, allowUnderscore: allowUnderscore
                    )) { return found }
                start = found.upperBound
            }
        }
        return nil
    }

    static func findWordBoundedRange(
        of needle: String, in haystack: String,
        options: String.CompareOptions = [.caseInsensitive], allowUnderscore: Bool = false
    ) -> Range<String.Index>? {
        findRange(of: needle, in: haystack, passes: [(options, true)], allowUnderscore: allowUnderscore)
    }

    static func buildClippableTargets(
        in text: String, items: [(phrase: String, fallbackContext: String, hint: String)]
    ) -> [ReviewClippableTarget] {
        var targets: [ReviewClippableTarget] = []
        var seen = Set<String>()
        var occupied: [Range<String.Index>] = []
        let passes: [(String.CompareOptions, Bool)] = [([], false), ([.caseInsensitive, .diacriticInsensitive], false)]
        for item in items {
            guard let phrase = item.phrase.dsNonEmpty, seen.insert(phrase.lowercased()).inserted else { continue }
            let enclosing = findRange(of: phrase, in: text, passes: passes, occupied: occupied).map { found in
                occupied.append(found)
                return enclosingSentence(for: found, in: text, fallback: text.dsTrimmed)
            } ?? item.fallbackContext.dsNonEmpty ?? text
            targets.append(.init(phrase: phrase, context: enclosing, meaningHint: item.hint))
        }
        return targets
    }
}

extension View {
    func reviewLeadingFill() -> some View { frame(minWidth: 0, maxWidth: .infinity, alignment: .leading) }

    func reviewProseHeaderFrame() -> some View {
        padding(.top, DS.Space.splitInset)
            .padding(.horizontal, DS.Space.splitInset)
            .frame(maxWidth: DS.Layout.proseMaxWidth + DS.Space.splitInset * 2, alignment: .leading)
            .frame(maxWidth: .infinity, alignment: .center)
    }

    @MainActor
    func reviewPaneHover(isSurfaceActive: Bool, hoverState: ScrollReadingFocusCoordinator.PaneHoverState) -> some View {
        onHover { hovering in
            hoverState.setHovered(isSurfaceActive && hovering)
        }
        .onChange(of: isSurfaceActive) { _, active in
            if !active { hoverState.setHovered(false) }
        }
        .onDisappear {
            hoverState.setHovered(false)
        }
    }
}

struct SubjectivePaneVersion: Hashable {
    let recordId: Int64
    let epoch: UInt64
    let sourceTest, sourceUrl: String
    let clippedMatcherId: ObjectIdentifier
    let isActive: Bool
    var contentRevision: UInt64 = 0
    var tag = 0, isLoading = false, statusRaw = ""
    var selectedItemId: Int64?
    var scrollToken: UUID?
}

extension ReviewSentenceExpansionStore {
    @MainActor
    func handleNavigationEvent(
        _ event: NSEvent, scope: AnyHashable, expandableIndices: [Int], defaultIndex: Int?, beforeStep: () -> Void,
        surface: String = "", entityMeta: [String: String]? = nil
    ) -> Bool {
        let prefs = WorkbenchPreferencesStore.shared
        if prefs.matchesCancel(event, isTextInputFocused: WindowKeyDownMonitor.isTextInputFocused(in: event.window)) {
            let collapsed = collapseAll(in: scope, defaultIndex: defaultIndex)
            if collapsed, !surface.isEmpty {
                WindowKeyDownMonitor.recordHandledShortcut(
                    actionId: "sentence_collapse_all", surface: surface, event: event, meta: entityMeta
                )
            }
            return collapsed
        }
        guard !expandableIndices.isEmpty else { return false }
        if prefs.matches(.nextItem, event: event) {
            beforeStep()
            let target = step(delta: 1, expandableIndices: expandableIndices, in: scope, defaultIndex: defaultIndex)
            if !surface.isEmpty {
                var meta = entityMeta ?? [:]
                if let target { meta["sentence_index"] = "\(target)" }
                WindowKeyDownMonitor.recordHandledShortcut(
                    actionId: "sentence_next", surface: surface, event: event, meta: meta
                )
            }
            return true
        }
        if prefs.matches(.previousItem, event: event) {
            beforeStep()
            let target = step(delta: -1, expandableIndices: expandableIndices, in: scope, defaultIndex: defaultIndex)
            if !surface.isEmpty {
                var meta = entityMeta ?? [:]
                if let target { meta["sentence_index"] = "\(target)" }
                WindowKeyDownMonitor.recordHandledShortcut(
                    actionId: "sentence_prev", surface: surface, event: event, meta: meta
                )
            }
            return true
        }
        return false
    }
}

struct ReviewProseScrollPane<Content: View>: View {
    let coordinateSpaceName: String
    let coordinator: ScrollReadingFocusCoordinator
    var topPadding: CGFloat = DS.Space.splitInset
    var bottomPadding: CGFloat = DS.Space.splitInset
    let onScrollActivity: () -> Void
    let onClearSelection: () -> Void
    @ViewBuilder let content: () -> Content

    var body: some View {
        ScrollView(.vertical) {
            VStack(alignment: .leading, spacing: 0) {
                ReviewScrollActivitySentinel(
                    coordinateSpaceName: coordinateSpaceName, coordinator: coordinator, onScrollActivity: onScrollActivity
                )
                content()
                    .padding(.top, topPadding).padding(.bottom, bottomPadding).padding(.horizontal, DS.Space.splitInset)
                    .frame(maxWidth: DS.Layout.proseMaxWidth + DS.Space.splitInset * 2, alignment: .leading)
                    .frame(maxWidth: .infinity, alignment: .center)
            }
            .background {
                Color.clear.contentShape(Rectangle()).obsTap(
                    controlId: "review_prose_clear_selection",
                    meta: ["source": "prose_inner"],
                    action: onClearSelection
                )
            }
        }
        .background {
            Color.clear.contentShape(Rectangle()).obsTap(
                controlId: "review_prose_clear_selection",
                meta: ["source": "prose_outer"],
                action: onClearSelection
            )
        }
        .coordinateSpace(name: coordinateSpaceName)
    }
}

struct ReviewSentenceScrollPane<ScrollID: Hashable, Content: View>: View {
    let coordinateSpaceName: String
    let coordinator: ScrollReadingFocusCoordinator
    let expansionStore: ReviewSentenceExpansionStore
    let scope: AnyHashable
    let clipContext: ClippableTextContext
    @Binding var scrollViewportHeight: CGFloat
    @Binding var hasUserScrolled: Bool
    var topScrollToken: UUID?
    var topScrollAnchorId: String?
    let onScrollDismissOverlay: () -> Void
    let scrollTargetId: (Int) -> ScrollID
    @ViewBuilder let content: () -> Content

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @StateObject private var viewportHeightBox = UnobservedBox<CGFloat>(0)

    var body: some View {
        ScrollViewReader { scrollProxy in
            ReviewProseScrollPane(
                coordinateSpaceName: coordinateSpaceName, coordinator: coordinator,
                onScrollActivity: {
                    onScrollDismissOverlay()
                    if !hasUserScrolled {
                        if viewportHeightBox.value > 0 { scrollViewportHeight = viewportHeightBox.value }
                        hasUserScrolled = true
                    }
                },
                onClearSelection: {
                    clipContext.selectionCoordinator.clearSelection()
                    clipContext.onClearSelection()
                },
                content: content
            )
            .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { height in
                guard height.isFinite, height > 0 else { return }
                viewportHeightBox.value = height
                if hasUserScrolled, abs(scrollViewportHeight - height) >= 0.5 { scrollViewportHeight = height }
            }
            .onChange(of: topScrollToken) { _, _ in
                if let anchor = topScrollAnchorId { reviewWithoutAnimation { scrollProxy.scrollTo(anchor, anchor: .top) } }
            }
            .onChange(of: expansionStore.scrollRequest) { _, request in
                guard let request, request.scope == scope else { return }
                let targetId = scrollTargetId(request.index)
                if let anim = SentenceExpansionMotion.scrollAnimation(reduceMotion: reduceMotion) {
                    withAnimation(anim) { scrollProxy.scrollTo(targetId, anchor: .center) }
                } else {
                    scrollProxy.scrollTo(targetId, anchor: .center)
                }
            }
        }
    }
}

enum ReviewQuestionMutationHelper {
    private static func replacing(
        _ item: QuestionItem, isGuessed: Bool? = nil, autoErrorType: String? = nil, agyErrorType: String? = nil
    ) -> QuestionItem {
        QuestionItem(
            id: item.id, logId: item.logId, qNum: item.qNum, part: item.part,
            questionType: item.questionType, questionText: item.questionText,
            userAnswer: item.userAnswer, correctAnswer: item.correctAnswer,
            isCorrect: item.isCorrect, isGuessed: isGuessed ?? item.isGuessed,
            autoErrorType: autoErrorType ?? item.autoErrorType,
            agyErrorType: agyErrorType ?? item.agyErrorType, agyDiagnosis: item.agyDiagnosis,
            groupIndex: item.groupIndex, optionsJson: item.optionsJson,
            officialExplanation: item.officialExplanation, evidenceAnchorJson: item.evidenceAnchorJson
        )
    }

    static func applyingGuessedToggle(_ isGuessed: Bool, to item: QuestionItem) -> QuestionItem {
        let lucky = ListeningErrorType.guessedLucky.rawValue
        if isGuessed {
            return item.isCorrect ? replacing(item, isGuessed: true, autoErrorType: item.autoErrorType.dsNonEmpty ?? lucky) : item
        }
        return replacing(
            item, isGuessed: false,
            autoErrorType: (item.isCorrect && item.autoErrorType == lucky) ? "" : item.autoErrorType,
            agyErrorType: (item.isCorrect && item.agyErrorType == lucky) ? "" : item.agyErrorType
        )
    }

    static func applyingErrorType(_ errorType: String?, to item: QuestionItem) -> QuestionItem {
        replacing(item, agyErrorType: errorType?.dsTrimmed ?? "")
    }

    static func revertingGuessed(from previous: QuestionItem, into current: QuestionItem, revertAgyErrorType: Bool) -> QuestionItem {
        replacing(
            current,
            isGuessed: previous.isGuessed,
            autoErrorType: previous.autoErrorType,
            agyErrorType: revertAgyErrorType ? previous.agyErrorType : nil
        )
    }

    static func revertingErrorType(from previous: QuestionItem, into current: QuestionItem) -> QuestionItem {
        replacing(current, agyErrorType: previous.agyErrorType)
    }

    static func resolveGroupImagePaths(for groups: [QuestionGroup], attachmentStore: AttachmentStore) -> [Int: [String]] {
        var result: [Int: [String]] = [:]
        func resolve(_ relPath: String?) -> String? {
            relPath?.dsNonEmpty.flatMap(attachmentStore.existingFileURL(forRelativePath:))?.standardizedFileURL.path(percentEncoded: false)
        }
        for group in groups {
            var resolved = ObjectiveReviewNavigation.collectUniqueTexts([(group.imageLocalPaths ?? []).compactMap(resolve)])
            let remotes = ObjectiveReviewNavigation.collectUniqueTexts([(group.imageUrls ?? []).compactMap(\.dsNonEmpty)])
            if resolved.count < remotes.count {
                resolved = ObjectiveReviewNavigation.collectUniqueTexts([
                    resolved, remotes.compactMap { resolve(attachmentStore.cachedRelativePath(forRemoteURL: $0)) },
                ])
            }
            if !resolved.isEmpty { result[group.groupIndex] = resolved }
        }
        return result
    }
}

enum ReviewFormatting {
    static func band(_ value: Double?) -> String {
        value.flatMap { $0.isFinite ? DashboardChartStyle.formatOneDecimal($0) : nil } ?? "—"
    }

    struct TFNGRubricParts: Equatable {
        struct LegendRow: Equatable { let label, description: String }
        let intro: String
        let legend: [LegendRow]
    }

    private static let trailingBlankUnderscoreRegex = try? NSRegularExpression(pattern: #"\s*_{2,}\s*$"#)
    private static let listOfHeadingsPoolRegex = try? NSRegularExpression(
        pattern: #"\bList\s+of\s+Headings\s+i\b"#, options: [.caseInsensitive]
    )
    private static let leadingQuestionsPrefixRegex = try? NSRegularExpression(
        pattern: #"^Questions?\s+\d+(?:\s*(?:[-–—]|\band\b)\s*\d+)?\s*[\.:]?\s*"#, options: [.caseInsensitive]
    )
    private static let rubricSentenceGapRegex = try? NSRegularExpression(pattern: #"(?<=[.?!])\s+(?=[A-Z])"#)
    private static let rubricOptionListRegex = try? NSRegularExpression(
        pattern: #"(?<![A-Za-z])[A-H](?:,\s*[A-H])*(?:\s+or\s+[A-H])(?![A-Za-z])"#
    )
    private static let rubricOptionLetterRegex = try? NSRegularExpression(pattern: #"\b[A-H]\b"#)
    static let inlineBlankRegex = try? NSRegularExpression(pattern: #"(?<!\d)(\d{1,2})\s*_{2,}"#)

    private static let rubricRangeRegexes: [(NSRegularExpression, String)] = {
        [
            (#"\b(\d{1,2})-(\d{1,2})\b"#, "$1–$2"),
            (#"(?<![A-Za-z])([A-Z])-([A-Z])(?![A-Za-z])"#, "$1–$2"),
            (#"\b(i)-([ivx]+)\b"#, "$1–$2"),
        ].compactMap { p, t in (try? NSRegularExpression(pattern: p)).map { ($0, t) } }
    }()

    private static let tfngMarkerTriples: [(String, String, String, NSRegularExpression, NSRegularExpression, NSRegularExpression)] = {
        [("TRUE", "FALSE", "NOT GIVEN"), ("YES", "NO", "NOT GIVEN")].compactMap { a, b, c in
            guard let r1 = try? NSRegularExpression(pattern: #"\b"# + a + #"\s+(?=if\s+)"#),
                  let r2 = try? NSRegularExpression(pattern: #"\b"# + b + #"\s+(?=if\s+)"#),
                  let r3 = try? NSRegularExpression(pattern: #"\b"# + c + #"\s+(?=if\s+)"#)
            else { return nil }
            return (a, b, c, r1, r2, r3)
        }
    }()

    private static let rubricBoldRegexes: [NSRegularExpression] = {
        [
            #"ONE WORD AND/OR A NUMBER"#, #"NO MORE THAN (?:TWO|THREE) WORDS AND/OR A NUMBER"#,
            #"NO MORE THAN (?:TWO|THREE) WORDS"#, #"ONE WORD ONLY"#, #"A NUMBER ONLY"#,
            #"\b(?:TWO|THREE|FOUR|FIVE|SIX)\s+(?:letters|answers)\b"#, #"\b(?:TWO|THREE|FOUR|FIVE|SIX)\b"#,
            #"\bNB\b"#, #"\b(?:TRUE|FALSE|NOT GIVEN|YES|NO)\b"#,
            #"(?<![A-Za-z])[A-Z]\s*[-–—]\s*[A-Z](?![A-Za-z])"#, #"\b[ivx]+\s*[-–—]\s*[ivx]+\b"#,
        ].compactMap { try? NSRegularExpression(pattern: $0) }
    }()

    private static func nsRange(_ s: String, range: Range<String.Index>? = nil) -> NSRange {
        NSRange(range ?? s.startIndex..<s.endIndex, in: s)
    }

    private static func replace(_ s: String, regex: NSRegularExpression?, with template: String) -> String {
        regex?.stringByReplacingMatches(in: s, range: nsRange(s), withTemplate: template) ?? s
    }

    static func stripTrailingBlankUnderscores(_ raw: String) -> String {
        replace(raw, regex: trailingBlankUnderscoreRegex, with: "")
            .replacingOccurrences(of: " .", with: ".").replacingOccurrences(of: " ,", with: ",").dsTrimmed
    }

    static func cleanGroupRubric(_ rawInstruction: String, fallbackQuestionText: String? = nil) -> String {
        var text = rawInstruction.collapsedReviewWhitespace.dsTrimmed
        if (text.isEmpty || text.lowercased().hasSuffix("from the")), let fallback = fallbackQuestionText {
            let collapsed = fallback.collapsedReviewWhitespace
            let poolRange = listOfHeadingsPoolRegex?.firstMatch(in: collapsed, range: nsRange(collapsed))
                .flatMap { Range($0.range, in: collapsed) }
                ?? collapsed.range(of: "List of Headings", options: [.caseInsensitive, .backwards])
            if let r = poolRange, let cand = String(collapsed[..<r.lowerBound]).dsNonEmpty, cand.count > text.count { text = cand }
        }
        text = replace(text, regex: leadingQuestionsPrefixRegex, with: "")
        for p in [",", ".", "?", ":", ";"] { text = text.replacingOccurrences(of: " \(p)", with: p) }
        for (regex, template) in rubricRangeRegexes { text = replace(text, regex: regex, with: template) }
        return text.dsTrimmed
    }

    static func splitRubricParagraphs(_ rubric: String) -> [String] {
        guard let trimmed = rubric.dsNonEmpty else { return [] }
        guard let ms = rubricSentenceGapRegex?.matches(in: trimmed, range: nsRange(trimmed)), !ms.isEmpty else { return [trimmed] }
        let abbrevs = ["e.g.", "i.e.", "mr.", "mrs.", "ms.", "dr.", "st.", "no."]
        var segments: [String] = []
        var start = trimmed.startIndex
        for match in ms {
            guard let gap = Range(match.range, in: trimmed),
                  !abbrevs.contains(where: trimmed[start..<gap.lowerBound].lowercased().hasSuffix) else { continue }
            if let piece = String(trimmed[start..<gap.lowerBound]).dsNonEmpty { segments.append(piece) }
            start = gap.upperBound
        }
        if let tail = String(trimmed[start...]).dsNonEmpty { segments.append(tail) }
        return segments.isEmpty ? [trimmed] : segments
    }

    static func parseTFNGRubric(_ rubric: String) -> TFNGRubricParts? {
        guard !rubric.isEmpty, rubric.count <= 4000 else { return nil }
        let end = rubric.endIndex
        func find(_ r: NSRegularExpression, from lo: String.Index) -> Range<String.Index>? {
            r.firstMatch(in: rubric, range: nsRange(rubric, range: lo..<end)).flatMap { Range($0.range, in: rubric) }
        }
        for (first, second, third, r1, r2, r3) in tfngMarkerTriples {
            guard let s1 = find(r1, from: rubric.startIndex), let s2 = find(r2, from: s1.upperBound),
                  let s3 = find(r3, from: s2.upperBound),
                  let d1 = String(rubric[s1.upperBound..<s2.lowerBound]).dsNonEmpty,
                  let d2 = String(rubric[s2.upperBound..<s3.lowerBound]).dsNonEmpty,
                  let d3 = String(rubric[s3.upperBound..<end]).dsNonEmpty else { continue }
            return TFNGRubricParts(
                intro: String(rubric[..<s1.lowerBound]).dsTrimmed,
                legend: [.init(label: first, description: d1), .init(label: second, description: d2), .init(label: third, description: d3)]
            )
        }
        return nil
    }

    static func nsFormattedRubricAttributedString(_ rubric: String) -> NSAttributedString {
        let paragraph = ReviewParagraphStyleCache.style(lineSpacing: DS.Font.lineSpacingBodyMultiline)
        let mutable = NSMutableAttributedString(string: rubric, attributes: [
            .font: DS.Font.nsBody, .foregroundColor: DS.Color.nsInkSecondary, .paragraphStyle: paragraph,
        ])
        let fullRange = nsRange(rubric)
        let strongAttrs: [NSAttributedString.Key: Any] = [.font: DS.Font.nsBodyStrong, .foregroundColor: DS.Color.nsInk]
        for regex in rubricBoldRegexes {
            for m in regex.matches(in: rubric, range: fullRange) { mutable.addAttributes(strongAttrs, range: m.range) }
        }
        if let listRegex = rubricOptionListRegex, let letterRegex = rubricOptionLetterRegex {
            for lm in listRegex.matches(in: rubric, range: fullRange) {
                for m in letterRegex.matches(in: rubric, range: lm.range) { mutable.addAttributes(strongAttrs, range: m.range) }
            }
        }
        return mutable
    }

    static func nsInlineBlankAttributedString(
        lineText: String, validQuestionNumbers: Set<Int>, selectedQNum: Int?,
        baseFont: NSFont = DS.Font.nsBody, baseColor: NSColor = DS.Color.nsInk
    ) -> NSAttributedString {
        let paragraph = ReviewParagraphStyleCache.style(lineSpacing: DS.Font.lineSpacingBodyMultiline)
        let baseAttrs: [NSAttributedString.Key: Any] = [.font: baseFont, .foregroundColor: baseColor, .paragraphStyle: paragraph]
        guard let matches = inlineBlankRegex?.matches(in: lineText, range: nsRange(lineText)), !matches.isEmpty else {
            return NSAttributedString(string: lineText, attributes: baseAttrs)
        }
        let result = NSMutableAttributedString()
        func append(_ str: String, font: NSFont = baseFont, color: NSColor = baseColor, highlight: Bool = false) {
            var attrs: [NSAttributedString.Key: Any] = [.font: font, .foregroundColor: color, .paragraphStyle: paragraph]
            if highlight { attrs[.backgroundColor] = DS.Color.nsAccentTint }
            result.append(NSAttributedString(string: str, attributes: attrs))
        }
        var cursor = lineText.startIndex
        for match in matches {
            guard match.numberOfRanges >= 2, let fullRange = Range(match.range, in: lineText),
                  let numRange = Range(match.range(at: 1), in: lineText), let qNum = Int(lineText[numRange]) else { continue }
            if cursor < fullRange.lowerBound { append(String(lineText[cursor..<fullRange.lowerBound])) }
            if validQuestionNumbers.contains(qNum) {
                let sel = selectedQNum == qNum
                append("\(qNum)", font: DS.Font.nsBodyStrong(tabular: true), color: sel ? DS.Color.nsAccent : baseColor, highlight: sel)
                append("\u{00A0}________", color: sel ? DS.Color.nsAccent : DS.Color.nsInkSecondary, highlight: sel)
            } else {
                append(String(lineText[fullRange]))
            }
            cursor = fullRange.upperBound
        }
        if cursor < lineText.endIndex { append(String(lineText[cursor...])) }
        return result
    }
}

enum QuestionPromptClue {
    private static let snippetTrimChars = CharacterSet(charactersIn: " ·•-–—:;")
    private static let blankRegex = try? NSRegularExpression(pattern: #"(?:^|\b)(\d{1,2})\s*_{2,}"#)
    private static let numberedRegex = try? NSRegularExpression(pattern: #"(?:^|\s)(\d{1,2})\s+(?=[A-Za-z0-9"'“‘(])"#)
    private static let rubricEndRegex = try? NSRegularExpression(
        pattern: #"(?:answer\s+sheet\.|for\s+each\s+answer\.|following\s+statements[^.\n]{0,160}\.)"#, options: [.caseInsensitive]
    )

    static func extract(qNum: Int, questionText: String) -> String {
        let cleaned = questionText.collapsedReviewWhitespace
        guard !cleaned.isEmpty else { return "" }
        if let hit = extractBlankSnippet(for: qNum, from: cleaned) ?? extractNumberedStatement(for: qNum, from: cleaned) { return hit }
        let lower = cleaned.lowercased()
        return (lower.hasPrefix("questions ") && lower.contains("write your answers")) ? "" : cleaned.truncatedReviewText(maxChars: 140)
    }

    private static func matchQNum(_ match: NSTextCheckingResult, in text: String) -> Int? {
        match.numberOfRanges >= 2 ? Range(match.range(at: 1), in: text).flatMap { Int(text[$0]) } : nil
    }

    private static func extractBlankSnippet(for qNum: Int, from text: String) -> String? {
        guard let match = blankRegex?.matches(in: text, range: NSRange(text.startIndex..., in: text))
                  .first(where: { matchQNum($0, in: text) == qNum }),
              let blankRange = Range(match.range, in: text) else { return nil }
        var startIdx = rubricEndRegex?.matches(in: text, range: NSRange(text.startIndex..<blankRange.lowerBound, in: text))
            .last.flatMap { Range($0.range, in: text)?.upperBound } ?? text.startIndex
        var idx = startIdx
        while idx < blankRange.lowerBound {
            let next = text.index(after: idx)
            if "·•\n".contains(text[idx]) { startIdx = next }
            else if ".?!".contains(text[idx]) && next < blankRange.lowerBound && text[next] == " " { startIdx = text.index(after: next) }
            idx = next
        }
        var endIdx = text.endIndex
        idx = blankRange.upperBound
        while idx < text.endIndex {
            let next = text.index(after: idx)
            if "·•\n".contains(text[idx]) || (".?!".contains(text[idx]) && (next == text.endIndex || text[next] == " ")) {
                endIdx = "·•\n".contains(text[idx]) ? idx : next
                break
            }
            idx = next
        }
        return String(text[startIdx..<endIdx]).trimmingCharacters(in: snippetTrimChars)
            .collapsedReviewWhitespace.replacingOccurrences(of: " .", with: ".").replacingOccurrences(of: " ,", with: ",")
            .dsNonEmpty?.truncatedReviewText(maxChars: 150)
    }

    private static func extractNumberedStatement(for qNum: Int, from text: String) -> String? {
        guard let matches = numberedRegex?.matches(in: text, range: NSRange(text.startIndex..., in: text)),
              let chosen = matches.last(where: { matchQNum($0, in: text) == qNum }),
              let matchRange = Range(chosen.range, in: text) else { return nil }
        let nextEnd = matches.first { m in
            Range(m.range, in: text).map { $0.lowerBound >= matchRange.upperBound && matchQNum(m, in: text) == qNum + 1 } ?? false
        }.flatMap { Range($0.range, in: text)?.lowerBound } ?? text.endIndex
        let normalized = String(text[matchRange.upperBound..<nextEnd]).collapsedReviewWhitespace
        return normalized.count >= 6 ? normalized.truncatedReviewText(maxChars: 150) : nil
    }
}

struct ReviewFlowLayout: Layout {
    var horizontalSpacing: CGFloat = DS.Space.s2
    var verticalSpacing: CGFloat = DS.Space.s2

    struct Cache {
        var subviewCount = 0
        var boundedWidth: CGFloat?
        var boundedResult: CGSize = .zero
        var boundedSizes: [CGSize] = []
        var unconstrainedResult: CGSize?
    }

    func makeCache(subviews: Subviews) -> Cache {
        var cache = Cache(subviewCount: subviews.count)
        cache.boundedSizes.reserveCapacity(subviews.count)
        return cache
    }

    func updateCache(_ cache: inout Cache, subviews: Subviews) { cache = makeCache(subviews: subviews) }

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout Cache) -> CGSize {
        let count = subviews.count
        guard count > 0 else { return .zero }
        if let width = proposal.width, width.isFinite {
            if cache.subviewCount == count, let cached = cache.boundedWidth, abs(cached - width) < 0.001 { return cache.boundedResult }
            cache.boundedSizes.removeAll(keepingCapacity: true)
            let result = CGSize(width: width, height: layoutRows(subviews, maxWidth: width) { cache.boundedSizes.append($0) }.1)
            (cache.subviewCount, cache.boundedWidth, cache.boundedResult) = (count, width, result)
            return result
        }
        if proposal.width == nil, cache.subviewCount == count, let cached = cache.unconstrainedResult { return cached }
        let laid = layoutRows(subviews, maxWidth: proposal.width ?? .greatestFiniteMagnitude)
        let result = CGSize(width: proposal.width ?? laid.0, height: laid.1)
        if proposal.width == nil { (cache.subviewCount, cache.unconstrainedResult) = (count, result) }
        return result
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout Cache) {
        guard !subviews.isEmpty else { return }
        let useCached = cache.subviewCount == subviews.count && cache.boundedSizes.count == subviews.count
            && (cache.boundedWidth.map { abs($0 - bounds.width) < 0.001 } ?? false)
        _ = layoutRows(
            subviews, origin: bounds.origin, maxWidth: bounds.width,
            cachedSizes: useCached ? cache.boundedSizes : nil, place: true
        )
    }

    private func layoutRows(
        _ subviews: Subviews, origin: CGPoint = .zero, maxWidth: CGFloat,
        cachedSizes: [CGSize]? = nil, place: Bool = false, onMeasure: (CGSize) -> Void = { _ in }
    ) -> (CGFloat, CGFloat) {
        let subProposal = ProposedViewSize(width: maxWidth, height: nil)
        var x: CGFloat = 0, y: CGFloat = 0, rowH: CGFloat = 0, maxW: CGFloat = 0
        for (idx, subview) in subviews.enumerated() {
            let size = cachedSizes?[idx] ?? subview.sizeThatFits(subProposal)
            onMeasure(size)
            if x > 0 && x + horizontalSpacing + size.width > maxWidth {
                y += rowH + verticalSpacing
                x = 0
                rowH = 0
            }
            if x > 0 { x += horizontalSpacing }
            let placedW = place ? min(size.width, maxWidth) : size.width
            if place { subview.place(at: CGPoint(x: origin.x + x, y: origin.y + y), proposal: .init(width: placedW, height: size.height)) }
            x += placedW
            rowH = max(rowH, size.height)
            maxW = max(maxW, x)
        }
        return (maxW, rowH > 0 ? y + rowH : 0)
    }
}

struct ReviewLeadBarLayout: Layout {
    private static let offset = 2 + DS.Space.s3

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        guard subviews.count == 2 else { return .zero }
        let contentSize = subviews[1].sizeThatFits(.init(width: proposal.width.map { max(0, $0 - Self.offset) }, height: nil))
        return CGSize(width: proposal.width ?? (Self.offset + contentSize.width), height: contentSize.height)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        guard subviews.count == 2 else { return }
        subviews[0].place(at: bounds.origin, proposal: .init(width: 2, height: bounds.height))
        subviews[1].place(
            at: CGPoint(x: bounds.minX + Self.offset, y: bounds.minY),
            proposal: .init(width: max(0, bounds.width - Self.offset), height: bounds.height)
        )
    }
}

private struct ScrollOffsetPreferenceKey: PreferenceKey {
    static let defaultValue: CGFloat = 0
    static func reduce(value: inout CGFloat, nextValue: () -> CGFloat) { value = nextValue() }
}

struct ReviewScrollActivitySentinel: View {
    let coordinateSpaceName: String
    let coordinator: ScrollReadingFocusCoordinator
    var onScrollActivity: (() -> Void)?
    @State private var lastReportedY: CGFloat?

    var body: some View {
        GeometryReader { proxy in
            Color.clear.preference(key: ScrollOffsetPreferenceKey.self, value: proxy.frame(in: .named(coordinateSpaceName)).minY)
        }
        .frame(height: 0)
        .onPreferenceChange(ScrollOffsetPreferenceKey.self) { minY in
            guard minY.isFinite else { return }
            if let prev = lastReportedY, abs(prev - minY) >= 1.0 {
                onScrollActivity?()
                coordinator.reportScrollActivity()
            }
            lastReportedY = minY
        }
    }
}

struct ReviewScrollFocusRowReporter: View {
    let rowId: AnyHashable
    let coordinateSpaceName: String
    let viewportHeight: CGFloat
    let coordinator: ScrollReadingFocusCoordinator?

    private static func bucket(_ value: CGFloat) -> Int {
        value.isFinite ? Int((min(max(value, -100_000), 100_000) / 4).rounded()) : 0
    }

    var body: some View {
        GeometryReader { proxy in
            let rect = proxy.frame(in: .named(coordinateSpaceName))
            let key = SIMD3(Self.bucket(rect.minY), Self.bucket(rect.height), Self.bucket(viewportHeight))
            let report = {
                guard rect.minY.isFinite, rect.height.isFinite, viewportHeight.isFinite else { return }
                coordinator?.reportRowFrame(id: rowId, frame: rect, viewportHeight: viewportHeight)
            }
            Color.clear.onAppear(perform: report).onChange(of: key) { _, _ in report() }
                .onDisappear { coordinator?.removeRowFrame(id: rowId) }
        }
    }
}
