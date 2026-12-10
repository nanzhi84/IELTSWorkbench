import Darwin
import Foundation
import SQLite3

private extension String {
    @inline(__always) var trimmed: String { DataDomainUtil.trimWS(self) }
}

public enum DatabaseError: Error, LocalizedError, Sendable {
    case openFailed(path: String, message: String)
    case prepareFailed(sql: String, message: String)
    case executionFailed(sql: String, message: String)
    case invalidData(String)

    public var errorDescription: String? {
        switch self {
        case .openFailed(let path, let message): return "Failed to open SQLite database at \(path): \(message)"
        case .prepareFailed(let sql, let message): return "SQLite prepare failed (\(message)): \(sql)"
        case .executionFailed(let sql, let message): return "SQLite execution failed (\(message)): \(sql)"
        case .invalidData(let reason): return "Invalid database data: \(reason)"
        }
    }
}

/// Aggregated refresh payload returned in a single call for UI workbench refreshes.
public struct WorkbenchRefreshBundle: Sendable {
    public let snapshot: DashboardSnapshot
    public let changeToken: String
    public let mutationEpoch: UInt64
}

/// Complete off-MainActor hydration bundle for an objective (Listening/Reading) review log.
public struct ObjectiveLogReviewBundle: Sendable {
    public let logId: Int64
    public let items: [QuestionItem]
    public let materials: [PracticeMaterial]
    public let recoveredGroups: RecoveredQuestionGroupBundle
}

/// Lexicographical capture richness score eliminating scalar-sum aliasing
/// (`(partCount, tier, itemCount, cachedMediaCount, detailScore)`).
public struct CaptureRichnessScore: Comparable, Equatable, Hashable, Sendable {
    public let partCount: Int
    public let tier: Int
    public let itemCount: Int
    public let cachedMediaCount: Int
    public let detailScore: Int

    public init(partCount: Int, tier: Int, itemCount: Int, cachedMediaCount: Int, detailScore: Int) {
        self.partCount = partCount
        self.tier = tier
        self.itemCount = itemCount
        self.cachedMediaCount = cachedMediaCount
        self.detailScore = detailScore
    }

    public static func < (lhs: CaptureRichnessScore, rhs: CaptureRichnessScore) -> Bool {
        (lhs.partCount, lhs.tier, lhs.itemCount, lhs.cachedMediaCount, lhs.detailScore)
            < (rhs.partCount, rhs.tier, rhs.itemCount, rhs.cachedMediaCount, rhs.detailScore)
    }

    internal struct ObjectiveAccumulator {
        let skill: Skill?
        let validRange: ClosedRange<Int>
        var blockCount = 0
        var groupCount = 0
        var audioCount = 0
        var imageCount = 0
        var cachedMediaCount = 0
        var hasUncachedMedia = false
        var hasAnyRow = false
        var materialParts = Set<Int>()
        var partState: [Int: (hasBlocks: Bool, hasAudio: Bool)] = [:]

        init(skill: Skill?) {
            self.skill = skill
            self.validRange = (skill == .reading) ? 1...3 : 1...4
        }

        mutating func addMaterial(
            part: Int, blocks: Int, groups: Int, audioUrl: String, audioLocal: String, isCached: (String) -> Bool
        ) {
            hasAnyRow = true
            if validRange.contains(part) { materialParts.insert(part) }
            blockCount += blocks
            groupCount += groups
            let hasAudio = !audioUrl.isEmpty || !audioLocal.isEmpty
            if hasAudio {
                audioCount += 1
                if isCached(audioLocal) { cachedMediaCount += 1 } else { hasUncachedMedia = true }
            }
            let prev = partState[part] ?? (false, false)
            partState[part] = (prev.hasBlocks || blocks > 0, prev.hasAudio || hasAudio)
        }

        mutating func addGroupImages(
            urls: [String]?, locals: [String]?, requiresDiagram: Bool = false, isCached: (String) -> Bool
        ) {
            let remoteCount = (urls ?? []).filter { !$0.trimmed.isEmpty }.count
            let trimmedLocals = (locals ?? []).map(\.trimmed).filter { !$0.isEmpty }
            let cachedCount = trimmedLocals.filter(isCached).count
            imageCount += max(remoteCount, trimmedLocals.count)
            cachedMediaCount += cachedCount
            if remoteCount > cachedCount || cachedCount < trimmedLocals.count || (requiresDiagram && cachedCount == 0) {
                hasUncachedMedia = true
            }
        }

        func finalize(itemCount: Int, expectedParts: Set<Int>) -> (score: CaptureRichnessScore, hasUncached: Bool, incomplete: Bool) {
            let incomplete = expectedParts.count > 1 && expectedParts.contains { part in
                guard let s = partState[part], s.hasBlocks else { return true }
                return skill == .listening && !s.hasAudio
            }
            let score = CaptureRichnessScore.objectiveScore(
                itemCount: itemCount, blockCount: blockCount, groupCount: groupCount,
                audioCount: audioCount, imageCount: imageCount, cachedMediaCount: cachedMediaCount,
                coveredParts: expectedParts.union(materialParts), hasAnyRow: hasAnyRow, hasIncompletePartMaterials: incomplete
            )
            return (score, hasUncachedMedia || incomplete, incomplete)
        }
    }

    /// Evaluates a `CaptureDraft` into a non-aliasing `CaptureRichnessScore`.
    public static func evaluate(_ draft: CaptureDraft, attachmentStore: AttachmentStore? = nil) -> CaptureRichnessScore {
        let isCached: (String) -> Bool = { isCachedLocal($0, in: attachmentStore) }
        switch draft {
        case .objectiveTest(let objective):
            var acc = ObjectiveAccumulator(skill: objective.skill)
            let itemParts = Set(objective.items.map(\.part).filter { acc.validRange.contains($0) })
            for m in objective.materials {
                acc.addMaterial(
                    part: m.part, blocks: m.contentBlocks.count, groups: m.questionGroups.count,
                    audioUrl: m.audioUrl.trimmed, audioLocal: m.audioLocalPath.trimmed, isCached: isCached
                )
                for g in m.questionGroups { acc.addGroupImages(urls: g.imageUrls, locals: g.imageLocalPaths, isCached: isCached) }
            }
            return acc.finalize(itemCount: objective.items.count, expectedParts: itemParts).score

        case .writing(let w):
            let primaryLocal = w.imagePath.trimmed
            let primaryImage = !primaryLocal.isEmpty || !w.imageUrl.trimmed.isEmpty
            let extraUrls = w.extraImageUrls.filter { !$0.trimmed.isEmpty }
            let extraLocals = w.extraImagePaths.map(\.trimmed).filter { !$0.isEmpty }
            return Self.writingScore(
                hasPrompt: !w.promptText.trimmed.isEmpty, hasEssay: !w.essayText.trimmed.isEmpty, wordCount: w.wordCount,
                imageCount: (primaryImage ? 1 : 0) + max(extraUrls.count, extraLocals.count),
                cachedMediaCount: (isCached(primaryLocal) ? 1 : 0) + extraLocals.filter(isCached).count
            )

        case .speaking(let s):
            return Self.evaluateSpeakingItems(s.questions, isCached: isCached) {
                ($0.part, $0.examinerQuestion, $0.questionAudioUrl, $0.questionAudioLocalPath, $0.userAudioUrl, $0.userAudioLocalPath)
            }.score

        case .snapshot:
            return CaptureRichnessScore(partCount: 0, tier: 0, itemCount: 0, cachedMediaCount: 0, detailScore: 0)
        }
    }

    internal static func evaluateSpeakingItems<S: Sequence>(
        _ items: S, isCached: (String) -> Bool,
        extract: (S.Element) -> (part: Int, question: String, qUrl: String, qLocal: String, uUrl: String, uLocal: String)
    ) -> (score: CaptureRichnessScore, hasUncachedMedia: Bool) {
        var distinctParts = Set<Int>()
        var turnCount = 0
        var recorded = 0
        var qAudio = 0
        var prompts = 0
        var cached = 0
        var hasUncached = false

        func trackAudio(_ url: String, _ local: String, count: inout Int) {
            let trimmedLocal = local.trimmed
            guard !url.trimmed.isEmpty || !trimmedLocal.isEmpty else { return }
            count += 1
            if isCached(trimmedLocal) { cached += 1 } else { hasUncached = true }
        }
        for item in items {
            turnCount += 1
            let f = extract(item)
            if (1...3).contains(f.part) { distinctParts.insert(f.part) }
            if !f.question.trimmed.isEmpty { prompts += 1 }
            trackAudio(f.qUrl, f.qLocal, count: &qAudio)
            trackAudio(f.uUrl, f.uLocal, count: &recorded)
        }
        let score = Self.speakingScore(
            turnCount: turnCount, distinctParts: distinctParts,
            recordedCount: recorded, questionAudioCount: qAudio, promptCount: prompts, cachedMediaCount: cached
        )
        return (score, hasUncached)
    }

    internal static func objectiveScore(
        itemCount: Int, blockCount: Int, groupCount: Int, audioCount: Int, imageCount: Int,
        cachedMediaCount: Int, coveredParts: Set<Int>, hasAnyRow: Bool, hasIncompletePartMaterials: Bool
    ) -> CaptureRichnessScore {
        let partCount = !coveredParts.isEmpty ? coveredParts.count : ((itemCount > 0 || hasAnyRow) ? 1 : 0)
        let hasMaterials = blockCount > 0 || groupCount > 0
        let hasMedia = audioCount > 0 || imageCount > 0
        let rawTier = (hasMaterials && hasMedia) ? 3 : ((hasMaterials || hasMedia) ? 2 : 1)
        return CaptureRichnessScore(
            partCount: partCount, tier: hasIncompletePartMaterials ? min(rawTier, 2) : rawTier,
            itemCount: itemCount, cachedMediaCount: cachedMediaCount,
            detailScore: itemCount + blockCount * 4 + groupCount * 8 + (audioCount + imageCount) * 20
        )
    }

    internal static func writingScore(
        hasPrompt: Bool, hasEssay: Bool, wordCount: Int, imageCount: Int, cachedMediaCount: Int
    ) -> CaptureRichnessScore {
        let tier = (hasPrompt && hasEssay && imageCount > 0) ? 3 : ((hasPrompt && hasEssay) ? 2 : 1)
        return CaptureRichnessScore(
            partCount: 1, tier: tier, itemCount: wordCount, cachedMediaCount: cachedMediaCount,
            detailScore: wordCount + imageCount * 50 + (hasPrompt ? 20 : 0)
        )
    }

    internal static func speakingScore(
        turnCount: Int, distinctParts: Set<Int>, recordedCount: Int,
        questionAudioCount: Int, promptCount: Int, cachedMediaCount: Int
    ) -> CaptureRichnessScore {
        let partCount = !distinctParts.isEmpty ? distinctParts.count : (turnCount == 0 ? 0 : 1)
        let tier = (recordedCount > 0 && questionAudioCount > 0 && promptCount > 0) ? 3
            : (recordedCount > 0 && promptCount > 0) ? 2 : (turnCount > 0 ? 1 : 0)
        return CaptureRichnessScore(
            partCount: partCount, tier: tier, itemCount: turnCount, cachedMediaCount: cachedMediaCount,
            detailScore: turnCount * 10 + recordedCount * 40 + questionAudioCount * 20 + promptCount * 5
        )
    }

    private static func isCachedLocal(_ path: String, in store: AttachmentStore?) -> Bool {
        !path.isEmpty && !isRemotePath(path) && (store.map { $0.existingFileURL(forRelativePath: path) != nil } ?? true)
    }

    internal static func isRemotePath(_ path: String) -> Bool {
        let lower = path.lowercased()
        return lower.hasPrefix("http://") || lower.hasPrefix("https://")
    }
}

/// Persisted richness & media caching snapshot for an existing captured attempt.
public struct PersistedCaptureRichness: Equatable, Sendable {
    public let tier: Int
    public let detailScore: Int
    public let essayNormalizedText: String?
    public let hasUncachedMedia: Bool
    public let partCount: Int
    public let itemCount: Int
    public let cachedMediaCount: Int
    public let hasIncompletePartMaterials: Bool
    public let speakingTurnStamps: [String: PersistedSpeakingTurnStamp]?

    public var isIncomplete: Bool { hasUncachedMedia || hasIncompletePartMaterials }

    public var richnessScore: CaptureRichnessScore {
        CaptureRichnessScore(
            partCount: partCount, tier: tier, itemCount: itemCount,
            cachedMediaCount: cachedMediaCount, detailScore: detailScore
        )
    }

    public init(
        tier: Int, detailScore: Int, essayNormalizedText: String? = nil, hasUncachedMedia: Bool = false,
        partCount: Int = 0, itemCount: Int = 0, cachedMediaCount: Int = 0,
        hasIncompletePartMaterials: Bool = false, speakingTurnStamps: [String: PersistedSpeakingTurnStamp]? = nil
    ) {
        self.tier = tier
        self.detailScore = detailScore
        self.essayNormalizedText = essayNormalizedText
        self.hasUncachedMedia = hasUncachedMedia
        self.partCount = partCount
        self.itemCount = itemCount
        self.cachedMediaCount = cachedMediaCount
        self.hasIncompletePartMaterials = hasIncompletePartMaterials
        self.speakingTurnStamps = speakingTurnStamps
    }

    internal init(
        score: CaptureRichnessScore, essayNormalizedText: String? = nil, hasUncachedMedia: Bool = false,
        hasIncompletePartMaterials: Bool = false, speakingTurnStamps: [String: PersistedSpeakingTurnStamp]? = nil
    ) {
        self.init(
            tier: score.tier, detailScore: score.detailScore, essayNormalizedText: essayNormalizedText,
            hasUncachedMedia: hasUncachedMedia, partCount: score.partCount, itemCount: score.itemCount,
            cachedMediaCount: score.cachedMediaCount, hasIncompletePartMaterials: hasIncompletePartMaterials,
            speakingTurnStamps: speakingTurnStamps
        )
    }

    /// Preserves the 4-field canonical equality contract (`tier`, `detailScore`, `essayNormalizedText`, `hasUncachedMedia`).
    public static func == (lhs: PersistedCaptureRichness, rhs: PersistedCaptureRichness) -> Bool {
        lhs.tier == rhs.tier && lhs.detailScore == rhs.detailScore
            && lhs.essayNormalizedText == rhs.essayNormalizedText && lhs.hasUncachedMedia == rhs.hasUncachedMedia
    }

    public func shouldUpgrade(for incoming: CaptureDraft, attachmentStore: AttachmentStore? = nil) -> Bool {
        if isIncomplete || CaptureRichnessScore.evaluate(incoming, attachmentStore: attachmentStore) > richnessScore { return true }
        if case .writing(let writing) = incoming {
            let incomingEssay = DatabaseManager.canonicalWritingComparisonText(writing.essayText)
            let persistedEssay = DatabaseManager.canonicalWritingComparisonText(essayNormalizedText ?? "")
            if !incomingEssay.isEmpty && incomingEssay != persistedEssay { return true }
        }
        if case .speaking(let speaking) = incoming {
            let persistedMap = speakingTurnStamps ?? [:]
            for q in speaking.questions {
                guard let stamp = persistedMap[q.normalizedMergeKey] else { return true }
                if stamp.needsUpgrade(for: q.audioStamp) { return true }
            }
        }
        return false
    }
}

/// Thread-safe SQLite manager bound to the workspace SSOT database (WAL mode).
public final class DatabaseManager: @unchecked Sendable {
    public let databasePath: String
    public let attachmentStore: AttachmentStore

    // MARK: - Per-Connection Prepared Statement Cache

    internal final class SQLiteConnection: @unchecked Sendable {
        private struct CachedStatement {
            let stmt: OpaquePointer
            var inUse: Bool
            var lastUsedTick: UInt64
        }

        let handle: OpaquePointer
        let isReadOnly: Bool
        let databasePath: String
        var transactionDepth = 0

        private var statementCache: [String: CachedStatement] = [:]
        private var useTick: UInt64 = 0
        private var controlStmts: [OpaquePointer?] = Array(repeating: nil, count: 5)
        private var isClosed = false

        init(handle: OpaquePointer, isReadOnly: Bool, databasePath: String) {
            self.handle = handle
            self.isReadOnly = isReadOnly
            self.databasePath = databasePath
        }

        deinit { close() }

        func close() {
            guard !isClosed else { return }
            isClosed = true
            clearStatementCache()
            sqlite3_close_v2(handle)
        }

        func clearStatementCache() {
            for (_, entry) in statementCache { sqlite3_finalize(entry.stmt) }
            statementCache.removeAll(keepingCapacity: false)
            for idx in controlStmts.indices {
                if let s = controlStmts[idx] { sqlite3_finalize(s) }
                controlStmts[idx] = nil
            }
        }

        func lastErrorMessage() -> String { isClosed ? "Database closed" : String(cString: sqlite3_errmsg(handle)) }
        func beginDeferred() throws { _ = try runControl(0, sql: "BEGIN DEFERRED;") }
        func beginImmediate() throws { _ = try runControl(1, sql: "BEGIN IMMEDIATE;") }
        func commitTransaction() throws { _ = try runControl(2, sql: "COMMIT;") }
        func rollbackTransaction() throws { _ = try runControl(3, sql: "ROLLBACK;") }
        func queryDataVersion() throws -> Int64? { isClosed ? nil : try runControl(4, sql: "PRAGMA data_version;") }

        private func runControl(_ slot: Int, sql: String) throws -> Int64? {
            guard !isClosed else { throw DatabaseError.openFailed(path: databasePath, message: "Database handle is closed.") }
            let stmt: OpaquePointer
            if let existing = controlStmts[slot] {
                stmt = existing
            } else {
                stmt = try prepareRaw(sql)
                controlStmts[slot] = stmt
            }
            defer { sqlite3_reset(stmt) }
            let rc = DatabaseManager.stepWithRetryStatic(stmt, resetOnRetry: true)
            if rc == SQLITE_ROW { return sqlite3_column_int64(stmt, 0) }
            if rc == SQLITE_DONE { return nil }
            throw DatabaseError.executionFailed(sql: sql, message: lastErrorMessage())
        }

        func withStatement<T>(_ sql: String, cacheable: Bool = true, _ body: (OpaquePointer) throws -> T) throws -> T {
            guard !isClosed else { throw DatabaseError.openFailed(path: databasePath, message: "Database handle is closed.") }
            let stmt: OpaquePointer
            var cachedKey: String?

            if cacheable, var entry = statementCache[sql], !entry.inUse {
                useTick &+= 1
                entry.inUse = true
                entry.lastUsedTick = useTick
                statementCache[sql] = entry
                stmt = entry.stmt
                cachedKey = sql
            } else {
                stmt = try prepareRaw(sql)
                if cacheable, statementCache[sql] == nil {
                    if statementCache.count >= 128,
                       let evictKey = statementCache.filter({ !$0.value.inUse })
                           .min(by: { $0.value.lastUsedTick < $1.value.lastUsedTick })?.key,
                       let evicted = statementCache.removeValue(forKey: evictKey)
                    {
                        sqlite3_finalize(evicted.stmt)
                    }
                    useTick &+= 1
                    statementCache[sql] = CachedStatement(stmt: stmt, inUse: true, lastUsedTick: useTick)
                    cachedKey = sql
                }
            }

            defer {
                if let key = cachedKey {
                    sqlite3_reset(stmt)
                    sqlite3_clear_bindings(stmt)
                    statementCache[key]?.inUse = false
                } else {
                    sqlite3_finalize(stmt)
                }
            }
            return try body(stmt)
        }

        @inline(__always)
        func stepDone(_ stmt: OpaquePointer, sql: String) throws {
            guard DatabaseManager.stepWithRetryStatic(stmt) == SQLITE_DONE else {
                throw DatabaseError.executionFailed(sql: sql, message: lastErrorMessage())
            }
        }

        @inline(__always)
        func exec(_ sql: String, cacheable: Bool = true, bind: ((OpaquePointer) -> Void)? = nil) throws {
            try withStatement(sql, cacheable: cacheable) { stmt in
                bind?(stmt)
                try stepDone(stmt, sql: sql)
            }
        }

        @inline(__always)
        func execBatch<S: Sequence>(
            _ sql: String, items: S, cacheable: Bool = true, bind: (OpaquePointer, S.Element) throws -> Void
        ) throws {
            try withStatement(sql, cacheable: cacheable) { stmt in
                for item in items {
                    sqlite3_reset(stmt)
                    sqlite3_clear_bindings(stmt)
                    try bind(stmt, item)
                    try stepDone(stmt, sql: sql)
                }
            }
        }

        @inline(__always)
        func queryOne<T>(
            _ sql: String, cacheable: Bool = true, bind: ((OpaquePointer) -> Void)? = nil, map: (OpaquePointer) throws -> T
        ) throws -> T? {
            try withStatement(sql, cacheable: cacheable) { stmt in
                bind?(stmt)
                let rc = DatabaseManager.stepWithRetryStatic(stmt)
                if rc == SQLITE_ROW { return try map(stmt) }
                if rc == SQLITE_DONE { return nil }
                throw DatabaseError.executionFailed(sql: sql, message: lastErrorMessage())
            }
        }

        @inline(__always)
        func forEachRow(
            _ sql: String, cacheable: Bool = true, bind: ((OpaquePointer) -> Void)? = nil, _ row: (OpaquePointer) throws -> Void
        ) throws {
            try withStatement(sql, cacheable: cacheable) { stmt in
                bind?(stmt)
                while true {
                    let rc = DatabaseManager.stepWithRetryStatic(stmt)
                    if rc == SQLITE_ROW { try row(stmt) }
                    else if rc == SQLITE_DONE { break }
                    else { throw DatabaseError.executionFailed(sql: sql, message: lastErrorMessage()) }
                }
            }
        }

        @inline(__always)
        func queryRows<T>(
            _ sql: String, cacheable: Bool = true, reserveCapacity capacity: Int = 0,
            bind: ((OpaquePointer) -> Void)? = nil, map: (OpaquePointer) throws -> T?
        ) throws -> [T] {
            var rows: [T] = []
            if capacity > 0 { rows.reserveCapacity(capacity) }
            try forEachRow(sql, cacheable: cacheable, bind: bind) {
                if let mapped = try map($0) { rows.append(mapped) }
            }
            return rows
        }

        private func prepareRaw(_ sql: String) throws -> OpaquePointer {
            var attempt = 0
            while true {
                var stmt: OpaquePointer?
                let rc = sqlite3_prepare_v2(handle, sql, -1, &stmt, nil)
                if rc == SQLITE_OK, let prepared = stmt { return prepared }
                if let stmt { sqlite3_finalize(stmt) }
                if DatabaseManager.isBusyOrLocked(rc) && attempt < DatabaseManager.maxBusyRetries {
                    DatabaseManager.sleepForBusyRetry(attempt: attempt)
                    attempt += 1
                    continue
                }
                throw DatabaseError.prepareFailed(sql: sql, message: lastErrorMessage())
            }
        }
    }

    // MARK: - Granular Epoch & Data-Version Read-Through Cache

    private struct CacheDomain: OptionSet {
        let rawValue: UInt32
        static let settings      = CacheDomain(rawValue: 1 << 0)
        static let dashboard     = CacheDomain(rawValue: 1 << 1)
        static let objectiveLogs = CacheDomain(rawValue: 1 << 2)
        static let questionItems = CacheDomain(rawValue: 1 << 3)
        static let materials     = CacheDomain(rawValue: 1 << 4)
        static let studyClips    = CacheDomain(rawValue: 1 << 5)
        static let writing       = CacheDomain(rawValue: 1 << 6)
        static let speaking      = CacheDomain(rawValue: 1 << 7)
        static let plans         = CacheDomain(rawValue: 1 << 8)
        static let rawCaptures   = CacheDomain(rawValue: 1 << 9)

        static let all: CacheDomain = [
            .settings, .dashboard, .objectiveLogs, .questionItems, .materials,
            .studyClips, .writing, .speaking, .plans, .rawCaptures,
        ]
        static let dashboardReadDomains: CacheDomain = [
            .dashboard, .objectiveLogs, .questionItems, .writing, .speaking, .plans, .rawCaptures,
        ]
        static let diagnosticsReadDomains: CacheDomain = [.dashboard, .objectiveLogs, .questionItems, .writing, .speaking]
        static let objectiveLogReadDomains: CacheDomain = [.objectiveLogs, .questionItems]
        static let materialBackfillReadDomains: CacheDomain = [.materials, .questionItems]
        static let writingReadDomains: CacheDomain = [.writing, .objectiveLogs]
        static let captureRichnessReadDomains: CacheDomain = [.objectiveLogs, .questionItems, .materials, .writing, .speaking]

        @inline(__always)
        func allBitsSatisfy(_ predicate: (Int) -> Bool) -> Bool {
            var bits = rawValue
            while bits != 0 {
                let idx = bits.trailingZeroBitCount
                if idx < 10 && !predicate(idx) { return false }
                bits &= bits - 1
            }
            return true
        }
    }

    private struct DomainSlots<T> {
        var storage: (T, T, T, T, T, T, T, T, T, T)

        init(repeating v: T) { storage = (v, v, v, v, v, v, v, v, v, v) }

        @inline(__always)
        mutating func mutate(_ domains: CacheDomain, _ transform: (inout T) -> Void) {
            withUnsafeMutableBytes(of: &storage) { raw in
                let ptr = raw.bindMemory(to: T.self)
                _ = domains.allBitsSatisfy {
                    transform(&ptr[$0])
                    return true
                }
            }
        }

        @inline(__always)
        func allSatisfy(_ domains: CacheDomain, _ predicate: (T) -> Bool) -> Bool {
            withUnsafeBytes(of: storage) { raw in
                let ptr = raw.bindMemory(to: T.self)
                return domains.allBitsSatisfy { predicate(ptr[$0]) }
            }
        }

        @inline(__always)
        func elementsEqual(_ other: DomainSlots<T>, for domains: CacheDomain) -> Bool where T: Equatable {
            withUnsafeBytes(of: storage) { lhsRaw in
                withUnsafeBytes(of: other.storage) { rhsRaw in
                    let a = lhsRaw.bindMemory(to: T.self)
                    let b = rhsRaw.bindMemory(to: T.self)
                    return domains.allBitsSatisfy { a[$0] == b[$0] }
                }
            }
        }
    }

    private struct DomainEpochs: Equatable {
        private var slots = DomainSlots<UInt64>(repeating: 1)
        @inline(__always) static func == (lhs: Self, rhs: Self) -> Bool { lhs.slots.elementsEqual(rhs.slots, for: .all) }
        @inline(__always) mutating func bump(_ domains: CacheDomain) { slots.mutate(domains) { $0 &+= 1 } }
        @inline(__always) func matches(_ other: Self, for domains: CacheDomain) -> Bool { slots.elementsEqual(other.slots, for: domains) }
    }

    private struct DomainInFlight {
        private var slots = DomainSlots<Int>(repeating: 0)
        @inline(__always) mutating func adjust(_ domains: CacheDomain, by delta: Int) { slots.mutate(domains) { $0 = max(0, $0 + delta) } }
        @inline(__always) func hasAny(in domains: CacheDomain) -> Bool { !slots.allSatisfy(domains) { $0 <= 0 } }
    }

    private struct StudyClipsNavKey: Hashable {
        let mastered: ClipMasteredFilter
        let filter: ClipNavigationFilter
        let priorityFilter: ClipPriorityFilter
        let sortOrder: ClipSortOrder
    }
    private struct StudyClipsLegacyKey: Hashable {
        let mastered: ClipMasteredFilter
        let skill: Skill?
        let sourceTest: String
        let priorityFilter: ClipPriorityFilter
        let sortOrder: ClipSortOrder
    }
    private typealias QuestionGroupImageBackfillState = (remoteImageCount: Int, localImagePaths: [String], requiresVisualDiagram: Bool)
    private typealias MaterialPartBackfillState = (hasBlocks: Bool, audioLocalPath: String, groupImages: [QuestionGroupImageBackfillState])
    private typealias LogMaterialBackfillSummary = (expectedParts: Set<Int>, partsByNumber: [Int: MaterialPartBackfillState])
    private typealias WritingClipLightEntry = (selectedText: String, createdAt: String, id: Int64)
    private typealias WritingClipSourceBucket = (sourceTest: String, entries: [WritingClipLightEntry])
    private struct WritingClipMatchCacheKey: Hashable {
        let taskType: WritingTaskType
        let testName: String
        let rawStoredTestName: String
        let promptText: String
    }
    private typealias CachedCaptureRichnessEntry = (
        value: PersistedCaptureRichness?, dbAttachmentEpoch: UInt64, storeMutationEpoch: UInt64
    )

    private struct ReadCache {
        static let maxKeyedEntries = 64
        static let maxHeavyClipEntries = 12
        static let maxReviewLogEntries = 24
        static let maxDashboardEntries = 4

        var settings: [String: String]?
        var dashboardSnapshots: [Int: DashboardSnapshot] = [:]
        var dashboardDiagnostics: DashboardDiagnostics?
        var officialBandRecords: [OfficialBandRecord]?
        var practiceLogs: [String: [PracticeLog]] = [:]
        var studyClipsNav: [StudyClipsNavKey: ClipListResult] = [:]
        var studyClipsLegacy: [StudyClipsLegacyKey: ClipListResult] = [:]
        var clipsForConsolidation: [ClipNavigationFilter: [StudyClip]] = [:]
        var clipCounts: [ClipNavigationFilter: Int] = [:]
        var studyClipById: [Int64: StudyClip] = [:]
        var writingClipsBySource: [WritingClipSourceBucket]?
        var writingClippedTexts: [WritingClipMatchCacheKey: [String]] = [:]
        var persistedCaptureRichness: [String: CachedCaptureRichnessEntry] = [:]
        var questionItems: [Int64: [QuestionItem]] = [:]
        var practiceMaterials: [Int64: [PracticeMaterial]] = [:]
        var materialBackfillSummary: [Int64: LogMaterialBackfillSummary]?
        var writingSubmissions: [WritingSubmission]?
        var writingSubmissionById: [Int64: WritingSubmission] = [:]
        var speakingSessions: [SpeakingSession]?
        var speakingSessionById: [Int64: SpeakingSession] = [:]
        var speakingTurns: [Int64: [SpeakingTurn]] = [:]
        var activePlanLoaded = false
        var activePlan: StudyPlan?
        var pendingRawCaptureCount: Int?

        mutating func clearAll() { self = ReadCache() }

        mutating func clear(_ domains: CacheDomain) {
            if domains == .all {
                self = ReadCache()
                return
            }
            if domains.contains(.settings) { settings = nil }
            if !domains.isDisjoint(with: .dashboardReadDomains) { dashboardSnapshots = [:] }
            if !domains.isDisjoint(with: .diagnosticsReadDomains) { dashboardDiagnostics = nil }
            if !domains.isDisjoint(with: .objectiveLogReadDomains) {
                officialBandRecords = nil
                practiceLogs = [:]
            }
            if domains.contains(.questionItems) { questionItems = [:] }
            if domains.contains(.materials) { practiceMaterials = [:] }
            if !domains.isDisjoint(with: .materialBackfillReadDomains) { materialBackfillSummary = nil }
            if domains.contains(.studyClips) {
                studyClipsNav = [:]
                studyClipsLegacy = [:]
                clipsForConsolidation = [:]
                clipCounts = [:]
                studyClipById = [:]
                writingClipsBySource = nil
                writingClippedTexts = [:]
            }
            if !domains.isDisjoint(with: .writingReadDomains) {
                writingSubmissions = nil
                writingSubmissionById = [:]
            }
            if !domains.isDisjoint(with: .captureRichnessReadDomains) { persistedCaptureRichness = [:] }
            if domains.contains(.speaking) {
                speakingSessions = nil
                speakingSessionById = [:]
                speakingTurns = [:]
            }
            if domains.contains(.plans) {
                activePlanLoaded = false
                activePlan = nil
            }
            if domains.contains(.rawCaptures) { pendingRawCaptureCount = nil }
        }

        static func insertBounded<K: Hashable, V>(_ value: V, forKey key: K, into dict: inout [K: V], limit: Int = maxKeyedEntries) {
            if dict.count >= limit && dict[key] == nil { dict.removeAll(keepingCapacity: true) }
            dict[key] = value
        }
    }

    private final class UnsafeSendableBox<T>: @unchecked Sendable {
        var value: T
        init(_ value: T) { self.value = value }
    }

    /// Growable raw buffer for `StudyClip` slices supporting zero-ARC `moveInitialize` merges.
    private final class RawClipBuffer {
        var ptr: UnsafeMutablePointer<StudyClip>
        var count: Int = 0
        var capacity: Int

        init(capacity: Int) {
            let cap = max(16, capacity)
            self.capacity = cap
            self.ptr = UnsafeMutablePointer<StudyClip>.allocate(capacity: cap)
        }

        deinit {
            if count > 0 { ptr.deinitialize(count: count) }
            ptr.deallocate()
        }

        @inline(__always)
        func append(_ element: StudyClip) {
            if count == capacity {
                let newCap = capacity * 2
                let newPtr = UnsafeMutablePointer<StudyClip>.allocate(capacity: newCap)
                newPtr.moveInitialize(from: ptr, count: count)
                ptr.deallocate()
                ptr = newPtr
                capacity = newCap
            }
            ptr.advanced(by: count).initialize(to: element)
            count += 1
        }

        @inline(__always)
        func moveInto(_ dest: UnsafeMutablePointer<StudyClip>) -> Int {
            let n = count
            if n > 0 {
                dest.moveInitialize(from: ptr, count: n)
                count = 0
            }
            return n
        }
    }

    /// O(1) flat byte lookup for `practice_logs.id -> Skill` (0=absent, 1=listening, 2=reading, 3=writing, 4=speaking).
    private struct CompactLogSkillTable {
        var dense: [UInt8]
        var sparse: [Int64: UInt8] = [:]

        init(maxLogId: Int64) {
            self.dense = (maxLogId > 0 && maxLogId <= 65_536) ? Array(repeating: 0, count: Int(maxLogId) + 1) : []
        }

        @inline(__always)
        static func encode(_ skill: Skill) -> UInt8 {
            switch skill {
            case .listening: return 1
            case .reading: return 2
            case .writing: return 3
            case .speaking: return 4
            }
        }

        @inline(__always)
        mutating func set(_ skill: Skill, forLogId logId: Int64) {
            let code = Self.encode(skill)
            if logId >= 0 && logId < Int64(dense.count) { dense[Int(logId)] = code } else { sparse[logId] = code }
        }

        @inline(__always)
        func skillCode(forLogId logId: Int64) -> UInt8 {
            (logId >= 0 && logId < Int64(dense.count)) ? dense[Int(logId)] : (sparse[logId] ?? 0)
        }
    }

    // MARK: - Concurrency & Connection Pool State

    private let writeQueue = DispatchQueue(label: "com.ieltsworkbench.sqlite.writer")
    private static let asyncWorkQueue = DispatchQueue(
        label: "com.ieltsworkbench.sqlite.async", qos: .userInitiated, attributes: .concurrent
    )
    private static let utilityWorkQueue = DispatchQueue(
        label: "com.ieltsworkbench.sqlite.async.utility", qos: .utility, attributes: .concurrent
    )
    private static let backgroundWorkQueue = DispatchQueue(
        label: "com.ieltsworkbench.sqlite.async.background", qos: .background, attributes: .concurrent
    )

    private var writeConn: SQLiteConnection?
    private var lastWriteConnDataVersion: Int64 = 0
    private var hasWriteConnDataVersion: Bool = false
    private let isInMemoryDatabase: Bool

    /// `writeQueue`-confined O(1) dedup index for `upsertStudyClip` matching SQLite `LOWER(TRIM(...))`.
    private struct StudyClipDedupKey: Hashable {
        let selected: String
        let context: String
    }
    private static let maxStudyClipDedupEntries = 16_384
    private var studyClipDedupCache: [StudyClipDedupKey: Int64]?
    private var studyClipDedupById: [Int64: StudyClipDedupKey] = [:]
    private var studyClipDedupHasDuplicates: Bool = false
    private var studyClipDedupBuiltWriterDV: Int64?
    private var studyClipDedupBuiltResetEpoch: UInt64 = 0
    private var studyClipDedupResetEpoch: UInt64 = 0

    private static let readPoolCapacity = 4
    private let readSemaphore = DispatchSemaphore(value: DatabaseManager.readPoolCapacity)
    private let readPoolLock = UnfairLock()
    private var idleReadConnections: [SQLiteConnection] = []

    private let cacheLock = UnfairLock()
    private var versionCheckConn: SQLiteConnection?
    private var lastObservedDataVersion: Int64 = 0
    private var hasObservedDataVersion: Bool = false
    private var readCache = ReadCache()
    private var mutationEpoch: UInt64 = 1
    private var domainEpochs = DomainEpochs()
    private var domainInFlight = DomainInFlight()
    private var attachmentWriteEpoch: UInt64 = 0
    private var inFlightWrites: Int = 0
    private var inFlightObservabilityWrites: Int = 0
    private var lastAllStudyClipCountHint: Int = 256

    private static let currentUserVersion: Int64 = 800
    private static let maxBusyRetries = 6
    private static let busyRetryBaseMicros: UInt32 = 2_000

    public var currentMutationEpoch: UInt64 { cacheLock.withLock { mutationEpoch } }

    private func invalidateAllCacheLocked() {
        readCache.clearAll()
        mutationEpoch &+= 1
        domainEpochs.bump(.all)
        studyClipDedupResetEpoch &+= 1
    }

    public func invalidateReadCache() { cacheLock.withLock { invalidateAllCacheLocked() } }

    public nonisolated func performAsync<T: Sendable>(
        _ work: @escaping @Sendable (DatabaseManager) throws -> T
    ) async throws -> T {
        try await performAsync(qos: .userInitiated, work)
    }

    public nonisolated func performAsync<T: Sendable>(
        qos: DispatchQoS.QoSClass,
        _ work: @escaping @Sendable (DatabaseManager) throws -> T
    ) async throws -> T {
        let queue: DispatchQueue = switch qos {
        case .background: Self.backgroundWorkQueue
        case .utility: Self.utilityWorkQueue
        default: Self.asyncWorkQueue
        }
        return try await withCheckedThrowingContinuation { continuation in
            queue.async {
                do { continuation.resume(returning: try work(self)) }
                catch { continuation.resume(throwing: error) }
            }
        }
    }

    private static func existingDirectoryURL(at url: URL) -> URL? {
        var isDirectory: ObjCBool = false
        guard FileManager.default.fileExists(atPath: url.path, isDirectory: &isDirectory), isDirectory.boolValue else {
            return nil
        }
        return url
    }

    private static func repoLocalDataDirectory(
        currentDirectoryPath: String,
        bundleURL: URL
    ) -> URL? {
        let fm = FileManager.default

        if !currentDirectoryPath.isEmpty {
            let cwdURL = URL(fileURLWithPath: currentDirectoryPath, isDirectory: true).standardizedFileURL
            if let directData = existingDirectoryURL(at: cwdURL.appendingPathComponent("data", isDirectory: true)) {
                return directData
            }
            let packageManifest = cwdURL.appendingPathComponent("Package.swift", isDirectory: false)
            if fm.fileExists(atPath: packageManifest.path) {
                let parentData = cwdURL.deletingLastPathComponent().appendingPathComponent("data", isDirectory: true)
                if let resolved = existingDirectoryURL(at: parentData) {
                    return resolved
                }
            }
        }

        if bundleURL.pathExtension.lowercased() == "app" {
            let standardized = bundleURL.standardizedFileURL
            let symlinkResolved = bundleURL.resolvingSymlinksInPath().standardizedFileURL
            let bundleBases = symlinkResolved.path == standardized.path ? [standardized] : [standardized, symlinkResolved]
            for base in bundleBases {
                let bundleParent = base.deletingLastPathComponent()
                let candidates = [
                    bundleParent.appendingPathComponent("data", isDirectory: true),
                    bundleParent.deletingLastPathComponent().appendingPathComponent("data", isDirectory: true),
                ]
                for candidate in candidates {
                    if let resolved = existingDirectoryURL(at: candidate) {
                        return resolved
                    }
                }
            }
        }

        return nil
    }

    private static func defaultApplicationSupportDirectory(
        environment: [String: String],
        applicationSupportDirectory: URL?
    ) -> URL {
        if let applicationSupportDirectory {
            return applicationSupportDirectory.standardizedFileURL
        }
        if let envHome = DataDomainUtil.nonEmpty(environment["HOME"]) {
            return URL(fileURLWithPath: envHome, isDirectory: true)
                .standardizedFileURL
                .appendingPathComponent("Library", isDirectory: true)
                .appendingPathComponent("Application Support", isDirectory: true)
        }
        if let systemAppSupport = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first {
            return systemAppSupport.standardizedFileURL
        }
        return URL(fileURLWithPath: NSHomeDirectory(), isDirectory: true)
            .standardizedFileURL
            .appendingPathComponent("Library", isDirectory: true)
            .appendingPathComponent("Application Support", isDirectory: true)
    }

    public static func resolveDatabasePath(
        environment: [String: String] = ProcessInfo.processInfo.environment,
        currentDirectoryPath: String = FileManager.default.currentDirectoryPath,
        bundleURL: URL = Bundle.main.bundleURL,
        applicationSupportDirectory: URL? = nil
    ) -> String {
        if let override = DataDomainUtil.nonEmpty(environment["IELTS_DB_PATH"]) {
            return (override as NSString).expandingTildeInPath
        }
        if let localDataDir = repoLocalDataDirectory(currentDirectoryPath: currentDirectoryPath, bundleURL: bundleURL) {
            return localDataDir.appendingPathComponent("ielts.db", isDirectory: false).path
        }
        let appSupportDir = defaultApplicationSupportDirectory(
            environment: environment,
            applicationSupportDirectory: applicationSupportDirectory
        )
        return appSupportDir
            .appendingPathComponent("IELTSWorkbench", isDirectory: true)
            .appendingPathComponent("ielts.db", isDirectory: false)
            .path
    }

    public init(path: String? = nil) throws {
        let resolved = path ?? Self.resolveDatabasePath()
        self.databasePath = resolved
        self.attachmentStore = AttachmentStore(databasePath: resolved)
        self.isInMemoryDatabase = (resolved == ":memory:" || resolved.hasPrefix("file::memory:"))
        try openAndInitialize()
    }

    deinit {
        readPoolLock.withLock {
            for conn in idleReadConnections { conn.close() }
            idleReadConnections.removeAll(keepingCapacity: false)
        }
        cacheLock.withLock {
            versionCheckConn?.close()
            versionCheckConn = nil
            readCache.clearAll()
        }
        writeConn?.close()
        writeConn = nil
    }

    // MARK: - Connection Pool & Cache Coordination

    private static let readSessionPragmasSQL = """
    PRAGMA busy_timeout = 5000; PRAGMA query_only = ON; PRAGMA temp_store = MEMORY;
    PRAGMA cache_size = -4096; PRAGMA mmap_size = 67108864;
    """
    private static let versionProbePragmasSQL = """
    PRAGMA busy_timeout = 5000; PRAGMA query_only = ON; PRAGMA cache_size = 16; PRAGMA mmap_size = 0;
    """
    private static let writeSessionPragmasSQL = """
    PRAGMA busy_timeout = 5000; PRAGMA synchronous = NORMAL; PRAGMA foreign_keys = ON;
    PRAGMA temp_store = MEMORY; PRAGMA cache_size = -4096; PRAGMA mmap_size = 67108864;
    """

    private func openSQLiteHandle(flags: Int32) throws -> OpaquePointer {
        var handle: OpaquePointer?
        let rc = sqlite3_open_v2(databasePath, &handle, flags, nil)
        guard rc == SQLITE_OK, let opened = handle else {
            let message = handle.map { String(cString: sqlite3_errmsg($0)) } ?? "Unknown error"
            if let handle { sqlite3_close_v2(handle) }
            throw DatabaseError.openFailed(path: databasePath, message: message)
        }
        return opened
    }

    private func openReadOnlyConnection(pragmasSQL: String) throws -> SQLiteConnection {
        let handle = try openSQLiteHandle(flags: SQLITE_OPEN_READONLY | SQLITE_OPEN_NOMUTEX)
        let conn = SQLiteConnection(handle: handle, isReadOnly: true, databasePath: databasePath)
        do {
            try executeRaw(pragmasSQL, on: conn)
            return conn
        } catch {
            conn.close()
            throw error
        }
    }

    private typealias ReadPoolSlot = UnsafeSendableBox<SQLiteConnection?>

    private func tryAcquireReadSlot() -> ReadPoolSlot? {
        guard !isInMemoryDatabase, readSemaphore.wait(timeout: .now()) == .success else { return nil }
        return ReadPoolSlot(readPoolLock.withLock { idleReadConnections.popLast() })
    }

    private func acquireExtraReadSlots(maxExtra: Int) -> [ReadPoolSlot] {
        var slots: [ReadPoolSlot] = []
        slots.reserveCapacity(maxExtra)
        for _ in 0..<maxExtra {
            guard let slot = tryAcquireReadSlot() else { break }
            slots.append(slot)
        }
        return slots
    }

    private func withPooledReadConnection<T>(_ conn: SQLiteConnection, _ body: (SQLiteConnection) throws -> T) throws -> T {
        var shouldDiscard = false
        defer {
            if conn.transactionDepth > 0 || sqlite3_get_autocommit(conn.handle) == 0 {
                try? conn.rollbackTransaction()
                conn.transactionDepth = 0
            }
            if shouldDiscard { conn.close() } else { readPoolLock.withLock { idleReadConnections.append(conn) } }
        }
        do {
            return try body(conn)
        } catch {
            if case DatabaseError.openFailed = error { shouldDiscard = true }
            throw error
        }
    }

    @inline(__always)
    private func runOnReadSlot<T>(_ slot: ReadPoolSlot, _ body: (SQLiteConnection) throws -> T) throws -> T {
        defer {
            slot.value = nil
            readSemaphore.signal()
        }
        let conn = try slot.value ?? openReadOnlyConnection(pragmasSQL: Self.readSessionPragmasSQL)
        return try withPooledReadConnection(conn, body)
    }

    private func dispatchReadSlot<T>(
        _ slot: ReadPoolSlot, group: DispatchGroup, _ work: @escaping @Sendable (SQLiteConnection) throws -> T
    ) -> UnsafeSendableBox<Result<T, Error>?> {
        let box = UnsafeSendableBox<Result<T, Error>?>(nil)
        group.enter()
        Self.asyncWorkQueue.async {
            defer { group.leave() }
            do { box.value = .success(try self.runOnReadSlot(slot, work)) }
            catch { box.value = .failure(error) }
        }
        return box
    }

    @inline(__always)
    internal func performRead<T>(_ body: (SQLiteConnection) throws -> T) throws -> T {
        if isInMemoryDatabase {
            return try writeQueue.sync {
                guard let conn = writeConn else {
                    throw DatabaseError.openFailed(path: databasePath, message: "Database handle is closed.")
                }
                return try body(conn)
            }
        }
        readSemaphore.wait()
        return try runOnReadSlot(ReadPoolSlot(readPoolLock.withLock { idleReadConnections.popLast() }), body)
    }

    private func performWrite<T>(
        invalidating domains: CacheDomain = .all, invalidateAttachments: Bool = false, _ body: (SQLiteConnection) throws -> T
    ) throws -> T {
        try executeSerializedWrite(invalidating: domains, invalidateAttachments: invalidateAttachments) { (try body($0), true) }
    }

    private func performConditionalWrite<T>(
        invalidating domains: CacheDomain = .all, invalidateAttachments: Bool = false,
        _ body: (SQLiteConnection) throws -> (value: T, didMutate: Bool)
    ) throws -> T {
        try executeSerializedWrite(invalidating: domains, invalidateAttachments: invalidateAttachments, body)
    }

    internal func performObservabilityWrite<T>(_ body: (SQLiteConnection) throws -> T) throws -> T {
        try executeSerializedWrite(invalidating: [], invalidateAttachments: false, isObservability: true) { (try body($0), true) }
    }

    internal func performRawCaptureRetentionWrite<T>(_ body: (SQLiteConnection) throws -> (value: T, didMutate: Bool)) throws -> T {
        try executeSerializedWrite(invalidating: .rawCaptures, invalidateAttachments: false, body)
    }

    private func adjustInFlightLocked(isObservability: Bool, domains: CacheDomain, delta: Int) {
        if isObservability {
            inFlightObservabilityWrites = max(0, inFlightObservabilityWrites + delta)
        } else {
            inFlightWrites = max(0, inFlightWrites + delta)
            domainInFlight.adjust(domains, by: delta)
        }
    }

    private func executeSerializedWrite<T>(
        invalidating domains: CacheDomain, invalidateAttachments: Bool, isObservability: Bool = false,
        _ body: (SQLiteConnection) throws -> (value: T, didMutate: Bool)
    ) throws -> T {
        try writeQueue.sync {
            guard let conn = writeConn else { throw DatabaseError.openFailed(path: databasePath, message: "Database handle is closed.") }
            cacheLock.withLock {
                if inFlightWrites == 0 && inFlightObservabilityWrites == 0 && versionCheckConn != nil {
                    _ = refreshExternalDataVersionLocked()
                }
                adjustInFlightLocked(isObservability: isObservability, domains: domains, delta: 1)
            }
            var committed = false
            var didMutate = false
            defer {
                var shouldInvalidateDedup = false
                cacheLock.withLock {
                    adjustInFlightLocked(isObservability: isObservability, domains: domains, delta: -1)
                    guard committed && (isObservability || didMutate) else { return }
                    let probeDV = try? versionCheckConn?.queryDataVersion()
                    let writerDV = try? conn.queryDataVersion()
                    let externalChanged: Bool
                    if let writerDV {
                        externalChanged = hasWriteConnDataVersion && writerDV != lastWriteConnDataVersion
                        lastWriteConnDataVersion = writerDV
                        hasWriteConnDataVersion = true
                    } else {
                        externalChanged = versionCheckConn != nil
                    }
                    if isObservability {
                        if externalChanged {
                            invalidateAllCacheLocked()
                            shouldInvalidateDedup = true
                            attachmentWriteEpoch &+= 1
                        }
                    } else {
                        let effectiveDomains: CacheDomain = externalChanged ? .all : domains
                        mutationEpoch &+= 1
                        domainEpochs.bump(effectiveDomains)
                        if externalChanged {
                            studyClipDedupResetEpoch &+= 1
                            shouldInvalidateDedup = true
                        }
                        if invalidateAttachments || externalChanged {
                            attachmentWriteEpoch &+= 1
                            readCache.persistedCaptureRichness = [:]
                        }
                        readCache.clear(effectiveDomains)
                    }
                    if let probeDV {
                        lastObservedDataVersion = probeDV
                        hasObservedDataVersion = true
                    }
                }
                if shouldInvalidateDedup { invalidateStudyClipDedupCacheUnlocked() }
            }
            let outcome = try body(conn)
            committed = true
            didMutate = outcome.didMutate
            return outcome.value
        }
    }

    private func ensureVersionProbeLocked() -> SQLiteConnection? {
        if let existing = versionCheckConn { return existing }
        guard !isInMemoryDatabase, let opened = try? openReadOnlyConnection(pragmasSQL: Self.versionProbePragmasSQL) else { return nil }
        versionCheckConn = opened
        return opened
    }

    @discardableResult
    private func refreshExternalDataVersionLocked() -> Bool {
        if isInMemoryDatabase || inFlightWrites > 0 || inFlightObservabilityWrites > 0 { return false }
        guard let probeConn = ensureVersionProbeLocked(), let currentDV = try? probeConn.queryDataVersion() else {
            invalidateAllCacheLocked()
            return true
        }
        if !hasObservedDataVersion {
            lastObservedDataVersion = currentDV
            hasObservedDataVersion = true
            return false
        }
        guard currentDV != lastObservedDataVersion else { return false }
        lastObservedDataVersion = currentDV
        invalidateAllCacheLocked()
        return true
    }

    private enum CacheCheck<T> {
        case hit(T)
        case miss(epochs: DomainEpochs, canCache: Bool)
    }

    @inline(__always)
    private func inspectCache<T>(
        domains: CacheDomain, _ read: (ReadCache, UInt64) -> T
    ) -> (value: T?, epochs: DomainEpochs, dbAttachEpoch: UInt64, canCache: Bool) {
        cacheLock.withLock {
            _ = refreshExternalDataVersionLocked()
            let blocked = domainInFlight.hasAny(in: domains)
            return (blocked ? nil : read(readCache, attachmentWriteEpoch), domainEpochs, attachmentWriteEpoch, !blocked)
        }
    }

    @inline(__always)
    private func checkCache<T>(domains: CacheDomain, _ lookup: (ReadCache) -> T?) -> CacheCheck<T> {
        let state = inspectCache(domains: domains) { cache, _ in lookup(cache) }
        if let hit = state.value ?? nil { return .hit(hit) }
        return .miss(epochs: state.epochs, canCache: state.canCache)
    }

    @inline(__always)
    @discardableResult
    private func commitCache(
        domains: CacheDomain, readEpochs: DomainEpochs,
        extraGuard: () -> Bool = { true }, _ store: (inout ReadCache) -> Void
    ) -> Bool {
        cacheLock.withLock {
            guard !refreshExternalDataVersionLocked() && !domainInFlight.hasAny(in: domains)
                && domainEpochs.matches(readEpochs, for: domains) && extraGuard() else { return false }
            store(&readCache)
            return true
        }
    }

    @inline(__always)
    private func cachedRead<T>(
        domains: CacheDomain, lookup: (ReadCache) -> T?,
        store: (inout ReadCache, T) -> Void, load: (SQLiteConnection) throws -> T
    ) throws -> T {
        switch checkCache(domains: domains, lookup) {
        case .hit(let cached): return cached
        case .miss(let readEpochs, let canCache):
            let loaded = try performRead(load)
            if canCache { commitCache(domains: domains, readEpochs: readEpochs) { store(&$0, loaded) } }
            return loaded
        }
    }

    @inline(__always)
    private func cachedOptionalRead<T>(
        domains: CacheDomain, lookup: (ReadCache) -> T?,
        store: (inout ReadCache, T) -> Void, load: (SQLiteConnection) throws -> T?
    ) throws -> T? {
        switch checkCache(domains: domains, lookup) {
        case .hit(let cached): return cached
        case .miss(let readEpochs, let canCache):
            let loaded = try performRead(load)
            if canCache, let loaded { commitCache(domains: domains, readEpochs: readEpochs) { store(&$0, loaded) } }
            return loaded
        }
    }

    private static func localDayBucket(for date: Date) -> Int {
        if let ymd = DateFormatting.localYMD(for: date) { return ymd.year * 10_000 + ymd.month * 100 + ymd.day }
        let c = Calendar.current.dateComponents([.year, .month, .day], from: date)
        return (c.year ?? 1970) * 10_000 + (c.month ?? 1) * 100 + (c.day ?? 1)
    }

    // MARK: - Initialization & Schema

    private func openAndInitialize() throws {
        try writeQueue.sync {
            if !isInMemoryDatabase {
                let parentDir = URL(fileURLWithPath: databasePath).deletingLastPathComponent()
                var st = Darwin.stat()
                if stat(parentDir.path, &st) != 0 {
                    try FileManager.default.createDirectory(at: parentDir, withIntermediateDirectories: true)
                }
            }
            let flags = SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE | SQLITE_OPEN_NOMUTEX
            let conn = SQLiteConnection(handle: try openSQLiteHandle(flags: flags), isReadOnly: false, databasePath: databasePath)
            self.writeConn = conn

            try executeRaw(Self.writeSessionPragmasSQL, on: conn)
            let probe = isInMemoryDatabase ? nil : (try? queryColdOpenProbeUnlocked(on: conn))
            if let probe, probe.isWAL, probe.userVersion >= Self.currentUserVersion, probe.schemaReady {
                self.lastWriteConnDataVersion = probe.dataVersion
                self.hasWriteConnDataVersion = true
                return
            }
            if probe?.isWAL != true { try executeRaw("PRAGMA journal_mode = WAL;", on: conn) }
            try ensureSchemaUnlocked(on: conn, knownUserVersion: probe?.userVersion, knownSchemaReady: probe?.schemaReady)
            if let writerDV = try? conn.queryDataVersion() {
                self.lastWriteConnDataVersion = writerDV
                self.hasWriteConnDataVersion = true
            }
        }
    }

    private typealias ColdOpenProbe = (isWAL: Bool, schemaReady: Bool, userVersion: Int64, dataVersion: Int64)

    private static func extractIndexNames(from sql: String) -> [String] {
        sql.split(separator: "\n").compactMap { line in
            guard let range = line.range(of: "IF NOT EXISTS ") else { return nil }
            let name = line[range.upperBound...].prefix { !$0.isWhitespace }
            return name.isEmpty ? nil : String(name)
        }
    }

    private static let obsIndexNames: [String] = extractIndexNames(from: observabilityIndexSQL)
    private static let coreCoveringIndexNames: [String] = extractIndexNames(from: coveringIndexSQL)
        .filter { $0 != "idx_sturns_session_qkey" }

    private static let obsoleteIndexNames: [String] = [
        "idx_qitems_log", "idx_qitems_error", "idx_qitems_log_part_correct",
        "idx_qitems_log_correct_qnum", "idx_qitems_log_error_cover", "idx_logs_skill_date_id",
        "idx_writing_status_band", "idx_clips_test", "idx_clips_mastered_skill_date",
        "idx_clips_mastered_updated", "idx_clips_skill_source_updated", "idx_clips_dedup_norm",
        "idx_clips_dedup_selected", "idx_clips_skill_trim_source", "idx_clips_skill_lower_source_updated",
    ]

    private static func sqlQuotedList(_ items: [String]) -> String { items.map { "'\($0)'" }.joined(separator: ", ") }

    private static let upgradedIndexDefinitions: [(name: String, requiredToken: String, createSQL: String)] = [
        ("idx_logs_skill_date", "id desc",
         "CREATE INDEX IF NOT EXISTS idx_logs_skill_date ON practice_logs(skill, practiced_date DESC, id DESC);"),
        ("idx_logs_writing_sub", "where",
         """
         CREATE INDEX IF NOT EXISTS idx_logs_writing_sub
             ON practice_logs(writing_submission_id) WHERE writing_submission_id IS NOT NULL;
         """),
        ("idx_logs_speaking_sess", "where",
         "CREATE INDEX IF NOT EXISTS idx_logs_speaking_sess ON practice_logs(speaking_session_id) WHERE speaking_session_id IS NOT NULL;"),
        ("idx_qitems_log_part_qnum", "is_correct",
         "CREATE INDEX IF NOT EXISTS idx_qitems_log_part_qnum ON question_items(log_id, part, q_num, is_correct);"),
        ("idx_writing_status_task", "band_overall",
         """
         CREATE INDEX IF NOT EXISTS idx_writing_status_task
             ON writing_submissions(status, task_type, band_overall, tr_score, cc_score, lr_score, gra_score);
         """),
        ("idx_raw_captures_linked_log", "where",
         "CREATE INDEX IF NOT EXISTS idx_raw_captures_linked_log ON raw_captures(linked_log_id) WHERE linked_log_id IS NOT NULL;"),
        ("idx_clips_mastered_date", "id desc",
         "CREATE INDEX IF NOT EXISTS idx_clips_mastered_date ON study_clips(is_mastered, created_at DESC, id DESC);"),
        ("idx_clips_mastered_priority_date", "id desc",
         """
         CREATE INDEX IF NOT EXISTS idx_clips_mastered_priority_date
             ON study_clips(is_mastered, priority DESC, created_at DESC, id DESC);
         """),
    ]

    private static let upgradedIndexChecksSQL: String = (
        upgradedIndexDefinitions.map { "(name = '\($0.name)' AND INSTR(LOWER(sql), '\($0.requiredToken)') > 0)" }
            + ["(name = 'idx_sturns_session_qkey' AND INSTR(LOWER(sql), 'where') > 0)"]
    ).joined(separator: " OR ")

    private static let fastSchemaReadySQL = """
    SELECT CASE WHEN
        SUM(CASE WHEN type = 'table' AND name IN (
            'practice_logs', 'writing_submissions', 'speaking_sessions', 'speaking_turns', 'study_clips',
            'plans', 'plan_tasks', 'obs_ui_events', 'obs_audio_play_spans', 'obs_capture_runs', 'obs_perf_samples'
        ) THEN 1 ELSE 0 END) = 11
        AND SUM(CASE WHEN type = 'table' AND name = 'study_clips' AND INSTR(LOWER(sql), 'priority') > 0 THEN 1 ELSE 0 END) = 1
        AND SUM(CASE WHEN type = 'table' AND name = 'speaking_sessions'
            AND INSTR(LOWER(sql), 'capture_fingerprint') > 0 AND INSTR(LOWER(sql), 'review_json') > 0 THEN 1 ELSE 0 END) = 1
        AND SUM(CASE WHEN type = 'table' AND name = 'speaking_turns'
            AND INSTR(LOWER(sql), 'analysis_json') > 0 AND INSTR(LOWER(sql), 'model_answer_audio_local_path') > 0 THEN 1 ELSE 0 END) = 1
        AND SUM(CASE WHEN type = 'table' AND name = 'plans'
            AND INSTR(LOWER(sql), 'diagnosis_summary') = 0 AND INSTR(LOWER(sql), 'top_weaknesses_json') = 0 THEN 1 ELSE 0 END) = 1
        AND SUM(CASE WHEN type = 'table' AND name = 'plan_tasks' AND INSTR(LOWER(sql), 'detail') = 0 THEN 1 ELSE 0 END) = 1
        AND SUM(CASE WHEN type = 'index'
            AND (\(upgradedIndexChecksSQL) OR name IN (\(sqlQuotedList(coreCoveringIndexNames + obsIndexNames)))) THEN 1 ELSE 0 END) = 27
        AND SUM(CASE WHEN type = 'index' AND name IN (\(sqlQuotedList(obsoleteIndexNames))) THEN 1 ELSE 0 END) = 0
    THEN 1 ELSE 0 END FROM sqlite_master;
    """

    private static let coldOpenProbeSQL = """
    SELECT (SELECT journal_mode FROM pragma_journal_mode), (SELECT user_version FROM pragma_user_version),
           (SELECT data_version FROM pragma_data_version),
           (\(fastSchemaReadySQL.trimmingCharacters(in: CharacterSet(charactersIn: "; \n\r\t"))));
    """

    private func queryColdOpenProbeUnlocked(on conn: SQLiteConnection) throws -> ColdOpenProbe? {
        try conn.queryOne(Self.coldOpenProbeSQL, cacheable: false) { stmt in
            let r = SQLiteRow(stmt: stmt)
            return (r.str(0).lowercased() == "wal", r.i64(3) == 1, r.i64(1), r.i64(2))
        }
    }

    private static let requiredColumns: [(table: String, def: String, cols: [String])] = [
        ("practice_logs", "TEXT NOT NULL DEFAULT ''", ["capture_fingerprint", "source_url"]),
        ("practice_logs", "INTEGER NOT NULL DEFAULT 0", ["total_questions"]),
        ("writing_submissions", "TEXT NOT NULL DEFAULT ''", ["capture_fingerprint", "source_url"]),
        ("writing_submissions", "TEXT NOT NULL DEFAULT '[]'", ["extra_image_paths_json"]),
        ("writing_submissions", "TEXT NOT NULL DEFAULT '{}'", ["review_json"]),
        ("speaking_sessions", "TEXT NOT NULL DEFAULT ''", ["part_scope", "capture_fingerprint", "source_url", "updated_at"]),
        ("speaking_sessions", "TEXT NOT NULL DEFAULT 'graded' CHECK (status IN ('recorded','graded'))", ["status"]),
        ("speaking_sessions", "TEXT NOT NULL DEFAULT '{}'", ["review_json"]),
        ("speaking_sessions", "TEXT NOT NULL DEFAULT 'agy_voice'", ["source_site"]),
        ("speaking_sessions", "TEXT", ["graded_at"]),
        ("speaking_turns", "TEXT NOT NULL DEFAULT ''", [
            "source_question_key", "question_audio_url", "question_audio_local_path", "user_audio_url",
            "user_audio_local_path", "model_answer_text", "model_answer_audio_local_path", "updated_at",
        ]),
        ("speaking_turns", "REAL", ["question_audio_duration_sec", "user_audio_duration_sec", "model_answer_audio_duration_sec"]),
        ("speaking_turns", "TEXT NOT NULL DEFAULT '{}'", ["analysis_json"]),
        ("speaking_turns", "TEXT", ["recorded_at"]),
        ("question_items", "INTEGER", ["group_index"]),
        ("question_items", "TEXT NOT NULL DEFAULT '[]'", ["options_json"]),
        ("question_items", "TEXT NOT NULL DEFAULT ''", ["official_explanation"]),
        ("question_items", "TEXT NOT NULL DEFAULT '{}'", ["evidence_anchor_json"]),
        ("study_clips", "TEXT NOT NULL DEFAULT ''", ["meaning"]),
        ("study_clips", "INTEGER NOT NULL DEFAULT 0 CHECK (priority IN (0, 1, 2, 3))", ["priority"]),
        ("study_clips", "INTEGER NOT NULL DEFAULT 0", ["recall_streak"]),
        ("study_clips", "TEXT", ["last_recalled_at"]),
    ]

    private func ensureSchemaUnlocked(
        on conn: SQLiteConnection, knownUserVersion: Int64? = nil, knownSchemaReady: Bool? = nil
    ) throws {
        let uv = knownUserVersion ?? (try? querySingleInt64("PRAGMA user_version;", on: conn, cacheable: false))
        if let uv, uv >= Self.currentUserVersion {
            let ready = knownSchemaReady ?? (((try? querySingleInt64(Self.fastSchemaReadySQL, on: conn, cacheable: false)) ?? 0) == 1)
            if ready { return }
        }

        try inTransaction(on: conn) {
            try executeRaw(Self.schemaSQL, on: conn)
            for group in Self.requiredColumns {
                for col in group.cols where !(try tableInfoMatchesUnlocked(table: group.table, on: conn) { name, _ in name == col }) {
                    try executeRaw("ALTER TABLE \(group.table) ADD COLUMN \(col) \(group.def);", on: conn)
                }
            }
        }
        try rebuildLegacyTablesIfNeededUnlocked(on: conn)
        try inTransaction(on: conn) {
            try deduplicateQuestionItemsUnlocked(on: conn)
            try executeRaw(
                """
                UPDATE practice_logs
                SET total_questions = (SELECT COUNT(*) FROM question_items qi WHERE qi.log_id = practice_logs.id)
                WHERE total_questions = 0 AND EXISTS (SELECT 1 FROM question_items qi WHERE qi.log_id = practice_logs.id);
                UPDATE speaking_sessions SET updated_at = created_at WHERE TRIM(updated_at) = '';
                UPDATE speaking_turns SET updated_at = created_at WHERE TRIM(updated_at) = '';
                """,
                on: conn
            )
            try executeRaw(Self.obsoleteIndexCleanupSQL, on: conn)
            try upgradeLegacyIndexesUnlocked(on: conn)
            try executeRaw(Self.postMigrationIndexSQL, on: conn)
            try executeRaw(Self.coveringIndexSQL, on: conn)
            try seedDefaultSettingsUnlocked(on: conn)
            try executeRaw("PRAGMA user_version = \(Self.currentUserVersion);", on: conn)
        }
        try executeRaw("PRAGMA foreign_keys = ON;", on: conn)
        conn.clearStatementCache()
        invalidateStudyClipDedupCacheUnlocked()
    }

    private func upgradeLegacyIndexesUnlocked(on conn: SQLiteConnection) throws {
        var existingByName: [String: String] = [:]
        try conn.forEachRow("SELECT name, sql FROM sqlite_master WHERE type = 'index' AND sql IS NOT NULL;", cacheable: false) {
            existingByName[columnString($0, index: 0)] = columnString($0, index: 1)
        }
        for spec in Self.upgradedIndexDefinitions {
            if let sql = existingByName[spec.name] {
                guard !sql.lowercased().contains(spec.requiredToken) else { continue }
                try executeRaw("DROP INDEX IF EXISTS \(spec.name);", on: conn)
            }
            try executeRaw(spec.createSQL, on: conn)
        }
    }

    private func deduplicateQuestionItemsUnlocked(on conn: SQLiteConnection) throws {
        let dupSQL = "SELECT 1 FROM question_items GROUP BY log_id, q_num HAVING COUNT(*) > 1 LIMIT 1;"
        guard (try conn.queryOne(dupSQL, cacheable: false) { _ in true }) == true else { return }
        try executeRaw(
            """
            DELETE FROM question_items WHERE id NOT IN (
                SELECT id FROM (
                    SELECT id, ROW_NUMBER() OVER (
                        PARTITION BY log_id, q_num ORDER BY
                            CASE WHEN TRIM(agy_diagnosis) != '' THEN 1 ELSE 0 END DESC,
                            CASE WHEN TRIM(agy_error_type) != '' THEN 1 ELSE 0 END DESC,
                            CASE WHEN TRIM(evidence_anchor_json) NOT IN ('', '{}') THEN 1 ELSE 0 END DESC,
                            CASE WHEN TRIM(official_explanation) != '' THEN 1 ELSE 0 END DESC,
                            LENGTH(TRIM(question_text)) DESC, is_guessed DESC, id ASC
                    ) AS rn FROM question_items
                ) WHERE rn = 1
            );
            """,
            on: conn
        )
    }

    private func tableInfoMatchesUnlocked(
        table: String, on conn: SQLiteConnection, predicate: (_ name: String, _ notNull: Bool) -> Bool
    ) throws -> Bool {
        var matched = false
        try conn.forEachRow("PRAGMA table_info(\(table));", cacheable: false) { stmt in
            if !matched && predicate(columnString(stmt, index: 1), sqlite3_column_int64(stmt, 3) != 0) { matched = true }
        }
        return matched
    }

    private func fetchSqliteSequenceUnlocked(table: String, on conn: SQLiteConnection) throws -> Int64? {
        let seqTableSQL = "SELECT 1 FROM sqlite_master WHERE type = 'table' AND name = 'sqlite_sequence' LIMIT 1;"
        guard (try conn.queryOne(seqTableSQL, cacheable: false) { _ in true }) == true else { return nil }
        return try conn.queryOne("SELECT seq FROM sqlite_sequence WHERE name = ?;", cacheable: false, bind: {
            bindText($0, index: 1, value: table)
        }) { sqlite3_column_int64($0, 0) }
    }

    private func rebuildTableUnlocked(
        table: String, bodySQL: String, needsRebuild: () throws -> Bool, copySQL: String, on conn: SQLiteConnection
    ) throws {
        guard try needsRebuild() else { return }
        conn.clearStatementCache()
        try executeRaw("PRAGMA foreign_keys = OFF;", on: conn)
        defer { if sqlite3_get_autocommit(conn.handle) != 0 { try? executeRaw("PRAGMA foreign_keys = ON;", on: conn) } }
        try inTransaction(on: conn) {
            guard try needsRebuild() else { return }
            let prevSeq = try fetchSqliteSequenceUnlocked(table: table, on: conn)
            try executeRaw(
                """
                DROP TABLE IF EXISTS \(table)_migrated;
                CREATE TABLE \(table)_migrated (\(bodySQL));
                \(copySQL)
                DROP TABLE \(table);
                ALTER TABLE \(table)_migrated RENAME TO \(table);
                """,
                on: conn
            )
            if let prevSeq {
                let curSeq = try fetchSqliteSequenceUnlocked(table: table, on: conn)
                let targetSeq = max(prevSeq, curSeq ?? 0)
                if curSeq == nil {
                    try conn.exec("INSERT INTO sqlite_sequence (name, seq) VALUES (?, ?);", cacheable: false) {
                        bindParams($0, table, targetSeq)
                    }
                } else if let curSeq, targetSeq > curSeq {
                    try conn.exec("UPDATE sqlite_sequence SET seq = ? WHERE name = ?;", cacheable: false) {
                        bindParams($0, targetSeq, table)
                    }
                }
            }
            if (try conn.queryOne("PRAGMA foreign_key_check;", cacheable: false) { _ in true }) != nil {
                throw DatabaseError.invalidData("Foreign key violation detected during \(table) migration.")
            }
        }
    }

    private static let speakingScoreCols: Set<String> = ["band_overall", "fc_score", "lr_score", "gra_score", "p_score"]

    private func rebuildLegacyTablesIfNeededUnlocked(on conn: SQLiteConnection) throws {
        let logCols = "id, practiced_date, skill, source_site, test_name, duration_min, raw_score, band_score, total_questions, "
            + "part_breakdown_json, criteria_json, notes, writing_submission_id, speaking_session_id, created_at, "
            + "capture_fingerprint, source_url"
        try rebuildTableUnlocked(
            table: "practice_logs", bodySQL: Self.practiceLogsBodySQL,
            needsRebuild: { try tableInfoMatchesUnlocked(table: "practice_logs", on: conn) { $0 == "band_score" && $1 } },
            copySQL: "INSERT INTO practice_logs_migrated (\(logCols)) SELECT \(logCols) FROM practice_logs;", on: conn
        )
        let speakCols = "id, practiced_date, topic_title, part_scope, duration_min, status, band_overall, fc_score, lr_score, "
            + "gra_score, p_score, summary_md, review_json, source_site, capture_fingerprint, source_url, graded_at, created_at, updated_at"
        try rebuildTableUnlocked(
            table: "speaking_sessions", bodySQL: Self.speakingSessionsBodySQL,
            needsRebuild: {
                try tableInfoMatchesUnlocked(table: "speaking_sessions", on: conn) { Self.speakingScoreCols.contains($0) && $1 }
            },
            copySQL: """
            INSERT INTO speaking_sessions_migrated (\(speakCols))
            SELECT id, practiced_date, topic_title, part_scope, duration_min,
                   CASE WHEN status IN ('recorded', 'graded') THEN status ELSE 'graded' END,
                   band_overall, fc_score, lr_score, gra_score, p_score, summary_md, review_json, source_site, capture_fingerprint,
                   source_url, graded_at, created_at, CASE WHEN TRIM(updated_at) != '' THEN updated_at ELSE created_at END
            FROM speaking_sessions;
            """,
            on: conn
        )
        try rebuildTableUnlocked(
            table: "plans", bodySQL: Self.plansBodySQL,
            needsRebuild: {
                try tableInfoMatchesUnlocked(table: "plans", on: conn) { n, _ in n == "diagnosis_summary" || n == "top_weaknesses_json" }
            },
            copySQL: "INSERT INTO plans_migrated (id, is_active, speaking_focus_json, created_at) "
                + "SELECT id, is_active, COALESCE(speaking_focus_json, '{}'), created_at FROM plans;",
            on: conn
        )
        try rebuildTableUnlocked(
            table: "plan_tasks", bodySQL: Self.planTasksBodySQL,
            needsRebuild: { try tableInfoMatchesUnlocked(table: "plan_tasks", on: conn) { name, _ in name == "detail" } },
            copySQL: "INSERT INTO plan_tasks_migrated (id, plan_id, sort_order, skill, title, target_path, is_done, done_at) "
                + "SELECT id, plan_id, sort_order, skill, title, COALESCE(target_path, ''), is_done, done_at FROM plan_tasks;",
            on: conn
        )
    }

    private func seedDefaultSettingsUnlocked(on conn: SQLiteConnection) throws {
        let defaults = [
            ("schema_version", "8.0"), ("return_date", "2027-03-01"), ("stage1_overall", "6.5"),
            ("stage1_min", "6.0"), ("stage2_overall", "7.0"), ("stage2_min", "6.5"), ("active_stage", "1"),
        ]
        try conn.execBatch("INSERT OR IGNORE INTO settings (key, value) VALUES (?, ?);", items: defaults, cacheable: false) {
            bindParams($0, $1.0, $1.1)
        }
        try executeRaw(
            """
            INSERT INTO settings (key, value, updated_at) VALUES ('schema_version', '8.0', datetime('now', 'localtime'))
            ON CONFLICT(key) DO UPDATE SET value = '8.0', updated_at = datetime('now', 'localtime');
            """,
            on: conn
        )
    }

    // MARK: - External Change Detection

    public func databaseChangeToken() -> String {
        let dvToken: String = cacheLock.withLock {
            if inFlightObservabilityWrites > 0 {
                return hasObservedDataVersion ? "dv:\(lastObservedDataVersion):ep:\(mutationEpoch)" : "dv:fallback:ep:\(mutationEpoch)"
            }
            if let probeConn = ensureVersionProbeLocked(), let dv = try? probeConn.queryDataVersion() {
                if hasObservedDataVersion && dv != lastObservedDataVersion { invalidateAllCacheLocked() }
                lastObservedDataVersion = dv
                hasObservedDataVersion = true
                return "dv:\(dv):ep:\(mutationEpoch)"
            }
            return "dv:fallback:ep:\(mutationEpoch)"
        }
        var result = dvToken
        result.reserveCapacity(dvToken.utf8.count + 48)
        for suffix in ["", "-wal"] {
            var st = Darwin.stat()
            if stat(suffix.isEmpty ? databasePath : (databasePath + suffix), &st) == 0 {
                let ms = Int64(st.st_mtimespec.tv_sec) * 1000 + Int64(st.st_mtimespec.tv_nsec / 1_000_000)
                result += "|\(suffix):\(ms):\(Int64(st.st_size))"
            }
        }
        return result
    }

    // MARK: - Settings

    public func fetchSettings() throws -> [String: String] {
        try cachedRead(domains: .settings, lookup: { $0.settings }, store: { $0.settings = $1 }, load: fetchSettingsUnlocked(on:))
    }

    private static let dashboardSettingKeys: Set<String> = [
        "schema_version", "return_date", "stage1_overall", "stage1_min", "stage2_overall", "stage2_min", "active_stage",
    ]

    public func updateSetting(key: String, value: String) throws {
        let domains: CacheDomain = Self.dashboardSettingKeys.contains(key) ? [.settings, .dashboard] : .settings
        let sql = """
        INSERT INTO settings (key, value, updated_at) VALUES (?, ?, datetime('now', 'localtime'))
        ON CONFLICT(key) DO UPDATE SET value = excluded.value, updated_at = datetime('now', 'localtime')
        WHERE settings.value != excluded.value;
        """
        try performConditionalWrite(invalidating: domains, invalidateAttachments: false) { conn in
            try conn.exec(sql) { bindParams($0, key, value) }
            return ((), sqlite3_changes(conn.handle) > 0)
        }
    }

    private func fetchSettingsUnlocked(on conn: SQLiteConnection) throws -> [String: String] {
        var map: [String: String] = [:]
        try conn.forEachRow("SELECT key, value FROM settings;") { map[columnString($0, index: 0)] = columnString($0, index: 1) }
        return map
    }

    // MARK: - Dashboard Aggregations

    private typealias CompactPartRowsBox = UnsafeSendableBox<Result<[(Int64, CompactPartCounts)], Error>?>

    private static func assembleCompactParts(
        maxLogId: Int64, initial: [(Int64, CompactPartCounts)] = [], boxes: [CompactPartRowsBox]
    ) throws -> CompactItemPartsTable? {
        var table = CompactItemPartsTable(maxLogId: maxLogId)
        for (lid, c) in initial { table.set(c, forLogId: lid) }
        for box in boxes {
            guard let res = box.value else { return nil }
            for (lid, c) in try res.get() { table.set(c, forLogId: lid) }
        }
        return table
    }

    /// Resolves and caches official Band records (direct full tests + auto-assembled objective sets).
    public func fetchOfficialBandRecords() throws -> [OfficialBandRecord] {
        let domains = CacheDomain.objectiveLogReadDomains
        switch checkCache(domains: domains, { $0.officialBandRecords }) {
        case .hit(let cached): return cached
        case .miss(let readEpochs, let canCache):
            func load(parallel: Bool, on conn0: SQLiteConnection) throws -> ([OfficialBandRecord], Bool) {
                let thin = try fetchThinPracticeLogsAscUnlocked(maxLogIdHint: 0, compactParts: nil, dashboardMode: false, on: conn0)
                var logs = thin.logs
                let parts: CompactItemPartsTable
                if thin.needsItemParts {
                    let extra = (parallel && thin.maxLogId >= 100) ? acquireExtraReadSlots(maxExtra: 2) : []
                    if !extra.isEmpty {
                        let cuts: [Int64] = extra.count == 2
                            ? [thin.maxLogId / 3, thin.maxLogId - (thin.maxLogId / 3)] : [thin.maxLogId / 2]
                        let group = DispatchGroup()
                        let boxes = extra.enumerated().map { i, slot in
                            dispatchReadSlot(slot, group: group) {
                                try self.fetchCompactItemPartsRangeUnlocked(
                                    minExclusive: cuts[i], maxInclusive: i + 1 < cuts.count ? cuts[i + 1] : nil, on: $0
                                )
                            }
                        }
                        let s0 = Result { try fetchCompactItemPartsRangeUnlocked(minExclusive: nil, maxInclusive: cuts[0], on: conn0) }
                        group.wait()
                        parts = try Self.assembleCompactParts(maxLogId: thin.maxLogId, initial: try s0.get(), boxes: boxes) ?? .empty
                    } else {
                        parts = try fetchCompactItemPartsTableUnlocked(maxLogId: thin.maxLogId, on: conn0)
                    }
                    Self.backfillZeroTotalQuestions(&logs, from: parts)
                } else {
                    parts = .empty
                }
                return (try ObjectiveSetAssembler.resolveOfficialRecords(logs: logs, compactItemParts: parts), thin.needsItemParts)
            }
            let result: [OfficialBandRecord] = try performRead { conn0 in
                if canCache && !isInMemoryDatabase {
                    let (records, needsParts) = try load(parallel: true, on: conn0)
                    if commitCache(domains: domains, readEpochs: readEpochs, { $0.officialBandRecords = records }) || !needsParts {
                        return records
                    }
                }
                return try inReadTransaction(on: conn0) { try load(parallel: false, on: conn0).0 }
            }
            if canCache && isInMemoryDatabase { commitCache(domains: domains, readEpochs: readEpochs) { $0.officialBandRecords = result } }
            return result
        }
    }

    public func fetchObjectiveSet() throws -> [OfficialBandRecord] { try fetchOfficialBandRecords() }

    public func fetchWorkbenchRefreshBundle(now: Date = Date()) throws -> WorkbenchRefreshBundle {
        WorkbenchRefreshBundle(
            snapshot: try fetchDashboardSnapshot(now: now),
            changeToken: databaseChangeToken(), mutationEpoch: currentMutationEpoch
        )
    }

    public func fetchObjectiveLogReviewBundle(logId: Int64) throws -> ObjectiveLogReviewBundle {
        let state = inspectCache(domains: [.questionItems, .materials]) { cache, _ in
            (cache.questionItems[logId], cache.practiceMaterials[logId])
        }
        let (items, materials): ([QuestionItem], [PracticeMaterial])
        if let cItems = state.value?.0, let cMats = state.value?.1 {
            items = cItems
            materials = cMats
        } else {
            let loaded = try performRead { conn in
                try inReadTransaction(on: conn) {
                    (try state.value?.0 ?? fetchQuestionItemsUnlocked(logId: logId, on: conn),
                     try state.value?.1 ?? fetchPracticeMaterialsUnlocked(logId: logId, on: conn))
                }
            }
            items = loaded.0
            materials = loaded.1
            if state.canCache {
                commitCache(domains: .questionItems, readEpochs: state.epochs) {
                    ReadCache.insertBounded(items, forKey: logId, into: &$0.questionItems, limit: ReadCache.maxReviewLogEntries)
                }
                commitCache(domains: .materials, readEpochs: state.epochs) {
                    ReadCache.insertBounded(materials, forKey: logId, into: &$0.practiceMaterials, limit: ReadCache.maxReviewLogEntries)
                }
            }
        }
        return ObjectiveLogReviewBundle(
            logId: logId, items: items, materials: materials,
            recoveredGroups: LegacyReviewRecovery.recoverGroups(for: items, existingMaterials: materials)
        )
    }

    private static let maxPracticeLogIdSQL = "SELECT MAX(id) FROM practice_logs;"

    @discardableResult
    private func commitDashboardCache(
        snapshot: DashboardSnapshot, settings: [String: String], officialRecords: [OfficialBandRecord],
        dayKey: Int, domains: CacheDomain, readEpochs: DomainEpochs
    ) -> Bool {
        commitCache(domains: domains, readEpochs: readEpochs) { cache in
            ReadCache.insertBounded(snapshot, forKey: dayKey, into: &cache.dashboardSnapshots, limit: ReadCache.maxDashboardEntries)
            if !domainInFlight.hasAny(in: .settings) && domainEpochs.matches(readEpochs, for: .settings) { cache.settings = settings }
            cache.officialBandRecords = officialRecords
            cache.dashboardDiagnostics = snapshot.diagnostics
            cache.activePlanLoaded = true
            cache.activePlan = snapshot.activePlan
            cache.pendingRawCaptureCount = snapshot.pendingCaptureCount
        }
    }

    private static func assembleDashboardDiagnostics(
        config: TargetConfig, overallResult: DashboardOverallResult, chronologicalLogs: [PracticeLog],
        compactParts: CompactItemPartsTable, listeningErrors: [ErrorTypeStat], readingErrors: [ErrorTypeStat],
        writingCriteria: WritingCriteriaAverage, writingTasks: [WritingTaskAverageStat],
        speakingCriteria: SpeakingCriteriaAverage, recentSpeaking: [SpeakingScorePoint]
    ) -> DashboardDiagnostics {
        let listeningParts = computeSectionAccuracies(
            from: chronologicalLogs, compactParts: compactParts, skill: .listening,
            partRange: 1...4, defaultSectionTotals: [1: 10, 2: 10, 3: 10, 4: 10]
        )
        let readingPassages = computeSectionAccuracies(
            from: chronologicalLogs, compactParts: compactParts, skill: .reading,
            partRange: 1...3, defaultSectionTotals: [1: 13, 2: 13, 3: 14]
        )
        let weakestSkill = resolveWeakestSkill(
            averages: overallResult.skills, stageMinFloor: config.currentMinTarget,
            listeningHasData: !listeningErrors.isEmpty || listeningParts.contains { $0.totalCount > 0 },
            readingHasData: !readingErrors.isEmpty || readingPassages.contains { $0.totalCount > 0 },
            writingHasData: writingCriteria.hasData || writingTasks.contains { $0.count > 0 },
            speakingHasData: speakingCriteria.hasData || !recentSpeaking.isEmpty
        )
        return DashboardDiagnostics(
            weakestSkill: weakestSkill, listeningErrors: listeningErrors, listeningParts: listeningParts,
            readingErrors: readingErrors, readingPassages: readingPassages,
            writingCriteria: writingCriteria, writingTasks: writingTasks,
            speakingCriteria: speakingCriteria, recentSpeaking: recentSpeaking
        )
    }

    private func buildDashboardBundle(
        settingsMap: [String: String], chronologicalLogs: [PracticeLog], compactParts: CompactItemPartsTable,
        errorAcc: ObjectiveErrorAccumulator, writing: (WritingCriteriaAverage, [WritingTaskAverageStat]),
        speaking: (SpeakingCriteriaAverage, [SpeakingScorePoint]), activePlan: StudyPlan?, pendingCount: Int, now: Date
    ) throws -> (snapshot: DashboardSnapshot, records: [OfficialBandRecord]) {
        let config = TargetConfig(settingsMap: settingsMap)
        let (records, overall, trendPoints) = try computeDashboardOfficialScores(
            chronologicalLogs: chronologicalLogs, compactParts: compactParts, now: now
        )
        let errors = Self.finalizeObjectiveErrorBreakdowns(errorAcc, limit: 4)
        let diag = Self.assembleDashboardDiagnostics(
            config: config, overallResult: overall, chronologicalLogs: chronologicalLogs, compactParts: compactParts,
            listeningErrors: errors.listening, readingErrors: errors.reading,
            writingCriteria: writing.0, writingTasks: writing.1, speakingCriteria: speaking.0, recentSpeaking: speaking.1
        )
        let snap = DashboardSnapshot(
            config: config, countdownDays: config.countdownDaysLocal(from: now), overallResult: overall,
            trendPoints: trendPoints, listeningErrorBreakdown: diag.listeningErrors, listeningPartAccuracies: diag.listeningParts,
            activePlan: activePlan, pendingCaptureCount: pendingCount, diagnostics: diag
        )
        return (snap, records)
    }

    private func loadDashboardSerialUnlocked(
        now: Date, includePlanAndPending: Bool, on conn: SQLiteConnection
    ) throws -> (snapshot: DashboardSnapshot, settings: [String: String], records: [OfficialBandRecord]) {
        let settingsMap = try fetchSettingsUnlocked(on: conn)
        let maxLogId = (try? querySingleInt64(Self.maxPracticeLogIdSQL, on: conn, cacheable: true)) ?? 0
        let compactParts = try fetchCompactItemPartsTableUnlocked(maxLogId: maxLogId, on: conn)
        let thin = try fetchThinPracticeLogsAscUnlocked(maxLogIdHint: maxLogId, compactParts: compactParts, dashboardMode: true, on: conn)
        let errorAcc = try accumulateObjectiveErrorCountsUnlocked(
            minExclusive: nil, maxInclusive: nil, logSkillTable: thin.skillTable, on: conn
        )
        let writing = try fetchWritingDiagnosticsCombinedUnlocked(on: conn)
        let speaking = try fetchSpeakingDiagnosticsCombinedUnlocked(limit: 5, on: conn)
        let plan = includePlanAndPending ? try fetchActivePlanUnlocked(on: conn) : nil
        let pending = includePlanAndPending ? try countPendingRawCapturesUnlocked(on: conn) : 0
        let built = try buildDashboardBundle(
            settingsMap: settingsMap, chronologicalLogs: thin.logs, compactParts: compactParts, errorAcc: errorAcc,
            writing: writing, speaking: speaking, activePlan: plan, pendingCount: pending, now: now
        )
        return (built.snapshot, settingsMap, built.records)
    }

    public func fetchDashboardSnapshot(now: Date = Date()) throws -> DashboardSnapshot {
        let dayKey = Self.localDayBucket(for: now)
        let domains = CacheDomain.dashboardReadDomains
        switch checkCache(domains: domains, { $0.dashboardSnapshots[dayKey] }) {
        case .hit(let cached): return cached
        case .miss(let readEpochs, let canCache):
            if canCache && !isInMemoryDatabase,
               let parallel = try fetchDashboardSnapshotParallelIfEligible(
                   now: now, dayKey: dayKey, domains: domains, readEpochs: readEpochs
               )
            {
                return parallel
            }
            let payload = try performRead { conn in
                try inReadTransaction(on: conn) { try loadDashboardSerialUnlocked(now: now, includePlanAndPending: true, on: conn) }
            }
            if canCache {
                commitDashboardCache(
                    snapshot: payload.snapshot, settings: payload.settings, officialRecords: payload.records,
                    dayKey: dayKey, domains: domains, readEpochs: readEpochs
                )
            }
            return payload.snapshot
        }
    }

    private func fetchCompactLogSkillTableUnlocked(maxLogId: Int64, on conn: SQLiteConnection) throws -> CompactLogSkillTable {
        var table = CompactLogSkillTable(maxLogId: maxLogId)
        try conn.forEachRow("SELECT id, skill FROM practice_logs;") {
            if let skill = columnSkill($0, index: 1) { table.set(skill, forLogId: sqlite3_column_int64($0, 0)) }
        }
        return table
    }

    private func fetchDashboardSnapshotParallelIfEligible(
        now: Date, dayKey: Int, domains: CacheDomain, readEpochs: DomainEpochs
    ) throws -> DashboardSnapshot? {
        try performRead { conn0 -> DashboardSnapshot? in
            let maxLogId = (try? querySingleInt64(Self.maxPracticeLogIdSQL, on: conn0, cacheable: true)) ?? 0
            guard maxLogId >= 30 else { return nil }
            let slots = acquireExtraReadSlots(maxExtra: maxLogId >= 100 ? 3 : 2)
            guard !slots.isEmpty else { return nil }
            let group = DispatchGroup()
            let mid = maxLogId / 2
            let splitParts = maxLogId >= 100 && slots.count >= 2
            let partRanges: [(ReadPoolSlot, Int64?, Int64?)] = splitParts
                ? [(slots[0], nil, mid), (slots[1], mid, nil)] : [(slots[0], nil, nil)]
            let partBoxes = partRanges.map { slot, lo, hi in
                dispatchReadSlot(slot, group: group) {
                    try self.fetchCompactItemPartsRangeUnlocked(minExclusive: lo, maxInclusive: hi, on: $0)
                }
            }
            let splitErrors = slots.count >= 3
            let errSlot: ReadPoolSlot? = splitErrors ? slots[2] : (!splitParts && slots.count >= 2 ? slots[1] : nil)
            let errorsBox = errSlot.map { slot in
                dispatchReadSlot(slot, group: group) { conn in
                    try self.inReadTransaction(on: conn) {
                        let skills = try self.fetchCompactLogSkillTableUnlocked(maxLogId: maxLogId, on: conn)
                        return try self.accumulateObjectiveErrorCountsUnlocked(
                            minExclusive: nil, maxInclusive: splitErrors ? mid : nil, logSkillTable: skills, on: conn
                        )
                    }
                }
            }
            let conn0Outcome = Result {
                try inReadTransaction(on: conn0) {
                    let settingsMap = try fetchSettingsUnlocked(on: conn0)
                    let thin = try fetchThinPracticeLogsAscUnlocked(
                        maxLogIdHint: maxLogId, compactParts: nil, dashboardMode: true, on: conn0
                    )
                    let localErr = (splitErrors || errSlot == nil)
                        ? try accumulateObjectiveErrorCountsUnlocked(
                            minExclusive: splitErrors ? mid : nil, maxInclusive: nil, logSkillTable: thin.skillTable, on: conn0
                        ) : nil
                    return (
                        settingsMap: settingsMap, rawLogs: thin.logs, localErrors: localErr,
                        writing: try fetchWritingDiagnosticsCombinedUnlocked(on: conn0),
                        speaking: try fetchSpeakingDiagnosticsCombinedUnlocked(limit: 5, on: conn0),
                        activePlan: try fetchActivePlanUnlocked(on: conn0),
                        pendingCount: try countPendingRawCapturesUnlocked(on: conn0)
                    )
                }
            }
            group.wait()

            let main = try conn0Outcome.get()
            guard let compactParts = try Self.assembleCompactParts(maxLogId: maxLogId, boxes: partBoxes) else { return nil }
            var errorAcc = main.localErrors ?? ObjectiveErrorAccumulator()
            if let errorsBox {
                guard let v = errorsBox.value else { return nil }
                if main.localErrors != nil { errorAcc.merge(try v.get()) } else { errorAcc = try v.get() }
            } else if main.localErrors == nil {
                return nil
            }
            var logs = main.rawLogs
            Self.backfillZeroTotalQuestions(&logs, from: compactParts)
            let built = try buildDashboardBundle(
                settingsMap: main.settingsMap, chronologicalLogs: logs, compactParts: compactParts, errorAcc: errorAcc,
                writing: main.writing, speaking: main.speaking, activePlan: main.activePlan, pendingCount: main.pendingCount, now: now
            )
            return commitDashboardCache(
                snapshot: built.snapshot, settings: main.settingsMap, officialRecords: built.records,
                dayKey: dayKey, domains: domains, readEpochs: readEpochs
            ) ? built.snapshot : nil
        }
    }

    public func fetchDashboardDiagnostics() throws -> DashboardDiagnostics {
        try cachedRead(
            domains: CacheDomain.diagnosticsReadDomains,
            lookup: { $0.dashboardDiagnostics },
            store: { $0.dashboardDiagnostics = $1 },
            load: { conn in
                try inReadTransaction(on: conn) {
                    try loadDashboardSerialUnlocked(now: Date(), includePlanAndPending: false, on: conn).snapshot.diagnostics
                }
            }
        )
    }

    private func computeDashboardOfficialScores(
        chronologicalLogs: [PracticeLog], compactParts: CompactItemPartsTable, now: Date
    ) throws -> (officialRecords: [OfficialBandRecord], overall: DashboardOverallResult, trendPoints: [SkillTrendPoint]) {
        let officialRecords = try ObjectiveSetAssembler.resolveOfficialRecords(logs: chronologicalLogs, compactItemParts: compactParts)
        var bySkill: [[Double]] = [[], [], [], []]
        var trendPoints: [SkillTrendPoint] = []
        trendPoints.reserveCapacity(officialRecords.count)

        let localTZ = DateFormatting.currentLocalTZSignature()
        var lastDateStr = ""
        var lastParsedDate: Date?

        for record in officialRecords {
            bySkill[Int(CompactLogSkillTable.encode(record.skill)) - 1].append(record.bandScore)
            let parsedDate: Date
            if !lastDateStr.isEmpty && record.practicedDate == lastDateStr, let cached = lastParsedDate {
                parsedDate = cached
            } else {
                parsedDate = DateFormatting.parseLocalISODateFast(record.practicedDate, tzSignature: localTZ) ?? now
                lastDateStr = record.practicedDate
                lastParsedDate = parsedDate
            }
            trendPoints.append(SkillTrendPoint(
                logId: record.logId, practicedDate: record.practicedDate, date: parsedDate,
                skill: record.skill, bandScore: record.bandScore, testName: record.testName
            ))
        }
        let overall = try BandCalculator.dashboardOverall(
            listening: bySkill[0], reading: bySkill[1], writing: bySkill[2], speaking: bySkill[3]
        )
        return (officialRecords, overall, trendPoints)
    }

    private static func bindRangeBounds(_ stmt: OpaquePointer, lo: Int64?, hi: Int64?) {
        if let lo, let hi { bindParams(stmt, lo, hi) }
        else if let lo { bindParams(stmt, lo) }
        else if let hi { bindParams(stmt, hi) }
    }

    // Uses COVERING INDEX idx_qitems_log_part_qnum(log_id, part, q_num, is_correct) directly.
    private static let itemPartBaseSQL = "SELECT log_id, part, COUNT(*), SUM(is_correct) FROM question_items"
    private static let itemPartPerformancesSQL = "\(itemPartBaseSQL) GROUP BY log_id, part;"
    private static let itemPartPerformancesLowerSQL = "\(itemPartBaseSQL) WHERE log_id <= ? GROUP BY log_id, part;"
    private static let itemPartPerformancesMidSQL = "\(itemPartBaseSQL) WHERE log_id > ? AND log_id <= ? GROUP BY log_id, part;"
    private static let itemPartPerformancesUpperSQL = "\(itemPartBaseSQL) WHERE log_id > ? GROUP BY log_id, part;"

    private func fetchCompactItemPartsTableUnlocked(maxLogId: Int64, on conn: SQLiteConnection) throws -> CompactItemPartsTable {
        var table = CompactItemPartsTable(maxLogId: maxLogId)
        for (lid, counts) in try fetchCompactItemPartsRangeUnlocked(minExclusive: nil, maxInclusive: nil, on: conn) {
            table.set(counts, forLogId: lid)
        }
        return table
    }

    private func fetchCompactItemPartsRangeUnlocked(
        minExclusive: Int64?, maxInclusive: Int64?, on conn: SQLiteConnection
    ) throws -> [(Int64, CompactPartCounts)] {
        let sql: String = switch (minExclusive != nil, maxInclusive != nil) {
        case (true, true): Self.itemPartPerformancesMidSQL
        case (false, true): Self.itemPartPerformancesLowerSQL
        case (true, false): Self.itemPartPerformancesUpperSQL
        case (false, false): Self.itemPartPerformancesSQL
        }
        var out: [(Int64, CompactPartCounts)] = []
        out.reserveCapacity((minExclusive != nil || maxInclusive != nil) ? 256 : 128)
        var currentLogId: Int64 = -1
        var hasCurrentLog = false
        var currentCounts = CompactPartCounts()

        try conn.forEachRow(sql, bind: { Self.bindRangeBounds($0, lo: minExclusive, hi: maxInclusive) }) { stmt in
            let logId = sqlite3_column_int64(stmt, 0)
            if !hasCurrentLog || logId != currentLogId {
                if hasCurrentLog { out.append((currentLogId, currentCounts)) }
                currentLogId = logId
                hasCurrentLog = true
                currentCounts = CompactPartCounts()
            }
            currentCounts.add(
                part: Int(sqlite3_column_int64(stmt, 1)),
                correct: Int(sqlite3_column_int64(stmt, 3)),
                total: Int(sqlite3_column_int64(stmt, 2))
            )
        }
        if hasCurrentLog { out.append((currentLogId, currentCounts)) }
        return out
    }

    private static func computeSectionAccuracies(
        from logs: [PracticeLog], compactParts: CompactItemPartsTable,
        skill: Skill, partRange: ClosedRange<Int>, defaultSectionTotals: [Int: Int]
    ) -> [PartAccuracyStat] {
        var correctByPart = [Int](repeating: 0, count: 5)
        var totalByPart = [Int](repeating: 0, count: 5)

        for log in logs where log.skill == skill {
            if let compact = compactParts.counts(forLogId: log.id) {
                let entries: [(UInt8, Int, Int32, Int32)] = [
                    (1, 1, compact.p1Correct, compact.p1Total), (2, 2, compact.p2Correct, compact.p2Total),
                    (4, 3, compact.p3Correct, compact.p3Total), (8, 4, compact.p4Correct, compact.p4Total),
                ]
                for (bit, part, c, t) in entries where (compact.mask & bit) != 0 && partRange.contains(part) {
                    correctByPart[part] += Int(c)
                    totalByPart[part] += Int(t)
                }
                continue
            }
            let map = log.partBreakdown
            let present = partRange.filter { map["p\($0)"] != nil }
            guard !present.isEmpty else { continue }
            let parsed = ObjectiveSetAssembler.parseTestName(log.testName, skill: skill)
            let totalQ = log.totalQuestions
            let isSingle = (totalQ > 0 && totalQ < BandCalculator.fullTestMinimumQuestions)
                || (totalQ < BandCalculator.fullTestMinimumQuestions && parsed.sectionPart != nil)
            let parts = (isSingle && present.count == partRange.count)
                ? (parsed.sectionPart.flatMap { partRange.contains($0) ? [$0] : nil }
                   ?? present.filter { (map["p\($0)"] ?? 0) > 0 })
                : present
            for part in parts {
                guard let score = map["p\(part)"] else { continue }
                let expected = (parts.count == 1 && totalQ > 0 && totalQ < BandCalculator.fullTestMinimumQuestions)
                    ? totalQ : (defaultSectionTotals[part] ?? 10)
                correctByPart[part] += min(max(score, 0), expected)
                totalByPart[part] += expected
            }
        }
        return partRange.map { part in
            let c = correctByPart[part]
            let t = totalByPart[part]
            return PartAccuracyStat(
                part: part, label: "P\(part)", correctCount: c, totalCount: t,
                accuracyPercent: t > 0 ? (Double(c) / Double(t)) * 100.0 : 0.0
            )
        }
    }

    private static let wrongOrGuessedBaseSQL =
        "SELECT log_id, is_guessed, agy_error_type, auto_error_type FROM question_items WHERE (is_correct = 0 OR is_guessed = 1)"
    private static let partialWrongOrGuessedErrorsSQL = "\(wrongOrGuessedBaseSQL);"
    private static let partialWrongOrGuessedErrorsLowerSQL = "\(wrongOrGuessedBaseSQL) AND log_id <= ?;"
    private static let partialWrongOrGuessedErrorsUpperSQL = "\(wrongOrGuessedBaseSQL) AND log_id > ?;"

    private struct ObjectiveErrorAccumulator: Sendable {
        struct Bucket: Sendable {
            var slots = [Int](repeating: 0, count: 16)
            var extra: [String: Int] = [:]
            var total = 0

            mutating func record(_ resolved: (slot: Int, custom: String?)) {
                total += 1
                if resolved.slot >= 0 { slots[resolved.slot] &+= 1 }
                else if let custom = resolved.custom { extra[custom, default: 0] += 1 }
            }

            mutating func merge(_ other: Bucket) {
                total += other.total
                for i in 0..<16 { slots[i] &+= other.slots[i] }
                for (k, v) in other.extra { extra[k, default: 0] += v }
            }

            func toStats(skill: Skill, limit: Int) -> [ErrorTypeStat] {
                guard total > 0 else { return [] }
                var pairs: [(String, Int)] = []
                pairs.reserveCapacity(16 + extra.count)
                for idx in 0..<16 where slots[idx] > 0 { pairs.append((DatabaseManager.canonicalErrorCodes[idx], slots[idx])) }
                for (k, v) in extra where v > 0 { pairs.append((k, v)) }
                pairs.sort { $0.1 != $1.1 ? $0.1 > $1.1 : $0.0 < $1.0 }
                let slice = limit > 0 ? Array(pairs.prefix(limit)) : pairs
                let isReading = (skill == .reading)
                return slice.map { code, cnt in
                    ErrorTypeStat(
                        errorType: code,
                        displayName: isReading ? ReadingErrorType.displayName(for: code) : ListeningErrorType.displayName(for: code),
                        shortName: isReading ? ReadingErrorType.shortName(for: code) : ListeningErrorType.shortName(for: code),
                        count: cnt, percentage: (Double(cnt) / Double(total)) * 100.0
                    )
                }
            }
        }

        var listening = Bucket()
        var reading = Bucket()

        mutating func merge(_ other: ObjectiveErrorAccumulator) {
            listening.merge(other.listening)
            reading.merge(other.reading)
        }
    }

    private static let canonicalErrorCodes: [String] = [
        "lost_track", "distractor", "tfng_logic", "single_miss", "needs_review", "locator_miss", "missed_blank", "synonym_miss",
        "spelling_form", "guessed_lucky", "phonetic_blind", "paraphrase_miss",
        "distractor_trap", "format_trap", "time_run_out", "inference_trap",
    ]

    private func accumulateObjectiveErrorCountsUnlocked(
        minExclusive: Int64?, maxInclusive: Int64?, logSkillTable: CompactLogSkillTable, on conn: SQLiteConnection
    ) throws -> ObjectiveErrorAccumulator {
        let sql = maxInclusive != nil ? Self.partialWrongOrGuessedErrorsLowerSQL
            : (minExclusive != nil ? Self.partialWrongOrGuessedErrorsUpperSQL : Self.partialWrongOrGuessedErrorsSQL)
        var acc = ObjectiveErrorAccumulator()
        var lastLogId: Int64 = -1
        var lastSkillCode: UInt8 = 0

        try conn.forEachRow(sql, bind: { Self.bindRangeBounds($0, lo: minExclusive, hi: maxInclusive) }) { stmt in
            let logId = sqlite3_column_int64(stmt, 0)
            if logId != lastLogId {
                lastLogId = logId
                lastSkillCode = logSkillTable.skillCode(forLogId: logId)
            }
            guard lastSkillCode == 1 || lastSkillCode == 2 else { return }
            let resolved = Self.trimmedSQLiteErrorCodeSlot(stmt, index: 2)
                ?? Self.trimmedSQLiteErrorCodeSlot(stmt, index: 3)
                ?? (sqlite3_column_int64(stmt, 1) == 1 ? 9 : 4, nil)
            if lastSkillCode == 1 { acc.listening.record(resolved) } else { acc.reading.record(resolved) }
        }
        return acc
    }

    private static func finalizeObjectiveErrorBreakdowns(
        _ acc: ObjectiveErrorAccumulator, limit: Int
    ) -> (listening: [ErrorTypeStat], reading: [ErrorTypeStat]) {
        (acc.listening.toStats(skill: .listening, limit: limit), acc.reading.toStats(skill: .reading, limit: limit))
    }

    private static func trimmedSQLiteErrorCodeSlot(_ stmt: OpaquePointer, index: Int32) -> (slot: Int, custom: String?)? {
        guard let ptr = sqlite3_column_text(stmt, index) else { return nil }
        var start = 0
        var end = Int(sqlite3_column_bytes(stmt, index))
        while start < end && ptr[start] == 0x20 { start += 1 }
        while end > start && ptr[end - 1] == 0x20 { end -= 1 }
        let len = end - start
        guard len > 0 else { return nil }
        let p = ptr.advanced(by: start)

        switch (len, p[0]) {
        case (10, 0x6C): if memcmp(p, "lost_track", 10) == 0 { return (0, nil) }
        case (10, 0x64): if memcmp(p, "distractor", 10) == 0 { return (1, nil) }
        case (10, 0x74): if memcmp(p, "tfng_logic", 10) == 0 { return (2, nil) }
        case (11, 0x73): if memcmp(p, "single_miss", 11) == 0 { return (3, nil) }
        case (12, 0x6E): if memcmp(p, "needs_review", 12) == 0 { return (4, nil) }
        case (12, 0x6C): if memcmp(p, "locator_miss", 12) == 0 { return (5, nil) }
        case (12, 0x6D): if memcmp(p, "missed_blank", 12) == 0 { return (6, nil) }
        case (12, 0x73): if memcmp(p, "synonym_miss", 12) == 0 { return (7, nil) }
        case (13, 0x73): if memcmp(p, "spelling_form", 13) == 0 { return (8, nil) }
        case (13, 0x67): if memcmp(p, "guessed_lucky", 13) == 0 { return (9, nil) }
        case (14, 0x70): if memcmp(p, "phonetic_blind", 14) == 0 { return (10, nil) }
        case (15, 0x70): if memcmp(p, "paraphrase_miss", 15) == 0 { return (11, nil) }
        case (15, 0x64): if memcmp(p, "distractor_trap", 15) == 0 { return (12, nil) }
        case (11, 0x66): if memcmp(p, "format_trap", 11) == 0 { return (13, nil) }
        case (12, 0x74): if memcmp(p, "time_run_out", 12) == 0 { return (14, nil) }
        case (14, 0x69): if memcmp(p, "inference_trap", 14) == 0 { return (15, nil) }
        default: break
        }
        return (-1, String(decoding: UnsafeBufferPointer(start: p, count: len), as: UTF8.self))
    }

    private static func averageFourCriteria(_ sums: [Double], _ counts: [Int]) -> [Double] {
        (0..<4).map { counts[$0] > 0 ? sums[$0] / Double(counts[$0]) : 0.0 }
    }

    private func fetchWritingDiagnosticsCombinedUnlocked(
        on conn: SQLiteConnection
    ) throws -> (criteria: WritingCriteriaAverage, tasks: [WritingTaskAverageStat]) {
        let sql = """
        SELECT task_type, COUNT(*), COALESCE(SUM(tr_score), 0.0), COUNT(tr_score),
               COALESCE(SUM(cc_score), 0.0), COUNT(cc_score), COALESCE(SUM(lr_score), 0.0), COUNT(lr_score),
               COALESCE(SUM(gra_score), 0.0), COUNT(gra_score), COALESCE(SUM(band_overall), 0.0), COUNT(band_overall)
        FROM writing_submissions WHERE status = 'graded' GROUP BY task_type;
        """
        var totalGraded = 0
        var sums = [0.0, 0.0, 0.0, 0.0]
        var counts = [0, 0, 0, 0]
        var byTask: [WritingTaskType: (count: Int, avg: Double)] = [:]
        try conn.forEachRow(sql) { stmt in
            let r = SQLiteRow(stmt: stmt)
            totalGraded += r.i(1)
            for k in 0..<4 {
                sums[k] += r.dbl(Int32(2 + k * 2))
                counts[k] += r.i(Int32(3 + k * 2))
            }
            let bc = r.i(11)
            if let t = WritingTaskType(rawValue: r.str(0)), bc > 0 { byTask[t] = (bc, r.dbl(10) / Double(bc)) }
        }
        let a = Self.averageFourCriteria(sums, counts)
        let criteria = totalGraded > 0
            ? WritingCriteriaAverage(tr: a[0], cc: a[1], lr: a[2], gra: a[3], gradedCount: totalGraded) : .empty
        let tasks = [WritingTaskType.task1, .task2].map {
            WritingTaskAverageStat(taskType: $0, averageBand: byTask[$0]?.avg ?? 0, count: byTask[$0]?.count ?? 0)
        }
        return (criteria, tasks)
    }

    private static func resolveWeakestSkill(
        averages: DashboardSkillAverages, stageMinFloor: Double,
        listeningHasData: Bool, readingHasData: Bool, writingHasData: Bool, speakingHasData: Bool
    ) -> Skill {
        var weakest: (skill: Skill, gap: Double)?
        for skill in [Skill.listening, .reading, .writing, .speaking] {
            guard let score = averages[skill] else { continue }
            let gap = score - stageMinFloor
            if weakest == nil || gap < (weakest?.gap ?? 0) - 1e-9 { weakest = (skill, gap) }
        }
        if let weakest { return weakest.skill }
        let fallbacks: [(Skill, Bool)] = [
            (.listening, listeningHasData), (.reading, readingHasData), (.writing, writingHasData), (.speaking, speakingHasData),
        ]
        return fallbacks.first(where: \.1)?.0 ?? .listening
    }

    private func fetchSpeakingDiagnosticsCombinedUnlocked(
        limit: Int, on conn: SQLiteConnection
    ) throws -> (criteria: SpeakingCriteriaAverage, recent: [SpeakingScorePoint]) {
        let sql = """
        SELECT id, practiced_date, band_overall, topic_title, fc_score, lr_score, gra_score, p_score
        FROM speaking_sessions WHERE status = 'graded' AND band_overall IS NOT NULL ORDER BY practiced_date DESC, id DESC;
        """
        let capped = max(0, limit)
        var sessionCount = 0
        var sums = [0.0, 0.0, 0.0, 0.0]
        var counts = [0, 0, 0, 0]
        var recent: [SpeakingScorePoint] = []
        recent.reserveCapacity(capped)
        try conn.forEachRow(sql) { stmt in
            let r = SQLiteRow(stmt: stmt)
            guard let band = r.optDbl(2), band.isFinite else { return }
            sessionCount += 1
            for k in 0..<4 {
                if let v = r.optDbl(Int32(4 + k)), v.isFinite {
                    sums[k] += v
                    counts[k] += 1
                }
            }
            if recent.count < capped {
                recent.append(SpeakingScorePoint(id: r.i64(0), practicedDate: r.str(1), bandOverall: band, topicTitle: r.str(3)))
            }
        }
        let a = Self.averageFourCriteria(sums, counts)
        let criteria = sessionCount > 0
            ? SpeakingCriteriaAverage(fc: a[0], lr: a[1], gra: a[2], p: a[3], sessionCount: sessionCount) : .empty
        recent.reverse()
        return (criteria, recent)
    }

    // MARK: - Practice Logs & Question Items

    public func fetchPracticeLogs(skill: Skill? = nil) throws -> [PracticeLog] {
        let cacheKey = skill?.rawValue ?? "__all__"
        return try cachedRead(
            domains: CacheDomain.objectiveLogReadDomains,
            lookup: { $0.practiceLogs[cacheKey] },
            store: { $0.practiceLogs[cacheKey] = $1 },
            load: { conn in try fetchPracticeLogsUnlocked(skill: skill, on: conn) }
        )
    }

    private static let practiceLogsAssemblyAscSQL = """
    SELECT id, practiced_date, skill, test_name, raw_score, band_score, total_questions, part_breakdown_json, created_at
    FROM practice_logs ORDER BY practiced_date ASC, id ASC;
    """

    private func fetchThinPracticeLogsAscUnlocked(
        maxLogIdHint: Int64, compactParts: CompactItemPartsTable?, dashboardMode: Bool, on conn: SQLiteConnection
    ) throws -> (logs: [PracticeLog], needsItemParts: Bool, maxLogId: Int64, skillTable: CompactLogSkillTable) {
        var logs: [PracticeLog] = []
        logs.reserveCapacity(dashboardMode ? max(64, min(Int(maxLogIdHint), 2048)) : 64)
        var skillTable = CompactLogSkillTable(maxLogId: dashboardMode ? maxLogIdHint : 0)
        var needsItemParts = false
        var maxLogId: Int64 = 0
        var lastDate = LastUTF8StringCache()
        var lastCreated = LastUTF8StringCache()
        var testNamePool = FastSourceTestPool()

        try conn.forEachRow(Self.practiceLogsAssemblyAscSQL) { stmt in
            let r = SQLiteRow(stmt: stmt)
            let logId = r.i64(0)
            if logId > maxLogId { maxLogId = logId }
            guard let parsedSkill = columnSkill(stmt, index: 2) else {
                Self.logWarning("Skipping practice_logs row id=\(logId) with unknown skill '\(r.str(2))'.")
                return
            }
            if dashboardMode { skillTable.set(parsedSkill, forLogId: logId) }
            let bandScore = r.optDbl(5)
            let rawTotal = r.i(6)
            let isObjective = parsedSkill == .listening || parsedSkill == .reading
            let needsPartMeta = !dashboardMode && isObjective
                && (rawTotal == 0 || rawTotal < BandCalculator.fullTestMinimumQuestions || bandScore == nil)
            if needsPartMeta { needsItemParts = true }
            let effectiveTotal = (dashboardMode && rawTotal == 0)
                ? (compactParts?.counts(forLogId: logId)?.totalQuestionsSum ?? 0) : rawTotal
            let (testName, _, _) = testNamePool.intern(stmt, index: 3)
            logs.append(PracticeLog(
                id: logId, practicedDate: lastDate.columnString(stmt, index: 1), skill: parsedSkill,
                sourceSite: "", testName: testName, durationMin: nil,
                rawScore: r.optInt(4), bandScore: bandScore, totalQuestions: effectiveTotal,
                partBreakdownJSON: ((dashboardMode && isObjective) || needsPartMeta) ? r.jsonObj(7) : "{}",
                criteriaJSON: "{}", notes: "", writingSubmissionId: nil, speakingSessionId: nil,
                createdAt: lastCreated.columnString(stmt, index: 8), captureFingerprint: "", sourceUrl: ""
            ))
        }
        return (logs, needsItemParts, maxLogId, skillTable)
    }

    private static func backfillZeroTotalQuestions(
        _ logs: inout [PracticeLog], from compactParts: CompactItemPartsTable
    ) {
        for idx in logs.indices where logs[idx].totalQuestions == 0 {
            if let sum = compactParts.counts(forLogId: logs[idx].id)?.totalQuestionsSum, sum > 0 {
                logs[idx].totalQuestions = sum
            }
        }
    }

    private static let practiceLogFullSelectSQL = """
    SELECT pl.id, pl.practiced_date, pl.skill, pl.source_site, pl.test_name, pl.duration_min,
           pl.raw_score, pl.band_score,
           CASE WHEN pl.total_questions > 0 THEN pl.total_questions
                ELSE (SELECT COUNT(*) FROM question_items qi WHERE qi.log_id = pl.id) END AS effective_total_questions,
           pl.part_breakdown_json, pl.criteria_json, pl.notes,
           pl.writing_submission_id, pl.speaking_session_id, pl.created_at, pl.capture_fingerprint, pl.source_url
    FROM practice_logs pl
    """

    private func readPracticeLogRow(_ stmt: OpaquePointer, createdCache: inout LastUTF8StringCache) -> PracticeLog? {
        let r = SQLiteRow(stmt: stmt)
        guard let parsedSkill = columnSkill(stmt, index: 2) else {
            Self.logWarning("Skipping practice_logs row id=\(r.i64(0)) with unknown skill '\(r.str(2))'.")
            return nil
        }
        return PracticeLog(
            id: r.i64(0), practicedDate: r.str(1), skill: parsedSkill, sourceSite: r.str(3), testName: r.str(4),
            durationMin: r.optInt(5), rawScore: r.optInt(6), bandScore: r.optDbl(7), totalQuestions: r.i(8),
            partBreakdownJSON: r.str(9), criteriaJSON: r.str(10), notes: r.str(11),
            writingSubmissionId: r.optI64(12), speakingSessionId: r.optI64(13),
            createdAt: createdCache.columnString(stmt, index: 14), captureFingerprint: r.str(15), sourceUrl: r.str(16)
        )
    }

    private func fetchPracticeLogsUnlocked(skill: Skill?, on conn: SQLiteConnection) throws -> [PracticeLog] {
        let whereClause = skill != nil ? "WHERE pl.skill = ?" : ""
        let sql = "\(Self.practiceLogFullSelectSQL) \(whereClause) ORDER BY pl.practiced_date DESC, pl.id DESC;"
        var lastCreated = LastUTF8StringCache()
        return try conn.queryRows(sql, reserveCapacity: 64, bind: { stmt in
            if let skill { bindText(stmt, index: 1, value: skill.rawValue) }
        }) { stmt in
            readPracticeLogRow(stmt, createdCache: &lastCreated)
        }
    }

    private static let effectiveErrorTypeExprSQL = """
    CASE WHEN TRIM(qi.agy_error_type) != '' THEN TRIM(qi.agy_error_type)
         WHEN TRIM(qi.auto_error_type) != '' THEN TRIM(qi.auto_error_type)
         WHEN qi.is_guessed = 1 THEN 'guessed_lucky' WHEN qi.is_correct = 0 THEN 'needs_review' ELSE '' END
    """

    public func fetchFirstLogIdMatching(
        skill: Skill, onlyWrong: Bool, errorCode: String?, preferredLogId: Int64? = nil
    ) throws -> Int64? {
        let trimmedCode = errorCode?.trimmed ?? ""
        return try performRead { conn in
            var clauses: [String] = []
            if onlyWrong { clauses.append("qi.is_correct = 0") }
            if !trimmedCode.isEmpty { clauses.append("\(Self.effectiveErrorTypeExprSQL) = ?") }
            let pred = clauses.isEmpty ? "1 = 1" : clauses.joined(separator: " AND ")

            if let preferredLogId {
                let checkSQL = """
                SELECT 1 FROM practice_logs pl JOIN question_items qi ON qi.log_id = pl.id
                WHERE pl.id = ? AND pl.skill = ? AND \(pred) LIMIT 1;
                """
                let ok = try conn.queryOne(checkSQL, bind: { stmt in
                    bindParams(stmt, preferredLogId, skill.rawValue)
                    if !trimmedCode.isEmpty { bindText(stmt, index: 3, value: trimmedCode) }
                }) { _ in true } ?? false
                if ok { return preferredLogId }
            }

            let sql = """
            SELECT pl.id FROM practice_logs pl WHERE pl.skill = ?
              AND EXISTS (SELECT 1 FROM question_items qi WHERE qi.log_id = pl.id AND \(pred))
            ORDER BY pl.practiced_date DESC, pl.id DESC LIMIT 1;
            """
            return try conn.queryOne(sql, bind: { stmt in
                bindText(stmt, index: 1, value: skill.rawValue)
                if !trimmedCode.isEmpty { bindText(stmt, index: 2, value: trimmedCode) }
            }) { sqlite3_column_int64($0, 0) }
        }
    }

    public func fetchQuestionItems(logId: Int64) throws -> [QuestionItem] {
        try cachedRead(
            domains: .questionItems, lookup: { $0.questionItems[logId] },
            store: { ReadCache.insertBounded($1, forKey: logId, into: &$0.questionItems, limit: ReadCache.maxReviewLogEntries) },
            load: { try fetchQuestionItemsUnlocked(logId: logId, on: $0) }
        )
    }

    private static let questionItemsByLogSQL = """
    SELECT id, log_id, q_num, part, question_type, question_text, user_answer, correct_answer,
           is_correct, is_guessed, transcript_excerpt, auto_error_type, agy_error_type, agy_diagnosis,
           created_at, group_index, options_json, official_explanation, evidence_anchor_json
    FROM question_items WHERE log_id = ? ORDER BY q_num ASC, id ASC;
    """

    private func fetchQuestionItemsUnlocked(logId: Int64, on conn: SQLiteConnection) throws -> [QuestionItem] {
        var lastCreated = LastUTF8StringCache()
        return try conn.queryRows(Self.questionItemsByLogSQL, reserveCapacity: 40, bind: { bindParams($0, logId) }) { stmt in
            let r = SQLiteRow(stmt: stmt)
            return QuestionItem(
                id: r.i64(0), logId: r.i64(1), qNum: r.i(2), part: r.i(3),
                questionType: r.str(4), questionText: r.str(5), userAnswer: r.str(6), correctAnswer: r.str(7),
                isCorrect: r.bool(8), isGuessed: r.bool(9), transcriptExcerpt: r.str(10),
                autoErrorType: r.str(11), agyErrorType: r.str(12), agyDiagnosis: r.str(13),
                createdAt: lastCreated.columnString(stmt, index: 14), groupIndex: r.optInt(15),
                optionsJson: r.str(16), officialExplanation: r.str(17), evidenceAnchorJson: r.str(18)
            )
        }
    }

    public func toggleQuestionGuessed(itemId: Int64, isGuessed: Bool) throws {
        try performConditionalWrite(invalidating: [.questionItems, .dashboard], invalidateAttachments: true) { conn in
            let sql = isGuessed
                ? """
                UPDATE question_items SET is_guessed = 1,
                    auto_error_type = CASE WHEN TRIM(auto_error_type) = '' THEN 'guessed_lucky' ELSE auto_error_type END
                WHERE id = ? AND is_correct = 1 AND (is_guessed != 1 OR TRIM(auto_error_type) = '');
                """
                : """
                UPDATE question_items SET is_guessed = 0,
                    auto_error_type = CASE WHEN is_correct = 1 AND auto_error_type = 'guessed_lucky' THEN '' ELSE auto_error_type END,
                    agy_error_type = CASE WHEN is_correct = 1 AND agy_error_type = 'guessed_lucky' THEN '' ELSE agy_error_type END
                WHERE id = ?
                  AND (is_guessed != 0 OR (is_correct = 1 AND (auto_error_type = 'guessed_lucky' OR agy_error_type = 'guessed_lucky')));
                """
            try conn.exec(sql) { bindParams($0, itemId) }
            return ((), sqlite3_changes(conn.handle) > 0)
        }
    }

    public func updateQuestionErrorType(questionId: Int64, errorType: String?) throws {
        let normalized = errorType?.trimmed ?? ""
        try performConditionalWrite(invalidating: [.questionItems, .dashboard], invalidateAttachments: true) { conn in
            try conn.exec("UPDATE question_items SET agy_error_type = ?1 WHERE id = ?2 AND agy_error_type != ?1;") {
                bindParams($0, normalized, questionId)
            }
            return ((), sqlite3_changes(conn.handle) > 0)
        }
    }

    // MARK: - Practice Materials & Attachment Lifecycle

    public func fetchPracticeMaterials(logId: Int64) throws -> [PracticeMaterial] {
        try cachedRead(
            domains: .materials, lookup: { $0.practiceMaterials[logId] },
            store: { ReadCache.insertBounded($1, forKey: logId, into: &$0.practiceMaterials, limit: ReadCache.maxReviewLogEntries) },
            load: { try fetchPracticeMaterialsUnlocked(logId: logId, on: $0) }
        )
    }

    private static let practiceMaterialsByLogSQL = """
    SELECT id, log_id, part, title, subtitle, content_blocks_json, question_groups_json,
           audio_url, audio_local_path, audio_duration_sec, created_at, updated_at
    FROM practice_materials WHERE log_id = ? ORDER BY part ASC, id ASC;
    """

    private func fetchPracticeMaterialsUnlocked(logId: Int64, on conn: SQLiteConnection) throws -> [PracticeMaterial] {
        try conn.queryRows(Self.practiceMaterialsByLogSQL, reserveCapacity: 4, bind: { bindParams($0, logId) }) { stmt in
            let r = SQLiteRow(stmt: stmt)
            return PracticeMaterial(
                id: r.i64(0), logId: r.i64(1), part: r.i(2), title: r.str(3), subtitle: r.str(4),
                contentBlocks: PracticeMaterial.decodeContentBlocks(from: r.str(5)),
                questionGroups: PracticeMaterial.decodeQuestionGroups(from: r.str(6)),
                audioUrl: r.str(7), audioLocalPath: r.str(8), audioDurationSec: r.optDbl(9),
                createdAt: r.str(10), updatedAt: r.str(11)
            )
        }
    }

    public func upsertPracticeMaterials(logId: Int64, materials: [PracticeMaterialDraft]) throws {
        guard !materials.isEmpty else { return }
        try performWrite(invalidating: .materials, invalidateAttachments: true) { conn in
            try inTransaction(on: conn) { try upsertPracticeMaterialsUnlocked(logId: logId, materials: materials, on: conn) }
        }
    }

    private static func preferLocalPath(existing: String, incoming: String) -> String {
        if !incoming.isEmpty && !isRemoteURL(incoming) { return incoming }
        return existing.isEmpty ? incoming : existing
    }

    private func upsertPracticeMaterialsUnlocked(
        logId: Int64, materials: [PracticeMaterialDraft], on conn: SQLiteConnection
    ) throws {
        let validMaterials = materials.filter { (1...4).contains($0.part) }
        guard !validMaterials.isEmpty else { return }

        var existingByPart: [Int: (String, String, String, String, String, String, Double?)] = [:]
        let exSQL = """
        SELECT part, title, subtitle, content_blocks_json, question_groups_json,
               audio_url, audio_local_path, audio_duration_sec FROM practice_materials WHERE log_id = ?;
        """
        try conn.forEachRow(exSQL, bind: { bindParams($0, logId) }) { stmt in
            let r = SQLiteRow(stmt: stmt)
            existingByPart[r.i(0)] = (
                r.str(1).trimmed, r.str(2).trimmed, r.str(3), r.str(4), r.str(5).trimmed, r.str(6).trimmed, r.optDbl(7)
            )
        }

        let sql = """
        INSERT INTO practice_materials (
            log_id, part, title, subtitle, content_blocks_json, question_groups_json,
            audio_url, audio_local_path, audio_duration_sec, updated_at
        ) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, datetime('now', 'localtime'))
        ON CONFLICT(log_id, part) DO UPDATE SET
            title = excluded.title, subtitle = excluded.subtitle,
            content_blocks_json = excluded.content_blocks_json, question_groups_json = excluded.question_groups_json,
            audio_url = excluded.audio_url, audio_local_path = excluded.audio_local_path,
            audio_duration_sec = excluded.audio_duration_sec, updated_at = datetime('now', 'localtime');
        """
        try conn.execBatch(sql, items: validMaterials) { stmt, m in
            var title = m.title.trimmed
            var subtitle = m.subtitle.trimmed
            var blocksJSON = m.contentBlocksJSON
            var groupsJSON = m.questionGroupsJSON
            var audioUrl = m.audioUrl.trimmed
            var audioLocal = m.audioLocalPath.trimmed
            var duration: Double? = (m.audioDurationSec.map { $0.isFinite && $0 > 0 } == true) ? m.audioDurationSec : nil
            if let ex = existingByPart[m.part] {
                title = Self.pickRicherTitle(existing: ex.0, incoming: title)
                if !ex.1.isEmpty && (subtitle.isEmpty || subtitle.count < ex.1.count) { subtitle = ex.1 }
                let exBlocks = PracticeMaterial.decodeContentBlocks(from: ex.2)
                if !exBlocks.isEmpty && (m.contentBlocks.isEmpty
                    || Self.contentBlocksRichness(m.contentBlocks) < Self.contentBlocksRichness(exBlocks)) { blocksJSON = ex.2 }
                let exGroups = PracticeMaterial.decodeQuestionGroups(from: ex.3)
                let merged = Self.mergeQuestionGroupsPreservingRichness(existing: exGroups, incoming: m.questionGroups)
                groupsJSON = merged.isEmpty ? (exGroups.isEmpty ? groupsJSON : ex.3) : PracticeMaterial.encodeQuestionGroups(merged)
                if audioUrl.isEmpty { audioUrl = ex.4 }
                audioLocal = Self.preferLocalPath(existing: ex.5, incoming: audioLocal)
                duration = duration ?? ex.6
            }
            bindParams(stmt, logId, m.part, title, subtitle, blocksJSON, groupsJSON, audioUrl, audioLocal, duration)
        }
    }

    private static func contentBlocksRichness(_ blocks: [ContentBlock]) -> Int {
        guard !blocks.isEmpty else { return 0 }
        return blocks.reduce(blocks.count * 100) {
            $0 + $1.text.trimmed.count + ($1.startSec != nil ? 50 : 0) + ($1.speaker?.trimmed.isEmpty == false ? 20 : 0)
        }
    }

    private static func questionGroupsRichness(_ groups: [QuestionGroup]) -> Int {
        guard !groups.isEmpty else { return 0 }
        return groups.reduce(groups.count * 100) {
            $0 + $1.options.count * 25 + ($1.imageLocalPaths?.count ?? 0) * 200
                + ($1.imageUrls?.count ?? 0) * 80 + $1.instruction.trimmed.count + $1.sharedStem.trimmed.count
        }
    }

    private static func mergeQuestionGroupsPreservingRichness(
        existing: [QuestionGroup], incoming: [QuestionGroup]
    ) -> [QuestionGroup] {
        guard !existing.isEmpty else { return incoming }
        guard !incoming.isEmpty else { return existing }
        let preferIncoming = questionGroupsRichness(incoming) >= questionGroupsRichness(existing)
        let primary = preferIncoming ? incoming : existing
        let secondary = preferIncoming ? existing : incoming
        let secByIdx = Dictionary(secondary.map { ($0.groupIndex, $0) }, uniquingKeysWith: { _, latest in latest })

        return primary.map { group in
            guard let fb = secByIdx[group.groupIndex] ?? secondary.first(where: { $0.qStart == group.qStart && $0.qEnd == group.qEnd })
            else { return group }
            var merged = group
            if (merged.imageUrls?.isEmpty ?? true), let urls = fb.imageUrls, !urls.isEmpty { merged.imageUrls = urls }
            if (merged.imageLocalPaths?.isEmpty ?? true), let locals = fb.imageLocalPaths, !locals.isEmpty {
                merged.imageLocalPaths = locals
            }
            return merged
        }
    }

    private static func isRemoteURL(_ value: String) -> Bool { CaptureRichnessScore.isRemotePath(value.trimmed) }

    private static let genericTestNames: Set<String> = [
        "ielts reading practice", "ielts listening practice", "ielts writing practice",
        "ielts reading", "ielts listening", "ielts writing", "阅读套题", "听力套题", "写作练习",
    ]

    private static func isGenericTestName(_ name: String) -> Bool {
        let lower = name.trimmed.lowercased()
        return lower.isEmpty || genericTestNames.contains(lower)
            || (lower.count <= 4 && (lower.hasPrefix("剑") || lower.hasPrefix("c")))
    }

    private static let writingPromptTimingBoilerplateRegex = DataDomainUtil.rx(
        #"^\s*you\s+should\s+spend\s+about\s+\d+\s+minutes?\s+on\s+this\s+task\.?\s*"#, [.caseInsensitive]
    )
    private static let koolearnWriteHtmlIdRegex = DataDomainUtil.rx(
        #"/ielts/write/([^/?#]+?)(?:\.(?:html\.json|html|json))$"#, [.caseInsensitive]
    )

    public static func canonicalWritingComparisonText(_ raw: String) -> String {
        DataDomainUtil.collapseWhitespace(raw)
    }

    private static func canonicalWritingPromptKey(_ raw: String) -> String {
        let collapsed = DataDomainUtil.collapseWhitespace(raw)
        guard !collapsed.isEmpty else { return "" }
        return DataDomainUtil.collapseWhitespace(
            DataDomainUtil.replaceMatches(writingPromptTimingBoilerplateRegex, in: collapsed, with: "")
        ).lowercased()
    }

    private static func writingParagraphCount(_ raw: String) -> Int {
        raw.components(separatedBy: .newlines).filter { !$0.trimmingCharacters(in: .whitespaces).isEmpty }.count
    }

    private static func extractKoolearnWritingQuestionId(from sourceUrl: String) -> String? {
        guard let trimmed = DataDomainUtil.nonEmpty(sourceUrl), let comps = URLComponents(string: trimmed) else { return nil }
        let lowerPath = comps.path.lowercased()
        guard lowerPath.contains("/write") || lowerPath.contains("/writing") else { return nil }
        let nonEntity: Set<String> = [
            "answer", "result", "end", "lyric", "index", "list",
            "practice", "report", "analysis", "test", "mock", "newmock", "paper", "practical",
        ]
        func validId(_ raw: String?) -> String? {
            let norm = (raw ?? "").trimmed.lowercased()
            return (!norm.isEmpty && !nonEntity.contains(norm)) ? norm : nil
        }
        if let items = comps.queryItems {
            for key in ["id", "questionId", "question_id"] {
                if let hit = validId(items.first(where: { $0.name.caseInsensitiveCompare(key) == .orderedSame })?.value) {
                    return hit
                }
            }
        }
        return validId(DataDomainUtil.firstCapture(koolearnWriteHtmlIdRegex, in: lowerPath))
    }

    private static func pickRicherTitle(existing: String, incoming: String) -> String {
        let ex = existing.trimmed
        let inc = incoming.trimmed
        guard !inc.isEmpty else { return ex }
        guard !ex.isEmpty else { return inc }
        if isGenericTestName(ex) != isGenericTestName(inc) { return isGenericTestName(ex) ? inc : ex }
        let exId = ReviewRecordHierarchy.parseTestIdentity(from: ex, allowWritingTaskStrip: true)
        let incId = ReviewRecordHierarchy.parseTestIdentity(from: inc, allowWritingTaskStrip: true)
        if !exId.hasTestLevel && incId.hasTestLevel {
            if exId.bookNumber == nil || incId.bookNumber == nil || exId.bookNumber == incId.bookNumber { return inc }
        }
        if exId.hasTestLevel && (!incId.hasTestLevel || exId.inlineTaskType != nil) { return ex }
        if inc.count > ex.count && inc.lowercased().contains(ex.lowercased()) { return inc }
        return ex
    }

    private static func normalizeStoredQuestionType(_ raw: String) -> String {
        let t = raw.trimmed
        let lower = t.lowercased()
        return (lower == "listening_gap_filling" || lower == "reading_gap_filling") ? "gap_fill" : t
    }

    public func findRelatedStudyClipSourceUrls(skill: String) throws -> [(sourceTest: String, sourceUrl: String)] {
        let cleanSkill = skill.trimmed.lowercased()
        guard !cleanSkill.isEmpty else { return [] }
        let sql = """
        SELECT TRIM(source_test) AS clean_test, TRIM(source_url) AS clean_url FROM study_clips
        WHERE skill = ? AND TRIM(source_test) != '' AND TRIM(source_url) != ''
        GROUP BY TRIM(source_test), TRIM(source_url)
        ORDER BY MAX(updated_at) DESC, MAX(id) DESC, clean_test ASC, clean_url ASC;
        """
        return try performRead { conn in
            try conn.queryRows(sql, bind: { bindText($0, index: 1, value: cleanSkill) }) { stmt in
                let test = columnString(stmt, index: 0).trimmed
                let url = columnString(stmt, index: 1).trimmed
                return (!test.isEmpty && !url.isEmpty) ? (sourceTest: test, sourceUrl: url) : nil
            }
        }
    }

    public func countLogsNeedingMaterialBackfill(skill: Skill? = nil) throws -> Int {
        if let skill, skill != .reading && skill != .listening { return 0 }
        let check = checkCache(domains: .materialBackfillReadDomains) { $0.materialBackfillSummary }
        let cached: [Int64: LogMaterialBackfillSummary]? = if case .hit(let v) = check { v } else { nil }
        let (candidates, byLogId) = try performRead { conn -> ([(id: Int64, skill: Skill)], [Int64: LogMaterialBackfillSummary]) in
            try inReadTransaction(on: conn) {
                let logSQL = skill != nil
                    ? "SELECT id, skill FROM practice_logs WHERE skill = ?;"
                    : "SELECT id, skill FROM practice_logs WHERE skill IN ('reading', 'listening');"
                let rows: [(id: Int64, skill: Skill)] = try conn.queryRows(logSQL, bind: {
                    if let skill { bindParams($0, skill.rawValue) }
                }) { stmt in columnSkill(stmt, index: 1).map { (sqlite3_column_int64(stmt, 0), $0) } }
                guard !rows.isEmpty else { return ([], [:]) }
                return (rows, try cached ?? fetchMaterialBackfillSummaryUnlocked(on: conn))
            }
        }
        if case .miss(let epochs, true) = check, !candidates.isEmpty {
            commitCache(domains: .materialBackfillReadDomains, readEpochs: epochs) { $0.materialBackfillSummary = byLogId }
        }
        let store = attachmentStore
        return candidates.reduce(0) {
            $0 + (Self.needsMaterialBackfill(skill: $1.skill, summary: byLogId[$1.id], attachmentStore: store) ? 1 : 0)
        }
    }

    private static func isVisualDiagramQuestionType(_ rawType: String) -> Bool {
        ["map", "map_labeling", "diagram", "diagram_labeling"].contains(rawType.trimmed.lowercased())
    }

    private static let mediaGroupsSelectExprSQL = """
    CASE WHEN INSTR(question_groups_json, 'image_urls') > 0 OR INSTR(question_groups_json, 'image_local_paths') > 0
              OR INSTR(LOWER(question_groups_json), 'map') > 0 OR INSTR(LOWER(question_groups_json), 'diagram') > 0
         THEN question_groups_json ELSE '' END
    """

    private func fetchMaterialBackfillSummaryUnlocked(on conn: SQLiteConnection) throws -> [Int64: LogMaterialBackfillSummary] {
        let matSQL = """
        SELECT log_id, part,
               CASE WHEN content_blocks_json IN ('', '[]') THEN 0
                    WHEN json_valid(content_blocks_json) = 1 AND json_array_length(content_blocks_json) > 0 THEN 1 ELSE 0 END,
               audio_local_path, \(Self.mediaGroupsSelectExprSQL)
        FROM practice_materials;
        """
        var summaryByLogId: [Int64: LogMaterialBackfillSummary] = [:]
        try conn.forEachRow(matSQL) { stmt in
            let r = SQLiteRow(stmt: stmt)
            let mediaJSON = r.str(4).trimmed
            let groupImages: [QuestionGroupImageBackfillState] = mediaJSON.isEmpty ? []
                : PracticeMaterial.decodeQuestionGroups(from: mediaJSON).compactMap { g in
                    let remoteCount = (g.imageUrls ?? []).filter { !$0.trimmed.isEmpty }.count
                    let reqDiagram = Self.isVisualDiagramQuestionType(g.questionType)
                    guard remoteCount > 0 || reqDiagram else { return nil }
                    return (remoteCount, (g.imageLocalPaths ?? []).map(\.trimmed).filter { !$0.isEmpty }, reqDiagram)
                }
            summaryByLogId[r.i64(0), default: ([], [:])].partsByNumber[r.i(1)] = (r.bool(2), r.str(3).trimmed, groupImages)
        }
        try conn.forEachRow("SELECT DISTINCT log_id, part FROM question_items WHERE part BETWEEN 1 AND 4;") { stmt in
            summaryByLogId[sqlite3_column_int64(stmt, 0), default: ([], [:])].expectedParts.insert(Int(sqlite3_column_int64(stmt, 1)))
        }
        return summaryByLogId
    }

    private static func needsMaterialBackfill(
        skill: Skill, summary: LogMaterialBackfillSummary?, attachmentStore store: AttachmentStore
    ) -> Bool {
        guard (skill == .reading || skill == .listening) else { return false }
        guard let summary, !summary.partsByNumber.isEmpty else { return true }
        let requiredParts = summary.expectedParts.union(summary.partsByNumber.keys)
        guard !requiredParts.isEmpty else { return true }
        for part in requiredParts {
            guard let state = summary.partsByNumber[part], state.hasBlocks else { return true }
            if skill == .listening, state.audioLocalPath.isEmpty || isRemoteURL(state.audioLocalPath)
                || store.existingFileURL(forRelativePath: state.audioLocalPath) == nil { return true }
            for gi in state.groupImages {
                let cached = gi.localImagePaths.filter { !isRemoteURL($0) && store.existingFileURL(forRelativePath: $0) != nil }.count
                if (gi.remoteImageCount > 0 && gi.remoteImageCount > cached) || (gi.requiresVisualDiagram && cached == 0) { return true }
            }
        }
        return false
    }

    public func fetchLogsNeedingMaterialBackfill(skill: Skill? = nil) throws -> [PracticeLog] {
        if let skill, skill != .reading && skill != .listening { return [] }
        let (candidateLogs, summaryByLogId) = try performRead { conn -> ([PracticeLog], [Int64: LogMaterialBackfillSummary]) in
            try inReadTransaction(on: conn) {
                let suffix = skill != nil
                    ? "WHERE pl.skill = ? ORDER BY pl.id ASC;"
                    : """
                    WHERE pl.skill IN ('reading', 'listening')
                    ORDER BY CASE pl.skill WHEN 'reading' THEN 0 WHEN 'listening' THEN 1 ELSE 2 END ASC, pl.id ASC;
                    """
                var lastCreated = LastUTF8StringCache()
                let logs: [PracticeLog] = try conn.queryRows("\(Self.practiceLogFullSelectSQL) \(suffix)", bind: {
                    if let skill { bindText($0, index: 1, value: skill.rawValue) }
                }) { readPracticeLogRow($0, createdCache: &lastCreated) }
                guard !logs.isEmpty else { return ([], [:]) }
                return (logs, try fetchMaterialBackfillSummaryUnlocked(on: conn))
            }
        }
        let store = attachmentStore
        return candidateLogs.filter { Self.needsMaterialBackfill(skill: $0.skill, summary: summaryByLogId[$0.id], attachmentStore: store) }
    }

    @discardableResult
    public func pruneOrphanAttachments(minimumAgeSeconds: TimeInterval = 60) throws -> Int {
        var totalDeleted = 0
        for attempt in 0..<2 {
            let (epochBefore, dvBefore) = cacheLock.withLock {
                (attachmentWriteEpoch, ensureVersionProbeLocked().flatMap { try? $0.queryDataVersion() })
            }
            let referenced = try performRead { conn in
                try inReadTransaction(on: conn) { try collectReferencedAttachmentPathsUnlocked(on: conn) }
            }
            let outcome = pruneOrphanAttachmentsGuarded(
                referenced: referenced, writeEpoch: epochBefore, dataVersion: dvBefore, minimumAgeSeconds: minimumAgeSeconds
            )
            totalDeleted += outcome.deleted
            if !outcome.aborted || attempt == 1 { break }
        }
        return totalDeleted
    }

    private func pruneOrphanAttachmentsGuarded(
        referenced: Set<String>, writeEpoch: UInt64, dataVersion: Int64?, minimumAgeSeconds: TimeInterval
    ) -> (deleted: Int, aborted: Bool) {
        func hasConcurrentAttachmentWrite() -> Bool {
            cacheLock.withLock {
                if inFlightWrites > 0 || attachmentWriteEpoch != writeEpoch { return true }
                if let expectedDV = dataVersion {
                    guard let probe = ensureVersionProbeLocked(), let dv = try? probe.queryDataVersion(), dv == expectedDV else {
                        return true
                    }
                }
                return false
            }
        }
        if hasConcurrentAttachmentWrite() { return (0, true) }
        var aborted = false
        let deleted = attachmentStore.pruneOrphanAttachments(
            referencedPaths: referenced, minimumAgeSeconds: minimumAgeSeconds,
            shouldContinue: {
                if hasConcurrentAttachmentWrite() {
                    aborted = true
                    return false
                }
                return true
            }
        )
        return (deleted, aborted)
    }

    private func collectReferencedAttachmentPathsUnlocked(on conn: SQLiteConnection) throws -> Set<String> {
        var referenced = Set<String>()
        let directSQL = """
        SELECT DISTINCT audio_local_path FROM practice_materials WHERE TRIM(audio_local_path) != ''
        UNION SELECT DISTINCT image_path FROM writing_submissions WHERE TRIM(image_path) != ''
        UNION SELECT DISTINCT question_audio_local_path FROM speaking_turns WHERE TRIM(question_audio_local_path) != ''
        UNION SELECT DISTINCT user_audio_local_path FROM speaking_turns WHERE TRIM(user_audio_local_path) != ''
        UNION SELECT DISTINCT model_answer_audio_local_path FROM speaking_turns WHERE TRIM(model_answer_audio_local_path) != '';
        """
        try conn.forEachRow(directSQL) {
            if let p = DataDomainUtil.nonEmpty(columnString($0, index: 0)) { referenced.insert(p) }
        }
        let extraImgSQL = "SELECT extra_image_paths_json FROM writing_submissions WHERE TRIM(extra_image_paths_json) NOT IN ('', '[]');"
        try conn.forEachRow(extraImgSQL) {
            referenced.formUnion(WritingSubmission.decodeExtraImagePaths(from: columnString($0, index: 0)))
        }
        let groupImgSQL = "SELECT question_groups_json FROM practice_materials WHERE INSTR(question_groups_json, 'image_local_paths') > 0;"
        try conn.forEachRow(groupImgSQL) { stmt in
            for g in PracticeMaterial.decodeQuestionGroups(from: columnString(stmt, index: 0)) {
                for p in g.imageLocalPaths ?? [] { if let t = DataDomainUtil.nonEmpty(p) { referenced.insert(t) } }
            }
        }
        return referenced
    }

    // MARK: - Dynamic Plans & Tasks

    private func fetchActivePlanUnlocked(on conn: SQLiteConnection) throws -> StudyPlan? {
        let header: (id: Int64, isActive: Bool, speakingFocus: String, createdAt: String)? = try conn.queryOne(
            "SELECT id, is_active, speaking_focus_json, created_at FROM plans WHERE is_active = 1 ORDER BY id DESC LIMIT 1;"
        ) { stmt in
            let r = SQLiteRow(stmt: stmt)
            return (r.i64(0), r.bool(1), r.str(2), r.str(3))
        }
        guard let header else { return nil }
        let tasksSQL = """
            SELECT id, plan_id, sort_order, skill, title, target_path, is_done, done_at
            FROM plan_tasks WHERE plan_id = ? ORDER BY sort_order ASC, id ASC;
            """
        let tasks: [PlanTask] = try conn.queryRows(tasksSQL, bind: { bindParams($0, header.id) }) { stmt in
            let r = SQLiteRow(stmt: stmt)
            return PlanTask(
                id: r.i64(0), planId: r.i64(1), sortOrder: r.i(2), skill: r.str(3),
                title: r.str(4), targetPath: r.str(5), isDone: r.bool(6), doneAt: r.optStr(7)
            )
        }
        return StudyPlan(
            id: header.id, isActive: header.isActive, speakingFocusJson: header.speakingFocus, createdAt: header.createdAt, tasks: tasks
        )
    }

    public func togglePlanTask(taskId: Int64, isDone: Bool) throws {
        try performConditionalWrite(invalidating: [.plans, .dashboard], invalidateAttachments: true) { conn in
            let sql = isDone
                ? "UPDATE plan_tasks SET is_done = 1, done_at = datetime('now', 'localtime') WHERE id = ? AND is_done != 1;"
                : "UPDATE plan_tasks SET is_done = 0, done_at = NULL WHERE id = ? AND is_done != 0;"
            try conn.exec(sql) { bindParams($0, taskId) }
            return ((), sqlite3_changes(conn.handle) > 0)
        }
    }

    public func resolvePlanReviewTarget(_ target: PlanTaskReviewTarget) throws -> ResolvedPlanReviewTarget {
        switch target.skill {
        case .listening, .reading: return try resolveObjectivePlanReviewTarget(target)
        case .writing: return try resolveWritingPlanReviewTarget(target)
        case .speaking: return try resolveSpeakingPlanReviewTarget(target)
        }
    }

    private static func makePlanTarget(
        skill: Skill, id: Int64?, part: Int? = nil, error: String? = nil, clears: Bool = true, by: String
    ) -> ResolvedPlanReviewTarget {
        ResolvedPlanReviewTarget(
            skill: skill, recordId: id, preferredPart: part, errorFilter: error,
            clearsErrorFilter: clears, matchedBy: by, found: id != nil
        )
    }

    private typealias AnnotatedObjectiveLog = (log: PracticeLog, parentKey: String?, sectionPart: Int?)

    private static func tryWrongFirst<T>(code: String, _ find: (Bool) throws -> T?) rethrows -> T? {
        let wrongFirst = code != ListeningErrorType.guessedLucky.rawValue
        return try find(wrongFirst) ?? (wrongFirst ? try find(false) : nil)
    }

    private func resolveObjectivePlanReviewTarget(_ target: PlanTaskReviewTarget) throws -> ResolvedPlanReviewTarget {
        let logs = try fetchPracticeLogs(skill: target.skill)
        func res(
            id: Int64?, part: Int? = target.part, error: String? = target.errorCode,
            clears: Bool = target.clearsErrorFilter, by: String
        ) -> ResolvedPlanReviewTarget {
            Self.makePlanTarget(skill: target.skill, id: id, part: part, error: error, clears: clears, by: by)
        }

        if let reqId = target.logId, let m = logs.first(where: { $0.id == reqId }) {
            let parsed = PlanTaskTestNameMatcher.canonicalObjectiveIdentity(m.testName, skill: target.skill)
            return res(id: m.id, part: target.part ?? parsed.sectionPart, by: "log_id")
        }

        if let rawTest = DataDomainUtil.nonEmpty(target.testName) {
            let qId = PlanTaskTestNameMatcher.canonicalObjectiveIdentity(rawTest, skill: target.skill)
            let qPlain = PlanTaskTestNameMatcher.normalizedPlainText(rawTest)
            let effPart = target.part ?? qId.sectionPart
            let annotated: [AnnotatedObjectiveLog] = logs.map {
                let id = PlanTaskTestNameMatcher.canonicalObjectiveIdentity($0.testName, skill: target.skill)
                return ($0, id.parentKey, id.sectionPart)
            }
            let matches: [AnnotatedObjectiveLog]
            if let qParent = qId.parentKey {
                matches = annotated.filter { $0.parentKey == qParent }
            } else {
                let exact = annotated.filter { PlanTaskTestNameMatcher.normalizedPlainText($0.log.testName) == qPlain }
                matches = !exact.isEmpty
                    ? exact
                    : annotated.filter { PlanTaskTestNameMatcher.normalizedPlainText($0.log.testName).contains(qPlain) }
            }
            if !matches.isEmpty {
                let ordered = matches.sorted { l, r in
                    if (l.sectionPart == nil) != (r.sectionPart == nil) { return l.sectionPart == nil }
                    if (l.sectionPart ?? 0) != (r.sectionPart ?? 0) { return (l.sectionPart ?? 0) < (r.sectionPart ?? 0) }
                    return l.log.practicedDate != r.log.practicedDate ? l.log.practicedDate > r.log.practicedDate : l.log.id > r.log.id
                }
                if let wanted = effPart {
                    if let hit = matches.first(where: { $0.sectionPart == wanted }) ?? matches.first(where: { $0.sectionPart == nil }) {
                        return res(id: hit.log.id, part: wanted, by: "test_part")
                    }
                    if let fb = ordered.first { return res(id: fb.log.id, part: wanted, by: "test") }
                } else {
                    if let code = target.errorCode, !code.isEmpty,
                       let hit = try Self.tryWrongFirst(code: code, {
                           try firstLogContainingError(candidates: ordered, skill: target.skill, errorCode: code, onlyWrong: $0)
                       })
                    {
                        return res(id: hit.log.id, part: hit.sectionPart, by: "test_error")
                    }
                    if let chosen = ordered.first { return res(id: chosen.log.id, part: chosen.sectionPart, by: "test") }
                }
            }
            return res(id: nil, part: effPart, by: "none")
        }

        if target.logId == nil, let code = target.errorCode, !code.isEmpty {
            let matchedId = try Self.tryWrongFirst(code: code) {
                try fetchFirstLogIdMatching(skill: target.skill, onlyWrong: $0, errorCode: code)
            }
            return res(id: matchedId, by: matchedId != nil ? "error" : "none")
        }
        if !target.hasExplicitSelector, let latest = logs.first { return res(id: latest.id, error: nil, clears: true, by: "latest") }
        return res(id: nil, by: "none")
    }

    private func firstLogContainingError(
        candidates: [AnnotatedObjectiveLog], skill: Skill, errorCode: String, onlyWrong: Bool
    ) throws -> AnnotatedObjectiveLog? {
        guard !candidates.isEmpty else { return nil }
        guard let trimmedCode = DataDomainUtil.nonEmpty(errorCode) else { return candidates.first }
        let placeholders = Array(repeating: "?", count: candidates.count).joined(separator: ",")
        let sql = """
        SELECT DISTINCT qi.log_id FROM question_items qi INNER JOIN practice_logs pl ON pl.id = qi.log_id
        WHERE qi.log_id IN (\(placeholders)) AND pl.skill = ?
          \(onlyWrong ? "AND qi.is_correct = 0" : "") AND (\(Self.effectiveErrorTypeExprSQL)) = ?;
        """
        let matchingIds: Set<Int64> = try performRead { conn in
            var ids = Set<Int64>()
            try conn.forEachRow(sql, cacheable: candidates.count <= 8, bind: { stmt in
                for (offset, c) in candidates.enumerated() { sqlite3_bind_int64(stmt, Int32(offset + 1), c.log.id) }
                bindParams(stmt, startingAt: Int32(candidates.count + 1), skill.rawValue, trimmedCode)
            }) { ids.insert(sqlite3_column_int64($0, 0)) }
            return ids
        }
        return matchingIds.isEmpty ? nil : candidates.first { matchingIds.contains($0.log.id) }
    }

    private func resolveWritingPlanReviewTarget(_ target: PlanTaskReviewTarget) throws -> ResolvedPlanReviewTarget {
        let submissions = try fetchWritingSubmissions()
        let writingLogs = try fetchPracticeLogs(skill: .writing)
        func res(_ id: Int64?, by: String) -> ResolvedPlanReviewTarget { Self.makePlanTarget(skill: .writing, id: id, by: by) }

        if let reqId = target.submissionId, let m = submissions.first(where: { $0.id == reqId }) { return res(m.id, by: "submission_id") }
        if let reqLog = target.logId, let subId = writingLogs.first(where: { $0.id == reqLog })?.writingSubmissionId,
           submissions.contains(where: { $0.id == subId }) { return res(subId, by: "log_id") }

        let rawTest = DataDomainUtil.nonEmpty(target.testName)
        if rawTest != nil || target.taskType != nil {
            var linkedBySubId: [Int64: [String]] = [:]
            for log in writingLogs { if let subId = log.writingSubmissionId { linkedBySubId[subId, default: []].append(log.testName) } }
            let queryId = rawTest.map(PlanTaskTestNameMatcher.canonicalWritingIdentity)
            let effTask = target.taskType ?? queryId?.inlineTask
            let candidates = effTask.map { w in submissions.filter { $0.taskType == w } } ?? submissions
            if let rawTest, let queryId {
                let qPlain = PlanTaskTestNameMatcher.normalizedPlainText(rawTest)
                let m = candidates.first { sub in
                    ([sub.testName] + (linkedBySubId[sub.id] ?? [])).contains { name in
                        if let qKey = queryId.testKey { return PlanTaskTestNameMatcher.canonicalWritingIdentity(name).testKey == qKey }
                        if let qBook = queryId.bookKey { return PlanTaskTestNameMatcher.canonicalWritingIdentity(name).bookKey == qBook }
                        let n = PlanTaskTestNameMatcher.normalizedPlainText(name)
                        return !n.isEmpty && (n == qPlain || n.contains(qPlain))
                    }
                }
                return res(m?.id, by: m != nil ? (effTask != nil ? "test_task" : "test") : "none")
            }
            return res(candidates.first?.id, by: candidates.first != nil ? "task" : "none")
        }
        if !target.hasExplicitSelector, let first = submissions.first { return res(first.id, by: "latest") }
        return res(nil, by: "none")
    }

    private func resolveSpeakingPlanReviewTarget(_ target: PlanTaskReviewTarget) throws -> ResolvedPlanReviewTarget {
        let sessions = try fetchSpeakingSessions()
        func res(_ id: Int64?, by: String) -> ResolvedPlanReviewTarget { Self.makePlanTarget(skill: .speaking, id: id, by: by) }

        if let reqId = target.sessionId, let m = sessions.first(where: { $0.id == reqId }) { return res(m.id, by: "session_id") }
        if let reqLog = target.logId,
           let sessId = try fetchPracticeLogs(skill: .speaking).first(where: { $0.id == reqLog })?.speakingSessionId,
           sessions.contains(where: { $0.id == sessId }) { return res(sessId, by: "log_id") }
        if let rawTopic = DataDomainUtil.nonEmpty(target.topic ?? target.testName) {
            let qNorm = PlanTaskTestNameMatcher.normalizedPlainText(rawTopic)
            let m = sessions.first { PlanTaskTestNameMatcher.normalizedPlainText($0.topicTitle) == qNorm }
                ?? sessions.first { PlanTaskTestNameMatcher.normalizedPlainText($0.topicTitle).contains(qNorm) }
            return res(m?.id, by: m != nil ? "topic" : "none")
        }
        return !target.hasExplicitSelector ? res(sessions.first?.id, by: sessions.first != nil ? "latest" : "none") : res(nil, by: "none")
    }

    // MARK: - Writing Submissions

    private static let writingSubmissionSelectColumnsSQL = """
    id, task_type, test_name, prompt_text, image_path, essay_text, word_count, duration_sec, status,
    band_overall, tr_score, cc_score, lr_score, gra_score, feedback_md, created_at, graded_at,
    capture_fingerprint, source_url, extra_image_paths_json, review_json
    """

    public func fetchWritingSubmissions() throws -> [WritingSubmission] {
        try cachedRead(
            domains: CacheDomain.writingReadDomains,
            lookup: { $0.writingSubmissions }, store: { $0.writingSubmissions = $1 },
            load: { conn in
                try inReadTransaction(on: conn) {
                    var bySubId: [Int64: String] = [:]
                    var byFP: [String: String] = [:]
                    let hintSQL = """
                    SELECT writing_submission_id, capture_fingerprint, test_name
                    FROM practice_logs WHERE skill = 'writing' AND TRIM(test_name) != '' ORDER BY id DESC;
                    """
                    try conn.forEachRow(hintSQL) { stmt in
                        let r = SQLiteRow(stmt: stmt)
                        guard let name = DataDomainUtil.nonEmpty(r.str(2)) else { return }
                        if let subId = r.optI64(0), bySubId[subId] == nil { bySubId[subId] = name }
                        if let fp = DataDomainUtil.nonEmpty(r.str(1)), byFP[fp] == nil { byFP[fp] = name }
                    }
                    let sql = "SELECT \(Self.writingSubmissionSelectColumnsSQL) FROM writing_submissions ORDER BY created_at DESC, id DESC;"
                    return try conn.queryRows(sql) { stmt in
                        let fp = columnString(stmt, index: 17).trimmed
                        let title = bySubId[sqlite3_column_int64(stmt, 0)] ?? (!fp.isEmpty ? byFP[fp] : nil)
                        return readWritingSubmissionRow(stmt, linkedLogTestName: title)
                    }
                }
            }
        )
    }

    public func fetchWritingSubmission(id: Int64) throws -> WritingSubmission? {
        try cachedOptionalRead(
            domains: CacheDomain.writingReadDomains,
            lookup: { $0.writingSubmissionById[id] },
            store: { ReadCache.insertBounded($1, forKey: id, into: &$0.writingSubmissionById) },
            load: { conn in
                let sql = """
                SELECT \(Self.writingSubmissionSelectColumnsSQL),
                       (SELECT pl.test_name FROM practice_logs pl
                        WHERE pl.skill = 'writing' AND TRIM(pl.test_name) != ''
                          AND (pl.writing_submission_id = writing_submissions.id
                               OR (TRIM(writing_submissions.capture_fingerprint) != ''
                                   AND pl.capture_fingerprint = TRIM(writing_submissions.capture_fingerprint)))
                        ORDER BY CASE WHEN pl.writing_submission_id = writing_submissions.id THEN 0 ELSE 1 END ASC,
                                 pl.id DESC LIMIT 1)
                FROM writing_submissions WHERE id = ? LIMIT 1;
                """
                return try conn.queryOne(sql, bind: { bindParams($0, id) }) { stmt in
                    readWritingSubmissionRow(stmt, linkedLogTestName: DataDomainUtil.nonEmpty(SQLiteRow(stmt: stmt).optStr(21)))
                }
            }
        )
    }

    private static let writingClipsBySourceSQL =
        "SELECT source_test, selected_text, created_at, id FROM study_clips WHERE skill = 'writing' AND source_test != '';"

    private func fetchWritingClipsBySourceUnlocked(on conn: SQLiteConnection) throws -> [WritingClipSourceBucket] {
        var buckets: [WritingClipSourceBucket] = []
        var sourcePool = FastSourceTestPool()
        var bucketIdxBySourceId: [Int] = [-1]
        var lastCreated = LastUTF8StringCache()

        try conn.forEachRow(Self.writingClipsBySourceSQL) { stmt in
            let (rawSource, sourceId, isNew) = sourcePool.intern(stmt, index: 0)
            if isNew {
                if sourcePool.trimmedValue(forId: sourceId).isEmpty {
                    bucketIdxBySourceId.append(-1)
                    return
                }
                bucketIdxBySourceId.append(buckets.count)
                buckets.append((rawSource, []))
            }
            let idx = bucketIdxBySourceId[sourceId]
            guard idx >= 0 else { return }
            buckets[idx].entries.append((
                columnString(stmt, index: 1), lastCreated.columnString(stmt, index: 2), sqlite3_column_int64(stmt, 3)
            ))
        }
        return buckets
    }

    public func fetchWritingClippedTexts(for submission: WritingSubmission) throws -> [String] {
        let key = WritingClipMatchCacheKey(
            taskType: submission.taskType, testName: submission.testName,
            rawStoredTestName: submission.rawStoredTestName, promptText: submission.promptText
        )
        let state = inspectCache(domains: .studyClips) { cache, _ in
            (cache.writingClippedTexts[key], cache.writingClipsBySource)
        }
        if let hit = state.value?.0 { return hit }
        let cachedBuckets = state.value?.1
        let buckets = try cachedBuckets ?? performRead(fetchWritingClipsBySourceUnlocked(on:))

        let matcher = ReviewRecordHierarchy.WritingSubmissionClipMatcher(submission: submission)
        var matched: [WritingClipLightEntry] = []
        for b in buckets where matcher.matches(clipSourceTest: b.sourceTest) { matched.append(contentsOf: b.entries) }
        if matched.count > 1 { matched.sort { $0.createdAt != $1.createdAt ? $0.createdAt > $1.createdAt : $0.id > $1.id } }

        var seen = Set<String>()
        seen.reserveCapacity(matched.count)
        let texts = matched.compactMap { seen.insert($0.selectedText).inserted ? $0.selectedText : nil }
        if state.canCache {
            commitCache(domains: .studyClips, readEpochs: state.epochs) { cache in
                if cachedBuckets == nil { cache.writingClipsBySource = buckets }
                ReadCache.insertBounded(texts, forKey: key, into: &cache.writingClippedTexts)
            }
        }
        return texts
    }

    public func updateWritingReviewJSON(id: Int64, reviewJSON: String) throws {
        let normalized = DataDomainUtil.nonEmpty(reviewJSON) ?? "{}"
        guard let data = normalized.data(using: .utf8), (try? JSONSerialization.jsonObject(with: data)) is [String: Any] else {
            throw DatabaseError.invalidData("review_json must be a valid JSON object.")
        }
        try performConditionalWrite(invalidating: .writing) { conn in
            let didUpdate = try inTransaction(on: conn) { () -> Bool in
                guard let existing = try conn.queryOne(
                    "SELECT review_json FROM writing_submissions WHERE id = ? LIMIT 1;",
                    bind: { bindParams($0, id) }, map: { columnString($0, index: 0) }
                ) else { throw DatabaseError.invalidData("Writing submission \(id) not found.") }
                guard existing != normalized else { return false }
                try conn.exec("UPDATE writing_submissions SET review_json = ? WHERE id = ?;") { bindParams($0, normalized, id) }
                return true
            }
            return ((), didUpdate)
        }
    }

    private func readWritingSubmissionRow(_ stmt: OpaquePointer, linkedLogTestName: String? = nil) -> WritingSubmission {
        let r = SQLiteRow(stmt: stmt)
        let taskType = WritingTaskType(rawValue: r.str(1)) ?? .task2
        let rawTestName = r.str(2)
        let resolvedName = (linkedLogTestName != nil && linkedLogTestName != rawTestName)
            ? ReviewRecordHierarchy.reconcileWritingTestName(
                submissionTestName: rawTestName, linkedLogTestName: linkedLogTestName, taskType: taskType
            ) : rawTestName
        let reviewJSON = r.str(20)
        return WritingSubmission(
            id: r.i64(0), taskType: taskType, testName: resolvedName, rawStoredTestName: rawTestName,
            promptText: r.str(3), imagePath: r.str(4), essayText: r.str(5), wordCount: r.i(6), durationSec: r.i(7),
            status: WritingStatus(rawValue: r.str(8)) ?? .submitted,
            bandOverall: r.optDbl(9), trScore: r.optDbl(10), ccScore: r.optDbl(11), lrScore: r.optDbl(12), graScore: r.optDbl(13),
            feedbackMd: r.str(14), createdAt: r.str(15), gradedAt: r.optStr(16),
            captureFingerprint: r.str(17), sourceUrl: r.str(18),
            extraImagePaths: WritingSubmission.decodeExtraImagePaths(from: r.str(19)),
            reviewJSON: (reviewJSON == "{}" || reviewJSON.trimmed.isEmpty) ? "{}" : reviewJSON
        )
    }

    // MARK: - Speaking Sessions & Turns (v7.0 Capture & Review Write-Back)

    private static let speakingSessionSelectColumnsSQL = """
    id, practiced_date, topic_title, part_scope, duration_min, status,
    band_overall, fc_score, lr_score, gra_score, p_score, summary_md, review_json,
    source_site, capture_fingerprint, source_url, graded_at, created_at, updated_at
    """

    private static let speakingTurnSelectColumnsSQL = """
    id, session_id, part, turn_order, source_question_key, examiner_question,
    question_audio_url, question_audio_local_path, question_audio_duration_sec,
    user_audio_url, user_audio_local_path, user_audio_duration_sec, user_transcript, turn_feedback,
    analysis_json, model_answer_text, model_answer_audio_local_path, model_answer_audio_duration_sec,
    recorded_at, created_at, updated_at
    """

    public func fetchSpeakingSessions() throws -> [SpeakingSession] {
        try cachedRead(
            domains: .speaking, lookup: { $0.speakingSessions }, store: { $0.speakingSessions = $1 },
            load: {
                try $0.queryRows(
                    "SELECT \(Self.speakingSessionSelectColumnsSQL) FROM speaking_sessions ORDER BY practiced_date DESC, id DESC;",
                    map: readSpeakingSessionRow
                )
            }
        )
    }

    public func fetchSpeakingSession(id: Int64) throws -> SpeakingSession? {
        try cachedOptionalRead(
            domains: .speaking, lookup: { $0.speakingSessionById[id] },
            store: { ReadCache.insertBounded($1, forKey: id, into: &$0.speakingSessionById) },
            load: { try fetchSpeakingSessionUnlocked(id: id, on: $0) }
        )
    }

    private func fetchSpeakingSessionUnlocked(id: Int64, on conn: SQLiteConnection) throws -> SpeakingSession? {
        try conn.queryOne(
            "SELECT \(Self.speakingSessionSelectColumnsSQL) FROM speaking_sessions WHERE id = ? LIMIT 1;",
            bind: { bindParams($0, id) }, map: readSpeakingSessionRow
        )
    }

    public func fetchSpeakingTurns(sessionId: Int64) throws -> [SpeakingTurn] {
        try cachedRead(
            domains: .speaking, lookup: { $0.speakingTurns[sessionId] },
            store: { ReadCache.insertBounded($1, forKey: sessionId, into: &$0.speakingTurns) },
            load: { try fetchSpeakingTurnsUnlocked(sessionId: sessionId, on: $0) }
        )
    }

    private func fetchSpeakingTurnsUnlocked(sessionId: Int64, on conn: SQLiteConnection) throws -> [SpeakingTurn] {
        let sql = """
            SELECT \(Self.speakingTurnSelectColumnsSQL) FROM speaking_turns
            WHERE session_id = ? ORDER BY part ASC, turn_order ASC, id ASC;
            """
        return try conn.queryRows(sql, bind: { bindParams($0, sessionId) }, map: readSpeakingTurnRow)
    }

    public func fetchSpeakingSessionBundle(id: Int64) throws -> (session: SpeakingSession, turns: [SpeakingTurn])? {
        try performRead { conn in
            try inReadTransaction(on: conn) {
                guard let session = try fetchSpeakingSessionUnlocked(id: id, on: conn) else { return nil }
                return (session, try fetchSpeakingTurnsUnlocked(sessionId: id, on: conn))
            }
        }
    }

    private static func preferNonEmpty(_ incoming: String?, fallback: String) -> String {
        DataDomainUtil.nonEmpty(incoming) ?? fallback
    }

    private static func matchExistingSpeakingTurn(
        in turns: [SpeakingTurn], byKey: [String: SpeakingTurn], key: String, part: Int?, order: Int?, question: String? = nil
    ) -> SpeakingTurn? {
        func canFallback(_ c: SpeakingTurn) -> Bool {
            let ck = c.sourceQuestionKey.trimmed
            return key.isEmpty || ck.isEmpty || ck == key
        }
        if !key.isEmpty, let hit = byKey[key] { return hit }
        if let part, let order, let hit = turns.first(where: { $0.part == part && $0.turnOrder == order && canFallback($0) }) { return hit }
        if let part, let question, !question.isEmpty {
            let normQ = normalizeSpeakingQuestionMatchText(question)
            return turns.first { $0.part == part && normalizeSpeakingQuestionMatchText($0.examinerQuestion) == normQ && canFallback($0) }
        }
        return nil
    }

    private static func indexSpeakingTurnsByKey(_ turns: [SpeakingTurn]) -> [String: SpeakingTurn] {
        var map: [String: SpeakingTurn] = [:]
        for turn in turns { if let key = DataDomainUtil.nonEmpty(turn.sourceQuestionKey), map[key] == nil { map[key] = turn } }
        return map
    }

    private static let upsertSpeakingTurnSQL = """
    INSERT INTO speaking_turns (
        id, session_id, part, turn_order, source_question_key, examiner_question,
        question_audio_url, question_audio_local_path, question_audio_duration_sec,
        user_audio_url, user_audio_local_path, user_audio_duration_sec,
        user_transcript, turn_feedback, analysis_json,
        model_answer_text, model_answer_audio_local_path, model_answer_audio_duration_sec, recorded_at, updated_at
    ) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, datetime('now', 'localtime'))
    ON CONFLICT(id) DO UPDATE SET
        source_question_key = excluded.source_question_key, examiner_question = excluded.examiner_question,
        question_audio_url = excluded.question_audio_url,
        question_audio_local_path = excluded.question_audio_local_path,
        question_audio_duration_sec = excluded.question_audio_duration_sec,
        user_audio_url = excluded.user_audio_url, user_audio_local_path = excluded.user_audio_local_path,
        user_audio_duration_sec = excluded.user_audio_duration_sec,
        user_transcript = excluded.user_transcript, turn_feedback = excluded.turn_feedback,
        analysis_json = excluded.analysis_json, model_answer_text = excluded.model_answer_text,
        model_answer_audio_local_path = excluded.model_answer_audio_local_path,
        model_answer_audio_duration_sec = excluded.model_answer_audio_duration_sec,
        recorded_at = excluded.recorded_at, updated_at = excluded.updated_at;
    """

    @discardableResult
    public func updateSpeakingReview(sessionId: Int64, update: SpeakingSessionReviewUpdate) throws -> SpeakingReviewUpdateResult {
        let resolvedReviewJSON = try update.resolvedReviewJSON()
        let resolvedTurnAnalyses = try update.turns.map { try $0.resolvedAnalysisJSON() }
        let bands = try [update.bandOverall, update.fcScore, update.lrScore, update.graScore, update.pScore].map { v -> Double? in
            guard let v else { return nil }
            guard v.isFinite, (0.0...9.0).contains(v) else {
                throw DatabaseError.invalidData("Speaking band score \(v) is out of range 0.0...9.0.")
            }
            return v
        }

        return try performWrite(invalidating: [.speaking, .objectiveLogs, .dashboard], invalidateAttachments: true) { conn in
            try inTransaction(on: conn) {
                guard let exSess = try fetchSpeakingSessionUnlocked(id: sessionId, on: conn) else {
                    throw DatabaseError.invalidData("Speaking session \(sessionId) not found.")
                }
                let exTurns = try fetchSpeakingTurnsUnlocked(sessionId: sessionId, on: conn)
                let finalTopic = Self.preferNonEmpty(update.topicTitle, fallback: exSess.topicTitle)
                let finalScope = Self.preferNonEmpty(update.partScope, fallback: exSess.partScope)
                let finalDate = Self.preferNonEmpty(update.practicedDate, fallback: exSess.practicedDate)
                let finalDur = max(0, update.durationMin ?? exSess.durationMin)
                let exBands = [exSess.bandOverall, exSess.fcScore, exSess.lrScore, exSess.graScore, exSess.pScore]
                let fb = zip(bands, exBands).map { $0 ?? $1 }
                let finalStatus = update.status ?? ((bands[0] != nil && bands[1...4].contains { $0 != nil }) ? .graded : exSess.status)
                let gradedClause = (finalStatus == .graded && DataDomainUtil.nonEmpty(exSess.gradedAt) == nil)
                    ? "graded_at = datetime('now', 'localtime'), " : ""

                let updateSessSQL = """
                UPDATE speaking_sessions SET practiced_date = ?, topic_title = ?, part_scope = ?, duration_min = ?, status = ?,
                    band_overall = ?, fc_score = ?, lr_score = ?, gra_score = ?, p_score = ?, summary_md = ?, review_json = ?,
                    \(gradedClause)updated_at = datetime('now', 'localtime') WHERE id = ?;
                """
                try conn.exec(updateSessSQL) {
                    bindParams(
                        $0, finalDate, finalTopic, finalScope, finalDur, finalStatus.rawValue,
                        fb[0], fb[1], fb[2], fb[3], fb[4], update.summaryMd ?? exSess.summaryMd,
                        resolvedReviewJSON ?? exSess.reviewJSON, sessionId
                    )
                }

                let turnsById = Dictionary(uniqueKeysWithValues: exTurns.map { ($0.id, $0) })
                let turnsByKey = Self.indexSpeakingTurnsByKey(exTurns)
                try conn.execBatch(Self.upsertSpeakingTurnSQL, items: update.turns.enumerated()) { stmt, pair in
                    let idx = pair.offset
                    let tu = pair.element
                    let keyTrim = (tu.sourceQuestionKey ?? "").trimmed
                    let ex: SpeakingTurn?
                    if let tid = tu.turnId {
                        guard let found = turnsById[tid] else {
                            throw DatabaseError.invalidData("Speaking turn_id \(tid) does not exist in session \(sessionId).")
                        }
                        ex = found
                    } else {
                        ex = Self.matchExistingSpeakingTurn(
                            in: exTurns, byKey: turnsByKey, key: keyTrim, part: tu.part, order: tu.turnOrder
                        )
                    }
                    guard let question = ex.map({ Self.preferNonEmpty(tu.examinerQuestion, fallback: $0.examinerQuestion) })
                        ?? DataDomainUtil.nonEmpty(tu.examinerQuestion) else {
                        throw DatabaseError.invalidData(
                            "Speaking turn update #\(idx) did not match an existing turn and lacks examiner_question."
                        )
                    }
                    bindParams(
                        stmt, ex?.id, sessionId, ex?.part ?? min(3, max(1, tu.part ?? 1)),
                        ex?.turnOrder ?? max(1, tu.turnOrder ?? (exTurns.count + idx + 1)),
                        !keyTrim.isEmpty ? keyTrim : (ex?.sourceQuestionKey ?? ""), question,
                        Self.preferNonEmpty(tu.questionAudioUrl, fallback: ex?.questionAudioUrl ?? ""),
                        Self.preferNonEmpty(tu.questionAudioLocalPath, fallback: ex?.questionAudioLocalPath ?? ""),
                        tu.questionAudioDurationSec ?? ex?.questionAudioDurationSec
                    )
                    bindParams(
                        stmt, startingAt: 10,
                        Self.preferNonEmpty(tu.userAudioUrl, fallback: ex?.userAudioUrl ?? ""),
                        Self.preferNonEmpty(tu.userAudioLocalPath, fallback: ex?.userAudioLocalPath ?? ""),
                        tu.userAudioDurationSec ?? ex?.userAudioDurationSec,
                        tu.userTranscript ?? ex?.userTranscript ?? "", tu.turnFeedback ?? ex?.turnFeedback ?? "",
                        resolvedTurnAnalyses[idx] ?? ex?.analysisJSON ?? "{}", tu.modelAnswerText ?? ex?.modelAnswerText ?? "",
                        Self.preferNonEmpty(tu.modelAnswerAudioLocalPath, fallback: ex?.modelAnswerAudioLocalPath ?? ""),
                        tu.modelAnswerAudioDurationSec ?? ex?.modelAnswerAudioDurationSec, ex?.recordedAt
                    )
                }

                var linkedLogId: Int64?
                if update.syncPracticeLog, finalStatus == .graded, let band = fb[0] {
                    let criteria = [("FC", fb[1]), ("LR", fb[2]), ("GRA", fb[3]), ("P", fb[4])]
                        .reduce(into: [String: Double]()) { if let v = $1.1 { $0[$1.0] = v } }
                    let criteriaJSON = criteria.isEmpty ? "{}" : LenientJSON.encodeJSON(criteria, fallback: "{}")
                    let exLogId = try conn.queryOne(
                        "SELECT id FROM practice_logs WHERE speaking_session_id = ? ORDER BY id ASC LIMIT 1;",
                        bind: { bindParams($0, sessionId) }, map: { sqlite3_column_int64($0, 0) }
                    )
                    let upsertLogSQL = """
                    INSERT INTO practice_logs (id, practiced_date, skill, source_site, test_name, duration_min, band_score,
                        criteria_json, speaking_session_id, capture_fingerprint, source_url)
                    VALUES (?, ?, 'speaking', ?, ?, ?, ?, ?, ?, ?, ?)
                    ON CONFLICT(id) DO UPDATE SET practiced_date = excluded.practiced_date, test_name = excluded.test_name,
                        duration_min = excluded.duration_min, band_score = excluded.band_score, criteria_json = excluded.criteria_json;
                    """
                    try conn.exec(upsertLogSQL) {
                        bindParams(
                            $0, exLogId, finalDate, exSess.sourceSite.isEmpty ? "agy_voice" : exSess.sourceSite, finalTopic,
                            finalDur > 0 ? finalDur : nil, band, criteriaJSON, sessionId, exSess.captureFingerprint, exSess.sourceUrl
                        )
                    }
                    linkedLogId = exLogId ?? sqlite3_last_insert_rowid(conn.handle)
                }

                guard let refreshed = try fetchSpeakingSessionUnlocked(id: sessionId, on: conn) else {
                    throw DatabaseError.invalidData("Speaking session \(sessionId) vanished after update.")
                }
                return SpeakingReviewUpdateResult(
                    session: refreshed, turns: try fetchSpeakingTurnsUnlocked(sessionId: sessionId, on: conn),
                    linkedLogId: linkedLogId, turnsUpdated: update.turns.count
                )
            }
        }
    }

    private func readSpeakingSessionRow(_ stmt: OpaquePointer) -> SpeakingSession {
        let r = SQLiteRow(stmt: stmt)
        let statusRaw = r.str(5).trimmed.lowercased()
        let status: SpeakingStatus = (statusRaw == "recorded" || statusRaw == "pending" || statusRaw == "submitted") ? .recorded : .graded
        let rawReview = r.str(12)
        let created = r.str(17)
        let updRaw = r.str(18)
        return SpeakingSession(
            id: r.i64(0), practicedDate: r.str(1), topicTitle: r.str(2), partScope: r.str(3),
            durationMin: r.i(4), status: status,
            bandOverall: r.optDbl(6), fcScore: r.optDbl(7), lrScore: r.optDbl(8), graScore: r.optDbl(9), pScore: r.optDbl(10),
            summaryMd: r.str(11), reviewJSON: rawReview.trimmed.isEmpty ? "{}" : rawReview,
            sourceSite: r.str(13), captureFingerprint: r.str(14), sourceUrl: r.str(15),
            gradedAt: r.optStr(16), createdAt: created, updatedAt: updRaw.trimmed.isEmpty ? created : updRaw
        )
    }

    private func readSpeakingTurnRow(_ stmt: OpaquePointer) -> SpeakingTurn {
        let r = SQLiteRow(stmt: stmt)
        let rawAnalysis = r.str(14)
        let created = r.str(19)
        let updRaw = r.str(20)
        return SpeakingTurn(
            id: r.i64(0), sessionId: r.i64(1), part: r.i(2), turnOrder: r.i(3),
            sourceQuestionKey: r.str(4), examinerQuestion: r.str(5),
            questionAudioUrl: r.str(6), questionAudioLocalPath: r.str(7), questionAudioDurationSec: r.optDbl(8),
            userAudioUrl: r.str(9), userAudioLocalPath: r.str(10), userAudioDurationSec: r.optDbl(11),
            userTranscript: r.str(12), turnFeedback: r.str(13), analysisJSON: rawAnalysis.trimmed.isEmpty ? "{}" : rawAnalysis,
            modelAnswerText: r.str(15), modelAnswerAudioLocalPath: r.str(16), modelAnswerAudioDurationSec: r.optDbl(17),
            recordedAt: r.optStr(18), createdAt: created, updatedAt: updRaw.trimmed.isEmpty ? created : updRaw
        )
    }

    // MARK: - Raw Captures

    public func fetchRawCaptures() throws -> [RawCapture] {
        try performRead { conn in
            let sql = """
                SELECT id, source_url, page_title, skill_hint, payload_json, status, linked_log_id, created_at
                FROM raw_captures ORDER BY created_at DESC, id DESC;
                """
            return try conn.queryRows(sql) { stmt in
                let r = SQLiteRow(stmt: stmt)
                return RawCapture(
                    id: r.i64(0), sourceUrl: r.str(1), pageTitle: r.str(2), skillHint: r.str(3),
                    payloadJson: r.str(4), status: RawCaptureStatus(rawValue: r.str(5)) ?? .pending,
                    linkedLogId: r.optI64(6), createdAt: r.str(7)
                )
            }
        }
    }

    public func countPendingRawCaptures() throws -> Int {
        try cachedRead(
            domains: .rawCaptures, lookup: { $0.pendingRawCaptureCount },
            store: { $0.pendingRawCaptureCount = $1 }, load: countPendingRawCapturesUnlocked(on:)
        )
    }

    private func countPendingRawCapturesUnlocked(on conn: SQLiteConnection) throws -> Int {
        Int(try querySingleInt64("SELECT COUNT(*) FROM raw_captures WHERE status = 'pending';", on: conn) ?? 0)
    }

    // MARK: - Study Clips CRUD (Unified Context Clips)

    private static let studyClipColumnsSQL = """
    id, selected_text, context_sentence, highlight_start, highlight_end, note, meaning, skill, source_test,
    source_url, is_mastered, mastered_at, recall_streak, last_recalled_at, created_at, updated_at, priority
    """
    private static let studyClipReturningClause = "RETURNING \(studyClipColumnsSQL)"

    public func fetchStudyClip(id: Int64) throws -> StudyClip? {
        try cachedOptionalRead(
            domains: .studyClips, lookup: { $0.studyClipById[id] },
            store: { ReadCache.insertBounded($1, forKey: id, into: &$0.studyClipById) },
            load: { try fetchOptionalStudyClipByIdUnlocked(id, on: $0) }
        )
    }

    private static func sqliteLowerTrim(_ text: String) -> String {
        guard !text.isEmpty else { return "" }
        var copy = text
        return copy.withUTF8 { buf in
            var s = 0
            var e = buf.count
            while s < e && buf[s] == 0x20 { s += 1 }
            while e > s && buf[e - 1] == 0x20 { e -= 1 }
            guard e > s else { return "" }
            let hasUpper = (s..<e).contains { buf[$0] >= 0x41 && buf[$0] <= 0x5A }
            if !hasUpper {
                return (s == 0 && e == buf.count) ? text : String(decoding: UnsafeBufferPointer(rebasing: buf[s..<e]), as: UTF8.self)
            }
            var out = [UInt8](repeating: 0, count: e - s)
            for i in 0..<(e - s) { out[i] = DataDomainUtil.lowerASCII(buf[s + i]) }
            return String(decoding: out, as: UTF8.self)
        }
    }

    private func invalidateStudyClipDedupCacheUnlocked() {
        studyClipDedupCache = nil
        studyClipDedupById.removeAll(keepingCapacity: true)
        studyClipDedupHasDuplicates = false
        studyClipDedupBuiltWriterDV = nil
    }

    private static let studyClipDedupBuildSQL = "SELECT id, selected_text, context_sentence FROM study_clips ORDER BY id ASC;"

    private func recordStudyClipDedupEntryUnlocked(id: Int64, selected: String, context: String) {
        let key = StudyClipDedupKey(selected: Self.sqliteLowerTrim(selected), context: Self.sqliteLowerTrim(context))
        if studyClipDedupCache?[key] == nil {
            studyClipDedupCache?[key] = id
            studyClipDedupById[id] = key
        } else {
            studyClipDedupHasDuplicates = true
        }
    }

    private func ensureStudyClipDedupCacheUnlocked(on conn: SQLiteConnection) throws -> Bool {
        let resetEpoch = cacheLock.withLock { studyClipDedupResetEpoch }
        let writerDV: Int64? = isInMemoryDatabase ? nil : (try? conn.queryDataVersion())
        if studyClipDedupCache != nil {
            if resetEpoch == studyClipDedupBuiltResetEpoch
                && (isInMemoryDatabase || (writerDV != nil && writerDV == studyClipDedupBuiltWriterDV)) { return true }
            invalidateStudyClipDedupCacheUnlocked()
        }
        guard isInMemoryDatabase || writerDV != nil else {
            invalidateStudyClipDedupCacheUnlocked()
            return false
        }
        studyClipDedupCache = [:]
        studyClipDedupById = [:]
        studyClipDedupHasDuplicates = false
        var count = 0
        enum DedupCapHit: Error { case exceeded }
        do {
            try conn.forEachRow(Self.studyClipDedupBuildSQL) { stmt in
                count += 1
                if count > Self.maxStudyClipDedupEntries { throw DedupCapHit.exceeded }
                recordStudyClipDedupEntryUnlocked(
                    id: sqlite3_column_int64(stmt, 0),
                    selected: columnString(stmt, index: 1), context: columnString(stmt, index: 2)
                )
            }
        } catch DedupCapHit.exceeded {
            invalidateStudyClipDedupCacheUnlocked()
            return false
        }
        studyClipDedupBuiltWriterDV = writerDV
        studyClipDedupBuiltResetEpoch = resetEpoch
        return true
    }

    public func upsertStudyClip(_ draft: SelectionClipDraft) throws -> ClipUpsertResult {
        try upsertStudyClip(
            selectedText: draft.selectedText, contextSentence: draft.contextSentence,
            highlightStart: draft.highlightStart, highlightEnd: draft.highlightEnd,
            note: draft.note, meaning: draft.meaning,
            skill: draft.skill, sourceTest: draft.sourceTest, sourceURL: draft.sourceURL
        )
    }

    public func upsertStudyClip(
        selectedText: String, contextSentence: String, highlightStart: Int = 0, highlightEnd: Int = 0,
        note: String = "", meaning: String = "", priority: StudyClipPriority? = nil,
        skill: Skill = .reading, sourceTest: String = "", sourceURL: String = ""
    ) throws -> ClipUpsertResult {
        let rawSelected = selectedText.trimmed
        let cleanContext = contextSentence.trimmed
        guard !rawSelected.isEmpty, !cleanContext.isEmpty else {
            throw DatabaseError.invalidData("Both selected_text and context_sentence are required.")
        }
        let resolved = StudyClip.resolveDisplaySelection(
            selectedText: rawSelected, contextSentence: cleanContext, start: highlightStart, end: highlightEnd
        )
        let cleanSelected = resolved.selectedText.isEmpty ? rawSelected : resolved.selectedText
        let cleanNote = note.trimmed
        let cleanMeaning = meaning.trimmed
        let normSelected = cleanSelected.lowercased()
        let normContext = cleanContext.lowercased()

        return try performWrite(invalidating: .studyClips) { conn in
            let result: ClipUpsertResult = try inTransaction(on: conn) {
                let existingId: Int64?
                if try ensureStudyClipDedupCacheUnlocked(on: conn), let cache = studyClipDedupCache {
                    existingId = cache[StudyClipDedupKey(selected: normSelected, context: normContext)]
                } else {
                    let sql = """
                    SELECT id FROM study_clips WHERE LOWER(TRIM(selected_text)) = ? AND LOWER(TRIM(context_sentence)) = ?
                    ORDER BY id ASC LIMIT 1;
                    """
                    existingId = try conn.queryOne(sql, bind: { bindParams($0, normSelected, normContext) }) { sqlite3_column_int64($0, 0) }
                }
                if let existingId {
                    let clip = try updateStudyClipFieldsUnlocked(
                        id: existingId, note: cleanNote.isEmpty ? nil : cleanNote,
                        meaning: cleanMeaning.isEmpty ? nil : cleanMeaning, priority: priority, on: conn
                    )
                    return ClipUpsertResult(id: existingId, inserted: false, clip: clip)
                }
                let insertSQL = """
                INSERT INTO study_clips (
                    selected_text, context_sentence, highlight_start, highlight_end,
                    note, meaning, priority, skill, source_test, source_url
                ) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?) \(Self.studyClipReturningClause);
                """
                let clip = try execReturningStudyClip(insertSQL, notFoundId: nil, on: conn) {
                    bindParams(
                        $0, cleanSelected, cleanContext, resolved.highlightStart, resolved.highlightEnd,
                        cleanNote, cleanMeaning, (priority ?? .unrated).rawValue, skill.rawValue, sourceTest.trimmed, sourceURL.trimmed
                    )
                }
                return ClipUpsertResult(id: clip.id, inserted: true, clip: clip)
            }
            if result.inserted, let count = studyClipDedupCache?.count {
                if count >= Self.maxStudyClipDedupEntries { invalidateStudyClipDedupCacheUnlocked() }
                else { recordStudyClipDedupEntryUnlocked(id: result.id, selected: cleanSelected, context: cleanContext) }
            }
            return result
        }
    }

    private static let studyClipsMinMaxIdSQL = "SELECT MIN(id), MAX(id) FROM study_clips;"

    private static func masteredClauses(for mastered: ClipMasteredFilter) -> [String] {
        switch mastered {
        case .unmastered: return ["is_mastered = 0"]
        case .mastered: return ["is_mastered = 1"]
        case .all: return []
        }
    }

    private func fetchStudyClipsCoreUnlocked(
        baseClauses: [String], baseParams: [String], extraClauses: [String], extraParams: [String],
        includeLegacyGroups: Bool, priorityFilter: ClipPriorityFilter, sortOrder: ClipSortOrder, on conn: SQLiteConnection
    ) throws -> ClipListResult {
        let testGroups = includeLegacyGroups
            ? try fetchLegacyTestGroupsUnlocked(baseClauses: baseClauses, baseParams: baseParams, on: conn) : []
        if extraClauses.isEmpty {
            let fused = try fetchStudyClipsFusedUnlocked(
                clauses: baseClauses, params: baseParams, priorityFilter: priorityFilter, sortOrder: sortOrder, on: conn
            )
            return includeLegacyGroups
                ? ClipListResult(
                    clips: fused.clips, totalCount: fused.totalCount,
                    testGroups: testGroups, skillSourceGroups: fused.skillSourceGroups
                ) : fused
        }
        let (skillSourceGroups, totalCount) = try fetchSkillSourceGroupsAndTotalUnlocked(
            baseClauses: baseClauses, baseParams: baseParams, on: conn
        )
        var clipClauses = baseClauses + extraClauses
        if let p = priorityFilter.priorityValue { clipClauses.append("priority = \(p.rawValue)") }
        let clips = try fetchStudyClipsFusedUnlocked(
            clauses: clipClauses, params: baseParams + extraParams, computeSkillSourceGroups: false,
            priorityFilter: .all, sortOrder: priorityFilter == .all ? sortOrder : .recentFirst, on: conn
        ).clips
        return ClipListResult(clips: clips, totalCount: totalCount, testGroups: testGroups, skillSourceGroups: skillSourceGroups)
    }

    public func fetchStudyClips(
        mastered: ClipMasteredFilter = .unmastered, filter: ClipNavigationFilter,
        priorityFilter: ClipPriorityFilter = .all, sortOrder: ClipSortOrder = .recentFirst
    ) throws -> ClipListResult {
        let cacheKey = StudyClipsNavKey(mastered: mastered, filter: filter, priorityFilter: priorityFilter, sortOrder: sortOrder)
        switch checkCache(domains: .studyClips, { $0.studyClipsNav[cacheKey] }) {
        case .hit(let cached): return cached
        case .miss(let readEpochs, let canCache):
            let storeResult: (inout ReadCache, ClipListResult) -> Void = { cache, value in
                ReadCache.insertBounded(value, forKey: cacheKey, into: &cache.studyClipsNav, limit: ReadCache.maxHeavyClipEntries)
                if mastered == .all && priorityFilter == .all {
                    if filter == .all { self.lastAllStudyClipCountHint = max(256, value.clips.count) }
                    ReadCache.insertBounded(
                        value.clips, forKey: filter, into: &cache.clipsForConsolidation, limit: ReadCache.maxHeavyClipEntries
                    )
                    ReadCache.insertBounded(value.clips.count, forKey: filter, into: &cache.clipCounts)
                }
            }
            if mastered == .all && filter == .all && canCache && !isInMemoryDatabase,
               let parallel = try fetchAllStudyClipsParallelIfEligible(
                   priorityFilter: priorityFilter, sortOrder: sortOrder, readEpochs: readEpochs, store: storeResult
               )
            {
                return parallel
            }
            let loaded = try performRead { conn -> ClipListResult in
                try inReadTransaction(on: conn) {
                    var clipClauses: [String] = []
                    var clipParams: [String] = []
                    Self.appendClipFilterClauses(filter: filter, clauses: &clipClauses, params: &clipParams)
                    return try fetchStudyClipsCoreUnlocked(
                        baseClauses: Self.masteredClauses(for: mastered), baseParams: [],
                        extraClauses: clipClauses, extraParams: clipParams, includeLegacyGroups: false,
                        priorityFilter: priorityFilter, sortOrder: sortOrder, on: conn
                    )
                }
            }
            if canCache { commitCache(domains: .studyClips, readEpochs: readEpochs) { storeResult(&$0, loaded) } }
            return loaded
        }
    }

    public func countClipsForConsolidation(filter: ClipNavigationFilter = .all) throws -> Int {
        try cachedRead(
            domains: .studyClips, lookup: { $0.clipCounts[filter] },
            store: { ReadCache.insertBounded($1, forKey: filter, into: &$0.clipCounts) },
            load: { conn in
                var clauses: [String] = []
                var params: [String] = []
                Self.appendClipFilterClauses(filter: filter, clauses: &clauses, params: &params)
                let whereSQL = clauses.isEmpty ? "" : "WHERE " + clauses.joined(separator: " AND ")
                return try conn.queryOne("SELECT COUNT(*) FROM study_clips \(whereSQL);", bind: { bindStrings($0, params) }) {
                    Int(sqlite3_column_int64($0, 0))
                } ?? 0
            }
        )
    }

    private static func appendClipFilterClauses(
        filter: ClipNavigationFilter, clauses: inout [String], params: inout [String]
    ) {
        switch filter {
        case .all: break
        case .skill(let skill):
            clauses.append("skill = ?")
            params.append(skill.rawValue)
        case .source(let skill, let sourceTest):
            let trimmed = sourceTest.trimmed
            clauses.append("skill = ?")
            params.append(skill.rawValue)
            if trimmed.isEmpty {
                clauses.append("TRIM(source_test) = ''")
            } else {
                clauses.append("TRIM(source_test) = ?")
                params.append(trimmed)
            }
        case .unclassified(let skill):
            clauses.append(contentsOf: ["skill = ?", "TRIM(source_test) = ''"])
            params.append(skill.rawValue)
        }
    }

    public func fetchClipsForConsolidation(filter: ClipNavigationFilter = .all) throws -> [StudyClip] {
        try cachedRead(
            domains: .studyClips, lookup: { $0.clipsForConsolidation[filter] },
            store: {
                ReadCache.insertBounded($1, forKey: filter, into: &$0.clipsForConsolidation, limit: ReadCache.maxHeavyClipEntries)
                ReadCache.insertBounded($1.count, forKey: filter, into: &$0.clipCounts)
            },
            load: { conn in
                var clauses: [String] = []
                var params: [String] = []
                Self.appendClipFilterClauses(filter: filter, clauses: &clauses, params: &params)
                return try fetchStudyClipsFusedUnlocked(
                    clauses: clauses, params: params, computeSkillSourceGroups: false, on: conn
                ).clips
            }
        )
    }

    public func fetchStudyClips(
        mastered: ClipMasteredFilter = .unmastered, skill: Skill? = nil, sourceTest: String? = nil,
        priorityFilter: ClipPriorityFilter = .all, sortOrder: ClipSortOrder = .recentFirst
    ) throws -> ClipListResult {
        let sourceKey = sourceTest?.trimmed ?? ""
        let cacheKey = StudyClipsLegacyKey(
            mastered: mastered, skill: skill, sourceTest: sourceKey, priorityFilter: priorityFilter, sortOrder: sortOrder
        )
        return try cachedRead(
            domains: .studyClips, lookup: { $0.studyClipsLegacy[cacheKey] },
            store: { ReadCache.insertBounded($1, forKey: cacheKey, into: &$0.studyClipsLegacy, limit: ReadCache.maxHeavyClipEntries) },
            load: { conn in
                try inReadTransaction(on: conn) {
                    var baseClauses = Self.masteredClauses(for: mastered)
                    var baseParams: [String] = []
                    if let skill {
                        baseClauses.append("skill = ?")
                        baseParams.append(skill.rawValue)
                    }
                    return try fetchStudyClipsCoreUnlocked(
                        baseClauses: baseClauses, baseParams: baseParams,
                        extraClauses: sourceKey.isEmpty ? [] : ["TRIM(source_test) = ?"],
                        extraParams: sourceKey.isEmpty ? [] : [sourceKey], includeLegacyGroups: true,
                        priorityFilter: priorityFilter, sortOrder: sortOrder, on: conn
                    )
                }
            }
        )
    }

    private static func trimASCIISpaces(_ value: String) -> String {
        let utf8 = value.utf8
        guard utf8.first == 0x20 || utf8.last == 0x20 else { return value }
        var s = utf8.startIndex
        var e = utf8.endIndex
        while s < e && utf8[s] == 0x20 { s = utf8.index(after: s) }
        while e > s, utf8[utf8.index(before: e)] == 0x20 { e = utf8.index(before: e) }
        return s < e ? String(value[s..<e]) : ""
    }

    private func fetchLegacyTestGroupsUnlocked(
        baseClauses: [String], baseParams: [String], on conn: SQLiteConnection
    ) throws -> [ClipGroupCount] {
        let sql = """
        SELECT TRIM(source_test) AS clean_source_test, COUNT(*), MAX(created_at) AS lc, MAX(id) AS lid
        FROM study_clips WHERE \((baseClauses + ["TRIM(source_test) != ''"]).joined(separator: " AND "))
        GROUP BY TRIM(source_test) ORDER BY lc DESC, lid DESC, clean_source_test ASC;
        """
        return try conn.queryRows(sql, bind: { bindStrings($0, baseParams) }) {
            ClipGroupCount(sourceTest: columnString($0, index: 0), count: Int(sqlite3_column_int64($0, 1)))
        }
    }

    private func fetchSkillSourceGroupsAndTotalUnlocked(
        baseClauses: [String], baseParams: [String], on conn: SQLiteConnection
    ) throws -> (groups: [ClipSkillSourceGroup], totalCount: Int) {
        let whereClause = baseClauses.isEmpty ? "" : "WHERE " + baseClauses.joined(separator: " AND ")
        let sql = """
            SELECT skill, TRIM(source_test), COUNT(*), MAX(created_at)
            FROM study_clips \(whereClause) GROUP BY skill, TRIM(source_test);
            """
        var rawBuckets: [ClipSourceBucket] = []
        var totalCount = 0
        try conn.forEachRow(sql, bind: { bindStrings($0, baseParams) }) { stmt in
            let count = Int(sqlite3_column_int64(stmt, 2))
            totalCount += count
            guard let skill = columnSkill(stmt, index: 0) else { return }
            let source = columnString(stmt, index: 1)
            rawBuckets.append(ClipSourceBucket(
                skill: skill, sourceTest: source, displayName: StudyClipSourceOrganizer.formatDisplayName(for: source),
                count: count, isUnclassified: source.isEmpty, latestCreatedAt: columnString(stmt, index: 3)
            ))
        }
        return (StudyClipSourceOrganizer.buildSkillSourceGroups(from: rawBuckets), totalCount)
    }

    private static func clipSelectSQL(_ suffix: String) -> String { "SELECT \(studyClipColumnsSQL) FROM study_clips \(suffix);" }
    private static let studyClipsAllByIdDescSQL = clipSelectSQL("ORDER BY id DESC")
    private static let studyClipsIdAboveSQL = clipSelectSQL("WHERE id > ? ORDER BY id DESC")
    private static let studyClipsIdBetweenSQL = clipSelectSQL("WHERE id > ? AND id <= ? ORDER BY id DESC")
    private static let studyClipsIdAtMostSQL = clipSelectSQL("WHERE id <= ? ORDER BY id DESC")
    private static let studyClipsUnmasteredSQL = clipSelectSQL("WHERE is_mastered = 0 ORDER BY created_at DESC, id DESC")
    private static let studyClipsMasteredSQL = clipSelectSQL("WHERE is_mastered = 1 ORDER BY created_at DESC, id DESC")

    private typealias SkillBucketEntry = (skillOrd: Int, cleanSource: String, count: Int, latestCreatedAt: String)

    private struct StudyClipsSliceScanResult {
        var clips: RawClipBuffer
        var priorityBuckets: [RawClipBuffer]?
        var rawRowCount: Int
        var needsSort: Bool
        var firstRowCreatedAt: String?
        var lastRowCreatedAt: String?
        var skillBuckets: [SkillBucketEntry]
    }

    private static func appendSkillBucket(_ item: SkillBucketEntry, into acc: inout [SkillBucketEntry], index: inout [[String: Int]]) {
        if let idx = index[item.skillOrd][item.cleanSource] {
            acc[idx].count += item.count
            if item.latestCreatedAt > acc[idx].latestCreatedAt { acc[idx].latestCreatedAt = item.latestCreatedAt }
        } else {
            index[item.skillOrd][item.cleanSource] = acc.count
            acc.append(item)
        }
    }

    private func scanStudyClipsStatementUnlocked(
        _ listStmt: OpaquePointer, sql: String, scannedByIdDescOnly: Bool, reserveCapacity: Int,
        computeSkillSourceGroups: Bool, targetPriorityRaw: Int? = nil, sortByPriority: Bool = false, on conn: SQLiteConnection
    ) throws -> StudyClipsSliceScanResult {
        let useBuckets = sortByPriority && targetPriorityRaw == nil
        let initialCap = useBuckets ? 1 : (targetPriorityRaw != nil ? max(32, reserveCapacity / 3) : reserveCapacity)
        let clips = RawClipBuffer(capacity: initialCap)
        let bucketCap = max(16, reserveCapacity / 4)
        let priorityBuckets: [RawClipBuffer]? = useBuckets ? (0..<4).map { _ in RawClipBuffer(capacity: bucketCap) } : nil

        var rawRowCount = 0
        var lastCreated = LastUTF8StringCache()
        var sourcePool = FastSourceTestPool()
        var needsSort = false
        var firstRowCreatedAt: String?
        var skillCounts: [Int] = computeSkillSourceGroups ? [0, 0, 0, 0] : []
        var skillLatest: [String] = computeSkillSourceGroups ? ["", "", "", ""] : []
        if computeSkillSourceGroups {
            skillCounts.reserveCapacity(256)
            skillLatest.reserveCapacity(256)
        }

        let r = SQLiteRow(stmt: listStmt)
        while true {
            let rc = stepWithRetry(listStmt)
            if rc == SQLITE_ROW {
                rawRowCount += 1
                guard let skill = columnSkill(listStmt, index: 7) else {
                    Self.logWarning("Skipping corrupt study_clips row id=\(r.i64(0)): Unknown skill '\(r.str(7))'")
                    continue
                }
                let clipId = r.i64(0)
                let (createdAt, cmpPrev) = lastCreated.columnStringWithCompare(listStmt, index: 14)
                if firstRowCreatedAt == nil { firstRowCreatedAt = createdAt }
                if scannedByIdDescOnly && !needsSort && cmpPrev > 0 { needsSort = true }

                let (sourceTest, sourceId, isNew) = sourcePool.intern(listStmt, index: 8)
                if computeSkillSourceGroups {
                    if isNew {
                        skillCounts.append(contentsOf: [0, 0, 0, 0])
                        skillLatest.append(contentsOf: ["", "", "", ""])
                    }
                    let flatIdx = (sourceId << 2) | (Int(CompactLogSkillTable.encode(skill)) - 1)
                    if skillCounts[flatIdx] == 0 || (needsSort && createdAt > skillLatest[flatIdx]) { skillLatest[flatIdx] = createdAt }
                    skillCounts[flatIdx] += 1
                }

                let rawPriority = r.i(16)
                if let targetPriorityRaw, rawPriority != targetPriorityRaw { continue }
                let priority = StudyClipPriority(rawValue: rawPriority) ?? .unrated
                let clip = StudyClip(
                    id: clipId, selectedText: r.str(1), contextSentence: r.str(2),
                    highlightStart: r.i(3), highlightEnd: r.i(4), note: r.str(5), meaning: r.str(6),
                    priority: priority, skill: skill, sourceTest: sourceTest, sourceURL: r.str(9),
                    isMastered: r.bool(10), masteredAt: r.optStr(11), recallStreak: r.i(12), lastRecalledAt: r.optStr(13),
                    createdAt: createdAt, updatedAt: lastCreated.matchesColumn(listStmt, index: 15) ? createdAt : r.str(15)
                )
                if let priorityBuckets { priorityBuckets[priority.consolidationRank].append(clip) } else { clips.append(clip) }
            } else if rc == SQLITE_DONE {
                break
            } else {
                throw DatabaseError.executionFailed(sql: sql, message: conn.lastErrorMessage())
            }
        }

        var skillBuckets: [SkillBucketEntry] = []
        if computeSkillSourceGroups {
            skillBuckets.reserveCapacity(min(sourcePool.count * 2, 128))
            var mergedIdx: [[String: Int]] = sourcePool.hasUntrimmedEntry ? [[:], [:], [:], [:]] : []
            for sid in 0..<sourcePool.count {
                let clean = sourcePool.trimmedValue(forId: sid)
                let base = sid << 2
                for ord in 0..<4 where skillCounts[base | ord] > 0 {
                    let entry: SkillBucketEntry = (ord, clean, skillCounts[base | ord], skillLatest[base | ord])
                    if sourcePool.hasUntrimmedEntry { Self.appendSkillBucket(entry, into: &skillBuckets, index: &mergedIdx) }
                    else { skillBuckets.append(entry) }
                }
            }
        }
        return StudyClipsSliceScanResult(
            clips: clips, priorityBuckets: priorityBuckets, rawRowCount: rawRowCount, needsSort: needsSort,
            firstRowCreatedAt: firstRowCreatedAt, lastRowCreatedAt: lastCreated.currentValue, skillBuckets: skillBuckets
        )
    }

    /// Zero-ARC move merge & bucket aggregation shared by parallel and single-scan StudyClips queries.
    private static func assembleClipList(
        from slices: [StudyClipsSliceScanResult], computeSkillSourceGroups: Bool, sortByPriority: Bool, sortOrder: ClipSortOrder
    ) -> ClipListResult {
        var totalClips = 0
        var totalRawRows = 0
        var needsSort = false
        var prevTail: String?
        for slice in slices {
            totalClips += slice.priorityBuckets.map { $0[0].count + $0[1].count + $0[2].count + $0[3].count } ?? slice.clips.count
            totalRawRows += slice.rawRowCount
            if slice.needsSort { needsSort = true }
            if let first = slice.firstRowCreatedAt {
                if let prev = prevTail, !needsSort, first > prev { needsSort = true }
                prevTail = slice.lastRowCreatedAt
            }
        }

        var mergedClips = Array<StudyClip>(unsafeUninitializedCapacity: totalClips) { outBuf, initializedCount in
            guard let base = outBuf.baseAddress else {
                initializedCount = 0
                return
            }
            var offset = 0
            if sortByPriority {
                for rank in stride(from: 3, through: 0, by: -1) {
                    for slice in slices {
                        if let b = slice.priorityBuckets { offset += b[rank].moveInto(base.advanced(by: offset)) }
                    }
                }
            } else {
                for slice in slices { offset += slice.clips.moveInto(base.advanced(by: offset)) }
            }
            initializedCount = offset
        }
        if needsSort { mergedClips.sort(by: sortOrder.areInIncreasingOrder) }

        let allSkills: [Skill] = [.listening, .reading, .writing, .speaking]
        var skillSourceGroups: [ClipSkillSourceGroup] = []
        if computeSkillSourceGroups {
            var flatStats = slices.count == 1 ? slices[0].skillBuckets : []
            if slices.count > 1 {
                var idx: [[String: Int]] = [[:], [:], [:], [:]]
                flatStats.reserveCapacity(128)
                for slice in slices { for b in slice.skillBuckets { appendSkillBucket(b, into: &flatStats, index: &idx) } }
            }
            if !flatStats.isEmpty {
                skillSourceGroups = StudyClipSourceOrganizer.buildSkillSourceGroups(from: flatStats.map {
                    ClipSourceBucket(
                        skill: allSkills[$0.skillOrd], sourceTest: $0.cleanSource,
                        displayName: StudyClipSourceOrganizer.formatDisplayName(for: $0.cleanSource),
                        count: $0.count, isUnclassified: $0.cleanSource.isEmpty, latestCreatedAt: $0.latestCreatedAt
                    )
                })
            }
        }
        return ClipListResult(clips: mergedClips, totalCount: totalRawRows, testGroups: [], skillSourceGroups: skillSourceGroups)
    }

    private func fetchAllStudyClipsParallelIfEligible(
        priorityFilter: ClipPriorityFilter = .all, sortOrder: ClipSortOrder = .recentFirst,
        readEpochs: DomainEpochs, store: (inout ReadCache, ClipListResult) -> Void
    ) throws -> ClipListResult? {
        let targetPriorityRaw = priorityFilter.priorityValue?.rawValue
        let sortByPriority = (sortOrder == .priorityFirst && targetPriorityRaw == nil)
        return try performRead { conn0 -> ClipListResult? in
            let bounds: (minId: Int64, maxId: Int64)? = try conn0.queryOne(Self.studyClipsMinMaxIdSQL) { stmt in
                guard sqlite3_column_type(stmt, 0) != SQLITE_NULL, sqlite3_column_type(stmt, 1) != SQLITE_NULL else { return nil }
                return (sqlite3_column_int64(stmt, 0), sqlite3_column_int64(stmt, 1))
            } ?? nil
            guard let bounds, bounds.maxId >= bounds.minId else { return nil }
            let span = UInt64(bitPattern: bounds.maxId &- bounds.minId)
            guard span >= 400 else { return nil }
            let extraSlots = acquireExtraReadSlots(maxExtra: span >= 1_000 ? 3 : 2)
            guard !extraSlots.isEmpty else { return nil }

            let workers = extraSlots.count + 1
            let perSliceHint = max(256, Int(min(span, 65_536)) / workers + 32)
            let group = DispatchGroup()

            @Sendable
            func scanRange(_ conn: SQLiteConnection, lo: Int64?, hi: Int64?) throws -> StudyClipsSliceScanResult {
                let sql = (lo != nil && hi != nil) ? Self.studyClipsIdBetweenSQL
                    : (lo != nil ? Self.studyClipsIdAboveSQL : Self.studyClipsIdAtMostSQL)
                return try conn.withStatement(sql) { stmt in
                    Self.bindRangeBounds(stmt, lo: lo, hi: hi)
                    return try self.scanStudyClipsStatementUnlocked(
                        stmt, sql: sql, scannedByIdDescOnly: true, reserveCapacity: perSliceHint,
                        computeSkillSourceGroups: true, targetPriorityRaw: targetPriorityRaw,
                        sortByPriority: sortByPriority, on: conn
                    )
                }
            }

            let step = span / UInt64(workers)
            let cuts = (1..<workers).map { idx in
                bounds.minId &+ Int64(bitPattern: idx == workers - 1 ? span - step : step * UInt64(idx))
            }
            let boxes = extraSlots.enumerated().map { idx, slot in
                let hi = cuts[cuts.count - 1 - idx]
                let lo: Int64? = (idx + 1 < cuts.count) ? cuts[cuts.count - 2 - idx] : nil
                return dispatchReadSlot(slot, group: group) { try scanRange($0, lo: lo, hi: hi) }
            }
            let slice0 = Result { try scanRange(conn0, lo: cuts.last, hi: nil) }
            group.wait()

            var slices = [try slice0.get()]
            for box in boxes {
                guard let outcome = box.value else { return nil }
                slices.append(try outcome.get())
            }
            let result = Self.assembleClipList(
                from: slices, computeSkillSourceGroups: true, sortByPriority: sortByPriority, sortOrder: sortOrder
            )
            let accepted = commitCache(domains: .studyClips, readEpochs: readEpochs) { cache in
                lastAllStudyClipCountHint = max(256, result.totalCount)
                store(&cache, result)
            }
            return accepted ? result : nil
        }
    }

    private func fetchStudyClipsFusedUnlocked(
        clauses: [String], params: [String], computeSkillSourceGroups: Bool = true,
        priorityFilter: ClipPriorityFilter = .all, sortOrder: ClipSortOrder = .recentFirst, on conn: SQLiteConnection
    ) throws -> ClipListResult {
        let targetPriorityRaw = priorityFilter.priorityValue?.rawValue
        let sortByPriority = (sortOrder == .priorityFirst && targetPriorityRaw == nil)
        let byIdOnly = clauses.isEmpty
        let listSQL: String
        if clauses.isEmpty { listSQL = Self.studyClipsAllByIdDescSQL }
        else if clauses == ["is_mastered = 0"] { listSQL = Self.studyClipsUnmasteredSQL }
        else if clauses == ["is_mastered = 1"] { listSQL = Self.studyClipsMasteredSQL }
        else { listSQL = Self.clipSelectSQL("WHERE \(clauses.joined(separator: " AND ")) ORDER BY created_at DESC, id DESC") }
        let reserveHint = byIdOnly ? cacheLock.withLock({ lastAllStudyClipCountHint }) : 256
        return try conn.withStatement(listSQL) { listStmt in
            bindStrings(listStmt, params)
            let scanned = try scanStudyClipsStatementUnlocked(
                listStmt, sql: listSQL, scannedByIdDescOnly: byIdOnly, reserveCapacity: reserveHint,
                computeSkillSourceGroups: computeSkillSourceGroups, targetPriorityRaw: targetPriorityRaw,
                sortByPriority: sortByPriority, on: conn
            )
            return Self.assembleClipList(
                from: [scanned], computeSkillSourceGroups: computeSkillSourceGroups,
                sortByPriority: sortByPriority, sortOrder: sortOrder
            )
        }
    }

    public func toggleStudyClipMastered(id: Int64, isMastered: Bool) throws -> StudyClip {
        try performWrite(invalidating: .studyClips) { conn in
            let setClause = isMastered
                ? "is_mastered = 1, mastered_at = datetime('now', 'localtime'), recall_streak = 3, "
                    + "last_recalled_at = datetime('now', 'localtime')"
                : "is_mastered = 0, mastered_at = NULL, recall_streak = 0, last_recalled_at = NULL"
            let sql = "UPDATE study_clips SET \(setClause), updated_at = datetime('now', 'localtime') "
                + "WHERE id = ? \(Self.studyClipReturningClause);"
            return try execReturningStudyClip(sql, notFoundId: id, on: conn) { sqlite3_bind_int64($0, 1, id) }
        }
    }

    public func resetStudyClipProgress(id: Int64) throws -> StudyClip { try toggleStudyClipMastered(id: id, isMastered: false) }

    private func updateStudyClipRecallStateUnlocked(
        id: Int64, recallStreak: Int, lastRecalledAt: String?, isMastered: Bool, masteredAt: String?, on conn: SQLiteConnection
    ) throws -> StudyClip {
        let clamped = min(StudyClipConsolidationEngine.masteryTargetStreak, max(0, recallStreak))
        let sql = """
        UPDATE study_clips SET recall_streak = ?, last_recalled_at = ?, is_mastered = ?, mastered_at = ?,
            updated_at = datetime('now', 'localtime') WHERE id = ? \(Self.studyClipReturningClause);
        """
        return try execReturningStudyClip(sql, notFoundId: id, on: conn) {
            bindParams($0, clamped, lastRecalledAt, isMastered, masteredAt, id)
        }
    }

    public func recordStudyClipRecall(
        id: Int64, passed: Bool, hadMissedEarlierInSprint: Bool = false,
        isEarlyCooldownPractice: Bool = false, now: Date = Date(), calendar: Calendar = .current
    ) throws -> (clip: StudyClip, transition: RecallTransitionResult) {
        func transition(for clip: StudyClip) -> RecallTransitionResult {
            StudyClipConsolidationEngine.computeRecallTransition(
                clip: clip, passed: passed, hadMissedEarlierInSprint: hadMissedEarlierInSprint,
                isEarlyCooldownPractice: isEarlyCooldownPractice, now: now, calendar: calendar
            )
        }
        if isEarlyCooldownPractice && passed,
           let preview: (StudyClip, RecallTransitionResult) = try performRead({ conn in
               guard let current = try fetchOptionalStudyClipByIdUnlocked(id, on: conn) else { return nil }
               let t = transition(for: current)
               return t.keptCooldownUnchanged ? (current, t) : nil
           })
        {
            return preview
        }
        return try performConditionalWrite(invalidating: .studyClips) { conn in
            try inTransaction(on: conn) {
                guard let current = try fetchOptionalStudyClipByIdUnlocked(id, on: conn) else {
                    throw DatabaseError.invalidData("Study clip \(id) not found.")
                }
                let t = transition(for: current)
                if t.keptCooldownUnchanged { return ((current, t), false) }
                let updated = try updateStudyClipRecallStateUnlocked(
                    id: id, recallStreak: t.recallStreak, lastRecalledAt: t.lastRecalledAt,
                    isMastered: t.isMastered, masteredAt: t.masteredAt, on: conn
                )
                return ((updated, t), true)
            }
        }
    }

    public func updateStudyClipNote(id: Int64, note: String) throws -> StudyClip { try updateStudyClip(id: id, note: note) }
    public func updateStudyClipMeaning(id: Int64, meaning: String) throws -> StudyClip { try updateStudyClip(id: id, meaning: meaning) }
    public func updateStudyClipPriority(id: Int64, priority: StudyClipPriority) throws -> StudyClip {
        try updateStudyClip(id: id, priority: priority)
    }

    public func updateStudyClip(
        id: Int64, note: String? = nil, meaning: String? = nil, priority: StudyClipPriority? = nil
    ) throws -> StudyClip {
        guard note != nil || meaning != nil || priority != nil else {
            throw DatabaseError.invalidData("At least one of note, meaning, or priority must be provided.")
        }
        return try performWrite(invalidating: .studyClips) {
            try updateStudyClipFieldsUnlocked(id: id, note: note?.trimmed, meaning: meaning?.trimmed, priority: priority, on: $0)
        }
    }

    private static let updateStudyClipFieldsSQL = """
    UPDATE study_clips
    SET note = COALESCE(?, note), meaning = COALESCE(?, meaning), priority = COALESCE(?, priority),
        updated_at = datetime('now', 'localtime')
    WHERE id = ? \(studyClipReturningClause);
    """

    private func updateStudyClipFieldsUnlocked(
        id: Int64, note: String?, meaning: String?, priority: StudyClipPriority?, on conn: SQLiteConnection
    ) throws -> StudyClip {
        try execReturningStudyClip(Self.updateStudyClipFieldsSQL, notFoundId: id, on: conn) {
            bindParams($0, note, meaning, priority?.rawValue, id)
        }
    }

    @discardableResult
    public func deleteStudyClip(id: Int64) throws -> Bool {
        try performConditionalWrite(invalidating: .studyClips) { conn in
            try conn.exec("DELETE FROM study_clips WHERE id = ?;") { sqlite3_bind_int64($0, 1, id) }
            let deleted = sqlite3_changes(conn.handle) > 0
            if deleted && studyClipDedupCache != nil {
                if !studyClipDedupHasDuplicates, let removedKey = studyClipDedupById.removeValue(forKey: id) {
                    studyClipDedupCache?.removeValue(forKey: removedKey)
                } else {
                    invalidateStudyClipDedupCacheUnlocked()
                }
            }
            return (deleted, deleted)
        }
    }

    private func execReturningStudyClip(
        _ sql: String, notFoundId: Int64?, on conn: SQLiteConnection, bind: (OpaquePointer) -> Void
    ) throws -> StudyClip {
        try conn.withStatement(sql) { stmt in
            bind(stmt)
            let rc = stepWithRetry(stmt)
            guard rc == SQLITE_ROW else {
                if rc == SQLITE_DONE, let notFoundId { throw DatabaseError.invalidData("Study clip \(notFoundId) not found.") }
                throw DatabaseError.executionFailed(sql: sql, message: conn.lastErrorMessage())
            }
            let clip = try readStudyClipRow(stmt)
            var drainRC = stepWithRetry(stmt)
            while drainRC == SQLITE_ROW { drainRC = stepWithRetry(stmt) }
            guard drainRC == SQLITE_DONE else { throw DatabaseError.executionFailed(sql: sql, message: conn.lastErrorMessage()) }
            return clip
        }
    }

    private func fetchOptionalStudyClipByIdUnlocked(_ id: Int64, on conn: SQLiteConnection) throws -> StudyClip? {
        try conn.queryOne(
            "SELECT \(Self.studyClipColumnsSQL) FROM study_clips WHERE id = ?;",
            bind: { sqlite3_bind_int64($0, 1, id) }, map: readStudyClipRow
        )
    }

    private func readStudyClipRow(_ stmt: OpaquePointer) throws -> StudyClip {
        let r = SQLiteRow(stmt: stmt)
        guard let skill = columnSkill(stmt, index: 7) else {
            throw DatabaseError.invalidData("Unknown skill '\(r.str(7))' in study_clips")
        }
        let createdAt = r.str(14)
        return StudyClip(
            id: r.i64(0), selectedText: r.str(1), contextSentence: r.str(2),
            highlightStart: r.i(3), highlightEnd: r.i(4), note: r.str(5), meaning: r.str(6),
            priority: StudyClipPriority(rawValue: r.i(16)) ?? .unrated, skill: skill,
            sourceTest: r.str(8), sourceURL: r.str(9), isMastered: r.bool(10), masteredAt: r.optStr(11),
            recallStreak: r.i(12), lastRecalledAt: r.optStr(13), createdAt: createdAt,
            updatedAt: Self.columnsHaveEqualBytes(stmt, lhs: 14, rhs: 15) ? createdAt : r.str(15)
        )
    }

    // MARK: - Capture Fingerprint Deduplication

    public func captureFingerprintExists(_ fingerprint: String) throws -> Bool {
        guard let trimmed = DataDomainUtil.nonEmpty(fingerprint) else { return false }
        let sql = """
        SELECT EXISTS(
            SELECT 1 FROM practice_logs WHERE capture_fingerprint = ?1
            UNION ALL SELECT 1 FROM writing_submissions WHERE capture_fingerprint = ?1
            UNION ALL SELECT 1 FROM speaking_sessions WHERE capture_fingerprint = ?1
        );
        """
        return try performRead { conn in
            try conn.queryOne(sql, bind: { bindText($0, index: 1, value: trimmed) }) { sqlite3_column_int64($0, 0) != 0 } ?? false
        }
    }

    private struct RichnessGroupMediaLite: Decodable {
        let question_type: String?
        let image_urls: [String]?
        let image_local_paths: [String]?
    }

    private func isLocalAttachmentPresent(_ path: String) -> Bool {
        !path.isEmpty && !Self.isRemoteURL(path) && attachmentStore.existingFileURL(forRelativePath: path) != nil
    }

    public func fetchPersistedCaptureRichness(forFingerprint fingerprint: String) throws -> PersistedCaptureRichness? {
        guard let trimmed = DataDomainUtil.nonEmpty(fingerprint) else { return nil }
        let domains = CacheDomain.captureRichnessReadDomains
        let storeEpoch = AttachmentStore.currentMutationEpoch
        let state = inspectCache(domains: domains) { cache, dbEpoch -> CachedCaptureRichnessEntry? in
            guard let c = cache.persistedCaptureRichness[trimmed], c.dbAttachmentEpoch == dbEpoch, c.storeMutationEpoch == storeEpoch
            else { return nil }
            return c
        }
        if let cached = state.value ?? nil { return cached.value }

        let loaded: PersistedCaptureRichness? = try performRead { conn in
            try inReadTransaction(on: conn) {
                if let wId = try findIdByFingerprintUnlocked(table: "writing_submissions", fingerprint: trimmed, on: conn) {
                    return try fetchWritingPersistedRichnessUnlocked(submissionId: wId, on: conn)
                }
                if let sId = try findIdByFingerprintUnlocked(table: "speaking_sessions", fingerprint: trimmed, on: conn) {
                    return try fetchSpeakingPersistedRichnessUnlocked(sessionId: sId, on: conn)
                }
                let logSQL = """
                    SELECT id, skill, writing_submission_id FROM practice_logs
                    WHERE capture_fingerprint = ? ORDER BY id ASC LIMIT 1;
                    """
                let matchedLog: (Int64, Skill?, Int64?)? = try conn.queryOne(logSQL, bind: { bindText($0, index: 1, value: trimmed) }) {
                    let r = SQLiteRow(stmt: $0)
                    return (r.i64(0), columnSkill($0, index: 1), r.optI64(2))
                }
                if let log = matchedLog {
                    if log.1 == .writing, let wId = log.2, let wr = try fetchWritingPersistedRichnessUnlocked(submissionId: wId, on: conn) {
                        return wr
                    }
                    return try fetchObjectivePersistedRichnessUnlocked(logId: log.0, skill: log.1, on: conn)
                }
                return nil
            }
        }

        if state.canCache, AttachmentStore.currentMutationEpoch == storeEpoch {
            commitCache(domains: domains, readEpochs: state.epochs, extraGuard: { attachmentWriteEpoch == state.dbAttachEpoch }) {
                ReadCache.insertBounded((loaded, state.dbAttachEpoch, storeEpoch), forKey: trimmed, into: &$0.persistedCaptureRichness)
            }
        }
        return loaded
    }

    public func fetchPersistedCaptureRichness(
        forFingerprint fingerprint: String, fallbackDraft draft: CaptureDraft?
    ) throws -> PersistedCaptureRichness? {
        if let direct = try fetchPersistedCaptureRichness(forFingerprint: fingerprint) { return direct }
        guard case .writing(let writing)? = draft else { return nil }
        return try performRead { conn in
            try inReadTransaction(on: conn) {
                guard let id = try findDuplicateWritingSubmissionIdUnlocked(for: writing, on: conn) else { return nil }
                return try fetchWritingPersistedRichnessUnlocked(submissionId: id, on: conn)
            }
        }
    }

    private func findIdByFingerprintUnlocked(table: String, fingerprint: String, on conn: SQLiteConnection) throws -> Int64? {
        guard !fingerprint.isEmpty else { return nil }
        return try conn.queryOne(
            "SELECT id FROM \(table) WHERE capture_fingerprint = ? ORDER BY id ASC LIMIT 1;",
            bind: { bindText($0, index: 1, value: fingerprint) }, map: { sqlite3_column_int64($0, 0) }
        )
    }

    private static let objectiveRichnessItemsByPartSQL = "SELECT part, COUNT(*) FROM question_items WHERE log_id = ? GROUP BY part;"

    private static let objectiveRichnessMaterialsSQL = """
    SELECT part,
           CASE WHEN content_blocks_json IN ('', '[]') THEN 0
                WHEN json_valid(content_blocks_json) = 1 AND json_type(content_blocks_json) = 'array'
                THEN json_array_length(content_blocks_json) ELSE 0 END,
           CASE WHEN question_groups_json IN ('', '[]') THEN 0
                WHEN json_valid(question_groups_json) = 1 AND json_type(question_groups_json) = 'array'
                THEN json_array_length(question_groups_json) ELSE 0 END,
           audio_url, audio_local_path, \(mediaGroupsSelectExprSQL)
    FROM practice_materials WHERE log_id = ? ORDER BY part ASC;
    """

    private func fetchObjectivePersistedRichnessUnlocked(
        logId: Int64, skill: Skill?, on conn: SQLiteConnection
    ) throws -> PersistedCaptureRichness {
        var acc = CaptureRichnessScore.ObjectiveAccumulator(skill: skill)
        var itemCount = 0
        var expectedParts = Set<Int>()
        try conn.forEachRow(Self.objectiveRichnessItemsByPartSQL, bind: { sqlite3_bind_int64($0, 1, logId) }) { stmt in
            let r = SQLiteRow(stmt: stmt)
            let part = r.i(0)
            let cnt = r.i(1)
            itemCount += cnt
            if cnt > 0 && acc.validRange.contains(part) { expectedParts.insert(part) }
        }
        try conn.forEachRow(Self.objectiveRichnessMaterialsSQL, bind: { sqlite3_bind_int64($0, 1, logId) }) { stmt in
            let r = SQLiteRow(stmt: stmt)
            acc.addMaterial(
                part: r.i(0), blocks: max(0, r.i(1)), groups: max(0, r.i(2)),
                audioUrl: r.str(3).trimmed, audioLocal: r.str(4).trimmed, isCached: isLocalAttachmentPresent
            )
            let mediaJSON = r.str(5).trimmed
            if !mediaJSON.isEmpty {
                for g in LenientJSON.decodeLossyArray(RichnessGroupMediaLite.self, from: mediaJSON) {
                    acc.addGroupImages(
                        urls: g.image_urls, locals: g.image_local_paths,
                        requiresDiagram: Self.isVisualDiagramQuestionType(g.question_type ?? ""), isCached: isLocalAttachmentPresent
                    )
                }
            }
        }
        let fin = acc.finalize(itemCount: itemCount, expectedParts: expectedParts)
        return PersistedCaptureRichness(score: fin.score, hasUncachedMedia: fin.hasUncached, hasIncompletePartMaterials: fin.incomplete)
    }

    private func fetchWritingPersistedRichnessUnlocked(submissionId: Int64, on conn: SQLiteConnection) throws -> PersistedCaptureRichness? {
        let sql = """
            SELECT prompt_text, essay_text, word_count, image_path, extra_image_paths_json
            FROM writing_submissions WHERE id = ? LIMIT 1;
            """
        return try conn.queryOne(sql, bind: { bindParams($0, submissionId) }) { stmt in
            let r = SQLiteRow(stmt: stmt)
            let prompt = r.str(0).trimmed
            let essay = r.str(1).trimmed
            let imgPath = r.str(3).trimmed
            let extras = WritingSubmission.decodeExtraImagePaths(from: r.str(4)).filter { $0 != imgPath }
            let allImages = (imgPath.isEmpty ? [] : [imgPath]) + extras
            let cached = allImages.filter(isLocalAttachmentPresent).count
            return PersistedCaptureRichness(
                score: CaptureRichnessScore.writingScore(
                    hasPrompt: !prompt.isEmpty, hasEssay: !essay.isEmpty, wordCount: max(0, r.i(2)),
                    imageCount: allImages.count, cachedMediaCount: cached
                ),
                essayNormalizedText: essay, hasUncachedMedia: cached < allImages.count
            )
        }
    }

    public func fetchExistingGuessedMap(forFingerprint fingerprint: String) throws -> [Int: Bool]? {
        guard let trimmed = DataDomainUtil.nonEmpty(fingerprint) else { return nil }
        return try performRead { conn in
            guard let logId = try findIdByFingerprintUnlocked(table: "practice_logs", fingerprint: trimmed, on: conn) else { return nil }
            var map: [Int: Bool] = [:]
            let sql = "SELECT q_num, is_guessed FROM question_items WHERE log_id = ?;"
            try conn.forEachRow(sql, bind: { sqlite3_bind_int64($0, 1, logId) }) {
                map[Int(sqlite3_column_int64($0, 0))] = sqlite3_column_int64($0, 1) != 0
            }
            return map
        }
    }

    private func findDuplicateWritingSubmissionIdUnlocked(for draft: CapturedWritingDraft, on conn: SQLiteConnection) throws -> Int64? {
        let inEssay = Self.canonicalWritingComparisonText(draft.essayText)
        guard !inEssay.isEmpty else { return nil }
        let inQId = Self.extractKoolearnWritingQuestionId(from: draft.sourceUrl)
        let inPrompt = Self.canonicalWritingPromptKey(draft.promptText)
        let inTitle = ReviewRecordHierarchy.parseTestIdentity(from: draft.testName, allowWritingTaskStrip: true)
        let sql = """
        SELECT id, test_name, prompt_text, essay_text, source_url FROM writing_submissions
        WHERE task_type = ? ORDER BY CASE WHEN status = 'graded' THEN 1 ELSE 0 END ASC, id DESC;
        """
        var foundId: Int64?
        try conn.forEachRow(sql, bind: { bindText($0, index: 1, value: draft.taskType.rawValue) }) { stmt in
            guard foundId == nil else { return }
            let r = SQLiteRow(stmt: stmt)
            guard Self.canonicalWritingComparisonText(r.str(3)) == inEssay else { return }
            let rowQId = Self.extractKoolearnWritingQuestionId(from: r.str(4))
            if let iq = inQId, let eq = rowQId, iq != eq { return }
            let hasQMatch = (inQId != nil && rowQId != nil)
            let rowPrompt = Self.canonicalWritingPromptKey(r.str(2))
            let hasPromptMatch = !inPrompt.isEmpty && !rowPrompt.isEmpty
                && (inPrompt == rowPrompt || inPrompt.contains(rowPrompt) || rowPrompt.contains(inPrompt))
            if !inPrompt.isEmpty && !rowPrompt.isEmpty && !hasPromptMatch && !hasQMatch { return }
            let rowTitle = ReviewRecordHierarchy.parseTestIdentity(from: r.str(1), allowWritingTaskStrip: true)
            if let ib = inTitle.bookNumber, let eb = rowTitle.bookNumber, ib != eb { return }
            if let it = inTitle.testNumber, let et = rowTitle.testNumber, it != et { return }
            if inEssay.count < 20 && !hasQMatch && !hasPromptMatch { return }
            foundId = r.i64(0)
        }
        return foundId
    }

    private func fetchSpeakingPersistedRichnessUnlocked(sessionId: Int64, on conn: SQLiteConnection) throws -> PersistedCaptureRichness? {
        let turns = try fetchSpeakingTurnsUnlocked(sessionId: sessionId, on: conn)
        var stamps: [String: PersistedSpeakingTurnStamp] = [:]
        stamps.reserveCapacity(turns.count)
        let ev = CaptureRichnessScore.evaluateSpeakingItems(turns, isCached: isLocalAttachmentPresent) { turn in
            let qU = turn.questionAudioUrl.trimmed
            let qL = turn.questionAudioLocalPath.trimmed
            let uU = turn.userAudioUrl.trimmed
            let uL = turn.userAudioLocalPath.trimmed
            stamps[turn.normalizedMergeKey] = PersistedSpeakingTurnStamp(
                userAudioUrl: uU, userAudioLocalPath: uL, questionAudioUrl: qU, questionAudioLocalPath: qL
            )
            return (turn.part, turn.examinerQuestion, qU, qL, uU, uL)
        }
        return PersistedCaptureRichness(score: ev.score, hasUncachedMedia: ev.hasUncachedMedia, speakingTurnStamps: stamps)
    }

    // MARK: - Transactional Capture Persistence

    @discardableResult
    public func saveCaptureDraft(_ draft: CaptureDraft, allowClearGuessed: Bool = false) throws -> Int64 {
        switch draft {
        case .objectiveTest(let objective): return try saveObjectiveTestCapture(objective, allowClearGuessed: allowClearGuessed)
        case .writing(let writing): return try saveWritingCapture(writing)
        case .speaking(let speaking): return try saveSpeakingCapture(speaking)
        case .snapshot(let snapshot): return try saveRawSnapshot(snapshot)
        }
    }

    private static let insertQuestionItemPrefixSQL = """
    INSERT INTO question_items (
        log_id, q_num, part, question_type, question_text, user_answer, correct_answer, is_correct,
        is_guessed, transcript_excerpt, auto_error_type, group_index, options_json, official_explanation
    ) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
    """
    private static let insertQuestionItemSQL = "\(insertQuestionItemPrefixSQL) ON CONFLICT(log_id, q_num) DO NOTHING;"

    private func bindQuestionItemInsert(
        _ stmt: OpaquePointer, logId: Int64, item: CapturedQuestionDraft, trimExplanation: Bool = false
    ) {
        bindParams(
            stmt, logId, item.qNum, item.part, Self.normalizeStoredQuestionType(item.questionType), item.questionText,
            item.userAnswer, item.correctAnswer, item.isCorrect, item.isGuessed, item.transcriptExcerpt, item.autoErrorType,
            item.groupIndex, item.optionsJSON, trimExplanation ? item.officialExplanation.trimmed : item.officialExplanation
        )
    }

    @discardableResult
    private func saveObjectiveTestCapture(_ draft: CapturedObjectiveTestDraft, allowClearGuessed: Bool = false) throws -> Int64 {
        guard draft.skill == .listening || draft.skill == .reading else {
            throw DatabaseError.invalidData("Objective test capture only supports listening or reading.")
        }
        let preparedItems: [CapturedQuestionDraft] = draft.skill == .listening
            ? ErrorClassifier.classifyDrafts(draft.items)
            : draft.items.map { item in
                var copy = item
                if copy.isCorrect { copy.autoErrorType = copy.isGuessed ? ReadingErrorType.guessedLucky.rawValue : "" }
                else if copy.autoErrorType.trimmed.isEmpty { copy.autoErrorType = ReadingErrorType.needsReview.rawValue }
                return copy
            }

        var breakdown = draft.partBreakdown
        if breakdown.isEmpty && !preparedItems.isEmpty {
            for part in 1...(draft.skill == .listening ? 4 : 3) {
                let partItems = preparedItems.filter { $0.part == part }
                if !partItems.isEmpty { breakdown["p\(part)"] = partItems.filter(\.isCorrect).count }
            }
        }
        let breakdownJSON = LenientJSON.encodeJSON(breakdown, fallback: "{}")
        let totalQuestions = draft.totalQuestions > 0 ? draft.totalQuestions : preparedItems.count
        let sanitizedBand = DataDomainUtil.clampedBand(draft.bandScore)
        let persistedBand: Double? = (totalQuestions > 0 && totalQuestions < BandCalculator.fullTestMinimumQuestions) ? nil : sanitizedBand
        let practicedDate = draft.practicedDate.trimmed.isEmpty ? DateFormatting.todayISODate() : draft.practicedDate
        let fp = draft.captureFingerprint.trimmed

        let writeDomains: CacheDomain = [.objectiveLogs, .questionItems, .materials, .dashboard]
        return try performWrite(invalidating: writeDomains, invalidateAttachments: true) { conn in
            try inTransaction(on: conn) {
                if let existingLogId = try findIdByFingerprintUnlocked(table: "practice_logs", fingerprint: fp, on: conn) {
                    try mergeObjectiveTestIntoExistingLogUnlocked(
                        logId: existingLogId, draft: draft, preparedItems: preparedItems, totalQuestions: totalQuestions,
                        persistedBandScore: persistedBand, breakdownJSON: breakdownJSON, allowClearGuessed: allowClearGuessed, on: conn
                    )
                    return existingLogId
                }
                let logSQL = """
                INSERT INTO practice_logs (practiced_date, skill, source_site, test_name, duration_min, raw_score, band_score,
                    total_questions, part_breakdown_json, criteria_json, notes, capture_fingerprint, source_url)
                VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, '{}', ?, ?, ?);
                """
                try conn.exec(logSQL) {
                    bindParams(
                        $0, practicedDate, draft.skill.rawValue, draft.sourceSite, draft.testName, draft.durationMin,
                        draft.rawScore, persistedBand, totalQuestions, breakdownJSON, draft.notes, fp, draft.sourceUrl.trimmed
                    )
                }
                let logId = sqlite3_last_insert_rowid(conn.handle)
                try conn.execBatch(Self.insertQuestionItemSQL, items: preparedItems) { bindQuestionItemInsert($0, logId: logId, item: $1) }
                try upsertPracticeMaterialsUnlocked(logId: logId, materials: draft.materials, on: conn)
                return logId
            }
        }
    }

    private func mergeObjectiveTestIntoExistingLogUnlocked(
        logId: Int64, draft: CapturedObjectiveTestDraft, preparedItems: [CapturedQuestionDraft],
        totalQuestions: Int, persistedBandScore: Double?, breakdownJSON: String,
        allowClearGuessed: Bool, on conn: SQLiteConnection
    ) throws {
        let headerSQL = """
            SELECT test_name, duration_min, raw_score, band_score, total_questions,
                   part_breakdown_json, notes, source_url FROM practice_logs WHERE id = ?;
            """
        let h = try conn.queryOne(headerSQL, bind: { sqlite3_bind_int64($0, 1, logId) }) { stmt in
            let r = SQLiteRow(stmt: stmt)
            return (testName: r.str(0), duration: r.optInt(1), rawScore: r.optInt(2), bandScore: r.optDbl(3),
                    totalQuestions: r.i(4), breakdownJSON: r.str(5), notes: r.str(6), sourceUrl: r.str(7))
        } ?? (
            testName: "", duration: nil, rawScore: nil, bandScore: nil, totalQuestions: 0, breakdownJSON: "{}", notes: "", sourceUrl: ""
        )

        let incomingCovers = totalQuestions >= h.totalQuestions && (totalQuestions > 0 || h.totalQuestions == 0)
        let resolvedBand: Double? = incomingCovers
            ? (totalQuestions >= BandCalculator.fullTestMinimumQuestions ? (persistedBandScore ?? h.bandScore) : persistedBandScore)
            : h.bandScore
        let resolvedBreakdown = (incomingCovers && breakdownJSON.trimmed != "{}") || h.breakdownJSON.trimmed.isEmpty
            ? breakdownJSON : h.breakdownJSON
        let resolvedNotes = (h.notes.trimmed.isEmpty || (allowClearGuessed && !draft.notes.trimmed.isEmpty)) ? draft.notes : h.notes
        let trimmedUrl = draft.sourceUrl.trimmed
        let resolvedUrl = (h.sourceUrl.trimmed.isEmpty && !trimmedUrl.isEmpty) ? trimmedUrl : h.sourceUrl

        let updateLogSQL = """
        UPDATE practice_logs SET test_name = ?, duration_min = ?, raw_score = ?, band_score = ?,
            total_questions = ?, part_breakdown_json = ?, notes = ?, source_url = ? WHERE id = ?;
        """
        try conn.exec(updateLogSQL) {
            bindParams(
                $0, Self.pickRicherTitle(existing: h.testName, incoming: draft.testName), draft.durationMin ?? h.duration,
                incomingCovers ? draft.rawScore : h.rawScore, resolvedBand, incomingCovers ? totalQuestions : h.totalQuestions,
                resolvedBreakdown, resolvedNotes, resolvedUrl, logId
            )
        }

        let guessedClause = allowClearGuessed
            ? """
            is_guessed = CASE WHEN is_correct = 1 THEN excluded.is_guessed ELSE 0 END,
            auto_error_type = CASE
                WHEN is_correct = 1 AND excluded.is_guessed = 0 AND auto_error_type = 'guessed_lucky' THEN ''
                WHEN is_correct = 1 AND excluded.is_guessed = 1 AND TRIM(auto_error_type) = '' THEN 'guessed_lucky'
                WHEN TRIM(auto_error_type) = '' THEN excluded.auto_error_type ELSE auto_error_type END,
            agy_error_type = CASE WHEN is_correct = 1 AND excluded.is_guessed = 0 AND agy_error_type = 'guessed_lucky' THEN ''
                ELSE agy_error_type END
            """
            : """
            is_guessed = CASE WHEN is_guessed = 1 OR (is_correct = 1 AND excluded.is_guessed = 1) THEN 1 ELSE 0 END,
            auto_error_type = CASE WHEN TRIM(auto_error_type) = '' THEN excluded.auto_error_type ELSE auto_error_type END
            """
        let upsertItemSQL = """
        \(Self.insertQuestionItemPrefixSQL)
        ON CONFLICT(log_id, q_num) DO UPDATE SET
            part = CASE WHEN excluded.part > 0 THEN excluded.part ELSE part END,
            question_type = CASE
                WHEN TRIM(question_type) = '' AND TRIM(excluded.question_type) != '' THEN excluded.question_type
                WHEN LOWER(TRIM(question_type)) IN ('listening_gap_filling', 'reading_gap_filling')
                     AND TRIM(excluded.question_type) != '' THEN excluded.question_type
                WHEN LOWER(TRIM(question_type)) = 'gap_fill' AND TRIM(excluded.question_type) != ''
                     AND LOWER(TRIM(excluded.question_type)) NOT IN ('gap_fill', 'listening_gap_filling', 'reading_gap_filling')
                     THEN excluded.question_type
                WHEN LOWER(TRIM(question_type)) = 'mcq' AND LOWER(TRIM(excluded.question_type)) = 'multi_mcq'
                     THEN excluded.question_type
                ELSE question_type END,
            question_text = CASE WHEN TRIM(question_text) = '' THEN excluded.question_text ELSE question_text END,
            transcript_excerpt = CASE WHEN TRIM(transcript_excerpt) = '' THEN excluded.transcript_excerpt ELSE transcript_excerpt END,
            group_index = COALESCE(group_index, excluded.group_index),
            options_json = CASE WHEN TRIM(options_json) IN ('', '[]') AND TRIM(excluded.options_json) NOT IN ('', '[]')
                THEN excluded.options_json ELSE options_json END,
            official_explanation = CASE WHEN TRIM(official_explanation) = '' AND TRIM(excluded.official_explanation) != ''
                THEN excluded.official_explanation ELSE official_explanation END,
            \(guessedClause);
        """
        try conn.execBatch(upsertItemSQL, items: preparedItems) {
            bindQuestionItemInsert($0, logId: logId, item: $1, trimExplanation: true)
        }
        try upsertPracticeMaterialsUnlocked(logId: logId, materials: draft.materials, on: conn)
    }

    @discardableResult
    public func saveWritingCapture(_ draft: CapturedWritingDraft) throws -> Int64 {
        let fp = draft.captureFingerprint.trimmed
        let storedImage = DataDomainUtil.nonEmpty(draft.imagePath) ?? draft.imageUrl.trimmed
        let trimmedUrl = draft.sourceUrl.trimmed
        let incomingExtras = Self.normalizeExtraWritingImages(
            localPaths: draft.extraImagePaths, remoteUrls: draft.extraImageUrls, excludingPrimary: storedImage
        )

        return try performWrite(invalidating: [.writing, .dashboard], invalidateAttachments: true) { conn in
            try inTransaction(on: conn) {
                let matchedId = try findIdByFingerprintUnlocked(table: "writing_submissions", fingerprint: fp, on: conn)
                    ?? findDuplicateWritingSubmissionIdUnlocked(for: draft, on: conn)
                if let existingId = matchedId,
                   let ex = try conn.queryOne(
                       "SELECT \(Self.writingSubmissionSelectColumnsSQL) FROM writing_submissions WHERE id = ?;",
                       bind: { bindParams($0, existingId) }, map: { readWritingSubmissionRow($0) }
                   )
                {
                    let hasAgyReview = ex.status == .graded || ex.bandOverall != nil || DataDomainUtil.nonEmpty(ex.gradedAt) != nil
                        || !ex.feedbackMd.trimmed.isEmpty || ex.reviewJSON != "{}"
                    var testName = ex.rawStoredTestName
                    var prompt = ex.promptText
                    var essay = ex.essayText
                    var wordCount = ex.wordCount
                    var durationSec = ex.durationSec
                    if !hasAgyReview {
                        testName = Self.pickRicherTitle(existing: ex.rawStoredTestName, incoming: draft.testName)
                        let inPT = draft.promptText.trimmed
                        let exPT = ex.promptText.trimmed
                        let inPK = Self.canonicalWritingPromptKey(inPT)
                        if !inPK.isEmpty && inPK == Self.canonicalWritingPromptKey(exPT) {
                            let inP = Self.writingParagraphCount(inPT)
                            let exP = Self.writingParagraphCount(exPT)
                            if (inP != exP && inP > exP) || (inP == exP && inPT.count >= exPT.count) { prompt = draft.promptText }
                        } else if !inPT.isEmpty && inPT.count >= exPT.count {
                            prompt = draft.promptText
                        }
                        let inET = draft.essayText.trimmed
                        let exET = ex.essayText.trimmed
                        let inCanon = Self.canonicalWritingComparisonText(inET)
                        let inWords = draft.wordCount > 0
                            ? draft.wordCount : inET.split(whereSeparator: { $0.isWhitespace || $0.isNewline }).count
                        if !inCanon.isEmpty && inCanon == Self.canonicalWritingComparisonText(exET) {
                            if Self.writingParagraphCount(inET) > Self.writingParagraphCount(exET) {
                                essay = draft.essayText
                                wordCount = inWords
                            } else if ex.wordCount <= 0 { wordCount = draft.wordCount }
                        } else if !inET.isEmpty && (exET.isEmpty || inET.count >= exET.count || inET.count >= 20
                            || (exET.count < 40 && inET.count * 2 >= exET.count))
                        {
                            essay = draft.essayText
                            wordCount = inWords
                        }
                        durationSec = max(draft.durationSec, ex.durationSec)
                    }
                    let exImg = ex.imagePath.trimmed
                    let imagePath = (!storedImage.isEmpty && (!Self.isRemoteURL(storedImage) || exImg.isEmpty || Self.isRemoteURL(exImg)))
                        ? storedImage : ex.imagePath
                    let mergedExtras = Self.mergeExtraWritingImages(
                        existing: ex.extraImagePaths, incoming: incomingExtras, excludingPrimary: imagePath
                    )
                    let sourceUrl = (ex.sourceUrl.trimmed.isEmpty && !trimmedUrl.isEmpty) ? trimmedUrl : ex.sourceUrl
                    let updateSQL = """
                    UPDATE writing_submissions SET test_name = ?, prompt_text = ?, image_path = ?, extra_image_paths_json = ?,
                        essay_text = ?, word_count = ?, duration_sec = ?, source_url = ? WHERE id = ?;
                    """
                    try conn.exec(updateSQL) {
                        bindParams(
                            $0, testName, prompt, imagePath, WritingSubmission.encodeExtraImagePaths(mergedExtras),
                            essay, wordCount, durationSec, sourceUrl, existingId
                        )
                    }
                    return existingId
                }
                let insertSQL = """
                INSERT INTO writing_submissions (task_type, test_name, prompt_text, image_path, extra_image_paths_json,
                    essay_text, word_count, duration_sec, status, capture_fingerprint, source_url)
                VALUES (?, ?, ?, ?, ?, ?, ?, ?, 'submitted', ?, ?);
                """
                try conn.exec(insertSQL) {
                    bindParams(
                        $0, draft.taskType.rawValue, draft.testName, draft.promptText, storedImage,
                        WritingSubmission.encodeExtraImagePaths(incomingExtras), draft.essayText,
                        draft.wordCount, draft.durationSec, fp, trimmedUrl
                    )
                }
                return sqlite3_last_insert_rowid(conn.handle)
            }
        }
    }

    private static func normalizeExtraWritingImages(
        localPaths: [String], remoteUrls: [String], excludingPrimary primary: String
    ) -> [String] {
        var seen = Set<String>()
        if let p = DataDomainUtil.nonEmpty(primary) { seen.insert(p) }
        var results: [String] = []
        for idx in 0..<max(localPaths.count, remoteUrls.count) {
            let local = idx < localPaths.count ? localPaths[idx].trimmed : ""
            let remote = idx < remoteUrls.count ? remoteUrls[idx].trimmed : ""
            let candidate = !local.isEmpty ? local : remote
            if !candidate.isEmpty, seen.insert(candidate).inserted { results.append(candidate) }
        }
        return results
    }

    private static func mergeExtraWritingImages(existing: [String], incoming: [String], excludingPrimary primary: String) -> [String] {
        let exLocals = existing.filter { !isRemoteURL($0) }
        let inLocals = incoming.filter { !isRemoteURL($0) }
        let chosen: [String]
        if !inLocals.isEmpty
            && (inLocals.count > exLocals.count || (inLocals.count == exLocals.count && incoming.count >= existing.count))
        {
            chosen = incoming
        } else if !exLocals.isEmpty {
            chosen = existing + inLocals
        } else if !incoming.isEmpty && incoming.count >= existing.count {
            chosen = incoming
        } else {
            chosen = existing
        }
        return normalizeExtraWritingImages(localPaths: chosen, remoteUrls: [], excludingPrimary: primary)
    }

    private static func deriveSpeakingPartScope(parts: Set<Int>, fallback: String = "") -> String {
        switch parts.filter({ (1...3).contains($0) }).sorted() {
        case [1]: return "part1"
        case [2]: return "part2"
        case [3]: return "part3"
        case [1, 2]: return "part1_2"
        case [2, 3]: return "part2_3"
        case [1, 3]: return "part1_3"
        case [1, 2, 3]: return "full"
        default: return fallback.trimmed
        }
    }

    private static func normalizeSpeakingQuestionMatchText(_ raw: String) -> String {
        DataDomainUtil.collapseWhitespace(raw).lowercased()
    }

    private func upsertSpeakingCaptureTurnsUnlocked(
        sessionId: Int64, existingTurns: [SpeakingTurn], questions: [CapturedSpeakingQuestionDraft], on conn: SQLiteConnection
    ) throws -> (parts: Set<Int>, totalAudioSec: Double) {
        let exByKey = Self.indexSpeakingTurnsByKey(existingTurns)
        var allParts = Set(existingTurns.map(\.part))
        var totalSec = 0.0
        var touchedIds = Set<Int64>()
        func keepOrFill(_ existing: String?, _ incoming: String) -> String {
            existing.flatMap { $0.trimmed.isEmpty ? nil : $0 } ?? incoming
        }
        func keepOrLocal(_ existing: String?, _ incoming: String) -> String {
            guard let existing else { return incoming }
            let ex = existing.trimmed
            return (!incoming.isEmpty && (ex.isEmpty || Self.isRemoteURL(ex))) ? incoming : existing
        }
        try conn.execBatch(Self.upsertSpeakingTurnSQL, items: questions) { stmt, q in
            let part = min(3, max(1, q.part))
            let order = max(1, q.turnOrder)
            allParts.insert(part)
            let inKey = q.sourceQuestionKey.trimmed
            let inQ = q.examinerQuestion.trimmed
            let inQU = q.questionAudioUrl.trimmed
            let inQL = q.questionAudioLocalPath.trimmed
            let inUU = q.userAudioUrl.trimmed
            let inUL = q.userAudioLocalPath.trimmed
            let inTr = q.userTranscript.trimmed
            let inRec = DataDomainUtil.nonEmpty(q.recordedAt)
            let ex = existingTurns.isEmpty ? nil : Self.matchExistingSpeakingTurn(
                in: existingTurns, byKey: exByKey, key: inKey, part: part, order: order, question: inQ
            )
            var changed = false
            if let ex {
                touchedIds.insert(ex.id)
                let exStamp = PersistedSpeakingTurnStamp(
                    userAudioUrl: ex.userAudioUrl, userAudioLocalPath: ex.userAudioLocalPath,
                    questionAudioUrl: ex.questionAudioUrl, questionAudioLocalPath: ex.questionAudioLocalPath
                )
                changed = exStamp.hasUserAudioChanged(comparedTo: PersistedSpeakingTurnStamp(
                    userAudioUrl: inUU, userAudioLocalPath: inUL, questionAudioUrl: inQU, questionAudioLocalPath: inQL
                ))
            }
            let mergedQ = ex.map {
                (!inQ.isEmpty && ($0.examinerQuestion.trimmed.isEmpty || inQ.count > $0.examinerQuestion.trimmed.count))
                    ? inQ : $0.examinerQuestion
            } ?? inQ
            let uDur = changed ? q.userAudioDurationSec : (ex?.userAudioDurationSec ?? q.userAudioDurationSec)
            totalSec += (uDur ?? 0.0)
            bindParams(
                stmt, ex?.id, sessionId, ex?.part ?? part, ex?.turnOrder ?? order,
                keepOrFill(ex?.sourceQuestionKey, inKey), mergedQ,
                keepOrFill(ex?.questionAudioUrl, inQU), keepOrLocal(ex?.questionAudioLocalPath, inQL),
                ex?.questionAudioDurationSec ?? q.questionAudioDurationSec
            )
            bindParams(
                stmt, startingAt: 10,
                changed ? (!inUU.isEmpty ? inUU : (ex?.userAudioUrl ?? "")) : keepOrFill(ex?.userAudioUrl, inUU),
                changed ? inUL : keepOrLocal(ex?.userAudioLocalPath, inUL), uDur,
                changed ? inTr : keepOrFill(ex?.userTranscript, inTr),
                changed ? "" : (ex?.turnFeedback ?? ""), changed ? "{}" : (ex?.analysisJSON ?? "{}"),
                ex?.modelAnswerText ?? "", ex?.modelAnswerAudioLocalPath ?? "", ex?.modelAnswerAudioDurationSec,
                changed ? (inRec ?? ex?.recordedAt) : (ex?.recordedAt ?? inRec)
            )
        }
        for t in existingTurns where !touchedIds.contains(t.id) { totalSec += (t.userAudioDurationSec ?? 0.0) }
        return (allParts, totalSec)
    }

    @discardableResult
    public func saveSpeakingCapture(_ draft: CapturedSpeakingDraft) throws -> Int64 {
        let fp = draft.captureFingerprint.trimmed
        let trimmedUrl = draft.sourceUrl.trimmed
        let topicTitle = DataDomainUtil.nonEmpty(draft.topicTitle) ?? "口语练习"
        let sourceSite = DataDomainUtil.nonEmpty(draft.sourceSite) ?? "web"
        let practicedDate = DataDomainUtil.nonEmpty(draft.practicedDate) ?? DateFormatting.todayISODate()
        let incomingParts = Set(draft.questions.map(\.part)).filter { (1...3).contains($0) }
        let partScope = DataDomainUtil.nonEmpty(draft.partScope) ?? Self.deriveSpeakingPartScope(parts: incomingParts)
        func ceilMinutes(_ sec: Double) -> Int { sec > 0 ? max(1, Int((sec / 60.0).rounded(.up))) : 0 }
        let estDurationMin = (draft.durationMin.flatMap { $0 > 0 ? $0 : nil })
            ?? ceilMinutes(draft.questions.reduce(0.0) { $0 + ($1.userAudioDurationSec ?? 0.0) })

        return try performWrite(invalidating: [.speaking, .dashboard], invalidateAttachments: true) { conn in
            try inTransaction(on: conn) {
                if let exSessId = try findIdByFingerprintUnlocked(table: "speaking_sessions", fingerprint: fp, on: conn),
                   let exSess = try fetchSpeakingSessionUnlocked(id: exSessId, on: conn)
                {
                    let exTurns = try fetchSpeakingTurnsUnlocked(sessionId: exSessId, on: conn)
                    let merged = try upsertSpeakingCaptureTurnsUnlocked(
                        sessionId: exSessId, existingTurns: exTurns, questions: draft.questions, on: conn
                    )
                    let resolvedTitle = (exSess.status == .graded && !exSess.topicTitle.trimmed.isEmpty)
                        ? exSess.topicTitle : Self.pickRicherTitle(existing: exSess.topicTitle, incoming: topicTitle)
                    let resolvedScope = Self.deriveSpeakingPartScope(
                        parts: merged.parts, fallback: exSess.partScope.isEmpty ? partScope : exSess.partScope
                    )
                    let resolvedUrl = (exSess.sourceUrl.trimmed.isEmpty && !trimmedUrl.isEmpty) ? trimmedUrl : exSess.sourceUrl
                    let updateSessSQL = """
                    UPDATE speaking_sessions SET topic_title = ?, part_scope = ?, duration_min = ?, source_url = ?,
                        updated_at = datetime('now', 'localtime') WHERE id = ?;
                    """
                    try conn.exec(updateSessSQL) {
                        bindParams(
                            $0, resolvedTitle, resolvedScope,
                            max(exSess.durationMin, max(estDurationMin, ceilMinutes(merged.totalAudioSec))),
                            resolvedUrl, exSessId
                        )
                    }
                    return exSessId
                }

                let insertSessSQL = """
                INSERT INTO speaking_sessions (practiced_date, topic_title, part_scope, duration_min, status, band_overall,
                    fc_score, lr_score, gra_score, p_score, summary_md, review_json, source_site, capture_fingerprint,
                    source_url, graded_at, updated_at)
                VALUES (?, ?, ?, ?, 'recorded', NULL, NULL, NULL, NULL, NULL, '', '{}', ?, ?, ?, NULL, datetime('now', 'localtime'));
                """
                try conn.exec(insertSessSQL) {
                    bindParams($0, practicedDate, topicTitle, partScope, estDurationMin, sourceSite, fp, trimmedUrl)
                }
                let sessionId = sqlite3_last_insert_rowid(conn.handle)
                _ = try upsertSpeakingCaptureTurnsUnlocked(sessionId: sessionId, existingTurns: [], questions: draft.questions, on: conn)
                return sessionId
            }
        }
    }

    @discardableResult
    public func saveRawSnapshot(_ draft: RawSnapshotDraft) throws -> Int64 {
        func insertSnapshot(on conn: SQLiteConnection) throws -> Int64 {
            try inTransaction(on: conn) {
                let sql = """
                    INSERT INTO raw_captures (source_url, page_title, skill_hint, payload_json, status, linked_log_id)
                    VALUES (?, ?, ?, ?, ?, ?);
                    """
                try conn.exec(sql) {
                    bindParams(
                        $0, draft.sourceUrl, draft.pageTitle, draft.skillHint,
                        draft.payloadJson, draft.status.rawValue, draft.linkedLogId
                    )
                }
                return sqlite3_last_insert_rowid(conn.handle)
            }
        }
        return draft.status == .pending
            ? try performWrite(invalidating: [.rawCaptures, .dashboard], insertSnapshot(on:))
            : try performObservabilityWrite(insertSnapshot(on:))
    }

    // MARK: - Low-Level SQLite Helpers

    private static func isBusyOrLocked(_ rc: Int32) -> Bool {
        let primary = rc & 0xFF
        return primary == SQLITE_BUSY || primary == SQLITE_LOCKED
    }

    private static func sleepForBusyRetry(attempt: Int) {
        let base = busyRetryBaseMicros << UInt32(min(max(0, attempt), 6))
        usleep(base + UInt32.random(in: 0...(base / 2)))
    }

    internal static func stepWithRetryStatic(_ stmt: OpaquePointer, resetOnRetry: Bool = false) -> Int32 {
        var attempt = 0
        while true {
            let rc = sqlite3_step(stmt)
            if isBusyOrLocked(rc) && attempt < maxBusyRetries {
                if resetOnRetry { sqlite3_reset(stmt) }
                sleepForBusyRetry(attempt: attempt)
                attempt += 1
                continue
            }
            return rc
        }
    }

    @inline(__always)
    internal func stepWithRetry(_ stmt: OpaquePointer) -> Int32 { Self.stepWithRetryStatic(stmt) }

    internal func inTransaction<T>(on conn: SQLiteConnection, _ body: () throws -> T) throws -> T {
        let depth = conn.transactionDepth
        let sp = "sp_\(depth)"
        if depth == 0 { try conn.beginImmediate() } else { try executeRaw("SAVEPOINT \(sp);", on: conn) }
        conn.transactionDepth = depth + 1
        defer { conn.transactionDepth = depth }
        do {
            let value = try body()
            if depth == 0 { try conn.commitTransaction() } else { try executeRaw("RELEASE SAVEPOINT \(sp);", on: conn) }
            return value
        } catch {
            if depth == 0 { if sqlite3_get_autocommit(conn.handle) == 0 { try? conn.rollbackTransaction() } }
            else { try? executeRaw("ROLLBACK TO SAVEPOINT \(sp); RELEASE SAVEPOINT \(sp);", on: conn) }
            throw error
        }
    }

    private func inReadTransaction<T>(on conn: SQLiteConnection, _ body: () throws -> T) throws -> T {
        if conn.transactionDepth > 0 { return try body() }
        try conn.beginDeferred()
        conn.transactionDepth = 1
        defer { conn.transactionDepth = 0 }
        do {
            let value = try body()
            if sqlite3_get_autocommit(conn.handle) == 0 { try conn.commitTransaction() }
            return value
        } catch {
            if sqlite3_get_autocommit(conn.handle) == 0 { try? conn.rollbackTransaction() }
            throw error
        }
    }

    private func executeRaw(_ sql: String, on conn: SQLiteConnection) throws {
        var attempt = 0
        while true {
            var errMsg: UnsafeMutablePointer<CChar>?
            let rc = sqlite3_exec(conn.handle, sql, nil, nil, &errMsg)
            if rc == SQLITE_OK { return }
            let message = errMsg.map { String(cString: $0) } ?? conn.lastErrorMessage()
            if let errMsg { sqlite3_free(errMsg) }
            if Self.isBusyOrLocked(rc) && attempt < Self.maxBusyRetries {
                Self.sleepForBusyRetry(attempt: attempt)
                attempt += 1
                continue
            }
            throw DatabaseError.executionFailed(sql: sql, message: message)
        }
    }

    private func querySingleInt64(_ sql: String, on conn: SQLiteConnection, cacheable: Bool = true) throws -> Int64? {
        try conn.queryOne(sql, cacheable: cacheable) { sqlite3_column_int64($0, 0) }
    }

    private static func columnsHaveEqualBytes(_ stmt: OpaquePointer, lhs: Int32, rhs: Int32) -> Bool {
        guard let p1 = sqlite3_column_text(stmt, lhs), let p2 = sqlite3_column_text(stmt, rhs) else { return false }
        let n1 = Int(sqlite3_column_bytes(stmt, lhs))
        return n1 == Int(sqlite3_column_bytes(stmt, rhs)) && (n1 == 0 || memcmp(p1, p2, n1) == 0)
    }

    /// Zero-allocation 1-slot cache for monotonic/repeated timestamp columns (inline register words for 19-byte timestamps).
    private struct LastUTF8StringCache {
        private var w0: UInt64 = 0
        private var w1: UInt64 = 0
        private var wTail: UInt32 = 0
        private var isInline19 = false
        private var hasValue = false
        private var lastBytes: [UInt8] = []
        private var lastValue = ""

        var currentValue: String? { hasValue ? lastValue : nil }

        @inline(__always)
        private static func load19(_ ptr: UnsafePointer<UInt8>) -> (UInt64, UInt64, UInt32) {
            let r = UnsafeRawPointer(ptr)
            return (
                r.loadUnaligned(as: UInt64.self),
                r.loadUnaligned(fromByteOffset: 8, as: UInt64.self),
                r.loadUnaligned(fromByteOffset: 15, as: UInt32.self)
            )
        }

        @inline(__always)
        private func matchesLastBytes(_ ptr: UnsafePointer<UInt8>, count: Int) -> Bool {
            guard count == lastBytes.count else { return false }
            return count == 0 || lastBytes.withUnsafeBufferPointer { $0.baseAddress.map { memcmp(ptr, $0, count) == 0 } ?? false }
        }

        mutating func columnString(_ stmt: OpaquePointer, index: Int32) -> String { columnStringWithCompare(stmt, index: index).value }

        func matchesColumn(_ stmt: OpaquePointer, index: Int32) -> Bool {
            guard hasValue else { return false }
            guard let ptr = sqlite3_column_text(stmt, index) else { return !isInline19 && lastBytes.isEmpty }
            let n = Int(sqlite3_column_bytes(stmt, index))
            if isInline19 {
                guard n == 19 else { return false }
                let (n0, n1, nT) = Self.load19(ptr)
                return n0 == w0 && n1 == w1 && nT == wTail
            }
            return matchesLastBytes(ptr, count: n)
        }

        @inline(__always)
        private mutating func store(_ val: String, inline19: Bool, cmp: Int? = nil) -> (String, Int) {
            let order = cmp ?? (hasValue ? (val == lastValue ? 0 : (val > lastValue ? 1 : -1)) : 0)
            isInline19 = inline19
            lastValue = val
            hasValue = true
            return (val, order)
        }

        mutating func columnStringWithCompare(_ stmt: OpaquePointer, index: Int32) -> (value: String, cmpPrev: Int) {
            guard let p = sqlite3_column_text(stmt, index), case let n = Int(sqlite3_column_bytes(stmt, index)), n > 0 else {
                if hasValue && !isInline19 && lastBytes.isEmpty { return ("", 0) }
                lastBytes.removeAll(keepingCapacity: true)
                return store("", inline19: false, cmp: hasValue ? -1 : 0)
            }
            if n == 19 {
                let (n0, n1, nT) = Self.load19(p)
                if hasValue && isInline19 && n0 == w0 && n1 == w1 && nT == wTail { return (lastValue, 0) }
                let created = String(decoding: UnsafeBufferPointer(start: p, count: 19), as: UTF8.self)
                let cmp: Int? = (hasValue && isInline19)
                    ? (n0 != w0 ? (n0.bigEndian > w0.bigEndian ? 1 : -1)
                       : (n1 != w1 ? (n1.bigEndian > w1.bigEndian ? 1 : -1) : (nT.bigEndian > wTail.bigEndian ? 1 : -1)))
                    : nil
                w0 = n0
                w1 = n1
                wTail = nT
                return store(created, inline19: true, cmp: cmp)
            }
            if hasValue && !isInline19 && matchesLastBytes(p, count: n) { return (lastValue, 0) }
            let buf = UnsafeBufferPointer(start: p, count: n)
            lastBytes.removeAll(keepingCapacity: true)
            lastBytes.append(contentsOf: buf)
            return store(String(decoding: buf, as: UTF8.self), inline19: false)
        }
    }

    /// Open-addressed, unaligned 64-bit word-hashed per-scan interner with L1-cache-resident flat byte arena.
    private struct FastSourceTestPool {
        private var entries: [(raw: String, trimmed: String, offset: Int, len: Int)] = [("", "", 0, 0)]
        private var byteArena: [UInt8] = []
        private var table: [Int] = Array(repeating: -1, count: 128)
        private var mask = 127
        private(set) var hasUntrimmedEntry = false

        init() {
            entries.reserveCapacity(64)
            byteArena.reserveCapacity(1536)
        }

        var count: Int { entries.count }
        func trimmedValue(forId id: Int) -> String { entries[id].trimmed }

        private static func hashBytes(_ ptr: UnsafePointer<UInt8>, count: Int) -> UInt64 {
            let raw = UnsafeRawPointer(ptr)
            var h = UInt64(count) &* 0x9E3779B97F4A7C15
            if count >= 8 {
                h ^= raw.loadUnaligned(as: UInt64.self) &* 0xBF58476D1CE4E5B9
                h ^= raw.loadUnaligned(fromByteOffset: count - 8, as: UInt64.self) &* 0x94D049BB133111EB
                if count > 16 {
                    h ^= raw.loadUnaligned(fromByteOffset: (count - 8) >> 1, as: UInt64.self) &* 0xD6E8FEB86659FD93
                    for off in stride(from: 8, to: count - 16, by: 8) {
                        h = (h ^ raw.loadUnaligned(fromByteOffset: off, as: UInt64.self)) &* 0x9E3779B97F4A7C15
                    }
                }
            } else {
                var acc: UInt64 = 0
                for i in 0..<count { acc = (acc << 8) | UInt64(ptr[i]) }
                h ^= acc &* 0xBF58476D1CE4E5B9
            }
            h = (h ^ (h >> 30)) &* 0xBF58476D1CE4E5B9
            return h ^ (h >> 27)
        }

        private mutating func rehash() {
            let newMask = table.count * 2 - 1
            var newTable = Array(repeating: -1, count: newMask + 1)
            byteArena.withUnsafeBufferPointer { buf in
                guard let base = buf.baseAddress else { return }
                for id in 1..<entries.count {
                    let e = entries[id]
                    var slot = Int(Self.hashBytes(base.advanced(by: e.offset), count: e.len) & UInt64(newMask))
                    while newTable[slot] != -1 { slot = (slot + 1) & newMask }
                    newTable[slot] = id
                }
            }
            table = newTable
            mask = newMask
        }

        mutating func intern(_ stmt: OpaquePointer, index: Int32) -> (value: String, id: Int, isNew: Bool) {
            guard let ptr = sqlite3_column_text(stmt, index), case let n = Int(sqlite3_column_bytes(stmt, index)), n > 0 else {
                return ("", 0, false)
            }
            let h = Self.hashBytes(ptr, count: n)
            var slot = Int(h & UInt64(mask))
            let hitId: Int = byteArena.withUnsafeBufferPointer { arena in
                while true {
                    let id = table[slot]
                    if id == -1 { return -1 }
                    let e = entries[id]
                    if e.len == n, let base = arena.baseAddress, memcmp(base.advanced(by: e.offset), ptr, n) == 0 { return id }
                    slot = (slot + 1) & mask
                }
            }
            if hitId >= 0 { return (entries[hitId].raw, hitId, false) }
            if entries.count * 2 >= table.count {
                rehash()
                slot = Int(h & UInt64(mask))
                while table[slot] != -1 { slot = (slot + 1) & mask }
            }
            let rawBuf = UnsafeBufferPointer(start: ptr, count: n)
            let rawStr = String(decoding: rawBuf, as: UTF8.self)
            let untrimmed = ptr[0] == 0x20 || ptr[n - 1] == 0x20
            if untrimmed { hasUntrimmedEntry = true }
            let newId = entries.count
            entries.append((rawStr, untrimmed ? DatabaseManager.trimASCIISpaces(rawStr) : rawStr, byteArena.count, n))
            byteArena.append(contentsOf: rawBuf)
            table[slot] = newId
            return (rawStr, newId, true)
        }
    }

    fileprivate static func logWarning(_ message: String) {
        if let data = ("[IELTSData] \(message)\n").data(using: .utf8) { try? FileHandle.standardError.write(contentsOf: data) }
    }

    private static let speakingSessionsBodySQL = """
        id INTEGER PRIMARY KEY AUTOINCREMENT,
        practiced_date TEXT NOT NULL, topic_title TEXT NOT NULL, part_scope TEXT NOT NULL DEFAULT '',
        duration_min INTEGER DEFAULT 0, status TEXT NOT NULL DEFAULT 'graded' CHECK (status IN ('recorded','graded')),
        band_overall REAL, fc_score REAL, lr_score REAL, gra_score REAL, p_score REAL,
        summary_md TEXT DEFAULT '', review_json TEXT NOT NULL DEFAULT '{}',
        source_site TEXT NOT NULL DEFAULT 'agy_voice', capture_fingerprint TEXT NOT NULL DEFAULT '',
        source_url TEXT NOT NULL DEFAULT '', graded_at TEXT,
        created_at TEXT NOT NULL DEFAULT (datetime('now', 'localtime')),
        updated_at TEXT NOT NULL DEFAULT (datetime('now', 'localtime'))
    """

    private static let practiceLogsBodySQL = """
        id INTEGER PRIMARY KEY AUTOINCREMENT,
        practiced_date TEXT NOT NULL, skill TEXT NOT NULL CHECK (skill IN ('listening','reading','writing','speaking')),
        source_site TEXT NOT NULL DEFAULT 'koolearn', test_name TEXT NOT NULL,
        duration_min INTEGER, raw_score INTEGER, band_score REAL,
        total_questions INTEGER NOT NULL DEFAULT 0,
        part_breakdown_json TEXT DEFAULT '{}', criteria_json TEXT DEFAULT '{}', notes TEXT DEFAULT '',
        writing_submission_id INTEGER REFERENCES writing_submissions(id) ON DELETE SET NULL,
        speaking_session_id INTEGER REFERENCES speaking_sessions(id) ON DELETE SET NULL,
        created_at TEXT NOT NULL DEFAULT (datetime('now', 'localtime')),
        capture_fingerprint TEXT NOT NULL DEFAULT '', source_url TEXT NOT NULL DEFAULT ''
    """

    private static let plansBodySQL = """
        id INTEGER PRIMARY KEY AUTOINCREMENT,
        is_active INTEGER NOT NULL DEFAULT 1,
        speaking_focus_json TEXT NOT NULL DEFAULT '{}',
        created_at TEXT NOT NULL DEFAULT (datetime('now', 'localtime'))
    """

    private static let planTasksBodySQL = """
        id INTEGER PRIMARY KEY AUTOINCREMENT,
        plan_id INTEGER NOT NULL REFERENCES plans(id) ON DELETE CASCADE,
        sort_order INTEGER NOT NULL DEFAULT 0, skill TEXT NOT NULL, title TEXT NOT NULL,
        target_path TEXT DEFAULT '', is_done INTEGER NOT NULL DEFAULT 0, done_at TEXT
    """

    private static let schemaSQL = """
    CREATE TABLE IF NOT EXISTS settings (
        key TEXT PRIMARY KEY, value TEXT NOT NULL, updated_at TEXT NOT NULL DEFAULT (datetime('now', 'localtime'))
    );
    CREATE TABLE IF NOT EXISTS writing_submissions (
        id INTEGER PRIMARY KEY AUTOINCREMENT, task_type TEXT NOT NULL CHECK (task_type IN ('task1','task2')),
        test_name TEXT DEFAULT '', prompt_text TEXT NOT NULL, image_path TEXT DEFAULT '',
        extra_image_paths_json TEXT NOT NULL DEFAULT '[]', essay_text TEXT NOT NULL,
        word_count INTEGER NOT NULL, duration_sec INTEGER DEFAULT 0,
        status TEXT NOT NULL DEFAULT 'submitted' CHECK (status IN ('submitted','graded')),
        band_overall REAL, tr_score REAL, cc_score REAL, lr_score REAL, gra_score REAL,
        feedback_md TEXT DEFAULT '', review_json TEXT NOT NULL DEFAULT '{}',
        created_at TEXT NOT NULL DEFAULT (datetime('now', 'localtime')), graded_at TEXT,
        capture_fingerprint TEXT NOT NULL DEFAULT '', source_url TEXT NOT NULL DEFAULT ''
    );
    CREATE TABLE IF NOT EXISTS speaking_sessions (\(speakingSessionsBodySQL));
    CREATE TABLE IF NOT EXISTS practice_logs (\(practiceLogsBodySQL));
    CREATE TABLE IF NOT EXISTS question_items (
        id INTEGER PRIMARY KEY AUTOINCREMENT, log_id INTEGER NOT NULL REFERENCES practice_logs(id) ON DELETE CASCADE,
        q_num INTEGER NOT NULL, part INTEGER NOT NULL, question_type TEXT DEFAULT '', question_text TEXT DEFAULT '',
        user_answer TEXT DEFAULT '', correct_answer TEXT NOT NULL,
        is_correct INTEGER NOT NULL, is_guessed INTEGER NOT NULL DEFAULT 0,
        transcript_excerpt TEXT DEFAULT '', auto_error_type TEXT DEFAULT '',
        agy_error_type TEXT DEFAULT '', agy_diagnosis TEXT DEFAULT '',
        group_index INTEGER, options_json TEXT NOT NULL DEFAULT '[]',
        official_explanation TEXT NOT NULL DEFAULT '', evidence_anchor_json TEXT NOT NULL DEFAULT '{}',
        created_at TEXT NOT NULL DEFAULT (datetime('now', 'localtime'))
    );
    CREATE TABLE IF NOT EXISTS raw_captures (
        id INTEGER PRIMARY KEY AUTOINCREMENT, source_url TEXT NOT NULL, page_title TEXT DEFAULT '',
        skill_hint TEXT DEFAULT '', payload_json TEXT NOT NULL,
        status TEXT NOT NULL DEFAULT 'pending' CHECK (status IN ('pending','parsed','failed')),
        linked_log_id INTEGER REFERENCES practice_logs(id) ON DELETE SET NULL,
        created_at TEXT NOT NULL DEFAULT (datetime('now', 'localtime'))
    );
    CREATE TABLE IF NOT EXISTS speaking_turns (
        id INTEGER PRIMARY KEY AUTOINCREMENT,
        session_id INTEGER NOT NULL REFERENCES speaking_sessions(id) ON DELETE CASCADE,
        part INTEGER NOT NULL CHECK (part IN (1, 2, 3)), turn_order INTEGER NOT NULL,
        source_question_key TEXT NOT NULL DEFAULT '', examiner_question TEXT NOT NULL,
        question_audio_url TEXT NOT NULL DEFAULT '', question_audio_local_path TEXT NOT NULL DEFAULT '',
        question_audio_duration_sec REAL, user_audio_url TEXT NOT NULL DEFAULT '',
        user_audio_local_path TEXT NOT NULL DEFAULT '', user_audio_duration_sec REAL,
        user_transcript TEXT NOT NULL DEFAULT '', turn_feedback TEXT DEFAULT '',
        analysis_json TEXT NOT NULL DEFAULT '{}', model_answer_text TEXT NOT NULL DEFAULT '',
        model_answer_audio_local_path TEXT NOT NULL DEFAULT '', model_answer_audio_duration_sec REAL,
        recorded_at TEXT, created_at TEXT NOT NULL DEFAULT (datetime('now', 'localtime')),
        updated_at TEXT NOT NULL DEFAULT ''
    );
    CREATE INDEX IF NOT EXISTS idx_sturns_session ON speaking_turns(session_id, part, turn_order);
    CREATE TABLE IF NOT EXISTS plans (\(plansBodySQL));
    CREATE TABLE IF NOT EXISTS plan_tasks (\(planTasksBodySQL));
    CREATE TABLE IF NOT EXISTS study_clips (
        id INTEGER PRIMARY KEY AUTOINCREMENT, selected_text TEXT NOT NULL, context_sentence TEXT NOT NULL,
        highlight_start INTEGER NOT NULL DEFAULT 0, highlight_end INTEGER NOT NULL DEFAULT 0,
        note TEXT NOT NULL DEFAULT '', meaning TEXT NOT NULL DEFAULT '',
        priority INTEGER NOT NULL DEFAULT 0 CHECK (priority IN (0, 1, 2, 3)),
        skill TEXT NOT NULL DEFAULT 'reading' CHECK (skill IN ('listening','reading','writing','speaking')),
        source_test TEXT NOT NULL DEFAULT '', source_url TEXT NOT NULL DEFAULT '',
        is_mastered INTEGER NOT NULL DEFAULT 0, mastered_at TEXT,
        recall_streak INTEGER NOT NULL DEFAULT 0, last_recalled_at TEXT,
        created_at TEXT NOT NULL DEFAULT (datetime('now', 'localtime')),
        updated_at TEXT NOT NULL DEFAULT (datetime('now', 'localtime'))
    );
    CREATE INDEX IF NOT EXISTS idx_clips_mastered_date ON study_clips(is_mastered, created_at DESC, id DESC);
    CREATE TABLE IF NOT EXISTS practice_materials (
        id INTEGER PRIMARY KEY AUTOINCREMENT, log_id INTEGER NOT NULL REFERENCES practice_logs(id) ON DELETE CASCADE,
        part INTEGER NOT NULL CHECK (part BETWEEN 1 AND 4), title TEXT NOT NULL DEFAULT '', subtitle TEXT NOT NULL DEFAULT '',
        content_blocks_json TEXT NOT NULL DEFAULT '[]', question_groups_json TEXT NOT NULL DEFAULT '[]',
        audio_url TEXT NOT NULL DEFAULT '', audio_local_path TEXT NOT NULL DEFAULT '', audio_duration_sec REAL,
        created_at TEXT NOT NULL DEFAULT (datetime('now', 'localtime')),
        updated_at TEXT NOT NULL DEFAULT (datetime('now', 'localtime')), UNIQUE(log_id, part)
    );
    CREATE INDEX IF NOT EXISTS idx_materials_log ON practice_materials(log_id, part);
    """ + "\n" + observabilitySchemaSQL

    private static let observabilityIndexSQL = """
    CREATE INDEX IF NOT EXISTS idx_obs_ui_events_ts ON obs_ui_events(ts);
    CREATE INDEX IF NOT EXISTS idx_obs_ui_events_session_ts ON obs_ui_events(session_id, ts);
    CREATE INDEX IF NOT EXISTS idx_obs_ui_events_type_ts ON obs_ui_events(event_type, ts);
    CREATE INDEX IF NOT EXISTS idx_obs_ui_events_entity ON obs_ui_events(entity_type, entity_id);
    CREATE INDEX IF NOT EXISTS idx_obs_audio_spans_log_part ON obs_audio_play_spans(log_id, part_index);
    CREATE INDEX IF NOT EXISTS idx_obs_audio_spans_ts ON obs_audio_play_spans(ts);
    CREATE INDEX IF NOT EXISTS idx_obs_capture_runs_ts ON obs_capture_runs(ts);
    CREATE INDEX IF NOT EXISTS idx_obs_capture_runs_outcome_ts ON obs_capture_runs(outcome, ts);
    CREATE INDEX IF NOT EXISTS idx_obs_capture_runs_fingerprint ON obs_capture_runs(capture_fingerprint);
    CREATE INDEX IF NOT EXISTS idx_obs_capture_runs_raw_capture ON obs_capture_runs(raw_capture_id)
        WHERE raw_capture_id IS NOT NULL;
    CREATE INDEX IF NOT EXISTS idx_obs_perf_samples_kind_metric_ts ON obs_perf_samples(sample_kind, metric_name, ts);
    """

    private static let observabilitySchemaSQL = """
    CREATE TABLE IF NOT EXISTS obs_ui_events (
        id INTEGER PRIMARY KEY AUTOINCREMENT, session_id TEXT NOT NULL, ts TEXT NOT NULL,
        event_type TEXT NOT NULL, entity_type TEXT, entity_id TEXT, duration_ms INTEGER, meta_json TEXT
    );
    CREATE TABLE IF NOT EXISTS obs_audio_play_spans (
        id INTEGER PRIMARY KEY AUTOINCREMENT, session_id TEXT NOT NULL, ts TEXT NOT NULL,
        log_id INTEGER NOT NULL, part_index INTEGER NOT NULL, start_sec REAL NOT NULL, end_sec REAL NOT NULL,
        playback_rate REAL NOT NULL DEFAULT 1.0, trigger TEXT NOT NULL
    );
    CREATE TABLE IF NOT EXISTS obs_capture_runs (
        id INTEGER PRIMARY KEY AUTOINCREMENT, run_id TEXT NOT NULL UNIQUE, session_id TEXT NOT NULL, ts TEXT NOT NULL,
        source_url TEXT NOT NULL, page_kind TEXT NOT NULL, capture_fingerprint TEXT, outcome TEXT NOT NULL,
        js_retries INTEGER NOT NULL DEFAULT 0, parse_ms REAL NOT NULL DEFAULT 0, media_ms REAL NOT NULL DEFAULT 0,
        db_ms REAL NOT NULL DEFAULT 0, payload_bytes INTEGER NOT NULL DEFAULT 0,
        error_code TEXT, error_detail TEXT, raw_capture_id INTEGER, quality_json TEXT,
        anomalies_json TEXT, richness_before INTEGER, richness_after INTEGER, meta_json TEXT
    );
    CREATE TABLE IF NOT EXISTS obs_perf_samples (
        id INTEGER PRIMARY KEY AUTOINCREMENT, session_id TEXT NOT NULL, ts TEXT NOT NULL,
        sample_kind TEXT NOT NULL, metric_name TEXT NOT NULL, value REAL NOT NULL, unit TEXT NOT NULL, meta_json TEXT
    );
    """ + "\n" + observabilityIndexSQL

    private static let postMigrationIndexSQL = """
    CREATE INDEX IF NOT EXISTS idx_logs_capture_fingerprint ON practice_logs(capture_fingerprint);
    CREATE INDEX IF NOT EXISTS idx_writing_capture_fingerprint ON writing_submissions(capture_fingerprint);
    CREATE INDEX IF NOT EXISTS idx_materials_log ON practice_materials(log_id, part);
    CREATE UNIQUE INDEX IF NOT EXISTS idx_question_items_log_qnum ON question_items(log_id, q_num);
    CREATE INDEX IF NOT EXISTS idx_raw_captures_status ON raw_captures(status);
    CREATE INDEX IF NOT EXISTS idx_plans_active_id ON plans(is_active, id DESC);
    CREATE INDEX IF NOT EXISTS idx_plan_tasks_plan_sort ON plan_tasks(plan_id, sort_order, id);
    """ + "\n" + observabilityIndexSQL

    private static let obsoleteIndexCleanupSQL = obsoleteIndexNames.map { "DROP INDEX IF EXISTS \($0);" }.joined(separator: "\n")

    private static let coveringIndexSQL = """
    CREATE INDEX IF NOT EXISTS idx_logs_date_id ON practice_logs(practiced_date DESC, id DESC);
    CREATE INDEX IF NOT EXISTS idx_qitems_wrong_or_guessed_cover
        ON question_items(log_id, is_correct, is_guessed, agy_error_type, auto_error_type)
        WHERE is_correct = 0 OR is_guessed = 1;
    CREATE INDEX IF NOT EXISTS idx_writing_created_id ON writing_submissions(created_at DESC, id DESC);
    CREATE INDEX IF NOT EXISTS idx_speaking_date_id ON speaking_sessions(practiced_date DESC, id DESC);
    CREATE INDEX IF NOT EXISTS idx_speaking_capture_fingerprint ON speaking_sessions(capture_fingerprint);
    CREATE INDEX IF NOT EXISTS idx_speaking_status_date_id ON speaking_sessions(status, practiced_date DESC, id DESC);
    CREATE INDEX IF NOT EXISTS idx_sturns_session_qkey ON speaking_turns(session_id, source_question_key)
        WHERE source_question_key != '';
    CREATE INDEX IF NOT EXISTS idx_clips_skill_source ON study_clips(skill, source_test);
    """
}

// MARK: - Free SQLite Bind & Column Helpers

internal protocol SQLiteBindable { func bindSQLite(to stmt: OpaquePointer, index: Int32) }
extension String: SQLiteBindable {
    @inline(__always) func bindSQLite(to stmt: OpaquePointer, index: Int32) { bindText(stmt, index: index, value: self) }
}
extension Int64: SQLiteBindable {
    @inline(__always) func bindSQLite(to stmt: OpaquePointer, index: Int32) { sqlite3_bind_int64(stmt, index, self) }
}
extension Int: SQLiteBindable {
    @inline(__always) func bindSQLite(to stmt: OpaquePointer, index: Int32) { sqlite3_bind_int64(stmt, index, Int64(self)) }
}
extension Double: SQLiteBindable {
    @inline(__always) func bindSQLite(to stmt: OpaquePointer, index: Int32) {
        if isFinite { sqlite3_bind_double(stmt, index, self) } else { sqlite3_bind_null(stmt, index) }
    }
}
extension Bool: SQLiteBindable {
    @inline(__always) func bindSQLite(to stmt: OpaquePointer, index: Int32) { sqlite3_bind_int64(stmt, index, self ? 1 : 0) }
}
extension Optional: SQLiteBindable where Wrapped: SQLiteBindable {
    @inline(__always) func bindSQLite(to stmt: OpaquePointer, index: Int32) {
        if let v = self { v.bindSQLite(to: stmt, index: index) }
        else if case let rc = sqlite3_bind_null(stmt, index), rc != SQLITE_OK {
            DatabaseManager.logWarning("sqlite3_bind_null failed (rc=\(rc)) at parameter index \(index).")
        }
    }
}

@inline(__always)
private func bindOneSQLiteParam<T: SQLiteBindable>(_ value: T, to stmt: OpaquePointer, idx: inout Int32) {
    value.bindSQLite(to: stmt, index: idx)
    idx += 1
}

@inline(__always)
internal func bindParams<each T: SQLiteBindable>(_ stmt: OpaquePointer, startingAt start: Int32 = 1, _ values: repeat each T) {
    var idx = start
    repeat bindOneSQLiteParam(each values, to: stmt, idx: &idx)
}

internal struct SQLiteRow {
    let stmt: OpaquePointer
    @inline(__always) private func isNull(_ i: Int32) -> Bool { sqlite3_column_type(stmt, i) == SQLITE_NULL }
    @inline(__always) func i64(_ i: Int32) -> Int64 { sqlite3_column_int64(stmt, i) }
    @inline(__always) func i(_ i: Int32) -> Int { Int(sqlite3_column_int64(stmt, i)) }
    @inline(__always) func bool(_ i: Int32) -> Bool { sqlite3_column_int64(stmt, i) != 0 }
    @inline(__always) func dbl(_ i: Int32) -> Double { sqlite3_column_double(stmt, i) }
    @inline(__always) func str(_ i: Int32) -> String { columnString(stmt, index: i) }
    @inline(__always) func jsonObj(_ i: Int32) -> String { columnJSONObjectString(stmt, index: i) }
    @inline(__always) func optInt(_ col: Int32) -> Int? { isNull(col) ? nil : i(col) }
    @inline(__always) func optI64(_ i: Int32) -> Int64? { isNull(i) ? nil : i64(i) }
    @inline(__always) func optDbl(_ i: Int32) -> Double? { isNull(i) ? nil : dbl(i) }
    @inline(__always) func optStr(_ i: Int32) -> String? {
        guard !isNull(i), let ptr = sqlite3_column_text(stmt, i) else { return nil }
        let n = Int(sqlite3_column_bytes(stmt, i))
        return n > 0 ? String(decoding: UnsafeBufferPointer(start: ptr, count: n), as: UTF8.self) : ""
    }
}

@inline(__always)
internal func bindText(_ stmt: OpaquePointer, index: Int32, value: String) {
    let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)
    let rc: Int32
    if value.isEmpty {
        rc = sqlite3_bind_text(stmt, index, "", 0, transient)
    } else {
        var mutable = value
        rc = mutable.withUTF8 { buf in
            guard let base = buf.baseAddress else { return sqlite3_bind_text(stmt, index, "", 0, transient) }
            return base.withMemoryRebound(to: CChar.self, capacity: buf.count) {
                sqlite3_bind_text(stmt, index, $0, Int32(buf.count), transient)
            }
        }
    }
    if rc != SQLITE_OK { DatabaseManager.logWarning("sqlite3_bind_text failed (rc=\(rc)) at parameter index \(index).") }
}

@inline(__always)
internal func bindStrings(_ stmt: OpaquePointer, _ values: [String], startingAt start: Int32 = 1) {
    for (offset, val) in values.enumerated() { bindText(stmt, index: start + Int32(offset), value: val) }
}

@inline(__always)
internal func columnString(_ stmt: OpaquePointer, index: Int32) -> String {
    guard let ptr = sqlite3_column_text(stmt, index), case let n = Int(sqlite3_column_bytes(stmt, index)), n > 0 else { return "" }
    return String(decoding: UnsafeBufferPointer(start: ptr, count: n), as: UTF8.self)
}

@inline(__always)
fileprivate func columnJSONObjectString(_ stmt: OpaquePointer, index: Int32) -> String {
    guard let ptr = sqlite3_column_text(stmt, index) else { return "{}" }
    let n = Int(sqlite3_column_bytes(stmt, index))
    if n == 0 || (n == 2 && ptr[0] == 0x7B && ptr[1] == 0x7D) { return "{}" }
    return String(decoding: UnsafeBufferPointer(start: ptr, count: n), as: UTF8.self)
}

@inline(__always)
fileprivate func columnSkill(_ stmt: OpaquePointer, index: Int32) -> Skill? {
    guard let ptr = sqlite3_column_text(stmt, index) else { return nil }
    switch (Int(sqlite3_column_bytes(stmt, index)), ptr[0]) {
    case (7, 0x72): return memcmp(ptr, "reading", 7) == 0 ? .reading : nil
    case (7, 0x77): return memcmp(ptr, "writing", 7) == 0 ? .writing : nil
    case (8, 0x73): return memcmp(ptr, "speaking", 8) == 0 ? .speaking : nil
    case (9, 0x6C): return memcmp(ptr, "listening", 9) == 0 ? .listening : nil
    default: return nil
    }
}
